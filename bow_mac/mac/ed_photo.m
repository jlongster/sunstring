/*
 * bow — Ghost of Tsushima-Style In-Game Photo Mode (`ed_photo.m`)
 */

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#import <Metal/Metal.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "ed_photo.h"

/* -------------------------------------------------------------------------- */
/* Internal Tables & Helpers                                                  */
/* -------------------------------------------------------------------------- */

static const float k_photo_pi = 3.14159265358979323846f;
static const float k_photo_phi_lo = 0.38196601125f; /* 1 - 1/phi */
static const float k_photo_phi_hi = 0.61803398875f; /* 1/phi     */

static const float k_speed_vals[ED_PHOTO_SPEED_COUNT] = {
    0.0f, 0.05f, 0.25f, 1.0f
};

static const char *const k_speed_labels[ED_PHOTO_SPEED_COUNT] = {
    "0.0x", "0.05x", "0.25x", "1.0x"
};

static const float k_prime_mm[ED_PHOTO_PRIME_COUNT] = {
    18.0f, 35.0f, 50.0f, 85.0f
};

static const char *const k_prime_labels[ED_PHOTO_PRIME_COUNT] = {
    "18mm", "35mm", "50mm", "85mm"
};

static const char *const k_mood_labels[BOW_MOOD_COUNT] = {
    "Golden", "Dusk", "Storm", "Eclipse", "Dawn"
};

static const char *const k_grid_labels[ED_PHOTO_GRID_COUNT] = {
    "Off##grid", "Thirds##grid", "Golden##grid"
};

static const char *const k_corner_glyphs[ED_PHOTO_CORNER_COUNT] = {
    "BL", "BR", "TL", "TR"
};

static inline float ph_clampf(float v, float lo, float hi) {
    if (!isfinite(v)) return lo;
    return v < lo ? lo : (v > hi ? hi : v);
}

static inline uint8_t ph_u8_from_f01(float v) {
    float c = ph_clampf(v, 0.0f, 1.0f);
    return (uint8_t)lroundf(c * 255.0f);
}

static inline float ph_lin_to_srgb(float x) {
    if (!isfinite(x) || x <= 0.0f) return 0.0f;
    if (x >= 1.0f) return 1.0f;
    return x <= 0.0031308f ? (12.92f * x) : (1.055f * powf(x, 1.0f / 2.4f) - 0.055f);
}

static inline float ph_f16_to_f32(uint16_t h) {
    uint32_t sign = ((uint32_t)h & 0x8000u) << 16u;
    uint32_t exp  = ((uint32_t)h >> 10u) & 0x1Fu;
    uint32_t mant = (uint32_t)h & 0x03FFu;
    uint32_t bits = 0u;
    if (exp == 0u) {
        if (mant == 0u) {
            bits = sign;
        } else {
            int32_t e = 1;
            while ((mant & 0x0400u) == 0u) {
                mant <<= 1u;
                e--;
            }
            mant &= 0x03FFu;
            bits = sign | ((uint32_t)(e + (127 - 15)) << 23u) | (mant << 13u);
        }
    } else if (exp == 31u) {
        bits = sign | 0x7F800000u | (mant << 13u);
    } else {
        bits = sign | ((exp + (127u - 15u)) << 23u) | (mant << 13u);
    }
    float out = 0.0f;
    memcpy(&out, &bits, sizeof(out));
    return out;
}

static void ph_copy_str(char *dst, size_t cap, const char *src) {
    if (!dst || cap == 0u) return;
    if (!src) { dst[0] = '\0'; return; }
    size_t n = strlen(src);
    if (n >= cap) n = cap - 1u;
    memcpy(dst, src, n);
    dst[n] = '\0';
}

static const char *ph_basename(const char *path) {
    if (!path) return "";
    const char *slash = strrchr(path, '/');
    return slash ? (slash + 1) : path;
}

/* -------------------------------------------------------------------------- */
/* 3. Lifecycle, Optics & Mood Helpers                                        */
/* -------------------------------------------------------------------------- */

void ed_photo_init(EdPhotoState *ps) {
    if (!ps) return;
    memset(ps, 0, sizeof(*ps));
    ps->hide_bow           = true;
    ps->hide_hud           = true;
    ps->bake_letterbox_png = true;
    ps->speed_idx          = ED_PHOTO_SPEED_FREEZE;
    ps->time_scale         = 0.0f;
    ps->grid               = ED_PHOTO_GRID_NONE;
    ps->corner             = ED_PHOTO_CORNER_BOTTOM_LEFT;
    ps->mood_idx           = (uint8_t)BOW_MOOD_GOLDEN_HOUR;
    ps->fov_deg            = ED_PHOTO_FOV_DEFAULT_DEG;
    ps->roll_deg           = 0.0f;
    ps->exposure_ev        = 0.0f;
}

void ed_photo_reset_params(EdPhotoState *ps) {
    if (!ps) return;
    ps->fov_deg       = ED_PHOTO_FOV_DEFAULT_DEG;
    ps->roll_deg      = 0.0f;
    ps->exposure_ev   = 0.0f;
    ps->grid          = ED_PHOTO_GRID_NONE;
    ps->letterbox     = false;
    ps->mood_override = false;
    ps->hide_bow      = true;
    ps->hide_hud      = true;
    ed_photo_set_speed(ps, ED_PHOTO_SPEED_FREEZE);
}

