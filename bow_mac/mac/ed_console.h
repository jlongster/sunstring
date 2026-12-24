#ifndef BOW_ED_CONSOLE_H
#define BOW_ED_CONSOLE_H

/*
 * bow Wave 9 — Quake/Unreal-Style Drop-Down Developer Console (`ed_console.h`)
 *
 * - Toggles with `` ` `` (ED_KEY_GRAVE) in BOTH Play and Editor modes
 *   (Shift+` cycles compact 42% / tall 72% height).
 * - Smooth exponential slide-down from top in ED_LAYER_OVERLAY.
 * - 1,024-line ring-buffered log with ALL/INFO/WARN/ERR/SHADER/ECS/AUDIO
 *   filter chips, inline search, scroll-back, and Copy-Log (NSPasteboard).
 * - 128-entry Up/Down command history (preserves draft), Tab autocomplete
 *   (commands + CVars + inline ghost suffix + popup list), inline CVar
 *   registry (float/int/bool), and callback-dispatched table for 30 commands:
 *     help, clear, echo, history, copy, cvar,
 *     spawn, horde, allies, clash, killall, god, tp,
 *     mood, chapter, purify, unlock, boss, dawn, orrery,
 *     timescale, debugview, reload_shaders, reload_creatures,
 *     save, load, shot, record, replay, stats.
 * - Pure C23 / ObjC-ARC ABI. Depends only on `ed_ui.h`. Zero 3-lane vectors.
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "ed_ui.h"

#ifdef __cplusplus
extern "C" {
#endif

#define ED_CON_LOG_CAP      1024u
#define ED_CON_LINE_MAX     240u
#define ED_CON_INPUT_MAX    256u
#define ED_CON_HIST_CAP     128u
#define ED_CON_MAX_CMDS     96u
#define ED_CON_MAX_CVARS    128u
#define ED_CON_MAX_ARGS     16u
#define ED_CON_MAX_MATCHES  16u

typedef enum : uint8_t {
    ED_CON_LVL_INFO = 0u,
    ED_CON_LVL_WARN = 1u,
    ED_CON_LVL_ERR  = 2u,
    ED_CON_LVL_CMD  = 3u
} EdConLevel;

typedef enum : uint8_t {
    ED_CON_CAT_GEN    = 0u,
    ED_CON_CAT_SHADER = 1u,
    ED_CON_CAT_ECS    = 2u,
    ED_CON_CAT_AUDIO  = 3u
} EdConCategory;

typedef enum : uint8_t {
    ED_CON_FILT_ALL    = 0u,
    ED_CON_FILT_INFO   = 1u,
    ED_CON_FILT_WARN   = 2u,
    ED_CON_FILT_ERR    = 3u,
    ED_CON_FILT_SHADER = 4u,
    ED_CON_FILT_ECS    = 5u,
    ED_CON_FILT_AUDIO  = 6u,
    ED_CON_FILT_COUNT  = 7u
} EdConFilter;

typedef enum : uint8_t {
    ED_CVAR_F32  = 0u,
    ED_CVAR_I32  = 1u,
    ED_CVAR_BOOL = 2u
} EdCVarKind;

struct EdConsole;

typedef bool (*EdConCmdFn)(struct EdConsole *con, void *user, int argc, const char *const *argv);
typedef void (*EdCVarChangeFn)(void *user, const char *name);

typedef struct EdConLogLine {
    uint32_t      seq;
    float         time_s;
    EdConLevel    level;
    EdConCategory cat;
    uint16_t      len;
    char          text[ED_CON_LINE_MAX];
} EdConLogLine;

typedef struct EdConCmd {
    char       name[32];
    char       usage[64];
    char       desc[96];
    EdConCmdFn fn;
    void      *user;
} EdConCmd;

typedef struct EdCVar {
    char           name[40];
    char           desc[80];
    EdCVarKind     kind;
    bool           has_bounds;
    uint8_t        pad0, pad1;
    void          *ptr; /* float*, int32_t*, or bool* (nullable -> inline storage) */
    union {
        float   f;
        int32_t i;
        bool    b;
    } val, def;
    float          min_v;
    float          max_v;
    EdCVarChangeFn on_change;
    void          *user;
} EdCVar;

/* Optional host callbacks for the built-in game/editor command table (all nullable). */
typedef struct EdConsoleHooks {
    void *user;
    bool (*spawn)(void *u, const char *arch_or_id, uint32_t count, float dist_m);
    bool (*horde)(void *u, uint32_t count);
    bool (*allies)(void *u, uint32_t count);
    bool (*clash)(void *u, int32_t toggle_or_count); /* -1 = toggle, >=0 = set */
    bool (*killall)(void *u);
    bool (*god)(void *u, int32_t mode);              /* -1 = toggle, 0 = off, 1 = on */
    bool (*tp)(void *u, float x, float y, float z, bool has_y);
    bool (*mood)(void *u, int32_t mood_idx);         /* -1 = auto, 0..4 */
    bool (*chapter)(void *u, uint32_t ch_1_to_5);
    bool (*purify)(void *u, int32_t shrine_0_to_3);  /* -1 = all */
    bool (*unlock)(void *u);
    bool (*boss)(void *u, uint32_t phase_1_to_4);
    bool (*dawn)(void *u);
    bool (*orrery)(void *u, int32_t tier_or_core);   /* -1 = hit core, 0..3 = tier */
    bool (*timescale)(void *u, float scale);
    bool (*debugview)(void *u, uint32_t view_0_to_10);
    bool (*reload_shaders)(void *u);
    bool (*reload_creatures)(void *u);
    bool (*save)(void *u, const char *path_or_null);
    bool (*load)(void *u, const char *path_or_null);
    bool (*shot)(void *u, const char *path_or_null);
    bool (*record)(void *u, const char *sub_or_path, uint32_t fps); /* "stop" or path */
    bool (*replay)(void *u, const char *sub, const char *arg_or_null); /* rec|stop|play|load|save|pause */
    bool (*stats)(void *u, struct EdConsole *con);
    /* Optional fallback for unknown commands */
    bool (*on_unknown)(void *u, struct EdConsole *con, int argc, const char *const *argv);
} EdConsoleHooks;

