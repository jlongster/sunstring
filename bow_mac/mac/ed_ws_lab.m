/*
 * bow Wave 8 — Playground Creature Lab Workspace (Cmd+3)
 *
 * Implements:
 *   - Isolated lit 3D Studio/Arena Stage (128 m diameter AA-grid diorama disc,
 *     ED_LAB_DISC_RADIUS_M = 64 m) OR In-World toggle
 *   - 3 lighting presets: Golden-Hour / Neutral (18% grey) / Dark-Studio
 *   - Turntable toggle (T) + speed slider
 *   - 8-archetype roster (5 core + dawn_sentinel, dawn_stag, rift_archon) with
 *     BCR/PROC badge, tri/vert/bone counts read from creatures.bcr header
 *   - Hero + Pack Mode: 1 / 10 / 100 / 500 / 2,000 live pack (Vogel spiral,
 *     optional Mix) + 2-faction Ally-vs-Horde skirmish toggle!
 *   - Draggable 3D Player Lure & draggable Test Platform (+ up to 4 obstacles)
 *   - Live sliders for every HordeArchSpec & HordeArchVisual stat (HP, speed
 *     min/max, scale, radius, height, weakpoint y/r, crit mult, armor mult,
 *     mass_inv, blast radius, hover_y, flying, hgrid_tier, score, head_part,
 *     spawn_weight, anim speed, tint RGBA, emissive, roughness bias, rim) with
 *     ED_DOM_CREATURE undo/redo and live host->upload_arch_specs
 *   - Instant Action Buttons: Force Idle/Run/Attack/Hit/Fuse/Dying,
 *     Break Spire 1/2/3 (+ Restore), Solar Blast, Vortex,
 *     Fire Test Arrow [Body / Weakpoint] (w/ arrow kind), Jump In & Shoot (P)
 *   - Overlays: skeleton, wireframe, hitbox capsule, weakpoint sphere (cyan
 *     head_r + magenta head_bone drift dot), velocity, LOD0/1/2/3 force-selector,
 *     range rings, grid, tri/vert/bone/BCR badge
 *   - 1-click "Edit Rig & Anim ->" (Cmd+E) jumping straight to Cmd+4 Animate
 *   - Atomic Save/Load of bow/assets/creatures/specs.json (Cmd+S)
 *
 * Zero 3-lane vectors in structs. No dependency on game_abi.h or audio_abi.h.
 */

#import <Foundation/Foundation.h>

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "ed_core.h"
#include "ed_bow_tuner.h"
#include "ed_graph.h"
#include "creature_pack.h"
#include "enemy_meshes.h"

void ed_ws_lab_open_bow_tuner(void);
EdBowTuner *ed_ws_lab_get_bow_tuner(void);

/* -------------------------------------------------------------------------- */
/* Constants (mirrors shaders/lab_stage.metal EdLabStageGpu.flags)             */
/* -------------------------------------------------------------------------- */

#define LAB_STAGE_F_TURNTABLE   (1u << 0)
#define LAB_STAGE_F_SHOW_GRID   (1u << 1)
#define LAB_STAGE_F_SHOW_LURE   (1u << 2)
#define LAB_STAGE_F_SHOW_RINGS  (1u << 3)
#define LAB_STAGE_F_HAS_SHADOW  (1u << 4)
#define LAB_STAGE_F_HAS_AO      (1u << 5)
#define LAB_STAGE_F_SKIRMISH    (1u << 6)
#define LAB_STAGE_F_WIREFRAME   (1u << 7)
#define LAB_STAGE_LOD_SHIFT     8u /* bits 8..10: 0=auto, 1..4=LOD0..3 */

#define LAB_PI                  3.14159265358979323846f
#define LAB_DEG2RAD             (LAB_PI / 180.0f)
#define LAB_GOLDEN_ANGLE        2.39996322972865332f
#define LAB_HERO_SLOT           0u
#define LAB_PACK_PRESET_COUNT   5

static const char *const kLabArchKeys[ED_MAX_ARCHES] = {
    "ash_wolf", "wendigo", "wyvern", "blight_beetle",
    "behemoth", "dawn_sentinel", "dawn_stag", "rift_archon"
};

static const char *const kLabArchLabels[ED_MAX_ARCHES] = {
    "Ash Wolf", "Wendigo", "Wyvern", "Blight Beetle",
    "Behemoth", "Dawn Sentinel", "Dawn Stag", "Rift Archon"
};

static const bool kLabArchIsAlly[ED_MAX_ARCHES] = {
    false, false, false, false, false, true, true, false
};

static const uint32_t kPackCounts[LAB_PACK_PRESET_COUNT] = {
    1u, 10u, 100u, 500u, 2000u
};

static const char *const kPackLabels[LAB_PACK_PRESET_COUNT] = {
    "1", "10", "100", "500", "2k"
};

static const char *const kLightLabels[3] = {
    "Golden", "Neutral", "Dark"
};

static const char *const kLodLabels[5] = {
    "Auto", "L0", "L1", "L2", "L3"
};

static const char *const kHgridLabels[4] = {
    "L0 (1m)", "L1 (2m)", "L2 (8m)", "AIR (4m)"
};

static const char *const kArrowKindLabels[ARROW_KIND_COUNT] = {
    "Pierce", "Solar", "Vortex", "Volley"
};

/* -------------------------------------------------------------------------- */
/* Internal Types (zero 3-lane vectors)                                       */
/* -------------------------------------------------------------------------- */

typedef struct LabObstacle {
    float pos[4];  /* xyz = base center, w = radius */
    float ext[4];  /* x = half_x, y = height, z = half_z, w = 0:pillar, 1:platform */
    bool  enabled;
    uint8_t pad0, pad1, pad2;
} LabObstacle;

typedef struct LabArchUndoBlob {
    uint32_t        arch;
    uint32_t        pad0;
    HordeArchSpec   spec;
    HordeArchVisual vis;
} LabArchUndoBlob;

typedef struct LabState {
    bool initialized;
    bool active;
    bool studio_mode;
    bool jump_in;
    bool turntable;
    float turntable_deg_s;
    float hero_yaw;

    uint32_t sel_arch;
    int      light_preset;   /* 0=Golden, 1=Neutral, 2=Dark */
    int      pack_idx;       /* 0..4 -> 1/10/100/500/2000 */
    bool     mix_pack;
    bool     skirmish;       /* 2-faction Ally-vs-Horde */
    bool     apply_to_pack;
    uint32_t spawned_count;
    uint32_t spawn_gen;
    uint32_t hero_part_mask; /* 0xFF = all intact; spires 1..3 = bits 2,3,4 */
    uint32_t hero_state;
    uint32_t hero_prev_state;
    float    hero_state_timer_s;
    int      bottom_tab;     /* 0=Actions, 1=AI FSM Graph, 2=Bow Tuner */
    bool     bow_expand_req;
    float    saved_bottom_h;
    int      force_lod;      /* 0=Auto, 1..4=LOD0..3 */
    int      arrow_kind;     /* ARROW_KIND_* */

    /* Draggable Player Lure & Test Platform / Obstacles */
    bool        lure_on;
    float       lure_pos_r[4]; /* xyz, w = radius */
    LabObstacle obs[ED_MAX_LAB_OBSTACLES];
    uint32_t    obs_count;
    int         sel_obs;

    /* Overlays */
    bool ov_skeleton;
    bool ov_wireframe;
    bool ov_capsule;
    bool ov_weakpoint;
    bool ov_velocity;
    bool ov_grid;
    bool ov_rings;

    /* Brief 3D test-arrow tracer */
    float tracer_a[4];
    float tracer_b[4];
    float tracer_ttl;
    bool  tracer_crit;

    /* BCR1 header metadata snapshot (read-only) */
    BcrArchMeta bcr_meta[ED_MAX_ARCHES];
    bool        bcr_present[ED_MAX_ARCHES];
    bool        bcr_loaded;
    char        bcr_path[512];

    /* Defaults for Reset & undo drag snapshot */
    HordeArchSpec   def_specs[ED_MAX_ARCHES];
    HordeArchVisual def_vis[ED_MAX_ARCHES];
    bool            defaults_ready;
    bool            undo_dragging;
    LabArchUndoBlob undo_before;

    /* Cached host pointer for undo callback */
    EdHostBridge *last_host;
} LabState;

static LabState   g_lab;
static EdGraph    g_lab_ai_graph;
static bool       g_lab_ai_graph_inited;
static EdBowTuner g_lab_bow_tuner;
static bool       g_lab_bow_tuner_inited;

static void lab_ensure_bow_tuner(const EdHostBridge *host) {
    if (g_lab_bow_tuner_inited) return;
    char path[ED_BOW_PATH_MAX];
    const char *path_arg = NULL;
    if (host && host->assets_dir && host->assets_dir[0]) {
        snprintf(path, sizeof(path), "%s/bow_tuning.json", host->assets_dir);
        path_arg = path;
    }
    ed_bow_tuner_init(&g_lab_bow_tuner, path_arg);
    if (g_lab_bow_tuner.file_path[0]) {
        char rp[1024];
        ed_core_resolve_read_path(g_lab_bow_tuner.file_path, rp, sizeof(rp));
        NSString *ns = [NSString stringWithUTF8String:rp];
        if (ns && [[NSFileManager defaultManager] fileExistsAtPath:ns]) {
            (void)ed_bow_tuner_load(&g_lab_bow_tuner, NULL);
        }
    }
    g_lab_bow_tuner_inited = true;
}

/* -------------------------------------------------------------------------- */
/* Helpers: Defaults, BCR1 Header Read, Lighting & Stage GPU                  */
/* -------------------------------------------------------------------------- */

static float lab_clampf(float v, float lo, float hi) {
    if (!isfinite(v)) return lo;
    return v < lo ? lo : (v > hi ? hi : v);
}

static void lab_recompute_cdf(HordeArchVisual vis[ED_MAX_ARCHES]) {
    float sum = 0.0f;
    for (uint32_t i = 0; i < ED_MAX_ARCHES; ++i) {
        if (!isfinite(vis[i].spawn_weight) || vis[i].spawn_weight < 0.0f) vis[i].spawn_weight = 0.0f;
        sum += vis[i].spawn_weight;
    }
    float acc = 0.0f;
    for (uint32_t i = 0; i < ED_MAX_ARCHES; ++i) {
        acc += vis[i].spawn_weight;
        vis[i].spawn_cdf = (sum > 1e-5f) ? (acc / sum) : ((float)(i + 1u) / (float)ED_MAX_ARCHES);
    }
}