void ed_photo_set_active(EdPhotoState *ps, bool active, uint32_t current_mood_idx) {
    if (!ps) return;
    if (active && !ps->active) {
        ps->ui_hidden       = false;
        ps->capture_pending = false;
        ps->hide_hint_t     = 0.0f;
        ps->mood_override   = false;
        ps->mood_idx        = (uint8_t)(current_mood_idx < BOW_MOOD_COUNT
                                        ? current_mood_idx : BOW_MOOD_GOLDEN_HOUR);
        ed_photo_set_speed(ps, ED_PHOTO_SPEED_FREEZE);
    } else if (!active && ps->active) {
        ps->capture_pending = false;
        ps->ui_hidden       = false;
        ps->hide_hint_t     = 0.0f;
        ps->flash_t         = 0.0f;
    }
    ps->active = active;
}

void ed_photo_set_speed(EdPhotoState *ps, EdPhotoSpeed speed) {
    if (!ps) return;
    if ((uint8_t)speed >= (uint8_t)ED_PHOTO_SPEED_COUNT) {
        speed = ED_PHOTO_SPEED_FREEZE;
    }
    ps->speed_idx  = speed;
    ps->time_scale = k_speed_vals[speed];
}

void ed_photo_tick(EdPhotoState *ps, float dt_unscaled) {
    if (!ps) return;
    float dt = ph_clampf(dt_unscaled, 0.0f, 0.25f);
    if (ps->flash_t > 0.0f) {
        ps->flash_t -= dt / ED_PHOTO_FLASH_DUR_S;
        if (ps->flash_t < 0.0f) ps->flash_t = 0.0f;
    }
    if (ps->hide_hint_t > 0.0f) {
        ps->hide_hint_t -= dt;
        if (ps->hide_hint_t < 0.0f) ps->hide_hint_t = 0.0f;
    }
    ps->fov_deg     = ph_clampf(ps->fov_deg, ED_PHOTO_FOV_MIN_DEG, ED_PHOTO_FOV_MAX_DEG);
    ps->roll_deg    = ph_clampf(ps->roll_deg, ED_PHOTO_ROLL_MIN_DEG, ED_PHOTO_ROLL_MAX_DEG);
    ps->exposure_ev = ph_clampf(ps->exposure_ev, ED_PHOTO_EV_MIN, ED_PHOTO_EV_MAX);
}

float ed_photo_speed_value(EdPhotoSpeed speed) {
    if ((uint8_t)speed >= (uint8_t)ED_PHOTO_SPEED_COUNT) return 1.0f;
    return k_speed_vals[speed];
}

float ed_photo_time_scale(const EdPhotoState *ps) {
    if (!ps || !ps->active) return 1.0f;
    return ph_clampf(ps->time_scale, 0.0f, 1.0f);
}

float ed_photo_exposure_mult(const EdPhotoState *ps) {
    if (!ps || !ps->active) return 1.0f;
    return exp2f(ph_clampf(ps->exposure_ev, ED_PHOTO_EV_MIN, ED_PHOTO_EV_MAX));
}

float ed_photo_roll_rad(const EdPhotoState *ps) {
    if (!ps || !ps->active) return 0.0f;
    return ph_clampf(ps->roll_deg, ED_PHOTO_ROLL_MIN_DEG, ED_PHOTO_ROLL_MAX_DEG) *
           (k_photo_pi / 180.0f);
}

float ed_photo_fov_to_mm(float fov_deg) {
    float deg = ph_clampf(fov_deg, ED_PHOTO_FOV_MIN_DEG, ED_PHOTO_FOV_MAX_DEG);
    float half_rad = deg * (0.5f * k_photo_pi / 180.0f);
    float t = tanf(half_rad);
    if (t < 1e-4f) t = 1e-4f;
    return ED_PHOTO_SENSOR_HALF_MM / t;
}

float ed_photo_mm_to_fov(float focal_mm) {
    float mm = ph_clampf(focal_mm, 8.0f, 200.0f);
    float deg = 2.0f * atanf(ED_PHOTO_SENSOR_HALF_MM / mm) * (180.0f / k_photo_pi);
    return ph_clampf(deg, ED_PHOTO_FOV_MIN_DEG, ED_PHOTO_FOV_MAX_DEG);
}

const char *ed_photo_mood_label(uint32_t mood_idx) {
    if (mood_idx >= BOW_MOOD_COUNT) return k_mood_labels[0];
    return k_mood_labels[mood_idx];
}

void ed_photo_build_roll_mat4(float roll_deg, float out_m[16]) {
    if (!out_m) return;
    float r = ph_clampf(roll_deg, ED_PHOTO_ROLL_MIN_DEG, ED_PHOTO_ROLL_MAX_DEG) *
              (k_photo_pi / 180.0f);
    float c = cosf(r);
    float s = sinf(r);
    memset(out_m, 0, 16u * sizeof(float));
    out_m[0]  =  c;
    out_m[1]  =  s;
    out_m[4]  = -s;
    out_m[5]  =  c;
    out_m[10] = 1.0f;
    out_m[15] = 1.0f;
}

void ed_photo_apply_mood(const EdPhotoState *ps, BowMood *mood_io) {
    if (!ps || !ps->active || !mood_io) return;
    float mult = ed_photo_exposure_mult(ps);
    mood_io->post_params[0] *= mult;
}

