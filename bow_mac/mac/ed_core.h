#ifndef BOW_ED_CORE_H
#define BOW_ED_CORE_H

/*
 * bow Wave 8 — Editor Core, Undo/Redo, PIE, Persistence, Host Bridge,
 *              6 Workspaces, CamSeq & `bow_ed_*` Blood FFI Contract
 *
 * Key invariants:
 *   - NO dependency on game_abi.h or audio_abi.h (written concurrently by G0).
 *     Story, Audio, Mood, and Shrine integrations pass through self-contained
 *     optional callback structs (EdStoryHooks, EdAudioHooks) inside EdHostBridge.
 *   - EdHostBridge and all shared structs have IDENTICAL layout in pure C23 (.c)
 *     and ObjC ARC (.m); Metal-typed objects live strictly in EdMetalCtx /
 *     EdRetireSlot under #ifdef __OBJC__.
 *   - Zero 3-lane vectors.
 *   - ED_WS_COUNT == 6u: 0=WORLD, 1=ECS, 2=PLAYGROUND, 3=ANIMATE, 4=VFX, 5=STORY.
 *   - ED_MAX_ARCHES == 8u, ED_MAX_BONES == 28u, ED_RETIRE_FRAMES == 4u, ED_MAX_UNDO == 128u.
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "ed_anim_abi.h"
#include "ed_ui.h"
#include "ed_console.h"
#include "ed_photo.h"
#include "ed_profiler.h"
#include "ed_codex.h"
#include "ed_feats.h"
#include "ed_settings.h"
#include "ed_tactical_map.h"
#include "ed_gizmo.h"
#include "ed_rig.h"
#include "host_mac.h"
#include "horde_abi.h"
#include "vfx_abi.h"
#include "pbr_textures.h"
#include "shader_pipeline.h"

#ifdef __cplusplus
extern "C" {
#endif

/* -------------------------------------------------------------------------- */
/* 1. Core Constants                                                          */
/* -------------------------------------------------------------------------- */

#define ED_UNDO_ARENA_B       (16u * 1024u * 1024u)
#define ED_UNDO_COALESCE_MS   400u
#define ED_SKIP_RB_ON_PIE     3u
#define ED_CMD_RING_CAP       128u
#define ED_MAX_SHRINES        16u
#define ED_MAX_RELICS         32u
#define ED_MAX_SPAWNERS       64u
#define ED_MAX_GROUPS         128u
#define ED_MAX_MOODS          8u
#define ED_MAX_CAMSEQ_KEYS    64u
#define ED_MAX_AUDIO_BUSES    5u
#define ED_MAX_SFX_PADS       24u
#define ED_PROF_RING          240u
#define ED_CPU_SYS_COUNT      12u
#define ED_GPU_PASS_COUNT     11u
#define ED_EVENT_TAIL_CAP     512u
#define ED_RETIRE_SLOT_RES    8u
#define ED_RETIRE_QUEUE_CAP   32u
#define ED_AUTOSAVE_SEC       60.0
#define ED_WATCH_POLL_MS      200u
#define ED_WATCH_QUIET_MS     120u
#define ED_BACKUP_SLOTS       5u

/* -------------------------------------------------------------------------- */
/* 2. Enums & Bitmasks                                                        */
/* -------------------------------------------------------------------------- */

typedef enum : uint8_t {
    ED_MODE_PLAY = 0u,
    ED_MODE_EDIT = 1u,
    ED_MODE_SIM  = 2u  /* Simulate-in-Editor (SIE / F8 eject) */
} EdMode;

/* Note: ED_WS_COUNT (6u) is a #define in ed_anim_abi.h to keep -Wswitch clean. */
typedef enum : uint8_t {
    ED_WS_WORLD      = 0u, /* Cmd+1 */
    ED_WS_ECS        = 1u, /* Cmd+2 */
    ED_WS_PLAYGROUND = 2u, /* Cmd+3 */
    ED_WS_ANIMATE    = 3u, /* Cmd+4 */
    ED_WS_VFX        = 4u, /* Cmd+5 */
    ED_WS_STORY      = 5u  /* Cmd+6 */
} EdWorkspace;

typedef enum : uint8_t {
    ED_DOM_LEVEL    = 0u,
    ED_DOM_CREATURE = 1u,
    ED_DOM_RIG      = 2u,
    ED_DOM_VFX      = 3u,
    ED_DOM_STORY    = 4u,
    ED_DOM_COUNT    = 5u
} EdDomain;

typedef enum : uint8_t {
    ED_OP_BLOB      = 0u,
    ED_OP_CREATE    = 1u,
    ED_OP_DELETE    = 2u,
    ED_OP_MODIFY    = 3u,
    ED_OP_TERR_TILE = 4u,
    ED_OP_SPLAT     = 5u,
    ED_OP_WEIGHTS   = 6u,
    ED_OP_COMPOUND  = 7u
} EdUndoOp;

/* bow_ed_rebuild_dirty mask */
enum : uint32_t {
    ED_REBUILD_NONE      = 0u,
    ED_REBUILD_BVH       = 1u << 0,
    ED_REBUILD_OBSTACLES = 1u << 1,
    ED_REBUILD_FLOW      = 1u << 2,
    ED_REBUILD_TARGETS   = 1u << 3,
    ED_REBUILD_SDF       = 1u << 4,
    ED_REBUILD_TERRAIN   = 1u << 5,
    ED_REBUILD_ALL       = 0x3Fu
};

/* ECS 7 post-P2 debug overlays (Alt+1..7) */
enum : uint32_t {
    ED_DBG_OV_FLOW      = 1u << 0,
    ED_DBG_OV_SDF       = 1u << 1,
    ED_DBG_OV_BVH4      = 1u << 2,
    ED_DBG_OV_HGRID     = 1u << 3,
    ED_DBG_OV_COLLIDERS = 1u << 4,
    ED_DBG_OV_LOD_TINT  = 1u << 5,
    ED_DBG_OV_OVERDRAW  = 1u << 6
};

typedef enum : uint8_t {
    ED_PERF_OFF  = 0u,
    ED_PERF_PILL = 1u,
    ED_PERF_FULL = 2u
} EdPerfMode;

