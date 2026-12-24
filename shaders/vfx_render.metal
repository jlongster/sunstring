/*
 * bow v3 — Particle Raster Shaders (P1 / P2 / P4)
 *
 * Implements:
 *   - A2 velocity-stretched 3D capsule-SDF sparks (P2 trans, PMA/additive)
 *   - A3 8-vert octagonal 6-way lit soft puffs (P4 540p, PMA, no depth att)
 *   - A4 opaque instanced 3D mesh shards/crystals/rocks/leaves + shadow VS (P1/P2)
 *   - A5 vertex-pulled RMF centripetal Catmull-Rom ribbons (P2 trans, K=2, v=6)
 *   - A5 lightning BoltSeg32 tapered capsule-SDF quads (P2 trans, v=4)
 *
 * Invariants:
 *   - ZERO discard_fragment() anywhere (sprites fade RGB/A to 0; A4 is 100% opaque).
 *   - A4 writes _hdrTex.a = 0.0h; A2/A5 are drawn with RGB-only writeMask.
 *   - Exact entry-point names and binding indices match vfx_common.h §4.
 */

#include "vfx_common.h"

/* ============================================================================
 * Shared Local Constants & Helpers
 * ============================================================================ */

constant float3 kVfxSunColor = float3(3.25f, 1.98f, 0.92f);
constant float3 kVfxSkyColor = float3(0.22f, 0.14f, 0.20f);
constant float3 kVfxGndColor = float3(0.18f, 0.10f, 0.06f);

/* Regular octagon circumscribing the unit disk, strictly inside [-1, 1]^2.
 * TriangleStrip order (all 6 triangles strictly CCW, area = 3.3137 vs 4.0). */
constant float kOctS = 0.41421356f; /* tan(pi / 8) */
constant float2 kOctVerts[8] = {
    float2(-kOctS,  1.0f),
    float2(-1.0f,   kOctS),
    float2( kOctS,  1.0f),
    float2(-1.0f,  -kOctS),
    float2( 1.0f,   kOctS),
    float2(-kOctS, -1.0f),
    float2( 1.0f,  -kOctS),
    float2( kOctS, -1.0f),
};

inline float3 vfx_hemi_ambient(float3 n) {
    return mix(kVfxGndColor, kVfxSkyColor, saturate(n.y * 0.5f + 0.5f));
}

inline float4 vfx_eval_fog(float3 wp, float3 cam_pos, float3 sun_dir) {
    float3 to_p = wp - cam_pos;
    float dist = length(to_p);
    float3 rd = to_p / max(dist, 1e-4f);

    float d_fog = 1.0f - exp(-pow(max(dist - 20.0f, 0.0f) * 0.0038f, 1.35f));
    float h_factor = exp(-max(wp.y - 0.5f, 0.0f) * 0.062f);
    float h_fog = (1.0f - exp(-max(dist - 24.0f, 0.0f) * 0.0040f)) * h_factor * 0.34f;
    float fog = clamp(d_fog * 0.80f + h_fog, 0.0f, 0.86f);

    float sun_amt = max(dot(rd, sun_dir), 0.0f);
    float3 cool_haze = float3(0.26f, 0.17f, 0.23f);
    float3 warm_haze = float3(1.18f, 0.60f, 0.24f);
    float3 fog_col = mix(cool_haze, warm_haze, pow(sun_amt, 2.2f) * 0.78f + 0.14f);
    return float4(fog_col, fog);
}

inline float vfx_shadow_1tap(
    depth2d<float> shadow_tex,
    sampler shadow_cmp,
    float4x4 light_vp,
    float3 wp,
    float3 bias_dir,
    float bias_m
) {
    float4 lp = light_vp * float4(wp + bias_dir * bias_m, 1.0f);
    float3 ndc = lp.xyz / max(lp.w, 1e-5f);
    float2 uv = float2(ndc.x * 0.5f + 0.5f, 0.5f - ndc.y * 0.5f);
    if (ndc.z <= 0.0f || ndc.z >= 1.0f ||
        uv.x <= 0.0f || uv.x >= 1.0f || uv.y <= 0.0f || uv.y >= 1.0f) {
        return 1.0f;
    }
    float sh = shadow_tex.sample_compare(shadow_cmp, uv, ndc.z - 0.0008f);
    float2 edge = min(uv, 1.0f - uv);
    float fade = smoothstep(0.01f, 0.09f, min(edge.x, edge.y));
    return mix(1.0f, sh, fade);
}

inline float vfx_shadow_pcf3x3(
    depth2d<float> shadow_tex,
    sampler shadow_cmp,
    float4x4 light_vp,
    float3 wp,
    float3 n,
    float3 sun_dir
) {
    float ndl = saturate(dot(n, sun_dir));
    float3 biased = wp + n * (0.09f + (1.0f - ndl) * 0.16f);
    float4 lp = light_vp * float4(biased, 1.0f);
    float3 ndc = lp.xyz / max(lp.w, 1e-5f);
    float2 uv = float2(ndc.x * 0.5f + 0.5f, 0.5f - ndc.y * 0.5f);
    if (ndc.z <= 0.0f || ndc.z >= 1.0f ||
        uv.x <= 0.0f || uv.x >= 1.0f || uv.y <= 0.0f || uv.y >= 1.0f) {
        return 1.0f;
    }
    float z = ndc.z - 0.0006f;
    const float texel = 1.0f / 2048.0f;
    float sum = 0.0f;
    for (int dy = -1; dy <= 1; ++dy) {
        for (int dx = -1; dx <= 1; ++dx) {
            sum += shadow_tex.sample_compare(shadow_cmp, uv + float2(float(dx), float(dy)) * texel, z);
        }
    }
    float sh = sum * (1.0f / 9.0f);
    float2 edge = min(uv, 1.0f - uv);
    float fade = smoothstep(0.01f, 0.09f, min(edge.x, edge.y));
    return mix(1.0f, sh, fade);
}

/* Clip a view-space segment [va, vb] (RH, camera looks down -Z) against z <= -z_near.
 * Returns false if completely behind the near plane. */
inline bool vfx_clip_seg_near(thread float3& va, thread float3& vb, float z_near,
                              thread float& ta, thread float& tb) {
    float zc = -z_near;
    bool a_in = (va.z <= zc);
    bool b_in = (vb.z <= zc);
    ta = 0.0f;
    tb = 1.0f;
    if (!a_in && !b_in) return false;
    if (!a_in) {
        float t = (zc - va.z) / (vb.z - va.z);
        va = mix(va, vb, saturate(t));
        ta = saturate(t);
    } else if (!b_in) {
        float t = (zc - va.z) / (vb.z - va.z);
        vb = mix(va, vb, saturate(t));
        tb = saturate(t);
    }
    return true;
}

/* Henyey-Greenstein phase function (multiplied by 4*pi so isotropic == 1.0). */
inline float vfx_hg_4pi(float cos_theta, float g) {
    float g2 = g * g;
    float denom = max(1.0f + g2 - 2.0f * g * cos_theta, 1e-3f);
    return (1.0f - g2) / (denom * sqrt(denom));
}

/* Karis windowed inverse-square attenuation for VfxProxyLight. */
inline float vfx_light_atten(float dist2, float inv_r, float src_r) {
    float d2_r2 = dist2 * inv_r * inv_r;
    float w = saturate(1.0f - d2_r2 * d2_r2);
    return (w * w) / (dist2 + max(src_r * src_r, 0.04f));
}

/* ============================================================================
 * 1. A2 — Velocity-Stretched 3D Capsule-SDF Sparks (P2 Transparent)
 * ============================================================================ */

struct A2SparkOut {
    float4 pos      [[position]];
    float2 local_px [[center_no_perspective]]; /* x in [-rq, len+rq], y in [-rq, +rq] */
    float4 len_r    [[flat]];                  /* x=len_px, y=r_draw_px, z=r_quad_px, w=u_age */
    float3 color    [[flat]];                  /* flux-conserved linear HDR RGB */
};

