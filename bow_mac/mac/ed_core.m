/*
 * bow Wave 8 — Master Editor Core (EdContext, 4-Tier Input Firewall, PIE,
 *              Top Workspace Bar, kShortcuts[], 4-Frame GPU Retirement,
 *              P8 Metal Hook & Headless --editor-shot Driver)
 *
 * ObjC ARC + C23 (-std=c23 -fobjc-arc -O3 -Wall -Wextra -Werror).
 * Zero 3-lane vectors.
 *
 * Glyph discipline: every rendered UI string uses strictly ASCII plus the
 * CoreText atlas set (▸▾◀▶▲▼←→↑↓⌘⇧⌥⌃⏎⌫⇥✓✕+−×÷•◦◆◇★☆≡⋮↻⊕⊖) so ed_audit
 * never reports missing_glyphs > 0.
 */

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include "ed_core.h"
#include "ed_keybinds.h"

#include <assert.h>
#include <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* Internal cross-TU hooks defined in ed_undo.c and ed_persist.m */
extern void     ed_ws_vfx_seed_moods(EdDocument *doc);
extern void     ed_undo_pie_begin(void);
extern uint32_t ed_undo_pie_end(bool keep_changes);
extern bool     ed_persist_save_layout(const EdHostBridge *host,
                                       EdWorkspace active_ws,
                                       EdPerfMode perf_mode,
                                       const EdDockState docks[ED_WS_COUNT],
                                       const EdCam *cam,
                                       bool keep_pie_changes);
extern bool     ed_persist_load_layout(const EdHostBridge *host,
                                       EdWorkspace *out_ws,
                                       EdPerfMode *out_perf,
                                       EdDockState docks[ED_WS_COUNT],
                                       EdCam *out_cam,
                                       bool *out_keep_pie);

/* -------------------------------------------------------------------------- */
/* 1. Single-Source Conflict-Free Shortcut Registry (kShortcuts[])            */
/* -------------------------------------------------------------------------- */

#define CTX_ALL       0xFFFFFFFFu
#define CTX_WS(w)     (1u << (uint32_t)(w))
#define CTX_VP        ((1u << ED_WS_COUNT) - 1u)

typedef enum : uint16_t {
    ED_ACT_NONE = 0u,
    /* Global */
    ED_ACT_TOGGLE_PIE,
    ED_ACT_TOGGLE_PIE_F1,
    ED_ACT_PLAY_FROM_HERE,
    ED_ACT_WS_1,
    ED_ACT_WS_2,
    ED_ACT_WS_3,
    ED_ACT_WS_4,
    ED_ACT_WS_5,
    ED_ACT_WS_6,
    ED_ACT_PALETTE,
    ED_ACT_SHORTCUTS,
    ED_ACT_CONSOLE,
    ED_ACT_UNDO,
    ED_ACT_REDO,
    ED_ACT_SAVE,
    ED_ACT_SAVE_ALL,
    ED_ACT_BAKE_BCR,
    ED_ACT_RELOAD_SHADERS,
    ED_ACT_COLLAPSE_DOCKS,
    ED_ACT_CYCLE_PERF,
    ED_ACT_PHOTO_MODE,
    ED_ACT_TACTICAL_MAP,
    ED_ACT_SETTINGS,
    ED_ACT_CODEX,
    ED_ACT_FEATS,
    ED_ACT_ESC,
    /* Sim / ECS control (available globally, zero conflicts) */
    ED_ACT_SIM_PAUSE,
    ED_ACT_SIM_STEP,
    ED_ACT_SIM_FREEZE_AI,
    ED_ACT_SIM_EJECT,
    /* Viewport */
    ED_ACT_TOOL_SELECT,
    ED_ACT_TOOL_MOVE,
    ED_ACT_TOOL_ROTATE,
    ED_ACT_TOOL_SCALE,
    ED_ACT_FOCUS_SEL,
    ED_ACT_GAME_VIEW,
    /* Workspace-delegated (documented in ? sheet, dispatched to ed_ws_*_handle_key) */
    ED_ACT_WS_DELEGATE = 100u,
} EdActionId;

static const EdShortcutDesc kShortcuts[] = {
    /* Global */
    { "Global",     "Toggle Play / Edit",        "Tab",   CTX_ALL, ED_MOD_NONE,                 ED_KEY_TAB,       ED_ACT_TOGGLE_PIE },
    { "Global",     "Toggle Play / Edit (Alt)",  "F1",    CTX_ALL, ED_MOD_NONE,                 ED_KEY_F1,        ED_ACT_TOGGLE_PIE_F1 },
    { "Global",     "Play From Here",            "⇧Tab",  CTX_ALL, ED_MOD_SHIFT,                ED_KEY_TAB,       ED_ACT_PLAY_FROM_HERE },
    { "Global",     "Workspace: World",          "⌘1",    CTX_ALL, ED_MOD_CMD,                  ED_KEY_1,         ED_ACT_WS_1 },
    { "Global",     "Workspace: ECS",            "⌘2",    CTX_ALL, ED_MOD_CMD,                  ED_KEY_2,         ED_ACT_WS_2 },
    { "Global",     "Workspace: Playground",     "⌘3",    CTX_ALL, ED_MOD_CMD,                  ED_KEY_3,         ED_ACT_WS_3 },
    { "Global",     "Workspace: Animate",        "⌘4",    CTX_ALL, ED_MOD_CMD,                  ED_KEY_4,         ED_ACT_WS_4 },
    { "Global",     "Workspace: VFX",            "⌘5",    CTX_ALL, ED_MOD_CMD,                  ED_KEY_5,         ED_ACT_WS_5 },
    { "Global",     "Workspace: Story",          "⌘6",    CTX_ALL, ED_MOD_CMD,                  ED_KEY_6,         ED_ACT_WS_6 },
    { "Global",     "Command Palette",           "⌘K",    CTX_ALL, ED_MOD_CMD,                  ED_KEY_K,         ED_ACT_PALETTE },
    { "Global",     "Settings",                  "⌘,",    CTX_ALL, ED_MOD_CMD,                  ED_KEY_COMMA,     ED_ACT_SETTINGS },
    { "Global",     "Shortcut Cheat Sheet",      "?",     CTX_ALL, ED_MOD_SHIFT,                ED_KEY_SLASH,     ED_ACT_SHORTCUTS },
    { "Global",     "Developer Console",         "`",     CTX_ALL, ED_MOD_NONE,                 ED_KEY_GRAVE,     ED_ACT_CONSOLE },
    { "Global",     "Undo",                      "⌘Z",    CTX_ALL, ED_MOD_CMD,                  ED_KEY_Z,         ED_ACT_UNDO },
    { "Global",     "Redo",                      "⇧⌘Z",   CTX_ALL, ED_MOD_CMD | ED_MOD_SHIFT,   ED_KEY_Z,         ED_ACT_REDO },
    { "Global",     "Save Active Domain",        "⌘S",    CTX_ALL, ED_MOD_CMD,                  ED_KEY_S,         ED_ACT_SAVE },
    { "Global",     "Save All Domains",          "⌥⌘S",   CTX_ALL, ED_MOD_CMD | ED_MOD_OPT,     ED_KEY_S,         ED_ACT_SAVE_ALL },
    { "Global",     "Bake creatures.bcr",        "⌘B",    CTX_ALL, ED_MOD_CMD,                  ED_KEY_B,         ED_ACT_BAKE_BCR },
    { "Global",     "Recompile Shaders",         "⇧⌘R",   CTX_ALL, ED_MOD_CMD | ED_MOD_SHIFT,   ED_KEY_R,         ED_ACT_RELOAD_SHADERS },
    { "Global",     "Collapse / Restore Docks",  "⌘\\",   CTX_ALL, ED_MOD_CMD,                  ED_KEY_BACKSLASH, ED_ACT_COLLAPSE_DOCKS },
    { "Global",     "Cycle Perf Overlay",        "F3",    CTX_ALL, ED_MOD_NONE,                 ED_KEY_F3,        ED_ACT_CYCLE_PERF },
    { "Global",     "Cancel / Close / Deselect", "Esc",   CTX_ALL, ED_MOD_NONE,                 ED_KEY_ESC,       ED_ACT_ESC },

    /* Viewport */
    { "Viewport",   "Select Tool",               "Q",     CTX_VP,  ED_MOD_NONE,                 ED_KEY_Q,         ED_ACT_TOOL_SELECT },
    { "Viewport",   "Move Tool",                 "W",     CTX_VP,  ED_MOD_NONE,                 ED_KEY_W,         ED_ACT_TOOL_MOVE },
    { "Viewport",   "Rotate Tool",               "E",     CTX_VP,  ED_MOD_NONE,                 ED_KEY_E,         ED_ACT_TOOL_ROTATE },
    { "Viewport",   "Scale Tool",                "R",     CTX_VP,  ED_MOD_NONE,                 ED_KEY_R,         ED_ACT_TOOL_SCALE },
    { "Viewport",   "Focus Selection",           "F",     CTX_VP,  ED_MOD_NONE,                 ED_KEY_F,         ED_ACT_FOCUS_SEL },
    { "Viewport",   "Toggle Game View",          "G",     CTX_VP,  ED_MOD_NONE,                 ED_KEY_G,         ED_ACT_GAME_VIEW },

    /* World */
    { "World",      "Duplicate Selection",       "⌘D",    CTX_WS(ED_WS_WORLD), ED_MOD_CMD,      ED_KEY_D,         ED_ACT_WS_DELEGATE },
    { "World",      "Snap to Ground",            "⌘↓",    CTX_WS(ED_WS_WORLD), ED_MOD_CMD,      ED_KEY_DOWN,      ED_ACT_WS_DELEGATE },
    { "World",      "Group Selection",           "⌘G",    CTX_WS(ED_WS_WORLD), ED_MOD_CMD,      ED_KEY_G,         ED_ACT_WS_DELEGATE },
    { "World",      "Decrease Brush / Grid",     "[",     CTX_WS(ED_WS_WORLD), ED_MOD_NONE,     ED_KEY_LBRACKET,  ED_ACT_WS_DELEGATE },
    { "World",      "Increase Brush / Grid",     "]",     CTX_WS(ED_WS_WORLD), ED_MOD_NONE,     ED_KEY_RBRACKET,  ED_ACT_WS_DELEGATE },
    { "World",      "Toggle Terrain Brush",      "B",     CTX_WS(ED_WS_WORLD), ED_MOD_NONE,     ED_KEY_B,         ED_ACT_WS_DELEGATE },

    /* ECS & Simulation */
    { "ECS",        "Pause / Resume Sim",        "F5",    CTX_ALL,             ED_MOD_NONE,     ED_KEY_F5,        ED_ACT_SIM_PAUSE },
    { "ECS",        "Step 1 Sim Tick",           "F6",    CTX_ALL,             ED_MOD_NONE,     ED_KEY_F6,        ED_ACT_SIM_STEP },
    { "ECS",        "Freeze / Unfreeze AI",      "F7",    CTX_ALL,             ED_MOD_NONE,     ED_KEY_F7,        ED_ACT_SIM_FREEZE_AI },
    { "ECS",        "Eject / Simulate (SIE)",    "F8",    CTX_ALL,             ED_MOD_NONE,     ED_KEY_F8,        ED_ACT_SIM_EJECT },
    { "ECS",        "Overlay: FlowField",        "⌥1",    CTX_WS(ED_WS_ECS),   ED_MOD_OPT,      ED_KEY_1,         ED_ACT_WS_DELEGATE },
    { "ECS",        "Overlay: Terrain SDF",      "⌥2",    CTX_WS(ED_WS_ECS),   ED_MOD_OPT,      ED_KEY_2,         ED_ACT_WS_DELEGATE },
    { "ECS",        "Overlay: BVH4",             "⌥3",    CTX_WS(ED_WS_ECS),   ED_MOD_OPT,      ED_KEY_3,         ED_ACT_WS_DELEGATE },
    { "ECS",        "Overlay: HGrid",            "⌥4",    CTX_WS(ED_WS_ECS),   ED_MOD_OPT,      ED_KEY_4,         ED_ACT_WS_DELEGATE },
    { "ECS",        "Overlay: Colliders",        "⌥5",    CTX_WS(ED_WS_ECS),   ED_MOD_OPT,      ED_KEY_5,         ED_ACT_WS_DELEGATE },
    { "ECS",        "Overlay: LOD Tint",         "⌥6",    CTX_WS(ED_WS_ECS),   ED_MOD_OPT,      ED_KEY_6,         ED_ACT_WS_DELEGATE },
    { "ECS",        "Overlay: Overdraw",         "⌥7",    CTX_WS(ED_WS_ECS),   ED_MOD_OPT,      ED_KEY_7,         ED_ACT_WS_DELEGATE },
    { "ECS",        "Cycle Debug View",          "⌥8",    CTX_WS(ED_WS_ECS),   ED_MOD_OPT,      ED_KEY_8,         ED_ACT_WS_DELEGATE },

    /* Playground */
    { "Playground", "Jump In & Shoot",           "P",     CTX_WS(ED_WS_PLAYGROUND), ED_MOD_NONE, ED_KEY_P,        ED_ACT_WS_DELEGATE },
    { "Playground", "Toggle Turntable",          "T",     CTX_WS(ED_WS_PLAYGROUND), ED_MOD_NONE, ED_KEY_T,        ED_ACT_WS_DELEGATE },
    { "Playground", "Edit Rig in Animate",       "⌘E",    CTX_WS(ED_WS_PLAYGROUND), ED_MOD_CMD,  ED_KEY_E,        ED_ACT_WS_DELEGATE },

    /* Animate */
    { "Animate",    "Lens: Pose",                "1",     CTX_WS(ED_WS_ANIMATE), ED_MOD_NONE,   ED_KEY_1,         ED_ACT_WS_DELEGATE },
    { "Animate",    "Lens: Bind",                "2",     CTX_WS(ED_WS_ANIMATE), ED_MOD_NONE,   ED_KEY_2,         ED_ACT_WS_DELEGATE },
    { "Animate",    "Lens: Weight",              "3",     CTX_WS(ED_WS_ANIMATE), ED_MOD_NONE,   ED_KEY_3,         ED_ACT_WS_DELEGATE },
    { "Animate",    "Play / Pause Clip",         "Space", CTX_WS(ED_WS_ANIMATE), ED_MOD_NONE,   ED_KEY_SPACE,     ED_ACT_WS_DELEGATE },
    { "Animate",    "Previous Frame",            ",",     CTX_WS(ED_WS_ANIMATE), ED_MOD_NONE,   ED_KEY_COMMA,     ED_ACT_WS_DELEGATE },
    { "Animate",    "Next Frame",                ".",     CTX_WS(ED_WS_ANIMATE), ED_MOD_NONE,   ED_KEY_PERIOD,    ED_ACT_WS_DELEGATE },
    { "Animate",    "Previous Keyframe",         "⇧,",    CTX_WS(ED_WS_ANIMATE), ED_MOD_SHIFT,  ED_KEY_COMMA,     ED_ACT_WS_DELEGATE },
    { "Animate",    "Next Keyframe",             "⇧.",    CTX_WS(ED_WS_ANIMATE), ED_MOD_SHIFT,  ED_KEY_PERIOD,    ED_ACT_WS_DELEGATE },
    { "Animate",    "Insert Keyframe",           "K",     CTX_WS(ED_WS_ANIMATE), ED_MOD_NONE,   ED_KEY_K,         ED_ACT_WS_DELEGATE },
    { "Animate",    "Toggle Interval Edit",      "I",     CTX_WS(ED_WS_ANIMATE), ED_MOD_NONE,   ED_KEY_I,         ED_ACT_WS_DELEGATE },
    { "Animate",    "Toggle Curve Drawer",       "⌥`",    CTX_WS(ED_WS_ANIMATE), ED_MOD_OPT,    ED_KEY_GRAVE,     ED_ACT_WS_DELEGATE },
    { "Animate",    "Tween Machine",             "⇧E",    CTX_WS(ED_WS_ANIMATE), ED_MOD_SHIFT,  ED_KEY_E,         ED_ACT_WS_DELEGATE },
    { "Animate",    "Pin / Unpin Bone",          "P",     CTX_WS(ED_WS_ANIMATE), ED_MOD_NONE,   ED_KEY_P,         ED_ACT_WS_DELEGATE },
    { "Animate",    "Bake Pin Range",            "⇧P",    CTX_WS(ED_WS_ANIMATE), ED_MOD_SHIFT,  ED_KEY_P,         ED_ACT_WS_DELEGATE },
    { "Animate",    "Toggle Motion Arc",         "T",     CTX_WS(ED_WS_ANIMATE), ED_MOD_NONE,   ED_KEY_T,         ED_ACT_WS_DELEGATE },
    { "Animate",    "Proportional Falloff",      "O",     CTX_WS(ED_WS_ANIMATE), ED_MOD_NONE,   ED_KEY_O,         ED_ACT_WS_DELEGATE },
    { "Animate",    "Toggle X-Mirror",           "M",     CTX_WS(ED_WS_ANIMATE), ED_MOD_NONE,   ED_KEY_M,         ED_ACT_WS_DELEGATE },
    { "Animate",    "Swap Mirror Pose",          "⇧M",    CTX_WS(ED_WS_ANIMATE), ED_MOD_SHIFT,  ED_KEY_M,         ED_ACT_WS_DELEGATE },
    { "Animate",    "Toggle Onion Ghosts",       "H",     CTX_WS(ED_WS_ANIMATE), ED_MOD_NONE,   ED_KEY_H,         ED_ACT_WS_DELEGATE },
    { "Animate",    "Cycle-Check Ghosts",        "C",     CTX_WS(ED_WS_ANIMATE), ED_MOD_NONE,   ED_KEY_C,         ED_ACT_WS_DELEGATE },
    { "Animate",    "Handle Mode Menu",          "V",     CTX_WS(ED_WS_ANIMATE), ED_MOD_NONE,   ED_KEY_V,         ED_ACT_WS_DELEGATE },
};

static const uint32_t kShortcutCount = (uint32_t)(sizeof(kShortcuts) / sizeof(kShortcuts[0]));
ED_SA((sizeof(kShortcuts) / sizeof(kShortcuts[0])) <= ED_UI_MAX_SHORTCUTS, "kShortcuts <= ED_UI_MAX_SHORTCUTS");

static const char *const kWsNames[ED_WS_COUNT] = {
    "World", "ECS", "Playground", "Animate", "VFX", "Story"
};

static const char *const kWsTabLabels[ED_WS_COUNT] = {
    "⌘1 World", "⌘2 ECS", "⌘3 Playground", "⌘4 Animate", "⌘5 VFX", "⌘6 Story"
};

static const char *const kDomainNames[ED_DOM_COUNT] = {
    "World", "Creatures", "Rig", "VFX", "Story"
};

static const char *const kToolNames[4] = {
    "Select", "Move", "Rotate", "Scale"
};

/* -------------------------------------------------------------------------- */
/* 2. Master EdContext (plain POD — no __strong ObjC fields so memset is OK)  */
/* -------------------------------------------------------------------------- */

typedef struct EdContext {
    bool           initialized;
    bool           ui_metal_ok;
    bool           gizmo_metal_ok;
    bool           anim_metal_ok;
    bool           mat_metal_ok;

    EdHostBridge  *host;
    EdDocument    *doc;
    EdDocument    *pie_saved_doc;

    EdMode         mode;
    EdWorkspace    ws;
    bool           ws_entered;
    EdPerfMode     perf_mode;
    bool           game_view;
    bool           palette_open;
    bool           shortcuts_open;
    bool           settings_open;
    bool           cam_seeded;
    bool           shot_mode;
    bool           has_world_cam;
    EdCam          saved_world_cam;

    /* Simulation & PIE */
    bool           pie_active;
    bool           pie_keep_changes;
    bool           sim_paused;
    bool           ai_frozen;
    uint64_t       edit_world_handle;
    uint64_t       pie_world_handle;
    EdCam          pie_saved_cam;
    uint32_t       skip_rb;
    uint32_t       skip_mouse_deltas;

    /* Camera, Gizmo, Selection, Docks */
    EdCam          cam;
    EdGizmoState   gizmo;
    EdGizmoFrame   gframe;
    float          view_mat[16];
    float          proj_mat[16];
    EdSelection    sel;
    EdDockState    docks[ED_WS_COUNT];
    EdRect         last_vp_pt;
    float          last_w_pt, last_h_pt, last_dpr, last_dt;

    /* 4-tier input firewall */
    EdInputCapture capture;
    EdInputOwner   drag_owner;
    bool           prev_want_text;
    bool           rmb_locking;
    bool           consumed_key;
    bool           cmd_held;
    EdCursorHint   last_cursor_hint;

    /* Audit & telemetry */
    EdAudit        audit;
    float          smooth_fps;
    float          smooth_gpu_ms;
    double         last_autosave_s;
    bool           autosave_armed;

    /* Cmd+K palette registry */
    EdCmdItem      cmds[ED_UI_MAX_CMDS];
    uint32_t       cmd_count;
    uint16_t       mru_seq;
} EdContext;

static EdContext     g_ed;
static EdRetireQueue g_retire;  /* kept outside g_ed: holds __strong id<MTLResource> */
static EdConsole     g_console; /* kept outside g_ed: ~300 KB log/history ring */
static bool          g_console_inited;
static EdProfiler    g_profiler; /* kept outside g_ed: 300-frame ring + SLC/VRAM */
static bool          g_profiler_inited;
static EdPhotoState    g_photo;
static bool            g_photo_inited;
static EdTacticalMap   g_tmap;
static bool            g_tmap_inited;
static EdSettingsState g_settings;
static bool            g_settings_inited;
static EdCodex         g_codex;
static bool            g_codex_inited;
static EdFeats         g_feats;
static bool            g_feats_inited;
static bool          g_prof_host_driven;
static uint64_t      g_prof_last_total;
static uint64_t      g_prof_last_host_frame;

/* -------------------------------------------------------------------------- */
/* 3. Small Helpers & Document Deep-Copy                                      */
/* -------------------------------------------------------------------------- */

static EdDomain ws_to_domain(EdWorkspace ws) {
    switch (ws) {
        case ED_WS_WORLD:      return ED_DOM_LEVEL;
        case ED_WS_ECS:        return ED_DOM_LEVEL;
        case ED_WS_PLAYGROUND: return ED_DOM_CREATURE;
        case ED_WS_ANIMATE:    return ED_DOM_RIG;
        case ED_WS_VFX:        return ED_DOM_VFX;
        case ED_WS_STORY:      return ED_DOM_STORY;
    }
    return ED_DOM_LEVEL;
}

static EdWorkspace domain_to_ws(EdDomain dom) {
    switch (dom) {
        case ED_DOM_LEVEL:    return ED_WS_WORLD;
        case ED_DOM_CREATURE: return ED_WS_PLAYGROUND;
        case ED_DOM_RIG:      return ED_WS_ANIMATE;
        case ED_DOM_VFX:      return ED_WS_VFX;
        case ED_DOM_STORY:    return ED_WS_STORY;
        case ED_DOM_COUNT:    return ED_WS_WORLD;
    }
    return ED_WS_WORLD;
}

