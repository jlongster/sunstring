/*
 * bow — Live PBR Material & Texture Inspector / 3D Shader-Ball Preview (MSL 3.2)
 *
 * Zero vertex buffers: 1 fullscreen triangle (`ed_mat_preview_vs`, vid 0..2).
 * Render target: `MTLPixelFormatRGBA8Unorm_sRGB` (256x256 or 384x384).
 *   - Lit mode outputs AgX-tonemapped linear Rec.709 in [0, 1] (HW encodes sRGB).
 *   - Albedo mode outputs HW-decoded linear albedo (tinted for PBR).
 *   - Data channels (Normal/Roughness/Height/AO/Alpha) pass through
 *     `pbr_srgb_to_linear` so raw [0, 1] values read perceptually exact in sRGB
 *     (e.g. flat normal (0,0,1) -> (128,128,255), roughness 0.5 -> 128).
 *
 * All helpers are `static inline` to prevent duplicate symbols when linking
 * multiple `.air` translation units into one `.metallib`.
 */

#include <metal_stdlib>
using namespace metal;

#include "lib/pbr_common.h"
#include "ed_mat_studio.h"

/* ============================================================================
 * 1. Vertex Stage (Fullscreen Triangle, Zero VB)
 * ============================================================================ */

struct EdMatVsOut {
    float4 pos [[position]];
    float2 uv; /* top-left (0, 0) -> bottom-right (1, 1) */
};

vertex EdMatVsOut ed_mat_preview_vs(uint vid [[vertex_id]]) {
    float2 p = float2(float((vid << 1u) & 2u), float(vid & 2u));
    EdMatVsOut out;
    out.pos = float4(p.x * 2.0f - 1.0f, 1.0f - p.y * 2.0f, 0.0f, 1.0f);
    out.uv  = p;
    return out;
}

/* ============================================================================
 * 2. Math, Color & AgX Tonemap Helpers
 * ============================================================================ */

static constant constexpr float kInvPi     = 0.31830988618379067154f;
static constant constexpr float kSkyMaxMip = 5.0f;

static inline float3 em_safe_norm(float3 v, float3 fb) {
    float l2 = dot(v, v);
    return l2 > 1e-10f ? v * rsqrt(l2) : fb;
}

static inline float em_pow5(float x) {
    float x2 = x * x;
    return x2 * x2 * x;
}

static inline float3 em_rot_y(float3 v, float c, float s) {
    return float3(c * v.x + s * v.z, v.y, -s * v.x + c * v.z);
}

static inline float3 em_checker_lin(float2 px, float cell) {
    float2 g = floor(px / max(cell, 1.0f));
    float  m = fmod(abs(g.x + g.y), 2.0f);
    /* Crisp dark-slate studio checkerboard in linear space */
    return m < 0.5f ? float3(0.035f, 0.038f, 0.046f)
                    : float3(0.085f, 0.092f, 0.108f);
}

/* Matches bow's folded-matrix AgX + mild punchy look (linear output for _sRGB RT). */
static inline float3 em_agx_tonemap(float3 color) {
    const float3x3 kInset = float3x3(
        float3(0.84247906f, 0.04232804f, 0.04237565f),
        float3(0.07843360f, 0.87846864f, 0.07843360f),
        float3(0.07922375f, 0.07916613f, 0.87914297f)
    );
    const float3x3 kOutset = float3x3(
        float3( 1.19687901f, -0.05289675f, -0.05297163f),
        float3(-0.09802088f,  1.15190313f, -0.09804345f),
        float3(-0.09902974f, -0.09896118f,  1.15107368f)
    );
    const float kMinEv = -12.47393f;
    const float kMaxEv =   4.026069f;

    float3 c = kInset * max(color, float3(0.0f));
    c = clamp(log2(max(c, float3(1e-10f))), kMinEv, kMaxEv);
    float3 x = (c - kMinEv) * (1.0f / (kMaxEv - kMinEv));

    float3 x2 = x * x;
    float3 x4 = x2 * x2;
    c =  15.5f    * x4 * x2
       - 40.14f   * x4 * x
       + 31.96f   * x4
       -  6.868f  * x2 * x
       +  0.4298f * x2
       +  0.1191f * x
       -  0.00232f;

    c = max(kOutset * c, float3(0.0f));

    const float3 kLumaW = float3(0.2126f, 0.7152f, 0.0722f);
    float luma = dot(c, kLumaW);
    c = powr(max(c, float3(1e-8f)), 1.15f);
    c = max(luma + 1.15f * (c - luma), float3(0.0f));

    return saturate(powr(max(c, float3(1e-8f)), 2.2f));
}

static inline float3 em_sun_dir(float azim, float elev) {
    float ce = cos(elev);
    return em_safe_norm(float3(ce * sin(azim), sin(elev), ce * cos(azim)),
                        float3(0.5f, 0.5f, 0.7071f));
}

/* Golden-hour sun irradiance (1/pi-normalized BRDF units), warming near horizon. */
static inline float3 em_sun_irradiance(float elev, float intensity) {
    float t = saturate((elev - 0.02f) / 0.85f);
    float3 low_col  = float3(1.00f, 0.46f, 0.18f); /* deep amber horizon */
    float3 gold_col = float3(1.00f, 0.76f, 0.48f); /* golden hour        */
    float3 high_col = float3(1.00f, 0.94f, 0.84f); /* warm midday        */
    float3 col = t < 0.45f
        ? mix(low_col, gold_col, t / 0.45f)
        : mix(gold_col, high_col, (t - 0.45f) / 0.55f);
    float fade = smoothstep(-0.18f, 0.12f, elev);
    return col * (5.2f * intensity * mix(0.20f, 1.0f, fade));
}

/* ============================================================================
 * 3. GGX Direct BRDF + Split-Sum Sky IBL
 * ============================================================================ */