vertex A2SparkOut vfx_a2_spark_vs(
    uint vid                                [[vertex_id]],
    uint iid                                [[instance_id]],
    constant VfxFrameGpu& frame             [[buffer(VFX_B_FRAME)]],
    device const Spark32* sparks            [[buffer(VFX_B_A2_OUT)]]
) {
    A2SparkOut o;
    o.pos      = float4(0.0f, 0.0f, 2.0f, 1.0f);
    o.local_px = float2(0.0f);
    o.len_r    = float4(0.0f, 1.0f, 1.0f, 1.0f);
    o.color    = float3(0.0f);

    if (iid >= VFX_A2_CAP) return o;

    Spark32 s = sparks[iid];
    half2 age_il = as_type<half2>(s.pos_age.w);
    float age = float(age_il.x);
    float inv_life = float(age_il.y);
    float u_age = age * inv_life;
    float hw = float(s.vel_width.w);
    if (age < 0.0f || inv_life <= 0.0f || u_age >= 1.0f || hw <= 1e-5f) return o;

    float3 pos = s.pos_age.xyz;
    float3 vel = float3(s.vel_width.xyz);
    float stretch = clamp(float(as_type<half>(ushort(s.stretch_meta & 0xFFFFu))), 0.0f, 0.30f);
    uint seed = (s.stretch_meta >> 24u) & 0xFFu;

    /* Tail (A) -> Head (B) in world space, then view space */
    float4x4 view_m = vfx_mat4_from_arr(frame.view_mat);
    float4x4 proj_m = vfx_mat4_from_arr(frame.proj_mat);
    float3 pa_w = pos - vel * stretch;
    float3 pb_w = pos;
    float3 va = (view_m * float4(pa_w, 1.0f)).xyz;
    float3 vb = (view_m * float4(pb_w, 1.0f)).xyz;

    float z_near = max(frame.near_z, kVfxNearZ) * 1.05f;
    float ta = 0.0f, tb = 1.0f;
    if (!vfx_clip_seg_near(va, vb, z_near, ta, tb)) return o;

    float4 ca = proj_m * float4(va, 1.0f);
    float4 cb = proj_m * float4(vb, 1.0f);
    float2 ndc_a = ca.xy / max(ca.w, 1e-4f);
    float2 ndc_b = cb.xy / max(cb.w, 1e-4f);

    float2 half_res = 0.5f * float2(float(max(frame.width, 1u)), float(max(frame.height, 1u)));
    float2 inv_half_res = 1.0f / half_res;
    float2 pa_px = ndc_a * half_res;
    float2 pb_px = ndc_b * half_res;
    float2 d_px = pb_px - pa_px;
    float len_px = length(d_px);

    float2 tang = (len_px > 1e-3f) ? (d_px / len_px) : float2(1.0f, 0.0f);
    float2 norm = float2(-tang.y, tang.x);

    /* Shrink slightly over lifetime; compute true vs clamped pixel half-width */
    float z_mid = 0.5f * (max(-va.z, z_near) + max(-vb.z, z_near));
    float px_per_m = half_res.y * fabs(proj_m[1][1]) / z_mid;
    float hw_cur = hw * mix(1.0f, 0.35f, u_age * u_age);
    float r_true_px = hw_cur * px_per_m;
    float r_draw_px = clamp(r_true_px, 0.85f, 22.0f);
    float r_quad_px = r_draw_px * 1.75f + 0.65f;

    /* Flux conservation: sub-pixel widening dims proportionally; long streaks soften gently */
    float flux = min(r_true_px / max(r_draw_px, 1e-4f), 1.0f);
    float area_true = 2.0f * r_true_px * (r_true_px + 0.25f * len_px);
    float area_draw = 2.0f * r_draw_px * (r_draw_px + 0.25f * len_px);
    flux = clamp(mix(flux, area_true / max(area_draw, 1e-4f), 0.5f), 0.04f, 1.0f);
    flux *= clamp(1.0f / (1.0f + 0.008f * len_px), 0.45f, 1.0f);

    /* TriangleStrip 0..3: (tail,-), (head,-), (tail,+), (head,+) */
    float is_head = float(vid & 1u);
    float side = ((vid & 2u) != 0u) ? 1.0f : -1.0f;
    float end_sgn = is_head * 2.0f - 1.0f;

    float2 off_px = tang * (end_sgn * r_quad_px) + norm * (side * r_quad_px);
    float4 c_end = (is_head > 0.5f) ? cb : ca;
    c_end.xy += (off_px * inv_half_res) * c_end.w;

    float fade_in = smoothstep(0.0f, 0.04f, u_age);
    float fade_out = 1.0f - u_age * u_age;
    float near_fade = smoothstep(0.16f, 0.60f, z_mid);
    float twinkle = 0.86f + 0.14f * sin(frame.time * 19.0f + float(seed) * 0.73f);

    float3 emit = vfx_unpack_rgb9e5(s.emit_rgb9e5);
    /* Remap legacy cyan-blue vortex/orrery death sparks into eclipse blood-crimson/ember */
    if (emit.b > emit.r * 1.6f && emit.g > emit.r * 1.2f) {
        float pk = max(emit.b, emit.g);
        emit = float3(pk * 1.05f, pk * 0.20f, pk * 0.08f);
    }
    /* Subtle cooling shift from white-hot to deeper crimson-amber late in life */
    float3 cool = mix(float3(1.0f), float3(1.0f, 0.42f, 0.14f), smoothstep(0.45f, 1.0f, u_age));

    o.pos      = c_end;
    o.local_px = float2(is_head * len_px + end_sgn * r_quad_px, side * r_quad_px);
    o.len_r    = float4(len_px, r_draw_px, r_quad_px, u_age);
    o.color    = emit * cool * (flux * fade_in * fade_out * near_fade * twinkle);
    return o;
}

fragment half4 vfx_a2_spark_fs(
    A2SparkOut in                           [[stage_in]],
    constant VfxFrameGpu& frame             [[buffer(VFX_B_FRAME)]]
) {
    (void)frame;
    float len_px = in.len_r.x;
    float r_draw = in.len_r.y;
    float r_quad = in.len_r.z;

    float cx = clamp(in.local_px.x, 0.0f, len_px);
    float h = (len_px > 1e-3f) ? (cx / len_px) : 1.0f;
    float2 q = float2(in.local_px.x - cx, in.local_px.y);
    float dist = length(q);

    /* Comet taper: slightly narrower at tail, full radius at head */
    float r_here = r_draw * mix(0.45f, 1.0f, h);
    float rn = dist / max(r_here, 1e-3f);

    float core = exp2(-3.6f * rn * rn);
    float halo = exp2(-1.05f * rn * rn) * 0.42f;
    float win  = 1.0f - smoothstep(r_quad * 0.68f, r_quad, dist);
    float along = mix(0.30f, 1.15f, h);

    float3 base = in.color;
    float lum = max(base.r, max(base.g, base.b));
    float3 hot = mix(base, float3(lum) * float3(1.0f, 0.86f, 0.62f), 0.28f * (1.0f - 0.5f * in.len_r.w));
    float3 rgb = (hot * core * 0.90f + base * halo * 0.72f) * (win * along);
    float  mc  = max(rgb.r, max(rgb.g, rgb.b));
    rgb *= (5.0f / (5.0f + mc));

    /* Additive inside PMA (One, OneMinusSrcAlpha); writeMask is RGB-only. */
    return half4(half3(clamp(rgb, 0.0f, 16.0f)), 0.0h);
}

/* ============================================================================
 * 2. A3 — 8-Vert Octagonal 6-Way Lit Soft Puffs (P4 540p, No Depth Att)
 * ============================================================================ */

struct A3PuffOut {
    float4 pos          [[position]];
    float2 uv;
    float  z_lin;
    float3 L_ts         [[flat]];
    float3 up_ts        [[flat]];
    float3 loc_L_ts     [[flat]];
    float3 loc_rgb      [[flat]];
    float3 albedo       [[flat]];
    float3 emit_rgb     [[flat]];
    float4 fog_col_amt  [[flat]];
    float4 params0      [[flat]]; /* x=u_age, y=heat, z=opacity, w=near_fade */
    float4 params1      [[flat]]; /* x=soft_range_m, y=sun_sh_phase, z=seed_u, w=seed_v */
    uint   slice        [[flat]];
    uint   ramp_arch    [[flat]]; /* ramp:4 | arch:4 */
};

