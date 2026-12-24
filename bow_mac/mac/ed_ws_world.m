/*
 * bow Wave 8 — World 3D Scene & Map Editor Workspace (Cmd+1)
 *
 * Implements:
 *   - Scene Outliner (search, category filter, virtualized list, multi-select, Cmd+G group)
 *   - Spawn Palette (1-click place props, watchtowers, steps, sky-bridges, jump-pads,
 *     shrines, relics, lights, VFX emitters, spawners)
 *   - 3D raycast picking + Q/W/E/R TRS gizmo (local/world, snap, Opt+drag clone,
 *     Cmd+D duplicate, X/Del delete, End/Cmd+Down snap-to-ground, F focus)
 *   - Property Inspector (exact TRS, BowProp, BowPlatform, BowEdShrine, Relic, Light,
 *     VFX Emitter, Spawner, Gizmo/Snap, Sky/Lighting/ToD quick sliders)
 *   - Terrain Brush mode (B): Sculpt (6 modes), PBR Splat Paint (6 swatches),
 *     Procedural Scatter (7 presets) + conformal EdTerrainBrushGpu output
 *   - Atomic Save/Load of valley.json (+ optional valley.hmap / valley.splat)
 *   - Full ED_DOM_LEVEL undo/redo preserving persistent uint64_t UIDs
 */

#import <Foundation/Foundation.h>

#include "ed_core.h"
#include "ed_keybinds.h"
#include "ed_terrain.h"
#include "ed_world_gen.h"
#include "ed_level_doctor.h"
#include "ed_spline.h"
#include "ed_light_rig.h"
#include "ed_prefabs.h"
#include "ed_assets.h"

#include <ctype.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifndef ED_PI_F
#define ED_PI_F 3.14159265358979323846f
#endif

/* macOS Carbon virtual keycode for End (not listed in ed_ui.h). */
#define ED_KEY_END_VK       ((uint16_t)0x77u)

#define ED_MAX_WORLD_LIGHTS   64u
#define ED_MAX_WORLD_EMITTERS 64u
#define ED_MAX_WORLD_SEL      256u
#define ED_MAX_OUTLINER_ROWS  (ED_MAX_PROPS + BOW_MAX_PLATFORMS + ED_MAX_SHRINES + \
                               ED_MAX_RELICS + ED_MAX_WORLD_LIGHTS + \
                               ED_MAX_WORLD_EMITTERS + ED_MAX_SPAWNERS)

#define ED_WORLD_UNDO_TAG     0x444C5257u /* 'WRLD' */

/* -------------------------------------------------------------------------- */
/* 1. Types & Workspace State                                                 */
/* -------------------------------------------------------------------------- */

typedef enum : uint8_t {
    ED_WC_PROP     = 0u,
    ED_WC_PLATFORM = 1u,
    ED_WC_SHRINE   = 2u,
    ED_WC_RELIC    = 3u,
    ED_WC_LIGHT    = 4u,
    ED_WC_EMITTER  = 5u,
    ED_WC_SPAWNER  = 6u,
    ED_WC_COUNT    = 7u
} EdWorldCat;

enum : uint32_t {
    ED_WM_PROPS     = 1u << 0,
    ED_WM_PLATFORMS = 1u << 1,
    ED_WM_SHRINES   = 1u << 2,
    ED_WM_RELICS    = 1u << 3,
    ED_WM_LIGHTS    = 1u << 4,
    ED_WM_EMITTERS  = 1u << 5,
    ED_WM_SPAWNERS  = 1u << 6,
    ED_WM_GROUPS    = 1u << 7,
    ED_WM_MOOD      = 1u << 8,
    ED_WM_ALL_ITEMS = 0xFFu
};

typedef struct EdWorldItemRef {
    EdWorldCat cat;
    uint8_t    pad0, pad1, pad2;
    uint32_t   index;
    uint64_t   uid;
} EdWorldItemRef;

typedef struct EdWorldRelic {
    uint64_t uid;
    float    pos[4];   /* xyz, w = scale */
    float    yaw;
    uint32_t kind;     /* 0=Sunstone, 1=Astrolabe, 2=Tablet, 3=Chalice */
    uint32_t lore_id;
    uint32_t flags;    /* b0 = found */
    char     name[24];
} EdWorldRelic;

typedef struct EdWorldLight {
    uint64_t uid;
    float    pos_r[4];   /* xyz, w = radius (m) */
    float    color_i[4]; /* linear/sRGB rgb, w = intensity */
    uint32_t kind;       /* 0=Point, 1=Lantern, 2=Brazier, 3=Rune */
    uint32_t flags;      /* b0 = enabled */
    char     name[24];
} EdWorldLight;

typedef struct EdWorldEmitter {
    uint64_t uid;
    float    pos_s[4];   /* xyz, w = scale */
    float    dir[4];     /* xyz unit, w = 0 */
    uint32_t fx_id;      /* 0..VFX_MAX_EFFECTS-1 */
    float    interval_s; /* 0 = manual only */
    float    accum_s;    /* transient runtime timer */
    uint32_t flags;      /* b0 = enabled */
    char     name[24];
} EdWorldEmitter;

typedef struct EdWorldUndoHdr {
    uint32_t tag;  /* ED_WORLD_UNDO_TAG */
    uint32_t mask; /* ED_WM_* */
    uint32_t pad0;
    uint32_t pad1;
} EdWorldUndoHdr;

typedef struct EdWorldState {
    bool              initialized;
    bool              brush_active;
    bool              has_hover_hit;
    bool              hover_inverted;
    bool              doc_synced_once;
    bool              mood_seeded;
    uint8_t           pad0, pad1;

    EdHostBridge     *last_host;
    EdDocument       *last_doc;
    EdTerrain         terrain;
    EdTerrainBrushGpu brush_gpu;
    float             hover_hit[4];

    /* Workspace-owned scene items (persisted in valley.json) */
    EdWorldRelic      relics[ED_MAX_RELICS];
    uint32_t          relic_count;
    EdWorldLight      lights[ED_MAX_WORLD_LIGHTS];
    uint32_t          light_count;
    EdWorldEmitter    emitters[ED_MAX_WORLD_EMITTERS];
    uint32_t          emitter_count;

    /* Multi-selection (sel[0] is primary/active) */
    EdWorldItemRef    sel[ED_MAX_WORLD_SEL];
    uint32_t          sel_count;

    /* Outliner & UI state */
    char              search[64];
    int               filter_cat;      /* -1 = All, 0..6 = EdWorldCat */
    int               left_tab;        /* 0 = Outliner, 1 = Prefabs, 2 = Assets, 3 = Map */
    int               right_tab;       /* 0 = Inspect, 1 = Sky & ToD, 2 = Gen, 3 = Check */
    int               sky_sub_tab;     /* 0 = Sky, 1 = Lights */
    int               brush_tab;       /* 0 = Brush, 1 = Gen */
    int               gen_sub_tab;     /* 0 = Terrain, 1 = Spline */
    int               palette_tab;     /* 0 = Props, 1 = Platforms, 2 = World */
    float             tod_hours;       /* 0..24 h convenience slider */
    EdRect            toolbar_rect;
    EdRect            palette_rect;
    EdWorldItemRef    rows[ED_MAX_OUTLINER_ROWS];
    uint32_t          row_count;

    /* Pending drag/edit undo snapshot */
    uint8_t          *drag_before;
    uint32_t          drag_before_len;
    uint32_t          drag_mask;
    char              drag_label[24];
    bool              gizmo_dragging;
    bool              insp_dragging;
    uint8_t           pad2, pad3;

    /* Active level filename (default "valley.json") & last save/load status */
    char              active_level_file[128];
    char              status_msg[96];
} EdWorldState;

extern void ed_ws_vfx_seed_moods(EdDocument *doc);

static EdWorldState        g_ws;
static NSMutableDictionary *g_ws_loaded_root = nil;
static BowPlatform         g_default_plats[BOW_MAX_PLATFORMS];
static uint64_t            g_default_plat_uids[BOW_MAX_PLATFORMS];
static uint32_t            g_default_plat_count = 0u;
static bool                g_default_plats_captured = false;
static EdPrefabLib    g_prefabs;
static EdAssetBrowser g_assets;
static bool           g_prefabs_inited;
static bool           g_prefabs_scanned;
static bool           g_assets_inited;
static bool           g_assets_scanned;
static EdWorldGen     g_world_gen;
static bool           g_world_gen_inited;
static EdLevelDoctor  g_level_doctor;
static bool           g_level_doctor_inited;
static EdSplineTool   g_spline;
static bool           g_spline_inited;
static EdLightRig     g_light_rig;
static bool           g_light_rig_inited;

static const char *const kPropKindNames[PROP_KIND_COUNT] = {
    "Pine", "Autumn Birch", "Boulder", "Arch", "Standing Stone", "Target"
};

static const char *const kPlatKindNames[4] = {
    "Watchtower", "Step", "Sky-Bridge", "Jump-Pad"
};

static const char *const kRelicKindNames[4] = {
    "Sunstone", "Astrolabe", "Tablet", "Chalice"
};

static const char *const kLightKindNames[4] = {
    "Point", "Lantern", "Brazier", "Rune"
};

static const char *const kShrineKindNames[4] = {
    "Dawn", "Gale", "Ember", "Aegis"
};

static const char *const kArchShortNames[ED_MAX_ARCHES] = {
    "Wolf", "Wend", "Wyvn", "Btle", "Behm", "Sent", "Stag", "Arch"
};

/* -------------------------------------------------------------------------- */
/* 2. Small Scalar / String / Quat Helpers                                    */
/* -------------------------------------------------------------------------- */

static inline float ws_clampf(float v, float lo, float hi) {
    if (!isfinite(v)) return lo;
    return v < lo ? lo : (v > hi ? hi : v);
}

static inline float ws_finite(float v, float def) {
    return isfinite(v) ? v : def;
}

static inline float ws_rad2deg(float r) { return r * (180.0f / ED_PI_F); }
static inline float ws_deg2rad(float d) { return d * (ED_PI_F / 180.0f); }

static void ws_quat_from_yaw(float yaw, float q[4]) {
    float h = 0.5f * yaw;
    q[0] = 0.0f;
    q[1] = sinf(h);
    q[2] = 0.0f;
    q[3] = cosf(h);
}

static float ws_quat_to_yaw(const float q[4]) {
    float x = q[0], y = q[1], z = q[2], w = q[3];
    float siny = 2.0f * (w * y + x * z);
    float cosy = 1.0f - 2.0f * (y * y + z * z);
    float a = atan2f(siny, cosy);
    return isfinite(a) ? a : 0.0f;
}

static float ws_wrap_rad(float a) {
    while (a >  ED_PI_F) a -= 2.0f * ED_PI_F;
    while (a < -ED_PI_F) a += 2.0f * ED_PI_F;
    return a;
}

static bool ws_icontains(const char *hay, const char *needle) {
    if (!needle || !needle[0]) return true;
    if (!hay) return false;
    size_t nlen = strlen(needle);
    for (const char *p = hay; *p; ++p) {
        size_t i = 0u;
        while (i < nlen && p[i] &&
               tolower((unsigned char)p[i]) == tolower((unsigned char)needle[i])) {
            ++i;
        }
        if (i == nlen) return true;
    }
    return false;
}

static uint32_t ws_cat_mask(EdWorldCat c) {
    return 1u << (uint32_t)c;
}

static uint64_t ws_alloc_uid(EdDocument *doc) {
    if (doc) {
        uint64_t u = ed_uid_alloc(doc);
        if (u != 0ULL) return u;
        if (doc->next_uid == 0ULL) doc->next_uid = 1ULL;
        return doc->next_uid++;
    }
    static uint64_t s_fallback = 0x100000ULL;
    return ++s_fallback;
}

static void ws_ensure_uids(EdDocument *doc) {
    if (!doc) return;
    for (uint32_t i = 0; i < doc->prop_count && i < ED_MAX_PROPS; ++i) {
        if (doc->prop_uids[i] == 0ULL) doc->prop_uids[i] = ws_alloc_uid(doc);
    }
    for (uint32_t i = 0; i < doc->platform_count && i < BOW_MAX_PLATFORMS; ++i) {
        if (doc->platform_uids[i] == 0ULL) doc->platform_uids[i] = ws_alloc_uid(doc);
    }
    for (uint32_t i = 0; i < doc->shrine_count && i < ED_MAX_SHRINES; ++i) {
        if (doc->shrine_uids[i] == 0ULL) doc->shrine_uids[i] = ws_alloc_uid(doc);
    }
    for (uint32_t i = 0; i < doc->spawner_count && i < ED_MAX_SPAWNERS; ++i) {
        if (doc->spawners[i].uid == 0ULL) doc->spawners[i].uid = ws_alloc_uid(doc);
    }
}

static BowEdMood ws_default_golden_mood(void) {
    return (BowEdMood){
        .sun_az_rad = 2.76f, .sun_el_rad = 0.252f,
        .sun_r = 1.0f, .sun_g = 0.68f, .sun_b = 0.36f, .sun_intensity = 3.25f,
        .turbidity = 2.6f, .cloud_cover = 0.28f,
        .zenith_r = 0.14f, .zenith_g = 0.30f, .zenith_b = 0.64f, .star_vis = 0.0f,
        .horizon_r = 0.96f, .horizon_g = 0.66f, .horizon_b = 0.40f, .venus_str = 0.35f,
        .fog_r = 0.86f, .fog_g = 0.64f, .fog_b = 0.44f, .fog_density = 0.0045f,
        .fog_height_falloff = 0.045f, .vol_scatter = 0.45f, .gtao_str = 0.85f,
        .water_tint = 0.50f, .exposure_ev = 0.0f, .bloom_str = 0.08f,
        .wind_speed = 3.2f, .wind_gust = 0.45f
    };
}

static void ws_capture_default_platforms(const EdHostBridge *host, const EdDocument *doc) {
    if (g_default_plats_captured) return;
    if (doc && doc->platform_count > 0u) {
        uint32_t n = doc->platform_count > BOW_MAX_PLATFORMS ? BOW_MAX_PLATFORMS : doc->platform_count;
        memcpy(g_default_plats, doc->platforms, sizeof(BowPlatform) * (size_t)n);
        memcpy(g_default_plat_uids, doc->platform_uids, sizeof(uint64_t) * (size_t)n);
        g_default_plat_count = n;
        g_default_plats_captured = true;
    } else if (host && host->tmap_platforms && host->tmap_platform_count > 0u) {
        uint32_t n = host->tmap_platform_count > BOW_MAX_PLATFORMS ? BOW_MAX_PLATFORMS : host->tmap_platform_count;
        memcpy(g_default_plats, host->tmap_platforms, sizeof(BowPlatform) * (size_t)n);
        memset(g_default_plat_uids, 0, sizeof(uint64_t) * (size_t)n);
        g_default_plat_count = n;
        g_default_plats_captured = true;
    }
}

static BowEdMood *ws_active_mood(EdDocument *doc) {
    if (!doc) return NULL;
    if (doc->mood_count < 5u) {
        ed_ws_vfx_seed_moods(doc);
    }
    if (doc->mood_count == 0u) {
        doc->moods[0] = ws_default_golden_mood();
        snprintf(doc->mood_names[0], sizeof(doc->mood_names[0]), "Golden Hour");
        doc->mood_count = 1u;
        doc->active_mood = 0u;
    }
    if (doc->active_mood >= doc->mood_count || doc->active_mood >= ED_MAX_MOODS) {
        doc->active_mood = 0u;
    }
    return &doc->moods[doc->active_mood];
}

static void ws_apply_tod_preset(BowEdMood *m, int preset, float *out_hours) {
    if (!m) return;
    *m = ws_default_golden_mood();
    switch (preset) {
        case 0: /* Dawn */
            m->sun_az_rad = 1.35f; m->sun_el_rad = 0.16f;
            m->sun_r = 1.0f; m->sun_g = 0.62f; m->sun_b = 0.48f; m->sun_intensity = 2.4f;
            m->fog_r = 0.85f; m->fog_g = 0.68f; m->fog_b = 0.72f; m->fog_density = 0.0065f;
            m->vol_scatter = 0.58f; m->star_vis = 0.15f;
            if (out_hours) *out_hours = 6.3f;
            break;
        case 1: /* Noon */
            m->sun_az_rad = 2.10f; m->sun_el_rad = 1.12f;
            m->sun_r = 1.0f; m->sun_g = 0.96f; m->sun_b = 0.88f; m->sun_intensity = 4.2f;
            m->zenith_r = 0.10f; m->zenith_g = 0.34f; m->zenith_b = 0.82f;
            m->horizon_r = 0.62f; m->horizon_g = 0.78f; m->horizon_b = 0.95f;
            m->fog_r = 0.72f; m->fog_g = 0.82f; m->fog_b = 0.92f; m->fog_density = 0.0022f;
            m->vol_scatter = 0.22f; m->exposure_ev = -0.25f;
            if (out_hours) *out_hours = 12.0f;
            break;
        case 2: /* Golden */
            if (out_hours) *out_hours = 17.6f;
            break;
        case 3: /* Dusk */
            m->sun_az_rad = 3.05f; m->sun_el_rad = 0.06f;
            m->sun_r = 0.98f; m->sun_g = 0.42f; m->sun_b = 0.24f; m->sun_intensity = 1.6f;
            m->zenith_r = 0.07f; m->zenith_g = 0.11f; m->zenith_b = 0.28f;
            m->horizon_r = 0.78f; m->horizon_g = 0.36f; m->horizon_b = 0.30f;
            m->fog_r = 0.48f; m->fog_g = 0.30f; m->fog_b = 0.36f; m->fog_density = 0.0060f;
            m->star_vis = 0.45f; m->venus_str = 0.70f; m->exposure_ev = 0.25f;
            if (out_hours) *out_hours = 19.4f;
            break;
        case 4: /* Night */
            m->sun_az_rad = 0.65f; m->sun_el_rad = 0.48f; /* moonlight */
            m->sun_r = 0.45f; m->sun_g = 0.62f; m->sun_b = 1.0f; m->sun_intensity = 0.55f;
            m->zenith_r = 0.02f; m->zenith_g = 0.035f; m->zenith_b = 0.09f;
            m->horizon_r = 0.08f; m->horizon_g = 0.13f; m->horizon_b = 0.24f;
            m->fog_r = 0.07f; m->fog_g = 0.11f; m->fog_b = 0.20f; m->fog_density = 0.0055f;
            m->star_vis = 1.0f; m->vol_scatter = 0.18f; m->exposure_ev = 0.65f;
            if (out_hours) *out_hours = 23.0f;
            break;
        default:
            break;
    }
}

/* -------------------------------------------------------------------------- */
/* 3. Host Sync & Selection Helpers                                           */
/* -------------------------------------------------------------------------- */

static void ws_sync_host(EdHostBridge *host, const EdDocument *doc, uint32_t mask, bool rebuild_sim) {
    if (!host || !doc) return;
    uint32_t rmask = ED_REBUILD_NONE;
    if (mask & ED_WM_PROPS) {
        if (host->upload_props) host->upload_props(host->user, doc->props, doc->prop_count);
        if (rebuild_sim && host->world_handle != 0ULL) {
            (void)bow_ed_props_replace(host->world_handle, doc->props, doc->prop_count);
            rmask |= ED_REBUILD_BVH | ED_REBUILD_OBSTACLES | ED_REBUILD_SDF |
                     ED_REBUILD_FLOW | ED_REBUILD_TARGETS;
        }
    }
    if (mask & ED_WM_PLATFORMS) {
        if (host->upload_platforms) host->upload_platforms(host->user, doc->platforms, doc->platform_count);
        if (rebuild_sim && host->world_handle != 0ULL) {
            (void)bow_ed_platforms_replace(host->world_handle, doc->platforms, doc->platform_count);
            rmask |= ED_REBUILD_BVH | ED_REBUILD_OBSTACLES | ED_REBUILD_SDF | ED_REBUILD_FLOW;
        }
    }
    if (mask & ED_WM_SHRINES) {
        if (rebuild_sim && host->world_handle != 0ULL) {
            (void)bow_ed_shrines_replace(host->world_handle, doc->shrines, doc->shrine_count);
        }
    }
    if ((mask & ED_WM_MOOD) && host->apply_mood && doc->mood_count > 0u) {
        uint32_t mi = doc->active_mood < doc->mood_count ? doc->active_mood : 0u;
        host->apply_mood(host->user, &doc->moods[mi]);
    }
    if (rmask != ED_REBUILD_NONE && host->world_handle != 0ULL) {
        (void)bow_ed_rebuild_dirty(host->world_handle, rmask);
    }
}

static bool ws_find_by_uid(const EdDocument *doc, EdWorldCat cat, uint64_t uid, uint32_t *out_idx) {
    if (uid == 0ULL) return false;
    switch (cat) {
        case ED_WC_PROP:
            if (!doc) return false;
            for (uint32_t i = 0; i < doc->prop_count; ++i)
                if (doc->prop_uids[i] == uid) { *out_idx = i; return true; }
            return false;
        case ED_WC_PLATFORM:
            if (!doc) return false;
            for (uint32_t i = 0; i < doc->platform_count; ++i)
                if (doc->platform_uids[i] == uid) { *out_idx = i; return true; }
            return false;
        case ED_WC_SHRINE:
            if (!doc) return false;
            for (uint32_t i = 0; i < doc->shrine_count; ++i)
                if (doc->shrine_uids[i] == uid) { *out_idx = i; return true; }
            return false;
        case ED_WC_RELIC:
            for (uint32_t i = 0; i < g_ws.relic_count; ++i)
                if (g_ws.relics[i].uid == uid) { *out_idx = i; return true; }
            return false;
        case ED_WC_LIGHT:
            for (uint32_t i = 0; i < g_ws.light_count; ++i)
                if (g_ws.lights[i].uid == uid) { *out_idx = i; return true; }
            return false;
        case ED_WC_EMITTER:
            for (uint32_t i = 0; i < g_ws.emitter_count; ++i)
                if (g_ws.emitters[i].uid == uid) { *out_idx = i; return true; }
            return false;
        case ED_WC_SPAWNER:
            if (!doc) return false;
            for (uint32_t i = 0; i < doc->spawner_count; ++i)
                if (doc->spawners[i].uid == uid) { *out_idx = i; return true; }
            return false;
        case ED_WC_COUNT:
            return false;
    }
    return false;
}

static uint64_t ws_item_uid(const EdDocument *doc, EdWorldCat cat, uint32_t idx) {
    switch (cat) {
        case ED_WC_PROP:     return (doc && idx < doc->prop_count)     ? doc->prop_uids[idx]     : 0ULL;
        case ED_WC_PLATFORM: return (doc && idx < doc->platform_count) ? doc->platform_uids[idx] : 0ULL;
        case ED_WC_SHRINE:   return (doc && idx < doc->shrine_count)   ? doc->shrine_uids[idx]   : 0ULL;
        case ED_WC_RELIC:    return (idx < g_ws.relic_count)           ? g_ws.relics[idx].uid    : 0ULL;
        case ED_WC_LIGHT:    return (idx < g_ws.light_count)           ? g_ws.lights[idx].uid    : 0ULL;
        case ED_WC_EMITTER:  return (idx < g_ws.emitter_count)         ? g_ws.emitters[idx].uid  : 0ULL;
        case ED_WC_SPAWNER:  return (doc && idx < doc->spawner_count)  ? doc->spawners[idx].uid  : 0ULL;
        case ED_WC_COUNT:    return 0ULL;
    }
    return 0ULL;
}

static void ws_sel_mirror_to_core(EdSelection *core_sel) {
    if (!core_sel) return;
    memset(core_sel, 0, sizeof(*core_sel));
    if (g_ws.sel_count == 0u) return;
    const EdWorldItemRef *r = &g_ws.sel[0];
    core_sel->index = r->index;
    core_sel->uid   = r->uid;
    switch (r->cat) {
        case ED_WC_PROP:     core_sel->kind = ED_SEL_PROP;     break;
        case ED_WC_PLATFORM: core_sel->kind = ED_SEL_PLATFORM; break;
        case ED_WC_SHRINE:   core_sel->kind = ED_SEL_SHRINE;   break;
        case ED_WC_SPAWNER:  core_sel->kind = ED_SEL_SPAWNER;  break;
        case ED_WC_RELIC:
        case ED_WC_LIGHT:
        case ED_WC_EMITTER:
        case ED_WC_COUNT:
            core_sel->kind = ED_SEL_NONE;
            break;
    }
}

static void ws_sel_revalidate(const EdDocument *doc, EdSelection *core_sel) {
    uint32_t out = 0u;
    for (uint32_t i = 0; i < g_ws.sel_count; ++i) {
        EdWorldItemRef r = g_ws.sel[i];
        uint32_t idx = 0u;
        if (ws_find_by_uid(doc, r.cat, r.uid, &idx)) {
            r.index = idx;
            g_ws.sel[out++] = r;
        }
    }
    g_ws.sel_count = out;
    ws_sel_mirror_to_core(core_sel);
}

static int32_t ws_sel_find(EdWorldCat cat, uint64_t uid) {
    for (uint32_t i = 0; i < g_ws.sel_count; ++i) {
        if (g_ws.sel[i].cat == cat && g_ws.sel[i].uid == uid) return (int32_t)i;
    }
    return -1;
}

static void ws_sel_clear(EdSelection *core_sel) {
    g_ws.sel_count = 0u;
    ws_sel_mirror_to_core(core_sel);
}

static void ws_sel_set_single(EdWorldCat cat, uint32_t idx, uint64_t uid, EdSelection *core_sel) {
    if (uid == 0ULL) { ws_sel_clear(core_sel); return; }
    g_ws.sel[0] = (EdWorldItemRef){ .cat = cat, .index = idx, .uid = uid };
    g_ws.sel_count = 1u;
    ws_sel_mirror_to_core(core_sel);
}

static void ws_sel_toggle(EdWorldCat cat, uint32_t idx, uint64_t uid, EdSelection *core_sel) {
    if (uid == 0ULL) return;
    int32_t pos = ws_sel_find(cat, uid);
    if (pos >= 0) {
        for (uint32_t i = (uint32_t)pos; i + 1u < g_ws.sel_count; ++i) {
            g_ws.sel[i] = g_ws.sel[i + 1u];
        }
        g_ws.sel_count--;
    } else if (g_ws.sel_count < ED_MAX_WORLD_SEL) {
        /* Make newly added item primary (slot 0). */
        for (uint32_t i = g_ws.sel_count; i > 0u; --i) {
            g_ws.sel[i] = g_ws.sel[i - 1u];
        }
        g_ws.sel[0] = (EdWorldItemRef){ .cat = cat, .index = idx, .uid = uid };
        g_ws.sel_count++;
    }
    ws_sel_mirror_to_core(core_sel);
}

static uint32_t ws_sel_mask(void) {
    uint32_t m = 0u;
    for (uint32_t i = 0; i < g_ws.sel_count; ++i) {
        m |= ws_cat_mask(g_ws.sel[i].cat);
    }
    return m;
}

/* -------------------------------------------------------------------------- */
/* 4. Compact Category-Masked Undo / Redo                                     */
/* -------------------------------------------------------------------------- */

