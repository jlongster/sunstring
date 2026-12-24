/*
 * bow v5 — One-Time Startup Foliage Card & Sky IBL Compute Bakers (MSL 3.2)
 *
 * 100% self-contained: all helpers are `static inline` and all tables/constants
 * are `static constant` (zero dependency on pbr_common.h, zero external symbols
 * other than the two compute entry points).
 *
 * Entry points & bindings (16x16 threadgroups):
 *   pbr_bake_foliage :
 *     texture(0) out_albedo_a  texture2d_array<float, access::write> (512x512x4 RGBA8Unorm;
 *                              sampled via RGBA8Unorm_sRGB view — RGB is sRGB-encoded &
 *                              exact-nearest color-dilated across alpha==0; A is linear alpha)
 *     texture(1) out_nrm_rt    texture2d_array<float, access::write> (512x512x4 RGBA8Unorm;
 *                              RG = tangent normal xy*0.5+0.5 (+Y up), B = roughness,
 *                              A = subsurface translucency)
 *     buffer(0)  layer         constant uint& (0=FOL_PINE_BOUGH, 1=FOL_AUTUMN_CLUSTER,
 *                                              2=FOL_WILDFLOWER, 3=FOL_GRASS_REED)
 *
 *   pbr_bake_sky_ibl :
 *     texture(0) out_cube      texturecube<float, access::write> (per-mip view of 128x128
 *                              RGBA16Float, 6 mips: mip 0 sharp .. mip 5 roughness=1.0)
 *     buffer(0)  sun_dir_rough constant float4& (xyz = unit sun dir, w = roughness [0,1])
 *     gid.z                    cube face 0..5 (+X, -X, +Y, -Y, +Z, -Z)
 */

#include <metal_stdlib>
using namespace metal;

static constant float kFolPi    = 3.14159265359f;
static constant float kFolTwoPi = 6.28318530718f;

static constant uint kFolPineBough     = 0u;
static constant uint kFolAutumnCluster = 1u;
static constant uint kFolWildflower    = 2u;
static constant uint kFolGrassReed     = 3u;

/* ============================================================================
 * 1. Self-Contained Hash, Noise, Color & Geometry Helpers
 * ============================================================================ */

static inline float fol_hash11(float p) {
    p = fract(p * 0.1031f);
    p *= p + 33.33f;
    p *= p + p;
    return fract(p);
}

static inline float fol_hash21(float2 p) {
    float3 p3 = fract(float3(p.xyx) * 0.1031f);
    p3 += dot(p3, p3.yzx + 33.33f);
    return fract((p3.x + p3.y) * p3.z);
}

static inline float fol_vnoise(float2 p) {
    float2 i = floor(p);
    float2 f = fract(p);
    float2 u = f * f * (3.0f - 2.0f * f);
    float a = fol_hash21(i);
    float b = fol_hash21(i + float2(1.0f, 0.0f));
    float c = fol_hash21(i + float2(0.0f, 1.0f));
    float d = fol_hash21(i + float2(1.0f, 1.0f));
    return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}

static inline float fol_fbm3(float2 p) {
    float v = 0.0f;
    float a = 0.5f;
    for (int i = 0; i < 3; ++i) {
        v += a * fol_vnoise(p);
        p = p * 2.03f + float2(17.1f, 31.7f);
        a *= 0.5f;
    }
    return v;
}

/* Exact IEC 61966-2-1 linear -> sRGB transfer (for RGBA8Unorm write / _sRGB sample view). */
static inline float fol_lin_to_srgb1(float c) {
    c = clamp(c, 0.0f, 1.0f);
    return (c <= 0.0031308f) ? (c * 12.92f) : (1.055f * pow(c, 1.0f / 2.4f) - 0.055f);
}

static inline float3 fol_linear_to_srgb(float3 c) {
    return float3(fol_lin_to_srgb1(c.x), fol_lin_to_srgb1(c.y), fol_lin_to_srgb1(c.z));
}

/* Convert a UV-space normal (x right, y down, z out) to OpenGL/Metal +Y-up tangent normal. */
static inline float3 fol_make_nrm_uv(float nx_right, float ny_down, float nz_out) {
    float3 n = float3(nx_right, -ny_down, max(nz_out, 0.18f));
    return normalize(n);
}

/* Normalize an already +Y-up tangent normal with a safe positive Z floor. */
static inline float3 fol_safe_nrm(float3 n) {
    n.z = max(n.z, 0.18f);
    return normalize(n);
}

/* Signed distance & closest parameter t along a line segment [a, b], plus signed side. */
struct SegHit {
    float dist;   /* unsigned distance to segment */
    float t;      /* clamped [0, 1] along a -> b */
    float side;   /* signed perpendicular offset (right-hand of dir in UV) */
    float2 dir;   /* unit tangent a -> b */
    float2 perp;  /* unit normal (-dir.y, dir.x) */
};

static inline SegHit fol_seg(float2 p, float2 a, float2 b) {
    float2 ab = b - a;
    float len2 = max(dot(ab, ab), 1e-10f);
    float inv_len = rsqrt(len2);
    float2 dir = ab * inv_len;
    float2 perp = float2(-dir.y, dir.x);
    float2 ap = p - a;
    float t = clamp(dot(ap, ab) / len2, 0.0f, 1.0f);
    float2 diff = ap - ab * t;
    SegHit h;
    h.dist = length(diff);
    h.t = t;
    h.side = dot(diff, perp);
    h.dir = dir;
    h.perp = perp;
    return h;
}

/* Quadratic Bezier evaluation & tangent. */
static inline float2 fol_qbez(float2 p0, float2 p1, float2 p2, float t) {
    float m = 1.0f - t;
    return m * m * p0 + 2.0f * m * t * p1 + t * t * p2;
}

static inline float2 fol_qbez_tan(float2 p0, float2 p1, float2 p2, float t) {
    float2 d = 2.0f * (1.0f - t) * (p1 - p0) + 2.0f * t * (p2 - p1);
    return d * rsqrt(max(dot(d, d), 1e-10f));
}

/* Closest point on a quadratic Bezier via 8-segment polyline (smooth, branch-light, exact enough). */
static inline SegHit fol_qbez_hit(float2 p, float2 p0, float2 p1, float2 p2, int segs) {
    SegHit best;
    best.dist = 1e9f;
    best.t = 0.0f;
    best.side = 0.0f;
    best.dir = float2(0.0f, -1.0f);
    best.perp = float2(1.0f, 0.0f);

    float inv_s = 1.0f / float(segs);
    float2 prev = p0;
    for (int i = 1; i <= segs; ++i) {
        float t1 = float(i) * inv_s;
        float2 cur = fol_qbez(p0, p1, p2, t1);
        float2 ab = cur - prev;
        float len2 = max(dot(ab, ab), 1e-10f);
        float lt = clamp(dot(p - prev, ab) / len2, 0.0f, 1.0f);
        float2 diff = (p - prev) - ab * lt;
        float d2 = dot(diff, diff);
        if (d2 < best.dist) {
            best.dist = d2;
            best.t = (float(i - 1) + lt) * inv_s;
        }
        prev = cur;
    }
    /* One Gauss-Newton refinement step for silky-smooth curvature at 512x512. */
    float2 q = fol_qbez(p0, p1, p2, best.t);
    float2 dq = 2.0f * (1.0f - best.t) * (p1 - p0) + 2.0f * best.t * (p2 - p1);
    float2 ddq = 2.0f * (p2 - 2.0f * p1 + p0);
    float2 r = q - p;
    float num = dot(r, dq);
    float den = dot(dq, dq) + dot(r, ddq);
    if (den > 1e-6f) {
        best.t = clamp(best.t - num / den, 0.0f, 1.0f);
    }
    q = fol_qbez(p0, p1, p2, best.t);
    float2 dir = fol_qbez_tan(p0, p1, p2, best.t);
    float2 perp = float2(-dir.y, dir.x);
    float2 diff = p - q;
    best.dist = length(diff);
    best.side = dot(diff, perp);
    best.dir = dir;
    best.perp = perp;
    return best;
}

/* ============================================================================
 * 2. Back-to-Front Painter Accumulator with Exact-Nearest Color Dilation
 * ============================================================================ */

struct FolAccum {
    float3 col;          /* linear RGB (never mixed with black background!) */
    float3 nrm;          /* +Y-up tangent normal */
    float  rough;
    float  transl;
    float  alpha;        /* linear coverage [0, 1] */

    float  near_d;       /* min signed distance for infinite-radius color dilation */
    float3 near_col;
    float3 near_nrm;
    float  near_rough;
    float  near_transl;
};

static inline FolAccum fol_accum_init(float3 fallback_col, float fallback_rough, float fallback_transl) {
    FolAccum a;
    a.col = fallback_col;
    a.nrm = float3(0.0f, 0.0f, 1.0f);
    a.rough = fallback_rough;
    a.transl = fallback_transl;
    a.alpha = 0.0f;
    a.near_d = 1e6f;
    a.near_col = fallback_col;
    a.near_nrm = float3(0.0f, 0.0f, 1.0f);
    a.near_rough = fallback_rough;
    a.near_transl = fallback_transl;
    return a;
}

/* Update only the exterior dilation hint (used for cheap far-away bounding proxies). */
static inline void fol_hint_near(thread FolAccum& acc, float sd,
                                 float3 col, float3 nrm, float rough, float transl) {
    if (sd < acc.near_d) {
        acc.near_d = sd;
        acc.near_col = col;
        acc.near_nrm = nrm;
        acc.near_rough = rough;
        acc.near_transl = transl;
    }
}

/* Paint a soft contact-AO drop shadow onto already-drawn background elements. */
static inline void fol_shadow(thread FolAccum& acc, float sd, float radius, float strength) {
    if (acc.alpha > 1e-4f && sd < radius) {
        float t = smoothstep(-radius * 0.25f, radius, sd);
        float sh = mix(1.0f - strength, 1.0f, t);
        acc.col *= sh;
    }
}

/* Paint one element back-to-front with ~1.5 px crisp AA and exact-nearest dilation. */
static inline void fol_paint(thread FolAccum& acc, float sd, float aa,
                             float3 col, float3 nrm, float rough, float transl) {
    if (sd < acc.near_d) {
        acc.near_d = sd;
        acc.near_col = col;
        acc.near_nrm = nrm;
        acc.near_rough = rough;
        acc.near_transl = transl;
    }
    float half_aa = aa * 0.5f;
    if (sd >= half_aa) return;

    float cov = smoothstep(half_aa, -half_aa, sd);
    float out_a = cov + acc.alpha * (1.0f - cov);
    if (out_a > 1e-5f) {
        float w = cov / out_a;
        acc.col = mix(acc.col, col, w);
        acc.nrm = mix(acc.nrm, nrm, w);
        acc.rough = mix(acc.rough, rough, w);
        acc.transl = mix(acc.transl, transl, w);
    }
    acc.alpha = out_a;
}