static void lab_fill_defaults(HordeArchSpec specs[ED_MAX_ARCHES], HordeArchVisual vis[ED_MAX_ARCHES]) {
    memset(specs, 0, sizeof(HordeArchSpec) * ED_MAX_ARCHES);
    memset(vis, 0, sizeof(HordeArchVisual) * ED_MAX_ARCHES);

    /* Core 5 archetypes from enemy_meshes.h */
    enemy_default_arch_specs(specs);

    /* 3 Wave 8 additions (Dawn Sentinel, Dawn Stag, Rift Archon) */
    specs[ED_ARCH_DAWN_SENTINEL] = (HordeArchSpec){
        0.55f, 2.35f, 1.95f, 0.24f, 6.5f, 8.2f, 240, 2.5f,
        0.45f, 0.0f, 0u, HGRID_TIER_L1, 0u, 0.0f, 0.65f, 1u
    };
    specs[ED_ARCH_DAWN_STAG] = (HordeArchSpec){
        0.70f, 2.10f, 1.80f, 0.28f, 10.5f, 13.5f, 180, 2.5f,
        0.55f, 0.0f, 0u, HGRID_TIER_L1, 0u, 0.0f, 0.85f, 1u
    };
    specs[ED_ARCH_RIFT_ARCHON] = (HordeArchSpec){
        1.65f, 5.20f, 3.60f, 0.52f, 5.0f, 7.0f, 1200, 3.5f,
        0.12f, 18.0f, 1u, HGRID_TIER_AIR, 500u, 4.5f, 0.40f, 1u
    };

    static const float kWeights[ED_MAX_ARCHES] = {
        0.52f, 0.22f, 0.10f, 0.11f, 0.05f, 0.0f, 0.0f, 0.0f
    };
    for (uint32_t i = 0; i < ED_MAX_ARCHES; ++i) {
        vis[i] = (HordeArchVisual){
            .tint_r = 1.0f, .tint_g = 1.0f, .tint_b = 1.0f, .tint_amt = 0.0f,
            .emissive_mul = 1.0f, .rough_bias = 0.0f, .rim_mul = 1.0f, .anim_speed = 1.0f,
            .base_scale = 1.0f, .spawn_weight = kWeights[i], .spawn_cdf = 0.0f, .pad0 = 0.0f
        };
    }
    lab_recompute_cdf(vis);
}

static void lab_probe_bcr_header(const EdHostBridge *host) {
    memset(g_lab.bcr_present, 0, sizeof(g_lab.bcr_present));
    memset(g_lab.bcr_meta, 0, sizeof(g_lab.bcr_meta));
    g_lab.bcr_loaded = false;
    g_lab.bcr_path[0] = '\0';

    char candidates[3][512];
    int nc = 0;
    if (host && host->creatures_path && host->creatures_path[0]) {
        snprintf(candidates[nc++], 512, "%s", host->creatures_path);
    }
    if (host && host->build_dir && host->build_dir[0]) {
        snprintf(candidates[nc++], 512, "%s/creatures.bcr", host->build_dir);
    }
    if (host && host->assets_dir && host->assets_dir[0]) {
        snprintf(candidates[nc++], 512, "%s/creatures.bcr", host->assets_dir);
    }

    for (int i = 0; i < nc; ++i) {
        FILE *fp = fopen(candidates[i], "rb");
        if (!fp) continue;
        BcrHeader hdr;
        if (fread(&hdr, sizeof(hdr), 1, fp) == 1 &&
            hdr.magic == BCR_MAGIC && hdr.version == BCR_VERSION &&
            hdr.arch_count > 0u && hdr.arch_count <= ED_MAX_ARCHES) {
            size_t got = fread(g_lab.bcr_meta, sizeof(BcrArchMeta), hdr.arch_count, fp);
            if (got == hdr.arch_count) {
                for (uint32_t a = 0; a < hdr.arch_count; ++a) {
                    g_lab.bcr_present[a] = (g_lab.bcr_meta[a].present != 0u);
                }
                g_lab.bcr_loaded = true;
                snprintf(g_lab.bcr_path, sizeof(g_lab.bcr_path), "%s", candidates[i]);
                fclose(fp);
                return;
            }
        }
        fclose(fp);
    }
}

static void lab_ensure_doc_specs(EdDocument *doc) {
    if (!g_lab.defaults_ready) {
        lab_fill_defaults(g_lab.def_specs, g_lab.def_vis);
        if (g_lab.bcr_loaded) {
            creature_pack_apply_arch_specs(g_lab.bcr_meta, g_lab.def_specs);
        }
        g_lab.defaults_ready = true;
    }
    if (!doc) return;
    for (uint32_t a = 0; a < ED_MAX_ARCHES; ++a) {
        if (doc->arch_specs[a].radius <= 0.0f || doc->arch_specs[a].hp <= 0) {
            doc->arch_specs[a] = g_lab.def_specs[a];
        }
        if (doc->arch_visuals[a].base_scale <= 0.0f) {
            doc->arch_visuals[a] = g_lab.def_vis[a];
        }
        if (g_lab.bcr_present[a]) {
            doc->arch_present_mask |= (1u << a);
        }
    }
    lab_recompute_cdf(doc->arch_visuals);
}

static void lab_upload_specs(EdHostBridge *host, const EdDocument *doc) {
    if (host && host->upload_arch_specs && doc) {
        host->upload_arch_specs(host->user, doc->arch_specs, doc->arch_visuals, ED_MAX_ARCHES);
    }
}

static void lab_build_light_env(int preset, HordeLightEnv *env, float out_sun_dir_int[4]) {
    float el_deg = 24.0f, az_deg = 38.0f, inten = 1.0f;
    memset(env, 0, sizeof(*env));
    if (preset == 0) {
        /* Golden Hour */
        el_deg = 24.0f; az_deg = 38.0f; inten = 1.0f;
        *env = (HordeLightEnv){
            3.25f, 1.98f, 0.92f, 0.0f,
            0.38f, 0.48f, 0.78f, 1.0f,
            0.22f, 0.16f, 0.11f, 0.15f,
            0.24f, 0.44f, 0.92f, 0.22f
        };
    } else if (preset == 1) {
        /* Neutral 18% mid-grey */
        el_deg = 48.0f; az_deg = 30.0f; inten = 1.0f;
        *env = (HordeLightEnv){
            2.40f, 2.38f, 2.32f, 0.0f,
            0.62f, 0.65f, 0.70f, 1.0f,
            0.28f, 0.28f, 0.28f, 0.0f,
            0.45f, 0.48f, 0.52f, 0.18f
        };
    } else {
        /* Dark Studio (#0D0F14) */
        el_deg = 36.0f; az_deg = -45.0f; inten = 1.0f;
        *env = (HordeLightEnv){
            2.10f, 2.25f, 2.60f, 0.0f,
            0.10f, 0.12f, 0.18f, 0.85f,
            0.04f, 0.04f, 0.06f, 0.0f,
            0.85f, 0.95f, 1.35f, 0.04f
        };
    }
    float el = el_deg * LAB_DEG2RAD;
    float az = az_deg * LAB_DEG2RAD;
    out_sun_dir_int[0] = cosf(el) * sinf(az);
    out_sun_dir_int[1] = sinf(el);
    out_sun_dir_int[2] = cosf(el) * cosf(az);
    out_sun_dir_int[3] = inten;
}

static void lab_sync_stage(EdWsCtx *ctx, bool active) {
    if (!ctx || !ctx->host || !ctx->host->set_lab_active) return;
    HordeLightEnv env;
    EdLabStageGpu st;
    memset(&st, 0, sizeof(st));
    lab_build_light_env(g_lab.light_preset, &env, st.sun_dir_int);

    if (ctx->gframe) {
        memcpy(st.view_proj, ctx->gframe->view_proj, sizeof(st.view_proj));
    }
    if (g_lab.lure_on) {
        memcpy(st.lure_pos_r, g_lab.lure_pos_r, sizeof(st.lure_pos_r));
    }
    st.disc_params[0] = ED_LAB_DISC_RADIUS_M;
    st.disc_params[1] = 1.0f; /* minor 1 m */
    st.disc_params[2] = 5.0f; /* major 5 m */
    st.disc_params[3] = env.bg_luma;
    st.light_preset   = (uint32_t)g_lab.light_preset;
    st.obstacle_count = g_lab.obs_count;

    uint32_t flags = LAB_STAGE_F_HAS_SHADOW | LAB_STAGE_F_HAS_AO;
    if (g_lab.turntable)    flags |= LAB_STAGE_F_TURNTABLE;
    if (g_lab.ov_grid)      flags |= LAB_STAGE_F_SHOW_GRID;
    if (g_lab.lure_on)      flags |= LAB_STAGE_F_SHOW_LURE;
    if (g_lab.ov_rings)     flags |= LAB_STAGE_F_SHOW_RINGS;
    if (g_lab.skirmish)     flags |= LAB_STAGE_F_SKIRMISH;
    if (g_lab.ov_wireframe) flags |= LAB_STAGE_F_WIREFRAME;
    flags |= (((uint32_t)g_lab.force_lod & 0x7u) << LAB_STAGE_LOD_SHIFT);
    st.flags = flags;

    ctx->host->set_lab_active(ctx->host->user, active, g_lab.studio_mode, &env, &st);
}

/* -------------------------------------------------------------------------- */
/* Undo / Redo (ED_DOM_CREATURE)                                              */
/* -------------------------------------------------------------------------- */

static void lab_undo_apply(void *user, const EdUndoEntry *e,
                           const void *payload, uint32_t len, bool is_redo) {
    (void)user; (void)e; (void)is_redo;
    if (!payload || len < sizeof(LabArchUndoBlob)) return;
    const LabArchUndoBlob *b = (const LabArchUndoBlob *)payload;
    if (b->arch >= ED_MAX_ARCHES) return;
    EdDocument *doc = ed_core_get_doc();
    if (!doc) return;
    doc->arch_specs[b->arch]   = b->spec;
    doc->arch_visuals[b->arch] = b->vis;
    lab_recompute_cdf(doc->arch_visuals);
    lab_upload_specs(g_lab.last_host, doc);
}

