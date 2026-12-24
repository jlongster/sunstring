#ifndef BOW_ED_FEATS_H
#define BOW_ED_FEATS_H

/*
 * SUNSTRING — 12 Feats (Achievements) & Lifetime Run-Stats Ledger (`ed_feats.h`)
 *
 * - 12 evocative SUNSTRING feats with monotonic progress tracking and unlock
 *   timestamps (dark-obsidian & antique-gold folio matching `ed_codex`).
 * - Lifetime run-stats ledger: total freed, arrows loosed, weakpoint crits,
 *   shrines unbound, combos, peak allies, relics, victories, best victory time,
 *   and best grade (S+ .. F).
 * - Persistent APFS-safe atomic JSON at `~/Library/Application Support/bow/feats.json`
 *   gated by `auto_persist` (defaults to false; keep false in headless / --shot).
 * - Non-intrusive top-right golden-hour unlock toast (3.8 s slide/fade, queued
 *   FIFO so multiple simultaneous unlocks never stack).
 * - Pure C23-safe header (zero Objective-C types, zero 3-lane vectors).
 *   Implemented in `ed_feats.m` (ObjC ARC, `-Wall -Wextra -Werror`).
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "ed_ui.h"

#ifdef __cplusplus
extern "C" {
#endif

/* -------------------------------------------------------------------------- */
/* 1. Constants & Enums                                                       */
/* -------------------------------------------------------------------------- */

#define ED_FEATS_SCHEMA       1u
#define ED_FEATS_COUNT        12u
#define ED_FEATS_PATH_MAX     512u
#define ED_FEATS_STATUS_MAX   160u
#define ED_FEATS_GRADE_CAP    8u
#define ED_FEATS_TOAST_CAP    16u
#define ED_FEATS_TOAST_DUR_S  3.8f

typedef enum : uint8_t {
    ED_FEAT_FIRST_CHORD    = 0u,  /* First Chord: first Rift foe felled */
    ED_FEAT_FOUR_KNOTS     = 1u,  /* Four Knots Cut (Unbound I-IV): 4 shrines */
    ED_FEAT_SOLAR_COLLAPSE = 2u,  /* Solar Collapse: elemental combo */
    ED_FEAT_EAGLES_PERCH   = 3u,  /* Eagle's Perch: kill from watchtower */
    ED_FEAT_DEADEYE        = 4u,  /* Deadeye: 10 weakpoint crits */
    ED_FEAT_STILLNESS      = 5u,  /* Stillness: mid-air Focus-Time kill */
    ED_FEAT_DAWNS_VANGUARD = 6u,  /* Dawn's Vanguard: 500+ allies */
    ED_FEAT_PELENNOR       = 7u,  /* Pelennor: 1,000+ freed */
    ED_FEAT_ARCHIVIST      = 8u,  /* Archivist: 10/10 relics */
    ED_FEAT_SUNSTRING      = 9u,  /* Sunstring: defeat Vael / Radiant Dawn */
    ED_FEAT_ECLIPSE_BORN   = 10u, /* Eclipse-Born: win on Eclipse difficulty */
    ED_FEAT_WORLDSMITH     = 11u, /* Worldsmith: open the 3D Editor */
    ED_FEAT_COUNT          = 12u
} EdFeatId;

typedef enum : uint8_t {
    ED_FEATS_FILTER_ALL      = 0u,
    ED_FEATS_FILTER_UNLOCKED = 1u,
    ED_FEATS_FILTER_LOCKED   = 2u,
    ED_FEATS_FILTER_COUNT    = 3u
} EdFeatsFilter;

/* Return bitmask from ed_feats_draw_modal / ed_feats_draw_embedded */
enum : uint32_t {
    ED_FEATS_ACT_NONE           = 0u,
    ED_FEATS_ACT_CLOSED         = 1u << 0,
    ED_FEATS_ACT_FILTER_CHANGED = 1u << 1,
    ED_FEATS_ACT_SAVED          = 1u << 2,
    ED_FEATS_ACT_RESET          = 1u << 3
};

/* -------------------------------------------------------------------------- */
/* 2. Metadata, Stats & State Structs (ZERO 3-lane vectors)                   */
/* -------------------------------------------------------------------------- */

typedef struct EdFeatDesc {
    EdFeatId    id;
    uint8_t     pad0, pad1, pad2;
    uint32_t    target;       /* 1 for one-shot feats, >1 for tracked counters */
    const char *slug;         /* stable JSON key */
    const char *title;        /* display title (printable ASCII) */
    const char *tag;          /* short category/subtitle badge */
    const char *desc;         /* concise requirement description */
    uint32_t    accent_col;   /* sRGB 0xAARRGGBB medallion accent */
} EdFeatDesc;

typedef struct EdFeatEntry {
    bool     unlocked;
    uint8_t  pad0, pad1, pad2;
    uint32_t progress;        /* clamped to [0, desc.target] */
    uint64_t unlocked_unix_s; /* UTC epoch seconds, 0 if locked/unknown */
} EdFeatEntry;