/* Paint a tapered woody twig or stem with cylindrical normal and subtle bark grain. */
static inline void fol_paint_twig(thread FolAccum& acc, float2 uv, float aa,
                                  float2 p0, float2 p1, float2 p2,
                                  float r0, float r1,
                                  float3 col_dark, float3 col_lit,
                                  float rough, float transl, float seed) {
    /* Quick AABB reject for far pixels. */
    float2 bmin = min(min(p0, p1), p2) - r0;
    float2 bmax = max(max(p0, p1), p2) + r0;
    float2 dq = max(max(bmin - uv, uv - bmax), float2(0.0f));
    float box_d = length(dq);
    if (box_d > aa && box_d > acc.near_d + 0.01f) return;

    SegHit h = fol_qbez_hit(uv, p0, p1, p2, 6);
    float rad = mix(r0, r1, pow(h.t, 0.85f));
    float bark = fol_vnoise(float2(h.t * 42.0f + seed * 7.3f, h.side * 160.0f));
    float sd = h.dist - rad * (0.92f + 0.14f * bark);

    float u_cyl = clamp(h.side / max(rad, 1e-4f), -1.0f, 1.0f);
    float nz = sqrt(max(1.0f - u_cyl * u_cyl * 0.78f, 0.12f));
    float2 n_uv = h.perp * (u_cyl * 0.88f) + h.dir * ((bark - 0.5f) * 0.22f);
    float3 nrm = fol_make_nrm_uv(n_uv.x, n_uv.y, nz);

    float shade = 0.62f + 0.38f * (1.0f - abs(u_cyl) * 0.65f);
    float3 col = mix(col_dark, col_lit, clamp(bark * 0.7f + h.t * 0.35f, 0.0f, 1.0f)) * shade;
    fol_paint(acc, sd, aa, col, nrm, rough, transl);
}

/* ============================================================================
 * 3. Layer 0: FOL_PINE_BOUGH
 *    Central woody stem + 8 angled sub-twigs + 4 secondary shoots radiating
 *    from (0.5, 0.96) upward, densely lined with ~450 crisp tapered needles.
 * ============================================================================ */

struct PineShoot {
    float2 p0;
    float2 p1;
    float  r0;
    float  r1;
    float  n_len;      /* peak needle length */
    float  s_start;    /* normalized start along shoot for needles */
    int    pairs;      /* needle pairs per tier (2 tiers = back & front) */
    float  splay;      /* base needle angle from shoot axis (rad) */
    float  sun_bias;   /* 0 = deep inner, 1 = sunlit outer tip */
    float  seed;
};

static constant int kPineShootCount = 13;
static constant PineShoot kPineShoots[kPineShootCount] = {
    /* Lower wide sub-twigs (slightly back/shaded) */
    { float2(0.50f, 0.86f), float2(0.16f, 0.64f), 0.0085f, 0.0026f, 0.118f, 0.10f, 18, 0.76f, 0.55f, 1.1f },
    { float2(0.50f, 0.84f), float2(0.84f, 0.61f), 0.0085f, 0.0026f, 0.118f, 0.10f, 18, 0.74f, 0.62f, 2.3f },
    /* Short lower-outer secondary forks for lush asymmetric fan silhouette */
    { float2(0.32f, 0.74f), float2(0.19f, 0.79f), 0.0045f, 0.0018f, 0.088f, 0.08f, 10, 0.68f, 0.45f, 3.7f },
    { float2(0.68f, 0.72f), float2(0.81f, 0.77f), 0.0045f, 0.0018f, 0.088f, 0.08f, 10, 0.68f, 0.50f, 4.9f },
    /* Mid-lower sub-twigs */
    { float2(0.495f, 0.70f), float2(0.14f, 0.43f), 0.0078f, 0.0024f, 0.116f, 0.08f, 19, 0.72f, 0.72f, 6.1f },
    { float2(0.505f, 0.68f), float2(0.86f, 0.40f), 0.0078f, 0.0024f, 0.116f, 0.08f, 19, 0.70f, 0.78f, 7.4f },
    /* Mid-upper secondary forks */
    { float2(0.31f, 0.56f), float2(0.24f, 0.36f), 0.0042f, 0.0018f, 0.086f, 0.08f, 10, 0.62f, 0.80f, 8.6f },
    { float2(0.69f, 0.54f), float2(0.76f, 0.34f), 0.0042f, 0.0018f, 0.086f, 0.08f, 10, 0.62f, 0.84f, 9.8f },
    /* Upper sub-twigs */
    { float2(0.498f, 0.52f), float2(0.24f, 0.23f), 0.0068f, 0.0022f, 0.106f, 0.08f, 16, 0.64f, 0.86f, 11.2f },
    { float2(0.502f, 0.50f), float2(0.76f, 0.21f), 0.0068f, 0.0022f, 0.106f, 0.08f, 16, 0.64f, 0.90f, 12.5f },
    /* Crown sub-twigs */
    { float2(0.50f, 0.35f), float2(0.36f, 0.14f), 0.0052f, 0.0019f, 0.092f, 0.08f, 12, 0.56f, 0.94f, 13.9f },
    { float2(0.50f, 0.34f), float2(0.64f, 0.13f), 0.0052f, 0.0019f, 0.092f, 0.08f, 12, 0.56f, 0.96f, 15.1f },
    /* Central leader stem (drawn last for crisp forward-facing crown spray) */
    { float2(0.50f, 0.96f), float2(0.50f, 0.12f), 0.0135f, 0.0025f, 0.112f, 0.16f, 24, 0.66f, 0.88f, 17.3f },
};

static inline void fol_pine_needles_tier(thread FolAccum& acc, float2 uv, float aa,
                                         PineShoot sh, int tier, float2 dome_uv) {
    float2 ab = sh.p1 - sh.p0;
    float slen = length(ab);
    float2 dir = ab / max(slen, 1e-5f);
    float2 perp = float2(-dir.y, dir.x);

    float2 rel = uv - sh.p0;
    float s = dot(rel, dir);
    float d = dot(rel, perp);

    float max_reach = sh.n_len * 1.18f + 0.015f;
    float s_clamped = clamp(s, sh.s_start * slen, slen);
    float cap_d = length(float2(s - s_clamped, d));

    /* Linear albedo anchors: deep cool blue-green -> rich forest-green -> warm sage-gold tip. */
    float3 c_deep = float3(0.016f, 0.052f, 0.042f);
    float3 c_mid  = float3(0.038f, 0.128f, 0.046f);
    float3 c_tip  = float3(0.185f, 0.285f, 0.068f);

    if (cap_d > max_reach + aa) {
        /* Cheap dilation proxy for far exterior pixels (corners of the card). */
        float proxy_d = cap_d - sh.n_len * 0.75f;
        float3 pcol = mix(c_mid, c_tip, 0.55f * sh.sun_bias + 0.25f);
        float3 pnrm = fol_make_nrm_uv(dome_uv.x * 0.45f, dome_uv.y * 0.45f, 0.9f);
        fol_hint_near(acc, max(proxy_d, 0.02f), pcol, pnrm, 0.52f, 0.48f);
        return;
    }

    /* Restrict loop to needle indices whose attachment can possibly reach `s`. */
    float s0 = sh.s_start * slen;
    float span = max(slen - s0, 1e-4f);
    int n_pairs = sh.pairs;
    float f_min = ((s - max_reach) - s0) / span * float(n_pairs - 1);
    float f_max = ((s + 0.035f) - s0) / span * float(n_pairs - 1);
    int i0 = max(0, int(floor(f_min)) - 1);
    int i1 = min(n_pairs - 1, int(ceil(f_max)) + 1);

    float tier_f = float(tier); /* 0 = back/under, 1 = mid/front, 2 = top highlight crest */
    for (int i = i0; i <= i1; ++i) {
        float u = float(i) / float(max(n_pairs - 1, 1));
        /* Taper needle length gracefully at the shoot base and apex into a crisp spray. */
        float env = smoothstep(0.0f, 0.22f, u + 0.08f) * mix(1.0f, 0.56f, pow(u, 1.85f));
        int side_count = (tier == 2) ? 1 : 2;
        for (int si = 0; si < side_count; ++si) {
            float sgn = (si == 0) ? -1.0f : 1.0f;
            float h0 = fol_hash11(sh.seed * 31.7f + float(i) * 3.13f + float(si) * 11.7f + tier_f * 47.3f);
            float h1 = fol_hash11(sh.seed * 19.3f + float(i) * 7.91f + float(si) * 5.3f + tier_f * 29.1f);
            float h2 = fol_hash11(sh.seed * 53.1f + float(i) * 1.77f + float(si) * 17.9f + tier_f * 13.7f);

            /* Tier 2 adds a narrower forward-facing crest of needles right over the twig. */
            if (tier == 2) {
                sgn = (h0 < 0.5f) ? -1.0f : 1.0f;
            }

            /* Match the subtle quadratic-Bezier bow of the woody twig. */
            float attach_u = clamp(u + (h0 - 0.5f) * 0.045f, 0.0f, 1.0f);
            float attach_s = s0 + attach_u * span;
            float shoot_t = clamp(attach_s / max(slen, 1e-4f), 0.0f, 1.0f);
            float bow = (sh.p0.y > 0.94f) ? 0.008f : ((sh.p1.x < 0.5f) ? 0.018f : -0.018f);
            float2 base = sh.p0 + dir * attach_s + perp * (bow * 2.0f * shoot_t * (1.0f - shoot_t));

            float ang_base = sh.splay * mix(1.08f, 0.26f, pow(attach_u, 1.55f));
            if (tier == 0) ang_base *= 1.18f;
            if (tier == 2) ang_base *= 0.42f;
            float ang = sgn * (ang_base + (h1 - 0.5f) * 0.28f);

            float nlen = sh.n_len * env * (0.80f + 0.34f * h2);
            if (tier == 0) nlen *= 1.05f;
            if (tier == 2) nlen *= 0.72f;

            float ca = cos(ang);
            float sa = sin(ang);
            float2 ndir = dir * ca + perp * sa;
            float2 nperp = float2(-ndir.y, ndir.x);

            /* Needle-local coords with a gentle forward-sweeping botanical curve. */
            float2 np = uv - base;
            float ns = dot(np, ndir);
            float nt_raw = ns / max(nlen, 1e-4f);
            float nt = clamp(nt_raw, 0.0f, 1.0f);
            float curve = -sgn * (0.0085f + 0.006f * h1) * nt * nt;
            float nd = dot(np, nperp) - curve;

            float end_d = (ns < 0.0f) ? -ns : max(ns - nlen, 0.0f);
            float dist = length(float2(end_d, nd));

            /* Crisp tapered pine needle: lush mip-resilient base, razor-sharp tip. */
            float w_base = (tier == 0) ? 0.0064f : 0.0054f;
            float width = w_base * (1.0f - 0.88f * pow(nt, 1.45f)) * (0.86f + 0.24f * h0);
            float sd = dist - width;

            if (sd > aa && sd > acc.near_d) continue;

            /* Rounded triangular-keel needle normal + subtle forward arch + macro bough dome. */
            float across = clamp(nd / max(width, 1e-4f), -1.0f, 1.0f);
            float2 n_uv = nperp * (across * 0.68f)
                        + ndir * (0.18f * (nt - 0.3f))
                        + dome_uv * 0.42f;
            float nz = (tier == 0) ? 0.68f : ((tier == 1) ? 0.86f : 0.96f);
            float3 nrm = fol_make_nrm_uv(n_uv.x, n_uv.y, nz);

            /* Rich depth-graded botanical color: cool blue-green core -> warm sage-gold tips. */
            float sun_t = clamp(nt * 0.62f + attach_u * 0.34f + (tier_f - 0.6f) * 0.22f
                                + (h2 - 0.5f) * 0.16f, 0.0f, 1.0f) * (0.58f + 0.42f * sh.sun_bias);
            float3 col = mix(c_deep, c_mid, smoothstep(0.0f, 0.58f, sun_t));
            col = mix(col, c_tip, smoothstep(0.48f, 0.98f, sun_t));

            /* Inner-needle AO near attachment and on back tier. */
            float ao = mix(0.48f, 1.0f, smoothstep(0.0f, 0.45f, nt));
            ao *= (tier == 0) ? 0.66f : ((tier == 1) ? 0.90f : 1.04f);
            /* Subtle central ridge highlight along each needle. */
            ao *= mix(0.88f, 1.08f, 1.0f - abs(across));
            col *= ao;

            float rough = mix(0.60f, 0.42f, nt) + (h1 - 0.5f) * 0.06f;
            float transl = mix(0.20f, 0.60f, nt) * (tier == 0 ? 0.72f : 1.0f);

            fol_paint(acc, sd, aa, col, nrm, rough, transl);
        }
    }

    /* Terminal rosette of 5 crisp forward-pointing needles at the shoot apex (tier 1). */
    if (tier == 1 && length(uv - sh.p1) < sh.n_len * 0.85f + aa) {
        for (int k = 0; k < 5; ++k) {
            float fk = (float(k) - 2.0f) / 2.0f; /* -1 .. +1 */
            float hk = fol_hash11(sh.seed * 41.0f + float(k) * 9.7f);
            float ang = fk * 0.46f + (hk - 0.5f) * 0.10f;
            float nlen = sh.n_len * (0.58f - 0.10f * abs(fk)) * (0.88f + 0.22f * hk);
            float2 ndir = dir * cos(ang) + perp * sin(ang);
            float2 nperp = float2(-ndir.y, ndir.x);
            float2 np = uv - (sh.p1 - dir * 0.008f);
            float ns = dot(np, ndir);
            float nt = clamp(ns / max(nlen, 1e-4f), 0.0f, 1.0f);
            float nd = dot(np, nperp);
            float end_d = (ns < 0.0f) ? -ns : max(ns - nlen, 0.0f);
            float width = 0.0037f * (1.0f - 0.90f * pow(nt, 1.3f));
            float sd = length(float2(end_d, nd)) - width;
            float across = clamp(nd / max(width, 1e-4f), -1.0f, 1.0f);
            float2 n_uv = nperp * (across * 0.62f) + ndir * 0.22f + dome_uv * 0.38f;
            float3 nrm = fol_make_nrm_uv(n_uv.x, n_uv.y, 0.90f);
            float3 col = mix(c_mid, c_tip, clamp(0.35f + 0.65f * nt * sh.sun_bias, 0.0f, 1.0f));
            col *= mix(0.72f, 1.08f, nt);
            fol_paint(acc, sd, aa, col, nrm, 0.44f, mix(0.35f, 0.65f, nt));
        }
    }
}

