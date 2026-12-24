/*
 * bow — Interactive Weapon Feel & Ballistics Workbench (`ed_bow_tuner.m`)
 *
 * Compiles cleanly under:
 *   clang -std=c23 -fobjc-arc -O3 -Wall -Wextra -Werror -I bow_mac/mac -c
 */

#import <Foundation/Foundation.h>

#include "ed_bow_tuner.h"

#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define BT_PI_F     3.14159265358979323846f
#define BT_DEG2RAD  (BT_PI_F / 180.0f)
#define BT_RAD2DEG  (180.0f / BT_PI_F)

/* -------------------------------------------------------------------------- */
/* 1. Static Metadata & 3 Presets                                             */
/* -------------------------------------------------------------------------- */

static const char *const k_arrow_names[ED_BOW_ARROW_COUNT] = {
    "Starlight",
    "Solar",
    "Vortex",
    "Gale Volley",
    "Storm Arc",
    "Astral-Rime"
};

static const char *const k_arrow_short[ED_BOW_ARROW_COUNT] = {
    "Star",
    "Solar",
    "Vortex",
    "Gale",
    "Storm",
    "Rime"
};

static const char *const k_arrow_keys[ED_BOW_ARROW_COUNT] = {
    "starlight",
    "solar",
    "vortex",
    "gale_volley",
    "storm_arc",
    "astral_rime"
};

/* Distinct sRGB 0xAARRGGBB accents tuned for obsidian-slate canvas */
static const uint32_t k_arrow_colors[ED_BOW_ARROW_COUNT] = {
    0xFFF5E6C4u, /* Starlight   — warm ivory-gold */
    0xFFFF7A29u, /* Solar       — blazing ember-orange */
    0xFFA78BFAu, /* Vortex      — astral violet */
    0xFF34D399u, /* Gale Volley — wind jade */
    0xFFFBBF24u, /* Storm Arc   — storm amber-gold */
    0xFF7DD3FCu  /* Astral-Rime — pale frost-silver */
};

static const char *const k_preset_names[ED_BOW_PRESET_COUNT] = {
    "Balanced",
    "Longbow Sniper",
    "Unhinged Arcade"
};

static const char *const k_preset_short[ED_BOW_PRESET_COUNT] = {
    "Balanced",
    "Sniper",
    "Arcade"
};

static const char *const k_curve_names[ED_BOW_CURVE_COUNT] = {
    "Linear",
    "Ease-Out",
    "Compound"
};

static const char *const k_curve_keys[ED_BOW_CURVE_COUNT] = {
    "linear",
    "ease_out",
    "compound"
};

static const EdArrowTuning k_preset_balanced[ED_BOW_ARROW_COUNT] = {
    /* Starlight: crisp, accurate primary pierce arrow */
    {
        .min_speed_mps = 28.0f, .max_speed_mps = 92.0f, .gravity_scale = 0.85f,
        .draw_time_s = 0.55f, .perfect_start = 0.90f, .perfect_window_s = 0.16f,
        .perfect_speed_mult = 1.18f, .perfect_dmg_mult = 1.35f,
        .base_damage = 42.0f, .weakpoint_mult = 2.25f, .aoe_radius_m = 0.0f,
        .cooldown_s = 0.0f, .knockback = 6.5f,
        .curve_power = 2.0f, .letoff_frac = 0.65f, .letoff_peak_t = 0.58f,
        .curve = ED_BOW_CURVE_EASE_OUT
    },
    /* Solar: heavy explosive sun-lance */
    {
        .min_speed_mps = 22.0f, .max_speed_mps = 74.0f, .gravity_scale = 1.15f,
        .draw_time_s = 0.78f, .perfect_start = 0.92f, .perfect_window_s = 0.14f,
        .perfect_speed_mult = 1.16f, .perfect_dmg_mult = 1.40f,
        .base_damage = 85.0f, .weakpoint_mult = 1.75f, .aoe_radius_m = 6.5f,
        .cooldown_s = 3.2f, .knockback = 18.0f,
        .curve_power = 2.2f, .letoff_frac = 0.68f, .letoff_peak_t = 0.56f,
        .curve = ED_BOW_CURVE_COMPOUND
    },
    /* Vortex: gravity-well singularity shot */
    {
        .min_speed_mps = 20.0f, .max_speed_mps = 66.0f, .gravity_scale = 0.95f,
        .draw_time_s = 0.72f, .perfect_start = 0.90f, .perfect_window_s = 0.16f,
        .perfect_speed_mult = 1.14f, .perfect_dmg_mult = 1.30f,
        .base_damage = 48.0f, .weakpoint_mult = 1.50f, .aoe_radius_m = 9.0f,
        .cooldown_s = 5.5f, .knockback = 14.0f,
        .curve_power = 1.9f, .letoff_frac = 0.62f, .letoff_peak_t = 0.60f,
        .curve = ED_BOW_CURVE_COMPOUND
    },
    /* Gale Volley: fast-drawing wind fan */
    {
        .min_speed_mps = 30.0f, .max_speed_mps = 84.0f, .gravity_scale = 0.65f,
        .draw_time_s = 0.42f, .perfect_start = 0.86f, .perfect_window_s = 0.18f,
        .perfect_speed_mult = 1.15f, .perfect_dmg_mult = 1.25f,
        .base_damage = 28.0f, .weakpoint_mult = 1.80f, .aoe_radius_m = 3.2f,
        .cooldown_s = 1.8f, .knockback = 12.0f,
        .curve_power = 1.8f, .letoff_frac = 0.55f, .letoff_peak_t = 0.55f,
        .curve = ED_BOW_CURVE_LINEAR
    },
    /* Storm Arc: flat, blistering chain-lightning bolt */
    {
        .min_speed_mps = 36.0f, .max_speed_mps = 112.0f, .gravity_scale = 0.45f,
        .draw_time_s = 0.68f, .perfect_start = 0.93f, .perfect_window_s = 0.12f,
        .perfect_speed_mult = 1.22f, .perfect_dmg_mult = 1.45f,
        .base_damage = 64.0f, .weakpoint_mult = 2.10f, .aoe_radius_m = 5.5f,
        .cooldown_s = 4.0f, .knockback = 9.0f,
        .curve_power = 2.4f, .letoff_frac = 0.70f, .letoff_peak_t = 0.55f,
        .curve = ED_BOW_CURVE_COMPOUND
    },
    /* Astral-Rime: crystalline shatter / freeze arrow */
    {
        .min_speed_mps = 25.0f, .max_speed_mps = 80.0f, .gravity_scale = 1.00f,
        .draw_time_s = 0.62f, .perfect_start = 0.89f, .perfect_window_s = 0.15f,
        .perfect_speed_mult = 1.16f, .perfect_dmg_mult = 1.35f,
        .base_damage = 54.0f, .weakpoint_mult = 2.00f, .aoe_radius_m = 5.0f,
        .cooldown_s = 3.8f, .knockback = 8.0f,
        .curve_power = 2.0f, .letoff_frac = 0.60f, .letoff_peak_t = 0.58f,
        .curve = ED_BOW_CURVE_EASE_OUT
    }
};

/* -------------------------------------------------------------------------- */
/* 2. Small Scalar Helpers                                                    */
/* -------------------------------------------------------------------------- */

