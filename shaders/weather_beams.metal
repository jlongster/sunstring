/*
 * SUNSTRING (bow v6 / Wave 7) — Weather, Sky-Beams, Guiding Wind, Allied
 * Arrow Volleys, Hero Props, Spirit Orbs & Finale P2 Boss Seal Nodes
 *
 * File: bow/shaders/weather_beams.metal (G6-weather-beams, self-contained)
 * Target: Apple M1 Pro (Apple7), MSL 3.2, -O3 -ffast-math -Wall -Wextra -Werror
 *
 * MANDATORY ART DIRECTION:
 *   - NO bright blue / sci-fi cyan crystals anywhere in this file.
 *   - Corrupted / enemy / Orrery: charred obsidian, stained bone,
 *     blood-crimson, molten magma-ember, eclipse void.
 *   - Player / purified / allied Dawn army: alabaster-ivory, burnished bronze,
 *     radiant sunlight-gold (plus warm emerald-ivory on healing spirit orbs).
 *
 * ENGINE INVARIANTS:
 *   - ZERO 3-lane vectors in any CPU<->GPU buffer struct (all alignof == 4,
 *     sizeof % 16 == 0, verified via static_assert below).
 *   - ZERO discard_fragment() (preserves Apple7 TBDR HSR).
 *   - ZERO NaN-based culling (safe under -ffast-math): culled instances emit
 *     the degenerate off-clip position float4(0.0f, 0.0f, -2.0f, 1.0f).
 *   - ALL [[buffer(N)]] indices <= 4 (well under the <= 24 limit).
 *   - Split-viewport RH-ZO forward-Z (clearDepth = 1.0, Less/LessEqual);
 *     world opaque writes _hdrTex.a = 0.0h; P2 transparent uses PMA
 *     (src = One, dst = OneMinusSrcAlpha) with colorWriteMask = RGB so
 *     _hdrTex.a stays untouched (purely additive outputs emit a = 0.0h).
 *   - Only includes <metal_stdlib>, "vfx_abi.h", and "game_abi.h".
 *
 * ============================================================================
 * PIPELINE & BINDING TABLE
 * ============================================================================
 *
 * 1. Shrine Sky-Beams, Tether Chains & Relic Discovery Pillars
 *    Entry points : shrine_beam_vs / shrine_beam_fs
 *    Pass / State : P2 Transparent | PMA (One, OneMinusSrcAlpha) | writeMask RGB
 *                   depthCompare = LessEqual, depthWrite = NO, cullMode = None
 *    Draw call    : MTLPrimitiveTypeTriangleStrip
 *                   vertexCount   = (params.beam_segs ? params.beam_segs : 24) * 2 + 2  (default 50)
 *                   instanceCount = 18  (0..3  = shrine->Orrery braided tether chains,
 *                                        4..7  = shrine vertical sky-pillars / beacons,
 *                                        8..17 = unclaimed relic discovery pillars;
 *                                        pass 8 for shrines only, 4 for tethers only)
 *    VS bindings  : buffer(0) VfxFrameGpu   (512 B)
 *                   buffer(1) BowMood       (384 B)
 *                   buffer(2) BowShrine[4]  (256 B)
 *                   buffer(3) BowRelic[10]  (480 B)
 *                   buffer(4) WbBeamParams  ( 32 B, setBytes)
 *    FS bindings  : buffer(0) VfxFrameGpu   (512 B)
 *                   buffer(1) BowMood       (384 B)
 *
 * 2. Guiding-Wind Ribbons (Ghost-of-Tsushima-style ivory-gold streams)
 *    Entry points : wind_guide_vs / wind_guide_fs
 *    Pass / State : P2 Transparent | PMA (One, OneMinusSrcAlpha) | writeMask RGB
 *                   depthCompare = LessEqual, depthWrite = NO, cullMode = None
 *    Draw call    : MTLPrimitiveTypeTriangleStrip
 *                   vertexCount   = (params.ribbon_segs ? params.ribbon_segs : 24) * 2 + 2 (default 50)
 *                   instanceCount = 10  (3 for faint auto-breeze, 10..16 on Q/Z pulse)
 *    VS bindings  : buffer(0) VfxFrameGpu        (512 B)
 *                   buffer(1) BowMood            (384 B)
 *                   buffer(2) WbWindGuideParams  ( 48 B, setBytes)
 *    FS bindings  : buffer(0) VfxFrameGpu        (512 B)
 *
 * 3. Allied Dawn-Army Arcing Arrow Volleys (stateless GPU parabolic salvos)
 *    Entry points : ally_volley_vs / ally_volley_fs
 *    Pass / State : P2 Transparent | PMA (One, OneMinusSrcAlpha) | writeMask RGB
 *                   depthCompare = LessEqual, depthWrite = NO, cullMode = None
 *                   (also compatible with pure additive One, One since a = 0.0h)
 *    Draw call    : MTLPrimitiveTypeTriangleStrip
 *                   vertexCount   = 12  (5-segment curved ribbon hugging the parabola)
 *                   instanceCount = 384 (256..1024; partitioned across salvo_count)
 *    VS bindings  : buffer(0) VfxFrameGpu     (512 B)
 *                   buffer(1) BowMood         (384 B)
 *                   buffer(2) WbVolleyParams  ( 80 B, setBytes)
 *    FS bindings  : (none — all inputs interpolated from VS)
 *
 * 4. Hero Props (leyline_shrine, lore_monolith, resonance_pylon)
 *    Entry points : hero_prop_shadow_vs  (P1 Shadow, depth-only, writeMask None)
 *                   hero_prop_vs / hero_prop_fs (P2 Opaque, writeMask All, hdr.a = 0.0h)
 *    Pass / State : P1: depthCompare = Less, depthWrite = YES, cullMode = Back (or None)
 *                   P2: Opaque (no blend), depthCompare = Less, depthWrite = YES,
 *                       cullMode = Back, CCW front-facing
 *    Draw call    : drawIndexedPrimitives (uint32_t or uint16_t IB, pass baseVertex)
 *    Shadow VS    : buffer(0) VfxFrameGpu       (512 B)
 *                   buffer(1) WbHeroPropVert[]  ( 48 B/vert)
 *                   buffer(2) WbHeroPropInst[]  ( 48 B/inst)
 *    Opaque VS    : buffer(0) VfxFrameGpu       (512 B)
 *                   buffer(1) WbHeroPropVert[]  ( 48 B/vert)
 *                   buffer(2) WbHeroPropInst[]  ( 48 B/inst)
 *    Opaque FS    : buffer(0) VfxFrameGpu       (512 B)
 *                   buffer(1) BowMood           (384 B)
 *                   texture(0) depth2d<float>   (2048x2048 directional shadow map;
 *                              uses internal constexpr linear less_equal sampler;
 *                              safely defaults to lit if null)
 *
 * 5. Mood-Driven Atmospheric Weather Motes (16k stateless toroidal volume)
 *    Entry points : weather_mote_vs / weather_mote_fs
 *    Pass / State : P2 Transparent | PMA (One, OneMinusSrcAlpha) | writeMask RGB
 *                   depthCompare = LessEqual, depthWrite = NO, cullMode = None
 *    Draw call    : MTLPrimitiveTypeTriangleStrip
 *                   vertexCount   = 4
 *                   instanceCount = 16384  (4 interleaved species x 4096:
 *                                           0 = golden pollen / dusk fireflies,
 *                                           1 = rising molten embers & charred ash,
 *                                           2 = angled silver-amber rain streaks,
 *                                           3 = luminous golden dawn petals)
 *    VS bindings  : buffer(0) VfxFrameGpu      (512 B)
 *                   buffer(1) BowMood          (384 B)
 *                   buffer(2) WbWeatherParams  ( 16 B, setBytes)
 *    FS bindings  : (none — all inputs interpolated from VS)
 *
 * 6. Spirit Orbs (healing vitality, focus aether, dual prism)
 *    Entry points : orb_vs / orb_fs
 *    Pass / State : P2 Transparent | PMA (One, OneMinusSrcAlpha) | writeMask RGB
 *                   depthCompare = LessEqual, depthWrite = NO, cullMode = None
 *                   (purely additive, emits a = 0.0h)
 *    Draw call    : MTLPrimitiveTypeTriangleStrip
 *                   vertexCount   = 4
 *                   instanceCount = 256  (BOW_MAX_ORBS)
 *    VS bindings  : buffer(0) VfxFrameGpu  (512 B)
 *                   buffer(1) BowMood      (384 B)
 *                   buffer(2) BowOrb[256]  (8192 B)
 *    FS bindings  : (none — all inputs interpolated from VS)
 *
 * 7. Finale P2 Boss Seal Nodes (3 blazing crimson-gold orbiting rings/cores)
 *    Entry points : seal_node_vs / seal_node_fs
 *    Pass / State : P2 Transparent | PMA (One, OneMinusSrcAlpha) | writeMask RGB
 *                   depthCompare = LessEqual, depthWrite = NO, cullMode = None
 *    Draw call    : MTLPrimitiveTypeTriangleStrip
 *                   vertexCount   = 4
 *                   instanceCount = 3  (I Keep, II Name, III Stay)
 *    VS bindings  : buffer(0) VfxFrameGpu    (512 B)
 *                   buffer(1) BowMood        (384 B)
 *                   buffer(2) BowBossState   ( 64 B)
 *                   buffer(3) WbSealNode[3]  ( 96 B, setBytes; set radius = 0 to
 *                              auto-derive SYNTHESIS §5.3 gimbal orbit from boss)
 *    FS bindings  : buffer(0) VfxFrameGpu    (512 B)
 * ============================================================================
 */

#include <metal_stdlib>
using namespace metal;

#include "vfx_abi.h"
#include "game_abi.h"

/* ============================================================================
 * 0. Shared CPU<->GPU Parameter & Vertex Structs (alignof == 4, sizeof % 16 == 0)
 * ============================================================================ */

enum : uint {
    WB_BEAM_FLAG_HIDE_RELICS   = (1u << 0u),
    WB_BEAM_FLAG_HIDE_PILLARS  = (1u << 1u),
    WB_BEAM_FLAG_ECLIPSE_LOCK  = (1u << 2u), /* lock all 4 beams into Orrery */

    WB_WIND_FLAG_CONTINUOUS    = (1u << 0u), /* loop softly without age cutoff */

    WB_VOLLEY_FLAG_CENTER_OUT  = (1u << 0u), /* ripple release from center out */
    WB_VOLLEY_FLAG_SINGLE_SHOT = (1u << 1u), /* play one salvo at age = pad */

    WB_PROP_KIND_SHRINE        = 0u,         /* leyline_shrine  (pivot_y = 4.2) */
    WB_PROP_KIND_MONOLITH      = 1u,         /* lore_monolith   (static)        */
    WB_PROP_KIND_PYLON         = 2u,         /* resonance_pylon (pivot_y = 2.1) */

    WB_PROP_FLAG_COLLECTED     = (1u << 0u),
    WB_PROP_FLAG_ACTIVE        = (1u << 1u), /* ritual/charged extra shimmer    */
    WB_PROP_FLAG_BROKEN        = (1u << 2u), /* dim emissive, halt spin         */

    WB_SEAL_FLAG_FORCE_VISIBLE = (1u << 0u), /* draw even outside P2_SEALS      */
    WB_SEAL_FLAG_DEAD          = (1u << 1u), /* explicitly destroyed            */
};

/* 32 B, align 4 */
struct WbBeamParams {
    float intensity;         /*  0.. 3: global multiplier (1.0 = normal) */
    float wind_flare;        /*  4.. 7: [0..1] Q/Z guiding-wind flare (up to 2.2x) */
    float orrery_cy;         /*  8..11: override Orrery Y (<= 0 -> frame/28.5) */
    float eclipse_lock;      /* 12..15: [0..1] finale prologue 4-beam lock */
    uint  flare_shrine_idx;  /* 16..19: 0..3 or BOW_INDEX_NONE */
    uint  beam_segs;         /* 20..23: strip segments (0 -> 24, 50 verts) */
    uint  flags;             /* 24..27: WB_BEAM_FLAG_* */
    uint  pad0;              /* 28..31 */
};

/* 48 B, align 4 */
struct WbWindGuideParams {
    float origin_x, origin_y, origin_z, intensity; /*  0..15: player pos + [0..1] */
    float target_x, target_y, target_z, age;       /* 16..31: shrine/Orrery + s   */
    float duration, speed;                         /* 32..39: default 2.6s, 22m/s */
    uint  ribbon_segs, flags_seed;                 /* 40..47: segs (0->24), flags:8|seed:24 */
};

/* 80 B, align 4 */
struct WbVolleyParams {
    float src_x, src_y, src_z, src_half_w;         /*  0..15: Dawn line center + half width */
    float dst_x, dst_y, dst_z, dst_half_w;         /* 16..31: horde zone center + half width */
    float src_depth, dst_depth, apex_min, apex_max;/* 32..47: rank depth + arc apex (m) */
    float salvo_period, flight_s, intensity, tail_len; /* 48..63: timing + gain + tail (m) */
    uint  salvo_count, arrows_per_salvo, seed, flags;  /* 64..79 */
};

/* 48 B, align 4 — exact 1:1 packing of bow/assets/props/<name>.pjson */
struct WbHeroPropVert {
    float px, py, pz, u;     /*  0..15: local pos (m) + UV.x */
    float nx, ny, nz, v;     /* 16..31: local unit normal + UV.y */
    float ao;                /* 32..35: baked linear AO [0..1] */
    uint  color_rgba8;       /* 36..39: sRGB RGB (R in LSB) + rough_u8 in A */
    uint  meta;              /* 40..43: mat_id:8 | part_id:8 | emiss_u8:8 | flags:8 */
    uint  pad0;              /* 44..47: reserved */
};