vertex A3PuffOut vfx_a3_puff_vs(
    uint vid                                [[vertex_id]],
    uint iid                                [[instance_id]],
    constant VfxFrameGpu& frame             [[buffer(VFX_B_FRAME)]],
    device const VfxBatch* batch            [[buffer(VFX_B_BATCH)]],
    device const Puff48* puffs              [[buffer(VFX_B_A3)]],
    device const uint* a3_keys              [[buffer(VFX_B_A3_KEYS_A)]],
    depth2d<float> shadow_tex               [[texture(VFX_T_SHADOW)]],
    sampler shadow_cmp                      [[sampler(VFX_S_SHADOW_CMP)]]
) {
    A3PuffOut o;
    o.pos         = float4(0.0f, 0.0f, 2.0f, 1.0f);
    o.uv          = float2(0.5f);
    o.z_lin       = 1000.0f;
    o.L_ts        = float3(0.0f, 1.0f, 0.0f);
    o.up_ts       = float3(0.0f, 1.0f, 0.0f);
    o.loc_L_ts    = float3(0.0f, 0.0f, 1.0f);
    o.loc_rgb     = float3(0.0f);
    o.albedo      = float3(0.5f);
    o.emit_rgb    = float3(0.0f);
    o.fog_col_amt = float4(0.0f);
    o.params0     = float4(1.0f, 0.0f, 0.0f, 0.0f);
    o.params1     = float4(1.0f, 0.0f, 0.0f, 0.0f);
    o.slice       = 0u;
    o.ramp_arch   = 0u;

    if (iid >= VFX_A3_CAP) return o;
    uint key = a3_keys[iid];
    if ((key >> 16u) == 0xFFFFu) return o;
    uint slot = key & 0xFFFFu;
    if (slot >= VFX_A3_CAP) return o;

    Puff48 p = puffs[slot];
    half2 age_il = as_type<half2>(p.pos_age.w);
    float age = float(age_il.x);
    float inv_life = float(age_il.y);
    float u_age = age * inv_life;
    float rad = float(p.vel_rad.w);
    float opacity = float(p.rot_ang_op_heat.z);
    if (age < 0.0f || inv_life <= 0.0f || u_age >= 1.0f || rad <= 1e-4f || opacity <= 1e-4f) {
        return o;
    }

    float3 center = p.pos_age.xyz;
    float4x4 view_m = vfx_mat4_from_arr(frame.view_mat);
    float4x4 vp_m   = vfx_mat4_from_arr(frame.view_proj);
    float4x4 lvp_m  = vfx_mat4_from_arr(frame.light_view_proj);

    float3 vc = (view_m * float4(center, 1.0f)).xyz;
    float z_lin = -vc.z;
    if (z_lin <= max(frame.near_z, kVfxNearZ)) return o;

    float3 cam_right = float3(view_m[0][0], view_m[1][0], view_m[2][0]);
    float3 cam_up    = float3(view_m[0][1], view_m[1][1], view_m[2][1]);
    float3 cam_fwd   = -float3(view_m[0][2], view_m[1][2], view_m[2][2]);

    float rot = float(p.rot_ang_op_heat.x);
    float cr = cos(rot);
    float sr = sin(rot);
    float3 right_r = cam_right * cr + cam_up * sr;
    float3 up_r    = -cam_right * sr + cam_up * cr;
    float3 to_cam_b = -cam_fwd; /* +Z of 6-way lightmap faces camera */

    float2 oct = kOctVerts[vid & 7u];
    float3 wp = center + (right_r * oct.x + up_r * oct.y) * rad;

    float3 cam_pos = float3(frame.cam_x, frame.cam_y, frame.cam_z);
    float3 sun_dir = normalize(float3(frame.sun_x, frame.sun_y, frame.sun_z) + float3(1e-6f));
    float3 view_rd = normalize(center - cam_pos + float3(1e-6f));

    /* Dual-lobe HG (g = -0.25 back, +0.65 forward) */
    float cos_th = dot(view_rd, sun_dir);
    float phase = mix(vfx_hg_4pi(cos_th, -0.25f), vfx_hg_4pi(cos_th, 0.65f), 0.70f);
    phase = clamp(phase, 0.35f, 3.2f);

    /* 1-tap shadow at puff center */
    float sh = vfx_shadow_1tap(shadow_tex, shadow_cmp, lvp_m, center, sun_dir, 0.25f * rad);

    /* Dominant local proxy lights (Orrery core + aux slots 0..3) */
    uint lcnt = min(batch->header.light_count, 4u);
    float3 loc_rgb = float3(0.0f);
    float3 loc_dir_w = float3(0.0f, 1.0f, 0.0f);
    float  loc_w_sum = 0.0f;
    for (uint i = 0u; i < lcnt; ++i) {
        VfxProxyLight pl = batch->lights[i];
        float3 dl = float3(pl.px, pl.py, pl.pz) - center;
        float d2 = dot(dl, dl);
        float att = vfx_light_atten(d2, pl.inv_r, pl.src_radius);
        if (att > 1e-4f) {
            float3 c = float3(pl.r, pl.g, pl.b) * att;
            float w = max(c.r, max(c.g, c.b));
            loc_rgb += c;
            loc_dir_w += (dl * rsqrt(max(d2, 1e-4f))) * w;
            loc_w_sum += w;
        }
    }
    if (loc_w_sum > 1e-4f) {
        loc_dir_w = normalize(loc_dir_w);
    }

    uint arch = min(p.meta & 0xFu, VFX_SIXWAY_ARCHS - 1u);
    uint frame_u8 = (p.meta >> 4u) & 0xFFu;
    uint f_idx = (frame_u8 < VFX_SIXWAY_FRAMES) ? frame_u8 : (frame_u8 >> 5u);
    uint ramp = min((p.meta >> 12u) & 0xFu, VFX_RAMP_H - 1u);
    uint seed = p.seed_sh & 0xFFFFu;

    float4 alb = vfx_unpack_rgba8(p.albedo_rgba8);
    float life_in = smoothstep(0.0f, 0.08f, u_age);
    float near_fade = smoothstep(0.25f, 1.35f + 0.35f * rad, z_lin);
    float soft_range = clamp(rad * 0.80f, 0.25f, 3.2f);

    o.pos         = vp_m * float4(wp, 1.0f);
    o.uv          = float2(oct.x * 0.5f + 0.5f, 0.5f - oct.y * 0.5f);
    o.z_lin       = z_lin;
    o.L_ts        = float3(dot(sun_dir, right_r), dot(sun_dir, up_r), dot(sun_dir, to_cam_b));
    o.up_ts       = float3(right_r.y, up_r.y, to_cam_b.y);
    o.loc_L_ts    = float3(dot(loc_dir_w, right_r), dot(loc_dir_w, up_r), dot(loc_dir_w, to_cam_b));
    o.loc_rgb     = min(loc_rgb, float3(12.0f));
    o.albedo      = alb.rgb;
    o.emit_rgb    = vfx_unpack_rgb9e5(p.emit_rgb9e5);
    o.fog_col_amt = vfx_eval_fog(center, cam_pos, sun_dir);
    o.params0     = float4(u_age, saturate(float(p.rot_ang_op_heat.w)), opacity * alb.a * life_in, near_fade);
    o.params1     = float4(soft_range, mix(0.18f, 1.0f, sh) * phase,
                           vfx_u01(vfx_pcg_hash(seed)),
                           vfx_u01(vfx_pcg_hash(seed ^ 0xA511E9B3u)));
    o.slice       = arch * VFX_SIXWAY_FRAMES + f_idx;
    o.ramp_arch   = ramp | (arch << 4u);
    return o;
}