typedef enum : uint8_t {
    ED_BUS_MASTER = 0u,
    ED_BUS_SFX    = 1u,
    ED_BUS_MUSIC  = 2u,
    ED_BUS_AMB    = 3u,
    ED_BUS_REVERB = 4u
} EdAudioBus;

typedef enum : uint8_t {
    ED_SEL_NONE      = 0u,
    ED_SEL_PROP      = 1u,
    ED_SEL_PLATFORM  = 2u,
    ED_SEL_SHRINE    = 3u,
    ED_SEL_SPAWNER   = 4u,
    ED_SEL_GROUP     = 5u,
    ED_SEL_CPU_ENT   = 6u,
    ED_SEL_GPU_HORDE = 7u,
    ED_SEL_BONE      = 8u
} EdSelKind;

typedef enum : uint8_t {
    ED_FIELD_F32        = 0u,
    ED_FIELD_I32        = 1u,
    ED_FIELD_U32        = 2u,
    ED_FIELD_BOOL       = 3u,
    ED_FIELD_ENUM       = 4u,
    ED_FIELD_BITMASK    = 5u,
    ED_FIELD_QUAT_EULER = 6u,
    ED_FIELD_ENTITY_REF = 7u,
    ED_FIELD_COLOR_RGBA = 8u
} EdFieldKind;

typedef enum : uint8_t {
    ED_STOR_COL    = 0u,
    ED_STOR_SPARSE = 1u,
    ED_STOR_TAG    = 2u,
    ED_STOR_HIER   = 3u,
    ED_STOR_HORDE  = 4u
} EdCompStorage;

typedef enum : uint8_t {
    ED_SHOT_NONE        = 0u,
    ED_SHOT_WORLD       = 1u,
    ED_SHOT_WORLD_BRUSH = 2u,
    ED_SHOT_ECS         = 3u,
    ED_SHOT_PLAYGROUND  = 4u,
    ED_SHOT_ANIM_POSE   = 5u,
    ED_SHOT_ANIM_CURVES = 6u,
    ED_SHOT_ANIM_WEIGHT = 7u,
    ED_SHOT_VFX         = 8u,
    ED_SHOT_STORY       = 9u,
    ED_SHOT_PALETTE     = 10u,
    ED_SHOT_HELP        = 11u,
    ED_SHOT_SHADER_CODE = 12u,
    ED_SHOT_WORLD_GEN   = 13u,
    ED_SHOT_WAVES       = 14u,
    ED_SHOT_PHOTO       = 15u,
    ED_SHOT_TACMAP      = 16u,
    ED_SHOT_SETTINGS    = 17u,
    ED_SHOT_DOCTOR      = 18u,
    ED_SHOT_ATMOS       = 19u,
    ED_SHOT_BOW_TUNER   = 20u,
    ED_SHOT_ANIM_QA     = 21u,
    ED_SHOT_CODEX       = 22u,
    ED_SHOT_BESTIARY    = 23u,
    ED_SHOT_SPLINE      = 24u,
    ED_SHOT_RIG_TPL     = 25u,
    ED_SHOT_ANIM_STAG   = 26u,
    ED_SHOT_KEYBINDS     = 27u,
    ED_SHOT_SHADER_GRAPH = 28u,
    ED_SHOT_FEATS        = 29u,
    ED_SHOT_SFX_LAB      = 30u,
    ED_SHOT_BLENDSPACE   = 31u,
    ED_SHOT_LIGHTS       = 32u,
    ED_SHOT_LORE_ED      = 33u
} EdShotTarget;

/* -------------------------------------------------------------------------- */
/* 3. Fixed-Layout ABI Structs (Blood FFI, Undo, ECS Reflection & Telemetry)  */
/* -------------------------------------------------------------------------- */

typedef struct EdUndoEntry { /* 80 B */
    uint64_t seq, coalesce_key, target_uid, timestamp_ms;
    uint32_t before_off, before_len, after_off, after_len;
    uint8_t  domain, op;
    uint16_t sub_count;
    uint32_t dirty_mask;
    char     label[24];
} EdUndoEntry;

typedef struct BowEdCmd { /* 32 B, SPSC[128] */
    uint32_t op, a, b, c;
    float    x, y, z, w;
} BowEdCmd;

typedef struct BowEdCtrl { /* 16 B */
    uint32_t sys_mask;
    float    time_scale;
    uint32_t dirty_flags;
    uint32_t step_once;
} BowEdCtrl;

typedef struct BowEdEntityInfo { /* 32 B */
    HordeEntityId id;
    HordeEntityId parent;
    HordeSlotLoc  loc;
    uint32_t      tags;
    uint32_t      pad0;
} BowEdEntityInfo;

typedef struct BowEdShrine { /* 32 B */
    float    x, y, z, yaw;
    float    radius, param0;
    uint32_t kind, flags;
} BowEdShrine;

typedef struct EdEntityRef { /* 16 B; domain: 0=CPU, 1=GPU_HORDE */
    uint32_t index, gen, domain, pad0;
} EdEntityRef;

typedef struct EdSysControl { /* 32 B */
    uint32_t enable_mask, step_once_mask, flags, overlay_mask; /* flags: b0=pause, b1=freeze_ai, b2=digest */
    float    time_scale;
    uint32_t debug_view, bvh_depth_max, hgrid_tier_mask;
} EdSysControl;

typedef struct EdEntityStats { /* 48 B — zero 3-lane arrays */
    uint32_t alive, high_water, max_cap, retired;
    uint32_t ready_free, min_free, quar_total;
    uint32_t quar_e0, quar_e1, quar_e2; /* epochs f, f-1, f-2 */
    uint32_t hier_nodes, attach_active;
} EdEntityStats;

typedef struct EdEventLogItem { /* 32 B */
    uint32_t tick, kind, a, b;
    float    x, y, z, val;
} EdEventLogItem;

typedef struct EdFieldDesc {
    const char *name;
    uint16_t    offset, size;
    uint8_t     kind, flags; /* EdFieldKind */
    uint16_t    enum_id;
    float       min_v, max_v;
} EdFieldDesc;