static uint8_t *ws_pack_snapshot(const EdDocument *doc, uint32_t mask, uint32_t *out_len) {
    if (!doc) { *out_len = 0u; return NULL; }
    size_t sz = sizeof(EdWorldUndoHdr);
    if (mask & ED_WM_PROPS)
        sz += sizeof(uint32_t) + (size_t)doc->prop_count * (sizeof(BowProp) + sizeof(uint64_t) * 2u);
    if (mask & ED_WM_PLATFORMS)
        sz += sizeof(uint32_t) + (size_t)doc->platform_count * (sizeof(BowPlatform) + sizeof(uint64_t));
    if (mask & ED_WM_SHRINES)
        sz += sizeof(uint32_t) + (size_t)doc->shrine_count * (sizeof(BowEdShrine) + sizeof(uint64_t));
    if (mask & ED_WM_RELICS)
        sz += sizeof(uint32_t) + (size_t)g_ws.relic_count * sizeof(EdWorldRelic);
    if (mask & ED_WM_LIGHTS)
        sz += sizeof(uint32_t) + (size_t)g_ws.light_count * sizeof(EdWorldLight);
    if (mask & ED_WM_EMITTERS)
        sz += sizeof(uint32_t) + (size_t)g_ws.emitter_count * sizeof(EdWorldEmitter);
    if (mask & ED_WM_SPAWNERS)
        sz += sizeof(uint32_t) + (size_t)doc->spawner_count * sizeof(EdSpawner);
    if (mask & ED_WM_GROUPS)
        sz += sizeof(uint32_t) + (size_t)doc->group_count * sizeof(EdGroup);
    if (mask & ED_WM_MOOD)
        sz += sizeof(uint32_t) + sizeof(BowEdMood);

    uint8_t *buf = (uint8_t *)malloc(sz);
    if (!buf) { *out_len = 0u; return NULL; }
    uint8_t *p = buf;
    EdWorldUndoHdr h = { ED_WORLD_UNDO_TAG, mask, 0u, 0u };
    memcpy(p, &h, sizeof(h)); p += sizeof(h);

#define WS_PUT(ptr, nbytes) do { if ((nbytes) > 0u) { memcpy(p, (ptr), (nbytes)); p += (nbytes); } } while (0)
    if (mask & ED_WM_PROPS) {
        uint32_t n = doc->prop_count;
        WS_PUT(&n, 4u);
        WS_PUT(doc->props, (size_t)n * sizeof(BowProp));
        WS_PUT(doc->prop_uids, (size_t)n * sizeof(uint64_t));
        WS_PUT(doc->prop_groups, (size_t)n * sizeof(uint64_t));
    }
    if (mask & ED_WM_PLATFORMS) {
        uint32_t n = doc->platform_count;
        WS_PUT(&n, 4u);
        WS_PUT(doc->platforms, (size_t)n * sizeof(BowPlatform));
        WS_PUT(doc->platform_uids, (size_t)n * sizeof(uint64_t));
    }
    if (mask & ED_WM_SHRINES) {
        uint32_t n = doc->shrine_count;
        WS_PUT(&n, 4u);
        WS_PUT(doc->shrines, (size_t)n * sizeof(BowEdShrine));
        WS_PUT(doc->shrine_uids, (size_t)n * sizeof(uint64_t));
    }
    if (mask & ED_WM_RELICS) {
        uint32_t n = g_ws.relic_count;
        WS_PUT(&n, 4u);
        WS_PUT(g_ws.relics, (size_t)n * sizeof(EdWorldRelic));
    }
    if (mask & ED_WM_LIGHTS) {
        uint32_t n = g_ws.light_count;
        WS_PUT(&n, 4u);
        WS_PUT(g_ws.lights, (size_t)n * sizeof(EdWorldLight));
    }
    if (mask & ED_WM_EMITTERS) {
        uint32_t n = g_ws.emitter_count;
        WS_PUT(&n, 4u);
        WS_PUT(g_ws.emitters, (size_t)n * sizeof(EdWorldEmitter));
    }
    if (mask & ED_WM_SPAWNERS) {
        uint32_t n = doc->spawner_count;
        WS_PUT(&n, 4u);
        WS_PUT(doc->spawners, (size_t)n * sizeof(EdSpawner));
    }
    if (mask & ED_WM_GROUPS) {
        uint32_t n = doc->group_count;
        WS_PUT(&n, 4u);
        WS_PUT(doc->groups, (size_t)n * sizeof(EdGroup));
    }
    if (mask & ED_WM_MOOD) {
        uint32_t mi = (doc->active_mood < ED_MAX_MOODS) ? doc->active_mood : 0u;
        WS_PUT(&mi, 4u);
        WS_PUT(&doc->moods[mi], sizeof(BowEdMood));
    }
#undef WS_PUT

    *out_len = (uint32_t)sz;
    return buf;
}

static bool ws_unpack_snapshot(EdDocument *doc, const void *payload, uint32_t len, uint32_t *out_mask) {
    if (!doc || !payload || len < sizeof(EdWorldUndoHdr)) return false;
    EdWorldUndoHdr h;
    memcpy(&h, payload, sizeof(h));
    if (h.tag != ED_WORLD_UNDO_TAG) return false;
    const uint8_t *p = (const uint8_t *)payload + sizeof(h);
    size_t rem = len - sizeof(h);

#define WS_GET(dst, nbytes) do { \
    if (rem < (nbytes)) return false; \
    if ((nbytes) > 0u) { memcpy((dst), p, (nbytes)); p += (nbytes); rem -= (nbytes); } \
} while (0)

    if (h.mask & ED_WM_PROPS) {
        uint32_t n = 0u; WS_GET(&n, 4u);
        if (n > ED_MAX_PROPS) return false;
        WS_GET(doc->props, (size_t)n * sizeof(BowProp));
        WS_GET(doc->prop_uids, (size_t)n * sizeof(uint64_t));
        WS_GET(doc->prop_groups, (size_t)n * sizeof(uint64_t));
        doc->prop_count = n;
    }
    if (h.mask & ED_WM_PLATFORMS) {
        uint32_t n = 0u; WS_GET(&n, 4u);
        if (n > BOW_MAX_PLATFORMS) return false;
        WS_GET(doc->platforms, (size_t)n * sizeof(BowPlatform));
        WS_GET(doc->platform_uids, (size_t)n * sizeof(uint64_t));
        doc->platform_count = n;
    }
    if (h.mask & ED_WM_SHRINES) {
        uint32_t n = 0u; WS_GET(&n, 4u);
        if (n > ED_MAX_SHRINES) return false;
        WS_GET(doc->shrines, (size_t)n * sizeof(BowEdShrine));
        WS_GET(doc->shrine_uids, (size_t)n * sizeof(uint64_t));
        doc->shrine_count = n;
    }
    if (h.mask & ED_WM_RELICS) {
        uint32_t n = 0u; WS_GET(&n, 4u);
        if (n > ED_MAX_RELICS) return false;
        WS_GET(g_ws.relics, (size_t)n * sizeof(EdWorldRelic));
        g_ws.relic_count = n;
    }
    if (h.mask & ED_WM_LIGHTS) {
        uint32_t n = 0u; WS_GET(&n, 4u);
        if (n > ED_MAX_WORLD_LIGHTS) return false;
        WS_GET(g_ws.lights, (size_t)n * sizeof(EdWorldLight));
        g_ws.light_count = n;
    }
    if (h.mask & ED_WM_EMITTERS) {
        uint32_t n = 0u; WS_GET(&n, 4u);
        if (n > ED_MAX_WORLD_EMITTERS) return false;
        WS_GET(g_ws.emitters, (size_t)n * sizeof(EdWorldEmitter));
        g_ws.emitter_count = n;
    }
    if (h.mask & ED_WM_SPAWNERS) {
        uint32_t n = 0u; WS_GET(&n, 4u);
        if (n > ED_MAX_SPAWNERS) return false;
        WS_GET(doc->spawners, (size_t)n * sizeof(EdSpawner));
        doc->spawner_count = n;
    }
    if (h.mask & ED_WM_GROUPS) {
        uint32_t n = 0u; WS_GET(&n, 4u);
        if (n > ED_MAX_GROUPS) return false;
        WS_GET(doc->groups, (size_t)n * sizeof(EdGroup));
        doc->group_count = n;
    }
    if (h.mask & ED_WM_MOOD) {
        uint32_t mi = 0u; WS_GET(&mi, 4u);
        if (mi >= ED_MAX_MOODS) return false;
        WS_GET(&doc->moods[mi], sizeof(BowEdMood));
        if (doc->mood_count <= mi) doc->mood_count = mi + 1u;
        doc->active_mood = mi;
    }
#undef WS_GET
    if (out_mask) *out_mask = h.mask;
    return true;
}

static uint32_t ws_rebuild_mask_for(uint32_t wmask) {
    uint32_t r = ED_REBUILD_NONE;
    if (wmask & (ED_WM_PROPS | ED_WM_PLATFORMS)) {
        r |= ED_REBUILD_BVH | ED_REBUILD_OBSTACLES | ED_REBUILD_SDF | ED_REBUILD_FLOW;
    }
    if (wmask & ED_WM_PROPS) r |= ED_REBUILD_TARGETS;
    return r;
}

static void ws_drag_begin(const EdDocument *doc, uint32_t mask, const char *label) {
    free(g_ws.drag_before);
    g_ws.drag_before = ws_pack_snapshot(doc, mask, &g_ws.drag_before_len);
    g_ws.drag_mask = mask;
    snprintf(g_ws.drag_label, sizeof(g_ws.drag_label), "%s", label ? label : "Edit");
}

static void ws_drag_commit(EdDocument *doc, EdHostBridge *host, uint64_t coalesce_key) {
    if (!g_ws.drag_before || !doc) {
        free(g_ws.drag_before); g_ws.drag_before = NULL; g_ws.drag_before_len = 0u;
        return;
    }
    uint32_t alen = 0u;
    uint8_t *aft = ws_pack_snapshot(doc, g_ws.drag_mask, &alen);
    if (aft && (alen != g_ws.drag_before_len || memcmp(g_ws.drag_before, aft, alen) != 0)) {
        uint64_t uid = (g_ws.sel_count > 0u) ? g_ws.sel[0].uid : (uint64_t)ED_WORLD_UNDO_TAG;
        (void)ed_undo_push(ED_DOM_LEVEL, ED_OP_BLOB, g_ws.drag_label,
                           uid, coalesce_key, ws_rebuild_mask_for(g_ws.drag_mask),
                           g_ws.drag_before, g_ws.drag_before_len, aft, alen);
        ws_sync_host(host, doc, g_ws.drag_mask, true);
    }
    free(aft);
    free(g_ws.drag_before);
    g_ws.drag_before = NULL;
    g_ws.drag_before_len = 0u;
    g_ws.drag_mask = 0u;
}

static void ws_drag_cancel(EdDocument *doc, EdHostBridge *host, EdSelection *core_sel) {
    if (g_ws.drag_before && doc) {
        uint32_t m = 0u;
        if (ws_unpack_snapshot(doc, g_ws.drag_before, g_ws.drag_before_len, &m)) {
            ws_sel_revalidate(doc, core_sel);
            ws_sync_host(host, doc, m, true);
        }
    }
    free(g_ws.drag_before);
    g_ws.drag_before = NULL;
    g_ws.drag_before_len = 0u;
    g_ws.drag_mask = 0u;
}

static void ws_undo_apply(void *user, const EdUndoEntry *e,
                          const void *payload, uint32_t len, bool is_redo) {
    (void)user;
    (void)is_redo;
    EdDocument *doc = g_ws.last_doc ? g_ws.last_doc : ed_core_get_doc();
    EdHostBridge *host = g_ws.last_host;
    if (ed_terrain_apply_undo(&g_ws.terrain, doc, host, e, payload, len)) {
        ws_sel_revalidate(doc, ed_core_get_selection());
        return;
    }
    if (e && e->op == ED_OP_BLOB && doc) {
        uint32_t m = 0u;
        if (ws_unpack_snapshot(doc, payload, len, &m)) {
            ws_sel_revalidate(doc, ed_core_get_selection());
            ws_sync_host(host, doc, m, true);
        }
    }
}

/* -------------------------------------------------------------------------- */
/* 5. Item Bounds, Transforms, Labels & Scene Actions                         */
/* -------------------------------------------------------------------------- */

static void ws_prop_dims(uint32_t kind, float scale, float *out_r, float *out_h) {
    float s = fmaxf(scale, 0.1f);
    switch (kind) {
        case PROP_PINE:    *out_r = 1.6f * s; *out_h = 9.0f * s; break;
        case PROP_AUTUMN:  *out_r = 1.8f * s; *out_h = 7.2f * s; break;
        case PROP_BOULDER: *out_r = 1.4f * s; *out_h = 2.0f * s; break;
        case PROP_ARCH:    *out_r = 4.2f * s; *out_h = 9.2f * s; break;
        case PROP_STONE:   *out_r = 0.9f * s; *out_h = 3.2f * s; break;
        case PROP_TARGET:  *out_r = 0.9f * s; *out_h = 2.2f * s; break;
        default:           *out_r = 1.0f * s; *out_h = 2.0f * s; break;
    }
}

static bool ws_item_pose(const EdDocument *doc, EdWorldItemRef r,
                         float out_pos[4], float *out_yaw,
                         float out_bmin[4], float out_bmax[4]) {
    float px = 0.0f, py = 0.0f, pz = 0.0f, yaw = 0.0f;
    float hx = 1.0f, hy0 = 0.0f, hy1 = 1.0f, hz = 1.0f;
    switch (r.cat) {
        case ED_WC_PROP: {
            if (!doc || r.index >= doc->prop_count) return false;
            const BowProp *p = &doc->props[r.index];
            px = p->x; py = p->y; pz = p->z; yaw = p->yaw;
            float pr = 1.0f, ph = 2.0f;
            ws_prop_dims(p->kind, p->scale, &pr, &ph);
            hx = hz = pr; hy0 = 0.0f; hy1 = ph;
            break;
        }
        case ED_WC_PLATFORM: {
            if (!doc || r.index >= doc->platform_count) return false;
            const BowPlatform *p = &doc->platforms[r.index];
            px = p->cx; py = p->top_y; pz = p->cz; yaw = 0.0f;
            hx = fmaxf(p->hx, 0.25f); hz = fmaxf(p->hz, 0.25f);
            hy0 = fminf(p->base_y - p->top_y, -fmaxf(p->deck_thick, 0.2f));
            hy1 = 0.25f;
            break;
        }
        case ED_WC_SHRINE: {
            if (!doc || r.index >= doc->shrine_count) return false;
            const BowEdShrine *s = &doc->shrines[r.index];
            px = s->x; py = s->y; pz = s->z; yaw = s->yaw;
            hx = hz = fmaxf(s->radius * 0.5f, 1.2f); hy0 = 0.0f; hy1 = 3.6f;
            break;
        }
        case ED_WC_RELIC: {
            if (r.index >= g_ws.relic_count) return false;
            const EdWorldRelic *rl = &g_ws.relics[r.index];
            px = rl->pos[0]; py = rl->pos[1]; pz = rl->pos[2]; yaw = rl->yaw;
            float rad = 0.65f * fmaxf(rl->pos[3], 0.2f);
            hx = hz = rad; hy0 = -rad; hy1 = rad;
            break;
        }
        case ED_WC_LIGHT: {
            if (r.index >= g_ws.light_count) return false;
            const EdWorldLight *lt = &g_ws.lights[r.index];
            px = lt->pos_r[0]; py = lt->pos_r[1]; pz = lt->pos_r[2];
            hx = hz = 0.6f; hy0 = -0.6f; hy1 = 0.6f;
            break;
        }
        case ED_WC_EMITTER: {
            if (r.index >= g_ws.emitter_count) return false;
            const EdWorldEmitter *em = &g_ws.emitters[r.index];
            px = em->pos_s[0]; py = em->pos_s[1]; pz = em->pos_s[2];
            hx = hz = 0.7f; hy0 = -0.7f; hy1 = 0.7f;
            break;
        }
        case ED_WC_SPAWNER: {
            if (!doc || r.index >= doc->spawner_count) return false;
            const EdSpawner *sp = &doc->spawners[r.index];
            px = sp->pos_r[0]; py = sp->pos_r[1]; pz = sp->pos_r[2];
            float rad = fmaxf(sp->pos_r[3], 1.0f);
            hx = hz = fminf(rad, 4.0f); hy0 = 0.0f; hy1 = 2.0f;
            break;
        }
        case ED_WC_COUNT:
            return false;
    }
    if (out_pos)  { out_pos[0] = px; out_pos[1] = py; out_pos[2] = pz; out_pos[3] = 1.0f; }
    if (out_yaw)  *out_yaw = yaw;
    if (out_bmin) { out_bmin[0] = px - hx; out_bmin[1] = py + hy0; out_bmin[2] = pz - hz; out_bmin[3] = 1.0f; }
    if (out_bmax) { out_bmax[0] = px + hx; out_bmax[1] = py + hy1; out_bmax[2] = pz + hz; out_bmax[3] = 1.0f; }
    return true;
}

static void ws_item_label(const EdDocument *doc, EdWorldItemRef r,
                          char *buf, size_t cap, const char **out_badge) {
    const char *badge = "";
    switch (r.cat) {
        case ED_WC_PROP: {
            uint32_t k = (doc && r.index < doc->prop_count) ? doc->props[r.index].kind : 0u;
            const char *kn = k < PROP_KIND_COUNT ? kPropKindNames[k] : "Prop";
            snprintf(buf, cap, "%s #%u", kn, r.index);
            badge = (doc && doc->prop_groups[r.index] != 0ULL) ? "GRP" : "PRP";
            break;
        }
        case ED_WC_PLATFORM: {
            uint32_t k = (doc && r.index < doc->platform_count) ? doc->platforms[r.index].kind : 0u;
            const char *kn = k < 4u ? kPlatKindNames[k] : "Platform";
            snprintf(buf, cap, "%s #%u", kn, r.index);
            badge = "PLT";
            break;
        }
        case ED_WC_SHRINE: {
            uint32_t k = (doc && r.index < doc->shrine_count) ? doc->shrines[r.index].kind : 0u;
            snprintf(buf, cap, "Shrine %s #%u", k < 4u ? kShrineKindNames[k] : "", r.index);
            badge = "SHR";
            break;
        }
        case ED_WC_RELIC:
            if (r.index < g_ws.relic_count && g_ws.relics[r.index].name[0])
                snprintf(buf, cap, "%s", g_ws.relics[r.index].name);
            else
                snprintf(buf, cap, "Relic #%u", r.index);
            badge = "RLC";
            break;
        case ED_WC_LIGHT:
            if (r.index < g_ws.light_count && g_ws.lights[r.index].name[0])
                snprintf(buf, cap, "%s", g_ws.lights[r.index].name);
            else
                snprintf(buf, cap, "Light #%u", r.index);
            badge = "LGT";
            break;
        case ED_WC_EMITTER:
            if (r.index < g_ws.emitter_count && g_ws.emitters[r.index].name[0])
                snprintf(buf, cap, "%s", g_ws.emitters[r.index].name);
            else
                snprintf(buf, cap, "VFX #%u", r.index);
            badge = "VFX";
            break;
        case ED_WC_SPAWNER:
            snprintf(buf, cap, "Spawner #%u", r.index);
            badge = "SPN";
            break;
        case ED_WC_COUNT:
            snprintf(buf, cap, "Item");
            break;
    }
    if (out_badge) *out_badge = badge;
}

static void ws_apply_delta_to_item(EdDocument *doc, EdWorldItemRef r,
                                   const float pivot[4],
                                   const EdGizmoDelta *gd) {
    float dx = ws_finite(gd->dpos[0], 0.0f);
    float dy = ws_finite(gd->dpos[1], 0.0f);
    float dz = ws_finite(gd->dpos[2], 0.0f);
    float dyaw = ws_quat_to_yaw(gd->dquat);
    float sx = ws_clampf(gd->dscale[0], 0.1f, 10.0f);
    float sy = ws_clampf(gd->dscale[1], 0.1f, 10.0f);
    float sz = ws_clampf(gd->dscale[2], 0.1f, 10.0f);
    float su = (fabsf(sx - 1.0f) >= fabsf(sy - 1.0f) && fabsf(sx - 1.0f) >= fabsf(sz - 1.0f))
                ? sx : (fabsf(sy - 1.0f) >= fabsf(sz - 1.0f) ? sy : sz);
    float cy = cosf(dyaw), sn = sinf(dyaw);

    float pos[4] = { 0, 0, 0, 1 };
    if (!ws_item_pose(doc, r, pos, NULL, NULL, NULL)) return;
    float rx = pos[0] - pivot[0];
    float rz = pos[2] - pivot[2];
    float nx = pivot[0] + (rx * cy + rz * sn) + dx;
    float ny = pos[1] + dy;
    float nz = pivot[2] + (-rx * sn + rz * cy) + dz;

    switch (r.cat) {
        case ED_WC_PROP: {
            BowProp *p = &doc->props[r.index];
            p->x = nx; p->y = ny; p->z = nz;
            p->yaw = ws_wrap_rad(p->yaw + dyaw);
            float old_s = fmaxf(p->scale, 0.05f);
            p->scale = ws_clampf(p->scale * su, 0.1f, 20.0f);
            p->radius = ws_clampf(p->radius * (p->scale / old_s), 0.1f, 30.0f);
            break;
        }
        case ED_WC_PLATFORM: {
            BowPlatform *p = &doc->platforms[r.index];
            float h = p->top_y - p->base_y;
            p->cx = nx; p->cz = nz;
            p->top_y = ny;
            p->base_y = ny - h;
            p->hx = ws_clampf(p->hx * sx, 0.5f, 40.0f);
            p->hz = ws_clampf(p->hz * sz, 0.5f, 40.0f);
            if (fabsf(sy - 1.0f) > 1e-4f) {
                p->top_y = p->base_y + ws_clampf(h * sy, 0.4f, 60.0f);
            }
            break;
        }
        case ED_WC_SHRINE: {
            BowEdShrine *s = &doc->shrines[r.index];
            s->x = nx; s->y = ny; s->z = nz;
            s->yaw = ws_wrap_rad(s->yaw + dyaw);
            s->radius = ws_clampf(s->radius * su, 0.5f, 30.0f);
            break;
        }
        case ED_WC_RELIC: {
            EdWorldRelic *rl = &g_ws.relics[r.index];
            rl->pos[0] = nx; rl->pos[1] = ny; rl->pos[2] = nz;
            rl->yaw = ws_wrap_rad(rl->yaw + dyaw);
            rl->pos[3] = ws_clampf(rl->pos[3] * su, 0.2f, 8.0f);
            break;
        }
        case ED_WC_LIGHT: {
            EdWorldLight *lt = &g_ws.lights[r.index];
            lt->pos_r[0] = nx; lt->pos_r[1] = ny; lt->pos_r[2] = nz;
            lt->pos_r[3] = ws_clampf(lt->pos_r[3] * su, 0.5f, 80.0f);
            break;
        }
        case ED_WC_EMITTER: {
            EdWorldEmitter *em = &g_ws.emitters[r.index];
            em->pos_s[0] = nx; em->pos_s[1] = ny; em->pos_s[2] = nz;
            em->pos_s[3] = ws_clampf(em->pos_s[3] * su, 0.1f, 20.0f);
            float ex = em->dir[0], ez = em->dir[2];
            em->dir[0] = ex * cy + ez * sn;
            em->dir[2] = -ex * sn + ez * cy;
            break;
        }
        case ED_WC_SPAWNER: {
            EdSpawner *sp = &doc->spawners[r.index];
            sp->pos_r[0] = nx; sp->pos_r[1] = ny; sp->pos_r[2] = nz;
            sp->pos_r[3] = ws_clampf(sp->pos_r[3] * su, 1.0f, 60.0f);
            break;
        }
        case ED_WC_COUNT:
            break;
    }
}

static void ws_compute_spawn_pos(const EdWsCtx *ctx, float out_pos[4]) {
    if (ctx && ctx->gframe && ctx->vp_pt.w > 1.0f && ctx->vp_pt.h > 1.0f) {
        float cx = ctx->vp_pt.x + ctx->vp_pt.w * 0.5f;
        float cy = ctx->vp_pt.y + ctx->vp_pt.h * 0.5f;
        EdRay ray = ed_gizmo_ray_from_pt(ctx->gframe, cx, cy);
        float hit[4];
        if (ed_terrain_raycast(&g_ws.terrain, &ray, 140.0f, hit, NULL)) {
            memcpy(out_pos, hit, sizeof(hit));
            return;
        }
        float px = ws_clampf(ray.o[0] + ray.d[0] * 14.0f, -200.0f, 200.0f);
        float pz = ws_clampf(ray.o[2] + ray.d[2] * 14.0f, -200.0f, 200.0f);
        out_pos[0] = px;
        out_pos[1] = ed_terrain_sample_height(&g_ws.terrain, px, pz);
        out_pos[2] = pz;
        out_pos[3] = 1.0f;
        return;
    }
    out_pos[0] = 0.0f;
    out_pos[2] = -12.0f;
    out_pos[1] = ed_terrain_sample_height(&g_ws.terrain, 0.0f, -12.0f);
    out_pos[3] = 1.0f;
}

