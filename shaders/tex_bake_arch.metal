// ============================================================================
// bow v5 — tex_bake_arch.metal
// Self-contained procedural AAA PBR texture baker for architectural, organic
// bark, and hero-prop materials (layers 6..13, 1024x1024, 16x16 threadgroups).
//
// Zero dependency on pbr_common.h; all helpers are `static inline` with `ta_`
// prefix so there are zero duplicate external symbols when linked.
//
// Output contract:
//   out_albedo_ao (RGBA8Unorm write view of RGBA8Unorm_sRGB sample texture):
//     RGB = sRGB-encoded albedo [0, 1] (hardware-decoded to linear on sample)
//     A   = linear AO [0, 1]
//   out_nrm_rh (RGBA8Unorm):
//     R   = tangent-space nx * 0.5 + 0.5  (OpenGL/Metal +Y up in UV)
//     G   = tangent-space ny * 0.5 + 0.5
//     B   = linear roughness [0.04, 0.98]
//     A   = linear height [0, 1]
//
// Layers:
//    6: PBR_MAT_ASHLAR_STONE   (6-course ancient weathered limestone)
//    7: PBR_MAT_FLAGSTONE      (fitted polygonal courtyard flagstones)
//    8: PBR_MAT_BARK_PINE      (deeply furrowed scaly alpine pine bark)
//    9: PBR_MAT_BARK_BIRCH     (creamy-silver birch bark, lenticels, peels, knots)
//   10: PBR_MAT_TIMBER_WOOD    (hand-planed walnut/oak cathedral-ring grain)
//   11: PBR_MAT_LEATHER_WRAP   (diagonal-wrapped stitched saddle-brown leather)
//   12: PBR_MAT_STRAW_TARGET   (polar/concentric coiled braided straw, center 0.5)
//   13: PBR_MAT_FORGED_METAL   (hammered dark-bronze / brushed Damascus steel)
// ============================================================================

#include <metal_stdlib>
using namespace metal;

static constant float TA_PI  = 3.14159265358979323846f;
static constant float TA_TAU = 6.28318530717958647692f;

enum : uint {
    TA_MAT_ASHLAR_STONE = 6u,
    TA_MAT_FLAGSTONE    = 7u,
    TA_MAT_BARK_PINE    = 8u,
    TA_MAT_BARK_BIRCH   = 9u,
    TA_MAT_TIMBER_WOOD  = 10u,
    TA_MAT_LEATHER_WRAP = 11u,
    TA_MAT_STRAW_TARGET = 12u,
    TA_MAT_FORGED_METAL = 13u,
};

struct TaMatOut {
    float3 albedo_lin;
    float  ao;
    float  rough;
    float  height;
};

struct TaVoronoiFast {
    float  f1;
    float  f2;
    float  edge;      // f2 - f1
    float  cell_rand;
    float2 to_center; // feature_pt - p (in cell units)
    int2   cell_id;   // wrapped integer cell id
};

struct TaVoronoiEdge {
    float  f1;
    float  edge;      // exact Euclidean distance to nearest cell border (cell units)
    float  cell_rand;
    float2 to_center; // feature_pt - p (in cell units)
    int2   cell_id;   // wrapped integer cell id
};

// ----------------------------------------------------------------------------
// Basic math & sRGB encoding
// ----------------------------------------------------------------------------

static inline int ta_modi(int i, int p) {
    int r = i % p;
    return (r < 0) ? (r + p) : r;
}

static inline int2 ta_modi2(int2 i, int2 p) {
    return int2(ta_modi(i.x, p.x), ta_modi(i.y, p.y));
}

static inline float ta_remap(float x, float a, float b) {
    return saturate((x - a) / (b - a));
}

static inline float2 ta_quintic2(float2 t) {
    return t * t * t * (t * (t * 6.0f - 15.0f) + 10.0f);
}

static inline float ta_smin(float a, float b, float k) {
    float h = max(k - abs(a - b), 0.0f) / max(k, 1e-5f);
    return min(a, b) - h * h * k * 0.25f;
}

static inline float ta_sd_capsule(float2 p, float2 a, float2 b, float r) {
    float2 pa = p - a;
    float2 ba = b - a;
    float h = saturate(dot(pa, ba) / max(dot(ba, ba), 1e-8f));
    return length(pa - ba * h) - r;
}

static inline float ta_lin_to_srgb_1(float c) {
    c = saturate(c);
    return (c <= 0.0031308f) ? (c * 12.92f) : (1.055f * pow(c, 1.0f / 2.4f) - 0.055f);
}

static inline float3 ta_lin_to_srgb(float3 c) {
    return float3(ta_lin_to_srgb_1(c.x), ta_lin_to_srgb_1(c.y), ta_lin_to_srgb_1(c.z));
}

// ----------------------------------------------------------------------------
// Deterministic integer hashes (PCG-style, -ffast-math safe)
// ----------------------------------------------------------------------------

static inline uint ta_hash_u32(uint x) {
    x ^= x >> 16u;
    x *= 0x7feb352du;
    x ^= x >> 15u;
    x *= 0x846ca68bu;
    x ^= x >> 16u;
    return x;
}

static inline float ta_u32_to_f01(uint x) {
    return float(x >> 8u) * (1.0f / 16777216.0f);
}

static inline float ta_hash11(int p, uint seed) {
    uint h = ta_hash_u32(uint(p) * 0x27d4eb2du ^ (seed * 0x9e3779b9u + 0x85ebca6bu));
    return ta_u32_to_f01(h);
}

static inline uint ta_hash2_u32(int2 p, uint seed) {
    uint h = uint(p.x) * 0x27d4eb2du ^ uint(p.y) * 0x165667b1u ^ (seed * 0x9e3779b9u + 0x85ebca6bu);
    return ta_hash_u32(h);
}

static inline float ta_hash21(int2 p, uint seed) {
    return ta_u32_to_f01(ta_hash2_u32(p, seed));
}

static inline float2 ta_hash22(int2 p, uint seed) {
    uint h0 = ta_hash2_u32(p, seed);
    uint h1 = ta_hash_u32(h0 ^ 0x9e3779b9u);
    return float2(ta_u32_to_f01(h0), ta_u32_to_f01(h1));
}

static inline float3 ta_hash23(int2 p, uint seed) {
    uint h0 = ta_hash2_u32(p, seed);
    uint h1 = ta_hash_u32(h0 ^ 0x9e3779b9u);
    uint h2 = ta_hash_u32(h1 ^ 0xc2b2ae35u);
    return float3(ta_u32_to_f01(h0), ta_u32_to_f01(h1), ta_u32_to_f01(h2));
}

static inline float2 ta_grad2(int2 p, uint seed) {
    float a = ta_hash21(p, seed) * TA_TAU;
    return float2(cos(a), sin(a));
}

// ----------------------------------------------------------------------------
// Exact integer-period periodic noise & Voronoi
// ----------------------------------------------------------------------------

// Periodic quintic value noise in [0, 1]
static inline float ta_pvnoise(float2 uv, int2 period, uint seed) {
    float2 p = uv * float2(period);
    int2 i0 = int2(floor(p));
    float2 f = p - float2(i0);
    float2 u = ta_quintic2(f);

    int2 c00 = ta_modi2(i0, period);
    int2 c10 = ta_modi2(i0 + int2(1, 0), period);
    int2 c01 = ta_modi2(i0 + int2(0, 1), period);
    int2 c11 = ta_modi2(i0 + int2(1, 1), period);

    float a = ta_hash21(c00, seed);
    float b = ta_hash21(c10, seed);
    float c = ta_hash21(c01, seed);
    float d = ta_hash21(c11, seed);

    return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}

// Periodic quintic gradient noise in approximately [-1, 1]
static inline float ta_pgnoise(float2 uv, int2 period, uint seed) {
    float2 p = uv * float2(period);
    int2 i0 = int2(floor(p));
    float2 f = p - float2(i0);
    float2 u = ta_quintic2(f);

    int2 c00 = ta_modi2(i0, period);
    int2 c10 = ta_modi2(i0 + int2(1, 0), period);
    int2 c01 = ta_modi2(i0 + int2(0, 1), period);
    int2 c11 = ta_modi2(i0 + int2(1, 1), period);

    float va = dot(ta_grad2(c00, seed), f);
    float vb = dot(ta_grad2(c10, seed), f - float2(1.0f, 0.0f));
    float vc = dot(ta_grad2(c01, seed), f - float2(0.0f, 1.0f));
    float vd = dot(ta_grad2(c11, seed), f - float2(1.0f, 1.0f));

    return clamp(mix(mix(va, vb, u.x), mix(vc, vd, u.x), u.y) * 1.41421356f, -1.0f, 1.0f);
}

// Periodic gradient fBm in [0, 1]
static inline float ta_pfbm(float2 uv, int2 base_period, int octaves, uint seed) {
    float sum = 0.0f;
    float amp = 0.5f;
    float norm = 0.0f;
    int2 per = base_period;
    for (int i = 0; i < octaves; ++i) {
        sum += amp * ta_pgnoise(uv, per, seed + uint(i) * 37u);
        norm += amp;
        amp *= 0.5f;
        per *= 2;
    }
    return saturate(0.5f + 0.5f * (sum / max(norm, 1e-5f)));
}

// Periodic signed gradient fBm in [-1, 1]
static inline float ta_pfbm_s(float2 uv, int2 base_period, int octaves, uint seed) {
    return ta_pfbm(uv, base_period, octaves, seed) * 2.0f - 1.0f;
}

// Periodic 2D warp vector in [-1, 1]^2
static inline float2 ta_pwarp2(float2 uv, int2 base_period, int octaves, uint seed) {
    return float2(
        ta_pfbm_s(uv, base_period, octaves, seed),
        ta_pfbm_s(uv, base_period, octaves, seed + 193u)
    );
}

// Periodic ridged multifractal in [0, 1] (1.0 on sharp ridges)
static inline float ta_pridged(float2 uv, int2 base_period, int octaves, uint seed) {
    float sum = 0.0f;
    float amp = 0.5f;
    float norm = 0.0f;
    float weight = 1.0f;
    int2 per = base_period;
    for (int i = 0; i < octaves; ++i) {
        float n = 1.0f - abs(ta_pgnoise(uv, per, seed + uint(i) * 53u));
        n = n * n * weight;
        weight = clamp(n * 1.6f, 0.25f, 1.0f);
        sum += n * amp;
        norm += amp;
        amp *= 0.5f;
        per *= 2;
    }
    return saturate(sum / max(norm, 1e-5f));
}

// 1-pass 3x3 periodic Voronoi
static inline TaVoronoiFast ta_pvoronoi_fast(float2 uv, int2 period, float jitter, uint seed) {
    float2 p = uv * float2(period);
    int2 n = int2(floor(p));
    float2 f = p - float2(n);

    float d1 = 1e9f;
    float d2 = 1e9f;
    float2 best_r = float2(0.0f);
    int2 best_id = int2(0);

    for (int j = -1; j <= 1; ++j) {
        for (int i = -1; i <= 1; ++i) {
            int2 g = int2(i, j);
            int2 cid = ta_modi2(n + g, period);
            float2 o = 0.5f + (ta_hash22(cid, seed) - 0.5f) * jitter;
            float2 r = float2(g) + o - f;
            float d = dot(r, r);
            if (d < d1) {
                d2 = d1;
                d1 = d;
                best_r = r;
                best_id = cid;
            } else if (d < d2) {
                d2 = d;
            }
        }
    }

    TaVoronoiFast res;
    res.f1 = sqrt(max(d1, 0.0f));
    res.f2 = sqrt(max(d2, 0.0f));
    res.edge = max(res.f2 - res.f1, 0.0f);
    res.to_center = best_r;
    res.cell_id = best_id;
    res.cell_rand = ta_hash21(best_id, seed + 911u);
    return res;
}

