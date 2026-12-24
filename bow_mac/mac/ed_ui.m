/*
 * bow Wave 8 — Immediate-Mode Metal 3.2 SDF UI Toolkit (`ed_ui.m`)
 *
 * Native-Retina, Figma/Linear/Blender-4.3-grade immediate-mode UI:
 *   - Single 1024x1024 R8Unorm CoreText glyph atlas (5 faces, 2 px gutter,
 *     grayscale AA, no LCD smoothing, explicit CFRelease, fallback via
 *     CTFontCreateForString, on-demand unused-shelf glyph baking, and
 *     2,048-slot int8_t kern_q4 table).
 *   - 4-layer instanced-quad SDF batcher (BASE / CANVAS_FG / POPUP / OVERLAY)
 *     rendering in 1-4 draw calls via `ed_ui.metal` with per-primitive
 *     physical-pixel scissor rects and RING=3 shared staging buffers.
 *   - 4-tier input firewall (Modal/Text > UI > Gizmo > Viewport/Game) with
 *     `prev_popup_rects` bleed-through blocking and latched drag ownership.
 *   - Full widget suite declared in `ed_ui.h`, including Blender-style
 *     drag-float/slider (Shift 0.1x, Opt-click reset, double-click math
 *     entry with +-* / and parens), full UTF-8 text input with selection &
 *     NSPasteboard, HSV/RGB color picker, 4-stop HDR color ramp, O(1)
 *     virtualized scroll list, tree nodes, 240-frame sparkline, barchart,
 *     2D pan/zoom/marquee canvas with adaptive cubic->qbez curves and
 *     semantic keyframe glyphs, tooltips, toasts, Cmd+K fuzzy Command
 *     Palette, `?` Shortcut Cheat-Sheet, and `EdAudit` tracker.
 *
 * Compiles with: -std=c23 -fobjc-arc -O3 -Wall -Wextra -Werror
 */

#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreText/CoreText.h>
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <ctype.h>
#include <float.h>
#include <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "ed_ui.h"

/* -------------------------------------------------------------------------- */
/* 1. Internal Constants & Data Structures                                    */
/* -------------------------------------------------------------------------- */

#define ED_ID_STACK_CAP       64u
#define ED_CLIP_STACK_CAP     64u
#define ED_LAYOUT_STACK_CAP   16u
#define ED_ROW_MAX_COLS       16
#define ED_ANIM_CAP           1024u
#define ED_BOOL_CAP           1024u
#define ED_SCROLL_CAP         256u
#define ED_GLYPH_MAP_CAP      512u   /* per font face, power of 2 */
#define ED_KERN_CAP           2048u  /* shared across faces, power of 2 */
#define ED_AUDIT_RECT_CAP     512u
#define ED_TOAST_CAP          6u
#define ED_PRIM_NONE          0xFFFFu

/* Extra subtle Obsidian-Slate tokens (sRGB 0xAARRGGBB) */
#define ED_COL_PANEL_HDR      0xFF151820u
#define ED_COL_ACTIVE         0xFF2F3645u
#define ED_COL_BORDER_STRONG  0x33FFFFFFu
#define ED_COL_BORDER_SUBTLE  0x12FFFFFFu
#define ED_COL_ACCENT_DIM     0x335E9EFFu
#define ED_COL_ACCENT_SOFT    0x1F5E9EFFu
#define ED_COL_ACCENT_PRESS   0xFF4788EEu
#define ED_COL_DANGER_BG      0x33F87171u
#define ED_COL_DANGER_HOV     0x4DF87171u
#define ED_COL_SEL_TEXT       0x595E9EFFu
#define ED_COL_SCROLL_TRACK   0x0DFFFFFFu
#define ED_COL_SCROLL_THUMB   0x3DFFFFFFu
#define ED_COL_SCROLL_HOV     0x66FFFFFFu
#define ED_COL_KEYCAP_BG      0xFF1D212Bu
#define ED_COL_KEYCAP_BDR     0x2BFFFFFFu
#define ED_COL_CANVAS_BG      0xFF0E1015u
#define ED_COL_GRID_MINOR     0x0EFFFFFFu
#define ED_COL_GRID_MAJOR     0x1EFFFFFFu
#define ED_COL_GRID_AXIS      0x3DFFFFFFu

typedef struct EdGlyph {
    uint32_t cp;         /* Unicode scalar value; 0 = empty slot */
    float    u0, v0, u1, v1;
    float    w_pt, h_pt; /* bitmap size in logical pt */
    float    bx_pt;      /* left bearing from pen_x (pt) */
    float    by_pt;      /* distance ABOVE baseline to bitmap top (pt) */
    float    adv_pt;     /* horizontal advance (pt) */
    uint8_t  valid;      /* 1 = baked (may have w_pt==0 for space), 2 = missing */
    uint8_t  pad0, pad1, pad2;
} EdGlyph;

typedef struct EdFontFace {
    CTFontRef ct_font;   /* retained at baked pixel size */
    float     size_pt;
    float     ascent_pt;
    float     descent_pt;
    float     leading_pt;
    float     line_h_pt;
    float     cap_h_pt;
    float     space_adv_pt;
    EdGlyph   ascii[128];
    EdGlyph   map[ED_GLYPH_MAP_CAP];
} EdFontFace;

typedef struct EdKernSlot {
    uint32_t key;        /* ((font+1)<<24) | (left_cp<<12) | right_cp; 0 = empty */
    int8_t   q4;         /* kerning delta in 1/16 pt */
} EdKernSlot;

typedef struct EdAnimSlot {
    uint64_t id;
    float    val;
    uint32_t last_frame;
} EdAnimSlot;

typedef struct EdBoolSlot {
    uint64_t id;
    uint8_t  val;
    uint8_t  used;
} EdBoolSlot;

typedef struct EdScrollSlot {
    uint64_t id;
    float    y;
    float    target_y;
    float    content_h;
    float    drag_off;
    uint32_t last_frame;
} EdScrollSlot;

typedef struct EdAuditRect {
    EdRect   r;
    uint64_t scope;
    uint8_t  layer;
    uint8_t  is_panel;
} EdAuditRect;

typedef enum : uint8_t {
    ED_LF_ROOT  = 0u,
    ED_LF_PANEL = 1u,
    ED_LF_POPUP = 2u,
    ED_LF_MODAL = 3u,
    ED_LF_LIST  = 4u
} EdLayoutKind;

typedef struct EdLayoutFrame {
    EdLayoutKind kind;
    uint64_t     id;
    EdRect       outer;
    EdRect       body;        /* visible content viewport */
    float        content_x;
    float        content_w;
    float        cursor_x;
    float        cursor_y;
    float        start_y;     /* un-scrolled start y (body.y + pad - scroll_y) */
    float        max_y;       /* lowest emitted y (for content_h) */
    float        pad_x;
    float        pad_y;
    float        gap_y;
    float        scroll_y;
    float        list_total_h;
    bool         scrollable;
    bool         has_scrollbar;
    bool         in_row;
    int          row_cols;
    int          row_idx;
    float        row_y;
    float        row_max_h;
    float        row_gap;
    float        row_w[ED_ROW_MAX_COLS];
    float        row_x[ED_ROW_MAX_COLS];
    EdUiLayer    prev_layer;
    uint32_t     saved_clip_depth;
    uint32_t     saved_id_depth;
} EdLayoutFrame;

typedef struct EdTextState {
    uint64_t id;
    size_t   cursor;      /* byte offset (always UTF-8 boundary) */
    size_t   anchor;      /* selection anchor byte offset */
    float    scroll_x;
    float    blink_t;
    bool     dragging;
    /* Inline numeric math-entry state for drag/slider widgets */
    uint64_t num_id;
    char     num_buf[64];
    float    num_orig;
    bool     num_is_int;
} EdTextState;

typedef struct EdToast {
    bool        alive;
    EdToastKind kind;
    char        msg[160];
    char        btn[24];
    EdCmdFn     fn;
    void       *user;
    uint32_t    arg;
    float       age;
    float       ttl;
    float       anim;     /* 0..1 visibility */
} EdToast;

typedef struct EdColorPickerState {
    uint64_t id;
    float    h, s, v, a;
    float    orig[4];
    bool     mode_rgb;
    bool     dirty;
    bool     is_linear;
    char     hex[16];
} EdColorPickerState;

typedef struct EdPaletteState {
    bool     was_open;
    char     query[96];
    int      sel;
    float    scroll_y;
    uint16_t mru_seq;
    uint16_t mru_local[ED_UI_MAX_CMDS];
} EdPaletteState;

typedef struct EdShortcutsState {
    bool  was_open;
    char  query[64];
    float scroll_y;
} EdShortcutsState;

typedef struct EdCanvasActive {
    bool      active;
    uint64_t  id;
    EdCanvas *c;
    EdVec2    marquee_start;
    bool      marquee_armed;
    bool      key_claimed;
    uint32_t  saved_clip_depth;
} EdCanvasActive;

typedef struct EdUiCtx {
    /* Frame geometry & input */
    float        w_pt, h_pt, dpr, inv_dpr, dt;
    uint32_t     draw_w, draw_h;
    uint32_t     frame_idx;
    EdInput      in;
    bool         in_frame;

    /* Interaction & 4-tier firewall */
    uint64_t     hot_id;
    uint64_t     prev_hot_id;
    uint64_t     active_id;
    uint64_t     last_item_id;
    bool         last_item_hovered;
    bool         last_item_active;
    EdRect       last_item_rect;
    float        drag_start_val;
    float        drag_accum;
    EdVec2       drag_start_pt;
    EdVec2       drag_start_data;
    bool         drag_moved;
    bool         want_mouse;
    bool         want_kbd;
    bool         want_text;
    bool         modal_open;
    bool         prev_modal_open;
    EdCursorHint cursor_hint;
    EdInputOwner drag_owner;

    /* Popup bleed-through guard */
    EdRect       prev_popups[ED_UI_MAX_POPUP_RECTS];
    uint32_t     prev_popup_count;
    EdRect       cur_popups[ED_UI_MAX_POPUP_RECTS];
    uint32_t     cur_popup_count;

    /* Open transient popups */
    uint64_t     open_dropdown_id;
    int          dropdown_hover_idx;
    uint32_t     dropdown_open_frame;
    EdColorPickerState cp;
    uint32_t     cp_open_frame;

    /* Text editing */
    EdTextState  te;

    /* Tooltip */
    uint64_t     tip_id;
    float        tip_timer;
    char         tip_text[256];
    bool         tip_requested;

    /* Toasts, Palette, Shortcuts, Canvas */
    EdToast          toasts[ED_TOAST_CAP];
    EdPaletteState   pal;
    EdShortcutsState sc;
    EdCanvasActive   cv;

    /* Stacks */
    uint64_t      id_stack[ED_ID_STACK_CAP];
    uint32_t      id_depth;
    EdRect        clip_stack[ED_CLIP_STACK_CAP];
    uint32_t      clip_depth;
    EdLayoutFrame layout_stack[ED_LAYOUT_STACK_CAP];
    uint32_t      layout_depth;
    EdUiLayer     layer;

    /* Persistent widget state tables */
    EdAnimSlot   anims[ED_ANIM_CAP];
    EdBoolSlot   bools[ED_BOOL_CAP];
    EdScrollSlot scrolls[ED_SCROLL_CAP];

    /* Primitive pool (4-layer singly-linked lists, zero wasted capacity) */
    EdPrim       prims[ED_MAX_UI_PRIMS];
    uint16_t     prim_next[ED_MAX_UI_PRIMS];
    uint32_t     prim_count;
    uint16_t     layer_head[ED_LAYER_COUNT];
    uint16_t     layer_tail[ED_LAYER_COUNT];
    uint32_t     layer_count[ED_LAYER_COUNT];

    /* Audit */
    EdAudit      audit;
    EdAuditRect  audit_rects[ED_AUDIT_RECT_CAP];
    uint32_t     audit_rect_count;

    /* CoreText atlas */
    bool         atlas_ready;
    float        atlas_dpr;
    uint8_t     *atlas_px;     /* 1024*1024 R8 */
    uint32_t     shelf_x;
    uint32_t     shelf_y;
    uint32_t     shelf_h;
    bool         atlas_dirty;
    uint32_t     dirty_y0, dirty_y1;
    EdFontFace   fonts[ED_FONT_COUNT];
    EdKernSlot   kern[ED_KERN_CAP];
} EdUiCtx;

static EdUiCtx g_ui;

/* ARC-managed Metal objects kept outside plain C struct */
static id<MTLDevice>              g_dev       = nil;
static id<MTLRenderPipelineState> g_pso       = nil;
static id<MTLDepthStencilState>   g_dss       = nil;
static id<MTLSamplerState>        g_sampler   = nil;
static id<MTLBuffer>              g_prim_buf[ED_RING_COUNT];
static id<MTLTexture>             g_atlas_tex = nil;
static id<MTLTexture>             g_white_tex = nil;
static id<MTLTexture>             g_img_slots[ED_UI_MAX_IMAGE_SLOTS];

/* -------------------------------------------------------------------------- */
/* 2. Scalar, Color, UTF-8 & Hash Helpers                                     */
/* -------------------------------------------------------------------------- */

static inline float clampf(float v, float lo, float hi) {
    return v < lo ? lo : (v > hi ? hi : v);
}

static inline int clampi(int v, int lo, int hi) {
    return v < lo ? lo : (v > hi ? hi : v);
}

static inline float lerpf(float a, float b, float t) {
    return a + (b - a) * t;
}

static inline float snap(float v) {
    return ed_ui_snap_pt(v, g_ui.dpr);
}

static inline float hairline(void) {
    return g_ui.inv_dpr > 0.0f ? g_ui.inv_dpr : 0.5f;
}

static inline EdRect snap_rect(EdRect r) {
    float x0 = snap(r.x);
    float y0 = snap(r.y);
    float x1 = snap(r.x + r.w);
    float y1 = snap(r.y + r.h);
    return (EdRect){ x0, y0, x1 > x0 ? (x1 - x0) : 0.0f, y1 > y0 ? (y1 - y0) : 0.0f };
}

static inline uint32_t col_lerp(uint32_t a, uint32_t b, float t) {
    float k = clampf(t, 0.0f, 1.0f);
    if (k <= 0.001f) return a;
    if (k >= 0.999f) return b;
    float aa = (float)((a >> 24) & 0xFFu), ba = (float)((b >> 24) & 0xFFu);
    float ar = (float)((a >> 16) & 0xFFu), br = (float)((b >> 16) & 0xFFu);
    float ag = (float)((a >>  8) & 0xFFu), bg = (float)((b >>  8) & 0xFFu);
    float ab = (float)((a      ) & 0xFFu), bb = (float)((b      ) & 0xFFu);
    uint32_t oa  = (uint32_t)(lerpf(aa, ba, k) + 0.5f);
    uint32_t or_ = (uint32_t)(lerpf(ar, br, k) + 0.5f);
    uint32_t og  = (uint32_t)(lerpf(ag, bg, k) + 0.5f);
    uint32_t ob  = (uint32_t)(lerpf(ab, bb, k) + 0.5f);
    return (oa << 24) | (or_ << 16) | (og << 8) | ob;
}

static inline uint32_t col_mul_alpha(uint32_t c, float mul) {
    float a = ((float)((c >> 24) & 0xFFu) / 255.0f) * clampf(mul, 0.0f, 1.0f);
    return ed_col_with_alpha(c, a);
}

static inline uint32_t pack_srgb_rgba(float r, float g, float b, float a) {
    uint32_t ur = (uint32_t)(clampf(r, 0.0f, 1.0f) * 255.0f + 0.5f);
    uint32_t ug = (uint32_t)(clampf(g, 0.0f, 1.0f) * 255.0f + 0.5f);
    uint32_t ub = (uint32_t)(clampf(b, 0.0f, 1.0f) * 255.0f + 0.5f);
    uint32_t ua = (uint32_t)(clampf(a, 0.0f, 1.0f) * 255.0f + 0.5f);
    return (ua << 24) | (ur << 16) | (ug << 8) | ub;
}

static inline float srgb_to_lin(float c) {
    if (c <= 0.0f) return 0.0f;
    return (c <= 0.04045f) ? (c / 12.92f) : powf((c + 0.055f) / 1.055f, 2.4f);
}

static inline float lin_to_srgb(float c) {
    if (c <= 0.0f) return 0.0f;
    if (c >= 1.0f) return 1.0f;
    return (c <= 0.0031308f) ? (c * 12.92f) : (1.055f * powf(c, 1.0f / 2.4f) - 0.055f);
}

static void rgb_to_hsv(float r, float g, float b, float *oh, float *os, float *ov) {
    float mx = fmaxf(r, fmaxf(g, b));
    float mn = fminf(r, fminf(g, b));
    float d  = mx - mn;
    float h  = 0.0f;
    if (d > 1e-6f) {
        if (mx == r)      h = (g - b) / d + (g < b ? 6.0f : 0.0f);
        else if (mx == g) h = (b - r) / d + 2.0f;
        else              h = (r - g) / d + 4.0f;
        h /= 6.0f;
    }
    *oh = clampf(h, 0.0f, 1.0f);
    *os = (mx > 1e-6f) ? clampf(d / mx, 0.0f, 1.0f) : 0.0f;
    *ov = clampf(mx, 0.0f, 1.0f);
}

static void hsv_to_rgb(float h, float s, float v, float *or_, float *og, float *ob) {
    float hh = (h - floorf(h)) * 6.0f;
    float r = clampf(fabsf(hh - 3.0f) - 1.0f, 0.0f, 1.0f);
    float g = clampf(2.0f - fabsf(hh - 2.0f), 0.0f, 1.0f);
    float b = clampf(2.0f - fabsf(hh - 4.0f), 0.0f, 1.0f);
    *or_ = v * lerpf(1.0f, r, s);
    *og  = v * lerpf(1.0f, g, s);
    *ob  = v * lerpf(1.0f, b, s);
}

static uint64_t fnv1a_bytes(uint64_t seed, const void *data, size_t len) {
    const uint8_t *p = (const uint8_t *)data;
    uint64_t h = seed ? seed : 14695981039346656037ULL;
    for (size_t i = 0; i < len; ++i) {
        h ^= (uint64_t)p[i];
        h *= 1099511628211ULL;
    }
    return h ? h : 1ULL;
}

static inline uint64_t cur_seed(void) {
    return g_ui.id_depth > 0 ? g_ui.id_stack[g_ui.id_depth - 1] : 14695981039346656037ULL;
}

static uint64_t make_id_str(const char *s) {
    if (!s) return fnv1a_bytes(cur_seed(), "", 1);
    return fnv1a_bytes(cur_seed(), s, strlen(s));
}

static uint64_t make_id_u64(uint64_t v) {
    return fnv1a_bytes(cur_seed(), &v, sizeof(v));
}

static uint64_t make_sub_id(uint64_t base, uint32_t tag) {
    return fnv1a_bytes(base, &tag, sizeof(tag));
}

/* Returns visible length of label before "##" hidden ID suffix. */
static size_t label_vis_len(const char *s) {
    if (!s) return 0;
    const char *p = strstr(s, "##");
    return p ? (size_t)(p - s) : strlen(s);
}

/* Decodes one UTF-8 scalar from [s, s+len). Advances *pos. Returns 0xFFFD on invalid. */
static uint32_t utf8_next(const char *s, size_t len, size_t *pos) {
    size_t i = *pos;
    if (i >= len) return 0;
    uint8_t c0 = (uint8_t)s[i];
    if (c0 < 0x80u) {
        *pos = i + 1;
        return c0;
    }
    if ((c0 & 0xE0u) == 0xC0u && i + 1 < len) {
        uint8_t c1 = (uint8_t)s[i + 1];
        if ((c1 & 0xC0u) == 0x80u) {
            uint32_t cp = ((uint32_t)(c0 & 0x1Fu) << 6) | (uint32_t)(c1 & 0x3Fu);
            *pos = i + 2;
            return cp >= 0x80u ? cp : 0xFFFDu;
        }
    } else if ((c0 & 0xF0u) == 0xE0u && i + 2 < len) {
        uint8_t c1 = (uint8_t)s[i + 1], c2 = (uint8_t)s[i + 2];
        if ((c1 & 0xC0u) == 0x80u && (c2 & 0xC0u) == 0x80u) {
            uint32_t cp = ((uint32_t)(c0 & 0x0Fu) << 12) |
                          ((uint32_t)(c1 & 0x3Fu) << 6) |
                          (uint32_t)(c2 & 0x3Fu);
            *pos = i + 3;
            return (cp >= 0x800u && !(cp >= 0xD800u && cp <= 0xDFFFu)) ? cp : 0xFFFDu;
        }
    } else if ((c0 & 0xF8u) == 0xF0u && i + 3 < len) {
        uint8_t c1 = (uint8_t)s[i + 1], c2 = (uint8_t)s[i + 2], c3 = (uint8_t)s[i + 3];
        if ((c1 & 0xC0u) == 0x80u && (c2 & 0xC0u) == 0x80u && (c3 & 0xC0u) == 0x80u) {
            uint32_t cp = ((uint32_t)(c0 & 0x07u) << 18) |
                          ((uint32_t)(c1 & 0x3Fu) << 12) |
                          ((uint32_t)(c2 & 0x3Fu) << 6) |
                          (uint32_t)(c3 & 0x3Fu);
            *pos = i + 4;
            return (cp >= 0x10000u && cp <= 0x10FFFFu) ? cp : 0xFFFDu;
        }
    }
    *pos = i + 1;
    return 0xFFFDu;
}

static size_t utf8_prev_pos(const char *s, size_t pos) {
    if (pos == 0) return 0;
    size_t i = pos - 1;
    while (i > 0 && (((uint8_t)s[i] & 0xC0u) == 0x80u)) --i;
    return i;
}

static size_t utf8_next_pos(const char *s, size_t len, size_t pos) {
    if (pos >= len) return len;
    size_t i = pos + 1;
    while (i < len && (((uint8_t)s[i] & 0xC0u) == 0x80u)) ++i;
    return i;
}

/* -------------------------------------------------------------------------- */
/* 3. Persistent State Tables (Anim, Bool, Scroll)                            */
/* -------------------------------------------------------------------------- */

static float anim_step(uint64_t id, float target) {
    uint32_t mask = ED_ANIM_CAP - 1u;
    uint32_t idx  = (uint32_t)(id ^ (id >> 32)) & mask;
    uint32_t oldest = idx;
    uint32_t oldest_age = 0;
    for (uint32_t probe = 0; probe < 16u; ++probe) {
        uint32_t k = (idx + probe) & mask;
        EdAnimSlot *s = &g_ui.anims[k];
        if (s->id == id) {
            float alpha = 1.0f - expf(-ED_UI_DECAY_RATE * g_ui.dt);
            s->val = lerpf(s->val, target, clampf(alpha, 0.0f, 1.0f));
            if (fabsf(s->val - target) < 0.002f) s->val = target;
            s->last_frame = g_ui.frame_idx;
            return s->val;
        }
        if (s->id == 0) {
            s->id = id;
            s->val = target;
            s->last_frame = g_ui.frame_idx;
            return target;
        }
        uint32_t age = g_ui.frame_idx - s->last_frame;
        if (age > oldest_age) { oldest_age = age; oldest = k; }
    }
    EdAnimSlot *s = &g_ui.anims[oldest];
    s->id = id;
    s->val = target;
    s->last_frame = g_ui.frame_idx;
    return target;
}

static uint8_t *bool_slot(uint64_t id, bool def_val) {
    uint32_t mask = ED_BOOL_CAP - 1u;
    uint32_t idx  = (uint32_t)(id ^ (id >> 32)) & mask;
    for (uint32_t probe = 0; probe < 32u; ++probe) {
        uint32_t k = (idx + probe) & mask;
        EdBoolSlot *s = &g_ui.bools[k];
        if (s->used && s->id == id) return &s->val;
        if (!s->used) {
            s->id = id;
            s->val = def_val ? 1u : 0u;
            s->used = 1u;
            return &s->val;
        }
    }
    EdBoolSlot *s = &g_ui.bools[idx];
    s->id = id;
    s->val = def_val ? 1u : 0u;
    s->used = 1u;
    return &s->val;
}

static EdScrollSlot *scroll_slot(uint64_t id) {
    uint32_t mask = ED_SCROLL_CAP - 1u;
    uint32_t idx  = (uint32_t)(id ^ (id >> 32)) & mask;
    uint32_t oldest = idx;
    uint32_t oldest_age = 0;
    for (uint32_t probe = 0; probe < 16u; ++probe) {
        uint32_t k = (idx + probe) & mask;
        EdScrollSlot *s = &g_ui.scrolls[k];
        if (s->id == id) { s->last_frame = g_ui.frame_idx; return s; }
        if (s->id == 0) {
            memset(s, 0, sizeof(*s));
            s->id = id;
            s->last_frame = g_ui.frame_idx;
            return s;
        }
        uint32_t age = g_ui.frame_idx - s->last_frame;
        if (age > oldest_age) { oldest_age = age; oldest = k; }
    }
    EdScrollSlot *s = &g_ui.scrolls[oldest];
    memset(s, 0, sizeof(*s));
    s->id = id;
    s->last_frame = g_ui.frame_idx;
    return s;
}

/* -------------------------------------------------------------------------- */
/* 4. CoreText Glyph Atlas (1024x1024 R8Unorm, 2 px gutter)                   */
/* -------------------------------------------------------------------------- */

static const uint32_t kPrebakeSymbols[] = {
    /* Triangles & arrows */
    0x25B8, 0x25BE, 0x25C2, 0x25B4, /* ▸ ▾ ◂ ▴ */
    0x25C0, 0x25B6, 0x25B2, 0x25BC, /* ◀ ▶ ▲ ▼ */
    0x25B7, 0x25C1, 0x25B3, 0x25BD, /* ▷ ◁ △ ▽ */
    0x2190, 0x2192, 0x2191, 0x2193, /* ← → ↑ ↓ */
    0x2194, 0x2195, 0x2196, 0x2197, /* ↔ ↕ ↖ ↗ */
    0x2198, 0x2199, 0x21A9, 0x21AA, /* ↘ ↙ ↩ ↪ */
    0x21BB, 0x21BA, 0x21D2, 0x21D4, /* ↻ ↺ ⇒ ⇔ */
    /* macOS keycap & modifier symbols */
    0x2318, 0x21E7, 0x2325, 0x2303, /* ⌘ ⇧ ⌥ ⌃ */
    0x23CE, 0x232B, 0x2326, 0x21E5, /* ⏎ ⌫ ⌦ ⇥ */
    0x21E4, 0x238B, 0x21EA, 0x2423, /* ⇤ ⎋ ⇪ ␣ */
    /* Checks, crosses, math & operators */
    0x2713, 0x2714, 0x2715, 0x2717, /* ✓ ✔ ✕ ✗ */
    0x2212, 0x00D7, 0x00F7, 0x00B1, /* − × ÷ ± */
    0x221E, 0x2248, 0x2260, 0x2264, /* ∞ ≈ ≠ ≤ */
    0x2265, 0x221A, 0x2295, 0x2296, /* ≥ √ ⊕ ⊖ */
    0x2297, 0x2298, 0x2299, 0x2206, /* ⊗ ⊘ ⊙ ∆ */
    /* Bullets, diamonds, shapes, stars */
    0x00B7, 0x2022, 0x25E6, 0x2023, /* · • ◦ ‣ */
    0x25C6, 0x25C7, 0x25C8, 0x2B26, /* ◆ ◇ ◈ ⬦ */
    0x25A0, 0x25A1, 0x25AA, 0x25AB, /* ■ □ ▪ ▫ */
    0x25CF, 0x25CB, 0x25C9, 0x25CE, /* ● ○ ◉ ◎ */
    0x2605, 0x2606, 0x2726, 0x2727, /* ★ ☆ ✦ ✧ */
    0x2261, 0x22EE, 0x22EF, 0x2026, /* ≡ ⋮ ⋯ … */
    0x2315, 0x2316, 0x2699, 0x26A0, /* ⌕ ⌖ ⚙ ⚠ */
    0x2690, 0x2691, 0x2139, 0x2500, /* ⚐ ⚑ ℹ ─ */
    0x2502, 0x251C, 0x2514, 0x23F8, /* │ ├ └ ⏸ */
    0x23F9, 0x23FA, 0x23EE, 0x23ED, /* ⏹ ⏺ ⏮ ⏭ */
    /* Typography, units & Greek */
    0x2013, 0x2014, 0x2018, 0x2019, /* – — ‘ ’ */
    0x201C, 0x201D, 0x00AB, 0x00BB, /* “ ” « » */
    0x2039, 0x203A, 0x00B0, 0x00B5, /* ‹ › ° µ */
    0x0394, 0x03A3, 0x03A9, 0x03C0, /* Δ Σ Ω π */
    0x03B1, 0x03B2, 0x03B3, 0x03B8, /* α β γ θ */
    0x03BB, 0x03BC, 0x03C6, 0x00B2, /* λ μ φ ² */
    0x00B3, 0x00BD, 0x00BC, 0x00BE, /* ³ ½ ¼ ¾ */
    0x00A7, 0x00A9, 0x2122, 0x00A0  /* § © ™ NBSP */
};

static const char *const kKernPairs[] = {
    "AV","AW","AT","AY","AC","AO","AG","AQ","FA","LT","LV","LW","LY",
    "PA","TA","Te","To","Tr","Tu","Ty","Ta","Tc","Td","Tg","Ts","Tw",
    "VA","Ve","Vo","Va","Vu","Vy","WA","We","Wo","Wa","YA","Ye","Yo",
    "Ya","Yu","av","aw","ay","f.","f,","r.","r,","v.","v,","w.","w,",
    "y.","y,","P.","P,","F.","F,","T.","T,","V.","V,","W.","W,","Y.","Y,",
    "Ko","Ke","Ku","Ky","ox","xo","Pr","Qu"
};

static CTFontRef create_face_ctfont(EdFontId fid, float px_size) {
    NSFont *nsf = nil;
    switch (fid) {
        case ED_FONT_UI:
            nsf = [NSFont systemFontOfSize:px_size weight:NSFontWeightRegular];
            if (!nsf) nsf = [NSFont fontWithName:@"HelveticaNeue" size:px_size];
            break;
        case ED_FONT_UI_SEMI:
            nsf = [NSFont systemFontOfSize:px_size weight:NSFontWeightSemibold];
            if (!nsf) nsf = [NSFont fontWithName:@"HelveticaNeue-Medium" size:px_size];
            break;
        case ED_FONT_UI_SM:
            nsf = [NSFont systemFontOfSize:px_size weight:NSFontWeightMedium];
            if (!nsf) nsf = [NSFont fontWithName:@"HelveticaNeue" size:px_size];
            break;
        case ED_FONT_MONO:
            nsf = [NSFont monospacedSystemFontOfSize:px_size weight:NSFontWeightRegular];
            if (!nsf) nsf = [NSFont fontWithName:@"Menlo-Regular" size:px_size];
            break;
        case ED_FONT_SERIF: {
            NSFontDescriptor *base = [[NSFont systemFontOfSize:px_size] fontDescriptor];
            NSFontDescriptor *serif = [base fontDescriptorWithDesign:NSFontDescriptorSystemDesignSerif];
            if (serif) nsf = [NSFont fontWithDescriptor:serif size:px_size];
            if (!nsf) nsf = [NSFont fontWithName:@"Georgia" size:px_size];
            break;
        }
        default:
            nsf = [NSFont systemFontOfSize:px_size weight:NSFontWeightRegular];
            break;
    }
    if (nsf) {
        return (CTFontRef)CFRetain((__bridge CTFontRef)nsf);
    }
    return CTFontCreateWithName(CFSTR("Helvetica"), px_size, NULL);
}