EdRect ed_photo_frame_rect(float w_pt, float h_pt, bool letterbox) {
    if (w_pt <= 0.0f || h_pt <= 0.0f) return (EdRect){ 0.0f, 0.0f, 0.0f, 0.0f };
    if (!letterbox) return (EdRect){ 0.0f, 0.0f, w_pt, h_pt };
    float aspect = w_pt / h_pt;
    if (aspect < ED_PHOTO_CINEMA_ASPECT) {
        float inner_h = w_pt / ED_PHOTO_CINEMA_ASPECT;
        float bar_h   = 0.5f * (h_pt - inner_h);
        return (EdRect){ 0.0f, bar_h, w_pt, inner_h };
    }
    if (aspect > ED_PHOTO_CINEMA_ASPECT) {
        float inner_w = h_pt * ED_PHOTO_CINEMA_ASPECT;
        float bar_w   = 0.5f * (w_pt - inner_w);
        return (EdRect){ bar_w, 0.0f, inner_w, h_pt };
    }
    return (EdRect){ 0.0f, 0.0f, w_pt, h_pt };
}

EdRect ed_photo_drawer_rect(const EdPhotoState *ps, float w_pt, float h_pt) {
    if (!ps || !ps->active || ps->ui_hidden || ps->capture_pending) {
        return (EdRect){ 0.0f, 0.0f, 0.0f, 0.0f };
    }
    float m = ED_PHOTO_DRAWER_MARGIN_PT;
    float dw = fminf(ED_PHOTO_DRAWER_W_PT, fmaxf(200.0f, w_pt - 2.0f * m));
    float dh = fminf(ED_PHOTO_DRAWER_H_PT, fmaxf(220.0f, h_pt - 2.0f * m));
    float x = m;
    float y = h_pt - dh - m;
    switch (ps->corner) {
        case ED_PHOTO_CORNER_BOTTOM_LEFT:  x = m;            y = h_pt - dh - m; break;
        case ED_PHOTO_CORNER_BOTTOM_RIGHT: x = w_pt - dw - m; y = h_pt - dh - m; break;
        case ED_PHOTO_CORNER_TOP_LEFT:     x = m;            y = m;             break;
        case ED_PHOTO_CORNER_TOP_RIGHT:    x = w_pt - dw - m; y = m;             break;
        default: break;
    }
    return (EdRect){ x, y, dw, dh };
}

bool ed_photo_should_hide_bow(const EdPhotoState *ps) {
    return ps && ps->active && ps->hide_bow;
}

bool ed_photo_should_hide_hud(const EdPhotoState *ps) {
    return ps && ps->active && (ps->hide_hud || ps->capture_pending);
}

bool ed_photo_should_hide_ui(const EdPhotoState *ps) {
    return ps && ps->active && (ps->ui_hidden || ps->capture_pending);
}

/* -------------------------------------------------------------------------- */
/* 4. Input, Overlays & Floating Corner Drawer                                */
/* -------------------------------------------------------------------------- */

uint32_t ed_photo_handle_keys(EdPhotoState *ps, const EdInput *in) {
    if (!ps || !ps->active || !in) return ED_PHOTO_ACT_NONE;
    if (ed_ui_is_text_active()) return ED_PHOTO_ACT_NONE;
    if ((in->mods & (ED_MOD_CMD | ED_MOD_CTRL | ED_MOD_OPT)) != 0u) {
        return ED_PHOTO_ACT_NONE;
    }

    uint32_t act = ED_PHOTO_ACT_NONE;
    if (ed_ui_key_pressed(in, ED_KEY_H)) {
        ps->ui_hidden   = !ps->ui_hidden;
        ps->hide_hint_t = ps->ui_hidden ? 1.4f : 0.0f;
        act |= ED_PHOTO_ACT_TOGGLE_UI;
    }
    if (ed_ui_key_pressed(in, ED_KEY_RETURN) || ed_ui_key_pressed(in, ED_KEY_C)) {
        ed_photo_request_capture(ps);
        act |= ED_PHOTO_ACT_CAPTURE;
    }
    if (ed_ui_key_pressed(in, ED_KEY_ESC)) {
        act |= ED_PHOTO_ACT_CLOSE;
    }
    return act;
}

static void ph_draw_grid_lines(EdRect fr, float t0, float t1, float dpr) {
    if (fr.w < 8.0f || fr.h < 8.0f) return;
    float x0 = ed_ui_snap_pt(fr.x + fr.w * t0, dpr);
    float x1 = ed_ui_snap_pt(fr.x + fr.w * t1, dpr);
    float y0 = ed_ui_snap_pt(fr.y + fr.h * t0, dpr);
    float y1 = ed_ui_snap_pt(fr.y + fr.h * t1, dpr);
    float xr = fr.x + fr.w;
    float yb = fr.y + fr.h;

    const uint32_t shadow_col = 0x38000000u;
    const uint32_t line_col   = 0x52F2F4F8u;
    const uint32_t tick_col   = 0x99F0B24Cu;
    float w_line = dpr > 1.0f ? 0.75f : 1.0f;

    /* Subtle dark halo for readability over bright sky/sun */
    ed_ui_draw_line((EdVec2){ x0, fr.y }, (EdVec2){ x0, yb }, w_line + 1.0f, shadow_col, false);
    ed_ui_draw_line((EdVec2){ x1, fr.y }, (EdVec2){ x1, yb }, w_line + 1.0f, shadow_col, false);
    ed_ui_draw_line((EdVec2){ fr.x, y0 }, (EdVec2){ xr, y0 }, w_line + 1.0f, shadow_col, false);
    ed_ui_draw_line((EdVec2){ fr.x, y1 }, (EdVec2){ xr, y1 }, w_line + 1.0f, shadow_col, false);

    /* Crisp ivory hairlines */
    ed_ui_draw_line((EdVec2){ x0, fr.y }, (EdVec2){ x0, yb }, w_line, line_col, false);
    ed_ui_draw_line((EdVec2){ x1, fr.y }, (EdVec2){ x1, yb }, w_line, line_col, false);
    ed_ui_draw_line((EdVec2){ fr.x, y0 }, (EdVec2){ xr, y0 }, w_line, line_col, false);
    ed_ui_draw_line((EdVec2){ fr.x, y1 }, (EdVec2){ xr, y1 }, w_line, line_col, false);

    /* Delicate golden power-point ticks */
    const float xs[2] = { x0, x1 };
    const float ys[2] = { y0, y1 };
    const float tk = 5.0f;
    for (int ix = 0; ix < 2; ++ix) {
        for (int iy = 0; iy < 2; ++iy) {
            float cx = xs[ix], cy = ys[iy];
            ed_ui_draw_line((EdVec2){ cx - tk, cy }, (EdVec2){ cx + tk, cy }, 1.0f, tick_col, false);
            ed_ui_draw_line((EdVec2){ cx, cy - tk }, (EdVec2){ cx, cy + tk }, 1.0f, tick_col, false);
        }
    }
}

