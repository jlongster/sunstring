/*
 * bow v5 — Half-Res GTAO & Shadow-Mapped Volumetric Golden-Hour Sun Shafts
 * File: bow/shaders/post_gtao_vol.metal (MSL 3.2, self-contained, zero external helpers)
 *
 * Target budget: < 0.45 ms total @ 1080p on Apple M1 Pro
 *   - gtao_main_cs (960x540, RG16Float) : ~0.18 ms  (3 slices x 4 steps, best-of-4 normal)
 *   - gtao_blur_cs (960x540, H + V)     : ~0.06 ms  (5-tap separable depth-aware bilateral)
 *   - vol_sun_cs   (480x270 or 960x540) : ~0.12 ms  (16-step IGN raymarch vs 2048^2 _shadowTex)
 *   - vol_blur_cs  (same res, H + V)    : ~0.04 ms  (5-tap separable depth-aware bilateral)
 *
 * Split-Viewport Depth Contract (matches bow.metal / vfx_common.h):
 *   - _depthTex is 1x Min-resolved Depth32Float (full-res, e.g. 1920x1080).
 *   - z_buf < 0.04  : first-person bow viewmodel -> skipped (AO = 1.0, z_lin = 0.0 sentinel;
 *                     vol = (0, 0, 0, 1)). Never casts AO or blurs across world silhouettes.
 *   - z_buf >= 0.04 : world geometry, z_ndc = (z_buf - 0.04) / 0.96, RH-ZO [0, 1],
 *                     NEAR_Z = 0.12 m, FAR_Z = 520.0 m,
 *                     z_lin = (n * f) / (f - z_ndc * (f - n)).
 *
 * ============================================================================
 * KERNEL BINDINGS (recommended threadgroup size: 16x16, or 8x8; bounds-checked)
 * ============================================================================
 *
 * 1. gtao_main_cs  (dispatch ceil(ao_w/16) x ceil(ao_h/16), e.g. 960x540)
 *      [[buffer(0)]]  constant PostAoVolUniforms& u
 *      [[texture(0)]] depth2d<float, access::read>   depth_tex  (full-res _depthTex, Depth32Float)
 *      [[texture(1)]] texture2d<half, access::write> out_ao     (half-res RG16Float: R=AO [0,1], G=z_lin m, 0=viewmodel)
 *
 * 2. gtao_blur_cs  (dispatch twice: dir={1,0} A->B, then dir={0,1} B->A)
 *      [[buffer(0)]]  constant PostAoVolUniforms& u
 *      [[buffer(1)]]  constant int2&              dir           ({1,0} horizontal, {0,1} vertical)
 *      [[texture(0)]] texture2d<half, access::read>  in_ao      (RG16Float)
 *      [[texture(1)]] texture2d<half, access::write> out_ao     (RG16Float, preserves G=z_lin)
 *
 * 3. vol_sun_cs    (dispatch ceil(vol_w/16) x ceil(vol_h/16), 480x270 or 960x540)
 *      [[buffer(0)]]  constant PostAoVolUniforms& u
 *      [[texture(0)]] depth2d<float, access::read>   depth_tex  (full-res _depthTex, Depth32Float)
 *      [[texture(1)]] depth2d<float, access::sample> shadow_tex (2048x2048 _shadowTex, Depth16Unorm)
 *      [[texture(2)]] texture2d<half, access::write> out_vol    (RGBA16Float: RGB=HDR in-scatter, A=transmittance)
 *      [[sampler(0)]] sampler                        shadow_samp (_sampShadow: linear, clamp-to-edge, LessEqual)
 *
 * 4. vol_blur_cs   (dispatch twice: dir={1,0} A->B, then dir={0,1} B->A)
 *      [[buffer(0)]]  constant PostAoVolUniforms& u
 *      [[buffer(1)]]  constant int2&              dir           ({1,0} horizontal, {0,1} vertical)
 *      [[texture(0)]] texture2d<half, access::read>  in_vol     (RGBA16Float)
 *      [[texture(1)]] depth2d<float, access::read>   depth_tex  (full-res _depthTex, Depth32Float)
 *      [[texture(2)]] texture2d<half, access::write> out_vol    (RGBA16Float)
 *
 * ============================================================================
 * HOST C / OBJC INTEGRATION SNIPPET (256 B, 16 B-aligned, zero 3-lane vectors)
 * ============================================================================
 *   typedef struct __attribute__((aligned(16))) PostAoVolUniforms {
 *       float    inv_view_proj[16];       //   0.. 63 (copy BowFrame.inv_view_proj)
 *       float    light_view_proj[16];     //  64..127 (copy BowFrame.light_view_proj)
 *       float    cam_pos_time[4];         // 128..143 {cam_x, cam_y, cam_z, time}
 *       float    sun_dir_water_y[4];      // 144..159 {sun_x, sun_y, sun_z, water_y} (unit, TOWARD sun)
 *       float    sun_color_intensity[4];  // 160..175 {3.25f, 1.98f, 0.92f, 0.55f}  (w=0 disables vol)
 *       float    proj_params[4];          // 176..191 {1/proj[0], 1/proj[5], 0.12f, 520.0f}
 *       float    gtao_params[4];          // 192..207 {1.6f, 1.65f, 1.0f, 1.0f}      (z=0 disables AO)
 *       float    gtao_fade[4];            // 208..223 {80.0f, 180.0f, 0.615f, 128.0f}
 *       float    vol_params[4];           // 224..239 {0.0045f, 0.065f, 0.72f, 160.0f}
 *       uint32_t frame_flags[4];          // 240..255 {tick, flags, 0, 0} (bit0 = temporal IGN jitter)
 *   } PostAoVolUniforms;
 *   _Static_assert(sizeof(PostAoVolUniforms) == 256, "PostAoVolUniforms");
 *
 *   Composite (before bloom/AgX, gated on z_buf >= 0.04f):
 *     - AO : multiply ambient/HDR by mix(1.0, ao, 0.75..1.0) (use ao_tex.g == 0 to skip viewmodel
 *            in a 2x2 bilateral upsample, or clamp to 1.0 when z_buf < 0.04f).
 *     - Vol: hdr += vol.rgb (recommended while bow.metal apply_fog() is active),
 *            or hdr = hdr * vol.a + vol.rgb (full Beer-Lambert extinction).
 * ============================================================================
 */