static inline FolAccum fol_eval_pine_bough(float2 uv, float aa) {
    FolAccum acc = fol_accum_init(float3(0.055f, 0.145f, 0.052f), 0.50f, 0.45f);
    float2 dome_uv = clamp((uv - float2(0.50f, 0.56f)) * 1.65f, float2(-1.0f), float2(1.0f));

    /* Pass 1: Back/under needle tier across all shoots (deep cool blue-green volume). */
    for (int i = 0; i < kPineShootCount; ++i) {
        fol_pine_needles_tier(acc, uv, aa, kPineShoots[i], 0, dome_uv);
    }

    /* Pass 2: Dark reddish-brown woody branching stem & sub-twigs. */
    float3 bark_dark = float3(0.045f, 0.024f, 0.014f);
    float3 bark_lit  = float3(0.115f, 0.062f, 0.034f);
    for (int i = 0; i < kPineShootCount; ++i) {
        PineShoot sh = kPineShoots[i];
        float2 mid = 0.5f * (sh.p0 + sh.p1);
        float2 ab = sh.p1 - sh.p0;
        float2 perp = normalize(float2(-ab.y, ab.x));
        float bow = (i == kPineShootCount - 1) ? 0.008f : ((sh.p1.x < 0.5f) ? 0.018f : -0.018f);
        fol_paint_twig(acc, uv, aa, sh.p0, mid + perp * bow, sh.p1,
                       sh.r0, sh.r1, bark_dark, bark_lit, 0.86f, 0.02f, sh.seed);
    }

    /* Pass 3: Mid/front lush forest-green & sunlit-tip needles + apex rosettes. */
    for (int i = 0; i < kPineShootCount; ++i) {
        fol_pine_needles_tier(acc, uv, aa, kPineShoots[i], 1, dome_uv);
    }

    /* Pass 4: Forward-facing highlight crest needles breaking up the twig centerline. */
    for (int i = 0; i < kPineShootCount; ++i) {
        fol_pine_needles_tier(acc, uv, aa, kPineShoots[i], 2, dome_uv);
    }

    return acc;
}

/* ============================================================================
 * 4. Layer 1: FOL_AUTUMN_CLUSTER
 *    Fine branching dark twigs holding 18 overlapping, slightly curled,
 *    5-lobed maple & serrated birch leaves with midribs, lateral veins,
 *    layered AO, and high translucency (~0.75).
 * ============================================================================ */

struct AutumnLeaf {
    float2 base;     /* petiole attachment in UV */
    float  angle;    /* radians: 0 = pointing straight up (-Y in UV), + = clockwise */
    float  scale;    /* leaf length in UV */
    float  aspect;   /* width multiplier */
    int    kind;     /* 0 = 5-lobed maple, 1 = serrated ovate birch */
    float  hue_t;    /* 0 = russet-crimson, 0.35 = burnt-orange, 0.68 = honey-amber, 1 = golden-yellow */
    float  curl;     /* lateral curl [-1, 1] */
    float2 tilt;     /* subtle 3D leaf plane tilt in UV */
    float  ao_base;  /* depth-layer AO multiplier */
    float  seed;
};

static constant int kAutumnLeafCount = 18;
static constant AutumnLeaf kAutumnLeaves[kAutumnLeafCount] = {
    /* --- Back layer (6 leaves: deeper crimson/burnt-orange, framing silhouette) --- */
    { float2(0.36f, 0.66f), -1.18f, 0.27f, 1.02f, 0, 0.08f,  0.22f, float2(-0.32f,  0.10f), 0.70f,  1.3f },
    { float2(0.64f, 0.64f),  1.16f, 0.27f, 1.00f, 0, 0.16f, -0.20f, float2( 0.32f,  0.12f), 0.72f,  2.7f },
    { float2(0.35f, 0.44f), -0.82f, 0.28f, 0.98f, 0, 0.28f,  0.15f, float2(-0.28f, -0.18f), 0.74f,  4.1f },
    { float2(0.65f, 0.42f),  0.80f, 0.28f, 1.04f, 0, 0.12f, -0.24f, float2( 0.28f, -0.16f), 0.74f,  5.5f },
    { float2(0.49f, 0.34f), -0.10f, 0.28f, 1.02f, 0, 0.38f,  0.12f, float2(-0.08f, -0.30f), 0.76f,  6.9f },
    { float2(0.50f, 0.72f),  2.85f, 0.22f, 0.92f, 1, 0.05f, -0.18f, float2( 0.05f,  0.34f), 0.66f,  8.2f },

    /* --- Mid layer (6 leaves: burnt-orange, honey-amber, warm crimson) --- */
    { float2(0.42f, 0.74f), -2.05f, 0.23f, 0.88f, 1, 0.32f,  0.26f, float2(-0.24f,  0.26f), 0.82f,  9.6f },
    { float2(0.58f, 0.73f),  2.02f, 0.23f, 0.90f, 1, 0.46f, -0.22f, float2( 0.24f,  0.24f), 0.82f, 11.0f },
    { float2(0.32f, 0.56f), -1.42f, 0.26f, 1.00f, 0, 0.52f, -0.16f, float2(-0.34f, -0.02f), 0.86f, 12.4f },
    { float2(0.68f, 0.55f),  1.40f, 0.26f, 0.96f, 0, 0.42f,  0.18f, float2( 0.34f, -0.04f), 0.86f, 13.8f },
    { float2(0.43f, 0.38f), -0.46f, 0.29f, 1.02f, 0, 0.66f,  0.14f, float2(-0.18f, -0.26f), 0.88f, 15.2f },
    { float2(0.58f, 0.37f),  0.48f, 0.28f, 0.98f, 0, 0.58f, -0.16f, float2( 0.18f, -0.24f), 0.88f, 16.6f },

    /* --- Front layer (6 leaves: luminous golden-yellow, honey-amber, bright copper) --- */
    { float2(0.44f, 0.64f), -0.92f, 0.25f, 1.00f, 0, 0.76f,  0.20f, float2(-0.20f,  0.06f), 0.96f, 18.0f },
    { float2(0.57f, 0.62f),  0.96f, 0.24f, 0.92f, 1, 0.84f, -0.20f, float2( 0.22f,  0.08f), 0.96f, 19.4f },
    { float2(0.50f, 0.31f),  0.16f, 0.24f, 0.86f, 1, 0.95f,  0.15f, float2( 0.06f, -0.28f), 1.00f, 20.8f },
    { float2(0.41f, 0.51f), -0.34f, 0.26f, 1.02f, 0, 0.90f, -0.14f, float2(-0.14f, -0.12f), 1.00f, 22.2f },
    { float2(0.60f, 0.50f),  0.42f, 0.25f, 1.00f, 0, 0.70f,  0.16f, float2( 0.16f, -0.10f), 1.00f, 23.6f },
    { float2(0.50f, 0.66f), -0.06f, 0.27f, 1.04f, 0, 0.82f,  0.10f, float2( 0.00f, -0.04f), 1.04f, 25.0f },
};

/* Polar radius of a crisp 5-lobed serrated maple leaf centered at palm (0, 0.22). */
static inline float fol_maple_radius(float phi, float seed) {
    float ap = abs(phi);
    /* 5 pointed lobes at 0, 0.76, 1.48 rad. */
    float l0 = exp(-pow(ap / 0.30f, 1.85f)) * 0.78f;
    float l1 = exp(-pow(abs(ap - 0.78f) / 0.28f, 1.85f)) * 0.66f;
    float l2 = exp(-pow(abs(ap - 1.52f) / 0.25f, 1.80f)) * 0.40f;
    /* Subtle secondary shoulder teeth on the 3 main lobes. */
    float s0 = exp(-pow(abs(ap - 0.24f) / 0.09f, 2.0f)) * 0.10f;
    float s1 = exp(-pow(abs(ap - 0.58f) / 0.08f, 2.0f)) * 0.08f;
    float s2 = exp(-pow(abs(ap - 0.98f) / 0.08f, 2.0f)) * 0.08f;

    float core = 0.26f * (1.0f - 0.48f * smoothstep(1.65f, 2.95f, ap));
    float r = core + max(max(l0, l1), l2) * 0.72f + s0 + s1 + s2;

    /* Crisp fine serration along lobe flanks, suppressed in deep sinuses & basal notch. */
    float lobe_mask = smoothstep(0.32f, 0.56f, r) * (1.0f - smoothstep(1.75f, 2.25f, ap));
    float tooth = abs(fract(ap * 4.6f + seed * 0.13f) - 0.5f) * 2.0f;
    r += (tooth - 0.45f) * 0.052f * lobe_mask;

    /* Cordate basal notch around petiole (phi = +-pi). */
    r -= 0.075f * exp(-pow((kFolPi - ap) / 0.38f, 2.0f));
    return max(r, 0.04f);
}