static void doc_free(EdDocument *d) {
    if (!d) return;
    free(d->terrain_delta);
    free(d->splat_rgba);
    free(d);
}

static EdDocument *doc_clone(const EdDocument *src) {
    if (!src) return NULL;
    EdDocument *dst = (EdDocument *)malloc(sizeof(EdDocument));
    if (!dst) return NULL;
    memcpy(dst, src, sizeof(EdDocument));
    dst->terrain_delta = NULL;
    dst->splat_rgba = NULL;

    if (src->terrain_delta) {
        size_t tb = (size_t)ED_TERR_DIM * (size_t)ED_TERR_DIM * sizeof(float);
        dst->terrain_delta = (float *)malloc(tb);
        if (!dst->terrain_delta) {
            doc_free(dst);
            return NULL;
        }
        memcpy(dst->terrain_delta, src->terrain_delta, tb);
    }
    if (src->splat_rgba) {
        size_t sb = (size_t)ED_SPLAT_DIM * (size_t)ED_SPLAT_DIM *
                    (size_t)ED_SPLAT_LAYERS * 4u;
        dst->splat_rgba = (uint8_t *)malloc(sb);
        if (!dst->splat_rgba) {
            doc_free(dst);
            return NULL;
        }
        memcpy(dst->splat_rgba, src->splat_rgba, sb);
    }
    return dst;
}

static void sync_doc_to_host_gpu(EdHostBridge *host, const EdDocument *doc) {
    if (!host || !doc) return;
    if (host->upload_props)     host->upload_props(host->user, doc->props, doc->prop_count);
    if (host->upload_platforms) host->upload_platforms(host->user, doc->platforms, doc->platform_count);
    if (host->upload_scatter)   host->upload_scatter(host->user, doc->scatter, doc->scatter_count);
    if (host->upload_splat && doc->splat_rgba) {
        host->upload_splat(host->user, doc->splat_rgba, ED_SPLAT_DIM, ED_SPLAT_LAYERS);
    }
    if (host->mark_terrain_dirty && doc->terrain_delta) {
        host->mark_terrain_dirty(host->user, 0u, 0u,
                                 ED_TERR_TILES_X - 1u, ED_TERR_TILES_Z - 1u, true);
    }
    if (host->upload_arch_specs) {
        host->upload_arch_specs(host->user, doc->arch_specs, doc->arch_visuals, ED_MAX_ARCHES);
    }
    if (host->upload_vfx_catalog && doc->vfx_count > 0u) {
        host->upload_vfx_catalog(host->user, doc->vfx_catalog, doc->vfx_count);
    }
    if (host->apply_mood && doc->mood_count > 0u && doc->active_mood < doc->mood_count) {
        host->apply_mood(host->user, &doc->moods[doc->active_mood]);
    }
}

static void sync_doc_to_blood_world(uint64_t wh, const EdDocument *doc) {
    if (wh == 0u || !doc) return;
    (void)bow_ed_props_replace(wh, doc->props, doc->prop_count);
    (void)bow_ed_platforms_replace(wh, doc->platforms, doc->platform_count);
    (void)bow_ed_shrines_replace(wh, doc->shrines, doc->shrine_count);
    if (doc->vfx_count > 0u) {
        (void)bow_ed_vfx_set_desc(wh, 0u, doc->vfx_catalog, doc->vfx_count);
    }
    if (doc->terrain_delta) {
        float tile[ED_TERR_TILE_VERTS];
        for (uint32_t tz = 0u; tz < ED_TERR_TILES_Z; ++tz) {
            for (uint32_t tx = 0u; tx < ED_TERR_TILES_X; ++tx) {
                for (uint32_t lz = 0u; lz < ED_TERR_TILE; ++lz) {
                    uint32_t gz = tz * ED_TERR_TILE + lz;
                    if (gz >= ED_TERR_DIM) gz = ED_TERR_DIM - 1u;
                    for (uint32_t lx = 0u; lx < ED_TERR_TILE; ++lx) {
                        uint32_t gx = tx * ED_TERR_TILE + lx;
                        if (gx >= ED_TERR_DIM) gx = ED_TERR_DIM - 1u;
                        tile[lz * ED_TERR_TILE + lx] = doc->terrain_delta[gz * ED_TERR_DIM + gx];
                    }
                }
                (void)bow_ed_terrain_patch(wh, tx, tz, tile);
            }
        }
    }
    (void)bow_ed_rebuild_dirty(wh, ED_REBUILD_ALL);
}

static void init_default_docks(EdDockState docks[ED_WS_COUNT]) {
    const struct { float l, r, b; bool hb; } cfg[ED_WS_COUNT] = {
        { 240.0f, 280.0f, 160.0f, false }, /* World: slim palette inside ws */
        { 250.0f, 290.0f, 280.0f, true  }, /* ECS: profiler bottom dock */
        { 236.0f, 290.0f, 160.0f, true  }, /* Playground: action strip */
        { 236.0f, 290.0f, 240.0f, true  }, /* Animate: timeline/dope/curves */
        { 244.0f, 316.0f, 190.0f, true  }, /* VFX: ramp/curve/shader log */
        { 230.0f, 290.0f, 190.0f, true  }, /* Story: director/camseq */
    };
    for (uint32_t i = 0u; i < ED_WS_COUNT; ++i) {
        docks[i] = (EdDockState){
            .left_w = cfg[i].l,
            .right_w = cfg[i].r,
            .bottom_h = cfg[i].b,
            .left_open = true,
            .right_open = true,
            .bottom_open = cfg[i].hb,
            .has_bottom = cfg[i].hb,
            .collapsed_all = false,
            .left_auto_rail = false,
            .right_auto_rail = false,
            .pad0 = 0u,
        };
    }
}

static void seed_cam_from_frame(const EdHostBridge *host) {
    if (g_ed.cam_seeded || !host || !host->frame) return;
    const BowFrame *f = host->frame;
    if (!isfinite(f->cam_x) || !isfinite(f->cam_y) || !isfinite(f->cam_z)) return;
    const float pos[4] = { f->cam_x, f->cam_y, f->cam_z, 1.0f };
    ed_gizmo_cam_set_pose(&g_ed.cam, pos, f->yaw, f->pitch);
    g_ed.cam_seeded = true;
}

static bool is_playground_jump_in(void) {
    return g_ed.mode != ED_MODE_PLAY &&
           g_ed.ws == ED_WS_PLAYGROUND &&
           ed_ws_lab_is_jump_in();
}

static void cancel_active_interaction(void) {
    g_ed.drag_owner = ED_OWNER_NONE;
    g_ed.rmb_locking = false;
    ed_ui_clear_active();
    ed_gizmo_cancel(&g_ed.gizmo);
    if (ed_tx_in_progress()) {
        ed_tx_cancel();
    }
}

static EdWsCtx make_ws_ctx(const EdInput *in, EdRect vp, EdRect l, EdRect r, EdRect b,
                           float dt, double now_s, bool allow_vp_hit, bool allow_kbd) {
    return (EdWsCtx){
        .host = g_ed.host,
        .doc = g_ed.doc,
        .sel = &g_ed.sel,
        .cam = &g_ed.cam,
        .gizmo = &g_ed.gizmo,
        .gframe = &g_ed.gframe,
        .in = in,
        .vp_pt = vp,
        .left_pt = l,
        .right_pt = r,
        .bottom_pt = b,
        .dock = &g_ed.docks[g_ed.ws],
        .dt = dt,
        .now_s = now_s,
        .mode = g_ed.mode,
        .allow_vp_hit = allow_vp_hit,
        .allow_kbd = allow_kbd,
        .game_view = g_ed.game_view,
        .pad0 = 0u,
    };
}

static void ws_call_enter(EdWorkspace ws, EdWsCtx *ctx) {
    switch (ws) {
        case ED_WS_WORLD:      ed_ws_world_enter(ctx); break;
        case ED_WS_ECS:        ed_ws_ecs_enter(ctx);   break;
        case ED_WS_PLAYGROUND: ed_ws_lab_enter(ctx);   break;
        case ED_WS_ANIMATE:    ed_ws_anim_enter(ctx);  break;
        case ED_WS_VFX:        ed_ws_vfx_enter(ctx);   break;
        case ED_WS_STORY:      ed_ws_story_enter(ctx); break;
    }
}

static void ws_call_leave(EdWorkspace ws, EdWsCtx *ctx) {
    switch (ws) {
        case ED_WS_WORLD:      ed_ws_world_leave(ctx); break;
        case ED_WS_ECS:        ed_ws_ecs_leave(ctx);   break;
        case ED_WS_PLAYGROUND: ed_ws_lab_leave(ctx);   break;
        case ED_WS_ANIMATE:    ed_ws_anim_leave(ctx);  break;
        case ED_WS_VFX:        ed_ws_vfx_leave(ctx);   break;
        case ED_WS_STORY:      ed_ws_story_leave(ctx); break;
    }
}

static void ws_call_draw(EdWorkspace ws, EdWsCtx *ctx) {
    switch (ws) {
        case ED_WS_WORLD:      ed_ws_world_draw(ctx); break;
        case ED_WS_ECS:        ed_ws_ecs_draw(ctx);   break;
        case ED_WS_PLAYGROUND: ed_ws_lab_draw(ctx);   break;
        case ED_WS_ANIMATE:    ed_ws_anim_draw(ctx);  break;
        case ED_WS_VFX:        ed_ws_vfx_draw(ctx);   break;
        case ED_WS_STORY:      ed_ws_story_draw(ctx); break;
    }
}

static bool ws_call_key(EdWorkspace ws, EdWsCtx *ctx, uint16_t key, uint32_t mods) {
    switch (ws) {
        case ED_WS_WORLD:      return ed_ws_world_handle_key(ctx, key, mods);
        case ED_WS_ECS:        return ed_ws_ecs_handle_key(ctx, key, mods);
        case ED_WS_PLAYGROUND: return ed_ws_lab_handle_key(ctx, key, mods);
        case ED_WS_ANIMATE:    return ed_ws_anim_handle_key(ctx, key, mods);
        case ED_WS_VFX:        return ed_ws_vfx_handle_key(ctx, key, mods);
        case ED_WS_STORY:      return ed_ws_story_handle_key(ctx, key, mods);
    }
    return false;
}

static void apply_sim_ctrl(uint32_t step_once) {
    if (!g_ed.host || g_ed.host->world_handle == 0u) return;
    uint32_t mask = g_ed.ai_frozen ? 0xFFFFFFFDu : 0xFFFFFFFFu;
    float ts = g_ed.sim_paused ? 0.0f : 1.0f;
    (void)bow_ed_set_ctrl(g_ed.host->world_handle, mask, ts, step_once);
}

static void focus_current_selection(void) {
    float bmin[4] = { -3.0f, 0.0f, -3.0f, 1.0f };
    float bmax[4] = {  3.0f, 3.0f,  3.0f, 1.0f };
    const EdDocument *d = g_ed.doc;
    if (d) {
        switch (g_ed.sel.kind) {
            case ED_SEL_PROP:
                if (g_ed.sel.index < d->prop_count) {
                    const BowProp *p = &d->props[g_ed.sel.index];
                    float r = fmaxf(0.5f, p->radius * fmaxf(0.25f, p->scale));
                    bmin[0] = p->x - r; bmin[1] = p->y;          bmin[2] = p->z - r;
                    bmax[0] = p->x + r; bmax[1] = p->y + r * 2;  bmax[2] = p->z + r;
                }
                break;
            case ED_SEL_PLATFORM:
                if (g_ed.sel.index < d->platform_count) {
                    const BowPlatform *pl = &d->platforms[g_ed.sel.index];
                    bmin[0] = pl->cx - pl->hx; bmin[1] = pl->base_y; bmin[2] = pl->cz - pl->hz;
                    bmax[0] = pl->cx + pl->hx; bmax[1] = pl->top_y;  bmax[2] = pl->cz + pl->hz;
                }
                break;
            case ED_SEL_SHRINE:
                if (g_ed.sel.index < d->shrine_count) {
                    const BowEdShrine *s = &d->shrines[g_ed.sel.index];
                    float r = fmaxf(1.5f, s->radius);
                    bmin[0] = s->x - r; bmin[1] = s->y;          bmin[2] = s->z - r;
                    bmax[0] = s->x + r; bmax[1] = s->y + r * 2;  bmax[2] = s->z + r;
                }
                break;
            case ED_SEL_SPAWNER:
                if (g_ed.sel.index < d->spawner_count) {
                    const EdSpawner *sp = &d->spawners[g_ed.sel.index];
                    float r = fmaxf(1.5f, sp->pos_r[3]);
                    bmin[0] = sp->pos_r[0] - r; bmin[1] = sp->pos_r[1];        bmin[2] = sp->pos_r[2] - r;
                    bmax[0] = sp->pos_r[0] + r; bmax[1] = sp->pos_r[1] + 2.0f; bmax[2] = sp->pos_r[2] + r;
                }
                break;
            default:
                break;
        }
    }
    ed_gizmo_cam_focus_aabb(&g_ed.cam, bmin, bmax);
}

/* -------------------------------------------------------------------------- */
/* 4. Actions & Built-in Cmd+K Palette Commands                               */
/* -------------------------------------------------------------------------- */

static void on_jump_ws(void *user, uint32_t arg) {
    (void)user;
    if (arg < ED_WS_COUNT) {
        if (g_ed.mode == ED_MODE_PLAY) ed_core_set_mode(ED_MODE_EDIT);
        ed_core_set_workspace((EdWorkspace)arg);
    }
}

static void do_undo(void) {
    if (g_ed.drag_owner != ED_OWNER_NONE || ed_tx_in_progress() ||
        ed_gizmo_is_active(&g_ed.gizmo)) {
        return; /* blocked mid-drag */
    }
    const char *lbl = ed_undo_peek_label();
    char copy[24] = { 0 };
    if (lbl) snprintf(copy, sizeof(copy), "%s", lbl);
    EdDomain dom = ED_DOM_LEVEL;
    if (!ed_undo_step(&dom)) return;

    EdWorkspace target_ws = domain_to_ws(dom);
    if (target_ws != g_ed.ws && !(dom == ED_DOM_LEVEL && g_ed.ws == ED_WS_ECS)) {
        char msg[96];
        snprintf(msg, sizeof(msg), "Undid %s: %s",
                 kDomainNames[dom], copy[0] ? copy : "edit");
        ed_ui_toast_action(ED_TOAST_INFO, msg, "Jump", on_jump_ws, NULL, (uint32_t)target_ws);
    } else {
        ed_ui_toast(ED_TOAST_INFO, "Undid: %s", copy[0] ? copy : "edit");
    }
}

static void do_redo(void) {
    if (g_ed.drag_owner != ED_OWNER_NONE || ed_tx_in_progress() ||
        ed_gizmo_is_active(&g_ed.gizmo)) {
        return; /* blocked mid-drag */
    }
    const char *lbl = ed_redo_peek_label();
    char copy[24] = { 0 };
    if (lbl) snprintf(copy, sizeof(copy), "%s", lbl);
    EdDomain dom = ED_DOM_LEVEL;
    if (!ed_redo_step(&dom)) return;

    EdWorkspace target_ws = domain_to_ws(dom);
    if (target_ws != g_ed.ws && !(dom == ED_DOM_LEVEL && g_ed.ws == ED_WS_ECS)) {
        char msg[96];
        snprintf(msg, sizeof(msg), "Redid %s: %s",
                 kDomainNames[dom], copy[0] ? copy : "edit");
        ed_ui_toast_action(ED_TOAST_INFO, msg, "Jump", on_jump_ws, NULL, (uint32_t)target_ws);
    } else {
        ed_ui_toast(ED_TOAST_INFO, "Redid: %s", copy[0] ? copy : "edit");
    }
}

static void do_save_active(void) {
    EdDomain dom = ws_to_domain(g_ed.ws);
    if (ed_persist_save_domain(g_ed.host, g_ed.doc, dom, true)) {
        (void)ed_persist_save_layout(g_ed.host, g_ed.ws, g_ed.perf_mode,
                                     g_ed.docks, &g_ed.cam, g_ed.pie_keep_changes);
        ed_ui_toast(ED_TOAST_OK, "Saved %s", kDomainNames[dom]);
    }
}

static void do_save_all(void) {
    bool ok = ed_persist_save_all(g_ed.host, g_ed.doc, true);
    (void)ed_persist_save_layout(g_ed.host, g_ed.ws, g_ed.perf_mode,
                                 g_ed.docks, &g_ed.cam, g_ed.pie_keep_changes);
    if (ok) {
        ed_ui_toast(ED_TOAST_OK, "Saved all domains");
    } else {
        ed_ui_toast(ED_TOAST_WARN, "Some domains failed to save");
    }
}

static void do_bake_bcr(void) {
    EdBcrBakeStats st;
    memset(&st, 0, sizeof(st));
    if (ed_ws_anim_bake_bcr(g_ed.host, true, &st)) {
        double total_ms = st.fk_ms + st.pack_ms + st.disk_ms + st.upload_ms;
        ed_ui_toast(ED_TOAST_OK, "Baked creatures.bcr (%.2f ms)", total_ms);
    } else {
        ed_ui_toast(ED_TOAST_ERR, "Bake creatures.bcr failed");
    }
}

static void do_reload_shaders(void) {
    if (g_ed.host && g_ed.host->shaders) {
        sp_trigger_reload(g_ed.host->shaders, NULL);
        ed_ui_toast(ED_TOAST_INFO, "Recompiling shaders...");
    } else {
        ed_ui_toast(ED_TOAST_WARN, "ShaderForge unavailable");
    }
}

static void do_toggle_play_edit(bool from_editor_cam) {
    if (g_ed.mode == ED_MODE_PLAY) {
        if (g_ed.pie_active) {
            ed_pie_exit(g_ed.host);
        } else {
            ed_core_set_mode(ED_MODE_EDIT);
        }
    } else {
        (void)ed_pie_enter(g_ed.host, from_editor_cam);
    }
}

static void run_action(EdActionId act) {
    switch (act) {
        case ED_ACT_TOGGLE_PIE:
        case ED_ACT_TOGGLE_PIE_F1:
            do_toggle_play_edit(false);
            break;
        case ED_ACT_PLAY_FROM_HERE:
            do_toggle_play_edit(true);
            break;
        case ED_ACT_WS_1: ed_core_set_workspace(ED_WS_WORLD);      break;
        case ED_ACT_WS_2: ed_core_set_workspace(ED_WS_ECS);        break;
        case ED_ACT_WS_3: ed_core_set_workspace(ED_WS_PLAYGROUND); break;
        case ED_ACT_WS_4: ed_core_set_workspace(ED_WS_ANIMATE);    break;
        case ED_ACT_WS_5: ed_core_set_workspace(ED_WS_VFX);        break;
        case ED_ACT_WS_6: ed_core_set_workspace(ED_WS_STORY);      break;
        case ED_ACT_PALETTE:
            ed_core_open_palette(!g_ed.palette_open);
            break;
        case ED_ACT_SHORTCUTS:
            ed_core_open_shortcuts(!g_ed.shortcuts_open);
            break;
        case ED_ACT_CONSOLE:
            ed_core_toggle_console(false);
            break;
        case ED_ACT_UNDO:           do_undo(); break;
        case ED_ACT_REDO:           do_redo(); break;
        case ED_ACT_SAVE:           do_save_active(); break;
        case ED_ACT_SAVE_ALL:       do_save_all(); break;
        case ED_ACT_BAKE_BCR:       do_bake_bcr(); break;
        case ED_ACT_RELOAD_SHADERS: do_reload_shaders(); break;
        case ED_ACT_COLLAPSE_DOCKS:
            g_ed.docks[g_ed.ws].collapsed_all = !g_ed.docks[g_ed.ws].collapsed_all;
            break;
        case ED_ACT_CYCLE_PERF:
            g_ed.perf_mode = (EdPerfMode)(((uint32_t)g_ed.perf_mode + 1u) % 3u);
            break;
        case ED_ACT_PHOTO_MODE:
            ed_core_toggle_photo();
            break;
        case ED_ACT_TACTICAL_MAP:
            ed_core_toggle_tactical_map();
            break;
        case ED_ACT_SETTINGS:
            ed_core_toggle_settings();
            break;
        case ED_ACT_CODEX:
            ed_core_toggle_codex();
            break;
        case ED_ACT_FEATS:
            ed_core_toggle_feats();
            break;
        case ED_ACT_ESC:
            if (g_ed.drag_owner != ED_OWNER_NONE || ed_tx_in_progress() ||
                ed_gizmo_is_active(&g_ed.gizmo)) {
                cancel_active_interaction();
            } else if (g_ed.palette_open) {
                g_ed.palette_open = false;
            } else if (g_ed.shortcuts_open) {
                g_ed.shortcuts_open = false;
            } else if (g_ed.settings_open) {
                ed_core_open_settings(false);
            } else if (g_tmap_inited && g_tmap.modal_open) {
                g_tmap.modal_open = false;
            } else if (g_codex_inited && g_codex.modal_open) {
                ed_codex_close(&g_codex);
            } else if (g_feats_inited && g_feats.modal_open) {
                ed_feats_close(&g_feats);
            } else {
                memset(&g_ed.sel, 0, sizeof(g_ed.sel));
            }
            break;
        case ED_ACT_SIM_PAUSE:
            g_ed.sim_paused = !g_ed.sim_paused;
            apply_sim_ctrl(0u);
            break;
        case ED_ACT_SIM_STEP:
            g_ed.sim_paused = true;
            apply_sim_ctrl(1u);
            break;
        case ED_ACT_SIM_FREEZE_AI:
            g_ed.ai_frozen = !g_ed.ai_frozen;
            apply_sim_ctrl(0u);
            ed_ui_toast(ED_TOAST_INFO, g_ed.ai_frozen ? "AI Frozen" : "AI Resumed");
            break;
        case ED_ACT_SIM_EJECT:
            if (g_ed.mode == ED_MODE_SIM) {
                ed_core_set_mode(g_ed.pie_active ? ED_MODE_PLAY : ED_MODE_EDIT);
            } else {
                ed_core_set_mode(ED_MODE_SIM);
            }
            break;
        case ED_ACT_TOOL_SELECT: g_ed.gizmo.tool = ED_TOOL_SELECT; break;
        case ED_ACT_TOOL_MOVE:   g_ed.gizmo.tool = ED_TOOL_MOVE;   break;
        case ED_ACT_TOOL_ROTATE: g_ed.gizmo.tool = ED_TOOL_ROTATE; break;
        case ED_ACT_TOOL_SCALE:  g_ed.gizmo.tool = ED_TOOL_SCALE;  break;
        case ED_ACT_FOCUS_SEL:   focus_current_selection();        break;
        case ED_ACT_GAME_VIEW:   g_ed.game_view = !g_ed.game_view; break;
        case ED_ACT_NONE:
        case ED_ACT_WS_DELEGATE:
            break;
    }
}