// 2-pass exact Euclidean distance-to-border periodic Voronoi (IQ method)
static inline TaVoronoiEdge ta_pvoronoi_edge(float2 uv, int2 period, float jitter, uint seed) {
    float2 p = uv * float2(period);
    int2 n = int2(floor(p));
    float2 f = p - float2(n);

    int2 mg = int2(0);
    float2 mr = float2(0.0f);
    int2 best_id = int2(0);
    float md = 1e9f;

    for (int j = -1; j <= 1; ++j) {
        for (int i = -1; i <= 1; ++i) {
            int2 g = int2(i, j);
            int2 cid = ta_modi2(n + g, period);
            float2 o = 0.5f + (ta_hash22(cid, seed) - 0.5f) * jitter;
            float2 r = float2(g) + o - f;
            float d = dot(r, r);
            if (d < md) {
                md = d;
                mr = r;
                mg = g;
                best_id = cid;
            }
        }
    }

    float f1 = sqrt(max(md, 0.0f));
    float me = 1e9f;
    for (int j = -2; j <= 2; ++j) {
        for (int i = -2; i <= 2; ++i) {
            int2 g = mg + int2(i, j);
            int2 cid = ta_modi2(n + g, period);
            float2 o = 0.5f + (ta_hash22(cid, seed) - 0.5f) * jitter;
            float2 r = float2(g) + o - f;
            float2 diff = r - mr;
            float len2 = dot(diff, diff);
            if (len2 > 1e-6f) {
                float ed = dot(0.5f * (mr + r), diff * rsqrt(len2));
                me = min(me, ed);
            }
        }
    }

    TaVoronoiEdge res;
    res.f1 = f1;
    res.edge = max(me, 0.0f);
    res.to_center = mr;
    res.cell_id = best_id;
    res.cell_rand = ta_hash21(best_id, seed + 911u);
    return res;
}

// ============================================================================
// Layer 6: PBR_MAT_ASHLAR_STONE
// Staggered 6-course running-bond ancient weathered limestone
// ============================================================================

static inline float ta_ashlar_row_edge(int r) {
    float j = (ta_hash11(ta_modi(r, 6), 601u) - 0.5f) * 0.26f;
    return (float(r) + j) * (1.0f / 6.0f);
}

static inline float ta_ashlar_col_edge(int ri, int cols, int c) {
    float j = (ta_hash21(int2(ta_modi(c, cols), ri), 613u) - 0.5f) * 0.44f;
    return (float(c) + j) / float(cols);
}

template <bool Full>
static inline float ta_ashlar_eval(float2 uv, thread TaMatOut& out) {
    // Organic settling + roughened chipped-edge domain warp
    float2 w_macro = ta_pwarp2(uv, int2(6, 6), 2, 619u) * 0.0052f;
    float2 w_chip  = ta_pwarp2(uv, int2(22, 22), 2, 641u) * 0.0044f;
    float2 w_fine  = ta_pwarp2(uv, int2(64, 64), 2, 659u) * 0.0017f;
    float2 uvw = uv + w_macro + w_chip + w_fine;

    // Locate course (row) in [0, 6)
    float vw = fract(uvw.y);
    int r0 = int(floor(vw * 6.0f));
    float y0 = ta_ashlar_row_edge(r0);
    float y1 = ta_ashlar_row_edge(r0 + 1);
    if (vw < y0) {
        r0 -= 1;
        y1 = y0;
        y0 = ta_ashlar_row_edge(r0);
    } else if (vw >= y1) {
        r0 += 1;
        y0 = y1;
        y1 = ta_ashlar_row_edge(r0 + 1);
    }
    int ri = ta_modi(r0, 6);

    // Variable block count & widths per course
    int cols = (ri == 1 || ri == 4) ? 4 : 3;
    float row_off = float(ri & 1) * (0.5f / float(cols)) + (ta_hash11(ri, 607u) - 0.5f) * 0.16f;
    float uw = fract(uvw.x - row_off);
    int c0 = int(floor(uw * float(cols)));
    float x0 = ta_ashlar_col_edge(ri, cols, c0);
    float x1 = ta_ashlar_col_edge(ri, cols, c0 + 1);
    if (uw < x0) {
        c0 -= 1;
        x1 = x0;
        x0 = ta_ashlar_col_edge(ri, cols, c0);
    } else if (uw >= x1) {
        c0 += 1;
        x0 = x1;
        x1 = ta_ashlar_col_edge(ri, cols, c0 + 1);
    }
    int ci = ta_modi(c0, cols);

    int2 bid = int2(ci, ri);
    float3 brand = ta_hash23(bid, 673u);
    float2 brand2 = ta_hash22(bid, 691u);

    float dx = min(uw - x0, x1 - uw);
    float d_bot = vw - y0;
    float d_top = y1 - vw;
    float dy = min(d_bot, d_top);

    // Slightly weathered rounded-corner box SDF (inward positive)
    float cr = 0.0085f + brand.x * 0.0085f;
    float2 q = float2(cr - dx, cr - dy);
    float d_edge = (q.x > 0.0f && q.y > 0.0f) ? (cr - length(q)) : min(dx, dy);

    // Local block coordinates [0, 1]^2 (seamless across tile wrap)
    float2 bl = float2((uw - x0) / max(x1 - x0, 1e-4f), (vw - y0) / max(y1 - y0, 1e-4f));

    // Tighter, rougher mortar joints & crisp organic angular edge chipping
    float joint_var = ta_pgnoise(uv, int2(18, 18), 701u) * 0.0019f
                    + ta_pgnoise(uv, int2(48, 48), 705u) * 0.0009f;
    float mortar_hw = max(0.0019f, 0.0042f + joint_var);
    float bevel_w   = 0.0135f + brand.y * 0.0075f;
    float chip_n    = ta_pfbm(uv, int2(26, 26), 3, 709u);
    float chip_j    = ta_pridged(uv, int2(18, 18), 2, 713u);
    float rim_zone  = 1.0f - smoothstep(mortar_hw, mortar_hw + 0.036f, d_edge);
    float corner_z  = (1.0f - smoothstep(0.004f, 0.038f, dx)) * (1.0f - smoothstep(0.004f, 0.038f, dy));
    float chip_bite = saturate(smoothstep(0.46f, 0.74f, chip_n * 0.70f + chip_j * 0.42f) * rim_zone
                               + corner_z * smoothstep(0.42f, 0.72f, chip_n) * 0.55f);

    float d_chipped  = d_edge - chip_bite * 0.0065f;
    float block_mask = smoothstep(mortar_hw - 0.0014f, mortar_hw + 0.0018f, d_chipped);
    float bevel_t    = ta_remap(d_edge - chip_bite * 0.0125f, mortar_hw, mortar_hw + bevel_w);
    float bevel      = pow(smoothstep(0.0f, 1.0f, bevel_t), 0.58f);

    // Per-block height offset, subtle 2D tilt, and gentle dressed pillowing
    float b_off = (brand.z - 0.5f) * 0.16f;
    float2 tilt_dir = (brand2 - 0.5f) * 0.11f;
    float b_tilt = dot(bl - 0.5f, tilt_dir);
    float pillow = smoothstep(0.0f, 0.06f, d_edge) * 0.032f;

    // Per-block shifted UV for stone micro-detail (still periodic!)
    float2 suv = uv + brand2 * 0.73f;
    float undul = ta_pfbm_s(suv, int2(8, 8), 3, 719u) * 0.072f;
    float strata = ta_pfbm_s(suv + float2(0.0f, undul * 0.14f), int2(6, 36), 3, 727u) * 0.034f;

    // Fine hand-dressed diagonal chisel marks (continuous inside each block)
    float ch_ang = (brand.x - 0.5f) * 0.9f + 0.35f;
    float2 ch_dir = float2(cos(ch_ang), sin(ch_ang));
    float ch_coord = dot(float2(uw - x0, vw - y0), ch_dir) * 145.0f;
    float ch_mod = smoothstep(0.32f, 0.75f, ta_pfbm(suv, int2(12, 12), 2, 733u));
    float chisel = sin(ch_coord * TA_TAU * 0.5f + undul * 8.0f) * 0.012f * ch_mod * (0.4f + 0.6f * brand.y);

    // Pitted travertine pores (horizontally elongated crisp voids)
    float p1 = ta_pvnoise(suv, int2(48, 112), 739u);
    float p2 = ta_pvnoise(suv, int2(96, 192), 743u);
    float pore_mask = smoothstep(0.36f, 0.66f, ta_pfbm(suv, int2(10, 20), 2, 751u));
    float pores = (1.0f - smoothstep(0.06f, 0.22f, p1)) * 0.78f * pore_mask
                + (1.0f - smoothstep(0.04f, 0.16f, p2)) * 0.48f;
    pores = saturate(pores);

    // Subtle organic diagonal hairline cracks on ~55% of blocks
    float crack = 0.0f;
    if (brand.x > 0.42f) {
        float c_sign = (brand2.x > 0.5f) ? 1.0f : -1.0f;
        float c_ang  = c_sign * (0.52f + 0.48f * brand2.y);
        float2 c_nrm = float2(cos(c_ang), sin(c_ang));
        float2 c_tan = float2(-c_nrm.y, c_nrm.x);
        float2 bp    = float2(uw - 0.5f * (x0 + x1), vw - 0.5f * (y0 + y1));
        float c_off  = (brand.y - 0.5f) * (x1 - x0) * 0.48f;
        float c_jag  = ta_pfbm_s(suv, int2(20, 20), 3, 757u) * 0.018f
                     + ta_pgnoise(suv, int2(56, 56), 763u) * 0.0045f;
        float d_line = abs(dot(bp, c_nrm) - c_off + c_jag);
        float along  = dot(bp, c_tan);
        float pinch  = smoothstep(-0.11f, 0.02f, along * c_sign + (brand.z - 0.5f) * 0.08f);
        float c_w    = mix(0.0012f, 0.0032f, pinch);
        float diag_c = (1.0f - smoothstep(0.0f, c_w, d_line)) * (0.45f + 0.55f * pinch);
        float cr_n   = ta_pridged(suv + w_macro * 2.5f, int2(10, 10), 3, 759u);
        float sec_c  = smoothstep(0.87f, 0.965f, cr_n) * 0.65f;
        crack = saturate(max(diag_c, sec_c)) * smoothstep(0.42f, 0.62f, brand.x);
    }

    // Fine limestone mineral grain
    float grain = (ta_pvnoise(uv, int2(160, 160), 761u) - 0.5f) * 0.026f
                + (ta_pvnoise(uv, int2(280, 280), 769u) - 0.5f) * 0.014f;

    // Mortar bed (gritty recessed lime mortar)
    float m_grit = ta_pfbm(uv, int2(48, 48), 3, 773u);
    float m_h = 0.09f + m_grit * 0.11f;

    // Tiny lush moss tufts tucked in lower horizontal creases & mortar pockets
    float moss_macro = ta_pfbm(uv, int2(4, 4), 2, 787u);
    float moss_clump = ta_pfbm(uv, int2(36, 36), 3, 797u);
    float moss_fine  = ta_pvnoise(uv, int2(96, 96), 803u);
    float bot_crease = (1.0f - smoothstep(0.001f, 0.024f, d_bot)) * 0.95f
                     + (1.0f - smoothstep(0.001f, 0.012f, d_top)) * 0.45f
                     + (1.0f - smoothstep(0.001f, 0.011f, d_chipped)) * 0.55f;
    float moss = smoothstep(0.48f, 0.68f, moss_macro * 0.56f + moss_clump * 0.50f + moss_fine * 0.18f)
               * saturate(bot_crease);

    float stone_h = 0.23f + bevel * (0.55f + b_off + b_tilt + pillow)
                  + bevel * (undul + strata + chisel - pores * 0.15f - crack * 0.24f - chip_bite * 0.14f + grain);
    float h = mix(m_h, max(stone_h, m_h), block_mask);
    h += moss * (0.028f + moss_clump * 0.036f) * (1.0f - 0.45f * bevel);
    h = saturate(h);

    if (Full) {
        // Richer per-block warm ivory / golden sandstone / weathered cool grey / taupe
        float3 col_ivory = float3(0.57f, 0.50f, 0.37f);
        float3 col_sand  = float3(0.47f, 0.32f, 0.175f);
        float3 col_grey  = float3(0.235f, 0.242f, 0.232f);
        float3 col_taupe = float3(0.36f, 0.30f, 0.23f);

        float3 base = mix(col_ivory, col_sand, smoothstep(0.12f, 0.85f, brand.x));
        base = mix(base, col_grey, smoothstep(0.24f, 0.82f, brand.y) * 0.76f);
        base = mix(base, col_taupe, smoothstep(0.45f, 0.92f, brand2.x) * 0.38f);
        base *= 0.80f + 0.34f * brand.z;

        // Sedimentary banding & weathering mottling
        float mottle = ta_pfbm(suv, int2(10, 10), 3, 809u);
        base *= 0.80f + 0.36f * mottle;
        base += float3(0.042f, 0.030f, 0.015f) * (strata * 18.0f);

        // Bright weathered pale edge wear on bevel shoulder & chipped rims
        float shoulder = smoothstep(0.22f, 0.82f, bevel_t)
                       * (1.0f - smoothstep(0.82f, 1.0f, ta_remap(d_edge, mortar_hw, mortar_hw + bevel_w + 0.016f)));
        float wear = saturate(shoulder * (0.52f + 0.68f * mottle) + chip_bite * 0.68f);
        float3 col_wear = mix(base * 1.32f, float3(0.64f, 0.58f, 0.47f), 0.62f);
        base = mix(base, col_wear, wear * 0.50f);

        // Subtle warm grime & dampness near lower crease of each block
        float grime = (1.0f - smoothstep(0.004f, 0.046f, d_bot)) * (0.42f + 0.58f * mottle);
        base = mix(base, float3(0.135f, 0.118f, 0.088f), grime * 0.42f);

        // Darken travertine pores, chipped pits & diagonal hairline cracks
        base = mix(base, base * 0.30f, saturate(pores * 0.85f + crack * 0.95f));

        // Recessed mortar albedo
        float3 col_mortar = mix(float3(0.085f, 0.076f, 0.062f), float3(0.175f, 0.156f, 0.125f), m_grit);
        float3 alb = mix(col_mortar, base, block_mask);

        // Tiny olive-emerald moss tufts in lower creases
        float3 col_moss = mix(float3(0.042f, 0.095f, 0.022f),
                              float3(0.135f, 0.195f, 0.044f),
                              saturate(moss_clump * 0.65f + moss_fine * 0.45f));
        alb = mix(alb, col_moss, moss * 0.88f);

        // Roughness
        float r_stone = 0.76f + (0.5f - mottle) * 0.16f + grain * 1.8f;
        r_stone -= wear * 0.14f;
        r_stone = mix(r_stone, 0.95f, saturate(pores * 0.8f + crack * 0.88f));
        float r_mortar = 0.91f + m_grit * 0.06f;
        float rough = mix(r_mortar, r_stone, block_mask);
        rough = mix(rough, 0.92f, moss * 0.78f);

        // AO
        float ao_joint = mix(0.16f, 1.0f, smoothstep(mortar_hw - 0.0015f, mortar_hw + bevel_w * 0.90f, d_chipped));
        float ao = ao_joint * (1.0f - pores * 0.50f) * (1.0f - crack * 0.66f) * (1.0f - chip_bite * 0.24f);
        ao *= 1.0f - grime * 0.18f;

        out.albedo_lin = alb;
        out.rough = clamp(rough, 0.04f, 0.98f);
        out.ao = saturate(ao);
        out.height = h;
    }
    return h;
}

