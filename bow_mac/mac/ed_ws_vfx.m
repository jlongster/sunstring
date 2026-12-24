/*
 * bow Wave 8 — VFX & Shaders Studio (`Cmd+5`, `ed_ws_vfx.m`)
 *
 * Implements the frozen `ed_ws_vfx_*` contract in `ed_core.h`:
 *   1. Searchable, pool-grouped (`A0..A5`) `VfxEffectDesc[128]` catalog
 *      (32 frozen named entries `0..31` + 4 starter custom entries `32..35`,
 *      expandable up to 128), full 128 B live editing with undo/redo
 *      (`ED_DOM_VFX`), `A1 > 12.75 s` Splat16 warning, 1-click Spawn at
 *      Cursor / Loop Preview / Zoo, and atomic `assets/vfx/catalog.json` I/O.
 *   2. 4-stop HDR color ramp (with checkerboard + `ed_ui_color_ramp4` +
 *      selected-stop color picker + emissive birth/death) and interactive
 *      draggable Size-Over-Life curve in the bottom dock.
 *   3. Helion Orrery live tuner (Tier 0..3, 1-click Erupt, Ring Hit,
 *      `hit_age` scrub + auto-play, ring 0/1/2 speeds, spin mult, recoil,
 *      core scale, lens mult, light intensity, 3D ring gizmo preview).
 *   4. Atmosphere `BowEdMood` 5-preset editor (Golden Hour, Amber Dusk,
 *      Storm Twilight, Blood Eclipse [obsidian-crimson-violet + blood-gold
 *      corona], Radiant Dawn) + live A/B blend slider (sun-dir slerp) +
 *      AgX exposure / bloom / GTAO / volumetric / fog / sky / wind sliders +
 *      atomic `assets/moods.json` I/O.
 *   5. `ShaderForge` panel: libraries & `.air` cache hits from
 *      `shaders.manifest.json`, `MTLBinaryArchive` stats, PSO count,
 *      1-click Recompile (all or per-lib), Live Hot-Reload toggle,
 *      `file:line:col` last compile-error viewer, and `kBowDebugView` 0..10.
 *
 * Invariants:
 *   - Pure ObjC ARC + C23, zero warnings under `-Wall -Wextra -Werror`.
 *   - Zero dependency on `game_abi.h` or `audio_abi.h`.
 *   - Zero 3-lane vectors (all 3D vectors are `float[4]` or scalars).
 *   - Printable ASCII UI labels only (guarantees `missing_glyphs == 0`).
 */

#import <Foundation/Foundation.h>

#include <ctype.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "ed_core.h"
#include "ed_atmos_studio.h"
#include "ed_mat_studio.h"
#include "ed_shader_editor.h"
#include "ed_shader_graph.h"

/* Optional companion query for M10 host_mac.m Orrery tuning wire-up. */
void ed_ws_vfx_get_orrery_tuning(uint32_t *out_tier, float *out_hit_age,
                                 float out_ring_speeds[4], float *out_recoil_m,
                                 float *out_core_scale, float *out_spin_mult);
EdAtmosState *ed_ws_vfx_get_atmos(void);
void ed_ws_vfx_open_atmos(void);

/* -------------------------------------------------------------------------- */
/* Constants & Tables                                                         */
/* -------------------------------------------------------------------------- */

#define VFX_PI          3.14159265358979323846f
#define VFX_DEG2RAD     (VFX_PI / 180.0f)
#define VFX_RAD2DEG     (180.0f / VFX_PI)
#define VFX_A1_MAX_LIFE 12.75f /* 255 * VFX_SPLAT_LIFE_STEP_S (0.05 s) */
#define VFX_MOOD_COUNT  5u
#define VFX_DBG_COUNT   11u
#define VFX_MAX_LIBS    16u
#define VFX_NAME_CAP    32u
#define VFX_PATH_CAP    512u
#define VFX_STARTER_CNT 36u /* 32 frozen + 4 Wave 8 custom starters */

#define VFX_UID_FX_BASE   0x00010000ULL
#define VFX_UID_MOOD_BASE 0x00020000ULL

static const char *const kPoolShort[VFX_POOL_COUNT] = {
    "A0", "A1", "A2", "A3", "A4", "A5"
};
static const char *const kPoolLong[VFX_POOL_COUNT] = {
    "A0 Plasma", "A1 Splat16", "A2 Spark32", "A3 Puff 6-Way", "A4 Mesh", "A5 Ribbon/Bolt"
};
static const uint32_t kPoolColors[VFX_POOL_COUNT] = {
    0xFFF0B24Cu, /* A0 gold */
    0xFFFBBF24u, /* A1 amber */
    0xFFF97316u, /* A2 orange */
    0xFF9AA1B0u, /* A3 slate */
    0xFF34D399u, /* A4 emerald */
    0xFFA78BFAu  /* A5 violet */
};

static const char *const kShapeNames[9] = {
    "Point", "Sphere", "Hemisphere", "Cone", "Ring", "Disk", "Segment", "Box", "Torus"
};
static const char *const kRenderNames[6] = {
    "Splat", "Spark", "Puff 6-Way", "Mesh Opaque", "Ribbon", "Bolt"
};
static const char *const kBlendNames[4] = {
    "Premul", "Additive", "Mixed", "Opaque"
};
static const char *const kRampNames[4] = {
    "Planck", "GoldEmber", "VioletCyan", "Crimson"
};
static const char *const kRightTabs[4] = {
    "Effect", "Mood", "Shaders", "Materials"
};

static const char *const kDbgShort[VFX_DBG_COUNT] = {
    "Off", "Alb", "Nrm", "Rgh", "AO", "Shd", "Lit", "LOD", "Cls", "Met", "Hgt"
};
static const char *const kDbgLong[VFX_DBG_COUNT] = {
    "0 Off", "1 Albedo", "2 Normal", "3 Rough", "4 AO", "5 Shadow",
    "6 Lighting", "7 LOD", "8 Clusters", "9 Metallic", "10 Height"
};

static const char *const kMoodDefaultNames[VFX_MOOD_COUNT] = {
    "Golden Hour",
    "Amber Dusk",
    "Storm Twilight",
    "Blood Eclipse",
    "Radiant Dawn"
};
static const char *const kMoodShortNames[VFX_MOOD_COUNT] = {
    "Golden", "Dusk", "Storm", "Eclipse", "Dawn"
};

static const char *const kFxDefaultNames[VFX_STARTER_CNT] = {
    /* 0..31 frozen (vfx_abi.h) */
    "ambient_pollen",
    "orrery_ember",
    "orrery_spark",
    "arrow_trail_pierce",
    "arrow_trail_solar",
    "arrow_trail_vortex",
    "arrow_trail_volley",
    "impact_dirt",
    "impact_wood",
    "impact_stone",
    "impact_target",
    "impact_bullseye",
    "impact_water",
    "enemy_hit",
    "shatter_skitterer",
    "shatter_stalker",
    "shatter_manta",
    "shatter_bearer",
    "shatter_colossus",
    "solar_blast",
    "solar_embers",
    "vortex_swirl",
    "vortex_supernova",
    "orrery_ring_hit",
    "orrery_core_erupt",
    "orrery_core_plasma",
    "orrery_arc",
    "autumn_leaf",
    "spark_bounce",
    "water_splash",
    "water_steam",
    "dust_puff",
    /* 32..35 custom Wave 8 starters */
    "storm_arc_burst",
    "rime_shatter",
    "dawn_rally_flare",
    "eclipse_corona"
};

typedef struct VfxFlagInfo {
    uint32_t    bit;
    const char *label;
} VfxFlagInfo;

static const VfxFlagInfo kFxFlags[10] = {
    { VFX_EF_WIND,        "Wind" },
    { VFX_EF_CURL,        "Curl" },
    { VFX_EF_FORCES,      "Forces" },
    { VFX_EF_TERRAIN,     "Terrain" },
    { VFX_EF_WATER,       "Water" },
    { VFX_EF_SSDC,        "SSDC" },
    { VFX_EF_SHADOW,      "Shadow" },
    { VFX_EF_CHILD_HIT,   "ChildHit" },
    { VFX_EF_CHILD_DEATH, "ChildDie" },
    { VFX_EF_NO_SPAWN,    "NoSpawn" },
};

/* -------------------------------------------------------------------------- */
/* Module State                                                               */
/* -------------------------------------------------------------------------- */

typedef struct SfLibInfo {
    char     name[32];
    char     path[128];
    char     sha8[12];
    uint64_t bytes;
    uint32_t unit_count;
    uint32_t entry_count;
    uint32_t cache_hits;
    uint32_t cache_misses;
    float    compile_ms;
    float    link_ms;
    bool     relinked;
} SfLibInfo;

typedef struct VfxWsState {
    bool          inited;
    EdHostBridge *last_host;
    EdDocument   *last_doc;

    /* Catalog & selection */
    uint32_t      sel_fx;
    int           pool_filter; /* -1 = All, 0..5 = A0..A5 */
    int           right_tab;   /* 0 = Effect, 1 = Orrery/Mood, 2 = ShaderForge, 3 = Materials */
    int           sel_stop;    /* 0..3 color ramp stop */
    int           drag_size_pt;/* -1, 0=birth, 1=mid, 2=death */
    char          search[64];
    char          fx_names[VFX_MAX_EFFECTS][VFX_NAME_CAP];
    bool          names_seeded;

    /* Preview & spawn */
    float         cursor_ws[4];
    bool          cursor_valid;
    bool          click_spawn;
    bool          loop_preview;
    float         loop_interval_s;
    float         loop_accum_s;
    float         preview_scale;

    /* Undo scratch */
    VfxEffectDesc fx_before;
    bool          fx_tx_open;
    BowEdMood       mood_before;
    bool          mood_tx_open;

    /* Helion Orrery live tuner */
    uint32_t      orr_tier;
    float         orr_hit_age;
    bool          orr_autoplay;
    bool          orr_erupting;
    float         orr_ring_speed[4]; /* r0, r1, r2, pad */
    float         orr_spin_mult;
    float         orr_recoil_m;
    float         orr_core_scale;
    float         orr_lens_mult;
    float         orr_light_i;

    /* Atmosphere BowEdMood A/B blend */
    int           mood_subtab; /* 0 = Atmos Studio, 1 = Raw / Orrery */
    uint32_t      mood_b;
    float         mood_blend;
    bool          mood_live;

    /* ShaderForge */
    uint32_t      debug_view;
    bool          hot_reload;
    bool          force_err_log;
    bool          code_open;
    bool          code_wants_text;
    bool          code_expand_req;
    bool          graph_open;
    bool          graph_expand_req;
    float         saved_bottom_h;
    uint32_t      last_reload_gen;
    double        last_manifest_poll_s;
    SfLibInfo     libs[VFX_MAX_LIBS];
    uint32_t      lib_count;
    uint32_t      total_air_hits;
    uint32_t      total_air_misses;
    char          compiler_ver[96];
    char          manifest_hash8[12];
} VfxWsState;

static EdAtmosState      g_atmos;
static bool              g_atmos_inited;

static void vx_ensure_atmos(const EdHostBridge *host) {
    if (g_atmos_inited) return;
    char path[ED_ATMOS_PATH_CAP];
    const char *path_arg = NULL;
    if (host && host->assets_dir && host->assets_dir[0]) {
        snprintf(path, sizeof(path), "%s/moods.json", host->assets_dir);
        path_arg = path;
    }
    ed_atmos_init(&g_atmos, path_arg);
    if (g_atmos.json_path[0]) {
        char rp[1024];
        ed_core_resolve_read_path(g_atmos.json_path, rp, sizeof(rp));
        NSString *ns = [NSString stringWithUTF8String:rp];
        if (ns && [[NSFileManager defaultManager] fileExistsAtPath:ns]) {
            (void)ed_atmos_load(&g_atmos, NULL);
        }
    }
    g_atmos_inited = true;
}

static EdMatStudio       g_mat_studio;
static bool              g_mat_cpu_inited;
static bool              g_mat_gpu_inited;
static const PbrTexBank *g_mat_last_bank;

static void vx_ensure_mat_cpu(const EdHostBridge *host) {
    if (g_mat_cpu_inited) return;
    char ov_path[512];
    const char *ov_arg = NULL;
    if (host && host->assets_dir && host->assets_dir[0]) {
        snprintf(ov_path, sizeof(ov_path), "%s/materials/overrides.json", host->assets_dir);
        ov_arg = ov_path;
    }
    ed_mat_studio_defaults(&g_mat_studio, ov_arg);
    if (host && host->build_dir && host->build_dir[0]) {
        char raw_sheet[512];
        snprintf(raw_sheet, sizeof(raw_sheet), "%s/pbr_contact_sheet.png", host->build_dir);
        ed_core_resolve_write_path(raw_sheet, g_mat_studio.sheet_path,
                                   sizeof(g_mat_studio.sheet_path));
    }
    (void)ed_mat_studio_load_overrides(&g_mat_studio, NULL);
    g_mat_cpu_inited = true;
}

static VfxWsState g_vfx = {
    .sel_fx          = VFX_FX_SOLAR_BLAST,
    .pool_filter     = -1,
    .right_tab       = 0,
    .sel_stop        = 0,
    .drag_size_pt    = -1,
    .cursor_ws       = { 0.0f, 4.0f, -18.0f, 1.0f },
    .cursor_valid    = true,
    .click_spawn     = false,
    .loop_preview    = false,
    .loop_interval_s = 1.25f,
    .preview_scale   = 1.0f,
    .orr_tier        = 1u,
    .orr_hit_age     = 0.0f,
    .orr_autoplay    = false,
    .orr_ring_speed  = { 0.28f, -0.46f, 0.78f, 0.0f },
    .orr_spin_mult   = 1.0f,
    .orr_recoil_m    = 0.0f,
    .orr_core_scale  = 1.0f,
    .orr_lens_mult   = 1.0f,
    .orr_light_i     = 1.0f,
    .mood_b          = 3u, /* Blood Eclipse for dramatic A/B scrub */
    .mood_blend      = 0.0f,
    .mood_live       = true,
    .debug_view      = 0u,
    .hot_reload      = true,
    .force_err_log   = false,
};

/* -------------------------------------------------------------------------- */
/* Small Helpers                                                              */
/* -------------------------------------------------------------------------- */

static inline float vx_clampf(float v, float lo, float hi) {
    if (!isfinite(v)) return lo;
    return v < lo ? lo : (v > hi ? hi : v);
}

static inline float vx_fin(float v, float def) {
    return isfinite(v) ? v : def;
}

static inline float vx_lerpf(float a, float b, float t) {
    return a + (b - a) * t;
}

static void vx_unpack_rgba8(uint32_t c, float out[4]) {
    out[0] = (float)(c & 0xFFu) * (1.0f / 255.0f);
    out[1] = (float)((c >> 8u) & 0xFFu) * (1.0f / 255.0f);
    out[2] = (float)((c >> 16u) & 0xFFu) * (1.0f / 255.0f);
    out[3] = (float)((c >> 24u) & 0xFFu) * (1.0f / 255.0f);
}

static uint32_t vx_pack_rgba8_f(const float rgba[4]) {
    uint32_t r = (uint32_t)lrintf(vx_clampf(rgba[0], 0.0f, 1.0f) * 255.0f);
    uint32_t g = (uint32_t)lrintf(vx_clampf(rgba[1], 0.0f, 1.0f) * 255.0f);
    uint32_t b = (uint32_t)lrintf(vx_clampf(rgba[2], 0.0f, 1.0f) * 255.0f);
    uint32_t a = (uint32_t)lrintf(vx_clampf(rgba[3], 0.0f, 1.0f) * 255.0f);
    return vfx_pack_rgba8_u8(r, g, b, a);
}

/* Converts VfxEffectDesc RGBA8 (R in LSB) -> ed_ui sRGB 0xAARRGGBB. */
static uint32_t vx_rgba8_to_argb(uint32_t c) {
    uint32_t r = c & 0xFFu;
    uint32_t g = (c >> 8u) & 0xFFu;
    uint32_t b = (c >> 16u) & 0xFFu;
    uint32_t a = (c >> 24u) & 0xFFu;
    return (a << 24u) | (r << 16u) | (g << 8u) | b;
}

static uint32_t vx_rgba_f_to_argb(float r, float g, float b, float a) {
    uint32_t ri = (uint32_t)lrintf(vx_clampf(r, 0.0f, 1.0f) * 255.0f);
    uint32_t gi = (uint32_t)lrintf(vx_clampf(g, 0.0f, 1.0f) * 255.0f);
    uint32_t bi = (uint32_t)lrintf(vx_clampf(b, 0.0f, 1.0f) * 255.0f);
    uint32_t ai = (uint32_t)lrintf(vx_clampf(a, 0.0f, 1.0f) * 255.0f);
    return (ai << 24u) | (ri << 16u) | (gi << 8u) | bi;
}

static bool vx_str_icontains(const char *hay, const char *needle) {
    if (!needle || !needle[0]) return true;
    if (!hay) return false;
    size_t nlen = strlen(needle);
    for (const char *p = hay; *p; ++p) {
        size_t i = 0;
        while (i < nlen && p[i] &&
               tolower((unsigned char)p[i]) == tolower((unsigned char)needle[i])) {
            ++i;
        }
        if (i == nlen) return true;
    }
    return false;
}

static bool vx_ensure_dir_for(const char *path) {
    if (!path || !path[0]) return false;
    @autoreleasepool {
        NSString *ns = [NSString stringWithUTF8String:path];
        if (!ns) return false;
        NSString *dir = [ns stringByDeletingLastPathComponent];
        if (dir.length == 0) return true;
        return [[NSFileManager defaultManager] createDirectoryAtPath:dir
                                         withIntermediateDirectories:YES
                                                          attributes:nil
                                                               error:nil];
    }
}

/* -------------------------------------------------------------------------- */
/* Default 36 VfxEffectDesc & 5 BowEdMood Presets                               */
/* -------------------------------------------------------------------------- */