typedef struct EdCompDesc {
    const char        *name;
    const EdFieldDesc *fields;
    uint16_t           comp_id, byte_size, field_count;
    uint8_t            storage, pad0; /* EdCompStorage */
} EdCompDesc;

typedef struct EdProfilerSnap {
    float    frame_ms[ED_PROF_RING];
    float    gpu_ms[ED_PROF_RING];
    uint32_t ring_head;
    float    cpu_sys_ms[ED_CPU_SYS_COUNT];
    float    gpu_pass_ms[ED_GPU_PASS_COUNT];
    float    gpu_wall_ms;
    float    cpu_wall_ms;
    float    vfx_budget_q;
    float    horde_lod_bias;
    uint64_t vram_used_bytes;
    uint64_t vram_budget_bytes;
    uint64_t slc_hot_bytes;    /* vs 24 MiB M1 Pro SLC */
    uint32_t delta_count, arrow_count, blast_count, vortex_count;
    uint32_t hit_count, death_count, dying_vis, attach_count;
    EdEntityStats ent_stats;
} EdProfilerSnap;

ED_SA(sizeof(EdUndoEntry)     == 80, "EdUndoEntry");
ED_SA(sizeof(BowEdCmd)        == 32, "BowEdCmd");
ED_SA(sizeof(BowEdCtrl)       == 16, "BowEdCtrl");
ED_SA(sizeof(BowEdEntityInfo) == 32, "BowEdEntityInfo");
ED_SA(sizeof(BowEdShrine)       == 32, "BowEdShrine");
ED_SA(sizeof(EdEntityRef)     == 16, "EdEntityRef");
ED_SA(sizeof(EdSysControl)    == 32, "EdSysControl");
ED_SA(sizeof(EdEntityStats)   == 48, "EdEntityStats");
ED_SA(sizeof(EdEventLogItem)  == 32, "EdEventLogItem");

/* -------------------------------------------------------------------------- */
/* 4. Canonical Document, Selection & CamSeq Types                            */
/* -------------------------------------------------------------------------- */

typedef struct EdSelection {
    EdSelKind   kind;
    uint8_t     pad0, pad1, pad2;
    uint32_t    index;
    uint64_t    uid;
    EdEntityRef ent;
} EdSelection;

typedef struct EdSpawner {
    uint64_t uid;
    float    pos_r[4];   /* xyz, w = spawn radius (m) */
    uint32_t arch_mask;  /* bits 0..ED_MAX_ARCHES-1 */
    uint32_t count;
    float    interval_s;
    uint32_t flags;
} EdSpawner;

typedef struct EdGroup {
    uint64_t uid;
    uint64_t parent_uid; /* 0 = root; max depth 7 */
    char     name[32];
    uint8_t  depth, collapsed, hidden, locked;
    uint32_t pad0;
} EdGroup;

typedef struct EdCamSeqKey {
    float    time_s;
    float    fov_deg;
    float    roll_deg;
    uint32_t ease;       /* EdEase */
    float    pos[4];     /* xyz, w = 1 */
    float    rot_q[4];   /* xyzw unit quat */
} EdCamSeqKey;

typedef struct EdCamSeq {
    char        name[32];
    EdCamSeqKey keys[ED_MAX_CAMSEQ_KEYS];
    uint32_t    key_count;
    float       duration_s;
    float       playhead_s;
    float       fps;     /* default 60 */
    bool        playing;
    bool        loop;
    uint8_t     pad0, pad1;
} EdCamSeq;

typedef struct EdDocument {
    uint32_t         base_seed;
    uint32_t         prop_count;
    uint32_t         platform_count;
    uint32_t         shrine_count;
    uint32_t         spawner_count;
    uint32_t         group_count;
    uint32_t         scatter_count;
    uint32_t         mood_count;
    uint32_t         active_mood;
    uint32_t         vfx_count;
    BowProp          props[ED_MAX_PROPS];
    uint64_t         prop_uids[ED_MAX_PROPS];
    uint64_t         prop_groups[ED_MAX_PROPS];
    BowPlatform      platforms[BOW_MAX_PLATFORMS];
    uint64_t         platform_uids[BOW_MAX_PLATFORMS];
    BowEdShrine        shrines[ED_MAX_SHRINES];
    uint64_t         shrine_uids[ED_MAX_SHRINES];
    EdSpawner        spawners[ED_MAX_SPAWNERS];
    EdGroup          groups[ED_MAX_GROUPS];
    EdScatterInstGpu scatter[ED_MAX_SCATTER];
    float           *terrain_delta; /* [ED_TERR_DIM * ED_TERR_DIM] (nullable = flat 0) */
    uint8_t         *splat_rgba;    /* [ED_SPLAT_DIM * ED_SPLAT_DIM * ED_SPLAT_LAYERS * 4] */
    HordeArchSpec    arch_specs[ED_MAX_ARCHES];
    HordeArchVisual  arch_visuals[ED_MAX_ARCHES];
    uint32_t         arch_present_mask;
    uint32_t         pad0;
    VfxEffectDesc    vfx_catalog[VFX_MAX_EFFECTS];
    BowEdMood          moods[ED_MAX_MOODS];
    char             mood_names[ED_MAX_MOODS][24];
    EdCamSeq         camseq;
    uint64_t         next_uid;
} EdDocument;

/* -------------------------------------------------------------------------- */
/* 5. Self-Contained Optional Hooks & EdHostBridge (Pure-C ABI-Stable)        */
/* -------------------------------------------------------------------------- */

/* Optional Story/Campaign hooks (no game_abi.h dependency; all fns nullable). */
typedef struct EdStoryHooks {
    void *user;
    uint32_t (*get_act)(void *user, uint32_t *out_chapter, uint32_t *out_act_count);
    void     (*set_act)(void *user, uint32_t act, uint32_t chapter);
    uint32_t (*get_shrine_mask)(void *user);
    void     (*set_shrine_lit)(void *user, uint32_t idx, bool lit);
    uint32_t (*get_relic_mask)(void *user, uint32_t *out_total);
    void     (*set_relic_found)(void *user, uint32_t idx, bool found);
    void     (*trigger_cheat)(void *user, uint32_t cheat_id, float val);
    void     (*get_director)(void *user, uint32_t *out_phase, float *out_intensity,
                             float *out_time_s, uint32_t *out_wave);
    void     (*set_director_intensity)(void *user, float intensity);
    const char *(*get_lore_text)(void *user, uint32_t entry_id, const char **out_title);
    void     (*preview_lore)(void *user, uint32_t entry_id);
    void     (*teleport_player)(void *user, const float pos[4], float yaw_rad);
} EdStoryHooks;