static void lab_track_edit(EdHostBridge *host, EdDocument *doc, uint32_t arch,
                           uint32_t ev, const char *label, const LabArchUndoBlob *pre) {
    if (ev & ED_EDIT_STARTED) {
        g_lab.undo_dragging = true;
        g_lab.undo_before = *pre;
    }
    if (ev & ED_EDIT_CHANGED) {
        if (doc->arch_specs[arch].speed_max < doc->arch_specs[arch].speed_min) {
            doc->arch_specs[arch].speed_max = doc->arch_specs[arch].speed_min;
        }
        lab_recompute_cdf(doc->arch_visuals);
        lab_upload_specs(host, doc);
    }
    if (ev & ED_EDIT_CANCELLED) {
        if (g_lab.undo_dragging && g_lab.undo_before.arch == arch) {
            doc->arch_specs[arch]   = g_lab.undo_before.spec;
            doc->arch_visuals[arch] = g_lab.undo_before.vis;
            lab_recompute_cdf(doc->arch_visuals);
            lab_upload_specs(host, doc);
        }
        g_lab.undo_dragging = false;
    } else if (ev & ED_EDIT_COMMITTED) {
        LabArchUndoBlob after = { arch, 0u, doc->arch_specs[arch], doc->arch_visuals[arch] };
        const LabArchUndoBlob *bef = (g_lab.undo_dragging && g_lab.undo_before.arch == arch)
                                   ? &g_lab.undo_before : pre;
        if (memcmp(bef, &after, sizeof(after)) != 0) {
            (void)ed_undo_push(ED_DOM_CREATURE, ED_OP_MODIFY, label,
                               (uint64_t)(arch + 1u), 0ull, 0u,
                               bef, (uint32_t)sizeof(*bef),
                               &after, (uint32_t)sizeof(after));
        }
        g_lab.undo_dragging = false;
    }
}

/* -------------------------------------------------------------------------- */
/* Spawning (Hero + Vogel-Spiral Pack + 2-Faction Skirmish) & Actions         */
/* -------------------------------------------------------------------------- */

static uint32_t lab_pack_spawn_arg(uint32_t arch, uint32_t squad, uint32_t state,
                                   float scale, uint32_t seed) {
    uint32_t sq8 = (uint32_t)lab_clampf(scale * 128.0f + 0.5f, 32.0f, 255.0f);
    return (arch & 0x7u)
         | ((squad & 0x3Fu) << 3u)
         | ((state & 0xFu) << 9u)
         | ((sq8 & 0xFFu) << 13u)
         | ((seed & 0x7FFu) << 21u);
}

static uint32_t lab_pack_meta_arg(uint32_t state, uint32_t squad, uint32_t pmask, uint32_t mbits) {
    return (state & 0xFu)
         | ((squad & 0x3Fu) << 4u)
         | ((pmask & 0xFFu) << 10u)
         | ((mbits & 0x3FFFu) << 18u);
}

static void lab_respawn_pack(EdWsCtx *ctx) {
    if (!ctx || !ctx->host || !ctx->host->push_horde_delta) return;
    uint32_t count = kPackCounts[g_lab.pack_idx];
    if (count > HORDE_MAX_DELTAS - 2u) count = HORDE_MAX_DELTAS - 2u;

    /* Clear existing lab horde cleanly */
    HordeDeltaCmd clr = { DELTA_OP_CLEAR_ALL, 0u, 0u, 0u, 0, 0, 0, 0 };
    ctx->host->push_horde_delta(ctx->host->user, &clr);

    g_lab.spawn_gen = (g_lab.spawn_gen + 1u);
    if (g_lab.spawn_gen == 0u) g_lab.spawn_gen = 1u;
    g_lab.hero_part_mask = 0xFFu;
    g_lab.hero_state = (count == 1u) ? AI_STATE_IDLE : AI_STATE_CHASE;

    float origin_x = 0.0f, origin_z = 0.0f;
    if (!g_lab.studio_mode && ctx->host->frame) {
        origin_x = ctx->host->frame->player_x;
        origin_z = ctx->host->frame->player_z - 12.0f;
    }

    const HordeArchSpec *specs = ctx->doc ? ctx->doc->arch_specs : g_lab.def_specs;
    const HordeArchVisual *vis = ctx->doc ? ctx->doc->arch_visuals : g_lab.def_vis;

    for (uint32_t i = 0; i < count; ++i) {
        uint32_t arch = g_lab.sel_arch;
        uint32_t squad = 0u;
        float x = origin_x, z = origin_z, yaw = g_lab.hero_yaw;

        if (g_lab.skirmish && count > 1u) {
            /* 2-faction Ally (x < 0, squad 1) vs Horde (x > 0, squad 2) */
            bool is_ally = (i & 1u) == 0u;
            uint32_t k = i >> 1u;
            uint32_t cols = (uint32_t)fmaxf(1.0f, sqrtf((float)(count >> 1u)));
            uint32_t row = k / cols;
            uint32_t col = k % cols;
            float spacing = 2.4f;
            float z_off = ((float)col - 0.5f * (float)(cols - 1u)) * spacing;
            float x_off = 6.0f + (float)row * spacing;
            if (is_ally) {
                arch = (k & 1u) ? ED_ARCH_DAWN_STAG : ED_ARCH_DAWN_SENTINEL;
                squad = 1u;
                x = origin_x - fminf(x_off, ED_LAB_DISC_RADIUS_M - 6.0f);
                yaw = 0.5f * LAB_PI; /* face +X */
            } else {
                arch = g_lab.mix_pack ? (k % HORDE_ARCH_COUNT) : g_lab.sel_arch;
                squad = 2u;
                x = origin_x + fminf(x_off, ED_LAB_DISC_RADIUS_M - 6.0f);
                yaw = -0.5f * LAB_PI; /* face -X */
            }
            z = origin_z + lab_clampf(z_off, -48.0f, 48.0f);
        } else if (i > 0u) {
            /* Vogel spiral around hero at (0, 0) */
            if (g_lab.mix_pack) arch = i % HORDE_ARCH_COUNT;
            float step_r = fmaxf(specs[arch].radius * 2.6f, 1.35f);
            float r = fminf(2.6f + step_r * sqrtf((float)i), ED_LAB_DISC_RADIUS_M - 4.0f);
            float a = (float)i * LAB_GOLDEN_ANGLE;
            x = origin_x + cosf(a) * r;
            z = origin_z + sinf(a) * r;
            yaw = atan2f(g_lab.lure_pos_r[0] - x, g_lab.lure_pos_r[2] - z);
            squad = i & 0x3Fu;
        }

        float sc = (vis[arch].base_scale > 0.05f) ? vis[arch].base_scale : 1.0f;
        float y = g_lab.studio_mode ? (specs[arch].is_flying ? fminf(specs[arch].hover_y, 3.5f) : specs[arch].hover_y)
                                    : -1000.0f; /* snap to terrain in-world */
        HordeDeltaCmd cmd = {
            .op   = DELTA_OP_SPAWN,
            .slot = i,
            .gen  = g_lab.spawn_gen,
            .arg  = lab_pack_spawn_arg(arch, squad, g_lab.hero_state, sc, (i * 2654435761u) >> 21u),
            .px   = x, .py = y, .pz = z, .pw = yaw
        };
        ctx->host->push_horde_delta(ctx->host->user, &cmd);
    }
    g_lab.spawned_count = count;
}

static void lab_force_state(EdWsCtx *ctx, uint32_t state) {
    if (state != g_lab.hero_state) {
        g_lab.hero_prev_state = g_lab.hero_state;
        g_lab.hero_state_timer_s = 0.0f;
    }
    g_lab.hero_state = state;
    if (!ctx || !ctx->host || !ctx->host->push_horde_delta) return;
    uint32_t n = g_lab.apply_to_pack ? g_lab.spawned_count : 1u;
    if (n == 0u) n = 1u;
    if (n > HORDE_MAX_DELTAS) n = HORDE_MAX_DELTAS;
    for (uint32_t i = 0; i < n; ++i) {
        HordeDeltaCmd cmd = {
            DELTA_OP_META, i, 0u,
            lab_pack_meta_arg(state, 0u, g_lab.hero_part_mask,
                              ED_META_BIT_STATE | ED_META_BIT_PRIME_TIMERS),
            0, 0, 0, 0
        };
        ctx->host->push_horde_delta(ctx->host->user, &cmd);
    }
}

static void lab_set_part_mask(EdWsCtx *ctx, uint32_t new_mask) {
    g_lab.hero_part_mask = new_mask & 0xFFu;
    if (!ctx || !ctx->host || !ctx->host->push_horde_delta) return;
    HordeDeltaCmd cmd = {
        DELTA_OP_META, LAB_HERO_SLOT, 0u,
        lab_pack_meta_arg(g_lab.hero_state, 0u, g_lab.hero_part_mask, ED_META_BIT_PART_MASK),
        0, 0, 0, 0
    };
    ctx->host->push_horde_delta(ctx->host->user, &cmd);
}

static void lab_apply_lod_pin(EdWsCtx *ctx) {
    if (!ctx || !ctx->host || !ctx->host->push_horde_delta) return;
    uint32_t pin = (g_lab.force_lod > 0)
                 ? (1u | (((uint32_t)(g_lab.force_lod - 1) & 0x7u) << 1u))
                 : 0u;
    uint32_t n = (g_lab.spawned_count > 0u) ? g_lab.spawned_count : 1u;
    if (n > 512u) n = 512u;
    for (uint32_t i = 0; i < n; ++i) {
        HordeDeltaCmd cmd = {
            DELTA_OP_META, i, 0u,
            lab_pack_meta_arg(g_lab.hero_state, 0u, g_lab.hero_part_mask, ED_META_BIT_LOD_PIN),
            0, 0, 0, (float)pin
        };
        ctx->host->push_horde_delta(ctx->host->user, &cmd);
    }
}

static void lab_fire_arrow(EdWsCtx *ctx, uint32_t kind, bool aim_weakpoint) {
    const HordeArchSpec *sp = ctx->doc ? &ctx->doc->arch_specs[g_lab.sel_arch]
                                       : &g_lab.def_specs[g_lab.sel_arch];
    float sc = (ctx->doc && ctx->doc->arch_visuals[g_lab.sel_arch].base_scale > 0.05f)
             ? ctx->doc->arch_visuals[g_lab.sel_arch].base_scale : 1.0f;
    float base_y = (g_lab.studio_mode && sp->is_flying) ? fminf(sp->hover_y, 3.5f) : sp->hover_y;
    float tgt_y  = base_y + (aim_weakpoint ? (sp->head_y * sc) : (sp->height * sc * 0.5f));
    float hz     = aim_weakpoint ? (horde_arch_head_z(sp->head_part_id) * sc) : 0.0f;
    float orig[4] = { 0.0f, tgt_y + 0.35f, 12.0f, 1.0f };
    float tgt[4]  = { sinf(g_lab.hero_yaw) * hz, tgt_y, cosf(g_lab.hero_yaw) * hz, 1.0f };
    float dx = tgt[0] - orig[0], dy = tgt[1] - orig[1], dz = tgt[2] - orig[2];
    float len = fmaxf(sqrtf(dx*dx + dy*dy + dz*dz), 1e-4f);
    float dir[4] = { dx / len, dy / len, dz / len, 0.0f };

    memcpy(g_lab.tracer_a, orig, sizeof(orig));
    memcpy(g_lab.tracer_b, tgt, sizeof(tgt));
    g_lab.tracer_ttl = 0.65f;
    g_lab.tracer_crit = aim_weakpoint;

    if (ctx->host && ctx->host->fire_test_arrow) {
        ctx->host->fire_test_arrow(ctx->host->user, kind, orig, dir, aim_weakpoint);
    } else if (ctx->host && ctx->host->push_horde_delta) {
        /* Fallback direct delta so hit-react/damage still triggers cleanly */
        uint32_t dmg = aim_weakpoint ? (uint32_t)(100.0f * sp->crit_mult) : 100u;
        uint32_t arg = (dmg & 0xFFFFu) | (DEATH_CAUSE_ARROW << 16u) | (aim_weakpoint ? (1u << 20u) : 0u);
        HordeDeltaCmd cmd = { DELTA_OP_DMG, LAB_HERO_SLOT, 0u, arg, 0.0f, 2.0f, -8.0f, 0.0f };
        ctx->host->push_horde_delta(ctx->host->user, &cmd);
    }
}