fragment half4 vfx_a3_puff_fs(
    A3PuffOut in                            [[stage_in]],
    constant VfxFrameGpu& frame             [[buffer(VFX_B_FRAME)]],
    device const VfxBatch* batch            [[buffer(VFX_B_BATCH)]],
    texture2d<half> half_lin_z              [[texture(VFX_T_HALF_LIN_Z)]],
    texture2d_array<half> sixway_pos        [[texture(VFX_T_SIXWAY_POS)]],
    texture2d_array<half> sixway_neg        [[texture(VFX_T_SIXWAY_NEG)]],
    texture2d<half> detail_tex              [[texture(VFX_T_DETAIL)]],
    texture2d<half> ramp_tex                [[texture(VFX_T_RAMP)]],
    sampler lin_clamp                       [[sampler(VFX_S_LINEAR_CLAMP)]],
    sampler lin_repeat                      [[sampler(VFX_S_LINEAR_REPEAT)]],
    sampler pt_clamp                        [[sampler(VFX_S_POINT_CLAMP)]]
) {
    (void)batch;

    /* Soft-particle fade against half-res linear depth (no discard_fragment) */
    float2 inv_half = 1.0f / float2(float(max(frame.half_w, 1u)), float(max(frame.half_h, 1u)));
    float scene_z = float(half_lin_z.sample(pt_clamp, in.pos.xy * inv_half).r);
    float dz = scene_z - in.z_lin;
    float soft = saturate(dz / max(in.params1.x, 0.15f));
    if (soft <= 0.0f) return half4(0.0h);

    /* 6-way lightmap: pos=(+X,+Y,+Z,alpha), neg=(-X,-Y,-Z,emissive) */
    half4 pm = sixway_pos.sample(lin_clamp, in.uv, in.slice);
    half4 nm = sixway_neg.sample(lin_clamp, in.uv, in.slice);

    /* Detail noise erosion */
    float u_age = in.params0.x;
    float2 det_uv = in.uv * 1.35f + in.params1.zw + float2(0.0f, -frame.time * 0.08f);
    half2 det = detail_tex.sample(lin_repeat, det_uv).rg;
    float n_val = mix(float(det.r), float(det.g), 0.35f);

    float2 p_ndc = in.uv * 2.0f - 1.0f;
    float rad_mask = 1.0f - smoothstep(0.84f, 1.0f, length(p_ndc));
    float erode = smoothstep(0.30f, 1.0f, u_age) * 0.74f;
    float alpha_e = smoothstep(erode, erode + 0.28f, float(pm.a) * (0.76f + 0.46f * n_val)) * rad_mask;

    float fade = soft * in.params0.w;
    float a = saturate(alpha_e * in.params0.z * fade);

    /* 6-way directional sun transmittance */
    float3 p_rgb = float3(pm.rgb);
    float3 n_rgb = float3(nm.rgb);
    float3 l2 = in.L_ts * in.L_ts;
    float T_sun = saturate(dot(l2, select(n_rgb, p_rgb, in.L_ts >= 0.0f)));

    /* exp-free Beer-Powder: 2 * T * (1 - T^2), blended with direct T for crisp sunlit wisps */
    float beer_powder = 2.0f * T_sun * (1.0f - T_sun * T_sun);
    float sun_scatter = mix(T_sun, beer_powder, 0.65f);
    float3 absorb = mix(float3(0.52f, 0.30f, 0.20f), float3(1.0f), pow(max(T_sun, 1e-3f), 0.65f));
    float3 sun_lit = kVfxSunColor * absorb * (sun_scatter * in.params1.y * 0.62f);

    /* 6-way hemisphere ambient */
    float3 u2 = in.up_ts * in.up_ts;
    float T_sky = saturate(dot(u2, select(n_rgb, p_rgb, in.up_ts >= 0.0f)));
    float T_gnd = saturate(dot(u2, select(p_rgb, n_rgb, in.up_ts >= 0.0f)));
    float3 amb = kVfxSkyColor * (0.35f + 0.70f * T_sky) + kVfxGndColor * (0.28f + 0.55f * T_gnd);

    /* 6-way local proxy light (Orrery core / aux) */
    float3 ll2 = in.loc_L_ts * in.loc_L_ts;
    float T_loc = saturate(dot(ll2, select(n_rgb, p_rgb, in.loc_L_ts >= 0.0f)));
    float3 loc_lit = in.loc_rgb * (0.25f + 0.75f * T_loc) * 0.55f;

    float3 lit = in.albedo * (amb + sun_lit + loc_lit);
    lit = mix(lit, in.fog_col_amt.rgb, in.fog_col_amt.a);

    /* Blackbody / ramp_lut emissive (fire, plasma, hot blast cores) */
    uint ramp = in.ramp_arch & 0xFu;
    uint arch = (in.ramp_arch >> 4u) & 0xFu;
    float heat_in = in.params0.y;
    float3 emit = float3(0.0f);
    if (heat_in > 0.005f) {
        float core_mask = (arch == VFX_PUFF_FIRE || arch == VFX_PUFF_PLASMA)
            ? (0.45f + 0.75f * float(nm.a))
            : (0.20f + 0.90f * float(nm.a));
        float h = saturate(heat_in * core_mask * (0.72f + 0.52f * float(det.r)));
        float2 ruv = float2(h, (float(ramp) + 0.5f) * (1.0f / float(VFX_RAMP_H)));
        float3 rc = float3(ramp_tex.sample(lin_clamp, ruv).rgb);
        float3 e_scale = (max(in.emit_rgb.r, max(in.emit_rgb.g, in.emit_rgb.b)) > 1e-4f)
            ? in.emit_rgb
            : float3(1.8f);
        emit = rc * e_scale * (h * h * 2.2f) * alpha_e * fade * (1.0f - in.fog_col_amt.a * 0.65f);
    }

    /* Premultiplied mixed output: (lit * a + emit, a) */
    return half4(half3(clamp(lit * a + emit, 0.0f, 32.0f)), half(a));
}

/* ============================================================================
 * 3. A4 — Opaque Instanced 3D Mesh Particles + Shadow VS (P1 / P2 Opaque)
 * ============================================================================ */

struct A4MeshOut {
    float4 pos       [[position]];
    float3 wp;
    float3 wn;
    float2 uv;
    float  ao;
    float  z_lin;
    float3 tint      [[flat]];
    float  heat      [[flat]];
    float  vs_shadow [[flat]];
    float  max_scale [[flat]];
    uint   arch_seed [[flat]]; /* arch:4 | seed:8 */
};

vertex A4MeshOut vfx_a4_mesh_vs(
    uint vid                                [[vertex_id]],
    uint iid                                [[instance_id]],
    uint base_inst                          [[base_instance]],
    constant VfxFrameGpu& frame             [[buffer(VFX_B_FRAME)]],
    device const VfxMeshVert* mesh_vb       [[buffer(VFX_B_MESH_VB)]],
    device const MeshDraw32* a4_vis         [[buffer(VFX_B_A4_VIS)]],
    constant VfxA4DrawParams& params        [[buffer(VFX_B_PARAMS)]],
    depth2d<float> shadow_tex               [[texture(VFX_T_SHADOW)]],
    sampler shadow_cmp                      [[sampler(VFX_S_SHADOW_CMP)]]
) {
    uint base = (base_inst != 0u) ? base_inst : vfx_a4_bucket_base(params.bucket);
    uint idx = min(base + iid, VFX_A4_VIS_CAP - 1u);
    MeshDraw32 d = a4_vis[idx];
    VfxMeshVert v = mesh_vb[vid];

    float4 q = vfx_unpack_quat_1010102(as_type<uint>(d.pos_q.w));
    float3 sc = max(float3(d.scale_xyz_heat.xyz), float3(1e-4f));
    float fade = float((d.mat_fade >> 8u) & 0xFFu) * (1.0f / 255.0f);
    float3 sc_f = sc * fade;
    float max_sc = max(sc_f.x, max(sc_f.y, sc_f.z));

    float3 lp = float3(v.px, v.py, v.pz) * sc_f;
    float3 wp = d.pos_q.xyz + vfx_quat_rot(q, lp);
    float3 ln = float3(v.nx, v.ny, v.nz) / sc;
    float3 wn = normalize(vfx_quat_rot(q, ln) + float3(1e-6f));

    float4x4 vp_m   = vfx_mat4_from_arr(frame.view_proj);
    float4x4 view_m = vfx_mat4_from_arr(frame.view_mat);
    float4x4 lvp_m  = vfx_mat4_from_arr(frame.light_view_proj);
    float3 sun_dir  = normalize(float3(frame.sun_x, frame.sun_y, frame.sun_z) + float3(1e-6f));

    /* 1-tap VS shadow (FS upgrades to 3x3 PCF when max_scale >= 0.25 m) */
    float sh = (max_sc < 0.25f)
        ? vfx_shadow_1tap(shadow_tex, shadow_cmp, lvp_m, d.pos_q.xyz, sun_dir, 0.12f)
        : 1.0f;

    /* Subtle underside contact AO for grounded/tumbling debris */
    float bottom_ao = mix(0.62f, 1.0f, saturate(wn.y * 0.5f + 0.5f));
    uint arch = (params.arch < VFX_A4_ARCH_COUNT) ? params.arch : (d.mat_fade & 0xFu);
    uint seed = (d.mat_fade >> 24u) & 0xFFu;

    A4MeshOut o;
    o.pos       = vp_m * float4(wp, 1.0f);
    o.wp        = wp;
    o.wn        = wn;
    o.uv        = float2(vfx_vert_u(v.mat_part), vfx_vert_v(v.mat_part));
    o.ao        = saturate(v.ao * bottom_ao);
    o.z_lin     = max(-(view_m * float4(wp, 1.0f)).z, kVfxNearZ);
    o.tint      = vfx_unpack_rgba8(d.rgba8).rgb;
    o.heat      = saturate(float(d.scale_xyz_heat.w));
    o.vs_shadow = sh;
    o.max_scale = max_sc;
    o.arch_seed = (arch & 0xFu) | (seed << 4u);
    return o;
}

