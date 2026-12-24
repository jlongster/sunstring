#include <metal_stdlib>
using namespace metal;

#include "vfx_common.h"

// ---- Shared ABI (matches bow_core/src/abi.blood & bow_mac/mac/host_mac.h) ----

enum : uint {
    FLAG_VFX_ON       = 1u << 5,
    FLAG_HORDE_ON     = 1u << 6,
    FLAG_PERFECT_DRAW = 1u << 7,
    FLAG_FLOW_DIRTY   = 1u << 8,
};

struct BowFrame {
    float4x4 view_proj;       //   0
    float4x4 inv_view_proj;   //  64
    float4x4 light_view_proj; // 128
    float4x4 view_mat;        // 192
    float4x4 proj_mat;        // 256
    float4 cam_time;          // 320: cam.xyz, time
    float4 sun_water;         // 336: sun.xyz, water_y
    float4 player_speed;      // 352: player.xyz, speed
    float4 sway_bob;          // 368: sway_x, sway_y, bob_x, bob_y
    float4 view_params;       // 384: yaw, pitch, fov_rad, aspect
    uint tick;                // 400
    uint flags;               // 404
    uint width;               // 408
    uint height;              // 412
    float4 bow_state;         // 416: draw, twang, recoil, reload
    float hit_timer;          // 432
    uint hit_kind;            // 436
    uint score;               // 440
    uint last_hit;            // 444
    uint arrow_count;         // 448
    uint event_count;         // 452
    float aim_blend;          // 456
    float tremor;             // 460
    // v3 tail (64 B: 464..527)
    uint arrow_kind;          // 464: 0=Pierce, 1=Solar, 2=Vortex, 3=Volley
    uint horde_target;        // 468
    uint horde_alive;         // 472
    uint kills;               // 476
    uint combo;               // 480: 1..20
    float combo_timer;        // 484
    uint orrery_tier;         // 488: 0..3
    uint magnet_on;           // 492: 0 or 1
    float perfect_draw;       // 496: 0..1 (>0.5 inside 160 ms window)
    uint solar_charges;       // 500: 0..2
    float vortex_cd;          // 504
    float volley_cd;          // 508
    float sim_dt;             // 512
    float hitstop_t;          // 516
    float shock_r;            // 520
    float shock_str;          // 524
};

struct BowV3ShadeParams {
    uint light_count;
    uint vfx_on;
    uint horde_on;
    uint has_distort;
};

struct BowProp {
    float x, y, z, scale;
    float yaw;
    uint kind;
    float tint;
    float radius;
};

struct BowArrow {
    float px, py, pz, speed;
    float dx, dy, dz, wobble;
    float age;
    uint state;
    uint id;
    uint pad0;
};

struct BowBurst {
    float x, y, z, t0;
    float nx, ny, nz;
    uint kind_seed;
};

struct TerrainVert {
    float px, py, pz;
    float nx, ny, nz;
    float path;
    float pad;
};

struct MeshVert {
    float px, py, pz;
    float nx, ny, nz;
    float u, v;
    uint mat;
    float sway;
};

struct PlatVert {
    float px, py, pz, ao;
    float nx, ny, nz;
    uint mat;
};

struct GrassInst {
    float x, y, z, yaw;
    float height, width, lean, tint;
};

struct WaterVert {
    float x, z, bed_y, pad;
};

struct BloomParams {
    float2 inv_src;
    float weight;
    uint is_first;
};

static_assert(sizeof(BowFrame) == 528, "BowFrame must be 528 bytes");
static_assert(__builtin_offsetof(BowFrame, tremor)        == 460, "BowFrame.tremor");
static_assert(__builtin_offsetof(BowFrame, arrow_kind)    == 464, "BowFrame.arrow_kind");
static_assert(__builtin_offsetof(BowFrame, horde_target)  == 468, "BowFrame.horde_target");
static_assert(__builtin_offsetof(BowFrame, horde_alive)   == 472, "BowFrame.horde_alive");
static_assert(__builtin_offsetof(BowFrame, kills)         == 476, "BowFrame.kills");
static_assert(__builtin_offsetof(BowFrame, combo)         == 480, "BowFrame.combo");
static_assert(__builtin_offsetof(BowFrame, combo_timer)   == 484, "BowFrame.combo_timer");
static_assert(__builtin_offsetof(BowFrame, orrery_tier)   == 488, "BowFrame.orrery_tier");
static_assert(__builtin_offsetof(BowFrame, magnet_on)     == 492, "BowFrame.magnet_on");
static_assert(__builtin_offsetof(BowFrame, perfect_draw)  == 496, "BowFrame.perfect_draw");
static_assert(__builtin_offsetof(BowFrame, solar_charges) == 500, "BowFrame.solar_charges");
static_assert(__builtin_offsetof(BowFrame, vortex_cd)     == 504, "BowFrame.vortex_cd");
static_assert(__builtin_offsetof(BowFrame, volley_cd)     == 508, "BowFrame.volley_cd");
static_assert(__builtin_offsetof(BowFrame, sim_dt)        == 512, "BowFrame.sim_dt");
static_assert(__builtin_offsetof(BowFrame, hitstop_t)     == 516, "BowFrame.hitstop_t");
static_assert(__builtin_offsetof(BowFrame, shock_r)       == 520, "BowFrame.shock_r");
static_assert(__builtin_offsetof(BowFrame, shock_str)     == 524, "BowFrame.shock_str");
static_assert(sizeof(BowV3ShadeParams) == 16, "BowV3ShadeParams must be 16 bytes");
static_assert(sizeof(BowProp) == 32, "BowProp must be 32 bytes");
static_assert(sizeof(BowArrow) == 48, "BowArrow must be 48 bytes");
static_assert(sizeof(BowBurst) == 32, "BowBurst must be 32 bytes");
static_assert(sizeof(TerrainVert) == 32, "TerrainVert must be 32 bytes");
static_assert(sizeof(MeshVert) == 40, "MeshVert must be 40 bytes");
static_assert(sizeof(PlatVert) == 32, "PlatVert must be 32 bytes");
static_assert(sizeof(GrassInst) == 32, "GrassInst must be 32 bytes");
static_assert(sizeof(WaterVert) == 16, "WaterVert must be 16 bytes");

// ---- Noise & Hash Helpers ----

inline uint pcg_hash(uint v) {
    uint state = v * 747796405u + 2891336453u;
    uint word = ((state >> ((state >> 28u) + 4u)) ^ state) * 277803737u;
    return (word >> 22u) ^ word;
}

inline float hash11(uint n) {
    return float(pcg_hash(n) & 0x00FFFFFFu) * (1.0f / 16777215.0f);
}

inline float hash21(float2 p) {
    float2 q = fract(p * float2(123.34f, 456.21f));
    q += dot(q, q + 45.32f);
    return fract(q.x * q.y);
}

inline float vnoise2(float2 p) {
    float2 i = floor(p);
    float2 f = fract(p);
    float2 u = f * f * (3.0f - 2.0f * f);
    float a = hash21(i);
    float b = hash21(i + float2(1.0f, 0.0f));
    float c = hash21(i + float2(0.0f, 1.0f));
    float d = hash21(i + float2(1.0f, 1.0f));
    return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}

inline float fbm3(float2 p) {
    float v = 0.0f;
    float a = 0.52f;
    const float2x2 rot = float2x2(0.80f, 0.60f, -0.60f, 0.80f);
    for (int i = 0; i < 3; ++i) {
        v += a * vnoise2(p);
        p = rot * p * 2.07f + float2(13.7f, 7.3f);
        a *= 0.5f;
    }
    return v;
}

// ---- Golden-Hour Sky & Atmosphere ----

inline float3 eval_sky_base(float3 rd, float3 sun_dir) {
    float y = clamp(rd.y, 0.0f, 1.0f);
    float sun_amt = max(dot(rd, sun_dir), 0.0f);
    float sun_az = clamp(dot(normalize(float2(rd.x, rd.z) + float2(1e-5f)),
                             normalize(float2(sun_dir.x, sun_dir.z))) * 0.5f + 0.5f, 0.0f, 1.0f);

    float3 zenith = float3(0.032f, 0.095f, 0.32f);
    float3 mid_cool = float3(0.14f, 0.21f, 0.44f);
    float3 mid_warm = float3(0.48f, 0.24f, 0.34f);
    float3 hor_cool = float3(0.46f, 0.36f, 0.44f);
    float3 hor_warm = float3(1.32f, 0.56f, 0.20f);

    float3 mid = mix(mid_cool, mid_warm, pow(sun_az, 1.65f));
    float3 hor = mix(hor_cool, hor_warm, pow(sun_az, 1.35f));

    float t1 = smoothstep(0.0f, 0.26f, pow(y, 0.70f));
    float t2 = smoothstep(0.16f, 0.82f, pow(y, 0.78f));
    float3 col = mix(hor, mid, t1);
    col = mix(col, zenith, t2);

    // Wide warm Mie glow around the low sun.
    col += float3(1.10f, 0.48f, 0.14f) * pow(sun_amt, 6.0f) * 0.48f;
    col += float3(1.90f, 1.02f, 0.36f) * pow(sun_amt, 36.0f) * 0.68f;
    return col;
}

inline float3 eval_sky(float3 rd, float3 sun_dir, float time, bool with_disc) {
    float3 col = eval_sky_base(rd, sun_dir);
    float sun_amt = max(dot(rd, sun_dir), 0.0f);

    // Faint twinkling stars high in the cool twilight zenith.
    if (rd.y > 0.30f) {
        float2 sp = rd.xz / (rd.y + 0.25f) * 190.0f;
        float2 si = floor(sp);
        float2 sf = fract(sp) - 0.5f;
        float sr = hash21(si);
        if (sr > 0.9945f) {
            float d = length(sf);
            float tw = 0.7f + 0.3f * sin(time * 1.9f + sr * 120.0f);
            float mask = smoothstep(0.30f, 0.68f, rd.y) * (1.0f - smoothstep(0.35f, 0.85f, sun_amt));
            col += float3(0.75f, 0.85f, 1.15f) * smoothstep(0.22f, 0.02f, d) * mask * tw * 0.55f;
        }
    }

    // Crisp bright sun disc + tight corona.
    if (with_disc) {
        float corona = pow(sun_amt, 260.0f) * 2.4f;
        float disc = smoothstep(0.99935f, 0.99972f, dot(rd, sun_dir));
        col += float3(1.0f, 0.76f, 0.42f) * corona + float3(16.0f, 11.2f, 5.4f) * disc;
    }

    // Wispy 3-octave FBM drifting clouds lit from below in peach/gold.
    if (rd.y > 0.025f) {
        float2 cuv = rd.xz / (rd.y + 0.19f) * 1.15f + float2(time * 0.0085f, -time * 0.0032f);
        float c0 = fbm3(cuv * float2(1.0f, 1.55f));
        float c1 = fbm3(cuv * float2(1.0f, 1.55f) + sun_dir.xz * 0.18f);
        float cov = smoothstep(0.43f, 0.72f, c0);
        float fade = smoothstep(0.03f, 0.16f, rd.y) * (1.0f - smoothstep(0.78f, 0.98f, rd.y) * 0.35f);
        float lit = clamp(0.42f + (c0 - c1) * 3.2f + pow(sun_amt, 3.0f) * 0.55f, 0.0f, 1.35f);
        float3 c_dark = float3(0.20f, 0.16f, 0.32f);
        float3 c_lit = mix(float3(1.18f, 0.58f, 0.34f), float3(2.10f, 1.15f, 0.48f), pow(sun_amt, 2.2f));
        float3 c_col = mix(c_dark, c_lit, clamp(lit, 0.0f, 1.0f));
        // Subtle silver-gold rim near the sun.
        c_col += float3(1.35f, 0.78f, 0.30f) * pow(sun_amt, 10.0f) * (1.0f - cov * 0.6f) * 0.55f;
        col = mix(col, c_col, cov * fade * 0.76f);
    }

    return col;
}

inline float3 apply_fog(float3 col, float3 wp, float3 cam_pos, float3 sun_dir) {
    float3 to_p = wp - cam_pos;
    float dist = length(to_p);
    float3 rd = to_p / max(dist, 1e-4f);

    // Height-attenuated aerial perspective: preserves ground-level v3 mood while
    // keeping high-altitude God Mode overviews (y = 60..220 m) crisp and scenic.
    float alt_t = smoothstep(22.0f, 125.0f, cam_pos.y);
    float down = clamp(-rd.y, 0.0f, 1.0f);
    float h_dist = length(to_p.xz);
    float eff_dist = mix(dist, h_dist * 0.85f + dist * 0.15f, alt_t * down);
    float d_scale = mix(1.0f, 0.24f, alt_t * (0.45f + 0.55f * down));
    float h_scale = mix(1.0f, 0.36f, alt_t);
    float fog_cap = mix(0.86f, 0.34f, alt_t * down);

    // Distance aerial perspective + gentle low-lying golden valley mist.
    float d_fog = (1.0f - exp(-pow(max(eff_dist - 20.0f, 0.0f) * 0.0038f, 1.35f))) * d_scale;
    float h_factor = exp(-max(wp.y - 0.5f, 0.0f) * 0.062f);
    float h_fog = (1.0f - exp(-max(eff_dist - 24.0f, 0.0f) * 0.0040f)) * h_factor * 0.34f * h_scale;
    float fog = clamp(d_fog * 0.80f + h_fog, 0.0f, fog_cap);

    // Clamp y >= 0.02 so looking straight down in God Mode never normalizes zero.
    float3 fog_rd = normalize(float3(rd.x, clamp(rd.y * 0.35f, 0.02f, 0.18f), rd.z));
    float3 fog_col = eval_sky_base(fog_rd, sun_dir) * 0.80f;
    // Cool-lavender tint on far ridges away from the sun for crisp Firewatch depth layering.
    float sun_amt = max(dot(rd, sun_dir), 0.0f);
    fog_col = mix(fog_col, float3(0.32f, 0.30f, 0.48f), (1.0f - sun_amt) * 0.34f * smoothstep(55.0f, 175.0f, eff_dist));
    return mix(col, fog_col, fog);
}

