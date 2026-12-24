/*
 * bow v3 — Post-Scene VFX Shaders (P5 Distortion & P7 5-Mip Jimenez Bloom)
 *
 * Implements:
 *   - P5 half-res VfxDistorter VS/FS (540p, RGBA16Float, clear (0,0,0,1000),
 *     RGB = Add(One, One), A = Min):
 *       * VFX_DIST_SHOCKWAVE    : Friedlander blast shell
 *       * VFX_DIST_ANOMALY_LENS : Softened Schwarzschild / Kerr lensing
 *       * VFX_DIST_HEAT_HAZE    : Dual-octave scrolling zero-mean haze_noise
 *     Zero bleed behind foreground / viewmodel (returns identity (0,0,0,1000)).
 *   - P7 5-mip RG11B10Float Jimenez 2014 bloom:
 *       * 13-tap downsample (5-group Karis + scalar soft-knee on mip 0, clamp 16)
 *       * 3x3 tent upsample (additive One, One)
 *
 * ZERO discard_fragment(). Exact entry points/bindings match vfx_common.h §4.
 */

#include "vfx_common.h"

/* ============================================================================
 * 1. P5 — Half-Res Screen-Space Distortion (540p, RGB=Add, A=Min)
 * ============================================================================ */

struct DistortOut {
    float4 pos       [[position]];
    float2 local_m;                /* billboard-local offset in meters (+Y up) */
    float  z_lin     [[flat]];     /* center linear depth (m) */
    uint   dist_idx  [[flat]];
    uint   is_inside [[flat]];     /* 1 when camera is inside/near the sphere */
};

vertex DistortOut vfx_distort_vs(
    uint vid                                [[vertex_id]],
    uint iid                                [[instance_id]],
    constant VfxFrameGpu& frame             [[buffer(VFX_B_FRAME)]],
    device const VfxBatch* batch            [[buffer(VFX_B_BATCH)]]
) {
    DistortOut o;
    o.pos       = float4(0.0f, 0.0f, 2.0f, 1.0f);
    o.local_m   = float2(0.0f);
    o.z_lin     = 1000.0f;
    o.dist_idx  = iid;
    o.is_inside = 0u;

    uint cnt = min(batch->header.dist_count, VFX_MAX_DISTORTERS);
    if (iid >= cnt) return o;

    VfxDistorter d = batch->distorters[iid];
    if (d.radius <= 1e-3f || fabs(d.amp) <= 1e-6f) return o;

    float2 corner = float2(((vid & 1u) != 0u) ? 1.0f : -1.0f,
                           ((vid & 2u) != 0u) ? 1.0f : -1.0f);

    float3 center = float3(d.px, d.py, d.pz);
    float3 cam_pos = float3(frame.cam_x, frame.cam_y, frame.cam_z);
    float4x4 view_m = vfx_mat4_from_arr(frame.view_mat);
    float4x4 vp_m   = vfx_mat4_from_arr(frame.view_proj);

    float3 vc = (view_m * float4(center, 1.0f)).xyz;
    float z_lin = -vc.z;
    float cam_dist = length(center - cam_pos);
    float z_near = max(frame.near_z, kVfxNearZ);

    /* If camera is inside or grazing an expanding sphere, cover the screen cleanly */
    if (cam_dist <= d.radius * 1.12f + z_near) {
        o.pos       = float4(corner.x, corner.y, 0.001f, 1.0f);
        o.local_m   = corner * d.radius;
        o.z_lin     = max(z_lin, z_near);
        o.is_inside = 1u;
        return o;
    }

    if (z_lin <= z_near) return o;

    float3 cam_right = float3(view_m[0][0], view_m[1][0], view_m[2][0]);
    float3 cam_up    = float3(view_m[0][1], view_m[1][1], view_m[2][1]);
    float3 wp = center + (cam_right * corner.x + cam_up * corner.y) * d.radius;

    o.pos       = vp_m * float4(wp, 1.0f);
    o.local_m   = corner * d.radius;
    o.z_lin     = z_lin;
    o.is_inside = 0u;
    return o;
}

