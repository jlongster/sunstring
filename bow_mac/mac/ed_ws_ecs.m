/*
 * bow Wave 8 — Live ECS Workspace (Cmd+2)
 *
 * Implements:
 *   - Virtualized 2-domain Entity Outliner:
 *       * Search box with compact DSL:
 *           tier:T0..T3 | +tag | -tag | arch:<name|0..7> | #index[:gen] | r<dist
 *       * Tier chips (All/T0..T3), Tag filter, Archetype filter
 *       * Collapsible CPU ChildOf hierarchy tree (depth <= HORDE_MAX_DEPTH)
 *         with AttachedTo badges and index:gen handles
 *       * Spawn / Clone / Despawn / Reparent via bow_ed_entity_* FFI
 *       * GPU Horde virtual folder (131k cap): Watched/Pinned (4), 8 archetype
 *         sub-groups with live counts, and paged 64-slot browser + direct jump
 *   - 3D GPU Ray-Pick (EdHordeInspectReq / EdHordeInspectOut, F-2 readback)
 *     + 3D transform gizmo for both CPU entities and live GPU Horde creatures
 *   - Component Inspector:
 *       * Static EdCompDesc reflection table (Trs32, TagPlane, Sparse<T>,
 *         HierarchyNode, Attachment, HordeSnap64)
 *       * CPU: Trs32 (local/world, Euler<->quat), 1-click TagPlane chips,
 *         Sparse<T> descriptors & AttachedTo summary
 *       * GPU Horde: live pos/vel/hp/state/arch/lod/scale/part_mask/fuse with
 *         F-2 optimistic hold + Kill/Damage/Heal/Impulse/Teleport/Change-State
 *         via HordeDeltaCmd (exact ABA gen!)
 *   - Systems Inspector & Live Profiler (bottom dock, 4 tabs):
 *       * Transport: Pause (F5), Step (F6), Freeze AI (F7), Eject SIE (F8),
 *         Digest, time_scale 0..2x
 *       * Profiler: 240-frame CPU/GPU ms sparklines w/ 8.33 ms (120 Hz) &
 *         16.67 ms hairlines, 12 CPU / 11 GPU bar charts, VRAM & 24 MiB SLC bars
 *       * Systems: toggle/pause/single-step every CPU system + GPU pass timings
 *       * Memory & Pools: VRAM, SLC, pool-occupancy bars, 40-bucket summary,
 *         EntityId 3-epoch quarantine stats
 *       * Events: 512-entry live EdEventLogItem ring buffer (filter/pause/focus)
 *   - 3D Debug Overlays (Alt+1..7 + Alt+8 kBowDebugView cycle):
 *       * FlowField, terrain_sdf, BVH4, HGrid, Colliders/WP, LOD tint, Overdraw
 *
 * Zero 3-lane vectors in structs. No dependency on game_abi.h or audio_abi.h.
 */

#import <Foundation/Foundation.h>

#include <ctype.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "ed_core.h"
#include "ed_graph.h"
#include "ed_replay.h"

/* -------------------------------------------------------------------------- */
/* Constants & Static Metadata                                                */
/* -------------------------------------------------------------------------- */

#define ECS_MAX_CPU_ENTS      1024u
#define ECS_MAX_OUTLINER_ROWS 4096u
#define ECS_HORDE_PAGE_SIZE   64u
#define ECS_TAG_COUNT         16u
#define ECS_SLC_BUDGET_BYTES  (24ull * 1024ull * 1024ull) /* M1 Pro 24 MiB SLC */
#define ECS_OPT_HOLD_FRAMES   4u
#define ECS_PI                3.14159265358979323846f
#define ECS_TWO_PI            6.28318530717958647692f
#define ECS_RAD2DEG           (180.0f / ECS_PI)
#define ECS_DEG2RAD           (ECS_PI / 180.0f)

static const char *const kArchNames[ED_MAX_ARCHES] = {
    "ash_wolf", "wendigo", "wyvern", "blight_beetle",
    "behemoth", "dawn_sentinel", "dawn_stag", "rift_archon"
};

static const char *const kArchFilterItems[ED_MAX_ARCHES + 1u] = {
    "All Arch", "ash_wolf", "wendigo", "wyvern", "blight_beetle",
    "behemoth", "dawn_sentinel", "dawn_stag", "rift_archon"
};

static const char *const kAiStateNames[AI_STATE_COUNT] = {
    "Idle", "SpawnDrop", "March", "Chase",
    "Orbit", "Telegraph", "Attack", "Lunge",
    "Recover", "Stagger", "Airborne", "VortexPull",
    "Fuse", "Crash", "Dying", "Dead"
};

static const char *const kLodPinItems[5] = {
    "Auto", "LOD0", "LOD1", "LOD2", "LOD3"
};

static const char *const kTagNames[ECS_TAG_COUNT] = {
    "Alive", "Static", "Dynamic", "Orrery",
    "Target", "Shrine", "Platform", "Prop",
    "Spawner", "Attached", "Dirty", "Hidden",
    "Locked", "Boss", "Ally", "Debug"
};

static const char *const kTagFilterItems[ECS_TAG_COUNT + 1u] = {
    "All Tags",
    "Alive", "Static", "Dynamic", "Orrery",
    "Target", "Shrine", "Platform", "Prop",
    "Spawner", "Attached", "Dirty", "Hidden",
    "Locked", "Boss", "Ally", "Debug"
};

static const char *const kCpuSysNames[ED_CPU_SYS_COUNT] = {
    "Input", "PlayerMove", "BowArrows", "Platforms",
    "Orrery", "Hierarchy", "Bvh4", "FlowField",
    "Director", "HordeBatch", "VfxEmit", "EventsFlush"
};

static const char *const kGpuPassNames[ED_GPU_PASS_COUNT] = {
    "P0.HordeSim", "P0.HGrid", "P0.ArrowCCD", "P0.CullLOD",
    "P0.VfxSim", "P1.Shadow", "P2.Opaque", "P3.VfxTrans",
    "P4.GTAO/Vol", "P6.Post", "P8.Composite"
};

static const char *const kDebugViewNames[9] = {
    "0: Off", "1: Albedo", "2: Normal", "3: Roughness",
    "4: AO", "5: Shadow", "6: Lighting", "7: LOD", "8: Clusters"
};

static const char *const kOverlayNames[7] = {
    "FlowField", "Terrain SDF", "BVH4 AABBs", "HGrid",
    "Colliders/WP", "LOD Colors", "Overdraw"
};

static const char *const kEventKindNames[8] = {
    "Info", "Hit", "Kill", "Spawn", "Despawn", "Delta", "Pick", "System"
};

/* Static EdCompDesc reflection table (no runtime reflect in Blood 0.0.21). */
static const EdFieldDesc kTrsFields[] = {
    { "px",    0,  4, ED_FIELD_F32, 0, 0, -256.0f, 256.0f },
    { "py",    4,  4, ED_FIELD_F32, 0, 0, -64.0f,  256.0f },
    { "pz",    8,  4, ED_FIELD_F32, 0, 0, -256.0f, 256.0f },
    { "scale", 12, 4, ED_FIELD_F32, 0, 0, 0.05f,   32.0f  },
    { "rot",   16, 16, ED_FIELD_QUAT_EULER, 0, 0, -180.0f, 180.0f },
};

static const EdFieldDesc kTagFields[] = {
    { "mask", 0, 4, ED_FIELD_BITMASK, 0, 0, 0.0f, 65535.0f },
};

static const EdFieldDesc kHierFields[] = {
    { "slot",            0,  4, ED_FIELD_U32, 0, 0, 0.0f, 0.0f },
    { "parent_slot",     4,  4, ED_FIELD_ENTITY_REF, 0, 0, 0.0f, 0.0f },
    { "seen_parent_gen", 8,  4, ED_FIELD_U32, 0, 0, 0.0f, 0.0f },
    { "flags",           12, 4, ED_FIELD_BITMASK, 0, 0, 0.0f, 0.0f },
};

static const EdFieldDesc kAttachFields[] = {
    { "local_pos", 16, 12, ED_FIELD_F32, 0, 0, -16.0f, 16.0f },
    { "wobble_t",  28, 4,  ED_FIELD_F32, 0, 0, 0.0f, 0.6f },
    { "host",      32, 8,  ED_FIELD_ENTITY_REF, 0, 0, 0.0f, 0.0f },
    { "part_id",   44, 2,  ED_FIELD_U32, 0, 0, 0.0f, 7.0f },
    { "policy",    46, 1,  ED_FIELD_ENUM, 0, 0, 0.0f, 2.0f },
};

static const EdFieldDesc kSparseHealthFields[] = {
    { "hp",     0, 4, ED_FIELD_I32, 0, 0, 0.0f, 10000.0f },
    { "max_hp", 4, 4, ED_FIELD_I32, 0, 0, 1.0f, 10000.0f },
    { "armor",  8, 4, ED_FIELD_F32, 0, 0, 0.0f, 1.0f },
};

static const EdFieldDesc kSparseTargetFields[] = {
    { "radius",    0, 4, ED_FIELD_F32, 0, 0, 0.1f, 8.0f },
    { "score_val", 4, 4, ED_FIELD_U32, 0, 0, 0.0f, 1000.0f },
    { "hit_cd",    8, 4, ED_FIELD_F32, 0, 0, 0.0f, 10.0f },
};

static const EdCompDesc kCompDescs[] = {
    { "Trs32",           kTrsFields,          0, sizeof(HordeTrs32),      5, ED_STOR_COL,    0 },
    { "TagPlane",        kTagFields,          1, 4,                       1, ED_STOR_TAG,    0 },
    { "HierarchyNode",   kHierFields,         2, sizeof(HordeHierNode),   4, ED_STOR_HIER,   0 },
    { "Sparse<Attach>",  kAttachFields,       3, sizeof(HordeAttachment), 5, ED_STOR_SPARSE, 0 },
    { "Sparse<Health>",  kSparseHealthFields, 4, 12,                      3, ED_STOR_SPARSE, 0 },
    { "Sparse<Target>",  kSparseTargetFields, 5, 12,                      3, ED_STOR_SPARSE, 0 },
};

/* -------------------------------------------------------------------------- */
/* Internal Types (zero 3-lane vectors)                                       */
/* -------------------------------------------------------------------------- */

typedef enum : uint8_t {
    ECS_ROW_CPU_ROOT    = 0u,
    ECS_ROW_CPU_ENT     = 1u,
    ECS_ROW_HORDE_ROOT  = 2u,
    ECS_ROW_HORDE_WATCH = 3u,
    ECS_ROW_HORDE_ARCH  = 4u,
    ECS_ROW_HORDE_SLOT  = 5u,
    ECS_ROW_HORDE_PAGER = 6u
} EcsRowKind;

typedef struct EcsOutlinerRow {
    uint64_t   uid;
    uint32_t   index;    /* cpu array idx, arch idx, or GPU slot */
    uint32_t   gen;
    EcsRowKind kind;
    uint8_t    depth;
    uint8_t    has_children;
    uint8_t    flags;
} EcsOutlinerRow;

typedef struct EcsVisUnpacked {
    float    yaw, pitch, scale, phase, speed;
    uint32_t flags, state, arch, lod;
    uint32_t part_mask, hit_tick, hit_kind, tint_seed;
    uint32_t death_tick, fuse_ticks, chain_gen, squad_lo;
} EcsVisUnpacked;

typedef struct EcsFilter {
    int32_t  tier;          /* -1 = all, 0..3 = T0..T3 */
    int32_t  arch;          /* -1 = all, 0..7 */
    uint32_t req_tags;
    uint32_t excl_tags;
    uint32_t exact_idx;
    uint32_t exact_gen;
    bool     has_exact_idx;
    bool     has_exact_gen;
    bool     has_radius;
    float    max_radius;
    char     text[64];
} EcsFilter;

typedef struct EcsOptHold {
    uint32_t      slot;
    uint32_t      gen;
    uint32_t      frames_left;
    EdHordeSnap64 snap;
} EcsOptHold;

typedef struct EcsState {
    bool initialized;
    bool active;

    /* CPU entity cache */
    BowEdEntityInfo cpu_ents[ECS_MAX_CPU_ENTS];
    HordeTrs32      cpu_world[ECS_MAX_CPU_ENTS];
    bool            cpu_collapsed[ECS_MAX_CPU_ENTS];
    uint32_t        cpu_count;
    double          last_refresh_s;
    bool            outliner_dirty;

    /* Outliner UI state */
    EcsOutlinerRow rows[ECS_MAX_OUTLINER_ROWS];
    uint32_t       row_count;
    char           search_buf[96];
    int            tier_filter;  /* 0=All, 1..4=T0..T3 */
    int            tag_filter;   /* 0=All, 1..16 */
    int            arch_filter;  /* 0=All, 1..8 */
    bool           cpu_open;
    bool           horde_open;
    bool           watch_open;
    bool           page_open;
    uint32_t       horde_page;
    int32_t        jump_slot;
    int32_t        reparent_idx;
    int32_t        reparent_gen;
    int            spawn_arch;
    int            spawn_tier;

    /* GPU Horde inspection & 3D ray-pick */
    uint32_t          next_pick_seq;
    uint32_t          pending_pick_seq;
    uint32_t          inflight_pick_seq;
    float             inflight_cpu_t;
    EdRay             pending_ray;
    float             pending_t_max;
    uint32_t          watch_slots[ED_MAX_WATCH];
    uint32_t          watch_count;
    uint32_t          sel_gpu_slot;
    uint32_t          sel_gpu_gen;
    int               sel_lod_pin; /* 0=Auto, 1..4=LOD0..3 */
    EdHordeInspectOut last_out;
    bool              has_out;
    EcsOptHold        opt_hold;
    bool              pending_sel_gpu;

    /* GPU Horde action parameters */
    int32_t dmg_amount;
    int32_t heal_amount;
    float   impulse_speed;
    bool    dmg_crit;
    bool    impulse_airborne;

    /* Inspector & bottom dock tabs */
    int  right_tab;   /* 0=Inspector, 1=Overlays */
    int  bottom_tab;  /* 0=Profiler, 1=Systems, 2=Memory, 3=Events, 4=Replay, 5=AI FSM */
    bool freeze_on_spike;
    bool prof_frozen;
    EdProfilerSnap frozen_prof;

    /* Systems control & 3D overlays */
    EdSysControl sys;
    bool         sys_dirty;
    float        overlay_radius_m;

    /* 512-entry live Events<E> ring */
    EdEventLogItem events[ED_EVENT_TAIL_CAP];
    uint32_t       ev_head;
    uint32_t       ev_count;
    int            ev_kind_filter; /* 0=All, 1..8 */
    bool           ev_paused;

    /* Editor-local fallback CPU/GPU ring if host->profiler is NULL */
    float    local_cpu_ms[ED_PROF_RING];
    float    local_gpu_ms[ED_PROF_RING];
    uint32_t local_ring_head;
} EcsState;

static EcsState g_ecs;
static EdReplay g_replay;
static bool     g_replay_inited;
static bool     g_replay_scanned;

static uint64_t ecs_replay_cur_digest(const EdWsCtx *ctx) {
    if (!ctx || !ctx->host) return 0ULL;
    uint64_t sim_dig = (ctx->host->world_handle != 0ULL)
        ? bow_v3_digest(ctx->host->world_handle) : 0ULL;
    return ed_replay_frame_digest(ctx->host->frame, sim_dig);
}

