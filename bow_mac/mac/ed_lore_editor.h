#ifndef BOW_ED_LORE_EDITOR_H
#define BOW_ED_LORE_EDITOR_H

/*
 * SUNSTRING — In-Engine Story, Lore & Stele Writer (`ed_lore_editor.h`)
 *
 * Live narrative editor matching `assets/levels/lore.json` (schema 1):
 *   - Categories: chapters, shrines, monoliths (steles & relics), secrets,
 *     bosses, dawn, prompts, and endings.
 *   - Entry browser with category filter, search box, dirty dot, art-lint dot,
 *     +New, Duplicate, Delete, Revert (entry & all), and atomic Save lore.json
 *     (mkstemp + fsync + rename).
 *   - Preserves `schema`, `title`, and all unknown top-level (and per-entry)
 *     JSON keys. Automatically routes saves to
 *     `~/Library/Application Support/bow/lore.json` when inside a signed `.app`
 *     bundle (or targeting a file inside one).
 *   - Editable fields: id, category, act/chapter (num), title, subtitle/speaker
 *     (sub/tag/speaker), and a multi-line UTF-8 `body` buffer with blinking
 *     caret, selection, word-wrap, click/drag/double/triple-click, scroll,
 *     Cmd+C/V/X/A (NSPasteboard), 32-step undo/redo (Cmd+Z / Cmd+Shift+Z),
 *     Cmd+S save, and live char / word / estimated-read-time (s) badge.
 *   - Live SUNSTRING Georgia-Serif Preview Card (dark-obsidian & double-hairline
 *     antique-gold, `ED_FONT_SERIF`) with toggle:
 *       Stele Card | Codex Page | Subtitle Banner
 *   - Art-Direction Lint Pill warning on "blue crystal", "cyan", "skitterer",
 *     or "manta" (case-insensitive).
 *   - `on_saved` callback so `ed_codex` reloads immediately after save.
 *
 * Invariants:
 *   - Pure C23-safe header (no Objective-C types).
 *   - Depends only on `ed_ui.h`. Zero 3-lane vectors.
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

#define ED_LORE_MAX_ENTRIES   256u
#define ED_LORE_UNDO_CAP      32u
#define ED_LORE_ID_CAP        32u
#define ED_LORE_ACT_CAP       32u
#define ED_LORE_TITLE_CAP     128u
#define ED_LORE_SUB_CAP       160u
#define ED_LORE_BODY_CAP      2048u
#define ED_LORE_SEARCH_CAP    64u
#define ED_LORE_PATH_CAP      512u
#define ED_LORE_STATUS_CAP    192u
#define ED_LORE_MAX_WRAP      256u

typedef enum : uint8_t {
    ED_LORE_CAT_CHAPTER  = 0u, /* chapters:  { num, title, sub, [body] } */
    ED_LORE_CAT_SHRINE   = 1u, /* shrines:   { title, tag, line } */
    ED_LORE_CAT_MONOLITH = 2u, /* monoliths: { title, line, [speaker, chapter] } */
    ED_LORE_CAT_SECRET   = 3u, /* secrets:   { title, line, [sub, chapter] } */
    ED_LORE_CAT_BOSS     = 4u, /* bosses:    { title, sub, [line, chapter] } */
    ED_LORE_CAT_DAWN     = 5u, /* dawn:      { title, tag, line } */
    ED_LORE_CAT_PROMPT   = 6u, /* prompts:   "<string>" */
    ED_LORE_CAT_ENDING   = 7u, /* endings:   <id>_title / <id>_sub */
    ED_LORE_CAT_COUNT    = 8u
} EdLoreCategory;

typedef enum : uint8_t {
    ED_LORE_FILTER_ALL      = 0u,
    ED_LORE_FILTER_CHAPTER  = 1u,
    ED_LORE_FILTER_SHRINE   = 2u,
    ED_LORE_FILTER_MONOLITH = 3u,
    ED_LORE_FILTER_SECRET   = 4u,
    ED_LORE_FILTER_BOSS     = 5u,
    ED_LORE_FILTER_DAWN     = 6u,
    ED_LORE_FILTER_PROMPT   = 7u,
    ED_LORE_FILTER_ENDING   = 8u,
    ED_LORE_FILTER_COUNT    = 9u
} EdLoreFilter;

