/*
 * bow v5 — AAA Procedural PBR Terrain, Detail & BRDF LUT Compute Bakers (MSL 3.2)
 *
 * Exact entry points & bindings (16x16 threadgroups):
 *   pbr_bake_terrain  : tex(0:write RGBA8Unorm array, sRGB RGB + linear AO)
 *                       tex(1:write RGBA8Unorm array, RG nrm + B rough + A height)
 *                       buf(0:constant uint& layer, 0..5)
 *   pbr_bake_detail   : tex(0:write RGBA8Unorm 512^2, RG nrm + B rough_off + A ao)
 *   pbr_bake_brdf_lut : tex(0:write RG16Float  256^2, GGX split-sum scale, bias)
 *
 * Layers 0..5 (100% strictly integer-period tileable on uv in [0, 1)^2):
 *   0: PBR_MAT_MEADOW_GRASS — swirling layered curved blades, thatch, clover, humus
 *   1: PBR_MAT_DIRT_PATH    — ochre packed earth, pebbles, cracks, pine needles
 *   2: PBR_MAT_CLIFF_ROCK   — warped strata, faceted Voronoi, fissures, quartz, lichen
 *   3: PBR_MAT_MOSS         — plump velvet cushions, sub-lobes, micro-tufts, spores
 *   4: PBR_MAT_POND_SAND    — asymmetric rippled wet sand, multi-color river cobbles
 *   5: PBR_MAT_SNOW         — wind-carved sastrugi drifts, ripples, icy sparkle
 *
 * Tangent normals use exact periodic central finite differences of the identical
 * heightfield (via `template <bool kColor>`), with multi-scale Laplacian cavity AO.
 * Note: out_albedo_ao is written as sRGB-encoded RGB into an RGBA8Unorm storage
 * texture; the host creates an RGBA8Unorm_sRGB texture view for sampling.
 */

#include "lib/pbr_common.h"

/* ============================================================================
 * 1. Shared Material Sample & Periodic Scatter Primitives
 * ============================================================================ */

struct MatSample {
    float3 albedo; /* linear RGB (converted to sRGB on write) */
    float  rough;  /* linear roughness [0.04, 0.98] */
    float  height; /* linear height [0, 1] */
    float  ao;     /* linear base AO [0, 1] */
};

static inline float3 clamp_tangent_nrm(float3 n, float min_z = 0.08f) {
    if (n.z < min_z) {
        float2 xy   = n.xy;
        float  len2 = dot(xy, xy);
        float  maxr = sqrt(max(1.0f - min_z * min_z, 0.0f));
        if (len2 > 1e-12f) {
            xy *= maxr * rsqrt(len2);
        }
        return float3(xy, min_z);
    }
    return n;
}

/* Smooth asymmetric wave in [0, 1] for sand ripples & wind-carved sastrugi.
 * `phase` is in cycles (periodic every 1.0); `skew` in [-0.45, 0.45]. */
static inline float skew_wave01(float phase, float skew) {
    float a = phase * kPbrTwoPi;
    float w = sin(a + skew * sin(a));
    return w * 0.5f + 0.5f;
}

/* Smooth organic silhouette wobble without atan2 (C-infinity at origin). */
static inline float lobe_wobble(float2 q, float p1, float p2, float amp) {
    float r2 = dot(q, q);
    float r  = sqrt(r2 + 1e-4f);
    float c2 = (q.x * q.x - q.y * q.y) / (r2 + 0.03f);
    float s2 = (2.0f * q.x * q.y) / (r2 + 0.03f);
    float c3 = (q.x * (q.x * q.x - 3.0f * q.y * q.y)) / (r2 * r + 0.03f);
    float s3 = (q.y * (3.0f * q.x * q.x - q.y * q.y)) / (r2 * r + 0.03f);
    float w2 = c2 * cos(p1) + s2 * sin(p1);
    float w3 = c3 * cos(p2) + s3 * sin(p2);
    return 1.0f + amp * (0.58f * w2 + 0.42f * w3);
}

struct PebbleHit {
    float  h;     /* dome height (0 if no pebble) */
    float  mask;  /* 1 inside pebble, smooth 0 outside */
    float  rim;   /* contact-AO ring around pebble perimeter [0, 1] */
    float  id;    /* per-pebble ID [0, 1) */
    float2 rand;  /* extra per-pebble randoms */
    float2 local; /* pebble-local normalized coords */
    float  rn;    /* normalized radial distance (1 = rim) */
};

/*
 * Periodic 3x3 jittered elliptical rounded-dome pebble/cobble scatter.
 * Center is constrained to [0.18, 0.82] and max radius <= 0.52 so every pebble
 * is 100% contained in the 3x3 neighborhood (zero clipping, zero seams).
 * If `bank_period > 0`, density is modulated by a smooth periodic bank mask
 * sampled at each cell's center UV so pebbles are never sliced in half.
 */
static inline PebbleHit scatter_pebbles(
    float2 uv, int period, uint seed,
    float density, float r_min, float r_max,
    float h_min, float h_max, float dome_exp,
    float wobble_amp, float tilt_amp,
    int bank_period = 0, uint bank_seed = 0u, float bank_strength = 0.0f)
{
    PebbleHit best;
    best.h     = 0.0f;
    best.mask  = 0.0f;
    best.rim   = 0.0f;
    best.id    = 0.0f;
    best.rand  = float2(0.0f);
    best.local = float2(0.0f);
    best.rn    = 2.0f;

    float2 p   = uv * float(period);
    int2   n   = int2(floor(p));
    float2 f   = p - float2(n);
    int2   per = int2(period);
    float  inv_per = 1.0f / float(period);

    for (int j = -1; j <= 1; ++j) {
        for (int i = -1; i <= 1; ++i) {
            int2   g  = int2(i, j);
            int2   cw = pbr_wrap_i2(n + g, per);
            float4 h0 = pbr_hash24(cw, seed);

            float2 o = 0.18f + 0.64f * h0.xy;
            float  prob = density;
            if (bank_period > 0) {
                float2 cuv = (float2(cw) + o) * inv_per;
                float  bm  = pbr_fbm_p(cuv, bank_period, 2, bank_seed, 0.5f);
                bm = smoothstep(0.28f, 0.72f, bm);
                prob = clamp(density * mix(1.0f - bank_strength, 1.18f, bm), 0.0f, 0.98f);
            }
            if (h0.z > prob) {
                continue;
            }

            float4 h1 = pbr_hash24(cw, seed + 7919u);
            float  ang    = h0.w * kPbrTwoPi;
            float  ca     = cos(ang);
            float  sa     = sin(ang);
            float  rad    = mix(r_min, r_max, h1.x);
            float  aspect = mix(0.60f, 0.96f, h1.y);

            float2 d = f - (float2(g) + o);
            float2 q = float2(ca * d.x + sa * d.y, -sa * d.x + ca * d.y);
            q.y /= aspect;

            float wob = lobe_wobble(q / max(rad, 1e-4f),
                                    h1.z * kPbrTwoPi, h1.w * kPbrTwoPi, wobble_amp);
            float rn  = length(q) / max(rad * wob, 1e-4f);

            /* Soft perimeter contact-AO ring extending slightly past the rim. */
            if (rn < 1.32f) {
                float ring = 1.0f - smoothstep(0.0f, 0.30f, abs(rn - 0.98f));
                best.rim = max(best.rim, ring * (0.65f + 0.35f * h1.x));
            }

            if (rn < 1.0f) {
                float dome = powr(max(1.0f - rn * rn, 0.0f), dome_exp);
                float2 tilt_dir = float2(cos(h1.z * kPbrTwoPi), sin(h1.z * kPbrTwoPi));
                float  tilt = 1.0f + tilt_amp * dot(q / max(rad, 1e-4f), tilt_dir) * (1.0f - rn);
                float  ph   = mix(h_min, h_max, 0.45f * h1.x + 0.55f * h1.w) * dome * max(tilt, 0.4f);
                if (ph > best.h) {
                    best.h     = ph;
                    best.mask  = smoothstep(1.0f, 0.88f, rn);
                    best.id    = h1.z;
                    best.rand  = float2(h1.w, fract(h0.z * 17.31f + h1.y * 5.71f));
                    best.local = q / max(rad, 1e-4f);
                    best.rn    = rn;
                }
            }
        }
    }
    return best;
}

struct BladeHit {
    float h;     /* winning blade height (-1 if none) */
    float t;     /* position along blade [0=root, 1=tip] */
    float s;     /* abs normalized cross-width [0=midrib, 1=edge] */
    float id;    /* per-blade random [0, 1) */
    float var;   /* secondary per-blade random [0, 1) */
    uint  kind;  /* caller-tagged tier/kind */
};

/*
 * Periodic 3x3 midpoint-anchored curved tapered blade / thatch / needle scatter.
 * Midpoint in [0.16, 0.84], hl + bend + hw <= 1.10 < 1.16 guarantees
 * zero 3x3 clipping and 100% seamless tiling.
 */