fragment half4 vfx_a4_mesh_fs(
    A4MeshOut in                            [[stage_in]],
    bool is_front                           [[front_facing]],
    constant VfxFrameGpu& frame             [[buffer(VFX_B_FRAME)]],
    device const VfxBatch* batch            [[buffer(VFX_B_BATCH)]],
    device const uint2* clusters            [[buffer(VFX_B_CLUSTERS)]],
    depth2d<float> shadow_tex               [[texture(VFX_T_SHADOW)]],
    texture2d<half> detail_tex              [[texture(VFX_T_DETAIL)]],
    sampler lin_repeat                      [[sampler(VFX_S_LINEAR_REPEAT)]],
    sampler shadow_cmp                      [[sampler(VFX_S_SHADOW_CMP)]]
) {
    uint arch = in.arch_seed & 0xFu;
    uint seed = (in.arch_seed >> 4u) & 0xFFu;

    float3 n = normalize(in.wn + float3(1e-6f));
    if (arch == VFX_MESH_LEAF && !is_front) n = -n;

    float3 cam_pos = float3(frame.cam_x, frame.cam_y, frame.cam_z);
    float3 sun_dir = normalize(float3(frame.sun_x, frame.sun_y, frame.sun_z) + float3(1e-6f));
    float3 v = normalize(cam_pos - in.wp + float3(1e-6f));
    float3 h = normalize(sun_dir + v + float3(1e-6f));

    float sh = in.vs_shadow;
    if (in.max_scale >= 0.25f) {
        float4x4 lvp_m = vfx_mat4_from_arr(frame.light_view_proj);
        sh = vfx_shadow_pcf3x3(shadow_tex, shadow_cmp, lvp_m, in.wp, n, sun_dir);
    }

    float2 det_uv = in.uv * 2.1f + float2(float(seed) * 0.037f, float(seed) * 0.071f);
    half2 det = detail_tex.sample(lin_repeat, det_uv).rg;
    float fbm = float(det.r);
    float wor = float(det.g);

    float ndl = saturate(dot(n, sun_dir));
    float ndh = saturate(dot(n, h));
    float ndv = saturate(dot(n, v));
    float fres = pow(1.0f - ndv, 4.0f);

    float3 albedo = in.tint;
    float spec_pow = 24.0f;
    float spec_str = 0.15f;
    float3 emit = float3(0.0f);
    float3 extra_diff = float3(0.0f);

    if (arch == VFX_MESH_CRYSTAL) {
        /* Dark blood-garnet / eclipse-crimson shards (remap any legacy cyan-blue tint) */
        float3 ct = in.tint;
        if (ct.b > ct.r * 1.15f) {
            float pk = max(ct.b, ct.g);
            ct = float3(pk * 0.72f, pk * 0.06f, pk * 0.12f);
        }
        albedo = max(ct, float3(0.08f, 0.012f, 0.018f)) * (0.82f + 0.32f * fbm);
        spec_pow = 96.0f;
        spec_str = 0.90f;
        float back = pow(saturate(dot(-v, sun_dir)), 3.0f);
        float3 glow_col = mix(float3(1.8f, 0.10f, 0.04f), float3(3.2f, 0.72f, 0.10f), saturate(in.heat));
        emit = mix(albedo * 1.6f, glow_col, 0.55f) * (0.28f + 1.10f * fres + 0.60f * back) * (0.35f + 1.65f * in.heat);
    } else if (arch == VFX_MESH_ROCK) {
        albedo = in.tint * (0.76f + 0.44f * fbm);
        spec_pow = 10.0f;
        spec_str = 0.06f;
    } else if (arch == VFX_MESH_OBSIDIAN) {
        float3 obs_base = float3(0.015f, 0.012f, 0.014f);
        albedo = mix(obs_base, obs_base * (0.5f + 1.5f * in.tint), 0.65f) * (0.82f + 0.36f * fbm);
        spec_pow = 72.0f;
        spec_str = 0.78f;
        /* Glowing blood-crimson / molten-amber cracks along Worley F1 seams + recessed vertex AO */
        if (in.heat > 0.01f) {
            float seam = 1.0f - smoothstep(0.05f, 0.28f, wor);
            float crevice = saturate((1.0f - in.ao) * 1.45f);
            float crack = saturate(seam * 0.85f + crevice * 0.55f);
            float pulse = 0.88f + 0.12f * sin(frame.time * 9.0f + float(seed));
            float hv = in.heat * crack * pulse;
            float3 ember_col = mix(float3(3.2f, 0.18f, 0.03f), float3(6.8f, 2.9f, 0.65f), saturate(hv * 1.2f));
            emit += ember_col * (hv * 2.4f) + float3(2.0f, 0.14f, 0.03f) * (fres * in.heat * 0.9f);
        }
    } else {
        /* VFX_MESH_LEAF: wrapped diffuse + backlit golden translucency */
        albedo = in.tint * (0.84f + 0.32f * fbm);
        spec_pow = 16.0f;
        spec_str = 0.10f;
        float wrap = saturate((dot(n, sun_dir) + 0.45f) * (1.0f / 1.45f));
        float trans = saturate(dot(-n, sun_dir)) * 0.55f;
        extra_diff = kVfxSunColor * (wrap * 0.35f + trans) * mix(0.25f, 1.0f, sh);
    }

    float3 amb = vfx_hemi_ambient(n) * (0.90f * in.ao);
    float3 direct = kVfxSunColor * (ndl * mix(0.10f, 1.0f, sh)) + extra_diff;
    float3 spec = kVfxSunColor * (pow(max(ndh, 1e-4f), spec_pow) * spec_str * sh);
    float3 rim = mix(kVfxSkyColor, kVfxSunColor * 0.35f, 0.5f) * (fres * spec_str * 0.45f * in.ao);

    /* Clustered 16x9x16 proxy lights (simd_or scalarized) */
    float3 pl_lit = float3(0.0f);
    uint lcnt = min(batch->header.light_count, VFX_MAX_LIGHTS);
    if (lcnt > 0u && in.z_lin >= VFX_CLUSTER_Z_NEAR && in.z_lin < VFX_CLUSTER_Z_FAR) {
        float2 suv = saturate(in.pos.xy / float2(float(max(frame.width, 1u)), float(max(frame.height, 1u))));
        uint cx = min(uint(suv.x * float(VFX_CLUSTER_X)), VFX_CLUSTER_X - 1u);
        uint cy = min(uint(suv.y * float(VFX_CLUSTER_Y)), VFX_CLUSTER_Y - 1u);
        float z_norm = log2(in.z_lin / VFX_CLUSTER_Z_NEAR) / log2(VFX_CLUSTER_Z_FAR / VFX_CLUSTER_Z_NEAR);
        uint cz = min(uint(saturate(z_norm) * float(VFX_CLUSTER_Z)), VFX_CLUSTER_Z - 1u);
        uint2 mask = clusters[(cz * VFX_CLUSTER_Y + cy) * VFX_CLUSTER_X + cx];
        uint lo = simd_or(mask.x);
        uint hi = simd_or(mask.y);
        while (lo != 0u) {
            uint bit = ctz(lo);
            lo &= lo - 1u;
            if (bit < lcnt) {
                VfxProxyLight pl = batch->lights[bit];
                float3 dl = float3(pl.px, pl.py, pl.pz) - in.wp;
                float d2 = dot(dl, dl);
                float att = vfx_light_atten(d2, pl.inv_r, pl.src_radius);
                float3 ldir = dl * rsqrt(max(d2, 1e-4f));
                float nl = saturate(dot(n, ldir));
                float nh = saturate(dot(n, normalize(ldir + v + float3(1e-6f))));
                float3 lc = float3(pl.r, pl.g, pl.b) * att;
                pl_lit += lc * (albedo * nl + pow(max(nh, 1e-4f), spec_pow) * spec_str * 0.5f);
            }
        }
        while (hi != 0u) {
            uint bit = ctz(hi);
            hi &= hi - 1u;
            uint li = 32u + bit;
            if (li < lcnt) {
                VfxProxyLight pl = batch->lights[li];
                float3 dl = float3(pl.px, pl.py, pl.pz) - in.wp;
                float d2 = dot(dl, dl);
                float att = vfx_light_atten(d2, pl.inv_r, pl.src_radius);
                float3 ldir = dl * rsqrt(max(d2, 1e-4f));
                float nl = saturate(dot(n, ldir));
                float nh = saturate(dot(n, normalize(ldir + v + float3(1e-6f))));
                float3 lc = float3(pl.r, pl.g, pl.b) * att;
                pl_lit += lc * (albedo * nl + pow(max(nh, 1e-4f), spec_pow) * spec_str * 0.5f);
            }
        }
    }

    float3 col = albedo * (amb + direct) + spec + rim + pl_lit + emit;
    float4 fog = vfx_eval_fog(in.wp, cam_pos, sun_dir);
    col = mix(col, fog.rgb, fog.a);

    /* World opaque: MUST write _hdrTex.a = 0.0h */
    return half4(half3(clamp(col, 0.0f, 32.0f)), 0.0h);
}