/* Polar radius of a crisp double-serrated ovate birch leaf centered at (0, 0.40). */
static inline float fol_birch_radius(float phi, float seed) {
    float ap = abs(phi);
    /* Acuminate pointed apex at phi=0, plump lower-mid, rounded-wedge base at phi=pi. */
    float apex = 0.22f * exp(-pow(ap / 0.36f, 1.55f));
    float body = 0.38f + 0.06f * cos(ap - 1.25f) - 0.05f * smoothstep(2.1f, 3.14f, ap);
    float r = body + apex;
    float serr_mask = smoothstep(0.10f, 0.32f, ap) * (1.0f - smoothstep(2.35f, 2.95f, ap));
    float t1 = fract(ap * 5.8f + seed * 0.19f);
    float saw = (t1 < 0.72f) ? (t1 / 0.72f) : ((1.0f - t1) / 0.28f);
    r += (saw - 0.45f) * 0.044f * serr_mask;
    return max(r, 0.04f);
}

static inline float3 fol_autumn_palette(float t) {
    t = clamp(t, 0.0f, 1.0f);
    float3 c_crim   = float3(0.24f, 0.036f, 0.020f); /* warm russet-crimson */
    float3 c_orange = float3(0.42f, 0.102f, 0.016f); /* burnt-orange */
    float3 c_amber  = float3(0.56f, 0.225f, 0.022f); /* honey-amber */
    float3 c_gold   = float3(0.64f, 0.405f, 0.036f); /* luminous golden-yellow */
    if (t < 0.34f) return mix(c_crim, c_orange, t / 0.34f);
    if (t < 0.68f) return mix(c_orange, c_amber, (t - 0.34f) / 0.34f);
    return mix(c_amber, c_gold, (t - 0.68f) / 0.32f);
}

static inline void fol_paint_autumn_leaf(thread FolAccum& acc, float2 uv, float aa, AutumnLeaf lf) {
    float ca = cos(lf.angle);
    float sa = sin(lf.angle);
    /* Local frame: lx right, ly forward toward apex (0 = straight up = -Y in UV). */
    float2 fwd = float2(sa, -ca);
    float2 rgt = float2(ca,  sa);

    float2 center_uv = lf.base + fwd * (lf.scale * 0.46f);
    float bound_r = lf.scale * 0.72f;
    float cd = length(uv - center_uv);
    if (cd > bound_r + aa + 0.025f && (cd - bound_r) > acc.near_d + 0.01f) return;

    float2 rel = uv - lf.base;
    float lx = dot(rel, rgt) / (lf.scale * lf.aspect);
    float ly = dot(rel, fwd) / lf.scale;

    /* Subtle organic curl & twist along the leaf length. */
    float ly_c = clamp(ly, 0.0f, 1.1f);
    lx -= lf.curl * ly_c * ly_c * 0.20f;

    float2 palm = (lf.kind == 0) ? float2(0.0f, 0.22f) : float2(0.0f, 0.40f);
    float2 q = float2(lx, ly) - palm;
    if (lf.kind == 1) q.x *= 1.32f; /* slightly sleeker ovate birch proportion */

    float r = length(q);
    float phi = atan2(q.x, q.y);
    float dphi = 0.032f;
    float re, re_p, re_m;
    if (lf.kind == 0) {
        re   = fol_maple_radius(phi, lf.seed);
        re_p = fol_maple_radius(phi + dphi, lf.seed);
        re_m = fol_maple_radius(phi - dphi, lf.seed);
    } else {
        re   = fol_birch_radius(phi, lf.seed);
        re_p = fol_birch_radius(phi + dphi, lf.seed);
        re_m = fol_birch_radius(phi - dphi, lf.seed);
    }
    /* Gradient-normalized polar SDF for uniform ~1.5 px AA on steep lobe flanks & teeth. */
    float dr_dphi = (re_p - re_m) / (2.0f * dphi);
    float slope = dr_dphi / max(r, 0.12f);
    float norm_f = rsqrt(1.0f + min(slope * slope, 14.0f));
    float sd_local = (r - re) * norm_f;
    float sd = sd_local * lf.scale * ((lf.kind == 1) ? 0.86f : 0.96f);

    /* Soft contact-AO drop shadow onto leaves behind this one. */
    float2 sh_off = float2(0.006f, 0.012f);
    float sd_sh = sd - dot(normalize(uv - center_uv + float2(1e-5f)), sh_off) * 0.45f;
    fol_shadow(acc, sd_sh, 0.022f, 0.34f);

    if (sd > aa && sd > acc.near_d) return;

    /* Normalized radial position inside the leaf [0 = palm, 1 = margin]. */
    float rn = clamp(r / max(re, 1e-3f), 0.0f, 1.0f);

    /* Crisp midrib + primary palmate veins + angled secondary lateral veins. */
    float vein = 0.0f;
    float2 vein_grad = float2(0.0f);
    if (lf.kind == 0) {
        /* 5 palmate primary veins radiating from the petiole base (0, 0.10) toward lobe tips. */
        float2 vp = float2(lx, ly - 0.10f);
        float2 lobe_angs[5] = {
            float2(0.0f, 0.88f),
            float2(-0.70f, 0.74f), float2(0.70f, 0.74f),
            float2(-1.34f, 0.46f), float2(1.34f, 0.46f)
        };
        for (int k = 0; k < 5; ++k) {
            float la = lobe_angs[k].x;
            float llen = lobe_angs[k].y;
            float2 vd = float2(sin(la), cos(la));
            float2 vn = float2(cos(la), -sin(la));
            float vs = dot(vp, vd);
            float vt = dot(vp, vn);
            if (vs > -0.02f && vs < llen) {
                float vw = mix(k == 0 ? 0.024f : 0.017f, 0.004f, clamp(vs / llen, 0.0f, 1.0f));
                float pv = 1.0f - smoothstep(0.0f, vw, abs(vt));
                if (pv > vein) {
                    vein = pv;
                    vein_grad = vn * (clamp(vt / max(vw, 1e-4f), -1.0f, 1.0f) * pv);
                }
                /* Angled secondary lateral veins branching off the 3 main lobes. */
                if (k < 3 && abs(vt) < 0.24f && vs > 0.06f) {
                    float lat_coord = (vs - abs(vt) * 0.82f) * 11.5f;
                    float lf_d = abs(fract(lat_coord) - 0.5f);
                    float lv = (1.0f - smoothstep(0.0f, 0.085f, lf_d))
                             * (1.0f - smoothstep(0.04f, 0.22f, abs(vt)))
                             * (1.0f - rn * 0.55f) * 0.55f;
                    if (lv > vein) {
                        vein = lv;
                        float sgn_l = (fract(lat_coord) < 0.5f) ? -1.0f : 1.0f;
                        vein_grad = vd * (sgn_l * lv * 0.65f);
                    }
                }
            }
        }
    } else {
        /* Birch: crisp central midrib + pinnate angled lateral veins. */
        float vw = mix(0.024f, 0.004f, clamp(ly, 0.0f, 1.0f));
        float mv = (ly > -0.02f && ly < 0.96f) ? (1.0f - smoothstep(0.0f, vw, abs(lx))) : 0.0f;
        vein = mv;
        vein_grad = float2(clamp(lx / max(vw, 1e-4f), -1.0f, 1.0f) * mv, 0.0f);

        float lat_coord = (ly - abs(lx) * 0.92f - lx * lx * 0.35f) * 11.0f;
        float lf_d = abs(fract(lat_coord) - 0.5f);
        float lv = (1.0f - smoothstep(0.0f, 0.09f, lf_d)) * (1.0f - rn * 0.45f) * 0.60f;
        if (lv > vein) {
            vein = lv;
            float sgn_l = (fract(lat_coord) < 0.5f) ? -1.0f : 1.0f;
            vein_grad = float2(0.0f, sgn_l * lv * 0.65f);
        }
    }

    /* Sculpted curved-leaf normal: V-fold along midrib + cupped margin curl + vein relief + 3D tilt. */
    float n_micro = fol_vnoise(float2(lx, ly) * 18.0f + lf.seed * 5.1f);
    float v_fold = clamp(lx * 1.45f, -0.55f, 0.55f);
    float cup_y = (rn - 0.45f) * 0.36f + (ly_c - 0.45f) * 0.24f;
    float2 n_local = float2(v_fold, cup_y) + vein_grad * 0.48f + float2(n_micro - 0.5f) * 0.14f;
    /* Transform local (rgt, fwd) normal into UV (right, down). */
    float2 n_uv = rgt * n_local.x + fwd * n_local.y + lf.tilt;
    float3 nrm = fol_make_nrm_uv(n_uv.x, n_uv.y, 0.86f);

    /* Rich organic autumn color variation across the blade. */
    float mottle = fol_fbm3(float2(lx, ly) * 4.5f + float2(lf.seed * 3.7f, lf.seed * 1.9f));
    /* Margins flush slightly deeper crimson/orange; center glows slightly warmer gold. */
    float local_hue = lf.hue_t + (mottle - 0.5f) * 0.24f - smoothstep(0.62f, 1.0f, rn) * 0.14f
                    + (1.0f - rn) * 0.06f;
    float3 col = fol_autumn_palette(local_hue);

    /* Faint lingering olive-gold near the base of the brightest yellow leaves. */
    if (lf.hue_t > 0.78f) {
        float olive_w = (1.0f - smoothstep(0.0f, 0.38f, rn)) * (lf.hue_t - 0.78f) * 1.8f;
        col = mix(col, float3(0.32f, 0.31f, 0.038f), clamp(olive_w, 0.0f, 0.45f));
    }

    /* Warm sunlit pale-amber veins. */
    float3 vein_col = mix(col * 1.32f, float3(0.62f, 0.36f, 0.065f), 0.42f);
    col = mix(col, vein_col, vein * 0.58f);

    /* Tiny occasional autumn russet speckles. */
    float sp = fol_vnoise(float2(lx, ly) * 34.0f + lf.seed * 11.3f);
    col *= mix(1.0f, 0.72f, smoothstep(0.80f, 0.92f, sp) * 0.45f);

    /* Subtle base AO + depth-layer AO + slight edge brightness. */
    float ao = lf.ao_base * mix(0.80f, 1.03f, smoothstep(0.0f, 0.45f, rn));
    col *= ao;

    float rough = mix(0.44f, 0.58f, mottle) + vein * 0.10f;
    float transl = mix(0.76f, 0.38f, vein * 0.75f) * mix(0.88f, 1.06f, rn);

    fol_paint(acc, sd, aa, col, nrm, rough, clamp(transl, 0.15f, 0.86f));
}

