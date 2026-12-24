#ifndef BOW_ED_KEYBINDS_H
#define BOW_ED_KEYBINDS_H

/*
 * bow — Interactive Keybind & Shortcut Remapper (`ed_keybinds.h`)
 *
 * - Default path: `~/Library/Application Support/bow/keybinds.json`
 * - APFS-safe atomic JSON write (`mkstemp` in target dir, full `write`,
 *   `fsync`, `close`, `rename`), creating parent directories automatically.
 * - `auto_persist` defaults to `false`: when `false`, rebinds, swaps, resets,
 *   and modal close NEVER touch disk (safe for headless runs & tests).
 * - 4 categories: Play, Editor, Animate, Camera (51 default actions, zero
 *   default per-category conflicts).
 * - macOS Carbon virtual keycode + `ED_MOD_*` modifier-mask pretty formatter
 *   (e.g. `⌘⇧Z`, `⌥\``, `?`, `Space`, `Tab`, `F1`, `Unbound`).
 * - Click-to-rebind (`Press any key…`, `Esc` cancels, `Backspace` clears),
 *   live per-category conflict detection (amber 2-way / crimson 3+-way badge
 *   naming the conflicting action + smart `Swap`), search filter, category
 *   pills, `Reset One` / `Reset All`, and `Revert` / `Save`.
 * - Pure C23 / ObjC-ARC ABI. Zero 3-lane vectors. No `game_abi.h` dependency.
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "ed_ui.h"

#ifdef __cplusplus
extern "C" {
#endif

#define ED_KEYBINDS_SCHEMA      1u
#define ED_KEYBINDS_PATH_MAX    512u
#define ED_KEYBINDS_STATUS_MAX  160u
#define ED_KEYBINDS_SEARCH_MAX  64u
#define ED_KEYBINDS_FMT_MAX     32u

/* Sentinel for an unbound (cleared) action. */
#define ED_KB_KEY_NONE          ((uint16_t)0xFFFFu)

/* Modifier-only macOS Carbon virtual keycodes (for Camera hold bindings). */
#define ED_KB_VK_CMD            ((uint16_t)0x37u)
#define ED_KB_VK_SHIFT          ((uint16_t)0x38u)
#define ED_KB_VK_CAPS           ((uint16_t)0x39u)
#define ED_KB_VK_OPT            ((uint16_t)0x3Au)
#define ED_KB_VK_CTRL           ((uint16_t)0x3Bu)
#define ED_KB_VK_RSHIFT         ((uint16_t)0x3Cu)
#define ED_KB_VK_ROPT           ((uint16_t)0x3Du)
#define ED_KB_VK_RCTRL          ((uint16_t)0x3Eu)
#define ED_KB_VK_FN             ((uint16_t)0x3Fu)
#define ED_KB_VK_RCMD           ((uint16_t)0x36u)

/* Valid modifier bits stored in EdKeyChord.mods (matches ED_MOD_* in ed_ui.h). */
#define ED_KB_MOD_MASK          (ED_MOD_SHIFT | ED_MOD_CTRL | ED_MOD_OPT | ED_MOD_CMD)

/* Filter sentinel for "All categories". */
#define ED_KB_FILTER_ALL        ((int8_t)-1)

typedef enum : uint8_t {
    ED_KB_CAT_PLAY    = 0u,
    ED_KB_CAT_EDITOR  = 1u,
    ED_KB_CAT_ANIMATE = 2u,
    ED_KB_CAT_CAMERA  = 3u,
    ED_KB_CAT_COUNT   = 4u
} EdKbCategory;

typedef enum : uint8_t {
    /* Play (21) */
    ED_KB_PLAY_MOVE_FWD = 0u,
    ED_KB_PLAY_MOVE_BACK,
    ED_KB_PLAY_MOVE_LEFT,
    ED_KB_PLAY_MOVE_RIGHT,
    ED_KB_PLAY_JUMP,
    ED_KB_PLAY_DASH,
    ED_KB_PLAY_FOCUS_DRAW,
    ED_KB_PLAY_ARROW_1,
    ED_KB_PLAY_ARROW_2,
    ED_KB_PLAY_ARROW_3,
    ED_KB_PLAY_ARROW_4,
    ED_KB_PLAY_ARROW_5,
    ED_KB_PLAY_ARROW_6,
    ED_KB_PLAY_GOD_MODE,
    ED_KB_PLAY_TACTICAL_MAP,
    ED_KB_PLAY_LORE_CODEX,
    ED_KB_PLAY_PHOTO_MODE,
    ED_KB_PLAY_PAUSE,
    ED_KB_PLAY_TOGGLE_EDITOR,
    ED_KB_PLAY_TOGGLE_EDITOR_ALT,
    ED_KB_PLAY_CONSOLE,

    /* Editor (18) */
    ED_KB_ED_SELECT,
    ED_KB_ED_MOVE,
    ED_KB_ED_ROTATE,
    ED_KB_ED_SCALE,
    ED_KB_ED_BRUSH,
    ED_KB_ED_FOCUS,
    ED_KB_ED_UNDO,
    ED_KB_ED_REDO,
    ED_KB_ED_SAVE,
    ED_KB_ED_PALETTE,
    ED_KB_ED_SETTINGS,
    ED_KB_ED_HELP,
    ED_KB_ED_WS_1,
    ED_KB_ED_WS_2,
    ED_KB_ED_WS_3,
    ED_KB_ED_WS_4,
    ED_KB_ED_WS_5,
    ED_KB_ED_WS_6,

    /* Animate (9) */
    ED_KB_ANIM_PLAY_PAUSE,
    ED_KB_ANIM_KEY,
    ED_KB_ANIM_PIN,
    ED_KB_ANIM_LENS_1,
    ED_KB_ANIM_LENS_2,
    ED_KB_ANIM_LENS_3,
    ED_KB_ANIM_CURVES,
    ED_KB_ANIM_MIRROR,
    ED_KB_ANIM_BAKE,

    /* Camera (3) */
    ED_KB_CAM_ORBIT,
    ED_KB_CAM_PAN,
    ED_KB_CAM_FLY_FAST,

    ED_KB_COUNT
} EdKbAction;