static inline void scatter_blades(
    thread BladeHit& best,
    float2 uv, int period, uint seed,
    float density,
    float hl_min, float hl_max,
    float hw_min, float hw_max,
    float bend_max,
    float h_base, float h_tip, float thick,
    float angle_spread, bool use_flow, bool double_taper,
    uint kind)
{
    float2 p       = uv * float(period);
    int2   n       = int2(floor(p));
    float2 f       = p - float2(n);
    int2   per     = int2(period);
    float  inv_per = 1.0f / float(period);

    for (int j = -1; j <= 1; ++j) {
        for (int i = -1; i <= 1; ++i) {
            int2   g  = int2(i, j);
            int2   cw = pbr_wrap_i2(n + g, per);
            float4 h0 = pbr_hash24(cw, seed);
            if (h0.z > density) {
                continue;
            }
            float4 h1 = pbr_hash24(cw, seed + 4219u);

            float2 o   = 0.16f + 0.68f * h0.xy;
            float  ang = (h0.w - 0.5f) * angle_spread;
            if (use_flow) {
                float2 cuv = (float2(cw) + o) * inv_per;
                float  fl  = pbr_gnoise_p(cuv, 3, 107u);
                ang += 0.65f + fl * 1.55f;
            } else {
                ang = h0.w * kPbrTwoPi;
            }

            float ca = cos(ang);
            float sa = sin(ang);
            float2 d = f - (float2(g) + o);
            float  along  =  ca * d.x + sa * d.y;
            float  across = -sa * d.x + ca * d.y;

            float hl = mix(hl_min, hl_max, h1.x);
            if (abs(along) >= hl) {
                continue;
            }

            float t    = (along / hl) * 0.5f + 0.5f;
            float bend = (h1.y * 2.0f - 1.0f) * bend_max;
            across -= bend * (t * t - 0.35f);

            float hw = mix(hw_min, hw_max, h1.z);
            float w;
            if (double_taper) {
                float env = max(4.0f * t * (1.0f - t), 0.0f);
                w = hw * powr(env + 1e-6f, 0.42f);
            } else {
                w = hw * (1.0f - powr(t, 1.55f)) * smoothstep(0.0f, 0.08f, t);
            }
            if (w <= 1e-4f) {
                continue;
            }

            float s = abs(across) / w;
            if (s >= 1.0f) {
                continue;
            }

            float dome   = sqrt(max(1.0f - s * s, 0.0f));
            float midrib = exp(-s * s * 16.0f);
            float prof   = dome * 0.86f + midrib * 0.24f;

            float arch;
            if (double_taper) {
                arch = 0.55f + 0.45f * sin(t * kPbrPi);
            } else {
                /* Smooth rise from root to sunlit arch, gentle tip taper. */
                arch = powr(t, 0.68f) * (1.0f - 0.14f * t * t * t);
            }

            float jitter_h = (h1.w - 0.5f) * 0.09f;
            float bh = h_base + (h_tip - h_base) * arch + jitter_h + thick * prof;
            if (bh > best.h) {
                best.h    = bh;
                best.t    = t;
                best.s    = s;
                best.id   = h1.w;
                best.var  = h1.z;
                best.kind = kind;
            }
        }
    }
}

/* ============================================================================
 * 2. Layer 0: PBR_MAT_MEADOW_GRASS
 * ============================================================================ */

struct CloverHit {
    float h;
    float mask;
    float vein;
    float chevron;
    float id;
};

static inline CloverHit scatter_clover(float2 uv, int period, uint seed, float density) {
    CloverHit best = { 0.0f, 0.0f, 0.0f, 0.0f, 0.0f };
    float2 p   = uv * float(period);
    int2   n   = int2(floor(p));
    float2 f   = p - float2(n);
    int2   per = int2(period);

    for (int j = -1; j <= 1; ++j) {
        for (int i = -1; i <= 1; ++i) {
            int2   g  = int2(i, j);
            int2   cw = pbr_wrap_i2(n + g, per);
            float4 h0 = pbr_hash24(cw, seed);
            if (h0.z > density) {
                continue;
            }
            float2 o     = 0.24f + 0.52f * h0.xy;
            float2 d     = f - (float2(g) + o);
            float  scale = mix(0.72f, 1.18f, h0.w);
            if (dot(d, d) > 0.095f * scale * scale) {
                continue;
            }
            float base_ang = fract(h0.z * 31.7f + h0.w * 11.3f) * kPbrTwoPi;
            for (int k = 0; k < 3; ++k) {
                float  a  = base_ang + float(k) * (kPbrTwoPi / 3.0f);
                float  ca = cos(a);
                float  sa = sin(a);
                float2 q  = float2(ca * d.x + sa * d.y, -sa * d.x + ca * d.y) / scale;
                /* Heart-shaped leaflet centered at x = 0.095 along +X. */
                float2 l  = q - float2(0.092f, 0.0f);
                float  ay = abs(l.y);
                /* Gentle outer-tip notch & tapered petiole base. */
                float  notch = 0.018f * exp(-ay * ay * 900.0f) * smoothstep(-0.01f, 0.05f, l.x);
                float  rx = 0.072f;
                float  ry = 0.068f * clamp(0.65f + 5.5f * (l.x + 0.04f), 0.35f, 1.15f);
                float  nx = (l.x + notch) / rx;
                float  ny = l.y / ry;
                float  r2 = nx * nx + ny * ny;
                if (r2 < 1.0f) {
                    float r    = sqrt(r2);
                    float cup  = sqrt(max(1.0f - r2, 0.0f));
                    float vein = exp(-ny * ny * 38.0f) * smoothstep(0.95f, 0.1f, r);
                    float ch   = 0.67f + 0.11f * h0.w + 0.065f * cup - 0.014f * vein
                                 + 0.012f * float(k);
                    if (ch > best.h) {
                        best.h       = ch;
                        best.mask    = smoothstep(1.0f, 0.80f, r);
                        best.vein    = vein;
                        float band   = abs(nx - 0.12f + 0.45f * abs(ny));
                        best.chevron = (1.0f - smoothstep(0.0f, 0.16f, band)) * smoothstep(0.9f, 0.4f, r);
                        best.id      = h0.w;
                    }
                }
            }
        }
    }
    return best;
}

template <bool kColor>
static inline MatSample eval_meadow_grass(float2 uv) {
    /* 1. Macro turf undulation & dark humus soil bed. */
    float macro = pbr_fbm_p(uv, 4, 3, 11u, 0.5f);
    float soil_grit = pbr_fbm_p(uv, 32, 3, 29u, 0.55f);
    float soil_h = 0.05f + 0.11f * macro + 0.09f * soil_grit;

    /* 2. Fine directional under-turf fuzz so gaps read as dense lush turf. */
    float  flow_a = 0.65f + pbr_gnoise_p(uv, 3, 107u) * 1.45f;
    float2 fdir   = float2(cos(flow_a), sin(flow_a));
    float  fuzz1  = pbr_gnoise01_p(uv + fdir * 0.004f, 48, 53u);
    float  fuzz2  = pbr_gnoise01_p(uv - fdir * 0.004f, 48, 53u);
    float  fuzz   = 0.5f * (fuzz1 + fuzz2);
    float  turf_h = soil_h + 0.16f * smoothstep(0.32f, 0.82f, fuzz);

    /* 3. Dry golden thatch + 4 overlapping tiers of curved grass blades. */
    BladeHit bh = { -1.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0u };
    /* kind 1: dry golden thatch stems */
    scatter_blades(bh, uv, 14, 131u, 0.72f, 0.52f, 0.82f, 0.032f, 0.055f, 0.10f,
                   0.18f, 0.36f, 0.055f, kPbrTwoPi, false, true, 1u);
    /* kind 2: deep shaded under-blades */
    scatter_blades(bh, uv, 18, 173u, 0.98f, 0.60f, 0.80f, 0.105f, 0.145f, 0.13f,
                   0.18f, 0.54f, 0.080f, 1.55f, true, false, 2u);
    /* kind 3: lush mid-canopy blades (two offset passes for dense overlap) */
    scatter_blades(bh, uv, 24, 227u, 0.98f, 0.60f, 0.80f, 0.098f, 0.140f, 0.13f,
                   0.24f, 0.68f, 0.088f, 1.25f, true, false, 3u);
    scatter_blades(bh, uv, 28, 281u, 0.96f, 0.58f, 0.80f, 0.092f, 0.132f, 0.13f,
                   0.28f, 0.76f, 0.088f, 1.15f, true, false, 3u);
    /* kind 4: crisp sunlit upper blades */
    scatter_blades(bh, uv, 34, 349u, 0.92f, 0.58f, 0.80f, 0.085f, 0.122f, 0.12f,
                   0.34f, 0.85f, 0.092f, 0.98f, true, false, 4u);
    /* kind 5: fine wispy top-tuft blades */
    scatter_blades(bh, uv, 42, 419u, 0.76f, 0.55f, 0.79f, 0.072f, 0.108f, 0.12f,
                   0.40f, 0.91f, 0.082f, 0.85f, true, false, 5u);

    float mound_off = (macro - 0.5f) * 0.10f;
    float blade_h   = bh.h > 0.0f ? (bh.h + mound_off) : -1.0f;

    /* 4. Sparse 3-leaf clover flecks nestled in the upper-mid turf. */
    CloverHit cl = scatter_clover(uv, 10, 509u, 0.28f);
    float cl_h   = cl.mask > 0.0f ? (cl.h + mound_off * 0.8f) : -1.0f;

    float h = max(turf_h, max(blade_h, cl_h));
    h = clamp(h, 0.0f, 1.0f);

    MatSample out;
    out.height = h;
    out.albedo = float3(0.0f);
    out.rough  = 0.7f;
    out.ao     = 1.0f;

    if (kColor) {
        float patch_warm = pbr_fbm_p(uv, 3, 2, 613u, 0.5f);
        float patch_lush = pbr_fbm_p(uv, 5, 2, 677u, 0.5f);

        /* Base dark humus soil blended with mossy under-turf fuzz. */
        float3 humus = mix(float3(0.024f, 0.017f, 0.011f),
                           float3(0.048f, 0.034f, 0.020f), soil_grit);
        float3 under = mix(float3(0.038f, 0.092f, 0.018f),
                           float3(0.068f, 0.132f, 0.026f), patch_lush);
        float  fm    = smoothstep(0.22f, 0.68f, fuzz);
        float3 col   = mix(humus, under, fm);
        float  rough = mix(0.93f, 0.74f, fm);
        float  ao    = mix(0.28f, 0.58f, fm);

        if (blade_h >= turf_h) {
            if (bh.kind == 1u) {
                /* Dry golden thatch */
                float3 t0 = float3(0.16f, 0.115f, 0.042f);
                float3 t1 = float3(0.30f, 0.220f, 0.082f);
                col   = mix(t0, t1, bh.id) * (0.85f + 0.25f * (1.0f - bh.s));
                rough = mix(0.76f, 0.88f, bh.var);
                ao    = mix(0.38f, 0.68f, smoothstep(0.15f, 0.42f, blade_h));
            } else {
                /* Lush stylized-realistic meadow grass (root -> mid -> golden tip) */
                float3 root_c = float3(0.032f, 0.078f, 0.016f);
                float3 mid_c  = mix(float3(0.062f, 0.165f, 0.028f),
                                    float3(0.105f, 0.188f, 0.030f), patch_warm);
                float3 tip_c  = mix(float3(0.155f, 0.245f, 0.040f),
                                    float3(0.248f, 0.262f, 0.052f),
                                    clamp(patch_warm * 0.75f + bh.id * 0.4f, 0.0f, 1.0f));

                /* Occasional sun-dried amber-tipped blade for natural realism. */
                float dry_b = smoothstep(0.86f, 0.98f, bh.id) * (0.4f + 0.6f * bh.t);
                float3 bc = mix(root_c, mid_c, smoothstep(0.0f, 0.55f, bh.t));
                bc = mix(bc, tip_c, smoothstep(0.45f, 1.0f, bh.t));
                bc = mix(bc, float3(0.25f, 0.19f, 0.065f), dry_b * 0.65f);

                /* Per-blade value shift + subtle bright midrib vein. */
                float tier_lift = mix(0.74f, 1.12f, float(bh.kind - 2u) / 3.0f);
                float midrib    = exp(-bh.s * bh.s * 14.0f);
                bc *= tier_lift * mix(0.84f, 1.16f, bh.var);
                bc *= 1.0f + 0.14f * midrib * bh.t;

                /* Subtle fine longitudinal striation along blade. */
                float stria = 0.94f + 0.08f * sin(bh.s * 18.0f + bh.id * 6.0f);
                col   = bc * stria;
                rough = mix(0.68f, 0.46f, bh.t) - 0.05f * midrib + 0.18f * dry_b;
                rough += (bh.var - 0.5f) * 0.08f;
                ao    = mix(0.42f, 1.00f, clamp(0.14f * float(bh.kind - 2u)
                                                + 0.74f * powr(max(bh.t, 1e-4f), 0.65f), 0.0f, 1.0f));
                ao   *= mix(0.86f, 1.0f, 1.0f - bh.s * bh.s);
            }
        }

        if (cl_h > max(turf_h, blade_h) - 0.01f && cl.mask > 0.0f) {
            float3 c_leaf = mix(float3(0.042f, 0.145f, 0.036f),
                                float3(0.072f, 0.190f, 0.048f), cl.id);
            c_leaf = mix(c_leaf, float3(0.18f, 0.27f, 0.11f), cl.chevron * 0.42f + cl.vein * 0.22f);
            float w = cl.mask * smoothstep(-0.01f, 0.015f, cl_h - max(turf_h, blade_h));
            col   = mix(col, c_leaf, w);
            rough = mix(rough, 0.50f + 0.06f * cl.vein, w);
            ao    = mix(ao, 0.88f - 0.10f * cl.vein, w);
        }

        out.albedo = clamp(col, 0.015f, 0.85f);
        out.rough  = pbr_clamp_rough(rough);
        out.ao     = clamp(ao, 0.16f, 1.0f);
    }
    return out;
}