// ---- Shadow Sampling (3x3 PCF with smooth frustum-edge fade) ----

inline float sample_shadow(
    depth2d<float> shadow_tex,
    sampler shadow_samp,
    float4x4 light_vp,
    float3 wp,
    float3 n,
    float3 sun_dir
) {
    float ndl = clamp(dot(n, sun_dir), 0.0f, 1.0f);
    float3 biased = wp + n * (0.09f + (1.0f - ndl) * 0.16f);
    float4 lp = light_vp * float4(biased, 1.0f);
    float3 ndc = lp.xyz / max(lp.w, 1e-5f);
    float2 uv = float2(ndc.x * 0.5f + 0.5f, 0.5f - ndc.y * 0.5f);
    if (ndc.z <= 0.0f || ndc.z >= 1.0f || uv.x <= 0.0f || uv.x >= 1.0f || uv.y <= 0.0f || uv.y >= 1.0f) {
        return 1.0f;
    }
    float z = ndc.z - 0.0006f;
    const float texel = 1.0f / 2048.0f;
    float sum = 0.0f;
    sum += shadow_tex.sample_compare(shadow_samp, uv + float2(-1.0f, -1.0f) * texel, z);
    sum += shadow_tex.sample_compare(shadow_samp, uv + float2( 0.0f, -1.0f) * texel, z);
    sum += shadow_tex.sample_compare(shadow_samp, uv + float2( 1.0f, -1.0f) * texel, z);
    sum += shadow_tex.sample_compare(shadow_samp, uv + float2(-1.0f,  0.0f) * texel, z);
    sum += shadow_tex.sample_compare(shadow_samp, uv, z) * 2.0f;
    sum += shadow_tex.sample_compare(shadow_samp, uv + float2( 1.0f,  0.0f) * texel, z);
    sum += shadow_tex.sample_compare(shadow_samp, uv + float2(-1.0f,  1.0f) * texel, z);
    sum += shadow_tex.sample_compare(shadow_samp, uv + float2( 0.0f,  1.0f) * texel, z);
    sum += shadow_tex.sample_compare(shadow_samp, uv + float2( 1.0f,  1.0f) * texel, z);
    float sh = sum * 0.1f;

    float2 edge = min(uv, 1.0f - uv);
    float fade = smoothstep(0.01f, 0.09f, min(edge.x, edge.y));
    return mix(1.0f, sh, fade);
}

inline float3 hemi_ambient(float3 n) {
    float3 sky_col = float3(0.18f, 0.25f, 0.48f);
    float3 gnd_col = float3(0.20f, 0.14f, 0.085f);
    return mix(gnd_col, sky_col, clamp(n.y * 0.5f + 0.5f, 0.0f, 1.0f));
}

constant float3 kSunColor = float3(3.25f, 1.98f, 0.92f);
constant float  kClusterInvLog2Ratio = 1.0f / 8.78135971f; // 1 / log2(220.0 / 0.5)

// ---- v3 Helpers: Clustered VfxProxyLight & Helion Orrery ----

inline float3 bow_soft_cap(float3 c, float cap) {
    float m = max(c.r, max(c.g, c.b));
    if (m <= cap) return c;
    float excess = m - cap;
    float mapped = cap + (cap * excess) / (cap + excess);
    return c * (mapped / m);
}

inline float bow_karis_atten(float d2, float inv_r, float src_r) {
    if (inv_r <= 0.0f) return 0.0f;
    float u2 = d2 * (inv_r * inv_r);
    if (u2 >= 1.0f) return 0.0f;
    float w = 1.0f - u2 * u2; // 1 - (d * inv_r)^4
    float rs2 = max(src_r * src_r, 0.04f);
    return (w * w) / (d2 + rs2);
}

inline float3 bow_eval_proxy_light(
    VfxProxyLight lt,
    float3 wp,
    float3 n,
    float3 v,
    float3 albedo,
    float spec_k,
    float spec_pow,
    float wrap_k
) {
    float3 to_l = float3(lt.px, lt.py, lt.pz) - wp;
    float d2 = dot(to_l, to_l);
    float att = bow_karis_atten(d2, lt.inv_r, lt.src_radius);
    if (att <= 1e-6f) return float3(0.0f);

    float3 l = to_l * rsqrt(max(d2, 1e-6f));
    float ndl_raw = dot(n, l);
    float diff = max((ndl_raw + wrap_k) / (1.0f + wrap_k), 0.0f);
    float spec = 0.0f;
    if (spec_k > 0.0f && ndl_raw > 0.0f) {
        float3 hv = l + v;
        float hl2 = dot(hv, hv);
        float3 h = (hl2 > 1e-8f) ? (hv * rsqrt(hl2)) : n;
        spec = pow(max(dot(n, h), 0.0f), spec_pow) * spec_k * ndl_raw;
    }
    return float3(lt.r, lt.g, lt.b) * att * (albedo * diff + spec);
}

// Matches vfx_cluster_lights in vfx_sim.metal: 16x9x16, (z*9+y)*16+x, log-Z [0.5, 220], y=0 top.
inline float3 bow_eval_clustered_lights(
    constant BowV3ShadeParams &v3,
    const device VfxProxyLight *lights,
    const device uint2 *clusters,
    float2 screen_uv,
    float view_z,
    float3 wp,
    float3 n,
    float3 v,
    float3 albedo,
    float spec_k,
    float spec_pow,
    float wrap_k,
    float cap
) {
    if (v3.vfx_on == 0u || v3.light_count == 0u) return float3(0.0f);
    uint count = min(v3.light_count, VFX_MAX_LIGHTS);

    float2 suv = clamp(screen_uv, float2(0.0f), float2(0.9999f));
    uint cx = min(uint(suv.x * float(VFX_CLUSTER_X)), VFX_CLUSTER_X - 1u);
    uint cy = min(uint(suv.y * float(VFX_CLUSTER_Y)), VFX_CLUSTER_Y - 1u);
    float zc = max(view_z, VFX_CLUSTER_Z_NEAR);
    float z_norm = log2(zc * (1.0f / VFX_CLUSTER_Z_NEAR)) * kClusterInvLog2Ratio;
    uint cz = min(uint(clamp(z_norm, 0.0f, 0.9999f) * float(VFX_CLUSTER_Z)), VFX_CLUSTER_Z - 1u);

    uint2 mask = clusters[(cz * VFX_CLUSTER_Y + cy) * VFX_CLUSTER_X + cx];
    float3 sum = float3(0.0f);

    uint m0 = mask.x;
    while (m0 != 0u) {
        uint idx = ctz(m0);
        m0 &= (m0 - 1u);
        if (idx < count) {
            sum += bow_eval_proxy_light(lights[idx], wp, n, v, albedo, spec_k, spec_pow, wrap_k);
        }
    }
    uint m1 = mask.y;
    while (m1 != 0u) {
        uint idx = 32u + ctz(m1);
        m1 &= (m1 - 1u);
        if (idx < count) {
            sum += bow_eval_proxy_light(lights[idx], wp, n, v, albedo, spec_k, spec_pow, wrap_k);
        }
    }
    return bow_soft_cap(sum, cap);
}

inline float3 bow_orrery_center(constant VfxOrreryState &orr) {
    if (orr.cx == 0.0f && orr.cy == 0.0f && orr.cz == 0.0f && orr.core_scale <= 0.0f) {
        return float3(VFX_ORRERY_CX, VFX_ORRERY_CY, VFX_ORRERY_CZ);
    }
    return float3(orr.cx, orr.cy, orr.cz);
}

// Gentle analytic eclipse umbra (~0.75 factor) cast by the Helion Orrery along sun_dir.
inline float bow_orrery_umbra(float3 wp, float3 sun_dir, float3 orr_c, float r_scale) {
    float3 to_o = orr_c - wp;
    float t_proj = dot(to_o, sun_dir);
    if (t_proj <= 0.0f) return 1.0f;
    float r_perp = length(to_o - sun_dir * t_proj);
    float r_umb = VFX_ORRERY_R_RING * 1.15f * r_scale + t_proj * 0.04f;
    float u = 1.0f - smoothstep(r_umb * 0.25f, r_umb * 1.45f, r_perp);
    float dist_fade = 1.0f - smoothstep(90.0f, 180.0f, t_proj);
    return mix(1.0f, 0.75f, u * dist_fade);
}

// Analytic pond reflection of the Helion Orrery void core, photon ring, and accretion halo.
inline float3 eval_orrery_refl(
    float3 sky_refl,
    float3 ro,
    float3 rd,
    constant VfxOrreryState &orr,
    float time
) {
    float3 orr_c = bow_orrery_center(orr);
    float3 to_o = orr_c - ro;
    float t_ca = dot(to_o, rd);
    if (t_ca <= 0.0f) return sky_refl;

    float3 p_ca = rd * t_ca - to_o;
    float d = length(p_ca);
    float cs = (orr.core_scale > 0.05f) ? clamp(orr.core_scale, 0.5f, 1.8f) : 1.0f;
    float r_eh = VFX_ORRERY_R_EH * cs;
    float r_ph = VFX_ORRERY_R_PH * cs;
    float r_ring = VFX_ORRERY_R_RING * cs;
    if (d > r_ring * 3.2f) return sky_refl;

    float veil = 1.0f - 0.42f * (1.0f - smoothstep(r_eh, r_ring * 1.45f, d));
    float void_mask = smoothstep(r_eh * 0.85f, r_eh * 1.12f, d);
    float3 out_col = sky_refl * (veil * void_mask);

    float ph_x = (d - r_ph) / max(0.32f * cs, 0.10f);
    float ph = exp(-ph_x * ph_x);
    float3 emit = float3(5.2f, 4.0f, 2.6f) * (ph * 0.95f);

    // 28-degree tilted amber/cyan accretion disk halo matching outer gimbal ring.
    const float kTiltC = 0.8829476f;
    const float kTiltS = 0.4694716f;
    float2 ep = float2(p_ca.x, p_ca.y * kTiltC - p_ca.z * kTiltS);
    float d_disk = length(float2(ep.x, ep.y * 2.1f));
    float dk_x = (d_disk - r_ring * 0.62f) / max(r_ring * 0.30f, 0.25f);
    float disk_band = exp(-dk_x * dk_x) * void_mask;
    float swirl = 0.5f + 0.5f * sin(atan2(ep.y, ep.x) * 2.0f + orr.theta0 * 1.5f + time * 0.9f);
    float3 disk_col = mix(float3(2.8f, 0.98f, 0.18f), float3(0.18f, 1.85f, 3.0f), swirl * 0.62f);
    emit += disk_col * (disk_band * 0.72f);

    float halo = exp(-d / max(r_ring * 0.95f, 0.5f)) * void_mask;
    emit += float3(1.00f, 0.46f, 0.91f) * (halo * 0.38f);

    float energy = clamp((orr.light_i > 0.01f) ? orr.light_i : 1.0f, 0.5f, 2.8f)
                 + clamp(orr.flash_env, 0.0f, 1.5f) * 1.4f;
    return out_col + bow_soft_cap(emit * energy, 5.5f);
}

// ---- Fullscreen Triangle Helper ----

struct FsOut {
    float4 pos [[position]];
    float2 uv;
};

vertex FsOut fullscreen_vs(uint vid [[vertex_id]]) {
    float2 p = float2((vid == 1u) ? 3.0f : -1.0f, (vid == 2u) ? 3.0f : -1.0f);
    FsOut o;
    o.pos = float4(p, 0.0f, 1.0f);
    o.uv = float2(p.x * 0.5f + 0.5f, 0.5f - p.y * 0.5f);
    return o;
}

// ---- Sky Dome (drawn at z = 1.0, LessEqual, depth write off) ----

struct SkyOut {
    float4 pos [[position]];
    float3 ray_dir;
};

vertex SkyOut sky_vs(uint vid [[vertex_id]], constant BowFrame &fr [[buffer(0)]]) {
    float2 p = float2((vid == 1u) ? 3.0f : -1.0f, (vid == 2u) ? 3.0f : -1.0f);
    float4 wp = fr.inv_view_proj * float4(p, 1.0f, 1.0f);
    SkyOut o;
    o.pos = float4(p, 1.0f, 1.0f);
    o.ray_dir = (wp.xyz / max(wp.w, 1e-6f)) - fr.cam_time.xyz;
    return o;
}

fragment float4 sky_fs(
    SkyOut in [[stage_in]],
    constant BowFrame &fr [[buffer(0)]],
    constant BowV3ShadeParams &v3 [[buffer(8)]],
    constant VfxOrreryState &orrery [[buffer(11)]]
) {
    float3 rd = normalize(in.ray_dir);
    float3 col = eval_sky(rd, normalize(fr.sun_water.xyz), fr.cam_time.w, true);

    // Soft atmospheric eclipse darkening veil behind the Helion Orrery so its core & plasma pop.
    if (v3.vfx_on != 0u) {
        float3 orr_c = bow_orrery_center(orrery);
        float3 to_o = orr_c - fr.cam_time.xyz;
        float t_ca = dot(to_o, rd);
        if (t_ca > 0.0f) {
            float d_perp = length(to_o - rd * t_ca);
            float r_scale = (orrery.core_scale > 0.05f) ? clamp(orrery.core_scale, 0.5f, 1.8f) : 1.0f;
            float r_veil = VFX_ORRERY_R_RING * 1.5f * r_scale;
            float u = 1.0f - smoothstep(r_veil * 0.12f, r_veil * 1.35f, d_perp);
            float veil = u * u;
            float tier_f = clamp(float(orrery.tier_seed & 0xFu) * (1.0f / 3.0f), 0.0f, 1.0f);
            float min_t = mix(0.58f, 0.46f, tier_f);
            float3 tint = mix(float3(1.0f), float3(min_t * 0.90f, min_t * 0.92f, min_t * 1.08f), veil);
            col *= tint;
        }
    }

    return float4(col, 0.0f);
}

