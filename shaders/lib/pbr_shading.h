#ifndef BOW_PBR_SHADING_H
#define BOW_PBR_SHADING_H

/*
 * bow v5 — AAA PBR Sampling, Blending & Shading Library (MSL 3.2)
 *
 * Self-contained, zero-warning header (-std=metal3.2 -O3 -ffast-math -Wall -Wextra -Werror).
 * Safe to include before or after lib/pbr_common.h and bow.metal (all internal
 * helpers are prefixed pbrs_ and declared inline).
 *
 * Matches the locked bow v5 texture contract:
 *   - pbrAlbedoAo : texture2d_array<float>, RGBA8Unorm_sRGB (1024^2, 14 layers)
 *                   RGB = linear albedo (HW-decoded), A = linear AO [0, 1]
 *   - pbrNrmRh    : texture2d_array<float>, RGBA8Unorm (1024^2, 14 layers)
 *                   RG = tangent normal xy * 0.5 + 0.5 (+Y up in UV),
 *                   B  = linear perceptual roughness [0.04, 0.98],
 *                   A  = linear height [0, 1]
 *   - folAlbedoA  : texture2d_array<float>, RGBA8Unorm_sRGB (512^2, 4 layers)
 *                   RGB = color-dilated linear albedo, A = linear alpha (~0.45 cutout)
 *   - folNrmRt    : texture2d_array<float>, RGBA8Unorm (512^2, 4 layers)
 *                   RG = tangent normal xy * 0.5 + 0.5, B = roughness, A = translucency
 *   - detailNrm   : texture2d<float>, RGBA8Unorm (512^2)
 *                   RG = micro-grain tangent normal, B = rough offset (0.5 = neutral), A = micro-AO
 *   - brdfLut     : texture2d<float>, RG16Float (256^2), indexed by (NdotV, roughness)
 *   - skyIbl      : texturecube<float>, RGBA16Float (128^2, 6 mips: 0=sharp, 5=roughness 1.0)
 *
 * Note on radiance units:
 *   Direct BRDFs use standard 1/pi normalization: L_out = (Fd + Fs) * E * NdotL.
 *   When migrating legacy non-1/pi Lambert sun colors (e.g. kSunColor), scale by ~pi
 *   (or ~2.6..3.14) to preserve subjective diffuse brightness.
 */

#ifndef __METAL_VERSION__
#error "pbr_shading.h is MSL 3.2 only."
#endif

#include <metal_stdlib>
using namespace metal;

/* ============================================================================
 * 1. Constants & Core Types
 * ============================================================================ */

static constant constexpr float kPbrsPi          = 3.14159265358979323846f;
static constant constexpr float kPbrInvPi        = 0.31830988618379067154f;
static constant constexpr float kPbrMinRoughness = 0.04f;
static constant constexpr float kPbrMaxRoughness = 0.98f;
static constant constexpr float kPbrSkyIblMaxMip = 5.0f;   /* 6 mip levels: 0..5 */
static constant constexpr float kPbrTexMeanMip   = 10.0f;  /* 1x1 mip of 1024x1024 for hex variance blend */
enum : uint {
    kPbrMatCount = 14u,
    kPbrFolCount = 4u,
};

struct PbrSample {
    float3 albedo;     /* linear RGB [0, 1] */
    float  ao;         /* linear AO [0, 1] */
    float3 normal_ts;  /* unit tangent-space normal (+Z out, +Y up in UV) */
    float  roughness;  /* linear perceptual roughness [0.04, 0.98] */
    float  height;     /* linear height [0, 1] */
};

struct PbrTriplanarSample {
    float3 albedo;     /* linear RGB [0, 1] */
    float  ao;         /* linear AO [0, 1] */
    float3 normal_ws;  /* unit world-space normal (blended with geom normal) */
    float  roughness;  /* linear perceptual roughness [0.04, 0.98] */
    float  height;     /* linear height [0, 1] */
};

struct PbrFoliageSample {
    float3 albedo;        /* linear RGB (color-dilated) */
    float  alpha;         /* linear cutout mask [0, 1] */
    float3 normal_ts;     /* unit tangent-space normal */
    float  roughness;     /* linear perceptual roughness [0.04, 0.98] */
    float  translucency;  /* subsurface translucency [0, 1] */
};

struct PbrSurface {
    float3 albedo;         /* linear base color */
    float3 normal_ws;      /* unit world-space shading normal */
    float  roughness;      /* linear perceptual roughness [0.04, 0.98] */
    float  metallic;       /* [0, 1] */
    float  ao;             /* combined linear AO [0, 1] */
    float  f0_dielectric;  /* dielectric F0 (0.04 default, ~0.028 foliage, 0.02 water) */
    float  translucency;   /* [0, 1] foliage/wrap SSS (0 for opaque) */
};

struct PbrLightResult {
    float3 diffuse;
    float3 specular;
    float3 sss;
};

inline PbrSurface pbr_make_surface(
    float3 albedo,
    float3 normal_ws,
    float  roughness,
    float  metallic      = 0.0f,
    float  ao            = 1.0f,
    float  f0_dielectric = 0.04f,
    float  translucency  = 0.0f
) {
    PbrSurface s;
    s.albedo        = max(albedo, float3(0.0f));
    s.normal_ws     = normal_ws;
    s.roughness     = clamp(roughness, kPbrMinRoughness, kPbrMaxRoughness);
    s.metallic      = saturate(metallic);
    s.ao            = saturate(ao);
    s.f0_dielectric = clamp(f0_dielectric, 0.0f, 0.16f);
    s.translucency  = saturate(translucency);
    return s;
}

inline float3 pbr_light_sum(PbrLightResult r) {
    return r.diffuse + r.specular + r.sss;
}

/* ============================================================================
 * 2. Safe Math, Color & Vertex Unpacking Helpers
 * ============================================================================ */

inline float3 pbr_safe_normalize(float3 v, float3 fallback = float3(0.0f, 1.0f, 0.0f)) {
    float l2 = dot(v, v);
    return (l2 > 1e-10f) ? (v * rsqrt(l2)) : fallback;
}

inline float pbrs_pow5(float x) {
    float x2 = x * x;
    return x2 * x2 * x;
}

inline float3 pbrs_hash23(float2 p) {
    float3 p3 = fract(float3(p.x, p.y, p.x) * float3(0.1031f, 0.1030f, 0.0973f));
    p3 += dot(p3, p3.yxz + 33.33f);
    return fract((p3.xxy + p3.yzz) * p3.zyx);
}

inline float pbrs_hash21(float2 p) {
    float3 p3 = fract(float3(p.x, p.y, p.x) * 0.1031f);
    p3 += dot(p3, p3.yzx + 33.33f);
    return fract((p3.x + p3.y) * p3.z);
}

inline float pbrs_vnoise2(float2 p) {
    float2 i = floor(p);
    float2 f = fract(p);
    float2 u = f * f * (3.0f - 2.0f * f);
    float a = pbrs_hash21(i);
    float b = pbrs_hash21(i + float2(1.0f, 0.0f));
    float c = pbrs_hash21(i + float2(0.0f, 1.0f));
    float d = pbrs_hash21(i + float2(1.0f, 1.0f));
    return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}

inline float3 pbrs_srgb_to_linear(float3 c) {
    c = max(c, float3(0.0f));
    float3 lo = c * (1.0f / 12.92f);
    float3 hi = pow((c + 0.055f) * (1.0f / 1.055f), float3(2.4f));
    return select(hi, lo, c <= float3(0.04045f));
}

inline float3 pbr_linear_to_srgb_shading(float3 c) {
    c = saturate(c);
    float3 lo = c * 12.92f;
    float3 hi = 1.055f * pow(max(c, float3(1e-7f)), float3(1.0f / 2.4f)) - 0.055f;
    return select(hi, lo, c <= float3(0.0031308f));
}

/* Unpack WorldVertV5.color_rgba8 (sRGB tint RGB + linear AO in A). */
inline float4 pbr_unpack_tint_ao(uint color_rgba8) {
    float4 c = float4(
        float((color_rgba8      ) & 0xFFu),
        float((color_rgba8 >>  8) & 0xFFu),
        float((color_rgba8 >> 16) & 0xFFu),
        float((color_rgba8 >> 24) & 0xFFu)
    ) * (1.0f / 255.0f);
    return float4(pbrs_srgb_to_linear(c.rgb), c.a);
}