/* ============================================================================
 * 3. Layer 1: PBR_MAT_DIRT_PATH
 * ============================================================================ */

static inline float3 dirt_pebble_color(float id, float v) {
    float3 c0 = float3(0.26f, 0.18f, 0.105f);  /* warm sandstone */
    float3 c1 = float3(0.095f, 0.115f, 0.142f); /* cool blue-grey slate */
    float3 c2 = float3(0.40f, 0.34f, 0.245f);  /* pale cream quartz */
    float3 c3 = float3(0.25f, 0.125f, 0.078f); /* muted terracotta-ochre */
    float3 c4 = float3(0.058f, 0.056f, 0.054f); /* dark worn basalt */
    float3 c;
    if (id < 0.25f)      c = mix(c0, c3, id * 4.0f);
    else if (id < 0.50f) c = mix(c1, c4, (id - 0.25f) * 4.0f);
    else if (id < 0.75f) c = mix(c0, c2, (id - 0.50f) * 4.0f);
    else                 c = mix(c1, c0, (id - 0.75f) * 4.0f);
    return c * mix(0.78f, 1.24f, v);
}

template <bool kColor>
static inline MatSample eval_dirt_path(float2 uv) {
    /* 1. Macro packed-trail undulation + subtle worn damp-earth ruts. */
    float2 wuv   = pbr_warp2_p(uv, 3, 101u, 0.055f, 2);
    float  macro = pbr_fbm_p(wuv, 4, 4, 137u, 0.54f);

    float rut_x    = uv.x + 0.075f * pbr_fbm_s_p(uv, int2(2, 2), 2, 113u, 0.5f)
                          + 0.022f * pbr_fbm_s_p(uv, int2(5, 5), 2, 127u, 0.5f);
    float rut_wave = 0.5f - 0.5f * cos(rut_x * kPbrTwoPi * 2.0f);
    float rut_mod  = smoothstep(0.22f, 0.78f, pbr_fbm_p(wuv, int2(2, 3), 2, 149u, 0.5f));
    float rut      = powr(clamp(rut_wave, 0.0f, 1.0f), 1.35f) * (0.42f + 0.58f * rut_mod);
    float damp_pkt = smoothstep(0.56f, 0.20f, macro) * 0.55f + rut * 0.65f;
    damp_pkt       = clamp(damp_pkt, 0.0f, 1.0f);

    /* 2. Compacted clay clods & fine gritty soil. */
    float clods = pbr_fbm_p(wuv, 14, 3, 191u, 0.56f);
    float grit1 = pbr_vnoise_p(uv, 64, 233u);
    float grit2 = pbr_vnoise_p(uv, 128, 277u);
    PbrVoronoi crumbs = pbr_voronoi_fast_p(uv, 28, 311u, 0.86f);
    float crumb_h = smoothstep(0.42f, 0.04f, crumbs.f1) * 0.068f * crumbs.id
                    * (1.0f - 0.35f * rut);

    float soil_h = 0.24f + 0.24f * macro - 0.115f * rut + 0.125f * clods
                   + 0.048f * grit1 + 0.026f * grit2 + crumb_h;

    /* 3. Subtle dry desiccation cracks in compacted drier pockets. */
    float dry_mask = smoothstep(0.36f, 0.70f, pbr_fbm_p(uv, 3, 2, 353u, 0.5f))
                     * (1.0f - 0.55f * rut);
    float2 cuv     = pbr_warp2_p(uv, 12, 389u, 0.024f, 2);
    PbrVoronoi cv  = pbr_voronoi_p(cuv, 7, 431u, 0.90f);
    float crack_w  = mix(0.018f, 0.044f, dry_mask);
    float crack    = (1.0f - smoothstep(0.0f, crack_w, cv.edge)) * dry_mask;
    PbrVoronoi cv2 = pbr_voronoi_fast_p(cuv, 15, 467u, 0.88f);
    float crack2   = (1.0f - smoothstep(0.0f, 0.028f, cv2.edge)) * dry_mask * 0.60f;
    float crack_all = clamp(max(crack, crack2), 0.0f, 1.0f);
    soil_h -= 0.16f * crack + 0.065f * crack2;

    /* 4. Four varied scales of rounded embedded worn trail stones & pebbles. */
    PebbleHit p_xl = scatter_pebbles(uv, 5,  499u, 0.34f, 0.18f, 0.36f,
                                     0.24f, 0.48f, 0.48f, 0.15f, 0.20f,
                                     3, 509u, 0.45f);
    PebbleHit p_lg = scatter_pebbles(uv, 10, 521u, 0.48f, 0.15f, 0.35f,
                                     0.20f, 0.42f, 0.52f, 0.13f, 0.18f,
                                     4, 541u, 0.35f);
    PebbleHit p_md = scatter_pebbles(uv, 20, 577u, 0.60f, 0.13f, 0.30f,
                                     0.12f, 0.26f, 0.55f, 0.11f, 0.14f);
    PebbleHit p_sm = scatter_pebbles(uv, 42, 619u, 0.72f, 0.12f, 0.27f,
                                     0.06f, 0.15f, 0.58f, 0.09f, 0.10f);

    /* Embed pebbles into the macro soil surface with a crisp contact depression. */
    float base_embed = 0.21f + 0.23f * macro - 0.10f * rut + 0.055f * clods;
    float h_xl = p_xl.h > 0.0f ? (base_embed + p_xl.h + 0.045f) : -1.0f;
    float h_lg = p_lg.h > 0.0f ? (base_embed + p_lg.h + 0.040f) : -1.0f;
    float h_md = p_md.h > 0.0f ? (base_embed + p_md.h + 0.050f) : -1.0f;
    float h_sm = p_sm.h > 0.0f ? (soil_h - 0.02f + p_sm.h)      : -1.0f;

    float rim_ao = max(max(p_xl.rim * 0.96f, p_lg.rim * 0.90f),
                       max(p_md.rim * 0.70f, p_sm.rim * 0.45f));
    float h_soil_dep = soil_h - 0.036f * p_xl.rim - 0.028f * p_lg.rim - 0.016f * p_md.rim;

    float h = h_soil_dep;
    uint  win = 0u; /* 0=soil, 1=xl, 2=lg, 3=md, 4=sm, 5=needle */
    if (h_sm > h) { h = h_sm; win = 4u; }
    if (h_md > h) { h = h_md; win = 3u; }
    if (h_lg > h) { h = h_lg; win = 2u; }
    if (h_xl > h) { h = h_xl; win = 1u; }

    /* 5. Scattered tiny golden-russet & weathered-brown pine needles on the trail. */
    BladeHit nd = { -1.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0u };
    scatter_blades(nd, uv, 14, 701u, 0.62f, 0.56f, 0.92f, 0.032f, 0.050f, 0.09f,
                   0.0f, 0.032f, 0.048f, kPbrTwoPi, false, true, 1u);
    scatter_blades(nd, uv, 22, 727u, 0.50f, 0.48f, 0.84f, 0.036f, 0.056f, 0.08f,
                   0.0f, 0.026f, 0.040f, kPbrTwoPi, false, true, 2u);
    float h_nd = nd.h > 0.0f ? (h_soil_dep + nd.h + 0.022f) : -1.0f;
    if (h_nd > h && win != 1u && win != 2u) {
        h   = h_nd;
        win = 5u;
    }

    h = clamp(h, 0.0f, 1.0f);

    MatSample out;
    out.height = h;
    out.albedo = float3(0.0f);
    out.rough  = 0.86f;
    out.ao     = 1.0f;

    if (kColor) {
        float warm_var = pbr_fbm_p(uv, 5, 2, 751u, 0.5f);
        float3 dirt_damp  = float3(0.062f, 0.038f, 0.019f); /* worn damp-earth rut */
        float3 dirt_dark  = float3(0.112f, 0.068f, 0.034f); /* rich compacted loam */
        float3 dirt_ochre = float3(0.268f, 0.168f, 0.078f); /* warm trail ochre */
        float3 dirt_dust  = float3(0.375f, 0.268f, 0.142f); /* crisp sunlit ochre dust */

        float crown = smoothstep(0.18f, 0.82f, macro * 0.60f + clods * 0.40f);
        float3 col = mix(dirt_dark, dirt_ochre, crown);
        /* Crisp warm ochre dust settled on higher dry ridges & shoulders. */
        float dust_m = clamp((dry_mask * 0.52f + warm_var * 0.28f) * (0.45f + 0.55f * crown)
                             * (1.0f - 0.65f * rut), 0.0f, 1.0f);
        col = mix(col, dirt_dust, dust_m);
        /* Rich darker damp earth in worn ruts & low hollows. */
        col = mix(col, dirt_damp, smoothstep(0.18f, 0.88f, damp_pkt) * 0.68f);

        /* Fine mineral grit & tiny pale sand/quartz specks. */
        col *= mix(0.78f, 1.22f, grit1 * 0.58f + grit2 * 0.42f);
        float speck = smoothstep(0.86f, 0.97f, grit2);
        col = mix(col, float3(0.44f, 0.38f, 0.28f), speck * 0.42f * (1.0f - 0.4f * rut));
        /* Darken desiccation cracks. */
        col = mix(col, float3(0.036f, 0.022f, 0.011f), crack_all * 0.82f);

        /* Damp worn ruts are slightly smoother/sheenier; dusty crowns are matte. */
        float rough = mix(0.92f, 0.78f, crown);
        rough = mix(rough, 0.64f, smoothstep(0.25f, 0.90f, damp_pkt) * 0.62f);
        rough = mix(rough, 0.95f, dust_m * 0.55f);
        rough += (grit1 - 0.5f) * 0.08f + crack_all * 0.10f - speck * 0.25f;

        float ao = mix(0.56f, 0.98f, smoothstep(0.14f, 0.62f, soil_h));
        ao *= 1.0f - 0.20f * rut;
        ao *= 1.0f - 0.65f * crack_all;
        ao *= 1.0f - 0.58f * rim_ao;
        /* Crisp dirt darkening right in the pebble-contact pocket. */
        col *= 1.0f - 0.36f * rim_ao;

        if (win >= 1u && win <= 4u) {
            PebbleHit ph = (win == 1u) ? p_xl
                         : ((win == 2u) ? p_lg : ((win == 3u) ? p_md : p_sm));
            float3 pc = dirt_pebble_color(ph.id, ph.rand.x);
            /* Internal mineral grain & warm dust dusting around the lower rim. */
            float mgrain = pbr_vnoise_p(uv, 96, 809u);
            pc *= mix(0.84f, 1.16f, mgrain);
            float pdust = smoothstep(0.58f, 0.98f, ph.rn);
            float3 rim_c = mix(dirt_ochre * 0.85f, dirt_damp * 0.95f, damp_pkt * 0.65f);
            pc = mix(pc, rim_c, pdust * 0.52f);

            float pr = mix(0.32f, 0.56f, ph.rand.y) + pdust * 0.28f + (mgrain - 0.5f) * 0.08f;
            float pao = mix(0.98f, 0.28f, smoothstep(0.64f, 1.0f, ph.rn));
            float blend = smoothstep(0.0f, 0.024f, h - h_soil_dep);
            col   = mix(col, pc, blend);
            rough = mix(rough, pr, blend);
            ao    = mix(ao, pao, blend);
        } else if (win == 5u) {
            float3 n_dark = float3(0.11f, 0.048f, 0.018f);
            float3 n_rust = float3(0.26f, 0.105f, 0.028f);
            float3 n_gold = float3(0.42f, 0.235f, 0.062f);
            float3 nc = (nd.id < 0.35f) ? mix(n_dark, n_rust, nd.id / 0.35f)
                                        : mix(n_rust, n_gold, (nd.id - 0.35f) / 0.65f);
            col   = nc * (0.82f + 0.28f * (1.0f - nd.s));
            rough = mix(0.52f, 0.68f, nd.var);
            ao    = mix(0.52f, 0.94f, 1.0f - nd.s * nd.s);
        }

        out.albedo = clamp(col, 0.018f, 0.85f);
        out.rough  = pbr_clamp_rough(rough);
        out.ao     = clamp(ao, 0.14f, 1.0f);
    }
    return out;
}