static VfxEffectDesc vx_make_default_fx(uint32_t id) {
    VfxEffectDesc d;
    memset(&d, 0, sizeof(d));
    d.pool_id       = VFX_POOL_A1;
    d.shape_kind    = VFX_SHAPE_SPHERE;
    d.render_mode   = VFX_RENDER_SPLAT;
    d.flags         = VFX_EF_WIND | VFX_EF_CURL | VFX_EF_FORCES;
    d.life_min      = 0.6f;  d.life_max  = 1.8f;
    d.speed_min     = 1.5f;  d.speed_max = 5.0f;
    d.spread_rad    = 0.85f; d.inherit_vel = 0.1f;
    d.shape_r0      = 0.0f;  d.shape_r1  = 0.35f;
    d.gravity_scale = 0.25f; d.drag      = 0.8f;
    d.buoyancy      = 0.0f;  d.restitution = 0.35f;
    d.curl_amp      = 1.2f;  d.curl_freq = 0.25f;
    d.wind_w        = 0.5f;  d.force_w   = 1.0f;
    d.size_birth    = 0.04f; d.size_mid  = 0.09f; d.size_death = 0.01f; d.size_mid_t = 0.30f;
    d.col0 = vfx_pack_rgba8_u8(255, 245, 210, 255);
    d.col1 = vfx_pack_rgba8_u8(255, 190,  85, 230);
    d.col2 = vfx_pack_rgba8_u8(220,  95,  30, 140);
    d.col3 = vfx_pack_rgba8_u8( 80,  25,  10,   0);
    d.emit_birth    = 3.5f;  d.emit_death = 0.2f; d.stretch = 1.0f;
    d.atlas_child   = vfx_pack_atlas_child(VFX_SPLAT_EMBER, VFX_RAMP_GOLD_EMBER,
                                           VFX_BLEND_ADDITIVE, VFX_FX_NONE, 0u);

    switch (id) {
        case VFX_FX_AMBIENT_POLLEN:
            d.shape_kind = VFX_SHAPE_BOX; d.shape_r1 = 18.0f;
            d.life_min = 5.0f; d.life_max = 10.5f; d.speed_min = 0.1f; d.speed_max = 0.6f;
            d.gravity_scale = -0.02f; d.drag = 1.6f; d.curl_amp = 0.6f; d.wind_w = 1.0f;
            d.size_birth = 0.02f; d.size_mid = 0.05f; d.size_death = 0.01f; d.size_mid_t = 0.5f;
            d.emit_birth = 1.2f; d.emit_death = 0.4f;
            d.col0 = vfx_pack_rgba8_u8(255, 238, 175, 0);
            d.col1 = vfx_pack_rgba8_u8(255, 224, 130, 200);
            d.col2 = vfx_pack_rgba8_u8(240, 190, 95, 160);
            d.col3 = vfx_pack_rgba8_u8(200, 140, 60, 0);
            d.atlas_child = vfx_pack_atlas_child(VFX_SPLAT_POLLEN, VFX_RAMP_GOLD_EMBER, VFX_BLEND_ADDITIVE, VFX_FX_NONE, 0u);
            break;
        case VFX_FX_ORRERY_EMBER:
            d.shape_kind = VFX_SHAPE_TORUS; d.shape_r0 = 3.4f; d.shape_r1 = 6.5f;
            d.life_min = 2.0f; d.life_max = 5.5f; d.speed_min = 1.2f; d.speed_max = 4.5f;
            d.gravity_scale = -0.15f; d.curl_amp = 3.2f; d.emit_birth = 6.0f; d.emit_death = 0.8f;
            break;
        case VFX_FX_ORRERY_SPARK:
        case VFX_FX_ORRERY_RING_HIT:
        case VFX_FX_IMPACT_STONE:
        case VFX_FX_ENEMY_HIT:
        case VFX_FX_IMPACT_TARGET:
        case VFX_FX_IMPACT_BULLSEYE:
        case VFX_FX_IMPACT_WOOD:
            d.pool_id = VFX_POOL_A2; d.render_mode = VFX_RENDER_SPARK;
            d.shape_kind = VFX_SHAPE_CONE; d.flags |= VFX_EF_TERRAIN | VFX_EF_CHILD_HIT;
            d.life_min = 0.25f; d.life_max = 0.95f; d.speed_min = 6.0f; d.speed_max = 22.0f;
            d.gravity_scale = 1.0f; d.drag = 0.45f; d.restitution = 0.55f;
            d.size_birth = 0.03f; d.size_mid = 0.04f; d.size_death = 0.005f;
            d.stretch = 0.045f; d.emit_birth = 8.0f; d.emit_death = 1.0f;
            if (id == VFX_FX_IMPACT_BULLSEYE) { d.emit_birth = 14.0f; d.speed_max = 26.0f; }
            if (id == VFX_FX_ENEMY_HIT) {
                d.col0 = vfx_pack_rgba8_u8(255, 220, 180, 255);
                d.col1 = vfx_pack_rgba8_u8(255, 90, 50, 240);
                d.col2 = vfx_pack_rgba8_u8(160, 20, 35, 160);
            }
            d.atlas_child = vfx_pack_atlas_child(VFX_SPLAT_SPARK, VFX_RAMP_PLANCK,
                                                 VFX_BLEND_ADDITIVE, VFX_FX_SPARK_BOUNCE, 3u);
            break;
        case VFX_FX_ARROW_TRAIL_PIERCE:
        case VFX_FX_ARROW_TRAIL_SOLAR:
        case VFX_FX_ARROW_TRAIL_VORTEX:
        case VFX_FX_ARROW_TRAIL_VOLLEY:
            d.pool_id = VFX_POOL_A5; d.render_mode = VFX_RENDER_RIBBON;
            d.shape_kind = VFX_SHAPE_SEGMENT;
            d.life_min = 0.22f; d.life_max = 0.55f; d.speed_min = 0.0f; d.speed_max = 0.8f;
            d.gravity_scale = 0.0f; d.size_birth = 0.08f; d.size_mid = 0.05f; d.size_death = 0.0f;
            d.emit_birth = 7.5f; d.emit_death = 0.0f;
            if (id == VFX_FX_ARROW_TRAIL_VORTEX) {
                d.col0 = vfx_pack_rgba8_u8(230, 180, 255, 255);
                d.col1 = vfx_pack_rgba8_u8(145,  55, 210, 220);
                d.col2 = vfx_pack_rgba8_u8( 75,  18, 120, 120);
                d.atlas_child = vfx_pack_atlas_child(0u, VFX_RAMP_VIOLET_CYAN, VFX_BLEND_ADDITIVE, VFX_FX_NONE, 0u);
            }
            break;
        case VFX_FX_ORRERY_ARC:
        case 32u: /* storm_arc_burst */
            d.pool_id = VFX_POOL_A5; d.render_mode = VFX_RENDER_BOLT;
            d.shape_kind = VFX_SHAPE_SEGMENT; d.shape_r1 = 6.0f;
            d.life_min = 0.08f; d.life_max = 0.24f; d.gravity_scale = 0.0f;
            d.size_birth = 0.14f; d.size_mid = 0.10f; d.size_death = 0.01f;
            d.emit_birth = 18.0f; d.emit_death = 2.0f;
            d.col0 = vfx_pack_rgba8_u8(255, 248, 220, 255);
            d.col1 = vfx_pack_rgba8_u8(245, 180,  75, 240);
            d.col2 = vfx_pack_rgba8_u8(190,  70, 140, 150);
            break;
        case VFX_FX_IMPACT_DIRT:
        case VFX_FX_SOLAR_BLAST:
        case VFX_FX_VORTEX_SUPERNOVA:
        case VFX_FX_ORRERY_CORE_PLASMA:
        case VFX_FX_WATER_STEAM:
        case VFX_FX_DUST_PUFF:
            d.pool_id = VFX_POOL_A3; d.render_mode = VFX_RENDER_PUFF_6WAY;
            d.shape_kind = VFX_SHAPE_HEMISPHERE;
            d.life_min = 0.8f; d.life_max = 2.4f; d.speed_min = 1.0f; d.speed_max = 6.5f;
            d.gravity_scale = -0.18f; d.drag = 2.1f; d.buoyancy = 0.6f;
            d.size_birth = 0.45f; d.size_mid = 1.85f; d.size_death = 3.2f; d.size_mid_t = 0.35f;
            d.emit_birth = (id == VFX_FX_SOLAR_BLAST || id == VFX_FX_ORRERY_CORE_PLASMA) ? 12.0f : 0.2f;
            d.emit_death = 0.0f;
            if (id == VFX_FX_SOLAR_BLAST) {
                d.shape_kind = VFX_SHAPE_SPHERE; d.shape_r1 = 1.4f;
                d.size_birth = 0.8f; d.size_mid = 3.6f; d.size_death = 5.2f;
                d.col0 = vfx_pack_rgba8_u8(255, 250, 220, 255);
                d.col1 = vfx_pack_rgba8_u8(255, 155,  40, 240);
                d.col2 = vfx_pack_rgba8_u8(140,  38,  18, 175);
                d.col3 = vfx_pack_rgba8_u8( 32,  24,  22,   0);
                d.atlas_child = vfx_pack_atlas_child(VFX_PUFF_FIRE, VFX_RAMP_PLANCK, VFX_BLEND_MIXED, VFX_FX_SOLAR_EMBERS, 8u);
            } else if (id == VFX_FX_VORTEX_SUPERNOVA) {
                d.emit_birth = 14.0f;
                d.col0 = vfx_pack_rgba8_u8(255, 210, 245, 255);
                d.col1 = vfx_pack_rgba8_u8(165,  45, 185, 230);
                d.col2 = vfx_pack_rgba8_u8( 65,  14,  75, 150);
                d.col3 = vfx_pack_rgba8_u8( 18,   8,  24,   0);
                d.atlas_child = vfx_pack_atlas_child(VFX_PUFF_PLASMA, VFX_RAMP_VIOLET_CYAN, VFX_BLEND_MIXED, VFX_FX_NONE, 0u);
            } else {
                d.col0 = vfx_pack_rgba8_u8(190, 170, 145, 180);
                d.col1 = vfx_pack_rgba8_u8(155, 135, 112, 160);
                d.col2 = vfx_pack_rgba8_u8(120, 105,  90,  90);
                d.col3 = vfx_pack_rgba8_u8( 90,  80,  70,   0);
                d.atlas_child = vfx_pack_atlas_child(VFX_PUFF_DUST, VFX_RAMP_GOLD_EMBER, VFX_BLEND_PREMUL, VFX_FX_NONE, 0u);
            }
            break;
        case VFX_FX_SHATTER_SKITTERER:
        case VFX_FX_SHATTER_STALKER:
        case VFX_FX_SHATTER_MANTA:
        case VFX_FX_SHATTER_BEARER:
        case VFX_FX_SHATTER_COLOSSUS:
        case VFX_FX_AUTUMN_LEAF:
        case 33u: /* rime_shatter */
            d.pool_id = VFX_POOL_A4; d.render_mode = VFX_RENDER_MESH_OPAQUE;
            d.flags = VFX_EF_TERRAIN | VFX_EF_FORCES | VFX_EF_SHADOW | VFX_EF_WIND;
            d.life_min = 1.6f; d.life_max = 4.2f; d.speed_min = 4.0f; d.speed_max = 14.0f;
            d.gravity_scale = (id == VFX_FX_AUTUMN_LEAF) ? 0.12f : 1.15f;
            d.restitution = 0.42f;
            d.size_birth = (id == VFX_FX_SHATTER_COLOSSUS) ? 0.65f : 0.22f;
            d.size_mid   = d.size_birth;
            d.size_death = 0.0f; d.size_mid_t = 0.78f;
            d.emit_birth = (id == VFX_FX_AUTUMN_LEAF) ? 0.0f : 2.2f; d.emit_death = 0.0f;
            d.col0 = vfx_pack_rgba8_u8(48, 36, 44, 255);
            d.col1 = vfx_pack_rgba8_u8(90, 42, 36, 255);
            d.col2 = vfx_pack_rgba8_u8(38, 28, 34, 255);
            d.col3 = vfx_pack_rgba8_u8(20, 16, 20, 255);
            d.atlas_child = vfx_pack_atlas_child(
                (id == VFX_FX_AUTUMN_LEAF) ? VFX_MESH_LEAF : VFX_MESH_OBSIDIAN,
                VFX_RAMP_CRIMSON, VFX_BLEND_OPAQUE, VFX_FX_NONE, 0u);
            break;
        case VFX_FX_ORRERY_CORE_ERUPT:
            d.shape_kind = VFX_SHAPE_SPHERE; d.shape_r0 = 1.6f; d.shape_r1 = 3.2f;
            d.life_min = 2.5f; d.life_max = 7.0f; d.speed_min = 10.0f; d.speed_max = 38.0f;
            d.gravity_scale = -0.05f; d.drag = 0.55f; d.curl_amp = 4.5f;
            d.size_birth = 0.08f; d.size_mid = 0.16f; d.size_death = 0.02f;
            d.emit_birth = 20.0f; d.emit_death = 1.2f;
            break;
        case 34u: /* dawn_rally_flare */
            d.shape_kind = VFX_SHAPE_RING; d.shape_r0 = 1.0f; d.shape_r1 = 4.0f;
            d.life_min = 1.2f; d.life_max = 3.0f; d.speed_min = 3.0f; d.speed_max = 11.0f;
            d.gravity_scale = -0.45f; d.emit_birth = 10.0f; d.emit_death = 0.5f;
            d.col0 = vfx_pack_rgba8_u8(255, 252, 232, 255);
            d.col1 = vfx_pack_rgba8_u8(255, 214, 110, 240);
            d.col2 = vfx_pack_rgba8_u8(230, 145,  55, 130);
            d.col3 = vfx_pack_rgba8_u8(120,  60,  20,   0);
            break;
        case 35u: /* eclipse_corona (A0 stateless plasma slot preview) */
            d.pool_id = VFX_POOL_A0; d.shape_kind = VFX_SHAPE_TORUS;
            d.shape_r0 = 1.68f; d.shape_r1 = 6.5f;
            d.life_min = 3.0f; d.life_max = 8.0f; d.emit_birth = 16.0f; d.emit_death = 2.0f;
            d.col0 = vfx_pack_rgba8_u8(255, 215, 120, 255);
            d.col1 = vfx_pack_rgba8_u8(220,  58,  38, 240);
            d.col2 = vfx_pack_rgba8_u8(110,  18,  58, 170);
            d.col3 = vfx_pack_rgba8_u8( 24,   8,  28,   0);
            break;
        default:
            break;
    }
    return d;
}

static BowEdMood vx_make_default_mood(uint32_t idx) {
    /* Art direction: Mood 3 (Blood Eclipse) is dark velvet obsidian-crimson-violet
     * with a blazing blood-gold corona (no pastel or sci-fi blue). */
    switch (idx) {
        default:
        case 0u: /* Golden Hour */
            return (BowEdMood){
                .sun_az_rad = 0.62f, .sun_el_rad = 0.30f,
                .sun_r = 1.00f, .sun_g = 0.80f, .sun_b = 0.54f, .sun_intensity = 6.5f,
                .turbidity = 2.8f, .cloud_cover = 0.28f,
                .zenith_r = 0.14f, .zenith_g = 0.26f, .zenith_b = 0.48f, .star_vis = 0.0f,
                .horizon_r = 0.96f, .horizon_g = 0.68f, .horizon_b = 0.40f, .venus_str = 0.15f,
                .fog_r = 0.86f, .fog_g = 0.66f, .fog_b = 0.44f, .fog_density = 0.0045f,
                .fog_height_falloff = 0.032f, .vol_scatter = 0.42f, .gtao_str = 0.85f, .water_tint = 0.35f,
                .exposure_ev = 0.0f, .bloom_str = 0.045f, .wind_speed = 4.2f, .wind_gust = 0.35f
            };
        case 1u: /* Amber Dusk */
            return (BowEdMood){
                .sun_az_rad = 1.05f, .sun_el_rad = 0.14f,
                .sun_r = 1.00f, .sun_g = 0.52f, .sun_b = 0.24f, .sun_intensity = 4.8f,
                .turbidity = 4.2f, .cloud_cover = 0.45f,
                .zenith_r = 0.12f, .zenith_g = 0.11f, .zenith_b = 0.24f, .star_vis = 0.35f,
                .horizon_r = 0.92f, .horizon_g = 0.40f, .horizon_b = 0.20f, .venus_str = 0.55f,
                .fog_r = 0.72f, .fog_g = 0.38f, .fog_b = 0.24f, .fog_density = 0.0068f,
                .fog_height_falloff = 0.028f, .vol_scatter = 0.58f, .gtao_str = 0.95f, .water_tint = 0.45f,
                .exposure_ev = 0.20f, .bloom_str = 0.060f, .wind_speed = 6.5f, .wind_gust = 0.55f
            };
        case 2u: /* Storm Twilight */
            return (BowEdMood){
                .sun_az_rad = 1.48f, .sun_el_rad = 0.22f,
                .sun_r = 0.78f, .sun_g = 0.74f, .sun_b = 0.68f, .sun_intensity = 2.6f,
                .turbidity = 6.8f, .cloud_cover = 0.86f,
                .zenith_r = 0.08f, .zenith_g = 0.09f, .zenith_b = 0.13f, .star_vis = 0.08f,
                .horizon_r = 0.34f, .horizon_g = 0.32f, .horizon_b = 0.30f, .venus_str = 0.10f,
                .fog_r = 0.28f, .fog_g = 0.27f, .fog_b = 0.28f, .fog_density = 0.0110f,
                .fog_height_falloff = 0.022f, .vol_scatter = 0.72f, .gtao_str = 1.10f, .water_tint = 0.60f,
                .exposure_ev = 0.45f, .bloom_str = 0.070f, .wind_speed = 13.5f, .wind_gust = 0.90f
            };
        case 3u: /* Blood Eclipse */
            return (BowEdMood){
                .sun_az_rad = 0.0f, .sun_el_rad = 0.38f,
                .sun_r = 1.00f, .sun_g = 0.36f, .sun_b = 0.12f, .sun_intensity = 5.2f,
                .turbidity = 5.5f, .cloud_cover = 0.52f,
                .zenith_r = 0.06f, .zenith_g = 0.02f, .zenith_b = 0.07f, .star_vis = 0.92f,
                .horizon_r = 0.48f, .horizon_g = 0.09f, .horizon_b = 0.14f, .venus_str = 0.80f,
                .fog_r = 0.26f, .fog_g = 0.06f, .fog_b = 0.10f, .fog_density = 0.0085f,
                .fog_height_falloff = 0.026f, .vol_scatter = 0.82f, .gtao_str = 1.20f, .water_tint = 0.75f,
                .exposure_ev = 0.35f, .bloom_str = 0.095f, .wind_speed = 9.8f, .wind_gust = 0.80f
            };
        case 4u: /* Radiant Dawn */
            return (BowEdMood){
                .sun_az_rad = -0.35f, .sun_el_rad = 0.42f,
                .sun_r = 1.00f, .sun_g = 0.92f, .sun_b = 0.76f, .sun_intensity = 7.8f,
                .turbidity = 2.0f, .cloud_cover = 0.18f,
                .zenith_r = 0.22f, .zenith_g = 0.34f, .zenith_b = 0.54f, .star_vis = 0.0f,
                .horizon_r = 1.00f, .horizon_g = 0.86f, .horizon_b = 0.64f, .venus_str = 0.25f,
                .fog_r = 0.95f, .fog_g = 0.84f, .fog_b = 0.66f, .fog_density = 0.0032f,
                .fog_height_falloff = 0.038f, .vol_scatter = 0.50f, .gtao_str = 0.75f, .water_tint = 0.25f,
                .exposure_ev = -0.15f, .bloom_str = 0.065f, .wind_speed = 3.0f, .wind_gust = 0.22f
            };
    }
}

static void vx_seed_names(void) {
    if (g_vfx.names_seeded) return;
    for (uint32_t i = 0u; i < VFX_MAX_EFFECTS; ++i) {
        if (i < VFX_STARTER_CNT) {
            snprintf(g_vfx.fx_names[i], VFX_NAME_CAP, "%s", kFxDefaultNames[i]);
        } else {
            snprintf(g_vfx.fx_names[i], VFX_NAME_CAP, "custom_fx_%u", i);
        }
    }
    g_vfx.names_seeded = true;
}

void ed_ws_vfx_seed_moods(EdDocument *doc);
void ed_ws_vfx_seed_moods(EdDocument *doc) {
    if (!doc) return;
    if (doc->mood_count < VFX_MOOD_COUNT) {
        bool was_empty = (doc->mood_count == 0u);
        for (uint32_t i = doc->mood_count; i < VFX_MOOD_COUNT; ++i) {
            doc->moods[i] = vx_make_default_mood(i);
            snprintf(doc->mood_names[i], sizeof(doc->mood_names[i]), "%s", kMoodDefaultNames[i]);
        }
        doc->mood_count = VFX_MOOD_COUNT;
        if (was_empty) doc->active_mood = 0u;
    } else if (doc->mood_count > ED_MAX_MOODS) {
        doc->mood_count = ED_MAX_MOODS;
    }
    if (doc->active_mood >= doc->mood_count) doc->active_mood = 0u;
}

static void vx_ensure_doc_defaults(EdDocument *doc) {
    vx_seed_names();
    if (!doc) return;
    if (doc->vfx_count == 0u) {
        for (uint32_t i = 0u; i < VFX_STARTER_CNT; ++i) {
            doc->vfx_catalog[i] = vx_make_default_fx(i);
        }
        doc->vfx_count = VFX_STARTER_CNT;
    } else if (doc->vfx_count > VFX_MAX_EFFECTS) {
        doc->vfx_count = VFX_MAX_EFFECTS;
    }
    ed_ws_vfx_seed_moods(doc);
    if (doc->active_mood >= doc->mood_count) doc->active_mood = 0u;
    if (g_vfx.mood_b >= doc->mood_count) g_vfx.mood_b = (doc->mood_count > 1u) ? 1u : 0u;
    if (g_vfx.sel_fx >= doc->vfx_count) g_vfx.sel_fx = 0u;
}

