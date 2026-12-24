#ifndef BOW_SURFACE_CONTRACT_H
#define BOW_SURFACE_CONTRACT_H

/*
 * bow — Decoupled Geometry x SurfaceData x Lighting x Pass Contract (MSL 3.2)
 *
 * Self-contained, zero-warning header under:
 *   metal -std=metal3.2 -mmacosx-version-min=15.0 -Wall -Wextra -Werror
 *
 * Design invariants (Apple7 / M1 Pro TBDR):
 *   - All structs here are register-only / varying contracts, NOT GPU buffer
 *     ABI structs (3-lane vectors are intentional for ALU/GPR packing).
 *   - Shading quantities use `half` (16-bit) to halve static GPR pressure;
 *     world positions, clip positions, UVs, and height ranges stay `float`.
 *   - All helpers are C++14 `inline` so multiple .air TUs link cleanly into
 *     a single .metallib without duplicate external symbols.
 *   - Zero [[buffer]] / [[texture]] / [[sampler]] globals.
 *   - Debug view specialization uses [[function_constant(10)]] (kBowDebugView).
 *     When kBowDebugView == 0 (or omitted via kBowDebugViewMode), debug
 *     evaluation is dead-code-eliminated at AIR->AGX specialization (0 cost).
 *   - Pass driver bow_run_forward_hdr<false, ...> is structurally free of
 *     discard_fragment() to preserve Apple7 Hidden Surface Removal (HSR).
 */

#ifdef __METAL_VERSION__
#include <metal_stdlib>
using namespace metal;
#define BOW_SC_ENUM_TYPE : uint
#else
#include <stdint.h>
#define BOW_SC_ENUM_TYPE
#endif

/* ============================================================================
 * 1. Shared Enums (readable from both MSL 3.2 and C/ObjC)
 * ============================================================================ */

enum BowDebugView BOW_SC_ENUM_TYPE {
    BOW_DBG_OFF       = 0u,
    BOW_DBG_ALBEDO    = 1u,
    BOW_DBG_NORMAL    = 2u,
    BOW_DBG_ROUGHNESS = 3u,
    BOW_DBG_AO        = 4u,
    BOW_DBG_SHADOW    = 5u,
    BOW_DBG_LIGHTING  = 6u,
    BOW_DBG_LOD       = 7u,
    BOW_DBG_CLUSTERS  = 8u,
    BOW_DBG_METALLIC  = 9u,
    BOW_DBG_HEIGHT    = 10u,
    BOW_DBG_COUNT     = 11u,
};

enum BowShadingModel BOW_SC_ENUM_TYPE {
    BOW_SM_LIT         = 0u,
    BOW_SM_FOLIAGE_SSS = 1u,
    BOW_SM_CLOTH_SHEEN = 2u,
    BOW_SM_CLEARCOAT   = 3u,
    BOW_SM_UNLIT       = 4u,
};

#undef BOW_SC_ENUM_TYPE

#ifdef __METAL_VERSION__

/* ============================================================================
 * 2. Function Constant Registry (index 10 = Debug View) & Precision Constants
 * ============================================================================ */

/*
 * Index 10 is reserved globally across bow for debug view specialization.
 * Prefer reading kBowDebugViewMode (or bow_debug_view_enabled()) in shaders
 * that may also be loaded unspecialized without MTLFunctionConstantValues.
 */
constant uint kBowDebugView [[function_constant(10)]];
constant bool kBowDebugViewDefined = is_function_constant_defined(kBowDebugView);
constant uint kBowDebugViewMode    = kBowDebugViewDefined ? kBowDebugView : 0u;

/* 0.089^4 = 6.27e-5 > FP16 min normal (6.10e-5); avoids GGX D=0/NaN in half. */
static constant constexpr half kBowMinRoughnessFp16 = 0.089h;
static constant constexpr half kBowMaxRoughnessFp16 = 0.98h;
static constant constexpr half kBowMaxHdrHalf       = 65000.0h;
static constant constexpr half kBowDefaultF0        = 0.04h;