/* ============================================================================
 * 4. Layer 2: PBR_MAT_CLIFF_ROCK
 * ============================================================================ */

/* Continuous periodic asymmetric sedimentary ledge profile in [0, 1].
 * Sharp undercut rise, broad chiseled face, crisp drop-off at 1.0. */
static inline float cliff_terrace01(float phase, float rise, float fall) {
    float f = fract(phase);
    return smoothstep(0.0f, rise, f) * (1.0f - smoothstep(1.0f - fall, 1.0f, f));
}

template <bool kColor>
static inline MatSample eval_cliff_rock(float2 uv) {
    /* 1. Anisotropic domain warp (3:1 to 5:1 horizontal stretch, strictly periodic). */
    float2 wm = uv + float2(
        pbr_fbm_s_p(uv, int2(2, 5), 2, 1103u, 0.5f) * 0.042f,
        pbr_fbm_s_p(uv, int2(2, 6), 2, 1129u, 0.5f) * 0.052f
    );
    float2 wd = wm + float2(
        pbr_fbm_s_p(wm, int2(4, 14), 2, 1151u, 0.52f) * 0.018f,
        pbr_fbm_s_p(wm, int2(4, 16), 2, 1171u, 0.52f) * 0.016f
    );
    float2 wf = wd + float2(
        pbr_fbm_s_p(wd, int2(10, 36), 2, 1187u, 0.5f) * 0.0055f,
        pbr_fbm_s_p(wd, int2(10, 40), 2, 1193u, 0.5f) * 0.0050f
    );

    /* 2. Prominent slightly-tilted (~8.1 deg) stratified sedimentary ledges.
     *    Integer coefficients (7*y + 1*x) guarantee exact [0, 1)^2 periodicity. */
    float bed_warp = 0.52f * pbr_fbm_s_p(wm, int2(2, 6), 2, 1201u, 0.5f)
                   + 0.16f * pbr_gnoise_p(wd, int2(4, 14), 1213u);
    float dip1 = wd.y * 7.0f  + wd.x * 1.0f + bed_warp;
    float dip2 = wf.y * 14.0f + wf.x * 2.0f + bed_warp * 1.35f
               + 0.28f * pbr_gnoise_p(wd, int2(5, 18), 1223u);
    float dip3 = wf.y * 28.0f + wf.x * 4.0f + bed_warp * 1.8f;

    float st1 = cliff_terrace01(dip1, 0.12f, 0.52f);
    float st2 = cliff_terrace01(dip2, 0.14f, 0.48f);
    float st3 = skew_wave01(dip3, 0.36f);

    /* Crisp horizontal bedding-plane undercut seams (pinch & swell organically). */
    float f_dip1 = fract(dip1);
    float seam_mod = 0.45f + 0.55f * pbr_fbm_p(wm, int2(3, 8), 2, 1231u, 0.5f);
    float bed_seam1 = (1.0f - smoothstep(0.0f, 0.085f * seam_mod + 0.02f, min(f_dip1, 1.0f - f_dip1)));
    float f_dip2 = fract(dip2);
    float bed_seam2 = (1.0f - smoothstep(0.0f, 0.075f, min(f_dip2, 1.0f - f_dip2))) * 0.55f;

    /* Broad uneven 4.5:1 horizontal strata slabs & chiseled cleavage. */
    float macro_band = pbr_fbm_p(wd, int2(2, 9), 4, 1237u, 0.54f);
    float cleave     = pbr_ridged_p(wd, int2(3, 13), 3, 1249u, 1.9f, 0.54f);
    float ledge      = st1 * 0.50f + st2 * 0.30f + st3 * 0.20f;

    /* 3. Varied multi-scale jagged angular fracture planes (3.5:1 horizontal,
     *    NOT uniform isotropic cells!). */
    PbrVoronoi v1 = pbr_voronoi_p(wf, int2(2, 7), 1301u, 0.92f);
    float2 tilt1  = float2(cos(v1.cell_rand.x * kPbrTwoPi) * 0.55f,
                           sin(v1.cell_rand.x * kPbrTwoPi) * 1.15f);
    float  plane1 = clamp(0.5f + dot(v1.cell_uv, tilt1) * 0.58f, 0.0f, 1.0f);
    float  bevel1 = smoothstep(0.0f, 0.068f, v1.edge);
    float  block1 = (0.28f + 0.44f * v1.id + 0.36f * plane1) * (0.25f + 0.75f * bevel1);

    /* Secondary shattered sub-slabs gated by a macro zone mask for bold-vs-busy contrast. */
    float frac_zone = smoothstep(0.32f, 0.74f, pbr_fbm_p(wm, int2(3, 5), 2, 1327u, 0.5f));
    PbrVoronoi v2 = pbr_voronoi_fast_p(wf, int2(5, 19), 1361u, 0.90f);
    float2 tilt2  = float2(cos(v2.cell_rand.x * kPbrTwoPi) * 0.6f,
                           sin(v2.cell_rand.x * kPbrTwoPi) * 1.1f);
    float  plane2 = clamp(0.5f + dot(v2.cell_uv, tilt2) * 0.62f, 0.0f, 1.0f);
    float  bevel2 = smoothstep(0.0f, 0.075f, v2.edge);
    float  block2 = (0.25f + 0.42f * v2.id + 0.38f * plane2) * bevel2 * (0.30f + 0.70f * frac_zone);

    /* 4. Sparse dramatic cross-joints + jagged fine hairline cracks. */
    float fiss_var = 0.5f + 0.8f * pbr_fbm_p(wd, int2(4, 10), 2, 1399u, 0.5f);
    float fiss1    = (1.0f - smoothstep(0.0f, 0.036f * fiss_var, v1.edge));
    float fiss2    = (1.0f - smoothstep(0.0f, 0.030f, v2.edge)) * frac_zone;

    float xjoint_r = pbr_ridged_p(wf, int2(3, 2), 3, 1409u, 3.0f, 0.52f);
    float xjoint   = smoothstep(0.78f, 0.94f, xjoint_r);
    float hcrack_r = pbr_ridged_p(wf, int2(6, 22), 3, 1423u, 2.8f, 0.52f);
    float hcrack   = smoothstep(0.79f, 0.96f, hcrack_r) * (0.45f + 0.55f * frac_zone);

    /* 5. Fine anisotropic crystalline granite/slate grain (4:1). */
    float grain = pbr_fbm_p(wf, int2(14, 56), 3, 1481u, 0.55f);
    float micro = pbr_vnoise_p(uv, 144, 1523u);

    /* 6. Subtle sparse pale quartz veins following the strata. */
    float q_field = abs(pbr_gnoise_p(wf, int2(2, 5), 1571u)
                        + 0.22f * pbr_gnoise_p(wd, int2(8, 24), 1607u));
    float q_mask  = smoothstep(0.54f, 0.78f, pbr_fbm_p(uv, 3, 2, 1657u, 0.5f));
    float quartz  = (1.0f - smoothstep(0.0f, 0.018f, q_field)) * q_mask
                    * (1.0f - max(fiss1, xjoint));

    /* 7. Crisp pale-sage & gold alpine lichen patches on exposed strata ledges. */
    float l_macro = pbr_fbm_p(wm, int2(4, 6), 3, 1709u, 0.55f);
    float l_med   = pbr_fbm_p(uv, int2(18, 22), 2, 1733u, 0.55f);
    float l_crust = pbr_vnoise_p(uv, 64, 1747u);
    float crevice_any = clamp(max(max(bed_seam1, fiss1), max(xjoint, fiss2 * 0.85f)), 0.0f, 1.0f);
    float shelf   = smoothstep(0.42f, 0.78f, st1 * 0.7f + macro_band * 0.4f) * (1.0f - crevice_any);
    float l_sig   = l_macro * 0.55f + l_med * 0.35f + l_crust * 0.20f;
    float lichen  = smoothstep(0.61f, 0.68f, l_sig) * shelf;

    float h = 0.14f
            + 0.34f * ledge
            + 0.22f * macro_band
            + 0.24f * block1
            + 0.11f * block2
            + 0.10f * cleave
            + 0.065f * grain
            + 0.018f * micro
            - 0.24f * bed_seam1
            - 0.09f * bed_seam2
            - 0.20f * fiss1
            - 0.18f * xjoint
            - 0.085f * fiss2
            - 0.055f * hcrack
            + 0.016f * quartz
            + 0.026f * lichen * (0.45f + 0.55f * l_crust);
    h = clamp(h, 0.0f, 1.0f);

    MatSample out;
    out.height = h;
    out.albedo = float3(0.0f);
    out.rough  = 0.78f;
    out.ao     = 1.0f;

    if (kColor) {
        /* Dramatic cool-blue-slate, pale alpine granite & warm-ochre mineral bands. */
        float3 slate_deep = float3(0.042f, 0.052f, 0.068f);
        float3 slate_blue = float3(0.098f, 0.116f, 0.142f);
        float3 gran_pale  = float3(0.235f, 0.228f, 0.214f);
        float3 ochre_band = float3(0.225f, 0.168f, 0.108f);
        float3 iron_stain = float3(0.205f, 0.118f, 0.058f);

        float band_hi = clamp(0.45f * macro_band + 0.35f * st1 + 0.20f * st2, 0.0f, 1.0f);
        float3 col = mix(slate_deep, slate_blue, smoothstep(0.14f, 0.65f, band_hi));

        /* Alternating warm-ochre vs cool-slate geological strata banding. */
        float min_band = 0.5f + 0.5f * sin((wd.y * 4.0f + bed_warp * 0.7f) * kPbrTwoPi);
        float warm_m   = smoothstep(0.42f, 0.86f, min_band * 0.65f + macro_band * 0.45f);
        col = mix(col, ochre_band, warm_m * 0.56f);

        /* Pale chiseled granite highlights on bold protruding slabs & ledge crests. */
        float gran_m = smoothstep(0.40f, 0.88f, 0.45f * st1 + 0.35f * v1.id + 0.30f * plane1);
        col = mix(col, gran_pale, gran_m * 0.62f);

        /* Subtle per-slab & fine-lamination tonal shift. */
        col *= mix(0.80f, 1.20f, 0.45f * v1.id + 0.30f * st3 + 0.25f * cleave);
        col *= mix(0.90f, 1.10f, v2.id * frac_zone + 0.5f * (1.0f - frac_zone));

        /* Warm ochre-iron mineral staining bleeding along bedding seams. */
        float stain_m = smoothstep(0.36f, 0.74f, pbr_fbm_p(wm, int2(3, 6), 2, 1801u, 0.5f));
        float seam_halo = 1.0f - smoothstep(0.0f, 0.24f, min(f_dip1, 1.0f - f_dip1));
        col = mix(col, iron_stain, seam_halo * stain_m * 0.52f);

        /* Crystalline micro-grain & subtle mica sparkle. */
        col *= mix(0.82f, 1.18f, grain);
        float mica = smoothstep(0.93f, 0.99f, micro);
        col = mix(col, float3(0.48f, 0.47f, 0.44f), mica * 0.50f);

        /* Sparse pale quartz veins. */
        col = mix(col, float3(0.46f, 0.44f, 0.40f), quartz * 0.72f);

        /* Crisp pale-sage & alpine-gold lichen rosettes. */
        float l_hue = pbr_fbm_p(uv, 7, 2, 1861u, 0.5f);
        float3 l_sage = float3(0.165f, 0.228f, 0.132f);
        float3 l_gold = float3(0.268f, 0.212f, 0.056f);
        float3 l_col  = mix(l_sage, l_gold, smoothstep(0.38f, 0.68f, l_hue));
        l_col *= mix(0.76f, 1.22f, l_crust);
        col = mix(col, l_col, lichen * 0.88f);

        /* Deep darkened bedding undercuts, fractures & hairline cracks. */
        float f_all = clamp(bed_seam1 * 0.95f + bed_seam2 * 0.45f + fiss1 * 0.90f
                            + xjoint * 0.88f + fiss2 * 0.58f + hcrack * 0.48f, 0.0f, 1.0f);
        col = mix(col, float3(0.018f, 0.020f, 0.025f), f_all * 0.84f);

        /* Roughness contrast: cleaved slate, dusty ochre, quartz, mica & matte lichen. */
        float rough = mix(0.54f, 0.84f, 0.50f * grain + 0.30f * warm_m + 0.20f * (1.0f - v1.cell_rand.y));
        rough = mix(rough, 0.36f, quartz * 0.80f);
        rough = mix(rough, 0.24f, mica * 0.75f);
        rough = mix(rough, 0.92f, lichen * 0.88f);
        rough = mix(rough, 0.96f, f_all * 0.80f);

        /* Deep crevice AO in strata undercuts and jagged fractures. */
        float ao = mix(0.46f, 1.0f, smoothstep(0.12f, 0.76f, h));
        ao *= 1.0f - 0.72f * bed_seam1;
        ao *= 1.0f - 0.30f * bed_seam2;
        ao *= 1.0f - 0.68f * fiss1;
        ao *= 1.0f - 0.62f * xjoint;
        ao *= 1.0f - 0.40f * fiss2;
        ao *= 1.0f - 0.28f * hcrack;

        out.albedo = clamp(col, 0.015f, 0.85f);
        out.rough  = pbr_clamp_rough(rough);
        out.ao     = clamp(ao, 0.10f, 1.0f);
    }
    return out;
}