// ============================================================================
// Layer 7: PBR_MAT_FLAGSTONE
// Fitted irregular polygonal courtyard flagstones with mossy-sandy joints
// ============================================================================

template <bool Full>
static inline float ta_flagstone_eval(float2 uv, thread TaMatOut& out) {
    float2 w_macro = ta_pwarp2(uv, int2(6, 6), 2, 1013u) * 0.016f;
    float2 w_med   = ta_pwarp2(uv, int2(20, 20), 2, 1031u) * 0.0042f;
    float2 uvw = uv + w_macro + w_med;

    TaVoronoiEdge vor = ta_pvoronoi_edge(uvw, int2(5, 5), 0.84f, 1049u);
    float3 srand = ta_hash23(vor.cell_id, 1061u);
    float2 srand2 = ta_hash22(vor.cell_id, 1087u);

    // Joint width & wide chamfered bevel (in Voronoi cell units, 1 cell = 0.2 UV)
    float j_var = ta_pgnoise(uv, int2(18, 18), 1093u) * 0.009f;
    float gap = 0.032f + j_var;
    float bevel_w = 0.115f + srand.x * 0.035f;

    float chip_n = ta_pfbm(uv, int2(24, 24), 3, 1103u);
    float chip = smoothstep(0.55f, 0.82f, chip_n) * (1.0f - smoothstep(gap, gap + 0.16f, vor.edge));

    float slab_mask = smoothstep(gap - 0.008f, gap + 0.008f, vor.edge);
    float bevel_t = ta_remap(vor.edge - chip * 0.038f, gap, gap + bevel_w);
    // Crisp chamfer with softly rounded shoulder
    float bevel = smoothstep(0.0f, 1.0f, pow(bevel_t, 0.72f));

    // Foot-worn smoother slab center mask
    float center_wear = smoothstep(0.08f, 0.34f, vor.edge) * (1.0f - smoothstep(0.15f, 0.62f, vor.f1) * 0.45f);
    center_wear = saturate(center_wear);

    // Per-slab height offset & gentle tilt
    float s_off = (srand.y - 0.5f) * 0.12f;
    float s_tilt = dot(vor.to_center, (srand2 - 0.5f) * 0.14f);

    // Stone surface relief (attenuated in foot-worn centers)
    float2 suv = uv + srand2 * 0.61f;
    float rough_amp = mix(1.0f, 0.38f, center_wear);
    float undul = ta_pfbm_s(suv, int2(8, 8), 3, 1117u) * 0.055f;
    float cleft = ta_pfbm_s(suv, int2(20, 20), 3, 1129u) * 0.038f * rough_amp;
    float pits_n = ta_pvnoise(suv, int2(64, 64), 1151u);
    float pits = (1.0f - smoothstep(0.04f, 0.16f, pits_n)) * rough_amp;
    float grain = (ta_pvnoise(uv, int2(160, 160), 1163u) - 0.5f) * 0.022f * mix(1.0f, 0.45f, center_wear);

    // Subtle cracks on ~45% of slabs
    float crack = 0.0f;
    if (srand.z > 0.54f) {
        float cn = ta_pridged(suv + w_macro * 1.4f, int2(7, 7), 3, 1171u);
        crack = smoothstep(0.87f, 0.965f, cn) * smoothstep(0.54f, 0.78f, srand.z);
    }

    // Mossy-sandy recessed mortar with tiny grit pebbles
    float sand_n = ta_pfbm(uv, int2(40, 40), 3, 1181u);
    float peb_n  = ta_pvnoise(uv, int2(96, 96), 1187u);
    float peb    = smoothstep(0.76f, 0.94f, peb_n);
    float mortar_h = 0.11f + sand_n * 0.10f + peb * 0.06f;

    float moss_macro = ta_pfbm(uv, int2(3, 3), 2, 1193u);
    float moss_tuft  = ta_pfbm(uv, int2(36, 36), 3, 1201u);
    float joint_zone = 1.0f - smoothstep(gap * 0.6f, gap + 0.065f, vor.edge);
    float moss = smoothstep(0.42f, 0.68f, moss_macro * 0.62f + moss_tuft * 0.58f) * joint_zone;

    float slab_h = 0.25f + bevel * (0.52f + s_off + s_tilt + center_wear * 0.025f)
                 + bevel * (undul + cleft - pits * 0.09f - crack * 0.19f - chip * 0.08f + grain);
    float h = mix(mortar_h, max(slab_h, mortar_h), slab_mask);
    h += moss * (0.045f + moss_tuft * 0.055f);
    h = saturate(h);

    if (Full) {
        // Warm slate, buff limestone, dusty blue-grey, muted terracotta-taupe
        float3 c_slate = float3(0.25f, 0.245f, 0.235f);
        float3 c_buff  = float3(0.39f, 0.335f, 0.255f);
        float3 c_blue  = float3(0.21f, 0.235f, 0.265f);
        float3 c_taupe = float3(0.34f, 0.265f, 0.215f);

        float3 base = mix(c_slate, c_buff, smoothstep(0.15f, 0.85f, srand.x));
        base = mix(base, c_blue, smoothstep(0.45f, 0.92f, srand.y) * 0.55f);
        base = mix(base, c_taupe, smoothstep(0.55f, 0.95f, srand.z) * 0.48f);

        float mottle = ta_pfbm(suv, int2(10, 10), 3, 1213u);
        base *= 0.82f + 0.34f * mottle;

        // Slightly warmer, softly burnished foot-worn centers
        base = mix(base, base * float3(1.12f, 1.09f, 1.04f) + float3(0.02f, 0.016f, 0.01f), center_wear * 0.55f);

        // Pale weathered chamfer shoulder
        float shoulder = smoothstep(0.25f, 0.80f, bevel_t) * (1.0f - smoothstep(0.80f, 1.0f, ta_remap(vor.edge, gap, gap + bevel_w + 0.05f)));
        float wear = saturate(shoulder * (0.5f + 0.6f * mottle) + chip * 0.5f);
        base = mix(base, float3(0.48f, 0.45f, 0.39f), wear * 0.40f);

        // Pits & cracks
        base = mix(base, base * 0.35f, saturate(pits * 0.7f + crack * 0.92f));

        // Sandy mortar + pebbles
        float3 c_sand = mix(float3(0.16f, 0.13f, 0.09f), float3(0.26f, 0.215f, 0.15f), sand_n);
        c_sand = mix(c_sand, float3(0.32f, 0.29f, 0.24f), peb * 0.55f);
        float3 alb = mix(c_sand, base, slab_mask);

        // Lush olive-emerald moss cushions with golden-green tips
        float3 c_moss = mix(float3(0.065f, 0.115f, 0.036f), float3(0.155f, 0.215f, 0.062f), smoothstep(0.35f, 0.85f, moss_tuft));
        alb = mix(alb, c_moss, moss * 0.88f);

        // Roughness: smoother foot-worn centers (0.48..0.60), rougher edges & mortar
        float r_slab = mix(0.80f, 0.51f, center_wear) + (0.5f - mottle) * 0.10f;
        r_slab -= wear * 0.06f;
        r_slab = mix(r_slab, 0.93f, saturate(pits * 0.7f + crack * 0.85f));
        float r_mortar = 0.90f + sand_n * 0.06f - peb * 0.12f;
        float rough = mix(r_mortar, r_slab, slab_mask);
        rough = mix(rough, 0.91f, moss * 0.80f);

        // AO
        float ao_joint = mix(0.24f, 1.0f, smoothstep(gap - 0.006f, gap + bevel_w * 0.78f, vor.edge));
        float ao = ao_joint * (1.0f - crack * 0.62f) * (1.0f - pits * 0.35f);
        ao = mix(ao, 0.55f + 0.40f * moss_tuft, moss * 0.55f);

        out.albedo_lin = alb;
        out.rough = clamp(rough, 0.04f, 0.98f);
        out.ao = saturate(ao);
        out.height = h;
    }
    return h;
}