void ed_photo_draw_overlays(const EdPhotoState *ps, float w_pt, float h_pt,
                            bool include_grid) {
    if (!ps || !ps->active || w_pt <= 1.0f || h_pt <= 1.0f) return;

    EdUiLayer prev = ed_ui_get_layer();
    float dpr = ed_ui_get_dpr();
    EdRect fr = ed_photo_frame_rect(w_pt, h_pt, ps->letterbox);

    /* 2.39:1 cinema bars */
    if (ps->letterbox) {
        ed_ui_set_layer(ED_LAYER_CANVAS_FG);
        const uint32_t bar_col = 0xFF000000u;
        if (fr.y > 0.5f) {
            float bh = ed_ui_snap_pt(fr.y, dpr);
            ed_ui_draw_rect((EdRect){ 0.0f, 0.0f, w_pt, bh }, 0.0f, bar_col, 0u, 0.0f);
            ed_ui_draw_rect((EdRect){ 0.0f, h_pt - bh, w_pt, bh }, 0.0f, bar_col, 0u, 0.0f);
        } else if (fr.x > 0.5f) {
            float bw = ed_ui_snap_pt(fr.x, dpr);
            ed_ui_draw_rect((EdRect){ 0.0f, 0.0f, bw, h_pt }, 0.0f, bar_col, 0u, 0.0f);
            ed_ui_draw_rect((EdRect){ w_pt - bw, 0.0f, bw, h_pt }, 0.0f, bar_col, 0u, 0.0f);
        }
    }

    /* Composition guide (never drawn while snapping or when UI is hidden) */
    if (include_grid && !ps->capture_pending && ps->grid != ED_PHOTO_GRID_NONE) {
        ed_ui_set_layer(ED_LAYER_CANVAS_FG);
        if (ps->grid == ED_PHOTO_GRID_THIRDS) {
            ph_draw_grid_lines(fr, 1.0f / 3.0f, 2.0f / 3.0f, dpr);
        } else if (ps->grid == ED_PHOTO_GRID_GOLDEN) {
            ph_draw_grid_lines(fr, k_photo_phi_lo, k_photo_phi_hi, dpr);
        }
    }

    /* Subtle white shutter flash (quadratic ease-out, suppressed during capture) */
    if (!ps->capture_pending && ps->flash_t > 0.001f) {
        ed_ui_set_layer(ED_LAYER_OVERLAY);
        float a = ps->flash_t * ps->flash_t * ED_PHOTO_FLASH_PEAK_ALPHA;
        uint32_t col = ed_col_with_alpha(0xFFFFFFFFu, a);
        ed_ui_draw_rect((EdRect){ 0.0f, 0.0f, w_pt, h_pt }, 0.0f, col, 0u, 0.0f);
    }

    ed_ui_set_layer(prev);
}

