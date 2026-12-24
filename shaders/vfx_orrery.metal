/*
 * bow v3 — The Helion Orrery (P1 Shadow / P2 Opaque & Shell / P4 L8 God Rays)
 *
 * Floating fractured obsidian-and-hammered-gold solar astrolabe / singularity
 * crowning PROP_ARCH at C = (0.0, 28.5, -48.0) m:
 *   - L1 opaque: 3 counter-rotating gimbal rings (R = 6.5, 4.9, 3.4 m,
 *     tilts +28° / -52° / +74°), 24 orbiting shards, 2 polar spires,
 *     R_eh = 1.55 m parallax-void singularity sphere with razor-bright photon
 *     ring Fresnel, engraved glowing crimson/amber rune seams. Writes a = 0.0h.
 *   - L1/L6 shell: photon-ring Fresnel corona (R_ph = 1.68 m) and eclipse-veil
 *     sky darkening shell (flags & 1, T ≈ 0.16; draw with cullMode = Front so
 *     only the sky behind the Orrery is darkened).
 *   - L8 god rays: 540p scissor-bounded 12-tap IGN-jittered radial march gated
 *     by _depthTex >= z_core so the rotating rings carve live shafts.
 *
 * ZERO discard_fragment(). Exact entry points/bindings match vfx_common.h §4.
 */

#include "vfx_common.h"
#include "game_abi.h"

constant float3 kOrrSunColor = float3(3.25f, 1.98f, 0.92f);
constant float3 kOrrSkyColor = float3(0.22f, 0.13f, 0.20f);
constant float3 kOrrGndColor = float3(0.18f, 0.10f, 0.06f);

/* Dark-fantasy eclipse pre-AgX linear HDR palette (obsidian / antique-gold / blood-crimson) */
constant float3 kOrrVoid     = float3(0.0004f, 0.0001f, 0.0006f);
constant float3 kOrrObsidian = float3(0.014f,  0.011f,  0.013f);
constant float3 kOrrGold     = float3(0.68f,   0.43f,   0.13f);
constant float3 kOrrPhoton   = float3(8.5f,    4.8f,    1.9f);
constant float3 kOrrAmber    = float3(3.4f,    0.92f,   0.10f);
constant float3 kOrrCrimson  = float3(3.2f,    0.14f,   0.035f);
constant float3 kOrrViolet   = float3(0.75f,   0.06f,   0.24f);

inline float3x3 orr_rot_x(float a) {
    float c = cos(a), s = sin(a);
    return float3x3(float3(1.0f, 0.0f, 0.0f),
                    float3(0.0f, c,    s),
                    float3(0.0f, -s,   c));
}

inline float3x3 orr_rot_y(float a) {
    float c = cos(a), s = sin(a);
    return float3x3(float3(c,    0.0f, -s),
                    float3(0.0f, 1.0f, 0.0f),
                    float3(s,    0.0f, c));
}

inline float3x3 orr_rot_z(float a) {
    float c = cos(a), s = sin(a);
    return float3x3(float3(c,    s,    0.0f),
                    float3(-s,   c,    0.0f),
                    float3(0.0f, 0.0f, 1.0f));
}

inline float3 orr_center(VfxOrreryState o, constant VfxFrameGpu& frame) {
    if (o.cx == 0.0f && o.cy == 0.0f && o.cz == 0.0f) {
        return float3(frame.orrery_cx, frame.orrery_cy, frame.orrery_cz);
    }
    return float3(o.cx, o.cy, o.cz);
}