typedef enum : uint8_t {
    ED_LORE_PREV_STELE    = 0u, /* Stele Card */
    ED_LORE_PREV_CODEX    = 1u, /* Codex Page */
    ED_LORE_PREV_SUBTITLE = 2u, /* Subtitle Banner */
    ED_LORE_PREV_COUNT    = 3u
} EdLorePreviewMode;

/* Art-direction lint bitmask */
enum : uint32_t {
    ED_LORE_LINT_NONE         = 0u,
    ED_LORE_LINT_BLUE_CRYSTAL = 1u << 0, /* "blue crystal" */
    ED_LORE_LINT_CYAN         = 1u << 1, /* "cyan" */
    ED_LORE_LINT_SKITTERER    = 1u << 2, /* "skitterer" */
    ED_LORE_LINT_MANTA        = 1u << 3  /* "manta" */
};

/* Action bitmask returned by ed_lore_editor_draw / draw_modal */
enum : uint32_t {
    ED_LORE_ACT_NONE        = 0u,
    ED_LORE_ACT_SEL_CHANGED = 1u << 0,
    ED_LORE_ACT_EDITED      = 1u << 1,
    ED_LORE_ACT_CREATED     = 1u << 2,
    ED_LORE_ACT_DUPLICATED  = 1u << 3,
    ED_LORE_ACT_DELETED     = 1u << 4,
    ED_LORE_ACT_REVERTED    = 1u << 5,
    ED_LORE_ACT_SAVED       = 1u << 6,
    ED_LORE_ACT_SAVE_FAILED = 1u << 7,
    ED_LORE_ACT_CLOSED      = 1u << 8
};

/* -------------------------------------------------------------------------- */
/* 2. Data Structures & Callbacks                                             */
/* -------------------------------------------------------------------------- */

/* Fired immediately after a successful atomic save (e.g. reload ed_codex). */
typedef void (*EdLoreSavedFn)(const char *saved_path, void *userdata);

typedef struct EdLoreEntry {
    uint32_t       uid;           /* stable runtime identity for dirty/undo */
    EdLoreCategory category;
    EdLoreCategory orig_category; /* category at last load/save (for extra keys) */
    uint8_t        had_orig;      /* 1 if present in last loaded/saved JSON */
    uint8_t        pad0;
    char           orig_id[ED_LORE_ID_CAP];
    char           id[ED_LORE_ID_CAP];
    char           act[ED_LORE_ACT_CAP];     /* chapter num ("I") or act/chapter */
    char           title[ED_LORE_TITLE_CAP];
    char           subtitle[ED_LORE_SUB_CAP]; /* sub / tag / speaker */
    char           body[ED_LORE_BODY_CAP];    /* line / body / prompt / ending sub */
} EdLoreEntry;

typedef struct EdLoreStats {
    uint32_t chars;       /* UTF-8 codepoint count */
    uint32_t bytes;       /* UTF-8 byte length (excl. NUL) */
    uint32_t words;       /* whitespace-delimited word count */
    uint32_t lines;       /* hard line count (>= 1 when non-empty) */
    float    read_time_s; /* estimated read time in seconds (~200 WPM) */
} EdLoreStats;

typedef struct EdLoreUndoStep {
    uint32_t       entry_uid;
    uint32_t       caret;
    uint32_t       sel_anchor;
    EdLoreCategory category;
    uint8_t        pad0, pad1, pad2;
    char           id[ED_LORE_ID_CAP];
    char           act[ED_LORE_ACT_CAP];
    char           title[ED_LORE_TITLE_CAP];
    char           subtitle[ED_LORE_SUB_CAP];
    char           body[ED_LORE_BODY_CAP];
} EdLoreUndoStep;