/* 48 B, align 4 */
struct WbHeroPropInst {
    float px, py, pz, scale;         /*  0..15: world pos (m) + uniform scale (<=0 -> 1) */
    float yaw, purity, pulse, pivot_y; /* 16..31: rad, [0..1], flash [0..2], 0 -> auto */
    uint  kind, flags, seed, pad0;   /* 32..47: WB_PROP_KIND_*, WB_PROP_FLAG_* */
};

/* 16 B, align 4 */
struct WbWeatherParams {
    float intensity;         /*  0.. 3: global gain (0 disables, 1.0 = normal) */
    float mote_scale;        /*  4.. 7: size multiplier (<= 0 -> 1.0) */
    float box_scale;         /*  8..11: toroidal extent multiplier (<= 0 -> 1.0) */
    uint  flags;             /* 12..15: reserved */
};

/* 32 B, align 4 — pass 3 elements (96 B) for I Keep, II Name, III Stay */
struct WbSealNode {
    float px, py, pz, radius;        /*  0..15: world pos + core radius (<=0 -> auto orbit) */
    float hp_frac, hit_flash, shroud;/* 16..27: [0..1] HP, [0..2] flash, [0..1] void shroud */
    uint  flags;                     /* 28..31: WB_SEAL_FLAG_* */
};

static_assert(sizeof(WbBeamParams)      == 32 && alignof(WbBeamParams)      == 4, "WbBeamParams ABI");
static_assert(sizeof(WbWindGuideParams) == 48 && alignof(WbWindGuideParams) == 4, "WbWindGuideParams ABI");
static_assert(sizeof(WbVolleyParams)    == 80 && alignof(WbVolleyParams)    == 4, "WbVolleyParams ABI");
static_assert(sizeof(WbHeroPropVert)    == 48 && alignof(WbHeroPropVert)    == 4, "WbHeroPropVert ABI");
static_assert(sizeof(WbHeroPropInst)    == 48 && alignof(WbHeroPropInst)    == 4, "WbHeroPropInst ABI");
static_assert(sizeof(WbWeatherParams)   == 16 && alignof(WbWeatherParams)   == 4, "WbWeatherParams ABI");
static_assert(sizeof(WbSealNode)        == 32 && alignof(WbSealNode)        == 4, "WbSealNode ABI");

/* ============================================================================
 * 0.1 Art-Directed Linear HDR Palette & Shared Math Helpers
 * ============================================================================ */

constant float  kWbTau          = 6.283185307f;
constant float4 kWbCulledPos    = float4(0.0f, 0.0f, -2.0f, 1.0f);

/* Corrupted / Enemy / Orrery (NO cyan / bright blue!) */
constant float3 kColObsidian    = float3(0.018f, 0.011f, 0.014f);
constant float3 kColBloodDeep   = float3(0.58f,  0.012f, 0.004f);
constant float3 kColBloodCrim   = float3(2.15f,  0.042f, 0.008f);
constant float3 kColMagmaEmber  = float3(3.95f,  0.58f,  0.032f);
constant float3 kColDarkAmber   = float3(1.85f,  0.46f,  0.07f);
constant float3 kColEclipseVoid = float3(0.055f, 0.012f, 0.038f);

/* Player / Purified / Allied Dawn Army */
constant float3 kColIvoryHot    = float3(6.20f,  5.30f,  3.45f);
constant float3 kColAlabaster   = float3(1.15f,  1.04f,  0.84f);
constant float3 kColPaleGold    = float3(3.10f,  2.42f,  1.28f);
constant float3 kColSunGold     = float3(4.10f,  2.55f,  0.68f);
constant float3 kColAntiqueGold = float3(3.60f,  2.25f,  0.62f);
constant float3 kColBronze      = float3(0.76f,  0.52f,  0.22f);

/* Healing Spirit Orb (warm emerald-ivory, zero sci-fi cyan) */
constant float3 kColEmeraldHalo = float3(0.48f,  2.35f,  0.78f);
constant float3 kColEmeraldCore = float3(4.60f,  5.20f,  3.60f);

constexpr sampler kWbShadowCmp(
    coord::normalized,
    address::clamp_to_edge,
    filter::linear,
    compare_func::less_equal
);

inline float4x4 wb_mat4(constant const float* m) {
    return float4x4(
        float4(m[0],  m[1],  m[2],  m[3]),
        float4(m[4],  m[5],  m[6],  m[7]),
        float4(m[8],  m[9],  m[10], m[11]),
        float4(m[12], m[13], m[14], m[15])
    );
}

inline float3 wb_safe_norm(float3 v, float3 fallback) {
    float l2 = dot(v, v);
    return (l2 > 1e-10f) ? (v * rsqrt(l2)) : fallback;
}

inline uint wb_pcg(uint v) {
    uint state = v * 747796405u + 2891336453u;
    uint word  = ((state >> ((state >> 28u) + 4u)) ^ state) * 277803737u;
    return (word >> 22u) ^ word;
}

inline float wb_u01(uint h) {
    return float(h >> 8u) * (1.0f / 16777216.0f);
}

inline float wb_hash21(float2 p) {
    float2 q = fract(p * float2(123.34f, 456.21f));
    q += dot(q, q + 45.32f);
    return fract(q.x * q.y);
}

inline float wb_noise2(float2 p) {
    float2 i = floor(p);
    float2 f = fract(p);
    float2 u = f * f * (3.0f - 2.0f * f);
    float a = wb_hash21(i);
    float b = wb_hash21(i + float2(1.0f, 0.0f));
    float c = wb_hash21(i + float2(0.0f, 1.0f));
    float d = wb_hash21(i + float2(1.0f, 1.0f));
    return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}

inline float wb_fbm2(float2 p) {
    float v = 0.50f * wb_noise2(p);
    p = p * 2.07f + float2(13.1f, 7.7f);
    v += 0.30f * wb_noise2(p);
    p = p * 2.03f + float2(-5.3f, 19.4f);
    v += 0.20f * wb_noise2(p);
    return v;
}

inline float3x3 wb_rot_x(float a) {
    float c = cos(a), s = sin(a);
    return float3x3(float3(1.0f, 0.0f, 0.0f),
                    float3(0.0f, c,    s),
                    float3(0.0f, -s,   c));
}

inline float3x3 wb_rot_y(float a) {
    float c = cos(a), s = sin(a);
    return float3x3(float3(c,    0.0f, -s),
                    float3(0.0f, 1.0f, 0.0f),
                    float3(s,    0.0f, c));
}

inline float3x3 wb_rot_z(float a) {
    float c = cos(a), s = sin(a);
    return float3x3(float3(c,    s,    0.0f),
                    float3(-s,   c,    0.0f),
                    float3(0.0f, 0.0f, 1.0f));
}

inline float3 wb_srgb_to_lin(float3 c) {
    /* Fast accurate sRGB -> linear (no branch, NaN-free) */
    return c * (c * (c * 0.305306011f + 0.682171111f) + 0.012522878f);
}

inline float3 wb_orrery_pos(constant VfxFrameGpu& frame, float override_cy) {
    float cx = (frame.orrery_cx == 0.0f && frame.orrery_cy == 0.0f && frame.orrery_cz == 0.0f)
             ? VFX_ORRERY_CX : frame.orrery_cx;
    float cy = (override_cy > 0.01f) ? override_cy
             : ((frame.orrery_cy > 0.01f) ? frame.orrery_cy : VFX_ORRERY_CY);
    float cz = (frame.orrery_cx == 0.0f && frame.orrery_cy == 0.0f && frame.orrery_cz == 0.0f)
             ? VFX_ORRERY_CZ : frame.orrery_cz;
    return float3(cx, cy, cz);
}

inline float wb_vfx_gain(constant BowMood& mood) {
    float g = mood.grade_params[3];
    return (g > 0.01f) ? clamp(g, 0.35f, 2.5f) : 1.0f;
}

/* Extract camera right & up in world space from column-major view matrix */
inline void wb_cam_basis(constant VfxFrameGpu& frame, thread float3& right, thread float3& up) {
    constant const float* vm = frame.view_mat;
    right = wb_safe_norm(float3(vm[0], vm[4], vm[8]),  float3(1.0f, 0.0f, 0.0f));
    up    = wb_safe_norm(float3(vm[1], vm[5], vm[9]),  float3(0.0f, 1.0f, 0.0f));
}

/* Approximate world-space meters per pixel at linear view distance d */
inline float wb_meters_per_px(constant VfxFrameGpu& frame, float dist) {
    float h = max(float(frame.height), 720.0f);
    float fov = (frame.fov_rad > 0.2f) ? frame.fov_rad : 1.08f;
    return (2.0f * max(dist, 0.2f) * tan(0.5f * fov)) / h;
}

/* Warm-midpoint blend: blood-crimson -> molten-ember -> radiant antique-gold */
inline float3 wb_corrupt_to_gold(float purity) {
    float p = saturate(purity);
    if (p < 0.5f) {
        return mix(kColBloodCrim, kColMagmaEmber, smoothstep(0.0f, 0.5f, p));
    }
    return mix(kColMagmaEmber, kColAntiqueGold, smoothstep(0.5f, 1.0f, p));
}

/* BowMood-driven exponential distance + height fog */
inline float4 wb_eval_mood_fog(float3 wp, float3 cam_pos, float3 sun_dir, constant BowMood& mood) {
    float3 to_p = wp - cam_pos;
    float dist  = length(to_p);
    float3 rd   = to_p / max(dist, 1e-4f);

    float dens   = (mood.fog_params[0] > 0.0f) ? mood.fog_params[0] : 0.0038f;
    float h_dens = (mood.fog_params[1] > 0.0f) ? mood.fog_params[1] : 0.0040f;
    float h_wt   = (mood.fog_params[2] > 0.0f) ? mood.fog_params[2] : 0.34f;
    float cap    = (mood.fog_params[3] > 0.0f) ? mood.fog_params[3] : 0.86f;
    float fstart = max(mood.fog_tint_start[3], 0.0f);

    float d_eff  = max(dist - fstart, 0.0f);
    float d_fog  = 1.0f - exp(-pow(max(d_eff * dens, 1e-6f), 1.30f));
    float h_fall = exp(-max(wp.y, 0.0f) * 0.045f);
    float h_fog  = (1.0f - exp(-d_eff * h_dens)) * h_fall * h_wt;
    float fog_a  = clamp(d_fog + h_fog * (1.0f - d_fog), 0.0f, cap);

    float3 tint = float3(mood.fog_tint_start[0], mood.fog_tint_start[1], mood.fog_tint_start[2]);
    float3 warm = float3(mood.sky_hor_warm_oz[0], mood.sky_hor_warm_oz[1], mood.sky_hor_warm_oz[2]);
    if (dot(tint, tint) < 1e-6f) tint = float3(0.32f, 0.30f, 0.48f);
    if (dot(warm, warm) < 1e-6f) warm = float3(1.32f, 0.56f, 0.20f);

    float sun_amt = saturate(dot(rd, sun_dir));
    float3 fcol   = mix(tint, warm, pow(max(sun_amt, 1e-5f), 2.4f) * 0.72f + 0.10f);
    return float4(fcol, fog_a);
}

/* ============================================================================
 * 1. Shrine Sky-Beams, Tether Chains & Relic Discovery Pillars
 * ============================================================================ */

struct ShrineBeamOut {
    float4 pos       [[position]];
    float2 uv;                   /* x = along [0..1], y = across [-1..+1] */
    float  purity;               /* [0=corrupted .. 1=purified] */
    float  beam_t;               /* purifying lance progress [0..1] */
    float  gain;                 /* visibility / distance / flare / mood gain */
    float  span_m;               /* world length of beam (m) for uniform braid */
    float  phase_f;              /* per-instance phase offset */
    uint   kind      [[flat]];   /* 0=tether, 1=shrine_pillar, 2=relic_pillar */
    uint   s_phase   [[flat]];   /* SHRINE_PHASE_* */
};