static void vx_blend_mood(const BowEdMood *a, const BowEdMood *b, float t, BowEdMood *out) {
    t = vx_clampf(t, 0.0f, 1.0f);
    if (t <= 1e-5f) { *out = *a; return; }
    if (t >= 1.0f - 1e-5f) { *out = *b; return; }

    /* Spherical interpolation of sun direction unit vector. */
    float ca = cosf(a->sun_el_rad), cb = cosf(b->sun_el_rad);
    float ax = sinf(a->sun_az_rad) * ca, ay = sinf(a->sun_el_rad), az = -cosf(a->sun_az_rad) * ca;
    float bx = sinf(b->sun_az_rad) * cb, by = sinf(b->sun_el_rad), bz = -cosf(b->sun_az_rad) * cb;
    float dot = vx_clampf(ax * bx + ay * by + az * bz, -1.0f, 1.0f);
    float sx, sy, sz;
    if (dot > 0.9995f) {
        sx = vx_lerpf(ax, bx, t); sy = vx_lerpf(ay, by, t); sz = vx_lerpf(az, bz, t);
    } else {
        float th = acosf(dot);
        float st = sinf(th);
        float w0 = sinf((1.0f - t) * th) / st;
        float w1 = sinf(t * th) / st;
        sx = ax * w0 + bx * w1; sy = ay * w0 + by * w1; sz = az * w0 + bz * w1;
    }
    float sl = sqrtf(sx * sx + sy * sy + sz * sz);
    if (sl > 1e-6f) { sx /= sl; sy /= sl; sz /= sl; }
    out->sun_el_rad = asinf(vx_clampf(sy, -0.999f, 0.999f));
    out->sun_az_rad = atan2f(sx, -sz);

    out->sun_r              = vx_lerpf(a->sun_r, b->sun_r, t);
    out->sun_g              = vx_lerpf(a->sun_g, b->sun_g, t);
    out->sun_b              = vx_lerpf(a->sun_b, b->sun_b, t);
    out->sun_intensity      = vx_lerpf(a->sun_intensity, b->sun_intensity, t);
    out->turbidity          = vx_lerpf(a->turbidity, b->turbidity, t);
    out->cloud_cover        = vx_lerpf(a->cloud_cover, b->cloud_cover, t);
    out->zenith_r           = vx_lerpf(a->zenith_r, b->zenith_r, t);
    out->zenith_g           = vx_lerpf(a->zenith_g, b->zenith_g, t);
    out->zenith_b           = vx_lerpf(a->zenith_b, b->zenith_b, t);
    out->star_vis           = vx_lerpf(a->star_vis, b->star_vis, t);
    out->horizon_r          = vx_lerpf(a->horizon_r, b->horizon_r, t);
    out->horizon_g          = vx_lerpf(a->horizon_g, b->horizon_g, t);
    out->horizon_b          = vx_lerpf(a->horizon_b, b->horizon_b, t);
    out->venus_str          = vx_lerpf(a->venus_str, b->venus_str, t);
    out->fog_r              = vx_lerpf(a->fog_r, b->fog_r, t);
    out->fog_g              = vx_lerpf(a->fog_g, b->fog_g, t);
    out->fog_b              = vx_lerpf(a->fog_b, b->fog_b, t);
    out->fog_density        = vx_lerpf(a->fog_density, b->fog_density, t);
    out->fog_height_falloff = vx_lerpf(a->fog_height_falloff, b->fog_height_falloff, t);
    out->vol_scatter        = vx_lerpf(a->vol_scatter, b->vol_scatter, t);
    out->gtao_str           = vx_lerpf(a->gtao_str, b->gtao_str, t);
    out->water_tint         = vx_lerpf(a->water_tint, b->water_tint, t);
    out->exposure_ev        = vx_lerpf(a->exposure_ev, b->exposure_ev, t);
    out->bloom_str          = vx_lerpf(a->bloom_str, b->bloom_str, t);
    out->wind_speed         = vx_lerpf(a->wind_speed, b->wind_speed, t);
    out->wind_gust          = vx_lerpf(a->wind_gust, b->wind_gust, t);
}

static void vx_push_catalog(EdHostBridge *host, const EdDocument *doc) {
    if (host && host->upload_vfx_catalog && doc) {
        host->upload_vfx_catalog(host->user, doc->vfx_catalog, doc->vfx_count);
    }
}

static void vx_push_mood(EdHostBridge *host, const EdDocument *doc) {
    if (!g_vfx.mood_live || !host || !host->apply_mood || !doc) return;
    BowEdMood m;
    ed_ws_vfx_get_mood(doc, &m);
    host->apply_mood(host->user, &m);
}

static void vx_spawn_selected(EdHostBridge *host, uint32_t fx_id, const float pos[4]) {
    if (!host || !host->spawn_vfx_hero) return;
    const float up[4] = { 0.0f, 1.0f, 0.0f, 0.0f };
    float p[4] = { vx_fin(pos[0], 0.0f), vx_fin(pos[1], 4.0f), vx_fin(pos[2], -18.0f), 1.0f };
    host->spawn_vfx_hero(host->user, fx_id, p, up, vx_clampf(g_vfx.preview_scale, 0.1f, 8.0f));
}

static void vx_spawn_zoo(EdHostBridge *host, const EdDocument *doc) {
    if (!host || !host->spawn_vfx_hero || !doc) return;
    const uint32_t n = doc->vfx_count < 16u ? doc->vfx_count : 16u;
    const float up[4] = { 0.0f, 1.0f, 0.0f, 0.0f };
    for (uint32_t i = 0u; i < n; ++i) {
        float ang = ((float)i / (float)n) * (2.0f * VFX_PI);
        float p[4] = {
            g_vfx.cursor_ws[0] + cosf(ang) * 10.0f,
            g_vfx.cursor_ws[1],
            g_vfx.cursor_ws[2] + sinf(ang) * 10.0f,
            1.0f
        };
        host->spawn_vfx_hero(host->user, i, p, up, g_vfx.preview_scale);
    }
    ed_ui_toast(ED_TOAST_INFO, "Spawned VFX Zoo (%u effects)", n);
}

static void vx_set_debug_view(EdHostBridge *host, uint32_t v) {
    if (v >= VFX_DBG_COUNT) v = 0u;
    g_vfx.debug_view = v;
    if (host && host->set_debug_view) {
        host->set_debug_view(host->user, v);
    }
}

static void vx_trigger_erupt(EdHostBridge *host) {
    g_vfx.orr_hit_age  = 0.0f;
    g_vfx.orr_erupting = true;
    g_vfx.orr_autoplay = true;
    g_vfx.orr_recoil_m = 1.6f;
    if (host && host->set_orrery_preview) {
        host->set_orrery_preview(host->user, g_vfx.orr_tier, 0.0f, true);
    }
    const float op[4] = { VFX_ORRERY_CX, VFX_ORRERY_CY, VFX_ORRERY_CZ, 1.0f };
    vx_spawn_selected(host, VFX_FX_ORRERY_CORE_ERUPT, op);
    ed_ui_toast(ED_TOAST_OK, "Helion Orrery Erupt (Tier %u)", g_vfx.orr_tier);
}

/* -------------------------------------------------------------------------- */
/* Undo / Redo (`ED_DOM_VFX`)                                                 */
/* -------------------------------------------------------------------------- */

static void vx_undo_apply(void *user, const EdUndoEntry *e,
                          const void *payload, uint32_t len, bool is_redo) {
    (void)user; (void)is_redo;
    EdDocument *doc = g_vfx.last_doc ? g_vfx.last_doc : ed_core_get_doc();
    if (!doc || !e || !payload) return;
    if ((e->target_uid & 0xFFFF0000ULL) == VFX_UID_FX_BASE &&
        len == sizeof(VfxEffectDesc)) {
        uint32_t idx = (uint32_t)(e->target_uid & 0xFFFFu);
        if (idx < VFX_MAX_EFFECTS) {
            memcpy(&doc->vfx_catalog[idx], payload, sizeof(VfxEffectDesc));
            if (idx >= doc->vfx_count) doc->vfx_count = idx + 1u;
            g_vfx.sel_fx = idx;
            vx_push_catalog(g_vfx.last_host, doc);
        }
    } else if ((e->target_uid & 0xFFFF0000ULL) == VFX_UID_MOOD_BASE &&
               len == sizeof(BowEdMood)) {
        uint32_t idx = (uint32_t)(e->target_uid & 0xFFFFu);
        if (idx < ED_MAX_MOODS) {
            memcpy(&doc->moods[idx], payload, sizeof(BowEdMood));
            doc->active_mood = idx;
            vx_push_mood(g_vfx.last_host, doc);
        }
    }
}

static void vx_track_fx_edit(EdHostBridge *host, EdDocument *doc, uint32_t fx_id,
                             const VfxEffectDesc *pre, uint32_t ev, const char *label) {
    if (ev == ED_EDIT_NONE) return;
    if (ev & ED_EDIT_STARTED) {
        g_vfx.fx_before = *pre;
        g_vfx.fx_tx_open = true;
    }
    if (ev & ED_EDIT_CHANGED) {
        if (doc->vfx_catalog[fx_id].life_max < doc->vfx_catalog[fx_id].life_min) {
            doc->vfx_catalog[fx_id].life_max = doc->vfx_catalog[fx_id].life_min;
        }
        if (doc->vfx_catalog[fx_id].speed_max < doc->vfx_catalog[fx_id].speed_min) {
            doc->vfx_catalog[fx_id].speed_max = doc->vfx_catalog[fx_id].speed_min;
        }
        vx_push_catalog(host, doc);
    }
    if (ev & ED_EDIT_CANCELLED) {
        if (g_vfx.fx_tx_open) {
            doc->vfx_catalog[fx_id] = g_vfx.fx_before;
            vx_push_catalog(host, doc);
        }
        g_vfx.fx_tx_open = false;
    } else if (ev & ED_EDIT_COMMITTED) {
        const VfxEffectDesc *b = g_vfx.fx_tx_open ? &g_vfx.fx_before : pre;
        if (memcmp(b, &doc->vfx_catalog[fx_id], sizeof(VfxEffectDesc)) != 0) {
            ed_undo_push(ED_DOM_VFX, ED_OP_MODIFY, label,
                         VFX_UID_FX_BASE | fx_id, 0ULL, ED_REBUILD_NONE,
                         b, sizeof(VfxEffectDesc),
                         &doc->vfx_catalog[fx_id], sizeof(VfxEffectDesc));
        }
        g_vfx.fx_tx_open = false;
    }
}

static void vx_track_mood_edit(EdHostBridge *host, EdDocument *doc, uint32_t m_id,
                               const BowEdMood *pre, uint32_t ev, const char *label) {
    if (ev == ED_EDIT_NONE) return;
    if (ev & ED_EDIT_STARTED) {
        g_vfx.mood_before = *pre;
        g_vfx.mood_tx_open = true;
    }
    if (ev & ED_EDIT_CHANGED) {
        vx_push_mood(host, doc);
    }
    if (ev & ED_EDIT_CANCELLED) {
        if (g_vfx.mood_tx_open) {
            doc->moods[m_id] = g_vfx.mood_before;
            vx_push_mood(host, doc);
        }
        g_vfx.mood_tx_open = false;
    } else if (ev & ED_EDIT_COMMITTED) {
        const BowEdMood *b = g_vfx.mood_tx_open ? &g_vfx.mood_before : pre;
        if (memcmp(b, &doc->moods[m_id], sizeof(BowEdMood)) != 0) {
            ed_undo_push(ED_DOM_VFX, ED_OP_MODIFY, label,
                         VFX_UID_MOOD_BASE | m_id, 0ULL, ED_REBUILD_NONE,
                         b, sizeof(BowEdMood),
                         &doc->moods[m_id], sizeof(BowEdMood));
        }
        g_vfx.mood_tx_open = false;
    }
}

/* -------------------------------------------------------------------------- */
/* ShaderForge Manifest Polling                                               */
/* -------------------------------------------------------------------------- */

static void vx_refresh_manifest(EdHostBridge *host) {
    @autoreleasepool {
        char path[VFX_PATH_CAP];
        if (host && host->build_dir && host->build_dir[0]) {
            snprintf(path, sizeof(path), "%s/shaders.manifest.json", host->build_dir);
        } else if (host && host->root_dir && host->root_dir[0]) {
            snprintf(path, sizeof(path), "%s/build/shaders.manifest.json", host->root_dir);
        } else {
            snprintf(path, sizeof(path), "build/shaders.manifest.json");
        }

        NSString *ns = [NSString stringWithUTF8String:path];
        NSData *data = ns ? [NSData dataWithContentsOfFile:ns] : nil;
        if (!data) {
            if (g_vfx.lib_count == 0u) {
                static const char *const fb[4] = { "bow", "vfx", "horde", "pbr" };
                for (uint32_t i = 0u; i < 4u; ++i) {
                    memset(&g_vfx.libs[i], 0, sizeof(SfLibInfo));
                    snprintf(g_vfx.libs[i].name, sizeof(g_vfx.libs[i].name), "%s", fb[i]);
                    snprintf(g_vfx.libs[i].path, sizeof(g_vfx.libs[i].path), "build/%s.metallib", fb[i]);
                    snprintf(g_vfx.libs[i].sha8, sizeof(g_vfx.libs[i].sha8), "--------");
                }
                g_vfx.lib_count = 4u;
            }
            return;
        }

        id root = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![root isKindOfClass:[NSDictionary class]]) return;
        NSDictionary *dict = (NSDictionary *)root;

        if ([dict[@"compiler_version"] isKindOfClass:[NSString class]]) {
            snprintf(g_vfx.compiler_ver, sizeof(g_vfx.compiler_ver), "%s",
                     [(NSString *)dict[@"compiler_version"] UTF8String]);
        }
        if ([dict[@"manifest_hash"] isKindOfClass:[NSString class]]) {
            snprintf(g_vfx.manifest_hash8, sizeof(g_vfx.manifest_hash8), "%.8s",
                     [(NSString *)dict[@"manifest_hash"] UTF8String]);
        }

        NSDictionary *libs = [dict[@"libraries"] isKindOfClass:[NSDictionary class]]
                           ? dict[@"libraries"] : nil;
        if (!libs) return;

        NSArray *keys = [[libs allKeys] sortedArrayUsingSelector:@selector(compare:)];
        g_vfx.lib_count = 0u;
        g_vfx.total_air_hits = 0u;
        g_vfx.total_air_misses = 0u;

        for (id k in keys) {
            if (![k isKindOfClass:[NSString class]]) continue;
            if (g_vfx.lib_count >= VFX_MAX_LIBS) break;
            id val = libs[k];
            if (![val isKindOfClass:[NSDictionary class]]) continue;
            NSDictionary *ld = (NSDictionary *)val;

            SfLibInfo *li = &g_vfx.libs[g_vfx.lib_count++];
            memset(li, 0, sizeof(*li));
            snprintf(li->name, sizeof(li->name), "%s", [(NSString *)k UTF8String]);
            if ([ld[@"path"] isKindOfClass:[NSString class]]) {
                snprintf(li->path, sizeof(li->path), "%s", [(NSString *)ld[@"path"] UTF8String]);
            }
            if ([ld[@"sha256"] isKindOfClass:[NSString class]]) {
                snprintf(li->sha8, sizeof(li->sha8), "%.8s", [(NSString *)ld[@"sha256"] UTF8String]);
            }
            li->bytes        = [ld[@"bytes"] unsignedLongLongValue];
            li->unit_count   = [ld[@"units"] isKindOfClass:[NSArray class]]
                               ? (uint32_t)[(NSArray *)ld[@"units"] count] : 0u;
            li->entry_count  = [ld[@"entry_points"] isKindOfClass:[NSArray class]]
                               ? (uint32_t)[(NSArray *)ld[@"entry_points"] count] : 0u;
            li->cache_hits   = [ld[@"cache_hits"] unsignedIntValue];
            li->cache_misses = [ld[@"cache_misses"] unsignedIntValue];
            li->compile_ms   = [ld[@"compile_ms"] floatValue];
            li->link_ms      = [ld[@"link_ms"] floatValue];
            li->relinked     = [ld[@"relinked"] boolValue];

            g_vfx.total_air_hits   += li->cache_hits;
            g_vfx.total_air_misses += li->cache_misses;
        }
    }
}

/* -------------------------------------------------------------------------- */
/* Command Palette Callbacks                                                  */
/* -------------------------------------------------------------------------- */

static void vx_cmd_debug_view(void *user, uint32_t arg) {
    (void)user;
    vx_set_debug_view(g_vfx.last_host, arg);
}

static void vx_cmd_mood(void *user, uint32_t arg) {
    (void)user;
    EdDocument *doc = g_vfx.last_doc ? g_vfx.last_doc : ed_core_get_doc();
    if (!doc) return;
    vx_ensure_doc_defaults(doc);
    if (arg < doc->mood_count) {
        doc->active_mood = arg;
        g_vfx.mood_blend = 0.0f;
        vx_push_mood(g_vfx.last_host, doc);
    }
}

static void vx_cmd_action(void *user, uint32_t arg) {
    (void)user;
    EdHostBridge *h = g_vfx.last_host;
    if (arg == 0u) {
        if (h && h->shaders) {
            sp_trigger_reload(h->shaders, NULL);
            ed_ui_toast(ED_TOAST_INFO, "ShaderForge: recompiling all...");
        }
    } else if (arg == 1u) {
        vx_trigger_erupt(h);
    } else if (arg == 2u) {
        vx_spawn_selected(h, g_vfx.sel_fx, g_vfx.cursor_ws);
    }
}

/* -------------------------------------------------------------------------- */
/* Persistence (`catalog.json` & `moods.json`)                                */
/* -------------------------------------------------------------------------- */

static void vx_make_asset_path(EdHostBridge *host, const char *rel, char *out, size_t cap) {
    if (host && host->assets_dir && host->assets_dir[0]) {
        snprintf(out, cap, "%s/%s", host->assets_dir, rel);
    } else if (host && host->root_dir && host->root_dir[0]) {
        snprintf(out, cap, "%s/assets/%s", host->root_dir, rel);
    } else {
        snprintf(out, cap, "assets/%s", rel);
    }
}

static bool vx_save_catalog(EdHostBridge *host, const EdDocument *doc, bool full_fsync) {
    if (!doc) return false;
    vx_seed_names();
    @autoreleasepool {
        char path[VFX_PATH_CAP];
        vx_make_asset_path(host, "vfx/catalog.json", path, sizeof(path));
        if (!vx_ensure_dir_for(path)) return false;

        uint32_t cnt = doc->vfx_count > VFX_MAX_EFFECTS ? VFX_MAX_EFFECTS : doc->vfx_count;
        NSMutableArray *arr = [NSMutableArray arrayWithCapacity:cnt];
        for (uint32_t i = 0u; i < cnt; ++i) {
            const VfxEffectDesc *d = &doc->vfx_catalog[i];
            NSString *nm = [NSString stringWithUTF8String:g_vfx.fx_names[i]] ?: @"fx";
            [arr addObject:@{
                @"id":            @(i),
                @"name":          nm,
                @"pool_id":       @(d->pool_id),
                @"shape_kind":    @(d->shape_kind),
                @"render_mode":   @(d->render_mode),
                @"flags":         @(d->flags),
                @"life_min":      @(vx_fin(d->life_min, 0.5f)),
                @"life_max":      @(vx_fin(d->life_max, 1.0f)),
                @"speed_min":     @(vx_fin(d->speed_min, 0.0f)),
                @"speed_max":     @(vx_fin(d->speed_max, 1.0f)),
                @"spread_rad":    @(vx_fin(d->spread_rad, 0.5f)),
                @"inherit_vel":   @(vx_fin(d->inherit_vel, 0.0f)),
                @"shape_r0":      @(vx_fin(d->shape_r0, 0.0f)),
                @"shape_r1":      @(vx_fin(d->shape_r1, 0.5f)),
                @"gravity_scale": @(vx_fin(d->gravity_scale, 0.0f)),
                @"drag":          @(vx_fin(d->drag, 0.0f)),
                @"buoyancy":      @(vx_fin(d->buoyancy, 0.0f)),
                @"restitution":   @(vx_fin(d->restitution, 0.0f)),
                @"curl_amp":      @(vx_fin(d->curl_amp, 0.0f)),
                @"curl_freq":     @(vx_fin(d->curl_freq, 0.25f)),
                @"wind_w":        @(vx_fin(d->wind_w, 0.0f)),
                @"force_w":       @(vx_fin(d->force_w, 1.0f)),
                @"size_birth":    @(vx_fin(d->size_birth, 0.05f)),
                @"size_mid":      @(vx_fin(d->size_mid, 0.1f)),
                @"size_death":    @(vx_fin(d->size_death, 0.0f)),
                @"size_mid_t":    @(vx_clampf(d->size_mid_t, 0.0f, 1.0f)),
                @"col0":          @(d->col0),
                @"col1":          @(d->col1),
                @"col2":          @(d->col2),
                @"col3":          @(d->col3),
                @"emit_birth":    @(vx_fin(d->emit_birth, 1.0f)),
                @"emit_death":    @(vx_fin(d->emit_death, 0.0f)),
                @"stretch":       @(vx_fin(d->stretch, 1.0f)),
                @"atlas_child":   @(d->atlas_child)
            }];
        }

        NSDictionary *root = @{
            @"schema":      @1,
            @"abi_version": @(VFX_ABI_VERSION),
            @"abi_hash":    @(VFX_ABI_HASH),
            @"effects":     arr
        };
        NSJSONWritingOptions opts = NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys;
        NSData *data = [NSJSONSerialization dataWithJSONObject:root options:opts error:nil];
        if (!data) return false;
        char err[256] = {0};
        return ed_persist_write_atomic(path, data.bytes, data.length,
                                       full_fsync, NULL, err, sizeof(err));
    }
}