/* ============================================================================
 * 3. Geometry Axis (register-only vertex -> fragment contract)
 * ============================================================================ */

struct WorldVertex {
    float3 pos_ws;    /* world-space position (fp32) */
    float2 uv;        /* primary UV (fp32) */
    half3  nrm_ws;    /* unit world-space geometric normal */
    half4  tan_sign;  /* xyz = unit world-space tangent, w = bitangent sign */
    half   ao;        /* vertex/baked linear AO [0, 1] */
    half4  fx;        /* per-instance/vertex flash, tell, tint, fade_t */
    uint   mat_meta;  /* mat_id:16 | lod:4 | flags:12 */
};

struct SurfaceVaryings {
    float4 pos      [[position, invariant]];
    float3 pos_ws;
    float2 uv;
    half4  nrm_ao;    /* xyz = nrm_ws, w = vertex ao */
    half4  tan_sign;  /* xyz = tangent_ws, w = bitangent sign */
    half4  fx;
    uint   mat_meta [[flat]];
};

inline uint bow_pack_mat_meta(uint mat_id, uint lod, uint flags) {
    return (mat_id & 0xFFFFu) | ((lod & 0xFu) << 16u) | ((flags & 0xFFFu) << 20u);
}

inline uint bow_unpack_mat_id(uint mat_meta) {
    return mat_meta & 0xFFFFu;
}

inline uint bow_unpack_lod(uint mat_meta) {
    return (mat_meta >> 16u) & 0xFu;
}

inline uint bow_unpack_flags(uint mat_meta) {
    return (mat_meta >> 20u) & 0xFFFu;
}

inline SurfaceVaryings bow_pack_varyings(float4 clip_pos, WorldVertex v) {
    SurfaceVaryings o;
    o.pos      = clip_pos;
    o.pos_ws   = v.pos_ws;
    o.uv       = v.uv;
    o.nrm_ao   = half4(v.nrm_ws, v.ao);
    o.tan_sign = v.tan_sign;
    o.fx       = v.fx;
    o.mat_meta = v.mat_meta;
    return o;
}

/* ============================================================================
 * 4. Surface Axis (pure material evaluation; independent of lighting/pass)
 * ============================================================================ */

struct SurfaceData {
    half3 albedo;          /* linear base color [0, 1] */
    half3 normal_ws;       /* unit world-space shading normal */
    half  roughness;       /* linear perceptual roughness [0.089, 0.98] */
    half  metallic;        /* metalness [0, 1] */
    half  ao;              /* material/micro linear AO [0, 1] */
    half3 emissive;        /* linear HDR emissive radiance */
    half  subsurface;      /* wrap/translucency SSS weight [0, 1] */
    half3 subsurface_col;  /* linear subsurface tint */
    half  sheen;           /* cloth/moss/fuzz retro-sheen weight [0, 1] */
    half  alpha;           /* coverage/opacity [0, 1] */
    half  mask_a;          /* signed _hdrTex.a (-0.7h body, -1.0h weakpoint, 0.0h default) */
    half  wetness;         /* surface wetness [0, 1] */
    half  alpha_cutoff;    /* cutout threshold used only when kMasked == true */
};

inline SurfaceData surface_default() {
    SurfaceData s;
    s.albedo         = half3(0.5h);
    s.normal_ws      = half3(0.0h, 1.0h, 0.0h);
    s.roughness      = 0.5h;
    s.metallic       = 0.0h;
    s.ao             = 1.0h;
    s.emissive       = half3(0.0h);
    s.subsurface     = 0.0h;
    s.subsurface_col = half3(0.0h);
    s.sheen          = 0.0h;
    s.alpha          = 1.0h;
    s.mask_a         = 0.0h;
    s.wetness        = 0.0h;
    s.alpha_cutoff   = 0.5h;
    return s;
}

/* ============================================================================
 * 5. Lighting Axis (environment context, prepared BSDF & lighting output)
 * ============================================================================ */