static void ws_spawn_item(EdWsCtx *ctx, EdWorldCat cat, uint32_t sub_kind) {
    if (!ctx || !ctx->doc) return;
    EdDocument *doc = ctx->doc;
    float p[4];
    ws_compute_spawn_pos(ctx, p);
    uint32_t mask = ws_cat_mask(cat);
    ws_drag_begin(doc, mask, "Spawn Item");

    uint32_t idx = 0u;
    uint64_t uid = 0ULL;
    bool ok = false;

    switch (cat) {
        case ED_WC_PROP:
            if (doc->prop_count < ED_MAX_PROPS) {
                idx = doc->prop_count++;
                uint32_t k = sub_kind < PROP_KIND_COUNT ? sub_kind : PROP_PINE;
                float pr = 1.0f, ph = 2.0f;
                ws_prop_dims(k, 1.0f, &pr, &ph);
                doc->props[idx] = (BowProp){
                    .x = p[0], .y = p[1], .z = p[2], .scale = 1.0f,
                    .yaw = 0.0f, .kind = k, .tint = 0.5f, .radius = pr * 0.65f
                };
                uid = ws_alloc_uid(doc);
                doc->prop_uids[idx] = uid;
                doc->prop_groups[idx] = 0ULL;
                ok = true;
            }
            break;
        case ED_WC_PLATFORM:
            if (doc->platform_count < BOW_MAX_PLATFORMS) {
                idx = doc->platform_count++;
                BowPlatform pl = {
                    .cx = p[0], .top_y = p[1] + 5.0f, .cz = p[2], .base_y = p[1] - 0.5f,
                    .hx = 3.2f, .hz = 3.2f, .deck_thick = 0.6f, .kind = sub_kind & 3u,
                    .launch_vy = 0.0f, .nudge_x = 0.0f, .nudge_z = 0.0f,
                    .flags = PLAT_FLAG_BLOCK_CREATURES
                };
                if (pl.kind == PLAT_TOWER) {
                    pl.top_y = p[1] + 6.5f; pl.hx = 3.5f; pl.hz = 3.5f;
                    pl.flags |= PLAT_FLAG_HAS_BRAZIERS;
                } else if (pl.kind == PLAT_STEP) {
                    pl.top_y = p[1] + 1.8f; pl.hx = 2.0f; pl.hz = 2.0f; pl.deck_thick = 0.45f;
                } else if (pl.kind == PLAT_BRIDGE) {
                    pl.top_y = p[1] + 6.0f; pl.hx = 8.0f; pl.hz = 1.8f; pl.deck_thick = 0.4f;
                    pl.flags = 0u;
                } else if (pl.kind == PLAT_JUMPPAD) {
                    pl.top_y = p[1] + 0.55f; pl.hx = 1.8f; pl.hz = 1.8f; pl.deck_thick = 0.35f;
                    pl.launch_vy = 16.5f; pl.nudge_z = -3.0f; pl.flags = 0u;
                }
                doc->platforms[idx] = pl;
                uid = ws_alloc_uid(doc);
                doc->platform_uids[idx] = uid;
                ok = true;
            }
            break;
        case ED_WC_SHRINE:
            if (doc->shrine_count < ED_MAX_SHRINES) {
                idx = doc->shrine_count++;
                doc->shrines[idx] = (BowEdShrine){
                    .x = p[0], .y = p[1], .z = p[2], .yaw = 0.0f,
                    .radius = 4.0f, .param0 = 1.0f, .kind = sub_kind & 3u, .flags = 0u
                };
                uid = ws_alloc_uid(doc);
                doc->shrine_uids[idx] = uid;
                ok = true;
            }
            break;
        case ED_WC_RELIC:
            if (g_ws.relic_count < ED_MAX_RELICS) {
                idx = g_ws.relic_count++;
                uid = ws_alloc_uid(doc);
                EdWorldRelic rl = {
                    .uid = uid, .pos = { p[0], p[1] + 1.1f, p[2], 1.0f },
                    .yaw = 0.0f, .kind = sub_kind & 3u, .lore_id = idx, .flags = 0u
                };
                snprintf(rl.name, sizeof(rl.name), "Relic %u", idx + 1u);
                g_ws.relics[idx] = rl;
                ok = true;
            }
            break;
        case ED_WC_LIGHT:
            if (g_ws.light_count < ED_MAX_WORLD_LIGHTS) {
                idx = g_ws.light_count++;
                uid = ws_alloc_uid(doc);
                EdWorldLight lt = {
                    .uid = uid, .pos_r = { p[0], p[1] + 2.4f, p[2], 12.0f },
                    .color_i = { 1.0f, 0.72f, 0.36f, 4.0f },
                    .kind = sub_kind & 3u, .flags = 1u
                };
                snprintf(lt.name, sizeof(lt.name), "Light %u", idx + 1u);
                g_ws.lights[idx] = lt;
                ok = true;
            }
            break;
        case ED_WC_EMITTER:
            if (g_ws.emitter_count < ED_MAX_WORLD_EMITTERS) {
                idx = g_ws.emitter_count++;
                uid = ws_alloc_uid(doc);
                EdWorldEmitter em = {
                    .uid = uid, .pos_s = { p[0], p[1] + 1.2f, p[2], 1.0f },
                    .dir = { 0.0f, 1.0f, 0.0f, 0.0f },
                    .fx_id = VFX_FX_ORRERY_EMBER, .interval_s = 1.5f,
                    .accum_s = 0.0f, .flags = 1u
                };
                snprintf(em.name, sizeof(em.name), "Emitter %u", idx + 1u);
                g_ws.emitters[idx] = em;
                ok = true;
            }
            break;
        case ED_WC_SPAWNER:
            if (doc->spawner_count < ED_MAX_SPAWNERS) {
                idx = doc->spawner_count++;
                uid = ws_alloc_uid(doc);
                doc->spawners[idx] = (EdSpawner){
                    .uid = uid, .pos_r = { p[0], p[1], p[2], 10.0f },
                    .arch_mask = 0x01u, .count = 12u, .interval_s = 8.0f, .flags = 1u
                };
                ok = true;
            }
            break;
        case ED_WC_COUNT:
            break;
    }

    if (ok) {
        g_ws.brush_active = false;
        ws_sel_set_single(cat, idx, uid, ctx->sel);
        if (ctx->gizmo && ctx->gizmo->tool == ED_TOOL_SELECT) {
            ctx->gizmo->tool = ED_TOOL_MOVE;
        }
        ws_drag_commit(doc, ctx->host, 0ULL);
        ed_ui_toast(ED_TOAST_OK, "Placed item at (%.0f, %.0f)", p[0], p[2]);
    } else {
        free(g_ws.drag_before); g_ws.drag_before = NULL; g_ws.drag_before_len = 0u;
        ed_ui_toast(ED_TOAST_WARN, "Pool capacity reached");
    }
}

static void ws_duplicate_selection(EdWsCtx *ctx, float off_x, float off_z, bool push_undo) {
    if (!ctx || !ctx->doc || g_ws.sel_count == 0u) return;
    EdDocument *doc = ctx->doc;
    uint32_t mask = ws_sel_mask();
    if (push_undo) ws_drag_begin(doc, mask, "Duplicate");

    EdWorldItemRef created[ED_MAX_WORLD_SEL];
    uint32_t c_cnt = 0u;
    for (uint32_t i = 0; i < g_ws.sel_count; ++i) {
        EdWorldItemRef r = g_ws.sel[i];
        uint32_t ni = 0u;
        uint64_t nu = 0ULL;
        bool ok = false;
        switch (r.cat) {
            case ED_WC_PROP:
                if (r.index < doc->prop_count && doc->prop_count < ED_MAX_PROPS) {
                    ni = doc->prop_count++;
                    doc->props[ni] = doc->props[r.index];
                    doc->props[ni].x += off_x; doc->props[ni].z += off_z;
                    nu = ws_alloc_uid(doc);
                    doc->prop_uids[ni] = nu;
                    doc->prop_groups[ni] = doc->prop_groups[r.index];
                    ok = true;
                }
                break;
            case ED_WC_PLATFORM:
                if (r.index < doc->platform_count && doc->platform_count < BOW_MAX_PLATFORMS) {
                    ni = doc->platform_count++;
                    doc->platforms[ni] = doc->platforms[r.index];
                    doc->platforms[ni].cx += off_x; doc->platforms[ni].cz += off_z;
                    nu = ws_alloc_uid(doc);
                    doc->platform_uids[ni] = nu;
                    ok = true;
                }
                break;
            case ED_WC_SHRINE:
                if (r.index < doc->shrine_count && doc->shrine_count < ED_MAX_SHRINES) {
                    ni = doc->shrine_count++;
                    doc->shrines[ni] = doc->shrines[r.index];
                    doc->shrines[ni].x += off_x; doc->shrines[ni].z += off_z;
                    nu = ws_alloc_uid(doc);
                    doc->shrine_uids[ni] = nu;
                    ok = true;
                }
                break;
            case ED_WC_RELIC:
                if (r.index < g_ws.relic_count && g_ws.relic_count < ED_MAX_RELICS) {
                    ni = g_ws.relic_count++;
                    g_ws.relics[ni] = g_ws.relics[r.index];
                    g_ws.relics[ni].pos[0] += off_x; g_ws.relics[ni].pos[2] += off_z;
                    nu = ws_alloc_uid(doc);
                    g_ws.relics[ni].uid = nu;
                    ok = true;
                }
                break;
            case ED_WC_LIGHT:
                if (r.index < g_ws.light_count && g_ws.light_count < ED_MAX_WORLD_LIGHTS) {
                    ni = g_ws.light_count++;
                    g_ws.lights[ni] = g_ws.lights[r.index];
                    g_ws.lights[ni].pos_r[0] += off_x; g_ws.lights[ni].pos_r[2] += off_z;
                    nu = ws_alloc_uid(doc);
                    g_ws.lights[ni].uid = nu;
                    ok = true;
                }
                break;
            case ED_WC_EMITTER:
                if (r.index < g_ws.emitter_count && g_ws.emitter_count < ED_MAX_WORLD_EMITTERS) {
                    ni = g_ws.emitter_count++;
                    g_ws.emitters[ni] = g_ws.emitters[r.index];
                    g_ws.emitters[ni].pos_s[0] += off_x; g_ws.emitters[ni].pos_s[2] += off_z;
                    nu = ws_alloc_uid(doc);
                    g_ws.emitters[ni].uid = nu;
                    ok = true;
                }
                break;
            case ED_WC_SPAWNER:
                if (r.index < doc->spawner_count && doc->spawner_count < ED_MAX_SPAWNERS) {
                    ni = doc->spawner_count++;
                    doc->spawners[ni] = doc->spawners[r.index];
                    doc->spawners[ni].pos_r[0] += off_x; doc->spawners[ni].pos_r[2] += off_z;
                    nu = ws_alloc_uid(doc);
                    doc->spawners[ni].uid = nu;
                    ok = true;
                }
                break;
            case ED_WC_COUNT:
                break;
        }
        if (ok && c_cnt < ED_MAX_WORLD_SEL) {
            created[c_cnt++] = (EdWorldItemRef){ .cat = r.cat, .index = ni, .uid = nu };
        }
    }
    if (c_cnt > 0u) {
        memcpy(g_ws.sel, created, sizeof(EdWorldItemRef) * c_cnt);
        g_ws.sel_count = c_cnt;
        ws_sel_mirror_to_core(ctx->sel);
    }
    if (push_undo) {
        ws_drag_commit(doc, ctx->host, 0ULL);
    } else {
        ws_sync_host(ctx->host, doc, mask, false);
    }
}

static void ws_delete_selection(EdWsCtx *ctx) {
    if (!ctx || !ctx->doc || g_ws.sel_count == 0u) return;
    EdDocument *doc = ctx->doc;
    uint32_t mask = ws_sel_mask();
    ws_drag_begin(doc, mask, "Delete");

    for (uint32_t s = 0; s < g_ws.sel_count; ++s) {
        EdWorldCat cat = g_ws.sel[s].cat;
        uint32_t idx = 0u;
        if (!ws_find_by_uid(doc, cat, g_ws.sel[s].uid, &idx)) continue;
        switch (cat) {
            case ED_WC_PROP: {
                uint32_t last = --doc->prop_count;
                doc->props[idx] = doc->props[last];
                doc->prop_uids[idx] = doc->prop_uids[last];
                doc->prop_groups[idx] = doc->prop_groups[last];
                break;
            }
            case ED_WC_PLATFORM: {
                uint32_t last = --doc->platform_count;
                doc->platforms[idx] = doc->platforms[last];
                doc->platform_uids[idx] = doc->platform_uids[last];
                break;
            }
            case ED_WC_SHRINE: {
                uint32_t last = --doc->shrine_count;
                doc->shrines[idx] = doc->shrines[last];
                doc->shrine_uids[idx] = doc->shrine_uids[last];
                break;
            }
            case ED_WC_RELIC:
                g_ws.relics[idx] = g_ws.relics[--g_ws.relic_count];
                break;
            case ED_WC_LIGHT:
                g_ws.lights[idx] = g_ws.lights[--g_ws.light_count];
                break;
            case ED_WC_EMITTER:
                g_ws.emitters[idx] = g_ws.emitters[--g_ws.emitter_count];
                break;
            case ED_WC_SPAWNER:
                doc->spawners[idx] = doc->spawners[--doc->spawner_count];
                break;
            case ED_WC_COUNT:
                break;
        }
    }
    ws_sel_clear(ctx->sel);
    ws_drag_commit(doc, ctx->host, 0ULL);
}

static void ws_snap_selection_to_ground(EdWsCtx *ctx) {
    if (!ctx || !ctx->doc || g_ws.sel_count == 0u) return;
    EdDocument *doc = ctx->doc;
    uint32_t mask = ws_sel_mask();
    ws_drag_begin(doc, mask, "Snap to Ground");
    for (uint32_t i = 0; i < g_ws.sel_count; ++i) {
        EdWorldItemRef r = g_ws.sel[i];
        switch (r.cat) {
            case ED_WC_PROP: {
                BowProp *p = &doc->props[r.index];
                p->y = ed_terrain_sample_height(&g_ws.terrain, p->x, p->z);
                break;
            }
            case ED_WC_PLATFORM: {
                BowPlatform *p = &doc->platforms[r.index];
                float h = fmaxf(p->top_y - p->base_y, 0.5f);
                float gy = ed_terrain_sample_height(&g_ws.terrain, p->cx, p->cz);
                p->base_y = gy - 0.4f;
                p->top_y = p->base_y + h;
                break;
            }
            case ED_WC_SHRINE: {
                BowEdShrine *s = &doc->shrines[r.index];
                s->y = ed_terrain_sample_height(&g_ws.terrain, s->x, s->z);
                break;
            }
            case ED_WC_RELIC: {
                EdWorldRelic *rl = &g_ws.relics[r.index];
                rl->pos[1] = ed_terrain_sample_height(&g_ws.terrain, rl->pos[0], rl->pos[2]) + 1.0f;
                break;
            }
            case ED_WC_LIGHT: {
                EdWorldLight *lt = &g_ws.lights[r.index];
                lt->pos_r[1] = ed_terrain_sample_height(&g_ws.terrain, lt->pos_r[0], lt->pos_r[2]) + 2.0f;
                break;
            }
            case ED_WC_EMITTER: {
                EdWorldEmitter *em = &g_ws.emitters[r.index];
                em->pos_s[1] = ed_terrain_sample_height(&g_ws.terrain, em->pos_s[0], em->pos_s[2]) + 0.5f;
                break;
            }
            case ED_WC_SPAWNER: {
                EdSpawner *sp = &doc->spawners[r.index];
                sp->pos_r[1] = ed_terrain_sample_height(&g_ws.terrain, sp->pos_r[0], sp->pos_r[2]);
                break;
            }
            case ED_WC_COUNT:
                break;
        }
    }
    ws_drag_commit(doc, ctx->host, 0ULL);
}

static void ws_focus_selection(EdWsCtx *ctx) {
    if (!ctx || !ctx->cam || !ctx->doc || g_ws.sel_count == 0u) return;
    float umin[4] = { 1e9f, 1e9f, 1e9f, 1.0f };
    float umax[4] = { -1e9f, -1e9f, -1e9f, 1.0f };
    bool any = false;
    for (uint32_t i = 0; i < g_ws.sel_count; ++i) {
        float bmin[4], bmax[4];
        if (!ws_item_pose(ctx->doc, g_ws.sel[i], NULL, NULL, bmin, bmax)) continue;
        for (int a = 0; a < 3; ++a) {
            if (bmin[a] < umin[a]) umin[a] = bmin[a];
            if (bmax[a] > umax[a]) umax[a] = bmax[a];
        }
        any = true;
    }
    if (any) ed_gizmo_cam_focus_aabb(ctx->cam, umin, umax);
}

static void ws_group_selected_props(EdWsCtx *ctx) {
    if (!ctx || !ctx->doc || ctx->doc->group_count >= ED_MAX_GROUPS) return;
    EdDocument *doc = ctx->doc;
    uint32_t pcnt = 0u;
    for (uint32_t i = 0; i < g_ws.sel_count; ++i) {
        if (g_ws.sel[i].cat == ED_WC_PROP) pcnt++;
    }
    if (pcnt == 0u) return;
    ws_drag_begin(doc, ED_WM_PROPS | ED_WM_GROUPS, "Group Props");
    uint32_t gi = doc->group_count++;
    uint64_t guid = ws_alloc_uid(doc);
    EdGroup g = { .uid = guid, .parent_uid = 0ULL, .depth = 1u };
    snprintf(g.name, sizeof(g.name), "Group %u", gi + 1u);
    doc->groups[gi] = g;
    for (uint32_t i = 0; i < g_ws.sel_count; ++i) {
        if (g_ws.sel[i].cat == ED_WC_PROP && g_ws.sel[i].index < doc->prop_count) {
            doc->prop_groups[g_ws.sel[i].index] = guid;
        }
    }
    ws_drag_commit(doc, ctx->host, 0ULL);
    ed_ui_toast(ED_TOAST_INFO, "Grouped %u props", pcnt);
}

/* -------------------------------------------------------------------------- */
/* 6. 3D Raycast Picking & Debug Proxies                                      */
/* -------------------------------------------------------------------------- */

static bool ws_pick_scene(const EdDocument *doc, const EdRay *ray, EdWorldItemRef *out_hit) {
    if (!doc || !ray) return false;
    float best_t = 480.0f;
    bool found = false;
    EdWorldItemRef best = {0};

    /* Platforms (deck + column AABB) */
    for (uint32_t i = 0; i < doc->platform_count; ++i) {
        const BowPlatform *p = &doc->platforms[i];
        float bmin[4] = { p->cx - p->hx, fminf(p->base_y, p->top_y - p->deck_thick), p->cz - p->hz, 1.0f };
        float bmax[4] = { p->cx + p->hx, p->top_y + 0.15f, p->cz + p->hz, 1.0f };
        float t = 0.0f;
        if (ed_gizmo_ray_aabb(ray, bmin, bmax, &t) && t >= 0.0f && t < best_t) {
            best_t = t; found = true;
            best = (EdWorldItemRef){ .cat = ED_WC_PLATFORM, .index = i, .uid = doc->platform_uids[i] };
        }
    }

    /* Props (capsule or AABB for Arch) */
    for (uint32_t i = 0; i < doc->prop_count; ++i) {
        const BowProp *p = &doc->props[i];
        float pr = 1.0f, ph = 2.0f;
        ws_prop_dims(p->kind, p->scale, &pr, &ph);
        float t = 0.0f;
        bool hit = false;
        if (p->kind == PROP_ARCH) {
            float bmin[4] = { p->x - pr, p->y, p->z - 1.6f * p->scale, 1.0f };
            float bmax[4] = { p->x + pr, p->y + ph, p->z + 1.6f * p->scale, 1.0f };
            hit = ed_gizmo_ray_aabb(ray, bmin, bmax, &t);
        } else {
            float a[4] = { p->x, p->y + fminf(pr * 0.5f, ph * 0.25f), p->z, 1.0f };
            float b[4] = { p->x, p->y + fmaxf(ph - pr * 0.5f, ph * 0.5f), p->z, 1.0f };
            hit = ed_gizmo_ray_capsule(ray, a, b, pr * 0.85f, &t);
        }
        if (hit && t >= 0.0f && t < best_t) {
            best_t = t; found = true;
            best = (EdWorldItemRef){ .cat = ED_WC_PROP, .index = i, .uid = doc->prop_uids[i] };
        }
    }

    /* Shrines */
    for (uint32_t i = 0; i < doc->shrine_count; ++i) {
        const BowEdShrine *s = &doc->shrines[i];
        float a[4] = { s->x, s->y + 0.6f, s->z, 1.0f };
        float b[4] = { s->x, s->y + 3.2f, s->z, 1.0f };
        float t = 0.0f;
        if (ed_gizmo_ray_capsule(ray, a, b, 1.2f, &t) && t >= 0.0f && t < best_t) {
            best_t = t; found = true;
            best = (EdWorldItemRef){ .cat = ED_WC_SHRINE, .index = i, .uid = doc->shrine_uids[i] };
        }
    }

    /* Relics */
    for (uint32_t i = 0; i < g_ws.relic_count; ++i) {
        float t = 0.0f;
        float rad = fmaxf(0.75f * g_ws.relics[i].pos[3], 0.55f);
        if (ed_gizmo_ray_sphere(ray, g_ws.relics[i].pos, rad, &t) && t >= 0.0f && t < best_t) {
            best_t = t; found = true;
            best = (EdWorldItemRef){ .cat = ED_WC_RELIC, .index = i, .uid = g_ws.relics[i].uid };
        }
    }

    /* Lights */
    for (uint32_t i = 0; i < g_ws.light_count; ++i) {
        float t = 0.0f;
        if (ed_gizmo_ray_sphere(ray, g_ws.lights[i].pos_r, 0.85f, &t) && t >= 0.0f && t < best_t) {
            best_t = t; found = true;
            best = (EdWorldItemRef){ .cat = ED_WC_LIGHT, .index = i, .uid = g_ws.lights[i].uid };
        }
    }

    /* VFX Emitters */
    for (uint32_t i = 0; i < g_ws.emitter_count; ++i) {
        float t = 0.0f;
        if (ed_gizmo_ray_sphere(ray, g_ws.emitters[i].pos_s, 0.85f, &t) && t >= 0.0f && t < best_t) {
            best_t = t; found = true;
            best = (EdWorldItemRef){ .cat = ED_WC_EMITTER, .index = i, .uid = g_ws.emitters[i].uid };
        }
    }

    /* Spawners */
    for (uint32_t i = 0; i < doc->spawner_count; ++i) {
        float c[4] = { doc->spawners[i].pos_r[0], doc->spawners[i].pos_r[1] + 1.0f,
                       doc->spawners[i].pos_r[2], 1.0f };
        float t = 0.0f;
        if (ed_gizmo_ray_sphere(ray, c, 1.3f, &t) && t >= 0.0f && t < best_t) {
            best_t = t; found = true;
            best = (EdWorldItemRef){ .cat = ED_WC_SPAWNER, .index = i, .uid = doc->spawners[i].uid };
        }
    }

    if (found && out_hit) *out_hit = best;
    return found;
}

static void ws_draw_3d_overlays(const EdDocument *doc) {
    if (!doc) return;
    const float up[4] = { 0.0f, 1.0f, 0.0f, 0.0f };

    for (uint32_t i = 0; i < doc->shrine_count; ++i) {
        const BowEdShrine *s = &doc->shrines[i];
        float c[4] = { s->x, s->y + 0.15f, s->z, 1.0f };
        ed_gizmo_ring(c, up, fmaxf(s->radius, 0.5f), 0xAAF0B24Cu, 1.5f, true);
    }
    for (uint32_t i = 0; i < g_ws.relic_count; ++i) {
        const EdWorldRelic *rl = &g_ws.relics[i];
        ed_gizmo_sphere(rl->pos, 0.45f * fmaxf(rl->pos[3], 0.3f), 0xFF22D3EEu, true);
    }
    for (uint32_t i = 0; i < g_ws.light_count; ++i) {
        const EdWorldLight *lt = &g_ws.lights[i];
        uint32_t cr = (uint32_t)(ws_clampf(lt->color_i[0], 0.0f, 1.0f) * 255.0f);
        uint32_t cg = (uint32_t)(ws_clampf(lt->color_i[1], 0.0f, 1.0f) * 255.0f);
        uint32_t cb = (uint32_t)(ws_clampf(lt->color_i[2], 0.0f, 1.0f) * 255.0f);
        uint32_t col = 0xFF000000u | (cr << 16u) | (cg << 8u) | cb;
        ed_gizmo_sphere(lt->pos_r, 0.40f, col, true);
        if (ws_sel_find(ED_WC_LIGHT, lt->uid) >= 0) {
            ed_gizmo_ring(lt->pos_r, up, lt->pos_r[3], ed_col_with_alpha(col, 0.45f), 1.25f, true);
        }
    }
    for (uint32_t i = 0; i < g_ws.emitter_count; ++i) {
        const EdWorldEmitter *em = &g_ws.emitters[i];
        float tip[4] = {
            em->pos_s[0] + em->dir[0] * 1.4f,
            em->pos_s[1] + em->dir[1] * 1.4f,
            em->pos_s[2] + em->dir[2] * 1.4f, 1.0f
        };
        ed_gizmo_cone(em->pos_s, tip, 0.35f, 0xFFA78BFAu, true);
    }
    for (uint32_t i = 0; i < doc->spawner_count; ++i) {
        const EdSpawner *sp = &doc->spawners[i];
        float c[4] = { sp->pos_r[0], sp->pos_r[1] + 0.2f, sp->pos_r[2], 1.0f };
        ed_gizmo_ring(c, up, fmaxf(sp->pos_r[3], 1.0f), 0x99F87171u, 1.5f, true);
    }

    /* Selection highlights */
    for (uint32_t i = 0; i < g_ws.sel_count; ++i) {
        float bmin[4], bmax[4];
        if (!ws_item_pose(doc, g_ws.sel[i], NULL, NULL, bmin, bmax)) continue;
        uint32_t col = (i == 0u) ? ED_COL_GOLD : ED_COL_ACCENT;
        ed_gizmo_aabb(bmin, bmax, col, true);
    }
}

/* -------------------------------------------------------------------------- */
/* 7. UI Panels: Outliner, Floating Bars, Brush & Property Inspector          */
/* -------------------------------------------------------------------------- */

static void ws_rebuild_outliner_rows(const EdDocument *doc) {
    g_ws.row_count = 0u;
    if (!doc) return;
    char lbl[64];
    char uid_s[24];
    const char *badge = NULL;

    for (uint32_t c = 0; c < ED_WC_COUNT; ++c) {
        if (g_ws.filter_cat >= 0 && g_ws.filter_cat != (int)c) continue;
        uint32_t n = 0u;
        switch ((EdWorldCat)c) {
            case ED_WC_PROP:     n = doc->prop_count;     break;
            case ED_WC_PLATFORM: n = doc->platform_count; break;
            case ED_WC_SHRINE:   n = doc->shrine_count;   break;
            case ED_WC_RELIC:    n = g_ws.relic_count;    break;
            case ED_WC_LIGHT:    n = g_ws.light_count;    break;
            case ED_WC_EMITTER:  n = g_ws.emitter_count;  break;
            case ED_WC_SPAWNER:  n = doc->spawner_count;  break;
            case ED_WC_COUNT:    n = 0u;                  break;
        }
        for (uint32_t i = 0; i < n && g_ws.row_count < ED_MAX_OUTLINER_ROWS; ++i) {
            EdWorldItemRef r = {
                .cat = (EdWorldCat)c, .index = i, .uid = ws_item_uid(doc, (EdWorldCat)c, i)
            };
            if (g_ws.search[0]) {
                ws_item_label(doc, r, lbl, sizeof(lbl), &badge);
                snprintf(uid_s, sizeof(uid_s), "%llx", (unsigned long long)r.uid);
                if (!ws_icontains(lbl, g_ws.search) &&
                    !ws_icontains(badge, g_ws.search) &&
                    !ws_icontains(uid_s, g_ws.search)) {
                    continue;
                }
            }
            g_ws.rows[g_ws.row_count++] = r;
        }
    }
}

static float ws_prefab_terrain_fn(void *user, float x, float z) {
    (void)user;
    return ed_terrain_sample_height(&g_ws.terrain, x, z);
}