static bool ecs_replay_on_start_record(void *user, EdReplayMeta *out_meta) {
    const EdWsCtx *ctx = (const EdWsCtx *)user;
    if (out_meta) {
        out_meta->abi_version    = 1u;
        out_meta->seed           = (ctx && ctx->doc) ? ctx->doc->base_seed : 1337u;
        out_meta->initial_horde  = (ctx && ctx->host && ctx->host->profiler)
                                     ? ctx->host->profiler->ent_stats.alive : 0u;
        out_meta->flags          = ED_REPLAY_FLAG_VFX_ON;
        out_meta->ckpt_interval  = ED_REPLAY_CKPT_INTERVAL;
        out_meta->fixed_hz       = ED_REPLAY_DEFAULT_HZ;
        out_meta->initial_digest = ecs_replay_cur_digest(ctx);
    }
    return true;
}

static bool ecs_replay_on_start_play(void *user, const EdReplayHeader *hdr,
                                     uint64_t *out_init_digest) {
    const EdWsCtx *ctx = (const EdWsCtx *)user;
    if (!hdr || hdr->tick_count == 0u) return false;
    if (out_init_digest) {
        *out_init_digest = ecs_replay_cur_digest(ctx);
    }
    ed_replay_set_paused(&g_replay, false);
    return true;
}

static void ecs_replay_on_stop(void *user, EdReplayMode prev_mode,
                               uint64_t *out_final_digest) {
    const EdWsCtx *ctx = (const EdWsCtx *)user;
    if (out_final_digest) {
        *out_final_digest = ecs_replay_cur_digest(ctx);
    }
    if (prev_mode == ED_REPLAY_RECORDING) {
        g_replay_scanned = false;
    }
}

static void ecs_replay_on_scrub(void *user, uint32_t target_tick) {
    (void)user;
    g_replay.scrub_target  = target_tick;
    g_replay.scrub_pending = true;
    if (g_replay.mode == ED_REPLAY_PLAYING) {
        ed_replay_set_paused(&g_replay, true);
    }
}
static EdGraph  g_ecs_ai_graph;
static bool     g_ecs_ai_graph_inited;
static uint32_t g_ecs_ai_last_slot  = HORDE_SLOT_NIL;
static uint32_t g_ecs_ai_last_state = ED_GRAPH_ID_NONE;
static uint32_t g_ecs_ai_prev_state = ED_GRAPH_ID_NONE;
static float    g_ecs_ai_state_s    = 0.0f;

/* -------------------------------------------------------------------------- */
/* Math & Packing Helpers                                                     */
/* -------------------------------------------------------------------------- */

static float ecs_clampf(float v, float lo, float hi) {
    if (!isfinite(v)) return lo;
    return v < lo ? lo : (v > hi ? hi : v);
}

static uint32_t ecs_lod_color(uint32_t lod) {
    switch (lod) {
        case 0u: return 0xFF34D399u;
        case 1u: return 0xFF22D3EEu;
        case 2u: return 0xFFFBBF24u;
        case 3u: return 0xFFFB923Cu;
        default: return 0xFFE879F9u;
    }
}

static void ecs_quat_to_euler_deg(float qx, float qy, float qz, float qw,
                                  float *out_rx, float *out_ry, float *out_rz) {
    float sinr = 2.0f * (qw * qx + qy * qz);
    float cosr = 1.0f - 2.0f * (qx * qx + qy * qy);
    *out_rx = atan2f(sinr, cosr) * ECS_RAD2DEG;

    float sinp = 2.0f * (qw * qy - qz * qx);
    if (fabsf(sinp) >= 1.0f) *out_ry = copysignf(90.0f, sinp);
    else *out_ry = asinf(sinp) * ECS_RAD2DEG;

    float siny = 2.0f * (qw * qz + qx * qy);
    float cosy = 1.0f - 2.0f * (qy * qy + qz * qz);
    *out_rz = atan2f(siny, cosy) * ECS_RAD2DEG;
}

static void ecs_euler_deg_to_quat(float rx, float ry, float rz,
                                  float *qx, float *qy, float *qz, float *qw) {
    float hx = rx * ECS_DEG2RAD * 0.5f;
    float hy = ry * ECS_DEG2RAD * 0.5f;
    float hz = rz * ECS_DEG2RAD * 0.5f;
    float cx = cosf(hx), sx = sinf(hx);
    float cy = cosf(hy), sy = sinf(hy);
    float cz = cosf(hz), sz = sinf(hz);
    *qw = cx * cy * cz + sx * sy * sz;
    *qx = sx * cy * cz - cx * sy * sz;
    *qy = cx * sy * cz + sx * cy * sz;
    *qz = cx * cy * sz - sx * sy * cz;
}

static void ecs_quat_mul(const float a[4], const float b[4], float out[4]) {
    out[0] = a[3]*b[0] + a[0]*b[3] + a[1]*b[2] - a[2]*b[1];
    out[1] = a[3]*b[1] - a[0]*b[2] + a[1]*b[3] + a[2]*b[0];
    out[2] = a[3]*b[2] + a[0]*b[1] - a[1]*b[0] + a[2]*b[3];
    out[3] = a[3]*b[3] - a[0]*b[0] - a[1]*b[1] - a[2]*b[2];
    float len = sqrtf(out[0]*out[0] + out[1]*out[1] + out[2]*out[2] + out[3]*out[3]);
    if (len > 1e-6f) {
        float inv = 1.0f / len;
        out[0] *= inv; out[1] *= inv; out[2] *= inv; out[3] *= inv;
    } else {
        out[0] = out[1] = out[2] = 0.0f; out[3] = 1.0f;
    }
}

static EcsVisUnpacked ecs_unpack_vis(const EdHordeSnap64 *s) {
    EcsVisUnpacked u;
    uint32_t yaw_q   =  s->rot_scale & 0xFFFu;
    uint32_t pitch_q = (s->rot_scale >> 12u) & 0xFFu;
    uint32_t scale_q = (s->rot_scale >> 20u) & 0x3FFu;
    u.flags          = (s->rot_scale >> 30u) & 0x3u;
    u.yaw            = ((float)yaw_q * (1.0f / 4095.0f)) * ECS_TWO_PI - ECS_PI;
    u.pitch          = ((float)pitch_q * (1.0f / 255.0f)) * ECS_PI - 0.5f * ECS_PI;
    u.scale          = (float)scale_q * (4.0f / 1023.0f);

    uint32_t phase_q =  s->anim_state & 0x3FFu;
    uint32_t speed_q = (s->anim_state >> 10u) & 0x3Fu;
    u.phase          = ((float)phase_q * (1.0f / 1023.0f)) * ECS_TWO_PI;
    u.speed          = (float)speed_q * (32.0f / 63.0f);
    u.state          = (s->anim_state >> 16u) & 0xFu;
    u.arch           = (s->anim_state >> 20u) & 0x7u;
    u.lod            = (s->anim_state >> 23u) & 0x3u;

    u.part_mask      =  s->fx_mask & 0xFFu;
    u.hit_tick       = (s->fx_mask >> 8u)  & 0xFFFu;
    u.hit_kind       = (s->fx_mask >> 20u) & 0x3u;
    u.tint_seed      = (s->fx_mask >> 22u) & 0x3FFu;

    u.death_tick     =  s->death_fuse & 0xFFFFu;
    u.fuse_ticks     = (s->death_fuse >> 16u) & 0xFFu;
    u.chain_gen      = (s->death_fuse >> 24u) & 0xFu;
    u.squad_lo       = (s->death_fuse >> 28u) & 0xFu;
    return u;
}

static void ecs_log_local(uint32_t tick, uint32_t kind, uint32_t a, uint32_t b,
                          float x, float y, float z, float val) {
    EdEventLogItem ev = { tick, kind, a, b, x, y, z, val };
    ed_ws_ecs_push_event(&ev);
}

static bool ecs_str_icontains(const char *hay, const char *needle) {
    if (!needle || !needle[0]) return true;
    if (!hay) return false;
    size_t nlen = strlen(needle);
    for (const char *p = hay; *p; ++p) {
        size_t i = 0;
        while (i < nlen && p[i] && tolower((unsigned char)p[i]) == tolower((unsigned char)needle[i])) {
            ++i;
        }
        if (i == nlen) return true;
    }
    return false;
}

static int ecs_find_tag_by_name(const char *name) {
    for (uint32_t i = 0; i < ECS_TAG_COUNT; ++i) {
        if (strcasecmp(name, kTagNames[i]) == 0) return (int)i;
    }
    return -1;
}

static int ecs_find_arch_by_name(const char *name) {
    if (isdigit((unsigned char)name[0]) && name[1] == '\0') {
        int v = name[0] - '0';
        return (v >= 0 && v < (int)ED_MAX_ARCHES) ? v : -1;
    }
    for (uint32_t i = 0; i < ED_MAX_ARCHES; ++i) {
        if (ecs_str_icontains(kArchNames[i], name)) return (int)i;
    }
    return -1;
}

static EcsFilter ecs_parse_filter(void) {
    EcsFilter f;
    memset(&f, 0, sizeof(f));
    f.tier = (g_ecs.tier_filter > 0) ? (g_ecs.tier_filter - 1) : -1;
    f.arch = (g_ecs.arch_filter > 0) ? (g_ecs.arch_filter - 1) : -1;
    if (g_ecs.tag_filter > 0 && g_ecs.tag_filter <= (int)ECS_TAG_COUNT) {
        f.req_tags |= (1u << (uint32_t)(g_ecs.tag_filter - 1));
    }

    char copy[96];
    snprintf(copy, sizeof(copy), "%s", g_ecs.search_buf);
    char *save = NULL;
    for (char *tok = strtok_r(copy, " \t", &save); tok; tok = strtok_r(NULL, " \t", &save)) {
        if (strncasecmp(tok, "tier:", 5) == 0) {
            const char *v = tok + 5;
            if (v[0] == 'T' || v[0] == 't') ++v;
            if (v[0] >= '0' && v[0] <= '3') f.tier = v[0] - '0';
        } else if (strncasecmp(tok, "arch:", 5) == 0) {
            int a = ecs_find_arch_by_name(tok + 5);
            if (a >= 0) f.arch = a;
        } else if (tok[0] == '+' && tok[1]) {
            int t = ecs_find_tag_by_name(tok + 1);
            if (t >= 0) f.req_tags |= (1u << (uint32_t)t);
        } else if (tok[0] == '-' && tok[1]) {
            int t = ecs_find_tag_by_name(tok + 1);
            if (t >= 0) f.excl_tags |= (1u << (uint32_t)t);
        } else if (tok[0] == '#' && isdigit((unsigned char)tok[1])) {
            char *colon = strchr(tok + 1, ':');
            f.exact_idx = (uint32_t)strtoul(tok + 1, NULL, 10);
            f.has_exact_idx = true;
            if (colon && isdigit((unsigned char)colon[1])) {
                f.exact_gen = (uint32_t)strtoul(colon + 1, NULL, 10);
                f.has_exact_gen = true;
            }
        } else if ((tok[0] == 'r' || tok[0] == 'R') && tok[1] == '<') {
            float r = strtof(tok + 2, NULL);
            if (isfinite(r) && r > 0.0f) {
                f.has_radius = true;
                f.max_radius = r;
            }
        } else if (f.text[0] == '\0') {
            snprintf(f.text, sizeof(f.text), "%s", tok);
        }
    }
    return f;
}

/* -------------------------------------------------------------------------- */
/* Watch-List & GPU Horde Delta Helpers                                       */
/* -------------------------------------------------------------------------- */

static void ecs_watch_set_primary(uint32_t slot) {
    if (slot == HORDE_SLOT_NIL) return;
    /* Move or insert at watch_slots[0], preserving up to ED_MAX_WATCH unique entries. */
    uint32_t tmp[ED_MAX_WATCH];
    uint32_t n = 0u;
    tmp[n++] = slot;
    for (uint32_t i = 0; i < g_ecs.watch_count && n < ED_MAX_WATCH; ++i) {
        if (g_ecs.watch_slots[i] != slot && g_ecs.watch_slots[i] != HORDE_SLOT_NIL) {
            tmp[n++] = g_ecs.watch_slots[i];
        }
    }
    for (uint32_t i = 0; i < ED_MAX_WATCH; ++i) {
        g_ecs.watch_slots[i] = (i < n) ? tmp[i] : HORDE_SLOT_NIL;
    }
    g_ecs.watch_count = n;
    g_ecs.outliner_dirty = true;
}

static bool ecs_watch_contains(uint32_t slot) {
    for (uint32_t i = 0; i < g_ecs.watch_count; ++i) {
        if (g_ecs.watch_slots[i] == slot) return true;
    }
    return false;
}

static void ecs_watch_remove(uint32_t slot) {
    uint32_t n = 0u;
    for (uint32_t i = 0; i < g_ecs.watch_count; ++i) {
        if (g_ecs.watch_slots[i] != slot && g_ecs.watch_slots[i] != HORDE_SLOT_NIL) {
            g_ecs.watch_slots[n++] = g_ecs.watch_slots[i];
        }
    }
    for (uint32_t i = n; i < ED_MAX_WATCH; ++i) g_ecs.watch_slots[i] = HORDE_SLOT_NIL;
    g_ecs.watch_count = n;
    g_ecs.outliner_dirty = true;
}

static bool ecs_get_gpu_snap(uint32_t slot, EdHordeSnap64 *out) {
    if (slot == HORDE_SLOT_NIL) return false;
    if (g_ecs.opt_hold.frames_left > 0u && g_ecs.opt_hold.slot == slot) {
        *out = g_ecs.opt_hold.snap;
        return true;
    }
    if (!g_ecs.has_out) return false;
    for (uint32_t i = 0; i < g_ecs.watch_count && i < ED_MAX_WATCH; ++i) {
        if (g_ecs.watch_slots[i] == slot) {
            *out = g_ecs.last_out.snaps[i];
            return true;
        }
    }
    return false;
}

static void ecs_push_delta(EdHostBridge *host, const HordeDeltaCmd *cmd, const EdHordeSnap64 *opt_snap) {
    if (host && host->push_horde_delta) {
        host->push_horde_delta(host->user, cmd);
    }
    if (opt_snap) {
        g_ecs.opt_hold.slot = cmd->slot;
        g_ecs.opt_hold.gen  = cmd->gen;
        g_ecs.opt_hold.frames_left = ECS_OPT_HOLD_FRAMES;
        g_ecs.opt_hold.snap = *opt_snap;
    }
    uint32_t tick = (host && host->frame) ? host->frame->tick : 0u;
    ecs_log_local(tick, 5u, cmd->op, cmd->slot, cmd->px, cmd->py, cmd->pz, cmd->pw);
}

static uint32_t ecs_pack_meta_arg(uint32_t state, uint32_t squad, uint32_t part_mask, uint32_t mask_bits) {
    return (state & 0xFu)
         | ((squad & 0x3Fu) << 4u)
         | ((part_mask & 0xFFu) << 10u)
         | ((mask_bits & 0x3FFFu) << 18u);
}