static inline float em_d_ggx(float ndh, float a2) {
    float d = (ndh * a2 - ndh) * ndh + 1.0f;
    return a2 / max(kPbrPi * d * d, 1e-7f);
}

static inline float em_v_smith_ggx_corr(float ndv, float ndl, float a2) {
    float gv = ndl * sqrt(ndv * ndv * (1.0f - a2) + a2);
    float gl = ndv * sqrt(ndl * ndl * (1.0f - a2) + a2);
    return 0.5f / max(gv + gl, 1e-5f);
}

static inline float3 em_f_schlick(float cos_t, float3 f0) {
    return f0 + (float3(1.0f) - f0) * em_pow5(saturate(1.0f - cos_t));
}

static inline float3 em_f_schlick_rough(float cos_t, float3 f0, float rough) {
    float3 fmax = max(float3(1.0f - rough), f0);
    return f0 + (fmax - f0) * em_pow5(saturate(1.0f - cos_t));
}

static inline float em_spec_occlusion(float ndv, float ao, float rough) {
    float p = exp2(-16.0f * rough - 1.0f);
    return saturate(powr(max(ndv + ao, 1e-5f), p) - 1.0f + ao);
}

struct EmMatData {
    float3 albedo;       /* linear RGB */
    float3 normal_ts;    /* unit tangent-space normal */
    float  roughness;    /* [0.04, 0.98] */
    float  height;       /* [0, 1] (or SSS for foliage) */
    float  ao;           /* [0, 1] */
    float  alpha;        /* [0, 1] */
    float  metallic;     /* [0, 1] */
    float  f0_diel;      /* dielectric F0 */
    float  translucency; /* [0, 1] */
};

static inline float3 em_shade_pbr(
    thread const EmMatData &m,
    float3 N,
    float3 V,
    float3 L,
    float3 sun_e,
    float  ibl_scale,
    texturecube<float> skyIbl,
    texture2d<float>   brdfLut,
    sampler            clampSamp
) {
    float  ndv   = max(dot(N, V), 1e-4f);
    float  rough = pbr_clamp_rough(m.roughness);
    float  alpha = rough * rough;
    float  a2    = max(alpha * alpha, 1e-6f);
    float3 f0    = mix(float3(m.f0_diel), m.albedo, m.metallic);
    float3 diff_col = m.albedo * (1.0f - m.metallic);

    /* Direct golden-hour sun */
    float3 direct = float3(0.0f);
    float  ndl = saturate(dot(N, L));
    if (ndl > 0.0f) {
        float3 H   = em_safe_norm(V + L, N);
        float  ndh = saturate(dot(N, H));
        float  ldh = saturate(dot(L, H));
        float  D   = em_d_ggx(ndh, a2);
        float  Vis = em_v_smith_ggx_corr(ndv, ndl, a2);
        float3 F   = em_f_schlick(ldh, f0);
        float3 kd  = (float3(1.0f) - F) * diff_col * kInvPi;
        float3 ks  = D * Vis * F;
        /* Mild micro-occlusion on direct diffuse in deep crevices */
        float  dir_ao = mix(0.35f, 1.0f, m.ao);
        direct = (kd * dir_ao + ks) * sun_e * ndl;
    }

    /* Foliage wrap + backlit subsurface translucency */
    if (m.translucency > 1e-3f) {
        float  wrap = saturate((dot(N, L) + 0.45f) / 1.45f);
        float3 bl   = em_safe_norm(L + N * 0.35f, L);
        float  back = powr(saturate(dot(V, -bl)), 3.0f);
        float3 sss_tint = m.albedo * float3(1.15f, 1.22f, 0.72f);
        direct += sss_tint * sun_e * (m.translucency * (0.18f * wrap + 0.42f * back) * kInvPi);
    }

    /* Indirect split-sum IBL with Fdez-Aguera multi-scatter compensation */
    float3 R       = reflect(-V, N);
    float3 irrad   = skyIbl.sample(clampSamp, N, level(kSkyMaxMip)).rgb;
    float3 prefilt = skyIbl.sample(clampSamp, R, level(rough * kSkyMaxMip)).rgb;
    float2 brdf    = brdfLut.sample(clampSamp, float2(saturate(ndv), rough)).rg;

    float3 Fr      = em_f_schlick_rough(ndv, f0, rough);
    float3 kS      = Fr;
    float3 FssEss  = kS * brdf.x + brdf.y;
    float  Ems     = max(1.0f - (brdf.x + brdf.y), 0.0f);
    float3 Favg    = f0 + (float3(1.0f) - f0) * (1.0f / 21.0f);
    float3 FmsEms  = Ems * FssEss * Favg / max(float3(1.0f) - Favg * Ems, float3(1e-4f));
    float3 kD      = diff_col * (float3(1.0f) - FssEss - FmsEms);

    float  spec_ao = em_spec_occlusion(ndv, m.ao, rough);
    float3 ibl_d   = (FmsEms + kD) * irrad * m.ao;
    float3 ibl_s   = FssEss * prefilt * spec_ao;

    return direct + (ibl_d + ibl_s) * ibl_scale;
}

/* ============================================================================
 * 4. Parallax Occlusion Mapping & Material Sampling (Zero Divergent dfdx/dfdy)
 * ============================================================================ */

static inline float4 em_sample_arr(
    texture2d_array<float> tex,
    sampler samp,
    float2 uv,
    uint layer,
    bool mip_lock,
    float mip,
    float2 ddx_uv,
    float2 ddy_uv
) {
    if (mip_lock) {
        return tex.sample(samp, uv, layer, level(mip));
    }
    return tex.sample(samp, uv, layer, gradient2d(ddx_uv, ddy_uv));
}

