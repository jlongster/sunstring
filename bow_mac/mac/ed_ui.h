#ifndef BOW_ED_UI_H
#define BOW_ED_UI_H

/*
 * bow Wave 8 — Immediate-Mode Metal 3.2 SDF UI Contract (`ed_ui.h`)
 *
 * Retina Point-Space Coordinate Contract (NEVER 2x offset):
 *   - All UI layout, hitboxes, glyph metrics, and EdInput.{mx,my} are in
 *     logical points (pt), TOP-LEFT origin:
 *       w_pt = view.bounds.size.width, h_pt = view.bounds.size.height
 *       dpr  = window.backingScaleFactor (e.g. 2.0 on M1 Pro Retina)
 *       my   = h_pt - [view convertPoint:e.locationInWindow fromView:nil].y
 *   - Snap edges/baselines with ed_ui_snap_pt(v, dpr) = roundf(v * dpr) / dpr.
 *   - In ed_ui.metal VS: ndc = (pos_pt.x / w_pt * 2 - 1, 1 - pos_pt.y / h_pt * 2).
 *   - Scissors convert EdRect (pt) -> physical px and clamp strictly to
 *     [0, draw_w] x [0, draw_h] BEFORE casting to uint16_t (no 65535 wrap).
 *   - 4-Tier Input Firewall: Modal/Text > UI Panel > 3D Gizmo > Viewport/Game.
 *     drag_owner latches on mouseDown and stays latched until all buttons release
 *     (or Esc / windowDidResignKey:).
 *   - NO dependency on game_abi.h or audio_abi.h. Zero 3-lane vectors.
 */

#include <math.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "ed_anim_abi.h"