uint32_t ed_photo_draw(EdPhotoState *ps, const EdInput *in,
                       float w_pt, float h_pt, float dt_unscaled) {
    if (!ps || !ps->active) return ED_PHOTO_ACT_NONE;

    ed_photo_tick(ps, dt_unscaled);
    uint32_t act = ed_photo_handle_keys(ps, in);

    bool show_ui = !ps->ui_hidden && !ps->capture_pending;
    ed_photo_draw_overlays(ps, w_pt, h_pt, show_ui);

    if (!show_ui) {
        /* Brief fading whisper when user presses H, never during capture_pending */
        if (ps->ui_hidden && !ps->capture_pending && ps->hide_hint_t > 0.01f) {
            EdUiLayer prev = ed_ui_get_layer();
            ed_ui_set_layer(ED_LAYER_OVERLAY);
            float a = ph_clampf(ps->hide_hint_t / 0.6f, 0.0f, 1.0f);
            const char *msg = "UI hidden  ·  H show  ·  C / Enter capture";
            float tw = ed_ui_measure_text(msg, ED_FONT_UI_SM) + 20.0f;
            EdRect pill = { 0.5f * (w_pt - tw), h_pt - 34.0f, tw, 22.0f };
            ed_ui_draw_rect(pill, 11.0f,
                            ed_col_with_alpha(0xFF0D0F13u, 0.72f * a),
                            ed_col_with_alpha(0xFFFFFFFFu, 0.14f * a), 0.75f);
            ed_ui_label_at(pill, msg, ED_FONT_UI_SM,
                           ed_col_with_alpha(ED_COL_TEXT_PRIMARY, 0.90f * a), 0);
            ed_ui_set_layer(prev);
        }
        return act;
    }

    EdRect dr = ed_photo_drawer_rect(ps, w_pt, h_pt);
    if (!ed_ui_popup_begin("##ed_photo_drawer", dr)) {
        return act;
    }

    /* Header row: title + corner cycle + hide (H) + close */
    {
        static const float hw[4] = { 1.0f, 0.22f, 0.24f, 0.18f };
        ed_ui_row_begin(4, hw);
        ed_ui_label("PHOTO MODE", ED_FONT_UI_SEMI, ED_COL_GOLD);
        if (ed_ui_button(k_corner_glyphs[ps->corner % ED_PHOTO_CORNER_COUNT], ED_BTN_GHOST)) {
            ps->corner = (EdPhotoCorner)(((uint8_t)ps->corner + 1u) % (uint8_t)ED_PHOTO_CORNER_COUNT);
        }
        if (ed_ui_is_item_hovered()) ed_ui_tooltip("Move drawer to next corner");
        if (ed_ui_button("H", ED_BTN_GHOST)) {
            ps->ui_hidden   = true;
            ps->hide_hint_t = 1.4f;
            act |= ED_PHOTO_ACT_TOGGLE_UI;
        }
        if (ed_ui_is_item_hovered()) ed_ui_tooltip("Hide UI (H)");
        if (ed_ui_button("x##ph_close", ED_BTN_GHOST)) {
            act |= ED_PHOTO_ACT_CLOSE;
        }
        if (ed_ui_is_item_hovered()) ed_ui_tooltip("Exit Photo Mode (Esc)");
        ed_ui_row_end();
    }
    ed_ui_separator();

    /* Time: Freeze / Slow-Mo */
    ed_ui_label("TIME", ED_FONT_UI_SM, ED_COL_TEXT_MUTED);
    ed_ui_row_begin((int)ED_PHOTO_SPEED_COUNT, NULL);
    for (uint32_t i = 0u; i < ED_PHOTO_SPEED_COUNT; ++i) {
        bool sel = ((uint32_t)ps->speed_idx == i);
        if (ed_ui_chip(k_speed_labels[i], sel) && !sel) {
            ed_photo_set_speed(ps, (EdPhotoSpeed)i);
            act |= ED_PHOTO_ACT_SPEED_CHANGED;
        }
    }
    ed_ui_row_end();

    ed_ui_spacing(2.0f);

    /* Lens & Camera: FOV + mm readout + prime chips + Roll + Exposure EV */
    {
        float mm = ed_photo_fov_to_mm(ps->fov_deg);
        static const float lw[2] = { 1.0f, 1.0f };
        ed_ui_row_begin(2, lw);
        ed_ui_label("LENS", ED_FONT_UI_SM, ED_COL_TEXT_MUTED);
        ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_SECONDARY,
                        "%.0fmm  (%.0f°)", (double)mm, (double)ps->fov_deg);
        ed_ui_row_end();

        if (ed_ui_slider_f32("FOV", &ps->fov_deg,
                             ED_PHOTO_FOV_MIN_DEG, ED_PHOTO_FOV_MAX_DEG,
                             "%.1f°", ED_PHOTO_FOV_DEFAULT_DEG) & ED_EDIT_CHANGED) {
            act |= ED_PHOTO_ACT_CAM_CHANGED;
        }

        ed_ui_row_begin((int)ED_PHOTO_PRIME_COUNT, NULL);
        for (uint32_t i = 0u; i < ED_PHOTO_PRIME_COUNT; ++i) {
            float target_fov = ed_photo_mm_to_fov(k_prime_mm[i]);
            bool sel = fabsf(ps->fov_deg - target_fov) < 1.2f;
            if (ed_ui_chip(k_prime_labels[i], sel)) {
                ps->fov_deg = target_fov;
                act |= ED_PHOTO_ACT_CAM_CHANGED;
            }
        }
        ed_ui_row_end();

        if (ed_ui_slider_f32("Roll", &ps->roll_deg,
                             ED_PHOTO_ROLL_MIN_DEG, ED_PHOTO_ROLL_MAX_DEG,
                             "%+.1f°", 0.0f) & ED_EDIT_CHANGED) {
            act |= ED_PHOTO_ACT_CAM_CHANGED;
        }

        if (ed_ui_slider_f32("Exposure", &ps->exposure_ev,
                             ED_PHOTO_EV_MIN, ED_PHOTO_EV_MAX,
                             "%+.2f EV", 0.0f) & ED_EDIT_CHANGED) {
            act |= ED_PHOTO_ACT_CAM_CHANGED;
        }
    }

    ed_ui_spacing(2.0f);

    /* Atmosphere: BowMood quick-pick */
    ed_ui_label("ATMOSPHERE", ED_FONT_UI_SM, ED_COL_TEXT_MUTED);
    ed_ui_row_begin((int)BOW_MOOD_COUNT, NULL);
    for (uint32_t i = 0u; i < BOW_MOOD_COUNT; ++i) {
        bool sel = (ps->mood_idx == (uint8_t)i) && ps->mood_override;
        if (ed_ui_chip(k_mood_labels[i], sel)) {
            ps->mood_idx      = (uint8_t)i;
            ps->mood_override = true;
            act |= ED_PHOTO_ACT_MOOD_CHANGED;
        }
    }
    ed_ui_row_end();

    ed_ui_spacing(2.0f);

    /* Framing: Grid + 2.39:1 Letterbox */
    ed_ui_label("FRAMING", ED_FONT_UI_SM, ED_COL_TEXT_MUTED);
    ed_ui_row_begin((int)ED_PHOTO_GRID_COUNT + 1, NULL);
    for (uint32_t i = 0u; i < ED_PHOTO_GRID_COUNT; ++i) {
        bool sel = ((uint32_t)ps->grid == i);
        if (ed_ui_chip(k_grid_labels[i], sel) && !sel) {
            ps->grid = (EdPhotoGrid)i;
            act |= ED_PHOTO_ACT_VIS_CHANGED;
        }
    }
    if (ed_ui_chip("2.39:1", ps->letterbox)) {
        ps->letterbox = !ps->letterbox;
        act |= ED_PHOTO_ACT_VIS_CHANGED;
    }
    ed_ui_row_end();

    /* Visibility toggles */
    ed_ui_row_begin(2, NULL);
    if (ed_ui_toggle("Hide Bow", &ps->hide_bow)) act |= ED_PHOTO_ACT_VIS_CHANGED;
    if (ed_ui_toggle("Hide HUD", &ps->hide_hud)) act |= ED_PHOTO_ACT_VIS_CHANGED;
    ed_ui_row_end();

    ed_ui_separator();

    /* Capture + Reset */
    {
        static const float cw[2] = { 1.0f, 0.36f };
        ed_ui_row_begin(2, cw);
        if (ed_ui_button("Capture PNG  [C]", ED_BTN_PRIMARY)) {
            ed_photo_request_capture(ps);
            act |= ED_PHOTO_ACT_CAPTURE;
        }
        if (ed_ui_is_item_hovered()) {
            ed_ui_tooltip("Save full-res PNG to ~/Desktop (Enter / C)");
        }
        if (ed_ui_button("Reset", ED_BTN_DEFAULT)) {
            ed_photo_reset_params(ps);
            act |= ED_PHOTO_ACT_RESET | ED_PHOTO_ACT_CAM_CHANGED |
                   ED_PHOTO_ACT_SPEED_CHANGED | ED_PHOTO_ACT_MOOD_CHANGED |
                   ED_PHOTO_ACT_VIS_CHANGED;
        }
        ed_ui_row_end();
    }

    if (ps->last_capture_path[0] != '\0') {
        ed_ui_label_fmt(ED_FONT_UI_SM,
                        ps->last_capture_ok ? ED_COL_TEXT_MUTED : ED_COL_ERR,
                        "%s", ph_basename(ps->last_capture_path));
    } else {
        ed_ui_label("Saves to ~/Desktop/sunstring_*.png", ED_FONT_UI_SM, ED_COL_TEXT_MUTED);
    }

    ed_ui_popup_end();
    return act;
}