/* ============================================================================
 * 5. Layer 3: PBR_MAT_MOSS
 * ============================================================================ */

/* Smooth-max helper for coalescing soft puffy moss cushions (zero sharp borders). */
static inline float moss_smax(float a, float b, float k) {
    float h = clamp(0.5f + 0.5f * (b - a) / k, 0.0f, 1.0f);
    return mix(a, b, h) + k * h * (1.0f - h);
}

/* Periodic 3x3 overlapping soft rounded cushion-moss mounds.
 * Returns float2(height [0, 1], smoothly-blended per-mound hue [0, 1]).
 * Center in [0.14, 0.86], r_max <= 1.05 < 1.14 => zero 3x3 clipping or seams. */
static inline float2 moss_mounds_p(float2 uv, int period, uint seed,
                                   float r_min, float r_max,
                                   float h_min, float h_max,
                                   float k_smooth, float density) {
    float2 p   = uv * float(period);
    int2   n   = int2(floor(p));
    float2 f   = p - float2(n);
    int2   per = int2(period);

    float h_acc = 0.0f;
    float c_num = 0.0f;
    float c_den = 1e-4f;

    for (int j = -1; j <= 1; ++j) {
        for (int i = -1; i <= 1; ++i) {
            int2   g  = int2(i, j);
            float4 rh = pbr_hash24_p(n + g, per, seed);
            if (rh.w > density) continue;
            float2 o  = 0.14f + 0.72f * rh.xy;
            float2 d  = float2(g) + o - f;
            float  r  = mix(r_min, r_max, rh.z);
            float  q2 = dot(d, d) / (r * r);
            if (q2 >= 1.0f) continue;
            /* Plump C2-smooth rounded cushion dome (1 - q^2)^2, lifted gently. */
            float t    = 1.0f - q2;
            float dome = t * t * (0.65f + 0.35f * t);
            float mh   = mix(h_min, h_max, fract(rh.z * 7.13f + rh.w * 3.71f));
            float val  = dome * mh;
            h_acc = moss_smax(h_acc, val, k_smooth);
            float w = val * val + 1e-5f;
            c_num += fract(rh.x * 5.31f + rh.z * 11.17f) * w;
            c_den += w;
        }
    }
    return float2(clamp(h_acc, 0.0f, 1.0f), c_num / c_den);
}

