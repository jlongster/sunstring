/*
 * bow Wave 8 — Playground Creature Lab 128 m Lit Studio Stage & SDF/Flow Bakers
 *
 * Compile:
 *   xcrun -sdk macosx metal -std=metal3.2 -mmacosx-version-min=15.0 -O3 \
 *     -ffast-math -Wall -Wextra -Werror \
 *     -I bow_mac/mac -I shaders -I shaders/lib -c shaders/lab_stage.metal
 *
 * Invariants:
 *   - ZERO 3-lane vectors in ANY GPU buffer struct.
 *   - Outputs positive HDR alpha (+1.0h) on opaque studio surfaces so the
 *     signed enemy mask (_hdrTex.a = -0.7h / -1.0h) is never triggered.
 *   - Matches EdLabStageGpu (128 B) & HordeLightEnv (64 B) in ed_anim_abi.h.
 *
 * EdLabStageGpu.flags:
 *   b0  LAB_STAGE_F_TURNTABLE   (rotating compass ring ticks)
 *   b1  LAB_STAGE_F_SHOW_GRID   (AA minor/major metric grid)
 *   b2  LAB_STAGE_F_SHOW_LURE   (player lure ground ring + beacon)
 *   b3  LAB_STAGE_F_SHOW_RINGS  (2/5/10/20/40/64 m range rings)
 *   b4  LAB_STAGE_F_HAS_SHADOW  (sample shadow_tex 9-tap PCF)
 *   b5  LAB_STAGE_F_HAS_AO      (sample contact_ao)
 *   b6  LAB_STAGE_F_SKIRMISH    (2-faction Ally-vs-Horde centerline tint)
 *   b7  LAB_STAGE_F_WIREFRAME   (wireframe hint for host)
 *   b8..10  force_lod (0=auto, 1..4=LOD0..3)
 *
 * Entry points:
 *   1. lab_sky_vs / lab_sky_fs               (fullscreen tri, vid 0..2)
 *   2. lab_disc_vs / lab_disc_fs             (96-seg disc, 288 verts, zero discard)
 *   3. lab_disc_skirt_vs / lab_disc_skirt_fs (96-seg beveled diorama rim, 576 verts)
 *   4. lab_obstacle_vs / lab_obstacle_fs     (36 verts/inst, up to ED_MAX_LAB_OBSTACLES)
 *   5. lab_lure_vs / lab_lure_fs             (24-vert floating diamond beacon)
 *   6. lab_bake_sdf_cs                       (512x512 RGBA16F {h, sdf, gx, gz})
 *   7. lab_bake_flow_cs                      (256x256 RG8Snorm flow toward lure)
 */

#include <metal_stdlib>
using namespace metal;

#include "horde_common.h"
#include "ed_anim_abi.h"

#define LAB_STAGE_F_TURNTABLE   (1u << 0)
#define LAB_STAGE_F_SHOW_GRID   (1u << 1)
#define LAB_STAGE_F_SHOW_LURE   (1u << 2)
#define LAB_STAGE_F_SHOW_RINGS  (1u << 3)
#define LAB_STAGE_F_HAS_SHADOW  (1u << 4)
#define LAB_STAGE_F_HAS_AO      (1u << 5)
#define LAB_STAGE_F_SKIRMISH    (1u << 6)

#define LAB_SKIRT_SEGS          96u
#define LAB_SKIRT_DEPTH_M       1.8f

struct alignas(16) EdLabObstacleGpu { /* 32 B — zero 3-lane vectors */
    float4 pos_r;    /* xyz = base center (m), w = cylinder radius (m) */
    float4 ext_kind; /* x = half_x, y = height, z = half_z, w = 0:pillar, 1:platform box */
};

static_assert(sizeof(EdLabObstacleGpu) == 32, "EdLabObstacleGpu size");

/* -------------------------------------------------------------------------- */
/* Helpers                                                                    */
/* -------------------------------------------------------------------------- */