/* -------------------------------------------------------------------------- */
/* 5. Full-Resolution ImageIO PNG Capture                                     */
/* -------------------------------------------------------------------------- */

void ed_photo_request_capture(EdPhotoState *ps) {
    if (!ps) return;
    ps->capture_pending = true;
    ps->hide_hint_t     = 0.0f;
}

void ed_photo_trigger_flash(EdPhotoState *ps) {
    if (!ps) return;
    ps->flash_t = 1.0f;
}

bool ed_photo_make_output_path(char *out_path, size_t cap, const char *dir_override) {
    if (!out_path || cap < 32u) return false;
    @autoreleasepool {
        NSString *dir = nil;
        if (dir_override && dir_override[0] != '\0') {
            dir = [[NSString stringWithUTF8String:dir_override] stringByExpandingTildeInPath];
        } else {
            dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Desktop"];
        }
        if (!dir || dir.length == 0u) return false;

        NSFileManager *fm = [NSFileManager defaultManager];
        NSError *err = nil;
        if (![fm fileExistsAtPath:dir]) {
            if (![fm createDirectoryAtPath:dir withIntermediateDirectories:YES
                                attributes:nil error:&err]) {
                return false;
            }
        }

        time_t now = time(NULL);
        struct tm lt;
        localtime_r(&now, &lt);
        char stamp[32];
        if (strftime(stamp, sizeof(stamp), "%Y%m%d_%H%M%S", &lt) == 0u) {
            snprintf(stamp, sizeof(stamp), "00000000_000000");
        }

        NSString *base = [NSString stringWithFormat:@"sunstring_%s", stamp];
        NSString *cand = [dir stringByAppendingPathComponent:[base stringByAppendingString:@".png"]];
        for (uint32_t i = 1u; i < 1000u && [fm fileExistsAtPath:cand]; ++i) {
            NSString *name = [NSString stringWithFormat:@"%@_%02u.png", base, i];
            cand = [dir stringByAppendingPathComponent:name];
        }

        const char *utf8 = cand.fileSystemRepresentation;
        if (!utf8 || strlen(utf8) >= cap) return false;
        ph_copy_str(out_path, cap, utf8);
        return true;
    }
}