static bool ws_on_prefab_stamp(void *user,
                               const EdPrefab *pf,
                               const BowProp *props, uint32_t prop_count,
                               const BowPlatform *plats, uint32_t plat_count) {
    EdWsCtx *ctx = (EdWsCtx *)user;
    if (!ctx || !ctx->doc) return false;
    EdDocument *doc = ctx->doc;
    uint32_t mask = 0u;
    if (prop_count > 0u) mask |= ED_WM_PROPS;
    if (plat_count > 0u) mask |= ED_WM_PLATFORMS;
    if (mask == 0u) return false;

    ws_drag_begin(doc, mask, "Stamp Prefab");
    uint32_t added_p = 0u, added_pl = 0u;
    ws_sel_clear(ctx->sel);

    for (uint32_t i = 0u; i < prop_count && doc->prop_count < ED_MAX_PROPS; ++i) {
        uint32_t idx = doc->prop_count++;
        doc->props[idx] = props[i];
        uint64_t uid = ws_alloc_uid(doc);
        doc->prop_uids[idx] = uid;
        doc->prop_groups[idx] = 0ULL;
        if (g_ws.sel_count < ED_MAX_WORLD_SEL) {
            g_ws.sel[g_ws.sel_count++] = (EdWorldItemRef){ ED_WC_PROP, 0u, 0u, 0u, idx, uid };
        }
        added_p++;
    }
    for (uint32_t i = 0u; i < plat_count && doc->platform_count < BOW_MAX_PLATFORMS; ++i) {
        uint32_t idx = doc->platform_count++;
        doc->platforms[idx] = plats[i];
        uint64_t uid = ws_alloc_uid(doc);
        doc->platform_uids[idx] = uid;
        if (g_ws.sel_count < ED_MAX_WORLD_SEL) {
            g_ws.sel[g_ws.sel_count++] = (EdWorldItemRef){ ED_WC_PLATFORM, 0u, 0u, 0u, idx, uid };
        }
        added_pl++;
    }

    if (added_p == 0u && added_pl == 0u) {
        ws_drag_cancel(doc, ctx->host, ctx->sel);
        ed_ui_toast(ED_TOAST_WARN, "World capacity full");
        return false;
    }
    ws_sel_mirror_to_core(ctx->sel);
    ws_drag_commit(doc, ctx->host, 0ULL);
    ed_ui_toast(ED_TOAST_OK, "Stamped %s (%uP/%uPl)",
                (pf && pf->name[0]) ? pf->name : "prefab", added_p, added_pl);
    return true;
}

static void ws_ensure_prefabs(const EdHostBridge *host) {
    if (!g_prefabs_inited) {
        char raw_dir[512], dir[1024];
        if (host && host->assets_dir && host->assets_dir[0]) {
            snprintf(raw_dir, sizeof(raw_dir), "%s/prefabs", host->assets_dir);
        } else {
            snprintf(raw_dir, sizeof(raw_dir), "assets/prefabs");
        }
        ed_core_resolve_write_path(raw_dir, dir, sizeof(dir));
        if (ed_core_in_app_bundle()) {
            @autoreleasepool {
                NSFileManager *fm = [NSFileManager defaultManager];
                NSString *src = [NSString stringWithUTF8String:raw_dir];
                NSString *dst = [NSString stringWithUTF8String:dir];
                if (dst.length) {
                    [fm createDirectoryAtPath:dst withIntermediateDirectories:YES attributes:nil error:nil];
                    if (src.length && ![src isEqualToString:dst]) {
                        NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:src error:nil];
                        for (NSString *it in items) {
                            if (![it hasSuffix:@".json"]) continue;
                            NSString *dp = [dst stringByAppendingPathComponent:it];
                            if (![fm fileExistsAtPath:dp]) {
                                [fm copyItemAtPath:[src stringByAppendingPathComponent:it] toPath:dp error:nil];
                            }
                        }
                    }
                }
            }
        }
        ed_prefabs_init(&g_prefabs, dir);
        g_prefabs_inited = true;
        g_prefabs_scanned = false;
    }
    if (!g_prefabs_scanned) {
        (void)ed_prefabs_scan(&g_prefabs);
        g_prefabs_scanned = true;
    }
}

static void ws_draw_prefabs_tab(EdWsCtx *ctx) {
    ws_ensure_prefabs(ctx->host);
    float sp[4];
    ws_compute_spawn_pos(ctx, sp);

    BowProp sel_props[ED_PREFAB_MAX_PROPS];
    BowPlatform sel_plats[ED_PREFAB_MAX_PLATS];
    uint32_t n_sp = 0u, n_spl = 0u;
    if (ctx->doc) {
        for (uint32_t i = 0u; i < g_ws.sel_count; ++i) {
            EdWorldItemRef r = g_ws.sel[i];
            if (r.cat == ED_WC_PROP && r.index < ctx->doc->prop_count && n_sp < ED_PREFAB_MAX_PROPS) {
                sel_props[n_sp++] = ctx->doc->props[r.index];
            } else if (r.cat == ED_WC_PLATFORM && r.index < ctx->doc->platform_count && n_spl < ED_PREFAB_MAX_PLATS) {
                sel_plats[n_spl++] = ctx->doc->platforms[r.index];
            }
        }
    }

    EdPrefabPanelCtx pctx;
    memset(&pctx, 0, sizeof(pctx));
    pctx.user           = ctx;
    pctx.stamp_x        = sp[0];
    pctx.stamp_y        = sp[1];
    pctx.stamp_z        = sp[2];
    pctx.use_stamp_y    = false;
    pctx.terrain_fn     = ws_prefab_terrain_fn;
    pctx.terrain_user   = NULL;
    pctx.sel_props      = n_sp ? sel_props : NULL;
    pctx.sel_prop_count = n_sp;
    pctx.sel_plats      = n_spl ? sel_plats : NULL;
    pctx.sel_plat_count = n_spl;
    pctx.on_stamp       = ws_on_prefab_stamp;
    (void)ed_prefabs_draw_panel(&g_prefabs, &pctx);
}

static bool ws_name_has_ci(const char *hay, const char *needle) {
    if (!hay || !needle) return false;
    size_t nl = strlen(needle);
    if (nl == 0u) return true;
    for (const char *p = hay; *p; ++p) {
        size_t i = 0u;
        while (i < nl && p[i] && tolower((unsigned char)p[i]) == tolower((unsigned char)needle[i])) ++i;
        if (i == nl) return true;
    }
    return false;
}

static void ws_asset_on_spawn(void *user, const EdAssetEntry *entry) {
    EdWsCtx *ctx = (EdWsCtx *)user;
    if (!ctx || !entry) return;
    if (entry->type == ED_ASSET_TYPE_PREFAB) {
        EdPrefab pf;
        char err[128] = { 0 };
        if (!ed_prefabs_load_file(entry->abs_path, &pf, err, sizeof(err))) {
            ed_ui_toast(ED_TOAST_ERR, "Prefab load failed: %s", err[0] ? err : entry->name);
            return;
        }
        float sp[4];
        ws_compute_spawn_pos(ctx, sp);
        EdPrefabStampOpts opts;
        ed_prefabs_default_opts(&opts, sp[0], sp[2]);
        opts.terrain_fn = ws_prefab_terrain_fn;
        BowProp props[ED_PREFAB_MAX_PROPS];
        BowPlatform plats[ED_PREFAB_MAX_PLATS];
        EdPrefabStampResult res;
        memset(&res, 0, sizeof(res));
        ed_prefabs_eval_stamp(&pf, &opts, props, ED_PREFAB_MAX_PROPS,
                              plats, ED_PREFAB_MAX_PLATS, &res);
        (void)ws_on_prefab_stamp(ctx, &pf, props, res.props_added, plats, res.plats_added);
        return;
    }
    if (entry->cat == ED_ASSET_CAT_CREATURES && entry->arch >= 0 && entry->arch < (int8_t)ED_MAX_ARCHES) {
        if (ctx->host && ctx->host->world_handle != 0ULL) {
            float sp[4];
            ws_compute_spawn_pos(ctx, sp);
            HordeTrs32 trs = { sp[0], sp[1], sp[2], 1.0f, 0.0f, 0.0f, 0.0f, 1.0f };
            HordeEntityId nil_id = { HORDE_SLOT_NIL, 0u };
            HordeEntityId out_id = { HORDE_SLOT_NIL, 0u };
            if (bow_ed_entity_spawn(ctx->host->world_handle, (uint32_t)entry->arch, 3u,
                                    nil_id, &trs, &out_id)) {
                ed_ui_toast(ED_TOAST_OK, "Spawned %s", entry->name);
                return;
            }
        }
        ed_ui_toast(ED_TOAST_WARN, "No active world to spawn %s", entry->name);
        return;
    }
    if (entry->type == ED_ASSET_TYPE_PJSON &&
        (ws_name_has_ci(entry->rel_path, "props_ruins") ||
         ws_name_has_ci(entry->abs_path, "props_ruins"))) {
        if (ctx->host && ctx->host->spawn_ruin) {
            float sp[4];
            ws_compute_spawn_pos(ctx, sp);
            ctx->host->spawn_ruin(ctx->host->user, entry->name,
                                  sp[0], sp[1], sp[2], 0.0f, 1.0f);
            ed_ui_toast(ED_TOAST_OK, "Spawned ruin %s", entry->name);
            return;
        }
    }
    uint32_t kind = PROP_STONE;
    if (ws_name_has_ci(entry->name, "pine"))        kind = PROP_PINE;
    else if (ws_name_has_ci(entry->name, "birch") ||
             ws_name_has_ci(entry->name, "autumn")) kind = PROP_AUTUMN;
    else if (ws_name_has_ci(entry->name, "boulder") ||
             ws_name_has_ci(entry->name, "rock"))   kind = PROP_BOULDER;
    else if (ws_name_has_ci(entry->name, "arch"))   kind = PROP_ARCH;
    else if (ws_name_has_ci(entry->name, "target")) kind = PROP_TARGET;
    ws_spawn_item(ctx, ED_WC_PROP, kind);
}

static void ws_asset_on_playground(void *user, const EdAssetEntry *entry) {
    (void)user;
    if (entry && entry->arch >= 0 && entry->arch < (int8_t)ED_MAX_ARCHES) {
        ed_ws_lab_select_arch((uint32_t)entry->arch);
    }
    ed_core_set_workspace(ED_WS_PLAYGROUND);
}

static void ws_asset_on_animate(void *user, const EdAssetEntry *entry) {
    EdWsCtx *ctx = (EdWsCtx *)user;
    if (entry && entry->arch >= 0 && entry->arch < (int8_t)ED_MAX_ARCHES) {
        (void)ed_ws_anim_open_arch(ctx ? ctx->host : NULL, (uint32_t)entry->arch);
    }
    ed_core_set_workspace(ED_WS_ANIMATE);
}

static void ws_asset_on_load_level(void *user, const EdAssetEntry *entry) {
    EdWsCtx *ctx = (EdWsCtx *)user;
    if (!ctx || !ctx->doc) return;
    const char *fname = (entry && entry->name[0]) ? entry->name : "valley.json";
    if (ed_ws_world_load_file(ctx->host, ctx->doc, fname)) {
        ws_sync_host(ctx->host, ctx->doc, ED_WM_ALL_ITEMS | ED_WM_MOOD, true);
    } else {
        ed_ui_toast(ED_TOAST_ERR, "Failed to load %s", fname);
    }
}

static void ws_asset_on_imported(void *user, const char *src_glb_path, const char *out_path,
                                 EdAssetImportMode mode, uint8_t arch) {
    (void)user; (void)src_glb_path; (void)mode; (void)arch;
    ed_ui_toast(ED_TOAST_OK, "Imported %s", out_path ? out_path : "GLB");
}

static void ws_draw_assets_tab(EdWsCtx *ctx) {
    if (!g_assets_inited) {
        const char *root = (ctx->host && ctx->host->root_dir && ctx->host->root_dir[0])
            ? ctx->host->root_dir : ".";
        ed_assets_init(&g_assets, root);
        g_assets_inited = true;
        g_assets_scanned = false;
    }
    if (!g_assets_scanned) {
        (void)ed_assets_scan(&g_assets);
        g_assets_scanned = true;
    }
    EdAssetCallbacks cb = {
        .user               = ctx,
        .on_spawn_world     = ws_asset_on_spawn,
        .on_open_playground = ws_asset_on_playground,
        .on_open_animate    = ws_asset_on_animate,
        .on_load_level      = ws_asset_on_load_level,
        .on_imported        = ws_asset_on_imported,
        .on_reveal          = NULL, /* ed_assets already calls ed_assets_reveal_in_finder */
    };
    (void)ed_assets_draw_panel(&g_assets, &cb);
}

static void ws_draw_left_dock(EdWsCtx *ctx) {
    if (ctx->left_pt.w < 120.0f || ctx->left_pt.h < 80.0f) return;
    const char *title = (g_ws.left_tab == 1) ? "Prefabs"
                      : (g_ws.left_tab == 2) ? "Assets"
                      : (g_ws.left_tab == 3) ? "Tactical Map" : "World Outliner";
    bool scroll_left = (g_ws.left_tab == 1 || g_ws.left_tab == 2);
    if (!ed_ui_panel_begin(title, ctx->left_pt, scroll_left)) return;

    static const char *const kLeftTabs[4] = { "Outliner", "Prefabs", "Assets", "Map" };
    g_ws.left_tab = ed_ui_tabs("ws_w_ltab", kLeftTabs, 4, g_ws.left_tab);
    ed_ui_spacing(4.0f);

    if (g_ws.left_tab == 1) {
        ws_draw_prefabs_tab(ctx);
        ed_ui_panel_end();
        return;
    }
    if (g_ws.left_tab == 2) {
        ws_draw_assets_tab(ctx);
        ed_ui_panel_end();
        return;
    }
    if (g_ws.left_tab == 3) {
        EdTacticalMap *tm = ed_core_tactical_map();
        if (tm) {
            EdTMapScene sc;
            ed_core_fill_tmap_scene(&sc);
            EdTMapClickKind prev_mode = tm->click_mode;
            tm->click_mode = ED_TMAP_CLICK_FOCUS;
            EdRect avail = ed_ui_avail_rect();
            if (avail.w > 40.0f && avail.h > 40.0f) {
                (void)ed_tactical_map_draw_embedded(tm, &sc, avail, true);
            }
            tm->click_mode = prev_mode;
        }
        ed_ui_panel_end();
        return;
    }

    /* Scene vs Terrain Brush switch */
    static const char *const kModeTabs[2] = { "Scene", "Brush (B)" };
    int mt = ed_ui_tabs("ws_w_mode", kModeTabs, 2, g_ws.brush_active ? 1 : 0);
    if ((mt == 1) != g_ws.brush_active) {
        if (g_ws.terrain.stroke_active) {
            ed_terrain_stroke_end(&g_ws.terrain, ctx->doc, ctx->host);
        }
        g_ws.brush_active = (mt == 1);
    }

    if (g_ws.brush_active) {
        ed_ui_spacing(4.0f);
        static const char *const kBrushTabs[3] = { "Sculpt", "Paint", "Scatter" };
        int bt = ed_ui_tabs("ws_w_btool_l", kBrushTabs, 3, (int)g_ws.terrain.params.tool);
        if (bt >= 0 && bt <= 2) g_ws.terrain.params.tool = (EdBrushTool)bt;
    }

    ed_ui_spacing(4.0f);
    (void)ed_ui_search_box("ws_w_search", g_ws.search, sizeof(g_ws.search), "Search scene...");
    ed_ui_spacing(4.0f);

    /* Category filter chips (2 rows x 4) */
    static const float kW4[4] = { 1.0f, 1.0f, 1.0f, 1.0f };
    ed_ui_row_begin(4, kW4);
    if (ed_ui_chip("All",   g_ws.filter_cat == -1))             g_ws.filter_cat = -1;
    if (ed_ui_chip("Props", g_ws.filter_cat == ED_WC_PROP))     g_ws.filter_cat = ED_WC_PROP;
    if (ed_ui_chip("Plats", g_ws.filter_cat == ED_WC_PLATFORM)) g_ws.filter_cat = ED_WC_PLATFORM;
    if (ed_ui_chip("Shrn",  g_ws.filter_cat == ED_WC_SHRINE))   g_ws.filter_cat = ED_WC_SHRINE;
    ed_ui_row_end();

    ed_ui_row_begin(4, kW4);
    if (ed_ui_chip("Relic", g_ws.filter_cat == ED_WC_RELIC))   g_ws.filter_cat = ED_WC_RELIC;
    if (ed_ui_chip("Light", g_ws.filter_cat == ED_WC_LIGHT))   g_ws.filter_cat = ED_WC_LIGHT;
    if (ed_ui_chip("VFX",   g_ws.filter_cat == ED_WC_EMITTER)) g_ws.filter_cat = ED_WC_EMITTER;
    if (ed_ui_chip("Spawn", g_ws.filter_cat == ED_WC_SPAWNER)) g_ws.filter_cat = ED_WC_SPAWNER;
    ed_ui_row_end();

    ws_rebuild_outliner_rows(ctx->doc);
    ed_ui_spacing(2.0f);
    ed_ui_label_fmt(ED_FONT_UI_SM, ED_COL_TEXT_SECONDARY,
                    "%u items  |  %u selected", g_ws.row_count, g_ws.sel_count);
    ed_ui_separator();

    EdRect avail = ed_ui_avail_rect();
    float list_h = fmaxf(avail.h - 4.0f, 60.0f);
    EdListRange lr = ed_ui_list_begin("ws_w_outliner", (int)g_ws.row_count, ED_UI_ROW_H, list_h);
    const bool multi = ctx->in && ((ctx->in->mods & (ED_MOD_SHIFT | ED_MOD_CMD)) != 0u);
    char lbl[64];
    for (int32_t i = lr.first; i < lr.last && i < (int32_t)g_ws.row_count; ++i) {
        if (i < 0) continue;
        EdWorldItemRef r = g_ws.rows[i];
        const char *badge = NULL;
        ws_item_label(ctx->doc, r, lbl, sizeof(lbl), &badge);
        bool was_sel = (ws_sel_find(r.cat, r.uid) >= 0);
        bool sel = was_sel;
        uint64_t nid = r.uid ? r.uid : (((uint64_t)r.cat << 32u) | (uint64_t)(r.index + 1u));
        (void)ed_ui_tree_node(nid, 0, lbl, badge, true, &sel);
        if (sel != was_sel) {
            if (multi) {
                ws_sel_toggle(r.cat, r.index, r.uid, ctx->sel);
            } else {
                ws_sel_set_single(r.cat, r.index, r.uid, ctx->sel);
            }
        }
    }
    ed_ui_list_end();
    ed_ui_panel_end();
}

static void ws_draw_swatch_grid(EdBrushParams *bp) {
    /* 6 PBR swatches in a crisp 2x3 grid with inline color preview bars. */
    for (uint32_t row = 0; row < 2u; ++row) {
        EdRect rr = ed_ui_next_rect(28.0f);
        float gap = 4.0f;
        float cw = (rr.w - gap * 2.0f) / 3.0f;
        if (cw < 24.0f) continue;
        for (uint32_t col = 0; col < 3u; ++col) {
            uint32_t si = row * 3u + col;
            const EdSplatSwatchInfo *info = ed_terrain_swatch_info((EdSplatSwatch)si);
            EdRect cr = { rr.x + (float)col * (cw + gap), rr.y, cw, rr.h };
            bool active = (bp->tool == ED_BRUSH_PAINT && (uint32_t)bp->swatch == si);
            ed_ui_push_id_u64(0x535700ULL + si);
            if (ed_ui_button_at(cr, info->short_name, active ? ED_BTN_PRIMARY : ED_BTN_DEFAULT)) {
                bp->swatch = (EdSplatSwatch)si;
                bp->tool = ED_BRUSH_PAINT;
                bp->erase_mode = false;
            }
            /* Small color pill inside left edge of swatch button */
            EdRect sw_r = { cr.x + 4.0f, cr.y + 6.0f, 8.0f, cr.h - 12.0f };
            ed_ui_draw_rect(sw_r, 2.0f, info->color_argb,
                            active ? ED_COL_TEXT_PRIMARY : ED_COL_BORDER, 1.0f);
            ed_ui_pop_id();
        }
        ed_ui_spacing(2.0f);
    }
}

static void ws_draw_brush_inspector(EdWsCtx *ctx) {
    EdBrushParams *bp = &g_ws.terrain.params;
    static const char *const kTabs[3] = { "Sculpt", "Paint", "Scatter" };
    int bt = ed_ui_tabs("ws_w_btool_r", kTabs, 3, (int)bp->tool);
    if (bt >= 0 && bt <= 2) bp->tool = (EdBrushTool)bt;
    ed_ui_spacing(4.0f);

    if (ed_ui_section("Brush", true)) {
        float rmin = (bp->tool == ED_BRUSH_SCULPT) ? 2.0f : 0.8f;
        (void)ed_ui_slider_f32("Radius (m)", &bp->radius_m, rmin, 45.0f, "%.1f", 10.0f);
        (void)ed_ui_slider_f32("Strength",   &bp->strength, 0.0f, 1.0f,  "%.2f", 0.55f);
        (void)ed_ui_slider_f32("Falloff",    &bp->falloff,  0.05f, 1.0f, "%.2f", 0.55f);
        (void)ed_ui_checkbox("Contours", &bp->show_contours);
        if (bp->show_contours) {
            (void)ed_ui_slider_f32("Contour (m)", &bp->contour_step_m, 0.5f, 10.0f, "%.1f", 2.0f);
        }
        (void)ed_ui_checkbox("Lock Landmarks", &bp->lock_landmarks);
    }

    if (bp->tool == ED_BRUSH_SCULPT) {
        if (ed_ui_section("Sculpt Mode", true)) {
            static const float kW3[3] = { 1.0f, 1.0f, 1.0f };
            ed_ui_row_begin(3, kW3);
            for (uint32_t i = 0; i < 3u; ++i) {
                if (ed_ui_chip(ed_terrain_sculpt_name((EdSculptMode)i), (uint32_t)bp->sculpt_mode == i))
                    bp->sculpt_mode = (EdSculptMode)i;
            }
            ed_ui_row_end();
            ed_ui_row_begin(3, kW3);
            for (uint32_t i = 3; i < 6u; ++i) {
                if (ed_ui_chip(ed_terrain_sculpt_name((EdSculptMode)i), (uint32_t)bp->sculpt_mode == i))
                    bp->sculpt_mode = (EdSculptMode)i;
            }
            ed_ui_row_end();

            if (bp->sculpt_mode == ED_SCULPT_FLATTEN) {
                (void)ed_ui_drag_f32("Target Y", &bp->target_y, 0.1f, -8.0f, 80.0f, "%.2f m", 2.0f);
                (void)ed_ui_checkbox("Lock Target Y", &bp->lock_target_y);
            } else if (bp->sculpt_mode == ED_SCULPT_NOISE) {
                (void)ed_ui_slider_f32("Noise Freq", &bp->noise_freq, 0.04f, 0.24f, "%.3f", 0.11f);
            } else if (bp->sculpt_mode == ED_SCULPT_ERODE) {
                (void)ed_ui_slider_f32("Talus (deg)", &bp->talus_deg, 15.0f, 60.0f, "%.0f", 36.0f);
            }
            (void)ed_ui_checkbox("Re-seat Props", &bp->reseat_props);
            ed_ui_label("Shift: Smooth  |  Ctrl: Invert", ED_FONT_UI_SM, ED_COL_TEXT_MUTED);
            if (ed_ui_button("Reset Height Delta", ED_BTN_DANGER)) {
                ed_terrain_reset_delta(&g_ws.terrain, ctx->doc, true);
                EdTerrRect full = { 0u, 0u, (uint16_t)(ED_TERR_DIM - 1u), (uint16_t)(ED_TERR_DIM - 1u) };
                ed_terrain_notify_host(&g_ws.terrain, ctx->host, full, true);
            }
        }
    }

    /* Always keep 6 PBR swatches readily visible in Sculpt & Paint (1-click jumps to Paint). */
    if (bp->tool != ED_BRUSH_SCATTER) {
        if (ed_ui_section("PBR Splat Swatches (6)", true)) {
            ws_draw_swatch_grid(bp);
            if (bp->tool == ED_BRUSH_PAINT) {
                (void)ed_ui_checkbox("Clear Override (Shift)", &bp->erase_mode);
                (void)ed_ui_checkbox("Suppress Grass", &bp->grass_kill);
                ed_ui_label("Ctrl+Click: Eyedropper", ED_FONT_UI_SM, ED_COL_TEXT_MUTED);
                if (ed_ui_button("Clear All Splat", ED_BTN_DANGER)) {
                    ed_terrain_clear_splat(&g_ws.terrain, ctx->doc, true);
                    if (ctx->host && ctx->host->upload_splat) {
                        ctx->host->upload_splat(ctx->host->user, g_ws.terrain.splat,
                                               ED_SPLAT_DIM, ED_SPLAT_LAYERS);
                    }
                }
            }
        }
    } else {
        if (ed_ui_section("Scatter Presets (7)", true)) {
            static const char *const kShort[ED_SCAT_COUNT] = {
                "Pine", "Birch", "Boulder", "Stone", "Target", "Lantern", "Flower"
            };
            static const float kW3[3] = { 1.0f, 1.0f, 1.0f };
            static const float kW4[4] = { 1.0f, 1.0f, 1.0f, 1.0f };
            ed_ui_row_begin(4, kW4);
            for (uint32_t i = 0; i < 4u; ++i) {
                if (ed_ui_chip(kShort[i], (uint32_t)bp->scatter_kind == i))
                    bp->scatter_kind = (EdScatterKind)i;
            }
            ed_ui_row_end();
            ed_ui_row_begin(3, kW3);
            for (uint32_t i = 4; i < 7u; ++i) {
                if (ed_ui_chip(kShort[i], (uint32_t)bp->scatter_kind == i))
                    bp->scatter_kind = (EdScatterKind)i;
            }
            ed_ui_row_end();

            EdScatterPreset *pr = &bp->presets[bp->scatter_kind];
            (void)ed_ui_checkbox("Erase Mode (Shift)", &bp->erase_mode);
            (void)ed_ui_checkbox("Erase All Kinds", &bp->erase_all_kinds);
            (void)ed_ui_slider_f32("Scale Min",   &pr->scale_min,     0.2f, 4.0f,  "%.2f", 0.75f);
            (void)ed_ui_slider_f32("Scale Max",   &pr->scale_max,     0.2f, 4.0f,  "%.2f", 1.40f);
            (void)ed_ui_slider_f32("Spacing (m)", &pr->min_spacing,   0.3f, 16.0f, "%.2f", 3.0f);
            (void)ed_ui_slider_f32("Slope Min",   &pr->slope_min_deg, 0.0f, 65.0f, "%.0f", 0.0f);
            (void)ed_ui_slider_f32("Slope Max",   &pr->slope_max_deg, 5.0f, 80.0f, "%.0f", 32.0f);
            (void)ed_ui_slider_f32("Density",     &pr->density,       0.5f, 30.0f, "%.1f", 3.0f);
            (void)ed_ui_slider_f32("Sink (m)",    &pr->sink_m,        0.0f, 1.0f,  "%.2f", 0.10f);
            if (!pr->uses_prop_pool) {
                (void)ed_ui_slider_f32("Align Nrm", &pr->align_normal, 0.0f, 1.0f, "%.2f", 0.5f);
            }
            if (ctx->doc) {
                ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_SECONDARY,
                                "Props %u/%u  Scat %u/%u",
                                ctx->doc->prop_count, ED_MAX_PROPS,
                                ctx->doc->scatter_count, ED_MAX_SCATTER);
            }
        }
    }

    uint32_t sf = ed_terrain_pending_sync_flags(&g_ws.terrain, NULL);
    if (sf != 0u) {
        ed_ui_spacing(4.0f);
        ed_ui_label_fmt(ED_FONT_UI_SM, ED_COL_WARN, "Sync pending:%s%s%s%s",
                        (sf & ED_TERR_SYNC_HEIGHT_TEX)  ? " HMap"  : "",
                        (sf & ED_TERR_SYNC_TERRAIN_SDF) ? " SDF"   : "",
                        (sf & ED_TERR_SYNC_FLOW_FIELD)  ? " Flow"  : "",
                        (sf & ED_TERR_SYNC_SPLAT_TEX)   ? " Splat" : "");
    }
}