vertex ShrineBeamOut shrine_beam_vs(
    uint vid                         [[vertex_id]],
    uint iid                         [[instance_id]],
    constant VfxFrameGpu& frame      [[buffer(0)]],
    constant BowMood& mood           [[buffer(1)]],
    constant BowShrine* shrines      [[buffer(2)]],
    constant BowRelic* relics        [[buffer(3)]],
    constant WbBeamParams& params    [[buffer(4)]]
) {
    ShrineBeamOut o;
    o.pos     = kWbCulledPos;
    o.uv      = float2(0.0f);
    o.purity  = 0.0f;
    o.beam_t  = 0.0f;
    o.gain    = 0.0f;
    o.span_m  = 1.0f;
    o.phase_f = 0.0f;
    o.kind    = 0u;
    o.s_phase = 0u;

    if (params.intensity <= 1e-4f || iid >= (BOW_MAX_SHRINES * 2u + BOW_MAX_RELICS)) {
        return o;
    }

    uint segs = (params.beam_segs >= 2u) ? min(params.beam_segs, 128u) : 24u;
    uint row  = min(vid >> 1u, segs);
    float s   = float(row) / float(segs);
    float side_sign = ((vid & 1u) == 0u) ? -1.0f : 1.0f;

    float3 cam_pos = float3(frame.cam_x, frame.cam_y, frame.cam_z);
    float  t       = frame.time;
    float  mood_beam = 0.85f + 0.55f * saturate(mood.weather_fx[2]);
    float  vfx_g   = wb_vfx_gain(mood);

    float3 p0 = float3(0.0f);
    float3 p1 = float3(0.0f);
    float  half_w = 1.0f;
    float  sag_m  = 0.0f;
    float  vib_m  = 0.0f;
    float  gain   = params.intensity * vfx_g;
    float  purity = 0.0f;
    float  beam_t = 0.0f;
    float  phase_f = float(iid) * 1.731f;
    uint   kind   = 0u;
    uint   s_phase = 0u;

    if (iid < BOW_MAX_SHRINES) {
        /* ---- 0..3: Shrine -> Helion Orrery braided tether chain ---- */
        BowShrine sh = shrines[iid];
        if (sh.radius <= 0.0f && sh.px == 0.0f && sh.pz == 0.0f) return o;

        kind    = 0u;
        s_phase = sh.phase;
        purity  = (sh.phase == SHRINE_PHASE_LIT) ? 1.0f : saturate(sh.purity);
        beam_t  = saturate(sh.beam_t);

        float ecl_lock = saturate(params.eclipse_lock);
        if ((params.flags & WB_BEAM_FLAG_ECLIPSE_LOCK) != 0u) ecl_lock = 1.0f;

        /* Bound shrines hold a taut crimson tether; purifying surges a gold lance;
         * once unbound/purified (LIT), the chain is snapped & gone (only the
         * vertical golden beacon pillar rises). */
        (void)ecl_lock;
        if (sh.phase == SHRINE_PHASE_LIT) return o;
        float bound_w = 1.0f - smoothstep(0.75f, 0.98f, purity);
        float pur_w   = (sh.phase == SHRINE_PHASE_PURIFYING) ? 1.35f : 0.0f;
        float vis     = max(bound_w, pur_w);
        if (vis <= 0.01f) return o;

        p0 = float3(sh.px, sh.py + 4.2f, sh.pz);
        p1 = wb_orrery_pos(frame, params.orrery_cy);

        /* Taut subtle catenary sag on bound chains; zero sag when purifying */
        sag_m = mix(1.05f, 0.0f, saturate(purity));
        float ritual_boost = (sh.phase == SHRINE_PHASE_RITUAL) ? 1.35f
                           : ((sh.phase == SHRINE_PHASE_PURIFYING) ? 1.65f : 1.0f);
        vib_m = (sh.phase == SHRINE_PHASE_RITUAL || sh.phase == SHRINE_PHASE_PURIFYING)
              ? 0.20f : 0.05f;

        /* ~32% slimmer taut tether with subtle flare at anchor sockets */
        float end_flare = 1.0f + 0.28f * exp2(-18.0f * s) + 0.38f * exp2(-16.0f * (1.0f - s));
        half_w = mix(0.92f, 0.64f, purity) * end_flare;
        gain  *= vis * mood_beam * ritual_boost;
        if (params.flare_shrine_idx == iid && params.wind_flare > 0.0f) {
            gain *= 1.0f + 0.65f * saturate(params.wind_flare);
        }
    } else if (iid < BOW_MAX_SHRINES * 2u) {
        /* ---- 4..7: Shrine vertical sky-pillar / purified beacon ---- */
        if ((params.flags & WB_BEAM_FLAG_HIDE_PILLARS) != 0u) return o;
        uint si = iid - BOW_MAX_SHRINES;
        BowShrine sh = shrines[si];
        if (sh.radius <= 0.0f && sh.px == 0.0f && sh.pz == 0.0f) return o;

        kind    = 1u;
        s_phase = sh.phase;
        purity  = (sh.phase == SHRINE_PHASE_LIT) ? 1.0f : saturate(sh.purity);
        beam_t  = saturate(sh.beam_t);

        /* §3.4: 42 m unlit discovery pillar (r=1.8 m halo, fades inside 16 m);
         * purified: 72 m radiant warm pale-gold beacon dissolving into the sky. */
        float height_m = mix(42.0f, 72.0f, purity);
        p0 = float3(sh.px, sh.py + 0.5f, sh.pz);
        p1 = float3(sh.px, sh.py + 0.5f + height_m, sh.pz);

        float horiz_d = length(cam_pos.xz - p0.xz);
        float near_fade_unlit = smoothstep(7.0f, 16.0f, horiz_d);
        float near_fade_lit   = mix(0.28f, 1.0f, smoothstep(4.5f, 14.0f, horiz_d));
        float near_fade       = mix(near_fade_unlit, near_fade_lit, purity);

        float flare = 1.0f;
        if (params.flare_shrine_idx == si && params.wind_flare > 0.0f) {
            /* §3.4: guiding wind flares nearest unlit shrine pillar 2.2x */
            flare = 1.0f + 1.2f * saturate(params.wind_flare);
        }

        /* Slim, ethereal cathedral sun-shaft (~45% slimmer when purified) */
        float base_r = mix(1.20f, 1.50f, purity);
        half_w = base_r * mix(0.82f, 1.38f, s) * (1.0f + 0.18f * (flare - 1.0f));
        float overdrive = (sh.overdrive_s > 0.0f) ? 1.22f : 1.0f;
        gain *= near_fade * flare * overdrive * mix(0.58f, 0.78f, purity) * mood_beam;
        if (gain <= 0.005f) return o;
    } else {
        /* ---- 8..17: Delicate vertical discovery pillars for unclaimed Relics ---- */
        if ((params.flags & WB_BEAM_FLAG_HIDE_RELICS) != 0u) return o;
        uint ri = iid - BOW_MAX_SHRINES * 2u;
        BowRelic rel = relics[ri];
        if ((rel.flags & RELIC_FLAG_COLLECTED) != 0u) return o;
        if ((rel.flags & RELIC_FLAG_STELE_ONLY) != 0u && rel.glow <= 0.01f) return o;
        if (rel.pickup_r <= 0.0f && rel.hit_r <= 0.0f && rel.glow <= 0.0f) return o;

        kind    = 2u;
        purity  = 1.0f;
        phase_f = rel.bob_phase + float(ri) * 2.17f;

        float dist = length(cam_pos - float3(rel.px, rel.py, rel.pz));
        float near_f = smoothstep(2.8f, 7.5f, dist);
        float far_f  = 1.0f - smoothstep(95.0f, 145.0f, dist);
        float r_glow = (rel.glow > 0.01f) ? rel.glow : 1.0f;
        float disc_w = ((rel.flags & RELIC_FLAG_DISCOVERED) != 0u) ? 1.15f : 0.85f;
        gain *= near_f * far_f * r_glow * disc_w * 0.58f;
        if (gain <= 0.005f) return o;

        p0 = float3(rel.px, rel.py - 0.15f, rel.pz);
        p1 = float3(rel.px, rel.py + 15.5f, rel.pz);
        half_w = mix(0.46f, 0.28f, s);
    }

    float3 span = p1 - p0;
    float  span_m = max(length(span), 0.1f);
    float3 axis = span / span_m;

    /* Centerline point + subtle sag / taut-string harmonic vibration */
    float env = sin(s * M_PI_F);
    float3 wp = mix(p0, p1, s);
    wp.y -= sag_m * env;
    if (vib_m > 0.0f) {
        float3 perp = wb_safe_norm(cross(axis, float3(0.0f, 1.0f, 0.0f)), float3(1.0f, 0.0f, 0.0f));
        float  w1   = sin(s * M_PI_F * 3.0f - t * 6.5f + phase_f);
        float  w2   = cos(s * M_PI_F * 5.0f + t * 9.2f + phase_f * 1.3f);
        wp += perp * (w1 * vib_m * env) + float3(0.0f, w2 * vib_m * 0.5f * env, 0.0f);
    }

    /* Camera-facing ribbon tangent & grazing-axis fade (prevents flip pop) */
    float3 to_cam = cam_pos - wp;
    float  cam_d  = max(length(to_cam), 1e-3f);
    float3 vdir   = to_cam / cam_d;
    float3 side_raw = cross(axis, vdir);
    float  sin_ang  = length(side_raw);
    float3 side     = (sin_ang > 1e-3f) ? (side_raw / sin_ang) : float3(1.0f, 0.0f, 0.0f);
    float  axis_fade = smoothstep(0.04f, 0.22f, sin_ang);
    float  cam_near  = smoothstep(1.2f, 4.0f, cam_d);

    /* Keep thin distant relic pillars at least ~1.2 px wide to prevent aliasing */
    float min_hw = wb_meters_per_px(frame, cam_d) * 1.25f;
    float w_draw = max(half_w, min_hw);
    float w_att  = half_w / w_draw;

    wp += side * (side_sign * w_draw);

    float4x4 vp = wb_mat4(frame.view_proj);
    o.pos     = vp * float4(wp, 1.0f);
    o.uv      = float2(s, side_sign);
    o.purity  = purity;
    o.beam_t  = beam_t;
    o.gain    = gain * axis_fade * cam_near * w_att;
    o.span_m  = span_m;
    o.phase_f = phase_f;
    o.kind    = kind;
    o.s_phase = s_phase;
    return o;
}

fragment half4 shrine_beam_fs(
    ShrineBeamOut in            [[stage_in]],
    constant VfxFrameGpu& frame [[buffer(0)]],
    constant BowMood& mood      [[buffer(1)]]
) {
    if (in.gain <= 1e-4f) return half4(0.0h);

    float s = saturate(in.uv.x);
    float y = in.uv.y;              /* [-1..+1] */
    float ay = fabs(y);
    float t = frame.time;
    float edge = 1.0f - smoothstep(0.76f, 1.0f, ay);
    float eclipse = saturate(mood.sun_col_eclipse[3]);

    if (in.kind == 0u) {
        /* ---- Braided Tether Chain (Shrine -> Helion Orrery) ---- */
        float dist_m = s * in.span_m;
        float end_fade = smoothstep(0.0f, 0.035f, s) * (1.0f - smoothstep(0.955f, 1.0f, s));

        /* 3 tight counter-braided helical energy strands siphoning upward to the Orrery */
        float twist = dist_m * 0.78f - t * 3.2f + in.phase_f;
        float y0 = 0.25f * sin(twist);
        float y1 = 0.25f * sin(twist + 2.094395f);
        float y2 = 0.25f * sin(twist + 4.188790f);
        float z0 = 0.5f + 0.5f * cos(twist);
        float z1 = 0.5f + 0.5f * cos(twist + 2.094395f);
        float z2 = 0.5f + 0.5f * cos(twist + 4.188790f);

        float st0 = exp2(-118.0f * (y - y0) * (y - y0)) * (0.48f + 0.72f * z0);
        float st1 = exp2(-118.0f * (y - y1) * (y - y1)) * (0.48f + 0.72f * z1);
        float st2 = exp2(-118.0f * (y - y2) * (y - y2)) * (0.48f + 0.72f * z2);
        float braid = st0 + st1 + st2;

        /* Interlocking taut chain-link cadence + dual animated energy-pulse flow */
        float link_wave = 0.52f + 0.48f * cos(dist_m * 2.55f - t * 1.8f + in.phase_f);
        float siphon    = pow(max(0.5f + 0.5f * sin(dist_m * 0.28f - t * 5.6f + in.phase_f), 1e-4f), 6.0f);
        float pulse2    = pow(max(0.5f + 0.5f * sin(dist_m * 0.62f - t * 8.8f + in.phase_f * 1.7f), 1e-4f), 8.0f);
        float flow_p    = siphon * 0.85f + pulse2 * 0.55f;
        float n         = wb_noise2(float2(dist_m * 0.35f - t * 1.9f, y * 2.8f + in.phase_f));

        float core = exp2(-58.0f * ay * ay);
        float halo = exp2(-4.8f * ay * ay) * (0.55f + 0.45f * n);

        /* Corrupted: sharp braided blood-crimson / molten-amber core (avoids AgX salmon wash) */
        float3 c_corrupt = kColBloodDeep * (halo * 0.42f)
                         + kColBloodCrim * (braid * link_wave * 0.78f + core * 0.48f)
                         + kColDarkAmber * (braid * (0.25f + 0.55f * n) * 0.28f)
                         + kColMagmaEmber * (core * (0.22f + flow_p * 0.85f) + braid * flow_p * 0.42f);
        float a_corrupt = saturate((exp2(-14.0f * ay * ay) * 0.34f + braid * 0.14f)
                                   * link_wave * (1.0f - 0.30f * eclipse));

        /* Purified / Eclipse-locked: radiant warm pale-gold braided sunstring */
        float3 c_pure = kColPaleGold * (halo * 0.48f + braid * 0.72f)
                      + kColSunGold  * (braid * 0.55f + siphon * core * 0.85f)
                      + kColIvoryHot * (core * 0.78f);

        float p = in.purity;
        /* During PURIFYING, sweep a blazing sunlight-gold lance up along beam_t */
        float lance_glow = 0.0f;
        if (in.s_phase == SHRINE_PHASE_PURIFYING) {
            float head = clamp(in.beam_t, 0.0f, 1.0f);
            float behind = 1.0f - smoothstep(head - 0.06f, head + 0.02f, s);
            p = max(p, behind);
            float d_head = (s - head) * 14.0f;
            lance_glow = exp2(-d_head * d_head) * (core * 2.4f + halo * 0.9f);
        }

        float3 rgb = mix(c_corrupt, c_pure, p) + kColIvoryHot * lance_glow;
        float  a   = mix(a_corrupt, 0.0f, p);

        /* Soft anchor-socket flare at shrine crystal (s=0) & Orrery (s=1) */
        float sock = (exp2(-36.0f * s) + exp2(-32.0f * (1.0f - s))) * exp2(-6.0f * ay * ay);
        rgb += mix(kColMagmaEmber, kColIvoryHot, p) * (sock * 0.65f);

        float mask = edge * end_fade * in.gain;
        rgb = clamp(rgb * mask, 0.0f, 24.0f);
        a   = saturate(a * mask);
        return half4(half3(rgb), half(a));
    }

    if (in.kind == 1u) {
        /* ---- Shrine Vertical Sky-Pillar / Purified Beacon ---- */
        float base_in  = smoothstep(0.0f, 0.06f, s);
        float sky_out  = pow(max(1.0f - s, 1e-4f), mix(1.65f, 1.35f, in.purity));
        float n0 = wb_noise2(float2(s * 7.5f - t * 0.55f, y * 3.0f + in.phase_f));
        float n1 = wb_noise2(float2(s * 15.0f - t * 1.15f, y * 6.5f - in.phase_f));
        float shimmer = 0.72f + 0.28f * (0.6f * n0 + 0.4f * n1);

        /* Delicate rising vertical filaments inside the pillar */
        float fil = 0.5f + 0.5f * sin(y * 14.0f + sin(s * 5.0f - t * 0.9f + in.phase_f) * 1.4f);
        fil = fil * fil * exp2(-5.5f * ay * ay);

        float core = exp2(-52.0f * ay * ay);
        float mid  = exp2(-8.8f * ay * ay);
        float halo = exp2(-2.5f * ay * ay);

        float pulse = 0.88f + 0.12f * sin(t * 1.9f + in.phase_f);

        /* Unlit: deep smoldering blood-crimson / molten-amber waypoint pillar */
        float3 c_unlit = kColBloodDeep * (mid * 0.42f + halo * 0.16f)
                       + kColBloodCrim * (core * 0.38f + mid * 0.16f)
                       + kColDarkAmber * (core * 0.28f + fil * 0.14f)
                       + kColMagmaEmber * (core * 0.18f * (1.0f - s));

        /* Purified: crisp delicate golden-ivory core + soft ethereal low-alpha outer glow */
        float3 c_lit = kColPaleGold * (mid * 0.22f + halo * 0.08f + fil * 0.14f)
                     + kColSunGold  * (core * 0.42f + mid * 0.12f)
                     + kColIvoryHot * (core * 0.30f * (0.45f + 0.55f * (1.0f - s)));

        /* Subtle soft base bloom where pillar meets the shrine altar */
        float base_bloom = exp2(-22.0f * s) * exp2(-4.5f * ay * ay);
        float3 rgb = mix(c_unlit, c_lit, in.purity) * (shimmer * pulse)
                   + mix(kColBloodCrim * 0.65f, kColSunGold, in.purity) * (base_bloom * 0.34f);

        float mask = edge * base_in * sky_out * in.gain;
        return half4(half3(clamp(rgb * mask, 0.0f, 9.5f)), 0.0h);
    }

    /* ---- Unclaimed Relic Delicate Vertical Discovery Pillar ---- */
    float base_in = smoothstep(0.0f, 0.08f, s);
    float top_out = (1.0f - s) * (1.0f - s);
    float breath  = 0.72f + 0.28f * sin(t * 2.4f + in.phase_f);
    float wisp    = 0.65f + 0.35f * sin(s * 18.0f - t * 3.1f + in.phase_f);

    float core = exp2(-48.0f * ay * ay);
    float halo = exp2(-4.2f * ay * ay);
    float spark = exp2(-28.0f * (s - 0.06f) * (s - 0.06f)) * exp2(-10.0f * ay * ay);

    float3 rgb = (kColIvoryHot * (core * 0.75f + spark * 0.85f)
                + kColPaleGold * (halo * 0.34f * wisp))
               * (edge * base_in * top_out * breath * in.gain);
    return half4(half3(clamp(rgb, 0.0f, 10.0f)), 0.0h);
}