/* Return bitmask from ed_keybinds_draw_* / ed_keybinds_handle_input / feed_key. */
enum : uint32_t {
    ED_KB_ACT_NONE      = 0u,
    ED_KB_ACT_CHANGED   = 1u << 0,
    ED_KB_ACT_REBOUND   = 1u << 1,
    ED_KB_ACT_CLEARED   = 1u << 2,
    ED_KB_ACT_CANCELLED = 1u << 3,
    ED_KB_ACT_SWAPPED   = 1u << 4,
    ED_KB_ACT_RESET     = 1u << 5,
    ED_KB_ACT_SAVED     = 1u << 6,
    ED_KB_ACT_RELOADED  = 1u << 7,
    ED_KB_ACT_CLOSED    = 1u << 8
};

typedef struct EdKeyChord { /* 4 B */
    uint16_t key;   /* macOS Carbon virtual keycode (0..0x7F) or ED_KB_KEY_NONE */
    uint16_t mods;  /* ED_MOD_* masked by ED_KB_MOD_MASK */
} EdKeyChord;

typedef struct EdKbActionDesc {
    const char  *id;        /* stable JSON key, e.g. "editor.redo" */
    const char  *label;     /* display name, e.g. "Redo" */
    EdKbCategory category;
    uint8_t      pad0, pad1, pad2;
    EdKeyChord   def;
} EdKbActionDesc;

typedef struct EdKeybindsState EdKeybindsState;
typedef void (*EdKeybindsChangeFn)(const EdKeybindsState *st, uint32_t act_mask, void *user);

struct EdKeybindsState {
    EdKeyChord         cur[ED_KB_COUNT];
    EdKeyChord         saved[ED_KB_COUNT];
    EdKeyChord         prev[ED_KB_COUNT];     /* prior chord for smart conflict Swap */
    uint32_t           edit_seq[ED_KB_COUNT]; /* monotonic edit order for Swap winner */
    uint32_t           seq_counter;

    int16_t            rebinding_idx;         /* -1 = idle, 0..ED_KB_COUNT-1 = listening */
    int8_t             filter_cat;            /* ED_KB_FILTER_ALL (-1) or EdKbCategory */
    bool               conflicts_only;
    bool               dirty;
    bool               auto_persist;          /* false -> never writes disk automatically */
    bool               status_is_err;
    uint8_t            pad0;

    EdKeybindsChangeFn on_change;
    void              *change_user;

    char               search[ED_KEYBINDS_SEARCH_MAX];
    char               file_path[ED_KEYBINDS_PATH_MAX];
    char               status[ED_KEYBINDS_STATUS_MAX];
};

ED_SA(sizeof(EdKeyChord) == 4, "EdKeyChord");

/* -------------------------------------------------------------------------- */
/* 1. Chord Helpers & Pretty Formatter                                        */
/* -------------------------------------------------------------------------- */

ED_INLINE EdKeyChord ed_kb_chord(uint16_t key, uint32_t mods) {
    if (key == ED_KB_KEY_NONE || key > 0x7Fu) {
        return (EdKeyChord){ ED_KB_KEY_NONE, 0u };
    }
    return (EdKeyChord){ key, (uint16_t)(mods & ED_KB_MOD_MASK) };
}

ED_INLINE EdKeyChord ed_kb_unbound(void) {
    return (EdKeyChord){ ED_KB_KEY_NONE, 0u };
}

ED_INLINE bool ed_kb_is_bound(EdKeyChord c) {
    return c.key <= 0x7Fu;
}

ED_INLINE bool ed_kb_chord_eq(EdKeyChord a, EdKeyChord b) {
    if (!ed_kb_is_bound(a) && !ed_kb_is_bound(b)) return true;
    return a.key == b.key && (a.mods & ED_KB_MOD_MASK) == (b.mods & ED_KB_MOD_MASK);
}

/* Returns true for bare modifier virtual keycodes (Cmd/Shift/Opt/Ctrl/Caps/Fn). */
bool        ed_keybinds_is_modifier_key(uint16_t keycode);

