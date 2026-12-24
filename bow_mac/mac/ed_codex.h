#ifndef BOW_ED_CODEX_H
#define BOW_ED_CODEX_H

/*
 * SUNSTRING — In-Game Lore Codex, Quiver/Combo Compendium & 8-Creature Bestiary
 *
 * Atmospheric dark-obsidian & antique-gold modal journal toggled with `J`.
 * Built strictly on `ed_ui.h` (logical Retina points, top-left origin,
 * `ED_FONT_SERIF` for inscriptions and headings), `game_abi.h`, and `horde_abi.h`.
 *
 * Pure C23-safe header (no Objective-C types). Implemented in `ed_codex.m`
 * using Foundation NSJSONSerialization for optional `lore.json` loading over
 * complete built-in SUNSTRING fallback entries.
 *
 * Four tabs:
 *   0. Chronicle       — 5 Chapters + 12 Relic & Stele entries, X / 10 Relics
 *                        progress bar, subtle Reveal All toggle, serif reader.
 *   1. Shrines         — The Four Cleat-Shrines binding the Helion Orrery,
 *                        BOUND/UNBOUND badges, bearing/coords, arrow rewards,
 *                        Dawn Ally wave progression (60 -> 180 -> 500 -> 2,500).
 *   2. Quiver & Combos — All 6 magical arrows (keys 1..6, stat bars, unlock
 *                        state, flavor) + 5 Elemental Combo Recipe Cards.
 *   3. Bestiary        — All 8 rigged creatures (6 Rift foes + 2 Dawn allies)
 *                        with live `HordeArchSpec` stat bars, weakpoint &
 *                        tactical notes, and poetic SUNSTRING lore.
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "ed_ui.h"
#include "game_abi.h"
#include "horde_abi.h"

#ifdef __cplusplus
extern "C" {
#endif

/* -------------------------------------------------------------------------- */
/* 1. Constants & Enums                                                       */
/* -------------------------------------------------------------------------- */

#define ED_CODEX_CHAPTER_COUNT     5u
#define ED_CODEX_RELIC_COUNT       BOW_MAX_RELICS     /* 10 collectible relics */
#define ED_CODEX_ENTRY_COUNT       12u                /* 1 opening + 10 relics + 1 sanctum stele */
#define ED_CODEX_SHRINE_COUNT      BOW_MAX_SHRINES    /* 4 Cleat-Shrines */
#define ED_CODEX_ARROW_COUNT       ARROW_KIND_COUNT_V6 /* 6 magical arrows */
#define ED_CODEX_COMBO_COUNT       5u
#define ED_CODEX_CREATURE_COUNT    HORDE_ARCH_COUNT   /* 8 rigged creatures */

#define ED_CODEX_NUM_CAP           16u
#define ED_CODEX_TITLE_CAP         64u
#define ED_CODEX_SUB_CAP           96u
#define ED_CODEX_LINE_CAP          288u
#define ED_CODEX_NOTE_CAP          384u
#define ED_CODEX_PATH_CAP          256u

typedef enum : uint8_t {
    ED_CODEX_TAB_CHRONICLE = 0u,
    ED_CODEX_TAB_SHRINES   = 1u,
    ED_CODEX_TAB_QUIVER    = 2u,
    ED_CODEX_TAB_BESTIARY  = 3u,
    ED_CODEX_TAB_COUNT     = 4u
} EdCodexTab;

typedef enum : uint8_t {
    ED_CODEX_ENTRY_STELE = 0u, /* non-collectible lore stele (M0, Fourth Ring) */
    ED_CODEX_ENTRY_RELIC = 1u  /* collectible relic R1..R10 (counts toward X/10) */
} EdCodexEntryKind;

/* Return bitmask from ed_codex_draw_modal / ed_codex_draw_embedded */
enum : uint32_t {
    ED_CODEX_ACT_NONE          = 0u,
    ED_CODEX_ACT_CLOSED        = 1u << 0,
    ED_CODEX_ACT_TAB_CHANGED   = 1u << 1,
    ED_CODEX_ACT_SEL_CHANGED   = 1u << 2,
    ED_CODEX_ACT_REVEAL_TOGGLE = 1u << 3,
    ED_CODEX_ACT_SELECT_ARROW  = 1u << 4  /* caller may inspect c->sel_arrow */
};

/* -------------------------------------------------------------------------- */
/* 2. Loaded Lore Records & Per-Frame Snapshot                                */
/* -------------------------------------------------------------------------- */

typedef struct EdCodexChapter {
    uint32_t id; /* 1..5 */
    char     num[ED_CODEX_NUM_CAP];
    char     title[ED_CODEX_TITLE_CAP];
    char     sub[ED_CODEX_SUB_CAP];
    char     body[ED_CODEX_NOTE_CAP];
} EdCodexChapter;

typedef struct EdCodexLoreItem {
    uint32_t         lore_id;   /* 20 (M0), 21..30 (R1..R10), 14 (Fourth Ring) */
    int32_t          relic_idx; /* 0..9 for relics, -1 for steles */
    EdCodexEntryKind kind;
    uint8_t          pad0, pad1, pad2;
    float            x, y, z;
    char             code[ED_CODEX_NUM_CAP];
    char             title[ED_CODEX_TITLE_CAP];
    char             zone[ED_CODEX_TITLE_CAP];
    char             blessing[ED_CODEX_SUB_CAP];
    char             hint[ED_CODEX_SUB_CAP];
    char             line[ED_CODEX_LINE_CAP];
    char             note[ED_CODEX_NOTE_CAP];
} EdCodexLoreItem;