static inline float lab_pristine_grid(float2 uv, float2 line_width) {
    float2 ddx = dfdx(uv);
    float2 ddy = dfdy(uv);
    float2 uv_deriv = max(float2(length(float2(ddx.x, ddy.x)),
                                 length(float2(ddx.y, ddy.y))),
                          float2(1e-5f));
    bool2  invert = line_width > 0.5f;
    float2 target = select(line_width, 1.0f - line_width, invert);
    float2 draw_w = clamp(target, uv_deriv, float2(0.5f));
    float2 line_aa = uv_deriv * 1.5f;
    float2 grid_uv = abs(fract(uv) * 2.0f - 1.0f);
    grid_uv = select(1.0f - grid_uv, grid_uv, invert);
    float2 g2 = smoothstep(draw_w + line_aa, draw_w - line_aa, grid_uv);
    g2 *= clamp(target / draw_w, 0.0f, 1.0f);
    g2 = mix(g2, target, clamp(uv_deriv * 2.0f - 1.0f, 0.0f, 1.0f));
    g2 = select(g2, 1.0f - g2, invert);
    return mix(g2.x, 1.0f, g2.y);
}

static inline float lab_aa_ring(float r, float r0, float half_w_m) {
    float fw = max(fwidth(r), 0.002f);
    float w  = max(half_w_m, fw * 0.75f);
    float v  = 1.0f - smoothstep(w - fw, w + fw, abs(r - r0));
    return v * clamp(half_w_m / w, 0.25f, 1.0f);
}

static inline float lab_sample_shadow_pcf(
    depth2d<float> shadow_tex,
    sampler shadow_cmp,
    constant HordeFrameGpu &frame,
    float3 wp
) {
    float4x4 lvp = horde_mat4_from_arr(frame.light_view_proj);
    float4 lp = lvp * float4(wp, 1.0f);
    if (abs(lp.w) < 1e-6f) return 1.0f;
    float3 ndc = lp.xyz / lp.w;
    float2 suv = float2(ndc.x * 0.5f + 0.5f, 0.5f - ndc.y * 0.5f);
    if (suv.x < 0.002f || suv.x > 0.998f || suv.y < 0.002f || suv.y > 0.998f) return 1.0f;
    float z = clamp(ndc.z - 0.0012f, 0.0f, 1.0f);
    float2 texel = 1.0f / float2(max(shadow_tex.get_width(), 1u), max(shadow_tex.get_height(), 1u));
    float sum = 0.0f;
    for (int dy = -1; dy <= 1; ++dy) {
        for (int dx = -1; dx <= 1; ++dx) {
            sum += shadow_tex.sample_compare(shadow_cmp, suv + float2(dx, dy) * texel * 1.25f, z);
        }
    }
    return sum * (1.0f / 9.0f);
}

static inline float3 lab_ggx_spec(float3 n, float3 v, float3 l, float rough, float3 f0) {
    float3 h = normalize(v + l);
    float ndh = max(dot(n, h), 0.0f);
    float ndv = max(dot(n, v), 1e-3f);
    float ndl = max(dot(n, l), 0.0f);
    float vdh = max(dot(v, h), 0.0f);
    float a   = max(rough * rough, 0.02f);
    float a2  = a * a;
    float d_den = ndh * ndh * (a2 - 1.0f) + 1.0f;
    float D   = a2 / max(HORDE_PI * d_den * d_den, 1e-5f);
    float k   = (rough + 1.0f) * (rough + 1.0f) * 0.125f;
    float gv  = ndv / (ndv * (1.0f - k) + k);
    float gl  = ndl / (ndl * (1.0f - k) + k);
    float3 F  = f0 + (1.0f - f0) * pow(1.0f - vdh, 5.0f);
    return (D * gv * gl * F) / max(4.0f * ndv * ndl, 1e-4f);
}

/* -------------------------------------------------------------------------- */
/* 1. Studio Cyclorama / Sky Sweep                                            */
/* -------------------------------------------------------------------------- */

struct LabSkyVOut {
    float4 pos [[position]];
    float2 ndc;
};

vertex LabSkyVOut lab_sky_vs(uint vid [[vertex_id]]) {
    float2 p = float2((vid == 1u) ? 3.0f : -1.0f, (vid == 2u) ? 3.0f : -1.0f);
    LabSkyVOut o;
    o.pos = float4(p, 0.9999f, 1.0f);
    o.ndc = p;
    return o;
}