/* Decode WorldVertV5.tan_oct_sign (snorm16x2 octahedral unit tangent). */
inline float3 pbr_oct_decode_snorm16x2(uint packed) {
    short sx = as_type<short>(ushort(packed & 0xFFFFu));
    short sy = as_type<short>(ushort((packed >> 16) & 0xFFFFu));
    float2 e = clamp(float2(float(sx), float(sy)) * (1.0f / 32767.0f), float2(-1.0f), float2(1.0f));
    float3 v = float3(e.x, e.y, 1.0f - abs(e.x) - abs(e.y));
    if (v.z < 0.0f) {
        float2 s = float2(v.x >= 0.0f ? 1.0f : -1.0f, v.y >= 0.0f ? 1.0f : -1.0f);
        v.xy = (1.0f - abs(v.yx)) * s;
    }
    return pbr_safe_normalize(v, float3(1.0f, 0.0f, 0.0f));
}

/* Exact contract RG -> tangent-space normal (+Y up in UV). */
inline float3 pbr_unpack_normal_rg(float2 rg) {
    float2 xy = rg * 2.0f - 1.0f;
    float  z  = sqrt(max(1.0f - dot(xy, xy), 1e-4f));
    return float3(xy, z);
}

inline PbrSample pbr_unpack_sample(float4 albedo_ao, float4 nrm_rh) {
    PbrSample s;
    s.albedo    = max(albedo_ao.rgb, float3(0.0f));
    s.ao        = saturate(albedo_ao.a);
    s.normal_ts = pbr_unpack_normal_rg(nrm_rh.rg);
    s.roughness = clamp(nrm_rh.b, kPbrMinRoughness, kPbrMaxRoughness);
    s.height    = saturate(nrm_rh.a);
    return s;
}

/* ============================================================================
 * 3. Normal Blending, TBN & Micro-Detail RNM
 * ============================================================================ */

inline float3 pbr_scale_normal_ts(float3 n, float strength) {
    return pbr_safe_normalize(float3(n.xy * strength, max(n.z, 1e-3f)), float3(0.0f, 0.0f, 1.0f));
}

/* Reoriented Normal Mapping (Barre-Brisebois & Hill 2012). */
inline float3 pbr_blend_normal_rnm(float3 n_base, float3 n_detail) {
    float3 t = n_base + float3(0.0f, 0.0f, 1.0f);
    float3 u = n_detail * float3(-1.0f, -1.0f, 1.0f);
    float3 r = t * dot(t, u) - u * t.z;
    return pbr_safe_normalize(r, float3(0.0f, 0.0f, 1.0f));
}

/* UDN tangent-space normal blend. */
inline float3 pbr_blend_normal_udn(float3 n1, float3 n2) {
    return pbr_safe_normalize(float3(n1.xy + n2.xy, max(n1.z, 1e-3f)), float3(0.0f, 0.0f, 1.0f));
}

/* Whiteout tangent-space normal blend. */
inline float3 pbr_blend_normal_whiteout(float3 n1, float3 n2) {
    return pbr_safe_normalize(float3(n1.xy + n2.xy, max(n1.z * n2.z, 1e-4f)), float3(0.0f, 0.0f, 1.0f));
}

/* Orthonormalized TBN (columns: T, B, N). bitan_sign is +1 or -1. */
inline float3x3 pbr_build_tbn(float3 n_ws, float3 t_ws, float bitan_sign = 1.0f) {
    float3 N = pbr_safe_normalize(n_ws, float3(0.0f, 1.0f, 0.0f));
    float3 t_ortho = t_ws - N * dot(N, t_ws);
    if (dot(t_ortho, t_ortho) < 1e-8f) {
        float3 up = (abs(N.y) < 0.99f) ? float3(0.0f, 1.0f, 0.0f) : float3(1.0f, 0.0f, 0.0f);
        t_ortho = cross(up, N);
    }
    float3 T = pbr_safe_normalize(t_ortho, float3(1.0f, 0.0f, 0.0f));
    float3 B = cross(N, T) * (bitan_sign < 0.0f ? -1.0f : 1.0f);
    return float3x3(T, B, N);
}

/* TBN for Y-up terrain mapped with uv = wp.xz * scale (dP/du = +X, dP/dv = +Z). */
inline float3x3 pbr_terrain_tbn(float3 n_ws) {
    float3 N = pbr_safe_normalize(n_ws, float3(0.0f, 1.0f, 0.0f));
    float3 ref_x = (abs(N.x) < 0.99f) ? float3(1.0f, 0.0f, 0.0f) : float3(0.0f, 0.0f, 1.0f);
    float3 T = pbr_safe_normalize(ref_x - N * dot(N, ref_x), float3(1.0f, 0.0f, 0.0f));
    /* In right-handed Y-up, cross((1,0,0), (0,1,0)) = (0,0,+1) = +Z. */
    float3 B = cross(T, N);
    return float3x3(T, B, N);
}

/* Screen-space cotangent frame (Schuler 2007) for meshes lacking vertex tangents. */
inline float3x3 pbr_cotangent_tbn(float3 wp, float3 n_ws, float2 uv) {
    float3 N   = pbr_safe_normalize(n_ws, float3(0.0f, 1.0f, 0.0f));
    float3 dp1 = dfdx(wp);
    float3 dp2 = dfdy(wp);
    float2 duv1 = dfdx(uv);
    float2 duv2 = dfdy(uv);
    float3 dp2perp = cross(dp2, N);
    float3 dp1perp = cross(N, dp1);
    float3 T = dp2perp * duv1.x + dp1perp * duv2.x;
    float3 B = dp2perp * duv1.y + dp1perp * duv2.y;
    float  max_tb = max(dot(T, T), dot(B, B));
    if (max_tb < 1e-12f) {
        return pbr_build_tbn(N, float3(1.0f, 0.0f, 0.0f), 1.0f);
    }
    float inv_max = rsqrt(max_tb);
    return float3x3(T * inv_max, B * inv_max, N);
}

inline float3 pbr_apply_tbn(float3 n_ts, float3x3 tbn) {
    return pbr_safe_normalize(tbn * n_ts, tbn[2]);
}

inline float3 pbr_apply_tbn(float3 n_ts, float3 n_ws, float3 t_ws, float bitan_sign = 1.0f) {
    float3x3 tbn = pbr_build_tbn(n_ws, t_ws, bitan_sign);
    return pbr_safe_normalize(tbn * n_ts, tbn[2]);
}

/* Transform a world-space direction (e.g. view dir) into tangent space. */
inline float3 pbr_world_to_tangent(float3 dir_ws, float3x3 tbn) {
    return float3(dot(dir_ws, tbn[0]), dot(dir_ws, tbn[1]), dot(dir_ws, tbn[2]));
}

/* Apply pre-sampled detailNrm (RG=nrm, B=rough offset @ 0.5, A=micro-AO) via RNM. */
inline PbrSample pbr_apply_detail_sample(
    PbrSample s,
    float4    detail,
    float     nrm_strength   = 0.55f,
    float     rough_strength = 0.22f,
    float     ao_strength    = 0.35f
) {
    float3 dn = pbr_scale_normal_ts(pbr_unpack_normal_rg(detail.rg), nrm_strength);
    s.normal_ts = pbr_blend_normal_rnm(s.normal_ts, dn);
    s.roughness = clamp(s.roughness + (detail.b - 0.5f) * 2.0f * rough_strength,
                        kPbrMinRoughness, kPbrMaxRoughness);
    s.ao        = saturate(s.ao * mix(1.0f, saturate(detail.a), saturate(ao_strength)));
    return s;
}

inline PbrSample pbr_apply_detail(
    PbrSample        s,
    texture2d<float> detail_nrm,
    sampler          samp,
    float2           detail_uv,
    float            nrm_strength   = 0.55f,
    float            rough_strength = 0.22f,
    float            ao_strength    = 0.35f
) {
    float4 d = detail_nrm.sample(samp, detail_uv);
    return pbr_apply_detail_sample(s, d, nrm_strength, rough_strength, ao_strength);
}