// ============================================================================
// Layer 8: PBR_MAT_BARK_PINE
// Deeply furrowed vertical overlapping scaly reddish-cinnamon/charcoal pine bark
// ============================================================================

template <bool Full>
static inline float ta_bark_pine_eval(float2 uv, thread TaMatOut& out) {
    // Strong organic wavy braided vertical domain warp (strictly periodic)
    float wx1 = ta_pfbm_s(uv, int2(4, 2), 3, 2003u) * 0.068f;
    float wx2 = ta_pfbm_s(uv, int2(12, 4), 2, 2017u) * 0.024f;
    float wx3 = ta_pfbm_s(uv, int2(28, 10), 2, 2027u) * 0.0085f;
    float wy1 = ta_pfbm_s(uv, int2(6, 3), 2, 2029u) * 0.028f;
    float2 uvw = uv + float2(wx1 + wx2 + wx3, wy1);

    // 4:1 - 6:1 vertically elongated bark plates & overlapping scaly platelets
    TaVoronoiEdge v1 = ta_pvoronoi_edge(uvw, int2(11, 2), 0.86f, 2039u);                      // 5.5:1
    TaVoronoiFast v2 = ta_pvoronoi_fast(uvw + float2(0.19f, 0.37f), int2(20, 4), 0.88f, 2053u); // 5.0:1
    TaVoronoiFast v3 = ta_pvoronoi_fast(uvw + float2(0.41f, 0.13f), int2(32, 8), 0.88f, 2069u); // 4.0:1

    // Continuous braided narrow deep vertical fissures (5:1 - 5.5:1)
    float r_main   = ta_pridged(uvw, int2(10, 2), 3, 2063u);
    float r_sub    = ta_pridged(uvw, int2(22, 4), 3, 2077u);
    float furrow1  = smoothstep(0.68f, 0.92f, r_main);
    float furrow2  = smoothstep(0.74f, 0.95f, r_sub);

    // Flaky layered vertical bark modulation (used to roughen fissure width & steps)
    float flake_n  = ta_pfbm(uvw, int2(18, 4), 3, 2081u);
    float flake_hi = ta_pfbm(uvw, int2(36, 9), 2, 2085u);

    // Narrow, irregular primary vertical fissure (NOT wide rounded pebble moats!)
    float fiss_w   = 0.055f + 0.048f * flake_n;
    float fiss1    = 1.0f - smoothstep(0.0f, fiss_w, v1.edge);
    float p_raw    = smoothstep(0.012f, 0.155f + 0.05f * flake_n, v1.edge);

    // Terraced, stacked peeling bark laminations stepping down into each furrow
    float lam_sig  = saturate(p_raw * 0.72f + flake_n * 0.34f - furrow1 * 0.42f);
    float ls       = lam_sig * 4.5f;
    float lam_step = (floor(ls) + smoothstep(0.0f, 0.24f, fract(ls))) / 4.5f;
    float plate1   = mix(pow(max(p_raw, 0.0f), 0.52f), lam_step, 0.48f) * (1.0f - fiss1 * 0.88f);

    // Overlapping vertical shingle tilt (scales lift slightly toward lower edge)
    float tilt1 = clamp(-v1.to_center.y * 0.20f, -0.12f, 0.12f);
    float tilt2 = clamp(-v2.to_center.y * 0.24f, -0.14f, 0.14f);
    float tilt3 = clamp(-v3.to_center.y * 0.18f, -0.10f, 0.10f);

    // Crisp overlapping secondary & tertiary scaly bark flakes
    float seam2  = 1.0f - smoothstep(0.0f, 0.085f, v2.edge);
    float seam3  = 1.0f - smoothstep(0.0f, 0.095f, v3.edge);
    float scale2 = (1.0f - seam2) * (0.55f + 0.45f * v2.cell_rand) + tilt2;
    float scale3 = (1.0f - seam3) * (0.55f + 0.45f * v3.cell_rand) + tilt3;

    float fs = flake_hi * 4.0f;
    float flake_step = (floor(fs) + smoothstep(0.0f, 0.25f, fract(fs))) / 4.0f;

    // Fine 6:1 vertical fibrous bark grain
    float fiber = ta_pfbm(uvw, int2(96, 16), 2, 2089u) * 0.62f
                + ta_pvnoise(uvw, int2(192, 32), 2099u) * 0.38f;

    // Combine deeply furrowed, flaky, layered vertical ridge height
    float h_plate = plate1 * (0.56f + 0.22f * v1.cell_rand + tilt1);
    h_plate += plate1 * (scale2 * 0.20f + scale3 * 0.10f + (flake_step - 0.5f) * 0.16f);
    h_plate += (fiber - 0.5f) * 0.115f * (0.30f + 0.70f * plate1);
    h_plate *= 1.0f - furrow1 * 0.68f;
    h_plate *= 1.0f - furrow2 * 0.38f;
    h_plate -= (seam2 * 0.08f + seam3 * 0.04f) * plate1;
    h_plate = saturate(h_plate);

    // Subtle crisp pale-sage lichen flecks clinging to weathered outer ridges
    float lic_macro = ta_pfbm(uv, int2(5, 4), 2, 2111u);
    float lic_med   = ta_pfbm(uv, int2(28, 22), 3, 2129u);
    float lic_fine  = ta_pvnoise(uv, int2(96, 96), 2137u);
    float ridge_mask = smoothstep(0.46f, 0.74f, h_plate) * (1.0f - max(fiss1, furrow1));
    float lichen = smoothstep(0.69f, 0.78f, lic_macro * 0.42f + lic_med * 0.52f + lic_fine * 0.24f)
                 * ridge_mask;

    float h = saturate(0.04f + h_plate * 0.94f + lichen * (0.026f + 0.020f * lic_fine));

    if (Full) {
        // Deep charred-umber fissures, warm reddish-cinnamon-umber inner flakes,
        // weathered dark charcoal-brown outer ridges with subtle ashy crest wear
        float3 c_fissure  = float3(0.015f, 0.009f, 0.007f);
        float3 c_umber    = float3(0.115f, 0.048f, 0.024f);
        float3 c_cinnamon = float3(0.225f, 0.084f, 0.036f);
        float3 c_charcoal = float3(0.068f, 0.055f, 0.047f);
        float3 c_bark_mid = float3(0.118f, 0.094f, 0.076f);
        float3 c_ash      = float3(0.168f, 0.142f, 0.118f);

        // Freshly peeled inner flakes show rich reddish-cinnamon-umber
        float peel = smoothstep(0.28f, 0.78f, v2.cell_rand * 0.55f + flake_n * 0.45f);
        float3 c_inner = mix(c_umber, c_cinnamon, peel);

        // Weathered dark charcoal-brown outer ridges
        float3 c_outer = mix(c_charcoal, c_bark_mid, smoothstep(0.22f, 0.78f, v1.cell_rand * 0.55f + fiber * 0.45f));
        c_outer = mix(c_outer, c_ash, smoothstep(0.62f, 0.94f, h_plate * 0.65f + flake_hi * 0.45f) * 0.48f);

        // Inner cinnamon shows on stepped flanks & scattered peeled platelets
        float deep_fiss = saturate(max(fiss1, furrow1 * 0.92f) + furrow2 * 0.42f);
        float mid_t = smoothstep(0.08f, 0.36f, h_plate) * (1.0f - deep_fiss * 0.85f);
        float outer_mask = smoothstep(0.36f, 0.66f, h_plate)
                         * smoothstep(0.20f, 0.68f, v1.cell_rand * 0.55f + (1.0f - v2.cell_rand) * 0.45f + 0.22f * flake_step);
        float3 alb = mix(c_fissure, c_inner, mid_t);
        alb = mix(alb, c_outer, outer_mask * 0.86f);

        // Crisp dark flake-layer undercuts & fine vertical fibrous striation
        float step_edge = 1.0f - smoothstep(0.0f, 0.22f, fract(ls));
        alb *= 1.0f - step_edge * 0.28f * plate1;
        alb *= 1.0f - (seam2 * 0.42f + seam3 * 0.26f) * plate1;
        alb *= 0.74f + 0.48f * fiber;
        alb = mix(alb, c_fissure, deep_fiss * 0.78f);

        // Subtle pale-sage lichen flecks
        float3 c_lic = mix(float3(0.125f, 0.175f, 0.112f),
                           float3(0.255f, 0.315f, 0.215f),
                           smoothstep(0.25f, 0.80f, lic_fine));
        alb = mix(alb, c_lic, lichen * 0.84f);

        // Roughness: slightly smoother freshly flaked cinnamon, matte outer bark & fissures
        float rough = mix(0.96f, 0.84f, mid_t);
        rough = mix(rough, 0.72f, (1.0f - outer_mask) * mid_t * 0.50f);
        rough += (0.5f - fiber) * 0.09f;
        rough = mix(rough, 0.96f, deep_fiss * 0.75f);
        rough = mix(rough, 0.91f, lichen * 0.80f);

        // Dramatic deep vertical fissure & scaly-undercut AO
        float ao = mix(0.08f, 0.98f, smoothstep(0.04f, 0.64f, h_plate));
        ao *= 1.0f - deep_fiss * 0.62f;
        ao *= 1.0f - (seam2 * 0.32f + seam3 * 0.18f);
        ao *= 1.0f - step_edge * 0.20f;

        out.albedo_lin = alb;
        out.rough = clamp(rough, 0.04f, 0.98f);
        out.ao = saturate(ao);
        out.height = h;
    }
    return h;
}

// ============================================================================
// Layer 9: PBR_MAT_BARK_BIRCH
// Warm creamy-silver birch bark with lenticels, peeling strips, diamond knots
// ============================================================================