fragment half4 lab_sky_fs(
    LabSkyVOut              in    [[stage_in]],
    constant HordeFrameGpu &frame [[buffer(0)]],
    constant EdLabStageGpu &stage [[buffer(1)]],
    constant HordeLightEnv &env   [[buffer(2)]]
) {
    float4x4 ivp = horde_mat4_from_arr(frame.inv_view_proj);
    float4 p0 = ivp * float4(in.ndc, 0.0f, 1.0f);
    float4 p1 = ivp * float4(in.ndc, 1.0f, 1.0f);
    float3 rd = normalize((p1.xyz / max(abs(p1.w), 1e-6f)) - (p0.xyz / max(abs(p0.w), 1e-6f)));
    float3 sun_d = normalize(float3(stage.sun_dir_int[0], stage.sun_dir_int[1], stage.sun_dir_int[2]));

    float up = clamp(rd.y, -1.0f, 1.0f);
    float3 col;
    if (stage.light_preset == 0u) {
        /* Golden Hour warm dusk cyclorama */
        float3 zenith  = float3(0.11f, 0.19f, 0.38f);
        float3 horizon = float3(0.78f, 0.44f, 0.20f);
        float3 nadir   = float3(0.09f, 0.07f, 0.06f);
        col = (up >= 0.0f) ? mix(horizon, zenith, pow(up, 0.55f))
                           : mix(horizon * 0.55f, nadir, pow(-up, 0.45f));
        float sd = max(dot(rd, sun_d), 0.0f);
        col += float3(env.sun_r, env.sun_g, env.sun_b) * (pow(sd, 12.0f) * 0.14f + pow(sd, 256.0f) * 1.6f);
    } else if (stage.light_preset == 1u) {
        /* Neutral 18% mid-grey photography cyclorama */
        float3 zenith  = float3(0.24f, 0.25f, 0.27f);
        float3 horizon = float3(0.18f, 0.185f, 0.195f);
        float3 nadir   = float3(0.11f, 0.115f, 0.12f);
        col = (up >= 0.0f) ? mix(horizon, zenith, smoothstep(0.0f, 0.85f, up))
                           : mix(horizon, nadir, smoothstep(0.0f, 0.55f, -up));
        float sd = max(dot(rd, sun_d), 0.0f);
        col += float3(0.22f, 0.22f, 0.21f) * pow(sd, 16.0f);
    } else {
        /* Dark Studio (#0D0F14) for emissive / weakpoint / VFX inspection */
        float3 zenith  = float3(0.012f, 0.015f, 0.024f);
        float3 horizon = float3(0.042f, 0.050f, 0.072f);
        float3 nadir   = float3(0.008f, 0.010f, 0.014f);
        col = (up >= 0.0f) ? mix(horizon, zenith, pow(up, 0.45f))
                           : mix(horizon, nadir, pow(-up, 0.50f));
        float sd = max(dot(rd, -sun_d), 0.0f);
        col += float3(env.rim_r, env.rim_g, env.rim_b) * pow(sd, 8.0f) * 0.04f;
    }

    return half4(half3(col), 1.0h);
}

/* -------------------------------------------------------------------------- */
/* 2. 128 m AA-Grid Diorama Disc (96-seg fan, 288 verts, TBDR-HSR safe)       */
/* -------------------------------------------------------------------------- */

struct LabDiscVOut {
    float4 pos [[position]];
    float4 wp; /* xyz = world pos, w = disc_radius */
};

vertex LabDiscVOut lab_disc_vs(
    constant EdLabStageGpu &stage [[buffer(0)]],
    uint vid [[vertex_id]]
) {
    uint seg = (vid / 3u) % LAB_SKIRT_SEGS;
    uint sub = vid % 3u;
    float r = max(stage.disc_params[0], 4.0f);
    float2 xz = float2(0.0f);
    if (sub != 0u) {
        uint s = (sub == 1u) ? (seg + 1u) : seg;
        float ang = float(s) * (HORDE_TWO_PI / float(LAB_SKIRT_SEGS));
        xz = float2(cos(ang), sin(ang)) * r;
    }
    float4x4 vp = horde_mat4_from_arr(stage.view_proj);

    LabDiscVOut o;
    o.pos = vp * float4(xz.x, 0.0f, xz.y, 1.0f);
    o.wp  = float4(xz.x, 0.0f, xz.y, r);
    return o;
}