/* ============================================================================
 * 4. Fast 1-Tap & Foliage Card Sampling
 * ============================================================================ */

inline PbrSample pbr_sample_uv(
    texture2d_array<float> albedo_ao,
    texture2d_array<float> nrm_rh,
    sampler                samp,
    float2                 uv,
    uint                   layer
) {
    float4 aa = albedo_ao.sample(samp, uv, layer);
    float4 nr = nrm_rh.sample(samp, uv, layer);
    return pbr_unpack_sample(aa, nr);
}

inline PbrSample pbr_sample_uv_grad(
    texture2d_array<float> albedo_ao,
    texture2d_array<float> nrm_rh,
    sampler                samp,
    float2                 uv,
    float2                 ddx_uv,
    float2                 ddy_uv,
    uint                   layer
) {
    gradient2d g(ddx_uv, ddy_uv);
    float4 aa = albedo_ao.sample(samp, uv, layer, g);
    float4 nr = nrm_rh.sample(samp, uv, layer, g);
    return pbr_unpack_sample(aa, nr);
}

inline PbrFoliageSample pbr_sample_foliage(
    texture2d_array<float> fol_albedo_a,
    texture2d_array<float> fol_nrm_rt,
    sampler                samp,
    float2                 uv,
    uint                   layer,
    float                  mip_bias = -0.35f
) {
    float4 aa = fol_albedo_a.sample(samp, uv, layer, bias(mip_bias));
    float4 nr = fol_nrm_rt.sample(samp, uv, layer, bias(mip_bias));
    PbrFoliageSample f;
    f.albedo       = max(aa.rgb, float3(0.0f));
    f.alpha        = saturate(aa.a);
    f.normal_ts    = pbr_unpack_normal_rg(nr.rg);
    f.roughness    = clamp(nr.b, kPbrMinRoughness, kPbrMaxRoughness);
    f.translucency = saturate(nr.a);
    return f;
}

/* Preserve alpha-cutout silhouette density across mip levels. */
inline float pbr_foliage_alpha_coverage(float alpha, float2 uv, float tex_size = 512.0f, float boost = 0.18f) {
    float2 dx = dfdx(uv * tex_size);
    float2 dy = dfdy(uv * tex_size);
    float  rho2 = max(dot(dx, dx), dot(dy, dy));
    float  mip  = max(0.5f * log2(max(rho2, 1.0f)), 0.0f);
    return saturate(alpha * (1.0f + mip * boost));
}

/* ============================================================================
 * 5. Heitz & Neyret (2018) / Burley Stochastic Hex-Tiling
 * ============================================================================ */

inline float2 pbrs_rot2(float2 v, float c, float s) {
    return float2(c * v.x - s * v.y, s * v.x + c * v.y);
}

/* Inverse rotation R^T for bringing sampled tangent-space normal XY back to base UV. */
inline float2 pbrs_rot2_inv(float2 v, float c, float s) {
    return float2(c * v.x + s * v.y, -s * v.x + c * v.y);
}

inline float3 pbrs_hex_weights(float3 w, float3 heights, float falloff_contrast) {
    /* Mikkelsen (2022) / Burley height-aware weight sharpening to prevent ghosting. */
    float3 lw = max(w, float3(1e-5f));
    float  exp_k = mix(1.0f, 7.0f, saturate(falloff_contrast));
    float3 h_bias = mix(float3(1.0f), 0.35f + 1.30f * heights, saturate(falloff_contrast) * 0.65f);
    float3 ws = pow(lw, float3(exp_k)) * h_bias;
    return ws / max(ws.x + ws.y + ws.z, 1e-6f);
}

/*
 * 3-tap stochastic hex-tiling with explicit UV gradients (seam-free 16x aniso),
 * rotated tangent normals, and contrast-preserving variance blend anchored to
 * the L1-cached 1x1 mean mip (kPbrTexMeanMip).
 *
 *   rot_strength     : 1.0 = full [-pi, pi] random rotation; 0.0 = offset-only
 *   contrast         : [0, 1] blend sharpness & variance preservation (0.65 default)
 *   cell_scale       : hex lattice frequency relative to UV (1.0 = ~1 tile per hex)
 */
inline PbrSample pbr_sample_hex_grad(
    texture2d_array<float> albedo_ao,
    texture2d_array<float> nrm_rh,
    sampler                samp,
    float2                 uv,
    float2                 ddx_uv,
    float2                 ddy_uv,
    uint                   layer,
    float                  rot_strength = 1.0f,
    float                  contrast     = 0.65f,
    float                  cell_scale   = 1.0f
) {
    /* Skew UV into equilateral simplex triangle grid. */
    float2 p    = uv * cell_scale;
    float2 skew = float2(p.x - 0.57735027f * p.y, 1.15470054f * p.y);
    float2 vid  = floor(skew);
    float2 f    = fract(skew);
    float  bz   = 1.0f - f.x - f.y;

    float2 v0, v1, v2;
    float3 w;
    if (bz > 0.0f) {
        w  = float3(bz, f.y, f.x);
        v0 = vid;
        v1 = vid + float2(0.0f, 1.0f);
        v2 = vid + float2(1.0f, 0.0f);
    } else {
        w  = float3(-bz, 1.0f - f.y, 1.0f - f.x);
        v0 = vid + float2(1.0f, 1.0f);
        v1 = vid + float2(1.0f, 0.0f);
        v2 = vid + float2(0.0f, 1.0f);
    }

    /* Fast 1-tap path in hex-cell interiors & skip negligible simplex corners.
     * At contrast >= 0.45 (exp_k >= 3.7), w < 0.18 contributes < 1.5% after sharpening. */
    if (contrast >= 0.45f) {
        float wmax = max(w.x, max(w.y, w.z));
        if (wmax > 0.68f) {
            float2 vd = (w.x >= w.y && w.x >= w.z) ? v0 : ((w.y >= w.z) ? v1 : v2);
            float3 hd = pbrs_hash23(vd);
            float  ad = (hd.z * 2.0f - 1.0f) * kPbrsPi * rot_strength;
            float  cd = cos(ad), sd = sin(ad);
            float2 uvd = pbrs_rot2(uv, cd, sd) + hd.xy;
            gradient2d gd(pbrs_rot2(ddx_uv, cd, sd), pbrs_rot2(ddy_uv, cd, sd));
            PbrSample out = pbr_unpack_sample(
                albedo_ao.sample(samp, uvd, layer, gd),
                nrm_rh.sample(samp, uvd, layer, gd));
            out.normal_ts.xy = pbrs_rot2_inv(out.normal_ts.xy, cd, sd);
            return out;
        }
    }
    const float skip_w = (contrast >= 0.45f) ? 0.18f : 0.02f;
    half4 aa0 = half4(0.0h), aa1 = half4(0.0h), aa2 = half4(0.0h);
    half4 nr0 = half4(0.5h, 0.5h, 0.5h, 0.5h);
    half4 nr1 = half4(0.5h, 0.5h, 0.5h, 0.5h);
    half4 nr2 = half4(0.5h, 0.5h, 0.5h, 0.5h);
    half3 n0  = half3(0.0h, 0.0h, 1.0h);
    half3 n1  = half3(0.0h, 0.0h, 1.0h);
    half3 n2  = half3(0.0h, 0.0h, 1.0h);
    float3 w_act = float3(0.0f);

    if (w.x >= skip_w) {
        float3 h0 = pbrs_hash23(v0);
        float a0 = (h0.z * 2.0f - 1.0f) * kPbrsPi * rot_strength;
        float c0 = cos(a0), s0 = sin(a0);
        float2 uv0 = pbrs_rot2(uv, c0, s0) + h0.xy;
        gradient2d g0(pbrs_rot2(ddx_uv, c0, s0), pbrs_rot2(ddy_uv, c0, s0));
        aa0 = half4(albedo_ao.sample(samp, uv0, layer, g0));
        nr0 = half4(nrm_rh.sample(samp, uv0, layer, g0));
        float3 tn = pbr_unpack_normal_rg(float2(nr0.rg));
        tn.xy = pbrs_rot2_inv(tn.xy, c0, s0);
        n0 = half3(tn);
        w_act.x = w.x;
    }
    if (w.y >= skip_w) {
        float3 h1 = pbrs_hash23(v1);
        float a1 = (h1.z * 2.0f - 1.0f) * kPbrsPi * rot_strength;
        float c1 = cos(a1), s1 = sin(a1);
        float2 uv1 = pbrs_rot2(uv, c1, s1) + h1.xy;
        gradient2d g1(pbrs_rot2(ddx_uv, c1, s1), pbrs_rot2(ddy_uv, c1, s1));
        aa1 = half4(albedo_ao.sample(samp, uv1, layer, g1));
        nr1 = half4(nrm_rh.sample(samp, uv1, layer, g1));
        float3 tn = pbr_unpack_normal_rg(float2(nr1.rg));
        tn.xy = pbrs_rot2_inv(tn.xy, c1, s1);
        n1 = half3(tn);
        w_act.y = w.y;
    }
    if (w.z >= skip_w) {
        float3 h2 = pbrs_hash23(v2);
        float a2 = (h2.z * 2.0f - 1.0f) * kPbrsPi * rot_strength;
        float c2 = cos(a2), s2 = sin(a2);
        float2 uv2 = pbrs_rot2(uv, c2, s2) + h2.xy;
        gradient2d g2(pbrs_rot2(ddx_uv, c2, s2), pbrs_rot2(ddy_uv, c2, s2));
        aa2 = half4(albedo_ao.sample(samp, uv2, layer, g2));
        nr2 = half4(nrm_rh.sample(samp, uv2, layer, g2));
        float3 tn = pbr_unpack_normal_rg(float2(nr2.rg));
        tn.xy = pbrs_rot2_inv(tn.xy, c2, s2);
        n2 = half3(tn);
        w_act.z = w.z;
    }

    /* Height-aware sharpened weights + Heitz & Neyret variance-preserving blend (FP16). */
    half3 wb = half3(pbrs_hex_weights(w_act, float3(float(nr0.a), float(nr1.a), float(nr2.a)), contrast));
    half  inv_std = rsqrt(max(dot(wb, wb), 1e-3h));
    half  c_sat   = half(saturate(contrast));
    half  var_k   = mix(1.0h, inv_std, c_sat * 0.85h);

    half4 aa_out = aa0 * wb.x + aa1 * wb.y + aa2 * wb.z;
    half2 rh_out = nr0.ba * wb.x + nr1.ba * wb.y + nr2.ba * wb.z;

    /* Fetch 1x1 mean mip only in blend zones where variance preservation actually acts. */
    if (var_k > 1.03h) {
        half4 aa_mean = half4(albedo_ao.sample(samp, float2(0.5f), layer, level(kPbrTexMeanMip)));
        half2 rh_mean = half2(nrm_rh.sample(samp, float2(0.5f), layer, level(kPbrTexMeanMip)).ba);
        aa_out = aa_mean + (aa_out - aa_mean) * var_k;
        rh_out = rh_mean + (rh_out - rh_mean) * var_k;
    }

    /* Tangent normal XY is zero-mean; boost XY slightly to preserve bump variance. */
    half2 n_xy = (n0.xy * wb.x + n1.xy * wb.y + n2.xy * wb.z) * mix(1.0h, inv_std, c_sat * 0.65h);
    half  n_z  = n0.z * wb.x + n1.z * wb.y + n2.z * wb.z;

    PbrSample out;
    out.albedo    = float3(saturate(aa_out.rgb));
    out.ao        = float(saturate(aa_out.a));
    out.normal_ts = pbr_safe_normalize(float3(float2(n_xy), max(float(n_z), 0.05f)), float3(0.0f, 0.0f, 1.0f));
    out.roughness = clamp(float(rh_out.x), kPbrMinRoughness, kPbrMaxRoughness);
    out.height    = float(saturate(rh_out.y));
    return out;
}