static void cmd_run_action(void *user, uint32_t arg) {
    (void)user;
    run_action((EdActionId)arg);
}

static void cmd_toggle_keep_pie(void *user, uint32_t arg) {
    (void)user; (void)arg;
    g_ed.pie_keep_changes = !g_ed.pie_keep_changes;
    ed_ui_toast(ED_TOAST_INFO, "PIE Keep Changes: %s",
                g_ed.pie_keep_changes ? "ON" : "OFF");
}

static void cmd_toggle_space(void *user, uint32_t arg) {
    (void)user; (void)arg;
    g_ed.gizmo.space = (g_ed.gizmo.space == ED_SPACE_WORLD) ? ED_SPACE_LOCAL : ED_SPACE_WORLD;
}

static void cmd_toggle_snap(void *user, uint32_t arg) {
    (void)user; (void)arg;
    g_ed.gizmo.snap_on = !g_ed.gizmo.snap_on;
}

static void cmd_set_debug_view(void *user, uint32_t arg) {
    (void)user;
    if (g_ed.host && g_ed.host->set_debug_view) {
        g_ed.host->set_debug_view(g_ed.host->user, arg);
    }
}

static void open_ws_docks(EdWorkspace ws);

static void cmd_open_tool(void *user, uint32_t arg) {
    (void)user;
    if (g_ed.mode == ED_MODE_PLAY) {
        ed_core_set_mode(ED_MODE_EDIT);
    }
    g_ed.game_view = false;
    switch (arg) {
        case 0u: /* Materials Studio */
            ed_core_set_workspace(ED_WS_VFX);
            open_ws_docks(ED_WS_VFX);
            ed_ws_vfx_open_materials();
            break;
        case 1u: /* Prefabs */
            ed_core_set_workspace(ED_WS_WORLD);
            open_ws_docks(ED_WS_WORLD);
            ed_ws_world_set_left_tab(1);
            break;
        case 2u: /* Assets */
            ed_core_set_workspace(ED_WS_WORLD);
            open_ws_docks(ED_WS_WORLD);
            ed_ws_world_set_left_tab(2);
            break;
        case 3u: /* Pose Library & Anim Tools */
            ed_core_set_workspace(ED_WS_ANIMATE);
            open_ws_docks(ED_WS_ANIMATE);
            ed_ws_anim_open_tools(0);
            break;
        case 4u: /* Replay */
            ed_core_set_workspace(ED_WS_ECS);
            open_ws_docks(ED_WS_ECS);
            g_ed.docks[ED_WS_ECS].has_bottom = true;
            g_ed.docks[ED_WS_ECS].bottom_open = true;
            ed_ws_ecs_open_replay();
            break;
        case 5u: /* Profiler */
            ed_core_set_workspace(ED_WS_ECS);
            open_ws_docks(ED_WS_ECS);
            g_ed.docks[ED_WS_ECS].has_bottom = true;
            g_ed.docks[ED_WS_ECS].bottom_open = true;
            ed_ws_ecs_open_profiler();
            break;
        case 6u: /* AI FSM Graph */
            ed_core_set_workspace(ED_WS_ECS);
            open_ws_docks(ED_WS_ECS);
            g_ed.docks[ED_WS_ECS].has_bottom = true;
            g_ed.docks[ED_WS_ECS].bottom_open = true;
            ed_ws_ecs_open_ai_fsm();
            break;
        case 7u: /* Anim Blend Graph */
            ed_core_set_workspace(ED_WS_ANIMATE);
            open_ws_docks(ED_WS_ANIMATE);
            g_ed.docks[ED_WS_ANIMATE].has_bottom = true;
            g_ed.docks[ED_WS_ANIMATE].bottom_open = true;
            ed_ws_anim_open_graph();
            break;
        case 8u: /* Story Quest Graph */
            ed_core_set_workspace(ED_WS_STORY);
            open_ws_docks(ED_WS_STORY);
            g_ed.docks[ED_WS_STORY].has_bottom = true;
            g_ed.docks[ED_WS_STORY].bottom_open = true;
            ed_ws_story_open_graph();
            break;
        case 9u: /* Shader Code Editor */
            ed_core_set_workspace(ED_WS_VFX);
            open_ws_docks(ED_WS_VFX);
            g_ed.docks[ED_WS_VFX].has_bottom = true;
            g_ed.docks[ED_WS_VFX].bottom_open = true;
            g_ed.docks[ED_WS_VFX].bottom_h = 380.0f;
            ed_ws_vfx_open_code();
            break;
        case 10u: /* World Generator / Erosion */
            ed_core_set_workspace(ED_WS_WORLD);
            open_ws_docks(ED_WS_WORLD);
            ed_ws_world_set_brush_active(false);
            ed_ws_world_open_gen();
            break;
        case 11u: /* Wave & Formation Designer */
            ed_core_set_workspace(ED_WS_STORY);
            open_ws_docks(ED_WS_STORY);
            g_ed.docks[ED_WS_STORY].has_bottom = true;
            g_ed.docks[ED_WS_STORY].bottom_open = true;
            if (g_ed.docks[ED_WS_STORY].bottom_h < 340.0f) {
                g_ed.docks[ED_WS_STORY].bottom_h = 340.0f;
            }
            ed_ws_story_open_waves();
            break;
        case 12u: /* Load Eclipse Caldera */
            ed_core_set_workspace(ED_WS_WORLD);
            open_ws_docks(ED_WS_WORLD);
            if (g_ed.doc) (void)ed_ws_world_load_file(g_ed.host, g_ed.doc, "eclipse_caldera.json");
            break;
        case 13u: /* Load Dawn Citadel */
            ed_core_set_workspace(ED_WS_WORLD);
            open_ws_docks(ED_WS_WORLD);
            if (g_ed.doc) (void)ed_ws_world_load_file(g_ed.host, g_ed.doc, "dawn_citadel.json");
            break;
        case 14u: /* Level Doctor (Map Check) */
            ed_core_set_workspace(ED_WS_WORLD);
            open_ws_docks(ED_WS_WORLD);
            ed_ws_world_set_brush_active(false);
            ed_ws_world_open_doctor();
            break;
        case 15u: /* Atmosphere & Color Grading */
            ed_core_set_workspace(ED_WS_VFX);
            open_ws_docks(ED_WS_VFX);
            ed_ws_vfx_open_atmos();
            break;
        case 16u: /* Bow & Ballistics Tuner */
            ed_core_set_workspace(ED_WS_PLAYGROUND);
            open_ws_docks(ED_WS_PLAYGROUND);
            g_ed.docks[ED_WS_PLAYGROUND].has_bottom = true;
            g_ed.docks[ED_WS_PLAYGROUND].bottom_open = true;
            if (g_ed.docks[ED_WS_PLAYGROUND].bottom_h < 340.0f) {
                g_ed.docks[ED_WS_PLAYGROUND].bottom_h = 340.0f;
            }
            ed_ws_lab_open_bow_tuner();
            break;
        case 17u: /* Animation Quality Doctor */
            ed_core_set_workspace(ED_WS_ANIMATE);
            open_ws_docks(ED_WS_ANIMATE);
            ed_ws_anim_open_doctor();
            break;
        case 18u: /* Spline Scatter Tool */
            ed_core_set_workspace(ED_WS_WORLD);
            open_ws_docks(ED_WS_WORLD);
            ed_ws_world_open_spline();
            break;
        case 19u: /* Auto-Rig Templates */
            ed_core_set_workspace(ED_WS_ANIMATE);
            open_ws_docks(ED_WS_ANIMATE);
            ed_ws_anim_open_rig_tpl();
            break;
        case 20u: /* Load Autumn Sanctuary */
            ed_core_set_workspace(ED_WS_WORLD);
            open_ws_docks(ED_WS_WORLD);
            if (g_ed.doc) (void)ed_ws_world_load_file(g_ed.host, g_ed.doc, "autumn_sanctuary.json");
            break;
        case 21u: /* Visual Shader Graph (MSL) */
            ed_core_set_workspace(ED_WS_VFX);
            open_ws_docks(ED_WS_VFX);
            g_ed.docks[ED_WS_VFX].has_bottom = true;
            g_ed.docks[ED_WS_VFX].bottom_open = true;
            g_ed.docks[ED_WS_VFX].bottom_h = 390.0f;
            ed_ws_vfx_open_graph();
            break;
        case 22u: /* SFX & Synth Lab */
            ed_core_set_workspace(ED_WS_STORY);
            open_ws_docks(ED_WS_STORY);
            g_ed.docks[ED_WS_STORY].has_bottom = true;
            g_ed.docks[ED_WS_STORY].bottom_open = true;
            if (g_ed.docks[ED_WS_STORY].bottom_h < 380.0f) {
                g_ed.docks[ED_WS_STORY].bottom_h = 380.0f;
            }
            ed_ws_story_open_sfx_lab();
            break;
        case 23u: /* 2D Animation BlendSpace */
            ed_core_set_workspace(ED_WS_ANIMATE);
            open_ws_docks(ED_WS_ANIMATE);
            g_ed.docks[ED_WS_ANIMATE].has_bottom = true;
            g_ed.docks[ED_WS_ANIMATE].bottom_open = true;
            if (g_ed.docks[ED_WS_ANIMATE].bottom_h < 320.0f) {
                g_ed.docks[ED_WS_ANIMATE].bottom_h = 320.0f;
            }
            ed_ws_anim_open_blendspace();
            break;
        case 24u: /* Dynamic Light Rig */
            ed_core_set_workspace(ED_WS_WORLD);
            open_ws_docks(ED_WS_WORLD);
            if (g_ed.docks[ED_WS_WORLD].right_w < 320.0f) {
                g_ed.docks[ED_WS_WORLD].right_w = 320.0f;
            }
            ed_ws_world_open_lights();
            break;
        case 25u: /* Story & Lore Writer */
            ed_core_set_workspace(ED_WS_STORY);
            open_ws_docks(ED_WS_STORY);
            g_ed.docks[ED_WS_STORY].has_bottom = true;
            g_ed.docks[ED_WS_STORY].bottom_open = true;
            if (g_ed.docks[ED_WS_STORY].bottom_h < 390.0f) {
                g_ed.docks[ED_WS_STORY].bottom_h = 390.0f;
            }
            ed_ws_story_open_lore_editor();
            break;
        case 26u: /* Load Storm Spires */
            ed_core_set_workspace(ED_WS_WORLD);
            open_ws_docks(ED_WS_WORLD);
            if (g_ed.doc) (void)ed_ws_world_load_file(g_ed.host, g_ed.doc, "storm_spires.json");
            break;
        default:
            break;
    }
}

static void cmd_open_keybinds(void *user, uint32_t arg) {
    (void)user; (void)arg;
    EdSettingsState *st = ed_core_settings();
    if (st) st->active_tab = ED_SET_TAB_KEYBINDS;
    ed_core_open_settings(true);
}

static void cmd_quit_app(void *user, uint32_t arg) {
    (void)user; (void)arg;
    if (g_ed.host && g_ed.host->request_quit) {
        g_ed.host->request_quit(g_ed.host->user);
    }
}

static void cmd_capture_gputrace(void *user, uint32_t arg) {
    (void)user; (void)arg;
    EdProfiler *prof = ed_core_profiler();
    char reason[ED_PROF_STATUS_MAX];
    reason[0] = '\0';
    if (!ed_profiler_can_capture(prof, reason, sizeof(reason))) {
        ed_ui_toast(ED_TOAST_WARN, "%s",
                    reason[0] ? reason : "Launch with MTL_CAPTURE_ENABLED=1 for .gputrace");
        return;
    }
    if (ed_profiler_request_capture(prof)) {
        ed_ui_toast(ED_TOAST_OK, "Armed .gputrace capture (~/Desktop)");
    } else {
        ed_ui_toast(ED_TOAST_ERR, "%s",
                    prof->status_msg[0] ? prof->status_msg : "Failed to start .gputrace capture");
    }
}

static bool con_hook_debugview(void *u, uint32_t view_idx) {
    (void)u;
    if (!g_ed.host || !g_ed.host->set_debug_view) return false;
    g_ed.host->set_debug_view(g_ed.host->user, view_idx);
    return true;
}

static bool con_hook_reload_shaders(void *u) {
    (void)u;
    do_reload_shaders();
    return true;
}

static bool con_hook_save(void *u, const char *path_or_null) {
    (void)u; (void)path_or_null;
    do_save_all();
    return true;
}

static bool con_hook_load(void *u, const char *path_or_null) {
    (void)u; (void)path_or_null;
    if (!g_ed.doc) return false;
    bool ok = ed_persist_load_all(g_ed.host, g_ed.doc);
    if (ok) sync_doc_to_host_gpu(g_ed.host, g_ed.doc);
    return ok;
}

static bool con_hook_stats(void *u, EdConsole *con) {
    (void)u;
    ed_console_log(con, ED_CON_LVL_INFO, ED_CON_CAT_GEN,
                   "FPS %.1f | GPU %.2f ms | mode=%u ws=%s | props=%u plats=%u",
                   g_ed.smooth_fps, g_ed.smooth_gpu_ms,
                   (unsigned)g_ed.mode, ed_core_workspace_name(g_ed.ws),
                   g_ed.doc ? g_ed.doc->prop_count : 0u,
                   g_ed.doc ? g_ed.doc->platform_count : 0u);
    return true;
}

static void ensure_console_init(void) {
    if (g_console_inited) return;
    EdConsoleHooks hooks;
    memset(&hooks, 0, sizeof(hooks));
    hooks.debugview      = con_hook_debugview;
    hooks.reload_shaders = con_hook_reload_shaders;
    hooks.save           = con_hook_save;
    hooks.load           = con_hook_load;
    hooks.stats          = con_hook_stats;
    ed_console_init(&g_console, &hooks);
    g_console_inited = true;
}

static void ensure_profiler_init(void) {
    if (g_profiler_inited) return;
    ed_profiler_init(&g_profiler);
    g_profiler_inited = true;
    g_prof_host_driven = false;
    g_prof_last_total = 0u;
    g_prof_last_host_frame = UINT64_MAX;
}

static void reg_cmd(const char *label, const char *cat, const char *keycap,
                    char prefix, EdCmdFn fn, uint32_t arg) {
    EdCmdItem it;
    memset(&it, 0, sizeof(it));
    snprintf(it.label, sizeof(it.label), "%s", label);
    snprintf(it.category, sizeof(it.category), "%s", cat);
    if (keycap) snprintf(it.keycap, sizeof(it.keycap), "%s", keycap);
    it.prefix = prefix;
    it.ws_mask = 0xFFu;
    it.arg = arg;
    it.fn = fn;
    (void)ed_core_register_cmd(&it);
}

static void register_builtin_cmds(void) {
    reg_cmd("Switch to World",        "Workspace", "⌘1",   '>', on_jump_ws, ED_WS_WORLD);
    reg_cmd("Switch to ECS",          "Workspace", "⌘2",   '>', on_jump_ws, ED_WS_ECS);
    reg_cmd("Switch to Playground",   "Workspace", "⌘3",   '>', on_jump_ws, ED_WS_PLAYGROUND);
    reg_cmd("Switch to Animate",      "Workspace", "⌘4",   '>', on_jump_ws, ED_WS_ANIMATE);
    reg_cmd("Switch to VFX",          "Workspace", "⌘5",   '>', on_jump_ws, ED_WS_VFX);
    reg_cmd("Switch to Story",        "Workspace", "⌘6",   '>', on_jump_ws, ED_WS_STORY);

    reg_cmd("Toggle Play / Edit (PIE)", "PIE",     "Tab",  '>', cmd_run_action, ED_ACT_TOGGLE_PIE);
    reg_cmd("Play From Here",           "PIE",     "⇧Tab", '>', cmd_run_action, ED_ACT_PLAY_FROM_HERE);
    reg_cmd("Toggle PIE Keep Changes",  "PIE",     "",     '>', cmd_toggle_keep_pie, 0u);
    reg_cmd("Eject / Simulate (SIE)",   "PIE",     "F8",   '>', cmd_run_action, ED_ACT_SIM_EJECT);

    reg_cmd("Undo",                   "Edit",      "⌘Z",   '>', cmd_run_action, ED_ACT_UNDO);
    reg_cmd("Redo",                   "Edit",      "⇧⌘Z",  '>', cmd_run_action, ED_ACT_REDO);
    reg_cmd("Save Active Domain",     "File",      "⌘S",   '>', cmd_run_action, ED_ACT_SAVE);
    reg_cmd("Save All Domains",       "File",      "⌥⌘S",  '>', cmd_run_action, ED_ACT_SAVE_ALL);
    reg_cmd("Bake creatures.bcr",     "Build",     "⌘B",   '>', cmd_run_action, ED_ACT_BAKE_BCR);
    reg_cmd("Recompile Shaders",      "Shader",    "⇧⌘R",  '/', cmd_run_action, ED_ACT_RELOAD_SHADERS);

    reg_cmd("Collapse / Restore Docks", "View",    "⌘\\",  '>', cmd_run_action, ED_ACT_COLLAPSE_DOCKS);
    reg_cmd("Toggle Game View",         "View",    "G",    '>', cmd_run_action, ED_ACT_GAME_VIEW);
    reg_cmd("Cycle Perf Overlay",       "View",    "F3",   '>', cmd_run_action, ED_ACT_CYCLE_PERF);
    reg_cmd("Toggle Photo Mode",        "View",    "O",    '>', cmd_run_action, ED_ACT_PHOTO_MODE);
    reg_cmd("Tactical Map",             "View",    "M",    '>', cmd_run_action, ED_ACT_TACTICAL_MAP);
    reg_cmd("Lore Codex & Bestiary",    "View",    "J",    '>', cmd_run_action, ED_ACT_CODEX);
    reg_cmd("Feats & Achievements",     "View",    "⇧J",   '>', cmd_run_action, ED_ACT_FEATS);
    reg_cmd("Settings",                 "App",     "⌘,",   '>', cmd_run_action, ED_ACT_SETTINGS);
    reg_cmd("Shortcut Cheat Sheet",     "Help",    "?",    '>', cmd_run_action, ED_ACT_SHORTCUTS);
    reg_cmd("Toggle Developer Console", "Tools",   "`",    '>', cmd_run_action, ED_ACT_CONSOLE);
    reg_cmd("Open Materials Studio",    "Tools",   "",     '>', cmd_open_tool,  0u);
    reg_cmd("Open Prefabs Library",     "Tools",   "",     '>', cmd_open_tool,  1u);
    reg_cmd("Open Asset Browser",       "Tools",   "",     '>', cmd_open_tool,  2u);
    reg_cmd("Open Pose Library",        "Tools",   "",     '>', cmd_open_tool,  3u);
    reg_cmd("Open Replay Recorder",     "Tools",   "",     '>', cmd_open_tool,        4u);
    reg_cmd("Profiler",                 "Tools",   "",     '>', cmd_open_tool,        5u);
    reg_cmd("AI FSM Graph",             "Tools",   "",     '>', cmd_open_tool,        6u);
    reg_cmd("Anim Blend Graph",         "Tools",   "",     '>', cmd_open_tool,        7u);
    reg_cmd("Story Quest Graph",         "Tools",   "",     '>', cmd_open_tool,        8u);
    reg_cmd("Shader Code Editor",        "Tools",   "",     '>', cmd_open_tool,        9u);
    reg_cmd("Visual Shader Graph (MSL)", "Tools",   "",     '>', cmd_open_tool,        21u);
    reg_cmd("World Generator / Erosion", "Tools",   "",     '>', cmd_open_tool,        10u);
    reg_cmd("Wave & Formation Designer", "Tools",   "",     '>', cmd_open_tool,        11u);
    reg_cmd("SFX & Synth Lab",           "Tools",   "",     '>', cmd_open_tool,        22u);
    reg_cmd("Story & Lore Writer",       "Tools",   "",     '>', cmd_open_tool,        25u);
    reg_cmd("2D Animation BlendSpace",   "Tools",   "",     '>', cmd_open_tool,        23u);
    reg_cmd("Load Eclipse Caldera",      "Level",   "",     '>', cmd_open_tool,        12u);
    reg_cmd("Load Dawn Citadel",          "Level",   "",     '>', cmd_open_tool,        13u);
    reg_cmd("Load Autumn Sanctuary",      "Level",   "",     '>', cmd_open_tool,        20u);
    reg_cmd("Load Storm Spires",          "Level",   "",     '>', cmd_open_tool,        26u);
    reg_cmd("Level Doctor (Map Check)",   "Tools",   "",     '>', cmd_open_tool,        14u);
    reg_cmd("Spline Scatter Tool",        "Tools",   "",     '>', cmd_open_tool,        18u);
    reg_cmd("Dynamic Light Rig",          "Tools",   "",     '>', cmd_open_tool,        24u);
    reg_cmd("Atmosphere & Color Grading", "Tools",   "",     '>', cmd_open_tool,        15u);
    reg_cmd("Bow & Ballistics Tuner",     "Tools",   "",     '>', cmd_open_tool,        16u);
    reg_cmd("Animation Quality Doctor",   "Tools",   "",     '>', cmd_open_tool,        17u);
    reg_cmd("Auto-Rig Templates",         "Tools",   "",     '>', cmd_open_tool,        19u);
    reg_cmd("Keybinds",                   "Settings","",     '>', cmd_open_keybinds,    0u);
    reg_cmd("Capture .gputrace",          "Tools",   "",     '>', cmd_capture_gputrace, 0u);
    reg_cmd("Quit Sunstring",             "App",     "⌘Q",   '>', cmd_quit_app,         0u);

    reg_cmd("Tool: Select",           "Transform", "Q",    '>', cmd_run_action, ED_ACT_TOOL_SELECT);
    reg_cmd("Tool: Move",             "Transform", "W",    '>', cmd_run_action, ED_ACT_TOOL_MOVE);
    reg_cmd("Tool: Rotate",           "Transform", "E",    '>', cmd_run_action, ED_ACT_TOOL_ROTATE);
    reg_cmd("Tool: Scale",            "Transform", "R",    '>', cmd_run_action, ED_ACT_TOOL_SCALE);
    reg_cmd("Toggle World / Local",   "Transform", "",     '>', cmd_toggle_space, 0u);
    reg_cmd("Toggle Grid Snap",       "Transform", "",     '>', cmd_toggle_snap, 0u);
    reg_cmd("Focus Selection",        "Viewport",  "F",    '>', cmd_run_action, ED_ACT_FOCUS_SEL);

    reg_cmd("Pause / Resume Sim",     "Sim",       "F5",   '>', cmd_run_action, ED_ACT_SIM_PAUSE);
    reg_cmd("Step 1 Sim Tick",        "Sim",       "F6",   '>', cmd_run_action, ED_ACT_SIM_STEP);
    reg_cmd("Freeze / Unfreeze AI",   "Sim",       "F7",   '>', cmd_run_action, ED_ACT_SIM_FREEZE_AI);

    static const char *const kDbgNames[10] = {
        "Debug View 0: Final Lit",
        "Debug View 1: Albedo",
        "Debug View 2: World Normal",
        "Debug View 3: Roughness",
        "Debug View 4: Metallic / AO",
        "Debug View 5: Depth",
        "Debug View 6: Shadow Cascade",
        "Debug View 7: GTAO",
        "Debug View 8: Emissive",
        "Debug View 9: Overdraw",
    };
    for (uint32_t i = 0u; i < 10u; ++i) {
        reg_cmd(kDbgNames[i], "Shader", "", '/', cmd_set_debug_view, i);
    }
}

