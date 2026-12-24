#ifndef BOW_ED_REPLAY_H
#define BOW_ED_REPLAY_H

/*
 * bow Wave 9 — Deterministic `.keys` Input-Tape Recorder & Player (`ed_replay.h`)
 *
 * Binary format (little-endian):
 *   [0 .. 63]                         EdReplayHeader  (64 B, magic "BKEY")
 *   [64 .. 64 + 32*N - 1]             BowInput[N]     (32 B / tick)
 *   [64 + 32*N .. + 16*C - 1]         EdReplayCheckpoint[C] (16 B, every 120 ticks)
 *
 * - APFS-safe atomic save/load to `assets/replays/<name>.keys` with full-payload
 *   64-bit FNV-1a integrity verification.
 * - Live playback with first-diverging-tick detector, pause, step-once,
 *   fractional speed (0.25x..4x), loop, and scrub target signaling.
 * - Pure C23 / ObjC-ARC ABI. Zero 3-lane vectors.
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "host_mac.h"

#ifdef __cplusplus
extern "C" {
#endif

#define ED_REPLAY_MAGIC          0x59454B42u /* "BKEY" little-endian */
#define ED_REPLAY_VERSION        1u
#define ED_REPLAY_CKPT_INTERVAL  120u
#define ED_REPLAY_DEFAULT_HZ     60u
#define ED_REPLAY_MAX_TICKS      216000u     /* 60 min @ 60 Hz (~6.9 MiB) */
#define ED_REPLAY_MAX_FILES      64u

enum : uint32_t {
    ED_REPLAY_FLAG_VFX_ON       = 1u << 0,
    ED_REPLAY_FLAG_STORY_MODE   = 1u << 1,
    ED_REPLAY_FLAG_SANDBOX_MODE = 1u << 2,
    ED_REPLAY_FLAG_GOD_MODE     = 1u << 3
};

enum : uint32_t {
    ED_REPLAY_CKPT_PERIODIC = 0u,
    ED_REPLAY_CKPT_FINAL    = 1u << 0
};

typedef enum : uint8_t {
    ED_REPLAY_IDLE      = 0u,
    ED_REPLAY_RECORDING = 1u,
    ED_REPLAY_PLAYING   = 2u
} EdReplayMode;

typedef enum : uint8_t {
    ED_REPLAY_ACT_NONE       = 0u,
    ED_REPLAY_ACT_REC_START  = 1u,
    ED_REPLAY_ACT_REC_STOP   = 2u,
    ED_REPLAY_ACT_PLAY_START = 3u,
    ED_REPLAY_ACT_PLAY_STOP  = 4u,
    ED_REPLAY_ACT_SCRUB      = 5u,
    ED_REPLAY_ACT_SAVED      = 6u,
    ED_REPLAY_ACT_LOADED     = 7u
} EdReplayPanelAction;

typedef struct EdReplayHeader { /* 64 B */
    uint32_t magic;
    uint32_t version;
    uint32_t abi_version;
    uint32_t input_stride;   /* sizeof(BowInput) == 32 */
    uint32_t seed;
    uint32_t initial_horde;
    uint32_t flags;          /* ED_REPLAY_FLAG_* */
    uint32_t tick_count;
    uint32_t ckpt_interval;  /* default 120 */
    uint32_t ckpt_count;
    uint32_t fixed_hz;       /* default 60 */
    uint32_t reserved0;
    uint64_t initial_digest; /* digest before tick 0 */
    uint64_t payload_fnv1a;  /* FNV-1a 64 over inputs[] then ckpts[] */
} EdReplayHeader;

typedef struct EdReplayCheckpoint { /* 16 B */
    uint32_t tick;   /* 1-based completed tick count */
    uint32_t flags;  /* ED_REPLAY_CKPT_* */
    uint64_t digest; /* FNV-1a 64 / bow_v3_digest after `tick` */
} EdReplayCheckpoint;

typedef struct EdReplayMeta {
    uint32_t abi_version;
    uint32_t seed;
    uint32_t initial_horde;
    uint32_t flags;
    uint32_t ckpt_interval;  /* 0 -> ED_REPLAY_CKPT_INTERVAL (120) */
    uint32_t fixed_hz;       /* 0 -> ED_REPLAY_DEFAULT_HZ (60) */
    uint64_t initial_digest;
} EdReplayMeta;

typedef struct EdReplayFileEntry {
    char     name[64];
    char     path[512];
    uint32_t tick_count;
    uint32_t ckpt_count;
    uint32_t seed;
    uint32_t pad0;
} EdReplayFileEntry;