fragment half4 vfx_distort_fs(
    DistortOut in                           [[stage_in]],
    constant VfxFrameGpu& frame             [[buffer(VFX_B_FRAME)]],
    device const VfxBatch* batch            [[buffer(VFX_B_BATCH)]],
    depth2d<float, access::read> depth_tex  [[texture(VFX_T_DEPTH)]],
    texture2d<half> haze_tex                [[texture(VFX_T_HAZE)]],
    sampler lin_repeat                      [[sampler(VFX_S_LINEAR_REPEAT)]]
) {
    const half4 kIdentity = half4(0.0h, 0.0h, 0.0h, 1000.0h);

    VfxDistorter d = batch->distorters[in.dist_idx];
    float2 half_res = float2(float(max(frame.half_w, 1u)), float(max(frame.half_h, 1u)));
    float2 full_res = float2(float(max(frame.width, 1u)), float(max(frame.height, 1u)));
    float2 uv = in.pos.xy / half_res;
    uint2 fp = uint2(clamp(uv * full_res, float2(0.0f), full_res - 1.0f));

    /* Hard gate: never distort the bow viewmodel */
    float z_buf = depth_tex.read(fp);
    if (vfx_is_viewmodel_z(z_buf)) return kIdentity;
    float z_scene = vfx_vp_z_to_lin(z_buf);

    float aspect = (frame.aspect > 0.1f) ? frame.aspect : (full_res.x / full_res.y);
    float inv_aspect = 1.0f / max(aspect, 0.1f);

    float2 local_m = in.local_m;
    float z_dist = in.z_lin;
    float inside_fade = 1.0f;

    if (in.is_inside != 0u) {
        /* Compute closest-approach offset along the pixel's world ray for smooth pass-through */
        float3 cam_pos = float3(frame.cam_x, frame.cam_y, frame.cam_z);
        float3 center = float3(d.px, d.py, d.pz);
        float4x4 inv_vp = vfx_mat4_from_arr(frame.inv_view_proj);
        float4 rw = inv_vp * float4(uv.x * 2.0f - 1.0f, 1.0f - uv.y * 2.0f, 0.5f, 1.0f);
        float3 rd = normalize(rw.xyz / max(rw.w, 1e-5f) - cam_pos + float3(1e-6f));
        float3 oc = center - cam_pos;
        float t_ca = dot(oc, rd);
        float d2 = max(dot(oc, oc) - t_ca * t_ca, 0.0f);
        float r_ray = sqrt(d2);
        if (r_ray >= d.radius) return kIdentity;
        float2 scr_dir = float2((uv.x - 0.5f) * aspect, 0.5f - uv.y);
        float sd_len = length(scr_dir);
        local_m = (sd_len > 1e-4f) ? (scr_dir / sd_len) * r_ray : float2(0.0f);
        float cam_dist = length(oc);
        inside_fade = smoothstep(d.radius * 0.25f, d.radius * 1.10f, cam_dist);
        z_dist = max(t_ca, max(frame.near_z, kVfxNearZ));
    }

    float r = length(local_m);
    if (r >= d.radius) return kIdentity;

    /* Zero bleed behind foreground geometry (soft depth fade against z_scene) */
    float soft_m = max(d.soft_m, 0.25f);
    float soft = saturate((z_scene - z_dist) / soft_m) * inside_fade;
    if (soft <= 1e-4f) return kIdentity;

    float2 duv = float2(0.0f);
    float ca = 0.0f;

    if (d.kind == VFX_DIST_SHOCKWAVE) {
        /* Friedlander blast shell: f(x) = (1 - x) * exp(-x), x = (R - r) / w */
        float w = max(d.param_a, 0.15f);
        float x = (d.radius - r) / w;
        if (x > 4.5f) return kIdentity;
        float lead = smoothstep(0.0f, 0.18f, x);
        float tail = 1.0f - smoothstep(2.8f, 4.5f, x);
        float f = (1.0f - x) * exp(-x) * lead * tail;
        float2 dir = (r > 1e-4f) ? (local_m / r) : float2(0.0f);
        float2 dir_uv = float2(dir.x * inv_aspect, -dir.y);
        duv = dir_uv * (d.amp * f * soft);
        ca  = d.ca * fabs(f) * soft;
    } else if (d.kind == VFX_DIST_ANOMALY_LENS) {
        /* Softened Schwarzschild / Kerr gravitational lensing */
        float r_e = max(d.param_a, 0.20f);
        float r_soft = 0.42f * r_e;
        float u = r / d.radius;
        float win = 1.0f - u * u;
        win *= win;

        float mag = (r_e * r) / (r * r + r_soft * r_soft) * win;
        float2 rad = (r > 1e-4f) ? (local_m / r) : float2(0.0f);
        float2 tan_v = float2(-rad.y, rad.x);
        /* Inward UV pull bends sampled rays outward around the mass; Kerr adds swirl */
        float swirl = d.param_b * (r_e / (r + r_e));
        float2 defl = -rad + tan_v * swirl;
        float2 defl_uv = float2(defl.x * inv_aspect, -defl.y);
        duv = defl_uv * (d.amp * mag * soft);
        ca  = d.ca * mag * soft;
    } else {
        /* VFX_DIST_HEAT_HAZE: dual-octave scrolling zero-mean RG8Snorm haze_noise */
        float u = r / d.radius;
        float win = 1.0f - u * u;
        win *= win;
        float freq = (d.param_a > 1e-3f) ? d.param_a : 0.65f;
        float spd  = (d.param_b > 1e-3f) ? d.param_b : 1.40f;
        float2 off = float2(vfx_u01(vfx_pcg_hash(d.seed)),
                            vfx_u01(vfx_pcg_hash(d.seed ^ 0x9E3779B9u)));
        float2 uv0 = local_m * freq + float2(0.0f, -frame.time * spd) + off;
        float2 uv1 = local_m * (freq * 1.93f) + float2(frame.time * spd * 0.31f, -frame.time * spd * 1.57f) - off;
        float2 h0 = float2(haze_tex.sample(lin_repeat, uv0).rg);
        float2 h1 = float2(haze_tex.sample(lin_repeat, uv1).rg);
        float2 n = h0 * 0.65f + h1 * 0.35f;
        duv = float2(n.x * inv_aspect, n.y) * (d.amp * win * soft);
        ca  = d.ca * win * soft * 0.25f;
    }

    duv = clamp(duv, float2(-0.12f), float2(0.12f));
    ca  = clamp(ca, 0.0f, 0.5f);

    if (dot(duv, duv) <= 1e-10f && ca <= 1e-5f) return kIdentity;
    return half4(half(duv.x), half(duv.y), half(ca), half(min(z_dist, 1000.0f)));
}