typedef struct EdConsole {
    bool          open;
    bool          tall;
    bool          search_focused;
    bool          auto_scroll;
    bool          ac_open;
    EdConFilter   filter;
    uint8_t       pad0, pad1;

    float         open_t;          /* 0 = hidden, 1 = fully slid down */
    float         height_frac;     /* default 0.42 */
    float         tall_frac;       /* default 0.72 */
    float         caret_blink_s;
    float         now_s;
    float         scroll_y;        /* offset from top of filtered list (pt) */

    /* Prompt & search buffers */
    char          input[ED_CON_INPUT_MAX];
    uint32_t      input_len;
    uint32_t      caret;
    char          search[64];
    uint32_t      search_len;

    /* Command history */
    char          hist[ED_CON_HIST_CAP][ED_CON_INPUT_MAX];
    uint32_t      hist_count;
    uint32_t      hist_head;
    int32_t       hist_pos;        /* -1 = editing live draft */
    char          hist_draft[ED_CON_INPUT_MAX];

    /* Autocomplete state */
    char          ac_items[ED_CON_MAX_MATCHES][40];
    uint32_t      ac_count;
    int32_t       ac_sel;
    uint32_t      ac_token_start;
    uint32_t      pad2;

    /* 1,024-line ring buffer */
    EdConLogLine  lines[ED_CON_LOG_CAP];
    uint32_t      log_head;        /* next write slot */
    uint32_t      log_count;       /* <= ED_CON_LOG_CAP */
    uint32_t      log_seq;
    uint32_t      warn_count;
    uint32_t      err_count;

    /* Commands & CVars */
    uint32_t      cmd_count;
    EdConCmd      cmds[ED_CON_MAX_CMDS];
    uint32_t      cvar_count;
    EdCVar        cvars[ED_CON_MAX_CVARS];
    EdConsoleHooks hooks;
} EdConsole;

/* Lifecycle & visibility */
void ed_console_init(EdConsole *con, const EdConsoleHooks *hooks);
void ed_console_set_hooks(EdConsole *con, const EdConsoleHooks *hooks);
void ed_console_set_open(EdConsole *con, bool open);
void ed_console_toggle(EdConsole *con, bool toggle_tall);
bool ed_console_is_open(const EdConsole *con);
bool ed_console_is_visible(const EdConsole *con);
bool ed_console_wants_input(const EdConsole *con);

/* Logging (1,024-line ring buffer) */
void ed_console_clear(EdConsole *con);
void ed_console_log(EdConsole *con, EdConLevel lvl, EdConCategory cat, const char *fmt, ...)
     __attribute__((format(printf, 4, 5)));
void ed_console_log_str(EdConsole *con, EdConLevel lvl, EdConCategory cat, const char *msg);
bool ed_console_copy_log(const EdConsole *con, bool filtered_only);

/* Commands */
bool ed_console_register_cmd(EdConsole *con, const char *name, const char *usage,
                             const char *desc, EdConCmdFn fn, void *user);
bool ed_console_exec(EdConsole *con, const char *line);

/* Inline CVar registry (float / int32 / bool) */
bool    ed_console_cvar_f32(EdConsole *con, const char *name, float *ptr, float def,
                            float min_v, float max_v, const char *desc,
                            EdCVarChangeFn on_change, void *user);
bool    ed_console_cvar_i32(EdConsole *con, const char *name, int32_t *ptr, int32_t def,
                            int32_t min_v, int32_t max_v, const char *desc,
                            EdCVarChangeFn on_change, void *user);
bool    ed_console_cvar_bool(EdConsole *con, const char *name, bool *ptr, bool def,
                             const char *desc, EdCVarChangeFn on_change, void *user);
EdCVar *ed_console_find_cvar(EdConsole *con, const char *name);
bool    ed_console_set_cvar_str(EdConsole *con, const char *name, const char *val_str);
float   ed_console_get_cvar_f32(const EdConsole *con, const char *name, float fallback);
int32_t ed_console_get_cvar_i32(const EdConsole *con, const char *name, int32_t fallback);
bool    ed_console_get_cvar_bool(const EdConsole *con, const char *name, bool fallback);

/*
 * Per-frame input + draw (call between ed_ui_begin and ed_ui_end, in BOTH Play
 * and Editor modes). Handles ` (ED_KEY_GRAVE) toggle, slides smoothly down in
 * ED_LAYER_OVERLAY, and returns true if the console consumed keyboard/mouse.
 */
bool ed_console_tick_and_draw(EdConsole *con, const EdInput *in, float dt, bool allow_toggle);

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* BOW_ED_CONSOLE_H */