static void lab_toggle_jump_in(EdWsCtx *ctx) {
    g_lab.jump_in = !g_lab.jump_in;
    if (g_lab.jump_in) {
        ed_core_set_mode(ED_MODE_PLAY);
        if (ctx && ctx->host && ctx->host->set_cursor_locked) {
            ctx->host->set_cursor_locked(ctx->host->user, true);
        }
        ed_ui_toast(ED_TOAST_INFO, "Jump In & Shoot active (press P or Esc to return)");
    } else {
        ed_core_set_mode(ED_MODE_EDIT);
        if (ctx && ctx->host && ctx->host->set_cursor_locked) {
            ctx->host->set_cursor_locked(ctx->host->user, false);
        }
    }
}

static void lab_open_in_animate(EdWsCtx *ctx) {
    if (ctx && ctx->host) {
        (void)ed_ws_anim_open_arch(ctx->host, g_lab.sel_arch);
    }
    ed_core_set_workspace(ED_WS_ANIMATE);
}

static void lab_focus_hero(EdWsCtx *ctx) {
    if (!ctx || !ctx->cam) return;
    const HordeArchSpec *sp = ctx->doc ? &ctx->doc->arch_specs[g_lab.sel_arch]
                                       : &g_lab.def_specs[g_lab.sel_arch];
    float sc = (ctx->doc && ctx->doc->arch_visuals[g_lab.sel_arch].base_scale > 0.05f)
             ? ctx->doc->arch_visuals[g_lab.sel_arch].base_scale : 1.0f;
    float r = fmaxf(sp->radius * sc, 0.8f);
    float h = fmaxf(sp->height * sc, 1.4f);
    float by = (g_lab.studio_mode && sp->is_flying) ? fminf(sp->hover_y, 3.5f) : sp->hover_y;
    float mn[4] = { -r, by, -r, 1.0f };
    float mx[4] = {  r, by + h,  r, 1.0f };
    ed_gizmo_cam_focus_aabb(ctx->cam, mn, mx);
}

/* -------------------------------------------------------------------------- */
/* Left Dock: Roster, Stage, Pack/Skirmish, Lure/Platform & Overlays          */
/* -------------------------------------------------------------------------- */

static void lab_draw_left_dock(EdWsCtx *ctx) {
    if (ctx->left_pt.w < 60.0f || ctx->left_pt.h < 60.0f) return;
    if (!ed_ui_panel_begin("Creature Lab", ctx->left_pt, true)) return;

    /* Stage & Lighting */
    if (ed_ui_section("Stage & Lighting", true)) {
        ed_ui_row_begin(2, NULL);
        if (ed_ui_chip("Studio 128m", g_lab.studio_mode)) {
            g_lab.studio_mode = true;
            lab_respawn_pack(ctx);
        }
        if (ed_ui_chip("In-World", !g_lab.studio_mode)) {
            g_lab.studio_mode = false;
            lab_respawn_pack(ctx);
        }
        ed_ui_row_end();

        ed_ui_row_begin(3, NULL);
        for (int i = 0; i < 3; ++i) {
            if (ed_ui_chip(kLightLabels[i], g_lab.light_preset == i)) {
                g_lab.light_preset = i;
            }
        }
        ed_ui_row_end();

        (void)ed_ui_toggle("Turntable (T)", &g_lab.turntable);
        if (g_lab.turntable) {
            (void)ed_ui_slider_f32("Turn deg/s", &g_lab.turntable_deg_s, -90.0f, 90.0f, "%.0f", 24.0f);
        }
    }

    /* 8-Archetype Roster */
    if (ed_ui_section("Archetypes (8)", true)) {
        for (uint32_t a = 0; a < ED_MAX_ARCHES; ++a) {
            ed_ui_push_id_u64(0x7000ull + a);
            static const float kRW[2] = { 0.72f, 0.28f };
            ed_ui_row_begin(2, kRW);
            bool sel = (g_lab.sel_arch == a);
            if (ed_ui_chip(kLabArchLabels[a], sel) && !sel) {
                g_lab.sel_arch = a;
                lab_respawn_pack(ctx);
                lab_focus_hero(ctx);
            }
            bool is_bcr = g_lab.bcr_present[a];
            const char *tag = is_bcr ? "BCR" : (kLabArchIsAlly[a] ? "ALLY" : "PROC");
            uint32_t fg = is_bcr ? ED_COL_OK : (kLabArchIsAlly[a] ? ED_COL_GOLD : ED_COL_TEXT_MUTED);
            ed_ui_badge(tag, ED_COL_RAISED, fg);
            ed_ui_row_end();
            ed_ui_pop_id();
        }

        /* Active archetype tri/vert/bone/BCR badge */
        uint32_t a = g_lab.sel_arch;
        uint32_t lod_i = (g_lab.force_lod >= 1 && g_lab.force_lod <= 3) ? (uint32_t)(g_lab.force_lod - 1) : 0u;
        if (g_lab.bcr_present[a]) {
            const BcrArchMeta *m = &g_lab.bcr_meta[a];
            uint32_t tris = m->lods[lod_i].indexCount / 3u;
            uint32_t verts = m->lods[lod_i].vertexCount;
            ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_SECONDARY,
                            "L%u: %ut  %uv  %u/%ub",
                            lod_i, tris, verts, m->bone_count, ED_MAX_BONES);
        } else {
            ed_ui_label("PROC fallback (no .bcr slice)", ED_FONT_MONO, ED_COL_TEXT_MUTED);
        }
    }

    /* Hero + Pack Mode & 2-Faction Skirmish */
    if (ed_ui_section("Hero & Pack Mode", true)) {
        ed_ui_row_begin(LAB_PACK_PRESET_COUNT, NULL);
        for (int i = 0; i < LAB_PACK_PRESET_COUNT; ++i) {
            if (ed_ui_chip(kPackLabels[i], g_lab.pack_idx == i)) {
                g_lab.pack_idx = i;
                lab_respawn_pack(ctx);
            }
        }
        ed_ui_row_end();

        if (ed_ui_toggle("Ally vs Horde Skirmish", &g_lab.skirmish)) {
            if (g_lab.skirmish && g_lab.pack_idx == 0) g_lab.pack_idx = 1; /* >= 10 */
            lab_respawn_pack(ctx);
        }
        if (ed_ui_checkbox("Mix Horde Archetypes", &g_lab.mix_pack)) {
            lab_respawn_pack(ctx);
        }
        if (ed_ui_button("Respawn Pack", ED_BTN_DEFAULT)) {
            lab_respawn_pack(ctx);
        }
    }

    /* Lure & Test Platform */
    if (ed_ui_section("Lure & Test Platform", true)) {
        (void)ed_ui_toggle("Player Lure (drag 3D)", &g_lab.lure_on);
        if (g_lab.lure_on) {
            ed_ui_row_begin(2, NULL);
            (void)ed_ui_drag_f32("Lure X", &g_lab.lure_pos_r[0], 0.2f, -58.0f, 58.0f, "%.1f", 0.0f);
            (void)ed_ui_drag_f32("Lure Z", &g_lab.lure_pos_r[2], 0.2f, -58.0f, 58.0f, "%.1f", 8.0f);
            ed_ui_row_end();
        }
        ed_ui_row_begin(2, NULL);
        if (ed_ui_button("+ Platform", ED_BTN_DEFAULT) && g_lab.obs_count < ED_MAX_LAB_OBSTACLES) {
            uint32_t i = g_lab.obs_count++;
            g_lab.obs[i] = (LabObstacle){
                .pos = { 6.0f + (float)i * 4.5f, 0.0f, 3.0f, 2.0f },
                .ext = { 2.5f, 1.8f, 2.5f, 1.0f },
                .enabled = true
            };
            g_lab.sel_obs = (int)i;
        }
        if (ed_ui_button("- Remove", ED_BTN_GHOST) && g_lab.obs_count > 0u) {
            g_lab.obs_count--;
            if (g_lab.sel_obs >= (int)g_lab.obs_count) g_lab.sel_obs = (int)g_lab.obs_count - 1;
        }
        ed_ui_row_end();
        if (g_lab.obs_count > 0u && g_lab.sel_obs >= 0 && g_lab.sel_obs < (int)g_lab.obs_count) {
            LabObstacle *ob = &g_lab.obs[g_lab.sel_obs];
            ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_MUTED, "Plat #%d (%u/%u)",
                            g_lab.sel_obs + 1, g_lab.obs_count, ED_MAX_LAB_OBSTACLES);
            (void)ed_ui_slider_f32("Plat H", &ob->ext[1], 0.4f, 6.0f, "%.1f m", 1.8f);
            (void)ed_ui_slider_f32("Plat W", &ob->ext[0], 0.8f, 8.0f, "%.1f m", 2.5f);
        }
    }

    /* Overlays & LOD force-selector */
    if (ed_ui_section("Overlays & LOD", true)) {
        ed_ui_row_begin(2, NULL);
        (void)ed_ui_checkbox("Skeleton", &g_lab.ov_skeleton);
        (void)ed_ui_checkbox("Wireframe", &g_lab.ov_wireframe);
        ed_ui_row_end();
        ed_ui_row_begin(2, NULL);
        (void)ed_ui_checkbox("Capsule", &g_lab.ov_capsule);
        (void)ed_ui_checkbox("Weakpoint", &g_lab.ov_weakpoint);
        ed_ui_row_end();
        ed_ui_row_begin(2, NULL);
        (void)ed_ui_checkbox("Velocity", &g_lab.ov_velocity);
        (void)ed_ui_checkbox("Rings", &g_lab.ov_rings);
        ed_ui_row_end();
        (void)ed_ui_checkbox("AA Grid", &g_lab.ov_grid);

        ed_ui_label("Force LOD", ED_FONT_UI_SM, ED_COL_TEXT_SECONDARY);
        ed_ui_row_begin(5, NULL);
        for (int l = 0; l < 5; ++l) {
            if (ed_ui_chip(kLodLabels[l], g_lab.force_lod == l)) {
                g_lab.force_lod = l;
                lab_apply_lod_pin(ctx);
            }
        }
        ed_ui_row_end();
    }

    ed_ui_panel_end();
}