// ---- Pass 1: Shadow Map Vertex Shaders ----

struct ShadowOut {
    float4 pos [[position]];
};

vertex ShadowOut terrain_shadow_vs(
    uint vid [[vertex_id]],
    constant BowFrame &fr [[buffer(0)]],
    const device TerrainVert *verts [[buffer(1)]]
) {
    TerrainVert v = verts[vid];
    ShadowOut o;
    o.pos = fr.light_view_proj * float4(v.px, v.py, v.pz, 1.0f);
    return o;
}

inline float3 transform_prop_pos(MeshVert v, BowProp p, float time, thread float3 &out_n) {
    float cy = cos(p.yaw);
    float sy = sin(p.yaw);
    float3 lp = float3(v.px, v.py, v.pz) * p.scale;
    float3 wp = float3(lp.x * cy + lp.z * sy, lp.y, -lp.x * sy + lp.z * cy) + float3(p.x, p.y, p.z);
    if (v.sway > 0.001f) {
        float phase = time * 1.45f + p.x * 0.13f + p.z * 0.11f;
        float gust = sin(phase) * 0.18f + sin(phase * 2.1f + 1.3f) * 0.06f;
        wp.x += gust * v.sway * p.scale;
        wp.z += gust * 0.55f * v.sway * p.scale;
    }
    float3 ln = float3(v.nx, v.ny, v.nz);
    out_n = normalize(float3(ln.x * cy + ln.z * sy, ln.y, -ln.x * sy + ln.z * cy));
    return wp;
}

vertex ShadowOut prop_shadow_vs(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    constant BowFrame &fr [[buffer(0)]],
    const device MeshVert *verts [[buffer(1)]],
    const device BowProp *props [[buffer(2)]]
) {
    float3 wn;
    float3 wp = transform_prop_pos(verts[vid], props[iid], fr.cam_time.w, wn);
    ShadowOut o;
    o.pos = fr.light_view_proj * float4(wp, 1.0f);
    return o;
}

vertex ShadowOut platform_shadow_vs(
    uint vid [[vertex_id]],
    constant BowFrame &fr [[buffer(0)]],
    const device PlatVert *verts [[buffer(1)]]
) {
    PlatVert v = verts[vid];
    ShadowOut o;
    o.pos = fr.light_view_proj * float4(v.px, v.py, v.pz, 1.0f);
    return o;
}

// ---- Pass 2: Terrain ----

struct TerrainOut {
    float4 pos [[position]];
    float3 wp;
    float3 wn;
    float path;
};

vertex TerrainOut terrain_vs(
    uint vid [[vertex_id]],
    constant BowFrame &fr [[buffer(0)]],
    const device TerrainVert *verts [[buffer(1)]]
) {
    TerrainVert v = verts[vid];
    float3 wp = float3(v.px, v.py, v.pz);
    TerrainOut o;
    o.pos = fr.view_proj * float4(wp, 1.0f);
    o.wp = wp;
    o.wn = float3(v.nx, v.ny, v.nz);
    o.path = v.path;
    return o;
}

fragment float4 terrain_fs(
    TerrainOut in [[stage_in]],
    constant BowFrame &fr [[buffer(0)]],
    constant BowV3ShadeParams &v3 [[buffer(8)]],
    const device VfxProxyLight *lights [[buffer(9)]],
    const device uint2 *clusters [[buffer(10)]],
    constant VfxOrreryState &orrery [[buffer(11)]],
    depth2d<float> shadow_tex [[texture(0)]],
    texture2d<float> contact_ao_tex [[texture(4)]],
    sampler shadow_samp [[sampler(0)]]
) {
    float3 n = normalize(in.wn);
    float3 sun_dir = normalize(fr.sun_water.xyz);
    float water_y = fr.sun_water.w;
    float2 xz = in.wp.xz;

    float n_macro = vnoise2(xz * 0.045f + float2(2.3f, -4.1f));
    float n_med = vnoise2(xz * 0.22f - float2(9.1f, 3.7f));
    float n_fine = vnoise2(xz * 1.15f);

    // Lush warm sage/emerald meadow grass with sunlit golden patches.
    float n_micro = vnoise2(xz * 3.8f + float2(4.7f, 1.9f));
    float3 grass_a = float3(0.068f, 0.175f, 0.048f);
    float3 grass_b = float3(0.175f, 0.245f, 0.058f);
    float3 grass_gold = float3(0.30f, 0.235f, 0.065f);
    float3 albedo = mix(grass_a, grass_b, smoothstep(0.22f, 0.78f, n_macro));
    albedo = mix(albedo, grass_gold, smoothstep(0.55f, 0.88f, n_med) * 0.48f);
    albedo *= (0.82f + 0.24f * n_fine + 0.12f * n_micro);

    // Ochre winding dirt path with subtle warm pebble/rut variation.
    float3 dirt_a = float3(0.38f, 0.22f, 0.105f);
    float3 dirt_b = float3(0.22f, 0.125f, 0.062f);
    float3 dirt = mix(dirt_b, dirt_a, n_med * 0.48f + n_fine * 0.30f + n_micro * 0.22f);
    float pm = clamp(in.path + (n_fine - 0.5f) * 0.22f * step(0.02f, in.path), 0.0f, 1.0f);
    albedo = mix(albedo, dirt, smoothstep(0.12f, 0.72f, pm));

    // Mossy slate cliffs on steep slopes and high alpine ridges.
    float slope = 1.0f - clamp(n.y, 0.0f, 1.0f);
    float rock_mask = smoothstep(0.14f, 0.32f, slope + (n_med - 0.5f) * 0.08f);
    float high_rock = smoothstep(20.0f, 34.0f, in.wp.y + (n_macro - 0.5f) * 6.0f);
    rock_mask = clamp(max(rock_mask, high_rock * 0.85f), 0.0f, 1.0f);
    float3 rock_col = mix(float3(0.17f, 0.18f, 0.22f), float3(0.29f, 0.27f, 0.28f), n_med);
    albedo = mix(albedo, rock_col, rock_mask);

    // Soft misty pale snow/limestone dusting on highest mountain peaks.
    float peak_mask = smoothstep(38.0f, 52.0f, in.wp.y + (n_macro - 0.5f) * 7.0f) * smoothstep(0.48f, 0.76f, n.y);
    albedo = mix(albedo, float3(0.66f, 0.64f, 0.68f), peak_mask * 0.82f);

    // Warm sand & wet darkened shoreline near WATER_Y.
    float shore_h = in.wp.y - water_y;
    float sand_mask = 1.0f - smoothstep(0.18f, 0.92f, shore_h + (n_med - 0.5f) * 0.22f);
    float3 sand = float3(0.36f, 0.29f, 0.19f) * (0.9f + 0.2f * n_fine);
    albedo = mix(albedo, sand, sand_mask);
    float wet = 1.0f - smoothstep(-0.05f, 0.34f, shore_h);
    albedo *= mix(1.0f, 0.52f, wet);

    float sh = sample_shadow(shadow_tex, shadow_samp, fr.light_view_proj, in.wp, n, sun_dir);
    float3 orr_c = (v3.vfx_on != 0u) ? bow_orrery_center(orrery)
                                     : float3(VFX_ORRERY_CX, VFX_ORRERY_CY, VFX_ORRERY_CZ);
    if (v3.vfx_on != 0u) {
        float r_scale = (orrery.core_scale > 0.05f) ? clamp(orrery.core_scale, 0.5f, 1.8f) : 1.0f;
        sh *= bow_orrery_umbra(in.wp, sun_dir, orr_c, r_scale);
    }

    float ndl = max(dot(n, sun_dir), 0.0f);
    // Slight warm wrap so the golden-hour valley stays inviting and readable.
    float wrap = max((dot(n, sun_dir) + 0.22f) / 1.22f, 0.0f);
    float3 amb = hemi_ambient(n) * 0.95f;
    float3 bounce = float3(0.22f, 0.14f, 0.07f) * (1.0f - ndl) * 0.35f;
    float3 lit = albedo * (amb + bounce + kSunColor * (ndl * 0.88f + wrap * 0.12f) * sh);

    float3 v = normalize(fr.cam_time.xyz - in.wp);
    // Subtle wet-sand specular glint.
    if (wet > 0.05f) {
        float3 h = normalize(sun_dir + v);
        lit += kSunColor * pow(max(dot(n, h), 0.0f), 40.0f) * wet * sh * 0.18f;
    }

    // Clustered VFX proxy lights (Orrery core, arrows, blasts).
    if (v3.vfx_on != 0u && v3.light_count > 0u && fr.width > 0u && fr.height > 0u) {
        float2 suv = in.pos.xy / float2(float(fr.width), float(fr.height));
        float view_z = -(fr.view_mat * float4(in.wp, 1.0f)).z;
        float spec_k = (wet > 0.05f) ? (wet * 0.22f) : 0.02f;
        lit += bow_eval_clustered_lights(v3, lights, clusters, suv, view_z,
                                         in.wp, n, v, albedo, spec_k, 32.0f, 0.18f, 3.0f);
    }

    // Horde 512x512 ground contact AO over [-128, 128] m (R8Unorm: 1 = lit, 0 = occluded).
    if (v3.horde_on != 0u) {
        float2 ao_uv = (xz + 128.0f) * (1.0f / 256.0f);
        if (ao_uv.x > 0.0f && ao_uv.x < 1.0f && ao_uv.y > 0.0f && ao_uv.y < 1.0f) {
            constexpr sampler kAoSamp(coord::normalized, address::clamp_to_edge, filter::linear);
            float ao_raw = contact_ao_tex.sample(kAoSamp, ao_uv).r;
            float2 edge = min(ao_uv, 1.0f - ao_uv);
            float ef = smoothstep(0.0f, 0.03f, min(edge.x, edge.y));
            lit *= mix(1.0f, ao_raw, ef);
        }
    }

    // Subtle glowing expanding Orrery shockwave ground ring.
    if (fr.shock_str > 0.001f && fr.shock_r > 0.5f) {
        float d_sh = length(in.wp - orr_c);
        float band = 1.0f - saturate(fabs(d_sh - fr.shock_r) * (1.0f / 2.2f));
        float core_b = 1.0f - saturate(fabs(d_sh - fr.shock_r) * (1.0f / 0.75f));
        float s_str = clamp(fr.shock_str, 0.0f, 1.5f);
        float3 ring_col = mix(float3(0.32f, 1.65f, 2.60f), float3(2.80f, 1.55f, 0.42f), core_b);
        lit += ring_col * ((band * band * 0.42f + core_b * core_b * 0.85f) * s_str);
    }

    lit = apply_fog(lit, in.wp, fr.cam_time.xyz, sun_dir);
    return float4(lit, 0.0f);
}

// ---- Pass 2: Instanced Props ----

struct PropOut {
    float4 pos [[position]];
    float3 wp;
    float3 wn;
    float2 uv;
    float tint;
    float local_y;
    uint mat [[flat]];
};

vertex PropOut prop_vs(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    constant BowFrame &fr [[buffer(0)]],
    const device MeshVert *verts [[buffer(1)]],
    const device BowProp *props [[buffer(2)]]
) {
    MeshVert v = verts[vid];
    BowProp p = props[iid];
    float3 wn;
    float3 wp = transform_prop_pos(v, p, fr.cam_time.w, wn);
    PropOut o;
    o.pos = fr.view_proj * float4(wp, 1.0f);
    o.wp = wp;
    o.wn = wn;
    o.uv = float2(v.u, v.v);
    o.tint = p.tint;
    o.local_y = v.py;
    o.mat = v.mat;
    return o;
}