/* ============================================================================
 * 2. Guiding-Wind Ribbons (Ghost of Tsushima-style ivory-gold streams)
 * ============================================================================ */

struct WindGuideOut {
    float4 pos   [[position]];
    float2 uv;   /* x = along ribbon [0=tail .. 1=head], y = across [-1..+1] */
    float  alpha;
    float  seed_f;
};

vertex WindGuideOut wind_guide_vs(
    uint vid                           [[vertex_id]],
    uint iid                           [[instance_id]],
    constant VfxFrameGpu& frame        [[buffer(0)]],
    constant BowMood& mood             [[buffer(1)]],
    constant WbWindGuideParams& params [[buffer(2)]]
) {
    WindGuideOut o;
    o.pos    = kWbCulledPos;
    o.uv     = float2(0.0f);
    o.alpha  = 0.0f;
    o.seed_f = 0.0f;

    if (params.intensity <= 1e-4f) return o;

    uint flags = params.flags_seed & 0xFFu;
    uint seed  = (params.flags_seed >> 8u) ^ (iid * 2654435761u + 0x9E3779B9u);
    float r0 = wb_u01(wb_pcg(seed + 1u));
    float r1 = wb_u01(wb_pcg(seed + 2u));
    float r2 = wb_u01(wb_pcg(seed + 3u));
    float r3 = wb_u01(wb_pcg(seed + 4u));

    float dur   = (params.duration > 0.1f) ? params.duration : 2.6f;
    float speed = (params.speed > 0.5f) ? params.speed : 22.0f;
    bool  cont  = ((flags & WB_WIND_FLAG_CONTINUOUS) != 0u) || (params.age < 0.0f);

    float delay = r0 * 0.42f;
    float local_t = cont
        ? fract((frame.time * 0.36f) + r0) * (dur + 0.45f)
        : (params.age - delay);
    if (local_t <= 0.0f || local_t >= dur) return o;

    float life_u = local_t / dur;
    float life_env = smoothstep(0.0f, 0.18f, life_u) * (1.0f - smoothstep(0.72f, 1.0f, life_u));

    float3 orig = float3(params.origin_x, params.origin_y, params.origin_z);
    float3 targ = float3(params.target_x, params.target_y, params.target_z);
    float3 delta = targ - orig;
    float  total_d = length(delta.xz);
    if (total_d < 1.5f) return o;

    float3 fwd   = float3(delta.x / total_d, 0.0f, delta.z / total_d);
    float3 right = float3(-fwd.z, 0.0f, fwd.x);

    uint segs = (params.ribbon_segs >= 4u) ? min(params.ribbon_segs, 96u) : 24u;
    uint row  = min(vid >> 1u, segs);
    float u   = float(row) / float(segs); /* 0 = tail, 1 = head */
    float side_sign = ((vid & 1u) == 0u) ? -1.0f : 1.0f;

    /* Each ribbon is a 9..15 m graceful streak racing along the corridor */
    float rib_len  = mix(9.5f, 15.5f, r1);
    float max_run  = min(total_d, speed * dur * 0.92f);
    float head_d   = -2.5f + life_u * (max_run + rib_len * 0.65f);
    float d_along  = head_d - (1.0f - u) * rib_len;

    /* Evaluate point & slightly-ahead point for smooth analytic tangent */
    float lat_base = (r2 * 2.0f - 1.0f) * 6.5f;
    float h_base   = mix(1.4f, 3.8f, r3); /* §3.4: 1.4..3.8 m above ground */
    float ph       = r1 * kWbTau + float(iid) * 1.13f;
    float swirl    = 0.35f + 0.45f * saturate(mood.foliage_tint_swirl[3]);
    float t_anim   = frame.time;

    auto eval_pt = [&](float d) -> float3 {
        float frac_d = saturate(d / max(total_d, 1.0f));
        /* Converge gently toward the shrine as the ribbon flies forward */
        float spread = mix(1.0f, 0.35f, frac_d);
        float wave_x = sin(d * 0.14f - t_anim * 2.2f + ph) * (1.85f + 0.9f * r2)
                     + cos(d * 0.29f - t_anim * 3.4f + ph * 1.7f) * 0.55f * swirl;
        float wave_y = sin(d * 0.17f - t_anim * 1.8f + ph * 0.8f) * 0.72f
                     + sin(frac_d * M_PI_F) * 1.65f;
        float base_y = mix(orig.y, targ.y, smoothstep(0.0f, 1.0f, frac_d));
        float y = max(base_y + h_base + wave_y, frame.water_y + 0.85f);
        return float3(orig.x, 0.0f, orig.z)
             + fwd * d
             + right * ((lat_base + wave_x) * spread)
             + float3(0.0f, y, 0.0f);
    };

    float3 wp  = eval_pt(d_along);
    float3 wp2 = eval_pt(d_along + 0.35f);
    float3 tan_v = wb_safe_norm(wp2 - wp, fwd);

    float3 cam_pos = float3(frame.cam_x, frame.cam_y, frame.cam_z);
    float3 to_cam  = cam_pos - wp;
    float  cam_d   = max(length(to_cam), 1e-3f);
    float3 side    = wb_safe_norm(cross(tan_v, to_cam / cam_d), float3(0.0f, 1.0f, 0.0f));

    /* Graceful tapered silk width (broadest slightly behind the head) */
    float taper = sin(pow(max(u, 1e-4f), 0.72f) * M_PI_F);
    float half_w = mix(0.09f, 0.22f, r3) * (0.18f + 0.82f * taper);
    float min_hw = wb_meters_per_px(frame, cam_d) * 0.9f;
    float w_draw = max(half_w, min_hw);
    float w_att  = half_w / w_draw;

    /* Fade smoothly near camera and behind start / past target */
    float near_f = smoothstep(1.4f, 3.8f, cam_d);
    float end_f  = smoothstep(-3.0f, 1.0f, d_along) * (1.0f - smoothstep(total_d - 3.0f, total_d + 1.0f, d_along));

    wp += side * (side_sign * w_draw);

    float4x4 vp = wb_mat4(frame.view_proj);
    o.pos    = vp * float4(wp, 1.0f);
    o.uv     = float2(u, side_sign);
    o.alpha  = params.intensity * life_env * near_f * end_f * w_att * wb_vfx_gain(mood);
    o.seed_f = r0 * 17.0f + float(iid) * 3.1f;
    return o;
}

fragment half4 wind_guide_fs(
    WindGuideOut in             [[stage_in]],
    constant VfxFrameGpu& frame [[buffer(0)]]
) {
    if (in.alpha <= 1e-4f) return half4(0.0h);

    float u  = saturate(in.uv.x);
    float y  = in.uv.y;
    float ay = fabs(y);
    float t  = frame.time;

    /* Silky head-to-tail envelope */
    float along = smoothstep(0.0f, 0.42f, u) * (1.0f - smoothstep(0.84f, 1.0f, u));
    float edge  = 1.0f - smoothstep(0.62f, 1.0f, ay);

    /* Dual fine parallel wind-silk filaments + scrolling wispy erosion */
    float n = wb_noise2(float2(u * 6.5f - t * 3.8f, y * 2.2f + in.seed_f));
    float strand_a = exp2(-18.0f * (y - 0.22f * sin(u * 9.0f + in.seed_f)) *
                                   (y - 0.22f * sin(u * 9.0f + in.seed_f)));
    float strand_b = exp2(-26.0f * (y + 0.30f * cos(u * 7.0f - in.seed_f)) *
                                   (y + 0.30f * cos(u * 7.0f - in.seed_f))) * 0.65f;
    float body = exp2(-4.5f * ay * ay) * 0.35f;

    float wisp = smoothstep(0.18f * (1.0f - u), 0.72f, n + 0.32f * u);
    float m = (strand_a + strand_b + body) * edge * along * wisp * in.alpha;

    /* Translucent alabaster-ivory leading into warm pale sunlight-gold */
    float3 col = mix(kColPaleGold * 0.62f, kColAlabaster * 1.95f, saturate(0.35f + 0.65f * u));
    float3 rgb = clamp(col * m, 0.0f, 8.0f);
    float  a   = saturate(m * 0.22f); /* gentle PMA veil so it reads on bright sky */
    return half4(half3(rgb), half(a));
}

/* ============================================================================
 * 3. Allied Dawn-Army Arcing Arrow Volleys (Stateless Parabolic Salvos)
 * ============================================================================ */

struct AllyVolleyOut {
    float4 pos   [[position]];
    float2 uv;   /* x = along arrow [0=tail .. 1=head], y = across [-1..+1] */
    float  gain;
    float  flash; /* launch/impact glint [0..1] */
    float  warm;  /* subtle per-arrow gold-to-ivory tint shift */
};