/* Optional Audio hooks (no audio_abi.h dependency; all fns nullable). */
typedef struct EdAudioHooks {
    void *user;
    float (*get_bus_gain)(void *user, EdAudioBus bus);
    void  (*set_bus_gain)(void *user, EdAudioBus bus, float gain01);
    bool  (*get_bus_mute)(void *user, EdAudioBus bus);
    void  (*set_bus_mute)(void *user, EdAudioBus bus, bool mute);
    void  (*get_bus_meters)(void *user, EdAudioBus bus, float *out_peak_l, float *out_peak_r);
    void  (*play_sfx)(void *user, uint32_t sfx_id, float gain, float pitch);
    void  (*stop_all)(void *user);
    const char *(*sfx_name)(void *user, uint32_t sfx_id);
    uint32_t (*active_voices)(void *user);
} EdAudioHooks;

/* Supplied by host_mac.m so all ed_* modules compile cleanly without editing host_mac.m. */
typedef struct EdHostBridge {
    void                 *user;
    const char           *root_dir;       /* bow/ directory */
    const char           *assets_dir;     /* bow/assets */
    const char           *build_dir;      /* bow/build */
    const char           *creatures_path; /* active creatures.bcr path */
    uint64_t              world_handle;   /* active bow_v3 handle (edit or pie) */
    uint64_t              frame_idx;
    const BowFrame       *frame;
    const BowStats       *stats;
    const EdProfilerSnap *profiler;
    ShaderPipeline       *shaders;        /* nullable */
    EdStoryHooks          story;
    EdAudioHooks          audio;

    /* Cursor, clipboard & camera/mode callbacks (all nullable) */
    void (*set_cursor_locked)(void *user, bool locked);
    void (*set_cursor_hint)(void *user, EdCursorHint hint);
    void (*set_debug_view)(void *user, uint32_t view_idx);
    void (*apply_mood)(void *user, const BowEdMood *mood);
    void (*set_orrery_preview)(void *user, uint32_t tier, float hit_age_s, bool erupt);
    void (*spawn_vfx_hero)(void *user, uint32_t fx_id, const float pos[4],
                           const float dir[4], float scale);
    void (*upload_vfx_catalog)(void *user, const VfxEffectDesc *descs, uint32_t count);

    /* Terrain & world GPU sync (3-frame staggered stroke-end) */
    void (*mark_terrain_dirty)(void *user, uint32_t tx0, uint32_t tz0,
                               uint32_t tx1, uint32_t tz1, bool stroke_ended);
    void (*upload_splat)(void *user, const uint8_t *rgba, uint32_t dim, uint32_t layers);
    void (*upload_scatter)(void *user, const EdScatterInstGpu *insts, uint32_t count);
    void (*upload_props)(void *user, const BowProp *props, uint32_t count);
    void (*upload_platforms)(void *user, const BowPlatform *plats, uint32_t count);
    void (*set_level_spawn)(void *user, const char *level_file,
                            float x, float y, float z, float yaw_rad, float pitch_rad);
    void (*spawn_ruin)(void *user, const char *name, float x, float y, float z, float yaw, float scale);
    bool (*sample_depth_cpu)(void *user, float u, float v, float *out_d_buf);

    /* Horde, Playground & 4-frame-safe BCR1 live hot-reload */
    void (*push_horde_delta)(void *user, const HordeDeltaCmd *cmd);
    void (*upload_arch_specs)(void *user, const HordeArchSpec *specs,
                              const HordeArchVisual *vis, uint32_t count);
    bool (*horde_hot_patch_bat)(void *user, uint32_t arch, uint32_t clip_idx,
                                const uint16_t *f16_mats, uint32_t mat_count);
    bool (*horde_hot_swap_pack)(void *user, const void *bcr_bytes, size_t bcr_len,
                                uint32_t dirty_arch_mask, bool rebake_impostors);
    void (*set_lab_active)(void *user, bool active, bool studio_mode,
                           const HordeLightEnv *env, const EdLabStageGpu *stage);
    void (*fire_test_arrow)(void *user, uint32_t arrow_kind, const float orig[4],
                            const float dir[4], bool aim_weakpoint);

    /* PIE dual-world lifecycle */
    uint64_t (*pie_create_world)(void *user, uint32_t seed);
    void     (*pie_destroy_world)(void *user, uint64_t handle);
    void     (*pie_reset_gpu_pools)(void *user); /* CLEAR_ALL + VFX_HDR_RESET + CAM_FLICK */

    /* Optional shader reload & GPU drain */
    void (*drain_gpu)(void *user);
    void (*request_quit)(void *user);

    /* Optional live world snapshot for Tactical Map & Settings (nullable) */
    const BowPlatform    *tmap_platforms;
    uint32_t              tmap_platform_count;
    const BowShrine      *tmap_shrines;
    uint32_t              tmap_shrine_count;
    const BowRelic       *tmap_relics;
    uint32_t              tmap_relic_count;
    const int8_t         *tmap_flow_rg8;
    uint32_t              tmap_flow_dim;
    uint32_t              tmap_ally_alive;
    bool                  tmap_can_teleport; /* Sandbox or God Mode */
    bool                  headless;          /* --shot / --bench (never overwrite settings.json) */
    bool                  in_game_menu;      /* true on Title/Pause/Victory/Defeat (blocks O/M/J) */
    uint8_t               tmap_pad1;
    const char           *gpu_name;          /* nullable; shown in Settings -> Graphics */

    /* Optional live snapshot for Lore Codex & Bestiary (nullable) */
    const BowHudState    *codex_hud;
    const HordeArchSpec  *codex_arch_specs;
    uint32_t              codex_arch_spec_count;
    bool                  codex_is_sandbox;
    bool                  codex_strict_story;
    uint8_t               codex_pad0, codex_pad1;
} EdHostBridge;