fragment float4 prop_fs(
    PropOut in [[stage_in]],
    constant BowFrame &fr [[buffer(0)]],
    constant BowV3ShadeParams &v3 [[buffer(8)]],
    const device VfxProxyLight *lights [[buffer(9)]],
    const device uint2 *clusters [[buffer(10)]],
    depth2d<float> shadow_tex [[texture(0)]],
    sampler shadow_samp [[sampler(0)]]
) {
    float3 n = normalize(in.wn);
    float3 sun_dir = normalize(fr.sun_water.xyz);
    float3 v = normalize(fr.cam_time.xyz - in.wp);
    float sh = sample_shadow(shadow_tex, shadow_samp, fr.light_view_proj, in.wp, n, sun_dir);
    if (v3.vfx_on != 0u) {
        sh *= bow_orrery_umbra(in.wp, sun_dir, float3(VFX_ORRERY_CX, VFX_ORRERY_CY, VFX_ORRERY_CZ), 1.0f);
    }

    float3 albedo = float3(0.3f);
    float sss = 0.0f;
    float wrap_k = 0.0f;
    float spec_k = 0.04f;
    float spec_pow = 24.0f;
    float ao = 1.0f;

    if (in.mat == 0u) {
        // Bark / dark wood
        albedo = mix(float3(0.14f, 0.09f, 0.055f), float3(0.21f, 0.135f, 0.08f), in.tint);
        ao = mix(0.65f, 1.0f, clamp(in.local_y * 0.45f, 0.0f, 1.0f));
    } else if (in.mat == 1u) {
        // Stylized alpine pine foliage (sage / forest / deep teal-green)
        float3 c0 = float3(0.055f, 0.155f, 0.115f);
        float3 c1 = float3(0.105f, 0.225f, 0.095f);
        float3 c2 = float3(0.165f, 0.265f, 0.115f);
        albedo = in.tint < 0.5f ? mix(c0, c1, in.tint * 2.0f) : mix(c1, c2, (in.tint - 0.5f) * 2.0f);
        // Brighten upper foliage tips subtly via uv.y (0 = tier bottom, 1 = tip).
        ao = mix(0.62f, 1.12f, clamp(in.uv.y, 0.0f, 1.0f));
        wrap_k = 0.42f;
        sss = 0.42f;
    } else if (in.mat == 2u) {
        // Golden-amber / burnt-orange autumn foliage for warm contrast
        float3 c0 = float3(0.56f, 0.20f, 0.045f);
        float3 c1 = float3(0.72f, 0.36f, 0.06f);
        float3 c2 = float3(0.80f, 0.52f, 0.09f);
        albedo = in.tint < 0.5f ? mix(c0, c1, in.tint * 2.0f) : mix(c1, c2, (in.tint - 0.5f) * 2.0f);
        ao = mix(0.68f, 1.14f, clamp(in.uv.y, 0.0f, 1.0f));
        wrap_k = 0.48f;
        sss = 0.58f;
    } else if (in.mat == 3u) {
        // Faceted boulder: cool slate-grey with warm mossy upward-facing tops
        float rn = vnoise2(in.wp.xz * 0.9f + in.wp.y * 0.7f);
        float3 rock = mix(float3(0.11f, 0.13f, 0.17f), float3(0.21f, 0.22f, 0.26f), in.tint * 0.6f + rn * 0.4f);
        float3 moss = float3(0.12f, 0.21f, 0.055f);
        float mm = smoothstep(0.56f, 0.84f, n.y + (rn - 0.5f) * 0.22f);
        albedo = mix(rock, moss, mm * 0.82f);
        spec_k = 0.08f * (1.0f - mm);
        ao = mix(0.72f, 1.0f, clamp(in.local_y * 0.8f + 0.3f, 0.0f, 1.0f));
    } else if (in.mat == 4u) {
        // Ancient weathered limestone (archway & standing stones)
        float sn = vnoise2(in.wp.xz * 0.65f + float2(in.wp.y * 0.55f, -in.wp.y * 0.3f));
        float3 stone = mix(float3(0.38f, 0.34f, 0.29f), float3(0.54f, 0.48f, 0.40f), sn);
        float3 moss = float3(0.19f, 0.26f, 0.10f);
        float mm = smoothstep(0.68f, 0.92f, n.y + (sn - 0.5f) * 0.2f);
        albedo = mix(stone, moss, mm * 0.55f);
        // Subtle base weathering.
        ao = mix(0.68f, 1.02f, smoothstep(0.0f, 1.8f, in.local_y));
        spec_k = 0.06f;
    } else if (in.mat == 5u) {
        // Archery target woven straw
        float r = length(in.uv);
        float weave = 0.90f + 0.10f * sin(r * 42.0f);
        albedo = float3(0.58f, 0.44f, 0.19f) * weave;
    } else {
        // Archery target painted front face: cream / slate / crimson / gold rings
        float r = length(in.uv);
        float3 straw = float3(0.58f, 0.44f, 0.19f);
        float3 cream = float3(0.78f, 0.73f, 0.62f);
        float3 slate = float3(0.14f, 0.22f, 0.30f);
        float3 crimson = float3(0.62f, 0.11f, 0.09f);
        float3 gold = float3(0.86f, 0.62f, 0.10f);
        albedo = straw;
        if (r < 0.93f) albedo = cream;
        if (r < 0.74f) albedo = slate;
        if (r < 0.48f) albedo = crimson;
        if (r < 0.22f) albedo = gold;
        // Subtle crisp dark ring lines.
        float line = smoothstep(0.012f, 0.002f, abs(r - 0.74f))
                   + smoothstep(0.012f, 0.002f, abs(r - 0.48f))
                   + smoothstep(0.012f, 0.002f, abs(r - 0.22f));
        albedo *= (1.0f - 0.35f * clamp(line, 0.0f, 1.0f));
    }

    float ndl_raw = dot(n, sun_dir);
    float diff = max((ndl_raw + wrap_k) / (1.0f + wrap_k), 0.0f);
    float3 h = normalize(sun_dir + v);
    float spec = pow(max(dot(n, h), 0.0f), spec_pow) * spec_k * max(ndl_raw, 0.0f);
    float back = pow(clamp(dot(v, -sun_dir), 0.0f, 1.0f), 3.0f) * sss;
    // Soft golden rim light on silhouettes facing the low sun.
    float rim = pow(1.0f - max(dot(n, v), 0.0f), 3.2f) * max(dot(v, -sun_dir) * 0.5f + 0.5f, 0.0f) * 0.18f;

    float3 amb = hemi_ambient(n) * 0.85f * ao;
    float3 direct = kSunColor * (diff * mix(0.08f, 1.0f, sh) + back * mix(0.25f, 1.0f, sh));
    float3 col = albedo * (amb + direct) + kSunColor * (spec * sh + rim * mix(0.25f, 1.0f, sh));
    if (v3.vfx_on != 0u && v3.light_count > 0u && fr.width > 0u && fr.height > 0u) {
        float2 suv = in.pos.xy / float2(float(fr.width), float(fr.height));
        float view_z = -(fr.view_mat * float4(in.wp, 1.0f)).z;
        col += bow_eval_clustered_lights(v3, lights, clusters, suv, view_z,
                                         in.wp, n, v, albedo, spec_k, spec_pow, wrap_k, 3.0f);
    }
    col = apply_fog(col, in.wp, fr.cam_time.xyz, sun_dir);
    return float4(col, 0.0f);
}

// ---- Pass 2: Ancient Limestone & Timber Archer Platforms (v4) ----

struct PlatOut {
    float4 pos [[position]];
    float3 wp;
    float3 wn;
    float ao;
    uint mat [[flat]];
};

vertex PlatOut platform_vs(
    uint vid [[vertex_id]],
    constant BowFrame &fr [[buffer(0)]],
    const device PlatVert *verts [[buffer(1)]]
) {
    PlatVert v = verts[vid];
    float3 wp = float3(v.px, v.py, v.pz);
    PlatOut o;
    o.pos = fr.view_proj * float4(wp, 1.0f);
    o.wp = wp;
    o.wn = float3(v.nx, v.ny, v.nz);
    o.ao = v.ao;
    o.mat = v.mat;
    return o;
}

fragment float4 platform_fs(
    PlatOut in [[stage_in]],
    constant BowFrame &fr [[buffer(0)]],
    constant BowV3ShadeParams &v3 [[buffer(8)]],
    const device VfxProxyLight *lights [[buffer(9)]],
    const device uint2 *clusters [[buffer(10)]],
    depth2d<float> shadow_tex [[texture(0)]],
    sampler shadow_samp [[sampler(0)]]
) {
    float3 n = normalize(in.wn);
    float3 sun_dir = normalize(fr.sun_water.xyz);
    float3 v = normalize(fr.cam_time.xyz - in.wp);
    float time = fr.cam_time.w;

    float sh = sample_shadow(shadow_tex, shadow_samp, fr.light_view_proj, in.wp, n, sun_dir);
    if (v3.vfx_on != 0u) {
        sh *= bow_orrery_umbra(in.wp, sun_dir, float3(VFX_ORRERY_CX, VFX_ORRERY_CY, VFX_ORRERY_CZ), 1.0f);
    }

    float3 albedo = float3(0.42f, 0.38f, 0.32f);
    float3 emissive = float3(0.0f);
    float spec_k = 0.07f;
    float spec_pow = 24.0f;
    float ao = clamp(in.ao, 0.25f, 1.0f);

    float n_macro = vnoise2(in.wp.xz * 0.55f + float2(in.wp.y * 0.42f, -in.wp.y * 0.28f));
    float n_fine  = vnoise2(in.wp.xz * 2.35f + float2(-in.wp.y * 1.9f, in.wp.y * 1.4f));

    if (in.mat == 0u) {
        // Weathered ancient limestone with staggered ashlar masonry courses.
        float u_wall = (abs(n.x) > abs(n.z)) ? in.wp.z : in.wp.x;
        float row = floor(in.wp.y * 1.55f);
        float2 buv = float2(u_wall * 0.72f + (fract(row * 0.5f) * 1.0f), in.wp.y * 1.55f);
        float2 bf = fract(buv);
        float bh = hash21(floor(buv));
        float mortar = (1.0f - smoothstep(0.02f, 0.065f, min(bf.x, 1.0f - bf.x)))
                     + (1.0f - smoothstep(0.03f, 0.085f, min(bf.y, 1.0f - bf.y)));
        mortar = clamp(mortar, 0.0f, 1.0f) * (1.0f - smoothstep(0.45f, 0.85f, abs(n.y)));

        float3 c_lo = float3(0.36f, 0.32f, 0.26f);
        float3 c_hi = float3(0.56f, 0.50f, 0.40f);
        float3 stone = mix(c_lo, c_hi, clamp(n_macro * 0.55f + bh * 0.30f + n_fine * 0.15f, 0.0f, 1.0f));
        // Subtle warm-ivory/gold readability cue on jump-step cap edges (ao == 1.0).
        float step_rim = smoothstep(0.985f, 1.0f, in.ao);
        stone = mix(stone, float3(0.68f, 0.60f, 0.44f), step_rim * 0.55f);
        stone *= (1.0f - mortar * 0.30f);

        float3 moss = float3(0.16f, 0.25f, 0.085f);
        float mm = smoothstep(0.62f, 0.90f, n.y + (n_macro - 0.5f) * 0.28f) * (1.0f - step_rim * 0.7f);
        albedo = mix(stone, moss, mm * 0.52f);
        ao *= (1.0f - mortar * 0.18f);
        spec_k = 0.07f * (1.0f - mm * 0.6f);
    } else if (in.mat == 1u) {
        // Carved trim / dark weathered basalt / iron brazier bowl.
        float3 c_lo = float3(0.15f, 0.145f, 0.16f);
        float3 c_hi = float3(0.27f, 0.25f, 0.23f);
        float3 stone = mix(c_lo, c_hi, n_macro * 0.6f + n_fine * 0.4f);
        float3 moss = float3(0.14f, 0.22f, 0.075f);
        float mm = smoothstep(0.76f, 0.96f, n.y + (n_macro - 0.5f) * 0.22f);
        albedo = mix(stone, moss, mm * 0.30f);
        spec_k = 0.14f * (1.0f - mm * 0.5f);
        spec_pow = 36.0f;
    } else if (in.mat == 2u) {
        // Mossy deck flagstone (walkable top slabs).
        float row = floor(in.wp.z * 0.85f);
        float2 fuv = float2(in.wp.x * 0.78f + fract(row * 0.5f), in.wp.z * 0.85f);
        float2 ff = fract(fuv);
        float fh = hash21(floor(fuv));
        float seam = clamp((1.0f - smoothstep(0.025f, 0.075f, min(ff.x, 1.0f - ff.x)))
                         + (1.0f - smoothstep(0.025f, 0.075f, min(ff.y, 1.0f - ff.y))), 0.0f, 1.0f);
        float3 flag = mix(float3(0.39f, 0.36f, 0.30f), float3(0.55f, 0.50f, 0.41f),
                          clamp(fh * 0.45f + n_macro * 0.35f + n_fine * 0.20f, 0.0f, 1.0f));
        float3 moss = float3(0.15f, 0.25f, 0.08f);
        float moss_patch = smoothstep(0.52f, 0.82f, n_macro + seam * 0.28f) * clamp(n.y, 0.0f, 1.0f);
        albedo = mix(flag * (1.0f - seam * 0.26f), moss, clamp(moss_patch * 0.62f + seam * 0.28f, 0.0f, 0.78f));
        ao *= (1.0f - seam * 0.16f);
        spec_k = 0.08f * (1.0f - moss_patch * 0.6f);
        spec_pow = 28.0f;
    } else if (in.mat == 3u) {
        // Warm weathered cedar/oak timber planks & beams.
        float pcoord = in.wp.x * 2.6f + in.wp.z * 0.0f;
        float plank_id = floor(pcoord);
        float pf = fract(pcoord);
        float seam = 1.0f - smoothstep(0.03f, 0.09f, min(pf, 1.0f - pf));
        float grain = vnoise2(float2(in.wp.x * 9.5f, in.wp.z * 1.4f + plank_id * 3.1f));
        float ph = hash21(float2(plank_id, floor(in.wp.z * 0.4f)));
        float3 wood = mix(float3(0.24f, 0.145f, 0.08f), float3(0.40f, 0.25f, 0.135f),
                          clamp(grain * 0.55f + ph * 0.35f + n_macro * 0.10f, 0.0f, 1.0f));
        albedo = wood * (1.0f - seam * 0.34f);
        ao *= (1.0f - seam * 0.20f);
        spec_k = 0.09f;
        spec_pow = 22.0f;
    } else if (in.mat == 4u) {
        // Brazier glowing warm amber embers (pulsing HDR).
        float en = vnoise2(in.wp.xz * 7.5f + float2(time * 0.9f, -time * 0.6f));
        float flicker = 0.82f + 0.18f * sin(time * 6.3f + in.wp.x * 2.1f + in.wp.z * 1.7f)
                              + 0.10f * sin(time * 13.7f - in.wp.x * 3.4f);
        float heat = clamp(en * 0.65f + (in.ao - 0.70f) * 1.4f, 0.15f, 1.0f);
        albedo = float3(0.09f, 0.045f, 0.03f);
        emissive = mix(float3(3.6f, 0.85f, 0.10f), float3(8.2f, 3.6f, 0.65f), heat) * flicker;
        spec_k = 0.02f;
    } else {
        // Jump-pad inlaid concentric rune ring: electric cyan (ao ~ 1.0) & warm gold (ao ~ 0.65).
        float gold_w = 1.0f - smoothstep(0.68f, 0.88f, in.ao);
        float phase = time * 3.2f - (in.wp.x * 0.25f + in.wp.z * 0.25f) + gold_w * 1.6f;
        float pulse = 0.80f + 0.32f * sin(phase);
        float shimmer = 0.88f + 0.22f * vnoise2(in.wp.xz * 4.5f + float2(time * 0.7f, 0.0f));
        float3 cyan_col = float3(0.22f, 3.10f, 4.90f);
        float3 gold_col = float3(4.10f, 2.55f, 0.48f);
        albedo = mix(float3(0.08f, 0.28f, 0.38f), float3(0.38f, 0.28f, 0.09f), gold_w);
        emissive = mix(cyan_col, gold_col, gold_w) * (pulse * shimmer);
        spec_k = 0.20f;
        spec_pow = 48.0f;
        ao = 1.0f;
    }

    float ndl = max(dot(n, sun_dir), 0.0f);
    float3 h = normalize(sun_dir + v);
    float spec = pow(max(dot(n, h), 0.0f), spec_pow) * spec_k * ndl;
    float rim = pow(1.0f - max(dot(n, v), 0.0f), 3.4f) * max(dot(v, -sun_dir) * 0.5f + 0.5f, 0.0f) * 0.14f;

    float3 amb = hemi_ambient(n) * 0.88f * ao;
    float3 direct = kSunColor * (ndl * mix(0.08f, 1.0f, sh));
    float3 col = albedo * (amb + direct) + kSunColor * (spec * sh + rim * mix(0.25f, 1.0f, sh)) + emissive;

    if (v3.vfx_on != 0u && v3.light_count > 0u && fr.width > 0u && fr.height > 0u) {
        float2 suv = in.pos.xy / float2(float(fr.width), float(fr.height));
        float view_z = -(fr.view_mat * float4(in.wp, 1.0f)).z;
        col += bow_eval_clustered_lights(v3, lights, clusters, suv, view_z,
                                         in.wp, n, v, albedo, spec_k, spec_pow, 0.0f, 3.0f);
    }

    col = apply_fog(col, in.wp, fr.cam_time.xyz, sun_dir);
    return float4(col, 0.0f);
}