static bool atlas_alloc_rect(uint32_t w, uint32_t h, uint32_t *ox, uint32_t *oy) {
    const uint32_t dim = ED_UI_ATLAS_DIM;
    const uint32_t gut = ED_UI_ATLAS_GUTTER_PX;
    if (w == 0 || h == 0) { *ox = 0; *oy = 0; return true; }
    if (w + gut * 2u > dim || h + gut * 2u > dim) return false;
    if (g_ui.shelf_x + w + gut > dim) {
        g_ui.shelf_x = gut;
        g_ui.shelf_y += g_ui.shelf_h + gut;
        g_ui.shelf_h = 0;
    }
    if (g_ui.shelf_y + h + gut > dim) return false;
    *ox = g_ui.shelf_x;
    *oy = g_ui.shelf_y;
    g_ui.shelf_x += w + gut;
    if (h > g_ui.shelf_h) g_ui.shelf_h = h;
    return true;
}

static EdGlyph *glyph_slot_for(EdFontFace *face, uint32_t cp, bool insert) {
    if (cp < 128u) return &face->ascii[cp];
    uint32_t mask = ED_GLYPH_MAP_CAP - 1u;
    uint32_t h = (cp * 2654435761u) & mask;
    for (uint32_t i = 0; i < ED_GLYPH_MAP_CAP; ++i) {
        uint32_t k = (h + i) & mask;
        EdGlyph *g = &face->map[k];
        if (g->cp == cp && g->valid != 0) return g;
        if (g->valid == 0) return insert ? g : NULL;
    }
    return NULL;
}

static const EdGlyph *bake_glyph(EdFontId fid, uint32_t cp) {
    if ((uint32_t)fid >= ED_FONT_COUNT || !g_ui.atlas_px) return NULL;
    EdFontFace *face = &g_ui.fonts[fid];
    if (!face->ct_font) return NULL;

    EdGlyph *slot = glyph_slot_for(face, cp, true);
    if (!slot) return NULL;
    if (slot->valid != 0) return slot;

    memset(slot, 0, sizeof(*slot));
    slot->cp = cp;

    UniChar u16[2];
    CFIndex u16_len = 0;
    if (cp <= 0xFFFFu) {
        u16[0] = (UniChar)cp;
        u16_len = 1;
    } else if (cp <= 0x10FFFFu) {
        uint32_t v = cp - 0x10000u;
        u16[0] = (UniChar)(0xD800u + (v >> 10));
        u16[1] = (UniChar)(0xDC00u + (v & 0x3FFu));
        u16_len = 2;
    } else {
        slot->valid = 2;
        return slot;
    }

    CGGlyph glyphs[2] = {0, 0};
    CTFontRef use_font = (CTFontRef)CFRetain(face->ct_font);
    bool got = CTFontGetGlyphsForCharacters(use_font, u16, glyphs, u16_len) && glyphs[0] != 0;

    if (!got) {
        /* Prefer Apple Symbols / Menlo / STIX before generic CTFontCreateForString
         * so technical glyphs stay crisp monochrome instead of color emoji. */
        static const CFStringRef kFbNames[] = {
            CFSTR("AppleSymbols"), CFSTR("Menlo-Regular"), CFSTR("STIXTwoMath-Regular"),
            CFSTR("LucidaGrande"), CFSTR("HiraginoSans-W3")
        };
        CGFloat sz = CTFontGetSize(face->ct_font);
        for (size_t fi = 0; fi < sizeof(kFbNames) / sizeof(kFbNames[0]) && !got; ++fi) {
            CTFontRef sym = CTFontCreateWithName(kFbNames[fi], sz, NULL);
            if (!sym) continue;
            CGGlyph sg[2] = {0, 0};
            if (CTFontGetGlyphsForCharacters(sym, u16, sg, u16_len) && sg[0] != 0) {
                CFRelease(use_font);
                use_font = sym;
                glyphs[0] = sg[0];
                got = true;
            } else {
                CFRelease(sym);
            }
        }
    }

    if (!got) {
        CFStringRef str = CFStringCreateWithCharacters(kCFAllocatorDefault, u16, u16_len);
        if (str) {
            CTFontRef fb = CTFontCreateForString(face->ct_font, str, CFRangeMake(0, u16_len));
            if (fb) {
                CGGlyph fg[2] = {0, 0};
                if (CTFontGetGlyphsForCharacters(fb, u16, fg, u16_len) && fg[0] != 0) {
                    CFStringRef ps = CTFontCopyPostScriptName(fb);
                    bool is_last_resort = false;
                    if (ps) {
                        is_last_resort = (CFStringFind(ps, CFSTR("LastResort"), 0).location != kCFNotFound);
                        CFRelease(ps);
                    }
                    if (!is_last_resort) {
                        CFRelease(use_font);
                        use_font = fb;
                        glyphs[0] = fg[0];
                        got = true;
                    } else {
                        CFRelease(fb);
                    }
                } else {
                    CFRelease(fb);
                }
            }
            CFRelease(str);
        }
    }

    if (!got) {
        CFRelease(use_font);
        slot->valid = 2;
        slot->adv_pt = face->space_adv_pt > 0.0f ? face->space_adv_pt : 6.0f;
        return slot;
    }

    float dpr = g_ui.atlas_dpr > 0.0f ? g_ui.atlas_dpr : 1.0f;
    float inv_dpr = 1.0f / dpr;

    CGSize adv = CGSizeZero;
    CTFontGetAdvancesForGlyphs(use_font, kCTFontOrientationHorizontal, &glyphs[0], &adv, 1);
    slot->adv_pt = (float)adv.width * inv_dpr;

    if (cp == ' ' || cp == 0x00A0u) {
        CFRelease(use_font);
        slot->valid = 1;
        return slot;
    }

    CGRect bb = CGRectZero;
    CTFontGetBoundingRectsForGlyphs(use_font, kCTFontOrientationHorizontal, &glyphs[0], &bb, 1);
    if (bb.size.width <= 0.001 || bb.size.height <= 0.001) {
        CFRelease(use_font);
        slot->valid = 1;
        return slot;
    }

    const int pad = 1;
    int x0 = (int)floor(bb.origin.x) - pad;
    int y0 = (int)floor(bb.origin.y) - pad;
    int x1 = (int)ceil(bb.origin.x + bb.size.width) + pad;
    int y1 = (int)ceil(bb.origin.y + bb.size.height) + pad;
    uint32_t gw = (uint32_t)(x1 > x0 ? (x1 - x0) : 1);
    uint32_t gh = (uint32_t)(y1 > y0 ? (y1 - y0) : 1);
    if (gw > 128u || gh > 128u) {
        CFRelease(use_font);
        slot->valid = 2;
        return slot;
    }

    uint32_t ax = 0, ay = 0;
    if (!atlas_alloc_rect(gw, gh, &ax, &ay)) {
        CFRelease(use_font);
        slot->valid = 2;
        return slot;
    }

    uint8_t scratch[128u * 128u];
    memset(scratch, 0, (size_t)gw * (size_t)gh);

    CGColorSpaceRef cs = CGColorSpaceCreateDeviceGray();
    CGContextRef cg = CGBitmapContextCreate(scratch, gw, gh, 8, gw, cs,
                                            (uint32_t)kCGImageAlphaNone);
    if (cg) {
        CGContextSetAllowsAntialiasing(cg, true);
        CGContextSetShouldAntialias(cg, true);
        CGContextSetAllowsFontSmoothing(cg, false);
        CGContextSetShouldSmoothFonts(cg, false);
        CGContextSetAllowsFontSubpixelPositioning(cg, true);
        CGContextSetShouldSubpixelPositionFonts(cg, false);
        CGContextSetGrayFillColor(cg, 1.0, 1.0);
        CGPoint pos = CGPointMake((CGFloat)(-x0), (CGFloat)(-y0));
        CTFontDrawGlyphs(use_font, &glyphs[0], &pos, 1, cg);
        CGContextRelease(cg);
    }
    if (cs) CGColorSpaceRelease(cs);
    CFRelease(use_font);

    for (uint32_t row = 0; row < gh; ++row) {
        memcpy(g_ui.atlas_px + (size_t)(ay + row) * ED_UI_ATLAS_DIM + ax,
               scratch + (size_t)row * gw, gw);
    }

    const float inv_dim = 1.0f / (float)ED_UI_ATLAS_DIM;
    slot->u0    = (float)ax * inv_dim;
    slot->v0    = (float)ay * inv_dim;
    slot->u1    = (float)(ax + gw) * inv_dim;
    slot->v1    = (float)(ay + gh) * inv_dim;
    slot->w_pt  = (float)gw * inv_dpr;
    slot->h_pt  = (float)gh * inv_dpr;
    slot->bx_pt = (float)x0 * inv_dpr;
    slot->by_pt = (float)y1 * inv_dpr;
    slot->valid = 1;

    if (!g_ui.atlas_dirty) {
        g_ui.atlas_dirty = true;
        g_ui.dirty_y0 = ay;
        g_ui.dirty_y1 = ay + gh;
    } else {
        if (ay < g_ui.dirty_y0) g_ui.dirty_y0 = ay;
        if (ay + gh > g_ui.dirty_y1) g_ui.dirty_y1 = ay + gh;
    }
    return slot;
}

static void bake_kern_table(void) {
    memset(g_ui.kern, 0, sizeof(g_ui.kern));
    float inv_dpr = g_ui.atlas_dpr > 0.0f ? (1.0f / g_ui.atlas_dpr) : 1.0f;
    size_t npairs = sizeof(kKernPairs) / sizeof(kKernPairs[0]);
    for (uint32_t fid = 0; fid < ED_FONT_COUNT; ++fid) {
        if (fid == ED_FONT_MONO) continue;
        EdFontFace *face = &g_ui.fonts[fid];
        if (!face->ct_font) continue;
        const void *keys[1] = { kCTFontAttributeName };
        const void *vals[1] = { face->ct_font };
        CFDictionaryRef attrs = CFDictionaryCreate(kCFAllocatorDefault, keys, vals, 1,
                                                   &kCFTypeDictionaryKeyCallBacks,
                                                   &kCFTypeDictionaryValueCallBacks);
        if (!attrs) continue;
        for (size_t i = 0; i < npairs; ++i) {
            uint8_t c0 = (uint8_t)kKernPairs[i][0];
            uint8_t c1 = (uint8_t)kKernPairs[i][1];
            if (face->ascii[c0].valid != 1 || face->ascii[c1].valid != 1) continue;
            CFStringRef str = CFStringCreateWithCString(kCFAllocatorDefault, kKernPairs[i],
                                                        kCFStringEncodingASCII);
            if (!str) continue;
            CFAttributedStringRef astr = CFAttributedStringCreate(kCFAllocatorDefault, str, attrs);
            if (astr) {
                CTLineRef line = CTLineCreateWithAttributedString(astr);
                if (line) {
                    CFArrayRef runs = CTLineGetGlyphRuns(line);
                    if (runs && CFArrayGetCount(runs) == 1) {
                        CTRunRef run = (CTRunRef)CFArrayGetValueAtIndex(runs, 0);
                        if (CTRunGetGlyphCount(run) == 2) {
                            CGPoint pts[2];
                            CTRunGetPositions(run, CFRangeMake(0, 2), pts);
                            float actual_pt = (float)(pts[1].x - pts[0].x) * inv_dpr;
                            float delta_pt  = actual_pt - face->ascii[c0].adv_pt;
                            int q4 = (int)lrintf(delta_pt * 16.0f);
                            if (q4 != 0) {
                                q4 = clampi(q4, -127, 127);
                                uint32_t key = ((fid + 1u) << 24) | ((uint32_t)c0 << 12) | c1;
                                uint32_t mask = ED_KERN_CAP - 1u;
                                uint32_t h = (key * 2654435761u) & mask;
                                for (uint32_t p = 0; p < 16u; ++p) {
                                    uint32_t k = (h + p) & mask;
                                    if (g_ui.kern[k].key == 0 || g_ui.kern[k].key == key) {
                                        g_ui.kern[k].key = key;
                                        g_ui.kern[k].q4  = (int8_t)q4;
                                        break;
                                    }
                                }
                            }
                        }
                    }
                    CFRelease(line);
                }
                CFRelease(astr);
            }
            CFRelease(str);
        }
        CFRelease(attrs);
    }
}

static inline float kern_lookup(EdFontId fid, uint32_t prev_cp, uint32_t cp) {
    if (fid == ED_FONT_MONO || prev_cp == 0 || prev_cp >= 128u || cp >= 128u) return 0.0f;
    uint32_t key = (((uint32_t)fid + 1u) << 24) | (prev_cp << 12) | cp;
    uint32_t mask = ED_KERN_CAP - 1u;
    uint32_t h = (key * 2654435761u) & mask;
    for (uint32_t p = 0; p < 16u; ++p) {
        uint32_t k = (h + p) & mask;
        if (g_ui.kern[k].key == key) return (float)g_ui.kern[k].q4 * (1.0f / 16.0f);
        if (g_ui.kern[k].key == 0) return 0.0f;
    }
    return 0.0f;
}

static void release_fonts(void) {
    for (uint32_t i = 0; i < ED_FONT_COUNT; ++i) {
        if (g_ui.fonts[i].ct_font) {
            CFRelease(g_ui.fonts[i].ct_font);
            g_ui.fonts[i].ct_font = NULL;
        }
    }
}

void ed_ui_rebuild_atlas(float dpr) {
    float s = (isfinite(dpr) && dpr >= 0.5f) ? clampf(dpr, 0.5f, 3.0f) : 2.0f;
    release_fonts();

    if (!g_ui.atlas_px) {
        g_ui.atlas_px = (uint8_t *)calloc(ED_UI_ATLAS_DIM * ED_UI_ATLAS_DIM, 1);
        if (!g_ui.atlas_px) return;
    } else {
        memset(g_ui.atlas_px, 0, ED_UI_ATLAS_DIM * ED_UI_ATLAS_DIM);
    }

    g_ui.atlas_dpr = s;
    g_ui.shelf_x   = ED_UI_ATLAS_GUTTER_PX;
    g_ui.shelf_y   = ED_UI_ATLAS_GUTTER_PX;
    g_ui.shelf_h   = 0;
    g_ui.atlas_dirty = false;
    g_ui.dirty_y0 = 0;
    g_ui.dirty_y1 = 0;

    static const float kSizesPt[ED_FONT_COUNT] = { 12.0f, 12.0f, 10.5f, 11.5f, 16.0f };
    float inv_s = 1.0f / s;

    for (uint32_t i = 0; i < ED_FONT_COUNT; ++i) {
        EdFontFace *f = &g_ui.fonts[i];
        memset(f, 0, sizeof(*f));
        f->size_pt = kSizesPt[i];
        float px_sz = ceilf(kSizesPt[i] * s);
        f->ct_font = create_face_ctfont((EdFontId)i, px_sz);
        if (!f->ct_font) continue;
        f->ascent_pt  = (float)CTFontGetAscent(f->ct_font) * inv_s;
        f->descent_pt = (float)CTFontGetDescent(f->ct_font) * inv_s;
        f->leading_pt = (float)CTFontGetLeading(f->ct_font) * inv_s;
        f->cap_h_pt   = (float)CTFontGetCapHeight(f->ct_font) * inv_s;
        f->line_h_pt  = ceilf(f->ascent_pt + f->descent_pt + fmaxf(0.0f, f->leading_pt));

        for (uint32_t cp = 0x20u; cp <= 0x7Eu; ++cp) {
            bake_glyph((EdFontId)i, cp);
        }
        f->space_adv_pt = f->ascii[' '].adv_pt > 0.0f ? f->ascii[' '].adv_pt : (kSizesPt[i] * 0.3f);

        if (i == ED_FONT_MONO) {
            float max_d = 0.0f;
            for (uint32_t cp = '0'; cp <= '9'; ++cp) {
                if (f->ascii[cp].adv_pt > max_d) max_d = f->ascii[cp].adv_pt;
            }
            if (max_d > 0.0f) {
                for (uint32_t cp = '0'; cp <= '9'; ++cp) f->ascii[cp].adv_pt = max_d;
            }
        }

        size_t nsym = sizeof(kPrebakeSymbols) / sizeof(kPrebakeSymbols[0]);
        for (size_t k = 0; k < nsym; ++k) {
            bake_glyph((EdFontId)i, kPrebakeSymbols[k]);
        }
    }

    bake_kern_table();
    g_ui.atlas_ready = true;

    if (g_atlas_tex) {
        [g_atlas_tex replaceRegion:MTLRegionMake2D(0, 0, ED_UI_ATLAS_DIM, ED_UI_ATLAS_DIM)
                       mipmapLevel:0
                         withBytes:g_ui.atlas_px
                       bytesPerRow:ED_UI_ATLAS_DIM];
        g_ui.atlas_dirty = false;
    }
}

static void flush_atlas_dirty(void) {
    if (!g_ui.atlas_dirty || !g_atlas_tex || !g_ui.atlas_px) return;
    uint32_t y0 = g_ui.dirty_y0;
    uint32_t y1 = g_ui.dirty_y1 > ED_UI_ATLAS_DIM ? ED_UI_ATLAS_DIM : g_ui.dirty_y1;
    if (y1 > y0) {
        [g_atlas_tex replaceRegion:MTLRegionMake2D(0, y0, ED_UI_ATLAS_DIM, y1 - y0)
                       mipmapLevel:0
                         withBytes:g_ui.atlas_px + (size_t)y0 * ED_UI_ATLAS_DIM
                       bytesPerRow:ED_UI_ATLAS_DIM];
    }
    g_ui.atlas_dirty = false;
}

static const EdGlyph *get_glyph(EdFontId fid, uint32_t cp) {
    if ((uint32_t)fid >= ED_FONT_COUNT) fid = ED_FONT_UI;
    if (!g_ui.atlas_ready) ed_ui_rebuild_atlas(g_ui.dpr > 0.0f ? g_ui.dpr : 2.0f);
    EdFontFace *f = &g_ui.fonts[fid];
    EdGlyph *g = glyph_slot_for(f, cp, false);
    if (g && g->valid != 0) return g;
    return bake_glyph(fid, cp);
}

/* -------------------------------------------------------------------------- */
/* 5. Primitive Batcher, Clip Stack & Low-Level SDF Draw                      */
/* -------------------------------------------------------------------------- */

static inline EdRect cur_clip_pt(void) {
    if (g_ui.clip_depth > 0) return g_ui.clip_stack[g_ui.clip_depth - 1];
    return (EdRect){ 0.0f, 0.0f, g_ui.w_pt, g_ui.h_pt };
}

static void push_clip_raw(EdRect r) {
    EdRect win = { 0.0f, 0.0f, g_ui.w_pt, g_ui.h_pt };
    EdRect c = ed_ui_rect_intersect(r, win);
    if (g_ui.clip_depth < ED_CLIP_STACK_CAP) {
        g_ui.clip_stack[g_ui.clip_depth++] = c;
    }
}

void ed_ui_push_clip(EdRect r) {
    bool bad = !isfinite(r.x) || !isfinite(r.y) || !isfinite(r.w) || !isfinite(r.h) ||
               r.w < -0.5f || r.h < -0.5f;
    if (bad) {
        g_ui.audit.scissor_oob++;
        r = (EdRect){ 0.0f, 0.0f, 0.0f, 0.0f };
    } else if (g_ui.clip_depth <= 1u) {
        uint16_t tmp[4];
        bool oob = false;
        ed_ui_rect_to_scissor_px(r, g_ui.dpr, g_ui.draw_w, g_ui.draw_h, tmp, &oob);
        if (oob) g_ui.audit.scissor_oob++;
    }
    EdRect parent = cur_clip_pt();
    EdRect c = ed_ui_rect_intersect(parent, r);
    if (g_ui.clip_depth < ED_CLIP_STACK_CAP) {
        g_ui.clip_stack[g_ui.clip_depth++] = c;
    }
}

void ed_ui_pop_clip(void) {
    if (g_ui.clip_depth > 1u) g_ui.clip_depth--;
}

void ed_ui_set_layer(EdUiLayer layer) {
    g_ui.layer = ((uint32_t)layer < ED_LAYER_COUNT) ? layer : ED_LAYER_BASE;
}

EdUiLayer ed_ui_get_layer(void) {
    return g_ui.layer;
}

static bool prim_is_finite(const EdPrim *p) {
    return isfinite(p->rect[0]) && isfinite(p->rect[1]) &&
           isfinite(p->rect[2]) && isfinite(p->rect[3]) &&
           isfinite(p->p[0]) && isfinite(p->p[1]) &&
           isfinite(p->p[2]) && isfinite(p->p[3]) &&
           isfinite(p->border) && isfinite(p->soft);
}

static void emit_prim(EdPrim p) {
    if (!prim_is_finite(&p)) {
        g_ui.audit.nan_verts++;
        return;
    }
    if (g_ui.prim_count >= ED_MAX_UI_PRIMS) return;

    EdRect cp = cur_clip_pt();
    if (cp.w <= 0.0f || cp.h <= 0.0f) return;

    uint16_t sc[4];
    ed_ui_rect_to_scissor_px(cp, g_ui.dpr, g_ui.draw_w, g_ui.draw_h, sc, NULL);
    if (sc[2] <= sc[0] || sc[3] <= sc[1]) return;

    if (p.kind == ED_PRIM_RECT || p.kind == ED_PRIM_GLYPH ||
        p.kind == ED_PRIM_CIRCLE || p.kind == ED_PRIM_DIAMOND ||
        p.kind == ED_PRIM_HSV || p.kind == ED_PRIM_IMAGE) {
        float pad = g_ui.inv_dpr * 2.0f;
        if (p.rect[2] <= 0.0f || p.rect[3] <= 0.0f) return;
        if (p.rect[0] + p.rect[2] + pad < cp.x || p.rect[0] - pad > cp.x + cp.w ||
            p.rect[1] + p.rect[3] + pad < cp.y || p.rect[1] - pad > cp.y + cp.h) {
            return;
        }
    }

    p.clip[0] = sc[0]; p.clip[1] = sc[1]; p.clip[2] = sc[2]; p.clip[3] = sc[3];

    uint16_t idx = (uint16_t)g_ui.prim_count++;
    g_ui.prims[idx] = p;
    g_ui.prim_next[idx] = ED_PRIM_NONE;

    uint32_t l = (uint32_t)g_ui.layer;
    if (g_ui.layer_head[l] == ED_PRIM_NONE) g_ui.layer_head[l] = idx;
    else g_ui.prim_next[g_ui.layer_tail[l]] = idx;
    g_ui.layer_tail[l] = idx;
    g_ui.layer_count[l]++;
}

void ed_ui_draw_prim(const EdPrim *p) {
    if (!p) return;
    if (!prim_is_finite(p)) {
        g_ui.audit.nan_verts++;
        return;
    }
    if (g_ui.prim_count >= ED_MAX_UI_PRIMS) return;
    EdPrim cp = *p;
    if (cp.clip[0] == 0 && cp.clip[1] == 0 && cp.clip[2] == 0 && cp.clip[3] == 0) {
        emit_prim(cp);
        return;
    }
    uint32_t dw = g_ui.draw_w > 65535u ? 65535u : g_ui.draw_w;
    uint32_t dh = g_ui.draw_h > 65535u ? 65535u : g_ui.draw_h;
    if (cp.clip[2] > dw || cp.clip[3] > dh || cp.clip[0] > dw || cp.clip[1] > dh) {
        g_ui.audit.scissor_oob++;
        if (cp.clip[0] > dw) cp.clip[0] = (uint16_t)dw;
        if (cp.clip[2] > dw) cp.clip[2] = (uint16_t)dw;
        if (cp.clip[1] > dh) cp.clip[1] = (uint16_t)dh;
        if (cp.clip[3] > dh) cp.clip[3] = (uint16_t)dh;
    }
    if (cp.clip[2] <= cp.clip[0] || cp.clip[3] <= cp.clip[1]) return;

    uint16_t idx = (uint16_t)g_ui.prim_count++;
    g_ui.prims[idx] = cp;
    g_ui.prim_next[idx] = ED_PRIM_NONE;
    uint32_t l = (uint32_t)g_ui.layer;
    if (g_ui.layer_head[l] == ED_PRIM_NONE) g_ui.layer_head[l] = idx;
    else g_ui.prim_next[g_ui.layer_tail[l]] = idx;
    g_ui.layer_tail[l] = idx;
    g_ui.layer_count[l]++;
}

static void draw_rect_ex(EdRect r, float rtl, float rtr, float rbr, float rbl,
                         uint32_t col0, uint32_t col1, float border_w,
                         uint16_t flags, uint32_t aux) {
    if (r.w <= 0.0f || r.h <= 0.0f) return;
    EdPrim p = {0};
    p.rect[0] = r.x; p.rect[1] = r.y; p.rect[2] = r.w; p.rect[3] = r.h;
    p.p[0] = rtl; p.p[1] = rtr; p.p[2] = rbr; p.p[3] = rbl;
    p.col0 = col0; p.col1 = col1; p.border = border_w;
    p.kind = ED_PRIM_RECT; p.flags = flags; p.aux = aux;
    emit_prim(p);
}

void ed_ui_draw_rect(EdRect r, float radius, uint32_t fill, uint32_t border, float border_w) {
    draw_rect_ex(r, radius, radius, radius, radius, fill, border, border_w, ED_PF_NONE, 0);
}

void ed_ui_draw_line(EdVec2 p0, EdVec2 p1, float w_pt, uint32_t col, bool dashed) {
    if ((col >> 24) == 0) return;
    EdPrim p = {0};
    p.rect[0] = p0.x; p.rect[1] = p0.y; p.rect[2] = p1.x; p.rect[3] = p1.y;
    p.col0 = col;
    p.border = w_pt > 0.0f ? w_pt : hairline();
    p.kind = ED_PRIM_LINE;
    p.flags = dashed ? ED_PF_DASHED : ED_PF_NONE;
    emit_prim(p);
}

static void draw_qbez(EdVec2 p0, EdVec2 p1, EdVec2 p2, float w_pt, uint32_t col) {
    if ((col >> 24) == 0) return;
    EdPrim p = {0};
    p.rect[0] = p0.x; p.rect[1] = p0.y; p.rect[2] = p2.x; p.rect[3] = p2.y;
    p.p[0] = p1.x; p.p[1] = p1.y;
    p.col0 = col;
    p.border = w_pt > 0.0f ? w_pt : 1.5f;
    p.kind = ED_PRIM_QBEZ;
    emit_prim(p);
}

void ed_ui_draw_circle(EdVec2 c, float r_pt, uint32_t fill, uint32_t border, float border_w) {
    if (r_pt <= 0.0f) return;
    EdPrim p = {0};
    p.rect[0] = c.x - r_pt; p.rect[1] = c.y - r_pt;
    p.rect[2] = r_pt * 2.0f; p.rect[3] = r_pt * 2.0f;
    p.col0 = fill; p.col1 = border; p.border = border_w;
    p.kind = ED_PRIM_CIRCLE;
    emit_prim(p);
}

static void draw_key_glyph(EdVec2 c, float r_pt, uint32_t fill, uint32_t border,
                           float border_w, EdKeyGlyph glyph) {
    if (r_pt <= 0.0f) return;
    EdPrim p = {0};
    p.rect[0] = c.x - r_pt; p.rect[1] = c.y - r_pt;
    p.rect[2] = r_pt * 2.0f; p.rect[3] = r_pt * 2.0f;
    p.col0 = fill; p.col1 = border; p.border = border_w;
    p.kind = ED_PRIM_DIAMOND;
    p.aux = (uint32_t)glyph;
    emit_prim(p);
}

void ed_ui_draw_diamond(EdVec2 c, float r_pt, uint32_t fill, uint32_t border, float border_w) {
    draw_key_glyph(c, r_pt, fill, border, border_w, ED_KG_NORMAL);
}

void ed_ui_draw_shadow(EdRect r, float radius, float sigma_pt, float dx_pt, float dy_pt, uint32_t col) {
    if (r.w <= 0.0f || r.h <= 0.0f || (col >> 24) == 0) return;
    EdPrim p = {0};
    p.rect[0] = r.x + dx_pt; p.rect[1] = r.y + dy_pt;
    p.rect[2] = r.w; p.rect[3] = r.h;
    p.p[0] = radius; p.col0 = col;
    p.soft = sigma_pt > 0.5f ? sigma_pt : 0.5f;
    p.kind = ED_PRIM_SHADOW;
    emit_prim(p);
}

void ed_ui_draw_image(EdRect r, uint32_t tex_slot, float u0, float v0, float u1, float v1, uint32_t tint) {
    if (r.w <= 0.0f || r.h <= 0.0f) return;
    EdPrim p = {0};
    p.rect[0] = r.x; p.rect[1] = r.y; p.rect[2] = r.w; p.rect[3] = r.h;
    p.p[0] = u0; p.p[1] = v0; p.p[2] = u1; p.p[3] = v1;
    p.col0 = tint;
    p.kind = ED_PRIM_IMAGE;
    p.aux = tex_slot < ED_UI_MAX_IMAGE_SLOTS ? tex_slot : 0u;
    emit_prim(p);
}

/* -------------------------------------------------------------------------- */
/* 6. Text Measurement & Rendering                                            */
/* -------------------------------------------------------------------------- */

static float measure_text_n(const char *s, size_t len, EdFontId font) {
    if (!s || len == 0) return 0.0f;
    if ((uint32_t)font >= ED_FONT_COUNT) font = ED_FONT_UI;
    float x = 0.0f;
    uint32_t prev = 0;
    size_t pos = 0;
    while (pos < len) {
        uint32_t cp = utf8_next(s, len, &pos);
        if (cp == '\n' || cp == '\r') break;
        if (cp == '\t') {
            x += g_ui.fonts[font].space_adv_pt * 4.0f;
            prev = 0;
            continue;
        }
        const EdGlyph *g = get_glyph(font, cp);
        if (g) x += kern_lookup(font, prev, cp) + g->adv_pt;
        prev = cp;
    }
    return x;
}