fragment half4 lab_disc_fs(
    LabDiscVOut             in         [[stage_in]],
    constant HordeFrameGpu &frame      [[buffer(0)]],
    constant EdLabStageGpu &stage      [[buffer(1)]],
    constant HordeLightEnv &env        [[buffer(2)]],
    depth2d<float>          shadow_tex [[texture(0)]],
    texture2d<half>         contact_ao [[texture(1)]],
    sampler                 shadow_cmp [[sampler(0)]],
    sampler                 lin_clamp  [[sampler(1)]]
) {
    float2 xz = in.wp.xz;
    float  disc_r = in.wp.w;
    float  r = length(xz);

    float minor_m = max(stage.disc_params[1], 0.25f);
    float major_m = max(stage.disc_params[2], minor_m * 2.0f);

    /* Preset-tuned base albedo & grid contrast */
    float3 base_col, minor_col, major_col, rim_col;
    float  rough = 0.72f;
    if (stage.light_preset == 0u) {
        base_col  = float3(0.14f, 0.13f, 0.12f);
        minor_col = float3(0.24f, 0.21f, 0.18f);
        major_col = float3(0.48f, 0.37f, 0.23f);
        rim_col   = float3(0.85f, 0.58f, 0.24f);
        rough     = 0.68f;
    } else if (stage.light_preset == 1u) {
        base_col  = float3(0.18f, 0.185f, 0.195f);
        minor_col = float3(0.26f, 0.27f, 0.285f);
        major_col = float3(0.42f, 0.44f, 0.47f);
        rim_col   = float3(0.55f, 0.62f, 0.72f);
        rough     = 0.78f;
    } else {
        base_col  = float3(0.032f, 0.036f, 0.048f);
        minor_col = float3(0.075f, 0.088f, 0.115f);
        major_col = float3(0.16f, 0.22f, 0.32f);
        rim_col   = float3(0.30f, 0.56f, 0.95f);
        rough     = 0.52f;
    }

    /* Subtle hero pedestal highlight near origin */
    float hero_pad = 1.0f - smoothstep(1.8f, 3.6f, r);
    float3 albedo = mix(base_col, base_col * 1.28f, hero_pad);

    /* Optional 2-faction Ally-vs-Horde skirmish floor tint */
    if ((stage.flags & LAB_STAGE_F_SKIRMISH) != 0u) {
        float side_fade = smoothstep(0.0f, 6.0f, abs(xz.x)) * (1.0f - smoothstep(disc_r * 0.6f, disc_r, r));
        float3 fac_col = (xz.x < 0.0f) ? float3(0.18f, 0.34f, 0.52f) : float3(0.48f, 0.16f, 0.12f);
        albedo = mix(albedo, fac_col, 0.18f * side_fade);
        float mid_line = 1.0f - smoothstep(0.0f, max(fwidth(xz.x), 0.01f) * 2.0f, abs(xz.x));
        albedo = mix(albedo, float3(0.95f, 0.78f, 0.42f), mid_line * 0.7f);
    }

    /* Pristine AA metric grid */
    float edge_fade = 1.0f - smoothstep(disc_r * 0.80f, disc_r - 0.35f, r);
    if ((stage.flags & LAB_STAGE_F_SHOW_GRID) != 0u) {
        float g_min = lab_pristine_grid(xz / minor_m, float2(0.018f));
        float g_maj = lab_pristine_grid(xz / major_m, float2(0.014f));
        albedo = mix(albedo, minor_col, g_min * 0.65f * edge_fade);
        albedo = mix(albedo, major_col, g_maj * 0.85f * edge_fade);

        /* Crisp origin X (red) and Z (blue) axes */
        float fwx = max(fwidth(xz.x), 0.002f);
        float fwz = max(fwidth(xz.y), 0.002f);
        float ax_z = 1.0f - smoothstep(0.015f, 0.015f + fwx * 1.5f, abs(xz.x));
        float ax_x = 1.0f - smoothstep(0.015f, 0.015f + fwz * 1.5f, abs(xz.y));
        albedo = mix(albedo, float3(0.82f, 0.20f, 0.20f), ax_x * 0.75f * edge_fade);
        albedo = mix(albedo, float3(0.18f, 0.42f, 0.88f), ax_z * 0.75f * edge_fade);
    }

    /* Concentric range rings (2, 5, 10, 20, 40 m) + outer diorama bevel */
    if ((stage.flags & LAB_STAGE_F_SHOW_RINGS) != 0u) {
        float rr = max(lab_aa_ring(r, 2.0f, 0.025f),
                   max(lab_aa_ring(r, 5.0f, 0.030f),
                   max(lab_aa_ring(r, 10.0f, 0.040f),
                   max(lab_aa_ring(r, 20.0f, 0.055f),
                       lab_aa_ring(r, 40.0f, 0.075f)))));
        albedo = mix(albedo, rim_col, rr * 0.45f);
    }

    /* Turntable compass ticks around r = 3.2 m */
    if ((stage.flags & LAB_STAGE_F_TURNTABLE) != 0u) {
        float ang = atan2(xz.y, xz.x) + frame.time * 0.45f;
        float tick_r = (r > 2.95f && r < 3.35f) ? 1.0f : 0.0f;
        float tick_a = 1.0f - smoothstep(0.0f, 0.06f, abs(fract(ang * (24.0f / HORDE_TWO_PI) + 0.5f) - 0.5f));
        albedo = mix(albedo, rim_col, tick_r * tick_a * 0.65f);
    }

    /* Outer beveled rim accent */
    float outer_ring = lab_aa_ring(r, disc_r - 0.18f, 0.12f);
    albedo = mix(albedo, rim_col, outer_ring * 0.85f);

    /* Lighting: directional sun + shadow + contact AO + hemisphere ambient */
    float3 n = float3(0.0f, 1.0f, 0.0f);
    float3 l = normalize(float3(stage.sun_dir_int[0], stage.sun_dir_int[1], stage.sun_dir_int[2]));
    float3 v = normalize(float3(frame.cam_x, frame.cam_y, frame.cam_z) - in.wp.xyz);
    float  ndl = max(l.y, 0.0f);

    float shad = 1.0f;
    if ((stage.flags & LAB_STAGE_F_HAS_SHADOW) != 0u) {
        shad = lab_sample_shadow_pcf(shadow_tex, shadow_cmp, frame, in.wp.xyz);
    }
    float ao = 1.0f;
    if ((stage.flags & LAB_STAGE_F_HAS_AO) != 0u) {
        ao = float(contact_ao.sample(lin_clamp, horde_world_to_uv(xz)).x);
    }

    float3 sun_col = float3(env.sun_r, env.sun_g, env.sun_b) * max(stage.sun_dir_int[3], 0.0f);
    float3 sky_col = float3(env.sky_r, env.sky_g, env.sky_b) * max(env.amb_mul, 0.1f);
    float3 spec    = lab_ggx_spec(n, v, l, rough, float3(0.035f));
    float3 lit     = albedo * sky_col * ao + (albedo * (1.0f / HORDE_PI) + spec) * sun_col * ndl * shad;

    /* Player Lure pulsing ground ring */
    if ((stage.flags & LAB_STAGE_F_SHOW_LURE) != 0u && stage.lure_pos_r[3] > 0.01f) {
        float2 dl = xz - float2(stage.lure_pos_r[0], stage.lure_pos_r[2]);
        float  lr = length(dl);
        float  pulse_r = stage.lure_pos_r[3] * (0.85f + 0.15f * sin(frame.time * 4.0f));
        float  ring = lab_aa_ring(lr, pulse_r, 0.055f);
        float  glow = exp(-lr * lr * 0.45f) * 0.25f;
        lit += float3(0.96f, 0.72f, 0.24f) * (ring * 1.4f + glow);
    }

    return half4(half3(lit), 1.0h);
}