// Returns (dash_mask, lip_mask) for one periodic layer of horizontal lenticels
static inline float2 ta_birch_lenticel_layer(float2 uv, int2 period, float density, float len_scale, float thick, uint seed) {
    float2 p = uv * float2(period);
    int2 ip = int2(floor(p));
    float2 fp = p - float2(ip);

    float best_dash = 0.0f;
    float best_lip  = 0.0f;
    float inv_px = 1.0f / float(period.x);
    float inv_py = 1.0f / float(period.y);

    for (int ox = -1; ox <= 1; ++ox) {
        int2 cid = ta_modi2(ip + int2(ox, 0), period);
        float3 rnd = ta_hash23(cid, seed);
        if (rnd.x > density) continue;

        float2 center = float2(float(ox) + 0.2f + 0.6f * rnd.y, 0.28f + 0.44f * rnd.z);
        float2 d_uv = float2((fp.x - center.x) * inv_px, (fp.y - center.y) * inv_py);

        float half_len = (0.18f + 0.58f * ta_hash21(cid, seed + 17u)) * inv_px * len_scale;
        float tx = abs(d_uv.x) / max(half_len, 1e-5f);
        if (tx >= 1.25f) continue;

        // Tapered horizontal dash profile
        float taper = sqrt(max(1.0f - min(tx * tx, 1.0f), 0.0f));
        float th = thick * (0.55f + 0.70f * rnd.z) * max(taper, 0.08f);
        float dy = abs(d_uv.y);
        float dash = (1.0f - smoothstep(th * 0.35f, th, dy)) * (1.0f - smoothstep(0.82f, 1.02f, tx));
        float lip  = smoothstep(th * 0.5f, th * 1.15f, dy) * (1.0f - smoothstep(th * 1.15f, th * 2.1f, dy))
                   * (1.0f - smoothstep(0.75f, 1.05f, tx));
        best_dash = max(best_dash, dash);
        best_lip  = max(best_lip, lip);
    }
    return float2(best_dash, best_lip);
}

template <bool Full>
static inline float ta_bark_birch_eval(float2 uv, thread TaMatOut& out) {
    // Gentle organic horizontal warp
    float wy = ta_pfbm_s(uv, int2(3, 6), 2, 3001u) * 0.008f;
    float wx = ta_pfbm_s(uv, int2(4, 12), 2, 3011u) * 0.006f;
    float2 uvw = uv + float2(wx, wy);

    // Subtle papery horizontal banding & micro-grain
    float band1 = ta_pfbm(uvw, int2(2, 10), 3, 3019u);
    float band2 = ta_pfbm(uvw, int2(3, 28), 2, 3023u);
    float paper_grain = ta_pvnoise(uvw, int2(20, 140), 3037u) * 0.6f
                      + ta_pvnoise(uvw, int2(64, 200), 3041u) * 0.4f;

    // 3 scales of crisp horizontal dark-brown lenticel dashes
    float2 l1 = ta_birch_lenticel_layer(uvw, int2(5, 42),  0.52f, 0.72f, 0.0024f, 3049u);
    float2 l2 = ta_birch_lenticel_layer(uvw, int2(9, 84),  0.58f, 0.68f, 0.0016f, 3061u);
    float2 l3 = ta_birch_lenticel_layer(uvw, int2(15, 148), 0.50f, 0.62f, 0.0011f, 3067u);
    float lent = saturate(max(l1.x, max(l2.x * 0.90f, l3.x * 0.75f)));
    float lent_lip = saturate(max(l1.y, l2.y * 0.7f));

    // Peeling warm-amber inner-bark horizontal strips with curled raised rim
    float peel_mask = 0.0f;
    float peel_curl = 0.0f;
    float peel_shad = 0.0f;
    {
        int2 per = int2(3, 12);
        float2 p = (uvw + float2(0.0f, ta_pgnoise(uv, int2(12, 24), 3079u) * 0.003f)) * float2(per);
        int2 ip = int2(floor(p));
        float2 fp = p - float2(ip);
        for (int ox = -1; ox <= 1; ++ox) {
            int2 cid = ta_modi2(ip + int2(ox, 0), per);
            float3 rnd = ta_hash23(cid, 3083u);
            if (rnd.x > 0.24f) continue;

            float cx = float(ox) + 0.5f + (rnd.y - 0.5f) * 0.35f;
            float cy = 0.5f + (rnd.z - 0.5f) * 0.22f;
            float hw = 0.24f + 0.42f * ta_hash21(cid, 3089u);
            float hh = 0.14f + 0.20f * rnd.z;

            float tear = ta_pgnoise(uv, int2(24, 48), 3109u) * 0.06f;
            float dx = (fp.x - cx) + tear;
            float dy = abs(fp.y - cy) + tear * 0.35f;
            float in_y = 1.0f - smoothstep(hh * 0.72f, hh, dy);
            float in_x = (1.0f - smoothstep(hw * 0.85f, hw, abs(dx)));
            float pm = in_x * in_y;

            // Curled papery edge on one side (left or right depending on rnd.y)
            float side = (rnd.y > 0.5f) ? 1.0f : -1.0f;
            float edge_d = (dx * side) - hw; // 0 right at the curled edge
            float cu = (edge_d - 0.035f) / 0.055f;
            float su = (edge_d + 0.030f) / 0.045f;
            float curl = exp(-(cu * cu)) * in_y;
            float shad = exp(-(su * su)) * in_y;

            peel_mask = max(peel_mask, pm);
            peel_curl = max(peel_curl, curl);
            peel_shad = max(peel_shad, shad);
        }
    }

    // Occasional dark diamond knots (branch scars) on periodic (2, 3) grid
    float knot_mask = 0.0f;
    float knot_collar = 0.0f;
    float knot_ridge = 0.0f;
    {
        int2 per = int2(2, 3);
        float2 p = uvw * float2(per);
        int2 ip = int2(floor(p));
        float2 fp = p - float2(ip);
        for (int oy = -1; oy <= 1; ++oy) {
            for (int ox = -1; ox <= 1; ++ox) {
                int2 cid = ta_modi2(ip + int2(ox, oy), per);
                float3 rnd = ta_hash23(cid, 3119u);
                if (rnd.x > 0.48f) continue;

                float2 c = float2(float(ox), float(oy)) + 0.25f + 0.50f * rnd.yz;
                float2 d = (fp - c) / float2(per); // in UV units
                float rx = 0.068f + 0.045f * rnd.y;
                float ry = 0.022f + 0.016f * rnd.z;

                // Pinched curved diamond / eye SDF
                float nx = abs(d.x) / rx;
                float ny = abs(d.y + 0.004f * (nx * nx)) / ry;
                float kd = pow(max(nx, 1e-6f), 0.85f) + pow(max(ny, 1e-6f), 0.90f);
                float wob = ta_pgnoise(uv, int2(20, 32), 3121u) * 0.14f;
                kd += wob;

                float km = 1.0f - smoothstep(0.78f, 1.02f, kd);
                float kc = smoothstep(0.82f, 1.08f, kd) * (1.0f - smoothstep(1.08f, 1.48f, kd));
                float kr = 0.5f + 0.5f * sin(kd * 22.0f + ta_pgnoise(uv, int2(32, 32), 3137u) * 3.0f);
                if (km > knot_mask) {
                    knot_mask = km;
                    knot_ridge = kr * (0.4f + 0.6f * ta_pfbm(uv, int2(36, 36), 2, 3163u));
                }
                knot_collar = max(knot_collar, kc);
            }
        }
    }

    // Height composition
    float h = 0.56f + (band1 - 0.5f) * 0.10f + (band2 - 0.5f) * 0.055f + (paper_grain - 0.5f) * 0.035f;
    h += lent_lip * 0.032f - lent * 0.15f;
    h -= peel_mask * 0.12f;
    h += peel_curl * 0.18f;
    h += knot_collar * 0.09f;
    h = mix(h, 0.24f + knot_ridge * 0.34f, knot_mask);
    h = saturate(h);

    if (Full) {
        // Warm creamy-silver / ivory outer bark
        float3 c_ivory  = float3(0.66f, 0.605f, 0.52f);
        float3 c_silver = float3(0.58f, 0.575f, 0.545f);
        float3 c_cream  = float3(0.73f, 0.645f, 0.515f);
        float3 c_smudge = float3(0.42f, 0.365f, 0.305f);

        float3 alb = mix(c_silver, c_ivory, smoothstep(0.2f, 0.8f, band1));
        alb = mix(alb, c_cream, smoothstep(0.5f, 0.9f, band2) * 0.55f);
        float smudge = smoothstep(0.58f, 0.86f, ta_pfbm(uv, int2(5, 8), 3, 3167u));
        alb = mix(alb, c_smudge, smudge * 0.38f);
        alb *= 0.94f + 0.12f * paper_grain;

        // Peeling warm-amber inner bark + bright curled cream rim
        float3 c_amber = mix(float3(0.26f, 0.12f, 0.052f), float3(0.42f, 0.225f, 0.092f), paper_grain);
        alb = mix(alb, c_amber, peel_mask * 0.94f);
        alb = mix(alb, float3(0.77f, 0.71f, 0.60f), saturate(peel_curl) * 0.75f);

        // Crisp dark-brown lenticel dashes with faint warm tan halo
        float3 c_halo = float3(0.36f, 0.25f, 0.165f);
        float3 c_lent = float3(0.052f, 0.034f, 0.024f);
        alb = mix(alb, c_halo, lent_lip * 0.35f * (1.0f - peel_mask * 0.6f));
        alb = mix(alb, c_lent, lent * 0.92f * (1.0f - peel_mask * 0.5f));

        // Dark diamond knots
        float3 c_knot = mix(float3(0.032f, 0.024f, 0.019f), float3(0.095f, 0.072f, 0.056f), knot_ridge);
        alb = mix(alb, float3(0.32f, 0.26f, 0.21f), knot_collar * 0.35f);
        alb = mix(alb, c_knot, knot_mask * 0.96f);

        // Roughness: smooth satin papery bark vs matte lenticels/knots
        float rough = 0.58f + (0.5f - band2) * 0.10f + smudge * 0.10f;
        rough = mix(rough, 0.72f, peel_mask * 0.85f);
        rough = mix(rough, 0.88f, lent * 0.85f);
        rough = mix(rough, 0.91f, knot_mask * 0.92f);

        // AO
        float ao = 0.96f - lent * 0.38f - peel_shad * 0.52f - peel_mask * 0.10f;
        ao = mix(ao, 0.22f + 0.55f * knot_ridge, knot_mask);

        out.albedo_lin = alb;
        out.rough = clamp(rough, 0.04f, 0.98f);
        out.ao = saturate(ao);
        out.height = h;
    }
    return h;
}

// ============================================================================
// Layer 10: PBR_MAT_TIMBER_WOOD
// Rich hand-planed walnut/oak wood with flowing cathedral-ring grain
// ============================================================================