/* -------------------------------------------------------------------------- */
/* Right Dock: Live HordeArchSpec + HordeArchVisual Sliders & Save            */
/* -------------------------------------------------------------------------- */

static void lab_draw_right_dock(EdWsCtx *ctx) {
    if (ctx->right_pt.w < 60.0f || ctx->right_pt.h < 60.0f || !ctx->doc) return;
    if (!ed_ui_panel_begin("Archetype Specs", ctx->right_pt, true)) return;

    uint32_t a = g_lab.sel_arch;
    HordeArchSpec   *sp  = &ctx->doc->arch_specs[a];
    HordeArchVisual *vis = &ctx->doc->arch_visuals[a];
    const HordeArchSpec   *dsp  = &g_lab.def_specs[a];
    const HordeArchVisual *dvis = &g_lab.def_vis[a];

    ed_ui_row_begin(2, NULL);
    ed_ui_label_fmt(ED_FONT_UI_SEMI, ED_COL_TEXT_PRIMARY, "%s%s",
                    kLabArchLabels[a], ed_undo_is_dirty(ED_DOM_CREATURE) ? " *" : "");
    if (ed_ui_button("Edit Rig & Anim ->", ED_BTN_PRIMARY)) {
        lab_open_in_animate(ctx);
    }
    ed_ui_row_end();

    ed_ui_row_begin(2, NULL);
    if (ed_ui_button("Save specs.json", ED_BTN_DEFAULT)) {
        (void)ed_ws_lab_save(ctx->host, ctx->doc, true);
    }
    if (ed_ui_button("Reset Arch", ED_BTN_GHOST)) {
        LabArchUndoBlob pre = { a, 0u, *sp, *vis };
        *sp = *dsp;
        *vis = *dvis;
        lab_track_edit(ctx->host, ctx->doc, a, ED_EDIT_CHANGED | ED_EDIT_COMMITTED, "Reset Arch", &pre);
    }
    ed_ui_row_end();

    ed_ui_separator();

#define LAB_EDIT(call_expr, lbl_str) do { \
    LabArchUndoBlob _pre = { a, 0u, *sp, *vis }; \
    uint32_t _ev = (call_expr); \
    if (_ev != ED_EDIT_NONE) lab_track_edit(ctx->host, ctx->doc, a, _ev, (lbl_str), &_pre); \
} while (0)

    if (ed_ui_section("Combat", true)) {
        LAB_EDIT(ed_ui_slider_i32("HP", &sp->hp, 1, 3000, dsp->hp), "HP");
        LAB_EDIT(ed_ui_slider_f32("Crit Mult", &sp->crit_mult, 1.0f, 6.0f, "%.2fx", dsp->crit_mult), "Crit Mult");
        LAB_EDIT(ed_ui_slider_f32("Armor Mult", &sp->armor_mult, 0.05f, 1.5f, "%.2fx", dsp->armor_mult), "Armor Mult");
        LAB_EDIT(ed_ui_slider_f32("Blast R", &sp->blast_r, 0.0f, 35.0f, "%.1f m", dsp->blast_r), "Blast R");
        int32_t scv = (int32_t)sp->score_val;
        LabArchUndoBlob pre_s = { a, 0u, *sp, *vis };
        uint32_t ev_s = ed_ui_drag_i32("Score", &scv, 5.0f, 0, 5000, (int32_t)dsp->score_val);
        if (ev_s != ED_EDIT_NONE) {
            sp->score_val = (uint32_t)scv;
            lab_track_edit(ctx->host, ctx->doc, a, ev_s, "Score", &pre_s);
        }
    }

    if (ed_ui_section("Motion & Physics", true)) {
        LAB_EDIT(ed_ui_slider_f32("Speed Min", &sp->speed_min, 0.0f, 30.0f, "%.1f m/s", dsp->speed_min), "Speed Min");
        LAB_EDIT(ed_ui_slider_f32("Speed Max", &sp->speed_max, 0.0f, 35.0f, "%.1f m/s", dsp->speed_max), "Speed Max");
        LAB_EDIT(ed_ui_slider_f32("Mass Inv", &sp->mass_inv, 0.01f, 2.5f, "%.2f", dsp->mass_inv), "Mass Inv");
        LAB_EDIT(ed_ui_slider_f32("Hover Y", &sp->hover_y, 0.0f, 28.0f, "%.2f m", dsp->hover_y), "Hover Y");

        bool fly = (sp->is_flying != 0u);
        LabArchUndoBlob pre_f = { a, 0u, *sp, *vis };
        if (ed_ui_toggle("Flying (3D Air)", &fly)) {
            sp->is_flying = fly ? 1u : 0u;
            if (fly) sp->hgrid_tier = HGRID_TIER_AIR;
            lab_track_edit(ctx->host, ctx->doc, a, ED_EDIT_CHANGED | ED_EDIT_COMMITTED, "Flying", &pre_f);
        }
        int tier = (int)(sp->hgrid_tier & 3u);
        LabArchUndoBlob pre_t = { a, 0u, *sp, *vis };
        if (ed_ui_dropdown("HGrid Tier", &tier, kHgridLabels, 4)) {
            sp->hgrid_tier = (uint32_t)tier;
            lab_track_edit(ctx->host, ctx->doc, a, ED_EDIT_CHANGED | ED_EDIT_COMMITTED, "HGrid Tier", &pre_t);
        }
    }

    if (ed_ui_section("Bounds & Weakpoint", true)) {
        LAB_EDIT(ed_ui_slider_f32("Scale", &vis->base_scale, 0.25f, 2.5f, "%.2fx", dvis->base_scale), "Scale");
        LAB_EDIT(ed_ui_slider_f32("Radius", &sp->radius, 0.15f, 4.0f, "%.2f m", dsp->radius), "Radius");
        LAB_EDIT(ed_ui_slider_f32("Height", &sp->height, 0.25f, 10.0f, "%.2f m", dsp->height), "Height");
        LAB_EDIT(ed_ui_slider_f32("Weakpt Y", &sp->head_y, 0.0f, 9.0f, "%.2f m", dsp->head_y), "Weakpt Y");
        float hz_val = horde_arch_head_z(sp->head_part_id);
        LabArchUndoBlob pre_z = { a, 0u, *sp, *vis };
        uint32_t ev_z = ed_ui_slider_f32("Weakpt Z", &hz_val, -4.0f, 4.0f, "%.2f m",
                                         horde_arch_head_z(dsp->head_part_id));
        if (ev_z != ED_EDIT_NONE) {
            sp->head_part_id = horde_arch_pack_head(horde_arch_head_part(sp->head_part_id), hz_val);
            lab_track_edit(ctx->host, ctx->doc, a, ev_z, "Weakpt Z", &pre_z);
        }
        LAB_EDIT(ed_ui_slider_f32("Weakpt R", &sp->head_r, 0.05f, 1.5f, "%.2f m", dsp->head_r), "Weakpt R");
        int32_t hp_id = (int32_t)horde_arch_head_part(sp->head_part_id);
        LabArchUndoBlob pre_p = { a, 0u, *sp, *vis };
        uint32_t ev_p = ed_ui_slider_i32("Head Part", &hp_id, 0, 7,
                                         (int32_t)horde_arch_head_part(dsp->head_part_id));
        if (ev_p != ED_EDIT_NONE) {
            sp->head_part_id = horde_arch_pack_head((uint32_t)hp_id, horde_arch_head_z(sp->head_part_id));
            lab_track_edit(ctx->host, ctx->doc, a, ev_p, "Head Part", &pre_p);
        }
        if (g_lab.bcr_present[a]) {
            const BcrArchMeta *m = &g_lab.bcr_meta[a];
            float dy = m->head_local[1] - sp->head_y;
            float dz = m->head_local[2] - horde_arch_head_z(sp->head_part_id);
            float drift_cm = sqrtf(dy * dy + dz * dz) * 100.0f;
            ed_ui_label_fmt(ED_FONT_MONO, drift_cm > 12.0f ? ED_COL_WARN : ED_COL_TEXT_MUTED,
                            "head_bone #%u drift: %.1f cm", m->head_bone, drift_cm);
        }
    }

    if (ed_ui_section("Look & Animation", true)) {
        LAB_EDIT(ed_ui_slider_f32("Anim Speed", &vis->anim_speed, 0.0f, 3.0f, "%.2fx", dvis->anim_speed), "Anim Speed");
        float rgba[4] = { vis->tint_r, vis->tint_g, vis->tint_b, vis->tint_amt };
        LabArchUndoBlob pre_c = { a, 0u, *sp, *vis };
        uint32_t ev_c = ed_ui_color_edit("Tint (A=amt)", rgba, true);
        if (ev_c != ED_EDIT_NONE) {
            vis->tint_r = rgba[0]; vis->tint_g = rgba[1]; vis->tint_b = rgba[2]; vis->tint_amt = rgba[3];
            lab_track_edit(ctx->host, ctx->doc, a, ev_c, "Tint", &pre_c);
        }
        LAB_EDIT(ed_ui_slider_f32("Emissive", &vis->emissive_mul, 0.0f, 4.0f, "%.2fx", dvis->emissive_mul), "Emissive");
        LAB_EDIT(ed_ui_slider_f32("Roughness", &vis->rough_bias, -0.6f, 0.6f, "%+.2f", dvis->rough_bias), "Roughness");
        LAB_EDIT(ed_ui_slider_f32("Rim", &vis->rim_mul, 0.0f, 3.0f, "%.2fx", dvis->rim_mul), "Rim");
    }

    if (ed_ui_section("Director", false)) {
        LAB_EDIT(ed_ui_slider_f32("Spawn Wt", &vis->spawn_weight, 0.0f, 1.0f, "%.2f", dvis->spawn_weight), "Spawn Wt");
        ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_MUTED, "CDF: %.3f", vis->spawn_cdf);
    }

#undef LAB_EDIT

    ed_ui_panel_end();
}