static inline float4 em_sample_2d(
    texture2d<float> tex,
    sampler samp,
    float2 uv,
    bool mip_lock,
    float mip,
    float2 ddx_uv,
    float2 ddy_uv
) {
    if (mip_lock) {
        return tex.sample(samp, uv, level(mip));
    }
    return tex.sample(samp, uv, gradient2d(ddx_uv, ddy_uv));
}

/* Steep Parallax Occlusion Mapping with linear secant refinement. */
static inline float2 em_pom_uv(
    texture2d_array<float> pbrNrmRh,
    sampler anisoSamp,
    float2 uv,
    uint layer,
    float3 V_ts,
    float depth_scale,
    bool mip_lock,
    float mip,
    float2 ddx_uv,
    float2 ddy_uv
) {
    if (depth_scale <= 1e-4f || V_ts.z <= 0.05f) {
        return uv;
    }
    float  vz     = max(V_ts.z, 0.22f);
    float  n_f    = mix(16.0f, 8.0f, saturate(vz));
    int    steps  = int(n_f);
    float  d_lay  = 1.0f / float(steps);
    float2 p_max  = (V_ts.xy / vz) * depth_scale;
    /* Clamp shift to prevent grazing-angle smear */
    float  p_len  = length(p_max);
    if (p_len > 0.09f) p_max *= (0.09f / p_len);
    float2 d_uv   = p_max * d_lay;

    /* Shift around mid-height (0.5) so silhouettes & features stay centered */
    float2 cur_uv = uv + p_max * 0.5f;
    float  cur_l  = 0.0f;
    float  cur_d  = 1.0f - em_sample_arr(pbrNrmRh, anisoSamp, cur_uv, layer,
                                         mip_lock, mip, ddx_uv, ddy_uv).a;
    float2 prev_uv = cur_uv;
    float  prev_d  = cur_d;
    float  prev_l  = 0.0f;

    for (int i = 0; i < 16; ++i) {
        if (i >= steps || cur_l >= cur_d) break;
        prev_uv = cur_uv;
        prev_d  = cur_d;
        prev_l  = cur_l;
        cur_uv -= d_uv;
        cur_l  += d_lay;
        cur_d   = 1.0f - em_sample_arr(pbrNrmRh, anisoSamp, cur_uv, layer,
                                       mip_lock, mip, ddx_uv, ddy_uv).a;
    }

    float after  = cur_d - cur_l;
    float before = prev_d - prev_l;
    float denom  = after - before;
    float w      = abs(denom) > 1e-5f ? saturate(after / denom) : 0.0f;
    return mix(cur_uv, prev_uv, w);
}

static inline EmMatData em_fetch_material(
    constant EdMatPreviewUniforms &u,
    float2 uv,
    float3 V_ts,
    bool   allow_pom,
    bool   mip_lock,
    float2 ddx_uv,
    float2 ddy_uv,
    texture2d_array<float> pbrAlbedoAo,
    texture2d_array<float> pbrNrmRh,
    texture2d_array<float> folAlbedoA,
    texture2d_array<float> folNrmRt,
    texture2d<float>       detailNrm,
    texture2d<float>       brdfLut,
    sampler                anisoSamp,
    sampler                clampSamp
) {
    EmMatData m;
    m.albedo       = float3(0.5f);
    m.normal_ts    = float3(0.0f, 0.0f, 1.0f);
    m.roughness    = 0.5f;
    m.height       = 0.5f;
    m.ao           = 1.0f;
    m.alpha        = 1.0f;
    m.metallic     = 0.0f;
    m.f0_diel      = 0.04f;
    m.translucency = 0.0f;

    if (u.asset_kind == ED_MAT_KIND_PBR) {
        uint   layer = min(u.asset_index, uint(PBR_MAT_COUNT - 1u));
        float  mip   = clamp(u.mip_level, 0.0f, 10.0f);
        float2 suv   = uv;
        if (allow_pom && u.ov.parallax_str > 1e-4f) {
            float depth = u.ov.parallax_str * ED_MAT_PARALLAX_BASE_DEPTH;
            suv = em_pom_uv(pbrNrmRh, anisoSamp, uv, layer, V_ts, depth,
                            mip_lock, mip, ddx_uv, ddy_uv);
        }
        float4 aa = em_sample_arr(pbrAlbedoAo, anisoSamp, suv, layer, mip_lock, mip, ddx_uv, ddy_uv);
        float4 nr = em_sample_arr(pbrNrmRh,    anisoSamp, suv, layer, mip_lock, mip, ddx_uv, ddy_uv);

        float3 tint = max(float3(u.ov.tint_r, u.ov.tint_g, u.ov.tint_b), float3(0.0f));
        float3 n_ts = pbr_unpack_nrm(nr.rg);
        n_ts = em_safe_norm(float3(n_ts.xy * u.ov.normal_str, max(n_ts.z, 1e-3f)),
                            float3(0.0f, 0.0f, 1.0f));
        float  rough = nr.b + u.ov.rough_bias;
        float  ao    = saturate(mix(1.0f, aa.a, u.ov.ao_str));

        if ((u.flags & ED_MAT_FLAG_USE_DETAIL) != 0u) {
            float4 dn = em_sample_2d(detailNrm, anisoSamp, suv * 4.0f,
                                     mip_lock, min(mip, 9.0f), ddx_uv * 4.0f, ddy_uv * 4.0f);
            float3 d_ts = pbr_unpack_nrm(dn.rg);
            d_ts = em_safe_norm(float3(d_ts.xy * 0.65f, max(d_ts.z, 1e-3f)),
                                float3(0.0f, 0.0f, 1.0f));
            n_ts  = pbr_blend_rnm(n_ts, d_ts);
            rough += (dn.b - 0.5f) * 0.35f;
            ao    *= mix(1.0f, dn.a, 0.5f);
        }

        m.albedo    = max(aa.rgb * tint, float3(0.0f));
        m.normal_ts = n_ts;
        m.roughness = pbr_clamp_rough(rough);
        m.height    = saturate(nr.a);
        m.ao        = saturate(ao);
        m.alpha     = 1.0f;
        m.metallic  = (layer == PBR_MAT_FORGED_METAL) ? 0.92f : 0.0f;
    } else if (u.asset_kind == ED_MAT_KIND_FOLIAGE) {
        uint   layer = min(u.asset_index, uint(FOL_CARD_COUNT - 1u));
        float  mip   = clamp(u.mip_level, 0.0f, 9.0f);
        float4 aa = em_sample_arr(folAlbedoA, anisoSamp, uv, layer, mip_lock, mip, ddx_uv, ddy_uv);
        float4 nr = em_sample_arr(folNrmRt,   anisoSamp, uv, layer, mip_lock, mip, ddx_uv, ddy_uv);
        m.albedo       = max(aa.rgb, float3(0.0f));
        m.alpha        = saturate(aa.a);
        m.normal_ts    = pbr_unpack_nrm(nr.rg);
        m.roughness    = pbr_clamp_rough(nr.b);
        m.height       = saturate(nr.a); /* SSS translucency */
        m.translucency = saturate(nr.a);
        m.ao           = 1.0f;
        m.f0_diel      = 0.028f;
    } else if (u.asset_kind == ED_MAT_KIND_DETAIL_NRM) {
        float  mip = clamp(u.mip_level, 0.0f, 9.0f);
        float4 dn  = em_sample_2d(detailNrm, anisoSamp, uv, mip_lock, mip, ddx_uv, ddy_uv);
        m.albedo    = float3(0.42f, 0.44f, 0.47f);
        m.normal_ts = pbr_unpack_nrm(dn.rg);
        m.roughness = pbr_clamp_rough(dn.b);
        m.height    = saturate(dn.b);
        m.ao        = saturate(dn.a);
        m.alpha     = 1.0f;
    } else if (u.asset_kind == ED_MAT_KIND_BRDF_LUT) {
        float2 luv = fract(uv);
        float2 rg  = brdfLut.sample(clampSamp, luv, level(0.0f)).rg;
        m.albedo    = pbr_srgb_to_linear(float3(saturate(rg.x), saturate(rg.y), 0.0f));
        m.roughness = saturate(rg.x);
        m.ao        = saturate(rg.y);
        m.height    = saturate(rg.x + rg.y);
        m.alpha     = 1.0f;
    }
    return m;
}