static bool vx_save_moods(EdHostBridge *host, const EdDocument *doc, bool full_fsync) {
    if (!doc) return false;
    @autoreleasepool {
        char path[VFX_PATH_CAP];
        vx_make_asset_path(host, "moods.json", path, sizeof(path));
        if (!vx_ensure_dir_for(path)) return false;

        uint32_t cnt = doc->mood_count > ED_MAX_MOODS ? ED_MAX_MOODS : doc->mood_count;
        NSMutableArray *arr = [NSMutableArray arrayWithCapacity:cnt];
        for (uint32_t i = 0u; i < cnt; ++i) {
            const BowEdMood *m = &doc->moods[i];
            NSString *nm = [NSString stringWithUTF8String:doc->mood_names[i]] ?: @"Mood";
            [arr addObject:@{
                @"name":               nm,
                @"sun_az_rad":         @(vx_fin(m->sun_az_rad, 0.0f)),
                @"sun_el_rad":         @(vx_fin(m->sun_el_rad, 0.3f)),
                @"sun_r":              @(vx_fin(m->sun_r, 1.0f)),
                @"sun_g":              @(vx_fin(m->sun_g, 0.8f)),
                @"sun_b":              @(vx_fin(m->sun_b, 0.5f)),
                @"sun_intensity":      @(vx_fin(m->sun_intensity, 6.0f)),
                @"turbidity":          @(vx_fin(m->turbidity, 3.0f)),
                @"cloud_cover":        @(vx_fin(m->cloud_cover, 0.3f)),
                @"zenith_r":           @(vx_fin(m->zenith_r, 0.14f)),
                @"zenith_g":           @(vx_fin(m->zenith_g, 0.26f)),
                @"zenith_b":           @(vx_fin(m->zenith_b, 0.48f)),
                @"star_vis":           @(vx_fin(m->star_vis, 0.0f)),
                @"horizon_r":          @(vx_fin(m->horizon_r, 0.9f)),
                @"horizon_g":          @(vx_fin(m->horizon_g, 0.6f)),
                @"horizon_b":          @(vx_fin(m->horizon_b, 0.4f)),
                @"venus_str":          @(vx_fin(m->venus_str, 0.1f)),
                @"fog_r":              @(vx_fin(m->fog_r, 0.8f)),
                @"fog_g":              @(vx_fin(m->fog_g, 0.6f)),
                @"fog_b":              @(vx_fin(m->fog_b, 0.4f)),
                @"fog_density":        @(vx_fin(m->fog_density, 0.005f)),
                @"fog_height_falloff": @(vx_fin(m->fog_height_falloff, 0.03f)),
                @"vol_scatter":        @(vx_fin(m->vol_scatter, 0.4f)),
                @"gtao_str":           @(vx_fin(m->gtao_str, 0.85f)),
                @"water_tint":         @(vx_fin(m->water_tint, 0.35f)),
                @"exposure_ev":        @(vx_fin(m->exposure_ev, 0.0f)),
                @"bloom_str":          @(vx_fin(m->bloom_str, 0.05f)),
                @"wind_speed":         @(vx_fin(m->wind_speed, 4.0f)),
                @"wind_gust":          @(vx_fin(m->wind_gust, 0.3f))
            }];
        }

        NSDictionary *root = @{
            @"schema":      @1,
            @"active_mood": @(doc->active_mood),
            @"moods":       arr
        };
        NSJSONWritingOptions opts = NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys;
        NSData *data = [NSJSONSerialization dataWithJSONObject:root options:opts error:nil];
        if (!data) return false;
        char err[256] = {0};
        return ed_persist_write_atomic(path, data.bytes, data.length,
                                       full_fsync, NULL, err, sizeof(err));
    }
}

bool ed_ws_vfx_save(EdHostBridge *host, const EdDocument *doc, bool full_fsync) {
    if (!doc) return false;
    bool ok_cat  = vx_save_catalog(host, doc, full_fsync);
    bool ok_mood = vx_save_moods(host, doc, full_fsync);
    if (ok_cat && ok_mood) {
        ed_undo_mark_saved(ED_DOM_VFX);
    }
    return ok_cat && ok_mood;
}

static NSData *vx_read_nsdata(const char *path) {
    uint8_t *bytes = NULL;
    size_t len = 0;
    if (ed_persist_read_file(path, &bytes, &len) && bytes && len > 0) {
        NSData *d = [NSData dataWithBytes:bytes length:len];
        free(bytes);
        return d;
    }
    if (bytes) free(bytes);
    NSString *ns = [NSString stringWithUTF8String:path];
    return ns ? [NSData dataWithContentsOfFile:ns] : nil;
}

bool ed_ws_vfx_load(EdHostBridge *host, EdDocument *doc) {
    if (!doc) return false;
    vx_ensure_doc_defaults(doc);
    bool any_ok = false;

    @autoreleasepool {
        char cpath[VFX_PATH_CAP];
        vx_make_asset_path(host, "vfx/catalog.json", cpath, sizeof(cpath));
        NSData *cdata = vx_read_nsdata(cpath);
        if (cdata) {
            id root = [NSJSONSerialization JSONObjectWithData:cdata options:0 error:nil];
            if ([root isKindOfClass:[NSDictionary class]]) {
                NSDictionary *rd = (NSDictionary *)root;
                uint32_t h = [rd[@"abi_hash"] unsignedIntValue];
                if (h != 0u && h != VFX_ABI_HASH) {
                    ed_ui_toast(ED_TOAST_WARN, "catalog.json ABI hash mismatch (0x%08X)", h);
                }
                NSArray *arr = [rd[@"effects"] isKindOfClass:[NSArray class]] ? rd[@"effects"] : nil;
                if (arr) {
                    uint32_t max_cnt = doc->vfx_count;
                    for (id item in arr) {
                        if (![item isKindOfClass:[NSDictionary class]]) continue;
                        NSDictionary *ed = (NSDictionary *)item;
                        uint32_t idv = [ed[@"id"] unsignedIntValue];
                        if (idv >= VFX_MAX_EFFECTS) continue;
                        VfxEffectDesc d = vx_make_default_fx(idv);
                        if ([ed[@"name"] isKindOfClass:[NSString class]]) {
                            snprintf(g_vfx.fx_names[idv], VFX_NAME_CAP, "%s",
                                     [(NSString *)ed[@"name"] UTF8String]);
                        }
                        d.pool_id       = [ed[@"pool_id"] unsignedIntValue] % VFX_POOL_COUNT;
                        d.shape_kind    = [ed[@"shape_kind"] unsignedIntValue] % 9u;
                        d.render_mode   = [ed[@"render_mode"] unsignedIntValue] % 6u;
                        d.flags         = [ed[@"flags"] unsignedIntValue];
                        d.life_min      = vx_clampf([ed[@"life_min"] floatValue], 0.01f, 60.0f);
                        d.life_max      = vx_clampf([ed[@"life_max"] floatValue], d.life_min, 60.0f);
                        d.speed_min     = vx_clampf([ed[@"speed_min"] floatValue], 0.0f, 200.0f);
                        d.speed_max     = vx_clampf([ed[@"speed_max"] floatValue], d.speed_min, 200.0f);
                        d.spread_rad    = vx_clampf([ed[@"spread_rad"] floatValue], 0.0f, VFX_PI);
                        d.inherit_vel   = vx_clampf([ed[@"inherit_vel"] floatValue], -2.0f, 2.0f);
                        d.shape_r0      = vx_clampf([ed[@"shape_r0"] floatValue], 0.0f, 100.0f);
                        d.shape_r1      = vx_clampf([ed[@"shape_r1"] floatValue], 0.0f, 100.0f);
                        d.gravity_scale = vx_clampf([ed[@"gravity_scale"] floatValue], -5.0f, 5.0f);
                        d.drag          = vx_clampf([ed[@"drag"] floatValue], 0.0f, 20.0f);
                        d.buoyancy      = vx_clampf([ed[@"buoyancy"] floatValue], -5.0f, 5.0f);
                        d.restitution   = vx_clampf([ed[@"restitution"] floatValue], 0.0f, 1.5f);
                        d.curl_amp      = vx_clampf([ed[@"curl_amp"] floatValue], 0.0f, 30.0f);
                        d.curl_freq     = vx_clampf([ed[@"curl_freq"] floatValue], 0.0f, 10.0f);
                        d.wind_w        = vx_clampf([ed[@"wind_w"] floatValue], 0.0f, 5.0f);
                        d.force_w       = vx_clampf([ed[@"force_w"] floatValue], 0.0f, 5.0f);
                        d.size_birth    = vx_clampf([ed[@"size_birth"] floatValue], 0.0f, 20.0f);
                        d.size_mid      = vx_clampf([ed[@"size_mid"] floatValue], 0.0f, 20.0f);
                        d.size_death    = vx_clampf([ed[@"size_death"] floatValue], 0.0f, 20.0f);
                        d.size_mid_t    = vx_clampf([ed[@"size_mid_t"] floatValue], 0.0f, 1.0f);
                        d.col0          = [ed[@"col0"] unsignedIntValue];
                        d.col1          = [ed[@"col1"] unsignedIntValue];
                        d.col2          = [ed[@"col2"] unsignedIntValue];
                        d.col3          = [ed[@"col3"] unsignedIntValue];
                        d.emit_birth    = vx_clampf([ed[@"emit_birth"] floatValue], 0.0f, 64.0f);
                        d.emit_death    = vx_clampf([ed[@"emit_death"] floatValue], 0.0f, 64.0f);
                        d.stretch       = vx_clampf([ed[@"stretch"] floatValue], 0.0f, 10.0f);
                        d.atlas_child   = [ed[@"atlas_child"] unsignedIntValue];
                        doc->vfx_catalog[idv] = d;
                        if (idv + 1u > max_cnt) max_cnt = idv + 1u;
                    }
                    doc->vfx_count = max_cnt;
                    vx_push_catalog(host, doc);
                    any_ok = true;
                }
            }
        }

        char mpath[VFX_PATH_CAP];
        vx_make_asset_path(host, "moods.json", mpath, sizeof(mpath));
        NSData *mdata = vx_read_nsdata(mpath);
        if (mdata) {
            id root = [NSJSONSerialization JSONObjectWithData:mdata options:0 error:nil];
            if ([root isKindOfClass:[NSDictionary class]]) {
                NSDictionary *rd = (NSDictionary *)root;
                NSArray *arr = [rd[@"moods"] isKindOfClass:[NSArray class]] ? rd[@"moods"] : nil;
                if (arr && arr.count > 0u) {
                    uint32_t cnt = 0u;
                    for (id item in arr) {
                        if (![item isKindOfClass:[NSDictionary class]]) continue;
                        if (cnt >= ED_MAX_MOODS) break;
                        NSDictionary *md = (NSDictionary *)item;
                        BowEdMood m = vx_make_default_mood(cnt);
                        m.sun_az_rad         = vx_fin([md[@"sun_az_rad"] floatValue], m.sun_az_rad);
                        m.sun_el_rad         = vx_clampf([md[@"sun_el_rad"] floatValue], -0.2f, 1.55f);
                        m.sun_r              = vx_clampf([md[@"sun_r"] floatValue], 0.0f, 4.0f);
                        m.sun_g              = vx_clampf([md[@"sun_g"] floatValue], 0.0f, 4.0f);
                        m.sun_b              = vx_clampf([md[@"sun_b"] floatValue], 0.0f, 4.0f);
                        m.sun_intensity      = vx_clampf([md[@"sun_intensity"] floatValue], 0.0f, 30.0f);
                        m.turbidity          = vx_clampf([md[@"turbidity"] floatValue], 1.0f, 12.0f);
                        m.cloud_cover        = vx_clampf([md[@"cloud_cover"] floatValue], 0.0f, 1.0f);
                        m.zenith_r           = vx_clampf([md[@"zenith_r"] floatValue], 0.0f, 4.0f);
                        m.zenith_g           = vx_clampf([md[@"zenith_g"] floatValue], 0.0f, 4.0f);
                        m.zenith_b           = vx_clampf([md[@"zenith_b"] floatValue], 0.0f, 4.0f);
                        m.star_vis           = vx_clampf([md[@"star_vis"] floatValue], 0.0f, 1.0f);
                        m.horizon_r          = vx_clampf([md[@"horizon_r"] floatValue], 0.0f, 4.0f);
                        m.horizon_g          = vx_clampf([md[@"horizon_g"] floatValue], 0.0f, 4.0f);
                        m.horizon_b          = vx_clampf([md[@"horizon_b"] floatValue], 0.0f, 4.0f);
                        m.venus_str          = vx_clampf([md[@"venus_str"] floatValue], 0.0f, 2.0f);
                        m.fog_r              = vx_clampf([md[@"fog_r"] floatValue], 0.0f, 2.0f);
                        m.fog_g              = vx_clampf([md[@"fog_g"] floatValue], 0.0f, 2.0f);
                        m.fog_b              = vx_clampf([md[@"fog_b"] floatValue], 0.0f, 2.0f);
                        m.fog_density        = vx_clampf([md[@"fog_density"] floatValue], 0.0f, 0.1f);
                        m.fog_height_falloff = vx_clampf([md[@"fog_height_falloff"] floatValue], 0.0f, 0.5f);
                        m.vol_scatter        = vx_clampf([md[@"vol_scatter"] floatValue], 0.0f, 2.0f);
                        m.gtao_str           = vx_clampf([md[@"gtao_str"] floatValue], 0.0f, 2.0f);
                        m.water_tint         = vx_clampf([md[@"water_tint"] floatValue], 0.0f, 1.0f);
                        m.exposure_ev        = vx_clampf([md[@"exposure_ev"] floatValue], -4.0f, 4.0f);
                        m.bloom_str          = vx_clampf([md[@"bloom_str"] floatValue], 0.0f, 0.5f);
                        m.wind_speed         = vx_clampf([md[@"wind_speed"] floatValue], 0.0f, 30.0f);
                        m.wind_gust          = vx_clampf([md[@"wind_gust"] floatValue], 0.0f, 2.0f);
                        doc->moods[cnt] = m;
                        if ([md[@"name"] isKindOfClass:[NSString class]]) {
                            snprintf(doc->mood_names[cnt], sizeof(doc->mood_names[cnt]), "%s",
                                     [(NSString *)md[@"name"] UTF8String]);
                        }
                        cnt++;
                    }
                    if (cnt > 0u) {
                        doc->mood_count = cnt;
                        uint32_t am = [rd[@"active_mood"] unsignedIntValue];
                        doc->active_mood = am < cnt ? am : 0u;
                        vx_push_mood(host, doc);
                        any_ok = true;
                    }
                }
            }
        }
    }
    return any_ok;
}

/* -------------------------------------------------------------------------- */
/* Public Queries & Lifecycle                                                 */
/* -------------------------------------------------------------------------- */

void ed_ws_vfx_get_mood(const EdDocument *doc, BowEdMood *out) {
    if (!out) return;
    if (!doc || doc->mood_count == 0u) {
        *out = vx_make_default_mood(0u);
        return;
    }
    uint32_t ia = doc->active_mood < doc->mood_count ? doc->active_mood : 0u;
    uint32_t ib = g_vfx.mood_b < doc->mood_count ? g_vfx.mood_b : ia;
    vx_blend_mood(&doc->moods[ia], &doc->moods[ib], g_vfx.mood_blend, out);
}

uint32_t ed_ws_vfx_get_debug_view(void) {
    return g_vfx.debug_view;
}

void ed_ws_vfx_get_orrery_tuning(uint32_t *out_tier, float *out_hit_age,
                                 float out_ring_speeds[4], float *out_recoil_m,
                                 float *out_core_scale, float *out_spin_mult) {
    if (out_tier)       *out_tier       = g_vfx.orr_tier;
    if (out_hit_age)    *out_hit_age    = g_vfx.orr_hit_age;
    if (out_ring_speeds) {
        out_ring_speeds[0] = g_vfx.orr_ring_speed[0];
        out_ring_speeds[1] = g_vfx.orr_ring_speed[1];
        out_ring_speeds[2] = g_vfx.orr_ring_speed[2];
        out_ring_speeds[3] = 0.0f;
    }
    if (out_recoil_m)   *out_recoil_m   = g_vfx.orr_recoil_m;
    if (out_core_scale) *out_core_scale = g_vfx.orr_core_scale;
    if (out_spin_mult)  *out_spin_mult  = g_vfx.orr_spin_mult;
}

void ed_ws_vfx_init(EdHostBridge *host) {
    g_vfx.last_host = host;
    vx_seed_names();
    ed_undo_register_domain(ED_DOM_VFX, vx_undo_apply, NULL);
    vx_refresh_manifest(host);
    vx_ensure_mat_cpu(host);
    vx_ensure_atmos(host);

    if (!g_vfx.inited) {
        /* Register Cmd+K palette commands (actions, moods, debug views). */
        EdCmdItem ci;
        memset(&ci, 0, sizeof(ci));
        ci.ws_mask = 0xFFu;

        ci.prefix = '/';
        snprintf(ci.category, sizeof(ci.category), "Shader");
        snprintf(ci.label, sizeof(ci.label), "Recompile All Shaders");
        snprintf(ci.keycap, sizeof(ci.keycap), "Shift+Cmd+R");
        ci.fn = vx_cmd_action; ci.arg = 0u;
        ed_core_register_cmd(&ci);

        ci.keycap[0] = '\0';
        for (uint32_t i = 0u; i < VFX_DBG_COUNT; ++i) {
            snprintf(ci.label, sizeof(ci.label), "Debug View: %s", kDbgLong[i]);
            ci.fn = vx_cmd_debug_view; ci.arg = i;
            ed_core_register_cmd(&ci);
        }

        ci.prefix = '@';
        snprintf(ci.category, sizeof(ci.category), "VFX");
        snprintf(ci.label, sizeof(ci.label), "Erupt Helion Orrery");
        ci.fn = vx_cmd_action; ci.arg = 1u;
        ed_core_register_cmd(&ci);

        snprintf(ci.label, sizeof(ci.label), "Spawn Selected VFX at Cursor");
        ci.fn = vx_cmd_action; ci.arg = 2u;
        ed_core_register_cmd(&ci);

        snprintf(ci.category, sizeof(ci.category), "Mood");
        for (uint32_t i = 0u; i < VFX_MOOD_COUNT; ++i) {
            snprintf(ci.label, sizeof(ci.label), "Mood: %s", kMoodDefaultNames[i]);
            ci.fn = vx_cmd_mood; ci.arg = i;
            ed_core_register_cmd(&ci);
        }
        g_vfx.inited = true;
    }
}

static EdShaderEditor    g_shader_ed;
static bool              g_shader_ed_inited;
static uint64_t          g_shader_ed_err_hash;
static bool              g_shader_ed_had_err;