typedef struct EdLoreEditor {
    /* Heap-allocated arrays (allocated in init, freed in shutdown) */
    EdLoreEntry    *entries;
    EdLoreEntry    *saved;
    EdLoreUndoStep *undo;
    EdLoreUndoStep *redo;
    char           *raw_json;     /* last loaded/saved JSON for preserving unknown keys */
    size_t          raw_json_len;

    uint32_t        count;
    uint32_t        saved_count;
    uint32_t        next_uid;
    int32_t         selected;     /* index into entries[], or -1 */

    /* 32-step undo/redo stacks (scoped to currently selected entry) */
    uint32_t        undo_count;
    uint32_t        redo_count;
    uint32_t        undo_entry_uid;
    float           last_type_time_s;
    uint8_t         last_edit_kind; /* 0=none, 1=char, 2=backspace, 3=other */
    uint8_t         pad0, pad1, pad2;

    /* Multi-line body editor state (UTF-8 byte offsets) */
    uint32_t        caret;
    uint32_t        sel_anchor;
    float           preferred_x;
    float           body_scroll_y;
    float           caret_blink_s;
    float           time_s;
    bool            body_focused;
    bool            body_dragging;
    bool            body_reveal_caret;
    bool            list_dragging_sb;
    float           list_sb_grab;

    /* Browser & preview UI state */
    int32_t           filter;       /* EdLoreFilter */
    EdLorePreviewMode preview_mode;
    bool              initialized;
    bool              modal_open;
    bool              loaded_from_file;
    bool              routed_app_support;
    bool              status_is_err;
    uint8_t           pad3, pad4;
    float             list_scroll_y;
    float             preview_scroll_y;
    float             status_timer_s;
    uint32_t          save_seq;
    int32_t           schema_version;

    /* Callbacks */
    EdLoreSavedFn   on_saved;
    void           *on_saved_user;

    /* Paths, title metadata & buffers */
    char            search[ED_LORE_SEARCH_CAP];
    char            title_name[ED_LORE_TITLE_CAP];
    char            title_epigraph[ED_LORE_TITLE_CAP];
    char            source_path[ED_LORE_PATH_CAP];
    char            last_saved_path[ED_LORE_PATH_CAP];
    char            status[ED_LORE_STATUS_CAP];
} EdLoreEditor;

/* -------------------------------------------------------------------------- */
/* 3. Lifecycle, Callbacks & Metadata                                         */
/* -------------------------------------------------------------------------- */

/* Allocates buffers and optionally loads `path_or_null` (or standard search
 * paths when `load_now` is true and `path_or_null` is NULL). */
bool ed_lore_editor_init(EdLoreEditor *ed, const char *path_or_null, bool load_now);
void ed_lore_editor_shutdown(EdLoreEditor *ed);

void ed_lore_editor_set_on_saved(EdLoreEditor *ed, EdLoreSavedFn fn, void *userdata);

const char *ed_lore_category_name(EdLoreCategory cat);
const char *ed_lore_category_short(EdLoreCategory cat);
const char *ed_lore_category_json_key(EdLoreCategory cat);

/* -------------------------------------------------------------------------- */
/* 4. Load, Path Resolution & Atomic Save                                     */
/* -------------------------------------------------------------------------- */

/* Resolves `~/Library/Application Support/bow/lore.json`. */
bool ed_lore_editor_app_support_path(char *out, size_t cap);

/* Returns true if `path` lies inside a signed `.app` bundle (contains
 * `Contents/_CodeSignature`), or if `path` is NULL/empty and the running
 * main bundle is a signed `.app` bundle. */
bool ed_lore_editor_is_signed_app_bundle(const char *path_or_null);

/* Resolves the destination path for saving `lore.json`. Routes to
 * `~/Library/Application Support/bow/lore.json` when inside a signed `.app`
 * bundle (setting `*out_routed = true`). */
bool ed_lore_editor_resolve_save_path(const EdLoreEditor *ed,
                                      const char *path_or_null,
                                      char *out, size_t cap,
                                      bool *out_routed);

