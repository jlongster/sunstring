#ifndef BOW_ED_SHADER_EDITOR_H
#define BOW_ED_SHADER_EDITOR_H

/*
 * bow — In-Engine Live MSL 3.2 & C-Header Code Editor (`ed_shader_editor.h`)
 *
 * - File picker listing all `.metal` and `.h` files under `shaders/`
 *   (recursive, sorted, dirty dot, diagnostic badge, line count, quick filter).
 * - Virtualized scrollable line buffer (4,000+ lines at 120 FPS) using
 *   `ED_FONT_MONO`, line-number gutter, current-line highlight, blinking caret,
 *   arrows / Home / End / PgUp / PgDn, word & line jumps, click-to-place,
 *   double/triple-click, drag selection with edge auto-scroll, NSPasteboard
 *   Cmd+C/V/X, Cmd+A, Tab (4 spaces, block indent/unindent), auto-indent,
 *   Cmd+F find/next/prev, 64-step delta undo/redo (Cmd+Z / Cmd+Shift+Z),
 *   and Cmd+S atomic save (temp file + fsync + rename) with callback for
 *   ShaderForge live hot-reload.
 * - Fast single-pass MSL 3.2 syntax highlighter with cached incremental
 *   multi-line block-comment state (Obsidian-Slate + Golden-Hour palette).
 * - Diagnostic parser (`ed_shader_ed_set_diagnostics`) for clang/metal stderr
 *   (`file:line:col: error|warning: msg`), gutter badges, highlighted lines,
 *   scrollbar ticks, and clickable bottom diagnostic strip.
 * - Compact Snippet dropdown (GGX tint, Fresnel rim, FBM noise, debug return).
 * - Pure C23 / ObjC-ARC header. Depends only on `ed_ui.h`. Zero 3-lane vectors.
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "ed_ui.h"

#ifdef __cplusplus
extern "C" {
#endif

#define ED_SED_MAX_FILES     128u
#define ED_SED_MAX_DIAGS     128u
#define ED_SED_UNDO_CAP      64u
#define ED_SED_PATH_MAX      512u
#define ED_SED_REL_MAX       128u
#define ED_SED_FILTER_MAX    64u
#define ED_SED_FIND_MAX      128u
#define ED_SED_DIAG_MSG_MAX  256u
#define ED_SED_STATUS_MAX    160u
#define ED_SED_TAB_WIDTH     4u

typedef enum : uint8_t {
    ED_SED_DIAG_NOTE  = 0u,
    ED_SED_DIAG_WARN  = 1u,
    ED_SED_DIAG_ERROR = 2u
} EdShaderDiagKind;

typedef enum : uint8_t {
    ED_SED_FOCUS_NONE   = 0u,
    ED_SED_FOCUS_CODE   = 1u,
    ED_SED_FOCUS_FILTER = 2u,
    ED_SED_FOCUS_FIND   = 3u
} EdShaderFocus;

typedef enum : uint8_t {
    ED_SED_SNIP_GGX_TINT     = 0u,
    ED_SED_SNIP_FRESNEL_RIM  = 1u,
    ED_SED_SNIP_FBM_NOISE    = 2u,
    ED_SED_SNIP_DEBUG_RETURN = 3u,
    ED_SED_SNIP_COUNT        = 4u
} EdShaderSnippetId;

typedef enum : uint8_t {
    ED_SED_TOK_PLAIN   = 0u,
    ED_SED_TOK_PUNCT   = 1u,
    ED_SED_TOK_KW      = 2u, /* struct, if, for, return, ... */
    ED_SED_TOK_QUAL    = 3u, /* kernel, vertex, fragment, constant, device, threadgroup */
    ED_SED_TOK_TYPE    = 4u, /* float, half4, texture2d, sampler, atomic_uint, ... */
    ED_SED_TOK_FUNC    = 5u, /* identifier followed by '(' */
    ED_SED_TOK_ATTR    = 6u, /* [[...]] */
    ED_SED_TOK_PREPROC = 7u, /* #include, #define, ... */
    ED_SED_TOK_COMMENT = 8u, /* line and block comments */
    ED_SED_TOK_NUMBER  = 9u, /* 1.0f, 0.5h, 0xFFu */
    ED_SED_TOK_STRING  = 10u /* "..." and '...' */
} EdShaderTokKind;