inline void orr_transform_vert(
    VfxMeshVert v,
    VfxOrreryState o,
    constant VfxFrameGpu& frame,
    constant VfxOrreryDrawParams& params,
    thread float3& out_wp,
    thread float3& out_wn,
    thread float3& out_lp
) {
    float3 C = orr_center(o, frame);
    float3 lp = float3(v.px, v.py, v.pz);
    float3 ln = float3(v.nx, v.ny, v.nz);
    uint sub = vfx_vert_part(v.mat_part);
    float t = frame.time;
    float dscale = (params.scale > 0.001f) ? params.scale : 1.0f;
    float cscale = (o.core_scale > 0.01f) ? o.core_scale : 1.0f;
    float recoil = clamp(o.recoil_m, -1.2f, 3.0f);

    float3 p = lp;
    float3 n = ln;

    if (params.part_id == VFX_ORRERY_PART_RING0) {
        /* R = 6.5 m, tilt +28 deg, spin theta0 */
        float rad_s = clamp(1.0f + recoil / VFX_ORRERY_R_RING, 0.65f, 1.45f) * dscale;
        float3x3 R = orr_rot_z(0.14f) * orr_rot_x(0.488692f) * orr_rot_y(o.theta0);
        float breathe = 1.0f + 0.012f * sin(t * 1.4f + float(sub) * 1.047f);
        p = R * (lp * (rad_s * breathe));
        n = R * ln;
    } else if (params.part_id == VFX_ORRERY_PART_RING1) {
        /* R = 4.9 m, tilt -52 deg, spin theta1 */
        float rad_s = clamp(1.0f + (recoil * 0.85f) / VFX_ORRERY_R_RING1, 0.65f, 1.45f) * dscale;
        float3x3 R = orr_rot_z(-0.35f) * orr_rot_x(-0.907571f) * orr_rot_y(o.theta1);
        float breathe = 1.0f + 0.014f * sin(t * 1.9f + float(sub) * 1.3f + 1.1f);
        p = R * (lp * (rad_s * breathe));
        n = R * ln;
    } else if (params.part_id == VFX_ORRERY_PART_RING2) {
        /* R = 3.4 m, tilt +74 deg, spin theta2 */
        float rad_s = clamp(1.0f + (recoil * 0.65f) / VFX_ORRERY_R_RING2, 0.65f, 1.45f) * dscale;
        float3x3 R = orr_rot_z(0.58f) * orr_rot_x(1.291544f) * orr_rot_y(o.theta2);
        float breathe = 1.0f + 0.016f * sin(t * 2.5f + float(sub) * 1.7f + 2.2f);
        p = R * (lp * (rad_s * breathe));
        n = R * ln;
    } else if (params.part_id == VFX_ORRERY_PART_SHARDS) {
        /* 24 orbiting fractured shards: differential orbit + bob + recoil expansion */
        float sgn = ((sub & 1u) == 0u) ? 1.0f : -1.0f;
        float spd = 0.18f + 0.045f * float(sub % 5u);
        float ang = sgn * (o.theta0 * 0.85f + t * spd) + float(sub) * 0.13f;
        float tilt = 0.18f * sin(float(sub) * 2.39996f);
        float3x3 R = orr_rot_x(tilt) * orr_rot_y(ang);
        float rad_s = clamp(1.0f + recoil * 0.16f, 0.70f, 1.55f) * dscale;
        float bob = 0.28f * sin(t * (1.1f + 0.07f * float(sub % 4u)) + float(sub) * 1.17f);
        p = R * (lp * rad_s) + float3(0.0f, bob, 0.0f);
        n = R * ln;
    } else if (params.part_id == VFX_ORRERY_PART_SPIRES) {
        /* 2 polar spires (part 0 = +Y, part 1 = -Y) */
        float sgn = (sub == 0u) ? 1.0f : -1.0f;
        float3x3 R = orr_rot_y(o.theta0 * 0.45f * sgn);
        float dy = sgn * (0.20f * sin(t * 1.15f + (sub == 0u ? 0.0f : 3.14159f)) + recoil * 0.60f);
        p = R * (lp * dscale) + float3(0.0f, dy, 0.0f);
        n = R * ln;
    } else {
        /* VFX_ORRERY_PART_CORE: R_eh = 1.55 m singularity sphere */
        float3x3 R = orr_rot_y(t * 0.22f);
        p = R * (lp * (cscale * dscale));
        n = R * ln;
    }

    out_wp = C + p;
    out_wn = normalize(n + float3(1e-6f));
    out_lp = lp;
}

inline float orr_shadow_pcf(
    depth2d<float> shadow_tex,
    sampler shadow_cmp,
    float4x4 light_vp,
    float3 wp,
    float3 n,
    float3 sun_dir
) {
    float ndl = saturate(dot(n, sun_dir));
    float3 biased = wp + n * (0.10f + (1.0f - ndl) * 0.18f);
    float4 lp = light_vp * float4(biased, 1.0f);
    float3 ndc = lp.xyz / max(lp.w, 1e-5f);
    float2 uv = float2(ndc.x * 0.5f + 0.5f, 0.5f - ndc.y * 0.5f);
    if (ndc.z <= 0.0f || ndc.z >= 1.0f ||
        uv.x <= 0.0f || uv.x >= 1.0f || uv.y <= 0.0f || uv.y >= 1.0f) {
        return 1.0f;
    }
    float z = ndc.z - 0.0007f;
    const float texel = 1.0f / 2048.0f;
    float sum = 0.0f;
    for (int dy = -1; dy <= 1; ++dy) {
        for (int dx = -1; dx <= 1; ++dx) {
            sum += shadow_tex.sample_compare(shadow_cmp, uv + float2(float(dx), float(dy)) * texel, z);
        }
    }
    return sum * (1.0f / 9.0f);
}

inline float orr_ggx_d(float ndh, float rough) {
    float a = max(rough * rough, 0.02f);
    float a2 = a * a;
    float d = ndh * ndh * (a2 - 1.0f) + 1.0f;
    return a2 / max(M_PI_F * d * d, 1e-5f);
}

inline bool orr_mood_valid(constant BowMood& mood) {
    float3 sc = float3(mood.sun_col_eclipse[0], mood.sun_col_eclipse[1], mood.sun_col_eclipse[2]);
    return (mood.post_params[0] > 0.01f) || (dot(sc, sc) > 1e-6f);
}

inline float4 orr_eval_fog(float3 wp, float3 cam_pos, float3 sun_dir, constant BowMood& mood) {
    float3 to_p = wp - cam_pos;
    float dist = length(to_p);
    float3 rd = to_p / max(dist, 1e-4f);
    bool m_ok = orr_mood_valid(mood);
    float dens   = (m_ok && mood.fog_params[0] > 0.0f) ? mood.fog_params[0] : 0.0038f;
    float fstart = m_ok ? max(mood.fog_tint_start[3], 0.0f) : 20.0f;
    float fcap   = (m_ok && mood.fog_params[3] > 0.0f) ? min(mood.fog_params[3] * 0.84f, 0.78f) : 0.72f;
    float d_fog = 1.0f - exp(-pow(max(dist - fstart, 0.0f) * dens, 1.35f));
    float fog = clamp(d_fog * 0.65f, 0.0f, fcap);
    float sun_amt = max(dot(rd, sun_dir), 0.0f);
    float3 c_cool = float3(0.26f, 0.16f, 0.22f);
    float3 c_warm = float3(1.18f, 0.60f, 0.24f);
    if (m_ok) {
        float3 mt = float3(mood.fog_tint_start[0], mood.fog_tint_start[1], mood.fog_tint_start[2]);
        float3 mw = float3(mood.sky_hor_warm_oz[0], mood.sky_hor_warm_oz[1], mood.sky_hor_warm_oz[2]);
        if (dot(mt, mt) > 1e-6f) c_cool = mt * 0.82f;
        if (dot(mw, mw) > 1e-6f) c_warm = mw * 0.90f;
    }
    float3 fog_col = mix(c_cool, c_warm, pow(sun_amt, 2.2f) * 0.78f + 0.14f);
    return float4(fog_col, fog);
}