// ---- Pass 2: Instanced Wind-Swaying Grass (5-vert curved tapered strip) ----

struct GrassOut {
    float4 pos [[position]];
    float3 wp;
    float3 vfx_irr;
    float t;
    float tint;
};

vertex GrassOut grass_vs(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    constant BowFrame &fr [[buffer(0)]],
    const device GrassInst *insts [[buffer(1)]],
    constant BowV3ShadeParams &v3 [[buffer(8)]],
    const device VfxProxyLight *lights [[buffer(9)]],
    const device uint2 *clusters [[buffer(10)]]
) {
    GrassInst g = insts[iid];
    // vid 0,1 -> base; 2,3 -> mid; 4 -> tip
    float t = (vid < 2u) ? 0.0f : ((vid < 4u) ? 0.52f : 1.0f);
    float side = (vid == 4u) ? 0.0f : ((vid & 1u) == 0u ? -1.0f : 1.0f);
    float half_w = g.width * 0.5f * (1.0f - t * 0.82f);

    float cy = cos(g.yaw);
    float sy = sin(g.yaw);
    float2 right = float2(cy, sy);
    float2 fwd = float2(-sy, cy);

    // Traveling wind waves across the meadow.
    float time = fr.cam_time.w;
    float wave = sin(g.x * 0.11f + g.z * 0.07f + time * 1.95f)
               + 0.45f * sin(g.x * 0.27f - g.z * 0.19f + time * 3.1f);
    float bend = (g.lean + wave * 0.24f) * (t * t) * g.height;
    float2 wind_dir = float2(0.84f, 0.54f);

    float3 wp = float3(g.x, g.y, g.z);
    wp.xz += right * (side * half_w) + fwd * (g.lean * t * t * g.height * 0.55f) + wind_dir * bend;
    wp.y += g.height * t - abs(bend) * 0.18f * t;

    // Bend grass blades radially outward as the Orrery shockwave sweeps past.
    if (fr.shock_str > 0.001f && fr.shock_r > 0.5f && t > 0.0f) {
        float3 orr_c = float3(VFX_ORRERY_CX, VFX_ORRERY_CY, VFX_ORRERY_CZ);
        float d_sh = length(float3(g.x, g.y, g.z) - orr_c);
        float delta = fr.shock_r - d_sh;
        float lead = smoothstep(-2.0f, 0.4f, delta);
        float tail = 1.0f - smoothstep(0.4f, 9.5f, delta);
        float pulse = lead * tail * clamp(fr.shock_str, 0.0f, 1.5f);
        if (pulse > 0.001f) {
            float2 rad = float2(g.x - VFX_ORRERY_CX, g.z - VFX_ORRERY_CZ);
            float rl = length(rad);
            float2 rdir = (rl > 1e-3f) ? (rad / rl) : float2(0.0f, 1.0f);
            float push = pulse * 0.78f * g.height * (t * t);
            wp.xz += rdir * push;
            wp.y -= push * 0.42f * t;
        }
    }

    float4 cp = fr.view_proj * float4(wp, 1.0f);
    float3 vfx_irr = float3(0.0f);
    if (v3.vfx_on != 0u && v3.light_count > 0u && cp.w > 1e-3f) {
        float2 ndc = cp.xy / cp.w;
        float2 suv = float2(ndc.x * 0.5f + 0.5f, 0.5f - ndc.y * 0.5f);
        float view_z = -(fr.view_mat * float4(wp, 1.0f)).z;
        vfx_irr = bow_eval_clustered_lights(v3, lights, clusters, suv, view_z,
                                            wp, float3(0.0f, 1.0f, 0.0f), float3(0.0f, 1.0f, 0.0f),
                                            float3(1.0f), 0.0f, 1.0f, 0.45f, 3.0f);
    }

    GrassOut o;
    o.pos = cp;
    o.wp = wp;
    o.vfx_irr = vfx_irr;
    o.t = t;
    o.tint = g.tint;
    return o;
}

fragment float4 grass_fs(
    GrassOut in [[stage_in]],
    constant BowFrame &fr [[buffer(0)]],
    depth2d<float> shadow_tex [[texture(0)]],
    sampler shadow_samp [[sampler(0)]]
) {
    float3 sun_dir = normalize(fr.sun_water.xyz);
    float3 v = normalize(fr.cam_time.xyz - in.wp);
    float3 n = float3(0.0f, 1.0f, 0.0f);
    float sh = sample_shadow(shadow_tex, shadow_samp, fr.light_view_proj, in.wp, n, sun_dir);

    float3 root_col = float3(0.042f, 0.10f, 0.032f);
    float3 tip_a = float3(0.17f, 0.29f, 0.065f);
    float3 tip_b = float3(0.39f, 0.30f, 0.072f);
    float3 tip_col = mix(tip_a, tip_b, in.tint);
    float3 albedo = mix(root_col, tip_col, pow(in.t, 0.85f));

    float ao = mix(0.48f, 1.08f, in.t);
    float back = pow(clamp(dot(v, -sun_dir), 0.0f, 1.0f), 2.8f) * 0.65f * in.t;
    float3 amb = hemi_ambient(n) * 0.92f * ao;
    float3 direct = kSunColor * (0.48f + back) * mix(0.22f, 1.0f, sh);
    float3 col = albedo * (amb + direct + in.vfx_irr * mix(0.45f, 1.0f, in.t));
    col = apply_fog(col, in.wp, fr.cam_time.xyz, sun_dir);
    return float4(col, 0.0f);
}

// ---- Pass 2: Reflective Pond Water ----

struct WaterOut {
    float4 pos [[position]];
    float3 wp;
    float depth;
};

vertex WaterOut water_vs(
    uint vid [[vertex_id]],
    constant BowFrame &fr [[buffer(0)]],
    const device WaterVert *verts [[buffer(1)]]
) {
    WaterVert v = verts[vid];
    float wy = fr.sun_water.w;
    float3 wp = float3(v.x, wy, v.z);
    WaterOut o;
    o.pos = fr.view_proj * float4(wp, 1.0f);
    o.wp = wp;
    o.depth = wy - v.bed_y;
    return o;
}

inline float water_wave(float2 p, float t) {
    float w0 = vnoise2(p * 0.95f + float2(t * 0.42f, -t * 0.31f));
    float w1 = vnoise2(p * 2.15f + float2(-t * 0.58f, t * 0.47f));
    return w0 * 0.65f + w1 * 0.35f;
}

fragment float4 water_fs(
    WaterOut in [[stage_in]],
    constant BowFrame &fr [[buffer(0)]],
    constant BowV3ShadeParams &v3 [[buffer(8)]],
    const device VfxProxyLight *lights [[buffer(9)]],
    constant VfxOrreryState &orrery [[buffer(11)]],
    texture2d<float> ripple_tex [[texture(5)]]
) {
    if (in.depth <= -0.02f) discard_fragment();
    float depth = max(in.depth, 0.0f);
    float t = fr.cam_time.w;
    float2 p = in.wp.xz;
    const float e = 0.14f;
    float hc = water_wave(p, t);
    float hx = water_wave(p + float2(e, 0.0f), t) - hc;
    float hz = water_wave(p + float2(0.0f, e), t) - hc;
    float ripple_amp = mix(0.022f, 0.062f, smoothstep(0.0f, 0.7f, depth));
    float3 n = normalize(float3(-hx * ripple_amp / e, 1.0f, -hz * ripple_amp / e));

    // Perturb water normal from 256x256 damped pond ripple wavefield ([-32,10] x [-28,14] m).
    if (v3.vfx_on != 0u) {
        float2 ruv = (p - float2(VFX_POND_MIN_X, VFX_POND_MIN_Z))
                   / float2(VFX_POND_MAX_X - VFX_POND_MIN_X, VFX_POND_MAX_Z - VFX_POND_MIN_Z);
        if (ruv.x > 0.0f && ruv.x < 1.0f && ruv.y > 0.0f && ruv.y < 1.0f) {
            constexpr sampler kRipSamp(coord::normalized, address::clamp_to_edge, filter::linear);
            const float du = 1.0f / float(VFX_RIPPLE_RES);
            float rL = ripple_tex.sample(kRipSamp, ruv - float2(du, 0.0f)).x;
            float rR = ripple_tex.sample(kRipSamp, ruv + float2(du, 0.0f)).x;
            float rD = ripple_tex.sample(kRipSamp, ruv - float2(0.0f, du)).x;
            float rU = ripple_tex.sample(kRipSamp, ruv + float2(0.0f, du)).x;
            float2 rg = clamp(float2(rR - rL, rU - rD) * 0.85f, float2(-0.65f), float2(0.65f));
            n = normalize(float3(n.x - rg.x, n.y, n.z - rg.y));
        }
    }

    float3 sun_dir = normalize(fr.sun_water.xyz);
    float3 v = normalize(fr.cam_time.xyz - in.wp);
    float3 r = reflect(-v, n);
    r.y = max(r.y, 0.015f);
    r = normalize(r);

    float3 sky_refl = eval_sky(r, sun_dir, t, false);
    if (v3.vfx_on != 0u) {
        sky_refl = eval_orrery_refl(sky_refl, in.wp, r, orrery, t);
    }

    // Crisp golden sun specular glitter on ripples.
    float3 h = normalize(sun_dir + v);
    float glitter = pow(max(dot(n, h), 0.0f), 180.0f) * 8.5f + pow(max(dot(n, h), 0.0f), 32.0f) * 0.45f;

    // Shallow-to-deep teal/emerald water body tint.
    float3 shallow = float3(0.10f, 0.30f, 0.26f);
    float3 deep = float3(0.025f, 0.10f, 0.13f);
    float3 body = mix(shallow, deep, smoothstep(0.08f, 1.35f, depth));

    // Schlick Fresnel (F0 = 0.025 for water, slightly boosted for scenic golden-hour mirror).
    float ndv = clamp(dot(n, v), 0.0f, 1.0f);
    float fresnel = clamp(0.05f + 0.95f * pow(1.0f - ndv, 4.2f), 0.08f, 0.96f);

    float3 col = mix(body, sky_refl, fresnel) + float3(1.0f, 0.72f, 0.36f) * glitter;

    // Unclustered VfxProxyLight specular highlights on the pond (capped cleanly).
    if (v3.vfx_on != 0u && v3.light_count > 0u) {
        uint count = min(v3.light_count, VFX_MAX_LIGHTS);
        float3 vfx_spec = float3(0.0f);
        for (uint i = 0u; i < count; ++i) {
            VfxProxyLight lt = lights[i];
            float3 to_l = float3(lt.px, lt.py, lt.pz) - in.wp;
            float d2 = dot(to_l, to_l);
            float att = bow_karis_atten(d2, lt.inv_r, lt.src_radius);
            if (att <= 1e-6f) continue;
            float3 l = to_l * rsqrt(max(d2, 1e-6f));
            float ndl = max(dot(n, l), 0.0f);
            if (ndl <= 0.0f) continue;
            float3 hv = l + v;
            float hl2 = dot(hv, hv);
            float3 hl = (hl2 > 1e-8f) ? (hv * rsqrt(hl2)) : n;
            float ndh = max(dot(n, hl), 0.0f);
            float sp = pow(ndh, 96.0f) * 2.2f + pow(ndh, 18.0f) * 0.22f;
            vfx_spec += float3(lt.r, lt.g, lt.b) * (att * sp * ndl);
        }
        col += bow_soft_cap(vfx_spec, 4.5f);
    }

    // Soft pale shoreline foam ring.
    float foam_n = vnoise2(p * 1.9f + float2(t * 0.25f, -t * 0.18f));
    float foam = (1.0f - smoothstep(0.02f, 0.24f + foam_n * 0.12f, depth)) * smoothstep(0.0f, 0.04f, depth);
    col = mix(col, float3(0.88f, 0.82f, 0.72f), foam * 0.62f);

    col = apply_fog(col, in.wp, fr.cam_time.xyz, sun_dir);
    float alpha = clamp(smoothstep(0.0f, 0.32f, depth) * 0.55f + fresnel * 0.52f + foam * 0.55f, 0.0f, 0.96f);
    return float4(col, alpha);
}