static void ws_handle_edit_bits(EdWsCtx *ctx, uint32_t bits, uint32_t mask,
                                const char *label, uint64_t ckey) {
    if (bits == ED_EDIT_NONE) return;
    if ((bits & ED_EDIT_STARTED) && !g_ws.insp_dragging) {
        ws_drag_begin(ctx->doc, mask, label);
        g_ws.insp_dragging = true;
    }
    if (bits & ED_EDIT_CHANGED) {
        ws_sync_host(ctx->host, ctx->doc, mask, false);
    }
    if (bits & ED_EDIT_CANCELLED) {
        if (g_ws.insp_dragging) {
            ws_drag_cancel(ctx->doc, ctx->host, ctx->sel);
            g_ws.insp_dragging = false;
        }
    } else if (bits & ED_EDIT_COMMITTED) {
        if (g_ws.insp_dragging) {
            ws_drag_commit(ctx->doc, ctx->host, ckey);
            g_ws.insp_dragging = false;
        } else {
            ws_sync_host(ctx->host, ctx->doc, mask, true);
        }
    }
}

static void ws_draw_sky_tod_section(EdWsCtx *ctx, bool default_open) {
    if (!ctx->doc) return;
    BowEdMood *m = ws_active_mood(ctx->doc);
    if (!m) return;
    if (!ed_ui_section("Sky, Lighting & ToD", default_open)) return;

    static const char *const kPresets[5] = { "Dawn", "Noon", "Gold", "Dusk", "Night" };
    static const float kW5[5] = { 1, 1, 1, 1, 1 };
    ed_ui_row_begin(5, kW5);
    for (int i = 0; i < 5; ++i) {
        if (ed_ui_chip(kPresets[i], false)) {
            ws_drag_begin(ctx->doc, ED_WM_MOOD, "Mood Preset");
            ws_apply_tod_preset(m, i, &g_ws.tod_hours);
            ws_drag_commit(ctx->doc, ctx->host, 0ULL);
        }
    }
    ed_ui_row_end();

    uint32_t eb = 0u;
    uint32_t tb = ed_ui_slider_f32("Time (h)", &g_ws.tod_hours, 0.0f, 24.0f, "%.1f", 17.6f);
    if (tb & ED_EDIT_CHANGED) {
        float phase = (g_ws.tod_hours - 6.0f) / 12.0f; /* 0=sunrise, 0.5=noon, 1=sunset */
        float el = sinf(phase * ED_PI_F) * 1.18f;
        m->sun_el_rad = ws_clampf(el, -0.35f, 1.45f);
        m->sun_az_rad = ws_wrap_rad(1.25f + phase * 1.85f);
        m->star_vis   = ws_clampf((-el + 0.12f) * 3.0f, 0.0f, 1.0f);
    }
    eb |= tb;

    float az_d = ws_rad2deg(m->sun_az_rad);
    float el_d = ws_rad2deg(m->sun_el_rad);
    uint32_t b_az = ed_ui_slider_f32("Sun Az (deg)", &az_d, -180.0f, 180.0f, "%.0f", 158.0f);
    if (b_az & ED_EDIT_CHANGED) m->sun_az_rad = ws_deg2rad(az_d);
    uint32_t b_el = ed_ui_slider_f32("Sun El (deg)", &el_d, -20.0f, 88.0f, "%.1f", 14.4f);
    if (b_el & ED_EDIT_CHANGED) m->sun_el_rad = ws_deg2rad(el_d);
    eb |= b_az | b_el;

    eb |= ed_ui_slider_f32("Sun Int",    &m->sun_intensity, 0.0f, 8.0f, "%.2f", 3.25f);
    float scol[4] = { m->sun_r, m->sun_g, m->sun_b, 1.0f };
    uint32_t b_sc = ed_ui_color_edit("Sun Color", scol, false);
    if (b_sc & ED_EDIT_CHANGED) { m->sun_r = scol[0]; m->sun_g = scol[1]; m->sun_b = scol[2]; }
    eb |= b_sc;

    eb |= ed_ui_slider_f32("Turbidity",  &m->turbidity,          1.0f, 8.0f,   "%.2f", 2.6f);
    eb |= ed_ui_slider_f32("Clouds",     &m->cloud_cover,        0.0f, 1.0f,   "%.2f", 0.28f);
    eb |= ed_ui_slider_f32("Fog Dens",   &m->fog_density,        0.0f, 0.03f,  "%.4f", 0.0045f);
    eb |= ed_ui_slider_f32("Fog Fall",   &m->fog_height_falloff, 0.0f, 0.20f,  "%.3f", 0.045f);
    eb |= ed_ui_slider_f32("Vol Scat",   &m->vol_scatter,        0.0f, 1.5f,   "%.2f", 0.45f);
    eb |= ed_ui_slider_f32("GTAO",       &m->gtao_str,           0.0f, 1.5f,   "%.2f", 0.85f);
    eb |= ed_ui_slider_f32("Exposure",   &m->exposure_ev,       -3.0f, 3.0f,   "%.2f", 0.0f);
    eb |= ed_ui_slider_f32("Bloom",      &m->bloom_str,          0.0f, 0.40f,  "%.3f", 0.08f);
    eb |= ed_ui_slider_f32("Wind (m/s)", &m->wind_speed,         0.0f, 16.0f,  "%.1f", 3.2f);
    eb |= ed_ui_slider_f32("Wind Gust",  &m->wind_gust,          0.0f, 1.0f,   "%.2f", 0.45f);

    ws_handle_edit_bits(ctx, eb, ED_WM_MOOD, "Edit Sky/ToD", 0x4D4F4F44ULL);
}

static void ws_draw_level_io_section(EdWsCtx *ctx) {
    if (!ed_ui_section("Level (valley.json)", true)) return;
    static const float kW2[2] = { 1.0f, 1.0f };
    ed_ui_row_begin(2, kW2);
    if (ed_ui_button("Save", ED_BTN_PRIMARY)) {
        (void)ed_ws_world_save(ctx->host, ctx->doc, true);
    }
    if (ed_ui_button("Load", ED_BTN_DEFAULT)) {
        (void)ed_ws_world_load(ctx->host, ctx->doc);
    }
    ed_ui_row_end();
    if (g_ws.status_msg[0]) {
        ed_ui_label(g_ws.status_msg, ED_FONT_UI_SM, ED_COL_TEXT_SECONDARY);
    }
}

static void ws_draw_item_inspector(EdWsCtx *ctx) {
    EdDocument *doc = ctx->doc;
    if (!doc || g_ws.sel_count == 0u) {
        ed_ui_label("No selection", ED_FONT_UI_SEMI, ED_COL_TEXT_SECONDARY);
        ed_ui_label("Click an item in 3D or Outliner,", ED_FONT_UI_SM, ED_COL_TEXT_MUTED);
        ed_ui_label("or place one from the palette.", ED_FONT_UI_SM, ED_COL_TEXT_MUTED);
        ed_ui_spacing(6.0f);
        ws_draw_sky_tod_section(ctx, true);
        ws_draw_level_io_section(ctx);
        return;
    }

    EdWorldItemRef r = g_ws.sel[0];
    char lbl[64];
    const char *badge = "";
    ws_item_label(doc, r, lbl, sizeof(lbl), &badge);
    if (g_ws.sel_count > 1u) {
        ed_ui_label_fmt(ED_FONT_UI_SEMI, ED_COL_GOLD, "%s (+%u more)", lbl, g_ws.sel_count - 1u);
    } else {
        ed_ui_label(lbl, ED_FONT_UI_SEMI, ED_COL_TEXT_PRIMARY);
    }
    ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_MUTED, "%s  0x%016llx",
                    badge, (unsigned long long)r.uid);

    static const float kW4[4] = { 1, 1, 1, 1 };
    ed_ui_row_begin(4, kW4);
    if (ed_ui_button("Dup", ED_BTN_DEFAULT)) { ws_duplicate_selection(ctx, 2.0f, 2.0f, true); return; }
    if (ed_ui_button("Gnd", ED_BTN_DEFAULT)) { ws_snap_selection_to_ground(ctx); }
    if (ed_ui_button("Foc", ED_BTN_DEFAULT)) { ws_focus_selection(ctx); }
    if (ed_ui_button("Del", ED_BTN_DANGER))  { ws_delete_selection(ctx); return; }
    ed_ui_row_end();
    ed_ui_spacing(4.0f);

    uint32_t eb = 0u;
    uint32_t mask = ws_cat_mask(r.cat);

    switch (r.cat) {
        case ED_WC_PROP: {
            BowProp *p = &doc->props[r.index];
            if (ed_ui_section("Transform", true)) {
                eb |= ed_ui_drag_xyz("Pos", &p->x, &p->y, &p->z, 0.1f, -220.0f, 220.0f);
                float yd = ws_rad2deg(p->yaw);
                uint32_t by = ed_ui_drag_f32("Yaw (deg)", &yd, 0.5f, -180.0f, 180.0f, "%.1f", 0.0f);
                if (by & ED_EDIT_CHANGED) p->yaw = ws_deg2rad(yd);
                eb |= by;
                eb |= ed_ui_drag_f32("Scale", &p->scale, 0.02f, 0.1f, 20.0f, "%.2f", 1.0f);
            }
            if (ed_ui_section("BowProp", true)) {
                int kd = (int)p->kind;
                if (ed_ui_dropdown("Kind", &kd, kPropKindNames, (int)PROP_KIND_COUNT)) {
                    ws_drag_begin(doc, mask, "Prop Kind");
                    p->kind = (uint32_t)kd;
                    ws_drag_commit(doc, ctx->host, 0ULL);
                }
                eb |= ed_ui_slider_f32("Tint", &p->tint, 0.0f, 1.0f, "%.2f", 0.5f);
                eb |= ed_ui_drag_f32("Radius", &p->radius, 0.05f, 0.1f, 30.0f, "%.2f m", 1.0f);
            }
            break;
        }
        case ED_WC_PLATFORM: {
            BowPlatform *p = &doc->platforms[r.index];
            if (ed_ui_section("Transform", true)) {
                eb |= ed_ui_drag_xyz("Center", &p->cx, &p->top_y, &p->cz, 0.1f, -220.0f, 220.0f);
                eb |= ed_ui_drag_f32("Base Y", &p->base_y, 0.1f, -20.0f, 80.0f, "%.2f m", 0.0f);
            }
            if (ed_ui_section("BowPlatform", true)) {
                int kd = (int)(p->kind & 3u);
                if (ed_ui_dropdown("Kind", &kd, kPlatKindNames, 4)) {
                    ws_drag_begin(doc, mask, "Platform Kind");
                    p->kind = (uint32_t)kd;
                    ws_drag_commit(doc, ctx->host, 0ULL);
                }
                eb |= ed_ui_drag_f32("Half X (hx)", &p->hx, 0.1f, 0.5f, 40.0f, "%.2f m", 3.2f);
                eb |= ed_ui_drag_f32("Half Z (hz)", &p->hz, 0.1f, 0.5f, 40.0f, "%.2f m", 3.2f);
                eb |= ed_ui_drag_f32("Deck Thick",  &p->deck_thick, 0.05f, 0.15f, 4.0f, "%.2f m", 0.6f);
                eb |= ed_ui_drag_f32("Launch Vy",   &p->launch_vy, 0.2f, 0.0f, 40.0f, "%.1f", 0.0f);
                eb |= ed_ui_drag_f32("Nudge X",     &p->nudge_x, 0.1f, -25.0f, 25.0f, "%.2f", 0.0f);
                eb |= ed_ui_drag_f32("Nudge Z",     &p->nudge_z, 0.1f, -25.0f, 25.0f, "%.2f", 0.0f);

                bool blk = (p->flags & PLAT_FLAG_BLOCK_CREATURES) != 0u;
                bool brz = (p->flags & PLAT_FLAG_HAS_BRAZIERS) != 0u;
                if (ed_ui_checkbox("Block Creatures", &blk)) {
                    ws_drag_begin(doc, mask, "Platform Flag");
                    if (blk) p->flags |= PLAT_FLAG_BLOCK_CREATURES;
                    else     p->flags &= ~PLAT_FLAG_BLOCK_CREATURES;
                    ws_drag_commit(doc, ctx->host, 0ULL);
                }
                if (ed_ui_checkbox("Has Braziers", &brz)) {
                    ws_drag_begin(doc, mask, "Platform Flag");
                    if (brz) p->flags |= PLAT_FLAG_HAS_BRAZIERS;
                    else     p->flags &= ~PLAT_FLAG_HAS_BRAZIERS;
                    ws_drag_commit(doc, ctx->host, 0ULL);
                }
            }
            break;
        }
        case ED_WC_SHRINE: {
            BowEdShrine *s = &doc->shrines[r.index];
            if (ed_ui_section("Shrine", true)) {
                eb |= ed_ui_drag_xyz("Pos", &s->x, &s->y, &s->z, 0.1f, -220.0f, 220.0f);
                float yd = ws_rad2deg(s->yaw);
                uint32_t by = ed_ui_drag_f32("Yaw (deg)", &yd, 0.5f, -180.0f, 180.0f, "%.1f", 0.0f);
                if (by & ED_EDIT_CHANGED) s->yaw = ws_deg2rad(yd);
                eb |= by;
                int kd = (int)(s->kind & 3u);
                if (ed_ui_dropdown("Kind", &kd, kShrineKindNames, 4)) {
                    ws_drag_begin(doc, mask, "Shrine Kind");
                    s->kind = (uint32_t)kd;
                    ws_drag_commit(doc, ctx->host, 0ULL);
                }
                eb |= ed_ui_drag_f32("Radius", &s->radius, 0.1f, 0.5f, 30.0f, "%.2f m", 4.0f);
                eb |= ed_ui_drag_f32("Param 0", &s->param0, 0.05f, 0.0f, 100.0f, "%.2f", 1.0f);
                if (ctx->host && ctx->host->story.get_shrine_mask && ctx->host->story.set_shrine_lit) {
                    bool lit = ((ctx->host->story.get_shrine_mask(ctx->host->story.user) >> r.index) & 1u) != 0u;
                    if (ed_ui_checkbox("Lit (Story)", &lit)) {
                        ctx->host->story.set_shrine_lit(ctx->host->story.user, r.index, lit);
                    }
                }
            }
            break;
        }
        case ED_WC_RELIC: {
            EdWorldRelic *rl = &g_ws.relics[r.index];
            if (ed_ui_section("Relic", true)) {
                (void)ed_ui_input_text("rl_name", rl->name, sizeof(rl->name), "Name");
                eb |= ed_ui_drag_xyz("Pos", &rl->pos[0], &rl->pos[1], &rl->pos[2], 0.1f, -220.0f, 220.0f);
                float yd = ws_rad2deg(rl->yaw);
                uint32_t by = ed_ui_drag_f32("Yaw (deg)", &yd, 0.5f, -180.0f, 180.0f, "%.1f", 0.0f);
                if (by & ED_EDIT_CHANGED) rl->yaw = ws_deg2rad(yd);
                eb |= by;
                eb |= ed_ui_drag_f32("Scale", &rl->pos[3], 0.02f, 0.2f, 8.0f, "%.2f", 1.0f);
                int kd = (int)(rl->kind & 3u);
                if (ed_ui_dropdown("Kind", &kd, kRelicKindNames, 4)) rl->kind = (uint32_t)kd;
                int32_t lid = (int32_t)rl->lore_id;
                uint32_t bl = ed_ui_drag_i32("Lore ID", &lid, 0.2f, 0, 63, 0);
                if (bl & ED_EDIT_CHANGED) rl->lore_id = (uint32_t)lid;
                eb |= bl;
            }
            break;
        }
        case ED_WC_LIGHT: {
            EdWorldLight *lt = &g_ws.lights[r.index];
            if (ed_ui_section("Light", true)) {
                (void)ed_ui_input_text("lt_name", lt->name, sizeof(lt->name), "Name");
                eb |= ed_ui_drag_xyz("Pos", &lt->pos_r[0], &lt->pos_r[1], &lt->pos_r[2], 0.1f, -220.0f, 220.0f);
                int kd = (int)(lt->kind & 3u);
                if (ed_ui_dropdown("Kind", &kd, kLightKindNames, 4)) lt->kind = (uint32_t)kd;
                eb |= ed_ui_drag_f32("Radius", &lt->pos_r[3], 0.2f, 0.5f, 80.0f, "%.1f m", 12.0f);
                eb |= ed_ui_drag_f32("Intensity", &lt->color_i[3], 0.1f, 0.0f, 40.0f, "%.2f", 4.0f);
                float c4[4] = { lt->color_i[0], lt->color_i[1], lt->color_i[2], 1.0f };
                uint32_t bc = ed_ui_color_edit("Color", c4, false);
                if (bc & ED_EDIT_CHANGED) {
                    lt->color_i[0] = c4[0]; lt->color_i[1] = c4[1]; lt->color_i[2] = c4[2];
                }
                eb |= bc;
                bool en = (lt->flags & 1u) != 0u;
                if (ed_ui_checkbox("Enabled", &en)) lt->flags = en ? (lt->flags | 1u) : (lt->flags & ~1u);
            }
            break;
        }
        case ED_WC_EMITTER: {
            EdWorldEmitter *em = &g_ws.emitters[r.index];
            if (ed_ui_section("VFX Emitter", true)) {
                (void)ed_ui_input_text("em_name", em->name, sizeof(em->name), "Name");
                eb |= ed_ui_drag_xyz("Pos", &em->pos_s[0], &em->pos_s[1], &em->pos_s[2], 0.1f, -220.0f, 220.0f);
                eb |= ed_ui_drag_xyz("Dir", &em->dir[0], &em->dir[1], &em->dir[2], 0.02f, -1.0f, 1.0f);
                int32_t fx = (int32_t)em->fx_id;
                uint32_t bf = ed_ui_drag_i32("FX ID", &fx, 0.25f, 0, (int32_t)VFX_MAX_EFFECTS - 1, 1);
                if (bf & ED_EDIT_CHANGED) em->fx_id = (uint32_t)fx;
                eb |= bf;
                eb |= ed_ui_drag_f32("Scale", &em->pos_s[3], 0.05f, 0.1f, 20.0f, "%.2f", 1.0f);
                eb |= ed_ui_drag_f32("Interval (s)", &em->interval_s, 0.05f, 0.0f, 30.0f, "%.2f", 1.5f);
                bool en = (em->flags & 1u) != 0u;
                if (ed_ui_checkbox("Enabled", &en)) em->flags = en ? (em->flags | 1u) : (em->flags & ~1u);
                if (ed_ui_button("Test Burst", ED_BTN_PRIMARY) && ctx->host && ctx->host->spawn_vfx_hero) {
                    ctx->host->spawn_vfx_hero(ctx->host->user, em->fx_id, em->pos_s, em->dir, em->pos_s[3]);
                }
            }
            break;
        }
        case ED_WC_SPAWNER: {
            EdSpawner *sp = &doc->spawners[r.index];
            if (ed_ui_section("Spawner", true)) {
                eb |= ed_ui_drag_xyz("Pos", &sp->pos_r[0], &sp->pos_r[1], &sp->pos_r[2], 0.1f, -220.0f, 220.0f);
                eb |= ed_ui_drag_f32("Radius", &sp->pos_r[3], 0.2f, 1.0f, 60.0f, "%.1f m", 10.0f);
                int32_t cnt = (int32_t)sp->count;
                uint32_t bc = ed_ui_drag_i32("Count", &cnt, 0.5f, 1, 500, 12);
                if (bc & ED_EDIT_CHANGED) sp->count = (uint32_t)cnt;
                eb |= bc;
                eb |= ed_ui_drag_f32("Interval (s)", &sp->interval_s, 0.1f, 0.5f, 120.0f, "%.1f", 8.0f);
                ed_ui_label("Archetypes", ED_FONT_UI_SM, ED_COL_TEXT_SECONDARY);
                for (uint32_t row = 0; row < 2u; ++row) {
                    ed_ui_row_begin(4, kW4);
                    for (uint32_t col = 0; col < 4u; ++col) {
                        uint32_t ai = row * 4u + col;
                        bool on = (sp->arch_mask & (1u << ai)) != 0u;
                        if (ed_ui_chip(kArchShortNames[ai], on)) {
                            ws_drag_begin(doc, mask, "Spawner Arch");
                            sp->arch_mask ^= (1u << ai);
                            ws_drag_commit(doc, ctx->host, 0ULL);
                        }
                    }
                    ed_ui_row_end();
                }
            }
            break;
        }
        case ED_WC_COUNT:
            break;
    }

    ws_handle_edit_bits(ctx, eb, mask, "Edit Property", r.uid ^ 0x50524F50ULL);

    if (ctx->gizmo && ed_ui_section("Gizmo & Snap", false)) {
        EdGizmoState *g = ctx->gizmo;
        bool loc = (g->space == ED_SPACE_LOCAL);
        if (ed_ui_checkbox("Local Space", &loc)) g->space = loc ? ED_SPACE_LOCAL : ED_SPACE_WORLD;
        bool ctr = (g->pivot == ED_PIVOT_CENTER);
        if (ed_ui_checkbox("Center Pivot", &ctr)) g->pivot = ctr ? ED_PIVOT_CENTER : ED_PIVOT_ACTIVE;
        (void)ed_ui_checkbox("Snap Enabled", &g->snap_on);
        (void)ed_ui_drag_f32("Move (m)",  &g->snap_move,  0.05f, 0.05f, 20.0f, "%.2f", 1.0f);
        (void)ed_ui_drag_f32("Rot (deg)", &g->snap_deg,   1.0f,  1.0f,  90.0f, "%.0f", 15.0f);
        (void)ed_ui_drag_f32("Scale",     &g->snap_scale, 0.01f, 0.01f, 2.0f,  "%.2f", 0.1f);
    }
}

static void ws_ensure_world_gen(const EdDocument *doc) {
    if (g_world_gen_inited) return;
    uint32_t seed = (doc && doc->base_seed) ? doc->base_seed : ED_WG_DEFAULT_SEED;
    ed_world_gen_init(&g_world_gen, seed);
    g_world_gen_inited = true;
}

static void ws_ensure_spline(void) {
    if (g_spline_inited) return;
    ed_spline_tool_init(&g_spline);
    g_spline_inited = true;
}

static float ws_spline_terrain_fn(void *user, float x, float z) {
    (void)user;
    return bow_terrain_height(x, z);
}

static uint32_t ws_spline_bake_fn(void *user, const BowProp *props,
                                  uint32_t count, const char *spline_name) {
    EdWsCtx *ctx = (EdWsCtx *)user;
    EdDocument *doc = (ctx && ctx->doc) ? ctx->doc : g_ws.last_doc;
    EdHostBridge *host = (ctx && ctx->host) ? ctx->host : g_ws.last_host;
    if (!doc || !props || count == 0u || doc->prop_count >= ED_MAX_PROPS) return 0u;

    uint32_t room = ED_MAX_PROPS - doc->prop_count;
    uint32_t add = (count < room) ? count : room;
    ws_drag_begin(doc, ED_WM_PROPS, "Spline Bake");
    for (uint32_t i = 0u; i < add; ++i) {
        uint32_t dst = doc->prop_count + i;
        doc->props[dst]       = props[i];
        doc->prop_uids[dst]   = ed_uid_alloc(doc);
        doc->prop_groups[dst] = 0ULL;
    }
    doc->prop_count += add;
    ws_ensure_uids(doc);
    ws_drag_commit(doc, host, 0ULL);
    ws_sync_host(host, doc, ED_WM_PROPS, true);
    if (doc->prop_count > BOW_MAX_PROPS) {
        ed_ui_toast(ED_TOAST_WARN, "Baked %u props from %s (%u > %u CPU cap)",
                    add, (spline_name && spline_name[0]) ? spline_name : "Spline",
                    doc->prop_count, (unsigned)BOW_MAX_PROPS);
    } else {
        ed_ui_toast(ED_TOAST_OK, "Baked %u props from %s",
                    add, (spline_name && spline_name[0]) ? spline_name : "Spline");
    }
    return add;
}

static EdSplineCallbacks ws_make_spline_cbs(EdWsCtx *ctx) {
    float ox = 0.0f, oz = 0.0f;
    if (ctx && ctx->cam) {
        ox = ctx->cam->pivot[0];
        oz = ctx->cam->pivot[2];
        if (!isfinite(ox) || fabsf(ox) > 160.0f) ox = 0.0f;
        if (!isfinite(oz) || fabsf(oz) > 160.0f) oz = 0.0f;
    }
    return (EdSplineCallbacks){
        .terrain_fn    = ws_spline_terrain_fn,
        .terrain_user  = NULL,
        .bake_fn       = ws_spline_bake_fn,
        .bake_user     = ctx,
        .line_fn       = NULL,
        .line_user     = NULL,
        .preset_origin = { ox, bow_terrain_height(ox, oz), oz, 1.0f },
    };
}

static void ws_draw_world_gen_tab(EdWsCtx *ctx) {
    static const char *const kGenTabs[2] = { "Terrain", "Spline" };
    g_ws.gen_sub_tab = ed_ui_tabs("ws_w_gsub", kGenTabs, 2, g_ws.gen_sub_tab);
    ed_ui_spacing(4.0f);
    if (g_ws.gen_sub_tab == 1) {
        ws_ensure_spline();
        EdSplineCallbacks cbs = ws_make_spline_cbs(ctx);
        (void)ed_spline_draw_contents(&g_spline, &cbs);
        return;
    }

    ws_ensure_world_gen(ctx->doc);
    if (ed_ui_section("Level Presets", true)) {
        static const float kW3[3] = { 1.0f, 1.0f, 1.0f };
        static const float kW2[2] = { 1.0f, 1.0f };
        ed_ui_row_begin(3, kW3);
        if (ed_ui_button("Valley", ED_BTN_DEFAULT)) {
            (void)ed_ws_world_load_file(ctx->host, ctx->doc, "valley.json");
        }
        if (ed_ui_is_item_hovered()) ed_ui_tooltip("Load assets/levels/valley.json (Solen Vale)");
        if (ed_ui_button("Caldera", ED_BTN_DEFAULT)) {
            (void)ed_ws_world_load_file(ctx->host, ctx->doc, "eclipse_caldera.json");
        }
        if (ed_ui_is_item_hovered()) ed_ui_tooltip("Load assets/levels/eclipse_caldera.json");
        if (ed_ui_button("Citadel", ED_BTN_DEFAULT)) {
            (void)ed_ws_world_load_file(ctx->host, ctx->doc, "dawn_citadel.json");
        }
        if (ed_ui_is_item_hovered()) ed_ui_tooltip("Load assets/levels/dawn_citadel.json");
        ed_ui_row_end();
        ed_ui_row_begin(2, kW2);
        if (ed_ui_button("Sanctuary", ED_BTN_DEFAULT)) {
            (void)ed_ws_world_load_file(ctx->host, ctx->doc, "autumn_sanctuary.json");
        }
        if (ed_ui_is_item_hovered()) ed_ui_tooltip("Load assets/levels/autumn_sanctuary.json");
        if (ed_ui_button("Storm", ED_BTN_DEFAULT)) {
            (void)ed_ws_world_load_file(ctx->host, ctx->doc, "storm_spires.json");
        }
        if (ed_ui_is_item_hovered()) ed_ui_tooltip("Load assets/levels/storm_spires.json (Storm Spires)");
        ed_ui_row_end();
        if (g_ws.status_msg[0]) {
            ed_ui_label(g_ws.status_msg, ED_FONT_UI_SM, ED_COL_TEXT_SECONDARY);
        }
    }
    EdWorldGenAction act = ed_world_gen_draw_contents(&g_world_gen, &g_ws.terrain,
                                                      ctx->doc, ctx->host);
    if (act == ED_WG_ACT_SCATTER && ctx->doc) {
        ws_ensure_uids(ctx->doc);
        ws_sync_host(ctx->host, ctx->doc, ED_WM_PROPS, true);
    }
}

