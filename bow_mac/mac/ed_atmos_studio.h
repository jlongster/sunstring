#ifndef BOW_ED_ATMOS_STUDIO_H
#define BOW_ED_ATMOS_STUDIO_H

/*
 * bow — Live Atmosphere, Sun-Arc & 3-Way Color-Grading Studio (`ed_atmos_studio.h`)
 *
 *   - Interactive 2D Sun-Arc / Sky-Dome Dial:
 *       * Drag sun azimuth [0, 360) deg and elevation [-10, +85] deg.
 *       * Matches host_mac.m convention: dir = (sin(az)*cos(el), sin(el), -cos(az)*cos(el)).
 *       * 0..24h Time-of-Day scrubber + optional live Animate Cycle toggle & speed.
 *   - 6 Cinematic Mood Presets (dark-mythic palette, ZERO neon-blue/cyan):
 *       0: Golden Hour, 1: Amber Dusk, 2: Storm Twilight,
 *       3: Blood Eclipse, 4: Radiant Dawn, 5: Ash & Ember.
 *   - 2-Mood Blend Scrubber: smoothly blends any two BowMood structs in real time
 *     (slerp sun_dir, log-EV exposure, linear-HDR lerp of remaining lanes).
 *   - 3-Way Color Grading & Atmosphere Trim:
 *       * Lift / Gamma / Gain interactive color discs + R/G/B/Master sliders.
 *       * Temperature, Tint, Saturation, Contrast, Exposure EV.
 *       * Sun Intensity, Fog Density, Fog Height, Volumetric, Bloom, Vignette.
 *   - `ed_atmos_apply_to_mood(st, &mood)` is a strict bit-exact identity when
 *     untouched (immediately after `ed_atmos_init` or `ed_atmos_reset_all`, or
 *     when `st->enabled == false`).
 *   - APFS-safe atomic JSON Save/Load to `assets/moods.json` (coexists cleanly
 *     with `ed_persist.m` / `ed_ws_vfx.m` `schema: 1` `moods` entries).
 *
 * Invariants:
 *   - Pure C23 / ObjC-ARC ABI. Zero 3-lane vectors (always float[4] or scalars).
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

#define ED_ATMOS_PRESET_COUNT      6u
#define ED_ATMOS_NAME_CAP          32u
#define ED_ATMOS_PATH_CAP          512u
#define ED_ATMOS_STATUS_CAP        128u
#define ED_ATMOS_DEFAULT_PATH      "assets/moods.json"

#define ED_ATMOS_AZ_MIN_DEG        0.0f
#define ED_ATMOS_AZ_MAX_DEG        360.0f
#define ED_ATMOS_EL_MIN_DEG        (-10.0f)
#define ED_ATMOS_EL_MAX_DEG        85.0f
#define ED_ATMOS_TOD_DEFAULT_H     16.5f
#define ED_ATMOS_CYCLE_DEFAULT_HPS 0.60f /* simulated hours per real second */

typedef enum : uint8_t {
    ED_ATMOS_PRESET_GOLDEN_HOUR    = 0u,
    ED_ATMOS_PRESET_AMBER_DUSK     = 1u,
    ED_ATMOS_PRESET_STORM_TWILIGHT = 2u,
    ED_ATMOS_PRESET_BLOOD_ECLIPSE  = 3u,
    ED_ATMOS_PRESET_RADIANT_DAWN   = 4u,
    ED_ATMOS_PRESET_ASH_EMBER      = 5u
} EdAtmosPresetId;

typedef enum : uint8_t {
    ED_ATMOS_WHEEL_LIFT  = 0u,
    ED_ATMOS_WHEEL_GAMMA = 1u,
    ED_ATMOS_WHEEL_GAIN  = 2u,
    ED_ATMOS_WHEEL_COUNT = 3u
} EdAtmosWheel;

typedef enum : uint8_t {
    ED_ATMOS_DRAG_NONE  = 0u,
    ED_ATMOS_DRAG_SUN   = 1u,
    ED_ATMOS_DRAG_LIFT  = 2u,
    ED_ATMOS_DRAG_GAMMA = 3u,
    ED_ATMOS_DRAG_GAIN  = 4u
} EdAtmosDrag;