static void ecs_select_gpu(EdSelection *sel, uint32_t slot, uint32_t gen) {
    g_ecs.sel_gpu_slot = slot;
    g_ecs.sel_gpu_gen  = gen;
    ecs_watch_set_primary(slot);
    if (sel) {
        sel->kind       = ED_SEL_GPU_HORDE;
        sel->index      = slot;
        sel->uid        = ((uint64_t)1u << 62u) | ((uint64_t)gen << 32u) | slot;
        sel->ent.index  = slot;
        sel->ent.gen    = gen;
        sel->ent.domain = 1u;
        sel->ent.pad0   = 0u;
    }
}

static void ecs_select_cpu(EdSelection *sel, HordeEntityId id) {
    if (!sel) return;
    sel->kind       = ED_SEL_CPU_ENT;
    sel->index      = id.index;
    sel->uid        = ((uint64_t)id.gen << 32u) | id.index;
    sel->ent.index  = id.index;
    sel->ent.gen    = id.gen;
    sel->ent.domain = 0u;
    sel->ent.pad0   = 0u;
}

static int ecs_find_cpu_idx(HordeEntityId id) {
    if (id.gen == 0u) return -1;
    for (uint32_t i = 0; i < g_ecs.cpu_count; ++i) {
        if (g_ecs.cpu_ents[i].id.index == id.index && g_ecs.cpu_ents[i].id.gen == id.gen) {
            return (int)i;
        }
    }
    return -1;
}

static HordeArchSpec ecs_arch_spec(const EdDocument *doc, uint32_t arch) {
    if (doc && arch < ED_MAX_ARCHES && doc->arch_specs[arch].radius > 0.0f) {
        return doc->arch_specs[arch];
    }
    HordeArchSpec s;
    memset(&s, 0, sizeof(s));
    s.radius = 0.5f; s.height = 1.6f; s.head_y = 1.2f; s.head_r = 0.25f;
    s.hp = 100; s.crit_mult = 2.0f; s.mass_inv = 1.0f; s.armor_mult = 1.0f;
    return s;
}

/* -------------------------------------------------------------------------- */
/* CPU Entity Refresh & Virtualized Outliner Rebuild                          */
/* -------------------------------------------------------------------------- */

static void ecs_refresh_cpu_entities(EdHostBridge *host, double now_s, bool force) {
    if (!force && (now_s - g_ecs.last_refresh_s) < 0.10) return;
    g_ecs.last_refresh_s = now_s;
    if (!host || host->world_handle == 0u) {
        if (g_ecs.cpu_count != 0u) {
            g_ecs.cpu_count = 0u;
            g_ecs.outliner_dirty = true;
        }
        return;
    }
    uint32_t n = bow_ed_entity_list(host->world_handle, 0u, g_ecs.cpu_ents, ECS_MAX_CPU_ENTS);
    if (n > ECS_MAX_CPU_ENTS) n = ECS_MAX_CPU_ENTS;
    for (uint32_t i = 0; i < n; ++i) {
        HordeTrs32 loc = { 0, 0, 0, 1, 0, 0, 0, 1 };
        HordeTrs32 wld = loc;
        (void)bow_ed_entity_get_trs(host->world_handle, g_ecs.cpu_ents[i].id, &loc, &wld);
        g_ecs.cpu_world[i] = wld;
    }
    g_ecs.cpu_count = n;
    g_ecs.outliner_dirty = true;
}

static void ecs_cpu_friendly_name(const BowEdEntityInfo *e, char *out, size_t cap) {
    if (!e || !out || cap == 0u) return;
    if (e->id.gen == 1u) {
        if (e->id.index == 0u) {
            snprintf(out, cap, "Orrery Root");
            return;
        }
        if (e->id.index >= 1u && e->id.index <= 3u) {
            snprintf(out, cap, "Gimbal Ring %u", e->id.index - 1u);
            return;
        }
        if (e->id.index >= 4u && e->id.index <= 7u) {
            snprintf(out, cap, "Target %u", e->id.index - 4u);
            return;
        }
        if (e->id.index >= 8u && e->id.index <= 11u &&
            ((e->tags & (1u << 5u)) != 0u || e->loc.arch == 3u)) {
            snprintf(out, cap, "Shrine %u", e->id.index - 8u);
            return;
        }
        if (e->id.index >= 12u && e->id.index <= 21u && e->loc.arch == 4u) {
            snprintf(out, cap, "Relic %u", e->id.index - 12u);
            return;
        }
    }
    if ((e->tags & (1u << 5u)) != 0u) {
        snprintf(out, cap, "Shrine #%u", e->id.index);
    } else {
        snprintf(out, cap, "Entity");
    }
}

static bool ecs_cpu_matches(uint32_t i, const EcsFilter *f, const float ref_pos[4]) {
    const BowEdEntityInfo *e = &g_ecs.cpu_ents[i];
    if (f->tier >= 0 && (int)e->loc.tier != f->tier) return false;
    if (f->arch >= 0 && (int)e->loc.arch != f->arch) return false;
    if ((e->tags & f->req_tags) != f->req_tags) return false;
    if ((e->tags & f->excl_tags) != 0u) return false;
    if (f->has_exact_idx && e->id.index != f->exact_idx) return false;
    if (f->has_exact_gen && e->id.gen != f->exact_gen) return false;
    if (f->has_radius) {
        float dx = g_ecs.cpu_world[i].px - ref_pos[0];
        float dy = g_ecs.cpu_world[i].py - ref_pos[1];
        float dz = g_ecs.cpu_world[i].pz - ref_pos[2];
        if (dx*dx + dy*dy + dz*dz > f->max_radius * f->max_radius) return false;
    }
    if (f->text[0]) {
        char fname[32];
        char buf[96];
        ecs_cpu_friendly_name(e, fname, sizeof(fname));
        snprintf(buf, sizeof(buf), "%s %u:%u T%u a%u",
                 fname, e->id.index, e->id.gen, e->loc.tier, e->loc.arch);
        if (!ecs_str_icontains(buf, f->text)) return false;
    }
    return true;
}

static void ecs_push_row(EcsRowKind kind, uint8_t depth, uint32_t idx, uint32_t gen,
                         uint8_t has_children, uint8_t flags, uint64_t uid) {
    if (g_ecs.row_count >= ECS_MAX_OUTLINER_ROWS) return;
    EcsOutlinerRow *r = &g_ecs.rows[g_ecs.row_count++];
    r->uid = uid;
    r->index = idx;
    r->gen = gen;
    r->kind = kind;
    r->depth = depth;
    r->has_children = has_children;
    r->flags = flags;
}

static void ecs_emit_cpu_subtree(uint32_t idx, uint8_t depth, const bool *keep, bool flat_filter) {
    if (depth >= HORDE_MAX_DEPTH || !keep[idx]) return;
    const BowEdEntityInfo *e = &g_ecs.cpu_ents[idx];
    bool has_child = false;
    if (!flat_filter) {
        for (uint32_t j = 0; j < g_ecs.cpu_count; ++j) {
            if (j != idx && keep[j] &&
                g_ecs.cpu_ents[j].parent.gen != 0u &&
                g_ecs.cpu_ents[j].parent.index == e->id.index &&
                g_ecs.cpu_ents[j].parent.gen == e->id.gen) {
                has_child = true;
                break;
            }
        }
    }
    uint64_t uid = 0x1000000000000000ull | ((uint64_t)e->id.gen << 32u) | e->id.index;
    ecs_push_row(ECS_ROW_CPU_ENT, depth, idx, e->id.gen, has_child ? 1u : 0u, e->loc.flags, uid);
    if (has_child && !g_ecs.cpu_collapsed[idx]) {
        for (uint32_t j = 0; j < g_ecs.cpu_count; ++j) {
            if (j != idx && keep[j] &&
                g_ecs.cpu_ents[j].parent.gen != 0u &&
                g_ecs.cpu_ents[j].parent.index == e->id.index &&
                g_ecs.cpu_ents[j].parent.gen == e->id.gen) {
                ecs_emit_cpu_subtree(j, (uint8_t)(depth + 1u), keep, false);
            }
        }
    }
}

static void ecs_rebuild_outliner(const float ref_pos[4]) {
    g_ecs.row_count = 0u;
    g_ecs.outliner_dirty = false;

    EcsFilter f = ecs_parse_filter();
    bool has_filter = (f.tier >= 0 || f.arch >= 0 || f.req_tags != 0u || f.excl_tags != 0u ||
                       f.has_exact_idx || f.has_radius || f.text[0] != '\0');

    /* 1. CPU Entities folder */
    ecs_push_row(ECS_ROW_CPU_ROOT, 0u, g_ecs.cpu_count, 0u, 1u, 0u, 0x01ull);
    if (g_ecs.cpu_open && g_ecs.cpu_count > 0u) {
        bool keep[ECS_MAX_CPU_ENTS];
        for (uint32_t i = 0; i < g_ecs.cpu_count; ++i) {
            keep[i] = ecs_cpu_matches(i, &f, ref_pos);
        }
        if (has_filter) {
            for (uint32_t i = 0; i < g_ecs.cpu_count; ++i) {
                if (keep[i]) ecs_emit_cpu_subtree(i, 1u, keep, true);
            }
        } else {
            for (uint32_t i = 0; i < g_ecs.cpu_count; ++i) {
                const BowEdEntityInfo *e = &g_ecs.cpu_ents[i];
                bool is_root = (e->parent.gen == 0u) || (ecs_find_cpu_idx(e->parent) < 0);
                if (is_root) ecs_emit_cpu_subtree(i, 1u, keep, false);
            }
        }
    }

    /* 2. GPU Horde virtual folder (131k cap, never allocates 131k rows) */
    ecs_push_row(ECS_ROW_HORDE_ROOT, 0u, 0u, 0u, 1u, 0u, 0x02ull);
    if (g_ecs.horde_open) {
        /* Pinned / Watched sub-group */
        ecs_push_row(ECS_ROW_HORDE_WATCH, 1u, g_ecs.watch_count, 0u,
                     g_ecs.watch_count > 0u ? 1u : 0u, 0u, 0x03ull);
        if (g_ecs.watch_open) {
            for (uint32_t i = 0; i < g_ecs.watch_count; ++i) {
                uint32_t s = g_ecs.watch_slots[i];
                if (s == HORDE_SLOT_NIL) continue;
                uint32_t gen = (g_ecs.has_out && i < ED_MAX_WATCH) ? g_ecs.last_out.snaps[i].gen : 0u;
                ecs_push_row(ECS_ROW_HORDE_SLOT, 2u, s, gen, 0u, 1u,
                             0x2000000000000000ull | s);
            }
        }

        /* 8 archetype summary rows */
        for (uint32_t a = 0; a < ED_MAX_ARCHES; ++a) {
            if (f.arch >= 0 && (int)a != f.arch) continue;
            if (f.text[0] && !ecs_str_icontains(kArchNames[a], f.text)) continue;
            ecs_push_row(ECS_ROW_HORDE_ARCH, 1u, a, 0u, 0u, 0u,
                         0x3000000000000000ull | a);
        }

        /* Paged 64-slot browser */
        ecs_push_row(ECS_ROW_HORDE_PAGER, 1u, g_ecs.horde_page, 0u, 1u, 0u, 0x04ull);
        if (g_ecs.page_open) {
            uint32_t base = g_ecs.horde_page * ECS_HORDE_PAGE_SIZE;
            if (f.has_exact_idx && f.exact_idx < HORDE_MAX_CAP) {
                ecs_push_row(ECS_ROW_HORDE_SLOT, 2u, f.exact_idx, f.exact_gen, 0u, 0u,
                             0x4000000000000000ull | f.exact_idx);
            } else {
                for (uint32_t k = 0; k < ECS_HORDE_PAGE_SIZE; ++k) {
                    uint32_t s = base + k;
                    if (s >= HORDE_MAX_CAP) break;
                    ecs_push_row(ECS_ROW_HORDE_SLOT, 2u, s, 0u, 0u, 0u,
                                 0x4000000000000000ull | s);
                }
            }
        }
    }
}

static uint32_t ecs_arch_live_count(uint32_t a) {
    if (!g_ecs.has_out || a >= ED_MAX_ARCHES) return 0u;
    if (g_ecs.last_out.arch_alive[a] > 0u) return g_ecs.last_out.arch_alive[a];
    if (a < HORDE_ARCH_COUNT) {
        uint32_t sum = 0u;
        for (uint32_t l = 0; l < HORDE_LOD_COUNT; ++l) {
            sum += g_ecs.last_out.bucket_counts[a * HORDE_LOD_COUNT + l];
        }
        return sum;
    }
    return 0u;
}

/* -------------------------------------------------------------------------- */
/* Entity CRUD & Focus                                                        */
/* -------------------------------------------------------------------------- */

static void ecs_spawn_cpu(EdWsCtx *ctx, const HordeTrs32 *opt_trs, HordeEntityId parent,
                          uint32_t arch, uint32_t tier) {
    if (!ctx->host || ctx->host->world_handle == 0u) {
        ed_ui_toast(ED_TOAST_WARN, "No active Blood world handle");
        return;
    }
    HordeTrs32 trs = { 0, 1.0f, 0, 1.0f, 0, 0, 0, 1.0f };
    if (opt_trs) {
        trs = *opt_trs;
    } else if (ctx->cam) {
        trs.px = ctx->cam->pivot[0];
        trs.py = ctx->cam->pivot[1];
        trs.pz = ctx->cam->pivot[2];
    }
    HordeEntityId out_id = { 0u, 0u };
    if (bow_ed_entity_spawn(ctx->host->world_handle, arch, tier, parent, &trs, &out_id) && out_id.gen != 0u) {
        ecs_select_cpu(ctx->sel, out_id);
        ecs_refresh_cpu_entities(ctx->host, ctx->now_s, true);
        uint32_t tick = ctx->host->frame ? ctx->host->frame->tick : 0u;
        ecs_log_local(tick, 3u, out_id.index, out_id.gen, trs.px, trs.py, trs.pz, (float)tier);
        ed_ui_toast(ED_TOAST_OK, "Spawned entity %u:%u (T%u)", out_id.index, out_id.gen, tier);
    } else {
        ed_ui_toast(ED_TOAST_ERR, "Spawn failed (capacity or invalid parent)");
    }
}

static void ecs_despawn_selected(EdWsCtx *ctx) {
    if (!ctx->sel || !ctx->host) return;
    if (ctx->sel->kind == ED_SEL_CPU_ENT && ctx->host->world_handle != 0u) {
        HordeEntityId id = { ctx->sel->ent.index, ctx->sel->ent.gen };
        if (bow_ed_entity_despawn(ctx->host->world_handle, id)) {
            uint32_t tick = ctx->host->frame ? ctx->host->frame->tick : 0u;
            ecs_log_local(tick, 4u, id.index, id.gen, 0, 0, 0, 0);
            ctx->sel->kind = ED_SEL_NONE;
            ecs_refresh_cpu_entities(ctx->host, ctx->now_s, true);
            ed_ui_toast(ED_TOAST_INFO, "Despawned %u:%u", id.index, id.gen);
        }
    } else if (ctx->sel->kind == ED_SEL_GPU_HORDE && g_ecs.sel_gpu_slot != HORDE_SLOT_NIL) {
        HordeDeltaCmd cmd = {
            .op = DELTA_OP_KILL,
            .slot = g_ecs.sel_gpu_slot,
            .gen = g_ecs.sel_gpu_gen,
            .arg = DEATH_CAUSE_CPU | (1u << 4u),
            .px = 0.0f, .py = 6.0f, .pz = 0.0f, .pw = 1.5f
        };
        ecs_push_delta(ctx->host, &cmd, NULL);
        ed_ui_toast(ED_TOAST_INFO, "Killed GPU #%u:%u", g_ecs.sel_gpu_slot, g_ecs.sel_gpu_gen);
    }
}

