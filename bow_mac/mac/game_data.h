#ifndef BOW_GAME_DATA_H
#define BOW_GAME_DATA_H

/*
 * SUNSTRING (bow v6) — Lore, Valley Level Data & Atomic Save Persistence
 *
 * Pure C23-safe header (no ObjC types required by callers). Implemented in
 * game_data.m using Foundation NSJSONSerialization and POSIX atomic rename.
 *
 *   - bow_lore_load()   : loads assets/levels/lore.json over exact §1.4 defaults
 *   - bow_valley_load() : loads assets/levels/valley.json over exact §3 defaults
 *   - bow_save_load()   : loads ~/Library/Application Support/bow/save.json with
 *                         CRC-32 verification, .bak recovery, and corrupt fallback
 *   - bow_save_write()  : writes save.json atomically (temp + fsync + .bak + rename)
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "game_abi.h"

#ifdef __cplusplus
extern "C" {
#endif

/* ============================================================================
 * 1. Lore Table (assets/levels/lore.json)
 * ============================================================================ */

#define BOW_LORE_MAX_ENTRIES   96u
#define BOW_LORE_NUM_CAP       16u
#define BOW_LORE_TITLE_CAP     64u
#define BOW_LORE_SUB_CAP       96u
#define BOW_LORE_LINE_CAP      256u

typedef enum BowLoreKind {
    BOW_LORE_NONE     = 0,
    BOW_LORE_CHAPTER  = 1, /* IDs 1..5   */
    BOW_LORE_SHRINE   = 2, /* IDs 10..14 */
    BOW_LORE_MONOLITH = 3, /* IDs 20..30 */
    BOW_LORE_SECRET   = 4, /* IDs 40..43 */
    BOW_LORE_BOSS     = 5, /* IDs 50..53 */
    BOW_LORE_PROMPT   = 6, /* IDs 60..68 */
} BowLoreKind;

typedef struct BowLoreEntry {
    uint32_t    id;
    BowLoreKind kind;
    char        num[BOW_LORE_NUM_CAP];     /* chapter numeral, e.g. "I" */
    char        title[BOW_LORE_TITLE_CAP]; /* display title */
    char        sub[BOW_LORE_SUB_CAP];     /* chapter/boss sub or shrine tag */
    char        line[BOW_LORE_LINE_CAP];   /* poetic inscription or prompt text */
} BowLoreEntry;

typedef struct BowLoreTable {
    uint32_t     schema;
    bool         loaded_from_file;
    char         title_name[BOW_LORE_TITLE_CAP];
    char         title_epigraph[BOW_LORE_TITLE_CAP];
    char         title_cta[BOW_LORE_TITLE_CAP];
    char         title_sandbox[BOW_LORE_TITLE_CAP];
    char         title_editor[BOW_LORE_TITLE_CAP];
    char         title_quit[BOW_LORE_TITLE_CAP];
    char         victory_title[BOW_LORE_TITLE_CAP];
    char         victory_sub[BOW_LORE_SUB_CAP];
    char         defeat_title[BOW_LORE_TITLE_CAP];
    char         defeat_sub[BOW_LORE_SUB_CAP];
    uint32_t     entry_count;
    BowLoreEntry entries[BOW_LORE_MAX_ENTRIES];
} BowLoreTable;

/* Populates `out` with the built-in SUNSTRING §1.4 lore strings. */
void bow_lore_init_defaults(BowLoreTable *out);

/*
 * Loads `lore.json` over built-in defaults. If `path_or_null` is NULL, searches
 * standard relative paths (assets/levels/lore.json, bow/assets/levels/lore.json,
 * and executable-relative). Returns true if a valid JSON file was loaded.
 */
bool bow_lore_load(const char *path_or_null, BowLoreTable *out);

/* Looks up any lore entry by numeric ID; returns NULL if absent. */
const BowLoreEntry *bow_lore_find(const BowLoreTable *table, uint32_t id);

/* Returns the single-line prompt string for ID (60..68), or NULL if absent. */
const char *bow_lore_prompt(const BowLoreTable *table, uint32_t id);

/* Maps a BOSS_PHASE_* value (from game_abi.h) to its boss lore entry (51..53). */
const BowLoreEntry *bow_lore_boss_for_phase(const BowLoreTable *table, uint32_t boss_phase);

/* ============================================================================
 * 2. Valley Level Data (assets/levels/valley.json)
 * ============================================================================ */