/* Converts a non-Lit inspection channel to linear space for RGBA8Unorm_sRGB RT. */
static inline float3 em_eval_channel(uint ch, thread const EmMatData &m, float3 bg_lin, bool use_alpha) {
    switch (ch) {
        case ED_MAT_CH_ALBEDO: {
            float3 c = saturate(m.albedo);
            return use_alpha ? mix(bg_lin, c, m.alpha) : c;
        }
        case ED_MAT_CH_NORMAL:
            return pbr_srgb_to_linear(m.normal_ts * 0.5f + 0.5f);
        case ED_MAT_CH_ROUGHNESS:
            return pbr_srgb_to_linear(float3(saturate(m.roughness)));
        case ED_MAT_CH_HEIGHT:
            return pbr_srgb_to_linear(float3(saturate(m.height)));
        case ED_MAT_CH_AO:
            return pbr_srgb_to_linear(float3(saturate(m.ao)));
        case ED_MAT_CH_ALPHA:
            return pbr_srgb_to_linear(float3(saturate(m.alpha)));
        default:
            return saturate(m.albedo);
    }
}

/* ============================================================================
 * 5. Cubemap 2D Projections (Equirectangular & 4x3 Horizontal Cross)
 * ============================================================================ */

static inline bool em_cube_cross_dir(float2 uv, thread float3 &out_dir) {
    /* Fit a 4x3 cross centered inside the square [0,1]^2 */
    float2 q = float2(uv.x * 4.0f, (uv.y - 0.125f) * 4.0f);
    if (q.y < 0.0f || q.y >= 3.0f) return false;
    int cx = int(floor(q.x));
    int cy = int(floor(q.y));
    float2 f = fract(q) * 2.0f - 1.0f; /* [-1, 1] */
    if (cy == 1) {
        if (cx == 0) { out_dir = normalize(float3(-1.0f, -f.y,  f.x)); return true; } /* -X */
        if (cx == 1) { out_dir = normalize(float3( f.x,  -f.y,  1.0f)); return true; } /* +Z */
        if (cx == 2) { out_dir = normalize(float3( 1.0f, -f.y, -f.x)); return true; } /* +X */
        if (cx == 3) { out_dir = normalize(float3(-f.x,  -f.y, -1.0f)); return true; } /* -Z */
    } else if (cx == 1) {
        if (cy == 0) { out_dir = normalize(float3( f.x,  1.0f,  f.y)); return true; } /* +Y */
        if (cy == 2) { out_dir = normalize(float3( f.x, -1.0f, -f.y)); return true; } /* -Y */
    }
    return false;
}