/* ============================================================================
 * 2. P7 — 5-Mip RG11B10Float Jimenez 2014 Bloom (13-Tap Down + 3x3 Tent Up)
 * ============================================================================ */

struct BloomOut {
    float4 pos [[position]];
    float2 uv;
};

vertex BloomOut vfx_bloom_vs(uint vid [[vertex_id]]) {
    float2 uv = float2(float((vid << 1u) & 2u), float(vid & 2u));
    BloomOut o;
    o.pos = float4(uv.x * 2.0f - 1.0f, 1.0f - uv.y * 2.0f, 0.0f, 1.0f);
    o.uv  = uv;
    return o;
}

inline float vfx_karis_weight(float3 c) {
    float luma = dot(c, float3(0.2126f, 0.7152f, 0.0722f));
    return 1.0f / (1.0f + max(luma, 0.0f));
}

inline float3 vfx_soft_knee(float3 c, float threshold, float knee) {
    float br = max(c.r, max(c.g, c.b));
    float k = max(knee, 1e-5f);
    float rq = clamp(br - threshold + k, 0.0f, 2.0f * k);
    rq = (rq * rq) / (4.0f * k + 1e-5f);
    float contrib = max(rq, br - threshold) / max(br, 1e-5f);
    return c * max(contrib, 0.0f);
}