static void vx_on_shader_save(void *user, const char *abs_path, const char *rel_path) {
    (void)abs_path;
    EdHostBridge *h = g_vfx.last_host ? g_vfx.last_host : (EdHostBridge *)user;
    const char *label = (rel_path && rel_path[0]) ? rel_path : "shader";
    if (h && h->shaders) {
        sp_trigger_reload(h->shaders, NULL);
        ed_shader_ed_set_status(&g_shader_ed, "Saved — ShaderForge reloading...", false);
        ed_ui_toast(ED_TOAST_INFO, "Saved %s — recompiling shaders...", label);
    } else {
        ed_ui_toast(ED_TOAST_OK, "Saved %s", label);
    }
}

static void vx_ensure_shader_ed(EdHostBridge *host) {
    if (g_shader_ed_inited) return;
    char sdir[ED_SED_PATH_MAX];
    if (host && host->root_dir && host->root_dir[0]) {
        snprintf(sdir, sizeof(sdir), "%s/shaders", host->root_dir);
    } else {
        snprintf(sdir, sizeof(sdir), "shaders");
    }
    ed_shader_ed_init(&g_shader_ed, sdir, vx_on_shader_save, host);
    (void)ed_shader_ed_open_file(&g_shader_ed, "bow.metal");
    g_shader_ed_err_hash = 0u;
    g_shader_ed_had_err  = false;
    g_shader_ed_inited   = true;
}

static void vx_sync_shader_ed_diags(const ShaderPipeline *sp) {
    if (!g_shader_ed_inited) return;
    const char *err = sp ? sp_last_error(sp) : "";
    if (err && err[0]) {
        uint64_t h = ed_persist_fnv1a64(err, strlen(err));
        if (!g_shader_ed_had_err || h != g_shader_ed_err_hash) {
            (void)ed_shader_ed_set_diagnostics(&g_shader_ed, err);
            g_shader_ed_err_hash = h;
            g_shader_ed_had_err  = true;
        }
    } else if (g_shader_ed_had_err) {
        ed_shader_ed_clear_diagnostics(&g_shader_ed);
        g_shader_ed_err_hash = 0u;
        g_shader_ed_had_err  = false;
    }
}

static EdShaderGraph     g_shader_graph;
static bool              g_shader_graph_inited;
static bool              g_shader_graph_gpu_inited;
static id<MTLDevice>     g_vfx_mtl_dev;

static void vx_ensure_shader_graph(const EdHostBridge *host) {
    if (!g_shader_graph_inited) {
        ed_shader_graph_init(&g_shader_graph); /* loads Molten Obsidian preset */
        @autoreleasepool {
            BOOL in_app = [[NSBundle mainBundle].bundlePath hasSuffix:@".app"];
            if (in_app) {
                NSString *desk = [NSHomeDirectory() stringByAppendingPathComponent:@"Desktop"];
                NSString *mp = [desk stringByAppendingPathComponent:@"user_surface.metal"];
                NSString *gp = [desk stringByAppendingPathComponent:@"user_surface.sgraph.json"];
                const char *mc = mp.fileSystemRepresentation;
                const char *gc = gp.fileSystemRepresentation;
                if (mc && mc[0]) {
                    snprintf(g_shader_graph.metal_path, sizeof(g_shader_graph.metal_path), "%s", mc);
                }
                if (gc && gc[0]) {
                    snprintf(g_shader_graph.graph_path, sizeof(g_shader_graph.graph_path), "%s", gc);
                }
            } else {
                if (host && host->root_dir && host->root_dir[0]) {
                    snprintf(g_shader_graph.metal_path, sizeof(g_shader_graph.metal_path),
                             "%s/shaders/user/user_surface.metal", host->root_dir);
                } else {
                    snprintf(g_shader_graph.metal_path, sizeof(g_shader_graph.metal_path),
                             "shaders/user/user_surface.metal");
                }
                if (host && host->assets_dir && host->assets_dir[0]) {
                    snprintf(g_shader_graph.graph_path, sizeof(g_shader_graph.graph_path),
                             "%s/materials/user_surface.sgraph.json", host->assets_dir);
                }
            }
        }
        g_shader_graph_inited = true;
    }
    if (g_vfx_mtl_dev && !g_shader_graph_gpu_inited) {
        g_shader_graph_gpu_inited = ed_shader_graph_init_gpu(&g_shader_graph, g_vfx_mtl_dev,
                                                             ED_SG_DEFAULT_IMAGE_SLOT);
    }
}

static void vx_open_graph_in_code(EdHostBridge *host) {
    vx_ensure_shader_graph(host);
    if (!ed_shader_graph_save_metal(&g_shader_graph, NULL)) {
        ed_ui_toast(ED_TOAST_ERR, "Failed saving %s", g_shader_graph.metal_path);
        return;
    }
    vx_ensure_shader_ed(host);
    (void)ed_shader_ed_refresh_files(&g_shader_ed);
    if (ed_shader_ed_open_file(&g_shader_ed, g_shader_graph.metal_path)) {
        (void)ed_shader_ed_revert(&g_shader_ed);
        ed_ws_vfx_open_code();
        ed_ui_toast(ED_TOAST_OK, "Opened %s in Code Editor", g_shader_graph.metal_path);
    } else {
        ed_ui_toast(ED_TOAST_WARN, "Saved %s", g_shader_graph.metal_path);
    }
}

void ed_ws_vfx_shutdown(void) {
    ed_ws_vfx_shutdown_metal();
    if (g_shader_ed_inited) {
        ed_shader_ed_shutdown(&g_shader_ed);
        g_shader_ed_inited   = false;
        g_shader_ed_err_hash = 0u;
        g_shader_ed_had_err  = false;
    }
    g_shader_graph_inited  = false;
    g_vfx.graph_open       = false;
    g_vfx.graph_expand_req = false;
    g_vfx.code_wants_text  = false;
    g_mat_last_bank    = NULL;
    g_mat_cpu_inited   = false;
    g_atmos_inited     = false;
    g_vfx.loop_preview = false;
    g_vfx.fx_tx_open   = false;
    g_vfx.mood_tx_open = false;
}

void ed_ws_vfx_open_code(void) {
    g_vfx.code_open       = true;
    g_vfx.graph_open      = false;
    g_vfx.force_err_log   = false;
    g_vfx.code_expand_req = true;
    vx_ensure_shader_ed(g_vfx.last_host);
}

void ed_ws_vfx_open_graph(void) {
    g_vfx.graph_open       = true;
    g_vfx.code_open        = false;
    g_vfx.code_wants_text  = false;
    g_vfx.force_err_log    = false;
    g_vfx.graph_expand_req = true;
    vx_ensure_shader_graph(g_vfx.last_host);
    g_shader_graph.needs_fit = true;
}

bool ed_ws_vfx_wants_text(void) {
    return g_vfx.code_open && g_shader_ed_inited &&
           (g_vfx.code_wants_text || ed_shader_ed_wants_text(&g_shader_ed));
}

void ed_ws_vfx_open_materials(void) {
    g_vfx.right_tab = 3;
}

bool ed_ws_vfx_is_materials_open(void) {
    return g_vfx.right_tab == 3;
}

EdMatStudio *ed_ws_vfx_get_mat_studio(void) {
    vx_ensure_mat_cpu(g_vfx.last_host);
    return &g_mat_studio;
}

void ed_ws_vfx_open_atmos(void) {
    vx_ensure_atmos(g_vfx.last_host);
    g_vfx.right_tab   = 1;
    g_vfx.mood_subtab = 0;
}

EdAtmosState *ed_ws_vfx_get_atmos(void) {
    vx_ensure_atmos(g_vfx.last_host);
    return &g_atmos;
}

bool ed_ws_vfx_init_metal(id<MTLDevice> dev, id<MTLLibrary> lib) {
    if (!dev || !lib) return false;
    g_vfx_mtl_dev = dev;
    vx_ensure_mat_cpu(g_vfx.last_host);
    g_mat_gpu_inited = ed_mat_studio_init(&g_mat_studio, dev, lib,
                                          ED_MAT_PREVIEW_DIM_DEFAULT,
                                          ED_MAT_DEFAULT_IMAGE_SLOT);
    if (g_shader_graph_inited && !g_shader_graph_gpu_inited) {
        g_shader_graph_gpu_inited = ed_shader_graph_init_gpu(&g_shader_graph, dev,
                                                             ED_SG_DEFAULT_IMAGE_SLOT);
    }
    return g_mat_gpu_inited;
}

void ed_ws_vfx_shutdown_metal(void) {
    if (g_shader_graph_gpu_inited) {
        ed_shader_graph_shutdown_gpu(&g_shader_graph);
        g_shader_graph_gpu_inited = false;
    }
    if (g_mat_gpu_inited) {
        ed_mat_studio_shutdown(&g_mat_studio);
        g_mat_gpu_inited = false;
    }
    g_vfx_mtl_dev = nil;
}

bool ed_ws_vfx_encode_preview(id<MTLCommandBuffer> cb, const PbrTexBank *pbr_bank, float dt) {
    if (pbr_bank) g_mat_last_bank = pbr_bank;
    if (!g_mat_gpu_inited || !cb || !pbr_bank) return false;
    return ed_mat_studio_render(&g_mat_studio, cb, pbr_bank, dt);
}

void ed_ws_vfx_enter(EdWsCtx *ctx) {
    if (!ctx) return;
    g_vfx.last_host = ctx->host;
    g_vfx.last_doc  = ctx->doc;
    vx_ensure_doc_defaults(ctx->doc);
    if (ctx->dock) {
        ctx->dock->has_bottom  = true;
        ctx->dock->bottom_open = true;
        if (ctx->dock->bottom_h < ED_UI_BOTTOM_MIN_H) {
            ctx->dock->bottom_h = 188.0f;
        }
    }
    vx_refresh_manifest(ctx->host);
    g_vfx.last_manifest_poll_s = ctx->now_s;
}

void ed_ws_vfx_leave(EdWsCtx *ctx) {
    g_vfx.code_wants_text = false;
    (void)ctx;
    g_vfx.loop_preview = false;
    g_vfx.drag_size_pt = -1;
}

/* -------------------------------------------------------------------------- */
/* Left Dock: Searchable `VfxEffectDesc[128]` Catalog (`A0..A5`)              */
/* -------------------------------------------------------------------------- */

static void vx_draw_left_dock(EdWsCtx *ctx) {
    if (ctx->left_pt.w <= ED_UI_RAIL_W + 4.0f || ctx->left_pt.h < 60.0f) return;
    EdHostBridge *host = ctx->host;
    EdDocument   *doc  = ctx->doc;

    if (!ed_ui_panel_begin("VFX Catalog", ctx->left_pt, true)) return;

    ed_ui_search_box("vfx_search", g_vfx.search, sizeof(g_vfx.search), "Search fx / A0..A5");
    ed_ui_spacing(2.0f);

    /* Pool filter chips (2 compact rows of 4) */
    ed_ui_row_begin(4, NULL);
    if (ed_ui_chip("All", g_vfx.pool_filter == -1)) g_vfx.pool_filter = -1;
    if (ed_ui_chip("A0",  g_vfx.pool_filter == 0))  g_vfx.pool_filter = 0;
    if (ed_ui_chip("A1",  g_vfx.pool_filter == 1))  g_vfx.pool_filter = 1;
    if (ed_ui_chip("A2",  g_vfx.pool_filter == 2))  g_vfx.pool_filter = 2;
    ed_ui_row_end();

    ed_ui_row_begin(4, NULL);
    if (ed_ui_chip("A3", g_vfx.pool_filter == 3)) g_vfx.pool_filter = 3;
    if (ed_ui_chip("A4", g_vfx.pool_filter == 4)) g_vfx.pool_filter = 4;
    if (ed_ui_chip("A5", g_vfx.pool_filter == 5)) g_vfx.pool_filter = 5;
    if (ed_ui_button("+New", ED_BTN_GHOST)) {
        if (doc->vfx_count < VFX_MAX_EFFECTS) {
            uint32_t ni = doc->vfx_count++;
            doc->vfx_catalog[ni] = doc->vfx_catalog[g_vfx.sel_fx];
            snprintf(g_vfx.fx_names[ni], VFX_NAME_CAP, "custom_%u", ni);
            g_vfx.sel_fx = ni;
            vx_push_catalog(host, doc);
            ed_ui_toast(ED_TOAST_OK, "Added FX #%u", ni);
        } else {
            ed_ui_toast(ED_TOAST_WARN, "Catalog full (%u)", VFX_MAX_EFFECTS);
        }
    }
    ed_ui_row_end();

    /* 1-click Spawn / Loop / Zoo / Save */
    static const float kActW[4] = { 1.32f, 0.92f, 0.84f, 0.92f };
    ed_ui_row_begin(4, kActW);
    if (ed_ui_button("Spawn", ED_BTN_PRIMARY)) {
        vx_spawn_selected(host, g_vfx.sel_fx, g_vfx.cursor_ws);
    }
    if (ed_ui_chip("Loop", g_vfx.loop_preview)) {
        g_vfx.loop_preview = !g_vfx.loop_preview;
        g_vfx.loop_accum_s = g_vfx.loop_interval_s;
    }
    if (ed_ui_button("Zoo", ED_BTN_DEFAULT)) {
        vx_spawn_zoo(host, doc);
    }
    if (ed_ui_button("Save", ED_BTN_GHOST)) {
        if (vx_save_catalog(host, doc, true)) {
            ed_undo_mark_saved(ED_DOM_VFX);
            ed_ui_toast(ED_TOAST_OK, "Saved vfx/catalog.json (%u)", doc->vfx_count);
        } else {
            ed_ui_toast(ED_TOAST_ERR, "Failed saving catalog.json");
        }
    }
    ed_ui_row_end();

    ed_ui_separator();

    /* Grouped A0..A5 catalog entries */
    for (uint32_t p = 0u; p < VFX_POOL_COUNT; ++p) {
        if (g_vfx.pool_filter >= 0 && (uint32_t)g_vfx.pool_filter != p) continue;

        uint32_t matches[VFX_MAX_EFFECTS];
        uint32_t mc = 0u;
        for (uint32_t i = 0u; i < doc->vfx_count; ++i) {
            if ((doc->vfx_catalog[i].pool_id % VFX_POOL_COUNT) != p) continue;
            if (g_vfx.search[0]) {
                char idbuf[16];
                snprintf(idbuf, sizeof(idbuf), "%u", i);
                if (!vx_str_icontains(g_vfx.fx_names[i], g_vfx.search) &&
                    !vx_str_icontains(kPoolShort[p], g_vfx.search) &&
                    !vx_str_icontains(idbuf, g_vfx.search)) {
                    continue;
                }
            }
            matches[mc++] = i;
        }
        if (mc == 0u) continue;

        char hdr[48];
        snprintf(hdr, sizeof(hdr), "%s (%u)", kPoolLong[p], mc);
        ed_ui_push_id_u64(0x5000ULL + p);
        bool open = ed_ui_section(hdr, true);
        if (open) {
            for (uint32_t m = 0u; m < mc; ++m) {
                uint32_t idx = matches[m];
                const VfxEffectDesc *d = &doc->vfx_catalog[idx];
                bool sel = (idx == g_vfx.sel_fx);
                EdRect rr = ed_ui_next_rect(20.0f);
                if (rr.w <= 16.0f) continue;

                ed_ui_push_id_u64(idx);
                if (ed_ui_button_at(rr, "", sel ? ED_BTN_PRIMARY : ED_BTN_GHOST)) {
                    g_vfx.sel_fx = idx;
                }
                /* Color swatch (col1) */
                uint32_t sw = ed_col_with_alpha(vx_rgba8_to_argb(d->col1), 1.0f);
                ed_ui_draw_rect((EdRect){ rr.x + 4.0f, rr.y + 5.0f, 10.0f, 10.0f },
                                2.0f, sw, ED_COL_BORDER, 1.0f);
                /* Label */
                char row_lbl[48];
                snprintf(row_lbl, sizeof(row_lbl), "%02u %s", idx, g_vfx.fx_names[idx]);
                float badge_w = 24.0f;
                ed_ui_label_at((EdRect){ rr.x + 18.0f, rr.y, rr.w - 22.0f - badge_w, rr.h },
                               row_lbl, ED_FONT_UI_SM,
                               sel ? ED_COL_TEXT_PRIMARY : ED_COL_TEXT_SECONDARY, -1);
                /* Pool / custom pill */
                const char *tag = (idx < VFX_FX_NAMED_COUNT) ? kPoolShort[p] : "USR";
                uint32_t tc = (idx < VFX_FX_NAMED_COUNT) ? kPoolColors[p] : ED_COL_ACCENT;
                ed_ui_label_at((EdRect){ rr.x + rr.w - badge_w - 3.0f, rr.y, badge_w, rr.h },
                               tag, ED_FONT_UI_SM, tc, 1);
                ed_ui_pop_id();
            }
        }
        ed_ui_pop_id();
    }

    ed_ui_panel_end();
}

/* -------------------------------------------------------------------------- */
/* Right Dock Tab 0: Effect Inspector (all 128 B of VfxEffectDesc)            */
/* -------------------------------------------------------------------------- */