vertex AllyVolleyOut ally_volley_vs(
    uint vid                        [[vertex_id]],
    uint iid                        [[instance_id]],
    constant VfxFrameGpu& frame     [[buffer(0)]],
    constant BowMood& mood          [[buffer(1)]],
    constant WbVolleyParams& params [[buffer(2)]]
) {
    AllyVolleyOut o;
    o.pos   = kWbCulledPos;
    o.uv    = float2(0.0f);
    o.gain  = 0.0f;
    o.flash = 0.0f;
    o.warm  = 0.5f;

    if (params.intensity <= 1e-4f) return o;

    uint n_salvos = max(params.salvo_count, 1u);
    uint per_sal  = (params.arrows_per_salvo > 0u) ? params.arrows_per_salvo : 128u;
    uint salvo_id = (iid / per_sal) % n_salvos;
    uint slot_id  = iid % per_sal;
    if (iid >= n_salvos * per_sal) return o;

    float period   = (params.salvo_period > 0.4f) ? params.salvo_period : 4.2f;
    float flight_s = clamp((params.flight_s > 0.25f) ? params.flight_s : 2.15f, 0.25f, period * 0.92f);
    float tail_len = (params.tail_len > 0.2f) ? params.tail_len : 4.2f;

    /* Stagger overlapping salvos evenly across the period */
    float salvo_off = (float(salvo_id) / float(n_salvos)) * period;
    float t_shift   = frame.time + salvo_off;
    uint  cycle     = (t_shift >= 0.0f) ? uint(floor(t_shift / period)) : 0u;
    float t_in      = t_shift - float(cycle) * period;

    if ((params.flags & WB_VOLLEY_FLAG_SINGLE_SHOT) != 0u && cycle > 0u) return o;

    /* Deterministic per-(cycle, salvo, arrow) hashes */
    uint h0 = wb_pcg(params.seed ^ (cycle * 73856093u) ^ (salvo_id * 19349663u) ^ (slot_id * 83492791u));
    uint h1 = wb_pcg(h0 + 17u);
    uint h2 = wb_pcg(h1 + 31u);
    uint h3 = wb_pcg(h2 + 53u);
    float r_lat = wb_u01(h0);
    float r_dep = wb_u01(h1);
    float r_apx = wb_u01(h2);
    float r_jit = wb_u01(h3);

    /* Rippling volley release across the Dawn Sentinel firing line */
    float line_u = (float(slot_id) + r_lat) / float(max(per_sal, 1u)); /* [0..1] */
    float line_s = line_u * 2.0f - 1.0f;                               /* [-1..+1] */
    float ripple = ((params.flags & WB_VOLLEY_FLAG_CENTER_OUT) != 0u)
                 ? fabs(line_s) : line_u;
    float launch_delay = ripple * 0.48f + r_jit * 0.22f;
    float my_flight    = flight_s * mix(0.88f, 1.14f, r_apx);

    float age = t_in - launch_delay;
    if (age <= 0.0f || age >= my_flight + 0.12f) return o;

    float u_head = age / my_flight;

    /* Compute firing-line and target-zone orthonormal XZ frame */
    float3 src_c = float3(params.src_x, params.src_y, params.src_z);
    float3 dst_c = float3(params.dst_x, params.dst_y, params.dst_z);
    float3 fwd   = wb_safe_norm(float3(dst_c.x - src_c.x, 0.0f, dst_c.z - src_c.z),
                                float3(0.0f, 0.0f, -1.0f));
    float3 right = float3(-fwd.z, 0.0f, fwd.x);

    float src_hw = (params.src_half_w > 0.1f) ? params.src_half_w : 26.0f;
    float dst_hw = (params.dst_half_w > 0.1f) ? params.dst_half_w : 32.0f;
    float src_dp = (params.src_depth  > 0.0f) ? params.src_depth  : 6.0f;
    float dst_dp = (params.dst_depth  > 0.0f) ? params.dst_depth  : 16.0f;

    float3 p0 = src_c
              + right * (line_s * src_hw)
              + fwd   * ((r_dep - 0.5f) * src_dp)
              + float3(0.0f, 1.55f, 0.0f); /* bow release height */
    float dst_s = clamp(line_s * 0.85f + (r_jit - 0.5f) * 0.55f, -1.0f, 1.0f);
    float3 p1 = dst_c
              + right * (dst_s * dst_hw)
              + fwd   * ((wb_u01(wb_pcg(h3 + 7u)) - 0.5f) * dst_dp);

    float a_min = (params.apex_min > 0.5f) ? params.apex_min : 14.0f;
    float a_max = max((params.apex_max > a_min) ? params.apex_max : 25.0f, a_min + 0.5f);
    float apex  = mix(a_min, a_max, r_apx);

    float chord = max(length(p1 - p0), 4.0f);
    float approx_arc = chord + 1.35f * apex;
    float du_tail = clamp(tail_len * mix(0.82f, 1.25f, r_dep) / approx_arc, 0.03f, 0.22f);

    /* 5-segment curved ribbon (12 verts) hugging the exact parabolic arc */
    const uint kSegs = 5u;
    uint  row = min(vid >> 1u, kSegs);
    float s   = float(row) / float(kSegs); /* 0 = tail, 1 = arrowhead */
    float side_sign = ((vid & 1u) == 0u) ? -1.0f : 1.0f;

    float u = clamp(u_head - (1.0f - s) * du_tail, 0.0f, 1.0f);

    /* Parabolic trajectory: P(u) = lerp(p0, p1, u) + (0, 4*apex*u*(1-u), 0) */
    float3 wp  = mix(p0, p1, u) + float3(0.0f, 4.0f * apex * u * (1.0f - u), 0.0f);
    float3 vel = (p1 - p0)      + float3(0.0f, 4.0f * apex * (1.0f - 2.0f * u), 0.0f);
    float3 tan_v = wb_safe_norm(vel, fwd);

    float3 cam_pos = float3(frame.cam_x, frame.cam_y, frame.cam_z);
    float3 to_cam  = cam_pos - wp;
    float  cam_d   = max(length(to_cam), 1e-3f);
    float3 side    = wb_safe_norm(cross(tan_v, to_cam / cam_d), float3(0.0f, 1.0f, 0.0f));

    /* Razor-sharp tapered golden arrow (~45% sleeker, clamped max screen width, near-cam fade) */
    float impact_t = saturate((u_head - 0.96f) / 0.10f);
    float half_w   = mix(0.013f, 0.082f, s * s) * (1.0f + 0.50f * impact_t * s);
    float mpp      = wb_meters_per_px(frame, cam_d);
    float min_hw   = mpp * mix(0.45f, 0.95f, s);
    float max_hw   = mpp * mix(1.35f, 3.40f, s);
    float w_draw   = clamp(half_w, min_hw, max_hw);
    float w_att    = (w_draw > half_w) ? clamp(half_w / w_draw, 0.35f, 1.0f) : 1.0f;
    float cam_fade = smoothstep(0.8f, 4.0f, cam_d);

    float birth_f  = smoothstep(0.0f, 0.05f, u_head);
    float death_f  = 1.0f - smoothstep(1.0f, 1.0f + 0.12f / my_flight, u_head);
    float launch_g = exp2(-60.0f * u_head);
    float impact_g = exp2(-90.0f * (u_head - 1.0f) * (u_head - 1.0f));

    wp += side * (side_sign * w_draw);

    float4x4 vp = wb_mat4(frame.view_proj);
    o.pos   = vp * float4(wp, 1.0f);
    o.uv    = float2(s, side_sign);
    o.gain  = params.intensity * birth_f * death_f * cam_fade * w_att * wb_vfx_gain(mood);
    o.flash = saturate(launch_g * 0.7f + impact_g * 1.15f);
    o.warm  = r_lat;
    return o;
}

fragment half4 ally_volley_fs(AllyVolleyOut in [[stage_in]]) {
    if (in.gain <= 1e-4f) return half4(0.0h);

    float s  = saturate(in.uv.x); /* 0 = tail, 1 = arrowhead */
    float ay = fabs(in.uv.y);

    float core = exp2(-28.0f * ay * ay);
    float halo = exp2(-5.4f * ay * ay);
    float edge = 1.0f - smoothstep(0.72f, 1.0f, ay);

    /* Tapered streak + razor-bright blazing golden arrowhead tip */
    float tail_env = pow(max(s, 1e-4f), 1.95f) * (1.0f - smoothstep(0.96f, 1.0f, s));
    float head_tip = exp2(-50.0f * (s - 0.91f) * (s - 0.91f));

    float3 tail_col = mix(kColDarkAmber, kColSunGold, s);
    float3 body_col = mix(kColSunGold, kColPaleGold, in.warm * 0.45f);
    float3 rgb = tail_col * (halo * tail_env * 0.46f)
               + body_col * (core * tail_env * 1.15f)
               + kColIvoryHot * ((core * head_tip * 1.12f) + (halo * head_tip * in.flash * 0.52f));

    rgb = clamp(rgb * (edge * in.gain), 0.0f, 13.5f);
    return half4(half3(rgb), 0.0h);
}

/* ============================================================================
 * 4. Hero Prop Shader (leyline_shrine, lore_monolith, resonance_pylon)
 * ============================================================================ */

struct HeroPropOut {
    float4 pos        [[position]];
    float3 wp;
    float3 wn;
    float3 lp;
    float3 pivot_wp;
    float2 uv;
    float  ao;
    float  purity;
    float  pulse;
    uint   color_rgba8 [[flat]];
    uint   meta        [[flat]]; /* mat_id:8 | part_id:8 | emiss_u8:8 | flags:8 */
    uint   inst_info   [[flat]]; /* kind:8 | flags:8 | seed:16 */
};

inline float wb_prop_pivot_y(WbHeroPropInst inst) {
    if (inst.pivot_y > 0.01f) return inst.pivot_y;
    if (inst.kind == WB_PROP_KIND_PYLON) return 2.1f;
    return 4.2f; /* leyline_shrine crystal & astrolabe ring center */
}

inline void wb_hero_prop_transform(
    WbHeroPropVert v,
    WbHeroPropInst inst,
    float time,
    thread float3& out_wp,
    thread float3& out_wn,
    thread float3& out_lp,
    thread float3& out_pivot_wp
) {
    uint  part_id = (v.meta >> 8u) & 0xFFu;
    float scale   = (inst.scale > 0.001f) ? inst.scale : 1.0f;
    float purity  = saturate(inst.purity);
    float pulse   = clamp(inst.pulse, 0.0f, 2.0f);
    bool  broken  = (inst.flags & WB_PROP_FLAG_BROKEN) != 0u;
    bool  active  = (inst.flags & WB_PROP_FLAG_ACTIVE) != 0u;
    float phase   = float(inst.seed & 0xFFu) * 0.02454369f; /* [0..2pi) */
    float piv_y   = wb_prop_pivot_y(inst);

    float3 lp = float3(v.px, v.py, v.pz);
    float3 ln = wb_safe_norm(float3(v.nx, v.ny, v.nz), float3(0.0f, 1.0f, 0.0f));
    float3 p  = lp;
    float3 n  = ln;

    float spd_mult = broken ? 0.0f : (mix(0.75f, 1.25f, purity) * (active ? 1.65f : 1.0f) + pulse * 0.45f);

    if (part_id == 1u) {
        /* Floating crystal: bob + continuous Y-spin + gentle tilt precession */
        float3 piv = float3(0.0f, piv_y, 0.0f);
        float  bob_amp = (inst.kind == WB_PROP_KIND_PYLON) ? 0.11f : 0.24f;
        float  bob = broken ? -bob_amp * 0.8f
                            : sin(time * (1.75f * spd_mult) + phase) * bob_amp;
        /* Subtle tense tremor when corrupted; serene glide when purified */
        float  trem = broken ? 0.0f : (1.0f - purity) * 0.022f * sin(time * 17.0f + phase * 3.0f);
        float  spin = time * (0.68f * spd_mult) + phase;
        float  tilt = 0.075f * sin(time * 0.95f + phase);
        float3x3 R  = wb_rot_y(spin) * wb_rot_z(tilt);
        p = piv + R * (lp - piv) + float3(trem, bob, -trem * 0.7f);
        n = R * ln;
    } else if (part_id == 2u) {
        /* Orbiting astrolabe halo ring: counter-rotating gimbal precession */
        float3 piv = float3(0.0f, piv_y, 0.0f);
        float  bob = broken ? 0.0f : cos(time * (1.35f * spd_mult) + phase) * 0.10f;
        float  ry  = -time * (0.52f * spd_mult) + phase * 1.4f;
        float  rx  = 0.28f * sin(time * (0.41f * spd_mult) + phase);
        float  rz  = 0.22f * cos(time * (0.33f * spd_mult) - phase);
        float3x3 R = wb_rot_y(ry) * wb_rot_x(rx) * wb_rot_z(rz);
        p = piv + R * (lp - piv) + float3(0.0f, bob, 0.0f);
        n = R * ln;
    }

    float3x3 Ry = wb_rot_y(inst.yaw);
    float3 base = float3(inst.px, inst.py, inst.pz);
    out_lp       = lp;
    out_wp       = base + (Ry * p) * scale;
    out_wn       = wb_safe_norm(Ry * n, float3(0.0f, 1.0f, 0.0f));
    out_pivot_wp = base + float3(0.0f, piv_y * scale, 0.0f);
}

vertex float4 hero_prop_shadow_vs(
    uint vid                              [[vertex_id]],
    uint iid                              [[instance_id]],
    constant VfxFrameGpu& frame           [[buffer(0)]],
    device const WbHeroPropVert* verts    [[buffer(1)]],
    device const WbHeroPropInst* insts    [[buffer(2)]]
) {
    float3 wp, wn, lp, piv_wp;
    wb_hero_prop_transform(verts[vid], insts[iid], frame.time, wp, wn, lp, piv_wp);
    (void)wn;
    (void)lp;
    (void)piv_wp;
    float4x4 lvp = wb_mat4(frame.light_view_proj);
    return lvp * float4(wp, 1.0f);
}

vertex HeroPropOut hero_prop_vs(
    uint vid                              [[vertex_id]],
    uint iid                              [[instance_id]],
    constant VfxFrameGpu& frame           [[buffer(0)]],
    device const WbHeroPropVert* verts    [[buffer(1)]],
    device const WbHeroPropInst* insts    [[buffer(2)]]
) {
    WbHeroPropVert v    = verts[vid];
    WbHeroPropInst inst = insts[iid];

    float3 wp, wn, lp, piv_wp;
    wb_hero_prop_transform(v, inst, frame.time, wp, wn, lp, piv_wp);

    float4x4 vp = wb_mat4(frame.view_proj);
    HeroPropOut o;
    o.pos         = vp * float4(wp, 1.0f);
    o.wp          = wp;
    o.wn          = wn;
    o.lp          = lp;
    o.pivot_wp    = piv_wp;
    o.uv          = float2(v.u, v.v);
    o.ao          = saturate(v.ao);
    o.purity      = saturate(inst.purity);
    o.pulse       = clamp(inst.pulse, 0.0f, 2.0f);
    o.color_rgba8 = v.color_rgba8;
    o.meta        = v.meta;
    o.inst_info   = (inst.kind & 0xFFu) | ((inst.flags & 0xFFu) << 8u) | ((inst.seed & 0xFFFFu) << 16u);
    return o;
}

inline float wb_shadow_pcf(
    depth2d<float> shadow_tex,
    float4x4 lvp,
    float3 wp,
    float3 n,
    float3 sun_dir
) {
    if (is_null_texture(shadow_tex)) return 1.0f;
    float ndl = saturate(dot(n, sun_dir));
    float3 biased = wp + n * mix(0.055f, 0.015f, ndl);
    float4 lp = lvp * float4(biased, 1.0f);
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
            sum += shadow_tex.sample_compare(kWbShadowCmp, uv + float2(float(dx), float(dy)) * texel, z);
        }
    }
    return sum * (1.0f / 9.0f);
}