/* -------------------------------------------------------------------------- */
/* 3. Beveled Diorama Disc Skirt (96 segments * 6 verts = 576 verts)          */
/* -------------------------------------------------------------------------- */

struct LabSkirtVOut {
    float4 pos [[position]];
    float4 nrm_v; /* xyz = outward normal, w = 0 top .. 1 bottom */
};

vertex LabSkirtVOut lab_disc_skirt_vs(
    constant EdLabStageGpu &stage [[buffer(0)]],
    uint vid [[vertex_id]]
) {
    uint seg = (vid / 6u) % LAB_SKIRT_SEGS;
    uint sub = vid % 6u;
    const uint kIdx[6] = { 0u, 1u, 2u, 0u, 2u, 3u };
    uint c = kIdx[sub];
    uint s = seg + ((c == 1u || c == 2u) ? 1u : 0u);
    float vt = (c >= 2u) ? 1.0f : 0.0f;

    float ang = float(s) * (HORDE_TWO_PI / float(LAB_SKIRT_SEGS));
    float ca = cos(ang), sa = sin(ang);
    float r_top = max(stage.disc_params[0], 4.0f);
    float r = mix(r_top, r_top - 0.65f, vt);
    float y = -vt * LAB_SKIRT_DEPTH_M;

    float4x4 vp = horde_mat4_from_arr(stage.view_proj);
    LabSkirtVOut o;
    o.pos   = vp * float4(ca * r, y, sa * r, 1.0f);
    o.nrm_v = float4(normalize(float3(ca, -0.32f, sa)), vt);
    return o;
}