static void ws_ensure_level_doctor(void) {
    if (g_level_doctor_inited) return;
    ed_level_doctor_init(&g_level_doctor);
    g_level_doctor_inited = true;
}

static float ws_doc_terrain_height(float x, float z, void *user) {
    (void)user;
    return bow_terrain_height(x, z);
}

static void ws_doc_on_focus(float x, float y, float z, void *user) {
    EdWsCtx *ctx = (EdWsCtx *)user;
    if (!ctx || !ctx->cam) return;
    float bmin[4] = { x - 2.0f, y - 1.0f, z - 2.0f, 1.0f };
    float bmax[4] = { x + 2.0f, y + 3.0f, z + 2.0f, 1.0f };
    ed_gizmo_cam_focus_aabb(ctx->cam, bmin, bmax);
}

static void ws_draw_level_doctor_tab(EdWsCtx *ctx) {
    if (!ctx || !ctx->doc) return;
    ws_ensure_level_doctor();
    EdDocument *doc = ctx->doc;

    BowShrine shrines[ED_MAX_SHRINES];
    uint32_t shrine_n = 0u;
    bool shrines_from_doc = false;
    if (doc->shrine_count > 0u) {
        shrine_n = doc->shrine_count < ED_MAX_SHRINES ? doc->shrine_count : ED_MAX_SHRINES;
        memset(shrines, 0, sizeof(BowShrine) * (size_t)shrine_n);
        for (uint32_t i = 0u; i < shrine_n; ++i) {
            const BowEdShrine *s = &doc->shrines[i];
            shrines[i].px = s->x;
            shrines[i].py = s->y;
            shrines[i].pz = s->z;
            shrines[i].yaw = s->yaw;
            shrines[i].radius = s->radius > 0.0f ? s->radius : 3.5f;
            shrines[i].id = i;
            shrines[i].flags = s->flags;
        }
        shrines_from_doc = true;
    } else if (ctx->host && ctx->host->tmap_shrines && ctx->host->tmap_shrine_count > 0u) {
        shrine_n = ctx->host->tmap_shrine_count < ED_MAX_SHRINES
                 ? ctx->host->tmap_shrine_count : ED_MAX_SHRINES;
        memcpy(shrines, ctx->host->tmap_shrines, sizeof(BowShrine) * (size_t)shrine_n);
    }

    BowRelic relics[ED_MAX_RELICS];
    uint32_t relic_n = 0u;
    bool relics_from_ws = false;
    if (g_ws.relic_count > 0u) {
        relic_n = g_ws.relic_count < ED_MAX_RELICS ? g_ws.relic_count : ED_MAX_RELICS;
        memset(relics, 0, sizeof(BowRelic) * (size_t)relic_n);
        for (uint32_t i = 0u; i < relic_n; ++i) {
            const EdWorldRelic *r = &g_ws.relics[i];
            relics[i].px = r->pos[0];
            relics[i].py = r->pos[1];
            relics[i].pz = r->pos[2];
            relics[i].pickup_r = 2.0f;
            relics[i].yaw = r->yaw;
            relics[i].hit_r = 0.8f;
            relics[i].id = i;
            relics[i].kind = r->kind;
            relics[i].lore_id = r->lore_id;
            relics[i].flags = r->flags;
        }
        relics_from_ws = true;
    } else if (ctx->host && ctx->host->tmap_relics && ctx->host->tmap_relic_count > 0u) {
        relic_n = ctx->host->tmap_relic_count < ED_MAX_RELICS
                ? ctx->host->tmap_relic_count : ED_MAX_RELICS;
        memcpy(relics, ctx->host->tmap_relics, sizeof(BowRelic) * (size_t)relic_n);
    }

    EdLevelDoctorScene scene = {
        .props          = doc->props,
        .prop_count     = &doc->prop_count,
        .prop_uids      = doc->prop_uids,
        .prop_groups    = doc->prop_groups,
        .platforms      = doc->platforms,
        .platform_count = doc->platform_count,
        .shrines        = shrine_n > 0u ? shrines : NULL,
        .shrine_count   = shrine_n,
        .relics         = relic_n > 0u ? relics : NULL,
        .relic_count    = relic_n,
        .terrain_height = ws_doc_terrain_height,
        .terrain_user   = NULL,
        .on_focus       = ws_doc_on_focus,
        .on_changed     = NULL,
        .user           = ctx,
    };

    if (!g_level_doctor.has_run) {
        (void)ed_level_doctor_scan(&g_level_doctor, &scene);
    }

    EdRect avail = ed_ui_avail_rect();
    if (avail.w <= 40.0f || avail.h <= 60.0f) return;
    uint32_t acts = ed_level_doctor_draw_panel(&g_level_doctor, avail, &scene);
    if ((acts & ED_DOC_ACT_FIXED) != 0u) {
        if (shrines_from_doc) {
            for (uint32_t i = 0u; i < shrine_n; ++i) {
                doc->shrines[i].x = shrines[i].px;
                doc->shrines[i].y = shrines[i].py;
                doc->shrines[i].z = shrines[i].pz;
                doc->shrines[i].radius = shrines[i].radius;
            }
        }
        if (relics_from_ws) {
            for (uint32_t i = 0u; i < relic_n; ++i) {
                g_ws.relics[i].pos[0] = relics[i].px;
                g_ws.relics[i].pos[1] = relics[i].py;
                g_ws.relics[i].pos[2] = relics[i].pz;
            }
        }
        ws_ensure_uids(doc);
        ws_sel_revalidate(doc, ctx->sel);
        ws_sync_host(ctx->host, doc, ED_WM_PROPS | ED_WM_PLATFORMS | ED_WM_SHRINES, true);
    }
}

static void ws_ensure_light_rig(void) {
    if (g_light_rig_inited) return;
    ed_light_rig_init(&g_light_rig, NULL, false);
    FILE *fp = (g_light_rig.file_path[0] != '\0') ? fopen(g_light_rig.file_path, "rb") : NULL;
    if (fp) {
        fclose(fp);
        (void)ed_light_rig_load(&g_light_rig, NULL);
    } else {
        ed_light_rig_seed_valley_braziers(&g_light_rig);
        g_light_rig.dirty = false;
    }
    g_light_rig_inited = true;
}

static void ws_draw_right_dock(EdWsCtx *ctx) {
    if (ctx->right_pt.w < 140.0f || ctx->right_pt.h < 80.0f) return;
    const char *title = g_ws.brush_active ? "Terrain Brush" : "Inspector";
    bool lights_tab = !g_ws.brush_active && (g_ws.right_tab == 1 && g_ws.sky_sub_tab == 1);
    bool scroll_right = g_ws.brush_active || (g_ws.right_tab != 3 && !lights_tab);
    if (!ed_ui_panel_begin(title, ctx->right_pt, scroll_right)) return;

    if (g_ws.brush_active) {
        static const char *const kBTabs[2] = { "Brush", "Gen" };
        g_ws.brush_tab = ed_ui_tabs("ws_w_btab", kBTabs, 2, g_ws.brush_tab);
        ed_ui_spacing(4.0f);
        if (g_ws.brush_tab == 0) {
            ws_draw_brush_inspector(ctx);
        } else {
            ws_draw_world_gen_tab(ctx);
        }
    } else {
        static const char *const kRTabs[4] = { "Inspect", "Sky & ToD", "Gen", "Check" };
        g_ws.right_tab = ed_ui_tabs("ws_w_rtab", kRTabs, 4, g_ws.right_tab);
        ed_ui_spacing(4.0f);
        if (g_ws.right_tab == 0) {
            ws_draw_item_inspector(ctx);
        } else if (g_ws.right_tab == 1) {
            static const char *const kSkyTabs[2] = { "Sky", "Lights" };
            g_ws.sky_sub_tab = ed_ui_tabs("ws_w_ssub", kSkyTabs, 2, g_ws.sky_sub_tab);
            ed_ui_spacing(4.0f);
            if (g_ws.sky_sub_tab == 1) {
                ws_ensure_light_rig();
                EdRect avail = ed_ui_avail_rect();
                if (avail.w > 40.0f && avail.h > 60.0f) {
                    float spawn_ws[4];
                    ws_compute_spawn_pos(ctx, spawn_ws);
                    spawn_ws[1] += 2.0f;
                    (void)ed_light_rig_draw_panel(&g_light_rig, avail, (float)ctx->now_s, spawn_ws);
                }
            } else {
                ws_draw_sky_tod_section(ctx, true);
                ws_draw_level_io_section(ctx);
            }
        } else if (g_ws.right_tab == 2) {
            ws_draw_world_gen_tab(ctx);
        } else {
            ws_draw_level_doctor_tab(ctx);
        }
    }
    ed_ui_panel_end();
}

static void ws_compute_floating_rects(const EdWsCtx *ctx) {
    g_ws.toolbar_rect = (EdRect){ 0, 0, 0, 0 };
    g_ws.palette_rect = (EdRect){ 0, 0, 0, 0 };
    if (ctx->game_view || ctx->vp_pt.w < 320.0f || ctx->vp_pt.h < 140.0f) return;

    float tw = fminf(444.0f, ctx->vp_pt.w - 16.0f);
    g_ws.toolbar_rect = (EdRect){
        ctx->vp_pt.x + (ctx->vp_pt.w - tw) * 0.5f,
        ctx->vp_pt.y + 8.0f,
        tw, 30.0f
    };

    if (ctx->bottom_pt.h < 44.0f) {
        float pw = fminf(560.0f, ctx->vp_pt.w - 16.0f);
        g_ws.palette_rect = (EdRect){
            ctx->vp_pt.x + (ctx->vp_pt.w - pw) * 0.5f,
            ctx->vp_pt.y + ctx->vp_pt.h - 40.0f,
            pw, 32.0f
        };
    }
}

static void ws_draw_floating_toolbar(EdWsCtx *ctx) {
    EdRect r = g_ws.toolbar_rect;
    if (r.w < 100.0f || !ctx->gizmo) return;
    ed_ui_draw_rect(r, ED_UI_RAD_CARD, ED_COL_DOCK_BG, ED_COL_BORDER, 1.0f);

    EdGizmoState *g = ctx->gizmo;
    const float pad = 4.0f, gap = 3.0f;
    const float bh = r.h - pad * 2.0f;
    const float by = r.y + pad;
    /* 9 proportional slots: Q W E R | Space | Snap | Brush | Save | Load */
    const float ws[9] = { 0.7f, 0.7f, 0.7f, 0.7f, 1.35f, 1.15f, 1.25f, 1.1f, 1.1f };
    float wsum = 0.0f;
    for (int i = 0; i < 9; ++i) wsum += ws[i];
    float avail = r.w - pad * 2.0f - gap * 8.0f;
    float x = r.x + pad;

    const char *lbls[9] = {
        "Q", "W", "E", "R",
        (g->space == ED_SPACE_LOCAL) ? "Local" : "World",
        "Snap", "Brush",
        ed_undo_is_dirty(ED_DOM_LEVEL) ? "Save*" : "Save",
        "Load"
    };
    bool act[9] = {
        !g_ws.brush_active && g->tool == ED_TOOL_SELECT,
        !g_ws.brush_active && g->tool == ED_TOOL_MOVE,
        !g_ws.brush_active && g->tool == ED_TOOL_ROTATE,
        !g_ws.brush_active && g->tool == ED_TOOL_SCALE,
        g->space == ED_SPACE_LOCAL,
        g->snap_on,
        g_ws.brush_active,
        false, false
    };

    ed_ui_push_id_str("ws_w_tbar");
    for (int i = 0; i < 9; ++i) {
        float bw = avail * (ws[i] / wsum);
        EdRect br = { x, by, bw, bh };
        ed_ui_push_id_u64((uint64_t)i);
        if (ed_ui_button_at(br, lbls[i], act[i] ? ED_BTN_PRIMARY : ED_BTN_GHOST)) {
            if (i < 4) { g_ws.brush_active = false; g->tool = (EdTool)i; }
            else if (i == 4) g->space = (g->space == ED_SPACE_WORLD) ? ED_SPACE_LOCAL : ED_SPACE_WORLD;
            else if (i == 5) g->snap_on = !g->snap_on;
            else if (i == 6) g_ws.brush_active = !g_ws.brush_active;
            else if (i == 7) (void)ed_ws_world_save(ctx->host, ctx->doc, true);
            else if (i == 8) (void)ed_ws_world_load(ctx->host, ctx->doc);
        }
        ed_ui_pop_id();
        x += bw + gap;
    }
    ed_ui_pop_id();
}

static void ws_draw_spawn_palette(EdWsCtx *ctx) {
    if (ctx->bottom_pt.h >= 44.0f && ctx->bottom_pt.w >= 200.0f) {
        if (!ed_ui_panel_begin("Spawn Palette", ctx->bottom_pt, true)) return;
        static const float kW6[6] = { 1, 1, 1, 1, 1, 1 };
        static const float kW5[5] = { 1, 1, 1, 1, 1 };
        static const float kW4[4] = { 1, 1, 1, 1 };
        ed_ui_label("Props", ED_FONT_UI_SM, ED_COL_TEXT_SECONDARY);
        ed_ui_row_begin(6, kW6);
        if (ed_ui_button("Pine",    ED_BTN_DEFAULT)) ws_spawn_item(ctx, ED_WC_PROP, PROP_PINE);
        if (ed_ui_button("Birch",   ED_BTN_DEFAULT)) ws_spawn_item(ctx, ED_WC_PROP, PROP_AUTUMN);
        if (ed_ui_button("Boulder", ED_BTN_DEFAULT)) ws_spawn_item(ctx, ED_WC_PROP, PROP_BOULDER);
        if (ed_ui_button("Arch",    ED_BTN_DEFAULT)) ws_spawn_item(ctx, ED_WC_PROP, PROP_ARCH);
        if (ed_ui_button("Stone",   ED_BTN_DEFAULT)) ws_spawn_item(ctx, ED_WC_PROP, PROP_STONE);
        if (ed_ui_button("Target",  ED_BTN_DEFAULT)) ws_spawn_item(ctx, ED_WC_PROP, PROP_TARGET);
        ed_ui_row_end();

        ed_ui_label("Platforms", ED_FONT_UI_SM, ED_COL_TEXT_SECONDARY);
        ed_ui_row_begin(4, kW4);
        if (ed_ui_button("Watchtower", ED_BTN_DEFAULT)) ws_spawn_item(ctx, ED_WC_PLATFORM, PLAT_TOWER);
        if (ed_ui_button("Step",       ED_BTN_DEFAULT)) ws_spawn_item(ctx, ED_WC_PLATFORM, PLAT_STEP);
        if (ed_ui_button("Sky-Bridge", ED_BTN_DEFAULT)) ws_spawn_item(ctx, ED_WC_PLATFORM, PLAT_BRIDGE);
        if (ed_ui_button("Jump-Pad",   ED_BTN_DEFAULT)) ws_spawn_item(ctx, ED_WC_PLATFORM, PLAT_JUMPPAD);
        ed_ui_row_end();

        ed_ui_label("World", ED_FONT_UI_SM, ED_COL_TEXT_SECONDARY);
        ed_ui_row_begin(5, kW5);
        if (ed_ui_button("Shrine",  ED_BTN_DEFAULT)) ws_spawn_item(ctx, ED_WC_SHRINE, 0u);
        if (ed_ui_button("Relic",   ED_BTN_DEFAULT)) ws_spawn_item(ctx, ED_WC_RELIC, 0u);
        if (ed_ui_button("Light",   ED_BTN_DEFAULT)) ws_spawn_item(ctx, ED_WC_LIGHT, 0u);
        if (ed_ui_button("Emitter", ED_BTN_DEFAULT)) ws_spawn_item(ctx, ED_WC_EMITTER, 0u);
        if (ed_ui_button("Spawner", ED_BTN_DEFAULT)) ws_spawn_item(ctx, ED_WC_SPAWNER, 0u);
        ed_ui_row_end();
        ed_ui_panel_end();
        return;
    }

    /* Slim floating asset palette bar at bottom of vp_pt */
    EdRect r = g_ws.palette_rect;
    if (r.w < 200.0f) return;
    ed_ui_draw_rect(r, ED_UI_RAD_CARD, ED_COL_DOCK_BG, ED_COL_BORDER, 1.0f);

    const float pad = 4.0f, gap = 3.0f;
    const float bh = r.h - pad * 2.0f;
    const float by = r.y + pad;
    const char *const kCats[3] = { "Props", "Plats", "World" };
    const int n_items = (g_ws.palette_tab == 0) ? 6 : ((g_ws.palette_tab == 1) ? 4 : 5);
    const int total = 3 + n_items;
    float bw = (r.w - pad * 2.0f - gap * (float)(total - 1)) / (float)total;
    float x = r.x + pad;

    ed_ui_push_id_str("ws_w_pal");
    for (int i = 0; i < 3; ++i) {
        EdRect br = { x, by, bw, bh };
        ed_ui_push_id_u64((uint64_t)i);
        if (ed_ui_button_at(br, kCats[i], (g_ws.palette_tab == i) ? ED_BTN_PRIMARY : ED_BTN_GHOST)) {
            g_ws.palette_tab = i;
        }
        ed_ui_pop_id();
        x += bw + gap;
    }

    typedef struct { const char *lbl; EdWorldCat cat; uint32_t sub; } PalItem;
    static const PalItem kP0[6] = {
        { "+Pine", ED_WC_PROP, PROP_PINE }, { "+Birch", ED_WC_PROP, PROP_AUTUMN },
        { "+Rock", ED_WC_PROP, PROP_BOULDER }, { "+Arch", ED_WC_PROP, PROP_ARCH },
        { "+Stone", ED_WC_PROP, PROP_STONE }, { "+Target", ED_WC_PROP, PROP_TARGET }
    };
    static const PalItem kP1[4] = {
        { "+Tower", ED_WC_PLATFORM, PLAT_TOWER }, { "+Step", ED_WC_PLATFORM, PLAT_STEP },
        { "+Bridge", ED_WC_PLATFORM, PLAT_BRIDGE }, { "+Pad", ED_WC_PLATFORM, PLAT_JUMPPAD }
    };
    static const PalItem kP2[5] = {
        { "+Shrine", ED_WC_SHRINE, 0u }, { "+Relic", ED_WC_RELIC, 0u },
        { "+Light", ED_WC_LIGHT, 0u }, { "+VFX", ED_WC_EMITTER, 0u },
        { "+Spawn", ED_WC_SPAWNER, 0u }
    };
    const PalItem *items = (g_ws.palette_tab == 0) ? kP0 : ((g_ws.palette_tab == 1) ? kP1 : kP2);
    for (int i = 0; i < n_items; ++i) {
        EdRect br = { x, by, bw, bh };
        ed_ui_push_id_u64(100ULL + (uint64_t)i);
        if (ed_ui_button_at(br, items[i].lbl, ED_BTN_DEFAULT)) {
            ws_spawn_item(ctx, items[i].cat, items[i].sub);
        }
        ed_ui_pop_id();
        x += bw + gap;
    }
    ed_ui_pop_id();
}

/* -------------------------------------------------------------------------- */
/* 8. Public Workspace Entry Points (ed_core.h §7)                            */
/* -------------------------------------------------------------------------- */

EdTerrain *ed_ws_world_get_terrain(void) {
    return g_ws.initialized ? &g_ws.terrain : NULL;
}

void ed_ws_world_init(EdHostBridge *host) {
    if (g_ws.initialized) ed_ws_world_shutdown();
    memset(&g_ws, 0, sizeof(g_ws));
    g_ws.last_host  = host;
    g_ws.filter_cat = -1;
    g_ws.tod_hours  = 17.6f;
    snprintf(g_ws.active_level_file, sizeof(g_ws.active_level_file), "valley.json");
    g_ws_loaded_root = nil;
    g_default_plats_captured = false;
    g_default_plat_count = 0u;
    (void)ed_terrain_init(&g_ws.terrain, 1337u);
    g_prefabs_inited  = false;
    g_prefabs_scanned = false;
    g_assets_inited   = false;
    g_assets_scanned  = false;
    g_world_gen_inited = false;
    g_level_doctor_inited = false;
    g_light_rig_inited = false;
    ed_undo_register_domain(ED_DOM_LEVEL, ws_undo_apply, NULL);
    g_ws.initialized = true;
}

void ed_ws_world_shutdown(void) {
    if (!g_ws.initialized) return;
    free(g_ws.drag_before);
    g_ws.drag_before = NULL;
    ed_terrain_shutdown(&g_ws.terrain);
    g_prefabs_inited  = false;
    g_prefabs_scanned = false;
    g_assets_inited   = false;
    g_assets_scanned  = false;
    g_world_gen_inited = false;
    g_level_doctor_inited = false;
    g_spline_inited = false;
    g_light_rig_inited = false;
    g_ws_loaded_root = nil;
    g_default_plats_captured = false;
    g_default_plat_count = 0u;
    memset(&g_ws, 0, sizeof(g_ws));
}

void ed_ws_world_open_lights(void) {
    if (!g_ws.initialized) ed_ws_world_init(NULL);
    g_ws.brush_active = false;
    g_ws.right_tab = 1;
    g_ws.sky_sub_tab = 1;
    ws_ensure_light_rig();
}

EdLightRig *ed_ws_world_get_light_rig(void) {
    return g_light_rig_inited ? &g_light_rig : NULL;
}

void ed_ws_world_open_gen(void) {
    if (!g_ws.initialized) ed_ws_world_init(NULL);
    g_ws.right_tab = 2;
    g_ws.brush_tab = 1;
    g_ws.gen_sub_tab = 0;
    ws_ensure_world_gen(g_ws.last_doc);
}

void ed_ws_world_open_doctor(void) {
    if (!g_ws.initialized) ed_ws_world_init(NULL);
    g_ws.brush_active = false;
    g_ws.right_tab = 3;
    ws_ensure_level_doctor();
}

void ed_ws_world_open_spline(void) {
    if (!g_ws.initialized) ed_ws_world_init(NULL);
    g_ws.brush_active = false;
    g_ws.right_tab = 2;
    g_ws.brush_tab = 1;
    g_ws.gen_sub_tab = 1;
    ws_ensure_spline();
}

void ed_ws_world_apply_spline_preset(int preset) {
    ws_ensure_spline();
    if (preset < 0 || preset >= (int)ED_SPLINE_PRESET_COUNT) preset = (int)ED_SPLINE_PRESET_AVENUE;
    if (g_spline.count == 0u) {
        (void)ed_spline_add(&g_spline, "Avenue");
    }
    EdSpline *sp = ed_spline_get_active(&g_spline);
    if (!sp) return;
    (void)ed_spline_apply_preset(sp, (EdSplinePreset)preset,
                                 0.0f, bow_terrain_height(0.0f, 0.0f), 0.0f,
                                 ws_spline_terrain_fn, NULL);
    g_spline.show_preview     = true;
    g_spline.show_handles     = true;
    g_spline.show_ghost_ticks = true;
}

void ed_ws_world_set_left_tab(int tab) {
    if (tab < 0) tab = 0;
    if (tab > 3) tab = 3;
    g_ws.left_tab = tab;
}

void ed_ws_world_enter(EdWsCtx *ctx) {
    if (!g_ws.initialized) ed_ws_world_init(ctx ? ctx->host : NULL);
    if (!ctx) return;
    g_ws.last_host = ctx->host;
    g_ws.last_doc  = ctx->doc;
    if (ctx->doc) {
        ws_ensure_uids(ctx->doc);
        (void)ws_active_mood(ctx->doc);
        if (!g_ws.doc_synced_once) {
            if (ctx->doc->terrain_delta || ctx->doc->splat_rgba) {
                ed_terrain_pull_from_doc(&g_ws.terrain, ctx->doc);
            }
            g_ws.doc_synced_once = true;
        }
        ws_sel_revalidate(ctx->doc, ctx->sel);
    }
    if (ctx->dock) {
        /* Slim floating palette keeps viewport tall at 1280x720 (SYNTHESIS §5.1). */
        ctx->dock->has_bottom = false;
    }
}

void ed_ws_world_leave(EdWsCtx *ctx) {
    if (!g_ws.initialized) return;
    if (g_ws.terrain.stroke_active) {
        ed_terrain_stroke_end(&g_ws.terrain, ctx ? ctx->doc : g_ws.last_doc,
                              ctx ? ctx->host : g_ws.last_host);
    }
    if (g_ws.gizmo_dragging || g_ws.insp_dragging) {
        ws_drag_commit(ctx ? ctx->doc : g_ws.last_doc,
                       ctx ? ctx->host : g_ws.last_host, 0ULL);
        g_ws.gizmo_dragging = false;
        g_ws.insp_dragging  = false;
    }
    g_ws.brush_gpu.flags = 0u;
}