inline float wb_ggx_d(float ndh, float rough) {
    float a  = max(rough * rough, 0.02f);
    float a2 = a * a;
    float d  = ndh * ndh * (a2 - 1.0f) + 1.0f;
    return a2 / max(M_PI_F * d * d, 1e-5f);
}

fragment half4 hero_prop_fs(
    HeroPropOut in              [[stage_in]],
    constant VfxFrameGpu& frame [[buffer(0)]],
    constant BowMood& mood      [[buffer(1)]],
    depth2d<float> shadow_tex   [[texture(0)]]
) {
    uint  mat_id   = in.meta & 0xFFu;
    uint  part_id  = (in.meta >> 8u) & 0xFFu;
    float emiss_w  = float((in.meta >> 16u) & 0xFFu) * (1.0f / 255.0f);
    uint  kind     = in.inst_info & 0xFFu;
    uint  iflags   = (in.inst_info >> 8u) & 0xFFu;
    float seed_ph  = float((in.inst_info >> 16u) & 0xFFu) * 0.02454369f;

    bool  broken    = (iflags & WB_PROP_FLAG_BROKEN) != 0u;
    bool  active    = (iflags & WB_PROP_FLAG_ACTIVE) != 0u;
    bool  collected = (iflags & WB_PROP_FLAG_COLLECTED) != 0u;

    float3 vcol_srgb = float3(
        float( in.color_rgba8         & 0xFFu),
        float((in.color_rgba8 >>  8u) & 0xFFu),
        float((in.color_rgba8 >> 16u) & 0xFFu)
    ) * (1.0f / 255.0f);
    float v_rough = float((in.color_rgba8 >> 24u) & 0xFFu) * (1.0f / 255.0f);
    float3 vcol   = wb_srgb_to_lin(vcol_srgb);

    float3 cam_pos = float3(frame.cam_x, frame.cam_y, frame.cam_z);
    float3 n = wb_safe_norm(in.wn, float3(0.0f, 1.0f, 0.0f));
    float3 v = wb_safe_norm(cam_pos - in.wp, float3(0.0f, 0.0f, 1.0f));
    float  t = frame.time;

    /* Procedural triplanar-lite micro-grain & subtle normal perturbation */
    float2 g_uv = (fabs(n.y) > 0.65f) ? in.lp.xz : float2(in.lp.x + in.lp.z, in.lp.y);
    float  gr0  = wb_fbm2(g_uv * 2.8f + in.uv * 0.75f);
    float  grx  = wb_noise2((g_uv + float2(0.04f, 0.0f)) * 5.6f);
    float  gry  = wb_noise2((g_uv + float2(0.0f, 0.04f)) * 5.6f);
    float3 tvec = wb_safe_norm(cross((fabs(n.y) < 0.9f) ? float3(0.0f, 1.0f, 0.0f) : float3(1.0f, 0.0f, 0.0f), n),
                               float3(1.0f, 0.0f, 0.0f));
    float3 bvec = cross(n, tvec);
    float  bump_s = (mat_id == 0u) ? 0.22f : ((mat_id == 1u) ? 0.12f : 0.08f);
    float3 nb = wb_safe_norm(n - (tvec * (grx - gr0) + bvec * (gry - gr0)) * bump_s, n);

    float purity = in.purity;
    if (kind == WB_PROP_KIND_MONOLITH && collected) purity = 1.0f;
    float3 energy_col = wb_corrupt_to_gold(purity);
    float  heart = 0.84f + 0.16f * sin(t * (active ? 3.8f : 2.1f) + seed_ph);
    float  em_gain = broken ? 0.08f : ((active ? 1.45f : 1.0f) * (1.0f + 1.35f * in.pulse));

    float3 albedo   = vcol;
    float3 f0       = float3(0.04f);
    float  metallic = 0.0f;
    float  rough    = clamp((v_rough > 0.02f) ? v_rough : 0.75f, 0.12f, 0.97f);
    float3 emit     = float3(0.0f);

    if (mat_id == 0u) {
        /* Weathered carved stone / ashlar: soot-warmed when corrupt -> alabaster-lit when pure */
        float3 stone_tint = mix(float3(0.76f, 0.68f, 0.66f), float3(1.18f, 1.12f, 0.98f), purity);
        albedo = vcol * stone_tint * (0.78f + 0.42f * gr0);
        rough  = clamp(rough * (0.92f + 0.16f * gr0), 0.68f, 0.96f);
        f0     = float3(0.04f);
    } else if (mat_id == 1u) {
        /* Burnished antique bronze / hammered gold */
        float3 br_corrupt = mix(vcol, kColBronze * 0.62f, 0.45f);
        float3 br_pure    = mix(vcol, float3(0.92f, 0.68f, 0.26f), 0.55f);
        albedo   = mix(br_corrupt, br_pure, purity) * (0.86f + 0.28f * gr0);
        metallic = 0.86f;
        rough    = clamp(mix(0.42f, 0.26f, purity) + (gr0 - 0.5f) * 0.14f, 0.18f, 0.55f);
        f0       = albedo;
    } else if (mat_id == 2u) {
        /* Velvet moss: slightly ashy when corrupt -> warm sunlit olive when pure */
        float3 moss_tint = mix(float3(0.72f, 0.64f, 0.56f), float3(1.12f, 1.18f, 0.86f), purity);
        albedo = vcol * moss_tint * (0.82f + 0.36f * gr0);
        rough  = clamp(rough, 0.86f, 0.97f);
        f0     = float3(0.025f);
    } else if (mat_id == 3u) {
        /* Crystal & engraved runes — STRICTLY OVERRIDE baked vertex RGB (NO cyan!).
         * Corrupted = blood-crimson / molten magma-ember; Purified = radiant antique-gold. */
        float ndv_c = saturate(dot(nb, v));
        float fres  = pow(max(1.0f - ndv_c, 1e-4f), 2.6f);
        float vein  = 0.5f + 0.5f * sin(in.lp.y * 5.2f - t * 2.4f + gr0 * 4.5f + seed_ph);
        vein = vein * vein;

        float3 alb_corrupt = float3(0.08f, 0.003f, 0.002f);
        float3 alb_pure    = float3(0.68f, 0.48f,  0.18f);
        albedo   = mix(alb_corrupt, alb_pure, purity);
        metallic = mix(0.06f, 0.25f, purity);
        rough    = clamp(mix(0.24f, 0.14f, purity) + 0.08f * gr0, 0.10f, 0.36f);
        f0       = mix(float3(0.032f, 0.006f, 0.003f), float3(0.24f, 0.18f, 0.08f), purity);

        float  ew      = max(emiss_w, 0.45f);
        float  part_b  = (part_id == 1u) ? 1.25f : 0.95f;
        /* Deep blood-crimson core + smoldering molten-ember veins (stays rich under AgX, never salmon-pink) */
        float3 deep_crim = float3(1.12f, 0.014f, 0.002f);
        float3 hot_ember = float3(2.85f, 0.32f,  0.010f);
        float3 emit_c    = deep_crim * (0.34f + 0.78f * vein + 0.26f * ndv_c)
                         + hot_ember * (0.24f * fres + 0.52f * vein * vein);
        float3 emit_p    = energy_col * (0.55f + 0.75f * vein)
                         + kColIvoryHot * (0.35f * fres + 0.30f * vein * vein);
        emit = mix(emit_c * 0.72f, emit_p, smoothstep(0.0f, 1.0f, purity))
             * (ew * part_b * heart * em_gain);
    } else {
        /* mat_id == 4: dark carved basalt / forged iron */
        albedo   = mix(kColObsidian * 2.2f, vcol, 0.65f) * (0.85f + 0.30f * gr0);
        metallic = 0.42f;
        rough    = clamp(rough, 0.38f, 0.65f);
        f0       = mix(float3(0.05f), albedo, metallic);
    }

    /* Storm-Twilight wetness on upward-facing porous surfaces */
    float wet = saturate(mood.world_fx[2]) * saturate(nb.y * 0.75f + 0.25f) * (1.0f - metallic);
    if (mat_id != 3u && wet > 0.001f) {
        albedo *= mix(1.0f, 0.68f, wet);
        rough   = mix(rough, 0.18f, wet * 0.65f);
    }

    /* Mood lighting (with safe Golden Hour fallback if mood is zeroed) */
    float3 sun_dir = float3(mood.sun_dir_disc[0], mood.sun_dir_disc[1], mood.sun_dir_disc[2]);
    if (dot(sun_dir, sun_dir) < 1e-4f) sun_dir = float3(frame.sun_x, frame.sun_y, frame.sun_z);
    sun_dir = wb_safe_norm(sun_dir, float3(0.360f, 0.250f, -0.899f));

    float3 sun_col = float3(mood.sun_col_eclipse[0], mood.sun_col_eclipse[1], mood.sun_col_eclipse[2]);
    if (dot(sun_col, sun_col) < 1e-5f) sun_col = float3(3.25f, 1.98f, 0.92f);
    float3 hemi_sky = float3(mood.amb_sky_gtao[0], mood.amb_sky_gtao[1], mood.amb_sky_gtao[2]);
    float3 hemi_gnd = float3(mood.amb_gnd_ibl[0],  mood.amb_gnd_ibl[1],  mood.amb_gnd_ibl[2]);
    if (dot(hemi_sky, hemi_sky) < 1e-5f) hemi_sky = float3(0.18f, 0.25f, 0.48f);
    if (dot(hemi_gnd, hemi_gnd) < 1e-5f) hemi_gnd = float3(0.20f, 0.14f, 0.085f);
    float3 rim_col = float3(mood.rim_col_str[0], mood.rim_col_str[1], mood.rim_col_str[2]);
    float  rim_str = (mood.rim_col_str[3] > 0.0f) ? mood.rim_col_str[3] : 0.18f;

    float4x4 lvp = wb_mat4(frame.light_view_proj);
    float sh = wb_shadow_pcf(shadow_tex, lvp, in.wp, n, sun_dir);

    float  ndv = max(dot(nb, v), 1e-3f);
    float3 F_v = f0 + (1.0f - f0) * pow(max(1.0f - saturate(ndv), 1e-4f), 5.0f);
    float3 kd  = (1.0f - metallic) * (1.0f - F_v);

    /* Directional sun (GGX + Lambert, matching vfx_orrery_opaque_fs convention) */
    float3 h_s   = wb_safe_norm(sun_dir + v, nb);
    float  ndl_s = saturate(dot(nb, sun_dir));
    float  ndh_s = saturate(dot(nb, h_s));
    float  vdh_s = saturate(dot(v, h_s));
    float3 F_s   = f0 + (1.0f - f0) * pow(max(1.0f - vdh_s, 1e-4f), 5.0f);
    float  D_s   = wb_ggx_d(ndh_s, rough);
    float3 lit_sun = sun_col * (kd * albedo * ndl_s + F_s * (D_s * ndl_s * 0.30f))
                   * mix(0.08f, 1.0f, sh);

    /* Local bounce light from the prop's own floating crystal onto stone/bronze */
    float3 lit_local = float3(0.0f);
    if (mat_id != 3u && kind != WB_PROP_KIND_MONOLITH && !broken) {
        float3 to_c = in.pivot_wp - in.wp;
        float  d2   = max(dot(to_c, to_c), 0.35f);
        float3 lc   = to_c * rsqrt(d2);
        float  ndl_c = saturate(dot(nb, lc));
        float  att  = ((kind == WB_PROP_KIND_SHRINE) ? 5.5f : 1.8f) / (d2 + 1.2f);
        float3 h_c  = wb_safe_norm(lc + v, nb);
        float  D_c  = wb_ggx_d(saturate(dot(nb, h_c)), rough);
        lit_local   = energy_col * (att * heart * em_gain * 0.55f)
                    * (kd * albedo * ndl_c + F_v * (D_c * ndl_c * 0.22f));
    }

    /* Hemisphere ambient + simple glossy sky reflection + mood rim */
    float  ao   = mix(0.28f, 1.0f, in.ao);
    float3 hemi = mix(hemi_gnd, hemi_sky, saturate(nb.y * 0.5f + 0.5f));
    float3 rvec = reflect(-v, nb);
    float3 env  = mix(hemi_gnd * 1.4f, hemi_sky * 1.9f, saturate(rvec.y * 0.5f + 0.5f))
                + sun_col * (pow(max(saturate(dot(rvec, sun_dir)), 1e-4f), 10.0f) * 0.38f);
    /* Suppress cool-blue sky reflection/rim on corrupted crimson crystals so AgX stays blood-crimson */
    float  crys_env_w = (mat_id == 3u) ? mix(0.18f, 1.0f, purity) : 1.0f;
    float3 amb  = (kd * albedo * hemi * 1.12f + F_v * env * ((0.35f + 0.65f * (1.0f - rough)) * crys_env_w)) * ao;
    float  rim  = pow(max(1.0f - saturate(ndv), 1e-4f), 3.2f) * saturate(nb.y * 0.5f + 0.5f);
    float3 lit_rim = rim_col * (rim * rim_str * ao * crys_env_w);

    float3 col = amb + lit_sun + lit_local + lit_rim + emit;

    float4 fog = wb_eval_mood_fog(in.wp, cam_pos, sun_dir, mood);
    col = mix(col, fog.rgb, fog.a * 0.85f);

    /* World opaque contract: MUST write _hdrTex.a = 0.0f! */
    return half4(half3(clamp(col, 0.0f, 48.0f)), 0.0h);
}

/* ============================================================================
 * 5. Mood-Driven Atmospheric Weather Motes (16k Stateless Toroidal Volume)
 * ============================================================================ */

struct WeatherMoteOut {
    float4 pos     [[position]];
    float2 uv;     /* [-1..+1] quad coordinates */
    float3 color;  /* pre-scaled linear HDR color */
    float  alpha;  /* PMA opacity (0 for pure additive, >0 for ash/petal/rain) */
    uint   species [[flat]]; /* 0=pollen/firefly, 1=ember, 2=rain, 3=petal, 4=ash */
};

