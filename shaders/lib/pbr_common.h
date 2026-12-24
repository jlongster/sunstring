#ifndef BOW_PBR_COMMON_H
#define BOW_PBR_COMMON_H

/*
 * bow v5 — Shared AAA PBR Texture & Material Contract + Periodic Noise (MSL 3.2)
 *
 * Packed 2-fetch 1024x1024 tileable PBR texture2d_array (14 layers, mipmapped):
 *   pbrAlbedoAo : RGBA8Unorm write / RGBA8Unorm_sRGB sample view
 *                 RGB = sRGB-encoded albedo, A = linear AO [0, 1]
 *   pbrNrmRh    : RGBA8Unorm
 *                 RG = tangent-space normal xy * 0.5 + 0.5 (+Y up in UV)
 *                 B  = linear roughness [0.04, 0.98]
 *                 A  = linear height [0, 1]
 *
 * Alpha-cutout foliage cards 512x512 texture2d_array (4 layers, mipmapped):
 *   folAlbedoA  : RGBA8Unorm write / RGBA8Unorm_sRGB sample view (color-dilated)
 *   folNrmRt    : RGBA8Unorm (RG = normal, B = roughness, A = translucency)
 *
 * All MSL helpers are `static inline` to prevent duplicate external symbols
 * when linking multiple .air translation units into one .metallib.
 */

#ifdef __METAL_VERSION__
#include <metal_stdlib>
using namespace metal;
#define PBR_ENUM_TYPE : uint
#else
#include <stdint.h>
#define PBR_ENUM_TYPE
#endif

/* ============================================================================
 * 1. Locked Layer Indices & Texture Dimensions
 * ============================================================================ */

enum PbrMatLayer PBR_ENUM_TYPE {
    PBR_MAT_MEADOW_GRASS = 0u,
    PBR_MAT_DIRT_PATH    = 1u,
    PBR_MAT_CLIFF_ROCK   = 2u,
    PBR_MAT_MOSS         = 3u,
    PBR_MAT_POND_SAND    = 4u,
    PBR_MAT_SNOW         = 5u,
    PBR_MAT_ASHLAR_STONE = 6u,
    PBR_MAT_FLAGSTONE    = 7u,
    PBR_MAT_BARK_PINE    = 8u,
    PBR_MAT_BARK_BIRCH   = 9u,
    PBR_MAT_TIMBER_WOOD  = 10u,
    PBR_MAT_LEATHER_WRAP = 11u,
    PBR_MAT_STRAW_TARGET = 12u,
    PBR_MAT_FORGED_METAL = 13u,
    PBR_MAT_COUNT        = 14u,
};

enum FolCardLayer PBR_ENUM_TYPE {
    FOL_PINE_BOUGH          = 0u,
    FOL_AUTUMN_CLUSTER      = 1u,
    FOL_WILDFLOWER          = 2u,
    FOL_GRASS_REED          = 3u,
    FOL_CARD_PINE_BOUGH     = 0u,
    FOL_CARD_AUTUMN_CLUSTER = 1u,
    FOL_CARD_WILDFLOWER     = 2u,
    FOL_CARD_GRASS_REED     = 3u,
    FOL_CARD_COUNT          = 4u,
};

enum PbrTexDims PBR_ENUM_TYPE {
    PBR_TEX_SIZE      = 1024u,
    FOL_TEX_SIZE      = 512u,
    PBR_DETAIL_SIZE   = 512u,
    PBR_BRDF_LUT_SIZE = 256u,
    PBR_SKY_IBL_SIZE  = 128u,
    PBR_SKY_IBL_MIPS  = 6u,
};

#undef PBR_ENUM_TYPE

#ifdef __METAL_VERSION__

static constant constexpr float kPbrPi       = 3.14159265358979323846f;
static constant constexpr float kPbrTwoPi    = 6.28318530717958647692f;
static constant constexpr float kPbrRoughMin = 0.04f;
static constant constexpr float kPbrRoughMax = 0.98f;

/* ============================================================================
 * 2. Color Space, Roughness & Tangent-Space Normal Helpers
 * ============================================================================ */

static inline float pbr_linear_to_srgb(float x) {
    float c = clamp(x, 0.0f, 1.0f);
    float lo = c * 12.92f;
    float hi = 1.055f * powr(max(c, 1e-8f), 1.0f / 2.4f) - 0.055f;
    return select(hi, lo, c <= 0.0031308f);
}

