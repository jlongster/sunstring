#include <metal_stdlib>
using namespace metal;

#include "vfx_common.h"
#include "lib/pbr_common.h"
#include "lib/pbr_shading.h"
#include "lib/water_sky_v5.h"
#include "lib/surface_contract.h"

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
    uint arrow_kind;          // 464: 0=Starlight, 1=Solar, 2=Vortex, 3=Gale, 4=Storm, 5=Rime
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

// Matches bow_mac/mac/host_mac.h PROP_* and bow_mac/mac/world_meshes_v5.h.
enum : uint {
    PROP_PINE       = 0u,
    PROP_AUTUMN     = 1u,
    PROP_BOULDER    = 2u,
    PROP_ARCH       = 3u,
    PROP_STONE      = 4u,
    PROP_TARGET     = 5u,
    PROP_KIND_COUNT = 6u,
};

enum : uint {
    WV5_FLAG_FOLIAGE_CARD = 1u << 0,
    WV5_FLAG_TWO_SIDED    = 1u << 1,
    WV5_FLAG_BITAN_NEG    = 1u << 2,
    WV5_FLAG_EMISSIVE     = 1u << 3,
};

enum : uint {
    WV5_SUB_DEFAULT      = 0u,
    WV5_SUB_TARGET_FACE  = 1u,
    WV5_SUB_TARGET_STRAW = 2u,
    WV5_SUB_RUNE_TRIM    = 3u,
    WV5_SUB_MOSS_CAP     = 4u,
    WV5_SUB_CANOPY_TIP   = 5u,
};