float ed_ui_measure_text(const char *text, EdFontId font) {
    if (!text) return 0.0f;
    return measure_text_n(text, strlen(text), font);
}

static float draw_text_raw(float x_pt, float baseline_pt, const char *s, size_t len,
                           EdFontId font, uint32_t col, bool count_missing) {
    if (!s || len == 0 || (col >> 24) == 0) return x_pt;
    if ((uint32_t)font >= ED_FONT_COUNT) font = ED_FONT_UI;
    float pen_x = x_pt;
    float base_y = snap(baseline_pt);
    uint32_t prev = 0;
    size_t pos = 0;
    while (pos < len) {
        uint32_t cp = utf8_next(s, len, &pos);
        if (cp == '\n' || cp == '\r') break;
        if (cp == '\t') {
            pen_x += g_ui.fonts[font].space_adv_pt * 4.0f;
            prev = 0;
            continue;
        }
        const EdGlyph *g = get_glyph(font, cp);
        if (!g || g->valid != 1) {
            if (count_missing) g_ui.audit.missing_glyphs++;
            float adv = g ? g->adv_pt : 6.0f;
            float th = g_ui.fonts[font].cap_h_pt > 0.0f ? g_ui.fonts[font].cap_h_pt : 8.0f;
            ed_ui_draw_rect((EdRect){ snap(pen_x + 0.5f), snap(base_y - th),
                                      fmaxf(adv - 1.5f, 3.0f), th },
                            1.0f, 0u, col_mul_alpha(col, 0.5f), hairline());
            pen_x += adv;
            prev = 0;
            continue;
        }
        pen_x += kern_lookup(font, prev, cp);
        if (g->w_pt > 0.0f && g->h_pt > 0.0f) {
            EdPrim p = {0};
            p.rect[0] = snap(pen_x + g->bx_pt);
            p.rect[1] = snap(base_y - g->by_pt);
            p.rect[2] = g->w_pt;
            p.rect[3] = g->h_pt;
            p.p[0] = g->u0; p.p[1] = g->v0; p.p[2] = g->u1; p.p[3] = g->v1;
            p.col0 = col;
            p.kind = ED_PRIM_GLYPH;
            p.aux  = (uint32_t)font;
            emit_prim(p);
        }
        pen_x += g->adv_pt;
        prev = cp;
    }
    return pen_x;
}

static float text_baseline_in_rect(EdRect r, EdFontId font) {
    if ((uint32_t)font >= ED_FONT_COUNT) font = ED_FONT_UI;
    if (!g_ui.atlas_ready) ed_ui_rebuild_atlas(g_ui.dpr > 0.0f ? g_ui.dpr : 2.0f);
    const EdFontFace *f = &g_ui.fonts[font];
    float mid = r.y + r.h * 0.5f;
    float half = (f->ascent_pt - f->descent_pt) * 0.5f;
    return snap(mid + half);
}

static void draw_text_in_rect(EdRect r, const char *s, size_t len, EdFontId font,
                              uint32_t col, int align, bool ellipsize, bool audit_clip) {
    if (!s || len == 0 || r.w <= 0.0f || r.h <= 0.0f) return;
    float tw = measure_text_n(s, len, font);
    float base_y = text_baseline_in_rect(r, font);

    if (tw <= r.w + 1.5f) {
        float x = r.x;
        if (align == 0) x = r.x + (r.w - tw) * 0.5f;
        else if (align > 0) x = r.x + r.w - tw;
        draw_text_raw(snap(x), base_y, s, len, font, col, true);
        return;
    }

    if (audit_clip) g_ui.audit.clipped_labels++;

    if (ellipsize) {
        const char *ell = "\xE2\x80\xA6"; /* … */
        float ew = measure_text_n(ell, 3, font);
        float avail = r.w - ew;
        if (avail <= 2.0f) {
            ed_ui_push_clip(r);
            draw_text_raw(snap(r.x), base_y, ell, 3, font, col, true);
            ed_ui_pop_clip();
            return;
        }
        size_t pos = 0, fit = 0;
        float acc = 0.0f;
        uint32_t prev = 0;
        while (pos < len) {
            size_t next = pos;
            uint32_t cp = utf8_next(s, len, &next);
            const EdGlyph *g = get_glyph(font, cp);
            float adv = g ? (kern_lookup(font, prev, cp) + g->adv_pt) : 6.0f;
            if (acc + adv > avail) break;
            acc += adv;
            fit = next;
            pos = next;
            prev = cp;
        }
        float end_x = draw_text_raw(snap(r.x), base_y, s, fit, font, col, true);
        draw_text_raw(end_x, base_y, ell, 3, font, col, true);
    } else {
        ed_ui_push_clip(r);
        float x = (align > 0) ? (r.x + r.w - tw) : r.x;
        draw_text_raw(snap(x), base_y, s, len, font, col, true);
        ed_ui_pop_clip();
    }
}

/* -------------------------------------------------------------------------- */
/* 7. Audit Overlap Tracking & Hit-Testing (4-Tier Input Firewall)            */
/* -------------------------------------------------------------------------- */

static inline EdLayoutFrame *cur_lf(void) {
    return &g_ui.layout_stack[g_ui.layout_depth > 0 ? g_ui.layout_depth - 1 : 0];
}

static void audit_register_rect(EdRect r, bool is_panel) {
    if (r.w <= 1.0f || r.h <= 1.0f) return;
    if (g_ui.audit_rect_count >= ED_AUDIT_RECT_CAP) return;
    uint64_t scope = is_panel ? 0ULL : cur_lf()->id;
    uint8_t  layer = (uint8_t)g_ui.layer;
    uint8_t  ip    = is_panel ? 1u : 0u;
    for (uint32_t i = 0; i < g_ui.audit_rect_count; ++i) {
        const EdAuditRect *o = &g_ui.audit_rects[i];
        if (o->layer != layer || o->is_panel != ip || o->scope != scope) continue;
        EdRect is = ed_ui_rect_intersect(r, o->r);
        if (is.w > 1.5f && is.h > 1.5f) {
            g_ui.audit.ui_overlaps++;
            break;
        }
    }
    g_ui.audit_rects[g_ui.audit_rect_count++] = (EdAuditRect){
        .r = r, .scope = scope, .layer = layer, .is_panel = ip
    };
}

bool ed_ui_is_point_in_popup(float x_pt, float y_pt) {
    for (uint32_t i = 0; i < g_ui.prev_popup_count; ++i) {
        if (ed_ui_rect_contains(g_ui.prev_popups[i], x_pt, y_pt)) return true;
    }
    for (uint32_t i = 0; i < g_ui.cur_popup_count; ++i) {
        if (ed_ui_rect_contains(g_ui.cur_popups[i], x_pt, y_pt)) return true;
    }
    return false;
}

static bool can_hover_layer(void) {
    if (g_ui.layer < ED_LAYER_OVERLAY && (g_ui.prev_modal_open || g_ui.modal_open)) return false;
    if (g_ui.layer < ED_LAYER_POPUP && ed_ui_is_point_in_popup(g_ui.in.mx, g_ui.in.my)) return false;
    return true;
}

static bool rect_hovered(EdRect r) {
    if (!can_hover_layer()) return false;
    EdRect vis = ed_ui_rect_intersect(r, cur_clip_pt());
    if (vis.w <= 0.0f || vis.h <= 0.0f) return false;
    return ed_ui_rect_contains(vis, g_ui.in.mx, g_ui.in.my);
}

static void record_item(uint64_t id, EdRect r, bool hovered, bool active) {
    g_ui.last_item_id = id;
    g_ui.last_item_rect = r;
    g_ui.last_item_hovered = hovered;
    g_ui.last_item_active = active;
    if (hovered && (g_ui.active_id == 0 || g_ui.active_id == id)) {
        g_ui.hot_id = id;
        g_ui.want_mouse = true;
    }
    if (active) g_ui.want_mouse = true;
}

static bool button_behavior(uint64_t id, EdRect r, bool *out_hov, bool *out_held) {
    bool hov = rect_hovered(r) && (g_ui.active_id == 0 || g_ui.active_id == id);
    bool pressed = false;
    if (hov && (g_ui.in.pressed & ED_MB_LEFT) && g_ui.active_id == 0) {
        g_ui.active_id = id;
        g_ui.drag_owner = (g_ui.layer == ED_LAYER_OVERLAY) ? ED_OWNER_MODAL : ED_OWNER_UI;
    }
    bool held = (g_ui.active_id == id);
    if (held && (g_ui.in.released & ED_MB_LEFT)) {
        if (hov) pressed = true;
        g_ui.active_id = 0;
        held = false;
    }
    if (out_hov) *out_hov = hov;
    if (out_held) *out_held = held;
    record_item(id, r, hov, held);
    return pressed;
}

/* -------------------------------------------------------------------------- */
/* 8. Frame Lifecycle, State & Firewall Queries                               */
/* -------------------------------------------------------------------------- */

static void draw_toasts_overlay(void);
static void draw_tooltip_overlay(void);

void ed_ui_begin(float w_pt, float h_pt, float dpr, float dt, const EdInput *in) {
    g_ui.w_pt = (isfinite(w_pt) && w_pt > 1.0f) ? w_pt : 1280.0f;
    g_ui.h_pt = (isfinite(h_pt) && h_pt > 1.0f) ? h_pt : 720.0f;
    g_ui.dpr  = (isfinite(dpr) && dpr >= 0.5f) ? clampf(dpr, 0.5f, 3.0f) : 1.0f;
    g_ui.inv_dpr = 1.0f / g_ui.dpr;
    g_ui.draw_w = (uint32_t)lrintf(g_ui.w_pt * g_ui.dpr);
    g_ui.draw_h = (uint32_t)lrintf(g_ui.h_pt * g_ui.dpr);
    g_ui.dt = (isfinite(dt) && dt >= 0.0f) ? clampf(dt, 0.0f, 0.1f) : (1.0f / 120.0f);
    g_ui.frame_idx++;

    if (!g_ui.atlas_ready) ed_ui_rebuild_atlas(g_ui.dpr);

    if (in) g_ui.in = *in;
    else memset(&g_ui.in, 0, sizeof(g_ui.in));

    if (g_ui.in.focus_lost) ed_ui_clear_active();

    g_ui.prev_popup_count = g_ui.cur_popup_count;
    if (g_ui.prev_popup_count > 0) {
        memcpy(g_ui.prev_popups, g_ui.cur_popups, sizeof(EdRect) * g_ui.prev_popup_count);
    }
    g_ui.cur_popup_count = 0;
    g_ui.prev_modal_open = g_ui.modal_open;
    g_ui.modal_open = false;

    g_ui.prev_hot_id = g_ui.hot_id;
    g_ui.hot_id = 0;
    g_ui.last_item_id = 0;
    g_ui.last_item_hovered = false;
    g_ui.last_item_active = false;
    g_ui.want_mouse = (g_ui.active_id != 0) || g_ui.prev_modal_open;
    g_ui.want_kbd = g_ui.prev_modal_open || (g_ui.open_dropdown_id != 0);
    g_ui.want_text = (g_ui.te.id != 0);
    g_ui.cursor_hint = ED_CURSOR_ARROW;
    g_ui.tip_requested = false;
    g_ui.tip_text[0] = '\0';

    if (g_ui.active_id != 0 && g_ui.in.buttons == 0 && g_ui.in.released == 0) {
        g_ui.active_id = 0;
        g_ui.drag_owner = ED_OWNER_NONE;
    }

    g_ui.prim_count = 0;
    for (uint32_t i = 0; i < ED_LAYER_COUNT; ++i) {
        g_ui.layer_head[i] = ED_PRIM_NONE;
        g_ui.layer_tail[i] = ED_PRIM_NONE;
        g_ui.layer_count[i] = 0;
    }
    memset(&g_ui.audit, 0, sizeof(g_ui.audit));
    g_ui.audit_rect_count = 0;

    g_ui.id_depth = 0;
    g_ui.clip_depth = 1;
    g_ui.clip_stack[0] = (EdRect){ 0.0f, 0.0f, g_ui.w_pt, g_ui.h_pt };
    g_ui.layer = ED_LAYER_BASE;

    memset(&g_ui.layout_stack[0], 0, sizeof(EdLayoutFrame));
    g_ui.layout_stack[0].kind = ED_LF_ROOT;
    g_ui.layout_stack[0].id = 1ULL;
    g_ui.layout_stack[0].outer = (EdRect){ 0.0f, 0.0f, g_ui.w_pt, g_ui.h_pt };
    g_ui.layout_stack[0].body  = (EdRect){ 0.0f, 0.0f, g_ui.w_pt, g_ui.h_pt };
    g_ui.layout_stack[0].content_x = 8.0f;
    g_ui.layout_stack[0].content_w = fmaxf(0.0f, g_ui.w_pt - 16.0f);
    g_ui.layout_stack[0].cursor_x = 8.0f;
    g_ui.layout_stack[0].cursor_y = 8.0f;
    g_ui.layout_stack[0].start_y  = 8.0f;
    g_ui.layout_stack[0].max_y    = 8.0f;
    g_ui.layout_stack[0].pad_x = 8.0f;
    g_ui.layout_stack[0].pad_y = 8.0f;
    g_ui.layout_stack[0].gap_y = 4.0f;
    g_ui.layout_depth = 1;

    g_ui.te.blink_t += g_ui.dt;
    g_ui.in_frame = true;
}

void ed_ui_end(bool *want_mouse, bool *want_kbd, bool *want_text, EdAudit *out_audit) {
    draw_toasts_overlay();
    draw_tooltip_overlay();

    if (g_ui.in.buttons == 0) g_ui.drag_owner = ED_OWNER_NONE;

    if (g_ui.modal_open) {
        g_ui.want_mouse = true;
        g_ui.want_kbd = true;
    }
    if (g_ui.te.id != 0) {
        g_ui.want_text = true;
        g_ui.want_kbd = true;
    }
    if (ed_ui_is_point_in_popup(g_ui.in.mx, g_ui.in.my)) {
        g_ui.want_mouse = true;
    }

    uint32_t dcs = 0;
    for (uint32_t i = 0; i < ED_LAYER_COUNT; ++i) {
        if (g_ui.layer_count[i] > 0) dcs++;
    }
    g_ui.audit.prim_count = g_ui.prim_count;
    g_ui.audit.draw_calls = dcs;

    if (want_mouse) *want_mouse = g_ui.want_mouse;
    if (want_kbd)   *want_kbd   = g_ui.want_kbd;
    if (want_text)  *want_text  = g_ui.want_text;
    if (out_audit)  *out_audit  = g_ui.audit;

    g_ui.in_frame = false;
}

const EdInput *ed_ui_get_input(void) { return &g_ui.in; }
EdVec2         ed_ui_get_size_pt(void) { return (EdVec2){ g_ui.w_pt, g_ui.h_pt }; }
float          ed_ui_get_dpr(void) { return g_ui.dpr; }
float          ed_ui_get_dt(void) { return g_ui.dt; }
bool           ed_ui_is_item_hovered(void) { return g_ui.last_item_hovered; }
bool           ed_ui_is_item_active(void) { return g_ui.last_item_active; }
bool           ed_ui_is_any_active(void) { return g_ui.active_id != 0; }
bool           ed_ui_is_text_active(void) { return g_ui.te.id != 0; }
void           ed_ui_set_cursor_hint(EdCursorHint hint) { g_ui.cursor_hint = hint; }
EdCursorHint   ed_ui_get_cursor_hint(void) { return g_ui.cursor_hint; }

void ed_ui_clear_active(void) {
    g_ui.active_id = 0;
    g_ui.drag_owner = ED_OWNER_NONE;
    g_ui.te.id = 0;
    g_ui.te.num_id = 0;
    g_ui.te.dragging = false;
    g_ui.open_dropdown_id = 0;
    g_ui.cp.id = 0;
    g_ui.cv.marquee_armed = false;
}

/* -------------------------------------------------------------------------- */
/* 9. ID Stack, Dock Solver, Panels, Rows, Tabs, Popups & Modals              */
/* -------------------------------------------------------------------------- */

void ed_ui_push_id_str(const char *s) {
    if (g_ui.id_depth < ED_ID_STACK_CAP) {
        g_ui.id_stack[g_ui.id_depth] = make_id_str(s);
        g_ui.id_depth++;
    }
}

void ed_ui_push_id_u64(uint64_t id) {
    if (g_ui.id_depth < ED_ID_STACK_CAP) {
        g_ui.id_stack[g_ui.id_depth] = make_id_u64(id);
        g_ui.id_depth++;
    }
}

void ed_ui_pop_id(void) {
    if (g_ui.id_depth > 0) g_ui.id_depth--;
}

static void dock_splitter(uint64_t id, EdRect hit, bool vertical, float *val,
                          float sign, float mn, float mx, float def_val) {
    bool hov = rect_hovered(hit) && (g_ui.active_id == 0 || g_ui.active_id == id);
    if (hov && (g_ui.in.pressed & ED_MB_LEFT) && g_ui.active_id == 0) {
        if (g_ui.in.clicks >= 2) {
            *val = def_val;
        } else {
            g_ui.active_id = id;
            g_ui.drag_owner = ED_OWNER_UI;
            g_ui.drag_start_val = *val;
            g_ui.drag_start_pt = (EdVec2){ g_ui.in.mx, g_ui.in.my };
        }
    }
    bool active = (g_ui.active_id == id);
    if (active) {
        float delta = vertical ? (g_ui.in.mx - g_ui.drag_start_pt.x)
                               : (g_ui.in.my - g_ui.drag_start_pt.y);
        *val = clampf(roundf(g_ui.drag_start_val + delta * sign), mn, mx);
        if (g_ui.in.released & ED_MB_LEFT) {
            g_ui.active_id = 0;
            active = false;
        }
    }
    if (hov || active) {
        g_ui.cursor_hint = vertical ? ED_CURSOR_RESIZE_EW : ED_CURSOR_RESIZE_NS;
        g_ui.want_mouse = true;
        EdUiLayer prev = g_ui.layer;
        g_ui.layer = ED_LAYER_CANVAS_FG;
        uint32_t col = active ? ED_COL_ACCENT : col_mul_alpha(ED_COL_ACCENT, 0.55f);
        EdRect bar = vertical
            ? (EdRect){ snap(hit.x + hit.w * 0.5f - 1.0f), hit.y, 2.0f, hit.h }
            : (EdRect){ hit.x, snap(hit.y + hit.h * 0.5f - 1.0f), hit.w, 2.0f };
        ed_ui_draw_rect(bar, 1.0f, col, 0u, 0.0f);
        g_ui.layer = prev;
    }
}

EdRect ed_ui_dock_layout(EdDockState *d,
                         EdRect *out_top, EdRect *out_status,
                         EdRect *out_l, EdRect *out_r, EdRect *out_b) {
    float w = g_ui.w_pt;
    float h = g_ui.h_pt;
    EdRect top = { 0.0f, 0.0f, w, ED_UI_TOPBAR_H };
    EdRect status = { 0.0f, fmaxf(ED_UI_TOPBAR_H, h - ED_UI_STATUSBAR_H), w, ED_UI_STATUSBAR_H };
    float mid_y = ED_UI_TOPBAR_H;
    float mid_h = fmaxf(0.0f, h - ED_UI_TOPBAR_H - ED_UI_STATUSBAR_H);

    EdRect rl = {0}, rr = {0}, rb = {0};
    EdRect vp = { 0.0f, mid_y, w, mid_h };

    if (d) {
        float def_l = clampf(roundf(w * 0.18f), ED_UI_LEFT_MIN_W, ED_UI_LEFT_MAX_W);
        float def_r = clampf(roundf(w * 0.22f), ED_UI_RIGHT_MIN_W, ED_UI_RIGHT_MAX_W);
        float def_b = clampf(roundf(h * 0.27f), ED_UI_BOTTOM_MIN_H, ED_UI_BOTTOM_MAX_H);
        if (d->left_w <= 0.0f)   d->left_w = def_l;
        if (d->right_w <= 0.0f)  d->right_w = def_r;
        if (d->bottom_h <= 0.0f) d->bottom_h = def_b;
        d->left_w   = clampf(d->left_w, ED_UI_LEFT_MIN_W, ED_UI_LEFT_MAX_W);
        d->right_w  = clampf(d->right_w, ED_UI_RIGHT_MIN_W, ED_UI_RIGHT_MAX_W);
        d->bottom_h = clampf(d->bottom_h, ED_UI_BOTTOM_MIN_H, ED_UI_BOTTOM_MAX_H);
        d->left_auto_rail = false;
        d->right_auto_rail = false;

        if (!d->collapsed_all) {
            float lw = d->left_open ? d->left_w : 0.0f;
            float rw = d->right_open ? d->right_w : 0.0f;

            if (w - lw - rw < ED_UI_MIN_VP_W && d->left_open) {
                lw = ED_UI_RAIL_W;
                d->left_auto_rail = true;
            }
            if (w - lw - rw < ED_UI_MIN_VP_W && d->right_open) {
                rw = ED_UI_RAIL_W;
                d->right_auto_rail = true;
            }

            float cw = fmaxf(0.0f, w - lw - rw);
            float bh = (d->has_bottom && d->bottom_open) ? d->bottom_h : 0.0f;
            if (bh > 0.0f && mid_h - bh < ED_UI_MIN_VP_H) {
                bh = fmaxf(0.0f, mid_h - ED_UI_MIN_VP_H);
            }

            if (d->left_open && !d->left_auto_rail) {
                float max_l = fminf(ED_UI_LEFT_MAX_W, fmaxf(ED_UI_LEFT_MIN_W, w - rw - ED_UI_MIN_VP_W));
                dock_splitter(make_id_str("##dock_split_l"),
                              (EdRect){ lw - 3.0f, mid_y, 6.0f, mid_h },
                              true, &d->left_w, +1.0f, ED_UI_LEFT_MIN_W, max_l, def_l);
                lw = d->left_w;
            }
            if (d->right_open && !d->right_auto_rail) {
                float max_r = fminf(ED_UI_RIGHT_MAX_W, fmaxf(ED_UI_RIGHT_MIN_W, w - lw - ED_UI_MIN_VP_W));
                dock_splitter(make_id_str("##dock_split_r"),
                              (EdRect){ w - rw - 3.0f, mid_y, 6.0f, mid_h },
                              true, &d->right_w, -1.0f, ED_UI_RIGHT_MIN_W, max_r, def_r);
                rw = d->right_w;
            }
            cw = fmaxf(0.0f, w - lw - rw);
            if (d->has_bottom && d->bottom_open && bh > 0.0f) {
                float max_b = fminf(ED_UI_BOTTOM_MAX_H, fmaxf(ED_UI_BOTTOM_MIN_H, mid_h - ED_UI_MIN_VP_H));
                if (max_b >= ED_UI_BOTTOM_MIN_H) {
                    dock_splitter(make_id_str("##dock_split_b"),
                                  (EdRect){ lw, mid_y + mid_h - bh - 3.0f, cw, 6.0f },
                                  false, &d->bottom_h, -1.0f, ED_UI_BOTTOM_MIN_H, max_b, def_b);
                    bh = fminf(d->bottom_h, fmaxf(0.0f, mid_h - ED_UI_MIN_VP_H));
                }
            }

            if (lw > 0.0f) rl = snap_rect((EdRect){ 0.0f, mid_y, lw, mid_h });
            if (rw > 0.0f) rr = snap_rect((EdRect){ w - rw, mid_y, rw, mid_h });
            if (bh > 0.0f) rb = snap_rect((EdRect){ lw, mid_y + mid_h - bh, cw, bh });
            vp = snap_rect((EdRect){ lw, mid_y, cw, fmaxf(0.0f, mid_h - bh) });
        }
    }

    if (out_top)    *out_top    = top;
    if (out_status) *out_status = status;
    if (out_l)      *out_l      = rl;
    if (out_r)      *out_r      = rr;
    if (out_b)      *out_b      = rb;
    return vp;
}

static void draw_scrollbar_v(uint64_t id, EdRect track, float view_h, float content_h, EdScrollSlot *sc) {
    if (content_h <= view_h + 0.5f || track.h <= 8.0f) return;
    float max_s = content_h - view_h;
    float frac  = clampf(view_h / content_h, 0.05f, 1.0f);
    float th    = fmaxf(20.0f, track.h * frac);
    float ty    = track.y + (track.h - th) * clampf(sc->y / max_s, 0.0f, 1.0f);
    EdRect thumb = { track.x, ty, track.w, th };
    EdRect hit   = { track.x - 3.0f, track.y, track.w + 4.0f, track.h };

    bool hov = rect_hovered(hit) && (g_ui.active_id == 0 || g_ui.active_id == id);
    if (hov && (g_ui.in.pressed & ED_MB_LEFT) && g_ui.active_id == 0) {
        g_ui.active_id = id;
        g_ui.drag_owner = (g_ui.layer == ED_LAYER_OVERLAY) ? ED_OWNER_MODAL : ED_OWNER_UI;
        sc->drag_off = (g_ui.in.my >= ty && g_ui.in.my <= ty + th) ? (g_ui.in.my - ty) : (th * 0.5f);
    }
    bool active = (g_ui.active_id == id);
    if (active) {
        float t = (g_ui.in.my - sc->drag_off - track.y) / fmaxf(track.h - th, 1.0f);
        sc->target_y = clampf(t, 0.0f, 1.0f) * max_s;
        sc->y = sc->target_y;
        g_ui.want_mouse = true;
        if (g_ui.in.released & ED_MB_LEFT) {
            g_ui.active_id = 0;
            active = false;
        }
    }
    ed_ui_draw_rect(track, track.w * 0.5f, ED_COL_SCROLL_TRACK, 0u, 0.0f);
    uint32_t tc = active ? ED_COL_ACCENT : (hov ? ED_COL_SCROLL_HOV : ED_COL_SCROLL_THUMB);
    ed_ui_draw_rect(thumb, thumb.w * 0.5f, tc, 0u, 0.0f);
}

static void apply_wheel_scroll(EdRect area, float view_h, float content_h, EdScrollSlot *sc) {
    float max_s = fmaxf(0.0f, content_h - view_h);
    if (max_s <= 0.0f) {
        sc->y = 0.0f;
        sc->target_y = 0.0f;
        return;
    }
    if (rect_hovered(area) && fabsf(g_ui.in.scroll_y) > 0.001f && g_ui.active_id == 0) {
        float step = g_ui.in.precise_scroll ? 1.0f : 28.0f;
        sc->target_y = clampf(sc->target_y - g_ui.in.scroll_y * step, 0.0f, max_s);
        if (g_ui.in.precise_scroll) sc->y = sc->target_y;
        g_ui.want_mouse = true;
    }
    sc->target_y = clampf(sc->target_y, 0.0f, max_s);
    float a = 1.0f - expf(-28.0f * g_ui.dt);
    sc->y = lerpf(sc->y, sc->target_y, clampf(a, 0.0f, 1.0f));
    if (fabsf(sc->y - sc->target_y) < 0.25f) sc->y = sc->target_y;
}

bool ed_ui_panel_begin(const char *title, EdRect r, bool scrollable) {
    r = snap_rect(r);
    if (r.w <= 1.0f || r.h <= 1.0f || g_ui.layout_depth >= ED_LAYOUT_STACK_CAP) return false;

    uint64_t id = make_id_str(title ? title : "##panel");
    if (g_ui.layer == ED_LAYER_BASE && g_ui.layout_depth == 1) {
        audit_register_rect(r, true);
    }
    if (rect_hovered(r)) g_ui.want_mouse = true;

    draw_rect_ex(r, 0.0f, 0.0f, 0.0f, 0.0f,
                 ED_COL_DOCK_BG, ED_COL_BORDER, hairline(), ED_PF_INNER_RIM, 0);

    size_t tlen = label_vis_len(title);
    float hdr_h = (tlen > 0 && r.h > 40.0f) ? 28.0f : 0.0f;
    if (hdr_h > 0.0f) {
        EdRect hr = { r.x, r.y, r.w, hdr_h };
        ed_ui_draw_rect(hr, 0.0f, ED_COL_PANEL_HDR, 0u, 0.0f);
        ed_ui_draw_line((EdVec2){ r.x, snap(r.y + hdr_h) },
                        (EdVec2){ r.x + r.w, snap(r.y + hdr_h) },
                        hairline(), ED_COL_BORDER_SUBTLE, false);
        draw_text_in_rect((EdRect){ r.x + 10.0f, r.y, fmaxf(0.0f, r.w - 20.0f), hdr_h },
                          title, tlen, ED_FONT_UI_SEMI, ED_COL_TEXT_PRIMARY, -1, true, true);
    }

    EdRect body = { r.x + 1.0f, r.y + hdr_h + 1.0f,
                    fmaxf(0.0f, r.w - 2.0f), fmaxf(0.0f, r.h - hdr_h - 2.0f) };
    float sy = 0.0f;
    bool has_sb = false;
    if (scrollable) {
        EdScrollSlot *sc = scroll_slot(id);
        apply_wheel_scroll(body, body.h, sc->content_h, sc);
        sy = sc->y;
        has_sb = (sc->content_h > body.h + 0.5f);
    }

    EdLayoutFrame *lf = &g_ui.layout_stack[g_ui.layout_depth++];
    memset(lf, 0, sizeof(*lf));
    lf->kind = ED_LF_PANEL;
    lf->id = id;
    lf->outer = r;
    lf->body = body;
    lf->pad_x = (r.w <= 36.0f) ? 3.0f : 8.0f;
    lf->pad_y = (r.h <= 36.0f) ? 4.0f : 6.0f;
    lf->gap_y = 4.0f;
    lf->content_x = body.x + lf->pad_x;
    lf->content_w = fmaxf(0.0f, body.w - lf->pad_x * 2.0f - (has_sb ? 6.0f : 0.0f));
    lf->cursor_x = lf->content_x;
    lf->start_y  = body.y + lf->pad_y - sy;
    lf->cursor_y = lf->start_y;
    lf->max_y    = lf->start_y;
    lf->scroll_y = sy;
    lf->scrollable = scrollable;
    lf->has_scrollbar = has_sb;
    lf->prev_layer = g_ui.layer;
    lf->saved_clip_depth = g_ui.clip_depth;
    lf->saved_id_depth = g_ui.id_depth;

    ed_ui_push_id_u64(id);
    ed_ui_push_clip(body);
    return true;
}

void ed_ui_panel_end(void) {
    if (g_ui.layout_depth <= 1) return;
    EdLayoutFrame *lf = cur_lf();
    if (lf->kind != ED_LF_PANEL) return;
    if (lf->in_row) ed_ui_row_end();

    g_ui.clip_depth = lf->saved_clip_depth;
    if (lf->scrollable) {
        EdScrollSlot *sc = scroll_slot(lf->id);
        sc->content_h = fmaxf(0.0f, (lf->max_y - lf->start_y) + lf->pad_y * 2.0f);
        if (sc->content_h > lf->body.h + 0.5f) {
            EdRect track = { lf->body.x + lf->body.w - 6.0f, lf->body.y + 3.0f,
                             4.0f, fmaxf(0.0f, lf->body.h - 6.0f) };
            draw_scrollbar_v(make_sub_id(lf->id, 0x5CB1u), track, lf->body.h, sc->content_h, sc);
        }
    }
    g_ui.id_depth = lf->saved_id_depth;
    g_ui.layer = lf->prev_layer;
    g_ui.layout_depth--;
}