vertex float4 vfx_a4_shadow_vs(
    uint vid                                [[vertex_id]],
    uint iid                                [[instance_id]],
    uint base_inst                          [[base_instance]],
    constant VfxFrameGpu& frame             [[buffer(VFX_B_FRAME)]],
    device const VfxMeshVert* mesh_vb       [[buffer(VFX_B_MESH_VB)]],
    device const MeshDraw32* a4_shadow      [[buffer(VFX_B_A4_SHADOW)]],
    constant VfxA4DrawParams& params        [[buffer(VFX_B_PARAMS)]]
) {
    uint base = (base_inst != 0u) ? base_inst : ((params.bucket & 3u) * VFX_A4_SHADOW_BUCKET_CAP);
    uint idx = min(base + iid, VFX_A4_SHADOW_CAP - 1u);
    MeshDraw32 d = a4_shadow[idx];
    VfxMeshVert v = mesh_vb[vid];

    float4 q = vfx_unpack_quat_1010102(as_type<uint>(d.pos_q.w));
    float fade = float((d.mat_fade >> 8u) & 0xFFu) * (1.0f / 255.0f);
    float3 sc = float3(d.scale_xyz_heat.xyz) * fade;
    float3 wp = d.pos_q.xyz + vfx_quat_rot(q, float3(v.px, v.py, v.pz) * sc);

    float4x4 lvp_m = vfx_mat4_from_arr(frame.light_view_proj);
    return lvp_m * float4(wp, 1.0f);
}

/* ============================================================================
 * 4. A5 — Vertex-Pulled RMF Ribbons (Centripetal Catmull-Rom, K=2, v=6)
 * ============================================================================ */

inline float3 vfx_catmull_rom_centripetal(float3 p0, float3 p1, float3 p2, float3 p3, float u) {
    float dt0 = max(pow(max(dot(p1 - p0, p1 - p0), 1e-8f), 0.25f), 1e-3f);
    float dt1 = max(pow(max(dot(p2 - p1, p2 - p1), 1e-8f), 0.25f), 1e-3f);
    float dt2 = max(pow(max(dot(p3 - p2, p3 - p2), 1e-8f), 0.25f), 1e-3f);

    float t0 = 0.0f;
    float t1 = t0 + dt0;
    float t2 = t1 + dt1;
    float t3 = t2 + dt2;
    float t  = mix(t1, t2, u);

    float3 a1 = (t1 - t) / dt0 * p0 + (t - t0) / dt0 * p1;
    float3 a2 = (t2 - t) / dt1 * p1 + (t - t1) / dt1 * p2;
    float3 a3 = (t3 - t) / dt2 * p2 + (t - t2) / dt2 * p3;

    float3 b1 = (t2 - t) / (t2 - t0) * a1 + (t - t0) / (t2 - t0) * a2;
    float3 b2 = (t3 - t) / (t3 - t1) * a2 + (t - t1) / (t3 - t1) * a3;

    return (t2 - t) / dt1 * b1 + (t - t1) / dt1 * b2;
}

struct A5RibbonOut {
    float4 pos     [[position]];
    float2 uv;     /* x = arc_len (m), y = side [-1, +1] */
    float  u_strip;/* 0 = tail, 1 = head */
    float  u_age;  /* [0, 1] */
    float  energy; /* includes flux cov & near fade */
    float4 tint;
    uint   kind    [[flat]];
};