static inline FolAccum fol_eval_autumn_cluster(float2 uv, float aa) {
    FolAccum acc = fol_accum_init(float3(0.46f, 0.16f, 0.022f), 0.50f, 0.75f);

    /* Back 6 leaves. */
    for (int i = 0; i < 6; ++i) {
        fol_paint_autumn_leaf(acc, uv, aa, kAutumnLeaves[i]);
    }

    /* Fine branching dark twigs connecting the stem at (0.50, 0.95) into the cluster. */
    float3 tw_dark = float3(0.036f, 0.020f, 0.014f);
    float3 tw_lit  = float3(0.088f, 0.048f, 0.030f);
    fol_paint_twig(acc, uv, aa, float2(0.50f, 0.95f), float2(0.49f, 0.66f), float2(0.50f, 0.30f),
                   0.0085f, 0.0024f, tw_dark, tw_lit, 0.84f, 0.04f, 1.0f);
    fol_paint_twig(acc, uv, aa, float2(0.495f, 0.76f), float2(0.40f, 0.68f), float2(0.32f, 0.56f),
                   0.0052f, 0.0018f, tw_dark, tw_lit, 0.84f, 0.04f, 2.0f);
    fol_paint_twig(acc, uv, aa, float2(0.502f, 0.74f), float2(0.60f, 0.66f), float2(0.68f, 0.55f),
                   0.0052f, 0.0018f, tw_dark, tw_lit, 0.84f, 0.04f, 3.0f);
    fol_paint_twig(acc, uv, aa, float2(0.496f, 0.58f), float2(0.42f, 0.48f), float2(0.35f, 0.42f),
                   0.0042f, 0.0016f, tw_dark, tw_lit, 0.84f, 0.04f, 4.0f);
    fol_paint_twig(acc, uv, aa, float2(0.502f, 0.56f), float2(0.58f, 0.46f), float2(0.65f, 0.41f),
                   0.0042f, 0.0016f, tw_dark, tw_lit, 0.84f, 0.04f, 5.0f);
    fol_paint_twig(acc, uv, aa, float2(0.498f, 0.46f), float2(0.46f, 0.40f), float2(0.43f, 0.37f),
                   0.0032f, 0.0014f, tw_dark, tw_lit, 0.84f, 0.04f, 6.0f);
    fol_paint_twig(acc, uv, aa, float2(0.500f, 0.45f), float2(0.54f, 0.40f), float2(0.58f, 0.36f),
                   0.0032f, 0.0014f, tw_dark, tw_lit, 0.84f, 0.04f, 7.0f);

    /* Mid & front 12 leaves (overlapping the twigs naturally). */
    for (int i = 6; i < kAutumnLeafCount; ++i) {
        fol_paint_autumn_leaf(acc, uv, aa, kAutumnLeaves[i]);
    }

    return acc;
}

/* ============================================================================
 * 5. Layer 2: FOL_WILDFLOWER
 *    6 slender curving stems rooted at y=0.98, slender meadow leaves,
 *    2 tiny buds, and 5 crisp multi-petal stylized meadow wildflowers
 *    (warm ivory, buttercup-gold, soft lavender) with golden centers.
 * ============================================================================ */

static inline void fol_paint_slender_leaf(thread FolAccum& acc, float2 uv, float aa,
                                          float2 p0, float2 p1, float2 p2,
                                          float max_w, float3 c_base, float3 c_tip, float seed) {
    float2 bmin = min(min(p0, p1), p2) - max_w;
    float2 bmax = max(max(p0, p1), p2) + max_w;
    float2 dq = max(max(bmin - uv, uv - bmax), float2(0.0f));
    float box_d = length(dq);
    if (box_d > aa && box_d > acc.near_d + 0.01f) return;

    SegHit h = fol_qbez_hit(uv, p0, p1, p2, 6);
    /* Graceful lanceolate profile: narrow petiole, fuller at t=0.38, crisp pointed tip. */
    float prof = sin(pow(h.t, 0.72f) * kFolPi) * (1.0f - 0.12f * h.t);
    float w = max(max_w * prof, 0.0006f);
    float sd = h.dist - w;

    float across = clamp(h.side / max(w, 1e-4f), -1.0f, 1.0f);
    float rib = 1.0f - smoothstep(0.0f, 0.22f, abs(across));
    float2 n_uv = h.perp * (across * 0.62f) + h.dir * ((h.t - 0.4f) * 0.22f);
    float3 nrm = fol_make_nrm_uv(n_uv.x, n_uv.y, 0.86f);

    float nv = fol_vnoise(float2(h.t * 14.0f + seed * 3.1f, across * 4.0f));
    float3 col = mix(c_base, c_tip, clamp(h.t * 0.85f + (nv - 0.5f) * 0.2f, 0.0f, 1.0f));
    col = mix(col, col * 1.24f, rib * 0.45f);
    col *= mix(0.86f, 1.04f, 1.0f - abs(across) * 0.5f);

    fol_paint(acc, sd, aa, col, nrm, 0.52f, mix(0.38f, 0.64f, h.t));
}

static inline void fol_paint_blossom(thread FolAccum& acc, float2 uv, float aa,
                                     float2 center, float radius, int petals,
                                     float rot, float2 squash, float2 tilt,
                                     float3 c_petal_base, float3 c_petal_tip,
                                     float3 c_disc_edge, float3 c_disc_mid,
                                     float petal_w_mul, float disc_ratio, float seed) {
    float cd = length(uv - center);
    if (cd > radius * 1.15f + aa && (cd - radius) > acc.near_d + 0.01f) return;

    /* Subtle 3/4-view foreshortening. */
    float2 rel = (uv - center) / squash;
    float squash_min = min(squash.x, squash.y);

    /* Soft green calyx peeking slightly behind the blossom. */
    float r_calyx = radius * (disc_ratio + 0.14f);
    float sd_calyx = (length(rel - float2(0.0f, radius * 0.08f)) - r_calyx) * squash_min;
    fol_paint(acc, sd_calyx, aa, float3(0.048f, 0.145f, 0.034f),
              fol_make_nrm_uv(tilt.x, tilt.y + 0.2f, 0.9f), 0.62f, 0.30f);

    /* Two-pass staggered petals (even = back ring, odd = front ring) for crisp overlap. */
    float p_len = radius * (1.0f - disc_ratio * 0.45f);
    float p_start = radius * disc_ratio * 0.45f;
    for (int ring = 0; ring < 2; ++ring) {
        for (int i = ring; i < petals; i += 2) {
            float hi = fol_hash11(seed * 17.3f + float(i) * 5.9f);
            float ang = rot + (float(i) / float(petals)) * kFolTwoPi + (hi - 0.5f) * 0.10f;
            float2 pdir = float2(cos(ang), sin(ang));
            float2 pperp = float2(-pdir.y, pdir.x);

            float len_i = p_len * (0.90f + 0.16f * hi) * (ring == 0 ? 0.96f : 1.02f);
            float ps = dot(rel, pdir) - p_start;
            float pt = clamp(ps / max(len_i, 1e-4f), 0.0f, 1.0f);
            float pd = dot(rel, pperp);

            /* Smooth rounded obovate petal silhouette (narrow claw, lush rounded outer cap). */
            float tip_r = radius * petal_w_mul * 0.62f;
            float spine = max(len_i - tip_r, 1e-4f);
            float st = clamp(ps / spine, 0.0f, 1.0f);
            float prof = sin(pow(st, 0.68f) * (kFolPi * 0.78f));
            float pw = radius * petal_w_mul * mix(0.28f, 1.0f, clamp(prof, 0.0f, 1.0f));
            pw = mix(pw, tip_r, smoothstep(0.72f, 1.0f, st));
            float end_d = (ps < 0.0f) ? -ps : max(ps - spine, 0.0f);
            float sd_p = (length(float2(end_d, pd)) - pw) * squash_min;

            if (ring == 1) {
                fol_shadow(acc, sd_p, 0.008f, 0.18f);
            }
            if (sd_p > aa && sd_p > acc.near_d) continue;

            float across = clamp(pd / max(pw, 1e-4f), -1.0f, 1.0f);
            /* Delicate cupped petal with two faint longitudinal creases. */
            float crease = sin(across * kFolPi * 2.0f) * 0.14f;
            float2 n_uv = pperp * (across * 0.42f + crease)
                        + pdir * (0.28f * (0.55f - pt))
                        + tilt;
            float3 nrm = fol_make_nrm_uv(n_uv.x, n_uv.y, 0.88f);

            float3 col = mix(c_petal_base, c_petal_tip, smoothstep(0.05f, 0.78f, pt));
            /* Soft shading on back ring & near the golden disc throat. */
            float ao = (ring == 0 ? 0.86f : 1.0f) * mix(0.78f, 1.03f, smoothstep(0.0f, 0.35f, pt));
            col *= ao * (0.96f + 0.08f * (1.0f - abs(across)));

            fol_paint(acc, sd_p, aa, col, nrm, 0.44f, mix(0.55f, 0.84f, pt));
        }
    }

    /* Domed, stippled golden pollen disc center. */
    float r_disc = radius * disc_ratio;
    float rd = length(rel);
    float sd_disc = (rd - r_disc) * squash_min;
    fol_shadow(acc, sd_disc, 0.009f, 0.28f);
    if (sd_disc <= aa || sd_disc < acc.near_d) {
        float dn = clamp(rd / max(r_disc, 1e-4f), 0.0f, 1.0f);
        float2 d_dir = rel / max(rd, 1e-5f);
        float stipple = fol_vnoise(rel / max(r_disc, 1e-4f) * 9.5f + seed * 4.3f);
        float stipple2 = fol_vnoise(rel / max(r_disc, 1e-4f) * 19.0f + seed * 9.1f);
        float2 n_uv = d_dir * (dn * 0.72f) + float2(stipple - 0.5f, stipple2 - 0.5f) * 0.42f + tilt * 0.6f;
        float3 nrm = fol_make_nrm_uv(n_uv.x, n_uv.y, sqrt(max(1.0f - dn * dn * 0.62f, 0.22f)));
        float3 col = mix(c_disc_mid, c_disc_edge, smoothstep(0.25f, 1.0f, dn));
        col *= 0.78f + 0.42f * (0.6f * stipple + 0.4f * stipple2);
        fol_paint(acc, sd_disc, aa, col, nrm, 0.78f, 0.22f);
    }
}