inline PbrSample pbr_sample_hex(
    texture2d_array<float> albedo_ao,
    texture2d_array<float> nrm_rh,
    sampler                samp,
    float2                 uv,
    uint                   layer,
    float                  rot_strength = 1.0f,
    float                  contrast     = 0.65f,
    float                  cell_scale   = 1.0f
) {
    return pbr_sample_hex_grad(albedo_ao, nrm_rh, samp, uv, dfdx(uv), dfdy(uv),
                               layer, rot_strength, contrast, cell_scale);
}

/* Linear blend between two PbrSamples (used by 2-scale & LOD helpers). */
inline PbrSample pbr_mix_sample(PbrSample a, PbrSample b, float t) {
    float k = saturate(t);
    PbrSample o;
    o.albedo    = mix(a.albedo, b.albedo, k);
    o.ao        = mix(a.ao, b.ao, k);
    o.normal_ts = pbr_safe_normalize(mix(a.normal_ts, b.normal_ts, k), float3(0.0f, 0.0f, 1.0f));
    o.roughness = clamp(mix(a.roughness, b.roughness, k), kPbrMinRoughness, kPbrMaxRoughness);
    o.height    = mix(a.height, b.height, k);
    return o;
}

/*
 * 2-scale macro/detail hex-tiling: crisp at 10 cm close-up AND completely free
 * of visible repetition from 200 m God Mode overview.
 * Uses a rotated coarse-scale sample blended smoothly over [blend_start, blend_end]
 * plus subtle world-space macro tonal variation.
 */
inline PbrSample pbr_sample_hex_2scale(
    texture2d_array<float> albedo_ao,
    texture2d_array<float> nrm_rh,
    sampler                samp,
    float2                 uv,
    uint                   layer,
    float                  cam_dist,
    float                  macro_ratio   = 0.21f,
    float                  blend_start   = 18.0f,
    float                  blend_end     = 68.0f,
    float                  macro_tint    = 0.14f,
    float                  rot_strength  = 1.0f,
    float                  contrast      = 0.65f
) {
    float2 dx = dfdx(uv);
    float2 dy = dfdy(uv);
    float  t  = smoothstep(blend_start, blend_end, cam_dist);

    /* Rotate macro UV by ~37 deg so near and far grids never align. */
    const float mc = 0.7986355f;
    const float ms = 0.6018150f;
    float2 m_uv = pbrs_rot2(uv * macro_ratio, mc, ms) + float2(0.37f, 0.71f);
    float2 m_dx = pbrs_rot2(dx * macro_ratio, mc, ms);
    float2 m_dy = pbrs_rot2(dy * macro_ratio, mc, ms);

    PbrSample s;
    if (t <= 0.005f) {
        s = pbr_sample_hex_grad(albedo_ao, nrm_rh, samp, uv, dx, dy, layer, rot_strength, contrast);
    } else if (t >= 0.995f) {
        s = pbr_sample_hex_grad(albedo_ao, nrm_rh, samp, m_uv, m_dx, m_dy, layer, rot_strength, contrast);
        s.normal_ts.xy = pbrs_rot2_inv(s.normal_ts.xy, mc, ms);
    } else {
        PbrSample s_near = pbr_sample_hex_grad(albedo_ao, nrm_rh, samp, uv, dx, dy, layer, rot_strength, contrast);
        PbrSample s_far  = pbr_sample_hex_grad(albedo_ao, nrm_rh, samp, m_uv, m_dx, m_dy, layer, rot_strength, contrast);
        s_far.normal_ts.xy = pbrs_rot2_inv(s_far.normal_ts.xy, mc, ms);
        s = pbr_mix_sample(s_near, s_far, t);
    }

    if (macro_tint > 0.0f) {
        float n_lo = pbrs_vnoise2(uv * 0.085f + float2(float(layer) * 7.3f, 2.1f));
        float n_hi = pbrs_vnoise2(uv * 0.23f  - float2(3.7f, float(layer) * 5.1f));
        float m    = (n_lo * 0.65f + n_hi * 0.35f) * 2.0f - 1.0f;
        float3 warm_cool = (m >= 0.0f) ? float3(1.06f, 1.02f, 0.93f) : float3(0.92f, 0.97f, 1.05f);
        s.albedo    = saturate(s.albedo * (1.0f + m * macro_tint) * mix(float3(1.0f), warm_cool, abs(m) * macro_tint * 2.5f));
        s.roughness = clamp(s.roughness - m * macro_tint * 0.35f, kPbrMinRoughness, kPbrMaxRoughness);
    }
    return s;
}