static void ph_stamp_letterbox_rgba8(uint8_t *rgba, uint32_t w, uint32_t h) {
    if (!rgba || w == 0u || h == 0u) return;
    EdRect fr = ed_photo_frame_rect((float)w, (float)h, true);
    size_t row_bytes = (size_t)w * 4u;

    if (fr.y >= 1.0f) {
        uint32_t bar_h = (uint32_t)lroundf(fr.y);
        if (bar_h * 2u >= h) return;
        for (uint32_t y = 0u; y < bar_h; ++y) {
            uint8_t *top = rgba + (size_t)y * row_bytes;
            uint8_t *bot = rgba + (size_t)(h - 1u - y) * row_bytes;
            for (uint32_t x = 0u; x < w; ++x) {
                size_t o = (size_t)x * 4u;
                top[o + 0u] = 0u; top[o + 1u] = 0u; top[o + 2u] = 0u; top[o + 3u] = 255u;
                bot[o + 0u] = 0u; bot[o + 1u] = 0u; bot[o + 2u] = 0u; bot[o + 3u] = 255u;
            }
        }
    } else if (fr.x >= 1.0f) {
        uint32_t bar_w = (uint32_t)lroundf(fr.x);
        if (bar_w * 2u >= w) return;
        for (uint32_t y = 0u; y < h; ++y) {
            uint8_t *row = rgba + (size_t)y * row_bytes;
            for (uint32_t x = 0u; x < bar_w; ++x) {
                size_t lo = (size_t)x * 4u;
                size_t ro = (size_t)(w - 1u - x) * 4u;
                row[lo + 0u] = 0u; row[lo + 1u] = 0u; row[lo + 2u] = 0u; row[lo + 3u] = 255u;
                row[ro + 0u] = 0u; row[ro + 1u] = 0u; row[ro + 2u] = 0u; row[ro + 3u] = 255u;
            }
        }
    }
}

static bool ph_write_png_rgba8(const uint8_t *rgba, uint32_t w, uint32_t h, const char *path) {
    if (!rgba || w == 0u || h == 0u || !path || path[0] == '\0') return false;
    @autoreleasepool {
        size_t row_bytes = (size_t)w * 4u;
        size_t total     = row_bytes * (size_t)h;
        CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        if (!cs) return false;
        CGDataProviderRef prov = CGDataProviderCreateWithData(NULL, rgba, total, NULL);
        if (!prov) {
            CGColorSpaceRelease(cs);
            return false;
        }
        CGBitmapInfo info = (CGBitmapInfo)kCGImageAlphaNoneSkipLast |
                            (CGBitmapInfo)kCGBitmapByteOrder32Big;
        CGImageRef img = CGImageCreate((size_t)w, (size_t)h, 8u, 32u, row_bytes,
                                       cs, info, prov, NULL, false,
                                       kCGRenderingIntentDefault);
        CGDataProviderRelease(prov);
        CGColorSpaceRelease(cs);
        if (!img) return false;

        NSString *ns_path = [NSString stringWithUTF8String:path];
        bool ok = false;
        if (ns_path) {
            NSURL *url = [NSURL fileURLWithPath:ns_path];
            CGImageDestinationRef dst = CGImageDestinationCreateWithURL(
                (__bridge CFURLRef)url,
                (__bridge CFStringRef)UTTypePNG.identifier,
                1u, NULL);
            if (dst) {
                CGImageDestinationAddImage(dst, img, NULL);
                ok = CGImageDestinationFinalize(dst);
                CFRelease(dst);
            }
        }
        CGImageRelease(img);
        return ok;
    }
}

static void ph_finish_capture(EdPhotoState *ps, bool ok, const char *path,
                              char *out_path, size_t out_cap) {
    if (out_path && out_cap > 0u) {
        ph_copy_str(out_path, out_cap, ok ? path : "");
    }
    if (!ps) return;
    ps->capture_pending = false;
    ps->last_capture_ok = ok;
    if (ok && path) {
        ph_copy_str(ps->last_capture_path, sizeof(ps->last_capture_path), path);
        ps->capture_count++;
        ed_photo_trigger_flash(ps);
        ed_ui_toast(ED_TOAST_OK, "Saved %s", ph_basename(path));
    } else {
        ed_ui_toast(ED_TOAST_ERR, "Photo capture failed");
    }
}

bool ed_photo_capture_pixels(EdPhotoState *ps,
                             const void *pixels,
                             uint32_t width, uint32_t height,
                             size_t bytes_per_row,
                             bool is_bgra,
                             bool bake_letterbox,
                             const char *explicit_path_or_null,
                             char *out_path, size_t out_cap) {
    if (!pixels || width == 0u || height == 0u || bytes_per_row < (size_t)width * 4u) {
        ph_finish_capture(ps, false, NULL, out_path, out_cap);
        return false;
    }
    if ((uint64_t)width * (uint64_t)height > (uint64_t)(16384u * 16384u)) {
        ph_finish_capture(ps, false, NULL, out_path, out_cap);
        return false;
    }

    char path[ED_PHOTO_PATH_CAP];
    if (explicit_path_or_null && explicit_path_or_null[0] != '\0') {
        ph_copy_str(path, sizeof(path), explicit_path_or_null);
    } else {
        const char *dir = (ps && ps->output_dir[0] != '\0') ? ps->output_dir : NULL;
        if (!ed_photo_make_output_path(path, sizeof(path), dir)) {
            ph_finish_capture(ps, false, NULL, out_path, out_cap);
            return false;
        }
    }

    size_t dst_row = (size_t)width * 4u;
    uint8_t *rgba = (uint8_t *)malloc(dst_row * (size_t)height);
    if (!rgba) {
        ph_finish_capture(ps, false, NULL, out_path, out_cap);
        return false;
    }

    const uint8_t *src = (const uint8_t *)pixels;
    for (uint32_t y = 0u; y < height; ++y) {
        const uint8_t *sr = src + (size_t)y * bytes_per_row;
        uint8_t *dr       = rgba + (size_t)y * dst_row;
        if (is_bgra) {
            for (uint32_t x = 0u; x < width; ++x) {
                size_t o = (size_t)x * 4u;
                dr[o + 0u] = sr[o + 2u];
                dr[o + 1u] = sr[o + 1u];
                dr[o + 2u] = sr[o + 0u];
                dr[o + 3u] = 255u;
            }
        } else {
            for (uint32_t x = 0u; x < width; ++x) {
                size_t o = (size_t)x * 4u;
                dr[o + 0u] = sr[o + 0u];
                dr[o + 1u] = sr[o + 1u];
                dr[o + 2u] = sr[o + 2u];
                dr[o + 3u] = 255u;
            }
        }
    }

    if (bake_letterbox) {
        ph_stamp_letterbox_rgba8(rgba, width, height);
    }

    bool ok = ph_write_png_rgba8(rgba, width, height, path);
    free(rgba);
    ph_finish_capture(ps, ok, path, out_path, out_cap);
    return ok;
}