static inline float bt_clampf(float v, float lo, float hi, float fallback) {
    if (!isfinite(v)) return fallback;
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

static inline float bt_smoothstep(float e0, float e1, float x) {
    if (e1 <= e0 + 1e-6f) return (x >= e1) ? 1.0f : 0.0f;
    float t = (x - e0) / (e1 - e0);
    if (t < 0.0f) t = 0.0f;
    if (t > 1.0f) t = 1.0f;
    return t * t * (3.0f - 2.0f * t);
}

static inline double bt_round3(float v) {
    return round((double)v * 1000.0) / 1000.0;
}

static void bt_set_status(EdBowTuner *t, bool is_err, const char *fmt, ...)
    __attribute__((format(printf, 3, 4)));

static void bt_set_status(EdBowTuner *t, bool is_err, const char *fmt, ...) {
    if (!t) return;
    t->status_is_err = is_err;
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(t->status, sizeof(t->status), fmt, ap);
    va_end(ap);
}

static void bt_notify_change(EdBowTuner *t, uint32_t mask, EdBowTunerAction *io_act) {
    if (!t) return;
    t->dirty = true;
    t->dirty_mask |= (mask & BOW_ARROW_MASK_ALL);
    if (t->live_apply && t->on_apply) {
        uint32_t send_mask = t->dirty_mask ? t->dirty_mask : (mask & BOW_ARROW_MASK_ALL);
        t->on_apply(&t->tuning, send_mask, t->apply_user);
        t->dirty_mask = 0u;
        if (io_act && *io_act == ED_BOW_ACT_NONE) *io_act = ED_BOW_ACT_APPLIED;
    } else if (io_act && *io_act == ED_BOW_ACT_NONE) {
        *io_act = ED_BOW_ACT_CHANGED;
    }
}

/* -------------------------------------------------------------------------- */
/* 3. Lifecycle, Presets & Metadata                                           */
/* -------------------------------------------------------------------------- */

void ed_bow_tuning_sanitize_arrow(EdArrowTuning *a) {
    if (!a) return;
    a->min_speed_mps      = bt_clampf(a->min_speed_mps,      5.0f,  160.0f, 25.0f);
    a->max_speed_mps      = bt_clampf(a->max_speed_mps,      15.0f, 240.0f, 85.0f);
    if (a->max_speed_mps < a->min_speed_mps) {
        a->max_speed_mps = a->min_speed_mps;
    }
    a->gravity_scale      = bt_clampf(a->gravity_scale,      0.0f,  3.0f,   1.0f);
    a->draw_time_s        = bt_clampf(a->draw_time_s,        0.10f, 2.50f,  0.60f);
    a->perfect_start      = bt_clampf(a->perfect_start,      0.65f, 1.00f,  0.90f);
    a->perfect_window_s   = bt_clampf(a->perfect_window_s,   0.03f, 0.60f,  0.15f);
    a->perfect_speed_mult = bt_clampf(a->perfect_speed_mult, 1.00f, 1.60f,  1.18f);
    a->perfect_dmg_mult   = bt_clampf(a->perfect_dmg_mult,   1.00f, 2.50f,  1.35f);
    a->base_damage        = bt_clampf(a->base_damage,        1.0f,  500.0f, 45.0f);
    a->weakpoint_mult     = bt_clampf(a->weakpoint_mult,     1.0f,  6.0f,   2.0f);
    a->aoe_radius_m       = bt_clampf(a->aoe_radius_m,       0.0f,  25.0f,  0.0f);
    a->cooldown_s         = bt_clampf(a->cooldown_s,         0.0f,  20.0f,  0.0f);
    a->knockback          = bt_clampf(a->knockback,          0.0f,  60.0f,  8.0f);
    a->curve_power        = bt_clampf(a->curve_power,        1.10f, 4.00f,  2.0f);
    a->letoff_frac        = bt_clampf(a->letoff_frac,        0.20f, 0.85f,  0.65f);
    a->letoff_peak_t      = bt_clampf(a->letoff_peak_t,      0.30f, 0.80f,  0.58f);
    if ((uint8_t)a->curve >= (uint8_t)ED_BOW_CURVE_COUNT) {
        a->curve = ED_BOW_CURVE_EASE_OUT;
    }
    a->pad0 = 0u;
    a->pad1 = 0u;
    a->pad2 = 0u;
}

void ed_bow_tuning_fill_preset(EdBowTuningSet *out, EdBowPreset preset) {
    if (!out) return;
    memset(out, 0, sizeof(*out));
    if ((uint8_t)preset >= (uint8_t)ED_BOW_PRESET_COUNT) {
        preset = ED_BOW_PRESET_BALANCED;
    }
    out->base_gravity    = ED_BOW_BASE_GRAVITY;
    out->launch_height_m = ED_BOW_DEFAULT_LAUNCH_H_M;
    out->preset          = preset;

    for (uint32_t i = 0u; i < ED_BOW_ARROW_COUNT; ++i) {
        EdArrowTuning a = k_preset_balanced[i];
        if (preset == ED_BOW_PRESET_SNIPER) {
            /* Longbow Sniper: blistering flat arcs, deliberate draw, lethal crits */
            a.min_speed_mps      *= 1.15f;
            a.max_speed_mps      *= 1.42f;
            a.gravity_scale      *= 0.52f;
            a.draw_time_s        *= 1.45f;
            a.perfect_start       = 0.94f;
            a.perfect_window_s   *= 0.62f;
            a.perfect_speed_mult  = 1.26f;
            a.perfect_dmg_mult    = 1.65f;
            a.base_damage        *= 1.35f;
            a.weakpoint_mult     *= 1.45f;
            a.aoe_radius_m       *= 0.75f;
            a.cooldown_s         *= 1.20f;
            a.knockback          *= 1.30f;
            a.curve               = ED_BOW_CURVE_COMPOUND;
            a.letoff_frac         = 0.75f;
            a.letoff_peak_t       = 0.62f;
        } else if (preset == ED_BOW_PRESET_ARCADE) {
            /* Unhinged Arcade: instant snappy draw, huge blasts, absurd knockback */
            a.min_speed_mps      *= 1.55f;
            a.max_speed_mps      *= 1.30f;
            a.gravity_scale      *= 0.72f;
            a.draw_time_s        *= 0.45f;
            a.perfect_start       = 0.78f;
            a.perfect_window_s    = 0.34f;
            a.perfect_speed_mult  = 1.32f;
            a.perfect_dmg_mult    = 1.75f;
            a.base_damage        *= 1.80f;
            a.weakpoint_mult     *= 1.25f;
            a.aoe_radius_m        = (a.aoe_radius_m > 0.0f) ? (a.aoe_radius_m * 1.85f) : 4.5f;
            a.cooldown_s         *= 0.25f;
            a.knockback          *= 2.60f;
            a.curve               = ED_BOW_CURVE_EASE_OUT;
            a.curve_power         = 2.8f;
        }
        ed_bow_tuning_sanitize_arrow(&a);
        out->arrows[i] = a;
    }
}

void ed_bow_tuner_init(EdBowTuner *t, const char *json_path) {
    if (!t) return;
    memset(t, 0, sizeof(*t));
    ed_bow_tuning_fill_preset(&t->tuning, ED_BOW_PRESET_BALANCED);
    t->selected_arrow = ARROW_STARLIGHT;
    t->aim_pitch_deg  = ED_BOW_DEFAULT_PITCH_DEG;
    t->live_apply     = true;
    t->show_aoe       = true;
    t->show_all_arcs  = true;
    const char *p = (json_path && json_path[0] != '\0') ? json_path : ED_BOW_DEFAULT_PATH;
    snprintf(t->file_path, sizeof(t->file_path), "%s", p);
    bt_set_status(t, false, "Preset: Balanced");
}

void ed_bow_tuner_set_apply_cb(EdBowTuner *t, EdBowApplyFn fn, void *userdata) {
    if (!t) return;
    t->on_apply   = fn;
    t->apply_user = userdata;
}

void ed_bow_tuner_apply(EdBowTuner *t) {
    if (!t) return;
    uint32_t mask = t->dirty_mask ? t->dirty_mask : BOW_ARROW_MASK_ALL;
    if (t->on_apply) {
        t->on_apply(&t->tuning, mask, t->apply_user);
        bt_set_status(t, false, "Applied tuning (mask 0x%02X)", mask);
    } else {
        bt_set_status(t, false, "Tuning staged (no live callback)");
    }
    t->dirty_mask = 0u;
}

void ed_bow_tuner_load_preset(EdBowTuner *t, EdBowPreset preset) {
    if (!t) return;
    ed_bow_tuning_fill_preset(&t->tuning, preset);
    EdBowTunerAction dummy = ED_BOW_ACT_PRESET;
    bt_notify_change(t, BOW_ARROW_MASK_ALL, &dummy);
    bt_set_status(t, false, "Loaded preset: %s", ed_bow_preset_name(t->tuning.preset));
}

void ed_bow_tuner_reset_arrow(EdBowTuner *t, uint32_t arrow_idx) {
    if (!t || arrow_idx >= ED_BOW_ARROW_COUNT) return;
    EdBowTuningSet ref;
    ed_bow_tuning_fill_preset(&ref, t->tuning.preset);
    t->tuning.arrows[arrow_idx] = ref.arrows[arrow_idx];
    EdBowTunerAction dummy = ED_BOW_ACT_RESET;
    bt_notify_change(t, 1u << arrow_idx, &dummy);
    bt_set_status(t, false, "Reset %s to %s",
                  ed_bow_arrow_name(arrow_idx),
                  ed_bow_preset_name(t->tuning.preset));
}

void ed_bow_tuner_reset_all(EdBowTuner *t) {
    if (!t) return;
    ed_bow_tuning_fill_preset(&t->tuning, ED_BOW_PRESET_BALANCED);
    t->aim_pitch_deg = ED_BOW_DEFAULT_PITCH_DEG;
    EdBowTunerAction dummy = ED_BOW_ACT_RESET;
    bt_notify_change(t, BOW_ARROW_MASK_ALL, &dummy);
    bt_set_status(t, false, "Reset all 6 arrows to Balanced");
}

EdArrowTuning *ed_bow_tuner_current(EdBowTuner *t) {
    if (!t) return NULL;
    if (t->selected_arrow >= ED_BOW_ARROW_COUNT) t->selected_arrow = 0u;
    return &t->tuning.arrows[t->selected_arrow];
}

const EdArrowTuning *ed_bow_tuner_get(const EdBowTuner *t, uint32_t arrow_idx) {
    if (!t || arrow_idx >= ED_BOW_ARROW_COUNT) return NULL;
    return &t->tuning.arrows[arrow_idx];
}

const char *ed_bow_arrow_name(uint32_t arrow_idx) {
    return (arrow_idx < ED_BOW_ARROW_COUNT) ? k_arrow_names[arrow_idx] : "Unknown";
}

const char *ed_bow_arrow_short_name(uint32_t arrow_idx) {
    return (arrow_idx < ED_BOW_ARROW_COUNT) ? k_arrow_short[arrow_idx] : "?";
}

const char *ed_bow_arrow_key(uint32_t arrow_idx) {
    return (arrow_idx < ED_BOW_ARROW_COUNT) ? k_arrow_keys[arrow_idx] : "unknown";
}

uint32_t ed_bow_arrow_color(uint32_t arrow_idx) {
    return (arrow_idx < ED_BOW_ARROW_COUNT) ? k_arrow_colors[arrow_idx] : ED_COL_ACCENT;
}

const char *ed_bow_preset_name(EdBowPreset preset) {
    return ((uint8_t)preset < (uint8_t)ED_BOW_PRESET_COUNT) ? k_preset_names[preset] : "Balanced";
}

const char *ed_bow_curve_name(EdBowTensionCurve curve) {
    return ((uint8_t)curve < (uint8_t)ED_BOW_CURVE_COUNT) ? k_curve_names[curve] : "Linear";
}

/* -------------------------------------------------------------------------- */
/* 4. Draw-Tension & Ballistics Math                                          */
/* -------------------------------------------------------------------------- */

float ed_bow_eval_hold_tension(const EdArrowTuning *a, float draw01) {
    float u = bt_clampf(draw01, 0.0f, 1.0f, 0.0f);
    if (!a) return u;
    switch (a->curve) {
        case ED_BOW_CURVE_LINEAR:
            return u;
        case ED_BOW_CURVE_EASE_OUT: {
            float p = bt_clampf(a->curve_power, 1.1f, 4.0f, 2.0f);
            return 1.0f - powf(1.0f - u, p);
        }
        case ED_BOW_CURVE_COMPOUND: {
            /* Rapid cam climb to 1.0 at peak, short plateau, then let-off valley
             * down to (1 - letoff_frac), with a crisp back-wall tick at u -> 1. */
            float pk     = bt_clampf(a->letoff_peak_t, 0.30f, 0.80f, 0.58f);
            float letoff = bt_clampf(a->letoff_frac,   0.20f, 0.85f, 0.65f);
            float valley = 1.0f - letoff;
            if (u <= pk) {
                float s = u / pk;
                return 1.0f - powf(1.0f - s, 2.1f);
            }
            float drop_end = fminf(0.94f, pk + 0.24f);
            if (u <= drop_end) {
                float k = bt_smoothstep(pk, drop_end, u);
                return 1.0f + (valley - 1.0f) * k;
            }
            /* Subtle firm back-wall stop in final 6% of draw */
            float w = bt_smoothstep(drop_end, 1.0f, u);
            return valley + 0.08f * w;
        }
        default:
            return u;
    }
}

float ed_bow_eval_draw_power(const EdArrowTuning *a, float draw01) {
    float u = bt_clampf(draw01, 0.0f, 1.0f, 0.0f);
    if (!a || u <= 0.0f) return 0.0f;
    if (u >= 1.0f) return 1.0f;

    switch (a->curve) {
        case ED_BOW_CURVE_LINEAR:
            return u;
        case ED_BOW_CURVE_EASE_OUT: {
            float p = bt_clampf(a->curve_power, 1.1f, 4.0f, 2.0f);
            return 1.0f - powf(1.0f - u, p);
        }
        case ED_BOW_CURVE_COMPOUND: {
            /* Stored elastic energy = integral of draw-force curve; speed scales
             * with sqrt(E(u) / E(1)), strictly monotonic in [0, 1]. */
            enum { N = 32 };
            const float h = 1.0f / (float)N;
            float total = 0.0f;
            float part  = 0.0f;
            float prev  = ed_bow_eval_hold_tension(a, 0.0f);
            for (int i = 1; i <= N; ++i) {
                float t0 = (float)(i - 1) * h;
                float t1 = (float)i * h;
                float cur = ed_bow_eval_hold_tension(a, t1);
                float seg = 0.5f * (prev + cur) * h;
                total += seg;
                if (u >= t1) {
                    part += seg;
                } else if (u > t0) {
                    float frac = (u - t0) / h;
                    float fu = prev + (cur - prev) * frac;
                    part += 0.5f * (prev + fu) * (u - t0);
                }
                prev = cur;
            }
            if (total <= 1e-6f) return u;
            float ratio = bt_clampf(part / total, 0.0f, 1.0f, u);
            return sqrtf(ratio);
        }
        default:
            return u;
    }
}

float ed_bow_eval_launch_speed(const EdArrowTuning *a, float draw01, bool perfect) {
    if (!a) return 0.0f;
    float p = perfect ? 1.0f : ed_bow_eval_draw_power(a, draw01);
    float v = a->min_speed_mps + (a->max_speed_mps - a->min_speed_mps) * p;
    if (perfect) {
        v *= bt_clampf(a->perfect_speed_mult, 1.0f, 1.6f, 1.18f);
    }
    return v;
}

void ed_bow_solve_ballistics(const EdArrowTuning *a,
                             float base_gravity,
                             float launch_h_m,
                             float pitch_deg,
                             float draw01,
                             bool perfect,
                             float max_range_m,
                             EdBowArcMetrics *out) {
    if (!out) return;
    memset(out, 0, sizeof(*out));
    if (!a) return;

    float g0   = bt_clampf(base_gravity, 0.0f, 50.0f, ED_BOW_BASE_GRAVITY);
    float y0   = bt_clampf(launch_h_m, 0.0f, 20.0f, ED_BOW_DEFAULT_LAUNCH_H_M);
    float ang  = bt_clampf(pitch_deg, -45.0f, 75.0f, 0.0f) * BT_DEG2RAD;
    float rmax = (isfinite(max_range_m) && max_range_m > 1.0f) ? max_range_m : ED_BOW_PREVIEW_MAX_RANGE_M;

    float v  = ed_bow_eval_launch_speed(a, draw01, perfect);
    float vx = fmaxf(0.1f, v * cosf(ang));
    float vy = v * sinf(ang);
    float g  = fmaxf(0.0f, g0 * bt_clampf(a->gravity_scale, 0.0f, 3.0f, 1.0f));

    out->launch_speed_mps = v;
    out->vx_mps           = vx;
    out->vy_mps           = vy;
    out->eff_gravity      = g;

    float t_rmax = rmax / vx;

    /* Solve y0 + vy*t - 0.5*g*t^2 = 0 for t >= 0 */
    if (g > 1e-5f) {
        float disc = vy * vy + 2.0f * g * y0;
        float t_hit = (vy + sqrtf(fmaxf(0.0f, disc))) / g;
        float x_hit = vx * t_hit;
        if (x_hit <= rmax) {
            out->hits_ground   = true;
            out->impact_x_m    = x_hit;
            out->flight_time_s = t_hit;
        } else {
            out->hits_ground   = false;
            out->impact_x_m    = rmax;
            out->flight_time_s = t_rmax;
        }
        if (vy > 0.0f) {
            float t_ap = fminf(vy / g, out->flight_time_s);
            out->apex_x_m = vx * t_ap;
            out->apex_y_m = y0 + vy * t_ap - 0.5f * g * t_ap * t_ap;
        } else {
            out->apex_x_m = 0.0f;
            out->apex_y_m = y0;
        }
    } else {
        if (vy < -1e-5f && y0 > 0.0f) {
            float t_hit = y0 / (-vy);
            float x_hit = vx * t_hit;
            if (x_hit <= rmax) {
                out->hits_ground   = true;
                out->impact_x_m    = x_hit;
                out->flight_time_s = t_hit;
            } else {
                out->hits_ground   = false;
                out->impact_x_m    = rmax;
                out->flight_time_s = t_rmax;
            }
            out->apex_x_m = 0.0f;
            out->apex_y_m = y0;
        } else {
            out->hits_ground   = false;
            out->impact_x_m    = rmax;
            out->flight_time_s = t_rmax;
            out->apex_x_m      = (vy > 0.0f) ? rmax : 0.0f;
            out->apex_y_m      = y0 + fmaxf(0.0f, vy) * t_rmax;
        }
    }

    /* Reference 50 m drop below line-of-sight */
    float t50 = ED_BOW_REF_DROP_RANGE_M / vx;
    float drop50 = 0.5f * g * t50 * t50;
    float y50 = y0 + vy * t50 - drop50;
    out->t_at_50m    = t50;
    out->drop_at_50m = drop50;
    out->y_at_50m    = y50;
    out->reaches_50m = (y50 >= 0.0f);
}

bool ed_bow_solve_aim_pitch(const EdArrowTuning *a,
                            float base_gravity,
                            float launch_h_m,
                            float range_m,
                            float target_y_m,
                            float draw01,
                            bool perfect,
                            float *out_pitch_deg) {
    if (!a || !out_pitch_deg || range_m <= 0.1f) return false;
    float v  = ed_bow_eval_launch_speed(a, draw01, perfect);
    float g  = fmaxf(0.0f, base_gravity * bt_clampf(a->gravity_scale, 0.0f, 3.0f, 1.0f));
    float dy = target_y_m - launch_h_m;
    if (g <= 1e-5f) {
        *out_pitch_deg = atan2f(dy, range_m) * BT_RAD2DEG;
        return true;
    }
    float v2 = v * v;
    float disc = v2 * v2 - g * (g * range_m * range_m + 2.0f * dy * v2);
    if (disc < 0.0f) {
        *out_pitch_deg = 45.0f;
        return false;
    }
    /* Low-arc solution */
    float tan_theta = (v2 - sqrtf(disc)) / (g * range_m);
    *out_pitch_deg = atanf(tan_theta) * BT_RAD2DEG;
    return true;
}

/* -------------------------------------------------------------------------- */
/* 5. APFS-Safe Atomic JSON Persistence                                       */
/* -------------------------------------------------------------------------- */

static bool bt_write_atomic(const char *dst_path, const void *bytes, size_t len,
                            char *err, size_t err_cap) {
    if (!dst_path || dst_path[0] == '\0' || (!bytes && len > 0u)) {
        snprintf(err, err_cap, "invalid destination path");
        return false;
    }

    char tmp_path[ED_BOW_PATH_MAX + 32u];
    int n = snprintf(tmp_path, sizeof(tmp_path), "%s.tmp.XXXXXX", dst_path);
    if (n <= 0 || (size_t)n >= sizeof(tmp_path)) {
        snprintf(err, err_cap, "path too long");
        return false;
    }

    int fd = mkstemp(tmp_path);
    if (fd < 0) {
        snprintf(err, err_cap, "mkstemp failed: %s", strerror(errno));
        return false;
    }

    const uint8_t *p = (const uint8_t *)bytes;
    size_t rem = len;
    while (rem > 0u) {
        ssize_t w = write(fd, p, rem);
        if (w < 0) {
            if (errno == EINTR) continue;
            int e = errno;
            close(fd);
            unlink(tmp_path);
            snprintf(err, err_cap, "write failed: %s", strerror(e));
            return false;
        }
        p += (size_t)w;
        rem -= (size_t)w;
    }

#ifdef F_FULLFSYNC
    if (fcntl(fd, F_FULLFSYNC) != 0) {
        (void)fsync(fd);
    }
#else
    (void)fsync(fd);
#endif

    if (close(fd) != 0) {
        int e = errno;
        unlink(tmp_path);
        snprintf(err, err_cap, "close failed: %s", strerror(e));
        return false;
    }

    if (rename(tmp_path, dst_path) != 0) {
        int e = errno;
        unlink(tmp_path);
        snprintf(err, err_cap, "rename failed: %s", strerror(e));
        return false;
    }
    return true;
}

static float bt_dict_f32(NSDictionary *d, NSString *key, float fallback) {
    id obj = d[key];
    if ([obj isKindOfClass:[NSNumber class]]) {
        double v = [(NSNumber *)obj doubleValue];
        if (isfinite(v)) return (float)v;
    }
    return fallback;
}

extern void ed_core_resolve_write_path(const char *rel_or_dev, char *out, size_t cap);
extern void ed_core_resolve_read_path(const char *rel_or_dev, char *out, size_t cap);

bool ed_bow_tuner_save(EdBowTuner *t, const char *path) {
    if (!t) return false;
    const char *raw_dst = (path && path[0] != '\0') ? path : t->file_path;
    if (!raw_dst || raw_dst[0] == '\0') raw_dst = ED_BOW_DEFAULT_PATH;
    char dst_buf[1024];
    ed_core_resolve_write_path(raw_dst, dst_buf, sizeof(dst_buf));
    const char *dst = dst_buf;

    @autoreleasepool {
        NSString *nsPath = [NSString stringWithUTF8String:dst];
        if (!nsPath || nsPath.length == 0u) {
            bt_set_status(t, true, "Save failed: invalid UTF-8 path");
            return false;
        }
        NSString *parent = [nsPath stringByDeletingLastPathComponent];
        if (parent.length > 0u) {
            NSError *dirErr = nil;
            BOOL ok = [[NSFileManager defaultManager] createDirectoryAtPath:parent
                                               withIntermediateDirectories:YES
                                                                attributes:nil
                                                                     error:&dirErr];
            if (!ok) {
                bt_set_status(t, true, "Save mkdir failed: %s",
                              dirErr.localizedDescription.UTF8String ?: "error");
                return false;
            }
        }

        NSMutableArray *arr = [NSMutableArray arrayWithCapacity:ED_BOW_ARROW_COUNT];
        for (uint32_t i = 0u; i < ED_BOW_ARROW_COUNT; ++i) {
            EdArrowTuning a = t->tuning.arrows[i];
            ed_bow_tuning_sanitize_arrow(&a);
            NSString *cid = [NSString stringWithUTF8String:k_arrow_keys[i]];
            NSString *cnm = [NSString stringWithUTF8String:k_arrow_names[i]];
            NSString *ck  = [NSString stringWithUTF8String:k_curve_keys[(uint8_t)a.curve]];
            NSDictionary *entry = @{
                @"id":                 cid,
                @"name":               cnm,
                @"min_speed_mps":      @(bt_round3(a.min_speed_mps)),
                @"max_speed_mps":      @(bt_round3(a.max_speed_mps)),
                @"gravity_scale":      @(bt_round3(a.gravity_scale)),
                @"draw_time_s":        @(bt_round3(a.draw_time_s)),
                @"perfect_start":      @(bt_round3(a.perfect_start)),
                @"perfect_window_s":   @(bt_round3(a.perfect_window_s)),
                @"perfect_speed_mult": @(bt_round3(a.perfect_speed_mult)),
                @"perfect_dmg_mult":   @(bt_round3(a.perfect_dmg_mult)),
                @"base_damage":        @(bt_round3(a.base_damage)),
                @"weakpoint_mult":     @(bt_round3(a.weakpoint_mult)),
                @"aoe_radius_m":       @(bt_round3(a.aoe_radius_m)),
                @"cooldown_s":         @(bt_round3(a.cooldown_s)),
                @"knockback":          @(bt_round3(a.knockback)),
                @"curve":              ck,
                @"curve_power":        @(bt_round3(a.curve_power)),
                @"letoff_frac":        @(bt_round3(a.letoff_frac)),
                @"letoff_peak_t":      @(bt_round3(a.letoff_peak_t))
            };
            [arr addObject:entry];
        }

        NSDictionary *root = @{
            @"schema":          @(ED_BOW_TUNING_SCHEMA),
            @"preset":          @((uint32_t)t->tuning.preset),
            @"base_gravity":    @(bt_round3(t->tuning.base_gravity)),
            @"launch_height_m": @(bt_round3(t->tuning.launch_height_m)),
            @"arrows":          arr
        };

        NSError *jsErr = nil;
        NSJSONWritingOptions opts = NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys;
        NSData *data = [NSJSONSerialization dataWithJSONObject:root options:opts error:&jsErr];
        if (!data) {
            bt_set_status(t, true, "JSON encode failed: %s",
                          jsErr.localizedDescription.UTF8String ?: "error");
            return false;
        }

        char err[128] = {0};
        if (!bt_write_atomic(dst, data.bytes, (size_t)data.length, err, sizeof(err))) {
            bt_set_status(t, true, "Save failed: %s", err);
            return false;
        }

        if (dst != t->file_path) {
            snprintf(t->file_path, sizeof(t->file_path), "%s", dst);
        }
        t->dirty = false;
        bt_set_status(t, false, "Saved %s (%zu B)", dst, (size_t)data.length);
        return true;
    }
}

bool ed_bow_tuner_load(EdBowTuner *t, const char *path) {
    if (!t) return false;
    const char *raw_src = (path && path[0] != '\0') ? path : t->file_path;
    if (!raw_src || raw_src[0] == '\0') raw_src = ED_BOW_DEFAULT_PATH;
    char src_buf[1024];
    ed_core_resolve_read_path(raw_src, src_buf, sizeof(src_buf));
    const char *src = src_buf;

    @autoreleasepool {
        NSString *nsPath = [NSString stringWithUTF8String:src];
        if (!nsPath) {
            bt_set_status(t, true, "Load failed: invalid UTF-8 path");
            return false;
        }
        NSError *rdErr = nil;
        NSData *data = [NSData dataWithContentsOfFile:nsPath options:0 error:&rdErr];
        if (!data) {
            bt_set_status(t, true, "Load failed: %s",
                          rdErr.localizedDescription.UTF8String ?: "missing file");
            return false;
        }
        NSError *jsErr = nil;
        id rootObj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&jsErr];
        if (![rootObj isKindOfClass:[NSDictionary class]]) {
            bt_set_status(t, true, "Invalid JSON in %s", src);
            return false;
        }
        NSDictionary *root = (NSDictionary *)rootObj;

        EdBowTuningSet next;
        uint32_t preset_u = (uint32_t)bt_clampf(bt_dict_f32(root, @"preset", 0.0f),
                                                0.0f, (float)(ED_BOW_PRESET_COUNT - 1u), 0.0f);
        ed_bow_tuning_fill_preset(&next, (EdBowPreset)preset_u);
        next.base_gravity    = bt_clampf(bt_dict_f32(root, @"base_gravity", ED_BOW_BASE_GRAVITY),
                                         0.5f, 30.0f, ED_BOW_BASE_GRAVITY);
        next.launch_height_m = bt_clampf(bt_dict_f32(root, @"launch_height_m", ED_BOW_DEFAULT_LAUNCH_H_M),
                                         0.2f, 10.0f, ED_BOW_DEFAULT_LAUNCH_H_M);

        id arrowsObj = root[@"arrows"];
        uint32_t loaded_count = 0u;
        if ([arrowsObj isKindOfClass:[NSArray class]]) {
            NSArray *arr = (NSArray *)arrowsObj;
            for (NSUInteger idx = 0u; idx < arr.count; ++idx) {
                id item = arr[idx];
                if (![item isKindOfClass:[NSDictionary class]]) continue;
                NSDictionary *d = (NSDictionary *)item;

                int target = -1;
                id idObj = d[@"id"];
                if ([idObj isKindOfClass:[NSString class]]) {
                    const char *cs = [(NSString *)idObj UTF8String];
                    if (cs) {
                        for (uint32_t k = 0u; k < ED_BOW_ARROW_COUNT; ++k) {
                            if (strcmp(cs, k_arrow_keys[k]) == 0) {
                                target = (int)k;
                                break;
                            }
                        }
                    }
                }
                if (target < 0 && idx < ED_BOW_ARROW_COUNT) {
                    target = (int)idx;
                }
                if (target < 0) continue;

                EdArrowTuning a = next.arrows[target];
                a.min_speed_mps      = bt_dict_f32(d, @"min_speed_mps",      a.min_speed_mps);
                a.max_speed_mps      = bt_dict_f32(d, @"max_speed_mps",      a.max_speed_mps);
                a.gravity_scale      = bt_dict_f32(d, @"gravity_scale",      a.gravity_scale);
                a.draw_time_s        = bt_dict_f32(d, @"draw_time_s",        a.draw_time_s);
                a.perfect_start      = bt_dict_f32(d, @"perfect_start",      a.perfect_start);
                a.perfect_window_s   = bt_dict_f32(d, @"perfect_window_s",   a.perfect_window_s);
                a.perfect_speed_mult = bt_dict_f32(d, @"perfect_speed_mult", a.perfect_speed_mult);
                a.perfect_dmg_mult   = bt_dict_f32(d, @"perfect_dmg_mult",   a.perfect_dmg_mult);
                a.base_damage        = bt_dict_f32(d, @"base_damage",        a.base_damage);
                a.weakpoint_mult     = bt_dict_f32(d, @"weakpoint_mult",     a.weakpoint_mult);
                a.aoe_radius_m       = bt_dict_f32(d, @"aoe_radius_m",       a.aoe_radius_m);
                a.cooldown_s         = bt_dict_f32(d, @"cooldown_s",         a.cooldown_s);
                a.knockback          = bt_dict_f32(d, @"knockback",          a.knockback);
                a.curve_power        = bt_dict_f32(d, @"curve_power",        a.curve_power);
                a.letoff_frac        = bt_dict_f32(d, @"letoff_frac",        a.letoff_frac);
                a.letoff_peak_t      = bt_dict_f32(d, @"letoff_peak_t",      a.letoff_peak_t);

                id cObj = d[@"curve"];
                if ([cObj isKindOfClass:[NSString class]]) {
                    const char *cs = [(NSString *)cObj UTF8String];
                    if (cs) {
                        for (uint32_t c = 0u; c < ED_BOW_CURVE_COUNT; ++c) {
                            if (strcmp(cs, k_curve_keys[c]) == 0) {
                                a.curve = (EdBowTensionCurve)c;
                                break;
                            }
                        }
                    }
                } else if ([cObj isKindOfClass:[NSNumber class]]) {
                    int cv = [(NSNumber *)cObj intValue];
                    if (cv >= 0 && cv < (int)ED_BOW_CURVE_COUNT) {
                        a.curve = (EdBowTensionCurve)cv;
                    }
                }

                ed_bow_tuning_sanitize_arrow(&a);
                next.arrows[target] = a;
                loaded_count++;
            }
        }

        t->tuning = next;
        if (src != t->file_path) {
            snprintf(t->file_path, sizeof(t->file_path), "%s", src);
        }
        t->dirty = false;
        t->dirty_mask = BOW_ARROW_MASK_ALL;
        if (t->live_apply && t->on_apply) {
            t->on_apply(&t->tuning, BOW_ARROW_MASK_ALL, t->apply_user);
            t->dirty_mask = 0u;
        }
        bt_set_status(t, false, "Loaded %u arrows from %s", loaded_count, src);
        return true;
    }
}