vertex WeatherMoteOut weather_mote_vs(
    uint vid                         [[vertex_id]],
    uint iid                         [[instance_id]],
    constant VfxFrameGpu& frame      [[buffer(0)]],
    constant BowMood& mood           [[buffer(1)]],
    constant WbWeatherParams& params [[buffer(2)]]
) {
    WeatherMoteOut o;
    o.pos     = kWbCulledPos;
    o.uv      = float2(0.0f);
    o.color   = float3(0.0f);
    o.alpha   = 0.0f;
    o.species = 0u;

    if (params.intensity <= 1e-4f) return o;

    uint sp = iid & 3u; /* 4 interleaved 4096-mote pools for smooth mood blending */

    float ff      = saturate(mood.ambient_motes[0]);
    float lf      = saturate(mood.ambient_motes[1]);
    float em      = saturate(mood.ambient_motes[2]);
    float pt      = saturate(mood.ambient_motes[3]);
    float rain    = saturate(mood.weather_fx[0]);
    float lflash  = saturate(mood.weather_fx[1]);
    float eclipse = saturate(mood.sun_col_eclipse[3]);

    /* Compute per-species active weight from BowMood (§6C) */
    float w_sp = 0.0f;
    if (sp == 0u) {
        /* Golden Hour pollen + Amber Dusk warm fireflies */
        float golden_base = 0.72f * (1.0f - rain) * (1.0f - eclipse) * (1.0f - 0.55f * pt);
        w_sp = saturate(max(ff, golden_base));
    } else if (sp == 1u) {
        /* Dusk / Eclipse rising glowing embers & drifting charred ash */
        w_sp = saturate(max(em, eclipse * 0.95f));
    } else if (sp == 2u) {
        /* Storm-Twilight angled silver-amber rain streaks */
        w_sp = rain;
    } else {
        /* Radiant Dawn luminous golden petals (+ sparse warm leaf flecks) */
        w_sp = saturate(max(pt, lf * 0.35f));
    }
    if (w_sp < 0.01f) return o;

    uint h0 = wb_pcg(iid * 747796405u + 1337u);
    uint h1 = wb_pcg(h0 + 11u);
    uint h2 = wb_pcg(h1 + 23u);
    uint h3 = wb_pcg(h2 + 37u);
    float r0 = wb_u01(h0);
    float r1 = wb_u01(h1);
    float r2 = wb_u01(h2);
    float r3 = wb_u01(h3);

    /* Smooth density gate so blending moods never pops motes abruptly */
    float gate = smoothstep(r3 - 0.08f, r3 + 0.001f, w_sp);
    if (gate <= 0.005f) return o;

    float bscale = (params.box_scale > 0.1f) ? params.box_scale : 1.0f;
    float mscale = (params.mote_scale > 0.05f) ? params.mote_scale : 1.0f;

    /* §6C: 96x36x96 m toroidal box (tighter 52x28x52 m for crisp rain density) */
    float3 box = ((sp == 2u) ? float3(52.0f, 28.0f, 52.0f) : float3(96.0f, 36.0f, 96.0f)) * bscale;

    float2 wdir = float2(mood.wind_params[0], mood.wind_params[1]);
    float  wlen = length(wdir);
    wdir = (wlen > 1e-3f) ? (wdir / wlen) : float2(0.84f, 0.54f);
    float  wspd = (mood.wind_params[2] > 0.01f) ? mood.wind_params[2] : 1.0f;
    float  gust = mood.wind_params[3];
    float  t    = frame.time;

    float3 vel = float3(0.0f);
    float3 sway = float3(0.0f);
    float  ph = r2 * kWbTau + r0 * 3.7f;

    if (sp == 0u) {
        vel  = float3(wdir.x * wspd * 0.65f, mix(-0.08f, 0.22f, r1), wdir.y * wspd * 0.65f);
        sway = float3(sin(t * 0.85f + ph) * 1.15f,
                      cos(t * 0.62f + ph * 1.3f) * 0.65f,
                      cos(t * 0.78f - ph) * 1.15f);
    } else if (sp == 1u) {
        bool is_ash = (r2 < 0.28f);
        float vy = is_ash ? mix(-0.45f, 0.85f, r1) : mix(1.35f, 3.80f, r1);
        vel  = float3(wdir.x * wspd * 1.15f, vy, wdir.y * wspd * 1.15f);
        sway = float3(sin(t * 1.65f + ph) * 1.45f,
                      0.0f,
                      cos(t * 1.42f + ph * 1.2f) * 1.45f);
    } else if (sp == 2u) {
        float wmul = 3.2f * wspd * (1.0f + 0.25f * gust);
        vel  = float3(wdir.x * wmul, -mix(16.5f, 22.5f, r1), wdir.y * wmul);
    } else {
        vel  = float3(wdir.x * wspd * 1.35f, -mix(0.45f, 1.15f, r1), wdir.y * wspd * 1.35f);
        sway = float3(sin(t * 1.35f + ph) * 1.90f,
                      sin(t * 2.10f + ph * 1.5f) * 0.45f,
                      cos(t * 1.18f - ph * 0.9f) * 1.90f);
    }

    float3 cam_pos = float3(frame.cam_x, frame.cam_y, frame.cam_z);
    float3 base_p  = float3(r0, r1, r2) * box + vel * t + sway;
    float3 rel     = (fract((base_p - cam_pos) / box + 0.5f) - 0.5f) * box;
    float3 wp      = cam_pos + rel;

    if (wp.y < frame.water_y + 0.08f) return o;

    /* Smooth fade at toroidal boundary and very close to the camera lens */
    float3 edge_u = abs(rel) / (box * 0.5f);
    float  box_f  = (1.0f - smoothstep(0.72f, 1.0f, edge_u.x))
                  * (1.0f - smoothstep(0.72f, 1.0f, edge_u.y))
                  * (1.0f - smoothstep(0.72f, 1.0f, edge_u.z));
    float  cam_d  = length(rel);
    float  near_f = smoothstep(1.2f, 3.2f, cam_d);
    float  vis    = gate * box_f * near_f * params.intensity;
    if (vis <= 0.004f) return o;

    float2 q = float2(((vid & 1u) == 0u) ? -1.0f : 1.0f,
                      ((vid & 2u) == 0u) ? -1.0f : 1.0f);

    float3 cam_r, cam_u;
    wb_cam_basis(frame, cam_r, cam_u);
    float mpp = wb_meters_per_px(frame, cam_d);

    float3 ax_x = cam_r;
    float3 ax_y = cam_u;
    float  hx = 0.06f;
    float  hy = 0.06f;
    float3 col = float3(1.0f);
    float  alp = 0.0f;
    uint   out_sp = sp;

    if (sp == 0u) {
        /* Golden pollen / twinkling warm fireflies */
        bool is_ff = (ff > 0.25f) && (r0 < ff * 0.65f);
        float tw = is_ff
            ? pow(max(0.5f + 0.5f * sin(t * (2.6f + 2.0f * r1) + ph * 3.0f), 1e-4f), 3.0f)
            : (0.65f + 0.35f * sin(t * 1.4f + ph));
        float rad = (is_ff ? mix(0.065f, 0.12f, r1) : mix(0.035f, 0.075f, r1)) * mscale;
        float rd  = max(rad, mpp * 0.75f);
        hx = rd; hy = rd;
        float att = rad / rd;
        col = (is_ff ? float3(3.4f, 2.35f, 0.62f) : float3(1.85f, 1.38f, 0.62f)) * (tw * att * vis);
        alp = 0.0f;
    } else if (sp == 1u) {
        bool is_ash = (r2 < 0.28f);
        if (is_ash) {
            out_sp = 4u;
            float ang = t * (1.4f + r0) + ph;
            float ca = cos(ang), sa = sin(ang);
            ax_x = cam_r * ca + cam_u * sa;
            ax_y = -cam_r * sa + cam_u * ca;
            float rad = mix(0.045f, 0.095f, r1) * mscale;
            hx = rad; hy = rad * (0.45f + 0.45f * fabs(sin(t * 2.2f + ph)));
            col = float3(0.09f, 0.06f, 0.055f) * vis;
            alp = 0.52f * vis;
        } else {
            /* Rising glowing molten-ember / blood-crimson spark */
            float3 vdir = wb_safe_norm(-rel, float3(0.0f, 0.0f, 1.0f));
            float3 tdir = wb_safe_norm(vel, float3(0.0f, 1.0f, 0.0f));
            ax_x = wb_safe_norm(cross(tdir, vdir), cam_r);
            ax_y = tdir;
            float flick = 0.45f + 0.55f * sin(t * (5.5f + 4.0f * r0) + ph * 2.0f);
            float rad = mix(0.040f, 0.090f, r1) * mscale;
            hx = max(rad, mpp * 0.70f);
            hy = max(rad * mix(1.6f, 3.2f, r0), mpp * 1.15f);
            float att = rad / hx;
            float3 ecol = mix(kColBloodCrim, kColMagmaEmber, r0);
            col = ecol * (flick * att * vis * 0.95f);
            alp = 0.0f;
        }
    } else if (sp == 2u) {
        /* Angled silver-amber rain streak */
        float3 vdir = wb_safe_norm(-rel, float3(0.0f, 0.0f, 1.0f));
        float3 tdir = wb_safe_norm(vel, float3(0.0f, -1.0f, 0.0f));
        ax_x = wb_safe_norm(cross(tdir, vdir), cam_r);
        ax_y = tdir;
        float rw = 0.016f * mscale;
        hx = max(rw, mpp * 0.55f);
        hy = mix(0.42f, 0.78f, r1) * mscale;
        float att = clamp(rw / hx, 0.28f, 1.0f);
        float3 silver_amber = mix(float3(0.72f, 0.68f, 0.62f), float3(1.18f, 0.92f, 0.60f), r0 * 0.65f);
        silver_amber += float3(1.8f, 1.55f, 1.25f) * lflash;
        col = silver_amber * (0.42f * att * vis);
        alp = 0.14f * att * vis;
    } else {
        /* Luminous drifting, tumbling golden dawn petal */
        float ang = t * (1.1f + 1.2f * r0) + ph;
        float ca = cos(ang), sa = sin(ang);
        ax_x = cam_r * ca + cam_u * sa;
        ax_y = -cam_r * sa + cam_u * ca;
        float flip = 0.32f + 0.68f * fabs(cos(t * (2.4f + 1.6f * r1) + ph));
        float sz = mix(0.075f, 0.145f, r1) * mscale;
        hx = max(sz * flip, mpp * 0.65f);
        hy = max(sz * 1.45f, mpp * 0.85f);
        float3 pcol = (pt >= lf * 0.35f)
            ? mix(kColPaleGold * 0.85f, kColIvoryHot * 0.48f, r0 * 0.7f + 0.3f * flip)
            : mix(float3(0.95f, 0.42f, 0.12f), float3(1.45f, 0.88f, 0.26f), r0);
        col = pcol * (vis * (0.65f + 0.35f * flip));
        alp = 0.32f * vis;
    }

    wp += ax_x * (q.x * hx) + ax_y * (q.y * hy);

    float4x4 vp = wb_mat4(frame.view_proj);
    o.pos     = vp * float4(wp, 1.0f);
    o.uv      = q;
    o.color   = col * wb_vfx_gain(mood);
    o.alpha   = alp;
    o.species = out_sp;
    return o;
}

fragment half4 weather_mote_fs(WeatherMoteOut in [[stage_in]]) {
    float2 p = in.uv;
    float  r2 = dot(p, p);
    float  m = 0.0f;

    if (in.species == 0u || in.species == 1u) {
        /* Soft glowing radial mote / stretched ember */
        if (r2 >= 1.0f) return half4(0.0h);
        float core = exp2(-7.5f * r2);
        float halo = exp2(-2.2f * r2) * 0.35f;
        float win  = 1.0f - smoothstep(0.55f, 1.0f, r2);
        m = (core + halo) * win;
        return half4(half3(clamp(in.color * m, 0.0f, 12.0f)), 0.0h);
    }

    if (in.species == 2u) {
        /* Tapered rain streak */
        float ax = exp2(-5.5f * p.x * p.x) * (1.0f - smoothstep(0.65f, 1.0f, fabs(p.x)));
        float ay = 1.0f - smoothstep(0.25f, 1.0f, fabs(p.y));
        m = ax * ay * (0.65f + 0.35f * (0.5f - 0.5f * p.y));
        return half4(half3(clamp(in.color * m, 0.0f, 8.0f)), half(saturate(in.alpha * m)));
    }

    if (in.species == 3u) {
        /* Asymmetric curved teardrop golden dawn petal */
        float py = p.y;
        float width = max(0.18f, (1.0f - py * py) * (0.78f + 0.28f * py));
        float px = (p.x - 0.14f * (1.0f - py * py)) / width;
        float d2 = px * px + py * py;
        if (d2 >= 1.0f) return half4(0.0h);
        float body = 1.0f - smoothstep(0.52f, 1.0f, d2);
        float vein = 1.0f + 0.35f * exp2(-12.0f * px * px);
        return half4(half3(clamp(in.color * (body * vein), 0.0f, 10.0f)),
                     half(saturate(in.alpha * body)));
    }

    /* species == 4: tumbling charred ash flake */
    float d2 = p.x * p.x * 1.2f + p.y * p.y + 0.25f * p.x * p.y;
    if (d2 >= 1.0f) return half4(0.0h);
    m = 1.0f - smoothstep(0.45f, 1.0f, d2);
    return half4(half3(clamp(in.color * m, 0.0f, 2.0f)), half(saturate(in.alpha * m)));
}

/* ============================================================================
 * 6. Spirit Orbs (Warm-Gold Aether, Emerald-Ivory Vitality, Dual Prism)
 * ============================================================================ */