static inline float3 pbr_linear_to_srgb(float3 c) {
    return float3(pbr_linear_to_srgb(c.x),
                  pbr_linear_to_srgb(c.y),
                  pbr_linear_to_srgb(c.z));
}

static inline float pbr_srgb_to_linear(float x) {
    float c = clamp(x, 0.0f, 1.0f);
    float lo = c * (1.0f / 12.92f);
    float hi = powr(max((c + 0.055f) * (1.0f / 1.055f), 1e-8f), 2.4f);
    return select(hi, lo, c <= 0.04045f);
}

static inline float3 pbr_srgb_to_linear(float3 c) {
    return float3(pbr_srgb_to_linear(c.x),
                  pbr_srgb_to_linear(c.y),
                  pbr_srgb_to_linear(c.z));
}

static inline float pbr_clamp_rough(float r) {
    return clamp(r, kPbrRoughMin, kPbrRoughMax);
}

static inline float3 pbr_unpack_nrm(float2 rg) {
    float2 xy = rg * 2.0f - 1.0f;
    float  z  = sqrt(max(1.0f - dot(xy, xy), 1e-4f));
    return normalize(float3(xy, z));
}

static inline float2 pbr_pack_nrm(float3 n) {
    return clamp(n.xy * 0.5f + 0.5f, 0.0f, 1.0f);
}

/* Reoriented Normal Mapping (Hill & Baker): blends detail n2 onto base n1. */
static inline float3 pbr_blend_rnm(float3 n1, float3 n2) {
    float3 t = n1 + float3(0.0f, 0.0f, 1.0f);
    float3 u = n2 * float3(-1.0f, -1.0f, 1.0f);
    float3 r = t * dot(t, u) - u * t.z;
    float  len2 = dot(r, r);
    return len2 > 1e-12f ? r * rsqrt(len2) : float3(0.0f, 0.0f, 1.0f);
}

/* OpenGL/Metal +Y-up-in-UV tangent normal from dh/du, dh/dv and bump height. */
static inline float3 pbr_normal_from_grad(float dh_du, float dh_dv, float bump_height) {
    return normalize(float3(-dh_du * bump_height, -dh_dv * bump_height, 1.0f));
}

/* Height-based two-layer blend factor in [0, 1] (0 = layer A, 1 = layer B). */
static inline float pbr_height_blend(float h_a, float h_b, float mask_b, float contrast) {
    float ma = h_a + (1.0f - mask_b);
    float mb = h_b + mask_b;
    float d  = max(contrast, 1e-3f);
    return clamp((mb - ma) / d * 0.5f + 0.5f, 0.0f, 1.0f);
}

/* ============================================================================
 * 3. Integer Wrapping & Deterministic PCG Hashes
 * ============================================================================ */

static inline int pbr_wrap_i(int x, int period) {
    int m = x % period;
    return m < 0 ? m + period : m;
}

static inline int2 pbr_wrap_i2(int2 p, int2 period) {
    return int2(pbr_wrap_i(p.x, period.x), pbr_wrap_i(p.y, period.y));
}

static inline float2 pbr_wrap_uv(float2 uv) {
    return uv - floor(uv);
}

static inline float pbr_u01(uint h) {
    return float(h >> 8u) * (1.0f / 16777216.0f);
}

static inline uint2 pbr_pcg2d(uint2 v) {
    v = v * 1664525u + 1013904223u;
    v.x += v.y * 1664525u;
    v.y += v.x * 1664525u;
    v = v ^ (v >> 16u);
    v.x += v.y * 1664525u;
    v.y += v.x * 1664525u;
    v = v ^ (v >> 16u);
    return v;
}

static inline uint3 pbr_pcg3d(uint3 v) {
    v = v * 1664525u + 1013904223u;
    v.x += v.y * v.z;
    v.y += v.z * v.x;
    v.z += v.x * v.y;
    v ^= v >> 16u;
    v.x += v.y * v.z;
    v.y += v.z * v.x;
    v.z += v.x * v.y;
    return v;
}

static inline uint4 pbr_pcg4d(uint4 v) {
    v = v * 1664525u + 1013904223u;
    v.x += v.y * v.w;
    v.y += v.z * v.x;
    v.z += v.x * v.y;
    v.w += v.y * v.z;
    v ^= v >> 16u;
    v.x += v.y * v.w;
    v.y += v.z * v.x;
    v.z += v.x * v.y;
    v.w += v.y * v.z;
    return v;
}