#include <metal_stdlib>
using namespace metal;

/* ============================================================================
 * Shared Uniforms & Constants
 * ============================================================================ */

enum : uint {
    POST_AOVOL_FLAG_TEMPORAL_JITTER = 1u << 0, /* enable only when paired with TAA/temporal accum */
};

struct PostAoVolUniforms {
    float4x4 inv_view_proj;        /*   0.. 63: world <- clip (Metal RH ZO) */
    float4x4 light_view_proj;      /*  64..127: shadow clip <- world */
    float4   cam_pos_time;         /* 128..143: xyz = camera world pos (m), w = time (s) */
    float4   sun_dir_water_y;      /* 144..159: xyz = unit dir TOWARD sun, w = fog base height (m) */
    float4   sun_color_intensity;  /* 160..175: xyz = linear HDR sun color, w = vol intensity */
    float4   proj_params;          /* 176..191: x = tan(fov_y/2)*aspect, y = tan(fov_y/2), z = near_z, w = far_z */
    float4   gtao_params;          /* 192..207: x = radius_m, y = ao_power, z = ao_strength, w = blur_sharpness */
    float4   gtao_fade;            /* 208..223: x = fade_start_m, y = fade_end_m, z = falloff_range, w = max_radius_px */
    float4   vol_params;           /* 224..239: x = fog_density, y = height_falloff, z = hg_g, w = max_dist_m */
    uint4    frame_flags;          /* 240..255: x = frame_index, y = flags, z = 0, w = 0 */
};

static_assert(sizeof(PostAoVolUniforms) == 256, "PostAoVolUniforms must be 256 bytes");
static_assert(alignof(PostAoVolUniforms) == 16, "PostAoVolUniforms must be 16-byte aligned");
static_assert(__builtin_offsetof(PostAoVolUniforms, inv_view_proj) == 0, "offset inv_view_proj");
static_assert(__builtin_offsetof(PostAoVolUniforms, light_view_proj) == 64, "offset light_view_proj");
static_assert(__builtin_offsetof(PostAoVolUniforms, cam_pos_time) == 128, "offset cam_pos_time");
static_assert(__builtin_offsetof(PostAoVolUniforms, sun_dir_water_y) == 144, "offset sun_dir_water_y");
static_assert(__builtin_offsetof(PostAoVolUniforms, sun_color_intensity) == 160, "offset sun_color_intensity");
static_assert(__builtin_offsetof(PostAoVolUniforms, proj_params) == 176, "offset proj_params");
static_assert(__builtin_offsetof(PostAoVolUniforms, gtao_params) == 192, "offset gtao_params");
static_assert(__builtin_offsetof(PostAoVolUniforms, gtao_fade) == 208, "offset gtao_fade");
static_assert(__builtin_offsetof(PostAoVolUniforms, vol_params) == 224, "offset vol_params");
static_assert(__builtin_offsetof(PostAoVolUniforms, frame_flags) == 240, "offset frame_flags");

static constant float kPi           = 3.14159265358979323846f;
static constant float kHalfPi       = 1.57079632679489661923f;
static constant float kInvFourPi    = 0.07957747154594766788f;

/* Split-viewport depth contract */
static constant float kWorldZ0      = 0.04f;
static constant float kInvWorldSpan = 1.0f / 0.96f;
static constant float kDefaultNearZ = 0.12f;
static constant float kDefaultFarZ  = 520.0f;
static constant float kSkyZBuf      = 0.999999f;