static void ecs_clone_selected_cpu(EdWsCtx *ctx) {
    if (!ctx->sel || ctx->sel->kind != ED_SEL_CPU_ENT || !ctx->host || ctx->host->world_handle == 0u) return;
    HordeEntityId id = { ctx->sel->ent.index, ctx->sel->ent.gen };
    int ci = ecs_find_cpu_idx(id);
    if (ci < 0) return;
    HordeTrs32 loc = { 0, 0, 0, 1, 0, 0, 0, 1 }, wld = loc;
    (void)bow_ed_entity_get_trs(ctx->host->world_handle, id, &loc, &wld);
    loc.px += 1.5f;
    const BowEdEntityInfo *e = &g_ecs.cpu_ents[ci];
    ecs_spawn_cpu(ctx, &loc, e->parent, e->loc.arch, e->loc.tier);
}

static void ecs_focus_selected(EdWsCtx *ctx) {
    if (!ctx->cam || !ctx->sel) return;
    if (ctx->sel->kind == ED_SEL_CPU_ENT) {
        HordeEntityId id = { ctx->sel->ent.index, ctx->sel->ent.gen };
        int ci = ecs_find_cpu_idx(id);
        if (ci >= 0) {
            const HordeTrs32 *w = &g_ecs.cpu_world[ci];
            float r = fmaxf(1.2f, w->scale * 1.5f);
            float mn[4] = { w->px - r, w->py - r, w->pz - r, 1.0f };
            float mx[4] = { w->px + r, w->py + r, w->pz + r, 1.0f };
            ed_gizmo_cam_focus_aabb(ctx->cam, mn, mx);
        }
    } else if (ctx->sel->kind == ED_SEL_GPU_HORDE) {
        EdHordeSnap64 s;
        if (ecs_get_gpu_snap(g_ecs.sel_gpu_slot, &s) && s.radius > 0.0f) {
            EcsVisUnpacked u = ecs_unpack_vis(&s);
            HordeArchSpec sp = ecs_arch_spec(ctx->doc, u.arch);
            float r = fmaxf(s.radius, 0.8f);
            float h = fmaxf(sp.height * fmaxf(u.scale, 0.25f), 1.5f);
            float mn[4] = { s.px - r, s.py, s.pz - r, 1.0f };
            float mx[4] = { s.px + r, s.py + h, s.pz + r, 1.0f };
            ed_gizmo_cam_focus_aabb(ctx->cam, mn, mx);
        }
    }
}

/* -------------------------------------------------------------------------- */
/* Left Dock: Virtualized Entity Outliner                                     */
/* -------------------------------------------------------------------------- */

static void ecs_draw_left_dock(EdWsCtx *ctx) {
    if (ctx->left_pt.w < 60.0f || ctx->left_pt.h < 60.0f) return;
    if (!ed_ui_panel_begin("Entity Outliner", ctx->left_pt, false)) return;

    if (ed_ui_search_box("ecs_search", g_ecs.search_buf, sizeof(g_ecs.search_buf),
                         "tier:T3 +tag arch: #id:gen r<30")) {
        g_ecs.outliner_dirty = true;
    }

    /* Tier filter chips */
    static const char *const kTiers[5] = { "All", "T0", "T1", "T2", "T3" };
    ed_ui_row_begin(5, NULL);
    for (int t = 0; t < 5; ++t) {
        if (ed_ui_chip(kTiers[t], g_ecs.tier_filter == t)) {
            g_ecs.tier_filter = t;
            g_ecs.outliner_dirty = true;
        }
    }
    ed_ui_row_end();

    /* Tag & Archetype filters */
    ed_ui_row_begin(2, NULL);
    if (ed_ui_dropdown("Tag", &g_ecs.tag_filter, kTagFilterItems, (int)(ECS_TAG_COUNT + 1u))) {
        g_ecs.outliner_dirty = true;
    }
    if (ed_ui_dropdown("Arch", &g_ecs.arch_filter, kArchFilterItems, (int)(ED_MAX_ARCHES + 1u))) {
        g_ecs.outliner_dirty = true;
    }
    ed_ui_row_end();

    /* Spawn / Clone / Despawn toolbar */
    ed_ui_row_begin(3, NULL);
    if (ed_ui_button("+ Spawn", ED_BTN_PRIMARY)) {
        HordeEntityId nil_p = { 0u, 0u };
        ecs_spawn_cpu(ctx, NULL, nil_p, (uint32_t)g_ecs.spawn_arch, (uint32_t)g_ecs.spawn_tier);
    }
    if (ed_ui_button("Clone", ED_BTN_DEFAULT)) {
        ecs_clone_selected_cpu(ctx);
    }
    if (ed_ui_button("Remove", ED_BTN_DANGER)) {
        ecs_despawn_selected(ctx);
    }
    ed_ui_row_end();

    /* GPU Horde direct slot jump & pager */
    static const float kJumpW[4] = { 0.50f, 0.22f, 0.14f, 0.14f };
    ed_ui_row_begin(4, kJumpW);
    (void)ed_ui_drag_i32("Slot", &g_ecs.jump_slot, 1.0f, 0, (int32_t)HORDE_MAX_CAP - 1, 0);
    if (ed_ui_button("Pick", ED_BTN_GHOST)) {
        ecs_select_gpu(ctx->sel, (uint32_t)g_ecs.jump_slot, 0u);
        g_ecs.horde_page = (uint32_t)g_ecs.jump_slot / ECS_HORDE_PAGE_SIZE;
        g_ecs.outliner_dirty = true;
    }
    if (ed_ui_button("<", ED_BTN_GHOST) && g_ecs.horde_page > 0u) {
        g_ecs.horde_page--;
        g_ecs.outliner_dirty = true;
    }
    if (ed_ui_button(">", ED_BTN_GHOST) &&
        (g_ecs.horde_page + 1u) * ECS_HORDE_PAGE_SIZE < HORDE_MAX_CAP) {
        g_ecs.horde_page++;
        g_ecs.outliner_dirty = true;
    }
    ed_ui_row_end();

    ed_ui_separator();

    float ref_pos[4] = { 0, 0, 0, 1 };
    if (ctx->cam) {
        ref_pos[0] = ctx->cam->pos[0];
        ref_pos[1] = ctx->cam->pos[1];
        ref_pos[2] = ctx->cam->pos[2];
    }
    if (g_ecs.outliner_dirty) {
        ecs_rebuild_outliner(ref_pos);
    }

    uint32_t horde_alive = (ctx->host && ctx->host->frame) ? ctx->host->frame->horde_alive : 0u;
    uint32_t tallied_sum = 0u;
    if (g_ecs.has_out) {
        for (uint32_t a = 0; a < ED_MAX_ARCHES; ++a) tallied_sum += ecs_arch_live_count(a);
    }
    if (horde_alive == 0u && tallied_sum > 0u) {
        horde_alive = tallied_sum;
    }
    const bool has_arch_tally = g_ecs.has_out && (tallied_sum > 0u || horde_alive == 0u);

    EdRect avail = ed_ui_avail_rect();
    float list_h = fmaxf(avail.h - 4.0f, 80.0f);
    EdListRange rng = ed_ui_list_begin("ecs_outliner_list", (int)g_ecs.row_count, ED_UI_ROW_H, list_h);
    for (int32_t ri = rng.first; ri < rng.last && ri < (int32_t)g_ecs.row_count; ++ri) {
        const EcsOutlinerRow *row = &g_ecs.rows[ri];
        char label[64];
        char badge[32];
        badge[0] = '\0';
        bool sel = false;

        switch (row->kind) {
            case ECS_ROW_CPU_ROOT: {
                snprintf(label, sizeof(label), "CPU Entities");
                snprintf(badge, sizeof(badge), "%u", g_ecs.cpu_count);
                bool open = ed_ui_tree_node(row->uid, 0, label, badge, false, &sel);
                if (open != g_ecs.cpu_open) { g_ecs.cpu_open = open; g_ecs.outliner_dirty = true; }
                break;
            }
            case ECS_ROW_CPU_ENT: {
                const BowEdEntityInfo *e = &g_ecs.cpu_ents[row->index];
                ecs_cpu_friendly_name(e, label, sizeof(label));
                if ((e->loc.flags & HORDE_SLOT_ATTACHED) != 0u) {
                    snprintf(badge, sizeof(badge), "%u:%u ATT", e->id.index, e->id.gen);
                } else {
                    snprintf(badge, sizeof(badge), "%u:%u T%u", e->id.index, e->id.gen, e->loc.tier);
                }
                bool was_sel = (ctx->sel && ctx->sel->kind == ED_SEL_CPU_ENT &&
                                ctx->sel->ent.index == e->id.index &&
                                ctx->sel->ent.gen == e->id.gen);
                sel = was_sel;
                bool open = ed_ui_tree_node(row->uid, row->depth, label, badge,
                                            row->has_children == 0u, &sel);
                if (sel && !was_sel) {
                    ecs_select_cpu(ctx->sel, e->id);
                    g_ecs.reparent_idx = (int32_t)e->parent.index;
                    g_ecs.reparent_gen = (int32_t)e->parent.gen;
                }
                if (row->has_children && open == g_ecs.cpu_collapsed[row->index]) {
                    g_ecs.cpu_collapsed[row->index] = !open;
                    g_ecs.outliner_dirty = true;
                }
                break;
            }
            case ECS_ROW_HORDE_ROOT: {
                snprintf(label, sizeof(label), "GPU Horde (131k)");
                if (!has_arch_tally && horde_alive > 0u) {
                    snprintf(badge, sizeof(badge), "%u alive", horde_alive);
                } else {
                    snprintf(badge, sizeof(badge), "%u", horde_alive);
                }
                bool open = ed_ui_tree_node(row->uid, 0, label, badge, false, &sel);
                if (open != g_ecs.horde_open) { g_ecs.horde_open = open; g_ecs.outliner_dirty = true; }
                break;
            }
            case ECS_ROW_HORDE_WATCH: {
                snprintf(label, sizeof(label), "Watched / Picked");
                snprintf(badge, sizeof(badge), "%u/%u", g_ecs.watch_count, ED_MAX_WATCH);
                bool open = ed_ui_tree_node(row->uid, 1, label, badge,
                                            g_ecs.watch_count == 0u, &sel);
                if (open != g_ecs.watch_open) { g_ecs.watch_open = open; g_ecs.outliner_dirty = true; }
                break;
            }
            case ECS_ROW_HORDE_ARCH: {
                uint32_t a = row->index;
                snprintf(label, sizeof(label), "%u: %s", a, kArchNames[a]);
                if (has_arch_tally) {
                    snprintf(badge, sizeof(badge), "%u", ecs_arch_live_count(a));
                } else {
                    snprintf(badge, sizeof(badge), "--");
                }
                bool was_sel = (g_ecs.arch_filter == (int)(a + 1u));
                sel = was_sel;
                (void)ed_ui_tree_node(row->uid, 1, label, badge, true, &sel);
                if (sel != was_sel) {
                    g_ecs.arch_filter = sel ? (int)(a + 1u) : 0;
                    g_ecs.outliner_dirty = true;
                }
                break;
            }
            case ECS_ROW_HORDE_PAGER: {
                uint32_t s0 = g_ecs.horde_page * ECS_HORDE_PAGE_SIZE;
                snprintf(label, sizeof(label), "Slots %u..%u", s0, s0 + ECS_HORDE_PAGE_SIZE - 1u);
                snprintf(badge, sizeof(badge), "p%u", g_ecs.horde_page);
                bool open = ed_ui_tree_node(row->uid, 1, label, badge, false, &sel);
                if (open != g_ecs.page_open) { g_ecs.page_open = open; g_ecs.outliner_dirty = true; }
                break;
            }
            case ECS_ROW_HORDE_SLOT: {
                uint32_t s = row->index;
                if (row->gen > 0u) snprintf(label, sizeof(label), "gpu #%u:%u", s, row->gen);
                else snprintf(label, sizeof(label), "gpu #%u", s);
                snprintf(badge, sizeof(badge), "%s", row->flags ? "PIN" : "GPU");
                bool was_sel = (ctx->sel && ctx->sel->kind == ED_SEL_GPU_HORDE &&
                                g_ecs.sel_gpu_slot == s);
                sel = was_sel;
                (void)ed_ui_tree_node(row->uid, row->depth, label, badge, true, &sel);
                if (sel && !was_sel) {
                    ecs_select_gpu(ctx->sel, s, row->gen);
                }
                break;
            }
        }
    }
    ed_ui_list_end();

    ed_ui_panel_end();
}

/* -------------------------------------------------------------------------- */
/* Right Dock: Component Inspector & 3D Debug Overlays                        */
/* -------------------------------------------------------------------------- */