static inline void fol_paint_bud(thread FolAccum& acc, float2 uv, float aa,
                                 float2 pos, float2 dir, float size, float3 c_tip) {
    float2 perp = float2(-dir.y, dir.x);
    float2 rel = uv - pos;
    float s = dot(rel, dir);
    float d = dot(rel, perp);
    /* Teardrop bud tip. */
    float sd_tip = length(float2((s - size * 0.45f) * 0.85f, d * 1.25f)) - size * 0.46f;
    float3 nrm = fol_make_nrm_uv(perp.x * clamp(d / size, -1.0f, 1.0f) * 0.6f,
                                 perp.y * clamp(d / size, -1.0f, 1.0f) * 0.6f, 0.85f);
    fol_paint(acc, sd_tip, aa, c_tip, nrm, 0.48f, 0.65f);
    /* Green sepal cup. */
    float sd_cup = length(float2((s + size * 0.05f) * 0.95f, d * 1.15f)) - size * 0.42f;
    fol_paint(acc, sd_cup, aa, float3(0.052f, 0.155f, 0.036f), nrm, 0.62f, 0.35f);
}

static inline FolAccum fol_eval_wildflower(float2 uv, float aa) {
    FolAccum acc = fol_accum_init(float3(0.085f, 0.19f, 0.045f), 0.52f, 0.55f);

    float3 st_dark = float3(0.034f, 0.102f, 0.024f);
    float3 st_lit  = float3(0.088f, 0.215f, 0.042f);
    float3 lf_base = float3(0.042f, 0.128f, 0.028f);
    float3 lf_tip  = float3(0.135f, 0.268f, 0.052f);

    /* 6 slender curving stems rooted at y = 0.98. */
    fol_paint_twig(acc, uv, aa, float2(0.49f, 0.98f), float2(0.46f, 0.58f), float2(0.48f, 0.22f),
                   0.0062f, 0.0032f, st_dark, st_lit, 0.64f, 0.24f, 1.1f);
    fol_paint_twig(acc, uv, aa, float2(0.46f, 0.98f), float2(0.39f, 0.66f), float2(0.26f, 0.37f),
                   0.0056f, 0.0029f, st_dark, st_lit, 0.64f, 0.24f, 2.2f);
    fol_paint_twig(acc, uv, aa, float2(0.52f, 0.98f), float2(0.60f, 0.64f), float2(0.73f, 0.34f),
                   0.0056f, 0.0029f, st_dark, st_lit, 0.64f, 0.24f, 3.3f);
    fol_paint_twig(acc, uv, aa, float2(0.44f, 0.98f), float2(0.38f, 0.78f), float2(0.33f, 0.57f),
                   0.0050f, 0.0026f, st_dark, st_lit, 0.64f, 0.24f, 4.4f);
    fol_paint_twig(acc, uv, aa, float2(0.54f, 0.98f), float2(0.61f, 0.76f), float2(0.67f, 0.55f),
                   0.0050f, 0.0026f, st_dark, st_lit, 0.64f, 0.24f, 5.5f);
    /* 6th & 7th delicate bud stems */
    fol_paint_twig(acc, uv, aa, float2(0.51f, 0.98f), float2(0.54f, 0.52f), float2(0.61f, 0.17f),
                   0.0044f, 0.0021f, st_dark, st_lit, 0.64f, 0.26f, 6.6f);
    fol_paint_twig(acc, uv, aa, float2(0.43f, 0.98f), float2(0.28f, 0.78f), float2(0.18f, 0.56f),
                   0.0042f, 0.0020f, st_dark, st_lit, 0.64f, 0.26f, 7.7f);

    /* Basal & cauline slender arching meadow leaves. */
    fol_paint_slender_leaf(acc, uv, aa, float2(0.45f, 0.97f), float2(0.30f, 0.86f), float2(0.16f, 0.74f), 0.024f, lf_base, lf_tip, 1.0f);
    fol_paint_slender_leaf(acc, uv, aa, float2(0.55f, 0.97f), float2(0.70f, 0.85f), float2(0.84f, 0.73f), 0.024f, lf_base, lf_tip, 2.0f);
    fol_paint_slender_leaf(acc, uv, aa, float2(0.47f, 0.97f), float2(0.38f, 0.80f), float2(0.26f, 0.66f), 0.020f, lf_base, lf_tip, 3.0f);
    fol_paint_slender_leaf(acc, uv, aa, float2(0.53f, 0.97f), float2(0.62f, 0.80f), float2(0.75f, 0.67f), 0.020f, lf_base, lf_tip, 4.0f);
    fol_paint_slender_leaf(acc, uv, aa, float2(0.50f, 0.97f), float2(0.49f, 0.82f), float2(0.46f, 0.66f), 0.019f, lf_base, lf_tip, 5.0f);
    fol_paint_slender_leaf(acc, uv, aa, float2(0.51f, 0.97f), float2(0.55f, 0.82f), float2(0.58f, 0.68f), 0.018f, lf_base, lf_tip, 6.0f);
    /* Upper tiny stem leaves */
    fol_paint_slender_leaf(acc, uv, aa, float2(0.47f, 0.56f), float2(0.41f, 0.49f), float2(0.37f, 0.44f), 0.015f, lf_base, lf_tip, 7.0f);
    fol_paint_slender_leaf(acc, uv, aa, float2(0.48f, 0.46f), float2(0.54f, 0.40f), float2(0.58f, 0.36f), 0.014f, lf_base, lf_tip, 8.0f);
    fol_paint_slender_leaf(acc, uv, aa, float2(0.36f, 0.62f), float2(0.28f, 0.56f), float2(0.22f, 0.52f), 0.014f, lf_base, lf_tip, 9.0f);
    fol_paint_slender_leaf(acc, uv, aa, float2(0.63f, 0.60f), float2(0.71f, 0.53f), float2(0.78f, 0.49f), 0.014f, lf_base, lf_tip, 10.0f);
    fol_paint_slender_leaf(acc, uv, aa, float2(0.55f, 0.44f), float2(0.61f, 0.38f), float2(0.64f, 0.33f), 0.012f, lf_base, lf_tip, 11.0f);

    /* 2 delicate nodding buds. */
    fol_paint_bud(acc, uv, aa, float2(0.61f, 0.17f), normalize(float2(0.35f, -0.94f)), 0.030f,
                  float3(0.68f, 0.42f, 0.038f));
    fol_paint_bud(acc, uv, aa, float2(0.18f, 0.56f), normalize(float2(-0.48f, -0.88f)), 0.028f,
                  float3(0.44f, 0.34f, 0.66f));

    /* 5 crisp multi-petal stylized meadow wildflowers (back-to-front). */
    /* 1. Lower-left smaller warm-ivory blossom */
    fol_paint_blossom(acc, uv, aa, float2(0.33f, 0.57f), 0.095f, 9, 0.25f,
                      float2(1.0f, 0.88f), float2(-0.18f, -0.10f),
                      float3(0.62f, 0.52f, 0.30f), float3(0.78f, 0.73f, 0.56f),
                      float3(0.44f, 0.18f, 0.015f), float3(0.68f, 0.38f, 0.030f),
                      0.24f, 0.28f, 1.7f);

    /* 2. Lower-right soft-lavender blossom */
    fol_paint_blossom(acc, uv, aa, float2(0.67f, 0.55f), 0.098f, 10, 0.52f,
                      float2(0.96f, 0.86f), float2(0.20f, -0.08f),
                      float3(0.28f, 0.19f, 0.48f), float3(0.50f, 0.41f, 0.72f),
                      float3(0.42f, 0.19f, 0.018f), float3(0.66f, 0.39f, 0.035f),
                      0.22f, 0.26f, 3.1f);

    /* 3. Mid-left luminous buttercup-gold blossom (6 broad cupped petals) */
    fol_paint_blossom(acc, uv, aa, float2(0.26f, 0.37f), 0.112f, 6, 0.18f,
                      float2(0.98f, 0.88f), float2(-0.22f, -0.16f),
                      float3(0.56f, 0.26f, 0.015f), float3(0.76f, 0.48f, 0.035f),
                      float3(0.36f, 0.13f, 0.012f), float3(0.58f, 0.28f, 0.022f),
                      0.38f, 0.24f, 4.9f);

    /* 4. Mid-right soft-lavender meadow aster (11 slender petals) */
    fol_paint_blossom(acc, uv, aa, float2(0.73f, 0.34f), 0.116f, 11, 0.11f,
                      float2(0.96f, 0.90f), float2(0.22f, -0.16f),
                      float3(0.30f, 0.21f, 0.52f), float3(0.54f, 0.45f, 0.74f),
                      float3(0.45f, 0.20f, 0.018f), float3(0.70f, 0.42f, 0.035f),
                      0.21f, 0.27f, 6.3f);

    /* 5. Hero tall warm-ivory chamomile daisy (12 crisp petals) */
    fol_paint_blossom(acc, uv, aa, float2(0.48f, 0.22f), 0.134f, 12, 0.07f,
                      float2(1.0f, 0.92f), float2(-0.04f, -0.18f),
                      float3(0.64f, 0.55f, 0.34f), float3(0.82f, 0.77f, 0.60f),
                      float3(0.46f, 0.19f, 0.015f), float3(0.72f, 0.42f, 0.032f),
                      0.21f, 0.29f, 8.5f);

    return acc;
}

/* ============================================================================
 * 6. Layer 3: FOL_GRASS_REED
 *    16 arching tapered blades of varied height + 2 slender seed-plumes/reeds
 *    (1 feathered golden reed plume + 1 slender velvety cattail reed) +
 *    subtle basal clover accent, all rooted at y=0.98.
 * ============================================================================ */

struct GrassBlade {
    float x0;      /* root x at y=0.98 */
    float x1, y1;  /* control point */
    float x2, y2;  /* tip */
    float w0;      /* base half-width */
    float warm;    /* 0 = cool lush green, 1 = sunlit golden-green / dry tip */
    float ao;      /* depth-layer AO */
    float seed;
};

static constant int kGrassBladeCount = 16;
static constant GrassBlade kGrassBlades[kGrassBladeCount] = {
    /* Back layer (deeper, cooler interior blades) */
    { 0.44f, 0.38f, 0.58f, 0.22f, 0.24f, 0.014f, 0.18f, 0.68f,  1.2f },
    { 0.56f, 0.62f, 0.56f, 0.78f, 0.22f, 0.014f, 0.22f, 0.68f,  2.4f },
    { 0.49f, 0.47f, 0.52f, 0.43f, 0.12f, 0.015f, 0.30f, 0.72f,  3.6f },
    { 0.52f, 0.55f, 0.50f, 0.58f, 0.14f, 0.015f, 0.26f, 0.72f,  4.8f },
    { 0.39f, 0.28f, 0.70f, 0.10f, 0.50f, 0.013f, 0.20f, 0.70f,  6.0f },
    { 0.61f, 0.72f, 0.68f, 0.90f, 0.48f, 0.013f, 0.24f, 0.70f,  7.2f },

    /* Mid layer (rich arching meadow blades) */
    { 0.42f, 0.34f, 0.62f, 0.15f, 0.36f, 0.017f, 0.44f, 0.84f,  8.4f },
    { 0.58f, 0.66f, 0.60f, 0.85f, 0.34f, 0.017f, 0.48f, 0.84f,  9.6f },
    { 0.47f, 0.43f, 0.56f, 0.31f, 0.20f, 0.016f, 0.52f, 0.86f, 10.8f },
    { 0.54f, 0.58f, 0.54f, 0.71f, 0.19f, 0.016f, 0.56f, 0.86f, 12.0f },
    { 0.50f, 0.51f, 0.58f, 0.52f, 0.26f, 0.018f, 0.46f, 0.88f, 13.2f },

    /* Front layer (luminous sunlit & slightly golden-tipped blades) */
    { 0.36f, 0.24f, 0.78f, 0.08f, 0.66f, 0.015f, 0.62f, 0.96f, 14.4f },
    { 0.64f, 0.76f, 0.76f, 0.92f, 0.64f, 0.015f, 0.68f, 0.96f, 15.6f },
    { 0.45f, 0.39f, 0.68f, 0.25f, 0.46f, 0.018f, 0.76f, 1.00f, 16.8f },
    { 0.55f, 0.61f, 0.66f, 0.76f, 0.44f, 0.018f, 0.72f, 1.00f, 18.0f },
    { 0.50f, 0.48f, 0.72f, 0.41f, 0.48f, 0.017f, 0.86f, 1.02f, 19.2f },
};