/* Short name for a macOS Carbon virtual keycode (e.g. "Z", "Space", "F1", "`").
 * Returns NULL for unknown codes so callers can format `0x%02X`. */
const char *ed_keybinds_key_name(uint16_t keycode);

/* Pretty-formats `chord` into `out` in Cmd/Shift/Opt/Ctrl glyph order:
 * e.g. "⌘⇧Z", "⌥`", "?", "Space", "Tab", "F1", "Unbound". Returns `out`. */
const char *ed_keybinds_format(EdKeyChord chord, char *out, size_t cap);

/* -------------------------------------------------------------------------- */
/* 2. Registry Metadata & Lifecycle                                           */
/* -------------------------------------------------------------------------- */

const EdKbActionDesc *ed_keybinds_desc(EdKbAction act);
const char           *ed_keybinds_category_name(EdKbCategory cat);
int32_t               ed_keybinds_find_by_id(const char *id);

/* Initializes defaults. When `load_now` is false and `auto_persist` is false,
 * zero filesystem calls are performed. */
void ed_keybinds_init(EdKeybindsState *st, const char *path_or_null,
                      bool load_now, bool auto_persist);
void ed_keybinds_set_change_cb(EdKeybindsState *st, EdKeybindsChangeFn fn, void *user);

/* -------------------------------------------------------------------------- */
/* 3. Queries, Matching & Live Per-Category Conflict Detection                */
/* -------------------------------------------------------------------------- */

EdKeyChord ed_keybinds_get(const EdKeybindsState *st, EdKbAction act);
bool       ed_keybinds_is_modified(const EdKeybindsState *st, EdKbAction act);
uint32_t   ed_keybinds_count_modified(const EdKeybindsState *st);

/* Returns true if (keycode, mods) triggers `act` (ignores unbound actions). */
bool       ed_keybinds_matches(const EdKeybindsState *st, EdKbAction act,
                               uint16_t keycode, uint32_t mods);

/* Returns true if any edge-triggered keyDown in `in` matches `act`. */
bool       ed_keybinds_pressed(const EdKeybindsState *st, EdKbAction act,
                               const EdInput *in);

/* First other action in the SAME category sharing `act`'s chord, or -1.
 * `out_other_count` (nullable) receives total count of other colliding actions. */
int32_t    ed_keybinds_find_conflict(const EdKeybindsState *st, EdKbAction act,
                                     uint32_t *out_other_count);

/* First action in `cat` bound to `chord` (excluding `ignore_act`), or -1. */
int32_t    ed_keybinds_find_conflict_for_chord(const EdKeybindsState *st,
                                               EdKbCategory cat, EdKeyChord chord,
                                               int32_t ignore_act);

/* Number of distinct conflicting pairs in `cat` (or all categories if -1). */
uint32_t   ed_keybinds_count_conflicts(const EdKeybindsState *st, int32_t cat_or_neg1);

/* -------------------------------------------------------------------------- */
/* 4. Mutations & Click-to-Rebind                                             */
/* -------------------------------------------------------------------------- */

bool     ed_keybinds_set(EdKeybindsState *st, EdKbAction act, EdKeyChord chord);
bool     ed_keybinds_clear(EdKeybindsState *st, EdKbAction act);

/* Swaps `a` and `b`. If `a` and `b` currently collide (same chord), the more
 * recently edited action keeps the chord and the other receives its displaced
 * previous chord (falling back to default, then unbound). */
bool     ed_keybinds_swap(EdKeybindsState *st, EdKbAction a, EdKbAction b);

bool     ed_keybinds_reset_one(EdKeybindsState *st, EdKbAction act);
void     ed_keybinds_reset_all(EdKeybindsState *st);
void     ed_keybinds_revert(EdKeybindsState *st);

void     ed_keybinds_begin_rebind(EdKeybindsState *st, EdKbAction act);
void     ed_keybinds_cancel_rebind(EdKeybindsState *st);
bool     ed_keybinds_is_rebinding(const EdKeybindsState *st);

/* Feeds a single keyDown while listening. Esc cancels, plain Backspace/Delete
 * clears, bare modifier keys are ignored, any other key binds with `mods`. */
uint32_t ed_keybinds_feed_key(EdKeybindsState *st, uint16_t keycode, uint32_t mods);
uint32_t ed_keybinds_handle_input(EdKeybindsState *st, const EdInput *in);

/* -------------------------------------------------------------------------- */
/* 5. Atomic JSON Persistence                                                 */
/* -------------------------------------------------------------------------- */

bool ed_keybinds_default_path(char *out, size_t cap);
bool ed_keybinds_load(EdKeybindsState *st, const char *path_or_null);
bool ed_keybinds_save(EdKeybindsState *st, const char *path_or_null);

/* -------------------------------------------------------------------------- */
/* 6. Immediate-Mode UI (call inside an active ed_ui_begin / ed_ui_end frame) */
/* -------------------------------------------------------------------------- */

uint32_t ed_keybinds_draw_panel(EdKeybindsState *st, EdRect r);
uint32_t ed_keybinds_draw_modal(EdKeybindsState *st, bool *open);

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* BOW_ED_KEYBINDS_H */