struct LightContext {
    float3 pos_ws;          /* world-space shading point (fp32) */
    half3  view_dir;        /* unit vector from surface toward camera */
    half3  sun_dir;         /* unit vector from surface toward sun */
    half3  sun_color;       /* linear sun irradiance RGB */
    half3  sky_color;       /* hemisphere sky ambient RGB (or L0+L1y eval) */
    half3  ground_color;    /* hemisphere ground bounce RGB */
    half   shadow;          /* directional shadow visibility [0, 1] */
    half   gtao;            /* screen-space GTAO visibility [0, 1] */
    half   contact_ao;      /* contact/crevice AO [0, 1] */
    half3  fog_color;       /* in-scattered fog / aerial perspective RGB */
    half   fog_factor;      /* fog blend weight [0, 1] (0 = clear, 1 = full) */
    half3  lit_no_albedo;   /* optional pre-evaluated irradiance for BOW_DBG_LIGHTING */
    bool   has_lit_result;  /* true when lit_no_albedo is populated */
    uint   lod;             /* active LOD index for BOW_DBG_LOD */
    uint   cluster_count;   /* active proxy/cluster lights for BOW_DBG_CLUSTERS */
    uint   cluster_max;     /* heatmap ceiling for BOW_DBG_CLUSTERS */
    float2 height_range;    /* [min_y, max_y] world meters for BOW_DBG_HEIGHT */
};

inline LightContext light_context_default() {
    LightContext lc;
    lc.pos_ws         = float3(0.0f);
    lc.view_dir       = half3(0.0h, 0.0h, 1.0h);
    lc.sun_dir        = half3(0.45h, 0.75h, 0.48h);
    lc.sun_color      = half3(1.0h);
    lc.sky_color      = half3(0.35h, 0.50h, 0.75h);
    lc.ground_color   = half3(0.18h, 0.15h, 0.12h);
    lc.shadow         = 1.0h;
    lc.gtao           = 1.0h;
    lc.contact_ao     = 1.0h;
    lc.fog_color      = half3(0.0h);
    lc.fog_factor     = 0.0h;
    lc.lit_no_albedo  = half3(0.0h);
    lc.has_lit_result = false;
    lc.lod            = 0u;
    lc.cluster_count  = 0u;
    lc.cluster_max    = 16u;
    lc.height_range   = float2(-4.0f, 32.0f);
    return lc;
}

struct BsdfData {
    half3 diff_color;    /* albedo * (1 - metallic) */
    half3 f0;            /* mix(0.04, albedo, metallic) */
    half3 n;             /* safe-normalized world-space shading normal */
    half3 energy_comp;   /* multi-scatter GGX energy compensation */
    half  perceptual_r;  /* clamped perceptual roughness [0.089, 0.98] */
    half  alpha_r;       /* perceptual_r^2 */
    half  nov;           /* clamped max(dot(n, v), 1e-4) */
    half  f90;           /* grazing reflectance (specular occlusion scaled) */
};

struct LightResult {
    half3 radiance;       /* final lit RGB (excluding emissive & fog) */
    half3 lit_no_albedo;  /* irradiance/lighting-only for BOW_DBG_LIGHTING */
    half  shadow;         /* 0..1 visibility for BOW_DBG_SHADOW */
    half  ao_combined;    /* combined AO for BOW_DBG_AO */
    uint  cluster_count;  /* active proxy lights for BOW_DBG_CLUSTERS */
};

inline LightResult light_result_default() {
    LightResult lr;
    lr.radiance      = half3(0.0h);
    lr.lit_no_albedo = half3(0.0h);
    lr.shadow        = 1.0h;
    lr.ao_combined   = 1.0h;
    lr.cluster_count = 0u;
    return lr;
}

/* ============================================================================
 * 6. Inline Surface / BSDF / HDR Helpers
 * ============================================================================ */