static inline float3 em_eval_sky_2d(
    constant EdMatPreviewUniforms &u,
    float2 uv,
    texturecube<float> skyIbl,
    sampler clampSamp
) {
    float mip = clamp(u.mip_level, 0.0f, kSkyMaxMip);
    float3 dir = float3(0.0f, 1.0f, 0.0f);
    if ((u.flags & ED_MAT_FLAG_CUBE_CROSS) != 0u) {
        if (!em_cube_cross_dir(uv, dir)) {
            return float3(0.014f, 0.016f, 0.021f);
        }
    } else {
        float phi   = (uv.x + u.pan_u) * kPbrTwoPi - kPbrPi;
        float theta = clamp(uv.y, 0.0f, 1.0f) * kPbrPi;
        float st    = sin(theta);
        dir = float3(st * sin(phi), cos(theta), st * cos(phi));
    }
    float3 hdr = skyIbl.sample(clampSamp, dir, level(mip)).rgb * u.ibl_intensity;
    if (u.channel == ED_MAT_CH_ALPHA) {
        return pbr_srgb_to_linear(float3(1.0f));
    }
    if (u.channel == ED_MAT_CH_ROUGHNESS || u.channel == ED_MAT_CH_HEIGHT || u.channel == ED_MAT_CH_AO) {
        float luma = dot(hdr, float3(0.2126f, 0.7152f, 0.0722f));
        return em_agx_tonemap(float3(luma) * u.exposure);
    }
    return em_agx_tonemap(hdr * u.exposure);
}

/* ============================================================================
 * 6. 3D Analytic & Raymarched Shader-Ball Shapes (Object Space)
 * ============================================================================ */

static inline float em_sd_round_box(float3 p, float3 b, float r) {
    float3 q = abs(p) - b;
    return length(max(q, float3(0.0f))) + min(max(q.x, max(q.y, q.z)), 0.0f) - r;
}

static inline float em_sd_round_cyl(float3 p, float ra, float rb, float h) {
    float2 d = float2(length(p.xz) - ra + rb, abs(p.y) - h);
    return min(max(d.x, d.y), 0.0f) + length(max(d, float2(0.0f))) - rb;
}

static inline float em_eval_sdf(float3 p, uint shape) {
    if (shape == ED_MAT_SHAPE_CUBE) {
        return em_sd_round_box(p, float3(0.56f), 0.11f);
    }
    return em_sd_round_cyl(p, 0.68f, 0.09f, 0.52f);
}

static inline float3 em_sdf_normal(float3 p, uint shape) {
    const float e = 0.0012f;
    const float2 k = float2(1.0f, -1.0f);
    return em_safe_norm(
        k.xyy * em_eval_sdf(p + k.xyy * e, shape) +
        k.yyx * em_eval_sdf(p + k.yyx * e, shape) +
        k.yxy * em_eval_sdf(p + k.yxy * e, shape) +
        k.xxx * em_eval_sdf(p + k.xxx * e, shape),
        float3(0.0f, 1.0f, 0.0f)
    );
}

struct EmHit {
    bool   hit;
    float  t;
    float  cov;        /* smooth silhouette AA coverage [0, 1] */
    float  uv_density; /* UV units per object-space meter      */
    float3 p_obj;
    float3 n_obj;
    float3 t_obj;      /* +du tangent in object space          */
    float3 b_obj;      /* +dv bitangent in object space        */
    float2 uv;
};

static inline void em_ortho_tb(float3 n, float3 t_hint, float3 b_hint,
                               thread float3 &out_t, thread float3 &out_b) {
    float3 t = t_hint - n * dot(n, t_hint);
    if (dot(t, t) < 1e-6f) {
        float3 alt = abs(n.y) < 0.9f ? float3(0.0f, 1.0f, 0.0f) : float3(1.0f, 0.0f, 0.0f);
        t = cross(alt, n);
    }
    t = normalize(t);
    float3 b = b_hint - n * dot(n, b_hint) - t * dot(t, b_hint);
    if (dot(b, b) < 1e-6f) {
        b = cross(n, t);
    }
    out_t = t;
    out_b = normalize(b);
}