static void vx_draw_tab_effect(EdWsCtx *ctx) {
    EdHostBridge  *host = ctx->host;
    EdDocument    *doc  = ctx->doc;
    uint32_t       id   = g_vfx.sel_fx;
    VfxEffectDesc *d    = &doc->vfx_catalog[id];
    VfxEffectDesc  pre  = *d;
    uint32_t       ev   = ED_EDIT_NONE;

    ed_ui_label_fmt(ED_FONT_UI_SEMI, ED_COL_TEXT_PRIMARY,
                    "#%02u %s (%s)", id, g_vfx.fx_names[id],
                    id < VFX_FX_NAMED_COUNT ? "Core" : "Custom");

    if (id >= VFX_FX_NAMED_COUNT) {
        ed_ui_input_text("fx_name", g_vfx.fx_names[id], VFX_NAME_CAP, "Effect name");
    }

    ed_ui_row_begin(2, NULL);
    if (ed_ui_button("Spawn at Cursor", ED_BTN_PRIMARY)) {
        vx_spawn_selected(host, id, g_vfx.cursor_ws);
    }
    if (ed_ui_button("Reset Default", ED_BTN_GHOST)) {
        VfxEffectDesc def = vx_make_default_fx(id);
        *d = def;
        vx_track_fx_edit(host, doc, id, &pre, ED_EDIT_CHANGED | ED_EDIT_COMMITTED, "Reset VFX");
        pre = *d;
    }
    ed_ui_row_end();

    ed_ui_row_begin(2, NULL);
    ed_ui_toggle("Loop Preview", &g_vfx.loop_preview);
    ed_ui_toggle("Click Spawn", &g_vfx.click_spawn);
    ed_ui_row_end();

    ed_ui_row_begin(2, NULL);
    ed_ui_slider_f32("Loop s", &g_vfx.loop_interval_s, 0.1f, 5.0f, "%.2f", 1.25f);
    ed_ui_slider_f32("Scale",  &g_vfx.preview_scale,   0.1f, 5.0f, "%.2f", 1.0f);
    ed_ui_row_end();

    if (ed_ui_section("Pool & Shape", true)) {
        int pool = (int)(d->pool_id % VFX_POOL_COUNT);
        if (ed_ui_dropdown("Pool", &pool, kPoolLong, (int)VFX_POOL_COUNT)) {
            d->pool_id = (uint32_t)pool;
            ev |= ED_EDIT_CHANGED | ED_EDIT_COMMITTED;
        }
        int shape = (int)(d->shape_kind % 9u);
        if (ed_ui_dropdown("Shape", &shape, kShapeNames, 9)) {
            d->shape_kind = (uint32_t)shape;
            ev |= ED_EDIT_CHANGED | ED_EDIT_COMMITTED;
        }
        int rm = (int)(d->render_mode % 6u);
        if (ed_ui_dropdown("Render", &rm, kRenderNames, 6)) {
            d->render_mode = (uint32_t)rm;
            ev |= ED_EDIT_CHANGED | ED_EDIT_COMMITTED;
        }
        ev |= ed_ui_drag_f32("Radius 0", &d->shape_r0, 0.05f, 0.0f, 60.0f, "%.2f m", 0.0f);
        ev |= ed_ui_drag_f32("Radius 1", &d->shape_r1, 0.05f, 0.0f, 60.0f, "%.2f m", 0.5f);
    }

    if (ed_ui_section("Life & Velocity", true)) {
        ev |= ed_ui_drag_f32("Life Min", &d->life_min, 0.02f, 0.02f, 30.0f, "%.2f s", 0.6f);
        ev |= ed_ui_drag_f32("Life Max", &d->life_max, 0.02f, 0.02f, 30.0f, "%.2f s", 1.8f);
        if (d->pool_id == VFX_POOL_A1 && d->life_max > VFX_A1_MAX_LIFE) {
            ed_ui_badge("WARN: A1 Splat16 max 12.75s", 0x44FBBF24u, ED_COL_WARN);
        }
        ev |= ed_ui_drag_f32("Speed Min", &d->speed_min, 0.1f, 0.0f, 120.0f, "%.2f", 1.5f);
        ev |= ed_ui_drag_f32("Speed Max", &d->speed_max, 0.1f, 0.0f, 120.0f, "%.2f", 5.0f);
        float spread_deg = d->spread_rad * VFX_RAD2DEG;
        uint32_t sev = ed_ui_slider_f32("Spread", &spread_deg, 0.0f, 180.0f, "%.0f deg", 45.0f);
        if (sev & ED_EDIT_CHANGED) d->spread_rad = spread_deg * VFX_DEG2RAD;
        ev |= sev;
        ev |= ed_ui_slider_f32("Inherit V", &d->inherit_vel, -1.0f, 2.0f, "%.2f", 0.1f);
    }

    if (ed_ui_section("Forces, Curl & Wind", true)) {
        ev |= ed_ui_slider_f32("Gravity",   &d->gravity_scale, -2.0f, 3.0f, "%.2f", 0.25f);
        ev |= ed_ui_slider_f32("Drag",      &d->drag,           0.0f, 10.0f, "%.2f", 0.8f);
        ev |= ed_ui_slider_f32("Buoyancy",  &d->buoyancy,      -2.0f, 4.0f, "%.2f", 0.0f);
        ev |= ed_ui_slider_f32("Bounce",    &d->restitution,    0.0f, 1.2f, "%.2f", 0.35f);
        ev |= ed_ui_slider_f32("Curl Amp",  &d->curl_amp,       0.0f, 15.0f, "%.2f", 1.2f);
        ev |= ed_ui_slider_f32("Curl Freq", &d->curl_freq,      0.01f, 4.0f, "%.2f", 0.25f);
        ev |= ed_ui_slider_f32("Wind W",    &d->wind_w,         0.0f, 3.0f, "%.2f", 0.5f);
        ev |= ed_ui_slider_f32("Force W",   &d->force_w,        0.0f, 3.0f, "%.2f", 1.0f);
    }

    if (ed_ui_section("Size, Emissive & Stretch", true)) {
        ev |= ed_ui_drag_f32("Size Birth", &d->size_birth, 0.01f, 0.0f, 12.0f, "%.3f", 0.05f);
        ev |= ed_ui_drag_f32("Size Mid",   &d->size_mid,   0.01f, 0.0f, 12.0f, "%.3f", 0.10f);
        ev |= ed_ui_drag_f32("Size Death", &d->size_death, 0.01f, 0.0f, 12.0f, "%.3f", 0.01f);
        ev |= ed_ui_slider_f32("Mid T",    &d->size_mid_t, 0.02f, 0.98f, "%.2f", 0.30f);
        ev |= ed_ui_slider_f32("Emit Birth", &d->emit_birth, 0.0f, 32.0f, "%.2f", 3.5f);
        ev |= ed_ui_slider_f32("Emit Death", &d->emit_death, 0.0f, 32.0f, "%.2f", 0.2f);
        ev |= ed_ui_drag_f32("Stretch",    &d->stretch,    0.005f, 0.0f, 4.0f, "%.3f", 1.0f);
    }

    if (ed_ui_section("Color Ramp (4-Stop HDR)", true)) {
        float stops[4][4];
        float stops_t[4] = { 0.0f, 0.333f, 0.667f, 1.0f };
        vx_unpack_rgba8(d->col0, stops[0]);
        vx_unpack_rgba8(d->col1, stops[1]);
        vx_unpack_rgba8(d->col2, stops[2]);
        vx_unpack_rgba8(d->col3, stops[3]);
        uint32_t rev = ed_ui_color_ramp4("fx_ramp4", stops, stops_t, &g_vfx.sel_stop, true);
        int ss = g_vfx.sel_stop & 3;
        char slbl[16];
        snprintf(slbl, sizeof(slbl), "Stop C%d", ss);
        uint32_t cev = ed_ui_color_edit(slbl, stops[ss], false);
        if ((rev | cev) & ED_EDIT_CHANGED) {
            d->col0 = vx_pack_rgba8_f(stops[0]);
            d->col1 = vx_pack_rgba8_f(stops[1]);
            d->col2 = vx_pack_rgba8_f(stops[2]);
            d->col3 = vx_pack_rgba8_f(stops[3]);
        }
        ev |= (rev | cev);
    }

    if (ed_ui_section("Atlas & Sub-Emitter", false)) {
        int32_t arch  = (int32_t)vfx_ac_arch(d->atlas_child);
        int     ramp  = (int)(vfx_ac_ramp(d->atlas_child) % 4u);
        int     blend = (int)(vfx_ac_blend(d->atlas_child) % 4u);
        int32_t cfx   = (int32_t)vfx_ac_child_fx(d->atlas_child);
        int32_t ccnt  = (int32_t)vfx_ac_child_cnt(d->atlas_child);
        bool ac_chg = false;
        if (ed_ui_slider_i32("Arch", &arch, 0, 15, 0) & ED_EDIT_CHANGED) ac_chg = true;
        if (ed_ui_dropdown("Ramp LUT", &ramp, kRampNames, 4)) ac_chg = true;
        if (ed_ui_dropdown("Blend", &blend, kBlendNames, 4)) ac_chg = true;
        if (ed_ui_drag_i32("Child FX", &cfx, 0.5f, 0, 255, 255) & ED_EDIT_CHANGED) ac_chg = true;
        if (ed_ui_drag_i32("Child Cnt", &ccnt, 0.5f, 0, 255, 0) & ED_EDIT_CHANGED) ac_chg = true;
        if (ac_chg) {
            d->atlas_child = vfx_pack_atlas_child((uint32_t)arch, (uint32_t)ramp,
                                                  (uint32_t)blend, (uint32_t)cfx, (uint32_t)ccnt);
            ev |= ED_EDIT_CHANGED | ED_EDIT_COMMITTED;
        }
    }

    if (ed_ui_section("Flags", true)) {
        for (int i = 0; i < 10; i += 2) {
            ed_ui_row_begin(2, NULL);
            for (int k = 0; k < 2; ++k) {
                bool on = (d->flags & kFxFlags[i + k].bit) != 0u;
                if (ed_ui_checkbox(kFxFlags[i + k].label, &on)) {
                    if (on) d->flags |= kFxFlags[i + k].bit;
                    else    d->flags &= ~kFxFlags[i + k].bit;
                    ev |= ED_EDIT_CHANGED | ED_EDIT_COMMITTED;
                }
            }
            ed_ui_row_end();
        }
    }

    vx_track_fx_edit(host, doc, id, &pre, ev, "Edit VFX");
}

/* -------------------------------------------------------------------------- */
/* Right Dock Tab 1: Helion Orrery Tuner & 5-Preset BowEdMood Editor            */
/* -------------------------------------------------------------------------- */

static void vx_draw_tab_orrery_mood(EdWsCtx *ctx) {
    EdHostBridge *host = ctx->host;
    EdDocument   *doc  = ctx->doc;

    if (ed_ui_section("Helion Orrery Tuner", true)) {
        ed_ui_row_begin(4, NULL);
        for (uint32_t t = 0u; t < 4u; ++t) {
            char tl[8];
            snprintf(tl, sizeof(tl), "T%u", t);
            if (ed_ui_chip(tl, g_vfx.orr_tier == t)) {
                g_vfx.orr_tier = t;
                if (host && host->set_orrery_preview) {
                    host->set_orrery_preview(host->user, t, g_vfx.orr_hit_age, false);
                }
            }
        }
        ed_ui_row_end();

        ed_ui_row_begin(3, NULL);
        if (ed_ui_button("Erupt!", ED_BTN_PRIMARY)) {
            vx_trigger_erupt(host);
        }
        if (ed_ui_button("Ring Hit", ED_BTN_DEFAULT)) {
            const float rp[4] = { VFX_ORRERY_CX + VFX_ORRERY_R_RING, VFX_ORRERY_CY, VFX_ORRERY_CZ, 1.0f };
            vx_spawn_selected(host, VFX_FX_ORRERY_RING_HIT, rp);
            g_vfx.orr_recoil_m = 0.45f;
        }
        if (ed_ui_button("Focus", ED_BTN_GHOST) && ctx->cam) {
            const float bmin[4] = { VFX_ORRERY_CX - 8.0f, VFX_ORRERY_CY - 8.0f, VFX_ORRERY_CZ - 8.0f, 1.0f };
            const float bmax[4] = { VFX_ORRERY_CX + 8.0f, VFX_ORRERY_CY + 8.0f, VFX_ORRERY_CZ + 8.0f, 1.0f };
            ed_gizmo_cam_focus_aabb(ctx->cam, bmin, bmax);
        }
        ed_ui_row_end();

        uint32_t oev = ed_ui_slider_f32("Hit Age", &g_vfx.orr_hit_age, 0.0f, 12.0f, "%.2f s", 0.0f);
        if ((oev & ED_EDIT_CHANGED) && host && host->set_orrery_preview) {
            g_vfx.orr_autoplay = false;
            host->set_orrery_preview(host->user, g_vfx.orr_tier, g_vfx.orr_hit_age, false);
        }
        ed_ui_toggle("Auto-Play Age", &g_vfx.orr_autoplay);
        ed_ui_slider_f32("Ring0 Spd",  &g_vfx.orr_ring_speed[0], -3.0f, 3.0f, "%.2f", 0.28f);
        ed_ui_slider_f32("Ring1 Spd",  &g_vfx.orr_ring_speed[1], -3.0f, 3.0f, "%.2f", -0.46f);
        ed_ui_slider_f32("Ring2 Spd",  &g_vfx.orr_ring_speed[2], -3.0f, 3.0f, "%.2f", 0.78f);
        ed_ui_slider_f32("Spin Mult",  &g_vfx.orr_spin_mult,      0.0f, 5.0f, "%.2f", 1.0f);
        ed_ui_slider_f32("Recoil m",   &g_vfx.orr_recoil_m,       0.0f, 4.0f, "%.2f", 0.0f);
        ed_ui_slider_f32("Core Scale", &g_vfx.orr_core_scale,     0.4f, 2.5f, "%.2f", 1.0f);
        ed_ui_slider_f32("Lens Mult",  &g_vfx.orr_lens_mult,      0.0f, 3.0f, "%.2f", 1.0f);
        ed_ui_slider_f32("Light I",    &g_vfx.orr_light_i,        0.0f, 4.0f, "%.2f", 1.0f);
    }

    if (ed_ui_section("Atmosphere (BowMood)", true)) {
        const char *mnames[ED_MAX_MOODS];
        for (uint32_t i = 0u; i < doc->mood_count; ++i) mnames[i] = doc->mood_names[i];

        int ia = (int)doc->active_mood;
        int ib = (int)g_vfx.mood_b;
        if (ed_ui_dropdown("Preset A", &ia, mnames, (int)doc->mood_count)) {
            doc->active_mood = (uint32_t)ia;
            vx_push_mood(host, doc);
        }
        if (ed_ui_dropdown("Preset B", &ib, mnames, (int)doc->mood_count)) {
            g_vfx.mood_b = (uint32_t)ib;
            vx_push_mood(host, doc);
        }
        if (ed_ui_slider_f32("A/B Blend", &g_vfx.mood_blend, 0.0f, 1.0f, "%.2f", 0.0f) & ED_EDIT_CHANGED) {
            vx_push_mood(host, doc);
        }

        ed_ui_row_begin(3, NULL);
        if (ed_ui_button("Bake->A", ED_BTN_DEFAULT)) {
            BowEdMood pre = doc->moods[doc->active_mood];
            BowEdMood bl;
            ed_ws_vfx_get_mood(doc, &bl);
            doc->moods[doc->active_mood] = bl;
            g_vfx.mood_blend = 0.0f;
            vx_track_mood_edit(host, doc, doc->active_mood, &pre,
                               ED_EDIT_CHANGED | ED_EDIT_COMMITTED, "Bake Mood");
        }
        if (ed_ui_button("Reset", ED_BTN_GHOST)) {
            BowEdMood pre = doc->moods[doc->active_mood];
            doc->moods[doc->active_mood] = vx_make_default_mood(doc->active_mood);
            vx_track_mood_edit(host, doc, doc->active_mood, &pre,
                               ED_EDIT_CHANGED | ED_EDIT_COMMITTED, "Reset Mood");
        }
        if (ed_ui_button("Save", ED_BTN_PRIMARY)) {
            if (vx_save_moods(host, doc, true)) {
                ed_ui_toast(ED_TOAST_OK, "Saved moods.json");
            } else {
                ed_ui_toast(ED_TOAST_ERR, "Failed saving moods.json");
            }
        }
        ed_ui_row_end();
        ed_ui_toggle("Apply Live", &g_vfx.mood_live);
    }

    uint32_t mid = doc->active_mood;
    BowEdMood *m   = &doc->moods[mid];
    BowEdMood  pre = *m;
    uint32_t mev = ED_EDIT_NONE;

    if (ed_ui_section("AgX, Bloom, GTAO & Vol", true)) {
        mev |= ed_ui_slider_f32("AgX EV",     &m->exposure_ev,       -3.0f, 3.0f,  "%+.2f", 0.0f);
        mev |= ed_ui_slider_f32("Bloom",      &m->bloom_str,          0.0f, 0.30f, "%.3f",  0.045f);
        mev |= ed_ui_slider_f32("GTAO",       &m->gtao_str,           0.0f, 2.0f,  "%.2f",  0.85f);
        mev |= ed_ui_slider_f32("Volumetric", &m->vol_scatter,        0.0f, 2.0f,  "%.2f",  0.42f);
        mev |= ed_ui_slider_f32("Fog Dens",   &m->fog_density,        0.0f, 0.04f, "%.4f",  0.0045f);
        mev |= ed_ui_slider_f32("Fog Fall",   &m->fog_height_falloff, 0.0f, 0.20f, "%.3f",  0.032f);
        mev |= ed_ui_slider_f32("Water Tint", &m->water_tint,         0.0f, 1.0f,  "%.2f",  0.35f);
        float fc[4] = { m->fog_r, m->fog_g, m->fog_b, 1.0f };
        uint32_t fev = ed_ui_color_edit("Fog Col", fc, true);
        if (fev & ED_EDIT_CHANGED) { m->fog_r = fc[0]; m->fog_g = fc[1]; m->fog_b = fc[2]; }
        mev |= fev;
    }

    if (ed_ui_section("Sun, Sky & Wind", false)) {
        float az_d = m->sun_az_rad * VFX_RAD2DEG;
        float el_d = m->sun_el_rad * VFX_RAD2DEG;
        uint32_t aev = ed_ui_slider_f32("Sun Az", &az_d, -180.0f, 180.0f, "%.1f", 35.0f);
        uint32_t eev = ed_ui_slider_f32("Sun El", &el_d, -5.0f, 88.0f, "%.1f", 17.0f);
        if (aev & ED_EDIT_CHANGED) m->sun_az_rad = az_d * VFX_DEG2RAD;
        if (eev & ED_EDIT_CHANGED) m->sun_el_rad = el_d * VFX_DEG2RAD;
        mev |= aev | eev;
        mev |= ed_ui_slider_f32("Sun Int",   &m->sun_intensity, 0.0f, 16.0f, "%.2f", 6.5f);
        mev |= ed_ui_slider_f32("Turbidity", &m->turbidity,     1.0f, 10.0f, "%.2f", 2.8f);
        mev |= ed_ui_slider_f32("Clouds",    &m->cloud_cover,   0.0f, 1.0f,  "%.2f", 0.28f);
        mev |= ed_ui_slider_f32("Stars",     &m->star_vis,      0.0f, 1.0f,  "%.2f", 0.0f);
        mev |= ed_ui_slider_f32("Venus",     &m->venus_str,     0.0f, 1.5f,  "%.2f", 0.15f);
        mev |= ed_ui_slider_f32("Wind Spd",  &m->wind_speed,    0.0f, 25.0f, "%.1f", 4.2f);
        mev |= ed_ui_slider_f32("Wind Gust", &m->wind_gust,     0.0f, 1.5f,  "%.2f", 0.35f);

        float sc[4] = { m->sun_r, m->sun_g, m->sun_b, 1.0f };
        uint32_t sev = ed_ui_color_edit("Sun Col", sc, true);
        if (sev & ED_EDIT_CHANGED) { m->sun_r = sc[0]; m->sun_g = sc[1]; m->sun_b = sc[2]; }
        float zc[4] = { m->zenith_r, m->zenith_g, m->zenith_b, 1.0f };
        uint32_t zev = ed_ui_color_edit("Zenith", zc, true);
        if (zev & ED_EDIT_CHANGED) { m->zenith_r = zc[0]; m->zenith_g = zc[1]; m->zenith_b = zc[2]; }
        float hc[4] = { m->horizon_r, m->horizon_g, m->horizon_b, 1.0f };
        uint32_t hev = ed_ui_color_edit("Horizon", hc, true);
        if (hev & ED_EDIT_CHANGED) { m->horizon_r = hc[0]; m->horizon_g = hc[1]; m->horizon_b = hc[2]; }
        mev |= sev | zev | hev;
    }

    vx_track_mood_edit(host, doc, mid, &pre, mev, "Edit Mood");
}

/* -------------------------------------------------------------------------- */
/* Right Dock Tab 2: ShaderForge Panel                                        */
/* -------------------------------------------------------------------------- */