vertex A5RibbonOut vfx_a5_ribbon_vs(
    uint vid                                [[vertex_id]],
    uint iid                                [[instance_id]],
    constant VfxFrameGpu& frame             [[buffer(VFX_B_FRAME)]],
    device const RibbonHdr64* hdrs          [[buffer(VFX_B_A5_HDRS)]],
    device const RibbonNode32* nodes        [[buffer(VFX_B_A5_NODES)]],
    device const uint* segrefs              [[buffer(VFX_B_A5_SEGREFS)]]
) {
    A5RibbonOut o;
    o.pos     = float4(0.0f, 0.0f, 2.0f, 1.0f);
    o.uv      = float2(0.0f);
    o.u_strip = 0.0f;
    o.u_age   = 1.0f;
    o.energy  = 0.0f;
    o.tint    = float4(0.0f);
    o.kind    = 0u;

    if (iid >= VFX_A5_NODES) return o;
    uint ref = segrefs[iid];
    uint strip_idx = ref >> 8u;
    uint seg_idx   = ref & 0xFFu;
    if (strip_idx >= VFX_A5_STRIPS) return o;

    RibbonHdr64 h = hdrs[strip_idx];
    uint head = h.head_cnt_base_capkind.x;
    uint cnt  = h.head_cnt_base_capkind.y;
    uint base = h.head_cnt_base_capkind.z;
    uint cap  = h.head_cnt_base_capkind.w & 0xFFFFu;
    uint kind = (h.head_cnt_base_capkind.w >> 16u) & 0xFFu;

    if (h.owner_state.y == VFX_RIBBON_FREE || cnt < 2u || cap < 2u || seg_idx + 1u >= cnt) {
        return o;
    }

    /* Ring convention: head is next-write cursor; k=0 oldest .. k=cnt-1 newest. */
    uint mask = cap - 1u;
    uint oldest = (head + cap - min(cnt, cap)) & mask;
    uint k0 = (seg_idx > 0u) ? (seg_idx - 1u) : 0u;
    uint k1 = seg_idx;
    uint k2 = seg_idx + 1u;
    uint k3 = min(seg_idx + 2u, cnt - 1u);

    RibbonNode32 n0 = nodes[base + ((oldest + k0) & mask)];
    RibbonNode32 n1 = nodes[base + ((oldest + k1) & mask)];
    RibbonNode32 n2 = nodes[base + ((oldest + k2) & mask)];
    RibbonNode32 n3 = nodes[base + ((oldest + k3) & mask)];

    uint row = min(vid >> 1u, 2u);
    float side = ((vid & 1u) != 0u) ? 1.0f : -1.0f;
    float u = float(row) * 0.5f;

    float3 p = vfx_catmull_rom_centripetal(n0.pos_arc.xyz, n1.pos_arc.xyz, n2.pos_arc.xyz, n3.pos_arc.xyz, u);
    float eps = 0.04f;
    float3 pm = vfx_catmull_rom_centripetal(n0.pos_arc.xyz, n1.pos_arc.xyz, n2.pos_arc.xyz, n3.pos_arc.xyz, max(u - eps, 0.0f));
    float3 pp = vfx_catmull_rom_centripetal(n0.pos_arc.xyz, n1.pos_arc.xyz, n2.pos_arc.xyz, n3.pos_arc.xyz, min(u + eps, 1.0f));
    float3 td = pp - pm;
    float3 tang = (dot(td, td) > 1e-10f) ? normalize(td) : normalize(n2.pos_arc.xyz - n1.pos_arc.xyz + float3(0.0f, 0.0f, 1e-5f));

    /* RMF-stabilized camera-facing binormal (zero bowties on head-on segments) */
    float3 rmf1 = vfx_unpack_oct_snorm16(n1.rmf_oct);
    float3 rmf2 = vfx_unpack_oct_snorm16(n2.rmf_oct);
    float3 rmf_n = mix(rmf1, rmf2, u);
    rmf_n = rmf_n - tang * dot(rmf_n, tang);
    float rmf_len = length(rmf_n);
    rmf_n = (rmf_len > 1e-4f) ? (rmf_n / rmf_len) : float3(0.0f, 1.0f, 0.0f);

    float3 cam_pos = float3(frame.cam_x, frame.cam_y, frame.cam_z);
    float3 to_cam = cam_pos - p;
    float3 view_d = to_cam * rsqrt(max(dot(to_cam, to_cam), 1e-6f));
    float3 b_cam = cross(tang, view_d);
    float b_len = length(b_cam);
    float3 b_rmf = (dot(rmf_n, b_cam) >= 0.0f) ? rmf_n : -rmf_n;
    float3 binorm = (b_len > 1e-4f)
        ? normalize(mix(b_rmf, b_cam / b_len, smoothstep(0.02f, 0.22f, b_len)))
        : rmf_n;

    half2 we1 = as_type<half2>(n1.w_energy);
    half2 we2 = as_type<half2>(n2.w_energy);
    float hw_w = max(mix(float(we1.x), float(we2.x), u), 0.0f);
    float energy = max(mix(float(we1.y), float(we2.y), u), 0.0f);

    float u_strip = (float(seg_idx) + u) / max(float(cnt - 1u), 1.0f);
    float spawn_t = mix(n1.spawn_t, n2.spawn_t, u);
    float life = max(h.life_minstep.x, 0.05f);
    float u_age = saturate(max(frame.time - spawn_t, 0.0f) / life);

    float taper = smoothstep(0.0f, 0.22f, u_strip) * mix(1.0f, 0.55f, smoothstep(0.94f, 1.0f, u_strip));
    hw_w *= taper;

    /* Clamp screen-space half-width to [0.75, 48] px with flux coverage */
    float4x4 view_m = vfx_mat4_from_arr(frame.view_mat);
    float4x4 proj_m = vfx_mat4_from_arr(frame.proj_mat);
    float4x4 vp_m   = vfx_mat4_from_arr(frame.view_proj);
    float z_lin = max(-(view_m * float4(p, 1.0f)).z, max(frame.near_z, kVfxNearZ));
    float px_per_m = 0.5f * float(max(frame.height, 1u)) * fabs(proj_m[1][1]) / z_lin;
    float hw_px = hw_w * px_per_m;
    float hw_d_px = clamp(hw_px, 0.75f, 48.0f);
    float hw_d = hw_d_px / max(px_per_m, 1e-4f);
    float cov = (hw_w > 1e-5f) ? min(hw_w / max(hw_d, 1e-5f), 1.0f) : 0.0f;
    float near_fade = smoothstep(0.18f, 0.75f, z_lin);

    float3 wp = p + binorm * (side * hw_d);
    float4 t1 = vfx_unpack_rgba8(n1.tint_rgba8);
    float4 t2 = vfx_unpack_rgba8(n2.tint_rgba8);
    float4 tint = mix(t1, t2, u);
    uint out_kind = kind;
    if (strip_idx < VFX_A5_ORRERY_RIBBONS) {
        /* 12 Orrery L4 orbiting ribbons: smoldering crimson-gold & tarnished-amber */
        uint m = strip_idx % 3u;
        if (m == 0u) {
            tint = float4(1.00f, 0.56f, 0.12f, tint.a);
            out_kind = VFX_RAMP_GOLD_EMBER | 0x100u;
        } else if (m == 1u) {
            tint = float4(1.00f, 0.14f, 0.04f, tint.a);
            out_kind = VFX_RAMP_CRIMSON | 0x100u;
        } else {
            tint = float4(0.88f, 0.24f, 0.08f, tint.a);
            out_kind = VFX_RAMP_VIOLET_CYAN | 0x100u;
        }
    }

    o.pos     = vp_m * float4(wp, 1.0f);
    o.uv      = float2(mix(n1.pos_arc.w, n2.pos_arc.w, u), side);
    o.u_strip = u_strip;
    o.u_age   = u_age;
    o.energy  = energy * cov * near_fade * (1.0f - u_age * u_age);
    o.tint    = tint;
    o.kind    = out_kind;
    return o;
}

fragment half4 vfx_a5_ribbon_fs(
    A5RibbonOut in                          [[stage_in]],
    constant VfxFrameGpu& frame             [[buffer(VFX_B_FRAME)]],
    texture2d<half> detail_tex              [[texture(VFX_T_DETAIL)]],
    texture2d<half> ramp_tex                [[texture(VFX_T_RAMP)]],
    sampler lin_clamp                       [[sampler(VFX_S_LINEAR_CLAMP)]],
    sampler lin_repeat                      [[sampler(VFX_S_LINEAR_REPEAT)]]
) {
    if (in.energy <= 1e-4f) return half4(0.0h);

    /* Dual scrolling noise erosion */
    float2 uv0 = float2(in.uv.x * 0.28f - frame.time * 2.1f, in.uv.y * 0.35f + frame.time * 0.17f);
    float2 uv1 = float2(in.uv.x * 0.63f - frame.time * 3.7f, in.uv.y * 0.55f - frame.time * 0.29f);
    float n0 = float(detail_tex.sample(lin_repeat, uv0).r);
    float n1 = float(detail_tex.sample(lin_repeat, uv1).g);
    float n = 0.55f * n0 + 0.45f * n1;

    float y = fabs(in.uv.y);
    /* 3-lobe analytic HDR profile: desaturated razor core + textured mid + wide halo */
    float core = exp2(-18.0f * y * y);
    float mid  = exp2(-4.8f * y * y) * (0.68f + 0.64f * n);
    float halo = exp2(-1.6f * y * y) * 0.40f;
    float edge = 1.0f - smoothstep(0.72f, 1.0f, y);

    float tail = max(in.u_age, 1.0f - in.u_strip);
    float erode = smoothstep(0.18f, 1.0f, tail) * 0.78f;
    float mask = smoothstep(erode, erode + 0.26f, n * (1.0f - 0.50f * y) + 0.32f * (1.0f - erode));

    bool is_orrery = (in.kind & 0x100u) != 0u;
    uint ramp_row = in.kind & (VFX_RAMP_H - 1u);
    float2 ruv = float2(saturate(0.35f + 0.65f * (1.0f - y)), (float(ramp_row) + 0.5f) * (1.0f / float(VFX_RAMP_H)));
    float3 rc = float3(ramp_tex.sample(lin_clamp, ruv).rgb);

    float ta = max(in.tint.a, 0.0f);
    float3 base_col = in.tint.rgb * mix(float3(1.0f), rc, is_orrery ? 0.42f : 0.30f);
    float3 core_col = is_orrery
        ? mix(base_col, float3(1.0f, 0.84f, 0.52f), 0.62f)
        : mix(base_col, float3(1.0f, 0.98f, 0.94f), 0.78f);
    float3 rgb = (core_col * (core * (is_orrery ? 3.8f : 4.2f)) + base_col * (mid * 1.55f + halo * 0.75f))
               * (edge * mask * in.energy * ta);

    /* Subtle dark-smoke backing on Orrery orbiting ribbons (PMA, RGB-only writeMask preserves _hdrTex.a). */
    float smoke_a = is_orrery
        ? clamp((mid * 0.22f + halo * 0.36f) * edge * mask * saturate(in.energy * 0.65f) * ta, 0.0f, 0.28f)
        : 0.0f;
    rgb += float3(0.018f, 0.004f, 0.004f) * smoke_a;
    return half4(half3(clamp(rgb, 0.0f, 48.0f)), half(smoke_a));
}