/* ============================================================================
 * 1. L1 — Shadow VS & Opaque VS/FS (P1 / P2 Opaque)
 * ============================================================================ */

struct OrreryOpaqueOut {
    float4 pos      [[position]];
    float3 wp;
    float3 wn;
    float3 lp;
    float2 uv;
    float  ao;
    uint   mat_sub  [[flat]]; /* mat:8 | sub:8 */
};

vertex float4 vfx_orrery_shadow_vs(
    uint vid                                [[vertex_id]],
    constant VfxFrameGpu& frame             [[buffer(VFX_B_FRAME)]],
    device const VfxBatch* batch            [[buffer(VFX_B_BATCH)]],
    device const VfxMeshVert* mesh_vb       [[buffer(VFX_B_MESH_VB)]],
    constant VfxOrreryDrawParams& params    [[buffer(VFX_B_PARAMS)]]
) {
    VfxMeshVert v = mesh_vb[vid];
    float3 wp, wn, lp;
    orr_transform_vert(v, batch->orrery, frame, params, wp, wn, lp);
    float4x4 lvp_m = vfx_mat4_from_arr(frame.light_view_proj);
    return lvp_m * float4(wp, 1.0f);
}

vertex OrreryOpaqueOut vfx_orrery_opaque_vs(
    uint vid                                [[vertex_id]],
    constant VfxFrameGpu& frame             [[buffer(VFX_B_FRAME)]],
    device const VfxBatch* batch            [[buffer(VFX_B_BATCH)]],
    device const VfxMeshVert* mesh_vb       [[buffer(VFX_B_MESH_VB)]],
    constant VfxOrreryDrawParams& params    [[buffer(VFX_B_PARAMS)]]
) {
    VfxMeshVert v = mesh_vb[vid];
    float3 wp, wn, lp;
    orr_transform_vert(v, batch->orrery, frame, params, wp, wn, lp);
    float4x4 vp_m = vfx_mat4_from_arr(frame.view_proj);

    OrreryOpaqueOut o;
    o.pos     = vp_m * float4(wp, 1.0f);
    o.wp      = wp;
    o.wn      = wn;
    o.lp      = lp;
    o.uv      = float2(vfx_vert_u(v.mat_part), vfx_vert_v(v.mat_part));
    o.ao      = saturate(v.ao);
    o.mat_sub = v.mat_part & 0xFFFFu;
    return o;
}