fragment half4 lab_disc_skirt_fs(
    LabSkirtVOut            in    [[stage_in]],
    constant EdLabStageGpu &stage [[buffer(0)]],
    constant HordeLightEnv &env   [[buffer(1)]]
) {
    float3 n = normalize(in.nrm_v.xyz);
    float3 l = normalize(float3(stage.sun_dir_int[0], stage.sun_dir_int[1], stage.sun_dir_int[2]));
    float  ndl = max(dot(n, l), 0.0f);
    float3 base = mix(float3(0.08f, 0.09f, 0.11f), float3(0.025f, 0.028f, 0.036f), in.nrm_v.w);
    float3 lit = base * (float3(env.gnd_r, env.gnd_g, env.gnd_b) + float3(env.sun_r, env.sun_g, env.sun_b) * ndl * 0.35f);
    return half4(half3(lit), 1.0h);
}

/* -------------------------------------------------------------------------- */
/* 4. Instanced Test Platform / Obstacles (36 verts/instance)                 */
/* -------------------------------------------------------------------------- */

struct LabObsVOut {
    float4 pos [[position]];
    float4 wp;
    float4 nrm_kind;
};

vertex LabObsVOut lab_obstacle_vs(
    constant EdLabStageGpu    &stage [[buffer(0)]],
    constant EdLabObstacleGpu *obs   [[buffer(1)]],
    uint vid [[vertex_id]],
    uint iid [[instance_id]]
) {
    const float3 kFaceN[6] = {
        float3( 0,  1,  0), float3( 0, -1,  0),
        float3( 1,  0,  0), float3(-1,  0,  0),
        float3( 0,  0,  1), float3( 0,  0, -1)
    };
    const float3 kFaceU[6] = {
        float3( 1, 0, 0), float3( 1, 0, 0),
        float3( 0, 0,-1), float3( 0, 0, 1),
        float3( 1, 0, 0), float3(-1, 0, 0)
    };
    const float3 kFaceV[6] = {
        float3( 0, 0,-1), float3( 0, 0, 1),
        float3( 0, 1, 0), float3( 0, 1, 0),
        float3( 0, 1, 0), float3( 0, 1, 0)
    };
    const float2 kQuad[6] = {
        float2(-1,-1), float2(1,-1), float2(1,1),
        float2(-1,-1), float2(1, 1), float2(-1,1)
    };

    uint face = (vid / 6u) % 6u;
    float2 q  = kQuad[vid % 6u];
    EdLabObstacleGpu ob = obs[min(iid, ED_MAX_LAB_OBSTACLES - 1u)];
    float3 half_e = float3(max(ob.ext_kind.x, 0.25f), max(ob.ext_kind.y * 0.5f, 0.1f), max(ob.ext_kind.z, 0.25f));
    float3 local  = (kFaceN[face] + kFaceU[face] * q.x + kFaceV[face] * q.y) * half_e;
    float3 center = float3(ob.pos_r.x, ob.pos_r.y + half_e.y, ob.pos_r.z);
    float3 wp     = center + local;

    float4x4 vp = horde_mat4_from_arr(stage.view_proj);
    LabObsVOut o;
    o.pos      = vp * float4(wp, 1.0f);
    o.wp       = float4(wp, 1.0f);
    o.nrm_kind = float4(kFaceN[face], ob.ext_kind.w);
    return o;
}