fragment half4 vfx_bloom_down_fs(
    BloomOut in                             [[stage_in]],
    constant VfxBloomParams& p              [[buffer(VFX_B_PARAMS)]],
    texture2d<half> src                     [[texture(VFX_T_SRC)]],
    sampler lin_clamp                       [[sampler(VFX_S_LINEAR_CLAMP)]]
) {
    float2 uv = in.uv;
    float2 d = float2(p.inv_w, p.inv_h);
    float cmax = (p.mip == 0u) ? ((p.clamp_max > 0.0f) ? p.clamp_max : 16.0f) : 64.0f;

    /* Jimenez 13-tap bilinear pattern */
    float3 a  = clamp(float3(src.sample(lin_clamp, uv + float2(-2.0f, -2.0f) * d).rgb), 0.0f, cmax);
    float3 b  = clamp(float3(src.sample(lin_clamp, uv + float2( 0.0f, -2.0f) * d).rgb), 0.0f, cmax);
    float3 c  = clamp(float3(src.sample(lin_clamp, uv + float2( 2.0f, -2.0f) * d).rgb), 0.0f, cmax);
    float3 d0 = clamp(float3(src.sample(lin_clamp, uv + float2(-2.0f,  0.0f) * d).rgb), 0.0f, cmax);
    float3 e  = clamp(float3(src.sample(lin_clamp, uv).rgb),                            0.0f, cmax);
    float3 f  = clamp(float3(src.sample(lin_clamp, uv + float2( 2.0f,  0.0f) * d).rgb), 0.0f, cmax);
    float3 g  = clamp(float3(src.sample(lin_clamp, uv + float2(-2.0f,  2.0f) * d).rgb), 0.0f, cmax);
    float3 h  = clamp(float3(src.sample(lin_clamp, uv + float2( 0.0f,  2.0f) * d).rgb), 0.0f, cmax);
    float3 i  = clamp(float3(src.sample(lin_clamp, uv + float2( 2.0f,  2.0f) * d).rgb), 0.0f, cmax);
    float3 j  = clamp(float3(src.sample(lin_clamp, uv + float2(-1.0f, -1.0f) * d).rgb), 0.0f, cmax);
    float3 k  = clamp(float3(src.sample(lin_clamp, uv + float2( 1.0f, -1.0f) * d).rgb), 0.0f, cmax);
    float3 l  = clamp(float3(src.sample(lin_clamp, uv + float2(-1.0f,  1.0f) * d).rgb), 0.0f, cmax);
    float3 m  = clamp(float3(src.sample(lin_clamp, uv + float2( 1.0f,  1.0f) * d).rgb), 0.0f, cmax);

    float3 g0 = (a + b + d0 + e) * 0.25f;
    float3 g1 = (b + c + e + f)  * 0.25f;
    float3 g2 = (d0 + e + g + h) * 0.25f;
    float3 g3 = (e + f + h + i)  * 0.25f;
    float3 g4 = (j + k + l + m)  * 0.25f;

    float3 out_col;
    if (p.mip == 0u) {
        /* Mip 0 -> 1: scalar soft-knee + 5-group Karis average (anti-firefly) */
        g0 = vfx_soft_knee(g0, p.threshold, p.knee);
        g1 = vfx_soft_knee(g1, p.threshold, p.knee);
        g2 = vfx_soft_knee(g2, p.threshold, p.knee);
        g3 = vfx_soft_knee(g3, p.threshold, p.knee);
        g4 = vfx_soft_knee(g4, p.threshold, p.knee);

        float w0 = 0.125f * vfx_karis_weight(g0);
        float w1 = 0.125f * vfx_karis_weight(g1);
        float w2 = 0.125f * vfx_karis_weight(g2);
        float w3 = 0.125f * vfx_karis_weight(g3);
        float w4 = 0.500f * vfx_karis_weight(g4);
        float w_sum = max(w0 + w1 + w2 + w3 + w4, 1e-5f);
        out_col = (g0 * w0 + g1 * w1 + g2 * w2 + g3 * w3 + g4 * w4) / w_sum;
    } else {
        out_col = g4 * 0.5f + (g0 + g1 + g2 + g3) * 0.125f;
    }

    return half4(half3(max(out_col, float3(0.0f))), 1.0h);
}

fragment half4 vfx_bloom_up_fs(
    BloomOut in                             [[stage_in]],
    constant VfxBloomParams& p              [[buffer(VFX_B_PARAMS)]],
    texture2d<half> src                     [[texture(VFX_T_SRC)]],
    sampler lin_clamp                       [[sampler(VFX_S_LINEAR_CLAMP)]]
) {
    float2 uv = in.uv;
    float2 d = float2(p.inv_w, p.inv_h);

    /* 3x3 tent filter (weights 1,2,1 / 2,4,2 / 1,2,1, sum = 16) */
    float3 s = float3(0.0f);
    s += float3(src.sample(lin_clamp, uv + float2(-d.x, -d.y)).rgb);
    s += float3(src.sample(lin_clamp, uv + float2(0.0f, -d.y)).rgb) * 2.0f;
    s += float3(src.sample(lin_clamp, uv + float2( d.x, -d.y)).rgb);

    s += float3(src.sample(lin_clamp, uv + float2(-d.x, 0.0f)).rgb) * 2.0f;
    s += float3(src.sample(lin_clamp, uv).rgb)                      * 4.0f;
    s += float3(src.sample(lin_clamp, uv + float2( d.x, 0.0f)).rgb) * 2.0f;

    s += float3(src.sample(lin_clamp, uv + float2(-d.x,  d.y)).rgb);
    s += float3(src.sample(lin_clamp, uv + float2(0.0f,  d.y)).rgb) * 2.0f;
    s += float3(src.sample(lin_clamp, uv + float2( d.x,  d.y)).rgb);

    float3 out_col = max(s * (1.0f / 16.0f) * p.weight, float3(0.0f));
    return half4(half3(out_col), 1.0h);
}