/* -------------------------------------------------------------------------- */
/* Bottom Dock: Instant Action Strip                                          */
/* -------------------------------------------------------------------------- */

static void lab_draw_bottom_dock(EdWsCtx *ctx) {
    if (ctx->bottom_pt.w < 120.0f || ctx->bottom_pt.h < 50.0f) return;
    bool is_fsm = (g_lab.bottom_tab == 1);
    if (!ed_ui_panel_begin("Action Strip", ctx->bottom_pt, !is_fsm)) return;

    static const char *const kLabBTabs[3] = { "Actions", "AI FSM Graph", "Bow Tuner" };
    int prev_tab = g_lab.bottom_tab;
    g_lab.bottom_tab = ed_ui_tabs("lab_btabs", kLabBTabs, 3, g_lab.bottom_tab);
    if (g_lab.bottom_tab != prev_tab) {
        if (g_lab.bottom_tab == 2) {
            g_lab.bow_expand_req = true;
        } else if (prev_tab == 2 && ctx->dock && g_lab.saved_bottom_h > 0.0f) {
            ctx->dock->bottom_h = g_lab.saved_bottom_h;
            g_lab.saved_bottom_h = 0.0f;
        }
    }
    if (g_lab.bottom_tab == 2) {
        lab_ensure_bow_tuner(ctx->host);
        ed_ui_spacing(4.0f);
        (void)ed_bow_tuner_draw_contents(&g_lab_bow_tuner);
        ed_ui_panel_end();
        return;
    }
    if (g_lab.bottom_tab == 1) {
        if (!g_lab_ai_graph_inited) {
            ed_graph_init(&g_lab_ai_graph);
            g_lab_ai_graph_inited = true;
        }
        EdGraphAiState ais;
        memset(&ais, 0, sizeof(ais));
        ais.active_state  = g_lab.hero_state;
        ais.prev_state    = g_lab.hero_prev_state;
        ais.state_timer_s = g_lab.hero_state_timer_s;
        ais.entity_slot   = LAB_HERO_SLOT;
        ed_ui_spacing(2.0f);
        EdRect gr = ed_ui_avail_rect();
        if (gr.w > 100.0f && gr.h > 48.0f) {
            int32_t forced = ed_graph_draw_ai_fsm(&g_lab_ai_graph, gr, &ais);
            if (forced >= 0 && forced < (int32_t)AI_STATE_COUNT) {
                lab_force_state(ctx, (uint32_t)forced);
            }
        }
        ed_ui_panel_end();
        return;
    }

    /* Row 1: Force State */
    static const struct { const char *lbl; uint32_t st; } kStates[6] = {
        { "Idle",   AI_STATE_IDLE },
        { "Run",    AI_STATE_CHASE },
        { "Attack", AI_STATE_ATTACK },
        { "Hit",    AI_STATE_STAGGER },
        { "Fuse",   AI_STATE_FUSE },
        { "Dying",  AI_STATE_DYING }
    };
    ed_ui_row_begin(7, NULL);
    for (int i = 0; i < 6; ++i) {
        if (ed_ui_chip(kStates[i].lbl, g_lab.hero_state == kStates[i].st)) {
            lab_force_state(ctx, kStates[i].st);
        }
    }
    (void)ed_ui_checkbox("All Pack", &g_lab.apply_to_pack);
    ed_ui_row_end();

    /* Row 2: Break Spire 1/2/3 + Restore + Solar Blast + Vortex */
    ed_ui_row_begin(6, NULL);
    for (uint32_t s = 0; s < 3u; ++s) {
        uint32_t bit = 1u << (s + 2u); /* parts 2, 3, 4 */
        bool intact = (g_lab.hero_part_mask & bit) != 0u;
        char lbl[20];
        snprintf(lbl, sizeof(lbl), "Spire %u %s", s + 1u, intact ? "OK" : "X");
        if (ed_ui_button(lbl, intact ? ED_BTN_DEFAULT : ED_BTN_GHOST)) {
            lab_set_part_mask(ctx, g_lab.hero_part_mask ^ bit);
        }
    }
    if (ed_ui_button("Restore Parts", ED_BTN_GHOST)) {
        lab_set_part_mask(ctx, 0xFFu);
    }
    if (ed_ui_button("Solar Blast", ED_BTN_DANGER)) {
        lab_fire_arrow(ctx, ARROW_KIND_SOLAR, false);
    }
    if (ed_ui_button("Vortex", ED_BTN_DEFAULT)) {
        lab_fire_arrow(ctx, ARROW_KIND_VORTEX, false);
    }
    ed_ui_row_end();

    /* Row 3: Test Arrow (Body / Weakpoint) + Jump In & Shoot */
    static const float kAW[4] = { 0.22f, 0.24f, 0.26f, 0.28f };
    ed_ui_row_begin(4, kAW);
    (void)ed_ui_dropdown("Arrow", &g_lab.arrow_kind, kArrowKindLabels, (int)ARROW_KIND_COUNT);
    if (ed_ui_button("Fire Arrow: Body", ED_BTN_DEFAULT)) {
        lab_fire_arrow(ctx, (uint32_t)g_lab.arrow_kind, false);
    }
    if (ed_ui_button("Fire Arrow: Weakpt", ED_BTN_PRIMARY)) {
        lab_fire_arrow(ctx, (uint32_t)g_lab.arrow_kind, true);
    }
    if (ed_ui_button(g_lab.jump_in ? "Exit Shoot (P)" : "Jump In & Shoot (P)",
                     g_lab.jump_in ? ED_BTN_DANGER : ED_BTN_PRIMARY)) {
        lab_toggle_jump_in(ctx);
    }
    ed_ui_row_end();

    ed_ui_panel_end();
}

/* -------------------------------------------------------------------------- */
/* 3D Overlays, Draggable Lure & Test Platform                                */
/* -------------------------------------------------------------------------- */

static void lab_draw_3d(EdWsCtx *ctx) {
    if (!ctx->gframe) return;
    const float up[4] = { 0.0f, 1.0f, 0.0f, 0.0f };
    const uint32_t a = g_lab.sel_arch;
    const HordeArchSpec *sp = ctx->doc ? &ctx->doc->arch_specs[a] : &g_lab.def_specs[a];
    float sc = (ctx->doc && ctx->doc->arch_visuals[a].base_scale > 0.05f)
             ? ctx->doc->arch_visuals[a].base_scale : 1.0f;
    float base_y = (g_lab.studio_mode && sp->is_flying) ? fminf(sp->hover_y, 3.5f) : sp->hover_y;
    float hero_base[4] = { 0.0f, base_y, 0.0f, 1.0f };

    /* Hero hitbox capsule */
    if (g_lab.ov_capsule && !ctx->game_view) {
        ed_gizmo_capsule(hero_base, sp->radius * sc, sp->height * sc, 0xCC4ADE80u, true);
    }

    /* Cyan head_r weakpoint sphere + magenta head_bone drift dot */
    if (g_lab.ov_weakpoint && !ctx->game_view) {
        float cy = cosf(g_lab.hero_yaw), sy = sinf(g_lab.hero_yaw);
        float hz = horde_arch_head_z(sp->head_part_id) * sc;
        float wp[4] = { sy * hz, base_y + sp->head_y * sc, cy * hz, 1.0f };
        ed_gizmo_sphere(wp, fmaxf(sp->head_r * sc, 0.06f), 0xFF22D3EEu, false);
        if (g_lab.bcr_present[a]) {
            const BcrArchMeta *m = &g_lab.bcr_meta[a];
            float lx = m->head_local[0] * sc;
            float ly = m->head_local[1] * sc;
            float lz = m->head_local[2] * sc;
            float hb[4] = { cy * lx + sy * lz, base_y + ly, -sy * lx + cy * lz, 1.0f };
            ed_gizmo_sphere(hb, 0.065f, 0xFFFF2BD6u, false);
            ed_gizmo_line(wp, hb, 0xFFFF2BD6u, 1.5f, false);
        }
    }

    /* Skeleton proxy overlay (root -> pelvis -> chest -> head + forward axis) */
    if (g_lab.ov_skeleton && !ctx->game_view) {
        float q[4] = { 0.0f, sinf(g_lab.hero_yaw * 0.5f), 0.0f, cosf(g_lab.hero_yaw * 0.5f) };
        ed_gizmo_axes(hero_base, q, 0.8f * sc, false);
        float hz = horde_arch_head_z(sp->head_part_id) * sc;
        float p_mid[4]  = { 0.0f, base_y + sp->height * sc * 0.45f, 0.0f, 1.0f };
        float p_head[4] = { sinf(g_lab.hero_yaw) * hz, base_y + sp->head_y * sc, cosf(g_lab.hero_yaw) * hz, 1.0f };
        ed_gizmo_line(hero_base, p_mid, ED_COL_BONE_C, 2.0f, false);
        ed_gizmo_line(p_mid, p_head, ED_COL_BONE_SEL, 2.0f, false);
        if (g_lab.bcr_present[a]) {
            const BcrArchMeta *m = &g_lab.bcr_meta[a];
            float mn[4] = { m->bounds_min[0]*sc, base_y + m->bounds_min[1]*sc, m->bounds_min[2]*sc, 1.0f };
            float mx[4] = { m->bounds_max[0]*sc, base_y + m->bounds_max[1]*sc, m->bounds_max[2]*sc, 1.0f };
            ed_gizmo_aabb(mn, mx, 0x55CBD5E1u, true);
        }
    }

    /* Velocity / forward heading vector */
    if (g_lab.ov_velocity && !ctx->game_view) {
        float spd = 0.5f * (sp->speed_min + sp->speed_max);
        float len = lab_clampf(spd * 0.25f, 0.6f, 5.0f);
        float p0[4] = { 0.0f, base_y + sp->height * sc * 0.5f, 0.0f, 1.0f };
        float p1[4] = { sinf(g_lab.hero_yaw) * len, p0[1], cosf(g_lab.hero_yaw) * len, 1.0f };
        ed_gizmo_line(p0, p1, ED_COL_VEL_2, 2.0f, false);
    }

    /* Draggable Player Lure beacon */
    if (g_lab.lure_on && !g_lab.jump_in) {
        float lp[4] = { g_lab.lure_pos_r[0], g_lab.lure_pos_r[1] + 1.2f, g_lab.lure_pos_r[2], 1.0f };
        float lb[4] = { g_lab.lure_pos_r[0], g_lab.lure_pos_r[1] + 0.05f, g_lab.lure_pos_r[2], 1.0f };
        ed_gizmo_ring(lb, up, g_lab.lure_pos_r[3], ED_COL_GOLD, 2.0f, true);
        ed_gizmo_line(lb, lp, ED_COL_GOLD, 1.5f, true);
        if (ctx->in) {
            EdGizmoDelta d = ed_gizmo_manipulate_point(0x7AB00001ull, ctx->in, lp, 10.0f,
                                                       ED_COL_GOLD, ctx->allow_vp_hit);
            if (d.events & ED_GEV_CHANGED) {
                g_lab.lure_pos_r[0] = lab_clampf(g_lab.lure_pos_r[0] + d.dpos[0], -58.0f, 58.0f);
                g_lab.lure_pos_r[2] = lab_clampf(g_lab.lure_pos_r[2] + d.dpos[2], -58.0f, 58.0f);
            }
        }
    }

    /* Draggable Test Platforms / Obstacles */
    for (uint32_t i = 0; i < g_lab.obs_count && i < ED_MAX_LAB_OBSTACLES; ++i) {
        LabObstacle *ob = &g_lab.obs[i];
        if (!ob->enabled) continue;
        float mn[4] = { ob->pos[0] - ob->ext[0], ob->pos[1], ob->pos[2] - ob->ext[2], 1.0f };
        float mx[4] = { ob->pos[0] + ob->ext[0], ob->pos[1] + ob->ext[1], ob->pos[2] + ob->ext[2], 1.0f };
        uint32_t col = ((int)i == g_lab.sel_obs) ? ED_COL_ACCENT : 0xAA9AA1B0u;
        ed_gizmo_aabb(mn, mx, col, true);
        if (ctx->in && !g_lab.jump_in) {
            float hp[4] = { ob->pos[0], ob->pos[1] + ob->ext[1], ob->pos[2], 1.0f };
            EdGizmoDelta d = ed_gizmo_manipulate_point(0x7AB00100ull + i, ctx->in, hp, 9.0f,
                                                       col, ctx->allow_vp_hit);
            if (d.events & ED_GEV_STARTED) g_lab.sel_obs = (int)i;
            if (d.events & ED_GEV_CHANGED) {
                ob->pos[0] = lab_clampf(ob->pos[0] + d.dpos[0], -56.0f, 56.0f);
                ob->pos[2] = lab_clampf(ob->pos[2] + d.dpos[2], -56.0f, 56.0f);
            }
        }
    }

    /* 2-faction skirmish divider line */
    if (g_lab.skirmish && !ctx->game_view) {
        float a0[4] = { 0.0f, 0.06f, -40.0f, 1.0f };
        float a1[4] = { 0.0f, 0.06f,  40.0f, 1.0f };
        ed_gizmo_line(a0, a1, ED_COL_GOLD, 1.6f, true);
    }

    /* Brief test-arrow tracer */
    if (g_lab.tracer_ttl > 0.0f) {
        uint32_t tc = g_lab.tracer_crit ? 0xFF22D3EEu : ED_COL_GOLD;
        ed_gizmo_line(g_lab.tracer_a, g_lab.tracer_b, tc, 2.2f, false);
        g_lab.tracer_ttl = fmaxf(0.0f, g_lab.tracer_ttl - ctx->dt);
    }
}