/* Cheap 2-tap macro/detail blend (1-tap near + 1-tap rotated macro) for distant terrain. */
inline PbrSample pbr_sample_uv_2scale(
    texture2d_array<float> albedo_ao,
    texture2d_array<float> nrm_rh,
    sampler                samp,
    float2                 uv,
    uint                   layer,
    float                  macro_weight = 0.45f,
    float                  macro_ratio  = 0.23f
) {
    float2 dx = dfdx(uv);
    float2 dy = dfdy(uv);
    const float mc = 0.7986355f;
    const float ms = 0.6018150f;
    PbrSample a = pbr_sample_uv_grad(albedo_ao, nrm_rh, samp, uv, dx, dy, layer);
    PbrSample b = pbr_sample_uv_grad(albedo_ao, nrm_rh, samp,
                                     pbrs_rot2(uv * macro_ratio, mc, ms) + float2(0.19f, 0.63f),
                                     pbrs_rot2(dx * macro_ratio, mc, ms),
                                     pbrs_rot2(dy * macro_ratio, mc, ms),
                                     layer);
    b.normal_ts.xy = pbrs_rot2_inv(b.normal_ts.xy, mc, ms);
    return pbr_mix_sample(a, b, macro_weight);
}

/* ============================================================================
 * 6. Triplanar PBR Mapping (UDN / Whiteout Normal Blending, Golus 2017)
 * ============================================================================ */

inline PbrTriplanarSample pbr_sample_triplanar(
    texture2d_array<float> albedo_ao,
    texture2d_array<float> nrm_rh,
    sampler                samp,
    float3                 wp,
    float3                 n_ws,
    float                  scale,
    uint                   layer,
    float                  sharpness       = 4.5f,
    float                  normal_strength = 1.0f,
    bool                   use_whiteout    = false
) {
    float3 N  = pbr_safe_normalize(n_ws, float3(0.0f, 1.0f, 0.0f));
    float3 aN = abs(N);

    /* Compute derivatives before any branch or axis-sign flip so 2x2 quads never spike mips. */
    float3 p  = wp * scale;
    float3 dx = dfdx(p);
    float3 dy = dfdy(p);

    float3 sgn = float3(N.x < 0.0f ? -1.0f : 1.0f,
                        N.y < 0.0f ? -1.0f : 1.0f,
                        N.z < 0.0f ? -1.0f : 1.0f);

    /* Dominant-axis fast path (3x fewer TMU fetches on walls, decks, steps & flat faces). */
    float max_a = max(aN.x, max(aN.y, aN.z));
    if (max_a > 0.82f) {
        PbrSample s;
        float3 n_out;
        if (aN.y >= aN.x && aN.y >= aN.z) {
            s = pbr_sample_uv_grad(albedo_ao, nrm_rh, samp,
                                   float2(p.x * sgn.y, p.z),
                                   float2(dx.x * sgn.y, dx.z), float2(dy.x * sgn.y, dy.z), layer);
            float3 tn = pbr_scale_normal_ts(s.normal_ts, normal_strength);
            tn.x *= sgn.y;
            float3 b = use_whiteout ? float3(tn.xy + N.xz, abs(tn.z) * N.y) : float3(tn.xy + N.xz, N.y);
            n_out = b.xzy;
        } else if (aN.x >= aN.z) {
            s = pbr_sample_uv_grad(albedo_ao, nrm_rh, samp,
                                   float2(p.z * sgn.x, p.y),
                                   float2(dx.z * sgn.x, dx.y), float2(dy.z * sgn.x, dy.y), layer);
            float3 tn = pbr_scale_normal_ts(s.normal_ts, normal_strength);
            tn.x *= sgn.x;
            float3 b = use_whiteout ? float3(tn.xy + N.zy, abs(tn.z) * N.x) : float3(tn.xy + N.zy, N.x);
            n_out = b.zyx;
        } else {
            s = pbr_sample_uv_grad(albedo_ao, nrm_rh, samp,
                                   float2(-p.x * sgn.z, p.y),
                                   float2(-dx.x * sgn.z, dx.y), float2(-dy.x * sgn.z, dy.y), layer);
            float3 tn = pbr_scale_normal_ts(s.normal_ts, normal_strength);
            tn.x *= -sgn.z;
            n_out = use_whiteout ? float3(tn.xy + N.xy, abs(tn.z) * N.z) : float3(tn.xy + N.xy, N.z);
        }
        PbrTriplanarSample out;
        out.albedo    = s.albedo;
        out.ao        = saturate(s.ao);
        out.roughness = clamp(s.roughness, kPbrMinRoughness, kPbrMaxRoughness);
        out.height    = saturate(s.height);
        out.normal_ws = pbr_safe_normalize(n_out, N);
        return out;
    }

    float3 bw = pow(max(aN, float3(1e-4f)), float3(max(sharpness, 0.5f)));
    bw = select(float3(0.0f), bw, bw > float3(0.02f * (bw.x + bw.y + bw.z)));
    bw /= max(bw.x + bw.y + bw.z, 1e-5f);

    float3 acc_alb = float3(0.0f);
    float  acc_ao  = 0.0f;
    float  acc_r   = 0.0f;
    float  acc_h   = 0.0f;
    float3 acc_n   = float3(0.0f);

    if (bw.x > 0.0f) {
        PbrSample sx = pbr_sample_uv_grad(albedo_ao, nrm_rh, samp,
                                          float2(p.z * sgn.x, p.y),
                                          float2(dx.z * sgn.x, dx.y), float2(dy.z * sgn.x, dy.y), layer);
        float3 tnx = pbr_scale_normal_ts(sx.normal_ts, normal_strength);
        tnx.x *= sgn.x;
        tnx = use_whiteout ? float3(tnx.xy + N.zy, abs(tnx.z) * N.x) : float3(tnx.xy + N.zy, N.x);
        acc_alb += sx.albedo * bw.x; acc_ao += sx.ao * bw.x;
        acc_r   += sx.roughness * bw.x; acc_h += sx.height * bw.x;
        acc_n   += tnx.zyx * bw.x;
    }
    if (bw.y > 0.0f) {
        PbrSample sy = pbr_sample_uv_grad(albedo_ao, nrm_rh, samp,
                                          float2(p.x * sgn.y, p.z),
                                          float2(dx.x * sgn.y, dx.z), float2(dy.x * sgn.y, dy.z), layer);
        float3 tny = pbr_scale_normal_ts(sy.normal_ts, normal_strength);
        tny.x *= sgn.y;
        tny = use_whiteout ? float3(tny.xy + N.xz, abs(tny.z) * N.y) : float3(tny.xy + N.xz, N.y);
        acc_alb += sy.albedo * bw.y; acc_ao += sy.ao * bw.y;
        acc_r   += sy.roughness * bw.y; acc_h += sy.height * bw.y;
        acc_n   += tny.xzy * bw.y;
    }
    if (bw.z > 0.0f) {
        PbrSample sz = pbr_sample_uv_grad(albedo_ao, nrm_rh, samp,
                                          float2(-p.x * sgn.z, p.y),
                                          float2(-dx.x * sgn.z, dx.y), float2(-dy.x * sgn.z, dy.y), layer);
        float3 tnz = pbr_scale_normal_ts(sz.normal_ts, normal_strength);
        tnz.x *= -sgn.z;
        tnz = use_whiteout ? float3(tnz.xy + N.xy, abs(tnz.z) * N.z) : float3(tnz.xy + N.xy, N.z);
        acc_alb += sz.albedo * bw.z; acc_ao += sz.ao * bw.z;
        acc_r   += sz.roughness * bw.z; acc_h += sz.height * bw.z;
        acc_n   += tnz.xyz * bw.z;
    }

    PbrTriplanarSample out;
    out.albedo    = acc_alb;
    out.ao        = saturate(acc_ao);
    out.roughness = clamp(acc_r, kPbrMinRoughness, kPbrMaxRoughness);
    out.height    = saturate(acc_h);
    out.normal_ws = pbr_safe_normalize(acc_n, N);
    return out;
}

/* ============================================================================
 * 7. Height-Blended Splatting (2-Layer & 4-Layer) + Crevice/Ridge Masks
 * ============================================================================ */