bool ed_photo_capture_texture(EdPhotoState *ps,
                              id<MTLTexture> tex,
                              id<MTLCommandQueue> queue_or_null,
                              bool bake_letterbox,
                              const char *explicit_path_or_null,
                              char *out_path, size_t out_cap) {
    if (!tex || tex.width == 0u || tex.height == 0u) {
        ph_finish_capture(ps, false, NULL, out_path, out_cap);
        return false;
    }

    MTLPixelFormat fmt = tex.pixelFormat;
    bool is_bgra = (fmt == MTLPixelFormatBGRA8Unorm || fmt == MTLPixelFormatBGRA8Unorm_sRGB);
    bool is_rgba = (fmt == MTLPixelFormatRGBA8Unorm || fmt == MTLPixelFormatRGBA8Unorm_sRGB);
    bool is_f16  = (fmt == MTLPixelFormatRGBA16Float);
    if (!is_bgra && !is_rgba && !is_f16) {
        ph_finish_capture(ps, false, NULL, out_path, out_cap);
        return false;
    }

    uint32_t w = (uint32_t)tex.width;
    uint32_t h = (uint32_t)tex.height;
    size_t bpp = is_f16 ? 8u : 4u;
    size_t bpr = ((size_t)w * bpp + 255u) & ~(size_t)255u;
    size_t total = bpr * (size_t)h;

    @autoreleasepool {
        id<MTLBuffer> staging = nil;
        uint8_t *heap_buf = NULL;
        const void *raw = NULL;

        if (tex.storageMode == MTLStorageModePrivate) {
            if (!queue_or_null || !tex.device) {
                ph_finish_capture(ps, false, NULL, out_path, out_cap);
                return false;
            }
            staging = [tex.device newBufferWithLength:total options:MTLResourceStorageModeShared];
            if (!staging) {
                ph_finish_capture(ps, false, NULL, out_path, out_cap);
                return false;
            }
            id<MTLCommandBuffer> cb = [queue_or_null commandBuffer];
            id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
            if (!cb || !blit) {
                ph_finish_capture(ps, false, NULL, out_path, out_cap);
                return false;
            }
            [blit copyFromTexture:tex
                      sourceSlice:0
                      sourceLevel:0
                     sourceOrigin:MTLOriginMake(0, 0, 0)
                       sourceSize:MTLSizeMake(w, h, 1)
                         toBuffer:staging
                destinationOffset:0
           destinationBytesPerRow:bpr
         destinationBytesPerImage:total];
            [blit endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            raw = staging.contents;
        } else {
            heap_buf = (uint8_t *)malloc(total);
            if (!heap_buf) {
                ph_finish_capture(ps, false, NULL, out_path, out_cap);
                return false;
            }
            [tex getBytes:heap_buf
              bytesPerRow:bpr
               fromRegion:MTLRegionMake2D(0, 0, w, h)
              mipmapLevel:0];
            raw = heap_buf;
        }

        bool ok = false;
        if (is_f16) {
            size_t u8_bpr = (size_t)w * 4u;
            uint8_t *u8 = (uint8_t *)malloc(u8_bpr * (size_t)h);
            if (u8) {
                const uint8_t *src = (const uint8_t *)raw;
                for (uint32_t y = 0u; y < h; ++y) {
                    const uint16_t *sr = (const uint16_t *)(src + (size_t)y * bpr);
                    uint8_t *dr        = u8 + (size_t)y * u8_bpr;
                    for (uint32_t x = 0u; x < w; ++x) {
                        size_t o = (size_t)x * 4u;
                        dr[o + 0u] = ph_u8_from_f01(ph_lin_to_srgb(ph_f16_to_f32(sr[o + 0u])));
                        dr[o + 1u] = ph_u8_from_f01(ph_lin_to_srgb(ph_f16_to_f32(sr[o + 1u])));
                        dr[o + 2u] = ph_u8_from_f01(ph_lin_to_srgb(ph_f16_to_f32(sr[o + 2u])));
                        dr[o + 3u] = 255u;
                    }
                }
                ok = ed_photo_capture_pixels(ps, u8, w, h, u8_bpr, false,
                                             bake_letterbox, explicit_path_or_null,
                                             out_path, out_cap);
                free(u8);
            } else {
                ph_finish_capture(ps, false, NULL, out_path, out_cap);
            }
        } else {
            ok = ed_photo_capture_pixels(ps, raw, w, h, bpr, is_bgra,
                                         bake_letterbox, explicit_path_or_null,
                                         out_path, out_cap);
        }

        free(heap_buf);
        return ok;
    }
}