void ed_ws_world_draw(EdWsCtx *ctx) {
    if (!ctx) return;
    if (!g_ws.initialized) ed_ws_world_init(ctx->host);
    g_ws.last_host = ctx->host;
    g_ws.last_doc  = ctx->doc;

    EdDocument *doc = ctx->doc;
    const EdInput *in = ctx->in;
    if (doc) {
        ws_ensure_uids(doc);
        if (!g_ws.doc_synced_once) {
            if (doc->terrain_delta || doc->splat_rgba) {
                ed_terrain_pull_from_doc(&g_ws.terrain, doc);
            }
            g_ws.doc_synced_once = true;
        }
        /* Accept external selection set by ed_core (e.g. --editor-shot world). */
        if (ctx->sel && ctx->sel->kind != ED_SEL_NONE && g_ws.sel_count == 0u) {
            EdWorldCat ec = ED_WC_COUNT;
            if (ctx->sel->kind == ED_SEL_PROP)     ec = ED_WC_PROP;
            if (ctx->sel->kind == ED_SEL_PLATFORM) ec = ED_WC_PLATFORM;
            if (ctx->sel->kind == ED_SEL_SHRINE)   ec = ED_WC_SHRINE;
            if (ctx->sel->kind == ED_SEL_SPAWNER)  ec = ED_WC_SPAWNER;
            if (ec != ED_WC_COUNT) {
                uint64_t u = ws_item_uid(doc, ec, ctx->sel->index);
                if (u != 0ULL) ws_sel_set_single(ec, ctx->sel->index, u, ctx->sel);
            }
        }
        ws_sel_revalidate(doc, ctx->sel);
    }

    /* Tick enabled VFX emitters gently when host provides spawn_vfx_hero. */
    if (ctx->host && ctx->host->spawn_vfx_hero && ctx->dt > 0.0f) {
        float dt = ws_clampf(ctx->dt, 0.0f, 0.1f);
        for (uint32_t i = 0; i < g_ws.emitter_count; ++i) {
            EdWorldEmitter *em = &g_ws.emitters[i];
            if ((em->flags & 1u) == 0u || em->interval_s <= 0.05f) continue;
            em->accum_s += dt;
            if (em->accum_s >= em->interval_s) {
                em->accum_s = 0.0f;
                ctx->host->spawn_vfx_hero(ctx->host->user, em->fx_id,
                                          em->pos_s, em->dir, em->pos_s[3]);
            }
        }
    }

    ws_compute_floating_rects(ctx);
    bool over_float = false;
    if (in) {
        over_float = ed_ui_rect_contains(g_ws.toolbar_rect, in->mx, in->my) ||
                     ed_ui_rect_contains(g_ws.palette_rect, in->mx, in->my);
    }
    bool vp_hit = ctx->allow_vp_hit && !over_float && in &&
                  ed_ui_rect_contains(ctx->vp_pt, in->mx, in->my);

    /* 3D Interaction: Brush mode vs Gizmo + Picking */
    if (g_ws.brush_active && !ctx->game_view) {
        bool shift_m = in && ((in->mods & ED_MOD_SHIFT) != 0u);
        bool ctrl_m  = in && ((in->mods & ED_MOD_CTRL)  != 0u);
        bool opt_m   = in && ((in->mods & ED_MOD_OPT)   != 0u);
        bool rmb     = in && ((in->buttons & ED_MB_RIGHT) != 0u);

        bool got_hit = false;
        if (ctx->gframe) {
            if (in && ed_ui_rect_contains(ctx->vp_pt, in->mx, in->my)) {
                EdRay ray = ed_gizmo_ray_from_pt(ctx->gframe, in->mx, in->my);
                got_hit = ed_terrain_raycast(&g_ws.terrain, &ray, 420.0f, g_ws.hover_hit, NULL);
            } else if (!g_ws.has_hover_hit && ctx->vp_pt.w > 1.0f && ctx->vp_pt.h > 1.0f) {
                /* Fallback to viewport center for headless --editor-shot world_brush. */
                float cx = ctx->vp_pt.x + ctx->vp_pt.w * 0.5f;
                float cy = ctx->vp_pt.y + ctx->vp_pt.h * 0.58f;
                EdRay ray = ed_gizmo_ray_from_pt(ctx->gframe, cx, cy);
                got_hit = ed_terrain_raycast(&g_ws.terrain, &ray, 420.0f, g_ws.hover_hit, NULL);
            }
        }
        if (got_hit) g_ws.has_hover_hit = true;

        bool invert = (g_ws.terrain.params.tool == ED_BRUSH_SCULPT) ? ctrl_m : shift_m;
        g_ws.hover_inverted = invert;

        if (in && vp_hit && got_hit && !opt_m && !rmb && (in->pressed & ED_MB_LEFT)) {
            if (g_ws.terrain.params.tool == ED_BRUSH_PAINT && ctrl_m) {
                /* Eyedropper swatch */
                g_ws.terrain.params.swatch = ed_terrain_sample_splat_dominant(
                    &g_ws.terrain, g_ws.hover_hit[0], g_ws.hover_hit[2], NULL);
                ed_ui_toast(ED_TOAST_INFO, "Sampled %s",
                            ed_terrain_swatch_info(g_ws.terrain.params.swatch)->name);
            } else {
                ed_terrain_stroke_begin(&g_ws.terrain, doc, g_ws.hover_hit, ctrl_m, shift_m);
            }
        }
        if (g_ws.terrain.stroke_active) {
            if (!in || in->focus_lost || (in->released & ED_MB_LEFT) || !(in->buttons & ED_MB_LEFT)) {
                (void)ed_terrain_stroke_end(&g_ws.terrain, doc, ctx->host);
            } else if (got_hit) {
                ed_terrain_stroke_update(&g_ws.terrain, doc, ctx->host,
                                         g_ws.hover_hit, ctx->dt, ctrl_m, shift_m);
            }
        }

        ed_terrain_fill_brush_gpu(&g_ws.terrain, g_ws.has_hover_hit,
                                  g_ws.hover_hit, invert, &g_ws.brush_gpu);
        if (g_ws.has_hover_hit) {
            float n[4];
            ed_terrain_sample_normal(&g_ws.terrain, g_ws.hover_hit[0], g_ws.hover_hit[2], n);
            float tip[4] = {
                g_ws.hover_hit[0] + n[0] * 1.6f,
                g_ws.hover_hit[1] + n[1] * 1.6f,
                g_ws.hover_hit[2] + n[2] * 1.6f, 1.0f
            };
            ed_gizmo_line(g_ws.hover_hit, tip, g_ws.brush_gpu.col_inner, 1.75f, false);
        }
    } else {
        g_ws.brush_gpu.flags = 0u;
        if (g_ws.terrain.stroke_active) {
            (void)ed_terrain_stroke_end(&g_ws.terrain, doc, ctx->host);
        }

        bool gizmo_busy = false;
        bool lights_tab = (!ctx->game_view && g_ws.right_tab == 1 && g_ws.sky_sub_tab == 1);
        if (lights_tab && ctx->gizmo && ctx->gframe && in) {
            ws_ensure_light_rig();
            uint32_t lact = ed_light_rig_manipulate_3d(&g_light_rig, ctx->gizmo,
                                                       ctx->gframe, in, vp_hit);
            gizmo_busy = (lact != ED_LIGHT_ACT_NONE) ||
                         ed_gizmo_is_hot(ctx->gizmo) || ed_gizmo_is_active(ctx->gizmo);
        }
        if (!lights_tab && !ctx->game_view && doc && ctx->gizmo && g_ws.sel_count > 0u &&
            ctx->gizmo->tool != ED_TOOL_SELECT) {
            float pivot[4] = { 0, 0, 0, 1 };
            float pyaw = 0.0f;
            if (ctx->gizmo->pivot == ED_PIVOT_CENTER && g_ws.sel_count > 1u) {
                uint32_t cnt = 0u;
                for (uint32_t i = 0; i < g_ws.sel_count; ++i) {
                    float ip[4];
                    if (ws_item_pose(doc, g_ws.sel[i], ip, NULL, NULL, NULL)) {
                        pivot[0] += ip[0]; pivot[1] += ip[1]; pivot[2] += ip[2];
                        cnt++;
                    }
                }
                if (cnt > 0u) {
                    pivot[0] /= (float)cnt; pivot[1] /= (float)cnt; pivot[2] /= (float)cnt;
                }
            } else {
                (void)ws_item_pose(doc, g_ws.sel[0], pivot, &pyaw, NULL, NULL);
            }
            float pq[4];
            ws_quat_from_yaw((ctx->gizmo->space == ED_SPACE_LOCAL) ? pyaw : 0.0f, pq);
            ctx->gizmo->non_uniform_scale = (g_ws.sel[0].cat == ED_WC_PLATFORM);

            EdGizmoDelta gd = ed_gizmo_manipulate(ctx->gizmo, in, pivot, pq, vp_hit);
            if (gd.events & ED_GEV_CLONE_REQ) {
                ws_drag_begin(doc, ws_sel_mask(), "Clone & Move");
                ws_duplicate_selection(ctx, 0.0f, 0.0f, false);
                g_ws.gizmo_dragging = true;
            } else if (gd.events & ED_GEV_STARTED) {
                ws_drag_begin(doc, ws_sel_mask(), "Transform");
                g_ws.gizmo_dragging = true;
            }
            if (gd.events & ED_GEV_CHANGED) {
                for (uint32_t i = 0; i < g_ws.sel_count; ++i) {
                    ws_apply_delta_to_item(doc, g_ws.sel[i], pivot, &gd);
                }
                ws_sync_host(ctx->host, doc, ws_sel_mask(), false);
            }
            if (gd.events & ED_GEV_CANCELLED) {
                ws_drag_cancel(doc, ctx->host, ctx->sel);
                g_ws.gizmo_dragging = false;
            } else if (gd.events & ED_GEV_COMMITTED) {
                ws_drag_commit(doc, ctx->host, 0ULL);
                g_ws.gizmo_dragging = false;
            }
            gizmo_busy = ed_gizmo_is_hot(ctx->gizmo) || ed_gizmo_is_active(ctx->gizmo) ||
                         (gd.events != ED_GEV_NONE);
        }

        /* 3D Spline Scatter preview & draggable control-point handles */
        if (!ctx->game_view && g_spline_inited && g_spline.show_preview && g_spline.count > 0u) {
            bool sp_tab = (g_ws.right_tab == 2 && g_ws.gen_sub_tab == 1);
            EdSplineCallbacks scbs = ws_make_spline_cbs(ctx);
            if (ed_spline_draw_preview(&g_spline, in, sp_tab && vp_hit && !gizmo_busy, &scbs)) {
                gizmo_busy = true;
            }
        }

        /* 3D click picking */
        if (doc && ctx->gframe && in && vp_hit && !gizmo_busy &&
            (in->pressed & ED_MB_LEFT) && !(in->mods & ED_MOD_OPT) &&
            !(in->buttons & ED_MB_RIGHT)) {
            EdRay ray = ed_gizmo_ray_from_pt(ctx->gframe, in->mx, in->my);
            EdWorldItemRef hit = {0};
            bool multi = (in->mods & (ED_MOD_SHIFT | ED_MOD_CMD)) != 0u;
            if (ws_pick_scene(doc, &ray, &hit)) {
                if (multi) ws_sel_toggle(hit.cat, hit.index, hit.uid, ctx->sel);
                else       ws_sel_set_single(hit.cat, hit.index, hit.uid, ctx->sel);
            } else if (!multi) {
                ws_sel_clear(ctx->sel);
            }
        }
    }

    if (!ctx->game_view) {
        if (g_ws.brush_active && g_spline_inited && g_spline.show_preview && g_spline.count > 0u) {
            EdSplineCallbacks scbs = ws_make_spline_cbs(ctx);
            (void)ed_spline_draw_preview(&g_spline, NULL, false, &scbs);
        }
        ws_draw_3d_overlays(doc);
        if (!g_ws.brush_active && g_ws.right_tab == 1 && g_ws.sky_sub_tab == 1) {
            ws_ensure_light_rig();
            float studio_origin[4] = { 0.0f, 1.0f, 0.0f, 1.0f };
            if (ctx->cam) {
                studio_origin[0] = ctx->cam->pivot[0];
                studio_origin[1] = ctx->cam->pivot[1];
                studio_origin[2] = ctx->cam->pivot[2];
            }
            ed_light_rig_draw_3d(&g_light_rig, ctx->gframe, (float)ctx->now_s,
                                 g_light_rig.active_tab == ED_LIGHT_TAB_STUDIO,
                                 studio_origin);
        }
        ws_draw_left_dock(ctx);
        ws_draw_right_dock(ctx);
        ws_draw_floating_toolbar(ctx);
        ws_draw_spawn_palette(ctx);
    }
}

bool ed_ws_world_handle_key(EdWsCtx *ctx, uint16_t key, uint32_t mods) {
    if (!ctx || !g_ws.initialized || !ctx->allow_kbd) return false;
    const bool rmb = ctx->in && ((ctx->in->buttons & ED_MB_RIGHT) != 0u);
    if (rmb) return false; /* reserve WASD/QE for flycam */

    if (key == ED_KEY_ESC && mods == ED_MOD_NONE) {
        if (g_ws.terrain.stroke_active) {
            ed_terrain_stroke_cancel(&g_ws.terrain, ctx->doc, ctx->host);
            return true;
        }
        if (g_ws.gizmo_dragging && ctx->gizmo) {
            ed_gizmo_cancel(ctx->gizmo);
            ws_drag_cancel(ctx->doc, ctx->host, ctx->sel);
            g_ws.gizmo_dragging = false;
            return true;
        }
        if (g_ws.sel_count > 0u) {
            ws_sel_clear(ctx->sel);
            return true;
        }
        return false;
    }

    const EdKeybindsState *kb = ed_core_keybinds();
    if (ed_keybinds_matches(kb, ED_KB_ED_BRUSH, key, mods)) {
        ed_ws_world_set_brush_active(!g_ws.brush_active);
        return true;
    }
    if (ctx->gizmo) {
        if (ed_keybinds_matches(kb, ED_KB_ED_SELECT, key, mods)) { g_ws.brush_active = false; ctx->gizmo->tool = ED_TOOL_SELECT; return true; }
        if (ed_keybinds_matches(kb, ED_KB_ED_MOVE,   key, mods)) { g_ws.brush_active = false; ctx->gizmo->tool = ED_TOOL_MOVE;   return true; }
        if (ed_keybinds_matches(kb, ED_KB_ED_ROTATE, key, mods)) { g_ws.brush_active = false; ctx->gizmo->tool = ED_TOOL_ROTATE; return true; }
        if (ed_keybinds_matches(kb, ED_KB_ED_SCALE,  key, mods)) { g_ws.brush_active = false; ctx->gizmo->tool = ED_TOOL_SCALE;  return true; }
    }

    if (mods == ED_MOD_CMD) {
        if (key == ED_KEY_D)    { ws_duplicate_selection(ctx, 2.0f, 2.0f, true); return true; }
        if (key == ED_KEY_DOWN) { ws_snap_selection_to_ground(ctx); return true; }
        if (key == ED_KEY_G)    { ws_group_selected_props(ctx); return true; }
        return false;
    }

    if (mods == ED_MOD_SHIFT) {
        if (g_ws.brush_active && key == ED_KEY_LBRACKET) {
            g_ws.terrain.params.strength = ws_clampf(g_ws.terrain.params.strength - 0.1f, 0.0f, 1.0f);
            return true;
        }
        if (g_ws.brush_active && key == ED_KEY_RBRACKET) {
            g_ws.terrain.params.strength = ws_clampf(g_ws.terrain.params.strength + 0.1f, 0.0f, 1.0f);
            return true;
        }
        return false;
    }

    if (mods != ED_MOD_NONE) return false;

    switch (key) {
        case ED_KEY_1:
            if (g_ws.brush_active) { g_ws.terrain.params.tool = ED_BRUSH_SCULPT; return true; }
            break;
        case ED_KEY_2:
            if (g_ws.brush_active) { g_ws.terrain.params.tool = ED_BRUSH_PAINT; return true; }
            break;
        case ED_KEY_3:
            if (g_ws.brush_active) { g_ws.terrain.params.tool = ED_BRUSH_SCATTER; return true; }
            break;
        case ED_KEY_LBRACKET:
            if (g_ws.brush_active) {
                float mn = (g_ws.terrain.params.tool == ED_BRUSH_SCULPT) ? 2.0f : 0.8f;
                g_ws.terrain.params.radius_m = ws_clampf(g_ws.terrain.params.radius_m * 0.85f, mn, 45.0f);
            } else if (ctx->gizmo) {
                ctx->gizmo->snap_move = ws_clampf(ctx->gizmo->snap_move * 0.5f, 0.05f, 20.0f);
            }
            return true;
        case ED_KEY_RBRACKET:
            if (g_ws.brush_active) {
                g_ws.terrain.params.radius_m = ws_clampf(g_ws.terrain.params.radius_m * 1.18f, 0.8f, 45.0f);
            } else if (ctx->gizmo) {
                ctx->gizmo->snap_move = ws_clampf(ctx->gizmo->snap_move * 2.0f, 0.05f, 20.0f);
            }
            return true;
        case ED_KEY_X:
        case ED_KEY_DELETE:
        case ED_KEY_BACKSPACE:
            if (g_ws.sel_count > 0u) { ws_delete_selection(ctx); return true; }
            break;
        case ED_KEY_END_VK:
            if (g_ws.sel_count > 0u) { ws_snap_selection_to_ground(ctx); return true; }
            break;
        case ED_KEY_F:
            if (g_ws.sel_count > 0u) { ws_focus_selection(ctx); return true; }
            break;
        default:
            break;
    }
    return false;
}

void ed_ws_world_get_brush_gpu(EdTerrainBrushGpu *out) {
    if (!out) return;
    if (!g_ws.initialized || !g_ws.brush_active) {
        memset(out, 0, sizeof(*out));
        return;
    }
    *out = g_ws.brush_gpu;
}

void ed_ws_world_set_brush_active(bool active) {
    if (!g_ws.initialized) ed_ws_world_init(NULL);
    if (!active && g_ws.terrain.stroke_active) {
        (void)ed_terrain_stroke_end(&g_ws.terrain, g_ws.last_doc, g_ws.last_host);
    }
    g_ws.brush_active = active;
    if (active) {
        g_ws.brush_tab = 0;
        g_ws.terrain.params.show_contours = true;
        if (!g_ws.has_hover_hit) {
            g_ws.hover_hit[0] = 0.0f;
            g_ws.hover_hit[2] = -14.0f;
            g_ws.hover_hit[1] = ed_terrain_sample_height(&g_ws.terrain, 0.0f, -14.0f);
            g_ws.hover_hit[3] = 1.0f;
            ed_terrain_fill_brush_gpu(&g_ws.terrain, true, g_ws.hover_hit, false, &g_ws.brush_gpu);
        }
    } else {
        g_ws.brush_gpu.flags = 0u;
    }
}

/* -------------------------------------------------------------------------- */
/* 9. Atomic Save / Load of valley.json (+ valley.hmap / valley.splat)        */
/* -------------------------------------------------------------------------- */

static NSString *ws_levels_dir(const EdHostBridge *host) {
    if (host && host->assets_dir && host->assets_dir[0]) {
        return [[NSString stringWithUTF8String:host->assets_dir] stringByAppendingPathComponent:@"levels"];
    }
    if (host && host->root_dir && host->root_dir[0]) {
        return [[NSString stringWithUTF8String:host->root_dir] stringByAppendingPathComponent:@"assets/levels"];
    }
    return @"assets/levels";
}

static NSString *ws_backup_dir(const EdHostBridge *host) {
    if (host && host->build_dir && host->build_dir[0]) {
        return [[NSString stringWithUTF8String:host->build_dir] stringByAppendingPathComponent:@".backups"];
    }
    return nil;
}

static inline NSNumber *ws_nf(float v) {
    return @(isfinite(v) ? (double)v : 0.0);
}

static inline NSString *ws_uid_str(uint64_t u) {
    return [NSString stringWithFormat:@"0x%016llx", (unsigned long long)u];
}

static uint64_t ws_parse_uid(id obj) {
    if ([obj isKindOfClass:[NSString class]]) {
        const char *s = [(NSString *)obj UTF8String];
        return s ? (uint64_t)strtoull(s, NULL, 0) : 0ULL;
    }
    if ([obj isKindOfClass:[NSNumber class]]) {
        return [(NSNumber *)obj unsignedLongLongValue];
    }
    return 0ULL;
}

static float ws_jf(NSDictionary *d, NSString *k, float def) {
    id v = d[k];
    if ([v isKindOfClass:[NSNumber class]]) {
        float f = [(NSNumber *)v floatValue];
        return isfinite(f) ? f : def;
    }
    return def;
}

static uint32_t ws_ju(NSDictionary *d, NSString *k, uint32_t def) {
    id v = d[k];
    return [v isKindOfClass:[NSNumber class]] ? [(NSNumber *)v unsignedIntValue] : def;
}

bool ed_ws_world_save(EdHostBridge *host, const EdDocument *doc, bool full_fsync) {
    if (!doc) return false;
    if (!g_ws.initialized) ed_ws_world_init(host);

    @autoreleasepool {
        NSString *raw_dir = ws_levels_dir(host);
        const char *active_c = g_ws.active_level_file[0] ? g_ws.active_level_file : "valley.json";
        NSString *fname = [[NSString stringWithUTF8String:active_c] lastPathComponent];
        if (!fname.length) fname = @"valley.json";
        NSString *stem = [fname stringByDeletingPathExtension];
        if (!stem.length) stem = @"valley";

        char write_dir_c[1024];
        ed_core_resolve_write_path(raw_dir.UTF8String, write_dir_c, sizeof(write_dir_c));
        NSString *dir = [NSString stringWithUTF8String:write_dir_c] ?: raw_dir;
        NSError *fm_err = nil;
        [[NSFileManager defaultManager] createDirectoryAtPath:dir
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:&fm_err];
        NSString *bak = ws_backup_dir(host);
        char bak_buf[1024] = {0};
        const char *bak_c = NULL;
        if (bak && bak.UTF8String) {
            ed_core_resolve_write_path(bak.UTF8String, bak_buf, sizeof(bak_buf));
            bak_c = bak_buf;
        }
        char err[128] = {0};

        /* Merge edited keys onto the existing level dictionary so all game-data
         * keys (anchors, bounds, dawn_army_tiers, lore_monoliths, meadow_targets,
         * onboarding_lanterns, palette, shrine_nodes, spawn, spawn_zones,
         * tower_braziers, updrafts, zones, id, name, ...) are preserved. */
        NSMutableDictionary *root = nil;
        if (g_ws_loaded_root) {
            root = [g_ws_loaded_root mutableCopy];
        } else {
            NSString *raw_jp = [raw_dir stringByAppendingPathComponent:fname];
            char read_jp[1024];
            ed_core_resolve_read_path(raw_jp.UTF8String, read_jp, sizeof(read_jp));
            uint8_t *eraw = NULL;
            size_t elen = 0u;
            if (ed_persist_read_file(read_jp, &eraw, &elen) && eraw && elen > 0u) {
                NSData *ed = [NSData dataWithBytesNoCopy:eraw length:elen freeWhenDone:YES];
                id eobj = [NSJSONSerialization JSONObjectWithData:ed options:0 error:nil];
                if ([eobj isKindOfClass:[NSDictionary class]]) {
                    root = [(NSDictionary *)eobj mutableCopy];
                }
            } else {
                free(eraw);
            }
        }
        if (!root) root = [NSMutableDictionary dictionary];
        root[@"schema"]    = @1;
        root[@"base_seed"] = @(doc->base_seed);
        root[@"next_uid"]  = ws_uid_str(doc->next_uid);

        if (ed_terrain_has_delta(&g_ws.terrain)) {
            NSString *hname = [stem stringByAppendingPathExtension:@"hmap"];
            NSString *hp = [dir stringByAppendingPathComponent:hname];
            if (ed_terrain_save_hmap(&g_ws.terrain, hp.UTF8String, doc->base_seed,
                                     full_fsync, bak_c, err, sizeof(err))) {
                root[@"hmap"] = hname;
            } else {
                snprintf(g_ws.status_msg, sizeof(g_ws.status_msg), "hmap err: %s", err);
                ed_ui_toast(ED_TOAST_ERR, "Save hmap failed: %s", err);
                return false;
            }
        }
        if (ed_terrain_has_splat(&g_ws.terrain)) {
            NSString *sname = [stem stringByAppendingPathExtension:@"splat"];
            NSString *sp = [dir stringByAppendingPathComponent:sname];
            if (ed_terrain_save_splat(&g_ws.terrain, sp.UTF8String, doc->base_seed,
                                      full_fsync, bak_c, err, sizeof(err))) {
                root[@"splat"] = sname;
            } else {
                snprintf(g_ws.status_msg, sizeof(g_ws.status_msg), "splat err: %s", err);
                ed_ui_toast(ED_TOAST_ERR, "Save splat failed: %s", err);
                return false;
            }
        }

        NSMutableArray *props = [NSMutableArray arrayWithCapacity:doc->prop_count];
        for (uint32_t i = 0; i < doc->prop_count && i < ED_MAX_PROPS; ++i) {
            const BowProp *p = &doc->props[i];
            [props addObject:@{
                @"uid": ws_uid_str(doc->prop_uids[i]),
                @"group": ws_uid_str(doc->prop_groups[i]),
                @"x": ws_nf(p->x), @"y": ws_nf(p->y), @"z": ws_nf(p->z),
                @"scale": ws_nf(p->scale), @"yaw": ws_nf(p->yaw),
                @"kind": @(p->kind), @"tint": ws_nf(p->tint), @"radius": ws_nf(p->radius)
            }];
        }
        root[@"props"] = props;

        NSMutableArray *plats = [NSMutableArray arrayWithCapacity:doc->platform_count];
        for (uint32_t i = 0; i < doc->platform_count && i < BOW_MAX_PLATFORMS; ++i) {
            const BowPlatform *p = &doc->platforms[i];
            [plats addObject:@{
                @"uid": ws_uid_str(doc->platform_uids[i]),
                @"cx": ws_nf(p->cx), @"top_y": ws_nf(p->top_y), @"cz": ws_nf(p->cz),
                @"base_y": ws_nf(p->base_y), @"hx": ws_nf(p->hx), @"hz": ws_nf(p->hz),
                @"deck_thick": ws_nf(p->deck_thick), @"kind": @(p->kind),
                @"launch_vy": ws_nf(p->launch_vy), @"nudge_x": ws_nf(p->nudge_x),
                @"nudge_z": ws_nf(p->nudge_z), @"flags": @(p->flags)
            }];
        }
        root[@"platforms"] = plats;

        NSMutableArray *shrines = [NSMutableArray arrayWithCapacity:doc->shrine_count];
        for (uint32_t i = 0; i < doc->shrine_count && i < ED_MAX_SHRINES; ++i) {
            const BowEdShrine *s = &doc->shrines[i];
            [shrines addObject:@{
                @"uid": ws_uid_str(doc->shrine_uids[i]),
                @"x": ws_nf(s->x), @"y": ws_nf(s->y), @"z": ws_nf(s->z), @"yaw": ws_nf(s->yaw),
                @"radius": ws_nf(s->radius), @"param0": ws_nf(s->param0),
                @"kind": @(s->kind), @"flags": @(s->flags)
            }];
        }
        root[@"shrines"] = shrines;

        NSMutableArray *spawners = [NSMutableArray arrayWithCapacity:doc->spawner_count];
        for (uint32_t i = 0; i < doc->spawner_count && i < ED_MAX_SPAWNERS; ++i) {
            const EdSpawner *s = &doc->spawners[i];
            [spawners addObject:@{
                @"uid": ws_uid_str(s->uid),
                @"x": ws_nf(s->pos_r[0]), @"y": ws_nf(s->pos_r[1]), @"z": ws_nf(s->pos_r[2]),
                @"radius": ws_nf(s->pos_r[3]), @"arch_mask": @(s->arch_mask),
                @"count": @(s->count), @"interval_s": ws_nf(s->interval_s), @"flags": @(s->flags)
            }];
        }
        root[@"spawners"] = spawners;

        NSMutableArray *groups = [NSMutableArray arrayWithCapacity:doc->group_count];
        for (uint32_t i = 0; i < doc->group_count && i < ED_MAX_GROUPS; ++i) {
            const EdGroup *g = &doc->groups[i];
            [groups addObject:@{
                @"uid": ws_uid_str(g->uid), @"parent": ws_uid_str(g->parent_uid),
                @"name": [NSString stringWithUTF8String:g->name] ?: @"",
                @"depth": @(g->depth), @"collapsed": @(g->collapsed),
                @"hidden": @(g->hidden), @"locked": @(g->locked)
            }];
        }
        root[@"groups"] = groups;

        NSMutableArray *scat = [NSMutableArray arrayWithCapacity:doc->scatter_count];
        for (uint32_t i = 0; i < doc->scatter_count && i < ED_MAX_SCATTER; ++i) {
            const EdScatterInstGpu *s = &doc->scatter[i];
            [scat addObject:@[
                ws_nf(s->pos_scale[0]), ws_nf(s->pos_scale[1]),
                ws_nf(s->pos_scale[2]), ws_nf(s->pos_scale[3]),
                ws_nf(s->yaw_rad), ws_nf(s->tilt_x), ws_nf(s->tilt_z),
                @(s->kind_tint)
            ]];
        }
        root[@"scatter"] = scat;

        NSMutableArray *relics = [NSMutableArray arrayWithCapacity:g_ws.relic_count];
        for (uint32_t i = 0; i < g_ws.relic_count; ++i) {
            const EdWorldRelic *rl = &g_ws.relics[i];
            [relics addObject:@{
                @"uid": ws_uid_str(rl->uid),
                @"name": [NSString stringWithUTF8String:rl->name] ?: @"",
                @"x": ws_nf(rl->pos[0]), @"y": ws_nf(rl->pos[1]), @"z": ws_nf(rl->pos[2]),
                @"scale": ws_nf(rl->pos[3]), @"yaw": ws_nf(rl->yaw),
                @"kind": @(rl->kind), @"lore_id": @(rl->lore_id), @"flags": @(rl->flags)
            }];
        }
        root[@"relics"] = relics;

        NSMutableArray *lights = [NSMutableArray arrayWithCapacity:g_ws.light_count];
        for (uint32_t i = 0; i < g_ws.light_count; ++i) {
            const EdWorldLight *lt = &g_ws.lights[i];
            [lights addObject:@{
                @"uid": ws_uid_str(lt->uid),
                @"name": [NSString stringWithUTF8String:lt->name] ?: @"",
                @"x": ws_nf(lt->pos_r[0]), @"y": ws_nf(lt->pos_r[1]), @"z": ws_nf(lt->pos_r[2]),
                @"radius": ws_nf(lt->pos_r[3]),
                @"r": ws_nf(lt->color_i[0]), @"g": ws_nf(lt->color_i[1]),
                @"b": ws_nf(lt->color_i[2]), @"intensity": ws_nf(lt->color_i[3]),
                @"kind": @(lt->kind), @"flags": @(lt->flags)
            }];
        }
        root[@"lights"] = lights;

        NSMutableArray *emitters = [NSMutableArray arrayWithCapacity:g_ws.emitter_count];
        for (uint32_t i = 0; i < g_ws.emitter_count; ++i) {
            const EdWorldEmitter *em = &g_ws.emitters[i];
            [emitters addObject:@{
                @"uid": ws_uid_str(em->uid),
                @"name": [NSString stringWithUTF8String:em->name] ?: @"",
                @"x": ws_nf(em->pos_s[0]), @"y": ws_nf(em->pos_s[1]), @"z": ws_nf(em->pos_s[2]),
                @"scale": ws_nf(em->pos_s[3]),
                @"dx": ws_nf(em->dir[0]), @"dy": ws_nf(em->dir[1]), @"dz": ws_nf(em->dir[2]),
                @"fx_id": @(em->fx_id), @"interval_s": ws_nf(em->interval_s), @"flags": @(em->flags)
            }];
        }
        root[@"emitters"] = emitters;

        if (doc->mood_count > 0u) {
            uint32_t mi = doc->active_mood < doc->mood_count ? doc->active_mood : 0u;
            const BowEdMood *m = &doc->moods[mi];
            root[@"active_mood"] = @(mi);
            root[@"mood"] = @{
                @"sun_az_rad": ws_nf(m->sun_az_rad), @"sun_el_rad": ws_nf(m->sun_el_rad),
                @"sun_r": ws_nf(m->sun_r), @"sun_g": ws_nf(m->sun_g), @"sun_b": ws_nf(m->sun_b),
                @"sun_intensity": ws_nf(m->sun_intensity),
                @"turbidity": ws_nf(m->turbidity), @"cloud_cover": ws_nf(m->cloud_cover),
                @"zenith_r": ws_nf(m->zenith_r), @"zenith_g": ws_nf(m->zenith_g),
                @"zenith_b": ws_nf(m->zenith_b), @"star_vis": ws_nf(m->star_vis),
                @"horizon_r": ws_nf(m->horizon_r), @"horizon_g": ws_nf(m->horizon_g),
                @"horizon_b": ws_nf(m->horizon_b), @"venus_str": ws_nf(m->venus_str),
                @"fog_r": ws_nf(m->fog_r), @"fog_g": ws_nf(m->fog_g), @"fog_b": ws_nf(m->fog_b),
                @"fog_density": ws_nf(m->fog_density),
                @"fog_height_falloff": ws_nf(m->fog_height_falloff),
                @"vol_scatter": ws_nf(m->vol_scatter), @"gtao_str": ws_nf(m->gtao_str),
                @"water_tint": ws_nf(m->water_tint), @"exposure_ev": ws_nf(m->exposure_ev),
                @"bloom_str": ws_nf(m->bloom_str), @"wind_speed": ws_nf(m->wind_speed),
                @"wind_gust": ws_nf(m->wind_gust)
            };
        }

        NSError *jerr = nil;
        NSData *json = [NSJSONSerialization dataWithJSONObject:root
                                                       options:(NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys)
                                                         error:&jerr];
        if (!json) {
            snprintf(g_ws.status_msg, sizeof(g_ws.status_msg), "JSON encode failed");
            return false;
        }

        NSString *raw_jp = [raw_dir stringByAppendingPathComponent:fname];
        char write_jp[1024];
        ed_core_resolve_write_path(raw_jp.UTF8String, write_jp, sizeof(write_jp));
        bool ok = ed_persist_write_atomic(write_jp, json.bytes, (size_t)json.length,
                                          full_fsync, bak_c, err, sizeof(err));
        if (ok) {
            g_ws_loaded_root = [root mutableCopy];
            ed_undo_mark_saved(ED_DOM_LEVEL);
            snprintf(g_ws.status_msg, sizeof(g_ws.status_msg),
                     "Saved %s (%u props, %u plats)",
                     fname.UTF8String, doc->prop_count, doc->platform_count);
            ed_ui_toast(ED_TOAST_OK, "Saved %s", fname.UTF8String);
        } else {
            snprintf(g_ws.status_msg, sizeof(g_ws.status_msg), "Save err: %s", err);
            ed_ui_toast(ED_TOAST_ERR, "Save failed: %s", err);
        }
        return ok;
    }
}