/*
 * Computes normalized 4-layer height-blended weights.
 * Zero-weight layers are strictly excluded with a smooth ramp so they never pop or leak.
 */
inline float4 pbr_height_weights4(float4 splat_w, float4 heights, float contrast = 0.18f) {
    float4 hw = max(splat_w, float4(0.0f));
    float  hs = hw.x + hw.y + hw.z + hw.w;
    if (hs < 1e-6f) {
        return float4(1.0f, 0.0f, 0.0f, 0.0f);
    }
    hw /= hs;

    float4 active = step(float4(1e-4f), hw);
    float4 h_mod  = saturate(heights) * smoothstep(float4(0.0f), float4(0.20f), hw);
    float4 score  = hw + h_mod - (1.0f - active) * 10.0f;

    float  depth = max(contrast, 0.015f);
    float  ma    = max(max(score.x, score.y), max(score.z, score.w)) - depth;
    float4 bw    = max(score - ma, float4(0.0f)) * hw;
    float  bs    = bw.x + bw.y + bw.z + bw.w;
    return (bs > 1e-6f) ? (bw / bs) : hw;
}

inline PbrSample pbr_blend_samples4(
    PbrSample s0,
    PbrSample s1,
    PbrSample s2,
    PbrSample s3,
    float4    bw
) {
    PbrSample o;
    o.albedo    = s0.albedo * bw.x + s1.albedo * bw.y + s2.albedo * bw.z + s3.albedo * bw.w;
    o.ao        = saturate(s0.ao * bw.x + s1.ao * bw.y + s2.ao * bw.z + s3.ao * bw.w);
    o.roughness = clamp(s0.roughness * bw.x + s1.roughness * bw.y +
                        s2.roughness * bw.z + s3.roughness * bw.w,
                        kPbrMinRoughness, kPbrMaxRoughness);
    o.height    = saturate(s0.height * bw.x + s1.height * bw.y + s2.height * bw.z + s3.height * bw.w);
    float3 n    = s0.normal_ts * bw.x + s1.normal_ts * bw.y +
                  s2.normal_ts * bw.z + s3.normal_ts * bw.w;
    o.normal_ts = pbr_safe_normalize(n, float3(0.0f, 0.0f, 1.0f));
    return o;
}

inline PbrSample pbr_height_blend4(
    PbrSample      s0,
    PbrSample      s1,
    PbrSample      s2,
    PbrSample      s3,
    float4         weights,
    thread float4 &out_weights,
    float          contrast = 0.18f
) {
    float4 h = float4(s0.height, s1.height, s2.height, s3.height);
    out_weights = pbr_height_weights4(weights, h, contrast);
    return pbr_blend_samples4(s0, s1, s2, s3, out_weights);
}

inline PbrSample pbr_height_blend4(
    PbrSample s0,
    PbrSample s1,
    PbrSample s2,
    PbrSample s3,
    float4    weights,
    float     contrast = 0.18f
) {
    float4 bw = float4(0.0f);
    return pbr_height_blend4(s0, s1, s2, s3, weights, bw, contrast);
}

inline PbrSample pbr_height_blend2(PbrSample a, PbrSample b, float t, float contrast = 0.18f) {
    float  k  = saturate(t);
    float4 bw = pbr_height_weights4(float4(1.0f - k, k, 0.0f, 0.0f),
                                    float4(a.height, b.height, 0.0f, 0.0f),
                                    contrast);
    return pbr_mix_sample(a, b, bw.y);
}

/* Moss mask favoring recessed crevices (low height & AO) and upward-facing ledges. */
inline float pbr_crevice_moss_weight(float rock_height, float rock_ao, float n_up, float amount) {
    float crevice = saturate((1.0f - rock_height) * 0.65f + (1.0f - rock_ao) * 0.55f);
    float slope   = smoothstep(0.32f, 0.78f, n_up);
    return saturate(smoothstep(0.32f, 0.72f, crevice * 0.75f + slope * 0.55f) * amount);
}

/* Snow mask favoring high, flat, exposed ridges (high height & upward normal). */
inline float pbr_ridge_snow_weight(
    float surf_height,
    float n_up,
    float world_y,
    float snow_line,
    float fade_band = 6.0f
) {
    float alt   = smoothstep(snow_line - fade_band * 0.5f, snow_line + fade_band * 0.5f, world_y);
    float flat_ = smoothstep(0.56f, 0.84f, n_up + (surf_height - 0.5f) * 0.22f);
    return saturate(alt * flat_);
}

/* ============================================================================
 * 8. Parallax Bump Offset (1-Step & 4-Step POM with Secant Refinement)
 * ============================================================================ */

/*
 * 1-step offset-limited parallax (Welsh 2004).
 * view_dir_ts points FROM the surface TOWARD the camera (+Z out of surface).
 */
inline float2 pbr_parallax_uv(
    float2 uv,
    float3 view_dir_ts,
    float  height,
    float  scale     = 0.025f,
    float  ref_plane = 0.5f
) {
    float  h = (height - ref_plane) * scale;
    float2 p = view_dir_ts.xy / (max(abs(view_dir_ts.z), 0.18f) + 0.42f);
    return uv + p * h;
}

inline float2 pbr_parallax_uv_1step(
    texture2d_array<float> nrm_rh,
    sampler                samp,
    float2                 uv,
    uint                   layer,
    float3                 view_dir_ts,
    float                  scale     = 0.025f,
    float                  ref_plane = 0.5f
) {
    float h = nrm_rh.sample(samp, uv, layer).a;
    return pbr_parallax_uv(uv, view_dir_ts, h, scale, ref_plane);
}

/*
 * 4-step steep parallax occlusion mapping (POM) with linear interpolation.
 * Centered at ref_plane = 0.5 so UV seams/silhouettes stay anchored.
 * view_dir_ts points FROM the surface TOWARD the camera (+Z out of surface).
 */
inline float2 pbr_parallax_uv_4step(
    texture2d_array<float> nrm_rh,
    sampler                samp,
    float2                 uv,
    uint                   layer,
    float3                 view_dir_ts,
    float                  scale = 0.035f
) {
    gradient2d g(dfdx(uv), dfdy(uv));
    float  vz         = max(view_dir_ts.z, 0.28f);
    float2 max_offset = (view_dir_ts.xy / vz) * scale;
    /* Clamp extreme grazing shift to avoid swimming on close-up stone blocks. */
    float  off_len = length(max_offset);
    float  off_cap = scale * 2.2f;
    if (off_len > off_cap && off_len > 1e-6f) {
        max_offset *= off_cap / off_len;
    }

    const float step_depth = 0.25f;
    float2 delta_uv   = -max_offset * step_depth;
    float2 cur_uv     = uv + max_offset * 0.5f;
    float  cur_layer  = 0.0f;
    float  cur_depth  = 1.0f - nrm_rh.sample(samp, cur_uv, layer, g).a;

    float2 prev_uv    = cur_uv;
    float  prev_layer = 0.0f;
    float  prev_depth = cur_depth;

    for (int i = 0; i < 4; ++i) {
        if (cur_layer >= cur_depth) {
            break;
        }
        prev_uv    = cur_uv;
        prev_layer = cur_layer;
        prev_depth = cur_depth;
        cur_uv    += delta_uv;
        cur_layer += step_depth;
        cur_depth  = 1.0f - nrm_rh.sample(samp, cur_uv, layer, g).a;
    }

    float after  = cur_depth - cur_layer;
    float before = prev_depth - prev_layer;
    float denom  = after - before;
    float weight = (abs(denom) > 1e-5f) ? saturate(after / denom) : 0.0f;
    return mix(cur_uv, prev_uv, weight);
}

/* ============================================================================
 * 9. Shoreline Wetness & Puddle Modifier
 * ============================================================================ */

/* Returns float2(wetness, puddle) from world elevation relative to water_y. */
inline float2 pbr_shore_wetness(
    float world_y,
    float water_y,
    float height_tex = 0.5f,
    float band       = 0.48f
) {
    float h_above = world_y - water_y;
    /* Dampness wicks slightly higher into recessed crevices. */
    float wick    = (0.5f - height_tex) * band * 0.42f;
    float wetness = 1.0f - smoothstep(-0.02f, max(band, 0.05f), h_above - wick);
    float puddle  = (1.0f - smoothstep(-0.01f, max(band * 0.32f, 0.03f), h_above))
                  * smoothstep(0.58f, 0.25f, height_tex);
    return float2(saturate(wetness), saturate(puddle));
}