fragment half4 lab_obstacle_fs(
    LabObsVOut              in    [[stage_in]],
    constant EdLabStageGpu &stage [[buffer(0)]],
    constant HordeLightEnv &env   [[buffer(1)]]
) {
    float3 n = normalize(in.nrm_kind.xyz);
    float3 l = normalize(float3(stage.sun_dir_int[0], stage.sun_dir_int[1], stage.sun_dir_int[2]));
    float  ndl = max(dot(n, l), 0.0f);
    float3 albedo = (in.nrm_kind.w > 0.5f) ? float3(0.22f, 0.25f, 0.31f) : float3(0.16f, 0.18f, 0.22f);
    if (n.y > 0.5f) {
        float g = lab_pristine_grid(in.wp.xz, float2(0.03f));
        albedo = mix(albedo * 1.15f, float3(0.45f, 0.62f, 0.88f), g * 0.55f);
    }
    float3 hemi = mix(float3(env.gnd_r, env.gnd_g, env.gnd_b),
                      float3(env.sky_r, env.sky_g, env.sky_b),
                      n.y * 0.5f + 0.5f) * max(env.amb_mul, 0.15f);
    float3 sun  = float3(env.sun_r, env.sun_g, env.sun_b) * max(stage.sun_dir_int[3], 0.0f);
    float3 lit  = albedo * (hemi + sun * ndl * (1.0f / HORDE_PI));
    return half4(half3(lit), 1.0h);
}

/* -------------------------------------------------------------------------- */
/* 5. Floating Player Lure Beacon (24-vert octahedron)                        */
/* -------------------------------------------------------------------------- */

struct LabLureVOut {
    float4 pos [[position]];
    float4 nrm_h;
};

vertex LabLureVOut lab_lure_vs(
    constant HordeFrameGpu &frame [[buffer(0)]],
    constant EdLabStageGpu &stage [[buffer(1)]],
    uint vid [[vertex_id]]
) {
    uint tri = (vid / 3u) % 8u;
    uint sub = vid % 3u;
    bool top = (tri < 4u);
    uint q   = tri & 3u;
    float spin = frame.time * 1.6f;
    float bob  = 1.45f + 0.18f * sin(frame.time * 3.2f);
    float a0 = spin + float(q) * (0.5f * HORDE_PI);
    float a1 = spin + float(q + 1u) * (0.5f * HORDE_PI);
    float3 apex = float3(0.0f, top ? 0.55f : -0.55f, 0.0f);
    float3 e0   = float3(cos(a0) * 0.30f, 0.0f, sin(a0) * 0.30f);
    float3 e1   = float3(cos(a1) * 0.30f, 0.0f, sin(a1) * 0.30f);
    float3 lp   = (sub == 0u) ? apex : ((sub == 1u) ? (top ? e0 : e1) : (top ? e1 : e0));
    float3 n    = normalize(cross(top ? (e0 - apex) : (e1 - apex), top ? (e1 - apex) : (e0 - apex)));
    float3 wp   = float3(stage.lure_pos_r[0], stage.lure_pos_r[1] + bob, stage.lure_pos_r[2]) + lp;

    float4x4 vp = horde_mat4_from_arr(stage.view_proj);
    LabLureVOut o;
    o.pos   = vp * float4(wp, 1.0f);
    o.nrm_h = float4(n, lp.y);
    return o;
}

fragment half4 lab_lure_fs(LabLureVOut in [[stage_in]]) {
    float shade = 0.65f + 0.35f * clamp(in.nrm_h.y * 0.5f + 0.5f, 0.0f, 1.0f);
    float3 col  = float3(1.85f, 1.25f, 0.32f) * shade;
    return half4(half3(col), 1.0h);
}

/* -------------------------------------------------------------------------- */
/* 6. Studio Arena SDF Baker (512x512 RGBA16F {h, sdf, gx, gz})               */
/* -------------------------------------------------------------------------- */