#ifdef __cplusplus
extern "C" {
#endif

/* -------------------------------------------------------------------------- */
/* 1. Layout Metrics (4 pt grid) & Atlas Constants                            */
/* -------------------------------------------------------------------------- */

#define ED_UI_GRID              4.0f
#define ED_UI_TOPBAR_H          32.0f
#define ED_UI_STATUSBAR_H       22.0f
#define ED_UI_ROW_H             22.0f
#define ED_UI_RAD_CTRL          4.0f
#define ED_UI_RAD_CARD          7.0f
#define ED_UI_RAD_MODAL         12.0f
#define ED_UI_RAIL_W            28.0f
#define ED_UI_LEFT_MIN_W        200.0f
#define ED_UI_LEFT_MAX_W        290.0f
#define ED_UI_RIGHT_MIN_W       240.0f
#define ED_UI_RIGHT_MAX_W       340.0f
#define ED_UI_BOTTOM_MIN_H      160.0f
#define ED_UI_BOTTOM_MAX_H      280.0f
#define ED_UI_MIN_VP_W          480.0f
#define ED_UI_MIN_VP_H          260.0f
#define ED_UI_PALETTE_W         520.0f
#define ED_UI_TOOLTIP_DELAY_S   0.35f
#define ED_UI_DECAY_RATE        22.0f  /* 1 - expf(-22 * dt) */
#define ED_UI_ATLAS_DIM         1024u  /* 1024x1024 R8Unorm, 2 px gutter */
#define ED_UI_ATLAS_GUTTER_PX   2u
#define ED_UI_MAX_POPUP_RECTS   8u
#define ED_UI_MAX_IMAGE_SLOTS   8u
#define ED_UI_MAX_CMDS          512u
#define ED_UI_MAX_SHORTCUTS     128u

/* -------------------------------------------------------------------------- */
/* 2. Enums, Input Masks & macOS Virtual Keycodes                             */
/* -------------------------------------------------------------------------- */

typedef enum : uint8_t {
    ED_FONT_UI      = 0u, /* 12.0 pt SF Pro Text */
    ED_FONT_UI_SEMI = 1u, /* 12.0 pt SF Pro Text Semibold */
    ED_FONT_UI_SM   = 2u, /* 10.5 pt badges / keycaps */
    ED_FONT_MONO    = 3u, /* 11.5 pt SF Mono -> Menlo (tabular digits) */
    ED_FONT_SERIF   = 4u, /* 16.0 pt New York -> Georgia (lore preview) */
    ED_FONT_COUNT   = 5u
} EdFontId;

typedef enum : uint8_t {
    ED_LAYER_BASE      = 0u,
    ED_LAYER_CANVAS_FG = 1u,
    ED_LAYER_POPUP     = 2u,
    ED_LAYER_OVERLAY   = 3u,
    ED_LAYER_COUNT     = 4u
} EdUiLayer;

typedef enum : uint8_t {
    ED_DOCK_LEFT   = 0u,
    ED_DOCK_RIGHT  = 1u,
    ED_DOCK_BOTTOM = 2u
} EdDockSide;

typedef enum : uint8_t {
    ED_BTN_DEFAULT = 0u,
    ED_BTN_PRIMARY = 1u,
    ED_BTN_GHOST   = 2u,
    ED_BTN_DANGER  = 3u
} EdBtnStyle;

typedef enum : uint8_t {
    ED_TOAST_INFO = 0u,
    ED_TOAST_OK   = 1u,
    ED_TOAST_WARN = 2u,
    ED_TOAST_ERR  = 3u
} EdToastKind;

typedef enum : uint8_t {
    ED_CURSOR_ARROW     = 0u,
    ED_CURSOR_IBEAM     = 1u,
    ED_CURSOR_HAND      = 2u,
    ED_CURSOR_RESIZE_EW = 3u,
    ED_CURSOR_RESIZE_NS = 4u,
    ED_CURSOR_CROSSHAIR = 5u
} EdCursorHint;

/* Semantic, colorblind-safe keyframe glyphs */
typedef enum : uint8_t {
    ED_KG_NORMAL     = 0u, /* filled diamond */
    ED_KG_BREAKDOWN  = 1u, /* hollow diamond */
    ED_KG_EXTREME    = 2u, /* ringed diamond */
    ED_KG_STEPPED    = 3u, /* square */
    ED_KG_BOUNCE     = 4u, /* triangle */
    ED_KG_HOLD       = 5u, /* bar */
    ED_KG_LOOP_GHOST = 6u  /* dim ghost diamond */
} EdKeyGlyph;

/* 4-tier input firewall owner (Modal/Text > UI > Gizmo > Viewport/Game) */
typedef enum : uint8_t {
    ED_OWNER_NONE  = 0u,
    ED_OWNER_MODAL = 1u, /* modal or active text input */
    ED_OWNER_UI    = 2u, /* dock panel / popup / widget */
    ED_OWNER_GIZMO = 3u, /* 3D transform gizmo / draggable arc handle */
    ED_OWNER_CAM   = 4u, /* editor viewport orbit/pan/fly/brush */
    ED_OWNER_GAME  = 5u  /* PLAY / Jump-In */
} EdInputOwner;

/* Mouse button bits */
enum : uint32_t {
    ED_MB_LEFT   = 1u << 0,
    ED_MB_RIGHT  = 1u << 1,
    ED_MB_MIDDLE = 1u << 2
};

/* Modifier bits */
enum : uint32_t {
    ED_MOD_NONE  = 0u,
    ED_MOD_SHIFT = 1u << 0,
    ED_MOD_CTRL  = 1u << 1,
    ED_MOD_OPT   = 1u << 2,
    ED_MOD_CMD   = 1u << 3
};

/* Continuous held navigation keys (stored in EdInput.held_nav) */
enum : uint32_t {
    ED_NAV_W     = 1u << 0,
    ED_NAV_A     = 1u << 1,
    ED_NAV_S     = 1u << 2,
    ED_NAV_D     = 1u << 3,
    ED_NAV_Q     = 1u << 4,
    ED_NAV_E     = 1u << 5,
    ED_NAV_UP    = 1u << 6,
    ED_NAV_DOWN  = 1u << 7,
    ED_NAV_LEFT  = 1u << 8,
    ED_NAV_RIGHT = 1u << 9,
    ED_NAV_SPACE = 1u << 10
};

/* Return bitmask for ed_ui_drag_* / ed_ui_slider_* / ed_ui_color_* / ed_ui_canvas_key */
enum : uint32_t {
    ED_EDIT_NONE      = 0u,
    ED_EDIT_CHANGED   = 1u << 0,
    ED_EDIT_STARTED   = 1u << 1, /* call ed_tx_begin */
    ED_EDIT_COMMITTED = 1u << 2, /* call ed_tx_commit */
    ED_EDIT_CANCELLED = 1u << 3  /* call ed_tx_cancel (Esc) */
};

/* macOS Carbon virtual keycodes (NSEvent.keyCode) */
enum : uint16_t {
    ED_KEY_A = 0x00, ED_KEY_S = 0x01, ED_KEY_D = 0x02, ED_KEY_F = 0x03,
    ED_KEY_H = 0x04, ED_KEY_G = 0x05, ED_KEY_Z = 0x06, ED_KEY_X = 0x07,
    ED_KEY_C = 0x08, ED_KEY_V = 0x09, ED_KEY_B = 0x0B, ED_KEY_Q = 0x0C,
    ED_KEY_W = 0x0D, ED_KEY_E = 0x0E, ED_KEY_R = 0x0F, ED_KEY_Y = 0x10,
    ED_KEY_T = 0x11, ED_KEY_1 = 0x12, ED_KEY_2 = 0x13, ED_KEY_3 = 0x14,
    ED_KEY_4 = 0x15, ED_KEY_6 = 0x16, ED_KEY_5 = 0x17, ED_KEY_EQUAL = 0x18,
    ED_KEY_9 = 0x19, ED_KEY_7 = 0x1A, ED_KEY_MINUS = 0x1B, ED_KEY_8 = 0x1C,
    ED_KEY_0 = 0x1D, ED_KEY_RBRACKET = 0x1E, ED_KEY_O = 0x1F, ED_KEY_U = 0x20,
    ED_KEY_LBRACKET = 0x21, ED_KEY_I = 0x22, ED_KEY_P = 0x23, ED_KEY_RETURN = 0x24,
    ED_KEY_L = 0x25, ED_KEY_J = 0x26, ED_KEY_K = 0x28, ED_KEY_BACKSLASH = 0x2A,
    ED_KEY_COMMA = 0x2B, ED_KEY_SLASH = 0x2C, ED_KEY_N = 0x2D, ED_KEY_M = 0x2E,
    ED_KEY_PERIOD = 0x2F, ED_KEY_TAB = 0x30, ED_KEY_SPACE = 0x31, ED_KEY_GRAVE = 0x32,
    ED_KEY_BACKSPACE = 0x33, ED_KEY_ESC = 0x35,
    ED_KEY_F5 = 0x60, ED_KEY_F6 = 0x61, ED_KEY_F7 = 0x62, ED_KEY_F3 = 0x63,
    ED_KEY_F8 = 0x64, ED_KEY_DELETE = 0x75, ED_KEY_F4 = 0x76,
    ED_KEY_F2 = 0x78, ED_KEY_F1 = 0x7A,
    ED_KEY_LEFT = 0x7B, ED_KEY_RIGHT = 0x7C, ED_KEY_DOWN = 0x7D, ED_KEY_UP = 0x7E
};

/* -------------------------------------------------------------------------- */
/* 3. Core UI Types                                                           */
/* -------------------------------------------------------------------------- */

typedef struct EdVec2 { float x, y; } EdVec2;
typedef struct EdRect { float x, y, w, h; } EdRect;
typedef struct EdListRange { int32_t first, last; } EdListRange;

typedef struct EdInput { /* 112 B, top-left logical pt */
    float    mx, my, dx, dy;
    float    scroll_x, scroll_y, magnify, rotate;
    uint32_t buttons, pressed, released, mods;
    uint16_t key_down[8];     /* edge-triggered keyDown events this frame */
    uint8_t  key_count, clicks, precise_scroll, focus_lost;
    char     text_utf8[32];   /* committed UTF-8 text input this frame */
    uint32_t text_len;
    uint32_t held_nav;        /* ED_NAV_* continuous held bits */
    uint32_t pad0;
} EdInput;

typedef struct EdInputCapture { /* 8 B — 4-tier input firewall output */
    bool         want_mouse;
    bool         want_kbd;
    bool         want_text;
    EdInputOwner owner;
    EdInputOwner drag_owner;
    uint8_t      pad0, pad1, pad2;
} EdInputCapture;

typedef struct EdDockState {
    float left_w, right_w, bottom_h;
    bool  left_open, right_open, bottom_open, has_bottom, collapsed_all;
    bool  left_auto_rail, right_auto_rail;
    uint8_t pad0;
} EdDockState;

typedef struct EdCanvas {
    EdRect rect;
    EdVec2 pan;            /* data-space origin offset */
    EdVec2 zoom;           /* pt per data unit */
    bool   marquee_active;
    bool   hovered;
    bool   panning;
    uint8_t pad0;
    EdRect marquee;        /* in logical pt */
} EdCanvas;

/* Automated headless & live layout/render audit counters */
typedef struct EdAudit { /* 32 B */
    uint32_t ui_overlaps;
    uint32_t clipped_labels;
    uint32_t scissor_oob;
    uint32_t missing_glyphs;
    uint32_t nan_verts;
    uint32_t prim_count;
    uint32_t draw_calls;
    uint32_t pad0;
} EdAudit;
typedef EdAudit EdUiAudit;

typedef void (*EdCmdFn)(void *user, uint32_t arg);

typedef struct EdCmdItem {
    char     label[64];
    char     category[20];
    char     keycap[16];
    char     prefix;       /* '>', '@', '/', '#' */
    uint8_t  ws_mask;      /* 0xFF = all workspaces */
    uint16_t mru_rank;
    uint32_t arg;
    EdCmdFn  fn;
    void    *user;
} EdCmdItem;

typedef struct EdShortcutDesc {
    const char *scope;     /* "Global", "Viewport", "World", "ECS", "Animate", "Playground" */
    const char *label;
    const char *keycap;    /* e.g. "⌘K", "⇧⌘Z" */
    uint32_t    ctx_mask;  /* bitmask of (1u << ws), or 0xFFFFFFFFu for global */
    uint32_t    mods;      /* ED_MOD_* */
    uint16_t    key;       /* ED_KEY_* */
    uint16_t    action_id;
} EdShortcutDesc;

ED_SA(sizeof(EdVec2)         == 8,   "EdVec2");
ED_SA(sizeof(EdRect)         == 16,  "EdRect");
ED_SA(sizeof(EdInput)        == 112, "EdInput");
ED_SA(sizeof(EdInputCapture) == 8,   "EdInputCapture");
ED_SA(sizeof(EdAudit)        == 32,  "EdAudit");

/* -------------------------------------------------------------------------- */
/* 4. Inline Retina Point-Space Helpers                                       */
/* -------------------------------------------------------------------------- */

ED_INLINE float ed_ui_snap_pt(float v, float dpr) {
    float s = dpr > 0.0f ? dpr : 1.0f;
    return roundf(v * s) / s;
}

ED_INLINE bool ed_ui_rect_contains(EdRect r, float x, float y) {
    return x >= r.x && y >= r.y && x < (r.x + r.w) && y < (r.y + r.h);
}

ED_INLINE EdRect ed_ui_rect_intersect(EdRect a, EdRect b) {
    float x0 = a.x > b.x ? a.x : b.x;
    float y0 = a.y > b.y ? a.y : b.y;
    float x1 = (a.x + a.w) < (b.x + b.w) ? (a.x + a.w) : (b.x + b.w);
    float y1 = (a.y + a.h) < (b.y + b.h) ? (a.y + a.h) : (b.y + b.h);
    return (EdRect){ x0, y0, x1 > x0 ? (x1 - x0) : 0.0f, y1 > y0 ? (y1 - y0) : 0.0f };
}

/* Converts logical-pt rect to clamped physical-px (x0,y0,x1,y1) before u16 cast. */
ED_INLINE void ed_ui_rect_to_scissor_px(EdRect r, float dpr,
                                        uint32_t draw_w, uint32_t draw_h,
                                        uint16_t out_clip[4], bool *out_oob) {
    float s  = dpr > 0.0f ? dpr : 1.0f;
    float fw = (float)(draw_w > 65535u ? 65535u : draw_w);
    float fh = (float)(draw_h > 65535u ? 65535u : draw_h);
    float x0 = floorf(r.x * s);
    float y0 = floorf(r.y * s);
    float x1 = ceilf((r.x + r.w) * s);
    float y1 = ceilf((r.y + r.h) * s);
    bool oob = (x0 < -0.5f || y0 < -0.5f || x1 > fw + 0.5f || y1 > fh + 0.5f ||
                !isfinite(x0) || !isfinite(y0) || !isfinite(x1) || !isfinite(y1));
    if (!isfinite(x0) || x0 < 0.0f) x0 = 0.0f;
    if (!isfinite(y0) || y0 < 0.0f) y0 = 0.0f;
    if (!isfinite(x1) || x1 < x0)   x1 = x0;
    if (!isfinite(y1) || y1 < y0)   y1 = y0;
    if (x0 > fw) x0 = fw;
    if (y0 > fh) y0 = fh;
    if (x1 > fw) x1 = fw;
    if (y1 > fh) y1 = fh;
    out_clip[0] = (uint16_t)x0;
    out_clip[1] = (uint16_t)y0;
    out_clip[2] = (uint16_t)x1;
    out_clip[3] = (uint16_t)y1;
    if (out_oob) *out_oob = oob;
}

ED_INLINE bool ed_ui_key_pressed(const EdInput *in, uint16_t key) {
    if (!in) return false;
    uint8_t n = in->key_count > 8u ? 8u : in->key_count;
    for (uint8_t i = 0; i < n; ++i) {
        if (in->key_down[i] == key) return true;
    }
    return false;
}

/* -------------------------------------------------------------------------- */
/* 5. Frame Lifecycle, State & Firewall Queries                               */
/* -------------------------------------------------------------------------- */

void           ed_ui_begin(float w_pt, float h_pt, float dpr, float dt, const EdInput *in);
void           ed_ui_end(bool *want_mouse, bool *want_kbd, bool *want_text, EdAudit *out_audit);
const EdInput *ed_ui_get_input(void);
EdVec2         ed_ui_get_size_pt(void);
float          ed_ui_get_dpr(void);
float          ed_ui_get_dt(void);
bool           ed_ui_is_item_hovered(void);
bool           ed_ui_is_item_active(void);
bool           ed_ui_is_any_active(void);
bool           ed_ui_is_text_active(void);
bool           ed_ui_is_point_in_popup(float x_pt, float y_pt);
void           ed_ui_set_cursor_hint(EdCursorHint hint);
EdCursorHint   ed_ui_get_cursor_hint(void);
void           ed_ui_clear_active(void);

/* -------------------------------------------------------------------------- */
/* 6. ID Stack, Clipping, Layers, Dock Solver & Layout                        */
/* -------------------------------------------------------------------------- */

void      ed_ui_push_id_str(const char *s);
void      ed_ui_push_id_u64(uint64_t id);
void      ed_ui_pop_id(void);
void      ed_ui_push_clip(EdRect r);
void      ed_ui_pop_clip(void);
void      ed_ui_set_layer(EdUiLayer layer);
EdUiLayer ed_ui_get_layer(void);

/* Rect-cut dock solver; returns unobstructed center viewport rect (vp_pt).
 * Enforces min_vp = {480, 260} by auto-collapsing left -> 28 pt rail (then right). */
EdRect ed_ui_dock_layout(EdDockState *d,
                         EdRect *out_top, EdRect *out_status,
                         EdRect *out_l, EdRect *out_r, EdRect *out_b);

bool   ed_ui_panel_begin(const char *title, EdRect r, bool scrollable);
void   ed_ui_panel_end(void);
bool   ed_ui_section(const char *label, bool default_open);
void   ed_ui_row_begin(int cols, const float *weights);
void   ed_ui_row_end(void);
void   ed_ui_spacing(float h_pt);
void   ed_ui_separator(void);
EdRect ed_ui_next_rect(float h_pt);
EdRect ed_ui_avail_rect(void);
void   ed_ui_set_cursor(float x_pt, float y_pt);
int    ed_ui_tabs(const char *id, const char *const *labels, int count, int active);
bool   ed_ui_popup_begin(const char *id, EdRect r);
void   ed_ui_popup_end(void);
bool   ed_ui_modal_begin(const char *id, const char *title, float w_pt, float h_pt, bool *open);
void   ed_ui_modal_end(void);

/* -------------------------------------------------------------------------- */
/* 7. Text, Badges & Widgets                                                  */
/* -------------------------------------------------------------------------- */

float ed_ui_measure_text(const char *text, EdFontId font);
void  ed_ui_label(const char *text, EdFontId font, uint32_t col);
void  ed_ui_label_at(EdRect r, const char *text, EdFontId font, uint32_t col, int align /* -1/0/+1 */);
void  ed_ui_label_fmt(EdFontId font, uint32_t col, const char *fmt, ...)
      __attribute__((format(printf, 3, 4)));
void  ed_ui_badge(const char *text, uint32_t bg_col, uint32_t fg_col);
void  ed_ui_keycap(const char *text);
void  ed_ui_progress_bar(const char *label, float frac01, uint32_t fill_col);

bool  ed_ui_button(const char *label, EdBtnStyle style);
bool  ed_ui_button_at(EdRect r, const char *label, EdBtnStyle style);
bool  ed_ui_icon_button(const char *id, const char *glyph, bool active, const char *tip);
bool  ed_ui_chip(const char *label, bool selected);
bool  ed_ui_checkbox(const char *label, bool *v);
bool  ed_ui_toggle(const char *label, bool *v);

/* Numeric drags/sliders support Shift 0.1x fine, double-click/Enter math (+-* /),
 * Alt-click reset to `def`. Return ED_EDIT_* bitmask. */
uint32_t ed_ui_drag_f32(const char *label, float *v, float speed, float mn, float mx,
                        const char *fmt, float def);
uint32_t ed_ui_drag_i32(const char *label, int32_t *v, float speed, int32_t mn, int32_t mx,
                        int32_t def);
uint32_t ed_ui_drag_xyz(const char *label, float *x, float *y, float *z,
                        float speed, float mn, float mx);
uint32_t ed_ui_slider_f32(const char *label, float *v, float mn, float mx,
                          const char *fmt, float def);
uint32_t ed_ui_slider_i32(const char *label, int32_t *v, int32_t mn, int32_t mx, int32_t def);

bool     ed_ui_dropdown(const char *label, int *idx, const char *const *items, int count);
bool     ed_ui_input_text(const char *id, char *buf, size_t cap, const char *placeholder);
bool     ed_ui_search_box(const char *id, char *buf, size_t cap, const char *placeholder);
uint32_t ed_ui_color_edit(const char *label, float rgba[4], bool is_linear);
uint32_t ed_ui_color_ramp4(const char *id, float stops_rgba[4][4], float stops_t[4],
                           int *sel_stop, bool is_hdr);

/* -------------------------------------------------------------------------- */
/* 8. Virtualized Lists, Trees, Charts & 2D Canvas                            */
/* -------------------------------------------------------------------------- */

EdListRange ed_ui_list_begin(const char *id, int total_rows, float row_h, float view_h);
void        ed_ui_list_end(void);
bool        ed_ui_tree_node(uint64_t id, int depth, const char *label, const char *badge,
                            bool leaf, bool *selected);
void        ed_ui_sparkline(const char *label, const float *vals, int n, int head,
                            float mn, float mx, float ref_a, float ref_b);
void        ed_ui_barchart(const char *label, const float *vals, int n, float mx, uint32_t col);

bool     ed_ui_canvas_begin(const char *id, EdRect r, EdCanvas *c);
EdVec2   ed_ui_canvas_to_pt(const EdCanvas *c, EdVec2 data);
EdVec2   ed_ui_canvas_from_pt(const EdCanvas *c, EdVec2 pt);
void     ed_ui_canvas_grid(const EdCanvas *c, float step_x, float step_y);
void     ed_ui_canvas_line(const EdCanvas *c, EdVec2 p0, EdVec2 p1, float w_pt, uint32_t col);
void     ed_ui_canvas_cubic(const EdCanvas *c, EdVec2 p0, EdVec2 p1, EdVec2 p2, EdVec2 p3,
                            float w_pt, uint32_t col);
uint32_t ed_ui_canvas_key(const EdCanvas *c, uint64_t id, EdVec2 *pos,
                          EdKeyGlyph glyph, bool sel, uint32_t col);
void     ed_ui_canvas_end(void);

/* -------------------------------------------------------------------------- */
/* 9. Low-Level SDF Draw, Tooltips, Toasts, Cmd+K Palette & ? Sheet           */
/* -------------------------------------------------------------------------- */

void ed_ui_draw_prim(const EdPrim *p);
void ed_ui_draw_rect(EdRect r, float radius, uint32_t fill, uint32_t border, float border_w);
void ed_ui_draw_line(EdVec2 p0, EdVec2 p1, float w_pt, uint32_t col, bool dashed);
void ed_ui_draw_circle(EdVec2 c, float r_pt, uint32_t fill, uint32_t border, float border_w);
void ed_ui_draw_diamond(EdVec2 c, float r_pt, uint32_t fill, uint32_t border, float border_w);
void ed_ui_draw_shadow(EdRect r, float radius, float sigma_pt, float dx_pt, float dy_pt, uint32_t col);
void ed_ui_draw_image(EdRect r, uint32_t tex_slot, float u0, float v0, float u1, float v1, uint32_t tint);

void ed_ui_tooltip(const char *text);
void ed_ui_toast(EdToastKind kind, const char *fmt, ...)
     __attribute__((format(printf, 2, 3)));
void ed_ui_toast_action(EdToastKind kind, const char *msg, const char *btn_label,
                        EdCmdFn fn, void *user, uint32_t arg);

/* Returns index of executed item, or -1. Draws in ED_LAYER_OVERLAY when *open. */
int  ed_ui_draw_palette(bool *open, const EdCmdItem *items, uint32_t count, uint8_t active_ws);
void ed_ui_draw_shortcuts(bool *open, const EdShortcutDesc *table, uint32_t count);

/* -------------------------------------------------------------------------- */
/* 10. Metal 3.2 Backend (ObjC ARC only)                                      */
/* -------------------------------------------------------------------------- */

#ifdef __OBJC__
@protocol MTLDevice, MTLLibrary, MTLRenderCommandEncoder, MTLTexture;
bool ed_ui_init(id<MTLDevice> dev, id<MTLLibrary> lib, float dpr);
void ed_ui_rebuild_atlas(float dpr); /* call only after draining 3-frame semaphore */
void ed_ui_set_image_slot(uint32_t slot_idx, id<MTLTexture> tex);
void ed_ui_encode(id<MTLRenderCommandEncoder> enc, uint32_t ring_slot,
                  uint32_t draw_w, uint32_t draw_h);
void ed_ui_shutdown(void);
#endif

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* BOW_ED_UI_H */