typedef struct EdCodexShrineLore {
    uint32_t lore_id; /* 10..13 */
    char     title[ED_CODEX_TITLE_CAP];
    char     tag[ED_CODEX_SUB_CAP];
    char     line[ED_CODEX_LINE_CAP];
} EdCodexShrineLore;

/*
 * Read-only per-frame game snapshot fed to `ed_codex_draw_modal`.
 * Every pointer is optional (NULL-safe); zero-initialized works cleanly.
 * When `hud`, `shrines`, `relics`, or `save` are supplied, their fields are
 * merged (bitwise OR for discovery masks, live values for coords/phases).
 */
typedef struct EdCodexSnapshot {
    const BowHudState   *hud;
    const BowShrine     *shrines;
    uint32_t             shrine_count;
    const BowRelic      *relics;
    uint32_t             relic_count;
    const BowSaveState  *save;
    const HordeArchSpec *arch_specs;      /* NULL -> built-in default 8 specs */
    uint32_t             arch_spec_count; /* expected HORDE_ARCH_COUNT (8) */

    /* Optional direct overrides / standalone masks */
    uint32_t             chapter;              /* 1..5 (0 -> inferred) */
    uint32_t             shrines_lit_mask;     /* bits 0..3 */
    uint32_t             relics_mask;          /* bits 0..9 */
    uint32_t             unlocked_arrows_mask; /* bits 0..5 (bit 0 always on) */
    uint32_t             secrets_mask;         /* bit 1 -> Fourth Ring / Tarn */
    uint32_t             horde_alive;
    uint32_t             ally_alive;
    uint32_t             freed_count;

    /* Optional player pose for live shrine bearing & distance */
    float                player_x;
    float                player_z;
    float                time_s;
    bool                 has_player;

    /* Mode flags controlling the subtle `Reveal All` toggle */
    bool                 is_sandbox;
    bool                 is_editor;
    bool                 strict_story; /* if true and not sandbox/editor, hides Reveal All */
} EdCodexSnapshot;

/* Persistent UI & lore state for the Codex modal. Zero-init or call ed_codex_init. */
typedef struct EdCodex {
    bool              initialized;
    bool              modal_open;
    bool              reveal_all;
    bool              lore_from_file;
    EdCodexTab        tab;
    uint8_t           sel_is_entry; /* 0 = chapter [0..4], 1 = relic/stele [0..11] */
    uint8_t           sel_chapter;  /* 0..4 */
    uint8_t           sel_entry;    /* 0..11 */
    uint8_t           sel_shrine;   /* 0..3 */
    uint8_t           sel_arrow;    /* 0..5 */
    uint8_t           sel_creature; /* 0..7 (display order: 6 Rift, 2 Dawn) */
    uint8_t           pad0;
    uint32_t          open_frames;  /* prevents same-frame J toggle bounce */

    /* Independent scroll offsets (logical pt) */
    float             scroll_chron_list;
    float             scroll_chron_body;
    float             scroll_shrines;
    float             scroll_quiver_l;
    float             scroll_quiver_r;
    float             scroll_best_list;
    float             scroll_best_body;

    /* Loaded (or built-in fallback) lore strings */
    char              title_name[ED_CODEX_TITLE_CAP];
    char              title_epigraph[ED_CODEX_TITLE_CAP];
    char              lore_source[ED_CODEX_PATH_CAP];
    EdCodexChapter    chapters[ED_CODEX_CHAPTER_COUNT];
    EdCodexLoreItem   entries[ED_CODEX_ENTRY_COUNT];
    EdCodexShrineLore shrines[ED_CODEX_SHRINE_COUNT];
} EdCodex;

/* -------------------------------------------------------------------------- */
/* 3. Lifecycle, Lore Loading & Drawing API                                   */
/* -------------------------------------------------------------------------- */

/* Initializes state and populates built-in SUNSTRING lore, then tries to load
 * `assets/lore.json` / `assets/levels/lore.json` (graceful fallback on miss). */
void     ed_codex_init(EdCodex *c);

/* Reloads lore from `path_or_null` (or standard search paths when NULL) over
 * built-in defaults. Returns true if a valid JSON file was parsed. */
bool     ed_codex_load_lore(EdCodex *c, const char *path_or_null);

/* Convenience open/close/tab helpers. */
void     ed_codex_open(EdCodex *c, EdCodexTab tab);
void     ed_codex_close(EdCodex *c);
bool     ed_codex_toggle(EdCodex *c);
void     ed_codex_set_reveal_all(EdCodex *c, bool reveal);

/* Checks edge-triggered `J` (no modifiers, no active text input) and toggles
 * `c->modal_open`. Returns true if the open state changed. */
bool     ed_codex_handle_hotkey(EdCodex *c, const EdInput *in);

/* Draws the centered dark-obsidian & antique-gold modal journal when `*open`
 * (or `c->modal_open` when `open == NULL`) is true. Returns ED_CODEX_ACT_*. */
uint32_t ed_codex_draw_modal(EdCodex *c, const EdCodexSnapshot *snap, bool *open);

/* Draws the Codex folio directly inside `rect` (for embedded editor panels). */
uint32_t ed_codex_draw_embedded(EdCodex *c, const EdCodexSnapshot *snap, EdRect rect);

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* BOW_ED_CODEX_H */