static void vx_draw_tab_shaderforge(EdWsCtx *ctx) {
    EdHostBridge   *host = ctx->host;
    ShaderPipeline *sp   = host ? host->shaders : NULL;
    SpStats         st;
    memset(&st, 0, sizeof(st));
    if (sp) st = sp_get_stats(sp);

    ed_ui_row_begin(2, NULL);
    if (ed_ui_button("Recompile All", ED_BTN_PRIMARY)) {
        if (sp) {
            sp_trigger_reload(sp, NULL);
            ed_ui_toast(ED_TOAST_INFO, "Recompiling all shader libs...");
        } else {
            ed_ui_toast(ED_TOAST_WARN, "ShaderPipeline not attached");
        }
    }
    if (ed_ui_button("Flush Archive", ED_BTN_DEFAULT)) {
        if (sp) {
            sp_flush_archives(sp, false);
            ed_ui_toast(ED_TOAST_OK, "Flushed MTLBinaryArchive");
        }
    }
    ed_ui_row_end();

    ed_ui_toggle("Live Hot-Reload", &g_vfx.hot_reload);
    if (ed_ui_button("Refresh Manifest", ED_BTN_GHOST)) {
        vx_refresh_manifest(host);
    }

    if (ed_ui_section("PSO & MTLBinaryArchive", true)) {
        uint32_t bin_tot = st.archive_hits + st.archive_misses;
        float bin_rate = bin_tot > 0u ? (float)st.archive_hits / (float)bin_tot : 0.0f;
        uint32_t air_tot = g_vfx.total_air_hits + g_vfx.total_air_misses;
        float air_rate = air_tot > 0u ? (float)g_vfx.total_air_hits / (float)air_tot : 0.0f;

        ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_PRIMARY,
                        "PSOs: %u   Pending: %u   Fail: %u",
                        st.pso_count, st.async_pending, st.async_failed);
        ed_ui_progress_bar("BinaryArchive Hit", bin_rate, ED_COL_OK);
        ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_SECONDARY,
                        "Archive: %u hit / %u miss", st.archive_hits, st.archive_misses);
        ed_ui_progress_bar(".air Cache Hit", air_rate, ED_COL_ACCENT);
        ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_SECONDARY,
                        ".air: %u hit / %u miss", g_vfx.total_air_hits, g_vfx.total_air_misses);
        ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_SECONDARY,
                        "Reloads: %u (gen %u)  Err: %u",
                        st.reload_count, st.reload_gen, st.reload_errors);
        ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_MUTED,
                        "ReflFail: %u  TGWarn: %u  Last: %.1f ms",
                        st.reflection_failures, st.tg_mem_warnings, st.last_compile_ms);
    }

    if (ed_ui_section("Libraries (.metallib)", true)) {
        for (uint32_t i = 0u; i < g_vfx.lib_count; ++i) {
            const SfLibInfo *li = &g_vfx.libs[i];
            ed_ui_push_id_u64(0x9000ULL + i);
            const float w2[2] = { 0.68f, 0.32f };
            ed_ui_row_begin(2, w2);
            ed_ui_label_fmt(ED_FONT_UI_SEMI, ED_COL_TEXT_PRIMARY,
                            "%s (%llu KB)", li->name,
                            (unsigned long long)((li->bytes + 1023u) / 1024u));
            if (ed_ui_button("Rebuild", ED_BTN_GHOST)) {
                if (sp) {
                    sp_trigger_reload(sp, li->name);
                    ed_ui_toast(ED_TOAST_INFO, "Rebuilding %s.metallib", li->name);
                }
            }
            ed_ui_row_end();
            ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_MUTED,
                            "  air %u/%u  fn:%u  %.1fms  %s",
                            li->cache_hits, li->cache_hits + li->cache_misses,
                            li->entry_count, li->compile_ms + li->link_ms, li->sha8);
            ed_ui_pop_id();
        }
    }

    if (ed_ui_section("kBowDebugView (0..10)", true)) {
        for (uint32_t i = 0u; i < VFX_DBG_COUNT; i += 2u) {
            ed_ui_row_begin(2, NULL);
            if (ed_ui_chip(kDbgLong[i], g_vfx.debug_view == i)) {
                vx_set_debug_view(host, i);
            }
            if (i + 1u < VFX_DBG_COUNT) {
                if (ed_ui_chip(kDbgLong[i + 1u], g_vfx.debug_view == i + 1u)) {
                    vx_set_debug_view(host, i + 1u);
                }
            } else {
                ed_ui_label("", ED_FONT_UI_SM, ED_COL_TEXT_MUTED);
            }
            ed_ui_row_end();
        }
    }

    const char *err = sp ? sp_last_error(sp) : "";
    if (err && err[0]) {
        ed_ui_badge("COMPILE ERROR (see bottom log)", 0x44F87171u, ED_COL_ERR);
    } else {
        ed_ui_badge("Shaders Clean", 0x3334D399u, ED_COL_OK);
    }
}

static void vx_draw_right_dock(EdWsCtx *ctx) {
    if (ctx->right_pt.w <= ED_UI_RAIL_W + 4.0f || ctx->right_pt.h < 60.0f) return;
    static const char *const kMoodSubTabs[2] = { "Atmos", "Raw" };

    /* Atmosphere Studio owns its own scrollable panel, so split the dock
     * cleanly into a compact non-scrolling tab header + the studio below. */
    if (g_vfx.right_tab == 1 && g_vfx.mood_subtab == 0) {
        const float top_h = fminf(100.0f, ctx->right_pt.h);
        EdRect top_r = { ctx->right_pt.x, ctx->right_pt.y, ctx->right_pt.w, top_h };
        if (ed_ui_panel_begin("VFX & Shaders", top_r, false)) {
            g_vfx.right_tab = ed_ui_tabs("vfx_rtabs", kRightTabs, 4, g_vfx.right_tab);
            if (g_vfx.right_tab == 1) {
                g_vfx.mood_subtab = ed_ui_tabs("vfx_mood_sub", kMoodSubTabs, 2, g_vfx.mood_subtab);
            }
            ed_ui_panel_end();
        }
        if (ctx->right_pt.h > top_h + 60.0f) {
            EdRect sub_r = {
                ctx->right_pt.x,
                ctx->right_pt.y + top_h,
                ctx->right_pt.w,
                ctx->right_pt.h - top_h
            };
            vx_ensure_atmos(ctx->host);
            (void)ed_atmos_draw_panel(&g_atmos, sub_r, NULL);
        }
        return;
    }

    if (!ed_ui_panel_begin("VFX & Shaders", ctx->right_pt, true)) return;

    g_vfx.right_tab = ed_ui_tabs("vfx_rtabs", kRightTabs, 4, g_vfx.right_tab);
    if (g_vfx.right_tab == 1) {
        g_vfx.mood_subtab = ed_ui_tabs("vfx_mood_sub", kMoodSubTabs, 2, g_vfx.mood_subtab);
    }
    ed_ui_spacing(4.0f);

    switch (g_vfx.right_tab) {
        case 0:  vx_draw_tab_effect(ctx);      break;
        case 1:  vx_draw_tab_orrery_mood(ctx); break;
        case 2:  vx_draw_tab_shaderforge(ctx); break;
        default:
            vx_ensure_mat_cpu(ctx->host);
            (void)ed_mat_studio_draw_contents(&g_mat_studio, g_mat_last_bank);
            break;
    }

    ed_ui_panel_end();
}

/* -------------------------------------------------------------------------- */
/* Bottom Dock: Status/DebugView Bar + 4-Stop HDR Ramp + Size Curve / ErrLog  */
/* -------------------------------------------------------------------------- */

static void vx_draw_checker_ramp(EdRect r, const float stops[4][4], int sel_stop) {
    if (r.w < 16.0f || r.h < 8.0f) return;
    ed_ui_push_clip(r);
    /* Crisp 2-tone alpha checkerboard */
    const float cell = 6.0f;
    ed_ui_draw_rect(r, 3.0f, 0xFF232730u, 0u, 0.0f);
    int cols = (int)ceilf(r.w / cell);
    int rows = (int)ceilf(r.h / cell);
    if (cols > 120) cols = 120;
    if (rows > 8) rows = 8;
    for (int ry = 0; ry < rows; ++ry) {
        for (int rx = (ry & 1); rx < cols; rx += 2) {
            EdRect cr = { r.x + (float)rx * cell, r.y + (float)ry * cell, cell, cell };
            ed_ui_draw_rect(cr, 0.0f, 0xFF3A404Eu, 0u, 0.0f);
        }
    }
    /* Smooth 4-stop gradient sliced in 36 vertical bands */
    const int bands = 36;
    float bw = r.w / (float)bands;
    for (int b = 0; b < bands; ++b) {
        float t = ((float)b + 0.5f) / (float)bands;
        float seg_f = t * 3.0f;
        int s0 = (int)floorf(seg_f);
        if (s0 > 2) s0 = 2;
        float u = seg_f - (float)s0;
        float cr = vx_lerpf(stops[s0][0], stops[s0 + 1][0], u);
        float cg = vx_lerpf(stops[s0][1], stops[s0 + 1][1], u);
        float cb = vx_lerpf(stops[s0][2], stops[s0 + 1][2], u);
        float ca = vx_lerpf(stops[s0][3], stops[s0 + 1][3], u);
        ed_ui_draw_rect((EdRect){ r.x + (float)b * bw, r.y, bw + 0.5f, r.h },
                        0.0f, vx_rgba_f_to_argb(cr, cg, cb, ca), 0u, 0.0f);
    }
    ed_ui_draw_rect(r, 3.0f, 0u, ED_COL_BORDER, 1.0f);
    /* Stop handles */
    for (int i = 0; i < 4; ++i) {
        float sx = r.x + 6.0f + ((float)i / 3.0f) * (r.w - 12.0f);
        bool sel = (i == sel_stop);
        uint32_t sc = vx_rgba_f_to_argb(stops[i][0], stops[i][1], stops[i][2], 1.0f);
        ed_ui_draw_diamond((EdVec2){ sx, r.y + r.h * 0.5f }, sel ? 6.0f : 4.5f,
                           sc, sel ? ED_COL_TEXT_PRIMARY : ED_COL_INPUT_WELL, sel ? 1.8f : 1.0f);
    }
    ed_ui_pop_clip();
}

static void vx_draw_size_curve(EdWsCtx *ctx, EdRect r, VfxEffectDesc *d, uint32_t fx_id) {
    if (r.w < 80.0f || r.h < 48.0f) return;
    ed_ui_push_clip(r);
    ed_ui_draw_rect(r, ED_UI_RAD_CTRL, ED_COL_INPUT_WELL, ED_COL_BORDER, 1.0f);

    float max_s = fmaxf(fmaxf(d->size_birth, d->size_mid), fmaxf(d->size_death, 0.1f));
    max_s = fmaxf(max_s * 1.25f, 0.25f);

    char hdr[64];
    snprintf(hdr, sizeof(hdr), "Size/Life  %.2f -> %.2f (%.0f%%) -> %.2f",
             d->size_birth, d->size_mid, d->size_mid_t * 100.0f, d->size_death);
    if (ed_ui_measure_text(hdr, ED_FONT_UI_SM) > r.w - 12.0f) {
        snprintf(hdr, sizeof(hdr), "Size %.2f->%.2f->%.2f",
                 d->size_birth, d->size_mid, d->size_death);
    }
    ed_ui_label_at((EdRect){ r.x + 6.0f, r.y + 2.0f, r.w - 12.0f, 16.0f },
                   hdr, ED_FONT_UI_SM, ED_COL_TEXT_SECONDARY, -1);

    EdRect plot = { r.x + 10.0f, r.y + 20.0f, r.w - 20.0f, r.h - 28.0f };
    if (plot.w > 20.0f && plot.h > 16.0f) {
        /* Subtle grid */
        for (int g = 1; g < 4; ++g) {
            float gx = plot.x + plot.w * ((float)g * 0.25f);
            float gy = plot.y + plot.h * ((float)g * 0.25f);
            uint32_t gc = ed_col_with_alpha(ED_COL_BORDER, 0.08f);
            ed_ui_draw_line((EdVec2){ gx, plot.y }, (EdVec2){ gx, plot.y + plot.h }, 1.0f, gc, false);
            ed_ui_draw_line((EdVec2){ plot.x, gy }, (EdVec2){ plot.x + plot.w, gy }, 1.0f, gc, false);
        }

        EdVec2 pts[3] = {
            { plot.x, plot.y + plot.h * (1.0f - vx_clampf(d->size_birth / max_s, 0.0f, 1.0f)) },
            { plot.x + plot.w * vx_clampf(d->size_mid_t, 0.02f, 0.98f),
              plot.y + plot.h * (1.0f - vx_clampf(d->size_mid / max_s, 0.0f, 1.0f)) },
            { plot.x + plot.w, plot.y + plot.h * (1.0f - vx_clampf(d->size_death / max_s, 0.0f, 1.0f)) }
        };

        /* Drag handles */
        const EdInput *in = ctx->in;
        if (in) {
            VfxEffectDesc pre = *d;
            if ((in->pressed & ED_MB_LEFT) && ed_ui_rect_contains(r, in->mx, in->my) &&
                !ed_ui_is_point_in_popup(in->mx, in->my)) {
                for (int i = 0; i < 3; ++i) {
                    if (fabsf(in->mx - pts[i].x) <= 9.0f && fabsf(in->my - pts[i].y) <= 9.0f) {
                        g_vfx.drag_size_pt = i;
                        vx_track_fx_edit(ctx->host, ctx->doc, fx_id, &pre, ED_EDIT_STARTED, "Size Curve");
                        break;
                    }
                }
            }
            if ((in->buttons & ED_MB_LEFT) && g_vfx.drag_size_pt >= 0) {
                float ny = vx_clampf(1.0f - (in->my - plot.y) / plot.h, 0.0f, 1.0f) * max_s;
                if (g_vfx.drag_size_pt == 0) d->size_birth = ny;
                else if (g_vfx.drag_size_pt == 1) {
                    d->size_mid = ny;
                    d->size_mid_t = vx_clampf((in->mx - plot.x) / plot.w, 0.02f, 0.98f);
                } else {
                    d->size_death = ny;
                }
                vx_track_fx_edit(ctx->host, ctx->doc, fx_id, &pre, ED_EDIT_CHANGED, "Size Curve");
            }
            if ((in->released & ED_MB_LEFT) && g_vfx.drag_size_pt >= 0) {
                vx_track_fx_edit(ctx->host, ctx->doc, fx_id, &pre, ED_EDIT_COMMITTED, "Size Curve");
                g_vfx.drag_size_pt = -1;
            }
        }

        /* Smooth piecewise curve (24 segments) */
        EdVec2 prev = pts[0];
        for (int s = 1; s <= 24; ++s) {
            float t = (float)s / 24.0f;
            float mt = vx_clampf(d->size_mid_t, 0.02f, 0.98f);
            float val = (t < mt)
                ? vx_lerpf(d->size_birth, d->size_mid, t / mt)
                : vx_lerpf(d->size_mid, d->size_death, (t - mt) / (1.0f - mt));
            EdVec2 cur = {
                plot.x + t * plot.w,
                plot.y + plot.h * (1.0f - vx_clampf(val / max_s, 0.0f, 1.0f))
            };
            ed_ui_draw_line(prev, cur, 2.0f, ED_COL_GOLD, false);
            prev = cur;
        }
        for (int i = 0; i < 3; ++i) {
            bool act = (g_vfx.drag_size_pt == i);
            ed_ui_draw_diamond(pts[i], act ? 6.0f : 5.0f,
                               act ? ED_COL_ACCENT : ED_COL_GOLD, ED_COL_TEXT_PRIMARY, 1.2f);
        }
    }
    ed_ui_pop_clip();
}

static void vx_draw_error_log(EdWsCtx *ctx, EdRect r) {
    if (r.w < 80.0f || r.h < 40.0f) return;
    ed_ui_push_clip(r);
    ed_ui_draw_rect(r, ED_UI_RAD_CTRL, ED_COL_INPUT_WELL, ED_COL_BORDER, 1.0f);

    ShaderPipeline *sp = ctx->host ? ctx->host->shaders : NULL;
    const char *err = sp ? sp_last_error(sp) : "";
    float y = r.y + 6.0f;
    const float lh = 15.0f;

    if (!err || !err[0]) {
        ed_ui_label_at((EdRect){ r.x + 8.0f, y, r.w - 16.0f, lh },
                       "ShaderForge: 0 errors. Last-good PSOs active.",
                       ED_FONT_MONO, ED_COL_OK, -1);
        if (g_vfx.compiler_ver[0]) {
            ed_ui_label_at((EdRect){ r.x + 8.0f, y + lh + 2.0f, r.w - 16.0f, lh },
                           g_vfx.compiler_ver, ED_FONT_MONO, ED_COL_TEXT_MUTED, -1);
        }
    } else {
        const char *p = err;
        while (*p && y + lh <= r.y + r.h - 4.0f) {
            const char *nl = strchr(p, '\n');
            size_t len = nl ? (size_t)(nl - p) : strlen(p);
            char line[256];
            if (len >= sizeof(line)) len = sizeof(line) - 1u;
            memcpy(line, p, len);
            line[len] = '\0';
            uint32_t col = ED_COL_TEXT_SECONDARY;
            if (strstr(line, "error:")) col = ED_COL_ERR;
            else if (strstr(line, "warning:")) col = ED_COL_WARN;
            else if (strstr(line, "note:")) col = ED_COL_TEXT_MUTED;
            ed_ui_label_at((EdRect){ r.x + 8.0f, y, r.w - 16.0f, lh },
                           line, ED_FONT_MONO, col, -1);
            y += lh;
            if (!nl) break;
            p = nl + 1;
        }
    }
    ed_ui_pop_clip();
}