EdRect ed_ui_next_rect(float h_pt) {
    EdLayoutFrame *lf = cur_lf();
    float h = h_pt > 0.0f ? h_pt : ED_UI_ROW_H;
    if (lf->in_row && lf->row_cols > 0) {
        if (lf->row_idx >= lf->row_cols) {
            lf->row_y += lf->row_max_h + lf->gap_y;
            lf->row_max_h = 0.0f;
            lf->row_idx = 0;
        }
        int ci = lf->row_idx++;
        EdRect r = { lf->row_x[ci], lf->row_y, lf->row_w[ci], h };
        if (h > lf->row_max_h) lf->row_max_h = h;
        if (r.y + r.h > lf->max_y) lf->max_y = r.y + r.h;
        return snap_rect(r);
    }
    EdRect r = { lf->cursor_x, lf->cursor_y,
                 fmaxf(0.0f, lf->content_w - (lf->cursor_x - lf->content_x)), h };
    lf->cursor_x = lf->content_x;
    lf->cursor_y += h + lf->gap_y;
    if (r.y + r.h > lf->max_y) lf->max_y = r.y + r.h;
    return snap_rect(r);
}

EdRect ed_ui_avail_rect(void) {
    EdLayoutFrame *lf = cur_lf();
    float y = lf->in_row ? lf->row_y : lf->cursor_y;
    float rem_h = fmaxf(0.0f, (lf->body.y + lf->body.h - lf->pad_y) - y);
    return (EdRect){ lf->content_x, y, lf->content_w, rem_h };
}

void ed_ui_set_cursor(float x_pt, float y_pt) {
    EdLayoutFrame *lf = cur_lf();
    lf->cursor_x = x_pt;
    lf->cursor_y = y_pt;
}

void ed_ui_spacing(float h_pt) {
    EdLayoutFrame *lf = cur_lf();
    if (lf->in_row) return;
    lf->cursor_y += h_pt;
    if (lf->cursor_y > lf->max_y) lf->max_y = lf->cursor_y;
}

void ed_ui_separator(void) {
    EdRect r = ed_ui_next_rect(7.0f);
    float y = snap(r.y + r.h * 0.5f);
    ed_ui_draw_line((EdVec2){ r.x, y }, (EdVec2){ r.x + r.w, y },
                    hairline(), ED_COL_BORDER_SUBTLE, false);
}

void ed_ui_row_begin(int cols, const float *weights) {
    EdLayoutFrame *lf = cur_lf();
    if (lf->in_row) ed_ui_row_end();
    int n = clampi(cols, 1, ED_ROW_MAX_COLS);
    float gap = 4.0f;
    float total_w = fmaxf(0.0f, lf->content_w - gap * (float)(n - 1));
    float sum = 0.0f;
    for (int i = 0; i < n; ++i) {
        sum += (weights && weights[i] > 0.0f) ? weights[i] : 1.0f;
    }
    if (sum <= 0.0f) sum = (float)n;
    float x = lf->content_x;
    for (int i = 0; i < n; ++i) {
        float w = (weights && weights[i] > 0.0f) ? weights[i] : 1.0f;
        float cw = (i == n - 1) ? fmaxf(0.0f, (lf->content_x + lf->content_w) - x)
                                : roundf(total_w * (w / sum));
        lf->row_x[i] = x;
        lf->row_w[i] = cw;
        x += cw + gap;
    }
    lf->in_row = true;
    lf->row_cols = n;
    lf->row_idx = 0;
    lf->row_y = lf->cursor_y;
    lf->row_max_h = 0.0f;
    lf->row_gap = gap;
}

void ed_ui_row_end(void) {
    EdLayoutFrame *lf = cur_lf();
    if (!lf->in_row) return;
    lf->in_row = false;
    lf->cursor_x = lf->content_x;
    lf->cursor_y = lf->row_y + (lf->row_max_h > 0.0f ? (lf->row_max_h + lf->gap_y) : 0.0f);
    if (lf->cursor_y > lf->max_y) lf->max_y = lf->cursor_y;
}

bool ed_ui_section(const char *label, bool default_open) {
    uint64_t id = make_id_str(label);
    uint8_t *open = bool_slot(id, default_open);
    EdRect r = ed_ui_next_rect(24.0f);
    audit_register_rect(r, false);

    bool hov = false, held = false;
    if (button_behavior(id, r, &hov, &held)) {
        *open = (*open) ? 0u : 1u;
    }
    float ht = anim_step(id, hov ? 1.0f : 0.0f);
    if (ht > 0.01f) {
        ed_ui_draw_rect(r, ED_UI_RAD_CTRL, col_mul_alpha(ED_COL_HOVER, ht * 0.85f), 0u, 0.0f);
    }
    ed_ui_draw_line((EdVec2){ r.x, r.y }, (EdVec2){ r.x + r.w, r.y },
                    hairline(), ED_COL_BORDER_SUBTLE, false);

    const char *chev = (*open) ? "\xE2\x96\xBE" : "\xE2\x96\xB8"; /* ▾ / ▸ */
    draw_text_in_rect((EdRect){ r.x + 2.0f, r.y, 12.0f, r.h }, chev, 3,
                      ED_FONT_UI_SM, hov ? ED_COL_TEXT_PRIMARY : ED_COL_TEXT_MUTED, 0, false, false);

    size_t vlen = label_vis_len(label);
    draw_text_in_rect((EdRect){ r.x + 15.0f, r.y, fmaxf(0.0f, r.w - 19.0f), r.h },
                      label, vlen, ED_FONT_UI_SEMI,
                      hov ? ED_COL_TEXT_PRIMARY : ED_COL_TEXT_SECONDARY, -1, true, true);
    if (hov) g_ui.cursor_hint = ED_CURSOR_HAND;
    return (*open) != 0u;
}

int ed_ui_tabs(const char *id, const char *const *labels, int count, int active) {
    if (!labels || count <= 0) return active;
    uint64_t base = make_id_str(id ? id : "##tabs");
    EdRect r = ed_ui_next_rect(26.0f);
    audit_register_rect(r, false);

    ed_ui_draw_rect(r, ED_UI_RAD_CTRL + 1.0f, ED_COL_INPUT_WELL, ED_COL_BORDER_SUBTLE, hairline());
    float pad = 2.0f;
    float inner_w = fmaxf(0.0f, r.w - pad * 2.0f);
    float tw = inner_w / (float)count;
    int sel = clampi(active, 0, count - 1);

    float pill_x = anim_step(make_sub_id(base, 0xA1u), r.x + pad + (float)sel * tw);
    EdRect pill = { pill_x, r.y + pad, tw, fmaxf(0.0f, r.h - pad * 2.0f) };
    draw_rect_ex(pill, ED_UI_RAD_CTRL, ED_UI_RAD_CTRL, ED_UI_RAD_CTRL, ED_UI_RAD_CTRL,
                 ED_COL_RAISED, ED_COL_BORDER, hairline(), ED_PF_INNER_RIM, 0);

    for (int i = 0; i < count; ++i) {
        EdRect tr = { r.x + pad + (float)i * tw, r.y + pad, tw, r.h - pad * 2.0f };
        uint64_t tid = make_sub_id(base, (uint32_t)(i + 1));
        bool hov = false, held = false;
        if (button_behavior(tid, tr, &hov, &held)) sel = i;
        bool is_sel = (i == sel);
        uint32_t fg = is_sel ? ED_COL_TEXT_PRIMARY : (hov ? ED_COL_TEXT_SECONDARY : ED_COL_TEXT_MUTED);
        size_t vlen = label_vis_len(labels[i]);
        draw_text_in_rect((EdRect){ tr.x + 3.0f, tr.y, fmaxf(0.0f, tr.w - 6.0f), tr.h },
                          labels[i], vlen, is_sel ? ED_FONT_UI_SEMI : ED_FONT_UI_SM,
                          fg, 0, true, true);
        if (hov) g_ui.cursor_hint = ED_CURSOR_HAND;
    }
    return sel;
}

bool ed_ui_popup_begin(const char *id, EdRect r) {
    if (g_ui.layout_depth >= ED_LAYOUT_STACK_CAP) return false;
    if (r.w > g_ui.w_pt - 8.0f) r.w = fmaxf(40.0f, g_ui.w_pt - 8.0f);
    if (r.h > g_ui.h_pt - 8.0f) r.h = fmaxf(24.0f, g_ui.h_pt - 8.0f);
    if (r.x + r.w > g_ui.w_pt - 4.0f) r.x = g_ui.w_pt - 4.0f - r.w;
    if (r.y + r.h > g_ui.h_pt - 4.0f) r.y = g_ui.h_pt - 4.0f - r.h;
    if (r.x < 4.0f) r.x = 4.0f;
    if (r.y < 4.0f) r.y = 4.0f;
    r = snap_rect(r);

    if (g_ui.cur_popup_count < ED_UI_MAX_POPUP_RECTS) {
        g_ui.cur_popups[g_ui.cur_popup_count++] = r;
    }

    uint64_t pid = make_id_str(id ? id : "##popup");
    EdLayoutFrame *lf = &g_ui.layout_stack[g_ui.layout_depth++];
    memset(lf, 0, sizeof(*lf));
    lf->kind = ED_LF_POPUP;
    lf->id = pid;
    lf->outer = r;
    lf->body = (EdRect){ r.x + 1.0f, r.y + 1.0f, fmaxf(0.0f, r.w - 2.0f), fmaxf(0.0f, r.h - 2.0f) };
    lf->pad_x = 6.0f;
    lf->pad_y = 6.0f;
    lf->gap_y = 4.0f;
    lf->content_x = lf->body.x + lf->pad_x;
    lf->content_w = fmaxf(0.0f, lf->body.w - lf->pad_x * 2.0f);
    lf->cursor_x = lf->content_x;
    lf->start_y  = lf->body.y + lf->pad_y;
    lf->cursor_y = lf->start_y;
    lf->max_y    = lf->start_y;
    lf->prev_layer = g_ui.layer;
    lf->saved_clip_depth = g_ui.clip_depth;
    lf->saved_id_depth = g_ui.id_depth;

    g_ui.layer = ED_LAYER_POPUP;
    push_clip_raw((EdRect){ 0.0f, 0.0f, g_ui.w_pt, g_ui.h_pt });
    ed_ui_draw_shadow(r, ED_UI_RAD_CARD, 14.0f, 0.0f, 6.0f, ED_COL_SHADOW);
    draw_rect_ex(r, ED_UI_RAD_CARD, ED_UI_RAD_CARD, ED_UI_RAD_CARD, ED_UI_RAD_CARD,
                 ED_COL_SURFACE, ED_COL_BORDER_STRONG, hairline(), ED_PF_INNER_RIM, 0);
    push_clip_raw(lf->body);
    ed_ui_push_id_u64(pid);
    if (ed_ui_rect_contains(r, g_ui.in.mx, g_ui.in.my)) g_ui.want_mouse = true;
    return true;
}

void ed_ui_popup_end(void) {
    if (g_ui.layout_depth <= 1) return;
    EdLayoutFrame *lf = cur_lf();
    if (lf->kind != ED_LF_POPUP) return;
    if (lf->in_row) ed_ui_row_end();
    g_ui.clip_depth = lf->saved_clip_depth;
    g_ui.id_depth = lf->saved_id_depth;
    g_ui.layer = lf->prev_layer;
    g_ui.layout_depth--;
}

bool ed_ui_modal_begin(const char *id, const char *title, float w_pt, float h_pt, bool *open) {
    if (open && !(*open)) return false;
    if (g_ui.layout_depth >= ED_LAYOUT_STACK_CAP) return false;

    g_ui.modal_open = true;
    g_ui.want_mouse = true;
    g_ui.want_kbd = true;

    float mw = fminf(w_pt, fmaxf(200.0f, g_ui.w_pt - 32.0f));
    float mh = fminf(h_pt, fmaxf(120.0f, g_ui.h_pt - 32.0f));
    EdRect r = snap_rect((EdRect){ (g_ui.w_pt - mw) * 0.5f, (g_ui.h_pt - mh) * 0.5f, mw, mh });

    if (g_ui.cur_popup_count < ED_UI_MAX_POPUP_RECTS) {
        g_ui.cur_popups[g_ui.cur_popup_count++] = r;
    }

    uint64_t mid = make_id_str(id ? id : "##modal");
    EdLayoutFrame *lf = &g_ui.layout_stack[g_ui.layout_depth++];
    memset(lf, 0, sizeof(*lf));
    lf->kind = ED_LF_MODAL;
    lf->id = mid;
    lf->outer = r;
    lf->prev_layer = g_ui.layer;
    lf->saved_clip_depth = g_ui.clip_depth;
    lf->saved_id_depth = g_ui.id_depth;

    g_ui.layer = ED_LAYER_OVERLAY;
    push_clip_raw((EdRect){ 0.0f, 0.0f, g_ui.w_pt, g_ui.h_pt });

    ed_ui_draw_rect((EdRect){ 0.0f, 0.0f, g_ui.w_pt, g_ui.h_pt }, 0.0f, ED_COL_SCRIM, 0u, 0.0f);
    ed_ui_draw_shadow(r, ED_UI_RAD_MODAL, 24.0f, 0.0f, 12.0f, ED_COL_SHADOW);
    draw_rect_ex(r, ED_UI_RAD_MODAL, ED_UI_RAD_MODAL, ED_UI_RAD_MODAL, ED_UI_RAD_MODAL,
                 ED_COL_SURFACE, ED_COL_BORDER_STRONG, hairline(), ED_PF_INNER_RIM, 0);

    float hdr_h = 38.0f;
    if (title && title[0]) {
        draw_text_in_rect((EdRect){ r.x + 16.0f, r.y, r.w - 52.0f, hdr_h },
                          title, label_vis_len(title), ED_FONT_UI_SEMI,
                          ED_COL_TEXT_PRIMARY, -1, true, true);
    }
    ed_ui_draw_line((EdVec2){ r.x, snap(r.y + hdr_h) },
                    (EdVec2){ r.x + r.w, snap(r.y + hdr_h) },
                    hairline(), ED_COL_BORDER_SUBTLE, false);

    if (open) {
        EdRect cr = { r.x + r.w - 30.0f, r.y + 8.0f, 22.0f, 22.0f };
        bool hov = false, held = false;
        if (button_behavior(make_sub_id(mid, 0xC105u), cr, &hov, &held)) *open = false;
        if (hov) ed_ui_draw_rect(cr, ED_UI_RAD_CTRL, ED_COL_HOVER, 0u, 0.0f);
        draw_text_in_rect(cr, "\xE2\x9C\x95", 3, ED_FONT_UI_SM,
                          hov ? ED_COL_TEXT_PRIMARY : ED_COL_TEXT_MUTED, 0, false, false);

        if ((g_ui.in.pressed & ED_MB_LEFT) && !ed_ui_rect_contains(r, g_ui.in.mx, g_ui.in.my) &&
            g_ui.active_id == 0) {
            *open = false;
        }
        if (ed_ui_key_pressed(&g_ui.in, ED_KEY_ESC) && g_ui.te.num_id == 0) {
            *open = false;
        }
    }

    lf->body = (EdRect){ r.x + 1.0f, r.y + hdr_h + 1.0f,
                         fmaxf(0.0f, r.w - 2.0f), fmaxf(0.0f, r.h - hdr_h - 2.0f) };
    lf->pad_x = 14.0f;
    lf->pad_y = 10.0f;
    lf->gap_y = 6.0f;
    lf->content_x = lf->body.x + lf->pad_x;
    lf->content_w = fmaxf(0.0f, lf->body.w - lf->pad_x * 2.0f);
    lf->cursor_x = lf->content_x;
    lf->start_y  = lf->body.y + lf->pad_y;
    lf->cursor_y = lf->start_y;
    lf->max_y    = lf->start_y;

    push_clip_raw(lf->body);
    ed_ui_push_id_u64(mid);
    return true;
}

void ed_ui_modal_end(void) {
    if (g_ui.layout_depth <= 1) return;
    EdLayoutFrame *lf = cur_lf();
    if (lf->kind != ED_LF_MODAL) return;
    if (lf->in_row) ed_ui_row_end();
    g_ui.clip_depth = lf->saved_clip_depth;
    g_ui.id_depth = lf->saved_id_depth;
    g_ui.layer = lf->prev_layer;
    g_ui.layout_depth--;
}

/* -------------------------------------------------------------------------- */
/* 10. Text, Badges, Keycaps, Progress, Buttons, Chips, Checkbox & Toggle     */
/* -------------------------------------------------------------------------- */

void ed_ui_label(const char *text, EdFontId font, uint32_t col) {
    if (!text) return;
    if ((uint32_t)font >= ED_FONT_COUNT) font = ED_FONT_UI;
    float lh = g_ui.fonts[font].line_h_pt > 0.0f ? g_ui.fonts[font].line_h_pt : 16.0f;
    EdRect r = ed_ui_next_rect(fmaxf(18.0f, lh + 2.0f));
    draw_text_in_rect(r, text, strlen(text), font, col, -1, true, true);
}

void ed_ui_label_at(EdRect r, const char *text, EdFontId font, uint32_t col, int align) {
    if (!text) return;
    draw_text_in_rect(r, text, strlen(text), font, col, align, true, true);
}

void ed_ui_label_fmt(EdFontId font, uint32_t col, const char *fmt, ...) {
    if (!fmt) return;
    char buf[512];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    ed_ui_label(buf, font, col);
}

static float draw_badge_at(float x, float cy, const char *text, uint32_t bg, uint32_t fg, bool right_align) {
    if (!text || !text[0]) return 0.0f;
    size_t len = strlen(text);
    float tw = measure_text_n(text, len, ED_FONT_UI_SM);
    float bw = ceilf(tw + 10.0f);
    float bh = 16.0f;
    float bx = right_align ? (x - bw) : x;
    EdRect r = snap_rect((EdRect){ bx, cy - bh * 0.5f, bw, bh });
    ed_ui_draw_rect(r, 8.0f, bg, col_mul_alpha(fg, 0.22f), hairline());
    draw_text_in_rect((EdRect){ r.x + 5.0f, r.y, r.w - 10.0f, r.h },
                      text, len, ED_FONT_UI_SM, fg, 0, false, false);
    return bw;
}

void ed_ui_badge(const char *text, uint32_t bg_col, uint32_t fg_col) {
    if (!text || !text[0]) return;
    EdRect r = ed_ui_next_rect(18.0f);
    float tw = ed_ui_measure_text(text, ED_FONT_UI_SM);
    float bw = fminf(r.w, ceilf(tw + 10.0f));
    EdRect br = snap_rect((EdRect){ r.x, r.y + 1.0f, bw, 16.0f });
    ed_ui_draw_rect(br, 8.0f, bg_col, col_mul_alpha(fg_col, 0.22f), hairline());
    draw_text_in_rect((EdRect){ br.x + 4.0f, br.y, fmaxf(0.0f, br.w - 8.0f), br.h },
                      text, strlen(text), ED_FONT_UI_SM, fg_col, 0, true, false);
}

static float draw_keycap_at(float x, float cy, const char *text, bool right_align) {
    if (!text || !text[0]) return 0.0f;
    size_t len = strlen(text);
    float tw = measure_text_n(text, len, ED_FONT_UI_SM);
    float kw = fmaxf(18.0f, ceilf(tw + 10.0f));
    float kh = 18.0f;
    float kx = right_align ? (x - kw) : x;
    EdRect r = snap_rect((EdRect){ kx, cy - kh * 0.5f, kw, kh });
    draw_rect_ex(r, 3.5f, 3.5f, 3.5f, 3.5f,
                 ED_COL_KEYCAP_BG, ED_COL_KEYCAP_BDR, hairline(), ED_PF_INNER_RIM, 0);
    draw_text_in_rect((EdRect){ r.x + 3.0f, r.y, r.w - 6.0f, r.h },
                      text, len, ED_FONT_UI_SM, ED_COL_TEXT_SECONDARY, 0, false, false);
    return kw;
}

void ed_ui_keycap(const char *text) {
    if (!text || !text[0]) return;
    EdRect r = ed_ui_next_rect(20.0f);
    draw_keycap_at(r.x, r.y + r.h * 0.5f, text, false);
}

void ed_ui_progress_bar(const char *label, float frac01, uint32_t fill_col) {
    float f = isfinite(frac01) ? clampf(frac01, 0.0f, 1.0f) : 0.0f;
    EdRect r = ed_ui_next_rect(ED_UI_ROW_H - 2.0f);
    ed_ui_draw_rect(r, ED_UI_RAD_CTRL, ED_COL_INPUT_WELL, ED_COL_BORDER_SUBTLE, hairline());
    if (f > 0.001f) {
        float fw = fmaxf(4.0f, (r.w - 2.0f) * f);
        uint32_t fc = fill_col ? fill_col : ED_COL_ACCENT;
        draw_rect_ex((EdRect){ r.x + 1.0f, r.y + 1.0f, fw, fmaxf(0.0f, r.h - 2.0f) },
                     ED_UI_RAD_CTRL - 1.0f, ED_UI_RAD_CTRL - 1.0f,
                     ED_UI_RAD_CTRL - 1.0f, ED_UI_RAD_CTRL - 1.0f,
                     fc, col_mul_alpha(fc, 0.72f), 0.0f, ED_PF_GRAD_V | ED_PF_INNER_RIM, 0);
    }
    char pct[16];
    snprintf(pct, sizeof(pct), "%.0f%%", f * 100.0f);
    size_t vlen = label_vis_len(label);
    if (vlen > 0) {
        draw_text_in_rect((EdRect){ r.x + 6.0f, r.y, fmaxf(0.0f, r.w - 46.0f), r.h },
                          label, vlen, ED_FONT_UI_SM, ED_COL_TEXT_PRIMARY, -1, true, true);
    }
    draw_text_in_rect((EdRect){ r.x + r.w - 40.0f, r.y, 34.0f, r.h },
                      pct, strlen(pct), ED_FONT_MONO, ED_COL_TEXT_PRIMARY, 1, false, false);
}

bool ed_ui_button_at(EdRect r, const char *label, EdBtnStyle style) {
    r = snap_rect(r);
    uint64_t id = make_id_str(label ? label : "##btn");
    audit_register_rect(r, false);

    bool hov = false, held = false;
    bool clicked = button_behavior(id, r, &hov, &held);
    float ht = anim_step(id, hov ? 1.0f : 0.0f);

    uint32_t bg = ED_COL_RAISED, bg_h = ED_COL_HOVER, bg_p = ED_COL_ACTIVE;
    uint32_t bdr = ED_COL_BORDER, fg = ED_COL_TEXT_PRIMARY;
    uint16_t flags = ED_PF_INNER_RIM;

    switch (style) {
        case ED_BTN_PRIMARY:
            bg = ED_COL_ACCENT; bg_h = ED_COL_ACCENT_HOVER; bg_p = ED_COL_ACCENT_PRESS;
            bdr = 0x33FFFFFFu; fg = 0xFF0B0E14u;
            break;
        case ED_BTN_GHOST:
            bg = 0x00000000u; bg_h = ED_COL_HOVER; bg_p = ED_COL_ACTIVE;
            bdr = 0x00000000u; fg = hov ? ED_COL_TEXT_PRIMARY : ED_COL_TEXT_SECONDARY;
            flags = ED_PF_NONE;
            break;
        case ED_BTN_DANGER:
            bg = ED_COL_DANGER_BG; bg_h = ED_COL_DANGER_HOV; bg_p = 0x66F87171u;
            bdr = 0x55F87171u; fg = ED_COL_ERR;
            flags = ED_PF_NONE;
            break;
        case ED_BTN_DEFAULT:
        default:
            break;
    }

    uint32_t fill = held ? bg_p : col_lerp(bg, bg_h, ht);
    uint32_t bc   = (style == ED_BTN_DEFAULT && hov) ? ED_COL_BORDER_STRONG : bdr;
    draw_rect_ex(r, ED_UI_RAD_CTRL, ED_UI_RAD_CTRL, ED_UI_RAD_CTRL, ED_UI_RAD_CTRL,
                 fill, bc, (bc >> 24) ? hairline() : 0.0f, flags, 0);

    size_t vlen = label_vis_len(label);
    if (vlen > 0) {
        draw_text_in_rect((EdRect){ r.x + 6.0f, r.y, fmaxf(0.0f, r.w - 12.0f), r.h },
                          label, vlen, (style == ED_BTN_PRIMARY) ? ED_FONT_UI_SEMI : ED_FONT_UI,
                          fg, 0, true, true);
    }
    if (hov) g_ui.cursor_hint = ED_CURSOR_HAND;
    return clicked;
}

bool ed_ui_button(const char *label, EdBtnStyle style) {
    return ed_ui_button_at(ed_ui_next_rect(ED_UI_ROW_H), label, style);
}

bool ed_ui_icon_button(const char *id, const char *glyph, bool active, const char *tip) {
    EdRect r = ed_ui_next_rect(ED_UI_ROW_H);
    uint64_t uid = make_id_str(id ? id : (glyph ? glyph : "##ibtn"));
    audit_register_rect(r, false);

    bool hov = false, held = false;
    bool clicked = button_behavior(uid, r, &hov, &held);
    float ht = anim_step(uid, hov ? 1.0f : 0.0f);

    uint32_t bg = active ? ED_COL_ACCENT_DIM
                         : (held ? ED_COL_ACTIVE : col_lerp(0x00000000u, ED_COL_HOVER, ht));
    uint32_t bdr = active ? col_mul_alpha(ED_COL_ACCENT, 0.55f)
                          : (hov ? ED_COL_BORDER : 0x00000000u);
    uint32_t fg = active ? ED_COL_ACCENT_HOVER
                         : (hov ? ED_COL_TEXT_PRIMARY : ED_COL_TEXT_SECONDARY);
    ed_ui_draw_rect(r, ED_UI_RAD_CTRL, bg, bdr, (bdr >> 24) ? hairline() : 0.0f);
    if (glyph && glyph[0]) {
        draw_text_in_rect(r, glyph, strlen(glyph), ED_FONT_UI, fg, 0, false, false);
    }
    if (hov) {
        g_ui.cursor_hint = ED_CURSOR_HAND;
        if (tip && tip[0]) ed_ui_tooltip(tip);
    }
    return clicked;
}

bool ed_ui_chip(const char *label, bool selected) {
    EdRect r = ed_ui_next_rect(20.0f);
    uint64_t id = make_id_str(label ? label : "##chip");
    audit_register_rect(r, false);

    bool hov = false, held = false;
    bool clicked = button_behavior(id, r, &hov, &held);
    float ht = anim_step(id, hov ? 1.0f : 0.0f);

    uint32_t bg = selected ? ED_COL_ACCENT_DIM : col_lerp(ED_COL_SURFACE, ED_COL_HOVER, ht);
    uint32_t bdr = selected ? col_mul_alpha(ED_COL_ACCENT, 0.7f)
                            : (hov ? ED_COL_BORDER_STRONG : ED_COL_BORDER);
    uint32_t fg = selected ? ED_COL_ACCENT_HOVER
                           : (hov ? ED_COL_TEXT_PRIMARY : ED_COL_TEXT_SECONDARY);
    ed_ui_draw_rect(r, r.h * 0.5f, bg, bdr, hairline());
    size_t vlen = label_vis_len(label);
    if (vlen > 0) {
        draw_text_in_rect((EdRect){ r.x + 6.0f, r.y, fmaxf(0.0f, r.w - 12.0f), r.h },
                          label, vlen, ED_FONT_UI_SM, fg, 0, true, true);
    }
    if (hov) g_ui.cursor_hint = ED_CURSOR_HAND;
    return clicked;
}

bool ed_ui_checkbox(const char *label, bool *v) {
    if (!v) return false;
    EdRect r = ed_ui_next_rect(ED_UI_ROW_H);
    uint64_t id = make_id_str(label ? label : "##chk");
    audit_register_rect(r, false);

    bool hov = false, held = false;
    bool changed = false;
    if (button_behavior(id, r, &hov, &held)) {
        *v = !(*v);
        changed = true;
    }
    float on = anim_step(id, *v ? 1.0f : 0.0f);
    float sz = 14.0f;
    EdRect box = snap_rect((EdRect){ r.x, r.y + (r.h - sz) * 0.5f, sz, sz });
    uint32_t bg = col_lerp(hov ? ED_COL_HOVER : ED_COL_INPUT_WELL, ED_COL_ACCENT, on);
    uint32_t bdr = col_lerp(hov ? ED_COL_BORDER_STRONG : ED_COL_BORDER, ED_COL_ACCENT_HOVER, on);
    ed_ui_draw_rect(box, 3.0f, bg, bdr, hairline());

    if (on > 0.1f) {
        uint32_t ck = col_mul_alpha(0xFF0B0E14u, on);
        EdVec2 p0 = { box.x + 3.2f, box.y + 7.2f };
        EdVec2 p1 = { box.x + 6.0f, box.y + 10.0f };
        EdVec2 p2 = { box.x + 10.9f, box.y + 4.3f };
        ed_ui_draw_line(p0, p1, 1.6f, ck, false);
        ed_ui_draw_line(p1, p2, 1.6f, ck, false);
    }

    size_t vlen = label_vis_len(label);
    if (vlen > 0) {
        draw_text_in_rect((EdRect){ r.x + sz + 7.0f, r.y, fmaxf(0.0f, r.w - sz - 7.0f), r.h },
                          label, vlen, ED_FONT_UI,
                          hov ? ED_COL_TEXT_PRIMARY : ED_COL_TEXT_SECONDARY, -1, true, true);
    }
    if (hov) g_ui.cursor_hint = ED_CURSOR_HAND;
    return changed;
}