fragment half4 vfx_orrery_opaque_fs(
    OrreryOpaqueOut in                      [[stage_in]],
    constant VfxFrameGpu& frame             [[buffer(VFX_B_FRAME)]],
    device const VfxBatch* batch            [[buffer(VFX_B_BATCH)]],
    constant BowMood& mood                  [[buffer(12)]],
    constant VfxOrreryDrawParams& params    [[buffer(VFX_B_PARAMS)]],
    depth2d<float> shadow_tex               [[texture(VFX_T_SHADOW)]],
    texture2d<half> detail_tex              [[texture(VFX_T_DETAIL)]],
    texture2d<half> ramp_tex                [[texture(VFX_T_RAMP)]],
    sampler lin_clamp                       [[sampler(VFX_S_LINEAR_CLAMP)]],
    sampler lin_repeat                      [[sampler(VFX_S_LINEAR_REPEAT)]],
    sampler shadow_cmp                      [[sampler(VFX_S_SHADOW_CMP)]]
) {
    VfxOrreryState o = batch->orrery;
    float3 C = orr_center(o, frame);
    float3 cam_pos = float3(frame.cam_x, frame.cam_y, frame.cam_z);
    bool   m_ok    = orr_mood_valid(mood);
    float3 m_sd    = float3(mood.sun_dir_disc[0], mood.sun_dir_disc[1], mood.sun_dir_disc[2]);
    float3 sun_dir = (m_ok && dot(m_sd, m_sd) > 0.25f)
        ? normalize(m_sd)
        : normalize(float3(frame.sun_x, frame.sun_y, frame.sun_z) + float3(1e-6f));
    float3 sun_col  = m_ok ? max(float3(mood.sun_col_eclipse[0], mood.sun_col_eclipse[1], mood.sun_col_eclipse[2]), float3(0.0f)) : kOrrSunColor;
    float3 sky_col  = m_ok ? max(float3(mood.amb_sky_gtao[0], mood.amb_sky_gtao[1], mood.amb_sky_gtao[2]), float3(0.0f)) : kOrrSkyColor;
    float3 gnd_col  = m_ok ? max(float3(mood.amb_gnd_ibl[0], mood.amb_gnd_ibl[1], mood.amb_gnd_ibl[2]), float3(0.0f)) : kOrrGndColor;
    float  eclipse  = m_ok ? saturate(mood.sun_col_eclipse[3]) : 0.0f;
    float  dawn_w   = m_ok ? saturate(mood.ambient_motes[3]) : 0.0f;
    float  vfx_gain = (m_ok && mood.grade_params[3] > 0.01f) ? clamp(mood.grade_params[3], 0.45f, 2.2f) : 1.0f;
    float3 n = normalize(in.wn + float3(1e-6f));
    float3 v = normalize(cam_pos - in.wp + float3(1e-6f));
    float ndv = saturate(dot(n, v));
    float t = frame.time;

    uint tier = min(vfx_orrery_tier(o.tier_seed), 3u);
    float tier_f = float(tier) * (1.0f / 3.0f);
    uint ring_hit = vfx_orrery_ring_hit(o.tier_seed);
    float flash = max(o.flash_env, 0.0f);
    float pulse = 0.85f + 0.15f * sin(t * (2.0f * M_PI_F * 0.42f)); /* 0.42 Hz heartbeat */

    float3 flash_col = mix(float3(26.0f, 12.5f, 3.8f), float3(34.0f, 11.5f, 4.8f),
                           (tier >= 3u) ? 1.0f : tier_f * 0.55f);
    float3 energy_col = mix(kOrrAmber, kOrrCrimson, 0.35f + 0.65f * tier_f);

    uint mat = in.mat_sub & 0xFFu;
    uint sub = (in.mat_sub >> 8u) & 0xFFu;

    /* ---- Event-Horizon Parallax-Void Singularity Sphere (R_eh = 1.55 m) ---- */
    if (mat == VFX_VERT_MAT_VOID_CORE || params.part_id == VFX_ORRERY_PART_CORE) {
        float3 r_dir = normalize(in.wp - C + float3(1e-6f));
        /* Two-layer parallax interior (deep abyssal swirl, stays pitch-dark) */
        float2 p_uv0 = (r_dir.xy - v.xy * 0.45f) * 0.85f + float2(t * 0.04f, -t * 0.025f);
        float2 p_uv1 = (r_dir.xz - v.xz * 0.90f) * 1.65f + float2(-t * 0.06f, t * 0.05f);
        float n0 = float(detail_tex.sample(lin_repeat, p_uv0).r);
        float n1 = float(detail_tex.sample(lin_repeat, p_uv1).g);
        float swirl = smoothstep(0.45f, 0.92f, n0) * (1.0f - ndv * 0.55f);
        float glint = pow(saturate(1.0f - n1 * 3.8f), 3.0f) * 0.35f;

        float3 void_col = kOrrVoid
            + kOrrViolet  * (swirl * 0.012f)
            + kOrrCrimson * (glint * 0.018f * (0.4f + tier_f));

        /* Razor-bright photon-ring Fresnel + subtle relativistic Doppler asymmetry */
        float f = 1.0f - ndv;
        float rim_soft  = pow(f, 5.8f);
        float rim_razor = pow(f, 14.0f);
        float3 eq_vel = normalize(cross(float3(0.0f, 1.0f, 0.0f), r_dir) + float3(1e-5f));
        float doppler = clamp(1.0f + 0.38f * dot(eq_vel, v), 0.62f, 1.45f);
        float3 ph_col = mix(kOrrPhoton, float3(11.5f, 4.2f, 1.45f), tier_f * 0.55f);
        float3 rim_flash = (tier >= 3u)
            ? mix(float3(30.0f, 2.8f, 0.7f), float3(36.0f, 26.0f, 15.0f), rim_razor)
            : flash_col;

        float3 rim_energy = mix(mix(kOrrCrimson, energy_col, 0.45f), float3(4.2f, 3.1f, 1.45f), dawn_w * 0.85f);
        float3 ph_mood = mix(ph_col, float3(13.5f, 3.2f, 0.75f), eclipse * 0.55f);
        ph_mood = mix(ph_mood, float3(12.0f, 9.6f, 5.4f), dawn_w * 0.80f);
        float3 core_base = mix(void_col, float3(0.45f, 0.34f, 0.18f), dawn_w * 0.75f);
        float  ecl_boost = (1.0f + 0.65f * eclipse) * vfx_gain;
        float3 col = core_base
            + rim_energy * (rim_soft * 1.15f * pulse * ecl_boost)
            + ph_mood * (rim_razor * 2.9f * doppler * (1.0f + 0.45f * tier_f) * ecl_boost)
            + rim_flash * (flash * (0.003f + 0.98f * pow(f, 4.8f)));

        /* Minimal fog so the abyssal eclipse hole cuts starkly through the sky */
        float4 fog = orr_eval_fog(in.wp, cam_pos, sun_dir, mood);
        col = mix(col, fog.rgb, fog.a * 0.05f);
        return half4(half3(clamp(col, 0.0f, 48.0f)), 0.0h);
    }

    /* ---- Fractured Obsidian, Hammered Gold & Engraved Rune Seams ---- */
    float2 d_uv = in.uv * float2(3.5f, 2.0f) + float2(float(sub) * 0.17f, 0.0f);
    half2 det = detail_tex.sample(lin_repeat, d_uv).rg;
    half2 det_x = detail_tex.sample(lin_repeat, d_uv + float2(0.015f, 0.0f)).rg;
    half2 det_y = detail_tex.sample(lin_repeat, d_uv + float2(0.0f, 0.015f)).rg;
    float fbm = float(det.r);
    float wor = float(det.g);

    /* Cheap world-space micro-bump from detail noise */
    float2 grad = float2(float(det_x.r - det.r), float(det_y.r - det.r));
    float3 t_vec = normalize(cross(fabs(n.y) < 0.9f ? float3(0.0f, 1.0f, 0.0f) : float3(1.0f, 0.0f, 0.0f), n));
    float3 b_vec = cross(n, t_vec);
    float bump_str = (mat == VFX_VERT_MAT_GOLD) ? 0.55f : 0.30f;
    float3 nb = normalize(n - (t_vec * grad.x + b_vec * grad.y) * bump_str);

    float4x4 lvp_m = vfx_mat4_from_arr(frame.light_view_proj);
    float sh = orr_shadow_pcf(shadow_tex, shadow_cmp, lvp_m, in.wp, n, sun_dir);

    /* Core-facing singularity illumination (lights inner faces of rings & shards) */
    float3 to_core = C - in.wp;
    float core_d2 = max(dot(to_core, to_core), 1.0f);
    float3 l_core = to_core * rsqrt(core_d2);
    float core_att = 22.0f / (core_d2 + 4.0f);
    float3 core_irr = mix(float3(4.2f, 1.45f, 0.32f), float3(5.8f, 0.65f, 0.16f), tier_f * 0.78f)
                    * (core_att * pulse * (1.0f + 2.8f * flash));

    float3 albedo = kOrrObsidian;
    float3 f0 = float3(0.055f);
    float metallic = 0.0f;
    float rough = 0.24f;
    float3 emit = float3(0.0f);

    bool is_hit_ring = (ring_hit != 0u) && (ring_hit - 1u == params.part_id);
    float hit_boost = is_hit_ring ? (1.0f + 1.8f * exp(-max(o.hit_age, 0.0f) * 3.5f)) : 1.0f;

    if (mat == VFX_VERT_MAT_GOLD) {
        /* Tarnished antique-gold bevels with darkened patina in crevices */
        albedo = kOrrGold * (0.70f + 0.38f * fbm) * mix(0.55f, 1.0f, in.ao);
        f0 = albedo;
        metallic = 0.88f;
        rough = clamp(0.28f + 0.24f * wor, 0.24f, 0.54f);
        /* Smoldering crimson-amber edge glow during detonation */
        emit = energy_col * (flash * 0.72f * (1.0f - in.ao * 0.5f));
    } else if (mat == VFX_VERT_MAT_RUNE) {
        albedo = kOrrObsidian * 1.25f;
        f0 = kOrrGold * 0.45f;
        metallic = 0.38f;
        rough = 0.32f;
        /* Engraved geometric rune cadence + traveling blood-crimson / molten-amber wave */
        float wave = 0.5f + 0.5f * sin(in.uv.x * 37.699f - t * (2.6f + 1.5f * tier_f) + float(params.part_id) * 2.1f);
        float glyph = smoothstep(0.22f, 0.62f, sin(in.uv.x * 94.247f) * 0.5f + 0.5f * fbm);
        float r_u = saturate(0.45f + 0.55f * wave);
        uint r_row = (tier >= 2u) ? VFX_RAMP_CRIMSON : VFX_RAMP_GOLD_EMBER;
        float3 rc = float3(ramp_tex.sample(lin_clamp, float2(r_u, (float(r_row) + 0.5f) * 0.25f)).rgb);
        float3 rune_col = mix(float3(3.8f, 1.15f, 0.14f), float3(5.4f, 0.24f, 0.05f),
                              saturate(0.22f + tier_f * 0.72f + 0.35f * float(params.part_id == VFX_ORRERY_PART_RING2)));
        rune_col = mix(rune_col, rune_col * (0.6f + 0.9f * rc), 0.35f);
        emit = rune_col * ((0.55f + 0.95f * wave) * (0.55f + 0.65f * glyph) * pulse * hit_boost * (1.0f + 2.5f * flash));
    } else {
        /* VFX_VERT_MAT_OBSIDIAN (default): scorched blackened obsidian/iron */
        albedo = kOrrObsidian * (0.72f + 0.42f * fbm);
        f0 = float3(0.055f, 0.046f, 0.044f);
        metallic = 0.18f;
        rough = clamp(0.22f + 0.16f * fbm, 0.18f, 0.42f);
        /* Smoldering blood-crimson / molten-amber fracture seams embedded in the obsidian */
        float seam = 1.0f - smoothstep(0.03f, 0.13f, wor);
        float seam_wave = 0.45f + 0.55f * sin(in.lp.x * 1.4f + in.lp.z * 1.4f - t * 1.8f);
        float3 seam_col = mix(kOrrCrimson, kOrrAmber, seam_wave * (0.55f - 0.30f * tier_f));
        emit = seam_col * (seam * seam_wave * (0.38f + 0.75f * tier_f + 2.5f * flash) * hit_boost);
    }

    float ndv_b = max(dot(nb, v), 1e-3f);
    float3 F_v = f0 + (1.0f - f0) * pow(1.0f - saturate(ndv_b), 5.0f);
    float3 kd = (1.0f - metallic) * (1.0f - F_v);

    /* Sun GGX + diffuse */
    float3 h_sun = normalize(sun_dir + v + float3(1e-6f));
    float ndl_s = saturate(dot(nb, sun_dir));
    float ndh_s = saturate(dot(nb, h_sun));
    float vdh_s = saturate(dot(v, h_sun));
    float3 F_s = f0 + (1.0f - f0) * pow(1.0f - vdh_s, 5.0f);
    float D_s = orr_ggx_d(ndh_s, rough);
    float3 spec_sun = F_s * (D_s * ndl_s * 0.32f);
    float3 diff_sun = kd * albedo * ndl_s;
    float3 lit_sun = sun_col * (diff_sun + spec_sun) * mix(0.10f, 1.0f, sh);

    /* Core GGX + diffuse */
    float3 h_c = normalize(l_core + v + float3(1e-6f));
    float ndl_c = saturate(dot(nb, l_core));
    float ndh_c = saturate(dot(nb, h_c));
    float3 F_c = f0 + (1.0f - f0) * pow(1.0f - saturate(dot(v, h_c)), 5.0f);
    float D_c = orr_ggx_d(ndh_c, rough);
    float3 core_irr_m = mix(core_irr * (1.0f + 0.45f * eclipse), float3(4.5f, 3.6f, 2.0f) * (core_att * pulse), dawn_w * 0.75f);
    float3 lit_core = core_irr_m * (kd * albedo * ndl_c + F_c * (D_c * ndl_c * 0.30f));

    /* Hemisphere ambient + metallic sky reflection (BowMood-driven) */
    float3 hemi = mix(gnd_col, sky_col, saturate(nb.y * 0.5f + 0.5f));
    float3 r_vec = reflect(-v, nb);
    float3 env_lo = m_ok ? (gnd_col * 1.25f) : float3(0.24f, 0.11f, 0.07f);
    float3 env_hi = m_ok ? (sky_col * 1.65f) : float3(0.42f, 0.22f, 0.20f);
    float3 env_col = mix(env_lo, env_hi, saturate(r_vec.y * 0.5f + 0.5f));
    env_col += sun_col * (pow(saturate(dot(r_vec, sun_dir)), 10.0f) * 0.45f);
    float3 amb = (kd * albedo * hemi * 1.1f + F_v * env_col * (0.45f + 0.55f * (1.0f - rough))) * in.ao;

    float3 emit_m = mix(emit * (1.0f + 0.55f * eclipse),
                        float3(dot(emit, float3(0.35f, 0.50f, 0.15f))) * float3(1.55f, 1.25f, 0.68f),
                        dawn_w * 0.80f) * vfx_gain;
    float3 col = amb + lit_sun + lit_core + emit_m;
    float4 fog = orr_eval_fog(in.wp, cam_pos, sun_dir, mood);
    col = mix(col, fog.rgb, fog.a * 0.55f);

    /* World opaque: MUST write _hdrTex.a = 0.0h */
    return half4(half3(clamp(col, 0.0f, 48.0f)), 0.0h);
}