inline half3 bow_sc_safe_norm_h(half3 v, half3 fallback = half3(0.0h, 1.0h, 0.0h)) {
    half l2 = dot(v, v);
    return (l2 > 1e-4h) ? (v * rsqrt(l2)) : fallback;
}

inline float3 bow_sc_safe_norm_f(float3 v, float3 fallback = float3(0.0f, 1.0f, 0.0f)) {
    float l2 = dot(v, v);
    return (l2 > 1e-10f) ? (v * rsqrt(l2)) : fallback;
}

inline half3 bow_clamp_hdr(half3 c) {
    return min(max(c, half3(0.0h)), half3(kBowMaxHdrHalf));
}

inline half bow_combined_ao(SurfaceData s, LightContext lc) {
    return saturate(min(s.ao, lc.gtao) * lc.contact_ao);
}

/* Apply dielectric darkening and roughness smoothing from s.wetness. */
inline SurfaceData bow_apply_wetness(SurfaceData s) {
    half w = saturate(s.wetness);
    half porosity = (1.0h - saturate(s.metallic)) * saturate(s.roughness * 1.25h);
    half darken = mix(1.0h, 0.45h, w * porosity);
    s.albedo    = s.albedo * darken;
    s.roughness = clamp(mix(s.roughness, 0.12h, w), kBowMinRoughnessFp16, kBowMaxRoughnessFp16);
    return s;
}

/*
 * Tokuyoshi & Kaplanyan (2021) geometric specular anti-aliasing.
 * IMPORTANT: Call in uniform quad control flow BEFORE any discard_fragment().
 * Derivatives are evaluated in fp32 to avoid subnormal underflow on flat quads.
 */
inline half bow_apply_gsaa(half3 n_ws, half perceptual_roughness) {
    float3 n   = float3(n_ws);
    float3 dnx = dfdx(n);
    float3 dny = dfdy(n);
    float variance = 0.5f * (dot(dnx, dnx) + dot(dny, dny));
    float kernel_r2 = min(2.0f * variance, 0.18f);
    float r  = clamp(float(perceptual_roughness), float(kBowMinRoughnessFp16), float(kBowMaxRoughnessFp16));
    float a  = r * r;
    float a2 = saturate(a * a + kernel_r2);
    return clamp(half(sqrt(sqrt(a2))), kBowMinRoughnessFp16, kBowMaxRoughnessFp16);
}

inline BsdfData bow_prepare_bsdf(
    SurfaceData s,
    half        r_aa,
    half3       v_ws,
    half2       dfg = half2(1.0h, 1.0h)
) {
    BsdfData b;
    half  metal  = saturate(s.metallic);
    half3 albedo = max(s.albedo, half3(0.0h));
    half3 n      = bow_sc_safe_norm_h(s.normal_ws);
    half3 v      = bow_sc_safe_norm_h(v_ws, half3(0.0h, 0.0h, 1.0h));
    half  pr     = clamp(r_aa, kBowMinRoughnessFp16, kBowMaxRoughnessFp16);
    half  dfg_y  = max(dfg.y, 1e-3h);

    b.diff_color   = albedo * (1.0h - metal);
    b.f0           = mix(half3(kBowDefaultF0), albedo, metal);
    b.n            = n;
    b.energy_comp  = half3(1.0h) + b.f0 * (1.0h / dfg_y - 1.0h);
    b.perceptual_r = pr;
    b.alpha_r      = pr * pr;
    b.nov          = max(dot(n, v), 1e-4h);
    b.f90          = saturate(dot(b.f0, half3(50.0h * 0.33h)));
    return b;
}

inline half3 bow_apply_fog_ctx(half3 rgb, LightContext lc) {
    return mix(rgb, lc.fog_color, saturate(lc.fog_factor));
}

/* ============================================================================
 * 7. Zero-Cost Debug View Evaluation
 * ============================================================================ */