// ---- Pass 2: Ambient Drifting Golden Pollen / Fireflies (24,000 additive points) ----

struct PollenOut {
    float4 pos [[position]];
    float psize [[point_size]];
    float alpha;
    float warm;
};

vertex PollenOut pollen_vs(uint vid [[vertex_id]], constant BowFrame &fr [[buffer(0)]]) {
    float r0 = hash11(vid * 4u + 0u);
    float r1 = hash11(vid * 4u + 1u);
    float r2 = hash11(vid * 4u + 2u);
    float r3 = hash11(vid * 4u + 3u);

    float t = fr.cam_time.w;
    const float box = 90.0f;
    const float box_y = 22.0f;
    float3 cam = fr.cam_time.xyz;

    float3 base = float3(r0 * box, r1 * box_y, r2 * box);
    base.x += t * (0.45f + r3 * 0.35f) + sin(t * 0.7f + r1 * 25.0f) * 0.8f;
    base.y += sin(t * (0.55f + r3 * 0.4f) + r0 * 40.0f) * 0.65f;
    base.z += t * (0.22f + r0 * 0.2f) + cos(t * 0.6f + r2 * 25.0f) * 0.7f;

    // Wrap smoothly in a 90x22x90 m volume around the player.
    float3 rel = base - cam;
    rel.x = fract(rel.x / box + 0.5f) * box - box * 0.5f;
    rel.z = fract(rel.z / box + 0.5f) * box - box * 0.5f;
    rel.y = fract((rel.y - 3.0f) / box_y + 0.5f) * box_y - box_y * 0.5f + 3.0f;

    float3 wp = cam + rel;
    float dist = length(rel);
    float4 cp = fr.view_proj * float4(wp, 1.0f);

    float near_fade = smoothstep(1.8f, 5.5f, dist);
    float far_fade = 1.0f - smoothstep(28.0f, 44.0f, dist);
    float pulse = 0.45f + 0.55f * sin(t * (1.2f + r3 * 1.8f) + r2 * 60.0f);

    PollenOut o;
    o.pos = cp;
    o.psize = clamp((24.0f + r3 * 18.0f) / max(dist, 1.5f), 1.5f, 6.5f);
    o.alpha = near_fade * far_fade * pulse * (0.14f + 0.22f * r3);
    o.warm = r3;
    return o;
}

fragment float4 pollen_fs(PollenOut in [[stage_in]], float2 pc [[point_coord]]) {
    float2 d = pc * 2.0f - 1.0f;
    float r2 = dot(d, d);
    if (r2 > 1.0f) discard_fragment();
    float glow = (1.0f - r2) * (1.0f - r2);
    float3 col = mix(float3(1.6f, 1.05f, 0.38f), float3(2.2f, 1.65f, 0.72f), in.warm);
    return float4(col * glow * in.alpha, 1.0f);
}

// ---- Pass 1 & 2: Instanced 3D World Arrows ----

inline float3 transform_arrow_pos(MeshVert v, BowArrow a, thread float3 &out_n) {
    float3 fwd = normalize(float3(a.dx, a.dy, a.dz) + float3(0.0f, 0.0f, 1e-7f));
    float3 ref = (abs(fwd.y) > 0.96f) ? float3(1.0f, 0.0f, 0.0f) : float3(0.0f, 1.0f, 0.0f);
    float3 right = normalize(cross(ref, fwd));
    float3 up = cross(fwd, right);

    // Local arrow mesh has +Z = forward (tip at +0.06, shaft 0..-0.80).
    float3 lp = float3(v.px, v.py, v.pz);
    if (a.state == 2u && a.wobble > 0.001f) {
        float back = max(-lp.z, 0.0f);
        float phase = a.age * 46.0f + float(a.id) * 1.7f;
        float amp = a.wobble * a.wobble * back * 0.085f;
        lp.x += sin(phase) * amp;
        lp.y += cos(phase * 1.23f) * amp * 0.65f;
    }
    float3 wp = float3(a.px, a.py, a.pz) + right * lp.x + up * lp.y + fwd * lp.z;
    out_n = normalize(right * v.nx + up * v.ny + fwd * v.nz);
    return wp;
}

vertex ShadowOut arrow_shadow_vs(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    constant BowFrame &fr [[buffer(0)]],
    const device MeshVert *verts [[buffer(1)]],
    const device BowArrow *arrows [[buffer(2)]]
) {
    float3 wn;
    float3 wp = transform_arrow_pos(verts[vid], arrows[iid], wn);
    ShadowOut o;
    o.pos = fr.light_view_proj * float4(wp, 1.0f);
    return o;
}

struct ArrowOut {
    float4 pos [[position]];
    float3 wp;
    float3 wn;
    uint mat [[flat]];
};

vertex ArrowOut arrow_vs(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    constant BowFrame &fr [[buffer(0)]],
    const device MeshVert *verts [[buffer(1)]],
    const device BowArrow *arrows [[buffer(2)]]
) {
    MeshVert v = verts[vid];
    float3 wn;
    float3 wp = transform_arrow_pos(v, arrows[iid], wn);
    ArrowOut o;
    o.pos = fr.view_proj * float4(wp, 1.0f);
    o.wp = wp;
    o.wn = wn;
    o.mat = v.mat;
    return o;
}

fragment float4 arrow_fs(
    ArrowOut in [[stage_in]],
    constant BowFrame &fr [[buffer(0)]],
    depth2d<float> shadow_tex [[texture(0)]],
    sampler shadow_samp [[sampler(0)]]
) {
    float3 n = normalize(in.wn);
    float3 sun_dir = normalize(fr.sun_water.xyz);
    float3 v = normalize(fr.cam_time.xyz - in.wp);
    float sh = sample_shadow(shadow_tex, shadow_samp, fr.light_view_proj, in.wp, n, sun_dir);

    float3 albedo = float3(0.48f, 0.31f, 0.15f);
    float spec_k = 0.20f;
    float spec_pow = 28.0f;
    if (in.mat == 14u) {
        albedo = float3(0.68f, 0.10f, 0.08f);
        spec_k = 0.12f; spec_pow = 16.0f;
    } else if (in.mat == 15u) {
        albedo = float3(0.58f, 0.62f, 0.68f);
        spec_k = 0.95f; spec_pow = 64.0f;
    }
    float ndl = max(dot(n, sun_dir), 0.0f);
    float3 h = normalize(sun_dir + v);
    float spec = pow(max(dot(n, h), 0.0f), spec_pow) * spec_k;
    float3 amb = hemi_ambient(n) * 0.95f;
    float3 col = albedo * (amb + kSunColor * (ndl * mix(0.25f, 1.0f, sh) + 0.10f)) + kSunColor * spec * sh;
    col = apply_fog(col, in.wp, fr.cam_time.xyz, sun_dir);
    return float4(col, 0.0f);
}

// ---- Pass 2: Subtle Sunlit Wind Trail Behind Flying Arrows (additive ribbon) ----

struct TrailOut {
    float4 pos [[position]];
    float u;
    float side;
    float vis;
};

vertex TrailOut trail_vs(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    constant BowFrame &fr [[buffer(0)]],
    const device BowArrow *arrows [[buffer(1)]]
) {
    BowArrow a = arrows[iid];
    TrailOut o;
    if (a.state != 1u || a.age < 0.004f || a.speed < 2.0f) {
        o.pos = float4(0.0f, 0.0f, 2.0f, 1.0f);
        o.u = 1.0f; o.side = 0.0f; o.vis = 0.0f;
        return o;
    }
    uint seg = vid >> 1u;
    float side = ((vid & 1u) != 0u) ? 1.0f : -1.0f;
    float u = float(seg) * (1.0f / 15.0f);
    float span = min(a.age, 0.095f);
    float s = u * span;

    float3 dir = normalize(float3(a.dx, a.dy, a.dz));
    float3 vel = dir * a.speed;
    float3 tail = float3(a.px, a.py, a.pz) - dir * 0.72f;
    float3 wp = tail - vel * s + float3(0.0f, 0.5f * 14.5f * s * s, 0.0f);

    float3 to_cam = fr.cam_time.xyz - wp;
    float3 perp = cross(dir, to_cam);
    float pl = length(perp);
    perp = (pl > 1e-4f) ? (perp / pl) : float3(0.0f, 1.0f, 0.0f);
    float half_w = mix(0.022f, 0.003f, u);
    wp += perp * (side * half_w);

    o.pos = fr.view_proj * float4(wp, 1.0f);
    o.u = u;
    o.side = side;
    o.vis = clamp(a.speed / 50.0f, 0.35f, 1.0f) * clamp(span / 0.03f, 0.0f, 1.0f);
    return o;
}

fragment float4 trail_fs(TrailOut in [[stage_in]]) {
    if (in.vis <= 0.001f) discard_fragment();
    float fade = (1.0f - in.u) * (1.0f - in.u) * (1.0f - in.side * in.side);
    float3 col = mix(float3(2.2f, 1.75f, 0.95f), float3(1.1f, 0.85f, 0.55f), in.u);
    return float4(col * fade * in.vis * 0.42f, 1.0f);
}

// ---- Pass 2: Stateless Analytic GPU Impact Burst Particles (32 x 256 = 8,192) ----

struct BurstOut {
    float4 pos [[position]];
    float psize [[point_size]];
    float3 col;
    float alpha;
};

vertex BurstOut burst_vs(
    uint vid [[vertex_id]],
    constant BowFrame &fr [[buffer(0)]],
    const device BowBurst *bursts [[buffer(1)]]
) {
    uint bid = vid >> 8u;
    uint pid = vid & 255u;
    BowBurst b = bursts[bid];
    uint kind = b.kind_seed & 0xFFu;
    uint bseed = b.kind_seed >> 8u;

    BurstOut o;
    o.pos = float4(0.0f, 0.0f, 2.0f, 1.0f);
    o.psize = 0.0f;
    o.col = float3(0.0f);
    o.alpha = 0.0f;

    float age = fr.cam_time.w - b.t0;
    if (kind == 0u || age < 0.0f || age > 1.35f) return o;

    uint max_p = (kind == 5u) ? 168u : ((kind == 4u || kind == 6u) ? 96u : ((kind == 3u) ? 84u : 64u));
    if (pid >= max_p) return o;

    uint h = pcg_hash(bseed * 977u + pid * 131u + kind * 31u);
    float r0 = hash11(h);
    float r1 = hash11(h + 1u);
    float r2 = hash11(h + 2u);
    float r3 = hash11(h + 3u);

    float3 n = normalize(float3(b.nx, b.ny, b.nz) + float3(0.0f, 1e-6f, 0.0f));
    float3 ref = (abs(n.y) > 0.92f) ? float3(1.0f, 0.0f, 0.0f) : float3(0.0f, 1.0f, 0.0f);
    float3 t1 = normalize(cross(ref, n));
    float3 t2 = cross(n, t1);

    float phi = r0 * 6.2831853f;
    float cos_th = mix(0.12f, 1.0f, r1);
    float sin_th = sqrt(max(1.0f - cos_th * cos_th, 0.0f));
    float3 dir = normalize(t1 * (cos(phi) * sin_th) + t2 * (sin(phi) * sin_th) + n * cos_th);

    float life = 0.55f + r2 * 0.45f;
    float spd = 2.5f + r3 * 4.5f;
    float drag = 2.8f;
    float grav = 9.5f;
    float sz = 44.0f;
    float3 col = float3(1.0f);
    float a_scale = 0.9f;

    if (kind == 5u) {
        // Bullseye: crisp golden-white glittering spark burst + slow rising golden embers!
        if (pid < 116u) {
            life = 0.42f + r2 * 0.46f;
            spd = 4.2f + r3 * 9.5f;
            drag = 2.2f;
            grav = 6.8f;
            sz = 26.0f + r3 * 28.0f;
            col = mix(float3(4.2f, 1.95f, 0.22f), float3(7.2f, 5.2f, 1.6f), r3 * r3);
            a_scale = 0.95f;
        } else {
            life = 0.75f + r2 * 0.55f;
            spd = 1.6f + r3 * 3.8f;
            drag = 2.8f;
            grav = -2.4f;
            sz = 22.0f + r2 * 22.0f;
            col = mix(float3(3.6f, 1.55f, 0.18f), float3(5.8f, 3.8f, 0.9f), r3);
            a_scale = 0.88f * (0.55f + 0.45f * sin(age * 28.0f + r0 * 30.0f));
        }
    } else if (kind == 4u) {
        // Target hit: warm straw, crimson, and gold flecks.
        life = 0.38f + r2 * 0.38f;
        spd = 2.4f + r3 * 5.6f;
        drag = 2.8f;
        grav = 8.5f;
        sz = 26.0f + r2 * 22.0f;
        if (r3 < 0.45f) col = float3(1.5f, 1.15f, 0.45f);
        else if (r3 < 0.78f) col = float3(1.8f, 0.32f, 0.18f);
        else col = float3(3.4f, 2.2f, 0.55f);
        a_scale = 0.92f;
    } else if (kind == 3u) {
        // Stone / arch: crisp orange-white sparks.
        life = 0.26f + r2 * 0.30f;
        spd = 3.5f + r3 * 7.5f;
        drag = 2.2f;
        grav = 11.5f;
        sz = 38.0f + r3 * 32.0f;
        col = mix(float3(3.6f, 1.35f, 0.25f), float3(6.5f, 5.2f, 2.8f), r3);
        a_scale = 0.95f;
    } else if (kind == 6u) {
        // Water splash: bright airy cyan-white droplets.
        life = 0.42f + r2 * 0.42f;
        spd = 2.2f + r3 * 5.5f;
        dir = normalize(dir + float3(0.0f, 0.55f, 0.0f));
        drag = 2.0f;
        grav = 12.0f;
        sz = 48.0f + r2 * 40.0f;
        col = mix(float3(0.95f, 1.55f, 1.85f), float3(2.4f, 2.5f, 2.55f), r3);
        a_scale = 0.85f;
    } else if (kind == 2u) {
        // Wood / tree: bark splinters & warm leaf flecks.
        life = 0.38f + r2 * 0.36f;
        spd = 1.8f + r3 * 4.2f;
        drag = 3.2f;
        grav = 10.0f;
        sz = 40.0f + r2 * 30.0f;
        col = (r3 < 0.7f) ? float3(0.55f, 0.34f, 0.16f) : float3(0.45f, 0.62f, 0.22f);
        a_scale = 0.85f;
    } else {
        // Dirt / grass: earthy dust & sunlit grass flecks.
        life = 0.40f + r2 * 0.38f;
        spd = 1.6f + r3 * 3.8f;
        drag = 3.4f;
        grav = 9.5f;
        sz = 44.0f + r2 * 36.0f;
        col = (r3 < 0.65f) ? float3(0.58f, 0.40f, 0.22f) : float3(0.38f, 0.56f, 0.18f);
        a_scale = 0.80f;
    }

    if (age >= life) return o;
    float u = age / life;
    float disp_t = (1.0f - exp(-drag * age)) / drag;
    float3 wp = float3(b.x, b.y, b.z) + n * 0.03f + dir * (spd * disp_t) + float3(0.0f, -0.5f * grav * age * age, 0.0f);
    if (kind == 6u && wp.y < fr.sun_water.w) return o;

    float dist = max(length(wp - fr.cam_time.xyz), 1.0f);
    float fade = (1.0f - u) * (1.0f - u * 0.5f);
    float res_scale = float(fr.height) * (1.0f / 1080.0f);
    o.pos = fr.view_proj * float4(wp, 1.0f);
    o.psize = clamp((sz * res_scale * (1.0f - 0.45f * u)) / dist, 2.0f, 18.0f);
    o.col = col;
    o.alpha = fade * a_scale;
    return o;
}