/* Per-frame context passed to every workspace's draw / handle_key. */
typedef struct EdWsCtx {
    EdHostBridge       *host;
    EdDocument         *doc;
    EdSelection        *sel;
    EdCam              *cam;
    EdGizmoState       *gizmo;
    const EdGizmoFrame *gframe;
    const EdInput      *in;
    EdRect              vp_pt;     /* unobstructed center rect */
    EdRect              left_pt;
    EdRect              right_pt;
    EdRect              bottom_pt;
    EdDockState        *dock;
    float               dt;
    double              now_s;
    EdMode              mode;
    bool                allow_vp_hit;  /* true when neither modal nor UI owns mouse */
    bool                allow_kbd;     /* true when no text input / modal owns keys */
    bool                game_view;     /* G: hide editor overlays/docks */
    uint8_t             pad0;
} EdWsCtx;

/* -------------------------------------------------------------------------- */
/* 6. Editor Core, Undo/Redo, Persistence & PIE API                           */
/* -------------------------------------------------------------------------- */

bool           ed_core_init(EdHostBridge *host);
void           ed_core_shutdown(void);
void           ed_core_set_mode(EdMode mode);
EdMode         ed_core_get_mode(void);
void           ed_core_set_workspace(EdWorkspace ws);
EdWorkspace    ed_core_get_workspace(void);
const char    *ed_core_workspace_name(EdWorkspace ws);

/* Main per-frame tick (runs UI, active workspace, gizmos, camera, firewall). */
void           ed_core_tick(EdHostBridge *host, const EdInput *in,
                            float w_pt, float h_pt, float dpr,
                            uint32_t draw_w, uint32_t draw_h,
                            uint32_t render_w, uint32_t render_h,
                            float dt, double now_s);

/* 4-tier input firewall: zeroes BowInput in EDIT (or when captured). */
void           ed_core_filter_game_input(BowInput *io_game_in);
EdInputCapture ed_core_get_capture(void);
EdAudit        ed_core_get_audit(void);
EdDocument    *ed_core_get_doc(void);
EdCam         *ed_core_get_cam(void);
EdSelection   *ed_core_get_selection(void);
bool           ed_core_should_hide_viewmodel(void);
bool           ed_core_should_lock_cursor(void);
bool           ed_core_consume_skip_rb(void); /* true while F-2 readback must be dropped */

/* Headless --editor-shot & ed_audit gate */
EdShotTarget   ed_core_parse_shot_target(const char *name);
void           ed_core_apply_shot_target(EdShotTarget target);
void           ed_core_format_audit_line(const EdAudit *a, const char *ws_name,
                                         float mean_luma, float dark_lt10_pct,
                                         char *buf, size_t cap);
bool           ed_core_audit_passed(const EdAudit *a, float mean_luma, float dark_lt10_pct);

/* Cmd+K palette & single-source shortcut table */
bool                  ed_core_register_cmd(const EdCmdItem *item);
void                  ed_core_open_palette(bool open);
void                  ed_core_open_shortcuts(bool open);
const EdShortcutDesc *ed_core_shortcuts_table(uint32_t *out_count);
bool                  ed_core_validate_shortcuts(void); /* asserts no dup (ctx, mods, key) */

/* Drop-down Developer Console (` toggles in Play & Edit, ED_LAYER_OVERLAY) */
EdConsole            *ed_core_console(void);
void                  ed_core_toggle_console(bool toggle_tall);
void                  ed_core_log(EdConLevel lvl, EdConCategory cat, const char *fmt, ...)
                      __attribute__((format(printf, 3, 4)));

/* Deep GPU/CPU Profiler, 24 MiB SLC Estimator & .gputrace (singleton, matches ed_core_console) */
EdProfiler           *ed_core_profiler(void);

/* In-game Photo Mode (O in Play mode, or Cmd+K) */
EdPhotoState         *ed_core_photo(void);
void                  ed_core_toggle_photo(void);

/* Interactive 2D Tactical Map (M in Play mode, World -> Map tab, or Cmd+K) */
EdTacticalMap        *ed_core_tactical_map(void);
void                  ed_core_toggle_tactical_map(void);
void                  ed_core_open_tactical_map(bool open);
bool                  ed_core_is_tactical_map_open(void);
void                  ed_core_fill_tmap_scene(EdTMapScene *out);

/* Persistent Settings Modal (Cmd+, / Cmd+K / Pause menu) */
struct EdKeybindsState;
EdSettingsState              *ed_core_settings(void);
const struct EdKeybindsState *ed_core_keybinds(void);
void                          ed_core_toggle_settings(void);
void                          ed_core_open_settings(bool open);
bool                          ed_core_is_settings_open(void);

/* Signed .app bundle write-safety & user-dir overlay (~/Library/Application Support/bow) */
bool        ed_core_in_app_bundle(void);
const char *ed_core_user_write_dir(void);
void        ed_core_resolve_write_path(const char *rel_or_dev, char *out, size_t cap);
void        ed_core_resolve_read_path(const char *rel_or_dev, char *out, size_t cap);

/* In-game Lore Codex, Quiver/Combo Compendium & Bestiary (J in Play mode, or Cmd+K) */
EdCodex              *ed_core_codex(void);
void                  ed_core_toggle_codex(void);
void                  ed_core_open_codex(bool open, EdCodexTab tab);
bool                  ed_core_is_codex_open(void);
void                  ed_core_fill_codex_snapshot(EdCodexSnapshot *out);

/* 12 SUNSTRING Feats (Achievements) & Lifetime Run-Stats Ledger (Cmd+K) */
EdFeats              *ed_core_feats(void);
void                  ed_core_toggle_feats(void);
void                  ed_core_open_feats(bool open);
bool                  ed_core_is_feats_open(void);

struct EdReplay;
struct EdMatStudio;
struct EdAtmosState;

/* Undo / Redo (128-step ring + 16 MiB circular arena, persistent uint64_t uid) */
typedef void (*EdUndoApplyFn)(void *user, const EdUndoEntry *e,
                              const void *payload, uint32_t len, bool is_redo);