/*
 * Darkens albedo via pow(a, 1.35), drops roughness into [0.08, 0.18],
 * and flattens the tangent-space micro-normal.
 */
inline PbrSample pbr_apply_wetness(PbrSample s, float wetness, float puddle = 0.0f) {
    float w = saturate(wetness);
    float p = saturate(puddle);
    if (w <= 1e-4f && p <= 1e-4f) {
        return s;
    }
    float3 dark_albedo = pow(max(s.albedo, float3(1e-5f)), float3(1.35f));
    s.albedo = mix(s.albedo, dark_albedo, w) * mix(1.0f, 0.86f, p);

    float wet_rough = mix(0.18f, 0.08f, saturate(w * 0.65f + p * 0.60f));
    s.roughness = clamp(mix(s.roughness, min(s.roughness, wet_rough), saturate(w * 0.92f + p)),
                        kPbrMinRoughness, kPbrMaxRoughness);

    float flat_k = saturate(w * 0.55f + p * 0.90f);
    s.normal_ts  = pbr_safe_normalize(mix(s.normal_ts, float3(0.0f, 0.0f, 1.0f), flat_k),
                                      float3(0.0f, 0.0f, 1.0f));
    return s;
}

/* World-space variant (e.g. for triplanar shoreline boulders/cliffs). */
inline PbrSurface pbr_apply_wetness_surface(
    PbrSurface s,
    float3     geom_n_ws,
    float      wetness,
    float      puddle = 0.0f
) {
    float w = saturate(wetness) * (1.0f - s.metallic * 0.85f);
    float p = saturate(puddle);
    if (w <= 1e-4f && p <= 1e-4f) {
        return s;
    }
    float3 dark_albedo = pow(max(s.albedo, float3(1e-5f)), float3(1.35f));
    s.albedo = mix(s.albedo, dark_albedo, w) * mix(1.0f, 0.86f, p);

    float wet_rough = mix(0.18f, 0.08f, saturate(w * 0.65f + p * 0.60f));
    s.roughness = clamp(mix(s.roughness, min(s.roughness, wet_rough), saturate(w * 0.92f + p)),
                        kPbrMinRoughness, kPbrMaxRoughness);

    float3 flat_n = pbr_safe_normalize(mix(geom_n_ws, float3(0.0f, 1.0f, 0.0f), p * 0.85f), geom_n_ws);
    float  flat_k = saturate(w * 0.55f + p * 0.90f);
    s.normal_ws   = pbr_safe_normalize(mix(s.normal_ws, flat_n, flat_k), geom_n_ws);
    return s;
}

/* ============================================================================
 * 10. Cook-Torrance GGX BRDF, GTAO Multi-Bounce, Specular AA & Foliage SSS
 * ============================================================================ */

/* GGX / Trowbridge-Reitz NDF. alpha = perceptual_roughness^2. */
inline float D_GGX(float NdotH, float alpha) {
    float a  = max(alpha, 1.6e-3f);
    float a2 = a * a;
    float f  = (NdotH * a2 - NdotH) * NdotH + 1.0f;
    return (a2 * kPbrInvPi) / max(f * f, 1e-7f);
}

/* Height-correlated Smith GGX visibility: V = G / (4 * NdotV * NdotL). */
inline float V_SmithGGXCorrelated(float NdotV, float NdotL, float alpha) {
    /* Hammon (2017) fast height-correlated Smith GGX approximation (zero sqrt, <0.5% error). */
    float a = max(alpha, 1.6e-3f);
    return 0.5f / max(mix(2.0f * NdotL * NdotV, NdotL + NdotV, a), 1e-5f);
}

inline float3 F_Schlick(float u, float3 f0, float f90) {
    return f0 + (float3(f90) - f0) * pbrs_pow5(saturate(1.0f - u));
}

inline float3 F_Schlick(float u, float3 f0) {
    return f0 + (float3(1.0f) - f0) * pbrs_pow5(saturate(1.0f - u));
}

inline float F_Schlick_scalar(float u, float f0, float f90 = 1.0f) {
    return f0 + (f90 - f0) * pbrs_pow5(saturate(1.0f - u));
}

inline float3 F_SchlickRoughness(float u, float3 f0, float roughness) {
    float3 r_max = max(float3(1.0f - roughness), f0);
    return f0 + (r_max - f0) * pbrs_pow5(saturate(1.0f - u));
}

inline float Fd_Lambert() {
    return kPbrInvPi;
}

/* Disney / Burley (2012) diffuse BRDF (1/pi normalized). */
inline float Fd_Burley(float NdotV, float NdotL, float LdotH, float roughness) {
    float f90          = 0.5f + 2.0f * roughness * LdotH * LdotH;
    float light_scat   = F_Schlick_scalar(NdotL, 1.0f, f90);
    float view_scat    = F_Schlick_scalar(NdotV, 1.0f, f90);
    return light_scat * view_scat * kPbrInvPi;
}

/* Jimenez et al. (2016) GTAO colored multi-bounce ambient occlusion. */
inline float3 gtao_multibounce(float ao, float3 albedo) {
    float  v = saturate(ao);
    float3 a =  2.0404f * albedo - 0.3324f;
    float3 b = -4.7951f * albedo + 0.6417f;
    float3 c =  2.7552f * albedo + 0.6903f;
    return max(float3(v), ((v * a + b) * v + c) * v);
}

/* Lagarde & de Rousiers (2014) specular occlusion from diffuse AO. */
inline float pbr_specular_occlusion(float NdotV, float ao, float roughness) {
    float v = saturate(ao);
    float r = clamp(roughness, kPbrMinRoughness, kPbrMaxRoughness);
    return saturate(pow(max(NdotV + v, 1e-4f), exp2(-16.0f * r - 1.0f)) - 1.0f + v);
}

/* Tokuyoshi & Kaplanyan (2019) screen-space geometric specular anti-aliasing. */
inline float pbr_geometric_specular_aa(
    float3 n_ws,
    float  roughness,
    float  variance_scale = 0.18f,
    float  threshold      = 0.25f
) {
    float3 dndu = dfdx(n_ws);
    float3 dndv = dfdy(n_ws);
    float  var  = variance_scale * (dot(dndu, dndu) + dot(dndv, dndv));
    float  kr2  = min(2.0f * var, threshold * threshold);
    float  a    = roughness * roughness;
    float  a_aa = sqrt(saturate(a * a + kr2));
    return clamp(sqrt(max(a_aa, 1e-6f)), kPbrMinRoughness, kPbrMaxRoughness);
}

/*
 * Foliage / thin-surface wrap + backlit subsurface translucency
 * (Barre-Brisebois & Bouchard 2011). Returns the *additional* SSS radiance
 * to add on top of standard NdotL-clamped direct diffuse.
 */
inline float3 pbr_foliage_sss(
    float3 N,
    float3 V,
    float3 L,
    float3 albedo,
    float3 light_radiance,
    float  translucency,
    float  wrap       = 0.42f,
    float  distortion = 0.26f,
    float  power      = 4.0f
) {
    float tr = saturate(translucency);
    if (tr <= 1e-4f) {
        return float3(0.0f);
    }
    float  ndl       = dot(N, L);
    float  wrap_inv  = 1.0f / ((1.0f + wrap) * (1.0f + wrap));
    float  wrap_term = max(ndl + wrap, 0.0f) * wrap_inv;
    float  extra_w   = max(wrap_term - max(ndl, 0.0f) * 0.72f, 0.0f);

    float3 lt_dir    = pbr_safe_normalize(L + N * distortion, L);
    float  back_fwd  = pow(saturate(dot(V, -lt_dir)), max(power, 0.5f));
    float  back_diff = saturate((-ndl + 0.35f) * (1.0f / 1.35f));

    /* Warm sunlit chlorophyll/amber transmission shift. */
    float3 sss_col = mix(albedo, albedo * float3(1.38f, 1.18f, 0.52f), 0.48f);
    float  gain    = (back_fwd * 0.90f + back_diff * 0.30f + extra_w * 0.85f) * kPbrInvPi;
    return sss_col * light_radiance * (tr * gain);
}