template <bool Full>
static inline float ta_timber_wood_eval(float2 uv, thread TaMatOut& out) {
    // Flowing periodic warp (grain runs along v)
    float w1 = ta_pfbm_s(uv, int2(3, 2), 3, 4001u);
    float w2 = ta_pfbm_s(uv, int2(8, 4), 2, 4013u);

    // Subtle tight pin-knot deflection (1 periodic knot centered near (0.32, 0.62))
    float2 kd = fract(uv - float2(0.32f, 0.62f) + 0.5f) - 0.5f;
    float2 kds = float2(kd.x * 1.6f, kd.y * 0.55f);
    float kr2 = dot(kds, kds);
    float knot_bump = exp(-kr2 / 0.0028f);
    float knot_core = exp(-kr2 / 0.00042f);

    // Periodic cathedral-arch ring field (strictly periodic in u and v!)
    float u_arch = 0.5f - 0.5f * cos(TA_TAU * (uv.x + w1 * 0.085f + w2 * 0.018f));
    float u_asym = 0.18f * sin(TA_TAU * (uv.x * 2.0f + 0.17f + w1 * 0.05f));
    float v_wave = 0.24f * sin(TA_TAU * uv.y) + 0.11f * cos(TA_TAU * 2.0f * uv.y + 0.9f);
    // Pointed cathedral profile via sqrt of arch distance + gentle v sweep
    float pith_d = sqrt(max(u_arch + 0.025f, 0.001f)) + u_asym + v_wave * 0.42f
                 + w1 * 0.14f + w2 * 0.035f + knot_bump * 0.22f;

    float ring_coord = pith_d * 11.5f;
    float rf = fract(ring_coord);
    // Asymmetric earlywood (broad) -> latewood (narrow, crisp, denser)
    float latewood = smoothstep(0.56f, 0.86f, rf) * (1.0f - smoothstep(0.93f, 1.0f, rf));
    float ring_edge = smoothstep(0.80f, 0.92f, rf) * (1.0f - smoothstep(0.92f, 0.99f, rf));
    float earlywood = 1.0f - latewood;

    // Fine longitudinal fiber striations
    float k_sgn = kd.x * rsqrt(kd.x * kd.x + 0.0004f);
    float2 fuv = float2(uv.x + w1 * 0.035f + knot_bump * 0.03f * k_sgn, uv.y);
    float fib1 = ta_pvnoise(fuv, int2(140, 14), 4021u);
    float fib2 = ta_pvnoise(fuv, int2(260, 28), 4027u);
    float fibers = fib1 * 0.6f + fib2 * 0.4f;

    // Fine dark longitudinal pores (vessels), denser in earlywood
    float p_a = ta_pvnoise(fuv, int2(128, 26), 4049u);
    float p_b = ta_pvnoise(fuv, int2(200, 44), 4051u);
    float pore_thresh = mix(0.09f, 0.19f, earlywood);
    float pores = (1.0f - smoothstep(0.02f, pore_thresh, p_a)) * 0.85f
                + (1.0f - smoothstep(0.02f, pore_thresh * 0.75f, p_b)) * 0.50f;
    pores = saturate(pores) * (1.0f - knot_core * 0.6f);

    // Subtle medullary rays (faint shimmering ribbons slightly across grain)
    float ray_n = ta_pvnoise(uv + float2(w1 * 0.02f, 0.0f), int2(14, 56), 4057u);
    float ray_m = ta_pfbm(uv, int2(4, 6), 2, 4073u);
    float rays = smoothstep(0.68f, 0.90f, ray_n) * smoothstep(0.35f, 0.78f, ray_m);

    // Gentle hand-planed long scalloping
    float plane = ta_pfbm_s(uv, int2(6, 2), 2, 4079u) * 0.045f;

    float h = 0.56f + plane + latewood * 0.11f + (fibers - 0.5f) * 0.075f
            + rays * 0.022f - pores * 0.24f - knot_core * 0.08f;
    h = saturate(h);

    if (Full) {
        // Rich warm walnut / aged honey-oak
        float macro = ta_pfbm(uv, int2(2, 2), 2, 4091u);
        float3 c_early_a = float3(0.24f, 0.125f, 0.056f);
        float3 c_early_b = float3(0.32f, 0.175f, 0.082f);
        float3 c_late    = float3(0.105f, 0.048f, 0.021f);
        float3 c_edge    = float3(0.072f, 0.032f, 0.014f);
        float3 c_pore    = float3(0.038f, 0.017f, 0.008f);

        float3 c_early = mix(c_early_a, c_early_b, macro);
        float3 alb = mix(c_early, c_late, latewood * 0.88f);
        alb = mix(alb, c_edge, ring_edge * 0.55f);
        alb *= 0.86f + 0.28f * fibers;

        // Subtle warm golden medullary-ray chatoyance
        alb += float3(0.052f, 0.032f, 0.014f) * rays;

        // Pin-knot darkening
        alb = mix(alb, float3(0.055f, 0.024f, 0.011f), saturate(knot_core * 0.85f + knot_bump * 0.18f));

        // Dark longitudinal pores
        alb = mix(alb, c_pore, pores * 0.82f);

        // Warm satin roughness variation (latewood & rays smoother, pores matte)
        float rough = mix(0.47f, 0.32f, latewood) + (0.5f - fibers) * 0.07f + (0.5f - macro) * 0.05f;
        rough -= rays * 0.09f;
        rough = mix(rough, 0.84f, pores * 0.85f);
        rough = mix(rough, 0.38f, knot_core * 0.4f);

        // Clean, crisp AO
        float ao = 0.96f - pores * 0.42f - ring_edge * 0.10f - knot_core * 0.22f;

        out.albedo_lin = alb;
        out.rough = clamp(rough, 0.04f, 0.98f);
        out.ao = saturate(ao);
        out.height = h;
    }
    return h;
}

// ============================================================================
// Layer 11: PBR_MAT_LEATHER_WRAP
// Diagonal-wrapped stitched dark saddle-brown leather grip
// ============================================================================

template <bool Full>
static inline float ta_leather_wrap_eval(float2 uv, thread TaMatOut& out) {
    // Orthogonal, strictly integer-periodic diagonal frame:
    //   s = 3u + 6v  (across strips; gcd(3,6) = 3 distinct strips, ~26.6 deg)
    //   t = 6u - 3v  (along strips; |grad s| = |grad t| = sqrt(45))
    float s_raw = 3.0f * uv.x + 6.0f * uv.y;
    float t_raw = 6.0f * uv.x - 3.0f * uv.y;

    float warp = ta_pfbm_s(uv, int2(6, 6), 2, 5003u) * 0.032f
               + ta_pgnoise(uv, int2(18, 18), 5009u) * 0.008f;
    float s = s_raw + warp;
    int strip_id = ta_modi(int(floor(s)), 3);
    float sf = fract(s); // 0 = tucked under prev strip, 1 = overlapping proud edge

    // Overlapping shingled helical-wrap profile
    float rise_in  = smoothstep(0.0f, 0.065f, sf);
    float ramp     = mix(0.46f, 0.84f, smoothstep(0.04f, 0.82f, sf));
    float dome     = sin(TA_PI * saturate(sf)) * 0.07f;
    float drop_out = 1.0f - smoothstep(0.905f, 0.992f, sf);
    float strip_h  = mix(0.10f, ramp + dome, rise_in * drop_out);

    // Subtle tooled stitch-channel grooves near both edges of each strip
    float gt = (sf - 0.825f) / 0.022f;
    float gb = (sf - 0.145f) / 0.020f;
    float g_top = exp(-(gt * gt));
    float g_bot = exp(-(gb * gb));
    float groove = max(g_top, g_bot * 0.85f);

    // Double-row slanted waxed saddle-stitching (t * 5 is exact integer-periodic)
    float t_st = t_raw * 5.0f + float(strip_id) * 0.37f;
    float dt = (fract(t_st) - 0.5f) * 0.2f; // isotropic in s-units, [-0.1, 0.1)
    float2 pa = float2(-0.050f, -0.010f);
    float2 pb = float2( 0.050f,  0.010f);

    float2 p_top = float2(dt, sf - 0.825f);
    float2 p_bot = float2(dt, sf - 0.145f);
    float d_st_top = ta_sd_capsule(p_top, pa, pb, 0.0155f);
    float d_st_bot = ta_sd_capsule(p_bot, pa, pb, 0.0145f);
    float d_st = min(d_st_top, d_st_bot);
    float stitch = 1.0f - smoothstep(-0.004f, 0.004f, d_st);
    float stitch_dome = sqrt(max(1.0f - saturate((d_st + 0.0155f) / 0.0155f), 0.0f)) * stitch;

    // Tiny recessed needle pinholes at both ends of each stitch
    float d_hole = min(
        min(length(p_top - pa), length(p_top - pb)),
        min(length(p_bot - pa), length(p_bot - pb))
    );
    float pinhole = (1.0f - smoothstep(0.010f, 0.021f, d_hole)) * (1.0f - stitch * 0.65f);

    // Fine pebbled Voronoi full-grain leather (slightly flattened on burnished rim)
    float2 puv = uv + ta_pwarp2(uv, int2(12, 12), 2, 5021u) * 0.004f;
    TaVoronoiFast peb1 = ta_pvoronoi_fast(puv, int2(48, 48), 0.86f, 5023u);
    TaVoronoiFast peb2 = ta_pvoronoi_fast(puv, int2(96, 96), 0.86f, 5039u);
    float pebble1 = smoothstep(0.0f, 0.34f, peb1.edge);
    float pebble2 = smoothstep(0.0f, 0.32f, peb2.edge);
    float pebble = pebble1 * 0.72f + pebble2 * 0.28f;

    // Subtle supple tension creases
    float crease_n = ta_pridged(puv, int2(12, 12), 2, 5051u);
    float crease = smoothstep(0.78f, 0.96f, crease_n) * 0.5f;

    float burnish_edge = smoothstep(0.84f, 0.93f, sf) * (1.0f - smoothstep(0.95f, 0.99f, sf));
    float peb_amp = mix(0.115f, 0.045f, burnish_edge) * rise_in * drop_out * (1.0f - stitch);

    float h = strip_h + (pebble - 0.55f) * peb_amp - crease * 0.032f * rise_in * drop_out;
    h -= groove * 0.085f;
    h -= pinhole * 0.14f;
    h += stitch_dome * 0.19f;
    h = saturate(h);

    if (Full) {
        float s_rand = ta_hash11(strip_id, 5059u);
        float patina = ta_pfbm(uv, int2(4, 4), 3, 5077u);

        // Rich dark saddle-brown leather with warm cognac pull-up
        float3 c_dark   = float3(0.105f, 0.046f, 0.020f);
        float3 c_mid    = float3(0.155f, 0.070f, 0.030f);
        float3 c_pullup = float3(0.225f, 0.108f, 0.044f);
        float3 c_crease = float3(0.048f, 0.020f, 0.009f);
        float3 c_seam   = float3(0.022f, 0.010f, 0.005f);

        float3 alb = mix(c_dark, c_mid, saturate(patina * 0.7f + s_rand * 0.4f));
        // Subtle worn pull-up sheen along plump crest & burnished edge shoulder
        float crest = smoothstep(0.45f, 0.78f, sf) * (1.0f - smoothstep(0.78f, 0.90f, sf));
        alb = mix(alb, c_pullup, saturate(burnish_edge * 0.65f + crest * 0.30f * patina));

        // Darken pebble valleys, creases, grooves, and very rim
        alb = mix(c_crease, alb, 0.38f + 0.62f * pebble);
        alb = mix(alb, c_crease, saturate(crease * 0.65f + groove * 0.48f));
        float seam_mask = 1.0f - rise_in * drop_out;
        alb = mix(alb, c_seam, saturate(seam_mask * 0.92f + pinhole * 0.90f));

        // Pale waxed linen stitching
        float3 c_thread = mix(float3(0.36f, 0.28f, 0.18f), float3(0.54f, 0.44f, 0.30f), stitch_dome);
        alb = mix(alb, c_thread, stitch * 0.95f);

        // Roughness: burnished glossy edges, supple satin pebbles, matte seams
        float rough = mix(0.74f, 0.40f, pebble) + (0.5f - patina) * 0.08f;
        rough -= burnish_edge * 0.15f + crest * 0.07f;
        rough = mix(rough, 0.84f, saturate(seam_mask * 0.9f + groove * 0.35f + pinhole * 0.85f));
        rough = mix(rough, 0.62f, stitch * 0.92f);

        // AO: deep overlap-seam shadow (stronger on the tucked-under side sf ~ 0)
        float tuck_ao = smoothstep(0.0f, 0.14f, sf);
        float rim_ao  = 1.0f - smoothstep(0.93f, 0.998f, sf);
        float ao = mix(0.14f, 1.0f, min(tuck_ao, rim_ao));
        ao *= 0.72f + 0.28f * pebble;
        ao *= 1.0f - groove * 0.26f * (1.0f - stitch);
        ao *= 1.0f - pinhole * 0.65f;
        ao = mix(ao, 0.82f + 0.18f * stitch_dome, stitch * 0.75f);

        out.albedo_lin = alb;
        out.rough = clamp(rough, 0.04f, 0.98f);
        out.ao = saturate(ao);
        out.height = h;
    }
    return h;
}