/* ============================================================================
 * 2. L1 / L6 — Transparent Photon-Ring Fresnel & Eclipse-Veil Shell (P2 Trans)
 * ============================================================================ */

struct OrreryShellOut {
    float4 pos [[position]];
    float3 wp;
    float3 wn;
    float3 lp;
};

vertex OrreryShellOut vfx_orrery_shell_vs(
    uint vid                                [[vertex_id]],
    constant VfxFrameGpu& frame             [[buffer(VFX_B_FRAME)]],
    device const VfxBatch* batch            [[buffer(VFX_B_BATCH)]],
    device const VfxMeshVert* mesh_vb       [[buffer(VFX_B_MESH_VB)]],
    constant VfxOrreryDrawParams& params    [[buffer(VFX_B_PARAMS)]]
) {
    VfxOrreryState o = batch->orrery;
    VfxMeshVert v = mesh_vb[vid];
    float3 C = orr_center(o, frame);
    bool is_veil = (params.flags & 1u) != 0u;
    float cscale = (o.core_scale > 0.01f) ? o.core_scale : 1.0f;
    float rad = (params.scale > 0.01f)
        ? params.scale
        : (is_veil ? (VFX_ORRERY_R_RING * 1.75f) : VFX_ORRERY_R_PH);
    if (!is_veil) rad *= cscale;

    float3 lp = float3(v.px, v.py, v.pz);
    float3 wp = C + lp * rad;
    float4x4 vp_m = vfx_mat4_from_arr(frame.view_proj);

    OrreryShellOut out;
    out.pos = vp_m * float4(wp, 1.0f);
    out.wp  = wp;
    out.wn  = normalize(float3(v.nx, v.ny, v.nz) + float3(1e-6f));
    out.lp  = lp;
    return out;
}

