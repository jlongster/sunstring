#ifndef BOW_ED_BOW_TUNER_H
#define BOW_ED_BOW_TUNER_H

/*
 * bow — Interactive Weapon Feel & Ballistics Workbench (`ed_bow_tuner.h`)
 *
 *   - Per-arrow-type tuning for all 6 magical arrows (ARROW_STARLIGHT .. ARROW_RIME):
 *       Starlight, Solar, Vortex, Gale Volley, Storm Arc, Astral-Rime.
 *       Parameters: min/max speed (m/s), gravity scale, draw time (s),
 *       sweet-spot perfect-release window (s) & start fraction, perfect-release
 *       speed/damage bonus, base damage, weakpoint multiplier, AoE radius (m),
 *       cooldown (s), knockback, and draw-tension response curve.
 *   - 3-preset quick-load: Balanced, Longbow Sniper, Unhinged Arcade, plus
 *     per-arrow / full Reset and APFS-safe atomic JSON Save/Load
 *     (`assets/bow_tuning.json`).
 *   - Live 2D Ballistic Trajectory Preview Canvas (ed_ui SDF): plots 25%, 60%,
 *     100% draw and Perfect Release arcs out to 120 m with 20/40/60/80/100 m
 *     range ticks, drop-at-50m readout, flight time, apex height, hover probe,
 *     and AoE blast circle at impact.
 *   - Draw-Tension Response Curve: Linear, Ease-Out, and Compound-Bow Let-Off
 *     (plots both stored-power/speed response and felt string-tension curve,
 *     plus the shaded perfect-release sweet-spot band).
 *   - Live / manual `on_apply` callback with a 6-bit changed-arrow mask.
 *
 * Invariants:
 *   - Pure C23 / ObjC-ARC ABI. Zero 3-lane vectors (no float[3] / float3).
 *   - Self-contained atomic persistence (mkstemp + F_FULLFSYNC/fsync + rename).
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "ed_ui.h"
#include "game_abi.h"

#ifdef __cplusplus
extern "C" {
#endif

/* -------------------------------------------------------------------------- */
/* 1. Constants & Enums                                                       */
/* -------------------------------------------------------------------------- */

#define ED_BOW_TUNING_SCHEMA        1u
#define ED_BOW_ARROW_COUNT          ARROW_KIND_COUNT_V6 /* 6 */
#define ED_BOW_DEFAULT_PATH         "assets/bow_tuning.json"
#define ED_BOW_PATH_MAX             512u
#define ED_BOW_STATUS_MAX           160u

#define ED_BOW_BASE_GRAVITY         9.81f
#define ED_BOW_DEFAULT_LAUNCH_H_M   1.65f
#define ED_BOW_DEFAULT_PITCH_DEG    6.0f
#define ED_BOW_PREVIEW_MAX_RANGE_M  120.0f
#define ED_BOW_REF_DROP_RANGE_M     50.0f
#define ED_BOW_ARC_COUNT            4u /* 25%, 60%, 100%, Perfect */

typedef enum : uint8_t {
    ED_BOW_PRESET_BALANCED = 0u,
    ED_BOW_PRESET_SNIPER   = 1u, /* Longbow Sniper */
    ED_BOW_PRESET_ARCADE   = 2u, /* Unhinged Arcade */
    ED_BOW_PRESET_COUNT    = 3u
} EdBowPreset;

typedef enum : uint8_t {
    ED_BOW_CURVE_LINEAR   = 0u,
    ED_BOW_CURVE_EASE_OUT = 1u,
    ED_BOW_CURVE_COMPOUND = 2u, /* compound-bow cam peak + let-off valley */
    ED_BOW_CURVE_COUNT    = 3u
} EdBowTensionCurve;

typedef enum : uint8_t {
    ED_BOW_ACT_NONE     = 0u,
    ED_BOW_ACT_SELECTED = 1u,
    ED_BOW_ACT_CHANGED  = 2u,
    ED_BOW_ACT_APPLIED  = 3u,
    ED_BOW_ACT_PRESET   = 4u,
    ED_BOW_ACT_RESET    = 5u,
    ED_BOW_ACT_SAVED    = 6u,
    ED_BOW_ACT_LOADED   = 7u
} EdBowTunerAction;