template <bool kColor>
static inline MatSample eval_moss(float2 uv) {
    /* 1. Strong 2-octave periodic FBM domain warp for lush organic flow. */
    float2 w1 = pbr_warp2_p(uv, 3, 2003u, 0.115f, 2);
    float2 w2 = pbr_warp2_p(w1, 8, 2027u, 0.048f, 2);
    float2 w3 = pbr_warp2_p(w2, 18, 2053u, 0.016f, 2);

    float macro = pbr_fbm_p(w1, 3, 3, 2039u, 0.54f);
    float swell = pbr_fbm_p(w2, 7, 3, 2069u, 0.55f);

    /* 2. Three overlapping scales of soft rounded puffy mounds (NO Voronoi borders!). */
    float2 m1 = moss_mounds_p(w1, 4,  2081u, 0.58f, 0.98f, 0.50f, 1.00f, 0.14f, 0.88f);
    float2 m2 = moss_mounds_p(w2, 9,  2113u, 0.52f, 0.92f, 0.45f, 0.98f, 0.12f, 0.90f);
    float2 m3 = moss_mounds_p(w3, 19, 2153u, 0.48f, 0.88f, 0.40f, 0.94f, 0.10f, 0.92f);

    /* Coalesce broad hummocks & fluffy sub-cushions, leaving soft irregular hollows. */
    float bed = 0.18f * macro
              + 0.10f * swell
              + 0.46f * m1.x
              + 0.32f * m2.x * (0.38f + 0.62f * m1.x)
              + 0.20f * m3.x * (0.32f + 0.68f * max(m1.x, m2.x));
    bed = clamp(bed, 0.0f, 1.0f);

    /* 3. Dense fine velvety micro-tuft & gametophyte pile noise (gentle warp so tufts stay plush, not streaked). */
    float2 wt = pbr_warp2_p(uv, 12, 2179u, 0.014f, 2);
    PbrVoronoi t1 = pbr_voronoi_fast_p(wt, 46, 2203u, 0.90f);
    float tuft1   = 1.0f - smoothstep(0.0f, 0.78f, t1.f1);
    tuft1         = powr(max(tuft1, 0.0f), 0.62f);

    PbrVoronoi t2 = pbr_voronoi_fast_p(wt, 96, 2243u, 0.90f);
    float tuft2   = 1.0f - smoothstep(0.0f, 0.80f, t2.f1);

    float fuzz1 = pbr_vnoise_p(uv, 160, 2293u);
    float fuzz2 = pbr_vnoise_p(uv, 256, 2311u);
    float fuzz  = fuzz1 * 0.62f + fuzz2 * 0.38f;

    /* Clustered tiny warm-amber sporophyte tips on sunlit cushion crowns. */
    float spore_zone = smoothstep(0.42f, 0.78f, pbr_fbm_p(uv, 5, 2, 2333u, 0.5f));
    float spore = smoothstep(0.935f, 0.990f, t2.id)
                * smoothstep(0.40f, 0.0f, t2.f1)
                * smoothstep(0.46f, 0.78f, bed)
                * spore_zone;

    float crown_w = smoothstep(0.10f, 0.58f, bed);
    float h = 0.05f
            + 0.66f * bed
            + 0.14f * tuft1 * (0.30f + 0.70f * crown_w)
            + 0.095f * tuft2 * (0.35f + 0.65f * crown_w)
            + 0.048f * fuzz
            + 0.048f * spore;
    h = clamp(h, 0.0f, 1.0f);

    MatSample out;
    out.height = h;
    out.albedo = float3(0.0f);
    out.rough  = 0.90f;
    out.ao     = 1.0f;

    if (kColor) {
        /* Soft irregular damp-forest crevices (no straight polygon borders!). */
        float hollow = 1.0f - smoothstep(0.12f, 0.48f, bed + 0.08f * (swell - 0.5f));
        float deep_p = 1.0f - smoothstep(0.04f, 0.24f, bed);

        float3 peat     = float3(0.020f, 0.017f, 0.009f);
        float3 damp_m   = float3(0.015f, 0.042f, 0.011f);
        float3 emerald  = float3(0.032f, 0.126f, 0.022f);
        float3 lush_g   = float3(0.062f, 0.158f, 0.024f);
        float3 olive    = float3(0.105f, 0.168f, 0.024f);
        float3 gold_tip = float3(0.195f, 0.268f, 0.038f);
        float3 sun_tip  = float3(0.265f, 0.295f, 0.052f);

        float hue_var = clamp(m1.y * 0.45f + m2.y * 0.35f + macro * 0.30f, 0.0f, 1.0f);
        float3 mid_c  = mix(emerald, lush_g, smoothstep(0.15f, 0.65f, hue_var));
        mid_c         = mix(mid_c, olive, smoothstep(0.45f, 0.92f, hue_var * 0.7f + m3.y * 0.4f));

        float lift = clamp(0.62f * bed + 0.22f * tuft1 + 0.16f * tuft2 + 0.08f * (fuzz - 0.5f), 0.0f, 1.0f);
        float3 col = mix(damp_m, mid_c, smoothstep(0.16f, 0.62f, lift));

        /* Warm golden-olive sunlit velvety tips on puffy cushion crowns. */
        float tip_m = smoothstep(0.50f, 0.92f, lift) * (0.45f + 0.55f * (tuft1 * 0.5f + tuft2 * 0.5f));
        col = mix(col, gold_tip, tip_m * (0.62f + 0.38f * hue_var));
        float peak_m = smoothstep(0.72f, 0.98f, lift) * tuft2 * smoothstep(0.35f, 0.85f, fuzz1);
        col = mix(col, sun_tip, peak_m * 0.62f);

        /* Fine velvety tuft-to-tuft micro-variation. */
        col *= mix(0.80f, 1.20f, t1.id * 0.40f + t2.id * 0.25f + fuzz * 0.35f);

        /* Tiny warm golden-amber sporophyte flecks on cushion crowns. */
        col = mix(col, float3(0.34f, 0.195f, 0.044f), spore * 0.88f);

        /* Soft damp-forest shadow & sparse dark peat only in deepest pockets. */
        col = mix(col, damp_m * 0.65f, hollow * 0.62f);
        col = mix(col, peat, deep_p * 0.72f);

        /* Damp hollows slightly glossier; velvety fluffy crowns very matte. */
        float rough = mix(0.62f, 0.94f, smoothstep(0.12f, 0.64f, bed));
        rough += (fuzz - 0.5f) * 0.06f - spore * 0.20f;

        float ao = mix(0.18f, 0.98f, smoothstep(0.06f, 0.78f, bed * 0.76f + tuft1 * 0.20f + m3.x * 0.12f));
        ao *= mix(0.74f, 1.0f, tuft2 * 0.7f + fuzz * 0.3f);

        out.albedo = clamp(col, 0.014f, 0.85f);
        out.rough  = pbr_clamp_rough(rough);
        out.ao     = clamp(ao, 0.14f, 1.0f);
    }
    return out;
}

/* ============================================================================
 * 6. Layer 4: PBR_MAT_POND_SAND
 * ============================================================================ */

static inline float3 river_cobble_color(float id, float v) {
    float3 slate      = float3(0.068f, 0.082f, 0.102f);
    float3 ochre      = float3(0.275f, 0.182f, 0.082f);
    float3 cream      = float3(0.410f, 0.355f, 0.265f);
    float3 terracotta = float3(0.265f, 0.108f, 0.068f);
    float3 olive_grey = float3(0.115f, 0.130f, 0.095f);
    float3 basalt     = float3(0.045f, 0.048f, 0.054f);

    float3 c;
    if      (id < 0.20f) c = mix(slate, basalt, id * 5.0f);
    else if (id < 0.40f) c = mix(ochre, cream, (id - 0.20f) * 5.0f);
    else if (id < 0.58f) c = mix(terracotta, ochre, (id - 0.40f) / 0.18f);
    else if (id < 0.78f) c = mix(olive_grey, slate, (id - 0.58f) * 5.0f);
    else                 c = mix(cream, olive_grey, (id - 0.78f) / 0.22f);
    return c * mix(0.82f, 1.16f, v);
}