bool        ed_undo_init(void);
void        ed_undo_shutdown(void);
void        ed_undo_clear(void);
void        ed_undo_register_domain(EdDomain dom, EdUndoApplyFn fn, void *user);
void        ed_tx_begin(EdDomain dom, const char *label, uint64_t coalesce_key);
void        ed_tx_push_sub(EdUndoOp op, uint64_t target_uid, uint32_t dirty_mask,
                           const void *before, uint32_t before_len,
                           const void *after, uint32_t after_len);
bool        ed_tx_commit(void); /* drops no-op, clears redo tail */
void        ed_tx_cancel(void);
bool        ed_tx_in_progress(void);
bool        ed_undo_push(EdDomain dom, EdUndoOp op, const char *label,
                         uint64_t target_uid, uint64_t coalesce_key, uint32_t dirty_mask,
                         const void *before, uint32_t before_len,
                         const void *after, uint32_t after_len);
bool        ed_undo_step(EdDomain *out_dom);
bool        ed_redo_step(EdDomain *out_dom);
bool        ed_undo_can_undo(void);
bool        ed_undo_can_redo(void);
const char *ed_undo_peek_label(void);
const char *ed_redo_peek_label(void);
void        ed_undo_mark_saved(EdDomain dom);
bool        ed_undo_is_dirty(EdDomain dom);
uint32_t    ed_undo_dirty_mask(void);
uint64_t    ed_uid_alloc(EdDocument *doc);

/* APFS-safe atomic persistence & 200 ms stat/FNV-1a watcher */
bool     ed_persist_write_atomic(const char *path, const void *data, size_t len,
                                 bool full_fsync, const char *backup_dir_or_null,
                                 char *err, size_t err_cap);
bool     ed_persist_read_file(const char *path, uint8_t **out_data, size_t *out_len);
uint64_t ed_persist_fnv1a64(const void *data, size_t len);
uint32_t ed_persist_crc32(const void *data, size_t len);
bool     ed_persist_save_domain(EdHostBridge *host, EdDocument *doc, EdDomain dom, bool full_fsync);
bool     ed_persist_save_all(EdHostBridge *host, EdDocument *doc, bool full_fsync);
bool     ed_persist_load_all(EdHostBridge *host, EdDocument *doc);
bool     ed_persist_autosave(EdHostBridge *host, const EdDocument *doc);
uint32_t ed_persist_poll_watch(EdHostBridge *host, EdDocument *doc, double now_s);

/* PIE isolation (dual WorldV3 handles, skip_rb = 3) */
bool ed_pie_enter(EdHostBridge *host, bool from_editor_cam);
void ed_pie_exit(EdHostBridge *host);
bool ed_pie_is_active(void);
void ed_pie_set_keep_changes(bool keep);
bool ed_pie_get_keep_changes(void);

/* -------------------------------------------------------------------------- */
/* 7. All 6 Workspace Entry Points (ED1..ED8 Disjoint Modules)                */
/* -------------------------------------------------------------------------- */

/* Cmd+1: World (Outliner, Props/Platforms/Shrines, Sculpt/Paint/Scatter) */
void ed_ws_world_init(EdHostBridge *host);
void ed_ws_world_shutdown(void);
void ed_ws_world_enter(EdWsCtx *ctx);
void ed_ws_world_leave(EdWsCtx *ctx);
void ed_ws_world_draw(EdWsCtx *ctx);
bool ed_ws_world_handle_key(EdWsCtx *ctx, uint16_t key, uint32_t mods);
bool ed_ws_world_save(EdHostBridge *host, const EdDocument *doc, bool full_fsync);
bool ed_ws_world_load(EdHostBridge *host, EdDocument *doc);
bool ed_ws_world_load_file(EdHostBridge *host, EdDocument *doc, const char *filename);
bool ed_ws_world_load_level_path(const char *path);
void ed_ws_world_get_brush_gpu(EdTerrainBrushGpu *out);
void ed_ws_world_set_brush_active(bool active);
void ed_ws_world_set_left_tab(int tab); /* 0=Outliner, 1=Prefabs, 2=Assets, 3=Map */
void ed_ws_world_open_gen(void);
void ed_ws_world_open_doctor(void);
void ed_ws_world_open_spline(void);
void ed_ws_world_apply_spline_preset(int preset);
void ed_ws_world_open_lights(void);

/* Cmd+2: ECS Inspector, 131k GPU Horde Pick, Systems & Profiler */
void ed_ws_ecs_init(EdHostBridge *host);
void ed_ws_ecs_shutdown(void);
void ed_ws_ecs_enter(EdWsCtx *ctx);
void ed_ws_ecs_leave(EdWsCtx *ctx);
void ed_ws_ecs_draw(EdWsCtx *ctx);
bool ed_ws_ecs_handle_key(EdWsCtx *ctx, uint16_t key, uint32_t mods);
bool ed_ws_ecs_get_inspect_req(EdHordeInspectReq *out_req);
void ed_ws_ecs_push_inspect_out(const EdHordeInspectOut *out);
void ed_ws_ecs_push_event(const EdEventLogItem *ev);
uint32_t ed_ws_ecs_get_overlay_mask(void);
void ed_ws_ecs_get_sys_control(EdSysControl *out);
void ed_ws_ecs_open_profiler(void);
void ed_ws_ecs_open_ai_fsm(void);
void ed_ws_ecs_open_replay(void);
struct EdReplay *ed_ws_ecs_get_replay(void);

/* Cmd+3: Creature Playground (8-arch roster, Studio disc, Jump In & Shoot) */
void ed_ws_lab_init(EdHostBridge *host);
void ed_ws_lab_shutdown(void);
void ed_ws_lab_enter(EdWsCtx *ctx);
void ed_ws_lab_leave(EdWsCtx *ctx);
void ed_ws_lab_draw(EdWsCtx *ctx);
bool ed_ws_lab_handle_key(EdWsCtx *ctx, uint16_t key, uint32_t mods);
bool ed_ws_lab_save(EdHostBridge *host, const EdDocument *doc, bool full_fsync);
bool ed_ws_lab_load(EdHostBridge *host, EdDocument *doc);
bool ed_ws_lab_is_studio(void);
bool ed_ws_lab_is_jump_in(void);
uint32_t ed_ws_lab_selected_arch(void);
void ed_ws_lab_select_arch(uint32_t arch);
void ed_ws_lab_open_bow_tuner(void);