/* -------------------------------------------------------------------------- */
/* 2. Tuning & Ballistics Data                                                */
/* -------------------------------------------------------------------------- */

typedef struct EdArrowTuning {
    float             min_speed_mps;      /* [5, 160] m/s at 0% draw */
    float             max_speed_mps;      /* [15, 240] m/s at 100% draw (>= min) */
    float             gravity_scale;      /* [0, 3.0] multiplier on base_gravity */
    float             draw_time_s;        /* [0.10, 2.50] s to reach 100% draw */
    float             perfect_start;      /* [0.65, 1.00] normalized draw start of sweet spot */
    float             perfect_window_s;   /* [0.03, 0.60] s sweet-spot release window */
    float             perfect_speed_mult; /* [1.00, 1.60] velocity bonus on perfect release */
    float             perfect_dmg_mult;   /* [1.00, 2.50] damage bonus on perfect release */
    float             base_damage;        /* [1, 500] at 100% draw */
    float             weakpoint_mult;     /* [1.0, 6.0] headshot / weakpoint multiplier */
    float             aoe_radius_m;       /* [0, 25.0] m blast radius at impact */
    float             cooldown_s;         /* [0, 20.0] s per-shot / charge cooldown */
    float             knockback;          /* [0, 60.0] impulse (m/s) */
    float             curve_power;        /* [1.1, 4.0] exponent for Ease-Out */
    float             letoff_frac;        /* [0.20, 0.85] holding-force drop for Compound */
    float             letoff_peak_t;      /* [0.30, 0.80] cam-peak draw fraction for Compound */
    EdBowTensionCurve curve;
    uint8_t           pad0, pad1, pad2;
} EdArrowTuning;

typedef struct EdBowTuningSet {
    EdArrowTuning arrows[ED_BOW_ARROW_COUNT];
    float         base_gravity;    /* default 9.81 m/s^2 */
    float         launch_height_m; /* default 1.65 m */
    EdBowPreset   preset;          /* last-loaded preset */
    uint8_t       pad0, pad1, pad2;
} EdBowTuningSet;

typedef struct EdBowArcMetrics {
    float launch_speed_mps;
    float vx_mps;
    float vy_mps;
    float eff_gravity;     /* m/s^2 */
    float apex_y_m;        /* peak height above y = 0 */
    float apex_x_m;        /* horizontal range at apex */
    float impact_x_m;      /* range at y = 0 (clamped to max_range if no hit) */
    float flight_time_s;   /* time to y = 0 (or to max_range if still airborne) */
    float drop_at_50m;     /* vertical drop below line-of-sight at x = 50 m (m) */
    float y_at_50m;        /* height above ground at x = 50 m (m) */
    float t_at_50m;        /* flight time to x = 50 m (s) */
    bool  hits_ground;     /* true if y reaches 0 within max_range_m */
    bool  reaches_50m;     /* true if still above y = 0 at x = 50 m */
    uint8_t pad0, pad1;
} EdBowArcMetrics;

typedef void (*EdBowApplyFn)(const EdBowTuningSet *tuning,
                             uint32_t changed_arrow_mask,
                             void *userdata);

typedef struct EdBowTuner {
    EdBowTuningSet tuning;
    uint32_t       selected_arrow;   /* 0 .. ED_BOW_ARROW_COUNT - 1 */
    uint32_t       dirty_mask;       /* 6-bit mask of arrows modified since apply */
    float          aim_pitch_deg;    /* [-10, +45] preview launch elevation */
    bool           live_apply;       /* invoke on_apply automatically on edit */
    bool           show_aoe;         /* draw AoE blast circle at impact */
    bool           show_all_arcs;    /* draw 25/60/100/Perfect (else 100/Perfect) */
    bool           dirty;            /* unsaved changes vs disk */
    bool           status_is_err;
    uint8_t        pad0, pad1, pad2;

    EdBowApplyFn   on_apply;
    void          *apply_user;

    char           file_path[ED_BOW_PATH_MAX];
    char           status[ED_BOW_STATUS_MAX];
} EdBowTuner;