/* Triggered after a successful atomic save (wire to sp_trigger_reload, etc.). */
typedef void (*EdShaderSaveFn)(void *user, const char *abs_path, const char *rel_path);

typedef struct EdShaderPos {
    uint32_t line; /* 0-based line index */
    uint32_t col;  /* 0-based byte offset within line */
} EdShaderPos;

typedef struct EdShaderLine {
    char    *data;
    uint32_t len;
    uint32_t cap;
    uint8_t  bc_in;  /* inside block comment entering this line */
    uint8_t  bc_out; /* inside block comment leaving this line  */
    uint16_t pad0;
} EdShaderLine;

typedef struct EdShaderUndo {
    EdShaderPos start;
    EdShaderPos end_after;
    EdShaderPos cur_before;
    EdShaderPos anc_before;
    EdShaderPos cur_after;
    EdShaderPos anc_after;
    char       *removed;
    uint32_t    removed_len;
    char       *inserted;
    uint32_t    inserted_len;
    uint64_t    rev_before;
    uint64_t    rev_after;
    uint8_t     merge_kind; /* 0 = none, 1 = insert char, 2 = backspace */
    uint8_t     pad0, pad1, pad2;
} EdShaderUndo;

typedef struct EdShaderDoc {
    char          rel_path[ED_SED_REL_MAX];
    char          abs_path[ED_SED_PATH_MAX];
    bool          loaded;
    bool          is_header;
    bool          trailing_nl;
    uint8_t       pad0;
    uint32_t      disk_lines; /* quick line count before lazy load */
    uint32_t      max_cols;   /* cached approx max display columns */
    uint32_t      err_count;  /* diagnostics targeting this file   */
    uint32_t      warn_count;

    EdShaderLine *lines;
    uint32_t      line_count;
    uint32_t      line_cap;

    EdShaderPos   cur;
    EdShaderPos   anc;
    uint32_t      pref_vcol;  /* sticky visual column for Up/Down/PgUp/PgDn */
    uint32_t      pad1;

    float         scroll_x;
    float         scroll_y;
    float         target_scroll_x;
    float         target_scroll_y;

    uint64_t      rev;
    uint64_t      saved_rev;
    uint64_t      next_rev;

    EdShaderUndo  undo[ED_SED_UNDO_CAP];
    uint32_t      undo_head;  /* index of oldest entry in ring */
    uint32_t      undo_count; /* total valid entries (undo + redo) */
    uint32_t      undo_pos;   /* number of undoable entries [0..undo_count] */
    float         last_edit_s;
} EdShaderDoc;

typedef struct EdShaderDiag {
    char             file[ED_SED_REL_MAX]; /* as parsed (trimmed) */
    char             msg[ED_SED_DIAG_MSG_MAX];
    int32_t          file_idx; /* index into EdShaderEditor.files, or -1 */
    uint32_t         line;     /* 1-based */
    uint32_t         col;      /* 1-based (0 if omitted) */
    EdShaderDiagKind kind;
    uint8_t          pad0, pad1, pad2;
} EdShaderDiag;