/* Smooth 5-stop heatmap: blue -> cyan -> green -> yellow -> red. */
inline float3 bow_debug_heatmap(float t) {
    float x = saturate(t) * 4.0f;
    float3 c0 = float3(0.08f, 0.18f, 0.85f);
    float3 c1 = float3(0.05f, 0.78f, 0.88f);
    float3 c2 = float3(0.18f, 0.82f, 0.25f);
    float3 c3 = float3(0.96f, 0.84f, 0.12f);
    float3 c4 = float3(0.92f, 0.14f, 0.12f);
    if (x < 1.0f) return mix(c0, c1, x);
    if (x < 2.0f) return mix(c1, c2, x - 1.0f);
    if (x < 3.0f) return mix(c2, c3, x - 2.0f);
    return mix(c3, c4, x - 3.0f);
}

inline float3 bow_debug_lod_color(uint lod) {
    switch (lod) {
        case 0u: return float3(0.18f, 0.82f, 0.28f); /* LOD0: green */
        case 1u: return float3(0.92f, 0.84f, 0.15f); /* LOD1: yellow */
        case 2u: return float3(0.95f, 0.48f, 0.10f); /* LOD2: orange */
        case 3u: return float3(0.90f, 0.15f, 0.15f); /* LOD3: red */
        default: return float3(0.75f, 0.20f, 0.88f); /* LOD4+/impostor: magenta */
    }
}

/*
 * Evaluate a diagnostic RGB color for `mode` (see BowDebugView).
 * When called with a specialized constant `kBowDebugView == 0u` (or
 * `kBowDebugViewMode == 0u`), the compiler folds the switch away completely.
 */
inline float3 bow_eval_debug_view(SurfaceData s, LightContext lc, uint mode) {
    switch (mode) {
        case BOW_DBG_OFF:
            return float3(0.0f);
        case BOW_DBG_ALBEDO:
            return saturate(float3(s.albedo));
        case BOW_DBG_NORMAL:
            return bow_sc_safe_norm_f(float3(s.normal_ws)) * 0.5f + 0.5f;
        case BOW_DBG_ROUGHNESS:
            return float3(saturate(float(s.roughness)));
        case BOW_DBG_AO:
            return float3(float(bow_combined_ao(s, lc)));
        case BOW_DBG_SHADOW:
            return float3(saturate(float(lc.shadow)));
        case BOW_DBG_LIGHTING: {
            if (lc.has_lit_result) {
                return max(float3(lc.lit_no_albedo), float3(0.0f));
            }
            float3 n = bow_sc_safe_norm_f(float3(s.normal_ws));
            float3 l = bow_sc_safe_norm_f(float3(lc.sun_dir));
            float  ndotl = max(dot(n, l), 0.0f);
            float3 hemi  = mix(float3(lc.ground_color), float3(lc.sky_color), n.y * 0.5f + 0.5f);
            float  ao    = float(bow_combined_ao(s, lc));
            return max(float3(lc.sun_color) * (ndotl * saturate(float(lc.shadow))) + hemi * ao,
                       float3(0.0f));
        }
        case BOW_DBG_LOD:
            return bow_debug_lod_color(lc.lod);
        case BOW_DBG_CLUSTERS: {
            if (lc.cluster_count == 0u) {
                return float3(0.04f, 0.04f, 0.08f);
            }
            float denom = float(max(lc.cluster_max, 1u));
            return bow_debug_heatmap(float(lc.cluster_count) / denom);
        }
        case BOW_DBG_METALLIC:
            return float3(saturate(float(s.metallic)));
        case BOW_DBG_HEIGHT: {
            float span = max(lc.height_range.y - lc.height_range.x, 1e-3f);
            float t    = saturate((lc.pos_ws.y - lc.height_range.x) / span);
            float3 col = bow_debug_heatmap(t);
            /* Subtle 10-band elevation iso-contours (no screen-space derivatives). */
            float band = fract(t * 10.0f);
            float line = (band < 0.04f || band > 0.96f) ? 0.72f : 1.0f;
            return col * line;
        }
        default:
            return float3(0.0f);
    }
}