/* -------------------------------------------------------------------------- */
/* 5. Top Workspace Bar (32 pt), Status Bar (22 pt) & PIE Border              */
/* -------------------------------------------------------------------------- */

static float btn_w_for(const char *label, float pad, float min_w) {
    float tw = ed_ui_measure_text(label, ED_FONT_UI);
    float w = ceilf(tw + pad);
    return w < min_w ? min_w : w;
}

static void draw_top_bar(EdRect r, float dpr) {
    if (r.w <= 0.0f || r.h <= 0.0f) return;
    const float hl = 1.0f / (dpr > 0.0f ? dpr : 1.0f);
    ed_ui_set_layer(ED_LAYER_BASE);
    ed_ui_draw_rect(r, 0.0f, ED_COL_DOCK_BG, 0u, 0.0f);
    ed_ui_draw_line((EdVec2){ r.x, r.y + r.h - hl * 0.5f },
                    (EdVec2){ r.x + r.w, r.y + r.h - hl * 0.5f },
                    hl, ED_COL_BORDER, false);

    const float bh = 22.0f;
    const float by = ed_ui_snap_pt(r.y + (r.h - bh) * 0.5f, dpr);
    const float gap = 3.0f;
    const bool compact = (r.w < 1120.0f);

    /* Left: 6 workspace tabs */
    float lx = r.x + 6.0f;
    for (uint32_t i = 0u; i < ED_WS_COUNT; ++i) {
        const char *lbl = compact ? kWsNames[i] : kWsTabLabels[i];
        float bw = btn_w_for(lbl, 16.0f, compact ? 44.0f : 56.0f);
        EdRect br = { lx, by, bw, bh };
        bool active = ((uint32_t)g_ed.ws == i);
        if (ed_ui_button_at(br, lbl, active ? ED_BTN_PRIMARY : ED_BTN_GHOST)) {
            ed_core_set_workspace((EdWorkspace)i);
        }
        if (i != (uint32_t)ED_WS_ECS && ed_undo_is_dirty(ws_to_domain((EdWorkspace)i))) {
            ed_ui_draw_circle((EdVec2){ br.x + br.w - 4.5f, br.y + 4.5f },
                              2.2f, ED_COL_GOLD, 0u, 0.0f);
        }
        lx += bw + gap;
    }

    /* Right: FPS/GPU pill, ?, Cmd+K, Save, Redo, Undo */
    float rx = r.x + r.w - 6.0f;

    if (g_ed.perf_mode != ED_PERF_OFF) {
        char perf[40];
        snprintf(perf, sizeof(perf), "%.0f FPS | %.1f ms",
                 (double)g_ed.smooth_fps, (double)g_ed.smooth_gpu_ms);
        float pw = ceilf(ed_ui_measure_text(perf, ED_FONT_MONO) + 14.0f);
        if (pw < 108.0f) pw = 108.0f;
        rx -= pw;
        EdRect pr = { rx, by, pw, bh };
        uint32_t pcol = ED_COL_OK;
        if (g_ed.smooth_gpu_ms > 16.67f)      pcol = ED_COL_ERR;
        else if (g_ed.smooth_gpu_ms > 8.33f)  pcol = ED_COL_WARN;
        ed_ui_draw_rect(pr, ED_UI_RAD_CTRL, ED_COL_INPUT_WELL, ED_COL_BORDER, hl);
        ed_ui_label_at(pr, perf, ED_FONT_MONO, pcol, 0);
        rx -= 4.0f;
    }

    {
        float w = 24.0f;
        rx -= w;
        if (ed_ui_button_at((EdRect){ rx, by, w, bh }, "?",
                            g_ed.shortcuts_open ? ED_BTN_PRIMARY : ED_BTN_GHOST)) {
            run_action(ED_ACT_SHORTCUTS);
        }
        if (ed_ui_is_item_hovered()) ed_ui_tooltip("Shortcuts (?)");
        rx -= gap;
    }
    {
        float w = 36.0f;
        rx -= w;
        if (ed_ui_button_at((EdRect){ rx, by, w, bh }, "⌘K",
                            g_ed.palette_open ? ED_BTN_PRIMARY : ED_BTN_DEFAULT)) {
            run_action(ED_ACT_PALETTE);
        }
        if (ed_ui_is_item_hovered()) ed_ui_tooltip("Command Palette (⌘K)");
        rx -= 6.0f;
    }
    {
        bool any_dirty = (ed_undo_dirty_mask() != 0u);
        const char *slbl = any_dirty ? "Save •" : "Save";
        float w = btn_w_for(slbl, 14.0f, 48.0f);
        rx -= w;
        if (ed_ui_button_at((EdRect){ rx, by, w, bh }, slbl,
                            any_dirty ? ED_BTN_PRIMARY : ED_BTN_DEFAULT)) {
            do_save_active();
        }
        if (ed_ui_is_item_hovered()) ed_ui_tooltip("Save Active (⌘S) / All (⌥⌘S)");
        rx -= gap;
    }
    {
        float w = 44.0f;
        rx -= w;
        bool can_r = ed_undo_can_redo();
        if (ed_ui_button_at((EdRect){ rx, by, w, bh }, "Redo",
                            can_r ? ED_BTN_DEFAULT : ED_BTN_GHOST) && can_r) {
            do_redo();
        }
        if (ed_ui_is_item_hovered()) ed_ui_tooltip("Redo (⇧⌘Z)");
        rx -= gap;
    }
    {
        float w = 44.0f;
        rx -= w;
        bool can_u = ed_undo_can_undo();
        if (ed_ui_button_at((EdRect){ rx, by, w, bh }, "Undo",
                            can_u ? ED_BTN_DEFAULT : ED_BTN_GHOST) && can_u) {
            do_undo();
        }
        if (ed_ui_is_item_hovered()) ed_ui_tooltip("Undo (⌘Z)");
        rx -= 6.0f;
    }

    /* Center: Play/Stop, Pause, Step, Keep */
    const float w_play  = 58.0f;
    const float w_pause = 48.0f;
    const float w_step  = 42.0f;
    const float w_keep  = 44.0f;
    const float cw = w_play + w_pause + w_step + w_keep + gap * 3.0f;
    float avail = rx - lx;
    if (avail >= cw + 8.0f) {
        float cx = ed_ui_snap_pt(r.x + (r.w - cw) * 0.5f, dpr);
        if (cx < lx + 4.0f) cx = lx + 4.0f;
        if (cx + cw > rx - 4.0f) cx = rx - 4.0f - cw;

        const char *plbl = g_ed.pie_active ? "Stop" : "▶ Play";
        if (ed_ui_button_at((EdRect){ cx, by, w_play, bh }, plbl,
                            g_ed.pie_active ? ED_BTN_DANGER : ED_BTN_PRIMARY)) {
            do_toggle_play_edit(false);
        }
        if (ed_ui_is_item_hovered()) ed_ui_tooltip("Play / Edit (Tab) | From Here (⇧Tab)");
        cx += w_play + gap;

        if (ed_ui_button_at((EdRect){ cx, by, w_pause, bh }, "Pause",
                            g_ed.sim_paused ? ED_BTN_PRIMARY : ED_BTN_DEFAULT)) {
            run_action(ED_ACT_SIM_PAUSE);
        }
        if (ed_ui_is_item_hovered()) ed_ui_tooltip("Pause / Resume Sim (F5)");
        cx += w_pause + gap;

        if (ed_ui_button_at((EdRect){ cx, by, w_step, bh }, "Step", ED_BTN_DEFAULT)) {
            run_action(ED_ACT_SIM_STEP);
        }
        if (ed_ui_is_item_hovered()) ed_ui_tooltip("Step 1 Tick (F6)");
        cx += w_step + gap;

        if (ed_ui_button_at((EdRect){ cx, by, w_keep, bh }, "Keep",
                            g_ed.pie_keep_changes ? ED_BTN_PRIMARY : ED_BTN_GHOST)) {
            cmd_toggle_keep_pie(NULL, 0u);
        }
        if (ed_ui_is_item_hovered()) ed_ui_tooltip("Keep PIE Changes on Exit");
    } else if (avail >= w_play + 8.0f) {
        float cx = ed_ui_snap_pt(lx + (avail - w_play) * 0.5f, dpr);
        const char *plbl = g_ed.pie_active ? "Stop" : "▶ Play";
        if (ed_ui_button_at((EdRect){ cx, by, w_play, bh }, plbl,
                            g_ed.pie_active ? ED_BTN_DANGER : ED_BTN_PRIMARY)) {
            do_toggle_play_edit(false);
        }
    }
}

static void draw_status_bar(EdRect r, float dpr) {
    if (r.w <= 0.0f || r.h <= 0.0f) return;
    const float hl = 1.0f / (dpr > 0.0f ? dpr : 1.0f);
    ed_ui_set_layer(ED_LAYER_BASE);
    ed_ui_draw_rect(r, 0.0f, ED_COL_DOCK_BG, 0u, 0.0f);
    ed_ui_draw_line((EdVec2){ r.x, r.y + hl * 0.5f },
                    (EdVec2){ r.x + r.w, r.y + hl * 0.5f },
                    hl, ED_COL_BORDER, false);

    const char *mode_s = (g_ed.mode == ED_MODE_SIM) ? "SIM" :
                         (g_ed.pie_active ? "PIE" : "EDIT");
    const char *tool_s = kToolNames[(uint32_t)g_ed.gizmo.tool & 3u];
    const char *spc_s  = (g_ed.gizmo.space == ED_SPACE_LOCAL) ? "Local" : "World";
    const char *snap_s = g_ed.gizmo.snap_on ? "Snap:ON" : "Snap:OFF";

    char left[160];
    snprintf(left, sizeof(left), "%s  |  %s (%s)  |  %s  |  %s",
             mode_s, tool_s, spc_s, snap_s,
             g_ed.sel.kind == ED_SEL_NONE ? "No selection" : "1 selected");

    char right[160];
    uint32_t dm = ed_undo_dirty_mask();
    snprintf(right, sizeof(right), "%s  |  Cam %.1f, %.1f, %.1f  |  Tab: Play",
             dm ? "Unsaved •" : "Saved",
             (double)g_ed.cam.pos[0], (double)g_ed.cam.pos[1], (double)g_ed.cam.pos[2]);

    float half = r.w * 0.5f - 10.0f;
    if (half > 20.0f) {
        ed_ui_label_at((EdRect){ r.x + 8.0f, r.y, half, r.h },
                       left, ED_FONT_UI_SM, ED_COL_TEXT_SECONDARY, -1);
        ed_ui_label_at((EdRect){ r.x + r.w - 8.0f - half, r.y, half, r.h },
                       right, ED_FONT_MONO,
                       dm ? ED_COL_GOLD : ED_COL_TEXT_MUTED, 1);
    }
}

static void draw_pie_border(float w_pt, float h_pt) {
    if (!g_ed.pie_active) return;
    uint32_t col = g_ed.pie_keep_changes ? ED_COL_OK : ED_COL_WARN;
    ed_ui_set_layer(ED_LAYER_OVERLAY);
    ed_ui_draw_rect((EdRect){ 0.0f, 0.0f, w_pt, h_pt }, 0.0f, 0u, col, 2.0f);
    if (g_ed.mode == ED_MODE_PLAY) {
        const char *txt = g_ed.pie_keep_changes
            ? "PIE (Keep ON) • Tab: Edit"
            : "PIE • Tab: Edit";
        float pw = ceilf(ed_ui_measure_text(txt, ED_FONT_UI_SM) + 18.0f);
        if (pw < 120.0f) pw = 120.0f;
        EdRect pr = { (w_pt - pw) * 0.5f, 8.0f, pw, 20.0f };
        ed_ui_draw_rect(pr, ED_UI_RAD_CTRL, ED_COL_DOCK_BG, col, 1.0f);
        ed_ui_label_at(pr, txt, ED_FONT_UI_SM, col, 0);
    }
}

static void draw_full_perf_overlay(EdRect vp, float dpr) {
    if (g_ed.perf_mode != ED_PERF_FULL) return;
    if (vp.w < 240.0f || vp.h < 90.0f) return;
    const float hl = 1.0f / (dpr > 0.0f ? dpr : 1.0f);
    EdRect box = { vp.x + vp.w - 228.0f, vp.y + 8.0f, 220.0f, 68.0f };
    ed_ui_set_layer(ED_LAYER_OVERLAY);
    ed_ui_draw_rect(box, ED_UI_RAD_CARD, ED_COL_DOCK_BG, ED_COL_BORDER, hl);

    char l0[64], l1[64], l2[64];
    float cpu_ms = (g_ed.host && g_ed.host->profiler) ? g_ed.host->profiler->cpu_wall_ms : 0.0f;
    snprintf(l0, sizeof(l0), "FPS %.1f  GPU %.2f ms", (double)g_ed.smooth_fps, (double)g_ed.smooth_gpu_ms);
    snprintf(l1, sizeof(l1), "CPU %.2f ms  Prims %u", (double)cpu_ms, g_ed.audit.prim_count);
    snprintf(l2, sizeof(l2), "Draws %u  Budget 8.33 ms", g_ed.audit.draw_calls);

    ed_ui_label_at((EdRect){ box.x + 8.0f, box.y + 6.0f,  box.w - 16.0f, 18.0f }, l0, ED_FONT_MONO, ED_COL_TEXT_PRIMARY, -1);
    ed_ui_label_at((EdRect){ box.x + 8.0f, box.y + 25.0f, box.w - 16.0f, 18.0f }, l1, ED_FONT_MONO, ED_COL_TEXT_SECONDARY, -1);
    ed_ui_label_at((EdRect){ box.x + 8.0f, box.y + 44.0f, box.w - 16.0f, 18.0f }, l2, ED_FONT_MONO, ED_COL_TEXT_MUTED, -1);
}

/* -------------------------------------------------------------------------- */
/* 6. Public Core Lifecycle, Mode & Workspace API                             */
/* -------------------------------------------------------------------------- */

bool ed_core_validate_shortcuts(void) {
    for (uint32_t i = 0u; i < kShortcutCount; ++i) {
        const EdShortcutDesc *a = &kShortcuts[i];
        for (uint32_t j = i + 1u; j < kShortcutCount; ++j) {
            const EdShortcutDesc *b = &kShortcuts[j];
            if ((a->ctx_mask & b->ctx_mask) != 0u &&
                a->mods == b->mods &&
                a->key == b->key) {
                fprintf(stderr, "[ed_core] duplicate shortcut: '%s' (%s) vs '%s' (%s)\n",
                        a->label, a->scope, b->label, b->scope);
                return false;
            }
        }
    }
    return true;
}

const EdShortcutDesc *ed_core_shortcuts_table(uint32_t *out_count) {
    if (out_count) *out_count = kShortcutCount;
    return kShortcuts;
}

bool ed_core_register_cmd(const EdCmdItem *item) {
    if (!item || !item->label[0]) return false;
    if (g_ed.cmd_count >= ED_UI_MAX_CMDS) return false;
    g_ed.cmds[g_ed.cmd_count++] = *item;
    return true;
}

void ed_core_open_palette(bool open) {
    g_ed.palette_open = open;
    if (open) {
        g_ed.shortcuts_open = false;
        if (g_ed.settings_open) ed_core_open_settings(false);
        if (g_tmap_inited) g_tmap.modal_open = false;
        if (g_codex_inited) ed_codex_close(&g_codex);
        if (g_feats_inited) ed_feats_close(&g_feats);
    }
}

void ed_core_open_shortcuts(bool open) {
    g_ed.shortcuts_open = open;
    if (open) {
        g_ed.palette_open = false;
        if (g_ed.settings_open) ed_core_open_settings(false);
        if (g_tmap_inited) g_tmap.modal_open = false;
        if (g_codex_inited) ed_codex_close(&g_codex);
        if (g_feats_inited) ed_feats_close(&g_feats);
    }
}

bool ed_core_in_app_bundle(void) {
    @autoreleasepool {
        NSString *bp = [NSBundle mainBundle].bundlePath;
        return (bp != nil && [bp hasSuffix:@".app"]);
    }
}

static NSString *ed_core_user_dir_ns(bool create_dir) {
    if (!ed_core_in_app_bundle()) return nil;
    NSArray<NSString *> *dirs =
        NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES);
    NSString *base = (dirs.count > 0)
        ? dirs.firstObject
        : [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support"];
    if (!base.length) return nil;
    NSString *bow = [base stringByAppendingPathComponent:@"bow"];
    if (create_dir) {
        [[NSFileManager defaultManager] createDirectoryAtPath:bow
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:nil];
    }
    return bow;
}

const char *ed_core_user_write_dir(void) {
    static char s_user_dir[1024];
    @autoreleasepool {
        NSString *bow = ed_core_user_dir_ns(true);
        if (!bow || !bow.UTF8String) return NULL;
        snprintf(s_user_dir, sizeof(s_user_dir), "%s", bow.UTF8String);
        return s_user_dir;
    }
}

static NSString *ed_core_map_user_overlay(const char *rel_or_dev, NSString *user_dir) {
    if (!rel_or_dev || !rel_or_dev[0] || !user_dir.length) return nil;
    NSString *in_s = [NSString stringWithUTF8String:rel_or_dev];
    if (!in_s.length) return nil;

    NSString *rel = nil;
    if ([in_s hasPrefix:@"/"]) {
        NSString *std_in = [in_s stringByStandardizingPath];
        NSString *std_ud = [user_dir stringByStandardizingPath];
        if ([std_in isEqualToString:std_ud] ||
            [std_in hasPrefix:[std_ud stringByAppendingString:@"/"]]) {
            return std_in;
        }
        NSString *bp = [[NSBundle mainBundle].bundlePath stringByStandardizingPath];
        NSString *res = [bp stringByAppendingPathComponent:@"Contents/Resources"];
        if (res.length && [std_in hasPrefix:[res stringByAppendingString:@"/"]]) {
            rel = [std_in substringFromIndex:res.length + 1u];
        } else if (bp.length && [std_in hasPrefix:[bp stringByAppendingString:@"/"]]) {
            rel = [std_in substringFromIndex:bp.length + 1u];
        } else {
            return nil; /* external absolute path (e.g. ~/Desktop, /tmp) */
        }
    } else {
        rel = in_s;
    }

    while ([rel hasPrefix:@"./"]) {
        rel = [rel substringFromIndex:2u];
    }
    while ([rel hasPrefix:@"/"]) {
        rel = [rel substringFromIndex:1u];
    }
    if (!rel.length || [rel isEqualToString:@"."]) return user_dir;
    if ([rel isEqualToString:@"build/ed_layout.json"]) {
        rel = @"ed_layout.json";
    }
    return [user_dir stringByAppendingPathComponent:rel];
}

void ed_core_resolve_write_path(const char *rel_or_dev, char *out, size_t cap) {
    if (!out || cap == 0u) return;
    if (!rel_or_dev || !rel_or_dev[0]) { out[0] = '\0'; return; }
    char tmp[1024];
    snprintf(tmp, sizeof(tmp), "%s", rel_or_dev);
    @autoreleasepool {
        NSString *ud = ed_core_user_dir_ns(true);
        if (ud) {
            NSString *mapped = ed_core_map_user_overlay(tmp, ud);
            if (mapped.length && mapped.UTF8String) {
                NSString *parent = [mapped stringByDeletingLastPathComponent];
                if (parent.length) {
                    [[NSFileManager defaultManager] createDirectoryAtPath:parent
                                              withIntermediateDirectories:YES
                                                               attributes:nil
                                                                    error:nil];
                }
                snprintf(tmp, sizeof(tmp), "%s", mapped.UTF8String);
            }
        }
    }
    snprintf(out, cap, "%s", tmp);
}

void ed_core_resolve_read_path(const char *rel_or_dev, char *out, size_t cap) {
    if (!out || cap == 0u) return;
    if (!rel_or_dev || !rel_or_dev[0]) { out[0] = '\0'; return; }
    char tmp[1024];
    snprintf(tmp, sizeof(tmp), "%s", rel_or_dev);
    @autoreleasepool {
        NSString *ud = ed_core_user_dir_ns(false);
        if (ud) {
            NSString *mapped = ed_core_map_user_overlay(tmp, ud);
            if (mapped.length && mapped.UTF8String &&
                [[NSFileManager defaultManager] fileExistsAtPath:mapped]) {
                snprintf(tmp, sizeof(tmp), "%s", mapped.UTF8String);
            }
        }
    }
    snprintf(out, cap, "%s", tmp);
}

EdConsole *ed_core_console(void) {
    ensure_console_init();
    return &g_console;
}

EdProfiler *ed_core_profiler(void) {
    ensure_profiler_init();
    return &g_profiler;
}

static void ensure_photo_init(void) {
    if (g_photo_inited) return;
    ed_photo_init(&g_photo);
    g_photo_inited = true;
}

EdPhotoState *ed_core_photo(void) {
    ensure_photo_init();
    return &g_photo;
}

void ed_core_toggle_photo(void) {
    ensure_photo_init();
    bool next = !g_photo.active;
    ed_photo_set_active(&g_photo, next, g_photo.mood_idx);
    if (next && g_ed.mode != ED_MODE_PLAY) {
        ed_core_set_mode(ED_MODE_PLAY);
    }
}

static void tmap_on_click(EdTMapClickKind kind, float wx, float wy, float wz, void *user) {
    (void)user;
    if (g_ed.mode == ED_MODE_PLAY) {
        if (g_ed.host && g_ed.host->tmap_can_teleport && g_ed.host->story.teleport_player) {
            float pos[4] = { wx, wy + 0.25f, wz, 1.0f };
            float yaw = g_ed.host->frame ? g_ed.host->frame->yaw : 0.0f;
            g_ed.host->story.teleport_player(g_ed.host->user, pos, yaw);
            ed_ui_toast(ED_TOAST_INFO, "Teleported to (%.0f, %.0f)", (double)wx, (double)wz);
        } else if (kind == ED_TMAP_CLICK_TELEPORT) {
            ed_ui_toast(ED_TOAST_WARN, "Teleport requires Sandbox or God Mode");
        }
        return;
    }
    if (kind == ED_TMAP_CLICK_TELEPORT && g_ed.host && g_ed.host->story.teleport_player) {
        float pos[4] = { wx, wy + 0.25f, wz, 1.0f };
        float yaw = g_ed.host->frame ? g_ed.host->frame->yaw : 0.0f;
        g_ed.host->story.teleport_player(g_ed.host->user, pos, yaw);
        ed_ui_toast(ED_TOAST_INFO, "Teleported player to (%.0f, %.0f)", (double)wx, (double)wz);
        return;
    }
    const float bmin[4] = { wx - 8.0f, wy - 2.0f, wz - 8.0f, 1.0f };
    const float bmax[4] = { wx + 8.0f, wy + 6.0f, wz + 8.0f, 1.0f };
    ed_gizmo_cam_focus_aabb(&g_ed.cam, bmin, bmax);
}