/* Quality / performance constants (v6 120 FPS: 2x4 GTAO, 12-step quarter-res vol) */
static constant uint  kGtaoSlices   = 2u;
static constant uint  kGtaoSteps    = 4u;
static constant uint  kVolSteps     = 12u;

/* 5-tap symmetric Gaussian weights (sum = 1.0) */
static constant float kGtaoBlurW[5] = { 0.10f, 0.24f, 0.32f, 0.24f, 0.10f };
static constant float kVolBlurW[5]  = { 0.13f, 0.22f, 0.30f, 0.22f, 0.13f };

/* ============================================================================
 * Internal Helpers (all static inline — zero external symbol collisions)
 * ============================================================================ */

static inline bool is_viewmodel_z(float z_buf) {
    return z_buf < kWorldZ0;
}

static inline float2 resolve_near_far(float4 proj_params) {
    float nz = (proj_params.z > 1e-4f) ? proj_params.z : kDefaultNearZ;
    float fz = (proj_params.w > nz + 1.0f) ? proj_params.w : kDefaultFarZ;
    return float2(nz, fz);
}

/* Call ONLY after !is_viewmodel_z(z_buf). Returns linear view-space depth in [near_z, far_z]. */
static inline float vp_z_to_lin(float z_buf, float near_z, float far_z) {
    float z_ndc = saturate((z_buf - kWorldZ0) * kInvWorldSpan);
    return (near_z * far_z) / max(far_z - z_ndc * (far_z - near_z), 1e-6f);
}

/* Right-handed view space: +X right, +Y up, -Z forward. UV (0,0) = top-left. */
static inline float3 uv_to_view(float2 uv, float z_lin, float2 tan_half_fov) {
    float2 ndc = float2(uv.x * 2.0f - 1.0f, 1.0f - uv.y * 2.0f);
    return float3(ndc * tan_half_fov * z_lin, -z_lin);
}

/* Jimenez 2014 Interleaved Gradient Noise in [0, 1). */
static inline float ign(float2 p) {
    return fract(52.9829189f * fract(dot(p, float2(0.06711056f, 0.00583715f))));
}

/* Fast Eberly/Lagarde acos approximation in FP16 for GTAO horizon angles on [-1, 1]. */
static inline half fast_acos_h(half in_x) {
    half x = fabs(in_x);
    half ret = -0.0187293h;
    ret = fma(ret, x, 0.0742610h);
    ret = fma(ret, x, -0.2121144h);
    ret = fma(ret, x, half(kHalfPi));
    ret *= sqrt(max(1.0h - x, 0.0h));
    return (in_x >= 0.0h) ? ret : (half(kPi) - ret);
}

/* Read full-res depth at clamped integer coord; returns linear depth or -1 for viewmodel/sky. */
static inline float read_world_z_lin(
    depth2d<float, access::read> depth_tex,
    int2 coord,
    int2 full_max,
    float near_z,
    float far_z
) {
    uint2 c = uint2(clamp(coord, int2(0), full_max));
    float zb = depth_tex.read(c);
    if (is_viewmodel_z(zb) || zb >= kSkyZBuf) {
        return -1.0f;
    }
    return vp_z_to_lin(zb, near_z, far_z);
}

/* Henyey-Greenstein phase function (normalized over 4*pi, soft-capped against extreme g). */
static inline float phase_hg(float cos_theta, float g) {
    float g2 = g * g;
    float denom = max(1.0f + g2 - 2.0f * g * cos_theta, 0.02f);
    float p = (1.0f - g2) * kInvFourPi * rsqrt(denom) / denom;
    return min(p, 2.5f);
}

/* ============================================================================
 * 1. Half-Res GTAO (Jimenez 2016 / XeGTAO-inspired)
 * ============================================================================ */