inline bool bow_debug_view_enabled() {
    return kBowDebugViewMode != BOW_DBG_OFF;
}

inline float3 bow_apply_debug_view(float3 shaded_rgb, SurfaceData s, LightContext lc) {
    if (kBowDebugViewMode == BOW_DBG_OFF) {
        return shaded_rgb;
    }
    return bow_eval_debug_view(s, lc, kBowDebugViewMode);
}

/* ============================================================================
 * 8. Pass Axis Driver (C++14-safe, HSR-preserving when kMasked == false)
 * ============================================================================ */

template <bool kMasked>
struct BowAlphaMaskOp {
    static inline void apply(half alpha, half cutoff) {
        (void)alpha;
        (void)cutoff;
    }
};

template <>
struct BowAlphaMaskOp<true> {
    static inline void apply(half alpha, half cutoff) {
        if (alpha < cutoff) {
            discard_fragment();
        }
    }
};

/*
 * Standard forward HDR fragment driver.
 *   eval_surf(in)            -> SurfaceData
 *   eval_light(s, bsdf, lc)  -> LightResult
 *   apply_fog(rgb, lc)       -> half3
 *
 * Execution order:
 *   1. eval_surf
 *   2. bow_apply_gsaa (uniform quad, strictly BEFORE any discard)
 *   3. BowAlphaMaskOp<kMasked>::apply (no-op when kMasked == false)
 *   4. Early-out for surface-only debug views (DCE'd when kBowDebugViewMode == 0)
 *   5. bow_prepare_bsdf -> eval_light
 *   6. Lighting/post debug views (DCE'd when kBowDebugViewMode == 0)
 *   7. bow_clamp_hdr(apply_fog(lr.radiance + s.emissive, lc)), .a = s.mask_a
 */
template <bool kMasked, typename SurfFn, typename LightFn, typename FogFn>
inline half4 bow_run_forward_hdr(
    SurfaceVaryings in,
    LightContext    lc,
    SurfFn          eval_surf,
    LightFn         eval_light,
    FogFn           apply_fog
) {
    SurfaceData s = eval_surf(in);
    half r_aa = bow_apply_gsaa(s.normal_ws, s.roughness);
    BowAlphaMaskOp<kMasked>::apply(s.alpha, s.alpha_cutoff);

    lc.pos_ws = in.pos_ws;
    lc.lod    = bow_unpack_lod(in.mat_meta);

    if (kBowDebugViewMode == BOW_DBG_ALBEDO ||
        kBowDebugViewMode == BOW_DBG_NORMAL ||
        kBowDebugViewMode == BOW_DBG_ROUGHNESS ||
        kBowDebugViewMode == BOW_DBG_METALLIC ||
        kBowDebugViewMode == BOW_DBG_LOD ||
        kBowDebugViewMode == BOW_DBG_HEIGHT) {
        return half4(half3(bow_eval_debug_view(s, lc, kBowDebugViewMode)), s.mask_a);
    }

    BsdfData    bsdf = bow_prepare_bsdf(s, r_aa, lc.view_dir);
    LightResult lr   = eval_light(s, bsdf, lc);

    if (kBowDebugViewMode != BOW_DBG_OFF) {
        lc.shadow         = lr.shadow;
        lc.gtao           = lr.ao_combined;
        lc.contact_ao     = 1.0h;
        lc.lit_no_albedo  = lr.lit_no_albedo;
        lc.has_lit_result = true;
        lc.cluster_count  = lr.cluster_count;
        SurfaceData s_dbg = s;
        s_dbg.ao          = lr.ao_combined;
        return half4(bow_clamp_hdr(half3(bow_eval_debug_view(s_dbg, lc, kBowDebugViewMode))),
                     s.mask_a);
    }

    half3 out_rgb = bow_clamp_hdr(apply_fog(lr.radiance + s.emissive, lc));
    return half4(out_rgb, s.mask_a);
}

#endif /* __METAL_VERSION__ */
#endif /* BOW_SURFACE_CONTRACT_H */