static void ensure_tmap_init(void) {
    if (g_tmap_inited) return;
    ed_tactical_map_init(&g_tmap);
    ed_tactical_map_set_click_cb(&g_tmap, tmap_on_click, NULL);
    g_tmap_inited = true;
}

EdTacticalMap *ed_core_tactical_map(void) {
    ensure_tmap_init();
    return &g_tmap;
}

void ed_core_open_tactical_map(bool open) {
    ensure_tmap_init();
    g_tmap.modal_open = open;
    if (open) {
        g_ed.palette_open = false;
        g_ed.shortcuts_open = false;
        g_ed.settings_open = false;
        if (g_codex_inited) ed_codex_close(&g_codex);
        if (g_feats_inited) ed_feats_close(&g_feats);
    }
}

void ed_core_toggle_tactical_map(void) {
    ensure_tmap_init();
    ed_core_open_tactical_map(!g_tmap.modal_open);
}

bool ed_core_is_tactical_map_open(void) {
    return g_tmap_inited && g_tmap.modal_open;
}

void ed_core_fill_tmap_scene(EdTMapScene *out) {
    if (!out) return;
    memset(out, 0, sizeof(*out));
    const EdHostBridge *h = g_ed.host;
    if (h && h->frame) {
        ed_tactical_map_scene_from_frame(out, h->frame);
    }
    if (g_ed.mode != ED_MODE_PLAY) {
        out->has_ed_cam = true;
        out->ed_cam_x = g_ed.cam.pos[0];
        out->ed_cam_z = g_ed.cam.pos[2];
        out->ed_cam_yaw = g_ed.cam.yaw;
    }
    if (h && h->tmap_platforms && h->tmap_platform_count > 0u) {
        out->platforms = h->tmap_platforms;
        out->platform_count = h->tmap_platform_count;
    } else if (g_ed.doc && g_ed.doc->platform_count > 0u) {
        out->platforms = g_ed.doc->platforms;
        out->platform_count = g_ed.doc->platform_count;
    }
    if (h) {
        out->shrines = h->tmap_shrines;
        out->shrine_count = h->tmap_shrine_count;
        out->relics = h->tmap_relics;
        out->relic_count = h->tmap_relic_count;
        out->flow_rg8 = h->tmap_flow_rg8;
        out->flow_dim = h->tmap_flow_dim;
        out->ally_alive = h->tmap_ally_alive;
    }
}

static void ensure_settings_init(void) {
    if (g_settings_inited) return;
    ed_settings_state_init(&g_settings, NULL, true);
    g_settings.auto_persist = (g_ed.host && !g_ed.host->headless && !g_ed.shot_mode);
    g_settings_inited = true;
}

EdSettingsState *ed_core_settings(void) {
    ensure_settings_init();
    return &g_settings;
}

const struct EdKeybindsState *ed_core_keybinds(void) {
    ensure_settings_init();
    return ed_settings_get_keybinds();
}

void ed_core_open_settings(bool open) {
    ensure_settings_init();
    bool was_open = g_ed.settings_open;
    g_ed.settings_open = open;
    if (open) {
        g_ed.palette_open = false;
        g_ed.shortcuts_open = false;
        if (g_tmap_inited) g_tmap.modal_open = false;
        if (g_codex_inited) ed_codex_close(&g_codex);
        if (g_feats_inited) ed_feats_close(&g_feats);
    } else if (was_open) {
        if (g_ed.shot_mode || (g_ed.host && g_ed.host->headless)) {
            g_settings.auto_persist = false;
        }
        (void)ed_settings_flush_dirty(&g_settings);
    }
}

void ed_core_toggle_settings(void) {
    ed_core_open_settings(!g_ed.settings_open);
}

bool ed_core_is_settings_open(void) {
    return g_ed.settings_open;
}

static void ensure_codex_init(void) {
    if (g_codex_inited) return;
    ed_codex_init(&g_codex);
    if (g_ed.host && g_ed.host->assets_dir && g_ed.host->assets_dir[0]) {
        char p[512];
        snprintf(p, sizeof(p), "%s/lore.json", g_ed.host->assets_dir);
        if (!ed_codex_load_lore(&g_codex, p)) {
            snprintf(p, sizeof(p), "%s/levels/lore.json", g_ed.host->assets_dir);
            (void)ed_codex_load_lore(&g_codex, p);
        }
    }
    g_codex_inited = true;
}

EdCodex *ed_core_codex(void) {
    ensure_codex_init();
    return &g_codex;
}

void ed_core_open_codex(bool open, EdCodexTab tab) {
    ensure_codex_init();
    if (open) {
        ed_codex_open(&g_codex, tab);
        g_ed.palette_open = false;
        g_ed.shortcuts_open = false;
        g_ed.settings_open = false;
        if (g_tmap_inited) g_tmap.modal_open = false;
        if (g_feats_inited) ed_feats_close(&g_feats);
    } else {
        ed_codex_close(&g_codex);
    }
}

void ed_core_toggle_codex(void) {
    ensure_codex_init();
    ed_core_open_codex(!g_codex.modal_open, g_codex.tab);
}

bool ed_core_is_codex_open(void) {
    return g_codex_inited && g_codex.modal_open;
}

static void ensure_feats_init(void) {
    if (g_feats_inited) return;
    ed_feats_init(&g_feats, NULL, true);
    g_feats.auto_persist = (g_ed.host && !g_ed.host->headless && !g_ed.shot_mode);
    g_feats_inited = true;
}

EdFeats *ed_core_feats(void) {
    ensure_feats_init();
    return &g_feats;
}

void ed_core_open_feats(bool open) {
    ensure_feats_init();
    if (open) {
        ed_feats_open(&g_feats);
        g_ed.palette_open = false;
        g_ed.shortcuts_open = false;
        g_ed.settings_open = false;
        if (g_tmap_inited) g_tmap.modal_open = false;
        if (g_codex_inited) ed_codex_close(&g_codex);
    } else {
        ed_feats_close(&g_feats);
    }
}

void ed_core_toggle_feats(void) {
    ensure_feats_init();
    ed_core_open_feats(!g_feats.modal_open);
}

bool ed_core_is_feats_open(void) {
    return g_feats_inited && g_feats.modal_open;
}

void ed_core_fill_codex_snapshot(EdCodexSnapshot *out) {
    if (!out) return;
    memset(out, 0, sizeof(*out));
    const EdHostBridge *h = g_ed.host;
    if (h) {
        out->hud = h->codex_hud;
        out->shrines = h->tmap_shrines;
        out->shrine_count = h->tmap_shrine_count;
        out->relics = h->tmap_relics;
        out->relic_count = h->tmap_relic_count;
        if (h->codex_arch_specs && h->codex_arch_spec_count > 0u) {
            out->arch_specs = h->codex_arch_specs;
            out->arch_spec_count = h->codex_arch_spec_count;
        } else if (g_ed.doc) {
            out->arch_specs = g_ed.doc->arch_specs;
            out->arch_spec_count = ED_MAX_ARCHES;
        }
        out->ally_alive = h->tmap_ally_alive;
        if (h->codex_hud) {
            out->chapter = h->codex_hud->chapter;
            out->shrines_lit_mask = h->codex_hud->shrines_lit_mask;
            out->relics_mask = h->codex_hud->relics_mask;
            out->unlocked_arrows_mask = h->codex_hud->unlocked_mask;
            out->freed_count = h->codex_hud->freed_count;
            if (h->codex_hud->ally_count > out->ally_alive) {
                out->ally_alive = h->codex_hud->ally_count;
            }
        }
        if (h->frame) {
            out->player_x = h->frame->player_x;
            out->player_z = h->frame->player_z;
            out->time_s = h->frame->time;
            out->has_player = true;
            out->horde_alive = h->frame->horde_alive;
        }
        out->is_sandbox = h->codex_is_sandbox;
        out->strict_story = h->codex_strict_story && !g_ed.shot_mode;
    }
    out->is_editor = (g_ed.mode != ED_MODE_PLAY) || g_ed.shot_mode;
}

static void draw_tmap_and_settings_modals(uint32_t draw_w, uint32_t draw_h,
                                          uint32_t render_w, uint32_t render_h,
                                          float dpr) {
    if (g_tmap_inited && g_tmap.modal_open) {
        g_tmap.click_mode = (g_ed.mode == ED_MODE_PLAY && g_ed.host && g_ed.host->tmap_can_teleport)
                          ? ED_TMAP_CLICK_TELEPORT : ED_TMAP_CLICK_FOCUS;
        EdTMapScene sc;
        ed_core_fill_tmap_scene(&sc);
        (void)ed_tactical_map_draw_modal(&g_tmap, &sc, &g_tmap.modal_open);
    }
    if (g_ed.settings_open) {
        ensure_settings_init();
        if (g_ed.shot_mode || (g_ed.host && g_ed.host->headless)) {
            g_settings.auto_persist = false;
        }
        EdSettingsDisplayInfo disp = {
            .native_w      = draw_w,
            .native_h      = draw_h,
            .active_w      = render_w,
            .active_h      = render_h,
            .max_hz        = 0u,
            .dpr           = dpr,
            .live_fps      = g_ed.smooth_fps,
            .live_gpu_ms   = g_ed.smooth_gpu_ms,
            .live_budget_q = (g_ed.host && g_ed.host->profiler) ? g_ed.host->profiler->vfx_budget_q : 0.0f,
            .gpu_name      = g_ed.host ? g_ed.host->gpu_name : NULL,
        };
        uint32_t sact = ed_settings_draw_modal(&g_settings, &g_ed.settings_open, &disp);
        if ((sact & ED_SET_ACT_EDITOR) != 0u) {
            g_ed.gizmo.snap_on = g_settings.cur.grid_snap;
            if (g_settings.cur.grid_snap_m >= 0.05f) {
                g_ed.gizmo.snap_move = g_settings.cur.grid_snap_m;
            }
        }
    }
    if (g_codex_inited && g_codex.modal_open) {
        EdCodexSnapshot csnap;
        ed_core_fill_codex_snapshot(&csnap);
        (void)ed_codex_draw_modal(&g_codex, &csnap, &g_codex.modal_open);
    }
    if (g_feats_inited) {
        if (g_ed.shot_mode || (g_ed.host && g_ed.host->headless)) {
            g_feats.auto_persist = false;
        }
        if (g_feats.modal_open) {
            (void)ed_feats_draw_modal(&g_feats, &g_feats.modal_open);
        }
        if (!g_ed.shot_mode && !(g_photo_inited && g_photo.active)) {
            ed_feats_draw_toast(&g_feats, ed_ui_get_dt());
        }
    }
}

void ed_core_toggle_console(bool toggle_tall) {
    ensure_console_init();
    ed_console_toggle(&g_console, toggle_tall);
    if (ed_console_is_open(&g_console)) {
        g_ed.palette_open = false;
        g_ed.shortcuts_open = false;
    }
}

void ed_core_log(EdConLevel lvl, EdConCategory cat, const char *fmt, ...) {
    if (!fmt) return;
    ensure_console_init();
    char buf[ED_CON_LINE_MAX];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    ed_console_log_str(&g_console, lvl, cat, buf);
}

bool ed_core_init(EdHostBridge *host) {
    if (g_ed.initialized) {
        ed_core_shutdown();
    }
    if (!ed_core_validate_shortcuts()) {
        assert(false && "Duplicate shortcut in kShortcuts[]");
        return false;
    }

    memset(&g_ed, 0, sizeof(g_ed));
    g_ed.host = host;
    g_ed.mode = ED_MODE_PLAY;
    g_ed.ws = ED_WS_WORLD;
    g_ed.perf_mode = ED_PERF_PILL;
    g_ed.edit_world_handle = host ? host->world_handle : 0u;
    g_ed.smooth_fps = 120.0f;
    g_ed.smooth_gpu_ms = 0.0f;

    g_ed.doc = (EdDocument *)calloc(1u, sizeof(EdDocument));
    if (!g_ed.doc) {
        return false;
    }
    g_ed.doc->next_uid = 1u;
    g_ed.doc->camseq.fps = 60.0f;

    if (!ed_undo_init()) {
        doc_free(g_ed.doc);
        g_ed.doc = NULL;
        return false;
    }

    init_default_docks(g_ed.docks);
    ed_gizmo_cam_init(&g_ed.cam);
    ed_gizmo_state_init(&g_ed.gizmo);

    if (ed_persist_load_layout(host, &g_ed.ws, &g_ed.perf_mode,
                               g_ed.docks, &g_ed.cam, &g_ed.pie_keep_changes)) {
        g_ed.cam_seeded = true;
    }

    g_console_inited = false;
    ensure_console_init();
    g_profiler_inited = false;
    ensure_profiler_init();
    ensure_tmap_init();
    g_settings_inited = false;
    ensure_settings_init();
    g_settings.auto_persist = (host && !host->headless);
    g_ed.gizmo.snap_on = g_settings.cur.grid_snap;
    if (g_settings.cur.grid_snap_m >= 0.05f) {
        g_ed.gizmo.snap_move = g_settings.cur.grid_snap_m;
    }
    g_codex_inited = false;
    ensure_codex_init();
    g_feats_inited = false;
    ensure_feats_init();
    g_feats.auto_persist = (host && !host->headless);
    register_builtin_cmds();

    ed_ws_world_init(host);
    ed_ws_ecs_init(host);
    ed_ws_lab_init(host);
    ed_ws_anim_init(host);
    ed_ws_vfx_init(host);
    ed_ws_story_init(host);

    ed_ws_vfx_seed_moods(g_ed.doc);
    (void)ed_persist_load_all(host, g_ed.doc);
    ed_ws_vfx_seed_moods(g_ed.doc);

    g_ed.initialized = true;
    return true;
}

void ed_core_shutdown(void) {
    if (!g_ed.initialized) return;
    if (g_ed.pie_active) {
        ed_pie_exit(g_ed.host);
    }
    if (g_feats_inited && !g_ed.shot_mode && !(g_ed.host && g_ed.host->headless)) {
        ed_feats_flush(&g_feats);
    }
    if (g_ed.host && !g_ed.shot_mode) {
        bool in_studio = (g_ed.ws == ED_WS_PLAYGROUND || g_ed.ws == ED_WS_ANIMATE);
        const EdCam *save_cam = (in_studio && g_ed.has_world_cam) ? &g_ed.saved_world_cam : &g_ed.cam;
        (void)ed_persist_save_layout(g_ed.host, g_ed.ws, g_ed.perf_mode,
                                     g_ed.docks, save_cam, g_ed.pie_keep_changes);
    }

    if (g_ed.ws_entered) {
        EdInput empty_in;
        memset(&empty_in, 0, sizeof(empty_in));
        EdRect z = { 0, 0, 0, 0 };
        EdWsCtx ctx = make_ws_ctx(&empty_in, g_ed.last_vp_pt, z, z, z, 0.0f, 0.0, false, false);
        ws_call_leave(g_ed.ws, &ctx);
        g_ed.ws_entered = false;
    }

    ed_ws_story_shutdown();
    ed_ws_vfx_shutdown();
    ed_ws_anim_shutdown();
    ed_ws_lab_shutdown();
    ed_ws_ecs_shutdown();
    ed_ws_world_shutdown();

    ed_core_shutdown_metal();
    ed_undo_shutdown();

    doc_free(g_ed.pie_saved_doc);
    doc_free(g_ed.doc);
    memset(&g_ed, 0, sizeof(g_ed));
}

void ed_core_set_mode(EdMode mode) {
    if (g_ed.mode == mode) return;
    cancel_active_interaction();

    EdMode prev = g_ed.mode;
    if (prev == ED_MODE_PLAY && mode != ED_MODE_PLAY && g_photo_inited && g_photo.active) {
        ed_photo_set_active(&g_photo, false, g_photo.mood_idx);
    }
    if (prev == ED_MODE_PLAY && mode == ED_MODE_EDIT) {
        if (g_ed.pie_active) {
            ed_pie_exit(g_ed.host);
            return;
        }
        seed_cam_from_frame(g_ed.host);
        g_ed.mode = ED_MODE_EDIT;
        if (g_feats_inited && !g_ed.shot_mode && !(g_ed.host && g_ed.host->headless)) {
            (void)ed_feats_unlock(&g_feats, ED_FEAT_WORLDSMITH);
        }
        if (g_ed.host && g_ed.host->set_cursor_locked) {
            g_ed.host->set_cursor_locked(g_ed.host->user, false);
        }
        return;
    }

    if (mode == ED_MODE_PLAY) {
        g_ed.palette_open = false;
        g_ed.shortcuts_open = false;
        g_ed.mode = ED_MODE_PLAY;
        g_ed.skip_mouse_deltas = 2u;
        if (g_ed.host && g_ed.host->set_cursor_locked) {
            g_ed.host->set_cursor_locked(g_ed.host->user, ed_core_should_lock_cursor());
        }
        return;
    }

    /* ED_MODE_SIM (SIE / F8 eject) or SIM -> EDIT */
    if (prev == ED_MODE_PLAY && mode == ED_MODE_SIM) {
        seed_cam_from_frame(g_ed.host);
    }
    g_ed.mode = mode;
    if (g_ed.host && g_ed.host->set_cursor_locked) {
        g_ed.host->set_cursor_locked(g_ed.host->user, false);
    }
}

EdMode ed_core_get_mode(void) {
    return g_ed.mode;
}

void ed_core_set_workspace(EdWorkspace ws) {
    if ((uint32_t)ws >= ED_WS_COUNT) return;
    if (g_ed.ws == ws && g_ed.ws_entered) return;

    cancel_active_interaction();
    EdInput empty_in;
    memset(&empty_in, 0, sizeof(empty_in));
    EdRect z = { 0, 0, 0, 0 };

    bool prev_studio = (g_ed.ws == ED_WS_PLAYGROUND || g_ed.ws == ED_WS_ANIMATE);
    bool next_studio = (ws == ED_WS_PLAYGROUND || ws == ED_WS_ANIMATE);
    if (g_ed.initialized && g_ed.ws_entered) {
        EdWsCtx leave_ctx = make_ws_ctx(&empty_in, g_ed.last_vp_pt, z, z, z, 0.0f, 0.0, false, false);
        ws_call_leave(g_ed.ws, &leave_ctx);
    }
    if (!prev_studio && next_studio && g_ed.cam_seeded) {
        g_ed.saved_world_cam = g_ed.cam;
        g_ed.has_world_cam = true;
    } else if (prev_studio && !next_studio && g_ed.has_world_cam) {
        g_ed.cam = g_ed.saved_world_cam;
    }
    g_ed.ws = ws;
    if (g_ed.initialized) {
        EdWsCtx enter_ctx = make_ws_ctx(&empty_in, g_ed.last_vp_pt, z, z, z, 0.0f, 0.0, false, false);
        ws_call_enter(g_ed.ws, &enter_ctx);
        g_ed.ws_entered = true;
    }
}

EdWorkspace ed_core_get_workspace(void) {
    return g_ed.ws;
}

const char *ed_core_workspace_name(EdWorkspace ws) {
    if ((uint32_t)ws >= ED_WS_COUNT) return "Unknown";
    return kWsNames[(uint32_t)ws];
}

/* -------------------------------------------------------------------------- */
/* 7. PIE Isolation (Dual WorldV3 Handles, skip_rb = 3)                       */
/* -------------------------------------------------------------------------- */

bool ed_pie_enter(EdHostBridge *host, bool from_editor_cam) {
    if (!g_ed.initialized || !g_ed.doc) return false;
    if (g_ed.pie_active) return true;
    if (host) g_ed.host = host;

    cancel_active_interaction();
    g_ed.palette_open = false;
    g_ed.shortcuts_open = false;

    EdDocument *snap = doc_clone(g_ed.doc);
    if (!snap) return false;
    doc_free(g_ed.pie_saved_doc);
    g_ed.pie_saved_doc = snap;
    g_ed.pie_saved_cam = g_ed.cam;
    g_ed.edit_world_handle = g_ed.host ? g_ed.host->world_handle : 0u;
    g_ed.pie_world_handle = 0u;

    if (g_ed.host && g_ed.host->pie_create_world) {
        uint64_t pw = g_ed.host->pie_create_world(g_ed.host->user, g_ed.doc->base_seed);
        if (pw != 0u) {
            g_ed.pie_world_handle = pw;
            g_ed.host->world_handle = pw;
            sync_doc_to_blood_world(pw, g_ed.doc);
        }
    }

    if (g_ed.host && g_ed.host->pie_reset_gpu_pools) {
        g_ed.host->pie_reset_gpu_pools(g_ed.host->user);
    }

    g_ed.skip_rb = ED_SKIP_RB_ON_PIE;
    g_ed.skip_mouse_deltas = 2u;
    ed_undo_pie_begin();

    if (from_editor_cam && g_ed.host && g_ed.host->story.teleport_player) {
        g_ed.host->story.teleport_player(g_ed.host->story.user,
                                         g_ed.cam.pos, g_ed.cam.yaw);
    }

    g_ed.pie_active = true;
    g_ed.sim_paused = false;
    g_ed.mode = ED_MODE_PLAY;
    apply_sim_ctrl(0u);

    if (g_ed.host && g_ed.host->set_cursor_locked) {
        g_ed.host->set_cursor_locked(g_ed.host->user, true);
    }
    return true;
}

void ed_pie_exit(EdHostBridge *host) {
    if (!g_ed.pie_active) return;
    if (host) g_ed.host = host;

    cancel_active_interaction();
    bool keep = g_ed.pie_keep_changes;
    uint32_t folded = ed_undo_pie_end(keep);

    if (g_ed.host && g_ed.pie_world_handle != 0u) {
        if (g_ed.host->pie_destroy_world) {
            g_ed.host->pie_destroy_world(g_ed.host->user, g_ed.pie_world_handle);
        }
        g_ed.pie_world_handle = 0u;
        g_ed.host->world_handle = g_ed.edit_world_handle;
    }

    if (!keep && g_ed.pie_saved_doc) {
        doc_free(g_ed.doc);
        g_ed.doc = g_ed.pie_saved_doc;
        g_ed.pie_saved_doc = NULL;
        sync_doc_to_host_gpu(g_ed.host, g_ed.doc);
    } else {
        doc_free(g_ed.pie_saved_doc);
        g_ed.pie_saved_doc = NULL;
        if (g_ed.host && g_ed.host->world_handle != 0u) {
            sync_doc_to_blood_world(g_ed.host->world_handle, g_ed.doc);
        }
        sync_doc_to_host_gpu(g_ed.host, g_ed.doc);
        if (folded > 0u) {
            ed_ui_toast(ED_TOAST_OK, "Exited PIE: kept %u edit(s)", folded);
        } else {
            ed_ui_toast(ED_TOAST_INFO, "Exited PIE: kept changes");
        }
    }

    if (g_ed.host && g_ed.host->pie_reset_gpu_pools) {
        g_ed.host->pie_reset_gpu_pools(g_ed.host->user);
    }

    g_ed.skip_rb = ED_SKIP_RB_ON_PIE;
    g_ed.cam = g_ed.pie_saved_cam;
    g_ed.pie_active = false;
    g_ed.mode = ED_MODE_EDIT;

    if (g_ed.host && g_ed.host->set_cursor_locked) {
        g_ed.host->set_cursor_locked(g_ed.host->user, false);
    }
}