/* -------------------------------------------------------------------------- */
/* 6. 2D Ballistic Trajectory & Draw-Tension Canvases                         */
/* -------------------------------------------------------------------------- */

void ed_bow_tuner_draw_trajectory(const EdBowTuner *t, EdRect rect) {
    if (!t || rect.w < 40.0f || rect.h < 40.0f) return;

    uint32_t ai = (t->selected_arrow < ED_BOW_ARROW_COUNT) ? t->selected_arrow : 0u;
    const EdArrowTuning *a = &t->tuning.arrows[ai];
    uint32_t col = ed_bow_arrow_color(ai);

    /* Outer card */
    ed_ui_draw_rect(rect, ED_UI_RAD_CARD, ED_COL_INPUT_WELL, ED_COL_BORDER, 1.0f);

    const float pad_l = 28.0f;
    const float pad_r = 10.0f;
    const float pad_t = 18.0f;
    const float pad_b = 18.0f;
    EdRect plot = {
        rect.x + pad_l,
        rect.y + pad_t,
        fmaxf(16.0f, rect.w - pad_l - pad_r),
        fmaxf(16.0f, rect.h - pad_t - pad_b)
    };

    static const float k_draws[ED_BOW_ARC_COUNT] = { 0.25f, 0.60f, 1.00f, 1.00f };
    static const bool  k_perf[ED_BOW_ARC_COUNT]  = { false, false, false, true  };
    EdBowArcMetrics m[ED_BOW_ARC_COUNT];
    float max_y = 14.0f;
    for (uint32_t k = 0u; k < ED_BOW_ARC_COUNT; ++k) {
        ed_bow_solve_ballistics(a, t->tuning.base_gravity, t->tuning.launch_height_m,
                                t->aim_pitch_deg, k_draws[k], k_perf[k],
                                ED_BOW_PREVIEW_MAX_RANGE_M, &m[k]);
        if (m[k].apex_y_m + 3.0f > max_y) max_y = m[k].apex_y_m + 3.0f;
    }
    /* Round Y ceiling to a clean multiple of 5 m, capped for readability */
    max_y = ceilf(fminf(max_y, 60.0f) / 5.0f) * 5.0f;
    if (max_y < 10.0f) max_y = 10.0f;

    const float max_x = ED_BOW_PREVIEW_MAX_RANGE_M;
    const float sx = plot.w / max_x;
    const float sy = plot.h / max_y;
    const float gnd_y = plot.y + plot.h;

    ed_ui_push_clip(rect);

    /* Legend header inside top strip */
    ed_ui_label_at((EdRect){ rect.x + 8.0f, rect.y + 2.0f, rect.w - 16.0f, 14.0f },
                   t->show_all_arcs ? "25%  60%  100%  [Gold: Perfect]" : "100%  [Gold: Perfect]",
                   ED_FONT_UI_SM, ED_COL_TEXT_MUTED, -1);
    char pitch_lbl[32];
    snprintf(pitch_lbl, sizeof(pitch_lbl), "%.1f deg", (double)t->aim_pitch_deg);
    ed_ui_label_at((EdRect){ rect.x + 8.0f, rect.y + 2.0f, rect.w - 16.0f, 14.0f },
                   pitch_lbl, ED_FONT_MONO, ED_COL_TEXT_SECONDARY, 1);

    /* Horizontal elevation gridlines */
    float y_step = (max_y <= 20.0f) ? 5.0f : 10.0f;
    for (float ym = y_step; ym <= max_y + 0.01f; ym += y_step) {
        float py = gnd_y - ym * sy;
        ed_ui_draw_line((EdVec2){ plot.x, py }, (EdVec2){ plot.x + plot.w, py },
                        1.0f, 0x12FFFFFFu, false);
        char buf[16];
        snprintf(buf, sizeof(buf), "%.0f", (double)ym);
        ed_ui_label_at((EdRect){ rect.x + 2.0f, py - 6.0f, pad_l - 5.0f, 12.0f },
                       buf, ED_FONT_UI_SM, ED_COL_TEXT_MUTED, 1);
    }

    /* Vertical range ticks: 20 / 40 / 60 / 80 / 100 m (plus 120 m edge) */
    static const float k_ticks[6] = { 20.0f, 40.0f, 60.0f, 80.0f, 100.0f, 120.0f };
    for (int i = 0; i < 6; ++i) {
        float xm = k_ticks[i];
        float px = plot.x + xm * sx;
        ed_ui_draw_line((EdVec2){ px, plot.y }, (EdVec2){ px, gnd_y + 3.0f },
                        1.0f, (i == 5) ? 0x18FFFFFFu : 0x14FFFFFFu, false);
        if (i < 5) {
            char buf[16];
            snprintf(buf, sizeof(buf), "%.0fm", (double)xm);
            ed_ui_label_at((EdRect){ px - 16.0f, gnd_y + 3.0f, 32.0f, 13.0f },
                           buf, ED_FONT_UI_SM, ED_COL_TEXT_MUTED, 0);
        }
    }

    /* Subtle 50 m drop-reference line */
    {
        float px50 = plot.x + ED_BOW_REF_DROP_RANGE_M * sx;
        ed_ui_draw_line((EdVec2){ px50, plot.y }, (EdVec2){ px50, gnd_y },
                        1.0f, ed_col_with_alpha(ED_COL_ACCENT, 0.28f), true);
    }

    /* Ground line & launch-axis */
    ed_ui_draw_line((EdVec2){ plot.x, gnd_y }, (EdVec2){ plot.x + plot.w, gnd_y },
                    1.25f, 0x44FFFFFFu, false);
    ed_ui_draw_line((EdVec2){ plot.x, plot.y }, (EdVec2){ plot.x, gnd_y },
                    1.0f, 0x28FFFFFFu, false);

    /* Clip arcs & AoE circles to plot interior (with tiny vertical breathing room) */
    EdRect arc_clip = { plot.x - 2.0f, plot.y - 2.0f, plot.w + 4.0f, plot.h + 4.0f };
    ed_ui_push_clip(arc_clip);

    /* Line-of-sight dashed guide from archer eye */
    {
        float y0 = t->tuning.launch_height_m;
        float ang = t->aim_pitch_deg * BT_DEG2RAD;
        float y_end = y0 + tanf(ang) * max_x;
        ed_ui_draw_line((EdVec2){ plot.x, gnd_y - y0 * sy },
                        (EdVec2){ plot.x + plot.w, gnd_y - y_end * sy },
                        1.0f, 0x22FFFFFFu, true);
    }

    /* AoE blast circles at impact (100% & Perfect) */
    if (t->show_aoe && a->aoe_radius_m > 0.05f) {
        float r_pt = fmaxf(3.0f, a->aoe_radius_m * sx);
        if (m[2].hits_ground) {
            EdVec2 c = { plot.x + m[2].impact_x_m * sx, gnd_y };
            ed_ui_draw_circle(c, r_pt, ed_col_with_alpha(col, 0.18f),
                              ed_col_with_alpha(col, 0.65f), 1.25f);
        }
        if (m[3].hits_ground) {
            EdVec2 c = { plot.x + m[3].impact_x_m * sx, gnd_y };
            ed_ui_draw_circle(c, r_pt, ed_col_with_alpha(ED_COL_GOLD, 0.14f),
                              ed_col_with_alpha(ED_COL_GOLD, 0.70f), 1.25f);
        }
    }

    /* Plot the 4 ballistic arcs */
    const uint32_t arc_cols[ED_BOW_ARC_COUNT] = {
        ed_col_with_alpha(col, 0.36f),
        ed_col_with_alpha(col, 0.62f),
        col,
        ED_COL_GOLD
    };
    const float arc_w[ED_BOW_ARC_COUNT]    = { 1.15f, 1.45f, 2.0f, 2.25f };
    const bool  arc_dash[ED_BOW_ARC_COUNT] = { true,  false, false, false };

    const float y0 = t->tuning.launch_height_m;
    for (uint32_t k = 0u; k < ED_BOW_ARC_COUNT; ++k) {
        if (!t->show_all_arcs && k < 2u) continue;
        const EdBowArcMetrics *mk = &m[k];
        const int segs = 40;
        float dt = mk->flight_time_s / (float)segs;
        EdVec2 prev = { plot.x, gnd_y - y0 * sy };
        for (int s = 1; s <= segs; ++s) {
            float ts = dt * (float)s;
            float xm = mk->vx_mps * ts;
            float ym = y0 + mk->vy_mps * ts - 0.5f * mk->eff_gravity * ts * ts;
            if (ym < 0.0f) ym = 0.0f;
            EdVec2 cur = { plot.x + xm * sx, gnd_y - ym * sy };
            ed_ui_draw_line(prev, cur, arc_w[k], arc_cols[k], arc_dash[k]);
            prev = cur;
        }
        /* Impact dot */
        if (mk->hits_ground) {
            EdVec2 imp = { plot.x + mk->impact_x_m * sx, gnd_y };
            ed_ui_draw_circle(imp, (k >= 2u) ? 2.8f : 2.0f, arc_cols[k], ED_COL_INPUT_WELL, 0.75f);
        }
        /* Apex diamond for 100% and Perfect */
        if (k >= 2u && mk->apex_x_m > 1.0f && mk->apex_y_m <= max_y) {
            EdVec2 ap = { plot.x + mk->apex_x_m * sx, gnd_y - mk->apex_y_m * sy };
            ed_ui_draw_diamond(ap, 3.0f, arc_cols[k], ED_COL_INPUT_WELL, 0.75f);
        }
    }

    /* 50 m drop marker on 100% arc */
    if (m[2].reaches_50m) {
        float px50 = plot.x + ED_BOW_REF_DROP_RANGE_M * sx;
        float py50 = gnd_y - m[2].y_at_50m * sy;
        ed_ui_draw_circle((EdVec2){ px50, py50 }, 2.6f, ED_COL_ACCENT, ED_COL_INPUT_WELL, 0.75f);
    }

    /* Archer launch marker */
    ed_ui_draw_circle((EdVec2){ plot.x + 1.0f, gnd_y - y0 * sy }, 3.0f,
                      ED_COL_TEXT_PRIMARY, ED_COL_INPUT_WELL, 1.0f);

    /* Interactive hover probe */
    const EdInput *in = ed_ui_get_input();
    if (in && ed_ui_rect_contains(plot, in->mx, in->my)) {
        float hx = bt_clampf((in->mx - plot.x) / sx, 0.0f, max_x, 0.0f);
        float px = plot.x + hx * sx;
        ed_ui_draw_line((EdVec2){ px, plot.y }, (EdVec2){ px, gnd_y },
                        1.0f, 0x55FFFFFFu, true);
        float t100 = hx / m[2].vx_mps;
        float y100 = y0 + m[2].vy_mps * t100 - 0.5f * m[2].eff_gravity * t100 * t100;
        char tip[64];
        if (y100 >= 0.0f) {
            snprintf(tip, sizeof(tip), "%.0fm | y %.1fm | %.2fs",
                     (double)hx, (double)y100, (double)t100);
        } else {
            snprintf(tip, sizeof(tip), "%.0fm | grounded", (double)hx);
        }
        float bw = 132.0f;
        float bx = (px + 6.0f + bw <= plot.x + plot.w) ? (px + 6.0f) : (px - bw - 6.0f);
        EdRect br = { bx, plot.y + 4.0f, bw, 16.0f };
        ed_ui_draw_rect(br, 3.0f, 0xD9111318u, ED_COL_BORDER, 1.0f);
        ed_ui_label_at((EdRect){ br.x + 4.0f, br.y + 1.0f, br.w - 8.0f, 14.0f },
                       tip, ED_FONT_UI_SM, ED_COL_TEXT_PRIMARY, 0);
    }

    ed_ui_pop_clip(); /* arc_clip */
    ed_ui_pop_clip(); /* rect */
}