static void ecs_draw_cpu_inspector(EdWsCtx *ctx, HordeEntityId id) {
    int ci = ecs_find_cpu_idx(id);
    if (ci < 0) {
        ed_ui_label_fmt(ED_FONT_UI, ED_COL_WARN, "Entity %u:%u no longer alive", id.index, id.gen);
        return;
    }
    BowEdEntityInfo *e = &g_ecs.cpu_ents[ci];

    char fname[32];
    ecs_cpu_friendly_name(e, fname, sizeof(fname));
    ed_ui_row_begin(2, NULL);
    ed_ui_label(fname, ED_FONT_UI_SEMI, ED_COL_TEXT_PRIMARY);
    if (ed_ui_button("Focus (F)", ED_BTN_GHOST)) ecs_focus_selected(ctx);
    ed_ui_row_end();

    char tbadge[48];
    snprintf(tbadge, sizeof(tbadge), "%u:%u  T%u  arch:%u  row:%u",
             e->id.index, e->id.gen, e->loc.tier, e->loc.arch, e->loc.row);
    ed_ui_badge(tbadge, ED_COL_RAISED, ED_COL_ACCENT);
    if ((e->loc.flags & HORDE_SLOT_ATTACHED) != 0u) {
        ed_ui_badge("AttachedTo", ED_COL_RAISED, ED_COL_GOLD);
    }

    HordeTrs32 loc = { 0, 0, 0, 1, 0, 0, 0, 1 };
    HordeTrs32 wld = loc;
    if (ctx->host && ctx->host->world_handle != 0u) {
        (void)bow_ed_entity_get_trs(ctx->host->world_handle, id, &loc, &wld);
    }

    if (ed_ui_section("Trs32 (Local)", true)) {
        uint32_t ev = 0u;
        ev |= ed_ui_drag_xyz("Pos", &loc.px, &loc.py, &loc.pz, 0.05f, -256.0f, 256.0f);
        float rx = 0, ry = 0, rz = 0;
        ecs_quat_to_euler_deg(loc.qx, loc.qy, loc.qz, loc.qw, &rx, &ry, &rz);
        uint32_t rev = ed_ui_drag_xyz("Rot", &rx, &ry, &rz, 0.5f, -180.0f, 180.0f);
        if (rev & ED_EDIT_CHANGED) {
            ecs_euler_deg_to_quat(rx, ry, rz, &loc.qx, &loc.qy, &loc.qz, &loc.qw);
            ev |= rev;
        }
        ev |= ed_ui_drag_f32("Scale", &loc.scale, 0.02f, 0.05f, 32.0f, "%.3f", 1.0f);
        if ((ev & ED_EDIT_CHANGED) && ctx->host && ctx->host->world_handle != 0u) {
            (void)bow_ed_entity_set_trs(ctx->host->world_handle, id, &loc, e->parent);
        }
        ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_MUTED, "World: (%.2f, %.2f, %.2f) s=%.2f",
                        wld.px, wld.py, wld.pz, wld.scale);
    }

    if (ed_ui_section("ChildOf / Reparent", true)) {
        if (e->parent.gen != 0u) {
            ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_SECONDARY, "Parent: %u:%u",
                            e->parent.index, e->parent.gen);
        } else {
            ed_ui_label("Parent: <root>", ED_FONT_MONO, ED_COL_TEXT_MUTED);
        }
        ed_ui_row_begin(2, NULL);
        (void)ed_ui_drag_i32("P.Idx", &g_ecs.reparent_idx, 1.0f, 0, (int32_t)ECS_MAX_CPU_ENTS, 0);
        (void)ed_ui_drag_i32("P.Gen", &g_ecs.reparent_gen, 1.0f, 0, 1000000, 0);
        ed_ui_row_end();
        ed_ui_row_begin(2, NULL);
        if (ed_ui_button("Set Parent", ED_BTN_DEFAULT) && ctx->host && ctx->host->world_handle != 0u) {
            HordeEntityId np = { (uint32_t)g_ecs.reparent_idx, (uint32_t)g_ecs.reparent_gen };
            if (np.index != id.index || np.gen != id.gen) {
                (void)bow_ed_entity_set_trs(ctx->host->world_handle, id, &loc, np);
                ecs_refresh_cpu_entities(ctx->host, ctx->now_s, true);
            }
        }
        if (ed_ui_button("Detach Root", ED_BTN_GHOST) && ctx->host && ctx->host->world_handle != 0u) {
            HordeEntityId nil_p = { 0u, 0u };
            (void)bow_ed_entity_set_trs(ctx->host->world_handle, id, &loc, nil_p);
            g_ecs.reparent_idx = 0;
            g_ecs.reparent_gen = 0;
            ecs_refresh_cpu_entities(ctx->host, ctx->now_s, true);
        }
        ed_ui_row_end();
    }

    if (ed_ui_section("TagPlane (1-Click)", true)) {
        uint32_t tags = e->tags;
        for (uint32_t row = 0; row < ECS_TAG_COUNT; row += 4u) {
            ed_ui_row_begin(4, NULL);
            for (uint32_t k = 0; k < 4u && (row + k) < ECS_TAG_COUNT; ++k) {
                uint32_t bit = 1u << (row + k);
                bool on = (tags & bit) != 0u;
                if (ed_ui_chip(kTagNames[row + k], on)) {
                    uint32_t out_m = on ? (tags & ~bit) : (tags | bit);
                    if (ctx->host && ctx->host->world_handle != 0u) {
                        (void)bow_ed_entity_tags(ctx->host->world_handle, id,
                                                 on ? 0u : bit, on ? bit : 0u, &out_m);
                    }
                    e->tags = out_m;
                    tags = out_m;
                }
            }
            ed_ui_row_end();
        }
        ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_MUTED, "mask: 0x%08X", tags);
    }

    if (ed_ui_section("Sparse<T> & Reflection", false)) {
        uint32_t nc = (uint32_t)(sizeof(kCompDescs) / sizeof(kCompDescs[0]));
        for (uint32_t i = 0; i < nc; ++i) {
            const EdCompDesc *cd = &kCompDescs[i];
            const char *st = (cd->storage == ED_STOR_COL) ? "COL" :
                             (cd->storage == ED_STOR_SPARSE) ? "SPARSE" :
                             (cd->storage == ED_STOR_TAG) ? "TAG" : "HIER";
            ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_SECONDARY, "%-15s [%s] %u B (%u f)",
                            cd->name, st, cd->byte_size, cd->field_count);
        }
    }
}

static void ecs_draw_gpu_inspector(EdWsCtx *ctx) {
    uint32_t slot = g_ecs.sel_gpu_slot;
    EdHordeSnap64 snap;
    bool have = ecs_get_gpu_snap(slot, &snap);

    ed_ui_row_begin(3, NULL);
    ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_PRIMARY, "GPU #%u:%u",
                    slot, have ? snap.gen : g_ecs.sel_gpu_gen);
    bool pinned = ecs_watch_contains(slot);
    if (ed_ui_button(pinned ? "Unpin" : "Pin", ED_BTN_GHOST)) {
        if (pinned) ecs_watch_remove(slot);
        else ecs_watch_set_primary(slot);
    }
    if (ed_ui_button("Focus", ED_BTN_GHOST)) ecs_focus_selected(ctx);
    ed_ui_row_end();

    if (!have) {
        ed_ui_label("Awaiting F-2 GPU SoA snapshot...", ED_FONT_UI_SM, ED_COL_TEXT_MUTED);
        return;
    }

    g_ecs.sel_gpu_gen = snap.gen;
    EcsVisUnpacked u = ecs_unpack_vis(&snap);
    bool alive = (snap.radius > 0.0f && u.state != AI_STATE_DEAD);
    HordeArchSpec spec = ecs_arch_spec(ctx->doc, u.arch);

    ed_ui_row_begin(3, NULL);
    ed_ui_badge(kArchNames[u.arch], ED_COL_RAISED, ED_COL_ACCENT);
    ed_ui_badge(alive ? (u.state == AI_STATE_DYING ? "DYING" : "ALIVE") : "DEAD",
                ED_COL_RAISED, alive ? (u.state == AI_STATE_DYING ? ED_COL_WARN : ED_COL_OK) : ED_COL_ERR);
    if (g_ecs.opt_hold.frames_left > 0u && g_ecs.opt_hold.slot == slot) {
        ed_ui_badge("F-2 HOLD", ED_COL_RAISED, ED_COL_GOLD);
    } else {
        char lb[16];
        snprintf(lb, sizeof(lb), "LOD%u", u.lod);
        ed_ui_badge(lb, ED_COL_RAISED, ecs_lod_color(u.lod));
    }
    ed_ui_row_end();

    /* Vitals & HP */
    if (ed_ui_section("Vitals & State", true)) {
        int32_t max_hp = spec.hp > 0 ? spec.hp : 100;
        float hp_frac = ecs_clampf((float)snap.hp / (float)max_hp, 0.0f, 1.0f);
        char hpl[32];
        snprintf(hpl, sizeof(hpl), "HP %d / %d", snap.hp, max_hp);
        ed_ui_progress_bar(hpl, hp_frac, hp_frac > 0.4f ? ED_COL_OK : ED_COL_ERR);

        int32_t hp_edit = snap.hp;
        if (ed_ui_slider_i32("Set HP", &hp_edit, 0, max_hp * 2, max_hp) & ED_EDIT_CHANGED) {
            EdHordeSnap64 ns = snap;
            ns.hp = hp_edit;
            HordeDeltaCmd cmd = { ED_DELTA_OP_SET_HP, slot, snap.gen, (uint32_t)hp_edit, 0, 0, 0, 0 };
            ecs_push_delta(ctx->host, &cmd, &ns);
        }

        int st = (int)u.state;
        if (ed_ui_dropdown("State", &st, kAiStateNames, (int)AI_STATE_COUNT)) {
            EdHordeSnap64 ns = snap;
            ns.anim_state = (ns.anim_state & ~(0xFu << 16u)) | (((uint32_t)st & 0xFu) << 16u);
            HordeDeltaCmd cmd = {
                DELTA_OP_META, slot, snap.gen,
                ecs_pack_meta_arg((uint32_t)st, u.squad_lo, u.part_mask,
                                  ED_META_BIT_STATE | ED_META_BIT_PRIME_TIMERS),
                0, 0, 0, 0
            };
            ecs_push_delta(ctx->host, &cmd, &ns);
        }

        int ar = (int)u.arch;
        if (ed_ui_dropdown("Arch", &ar, kArchNames, (int)ED_MAX_ARCHES)) {
            EdHordeSnap64 ns = snap;
            ns.anim_state = (ns.anim_state & ~(0x7u << 20u)) | (((uint32_t)ar & 0x7u) << 20u);
            HordeDeltaCmd cmd = {
                DELTA_OP_META, slot, snap.gen,
                ecs_pack_meta_arg(u.state, u.squad_lo, u.part_mask, ED_META_BIT_ARCH),
                0, 0, 0, (float)ar
            };
            ecs_push_delta(ctx->host, &cmd, &ns);
        }

        if (ed_ui_dropdown("LOD Pin", &g_ecs.sel_lod_pin, kLodPinItems, 5)) {
            uint32_t pin_val = (g_ecs.sel_lod_pin > 0)
                             ? (1u | (((uint32_t)(g_ecs.sel_lod_pin - 1) & 0x7u) << 1u))
                             : 0u;
            HordeDeltaCmd cmd = {
                DELTA_OP_META, slot, snap.gen,
                ecs_pack_meta_arg(u.state, u.squad_lo, u.part_mask, ED_META_BIT_LOD_PIN),
                0, 0, 0, (float)pin_val
            };
            ecs_push_delta(ctx->host, &cmd, NULL);
        }

        ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_SECONDARY,
                        "fuse:%u  chain:%u  squad:%u  t:%u cd:%u",
                        u.fuse_ticks, u.chain_gen, (snap.ai_bits >> 18u) & 0x3Fu,
                        snap.ai_timers & 0xFFFFu, snap.ai_timers >> 16u);
    }

    /* Transform & Velocity */
    if (ed_ui_section("Transform & Velocity", true)) {
        float px = snap.px, py = snap.py, pz = snap.pz;
        float yaw_deg = u.yaw * ECS_RAD2DEG;
        uint32_t pev = ed_ui_drag_xyz("Pos", &px, &py, &pz, 0.1f, -128.0f, 128.0f);
        pev |= ed_ui_drag_f32("Yaw", &yaw_deg, 1.0f, -180.0f, 180.0f, "%.1f deg", 0.0f);
        if (pev & ED_EDIT_CHANGED) {
            EdHordeSnap64 ns = snap;
            ns.px = px; ns.py = py; ns.pz = pz;
            HordeDeltaCmd cmd = { DELTA_OP_TELEPORT, slot, snap.gen, 0u, px, py, pz, yaw_deg * ECS_DEG2RAD };
            ecs_push_delta(ctx->host, &cmd, &ns);
        }

        float sc = u.scale > 0.05f ? u.scale : 1.0f;
        if (ed_ui_slider_f32("Scale", &sc, 0.25f, 2.5f, "%.2f", 1.0f) & ED_EDIT_CHANGED) {
            HordeDeltaCmd cmd = {
                DELTA_OP_META, slot, snap.gen,
                ecs_pack_meta_arg(u.state, u.squad_lo, u.part_mask, ED_META_BIT_SCALE),
                0, 0, sc, 0
            };
            ecs_push_delta(ctx->host, &cmd, NULL);
        }

        float vx = snap.vx, vy = snap.vy, vz = snap.vz;
        if (ed_ui_drag_xyz("Vel", &vx, &vy, &vz, 0.2f, -60.0f, 60.0f) & ED_EDIT_CHANGED) {
            EdHordeSnap64 ns = snap;
            ns.vx = vx; ns.vy = vy; ns.vz = vz;
            ns.speed = sqrtf(vx*vx + vy*vy + vz*vz);
            HordeDeltaCmd cmd = { ED_DELTA_OP_SET_VEL, slot, snap.gen, 0u, vx, vy, vz, 0.0f };
            ecs_push_delta(ctx->host, &cmd, &ns);
        }
        ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_MUTED, "speed: %.2f m/s  r: %.2f m",
                        snap.speed, snap.radius);
    }

    /* part_mask (8 breakable parts) */
    if (ed_ui_section("Part Mask (P0..P7)", true)) {
        for (uint32_t row = 0; row < 8u; row += 4u) {
            ed_ui_row_begin(4, NULL);
            for (uint32_t k = 0; k < 4u; ++k) {
                uint32_t p = row + k;
                char pl[8];
                snprintf(pl, sizeof(pl), "P%u", p);
                bool intact = (u.part_mask & (1u << p)) != 0u;
                if (ed_ui_chip(pl, intact)) {
                    uint32_t nm = u.part_mask ^ (1u << p);
                    EdHordeSnap64 ns = snap;
                    ns.fx_mask = (ns.fx_mask & ~0xFFu) | (nm & 0xFFu);
                    HordeDeltaCmd cmd = {
                        DELTA_OP_META, slot, snap.gen,
                        ecs_pack_meta_arg(u.state, u.squad_lo, nm, ED_META_BIT_PART_MASK),
                        0, 0, 0, 0
                    };
                    ecs_push_delta(ctx->host, &cmd, &ns);
                }
            }
            ed_ui_row_end();
        }
    }

    /* Instant HordeDeltaCmd actions */
    if (ed_ui_section("HordeDeltaCmd Actions", true)) {
        ed_ui_row_begin(3, NULL);
        if (ed_ui_button("Kill", ED_BTN_DANGER)) {
            HordeDeltaCmd cmd = { DELTA_OP_KILL, slot, snap.gen, DEATH_CAUSE_CPU | (1u << 4u),
                                  0.0f, 6.0f, 0.0f, 1.5f };
            ecs_push_delta(ctx->host, &cmd, NULL);
        }
        if (ed_ui_button("Damage", ED_BTN_DEFAULT)) {
            uint32_t arg = ((uint32_t)g_ecs.dmg_amount & 0xFFFFu)
                         | (DEATH_CAUSE_CPU << 16u)
                         | (g_ecs.dmg_crit ? (1u << 20u) : 0u);
            EdHordeSnap64 ns = snap;
            ns.hp = (ns.hp > g_ecs.dmg_amount) ? (ns.hp - g_ecs.dmg_amount) : 0;
            HordeDeltaCmd cmd = { DELTA_OP_DMG, slot, snap.gen, arg, 0.0f, 2.5f, 0.0f, 0.0f };
            ecs_push_delta(ctx->host, &cmd, &ns);
        }
        if (ed_ui_button("Heal", ED_BTN_PRIMARY)) {
            int32_t max_hp = spec.hp > 0 ? spec.hp : 100;
            int32_t nhp = snap.hp + g_ecs.heal_amount;
            if (nhp > max_hp) nhp = max_hp;
            EdHordeSnap64 ns = snap;
            ns.hp = nhp;
            HordeDeltaCmd cmd = { ED_DELTA_OP_SET_HP, slot, snap.gen, (uint32_t)nhp, 0, 0, 0, 0 };
            ecs_push_delta(ctx->host, &cmd, &ns);
        }
        ed_ui_row_end();

        ed_ui_row_begin(2, NULL);
        (void)ed_ui_drag_i32("Dmg", &g_ecs.dmg_amount, 1.0f, 1, 5000, 50);
        (void)ed_ui_checkbox("Crit", &g_ecs.dmg_crit);
        ed_ui_row_end();

        ed_ui_row_begin(2, NULL);
        if (ed_ui_button("Impulse Up", ED_BTN_DEFAULT)) {
            HordeDeltaCmd cmd = {
                DELTA_OP_IMPULSE, slot, snap.gen, g_ecs.impulse_airborne ? 1u : 0u,
                0.0f, g_ecs.impulse_speed, 0.0f, 24.0f
            };
            ecs_push_delta(ctx->host, &cmd, NULL);
        }
        if (ed_ui_button("TP to Cam", ED_BTN_DEFAULT) && ctx->cam) {
            float tx = ctx->cam->pivot[0];
            float tz = ctx->cam->pivot[2];
            HordeDeltaCmd cmd = { DELTA_OP_TELEPORT, slot, snap.gen, 1u, tx, -1000.0f, tz, u.yaw };
            ecs_push_delta(ctx->host, &cmd, NULL);
        }
        ed_ui_row_end();

        (void)ed_ui_slider_f32("Imp m/s", &g_ecs.impulse_speed, 2.0f, 40.0f, "%.1f", 14.0f);

        static const struct { const char *lbl; uint32_t st; } kQuick[6] = {
            { "Idle", AI_STATE_IDLE }, { "Chase", AI_STATE_CHASE }, { "Atk", AI_STATE_ATTACK },
            { "Stag", AI_STATE_STAGGER }, { "Fuse", AI_STATE_FUSE }, { "Die", AI_STATE_DYING }
        };
        for (int r = 0; r < 6; r += 3) {
            ed_ui_row_begin(3, NULL);
            for (int k = 0; k < 3; ++k) {
                if (ed_ui_button(kQuick[r + k].lbl, ED_BTN_GHOST)) {
                    uint32_t nst = kQuick[r + k].st;
                    EdHordeSnap64 ns = snap;
                    ns.anim_state = (ns.anim_state & ~(0xFu << 16u)) | (nst << 16u);
                    HordeDeltaCmd cmd = {
                        DELTA_OP_META, slot, snap.gen,
                        ecs_pack_meta_arg(nst, u.squad_lo, u.part_mask,
                                          ED_META_BIT_STATE | ED_META_BIT_PRIME_TIMERS),
                        0, 0, 0, 0
                    };
                    ecs_push_delta(ctx->host, &cmd, &ns);
                }
            }
            ed_ui_row_end();
        }
    }
}