static inline void fol_paint_grass_blade(thread FolAccum& acc, float2 uv, float aa, GrassBlade b) {
    float2 p0 = float2(b.x0, 0.982f);
    float2 p1 = float2(b.x1, b.y1);
    float2 p2 = float2(b.x2, b.y2);

    float2 bmin = min(min(p0, p1), p2) - b.w0;
    float2 bmax = max(max(p0, p1), p2) + b.w0;
    float2 dq = max(max(bmin - uv, uv - bmax), float2(0.0f));
    float box_d = length(dq);
    if (box_d > aa && box_d > acc.near_d + 0.01f) return;

    SegHit h = fol_qbez_hit(uv, p0, p1, p2, 8);
    /* Crisp tapered grass blade: sturdy base, gentle taper, razor-sharp tip. */
    float w = b.w0 * (1.0f - 0.96f * pow(h.t, 1.28f));
    float sd = h.dist - max(w, 0.0005f);

    fol_shadow(acc, sd, 0.009f, 0.22f);
    if (sd > aa && sd > acc.near_d) return;

    float across = clamp(h.side / max(w, 1e-4f), -1.0f, 1.0f);
    /* Fine longitudinal fiber striations + crisp central keel V-fold. */
    float stria = sin(across * 18.0f + b.seed * 2.1f) * 0.5f + 0.5f;
    float keel = 1.0f - smoothstep(0.0f, 0.20f, abs(across));
    float2 n_uv = h.perp * (across * 0.72f + (stria - 0.5f) * 0.14f)
                + h.dir * ((h.t - 0.35f) * 0.20f);
    float3 nrm = fol_make_nrm_uv(n_uv.x, n_uv.y, 0.82f);

    float3 c_root = float3(0.028f, 0.082f, 0.022f);
    float3 c_mid  = float3(0.068f, 0.188f, 0.036f);
    float3 c_sun  = float3(0.215f, 0.315f, 0.055f);
    float3 c_dry  = float3(0.380f, 0.295f, 0.082f);

    float3 tip_col = mix(c_sun, c_dry, smoothstep(0.55f, 0.98f, b.warm) * 0.65f);
    float3 col = mix(c_root, c_mid, smoothstep(0.0f, 0.42f, h.t));
    col = mix(col, tip_col, smoothstep(0.36f, 0.96f, h.t) * (0.45f + 0.55f * b.warm));
    col *= (0.90f + 0.16f * stria) * (1.0f + 0.12f * keel);
    col *= b.ao * mix(0.62f, 1.04f, smoothstep(0.0f, 0.32f, h.t));

    float rough = mix(0.58f, 0.44f, h.t) + b.warm * 0.08f;
    float transl = mix(0.22f, 0.72f, smoothstep(0.08f, 0.85f, h.t));

    fol_paint(acc, sd, aa, col, nrm, rough, transl);
}

static inline void fol_paint_reed_plume(thread FolAccum& acc, float2 uv, float aa,
                                        float2 p0, float2 p1, float2 p2, float seed) {
    /* Slender golden-olive culm stalk. */
    fol_paint_twig(acc, uv, aa, p0, p1, p2, 0.0046f, 0.0018f,
                   float3(0.09f, 0.14f, 0.035f), float3(0.28f, 0.25f, 0.085f),
                   0.66f, 0.30f, seed);

    /* Feathered golden seed-plume along t in [0.68, 1.00] (22 angled spikelets). */
    float2 head_c = fol_qbez(p0, p1, p2, 0.84f);
    if (length(uv - head_c) > 0.24f + aa && length(uv - head_c) - 0.18f > acc.near_d) return;

    float3 c_base = float3(0.28f, 0.21f, 0.075f);
    float3 c_tip  = float3(0.56f, 0.45f, 0.21f);
    for (int i = 0; i < 22; ++i) {
        float u = float(i) / 21.0f;
        float t = mix(0.68f, 0.99f, u);
        float2 bp = fol_qbez(p0, p1, p2, t);
        float2 td = fol_qbez_tan(p0, p1, p2, t);
        float2 tp = float2(-td.y, td.x);
        float sgn = (i % 2 == 0) ? -1.0f : 1.0f;
        float hi = fol_hash11(seed * 13.7f + float(i) * 4.3f);
        float env = sin(pow(u, 0.72f) * kFolPi);
        float slen = (0.042f + 0.052f * env) * (0.85f + 0.28f * hi);
        float ang = sgn * (0.34f + 0.24f * (1.0f - u) + (hi - 0.5f) * 0.14f);
        float2 sd_dir = td * cos(ang) + tp * sin(ang);
        float2 sd_perp = float2(-sd_dir.y, sd_dir.x);

        float2 rel = uv - bp;
        float s = dot(rel, sd_dir);
        float st = clamp(s / max(slen, 1e-4f), 0.0f, 1.0f);
        float d = dot(rel, sd_perp);
        float end_d = (s < 0.0f) ? -s : max(s - slen, 0.0f);
        float w = 0.0085f * sin(pow(st, 0.65f) * kFolPi) + 0.0008f;
        float sd = length(float2(end_d, d)) - w;
        if (sd > aa && sd > acc.near_d) continue;

        float across = clamp(d / max(w, 1e-4f), -1.0f, 1.0f);
        float2 n_uv = sd_perp * (across * 0.55f) + sd_dir * 0.25f;
        float3 nrm = fol_make_nrm_uv(n_uv.x, n_uv.y, 0.85f);
        float3 col = mix(c_base, c_tip, clamp(st * 0.75f + u * 0.30f, 0.0f, 1.0f));
        col *= 0.86f + 0.22f * hi;
        fol_paint(acc, sd, aa, col, nrm, 0.78f, mix(0.45f, 0.76f, st));
    }
}

static inline void fol_paint_cattail(thread FolAccum& acc, float2 uv, float aa,
                                     float2 p0, float2 p1, float2 p2, float seed) {
    /* Slender upright reed stalk + narrow golden male spike tip. */
    fol_paint_twig(acc, uv, aa, p0, p1, p2, 0.0052f, 0.0018f,
                   float3(0.055f, 0.125f, 0.030f), float3(0.18f, 0.21f, 0.062f),
                   0.64f, 0.22f, seed);

    /* Velvety dark-chestnut cylindrical cattail head along t in [0.72, 0.90]. */
    float2 a = fol_qbez(p0, p1, p2, 0.72f);
    float2 b = fol_qbez(p0, p1, p2, 0.90f);
    SegHit h = fol_seg(uv, a, b);
    float rad = 0.0175f * (0.88f + 0.14f * sin(h.t * kFolPi));
    float fuzz = fol_vnoise(float2(h.t * 36.0f, h.side * 210.0f) + seed * 5.0f);
    float sd = h.dist - rad * (0.95f + 0.09f * fuzz);
    if (sd <= aa || sd < acc.near_d) {
        float u_cyl = clamp(h.side / max(rad, 1e-4f), -1.0f, 1.0f);
        float nz = sqrt(max(1.0f - u_cyl * u_cyl * 0.80f, 0.16f));
        float2 n_uv = h.perp * (u_cyl * 0.86f) + h.dir * ((fuzz - 0.5f) * 0.25f);
        float3 nrm = fol_make_nrm_uv(n_uv.x, n_uv.y, nz);
        float3 c_dark = float3(0.075f, 0.032f, 0.015f);
        float3 c_warm = float3(0.175f, 0.078f, 0.032f);
        float3 col = mix(c_dark, c_warm, clamp(0.35f + 0.5f * fuzz + 0.25f * (1.0f - abs(u_cyl)), 0.0f, 1.0f));
        fol_paint(acc, sd, aa, col, nrm, 0.86f, 0.08f);
    }
}

static inline FolAccum fol_eval_grass_reed(float2 uv, float aa) {
    FolAccum acc = fol_accum_init(float3(0.085f, 0.195f, 0.042f), 0.54f, 0.55f);

    /* Back 6 blades. */
    for (int i = 0; i < 6; ++i) {
        fol_paint_grass_blade(acc, uv, aa, kGrassBlades[i]);
    }

    /* 2 slender seed-plumes / reeds rising gracefully above the tuft. */
    fol_paint_reed_plume(acc, uv, aa,
                         float2(0.47f, 0.982f), float2(0.43f, 0.52f), float2(0.34f, 0.10f), 3.3f);
    fol_paint_cattail(acc, uv, aa,
                      float2(0.53f, 0.982f), float2(0.58f, 0.52f), float2(0.66f, 0.09f), 7.7f);

    /* Mid & front 10 blades. */
    for (int i = 6; i < kGrassBladeCount; ++i) {
        fol_paint_grass_blade(acc, uv, aa, kGrassBlades[i]);
    }

    return acc;
}

/* ============================================================================
 * 7. Kernel: pbr_bake_foliage
 * ============================================================================ */

kernel void pbr_bake_foliage(
    texture2d_array<float, access::write> out_albedo_a [[texture(0)]],
    texture2d_array<float, access::write> out_nrm_rt   [[texture(1)]],
    constant uint&                        layer        [[buffer(0)]],
    uint2                                 gid          [[thread_position_in_grid]])
{
    uint w = out_albedo_a.get_width();
    uint h = out_albedo_a.get_height();
    if (gid.x >= w || gid.y >= h || layer >= 4u) return;

    float2 uv = (float2(gid) + 0.5f) / float2(float(w), float(h));
    float px = 1.0f / float(min(w, h));
    float aa = 1.5f * px; /* crisp ~1.5 px transition for A2C / alpha > 0.45 & clean mips */

    FolAccum acc;
    if (layer == kFolPineBough) {
        acc = fol_eval_pine_bough(uv, aa);
    } else if (layer == kFolAutumnCluster) {
        acc = fol_eval_autumn_cluster(uv, aa);
    } else if (layer == kFolWildflower) {
        acc = fol_eval_wildflower(uv, aa);
    } else if (layer == kFolGrassReed) {
        acc = fol_eval_grass_reed(uv, aa);
    } else {
        return;
    }

    /* Clean 2-px border safety guard on left/right/top (and tiny 1.5-px guard at bottom)
     * so mipmaps and bilinear edge taps never bleed across card borders. */
    float bx = smoothstep(0.002f, 0.010f, uv.x) * smoothstep(0.998f, 0.990f, uv.x);
    float by = smoothstep(0.002f, 0.010f, uv.y) * smoothstep(0.998f, 0.991f, uv.y);
    float alpha = clamp(acc.alpha * bx * by, 0.0f, 1.0f);

    /* Exact-nearest color/normal/material dilation wherever alpha == 0 (zero black fringes!). */
    bool has_cov = (acc.alpha > 1e-4f);
    float3 lin_col = has_cov ? acc.col    : acc.near_col;
    float3 nrm     = fol_safe_nrm(has_cov ? acc.nrm : acc.near_nrm);
    float  rough   = clamp(has_cov ? acc.rough  : acc.near_rough,  0.04f, 0.98f);
    float  transl  = clamp(has_cov ? acc.transl : acc.near_transl, 0.0f,  1.0f);

    float3 srgb_col = fol_linear_to_srgb(clamp(lin_col, 0.0f, 1.0f));
    out_albedo_a.write(float4(srgb_col, alpha), gid, layer);
    out_nrm_rt.write(float4(nrm.x * 0.5f + 0.5f, nrm.y * 0.5f + 0.5f, rough, transl), gid, layer);
}