struct WorldVertV5 { // 48 B, align 4 (exact match with world_meshes_v5.h)
    float px, py, pz, u;
    float nx, ny, nz, v;
    uint  tan_oct_sign; // snorm16x2 octahedral tangent (lo=x, hi=y)
    uint  color_rgba8;  // sRGB vertex tint RGB + linear AO in A
    uint  meta;         // pbr_mat_or_fol:8 | sub_kind:8 | wind_w:8 | flags:8
    float uv_scale;     // auxiliary (radial r for target, else 1.0)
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
static_assert(sizeof(WorldVertV5) == 48 && alignof(WorldVertV5) == 4, "WorldVertV5 must be 48 bytes, align 4");
static_assert(__builtin_offsetof(WorldVertV5, nx)           == 16, "WorldVertV5.nx");
static_assert(__builtin_offsetof(WorldVertV5, tan_oct_sign) == 32, "WorldVertV5.tan_oct_sign");
static_assert(__builtin_offsetof(WorldVertV5, color_rgba8)  == 36, "WorldVertV5.color_rgba8");
static_assert(__builtin_offsetof(WorldVertV5, meta)         == 40, "WorldVertV5.meta");
static_assert(__builtin_offsetof(WorldVertV5, uv_scale)     == 44, "WorldVertV5.uv_scale");
static_assert(sizeof(GrassInst) == 32, "GrassInst must be 32 bytes");
static_assert(sizeof(WaterVert) == 16, "WaterVert must be 16 bytes");

// Mirrors EdMatOverride in bow_mac/mac/ed_mat_studio.h (14 x 32 B = 448 B at [[buffer(13)]]).
struct alignas(16) BowMatOv {
    float tint_r;
    float tint_g;
    float tint_b;
    float uv_scale;
    float normal_str;
    float rough_bias;
    float ao_str;
    float parallax_str;
};
static_assert(sizeof(BowMatOv) == 32, "BowMatOv must be 32 bytes");
static_assert(alignof(BowMatOv) == 16, "BowMatOv must be 16-byte aligned");
static_assert(__builtin_offsetof(BowMatOv, tint_r)       == 0,  "BowMatOv.tint_r");
static_assert(__builtin_offsetof(BowMatOv, uv_scale)     == 12, "BowMatOv.uv_scale");
static_assert(__builtin_offsetof(BowMatOv, normal_str)   == 16, "BowMatOv.normal_str");
static_assert(__builtin_offsetof(BowMatOv, rough_bias)   == 20, "BowMatOv.rough_bias");
static_assert(__builtin_offsetof(BowMatOv, ao_str)       == 24, "BowMatOv.ao_str");
static_assert(__builtin_offsetof(BowMatOv, parallax_str) == 28, "BowMatOv.parallax_str");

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

// ---- Golden-Hour Sky & Atmosphere (v5: lib/water_sky_v5.h) ----

inline float3 apply_fog(float3 col, float3 wp, float3 cam_pos, float3 sun_dir) {
    return sky_v5_aerial_fog(col, wp, cam_pos, sun_dir);
}

constexpr sampler kPbrAniso2(
    coord::normalized,
    address::repeat,
    filter::linear,
    mip_filter::linear,
    max_anisotropy(2)
);

constexpr sampler kPbrLinSamp(
    coord::normalized,
    address::repeat,
    filter::linear,
    mip_filter::linear
);

inline float3 apply_fog_mood(float3 col, float3 wp, float3 cam_pos, float3 sun_dir, constant BowMood &mood) {
    /* Exact early-out inside fog start distance (avoids full Rayleigh/Mie/Ozone eval on near pixels). */
    float3 dp = wp - cam_pos;
    float  fstart = (wsv5_mood_non_golden_w(mood) <= 0.001f) ? 20.0f : max(mood.fog_tint_start[3], 0.0f);
    if (dot(dp, dp) <= fstart * fstart) return col;
    return sky_v6_aerial_fog(col, wp, cam_pos, sun_dir, mood);
}

// ---- Shadow Sampling (3x3 PCF & fast 1-tap HW bilinear PCF with smooth edge fade) ----

inline float sample_shadow_fast(
    depth2d<float> shadow_tex,
    sampler shadow_samp,
    float4x4 light_vp,
    float3 wp,
    float3 n,
    float3 sun_dir,
    float bias_scale = 1.0f
) {
    float ndl = clamp(dot(n, sun_dir), 0.0f, 1.0f);
    float3 biased = wp + n * ((0.11f + (1.0f - ndl) * 0.18f) * bias_scale);
    float4 lp = light_vp * float4(biased, 1.0f);
    float3 ndc = lp.xyz / max(lp.w, 1e-5f);
    float2 uv = float2(ndc.x * 0.5f + 0.5f, 0.5f - ndc.y * 0.5f);
    if (ndc.z <= 0.0f || ndc.z >= 1.0f || uv.x <= 0.0f || uv.x >= 1.0f || uv.y <= 0.0f || uv.y >= 1.0f) {
        return 1.0f;
    }
    float z = ndc.z - 0.0007f;
    float sh = shadow_tex.sample_compare(shadow_samp, uv, z);
    float2 edge = min(uv, 1.0f - uv);
    float fade = smoothstep(0.01f, 0.09f, min(edge.x, edge.y));
    return mix(1.0f, sh, fade);
}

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
    const float off = 0.65f / 2048.0f;
    float sum = shadow_tex.sample_compare(shadow_samp, uv + float2(-off, -off), z)
              + shadow_tex.sample_compare(shadow_samp, uv + float2( off, -off), z)
              + shadow_tex.sample_compare(shadow_samp, uv + float2(-off,  off), z)
              + shadow_tex.sample_compare(shadow_samp, uv + float2( off,  off), z);
    float sh = sum * 0.25f;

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
// 1/pi-normalized GGX/Burley direct sun irradiance (~2.95x legacy non-1/pi Lambert kSunColor).
constant float3 kSunRadiance = float3(3.25f * 2.95f, 1.98f * 2.95f, 0.92f * 2.95f);
constant float  kIblIntensity = 1.05f;
constant float  kClusterInvLog2Ratio = 1.0f / 8.78135971f; // 1 / log2(220.0 / 0.5)

// ---- bow v6 BowMood helpers (exact identity for Mood 0 Golden Hour & zero-init fallback) ----

inline float3 bow_mood_sun_dir(constant BowFrame &fr, constant BowMood &mood) {
    if (wsv5_mood_valid(mood)) {
        float3 sd = float3(mood.sun_dir_disc[0], mood.sun_dir_disc[1], mood.sun_dir_disc[2]);
        if (dot(sd, sd) > 0.25f) return normalize(sd);
    }
    return pbr_safe_normalize(fr.sun_water.xyz, float3(0.0f, 0.25f, 0.968f));
}

inline float3 bow_mood_sun_color(constant BowMood &mood) {
    if (!wsv5_mood_valid(mood)) return kSunColor;
    float3 sc = max(float3(mood.sun_col_eclipse[0], mood.sun_col_eclipse[1], mood.sun_col_eclipse[2]), float3(0.0f));
    float lf = saturate(mood.weather_fx[1]);
    if (lf > 0.001f) {
        sc += float3(1.85f, 1.38f, 0.92f) * (lf * 0.75f);
    }
    return sc;
}

inline float3 bow_mood_sun_radiance(constant BowMood &mood) {
    return wsv5_mood_valid(mood) ? (bow_mood_sun_color(mood) * 2.95f) : kSunRadiance;
}

inline float3 bow_mood_hemi_ambient(float3 n, constant BowMood &mood) {
    if (!wsv5_mood_valid(mood)) return hemi_ambient(n);
    float3 sky_col = max(float3(mood.amb_sky_gtao[0], mood.amb_sky_gtao[1], mood.amb_sky_gtao[2]), float3(0.0f));
    float3 gnd_col = max(float3(mood.amb_gnd_ibl[0],  mood.amb_gnd_ibl[1],  mood.amb_gnd_ibl[2]),  float3(0.0f));
    return mix(gnd_col, sky_col, clamp(n.y * 0.5f + 0.5f, 0.0f, 1.0f));
}

// Per-normal IBL tint ratio relative to Golden Hour ([0.18,0.25,0.48] / [0.20,0.14,0.085], ibl=1.0).
inline float3 bow_mood_ibl_tint(float3 n, constant BowMood &mood) {
    if (wsv5_mood_non_golden_w(mood) <= 0.001f) return float3(1.0f);
    float3 sky_r = clamp(float3(mood.amb_sky_gtao[0], mood.amb_sky_gtao[1], mood.amb_sky_gtao[2])
                         / float3(0.18f, 0.25f, 0.48f), float3(0.06f), float3(2.4f));
    float3 gnd_r = clamp(float3(mood.amb_gnd_ibl[0],  mood.amb_gnd_ibl[1],  mood.amb_gnd_ibl[2])
                         / float3(0.20f, 0.14f, 0.085f), float3(0.06f), float3(2.4f));
    float  ibl_s = clamp(mood.amb_gnd_ibl[3], 0.15f, 1.8f);
    float3 tint  = mix(gnd_r, sky_r, saturate(n.y * 0.5f + 0.5f)) * ibl_s;
    float  lf    = saturate(mood.weather_fx[1]);
    if (lf > 0.001f) tint += float3(0.95f, 0.72f, 0.50f) * (lf * 0.55f);
    return tint;
}

inline float3 bow_mood_foliage_tint(constant BowMood &mood) {
    if (!wsv5_mood_valid(mood)) return float3(1.0f);
    float3 ft = float3(mood.foliage_tint_swirl[0], mood.foliage_tint_swirl[1], mood.foliage_tint_swirl[2]);
    return (dot(ft, ft) > 1e-4f) ? clamp(ft, float3(0.25f), float3(1.5f)) : float3(1.0f);
}

inline float4 bow_mood_wind(constant BowMood &mood) {
    if (!wsv5_mood_valid(mood)) return float4(0.8412f, 0.5407f, 1.0f, 0.35f);
    float2 wd = float2(mood.wind_params[0], mood.wind_params[1]);
    float  wl = length(wd);
    wd = (wl > 1e-3f) ? (wd / wl) : float2(0.8412f, 0.5407f);
    float spd  = clamp(mood.wind_params[2] > 0.01f ? mood.wind_params[2] : 1.0f, 0.15f, 3.8f);
    float gust = clamp(mood.wind_params[3], 0.0f, 1.8f);
    return float4(wd.x, wd.y, spd, gust);
}

inline float bow_mood_wetness(constant BowMood &mood) {
    return wsv5_mood_valid(mood) ? saturate(mood.world_fx[2]) : 0.0f;
}

inline float bow_mood_vfx_gain(constant BowMood &mood) {
    return (wsv5_mood_valid(mood) && mood.grade_params[3] > 0.01f)
        ? clamp(mood.grade_params[3], 0.45f, 2.2f) : 1.0f;
}

// 6 SUNSTRING arrow affinities (strictly NO neon cyan!).
inline float3 bow_arrow_kind_color(uint kind) {
    switch (kind) {
        case 1u: return float3(1.00f, 0.40f, 0.05f); // Solar: amber-fire
        case 2u: return float3(0.76f, 0.10f, 0.28f); // Vortex: deep crimson-violet
        case 3u: return float3(0.72f, 0.88f, 0.62f); // Gale: silver-emerald-gold
        case 4u: return float3(1.00f, 0.72f, 0.44f); // Storm: white-gold / crimson
        case 5u: return float3(0.84f, 0.86f, 0.90f); // Rime: pale frosted-silver
        default: return float3(1.00f, 0.92f, 0.70f); // Starlight: ivory-gold
    }
}

// Explicit-gradient triplanar PBR sample with dominant-axis 1-tap fast path (safe in non-uniform branches).
inline PbrTriplanarSample bow_sample_triplanar_grad(
    texture2d_array<float> albedo_ao,
    texture2d_array<float> nrm_rh,
    sampler                samp,
    float3                 wp,
    float3                 ddx_wp,
    float3                 ddy_wp,
    float3                 n_ws,
    float                  scale,
    uint                   layer,
    float                  sharpness       = 4.5f,
    float                  normal_strength = 1.0f
) {
    float3 N  = pbr_safe_normalize(n_ws, float3(0.0f, 1.0f, 0.0f));
    float3 aN = abs(N);

    float3 p  = wp * scale;
    float3 dx = ddx_wp * scale;
    float3 dy = ddy_wp * scale;

    float3 sgn = float3(N.x < 0.0f ? -1.0f : 1.0f,
                        N.y < 0.0f ? -1.0f : 1.0f,
                        N.z < 0.0f ? -1.0f : 1.0f);

    if (max(aN.x, max(aN.y, aN.z)) > 0.82f) {
        PbrSample s;
        float3 n_out;
        if (aN.y >= aN.x && aN.y >= aN.z) {
            s = pbr_sample_uv_grad(albedo_ao, nrm_rh, samp,
                                   float2(p.x * sgn.y, p.z),
                                   float2(dx.x * sgn.y, dx.z), float2(dy.x * sgn.y, dy.z), layer);
            float3 tn = pbr_scale_normal_ts(s.normal_ts, normal_strength);
            tn.x *= sgn.y;
            n_out = float3(tn.xy + N.xz, N.y).xzy;
        } else if (aN.x >= aN.z) {
            s = pbr_sample_uv_grad(albedo_ao, nrm_rh, samp,
                                   float2(p.z * sgn.x, p.y),
                                   float2(dx.z * sgn.x, dx.y), float2(dy.z * sgn.x, dy.y), layer);
            float3 tn = pbr_scale_normal_ts(s.normal_ts, normal_strength);
            tn.x *= sgn.x;
            n_out = float3(tn.xy + N.zy, N.x).zyx;
        } else {
            s = pbr_sample_uv_grad(albedo_ao, nrm_rh, samp,
                                   float2(-p.x * sgn.z, p.y),
                                   float2(-dx.x * sgn.z, dx.y), float2(-dy.x * sgn.z, dy.y), layer);
            float3 tn = pbr_scale_normal_ts(s.normal_ts, normal_strength);
            tn.x *= -sgn.z;
            n_out = float3(tn.xy + N.xy, N.z);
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
    float  acc_ao  = 0.0f, acc_r = 0.0f, acc_h = 0.0f;
    float3 acc_n   = float3(0.0f);

    if (bw.x > 0.0f) {
        PbrSample sx = pbr_sample_uv_grad(albedo_ao, nrm_rh, samp,
                                          float2(p.z * sgn.x, p.y),
                                          float2(dx.z * sgn.x, dx.y), float2(dy.z * sgn.x, dy.y), layer);
        float3 tnx = pbr_scale_normal_ts(sx.normal_ts, normal_strength);
        tnx.x *= sgn.x;
        acc_alb += sx.albedo * bw.x; acc_ao += sx.ao * bw.x;
        acc_r   += sx.roughness * bw.x; acc_h += sx.height * bw.x;
        acc_n   += float3(tnx.xy + N.zy, N.x).zyx * bw.x;
    }
    if (bw.y > 0.0f) {
        PbrSample sy = pbr_sample_uv_grad(albedo_ao, nrm_rh, samp,
                                          float2(p.x * sgn.y, p.z),
                                          float2(dx.x * sgn.y, dx.z), float2(dy.x * sgn.y, dy.z), layer);
        float3 tny = pbr_scale_normal_ts(sy.normal_ts, normal_strength);
        tny.x *= sgn.y;
        acc_alb += sy.albedo * bw.y; acc_ao += sy.ao * bw.y;
        acc_r   += sy.roughness * bw.y; acc_h += sy.height * bw.y;
        acc_n   += float3(tny.xy + N.xz, N.y).xzy * bw.y;
    }
    if (bw.z > 0.0f) {
        PbrSample sz = pbr_sample_uv_grad(albedo_ao, nrm_rh, samp,
                                          float2(-p.x * sgn.z, p.y),
                                          float2(-dx.x * sgn.z, dx.y), float2(-dy.x * sgn.z, dy.y), layer);
        float3 tnz = pbr_scale_normal_ts(sz.normal_ts, normal_strength);
        tnz.x *= -sgn.z;
        acc_alb += sz.albedo * bw.z; acc_ao += sz.ao * bw.z;
        acc_r   += sz.roughness * bw.z; acc_h += sz.height * bw.z;
        acc_n   += float3(tnz.xy + N.xy, N.z) * bw.z;
    }

    PbrTriplanarSample out;
    out.albedo    = acc_alb;
    out.ao        = saturate(acc_ao);
    out.roughness = clamp(acc_r, kPbrMinRoughness, kPbrMaxRoughness);
    out.height    = saturate(acc_h);
    out.normal_ws = pbr_safe_normalize(acc_n, N);
    return out;
}

// Stochastic hex-tiling near (< 38 m) smoothly blending to fast 1-tap rotated macro over 28..38 m.
inline PbrSample bow_terrain_sample_layer(
    texture2d_array<float> albedo_ao,
    texture2d_array<float> nrm_rh,
    sampler                samp,
    float2                 xz,
    float2                 ddx_xz,
    float2                 ddy_xz,
    float                  scale,
    uint                   layer,
    float                  hex_w,
    float                  rot_strength = 1.0f
) {
    float2 uv = xz * scale;
    float2 dx = ddx_xz * scale;
    float2 dy = ddy_xz * scale;
    if (hex_w >= 0.99f) {
        return pbr_sample_hex_grad(albedo_ao, nrm_rh, samp, uv, dx, dy, layer, rot_strength, 0.65f, 1.0f);
    }
    const float mc = 0.7986355f;
    const float ms = 0.6018150f;
    const float far_ratio = 0.42f;
    float2 fuv = pbrs_rot2(uv * far_ratio, mc, ms) + float2(0.31f, 0.67f);
    float2 fdx = pbrs_rot2(dx * far_ratio, mc, ms);
    float2 fdy = pbrs_rot2(dy * far_ratio, mc, ms);
    PbrSample s_far = pbr_sample_uv_grad(albedo_ao, nrm_rh, kPbrAniso2, fuv, fdx, fdy, layer);
    s_far.normal_ts.xy = pbrs_rot2_inv(s_far.normal_ts.xy, mc, ms);
    if (hex_w <= 0.01f) {
        return s_far;
    }
    PbrSample s_hex = pbr_sample_hex_grad(albedo_ao, nrm_rh, samp, uv, dx, dy, layer, rot_strength, 0.65f, 1.0f);
    return pbr_mix_sample(s_far, s_hex, hex_w);
}

// Live editor PBR material override helpers (exact no-op when uv_scale <= 0 or identity).
inline float bow_mat_ov_uv_scale(BowMatOv ov) {
    return (ov.uv_scale > 0.0f) ? ov.uv_scale : 1.0f;
}

inline float bow_mat_ov_nrm(BowMatOv ov) {
    return (ov.uv_scale > 0.0f) ? ov.normal_str : 1.0f;
}

inline float bow_mat_ov_parallax(BowMatOv ov) {
    return (ov.uv_scale > 0.0f) ? max(ov.parallax_str, 0.0f) : 1.0f;
}

inline PbrSample bow_apply_mat_ov(PbrSample s, BowMatOv ov) {
    if (ov.uv_scale > 0.0f) {
        if (ov.tint_r != 1.0f || ov.tint_g != 1.0f || ov.tint_b != 1.0f) {
            s.albedo = saturate(s.albedo * max(float3(ov.tint_r, ov.tint_g, ov.tint_b), float3(0.0f)));
        }
        if (ov.normal_str != 1.0f) {
            s.normal_ts = pbr_scale_normal_ts(s.normal_ts, ov.normal_str);
        }
        if (ov.rough_bias != 0.0f) {
            s.roughness = clamp(s.roughness + ov.rough_bias, kPbrMinRoughness, kPbrMaxRoughness);
        }
        if (ov.ao_str != 1.0f) {
            s.ao = saturate(mix(1.0f, s.ao, ov.ao_str));
        }
    }
    return s;
}

inline PbrTriplanarSample bow_apply_mat_ov_tri(PbrTriplanarSample s, BowMatOv ov) {
    if (ov.uv_scale > 0.0f) {
        if (ov.tint_r != 1.0f || ov.tint_g != 1.0f || ov.tint_b != 1.0f) {
            s.albedo = saturate(s.albedo * max(float3(ov.tint_r, ov.tint_g, ov.tint_b), float3(0.0f)));
        }
        if (ov.rough_bias != 0.0f) {
            s.roughness = clamp(s.roughness + ov.rough_bias, kPbrMinRoughness, kPbrMaxRoughness);
        }
        if (ov.ao_str != 1.0f) {
            s.ao = saturate(mix(1.0f, s.ao, ov.ao_str));
        }
    }
    return s;
}

// Zero-cost debug view bridge (caller gates on kBowDebugViewMode != BOW_DBG_OFF).
inline float3 bow_pbr_debug_out(
    PbrSurface surf,
    float3     wp,
    float3     V,
    float3     sun_dir,
    float      shadow,
    float      contact_ao,
    float3     lit_no_albedo,
    uint       cluster_count,
    uint       lod = 0u
) {
    SurfaceData sd = surface_default();
    sd.albedo    = half3(surf.albedo);
    sd.normal_ws = half3(surf.normal_ws);
    sd.roughness = half(surf.roughness);
    sd.metallic  = half(surf.metallic);
    sd.ao        = half(surf.ao);

    LightContext lc = light_context_default();
    lc.pos_ws         = wp;
    lc.view_dir       = half3(V);
    lc.sun_dir        = half3(sun_dir);
    lc.sun_color      = half3(kSunColor);
    lc.shadow         = half(saturate(shadow));
    lc.contact_ao     = half(saturate(contact_ao));
    lc.lit_no_albedo  = half3(min(max(lit_no_albedo, float3(0.0f)), float3(64.0f)));
    lc.has_lit_result = true;
    lc.cluster_count  = cluster_count;
    lc.cluster_max    = 12u;
    lc.lod            = lod;
    lc.height_range   = float2(-2.0f, 52.0f);
    return bow_eval_debug_view(sd, lc, kBowDebugViewMode);
}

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
    if (d2 * (lt.inv_r * lt.inv_r) >= 1.0f) return float3(0.0f);
    float att = bow_karis_atten(d2, lt.inv_r, lt.src_radius);
    if (att <= 2e-4f) return float3(0.0f);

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

inline float3 bow_eval_clustered_lights_pbr(
    constant BowV3ShadeParams &v3,
    const device VfxProxyLight *lights,
    const device uint2 *clusters,
    float2 screen_uv,
    float view_z,
    float3 wp,
    float3 V,
    PbrSurface surf,
    float cap,
    thread uint &out_count
) {
    out_count = 0u;
    if (v3.vfx_on == 0u || v3.light_count == 0u) return float3(0.0f);
    uint count = min(v3.light_count, VFX_MAX_LIGHTS);

    float2 suv = clamp(screen_uv, float2(0.0f), float2(0.9999f));
    uint cx = min(uint(suv.x * float(VFX_CLUSTER_X)), VFX_CLUSTER_X - 1u);
    uint cy = min(uint(suv.y * float(VFX_CLUSTER_Y)), VFX_CLUSTER_Y - 1u);
    float zc = max(view_z, VFX_CLUSTER_Z_NEAR);
    float z_norm = log2(zc * (1.0f / VFX_CLUSTER_Z_NEAR)) * kClusterInvLog2Ratio;
    uint cz = min(uint(clamp(z_norm, 0.0f, 0.9999f) * float(VFX_CLUSTER_Z)), VFX_CLUSTER_Z - 1u);

    if (view_z > 90.0f) return float3(0.0f);
    uint2 mask = clusters[(cz * VFX_CLUSTER_Y + cy) * VFX_CLUSTER_X + cx];
    uint m0 = (count >= 32u) ? mask.x : (mask.x & ((1u << count) - 1u));
    uint m1 = (count <= 32u) ? 0u : ((count >= 64u) ? mask.y : (mask.y & ((1u << (count - 32u)) - 1u)));
    if ((m0 | m1) == 0u) return float3(0.0f);

    /* Hoist invariant surface terms once outside the light loop; fast Hammon GGX (zero sqrt). */
    float3 N        = surf.normal_ws;
    float  NdotV    = max(dot(N, V), 1e-3f);
    float  rough    = clamp(surf.roughness, kPbrMinRoughness, kPbrMaxRoughness);
    float  alpha    = max(rough * rough, 0.01f);
    float  a2       = alpha * alpha;
    float3 f0       = mix(float3(surf.f0_dielectric), surf.albedo, surf.metallic);
    float3 diff_col = surf.albedo * ((1.0f - surf.metallic) * 0.31830989f);
    bool   do_spec  = (view_z < 42.0f) && (rough < 0.72f || surf.metallic > 0.10f);
    float  sss_w    = surf.translucency * (1.0f - surf.metallic) * 0.22f;

    float3 sum = float3(0.0f);
    uint active = popcount(m0) + popcount(m1);

    for (uint word = 0u; word < 2u; ++word) {
        uint m = (word == 0u) ? m0 : m1;
        uint base = word * 32u;
        while (m != 0u) {
            uint idx = base + ctz(m);
            m &= (m - 1u);
            VfxProxyLight lt = lights[idx];
            float3 to_l = float3(lt.px, lt.py, lt.pz) - wp;
            float d2 = dot(to_l, to_l);
            float u2 = d2 * (lt.inv_r * lt.inv_r);
            if (u2 >= 1.0f) continue;
            float att = bow_karis_atten(d2, lt.inv_r, lt.src_radius);
            float3 rad = float3(lt.r, lt.g, lt.b) * (att * 2.85f);
            if (max(rad.r, max(rad.g, rad.b)) <= 2.5e-3f) continue;

            float3 L = to_l * rsqrt(max(d2, 1e-6f));
            float ndl_raw = dot(N, L);
            if (ndl_raw > 0.0f) {
                float3 c = diff_col;
                if (do_spec) {
                    float3 hv = V + L;
                    float3 H = hv * rsqrt(max(dot(hv, hv), 1e-6f));
                    float ndh = saturate(dot(N, H));
                    float d_den = ndh * ndh * (a2 - 1.0f) + 1.0f;
                    float D = a2 / max(M_PI_F * d_den * d_den, 1e-4f);
                    float vis = 0.5f / max(mix(2.0f * ndl_raw * NdotV, ndl_raw + NdotV, alpha), 0.04f);
                    c += f0 * min(D * vis, 4.0f);
                }
                sum += c * (rad * ndl_raw);
            } else if (sss_w > 0.005f) {
                float wrap = saturate((ndl_raw + 0.45f) * (1.0f / 1.45f));
                sum += diff_col * (rad * (wrap * sss_w));
            }
        }
    }
    out_count = active;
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
    float3 emit = float3(5.2f, 2.35f, 0.72f) * (ph * 0.95f);

    // 28-degree tilted magma-ember / blood-crimson eclipse accretion disk with dark-crusted veins.
    const float kTiltC = 0.8829476f;
    const float kTiltS = 0.4694716f;
    float2 ep = float2(p_ca.x, p_ca.y * kTiltC - p_ca.z * kTiltS);
    float d_disk = length(float2(ep.x, ep.y * 2.1f));
    float dk_x = (d_disk - r_ring * 0.62f) / max(r_ring * 0.30f, 0.25f);
    float disk_band = exp(-dk_x * dk_x) * void_mask;
    float ang = atan2(ep.y, ep.x);
    float swirl = 0.5f + 0.5f * sin(ang * 2.0f + orr.theta0 * 1.5f + time * 0.9f);
    float crust = 0.48f + 0.52f * (0.5f + 0.5f * sin(ang * 5.0f - d_disk * 1.4f - time * 1.2f));
    float3 disk_col = mix(float3(3.10f, 0.88f, 0.12f), float3(2.15f, 0.10f, 0.05f), swirl * 0.65f);
    emit += disk_col * (disk_band * 0.78f * crust);

    float halo = exp(-d / max(r_ring * 0.95f, 0.5f)) * void_mask;
    emit += float3(1.25f, 0.12f, 0.06f) * (halo * 0.42f);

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
    constant VfxOrreryState &orrery [[buffer(11)]],
    constant BowMood &mood [[buffer(12)]]
) {
    float3 rd = normalize(in.ray_dir);
    float3 sun_dir = bow_mood_sun_dir(fr, mood);
    float3 col = sky_v6_eval(rd, sun_dir, fr.cam_time.w, mood, true);

    // Soft atmospheric eclipse darkening veil behind the Helion Orrery (lifts in Radiant Dawn).
    if (v3.vfx_on != 0u) {
        float3 orr_c = bow_orrery_center(orrery);
        float3 to_o = orr_c - fr.cam_time.xyz;
        float t_ca = dot(to_o, rd);
        if (t_ca > 0.0f) {
            float d_perp = length(to_o - rd * t_ca);
            float r_scale = (orrery.core_scale > 0.05f) ? clamp(orrery.core_scale, 0.5f, 1.8f) : 1.0f;
            float r_veil = VFX_ORRERY_R_RING * 1.5f * r_scale;
            float u = 1.0f - smoothstep(r_veil * 0.12f, r_veil * 1.35f, d_perp);
            float dawn_w = wsv5_mood_valid(mood) ? saturate(mood.ambient_motes[3]) : 0.0f;
            float veil = u * u * (1.0f - 0.85f * dawn_w);
            float tier_f = clamp(float(orrery.tier_seed & 0xFu) * (1.0f / 3.0f), 0.0f, 1.0f);
            float min_t = mix(0.50f, 0.36f, tier_f);
            float3 tint = mix(float3(1.0f), float3(min_t * 1.04f, min_t * 0.82f, min_t * 0.78f), veil);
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
    constant BowMood &mood [[buffer(12)]],
    const device BowMatOv *mat_ov [[buffer(13)]],
    depth2d<float> shadow_tex [[texture(0)]],
    texture2d<float> contact_ao_tex [[texture(4)]],
    texture2d_array<float> pbr_albedo_ao [[texture(6)]],
    texture2d_array<float> pbr_nrm_rh [[texture(7)]],
    texture2d<float> detail_nrm [[texture(10)]],
    texture2d<float> brdf_lut [[texture(11)]],
    texturecube<float> sky_ibl [[texture(12)]],
    texture2d<float> splatOv0 [[texture(13)]],
    texture2d<float> splatOv1 [[texture(14)]],
    sampler shadow_samp [[sampler(0)]],
    sampler aniso_samp [[sampler(2)]],
    sampler clamp_samp [[sampler(3)]]
) {
    float3 geom_n = pbr_safe_normalize(in.wn, float3(0.0f, 1.0f, 0.0f));
    float3 sun_dir = bow_mood_sun_dir(fr, mood);
    float water_y = fr.sun_water.w;
    float2 xz = in.wp.xz;

    float3 to_cam = fr.cam_time.xyz - in.wp;
    float cam_dist = length(to_cam);
    float3 V = to_cam / max(cam_dist, 1e-4f);

    // Uniform-quad screen-space derivatives (safe for gated layer fetches below).
    float2 ddx_xz = dfdx(xz);
    float2 ddy_xz = dfdy(xz);
    float3 ddx_wp = dfdx(in.wp);
    float3 ddy_wp = dfdy(in.wp);

    // Smoothly transition stochastic hex-tiling (< 22 m) to fast 1-tap rotated macro over 14..22 m.
    float hex_w = 1.0f - smoothstep(14.0f, 22.0f, cam_dist);

    // Macro / medium / fine organic noise for biome masks & meadow color variation.
    float n_macro = fbm3(xz * 0.028f + float2(2.3f, -4.1f));
    float n_med   = vnoise2(xz * 0.16f - float2(9.1f, 3.7f));
    float n_fine  = vnoise2(xz * 0.85f + float2(1.7f, 5.3f));

    // Splat weights: grass, winding dirt path, damp/collar moss, shoreline sand, cliff rock, peak snow.
    float pm = clamp(in.path + (n_fine - 0.5f) * 0.24f * step(0.02f, in.path), 0.0f, 1.0f);
    float w_path = smoothstep(0.08f, 0.76f, pm);

    float slope = 1.0f - saturate(geom_n.y);
    float slope_rock = smoothstep(0.13f, 0.31f, slope + (n_med - 0.5f) * 0.09f);
    float high_rock  = smoothstep(20.0f, 35.0f, in.wp.y + (n_macro - 0.5f) * 7.0f) * 0.88f;
    float w_rock = saturate(max(slope_rock, high_rock));

    float shore_h = in.wp.y - water_y;
    float w_sand = 1.0f - smoothstep(0.14f, 0.96f, shore_h + (n_med - 0.5f) * 0.26f);

    float hollow_moss = smoothstep(0.50f, 0.80f, (1.0f - n_macro) * 0.62f + n_med * 0.38f) * 0.50f;
    float collar_moss = smoothstep(0.06f, 0.17f, slope) * (1.0f - smoothstep(0.24f, 0.42f, slope)) * 0.46f;
    float w_moss = saturate((hollow_moss + collar_moss) * (1.0f - w_path * 0.92f) * (1.0f - w_sand * 0.85f));

    float w_grass = max(1.0f - max(w_path, w_sand), 0.0f) * (1.0f - w_moss * 0.45f);

    // Optional editor-painted PBR splat override over [-220, +220] m (dummy 1x1 when unpainted).
    float sp_snow_w = 0.0f;
    float sp_snow_a = 0.0f;
    if (splatOv0.get_width() > 1u) {
        constexpr sampler kSplatSamp(coord::normalized, address::clamp_to_edge, filter::linear);
        float2 sp_uv = (xz + 220.0f) * (1.0f / 440.0f);
        float4 sp0 = splatOv0.sample(kSplatSamp, sp_uv); // R=grass, G=dirt, B=rock, A=moss
        float4 sp1 = splatOv1.sample(kSplatSamp, sp_uv); // R=sand,  G=snow, B=override_alpha, A=grass_kill/mask
        float sp_sum = sp0.r + sp0.g + sp0.b + sp0.a + sp1.r + sp1.g;
        if (sp_sum > 0.005f) {
            float sp_alpha = saturate((sp1.b > 0.0f) ? sp1.b : sp1.a);
            if (sp_alpha > 0.005f) {
                float inv_sum = 1.0f / sp_sum;
                w_grass   = mix(w_grass, sp0.r * inv_sum, sp_alpha);
                w_path    = mix(w_path,  sp0.g * inv_sum, sp_alpha);
                w_rock    = mix(w_rock,  sp0.b * inv_sum, sp_alpha);
                w_moss    = mix(w_moss,  sp0.a * inv_sum, sp_alpha);
                w_sand    = mix(w_sand,  sp1.r * inv_sum, sp_alpha);
                sp_snow_w = sp1.g * inv_sum;
                sp_snow_a = sp_alpha;
            }
        }
    }

    float4 splat4 = float4(w_grass, w_path, w_moss, w_sand);

    // Default neutral sample for skipped zero-weight layers.
    const PbrSample kEmpty = { float3(0.2f), 1.0f, float3(0.0f, 0.0f, 1.0f), 0.85f, 0.0f };
    PbrSample s_grass = kEmpty;
    PbrSample s_dirt  = kEmpty;
    PbrSample s_moss  = kEmpty;
    PbrSample s_sand  = kEmpty;

    // Branch-skip inactive PBR layers (<= 0.045) so flat meadow/path/cliff pixels fetch only 1-2 layers.
    splat4 = select(float4(0.0f), splat4, splat4 > float4(0.045f));
    float3 fol_tint = bow_mood_foliage_tint(mood);
    float  far_var  = mix(1.0f, 0.85f + 0.30f * (n_macro * 0.55f + n_fine * 0.45f), 1.0f - hex_w);

    if (w_rock < 0.95f) {
        if (splat4.x > 0.045f) {
            BowMatOv ov_g = mat_ov[PBR_MAT_MEADOW_GRASS];
            float g_hex = (splat4.x > 0.30f) ? (1.0f - smoothstep(9.0f, 15.0f, cam_dist)) : 0.0f;
            s_grass = bow_terrain_sample_layer(pbr_albedo_ao, pbr_nrm_rh, kPbrAniso2,
                                               xz, ddx_xz, ddy_xz, 0.34f * bow_mat_ov_uv_scale(ov_g),
                                               PBR_MAT_MEADOW_GRASS, g_hex, 1.0f);
            s_grass = bow_apply_mat_ov(s_grass, ov_g);
            // Ghost-of-Tsushima macro meadow variation: deep emerald hollows vs warm sunlit golden-sage.
            float3 emerald_tint = float3(0.74f, 0.98f, 0.82f);
            float3 sage_tint    = float3(1.16f, 1.06f, 0.78f);
            float3 gold_tint    = float3(1.34f, 1.08f, 0.62f);
            float3 m_tint = mix(emerald_tint, sage_tint, smoothstep(0.24f, 0.74f, n_macro));
            m_tint = mix(m_tint, gold_tint, smoothstep(0.56f, 0.88f, n_med) * 0.46f);
            s_grass.albedo = saturate(s_grass.albedo * m_tint * far_var * fol_tint);
        }
        if (splat4.y > 0.045f) {
            BowMatOv ov_d = mat_ov[PBR_MAT_DIRT_PATH];
            float d_hex = (splat4.y > 0.25f) ? hex_w : 0.0f;
            s_dirt = bow_terrain_sample_layer(pbr_albedo_ao, pbr_nrm_rh, aniso_samp,
                                              xz, ddx_xz, ddy_xz, 0.38f * bow_mat_ov_uv_scale(ov_d),
                                              PBR_MAT_DIRT_PATH, d_hex, 1.0f);
            s_dirt = bow_apply_mat_ov(s_dirt, ov_d);
            float3 dirt_tint = mix(float3(0.88f, 0.82f, 0.76f), float3(1.14f, 1.04f, 0.90f), n_med);
            s_dirt.albedo = saturate(s_dirt.albedo * dirt_tint * mix(1.0f, far_var, 0.6f));
            // Slightly smoother packed center of the trail.
            s_dirt.roughness = clamp(s_dirt.roughness - smoothstep(0.55f, 0.95f, in.path) * 0.08f,
                                     kPbrMinRoughness, kPbrMaxRoughness);
        }
        if (splat4.z > 0.045f) {
            BowMatOv ov_m = mat_ov[PBR_MAT_MOSS];
            float m_sc = 0.185f * bow_mat_ov_uv_scale(ov_m);
            s_moss = pbr_sample_uv_grad(pbr_albedo_ao, pbr_nrm_rh, kPbrLinSamp,
                                        xz * m_sc, ddx_xz * m_sc, ddy_xz * m_sc, PBR_MAT_MOSS);
            s_moss = bow_apply_mat_ov(s_moss, ov_m);
            s_moss.albedo = saturate(s_moss.albedo * mix(float3(0.86f, 0.96f, 0.82f), float3(1.10f, 1.06f, 0.84f), n_macro) * fol_tint);
        }
        if (splat4.w > 0.045f) {
            BowMatOv ov_s = mat_ov[PBR_MAT_POND_SAND];
            float sn_hex = (splat4.w > 0.30f) ? hex_w : 0.0f;
            s_sand = bow_terrain_sample_layer(pbr_albedo_ao, pbr_nrm_rh, aniso_samp,
                                              xz, ddx_xz, ddy_xz, 0.42f * bow_mat_ov_uv_scale(ov_s),
                                              PBR_MAT_POND_SAND, sn_hex, 1.0f);
            s_sand = bow_apply_mat_ov(s_sand, ov_s);
            s_sand.albedo = saturate(s_sand.albedo * mix(1.0f, far_var, 0.45f));
        }
    }

    float4 bw4 = float4(1.0f, 0.0f, 0.0f, 0.0f);
    PbrSample planar = pbr_height_blend4(s_grass, s_dirt, s_moss, s_sand, splat4, bw4, 0.20f);

    // Close-up micro-detail RNM normal (skipped beyond 12 m).
    if (cam_dist < 12.0f && w_rock < 0.95f) {
        float detail_w = 1.0f - smoothstep(5.0f, 12.0f, cam_dist);
        const float d_scale = 2.4f;
        float4 det = detail_nrm.sample(kPbrLinSamp, xz * d_scale,
                                       gradient2d(ddx_xz * d_scale, ddy_xz * d_scale));
        planar = pbr_apply_detail_sample(planar, det, 0.50f * detail_w, 0.18f * detail_w, 0.30f * detail_w);
    }

    float3x3 tbn = pbr_terrain_tbn(geom_n);
    float3 albedo    = planar.albedo;
    float  ao        = planar.ao;
    float  roughness = planar.roughness;
    float  surf_h    = planar.height;
    float3 n_ws      = pbr_apply_tbn(planar.normal_ts, tbn);

    // PBR_MAT_CLIFF_ROCK: 3-axis triplanar only when w_rock > 0.04 && N.y < 0.85, else fast 1-tap.
    float rock_t = 0.0f;
    if (w_rock > 0.025f) {
        BowMatOv ov_r = mat_ov[PBR_MAT_CLIFF_ROCK];
        const float rock_scale = 0.22f * bow_mat_ov_uv_scale(ov_r);
        const float rock_nrm   = 1.12f * bow_mat_ov_nrm(ov_r);
        PbrTriplanarSample sr;
        if (w_rock > 0.06f && geom_n.y < 0.82f && cam_dist < 50.0f) {
            sr = bow_sample_triplanar_grad(
                pbr_albedo_ao, pbr_nrm_rh, kPbrAniso2,
                in.wp, ddx_wp, ddy_wp, geom_n, rock_scale, PBR_MAT_CLIFF_ROCK, 4.5f, rock_nrm);
        } else {
            PbrSample s1 = pbr_sample_uv_grad(pbr_albedo_ao, pbr_nrm_rh, kPbrLinSamp,
                                              xz * rock_scale, ddx_xz * rock_scale, ddy_xz * rock_scale,
                                              PBR_MAT_CLIFF_ROCK);
            sr.albedo    = s1.albedo;
            sr.ao        = s1.ao;
            sr.roughness = s1.roughness;
            sr.height    = s1.height;
            sr.normal_ws = pbr_apply_tbn(pbr_scale_normal_ts(s1.normal_ts, rock_nrm), tbn);
        }
        sr = bow_apply_mat_ov_tri(sr, ov_r);
        // Subtle geological strata & cool-slate/warm-limestone macro variation.
        float strata = 0.5f + 0.5f * sin(in.wp.y * 0.52f + n_macro * 4.2f);
        float3 r_tint = mix(float3(0.80f, 0.84f, 0.94f), float3(1.14f, 1.07f, 0.98f),
                            strata * 0.55f + n_med * 0.45f);
        sr.albedo = saturate(sr.albedo * r_tint);

        if (w_rock >= 0.975f) {
            rock_t = 1.0f;
        } else {
            float4 rw = pbr_height_weights4(float4(1.0f - w_rock, w_rock, 0.0f, 0.0f),
                                            float4(surf_h, sr.height, 0.0f, 0.0f), 0.22f);
            rock_t = rw.y;
        }
        albedo    = mix(albedo, sr.albedo, rock_t);
        ao        = mix(ao, sr.ao, rock_t);
        roughness = mix(roughness, sr.roughness, rock_t);
        surf_h    = mix(surf_h, sr.height, rock_t);
        n_ws      = pbr_safe_normalize(mix(n_ws, sr.normal_ws, rock_t), geom_n);
    }

    // High alpine ridge snow (PBR_MAT_SNOW), height-blended onto exposed upward-facing peaks.
    float snow_t = 0.0f;
    float w_snow = pbr_ridge_snow_weight(surf_h, geom_n.y, in.wp.y + (n_macro - 0.5f) * 7.5f, 42.0f, 12.0f);
    if (sp_snow_a > 0.0f) {
        w_snow = mix(w_snow, sp_snow_w, sp_snow_a);
    }
    if (w_snow > 0.025f) {
        BowMatOv ov_sn = mat_ov[PBR_MAT_SNOW];
        const float sn_scale = 0.26f * bow_mat_ov_uv_scale(ov_sn);
        PbrSample s_snow = pbr_sample_uv_grad(pbr_albedo_ao, pbr_nrm_rh, kPbrLinSamp,
                                              xz * sn_scale, ddx_xz * sn_scale, ddy_xz * sn_scale, PBR_MAT_SNOW);
        s_snow = bow_apply_mat_ov(s_snow, ov_sn);
        if (sp_snow_a > 0.0f && w_snow >= 0.975f) {
            snow_t = 1.0f;
        } else {
            float4 sw = pbr_height_weights4(float4(1.0f - w_snow, w_snow, 0.0f, 0.0f),
                                            float4(surf_h, s_snow.height, 0.0f, 0.0f), 0.20f);
            snow_t = sw.y;
        }
        float3 sn_n = pbr_apply_tbn(s_snow.normal_ts, tbn);
        albedo    = mix(albedo, s_snow.albedo, snow_t);
        ao        = mix(ao, s_snow.ao, snow_t);
        roughness = mix(roughness, s_snow.roughness, snow_t);
        surf_h    = mix(surf_h, s_snow.height, snow_t);
        n_ws      = pbr_safe_normalize(mix(n_ws, sn_n, snow_t), geom_n);
    }

    // Subtle lush backlit wrap/SSS on sunlit meadow grass & moss.
    float grass_sss = saturate((bw4.x + bw4.z * 0.7f) * (1.0f - rock_t) * (1.0f - snow_t)) * 0.14f;
    PbrSurface surf = pbr_make_surface(albedo, n_ws, roughness, 0.0f, ao, 0.036f, grass_sss);

    // Shoreline wetness + BowMood rain/storm wetness (0 in Golden Hour).
    float2 wet = pbr_shore_wetness(in.wp.y, water_y, surf_h, 0.52f);
    float m_wet = bow_mood_wetness(mood);
    if (m_wet > 0.001f) {
        wet.x = max(wet.x, m_wet * 0.72f * (1.0f - snow_t));
        wet.y = max(wet.y, m_wet * smoothstep(0.55f, 0.22f, surf_h) * saturate(geom_n.y - 0.65f) * 0.85f);
    }
    surf = pbr_apply_wetness_surface(surf, geom_n, wet.x, wet.y);

    // Geometric specular AA (uniform quad control flow).
    surf.roughness = pbr_geometric_specular_aa(surf.normal_ws, surf.roughness);

    // Horde 512x512 ground contact AO over [-128, 128] m (R8Unorm: 1 = lit, 0 = occluded).
    float contact_ao = 1.0f;
    if (v3.horde_on != 0u) {
        float2 ao_uv = (xz + 128.0f) * (1.0f / 256.0f);
        if (ao_uv.x > 0.0f && ao_uv.x < 1.0f && ao_uv.y > 0.0f && ao_uv.y < 1.0f) {
            constexpr sampler kAoSamp(coord::normalized, address::clamp_to_edge, filter::linear);
            float ao_raw = contact_ao_tex.sample(kAoSamp, ao_uv).r;
            float2 edge = min(ao_uv, 1.0f - ao_uv);
            float ef = smoothstep(0.0f, 0.03f, min(edge.x, edge.y));
            contact_ao = mix(1.0f, ao_raw, ef);
        }
    }
    surf.ao = saturate(surf.ao * contact_ao);

    // 4-tap HW-bilinear PCF near (< 48 m), 1-tap fast PCF far + gentle Helion Orrery eclipse umbra.
    float sh = (cam_dist < 48.0f)
        ? sample_shadow(shadow_tex, shadow_samp, fr.light_view_proj, in.wp, geom_n, sun_dir)
        : sample_shadow_fast(shadow_tex, shadow_samp, fr.light_view_proj, in.wp, geom_n, sun_dir, 1.0f);
    float3 orr_c = (v3.vfx_on != 0u) ? bow_orrery_center(orrery)
                                     : float3(VFX_ORRERY_CX, VFX_ORRERY_CY, VFX_ORRERY_CZ);
    if (v3.vfx_on != 0u) {
        float r_scale = (orrery.core_scale > 0.05f) ? clamp(orrery.core_scale, 0.5f, 1.8f) : 1.0f;
        sh *= bow_orrery_umbra(in.wp, sun_dir, orr_c, r_scale);
    }
    float sh_eff = sh * mix(1.0f, contact_ao, 0.55f);

    // Cook-Torrance GGX + Burley diffuse + split-sum skyIbl/brdfLut + multi-bounce AO (BowMood-driven).
    float3 sun_rad  = bow_mood_sun_radiance(mood);
    float3 ibl_tint = bow_mood_ibl_tint(surf.normal_ws, mood);
    PbrLightResult dir = pbr_eval_direct_split(surf, V, sun_dir, sun_rad, true);
    PbrLightResult ibl = pbr_eval_ibl_split(surf, V, sky_ibl, brdf_lut, clamp_samp, clamp_samp, kIblIntensity);
    ibl.diffuse  *= ibl_tint;
    ibl.specular *= ibl_tint;
    ibl.sss      *= ibl_tint;
    float3 lit = (dir.diffuse + dir.specular) * sh_eff
               + dir.sss * mix(0.22f, 1.0f, sh_eff)
               + pbr_light_sum(ibl);

    // Clustered VFX proxy lights (Orrery core, arrows, blasts).
    uint cluster_cnt = 0u;
    if (v3.vfx_on != 0u && v3.light_count > 0u && cam_dist < 90.0f && fr.width > 0u && fr.height > 0u) {
        float2 suv = in.pos.xy / float2(float(fr.width), float(fr.height));
        float view_z = -(fr.view_mat * float4(in.wp, 1.0f)).z;
        lit += bow_eval_clustered_lights_pbr(v3, lights, clusters, suv, view_z,
                                             in.wp, V, surf, 3.2f, cluster_cnt);
    }

    if (kBowDebugViewMode != BOW_DBG_OFF) {
        float3 inv_a = 1.0f / max(surf.albedo, float3(0.04f));
        float3 lit_no_a = (dir.diffuse * sh_eff + ibl.diffuse) * inv_a + dir.specular * sh_eff + ibl.specular;
        uint lod_id = (cam_dist < 28.0f) ? 0u : ((cam_dist < 38.0f) ? 1u : 2u);
        return float4(bow_pbr_debug_out(surf, in.wp, V, sun_dir, sh, contact_ao, lit_no_a, cluster_cnt, lod_id), 0.0f);
    }

    // Subtle glowing expanding Orrery shockwave ground ring.
    if (fr.shock_str > 0.001f && fr.shock_r > 0.5f) {
        float d_sh = length(in.wp - orr_c);
        float band = 1.0f - saturate(fabs(d_sh - fr.shock_r) * (1.0f / 2.2f));
        float core_b = 1.0f - saturate(fabs(d_sh - fr.shock_r) * (1.0f / 0.75f));
        float s_str = clamp(fr.shock_str, 0.0f, 1.5f);
        float crust = 0.45f + 0.55f * smoothstep(0.22f, 0.78f, n_fine);
        float3 ring_col = mix(float3(1.95f, 0.12f, 0.05f), float3(3.40f, 1.15f, 0.18f), core_b);
        lit += ring_col * ((band * band * 0.46f + core_b * core_b * 0.90f) * s_str * crust);
    }

    lit = apply_fog_mood(lit, in.wp, fr.cam_time.xyz, sun_dir, mood);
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
    constant BowMood &mood [[buffer(12)]],
    depth2d<float> shadow_tex [[texture(0)]],
    sampler shadow_samp [[sampler(0)]]
) {
    float3 n = normalize(in.wn);
    float3 sun_dir = bow_mood_sun_dir(fr, mood);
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

    float3 sun_col = bow_mood_sun_color(mood);
    float3 amb = bow_mood_hemi_ambient(n, mood) * 0.85f * ao;
    float3 direct = sun_col * (diff * mix(0.08f, 1.0f, sh) + back * mix(0.25f, 1.0f, sh));
    float3 col = albedo * (amb + direct) + sun_col * (spec * sh + rim * mix(0.25f, 1.0f, sh));
    if (v3.vfx_on != 0u && v3.light_count > 0u && fr.width > 0u && fr.height > 0u) {
        float2 suv = in.pos.xy / float2(float(fr.width), float(fr.height));
        float view_z = -(fr.view_mat * float4(in.wp, 1.0f)).z;
        col += bow_eval_clustered_lights(v3, lights, clusters, suv, view_z,
                                         in.wp, n, v, albedo, spec_k, spec_pow, wrap_k, 3.0f);
    }
    col = apply_fog_mood(col, in.wp, fr.cam_time.xyz, sun_dir, mood);
    return float4(col, 0.0f);
}

// ---- Pass 1 & 2: v5 WorldMeshBankV5 Opaque Props & Alpha-Cutout Foliage Cards ----

inline float3 transform_wv5_pos(
    WorldVertV5 v,
    BowProp p,
    float time,
    bool is_foliage,
    thread float3 &out_n,
    thread float3 &out_t,
    thread float &out_bsign,
    float4 wind_p = float4(0.8412f, 0.5407f, 1.0f, 0.35f)
) {
    uint mat_id = v.meta & 0xFFu;
    float wind_w = float((v.meta >> 16u) & 0xFFu) * (1.0f / 255.0f);
    uint flags = (v.meta >> 24u) & 0xFFu;

    float cy = cos(p.yaw);
    float sy = sin(p.yaw);
    float3 lp = float3(v.px, v.py, v.pz) * p.scale;
    float3 wp = float3(lp.x * cy + lp.z * sy, lp.y, -lp.x * sy + lp.z * cy) + float3(p.x, p.y, p.z);

    if (wind_w > 0.002f) {
        // Shared low-frequency trunk/branch sway (BowMood wind; exact 1.0x in Golden Hour).
        float w_spd = wind_p.z;
        float w_amp = clamp(0.65f + wind_p.w, 0.45f, 2.2f);
        float wt    = time * w_spd;
        float phase = wt * 1.42f + p.x * 0.13f + p.z * 0.11f;
        float gust = (sin(phase) * 0.16f + sin(phase * 2.13f + 1.3f) * 0.055f) * w_amp;
        float sway_s = wind_w * p.scale * 0.85f;
        if (is_foliage && (mat_id == FOL_WILDFLOWER || mat_id == FOL_GRASS_REED)) {
            float wave = sin(p.x * 0.11f + p.z * 0.07f + wt * 1.95f)
                       + 0.42f * sin(p.x * 0.27f - p.z * 0.19f + wt * 3.1f);
            float bend = wave * 0.14f * wind_w * p.scale * w_amp;
            wp.x += bend * wind_p.x;
            wp.z += bend * wind_p.y;
            wp.y -= abs(bend) * 0.16f;
        } else {
            wp.x += gust * sway_s * (wind_p.x * (1.0f / 0.8412f));
            wp.z += gust * sway_s * wind_p.y;
        }
        if (is_foliage) {
            // Crisp high-frequency organic leaf/bough flutter.
            float fph = wt * 4.1f + wp.x * 1.65f + wp.y * 1.35f + wp.z * 1.85f;
            float3 fl = float3(
                sin(fph) * 0.042f + cos(fph * 1.73f) * 0.020f,
                sin(fph * 1.37f + 0.9f) * 0.028f,
                cos(fph * 1.19f + 2.1f) * 0.038f
            );
            wp += fl * (wind_w * clamp(p.scale, 0.5f, 1.8f) * w_amp);
        }
    }

    float3 ln = float3(v.nx, v.ny, v.nz);
    float3 lt = pbr_oct_decode_snorm16x2(v.tan_oct_sign);
    out_n = pbr_safe_normalize(float3(ln.x * cy + ln.z * sy, ln.y, -ln.x * sy + ln.z * cy), float3(0.0f, 1.0f, 0.0f));
    out_t = pbr_safe_normalize(float3(lt.x * cy + lt.z * sy, lt.y, -lt.x * sy + lt.z * cy), float3(1.0f, 0.0f, 0.0f));
    out_bsign = ((flags & WV5_FLAG_BITAN_NEG) != 0u) ? -1.0f : 1.0f;
    return wp;
}

vertex ShadowOut prop_v5_shadow_vs(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    constant BowFrame &fr [[buffer(0)]],
    const device WorldVertV5 *verts [[buffer(1)]],
    const device BowProp *props [[buffer(2)]]
) {
    BowProp p = props[iid];
    ShadowOut o;
    float4 lc = fr.light_view_proj * float4(p.x, p.y + 3.0f * p.scale, p.z, 1.0f);
    if (fabs(lc.x) > 1.25f || fabs(lc.y) > 1.25f) {
        o.pos = float4(0.0f, 0.0f, -2.0f, 1.0f);
        return o;
    }
    float3 wn, wt;
    float bsign;
    float3 wp = transform_wv5_pos(verts[vid], p, fr.cam_time.w, false, wn, wt, bsign);
    o.pos = fr.light_view_proj * float4(wp, 1.0f);
    return o;
}

struct PropV5Out {
    float4 pos [[position]];
    float3 wp;
    float3 wn;
    float4 wt_sign;
    float2 uv;
    float4 tint_ao;
    float  inst_tint;
    float  local_y;
    float  uv_scale;
    uint   meta_kind [[flat]]; // mat_id:8 | sub_kind:8 | prop_kind:8 | flags:8
};

vertex PropV5Out prop_v5_vs(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    constant BowFrame &fr [[buffer(0)]],
    const device WorldVertV5 *verts [[buffer(1)]],
    const device BowProp *props [[buffer(2)]],
    constant BowMood &mood [[buffer(12)]]
) {
    WorldVertV5 v = verts[vid];
    BowProp p = props[iid];
    float3 wn, wt;
    float bsign;
    float3 wp = transform_wv5_pos(v, p, fr.cam_time.w, false, wn, wt, bsign, bow_mood_wind(mood));

    PropV5Out o;
    o.pos       = fr.view_proj * float4(wp, 1.0f);
    o.wp        = wp;
    o.wn        = wn;
    o.wt_sign   = float4(wt, bsign);
    o.uv        = float2(v.u, v.v);
    o.tint_ao   = pbr_unpack_tint_ao(v.color_rgba8);
    o.inst_tint = p.tint;
    o.local_y   = v.py;
    o.uv_scale  = v.uv_scale;
    o.meta_kind = (v.meta & 0xFF00FFFFu) | ((p.kind & 0xFFu) << 16u);
    return o;
}

// Opaque v5 props: strictly ZERO discard_fragment() for full Apple TBDR HSR, hdr.a = 0.0f.
fragment float4 prop_v5_fs(
    PropV5Out in [[stage_in]],
    constant BowFrame &fr [[buffer(0)]],
    constant BowV3ShadeParams &v3 [[buffer(8)]],
    const device VfxProxyLight *lights [[buffer(9)]],
    const device uint2 *clusters [[buffer(10)]],
    constant BowMood &mood [[buffer(12)]],
    const device BowMatOv *mat_ov [[buffer(13)]],
    depth2d<float> shadow_tex [[texture(0)]],
    texture2d_array<float> pbr_albedo_ao [[texture(6)]],
    texture2d_array<float> pbr_nrm_rh [[texture(7)]],
    texture2d<float> detail_nrm [[texture(10)]],
    texture2d<float> brdf_lut [[texture(11)]],
    texturecube<float> sky_ibl [[texture(12)]],
    sampler shadow_samp [[sampler(0)]],
    sampler aniso_samp [[sampler(2)]],
    sampler clamp_samp [[sampler(3)]]
) {
    uint mat_id    = min(in.meta_kind & 0xFFu, PBR_MAT_COUNT - 1u);
    uint sub_kind  = (in.meta_kind >> 8u) & 0xFFu;
    uint prop_kind = (in.meta_kind >> 16u) & 0xFFu;
    uint flags     = (in.meta_kind >> 24u) & 0xFFu;

    float3 geom_n  = pbr_safe_normalize(in.wn, float3(0.0f, 1.0f, 0.0f));
    float3 sun_dir = bow_mood_sun_dir(fr, mood);
    float3 to_cam  = fr.cam_time.xyz - in.wp;
    float cam_dist = length(to_cam);
    float3 V       = to_cam / max(cam_dist, 1e-4f);

    // Uniform-quad derivatives before any distance/mask-dependent branches.
    float2 ddx_uv = dfdx(in.uv);
    float2 ddy_uv = dfdy(in.uv);
    float2 ddx_xz = dfdx(in.wp.xz);
    float2 ddy_xz = dfdy(in.wp.xz);

    float3 albedo    = float3(0.5f);
    float  ao        = 1.0f;
    float  roughness = 0.7f;
    float  surf_h    = 0.5f;
    float3 n_ws      = geom_n;

    BowMatOv ov = mat_ov[mat_id];
    bool use_tri = (prop_kind == PROP_BOULDER || prop_kind == PROP_STONE) && (sub_kind != WV5_SUB_RUNE_TRIM);
    if (use_tri) {
        // meta_kind is [[flat]], so this branch is uniform across each triangle quad.
        float tri_scale = ((prop_kind == PROP_BOULDER) ? 0.42f : 0.48f) * bow_mat_ov_uv_scale(ov);
        PbrTriplanarSample ts = pbr_sample_triplanar(
            pbr_albedo_ao, pbr_nrm_rh, aniso_samp,
            in.wp, geom_n, tri_scale, mat_id, 4.5f, 1.08f * bow_mat_ov_nrm(ov), false);
        ts = bow_apply_mat_ov_tri(ts, ov);
        float3 inst_var = (prop_kind == PROP_BOULDER)
            ? mix(float3(0.82f, 0.85f, 0.92f), float3(1.14f, 1.10f, 1.04f), saturate(in.inst_tint))
            : mix(float3(0.90f, 0.88f, 0.84f), float3(1.10f, 1.07f, 1.02f), saturate(in.inst_tint));
        albedo    = saturate(ts.albedo * inst_var);
        ao        = ts.ao;
        roughness = ts.roughness;
        surf_h    = ts.height;
        n_ws      = ts.normal_ws;

        if (cam_dist < 16.0f) {
            float detail_w = 1.0f - smoothstep(6.0f, 16.0f, cam_dist);
            const float ds = 2.6f;
            float4 det = detail_nrm.sample(aniso_samp, in.wp.xz * ds + in.wp.y * 1.1f,
                                           gradient2d(ddx_xz * ds, ddy_xz * ds));
            float3 dn = pbr_scale_normal_ts(pbr_unpack_normal_rg(det.rg), 0.35f * detail_w);
            float3x3 dtbn = pbr_build_tbn(n_ws, in.wt_sign.xyz, in.wt_sign.w);
            n_ws = pbr_apply_tbn(dn, dtbn);
            roughness = clamp(roughness + (det.b - 0.5f) * 0.32f * detail_w, kPbrMinRoughness, kPbrMaxRoughness);
            ao = saturate(ao * mix(1.0f, saturate(det.a), 0.25f * detail_w));
        }
    } else {
        float3x3 tbn = pbr_build_tbn(geom_n, in.wt_sign.xyz, in.wt_sign.w);
        float ov_uv = bow_mat_ov_uv_scale(ov);
        float2 uv = in.uv * ov_uv;
        float2 uv_dx = ddx_uv * ov_uv;
        float2 uv_dy = ddy_uv * ov_uv;

        // 1-step parallax bump offset on close ashlar stone (skipped beyond 14 m).
        float p_str = bow_mat_ov_parallax(ov);
        if (mat_id == PBR_MAT_ASHLAR_STONE && cam_dist < 14.0f && p_str > 0.0f) {
            float p_fade = 1.0f - smoothstep(7.0f, 14.0f, cam_dist);
            float3 v_ts = pbr_world_to_tangent(V, tbn);
            float h0 = pbr_nrm_rh.sample(aniso_samp, uv, mat_id, gradient2d(uv_dx, uv_dy)).a;
            uv = pbr_parallax_uv(uv, v_ts, h0, 0.026f * p_fade * p_str, 0.5f);
        }

        PbrSample s = pbr_sample_uv_grad(pbr_albedo_ao, pbr_nrm_rh, aniso_samp, uv, uv_dx, uv_dy, mat_id);
        s = bow_apply_mat_ov(s, ov);

        if (cam_dist < 16.0f) {
            float detail_w = 1.0f - smoothstep(6.0f, 16.0f, cam_dist);
            float d_str = (sub_kind == WV5_SUB_TARGET_FACE) ? 0.22f : 0.45f;
            const float ds = 4.2f;
            float4 det = detail_nrm.sample(aniso_samp, uv * ds, gradient2d(uv_dx * ds, uv_dy * ds));
            s = pbr_apply_detail_sample(s, det, d_str * detail_w, 0.16f * detail_w, 0.24f * detail_w);
        }

        // Real weathered painted braided-straw archery target front face.
        if (sub_kind == WV5_SUB_TARGET_FACE) {
            float2 centered = (in.uv - float2(0.5f)) * 2.0f;
            float r_uv = length(centered);
            float r = (r_uv > 1e-4f) ? r_uv : clamp(in.uv_scale, 0.0f, 1.0f);
            float wn = vnoise2(in.uv * 19.0f + float2(in.inst_tint * 7.0f, 3.1f));
            // Slight paint-bleed wobble along braided straw coils.
            float rw = r + (s.height - 0.5f) * 0.016f + (wn - 0.5f) * 0.008f;

            const float3 cream   = float3(0.84f, 0.78f, 0.64f);
            const float3 slate   = float3(0.10f, 0.18f, 0.28f);
            const float3 crimson = float3(0.68f, 0.095f, 0.072f);
            const float3 gold    = float3(0.94f, 0.65f, 0.09f);

            const float aa = 0.007f;
            float in_face = 1.0f - smoothstep(0.93f - aa, 0.93f + aa, rw);
            float3 paint = cream;
            paint = mix(paint, slate,   1.0f - smoothstep(0.74f - aa, 0.74f + aa, rw));
            paint = mix(paint, crimson, 1.0f - smoothstep(0.48f - aa, 0.48f + aa, rw));
            paint = mix(paint, gold,    1.0f - smoothstep(0.22f - aa, 0.22f + aa, rw));

            // Crisp dark scoring divider rings + subtle inner bullseye ring.
            float line = smoothstep(0.011f, 0.002f, abs(rw - 0.93f))
                       + smoothstep(0.011f, 0.002f, abs(rw - 0.74f))
                       + smoothstep(0.011f, 0.002f, abs(rw - 0.48f))
                       + smoothstep(0.011f, 0.002f, abs(rw - 0.22f))
                       + smoothstep(0.007f, 0.0015f, abs(rw - 0.105f)) * 0.55f;
            paint *= (1.0f - 0.48f * saturate(line));

            // Multiply paint over normalized braided-straw fiber brightness; let raw straw peek in crevices.
            float straw_luma = dot(s.albedo, float3(0.299f, 0.587f, 0.114f));
            float fiber_mod = clamp(straw_luma * 2.25f, 0.50f, 1.24f) * mix(0.72f, 1.05f, s.ao);
            float crevice_wear = smoothstep(0.18f, 0.46f, s.height) * smoothstep(0.28f, 0.68f, s.ao);
            float scuff = 1.0f - smoothstep(0.68f, 0.92f, wn) * (0.14f + 0.16f * (1.0f - smoothstep(0.0f, 0.35f, r)));
            float paint_cov = saturate(in_face * mix(0.42f, 0.94f, crevice_wear) * scuff);

            s.albedo = mix(s.albedo, saturate(paint * fiber_mod), paint_cov);
            s.roughness = clamp(mix(s.roughness, 0.66f, paint_cov * 0.42f), kPbrMinRoughness, kPbrMaxRoughness);
        } else if (mat_id == PBR_MAT_BARK_PINE || mat_id == PBR_MAT_BARK_BIRCH) {
            float3 b_var = mix(float3(0.86f, 0.84f, 0.82f), float3(1.12f, 1.08f, 1.02f), saturate(in.inst_tint));
            s.albedo = saturate(s.albedo * b_var);
        }

        albedo    = s.albedo;
        ao        = s.ao;
        roughness = s.roughness;
        surf_h    = s.height;
        n_ws      = pbr_apply_tbn(s.normal_ts, tbn);
    }

    // Apply vertex sRGB->linear tint & baked linear AO.
    albedo = saturate(albedo * in.tint_ao.rgb);
    ao     = saturate(ao * in.tint_ao.a);

    // Upward-normal + crevice PBR_MAT_MOSS height-blend on boulders, standing stones & arch tops.
    if ((prop_kind == PROP_BOULDER || prop_kind == PROP_STONE || prop_kind == PROP_ARCH) &&
        (mat_id == PBR_MAT_CLIFF_ROCK || mat_id == PBR_MAT_ASHLAR_STONE)) {
        float mn = vnoise2(in.wp.xz * 0.65f + float2(in.wp.y * 0.42f, -in.wp.y * 0.30f));
        float moss_amt = (prop_kind == PROP_BOULDER) ? 0.88f : ((prop_kind == PROP_STONE) ? 0.60f : 0.56f);
        float n_up = geom_n.y + (mn - 0.5f) * 0.26f;
        float mw = pbr_crevice_moss_weight(surf_h, ao, n_up, moss_amt);
        mw = max(mw, smoothstep(0.62f, 0.88f, n_up) * moss_amt * 0.82f);
        if (mw > 0.025f) {
            BowMatOv ov_m = mat_ov[PBR_MAT_MOSS];
            const float ms = 0.52f * bow_mat_ov_uv_scale(ov_m);
            PbrSample sm = pbr_sample_uv_grad(pbr_albedo_ao, pbr_nrm_rh, kPbrLinSamp,
                                              in.wp.xz * ms, ddx_xz * ms, ddy_xz * ms, PBR_MAT_MOSS);
            sm = bow_apply_mat_ov(sm, ov_m);
            float4 mbw = pbr_height_weights4(float4(1.0f - mw, mw, 0.0f, 0.0f),
                                             float4(surf_h, sm.height, 0.0f, 0.0f), 0.20f);
            float mt = mbw.y;
            float3 mn_ws = pbr_apply_tbn(sm.normal_ts, pbr_terrain_tbn(geom_n));
            albedo    = mix(albedo, sm.albedo * bow_mood_foliage_tint(mood), mt);
            ao        = mix(ao, sm.ao, mt);
            roughness = mix(roughness, sm.roughness, mt);
            surf_h    = mix(surf_h, sm.height, mt);
            n_ws      = pbr_safe_normalize(mix(n_ws, mn_ws, mt), geom_n);
        }
    }

    // Subtle ground-contact weathering AO near prop base.
    ao *= mix(0.78f, 1.0f, smoothstep(0.0f, 1.15f, in.local_y));

    float metallic = (mat_id == PBR_MAT_FORGED_METAL) ? 0.88f : 0.0f;
    if (sub_kind == WV5_SUB_RUNE_TRIM) {
        metallic  = 0.90f;
        roughness = clamp(roughness * 0.76f, 0.18f, 0.52f);
        albedo    = saturate(albedo * float3(1.18f, 1.04f, 0.78f));
    }

    float3 emissive = float3(0.0f);
    if ((flags & WV5_FLAG_EMISSIVE) != 0u) {
        float pulse = 0.78f + 0.22f * sin(fr.cam_time.w * 2.1f + in.wp.y * 0.95f + in.wp.x * 0.35f);
        float vein = 0.68f + 0.32f * vnoise2(in.wp.xz * 4.2f + float2(in.wp.y * 3.1f, 0.0f));
        float tier_boost = 1.0f + float(min(fr.orrery_tier, 3u)) * 0.22f;
        float3 rune_col = mix(float3(2.25f, 1.28f, 0.26f), float3(3.10f, 2.40f, 1.15f), smoothstep(0.72f, 0.98f, vein));
        emissive = rune_col * (pulse * vein * tier_boost * 0.68f * bow_mood_vfx_gain(mood));
    }

    PbrSurface surf = pbr_make_surface(albedo, n_ws, roughness, metallic, ao, 0.04f, 0.0f);

    // Shoreline + BowMood rain wetness on boulders/props.
    float2 wet = pbr_shore_wetness(in.wp.y, fr.sun_water.w, surf_h, 0.45f);
    wet.x = max(wet.x, bow_mood_wetness(mood) * 0.68f);
    surf = pbr_apply_wetness_surface(surf, geom_n, wet.x, wet.y);
    surf.roughness = pbr_geometric_specular_aa(surf.normal_ws, surf.roughness);

    float sh = (cam_dist < 42.0f)
        ? sample_shadow(shadow_tex, shadow_samp, fr.light_view_proj, in.wp, geom_n, sun_dir)
        : sample_shadow_fast(shadow_tex, shadow_samp, fr.light_view_proj, in.wp, geom_n, sun_dir, 1.0f);
    if (v3.vfx_on != 0u) {
        sh *= bow_orrery_umbra(in.wp, sun_dir, float3(VFX_ORRERY_CX, VFX_ORRERY_CY, VFX_ORRERY_CZ), 1.0f);
    }

    float3 ibl_tint = bow_mood_ibl_tint(surf.normal_ws, mood);
    PbrLightResult dir = pbr_eval_direct_split(surf, V, sun_dir, bow_mood_sun_radiance(mood), true);
    PbrLightResult ibl = pbr_eval_ibl_split(surf, V, sky_ibl, brdf_lut, clamp_samp, clamp_samp, kIblIntensity);
    ibl.diffuse  *= ibl_tint;
    ibl.specular *= ibl_tint;
    float3 col = (dir.diffuse + dir.specular) * sh + pbr_light_sum(ibl) + emissive;

    uint cluster_cnt = 0u;
    if (v3.vfx_on != 0u && v3.light_count > 0u && cam_dist < 90.0f && fr.width > 0u && fr.height > 0u) {
        float2 suv = in.pos.xy / float2(float(fr.width), float(fr.height));
        float view_z = -(fr.view_mat * float4(in.wp, 1.0f)).z;
        col += bow_eval_clustered_lights_pbr(v3, lights, clusters, suv, view_z,
                                             in.wp, V, surf, 3.2f, cluster_cnt);
    }

    if (kBowDebugViewMode != BOW_DBG_OFF) {
        float3 inv_a = 1.0f / max(surf.albedo, float3(0.04f));
        float3 lit_no_a = (dir.diffuse * sh + ibl.diffuse) * inv_a + dir.specular * sh + ibl.specular;
        return float4(bow_pbr_debug_out(surf, in.wp, V, sun_dir, sh, 1.0f, lit_no_a, cluster_cnt, 0u), 0.0f);
    }

    col = apply_fog_mood(col, in.wp, fr.cam_time.xyz, sun_dir, mood);
    return float4(col, 0.0f);
}

// ---- v5 Alpha-Cutout Foliage Cards (trees + wildflower/reed scatter tufts) ----

struct FolShadowOut {
    float4 pos [[position]];
    float2 uv;
    uint   layer [[flat]];
};

constexpr sampler kFolLinSamp(
    coord::normalized,
    address::repeat,
    filter::linear,
    mip_filter::linear
);

vertex FolShadowOut foliage_v5_shadow_vs(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    constant BowFrame &fr [[buffer(0)]],
    const device WorldVertV5 *verts [[buffer(1)]],
    const device BowProp *props [[buffer(2)]]
) {
    BowProp p = props[iid];
    FolShadowOut o;
    float3 dp = float3(p.x, p.y, p.z) - fr.cam_time.xyz;
    float4 lc = fr.light_view_proj * float4(p.x, p.y + 4.0f * p.scale, p.z, 1.0f);
    if (dot(dp, dp) > (55.0f * 55.0f) || fabs(lc.x) > 1.20f || fabs(lc.y) > 1.20f) {
        o.pos   = float4(0.0f, 0.0f, -2.0f, 1.0f);
        o.uv    = float2(0.0f);
        o.layer = 0u;
        return o;
    }
    WorldVertV5 v = verts[vid];
    float3 wn, wt;
    float bsign;
    float3 wp = transform_wv5_pos(v, p, fr.cam_time.w, true, wn, wt, bsign);
    o.pos   = fr.light_view_proj * float4(wp, 1.0f);
    o.uv    = float2(v.u, v.v);
    o.layer = min(v.meta & 0xFFu, FOL_CARD_COUNT - 1u);
    return o;
}

fragment void foliage_v5_shadow_fs(
    FolShadowOut in [[stage_in]],
    texture2d_array<float> fol_albedo_a [[texture(8)]],
    sampler aniso_samp [[sampler(2)]]
) {
    (void)aniso_samp;
    float a = fol_albedo_a.sample(kFolLinSamp, in.uv, in.layer, bias(-0.20f)).a;
    float cov_boost = (in.layer == FOL_PINE_BOUGH) ? 0.48f : 0.20f;
    float alpha_cut = (in.layer == FOL_PINE_BOUGH) ? 0.24f : 0.42f;
    a = pbr_foliage_alpha_coverage(a, in.uv, 512.0f, cov_boost);
    if (a < alpha_cut) discard_fragment();
}

struct FolV5Out {
    float4 pos [[position]];
    float3 wp;
    float3 wn;
    float4 wt_sign;
    float3 canopy_n;
    float2 uv;
    float4 tint_ao;
    float  inst_tint;
    uint   meta [[flat]];
};

vertex FolV5Out foliage_v5_vs(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    constant BowFrame &fr [[buffer(0)]],
    const device WorldVertV5 *verts [[buffer(1)]],
    const device BowProp *props [[buffer(2)]],
    constant BowMood &mood [[buffer(12)]]
) {
    WorldVertV5 v = verts[vid];
    BowProp p = props[iid];
    uint layer = min(v.meta & 0xFFu, FOL_CARD_COUNT - 1u);
    bool is_scatter = (layer == FOL_WILDFLOWER || layer == FOL_GRASS_REED);

    // Distance-fade/cull wildflowers & reeds (> 46 m) + conservative frustum cull for all foliage.
    if (is_scatter) {
        float3 dp = float3(p.x, p.y, p.z) - fr.cam_time.xyz;
        float d2 = dot(dp, dp);
        if (d2 > (42.0f * 42.0f)) {
            FolV5Out oc = {};
            oc.pos = float4(0.0f, 0.0f, -2.0f, 1.0f);
            return oc;
        }
        float r = 1.6f * max(p.scale, 0.5f);
        float4 cc = fr.view_proj * float4(p.x, p.y + 0.5f * p.scale, p.z, 1.0f);
        if (cc.w < -r || fabs(cc.x) > cc.w + r * 1.5f || fabs(cc.y) > cc.w + r * 1.5f) {
            FolV5Out oc = {};
            oc.pos = float4(0.0f, 0.0f, -2.0f, 1.0f);
            return oc;
        }
        if (d2 > (30.0f * 30.0f)) {
            p.scale *= 1.0f - smoothstep(30.0f, 42.0f, sqrt(d2));
        }
    } else {
        float r = 7.5f * max(p.scale, 0.6f);
        float4 cc = fr.view_proj * float4(p.x, p.y + 4.5f * p.scale, p.z, 1.0f);
        if (cc.w < -r || fabs(cc.x) > cc.w + r * 1.5f || fabs(cc.y) > cc.w + r * 1.5f) {
            FolV5Out oc = {};
            oc.pos = float4(0.0f, 0.0f, -2.0f, 1.0f);
            return oc;
        }
    }

    float3 wn, wt;
    float bsign;
    float3 wp = transform_wv5_pos(v, p, fr.cam_time.w, true, wn, wt, bsign, bow_mood_wind(mood));

    // Smooth upward-spherical canopy normal so crossed cards shade as lush 3D volume.
    float3 cn_l;
    if (layer == FOL_PINE_BOUGH || layer == FOL_AUTUMN_CLUSTER) {
        float cy0 = (layer == FOL_PINE_BOUGH) ? 3.2f : 4.2f;
        cn_l = pbr_safe_normalize(float3(v.px, (v.py - cy0) * 0.65f + 1.35f, v.pz), float3(0.0f, 1.0f, 0.0f));
    } else {
        cn_l = pbr_safe_normalize(float3(v.px * 0.35f, 1.0f, v.pz * 0.35f), float3(0.0f, 1.0f, 0.0f));
    }
    float cy = cos(p.yaw);
    float sy = sin(p.yaw);
    float3 cn_w = float3(cn_l.x * cy + cn_l.z * sy, cn_l.y, -cn_l.x * sy + cn_l.z * cy);

    FolV5Out o;
    o.pos       = fr.view_proj * float4(wp, 1.0f);
    o.wp        = wp;
    o.wn        = wn;
    o.wt_sign   = float4(wt, bsign);
    o.canopy_n  = cn_w;
    o.uv        = float2(v.u, v.v);
    o.tint_ao   = pbr_unpack_tint_ao(v.color_rgba8);
    o.inst_tint = p.tint;
    o.meta      = v.meta;
    return o;
}

// Alpha-cutout (alphaToCoverageEnabled = NO) returning hdr.a = 0.0f strictly (never viewmodel +1.0f).
fragment float4 foliage_v5_fs(
    FolV5Out in [[stage_in]],
    bool is_front [[front_facing]],
    constant BowFrame &fr [[buffer(0)]],
    constant BowV3ShadeParams &v3 [[buffer(8)]],
    const device VfxProxyLight *lights [[buffer(9)]],
    const device uint2 *clusters [[buffer(10)]],
    constant BowMood &mood [[buffer(12)]],
    depth2d<float> shadow_tex [[texture(0)]],
    texture2d_array<float> fol_albedo_a [[texture(8)]],
    texture2d_array<float> fol_nrm_rt [[texture(9)]],
    texture2d<float> brdf_lut [[texture(11)]],
    texturecube<float> sky_ibl [[texture(12)]],
    sampler shadow_samp [[sampler(0)]],
    sampler aniso_samp [[sampler(2)]],
    sampler clamp_samp [[sampler(3)]]
) {
    uint layer    = min(in.meta & 0xFFu, FOL_CARD_COUNT - 1u);
    uint sub_kind = (in.meta >> 8u) & 0xFFu;

    // Sample folAlbedoA FIRST + compute explicit UV grads in uniform quad flow, then discard
    // BEFORE fetching folNrmRt, shadow map, IBL, or clustered lights!
    (void)aniso_samp;
    float2 ddx_uv = dfdx(in.uv);
    float2 ddy_uv = dfdy(in.uv);
    float4 aa = fol_albedo_a.sample(kFolLinSamp, in.uv, layer, bias(-0.35f));
    float cov_boost = (layer == FOL_PINE_BOUGH) ? 0.48f : 0.24f;
    float alpha_cut = (layer == FOL_PINE_BOUGH) ? 0.24f : 0.40f;
    float rho2 = max(dot(ddx_uv, ddx_uv), dot(ddy_uv, ddy_uv)) * (512.0f * 512.0f);
    float mip  = max(0.5f * log2(max(rho2, 1.0f)), 0.0f);
    float alpha = saturate(saturate(aa.a) * (1.0f + mip * cov_boost));
    if (alpha < alpha_cut) discard_fragment();

    float3 to_cam = fr.cam_time.xyz - in.wp;
    float  cam_d2 = dot(to_cam, to_cam);
    float3 V      = to_cam * rsqrt(max(cam_d2, 1e-6f));
    bool   is_tree = (layer == FOL_PINE_BOUGH || layer == FOL_AUTUMN_CLUSTER);
    float  nrm_max_d2 = is_tree ? (42.0f * 42.0f) : (20.0f * 20.0f);

    PbrFoliageSample fs;
    fs.albedo = max(aa.rgb, float3(0.0f));
    fs.alpha  = saturate(aa.a);
    if (cam_d2 < nrm_max_d2) {
        // 2^-0.35 ~= 0.784584 matches bias(-0.35f) safely after discard_fragment().
        float4 nr = fol_nrm_rt.sample(kFolLinSamp, in.uv, layer, gradient2d(ddx_uv * 0.784584f, ddy_uv * 0.784584f));
        fs.normal_ts    = pbr_unpack_normal_rg(nr.rg);
        fs.roughness    = clamp(nr.b, kPbrMinRoughness, kPbrMaxRoughness);
        fs.translucency = saturate(nr.a);
    } else {
        fs.normal_ts    = float3(0.0f, 0.0f, 1.0f);
        fs.roughness    = 0.72f;
        fs.translucency = 0.48f;
    }

    float3 sun_dir = bow_mood_sun_dir(fr, mood);

    // Two-sided card normal blended with smooth spherical canopy normal for painterly 3D volume.
    float face_s = is_front ? 1.0f : -1.0f;
    float3 card_n = pbr_safe_normalize(in.wn, float3(0.0f, 1.0f, 0.0f)) * face_s;
    float3x3 tbn = pbr_build_tbn(card_n, in.wt_sign.xyz, in.wt_sign.w * face_s);
    float3 leaf_n = pbr_apply_tbn(pbr_scale_normal_ts(fs.normal_ts, 0.65f), tbn);
    float3 sph_n  = pbr_safe_normalize(in.canopy_n, float3(0.0f, 1.0f, 0.0f));
    float sph_w   = (layer == FOL_PINE_BOUGH || layer == FOL_AUTUMN_CLUSTER) ? 0.62f : 0.72f;
    float3 n_ws   = pbr_safe_normalize(mix(leaf_n, sph_n, sph_w), sph_n);

    // Rich per-instance botanical tint shift.
    float t = saturate(in.inst_tint);
    float3 tint_shift = float3(1.0f);
    if (layer == FOL_AUTUMN_CLUSTER) {
        // Crimson -> burnt-orange -> honey-amber -> golden-yellow.
        float3 c0 = float3(1.18f, 0.44f, 0.36f);
        float3 c1 = float3(1.24f, 0.74f, 0.38f);
        float3 c2 = float3(1.20f, 0.98f, 0.52f);
        float3 c3 = float3(1.28f, 1.20f, 0.62f);
        float x = t * 3.0f;
        tint_shift = (x < 1.0f) ? mix(c0, c1, x)
                   : ((x < 2.0f) ? mix(c1, c2, x - 1.0f) : mix(c2, c3, x - 2.0f));
    } else if (layer == FOL_PINE_BOUGH) {
        // Grim dark-pine -> deep-forest -> weathered warm sage.
        float3 c0 = float3(0.66f, 0.82f, 0.68f);
        float3 c1 = float3(0.88f, 1.00f, 0.82f);
        float3 c2 = float3(1.16f, 1.10f, 0.78f);
        tint_shift = (t < 0.5f) ? mix(c0, c1, t * 2.0f) : mix(c1, c2, (t - 0.5f) * 2.0f);
    } else if (layer == FOL_WILDFLOWER) {
        tint_shift = mix(float3(1.06f, 0.86f, 0.78f), float3(1.16f, 1.04f, 0.80f), t);
    } else {
        tint_shift = mix(float3(0.86f, 1.04f, 0.84f), float3(1.24f, 1.08f, 0.72f), t);
    }

    float3 albedo = fs.albedo * tint_shift * in.tint_ao.rgb * bow_mood_foliage_tint(mood);
    if (sub_kind == WV5_SUB_CANOPY_TIP) {
        albedo *= float3(1.15f, 1.12f, 1.02f);
    }
    albedo = saturate(albedo);

    // Keep bent spherical-canopy normal slightly front-facing to V so grazing GGX cannot spike white.
    float ndv_raw = dot(n_ws, V);
    if (ndv_raw < 0.16f) {
        n_ws = pbr_safe_normalize(n_ws + V * (0.16f - ndv_raw), V);
    }

    float ao = clamp(in.tint_ao.a, 0.32f, 1.0f);
    float sss_gain = (layer == FOL_AUTUMN_CLUSTER) ? 0.92f
                   : ((layer == FOL_PINE_BOUGH)    ? 0.42f
                   : ((layer == FOL_WILDFLOWER)    ? 0.36f : 0.50f));
    float translucency = clamp(fs.translucency * sss_gain, 0.10f, 0.85f);
    float rough = clamp(fs.roughness + 0.18f, 0.62f, 0.95f);

    PbrSurface surf = pbr_make_surface(albedo, n_ws, rough, 0.0f, ao, 0.014f, translucency);

    // Fast HW-bilinear 1-tap PCF shadow with generous bias against card self-shadow acne.
    float sh = sample_shadow_fast(shadow_tex, shadow_samp, fr.light_view_proj, in.wp, sph_n, sun_dir, 1.25f);
    if (v3.vfx_on != 0u) {
        sh *= bow_orrery_umbra(in.wp, sun_dir, float3(VFX_ORRERY_CX, VFX_ORRERY_CY, VFX_ORRERY_CZ), 1.0f);
    }

    (void)brdf_lut;
    PbrLightResult dir = pbr_eval_direct_split(surf, V, sun_dir, bow_mood_sun_radiance(mood), false);
    float3 irr = sky_ibl.sample(clamp_samp, surf.normal_ws, level(kPbrSkyIblMaxMip)).rgb;
    float3 mao = gtao_multibounce(surf.ao, surf.albedo);
    float3 sss_c = mix(surf.albedo, surf.albedo * float3(1.25f, 1.12f, 0.65f), 0.35f);
    float3 ibl_sum = irr * (surf.albedo * 0.99f + sss_c * (surf.translucency * 0.14f) + float3(0.018f)) * (mao * 1.02f);
    float3 ibl_tint = bow_mood_ibl_tint(surf.normal_ws, mood);
    float3 col = (dir.diffuse + dir.specular) * sh
               + dir.sss * mix(0.22f, 1.0f, sh)
               + ibl_sum * ibl_tint;
    col = bow_soft_cap(col, 2.35f);

    if (v3.vfx_on != 0u && v3.light_count > 0u && cam_d2 < (36.0f * 36.0f) && fr.width > 0u && fr.height > 0u) {
        float2 suv = in.pos.xy / float2(float(fr.width), float(fr.height));
        float view_z = -(fr.view_mat * float4(in.wp, 1.0f)).z;
        uint dummy_cnt = 0u;
        col += bow_eval_clustered_lights_pbr(v3, lights, clusters, suv, view_z,
                                             in.wp, V, surf, 2.8f, dummy_cnt);
    }

    col = apply_fog_mood(col, in.wp, fr.cam_time.xyz, sun_dir, mood);
    return float4(col, 0.0f);
}

// ---- Pass 2: Ancient Limestone & Timber Archer Platforms (v4/v5 PBR) ----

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
    constant BowMood &mood [[buffer(12)]],
    const device BowMatOv *mat_ov [[buffer(13)]],
    depth2d<float> shadow_tex [[texture(0)]],
    texture2d_array<float> pbr_albedo_ao [[texture(6)]],
    texture2d_array<float> pbr_nrm_rh [[texture(7)]],
    texture2d<float> detail_nrm [[texture(10)]],
    texture2d<float> brdf_lut [[texture(11)]],
    texturecube<float> sky_ibl [[texture(12)]],
    sampler shadow_samp [[sampler(0)]],
    sampler aniso_samp [[sampler(2)]],
    sampler clamp_samp [[sampler(3)]]
) {
    float3 geom_n  = pbr_safe_normalize(in.wn, float3(0.0f, 1.0f, 0.0f));
    float3 sun_dir = bow_mood_sun_dir(fr, mood);
    float3 to_cam  = fr.cam_time.xyz - in.wp;
    float cam_dist = length(to_cam);
    float3 V       = to_cam / max(cam_dist, 1e-4f);
    float time     = fr.cam_time.w;

    // Uniform-quad derivatives for gated detail/moss/parallax/triplanar fetches.
    float2 ddx_xz = dfdx(in.wp.xz);
    float2 ddy_xz = dfdy(in.wp.xz);
    float3 ddx_wp = dfdx(in.wp);
    float3 ddy_wp = dfdy(in.wp);

    float n_macro = vnoise2(in.wp.xz * 0.42f + float2(in.wp.y * 0.35f, -in.wp.y * 0.24f));
    float detail_w = 1.0f - smoothstep(6.0f, 16.0f, cam_dist);

    float3 albedo    = float3(0.42f, 0.38f, 0.32f);
    float3 emissive  = float3(0.0f);
    float3 n_ws      = geom_n;
    float  roughness = 0.72f;
    float  metallic  = 0.0f;
    float  surf_h    = 0.5f;
    float  baked_ao  = clamp(in.ao, 0.25f, 1.0f);
    float  ao        = baked_ao;

    if (in.mat == 0u) {
        // Weathered ancient limestone masonry (dominant-axis fast-path triplanar, ~15% softer normal).
        BowMatOv ov_a = mat_ov[PBR_MAT_ASHLAR_STONE];
        PbrTriplanarSample ts = pbr_sample_triplanar(
            pbr_albedo_ao, pbr_nrm_rh, aniso_samp,
            in.wp, geom_n, 0.38f * bow_mat_ov_uv_scale(ov_a), PBR_MAT_ASHLAR_STONE,
            5.0f, 0.92f * bow_mat_ov_nrm(ov_a), false);
        ts = bow_apply_mat_ov_tri(ts, ov_a);
        float3 tone = mix(float3(0.86f, 0.84f, 0.80f), float3(1.14f, 1.10f, 1.02f), n_macro);
        // Subtle warm-ivory/gold readability cue on jump-step cap edges (ao == 1.0).
        float step_rim = smoothstep(0.985f, 1.0f, in.ao);
        albedo = mix(saturate(ts.albedo * tone), float3(0.68f, 0.60f, 0.44f), step_rim * 0.42f);
        roughness = ts.roughness;
        surf_h    = ts.height;
        ao        = saturate(baked_ao * ts.ao);
        n_ws      = ts.normal_ws;

        // Damp base darkening where platform piers meet the terrain (low baked AO / low elevation).
        float damp = (1.0f - smoothstep(0.32f, 0.72f, baked_ao)) * 0.55f;
        albedo *= mix(1.0f, 0.68f, damp);
        roughness = clamp(mix(roughness, roughness * 0.72f, damp), kPbrMinRoughness, kPbrMaxRoughness);

        // Upward & crevice PBR_MAT_MOSS height-blend.
        float n_up = geom_n.y + (n_macro - 0.5f) * 0.28f;
        float mw = pbr_crevice_moss_weight(surf_h, ts.ao, n_up, 0.44f);
        mw = max(mw, smoothstep(0.62f, 0.90f, n_up) * 0.50f) * (1.0f - step_rim * 0.75f);
        if (mw > 0.025f) {
            BowMatOv ov_m = mat_ov[PBR_MAT_MOSS];
            const float ms = 0.50f * bow_mat_ov_uv_scale(ov_m);
            PbrSample sm = pbr_sample_uv_grad(pbr_albedo_ao, pbr_nrm_rh, kPbrLinSamp,
                                              in.wp.xz * ms, ddx_xz * ms, ddy_xz * ms, PBR_MAT_MOSS);
            sm = bow_apply_mat_ov(sm, ov_m);
            float4 mbw = pbr_height_weights4(float4(1.0f - mw, mw, 0.0f, 0.0f),
                                             float4(surf_h, sm.height, 0.0f, 0.0f), 0.20f);
            float mt = mbw.y;
            float3 mn_ws = pbr_apply_tbn(sm.normal_ts, pbr_terrain_tbn(geom_n));
            float3 moss_col = sm.albedo * float3(0.76f, 0.66f, 0.56f);
            albedo    = mix(albedo, moss_col, mt);
            ao        = mix(ao, baked_ao * sm.ao, mt);
            roughness = mix(roughness, sm.roughness, mt);
            surf_h    = mix(surf_h, sm.height, mt);
            n_ws      = pbr_safe_normalize(mix(n_ws, mn_ws, mt), geom_n);
        }
    } else if (in.mat == 1u) {
        // Darkened/chiseled ashlar trim & forged-iron brazier hardware.
        BowMatOv ov_a  = mat_ov[PBR_MAT_ASHLAR_STONE];
        BowMatOv ov_fm = mat_ov[PBR_MAT_FORGED_METAL];
        PbrTriplanarSample ts = pbr_sample_triplanar(
            pbr_albedo_ao, pbr_nrm_rh, aniso_samp,
            in.wp, geom_n, 0.52f * bow_mat_ov_uv_scale(ov_a), PBR_MAT_ASHLAR_STONE,
            5.0f, 0.85f * bow_mat_ov_nrm(ov_a), false);
        ts = bow_apply_mat_ov_tri(ts, ov_a);
        PbrTriplanarSample tm = pbr_sample_triplanar(
            pbr_albedo_ao, pbr_nrm_rh, kPbrAniso2,
            in.wp, geom_n, 0.65f * bow_mat_ov_uv_scale(ov_fm), PBR_MAT_FORGED_METAL,
            5.0f, 0.85f * bow_mat_ov_nrm(ov_fm), false);
        tm = bow_apply_mat_ov_tri(tm, ov_fm);
        float metal_w = mix(0.32f, 0.58f, smoothstep(0.45f, 0.82f, ts.height));
        float3 dark_stone = ts.albedo * float3(0.42f, 0.43f, 0.48f);
        albedo    = saturate(mix(dark_stone, tm.albedo * float3(0.76f, 0.74f, 0.72f), metal_w));
        roughness = clamp(mix(ts.roughness * 0.82f, tm.roughness * 0.90f, metal_w), 0.24f, 0.86f);
        metallic  = mix(0.08f, 0.72f, metal_w);
        ao        = saturate(baked_ao * mix(ts.ao, tm.ao, metal_w));
        surf_h    = mix(ts.height, tm.height, metal_w);
        n_ws      = pbr_safe_normalize(mix(ts.normal_ws, tm.normal_ws, metal_w), geom_n);
    } else if (in.mat == 2u) {
        // Walkable deck flagstone: 1-step parallax bump + mossy joints + subtle foot-worn sheen.
        BowMatOv ov_f = mat_ov[PBR_MAT_FLAGSTONE];
        const float fs_scale = 0.44f * bow_mat_ov_uv_scale(ov_f);
        if (abs(geom_n.y) > 0.70f) {
            float3x3 tbn = pbr_terrain_tbn(geom_n);
            float2 uv = in.wp.xz * fs_scale;
            float2 dx = ddx_xz * fs_scale;
            float2 dy = ddy_xz * fs_scale;
            float p_str = bow_mat_ov_parallax(ov_f);
            if (cam_dist < 14.0f && p_str > 0.0f) {
                float p_fade = 1.0f - smoothstep(7.0f, 14.0f, cam_dist);
                float3 v_ts = pbr_world_to_tangent(V, tbn);
                float h0 = pbr_nrm_rh.sample(aniso_samp, uv, PBR_MAT_FLAGSTONE, gradient2d(dx, dy)).a;
                uv = pbr_parallax_uv(uv, v_ts, h0, 0.028f * p_fade * p_str, 0.5f);
            }
            PbrSample sf = pbr_sample_uv_grad(pbr_albedo_ao, pbr_nrm_rh, aniso_samp, uv, dx, dy, PBR_MAT_FLAGSTONE);
            sf = bow_apply_mat_ov(sf, ov_f);
            sf.normal_ts = pbr_scale_normal_ts(sf.normal_ts, 0.85f);
            // Subtle foot-worn polish on raised flagstone slab centers.
            float worn = smoothstep(0.52f, 0.84f, sf.height) * smoothstep(0.25f, 0.75f, n_macro);
            sf.roughness = clamp(sf.roughness - worn * 0.18f, 0.28f, kPbrMaxRoughness);
            sf.albedo    = saturate(sf.albedo * mix(float3(0.92f, 0.90f, 0.86f), float3(1.10f, 1.06f, 0.98f), worn));

            if (detail_w > 0.01f) {
                const float ds = 2.6f;
                float4 det = detail_nrm.sample(aniso_samp, in.wp.xz * ds, gradient2d(ddx_xz * ds, ddy_xz * ds));
                sf = pbr_apply_detail_sample(sf, det, 0.42f * detail_w, 0.16f * detail_w, 0.24f * detail_w);
            }

            // Moss nestled in recessed flagstone mortar joints.
            float joint_moss = pbr_crevice_moss_weight(sf.height, sf.ao, geom_n.y, 0.78f);
            float patch_moss = smoothstep(0.56f, 0.86f, n_macro) * (1.0f - smoothstep(0.35f, 0.72f, sf.height)) * 0.55f;
            float mw = saturate(max(joint_moss, patch_moss));
            if (mw > 0.025f) {
                BowMatOv ov_m = mat_ov[PBR_MAT_MOSS];
                const float ms = 0.56f * bow_mat_ov_uv_scale(ov_m);
                PbrSample sm = pbr_sample_uv_grad(pbr_albedo_ao, pbr_nrm_rh, aniso_samp,
                                                  in.wp.xz * ms, ddx_xz * ms, ddy_xz * ms, PBR_MAT_MOSS);
                sm = bow_apply_mat_ov(sm, ov_m);
                sf = pbr_mix_sample(sf, sm, mw * 0.78f);
            }
            albedo    = sf.albedo;
            roughness = sf.roughness;
            ao        = saturate(baked_ao * sf.ao);
            surf_h    = sf.height;
            n_ws      = pbr_apply_tbn(sf.normal_ts, tbn);
        } else {
            PbrTriplanarSample ts = bow_sample_triplanar_grad(
                pbr_albedo_ao, pbr_nrm_rh, aniso_samp,
                in.wp, ddx_wp, ddy_wp, geom_n, fs_scale, PBR_MAT_FLAGSTONE,
                5.0f, 0.89f * bow_mat_ov_nrm(ov_f));
            ts = bow_apply_mat_ov_tri(ts, ov_f);
            albedo    = ts.albedo;
            roughness = ts.roughness;
            ao        = saturate(baked_ao * ts.ao);
            surf_h    = ts.height;
            n_ws      = ts.normal_ws;
        }
    } else if (in.mat == 3u) {
        // Warm weathered cedar/oak timber planks & beams (PBR_MAT_TIMBER_WOOD).
        BowMatOv ov_w = mat_ov[PBR_MAT_TIMBER_WOOD];
        PbrTriplanarSample tw = pbr_sample_triplanar(
            pbr_albedo_ao, pbr_nrm_rh, aniso_samp,
            in.wp, geom_n, 0.52f * bow_mat_ov_uv_scale(ov_w), PBR_MAT_TIMBER_WOOD,
            5.5f, 1.05f * bow_mat_ov_nrm(ov_w), false);
        tw = bow_apply_mat_ov_tri(tw, ov_w);
        float3 w_tint = mix(float3(0.86f, 0.82f, 0.78f), float3(1.14f, 1.06f, 0.94f), n_macro);
        albedo    = saturate(tw.albedo * w_tint);
        roughness = tw.roughness;
        ao        = saturate(baked_ao * tw.ao);
        surf_h    = tw.height;
        n_ws      = tw.normal_ws;
    } else if (in.mat == 4u) {
        // Blazing animated ember brazier glow over dark charred coals.
        float e0 = vnoise2(in.wp.xz * 7.5f + float2(time * 0.95f, -time * 0.65f));
        float e1 = vnoise2(in.wp.xz * 15.0f + float2(-time * 1.45f, time * 1.15f));
        float flicker = 0.84f + 0.18f * sin(time * 6.3f + in.wp.x * 2.1f + in.wp.z * 1.7f)
                              + 0.10f * sin(time * 13.7f - in.wp.x * 3.4f);
        float heat = clamp(e0 * 0.52f + e1 * 0.30f + (in.ao - 0.70f) * 1.35f, 0.12f, 1.0f);
        float crack = smoothstep(0.32f, 0.82f, heat);
        albedo    = float3(0.05f, 0.03f, 0.025f);
        roughness = 0.90f;
        float3 c_lo = float3(2.8f, 0.22f, 0.03f);
        float3 c_hi = float3(9.8f, 3.40f, 0.48f);
        float br_gain = (wsv5_mood_valid(mood) && mood.world_fx[3] > 0.01f)
            ? clamp(mood.world_fx[3], 0.4f, 4.0f) : 1.0f;
        emissive  = mix(c_lo, c_hi, crack) * (flicker * (0.38f + 0.82f * heat) * br_gain);
    } else {
        // Inlaid ancient jump-pad rune ring: pale sunlight-ivory & warm antique amber-gold (no cyan).
        float gold_w = 1.0f - smoothstep(0.68f, 0.88f, in.ao);
        float phase = time * 2.8f - (in.wp.x * 0.25f + in.wp.z * 0.25f) + gold_w * 1.6f;
        float pulse = 0.78f + 0.28f * sin(phase);
        float grain = vnoise2(in.wp.xz * 6.4f + float2(time * 0.55f, -time * 0.35f));
        float shimmer = 0.62f + 0.48f * smoothstep(0.18f, 0.85f, grain);
        float3 ivory_col = float3(4.10f, 3.35f, 1.75f);
        float3 amber_col = float3(3.55f, 1.80f, 0.26f);
        albedo    = mix(float3(0.46f, 0.38f, 0.22f), float3(0.32f, 0.20f, 0.07f), gold_w);
        metallic  = 0.84f;
        roughness = 0.30f;
        ao        = 1.0f;
        emissive  = mix(ivory_col, amber_col, gold_w) * (pulse * shimmer * bow_mood_vfx_gain(mood));
    }

    PbrSurface surf = pbr_make_surface(albedo, n_ws, roughness, metallic, ao, 0.04f, 0.0f);
    if (in.mat <= 3u) {
        float2 wet = pbr_shore_wetness(in.wp.y, fr.sun_water.w, surf_h, 0.48f);
        float m_wet = bow_mood_wetness(mood);
        if (m_wet > 0.001f) {
            wet.x = max(wet.x, m_wet * 0.72f);
            wet.y = max(wet.y, m_wet * smoothstep(0.55f, 0.25f, surf_h) * saturate(geom_n.y - 0.70f) * 0.9f);
        }
        surf = pbr_apply_wetness_surface(surf, geom_n, wet.x, wet.y);
    }
    surf.roughness = pbr_geometric_specular_aa(surf.normal_ws, surf.roughness);

    float sh = (cam_dist < 42.0f)
        ? sample_shadow(shadow_tex, shadow_samp, fr.light_view_proj, in.wp, geom_n, sun_dir)
        : sample_shadow_fast(shadow_tex, shadow_samp, fr.light_view_proj, in.wp, geom_n, sun_dir, 1.0f);
    if (v3.vfx_on != 0u) {
        sh *= bow_orrery_umbra(in.wp, sun_dir, float3(VFX_ORRERY_CX, VFX_ORRERY_CY, VFX_ORRERY_CZ), 1.0f);
    }

    float3 ibl_tint = bow_mood_ibl_tint(surf.normal_ws, mood);
    PbrLightResult dir = pbr_eval_direct_split(surf, V, sun_dir, bow_mood_sun_radiance(mood), true);
    PbrLightResult ibl = pbr_eval_ibl_split(surf, V, sky_ibl, brdf_lut, clamp_samp, clamp_samp, kIblIntensity);
    ibl.diffuse  *= ibl_tint;
    ibl.specular *= ibl_tint;
    float3 col = (dir.diffuse + dir.specular) * sh + pbr_light_sum(ibl) + emissive;

    uint cluster_cnt = 0u;
    if (v3.vfx_on != 0u && v3.light_count > 0u && cam_dist < 90.0f && fr.width > 0u && fr.height > 0u) {
        float2 suv = in.pos.xy / float2(float(fr.width), float(fr.height));
        float view_z = -(fr.view_mat * float4(in.wp, 1.0f)).z;
        col += bow_eval_clustered_lights_pbr(v3, lights, clusters, suv, view_z,
                                             in.wp, V, surf, 3.2f, cluster_cnt);
    }

    if (kBowDebugViewMode != BOW_DBG_OFF) {
        float3 inv_a = 1.0f / max(surf.albedo, float3(0.04f));
        float3 lit_no_a = (dir.diffuse * sh + ibl.diffuse) * inv_a + dir.specular * sh + ibl.specular;
        return float4(bow_pbr_debug_out(surf, in.wp, V, sun_dir, sh, 1.0f, lit_no_a, cluster_cnt, 0u), 0.0f);
    }

    col = apply_fog_mood(col, in.wp, fr.cam_time.xyz, sun_dir, mood);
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
    const device uint2 *clusters [[buffer(10)]],
    constant BowMood &mood [[buffer(12)]]
) {
    GrassInst g = insts[iid];
    float3 to_g = float3(g.x, g.y, g.z) - fr.cam_time.xyz;
    float g_d2 = dot(to_g, to_g);
    if (g_d2 > (68.0f * 68.0f)) {
        GrassOut oc = {};
        oc.pos = float4(0.0f, 0.0f, -2.0f, 1.0f);
        return oc;
    }
    float4 gc = fr.view_proj * float4(g.x, g.y + g.height * 0.5f, g.z, 1.0f);
    if (gc.w < -1.0f || fabs(gc.x) > gc.w + 1.5f || fabs(gc.y) > gc.w + 1.5f) {
        GrassOut oc = {};
        oc.pos = float4(0.0f, 0.0f, -2.0f, 1.0f);
        return oc;
    }
    if (g_d2 > (52.0f * 52.0f)) {
        g.height *= 1.0f - smoothstep(52.0f, 68.0f, sqrt(g_d2));
    }
    // vid 0,1 -> base; 2,3 -> mid; 4 -> tip
    float t = (vid < 2u) ? 0.0f : ((vid < 4u) ? 0.52f : 1.0f);
    float side = (vid == 4u) ? 0.0f : ((vid & 1u) == 0u ? -1.0f : 1.0f);
    float half_w = g.width * 0.5f * (1.0f - t * 0.82f);

    float cy = cos(g.yaw);
    float sy = sin(g.yaw);
    float2 right = float2(cy, sy);
    float2 fwd = float2(-sy, cy);

    // Traveling BowMood wind waves across the meadow (exact 1.0x in Golden Hour).
    float4 wind_p = bow_mood_wind(mood);
    float  w_amp  = clamp(0.65f + wind_p.w, 0.45f, 2.25f);
    float  time   = fr.cam_time.w * wind_p.z;
    float  wave   = sin(g.x * 0.11f + g.z * 0.07f + time * 1.95f)
                  + 0.45f * sin(g.x * 0.27f - g.z * 0.19f + time * 3.1f);
    float  bend   = (g.lean + wave * 0.24f * w_amp) * (t * t) * g.height;
    float2 wind_dir = wind_p.xy;
    float  swirl  = wsv5_mood_valid(mood) ? saturate(mood.foliage_tint_swirl[3]) : 0.0f;
    if (swirl > 0.01f) {
        float2 to_o = float2(VFX_ORRERY_CX - g.x, VFX_ORRERY_CZ - g.z);
        float  ol   = length(to_o);
        if (ol > 1e-2f) {
            float2 d_o = to_o / ol;
            float2 tang = float2(-d_o.y, d_o.x);
            wind_dir = normalize(mix(wind_dir, normalize(d_o * 0.55f + tang * 0.83f), swirl * 0.65f));
        }
    }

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
    if (v3.vfx_on != 0u && v3.light_count > 0u && g_d2 < (45.0f * 45.0f) && cp.w > 1e-3f) {
        float2 ndc = cp.xy / cp.w;
        if (fabs(ndc.x) <= 1.05f && fabs(ndc.y) <= 1.05f) {
        float2 suv = float2(ndc.x * 0.5f + 0.5f, 0.5f - ndc.y * 0.5f);
        float view_z = -(fr.view_mat * float4(wp, 1.0f)).z;
        vfx_irr = bow_eval_clustered_lights(v3, lights, clusters, suv, view_z,
                                            wp, float3(0.0f, 1.0f, 0.0f), float3(0.0f, 1.0f, 0.0f),
                                            float3(1.0f), 0.0f, 1.0f, 0.45f, 3.0f);
        }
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
    constant BowMood &mood [[buffer(12)]],
    depth2d<float> shadow_tex [[texture(0)]],
    sampler shadow_samp [[sampler(0)]]
) {
    float3 sun_dir = bow_mood_sun_dir(fr, mood);
    float3 v = normalize(fr.cam_time.xyz - in.wp);
    float3 n = float3(0.0f, 1.0f, 0.0f);
    // Fast 1-tap HW bilinear PCF shadow on grass blades.
    float sh = sample_shadow_fast(shadow_tex, shadow_samp, fr.light_view_proj, in.wp, n, sun_dir, 1.0f);

    float3 root_col = float3(0.042f, 0.10f, 0.032f);
    float3 tip_a = float3(0.17f, 0.29f, 0.065f);
    float3 tip_b = float3(0.39f, 0.30f, 0.072f);
    float3 tip_col = mix(tip_a, tip_b, in.tint);
    float3 albedo = mix(root_col, tip_col, pow(in.t, 0.85f)) * bow_mood_foliage_tint(mood);

    float ao = mix(0.48f, 1.08f, in.t);
    float back = pow(clamp(dot(v, -sun_dir), 0.0f, 1.0f), 2.8f) * 0.65f * in.t;
    float3 amb = bow_mood_hemi_ambient(n, mood) * 0.92f * ao;
    float3 direct = bow_mood_sun_color(mood) * (0.48f + back) * mix(0.22f, 1.0f, sh);
    float3 col = albedo * (amb + direct + in.vfx_irr * mix(0.45f, 1.0f, in.t));
    col = apply_fog_mood(col, in.wp, fr.cam_time.xyz, sun_dir, mood);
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

fragment float4 water_fs(
    WaterOut in [[stage_in]],
    constant BowFrame &fr [[buffer(0)]],
    constant BowV3ShadeParams &v3 [[buffer(8)]],
    const device VfxProxyLight *lights [[buffer(9)]],
    constant VfxOrreryState &orrery [[buffer(11)]],
    constant BowMood &mood [[buffer(12)]],
    depth2d<float> shadow_tex [[texture(0)]],
    texture2d<float> ripple_tex [[texture(5)]],
    texture2d_array<float> pbr_albedo_ao [[texture(6)]],
    texturecube<float> sky_ibl [[texture(12)]],
    sampler shadow_samp [[sampler(0)]],
    sampler aniso_samp [[sampler(2)]],
    sampler clamp_samp [[sampler(3)]]
) {
    if (in.depth <= -0.02f) discard_fragment();
    float depth = max(in.depth, 0.0f);
    float t = fr.cam_time.w;
    float2 p = in.wp.xz;

    // Sample 256x256 damped pond ripple wavefield ([-32,10] x [-28,14] m).
    float2 ripple_grad = float2(0.0f);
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
            ripple_grad = clamp(float2(rR - rL, rU - rD) * 0.85f, float2(-0.65f), float2(0.65f));
        }
    }

    float3 sun_dir = bow_mood_sun_dir(fr, mood);
    float3 sun_col = bow_mood_sun_color(mood);
    float3 v = pbr_safe_normalize(fr.cam_time.xyz - in.wp, float3(0.0f, 1.0f, 0.0f));

    float sh = sample_shadow_fast(shadow_tex, shadow_samp, fr.light_view_proj,
                                  in.wp, float3(0.0f, 1.0f, 0.0f), sun_dir, 0.9f);
    if (v3.vfx_on != 0u) {
        float3 orr_c = bow_orrery_center(orrery);
        float r_scale = (orrery.core_scale > 0.05f) ? clamp(orrery.core_scale, 0.5f, 1.8f) : 1.0f;
        sh *= bow_orrery_umbra(in.wp, sun_dir, orr_c, r_scale);
    }

    // AAA v6 Mirror Tarn pond water (exact v5 in Golden Hour + subtle starry night-sky reflection when mood < 4).
    WaterV5Result wr = water_v6_shade_textured(
        in.wp, fr.cam_time.xyz, sun_dir, sun_col, depth, t, sh, ripple_grad,
        pbr_albedo_ao, aniso_samp, sky_ibl, clamp_samp,
        mood, 0.42f, PBR_MAT_POND_SAND);

    float3 col = wr.color;
    float3 n   = wr.normal;

    // Analytic Helion Orrery reflection (void core + photon ring + tilted accretion halo).
    if (v3.vfx_on != 0u) {
        float3 with_orr = eval_orrery_refl(col, in.wp, wr.refl_dir, orrery, t);
        col = mix(col, with_orr, wr.fresnel * (1.0f - wr.foam * 0.78f));
    }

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
        col += bow_soft_cap(vfx_spec, 4.5f) * (1.0f - wr.foam * 0.5f);
    }

    col = apply_fog_mood(col, in.wp, fr.cam_time.xyz, sun_dir, mood);
    return float4(col, wr.alpha);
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
    constant BowMood &mood [[buffer(12)]],
    depth2d<float> shadow_tex [[texture(0)]],
    sampler shadow_samp [[sampler(0)]]
) {
    float3 n = normalize(in.wn);
    float3 sun_dir = bow_mood_sun_dir(fr, mood);
    float3 sun_col = bow_mood_sun_color(mood);
    float3 v = normalize(fr.cam_time.xyz - in.wp);
    float sh = sample_shadow_fast(shadow_tex, shadow_samp, fr.light_view_proj, in.wp, n, sun_dir, 1.0f);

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
    float3 amb = bow_mood_hemi_ambient(n, mood) * 0.95f;
    float3 col = albedo * (amb + sun_col * (ndl * mix(0.25f, 1.0f, sh) + 0.10f)) + sun_col * spec * sh;
    col = apply_fog_mood(col, in.wp, fr.cam_time.xyz, sun_dir, mood);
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
        // Water splash: sunlit misty ivory-grey droplets.
        life = 0.42f + r2 * 0.42f;
        spd = 2.2f + r3 * 5.5f;
        dir = normalize(dir + float3(0.0f, 0.55f, 0.0f));
        drag = 2.0f;
        grav = 12.0f;
        sz = 48.0f + r2 * 40.0f;
        col = mix(float3(1.15f, 1.08f, 0.96f), float3(2.25f, 2.08f, 1.80f), r3);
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
    float3 local_pos;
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
            dead.local_pos = float3(0.0f);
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
    o.local_pos = float3(v.px, v.py, v.pz);
    o.uv = float2(v.u, v.v);
    o.mat = v.mat;
    return o;
}

fragment float4 viewmodel_fs(
    VmOut in [[stage_in]],
    constant BowFrame &fr [[buffer(0)]],
    constant BowV3ShadeParams &v3 [[buffer(8)]],
    const device VfxProxyLight *lights [[buffer(9)]],
    const device uint2 *clusters [[buffer(10)]],
    constant BowMood &mood [[buffer(12)]],
    texture2d_array<float> pbr_albedo_ao [[texture(6)]],
    texture2d_array<float> pbr_nrm_rh [[texture(7)]],
    texture2d<float> detail_nrm [[texture(10)]],
    texture2d<float> brdf_lut [[texture(11)]],
    texturecube<float> sky_ibl [[texture(12)]],
    sampler aniso_samp [[sampler(2)]],
    sampler clamp_samp [[sampler(3)]]
) {
    // Transform view-space bow point/normal/view into world space via transpose(R) for true IBL.
    float3x3 inv_r = transpose(float3x3(fr.view_mat[0].xyz, fr.view_mat[1].xyz, fr.view_mat[2].xyz));
    float3 wp = fr.cam_time.xyz + inv_r * in.vp;
    float3 geom_n = pbr_safe_normalize(inv_r * in.vn, float3(0.0f, 1.0f, 0.0f));
    float3 V = pbr_safe_normalize(inv_r * (-in.vp), float3(0.0f, 0.0f, 1.0f));
    float3 sun_dir = bow_mood_sun_dir(fr, mood);

    float draw = fr.bow_state.x;
    float charge = (draw > 0.05f) ? smoothstep(0.05f, 0.95f, draw) : 0.0f;
    bool perf_on = ((fr.flags & FLAG_PERFECT_DRAW) != 0u) || (fr.perfect_draw > 0.5f);
    float perf_pulse = 0.5f + 0.5f * sin(fr.cam_time.w * 26.0f);
    float perf = perf_on ? (0.35f + 1.15f * perf_pulse) : 0.0f;
    float3 elem_col = bow_arrow_kind_color(fr.arrow_kind);
    float shimmer = 0.88f + 0.12f * sin(fr.cam_time.w * 9.5f + in.local_pos.z * 18.0f);

    float3 albedo    = float3(0.25f, 0.12f, 0.05f);
    float3 n_ws      = geom_n;
    float  roughness = 0.45f;
    float  metallic  = 0.0f;
    float  ao        = 1.0f;
    float  sss       = 0.0f;
    float3 emissive  = float3(0.0f);

    if (in.mat == 10u) {
        // Laminated warm oiled-walnut recurve limbs (PBR_MAT_TIMBER_WOOD, grain along Y).
        float2 uv = float2(in.uv.x * 0.42f + in.local_pos.x * 3.5f, in.local_pos.y * 2.6f);
        PbrSample s = pbr_sample_uv(pbr_albedo_ao, pbr_nrm_rh, aniso_samp, uv, PBR_MAT_TIMBER_WOOD);
        s = pbr_apply_detail(s, detail_nrm, aniso_samp, uv * 4.5f, 0.28f, 0.10f, 0.18f);
        // Subtle darker walnut belly/back lamination contrast.
        float lam = 0.80f + 0.28f * smoothstep(-0.008f, 0.008f, abs(in.local_pos.x));
        albedo    = saturate(s.albedo * float3(0.76f, 0.48f, 0.29f) * lam);
        roughness = clamp(s.roughness * 0.54f, 0.20f, 0.44f);
        ao        = s.ao;
        n_ws      = pbr_apply_tbn(pbr_scale_normal_ts(s.normal_ts, 0.65f), pbr_cotangent_tbn(wp, geom_n, uv));
        // Faint elemental bounce glow near the arrow rest & recurve tips when drawing.
        if (charge > 0.001f) {
            float rest_w = exp(-pow((in.local_pos.y - 0.032f) * 14.0f, 2.0f));
            float tip_w  = smoothstep(0.38f, 0.48f, abs(in.local_pos.y));
            emissive = elem_col * ((rest_w * 0.22f + tip_w * 0.35f) * charge * charge + perf * tip_w * 0.35f);
        }
    } else if (in.mat == 11u) {
        // Stitched dark saddle-brown leather grip wrap (PBR_MAT_LEATHER_WRAP).
        float2 uv = float2(in.uv.x * 1.4f, in.local_pos.y * 9.5f);
        PbrSample s = pbr_sample_uv(pbr_albedo_ao, pbr_nrm_rh, aniso_samp, uv, PBR_MAT_LEATHER_WRAP);
        albedo    = saturate(s.albedo * float3(0.72f, 0.56f, 0.46f));
        roughness = clamp(s.roughness * 0.90f, 0.36f, 0.76f);
        ao        = s.ao;
        n_ws      = pbr_apply_tbn(pbr_scale_normal_ts(s.normal_ts, 0.85f), pbr_cotangent_tbn(wp, geom_n, uv));
    } else if (in.mat == 12u) {
        // Taut waxed braided-linen bowstring + elemental draw glow.
        float twist = 0.88f + 0.12f * sin(in.uv.y * 220.0f + in.uv.x * 12.56f);
        albedo    = float3(0.70f, 0.63f, 0.50f) * twist;
        roughness = 0.58f;
        if (charge > 0.001f) {
            float nock_w = exp(-pow((in.uv.y - 0.5f) * 3.8f, 2.0f));
            float g = (charge * (0.32f + 1.45f * nock_w) + perf * (0.55f + 1.15f * nock_w)) * shimmer;
            emissive = elem_col * g;
        }
    } else if (in.mat == 13u) {
        // Warm light-cedar arrow shaft (PBR_MAT_TIMBER_WOOD, grain along -Z).
        float2 uv = float2((in.local_pos.x + in.local_pos.y) * 16.0f, in.local_pos.z * 3.0f);
        PbrSample s = pbr_sample_uv(pbr_albedo_ao, pbr_nrm_rh, aniso_samp, uv, PBR_MAT_TIMBER_WOOD);
        albedo    = saturate(s.albedo * float3(1.18f, 0.98f, 0.74f));
        roughness = clamp(s.roughness * 0.66f, 0.26f, 0.54f);
        ao        = s.ao;
        n_ws      = pbr_apply_tbn(pbr_scale_normal_ts(s.normal_ts, 0.55f), pbr_cotangent_tbn(wp, geom_n, uv));
        if (charge > 0.001f) {
            float collar = smoothstep(-0.46f, -0.56f, in.local_pos.z);
            emissive = elem_col * (collar * charge * charge * 0.45f);
        }
    } else if (in.mat == 14u) {
        // Rich crimson feather fletching with subtle barb variation & translucency.
        float barb = 0.86f + 0.14f * sin(in.local_pos.z * 260.0f);
        albedo    = float3(0.56f, 0.085f, 0.070f) * barb;
        roughness = 0.70f;
        sss       = 0.28f;
    } else {
        // Forged steel broadhead (PBR_MAT_FORGED_METAL) + gorgeous elemental draw glow.
        float2 uv = float2((in.local_pos.x + in.local_pos.y) * 14.0f, in.local_pos.z * 11.0f);
        PbrSample s = pbr_sample_uv(pbr_albedo_ao, pbr_nrm_rh, aniso_samp, uv, PBR_MAT_FORGED_METAL);
        albedo    = saturate(mix(s.albedo, float3(0.68f, 0.71f, 0.76f), 0.45f));
        roughness = clamp(s.roughness * 0.52f, 0.14f, 0.34f);
        metallic  = 0.94f;
        ao        = s.ao;
        n_ws      = pbr_apply_tbn(pbr_scale_normal_ts(s.normal_ts, 0.55f), pbr_cotangent_tbn(wp, geom_n, uv));
        float tip_t = smoothstep(-0.54f, -0.62f, in.local_pos.z);
        float fres  = pow(1.0f - saturate(dot(n_ws, V)), 1.8f);
        // Subtle idle affinity edge/broadhead glow so pressing 1-6 reads immediately at charge == 0.
        albedo   = saturate(mix(albedo, elem_col, 0.12f * (0.4f + 0.6f * tip_t)));
        emissive = 0.18f * elem_col * (0.45f + 0.55f * max(tip_t, fres));
        if (charge > 0.001f) {
            float g = (charge * charge * (1.25f + 2.65f * tip_t + 1.15f * fres) + perf * 2.4f) * shimmer;
            emissive += elem_col * g;
        }
    }

    PbrSurface surf = pbr_make_surface(albedo, n_ws, roughness, metallic, ao, 0.045f, sss);
    surf.roughness = pbr_geometric_specular_aa(surf.normal_ws, surf.roughness);

    // Slightly lifted IBL & soft BowMood rim so the first-person bow reads heroically at all angles.
    float3 sun_col = bow_mood_sun_color(mood);
    PbrLightResult dir = pbr_eval_direct_split(surf, V, sun_dir, sun_col * (2.95f * 0.88f), true);
    PbrLightResult ibl = pbr_eval_ibl_split(surf, V, sky_ibl, brdf_lut, clamp_samp, clamp_samp, 1.28f);
    float3 ibl_tint = max(bow_mood_ibl_tint(surf.normal_ws, mood), float3(0.22f));
    float3 col = pbr_light_sum(dir) + pbr_light_sum(ibl) * ibl_tint;
    float3 rim_col = wsv5_mood_valid(mood)
        ? mix(sun_col, float3(mood.rim_col_str[0], mood.rim_col_str[1], mood.rim_col_str[2]) * 2.2f,
              wsv5_mood_non_golden_w(mood) * 0.65f)
        : sun_col;
    float rim = pow(1.0f - saturate(dot(surf.normal_ws, V)), 3.2f) * 0.14f;
    col += rim_col * rim * (1.0f - metallic * 0.5f) + emissive;

    if (v3.vfx_on != 0u && v3.light_count > 0u && fr.width > 0u && fr.height > 0u) {
        float2 suv = in.pos.xy / float2(float(fr.width), float(fr.height));
        float view_z = max(-in.vp.z, 0.01f);
        uint dummy_cnt = 0u;
        col += bow_eval_clustered_lights_pbr(v3, lights, clusters, suv, view_z,
                                             wp, V, surf, 2.6f, dummy_cnt);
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

// 2x2 depth-aware bilateral upsample for half-res GTAO (RG16Float: R=AO, G=z_lin, 0=viewmodel).
inline float bow_upsample_gtao(texture2d<float> gtao_tex, float2 uv, float z_lin_ref) {
    uint gw = gtao_tex.get_width();
    uint gh = gtao_tex.get_height();
    if (gw <= 1u && gh <= 1u) {
        return saturate(gtao_tex.read(uint2(0u)).r);
    }
    float2 gsz = float2(float(gw), float(gh));
    float2 fp = clamp(uv, float2(0.0f), float2(1.0f)) * gsz - 0.5f;
    int2 i0 = int2(floor(fp));
    float2 fr = fp - float2(i0);
    int2 max_c = int2(int(gw) - 1, int(gh) - 1);

    float inv_z = 1.0f / max(z_lin_ref, 0.25f);
    float ao_sum = 0.0f;
    float w_sum  = 0.0f;
    float best_dz = 1e9f;
    float best_ao = 1.0f;

    for (int oy = 0; oy <= 1; ++oy) {
        float wy = (oy == 0) ? (1.0f - fr.y) : fr.y;
        for (int ox = 0; ox <= 1; ++ox) {
            float wx = (ox == 0) ? (1.0f - fr.x) : fr.x;
            uint2 c = uint2(clamp(i0 + int2(ox, oy), int2(0), max_c));
            float2 tap = gtao_tex.read(c).rg;
            if (tap.g <= 0.001f) continue; // skip viewmodel sentinel
            float dz = abs(tap.g - z_lin_ref) * inv_z;
            if (dz < best_dz) {
                best_dz = dz;
                best_ao = tap.r;
            }
            float dw = exp(-dz * 18.0f);
            float w = (wx * wy + 1e-4f) * dw;
            ao_sum += tap.r * w;
            w_sum  += w;
        }
    }
    return saturate((w_sum > 1e-4f) ? (ao_sum / w_sum) : best_ao);
}

// 2x2 depth-aware bilateral upsample for half/quarter-res volumetric sun shafts
// (RGBA16Float: RGB=HDR in-scatter, A=transmittance; uses full-res depth_tex for edge gating).
inline float3 bow_upsample_vol_sun(
    texture2d<float> vol_tex,
    depth2d<float> depth_tex,
    float2 uv,
    float z_lin_ref
) {
    uint vw = vol_tex.get_width();
    uint vh = vol_tex.get_height();
    if (vw <= 1u && vh <= 1u) {
        return max(vol_tex.read(uint2(0u)).rgb, float3(0.0f));
    }
    float2 vsz = float2(float(vw), float(vh));
    float2 inv_vsz = 1.0f / vsz;
    float2 fp = clamp(uv, float2(0.0f), float2(1.0f)) * vsz - 0.5f;
    int2 i0 = int2(floor(fp));
    float2 fr = fp - float2(i0);
    int2 max_c = int2(int(vw) - 1, int(vh) - 1);

    float inv_z = 1.0f / max(z_lin_ref, 0.5f);
    float3 v_sum = float3(0.0f);
    float w_sum  = 0.0f;
    float best_dz = 1e9f;
    float3 best_v = float3(0.0f);

    for (int oy = 0; oy <= 1; ++oy) {
        float wy = (oy == 0) ? (1.0f - fr.y) : fr.y;
        for (int ox = 0; ox <= 1; ++ox) {
            float wx = (ox == 0) ? (1.0f - fr.x) : fr.x;
            uint2 c = uint2(clamp(i0 + int2(ox, oy), int2(0), max_c));
            float2 tuv = (float2(c) + 0.5f) * inv_vsz;
            float zt = bow_read_depth_uv(depth_tex, tuv);
            if (vfx_is_viewmodel_z(zt) || zt >= 0.9999f) continue;
            float z_lin_t = vfx_vp_z_to_lin(zt);
            float3 rgb = max(vol_tex.read(c).rgb, float3(0.0f));
            float dz = abs(z_lin_t - z_lin_ref) * inv_z;
            if (dz < best_dz) {
                best_dz = dz;
                best_v  = rgb;
            }
            float dw = exp(-dz * 10.0f);
            float w = (wx * wy + 1e-4f) * dw;
            v_sum += rgb * w;
            w_sum += w;
        }
    }
    return (w_sum > 1e-4f) ? (v_sum / w_sum) : best_v;
}

fragment float4 composite_fs(
    FsOut in [[stage_in]],
    constant BowFrame &fr [[buffer(0)]],
    constant BowV3ShadeParams &v3 [[buffer(8)]],
    constant BowMood &mood [[buffer(12)]],
    texture2d<float> hdr_tex [[texture(0)]],
    texture2d<float> bloom_tex [[texture(1)]],
    texture2d<float> distort_tex [[texture(2)]],
    depth2d<float> depth_tex [[texture(3)]],
    texture2d<float> gtao_tex [[texture(6)]],
    texture2d<float> vol_sun_tex [[texture(7)]],
    sampler samp [[sampler(0)]]
) {
    float3 hdr = hdr_tex.sample(samp, in.uv).rgb;
    float z_here = bow_read_depth_uv(depth_tex, in.uv);
    bool is_vm = vfx_is_viewmodel_z(z_here);
    float2 uv_eff = in.uv;
    float z_eff = z_here;
    float z_lin_eff = is_vm ? 0.0f : vfx_vp_z_to_lin(z_here);

    // Foreground-depth-masked UV warp + 3-tap chromatic aberration (never warps viewmodel).
    if (v3.has_distort != 0u && !is_vm) {
        // 4-tap min gather on .w (linear distorter depth); never bilinear-filter .a!
        float4 zw = distort_tex.gather(samp, in.uv, int2(0), component::w);
        float z_dist = min(min(zw.x, zw.y), min(zw.z, zw.w));
        if (z_lin_eff >= z_dist - 0.1f) {
            float3 dval = distort_tex.sample(samp, in.uv).xyz;
            float2 duv = clamp(dval.xy, float2(-0.12f), float2(0.12f));
            float ca = clamp(dval.z, 0.0f, 0.5f);
            if (dot(duv, duv) > 1e-10f) {
                float2 uv_w = clamp(in.uv + duv, float2(0.0005f), float2(0.9995f));
                float z_tap = bow_read_depth_uv(depth_tex, uv_w);
                if (!vfx_is_viewmodel_z(z_tap) && vfx_vp_z_to_lin(z_tap) >= z_dist - 0.1f) {
                    uv_eff = uv_w;
                    z_eff = z_tap;
                    z_lin_eff = vfx_vp_z_to_lin(z_tap);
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

    bool  m_ok     = wsv5_mood_valid(mood);
    float gtao_k   = m_ok ? clamp(0.62f * (mood.amb_sky_gtao[3] * (1.0f / 0.82f)), 0.0f, 0.90f) : 0.62f;
    float vol_k    = (m_ok && mood.vol_params[3] >= 0.0f) ? clamp(0.55f * mood.vol_params[3], 0.0f, 1.25f) : 0.55f;
    float exposure = (m_ok && mood.post_params[0] > 0.01f) ? clamp(mood.post_params[0] * (0.90f / 0.88f), 0.25f, 3.0f) : 0.90f;
    float bloom_wt = (m_ok && mood.post_params[2] >= 0.0f) ? clamp(mood.post_params[2], 0.0f, 0.75f) : 0.20f;
    float vig_k    = m_ok ? clamp(mood.grade_params[0], 0.0f, 0.45f) : 0.13f;
    float sat_k    = (m_ok && mood.grade_params[1] > 0.01f) ? clamp(mood.grade_params[1], 0.2f, 1.6f) : 1.0f;
    float con_k    = (m_ok && mood.grade_params[2] > 0.01f) ? clamp(1.05f * mood.grade_params[2], 0.75f, 1.45f) : 1.05f;

    // Depth-aware GTAO & volumetric sun shafts (never bleed onto viewmodel or sky).
    if (!is_vm && z_eff < 0.9999f) {
        float ao = bow_upsample_gtao(gtao_tex, uv_eff, z_lin_eff);
        float ao_eff = mix(1.0f, ao, gtao_k);
        float luma = dot(hdr, float3(0.2126f, 0.7152f, 0.0722f));
        float3 chroma = clamp(hdr / max(luma, 0.08f), float3(0.18f), float3(0.92f)) * 0.48f;
        float3 ao_col = gtao_multibounce(ao_eff, chroma);
        // Subtle grim soot-umber tint in deep occluded crevices.
        ao_col = mix(ao_col, ao_col * float3(0.96f, 0.91f, 0.88f), (1.0f - ao_eff) * 0.35f);
        // Protect bright HDR emissives (sparks, Orrery, weakpoints, runes, embers).
        float emit_protect = smoothstep(1.8f, 2.5f, luma);
        hdr *= mix(ao_col, float3(1.0f), emit_protect);

        if (vol_k > 0.002f) {
            float3 vol = (z_lin_eff > 36.0f)
                ? max(vol_sun_tex.sample(samp, uv_eff, level(0)).rgb, float3(0.0f))
                : bow_upsample_vol_sun(vol_sun_tex, depth_tex, uv_eff, z_lin_eff);
            hdr += min(vol, float3(3.0f)) * vol_k;
        }
    }

    float3 bloom = bloom_tex.sample(samp, in.uv).rgb;
    float3 col = vfx_agx_tonemap((hdr + bloom * bloom_wt) * exposure);
    // Subtle crisp mid-grey-pivoted (0.18 linear) contrast punch + BowMood saturation.
    col = clamp(pow(max(col, float3(0.0f)) * (1.0f / 0.18f), float3(con_k)) * 0.18f, 0.0f, 1.0f);
    if (abs(sat_k - 1.0f) > 0.002f) {
        float cl = dot(col, float3(0.2126f, 0.7152f, 0.0722f));
        col = clamp(mix(float3(cl), col, sat_k), 0.0f, 1.0f);
    }

    // Gentle cinematic vignette (BowMood-driven) + subtle Focus-Time edge vignette when drawing/airborne.
    // (Note: 4-slot directional crimson damage arcs live in BowHudState.dmg_dir/dmg_alpha, rendered by hud.metal.)
    float2 q = in.uv * 2.0f - 1.0f;
    float q2 = dot(q, q);
    float vig = 1.0f - q2 * vig_k;
    col *= clamp(vig, 0.58f, 1.0f);

    float aim_b = saturate(fr.aim_blend);
    if (aim_b > 0.01f) {
        bool airborne = (fr.flags & 1u) == 0u;
        float ft_w = aim_b * (airborne ? 0.24f : 0.08f);
        float edge = smoothstep(0.45f, 1.85f, q2);
        col = mix(col, col * float3(0.76f, 0.68f, 0.58f), edge * ft_w);
    }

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

    // 6 minimal diegetic arrow-type pips 22 px below the reticle (0=Starlight..5=Rime, NO neon cyan).
    if (abs(dp.y - 22.0f) < 5.0f && abs(dp.x) < 26.0f) {
        uint active_kind = min(fr.arrow_kind, 5u);
        for (uint i = 0u; i < 6u; ++i) {
            bool ready = (i == 0u)
                      || (i == 1u && fr.solar_charges > 0u)
                      || (i == 2u && fr.vortex_cd <= 0.001f)
                      || (i == 3u && fr.volley_cd <= 0.001f)
                      || (i >= 4u);
            bool active = (i == active_kind);
            float2 pc = float2((float(i) - 2.5f) * 7.8f, 22.0f);
            float pd = length(dp - pc);
            float pr = active ? 2.05f : 1.20f;
            float phalo = (1.0f - smoothstep(pr, pr + 1.35f, pd)) * (active ? 0.48f : 0.28f);
            float pa = (1.0f - smoothstep(pr * 0.45f, pr, pd))
                     * (active ? (ready ? 0.90f : 0.36f) : (ready ? 0.42f : 0.14f));
            float3 pcol = ready ? bow_arrow_kind_color(i) : mix(bow_arrow_kind_color(i), float3(0.28f), 0.65f);
            col = mix(col, float3(0.02f), phalo);
            col = mix(col, pcol, pa);
        }
    }

    // Crisp diagonal X hitmarker: 1=ivory (normal), 2=antique gold (bullseye/kill/orrery), 3=blood-crimson (crit/headshot).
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
        float3 mcol = is_gold ? float3(1.0f, 0.78f, 0.18f)
                    : (is_crit ? float3(1.0f, 0.14f, 0.08f) : float3(0.96f, 0.92f, 0.84f));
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