typedef struct EdShaderEditor {
    char           shaders_dir[ED_SED_PATH_MAX];
    EdShaderSaveFn on_save;
    void          *on_save_user;

    EdShaderDoc    files[ED_SED_MAX_FILES];
    uint32_t       file_count;
    int32_t        active_idx;

    EdShaderDiag   diags[ED_SED_MAX_DIAGS];
    uint32_t       diag_count;
    uint32_t       diag_err_count;
    uint32_t       diag_warn_count;
    int32_t        diag_sel;
    float          diag_scroll_y;
    bool           diag_expanded;

    bool           sidebar_open;
    bool           find_open;
    bool           find_case;
    bool           snippet_open;
    EdShaderFocus  focus;

    /* Pointer drag latches */
    uint8_t        drag_mode; /* 0=none, 1=code, 2=gutter, 3=vscroll, 4=hscroll, 5=fscroll */
    uint8_t        pad0;
    float          drag_grab_offset;
    uint32_t       drag_anchor_line;

    /* File picker quick filter */
    char           filter[ED_SED_FILTER_MAX];
    uint32_t       filter_len;
    float          file_scroll_y;

    /* Find bar */
    char           find_buf[ED_SED_FIND_MAX];
    uint32_t       find_len;
    uint32_t       find_match_count;
    uint32_t       find_match_idx; /* 1-based when > 0 */
    uint64_t       find_cached_rev;
    int32_t        find_cached_file;
    bool           find_dirty;
    uint8_t        pad1, pad2, pad3;

    /* Visual timing & cached metrics */
    float          time_s;
    float          caret_blink_s;
    float          char_w;
    float          line_h;
    float          sidebar_w;
    float          last_code_w;
    float          last_code_h;
    bool           reveal_caret;
    bool           center_caret;
    uint8_t        pad4, pad5;

    /* Inline status pill */
    char           status[ED_SED_STATUS_MAX];
    float          status_timer_s;
    bool           status_is_err;
    uint8_t        pad6, pad7, pad8;

    uint32_t       save_seq;
} EdShaderEditor;

/* Lifecycle */
void        ed_shader_ed_init(EdShaderEditor *ed, const char *shaders_dir,
                              EdShaderSaveFn on_save, void *user);
void        ed_shader_ed_shutdown(EdShaderEditor *ed);
void        ed_shader_ed_set_save_callback(EdShaderEditor *ed,
                                           EdShaderSaveFn on_save, void *user);

/* File management */
uint32_t    ed_shader_ed_refresh_files(EdShaderEditor *ed);
bool        ed_shader_ed_open_file(EdShaderEditor *ed, const char *path_or_rel);
bool        ed_shader_ed_open_index(EdShaderEditor *ed, int32_t idx);
bool        ed_shader_ed_save(EdShaderEditor *ed);
uint32_t    ed_shader_ed_save_all(EdShaderEditor *ed);
bool        ed_shader_ed_revert(EdShaderEditor *ed);

/* Diagnostics & navigation */
uint32_t    ed_shader_ed_set_diagnostics(EdShaderEditor *ed, const char *clang_stderr);
void        ed_shader_ed_clear_diagnostics(EdShaderEditor *ed);
bool        ed_shader_ed_goto(EdShaderEditor *ed, const char *file_or_null,
                              uint32_t line_1, uint32_t col_1);

/* Programmatic editing helpers (also wired to keyboard / UI) */
bool        ed_shader_ed_insert_text(EdShaderEditor *ed, const char *utf8, size_t len);
bool        ed_shader_ed_insert_snippet(EdShaderEditor *ed, EdShaderSnippetId snip);
bool        ed_shader_ed_undo(EdShaderEditor *ed);
bool        ed_shader_ed_redo(EdShaderEditor *ed);
bool        ed_shader_ed_find_next(EdShaderEditor *ed, bool backward);
void        ed_shader_ed_set_status(EdShaderEditor *ed, const char *msg, bool is_err);

/* Queries */
bool        ed_shader_ed_wants_text(const EdShaderEditor *ed);
bool        ed_shader_ed_is_dirty(const EdShaderEditor *ed);
uint32_t    ed_shader_ed_dirty_count(const EdShaderEditor *ed);
const char *ed_shader_ed_active_path(const EdShaderEditor *ed);
const char *ed_shader_ed_active_rel(const EdShaderEditor *ed);

/* Immediate-mode draw & input handling inside `rect` (logical pt, top-left).
 * Returns true when the editor holds keyboard/text focus (OR into want_text/want_kbd). */
bool        ed_shader_ed_draw(EdShaderEditor *ed, EdRect rect);

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* BOW_ED_SHADER_EDITOR_H */