/* ============================================================================
 * 8. Kernel: pbr_bake_sky_ibl
 *    GGX-prefiltered golden-hour sky + warm sunlit alpine meadow ground bounce.
 *    128 Hammersley importance samples per texel (direct eval at mip 0 / r~0).
 * ============================================================================ */

static inline float3 ibl_cube_dir(uint face, float2 uv01) {
    float u = uv01.x * 2.0f - 1.0f;
    float v = uv01.y * 2.0f - 1.0f;
    float3 d;
    switch (face) {
        case 0u: d = float3( 1.0f, -v,   -u);   break; /* +X */
        case 1u: d = float3(-1.0f, -v,    u);   break; /* -X */
        case 2u: d = float3( u,     1.0f, v);   break; /* +Y */
        case 3u: d = float3( u,    -1.0f, -v);  break; /* -Y */
        case 4u: d = float3( u,    -v,    1.0f); break; /* +Z */
        default: d = float3(-u,    -v,   -1.0f); break; /* -Z */
    }
    return normalize(d);
}

static inline float ibl_radical_inverse_vdc(uint bits) {
    bits = (bits << 16u) | (bits >> 16u);
    bits = ((bits & 0x55555555u) << 1u) | ((bits & 0xAAAAAAAAu) >> 1u);
    bits = ((bits & 0x33333333u) << 2u) | ((bits & 0xCCCCCCCCu) >> 2u);
    bits = ((bits & 0x0F0F0F0Fu) << 4u) | ((bits & 0xF0F0F0F0u) >> 4u);
    bits = ((bits & 0x00FF00FFu) << 8u) | ((bits & 0xFF00FF00u) >> 8u);
    return float(bits) * 2.3283064365386963e-10f;
}

static inline float2 ibl_hammersley(uint i, uint n) {
    return float2((float(i) + 0.5f) / float(n), ibl_radical_inverse_vdc(i));
}

static inline float3 ibl_importance_sample_ggx(float2 xi, float3 N, float roughness) {
    float a = roughness * roughness;
    float a2 = a * a;
    float phi = kFolTwoPi * xi.x;
    float denom = max(1.0f + (a2 - 1.0f) * xi.y, 1e-6f);
    float cos_t = sqrt(clamp((1.0f - xi.y) / denom, 0.0f, 1.0f));
    float sin_t = sqrt(max(1.0f - cos_t * cos_t, 0.0f));

    float3 H_tan = float3(cos(phi) * sin_t, sin(phi) * sin_t, cos_t);
    float3 up = (abs(N.z) < 0.999f) ? float3(0.0f, 0.0f, 1.0f) : float3(1.0f, 0.0f, 0.0f);
    float3 T = normalize(cross(up, N));
    float3 B = cross(N, T);
    return normalize(T * H_tan.x + B * H_tan.y + N * H_tan.z);
}

/* Golden-hour sky (harmonized with bow.metal eval_sky) + warm sunlit meadow ground bounce. */
static inline float3 ibl_eval_env(float3 rd, float3 sun_dir, float2 sun_xz_dir, float roughness) {
    float2 rd_xz = float2(rd.x, rd.z);
    float rd_xz_len = length(rd_xz);
    float2 rd_xz_dir = (rd_xz_len > 1e-4f) ? (rd_xz / rd_xz_len) : float2(1.0f, 0.0f);
    float sun_az = clamp(dot(rd_xz_dir, sun_xz_dir) * 0.5f + 0.5f, 0.0f, 1.0f);
    float sun_amt = max(dot(rd, sun_dir), 0.0f);

    /* Sky gradient (matches bow.metal golden-hour palette). */
    float3 zenith   = float3(0.032f, 0.095f, 0.32f);
    float3 mid_cool = float3(0.14f,  0.21f,  0.44f);
    float3 mid_warm = float3(0.48f,  0.24f,  0.34f);
    float3 hor_cool = float3(0.46f,  0.36f,  0.44f);
    float3 hor_warm = float3(1.32f,  0.56f,  0.20f);

    float3 mid = mix(mid_cool, mid_warm, pow(sun_az, 1.65f));
    float3 hor = mix(hor_cool, hor_warm, pow(sun_az, 1.35f));

    float y = clamp(rd.y, 0.0f, 1.0f);
    float t1 = smoothstep(0.0f, 0.26f, pow(y, 0.70f));
    float t2 = smoothstep(0.16f, 0.82f, pow(y, 0.78f));
    float3 sky = mix(mix(hor, mid, t1), zenith, t2);

    /* Wide warm Mie scattering glow (plus controlled soft corona; no 16.0 disc to avoid fireflies). */
    sky += float3(1.10f, 0.48f, 0.14f) * pow(sun_amt, 6.0f) * 0.48f;
    float tight_w = mix(0.68f, 0.32f, roughness);
    sky += float3(1.90f, 1.02f, 0.36f) * pow(sun_amt, 36.0f) * tight_w;
    if (roughness < 0.35f) {
        float corona_w = (1.0f - roughness / 0.35f) * 1.35f;
        sky += float3(1.0f, 0.76f, 0.42f) * pow(sun_amt, 160.0f) * corona_w;
    }

    /* Soft wispy golden-lit clouds (evaluated cleanly on sharper/mid mips, softly blended out at r=1). */
    if (rd.y > 0.025f && roughness < 0.85f) {
        float2 cuv = rd.xz / (rd.y + 0.19f) * 1.15f;
        float c0 = fol_fbm3(cuv * float2(1.0f, 1.55f));
        float c1 = fol_fbm3(cuv * float2(1.0f, 1.55f) + sun_dir.xz * 0.18f);
        float cov = smoothstep(0.43f, 0.72f, c0);
        float fade = smoothstep(0.03f, 0.16f, rd.y) * (1.0f - smoothstep(0.78f, 0.98f, rd.y) * 0.35f);
        float lit = clamp(0.42f + (c0 - c1) * 3.2f + pow(sun_amt, 3.0f) * 0.55f, 0.0f, 1.0f);
        float3 c_dark = float3(0.20f, 0.16f, 0.32f);
        float3 c_lit = mix(float3(1.18f, 0.58f, 0.34f), float3(2.05f, 1.12f, 0.46f), pow(sun_amt, 2.2f));
        float3 c_col = mix(c_dark, c_lit, lit);
        float r_fade = 1.0f - smoothstep(0.45f, 0.85f, roughness);
        sky = mix(sky, c_col, cov * fade * 0.70f * r_fade);
    }

    if (rd.y >= 0.0f) return sky;

    /* Warm sunlit alpine meadow & ochre-earth ground bounce below the horizon. */
    float dy = clamp(-rd.y, 0.0f, 1.0f);
    float sun_elev = clamp(sun_dir.y * 2.2f + 0.35f, 0.30f, 1.15f);
    float3 g_nadir  = float3(0.085f, 0.095f, 0.044f) * sun_elev; /* deep olive-meadow bounce */
    float3 g_meadow = float3(0.21f,  0.175f, 0.068f) * sun_elev; /* warm sunlit golden-grass */
    float3 g_ochre  = float3(0.28f,  0.165f, 0.072f) * sun_elev; /* sun-kissed trail/limestone */
    float3 g_mid = mix(g_meadow, g_ochre, pow(sun_az, 1.4f) * 0.65f);
    float3 ground = mix(g_mid, g_nadir, smoothstep(0.14f, 0.82f, dy));

    /* Soft atmospheric horizon haze band blending sky seamlessly into distant meadow. */
    float3 hor_haze = hor * 0.72f;
    return mix(hor_haze, ground, smoothstep(0.0f, 0.20f, pow(dy, 0.78f)));
}

kernel void pbr_bake_sky_ibl(
    texturecube<float, access::write> out_cube      [[texture(0)]],
    constant float4&                  sun_dir_rough [[buffer(0)]],
    uint3                             gid           [[thread_position_in_grid]])
{
    uint w = out_cube.get_width();
    uint h = out_cube.get_height();
    if (gid.x >= w || gid.y >= h || gid.z >= 6u) return;

    float2 uv = (float2(gid.xy) + 0.5f) / float2(float(w), float(h));
    float3 N = ibl_cube_dir(gid.z, uv);

    float slen = length(sun_dir_rough.xyz);
    float3 sun_dir = (slen > 1e-4f) ? (sun_dir_rough.xyz / slen)
                                    : normalize(float3(0.65f, 0.26f, -0.71f));
    float2 sxz = float2(sun_dir.x, sun_dir.z);
    float sxz_len = length(sxz);
    float2 sun_xz_dir = (sxz_len > 1e-4f) ? (sxz / sxz_len) : float2(1.0f, 0.0f);

    float roughness = clamp(sun_dir_rough.w, 0.0f, 1.0f);

    float3 result;
    if (roughness < 0.015f) {
        /* Mip 0: sharp environment reflection. */
        result = ibl_eval_env(N, sun_dir, sun_xz_dir, 0.0f);
    } else {
        /* Split-sum GGX importance-sampled prefilter (V = R = N, 128 samples). */
        const uint kSamples = 128u;
        float3 V = N;
        float3 accum = float3(0.0f);
        float total_w = 0.0f;
        for (uint i = 0u; i < kSamples; ++i) {
            float2 xi = ibl_hammersley(i, kSamples);
            float3 H = ibl_importance_sample_ggx(xi, N, roughness);
            float VdotH = dot(V, H);
            float3 L = normalize(2.0f * VdotH * H - V);
            float NdotL = dot(N, L);
            if (NdotL > 0.0f) {
                accum += ibl_eval_env(L, sun_dir, sun_xz_dir, roughness) * NdotL;
                total_w += NdotL;
            }
        }
        result = (total_w > 1e-4f) ? (accum / total_w)
                                   : ibl_eval_env(N, sun_dir, sun_xz_dir, roughness);
    }

    /* Keep comfortably inside finite RGBA16Float range. */
    result = clamp(result, float3(0.0f), float3(64.0f));
    out_cube.write(float4(result, 1.0f), gid.xy, gid.z);
}