kernel void lab_bake_sdf_cs(
    constant EdLabStageGpu              &stage   [[buffer(0)]],
    constant EdLabObstacleGpu           *obs     [[buffer(1)]],
    texture2d<half, access::write>       out_sdf [[texture(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= HORDE_SDF_DIM || gid.y >= HORDE_SDF_DIM) return;
    float2 uv = (float2(gid) + 0.5f) * (1.0f / float(HORDE_SDF_DIM));
    float2 xz = uv * HORDE_WORLD_SIZE - float2(HORDE_WORLD_HALF);

    float disc_r = max(stage.disc_params[0] - 1.0f, 4.0f);
    float r = length(xz);
    /* Positive inside the arena disc, negative outside; gradient points inward. */
    float  best_sdf = disc_r - r;
    float2 best_g   = (r > 1e-4f) ? (-xz / r) : float2(0.0f, 1.0f);
    float  h        = 0.0f;

    uint ocnt = min(stage.obstacle_count, ED_MAX_LAB_OBSTACLES);
    for (uint i = 0u; i < ocnt; ++i) {
        EdLabObstacleGpu ob = obs[i];
        float2 d = xz - ob.pos_r.xz;
        if (ob.ext_kind.w > 0.5f) {
            /* Box test platform */
            float2 he = float2(max(ob.ext_kind.x, 0.25f), max(ob.ext_kind.z, 0.25f));
            float2 q  = abs(d) - he;
            float  out_d = length(max(q, float2(0.0f)));
            float  in_d  = min(max(q.x, q.y), 0.0f);
            float  sd    = out_d + in_d;
            if (sd < 0.0f) {
                h = max(h, ob.pos_r.y + ob.ext_kind.y);
            }
            if (sd < best_sdf) {
                best_sdf = sd;
                float2 sgn = float2(d.x >= 0.0f ? 1.0f : -1.0f, d.y >= 0.0f ? 1.0f : -1.0f);
                if (out_d > 1e-4f) {
                    best_g = normalize(max(q, float2(0.0f))) * sgn;
                } else {
                    best_g = (q.x > q.y) ? float2(sgn.x, 0.0f) : float2(0.0f, sgn.y);
                }
            }
        } else {
            /* Cylinder pillar */
            float dl = length(d);
            float sd = dl - max(ob.pos_r.w, 0.25f);
            if (sd < best_sdf) {
                best_sdf = sd;
                best_g   = (dl > 1e-4f) ? (d / dl) : float2(1.0f, 0.0f);
            }
        }
    }

    out_sdf.write(half4(half(h), half(clamp(best_sdf, -64.0f, 64.0f)),
                        half(best_g.x), half(best_g.y)), gid);
}

/* -------------------------------------------------------------------------- */
/* 7. Studio Arena FlowField Baker (256x256 RG8Snorm toward Lure)             */
/* -------------------------------------------------------------------------- */

kernel void lab_bake_flow_cs(
    constant EdLabStageGpu              &stage    [[buffer(0)]],
    constant EdLabObstacleGpu           *obs      [[buffer(1)]],
    texture2d<float, access::write>      out_flow [[texture(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= HORDE_FLOW_DIM || gid.y >= HORDE_FLOW_DIM) return;
    float2 uv = (float2(gid) + 0.5f) * (1.0f / float(HORDE_FLOW_DIM));
    float2 xz = uv * HORDE_WORLD_SIZE - float2(HORDE_WORLD_HALF);

    float2 goal = (stage.lure_pos_r[3] > 0.01f)
                ? float2(stage.lure_pos_r[0], stage.lure_pos_r[2])
                : float2(0.0f, 0.0f);
    float2 to_g = goal - xz;
    float  dist = length(to_g);
    float2 dir  = (dist > 0.25f) ? (to_g / dist) : float2(0.0f);

    /* Smooth tangential deflection around obstacles */
    uint ocnt = min(stage.obstacle_count, ED_MAX_LAB_OBSTACLES);
    for (uint i = 0u; i < ocnt; ++i) {
        EdLabObstacleGpu ob = obs[i];
        float rad = (ob.ext_kind.w > 0.5f)
                  ? max(ob.ext_kind.x, ob.ext_kind.z) + 1.5f
                  : ob.pos_r.w + 1.5f;
        float2 d = xz - ob.pos_r.xz;
        float dl = length(d);
        if (dl < rad * 2.0f && dl > 1e-4f) {
            float2 n = d / dl;
            float  w = 1.0f - smoothstep(rad * 0.6f, rad * 2.0f, dl);
            float2 tang = float2(-n.y, n.x);
            if (dot(tang, dir) < 0.0f) tang = -tang;
            dir += (n * 0.85f + tang * 0.95f) * w;
        }
    }

    float len = length(dir);
    if (len > 1e-4f) dir /= len;
    if (dist < 0.8f) dir *= (dist / 0.8f);

    out_flow.write(float4(clamp(dir.x, -1.0f, 1.0f), clamp(dir.y, -1.0f, 1.0f), 0.0f, 0.0f), gid);
}