bool ed_ui_toggle(const char *label, bool *v) {
    if (!v) return false;
    EdRect r = ed_ui_next_rect(ED_UI_ROW_H);
    uint64_t id = make_id_str(label ? label : "##tgl");
    audit_register_rect(r, false);

    bool hov = false, held = false;
    bool changed = false;
    if (button_behavior(id, r, &hov, &held)) {
        *v = !(*v);
        changed = true;
    }
    float on = anim_step(id, *v ? 1.0f : 0.0f);
    float tw = 28.0f, th = 16.0f;
    size_t vlen = label_vis_len(label);
    float tx = (vlen > 0) ? (r.x + r.w - tw) : r.x;
    EdRect track = snap_rect((EdRect){ tx, r.y + (r.h - th) * 0.5f, tw, th });
    uint32_t bg = col_lerp(hov ? ED_COL_HOVER : ED_COL_INPUT_WELL, ED_COL_ACCENT, on);
    uint32_t bdr = col_lerp(ED_COL_BORDER_STRONG, ED_COL_ACCENT_HOVER, on);
    ed_ui_draw_rect(track, th * 0.5f, bg, bdr, hairline());

    float kr = 6.0f;
    float kx = lerpf(track.x + 2.0f + kr, track.x + track.w - 2.0f - kr, on);
    float ky = track.y + track.h * 0.5f;
    ed_ui_draw_circle((EdVec2){ kx, ky }, kr, 0xFFF8FAFCu, 0x22000000u, hairline());

    if (vlen > 0) {
        draw_text_in_rect((EdRect){ r.x, r.y, fmaxf(0.0f, r.w - tw - 6.0f), r.h },
                          label, vlen, ED_FONT_UI,
                          hov ? ED_COL_TEXT_PRIMARY : ED_COL_TEXT_SECONDARY, -1, true, true);
    }
    if (hov) g_ui.cursor_hint = ED_CURSOR_HAND;
    return changed;
}

/* -------------------------------------------------------------------------- */
/* 11. Math Expression Evaluator (+ - * / parens) & UTF-8 Text Input          */
/* -------------------------------------------------------------------------- */

typedef struct EdExpr {
    const char *p;
    bool        ok;
} EdExpr;

static void expr_skip(EdExpr *e) {
    while (*e->p == ' ' || *e->p == '\t') e->p++;
}

static double expr_add(EdExpr *e);

static double expr_primary(EdExpr *e) {
    expr_skip(e);
    if (*e->p == '(') {
        e->p++;
        double v = expr_add(e);
        expr_skip(e);
        if (*e->p == ')') e->p++;
        else e->ok = false;
        return v;
    }
    if ((e->p[0] == 'p' || e->p[0] == 'P') && (e->p[1] == 'i' || e->p[1] == 'I') &&
        !isalnum((unsigned char)e->p[2])) {
        e->p += 2;
        return 3.14159265358979323846;
    }
    char *end = NULL;
    double v = strtod(e->p, &end);
    if (end == e->p) { e->ok = false; return 0.0; }
    e->p = end;
    if (*e->p == '%') { e->p++; v *= 0.01; }
    return v;
}

static double expr_unary(EdExpr *e) {
    expr_skip(e);
    if (*e->p == '+') { e->p++; return expr_unary(e); }
    if (*e->p == '-') { e->p++; return -expr_unary(e); }
    return expr_primary(e);
}

static double expr_mul(EdExpr *e) {
    double v = expr_unary(e);
    for (;;) {
        expr_skip(e);
        char op = *e->p;
        if (op != '*' && op != '/') break;
        e->p++;
        double rhs = expr_unary(e);
        if (op == '*') v *= rhs;
        else {
            if (fabs(rhs) < 1e-30) { e->ok = false; return 0.0; }
            v /= rhs;
        }
    }
    return v;
}

static double expr_add(EdExpr *e) {
    double v = expr_mul(e);
    for (;;) {
        expr_skip(e);
        char op = *e->p;
        if (op != '+' && op != '-') break;
        e->p++;
        double rhs = expr_mul(e);
        v = (op == '+') ? (v + rhs) : (v - rhs);
    }
    return v;
}

static bool eval_math_expr(const char *s, float *out_val) {
    if (!s) return false;
    EdExpr e = { .p = s, .ok = true };
    expr_skip(&e);
    if (*e.p == '=') e.p++;
    double v = expr_add(&e);
    expr_skip(&e);
    if (!e.ok || *e.p != '\0' || !isfinite(v)) return false;
    *out_val = (float)v;
    return isfinite(*out_val);
}

static void pb_set_string(const char *s, size_t len) {
    NSString *ns = [[NSString alloc] initWithBytes:s length:len encoding:NSUTF8StringEncoding];
    if (!ns) return;
    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    [pb clearContents];
    [pb setString:ns forType:NSPasteboardTypeString];
}

static NSString *pb_get_string(void) {
    return [[NSPasteboard generalPasteboard] stringForType:NSPasteboardTypeString];
}

static bool is_word_char(char c) {
    unsigned char u = (unsigned char)c;
    return isalnum(u) || c == '_' || u >= 0x80u;
}

static size_t text_hit_pos(const char *s, size_t len, EdFontId font, float rel_x) {
    if (rel_x <= 0.0f || len == 0) return 0;
    float x = 0.0f;
    uint32_t prev = 0;
    size_t pos = 0;
    while (pos < len) {
        size_t next = pos;
        uint32_t cp = utf8_next(s, len, &next);
        const EdGlyph *g = get_glyph(font, cp);
        float adv = g ? (kern_lookup(font, prev, cp) + g->adv_pt) : 6.0f;
        if (rel_x < x + adv * 0.5f) return pos;
        x += adv;
        pos = next;
        prev = cp;
    }
    return len;
}

static void te_delete_sel(char *buf, size_t *len) {
    size_t a = g_ui.te.cursor < g_ui.te.anchor ? g_ui.te.cursor : g_ui.te.anchor;
    size_t b = g_ui.te.cursor > g_ui.te.anchor ? g_ui.te.cursor : g_ui.te.anchor;
    if (b > *len) b = *len;
    if (a >= b) return;
    memmove(buf + a, buf + b, *len - b + 1);
    *len -= (b - a);
    g_ui.te.cursor = a;
    g_ui.te.anchor = a;
}

static bool te_insert(char *buf, size_t cap, size_t *len, const char *ins, size_t ins_len) {
    if (cap <= 1 || !ins || ins_len == 0) return false;
    bool changed = false;
    if (g_ui.te.cursor != g_ui.te.anchor) {
        te_delete_sel(buf, len);
        changed = true;
    }
    /* Filter out control chars (newlines/tabs become spaces or skipped) */
    size_t pos = 0;
    while (pos < ins_len) {
        size_t next = pos;
        uint32_t cp = utf8_next(ins, ins_len, &next);
        size_t clen = next - pos;
        if (cp < 0x20u || cp == 0x7Fu) { pos = next; continue; }
        if (*len + clen >= cap) break;
        memmove(buf + g_ui.te.cursor + clen, buf + g_ui.te.cursor, *len - g_ui.te.cursor + 1);
        memcpy(buf + g_ui.te.cursor, ins + pos, clen);
        *len += clen;
        g_ui.te.cursor += clen;
        g_ui.te.anchor = g_ui.te.cursor;
        changed = true;
        pos = next;
    }
    buf[*len] = '\0';
    return changed;
}

/* Returns true if buffer changed. Sets *out_enter / *out_esc when pressed while focused. */
static bool input_text_at(uint64_t id, EdRect r, char *buf, size_t cap,
                          const char *placeholder, EdFontId font,
                          bool is_search, bool *out_enter, bool *out_esc, bool *out_blur) {
    if (out_enter) *out_enter = false;
    if (out_esc)   *out_esc = false;
    if (out_blur)  *out_blur = false;
    if (!buf || cap == 0) return false;

    r = snap_rect(r);
    size_t len = strnlen(buf, cap - 1);
    buf[len] = '\0';

    float left_pad  = is_search ? 22.0f : 7.0f;
    float right_pad = (is_search && len > 0) ? 20.0f : 7.0f;
    EdRect inner = { r.x + left_pad, r.y + 1.0f,
                     fmaxf(4.0f, r.w - left_pad - right_pad), fmaxf(4.0f, r.h - 2.0f) };

    bool changed = false;
    bool clear_clicked = false;
    if (is_search && len > 0) {
        EdRect cr = { r.x + r.w - 19.0f, r.y + (r.h - 16.0f) * 0.5f, 16.0f, 16.0f };
        bool ch = false, cheld = false;
        if (button_behavior(make_sub_id(id, 0xC1EAu), cr, &ch, &cheld)) {
            buf[0] = '\0';
            len = 0;
            if (g_ui.te.id == id) { g_ui.te.cursor = 0; g_ui.te.anchor = 0; g_ui.te.scroll_x = 0.0f; }
            changed = true;
            clear_clicked = true;
        }
    }

    bool hov = rect_hovered(r) && !clear_clicked;
    bool focused = (g_ui.te.id == id);

    if (hov && (g_ui.in.pressed & ED_MB_LEFT) && (g_ui.active_id == 0 || g_ui.active_id == id)) {
        if (!focused) {
            g_ui.te.id = id;
            g_ui.te.scroll_x = 0.0f;
            focused = true;
        }
        g_ui.te.blink_t = 0.0f;
        float rel_x = g_ui.in.mx - inner.x + g_ui.te.scroll_x;
        size_t hp = text_hit_pos(buf, len, font, rel_x);
        if (g_ui.in.clicks >= 3) {
            g_ui.te.anchor = 0;
            g_ui.te.cursor = len;
            g_ui.te.dragging = false;
        } else if (g_ui.in.clicks == 2) {
            size_t a = hp, b = hp;
            while (a > 0 && is_word_char(buf[a - 1])) a--;
            while (b < len && is_word_char(buf[b])) b++;
            g_ui.te.anchor = a;
            g_ui.te.cursor = b;
            g_ui.te.dragging = false;
        } else {
            if (g_ui.in.mods & ED_MOD_SHIFT) {
                g_ui.te.cursor = hp;
            } else {
                g_ui.te.cursor = hp;
                g_ui.te.anchor = hp;
            }
            g_ui.te.dragging = true;
            g_ui.active_id = id;
            g_ui.drag_owner = ED_OWNER_MODAL;
        }
    } else if (focused && (g_ui.in.pressed & ED_MB_LEFT) && !hov && !clear_clicked) {
        g_ui.te.id = 0;
        g_ui.te.dragging = false;
        focused = false;
        if (out_blur) *out_blur = true;
    }

    if (focused) {
        if (g_ui.te.cursor > len) g_ui.te.cursor = len;
        if (g_ui.te.anchor > len) g_ui.te.anchor = len;

        if (g_ui.te.dragging) {
            if (g_ui.in.buttons & ED_MB_LEFT) {
                float rel_x = g_ui.in.mx - inner.x + g_ui.te.scroll_x;
                g_ui.te.cursor = text_hit_pos(buf, len, font, rel_x);
                g_ui.te.blink_t = 0.0f;
            } else {
                g_ui.te.dragging = false;
                if (g_ui.active_id == id) g_ui.active_id = 0;
            }
        }

        uint32_t mods = g_ui.in.mods;
        bool shift = (mods & ED_MOD_SHIFT) != 0;
        bool cmd   = (mods & ED_MOD_CMD) != 0;
        bool opt   = (mods & ED_MOD_OPT) != 0;

        uint8_t nk = g_ui.in.key_count > 8u ? 8u : g_ui.in.key_count;
        for (uint8_t ki = 0; ki < nk; ++ki) {
            uint16_t k = g_ui.in.key_down[ki];
            g_ui.te.blink_t = 0.0f;
            if (k == ED_KEY_LEFT) {
                size_t nc = g_ui.te.cursor;
                if (!shift && g_ui.te.cursor != g_ui.te.anchor && !cmd && !opt) {
                    nc = g_ui.te.cursor < g_ui.te.anchor ? g_ui.te.cursor : g_ui.te.anchor;
                } else if (cmd) {
                    nc = 0;
                } else if (opt) {
                    while (nc > 0 && !is_word_char(buf[nc - 1])) nc--;
                    while (nc > 0 && is_word_char(buf[nc - 1])) nc--;
                } else {
                    nc = utf8_prev_pos(buf, nc);
                }
                g_ui.te.cursor = nc;
                if (!shift) g_ui.te.anchor = nc;
            } else if (k == ED_KEY_RIGHT) {
                size_t nc = g_ui.te.cursor;
                if (!shift && g_ui.te.cursor != g_ui.te.anchor && !cmd && !opt) {
                    nc = g_ui.te.cursor > g_ui.te.anchor ? g_ui.te.cursor : g_ui.te.anchor;
                } else if (cmd) {
                    nc = len;
                } else if (opt) {
                    while (nc < len && !is_word_char(buf[nc])) nc++;
                    while (nc < len && is_word_char(buf[nc])) nc++;
                } else {
                    nc = utf8_next_pos(buf, len, nc);
                }
                g_ui.te.cursor = nc;
                if (!shift) g_ui.te.anchor = nc;
            } else if (k == ED_KEY_BACKSPACE) {
                if (g_ui.te.cursor != g_ui.te.anchor) {
                    te_delete_sel(buf, &len);
                    changed = true;
                } else if (g_ui.te.cursor > 0) {
                    size_t a = g_ui.te.cursor;
                    if (cmd) a = 0;
                    else if (opt) {
                        while (a > 0 && !is_word_char(buf[a - 1])) a--;
                        while (a > 0 && is_word_char(buf[a - 1])) a--;
                    } else {
                        a = utf8_prev_pos(buf, a);
                    }
                    g_ui.te.anchor = a;
                    te_delete_sel(buf, &len);
                    changed = true;
                }
            } else if (k == ED_KEY_DELETE) {
                if (g_ui.te.cursor != g_ui.te.anchor) {
                    te_delete_sel(buf, &len);
                    changed = true;
                } else if (g_ui.te.cursor < len) {
                    g_ui.te.anchor = utf8_next_pos(buf, len, g_ui.te.cursor);
                    te_delete_sel(buf, &len);
                    changed = true;
                }
            } else if (cmd && k == ED_KEY_A) {
                g_ui.te.anchor = 0;
                g_ui.te.cursor = len;
            } else if (cmd && (k == ED_KEY_C || k == ED_KEY_X)) {
                size_t a = g_ui.te.cursor < g_ui.te.anchor ? g_ui.te.cursor : g_ui.te.anchor;
                size_t b = g_ui.te.cursor > g_ui.te.anchor ? g_ui.te.cursor : g_ui.te.anchor;
                if (b > a) {
                    pb_set_string(buf + a, b - a);
                    if (k == ED_KEY_X) { te_delete_sel(buf, &len); changed = true; }
                }
            } else if (cmd && k == ED_KEY_V) {
                NSString *ps = pb_get_string();
                if (ps) {
                    const char *u = [ps UTF8String];
                    if (u && te_insert(buf, cap, &len, u, strlen(u))) changed = true;
                }
            } else if (k == ED_KEY_RETURN) {
                if (out_enter) *out_enter = true;
            } else if (k == ED_KEY_ESC) {
                if (out_esc) *out_esc = true;
                g_ui.te.id = 0;
                g_ui.te.dragging = false;
                focused = false;
                break;
            }
        }

        if (focused && !cmd && g_ui.in.text_len > 0) {
            uint32_t tl = g_ui.in.text_len > sizeof(g_ui.in.text_utf8)
                        ? (uint32_t)sizeof(g_ui.in.text_utf8) : g_ui.in.text_len;
            if (te_insert(buf, cap, &len, g_ui.in.text_utf8, tl)) {
                changed = true;
                g_ui.te.blink_t = 0.0f;
            }
        }

        /* Keep caret visible inside inner rect */
        if (focused) {
            float cx = measure_text_n(buf, g_ui.te.cursor, font);
            if (cx - g_ui.te.scroll_x > inner.w - 4.0f) g_ui.te.scroll_x = cx - inner.w + 4.0f;
            if (cx - g_ui.te.scroll_x < 0.0f) g_ui.te.scroll_x = cx;
            float total_w = measure_text_n(buf, len, font);
            if (total_w < inner.w - 4.0f) g_ui.te.scroll_x = 0.0f;
            g_ui.want_text = true;
            g_ui.want_kbd = true;
        }
    }

    /* Draw well */
    uint32_t bdr = focused ? ED_COL_ACCENT : (hov ? ED_COL_BORDER_STRONG : ED_COL_BORDER);
    ed_ui_draw_rect(r, ED_UI_RAD_CTRL, ED_COL_INPUT_WELL, bdr, focused ? 1.0f : hairline());

    if (is_search) {
        draw_text_in_rect((EdRect){ r.x + 5.0f, r.y, 14.0f, r.h },
                          "\xE2\x8C\x95", 3, ED_FONT_UI,
                          focused ? ED_COL_ACCENT : ED_COL_TEXT_MUTED, 0, false, false);
        if (len > 0) {
            draw_text_in_rect((EdRect){ r.x + r.w - 19.0f, r.y, 16.0f, r.h },
                              "\xE2\x9C\x95", 3, ED_FONT_UI_SM, ED_COL_TEXT_MUTED, 0, false, false);
        }
    }

    ed_ui_push_clip(inner);
    float sx = focused ? g_ui.te.scroll_x : 0.0f;
    float base_y = text_baseline_in_rect(inner, font);

    if (focused && g_ui.te.cursor != g_ui.te.anchor) {
        size_t a = g_ui.te.cursor < g_ui.te.anchor ? g_ui.te.cursor : g_ui.te.anchor;
        size_t b = g_ui.te.cursor > g_ui.te.anchor ? g_ui.te.cursor : g_ui.te.anchor;
        float xa = inner.x - sx + measure_text_n(buf, a, font);
        float xb = inner.x - sx + measure_text_n(buf, b, font);
        ed_ui_draw_rect((EdRect){ snap(xa), inner.y + 2.0f, fmaxf(1.0f, xb - xa), inner.h - 4.0f },
                        2.0f, ED_COL_SEL_TEXT, 0u, 0.0f);
    }

    if (len > 0) {
        draw_text_raw(snap(inner.x - sx), base_y, buf, len, font, ED_COL_TEXT_PRIMARY, true);
    } else if (placeholder && placeholder[0]) {
        draw_text_raw(snap(inner.x), base_y, placeholder, strlen(placeholder),
                      font, ED_COL_TEXT_MUTED, true);
    }

    if (focused && fmodf(g_ui.te.blink_t, 1.0f) < 0.55f) {
        float cx = snap(inner.x - sx + measure_text_n(buf, g_ui.te.cursor, font));
        ed_ui_draw_rect((EdRect){ cx, inner.y + 3.0f, 1.25f, inner.h - 6.0f },
                        0.5f, ED_COL_ACCENT_HOVER, 0u, 0.0f);
    }
    ed_ui_pop_clip();

    if (hov) g_ui.cursor_hint = ED_CURSOR_IBEAM;
    record_item(id, r, hov, focused);
    return changed;
}

bool ed_ui_input_text(const char *id, char *buf, size_t cap, const char *placeholder) {
    EdRect r = ed_ui_next_rect(ED_UI_ROW_H);
    audit_register_rect(r, false);
    bool enter = false;
    bool ch = input_text_at(make_id_str(id ? id : "##txt"), r, buf, cap,
                            placeholder, ED_FONT_UI, false, &enter, NULL, NULL);
    if (enter) g_ui.te.id = 0;
    return ch;
}

bool ed_ui_search_box(const char *id, char *buf, size_t cap, const char *placeholder) {
    EdRect r = ed_ui_next_rect(ED_UI_ROW_H);
    audit_register_rect(r, false);
    return input_text_at(make_id_str(id ? id : "##srch"), r, buf, cap,
                         placeholder ? placeholder : "Search\xE2\x80\xA6",
                         ED_FONT_UI, true, NULL, NULL, NULL);
}

/* -------------------------------------------------------------------------- */
/* 12. Blender-Style Drag-Float / Slider (Shift 0.1x, Opt Reset, Math Entry)  */
/* -------------------------------------------------------------------------- */

static uint32_t drag_f32_box(uint64_t id, EdRect box, const char *prefix, uint32_t accent_col,
                             float *v, float speed, float mn, float mx,
                             const char *fmt, float def, bool is_slider, bool is_int) {
    if (!v) return ED_EDIT_NONE;
    box = snap_rect(box);
    uint32_t res = ED_EDIT_NONE;
    bool has_bounds = (mx > mn) && isfinite(mn) && isfinite(mx);

    /* Inline math-entry mode */
    if (g_ui.te.num_id == id && g_ui.te.id == id) {
        bool enter = false, esc = false, blur = false;
        input_text_at(id, box, g_ui.te.num_buf, sizeof(g_ui.te.num_buf),
                      NULL, ED_FONT_MONO, false, &enter, &esc, &blur);
        if (esc) {
            *v = g_ui.te.num_orig;
            g_ui.te.num_id = 0;
            g_ui.te.id = 0;
            return ED_EDIT_CANCELLED;
        }
        if (enter || blur) {
            float parsed = 0.0f;
            if (eval_math_expr(g_ui.te.num_buf, &parsed)) {
                if (is_int) parsed = roundf(parsed);
                if (has_bounds) parsed = clampf(parsed, mn, mx);
                if (parsed != g_ui.te.num_orig) {
                    *v = parsed;
                    res |= ED_EDIT_STARTED | ED_EDIT_CHANGED | ED_EDIT_COMMITTED;
                }
            } else {
                *v = g_ui.te.num_orig;
                res |= ED_EDIT_CANCELLED;
            }
            g_ui.te.num_id = 0;
            g_ui.te.id = 0;
        }
        return res;
    }

    bool hov = rect_hovered(box) && (g_ui.active_id == 0 || g_ui.active_id == id);
    if (hov && (g_ui.in.pressed & ED_MB_LEFT) && g_ui.active_id == 0) {
        if (g_ui.in.mods & ED_MOD_OPT) {
            /* Opt-click: reset to default */
            float nv = has_bounds ? clampf(def, mn, mx) : def;
            if (is_int) nv = roundf(nv);
            if (nv != *v) {
                *v = nv;
                res |= ED_EDIT_STARTED | ED_EDIT_CHANGED | ED_EDIT_COMMITTED;
            }
        } else if (g_ui.in.clicks >= 2) {
            /* Double-click: inline numeric math entry */
            g_ui.te.num_id = id;
            g_ui.te.id = id;
            g_ui.te.num_orig = *v;
            g_ui.te.num_is_int = is_int;
            if (is_int) snprintf(g_ui.te.num_buf, sizeof(g_ui.te.num_buf), "%d", (int)lrintf(*v));
            else snprintf(g_ui.te.num_buf, sizeof(g_ui.te.num_buf), "%.6g", (double)*v);
            g_ui.te.anchor = 0;
            g_ui.te.cursor = strlen(g_ui.te.num_buf);
            g_ui.te.scroll_x = 0.0f;
            g_ui.te.blink_t = 0.0f;
            g_ui.te.dragging = false;
        } else {
            g_ui.active_id = id;
            g_ui.drag_owner = (g_ui.layer == ED_LAYER_OVERLAY) ? ED_OWNER_MODAL : ED_OWNER_UI;
            g_ui.drag_start_val = *v;
            g_ui.drag_accum = *v;
            g_ui.drag_start_pt = (EdVec2){ g_ui.in.mx, g_ui.in.my };
            g_ui.drag_moved = false;
            res |= ED_EDIT_STARTED;
            if (is_slider && has_bounds && !(g_ui.in.mods & ED_MOD_SHIFT)) {
                float t = clampf((g_ui.in.mx - box.x) / fmaxf(box.w, 1.0f), 0.0f, 1.0f);
                float nv = lerpf(mn, mx, t);
                if (is_int) nv = roundf(nv);
                if (nv != *v) { *v = nv; g_ui.drag_accum = nv; res |= ED_EDIT_CHANGED; }
            }
        }
    }

    bool active = (g_ui.active_id == id);
    if (active) {
        if (ed_ui_key_pressed(&g_ui.in, ED_KEY_ESC)) {
            *v = g_ui.drag_start_val;
            g_ui.active_id = 0;
            active = false;
            res |= ED_EDIT_CANCELLED;
        } else {
            float fine = (g_ui.in.mods & ED_MOD_SHIFT) ? 0.1f : 1.0f;
            if (fabsf(g_ui.in.dx) > 0.0f) {
                g_ui.drag_moved = true;
                float nv = *v;
                if (is_slider && has_bounds && !(g_ui.in.mods & ED_MOD_SHIFT)) {
                    float t = clampf((g_ui.in.mx - box.x) / fmaxf(box.w, 1.0f), 0.0f, 1.0f);
                    nv = lerpf(mn, mx, t);
                    g_ui.drag_accum = nv;
                } else {
                    float spd = speed > 0.0f ? speed : (has_bounds ? (mx - mn) / fmaxf(box.w, 80.0f) : 0.05f);
                    g_ui.drag_accum += g_ui.in.dx * spd * fine;
                    nv = g_ui.drag_accum;
                }
                if (is_int) nv = roundf(nv);
                if (has_bounds) nv = clampf(nv, mn, mx);
                if (nv != *v) { *v = nv; res |= ED_EDIT_CHANGED; }
            }
            if (g_ui.in.released & ED_MB_LEFT) {
                g_ui.active_id = 0;
                active = false;
                res |= ED_EDIT_COMMITTED;
            }
        }
    }

    /* Visuals: crisp Blender-4.3 / Figma input well */
    float ht = anim_step(id, (hov || active) ? 1.0f : 0.0f);
    uint32_t bg  = col_lerp(ED_COL_INPUT_WELL, 0xFF161A22u, ht);
    uint32_t bdr = active ? ED_COL_ACCENT : (hov ? ED_COL_BORDER_STRONG : ED_COL_BORDER);
    ed_ui_draw_rect(box, ED_UI_RAD_CTRL, bg, bdr, active ? 1.0f : hairline());

    if (is_slider && has_bounds) {
        float frac = clampf((*v - mn) / (mx - mn), 0.0f, 1.0f);
        if (frac > 0.001f) {
            float fw = fmaxf(2.0f, (box.w - 2.0f) * frac);
            uint32_t fc = active ? col_mul_alpha(ED_COL_ACCENT, 0.42f)
                                 : col_mul_alpha(ED_COL_ACCENT, 0.28f + 0.08f * ht);
            ed_ui_draw_rect((EdRect){ box.x + 1.0f, box.y + 1.0f, fw, fmaxf(0.0f, box.h - 2.0f) },
                            ED_UI_RAD_CTRL - 1.0f, fc, 0u, 0.0f);
        }
    }

    float text_x = box.x + 6.0f;
    float text_w = fmaxf(0.0f, box.w - 12.0f);
    if (accent_col != 0u) {
        /* Colored left axis pill (X/Y/Z) */
        draw_rect_ex((EdRect){ box.x + 1.0f, box.y + 1.0f, 3.0f, fmaxf(0.0f, box.h - 2.0f) },
                     2.5f, 0.0f, 0.0f, 2.5f, accent_col, 0u, 0.0f, ED_PF_NONE, 0);
        text_x += 3.0f;
        text_w = fmaxf(0.0f, text_w - 3.0f);
    }
    if (prefix && prefix[0]) {
        float pw = measure_text_n(prefix, strlen(prefix), ED_FONT_UI_SM);
        draw_text_in_rect((EdRect){ text_x, box.y, pw + 2.0f, box.h },
                          prefix, strlen(prefix), ED_FONT_UI_SM,
                          accent_col ? accent_col : ED_COL_TEXT_MUTED, -1, false, false);
        text_x += pw + 4.0f;
        text_w = fmaxf(0.0f, text_w - pw - 4.0f);
    }

    char vbuf[48];
    if (is_int) {
        snprintf(vbuf, sizeof(vbuf), "%d", (int)lrintf(*v));
    } else {
        const char *f = (fmt && fmt[0]) ? fmt : "%.2f";
        snprintf(vbuf, sizeof(vbuf), f, (double)*v);
    }
    draw_text_in_rect((EdRect){ text_x, box.y, text_w, box.h },
                      vbuf, strlen(vbuf), ED_FONT_MONO, ED_COL_TEXT_PRIMARY,
                      (prefix && prefix[0]) ? 1 : 0, true, false);

    if (hov || active) g_ui.cursor_hint = ED_CURSOR_RESIZE_EW;
    record_item(id, box, hov, active);
    return res;
}

static EdRect split_prop_row(EdRect r, const char *label, float label_frac) {
    size_t vlen = label_vis_len(label);
    if (vlen == 0 || r.w < 90.0f) return r;
    float lw = roundf(r.w * label_frac);
    draw_text_in_rect((EdRect){ r.x, r.y, fmaxf(0.0f, lw - 6.0f), r.h },
                      label, vlen, ED_FONT_UI, ED_COL_TEXT_SECONDARY, -1, true, true);
    return (EdRect){ r.x + lw, r.y, fmaxf(20.0f, r.w - lw), r.h };
}

uint32_t ed_ui_drag_f32(const char *label, float *v, float speed, float mn, float mx,
                        const char *fmt, float def) {
    EdRect r = ed_ui_next_rect(ED_UI_ROW_H);
    audit_register_rect(r, false);
    EdRect box = split_prop_row(r, label, 0.44f);
    return drag_f32_box(make_id_str(label ? label : "##df"), box, NULL, 0u,
                        v, speed, mn, mx, fmt, def, false, false);
}

uint32_t ed_ui_drag_i32(const char *label, int32_t *v, float speed, int32_t mn, int32_t mx,
                        int32_t def) {
    if (!v) return ED_EDIT_NONE;
    EdRect r = ed_ui_next_rect(ED_UI_ROW_H);
    audit_register_rect(r, false);
    EdRect box = split_prop_row(r, label, 0.44f);
    float fv = (float)*v;
    uint32_t res = drag_f32_box(make_id_str(label ? label : "##di"), box, NULL, 0u,
                                &fv, speed > 0.0f ? speed : 0.25f,
                                (float)mn, (float)mx, NULL, (float)def, false, true);
    if (res & (ED_EDIT_CHANGED | ED_EDIT_CANCELLED)) *v = (int32_t)lrintf(fv);
    return res;
}

uint32_t ed_ui_drag_xyz(const char *label, float *x, float *y, float *z,
                        float speed, float mn, float mx) {
    uint64_t base = make_id_str(label ? label : "##xyz");
    size_t vlen = label_vis_len(label);
    if (vlen > 0) {
        EdRect lr = ed_ui_next_rect(16.0f);
        draw_text_in_rect(lr, label, vlen, ED_FONT_UI_SM, ED_COL_TEXT_SECONDARY, -1, true, true);
    }
    EdRect r = ed_ui_next_rect(ED_UI_ROW_H);
    audit_register_rect(r, false);
    float gap = 4.0f;
    float cw = floorf((r.w - gap * 2.0f) / 3.0f);
    EdRect rx = { r.x, r.y, cw, r.h };
    EdRect ry = { r.x + cw + gap, r.y, cw, r.h };
    EdRect rz = { r.x + (cw + gap) * 2.0f, r.y, fmaxf(10.0f, r.w - (cw + gap) * 2.0f), r.h };

    uint32_t res = ED_EDIT_NONE;
    if (x) res |= drag_f32_box(make_sub_id(base, 1u), rx, "X", ED_COL_AXIS_X, x, speed, mn, mx, "%.2f", 0.0f, false, false);
    if (y) res |= drag_f32_box(make_sub_id(base, 2u), ry, "Y", ED_COL_AXIS_Y, y, speed, mn, mx, "%.2f", 0.0f, false, false);
    if (z) res |= drag_f32_box(make_sub_id(base, 3u), rz, "Z", ED_COL_AXIS_Z, z, speed, mn, mx, "%.2f", 0.0f, false, false);
    return res;
}