static inline float pbr_hash21(int2 p, uint seed = 0u) {
    uint2 h = pbr_pcg2d(uint2(uint(p.x) + seed * 374761393u,
                              uint(p.y) + seed * 668265263u));
    return pbr_u01(h.x ^ h.y);
}

static inline float2 pbr_hash22(int2 p, uint seed = 0u) {
    uint3 h = pbr_pcg3d(uint3(uint(p.x), uint(p.y), seed * 2246822519u + 17u));
    return float2(pbr_u01(h.x), pbr_u01(h.y));
}

static inline float2 pbr_hash22(float2 p) {
    uint2 h = pbr_pcg2d(uint2(as_type<uint>(p.x), as_type<uint>(p.y)));
    return float2(pbr_u01(h.x), pbr_u01(h.y));
}

static inline float3 pbr_hash23(int2 p, uint seed = 0u) {
    uint3 h = pbr_pcg3d(uint3(uint(p.x), uint(p.y), seed * 2246822519u + 101u));
    return float3(pbr_u01(h.x), pbr_u01(h.y), pbr_u01(h.z));
}

static inline float4 pbr_hash24(int2 p, uint seed = 0u) {
    uint4 h = pbr_pcg4d(uint4(uint(p.x), uint(p.y),
                              seed * 2246822519u + 31u,
                              seed * 3266489917u + 131u));
    return float4(pbr_u01(h.x), pbr_u01(h.y), pbr_u01(h.z), pbr_u01(h.w));
}

static inline float pbr_hash21_p(int2 p, int2 period, uint seed) {
    return pbr_hash21(pbr_wrap_i2(p, period), seed);
}

static inline float2 pbr_hash22_p(int2 p, int2 period, uint seed) {
    return pbr_hash22(pbr_wrap_i2(p, period), seed);
}

static inline float3 pbr_hash23_p(int2 p, int2 period, uint seed) {
    return pbr_hash23(pbr_wrap_i2(p, period), seed);
}

static inline float4 pbr_hash24_p(int2 p, int2 period, uint seed) {
    return pbr_hash24(pbr_wrap_i2(p, period), seed);
}

/* ============================================================================
 * 4. Exact Integer-Period 2D Value, Gradient, FBM & Ridged Noise
 *    All functions are strictly periodic on uv in [0, 1)^2 for period >= 1.
 * ============================================================================ */

static inline float2 pbr_fade2(float2 t) {
    return t * t * t * (t * (t * 6.0f - 15.0f) + 10.0f);
}

/* Periodic C2 value noise in [0, 1]. */
static inline float pbr_vnoise_p(float2 uv, int2 period, uint seed) {
    float2 p  = uv * float2(period);
    int2   i0 = int2(floor(p));
    float2 f  = p - float2(i0);
    float2 u  = pbr_fade2(f);

    int x0 = pbr_wrap_i(i0.x,      period.x);
    int x1 = pbr_wrap_i(i0.x + 1,  period.x);
    int y0 = pbr_wrap_i(i0.y,      period.y);
    int y1 = pbr_wrap_i(i0.y + 1,  period.y);

    float a = pbr_hash21(int2(x0, y0), seed);
    float b = pbr_hash21(int2(x1, y0), seed);
    float c = pbr_hash21(int2(x0, y1), seed);
    float d = pbr_hash21(int2(x1, y1), seed);

    return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}

static inline float pbr_vnoise_p(float2 uv, int period, uint seed) {
    return pbr_vnoise_p(uv, int2(period), seed);
}

static inline float2 pbr_grad2(int2 cell, uint seed) {
    float ang = pbr_hash21(cell, seed) * kPbrTwoPi;
    return float2(cos(ang), sin(ang));
}

/* Periodic C2 gradient (Perlin) noise in approximately [-1, 1]. */
static inline float pbr_gnoise_p(float2 uv, int2 period, uint seed) {
    float2 p  = uv * float2(period);
    int2   i0 = int2(floor(p));
    float2 f  = p - float2(i0);
    float2 u  = pbr_fade2(f);

    int x0 = pbr_wrap_i(i0.x,     period.x);
    int x1 = pbr_wrap_i(i0.x + 1, period.x);
    int y0 = pbr_wrap_i(i0.y,     period.y);
    int y1 = pbr_wrap_i(i0.y + 1, period.y);

    float n00 = dot(pbr_grad2(int2(x0, y0), seed), f - float2(0.0f, 0.0f));
    float n10 = dot(pbr_grad2(int2(x1, y0), seed), f - float2(1.0f, 0.0f));
    float n01 = dot(pbr_grad2(int2(x0, y1), seed), f - float2(0.0f, 1.0f));
    float n11 = dot(pbr_grad2(int2(x1, y1), seed), f - float2(1.0f, 1.0f));

    float v = mix(mix(n00, n10, u.x), mix(n01, n11, u.x), u.y);
    return clamp(v * 1.41421356f, -1.0f, 1.0f);
}