typedef struct EdFeatStats {
    uint64_t total_freed;
    uint64_t arrows_loosed;
    uint64_t crits;
    uint64_t shrines_unbound;
    uint64_t combos_triggered;
    uint64_t kills_watchtower;
    uint64_t kills_focus_air;
    uint32_t peak_allies;
    uint32_t relics_found;
    uint32_t runs_completed;
    uint32_t victories;
    uint32_t eclipse_victories;
    uint32_t pad0;
    double   best_victory_s;  /* <= 0.0 when no victory recorded yet */
    char     best_grade[ED_FEATS_GRADE_CAP]; /* e.g. "S+", "S", "A", or "" */
} EdFeatStats;

typedef struct EdFeats {
    bool          initialized;
    bool          modal_open;
    bool          auto_persist;     /* false in headless / --editor-shot */
    bool          dirty;
    bool          suppress_toasts;
    bool          loaded_from_disk;
    bool          preview_seeded;
    EdFeatsFilter filter;

    uint32_t      open_frames;
    float         scroll_y;

    EdFeatEntry   entries[ED_FEATS_COUNT];
    EdFeatStats   stats;

    /* Queued top-right golden-hour unlock toast (FIFO, never stacks) */
    uint8_t       toast_queue[ED_FEATS_TOAST_CAP];
    uint8_t       toast_head;
    uint8_t       toast_count;
    uint8_t       pad_t0, pad_t1;
    int32_t       toast_active;     /* EdFeatId or -1 when idle */
    float         toast_elapsed_s;
    float         toast_gap_s;

    /* Persistence & status */
    char          file_path[ED_FEATS_PATH_MAX];
    char          status[ED_FEATS_STATUS_MAX];
    bool          status_is_err;
    uint8_t       pad_s[3];
} EdFeats;

/* -------------------------------------------------------------------------- */
/* 3. Lifecycle & Persistence                                                 */
/* -------------------------------------------------------------------------- */

const EdFeatDesc *ed_feats_desc(EdFeatId id);
bool              ed_feats_default_path(char *out, size_t cap);

/* Initializes state (auto_persist = false). Optionally loads from disk. */
void ed_feats_init(EdFeats *f, const char *path_or_null, bool load_from_disk);
bool ed_feats_load(EdFeats *f, const char *path_or_null);
bool ed_feats_save(EdFeats *f, const char *path_or_null);
/* Saves only when `f->dirty && f->auto_persist`. */
void ed_feats_flush(EdFeats *f);
/* Clears all feats and lifetime stats (saves only if `auto_persist`). */
void ed_feats_reset(EdFeats *f);
/* Populates an in-memory showcase state (never writes disk, disables auto_persist). */
void ed_feats_seed_preview(EdFeats *f);

/* -------------------------------------------------------------------------- */
/* 4. Queries, Unlocks & Run-Stat Recording                                   */
/* -------------------------------------------------------------------------- */

uint32_t ed_feats_unlocked_count(const EdFeats *f);
bool     ed_feats_is_unlocked(const EdFeats *f, EdFeatId id);

/* Returns true iff newly unlocked this call (queues toast & auto-saves if enabled). */
bool ed_feats_unlock(EdFeats *f, EdFeatId id);
/* Monotonic progress setter/adder; unlocks automatically when >= target. */
bool ed_feats_set_progress(EdFeats *f, EdFeatId id, uint32_t value);
bool ed_feats_add_progress(EdFeats *f, EdFeatId id, uint32_t delta);

/* Convenience stat hooks for host_mac.m (high-frequency hooks defer fsync
 * until an unlock occurs or ed_feats_flush() is called). */
void ed_feats_record_arrow(EdFeats *f, uint32_t count);
void ed_feats_record_crit(EdFeats *f, uint32_t count);
void ed_feats_record_freed(EdFeats *f, uint32_t delta);
void ed_feats_record_shrine(EdFeats *f, uint32_t lit_count_in_run, uint32_t newly_unbound_delta);
void ed_feats_record_allies(EdFeats *f, uint32_t active_allies);
void ed_feats_record_relics(EdFeats *f, uint32_t relics_count);
void ed_feats_record_combo(EdFeats *f, bool is_solar_collapse);
void ed_feats_record_kill(EdFeats *f, bool from_watchtower, bool midair_focus);
void ed_feats_record_victory(EdFeats *f, double time_s, const char *grade, bool eclipse_difficulty);

/* -------------------------------------------------------------------------- */
/* 5. Modal, Embedded Folio & Queued Unlock Toast UI                          */
/* -------------------------------------------------------------------------- */

void     ed_feats_open(EdFeats *f);
void     ed_feats_close(EdFeats *f);
bool     ed_feats_toggle(EdFeats *f);
void     ed_feats_clear_toasts(EdFeats *f);

/* Draws the centered dark-obsidian & antique-gold modal when `*open`
 * (or `f->modal_open` when `open == NULL`) is true. Returns ED_FEATS_ACT_*. */
uint32_t ed_feats_draw_modal(EdFeats *f, bool *open);

/* Draws the Feats & Run-Stats ledger directly inside `rect`. */
uint32_t ed_feats_draw_embedded(EdFeats *f, EdRect rect);

/* Advances and draws the non-intrusive top-right golden-hour unlock toast
 * (3.8 s per feat, queued FIFO, never stacks, never captures input). */
void     ed_feats_draw_toast(EdFeats *f, float dt);

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* BOW_ED_FEATS_H */