kernel void gtao_main_cs(
    constant PostAoVolUniforms&   u         [[buffer(0)]],
    depth2d<float, access::read>  depth_tex [[texture(0)]],
    texture2d<half, access::write> out_ao   [[texture(1)]],
    uint2                         gid       [[thread_position_in_grid]]
) {
    uint out_w = out_ao.get_width();
    uint out_h = out_ao.get_height();
    if (gid.x >= out_w || gid.y >= out_h) {
        return;
    }

    uint full_w = max(depth_tex.get_width(), 1u);
    uint full_h = max(depth_tex.get_height(), 1u);
    float2 full_res = float2(float(full_w), float(full_h));
    float2 inv_full = 1.0f / full_res;
    int2 full_max = int2(int(full_w) - 1, int(full_h) - 1);

    /* Map half-res pixel center to its exact full-res depth texel. */
    float2 uv_out = (float2(gid) + 0.5f) / float2(float(out_w), float(out_h));
    int2 fp = clamp(int2(uv_out * full_res), int2(0), full_max);

    float z_buf = depth_tex.read(uint2(fp));
    if (is_viewmodel_z(z_buf)) {
        /* Sentinel z_lin = 0.0 keeps viewmodel isolated in bilateral blur & upsample. */
        out_ao.write(half4(1.0h, 0.0h, 0.0h, 1.0h), gid);
        return;
    }

    float2 nf = resolve_near_far(u.proj_params);
    float near_z = nf.x;
    float far_z  = nf.y;

    if (z_buf >= kSkyZBuf) {
        out_ao.write(half4(1.0h, half(far_z), 0.0h, 1.0h), gid);
        return;
    }

    float z_c = vp_z_to_lin(z_buf, near_z, far_z);

    float fade_start = (u.gtao_fade.x > 0.0f) ? u.gtao_fade.x : 80.0f;
    float fade_end   = (u.gtao_fade.y > fade_start + 1.0f) ? u.gtao_fade.y : 180.0f;
    float ao_strength = saturate(u.gtao_params.z);

    /* Early-out beyond fade distance or when AO is disabled. */
    if (z_c >= fade_end || ao_strength <= 1e-4f) {
        out_ao.write(half4(1.0h, half(z_c), 0.0h, 1.0h), gid);
        return;
    }

    float2 tan_half_fov = max(u.proj_params.xy, float2(1e-3f));
    float radius        = (u.gtao_params.x > 1e-3f) ? u.gtao_params.x : 1.6f;
    float ao_power      = (u.gtao_params.y > 1e-3f) ? u.gtao_params.y : 1.65f;
    float falloff_range = clamp((u.gtao_fade.z > 1e-3f) ? u.gtao_fade.z : 0.615f, 0.05f, 1.0f);
    float max_rad_px    = (u.gtao_fade.w > 2.0f) ? u.gtao_fade.w : 128.0f;

    /* Projected world-space radius in full-res pixels (capped for L1/L2 cache locality). */
    float screen_rad_px = (0.5f * full_res.y * radius) / max(z_c * tan_half_fov.y, 1e-4f);
    if (screen_rad_px < 1.25f) {
        out_ao.write(half4(1.0h, half(z_c), 0.0h, 1.0h), gid);
        return;
    }
    screen_rad_px = min(screen_rad_px, max_rad_px);

    /* Exact center view-space position and view vector toward camera. */
    float2 uv_c = (float2(fp) + 0.5f) * inv_full;
    float3 p_c  = uv_to_view(uv_c, z_c, tan_half_fov);
    float3 view_v = normalize(-p_c);

    /* Best-of-4 finite-difference view-space normal (avoids silhouette halos). */
    float z_l = read_world_z_lin(depth_tex, fp + int2(-1,  0), full_max, near_z, far_z);
    float z_r = read_world_z_lin(depth_tex, fp + int2( 1,  0), full_max, near_z, far_z);
    float z_t = read_world_z_lin(depth_tex, fp + int2( 0, -1), full_max, near_z, far_z);
    float z_b = read_world_z_lin(depth_tex, fp + int2( 0,  1), full_max, near_z, far_z);

    float dz_l = (z_l > 0.0f && fp.x > 0)          ? fabs(z_l - z_c) : 1e6f;
    float dz_r = (z_r > 0.0f && fp.x < full_max.x) ? fabs(z_r - z_c) : 1e6f;
    float dz_t = (z_t > 0.0f && fp.y > 0)          ? fabs(z_t - z_c) : 1e6f;
    float dz_b = (z_b > 0.0f && fp.y < full_max.y) ? fabs(z_b - z_c) : 1e6f;

    float3 n_v = view_v;
    if (min(dz_l, dz_r) < 1e5f && min(dz_t, dz_b) < 1e5f) {
        float3 dpdx;
        if (dz_l < dz_r) {
            float3 p_l = uv_to_view(uv_c - float2(inv_full.x, 0.0f), z_l, tan_half_fov);
            dpdx = p_c - p_l;
        } else {
            float3 p_r = uv_to_view(uv_c + float2(inv_full.x, 0.0f), z_r, tan_half_fov);
            dpdx = p_r - p_c;
        }

        /* Note: -Y in UV is +Y in view space, so dPdy points +Y and cross(dPdx, dPdy) points +Z. */
        float3 dpdy;
        if (dz_t < dz_b) {
            float3 p_t = uv_to_view(uv_c - float2(0.0f, inv_full.y), z_t, tan_half_fov);
            dpdy = p_t - p_c;
        } else {
            float3 p_b = uv_to_view(uv_c + float2(0.0f, inv_full.y), z_b, tan_half_fov);
            dpdy = p_c - p_b;
        }

        float3 n_raw = cross(dpdx, dpdy);
        float n_len2 = dot(n_raw, n_raw);
        if (n_len2 > 1e-12f) {
            n_v = n_raw * rsqrt(n_len2);
            if (dot(n_v, view_v) < 0.0f) {
                n_v = -n_v;
            }
        }
    }

    /* Tiny bias toward camera suppresses depth-precision self-occlusion on grazing planes. */
    float3 p_bias = p_c * 0.9996f;

    /* Spatial IGN jitter (static unless temporal jitter flag is explicitly set). */
    float2 jitter_coord = float2(gid);
    if ((u.frame_flags.y & POST_AOVOL_FLAG_TEMPORAL_JITTER) != 0u) {
        float t_off = float(u.frame_flags.x & 63u) * 5.588238f;
        jitter_coord += float2(t_off, t_off);
    }
    float noise_slice = ign(jitter_coord);
    float noise_step  = ign(jitter_coord.yx + float2(17.0f, 31.0f));

    /* Precompute linear falloff: weight = saturate(dist * falloff_mul + falloff_add). */
    float falloff_span = max(radius * falloff_range, 1e-4f);
    float falloff_mul  = -1.0f / falloff_span;
    float falloff_add  = radius / falloff_span;

    float2 fp_f = float2(fp);
    half3 view_vh = half3(view_v);
    half3 n_vh    = half3(n_v);
    half  visibility = 0.0h;
    const half kHalfPiH = half(kHalfPi);

    for (uint s = 0u; s < kGtaoSlices; ++s) {
        half phi = half((kPi / float(kGtaoSlices)) * (float(s) + noise_slice));
        half cos_phi = cos(phi);
        half sin_phi = sin(phi);

        /* View-space slice direction (+X right, +Y up) -> pixel direction (+X right, +Y down). */
        half3  dir_v  = half3(cos_phi, sin_phi, 0.0h);
        float2 dir_px = float2(float(cos_phi), -float(sin_phi));

        half3 ortho_dir_v = dir_v - dot(dir_v, view_vh) * view_vh;
        half3 axis_raw    = cross(dir_v, view_vh);
        half  axis_len2   = dot(axis_raw, axis_raw);
        half3 axis_v      = (axis_len2 > 1e-4h) ? (axis_raw * rsqrt(axis_len2)) : half3(0.0h, 1.0h, 0.0h);

        half3 proj_n     = n_vh - axis_v * dot(n_vh, axis_v);
        half  proj_n_len = length(proj_n);
        half  sgn_gamma  = (dot(proj_n, ortho_dir_v) >= 0.0h) ? 1.0h : -1.0h;
        half  cos_norm   = saturate(dot(proj_n, view_vh) / max(proj_n_len, 1e-3h));
        half  n_angle    = sgn_gamma * fast_acos_h(cos_norm);
        half  sin_n      = sin(n_angle);

        /* Hemisphere-clamped initial horizon cosines (XeGTAO: cos(n +/- pi/2) = -/+ sin(n)). */
        half low_cos0 = -sin_n; /* +dir_px side */
        half low_cos1 =  sin_n; /* -dir_px side */
        half cos_h0   = low_cos0;
        half cos_h1   = low_cos1;

        /* Per-slice golden-ratio step offset reduces structured banding. */
        float step_noise = fract(noise_step + float(s) * 0.61803399f);

        for (uint j = 0u; j < kGtaoSteps; ++j) {
            /* Quadratic distribution concentrates taps near contact creases. */
            float t = (float(j) + step_noise) * (1.0f / float(kGtaoSteps));
            float step_px = fma(t * t, screen_rad_px, 1.3f);
            float2 off_px = round(dir_px * step_px);

            /* + side (depth & view-space delta stay float; horizon cosine & weight in half) */
            int2 c0 = int2(fp_f + off_px);
            if (c0.x >= 0 && c0.y >= 0 && c0.x <= full_max.x && c0.y <= full_max.y) {
                float zb0 = depth_tex.read(uint2(c0));
                if (!is_viewmodel_z(zb0) && zb0 < kSkyZBuf) {
                    float z0 = vp_z_to_lin(zb0, near_z, far_z);
                    float2 uv0 = (float2(c0) + 0.5f) * inv_full;
                    float3 d0 = uv_to_view(uv0, z0, tan_half_fov) - p_bias;
                    float d2 = dot(d0, d0);
                    float inv_d = rsqrt(max(d2, 1e-8f));
                    float dist = d2 * inv_d;
                    half w  = half(saturate(fma(dist, falloff_mul, falloff_add)));
                    half sh = half(clamp(dot(d0, view_v) * inv_d, -1.0f, 1.0f));
                    cos_h0 = max(cos_h0, mix(low_cos0, sh, w));
                }
            }

            /* - side */
            int2 c1 = int2(fp_f - off_px);
            if (c1.x >= 0 && c1.y >= 0 && c1.x <= full_max.x && c1.y <= full_max.y) {
                float zb1 = depth_tex.read(uint2(c1));
                if (!is_viewmodel_z(zb1) && zb1 < kSkyZBuf) {
                    float z1 = vp_z_to_lin(zb1, near_z, far_z);
                    float2 uv1 = (float2(c1) + 0.5f) * inv_full;
                    float3 d1 = uv_to_view(uv1, z1, tan_half_fov) - p_bias;
                    float d2 = dot(d1, d1);
                    float inv_d = rsqrt(max(d2, 1e-8f));
                    float dist = d2 * inv_d;
                    half w  = half(saturate(fma(dist, falloff_mul, falloff_add)));
                    half sh = half(clamp(dot(d1, view_v) * inv_d, -1.0f, 1.0f));
                    cos_h1 = max(cos_h1, mix(low_cos1, sh, w));
                }
            }
        }

        /* Jimenez 2016 Eq. 7 analytical cosine-weighted arc integration (FP16). */
        half h0 =  fast_acos_h(clamp(cos_h0, -1.0h, 1.0h));
        half h1 = -fast_acos_h(clamp(cos_h1, -1.0h, 1.0h));
        h0 = n_angle + clamp(h0 - n_angle, -kHalfPiH, kHalfPiH);
        h1 = n_angle + clamp(h1 - n_angle, -kHalfPiH, kHalfPiH);

        half iarc0 = (cos_norm + 2.0h * h0 * sin_n - cos(2.0h * h0 - n_angle)) * 0.25h;
        half iarc1 = (cos_norm + 2.0h * h1 * sin_n - cos(2.0h * h1 - n_angle)) * 0.25h;
        visibility += proj_n_len * (iarc0 + iarc1);
    }

    visibility *= half(1.0f / float(kGtaoSlices));

    /* Contrast shaping, strength, and smooth 80..180 m distance fade. */
    half ao = pow(saturate(visibility), half(ao_power));
    ao = mix(1.0h, ao, half(ao_strength));
    half dist_fade = half(smoothstep(fade_start, fade_end, z_c));
    ao = saturate(mix(ao, 1.0h, dist_fade));

    out_ao.write(half4(ao, half(z_c), 0.0h, 1.0h), gid);
}