/* -------------------------------------------------------------------------- */
/* Persistence: bow/assets/creatures/specs.json                               */
/* -------------------------------------------------------------------------- */

static void lab_specs_path(const EdHostBridge *host, char *buf, size_t cap) {
    if (host && host->assets_dir && host->assets_dir[0]) {
        snprintf(buf, cap, "%s/creatures/specs.json", host->assets_dir);
    } else {
        snprintf(buf, cap, "assets/creatures/specs.json");
    }
}

static float lab_json_f(NSDictionary *d, NSString *k, float def, float lo, float hi) {
    id v = d[k];
    if ([v isKindOfClass:[NSNumber class]]) {
        float f = [(NSNumber *)v floatValue];
        if (isfinite(f)) return lab_clampf(f, lo, hi);
    }
    return def;
}

static int32_t lab_json_i(NSDictionary *d, NSString *k, int32_t def, int32_t lo, int32_t hi) {
    id v = d[k];
    if ([v isKindOfClass:[NSNumber class]]) {
        int32_t n = [(NSNumber *)v intValue];
        return n < lo ? lo : (n > hi ? hi : n);
    }
    return def;
}

bool ed_ws_lab_save(EdHostBridge *host, const EdDocument *doc, bool full_fsync) {
    if (!doc) return false;
    @autoreleasepool {
        NSMutableDictionary *arches = [NSMutableDictionary dictionaryWithCapacity:ED_MAX_ARCHES];
        for (uint32_t a = 0; a < ED_MAX_ARCHES; ++a) {
            const HordeArchSpec   *s = &doc->arch_specs[a];
            const HordeArchVisual *v = &doc->arch_visuals[a];
            NSDictionary *sd = @{
                @"radius":       @(lab_clampf(s->radius, 0.05f, 16.0f)),
                @"height":       @(lab_clampf(s->height, 0.1f, 32.0f)),
                @"head_y":       @(lab_clampf(s->head_y, 0.0f, 32.0f)),
                @"head_z":       @(lab_clampf(horde_arch_head_z(s->head_part_id), -32.0f, 32.0f)),
                @"head_r":       @(lab_clampf(s->head_r, 0.02f, 8.0f)),
                @"speed_min":    @(lab_clampf(s->speed_min, 0.0f, 60.0f)),
                @"speed_max":    @(lab_clampf(s->speed_max, 0.0f, 60.0f)),
                @"hp":           @(s->hp),
                @"crit_mult":    @(lab_clampf(s->crit_mult, 1.0f, 16.0f)),
                @"mass_inv":     @(lab_clampf(s->mass_inv, 0.001f, 10.0f)),
                @"blast_r":      @(lab_clampf(s->blast_r, 0.0f, 64.0f)),
                @"is_flying":    @(s->is_flying),
                @"hgrid_tier":   @(s->hgrid_tier),
                @"score_val":    @(s->score_val),
                @"hover_y":      @(lab_clampf(s->hover_y, 0.0f, 64.0f)),
                @"armor_mult":   @(lab_clampf(s->armor_mult, 0.0f, 4.0f)),
                @"head_part_id": @(horde_arch_head_part(s->head_part_id)),
            };
            NSDictionary *vd = @{
                @"tint":         @[ @(lab_clampf(v->tint_r, 0.0f, 4.0f)),
                                    @(lab_clampf(v->tint_g, 0.0f, 4.0f)),
                                    @(lab_clampf(v->tint_b, 0.0f, 4.0f)),
                                    @(lab_clampf(v->tint_amt, 0.0f, 1.0f)) ],
                @"emissive_mul": @(lab_clampf(v->emissive_mul, 0.0f, 8.0f)),
                @"rough_bias":   @(lab_clampf(v->rough_bias, -1.0f, 1.0f)),
                @"rim_mul":      @(lab_clampf(v->rim_mul, 0.0f, 8.0f)),
                @"anim_speed":   @(lab_clampf(v->anim_speed, 0.0f, 8.0f)),
                @"base_scale":   @(lab_clampf(v->base_scale, 0.1f, 8.0f)),
                @"spawn_weight": @(lab_clampf(v->spawn_weight, 0.0f, 100.0f)),
            };
            NSString *key = [NSString stringWithUTF8String:kLabArchKeys[a]];
            arches[key] = @{ @"spec": sd, @"visual": vd };
        }
        NSDictionary *root = @{ @"version": @1, @"archetypes": arches };
        NSError *jerr = nil;
        NSJSONWritingOptions opts = NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys;
        NSData *data = [NSJSONSerialization dataWithJSONObject:root options:opts error:&jerr];
        if (!data) {
            ed_ui_toast(ED_TOAST_ERR, "specs.json encode failed");
            return false;
        }
        char path[512], bak[512], err[256];
        lab_specs_path(host, path, sizeof(path));
        const char *bak_ptr = NULL;
        if (host && host->build_dir && host->build_dir[0]) {
            snprintf(bak, sizeof(bak), "%s/.backups", host->build_dir);
            bak_ptr = bak;
        }
        err[0] = '\0';
        if (!ed_persist_write_atomic(path, data.bytes, data.length, full_fsync, bak_ptr, err, sizeof(err))) {
            ed_ui_toast(ED_TOAST_ERR, "Save specs.json failed: %s", err[0] ? err : "io");
            return false;
        }
        ed_undo_mark_saved(ED_DOM_CREATURE);
        lab_upload_specs(host, doc);
        ed_ui_toast(ED_TOAST_OK, "Saved creatures/specs.json");
        return true;
    }
}