static void vx_draw_bottom_dock(EdWsCtx *ctx) {
    if (ctx->bottom_pt.w < 200.0f || ctx->bottom_pt.h < 60.0f) return;
    EdHostBridge   *host = ctx->host;
    EdDocument     *doc  = ctx->doc;
    ShaderPipeline *sp   = host ? host->shaders : NULL;
    SpStats st;
    memset(&st, 0, sizeof(st));
    if (sp) st = sp_get_stats(sp);
    const char *err = sp ? sp_last_error(sp) : "";
    bool has_err = (err && err[0]);

    if (!ed_ui_panel_begin("VFX Ramp, Moods & ShaderForge", ctx->bottom_pt, false)) return;

    /* Top strip: ShaderForge status pills + kBowDebugView 0..10 buttons + Log toggle */
    EdRect bar = ed_ui_next_rect(22.0f);
    if (bar.w > 80.0f) {
        float x = bar.x;
        const float xmax = bar.x + bar.w;
        const float gap = 3.0f;

        char pill[48];
        snprintf(pill, sizeof(pill), "PSO:%u AIR:%u/%u %s",
                 st.pso_count, g_vfx.total_air_hits,
                 g_vfx.total_air_hits + g_vfx.total_air_misses,
                 has_err ? "ERR" : "OK");
        float pw = fmaxf(178.0f, ceilf(ed_ui_measure_text(pill, ED_FONT_MONO) + 14.0f));
        if (x + pw <= xmax) {
            ed_ui_draw_rect((EdRect){ x, bar.y + 1.0f, pw, bar.h - 2.0f }, 4.0f,
                            has_err ? 0x38F87171u : 0x2834D399u, ED_COL_BORDER, 1.0f);
            ed_ui_label_at((EdRect){ x + 5.0f, bar.y, pw - 10.0f, bar.h },
                           pill, ED_FONT_MONO, has_err ? ED_COL_ERR : ED_COL_OK, 0);
            x += pw + 6.0f;
        }

        /* kBowDebugView 0..10 quick buttons (leave room for Graph + Code + Log tabs) */
        const float open_w  = g_vfx.graph_open ? 60.0f : 0.0f;
        const float graph_w = 54.0f;
        const float code_w  = 52.0f;
        const float log_w   = 42.0f;
        const float right_reserve = (open_w > 0.0f ? (open_w + gap) : 0.0f) +
                                    graph_w + gap + code_w + gap + log_w + 6.0f;
        const float bw = 44.0f;
        for (uint32_t i = 0u; i < VFX_DBG_COUNT; ++i) {
            if (x + bw + right_reserve > xmax) break;
            bool act = (g_vfx.debug_view == i);
            ed_ui_push_id_u64(0xD000ULL + i);
            if (ed_ui_button_at((EdRect){ x, bar.y, bw, bar.h },
                                kDbgShort[i], act ? ED_BTN_PRIMARY : ED_BTN_GHOST)) {
                vx_set_debug_view(host, i);
            }
            ed_ui_pop_id();
            x += bw + gap;
        }

        /* Right-aligned [In Code] + Graph (visual MSL) + Code (live MSL editor) + Log toggles */
        const float graph_x = xmax - log_w - gap - code_w - gap - graph_w;
        if (open_w > 0.0f && (graph_x - gap - open_w) >= x) {
            if (ed_ui_button_at((EdRect){ graph_x - gap - open_w, bar.y, open_w, bar.h },
                                "In Code", ED_BTN_GHOST)) {
                vx_open_graph_in_code(host);
            }
            if (ed_ui_is_item_hovered()) {
                ed_ui_tooltip("Save .metal and open in Shader Code Editor");
            }
        }
        if (graph_x >= x) {
            if (ed_ui_button_at((EdRect){ graph_x, bar.y, graph_w, bar.h },
                                "Graph", g_vfx.graph_open ? ED_BTN_PRIMARY : ED_BTN_DEFAULT)) {
                g_vfx.graph_open = !g_vfx.graph_open;
                if (g_vfx.graph_open) {
                    g_vfx.code_open        = false;
                    g_vfx.code_wants_text  = false;
                    g_vfx.force_err_log    = false;
                    g_vfx.graph_expand_req = true;
                    vx_ensure_shader_graph(host);
                } else if (ctx->dock && g_vfx.saved_bottom_h > 0.0f) {
                    ctx->dock->bottom_h = g_vfx.saved_bottom_h;
                    g_vfx.saved_bottom_h = 0.0f;
                }
            }
        }
        if (xmax - x >= code_w + gap + log_w) {
            if (ed_ui_button_at((EdRect){ xmax - log_w - gap - code_w, bar.y, code_w, bar.h },
                                "Code", g_vfx.code_open ? ED_BTN_PRIMARY : ED_BTN_DEFAULT)) {
                g_vfx.code_open = !g_vfx.code_open;
                if (g_vfx.code_open) {
                    g_vfx.graph_open      = false;
                    g_vfx.force_err_log   = false;
                    g_vfx.code_expand_req = true;
                    vx_ensure_shader_ed(host);
                } else {
                    g_vfx.code_wants_text = false;
                    if (ctx->dock && g_vfx.saved_bottom_h > 0.0f) {
                        ctx->dock->bottom_h = g_vfx.saved_bottom_h;
                        g_vfx.saved_bottom_h = 0.0f;
                    }
                }
            }
        }
        if (xmax - x >= log_w) {
            bool show_log = !g_vfx.code_open && !g_vfx.graph_open &&
                            (g_vfx.force_err_log || (g_vfx.right_tab == 2));
            if (ed_ui_button_at((EdRect){ xmax - log_w, bar.y, log_w, bar.h },
                                "Log", show_log ? ED_BTN_PRIMARY : ED_BTN_DEFAULT)) {
                g_vfx.force_err_log = !g_vfx.force_err_log;
                if (g_vfx.force_err_log) {
                    g_vfx.code_open       = false;
                    g_vfx.code_wants_text = false;
                    g_vfx.graph_open      = false;
                }
            }
        }
    }

    ed_ui_spacing(4.0f);
    EdRect body = ed_ui_avail_rect();
    if (body.w > 120.0f && body.h > 40.0f) {
        bool show_log = g_vfx.force_err_log || (g_vfx.right_tab == 2 && has_err);
        if (g_vfx.graph_open) {
            g_vfx.code_wants_text = false;
            vx_ensure_shader_graph(host);
            EdMatOverride *live_ov = NULL;
            if (g_mat_cpu_inited && g_mat_studio.selected < ED_MAT_OVERRIDE_COUNT) {
                live_ov = &g_mat_studio.overrides[g_mat_studio.selected];
            }
            uint32_t sg_act = ed_shader_graph_draw(&g_shader_graph, body, live_ov);
            if ((sg_act & ED_SG_ACT_OVERRIDE_UPDATED) != 0u && g_mat_cpu_inited) {
                g_mat_studio.override_gen++;
                g_mat_studio.dirty = true;
            }
            if ((sg_act & ED_SG_ACT_SAVED_METAL) != 0u && g_shader_ed_inited) {
                (void)ed_shader_ed_refresh_files(&g_shader_ed);
            }
        } else if (g_vfx.code_open) {
            vx_ensure_shader_ed(host);
            vx_sync_shader_ed_diags(sp);
            g_vfx.code_wants_text = ed_shader_ed_draw(&g_shader_ed, body);
        } else if (show_log || g_vfx.right_tab == 2) {
            g_vfx.code_wants_text = false;
            vx_draw_error_log(ctx, body);
        } else {
            g_vfx.code_wants_text = false;
            const float gap = 8.0f;
            float left_w = floorf(body.w * 0.54f);
            EdRect lr = { body.x, body.y, left_w, body.h };
            EdRect rr = { body.x + left_w + gap, body.y, body.w - left_w - gap, body.h };

            uint32_t id = g_vfx.sel_fx;
            VfxEffectDesc *d = &doc->vfx_catalog[id];
            VfxEffectDesc pre = *d;

            float stops[4][4];
            float stops_t[4] = { 0.0f, 0.333f, 0.667f, 1.0f };
            vx_unpack_rgba8(d->col0, stops[0]);
            vx_unpack_rgba8(d->col1, stops[1]);
            vx_unpack_rgba8(d->col2, stops[2]);
            vx_unpack_rgba8(d->col3, stops[3]);

            /* Left: 4-stop HDR ramp with checkerboard + stop selector + mood quick bar */
            EdRect ramp_r = { lr.x, lr.y, lr.w, 26.0f };
            vx_draw_checker_ramp(ramp_r, stops, g_vfx.sel_stop);

            /* Click on checkerboard ramp selects nearest stop */
            if (ctx->in && (ctx->in->pressed & ED_MB_LEFT) &&
                ed_ui_rect_contains(ramp_r, ctx->in->mx, ctx->in->my) &&
                !ed_ui_is_point_in_popup(ctx->in->mx, ctx->in->my)) {
                float u = vx_clampf((ctx->in->mx - ramp_r.x) / ramp_r.w, 0.0f, 1.0f);
                g_vfx.sel_stop = (int)lrintf(u * 3.0f);
            }

            /* Stop buttons + selected-stop RGBA picker + mood quick chips */
            float sy = ramp_r.y + ramp_r.h + 4.0f;
            if (sy + 22.0f <= lr.y + lr.h) {
                float sx = lr.x;
                for (int s = 0; s < 4; ++s) {
                    char sl[8];
                    snprintf(sl, sizeof(sl), "C%d", s);
                    if (ed_ui_button_at((EdRect){ sx, sy, 34.0f, 20.0f }, sl,
                                        g_vfx.sel_stop == s ? ED_BTN_PRIMARY : ED_BTN_GHOST)) {
                        g_vfx.sel_stop = s;
                    }
                    sx += 37.0f;
                }
                float avail_w = lr.x + lr.w - sx - 4.0f;
                if (avail_w > 60.0f) {
                    char hdr_lbl[64];
                    int ss = g_vfx.sel_stop & 3;
                    snprintf(hdr_lbl, sizeof(hdr_lbl), "HDR %.1f->%.1f  RGBA %.2f %.2f %.2f %.2f",
                             d->emit_birth, d->emit_death,
                             stops[ss][0], stops[ss][1], stops[ss][2], stops[ss][3]);
                    if (ed_ui_measure_text(hdr_lbl, ED_FONT_MONO) > avail_w) {
                        snprintf(hdr_lbl, sizeof(hdr_lbl), "HDR %.1f->%.1f  %.1f/%.1f/%.1f/%.1f",
                                 d->emit_birth, d->emit_death,
                                 stops[ss][0], stops[ss][1], stops[ss][2], stops[ss][3]);
                        if (ed_ui_measure_text(hdr_lbl, ED_FONT_MONO) > avail_w) {
                            snprintf(hdr_lbl, sizeof(hdr_lbl), "HDR %.1f->%.1f",
                                     d->emit_birth, d->emit_death);
                        }
                    }
                    if (ed_ui_measure_text(hdr_lbl, ED_FONT_MONO) <= avail_w) {
                        ed_ui_label_at((EdRect){ sx + 4.0f, sy, avail_w, 20.0f },
                                       hdr_lbl, ED_FONT_MONO, ED_COL_TEXT_SECONDARY, -1);
                    }
                }
                sy += 24.0f;
            }

            /* 4 compact disjoint RGBA scrub bars for the selected stop (zero overlap with rr) */
            (void)stops_t;
            if (sy + 20.0f <= lr.y + lr.h - 22.0f) {
                static const char *const ch_lbl[4] = { "R", "G", "B", "A" };
                static const uint32_t ch_col[4] = {
                    ED_COL_AXIS_X, ED_COL_AXIS_Y, ED_COL_AXIS_Z, ED_COL_TEXT_SECONDARY
                };
                int ss = g_vfx.sel_stop & 3;
                float cw = floorf((lr.w - 3.0f * 4.0f) / 4.0f);
                if (cw >= 32.0f) {
                    for (int c = 0; c < 4; ++c) {
                        EdRect cr = { lr.x + (float)c * (cw + 4.0f), sy, cw, 18.0f };
                        ed_ui_draw_rect(cr, 3.0f, ED_COL_INPUT_WELL, ED_COL_BORDER, 1.0f);
                        float v = vx_clampf(stops[ss][c], 0.0f, 1.0f);
                        ed_ui_draw_rect((EdRect){ cr.x + 1.0f, cr.y + 1.0f, (cr.w - 2.0f) * v, cr.h - 2.0f },
                                        2.0f, ed_col_with_alpha(ch_col[c], 0.45f), 0u, 0.0f);
                        char cl[16];
                        snprintf(cl, sizeof(cl), "%s %.2f", ch_lbl[c], v);
                        ed_ui_label_at(cr, cl, ED_FONT_UI_SM, ED_COL_TEXT_PRIMARY, 0);
                        if (ctx->in && (ctx->in->buttons & ED_MB_LEFT) &&
                            ed_ui_rect_contains(cr, ctx->in->mx, ctx->in->my) &&
                            !ed_ui_is_point_in_popup(ctx->in->mx, ctx->in->my)) {
                            stops[ss][c] = vx_clampf((ctx->in->mx - cr.x) / cr.w, 0.0f, 1.0f);
                            uint32_t pk = vx_pack_rgba8_f(stops[ss]);
                            if (ss == 0) d->col0 = pk;
                            else if (ss == 1) d->col1 = pk;
                            else if (ss == 2) d->col2 = pk;
                            else d->col3 = pk;
                            uint32_t rev = ED_EDIT_CHANGED |
                                ((ctx->in->pressed & ED_MB_LEFT) ? ED_EDIT_STARTED : 0u);
                            vx_track_fx_edit(host, doc, id, &pre, rev, "VFX Stop RGBA");
                        } else if (ctx->in && (ctx->in->released & ED_MB_LEFT) && g_vfx.fx_tx_open) {
                            vx_track_fx_edit(host, doc, id, &pre, ED_EDIT_COMMITTED, "VFX Stop RGBA");
                        }
                    }
                }
                sy += 22.0f;
            }

            /* 5 BowEdMood quick-preset strip at bottom of left column */
            if (sy + 20.0f <= lr.y + lr.h) {
                float mx = lr.x;
                float mw = floorf((lr.w - 4.0f * 4.0f) / 5.0f);
                if (mw >= 40.0f) {
                    for (uint32_t i = 0u; i < VFX_MOOD_COUNT && i < doc->mood_count; ++i) {
                        bool act = (doc->active_mood == i && g_vfx.mood_blend < 0.01f);
                        ed_ui_push_id_u64(0xE000ULL + i);
                        if (ed_ui_button_at((EdRect){ mx, sy, mw, 20.0f },
                                            kMoodShortNames[i],
                                            act ? ED_BTN_PRIMARY : ED_BTN_DEFAULT)) {
                            doc->active_mood = i;
                            g_vfx.mood_blend = 0.0f;
                            vx_push_mood(host, doc);
                        }
                        ed_ui_pop_id();
                        mx += mw + 4.0f;
                    }
                }
            }

            /* Right: interactive Size-Over-Life curve */
            vx_draw_size_curve(ctx, rr, d, id);
        }
    }

    ed_ui_panel_end();
}

/* -------------------------------------------------------------------------- */
/* Viewport Cursor, 3D Gizmos & Main Draw                                     */
/* -------------------------------------------------------------------------- */

static void vx_update_viewport_and_gizmos(EdWsCtx *ctx) {
    EdHostBridge *host = ctx->host;
    EdDocument   *doc  = ctx->doc;
    const EdInput *in  = ctx->in;

    /* Update 3D spawn cursor when hovering unobstructed viewport */
    if (ctx->allow_vp_hit && in && ctx->gframe &&
        ed_ui_rect_contains(ctx->vp_pt, in->mx, in->my) &&
        (in->buttons & ED_MB_RIGHT) == 0u) {
        bool placed = false;
        float w_pt = ctx->gframe->vp_pt[0];
        float h_pt = ctx->gframe->vp_pt[1];
        if (host && host->sample_depth_cpu && w_pt > 1.0f && h_pt > 1.0f) {
            float d_buf = 1.0f;
            if (host->sample_depth_cpu(host->user, in->mx / w_pt, in->my / h_pt, &d_buf)) {
                float ws[4];
                if (ed_gizmo_unproject_depth(ctx->gframe, in->mx, in->my, d_buf, ws)) {
                    memcpy(g_vfx.cursor_ws, ws, sizeof(ws));
                    g_vfx.cursor_ws[3] = 1.0f;
                    placed = true;
                }
            }
        }
        if (!placed && (in->pressed & ED_MB_LEFT) && g_vfx.click_spawn) {
            EdRay ray = ed_gizmo_ray_from_pt(ctx->gframe, in->mx, in->my);
            const float p0[4] = { 0.0f, 0.0f, 0.0f, 1.0f };
            const float up[4] = { 0.0f, 1.0f, 0.0f, 0.0f };
            float t = 12.0f;
            if (!ed_gizmo_ray_plane(&ray, p0, up, &t) || t < 0.5f || t > 180.0f) t = 12.0f;
            g_vfx.cursor_ws[0] = ray.o[0] + ray.d[0] * t;
            g_vfx.cursor_ws[1] = ray.o[1] + ray.d[1] * t;
            g_vfx.cursor_ws[2] = ray.o[2] + ray.d[2] * t;
            g_vfx.cursor_ws[3] = 1.0f;
        }
        if (g_vfx.click_spawn && (in->pressed & ED_MB_LEFT) && !(in->mods & ED_MOD_OPT)) {
            vx_spawn_selected(host, g_vfx.sel_fx, g_vfx.cursor_ws);
        }
    }

    if (ctx->game_view) return;

    /* Draw 3D emitter shape preview at cursor_ws */
    const VfxEffectDesc *d = &doc->vfx_catalog[g_vfx.sel_fx];
    const float up[4] = { 0.0f, 1.0f, 0.0f, 0.0f };
    float r1 = fmaxf(d->shape_r1 * g_vfx.preview_scale, 0.35f);
    uint32_t col = kPoolColors[d->pool_id % VFX_POOL_COUNT];
    ed_gizmo_ring(g_vfx.cursor_ws, up, r1, col, 1.75f, true);
    if (d->shape_kind == VFX_SHAPE_SPHERE || d->shape_kind == VFX_SHAPE_HEMISPHERE) {
        ed_gizmo_sphere(g_vfx.cursor_ws, r1, ed_col_with_alpha(col, 0.45f), true);
    } else if (d->shape_kind == VFX_SHAPE_CONE) {
        float tip[4] = { g_vfx.cursor_ws[0], g_vfx.cursor_ws[1] + 2.0f, g_vfx.cursor_ws[2], 1.0f };
        ed_gizmo_cone(g_vfx.cursor_ws, tip, fmaxf(tanf(fminf(d->spread_rad, 1.2f)) * 1.5f, 0.25f),
                      ed_col_with_alpha(col, 0.55f), true);
    }

    /* Draw Helion Orrery reference rings when on Orrery/Mood tab */
    if (g_vfx.right_tab == 1) {
        const float oc[4] = { VFX_ORRERY_CX, VFX_ORRERY_CY, VFX_ORRERY_CZ - g_vfx.orr_recoil_m, 1.0f };
        ed_gizmo_ring(oc, up, VFX_ORRERY_R_RING,  ED_COL_GOLD, 1.5f, true);
        ed_gizmo_ring(oc, up, VFX_ORRERY_R_RING1, ed_col_with_alpha(ED_COL_GOLD, 0.7f), 1.25f, true);
        ed_gizmo_ring(oc, up, VFX_ORRERY_R_RING2, ed_col_with_alpha(ED_COL_GOLD, 0.5f), 1.0f, true);
        ed_gizmo_sphere(oc, VFX_ORRERY_R_CORE * g_vfx.orr_core_scale,
                        ed_col_with_alpha(ED_COL_WARN, 0.45f), true);
    }
}

void ed_ws_vfx_draw(EdWsCtx *ctx) {
    if (!ctx || !ctx->doc) return;
    g_vfx.last_host = ctx->host;
    g_vfx.last_doc  = ctx->doc;
    vx_ensure_doc_defaults(ctx->doc);

    /* Loop preview timer */
    if (g_vfx.loop_preview) {
        g_vfx.loop_accum_s += vx_clampf(ctx->dt, 0.0f, 0.25f);
        if (g_vfx.loop_accum_s >= g_vfx.loop_interval_s) {
            g_vfx.loop_accum_s = 0.0f;
            vx_spawn_selected(ctx->host, g_vfx.sel_fx, g_vfx.cursor_ws);
        }
    }

    /* Orrery hit_age auto-play & recoil decay */
    if (g_vfx.orr_autoplay) {
        g_vfx.orr_hit_age += vx_clampf(ctx->dt, 0.0f, 0.25f);
        if (g_vfx.orr_hit_age >= 12.0f) {
            g_vfx.orr_hit_age  = 12.0f;
            g_vfx.orr_autoplay = false;
            g_vfx.orr_erupting = false;
        }
        g_vfx.orr_recoil_m *= expf(-3.5f * vx_clampf(ctx->dt, 0.0f, 0.25f));
        if (ctx->host && ctx->host->set_orrery_preview) {
            ctx->host->set_orrery_preview(ctx->host->user, g_vfx.orr_tier,
                                          g_vfx.orr_hit_age, false);
        }
    }

    /* ShaderForge live hot-reload & throttled manifest refresh */
    if (ctx->host && ctx->host->shaders && g_vfx.hot_reload) {
        uint32_t gen = sp_poll_reload(ctx->host->shaders, ctx->now_s);
        if (gen != g_vfx.last_reload_gen) {
            g_vfx.last_reload_gen = gen;
            vx_refresh_manifest(ctx->host);
            g_vfx.last_manifest_poll_s = ctx->now_s;
        }
    }
    if (ctx->now_s - g_vfx.last_manifest_poll_s > 2.5) {
        vx_refresh_manifest(ctx->host);
        g_vfx.last_manifest_poll_s = ctx->now_s;
    }

    vx_update_viewport_and_gizmos(ctx);

    if (g_vfx.graph_expand_req && ctx->dock) {
        if (ctx->dock->bottom_h < 390.0f) {
            if (g_vfx.saved_bottom_h <= 0.0f) g_vfx.saved_bottom_h = ctx->dock->bottom_h;
            ctx->dock->bottom_h = 390.0f;
        }
        ctx->dock->has_bottom  = true;
        ctx->dock->bottom_open = true;
        g_vfx.graph_expand_req = false;
    }
    if (g_vfx.code_expand_req && ctx->dock) {
        if (ctx->dock->bottom_h < 380.0f) {
            if (g_vfx.saved_bottom_h <= 0.0f) g_vfx.saved_bottom_h = ctx->dock->bottom_h;
            ctx->dock->bottom_h = 380.0f;
        }
        ctx->dock->has_bottom  = true;
        ctx->dock->bottom_open = true;
        g_vfx.code_expand_req  = false;
    }

    if (ctx->game_view) {
        g_vfx.code_wants_text = false;
        return;
    }
    vx_draw_left_dock(ctx);
    vx_draw_right_dock(ctx);
    vx_draw_bottom_dock(ctx);
}

bool ed_ws_vfx_handle_key(EdWsCtx *ctx, uint16_t key, uint32_t mods) {
    if (!ctx || !ctx->allow_kbd || ed_ws_vfx_wants_text()) return false;
    if (key == ED_KEY_R && (mods & (ED_MOD_CMD | ED_MOD_SHIFT)) == (ED_MOD_CMD | ED_MOD_SHIFT)) {
        if (ctx->host && ctx->host->shaders) {
            sp_trigger_reload(ctx->host->shaders, NULL);
            ed_ui_toast(ED_TOAST_INFO, "ShaderForge: recompiling all...");
            return true;
        }
    }
    if (key == ED_KEY_SPACE && mods == ED_MOD_NONE) {
        vx_spawn_selected(ctx->host, g_vfx.sel_fx, g_vfx.cursor_ws);
        return true;
    }
    if (key == ED_KEY_8 && mods == ED_MOD_OPT) {
        vx_set_debug_view(ctx->host, (g_vfx.debug_view + 1u) % VFX_DBG_COUNT);
        return true;
    }
    if (key == ED_KEY_S && mods == ED_MOD_CMD && ctx->doc) {
        if (ed_ws_vfx_save(ctx->host, ctx->doc, true)) {
            ed_ui_toast(ED_TOAST_OK, "Saved VFX catalog & moods");
        }
        return true;
    }
    return false;
}