/* Loads `lore.json` from `path_or_null` (or standard search paths when NULL). */
bool ed_lore_editor_load(EdLoreEditor *ed, const char *path_or_null);

/* Atomically writes `lore.json` (mkstemp + fsync + rename), preserving unknown
 * top-level and per-entry JSON keys. Invokes `on_saved` on success. */
bool ed_lore_editor_save(EdLoreEditor *ed, const char *path_or_null);

/* -------------------------------------------------------------------------- */
/* 5. Entry CRUD, Selection & Dirty Queries                                   */
/* -------------------------------------------------------------------------- */

bool     ed_lore_editor_select(EdLoreEditor *ed, int32_t idx);
int32_t  ed_lore_editor_new_entry(EdLoreEditor *ed, EdLoreCategory cat);
int32_t  ed_lore_editor_duplicate(EdLoreEditor *ed, int32_t idx);
bool     ed_lore_editor_delete(EdLoreEditor *ed, int32_t idx);
bool     ed_lore_editor_revert_entry(EdLoreEditor *ed, int32_t idx);
bool     ed_lore_editor_revert_all(EdLoreEditor *ed);

bool     ed_lore_editor_is_entry_dirty(const EdLoreEditor *ed, int32_t idx);
bool     ed_lore_editor_is_dirty(const EdLoreEditor *ed);
uint32_t ed_lore_editor_dirty_count(const EdLoreEditor *ed);
bool     ed_lore_editor_has_duplicate_id(const EdLoreEditor *ed, int32_t idx);
bool     ed_lore_editor_wants_text(const EdLoreEditor *ed);

/* -------------------------------------------------------------------------- */
/* 6. Multi-Line Body Editing, Clipboard & 32-Step Undo                       */
/* -------------------------------------------------------------------------- */

void ed_lore_editor_push_undo(EdLoreEditor *ed);
bool ed_lore_editor_undo(EdLoreEditor *ed);
bool ed_lore_editor_redo(EdLoreEditor *ed);

bool ed_lore_editor_body_insert(EdLoreEditor *ed, const char *utf8, size_t len);
bool ed_lore_editor_body_delete_sel(EdLoreEditor *ed);
void ed_lore_editor_body_select_all(EdLoreEditor *ed);
bool ed_lore_editor_body_copy(const EdLoreEditor *ed);
bool ed_lore_editor_body_cut(EdLoreEditor *ed);
bool ed_lore_editor_body_paste(EdLoreEditor *ed);

/* -------------------------------------------------------------------------- */
/* 7. Stats & Art-Direction Lint                                              */
/* -------------------------------------------------------------------------- */

EdLoreStats ed_lore_editor_compute_stats(const char *utf8);
uint32_t    ed_lore_editor_lint_text(const char *utf8);
uint32_t    ed_lore_editor_lint_entry(const EdLoreEntry *entry);
uint32_t    ed_lore_editor_lint_all(const EdLoreEditor *ed, uint32_t *out_flagged_count);
size_t      ed_lore_editor_format_lint(uint32_t mask, char *out, size_t cap);

/* -------------------------------------------------------------------------- */
/* 8. Immediate-Mode UI (ed_ui)                                               */
/* -------------------------------------------------------------------------- */

/* Draws the full Lore Writer inside `rect`. Returns ED_LORE_ACT_* bitmask. */
uint32_t ed_lore_editor_draw(EdLoreEditor *ed, EdRect rect);

/* Draws the Lore Writer as a centered modal when `*open` (or `ed->modal_open`
 * when `open == NULL`) is true. Returns ED_LORE_ACT_* bitmask. */
uint32_t ed_lore_editor_draw_modal(EdLoreEditor *ed, bool *open);

/* Standalone live SUNSTRING Georgia-Serif preview card renderer. */
void ed_lore_editor_draw_preview(const EdLoreEditor *ed,
                                 const EdLoreEntry *entry,
                                 EdLorePreviewMode mode,
                                 EdRect rect);

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* BOW_ED_LORE_EDITOR_H */