fragment half4 vfx_orrery_shell_fs(
    OrreryShellOut in                       [[stage_in]],
    constant VfxFrameGpu& frame             [[buffer(VFX_B_FRAME)]],
    device const VfxBatch* batch            [[buffer(VFX_B_BATCH)]],
    constant BowMood& mood                  [[buffer(12)]],
    constant VfxOrreryDrawParams& params    [[buffer(VFX_B_PARAMS)]],
    texture2d<half> detail_tex              [[texture(VFX_T_DETAIL)]],
    texture2d<half> ramp_tex                [[texture(VFX_T_RAMP)]],
    sampler lin_clamp                       [[sampler(VFX_S_LINEAR_CLAMP)]],
    sampler lin_repeat                      [[sampler(VFX_S_LINEAR_REPEAT)]]
) {
    VfxOrreryState o = batch->orrery;
    float3 cam_pos = float3(frame.cam_x, frame.cam_y, frame.cam_z);
    float3 n = normalize(in.wn + float3(1e-6f));
    float3 v = normalize(cam_pos - in.wp + float3(1e-6f));
    float ndv = saturate(fabs(dot(n, v)));
    float t = frame.time;
    bool  m_ok     = orr_mood_valid(mood);
    float eclipse  = m_ok ? saturate(mood.sun_col_eclipse[3]) : 0.0f;
    float dawn_w   = m_ok ? saturate(mood.ambient_motes[3]) : 0.0f;
    float vfx_gain = (m_ok && mood.grade_params[3] > 0.01f) ? clamp(mood.grade_params[3], 0.45f, 2.2f) : 1.0f;

    /* Deep eclipse-veil sky darkening pass (T ≈ 0.16 behind the core; lifts in Radiant Dawn) */
    if ((params.flags & 1u) != 0u) {
        float veil = pow(ndv, 1.45f) * mix(0.84f, 0.94f, eclipse) * (1.0f - 0.85f * dawn_w);
        float n_soft = float(detail_tex.sample(lin_repeat, in.lp.xy * 0.75f + float2(t * 0.02f, 0.0f)).r);
        veil *= (0.90f + 0.16f * n_soft);
        veil = clamp(veil, 0.0f, 0.94f);
        float3 tint = mix(float3(0.024f, 0.002f, 0.006f), float3(0.002f, 0.0004f, 0.0015f), ndv) * veil;
        return half4(half3(tint), half(veil));
    }

    /* L1/L6 photon-ring Fresnel corona shell (R_ph = 1.68 m) */
    uint tier = min(vfx_orrery_tier(o.tier_seed), 3u);
    float tier_f = float(tier) * (1.0f / 3.0f);
    float flash = max(o.flash_env, 0.0f);
    float pulse = 0.88f + 0.12f * sin(t * (2.0f * M_PI_F * 0.42f));

    float f = 1.0f - ndv;
    float2 suv = float2(atan2(in.lp.z, in.lp.x) * (1.0f / (2.0f * M_PI_F)) + t * 0.11f,
                        in.lp.y * 0.5f + 0.5f - t * 0.05f);
    float n0 = float(detail_tex.sample(lin_repeat, suv * float2(3.0f, 2.0f)).r);

    /* Crisp photon ring peaking near limb, smoothly vanishing right at silhouette */
    float ring = exp2(-36.0f * (f - 0.82f) * (f - 0.82f));
    float corona = pow(f, 3.2f) * (1.0f - smoothstep(0.92f, 1.0f, f)) * (0.65f + 0.70f * n0);
    float3 eq_vel = normalize(cross(float3(0.0f, 1.0f, 0.0f), n) + float3(1e-5f));
    float doppler = clamp(1.0f + 0.42f * dot(eq_vel, v), 0.58f, 1.48f);

    uint r_row = (tier >= 2u) ? VFX_RAMP_CRIMSON : VFX_RAMP_GOLD_EMBER;
    float3 rc = float3(ramp_tex.sample(lin_clamp, float2(saturate(0.35f + 0.65f * f), (float(r_row) + 0.5f) * 0.25f)).rgb);
    float3 ph_col = mix(kOrrPhoton, float3(12.0f, 4.4f, 1.5f), tier_f * 0.60f);
    float3 halo_col = mix(mix(kOrrCrimson, kOrrAmber, 0.45f), kOrrCrimson * 1.35f, tier_f) * (0.65f + 0.65f * rc);

    if (m_ok) {
        float3 cor_c = float3(mood.corona_col_gain[0], mood.corona_col_gain[1], mood.corona_col_gain[2]);
        halo_col = mix(halo_col, cor_c * 1.65f, eclipse * 0.55f);
        ph_col   = mix(ph_col, float3(12.5f, 9.8f, 5.6f), dawn_w * 0.80f);
        halo_col = mix(halo_col, float3(4.2f, 3.1f, 1.5f), dawn_w * 0.80f);
    }
    float3 rgb = (ph_col * (ring * 1.25f) + halo_col * (corona * 0.90f))
               * (doppler * pulse * (1.0f + 2.2f * flash) * (1.0f + 0.55f * eclipse) * vfx_gain);
    return half4(half3(clamp(rgb, 0.0f, 48.0f)), 0.0h);
}