uint32_t ed_ui_slider_f32(const char *label, float *v, float mn, float mx,
                          const char *fmt, float def) {
    EdRect r = ed_ui_next_rect(ED_UI_ROW_H);
    audit_register_rect(r, false);
    EdRect box = split_prop_row(r, label, 0.42f);
    return drag_f32_box(make_id_str(label ? label : "##sf"), box, NULL, 0u,
                        v, 0.0f, mn, mx, fmt, def, true, false);
}

uint32_t ed_ui_slider_i32(const char *label, int32_t *v, int32_t mn, int32_t mx, int32_t def) {
    if (!v) return ED_EDIT_NONE;
    EdRect r = ed_ui_next_rect(ED_UI_ROW_H);
    audit_register_rect(r, false);
    EdRect box = split_prop_row(r, label, 0.42f);
    float fv = (float)*v;
    uint32_t res = drag_f32_box(make_id_str(label ? label : "##si"), box, NULL, 0u,
                                &fv, 0.0f, (float)mn, (float)mx, NULL, (float)def, true, true);
    if (res & (ED_EDIT_CHANGED | ED_EDIT_CANCELLED)) *v = (int32_t)lrintf(fv);
    return res;
}

/* -------------------------------------------------------------------------- */
/* 13. Dropdown, HSV/RGB Color Picker & 4-Stop HDR Color Ramp                 */
/* -------------------------------------------------------------------------- */

bool ed_ui_dropdown(const char *label, int *idx, const char *const *items, int count) {
    if (!idx || !items || count <= 0) return false;
    EdRect r = ed_ui_next_rect(ED_UI_ROW_H);
    audit_register_rect(r, false);
    EdRect box = split_prop_row(r, label, 0.42f);
    uint64_t id = make_id_str(label ? label : "##dd");

    int cur = clampi(*idx, 0, count - 1);
    bool is_open = (g_ui.open_dropdown_id == id);
    bool hov = false, held = false;
    if (button_behavior(id, box, &hov, &held)) {
        if (is_open) {
            g_ui.open_dropdown_id = 0;
            is_open = false;
        } else {
            g_ui.open_dropdown_id = id;
            g_ui.dropdown_hover_idx = cur;
            g_ui.dropdown_open_frame = g_ui.frame_idx;
            is_open = true;
        }
    }

    uint32_t bg = (hov || is_open) ? ED_COL_HOVER : ED_COL_RAISED;
    uint32_t bdr = is_open ? ED_COL_ACCENT : (hov ? ED_COL_BORDER_STRONG : ED_COL_BORDER);
    draw_rect_ex(box, ED_UI_RAD_CTRL, ED_UI_RAD_CTRL, ED_UI_RAD_CTRL, ED_UI_RAD_CTRL,
                 bg, bdr, is_open ? 1.0f : hairline(), ED_PF_INNER_RIM, 0);
    if (items[cur]) {
        draw_text_in_rect((EdRect){ box.x + 7.0f, box.y, fmaxf(0.0f, box.w - 23.0f), box.h },
                          items[cur], strlen(items[cur]), ED_FONT_UI, ED_COL_TEXT_PRIMARY, -1, true, true);
    }
    draw_text_in_rect((EdRect){ box.x + box.w - 16.0f, box.y, 12.0f, box.h },
                      "\xE2\x96\xBE", 3, ED_FONT_UI_SM, ED_COL_TEXT_MUTED, 0, false, false);
    if (hov) g_ui.cursor_hint = ED_CURSOR_HAND;

    bool changed = false;
    if (is_open) {
        float item_h = 22.0f;
        int vis_n = count > 10 ? 10 : count;
        float ph = (float)vis_n * item_h + 8.0f;
        float pw = fmaxf(box.w, 120.0f);
        float py = (box.y + box.h + 2.0f + ph <= g_ui.h_pt - 4.0f)
                 ? (box.y + box.h + 2.0f) : (box.y - ph - 2.0f);
        EdRect pr = { box.x, py, pw, ph };

        if (ed_ui_popup_begin("##dd_pop", pr)) {
            EdLayoutFrame *plf = cur_lf();
            EdRect outer = plf->outer;
            EdScrollSlot *sc = scroll_slot(make_sub_id(id, 0xDD5Cu));
            float total_h = (float)count * item_h;
            float view_h = outer.h - 8.0f;
            apply_wheel_scroll(outer, view_h, total_h, sc);

            if (ed_ui_key_pressed(&g_ui.in, ED_KEY_DOWN)) {
                g_ui.dropdown_hover_idx = (g_ui.dropdown_hover_idx + 1) % count;
            }
            if (ed_ui_key_pressed(&g_ui.in, ED_KEY_UP)) {
                g_ui.dropdown_hover_idx = (g_ui.dropdown_hover_idx + count - 1) % count;
            }
            if (ed_ui_key_pressed(&g_ui.in, ED_KEY_RETURN)) {
                *idx = clampi(g_ui.dropdown_hover_idx, 0, count - 1);
                changed = (*idx != cur);
                g_ui.open_dropdown_id = 0;
            } else if (ed_ui_key_pressed(&g_ui.in, ED_KEY_ESC)) {
                g_ui.open_dropdown_id = 0;
            }

            float iw = outer.w - 8.0f - (total_h > view_h ? 6.0f : 0.0f);
            for (int i = 0; i < count; ++i) {
                float iy = outer.y + 4.0f + (float)i * item_h - sc->y;
                if (iy + item_h < outer.y || iy > outer.y + outer.h) continue;
                EdRect ir = { outer.x + 4.0f, iy, iw, item_h };
                bool ih = rect_hovered(ir);
                if (ih) g_ui.dropdown_hover_idx = i;
                bool sel = (i == cur);
                if (i == g_ui.dropdown_hover_idx) {
                    ed_ui_draw_rect(ir, ED_UI_RAD_CTRL, ED_COL_ACCENT_DIM, 0u, 0.0f);
                }
                if (sel) {
                    draw_text_in_rect((EdRect){ ir.x + 4.0f, ir.y, 12.0f, ir.h },
                                      "\xE2\x9C\x93", 3, ED_FONT_UI_SM, ED_COL_ACCENT, 0, false, false);
                }
                if (items[i]) {
                    draw_text_in_rect((EdRect){ ir.x + 18.0f, ir.y, fmaxf(0.0f, ir.w - 22.0f), ir.h },
                                      items[i], strlen(items[i]), ED_FONT_UI,
                                      sel ? ED_COL_TEXT_PRIMARY : ED_COL_TEXT_SECONDARY, -1, true, false);
                }
                if (ih && (g_ui.in.released & ED_MB_LEFT) && g_ui.frame_idx > g_ui.dropdown_open_frame) {
                    *idx = i;
                    changed = (i != cur);
                    g_ui.open_dropdown_id = 0;
                }
            }
            if (total_h > view_h) {
                draw_scrollbar_v(make_sub_id(id, 0xDD5Bu),
                                 (EdRect){ outer.x + outer.w - 6.0f, outer.y + 4.0f, 4.0f, view_h },
                                 view_h, total_h, sc);
            }
            if (g_ui.frame_idx > g_ui.dropdown_open_frame &&
                (g_ui.in.pressed & ED_MB_LEFT) &&
                !ed_ui_rect_contains(outer, g_ui.in.mx, g_ui.in.my) &&
                !ed_ui_rect_contains(box, g_ui.in.mx, g_ui.in.my)) {
                g_ui.open_dropdown_id = 0;
            }
            ed_ui_popup_end();
        }
    }
    return changed;
}

static void cp_sync_hex(void) {
    float r, g, b;
    hsv_to_rgb(g_ui.cp.h, g_ui.cp.s, g_ui.cp.v, &r, &g, &b);
    uint32_t ur = (uint32_t)(clampf(r, 0.0f, 1.0f) * 255.0f + 0.5f);
    uint32_t ug = (uint32_t)(clampf(g, 0.0f, 1.0f) * 255.0f + 0.5f);
    uint32_t ub = (uint32_t)(clampf(b, 0.0f, 1.0f) * 255.0f + 0.5f);
    snprintf(g_ui.cp.hex, sizeof(g_ui.cp.hex), "#%02X%02X%02X", ur, ug, ub);
}

static void cp_write_rgba(float rgba[4], bool is_linear) {
    float r, g, b;
    hsv_to_rgb(g_ui.cp.h, g_ui.cp.s, g_ui.cp.v, &r, &g, &b);
    rgba[0] = is_linear ? srgb_to_lin(r) : r;
    rgba[1] = is_linear ? srgb_to_lin(g) : g;
    rgba[2] = is_linear ? srgb_to_lin(b) : b;
    rgba[3] = clampf(g_ui.cp.a, 0.0f, 1.0f);
}

static bool parse_hex_rgb(const char *s, float *or_, float *og, float *ob) {
    if (!s) return false;
    if (*s == '#') s++;
    if (strlen(s) != 6) return false;
    for (int i = 0; i < 6; ++i) {
        if (!isxdigit((unsigned char)s[i])) return false;
    }
    unsigned int v = (unsigned int)strtoul(s, NULL, 16);
    *or_ = (float)((v >> 16) & 0xFFu) / 255.0f;
    *og  = (float)((v >>  8) & 0xFFu) / 255.0f;
    *ob  = (float)((v      ) & 0xFFu) / 255.0f;
    return true;
}

uint32_t ed_ui_color_edit(const char *label, float rgba[4], bool is_linear) {
    if (!rgba) return ED_EDIT_NONE;
    EdRect r = ed_ui_next_rect(ED_UI_ROW_H);
    audit_register_rect(r, false);
    EdRect box = split_prop_row(r, label, 0.42f);
    uint64_t id = make_id_str(label ? label : "##col");

    float sr = is_linear ? lin_to_srgb(rgba[0]) : clampf(rgba[0], 0.0f, 1.0f);
    float sg = is_linear ? lin_to_srgb(rgba[1]) : clampf(rgba[1], 0.0f, 1.0f);
    float sb = is_linear ? lin_to_srgb(rgba[2]) : clampf(rgba[2], 0.0f, 1.0f);
    float sa = clampf(rgba[3], 0.0f, 1.0f);
    uint32_t disp = pack_srgb_rgba(sr, sg, sb, sa);

    uint32_t res = ED_EDIT_NONE;
    bool is_open = (g_ui.cp.id == id);
    bool hov = false, held = false;
    if (button_behavior(id, box, &hov, &held)) {
        if (is_open) {
            if (g_ui.cp.dirty) res |= ED_EDIT_COMMITTED;
            g_ui.cp.id = 0;
            is_open = false;
        } else {
            g_ui.cp.id = id;
            memcpy(g_ui.cp.orig, rgba, sizeof(float) * 4);
            rgb_to_hsv(sr, sg, sb, &g_ui.cp.h, &g_ui.cp.s, &g_ui.cp.v);
            g_ui.cp.a = sa;
            g_ui.cp.dirty = false;
            g_ui.cp.is_linear = is_linear;
            cp_sync_hex();
            g_ui.cp_open_frame = g_ui.frame_idx;
            is_open = true;
            res |= ED_EDIT_STARTED;
        }
    }

    /* Swatch + hex readout */
    ed_ui_draw_rect(box, ED_UI_RAD_CTRL, ED_COL_INPUT_WELL,
                    is_open ? ED_COL_ACCENT : (hov ? ED_COL_BORDER_STRONG : ED_COL_BORDER),
                    is_open ? 1.0f : hairline());
    float sw_w = (box.w >= 86.0f) ? 28.0f : fmaxf(8.0f, box.w - 4.0f);
    EdRect sw = { box.x + 2.0f, box.y + 2.0f, sw_w, fmaxf(4.0f, box.h - 4.0f) };
    draw_rect_ex(sw, 2.5f, 2.5f, 2.5f, 2.5f, disp, ED_COL_BORDER, hairline(), ED_PF_CHECKER, 0);
    if (box.w >= 86.0f) {
        char hx[12];
        snprintf(hx, sizeof(hx), "#%02X%02X%02X",
                 (unsigned)((disp >> 16) & 0xFFu),
                 (unsigned)((disp >>  8) & 0xFFu),
                 (unsigned)(disp & 0xFFu));
        draw_text_in_rect((EdRect){ sw.x + sw.w + 6.0f, box.y, box.w - sw.w - 12.0f, box.h },
                          hx, strlen(hx), ED_FONT_MONO, ED_COL_TEXT_SECONDARY, -1, false, false);
    }
    if (hov) g_ui.cursor_hint = ED_CURSOR_HAND;

    if (is_open) {
        float pw = 232.0f, ph = 308.0f;
        float py = (box.y + box.h + 4.0f + ph <= g_ui.h_pt - 4.0f)
                 ? (box.y + box.h + 4.0f) : (box.y - ph - 4.0f);
        if (ed_ui_popup_begin("##cp_pop", (EdRect){ box.x, py, pw, ph })) {
            EdRect outer = cur_lf()->outer;
            bool changed = false;

            /* 2D SV square */
            EdRect sv = ed_ui_next_rect(136.0f);
            EdPrim svp = {0};
            svp.rect[0] = sv.x; svp.rect[1] = sv.y; svp.rect[2] = sv.w; svp.rect[3] = sv.h;
            svp.p[0] = g_ui.cp.h; svp.p[1] = 0.0f; svp.p[2] = 4.0f;
            svp.col1 = ED_COL_BORDER; svp.border = hairline(); svp.kind = ED_PRIM_HSV;
            emit_prim(svp);

            uint64_t sv_id = make_sub_id(id, 0xC01u);
            if (rect_hovered(sv) && (g_ui.in.pressed & ED_MB_LEFT) && g_ui.active_id == 0) {
                g_ui.active_id = sv_id; g_ui.drag_owner = ED_OWNER_UI;
            }
            if (g_ui.active_id == sv_id) {
                g_ui.cp.s = clampf((g_ui.in.mx - sv.x) / fmaxf(sv.w, 1.0f), 0.0f, 1.0f);
                g_ui.cp.v = clampf(1.0f - (g_ui.in.my - sv.y) / fmaxf(sv.h, 1.0f), 0.0f, 1.0f);
                changed = true;
                if (g_ui.in.released & ED_MB_LEFT) g_ui.active_id = 0;
            }
            EdVec2 svc = { sv.x + g_ui.cp.s * sv.w, sv.y + (1.0f - g_ui.cp.v) * sv.h };
            ed_ui_draw_circle(svc, 5.5f, 0u, 0xCC000000u, 2.0f);
            ed_ui_draw_circle(svc, 4.5f, 0u, 0xFFFFFFFFu, 1.4f);

            /* Hue bar */
            EdRect hb = ed_ui_next_rect(12.0f);
            EdPrim hp = {0};
            hp.rect[0] = hb.x; hp.rect[1] = hb.y; hp.rect[2] = hb.w; hp.rect[3] = hb.h;
            hp.p[1] = 1.0f; hp.p[2] = 6.0f;
            hp.col1 = ED_COL_BORDER; hp.border = hairline(); hp.kind = ED_PRIM_HSV;
            emit_prim(hp);
            uint64_t h_id = make_sub_id(id, 0xC02u);
            if (rect_hovered(hb) && (g_ui.in.pressed & ED_MB_LEFT) && g_ui.active_id == 0) {
                g_ui.active_id = h_id; g_ui.drag_owner = ED_OWNER_UI;
            }
            if (g_ui.active_id == h_id) {
                g_ui.cp.h = clampf((g_ui.in.mx - hb.x) / fmaxf(hb.w, 1.0f), 0.0f, 1.0f);
                changed = true;
                if (g_ui.in.released & ED_MB_LEFT) g_ui.active_id = 0;
            }
            ed_ui_draw_circle((EdVec2){ hb.x + g_ui.cp.h * hb.w, hb.y + hb.h * 0.5f },
                              6.0f, 0u, 0xFFFFFFFFu, 1.8f);

            /* Alpha bar */
            EdRect ab = ed_ui_next_rect(12.0f);
            float cr, cg, cb;
            hsv_to_rgb(g_ui.cp.h, g_ui.cp.s, g_ui.cp.v, &cr, &cg, &cb);
            EdPrim ap = {0};
            ap.rect[0] = ab.x; ap.rect[1] = ab.y; ap.rect[2] = ab.w; ap.rect[3] = ab.h;
            ap.p[1] = 2.0f; ap.p[2] = 6.0f;
            ap.col0 = pack_srgb_rgba(cr, cg, cb, 1.0f);
            ap.col1 = ED_COL_BORDER; ap.border = hairline(); ap.kind = ED_PRIM_HSV;
            emit_prim(ap);
            uint64_t a_id = make_sub_id(id, 0xC03u);
            if (rect_hovered(ab) && (g_ui.in.pressed & ED_MB_LEFT) && g_ui.active_id == 0) {
                g_ui.active_id = a_id; g_ui.drag_owner = ED_OWNER_UI;
            }
            if (g_ui.active_id == a_id) {
                g_ui.cp.a = clampf((g_ui.in.mx - ab.x) / fmaxf(ab.w, 1.0f), 0.0f, 1.0f);
                changed = true;
                if (g_ui.in.released & ED_MB_LEFT) g_ui.active_id = 0;
            }
            ed_ui_draw_circle((EdVec2){ ab.x + g_ui.cp.a * ab.w, ab.y + ab.h * 0.5f },
                              6.0f, 0u, 0xFFFFFFFFu, 1.8f);

            /* Mode toggle + Hex input */
            float mw[3] = { 0.25f, 0.25f, 0.50f };
            ed_ui_row_begin(3, mw);
            if (ed_ui_chip("HSV", !g_ui.cp.mode_rgb)) g_ui.cp.mode_rgb = false;
            if (ed_ui_chip("RGB", g_ui.cp.mode_rgb))  g_ui.cp.mode_rgb = true;
            if (ed_ui_input_text("##hex", g_ui.cp.hex, sizeof(g_ui.cp.hex), "#RRGGBB")) {
                float hr, hg, hb_;
                if (parse_hex_rgb(g_ui.cp.hex, &hr, &hg, &hb_)) {
                    rgb_to_hsv(hr, hg, hb_, &g_ui.cp.h, &g_ui.cp.s, &g_ui.cp.v);
                    changed = true;
                }
            }
            ed_ui_row_end();

            /* 4 numeric sliders */
            if (!g_ui.cp.mode_rgb) {
                float hd = g_ui.cp.h * 360.0f;
                if (ed_ui_slider_f32("Hue", &hd, 0.0f, 360.0f, "%.0f", 0.0f) & ED_EDIT_CHANGED) {
                    g_ui.cp.h = hd / 360.0f; changed = true;
                }
                if (ed_ui_slider_f32("Sat", &g_ui.cp.s, 0.0f, 1.0f, "%.2f", 1.0f) & ED_EDIT_CHANGED) changed = true;
                if (ed_ui_slider_f32("Val", &g_ui.cp.v, 0.0f, 1.0f, "%.2f", 1.0f) & ED_EDIT_CHANGED) changed = true;
            } else {
                float rr = cr, rg = cg, rb = cb;
                bool rc = false;
                if (ed_ui_slider_f32("Red",   &rr, 0.0f, 1.0f, "%.3f", 1.0f) & ED_EDIT_CHANGED) rc = true;
                if (ed_ui_slider_f32("Green", &rg, 0.0f, 1.0f, "%.3f", 1.0f) & ED_EDIT_CHANGED) rc = true;
                if (ed_ui_slider_f32("Blue",  &rb, 0.0f, 1.0f, "%.3f", 1.0f) & ED_EDIT_CHANGED) rc = true;
                if (rc) { rgb_to_hsv(rr, rg, rb, &g_ui.cp.h, &g_ui.cp.s, &g_ui.cp.v); changed = true; }
            }
            if (ed_ui_slider_f32("Alpha", &g_ui.cp.a, 0.0f, 1.0f, "%.2f", 1.0f) & ED_EDIT_CHANGED) changed = true;

            if (changed) {
                cp_write_rgba(rgba, is_linear);
                if (g_ui.te.id != make_id_str("##hex")) cp_sync_hex();
                g_ui.cp.dirty = true;
                res |= ED_EDIT_CHANGED;
            }

            if (ed_ui_key_pressed(&g_ui.in, ED_KEY_ESC) && g_ui.te.id == 0) {
                memcpy(rgba, g_ui.cp.orig, sizeof(float) * 4);
                g_ui.cp.id = 0;
                res |= ED_EDIT_CANCELLED;
            } else if (g_ui.frame_idx > g_ui.cp_open_frame &&
                       (g_ui.in.pressed & ED_MB_LEFT) &&
                       !ed_ui_rect_contains(outer, g_ui.in.mx, g_ui.in.my) &&
                       !ed_ui_rect_contains(box, g_ui.in.mx, g_ui.in.my) &&
                       g_ui.active_id == 0) {
                if (g_ui.cp.dirty) res |= ED_EDIT_COMMITTED;
                g_ui.cp.id = 0;
            }
            ed_ui_popup_end();
        }
    }
    return res;
}

static uint32_t ramp_stop_srgb(const float c[4], bool is_hdr) {
    float r = c[0], g = c[1], b = c[2];
    if (is_hdr) {
        float mx = fmaxf(1.0f, fmaxf(r, fmaxf(g, b)));
        r = lin_to_srgb(r / mx);
        g = lin_to_srgb(g / mx);
        b = lin_to_srgb(b / mx);
    }
    return pack_srgb_rgba(r, g, b, c[3]);
}

uint32_t ed_ui_color_ramp4(const char *id, float stops_rgba[4][4], float stops_t[4],
                           int *sel_stop, bool is_hdr) {
    if (!stops_rgba || !stops_t) return ED_EDIT_NONE;
    uint64_t base = make_id_str(id ? id : "##ramp4");
    ed_ui_push_id_u64(base);

    int sel = sel_stop ? clampi(*sel_stop, 0, 3) : 0;
    uint32_t res = ED_EDIT_NONE;

    EdRect r = ed_ui_next_rect(30.0f);
    audit_register_rect(r, false);
    EdRect bar = { r.x + 4.0f, r.y, fmaxf(16.0f, r.w - 8.0f), 18.0f };

    /* Sort 4 stop indices by t for rendering */
    int ord[4] = { 0, 1, 2, 3 };
    for (int i = 0; i < 3; ++i) {
        for (int j = i + 1; j < 4; ++j) {
            if (stops_t[ord[j]] < stops_t[ord[i]]) { int tmp = ord[i]; ord[i] = ord[j]; ord[j] = tmp; }
        }
    }

    draw_rect_ex(bar, 3.0f, 3.0f, 3.0f, 3.0f, 0u, 0u, 0.0f, ED_PF_CHECKER, 0);
    ed_ui_push_clip(bar);
    float t0 = clampf(stops_t[ord[0]], 0.0f, 1.0f);
    uint32_t c0 = ramp_stop_srgb(stops_rgba[ord[0]], is_hdr);
    if (t0 > 0.001f) {
        ed_ui_draw_rect((EdRect){ bar.x, bar.y, bar.w * t0, bar.h }, 0.0f, c0, 0u, 0.0f);
    }
    for (int i = 0; i < 3; ++i) {
        float ta = clampf(stops_t[ord[i]], 0.0f, 1.0f);
        float tb = clampf(stops_t[ord[i + 1]], 0.0f, 1.0f);
        if (tb - ta <= 0.0005f) continue;
        uint32_t ca = ramp_stop_srgb(stops_rgba[ord[i]], is_hdr);
        uint32_t cb = ramp_stop_srgb(stops_rgba[ord[i + 1]], is_hdr);
        draw_rect_ex((EdRect){ bar.x + bar.w * ta, bar.y, bar.w * (tb - ta) + 0.5f, bar.h },
                     0.0f, 0.0f, 0.0f, 0.0f, ca, cb, 0.0f, ED_PF_GRAD_H, 0);
    }
    float t3 = clampf(stops_t[ord[3]], 0.0f, 1.0f);
    if (t3 < 0.999f) {
        uint32_t c3 = ramp_stop_srgb(stops_rgba[ord[3]], is_hdr);
        ed_ui_draw_rect((EdRect){ bar.x + bar.w * t3, bar.y, bar.w * (1.0f - t3), bar.h }, 0.0f, c3, 0u, 0.0f);
    }
    ed_ui_pop_clip();
    ed_ui_draw_rect(bar, 3.0f, 0u, ED_COL_BORDER, hairline());

    /* 4 draggable stop handles */
    for (int i = 0; i < 4; ++i) {
        float tx = bar.x + clampf(stops_t[i], 0.0f, 1.0f) * bar.w;
        float ty = bar.y + bar.h + 5.0f;
        EdRect hit = { tx - 6.0f, ty - 6.0f, 12.0f, 12.0f };
        uint64_t sid = make_sub_id(base, (uint32_t)(0x50 + i));
        bool hov = rect_hovered(hit) && (g_ui.active_id == 0 || g_ui.active_id == sid);
        if (hov && (g_ui.in.pressed & ED_MB_LEFT) && g_ui.active_id == 0) {
            sel = i;
            if (sel_stop) *sel_stop = i;
            g_ui.active_id = sid;
            g_ui.drag_owner = ED_OWNER_UI;
            g_ui.drag_start_val = stops_t[i];
            res |= ED_EDIT_STARTED;
        }
        bool act = (g_ui.active_id == sid);
        if (act) {
            if (ed_ui_key_pressed(&g_ui.in, ED_KEY_ESC)) {
                stops_t[i] = g_ui.drag_start_val;
                g_ui.active_id = 0;
                res |= ED_EDIT_CANCELLED;
            } else {
                float fine = (g_ui.in.mods & ED_MOD_SHIFT) ? 0.1f : 1.0f;
                float nt = (g_ui.in.mods & ED_MOD_SHIFT)
                         ? clampf(stops_t[i] + (g_ui.in.dx / fmaxf(bar.w, 1.0f)) * fine, 0.0f, 1.0f)
                         : clampf((g_ui.in.mx - bar.x) / fmaxf(bar.w, 1.0f), 0.0f, 1.0f);
                if (nt != stops_t[i]) { stops_t[i] = nt; res |= ED_EDIT_CHANGED; }
                if (g_ui.in.released & ED_MB_LEFT) { g_ui.active_id = 0; res |= ED_EDIT_COMMITTED; }
            }
        }
        uint32_t sc = ramp_stop_srgb(stops_rgba[i], is_hdr) | 0xFF000000u;
        uint32_t sb = (i == sel) ? ED_COL_GOLD : (hov ? 0xFFFFFFFFu : 0xAA000000u);
        ed_ui_draw_diamond((EdVec2){ tx, ty }, (i == sel) ? 5.5f : 4.5f, sc, sb, (i == sel) ? 1.5f : 1.0f);
        if (hov || act) g_ui.cursor_hint = ED_CURSOR_RESIZE_EW;
    }

    /* Selected stop editor row */
    if (is_hdr) {
        float w3[3] = { 0.44f, 0.28f, 0.28f };
        ed_ui_row_begin(3, w3);
        float *sc = stops_rgba[sel];
        float inten = fmaxf(1.0f, fmaxf(sc[0], fmaxf(sc[1], sc[2])));
        float norm[4] = { sc[0] / inten, sc[1] / inten, sc[2] / inten, sc[3] };
        uint32_t cr = ed_ui_color_edit("##stop_col", norm, true);
        if (cr & (ED_EDIT_CHANGED | ED_EDIT_CANCELLED)) {
            sc[0] = norm[0] * inten; sc[1] = norm[1] * inten; sc[2] = norm[2] * inten; sc[3] = norm[3];
        }
        res |= cr;
        res |= ed_ui_drag_f32("##stop_t", &stops_t[sel], 0.005f, 0.0f, 1.0f, "t %.2f", (float)sel / 3.0f);
        float new_i = inten;
        uint32_t ir = ed_ui_drag_f32("##stop_hdr", &new_i, 0.05f, 0.0f, 32.0f, "\xC3\x97%.1f", 1.0f);
        if (ir & ED_EDIT_CHANGED) {
            float ratio = (inten > 1e-5f) ? (new_i / inten) : new_i;
            sc[0] *= ratio; sc[1] *= ratio; sc[2] *= ratio;
        }
        res |= ir;
        ed_ui_row_end();
    } else {
        float w2[2] = { 0.62f, 0.38f };
        ed_ui_row_begin(2, w2);
        res |= ed_ui_color_edit("##stop_col", stops_rgba[sel], false);
        res |= ed_ui_drag_f32("##stop_t", &stops_t[sel], 0.005f, 0.0f, 1.0f, "t %.2f", (float)sel / 3.0f);
        ed_ui_row_end();
    }

    ed_ui_pop_id();
    return res;
}

/* -------------------------------------------------------------------------- */
/* 14. Virtualized List, Tree Node, Sparkline, Barchart & 2D Canvas           */
/* -------------------------------------------------------------------------- */

EdListRange ed_ui_list_begin(const char *id, int total_rows, float row_h, float view_h) {
    float rh = row_h > 4.0f ? row_h : ED_UI_ROW_H;
    float vh = view_h > 0.0f ? view_h : fmaxf(rh * 3.0f, ed_ui_avail_rect().h);
    EdRect r = ed_ui_next_rect(vh);
    int n = total_rows > 0 ? total_rows : 0;

    if (g_ui.layout_depth >= ED_LAYOUT_STACK_CAP || r.w <= 1.0f || r.h <= 1.0f) {
        return (EdListRange){ 0, 0 };
    }

    uint64_t lid = make_id_str(id ? id : "##list");
    ed_ui_draw_rect(r, ED_UI_RAD_CTRL, ED_COL_INPUT_WELL, ED_COL_BORDER_SUBTLE, hairline());

    float total_h = (float)n * rh;
    EdScrollSlot *sc = scroll_slot(lid);
    sc->content_h = total_h;
    apply_wheel_scroll(r, r.h, total_h, sc);
    bool has_sb = (total_h > r.h + 0.5f);

    int32_t first = (n > 0) ? clampi((int)floorf(sc->y / rh), 0, n) : 0;
    int32_t vis   = (int)ceilf(r.h / rh) + 1;
    int32_t last  = clampi(first + vis, first, n);

    EdLayoutFrame *lf = &g_ui.layout_stack[g_ui.layout_depth++];
    memset(lf, 0, sizeof(*lf));
    lf->kind = ED_LF_LIST;
    lf->id = lid;
    lf->outer = r;
    lf->body = (EdRect){ r.x + 1.0f, r.y + 1.0f, fmaxf(0.0f, r.w - 2.0f), fmaxf(0.0f, r.h - 2.0f) };
    lf->pad_x = 2.0f;
    lf->pad_y = 0.0f;
    lf->gap_y = 0.0f;
    lf->content_x = lf->body.x + 2.0f;
    lf->content_w = fmaxf(0.0f, lf->body.w - 4.0f - (has_sb ? 6.0f : 0.0f));
    lf->cursor_x = lf->content_x;
    lf->start_y  = lf->body.y + (float)first * rh - sc->y;
    lf->cursor_y = lf->start_y;
    lf->max_y    = lf->start_y;
    lf->scroll_y = sc->y;
    lf->list_total_h = total_h;
    lf->scrollable = true;
    lf->has_scrollbar = has_sb;
    lf->prev_layer = g_ui.layer;
    lf->saved_clip_depth = g_ui.clip_depth;
    lf->saved_id_depth = g_ui.id_depth;

    ed_ui_push_id_u64(lid);
    ed_ui_push_clip(lf->body);
    return (EdListRange){ first, last };
}