static inline EmHit em_trace_shape(
    float3 ro,
    float3 rd,
    uint   shape,
    float  px_rad,
    float  uv_scale
) {
    EmHit h;
    h.hit        = false;
    h.t          = 1e9f;
    h.cov        = 0.0f;
    h.uv_density = uv_scale;
    h.p_obj      = float3(0.0f);
    h.n_obj      = float3(0.0f, 0.0f, 1.0f);
    h.t_obj      = float3(1.0f, 0.0f, 0.0f);
    h.b_obj      = float3(0.0f, -1.0f, 0.0f);
    h.uv         = float2(0.5f);

    if (shape == ED_MAT_SHAPE_SPHERE) {
        const float R = 0.90f;
        float b   = dot(ro, rd);
        float c   = dot(ro, ro) - R * R;
        float d2  = b * b - c;
        if (d2 <= 0.0f) return h;
        float sd  = sqrt(d2);
        float t   = -b - sd;
        if (t <= 0.01f) return h;
        /* Analytic silhouette AA from ray impact parameter */
        float r_perp = sqrt(max(dot(ro, ro) - b * b, 0.0f));
        float px_w   = max(px_rad * t, 1e-4f);
        h.cov = saturate((R - r_perp) / px_w);
        h.hit = true;
        h.t   = t;
        h.p_obj = ro + rd * t;
        float3 n = h.p_obj * (1.0f / R);
        h.n_obj = n;
        float u_s = atan2(n.x, n.z) * (1.0f / kPbrTwoPi) + 0.5f;
        float v_s = 0.5f - asin(clamp(n.y, -0.9999f, 0.9999f)) * kInvPi;
        /* 2:1 aspect gives square texels around the equator */
        h.uv = float2(u_s * 2.0f, v_s) * uv_scale;
        h.uv_density = (1.0f / (kPbrPi * R)) * uv_scale;
        float3 th = em_safe_norm(float3(n.z, 0.0f, -n.x), float3(1.0f, 0.0f, 0.0f));
        float3 bh = cross(th, n); /* points toward -Y (+dv) */
        em_ortho_tb(n, th, bh, h.t_obj, h.b_obj);
        return h;
    }

    if (shape == ED_MAT_SHAPE_PLANE) {
        if (abs(rd.z) < 1e-5f) return h;
        float t = -ro.z / rd.z;
        if (t <= 0.01f) return h;
        float3 p = ro + rd * t;
        const float half_s = 0.86f;
        const float rad    = 0.05f;
        float2 q  = abs(p.xy) - float2(half_s - rad);
        float  sd = length(max(q, float2(0.0f))) + min(max(q.x, q.y), 0.0f) - rad;
        float  px_w = max(px_rad * t / max(abs(rd.z), 0.25f), 1e-4f);
        if (sd >= 0.0f) return h;
        h.hit   = true;
        h.t     = t;
        h.cov   = saturate(-sd / px_w);
        h.p_obj = p;
        float sgn = rd.z < 0.0f ? 1.0f : -1.0f;
        h.n_obj = float3(0.0f, 0.0f, sgn);
        h.t_obj = float3(1.0f, 0.0f, 0.0f);
        h.b_obj = float3(0.0f, -1.0f, 0.0f);
        float inv_span = 1.0f / (2.0f * half_s);
        h.uv = float2(p.x * inv_span + 0.5f, 0.5f - p.y * inv_span) * uv_scale;
        h.uv_density = inv_span * uv_scale;
        return h;
    }

    /* Raymarched SDF: Beveled Cube or Beveled Cylinder */
    const float bound_r = (shape == ED_MAT_SHAPE_CUBE) ? 1.22f : 1.05f;
    float b  = dot(ro, rd);
    float c  = dot(ro, ro) - bound_r * bound_r;
    float d2 = b * b - c;
    if (d2 <= 0.0f) return h;
    float sd_b = sqrt(d2);
    float t0   = max(-b - sd_b, 0.01f);
    float t1   = -b + sd_b;
    if (t1 <= t0) return h;

    float t = t0;
    bool  found = false;
    for (int i = 0; i < 56; ++i) {
        float3 p = ro + rd * t;
        float  d = em_eval_sdf(p, shape);
        float  eps = max(0.0006f * t, 0.0004f);
        if (d < eps) {
            t += d;
            found = true;
            break;
        }
        t += d;
        if (t > t1) break;
    }
    if (!found) return h;

    float3 p = ro + rd * t;
    float3 n = em_sdf_normal(p, shape);
    h.hit   = true;
    h.t     = t;
    h.p_obj = p;
    h.n_obj = n;
    /* Grazing-angle silhouette softening (subtle, crisp) */
    float ndv = saturate(dot(n, -rd));
    h.cov = smoothstep(0.0f, 0.08f, ndv + 0.02f);

    if (shape == ED_MAT_SHAPE_CUBE) {
        float3 an = abs(n);
        const float inv_s = 1.0f / 1.34f;
        float3 th, bh;
        if (an.x >= an.y && an.x >= an.z) {
            float sx = n.x >= 0.0f ? 1.0f : -1.0f;
            h.uv = float2(-p.z * sx * inv_s + 0.5f, 0.5f - p.y * inv_s) * uv_scale;
            th = float3(0.0f, 0.0f, -sx);
            bh = float3(0.0f, -1.0f, 0.0f);
        } else if (an.y >= an.z) {
            float sy = n.y >= 0.0f ? 1.0f : -1.0f;
            h.uv = float2(p.x * inv_s + 0.5f, p.z * sy * inv_s + 0.5f) * uv_scale;
            th = float3(1.0f, 0.0f, 0.0f);
            bh = float3(0.0f, 0.0f, sy);
        } else {
            float sz = n.z >= 0.0f ? 1.0f : -1.0f;
            h.uv = float2(p.x * sz * inv_s + 0.5f, 0.5f - p.y * inv_s) * uv_scale;
            th = float3(sz, 0.0f, 0.0f);
            bh = float3(0.0f, -1.0f, 0.0f);
        }
        h.uv_density = inv_s * uv_scale;
        em_ortho_tb(n, th, bh, h.t_obj, h.b_obj);
    } else {
        /* Beveled Cylinder: planar caps, wrapped side */
        if (abs(n.y) > 0.72f) {
            float sy = n.y >= 0.0f ? 1.0f : -1.0f;
            const float inv_d = 1.0f / 1.36f;
            h.uv = float2(p.x * inv_d + 0.5f, p.z * sy * inv_d + 0.5f) * uv_scale;
            h.uv_density = inv_d * uv_scale;
            em_ortho_tb(n, float3(1.0f, 0.0f, 0.0f), float3(0.0f, 0.0f, sy), h.t_obj, h.b_obj);
        } else {
            float u_c = atan2(p.x, p.z) * (1.0f / kPbrTwoPi) + 0.5f;
            float v_c = 0.5f - p.y * (1.0f / 1.22f);
            h.uv = float2(u_c * 3.0f, v_c) * uv_scale;
            h.uv_density = (1.0f / 1.22f) * uv_scale;
            float3 th = em_safe_norm(float3(p.z, 0.0f, -p.x), float3(1.0f, 0.0f, 0.0f));
            em_ortho_tb(n, th, float3(0.0f, -1.0f, 0.0f), h.t_obj, h.b_obj);
        }
    }
    return h;
}

/* ============================================================================
 * 7. Fragment Stage (2D Tile Inspector + 3D Shader-Ball)
 * ============================================================================ */