/* Bitmask returned by ed_atmos_draw_panel */
enum : uint32_t {
    ED_ATMOS_ACT_NONE           = 0u,
    ED_ATMOS_ACT_CHANGED        = 1u << 0,
    ED_ATMOS_ACT_PRESET_CHANGED = 1u << 1,
    ED_ATMOS_ACT_SUN_CHANGED    = 1u << 2,
    ED_ATMOS_ACT_GRADE_CHANGED  = 1u << 3,
    ED_ATMOS_ACT_SAVED          = 1u << 4,
    ED_ATMOS_ACT_LOADED         = 1u << 5,
    ED_ATMOS_ACT_RESET          = 1u << 6
};

/* -------------------------------------------------------------------------- */
/* 2. State                                                                   */
/* -------------------------------------------------------------------------- */

typedef struct EdAtmosGrade {
    float lift[4];             /* rgb offset [-0.5, +0.5], w = master; neutral 0 */
    float gamma[4];            /* rgb power  [ 0.5,  2.0], w = master; neutral 1 */
    float gain[4];             /* rgb mult   [ 0.0,  2.0], w = master; neutral 1 */
    float temperature;         /* [-1, +1] cool slate .. warm amber; neutral 0 */
    float tint;                /* [-1, +1] olive .. rose-magenta;    neutral 0 */
    float saturation;          /* [0, 2]   multiplier;               neutral 1 */
    float contrast;            /* [0.5, 1.8] multiplier;             neutral 1 */
    float exposure_ev;         /* [-3, +3] delta EV (2^ev);          neutral 0 */
    float sun_intensity_scale; /* [0, 3]   multiplier;               neutral 1 */
    float fog_density_scale;   /* [0, 4]   multiplier;               neutral 1 */
    float fog_height_scale;    /* [0, 4]   multiplier;               neutral 1 */
    float volumetric_scale;    /* [0, 3]   multiplier;               neutral 1 */
    float bloom_scale;         /* [0, 3]   multiplier;               neutral 1 */
    float vignette_scale;      /* [0, 3]   multiplier;               neutral 1 */
    float pad0;
} EdAtmosGrade;

typedef struct EdAtmosState {
    bool          enabled;        /* false = bypass (apply is identity) */
    bool          override_mood;  /* false until preset/blend selected */
    bool          override_sun;   /* false until dial/ToD/cycle touched */
    bool          blend_enabled;  /* true when scrubbing 2-mood blend */
    bool          animate_cycle;  /* live Time-of-Day cycle */
    bool          external_tick;  /* set when host calls ed_atmos_tick() */
    bool          dirty;          /* unsaved edits since last save/load */
    EdAtmosWheel  active_wheel;   /* selected wheel for R/G/B/Master sliders */
    EdAtmosDrag   drag_widget;    /* latched pointer drag target */
    uint8_t       active_preset;  /* 0 .. ED_ATMOS_PRESET_COUNT - 1 */
    uint8_t       blend_a;        /* 0 .. ED_ATMOS_PRESET_COUNT - 1 */
    uint8_t       blend_b;        /* 0 .. ED_ATMOS_PRESET_COUNT - 1 */

    float         blend_t;        /* [0, 1] between blend_a and blend_b */
    float         sun_az_deg;     /* [0, 360) deg, 0 = -Z (North), 90 = +X (East) */
    float         sun_el_deg;     /* [-10, +85] deg */
    float         tod_hours;      /* [0, 24) hours */
    float         cycle_speed_hps;/* [0.05, 6.0] simulated hours / real sec */

    EdAtmosGrade  grade;

    BowMood       presets[ED_ATMOS_PRESET_COUNT];
    char          preset_names[ED_ATMOS_PRESET_COUNT][ED_ATMOS_NAME_CAP];
    char          json_path[ED_ATMOS_PATH_CAP];
    char          status[ED_ATMOS_STATUS_CAP];
} EdAtmosState;