void ed_ui_list_end(void) {
    if (g_ui.layout_depth <= 1) return;
    EdLayoutFrame *lf = cur_lf();
    if (lf->kind != ED_LF_LIST) return;
    if (lf->in_row) ed_ui_row_end();

    g_ui.clip_depth = lf->saved_clip_depth;
    if (lf->has_scrollbar) {
        EdScrollSlot *sc = scroll_slot(lf->id);
        EdRect track = { lf->outer.x + lf->outer.w - 6.0f, lf->outer.y + 3.0f,
                         4.0f, fmaxf(0.0f, lf->outer.h - 6.0f) };
        draw_scrollbar_v(make_sub_id(lf->id, 0x15B1u), track, lf->outer.h, lf->list_total_h, sc);
    }
    g_ui.id_depth = lf->saved_id_depth;
    g_ui.layer = lf->prev_layer;
    g_ui.layout_depth--;
}

bool ed_ui_tree_node(uint64_t id, int depth, const char *label, const char *badge,
                     bool leaf, bool *selected) {
    uint64_t uid = make_id_u64(id);
    uint8_t *open = bool_slot(uid, depth == 0);
    EdRect r = ed_ui_next_rect(20.0f);
    float indent = (float)clampi(depth, 0, 12) * 14.0f;

    /* Subtle vertical hierarchy guide lines */
    for (int d = 0; d < depth && d < 12; ++d) {
        float gx = snap(r.x + (float)d * 14.0f + 7.0f);
        ed_ui_draw_line((EdVec2){ gx, r.y }, (EdVec2){ gx, r.y + r.h },
                        hairline(), ED_COL_BORDER_SUBTLE, false);
    }

    EdRect chev_r = { r.x + indent, r.y, 16.0f, r.h };
    bool hov = rect_hovered(r) && (g_ui.active_id == 0 || g_ui.active_id == uid);
    if (hov && (g_ui.in.pressed & ED_MB_LEFT) && g_ui.active_id == 0) {
        if (!leaf && (ed_ui_rect_contains(chev_r, g_ui.in.mx, g_ui.in.my) || g_ui.in.clicks >= 2)) {
            *open = (*open) ? 0u : 1u;
        } else if (selected) {
            *selected = true;
        }
    }

    bool is_sel = selected && *selected;
    if (is_sel) {
        ed_ui_draw_rect(r, 3.0f, ED_COL_ACCENT_DIM, col_mul_alpha(ED_COL_ACCENT, 0.35f), hairline());
    } else if (hov) {
        ed_ui_draw_rect(r, 3.0f, col_mul_alpha(ED_COL_HOVER, 0.7f), 0u, 0.0f);
    }

    if (!leaf) {
        const char *ch = (*open) ? "\xE2\x96\xBE" : "\xE2\x96\xB8";
        draw_text_in_rect(chev_r, ch, 3, ED_FONT_UI_SM,
                          is_sel ? ED_COL_ACCENT_HOVER : ED_COL_TEXT_MUTED, 0, false, false);
    } else {
        draw_text_in_rect(chev_r, "\xE2\x80\xA2", 3, ED_FONT_UI_SM, ED_COL_TEXT_DISABLED, 0, false, false);
    }

    float right_used = 4.0f;
    if (badge && badge[0]) {
        right_used += draw_badge_at(r.x + r.w - 4.0f, r.y + r.h * 0.5f, badge,
                                    ED_COL_RAISED, ED_COL_TEXT_SECONDARY, true) + 4.0f;
    }

    if (label) {
        float lx = r.x + indent + 16.0f;
        draw_text_in_rect((EdRect){ lx, r.y, fmaxf(0.0f, r.x + r.w - right_used - lx), r.h },
                          label, label_vis_len(label), ED_FONT_UI,
                          is_sel ? ED_COL_TEXT_PRIMARY : ED_COL_TEXT_SECONDARY, -1, true, false);
    }
    record_item(uid, r, hov, false);
    return !leaf && ((*open) != 0u);
}

void ed_ui_sparkline(const char *label, const float *vals, int n, int head,
                     float mn, float mx, float ref_a, float ref_b) {
    EdRect r = ed_ui_next_rect(54.0f);
    audit_register_rect(r, false);
    ed_ui_draw_rect(r, ED_UI_RAD_CTRL, ED_COL_INPUT_WELL, ED_COL_BORDER_SUBTLE, hairline());

    float hdr_h = 16.0f;
    EdRect plot = { r.x + 4.0f, r.y + hdr_h, fmaxf(4.0f, r.w - 8.0f), fmaxf(8.0f, r.h - hdr_h - 4.0f) };
    float span = (mx > mn) ? (mx - mn) : 1.0f;

    /* Reference hairlines (e.g. 8.33 ms = 120 Hz, 16.67 ms = 60 Hz) */
    ed_ui_push_clip(plot);
    if (isfinite(ref_a) && ref_a > mn && ref_a < mx) {
        float y = snap(plot.y + plot.h * (1.0f - (ref_a - mn) / span));
        ed_ui_draw_line((EdVec2){ plot.x, y }, (EdVec2){ plot.x + plot.w, y },
                        hairline(), col_mul_alpha(ED_COL_OK, 0.55f), true);
    }
    if (isfinite(ref_b) && ref_b > mn && ref_b < mx) {
        float y = snap(plot.y + plot.h * (1.0f - (ref_b - mn) / span));
        ed_ui_draw_line((EdVec2){ plot.x, y }, (EdVec2){ plot.x + plot.w, y },
                        hairline(), col_mul_alpha(ED_COL_ERR, 0.55f), true);
    }

    float latest = 0.0f;
    int hover_i = -1;
    if (vals && n >= 2) {
        int h = ((head % n) + n) % n;
        latest = vals[(h + n - 1) % n];
        float dx = plot.w / (float)(n - 1);
        EdVec2 prev = {0};
        for (int i = 0; i < n; ++i) {
            float v = vals[(h + i) % n];
            if (!isfinite(v)) v = mn;
            float t = clampf((v - mn) / span, 0.0f, 1.0f);
            EdVec2 pt = { plot.x + (float)i * dx, plot.y + plot.h * (1.0f - t) };
            if (i > 0) {
                uint32_t lc = (isfinite(ref_b) && ref_b > mn && v > ref_b) ? ED_COL_ERR
                            : (isfinite(ref_a) && ref_a > mn && v > ref_a) ? ED_COL_WARN
                            : ED_COL_ACCENT;
                ed_ui_draw_line(prev, pt, 1.25f, lc, false);
            }
            prev = pt;
        }
        if (rect_hovered(plot)) {
            hover_i = clampi((int)lrintf((g_ui.in.mx - plot.x) / fmaxf(dx, 1e-4f)), 0, n - 1);
            float hv = vals[(h + hover_i) % n];
            float hx = plot.x + (float)hover_i * dx;
            float hy = plot.y + plot.h * (1.0f - clampf((hv - mn) / span, 0.0f, 1.0f));
            ed_ui_draw_line((EdVec2){ hx, plot.y }, (EdVec2){ hx, plot.y + plot.h },
                            hairline(), ED_COL_BORDER_STRONG, false);
            ed_ui_draw_circle((EdVec2){ hx, hy }, 2.5f, ED_COL_TEXT_PRIMARY, 0u, 0.0f);
            latest = hv;
        }
    }
    ed_ui_pop_clip();

    size_t vlen = label_vis_len(label);
    if (vlen > 0) {
        draw_text_in_rect((EdRect){ r.x + 6.0f, r.y + 1.0f, fmaxf(0.0f, r.w - 76.0f), hdr_h },
                          label, vlen, ED_FONT_UI_SM, ED_COL_TEXT_SECONDARY, -1, true, true);
    }
    if (vals && n > 0 && isfinite(latest)) {
        char vb[24];
        snprintf(vb, sizeof(vb), "%.2f", (double)latest);
        uint32_t vc = (isfinite(ref_a) && ref_a > mn && latest > ref_a) ? ED_COL_WARN : ED_COL_TEXT_PRIMARY;
        draw_text_in_rect((EdRect){ r.x + r.w - 68.0f, r.y + 1.0f, 62.0f, hdr_h },
                          vb, strlen(vb), ED_FONT_MONO, vc, 1, false, false);
    }
}

void ed_ui_barchart(const char *label, const float *vals, int n, float mx, uint32_t col) {
    EdRect r = ed_ui_next_rect(48.0f);
    audit_register_rect(r, false);
    ed_ui_draw_rect(r, ED_UI_RAD_CTRL, ED_COL_INPUT_WELL, ED_COL_BORDER_SUBTLE, hairline());

    float hdr_h = 15.0f;
    EdRect plot = { r.x + 4.0f, r.y + hdr_h, fmaxf(4.0f, r.w - 8.0f), fmaxf(6.0f, r.h - hdr_h - 4.0f) };
    float top = (mx > 1e-6f) ? mx : 1.0f;
    uint32_t bc = col ? col : ED_COL_ACCENT;
    float shown = -1.0f;

    if (vals && n > 0) {
        float gap = (n <= 32) ? 2.0f : 0.5f;
        float bw = fmaxf(1.0f, (plot.w - gap * (float)(n - 1)) / (float)n);
        for (int i = 0; i < n; ++i) {
            float v = isfinite(vals[i]) ? fmaxf(0.0f, vals[i]) : 0.0f;
            float bh = plot.h * clampf(v / top, 0.0f, 1.0f);
            EdRect br = { plot.x + (float)i * (bw + gap), plot.y + plot.h - bh, bw, bh };
            bool ih = rect_hovered((EdRect){ br.x, plot.y, bw, plot.h });
            if (ih) shown = v;
            if (bh > 0.5f) {
                draw_rect_ex(br, 1.5f, 1.5f, 0.0f, 0.0f,
                             ih ? ED_COL_ACCENT_HOVER : bc, 0u, 0.0f, ED_PF_NONE, 0);
            }
        }
    }
    size_t vlen = label_vis_len(label);
    if (vlen > 0) {
        draw_text_in_rect((EdRect){ r.x + 6.0f, r.y + 1.0f, fmaxf(0.0f, r.w - 66.0f), hdr_h },
                          label, vlen, ED_FONT_UI_SM, ED_COL_TEXT_SECONDARY, -1, true, true);
    }
    if (shown >= 0.0f) {
        char vb[24];
        snprintf(vb, sizeof(vb), "%.2f", (double)shown);
        draw_text_in_rect((EdRect){ r.x + r.w - 60.0f, r.y + 1.0f, 54.0f, hdr_h },
                          vb, strlen(vb), ED_FONT_MONO, ED_COL_TEXT_PRIMARY, 1, false, false);
    }
}

EdVec2 ed_ui_canvas_to_pt(const EdCanvas *c, EdVec2 data) {
    if (!c) return data;
    float zx = (fabsf(c->zoom.x) > 1e-5f) ? c->zoom.x : 1.0f;
    float zy = (fabsf(c->zoom.y) > 1e-5f) ? c->zoom.y : 1.0f;
    return (EdVec2){ c->rect.x + (data.x - c->pan.x) * zx,
                     c->rect.y + (data.y - c->pan.y) * zy };
}

EdVec2 ed_ui_canvas_from_pt(const EdCanvas *c, EdVec2 pt) {
    if (!c) return pt;
    float zx = (fabsf(c->zoom.x) > 1e-5f) ? c->zoom.x : 1.0f;
    float zy = (fabsf(c->zoom.y) > 1e-5f) ? c->zoom.y : 1.0f;
    return (EdVec2){ c->pan.x + (pt.x - c->rect.x) / zx,
                     c->pan.y + (pt.y - c->rect.y) / zy };
}

bool ed_ui_canvas_begin(const char *id, EdRect r, EdCanvas *c) {
    if (!c) return false;
    r = snap_rect(r);
    if (r.w <= 2.0f || r.h <= 2.0f) return false;
    if (fabsf(c->zoom.x) < 1e-5f) c->zoom.x = 1.0f;
    if (fabsf(c->zoom.y) < 1e-5f) c->zoom.y = 1.0f;
    c->rect = r;

    uint64_t cid = make_id_str(id ? id : "##canvas");
    uint64_t pan_id = make_sub_id(cid, 0x9A4u);
    uint64_t mq_id  = make_sub_id(cid, 0x4A9u);

    ed_ui_draw_rect(r, ED_UI_RAD_CTRL, ED_COL_CANVAS_BG, ED_COL_BORDER, hairline());

    bool hov = rect_hovered(r);
    c->hovered = hov;
    if (hov) g_ui.want_mouse = true;

    /* Pan: MMB or Opt+LMB */
    bool pan_press = (g_ui.in.pressed & ED_MB_MIDDLE) ||
                     ((g_ui.in.pressed & ED_MB_LEFT) && (g_ui.in.mods & ED_MOD_OPT));
    if (hov && pan_press && g_ui.active_id == 0) {
        g_ui.active_id = pan_id;
        g_ui.drag_owner = ED_OWNER_UI;
    }
    c->panning = (g_ui.active_id == pan_id);
    if (c->panning) {
        c->pan.x -= g_ui.in.dx / c->zoom.x;
        c->pan.y -= g_ui.in.dy / c->zoom.y;
        g_ui.cursor_hint = ED_CURSOR_HAND;
        if (!(g_ui.in.buttons & (ED_MB_MIDDLE | ED_MB_LEFT))) {
            g_ui.active_id = 0;
            c->panning = false;
        }
    }

    /* Zoom / trackpad pan */
    if (hov && g_ui.active_id == 0) {
        EdVec2 mpt = { g_ui.in.mx, g_ui.in.my };
        float zf = 1.0f;
        if (fabsf(g_ui.in.magnify) > 1e-4f) {
            zf *= expf(g_ui.in.magnify);
        } else if (g_ui.in.precise_scroll && !(g_ui.in.mods & (ED_MOD_CMD | ED_MOD_OPT))) {
            c->pan.x -= g_ui.in.scroll_x / c->zoom.x;
            c->pan.y -= g_ui.in.scroll_y / c->zoom.y;
        } else if (fabsf(g_ui.in.scroll_y) > 1e-4f) {
            float s = g_ui.in.precise_scroll ? 0.01f : 0.12f;
            zf *= expf(g_ui.in.scroll_y * s);
        }
        if (fabsf(zf - 1.0f) > 1e-4f) {
            EdVec2 before = ed_ui_canvas_from_pt(c, mpt);
            float sx = c->zoom.x < 0.0f ? -1.0f : 1.0f;
            float sy = c->zoom.y < 0.0f ? -1.0f : 1.0f;
            c->zoom.x = sx * clampf(fabsf(c->zoom.x) * zf, 0.001f, 10000.0f);
            if (!(g_ui.in.mods & ED_MOD_SHIFT)) {
                c->zoom.y = sy * clampf(fabsf(c->zoom.y) * zf, 0.001f, 10000.0f);
            }
            c->pan.x = before.x - (mpt.x - r.x) / c->zoom.x;
            c->pan.y = before.y - (mpt.y - r.y) / c->zoom.y;
        }
    }

    g_ui.cv.active = true;
    g_ui.cv.id = cid;
    g_ui.cv.c = c;
    g_ui.cv.key_claimed = false;
    g_ui.cv.saved_clip_depth = g_ui.clip_depth;

    if (hov && (g_ui.in.pressed & ED_MB_LEFT) && !(g_ui.in.mods & ED_MOD_OPT) && g_ui.active_id == 0) {
        g_ui.cv.marquee_armed = true;
        g_ui.cv.marquee_start = (EdVec2){ g_ui.in.mx, g_ui.in.my };
    } else if (g_ui.active_id != mq_id) {
        g_ui.cv.marquee_armed = false;
    }

    ed_ui_push_clip((EdRect){ r.x + 1.0f, r.y + 1.0f, r.w - 2.0f, r.h - 2.0f });
    return true;
}

void ed_ui_canvas_grid(const EdCanvas *c, float step_x, float step_y) {
    if (!c) return;
    EdRect r = c->rect;
    if (step_x > 0.0f && fabsf(c->zoom.x) > 1e-5f) {
        float sx = step_x;
        while (sx * fabsf(c->zoom.x) < 12.0f) sx *= 2.0f;
        while (sx * fabsf(c->zoom.x) > 160.0f) sx *= 0.5f;
        EdVec2 d0 = ed_ui_canvas_from_pt(c, (EdVec2){ r.x, r.y });
        EdVec2 d1 = ed_ui_canvas_from_pt(c, (EdVec2){ r.x + r.w, r.y });
        float lo = fminf(d0.x, d1.x), hi = fmaxf(d0.x, d1.x);
        int64_t i0 = (int64_t)floorf(lo / sx);
        int64_t i1 = (int64_t)ceilf(hi / sx);
        for (int64_t i = i0; i <= i1 && (i - i0) < 256; ++i) {
            float x = snap(ed_ui_canvas_to_pt(c, (EdVec2){ (float)i * sx, 0.0f }).x);
            uint32_t col = (i == 0) ? ED_COL_GRID_AXIS : ((i % 4 == 0) ? ED_COL_GRID_MAJOR : ED_COL_GRID_MINOR);
            ed_ui_draw_line((EdVec2){ x, r.y }, (EdVec2){ x, r.y + r.h }, hairline(), col, false);
        }
    }
    if (step_y > 0.0f && fabsf(c->zoom.y) > 1e-5f) {
        float sy = step_y;
        while (sy * fabsf(c->zoom.y) < 12.0f) sy *= 2.0f;
        while (sy * fabsf(c->zoom.y) > 160.0f) sy *= 0.5f;
        EdVec2 d0 = ed_ui_canvas_from_pt(c, (EdVec2){ r.x, r.y });
        EdVec2 d1 = ed_ui_canvas_from_pt(c, (EdVec2){ r.x, r.y + r.h });
        float lo = fminf(d0.y, d1.y), hi = fmaxf(d0.y, d1.y);
        int64_t i0 = (int64_t)floorf(lo / sy);
        int64_t i1 = (int64_t)ceilf(hi / sy);
        for (int64_t i = i0; i <= i1 && (i - i0) < 256; ++i) {
            float y = snap(ed_ui_canvas_to_pt(c, (EdVec2){ 0.0f, (float)i * sy }).y);
            uint32_t col = (i == 0) ? ED_COL_GRID_AXIS : ((i % 4 == 0) ? ED_COL_GRID_MAJOR : ED_COL_GRID_MINOR);
            ed_ui_draw_line((EdVec2){ r.x, y }, (EdVec2){ r.x + r.w, y }, hairline(), col, false);
        }
    }
}

void ed_ui_canvas_line(const EdCanvas *c, EdVec2 p0, EdVec2 p1, float w_pt, uint32_t col) {
    if (!c) return;
    ed_ui_draw_line(ed_ui_canvas_to_pt(c, p0), ed_ui_canvas_to_pt(c, p1), w_pt, col, false);
}

/* Adaptive cubic -> quadratic Bezier degree reduction (error < 0.25 pt) */
static void emit_cubic_qbez(EdVec2 p0, EdVec2 p1, EdVec2 p2, EdVec2 p3,
                            float w_pt, uint32_t col, int depth) {
    /* Two candidate quadratic control points: 1.5*p1 - 0.5*p0 and 1.5*p2 - 0.5*p3 */
    float q1x = 1.5f * p1.x - 0.5f * p0.x, q1y = 1.5f * p1.y - 0.5f * p0.y;
    float q2x = 1.5f * p2.x - 0.5f * p3.x, q2y = 1.5f * p2.y - 0.5f * p3.y;
    float dx = q2x - q1x, dy = q2y - q1y;
    /* Max deviation of midpoint-averaged quadratic from cubic is sqrt(3)/36 * |q2 - q1| * 2 */
    if (depth >= 4 || (dx * dx + dy * dy) <= 4.0f) {
        draw_qbez(p0, (EdVec2){ 0.5f * (q1x + q2x), 0.5f * (q1y + q2y) }, p3, w_pt, col);
        return;
    }
    EdVec2 p01 = { 0.5f * (p0.x + p1.x), 0.5f * (p0.y + p1.y) };
    EdVec2 p12 = { 0.5f * (p1.x + p2.x), 0.5f * (p1.y + p2.y) };
    EdVec2 p23 = { 0.5f * (p2.x + p3.x), 0.5f * (p2.y + p3.y) };
    EdVec2 p012 = { 0.5f * (p01.x + p12.x), 0.5f * (p01.y + p12.y) };
    EdVec2 p123 = { 0.5f * (p12.x + p23.x), 0.5f * (p12.y + p23.y) };
    EdVec2 mid = { 0.5f * (p012.x + p123.x), 0.5f * (p012.y + p123.y) };
    emit_cubic_qbez(p0, p01, p012, mid, w_pt, col, depth + 1);
    emit_cubic_qbez(mid, p123, p23, p3, w_pt, col, depth + 1);
}

void ed_ui_canvas_cubic(const EdCanvas *c, EdVec2 p0, EdVec2 p1, EdVec2 p2, EdVec2 p3,
                        float w_pt, uint32_t col) {
    if (!c) return;
    emit_cubic_qbez(ed_ui_canvas_to_pt(c, p0), ed_ui_canvas_to_pt(c, p1),
                    ed_ui_canvas_to_pt(c, p2), ed_ui_canvas_to_pt(c, p3),
                    w_pt, col, 0);
}

uint32_t ed_ui_canvas_key(const EdCanvas *c, uint64_t id, EdVec2 *pos,
                          EdKeyGlyph glyph, bool sel, uint32_t col) {
    if (!c || !pos) return ED_EDIT_NONE;
    uint64_t kid = make_id_u64(id);
    EdVec2 pt = ed_ui_canvas_to_pt(c, *pos);
    EdRect hit = { pt.x - 7.0f, pt.y - 7.0f, 14.0f, 14.0f };
    uint32_t res = ED_EDIT_NONE;

    bool interactive = (glyph != ED_KG_LOOP_GHOST);
    bool hov = interactive && rect_hovered(hit) && (g_ui.active_id == 0 || g_ui.active_id == kid);
    if (hov && (g_ui.in.pressed & ED_MB_LEFT) && !(g_ui.in.mods & ED_MOD_OPT) && g_ui.active_id == 0) {
        g_ui.active_id = kid;
        g_ui.drag_owner = ED_OWNER_UI;
        g_ui.drag_start_data = *pos;
        g_ui.cv.key_claimed = true;
        g_ui.cv.marquee_armed = false;
        res |= ED_EDIT_STARTED;
    }
    bool act = (g_ui.active_id == kid);
    if (act) {
        g_ui.cv.key_claimed = true;
        if (ed_ui_key_pressed(&g_ui.in, ED_KEY_ESC)) {
            *pos = g_ui.drag_start_data;
            g_ui.active_id = 0;
            act = false;
            res |= ED_EDIT_CANCELLED;
        } else {
            float fine = (g_ui.in.mods & ED_MOD_SHIFT) ? 0.1f : 1.0f;
            if (fabsf(g_ui.in.dx) > 0.0f || fabsf(g_ui.in.dy) > 0.0f) {
                pos->x += (g_ui.in.dx * fine) / c->zoom.x;
                pos->y += (g_ui.in.dy * fine) / c->zoom.y;
                pt = ed_ui_canvas_to_pt(c, *pos);
                res |= ED_EDIT_CHANGED;
            }
            if (g_ui.in.released & ED_MB_LEFT) {
                g_ui.active_id = 0;
                act = false;
                res |= ED_EDIT_COMMITTED;
            }
        }
    }

    uint32_t fill = col ? col : ED_COL_GOLD;
    if (sel || act) fill = ED_COL_GOLD;
    uint32_t bdr = (sel || act) ? 0xFFFFFFFFu : (hov ? ED_COL_TEXT_PRIMARY : 0xCC0B0D12u);
    float rad = (sel || act || hov) ? 5.5f : 4.5f;
    draw_key_glyph(pt, rad, fill, bdr, (sel || act) ? 1.5f : 1.1f, glyph);
    if (hov || act) g_ui.cursor_hint = ED_CURSOR_HAND;
    record_item(kid, hit, hov, act);
    return res;
}

void ed_ui_canvas_end(void) {
    if (!g_ui.cv.active) return;
    EdCanvas *c = g_ui.cv.c;
    uint64_t mq_id = make_sub_id(g_ui.cv.id, 0x4A9u);

    if (g_ui.cv.marquee_armed && !g_ui.cv.key_claimed && g_ui.active_id == 0) {
        g_ui.active_id = mq_id;
        g_ui.drag_owner = ED_OWNER_UI;
    }
    if (g_ui.active_id == mq_id && c) {
        float x0 = fminf(g_ui.cv.marquee_start.x, g_ui.in.mx);
        float y0 = fminf(g_ui.cv.marquee_start.y, g_ui.in.my);
        float x1 = fmaxf(g_ui.cv.marquee_start.x, g_ui.in.mx);
        float y1 = fmaxf(g_ui.cv.marquee_start.y, g_ui.in.my);
        c->marquee = (EdRect){ x0, y0, x1 - x0, y1 - y0 };
        c->marquee_active = (c->marquee.w > 3.0f || c->marquee.h > 3.0f);
        if (c->marquee_active) {
            ed_ui_draw_rect(c->marquee, 2.0f, ED_COL_ACCENT_SOFT, ED_COL_ACCENT, 1.0f);
        }
        if (!(g_ui.in.buttons & ED_MB_LEFT) || ed_ui_key_pressed(&g_ui.in, ED_KEY_ESC)) {
            g_ui.active_id = 0;
            g_ui.cv.marquee_armed = false;
            c->marquee_active = false;
        }
    } else if (c) {
        c->marquee_active = false;
    }

    g_ui.clip_depth = g_ui.cv.saved_clip_depth;
    g_ui.cv.active = false;
    g_ui.cv.c = NULL;
}

/* -------------------------------------------------------------------------- */
/* 15. Tooltips, Toasts, Cmd+K Command Palette & `?` Shortcut Cheat-Sheet     */
/* -------------------------------------------------------------------------- */

void ed_ui_tooltip(const char *text) {
    if (!text || !text[0]) return;
    if (!g_ui.last_item_hovered && g_ui.hot_id == 0) return;
    uint64_t id = g_ui.last_item_id ? g_ui.last_item_id : g_ui.hot_id;
    if (g_ui.tip_id != id) {
        g_ui.tip_id = id;
        g_ui.tip_timer = 0.0f;
    }
    snprintf(g_ui.tip_text, sizeof(g_ui.tip_text), "%s", text);
    g_ui.tip_requested = true;
}

static void draw_tooltip_overlay(void) {
    if (!g_ui.tip_requested || g_ui.active_id != 0) {
        g_ui.tip_timer = 0.0f;
        return;
    }
    g_ui.tip_timer += g_ui.dt;
    if (g_ui.tip_timer < ED_UI_TOOLTIP_DELAY_S) return;

    float alpha = clampf((g_ui.tip_timer - ED_UI_TOOLTIP_DELAY_S) / 0.10f, 0.0f, 1.0f);
    size_t len = strlen(g_ui.tip_text);
    float tw = measure_text_n(g_ui.tip_text, len, ED_FONT_UI_SM);
    float bw = fminf(tw + 16.0f, g_ui.w_pt - 16.0f);
    float bh = 24.0f;
    float bx = clampf(g_ui.in.mx + 12.0f, 6.0f, fmaxf(6.0f, g_ui.w_pt - bw - 6.0f));
    float by = g_ui.in.my + 18.0f;
    if (by + bh > g_ui.h_pt - 6.0f) by = fmaxf(6.0f, g_ui.in.my - bh - 8.0f);
    EdRect r = snap_rect((EdRect){ bx, by, bw, bh });

    EdUiLayer prev = g_ui.layer;
    uint32_t scd = g_ui.clip_depth;
    g_ui.layer = ED_LAYER_OVERLAY;
    push_clip_raw((EdRect){ 0.0f, 0.0f, g_ui.w_pt, g_ui.h_pt });
    ed_ui_draw_shadow(r, ED_UI_RAD_CTRL + 1.0f, 8.0f, 0.0f, 3.0f, col_mul_alpha(ED_COL_SHADOW, alpha));
    ed_ui_draw_rect(r, ED_UI_RAD_CTRL + 1.0f,
                    col_mul_alpha(ED_COL_RAISED, alpha),
                    col_mul_alpha(ED_COL_BORDER_STRONG, alpha), hairline());
    draw_text_in_rect((EdRect){ r.x + 8.0f, r.y, r.w - 16.0f, r.h },
                      g_ui.tip_text, len, ED_FONT_UI_SM,
                      col_mul_alpha(ED_COL_TEXT_PRIMARY, alpha), -1, true, false);
    g_ui.clip_depth = scd;
    g_ui.layer = prev;
}

void ed_ui_toast_action(EdToastKind kind, const char *msg, const char *btn_label,
                        EdCmdFn fn, void *user, uint32_t arg) {
    if (!msg || !msg[0]) return;
    uint32_t slot = 0;
    float oldest = -1.0f;
    for (uint32_t i = 0; i < ED_TOAST_CAP; ++i) {
        if (!g_ui.toasts[i].alive) { slot = i; break; }
        if (g_ui.toasts[i].age > oldest) { oldest = g_ui.toasts[i].age; slot = i; }
    }
    EdToast *t = &g_ui.toasts[slot];
    memset(t, 0, sizeof(*t));
    t->alive = true;
    t->kind = kind;
    snprintf(t->msg, sizeof(t->msg), "%s", msg);
    if (btn_label && btn_label[0]) snprintf(t->btn, sizeof(t->btn), "%s", btn_label);
    t->fn = fn;
    t->user = user;
    t->arg = arg;
    t->ttl = (btn_label && btn_label[0]) ? 6.0f : 4.0f;
}

void ed_ui_toast(EdToastKind kind, const char *fmt, ...) {
    if (!fmt) return;
    char buf[160];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    ed_ui_toast_action(kind, buf, NULL, NULL, NULL, 0);
}