fragment float4 ed_mat_preview_fs(
    EdMatVsOut                    in          [[stage_in]],
    constant EdMatPreviewUniforms &u          [[buffer(0)]],
    texture2d_array<float>        pbrAlbedoAo [[texture(0)]],
    texture2d_array<float>        pbrNrmRh    [[texture(1)]],
    texture2d_array<float>        folAlbedoA  [[texture(2)]],
    texture2d_array<float>        folNrmRt    [[texture(3)]],
    texture2d<float>              detailNrm   [[texture(4)]],
    texture2d<float>              brdfLut     [[texture(5)]],
    texturecube<float>            skyIbl      [[texture(6)]],
    sampler                       anisoSamp   [[sampler(0)]],
    sampler                       clampSamp   [[sampler(1)]]
) {
    float  res       = float(max(u.resolution, 1u));
    float2 px        = in.uv * res;
    bool   mip_lock  = (u.flags & ED_MAT_FLAG_MIP_LOCK) != 0u;
    bool   is_fol    = (u.asset_kind == ED_MAT_KIND_FOLIAGE);
    bool   use_chk   = (u.flags & ED_MAT_FLAG_CHECKER) != 0u;
    bool   alpha_cut = (u.flags & ED_MAT_FLAG_ALPHA_CUT) != 0u;
    float3 L         = em_sun_dir(u.sun_azim, u.sun_elev);
    float3 sun_e     = em_sun_irradiance(u.sun_elev, u.sun_intensity);
    float3 chk_lin   = use_chk ? em_checker_lin(px, 12.0f) : float3(0.018f, 0.021f, 0.027f);

    /* ---- 2D Tile & Mip Inspector ---- */
    if (u.view_mode == ED_MAT_VIEW_2D) {
        if (u.asset_kind == ED_MAT_KIND_SKY_IBL) {
            return float4(em_eval_sky_2d(u, in.uv, skyIbl, clampSamp), 1.0f);
        }

        uint   tiles = (u.tile_count == 4u) ? 4u : ((u.tile_count == 2u) ? 2u : 1u);
        float  tf    = float(tiles);
        float  us    = (u.asset_kind == ED_MAT_KIND_PBR) ? max(u.ov.uv_scale, 0.0625f) : 1.0f;
        float2 tuv   = (in.uv + float2(u.pan_u, u.pan_v)) * tf;
        float2 uv    = (u.asset_kind == ED_MAT_KIND_BRDF_LUT) ? in.uv : (tuv * us);
        float  du    = (u.asset_kind == ED_MAT_KIND_BRDF_LUT) ? (1.0f / res) : (tf * us / res);
        float2 ddx   = float2(du, 0.0f);
        float2 ddy   = float2(0.0f, du);

        /* Subtle view-angle parallax in 2D Lit mode toward the center of the tile */
        float2 v_xy  = (in.uv - 0.5f) * 0.45f;
        float3 V_ts  = em_safe_norm(float3(-v_xy.x, -v_xy.y, 1.0f), float3(0.0f, 0.0f, 1.0f));
        bool   pom2d = (u.channel == ED_MAT_CH_LIT);

        EmMatData m = em_fetch_material(u, uv, V_ts, pom2d, mip_lock, ddx, ddy,
                                        pbrAlbedoAo, pbrNrmRh, folAlbedoA, folNrmRt,
                                        detailNrm, brdfLut, anisoSamp, clampSamp);
        if (is_fol && alpha_cut) {
            m.alpha = m.alpha >= 0.45f ? 1.0f : 0.0f;
        }

        float3 out_lin;
        if (u.asset_kind == ED_MAT_KIND_BRDF_LUT && u.channel == ED_MAT_CH_LIT) {
            out_lin = m.albedo;
        } else if (u.channel == ED_MAT_CH_LIT) {
            /* Flat screen-aligned quad: T=+X, B=-Y (matches +dv downward), N=+Z */
            float3 N = em_safe_norm(float3(m.normal_ts.x, -m.normal_ts.y, m.normal_ts.z),
                                    float3(0.0f, 0.0f, 1.0f));
            float3 V = float3(0.0f, 0.0f, 1.0f);
            float3 hdr = em_shade_pbr(m, N, V, L, sun_e, u.ibl_intensity,
                                      skyIbl, brdfLut, clampSamp);
            float3 lit = em_agx_tonemap(hdr * u.exposure);
            out_lin = is_fol ? mix(chk_lin, lit, m.alpha) : lit;
        } else {
            out_lin = em_eval_channel(u.channel, m, chk_lin, is_fol);
        }

        /* Optional 1 px seam-grid overlay to inspect tile boundaries */
        if ((u.flags & ED_MAT_FLAG_SEAM_GRID) != 0u && u.asset_kind != ED_MAT_KIND_BRDF_LUT) {
            float2 f = fract(tuv);
            float2 edge = min(f, 1.0f - f) * (res / tf);
            if (min(edge.x, edge.y) < 0.85f) {
                float3 grid_col = pbr_srgb_to_linear(float3(0.94f, 0.70f, 0.30f)); /* ED_COL_GOLD */
                out_lin = mix(out_lin, grid_col, 0.65f);
            }
        }
        return float4(out_lin, 1.0f);
    }

    /* ---- 3D Rotating Shader-Ball ---- */
    float2 ndc = float2(in.uv.x * 2.0f - 1.0f, 1.0f - in.uv.y * 2.0f);
    const float tan_hfov = 0.383864f; /* ~42 deg vertical FOV */
    float  px_rad = (2.0f * tan_hfov) / res;

    float  cp = cos(u.pitch);
    float  sp = sin(u.pitch);
    float  dist = clamp(u.cam_dist, 1.45f, 6.0f);
    float3 ro_w = float3(0.0f, sp * dist, cp * dist);
    float3 cam_f = em_safe_norm(-ro_w, float3(0.0f, 0.0f, -1.0f));
    float3 cam_r = em_safe_norm(cross(cam_f, float3(0.0f, 1.0f, 0.0f)), float3(1.0f, 0.0f, 0.0f));
    float3 cam_u = cross(cam_r, cam_f);
    float3 rd_w  = normalize(cam_f + (cam_r * ndc.x + cam_u * ndc.y) * tan_hfov);

    /* Studio backdrop: obsidian-slate radial gradient or blurred skyIbl */
    float  r2 = dot(ndc, ndc);
    float3 bg_studio = mix(float3(0.042f, 0.047f, 0.058f),
                           float3(0.011f, 0.013f, 0.017f),
                           saturate(r2 * 0.62f));
    /* Subtle warm horizon glow aligned with sun direction */
    float  sun_glow = powr(saturate(dot(rd_w, L)), 12.0f);
    bg_studio += float3(0.08f, 0.05f, 0.022f) * sun_glow * saturate(u.sun_intensity);

    float3 bg_lin = bg_studio;
    if (u.asset_kind == ED_MAT_KIND_SKY_IBL) {
        float bg_mip = mip_lock ? clamp(u.mip_level, 0.0f, kSkyMaxMip) : 1.5f;
        float3 sky_hdr = skyIbl.sample(clampSamp, rd_w, level(bg_mip)).rgb * u.ibl_intensity;
        bg_lin = em_agx_tonemap(sky_hdr * u.exposure);
    } else if ((u.flags & ED_MAT_FLAG_SKY_BG) != 0u) {
        float3 sky_hdr = skyIbl.sample(clampSamp, rd_w, level(3.8f)).rgb * (u.ibl_intensity * 0.55f);
        bg_lin = mix(bg_studio, em_agx_tonemap(sky_hdr * u.exposure), 0.78f);
    }

    /* Transform ray into rotating object space (rotY(-yaw)) */
    float  cy = cos(u.yaw);
    float  sy = sin(u.yaw);
    float3 ro_o = em_rot_y(ro_w, cy, -sy);
    float3 rd_o = em_rot_y(rd_w, cy, -sy);

    float uv_scale = (u.asset_kind == ED_MAT_KIND_PBR) ? max(u.ov.uv_scale, 0.0625f) : 1.0f;
    EmHit h = em_trace_shape(ro_o, rd_o, u.shape, px_rad, uv_scale);
    if (!h.hit) {
        return float4(bg_lin, 1.0f);
    }

    /* Rotate TBN back to world space (rotY(+yaw)) */
    float3 N_g = em_safe_norm(em_rot_y(h.n_obj, cy, sy), float3(0.0f, 1.0f, 0.0f));
    float3 T_w = em_safe_norm(em_rot_y(h.t_obj, cy, sy), float3(1.0f, 0.0f, 0.0f));
    float3 B_w = em_safe_norm(em_rot_y(h.b_obj, cy, sy), float3(0.0f, -1.0f, 0.0f));
    float3 V_w = -rd_w;

    /* Special case: skyIbl probe ball */
    if (u.asset_kind == ED_MAT_KIND_SKY_IBL) {
        float probe_r = mip_lock ? (clamp(u.mip_level, 0.0f, kSkyMaxMip) / kSkyMaxMip) : 0.04f;
        float3 R = reflect(-V_w, N_g);
        float3 hdr = skyIbl.sample(clampSamp, R, level(probe_r * kSkyMaxMip)).rgb * u.ibl_intensity;
        float  fres = 0.92f + 0.08f * em_pow5(saturate(1.0f - max(dot(N_g, V_w), 0.0f)));
        float3 col = em_agx_tonemap(hdr * fres * u.exposure);
        return float4(mix(bg_lin, col, h.cov), 1.0f);
    }

    /* Analytic tangent-plane UV differentials (true 16x aniso, zero atan2 seam) */
    float  px_w    = px_rad * h.t;
    float  inv_ndv = 1.0f / max(abs(dot(N_g, V_w)), 0.22f);
    float  scale_d = px_w * h.uv_density * inv_ndv;
    float2 ddx_uv  = float2(dot(cam_r, T_w), dot(cam_r, B_w)) * scale_d;
    float2 ddy_uv  = float2(dot(cam_u, T_w), dot(cam_u, B_w)) * scale_d;

    float3 V_ts = em_safe_norm(float3(dot(V_w, T_w), dot(V_w, B_w), dot(V_w, N_g)),
                               float3(0.0f, 0.0f, 1.0f));

    EmMatData m = em_fetch_material(u, h.uv, V_ts, true, mip_lock, ddx_uv, ddy_uv,
                                    pbrAlbedoAo, pbrNrmRh, folAlbedoA, folNrmRt,
                                    detailNrm, brdfLut, anisoSamp, clampSamp);

    float surf_alpha = 1.0f;
    if (is_fol && (u.channel == ED_MAT_CH_LIT || u.channel == ED_MAT_CH_ALBEDO)) {
        surf_alpha = alpha_cut ? (m.alpha >= 0.45f ? 1.0f : 0.0f) : m.alpha;
    }

    float3 surf_lin;
    if (u.asset_kind == ED_MAT_KIND_BRDF_LUT && u.channel == ED_MAT_CH_LIT) {
        surf_lin = m.albedo;
    } else if (u.channel == ED_MAT_CH_LIT) {
        float3 N_w = em_safe_norm(T_w * m.normal_ts.x + B_w * m.normal_ts.y + N_g * m.normal_ts.z, N_g);
        /* Prevent extreme normal_str from bending N behind the viewer */
        if (dot(N_w, V_w) < 0.0f) {
            N_w = em_safe_norm(N_w - V_w * (dot(N_w, V_w) - 0.02f), N_g);
        }
        float3 hdr = em_shade_pbr(m, N_w, V_w, L, sun_e, u.ibl_intensity,
                                  skyIbl, brdfLut, clampSamp);
        surf_lin = em_agx_tonemap(hdr * u.exposure);
    } else {
        surf_lin = em_eval_channel(u.channel, m, bg_lin, false);
    }

    float3 under = (is_fol && use_chk && u.shape == ED_MAT_SHAPE_PLANE) ? chk_lin : bg_lin;
    float3 card  = mix(under, surf_lin, surf_alpha);
    return float4(mix(bg_lin, card, h.cov), 1.0f);
}