bool ed_pie_is_active(void) {
    return g_ed.pie_active;
}

void ed_pie_set_keep_changes(bool keep) {
    g_ed.pie_keep_changes = keep;
}

bool ed_pie_get_keep_changes(void) {
    return g_ed.pie_keep_changes;
}

/* -------------------------------------------------------------------------- */
/* 8. Main Per-Frame Tick & 4-Tier Input Firewall                             */
/* -------------------------------------------------------------------------- */

static int32_t action_to_kb(EdActionId act) {
    switch (act) {
        case ED_ACT_TOGGLE_PIE:    return (int32_t)ED_KB_PLAY_TOGGLE_EDITOR;
        case ED_ACT_TOGGLE_PIE_F1: return (int32_t)ED_KB_PLAY_TOGGLE_EDITOR_ALT;
        case ED_ACT_WS_1:          return (int32_t)ED_KB_ED_WS_1;
        case ED_ACT_WS_2:          return (int32_t)ED_KB_ED_WS_2;
        case ED_ACT_WS_3:          return (int32_t)ED_KB_ED_WS_3;
        case ED_ACT_WS_4:          return (int32_t)ED_KB_ED_WS_4;
        case ED_ACT_WS_5:          return (int32_t)ED_KB_ED_WS_5;
        case ED_ACT_WS_6:          return (int32_t)ED_KB_ED_WS_6;
        case ED_ACT_PALETTE:       return (int32_t)ED_KB_ED_PALETTE;
        case ED_ACT_SETTINGS:      return (int32_t)ED_KB_ED_SETTINGS;
        case ED_ACT_SHORTCUTS:     return (int32_t)ED_KB_ED_HELP;
        case ED_ACT_CONSOLE:       return (int32_t)ED_KB_PLAY_CONSOLE;
        case ED_ACT_UNDO:          return (int32_t)ED_KB_ED_UNDO;
        case ED_ACT_REDO:          return (int32_t)ED_KB_ED_REDO;
        case ED_ACT_SAVE:          return (int32_t)ED_KB_ED_SAVE;
        case ED_ACT_TOOL_SELECT:   return (int32_t)ED_KB_ED_SELECT;
        case ED_ACT_TOOL_MOVE:     return (int32_t)ED_KB_ED_MOVE;
        case ED_ACT_TOOL_ROTATE:   return (int32_t)ED_KB_ED_ROTATE;
        case ED_ACT_TOOL_SCALE:    return (int32_t)ED_KB_ED_SCALE;
        case ED_ACT_FOCUS_SEL:     return (int32_t)ED_KB_ED_FOCUS;
        default:                   return -1;
    }
}

static void dispatch_keys(const EdInput *in, EdWsCtx *ws_ctx,
                          bool text_active, bool modal_open, bool rmb_held) {
    uint8_t n = in->key_count > 8u ? 8u : in->key_count;
    uint32_t mods = in->mods & (ED_MOD_SHIFT | ED_MOD_CTRL | ED_MOD_OPT | ED_MOD_CMD);
    const EdKeybindsState *kb = ed_core_keybinds();

    for (uint8_t i = 0u; i < n; ++i) {
        uint16_t key = in->key_down[i];

        /* Console toggle: default ` / Shift+` belongs to ed_console_tick_and_draw;
         * if rebound away from ` we toggle directly here. */
        if (!text_active && !modal_open) {
            bool con_match = ed_keybinds_matches(kb, ED_KB_PLAY_CONSOLE, key, mods);
            if (con_match) {
                if (!(key == ED_KEY_GRAVE && (mods == ED_MOD_NONE || mods == ED_MOD_SHIFT))) {
                    ed_core_toggle_console(false);
                }
                g_ed.consumed_key = true;
                continue;
            }
            if (key == ED_KEY_GRAVE && mods == ED_MOD_SHIFT &&
                ed_keybinds_matches(kb, ED_KB_PLAY_CONSOLE, ED_KEY_GRAVE, ED_MOD_NONE)) {
                g_ed.consumed_key = true;
                continue;
            }
        }

        /* Tier 1: Active text input (typing 'q', 'w', 'Tab', etc. NEVER leaks!). */
        if (text_active) {
            g_ed.consumed_key = true;
            if (key == ED_KEY_ESC && mods == ED_MOD_NONE) {
                if (g_ed.palette_open) g_ed.palette_open = false;
                else ed_ui_clear_active();
            } else if (ed_keybinds_matches(kb, ED_KB_ED_PALETTE, key, mods)) {
                run_action(ED_ACT_PALETTE);
            } else if (ed_keybinds_matches(kb, ED_KB_ED_SAVE, key, mods)) {
                if (!(g_ed.ws == ED_WS_VFX && ed_ws_vfx_wants_text()) &&
                    !(g_ed.ws == ED_WS_STORY && ed_ws_story_wants_text())) {
                    run_action(ED_ACT_SAVE);
                }
            } else if (mods == (ED_MOD_CMD | ED_MOD_OPT) && key == ED_KEY_S) {
                run_action(ED_ACT_SAVE_ALL);
            }
            continue;
        }

        /* Tier 1b: Modal open (e.g. ? shortcut sheet, Settings, Tactical Map). */
        if (modal_open) {
            g_ed.consumed_key = true;
            if (g_ed.settings_open && g_settings_inited && ed_settings_is_rebinding(&g_settings)) {
                continue; /* let ed_settings_draw_modal capture the rebind key (incl. Esc) */
            }
            if (key == ED_KEY_ESC && mods == ED_MOD_NONE) {
                if (g_ed.palette_open) {
                    g_ed.palette_open = false;
                } else if (g_ed.shortcuts_open) {
                    g_ed.shortcuts_open = false;
                } else if (g_ed.settings_open) {
                    ed_core_open_settings(false);
                } else if (g_feats_inited && g_feats.modal_open) {
                    ed_feats_close(&g_feats);
                } else if (g_codex_inited && g_codex.modal_open) {
                    ed_codex_close(&g_codex);
                } else if (g_tmap_inited && g_tmap.modal_open) {
                    g_tmap.modal_open = false;
                } else if (g_photo_inited && g_photo.active) {
                    ed_photo_set_active(&g_photo, false, g_photo.mood_idx);
                }
            } else if (ed_keybinds_matches(kb, ED_KB_ED_PALETTE, key, mods)) {
                run_action(ED_ACT_PALETTE);
            } else if (ed_keybinds_matches(kb, ED_KB_ED_SETTINGS, key, mods)) {
                run_action(ED_ACT_SETTINGS);
            } else if (ed_keybinds_matches(kb, ED_KB_PLAY_TACTICAL_MAP, key, mods) &&
                       g_tmap_inited && g_tmap.modal_open) {
                g_tmap.modal_open = false;
            } else if (ed_keybinds_matches(kb, ED_KB_PLAY_LORE_CODEX, key, mods) &&
                       g_codex_inited && g_codex.modal_open) {
                ed_codex_close(&g_codex);
            } else if (mods == ED_MOD_SHIFT && key == ED_KEY_J &&
                       g_feats_inited && g_feats.modal_open) {
                ed_feats_close(&g_feats);
            } else if (ed_keybinds_matches(kb, ED_KB_ED_HELP, key, mods)) {
                g_ed.shortcuts_open = false;
            }
            continue;
        }

        /* PLAY mode: only intercept explicit editor toggle / Cmd chords / F3 / F8. */
        if (g_ed.mode == ED_MODE_PLAY) {
            if (ed_keybinds_matches(kb, ED_KB_PLAY_TOGGLE_EDITOR, key, mods) ||
                ed_keybinds_matches(kb, ED_KB_PLAY_TOGGLE_EDITOR_ALT, key, mods)) {
                g_ed.consumed_key = true;
                run_action(ED_ACT_TOGGLE_PIE);
            } else if (key == ED_KEY_TAB && mods == ED_MOD_SHIFT) {
                g_ed.consumed_key = true;
                run_action(ED_ACT_PLAY_FROM_HERE);
            } else if (ed_keybinds_matches(kb, ED_KB_ED_PALETTE, key, mods)) {
                g_ed.consumed_key = true;
                run_action(ED_ACT_PALETTE);
            } else if (ed_keybinds_matches(kb, ED_KB_ED_SETTINGS, key, mods)) {
                g_ed.consumed_key = true;
                run_action(ED_ACT_SETTINGS);
            } else if (ed_keybinds_matches(kb, ED_KB_ED_SAVE, key, mods)) {
                g_ed.consumed_key = true;
                run_action(ED_ACT_SAVE);
            } else if (key == ED_KEY_S && mods == (ED_MOD_CMD | ED_MOD_OPT)) {
                g_ed.consumed_key = true;
                run_action(ED_ACT_SAVE_ALL);
            } else if (key == ED_KEY_F3 && mods == ED_MOD_NONE) {
                g_ed.consumed_key = true;
                run_action(ED_ACT_CYCLE_PERF);
            } else if (key == ED_KEY_F8 && mods == ED_MOD_NONE) {
                g_ed.consumed_key = true;
                run_action(ED_ACT_SIM_EJECT);
            } else if (ed_keybinds_matches(kb, ED_KB_PLAY_PHOTO_MODE, key, mods) &&
                       !(g_ed.host && g_ed.host->in_game_menu)) {
                g_ed.consumed_key = true;
                ed_core_toggle_photo();
            } else if (ed_keybinds_matches(kb, ED_KB_PLAY_TACTICAL_MAP, key, mods) &&
                       !(g_ed.host && g_ed.host->in_game_menu)) {
                g_ed.consumed_key = true;
                ed_core_toggle_tactical_map();
            } else if (ed_keybinds_matches(kb, ED_KB_PLAY_LORE_CODEX, key, mods) &&
                       !(g_ed.host && g_ed.host->in_game_menu)) {
                g_ed.consumed_key = true;
                ed_core_toggle_codex();
            } else if (key == ED_KEY_J && mods == ED_MOD_SHIFT &&
                       !(g_ed.host && g_ed.host->in_game_menu)) {
                g_ed.consumed_key = true;
                ed_core_toggle_feats();
            } else if ((mods & ED_MOD_CMD) != 0u) {
                g_ed.consumed_key = true; /* never leak Cmd+* to gameplay */
            }
            continue;
        }

        /* EDIT / SIM mode: while RMB flycam is held, Q/W/E/R belong to camera navigation. */
        if (rmb_held && mods == ED_MOD_NONE &&
            (key == ED_KEY_Q || key == ED_KEY_W || key == ED_KEY_E || key == ED_KEY_R)) {
            g_ed.consumed_key = true;
            continue;
        }

        /* Match single-source kShortcuts[] (remappable actions query live ed_keybinds). */
        uint32_t ws_bit = CTX_WS(g_ed.ws);
        bool handled = false;
        for (uint32_t s = 0u; s < kShortcutCount; ++s) {
            const EdShortcutDesc *sc = &kShortcuts[s];
            if ((sc->ctx_mask & ws_bit) == 0u) continue;
            int32_t kba = action_to_kb((EdActionId)sc->action_id);
            if (kba >= 0) {
                if (!ed_keybinds_matches(kb, (EdKbAction)kba, key, mods)) continue;
            } else if (sc->action_id == ED_ACT_WS_DELEGATE &&
                       g_ed.ws == ED_WS_WORLD && sc->key == ED_KEY_B && sc->mods == ED_MOD_NONE) {
                if (!ed_keybinds_matches(kb, ED_KB_ED_BRUSH, key, mods)) continue;
            } else {
                if (sc->mods != mods || sc->key != key) continue;
            }

            if (sc->action_id != ED_ACT_WS_DELEGATE) {
                run_action((EdActionId)sc->action_id);
                handled = true;
            } else if (ws_ctx) {
                handled = ws_call_key(g_ed.ws, ws_ctx, key, mods);
            }
            break;
        }

        if (!handled && ws_ctx && !rmb_held) {
            (void)ws_call_key(g_ed.ws, ws_ctx, key, mods);
        }
        g_ed.consumed_key = true;
    }
}

