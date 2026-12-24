#ifndef BOW_HOST_MAC_H
#define BOW_HOST_MAC_H
#include <stddef.h>
#include <stdint.h>
#include "vfx_abi.h"
#include "horde_abi.h"
#include "game_abi.h"
#include "audio_abi.h"

/* Reconcile locked v6 integration seam bits 23..28 over game_abi.h macros. */
#ifdef BTN_ARROW5
#undef BTN_ARROW5
#endif
#ifdef BTN_ARROW6
#undef BTN_ARROW6
#endif
#ifdef BTN_DASH
#undef BTN_DASH
#endif
#ifdef BTN_ARMY_CLASH
#undef BTN_ARMY_CLASH
#endif
#ifdef BTN_WIND_GUIDE
#undef BTN_WIND_GUIDE
#endif
#ifdef BTN_PAUSE
#undef BTN_PAUSE
#endif

#ifdef __cplusplus
extern "C" {
#endif

enum {
    BTN_FWD         = 1u << 0,
    BTN_BACK        = 1u << 1,
    BTN_LEFT        = 1u << 2,
    BTN_RIGHT       = 1u << 3,
    BTN_SPRINT      = 1u << 4,
    BTN_JUMP        = 1u << 5,
    BTN_RESET       = 1u << 6,
    BTN_QUIT        = 1u << 7,
    BTN_DRAW        = 1u << 8,
    BTN_CANCEL      = 1u << 9,
    BTN_ARROW1      = 1u << 10, /* key 1: Piercing */
    BTN_ARROW2      = 1u << 11, /* key 2: Solar */
    BTN_ARROW3      = 1u << 12, /* key 3: Vortex */
    BTN_ARROW4      = 1u << 13, /* key 4: Volley */
    BTN_HORDE_DOWN  = 1u << 14, /* key -: step horde tier down */
    BTN_HORDE_UP    = 1u << 15, /* key =: step horde tier up */
    BTN_HORDE_CYCLE = 1u << 16, /* key H: refill / cycle horde */
    BTN_HORDE_CLEAR = 1u << 17, /* key 0: clear horde to 0 */
    BTN_MAGNET      = 1u << 18, /* key M: toggle weakpoint magnetism */
    BTN_VFX_TOGGLE  = 1u << 19, /* key V: toggle VFX */
    BTN_GOD_MODE    = 1u << 20, /* key G: toggle God Mode free-fly */
    BTN_FLY_DOWN    = 1u << 21, /* key C / Left Ctrl: fly down in God Mode */
    BTN_FLY_UP      = 1u << 22, /* key E: fly up in God Mode */
    BTN_ARROW5      = 1u << 23, /* key 5: Storm Arc */
    BTN_ARROW6      = 1u << 24, /* key 6: Astral-Rime */
    BTN_DASH        = 1u << 25, /* key Q or X: Gale-Dash */
    BTN_ARMY_CLASH  = 1u << 26, /* key K: spawn/toggle 2-faction Dawn vs Rift clash */
    BTN_WIND_GUIDE  = 1u << 27, /* key Z: pulse guiding-wind ribbon */
    BTN_PAUSE       = 1u << 28, /* key P: toggle Pause */
};

enum {
    FLAG_GROUNDED     = 1u << 0,
    FLAG_SPRINTING    = 1u << 1,
    FLAG_RESET        = 1u << 2,
    FLAG_QUIT         = 1u << 3,
    FLAG_DRAWING      = 1u << 4,
    FLAG_VFX_ON       = 1u << 5,
    FLAG_HORDE_ON     = 1u << 6,
    FLAG_PERFECT_DRAW = 1u << 7,
    FLAG_FLOW_DIRTY   = 1u << 8,
    FLAG_GOD_MODE     = 1u << 9,
    FLAG_ON_PLATFORM  = 1u << 10,
};

enum {
    PLAT_TOWER        = 0u,
    PLAT_STEP         = 1u,
    PLAT_BRIDGE       = 2u,
    PLAT_JUMPPAD      = 3u,
    BOW_MAX_PLATFORMS = 48u,
};

enum {
    PLAT_FLAG_BLOCK_CREATURES = 1u << 0,
    PLAT_FLAG_HAS_BRAZIERS    = 1u << 1,
};

enum {
    PROP_PINE       = 0u,
    PROP_AUTUMN     = 1u,
    PROP_BOULDER    = 2u,
    PROP_ARCH       = 3u,
    PROP_STONE      = 4u,
    PROP_TARGET     = 5u,
    PROP_KIND_COUNT = 6u,
    BOW_MAX_PROPS   = 384u,
    BOW_MAX_ARROWS  = 64u,
    BOW_MAX_EVENTS  = 8u,
};

enum {
    ARROW_NONE   = 0u,
    ARROW_FLYING = 1u,
    ARROW_STUCK  = 2u,
};

enum {
    EVT_NONE     = 0u,
    EVT_DIRT     = 1u,
    EVT_WOOD     = 2u,
    EVT_STONE    = 3u,
    EVT_TARGET   = 4u,
    EVT_BULLSEYE = 5u,
    EVT_WATER    = 6u,
};

typedef struct BowInput {
    float dt_raw;       /*  0 */
    float look_dx;      /*  4 */
    float look_dy;      /*  8 */
    float reserved0;    /* 12: scroll_dy (positive = next arrow, negative = prev arrow) */
    uint32_t buttons;   /* 16 */
    uint32_t width;     /* 20 */
    uint32_t height;    /* 24 */
    uint32_t reserved1; /* 28 */
} BowInput;

typedef struct BowProp {
    float x;       /*  0 */
    float y;       /*  4 */
    float z;       /*  8 */
    float scale;   /* 12 */
    float yaw;     /* 16 */
    uint32_t kind; /* 20 */
    float tint;    /* 24 */
    float radius;  /* 28 */
} BowProp;

typedef struct BowStats {
    float gpu_ms;            /*  0 */
    float fps;               /*  4 */
    uint32_t prop_count;     /*  8 */
    uint32_t grass_count;    /* 12 */
    uint32_t pollen_count;   /* 16 */
    uint32_t dropped_frames; /* 20 */
    uint32_t tick_done;      /* 24 */
    uint32_t reserved0;      /* 28 */
} BowStats;

typedef struct BowFrame {
    float view_proj[16];                         /*   0 */
    float inv_view_proj[16];                     /*  64 */
    float light_view_proj[16];                   /* 128 */
    float view_mat[16];                          /* 192 */
    float proj_mat[16];                          /* 256 */
    float cam_x, cam_y, cam_z, time;             /* 320 */
    float sun_x, sun_y, sun_z, water_y;          /* 336 */
    float player_x, player_y, player_z, speed;   /* 352 */
    float sway_x, sway_y, bob_x, bob_y;          /* 368 */
    float yaw, pitch, fov_rad, aspect;           /* 384 */
    uint32_t tick, flags, width, height;         /* 400 */
    float draw, twang, recoil, reload;           /* 416 */
    float hit_timer;                             /* 432 */
    uint32_t hit_kind, score, last_hit;          /* 436 */
    uint32_t arrow_count, event_count;           /* 448 */
    float aim_blend, tremor;                     /* 456 */
    /* v3 tail (64 B: 464..527) */
    uint32_t arrow_kind;                         /* 464: 0=Pierce, 1=Solar, 2=Vortex, 3=Volley */
    uint32_t horde_target;                       /* 468 */
    uint32_t horde_alive;                        /* 472 */
    uint32_t kills;                              /* 476 */
    uint32_t combo;                              /* 480: 1..20 */
    float combo_timer;                           /* 484 */
    uint32_t orrery_tier;                        /* 488: 0..3 */
    uint32_t magnet_on;                          /* 492: 0 or 1 */
    float perfect_draw;                          /* 496: 0..1 (>0.5 inside 160 ms window) */
    uint32_t solar_charges;                      /* 500: 0..2 */
    float vortex_cd;                             /* 504 */
    float volley_cd;                             /* 508 */
    float sim_dt;                                /* 512 */
    float hitstop_t;                             /* 516 */
    float shock_r;                               /* 520 */
    float shock_str;                             /* 524 */
} BowFrame;

typedef struct BowV3ShadeParams {
    uint32_t light_count; /*  0 */
    uint32_t vfx_on;      /*  4 */
    uint32_t horde_on;    /*  8 */
    uint32_t has_distort; /* 12 */
} BowV3ShadeParams;

typedef struct BowArrow {
    float px, py, pz, speed;   /*  0 */
    float dx, dy, dz, wobble;  /* 16 */
    float age;                 /* 32 */
    uint32_t state, id, pad0;  /* 36 */
} BowArrow;

typedef struct BowEvent {
    float x, y, z;             /*  0 */
    float nx, ny, nz;          /* 12 */
    uint32_t kind;             /* 24 */
    float intensity;           /* 28 */
} BowEvent;

typedef struct BowPlatform {
    float cx, top_y, cz, base_y;       /*  0..15 */
    float hx, hz, deck_thick;          /* 16..27 */
    uint32_t kind;                     /* 28..31 */
    float launch_vy, nudge_x, nudge_z; /* 32..43 */
    uint32_t flags;                    /* 44..47 */
} BowPlatform;

typedef struct BowConfig {
    uint32_t width, height, seed, frames, headless, bench, has_cam, demo_shoot; /*  0..31 */
    float cam_x, cam_z, cam_yaw_deg, cam_pitch_deg;                             /* 32..47 */
    float draw_hold;                                                            /* 48 */
    uint32_t has_draw;                                                          /* 52 */
    const char *shot_path;                                                      /* 56 */
    const char *shader_path;                                                    /* 64 */
    /* v3 fields (72..111) */
    uint32_t horde_count;                                                       /* 72 */
    uint32_t no_vfx;                                                            /* 76 */
    uint32_t no_horde;                                                          /* 80 */
    uint32_t vfx_showcase;                                                      /* 84 */
    uint32_t native_res;                                                        /* 88 */
    uint32_t arrow_kind;                                                        /* 92 */
    uint32_t demo_orrery;                                                       /* 96 */
    uint32_t demo_blast;                                                        /* 100 */
    const char *bench_horde_csv;                                                /* 104 */
    /* v4 fields (112..135) */
    uint32_t god_mode;                                                          /* 112 */
    uint32_t has_cam3;                                                          /* 116 */
    float cam_y;                                                                /* 120 */
    uint32_t reserved_v4;                                                       /* 124 */
    const char *creatures_path;                                                 /* 128 */
    /* v5 fields (136..159) */
    uint32_t debug_view;                                                        /* 136: 0..10 */
    uint32_t no_gtao;                                                           /* 140 */
    uint32_t no_vol;                                                            /* 144 */
    uint32_t no_hot_reload;                                                     /* 148 */
    const char *dump_pbr_path;                                                  /* 152 */
    /* v6 fields (160..247, zero implicit padding) */
    uint32_t story_mode;                                                        /* 160: --story */
    uint32_t sandbox_mode;                                                      /* 164: --sandbox */
    uint32_t no_title;                                                          /* 168: --no-title */
    uint32_t demo_title;                                                        /* 172: --demo-title */
    int32_t  mood_override;                                                     /* 176: -1 = auto, 0..4 = --mood */
    uint32_t ally_count;                                                        /* 180: --allies <N|Nk> */
    uint32_t has_allies;                                                        /* 184: 1 if --allies passed */
    uint32_t demo_clash;                                                        /* 188: --demo-clash */
    int32_t  demo_shrine;                                                       /* 192: -1 = off, 0..3 = --demo-shrine */
    uint32_t demo_finale;                                                       /* 196: 0 = off, 1..4 = --demo-finale */
    uint32_t no_audio;                                                          /* 200: --no-audio */
    uint32_t record_fps;                                                        /* 204: 30 or 60 (default 60) */
    float    trailer_intensity;                                                 /* 208: <0 = auto, 0..1 = --trailer-intensity */
    uint32_t hide_hud;                                                          /* 212: --hide-hud */
    uint32_t hide_bow;                                                          /* 216: --hide-bow */
    uint32_t reserved_v6;                                                       /* 220: explicit 8 B alignment pad */
    const char *dump_wav_path;                                                  /* 224: --dump-wav <path> */
    const char *record_path;                                                    /* 232: --record <out.mp4> */
    const char *script_path;                                                    /* 240: --script <path.json> */
    /* v7 fields (248..303, zero implicit padding) */
    uint32_t editor_mode;                                                       /* 248: 0=off, 1=--editor, 2=--anim-editor, 3=--playground */
    uint32_t force_render_cap;                                                  /* 252: --force-render-cap */
    uint32_t shot_w_pt;                                                         /* 256: --shot-size W (0 = use width) */
    uint32_t shot_h_pt;                                                         /* 260: --shot-size H (0 = use height) */
    float    shot_dpr;                                                          /* 264: --shot-size @dpr (0 = 1.0) */
    uint32_t reserved_v7;                                                       /* 268: explicit 8 B alignment pad */
    const char *editor_shot;                                                    /* 272: --editor-shot <target> */
    const char *shot_out;                                                       /* 280: --shot-out <path_or_dir> */
    const char *replay_path;                                                    /* 288: --replay <path.keys> */
    const char *record_keys_path;                                               /* 296: --record-keys <path.keys> */
    /* v13 fields (304..311, zero implicit padding) */
    const char *level_path;                                                     /* 304: --level <path> */
} BowConfig;

int32_t bow_mac_run(const BowConfig *cfg);

/* Exported bow_core v2 C ABI (retained for compatibility). */
uint32_t bow_abi_version(void);
uint32_t bow_sim_size(void);
uint32_t bow_sim_init(uint8_t *state, uint32_t state_len, uint32_t seed);
uint32_t bow_sim_set_pose(uint8_t *state, float x, float z, float yaw_rad, float pitch_rad);
uint32_t bow_sim_step(uint8_t *state, const BowInput *in_ptr, const BowStats *stats_ptr, BowFrame *out_ptr);
uint64_t bow_sim_digest(const uint8_t *state);
float bow_terrain_height(float x, float z);
float bow_path_factor(float x, float z);
uint32_t bow_fill_props(const uint8_t *state, BowProp *out_ptr, uint32_t max_props);
uint32_t bow_fill_arrows(const uint8_t *state, BowArrow *out_ptr, uint32_t max_count);
uint32_t bow_fill_events(const uint8_t *state, BowEvent *out_ptr, uint32_t max_count);

/* Exported bow_core v3 C ABI (handle-owned world). */
uint64_t bow_v3_create(uint32_t seed, uint32_t initial_horde, uint32_t vfx_on);
void bow_v3_destroy(uint64_t handle);
uint32_t bow_v3_set_pose(uint64_t handle, float x, float z, float yaw_rad, float pitch_rad);
uint32_t bow_v3_set_pose3(uint64_t handle, float x, float y, float z, float yaw_rad, float pitch_rad, uint32_t god_mode);
uint32_t bow_v3_set_arrow_kind(uint64_t handle, uint32_t kind);
uint32_t bow_v3_set_horde_target(uint64_t handle, uint32_t count);
uint32_t bow_v3_trigger_orrery_hit(uint64_t handle, uint32_t is_core);
uint32_t bow_v3_step(uint64_t handle,
                     const BowInput *in_ptr,
                     const BowStats *stats_ptr,
                     const HordeCombatReadback *combat_ptr,
                     const HordeHitEvent *hits_ptr,
                     uint32_t hit_count,
                     float vfx_budget_q,
                     float horde_lod_bias,
                     BowFrame *out_frame,
                     VfxBatch *out_vfx,
                     HordeBatch *out_horde);
uint64_t bow_v3_digest(uint64_t handle);
uint32_t bow_v3_fill_props(uint64_t handle, BowProp *out_ptr, uint32_t max_props);
uint32_t bow_v3_fill_platforms(uint64_t handle, BowPlatform *out_ptr, uint32_t max_count);
uint32_t bow_v3_fill_arrows(uint64_t handle, BowArrow *out_ptr, uint32_t max_count);
uint32_t bow_v3_fill_events(uint64_t handle, BowEvent *out_ptr, uint32_t max_count);
uint32_t bow_v3_fill_vfx_catalog(VfxEffectDesc *out_ptr, uint32_t max_count);
uint32_t bow_v3_fill_flow(uint64_t handle, int8_t *out_rg8, uint32_t max_bytes);
uint32_t bow_v3_bake_terrain_sdf(uint64_t handle, float *out_rgba, uint32_t dim);
uint32_t bow_v3_bake_heightfield(float *out_h, uint32_t dim, uint8_t *out_biome_rgba, uint32_t biome_dim);

/* Exported bow_core v6 (SUNSTRING) C ABI. */
uint32_t bow_v6_set_mode(uint64_t h, uint32_t mode);
uint32_t bow_v6_set_mood_override(uint64_t h, int32_t mood_idx);
uint32_t bow_v6_set_ally_target(uint64_t h, uint32_t ally_count);
uint32_t bow_v6_jump_chapter(uint64_t h, uint32_t chapter_1_to_5);
uint32_t bow_v6_purify_shrine(uint64_t h, uint32_t shrine_0_to_3);
uint32_t bow_v6_unlock_all(uint64_t h);
uint32_t bow_v6_trigger_boss_phase(uint64_t h, uint32_t phase_1_to_4);
uint32_t bow_v6_fill_hud(uint64_t h, BowHudState *out_hud, BowMood *out_mood, BowBossState *out_boss);
uint32_t bow_v6_fill_world_items(uint64_t h,
                                 BowShrine *shrines, uint32_t max_s,
                                 BowShrineNode *nodes, uint32_t max_n,
                                 BowRelic *relics, uint32_t max_r,
                                 BowOrb *orbs, uint32_t max_o,
                                 BowPopup *popups, uint32_t max_p);
uint32_t bow_v6_fill_shrines(uint64_t h, BowShrine *out, uint32_t max_count);
uint32_t bow_v6_fill_nodes(uint64_t h, BowShrineNode *out, uint32_t max_count);
uint32_t bow_v6_fill_relics(uint64_t h, BowRelic *out, uint32_t max_count);
uint32_t bow_v6_fill_orbs(uint64_t h, BowOrb *out, uint32_t max_count);
uint32_t bow_v6_fill_popups(uint64_t h, BowPopup *out, uint32_t max_count);
uint32_t bow_v6_fill_audio(uint64_t h, BowAudioFrame *out_frame, BowAudioEvent *out_evts, uint32_t max_evts);
uint32_t bow_v6_export_save(uint64_t h, BowSaveState *out_save);
uint32_t bow_v6_import_save(uint64_t h, const BowSaveState *in_save);

/* Exported bow_core v11 C ABI (story toggles, live BowTuner, difficulty presets). */
uint32_t bow_v6_set_relic_found(uint64_t w, uint32_t idx, uint32_t found);
uint32_t bow_v6_set_shrine_lit(uint64_t w, uint32_t idx, uint32_t lit);
uint32_t bow_ed_set_arrow_tuning(uint64_t w, uint32_t arrow_kind,
                                 float speed_scale, float grav_scale,
                                 float dmg_scale, float aoe_scale,
                                 float cd_scale, float draw_scale);
uint32_t bow_ed_reset_arrow_tuning(uint64_t w);
uint32_t bow_v6_set_difficulty(uint64_t w, uint32_t diff);
uint32_t bow_v6_get_difficulty(uint64_t w);

#ifdef __cplusplus
}
#define BOW_SA(c, m) static_assert(c, m)
#else
#define BOW_SA(c, m) _Static_assert(c, m)
#endif