// ============================================================================
// Layer 12: PBR_MAT_STRAW_TARGET
// Polar/concentric tightly coiled braided golden archery-target straw
// Centered at uv = (0.5, 0.5) — NOT wrapped at borders; zero seam at theta=±pi!
// ============================================================================

// Evaluates seamless twisted straw-fiber ridges at an exact integer angular period k
static inline float2 ta_straw_fiber_band(float a, float r, float cf, int k, uint seed) {
    // Diagonal twist across each coil (integer k guarantees zero seam at a: 0 <-> 1)
    float u_fib = a + (cf - 0.5f) * (2.6f / float(k));
    float stalk = ta_pvnoise(float2(u_fib, r * 1.8f), int2(k, 16), seed);
    float ridge = 0.5f + 0.5f * cos(TA_TAU * (u_fib * float(k) + stalk * 0.65f));
    return float2(ridge, stalk);
}

template <bool Full>
static inline float ta_straw_target_eval(float2 uv, thread TaMatOut& out) {
    float2 p = uv - 0.5f;
    float r_raw = length(p);
    float theta = atan2(p.y, p.x);
    float a = theta * (1.0f / TA_TAU) + 0.5f; // [0, 1)

    // Subtle organic wobble (sampled in 2D uv so zero seam at theta = ±pi)
    float wob = ta_pfbm_s(uv, int2(8, 8), 2, 6007u) * 0.0026f;
    float r = max(r_raw + wob * smoothstep(0.0f, 0.05f, r_raw), 0.0f);

    // 15 plump spiral coils from r = 0 to r = 0.5 (fract is exact across a: 0 <-> 1!)
    float spiral = r * 30.0f + a;
    float cf = fract(spiral);

    // Plump rounded rope-coil cross-section with deep V-groove at cf = 0 and 1
    float coil_prof = pow(max(sin(TA_PI * cf), 0.0f), 0.56f);
    // Smooth center boss to eliminate polar pinch at (0.5, 0.5)
    float center_t = smoothstep(0.008f, 0.042f, r_raw);
    float boss_h = 0.72f + 0.16f * (1.0f - smoothstep(0.0f, 0.04f, r_raw));

    // Blend integer-period angular fiber bands by radius for uniform stalk width
    float2 fb0 = ta_straw_fiber_band(a, r, cf, 36,  6011u);
    float2 fb1 = ta_straw_fiber_band(a, r, cf, 72,  6029u);
    float2 fb2 = ta_straw_fiber_band(a, r, cf, 144, 6037u);
    float2 fb3 = ta_straw_fiber_band(a, r, cf, 240, 6043u);

    float w01 = smoothstep(0.07f, 0.16f, r_raw);
    float w12 = smoothstep(0.18f, 0.30f, r_raw);
    float w23 = smoothstep(0.32f, 0.46f, r_raw);
    float2 fb = mix(mix(mix(fb0, fb1, w01), fb2, w12), fb3, w23);

    // Secondary slightly steeper crossing straw strands for a braided look
    float2 fc1 = ta_straw_fiber_band(a, r + 0.13f, 1.0f - cf * 0.45f, 108, 6053u);
    float2 fc2 = ta_straw_fiber_band(a, r + 0.13f, 1.0f - cf * 0.45f, 192, 6067u);
    float2 fc = mix(fc1, fc2, smoothstep(0.20f, 0.36f, r_raw));

    float fib_ridge = pow(fb.x, 0.75f) * 0.72f + pow(fc.x, 0.85f) * 0.28f;
    float stalk_id  = fb.y * 0.65f + fc.y * 0.35f;

    // 2D micro-noise for the center boss and stray stalk variation
    float boss_n = ta_pfbm(uv, int2(48, 48), 2, 6073u);
    float coil_var = ta_pfbm(float2(r * 2.5f, 0.25f), int2(12, 4), 2, 6079u);

    // Subtle hemp twine binding stitches crossing each coil groove (18 spiraling spokes)
    float spoke_phase = a * 18.0f + r * 2.5f;
    float spoke_d = abs(fract(spoke_phase) - 0.5f); // [0, 0.5]
    // Keep physical twine width roughly constant with radius
    float spoke_w = clamp(0.0042f / max(r_raw * (TA_TAU / 18.0f), 0.015f), 0.025f, 0.16f);
    float groove_d = min(cf, 1.0f - cf); // 0 right in the groove between coils
    float twine_in_r = 1.0f - smoothstep(0.16f, 0.28f, groove_d);
    float twine_in_a = 1.0f - smoothstep(spoke_w * 0.45f, spoke_w, spoke_d);
    float twine = twine_in_r * twine_in_a * smoothstep(0.045f, 0.085f, r_raw);
    float twine_pinch = (1.0f - smoothstep(spoke_w, spoke_w * 2.4f, spoke_d))
                      * (1.0f - smoothstep(0.18f, 0.36f, groove_d))
                      * smoothstep(0.045f, 0.085f, r_raw);

    float h_coil = 0.10f + coil_prof * (0.58f + 0.10f * coil_var)
                 + (fib_ridge - 0.42f) * 0.24f * (0.25f + 0.75f * coil_prof)
                 + (stalk_id - 0.5f) * 0.08f * coil_prof
                 - twine_pinch * 0.07f;
    float h = mix(boss_h + (boss_n - 0.5f) * 0.14f, h_coil, center_t);
    h = max(h, mix(h, 0.56f + 0.18f * saturate(1.0f - spoke_d / max(spoke_w, 1e-4f)), twine));
    h = saturate(h);

    if (Full) {
        // Warm golden wheat/rye straw with sun-bleached & toasted stalks
        float3 c_gold   = float3(0.52f, 0.355f, 0.125f);
        float3 c_bright = float3(0.68f, 0.51f, 0.205f);
        float3 c_toast  = float3(0.32f, 0.195f, 0.068f);
        float3 c_olive  = float3(0.39f, 0.315f, 0.115f);
        float3 c_groove = float3(0.095f, 0.055f, 0.020f);

        float3 alb = mix(c_toast, c_gold, smoothstep(0.15f, 0.65f, stalk_id));
        alb = mix(alb, c_bright, smoothstep(0.58f, 0.92f, stalk_id * 0.7f + fib_ridge * 0.4f) * 0.75f);
        float olive_m = smoothstep(0.62f, 0.88f, ta_pfbm(uv, int2(6, 6), 2, 6089u));
        alb = mix(alb, c_olive, olive_m * 0.30f);
        alb *= 0.88f + 0.24f * coil_var;

        // Darken between individual straw fibers and in deep coil grooves
        alb *= 0.62f + 0.46f * fib_ridge;
        float g_vis = mix(0.85f, smoothstep(0.02f, 0.52f, coil_prof), center_t);
        alb = mix(c_groove, alb, g_vis);

        // Rustic hemp twine binding stitches
        float3 c_twine = mix(float3(0.18f, 0.125f, 0.068f), float3(0.28f, 0.205f, 0.115f), twine);
        alb = mix(alb, c_twine, twine * 0.90f);

        // Roughness: waxy golden straw crests vs matte grooves & twine
        float rough = mix(0.84f, 0.50f, fib_ridge * (0.4f + 0.6f * g_vis));
        rough = mix(0.94f, rough, g_vis);
        rough = mix(rough, 0.85f, twine * 0.9f);

        // Deep dark coil-groove AO + between-stalk AO
        float ao = mix(0.14f, 1.0f, mix(0.82f, smoothstep(0.0f, 0.68f, coil_prof), center_t));
        ao *= 0.68f + 0.32f * fib_ridge;
        ao *= 1.0f - twine_pinch * 0.25f * (1.0f - twine);
        ao = mix(ao, 0.72f, twine * 0.55f);

        out.albedo_lin = alb;
        out.rough = clamp(rough, 0.04f, 0.98f);
        out.ao = saturate(ao);
        out.height = h;
    }
    return h;
}

// ============================================================================
// Layer 13: PBR_MAT_FORGED_METAL
// Hammered dark-bronze / brushed forged steel with faint Damascus swirl
// Roughness strictly in [0.18, 0.52]
// ============================================================================

template <bool Full>
static inline float ta_forged_metal_eval(float2 uv, thread TaMatOut& out) {
    // 3 overlapping layers of concave ball-peen hammer dimples
    TaVoronoiFast h1 = ta_pvoronoi_fast(uv, int2(10, 10), 0.88f, 7001u);
    TaVoronoiFast h2 = ta_pvoronoi_fast(uv + float2(0.37f, 0.19f), int2(14, 14), 0.88f, 7013u);
    TaVoronoiFast h3 = ta_pvoronoi_fast(uv + float2(0.71f, 0.63f), int2(20, 20), 0.86f, 7019u);

    // Concave parabolic dish inside each strike (0 at center, rising to crisp ridge)
    float d1 = clamp(h1.f1 * h1.f1 * 1.45f, 0.0f, 1.0f) + (h1.cell_rand - 0.5f) * 0.18f * smoothstep(0.0f, 0.25f, h1.edge);
    float d2 = clamp(h2.f1 * h2.f1 * 1.45f, 0.0f, 1.0f) + (h2.cell_rand - 0.5f) * 0.16f * smoothstep(0.0f, 0.25f, h2.edge);
    float d3 = clamp(h3.f1 * h3.f1 * 1.45f, 0.0f, 1.0f) + (h3.cell_rand - 0.5f) * 0.14f * smoothstep(0.0f, 0.25f, h3.edge);

    // Smooth-min combines overlapping hammer blows naturally with crisp intersecting rims
    float dimple = ta_smin(d1, d2 + 0.06f, 0.16f);
    dimple = mix(dimple, d3, 0.28f);
    float ridge = (1.0f - smoothstep(0.0f, 0.18f, h1.edge)) * 0.55f
                + (1.0f - smoothstep(0.0f, 0.16f, h2.edge)) * 0.35f;
    ridge = saturate(ridge);

    // Faint Damascus-like folded swirl (strictly integer-periodic!)
    float2 dw1 = ta_pwarp2(uv, int2(3, 3), 3, 7027u);
    float2 dw2 = ta_pwarp2(uv + dw1 * 0.14f, int2(6, 6), 2, 7039u);
    float dam_phase = 4.0f * uv.x + 2.0f * uv.y + dw1.x * 2.4f + dw2.y * 1.35f;
    float dam_a = 0.5f + 0.5f * sin(TA_TAU * dam_phase);
    float dam_b = 0.5f + 0.5f * sin(TA_TAU * (dam_phase * 2.0f + 0.35f));
    float damascus = smoothstep(0.22f, 0.78f, dam_a * 0.72f + dam_b * 0.28f);

    // Fine directional brush streaks (slightly deflected by hammer dimples)
    float2 buv = uv + float2(0.0f, (dimple - 0.4f) * 0.008f);
    float br1 = ta_pvnoise(buv, int2(10, 160), 7043u);
    float br2 = ta_pvnoise(buv, int2(18, 280), 7057u);
    float brush = br1 * 0.6f + br2 * 0.4f;

    // Sparse fine diagonal micro-scratches (integer-periodic)
    float sc_u = uv.x * 2.0f + uv.y * 3.0f;
    float sc_v = uv.x * 3.0f - uv.y * 2.0f;
    float sc_n = ta_pvnoise(float2(sc_u, sc_v), int2(80, 6), 7069u);
    float scratch = smoothstep(0.92f, 0.985f, sc_n);

    // Tiny sparse forge-scale pitting, mostly in dimple hollows
    float hollow = 1.0f - smoothstep(0.15f, 0.65f, dimple);
    float pit_n = ta_pvnoise(uv, int2(96, 96), 7079u);
    float pits = (1.0f - smoothstep(0.02f, 0.11f, pit_n)) * (0.35f + 0.65f * hollow);

    float h = 0.26f + saturate(dimple) * 0.46f + ridge * 0.08f
            + (damascus - 0.5f) * 0.055f
            + (brush - 0.5f) * 0.065f
            - scratch * 0.055f
            - pits * 0.14f;
    h = saturate(h);

    if (Full) {
        float patina = ta_pfbm(uv, int2(5, 5), 3, 7103u);

        // Metallic F0: dark hammered bronze-gunmetal / brushed forged steel
        float3 c_etched = float3(0.175f, 0.158f, 0.140f);
        float3 c_base   = float3(0.305f, 0.278f, 0.244f);
        float3 c_bright = float3(0.465f, 0.428f, 0.376f);
        float3 c_bronze = float3(0.245f, 0.185f, 0.130f);

        float3 alb = mix(c_etched, c_base, 0.35f + 0.65f * damascus);
        // Subtle warm dark-bronze oil-quench patina in recessed dimple hollows
        alb = mix(alb, c_bronze, hollow * patina * 0.42f);
        // Burnished brighter steel-bronze on hammer-peen ridges & brush peaks
        alb = mix(alb, c_bright, saturate(ridge * 0.58f + (brush - 0.5f) * 0.25f + scratch * 0.45f));
        // Darken micro forge pits
        alb = mix(alb, float3(0.085f, 0.075f, 0.066f), pits * 0.85f);

        // Crisp roughness contrast strictly in [0.18, 0.52]
        float rough = mix(0.42f, 0.25f, damascus);
        rough += hollow * 0.08f * (0.5f + 0.5f * patina);
        rough -= ridge * 0.11f;
        rough += (0.5f - brush) * 0.11f;
        rough += scratch * 0.06f;
        rough = mix(rough, 0.51f, pits * 0.85f);
        rough = clamp(rough, 0.18f, 0.52f);

        // Refined metallic AO (never muddy black)
        float ao = mix(0.78f, 1.0f, smoothstep(0.0f, 0.72f, saturate(dimple)));
        ao *= 1.0f - pits * 0.36f;

        out.albedo_lin = alb;
        out.rough = rough;
        out.ao = saturate(ao);
        out.height = h;
    }
    return h;
}