/* ============================================================================
 * 3. L8 — 540p Scissor-Bounded 12-Tap IGN-Jittered Volumetric God-Ray Halo (P4)
 * ============================================================================ */

struct OrreryGodrayOut {
    float4 pos [[position]];
    float2 uv;
};

vertex OrreryGodrayOut vfx_orrery_godray_vs(uint vid [[vertex_id]]) {
    float2 uv = float2(float((vid << 1u) & 2u), float(vid & 2u));
    OrreryGodrayOut o;
    o.pos = float4(uv.x * 2.0f - 1.0f, 1.0f - uv.y * 2.0f, 0.0f, 1.0f);
    o.uv  = uv;
    return o;
}

fragment half4 vfx_orrery_godray_fs(
    OrreryGodrayOut in                      [[stage_in]],
    constant VfxFrameGpu& frame             [[buffer(VFX_B_FRAME)]],
    device const VfxBatch* batch            [[buffer(VFX_B_BATCH)]],
    depth2d<float, access::read> depth_tex  [[texture(VFX_T_DEPTH)]],
    texture2d<half> half_lin_z              [[texture(VFX_T_HALF_LIN_Z)]],
    sampler lin_clamp                       [[sampler(VFX_S_LINEAR_CLAMP)]],
    sampler pt_clamp                        [[sampler(VFX_S_POINT_CLAMP)]]
) {
    (void)lin_clamp;
    VfxOrreryState o = batch->orrery;
    float3 C = orr_center(o, frame);
    float4x4 vp_m   = vfx_mat4_from_arr(frame.view_proj);
    float4x4 proj_m = vfx_mat4_from_arr(frame.proj_mat);

    float4 clip = vp_m * float4(C, 1.0f);
    if (clip.w <= 0.5f) return half4(0.0h);

    float3 ndc = clip.xyz / clip.w;
    float2 c_uv = float2(ndc.x * 0.5f + 0.5f, 0.5f - ndc.y * 0.5f);
    float z_core_vp = vfx_world_ndc_to_vp_z(saturate(ndc.z));
    float z_core_lin = clip.w;

    float aspect = (frame.aspect > 0.1f)
        ? frame.aspect
        : (float(max(frame.width, 1u)) / float(max(frame.height, 1u)));
    float2 d_uv = in.uv - c_uv;
    float r_scr = length(float2(d_uv.x * aspect, d_uv.y));

    float flash = max(o.flash_env, 0.0f);
    float proj_y = fabs(proj_m[1][1]);
    float r_halo_m = 22.0f * (1.0f + 0.35f * min(flash, 1.5f));
    float r_max = clamp(r_halo_m * 0.5f * proj_y / max(z_core_lin, 1.0f), 0.04f, 0.95f);
    if (r_scr >= r_max) return half4(0.0h);

    /* Fade out over foreground occluders strictly in front of the Orrery */
    float z_here = float(half_lin_z.sample(pt_clamp, in.uv).r);
    float fg_fade = smoothstep(z_core_lin - 10.0f, z_core_lin - 2.0f, z_here);
    if (fg_fade <= 1e-3f) return half4(0.0h);

    /* 12-tap static IGN-jittered radial march (no TAA -> static avoids boiling) */
    float jitter = vfx_ign(in.pos.xy);
    float2 full_res = float2(float(max(frame.width, 1u)), float(max(frame.height, 1u)));
    float2 max_px = full_res - 1.0f;

    float accum = 0.0f;
    float w_sum = 0.0f;
    const uint kTaps = 12u;
    for (uint i = 0u; i < kTaps; ++i) {
        float s = (float(i) + jitter) * (1.0f / float(kTaps));
        float2 s_uv = mix(in.uv, c_uv, s * 0.88f);
        float w = exp2(-1.65f * s);
        if (s_uv.x >= 0.0f && s_uv.x <= 1.0f && s_uv.y >= 0.0f && s_uv.y <= 1.0f) {
            uint2 sp = uint2(clamp(s_uv * full_res, float2(0.0f), max_px));
            float z_s = depth_tex.read(sp);
            /* Rotating rings & void core have z_s < z_core_vp -> carve live shafts */
            float unocc = (!vfx_is_viewmodel_z(z_s) && z_s >= z_core_vp - 1e-4f) ? 1.0f : 0.0f;
            accum += unocc * w;
        }
        w_sum += w;
    }
    float vis = accum / max(w_sum, 1e-4f);

    /* Henyey-Greenstein forward-scattering envelope (g = 0.72) */
    float3 cam_pos = float3(frame.cam_x, frame.cam_y, frame.cam_z);
    float4x4 inv_vp = vfx_mat4_from_arr(frame.inv_view_proj);
    float4 rw = inv_vp * float4(in.uv.x * 2.0f - 1.0f, 1.0f - in.uv.y * 2.0f, 0.5f, 1.0f);
    float3 rd = normalize(rw.xyz / max(rw.w, 1e-5f) - cam_pos + float3(1e-6f));
    float3 to_c = normalize(C - cam_pos + float3(1e-6f));
    float cos_th = dot(rd, to_c);
    const float g = 0.72f;
    float denom = max(1.0f + g * g - 2.0f * g * cos_th, 0.04f);
    float hg = clamp((1.0f - g * g) / (denom * sqrt(denom)) * 0.14f, 0.0f, 2.2f);

    /* Keep the inner event horizon dark; fall off smoothly to scissor edge */
    float r_eh_scr = VFX_ORRERY_R_EH * 0.5f * proj_y / max(z_core_lin, 1.0f);
    float inner_mask = smoothstep(r_eh_scr * 0.95f, r_eh_scr * 1.55f, r_scr);
    float outer_fall = pow(1.0f - r_scr / r_max, 2.1f);

    uint tier = min(vfx_orrery_tier(o.tier_seed), 3u);
    float tier_f = float(tier) * (1.0f / 3.0f);
    float pulse = 0.88f + 0.12f * sin(frame.time * (2.0f * M_PI_F * 0.42f));
    float core_prox = 1.0f - saturate(r_scr / max(r_max * 0.55f, 1e-4f));
    float3 ray_base = mix(float3(2.25f, 0.86f, 0.18f), float3(2.95f, 0.24f, 0.06f), tier_f * 0.78f);
    float3 ray_hot  = (tier >= 3u) ? float3(4.2f, 2.55f, 1.35f) : float3(3.4f, 2.15f, 1.05f);
    float3 ray_col  = mix(ray_base, ray_hot, saturate(core_prox * 0.35f + min(flash, 1.0f) * 0.45f));

    float intensity = 0.34f * pulse * (1.0f + 2.4f * min(flash, 2.0f));
    float3 rgb = ray_col * (vis * hg * inner_mask * outer_fall * fg_fade * intensity);

    /* Premultiplied additive in P4 (a = 0) */
    return half4(half3(clamp(rgb, 0.0f, 12.0f)), 0.0h);
}