struct OrbOut {
    float4 pos     [[position]];
    float2 uv;     /* [-1..+1], +y points along velocity when stretched */
    float  stretch;
    float  gain;
    float  phase;
    uint   kind    [[flat]];
};

vertex OrbOut orb_vs(
    uint vid                    [[vertex_id]],
    uint iid                    [[instance_id]],
    constant VfxFrameGpu& frame [[buffer(0)]],
    constant BowMood& mood      [[buffer(1)]],
    device const BowOrb* orbs   [[buffer(2)]]
) {
    OrbOut o;
    o.pos     = kWbCulledPos;
    o.uv      = float2(0.0f);
    o.stretch = 0.0f;
    o.gain    = 0.0f;
    o.phase   = 0.0f;
    o.kind    = ORB_KIND_FREE;

    if (iid >= BOW_MAX_ORBS) return o;
    BowOrb orb = orbs[iid];
    uint kind = (orb.meta >> ORB_KIND_SHIFT) & ORB_KIND_MASK;
    if (kind == ORB_KIND_FREE) return o;

    uint ttl_q8 = (orb.meta >> ORB_TTL_SHIFT) & ORB_TTL_MASK;
    float pop   = smoothstep(0.0f, 0.14f, max(orb.age, 0.0f));
    float ttl_f = (ttl_q8 > 0u && ttl_q8 < 28u)
                ? (float(ttl_q8) / 28.0f) * (0.65f + 0.35f * sin(frame.time * 22.0f + float(iid)))
                : 1.0f;

    float3 wp  = float3(orb.px, orb.py, orb.pz);
    float3 vel = float3(orb.vx, orb.vy, orb.vz);
    float  spd = length(vel);

    float3 cam_pos = float3(frame.cam_x, frame.cam_y, frame.cam_z);
    float3 to_cam  = cam_pos - wp;
    float  cam_d   = max(length(to_cam), 1e-3f);
    float3 vdir    = to_cam / cam_d;

    float3 cam_r, cam_u;
    wb_cam_basis(frame, cam_r, cam_u);

    float stretch = saturate((spd - 2.0f) / 18.0f);
    float3 ax_x = cam_r;
    float3 ax_y = cam_u;
    if (stretch > 0.02f) {
        float3 v_perp = vel - vdir * dot(vel, vdir);
        float  vp_len = length(v_perp);
        if (vp_len > 0.25f) {
            ax_y = v_perp / vp_len;
            ax_x = wb_safe_norm(cross(ax_y, vdir), cam_r);
        } else {
            stretch = 0.0f;
        }
    }

    float ph   = frame.time * 4.2f + float(iid) * 1.91f;
    float base_r = ((kind == ORB_KIND_PRISM) ? 0.52f : 0.38f)
                 * (0.92f + 0.10f * sin(ph)) * (0.35f + 0.65f * pop);
    float rx = base_r;
    float ry = base_r * (1.0f + 1.85f * stretch);

    float2 q = float2(((vid & 1u) == 0u) ? -1.0f : 1.0f,
                      ((vid & 2u) == 0u) ? -1.0f : 1.0f);
    /* Shift quad slightly behind the orb head when streaking toward player */
    wp += ax_x * (q.x * rx) + ax_y * ((q.y - 0.38f * stretch) * ry);

    float4x4 vp = wb_mat4(frame.view_proj);
    o.pos     = vp * float4(wp, 1.0f);
    o.uv      = q;
    o.stretch = stretch;
    o.gain    = pop * ttl_f * smoothstep(0.35f, 1.0f, cam_d) * wb_vfx_gain(mood);
    o.phase   = ph;
    o.kind    = kind;
    return o;
}

fragment half4 orb_fs(OrbOut in [[stage_in]]) {
    if (in.gain <= 1e-4f) return half4(0.0h);

    float2 p = in.uv;
    /* Teardrop comet head centered slightly toward +y when moving fast */
    float2 hc = float2(0.0f, 0.28f * in.stretch);
    float2 dp = p - hc;
    float  r2 = dot(dp, dp);

    float core = exp2(-14.0f * r2);
    float halo = exp2(-3.2f * r2);
    float tail = 0.0f;
    if (in.stretch > 0.02f && p.y < hc.y) {
        float tu = saturate((p.y + 1.0f) / max(hc.y + 1.0f, 0.1f));
        float tw = mix(0.14f, 0.42f, tu);
        tail = exp2(-4.0f * (p.x / tw) * (p.x / tw)) * tu * tu * in.stretch * 0.85f;
    }
    float win = 1.0f - smoothstep(0.72f, 1.0f, length(p));

    float3 c_core = kColIvoryHot;
    float3 c_halo = kColSunGold;
    float  ring   = 0.0f;

    if (in.kind == ORB_KIND_VITALITY) {
        c_core = kColEmeraldCore;
        c_halo = kColEmeraldHalo;
    } else if (in.kind == ORB_KIND_PRISM) {
        float k = 0.5f + 0.5f * sin(in.phase * 1.4f + atan2(dp.y, dp.x) * 2.0f);
        c_core = mix(kColIvoryHot, kColEmeraldCore, k * 0.45f);
        c_halo = mix(kColSunGold, kColEmeraldHalo, k);
        float dr = fabs(sqrt(max(r2, 1e-6f)) - 0.56f);
        ring = exp2(-110.0f * dr * dr) * 0.85f;
    }

    float3 rgb = (c_core * (core * 1.15f) + c_halo * (halo * 0.62f + tail + ring))
               * (win * in.gain);
    return half4(half3(clamp(rgb, 0.0f, 20.0f)), 0.0h);
}

/* ============================================================================
 * 7. Finale P2 Boss Seal Nodes (3 Blazing Crimson-Gold Orbiting Rings/Cores)
 * ============================================================================ */

struct SealNodeOut {
    float4 pos      [[position]];
    float2 uv;      /* [-1..+1] billboard coords */
    float  hp_frac;
    float  flash;
    float  shroud;
    float  gain;
    uint   seal_id  [[flat]];
};

vertex SealNodeOut seal_node_vs(
    uint vid                       [[vertex_id]],
    uint iid                       [[instance_id]],
    constant VfxFrameGpu& frame    [[buffer(0)]],
    constant BowMood& mood         [[buffer(1)]],
    constant BowBossState& boss    [[buffer(2)]],
    constant WbSealNode* seals     [[buffer(3)]]
) {
    SealNodeOut o;
    o.pos     = kWbCulledPos;
    o.uv      = float2(0.0f);
    o.hp_frac = 1.0f;
    o.flash   = 0.0f;
    o.shroud  = 0.0f;
    o.gain    = 0.0f;
    o.seal_id = iid;

    if (iid >= 3u) return o;
    WbSealNode sn = seals[iid];
    if ((sn.flags & WB_SEAL_FLAG_DEAD) != 0u) return o;

    bool force = (sn.flags & WB_SEAL_FLAG_FORCE_VISIBLE) != 0u;
    if (!force && boss.phase != BOSS_PHASE_P2_SEALS) return o;

    float3 center = float3(sn.px, sn.py, sn.pz);
    float  rad    = sn.radius;
    float  hp_f   = saturate(sn.hp_frac);
    float  shroud = saturate(sn.shroud);

    if (rad <= 0.01f) {
        /* Auto-derive SYNTHESIS §5.3 gimbal orbit:
         *   I  Keep : r = 10.5 m, tilt +28 deg
         *   II Name : r =  8.0 m, tilt -52 deg
         *   III Stay: r =  5.6 m, tilt +74 deg (void shroud) */
        if (!force && ((boss.shield_mask & (1u << iid)) == 0u)) return o;
        const float kR[3]    = { 10.5f, 8.0f, 5.6f };
        const float kTilt[3] = { 0.488692f, -0.907571f, 1.291544f };
        const float kSpd[3]  = { 0.42f, -0.58f, 0.76f };
        float orr_cy = (boss.orr_cy > 1.0f) ? boss.orr_cy : 22.0f;
        float3 C = wb_orrery_pos(frame, orr_cy);
        float ang = frame.time * kSpd[iid] + float(iid) * 2.094395f + boss.yaw;
        float3 local = float3(cos(ang) * kR[iid], 0.0f, sin(ang) * kR[iid]);
        center = C + wb_rot_x(kTilt[iid]) * local;
        rad    = (iid == 0u) ? 1.45f : ((iid == 1u) ? 1.35f : 1.25f);
        if (sn.hp_frac <= 0.0f) hp_f = 1.0f;
    }

    float3 cam_r, cam_u;
    wb_cam_basis(frame, cam_r, cam_u);
    float2 q = float2(((vid & 1u) == 0u) ? -1.0f : 1.0f,
                      ((vid & 2u) == 0u) ? -1.0f : 1.0f);

    float half_sz = rad * 2.45f * (1.0f + 0.14f * clamp(sn.hit_flash, 0.0f, 1.5f));
    float3 wp = center + cam_r * (q.x * half_sz) + cam_u * (q.y * half_sz);

    float4x4 vp = wb_mat4(frame.view_proj);
    o.pos     = vp * float4(wp, 1.0f);
    o.uv      = q;
    o.hp_frac = hp_f;
    o.flash   = clamp(sn.hit_flash, 0.0f, 2.0f);
    o.shroud  = shroud;
    o.gain    = wb_vfx_gain(mood);
    o.seal_id = iid;
    return o;
}

fragment half4 seal_node_fs(
    SealNodeOut in              [[stage_in]],
    constant VfxFrameGpu& frame [[buffer(0)]]
) {
    float2 p = in.uv;
    float  r = length(p);
    if (r >= 1.0f || in.gain <= 1e-4f) return half4(0.0h);

    float t   = frame.time;
    float ph  = float(in.seal_id) * 2.094395f;
    float ang = atan2(p.y, p.x); /* [-pi..pi] */
    float pulse = 0.86f + 0.14f * sin(t * 4.5f + ph);

    /* 1. Eclipse-void inner socket (PMA alpha for crisp contrast) + blazing core */
    float void_disc = 1.0f - smoothstep(0.18f, 0.30f, r);
    float core_hot  = exp2(-38.0f * r * r);
    float core_rim  = exp2(-180.0f * (r - 0.25f) * (r - 0.25f));
    float halo      = exp2(-4.2f * r * r) * (1.0f - smoothstep(0.75f, 1.0f, r));

    /* 4-point solar-diamond glint (gold = shootable weakpoint!) */
    float ca0 = cos(t * 0.65f + ph), sa0 = sin(t * 0.65f + ph);
    float2 pr = float2(p.x * ca0 - p.y * sa0, p.x * sa0 + p.y * ca0);
    float star = (exp2(-95.0f * pr.x * pr.x) + exp2(-95.0f * pr.y * pr.y))
               * exp2(-6.5f * r * r) * 0.55f;

    /* 2. Two counter-rotating tilted elliptical astrolabe gimbal rings */
    auto eval_ring = [&](float rot, float tilt_y, float rad, float sharp, float ticks) -> float {
        float c = cos(rot), s = sin(rot);
        float2 q = float2(p.x * c - p.y * s, (p.x * s + p.y * c) / max(tilt_y, 0.25f));
        float qr = length(q);
        float qa = atan2(q.y, q.x);
        float notch = 0.62f + 0.38f * smoothstep(-0.2f, 0.4f, cos(qa * ticks));
        return exp2(-sharp * (qr - rad) * (qr - rad)) * notch;
    };
    float ring_a = eval_ring( t * 1.15f + ph, 0.48f + 0.14f * sin(t * 0.9f + ph), 0.58f, 340.0f, 12.0f);
    float ring_b = eval_ring(-t * 0.85f - ph, 0.52f + 0.14f * cos(t * 0.7f + ph), 0.66f, 380.0f, 8.0f);

    /* 3. Outer diegetic radial HP ring (clockwise from top) */
    float u_ang = fract((M_PI_F * 0.5f - ang) / kWbTau);
    float hp_on = 1.0f - smoothstep(in.hp_frac - 0.015f, in.hp_frac + 0.015f, u_ang);
    float outer_band = exp2(-520.0f * (r - 0.80f) * (r - 0.80f));
    float outer_ticks = 0.78f + 0.22f * cos(ang * 24.0f);
    float hp_ring = outer_band * outer_ticks * mix(0.14f, 1.15f, hp_on);

    /* 4. Optional swirling void shroud (Seal III · Stay before Solar/Vortex strip) */
    float sh_n = wb_noise2(float2(ang * 2.5f + t * 1.8f, r * 6.0f - t * 2.2f));
    float sh_shell = exp2(-55.0f * (r - 0.46f) * (r - 0.46f)) * (0.5f + 0.5f * sh_n) * in.shroud;

    float3 rgb = kColBloodCrim  * (halo * 0.62f + ring_b * 1.35f + core_rim * 0.85f)
               + kColMagmaEmber * (ring_a * 0.95f + core_rim * 1.10f)
               + kColSunGold    * (ring_a * 0.75f + hp_ring * 1.25f + star * 1.10f)
               + kColIvoryHot   * (core_hot * 1.45f * (1.0f - 0.55f * in.shroud) + star * 0.65f)
               + kColEclipseVoid * (sh_shell * 3.0f);

    /* Suppress gold core slightly under void shroud; flare white-gold on hit */
    rgb = mix(rgb, rgb * 0.45f + kColBloodDeep * (sh_shell * 1.4f), in.shroud * 0.65f);
    rgb += kColIvoryHot * (in.flash * (core_hot * 1.6f + halo * 0.75f + outer_band * 0.9f));
    rgb *= pulse * in.gain;

    float a = saturate(void_disc * 0.58f + sh_shell * 0.62f + outer_band * 0.25f);
    float win = 1.0f - smoothstep(0.88f, 1.0f, r);
    return half4(half3(clamp(rgb * win, 0.0f, 32.0f)), half(a * win));
}