void ed_core_tick(EdHostBridge *host, const EdInput *in_arg,
                  float w_pt, float h_pt, float dpr,
                  uint32_t draw_w, uint32_t draw_h,
                  uint32_t render_w, uint32_t render_h,
                  float dt, double now_s) {
    if (!g_ed.initialized) return;
    if (host) g_ed.host = host;

    EdInput zero_in;
    memset(&zero_in, 0, sizeof(zero_in));
    const EdInput *in = in_arg ? in_arg : &zero_in;

    if (w_pt < 1.0f) w_pt = 1.0f;
    if (h_pt < 1.0f) h_pt = 1.0f;
    if (dpr <= 0.0f) dpr = 1.0f;
    if (!isfinite(dt) || dt < 0.0f) dt = 0.0f;
    if (dt > 0.25f) dt = 0.25f;

    g_ed.last_w_pt = w_pt;
    g_ed.last_h_pt = h_pt;
    g_ed.last_dpr = dpr;
    g_ed.last_dt = dt;
    g_ed.consumed_key = false;
    g_ed.cmd_held = (in->mods & ED_MOD_CMD) != 0u;

    /* Drain 4-frame GPU retirement graveyard. */
    if (g_ed.host) {
        ed_retire_drain(&g_retire, g_ed.host->frame_idx);
    }

    /* Smooth FPS & GPU ms telemetry. */
    float inst_fps = (g_ed.host && g_ed.host->stats && g_ed.host->stats->fps > 0.0f)
        ? g_ed.host->stats->fps
        : (dt > 1e-4f ? (1.0f / dt) : g_ed.smooth_fps);
    float inst_gpu = (g_ed.host && g_ed.host->stats) ? g_ed.host->stats->gpu_ms : 0.0f;
    if (g_ed.host && g_ed.host->profiler && g_ed.host->profiler->gpu_wall_ms > 0.0f) {
        inst_gpu = g_ed.host->profiler->gpu_wall_ms;
    }
    float alpha = 1.0f - expf(-6.0f * dt);
    if (isfinite(inst_fps)) g_ed.smooth_fps += (inst_fps - g_ed.smooth_fps) * alpha;
    if (isfinite(inst_gpu)) g_ed.smooth_gpu_ms += (inst_gpu - g_ed.smooth_gpu_ms) * alpha;

    /* Fallback profiler feed from host->profiler/stats until host pushes directly via ed_core_profiler(). */
    ensure_profiler_init();
    if (g_profiler.total_frames != g_prof_last_total) {
        g_prof_host_driven = true;
        g_prof_last_total = g_profiler.total_frames;
    } else if (!g_prof_host_driven && g_ed.host &&
               (g_ed.host->frame_idx != g_prof_last_host_frame || g_profiler.total_frames == 0u)) {
        g_prof_last_host_frame = g_ed.host->frame_idx;
        const EdProfilerSnap *ps = g_ed.host->profiler;
        uint32_t alive = g_ed.host->frame ? g_ed.host->frame->horde_alive
                                          : (ps ? ps->ent_stats.alive : 0u);
        if (ps) {
            EdProfFrame pf;
            memset(&pf, 0, sizeof(pf));
            pf.frame_idx = g_ed.host->frame_idx;
            pf.cpu_ms    = ps->cpu_wall_ms > 0.0f ? ps->cpu_wall_ms : (dt * 1000.0f);
            pf.gpu_ms    = ps->gpu_wall_ms;
            uint32_t np  = ED_GPU_PASS_COUNT < ED_PROF_MAX_PASSES ? ED_GPU_PASS_COUNT : ED_PROF_MAX_PASSES;
            for (uint32_t i = 0u; i < np; ++i) pf.pass_ms[i] = ps->gpu_pass_ms[i];
            pf.alive_entities = alive;
            ed_profiler_push_frame(&g_profiler, &pf);
            if (g_profiler.mem.cat_count == 0u && draw_w > 0u && draw_h > 0u) {
                EdProfMemory pm;
                (void)ed_profiler_estimate_bow_slc(draw_w, draw_h, alive, 0u, true, &pm);
                if (ps->slc_hot_bytes > 0u) pm.slc_working_set_override = ps->slc_hot_bytes;
                if (ps->vram_used_bytes > 0u) pm.device_allocated_bytes = ps->vram_used_bytes;
                if (ps->vram_budget_bytes > 0u) pm.device_recommended_max_bytes = ps->vram_budget_bytes;
                ed_profiler_set_memory(&g_profiler, &pm);
            }
        } else if (dt > 0.0f) {
            ed_profiler_push_sample(&g_profiler, dt * 1000.0f, inst_gpu, NULL, 0u);
            if (g_profiler.mem.cat_count == 0u && draw_w > 0u && draw_h > 0u) {
                EdProfMemory pm;
                (void)ed_profiler_estimate_bow_slc(draw_w, draw_h, alive, 0u, true, &pm);
                ed_profiler_set_memory(&g_profiler, &pm);
            }
        }
        g_prof_last_total = g_profiler.total_frames;
    }

    /* Focus loss immediately releases drag latch & cancels in-flight tx. */
    if (in->focus_lost) {
        cancel_active_interaction();
    } else if (in->buttons == 0u && in->released == 0u) {
        g_ed.drag_owner = ED_OWNER_NONE;
    }

    /* Poll external file watcher & configurable autosave in EDIT (never during PIE/shot/headless). */
    if (g_ed.mode == ED_MODE_EDIT && !g_ed.pie_active && g_ed.doc) {
        (void)ed_persist_poll_watch(g_ed.host, g_ed.doc, now_s);
        bool allow_autosave = !g_ed.shot_mode && !(g_ed.host && g_ed.host->headless) &&
                              (!g_settings_inited || g_settings.cur.auto_save);
        double autosave_sec = (g_settings_inited && g_settings.cur.auto_save_sec >= 10)
                                  ? (double)g_settings.cur.auto_save_sec
                                  : ED_AUTOSAVE_SEC;
        if (!allow_autosave) {
            g_ed.autosave_armed = false;
        } else if (!g_ed.autosave_armed) {
            g_ed.last_autosave_s = now_s;
            g_ed.autosave_armed = true;
        } else if (now_s - g_ed.last_autosave_s >= autosave_sec) {
            g_ed.last_autosave_s = now_s;
            if (ed_undo_dirty_mask() != 0u) {
                (void)ed_persist_autosave(g_ed.host, g_ed.doc);
            }
        }
    }

    /* Begin immediate-mode UI frame. */
    ed_ui_begin(w_pt, h_pt, dpr, dt, in);

    bool con_was_open = ed_console_is_open(&g_console);
    bool other_modal = g_ed.palette_open || g_ed.shortcuts_open ||
                       g_ed.settings_open || (g_tmap_inited && g_tmap.modal_open) ||
                       (g_codex_inited && g_codex.modal_open) ||
                       (g_feats_inited && g_feats.modal_open);
    bool ws_text = (g_ed.mode != ED_MODE_PLAY) && !g_ed.game_view &&
                   ((g_ed.ws == ED_WS_VFX && ed_ws_vfx_wants_text()) ||
                    (g_ed.ws == ED_WS_STORY && ed_ws_story_wants_text()));
    bool other_text = ed_ui_is_text_active() || g_ed.prev_want_text || g_ed.palette_open || ws_text;
    bool allow_con_toggle = !other_modal && !other_text &&
        ((in->mods & (ED_MOD_CMD | ED_MOD_CTRL | ED_MOD_OPT)) == 0u) &&
        ed_keybinds_matches(ed_core_keybinds(), ED_KB_PLAY_CONSOLE, ED_KEY_GRAVE, ED_MOD_NONE);
    bool modal_open = other_modal || con_was_open;
    bool text_active = other_text || con_was_open;
    bool jump_in = is_playground_jump_in();

    bool keys_dispatched = false;

    /* PLAY mode fast path (still handles Tab/F1/Cmd+K/Cmd+S/`, PIE border, modals). */
    if (g_ed.mode == ED_MODE_PLAY) {
        if (!con_was_open) {
            dispatch_keys(in, NULL, text_active, modal_open, false);
        } else {
            g_ed.consumed_key = true;
        }
        keys_dispatched = true;
        if (g_ed.mode == ED_MODE_PLAY) {
            if (g_photo_inited && g_photo.active) {
                bool photo_blocked = modal_open || g_ed.palette_open || g_ed.shortcuts_open ||
                                     g_ed.settings_open || (g_tmap_inited && g_tmap.modal_open) ||
                                     (g_codex_inited && g_codex.modal_open) ||
                                     (g_feats_inited && g_feats.modal_open);
                uint32_t pact = ed_photo_draw(&g_photo, photo_blocked ? NULL : in, w_pt, h_pt, dt);
                if ((pact & ED_PHOTO_ACT_CLOSE) != 0u) {
                    ed_photo_set_active(&g_photo, false, g_photo.mood_idx);
                    g_ed.consumed_key = true;
                }
            } else {
                draw_pie_border(w_pt, h_pt);
                draw_full_perf_overlay((EdRect){ 0.0f, 0.0f, w_pt, h_pt }, dpr);
            }
            if (g_ed.palette_open) {
                int idx = ed_ui_draw_palette(&g_ed.palette_open, g_ed.cmds,
                                             g_ed.cmd_count, (uint8_t)g_ed.ws);
                if (idx >= 0 && (uint32_t)idx < g_ed.cmd_count) {
                    g_ed.cmds[idx].mru_rank = ++g_ed.mru_seq;
                }
            }
            if (g_ed.shortcuts_open) {
                ed_ui_draw_shortcuts(&g_ed.shortcuts_open, kShortcuts, kShortcutCount);
            }
            draw_tmap_and_settings_modals(draw_w, draw_h, render_w, render_h, dpr);
            bool con_used = ed_console_tick_and_draw(&g_console, in, dt, allow_con_toggle);
            bool con_now = ed_console_is_open(&g_console);

            bool wm = false, wk = false, wt = false;
            ed_ui_end(&wm, &wk, &wt, &g_ed.audit);
            bool photo_on = g_photo_inited && g_photo.active;
            bool tmap_on = g_tmap_inited && g_tmap.modal_open;
            bool codex_on = g_codex_inited && g_codex.modal_open;
            bool feats_on = g_feats_inited && g_feats.modal_open;
            bool m_now = g_ed.palette_open || g_ed.shortcuts_open || g_ed.settings_open ||
                         tmap_on || codex_on || feats_on || con_now || photo_on;
            g_ed.prev_want_text = wt;
            g_ed.capture = (EdInputCapture){
                .want_mouse = m_now || wm || con_used,
                .want_kbd = m_now || wk || wt || con_used || g_ed.consumed_key || g_ed.cmd_held,
                .want_text = wt || g_ed.palette_open || con_now,
                .owner = (m_now || wt) ? ED_OWNER_MODAL : (wm ? ED_OWNER_UI : ED_OWNER_GAME),
                .drag_owner = g_ed.drag_owner,
                .pad0 = 0u, .pad1 = 0u, .pad2 = 0u,
            };
            if (in->buttons == 0u) g_ed.drag_owner = ED_OWNER_NONE;
            return;
        }
        /* Just toggled PLAY -> EDIT on this frame: fall through to draw EDIT! */
        modal_open = g_ed.palette_open || g_ed.shortcuts_open || g_ed.settings_open ||
                     (g_tmap_inited && g_tmap.modal_open) ||
                     (g_codex_inited && g_codex.modal_open) ||
                     (g_feats_inited && g_feats.modal_open) || con_was_open;
        text_active = ed_ui_is_text_active() || g_ed.prev_want_text || g_ed.palette_open || con_was_open;
        jump_in = is_playground_jump_in();
    }

    /* Ensure active workspace has received its initial enter(). */
    if (!g_ed.ws_entered) {
        EdRect z = { 0, 0, 0, 0 };
        EdWsCtx ectx = make_ws_ctx(in, (EdRect){ 0, 0, w_pt, h_pt }, z, z, z, dt, now_s, false, false);
        ws_call_enter(g_ed.ws, &ectx);
        g_ed.ws_entered = true;
    }

    /* Compute responsive rect-cut dock layout. */
    EdRect top_r = { 0, 0, 0, 0 };
    EdRect status_r = { 0, 0, 0, 0 };
    EdRect left_r = { 0, 0, 0, 0 };
    EdRect right_r = { 0, 0, 0, 0 };
    EdRect bottom_r = { 0, 0, 0, 0 };
    EdRect vp_r = { 0, 0, w_pt, h_pt };
    if (!g_ed.game_view) {
        vp_r = ed_ui_dock_layout(&g_ed.docks[g_ed.ws],
                                 &top_r, &status_r, &left_r, &right_r, &bottom_r);
    }
    g_ed.last_vp_pt = vp_r;

    /* 4-tier pointer hit classification & drag_owner latching on mouseDown. */
    bool in_ui = !g_ed.game_view && (
        ed_ui_rect_contains(top_r, in->mx, in->my) ||
        ed_ui_rect_contains(status_r, in->mx, in->my) ||
        (left_r.w > 0.0f && ed_ui_rect_contains(left_r, in->mx, in->my)) ||
        (right_r.w > 0.0f && ed_ui_rect_contains(right_r, in->mx, in->my)) ||
        (bottom_r.h > 0.0f && ed_ui_rect_contains(bottom_r, in->mx, in->my)) ||
        ed_ui_is_point_in_popup(in->mx, in->my)
    );

    if (in->pressed != 0u && g_ed.drag_owner == ED_OWNER_NONE) {
        if (modal_open) {
            g_ed.drag_owner = ED_OWNER_MODAL;
        } else if (in_ui || ed_ui_is_any_active()) {
            g_ed.drag_owner = ED_OWNER_UI;
        } else if ((in->pressed & ED_MB_LEFT) != 0u &&
                   (ed_gizmo_is_hot(&g_ed.gizmo) || ed_gizmo_is_active(&g_ed.gizmo))) {
            g_ed.drag_owner = ED_OWNER_GIZMO;
        } else if (jump_in) {
            g_ed.drag_owner = ED_OWNER_GAME;
        } else {
            g_ed.drag_owner = ED_OWNER_CAM;
        }
    }

    bool allow_vp_hit = !modal_open && !in_ui && !jump_in &&
        (g_ed.drag_owner == ED_OWNER_NONE ||
         g_ed.drag_owner == ED_OWNER_GIZMO ||
         g_ed.drag_owner == ED_OWNER_CAM);
    bool allow_kbd = !modal_open && !text_active && !jump_in;

    /* Update editor 3D camera (blocked when modal, UI, or gizmo owns drag). */
    bool allow_cam_nav = !modal_open && !text_active && !jump_in &&
        ((g_ed.drag_owner == ED_OWNER_CAM) ||
         (g_ed.drag_owner == ED_OWNER_NONE && !in_ui && !ed_gizmo_is_active(&g_ed.gizmo)));
    bool rmb_lock = false;
    ed_gizmo_cam_update(&g_ed.cam, in, vp_r, dt, allow_cam_nav, &rmb_lock);
    g_ed.rmb_locking = rmb_lock;

    /* Build full-bleed camera matrices & EdGizmoFrame. */
    float vp_mat[16], ivp_mat[16];
    float aspect = w_pt / h_pt;
    ed_gizmo_cam_build_matrices(&g_ed.cam, aspect,
                                g_ed.view_mat, g_ed.proj_mat, vp_mat, ivp_mat);
    float cy = cosf(g_ed.cam.yaw), sy = sinf(g_ed.cam.yaw);
    float cp = cosf(g_ed.cam.pitch), sp = sinf(g_ed.cam.pitch);
    float fov_rad = g_ed.cam.fov_deg * (float)(M_PI / 180.0);
    float cam_pos[4] = { g_ed.cam.pos[0], g_ed.cam.pos[1], g_ed.cam.pos[2], ED_NEAR_Z };
    float cam_fwd[4] = { sy * cp, sp, -cy * cp, fov_rad };
    float ortho_h = g_ed.cam.is_ortho ? g_ed.cam.ortho_h : 0.0f;
    g_ed.gframe = ed_gizmo_frame_make(vp_mat, ivp_mat, cam_pos, cam_fwd,
                                      w_pt, h_pt, dpr, ortho_h,
                                      draw_w, draw_h, render_w, render_h);

    /* Begin gizmo batch, draw chrome & active workspace. */
    ed_gizmo_begin(&g_ed.gframe);

    EdWsCtx ws_ctx = make_ws_ctx(in, vp_r, left_r, right_r, bottom_r,
                                 dt, now_s, allow_vp_hit, allow_kbd);

    bool rmb_held = (in->buttons & ED_MB_RIGHT) != 0u;
    if (!keys_dispatched) {
        if (!con_was_open) {
            dispatch_keys(in, &ws_ctx, text_active, modal_open, rmb_held);
        } else {
            g_ed.consumed_key = true;
        }
    }

    if (g_ed.mode != ED_MODE_PLAY) {
        if (!g_ed.game_view) {
            draw_top_bar(top_r, dpr);
            draw_status_bar(status_r, dpr);
        }
        /* Re-sync ctx in case a shortcut switched workspace or game_view. */
        ws_ctx.dock = &g_ed.docks[g_ed.ws];
        ws_ctx.game_view = g_ed.game_view;
        ws_ctx.mode = g_ed.mode;
        ws_call_draw(g_ed.ws, &ws_ctx);

        /* Promote drag latch if a 3D gizmo claimed the mouseDown inside ws_draw. */
        if (ed_gizmo_is_active(&g_ed.gizmo) && g_ed.drag_owner == ED_OWNER_CAM) {
            g_ed.drag_owner = ED_OWNER_GIZMO;
        }

        draw_full_perf_overlay(vp_r, dpr);
    }

    draw_pie_border(w_pt, h_pt);

    if (g_ed.palette_open) {
        int idx = ed_ui_draw_palette(&g_ed.palette_open, g_ed.cmds,
                                     g_ed.cmd_count, (uint8_t)g_ed.ws);
        if (idx >= 0 && (uint32_t)idx < g_ed.cmd_count) {
            g_ed.cmds[idx].mru_rank = ++g_ed.mru_seq;
        }
    }
    if (g_ed.shortcuts_open) {
        ed_ui_draw_shortcuts(&g_ed.shortcuts_open, kShortcuts, kShortcutCount);
    }
    draw_tmap_and_settings_modals(draw_w, draw_h, render_w, render_h, dpr);
    bool con_used = ed_console_tick_and_draw(&g_console, in, dt, allow_con_toggle);
    bool con_now = ed_console_is_open(&g_console);

    uint32_t gizmo_nans = 0u;
    ed_gizmo_end(&gizmo_nans);

    bool want_mouse = false, want_kbd = false, want_text = false;
    ed_ui_end(&want_mouse, &want_kbd, &want_text, &g_ed.audit);
    if (!g_ed.game_view &&
        ((g_ed.ws == ED_WS_VFX && ed_ws_vfx_wants_text()) ||
         (g_ed.ws == ED_WS_STORY && ed_ws_story_wants_text()))) {
        want_text = true;
        want_kbd = true;
    }
    g_ed.audit.nan_verts += gizmo_nans;
    g_ed.prev_want_text = want_text;

    /* Forward cursor hint changes to host. */
    EdCursorHint hint = ed_ui_get_cursor_hint();
    if (hint != g_ed.last_cursor_hint) {
        g_ed.last_cursor_hint = hint;
        if (g_ed.host && g_ed.host->set_cursor_hint) {
            g_ed.host->set_cursor_hint(g_ed.host->user, hint);
        }
    }

    /* Finalize 4-tier capture state. */
    bool m_now = g_ed.palette_open || g_ed.shortcuts_open || g_ed.settings_open ||
                 (g_tmap_inited && g_tmap.modal_open) ||
                 (g_codex_inited && g_codex.modal_open) ||
                 (g_feats_inited && g_feats.modal_open) || con_now;
    bool t_now = want_text || g_ed.palette_open || con_now;
    bool in_edit = (g_ed.mode != ED_MODE_PLAY) && !is_playground_jump_in();

    EdInputOwner owner = ED_OWNER_GAME;
    if (m_now || t_now) {
        owner = ED_OWNER_MODAL;
    } else if (g_ed.drag_owner != ED_OWNER_NONE) {
        owner = g_ed.drag_owner;
    } else if (want_mouse || in_ui) {
        owner = ED_OWNER_UI;
    } else if (ed_gizmo_is_active(&g_ed.gizmo) || ed_gizmo_is_hot(&g_ed.gizmo)) {
        owner = ED_OWNER_GIZMO;
    } else if (in_edit) {
        owner = ED_OWNER_CAM;
    }

    if (in->buttons == 0u) {
        g_ed.drag_owner = ED_OWNER_NONE;
    }

    g_ed.capture = (EdInputCapture){
        .want_mouse = in_edit || m_now || want_mouse || con_used ||
                      (g_ed.drag_owner != ED_OWNER_NONE && g_ed.drag_owner != ED_OWNER_GAME),
        .want_kbd = in_edit || m_now || want_kbd || t_now || con_used || g_ed.consumed_key || g_ed.cmd_held,
        .want_text = t_now,
        .owner = owner,
        .drag_owner = g_ed.drag_owner,
        .pad0 = 0u, .pad1 = 0u, .pad2 = 0u,
    };
}

void ed_core_filter_game_input(BowInput *io_game_in) {
    if (!io_game_in) return;

    bool block_all = false;
    if (g_ed.mode != ED_MODE_PLAY && !is_playground_jump_in()) {
        block_all = true;
    } else if (g_ed.palette_open || g_ed.shortcuts_open ||
               g_ed.settings_open || (g_tmap_inited && g_tmap.modal_open) ||
               (g_codex_inited && g_codex.modal_open) ||
               (g_feats_inited && g_feats.modal_open) ||
               ed_console_is_open(&g_console) ||
               g_ed.capture.want_text || g_ed.capture.want_kbd ||
               g_ed.consumed_key || g_ed.cmd_held) {
        block_all = true;
    }

    if (block_all) {
        io_game_in->buttons &= BTN_QUIT;
        io_game_in->look_dx = 0.0f;
        io_game_in->look_dy = 0.0f;
        io_game_in->reserved0 = 0.0f;
        return;
    }

    if (g_ed.capture.want_mouse) {
        io_game_in->look_dx = 0.0f;
        io_game_in->look_dy = 0.0f;
        io_game_in->reserved0 = 0.0f;
    }

    /* Discard macOS post-warp mouse-delta spike on EDIT -> PLAY. */
    if (g_ed.skip_mouse_deltas > 0u) {
        g_ed.skip_mouse_deltas--;
        io_game_in->look_dx = 0.0f;
        io_game_in->look_dy = 0.0f;
    }
}

EdInputCapture ed_core_get_capture(void) {
    return g_ed.capture;
}

EdAudit ed_core_get_audit(void) {
    return g_ed.audit;
}

EdDocument *ed_core_get_doc(void) {
    return g_ed.doc;
}

EdCam *ed_core_get_cam(void) {
    return &g_ed.cam;
}

EdSelection *ed_core_get_selection(void) {
    return &g_ed.sel;
}

bool ed_core_should_hide_viewmodel(void) {
    if (g_photo_inited && ed_photo_should_hide_bow(&g_photo)) return true;
    return g_ed.mode != ED_MODE_PLAY && !is_playground_jump_in();
}

bool ed_core_should_lock_cursor(void) {
    if (g_ed.palette_open || g_ed.shortcuts_open || g_ed.settings_open ||
        (g_tmap_inited && g_tmap.modal_open) ||
        (g_codex_inited && g_codex.modal_open) ||
        (g_feats_inited && g_feats.modal_open) || ed_console_is_open(&g_console)) return false;
    if (g_photo_inited && g_photo.active) return false;
    if (g_ed.mode == ED_MODE_PLAY) return true;
    if (is_playground_jump_in()) return true;
    return g_ed.rmb_locking;
}

bool ed_core_consume_skip_rb(void) {
    if (g_ed.skip_rb == 0u) return false;
    g_ed.skip_rb--;
    return true;
}

/* -------------------------------------------------------------------------- */
/* 9. Headless --editor-shot Preset Driver & ed_audit Gate                    */
/* -------------------------------------------------------------------------- */

EdShotTarget ed_core_parse_shot_target(const char *name) {
    if (!name || !name[0]) return ED_SHOT_NONE;
    if (strcmp(name, "world") == 0)       return ED_SHOT_WORLD;
    if (strcmp(name, "world_brush") == 0) return ED_SHOT_WORLD_BRUSH;
    if (strcmp(name, "ecs") == 0)         return ED_SHOT_ECS;
    if (strcmp(name, "playground") == 0)  return ED_SHOT_PLAYGROUND;
    if (strcmp(name, "anim_pose") == 0)   return ED_SHOT_ANIM_POSE;
    if (strcmp(name, "anim_curves") == 0) return ED_SHOT_ANIM_CURVES;
    if (strcmp(name, "anim_weight") == 0) return ED_SHOT_ANIM_WEIGHT;
    if (strcmp(name, "vfx") == 0)         return ED_SHOT_VFX;
    if (strcmp(name, "story") == 0)       return ED_SHOT_STORY;
    if (strcmp(name, "palette") == 0)     return ED_SHOT_PALETTE;
    if (strcmp(name, "help") == 0)        return ED_SHOT_HELP;
    if (strcmp(name, "shader_code") == 0) return ED_SHOT_SHADER_CODE;
    if (strcmp(name, "world_gen") == 0)   return ED_SHOT_WORLD_GEN;
    if (strcmp(name, "waves") == 0)       return ED_SHOT_WAVES;
    if (strcmp(name, "photo") == 0)       return ED_SHOT_PHOTO;
    if (strcmp(name, "tacmap") == 0)      return ED_SHOT_TACMAP;
    if (strcmp(name, "settings") == 0)    return ED_SHOT_SETTINGS;
    if (strcmp(name, "doctor") == 0)      return ED_SHOT_DOCTOR;
    if (strcmp(name, "atmos") == 0)       return ED_SHOT_ATMOS;
    if (strcmp(name, "bow_tuner") == 0)   return ED_SHOT_BOW_TUNER;
    if (strcmp(name, "anim_qa") == 0)     return ED_SHOT_ANIM_QA;
    if (strcmp(name, "codex") == 0)       return ED_SHOT_CODEX;
    if (strcmp(name, "bestiary") == 0)    return ED_SHOT_BESTIARY;
    if (strcmp(name, "spline") == 0)      return ED_SHOT_SPLINE;
    if (strcmp(name, "rig_tpl") == 0)     return ED_SHOT_RIG_TPL;
    if (strcmp(name, "anim_stag") == 0)   return ED_SHOT_ANIM_STAG;
    if (strcmp(name, "keybinds") == 0)     return ED_SHOT_KEYBINDS;
    if (strcmp(name, "shader_graph") == 0) return ED_SHOT_SHADER_GRAPH;
    if (strcmp(name, "feats") == 0)        return ED_SHOT_FEATS;
    if (strcmp(name, "sfx_lab") == 0)      return ED_SHOT_SFX_LAB;
    if (strcmp(name, "blendspace") == 0)   return ED_SHOT_BLENDSPACE;
    if (strcmp(name, "lights") == 0)       return ED_SHOT_LIGHTS;
    if (strcmp(name, "lore_ed") == 0)      return ED_SHOT_LORE_ED;
    return ED_SHOT_NONE;
}

static void open_ws_docks(EdWorkspace ws) {
    EdDockState *d = &g_ed.docks[ws];
    d->collapsed_all = false;
    d->left_open = true;
    d->right_open = true;
    d->bottom_open = d->has_bottom;
}

static void set_shot_cam(float x, float y, float z, float yaw, float pitch, float pivot_dist) {
    const float pos[4] = { x, y, z, 1.0f };
    g_ed.cam.pivot[3] = pivot_dist;
    ed_gizmo_cam_set_pose(&g_ed.cam, pos, yaw, pitch);
    g_ed.cam_seeded = true;
}