fragment float4 burst_fs(BurstOut in [[stage_in]], float2 pc [[point_coord]]) {
    float2 d = pc * 2.0f - 1.0f;
    float r2 = dot(d, d);
    if (r2 > 1.0f) discard_fragment();
    float t = 1.0f - r2;
    float soft = t * t * t;
    float a = soft * in.alpha;
    if (a < 0.01f) discard_fragment();
    return float4(in.col, clamp(a, 0.0f, 1.0f));
}

// ---- Pass 2: Dynamic First-Person Bow & Arrow Viewmodel (znear=0, zfar=0.04) ----

inline float3 rot_euler_yxz(float3 p, float yaw, float pitch, float roll) {
    float cr = cos(roll), sr = sin(roll);
    float3 a = float3(p.x * cr - p.y * sr, p.x * sr + p.y * cr, p.z);
    float cp = cos(pitch), sp = sin(pitch);
    float3 b = float3(a.x, a.y * cp - a.z * sp, a.y * sp + a.z * cp);
    float cy = cos(yaw), sy = sin(yaw);
    return float3(b.x * cy + b.z * sy, b.y, -b.x * sy + b.z * cy);
}

struct VmOut {
    float4 pos [[position]];
    float3 vn;
    float3 vp;
    float2 uv;
    uint mat [[flat]];
};

vertex VmOut viewmodel_vs(
    uint vid [[vertex_id]],
    constant BowFrame &fr [[buffer(0)]],
    const device MeshVert *verts [[buffer(1)]]
) {
    MeshVert v = verts[vid];
    float t = fr.cam_time.w;
    float draw = fr.bow_state.x;
    float twang = fr.bow_state.y;
    float recoil = fr.bow_state.z;
    float reload = fr.bow_state.w;
    float aim = fr.aim_blend;
    float tremor = fr.tremor;

    // Exact bow-local constants matching build_viewmodel_mesh() in host_mac.m.
    const float kTipY = 0.48f;
    const float kTipZ = 0.065f;
    const float kNockY = 0.032f;
    float tip_dz = 0.115f * draw + 0.010f * twang;
    float tip_dy = 0.045f * draw;
    float nock_dz = 0.28f * draw + 0.036f * twang;

    float3 lp = float3(v.px, v.py, v.pz);
    float3 ln = float3(v.nx, v.ny, v.nz);

    if (v.mat == 10u || v.mat == 11u) {
        // Recurve limbs flex backward (+Z) and slightly inward along Y; grip stays rigid.
        float s = clamp(lp.y / kTipY, -1.0f, 1.0f);
        float as = abs(s);
        float fu = max(as - 0.16f, 0.0f) * (1.0f / 0.84f);
        float fw = fu * fu;
        float sgn = (s >= 0.0f) ? 1.0f : -1.0f;
        lp.z += tip_dz * fw;
        lp.y -= sgn * tip_dy * fw;
    } else if (v.mat == 12u) {
        // Two-segment bowstring: v.v = 0 (bottom tip), 0.5 (nock midpoint), 1 (top tip).
        if (v.v < 0.25f) {
            lp.y += tip_dy;
            lp.z += tip_dz;
        } else if (v.v > 0.75f) {
            lp.y -= tip_dy;
            lp.z += tip_dz;
        } else {
            lp.z += nock_dz;
        }
    } else {
        // Nocked arrow (local mesh has nock at origin, shaft along -Z).
        if (reload > 0.72f) {
            VmOut dead;
            dead.pos = float4(0.0f, 0.0f, 2.0f, 1.0f);
            dead.vn = float3(0.0f, 1.0f, 0.0f);
            dead.vp = float3(0.0f, 0.0f, -1.0f);
            dead.uv = float2(0.0f);
            dead.mat = v.mat;
            return dead;
        }
        float3 nock_p = float3(0.0f, kNockY, kTipZ + nock_dz);
        float3 rest_p = float3(-0.017f, kNockY, -0.09f);
        float3 afwd = normalize(rest_p - nock_p);
        float3 aright = normalize(cross(afwd, float3(0.0f, 1.0f, 0.0f)));
        float3 aup = cross(aright, afwd);
        lp = nock_p + aright * v.px + aup * v.py + afwd * (-v.pz);
        ln = normalize(aright * v.nx + aup * v.ny + afwd * (-v.nz));
        if (reload > 0.0001f) {
            float rt = reload * (1.0f / 0.72f);
            rt = rt * rt;
            lp += float3(0.18f * rt, -0.34f * rt, 0.14f * rt);
        }
    }

    // Smooth blend from relaxed lower-right rest pose to natural aiming stance (center stays clear).
    float yaw = mix(0.22f, 0.24f, aim);
    float pitch = mix(-0.12f, -0.02f, aim) + recoil * 0.065f;
    float roll = mix(0.18f, 0.14f, aim);
    float3 offset = mix(float3(0.56f, -0.28f, -0.72f), float3(0.30f, -0.10f, -0.92f), aim);
    offset.z += recoil * 0.045f;
    offset.y += recoil * 0.014f;

    float3 p = rot_euler_yxz(lp, yaw, pitch, roll) + offset;
    float3 n = normalize(rot_euler_yxz(ln, yaw, pitch, roll));

    // Gentle sway + walk bob + breathing (steadier while aiming) + subtle full-draw micro-tremor.
    float steady = mix(1.0f, 0.28f, aim);
    float breath_y = sin(t * 1.55f) * 0.0055f * steady;
    float breath_x = cos(t * 0.78f) * 0.0028f * steady;
    float trem_x = (sin(t * 37.0f) * 0.6f + sin(t * 61.0f) * 0.4f) * 0.0018f * tremor;
    float trem_y = (cos(t * 43.0f) * 0.6f + sin(t * 73.0f) * 0.4f) * 0.0018f * tremor;
    p.x += (fr.sway_bob.x + fr.sway_bob.z * 0.45f) * steady + breath_x + trem_x;
    p.y += (fr.sway_bob.y - fr.sway_bob.w * 0.42f) * steady + breath_y + trem_y;

    VmOut o;
    o.pos = fr.proj_mat * float4(p, 1.0f);
    o.vn = n;
    o.vp = p;
    o.uv = float2(v.u, v.v);
    o.mat = v.mat;
    return o;
}

fragment float4 viewmodel_fs(
    VmOut in [[stage_in]],
    constant BowFrame &fr [[buffer(0)]],
    constant BowV3ShadeParams &v3 [[buffer(8)]],
    const device VfxProxyLight *lights [[buffer(9)]],
    const device uint2 *clusters [[buffer(10)]]
) {
    float3 n = normalize(in.vn);
    // Rotate world sun & up into view space for consistent golden-hour lighting on the bow.
    float3 sun_v = normalize((fr.view_mat * float4(fr.sun_water.xyz, 0.0f)).xyz);
    float3 up_v = normalize((fr.view_mat * float4(0.0f, 1.0f, 0.0f, 0.0f)).xyz);
    float3 v = normalize(-in.vp);

    float3 albedo = float3(0.25f, 0.12f, 0.05f);
    float spec_k = 0.25f;
    float spec_pow = 36.0f;
    if (in.mat == 10u) {
        // Warm dark walnut / amber recurve wood with subtle grain
        float g = 0.88f + 0.12f * sin(in.uv.y * 55.0f + in.uv.x * 6.0f);
        albedo = float3(0.24f, 0.105f, 0.042f) * g;
        spec_k = 0.34f; spec_pow = 42.0f;
    } else if (in.mat == 11u) {
        // Dark russet leather grip wrap
        float wrap = 0.85f + 0.15f * sin(in.uv.y * 95.0f);
        albedo = float3(0.11f, 0.055f, 0.032f) * wrap;
        spec_k = 0.08f; spec_pow = 14.0f;
    } else if (in.mat == 12u) {
        // Pale taut linen bowstring
        albedo = float3(0.68f, 0.62f, 0.50f);
        spec_k = 0.15f; spec_pow = 20.0f;
    } else if (in.mat == 13u) {
        // Light cedar arrow shaft
        albedo = float3(0.46f, 0.30f, 0.15f);
        spec_k = 0.18f; spec_pow = 28.0f;
    } else if (in.mat == 14u) {
        // Subtle crimson fletching
        albedo = float3(0.54f, 0.09f, 0.075f);
        spec_k = 0.10f; spec_pow = 16.0f;
    } else {
        // Steel arrowhead
        albedo = float3(0.52f, 0.55f, 0.60f);
        spec_k = 0.95f; spec_pow = 72.0f;
    }

    float ndl = max(dot(n, sun_v), 0.0f);
    float3 h = normalize(sun_v + v);
    float spec = pow(max(dot(n, h), 0.0f), spec_pow) * spec_k;
    float3 amb = mix(float3(0.24f, 0.17f, 0.11f), float3(0.30f, 0.36f, 0.54f), clamp(dot(n, up_v) * 0.5f + 0.5f, 0.0f, 1.0f));
    float rim = pow(1.0f - max(dot(n, v), 0.0f), 3.0f) * 0.28f;
    float3 col = albedo * (amb * 1.05f + kSunColor * (ndl * 0.72f + 0.14f)) + kSunColor * (spec * 0.65f + rim * 0.35f);
    if (v3.vfx_on != 0u && v3.light_count > 0u && fr.width > 0u && fr.height > 0u) {
        // Transform view-space bow point/normal/view back to world space via transpose(R).
        float3x3 inv_r = transpose(float3x3(fr.view_mat[0].xyz, fr.view_mat[1].xyz, fr.view_mat[2].xyz));
        float3 wp = fr.cam_time.xyz + inv_r * in.vp;
        float3 wn = normalize(inv_r * n);
        float3 wv = normalize(inv_r * v);
        float2 suv = in.pos.xy / float2(float(fr.width), float(fr.height));
        float view_z = max(-in.vp.z, 0.01f);
        col += bow_eval_clustered_lights(v3, lights, clusters, suv, view_z,
                                         wp, wn, wv, albedo, spec_k * 0.65f, spec_pow, 0.12f, 2.5f);
    }
    return float4(col, 1.0f);
}

// ---- Pass 3: Soft HDR Bloom (Karis-weighted downsample + 3x3 tent upsample) ----

inline float karis_w(float3 c) {
    float l = dot(c, float3(0.2126f, 0.7152f, 0.0722f));
    return 1.0f / (1.0f + l);
}