static void ecs_draw_overlays_tab(EdWsCtx *ctx) {
    ed_ui_label("Post-P2 3D Debug Overlays (Opt+1..7)", ED_FONT_UI_SM, ED_COL_TEXT_MUTED);
    for (uint32_t i = 0; i < 7u; ++i) {
        bool on = (g_ecs.sys.overlay_mask & (1u << i)) != 0u;
        char lbl[40];
        snprintf(lbl, sizeof(lbl), "%u. %s", i + 1u, kOverlayNames[i]);
        if (ed_ui_toggle(lbl, &on)) {
            if (on) g_ecs.sys.overlay_mask |= (1u << i);
            else g_ecs.sys.overlay_mask &= ~(1u << i);
        }
    }

    ed_ui_separator();
    (void)ed_ui_slider_f32("Radius (m)", &g_ecs.overlay_radius_m, 8.0f, 128.0f, "%.0f m", 36.0f);
    int32_t bd = (int32_t)g_ecs.sys.bvh_depth_max;
    if (ed_ui_slider_i32("BVH Depth", &bd, 0, 12, 4) & ED_EDIT_CHANGED) {
        g_ecs.sys.bvh_depth_max = (uint32_t)bd;
    }

    ed_ui_label("HGrid Tiers", ED_FONT_UI_SM, ED_COL_TEXT_SECONDARY);
    static const char *const kHg[4] = { "L0 1m", "L1 2m", "L2 8m", "AIR 4m" };
    ed_ui_row_begin(4, NULL);
    for (uint32_t t = 0; t < 4u; ++t) {
        bool on = (g_ecs.sys.hgrid_tier_mask & (1u << t)) != 0u;
        if (ed_ui_chip(kHg[t], on)) {
            g_ecs.sys.hgrid_tier_mask ^= (1u << t);
        }
    }
    ed_ui_row_end();

    int dv = (int)g_ecs.sys.debug_view;
    if (ed_ui_dropdown("DebugView", &dv, kDebugViewNames, 9)) {
        g_ecs.sys.debug_view = (uint32_t)dv;
        if (ctx->host && ctx->host->set_debug_view) {
            ctx->host->set_debug_view(ctx->host->user, g_ecs.sys.debug_view);
        }
    }
}

static void ecs_draw_right_dock(EdWsCtx *ctx) {
    if (ctx->right_pt.w < 60.0f || ctx->right_pt.h < 60.0f) return;
    if (!ed_ui_panel_begin("ECS Inspector", ctx->right_pt, true)) return;

    static const char *const kRTabs[2] = { "Inspector", "Overlays" };
    g_ecs.right_tab = ed_ui_tabs("ecs_rtabs", kRTabs, 2, g_ecs.right_tab);
    ed_ui_spacing(4.0f);

    if (g_ecs.right_tab == 1) {
        ecs_draw_overlays_tab(ctx);
    } else if (ctx->sel && ctx->sel->kind == ED_SEL_CPU_ENT) {
        HordeEntityId id = { ctx->sel->ent.index, ctx->sel->ent.gen };
        ecs_draw_cpu_inspector(ctx, id);
    } else if (ctx->sel && ctx->sel->kind == ED_SEL_GPU_HORDE && g_ecs.sel_gpu_slot != HORDE_SLOT_NIL) {
        ecs_draw_gpu_inspector(ctx);
    } else {
        ed_ui_label("Nothing selected", ED_FONT_UI_SEMI, ED_COL_TEXT_SECONDARY);
        ed_ui_label("Click any CPU entity or any of the", ED_FONT_UI_SM, ED_COL_TEXT_MUTED);
        ed_ui_label("100k+ live GPU creatures in 3D.", ED_FONT_UI_SM, ED_COL_TEXT_MUTED);
        ed_ui_spacing(8.0f);
        if (ed_ui_section("Spawn Defaults", true)) {
            (void)ed_ui_dropdown("Arch", &g_ecs.spawn_arch, kArchNames, (int)ED_MAX_ARCHES);
            static const char *const kT[4] = { "T0", "T1", "T2", "T3" };
            (void)ed_ui_dropdown("Tier", &g_ecs.spawn_tier, kT, 4);
        }
        if (ed_ui_section("Quick Overlays", true)) {
            ecs_draw_overlays_tab(ctx);
        }
    }

    ed_ui_panel_end();
}

/* -------------------------------------------------------------------------- */
/* Bottom Dock: Systems Inspector & Live Profiler                             */
/* -------------------------------------------------------------------------- */