/* ============================================================================
 * 5. A5 — Lightning BoltSeg32 Tapered Capsule-SDF Quads (P2 Transparent)
 * ============================================================================ */

struct A5BoltOut {
    float4 pos      [[position]];
    float2 local_px [[center_no_perspective]];
    float4 geom     [[flat]]; /* x=len_px, y=ra_px, z=rb_px, w=r_quad_px */
    float2 e_u      [[flat]]; /* x=energy, y=u_norm */
    uint   pal      [[flat]];
};

vertex A5BoltOut vfx_a5_bolt_vs(
    uint vid                                [[vertex_id]],
    uint iid                                [[instance_id]],
    constant VfxFrameGpu& frame             [[buffer(VFX_B_FRAME)]],
    device const BoltSeg32* segs            [[buffer(VFX_B_A5_BOLTSEGS)]]
) {
    A5BoltOut o;
    o.pos      = float4(0.0f, 0.0f, 2.0f, 1.0f);
    o.local_px = float2(0.0f);
    o.geom     = float4(0.0f, 1.0f, 1.0f, 1.0f);
    o.e_u      = float2(0.0f);
    o.pal      = 0u;

    if (iid >= VFX_A5_SEGS) return o;
    BoltSeg32 seg = segs[iid];

    half2 wab = as_type<half2>(seg.a_wab.w);
    uint eup = as_type<uint>(seg.b_eup.w);
    float energy = float(as_type<half>(ushort(eup & 0xFFFFu)));
    float u_norm = float((eup >> 16u) & 0xFFu) * (1.0f / 255.0f);
    uint pal = (eup >> 24u) & 0xFFu;

    float wa = max(float(wab.x), 0.0f);
    float wb = max(float(wab.y), 0.0f);
    if (energy <= 1e-4f || (wa <= 1e-5f && wb <= 1e-5f)) return o;

    float4x4 view_m = vfx_mat4_from_arr(frame.view_mat);
    float4x4 proj_m = vfx_mat4_from_arr(frame.proj_mat);
    float3 va = (view_m * float4(seg.a_wab.xyz, 1.0f)).xyz;
    float3 vb = (view_m * float4(seg.b_eup.xyz, 1.0f)).xyz;

    float z_near = max(frame.near_z, kVfxNearZ) * 1.05f;
    float ta = 0.0f, tb = 1.0f;
    if (!vfx_clip_seg_near(va, vb, z_near, ta, tb)) return o;

    float wa_c = mix(wa, wb, ta);
    float wb_c = mix(wa, wb, tb);

    float4 ca = proj_m * float4(va, 1.0f);
    float4 cb = proj_m * float4(vb, 1.0f);
    float2 half_res = 0.5f * float2(float(max(frame.width, 1u)), float(max(frame.height, 1u)));
    float2 inv_half_res = 1.0f / half_res;
    float2 pa_px = (ca.xy / max(ca.w, 1e-4f)) * half_res;
    float2 pb_px = (cb.xy / max(cb.w, 1e-4f)) * half_res;
    float2 d_px = pb_px - pa_px;
    float len_px = length(d_px);

    float2 tang = (len_px > 1e-3f) ? (d_px / len_px) : float2(1.0f, 0.0f);
    float2 norm = float2(-tang.y, tang.x);

    float proj_y = fabs(proj_m[1][1]);
    float ra_true = wa_c * half_res.y * proj_y / max(-va.z, z_near);
    float rb_true = wb_c * half_res.y * proj_y / max(-vb.z, z_near);
    float ra_px = clamp(ra_true, 1.0f, 26.0f);
    float rb_px = clamp(rb_true, 1.0f, 26.0f);
    float r_max = max(ra_px, rb_px);
    float r_quad = r_max * 3.4f + 1.5f;

    float r_true_avg = 0.5f * (ra_true + rb_true);
    float r_draw_avg = 0.5f * (ra_px + rb_px);
    float flux = clamp(r_true_avg / max(r_draw_avg, 1e-4f), 0.25f, 1.0f);
    float z_mid = 0.5f * (max(-va.z, z_near) + max(-vb.z, z_near));
    float near_fade = smoothstep(0.18f, 0.70f, z_mid);

    float is_b = float(vid & 1u);
    float side = ((vid & 2u) != 0u) ? 1.0f : -1.0f;
    float end_sgn = is_b * 2.0f - 1.0f;

    float2 off_px = tang * (end_sgn * r_quad) + norm * (side * r_quad);
    float4 c_end = (is_b > 0.5f) ? cb : ca;
    c_end.xy += (off_px * inv_half_res) * c_end.w;

    o.pos      = c_end;
    o.local_px = float2(is_b * len_px + end_sgn * r_quad, side * r_quad);
    o.geom     = float4(len_px, ra_px, rb_px, r_quad);
    o.e_u      = float2(energy * flux * near_fade, u_norm);
    o.pal      = pal;
    return o;
}

fragment half4 vfx_a5_bolt_fs(
    A5BoltOut in                            [[stage_in]],
    constant VfxFrameGpu& frame             [[buffer(VFX_B_FRAME)]],
    texture2d<half> ramp_tex                [[texture(VFX_T_RAMP)]],
    sampler lin_clamp                       [[sampler(VFX_S_LINEAR_CLAMP)]]
) {
    (void)frame;
    float len_px = in.geom.x;
    float ra_px  = in.geom.y;
    float rb_px  = in.geom.z;
    float r_quad = in.geom.w;

    float cx = clamp(in.local_px.x, 0.0f, len_px);
    float h = (len_px > 1e-3f) ? (cx / len_px) : 0.5f;
    float r_h = mix(ra_px, rb_px, h);
    float dist = length(float2(in.local_px.x - cx, in.local_px.y));
    float rn = dist / max(r_h, 1e-3f);

    /* Razor-sharp incandescent white-gold core + fierce crimson/amber dragon-lightning halo */
    float core  = exp2(-7.8f * rn * rn);
    float inner = exp2(-1.65f * rn * rn);
    float halo  = exp2(-0.38f * rn * rn) * 0.46f;
    float win   = 1.0f - smoothstep(r_quad * 0.65f, r_quad, dist);

    float3 core_col  = float3(13.5f, 11.4f, 7.6f);
    float3 inner_col = float3(7.4f, 1.45f, 0.18f);  /* molten-amber / scarlet sheath */
    float3 halo_col  = float3(2.8f, 0.14f, 0.05f);  /* blood-crimson halo */
    uint ramp_row = VFX_RAMP_CRIMSON;

    uint p = in.pal & 3u;
    if (p == 1u) {
        core_col  = float3(14.0f, 12.2f, 8.6f);
        inner_col = float3(6.8f, 2.85f, 0.42f);
        halo_col  = float3(2.4f, 0.38f, 0.07f);
        ramp_row  = VFX_RAMP_GOLD_EMBER;
    } else if (p == 2u) {
        core_col  = float3(13.0f, 10.6f, 6.8f);
        inner_col = float3(7.8f, 0.95f, 0.14f);
        halo_col  = float3(2.6f, 0.09f, 0.16f);
        ramp_row  = VFX_RAMP_VIOLET_CYAN;
    } else if (p == 3u) {
        core_col  = float3(13.5f, 10.2f, 6.6f);
        inner_col = float3(7.6f, 0.72f, 0.12f);
        halo_col  = float3(2.5f, 0.08f, 0.08f);
        ramp_row  = VFX_RAMP_CRIMSON;
    }

    float2 ruv = float2(saturate(1.0f - 0.35f * in.e_u.y), (float(ramp_row) + 0.5f) * (1.0f / float(VFX_RAMP_H)));
    float3 rc = float3(ramp_tex.sample(lin_clamp, ruv).rgb);
    inner_col = mix(inner_col, inner_col * (0.65f + 0.70f * rc), 0.25f);

    float3 rgb = (core_col * core + inner_col * inner + halo_col * halo) * (win * in.e_u.x);
    return half4(half3(clamp(rgb, 0.0f, 48.0f)), 0.0h);
}