typedef struct EdReplay {
    EdReplayHeader      hdr;
    BowInput           *inputs;
    uint32_t            input_cap;
    uint32_t            ckpt_cap;
    EdReplayCheckpoint *ckpts;

    EdReplayMode        mode;
    bool                paused;
    bool                loop;
    bool                stop_on_diverge;
    bool                step_once_req;
    bool                scrub_pending;
    bool                diverged;
    bool                finished;

    uint32_t            cursor;          /* next input index to emit (0..tick_count) */
    uint32_t            scrub_target;    /* requested tick when scrub_pending == true */
    uint32_t            next_ckpt_idx;
    uint32_t            ckpts_checked;
    uint32_t            ckpts_passed;
    uint32_t            div_count;
    uint32_t            first_div_tick;  /* 0 = initial_digest mismatch */
    uint32_t            pad0;
    uint64_t            expected_digest;
    uint64_t            actual_digest;

    float               speed;           /* 0.25 .. 4.0 (default 1.0) */
    float               step_accum;

    /* Directory browser & panel UI state */
    char                dir[512];
    char                active_path[512];
    char                save_name[64];
    char                status[128];
    bool                status_is_err;
    uint8_t             pad1, pad2, pad3;
    int32_t             selected_file;
    uint32_t            file_count;
    EdReplayFileEntry   files[ED_REPLAY_MAX_FILES];
} EdReplay;

typedef struct EdReplayPanelCtx {
    void        *user;
    EdReplayMeta current_meta; /* used when user clicks Rec */
    /* Optional host hooks so Play/Scrub can reset the world deterministically */
    bool (*on_start_record)(void *user, EdReplayMeta *out_meta);
    bool (*on_start_play)(void *user, const EdReplayHeader *hdr, uint64_t *out_init_digest);
    void (*on_stop)(void *user, EdReplayMode prev_mode, uint64_t *out_final_digest);
    void (*on_scrub)(void *user, uint32_t target_tick);
} EdReplayPanelCtx;

_Static_assert(sizeof(EdReplayHeader) == 64, "EdReplayHeader size");
_Static_assert(sizeof(EdReplayCheckpoint) == 16, "EdReplayCheckpoint size");
_Static_assert(sizeof(BowInput) == 32, "BowInput must be 32 B/tick");

/* 64-bit FNV-1a digest helpers */
uint64_t ed_replay_fnv1a64(const void *data, size_t len);
uint64_t ed_replay_fnv1a64_mix(uint64_t hash, const void *data, size_t len);
uint64_t ed_replay_frame_digest(const BowFrame *frame, uint64_t sim_digest);

/* Lifecycle & directory browser */
void     ed_replay_init(EdReplay *r, const char *replays_dir);
void     ed_replay_shutdown(EdReplay *r);
void     ed_replay_clear(EdReplay *r);
uint32_t ed_replay_scan_dir(EdReplay *r);

/* Atomic `.keys` persistence */
bool ed_replay_save(EdReplay *r, const char *path, char *err, size_t err_cap);
bool ed_replay_load(EdReplay *r, const char *path, char *err, size_t err_cap);
bool ed_replay_peek_header(const char *path, EdReplayHeader *out_hdr);

/* Recording */
bool ed_replay_record_begin(EdReplay *r, const EdReplayMeta *meta);
bool ed_replay_record_tick(EdReplay *r, const BowInput *in, uint64_t post_step_digest);
void ed_replay_record_end(EdReplay *r, uint64_t final_digest);

/* Playback, speed, scrub & determinism verification */
bool     ed_replay_play_begin(EdReplay *r, uint64_t initial_digest);
void     ed_replay_play_stop(EdReplay *r);
uint32_t ed_replay_steps_for_frame(EdReplay *r);
bool     ed_replay_play_next(EdReplay *r, BowInput *out_in);
bool     ed_replay_play_verify(EdReplay *r, uint64_t post_step_digest); /* false on mismatch */
void     ed_replay_set_paused(EdReplay *r, bool paused);
void     ed_replay_step_once(EdReplay *r);
void     ed_replay_set_speed(EdReplay *r, float speed);
void     ed_replay_scrub(EdReplay *r, uint32_t target_tick);
bool     ed_replay_consume_scrub(EdReplay *r, uint32_t *out_tick);
float    ed_replay_duration_s(const EdReplay *r);
float    ed_replay_cursor_s(const EdReplay *r);

/* Compact ed_ui widget block (call inside an active ed_ui panel). */
EdReplayPanelAction ed_replay_draw_panel(EdReplay *r, const EdReplayPanelCtx *ctx);

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* BOW_ED_REPLAY_H */