static bool ws_load_level_impl(EdHostBridge *host, EdDocument *doc,
                               const char *filename, bool allow_direct_path);

bool ed_ws_world_load(EdHostBridge *host, EdDocument *doc) {
    return ed_ws_world_load_file(host, doc, "valley.json");
}

bool ed_ws_world_load_file(EdHostBridge *host, EdDocument *doc, const char *filename) {
    return ws_load_level_impl(host, doc, filename, false);
}

bool ed_ws_world_load_level_path(const char *path) {
    if (!path || !path[0]) return false;
    EdDocument *doc = ed_core_get_doc();
    if (!doc) return false;
    return ws_load_level_impl(g_ws.last_host, doc, path, true);
}

static bool ws_load_level_impl(EdHostBridge *host, EdDocument *doc,
                               const char *filename, bool allow_direct_path) {
    if (!doc) return false;
    if (!g_ws.initialized) ed_ws_world_init(host);
    if (host) g_ws.last_host = host;
    else host = g_ws.last_host;

    /* Snapshot built-in default platforms before any custom map replaces them. */
    ws_capture_default_platforms(host, doc);

    @autoreleasepool {
        const char *req = (filename && filename[0]) ? filename : "valley.json";
        NSString *req_ns = [NSString stringWithUTF8String:req];
        NSString *fname = [req_ns lastPathComponent];
        if (!fname.length) fname = @"valley.json";
        NSString *dir = ws_levels_dir(host);
        char read_jp[1024] = {0};
        bool found_direct = false;
        if (allow_direct_path && req_ns.length && strchr(req, '/') != NULL) {
            ed_core_resolve_read_path(req, read_jp, sizeof(read_jp));
            NSString *cand = [NSString stringWithUTF8String:read_jp];
            if (cand && [[NSFileManager defaultManager] fileExistsAtPath:cand]) {
                dir = [req_ns stringByDeletingLastPathComponent];
                found_direct = true;
            }
        }
        if (!found_direct) {
            NSString *jp = [dir stringByAppendingPathComponent:fname];
            ed_core_resolve_read_path(jp.UTF8String, read_jp, sizeof(read_jp));
        }
        uint8_t *raw = NULL;
        size_t rlen = 0u;
        if (!ed_persist_read_file(read_jp, &raw, &rlen) || !raw || rlen == 0u) {
            free(raw);
            snprintf(g_ws.status_msg, sizeof(g_ws.status_msg), "Missing %s", fname.UTF8String);
            return false;
        }
        NSData *data = [NSData dataWithBytesNoCopy:raw length:rlen freeWhenDone:YES];
        NSError *jerr = nil;
        id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&jerr];
        if (![obj isKindOfClass:[NSDictionary class]]) {
            snprintf(g_ws.status_msg, sizeof(g_ws.status_msg), "Invalid %s", fname.UTF8String);
            return false;
        }
        NSDictionary *root = (NSDictionary *)obj;
        snprintf(g_ws.active_level_file, sizeof(g_ws.active_level_file), "%s", fname.UTF8String);
        g_ws_loaded_root = [root mutableCopy];
        ed_ws_vfx_seed_moods(doc);
        uint32_t seed = ws_ju(root, @"base_seed", ws_ju(root, @"seed", doc->base_seed));
        doc->base_seed = seed;
        if (g_world_gen_inited) g_world_gen.seed = seed;
        uint64_t nuid = ws_parse_uid(root[@"next_uid"]);
        if (nuid > doc->next_uid) doc->next_uid = nuid;

        NSArray *props = [root[@"props"] isKindOfClass:[NSArray class]] ? root[@"props"] : nil;
        if (props) {
            doc->prop_count = 0u;
            for (id it in props) {
                if (![it isKindOfClass:[NSDictionary class]] || doc->prop_count >= ED_MAX_PROPS) continue;
                NSDictionary *d = it;
                uint32_t i = doc->prop_count++;
                doc->props[i] = (BowProp){
                    .x = ws_jf(d, @"x", 0.0f), .y = ws_jf(d, @"y", 0.0f), .z = ws_jf(d, @"z", 0.0f),
                    .scale = ws_clampf(ws_jf(d, @"scale", 1.0f), 0.1f, 20.0f),
                    .yaw = ws_jf(d, @"yaw", 0.0f),
                    .kind = ws_ju(d, @"kind", 0u) % PROP_KIND_COUNT,
                    .tint = ws_clampf(ws_jf(d, @"tint", 0.5f), 0.0f, 1.0f),
                    .radius = ws_clampf(ws_jf(d, @"radius", 1.0f), 0.1f, 30.0f)
                };
                doc->prop_uids[i]   = ws_parse_uid(d[@"uid"]);
                doc->prop_groups[i] = ws_parse_uid(d[@"group"]);
            }
        }

        NSArray *plats = [root[@"platforms"] isKindOfClass:[NSArray class]] ? root[@"platforms"] : nil;
        if (plats) {
            doc->platform_count = 0u;
            for (id it in plats) {
                if (![it isKindOfClass:[NSDictionary class]] || doc->platform_count >= BOW_MAX_PLATFORMS) continue;
                NSDictionary *d = it;
                uint32_t i = doc->platform_count++;
                doc->platforms[i] = (BowPlatform){
                    .cx = ws_jf(d, @"cx", 0.0f), .top_y = ws_jf(d, @"top_y", 4.0f),
                    .cz = ws_jf(d, @"cz", 0.0f), .base_y = ws_jf(d, @"base_y", 0.0f),
                    .hx = ws_clampf(ws_jf(d, @"hx", 3.0f), 0.5f, 40.0f),
                    .hz = ws_clampf(ws_jf(d, @"hz", 3.0f), 0.5f, 40.0f),
                    .deck_thick = ws_clampf(ws_jf(d, @"deck_thick", 0.6f), 0.15f, 4.0f),
                    .kind = ws_ju(d, @"kind", 0u) & 3u,
                    .launch_vy = ws_jf(d, @"launch_vy", 0.0f),
                    .nudge_x = ws_jf(d, @"nudge_x", 0.0f),
                    .nudge_z = ws_jf(d, @"nudge_z", 0.0f),
                    .flags = ws_ju(d, @"flags", 0u)
                };
                doc->platform_uids[i] = ws_parse_uid(d[@"uid"]);
            }
        } else if (g_default_plats_captured) {
            /* Maps like valley.json omit "platforms" and expect built-in defaults. */
            doc->platform_count = g_default_plat_count;
            if (g_default_plat_count > 0u) {
                memcpy(doc->platforms, g_default_plats,
                       sizeof(BowPlatform) * (size_t)g_default_plat_count);
                memcpy(doc->platform_uids, g_default_plat_uids,
                       sizeof(uint64_t) * (size_t)g_default_plat_count);
            }
        }

        NSArray *shrines = [root[@"shrines"] isKindOfClass:[NSArray class]] ? root[@"shrines"] : nil;
        if (shrines) {
            doc->shrine_count = 0u;
            for (id it in shrines) {
                if (![it isKindOfClass:[NSDictionary class]] || doc->shrine_count >= ED_MAX_SHRINES) continue;
                NSDictionary *d = it;
                uint32_t i = doc->shrine_count++;
                doc->shrines[i] = (BowEdShrine){
                    .x = ws_jf(d, @"x", 0.0f), .y = ws_jf(d, @"y", 0.0f), .z = ws_jf(d, @"z", 0.0f),
                    .yaw = ws_jf(d, @"yaw", 0.0f), .radius = ws_jf(d, @"radius", 4.0f),
                    .param0 = ws_jf(d, @"param0", 1.0f),
                    .kind = ws_ju(d, @"kind", 0u), .flags = ws_ju(d, @"flags", 0u)
                };
                doc->shrine_uids[i] = ws_parse_uid(d[@"uid"]);
            }
        }

        NSArray *spawners = [root[@"spawners"] isKindOfClass:[NSArray class]] ? root[@"spawners"] : nil;
        if (spawners) {
            doc->spawner_count = 0u;
            for (id it in spawners) {
                if (![it isKindOfClass:[NSDictionary class]] || doc->spawner_count >= ED_MAX_SPAWNERS) continue;
                NSDictionary *d = it;
                uint32_t i = doc->spawner_count++;
                doc->spawners[i] = (EdSpawner){
                    .uid = ws_parse_uid(d[@"uid"]),
                    .pos_r = { ws_jf(d, @"x", 0.0f), ws_jf(d, @"y", 0.0f),
                               ws_jf(d, @"z", 0.0f), ws_jf(d, @"radius", 10.0f) },
                    .arch_mask = ws_ju(d, @"arch_mask", 1u),
                    .count = ws_ju(d, @"count", 12u),
                    .interval_s = ws_jf(d, @"interval_s", 8.0f),
                    .flags = ws_ju(d, @"flags", 1u)
                };
            }
        }

        NSArray *groups = [root[@"groups"] isKindOfClass:[NSArray class]] ? root[@"groups"] : nil;
        if (groups) {
            doc->group_count = 0u;
            for (id it in groups) {
                if (![it isKindOfClass:[NSDictionary class]] || doc->group_count >= ED_MAX_GROUPS) continue;
                NSDictionary *d = it;
                uint32_t i = doc->group_count++;
                EdGroup g = {
                    .uid = ws_parse_uid(d[@"uid"]),
                    .parent_uid = ws_parse_uid(d[@"parent"]),
                    .depth = (uint8_t)ws_ju(d, @"depth", 1u),
                    .collapsed = (uint8_t)ws_ju(d, @"collapsed", 0u),
                    .hidden = (uint8_t)ws_ju(d, @"hidden", 0u),
                    .locked = (uint8_t)ws_ju(d, @"locked", 0u)
                };
                if ([d[@"name"] isKindOfClass:[NSString class]]) {
                    snprintf(g.name, sizeof(g.name), "%s", [(NSString *)d[@"name"] UTF8String]);
                }
                doc->groups[i] = g;
            }
        }

        NSArray *scat = [root[@"scatter"] isKindOfClass:[NSArray class]] ? root[@"scatter"] : nil;
        if (scat) {
            doc->scatter_count = 0u;
            for (id it in scat) {
                if (![it isKindOfClass:[NSArray class]] || doc->scatter_count >= ED_MAX_SCATTER) continue;
                NSArray *a = it;
                if (a.count < 8u) continue;
                uint32_t i = doc->scatter_count++;
                doc->scatter[i] = (EdScatterInstGpu){
                    .pos_scale = { [a[0] floatValue], [a[1] floatValue],
                                   [a[2] floatValue], [a[3] floatValue] },
                    .yaw_rad   = [a[4] floatValue],
                    .tilt_x    = [a[5] floatValue],
                    .tilt_z    = [a[6] floatValue],
                    .kind_tint = [a[7] unsignedIntValue]
                };
            }
        }

        NSArray *relics = [root[@"relics"] isKindOfClass:[NSArray class]] ? root[@"relics"] : nil;
        g_ws.relic_count = 0u;
        for (id it in relics) {
            if (![it isKindOfClass:[NSDictionary class]] || g_ws.relic_count >= ED_MAX_RELICS) continue;
            NSDictionary *d = it;
            EdWorldRelic rl = {
                .uid = ws_parse_uid(d[@"uid"]),
                .pos = { ws_jf(d, @"x", 0.0f), ws_jf(d, @"y", 0.0f),
                         ws_jf(d, @"z", 0.0f), ws_jf(d, @"scale", 1.0f) },
                .yaw = ws_jf(d, @"yaw", 0.0f),
                .kind = ws_ju(d, @"kind", 0u),
                .lore_id = ws_ju(d, @"lore_id", 0u),
                .flags = ws_ju(d, @"flags", 0u)
            };
            if (rl.uid == 0ULL) rl.uid = ws_alloc_uid(doc);
            if ([d[@"name"] isKindOfClass:[NSString class]])
                snprintf(rl.name, sizeof(rl.name), "%s", [(NSString *)d[@"name"] UTF8String]);
            g_ws.relics[g_ws.relic_count++] = rl;
        }

        NSArray *lights = [root[@"lights"] isKindOfClass:[NSArray class]] ? root[@"lights"] : nil;
        g_ws.light_count = 0u;
        for (id it in lights) {
            if (![it isKindOfClass:[NSDictionary class]] || g_ws.light_count >= ED_MAX_WORLD_LIGHTS) continue;
            NSDictionary *d = it;
            EdWorldLight lt = {
                .uid = ws_parse_uid(d[@"uid"]),
                .pos_r = { ws_jf(d, @"x", 0.0f), ws_jf(d, @"y", 2.0f),
                           ws_jf(d, @"z", 0.0f), ws_jf(d, @"radius", 12.0f) },
                .color_i = { ws_jf(d, @"r", 1.0f), ws_jf(d, @"g", 0.7f),
                             ws_jf(d, @"b", 0.35f), ws_jf(d, @"intensity", 4.0f) },
                .kind = ws_ju(d, @"kind", 0u),
                .flags = ws_ju(d, @"flags", 1u)
            };
            if (lt.uid == 0ULL) lt.uid = ws_alloc_uid(doc);
            if ([d[@"name"] isKindOfClass:[NSString class]])
                snprintf(lt.name, sizeof(lt.name), "%s", [(NSString *)d[@"name"] UTF8String]);
            g_ws.lights[g_ws.light_count++] = lt;
        }

        NSArray *emitters = [root[@"emitters"] isKindOfClass:[NSArray class]] ? root[@"emitters"] : nil;
        g_ws.emitter_count = 0u;
        for (id it in emitters) {
            if (![it isKindOfClass:[NSDictionary class]] || g_ws.emitter_count >= ED_MAX_WORLD_EMITTERS) continue;
            NSDictionary *d = it;
            EdWorldEmitter em = {
                .uid = ws_parse_uid(d[@"uid"]),
                .pos_s = { ws_jf(d, @"x", 0.0f), ws_jf(d, @"y", 1.0f),
                           ws_jf(d, @"z", 0.0f), ws_jf(d, @"scale", 1.0f) },
                .dir = { ws_jf(d, @"dx", 0.0f), ws_jf(d, @"dy", 1.0f),
                         ws_jf(d, @"dz", 0.0f), 0.0f },
                .fx_id = ws_ju(d, @"fx_id", 1u) % VFX_MAX_EFFECTS,
                .interval_s = ws_jf(d, @"interval_s", 1.5f),
                .accum_s = 0.0f,
                .flags = ws_ju(d, @"flags", 1u)
            };
            if (em.uid == 0ULL) em.uid = ws_alloc_uid(doc);
            if ([d[@"name"] isKindOfClass:[NSString class]])
                snprintf(em.name, sizeof(em.name), "%s", [(NSString *)d[@"name"] UTF8String]);
            g_ws.emitters[g_ws.emitter_count++] = em;
        }

        if ([root[@"mood"] isKindOfClass:[NSDictionary class]]) {
            NSDictionary *md = root[@"mood"];
            uint32_t mi = ws_ju(root, @"active_mood", 0u);
            if (mi >= ED_MAX_MOODS) mi = 0u;
            if (doc->mood_count <= mi) doc->mood_count = mi + 1u;
            doc->active_mood = mi;
            BowEdMood def = ws_default_golden_mood();
            doc->moods[mi] = (BowEdMood){
                .sun_az_rad = ws_jf(md, @"sun_az_rad", def.sun_az_rad),
                .sun_el_rad = ws_jf(md, @"sun_el_rad", def.sun_el_rad),
                .sun_r = ws_jf(md, @"sun_r", def.sun_r),
                .sun_g = ws_jf(md, @"sun_g", def.sun_g),
                .sun_b = ws_jf(md, @"sun_b", def.sun_b),
                .sun_intensity = ws_jf(md, @"sun_intensity", def.sun_intensity),
                .turbidity = ws_jf(md, @"turbidity", def.turbidity),
                .cloud_cover = ws_jf(md, @"cloud_cover", def.cloud_cover),
                .zenith_r = ws_jf(md, @"zenith_r", def.zenith_r),
                .zenith_g = ws_jf(md, @"zenith_g", def.zenith_g),
                .zenith_b = ws_jf(md, @"zenith_b", def.zenith_b),
                .star_vis = ws_jf(md, @"star_vis", def.star_vis),
                .horizon_r = ws_jf(md, @"horizon_r", def.horizon_r),
                .horizon_g = ws_jf(md, @"horizon_g", def.horizon_g),
                .horizon_b = ws_jf(md, @"horizon_b", def.horizon_b),
                .venus_str = ws_jf(md, @"venus_str", def.venus_str),
                .fog_r = ws_jf(md, @"fog_r", def.fog_r),
                .fog_g = ws_jf(md, @"fog_g", def.fog_g),
                .fog_b = ws_jf(md, @"fog_b", def.fog_b),
                .fog_density = ws_jf(md, @"fog_density", def.fog_density),
                .fog_height_falloff = ws_jf(md, @"fog_height_falloff", def.fog_height_falloff),
                .vol_scatter = ws_jf(md, @"vol_scatter", def.vol_scatter),
                .gtao_str = ws_jf(md, @"gtao_str", def.gtao_str),
                .water_tint = ws_jf(md, @"water_tint", def.water_tint),
                .exposure_ev = ws_jf(md, @"exposure_ev", def.exposure_ev),
                .bloom_str = ws_jf(md, @"bloom_str", def.bloom_str),
                .wind_speed = ws_jf(md, @"wind_speed", def.wind_speed),
                .wind_gust = ws_jf(md, @"wind_gust", def.wind_gust)
            };
        } else if ([root[@"mood"] isKindOfClass:[NSNumber class]]) {
            uint32_t mi = [(NSNumber *)root[@"mood"] unsignedIntValue];
            if (doc->mood_count > 0u && mi < doc->mood_count) {
                doc->active_mood = mi;
            }
            if (host && host->world_handle != 0ULL) {
                (void)bow_v6_set_mood_override(host->world_handle, (int32_t)mi);
            }
        } else {
            /* Maps like valley.json omit "mood"; reset cleanly to default mood 0. */
            doc->active_mood = 0u;
            if (host && host->world_handle != 0ULL) {
                (void)bow_v6_set_mood_override(host->world_handle, 0);
            }
        }

        /* Optional sibling binary heightmap & splat */
        char err[128] = {0};
        if ([root[@"hmap"] isKindOfClass:[NSString class]]) {
            NSString *hp = [dir stringByAppendingPathComponent:[(NSString *)root[@"hmap"] lastPathComponent]];
            char read_hp[1024];
            ed_core_resolve_read_path(hp.UTF8String, read_hp, sizeof(read_hp));
            if (!ed_terrain_load_hmap(&g_ws.terrain, read_hp, seed, false, err, sizeof(err))) {
                ed_ui_toast(ED_TOAST_WARN, "Skipped hmap: %s", err);
            }
        } else {
            ed_terrain_reset_delta(&g_ws.terrain, NULL, false);
        }
        if ([root[@"splat"] isKindOfClass:[NSString class]]) {
            NSString *sp = [dir stringByAppendingPathComponent:[(NSString *)root[@"splat"] lastPathComponent]];
            char read_sp[1024];
            ed_core_resolve_read_path(sp.UTF8String, read_sp, sizeof(read_sp));
            if (!ed_terrain_load_splat(&g_ws.terrain, read_sp, seed, false, err, sizeof(err))) {
                ed_ui_toast(ED_TOAST_WARN, "Skipped splat: %s", err);
            }
        } else {
            ed_terrain_clear_splat(&g_ws.terrain, NULL, false);
        }

        ws_ensure_uids(doc);
        ed_terrain_push_to_doc(&g_ws.terrain, doc);
        g_ws.doc_synced_once = true;
        ws_sel_clear(ed_core_get_selection());

        ws_sync_host(host, doc, ED_WM_PROPS | ED_WM_PLATFORMS | ED_WM_SHRINES | ED_WM_MOOD, true);
        if (host) {
            if (host->upload_scatter) {
                host->upload_scatter(host->user, doc->scatter, doc->scatter_count);
            }
            if (host->upload_splat) {
                host->upload_splat(host->user, g_ws.terrain.splat, ED_SPLAT_DIM, ED_SPLAT_LAYERS);
            }
            EdTerrRect full = { 0u, 0u, (uint16_t)(ED_TERR_DIM - 1u), (uint16_t)(ED_TERR_DIM - 1u) };
            ed_terrain_notify_host(&g_ws.terrain, host, full, true);
            if ([root[@"spawn"] isKindOfClass:[NSDictionary class]]) {
                NSDictionary *sp = (NSDictionary *)root[@"spawn"];
                float sx = ws_jf(sp, @"x", 0.0f);
                float sy = ws_jf(sp, @"y", 0.0f);
                float sz = ws_jf(sp, @"z", 34.0f);
                float syaw = ws_jf(sp, @"yaw_deg", 0.0f) * (3.14159265358979323846f / 180.0f);
                float spitch = ws_jf(sp, @"pitch_deg", -4.0f) * (3.14159265358979323846f / 180.0f);
                if (host->set_level_spawn) {
                    host->set_level_spawn(host->user, fname.UTF8String, sx, sy, sz, syaw, spitch);
                } else if (host->story.teleport_player) {
                    const float pos[4] = { sx, sy, sz, 1.0f };
                    host->story.teleport_player(host->story.user, pos, syaw);
                }
            }
        }

        ed_undo_mark_saved(ED_DOM_LEVEL);
        snprintf(g_ws.status_msg, sizeof(g_ws.status_msg),
                 "Loaded %s (%u props, %u plats)",
                 fname.UTF8String, doc->prop_count, doc->platform_count);
        ed_ui_toast(ED_TOAST_OK, "Loaded %s", fname.UTF8String);
        return true;
    }
}