/* ============================================================================
 * 2. Separable 5-Tap Depth-Aware Bilateral GTAO Blur
 * ============================================================================ */

kernel void gtao_blur_cs(
    constant PostAoVolUniforms&    u      [[buffer(0)]],
    constant int2&                 dir    [[buffer(1)]],
    texture2d<half, access::read>  in_ao  [[texture(0)]],
    texture2d<half, access::write> out_ao [[texture(1)]],
    uint2                          gid    [[thread_position_in_grid]]
) {
    uint w = out_ao.get_width();
    uint h = out_ao.get_height();
    if (gid.x >= w || gid.y >= h) {
        return;
    }

    half2 center = in_ao.read(gid).xy;
    float z_c = float(center.y);

    float fade_start = (u.gtao_fade.x > 0.0f) ? u.gtao_fade.x : 80.0f;
    float fade_end   = (u.gtao_fade.y > fade_start + 1.0f) ? u.gtao_fade.y : 180.0f;

    /* Preserve viewmodel sentinel (z_c <= 0) and skip sky / far-faded pixels. */
    if (z_c <= 0.0f || z_c >= fade_end) {
        out_ao.write(half4(1.0h, center.y, 0.0h, 1.0h), gid);
        return;
    }

    float sharpness = (u.gtao_params.w > 1e-3f) ? u.gtao_params.w : 1.0f;
    float inv_tol   = sharpness / max(z_c * 0.035f, 0.06f);

    int2 p = int2(gid);
    int2 max_c = int2(int(w) - 1, int(h) - 1);

    float sum_ao = float(center.x) * kGtaoBlurW[2];
    float sum_w  = kGtaoBlurW[2];

    for (int k = -2; k <= 2; ++k) {
        if (k == 0) {
            continue;
        }
        uint2 sc = uint2(clamp(p + dir * k, int2(0), max_c));
        half2 s = in_ao.read(sc).xy;
        float z_s = float(s.y);
        if (z_s <= 0.0f) {
            continue; /* never bleed across bow viewmodel */
        }
        float r = (z_s - z_c) * inv_tol;
        float wt = kGtaoBlurW[k + 2] * exp2(-r * r);
        sum_ao += float(s.x) * wt;
        sum_w  += wt;
    }

    float ao = saturate(sum_ao / max(sum_w, 1e-5f));
    out_ao.write(half4(half(ao), center.y, 0.0h, 1.0h), gid);
}