BOW_SA(sizeof(BowInput) == 32 && _Alignof(BowInput) == 4, "BowInput size/align");
BOW_SA(sizeof(BowProp) == 32 && _Alignof(BowProp) == 4, "BowProp size/align");
BOW_SA(sizeof(BowStats) == 32 && _Alignof(BowStats) == 4, "BowStats size/align");
BOW_SA(sizeof(BowFrame) == 528 && _Alignof(BowFrame) == 4, "BowFrame size/align");
BOW_SA(sizeof(BowV3ShadeParams) == 16 && _Alignof(BowV3ShadeParams) == 4, "BowV3ShadeParams size/align");
BOW_SA(sizeof(BowArrow) == 48 && _Alignof(BowArrow) == 4, "BowArrow size/align");
BOW_SA(sizeof(BowEvent) == 32 && _Alignof(BowEvent) == 4, "BowEvent size/align");
BOW_SA(sizeof(BowPlatform) == 48 && _Alignof(BowPlatform) == 4, "BowPlatform size/align");
BOW_SA(sizeof(BowConfig) == 312 && _Alignof(BowConfig) == 8, "BowConfig size/align");
BOW_SA(offsetof(BowInput, reserved0) == 12 && offsetof(BowInput, buttons) == 16 && offsetof(BowInput, height) == 24, "BowInput offsets");
BOW_SA(offsetof(BowProp, yaw) == 16 && offsetof(BowProp, kind) == 20 && offsetof(BowProp, radius) == 28, "BowProp offsets");
BOW_SA(offsetof(BowFrame, inv_view_proj) == 64 && offsetof(BowFrame, light_view_proj) == 128, "BowFrame mat offsets");
BOW_SA(offsetof(BowFrame, view_mat) == 192 && offsetof(BowFrame, proj_mat) == 256, "BowFrame vp offsets");
BOW_SA(offsetof(BowFrame, cam_x) == 320 && offsetof(BowFrame, sun_x) == 336, "BowFrame cam/sun offsets");
BOW_SA(offsetof(BowFrame, player_x) == 352 && offsetof(BowFrame, sway_x) == 368, "BowFrame player/sway offsets");
BOW_SA(offsetof(BowFrame, yaw) == 384 && offsetof(BowFrame, tick) == 400 && offsetof(BowFrame, height) == 412, "BowFrame tail offsets");
BOW_SA(offsetof(BowFrame, draw) == 416 && offsetof(BowFrame, hit_timer) == 432 && offsetof(BowFrame, arrow_count) == 448 && offsetof(BowFrame, tremor) == 460, "BowFrame v2 offsets");
BOW_SA(offsetof(BowFrame, arrow_kind) == 464 && offsetof(BowFrame, horde_target) == 468 && offsetof(BowFrame, horde_alive) == 472 && offsetof(BowFrame, kills) == 476, "BowFrame v3 offsets a");
BOW_SA(offsetof(BowFrame, combo) == 480 && offsetof(BowFrame, combo_timer) == 484 && offsetof(BowFrame, orrery_tier) == 488 && offsetof(BowFrame, magnet_on) == 492, "BowFrame v3 offsets b");
BOW_SA(offsetof(BowFrame, perfect_draw) == 496 && offsetof(BowFrame, solar_charges) == 500 && offsetof(BowFrame, vortex_cd) == 504 && offsetof(BowFrame, volley_cd) == 508, "BowFrame v3 offsets c");
BOW_SA(offsetof(BowFrame, sim_dt) == 512 && offsetof(BowFrame, hitstop_t) == 516 && offsetof(BowFrame, shock_r) == 520 && offsetof(BowFrame, shock_str) == 524, "BowFrame v3 offsets d");
BOW_SA(offsetof(BowV3ShadeParams, vfx_on) == 4 && offsetof(BowV3ShadeParams, horde_on) == 8 && offsetof(BowV3ShadeParams, has_distort) == 12, "BowV3ShadeParams offsets");
BOW_SA(offsetof(BowArrow, dx) == 16 && offsetof(BowArrow, age) == 32 && offsetof(BowArrow, state) == 36, "BowArrow offsets");
BOW_SA(offsetof(BowEvent, nx) == 12 && offsetof(BowEvent, kind) == 24 && offsetof(BowEvent, intensity) == 28, "BowEvent offsets");
BOW_SA(offsetof(BowConfig, cam_x) == 32 && offsetof(BowConfig, draw_hold) == 48 && offsetof(BowConfig, shot_path) == 56 && offsetof(BowConfig, shader_path) == 64, "BowConfig offsets");
BOW_SA(offsetof(BowConfig, horde_count) == 72 && offsetof(BowConfig, no_vfx) == 76 && offsetof(BowConfig, no_horde) == 80 && offsetof(BowConfig, vfx_showcase) == 84, "BowConfig v3 offsets a");
BOW_SA(offsetof(BowPlatform, hx) == 16 && offsetof(BowPlatform, kind) == 28 && offsetof(BowPlatform, launch_vy) == 32 && offsetof(BowPlatform, flags) == 44, "BowPlatform offsets");
BOW_SA(offsetof(BowConfig, native_res) == 88 && offsetof(BowConfig, arrow_kind) == 92 && offsetof(BowConfig, demo_orrery) == 96 && offsetof(BowConfig, demo_blast) == 100 && offsetof(BowConfig, bench_horde_csv) == 104, "BowConfig v3 offsets b");
BOW_SA(offsetof(BowConfig, god_mode) == 112 && offsetof(BowConfig, has_cam3) == 116 && offsetof(BowConfig, cam_y) == 120 && offsetof(BowConfig, reserved_v4) == 124 && offsetof(BowConfig, creatures_path) == 128, "BowConfig v4 offsets");
BOW_SA(offsetof(BowConfig, debug_view) == 136 && offsetof(BowConfig, no_gtao) == 140 && offsetof(BowConfig, no_vol) == 144 && offsetof(BowConfig, no_hot_reload) == 148 && offsetof(BowConfig, dump_pbr_path) == 152, "BowConfig v5 offsets");
BOW_SA(offsetof(BowConfig, story_mode) == 160 && offsetof(BowConfig, sandbox_mode) == 164 && offsetof(BowConfig, no_title) == 168 && offsetof(BowConfig, demo_title) == 172, "BowConfig v6 offsets a");
BOW_SA(offsetof(BowConfig, mood_override) == 176 && offsetof(BowConfig, ally_count) == 180 && offsetof(BowConfig, has_allies) == 184 && offsetof(BowConfig, demo_clash) == 188, "BowConfig v6 offsets b");
BOW_SA(offsetof(BowConfig, demo_shrine) == 192 && offsetof(BowConfig, demo_finale) == 196 && offsetof(BowConfig, no_audio) == 200 && offsetof(BowConfig, record_fps) == 204, "BowConfig v6 offsets c");
BOW_SA(offsetof(BowConfig, trailer_intensity) == 208 && offsetof(BowConfig, hide_hud) == 212 && offsetof(BowConfig, hide_bow) == 216 && offsetof(BowConfig, reserved_v6) == 220, "BowConfig v6 offsets d");
BOW_SA(offsetof(BowConfig, dump_wav_path) == 224 && offsetof(BowConfig, record_path) == 232 && offsetof(BowConfig, script_path) == 240, "BowConfig v6 offsets e");
BOW_SA(offsetof(BowConfig, editor_mode) == 248 && offsetof(BowConfig, force_render_cap) == 252 && offsetof(BowConfig, shot_w_pt) == 256 && offsetof(BowConfig, shot_h_pt) == 260, "BowConfig v7 offsets a");
BOW_SA(offsetof(BowConfig, shot_dpr) == 264 && offsetof(BowConfig, reserved_v7) == 268 && offsetof(BowConfig, editor_shot) == 272 && offsetof(BowConfig, shot_out) == 280, "BowConfig v7 offsets b");
BOW_SA(offsetof(BowConfig, replay_path) == 288 && offsetof(BowConfig, record_keys_path) == 296, "BowConfig v7 offsets c");
BOW_SA(offsetof(BowConfig, level_path) == 304, "BowConfig v13 offsets");
#undef BOW_SA

#endif /* BOW_HOST_MAC_H */