void ed_core_apply_shot_target(EdShotTarget target) {
    if (target == ED_SHOT_NONE) return;
    if (g_photo_inited && target != ED_SHOT_PHOTO) ed_photo_set_active(&g_photo, false, 0u);
    g_ed.shot_mode = true;
    if (g_settings_inited) g_settings.auto_persist = false;
    if (g_feats_inited) {
        g_feats.auto_persist = false;
        g_feats.suppress_toasts = true;
        ed_feats_close(&g_feats);
        ed_feats_clear_toasts(&g_feats);
    }
    if (g_tmap_inited) g_tmap.modal_open = false;
    if (g_codex_inited) ed_codex_close(&g_codex);
    init_default_docks(g_ed.docks);
    ed_core_set_mode(ED_MODE_EDIT);
    g_ed.game_view = false;
    g_ed.palette_open = false;
    g_ed.shortcuts_open = false;
    g_ed.settings_open = false;
    g_ed.perf_mode = ED_PERF_PILL;

    switch (target) {
        case ED_SHOT_WORLD:
            ed_core_set_workspace(ED_WS_WORLD);
            open_ws_docks(ED_WS_WORLD);
            ed_ws_world_set_brush_active(false);
            g_ed.gizmo.tool = ED_TOOL_MOVE;
            set_shot_cam(4.0f, 12.5f, 34.0f, -0.06f, -0.10f, 28.0f);
            if (g_ed.doc && g_ed.doc->platform_count > 0u) {
                /* Pick the platform closest to the foreground valley sightline (4, 4, 4). */
                uint32_t best = 0u;
                float best_d2 = 1e30f;
                for (uint32_t i = 0u; i < g_ed.doc->platform_count; ++i) {
                    const BowPlatform *pl = &g_ed.doc->platforms[i];
                    if (pl->cz > 24.0f || pl->cz < -42.0f) continue;
                    float dx = pl->cx - 2.0f, dz = pl->cz - 0.0f;
                    float d2 = dx * dx + dz * dz;
                    if (d2 < best_d2) { best_d2 = d2; best = i; }
                }
                g_ed.sel = (EdSelection){
                    .kind = ED_SEL_PLATFORM,
                    .index = best,
                    .uid = g_ed.doc->platform_uids[best],
                };
            } else if (g_ed.doc && g_ed.doc->prop_count > 0u) {
                g_ed.sel = (EdSelection){
                    .kind = ED_SEL_PROP,
                    .index = 0u,
                    .uid = g_ed.doc->prop_uids[0],
                };
            }
            break;
        case ED_SHOT_WORLD_BRUSH:
            ed_core_set_workspace(ED_WS_WORLD);
            open_ws_docks(ED_WS_WORLD);
            ed_ws_world_set_brush_active(true);
            set_shot_cam(2.0f, 18.0f, 30.0f, -0.04f, -0.44f, 30.0f);
            break;
        case ED_SHOT_ECS:
            ed_core_set_workspace(ED_WS_ECS);
            open_ws_docks(ED_WS_ECS);
            set_shot_cam(8.0f, 16.0f, 38.0f, -0.10f, -0.06f, 40.0f);
            if (g_ed.sel.kind == ED_SEL_NONE) {
                g_ed.sel = (EdSelection){
                    .kind = ED_SEL_CPU_ENT,
                    .index = 0u,
                    .ent = { .index = 0u, .gen = 1u, .domain = 0u, .pad0 = 0u },
                };
            }
            break;
        case ED_SHOT_PLAYGROUND:
            ed_core_set_workspace(ED_WS_PLAYGROUND);
            open_ws_docks(ED_WS_PLAYGROUND);
            ed_ws_lab_select_arch(ED_ARCH_ASH_WOLF);
            /* 3/4 front-side hero framing on Ash Wolf at (0, 0.46, 0). */
            set_shot_cam(1.55f, 0.96f, 1.55f, -0.785f, -0.22f, 2.25f);
            break;
        case ED_SHOT_ANIM_POSE:
            ed_core_set_workspace(ED_WS_ANIMATE);
            open_ws_docks(ED_WS_ANIMATE);
            (void)ed_ws_anim_open_arch(g_ed.host, ED_ARCH_ASH_WOLF);
            ed_ws_anim_set_lens(ED_LENS_POSE);
            ed_ws_anim_set_curves_open(false);
            /* 3/4 side-front framing showing full silhouette, spine, tail, arcs & ghosts. */
            set_shot_cam(1.85f, 0.88f, 1.05f, -1.055f, -0.20f, 2.15f);
            break;
        case ED_SHOT_ANIM_CURVES:
            ed_core_set_workspace(ED_WS_ANIMATE);
            open_ws_docks(ED_WS_ANIMATE);
            g_ed.docks[ED_WS_ANIMATE].bottom_h = 296.0f;
            (void)ed_ws_anim_open_arch(g_ed.host, ED_ARCH_ASH_WOLF);
            ed_ws_anim_set_lens(ED_LENS_POSE);
            ed_ws_anim_set_curves_open(true);
            set_shot_cam(1.90f, 0.88f, 1.08f, -1.055f, -0.20f, 2.20f);
            break;
        case ED_SHOT_ANIM_WEIGHT:
            ed_core_set_workspace(ED_WS_ANIMATE);
            open_ws_docks(ED_WS_ANIMATE);
            (void)ed_ws_anim_open_arch(g_ed.host, ED_ARCH_ASH_WOLF);
            ed_ws_anim_set_lens(ED_LENS_WEIGHT);
            ed_ws_anim_set_curves_open(false);
            /* View the wolf's left side (-X) where active bone f_upper.L & Turbo heatmap live. */
            set_shot_cam(-1.68f, 0.86f, 1.02f, 1.025f, -0.20f, 2.00f);
            break;
        case ED_SHOT_VFX:
            ed_core_set_workspace(ED_WS_VFX);
            open_ws_docks(ED_WS_VFX);
            set_shot_cam(3.0f, 12.0f, 34.0f, -0.04f, -0.08f, 28.0f);
            break;
        case ED_SHOT_STORY:
            ed_core_set_workspace(ED_WS_STORY);
            open_ws_docks(ED_WS_STORY);
            set_shot_cam(4.0f, 13.0f, 34.0f, -0.06f, -0.08f, 30.0f);
            break;
        case ED_SHOT_PALETTE:
            ed_core_set_workspace(ED_WS_WORLD);
            open_ws_docks(ED_WS_WORLD);
            set_shot_cam(4.0f, 12.5f, 34.0f, -0.06f, -0.10f, 28.0f);
            g_ed.palette_open = true;
            break;
        case ED_SHOT_HELP:
            ed_core_set_workspace(ED_WS_WORLD);
            open_ws_docks(ED_WS_WORLD);
            set_shot_cam(4.0f, 12.5f, 34.0f, -0.06f, -0.10f, 28.0f);
            g_ed.shortcuts_open = true;
            break;
        case ED_SHOT_SHADER_CODE:
            ed_core_set_workspace(ED_WS_VFX);
            open_ws_docks(ED_WS_VFX);
            g_ed.docks[ED_WS_VFX].has_bottom = true;
            g_ed.docks[ED_WS_VFX].bottom_open = true;
            g_ed.docks[ED_WS_VFX].bottom_h = 380.0f;
            ed_ws_vfx_open_code();
            set_shot_cam(3.0f, 12.0f, 34.0f, -0.04f, -0.08f, 28.0f);
            break;
        case ED_SHOT_WORLD_GEN:
            ed_core_set_workspace(ED_WS_WORLD);
            open_ws_docks(ED_WS_WORLD);
            g_ed.docks[ED_WS_WORLD].right_w = 320.0f;
            ed_ws_world_set_brush_active(false);
            ed_ws_world_open_gen();
            set_shot_cam(2.0f, 20.0f, 36.0f, -0.04f, -0.36f, 34.0f);
            break;
        case ED_SHOT_WAVES:
            ed_core_set_workspace(ED_WS_STORY);
            open_ws_docks(ED_WS_STORY);
            g_ed.docks[ED_WS_STORY].has_bottom = true;
            g_ed.docks[ED_WS_STORY].bottom_open = true;
            g_ed.docks[ED_WS_STORY].bottom_h = 340.0f;
            ed_ws_story_open_waves();
            set_shot_cam(4.0f, 13.0f, 34.0f, -0.06f, -0.08f, 30.0f);
            break;
        case ED_SHOT_PHOTO:
            ensure_photo_init();
            ed_core_set_mode(ED_MODE_PLAY);
            ed_photo_set_active(&g_photo, true, 0u);
            g_photo.letterbox = true;
            g_photo.grid = ED_PHOTO_GRID_THIRDS;
            g_photo.ui_hidden = false;
            break;
        case ED_SHOT_TACMAP:
            ensure_tmap_init();
            ed_core_set_mode(ED_MODE_PLAY);
            ed_tactical_map_reset_view(&g_tmap);
            g_tmap.modal_open = true;
            break;
        case ED_SHOT_SETTINGS:
            ensure_settings_init();
            g_settings.auto_persist = false;
            ed_core_set_mode(ED_MODE_PLAY);
            g_settings.active_tab = ED_SET_TAB_GRAPHICS;
            g_ed.settings_open = true;
            break;
        case ED_SHOT_DOCTOR:
            ed_core_set_workspace(ED_WS_WORLD);
            open_ws_docks(ED_WS_WORLD);
            g_ed.docks[ED_WS_WORLD].right_w = 340.0f;
            ed_ws_world_set_brush_active(false);
            ed_ws_world_open_doctor();
            set_shot_cam(2.0f, 20.0f, 36.0f, -0.04f, -0.36f, 34.0f);
            break;
        case ED_SHOT_ATMOS:
            ed_core_set_workspace(ED_WS_VFX);
            open_ws_docks(ED_WS_VFX);
            g_ed.docks[ED_WS_VFX].right_w = 340.0f;
            ed_ws_vfx_open_atmos();
            set_shot_cam(3.0f, 12.0f, 34.0f, -0.04f, -0.08f, 28.0f);
            break;
        case ED_SHOT_BOW_TUNER:
            ed_core_set_workspace(ED_WS_PLAYGROUND);
            open_ws_docks(ED_WS_PLAYGROUND);
            g_ed.docks[ED_WS_PLAYGROUND].has_bottom = true;
            g_ed.docks[ED_WS_PLAYGROUND].bottom_open = true;
            g_ed.docks[ED_WS_PLAYGROUND].bottom_h = 340.0f;
            ed_ws_lab_select_arch(ED_ARCH_ASH_WOLF);
            ed_ws_lab_open_bow_tuner();
            set_shot_cam(1.55f, 0.96f, 1.55f, -0.785f, -0.22f, 2.25f);
            break;
        case ED_SHOT_ANIM_QA:
            ed_core_set_workspace(ED_WS_ANIMATE);
            open_ws_docks(ED_WS_ANIMATE);
            g_ed.docks[ED_WS_ANIMATE].right_w = 340.0f;
            (void)ed_ws_anim_open_arch(g_ed.host, ED_ARCH_ASH_WOLF);
            ed_ws_anim_set_lens(ED_LENS_POSE);
            ed_ws_anim_set_curves_open(false);
            ed_ws_anim_open_doctor();
            set_shot_cam(1.85f, 0.88f, 1.05f, -1.055f, -0.20f, 2.15f);
            break;
        case ED_SHOT_CODEX:
            ensure_codex_init();
            ed_core_set_mode(ED_MODE_PLAY);
            ed_codex_set_reveal_all(&g_codex, true);
            ed_codex_open(&g_codex, ED_CODEX_TAB_CHRONICLE);
            break;
        case ED_SHOT_BESTIARY:
            ensure_codex_init();
            ed_core_set_mode(ED_MODE_PLAY);
            ed_codex_set_reveal_all(&g_codex, true);
            ed_codex_open(&g_codex, ED_CODEX_TAB_BESTIARY);
            break;
        case ED_SHOT_SPLINE:
            ed_core_set_workspace(ED_WS_WORLD);
            open_ws_docks(ED_WS_WORLD);
            g_ed.docks[ED_WS_WORLD].right_w = 340.0f;
            ed_ws_world_open_spline();
            ed_ws_world_apply_spline_preset(0); /* Avenue */
            set_shot_cam(12.0f, 18.0f, 34.0f, -0.32f, -0.42f, 36.0f);
            break;
        case ED_SHOT_RIG_TPL:
            ed_core_set_workspace(ED_WS_ANIMATE);
            open_ws_docks(ED_WS_ANIMATE);
            g_ed.docks[ED_WS_ANIMATE].right_w = 340.0f;
            (void)ed_ws_anim_open_arch(g_ed.host, ED_ARCH_ASH_WOLF);
            ed_ws_anim_set_lens(ED_LENS_POSE);
            ed_ws_anim_set_curves_open(false);
            ed_ws_anim_open_rig_tpl();
            set_shot_cam(1.85f, 0.88f, 1.05f, -1.055f, -0.20f, 2.15f);
            break;
        case ED_SHOT_ANIM_STAG:
            ed_core_set_workspace(ED_WS_ANIMATE);
            open_ws_docks(ED_WS_ANIMATE);
            (void)ed_ws_anim_open_arch(g_ed.host, ED_ARCH_DAWN_STAG);
            ed_ws_anim_set_lens(ED_LENS_POSE);
            ed_ws_anim_set_curves_open(false);
            /* 3/4 side-front hero framing on Dawn Stag (height 2.375 m). */
            set_shot_cam(3.25f, 1.65f, 2.15f, -1.008f, -0.13f, 3.85f);
            break;
        case ED_SHOT_KEYBINDS:
            ensure_settings_init();
            g_settings.auto_persist = false;
            ed_core_set_mode(ED_MODE_PLAY);
            g_settings.active_tab = ED_SET_TAB_KEYBINDS;
            g_ed.settings_open = true;
            break;
        case ED_SHOT_SHADER_GRAPH:
            ed_core_set_workspace(ED_WS_VFX);
            open_ws_docks(ED_WS_VFX);
            g_ed.docks[ED_WS_VFX].has_bottom = true;
            g_ed.docks[ED_WS_VFX].bottom_open = true;
            g_ed.docks[ED_WS_VFX].bottom_h = 390.0f;
            ed_ws_vfx_open_graph();
            set_shot_cam(3.0f, 12.0f, 34.0f, -0.04f, -0.08f, 28.0f);
            break;
        case ED_SHOT_FEATS:
            ensure_feats_init();
            g_feats.auto_persist = false;
            ed_core_set_mode(ED_MODE_PLAY);
            if (ed_feats_unlocked_count(&g_feats) == 0u) {
                ed_feats_seed_preview(&g_feats);
            }
            ed_feats_open(&g_feats);
            break;
        case ED_SHOT_SFX_LAB:
            ed_core_set_workspace(ED_WS_STORY);
            open_ws_docks(ED_WS_STORY);
            g_ed.docks[ED_WS_STORY].has_bottom = true;
            g_ed.docks[ED_WS_STORY].bottom_open = true;
            g_ed.docks[ED_WS_STORY].bottom_h = 380.0f;
            ed_ws_story_open_sfx_lab();
            set_shot_cam(4.0f, 13.0f, 34.0f, -0.06f, -0.08f, 30.0f);
            break;
        case ED_SHOT_BLENDSPACE:
            ed_core_set_workspace(ED_WS_ANIMATE);
            open_ws_docks(ED_WS_ANIMATE);
            g_ed.docks[ED_WS_ANIMATE].has_bottom = true;
            g_ed.docks[ED_WS_ANIMATE].bottom_open = true;
            g_ed.docks[ED_WS_ANIMATE].bottom_h = 340.0f;
            (void)ed_ws_anim_open_arch(g_ed.host, ED_ARCH_ASH_WOLF);
            ed_ws_anim_set_lens(ED_LENS_POSE);
            ed_ws_anim_open_blendspace();
            set_shot_cam(1.85f, 0.88f, 1.05f, -1.055f, -0.20f, 2.15f);
            break;
        case ED_SHOT_LIGHTS:
            ed_core_set_workspace(ED_WS_WORLD);
            open_ws_docks(ED_WS_WORLD);
            g_ed.docks[ED_WS_WORLD].right_w = 340.0f;
            ed_ws_world_set_brush_active(false);
            ed_ws_world_open_lights();
            set_shot_cam(4.0f, 14.0f, 34.0f, -0.06f, -0.18f, 30.0f);
            break;
        case ED_SHOT_LORE_ED:
            ed_core_set_workspace(ED_WS_STORY);
            open_ws_docks(ED_WS_STORY);
            g_ed.docks[ED_WS_STORY].has_bottom = true;
            g_ed.docks[ED_WS_STORY].bottom_open = true;
            g_ed.docks[ED_WS_STORY].bottom_h = 390.0f;
            ed_ws_story_open_lore_editor();
            set_shot_cam(4.0f, 13.0f, 34.0f, -0.06f, -0.08f, 30.0f);
            break;
        case ED_SHOT_NONE:
            break;
    }
}

void ed_core_format_audit_line(const EdAudit *a, const char *ws_name,
                               float mean_luma, float dark_lt10_pct,
                               char *buf, size_t cap) {
    if (!buf || cap == 0u) return;
    EdAudit z;
    memset(&z, 0, sizeof(z));
    const EdAudit *p = a ? a : &z;
    snprintf(buf, cap,
             "ed_audit ws=%s ui_overlaps=%u clipped_labels=%u scissor_oob=%u "
             "missing_glyphs=%u nan_verts=%u mean=%.1f dark_lt10=%.1f",
             (ws_name && ws_name[0]) ? ws_name : ed_core_workspace_name(g_ed.ws),
             p->ui_overlaps, p->clipped_labels, p->scissor_oob,
             p->missing_glyphs, p->nan_verts,
             (double)mean_luma, (double)dark_lt10_pct);
}

bool ed_core_audit_passed(const EdAudit *a, float mean_luma, float dark_lt10_pct) {
    if (!a) return false;
    if (!isfinite(mean_luma) || !isfinite(dark_lt10_pct)) return false;
    return a->ui_overlaps == 0u &&
           a->scissor_oob == 0u &&
           a->missing_glyphs == 0u &&
           a->nan_verts == 0u &&
           mean_luma >= 2.0f &&
           dark_lt10_pct <= 99.0f;
}

/* -------------------------------------------------------------------------- */
/* 10. 4-Frame GPU Retirement Graveyard & P8 Metal Hook (ObjC ARC)            */
/* -------------------------------------------------------------------------- */

void ed_retire_drain(EdRetireQueue *q, uint64_t cur_frame) {
    if (!q) return;
    while (q->count > 0u) {
        EdRetireSlot *s = &q->slots[q->head];
        if (cur_frame < s->retire_at_frame) break;
        for (uint32_t i = 0u; i < ED_RETIRE_SLOT_RES; ++i) {
            s->res[i] = nil;
        }
        s->count = 0u;
        s->retire_at_frame = 0u;
        q->head = (q->head + 1u) % ED_RETIRE_QUEUE_CAP;
        q->count--;
    }
}

void ed_retire_flush_all(EdRetireQueue *q) {
    if (!q) return;
    for (uint32_t k = 0u; k < ED_RETIRE_QUEUE_CAP; ++k) {
        EdRetireSlot *s = &q->slots[k];
        for (uint32_t i = 0u; i < ED_RETIRE_SLOT_RES; ++i) {
            s->res[i] = nil;
        }
        s->count = 0u;
        s->retire_at_frame = 0u;
    }
    q->head = 0u;
    q->count = 0u;
}

bool ed_retire_push(EdRetireQueue *q, uint64_t cur_frame,
                    id<MTLResource> const *res, uint32_t count) {
    if (!q) return false;
    ed_retire_drain(q, cur_frame);
    if (!res || count == 0u) return true;

    uint32_t non_nil = 0u;
    for (uint32_t i = 0u; i < count; ++i) {
        if (res[i] != nil) non_nil++;
    }
    if (non_nil == 0u) return true;

    uint32_t slots_needed = (non_nil + ED_RETIRE_SLOT_RES - 1u) / ED_RETIRE_SLOT_RES;
    if (q->count + slots_needed > ED_RETIRE_QUEUE_CAP) {
        return false; /* never prematurely drop in-flight GPU resources */
    }

    uint64_t retire_at = cur_frame + (uint64_t)ED_RETIRE_FRAMES;
    uint32_t idx = 0u;
    for (uint32_t s_i = 0u; s_i < slots_needed; ++s_i) {
        uint32_t pos = (q->head + q->count) % ED_RETIRE_QUEUE_CAP;
        EdRetireSlot *slot = &q->slots[pos];
        slot->retire_at_frame = retire_at;
        uint32_t k = 0u;
        while (idx < count && k < ED_RETIRE_SLOT_RES) {
            if (res[idx] != nil) {
                slot->res[k++] = res[idx];
            }
            idx++;
        }
        for (uint32_t z = k; z < ED_RETIRE_SLOT_RES; ++z) {
            slot->res[z] = nil;
        }
        slot->count = k;
        q->count++;
    }
    return true;
}

bool ed_core_init_metal(const EdMetalCtx *mctx, float dpr) {
    if (!mctx || !mctx->device) return false;
    ed_core_shutdown_metal();

    if (mctx->ui_lib) {
        g_ed.ui_metal_ok = ed_ui_init(mctx->device, mctx->ui_lib, dpr > 0.0f ? dpr : 1.0f);
    }
    if (mctx->gizmo_lib) {
        g_ed.gizmo_metal_ok = ed_gizmo_init(mctx->device, mctx->gizmo_lib);
    }
    if (mctx->anim_lib) {
        g_ed.anim_metal_ok = ed_anim_overlay_init(mctx->device, mctx->anim_lib);
    }
    id<MTLLibrary> mlib = mctx->mat_lib ? mctx->mat_lib : mctx->ui_lib;
    if (mlib) {
        g_ed.mat_metal_ok = ed_ws_vfx_init_metal(mctx->device, mlib);
    }
    ensure_tmap_init();
    (void)ed_tactical_map_init_gpu(&g_tmap, mctx->device, ED_TMAP_DEFAULT_IMAGE_SLOT);
    ensure_profiler_init();
    ed_profiler_set_metal_target(&g_profiler, mctx->device, nil);
    return g_ed.ui_metal_ok;
}

bool ed_core_encode_previews(const EdMetalCtx *mctx, id<MTLCommandBuffer> cb,
                             const PbrTexBank *pbr_bank) {
    if (!g_ed.initialized || !cb) return false;
    if (g_ed.mode == ED_MODE_PLAY || g_ed.game_view) return false;
    if (g_ed.ws != ED_WS_VFX || !ed_ws_vfx_is_materials_open()) return false;
    if (!g_ed.mat_metal_ok && mctx && mctx->device) {
        id<MTLLibrary> mlib = mctx->mat_lib ? mctx->mat_lib : mctx->ui_lib;
        if (mlib) {
            g_ed.mat_metal_ok = ed_ws_vfx_init_metal(mctx->device, mlib);
        }
    }
    const PbrTexBank *bank = pbr_bank ? pbr_bank : (mctx ? mctx->pbr_bank : NULL);
    return ed_ws_vfx_encode_preview(cb, bank, g_ed.last_dt);
}

void ed_core_rebuild_atlas(float dpr) {
    if (g_ed.ui_metal_ok) {
        ed_ui_rebuild_atlas(dpr > 0.0f ? dpr : 1.0f);
    }
}

void ed_core_encode_p8(id<MTLRenderCommandEncoder> enc, const EdMetalCtx *mctx,
                       uint32_t ring_slot, uint32_t draw_w, uint32_t draw_h) {
    if (!enc || !g_ed.initialized || draw_w == 0u || draw_h == 0u) return;
    id<MTLTexture> depth_tex = mctx ? mctx->depth_tex : nil;

    if (g_ed.mode != ED_MODE_PLAY && !g_ed.game_view) {
        bool drew_anim = false;
        if (g_ed.ws == ED_WS_ANIMATE && g_ed.anim_metal_ok) {
            EdAnimOverlayDesc desc;
            memset(&desc, 0, sizeof(desc));
            if (ed_ws_anim_get_overlay_desc(&desc)) {
                EdOverlayFrame ovf;
                memset(&ovf, 0, sizeof(ovf));
                memcpy(ovf.view_proj, g_ed.gframe.view_proj, sizeof(ovf.view_proj));
                memcpy(ovf.view, g_ed.view_mat, sizeof(ovf.view));
                memcpy(ovf.cam_pos, g_ed.gframe.cam_pos, sizeof(ovf.cam_pos));
                ovf.vp_px[0] = (float)draw_w;
                ovf.vp_px[1] = (float)draw_h;
                ovf.vp_px[2] = 1.0f / (float)draw_w;
                ovf.vp_px[3] = 1.0f / (float)draw_h;
                ovf.params[0] = g_ed.last_dpr > 0.0f ? g_ed.last_dpr : 1.0f;
                ovf.params[1] = ED_FAR_Z;
                ovf.params[2] = desc.onion.fresnel_pow > 0.0f ? desc.onion.fresnel_pow : 2.2f;
                ovf.params[3] = desc.onion.alpha;
                ovf.flags = desc.overlay_flags;
                ovf.bone_alpha = desc.bone_alpha;
                ovf.arc_width_pt = desc.arc.width_pt > 0.0f ? desc.arc.width_pt : 2.25f;

                ed_anim_overlay_update(ring_slot, &ovf, &desc);

                /* Slices 1..G: Fresnel onion ghosts + solid hero mesh / weight-paint heatmap */
                if (mctx && mctx->creature_pack && desc.rig) {
                    const CreaturePack *cp = mctx->creature_pack;
                    uint32_t arch = desc.rig->arch;
                    if (arch < HORDE_ARCH_COUNT && (cp->presentMask & (1u << arch)) != 0u) {
                        ed_anim_overlay_encode_ghosts(enc, ring_slot, cp->vb, cp->ib,
                                                      &cp->slices[arch][0]);
                    }
                }
                /* Slice G+1 [0.10, 0.12]: debug lines + motion arcs */
                if (g_ed.gizmo_metal_ok) {
                    ed_gizmo_encode_lines(enc, ring_slot, depth_tex);
                }
                ed_anim_overlay_encode_arcs(enc, ring_slot, depth_tex);
                /* Slice G+2 [0.02, 0.10]: X-ray bones */
                ed_anim_overlay_encode_bones(enc, ring_slot, depth_tex);
                /* Slice G+3 [0.00, 0.02]: 3D transform gizmo handles */
                if (g_ed.gizmo_metal_ok) {
                    ed_gizmo_encode_handles(enc, ring_slot, depth_tex);
                }
                drew_anim = true;
            }
        }
        if (!drew_anim && g_ed.gizmo_metal_ok) {
            ed_gizmo_encode(enc, ring_slot, depth_tex);
        }
    }

    /* Slice G+4: ed_ui (BASE / CANVAS_FG / POPUP / OVERLAY) */
    if (g_ed.ui_metal_ok) {
        ed_ui_encode(enc, ring_slot, draw_w, draw_h);
    }
}

void ed_core_shutdown_metal(void) {
    if (g_tmap_inited) {
        ed_tactical_map_shutdown(&g_tmap);
        g_tmap_inited = false;
    }
    if (g_profiler_inited) {
        ed_profiler_set_metal_target(&g_profiler, nil, nil);
    }
    ed_retire_flush_all(&g_retire);
    if (g_ed.mat_metal_ok) {
        ed_ws_vfx_shutdown_metal();
        g_ed.mat_metal_ok = false;
    }
    if (g_ed.anim_metal_ok) {
        ed_anim_overlay_shutdown();
        g_ed.anim_metal_ok = false;
    }
    if (g_ed.gizmo_metal_ok) {
        ed_gizmo_shutdown();
        g_ed.gizmo_metal_ok = false;
    }
    if (g_ed.ui_metal_ok) {
        ed_ui_shutdown();
        g_ed.ui_metal_ok = false;
    }
}