template <bool kColor>
static inline MatSample eval_pond_sand(float2 uv) {
    /* 1. Sweeping asymmetric water-carved sand ripples with subtle bifurcation. */
    float rw1 = pbr_fbm_s_p(uv, 3, 2, 3001u, 0.5f);
    float rw2 = pbr_fbm_s_p(uv, 6, 2, 3041u, 0.5f);
    float rip1 = skew_wave01(uv.y * 9.0f  + rw1 * 1.15f + rw2 * 0.30f, 0.32f);
    float rip2 = skew_wave01(uv.y * 13.0f - rw1 * 0.75f + rw2 * 0.42f, 0.26f);
    float bif  = smoothstep(0.30f, 0.70f, pbr_fbm_p(uv, 4, 2, 3083u, 0.5f));
    float ripple = mix(rip1, 0.55f * rip1 + 0.45f * rip2, bif * 0.55f);
    ripple = powr(max(ripple, 1e-5f), 0.82f);

    /* 2. Fine sparkling wet quartz-sand grain. */
    float macro = pbr_fbm_p(uv, 3, 2, 3119u, 0.5f);
    float sg1   = pbr_vnoise_p(uv, 64, 3163u);
    float sg2   = pbr_vnoise_p(uv, 128, 3203u);
    float sg3   = pbr_vnoise_p(uv, 256, 3251u);
    float sand_h = 0.14f + 0.10f * macro + 0.20f * ripple
                   + 0.022f * sg1 + 0.016f * sg2 + 0.010f * sg3;

    /* 3. Three overlapping layers of smooth rounded river cobbles (bank-masked). */
    PebbleHit c_lg = scatter_pebbles(uv, 7,  3301u, 0.68f, 0.24f, 0.44f,
                                     0.34f, 0.60f, 0.40f, 0.10f, 0.16f,
                                     3, 3347u, 0.72f);
    PebbleHit c_md = scatter_pebbles(uv, 14, 3391u, 0.74f, 0.20f, 0.38f,
                                     0.20f, 0.40f, 0.43f, 0.10f, 0.14f,
                                     3, 3347u, 0.62f);
    PebbleHit c_sm = scatter_pebbles(uv, 28, 3449u, 0.70f, 0.16f, 0.32f,
                                     0.10f, 0.22f, 0.46f, 0.08f, 0.10f,
                                     3, 3347u, 0.45f);

    float embed = 0.18f + 0.10f * macro + 0.08f * ripple;
    float h_lg  = c_lg.h > 0.0f ? (embed + c_lg.h + 0.06f) : -1.0f;
    float h_md  = c_md.h > 0.0f ? (embed + c_md.h + 0.05f) : -1.0f;
    float h_sm  = c_sm.h > 0.0f ? (sand_h - 0.02f + c_sm.h) : -1.0f;

    float rim = max(c_lg.rim * 0.92f, max(c_md.rim * 0.72f, c_sm.rim * 0.45f));
    float h_sand_dep = sand_h - 0.025f * c_lg.rim - 0.015f * c_md.rim;

    float h   = h_sand_dep;
    uint  win = 0u;
    if (h_sm > h) { h = h_sm; win = 3u; }
    if (h_md > h) { h = h_md; win = 2u; }
    if (h_lg > h) { h = h_lg; win = 1u; }
    h = clamp(h, 0.0f, 1.0f);

    MatSample out;
    out.height = h;
    out.albedo = float3(0.0f);
    out.rough  = 0.38f;
    out.ao     = 1.0f;

    if (kColor) {
        /* Damp shoreline sand: darker & glossier in wet troughs, warmer on crests. */
        float3 sand_wet   = float3(0.145f, 0.112f, 0.068f);
        float3 sand_crest = float3(0.285f, 0.228f, 0.142f);
        float3 col = mix(sand_wet, sand_crest, smoothstep(0.18f, 0.88f, ripple));
        col *= mix(0.86f, 1.14f, 0.45f * sg1 + 0.35f * sg2 + 0.20f * sg3);

        /* Tiny pale quartz & dark mica sand flecks. */
        float q_spark = smoothstep(0.92f, 0.99f, sg3);
        float m_dark  = 1.0f - smoothstep(0.02f, 0.08f, sg3);
        col = mix(col, float3(0.48f, 0.44f, 0.36f), q_spark * 0.45f);
        col = mix(col, float3(0.06f, 0.055f, 0.05f), m_dark * 0.35f);

        /* Wet meniscus darkening around cobbles. */
        col *= 1.0f - 0.32f * rim;

        float rough = mix(0.20f, 0.58f, smoothstep(0.15f, 0.88f, ripple));
        rough = mix(rough, 0.16f, rim * 0.65f);
        rough = mix(rough, 0.10f, q_spark * 0.70f);
        rough += (sg2 - 0.5f) * 0.06f;

        float ao = mix(0.72f, 0.98f, ripple);
        ao *= 1.0f - 0.58f * rim;

        if (win >= 1u) {
            PebbleHit ch = (win == 1u) ? c_lg : ((win == 2u) ? c_md : c_sm);
            float3 cc = river_cobble_color(ch.id, ch.rand.x);

            /* Smooth sedimentary banding / pale quartz stripe on select cobbles. */
            float band_coord = ch.local.x * 0.8f + ch.local.y * 0.6f + ch.rand.y * 3.0f;
            float band = 0.5f + 0.5f * sin(band_coord * 9.0f);
            cc *= mix(0.88f, 1.12f, band * 0.65f);
            float stripe_on = smoothstep(0.68f, 0.78f, ch.rand.y);
            float stripe = (1.0f - smoothstep(0.0f, 0.09f, abs(ch.local.y - (ch.rand.x - 0.5f) * 0.6f)))
                           * stripe_on;
            cc = mix(cc, float3(0.46f, 0.43f, 0.38f), stripe * 0.65f);

            /* Fine wet-stone speckle & subtle darker wet rim. */
            cc *= mix(0.92f, 1.08f, sg2);
            float wet_rim = smoothstep(0.70f, 1.0f, ch.rn);
            cc *= 1.0f - 0.24f * wet_rim;

            /* Glossy wet river-cobble sheen! */
            float cr  = mix(0.14f, 0.30f, ch.rand.y) + (sg1 - 0.5f) * 0.05f;
            float cao = mix(0.99f, 0.28f, smoothstep(0.68f, 1.0f, ch.rn));
            float bl  = smoothstep(0.0f, 0.024f, h - h_sand_dep);
            col   = mix(col, cc, bl);
            rough = mix(rough, cr, bl);
            ao    = mix(ao, cao, bl);
        }

        out.albedo = clamp(col, 0.02f, 0.85f);
        out.rough  = pbr_clamp_rough(rough);
        out.ao     = clamp(ao, 0.16f, 1.0f);
    }
    return out;
}

/* ============================================================================
 * 7. Layer 5: PBR_MAT_SNOW
 * ============================================================================ */

template <bool kColor>
static inline MatSample eval_snow(float2 uv) {
    /* 1. Broad powdery drifts & shallow concave wind-scoops. */
    float2 wuv   = pbr_warp2_p(uv, int2(3, 3), 4001u, 0.055f, 2);
    float  macro = pbr_fbm_p(wuv, int2(3, 4), 3, 4049u, 0.5f);
    PbrVoronoi sc = pbr_voronoi_fast_p(wuv, int2(4, 6), 4091u, 0.85f);
    float  scoop = smoothstep(0.0f, 0.85f, sc.f1);

    /* 2. Sweeping wind-carved asymmetric sastrugi ridges. */
    float sw1  = pbr_fbm_s_p(uv, int2(2, 4), 2, 4129u, 0.5f);
    float sw2  = pbr_fbm_s_p(uv, int2(4, 8), 2, 4177u, 0.5f);
    float sas1 = skew_wave01(uv.y * 6.0f  + sw1 * 1.10f + sw2 * 0.25f, 0.42f);
    float sas2 = skew_wave01(uv.y * 13.0f + sw1 * 0.85f - sw2 * 0.35f, 0.36f);
    /* Crisp knife-soft sastrugi crest via ridged anisotropic multifractal. */
    float ridge = pbr_ridged_p(wuv, int2(3, 9), 3, 4219u, 1.9f, 0.50f);

    /* 3. Secondary fine wind-ripples & fluted scour streaks. */
    float flute  = pbr_fbm_p(wuv, int2(6, 28), 3, 4261u, 0.52f);
    float streak = pbr_gnoise01_p(wuv, int2(10, 64), 4327u);

    /* 4. Granular sintered snow-crystal crust + sparse glint facets. */
    float cr1 = pbr_vnoise_p(uv, 64, 4373u);
    float cr2 = pbr_vnoise_p(uv, 128, 4421u);
    float cr3 = pbr_vnoise_p(uv, 256, 4463u);
    float glint = max(smoothstep(0.968f, 0.996f, cr2),
                      smoothstep(0.972f, 0.998f, cr3));

    float h = 0.08f
            + 0.20f * macro
            + 0.08f * scoop
            + 0.26f * powr(max(sas1, 1e-5f), 0.78f)
            + 0.12f * sas2
            + 0.16f * ridge
            + 0.06f * flute
            + 0.022f * streak
            + 0.016f * cr1
            + 0.012f * cr2
            + 0.008f * glint;
    h = clamp(h, 0.0f, 1.0f);

    MatSample out;
    out.height = h;
    out.albedo = float3(0.0f);
    out.rough  = 0.65f;
    out.ao     = 1.0f;

    if (kColor) {
        /* Crisp cool-white albedo with subtle glacial-blue SSS tint in hollows. */
        float3 hollow_c = float3(0.70f, 0.77f, 0.87f);
        float3 mid_c    = float3(0.80f, 0.84f, 0.90f);
        float3 crest_c  = float3(0.87f, 0.895f, 0.93f);

        float3 col = mix(hollow_c, mid_c, smoothstep(0.20f, 0.62f, h));
        col = mix(col, crest_c, smoothstep(0.55f, 0.92f, 0.55f * h + 0.45f * ridge));
        col *= mix(0.97f, 1.02f, 0.5f * cr1 + 0.5f * cr2);

        /* Wind-packed icy glaze on exposed sastrugi crests vs soft powder hollows. */
        float glaze = smoothstep(0.52f, 0.90f, 0.55f * sas1 + 0.45f * ridge)
                      * smoothstep(0.30f, 0.75f, macro);
        float rough = mix(0.74f, 0.34f, glaze);
        rough += (cr1 - 0.5f) * 0.10f + (flute - 0.5f) * 0.08f;
        /* Crisp icy micro-sparkle dips! */
        rough = mix(rough, 0.07f, glint);

        /* Gentle AO: snow has strong multiple scattering (never muddy black). */
        float ao = mix(0.74f, 1.0f, smoothstep(0.12f, 0.82f, h));

        out.albedo = clamp(col, 0.50f, 0.94f);
        out.rough  = pbr_clamp_rough(rough);
        out.ao     = clamp(ao, 0.70f, 1.0f);
    }
    return out;
}

/* ============================================================================
 * 8. Unified Dispatcher & Multi-Scale Normal + Laplacian Cavity AO
 * ============================================================================ */

static inline float eval_terrain_height(uint layer, float2 uv) {
    float2 u = pbr_wrap_uv(uv);
    switch (layer) {
        case PBR_MAT_MEADOW_GRASS: return eval_meadow_grass<false>(u).height;
        case PBR_MAT_DIRT_PATH:    return eval_dirt_path<false>(u).height;
        case PBR_MAT_CLIFF_ROCK:   return eval_cliff_rock<false>(u).height;
        case PBR_MAT_MOSS:         return eval_moss<false>(u).height;
        case PBR_MAT_POND_SAND:    return eval_pond_sand<false>(u).height;
        default:                   return eval_snow<false>(u).height;
    }
}

static inline MatSample eval_terrain_full(uint layer, float2 uv) {
    float2 u = pbr_wrap_uv(uv);
    switch (layer) {
        case PBR_MAT_MEADOW_GRASS: return eval_meadow_grass<true>(u);
        case PBR_MAT_DIRT_PATH:    return eval_dirt_path<true>(u);
        case PBR_MAT_CLIFF_ROCK:   return eval_cliff_rock<true>(u);
        case PBR_MAT_MOSS:         return eval_moss<true>(u);
        case PBR_MAT_POND_SAND:    return eval_pond_sand<true>(u);
        default:                   return eval_snow<true>(u);
    }
}