/* Cmd+4: Animate & Rigging Studio (Pose/Bind/Weight, Timeline/Dope/Curves) */
void ed_ws_anim_init(EdHostBridge *host);
void ed_ws_anim_shutdown(void);
void ed_ws_anim_enter(EdWsCtx *ctx);
void ed_ws_anim_leave(EdWsCtx *ctx);
void ed_ws_anim_draw(EdWsCtx *ctx);
bool ed_ws_anim_handle_key(EdWsCtx *ctx, uint16_t key, uint32_t mods);
bool ed_ws_anim_save(EdHostBridge *host, bool full_fsync);
bool ed_ws_anim_bake_bcr(EdHostBridge *host, bool full_fsync, EdBcrBakeStats *out_stats);
bool ed_ws_anim_open_arch(EdHostBridge *host, uint32_t arch);
void ed_ws_anim_set_lens(EdRigLens lens);
void ed_ws_anim_set_curves_open(bool open);
bool ed_ws_anim_get_overlay_desc(EdAnimOverlayDesc *out);
EdRig *ed_ws_anim_active_rig(void);
void ed_ws_anim_open_tools(int sub_tab); /* 0=Poses, 1=Reduce, 2=Retarget, 3=Events */
void ed_ws_anim_open_graph(void);
void ed_ws_anim_open_blendspace(void);
void ed_ws_anim_open_doctor(void);
void ed_ws_anim_open_rig_tpl(void);

/* Cmd+5: VFX, Orrery, Moods & ShaderForge */
void ed_ws_vfx_init(EdHostBridge *host);
void ed_ws_vfx_shutdown(void);
void ed_ws_vfx_enter(EdWsCtx *ctx);
void ed_ws_vfx_leave(EdWsCtx *ctx);
void ed_ws_vfx_draw(EdWsCtx *ctx);
bool ed_ws_vfx_handle_key(EdWsCtx *ctx, uint16_t key, uint32_t mods);
bool ed_ws_vfx_save(EdHostBridge *host, const EdDocument *doc, bool full_fsync);
bool ed_ws_vfx_load(EdHostBridge *host, EdDocument *doc);
void ed_ws_vfx_get_mood(const EdDocument *doc, BowEdMood *out);
uint32_t ed_ws_vfx_get_debug_view(void);
void ed_ws_vfx_open_materials(void);
bool ed_ws_vfx_is_materials_open(void);
struct EdMatStudio *ed_ws_vfx_get_mat_studio(void);
void ed_ws_vfx_open_code(void);
void ed_ws_vfx_open_graph(void);
void ed_ws_vfx_open_atmos(void);
struct EdAtmosState *ed_ws_vfx_get_atmos(void);
bool ed_ws_vfx_wants_text(void);

/* Cmd+6: Story, Shrines/Relics, Audio Mixer/Soundboard & CamSeq */
void ed_ws_story_init(EdHostBridge *host);
void ed_ws_story_shutdown(void);
void ed_ws_story_enter(EdWsCtx *ctx);
void ed_ws_story_leave(EdWsCtx *ctx);
void ed_ws_story_draw(EdWsCtx *ctx);
bool ed_ws_story_handle_key(EdWsCtx *ctx, uint16_t key, uint32_t mods);
bool ed_ws_story_save(EdHostBridge *host, const EdDocument *doc, bool full_fsync);
bool ed_ws_story_load(EdHostBridge *host, EdDocument *doc);
void ed_ws_story_open_graph(void);
void ed_ws_story_open_waves(void);
void ed_ws_story_open_sfx_lab(void);
void ed_ws_story_open_lore_editor(void);
bool ed_ws_story_wants_text(void);

/* -------------------------------------------------------------------------- */
/* 8. ed_camseq_* — Centripetal Catmull-Rom + SQUAD Camera & HEVC MP4 Export  */
/* -------------------------------------------------------------------------- */

void ed_camseq_init(EdCamSeq *seq);
void ed_camseq_clear(EdCamSeq *seq);
int  ed_camseq_add_key(EdCamSeq *seq, const EdCamSeqKey *k);
bool ed_camseq_remove_key(EdCamSeq *seq, uint32_t idx);
bool ed_camseq_eval(const EdCamSeq *seq, float t_s, EdCamSeqKey *out);
bool ed_camseq_load(const char *json_path, EdCamSeq *out);
bool ed_camseq_save(const char *json_path, const EdCamSeq *seq, bool full_fsync);
void ed_camseq_draw_timeline(EdCamSeq *seq, EdRect r, EdCam *cam);
bool ed_camseq_record_begin(const char *mp4_path, uint32_t w_px, uint32_t h_px, float fps);
bool ed_camseq_record_frame_bgra(const void *bgra_bytes, size_t bytes_per_row, uint64_t frame_idx);
bool ed_camseq_record_end(void);
bool ed_camseq_is_recording(void);

/* -------------------------------------------------------------------------- */
/* 9. 18-Function `bow_ed_*` Blood FFI C ABI (main thread only, 1/0 or count) */
/* -------------------------------------------------------------------------- */

uint32_t bow_ed_set_ctrl(uint64_t h, uint32_t sys_mask, float time_scale, uint32_t step_once);
uint32_t bow_ed_get_ctrl(uint64_t h, BowEdCtrl *out);
uint32_t bow_ed_entity_list(uint64_t h, uint32_t start_slot, BowEdEntityInfo *out, uint32_t max_n);
/* Blood @export passes structs by pointer; pack 8 B HordeEntityId into uint64_t. */
uint32_t bow_ed_entity_spawn_u64(uint64_t h, uint32_t arch, uint32_t tier, uint64_t parent_bits,
                                 const HordeTrs32 *trs, HordeEntityId *out_id);