/* -------------------------------------------------------------------------- */
/* 3. Lifecycle, Presets & Metadata                                           */
/* -------------------------------------------------------------------------- */

void ed_bow_tuner_init(EdBowTuner *t, const char *json_path);
void ed_bow_tuner_set_apply_cb(EdBowTuner *t, EdBowApplyFn fn, void *userdata);
void ed_bow_tuner_apply(EdBowTuner *t);

void ed_bow_tuning_fill_preset(EdBowTuningSet *out, EdBowPreset preset);
void ed_bow_tuning_sanitize_arrow(EdArrowTuning *a);
void ed_bow_tuner_load_preset(EdBowTuner *t, EdBowPreset preset);
void ed_bow_tuner_reset_arrow(EdBowTuner *t, uint32_t arrow_idx);
void ed_bow_tuner_reset_all(EdBowTuner *t);

EdArrowTuning       *ed_bow_tuner_current(EdBowTuner *t);
const EdArrowTuning *ed_bow_tuner_get(const EdBowTuner *t, uint32_t arrow_idx);

const char *ed_bow_arrow_name(uint32_t arrow_idx);
const char *ed_bow_arrow_short_name(uint32_t arrow_idx);
const char *ed_bow_arrow_key(uint32_t arrow_idx);
uint32_t    ed_bow_arrow_color(uint32_t arrow_idx); /* sRGB 0xAARRGGBB */
const char *ed_bow_preset_name(EdBowPreset preset);
const char *ed_bow_curve_name(EdBowTensionCurve curve);

/* -------------------------------------------------------------------------- */
/* 4. Draw-Tension & Ballistics Math                                          */
/* -------------------------------------------------------------------------- */

/* Felt string-holding force in [0, 1] for draw fraction u in [0, 1].
 * Compound bows peak at 1.0 near `letoff_peak_t` and drop to `1 - letoff_frac`. */
float ed_bow_eval_hold_tension(const EdArrowTuning *a, float draw01);

/* Normalized stored-power / launch-speed factor in [0, 1] (monotonic 0 -> 1). */
float ed_bow_eval_draw_power(const EdArrowTuning *a, float draw01);

/* Launch speed (m/s) at draw fraction in [0, 1], with optional perfect release. */
float ed_bow_eval_launch_speed(const EdArrowTuning *a, float draw01, bool perfect);

/* Solves 2D parabolic flight metrics from (0, launch_h_m) at `pitch_deg`. */
void ed_bow_solve_ballistics(const EdArrowTuning *a,
                             float base_gravity,
                             float launch_h_m,
                             float pitch_deg,
                             float draw01,
                             bool perfect,
                             float max_range_m,
                             EdBowArcMetrics *out);

/* Low-arc elevation angle (deg) to hit (range_m, target_y_m) from launch_h_m.
 * Returns false if out of range (still writes 45 deg fallback). */
bool ed_bow_solve_aim_pitch(const EdArrowTuning *a,
                            float base_gravity,
                            float launch_h_m,
                            float range_m,
                            float target_y_m,
                            float draw01,
                            bool perfect,
                            float *out_pitch_deg);

/* -------------------------------------------------------------------------- */
/* 5. APFS-Safe Atomic JSON Persistence                                       */
/* -------------------------------------------------------------------------- */

bool ed_bow_tuner_save(EdBowTuner *t, const char *path);
bool ed_bow_tuner_load(EdBowTuner *t, const char *path);

/* -------------------------------------------------------------------------- */
/* 6. Immediate-Mode UI (ed_ui)                                               */
/* -------------------------------------------------------------------------- */

/* Standalone scrollable panel wrapper. */
EdBowTunerAction ed_bow_tuner_draw(EdBowTuner *t, EdRect rect);

/* Drop-in contents for an already-open ed_ui panel. */
EdBowTunerAction ed_bow_tuner_draw_contents(EdBowTuner *t);

/* Reusable 2D preview canvases. */
void ed_bow_tuner_draw_trajectory(const EdBowTuner *t, EdRect rect);
void ed_bow_tuner_draw_tension_curve(const EdArrowTuning *a, uint32_t accent_col, EdRect rect);

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* BOW_ED_BOW_TUNER_H */