static void draw_toasts_overlay(void) {
    EdUiLayer prev = g_ui.layer;
    uint32_t scd = g_ui.clip_depth;
    g_ui.layer = ED_LAYER_OVERLAY;
    push_clip_raw((EdRect){ 0.0f, 0.0f, g_ui.w_pt, g_ui.h_pt });

    float y = g_ui.h_pt - ED_UI_STATUSBAR_H - 12.0f;
    for (uint32_t i = 0; i < ED_TOAST_CAP; ++i) {
        EdToast *t = &g_ui.toasts[i];
        if (!t->alive) continue;

        float mw = ed_ui_measure_text(t->msg, ED_FONT_UI);
        float bw_btn = t->btn[0] ? (ed_ui_measure_text(t->btn, ED_FONT_UI_SM) + 16.0f) : 0.0f;
        float w = clampf(mw + bw_btn + 44.0f, 180.0f, fminf(420.0f, g_ui.w_pt - 24.0f));
        float h = 34.0f;
        y -= h;
        EdRect r = snap_rect((EdRect){ g_ui.w_pt - w - 14.0f, y, w, h });
        bool hov = ed_ui_rect_contains(r, g_ui.in.mx, g_ui.in.my);
        if (!hov) t->age += g_ui.dt;
        if (t->age >= t->ttl) { t->alive = false; y += h; continue; }

        float fade_in  = clampf(t->age / 0.14f, 0.0f, 1.0f);
        float fade_out = clampf((t->ttl - t->age) / 0.25f, 0.0f, 1.0f);
        float a = fminf(fade_in, fade_out);
        r.y += (1.0f - fade_in) * 8.0f;

        uint32_t acc = ED_COL_ACCENT;
        if (t->kind == ED_TOAST_OK)   acc = ED_COL_OK;
        if (t->kind == ED_TOAST_WARN) acc = ED_COL_WARN;
        if (t->kind == ED_TOAST_ERR)  acc = ED_COL_ERR;

        ed_ui_draw_shadow(r, ED_UI_RAD_CARD, 12.0f, 0.0f, 4.0f, col_mul_alpha(ED_COL_SHADOW, a));
        draw_rect_ex(r, ED_UI_RAD_CARD, ED_UI_RAD_CARD, ED_UI_RAD_CARD, ED_UI_RAD_CARD,
                     col_mul_alpha(ED_COL_RAISED, a), col_mul_alpha(ED_COL_BORDER_STRONG, a),
                     hairline(), ED_PF_INNER_RIM, 0);
        draw_rect_ex((EdRect){ r.x + 1.0f, r.y + 5.0f, 3.0f, r.h - 10.0f },
                     1.5f, 1.5f, 1.5f, 1.5f, col_mul_alpha(acc, a), 0u, 0.0f, ED_PF_NONE, 0);

        float rx = r.x + r.w - 24.0f;
        EdRect xr = { rx, r.y + 8.0f, 18.0f, 18.0f };
        if (ed_ui_rect_contains(xr, g_ui.in.mx, g_ui.in.my) && (g_ui.in.pressed & ED_MB_LEFT)) {
            t->alive = false;
            g_ui.want_mouse = true;
        }
        draw_text_in_rect(xr, "\xE2\x9C\x95", 3, ED_FONT_UI_SM,
                          col_mul_alpha(ED_COL_TEXT_MUTED, a), 0, false, false);

        if (t->btn[0]) {
            EdRect br = { rx - bw_btn - 4.0f, r.y + 6.0f, bw_btn, 22.0f };
            bool bh = ed_ui_rect_contains(br, g_ui.in.mx, g_ui.in.my);
            ed_ui_draw_rect(br, ED_UI_RAD_CTRL,
                            col_mul_alpha(bh ? ED_COL_ACCENT_DIM : ED_COL_SURFACE, a),
                            col_mul_alpha(acc, a * 0.6f), hairline());
            draw_text_in_rect(br, t->btn, strlen(t->btn), ED_FONT_UI_SM,
                              col_mul_alpha(acc, a), 0, false, false);
            if (bh && (g_ui.in.pressed & ED_MB_LEFT)) {
                if (t->fn) t->fn(t->user, t->arg);
                t->alive = false;
                g_ui.want_mouse = true;
            }
            rx = br.x - 4.0f;
        }

        draw_text_in_rect((EdRect){ r.x + 12.0f, r.y, fmaxf(0.0f, rx - (r.x + 12.0f)), r.h },
                          t->msg, strlen(t->msg), ED_FONT_UI,
                          col_mul_alpha(ED_COL_TEXT_PRIMARY, a), -1, true, false);
        if (hov) g_ui.want_mouse = true;
        y -= 6.0f;
    }

    g_ui.clip_depth = scd;
    g_ui.layer = prev;
}

/* Subsequence fuzzy score: +16 prefix, +12 boundary, +8 consecutive, -1 gap */
static bool fuzzy_score(const char *query, const char *text, int *out_score) {
    if (!query || !query[0]) { *out_score = 0; return true; }
    if (!text || !text[0]) return false;
    int score = 0;
    int last_match = -2;
    const char *q = query;
    for (int i = 0; text[i] != '\0' && *q != '\0'; ++i) {
        if (*q == ' ') { q++; i--; continue; }
        char tc = (char)tolower((unsigned char)text[i]);
        char qc = (char)tolower((unsigned char)*q);
        if (tc == qc) {
            if (i == 0) score += 16;
            else {
                char pc = text[i - 1];
                bool bnd = (pc == ' ' || pc == '/' || pc == ':' || pc == '_' ||
                            pc == '-' || pc == '.' ||
                            (islower((unsigned char)pc) && isupper((unsigned char)text[i])));
                if (bnd) score += 12;
            }
            if (last_match == i - 1) score += 8;
            else if (last_match >= 0) score -= (i - last_match - 1);
            last_match = i;
            q++;
        }
    }
    while (*q == ' ') q++;
    if (*q != '\0') return false;
    *out_score = score;
    return true;
}

typedef struct EdPalMatch {
    uint32_t idx;
    int      score;
} EdPalMatch;

static int cmp_pal_match(const void *a, const void *b) {
    const EdPalMatch *pa = (const EdPalMatch *)a;
    const EdPalMatch *pb = (const EdPalMatch *)b;
    if (pb->score != pa->score) return pb->score - pa->score;
    return (int)pa->idx - (int)pb->idx;
}

int ed_ui_draw_palette(bool *open, const EdCmdItem *items, uint32_t count, uint8_t active_ws) {
    if (!open || !(*open)) {
        g_ui.pal.was_open = false;
        return -1;
    }

    uint64_t inp_id = make_id_str("##cmd_palette_input");
    if (!g_ui.pal.was_open) {
        g_ui.pal.was_open = true;
        g_ui.pal.query[0] = '\0';
        g_ui.pal.sel = 0;
        g_ui.pal.scroll_y = 0.0f;
        g_ui.te.id = inp_id;
        g_ui.te.cursor = 0;
        g_ui.te.anchor = 0;
        g_ui.te.scroll_x = 0.0f;
        g_ui.te.blink_t = 0.0f;
    }

    g_ui.modal_open = true;
    g_ui.want_mouse = true;
    g_ui.want_kbd = true;
    g_ui.want_text = true;

    EdUiLayer prev_layer = g_ui.layer;
    uint32_t  prev_clip  = g_ui.clip_depth;
    g_ui.layer = ED_LAYER_OVERLAY;
    push_clip_raw((EdRect){ 0.0f, 0.0f, g_ui.w_pt, g_ui.h_pt });

    float pw = fminf(ED_UI_PALETTE_W, fmaxf(260.0f, g_ui.w_pt - 32.0f));
    float ph = fminf(396.0f, fmaxf(180.0f, g_ui.h_pt - 80.0f));
    float px = (g_ui.w_pt - pw) * 0.5f;
    float py = fmaxf(36.0f, g_ui.h_pt * 0.14f);
    EdRect r = snap_rect((EdRect){ px, py, pw, ph });

    if (g_ui.cur_popup_count < ED_UI_MAX_POPUP_RECTS) {
        g_ui.cur_popups[g_ui.cur_popup_count++] = r;
    }

    ed_ui_draw_rect((EdRect){ 0.0f, 0.0f, g_ui.w_pt, g_ui.h_pt }, 0.0f, ED_COL_SCRIM, 0u, 0.0f);
    ed_ui_draw_shadow(r, ED_UI_RAD_MODAL, 24.0f, 0.0f, 14.0f, ED_COL_SHADOW);
    draw_rect_ex(r, ED_UI_RAD_MODAL, ED_UI_RAD_MODAL, ED_UI_RAD_MODAL, ED_UI_RAD_MODAL,
                 ED_COL_SURFACE, ED_COL_BORDER_STRONG, hairline(), ED_PF_INNER_RIM, 0);

    /* Search input */
    EdRect ir = { r.x + 10.0f, r.y + 10.0f, r.w - 20.0f, 30.0f };
    bool enter = false, esc = false;
    if (input_text_at(inp_id, ir, g_ui.pal.query, sizeof(g_ui.pal.query),
                      "Type a command or prefix (> @ / #)\xE2\x80\xA6",
                      ED_FONT_UI, true, &enter, &esc, NULL)) {
        g_ui.pal.sel = 0;
        g_ui.pal.scroll_y = 0.0f;
    }
    ed_ui_draw_line((EdVec2){ r.x, snap(r.y + 48.0f) },
                    (EdVec2){ r.x + r.w, snap(r.y + 48.0f) },
                    hairline(), ED_COL_BORDER_SUBTLE, false);

    /* Parse optional prefix filter: '>', '@', '/', '#' */
    const char *q = g_ui.pal.query;
    char pfx = 0;
    if (q[0] == '>' || q[0] == '@' || q[0] == '/' || q[0] == '#') {
        pfx = q[0];
        q++;
        while (*q == ' ') q++;
    }

    EdPalMatch matches[ED_UI_MAX_CMDS];
    uint32_t mcount = 0;
    uint32_t n = (items && count > 0) ? (count > ED_UI_MAX_CMDS ? ED_UI_MAX_CMDS : count) : 0;
    uint8_t ws_bit = (active_ws < 8u) ? (uint8_t)(1u << active_ws) : 0xFFu;

    for (uint32_t i = 0; i < n; ++i) {
        const EdCmdItem *it = &items[i];
        if (it->ws_mask != 0 && (it->ws_mask & ws_bit) == 0) continue;
        if (pfx != 0 && it->prefix != pfx) continue;
        int sc = 0;
        if (!fuzzy_score(q, it->label, &sc)) {
            char comb[96];
            snprintf(comb, sizeof(comb), "%s %s", it->category, it->label);
            if (!fuzzy_score(q, comb, &sc)) continue;
            sc -= 4;
        }
        int mru = (int)it->mru_rank + (int)g_ui.pal.mru_local[i];
        sc += clampi(mru, 0, 64);
        matches[mcount++] = (EdPalMatch){ i, sc };
    }
    if (mcount > 1) qsort(matches, mcount, sizeof(EdPalMatch), cmp_pal_match);

    if (mcount > 0) {
        g_ui.pal.sel = clampi(g_ui.pal.sel, 0, (int)mcount - 1);
        if (ed_ui_key_pressed(&g_ui.in, ED_KEY_DOWN)) {
            g_ui.pal.sel = (g_ui.pal.sel + 1) % (int)mcount;
        }
        if (ed_ui_key_pressed(&g_ui.in, ED_KEY_UP)) {
            g_ui.pal.sel = (g_ui.pal.sel + (int)mcount - 1) % (int)mcount;
        }
    } else {
        g_ui.pal.sel = 0;
    }

    float foot_h = 26.0f;
    EdRect list_r = { r.x + 6.0f, r.y + 52.0f, r.w - 12.0f, fmaxf(20.0f, r.h - 52.0f - foot_h) };
    float row_h = 28.0f;
    float total_h = (float)mcount * row_h;
    float max_s = fmaxf(0.0f, total_h - list_r.h);

    if (ed_ui_rect_contains(list_r, g_ui.in.mx, g_ui.in.my) && fabsf(g_ui.in.scroll_y) > 0.001f) {
        float step = g_ui.in.precise_scroll ? 1.0f : 28.0f;
        g_ui.pal.scroll_y = clampf(g_ui.pal.scroll_y - g_ui.in.scroll_y * step, 0.0f, max_s);
    }
    if (ed_ui_key_pressed(&g_ui.in, ED_KEY_DOWN) || ed_ui_key_pressed(&g_ui.in, ED_KEY_UP)) {
        float sy0 = (float)g_ui.pal.sel * row_h;
        if (sy0 < g_ui.pal.scroll_y) g_ui.pal.scroll_y = sy0;
        if (sy0 + row_h > g_ui.pal.scroll_y + list_r.h) g_ui.pal.scroll_y = sy0 + row_h - list_r.h;
    }
    g_ui.pal.scroll_y = clampf(g_ui.pal.scroll_y, 0.0f, max_s);

    int exec_idx = -1;
    push_clip_raw(list_r);
    if (mcount == 0) {
        draw_text_in_rect(list_r, "No matching commands", 20, ED_FONT_UI,
                          ED_COL_TEXT_MUTED, 0, false, false);
    } else {
        for (uint32_t mi = 0; mi < mcount; ++mi) {
            float ry = list_r.y + (float)mi * row_h - g_ui.pal.scroll_y;
            if (ry + row_h < list_r.y || ry > list_r.y + list_r.h) continue;
            EdRect rr = { list_r.x, ry, list_r.w, row_h };
            const EdCmdItem *it = &items[matches[mi].idx];
            bool ih = ed_ui_rect_contains(rr, g_ui.in.mx, g_ui.in.my);
            if (ih && (fabsf(g_ui.in.dx) > 0.1f || fabsf(g_ui.in.dy) > 0.1f)) {
                g_ui.pal.sel = (int)mi;
            }
            bool is_sel = ((int)mi == g_ui.pal.sel);
            if (is_sel) {
                ed_ui_draw_rect(rr, ED_UI_RAD_CTRL, ED_COL_ACCENT_DIM,
                                col_mul_alpha(ED_COL_ACCENT, 0.35f), hairline());
            }
            float rx = rr.x + rr.w - 8.0f;
            if (it->keycap[0]) {
                rx -= draw_keycap_at(rx, rr.y + rr.h * 0.5f, it->keycap, true) + 6.0f;
            }
            if (it->category[0]) {
                rx -= draw_badge_at(rx, rr.y + rr.h * 0.5f, it->category,
                                    ED_COL_RAISED, ED_COL_TEXT_MUTED, true) + 6.0f;
            }
            draw_text_in_rect((EdRect){ rr.x + 10.0f, rr.y, fmaxf(0.0f, rx - (rr.x + 10.0f)), rr.h },
                              it->label, strlen(it->label),
                              is_sel ? ED_FONT_UI_SEMI : ED_FONT_UI,
                              is_sel ? ED_COL_TEXT_PRIMARY : ED_COL_TEXT_SECONDARY, -1, true, false);
            if (ih && (g_ui.in.pressed & ED_MB_LEFT)) {
                exec_idx = (int)matches[mi].idx;
            }
        }
    }
    ed_ui_pop_clip();

    if (enter && mcount > 0 && exec_idx < 0) {
        exec_idx = (int)matches[g_ui.pal.sel].idx;
    }

    /* Footer hints */
    float fy = r.y + r.h - foot_h;
    ed_ui_draw_line((EdVec2){ r.x, snap(fy) }, (EdVec2){ r.x + r.w, snap(fy) },
                    hairline(), ED_COL_BORDER_SUBTLE, false);
    const char *hint = "> action   @ vfx/entity   / shader   # story";
    draw_text_in_rect((EdRect){ r.x + 12.0f, fy, r.w * 0.65f, foot_h },
                      hint, strlen(hint), ED_FONT_UI_SM, ED_COL_TEXT_MUTED, -1, true, false);
    const char *nav = "\xE2\x86\x91\xE2\x86\x93 move  \xE2\x8F\x8E run  \xE2\x8E\x8B close";
    draw_text_in_rect((EdRect){ r.x + r.w - 170.0f, fy, 158.0f, foot_h },
                      nav, strlen(nav), ED_FONT_UI_SM, ED_COL_TEXT_MUTED, 1, false, false);

    if (exec_idx >= 0) {
        g_ui.pal.mru_local[exec_idx] = ++g_ui.pal.mru_seq;
        const EdCmdItem *it = &items[exec_idx];
        *open = false;
        g_ui.pal.was_open = false;
        if (g_ui.te.id == inp_id) g_ui.te.id = 0;
        if (it->fn) it->fn(it->user, it->arg);
    } else if (esc || ed_ui_key_pressed(&g_ui.in, ED_KEY_ESC) ||
               ((g_ui.in.pressed & ED_MB_LEFT) && !ed_ui_rect_contains(r, g_ui.in.mx, g_ui.in.my))) {
        *open = false;
        g_ui.pal.was_open = false;
        if (g_ui.te.id == inp_id) g_ui.te.id = 0;
    }

    g_ui.clip_depth = prev_clip;
    g_ui.layer = prev_layer;
    return exec_idx;
}

void ed_ui_draw_shortcuts(bool *open, const EdShortcutDesc *table, uint32_t count) {
    if (!open || !(*open)) {
        g_ui.sc.was_open = false;
        return;
    }
    if (!g_ui.sc.was_open) {
        g_ui.sc.was_open = true;
        g_ui.sc.query[0] = '\0';
        g_ui.sc.scroll_y = 0.0f;
    }

    if (!ed_ui_modal_begin("##shortcuts_modal", "Keyboard Shortcuts", 680.0f, 500.0f, open)) {
        return;
    }

    ed_ui_search_box("##sc_filter", g_ui.sc.query, sizeof(g_ui.sc.query),
                     "Filter shortcuts by action, scope, or key\xE2\x80\xA6");

    EdRect area = ed_ui_avail_rect();
    if (area.w > 40.0f && area.h > 20.0f && table && count > 0) {
        /* Collect unique scopes (up to 12) */
        const char *scopes[12];
        uint32_t nscopes = 0;
        for (uint32_t i = 0; i < count && nscopes < 12u; ++i) {
            const char *sc = table[i].scope ? table[i].scope : "Global";
            bool dup = false;
            for (uint32_t j = 0; j < nscopes; ++j) {
                if (strcmp(scopes[j], sc) == 0) { dup = true; break; }
            }
            if (!dup) scopes[nscopes++] = sc;
        }

        EdScrollSlot *ss = scroll_slot(make_id_str("##sc_scroll"));
        apply_wheel_scroll(area, area.h, ss->content_h, ss);

        float col_gap = 18.0f;
        float col_w = (area.w - col_gap - 8.0f) * 0.5f;
        float cy[2] = { area.y - ss->y, area.y - ss->y };

        ed_ui_push_clip(area);
        for (uint32_t si = 0; si < nscopes; ++si) {
            /* Count matching items in this scope */
            uint32_t hits = 0;
            for (uint32_t i = 0; i < count; ++i) {
                const char *sc = table[i].scope ? table[i].scope : "Global";
                if (strcmp(sc, scopes[si]) != 0) continue;
                int dummy = 0;
                if (g_ui.sc.query[0] &&
                    !fuzzy_score(g_ui.sc.query, table[i].label, &dummy) &&
                    !fuzzy_score(g_ui.sc.query, sc, &dummy) &&
                    !fuzzy_score(g_ui.sc.query, table[i].keycap, &dummy)) continue;
                hits++;
            }
            if (hits == 0) continue;

            int ci = (cy[0] <= cy[1]) ? 0 : 1;
            float cx = area.x + (float)ci * (col_w + col_gap);
            float y = cy[ci];

            draw_text_in_rect((EdRect){ cx, y, col_w, 22.0f },
                              scopes[si], strlen(scopes[si]), ED_FONT_UI_SEMI,
                              ED_COL_ACCENT_HOVER, -1, true, false);
            ed_ui_draw_line((EdVec2){ cx, snap(y + 22.0f) }, (EdVec2){ cx + col_w, snap(y + 22.0f) },
                            hairline(), ED_COL_BORDER_SUBTLE, false);
            y += 26.0f;

            for (uint32_t i = 0; i < count; ++i) {
                const char *sc = table[i].scope ? table[i].scope : "Global";
                if (strcmp(sc, scopes[si]) != 0) continue;
                int dummy = 0;
                if (g_ui.sc.query[0] &&
                    !fuzzy_score(g_ui.sc.query, table[i].label, &dummy) &&
                    !fuzzy_score(g_ui.sc.query, sc, &dummy) &&
                    !fuzzy_score(g_ui.sc.query, table[i].keycap, &dummy)) continue;

                float kw = 0.0f;
                if (table[i].keycap && table[i].keycap[0]) {
                    kw = draw_keycap_at(cx + col_w, y + 11.0f, table[i].keycap, true) + 6.0f;
                }
                if (table[i].label) {
                    draw_text_in_rect((EdRect){ cx, y, fmaxf(0.0f, col_w - kw), 22.0f },
                                      table[i].label, strlen(table[i].label), ED_FONT_UI,
                                      ED_COL_TEXT_SECONDARY, -1, true, false);
                }
                y += 23.0f;
            }
            cy[ci] = y + 10.0f;
        }
        ed_ui_pop_clip();

        float max_y = fmaxf(cy[0], cy[1]);
        ss->content_h = fmaxf(0.0f, (max_y - (area.y - ss->y)) + 8.0f);
        if (ss->content_h > area.h + 0.5f) {
            draw_scrollbar_v(make_id_str("##sc_sb"),
                             (EdRect){ area.x + area.w - 4.0f, area.y, 4.0f, area.h },
                             area.h, ss->content_h, ss);
        }
    }

    ed_ui_modal_end();
}

/* -------------------------------------------------------------------------- */
/* 16. Metal 3.2 Backend (ObjC ARC)                                           */
/* -------------------------------------------------------------------------- */

bool ed_ui_init(id<MTLDevice> dev, id<MTLLibrary> lib, float dpr) {
    ed_ui_shutdown();
    g_ui.dpr = (isfinite(dpr) && dpr >= 0.5f) ? clampf(dpr, 0.5f, 3.0f) : 2.0f;
    g_ui.inv_dpr = 1.0f / g_ui.dpr;

    if (!dev || !lib) {
        /* Allow CPU-only / headless atlas init for unit tests */
        ed_ui_rebuild_atlas(g_ui.dpr);
        return false;
    }

    g_dev = dev;
    id<MTLFunction> vs = [lib newFunctionWithName:@"ed_ui_vs"];
    id<MTLFunction> fs = [lib newFunctionWithName:@"ed_ui_fs"];
    if (!vs || !fs) {
        ed_ui_shutdown();
        return false;
    }

    MTLRenderPipelineDescriptor *pd = [[MTLRenderPipelineDescriptor alloc] init];
    pd.label = @"bow.ed_ui.sdf";
    pd.vertexFunction = vs;
    pd.fragmentFunction = fs;
    pd.rasterSampleCount = 1;
    /* Matches bow.P8.composite: BGRA8Unorm_sRGB + memoryless Depth32Float */
    pd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
    pd.stencilAttachmentPixelFormat = MTLPixelFormatInvalid;

    MTLRenderPipelineColorAttachmentDescriptor *ca = pd.colorAttachments[0];
    ca.pixelFormat = MTLPixelFormatBGRA8Unorm_sRGB;
    ca.blendingEnabled = YES;
    ca.rgbBlendOperation = MTLBlendOperationAdd;
    ca.alphaBlendOperation = MTLBlendOperationAdd;
    ca.sourceRGBBlendFactor = MTLBlendFactorOne;
    ca.destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    ca.sourceAlphaBlendFactor = MTLBlendFactorOne;
    ca.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;

    NSError *err = nil;
    g_pso = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
    if (!g_pso) {
        NSLog(@"[ed_ui] PSO creation failed: %@", err);
        ed_ui_shutdown();
        return false;
    }

    MTLDepthStencilDescriptor *dd = [[MTLDepthStencilDescriptor alloc] init];
    dd.label = @"bow.ed_ui.dss";
    dd.depthCompareFunction = MTLCompareFunctionAlways;
    dd.depthWriteEnabled = NO;
    g_dss = [dev newDepthStencilStateWithDescriptor:dd];

    MTLSamplerDescriptor *sd = [[MTLSamplerDescriptor alloc] init];
    sd.label = @"bow.ed_ui.linear";
    sd.minFilter = MTLSamplerMinMagFilterLinear;
    sd.magFilter = MTLSamplerMinMagFilterLinear;
    sd.mipFilter = MTLSamplerMipFilterNotMipmapped;
    sd.sAddressMode = MTLSamplerAddressModeClampToEdge;
    sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
    g_sampler = [dev newSamplerStateWithDescriptor:sd];

    NSUInteger buf_bytes = (NSUInteger)ED_MAX_UI_PRIMS * sizeof(EdPrim);
    for (uint32_t i = 0; i < ED_RING_COUNT; ++i) {
        g_prim_buf[i] = [dev newBufferWithLength:buf_bytes
                                         options:MTLResourceStorageModeShared];
        if (!g_prim_buf[i]) { ed_ui_shutdown(); return false; }
        g_prim_buf[i].label = [NSString stringWithFormat:@"bow.ed_ui.prims[%u]", i];
    }

    MTLTextureDescriptor *td = [MTLTextureDescriptor
        texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm
                                     width:ED_UI_ATLAS_DIM
                                    height:ED_UI_ATLAS_DIM
                                 mipmapped:NO];
    td.storageMode = MTLStorageModeShared;
    td.usage = MTLTextureUsageShaderRead;
    g_atlas_tex = [dev newTextureWithDescriptor:td];
    if (!g_atlas_tex) { ed_ui_shutdown(); return false; }
    g_atlas_tex.label = @"bow.ed_ui.atlas";

    MTLTextureDescriptor *wd = [MTLTextureDescriptor
        texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                     width:1
                                    height:1
                                 mipmapped:NO];
    wd.storageMode = MTLStorageModeShared;
    wd.usage = MTLTextureUsageShaderRead;
    g_white_tex = [dev newTextureWithDescriptor:wd];
    if (!g_white_tex) { ed_ui_shutdown(); return false; }
    const uint32_t white_px = 0xFFFFFFFFu;
    [g_white_tex replaceRegion:MTLRegionMake2D(0, 0, 1, 1)
                   mipmapLevel:0
                     withBytes:&white_px
                   bytesPerRow:4];

    ed_ui_rebuild_atlas(g_ui.dpr);
    return g_ui.atlas_ready;
}

void ed_ui_set_image_slot(uint32_t slot_idx, id<MTLTexture> tex) {
    if (slot_idx >= ED_UI_MAX_IMAGE_SLOTS) return;
    g_img_slots[slot_idx] = tex;
}

void ed_ui_encode(id<MTLRenderCommandEncoder> enc, uint32_t ring_slot,
                  uint32_t draw_w, uint32_t draw_h) {
    if (!enc || !g_pso || !g_atlas_tex || draw_w == 0 || draw_h == 0) return;
    if (g_ui.prim_count == 0) return;

    flush_atlas_dirty();

    uint32_t slot = ring_slot % ED_RING_COUNT;
    id<MTLBuffer> vb = g_prim_buf[slot];
    if (!vb) return;

    EdPrim *dst = (EdPrim *)[vb contents];
    uint32_t base[ED_LAYER_COUNT] = {0};
    uint32_t cnt[ED_LAYER_COUNT]  = {0};
    uint32_t cursor = 0;
    uint16_t max_w = (uint16_t)(draw_w > 65535u ? 65535u : draw_w);
    uint16_t max_h = (uint16_t)(draw_h > 65535u ? 65535u : draw_h);

    for (uint32_t l = 0; l < ED_LAYER_COUNT; ++l) {
        base[l] = cursor;
        uint16_t idx = g_ui.layer_head[l];
        while (idx != ED_PRIM_NONE && cursor < ED_MAX_UI_PRIMS) {
            EdPrim p = g_ui.prims[idx];
            if (p.clip[0] > max_w) p.clip[0] = max_w;
            if (p.clip[2] > max_w) p.clip[2] = max_w;
            if (p.clip[1] > max_h) p.clip[1] = max_h;
            if (p.clip[3] > max_h) p.clip[3] = max_h;
            dst[cursor++] = p;
            idx = g_ui.prim_next[idx];
        }
        cnt[l] = cursor - base[l];
    }
    if (cursor == 0) return;

    float dpr = g_ui.dpr > 0.0f ? g_ui.dpr : 1.0f;
    float w_pt = g_ui.w_pt > 0.0f ? g_ui.w_pt : ((float)draw_w / dpr);
    float h_pt = g_ui.h_pt > 0.0f ? g_ui.h_pt : ((float)draw_h / dpr);

    EdUiFrameGpu fg = {
        .vp_pt = { w_pt, h_pt, dpr, 1.0f / dpr },
        .vp_px = { (float)draw_w, (float)draw_h, 1.0f / (float)draw_w, 1.0f / (float)draw_h }
    };

    [enc setRenderPipelineState:g_pso];
    if (g_dss) [enc setDepthStencilState:g_dss];
    [enc setCullMode:MTLCullModeNone];
    [enc setScissorRect:(MTLScissorRect){ 0, 0, draw_w, draw_h }];
    [enc setVertexBuffer:vb offset:0 atIndex:0];
    [enc setVertexBytes:&fg length:sizeof(fg) atIndex:1];
    [enc setFragmentBytes:&fg length:sizeof(fg) atIndex:1];
    [enc setFragmentTexture:g_atlas_tex atIndex:0];

    id<MTLTexture> imgs[ED_UI_MAX_IMAGE_SLOTS];
    for (uint32_t i = 0; i < ED_UI_MAX_IMAGE_SLOTS; ++i) {
        imgs[i] = g_img_slots[i] ? g_img_slots[i] : g_white_tex;
    }
    [enc setFragmentTextures:imgs withRange:NSMakeRange(1, ED_UI_MAX_IMAGE_SLOTS)];
    if (g_sampler) [enc setFragmentSamplerState:g_sampler atIndex:0];

    /* 1 draw call per non-empty layer (1-4 draw calls total) */
    for (uint32_t l = 0; l < ED_LAYER_COUNT; ++l) {
        if (cnt[l] == 0) continue;
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip
                vertexStart:0
                vertexCount:4
              instanceCount:cnt[l]
               baseInstance:base[l]];
    }
}

void ed_ui_shutdown(void) {
    release_fonts();
    if (g_ui.atlas_px) {
        free(g_ui.atlas_px);
        g_ui.atlas_px = NULL;
    }
    g_ui.atlas_ready = false;
    g_ui.atlas_dirty = false;

    for (uint32_t i = 0; i < ED_UI_MAX_IMAGE_SLOTS; ++i) g_img_slots[i] = nil;
    for (uint32_t i = 0; i < ED_RING_COUNT; ++i) g_prim_buf[i] = nil;
    g_white_tex = nil;
    g_atlas_tex = nil;
    g_sampler   = nil;
    g_dss       = nil;
    g_pso       = nil;
    g_dev       = nil;
}