static void ecs_draw_bottom_dock(EdWsCtx *ctx) {
    if (ctx->bottom_pt.w < 120.0f || ctx->bottom_pt.h < 60.0f) return;
    bool panel_scroll = (g_ecs.bottom_tab != 0 && g_ecs.bottom_tab != 5);
    if (!ed_ui_panel_begin("Systems & Profiler", ctx->bottom_pt, panel_scroll)) return;

    /* Transport strip */
    bool paused = (g_ecs.sys.flags & 1u) != 0u;
    bool freeze_ai = (g_ecs.sys.flags & 2u) != 0u;
    bool digest = (g_ecs.sys.flags & 4u) != 0u;

    static const float kTW[7] = { 0.12f, 0.10f, 0.12f, 0.11f, 0.09f, 0.28f, 0.18f };
    ed_ui_row_begin(7, kTW);
    if (ed_ui_button(paused ? "Resume F5" : "Pause F5", paused ? ED_BTN_PRIMARY : ED_BTN_DEFAULT)) {
        g_ecs.sys.flags ^= 1u;
        g_ecs.sys_dirty = true;
    }
    if (ed_ui_button("Step F6", ED_BTN_DEFAULT)) {
        g_ecs.sys.step_once_mask = 0xFFFFFFFFu;
        g_ecs.sys_dirty = true;
    }
    if (ed_ui_chip("FreezeAI F7", freeze_ai)) {
        g_ecs.sys.flags ^= 2u;
        g_ecs.sys_dirty = true;
    }
    if (ed_ui_chip("SIE F8", ctx->mode == ED_MODE_SIM)) {
        ed_core_set_mode(ctx->mode == ED_MODE_SIM ? ED_MODE_EDIT : ED_MODE_SIM);
    }
    if (ed_ui_chip("Digest", digest)) {
        g_ecs.sys.flags ^= 4u;
        g_ecs.sys_dirty = true;
    }
    if (ed_ui_slider_f32("Time", &g_ecs.sys.time_scale, 0.0f, 2.0f, "%.2fx", 1.0f) & ED_EDIT_CHANGED) {
        g_ecs.sys_dirty = true;
    }
    if (ed_ui_button(g_ecs.prof_frozen ? "Unfreeze" : "1.0x", ED_BTN_GHOST)) {
        if (g_ecs.prof_frozen) g_ecs.prof_frozen = false;
        else { g_ecs.sys.time_scale = 1.0f; g_ecs.sys_dirty = true; }
    }
    ed_ui_row_end();

    static const char *const kBTabs[6] = {
        "Profiler", "Systems", "Memory & Pools", "Events", "Replay", "AI FSM"
    };
    g_ecs.bottom_tab = ed_ui_tabs("ecs_btabs", kBTabs, 6, g_ecs.bottom_tab);

    const EdProfilerSnap *live_p = ctx->host ? ctx->host->profiler : NULL;
    if (live_p && g_ecs.freeze_on_spike && !g_ecs.prof_frozen &&
        (live_p->cpu_wall_ms > 8.33f || live_p->gpu_wall_ms > 8.33f)) {
        g_ecs.frozen_prof = *live_p;
        g_ecs.prof_frozen = true;
    }
    const EdProfilerSnap *p = (g_ecs.prof_frozen && live_p) ? &g_ecs.frozen_prof : live_p;

    if (g_ecs.bottom_tab == 0) {
        /* Deep 300-frame GPU/CPU Profiler: P0-P8 flamegraph, 24 MiB SLC, VRAM, thermal, .gputrace, CSV/JSON */
        EdProfiler *prof = ed_core_profiler();
        if (g_ecs.prof_frozen && !prof->paused) prof->paused = true;
        ed_ui_spacing(2.0f);
        EdRect pr = ed_ui_avail_rect();
        if (pr.w > 100.0f && pr.h > 48.0f) {
            ed_profiler_draw(prof, pr);
        }
    } else if (g_ecs.bottom_tab == 1) {
        /* 12 CPU systems (toggle + single-step + ms) and 11 GPU passes */
        static const float kSW[4] = { 0.30f, 0.12f, 0.18f, 0.40f };
        for (uint32_t i = 0; i < ED_CPU_SYS_COUNT; ++i) {
            ed_ui_push_id_u64(0x5000ull + i);
            ed_ui_row_begin(4, kSW);
            bool en = (g_ecs.sys.enable_mask & (1u << i)) != 0u;
            if (ed_ui_checkbox(kCpuSysNames[i], &en)) {
                if (en) g_ecs.sys.enable_mask |= (1u << i);
                else g_ecs.sys.enable_mask &= ~(1u << i);
                g_ecs.sys_dirty = true;
            }
            if (ed_ui_button("Step", ED_BTN_GHOST)) {
                g_ecs.sys.step_once_mask |= (1u << i);
                g_ecs.sys_dirty = true;
            }
            float ms = p ? p->cpu_sys_ms[i] : 0.0f;
            ed_ui_label_fmt(ED_FONT_MONO, ms > 1.5f ? ED_COL_WARN : ED_COL_TEXT_SECONDARY, "%.3f ms", ms);
            if (i < ED_GPU_PASS_COUNT) {
                float gms = p ? p->gpu_pass_ms[i] : 0.0f;
                char gb[40];
                snprintf(gb, sizeof(gb), "%s %.2f ms", kGpuPassNames[i], gms);
                ed_ui_progress_bar(gb, ecs_clampf(gms / 4.0f, 0.0f, 1.0f),
                                   gms > 2.5f ? ED_COL_WARN : ED_COL_GOLD);
            } else {
                ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_MUTED, "mask 0x%03X", g_ecs.sys.enable_mask & 0xFFFu);
            }
            ed_ui_row_end();
            ed_ui_pop_id();
        }
    } else if (g_ecs.bottom_tab == 2) {
        /* Pool occupancy + EntityId 3-epoch quarantine */
        EdProfilerSnap z;
        memset(&z, 0, sizeof(z));
        const EdProfilerSnap *s = p ? p : &z;
        char b[48];

        ed_ui_row_begin(4, NULL);
        snprintf(b, sizeof(b), "Deltas %u/%u", s->delta_count, HORDE_MAX_DELTAS);
        ed_ui_progress_bar(b, (float)s->delta_count / (float)HORDE_MAX_DELTAS, ED_COL_ACCENT);
        snprintf(b, sizeof(b), "Arrows %u/%u", s->arrow_count, HORDE_MAX_ARROW_SEGS);
        ed_ui_progress_bar(b, (float)s->arrow_count / (float)HORDE_MAX_ARROW_SEGS, ED_COL_OK);
        snprintf(b, sizeof(b), "Blasts %u/%u", s->blast_count, HORDE_MAX_BLASTS);
        ed_ui_progress_bar(b, (float)s->blast_count / (float)HORDE_MAX_BLASTS, ED_COL_WARN);
        snprintf(b, sizeof(b), "Vortex %u/%u", s->vortex_count, HORDE_MAX_VORTICES);
        ed_ui_progress_bar(b, (float)s->vortex_count / (float)HORDE_MAX_VORTICES, ED_COL_BONE_SPRING);
        ed_ui_row_end();

        ed_ui_row_begin(4, NULL);
        snprintf(b, sizeof(b), "Hits %u/%u", s->hit_count, HORDE_MAX_HIT_EVENTS);
        ed_ui_progress_bar(b, (float)s->hit_count / (float)HORDE_MAX_HIT_EVENTS, ED_COL_ACCENT);
        snprintf(b, sizeof(b), "Deaths %u/%u", s->death_count, BOW_MAX_DEATH_EVENTS);
        ed_ui_progress_bar(b, (float)s->death_count / (float)BOW_MAX_DEATH_EVENTS, ED_COL_ERR);
        snprintf(b, sizeof(b), "Dying %u/%u", s->dying_vis, HORDE_MAX_DYING_VIS);
        ed_ui_progress_bar(b, (float)s->dying_vis / (float)HORDE_MAX_DYING_VIS, ED_COL_GOLD);
        snprintf(b, sizeof(b), "Attach %u/%u", s->attach_count, HORDE_MAX_ATTACHMENTS);
        ed_ui_progress_bar(b, (float)s->attach_count / (float)HORDE_MAX_ATTACHMENTS, ED_COL_OK);
        ed_ui_row_end();

        const EdEntityStats *es = &s->ent_stats;
        ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_PRIMARY,
                        "EntityId: alive=%u  hwm=%u/%u  retired=%u  ready_free=%u (min %u)  hier=%u  att=%u",
                        es->alive, es->high_water, es->max_cap, es->retired,
                        es->ready_free, es->min_free, es->hier_nodes, es->attach_active);
        ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_SECONDARY,
                        "Quarantine: total=%u  [f:%u  f-1:%u  f-2:%u]   VFX q=%.2f  LOD bias=%.2f",
                        es->quar_total, es->quar_e0, es->quar_e1, es->quar_e2,
                        s->vfx_budget_q, s->horde_lod_bias);
        if (g_ecs.has_out) {
            ed_ui_label_fmt(ED_FONT_MONO, g_ecs.last_out.overflow_flags ? ED_COL_ERR : ED_COL_TEXT_MUTED,
                            "GPU Vis: main=%u  shadow=%u  dying=%u  lod4=%u  blastQ=%u (ovf %u)  ovf=0x%X",
                            g_ecs.last_out.vis_main, g_ecs.last_out.vis_shadow,
                            g_ecs.last_out.vis_dying, g_ecs.last_out.vis_lod4,
                            g_ecs.last_out.blast_q_len, g_ecs.last_out.blast_q_ovf,
                            g_ecs.last_out.overflow_flags);
        }
    } else if (g_ecs.bottom_tab == 3) {
        /* 512-entry live Events<E> log */
        static const char *const kEvFilt[9] = {
            "All", "Info", "Hit", "Kill", "Spawn", "Despawn", "Delta", "Pick", "System"
        };
        ed_ui_row_begin(3, NULL);
        (void)ed_ui_dropdown("Kind", &g_ecs.ev_kind_filter, kEvFilt, 9);
        (void)ed_ui_toggle("Pause Log", &g_ecs.ev_paused);
        if (ed_ui_button("Clear", ED_BTN_GHOST)) {
            g_ecs.ev_count = 0u;
            g_ecs.ev_head = 0u;
        }
        ed_ui_row_end();

        uint32_t match_idx[ED_EVENT_TAIL_CAP];
        uint32_t mcnt = 0u;
        for (uint32_t i = 0; i < g_ecs.ev_count && i < ED_EVENT_TAIL_CAP; ++i) {
            uint32_t ri = (g_ecs.ev_head + ED_EVENT_TAIL_CAP - 1u - i) % ED_EVENT_TAIL_CAP;
            const EdEventLogItem *ev = &g_ecs.events[ri];
            if (g_ecs.ev_kind_filter > 0 && (int)(ev->kind & 7u) != (g_ecs.ev_kind_filter - 1)) continue;
            match_idx[mcnt++] = ri;
        }
        EdRect av = ed_ui_avail_rect();
        EdListRange lr = ed_ui_list_begin("ecs_ev_list", (int)mcnt, 18.0f, fmaxf(av.h - 4.0f, 60.0f));
        for (int32_t i = lr.first; i < lr.last && i < (int32_t)mcnt; ++i) {
            const EdEventLogItem *ev = &g_ecs.events[match_idx[i]];
            const char *kn = kEventKindNames[ev->kind & 7u];
            ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_SECONDARY,
                            "[%6u] %-7s a=%u b=%u  (%.1f, %.1f, %.1f) v=%.2f",
                            ev->tick, kn, ev->a, ev->b, ev->x, ev->y, ev->z, ev->val);
        }
        ed_ui_list_end();
    } else if (g_ecs.bottom_tab == 4) {
        /* Deterministic .keys input-tape recorder / player & divergence detector */
        if (!g_replay_inited) {
            char raw_rdir[512], rdir[1024];
            if (ctx->host && ctx->host->assets_dir && ctx->host->assets_dir[0]) {
                snprintf(raw_rdir, sizeof(raw_rdir), "%s/replays", ctx->host->assets_dir);
            } else {
                snprintf(raw_rdir, sizeof(raw_rdir), "assets/replays");
            }
            ed_core_resolve_write_path(raw_rdir, rdir, sizeof(rdir));
            if (ed_core_in_app_bundle()) {
                @autoreleasepool {
                    NSString *nd = [NSString stringWithUTF8String:rdir];
                    if (nd.length) {
                        [[NSFileManager defaultManager] createDirectoryAtPath:nd
                                                  withIntermediateDirectories:YES
                                                                   attributes:nil
                                                                        error:nil];
                    }
                }
            }
            ed_replay_init(&g_replay, rdir);
            g_replay_inited = true;
            g_replay_scanned = false;
        }
        if (!g_replay_scanned) {
            (void)ed_replay_scan_dir(&g_replay);
            g_replay_scanned = true;
        }
        uint64_t sim_dig = (ctx->host && ctx->host->world_handle != 0ULL)
            ? bow_v3_digest(ctx->host->world_handle) : 0ULL;
        EdReplayPanelCtx rctx;
        memset(&rctx, 0, sizeof(rctx));
        rctx.user            = ctx;
        rctx.on_start_record = ecs_replay_on_start_record;
        rctx.on_start_play   = ecs_replay_on_start_play;
        rctx.on_stop         = ecs_replay_on_stop;
        rctx.on_scrub        = ecs_replay_on_scrub;
        rctx.current_meta = (EdReplayMeta){
            .abi_version    = 1u,
            .seed           = ctx->doc ? ctx->doc->base_seed : 1337u,
            .initial_horde  = (ctx->host && ctx->host->profiler)
                                ? ctx->host->profiler->ent_stats.alive : 0u,
            .flags          = ED_REPLAY_FLAG_VFX_ON,
            .ckpt_interval  = ED_REPLAY_CKPT_INTERVAL,
            .fixed_hz       = ED_REPLAY_DEFAULT_HZ,
            .initial_digest = ed_replay_frame_digest(ctx->host ? ctx->host->frame : NULL, sim_dig),
        };
        (void)ed_replay_draw_panel(&g_replay, &rctx);
    } else {
        /* 16-state live Creature AI FSM Graph (click node -> HordeDeltaCmd META override) */
        if (!g_ecs_ai_graph_inited) {
            ed_graph_init(&g_ecs_ai_graph);
            g_ecs_ai_graph_inited = true;
        }
        EdGraphAiState ais;
        memset(&ais, 0, sizeof(ais));
        ais.active_state = ED_GRAPH_ID_NONE;
        ais.prev_state   = ED_GRAPH_ID_NONE;
        ais.entity_slot  = ED_GRAPH_ID_NONE;

        uint32_t slot = g_ecs.sel_gpu_slot;
        EdHordeSnap64 snap;
        memset(&snap, 0, sizeof(snap));
        EcsVisUnpacked u;
        memset(&u, 0, sizeof(u));
        bool have_snap = (slot != HORDE_SLOT_NIL) && ecs_get_gpu_snap(slot, &snap);
        if (have_snap) {
            u = ecs_unpack_vis(&snap);
            if (slot != g_ecs_ai_last_slot) {
                g_ecs_ai_last_slot  = slot;
                g_ecs_ai_prev_state = ED_GRAPH_ID_NONE;
                g_ecs_ai_last_state = u.state;
                g_ecs_ai_state_s    = 0.0f;
            } else if (u.state != g_ecs_ai_last_state) {
                g_ecs_ai_prev_state = g_ecs_ai_last_state;
                g_ecs_ai_last_state = u.state;
                g_ecs_ai_state_s    = 0.0f;
            } else {
                g_ecs_ai_state_s += ctx->dt;
            }
            ais.active_state  = u.state;
            ais.prev_state    = g_ecs_ai_prev_state;
            ais.state_timer_s = g_ecs_ai_state_s;
            ais.entity_slot   = slot;
        } else {
            g_ecs_ai_last_slot  = HORDE_SLOT_NIL;
            g_ecs_ai_last_state = ED_GRAPH_ID_NONE;
            g_ecs_ai_prev_state = ED_GRAPH_ID_NONE;
            g_ecs_ai_state_s    = 0.0f;
        }

        ed_ui_spacing(2.0f);
        EdRect gr = ed_ui_avail_rect();
        if (gr.w > 100.0f && gr.h > 48.0f) {
            int32_t forced = ed_graph_draw_ai_fsm(&g_ecs_ai_graph, gr, &ais);
            if (forced >= 0 && forced < (int32_t)AI_STATE_COUNT) {
                if (have_snap) {
                    uint32_t ns_id = (uint32_t)forced;
                    EdHordeSnap64 ns = snap;
                    ns.anim_state = (ns.anim_state & ~(0xFu << 16u)) | ((ns_id & 0xFu) << 16u);
                    HordeDeltaCmd cmd = {
                        DELTA_OP_META, slot, snap.gen,
                        ecs_pack_meta_arg(ns_id, u.squad_lo, u.part_mask,
                                          ED_META_BIT_STATE | ED_META_BIT_PRIME_TIMERS),
                        0, 0, 0, 0
                    };
                    ecs_push_delta(ctx->host, &cmd, &ns);
                    g_ecs_ai_prev_state = u.state;
                    g_ecs_ai_last_state = ns_id;
                    g_ecs_ai_state_s    = 0.0f;
                    ed_ui_toast(ED_TOAST_OK, "GPU #%u -> %s", slot, kAiStateNames[ns_id]);
                } else {
                    ed_ui_toast(ED_TOAST_INFO, "Select a GPU Horde creature to force AI state");
                }
            }
        }
    }

    ed_ui_panel_end();
}

/* -------------------------------------------------------------------------- */
/* 3D Viewport Picking, Gizmos & Immediate Debug Overlays                     */
/* -------------------------------------------------------------------------- */

static void ecs_draw_3d_and_pick(EdWsCtx *ctx) {
    if (!ctx->gframe) return;

    const float up[4] = { 0.0f, 1.0f, 0.0f, 0.0f };
    bool gizmo_used = false;

    /* 1. Selected CPU entity gizmo */
    if (ctx->sel && ctx->sel->kind == ED_SEL_CPU_ENT && ctx->host && ctx->host->world_handle != 0u) {
        HordeEntityId id = { ctx->sel->ent.index, ctx->sel->ent.gen };
        int ci = ecs_find_cpu_idx(id);
        if (ci >= 0) {
            HordeTrs32 loc = { 0, 0, 0, 1, 0, 0, 0, 1 }, wld = loc;
            (void)bow_ed_entity_get_trs(ctx->host->world_handle, id, &loc, &wld);
            float pos[4] = { wld.px, wld.py, wld.pz, 1.0f };
            float q[4]   = { wld.qx, wld.qy, wld.qz, wld.qw };
            ed_gizmo_axes(pos, q, fmaxf(1.0f, wld.scale), true);

            /* Parent link line */
            int pi = ecs_find_cpu_idx(g_ecs.cpu_ents[ci].parent);
            if (pi >= 0) {
                float pp[4] = { g_ecs.cpu_world[pi].px, g_ecs.cpu_world[pi].py, g_ecs.cpu_world[pi].pz, 1.0f };
                ed_gizmo_line(pp, pos, ED_COL_GOLD, 1.5f, true);
            }

            if (ctx->gizmo && ctx->in && ctx->gizmo->tool != ED_TOOL_SELECT) {
                EdGizmoDelta d = ed_gizmo_manipulate(ctx->gizmo, ctx->in, pos, q, ctx->allow_vp_hit);
                if (d.events & ED_GEV_CHANGED) {
                    loc.px += d.dpos[0];
                    loc.py += d.dpos[1];
                    loc.pz += d.dpos[2];
                    float lq[4] = { loc.qx, loc.qy, loc.qz, loc.qw }, nq[4];
                    ecs_quat_mul(d.dquat, lq, nq);
                    loc.qx = nq[0]; loc.qy = nq[1]; loc.qz = nq[2]; loc.qw = nq[3];
                    loc.scale = ecs_clampf(loc.scale * d.dscale[0], 0.05f, 32.0f);
                    (void)bow_ed_entity_set_trs(ctx->host->world_handle, id, &loc, g_ecs.cpu_ents[ci].parent);
                }
                gizmo_used = ed_gizmo_is_hot(ctx->gizmo) || ed_gizmo_is_active(ctx->gizmo);
            }
        }
    }

    /* 2. Watched & selected GPU Horde creatures */
    for (uint32_t i = 0; i < g_ecs.watch_count; ++i) {
        uint32_t slot = g_ecs.watch_slots[i];
        EdHordeSnap64 s;
        if (!ecs_get_gpu_snap(slot, &s) || s.radius <= 0.0f) continue;
        EcsVisUnpacked u = ecs_unpack_vis(&s);
        HordeArchSpec sp = ecs_arch_spec(ctx->doc, u.arch);
        float sc = fmaxf(u.scale, 0.25f);
        float r  = fmaxf(s.radius, sp.radius * sc);
        float h  = fmaxf(sp.height * sc, r * 1.5f);
        bool is_sel = (ctx->sel && ctx->sel->kind == ED_SEL_GPU_HORDE && g_ecs.sel_gpu_slot == slot);

        float base[4] = { s.px, s.py, s.pz, 1.0f };
        uint32_t col = is_sel ? ED_COL_GOLD : ecs_lod_color(u.lod);
        ed_gizmo_capsule(base, r, h, col, true);
        float wp[4] = { s.px, s.py + sp.head_y * sc, s.pz, 1.0f };
        ed_gizmo_sphere(wp, fmaxf(sp.head_r * sc, 0.08f), 0xFF22D3EEu, false);
        ed_gizmo_ring(base, up, r * 1.25f, ecs_lod_color(u.lod), is_sel ? 2.0f : 1.2f, true);

        if (s.speed > 0.15f) {
            float tip[4] = { s.px + s.vx * 0.35f, s.py + 0.5f * h + s.vy * 0.35f, s.pz + s.vz * 0.35f, 1.0f };
            float mid[4] = { s.px, s.py + 0.5f * h, s.pz, 1.0f };
            ed_gizmo_line(mid, tip, ED_COL_VEL_2, 1.5f, false);
        }

        if (is_sel && ctx->gizmo && ctx->in && ctx->gizmo->tool == ED_TOOL_MOVE) {
            float q[4] = { 0.0f, sinf(u.yaw * 0.5f), 0.0f, cosf(u.yaw * 0.5f) };
            EdGizmoDelta d = ed_gizmo_manipulate(ctx->gizmo, ctx->in, base, q, ctx->allow_vp_hit);
            if (d.events & ED_GEV_CHANGED) {
                EdHordeSnap64 ns = s;
                ns.px += d.dpos[0]; ns.py += d.dpos[1]; ns.pz += d.dpos[2];
                HordeDeltaCmd cmd = { DELTA_OP_TELEPORT, slot, s.gen, 0u, ns.px, ns.py, ns.pz, u.yaw };
                ecs_push_delta(ctx->host, &cmd, &ns);
            }
            gizmo_used = ed_gizmo_is_hot(ctx->gizmo) || ed_gizmo_is_active(ctx->gizmo);
        }
    }

    /* 3. Lightweight CPU-side 3D debug overlays (complements GPU ed_dbg_*_cs) */
    if (!ctx->game_view && g_ecs.sys.overlay_mask != 0u && ctx->doc) {
        float fx = ctx->cam ? ctx->cam->pivot[0] : 0.0f;
        float fz = ctx->cam ? ctx->cam->pivot[2] : 0.0f;
        float rad = g_ecs.overlay_radius_m;

        if ((g_ecs.sys.overlay_mask & ED_DBG_OV_BVH4) != 0u ||
            (g_ecs.sys.overlay_mask & ED_DBG_OV_COLLIDERS) != 0u) {
            for (uint32_t i = 0; i < ctx->doc->platform_count && i < BOW_MAX_PLATFORMS; ++i) {
                const BowPlatform *pl = &ctx->doc->platforms[i];
                float mn[4] = { pl->cx - pl->hx, pl->base_y, pl->cz - pl->hz, 1.0f };
                float mx[4] = { pl->cx + pl->hx, pl->top_y,  pl->cz + pl->hz, 1.0f };
                ed_gizmo_aabb(mn, mx, 0xAA5E9EFFu, true);
            }
        }
        if ((g_ecs.sys.overlay_mask & ED_DBG_OV_SDF) != 0u) {
            for (uint32_t i = 0; i < ctx->doc->prop_count && i < 256u; ++i) {
                const BowProp *pr = &ctx->doc->props[i];
                float dx = pr->x - fx, dz = pr->z - fz;
                if (dx*dx + dz*dz > rad * rad) continue;
                float c[4] = { pr->x, pr->y + 0.15f, pr->z, 1.0f };
                ed_gizmo_ring(c, up, fmaxf(pr->radius, 0.4f), 0xCCF87171u, 1.4f, true);
            }
        }
        if ((g_ecs.sys.overlay_mask & ED_DBG_OV_HGRID) != 0u) {
            float fy = (ctx->host && ctx->host->world_handle != 0u)
                     ? bow_ed_terrain_sample(ctx->host->world_handle, fx, fz) + 0.12f
                     : 0.12f;
            float gc[4] = { floorf(fx / 8.0f) * 8.0f, fy, floorf(fz / 8.0f) * 8.0f, 1.0f };
            if (g_ecs.sys.hgrid_tier_mask & (1u << HGRID_TIER_L2)) ed_gizmo_grid(gc, 32.0f, 8.0f, 0x66FBBF24u);
            if (g_ecs.sys.hgrid_tier_mask & (1u << HGRID_TIER_L1)) ed_gizmo_grid(gc, 16.0f, 2.0f, 0x4434D399u);
            if (g_ecs.sys.hgrid_tier_mask & (1u << HGRID_TIER_L0)) ed_gizmo_grid(gc, 8.0f,  1.0f, 0x3322D3EEu);
        }
    }

    /* 4. LMB click -> CPU entity pick + queue 3D GPU ray-pick (ed_horde_pick_cs) */
    if (ctx->allow_vp_hit && !gizmo_used && ctx->in &&
        (ctx->in->pressed & ED_MB_LEFT) != 0u &&
        (ctx->in->mods & ED_MOD_OPT) == 0u &&
        ed_ui_rect_contains(ctx->vp_pt, ctx->in->mx, ctx->in->my)) {
        EdRay ray = ed_gizmo_ray_from_pt(ctx->gframe, ctx->in->mx, ctx->in->my);
        float best_cpu_t = ED_FAR_Z + 1.0f;
        int best_cpu = -1;
        for (uint32_t i = 0; i < g_ecs.cpu_count; ++i) {
            const HordeTrs32 *w = &g_ecs.cpu_world[i];
            float c[4] = { w->px, w->py, w->pz, 1.0f };
            float t = 0.0f;
            if (ed_gizmo_ray_sphere(&ray, c, fmaxf(0.6f, w->scale * 0.8f), &t) && t < best_cpu_t) {
                best_cpu_t = t;
                best_cpu = (int)i;
            }
        }
        if (best_cpu >= 0) {
            ecs_select_cpu(ctx->sel, g_ecs.cpu_ents[best_cpu].id);
        }

        g_ecs.next_pick_seq = (g_ecs.next_pick_seq + 1u);
        if (g_ecs.next_pick_seq == 0u) g_ecs.next_pick_seq = 1u;
        g_ecs.pending_pick_seq  = g_ecs.next_pick_seq;
        g_ecs.inflight_pick_seq = g_ecs.next_pick_seq;
        g_ecs.inflight_cpu_t    = best_cpu_t;
        g_ecs.pending_ray       = ray;
        g_ecs.pending_t_max     = (best_cpu >= 0) ? best_cpu_t : ED_FAR_Z;
    }
}