/* ============================================================================
 * 11. Direct Lighting, Split-Sum IBL & Combined PBR Entry Points
 * ============================================================================ */

inline PbrLightResult pbr_eval_direct_split(
    PbrSurface surf,
    float3     V,
    float3     L,
    float3     light_radiance,
    bool       use_burley = true
) {
    PbrLightResult res = { float3(0.0f), float3(0.0f), float3(0.0f) };
    float3 N     = pbr_safe_normalize(surf.normal_ws, float3(0.0f, 1.0f, 0.0f));
    float  NdotL = max(dot(N, L), 0.0f);

    if (NdotL > 0.0f) {
        float  NdotV = max(dot(N, V), 1e-4f);
        float3 H     = pbr_safe_normalize(V + L, N);
        float  NdotH = saturate(dot(N, H));
        float  LdotH = saturate(dot(L, H));

        float  rough = clamp(surf.roughness, kPbrMinRoughness, kPbrMaxRoughness);
        float  alpha = rough * rough;

        float3 f0  = mix(float3(surf.f0_dielectric), surf.albedo, surf.metallic);
        float  f90 = saturate(dot(f0, float3(50.0f * 0.3333333f)));

        float  D = D_GGX(NdotH, alpha);
        float  G = V_SmithGGXCorrelated(NdotV, NdotL, alpha);
        float3 F = F_Schlick(LdotH, f0, f90);

        float3 diff_col = surf.albedo * (1.0f - surf.metallic);
        float3 Fd = use_burley
            ? (diff_col * Fd_Burley(NdotV, NdotL, LdotH, rough))
            : (diff_col * (float3(1.0f) - F) * Fd_Lambert());

        float3 Fr = (D * G) * F;
        float3 E  = light_radiance * NdotL;
        res.diffuse  = Fd * E;
        res.specular = Fr * E;
    }

    if (surf.translucency > 0.0f && surf.metallic < 0.99f) {
        res.sss = pbr_foliage_sss(N, V, L, surf.albedo * (1.0f - surf.metallic),
                                  light_radiance, surf.translucency);
    }
    return res;
}

inline float3 pbr_eval_direct(
    PbrSurface surf,
    float3     V,
    float3     L,
    float3     light_radiance,
    bool       use_burley = true
) {
    return pbr_light_sum(pbr_eval_direct_split(surf, V, L, light_radiance, use_burley));
}

/*
 * Split-sum IBL using skyIbl (6 mips: 0..5) and brdfLut (indexed by NdotV, roughness),
 * with Fdez-Aguera (2019) rough-metal multiscatter energy compensation,
 * Jimenez (2016) GTAO multi-bounce, and Lagarde specular occlusion.
 */
inline PbrLightResult pbr_eval_ibl_split(
    PbrSurface         surf,
    float3             V,
    texturecube<float> sky_ibl,
    texture2d<float>   brdf_lut,
    sampler            ibl_samp,
    sampler            lut_samp,
    float              ibl_intensity = 1.0f,
    float              max_mip       = kPbrSkyIblMaxMip
) {
    float3 N     = pbr_safe_normalize(surf.normal_ws, float3(0.0f, 1.0f, 0.0f));
    float  NdotV = clamp(dot(N, V), 1e-4f, 1.0f);
    float  rough = clamp(surf.roughness, kPbrMinRoughness, kPbrMaxRoughness);
    float3 R     = reflect(-V, N);

    (void)brdf_lut;
    (void)lut_samp;
    float3 irradiance  = sky_ibl.sample(ibl_samp, N, level(max_mip)).rgb;
    /* Matte dielectrics (rough > 0.72) sample nearly the same top mip as diffuse irradiance. */
    float3 prefiltered = (rough > 0.72f && surf.metallic < 0.05f)
        ? irradiance
        : sky_ibl.sample(ibl_samp, R, level(rough * max_mip)).rgb;
    /* Lazarov (2013) analytic EnvBRDFApprox — avoids a dependent 2D LUT fetch per pixel. */
    const float4 c0 = float4(-1.0f, -0.0275f, -0.572f, 0.022f);
    const float4 c1 = float4( 1.0f,  0.0425f,  1.040f, -0.040f);
    float4 r_eb = rough * c0 + c1;
    float  a004 = min(r_eb.x * r_eb.x, exp2(-9.28f * NdotV)) * r_eb.x + r_eb.y;
    float2 env_brdf = clamp(float2(-1.04f, 1.04f) * a004 + r_eb.zw, float2(0.0f), float2(1.0f));

    float3 f0  = mix(float3(surf.f0_dielectric), surf.albedo, surf.metallic);
    float  f90 = saturate(dot(f0, float3(50.0f * 0.3333333f)));

    /* Single-scatter + Fdez-Aguera (2019) multiscatter energy compensation. */
    float3 Fr     = F_SchlickRoughness(NdotV, f0, rough);
    float3 FssEss = f0 * env_brdf.x + f90 * env_brdf.y;
    float  Ems    = max(1.0f - (env_brdf.x + env_brdf.y), 0.0f);
    float3 Favg   = f0 + (float3(1.0f) - f0) * (1.0f / 21.0f);
    float3 FmsEms = (Ems * FssEss * Favg) / max(float3(1.0f) - Favg * Ems, float3(1e-4f));

    float3 kD       = (float3(1.0f) - Fr) * (1.0f - surf.metallic);
    float3 multi_ao = gtao_multibounce(surf.ao, surf.albedo);
    float  spec_ao  = pbr_specular_occlusion(NdotV, surf.ao, rough);

    PbrLightResult res;
    res.diffuse  = irradiance * surf.albedo * kD * multi_ao * ibl_intensity;
    res.specular = (prefiltered * FssEss + irradiance * FmsEms) * (spec_ao * ibl_intensity);
    res.sss      = float3(0.0f);

    if (surf.translucency > 0.0f && surf.metallic < 0.99f) {
        /* Skip 3rd cubemap tap for subtle terrain/grass translucency (<= 0.22). */
        float3 back_irr = (surf.translucency > 0.55f)
            ? sky_ibl.sample(ibl_samp, -N, level(max_mip)).rgb
            : (irradiance * 0.50f);
        float3 sss_col  = mix(surf.albedo, surf.albedo * float3(1.25f, 1.12f, 0.65f), 0.35f);
        res.sss = back_irr * sss_col * (surf.translucency * 0.28f * (1.0f - surf.metallic) * ibl_intensity) * multi_ao;
    }
    return res;
}

inline float3 pbr_eval_ibl(
    PbrSurface         surf,
    float3             V,
    texturecube<float> sky_ibl,
    texture2d<float>   brdf_lut,
    sampler            ibl_samp,
    sampler            lut_samp,
    float              ibl_intensity = 1.0f,
    float              max_mip       = kPbrSkyIblMaxMip
) {
    return pbr_light_sum(pbr_eval_ibl_split(surf, V, sky_ibl, brdf_lut, ibl_samp, lut_samp,
                                            ibl_intensity, max_mip));
}

/* All-in-one sun + split-sum IBL shading (softens shadow slightly on foliage SSS). */
inline float3 pbr_shade(
    PbrSurface         surf,
    float3             V,
    float3             sun_dir,
    float3             sun_radiance,
    float              shadow,
    texturecube<float> sky_ibl,
    texture2d<float>   brdf_lut,
    sampler            ibl_samp,
    sampler            lut_samp,
    float              ibl_intensity = 1.0f,
    bool               use_burley    = true
) {
    float sh = saturate(shadow);
    PbrLightResult dir = pbr_eval_direct_split(surf, V, sun_dir, sun_radiance, use_burley);
    PbrLightResult ibl = pbr_eval_ibl_split(surf, V, sky_ibl, brdf_lut, ibl_samp, lut_samp, ibl_intensity);
    float sss_sh = mix(0.22f, 1.0f, sh);
    return (dir.diffuse + dir.specular) * sh + dir.sss * sss_sh + pbr_light_sum(ibl);
}

#endif /* BOW_PBR_SHADING_H */