#define BOW_VALLEY_MAX_LANTERNS  4u
#define BOW_VALLEY_MAX_BRAZIERS  8u
#define BOW_VALLEY_MAX_ZONES     8u

typedef struct BowValleyPoint {
    float    x, y, z, radius;
    uint32_t id, flags, lore_id, pad0;
} BowValleyPoint;

typedef struct BowValleyZone {
    uint32_t id;
    char     name[48];
    float    min_x, max_x, min_z, max_z;
} BowValleyZone;

typedef struct BowValleyData {
    uint32_t       schema;
    bool           loaded_from_file;
    float          spawn_x, spawn_y, spawn_z, spawn_yaw, spawn_pitch;
    float          orrery_x, orrery_y, orrery_z, orrery_r;
    uint32_t       shrine_count;
    BowShrine      shrines[BOW_MAX_SHRINES];
    uint32_t       node_count;
    BowShrineNode  nodes[BOW_MAX_SHRINE_NODES];
    uint32_t       relic_count;
    BowRelic       relics[BOW_MAX_RELICS];
    BowValleyPoint opening_stele;
    uint32_t       lantern_count;
    BowValleyPoint lanterns[BOW_VALLEY_MAX_LANTERNS];
    uint32_t       brazier_count;
    BowValleyPoint braziers[BOW_VALLEY_MAX_BRAZIERS];
    uint32_t       zone_count;
    BowValleyZone  zones[BOW_VALLEY_MAX_ZONES];
} BowValleyData;

/* Populates `out` with the authoritative §3 Solen Vale coordinates. */
void bow_valley_init_defaults(BowValleyData *out);

/*
 * Loads `valley.json` over built-in defaults, tolerating both flat (x/y/z or
 * px/py/pz) and array (pos:[x,y,z]) coordinate schemas. Rejects non-finite
 * floats. Returns true if a valid JSON file was loaded.
 */
bool bow_valley_load(const char *path_or_null, BowValleyData *out);

/* ============================================================================
 * 3. Atomic Save Persistence (~/Library/Application Support/bow/save.json)
 * ============================================================================ */

typedef enum BowSaveStatus {
    BOW_SAVE_OK               = 0, /* loaded and verified from save.json */
    BOW_SAVE_MISSING          = 1, /* file did not exist; defaults applied */
    BOW_SAVE_RECOVERED_BACKUP = 2, /* primary corrupt; restored from save.json.bak */
    BOW_SAVE_CORRUPT_RESET    = 3, /* primary (and any .bak) corrupt; defaults applied */
    BOW_SAVE_IO_ERROR         = 4, /* invalid args or unrecoverable I/O error */
} BowSaveStatus;

/* IEEE 802.3 CRC-32 over bytes [0, offsetof(BowSaveState, crc32)) (124 B). */
uint32_t bow_save_crc32(const BowSaveState *state);

/* Fills `out` with clean default save values and a valid CRC-32. */
void bow_save_init_defaults(BowSaveState *out);

/* Validates magic, version, finite floats, field bounds, and CRC-32. */
bool bow_save_validate(const BowSaveState *state);

/*
 * Writes the default path `~/Library/Application Support/bow/save.json` into
 * `buf` (NUL-terminated). Returns true if it fit within `cap`.
 */
bool bow_save_default_path(char *buf, size_t cap);

/*
 * Loads `save.json` (or default path when `path_or_null == NULL`).
 * Always leaves `out` in a valid, CRC-stamped state (even on missing/corrupt).
 * On corruption, preserves the bad file as `<path>.corrupt` (best-effort) and
 * attempts `<path>.bak` before resetting to defaults.
 * Returns true for BOW_SAVE_OK and BOW_SAVE_RECOVERED_BACKUP.
 */
bool bow_save_load(const char *path_or_null, BowSaveState *out, BowSaveStatus *out_status);

/*
 * Atomically writes `in` to `save.json` (or default path when NULL):
 * stamps magic/version/CRC-32, writes `<path>.tmp.<pid>`, fsyncs, backs up any
 * existing valid `<path>` to `<path>.bak`, and renames into place.
 */
bool bow_save_write(const char *path_or_null, const BowSaveState *in);

/* Computes fallback S/A/B/C grade (BOW_GRADE_*) for Victory cards. */
uint32_t bow_save_compute_grade(float elapsed_s,
                                uint32_t freed_count,
                                uint32_t relics_mask,
                                uint32_t shrines_lit_mask,
                                uint32_t run_flags);

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* BOW_GAME_DATA_H */