uint32_t bow_ed_entity_despawn_u64(uint64_t h, uint64_t id_bits);
uint32_t bow_ed_entity_get_trs_u64(uint64_t h, uint64_t id_bits,
                                   HordeTrs32 *out_local, HordeTrs32 *out_world);
uint32_t bow_ed_entity_set_trs_u64(uint64_t h, uint64_t id_bits,
                                   const HordeTrs32 *local, uint64_t parent_bits);
uint32_t bow_ed_entity_tags_u64(uint64_t h, uint64_t id_bits,
                                uint32_t set_mask, uint32_t clr_mask, uint32_t *out_mask);
static inline uint64_t bow_ed_pack_eid(HordeEntityId id) {
    return (uint64_t)id.index | ((uint64_t)id.gen << 32);
}
static inline uint32_t bow_ed_entity_spawn(uint64_t h, uint32_t arch, uint32_t tier, HordeEntityId parent,
                                           const HordeTrs32 *trs, HordeEntityId *out_id) {
    return bow_ed_entity_spawn_u64(h, arch, tier, bow_ed_pack_eid(parent), trs, out_id);
}
static inline uint32_t bow_ed_entity_despawn(uint64_t h, HordeEntityId id) {
    return bow_ed_entity_despawn_u64(h, bow_ed_pack_eid(id));
}
static inline uint32_t bow_ed_entity_get_trs(uint64_t h, HordeEntityId id,
                                             HordeTrs32 *out_local, HordeTrs32 *out_world) {
    return bow_ed_entity_get_trs_u64(h, bow_ed_pack_eid(id), out_local, out_world);
}
static inline uint32_t bow_ed_entity_set_trs(uint64_t h, HordeEntityId id,
                                             const HordeTrs32 *local, HordeEntityId parent) {
    return bow_ed_entity_set_trs_u64(h, bow_ed_pack_eid(id), local, bow_ed_pack_eid(parent));
}
static inline uint32_t bow_ed_entity_tags(uint64_t h, HordeEntityId id,
                                          uint32_t set_mask, uint32_t clr_mask, uint32_t *out_mask) {
    return bow_ed_entity_tags_u64(h, bow_ed_pack_eid(id), set_mask, clr_mask, out_mask);
}
uint32_t bow_ed_props_replace(uint64_t h, const BowProp *items, uint32_t count);
uint32_t bow_ed_prop_set(uint64_t h, uint32_t idx, const BowProp *item); /* NULL = swap-remove */
uint32_t bow_ed_platforms_replace(uint64_t h, const BowPlatform *items, uint32_t count);
uint32_t bow_ed_platform_set(uint64_t h, uint32_t idx, const BowPlatform *item);
uint32_t bow_ed_shrines_replace(uint64_t h, const BowEdShrine *items, uint32_t count);
uint32_t bow_ed_shrine_set(uint64_t h, uint32_t idx, const BowEdShrine *item);
uint32_t bow_ed_terrain_patch(uint64_t h, uint32_t tx, uint32_t tz, const float *delta_256);
float    bow_ed_terrain_sample(uint64_t h, float x, float z);
uint32_t bow_ed_vfx_set_desc(uint64_t h, uint32_t fx_id, const VfxEffectDesc *desc, uint32_t count);
uint32_t bow_ed_rebuild_dirty(uint64_t h, uint32_t rebuild_mask);

/* -------------------------------------------------------------------------- */
/* 10. 4-Frame GPU Retirement & P8 Metal Hook (ObjC ARC only)                 */
/* -------------------------------------------------------------------------- */

#ifdef __OBJC__
typedef struct EdRetireSlot {
    uint64_t        retire_at_frame;
    id<MTLResource> res[ED_RETIRE_SLOT_RES];
    uint32_t        count;
} EdRetireSlot;

typedef struct EdRetireQueue {
    EdRetireSlot slots[ED_RETIRE_QUEUE_CAP];
    uint32_t     head;
    uint32_t     count;
} EdRetireQueue;

typedef struct EdMetalCtx {
    id<MTLDevice>       device;
    id<MTLLibrary>      ui_lib;
    id<MTLLibrary>      gizmo_lib;
    id<MTLLibrary>      anim_lib;
    id<MTLTexture>      depth_tex;         /* resolved 3D _depthTex (render_w x render_h) */
    id<MTLTexture>      scratch_depth_tex; /* memoryless Depth32Float (draw_w x draw_h) */
    const CreaturePack *creature_pack;     /* nullable */
    id<MTLLibrary>      mat_lib;           /* nullable; falls back to ui_lib */
    const PbrTexBank   *pbr_bank;          /* nullable; fallback for ed_core_encode_previews */
} EdMetalCtx;

bool ed_retire_push(EdRetireQueue *q, uint64_t cur_frame,
                    id<MTLResource> const *res, uint32_t count);
void ed_retire_drain(EdRetireQueue *q, uint64_t cur_frame);
void ed_retire_flush_all(EdRetireQueue *q);

bool ed_core_init_metal(const EdMetalCtx *mctx, float dpr);
void ed_core_rebuild_atlas(float dpr); /* call only after 3-frame semaphore drain */
/* Encodes P8 slices 1..G+4 (ghosts, lines/arcs, X-ray bones, gizmos, ed_ui). */
/* Encodes offscreen editor previews (e.g. 384^2 Material Studio shader-ball)
 * prior to P8. Safe no-op when the Materials tab is not visible. */
bool ed_core_encode_previews(const EdMetalCtx *mctx, id<MTLCommandBuffer> cb,
                             const PbrTexBank *pbr_bank);
void ed_core_encode_p8(id<MTLRenderCommandEncoder> enc, const EdMetalCtx *mctx,
                       uint32_t ring_slot, uint32_t draw_w, uint32_t draw_h);
void ed_core_shutdown_metal(void);

/* Material Studio Metal hooks (owned by ed_ws_vfx.m, driven by ed_core.m). */
bool ed_ws_vfx_init_metal(id<MTLDevice> dev, id<MTLLibrary> lib);
void ed_ws_vfx_shutdown_metal(void);
bool ed_ws_vfx_encode_preview(id<MTLCommandBuffer> cb, const PbrTexBank *pbr_bank, float dt);
#endif

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* BOW_ED_CORE_H */