void ed_bow_tuner_draw_tension_curve(const EdArrowTuning *a, uint32_t accent_col, EdRect rect) {
    if (!a || rect.w < 40.0f || rect.h < 32.0f) return;

    ed_ui_draw_rect(rect, ED_UI_RAD_CARD, ED_COL_INPUT_WELL, ED_COL_BORDER, 1.0f);
    const float pad_l = 8.0f, pad_r = 8.0f, pad_t = 16.0f, pad_b = 8.0f;
    EdRect plot = {
        rect.x + pad_l,
        rect.y + pad_t,
        fmaxf(12.0f, rect.w - pad_l - pad_r),
        fmaxf(12.0f, rect.h - pad_t - pad_b)
    };

    ed_ui_push_clip(rect);

    const char *hdr = (a->curve == ED_BOW_CURVE_COMPOUND)
        ? "Power (solid) / Hold Force (dash)"
        : "Draw Power Response";
    ed_ui_label_at((EdRect){ rect.x + 8.0f, rect.y + 2.0f, rect.w - 16.0f, 13.0f },
                   hdr, ED_FONT_UI_SM, ED_COL_TEXT_MUTED, -1);

    /* Subtle grid */
    for (int i = 1; i <= 3; ++i) {
        float f = (float)i * 0.25f;
        ed_ui_draw_line((EdVec2){ plot.x + f * plot.w, plot.y },
                        (EdVec2){ plot.x + f * plot.w, plot.y + plot.h },
                        1.0f, 0x10FFFFFFu, false);
        ed_ui_draw_line((EdVec2){ plot.x, plot.y + f * plot.h },
                        (EdVec2){ plot.x + plot.w, plot.y + f * plot.h },
                        1.0f, 0x10FFFFFFu, false);
    }

    /* Shaded sweet-spot perfect-release band */
    float ps = bt_clampf(a->perfect_start, 0.65f, 1.0f, 0.90f);
    float sw_x = plot.x + ps * plot.w;
    float sw_w = fmaxf(3.0f, (1.0f - ps) * plot.w);
    ed_ui_draw_rect((EdRect){ sw_x, plot.y, sw_w, plot.h }, 2.0f,
                    ed_col_with_alpha(ED_COL_GOLD, 0.20f),
                    ed_col_with_alpha(ED_COL_GOLD, 0.55f), 0.75f);

    /* Diagonal linear reference */
    ed_ui_draw_line((EdVec2){ plot.x, plot.y + plot.h },
                    (EdVec2){ plot.x + plot.w, plot.y },
                    1.0f, 0x1CFFFFFFu, true);

    const int segs = 32;
    /* Felt string-tension curve (shown for Compound let-off) */
    if (a->curve == ED_BOW_CURVE_COMPOUND) {
        EdVec2 prev = { plot.x, plot.y + plot.h };
        for (int i = 1; i <= segs; ++i) {
            float u = (float)i / (float)segs;
            float f = ed_bow_eval_hold_tension(a, u);
            EdVec2 cur = { plot.x + u * plot.w, plot.y + (1.0f - f) * plot.h };
            ed_ui_draw_line(prev, cur, 1.35f, ed_col_with_alpha(ED_COL_GOLD, 0.85f), true);
            prev = cur;
        }
    }

    /* Stored-power / speed curve */
    {
        EdVec2 prev = { plot.x, plot.y + plot.h };
        for (int i = 1; i <= segs; ++i) {
            float u = (float)i / (float)segs;
            float p = ed_bow_eval_draw_power(a, u);
            EdVec2 cur = { plot.x + u * plot.w, plot.y + (1.0f - p) * plot.h };
            ed_ui_draw_line(prev, cur, 2.0f, accent_col, false);
            prev = cur;
        }
    }

    /* 25% / 60% / 100% sample dots */
    static const float k_pts[4] = { 0.25f, 0.60f, 1.00f, 0.0f };
    for (int i = 0; i < 3; ++i) {
        float u = k_pts[i];
        float p = ed_bow_eval_draw_power(a, u);
        EdVec2 c = { plot.x + u * plot.w, plot.y + (1.0f - p) * plot.h };
        ed_ui_draw_circle(c, 2.6f, (i == 2) ? ED_COL_GOLD : accent_col, ED_COL_INPUT_WELL, 0.75f);
    }

    ed_ui_pop_clip();
}