/* -------------------------------------------------------------------------- */
/* Public Workspace Entry Points (ed_core.h §7)                               */
/* -------------------------------------------------------------------------- */

void ed_ws_ecs_init(EdHostBridge *host) {
    if (g_replay_inited) {
        ed_replay_shutdown(&g_replay);
        g_replay_inited = false;
        g_replay_scanned = false;
    }
    char rdir[512];
    if (host && host->assets_dir && host->assets_dir[0]) {
        snprintf(rdir, sizeof(rdir), "%s/replays", host->assets_dir);
    } else {
        snprintf(rdir, sizeof(rdir), "assets/replays");
    }
    ed_replay_init(&g_replay, rdir);
    g_replay_inited = true;
    g_replay_scanned = false;
    memset(&g_ecs, 0, sizeof(g_ecs));
    g_ecs.initialized      = true;
    g_ecs.cpu_open         = true;
    g_ecs.horde_open       = true;
    g_ecs.watch_open       = true;
    g_ecs.page_open        = false;
    g_ecs.outliner_dirty   = true;
    g_ecs.spawn_tier       = 3; /* T3 */
    g_ecs.sel_gpu_slot     = HORDE_SLOT_NIL;
    g_ecs.dmg_amount       = 50;
    g_ecs.heal_amount      = 50;
    g_ecs.impulse_speed    = 14.0f;
    g_ecs.impulse_airborne = true;
    g_ecs.overlay_radius_m = 36.0f;
    g_ecs.sys.enable_mask  = 0xFFFFFFFFu;
    g_ecs.sys.time_scale   = 1.0f;
    g_ecs.sys.bvh_depth_max = 4u;
    g_ecs.sys.hgrid_tier_mask = 0xFu;
    g_ecs.sys.overlay_mask = ED_DBG_OV_FLOW | ED_DBG_OV_SDF;
    for (uint32_t i = 0; i < ED_MAX_WATCH; ++i) g_ecs.watch_slots[i] = HORDE_SLOT_NIL;
    ed_graph_init(&g_ecs_ai_graph);
    g_ecs_ai_graph_inited = true;
    g_ecs_ai_last_slot    = HORDE_SLOT_NIL;
    g_ecs_ai_last_state   = ED_GRAPH_ID_NONE;
    g_ecs_ai_prev_state   = ED_GRAPH_ID_NONE;
    g_ecs_ai_state_s      = 0.0f;
}

void ed_ws_ecs_shutdown(void) {
    if (g_replay_inited) {
        ed_replay_shutdown(&g_replay);
        g_replay_inited = false;
        g_replay_scanned = false;
    }
    g_ecs.active = false;
    g_ecs.initialized = false;
}

void ed_ws_ecs_open_profiler(void) {
    g_ecs.bottom_tab = 0;
}

void ed_ws_ecs_open_ai_fsm(void) {
    g_ecs.bottom_tab = 5;
}

void ed_ws_ecs_open_replay(void) {
    g_ecs.bottom_tab = 4;
}

EdReplay *ed_ws_ecs_get_replay(void) {
    return g_replay_inited ? &g_replay : NULL;
}

void ed_ws_ecs_enter(EdWsCtx *ctx) {
    if (!g_ecs.initialized) ed_ws_ecs_init(ctx ? ctx->host : NULL);
    g_ecs.active = true;
    g_ecs.outliner_dirty = true;
    if (ctx && ctx->dock) {
        ctx->dock->has_bottom = true;
        ctx->dock->bottom_open = true;
    }
    if (ctx && ctx->host) {
        ecs_refresh_cpu_entities(ctx->host, ctx->now_s, true);
    }
}

void ed_ws_ecs_leave(EdWsCtx *ctx) {
    (void)ctx;
    g_ecs.active = false;
}

void ed_ws_ecs_draw(EdWsCtx *ctx) {
    if (!ctx) return;
    if (!g_ecs.initialized) ed_ws_ecs_init(ctx->host);
    g_ecs.active = true;

    /* Apply deferred GPU pick selection */
    if (g_ecs.pending_sel_gpu) {
        g_ecs.pending_sel_gpu = false;
        ecs_select_gpu(ctx->sel, g_ecs.sel_gpu_slot, g_ecs.sel_gpu_gen);
    }

    /* Decrement F-2 optimistic hold */
    if (g_ecs.opt_hold.frames_left > 0u) g_ecs.opt_hold.frames_left--;

    /* Local fallback timing ring */
    g_ecs.local_cpu_ms[g_ecs.local_ring_head] = ctx->dt * 1000.0f;
    g_ecs.local_gpu_ms[g_ecs.local_ring_head] = (ctx->host && ctx->host->stats) ? ctx->host->stats->gpu_ms : 0.0f;
    g_ecs.local_ring_head = (g_ecs.local_ring_head + 1u) % ED_PROF_RING;

    ecs_refresh_cpu_entities(ctx->host, ctx->now_s, false);

    if (!ctx->game_view) {
        ecs_draw_left_dock(ctx);
        ecs_draw_right_dock(ctx);
        ecs_draw_bottom_dock(ctx);
    }

    ecs_draw_3d_and_pick(ctx);

    /* Sync EdSysControl -> Blood world when modified */
    if (g_ecs.sys_dirty) {
        g_ecs.sys_dirty = false;
        if (ctx->host && ctx->host->world_handle != 0u) {
            bool paused = (g_ecs.sys.flags & 1u) != 0u;
            uint32_t mask = paused ? 0u : g_ecs.sys.enable_mask;
            (void)bow_ed_set_ctrl(ctx->host->world_handle, mask,
                                  paused ? 0.0f : g_ecs.sys.time_scale,
                                  g_ecs.sys.step_once_mask);
        }
        g_ecs.sys.step_once_mask = 0u;
    }
}

bool ed_ws_ecs_handle_key(EdWsCtx *ctx, uint16_t key, uint32_t mods) {
    if (mods == ED_MOD_NONE) {
        if (key == ED_KEY_F5) { g_ecs.sys.flags ^= 1u; g_ecs.sys_dirty = true; return true; }
        if (key == ED_KEY_F6) { g_ecs.sys.step_once_mask = 0xFFFFFFFFu; g_ecs.sys_dirty = true; return true; }
        if (key == ED_KEY_F7) { g_ecs.sys.flags ^= 2u; g_ecs.sys_dirty = true; return true; }
        if (key == ED_KEY_F8) {
            EdMode m = ed_core_get_mode();
            ed_core_set_mode(m == ED_MODE_SIM ? ED_MODE_EDIT : ED_MODE_SIM);
            return true;
        }
        if (key == ED_KEY_F && ctx) { ecs_focus_selected(ctx); return true; }
        if ((key == ED_KEY_DELETE || key == ED_KEY_BACKSPACE) && ctx) {
            ecs_despawn_selected(ctx);
            return true;
        }
    } else if (mods == ED_MOD_CMD && key == ED_KEY_D && ctx) {
        ecs_clone_selected_cpu(ctx);
        return true;
    } else if (mods == ED_MOD_OPT) {
        static const uint16_t kNumKeys[7] = {
            ED_KEY_1, ED_KEY_2, ED_KEY_3, ED_KEY_4, ED_KEY_5, ED_KEY_6, ED_KEY_7
        };
        for (uint32_t i = 0; i < 7u; ++i) {
            if (key == kNumKeys[i]) {
                g_ecs.sys.overlay_mask ^= (1u << i);
                return true;
            }
        }
        if (key == ED_KEY_8) {
            g_ecs.sys.debug_view = (g_ecs.sys.debug_view + 1u) % 9u;
            if (ctx && ctx->host && ctx->host->set_debug_view) {
                ctx->host->set_debug_view(ctx->host->user, g_ecs.sys.debug_view);
            }
            return true;
        }
    }
    return false;
}

bool ed_ws_ecs_get_inspect_req(EdHordeInspectReq *out_req) {
    if (!out_req) return false;
    if (!g_ecs.active && g_ecs.pending_pick_seq == 0u && g_ecs.watch_count == 0u) {
        return false;
    }
    memset(out_req, 0, sizeof(*out_req));
    if (g_ecs.pending_pick_seq != 0u) {
        out_req->ro_x = g_ecs.pending_ray.o[0];
        out_req->ro_y = g_ecs.pending_ray.o[1];
        out_req->ro_z = g_ecs.pending_ray.o[2];
        out_req->t_max = g_ecs.pending_t_max;
        out_req->rd_x = g_ecs.pending_ray.d[0];
        out_req->rd_y = g_ecs.pending_ray.d[1];
        out_req->rd_z = g_ecs.pending_ray.d[2];
        out_req->pad_r = 0.008f; /* ~0.45 deg pixel-cone assist for distant swarm */
        out_req->pick_seq = g_ecs.pending_pick_seq;
        g_ecs.pending_pick_seq = 0u;
    }
    out_req->watch_count = g_ecs.watch_count;
    for (uint32_t i = 0; i < ED_MAX_WATCH; ++i) {
        out_req->watch_slots[i] = g_ecs.watch_slots[i];
    }
    return true;
}

void ed_ws_ecs_push_inspect_out(const EdHordeInspectOut *out) {
    if (!out) return;
    g_ecs.last_out = *out;
    g_ecs.has_out  = true;
    if (g_ecs.watch_count > 0u) g_ecs.outliner_dirty = true;

    if (out->pick_seq != 0u && out->pick_seq == g_ecs.inflight_pick_seq) {
        g_ecs.inflight_pick_seq = 0u;
        if (out->best_key != ED_PICK_KEY_NONE) {
            uint32_t slot = ED_PICK_SLOT(out->best_key);
            float t = (out->hit_t >= 0.0f)
                    ? out->hit_t
                    : ((float)ED_PICK_T14(out->best_key) * (ED_FAR_Z / 16382.0f));
            if (t < g_ecs.inflight_cpu_t) {
                g_ecs.sel_gpu_slot = slot;
                g_ecs.sel_gpu_gen  = out->hit_gen;
                g_ecs.pending_sel_gpu = true;
                ecs_watch_set_primary(slot);
                ecs_log_local(out->frame_tick, 6u, slot, out->hit_gen,
                              out->hit_x, out->hit_y, out->hit_z, t);
            }
        }
    }
}

void ed_ws_ecs_push_event(const EdEventLogItem *ev) {
    if (!ev || g_ecs.ev_paused) return;
    g_ecs.events[g_ecs.ev_head] = *ev;
    g_ecs.ev_head = (g_ecs.ev_head + 1u) % ED_EVENT_TAIL_CAP;
    if (g_ecs.ev_count < ED_EVENT_TAIL_CAP) g_ecs.ev_count++;
}

uint32_t ed_ws_ecs_get_overlay_mask(void) {
    return g_ecs.sys.overlay_mask;
}

void ed_ws_ecs_get_sys_control(EdSysControl *out) {
    if (!out) return;
    *out = g_ecs.sys;
}