bool ed_ws_lab_load(EdHostBridge *host, EdDocument *doc) {
    if (!doc) return false;
    lab_ensure_doc_specs(doc);
    char path[512];
    lab_specs_path(host, path, sizeof(path));
    uint8_t *bytes = NULL;
    size_t len = 0u;
    if (!ed_persist_read_file(path, &bytes, &len) || !bytes || len == 0u) {
        return false;
    }
    bool ok = false;
    @autoreleasepool {
        NSData *data = [NSData dataWithBytesNoCopy:bytes length:len freeWhenDone:NO];
        NSError *jerr = nil;
        id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&jerr];
        if ([obj isKindOfClass:[NSDictionary class]]) {
            NSDictionary *arches = ((NSDictionary *)obj)[@"archetypes"];
            if ([arches isKindOfClass:[NSDictionary class]]) {
                for (uint32_t a = 0; a < ED_MAX_ARCHES; ++a) {
                    NSString *key = [NSString stringWithUTF8String:kLabArchKeys[a]];
                    NSDictionary *entry = arches[key];
                    if (![entry isKindOfClass:[NSDictionary class]]) continue;
                    NSDictionary *sd = entry[@"spec"];
                    if ([sd isKindOfClass:[NSDictionary class]]) {
                        HordeArchSpec *s = &doc->arch_specs[a];
                        s->radius       = lab_json_f(sd, @"radius", s->radius, 0.05f, 16.0f);
                        s->height       = lab_json_f(sd, @"height", s->height, 0.1f, 32.0f);
                        s->head_y       = lab_json_f(sd, @"head_y", s->head_y, 0.0f, 32.0f);
                        s->head_r       = lab_json_f(sd, @"head_r", s->head_r, 0.02f, 8.0f);
                        s->speed_min    = lab_json_f(sd, @"speed_min", s->speed_min, 0.0f, 60.0f);
                        s->speed_max    = lab_json_f(sd, @"speed_max", s->speed_max, s->speed_min, 60.0f);
                        s->hp           = lab_json_i(sd, @"hp", s->hp, 1, 100000);
                        s->crit_mult    = lab_json_f(sd, @"crit_mult", s->crit_mult, 1.0f, 16.0f);
                        s->mass_inv     = lab_json_f(sd, @"mass_inv", s->mass_inv, 0.001f, 10.0f);
                        s->blast_r      = lab_json_f(sd, @"blast_r", s->blast_r, 0.0f, 64.0f);
                        s->is_flying    = (uint32_t)lab_json_i(sd, @"is_flying", (int32_t)s->is_flying, 0, 1);
                        s->hgrid_tier   = (uint32_t)lab_json_i(sd, @"hgrid_tier", (int32_t)s->hgrid_tier, 0, 3);
                        s->score_val    = (uint32_t)lab_json_i(sd, @"score_val", (int32_t)s->score_val, 0, 100000);
                        s->hover_y      = lab_json_f(sd, @"hover_y", s->hover_y, 0.0f, 64.0f);
                        s->armor_mult   = lab_json_f(sd, @"armor_mult", s->armor_mult, 0.0f, 4.0f);
                        uint32_t hp_id  = (uint32_t)lab_json_i(sd, @"head_part_id", (int32_t)horde_arch_head_part(s->head_part_id), 0, 7);
                        float    hz     = lab_json_f(sd, @"head_z", horde_arch_head_z(s->head_part_id), -32.0f, 32.0f);
                        s->head_part_id = horde_arch_pack_head(hp_id, hz);
                    }
                    NSDictionary *vd = entry[@"visual"];
                    if ([vd isKindOfClass:[NSDictionary class]]) {
                        HordeArchVisual *v = &doc->arch_visuals[a];
                        NSArray *t = vd[@"tint"];
                        if ([t isKindOfClass:[NSArray class]] && t.count >= 4) {
                            v->tint_r   = lab_clampf([t[0] floatValue], 0.0f, 4.0f);
                            v->tint_g   = lab_clampf([t[1] floatValue], 0.0f, 4.0f);
                            v->tint_b   = lab_clampf([t[2] floatValue], 0.0f, 4.0f);
                            v->tint_amt = lab_clampf([t[3] floatValue], 0.0f, 1.0f);
                        }
                        v->emissive_mul = lab_json_f(vd, @"emissive_mul", v->emissive_mul, 0.0f, 8.0f);
                        v->rough_bias   = lab_json_f(vd, @"rough_bias", v->rough_bias, -1.0f, 1.0f);
                        v->rim_mul      = lab_json_f(vd, @"rim_mul", v->rim_mul, 0.0f, 8.0f);
                        v->anim_speed   = lab_json_f(vd, @"anim_speed", v->anim_speed, 0.0f, 8.0f);
                        v->base_scale   = lab_json_f(vd, @"base_scale", v->base_scale, 0.1f, 8.0f);
                        v->spawn_weight = lab_json_f(vd, @"spawn_weight", v->spawn_weight, 0.0f, 100.0f);
                    }
                }
                lab_recompute_cdf(doc->arch_visuals);
                lab_upload_specs(host, doc);
                ok = true;
            }
        }
    }
    free(bytes);
    return ok;
}

/* -------------------------------------------------------------------------- */
/* Public Workspace Entry Points (ed_core.h §7)                               */
/* -------------------------------------------------------------------------- */

void ed_ws_lab_init(EdHostBridge *host) {
    memset(&g_lab, 0, sizeof(g_lab));
    g_lab.initialized     = true;
    g_lab.studio_mode     = true;
    g_lab.turntable       = false;
    g_lab.turntable_deg_s = 24.0f;
    g_lab.sel_arch        = ED_ARCH_ASH_WOLF;
    g_lab.light_preset    = 0; /* Golden Hour */
    g_lab.pack_idx        = 0; /* 1 Hero */
    g_lab.hero_part_mask  = 0xFFu;
    g_lab.hero_state      = AI_STATE_IDLE;
    g_lab.hero_prev_state = ED_GRAPH_ID_NONE;
    ed_graph_init(&g_lab_ai_graph);
    g_lab_ai_graph_inited = true;
    lab_ensure_bow_tuner(host);
    g_lab.lure_on         = true;
    g_lab.lure_pos_r[0]   = 0.0f;
    g_lab.lure_pos_r[1]   = 0.0f;
    g_lab.lure_pos_r[2]   = 8.0f;
    g_lab.lure_pos_r[3]   = 1.2f;
    g_lab.obs_count       = 1u;
    g_lab.sel_obs         = 0;
    g_lab.obs[0]          = (LabObstacle){
        .pos = { 7.5f, 0.0f, 2.5f, 2.0f },
        .ext = { 2.5f, 1.8f, 2.5f, 1.0f },
        .enabled = true
    };
    g_lab.ov_capsule      = true;
    g_lab.ov_weakpoint    = true;
    g_lab.ov_grid         = true;
    g_lab.ov_rings        = true;
    g_lab.last_host       = host;

    lab_probe_bcr_header(host);
    lab_fill_defaults(g_lab.def_specs, g_lab.def_vis);
    if (g_lab.bcr_loaded) {
        creature_pack_apply_arch_specs(g_lab.bcr_meta, g_lab.def_specs);
    }
    g_lab.defaults_ready = true;
    ed_undo_register_domain(ED_DOM_CREATURE, lab_undo_apply, NULL);
}

void ed_ws_lab_shutdown(void) {
    g_lab.active = false;
    g_lab.jump_in = false;
    g_lab.initialized = false;
    g_lab_bow_tuner_inited = false;
}

void ed_ws_lab_enter(EdWsCtx *ctx) {
    if (!g_lab.initialized) ed_ws_lab_init(ctx ? ctx->host : NULL);
    g_lab.active = true;
    g_lab.last_host = ctx ? ctx->host : NULL;
    if (ctx) {
        lab_probe_bcr_header(ctx->host);
        lab_ensure_doc_specs(ctx->doc);
        if (ctx->dock) {
            ctx->dock->has_bottom = true;
            ctx->dock->bottom_open = true;
        }
        lab_upload_specs(ctx->host, ctx->doc);
        lab_sync_stage(ctx, true);
        lab_respawn_pack(ctx);
        lab_focus_hero(ctx);
    }
}

void ed_ws_lab_leave(EdWsCtx *ctx) {
    if (g_lab.jump_in) {
        g_lab.jump_in = false;
        if (ctx && ctx->host && ctx->host->set_cursor_locked) {
            ctx->host->set_cursor_locked(ctx->host->user, false);
        }
    }
    g_lab.active = false;
    lab_sync_stage(ctx, false);
}

void ed_ws_lab_draw(EdWsCtx *ctx) {
    if (!ctx) return;
    if (!g_lab.initialized) ed_ws_lab_init(ctx->host);
    g_lab.last_host = ctx->host;
    lab_ensure_doc_specs(ctx->doc);
    g_lab.hero_state_timer_s += ctx->dt;

    /* Turntable rotation */
    if (g_lab.turntable && !g_lab.jump_in) {
        g_lab.hero_yaw += g_lab.turntable_deg_s * LAB_DEG2RAD * ctx->dt;
        if (g_lab.hero_yaw > LAB_PI) g_lab.hero_yaw -= 2.0f * LAB_PI;
        if (g_lab.hero_yaw < -LAB_PI) g_lab.hero_yaw += 2.0f * LAB_PI;
        if (g_lab.pack_idx == 0 && ctx->host && ctx->host->push_horde_delta) {
            HordeDeltaCmd cmd = {
                DELTA_OP_META, LAB_HERO_SLOT, 0u,
                lab_pack_meta_arg(g_lab.hero_state, 0u, g_lab.hero_part_mask, ED_META_BIT_YAW),
                g_lab.hero_yaw, 0, 0, 0
            };
            ctx->host->push_horde_delta(ctx->host->user, &cmd);
        }
    }

    if (g_lab.bow_expand_req && ctx->dock) {
        if (ctx->dock->bottom_h < 360.0f) {
            if (g_lab.saved_bottom_h <= 0.0f) g_lab.saved_bottom_h = ctx->dock->bottom_h;
            ctx->dock->bottom_h = 360.0f;
        }
        ctx->dock->has_bottom  = true;
        ctx->dock->bottom_open = true;
        g_lab.bow_expand_req   = false;
    }

    if (g_lab.jump_in) {
        /* Slim exit pill while shooting live in the lab */
        if (ctx->vp_pt.w > 220.0f) {
            EdRect pill = { ctx->vp_pt.x + 12.0f, ctx->vp_pt.y + 12.0f, 196.0f, 26.0f };
            if (ed_ui_button_at(pill, "Exit Jump-In (P / Esc)", ED_BTN_DANGER)) {
                lab_toggle_jump_in(ctx);
            }
        }
    } else if (!ctx->game_view) {
        lab_draw_left_dock(ctx);
        lab_draw_right_dock(ctx);
        lab_draw_bottom_dock(ctx);
    }

    lab_draw_3d(ctx);
    lab_sync_stage(ctx, true);
}

bool ed_ws_lab_handle_key(EdWsCtx *ctx, uint16_t key, uint32_t mods) {
    if (mods == ED_MOD_NONE) {
        if (key == ED_KEY_P) { lab_toggle_jump_in(ctx); return true; }
        if (key == ED_KEY_ESC && g_lab.jump_in) { lab_toggle_jump_in(ctx); return true; }
        if (key == ED_KEY_T) { g_lab.turntable = !g_lab.turntable; return true; }
        if (key == ED_KEY_F && ctx) { lab_focus_hero(ctx); return true; }
    } else if (mods == ED_MOD_CMD) {
        if (key == ED_KEY_E) { lab_open_in_animate(ctx); return true; }
        if (key == ED_KEY_S && ctx && ctx->doc) {
            (void)ed_ws_lab_save(ctx->host, ctx->doc, true);
            return true;
        }
    }
    return false;
}

bool ed_ws_lab_is_studio(void) {
    return g_lab.studio_mode;
}

bool ed_ws_lab_is_jump_in(void) {
    return g_lab.jump_in;
}

uint32_t ed_ws_lab_selected_arch(void) {
    return g_lab.sel_arch;
}

void ed_ws_lab_select_arch(uint32_t arch) {
    if (arch < ED_MAX_ARCHES) {
        g_lab.sel_arch = arch;
    }
}

void ed_ws_lab_open_bow_tuner(void) {
    lab_ensure_bow_tuner(g_lab.last_host);
    g_lab.bottom_tab     = 2;
    g_lab.bow_expand_req = true;
}

EdBowTuner *ed_ws_lab_get_bow_tuner(void) {
    lab_ensure_bow_tuner(g_lab.last_host);
    return &g_lab_bow_tuner;
}