/* ============================================================================
 * 3. Shadow-Mapped Volumetric Golden-Hour Sun Shafts (Half- or Quarter-Res)
 * ============================================================================ */

/* Mildly quadratic stratum mapping: finer steps near arch/trees/Orrery, exact to t_max. */
static inline float vol_stratum_t(float s, float t_start, float t_span) {
    return t_start + t_span * fma(s, s * 0.45f, s * 0.55f);
}

kernel void vol_sun_cs(
    constant PostAoVolUniforms&    u           [[buffer(0)]],
    depth2d<float, access::read>   depth_tex   [[texture(0)]],
    depth2d<float, access::sample> shadow_tex  [[texture(1)]],
    texture2d<half, access::write> out_vol     [[texture(2)]],
    sampler                        shadow_samp [[sampler(0)]],
    uint2                          gid         [[thread_position_in_grid]]
) {
    uint out_w = out_vol.get_width();
    uint out_h = out_vol.get_height();
    if (gid.x >= out_w || gid.y >= out_h) {
        return;
    }

    float vol_intensity = max(u.sun_color_intensity.w, 0.0f);
    float fog_density   = max(u.vol_params.x, 0.0f);
    if (vol_intensity <= 1e-5f || fog_density <= 1e-7f) {
        out_vol.write(half4(0.0h, 0.0h, 0.0h, 1.0h), gid);
        return;
    }

    uint full_w = max(depth_tex.get_width(), 1u);
    uint full_h = max(depth_tex.get_height(), 1u);
    float2 full_res = float2(float(full_w), float(full_h));

    float2 uv = (float2(gid) + 0.5f) / float2(float(out_w), float(out_h));
    uint2 fp = min(uint2(uv * full_res), uint2(full_w - 1u, full_h - 1u));

    float z_buf = depth_tex.read(fp);
    if (is_viewmodel_z(z_buf)) {
        out_vol.write(half4(0.0h, 0.0h, 0.0h, 1.0h), gid);
        return;
    }

    float2 nf = resolve_near_far(u.proj_params);
    float near_z = nf.x;
    float far_z  = nf.y;
    float z_lin  = (z_buf >= kSkyZBuf) ? far_z : vp_z_to_lin(z_buf, near_z, far_z);

    /* Convert linear view-space depth to exact ray distance along this pixel's ray. */
    float2 ndc = float2(uv.x * 2.0f - 1.0f, 1.0f - uv.y * 2.0f);
    float2 tan_half_fov = max(u.proj_params.xy, float2(1e-3f));
    float2 ndc_v = ndc * tan_half_fov;
    float t_scene = z_lin * sqrt(1.0f + dot(ndc_v, ndc_v));

    float max_dist = (u.vol_params.w > 1.0f) ? u.vol_params.w : 160.0f;
    float t_max    = min(t_scene, max_dist);
    float t_start  = min(max(near_z, 0.5f), t_max);
    float t_span   = t_max - t_start;
    if (t_span <= 0.05f) {
        out_vol.write(half4(0.0h, 0.0h, 0.0h, 1.0h), gid);
        return;
    }

    /* Reconstruct world-space ray (z_ndc = 0.5 keeps w well-conditioned). */
    float3 cam_pos = u.cam_pos_time.xyz;
    float4 wp_mid  = u.inv_view_proj * float4(ndc, 0.5f, 1.0f);
    float3 ray_dir = normalize(wp_mid.xyz / max(wp_mid.w, 1e-6f) - cam_pos);

    float3 sun_dir = normalize(u.sun_dir_water_y.xyz + float3(0.0f, 1e-6f, 0.0f));
    float  base_y  = u.sun_dir_water_y.w;
    float  h_fall  = (u.vol_params.y > 0.0f) ? u.vol_params.y : 0.065f;
    float  hg_g    = clamp((u.vol_params.z > 0.0f) ? u.vol_params.z : 0.72f, 0.0f, 0.92f);

    float cos_theta = clamp(dot(ray_dir, sun_dir), -1.0f, 1.0f);
    float phase = phase_hg(cos_theta, hg_g);
    float3 sun_scatter = u.sun_color_intensity.xyz * (phase * vol_intensity);

    /* Hoist shadow-matrix transform out of the loop: 1 float4 FMA per step. */
    float4 lp_origin = u.light_view_proj * float4(cam_pos, 1.0f);
    float4 lp_dir    = u.light_view_proj * float4(ray_dir, 0.0f);

    float2 jitter_coord = float2(gid);
    if ((u.frame_flags.y & POST_AOVOL_FLAG_TEMPORAL_JITTER) != 0u) {
        float t_off = float(u.frame_flags.x & 63u) * 5.588238f;
        jitter_coord += float2(t_off, t_off);
    }
    float jitter = ign(jitter_coord);

    float inv_steps = 1.0f / float(kVolSteps);
    float fade_lo   = max_dist * 0.82f;

    float accum_lit     = 0.0f;
    float transmittance = 1.0f;
    float t_lo          = t_start;

    for (uint i = 0u; i < kVolSteps; ++i) {
        float s_hi = float(i + 1u) * inv_steps;
        float t_hi = vol_stratum_t(s_hi, t_start, t_span);
        float dt   = t_hi - t_lo;
        float t    = mix(t_lo, t_hi, jitter);
        t_lo = t_hi;

        /* Exponential valley height fog + slight high-altitude floor for Orrery/peak shafts. */
        float wp_y = fma(ray_dir.y, t, cam_pos.y);
        float h    = max(wp_y - base_y, 0.0f);
        float density = fog_density * (exp(-h * h_fall) + 0.08f);

        /* Soft tail fade near max_dist prevents popping as camera moves. */
        float end_fade = 1.0f - smoothstep(fade_lo, max_dist, t);
        density *= end_fade;

        /* Single hardware 2x2 PCF shadow compare (matches bow.metal UV convention). */
        float4 lp = fma(lp_dir, float4(t), lp_origin);
        float3 l_ndc = lp.xyz / max(lp.w, 1e-5f);
        float2 s_uv  = float2(l_ndc.x * 0.5f + 0.5f, 0.5f - l_ndc.y * 0.5f);

        float sh = 1.0f;
        if (l_ndc.z > 0.0f && l_ndc.z < 1.0f &&
            s_uv.x > 0.0f && s_uv.x < 1.0f &&
            s_uv.y > 0.0f && s_uv.y < 1.0f) {
            float raw_sh = shadow_tex.sample_compare(shadow_samp, s_uv, l_ndc.z - 0.0008f, level(0));
            float2 edge = min(s_uv, 1.0f - s_uv);
            float edge_fade = smoothstep(0.01f, 0.10f, min(edge.x, edge.y));
            sh = mix(1.0f, raw_sh, edge_fade);
        }

        /* Energy-conserving analytical Beer-Lambert segment integration (Hillaire 2015). */
        float step_trans = exp(-density * dt);
        float integ = 1.0f - step_trans;
        accum_lit += transmittance * sh * integ;
        transmittance *= step_trans;
    }

    float3 inscatter = min(sun_scatter * accum_lit, float3(16.0f));
    out_vol.write(half4(half3(inscatter), half(saturate(transmittance))), gid);
}