// ============================================================================
// Central-difference normal + 2-scale curvature cavity AO dispatcher
// ============================================================================

template <uint Layer>
static inline float ta_dispatch_height(float2 uv) {
    TaMatOut dummy;
    if (Layer == TA_MAT_ASHLAR_STONE) return ta_ashlar_eval<false>(uv, dummy);
    if (Layer == TA_MAT_FLAGSTONE)    return ta_flagstone_eval<false>(uv, dummy);
    if (Layer == TA_MAT_BARK_PINE)    return ta_bark_pine_eval<false>(uv, dummy);
    if (Layer == TA_MAT_BARK_BIRCH)   return ta_bark_birch_eval<false>(uv, dummy);
    if (Layer == TA_MAT_TIMBER_WOOD)  return ta_timber_wood_eval<false>(uv, dummy);
    if (Layer == TA_MAT_LEATHER_WRAP) return ta_leather_wrap_eval<false>(uv, dummy);
    if (Layer == TA_MAT_STRAW_TARGET) return ta_straw_target_eval<false>(uv, dummy);
    return ta_forged_metal_eval<false>(uv, dummy);
}

template <uint Layer>
static inline void ta_dispatch_full(float2 uv, thread TaMatOut& out) {
    if (Layer == TA_MAT_ASHLAR_STONE) { ta_ashlar_eval<true>(uv, out); return; }
    if (Layer == TA_MAT_FLAGSTONE)    { ta_flagstone_eval<true>(uv, out); return; }
    if (Layer == TA_MAT_BARK_PINE)    { ta_bark_pine_eval<true>(uv, out); return; }
    if (Layer == TA_MAT_BARK_BIRCH)   { ta_bark_birch_eval<true>(uv, out); return; }
    if (Layer == TA_MAT_TIMBER_WOOD)  { ta_timber_wood_eval<true>(uv, out); return; }
    if (Layer == TA_MAT_LEATHER_WRAP) { ta_leather_wrap_eval<true>(uv, out); return; }
    if (Layer == TA_MAT_STRAW_TARGET) { ta_straw_target_eval<true>(uv, out); return; }
    ta_forged_metal_eval<true>(uv, out);
}

template <uint Layer>
static inline void ta_bake_layer(
    float2 uv,
    float2 eps,
    float  normal_depth,
    float  cavity_strength,
    float  convex_lift,
    float  rough_min,
    float  rough_max,
    bool   wrap_uv,
    thread float4& out_aa,
    thread float4& out_nr)
{
    TaMatOut m;
    m.albedo_lin = float3(0.5f);
    m.ao = 1.0f;
    m.rough = 0.5f;
    m.height = 0.5f;
    ta_dispatch_full<Layer>(uv, m);

    float2 ex1 = float2(eps.x, 0.0f);
    float2 ey1 = float2(0.0f, eps.y);
    float2 ex4 = float2(eps.x * 4.0f, 0.0f);
    float2 ey4 = float2(0.0f, eps.y * 4.0f);

    float2 uvL  = wrap_uv ? fract(uv - ex1) : (uv - ex1);
    float2 uvR  = wrap_uv ? fract(uv + ex1) : (uv + ex1);
    float2 uvD  = wrap_uv ? fract(uv - ey1) : (uv - ey1);
    float2 uvU  = wrap_uv ? fract(uv + ey1) : (uv + ey1);

    float2 uvL4 = wrap_uv ? fract(uv - ex4) : (uv - ex4);
    float2 uvR4 = wrap_uv ? fract(uv + ex4) : (uv + ex4);
    float2 uvD4 = wrap_uv ? fract(uv - ey4) : (uv - ey4);
    float2 uvU4 = wrap_uv ? fract(uv + ey4) : (uv + ey4);

    float hC  = m.height;
    float hL  = ta_dispatch_height<Layer>(uvL);
    float hR  = ta_dispatch_height<Layer>(uvR);
    float hD  = ta_dispatch_height<Layer>(uvD);
    float hU  = ta_dispatch_height<Layer>(uvU);

    float hL4 = ta_dispatch_height<Layer>(uvL4);
    float hR4 = ta_dispatch_height<Layer>(uvR4);
    float hD4 = ta_dispatch_height<Layer>(uvD4);
    float hU4 = ta_dispatch_height<Layer>(uvU4);

    // Central finite differences (OpenGL/Metal +Y up in UV)
    float dhdu = (hR - hL) / (2.0f * eps.x);
    float dhdv = (hU - hD) / (2.0f * eps.y);
    float sx = clamp(-dhdu * normal_depth, -6.0f, 6.0f);
    float sy = clamp(-dhdv * normal_depth, -6.0f, 6.0f);
    float3 n = normalize(float3(sx, sy, 1.0f));

    // 2-scale Laplacian curvature: >0 concave cavity, <0 convex ridge
    float lap_fine = (hL + hR + hD + hU) - 4.0f * hC;
    float lap_med  = (hL4 + hR4 + hD4 + hU4) - 4.0f * hC;
    float cavity = saturate(lap_fine * 1.35f + lap_med * 0.85f);
    float convex = saturate(-lap_fine * 1.05f - lap_med * 0.70f);

    float ao = saturate(m.ao * (1.0f - cavity * cavity_strength));
    float3 alb = m.albedo_lin * (1.0f + convex * convex_lift);
    float rough = clamp(m.rough - convex * (convex_lift * 0.35f) + cavity * 0.06f, rough_min, rough_max);

    out_aa = float4(ta_lin_to_srgb(alb), ao);
    out_nr = float4(n.x * 0.5f + 0.5f, n.y * 0.5f + 0.5f, rough, saturate(hC));
}

// ============================================================================
// Public compute kernel (16x16 threadgroups, layers 6..13)
// ============================================================================

kernel void pbr_bake_arch(
    texture2d_array<float, access::write> out_albedo_ao [[texture(0)]],
    texture2d_array<float, access::write> out_nrm_rh    [[texture(1)]],
    constant uint&                        layer         [[buffer(0)]],
    uint2                                 gid           [[thread_position_in_grid]])
{
    uint w = out_albedo_ao.get_width();
    uint h = out_albedo_ao.get_height();
    if (gid.x >= w || gid.y >= h) return;
    if (layer < TA_MAT_ASHLAR_STONE || layer > TA_MAT_FORGED_METAL) return;
    if (layer >= out_albedo_ao.get_array_size()) return;

    float2 eps = 1.0f / float2(float(w), float(h));
    float2 uv  = (float2(gid) + 0.5f) * eps;

    float4 aa = float4(0.5f, 0.5f, 0.5f, 1.0f);
    float4 nr = float4(0.5f, 0.5f, 0.5f, 0.5f);

    switch (layer) {
        case TA_MAT_ASHLAR_STONE:
            ta_bake_layer<TA_MAT_ASHLAR_STONE>(uv, eps, 0.048f, 0.42f, 0.08f, 0.04f, 0.98f, true,  aa, nr);
            break;
        case TA_MAT_FLAGSTONE:
            ta_bake_layer<TA_MAT_FLAGSTONE>(uv, eps, 0.046f, 0.40f, 0.07f, 0.04f, 0.98f, true,  aa, nr);
            break;
        case TA_MAT_BARK_PINE:
            ta_bake_layer<TA_MAT_BARK_PINE>(uv, eps, 0.052f, 0.48f, 0.06f, 0.04f, 0.98f, true,  aa, nr);
            break;
        case TA_MAT_BARK_BIRCH:
            ta_bake_layer<TA_MAT_BARK_BIRCH>(uv, eps, 0.024f, 0.35f, 0.04f, 0.04f, 0.98f, true,  aa, nr);
            break;
        case TA_MAT_TIMBER_WOOD:
            ta_bake_layer<TA_MAT_TIMBER_WOOD>(uv, eps, 0.018f, 0.30f, 0.04f, 0.04f, 0.98f, true,  aa, nr);
            break;
        case TA_MAT_LEATHER_WRAP:
            ta_bake_layer<TA_MAT_LEATHER_WRAP>(uv, eps, 0.032f, 0.38f, 0.07f, 0.04f, 0.98f, true,  aa, nr);
            break;
        case TA_MAT_STRAW_TARGET:
            ta_bake_layer<TA_MAT_STRAW_TARGET>(uv, eps, 0.034f, 0.44f, 0.06f, 0.04f, 0.98f, false, aa, nr);
            break;
        case TA_MAT_FORGED_METAL:
            ta_bake_layer<TA_MAT_FORGED_METAL>(uv, eps, 0.030f, 0.28f, 0.08f, 0.18f, 0.52f, true,  aa, nr);
            break;
        default:
            return;
    }

    out_albedo_ao.write(aa, gid, layer);
    out_nrm_rh.write(nr, gid, layer);
}