static inline float pbr_gnoise_p(float2 uv, int period, uint seed) {
    return pbr_gnoise_p(uv, int2(period), seed);
}

static inline float pbr_gnoise01_p(float2 uv, int2 period, uint seed) {
    return pbr_gnoise_p(uv, period, seed) * 0.5f + 0.5f;
}

static inline float pbr_gnoise01_p(float2 uv, int period, uint seed) {
    return pbr_gnoise_p(uv, int2(period), seed) * 0.5f + 0.5f;
}

/* Periodic signed gradient FBM in [-1, 1]. Each octave doubles integer period. */
static inline float pbr_fbm_s_p(float2 uv, int2 base_period, int octaves, uint seed,
                                float gain = 0.5f) {
    float sum  = 0.0f;
    float amp  = 0.5f;
    float norm = 0.0f;
    int2  per  = base_period;
    for (int i = 0; i < octaves; ++i) {
        sum  += amp * pbr_gnoise_p(uv, per, seed + uint(i) * 97u);
        norm += amp;
        amp  *= gain;
        per  *= 2;
    }
    return norm > 0.0f ? (sum / norm) : 0.0f;
}

static inline float pbr_fbm_s_p(float2 uv, int base_period, int octaves, uint seed,
                                float gain = 0.5f) {
    return pbr_fbm_s_p(uv, int2(base_period), octaves, seed, gain);
}

/* Periodic unsigned gradient FBM in [0, 1]. */
static inline float pbr_fbm_p(float2 uv, int2 base_period, int octaves, uint seed,
                              float gain = 0.5f) {
    return clamp(pbr_fbm_s_p(uv, base_period, octaves, seed, gain) * 0.5f + 0.5f, 0.0f, 1.0f);
}

static inline float pbr_fbm_p(float2 uv, int base_period, int octaves, uint seed,
                              float gain = 0.5f) {
    return pbr_fbm_p(uv, int2(base_period), octaves, seed, gain);
}

/* Periodic weighted ridged multifractal in [0, 1] (1 = sharp ridge crest). */
static inline float pbr_ridged_p(float2 uv, int2 base_period, int octaves, uint seed,
                                 float sharpness = 2.0f, float gain = 0.5f) {
    float sum    = 0.0f;
    float amp    = 0.5f;
    float norm   = 0.0f;
    float weight = 1.0f;
    int2  per    = base_period;
    for (int i = 0; i < octaves; ++i) {
        float n = 1.0f - abs(pbr_gnoise_p(uv, per, seed + uint(i) * 131u));
        n = powr(max(n, 1e-6f), sharpness);
        float s = n * weight;
        weight = clamp(s * 1.6f, 0.2f, 1.0f);
        sum  += s * amp;
        norm += amp;
        amp  *= gain;
        per  *= 2;
    }
    return norm > 0.0f ? clamp(sum / norm, 0.0f, 1.0f) : 0.0f;
}

static inline float pbr_ridged_p(float2 uv, int base_period, int octaves, uint seed,
                                 float sharpness = 2.0f, float gain = 0.5f) {
    return pbr_ridged_p(uv, int2(base_period), octaves, seed, sharpness, gain);
}

/* Periodic 2D domain warp (preserves strict [0, 1)^2 periodicity). */
static inline float2 pbr_warp2_p(float2 uv, int2 period, uint seed, float amp,
                                 int octaves = 2) {
    float wx = pbr_fbm_s_p(uv, period, octaves, seed,        0.5f);
    float wy = pbr_fbm_s_p(uv, period, octaves, seed + 409u, 0.5f);
    return uv + float2(wx, wy) * amp;
}

static inline float2 pbr_warp2_p(float2 uv, int period, uint seed, float amp,
                                 int octaves = 2) {
    return pbr_warp2_p(uv, int2(period), seed, amp, octaves);
}

/* ============================================================================
 * 5. Exact Integer-Period 2D Voronoi (F1, F2, Exact Edge Distance, Cell ID)
 * ============================================================================ */