/* ============================================================================
 * 4. Separable 5-Tap Depth-Aware Bilateral Volumetric Blur
 * ============================================================================ */

static inline float read_vol_depth_clamped(
    depth2d<float, access::read> depth_tex,
    uint2 vol_coord,
    float2 inv_vol_res,
    float2 full_res,
    uint2 full_max,
    float near_z,
    float far_z,
    float max_dist
) {
    float2 uv = (float2(vol_coord) + 0.5f) * inv_vol_res;
    uint2 fp = min(uint2(uv * full_res), full_max);
    float zb = depth_tex.read(fp);
    if (is_viewmodel_z(zb)) {
        return -1.0f;
    }
    if (zb >= kSkyZBuf) {
        return max_dist;
    }
    /* Clamp to max_dist so sky & distant ridges (>160 m) blur smoothly with no seam. */
    return min(vp_z_to_lin(zb, near_z, far_z), max_dist);
}

kernel void vol_blur_cs(
    constant PostAoVolUniforms&    u         [[buffer(0)]],
    constant int2&                 dir       [[buffer(1)]],
    texture2d<half, access::read>  in_vol    [[texture(0)]],
    depth2d<float, access::read>   depth_tex [[texture(1)]],
    texture2d<half, access::write> out_vol   [[texture(2)]],
    uint2                          gid       [[thread_position_in_grid]]
) {
    uint w = out_vol.get_width();
    uint h = out_vol.get_height();
    if (gid.x >= w || gid.y >= h) {
        return;
    }

    uint full_w = max(depth_tex.get_width(), 1u);
    uint full_h = max(depth_tex.get_height(), 1u);
    float2 full_res    = float2(float(full_w), float(full_h));
    uint2  full_max    = uint2(full_w - 1u, full_h - 1u);
    float2 inv_vol_res = 1.0f / float2(float(w), float(h));

    float2 nf = resolve_near_far(u.proj_params);
    float max_dist = (u.vol_params.w > 1.0f) ? u.vol_params.w : 160.0f;

    float z_c = read_vol_depth_clamped(depth_tex, gid, inv_vol_res, full_res, full_max, nf.x, nf.y, max_dist);
    if (z_c < 0.0f) {
        out_vol.write(half4(0.0h, 0.0h, 0.0h, 1.0h), gid);
        return;
    }

    float inv_tol = 1.0f / max(z_c * 0.08f, 0.25f);
    int2 p = int2(gid);
    int2 max_c = int2(int(w) - 1, int(h) - 1);

    float4 sum_v = float4(in_vol.read(gid)) * kVolBlurW[2];
    float  sum_w = kVolBlurW[2];

    for (int k = -2; k <= 2; ++k) {
        if (k == 0) {
            continue;
        }
        uint2 sc = uint2(clamp(p + dir * k, int2(0), max_c));
        float z_s = read_vol_depth_clamped(depth_tex, sc, inv_vol_res, full_res, full_max, nf.x, nf.y, max_dist);
        if (z_s < 0.0f) {
            continue; /* never bleed across bow viewmodel */
        }
        float r = (z_s - z_c) * inv_tol;
        float wt = kVolBlurW[k + 2] * exp2(-r * r);
        sum_v += float4(in_vol.read(sc)) * wt;
        sum_w += wt;
    }

    float4 res = sum_v / max(sum_w, 1e-5f);
    out_vol.write(half4(res), gid);
}