kernel void pbr_bake_terrain(
    texture2d_array<float, access::write> out_albedo_ao [[texture(0)]],
    texture2d_array<float, access::write> out_nrm_rh    [[texture(1)]],
    constant uint&                        layer         [[buffer(0)]],
    uint2                                 gid           [[thread_position_in_grid]])
{
    uint w = out_albedo_ao.get_width();
    uint h = out_albedo_ao.get_height();
    if (gid.x >= w || gid.y >= h || layer > PBR_MAT_SNOW) {
        return;
    }

    float2 inv_res = 1.0f / float2(float(w), float(h));
    float2 uv      = (float2(gid) + 0.5f) * inv_res;

    MatSample c = eval_terrain_full(layer, uv);

    /* Exact periodic central finite differences at 1-texel step. */
    float ex = inv_res.x;
    float ey = inv_res.y;
    float h_px = eval_terrain_height(layer, uv + float2( ex, 0.0f));
    float h_nx = eval_terrain_height(layer, uv + float2(-ex, 0.0f));
    float h_py = eval_terrain_height(layer, uv + float2(0.0f,  ey));
    float h_ny = eval_terrain_height(layer, uv + float2(0.0f, -ey));

    float dh_du = (h_px - h_nx) * (0.5f * float(w));
    float dh_dv = (h_py - h_ny) * (0.5f * float(h));

    /* Meso-scale diagonal Laplacian (5-texel radius) for rich crevice AO & edge wear. */
    float2 e2   = inv_res * 5.0f;
    float  h_d0 = eval_terrain_height(layer, uv + float2( e2.x,  e2.y));
    float  h_d1 = eval_terrain_height(layer, uv + float2(-e2.x,  e2.y));
    float  h_d2 = eval_terrain_height(layer, uv + float2( e2.x, -e2.y));
    float  h_d3 = eval_terrain_height(layer, uv + float2(-e2.x, -e2.y));

    /* Positive Laplacian = concave valley/cavity; negative = convex ridge/edge. */
    float lap_fine = 0.25f * (h_px + h_nx + h_py + h_ny) - c.height;
    float lap_meso = 0.25f * (h_d0 + h_d1 + h_d2 + h_d3) - c.height;

    /* Per-material sculpted bump height (in tile-width units), cavity & edge wear. */
    float bump_h    = 0.036f;
    float cav_fine  = 4.5f;
    float cav_meso  = 3.2f;
    float edge_wear = 0.0f;
    float ao_floor  = 0.14f;

    switch (layer) {
        case PBR_MAT_MEADOW_GRASS:
            bump_h = 0.022f; cav_fine = 2.1f; cav_meso = 1.6f; edge_wear = 0.10f; ao_floor = 0.20f;
            break;
        case PBR_MAT_DIRT_PATH:
            bump_h = 0.052f; cav_fine = 5.2f; cav_meso = 3.6f; edge_wear = 0.10f; ao_floor = 0.15f;
            break;
        case PBR_MAT_CLIFF_ROCK:
            bump_h = 0.072f; cav_fine = 6.6f; cav_meso = 4.8f; edge_wear = 0.28f; ao_floor = 0.10f;
            break;
        case PBR_MAT_MOSS:
            bump_h = 0.046f; cav_fine = 4.6f; cav_meso = 3.6f; edge_wear = 0.10f; ao_floor = 0.14f;
            break;
        case PBR_MAT_POND_SAND:
            bump_h = 0.048f; cav_fine = 5.0f; cav_meso = 3.5f; edge_wear = 0.06f; ao_floor = 0.15f;
            break;
        case PBR_MAT_SNOW:
            bump_h = 0.054f; cav_fine = 1.8f; cav_meso = 1.6f; edge_wear = 0.04f; ao_floor = 0.68f;
            break;
        default:
            break;
    }

    float3 nrm = clamp_tangent_nrm(pbr_normal_from_grad(dh_du, dh_dv, bump_h), 0.08f);

    float cav = clamp(max(lap_fine, 0.0f) * cav_fine + max(lap_meso, 0.0f) * cav_meso, 0.0f, 0.65f);
    float ao  = clamp(c.ao * (1.0f - cav), ao_floor, 1.0f);

    /* Subtle convex-ridge edge wear / highlight (especially crisp on cliff rock). */
    float convex = clamp(max(-lap_fine, 0.0f) * 3.5f + max(-lap_meso, 0.0f) * 2.5f, 0.0f, 1.0f);
    float3 albedo = c.albedo * (1.0f + convex * edge_wear);
    if (layer == PBR_MAT_CLIFF_ROCK) {
        albedo = mix(albedo, float3(0.30f, 0.29f, 0.27f), convex * 0.22f);
    }

    float3 srgb = pbr_linear_to_srgb(clamp(albedo, 0.0f, 1.0f));
    float2 n_rg = pbr_pack_nrm(nrm);
    float  rgh  = pbr_clamp_rough(c.rough);
    float  hgt  = clamp(c.height, 0.0f, 1.0f);

    out_albedo_ao.write(float4(srgb, ao), gid, layer);
    out_nrm_rh.write(float4(n_rg, rgh, hgt), gid, layer);
}

/* ============================================================================
 * 9. Auxiliary Baker: pbr_bake_detail (512x512 tileable micro-grain)
 *    RG = tangent normal xy*0.5+0.5, B = micro-roughness offset (0.5 center),
 *    A  = micro-AO [0.65, 1.0]
 * ============================================================================ */

static inline float eval_detail_height(float2 uv) {
    float2 u   = pbr_wrap_uv(uv);
    float  f1  = pbr_fbm_p(u, 16, 4, 7001u, 0.58f);
    float  g1  = pbr_vnoise_p(u, 128, 7079u);
    PbrVoronoi pit = pbr_voronoi_fast_p(u, 40, 7127u, 0.88f);
    float  p_h = smoothstep(0.0f, 0.42f, pit.f1);
    return 0.55f * f1 + 0.25f * p_h + 0.20f * g1;
}

kernel void pbr_bake_detail(
    texture2d<float, access::write> out_detail [[texture(0)]],
    uint2                           gid        [[thread_position_in_grid]])
{
    uint w = out_detail.get_width();
    uint h = out_detail.get_height();
    if (gid.x >= w || gid.y >= h) {
        return;
    }

    float2 inv_res = 1.0f / float2(float(w), float(h));
    float2 uv      = (float2(gid) + 0.5f) * inv_res;

    float hc   = eval_detail_height(uv);
    float h_px = eval_detail_height(uv + float2( inv_res.x, 0.0f));
    float h_nx = eval_detail_height(uv + float2(-inv_res.x, 0.0f));
    float h_py = eval_detail_height(uv + float2(0.0f,  inv_res.y));
    float h_ny = eval_detail_height(uv + float2(0.0f, -inv_res.y));

    float dh_du = (h_px - h_nx) * (0.5f * float(w));
    float dh_dv = (h_py - h_ny) * (0.5f * float(h));
    float3 nrm  = clamp_tangent_nrm(pbr_normal_from_grad(dh_du, dh_dv, 0.012f), 0.20f);

    /* Zero-mean micro-roughness offset centered tightly at 0.5. */
    float r_noise = pbr_fbm_s_p(uv, 24, 3, 7211u, 0.55f);
    float r_off   = clamp(0.5f + 0.22f * r_noise - 0.14f * (hc - 0.52f), 0.10f, 0.90f);

    /* Subtle micro-AO from height & fine Laplacian cavity. */
    float lap = max(0.25f * (h_px + h_nx + h_py + h_ny) - hc, 0.0f);
    float ao  = clamp(mix(0.76f, 1.0f, smoothstep(0.22f, 0.72f, hc)) - lap * 2.2f, 0.65f, 1.0f);

    out_detail.write(float4(pbr_pack_nrm(nrm), r_off, ao), gid);
}

/* ============================================================================
 * 10. Auxiliary Baker: pbr_bake_brdf_lut (256x256 RG16Float GGX Split-Sum)
 *     256 Hammersley samples, height-correlated Smith-GGX, (NdotV, roughness).
 * ============================================================================ */

static inline float2 hammersley_2d(uint i, uint n) {
    float ri = float(reverse_bits(i)) * 2.3283064365386963e-10f; /* / 2^32 */
    return float2((float(i) + 0.5f) / float(n), ri);
}

static inline float3 importance_sample_ggx(float2 xi, float a2) {
    float phi       = kPbrTwoPi * xi.x;
    float denom     = max(1.0f + (a2 - 1.0f) * xi.y, 1e-7f);
    float cos_theta = sqrt(clamp((1.0f - xi.y) / denom, 0.0f, 1.0f));
    float sin_theta = sqrt(max(1.0f - cos_theta * cos_theta, 0.0f));
    return float3(cos(phi) * sin_theta, sin(phi) * sin_theta, cos_theta);
}

kernel void pbr_bake_brdf_lut(
    texture2d<float, access::write> out_lut [[texture(0)]],
    uint2                           gid     [[thread_position_in_grid]])
{
    uint w = out_lut.get_width();
    uint h = out_lut.get_height();
    if (gid.x >= w || gid.y >= h) {
        return;
    }

    float ndotv     = clamp((float(gid.x) + 0.5f) / float(w), 1e-4f, 1.0f);
    float roughness = clamp((float(gid.y) + 0.5f) / float(h), 0.02f, 1.0f);
    float a         = roughness * roughness;
    float a2        = max(a * a, 1e-7f);

    float3 V = float3(sqrt(max(1.0f - ndotv * ndotv, 0.0f)), 0.0f, ndotv);
    float  ggx_v = sqrt(ndotv * ndotv * (1.0f - a2) + a2);

    const uint kSamples = 256u;
    float scale = 0.0f;
    float bias  = 0.0f;

    for (uint i = 0u; i < kSamples; ++i) {
        float2 xi = hammersley_2d(i, kSamples);
        float3 H  = importance_sample_ggx(xi, a2);
        float  vdoth = max(dot(V, H), 0.0f);
        float3 L  = 2.0f * vdoth * H - V;

        float ndotl = L.z;
        float ndoth = H.z;
        if (ndotl > 0.0f && ndoth > 1e-5f) {
            /* Height-correlated Smith-GGX:
             * G_Vis = G2 * VdotH / (NdotH * NdotV)
             *       = 2 * NdotL * VdotH / (NdotH * (NdotL * ggxV + NdotV * ggxL)) */
            float ggx_l = sqrt(ndotl * ndotl * (1.0f - a2) + a2);
            float denom = max(ndoth * (ndotl * ggx_v + ndotv * ggx_l), 1e-6f);
            float g_vis = (2.0f * ndotl * vdoth) / denom;
            float omv   = clamp(1.0f - vdoth, 0.0f, 1.0f);
            float omv2  = omv * omv;
            float fc    = omv2 * omv2 * omv;

            scale += (1.0f - fc) * g_vis;
            bias  += fc * g_vis;
        }
    }

    float inv_n = 1.0f / float(kSamples);
    scale = clamp(scale * inv_n, 0.0f, 1.0f);
    bias  = clamp(bias  * inv_n, 0.0f, 1.0f);

    out_lut.write(float4(scale, bias, 0.0f, 1.0f), gid);
}