fragment float4 bloom_down_fs(
    FsOut in [[stage_in]],
    texture2d<float> src [[texture(0)]],
    sampler samp [[sampler(0)]],
    constant BloomParams &bp [[buffer(0)]]
) {
    float2 d = bp.inv_src;
    float2 uv = in.uv;
    float3 c0 = src.sample(samp, uv + float2(-d.x, -d.y)).rgb;
    float3 c1 = src.sample(samp, uv + float2( d.x, -d.y)).rgb;
    float3 c2 = src.sample(samp, uv + float2(-d.x,  d.y)).rgb;
    float3 c3 = src.sample(samp, uv + float2( d.x,  d.y)).rgb;
    float3 cc = src.sample(samp, uv).rgb;
    if (bp.is_first != 0u) {
        // Soft threshold + Karis average to suppress single-pixel fireflies.
        float3 s0 = max(c0 - 0.65f, 0.0f);
        float3 s1 = max(c1 - 0.65f, 0.0f);
        float3 s2 = max(c2 - 0.65f, 0.0f);
        float3 s3 = max(c3 - 0.65f, 0.0f);
        float3 sc = max(cc - 0.65f, 0.0f);
        float w0 = karis_w(s0), w1 = karis_w(s1), w2 = karis_w(s2), w3 = karis_w(s3), wc = karis_w(sc) * 2.0f;
        float3 res = (s0 * w0 + s1 * w1 + s2 * w2 + s3 * w3 + sc * wc) / max(w0 + w1 + w2 + w3 + wc, 1e-4f);
        return float4(res, 1.0f);
    }
    return float4((c0 + c1 + c2 + c3) * 0.1875f + cc * 0.25f, 1.0f);
}

fragment float4 bloom_up_fs(
    FsOut in [[stage_in]],
    texture2d<float> src [[texture(0)]],
    sampler samp [[sampler(0)]],
    constant BloomParams &bp [[buffer(0)]]
) {
    float2 d = bp.inv_src * 1.25f;
    float2 uv = in.uv;
    float3 s = float3(0.0f);
    s += src.sample(samp, uv + float2(-d.x, -d.y)).rgb * 1.0f;
    s += src.sample(samp, uv + float2( 0.0f, -d.y)).rgb * 2.0f;
    s += src.sample(samp, uv + float2( d.x, -d.y)).rgb * 1.0f;
    s += src.sample(samp, uv + float2(-d.x,  0.0f)).rgb * 2.0f;
    s += src.sample(samp, uv).rgb * 4.0f;
    s += src.sample(samp, uv + float2( d.x,  0.0f)).rgb * 2.0f;
    s += src.sample(samp, uv + float2(-d.x,  d.y)).rgb * 1.0f;
    s += src.sample(samp, uv + float2( 0.0f,  d.y)).rgb * 2.0f;
    s += src.sample(samp, uv + float2( d.x,  d.y)).rgb * 1.0f;
    return float4(s * (bp.weight / 16.0f), 1.0f);
}

// ---- Composite (P8): Depth-Masked Distortion + AgX + Vignette + Reticle + TPDF Dither ----

inline float bow_read_depth_uv(depth2d<float> depth_tex, float2 uv) {
    uint w = max(depth_tex.get_width(), 1u);
    uint h = max(depth_tex.get_height(), 1u);
    float2 fc = clamp(uv, float2(0.0f), float2(1.0f)) * float2(float(w), float(h));
    uint2 c = min(uint2(fc), uint2(w - 1u, h - 1u));
    return depth_tex.read(c);
}

inline float3 bow_arrow_kind_color(uint kind) {
    switch (kind & 3u) {
        case 1u: return float3(1.00f, 0.44f, 0.06f); // Solar: blazing amber
        case 2u: return float3(0.36f, 0.68f, 1.00f); // Vortex: electric violet-cyan
        case 3u: return float3(0.26f, 0.88f, 0.36f); // Volley: bright warm-emerald
        default: return float3(1.00f, 0.90f, 0.62f); // Pierce: ivory-gold
    }
}

fragment float4 composite_fs(
    FsOut in [[stage_in]],
    constant BowFrame &fr [[buffer(0)]],
    constant BowV3ShadeParams &v3 [[buffer(8)]],
    texture2d<float> hdr_tex [[texture(0)]],
    texture2d<float> bloom_tex [[texture(1)]],
    texture2d<float> distort_tex [[texture(2)]],
    depth2d<float> depth_tex [[texture(3)]],
    sampler samp [[sampler(0)]]
) {
    float3 hdr = hdr_tex.sample(samp, in.uv).rgb;

    // Foreground-depth-masked UV warp + 3-tap chromatic aberration (never warps viewmodel).
    if (v3.has_distort != 0u) {
        float z_here = bow_read_depth_uv(depth_tex, in.uv);
        if (!vfx_is_viewmodel_z(z_here)) {
            float z_lin_here = vfx_vp_z_to_lin(z_here);
            // 4-tap min gather on .w (linear distorter depth); never bilinear-filter .a!
            float4 zw = distort_tex.gather(samp, in.uv, int2(0), component::w);
            float z_dist = min(min(zw.x, zw.y), min(zw.z, zw.w));
            if (z_lin_here >= z_dist - 0.1f) {
                float3 dval = distort_tex.sample(samp, in.uv).xyz;
                float2 duv = clamp(dval.xy, float2(-0.12f), float2(0.12f));
                float ca = clamp(dval.z, 0.0f, 0.5f);
                if (dot(duv, duv) > 1e-10f) {
                    float2 uv_w = clamp(in.uv + duv, float2(0.0005f), float2(0.9995f));
                    float z_tap = bow_read_depth_uv(depth_tex, uv_w);
                    if (!vfx_is_viewmodel_z(z_tap) && vfx_vp_z_to_lin(z_tap) >= z_dist - 0.1f) {
                        if (ca > 1e-4f) {
                            float2 uv_r = clamp(in.uv + duv * (1.0f + ca), float2(0.0005f), float2(0.9995f));
                            float2 uv_b = clamp(in.uv + duv * (1.0f - ca), float2(0.0005f), float2(0.9995f));
                            float zr = bow_read_depth_uv(depth_tex, uv_r);
                            if (vfx_is_viewmodel_z(zr) || vfx_vp_z_to_lin(zr) < z_dist - 0.1f) uv_r = uv_w;
                            float zb = bow_read_depth_uv(depth_tex, uv_b);
                            if (vfx_is_viewmodel_z(zb) || vfx_vp_z_to_lin(zb) < z_dist - 0.1f) uv_b = uv_w;
                            hdr = float3(
                                hdr_tex.sample(samp, uv_r).r,
                                hdr_tex.sample(samp, uv_w).g,
                                hdr_tex.sample(samp, uv_b).b
                            );
                        } else {
                            hdr = hdr_tex.sample(samp, uv_w).rgb;
                        }
                    }
                }
            }
        }
    }

    float3 bloom = bloom_tex.sample(samp, in.uv).rgb;
    float3 col = vfx_agx_tonemap((hdr + bloom * 0.20f) * 0.88f);

    // Gentle cinematic vignette.
    float2 q = in.uv * 2.0f - 1.0f;
    float vig = 1.0f - dot(q, q) * 0.13f;
    col *= clamp(vig, 0.72f, 1.0f);

    // Dynamic reticle: crisp center dot + 4 contracting draw ticks + Perfect Draw ring + pips + hitmarker.
    float2 res = float2(float(max(fr.width, 1u)), float(max(fr.height, 1u)));
    float2 dp = (in.uv - 0.5f) * res;
    float rd = length(dp);
    float draw = fr.bow_state.x;
    float gold_t = smoothstep(0.94f, 0.99f, draw);
    bool perf_flag = (fr.flags & FLAG_PERFECT_DRAW) != 0u;
    float perf_t = perf_flag ? 1.0f : ((fr.perfect_draw > 0.5f) ? smoothstep(0.5f, 0.75f, fr.perfect_draw) : 0.0f);
    if (fr.perfect_draw > 0.5f && perf_t < 0.75f) perf_t = 0.75f;

    float3 kind_col = bow_arrow_kind_color(fr.arrow_kind);
    float3 ret_col = mix(mix(float3(0.96f), kind_col, 0.42f), kind_col, gold_t * 0.85f);
    ret_col = mix(ret_col, float3(1.0f, 0.92f, 0.45f), perf_t * 0.85f);

    if (draw > 0.01f) {
        float2 ad = abs(dp);
        float gap = mix(28.0f, 7.5f, draw);
        float tlen = mix(9.5f, 6.5f, draw);
        float vis = smoothstep(0.01f, 0.14f, draw);
        // Horizontal and vertical cardinal ticks.
        float hx = max(max(gap - ad.x, ad.x - (gap + tlen)), 0.0f);
        float dh = length(float2(hx, ad.y));
        float vy = max(max(gap - ad.y, ad.y - (gap + tlen)), 0.0f);
        float dv = length(float2(ad.x, vy));
        float dtick = min(dh, dv);
        float thalo = (1.0f - smoothstep(1.2f, 2.6f, dtick)) * 0.38f * vis;
        float tcore = (1.0f - smoothstep(0.55f, 1.35f, dtick)) * mix(0.76f, 0.98f, max(gold_t, perf_t)) * vis;
        col = mix(col, float3(0.02f), thalo);
        col = mix(col, ret_col, tcore);

        // Golden glint ring at full draw; bright crisp flash during Perfect Draw window.
        if (gold_t > 0.01f || perf_t > 0.01f) {
            float ring_r = mix(10.5f, 11.5f, perf_t);
            float ring_d = abs(rd - ring_r);
            if (perf_t > 0.01f) {
                float rhalo = (1.0f - smoothstep(1.0f, 3.0f, ring_d)) * 0.42f * perf_t;
                col = mix(col, float3(0.02f), rhalo);
            }
            float ring_w = mix(1.35f, 1.85f, perf_t);
            float ring_a = (1.0f - smoothstep(0.35f, ring_w, ring_d)) * max(0.38f * gold_t, 0.92f * perf_t);
            float3 ring_c = mix(float3(1.0f, 0.84f, 0.28f), float3(1.0f, 0.93f, 0.46f), perf_t);
            col = mix(col, ring_c, ring_a);
        }
    }

    // 4 minimal diegetic arrow-type pips 22 px below the reticle (dimmed on cooldown / 0 charges).
    if (abs(dp.y - 22.0f) < 5.0f && abs(dp.x) < 18.0f) {
        uint active_kind = fr.arrow_kind & 3u;
        for (uint i = 0u; i < 4u; ++i) {
            bool ready = (i == 0u)
                      || (i == 1u && fr.solar_charges > 0u)
                      || (i == 2u && fr.vortex_cd <= 0.001f)
                      || (i == 3u && fr.volley_cd <= 0.001f);
            bool active = (i == active_kind);
            float2 pc = float2((float(i) - 1.5f) * 8.5f, 22.0f);
            float pd = length(dp - pc);
            float pr = active ? 2.05f : 1.25f;
            float phalo = (1.0f - smoothstep(pr, pr + 1.35f, pd)) * (active ? 0.48f : 0.28f);
            float pa = (1.0f - smoothstep(pr * 0.45f, pr, pd))
                     * (active ? (ready ? 0.90f : 0.36f) : (ready ? 0.42f : 0.14f));
            float3 pcol = ready ? bow_arrow_kind_color(i) : mix(bow_arrow_kind_color(i), float3(0.28f), 0.65f);
            col = mix(col, float3(0.02f), phalo);
            col = mix(col, pcol, pa);
        }
    }

    // Crisp diagonal X hitmarker: 1=white (normal), 2=gold (bullseye/kill/orrery), 3=cyan (crit/headshot).
    if (fr.hit_timer > 0.0001f && fr.hit_kind != 0u) {
        float ht = clamp(fr.hit_timer * (1.0f / 0.22f), 0.0f, 1.0f);
        bool is_gold = (fr.hit_kind == 2u);
        bool is_crit = (fr.hit_kind == 3u);
        const float kInvSqrt2 = 0.70710678f;
        float2 rp = abs(float2((dp.x + dp.y) * kInvSqrt2, (dp.x - dp.y) * kInvSqrt2));
        float gap = mix(12.5f, 7.0f, ht);
        float hlen = is_gold ? 16.0f : (is_crit ? 15.0f : 10.0f);
        float hx = max(max(gap - rp.x, rp.x - (gap + hlen)), 0.0f);
        float hy = max(max(gap - rp.y, rp.y - (gap + hlen)), 0.0f);
        float dm = min(length(float2(hx, rp.y)), length(float2(rp.x, hy)));
        float thick = is_gold ? 1.85f : (is_crit ? 1.75f : 1.30f);
        float mhalo = (1.0f - smoothstep(thick, thick + 2.0f, dm)) * 0.78f * ht;
        float mcore = (1.0f - smoothstep(thick * 0.45f, thick, dm)) * 1.0f * ht;
        float3 mcol = is_gold ? float3(1.0f, 0.82f, 0.16f)
                    : (is_crit ? float3(0.10f, 0.86f, 1.0f) : float3(0.98f));
        col = mix(col, float3(0.02f), mhalo);
        col = mix(col, mcol, mcore);
    }

    float halo = (1.0f - smoothstep(1.3f, 2.5f, rd)) * 0.34f;
    float dot_a = (1.0f - smoothstep(0.9f, 1.65f, rd)) * 0.82f;
    col = mix(col, float3(0.02f), halo);
    col = mix(col, ret_col, dot_a);

    // TPDF dither in linear-ish tail to prevent 8-bit sky banding (target is BGRA8Unorm_sRGB).
    uint px = uint(in.pos.x);
    uint py = uint(in.pos.y);
    uint seed = px * 1973u + py * 9277u + fr.tick * 26699u;
    float dither = (hash11(seed) + hash11(seed ^ 0x5A5A5A5Au) - 1.0f) * (1.0f / 512.0f);
    col = clamp(col + dither, 0.0f, 1.0f);
    return float4(col, 1.0f);
}