/* -------------------------------------------------------------------------- */
/* 7. Main Panel UI                                                           */
/* -------------------------------------------------------------------------- */

EdBowTunerAction ed_bow_tuner_draw_contents(EdBowTuner *t) {
    if (!t) return ED_BOW_ACT_NONE;
    EdBowTunerAction act = ED_BOW_ACT_NONE;

    ed_ui_push_id_str("ed_bow_tuner");

    /* Preset quick-load row */
    ed_ui_label("PRESETS", ED_FONT_UI_SM, ED_COL_TEXT_MUTED);
    ed_ui_row_begin(3, NULL);
    for (uint32_t p = 0u; p < ED_BOW_PRESET_COUNT; ++p) {
        bool sel = (t->tuning.preset == (EdBowPreset)p);
        if (ed_ui_chip(k_preset_short[p], sel)) {
            ed_bow_tuner_load_preset(t, (EdBowPreset)p);
            ed_ui_toast(ED_TOAST_INFO, "Bow preset: %s", k_preset_names[p]);
            act = ED_BOW_ACT_PRESET;
        }
    }
    ed_ui_row_end();

    ed_ui_spacing(4.0f);

    /* 6-arrow selector (2 rows x 3 chips so labels never clip in 240 pt docks) */
    ed_ui_label("ARROW AFFINITY", ED_FONT_UI_SM, ED_COL_TEXT_MUTED);
    for (uint32_t row = 0u; row < 2u; ++row) {
        ed_ui_row_begin(3, NULL);
        for (uint32_t c = 0u; c < 3u; ++c) {
            uint32_t idx = row * 3u + c;
            bool sel = (t->selected_arrow == idx);
            if (ed_ui_chip(k_arrow_short[idx], sel)) {
                t->selected_arrow = idx;
                if (act == ED_BOW_ACT_NONE) act = ED_BOW_ACT_SELECTED;
            }
        }
        ed_ui_row_end();
    }

    uint32_t ai = (t->selected_arrow < ED_BOW_ARROW_COUNT) ? t->selected_arrow : 0u;
    EdArrowTuning *a = &t->tuning.arrows[ai];
    uint32_t col = ed_bow_arrow_color(ai);
    const uint32_t bit = 1u << ai;

    EdBowTuningSet ref;
    ed_bow_tuning_fill_preset(&ref, t->tuning.preset);
    const EdArrowTuning *def = &ref.arrows[ai];

    ed_ui_spacing(4.0f);
    ed_ui_row_begin(2, (const float[]){ 0.62f, 0.38f });
    ed_ui_label(k_arrow_names[ai], ED_FONT_UI_SEMI, col);
    ed_ui_badge(t->dirty ? "MODIFIED" : "SYNCED",
                t->dirty ? ed_col_with_alpha(ED_COL_WARN, 0.22f) : ed_col_with_alpha(ED_COL_OK, 0.18f),
                t->dirty ? ED_COL_WARN : ED_COL_OK);
    ed_ui_row_end();

    /* Live 2D Ballistic Trajectory Preview */
    EdRect traj_r = ed_ui_next_rect(148.0f);
    ed_bow_tuner_draw_trajectory(t, traj_r);

    /* Ballistics readout strip (100% draw & Perfect Release) */
    EdBowArcMetrics m100, mperf;
    ed_bow_solve_ballistics(a, t->tuning.base_gravity, t->tuning.launch_height_m,
                            t->aim_pitch_deg, 1.0f, false, ED_BOW_PREVIEW_MAX_RANGE_M, &m100);
    ed_bow_solve_ballistics(a, t->tuning.base_gravity, t->tuning.launch_height_m,
                            t->aim_pitch_deg, 1.0f, true, ED_BOW_PREVIEW_MAX_RANGE_M, &mperf);

    ed_ui_row_begin(2, NULL);
    ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_PRIMARY,
                    "Drop@50m: %.2fm", (double)m100.drop_at_50m);
    ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_SECONDARY,
                    "Apex: %.1fm", (double)m100.apex_y_m);
    ed_ui_row_end();

    ed_ui_row_begin(2, NULL);
    ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_SECONDARY,
                    "TOF: %.2fs (%s%.0fm)",
                    (double)m100.flight_time_s,
                    m100.hits_ground ? "" : ">",
                    (double)m100.impact_x_m);
    ed_ui_label_fmt(ED_FONT_MONO, ED_COL_GOLD,
                    "Perf: %.0fm/s %.2fm",
                    (double)mperf.launch_speed_mps,
                    (double)mperf.drop_at_50m);
    ed_ui_row_end();

    /* Preview aim controls */
    (void)ed_ui_slider_f32("Aim Pitch", &t->aim_pitch_deg, -10.0f, 45.0f, "%.1f deg",
                           ED_BOW_DEFAULT_PITCH_DEG);
    ed_ui_row_begin(3, NULL);
    if (ed_ui_button("0 deg", ED_BTN_GHOST)) {
        t->aim_pitch_deg = 0.0f;
    }
    if (ed_ui_button("Zero 50m", ED_BTN_GHOST)) {
        float solved = 0.0f;
        (void)ed_bow_solve_aim_pitch(a, t->tuning.base_gravity, t->tuning.launch_height_m,
                                     50.0f, t->tuning.launch_height_m, 1.0f, false, &solved);
        t->aim_pitch_deg = bt_clampf(solved, -10.0f, 45.0f, 0.0f);
    }
    if (ed_ui_chip("AoE", t->show_aoe)) {
        t->show_aoe = !t->show_aoe;
    }
    ed_ui_row_end();
    (void)ed_ui_checkbox("Show 25% & 60% arcs", &t->show_all_arcs);

    /* Ballistics & Feel sliders */
    bool changed = false;
    if (ed_ui_section("Ballistics & Draw", true)) {
        if (ed_ui_slider_f32("Max Speed", &a->max_speed_mps, 15.0f, 240.0f, "%.1f m/s",
                             def->max_speed_mps) & ED_EDIT_CHANGED) {
            if (a->min_speed_mps > a->max_speed_mps) a->min_speed_mps = a->max_speed_mps;
            changed = true;
        }
        if (ed_ui_slider_f32("Gravity", &a->gravity_scale, 0.0f, 3.0f, "%.2fx",
                             def->gravity_scale) & ED_EDIT_CHANGED) changed = true;
        if (ed_ui_slider_f32("Draw Time", &a->draw_time_s, 0.10f, 2.50f, "%.2f s",
                             def->draw_time_s) & ED_EDIT_CHANGED) changed = true;
    }

    if (ed_ui_section("Arc & Sweet Spot (preview)", true)) {
        if (ed_ui_slider_f32("Min Speed", &a->min_speed_mps, 5.0f, 160.0f, "%.1f m/s",
                             def->min_speed_mps) & ED_EDIT_CHANGED) {
            if (a->max_speed_mps < a->min_speed_mps) a->max_speed_mps = a->min_speed_mps;
            changed = true;
        }
        if (ed_ui_slider_f32("Sweet Start", &a->perfect_start, 0.65f, 1.00f, "%.2f",
                             def->perfect_start) & ED_EDIT_CHANGED) changed = true;
        if (ed_ui_slider_f32("Sweet Window", &a->perfect_window_s, 0.03f, 0.60f, "%.2f s",
                             def->perfect_window_s) & ED_EDIT_CHANGED) changed = true;
        if (ed_ui_slider_f32("Perf Speed", &a->perfect_speed_mult, 1.00f, 1.60f, "%.2fx",
                             def->perfect_speed_mult) & ED_EDIT_CHANGED) changed = true;
        if (ed_ui_slider_f32("Perf Damage", &a->perfect_dmg_mult, 1.00f, 2.50f, "%.2fx",
                             def->perfect_dmg_mult) & ED_EDIT_CHANGED) changed = true;
    }

    if (ed_ui_section("Damage & Impact", true)) {
        if (ed_ui_slider_f32("Base Damage", &a->base_damage, 1.0f, 500.0f, "%.0f",
                             def->base_damage) & ED_EDIT_CHANGED) changed = true;
        if (ed_ui_slider_f32("Weakpoint", &a->weakpoint_mult, 1.0f, 6.0f, "%.2fx",
                             def->weakpoint_mult) & ED_EDIT_CHANGED) changed = true;
        if (ed_ui_slider_f32("AoE Radius", &a->aoe_radius_m, 0.0f, 25.0f, "%.1f m",
                             def->aoe_radius_m) & ED_EDIT_CHANGED) changed = true;
        if (ed_ui_slider_f32("Cooldown", &a->cooldown_s, 0.0f, 20.0f, "%.2f s",
                             def->cooldown_s) & ED_EDIT_CHANGED) changed = true;
        if (ed_ui_slider_f32("Knockback", &a->knockback, 0.0f, 60.0f, "%.1f",
                             def->knockback) & ED_EDIT_CHANGED) changed = true;
        ed_ui_label("Weakpoint & Knockback (preview)", ED_FONT_UI_SM, ED_COL_TEXT_MUTED);

        float crit = a->base_damage * a->weakpoint_mult;
        float pcrit = crit * a->perfect_dmg_mult;
        float cycle = fmaxf(0.15f, a->draw_time_s + a->cooldown_s);
        ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_SECONDARY,
                        "Crit %.0f | Perf %.0f | DPS %.0f",
                        (double)crit, (double)pcrit, (double)(a->base_damage / cycle));
    }

    if (ed_ui_section("Draw-Tension Curve (preview)", true)) {
        ed_ui_row_begin(3, NULL);
        for (uint32_t c = 0u; c < ED_BOW_CURVE_COUNT; ++c) {
            if (ed_ui_chip(k_curve_names[c], a->curve == (EdBowTensionCurve)c)) {
                a->curve = (EdBowTensionCurve)c;
                changed = true;
            }
        }
        ed_ui_row_end();

        EdRect cr = ed_ui_next_rect(76.0f);
        ed_bow_tuner_draw_tension_curve(a, col, cr);

        if (a->curve == ED_BOW_CURVE_EASE_OUT) {
            if (ed_ui_slider_f32("Ease Power", &a->curve_power, 1.1f, 4.0f, "%.2f",
                                 def->curve_power) & ED_EDIT_CHANGED) changed = true;
        } else if (a->curve == ED_BOW_CURVE_COMPOUND) {
            float pct = a->letoff_frac * 100.0f;
            if (ed_ui_slider_f32("Let-Off", &pct, 20.0f, 85.0f, "%.0f%%",
                                 def->letoff_frac * 100.0f) & ED_EDIT_CHANGED) {
                a->letoff_frac = pct * 0.01f;
                changed = true;
            }
            if (ed_ui_slider_f32("Cam Peak", &a->letoff_peak_t, 0.30f, 0.80f, "%.2f",
                                 def->letoff_peak_t) & ED_EDIT_CHANGED) changed = true;
        }
    }

    if (changed) {
        ed_bow_tuning_sanitize_arrow(a);
        bt_notify_change(t, bit, &act);
    }

    ed_ui_separator();

    /* Apply / Reset / Save / Load */
    (void)ed_ui_checkbox("Live Apply", &t->live_apply);
    ed_ui_row_begin(3, NULL);
    if (ed_ui_button("Apply", ED_BTN_PRIMARY)) {
        ed_bow_tuner_apply(t);
        act = ED_BOW_ACT_APPLIED;
    }
    if (ed_ui_button("Reset", ED_BTN_DEFAULT)) {
        ed_bow_tuner_reset_arrow(t, ai);
        act = ED_BOW_ACT_RESET;
    }
    if (ed_ui_button("Reset All", ED_BTN_GHOST)) {
        ed_bow_tuner_reset_all(t);
        act = ED_BOW_ACT_RESET;
    }
    ed_ui_row_end();

    ed_ui_row_begin(2, NULL);
    if (ed_ui_button("Save JSON", ED_BTN_DEFAULT)) {
        if (ed_bow_tuner_save(t, NULL)) {
            ed_ui_toast(ED_TOAST_OK, "Saved %s", t->file_path);
            act = ED_BOW_ACT_SAVED;
        } else {
            ed_ui_toast(ED_TOAST_ERR, "%s", t->status);
        }
    }
    if (ed_ui_button("Load JSON", ED_BTN_DEFAULT)) {
        if (ed_bow_tuner_load(t, NULL)) {
            ed_ui_toast(ED_TOAST_OK, "Loaded %s", t->file_path);
            act = ED_BOW_ACT_LOADED;
        } else {
            ed_ui_toast(ED_TOAST_WARN, "%s", t->status);
        }
    }
    ed_ui_row_end();

    if (t->status[0] != '\0') {
        ed_ui_label(t->status, ED_FONT_UI_SM,
                    t->status_is_err ? ED_COL_ERR : ED_COL_TEXT_MUTED);
    }

    ed_ui_pop_id();
    return act;
}

EdBowTunerAction ed_bow_tuner_draw(EdBowTuner *t, EdRect rect) {
    if (!t) return ED_BOW_ACT_NONE;
    EdBowTunerAction act = ED_BOW_ACT_NONE;
    if (!ed_ui_panel_begin("Bow & Ballistics", rect, true)) {
        return ED_BOW_ACT_NONE;
    }
    act = ed_bow_tuner_draw_contents(t);
    ed_ui_panel_end();
    return act;
}