struct PbrVoronoi {
    float  f1;        /* Euclidean distance to nearest feature (cell units) */
    float  f2;        /* Euclidean distance to 2nd-nearest feature */
    float  edge;      /* Distance to nearest Voronoi cell border (cell units) */
    float  id;        /* Deterministic per-cell scalar in [0, 1) */
    float2 cell_uv;   /* Vector from query point to nearest feature (cell units) */
    float2 cell_rand; /* Extra per-cell randoms in [0, 1)^2 */
};

/* Single-pass 3x3 periodic Voronoi (edge = f2 - f1; fast for fine/mid layers). */
static inline PbrVoronoi pbr_voronoi_fast_p(float2 uv, int2 period, uint seed,
                                            float jitter = 0.88f) {
    float2 p = uv * float2(period);
    int2   n = int2(floor(p));
    float2 f = p - float2(n);

    float  d1 = 1e9f;
    float  d2 = 1e9f;
    float2 mr = float2(0.0f);
    float  id = 0.0f;
    float2 cr = float2(0.0f);
    float  pad = 0.5f * (1.0f - jitter);

    for (int j = -1; j <= 1; ++j) {
        for (int i = -1; i <= 1; ++i) {
            int2   g = int2(i, j);
            float4 h = pbr_hash24_p(n + g, period, seed);
            float2 o = pad + jitter * h.xy;
            float2 r = float2(g) + o - f;
            float  d = dot(r, r);
            if (d < d1) {
                d2 = d1;
                d1 = d;
                mr = r;
                id = h.z;
                cr = float2(h.w, fract(h.z * 13.37f + h.w * 7.13f));
            } else if (d < d2) {
                d2 = d;
            }
        }
    }

    PbrVoronoi out;
    out.f1        = sqrt(max(d1, 0.0f));
    out.f2        = sqrt(max(d2, 0.0f));
    out.edge      = max(out.f2 - out.f1, 0.0f);
    out.id        = id;
    out.cell_uv   = mr;
    out.cell_rand = cr;
    return out;
}

static inline PbrVoronoi pbr_voronoi_fast_p(float2 uv, int period, uint seed,
                                            float jitter = 0.88f) {
    return pbr_voronoi_fast_p(uv, int2(period), seed, jitter);
}

/* Two-pass periodic Voronoi with exact Euclidean distance to cell border (IQ). */
static inline PbrVoronoi pbr_voronoi_p(float2 uv, int2 period, uint seed,
                                       float jitter = 0.88f) {
    float2 p = uv * float2(period);
    int2   n = int2(floor(p));
    float2 f = p - float2(n);

    float  d1  = 1e9f;
    float  d2  = 1e9f;
    int2   mg  = int2(0);
    float2 mr  = float2(0.0f);
    float  id  = 0.0f;
    float2 cr  = float2(0.0f);
    float  pad = 0.5f * (1.0f - jitter);

    for (int j = -1; j <= 1; ++j) {
        for (int i = -1; i <= 1; ++i) {
            int2   g = int2(i, j);
            float4 h = pbr_hash24_p(n + g, period, seed);
            float2 o = pad + jitter * h.xy;
            float2 r = float2(g) + o - f;
            float  d = dot(r, r);
            if (d < d1) {
                d2 = d1;
                d1 = d;
                mg = g;
                mr = r;
                id = h.z;
                cr = float2(h.w, fract(h.z * 13.37f + h.w * 7.13f));
            } else if (d < d2) {
                d2 = d;
            }
        }
    }

    float md = 8.0f;
    for (int j = -2; j <= 2; ++j) {
        for (int i = -2; i <= 2; ++i) {
            int2   g = mg + int2(i, j);
            float4 h4 = pbr_hash24_p(n + g, period, seed);
            float2 o  = pad + jitter * h4.xy;
            float2 r  = float2(g) + o - f;
            float2 dr = r - mr;
            float  l2 = dot(dr, dr);
            if (l2 > 1e-5f) {
                md = min(md, dot(0.5f * (mr + r), dr * rsqrt(l2)));
            }
        }
    }

    PbrVoronoi out;
    out.f1        = sqrt(max(d1, 0.0f));
    out.f2        = sqrt(max(d2, 0.0f));
    out.edge      = max(md, 0.0f);
    out.id        = id;
    out.cell_uv   = mr;
    out.cell_rand = cr;
    return out;
}

static inline PbrVoronoi pbr_voronoi_p(float2 uv, int period, uint seed,
                                       float jitter = 0.88f) {
    return pbr_voronoi_p(uv, int2(period), seed, jitter);
}

#endif /* __METAL_VERSION__ */
#endif /* BOW_PBR_COMMON_H */