/* -------------------------------------------------------------------------- */
/* 3. Public API                                                              */
/* -------------------------------------------------------------------------- */

void ed_atmos_init(EdAtmosState *st, const char *json_path_or_null);
void ed_atmos_seed_default_presets(EdAtmosState *st);
void ed_atmos_reset_grade(EdAtmosState *st);
void ed_atmos_reset_all(EdAtmosState *st);

/* Returns true when `ed_atmos_apply_to_mood` is a strict no-op (bit-exact identity). */
bool ed_atmos_is_identity(const EdAtmosState *st);
bool ed_atmos_grade_is_identity(const EdAtmosGrade *g);

/* Copies displayed sun angles from `mood` without enabling `override_sun`. */
void ed_atmos_sync_sun_from_mood(EdAtmosState *st, const BowMood *mood);

/* Preset, blend & sun controls */
const char *ed_atmos_preset_name(uint32_t idx);
uint32_t    ed_atmos_preset_swatch(uint32_t idx); /* sRGB 0xAARRGGBB */
void        ed_atmos_get_default_preset(uint32_t idx, BowMood *out);
void        ed_atmos_select_preset(EdAtmosState *st, uint32_t idx);
void        ed_atmos_set_blend(EdAtmosState *st, uint32_t idx_a, uint32_t idx_b, float t);
void        ed_atmos_set_sun_angles(EdAtmosState *st, float az_deg, float el_deg);
void        ed_atmos_set_tod(EdAtmosState *st, float hours_0_to_24);
void        ed_atmos_tod_to_sun(float hours_0_to_24, float *out_az_deg, float *out_el_deg);
void        ed_atmos_sun_dir_from_angles(float az_deg, float el_deg, float out_dir4[4]);
void        ed_atmos_angles_from_sun_dir(const float dir4[4], float *out_az_deg, float *out_el_deg);

/* Advances Time-of-Day when `st->animate_cycle` is enabled. Marks `external_tick`
 * so `ed_atmos_draw_panel` will not double-advance on the same frame. */
void ed_atmos_tick(EdAtmosState *st, float dt_s);

/* Smoothly blends any two BowMood structs (slerp sun_dir, log-EV exposure). */
void ed_atmos_lerp_mood(const BowMood *a, const BowMood *b, float t, BowMood *out);

/* Applies 3-way Lift/Gamma/Gain + Temp/Tint to a linear-HDR rgba[4] (rgb only). */
void ed_atmos_grade_rgba(const EdAtmosGrade *g, float rgba[4]);

/* Applies active preset/blend, sun override, and 3-way grading/atmosphere trims
 * to `mood` in place. Strict bit-exact identity when untouched! */
void ed_atmos_apply_to_mood(const EdAtmosState *st, BowMood *mood);

/* Bakes the current graded/sun-overridden mood into `st->presets[st->active_preset]`
 * and resets the delta trims to neutral. */
void ed_atmos_bake_to_active_preset(EdAtmosState *st);

/* APFS-safe atomic JSON persistence (defaults to `st->json_path` / `assets/moods.json`). */
bool ed_atmos_save(EdAtmosState *st, const char *path_or_null);
bool ed_atmos_load(EdAtmosState *st, const char *path_or_null);

/* Draws the standalone 2D Sun-Arc / Sky-Dome dial inside `rect`. Returns true if changed. */
bool ed_atmos_draw_sun_dial(EdAtmosState *st, EdRect rect, const BowMood *preview_mood_or_null);

/* Draws the full Atmosphere Studio panel inside `rect`. If `live_mood_or_null` is
 * non-NULL, it is used for sky-dome preview (and is NOT mutated; call
 * `ed_atmos_apply_to_mood` in your frame render path). Returns ED_ATMOS_ACT_* mask. */
uint32_t ed_atmos_draw_panel(EdAtmosState *st, EdRect rect, const BowMood *live_mood_or_null);

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* BOW_ED_ATMOS_STUDIO_H */