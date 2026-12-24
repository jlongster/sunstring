/*
 * bow — Live Atmosphere, Sun-Arc & 3-Way Color-Grading Studio (`ed_atmos_studio.m`)
 */

#import <Foundation/Foundation.h>

#include "ed_atmos_studio.h"

#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

/* -------------------------------------------------------------------------- */
/* 1. Math & Color Helpers                                                    */
/* -------------------------------------------------------------------------- */

static const float kAtmPi      = 3.14159265358979323846f;
static const float kAtmDeg2Rad = 0.01745329251994329577f;
static const float kAtmRad2Deg = 57.2957795130823208768f;

static inline float atm_clampf(float v, float lo, float hi) {
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

static inline float atm_maxf(float a, float b) { return a > b ? a : b; }
static inline float atm_minf(float a, float b) { return a < b ? a : b; }
static inline float atm_lerpf(float a, float b, float t) { return a + (b - a) * t; }

static inline float atm_fin(float v, float fallback) {
    return isfinite(v) ? v : fallback;
}

static inline float atm_wrap_deg(float deg) {
    if (!isfinite(deg)) return 0.0f;
    float r = fmodf(deg, 360.0f);
    if (r < 0.0f) r += 360.0f;
    if (r >= 360.0f) r = 0.0f;
    return r;
}

static inline float atm_wrap_hours(float h) {
    if (!isfinite(h)) return ED_ATMOS_TOD_DEFAULT_H;
    float r = fmodf(h, 24.0f);
    if (r < 0.0f) r += 24.0f;
    if (r >= 24.0f) r = 0.0f;
    return r;
}

static inline uint32_t atm_pack_argb(float r, float g, float b, float a) {
    uint32_t ir = (uint32_t)lroundf(atm_clampf(r, 0.0f, 1.0f) * 255.0f);
    uint32_t ig = (uint32_t)lroundf(atm_clampf(g, 0.0f, 1.0f) * 255.0f);
    uint32_t ib = (uint32_t)lroundf(atm_clampf(b, 0.0f, 1.0f) * 255.0f);
    uint32_t ia = (uint32_t)lroundf(atm_clampf(a, 0.0f, 1.0f) * 255.0f);
    return (ia << 24u) | (ir << 16u) | (ig << 8u) | ib;
}

/* Quick Reinhard + sRGB gamma for previewing linear-HDR BowMood colors in UI. */
static uint32_t atm_hdr_to_argb(float r, float g, float b, float a) {
    r = atm_maxf(0.0f, atm_fin(r, 0.0f));
    g = atm_maxf(0.0f, atm_fin(g, 0.0f));
    b = atm_maxf(0.0f, atm_fin(b, 0.0f));
    r = powf(r / (1.0f + r), 1.0f / 2.2f);
    g = powf(g / (1.0f + g), 1.0f / 2.2f);
    b = powf(b / (1.0f + b), 1.0f / 2.2f);
    return atm_pack_argb(r, g, b, a);
}

/* -------------------------------------------------------------------------- */
/* 2. Six Canonical Cinematic Mood Presets (ZERO neon-blue / cyan)            */
/* -------------------------------------------------------------------------- */

static const char *const kPresetNames[ED_ATMOS_PRESET_COUNT] = {
    "Golden Hour",
    "Amber Dusk",
    "Storm Twilight",
    "Blood Eclipse",
    "Radiant Dawn",
    "Ash & Ember"
};

/* Warm dark-mythic UI swatch colors (sRGB 0xAARRGGBB, zero neon-blue/cyan). */
static const uint32_t kPresetSwatches[ED_ATMOS_PRESET_COUNT] = {
    0xFFE8A849u, /* Golden Hour: honey-gold */
    0xFFD9642Au, /* Amber Dusk: molten amber-crimson */
    0xFF6B534Eu, /* Storm Twilight: bruised ash-bronze */
    0xFFA8202Cu, /* Blood Eclipse: velvet crimson */
    0xFFF2D49Bu, /* Radiant Dawn: alabaster-gold */
    0xFFC2491Du  /* Ash & Ember: smoldering furnace ember */
};

/* Presets 0..4 match bow_core/src/mood.blood; preset 5 is Ash & Ember. */
static const BowMood kDefaultPresets[ED_ATMOS_PRESET_COUNT] = {
    /* 0: Golden Hour */
    {
        .sun_dir_disc       = { 0.3596226f, 0.2497379f, -0.8990565f, 0.022f },
        .sun_col_eclipse    = { 3.25f, 1.98f, 0.92f, 0.00f },
        .corona_col_gain    = { 1.00f, 0.76f, 0.42f, 2.40f },
        .sky_zenith_star    = { 0.032f, 0.095f, 0.32f, 0.55f },
        .sky_mid_cool_aur   = { 0.14f, 0.21f, 0.44f, 0.00f },
        .sky_mid_warm_miew  = { 0.48f, 0.24f, 0.34f, 1.00f },
        .sky_hor_cool_miet  = { 0.46f, 0.36f, 0.44f, 0.76f },
        .sky_hor_warm_oz    = { 1.32f, 0.56f, 0.20f, 1.00f },
        .amb_sky_gtao       = { 0.18f, 0.25f, 0.48f, 0.82f },
        .amb_gnd_ibl        = { 0.20f, 0.14f, 0.085f, 1.00f },
        .rim_col_str        = { 1.00f, 0.72f, 0.38f, 0.18f },
        .cloud_dark_lo      = { 0.20f, 0.16f, 0.32f, 0.43f },
        .cloud_lit_hi       = { 1.65f, 0.86f, 0.41f, 0.72f },
        .cloud_rim_spd      = { 1.35f, 0.78f, 0.30f, 1.00f },
        .fog_params         = { 0.0038f, 0.0040f, 0.34f, 0.86f },
        .fog_tint_start     = { 0.32f, 0.30f, 0.48f, 20.0f },
        .vol_params         = { 0.0045f, 0.065f, 0.72f, 1.00f },
        .post_params        = { 0.88f, 0.65f, 0.20f, 0.35f },
        .grade_params       = { 0.13f, 1.00f, 1.00f, 1.00f },
        .wind_params        = { 0.8412f, 0.5407f, 1.00f, 0.35f },
        .world_fx           = { 1.00f, 1.00f, 0.00f, 1.00f },
        .ambient_motes      = { 0.05f, 0.10f, 0.00f, 0.00f },
        .weather_fx         = { 0.00f, 0.00f, 0.00f, 0.75f },
        .foliage_tint_swirl = { 1.00f, 1.00f, 1.00f, 0.00f },
    },
    /* 1: Amber Dusk */
    {
        .sun_dir_disc       = { 0.5151378f, 0.1480396f, -0.8442259f, 0.024f },
        .sun_col_eclipse    = { 3.10f, 1.18f, 0.36f, 0.00f },
        .corona_col_gain    = { 1.30f, 0.44f, 0.14f, 3.20f },
        .sky_zenith_star    = { 0.022f, 0.016f, 0.088f, 1.35f },
        .sky_mid_cool_aur   = { 0.11f, 0.055f, 0.18f, 0.00f },
        .sky_mid_warm_miew  = { 0.62f, 0.16f, 0.18f, 1.25f },
        .sky_hor_cool_miet  = { 0.36f, 0.14f, 0.22f, 0.80f },
        .sky_hor_warm_oz    = { 1.68f, 0.36f, 0.09f, 1.15f },
        .amb_sky_gtao       = { 0.16f, 0.10f, 0.22f, 0.88f },
        .amb_gnd_ibl        = { 0.17f, 0.08f, 0.052f, 0.85f },
        .rim_col_str        = { 1.24f, 0.46f, 0.16f, 0.28f },
        .cloud_dark_lo      = { 0.11f, 0.052f, 0.13f, 0.38f },
        .cloud_lit_hi       = { 1.85f, 0.52f, 0.16f, 0.68f },
        .cloud_rim_spd      = { 1.75f, 0.56f, 0.15f, 1.20f },
        .fog_params         = { 0.0044f, 0.0052f, 0.42f, 0.88f },
        .fog_tint_start     = { 0.24f, 0.11f, 0.20f, 18.0f },
        .vol_params         = { 0.0058f, 0.055f, 0.78f, 1.35f },
        .post_params        = { 0.94f, 0.58f, 0.25f, 0.40f },
        .grade_params       = { 0.16f, 1.08f, 1.04f, 1.22f },
        .wind_params        = { 0.9209f, 0.3898f, 1.20f, 0.45f },
        .world_fx           = { 0.85f, 0.95f, 0.00f, 2.60f },
        .ambient_motes      = { 1.00f, 0.20f, 0.18f, 0.00f },
        .weather_fx         = { 0.00f, 0.00f, 0.25f, 0.68f },
        .foliage_tint_swirl = { 1.04f, 0.86f, 0.72f, 0.00f },
    },
    /* 2: Storm Twilight */
    {
        .sun_dir_disc       = { -0.4199609f, 0.3649661f, -0.8309227f, 0.020f },
        .sun_col_eclipse    = { 1.28f, 0.88f, 0.68f, 0.00f },
        .corona_col_gain    = { 1.38f, 0.54f, 0.22f, 0.95f },
        .sky_zenith_star    = { 0.018f, 0.012f, 0.032f, 0.15f },
        .sky_mid_cool_aur   = { 0.062f, 0.042f, 0.078f, 0.00f },
        .sky_mid_warm_miew  = { 0.22f, 0.095f, 0.092f, 0.72f },
        .sky_hor_cool_miet  = { 0.13f, 0.085f, 0.125f, 0.58f },
        .sky_hor_warm_oz    = { 0.54f, 0.22f, 0.13f, 0.90f },
        .amb_sky_gtao       = { 0.13f, 0.095f, 0.145f, 0.95f },
        .amb_gnd_ibl        = { 0.078f, 0.048f, 0.044f, 0.70f },
        .rim_col_str        = { 1.22f, 0.62f, 0.30f, 0.42f },
        .cloud_dark_lo      = { 0.028f, 0.019f, 0.036f, 0.18f },
        .cloud_lit_hi       = { 0.28f, 0.17f, 0.19f, 0.48f },
        .cloud_rim_spd      = { 1.28f, 0.60f, 0.26f, 2.80f },
        .fog_params         = { 0.0068f, 0.0075f, 0.52f, 0.90f },
        .fog_tint_start     = { 0.12f, 0.078f, 0.105f, 12.0f },
        .vol_params         = { 0.0072f, 0.048f, 0.58f, 0.78f },
        .post_params        = { 1.08f, 0.52f, 0.26f, 0.45f },
        .grade_params       = { 0.20f, 0.94f, 1.08f, 1.35f },
        .wind_params        = { -0.7071068f, 0.7071068f, 3.10f, 1.25f },
        .world_fx           = { 2.35f, 0.62f, 0.82f, 3.20f },
        .ambient_motes      = { 0.00f, 1.00f, 0.28f, 0.00f },
        .weather_fx         = { 0.85f, 0.00f, 0.50f, 0.82f },
        .foliage_tint_swirl = { 0.78f, 0.68f, 0.62f, 0.25f },
    },
    /* 3: Blood Eclipse */
    {
        .sun_dir_disc       = { 0.0000000f, 0.3090182f, -0.9510561f, 0.028f },
        .sun_col_eclipse    = { 1.85f, 0.58f, 0.24f, 1.00f },
        .corona_col_gain    = { 2.95f, 0.92f, 0.22f, 7.20f },
        .sky_zenith_star    = { 0.011f, 0.002f, 0.016f, 3.20f },
        .sky_mid_cool_aur   = { 0.044f, 0.008f, 0.052f, 1.00f },
        .sky_mid_warm_miew  = { 0.24f, 0.032f, 0.058f, 1.45f },
        .sky_hor_cool_miet  = { 0.098f, 0.018f, 0.072f, 0.86f },
        .sky_hor_warm_oz    = { 0.92f, 0.17f, 0.075f, 1.30f },
        .amb_sky_gtao       = { 0.115f, 0.032f, 0.092f, 0.92f },
        .amb_gnd_ibl        = { 0.068f, 0.020f, 0.028f, 0.55f },
        .rim_col_str        = { 2.15f, 0.52f, 0.22f, 0.58f },
        .cloud_dark_lo      = { 0.016f, 0.004f, 0.020f, 0.56f },
        .cloud_lit_hi       = { 0.42f, 0.088f, 0.12f, 0.84f },
        .cloud_rim_spd      = { 2.65f, 0.94f, 0.26f, 0.60f },
        .fog_params         = { 0.0032f, 0.0036f, 0.28f, 0.78f },
        .fog_tint_start     = { 0.088f, 0.018f, 0.048f, 24.0f },
        .vol_params         = { 0.0038f, 0.040f, 0.72f, 0.90f },
        .post_params        = { 0.94f, 0.88f, 0.14f, 0.50f },
        .grade_params       = { 0.22f, 1.14f, 1.12f, 1.05f },
        .wind_params        = { 0.0000f, -1.0000f, 1.80f, 0.80f },
        .world_fx           = { 0.55f, 0.85f, 0.20f, 3.80f },
        .ambient_motes      = { 0.18f, 0.00f, 1.00f, 0.00f },
        .weather_fx         = { 0.00f, 0.00f, 1.00f, 0.36f },
        .foliage_tint_swirl = { 0.76f, 0.46f, 0.44f, 0.90f },
    },
    /* 4: Radiant Dawn */
    {
        .sun_dir_disc       = { -0.4851298f, 0.2920781f, -0.8242205f, 0.022f },
        .sun_col_eclipse    = { 3.55f, 2.72f, 1.82f, 0.00f },
        .corona_col_gain    = { 1.35f, 1.02f, 0.62f, 3.00f },
        .sky_zenith_star    = { 0.095f, 0.12f, 0.28f, 0.10f },
        .sky_mid_cool_aur   = { 0.30f, 0.28f, 0.40f, 0.00f },
        .sky_mid_warm_miew  = { 0.78f, 0.54f, 0.40f, 1.10f },
        .sky_hor_cool_miet  = { 0.72f, 0.60f, 0.54f, 0.72f },
        .sky_hor_warm_oz    = { 1.82f, 1.18f, 0.66f, 0.85f },
        .amb_sky_gtao       = { 0.34f, 0.30f, 0.36f, 0.72f },
        .amb_gnd_ibl        = { 0.26f, 0.20f, 0.13f, 1.15f },
        .rim_col_str        = { 1.28f, 0.98f, 0.62f, 0.24f },
        .cloud_dark_lo      = { 0.36f, 0.29f, 0.34f, 0.52f },
        .cloud_lit_hi       = { 1.88f, 1.44f, 0.98f, 0.80f },
        .cloud_rim_spd      = { 1.68f, 1.28f, 0.76f, 0.70f },
        .fog_params         = { 0.0030f, 0.0048f, 0.38f, 0.80f },
        .fog_tint_start     = { 0.58f, 0.47f, 0.42f, 26.0f },
        .vol_params         = { 0.0042f, 0.075f, 0.70f, 1.15f },
        .post_params        = { 0.84f, 0.68f, 0.22f, 0.42f },
        .grade_params       = { 0.09f, 1.04f, 0.98f, 1.05f },
        .wind_params        = { -0.8000f, 0.6000f, 0.65f, 0.20f },
        .world_fx           = { 0.28f, 1.45f, 0.15f, 0.70f },
        .ambient_motes      = { 0.14f, 0.00f, 0.00f, 1.00f },
        .weather_fx         = { 0.00f, 0.00f, 0.15f, 0.88f },
        .foliage_tint_swirl = { 1.06f, 1.02f, 0.92f, 0.00f },
    },
    /* 5: Ash & Ember — volcanic soot-charcoal sky, smoky copper sun, glowing ember horizon */
    {
        .sun_dir_disc       = { 0.2850000f, 0.2079117f, -0.9357071f, 0.026f },
        .sun_col_eclipse    = { 2.45f, 0.92f, 0.28f, 0.18f },
        .corona_col_gain    = { 2.10f, 0.62f, 0.16f, 4.10f },
        .sky_zenith_star    = { 0.024f, 0.015f, 0.016f, 0.25f },
        .sky_mid_cool_aur   = { 0.085f, 0.052f, 0.044f, 0.00f },
        .sky_mid_warm_miew  = { 0.46f, 0.14f, 0.065f, 1.38f },
        .sky_hor_cool_miet  = { 0.24f, 0.12f, 0.085f, 0.68f },
        .sky_hor_warm_oz    = { 1.48f, 0.34f, 0.075f, 1.10f },
        .amb_sky_gtao       = { 0.15f, 0.092f, 0.072f, 0.94f },
        .amb_gnd_ibl        = { 0.14f, 0.062f, 0.036f, 0.68f },
        .rim_col_str        = { 1.85f, 0.54f, 0.16f, 0.46f },
        .cloud_dark_lo      = { 0.036f, 0.024f, 0.022f, 0.26f },
        .cloud_lit_hi       = { 0.92f, 0.28f, 0.095f, 0.62f },
        .cloud_rim_spd      = { 2.05f, 0.58f, 0.14f, 1.65f },
        .fog_params         = { 0.0062f, 0.0068f, 0.48f, 0.90f },
        .fog_tint_start     = { 0.19f, 0.098f, 0.068f, 14.0f },
        .vol_params         = { 0.0068f, 0.052f, 0.76f, 1.28f },
        .post_params        = { 0.96f, 0.60f, 0.24f, 0.44f },
        .grade_params       = { 0.21f, 1.06f, 1.10f, 1.28f },
        .wind_params        = { 0.6428f, -0.7660f, 2.05f, 0.78f },
        .world_fx           = { 1.15f, 0.70f, 0.05f, 3.40f },
        .ambient_motes      = { 0.00f, 0.18f, 1.00f, 0.00f },
        .weather_fx         = { 0.00f, 0.00f, 0.35f, 0.58f },
        .foliage_tint_swirl = { 0.84f, 0.58f, 0.42f, 0.55f },
    },
};

/* -------------------------------------------------------------------------- */
/* 3. Init, Reset, Identity & Sun Math                                        */
/* -------------------------------------------------------------------------- */

void ed_atmos_reset_grade(EdAtmosState *st) {
    if (!st) return;
    EdAtmosGrade *g = &st->grade;
    memset(g, 0, sizeof(*g));
    for (int i = 0; i < 4; ++i) {
        g->lift[i]  = 0.0f;
        g->gamma[i] = 1.0f;
        g->gain[i]  = 1.0f;
    }
    g->temperature         = 0.0f;
    g->tint                = 0.0f;
    g->saturation          = 1.0f;
    g->contrast            = 1.0f;
    g->exposure_ev         = 0.0f;
    g->sun_intensity_scale = 1.0f;
    g->fog_density_scale   = 1.0f;
    g->fog_height_scale    = 1.0f;
    g->volumetric_scale    = 1.0f;
    g->bloom_scale         = 1.0f;
    g->vignette_scale      = 1.0f;
}

void ed_atmos_seed_default_presets(EdAtmosState *st) {
    if (!st) return;
    for (uint32_t i = 0u; i < ED_ATMOS_PRESET_COUNT; ++i) {
        st->presets[i] = kDefaultPresets[i];
        snprintf(st->preset_names[i], sizeof(st->preset_names[i]), "%s", kPresetNames[i]);
    }
}

void ed_atmos_init(EdAtmosState *st, const char *json_path_or_null) {
    if (!st) return;
    memset(st, 0, sizeof(*st));
    st->enabled         = true;
    st->override_mood   = false;
    st->override_sun    = false;
    st->blend_enabled   = false;
    st->animate_cycle   = false;
    st->external_tick   = false;
    st->dirty           = false;
    st->active_wheel    = ED_ATMOS_WHEEL_LIFT;
    st->drag_widget     = ED_ATMOS_DRAG_NONE;
    st->active_preset   = (uint8_t)ED_ATMOS_PRESET_GOLDEN_HOUR;
    st->blend_a         = (uint8_t)ED_ATMOS_PRESET_GOLDEN_HOUR;
    st->blend_b         = (uint8_t)ED_ATMOS_PRESET_AMBER_DUSK;
    st->blend_t         = 0.0f;
    st->tod_hours       = ED_ATMOS_TOD_DEFAULT_H;
    st->cycle_speed_hps = ED_ATMOS_CYCLE_DEFAULT_HPS;

    ed_atmos_seed_default_presets(st);
    ed_atmos_reset_grade(st);
    ed_atmos_angles_from_sun_dir(st->presets[0].sun_dir_disc, &st->sun_az_deg, &st->sun_el_deg);

    const char *p = (json_path_or_null && json_path_or_null[0])
                        ? json_path_or_null : ED_ATMOS_DEFAULT_PATH;
    snprintf(st->json_path, sizeof(st->json_path), "%s", p);
    snprintf(st->status, sizeof(st->status), "Identity (untouched)");
}

void ed_atmos_reset_all(EdAtmosState *st) {
    if (!st) return;
    st->override_mood = false;
    st->override_sun  = false;
    st->blend_enabled = false;
    st->animate_cycle = false;
    st->blend_t       = 0.0f;
    st->drag_widget   = ED_ATMOS_DRAG_NONE;
    st->tod_hours     = ED_ATMOS_TOD_DEFAULT_H;
    ed_atmos_reset_grade(st);
    ed_atmos_angles_from_sun_dir(st->presets[st->active_preset].sun_dir_disc,
                                 &st->sun_az_deg, &st->sun_el_deg);
    st->dirty = false;
    snprintf(st->status, sizeof(st->status), "Reset to identity");
}

static bool atm_lgg_wb_is_identity(const EdAtmosGrade *g) {
    for (int i = 0; i < 4; ++i) {
        if (g->lift[i] != 0.0f || g->gamma[i] != 1.0f || g->gain[i] != 1.0f) {
            return false;
        }
    }
    return g->temperature == 0.0f && g->tint == 0.0f;
}

bool ed_atmos_grade_is_identity(const EdAtmosGrade *g) {
    if (!g) return true;
    return atm_lgg_wb_is_identity(g) &&
           g->saturation          == 1.0f &&
           g->contrast            == 1.0f &&
           g->exposure_ev         == 0.0f &&
           g->sun_intensity_scale == 1.0f &&
           g->fog_density_scale   == 1.0f &&
           g->fog_height_scale    == 1.0f &&
           g->volumetric_scale    == 1.0f &&
           g->bloom_scale         == 1.0f &&
           g->vignette_scale      == 1.0f;
}

bool ed_atmos_is_identity(const EdAtmosState *st) {
    if (!st || !st->enabled) return true;
    if (st->override_mood || st->override_sun) return false;
    return ed_atmos_grade_is_identity(&st->grade);
}

const char *ed_atmos_preset_name(uint32_t idx) {
    return (idx < ED_ATMOS_PRESET_COUNT) ? kPresetNames[idx] : kPresetNames[0];
}

uint32_t ed_atmos_preset_swatch(uint32_t idx) {
    return (idx < ED_ATMOS_PRESET_COUNT) ? kPresetSwatches[idx] : kPresetSwatches[0];
}

void ed_atmos_get_default_preset(uint32_t idx, BowMood *out) {
    if (!out) return;
    *out = kDefaultPresets[idx < ED_ATMOS_PRESET_COUNT ? idx : 0u];
}

void ed_atmos_sun_dir_from_angles(float az_deg, float el_deg, float out_dir4[4]) {
    if (!out_dir4) return;
    float az = atm_wrap_deg(az_deg) * kAtmDeg2Rad;
    float el = atm_clampf(atm_fin(el_deg, 15.0f), ED_ATMOS_EL_MIN_DEG, ED_ATMOS_EL_MAX_DEG) * kAtmDeg2Rad;
    float ce = cosf(el);
    out_dir4[0] =  sinf(az) * ce;
    out_dir4[1] =  sinf(el);
    out_dir4[2] = -cosf(az) * ce;
}

void ed_atmos_angles_from_sun_dir(const float dir4[4], float *out_az_deg, float *out_el_deg) {
    if (!dir4) return;
    float x = atm_fin(dir4[0], 0.0f);
    float y = atm_fin(dir4[1], 0.25f);
    float z = atm_fin(dir4[2], -0.96f);
    float len = sqrtf(x * x + y * y + z * z);
    if (len > 1e-6f) { x /= len; y /= len; z /= len; }
    float el = asinf(atm_clampf(y, -1.0f, 1.0f)) * kAtmRad2Deg;
    float az = atan2f(x, -z) * kAtmRad2Deg;
    if (out_az_deg) *out_az_deg = atm_wrap_deg(az);
    if (out_el_deg) *out_el_deg = atm_clampf(el, ED_ATMOS_EL_MIN_DEG, ED_ATMOS_EL_MAX_DEG);
}

/* Cinematic valley solar arc (0 = -Z arch, 90 = +X East, 270 = -X West):
 *   06:00 rises in East (az = 90, el = 0), 12:00 peaks over the northern arch (az = 0, el = 68),
 *   18:00 sets in West (az ~ 270, el = 0), midnight dips gently to el = -10 (az = 180). */
void ed_atmos_tod_to_sun(float hours_0_to_24, float *out_az_deg, float *out_el_deg) {
    float h = atm_wrap_hours(hours_0_to_24);
    /* Hour angle: 0 at noon (12:00), -pi/2 at 06:00, +pi/2 at 18:00 */
    float ha = ((h - 12.0f) / 12.0f) * kAtmPi;
    float sin_el = cosf(ha); /* +1 at noon, 0 at 6/18, -1 at midnight */
    float el = (sin_el >= 0.0f) ? (68.0f * powf(sin_el, 0.88f))
                                : (ED_ATMOS_EL_MIN_DEG * (-sin_el));
    /* Sweep smoothly: 06:00 -> +90 (E), 12:00 -> 0 (N/-Z behind arch), 18:00 -> 270 (W), 00:00 -> 180 (S) */
    float az = atm_wrap_deg(-(h - 12.0f) * 15.0f);
    if (out_az_deg) *out_az_deg = az;
    if (out_el_deg) *out_el_deg = atm_clampf(el, ED_ATMOS_EL_MIN_DEG, ED_ATMOS_EL_MAX_DEG);
}

void ed_atmos_sync_sun_from_mood(EdAtmosState *st, const BowMood *mood) {
    if (!st || !mood || st->override_sun) return;
    ed_atmos_angles_from_sun_dir(mood->sun_dir_disc, &st->sun_az_deg, &st->sun_el_deg);
}

void ed_atmos_select_preset(EdAtmosState *st, uint32_t idx) {
    if (!st || idx >= ED_ATMOS_PRESET_COUNT) return;
    st->active_preset = (uint8_t)idx;
    st->override_mood = true;
    st->blend_enabled = false;
    st->blend_a       = (uint8_t)idx;
    st->blend_t       = 0.0f;
    st->override_sun  = false;
    ed_atmos_angles_from_sun_dir(st->presets[idx].sun_dir_disc,
                                 &st->sun_az_deg, &st->sun_el_deg);
    st->dirty = true;
    snprintf(st->status, sizeof(st->status), "Preset: %s", st->preset_names[idx]);
}

void ed_atmos_set_blend(EdAtmosState *st, uint32_t idx_a, uint32_t idx_b, float t) {
    if (!st) return;
    st->blend_a       = (uint8_t)(idx_a % ED_ATMOS_PRESET_COUNT);
    st->blend_b       = (uint8_t)(idx_b % ED_ATMOS_PRESET_COUNT);
    st->blend_t       = atm_clampf(atm_fin(t, 0.0f), 0.0f, 1.0f);
    st->blend_enabled = true;
    st->override_mood = true;
    st->dirty         = true;
}

void ed_atmos_set_sun_angles(EdAtmosState *st, float az_deg, float el_deg) {
    if (!st) return;
    st->sun_az_deg   = atm_wrap_deg(az_deg);
    st->sun_el_deg   = atm_clampf(atm_fin(el_deg, 15.0f), ED_ATMOS_EL_MIN_DEG, ED_ATMOS_EL_MAX_DEG);
    st->override_sun = true;
    st->dirty        = true;
}

void ed_atmos_set_tod(EdAtmosState *st, float hours_0_to_24) {
    if (!st) return;
    st->tod_hours = atm_wrap_hours(hours_0_to_24);
    ed_atmos_tod_to_sun(st->tod_hours, &st->sun_az_deg, &st->sun_el_deg);
    st->override_sun = true;
    st->dirty        = true;
}

static void atm_advance_cycle(EdAtmosState *st, float dt_s) {
    if (!st || !st->animate_cycle || !isfinite(dt_s) || dt_s <= 0.0f) return;
    float dt = atm_minf(dt_s, 0.25f);
    float spd = atm_clampf(atm_fin(st->cycle_speed_hps, ED_ATMOS_CYCLE_DEFAULT_HPS), 0.05f, 6.0f);
    st->tod_hours = atm_wrap_hours(st->tod_hours + dt * spd);
    ed_atmos_tod_to_sun(st->tod_hours, &st->sun_az_deg, &st->sun_el_deg);
    st->override_sun = true;
}

void ed_atmos_tick(EdAtmosState *st, float dt_s) {
    if (!st) return;
    st->external_tick = true;
    atm_advance_cycle(st, dt_s);
}

/* -------------------------------------------------------------------------- */
/* 4. Mood Blending & 3-Way Color Grading                                     */
/* -------------------------------------------------------------------------- */

static void atm_lerp4(const float a[4], const float b[4], float t, float out[4]) {
    out[0] = atm_lerpf(a[0], b[0], t);
    out[1] = atm_lerpf(a[1], b[1], t);
    out[2] = atm_lerpf(a[2], b[2], t);
    out[3] = atm_lerpf(a[3], b[3], t);
}

void ed_atmos_lerp_mood(const BowMood *a, const BowMood *b, float t, BowMood *out) {
    if (!out) return;
    if (!a && !b) return;
    if (!a) { *out = *b; return; }
    if (!b) { *out = *a; return; }
    if (!isfinite(t) || t <= 0.0f) { *out = *a; return; }
    if (t >= 1.0f) { *out = *b; return; }

    BowMood r;
    /* Slerp unit sun direction */
    float ax = a->sun_dir_disc[0], ay = a->sun_dir_disc[1], az = a->sun_dir_disc[2];
    float bx = b->sun_dir_disc[0], by = b->sun_dir_disc[1], bz = b->sun_dir_disc[2];
    float al = sqrtf(ax * ax + ay * ay + az * az);
    float bl = sqrtf(bx * bx + by * by + bz * bz);
    if (al > 1e-6f) { ax /= al; ay /= al; az /= al; }
    if (bl > 1e-6f) { bx /= bl; by /= bl; bz /= bl; }
    float dot = atm_clampf(ax * bx + ay * by + az * bz, -1.0f, 1.0f);
    float sx, sy, sz;
    if (dot > 0.9995f) {
        sx = atm_lerpf(ax, bx, t);
        sy = atm_lerpf(ay, by, t);
        sz = atm_lerpf(az, bz, t);
    } else if (dot < -0.9995f) {
        /* Antipodal: arc upward through zenith */
        float ang = kAtmPi * t;
        sx = ax * cosf(ang);
        sy = ay * cosf(ang) + sinf(ang);
        sz = az * cosf(ang);
    } else {
        float theta = acosf(dot);
        float s = sinf(theta);
        float wa = sinf((1.0f - t) * theta) / s;
        float wb = sinf(t * theta) / s;
        sx = ax * wa + bx * wb;
        sy = ay * wa + by * wb;
        sz = az * wa + bz * wb;
    }
    float sl = sqrtf(sx * sx + sy * sy + sz * sz);
    if (sl > 1e-6f) { sx /= sl; sy /= sl; sz /= sl; }
    r.sun_dir_disc[0] = sx;
    r.sun_dir_disc[1] = sy;
    r.sun_dir_disc[2] = sz;
    r.sun_dir_disc[3] = atm_lerpf(a->sun_dir_disc[3], b->sun_dir_disc[3], t);

    atm_lerp4(a->sun_col_eclipse,    b->sun_col_eclipse,    t, r.sun_col_eclipse);
    atm_lerp4(a->corona_col_gain,    b->corona_col_gain,    t, r.corona_col_gain);
    atm_lerp4(a->sky_zenith_star,    b->sky_zenith_star,    t, r.sky_zenith_star);
    atm_lerp4(a->sky_mid_cool_aur,   b->sky_mid_cool_aur,   t, r.sky_mid_cool_aur);
    atm_lerp4(a->sky_mid_warm_miew,  b->sky_mid_warm_miew,  t, r.sky_mid_warm_miew);
    atm_lerp4(a->sky_hor_cool_miet,  b->sky_hor_cool_miet,  t, r.sky_hor_cool_miet);
    atm_lerp4(a->sky_hor_warm_oz,    b->sky_hor_warm_oz,    t, r.sky_hor_warm_oz);
    atm_lerp4(a->amb_sky_gtao,       b->amb_sky_gtao,       t, r.amb_sky_gtao);
    atm_lerp4(a->amb_gnd_ibl,        b->amb_gnd_ibl,        t, r.amb_gnd_ibl);
    atm_lerp4(a->rim_col_str,        b->rim_col_str,        t, r.rim_col_str);
    atm_lerp4(a->cloud_dark_lo,      b->cloud_dark_lo,      t, r.cloud_dark_lo);
    atm_lerp4(a->cloud_lit_hi,       b->cloud_lit_hi,       t, r.cloud_lit_hi);
    atm_lerp4(a->cloud_rim_spd,      b->cloud_rim_spd,      t, r.cloud_rim_spd);
    atm_lerp4(a->fog_params,         b->fog_params,         t, r.fog_params);
    atm_lerp4(a->fog_tint_start,     b->fog_tint_start,     t, r.fog_tint_start);
    atm_lerp4(a->vol_params,         b->vol_params,         t, r.vol_params);
    atm_lerp4(a->post_params,        b->post_params,        t, r.post_params);
    atm_lerp4(a->grade_params,       b->grade_params,       t, r.grade_params);
    atm_lerp4(a->wind_params,        b->wind_params,        t, r.wind_params);
    atm_lerp4(a->world_fx,           b->world_fx,           t, r.world_fx);
    atm_lerp4(a->ambient_motes,      b->ambient_motes,      t, r.ambient_motes);
    atm_lerp4(a->weather_fx,         b->weather_fx,         t, r.weather_fx);
    atm_lerp4(a->foliage_tint_swirl, b->foliage_tint_swirl, t, r.foliage_tint_swirl);

    /* Log-EV exposure interpolation (matches mood.blood) */
    if (a->post_params[0] > 1e-4f && b->post_params[0] > 1e-4f) {
        r.post_params[0] = exp2f(atm_lerpf(log2f(a->post_params[0]),
                                           log2f(b->post_params[0]), t));
    }
    *out = r;
}

void ed_atmos_grade_rgba(const EdAtmosGrade *g, float rgba[4]) {
    if (!g || !rgba || atm_lgg_wb_is_identity(g)) return;

    /* White-balance multipliers from Temperature (amber <-> slate) and Tint (olive <-> rose) */
    float temp = atm_clampf(atm_fin(g->temperature, 0.0f), -1.0f, 1.0f);
    float tint = atm_clampf(atm_fin(g->tint, 0.0f), -1.0f, 1.0f);
    float wb[4] = {
        atm_maxf(0.1f, 1.0f + 0.28f * temp + 0.10f * tint),
        atm_maxf(0.1f, 1.0f - 0.18f * tint),
        atm_maxf(0.1f, 1.0f - 0.28f * temp + 0.10f * tint),
        1.0f
    };

    float lift_m  = atm_fin(g->lift[3],  0.0f);
    float gamma_m = atm_clampf(atm_fin(g->gamma[3], 1.0f), 0.25f, 4.0f);
    float gain_m  = atm_maxf(0.0f, atm_fin(g->gain[3], 1.0f));

    for (int c = 0; c < 3; ++c) {
        float v = atm_maxf(0.0f, atm_fin(rgba[c], 0.0f)) * wb[c];
        float lf = atm_clampf(atm_fin(g->lift[c], 0.0f) + lift_m, -0.8f, 0.8f);
        float gm = atm_clampf(atm_fin(g->gamma[c], 1.0f) * gamma_m, 0.25f, 4.0f);
        float gn = atm_maxf(0.0f, atm_fin(g->gain[c], 1.0f) * gain_m);

        /* HDR-safe Lift-Gamma-Gain: lift fades out smoothly at v >= 1 so HDR stays clean. */
        float shadow_w = 1.0f - atm_clampf(v, 0.0f, 1.0f);
        v = atm_maxf(0.0f, gn * (v + lf * shadow_w * 0.5f));
        if (gm != 1.0f && v > 0.0f) {
            v = powf(v, 1.0f / gm);
        }
        rgba[c] = isfinite(v) ? v : 0.0f;
    }
}

void ed_atmos_apply_to_mood(const EdAtmosState *st, BowMood *mood) {
    if (!st || !mood || ed_atmos_is_identity(st)) return;

    /* 1. Optional preset or 2-mood blend override */
    if (st->override_mood) {
        if (st->blend_enabled) {
            uint32_t ia = st->blend_a % ED_ATMOS_PRESET_COUNT;
            uint32_t ib = st->blend_b % ED_ATMOS_PRESET_COUNT;
            ed_atmos_lerp_mood(&st->presets[ia], &st->presets[ib], st->blend_t, mood);
        } else {
            uint32_t ip = st->active_preset % ED_ATMOS_PRESET_COUNT;
            *mood = st->presets[ip];
        }
    }

    float orig_sun_sum = mood->sun_col_eclipse[0] + mood->sun_col_eclipse[1] + mood->sun_col_eclipse[2];

    /* 2. Optional Sun-Arc / Time-of-Day override */
    if (st->override_sun) {
        ed_atmos_sun_dir_from_angles(st->sun_az_deg, st->sun_el_deg, mood->sun_dir_disc);
        if (st->sun_el_deg < 0.0f) {
            /* Smooth sub-horizon twilight fade (floor 0.08 keeps host_mac hasMood > 0.01). */
            float k = atm_clampf(-st->sun_el_deg / 10.0f, 0.0f, 1.0f);
            float fade = atm_lerpf(1.0f, 0.08f, k);
            mood->sun_col_eclipse[0] *= fade;
            mood->sun_col_eclipse[1] *= fade * atm_lerpf(1.0f, 0.72f, k);
            mood->sun_col_eclipse[2] *= fade * atm_lerpf(1.0f, 0.55f, k);
            mood->sky_zenith_star[3] = atm_maxf(mood->sky_zenith_star[3], 2.2f * k);
        }
    }

    /* 3. 3-Way Lift / Gamma / Gain + Temperature / Tint on linear-HDR color lanes */
    const EdAtmosGrade *g = &st->grade;
    if (!atm_lgg_wb_is_identity(g)) {
        ed_atmos_grade_rgba(g, mood->sun_col_eclipse);
        ed_atmos_grade_rgba(g, mood->corona_col_gain);
        ed_atmos_grade_rgba(g, mood->sky_zenith_star);
        ed_atmos_grade_rgba(g, mood->sky_mid_cool_aur);
        ed_atmos_grade_rgba(g, mood->sky_mid_warm_miew);
        ed_atmos_grade_rgba(g, mood->sky_hor_cool_miet);
        ed_atmos_grade_rgba(g, mood->sky_hor_warm_oz);
        ed_atmos_grade_rgba(g, mood->amb_sky_gtao);
        ed_atmos_grade_rgba(g, mood->amb_gnd_ibl);
        ed_atmos_grade_rgba(g, mood->rim_col_str);
        ed_atmos_grade_rgba(g, mood->cloud_dark_lo);
        ed_atmos_grade_rgba(g, mood->cloud_lit_hi);
        ed_atmos_grade_rgba(g, mood->cloud_rim_spd);
        ed_atmos_grade_rgba(g, mood->fog_tint_start);
        ed_atmos_grade_rgba(g, mood->foliage_tint_swirl);
    }

    /* 4. Scalar atmosphere & post-process trims (each skipped when exact neutral) */
    if (g->sun_intensity_scale != 1.0f) {
        float s = atm_maxf(0.0f, atm_fin(g->sun_intensity_scale, 1.0f));
        mood->sun_col_eclipse[0] *= s;
        mood->sun_col_eclipse[1] *= s;
        mood->sun_col_eclipse[2] *= s;
    }
    if (g->fog_density_scale != 1.0f) {
        mood->fog_params[0] = atm_maxf(0.0f, mood->fog_params[0] * atm_fin(g->fog_density_scale, 1.0f));
    }
    if (g->fog_height_scale != 1.0f) {
        mood->fog_params[1] = atm_maxf(0.0f, mood->fog_params[1] * atm_fin(g->fog_height_scale, 1.0f));
    }
    if (g->volumetric_scale != 1.0f) {
        mood->vol_params[3] = atm_maxf(0.0f, mood->vol_params[3] * atm_fin(g->volumetric_scale, 1.0f));
    }
    if (g->exposure_ev != 0.0f) {
        float ev = atm_clampf(atm_fin(g->exposure_ev, 0.0f), -6.0f, 6.0f);
        mood->post_params[0] = atm_maxf(1e-4f, mood->post_params[0] * exp2f(ev));
    }
    if (g->bloom_scale != 1.0f) {
        mood->post_params[2] = atm_maxf(0.0f, mood->post_params[2] * atm_fin(g->bloom_scale, 1.0f));
    }
    if (g->vignette_scale != 1.0f) {
        mood->grade_params[0] = atm_clampf(mood->grade_params[0] * atm_fin(g->vignette_scale, 1.0f), 0.0f, 1.0f);
    }
    if (g->saturation != 1.0f) {
        mood->grade_params[1] = atm_maxf(0.0f, mood->grade_params[1] * atm_fin(g->saturation, 1.0f));
    }
    if (g->contrast != 1.0f) {
        mood->grade_params[2] = atm_maxf(0.1f, mood->grade_params[2] * atm_fin(g->contrast, 1.0f));
    }

    /* Keep sun_col_eclipse sum slightly above 0.01 if it began valid, so
     * host_mac.m's `hasMood` guard never snaps back to the hardcoded fallback. */
    float new_sun_sum = mood->sun_col_eclipse[0] + mood->sun_col_eclipse[1] + mood->sun_col_eclipse[2];
    if (orig_sun_sum > 0.015f && new_sun_sum < 0.015f) {
        mood->sun_col_eclipse[0] = 0.010f;
        mood->sun_col_eclipse[1] = 0.004f;
        mood->sun_col_eclipse[2] = 0.002f;
    }
}

void ed_atmos_bake_to_active_preset(EdAtmosState *st) {
    if (!st) return;
    uint32_t idx = st->active_preset % ED_ATMOS_PRESET_COUNT;
    BowMood baked = st->presets[idx];
    bool prev_en = st->enabled;
    st->enabled = true;
    ed_atmos_apply_to_mood(st, &baked);
    st->enabled = prev_en;

    st->presets[idx]  = baked;
    st->blend_enabled = false;
    st->blend_t       = 0.0f;
    st->override_sun  = false;
    st->override_mood = true;
    ed_atmos_reset_grade(st);
    ed_atmos_angles_from_sun_dir(baked.sun_dir_disc, &st->sun_az_deg, &st->sun_el_deg);
    st->dirty = true;
    snprintf(st->status, sizeof(st->status), "Baked into %s", st->preset_names[idx]);
}

/* -------------------------------------------------------------------------- */
/* 5. APFS-Safe Atomic JSON Save / Load (`assets/moods.json`)                 */
/* -------------------------------------------------------------------------- */

static bool atm_write_bytes_atomic(const char *path, const void *data, size_t len,
                                   char *err_buf, size_t err_cap) {
    if (!path || !path[0] || !data) {
        if (err_buf && err_cap) snprintf(err_buf, err_cap, "Invalid path/data");
        return false;
    }
    @autoreleasepool {
        NSString *nsPath = [NSString stringWithUTF8String:path];
        if (!nsPath) return false;
        NSString *dir = [nsPath stringByDeletingLastPathComponent];
        if (dir.length > 0) {
            NSError *mkErr = nil;
            if (![[NSFileManager defaultManager] createDirectoryAtPath:dir
                                           withIntermediateDirectories:YES
                                                            attributes:nil
                                                                 error:&mkErr]) {
                if (err_buf && err_cap) {
                    snprintf(err_buf, err_cap, "mkdir failed: %s",
                             mkErr.localizedDescription.UTF8String ?: "?");
                }
                return false;
            }
        }
    }

    char tmp_path[ED_ATMOS_PATH_CAP + 32u];
    int n = snprintf(tmp_path, sizeof(tmp_path), "%s.XXXXXX.tmp", path);
    if (n <= 0 || (size_t)n >= sizeof(tmp_path)) {
        if (err_buf && err_cap) snprintf(err_buf, err_cap, "Path too long");
        return false;
    }

    int fd = mkstemps(tmp_path, 4);
    if (fd < 0) {
        if (err_buf && err_cap) snprintf(err_buf, err_cap, "mkstemps: %s", strerror(errno));
        return false;
    }

    const uint8_t *ptr = (const uint8_t *)data;
    size_t rem = len;
    while (rem > 0u) {
        ssize_t w = write(fd, ptr, rem);
        if (w < 0) {
            if (errno == EINTR) continue;
            if (err_buf && err_cap) snprintf(err_buf, err_cap, "write: %s", strerror(errno));
            (void)close(fd);
            (void)unlink(tmp_path);
            return false;
        }
        ptr += (size_t)w;
        rem -= (size_t)w;
    }

#ifdef F_FULLFSYNC
    if (fcntl(fd, F_FULLFSYNC) != 0) (void)fsync(fd);
#else
    (void)fsync(fd);
#endif

    if (close(fd) != 0) {
        if (err_buf && err_cap) snprintf(err_buf, err_cap, "close: %s", strerror(errno));
        (void)unlink(tmp_path);
        return false;
    }

    if (rename(tmp_path, path) != 0) {
        if (err_buf && err_cap) snprintf(err_buf, err_cap, "rename: %s", strerror(errno));
        (void)unlink(tmp_path);
        return false;
    }
    return true;
}

static NSArray<NSNumber *> *atm_f4_to_ns(const float v[4]) {
    return @[ @(atm_fin(v[0], 0.0f)), @(atm_fin(v[1], 0.0f)),
              @(atm_fin(v[2], 0.0f)), @(atm_fin(v[3], 0.0f)) ];
}

static void atm_ns_to_f4(id obj, float dst[4]) {
    if (![obj isKindOfClass:[NSArray class]]) return;
    NSArray *arr = (NSArray *)obj;
    if (arr.count < 4u) return;
    for (NSUInteger i = 0u; i < 4u; ++i) {
        id el = arr[i];
        if ([el isKindOfClass:[NSNumber class]]) {
            float fv = [(NSNumber *)el floatValue];
            if (isfinite(fv)) dst[i] = fv;
        }
    }
}

static float atm_dict_f(NSDictionary *d, NSString *k, float def) {
    id v = d[k];
    if ([v isKindOfClass:[NSNumber class]]) {
        float fv = [(NSNumber *)v floatValue];
        return isfinite(fv) ? fv : def;
    }
    return def;
}

static bool atm_dict_b(NSDictionary *d, NSString *k, bool def) {
    id v = d[k];
    if ([v isKindOfClass:[NSNumber class]]) return [(NSNumber *)v boolValue] != NO;
    return def;
}

static NSDictionary *atm_mood_to_ns(const BowMood *m) {
    return @{
        @"sun_dir_disc":       atm_f4_to_ns(m->sun_dir_disc),
        @"sun_col_eclipse":    atm_f4_to_ns(m->sun_col_eclipse),
        @"corona_col_gain":    atm_f4_to_ns(m->corona_col_gain),
        @"sky_zenith_star":    atm_f4_to_ns(m->sky_zenith_star),
        @"sky_mid_cool_aur":   atm_f4_to_ns(m->sky_mid_cool_aur),
        @"sky_mid_warm_miew":  atm_f4_to_ns(m->sky_mid_warm_miew),
        @"sky_hor_cool_miet":  atm_f4_to_ns(m->sky_hor_cool_miet),
        @"sky_hor_warm_oz":    atm_f4_to_ns(m->sky_hor_warm_oz),
        @"amb_sky_gtao":       atm_f4_to_ns(m->amb_sky_gtao),
        @"amb_gnd_ibl":        atm_f4_to_ns(m->amb_gnd_ibl),
        @"rim_col_str":        atm_f4_to_ns(m->rim_col_str),
        @"cloud_dark_lo":      atm_f4_to_ns(m->cloud_dark_lo),
        @"cloud_lit_hi":       atm_f4_to_ns(m->cloud_lit_hi),
        @"cloud_rim_spd":      atm_f4_to_ns(m->cloud_rim_spd),
        @"fog_params":         atm_f4_to_ns(m->fog_params),
        @"fog_tint_start":     atm_f4_to_ns(m->fog_tint_start),
        @"vol_params":         atm_f4_to_ns(m->vol_params),
        @"post_params":        atm_f4_to_ns(m->post_params),
        @"grade_params":       atm_f4_to_ns(m->grade_params),
        @"wind_params":        atm_f4_to_ns(m->wind_params),
        @"world_fx":           atm_f4_to_ns(m->world_fx),
        @"ambient_motes":      atm_f4_to_ns(m->ambient_motes),
        @"weather_fx":         atm_f4_to_ns(m->weather_fx),
        @"foliage_tint_swirl": atm_f4_to_ns(m->foliage_tint_swirl),
    };
}

static void atm_ns_to_mood(NSDictionary *d, BowMood *m) {
    if (![d isKindOfClass:[NSDictionary class]] || !m) return;
    atm_ns_to_f4(d[@"sun_dir_disc"],       m->sun_dir_disc);
    atm_ns_to_f4(d[@"sun_col_eclipse"],    m->sun_col_eclipse);
    atm_ns_to_f4(d[@"corona_col_gain"],    m->corona_col_gain);
    atm_ns_to_f4(d[@"sky_zenith_star"],    m->sky_zenith_star);
    atm_ns_to_f4(d[@"sky_mid_cool_aur"],   m->sky_mid_cool_aur);
    atm_ns_to_f4(d[@"sky_mid_warm_miew"],  m->sky_mid_warm_miew);
    atm_ns_to_f4(d[@"sky_hor_cool_miet"],  m->sky_hor_cool_miet);
    atm_ns_to_f4(d[@"sky_hor_warm_oz"],    m->sky_hor_warm_oz);
    atm_ns_to_f4(d[@"amb_sky_gtao"],       m->amb_sky_gtao);
    atm_ns_to_f4(d[@"amb_gnd_ibl"],        m->amb_gnd_ibl);
    atm_ns_to_f4(d[@"rim_col_str"],        m->rim_col_str);
    atm_ns_to_f4(d[@"cloud_dark_lo"],      m->cloud_dark_lo);
    atm_ns_to_f4(d[@"cloud_lit_hi"],       m->cloud_lit_hi);
    atm_ns_to_f4(d[@"cloud_rim_spd"],      m->cloud_rim_spd);
    atm_ns_to_f4(d[@"fog_params"],         m->fog_params);
    atm_ns_to_f4(d[@"fog_tint_start"],     m->fog_tint_start);
    atm_ns_to_f4(d[@"vol_params"],         m->vol_params);
    atm_ns_to_f4(d[@"post_params"],        m->post_params);
    atm_ns_to_f4(d[@"grade_params"],       m->grade_params);
    atm_ns_to_f4(d[@"wind_params"],        m->wind_params);
    atm_ns_to_f4(d[@"world_fx"],           m->world_fx);
    atm_ns_to_f4(d[@"ambient_motes"],      m->ambient_motes);
    atm_ns_to_f4(d[@"weather_fx"],         m->weather_fx);
    atm_ns_to_f4(d[@"foliage_tint_swirl"], m->foliage_tint_swirl);
}

extern void ed_core_resolve_write_path(const char *rel_or_dev, char *out, size_t cap);
extern void ed_core_resolve_read_path(const char *rel_or_dev, char *out, size_t cap);

bool ed_atmos_save(EdAtmosState *st, const char *path_or_null) {
    if (!st) return false;
    const char *raw_dst = (path_or_null && path_or_null[0])
                              ? path_or_null
                              : (st->json_path[0] ? st->json_path : ED_ATMOS_DEFAULT_PATH);
    char dst_buf[1024];
    ed_core_resolve_write_path(raw_dst, dst_buf, sizeof(dst_buf));
    const char *dst = dst_buf;
    @autoreleasepool {
        NSMutableArray *moods = [NSMutableArray arrayWithCapacity:ED_ATMOS_PRESET_COUNT];
        for (uint32_t i = 0u; i < ED_ATMOS_PRESET_COUNT; ++i) {
            const BowMood *m = &st->presets[i];
            float az_deg = 0.0f, el_deg = 15.0f;
            ed_atmos_angles_from_sun_dir(m->sun_dir_disc, &az_deg, &el_deg);
            float smax = atm_maxf(m->sun_col_eclipse[0],
                                  atm_maxf(m->sun_col_eclipse[1], m->sun_col_eclipse[2]));
            float sint = smax > 1e-4f ? smax : 1.0f;
            float ev = m->post_params[0] > 1e-4f ? log2f(m->post_params[0]) : 0.0f;
            NSString *nm = [NSString stringWithUTF8String:st->preset_names[i]] ?: @"Mood";

            /* Include BowEdMood-compatible summary keys + full 384 B bow_mood payload. */
            [moods addObject:@{
                @"name":               nm,
                @"sun_az_rad":         @(az_deg * kAtmDeg2Rad),
                @"sun_el_rad":         @(el_deg * kAtmDeg2Rad),
                @"sun_r":              @(atm_fin(m->sun_col_eclipse[0] / sint, 1.0f)),
                @"sun_g":              @(atm_fin(m->sun_col_eclipse[1] / sint, 0.7f)),
                @"sun_b":              @(atm_fin(m->sun_col_eclipse[2] / sint, 0.4f)),
                @"sun_intensity":      @(atm_fin(sint, 1.0f)),
                @"zenith_r":           @(atm_fin(m->sky_zenith_star[0], 0.03f)),
                @"zenith_g":           @(atm_fin(m->sky_zenith_star[1], 0.05f)),
                @"zenith_b":           @(atm_fin(m->sky_zenith_star[2], 0.15f)),
                @"star_vis":           @(atm_fin(m->sky_zenith_star[3], 0.5f)),
                @"horizon_r":          @(atm_fin(m->sky_hor_warm_oz[0], 1.0f)),
                @"horizon_g":          @(atm_fin(m->sky_hor_warm_oz[1], 0.5f)),
                @"horizon_b":          @(atm_fin(m->sky_hor_warm_oz[2], 0.2f)),
                @"fog_r":              @(atm_fin(m->fog_tint_start[0], 0.2f)),
                @"fog_g":              @(atm_fin(m->fog_tint_start[1], 0.15f)),
                @"fog_b":              @(atm_fin(m->fog_tint_start[2], 0.2f)),
                @"fog_density":        @(atm_fin(m->fog_params[0], 0.004f)),
                @"fog_height_falloff": @(atm_fin(m->fog_params[1], 0.004f)),
                @"vol_scatter":        @(atm_fin(m->vol_params[3], 1.0f)),
                @"gtao_str":           @(atm_fin(m->amb_sky_gtao[3], 0.85f)),
                @"exposure_ev":        @(atm_fin(ev, 0.0f)),
                @"bloom_str":          @(atm_fin(m->post_params[2], 0.2f)),
                @"wind_speed":         @(atm_fin(m->wind_params[2], 1.0f)),
                @"wind_gust":          @(atm_fin(m->wind_params[3], 0.35f)),
                @"bow_mood":           atm_mood_to_ns(m),
            }];
        }

        const EdAtmosGrade *g = &st->grade;
        NSDictionary *studio = @{
            @"version":         @1,
            @"enabled":         @(st->enabled),
            @"override_mood":   @(st->override_mood),
            @"override_sun":    @(st->override_sun),
            @"blend_enabled":   @(st->blend_enabled),
            @"animate_cycle":   @(st->animate_cycle),
            @"active_preset":   @(st->active_preset),
            @"blend_a":         @(st->blend_a),
            @"blend_b":         @(st->blend_b),
            @"blend_t":         @(atm_fin(st->blend_t, 0.0f)),
            @"sun_az_deg":      @(atm_fin(st->sun_az_deg, 0.0f)),
            @"sun_el_deg":      @(atm_fin(st->sun_el_deg, 15.0f)),
            @"tod_hours":       @(atm_fin(st->tod_hours, ED_ATMOS_TOD_DEFAULT_H)),
            @"cycle_speed_hps": @(atm_fin(st->cycle_speed_hps, ED_ATMOS_CYCLE_DEFAULT_HPS)),
            @"grade": @{
                @"lift":                atm_f4_to_ns(g->lift),
                @"gamma":               atm_f4_to_ns(g->gamma),
                @"gain":                atm_f4_to_ns(g->gain),
                @"temperature":         @(atm_fin(g->temperature, 0.0f)),
                @"tint":                @(atm_fin(g->tint, 0.0f)),
                @"saturation":          @(atm_fin(g->saturation, 1.0f)),
                @"contrast":            @(atm_fin(g->contrast, 1.0f)),
                @"exposure_ev":         @(atm_fin(g->exposure_ev, 0.0f)),
                @"sun_intensity_scale": @(atm_fin(g->sun_intensity_scale, 1.0f)),
                @"fog_density_scale":   @(atm_fin(g->fog_density_scale, 1.0f)),
                @"fog_height_scale":    @(atm_fin(g->fog_height_scale, 1.0f)),
                @"volumetric_scale":    @(atm_fin(g->volumetric_scale, 1.0f)),
                @"bloom_scale":         @(atm_fin(g->bloom_scale, 1.0f)),
                @"vignette_scale":      @(atm_fin(g->vignette_scale, 1.0f)),
            },
        };

        NSDictionary *root = @{
            @"schema":       @1,
            @"active_mood":  @(st->active_preset),
            @"moods":        moods,
            @"atmos_studio": studio,
        };

        NSError *jsErr = nil;
        NSJSONWritingOptions opts = NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys;
        NSData *data = [NSJSONSerialization dataWithJSONObject:root options:opts error:&jsErr];
        if (!data) {
            snprintf(st->status, sizeof(st->status), "JSON encode failed");
            return false;
        }
        NSMutableData *buf = [data mutableCopy];
        const char nl = '\n';
        [buf appendBytes:&nl length:1];

        char err[96] = {0};
        if (!atm_write_bytes_atomic(dst, buf.bytes, (size_t)buf.length, err, sizeof(err))) {
            snprintf(st->status, sizeof(st->status), "Save failed: %s", err);
            return false;
        }
        if (dst != st->json_path) {
            snprintf(st->json_path, sizeof(st->json_path), "%s", dst);
        }
        st->dirty = false;
        snprintf(st->status, sizeof(st->status), "Saved %s", dst);
        return true;
    }
}

bool ed_atmos_load(EdAtmosState *st, const char *path_or_null) {
    if (!st) return false;
    const char *raw_src = (path_or_null && path_or_null[0])
                              ? path_or_null
                              : (st->json_path[0] ? st->json_path : ED_ATMOS_DEFAULT_PATH);
    char src_buf[1024];
    ed_core_resolve_read_path(raw_src, src_buf, sizeof(src_buf));
    const char *src = src_buf;
    @autoreleasepool {
        NSString *nsPath = [NSString stringWithUTF8String:src];
        if (!nsPath) return false;
        NSData *data = [NSData dataWithContentsOfFile:nsPath];
        if (!data || data.length == 0u) {
            snprintf(st->status, sizeof(st->status), "Not found: %s", src);
            return false;
        }
        NSError *jsErr = nil;
        id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&jsErr];
        if (![obj isKindOfClass:[NSDictionary class]]) {
            snprintf(st->status, sizeof(st->status), "Invalid JSON: %s", src);
            return false;
        }
        NSDictionary *root = (NSDictionary *)obj;

        id moodsObj = root[@"moods"];
        if ([moodsObj isKindOfClass:[NSArray class]]) {
            NSArray *arr = (NSArray *)moodsObj;
            NSUInteger n = arr.count < ED_ATMOS_PRESET_COUNT ? arr.count : ED_ATMOS_PRESET_COUNT;
            for (NSUInteger i = 0u; i < n; ++i) {
                if (![arr[i] isKindOfClass:[NSDictionary class]]) continue;
                NSDictionary *md = (NSDictionary *)arr[i];
                id nm = md[@"name"];
                if ([nm isKindOfClass:[NSString class]] && [(NSString *)nm length] > 0u) {
                    snprintf(st->preset_names[i], sizeof(st->preset_names[i]),
                             "%s", [(NSString *)nm UTF8String]);
                }
                BowMood *dst = &st->presets[i];
                if ([md[@"bow_mood"] isKindOfClass:[NSDictionary class]]) {
                    atm_ns_to_mood((NSDictionary *)md[@"bow_mood"], dst);
                } else {
                    /* Graceful import of legacy BowEdMood-only entries */
                    float az_r = atm_dict_f(md, @"sun_az_rad", 0.35f);
                    float el_r = atm_dict_f(md, @"sun_el_rad", 0.25f);
                    ed_atmos_sun_dir_from_angles(az_r * kAtmRad2Deg, el_r * kAtmRad2Deg,
                                                 dst->sun_dir_disc);
                    float si = atm_dict_f(md, @"sun_intensity", 1.0f);
                    dst->sun_col_eclipse[0] = atm_dict_f(md, @"sun_r", dst->sun_col_eclipse[0]) * si;
                    dst->sun_col_eclipse[1] = atm_dict_f(md, @"sun_g", dst->sun_col_eclipse[1]) * si;
                    dst->sun_col_eclipse[2] = atm_dict_f(md, @"sun_b", dst->sun_col_eclipse[2]) * si;
                    dst->sky_zenith_star[0] = atm_dict_f(md, @"zenith_r", dst->sky_zenith_star[0]);
                    dst->sky_zenith_star[1] = atm_dict_f(md, @"zenith_g", dst->sky_zenith_star[1]);
                    dst->sky_zenith_star[2] = atm_dict_f(md, @"zenith_b", dst->sky_zenith_star[2]);
                    dst->sky_zenith_star[3] = atm_dict_f(md, @"star_vis", dst->sky_zenith_star[3]);
                    dst->sky_hor_warm_oz[0] = atm_dict_f(md, @"horizon_r", dst->sky_hor_warm_oz[0]);
                    dst->sky_hor_warm_oz[1] = atm_dict_f(md, @"horizon_g", dst->sky_hor_warm_oz[1]);
                    dst->sky_hor_warm_oz[2] = atm_dict_f(md, @"horizon_b", dst->sky_hor_warm_oz[2]);
                    dst->fog_tint_start[0]  = atm_dict_f(md, @"fog_r", dst->fog_tint_start[0]);
                    dst->fog_tint_start[1]  = atm_dict_f(md, @"fog_g", dst->fog_tint_start[1]);
                    dst->fog_tint_start[2]  = atm_dict_f(md, @"fog_b", dst->fog_tint_start[2]);
                    dst->fog_params[0]      = atm_dict_f(md, @"fog_density", dst->fog_params[0]);
                    dst->fog_params[1]      = atm_dict_f(md, @"fog_height_falloff", dst->fog_params[1]);
                    dst->vol_params[3]      = atm_dict_f(md, @"vol_scatter", dst->vol_params[3]);
                    dst->amb_sky_gtao[3]    = atm_dict_f(md, @"gtao_str", dst->amb_sky_gtao[3]);
                    if (md[@"exposure_ev"]) {
                        dst->post_params[0] = exp2f(atm_clampf(atm_dict_f(md, @"exposure_ev", 0.0f), -6.0f, 6.0f));
                    }
                    dst->post_params[2]     = atm_dict_f(md, @"bloom_str", dst->post_params[2]);
                    dst->wind_params[2]     = atm_dict_f(md, @"wind_speed", dst->wind_params[2]);
                    dst->wind_params[3]     = atm_dict_f(md, @"wind_gust", dst->wind_params[3]);
                }
            }
        }

        id studioObj = root[@"atmos_studio"];
        if ([studioObj isKindOfClass:[NSDictionary class]]) {
            NSDictionary *sd = (NSDictionary *)studioObj;
            st->enabled       = atm_dict_b(sd, @"enabled", true);
            st->override_mood = atm_dict_b(sd, @"override_mood", false);
            st->override_sun  = atm_dict_b(sd, @"override_sun", false);
            st->blend_enabled = atm_dict_b(sd, @"blend_enabled", false);
            st->animate_cycle = atm_dict_b(sd, @"animate_cycle", false);
            st->active_preset = (uint8_t)atm_clampf(atm_dict_f(sd, @"active_preset", 0.0f),
                                                    0.0f, (float)(ED_ATMOS_PRESET_COUNT - 1u));
            st->blend_a       = (uint8_t)atm_clampf(atm_dict_f(sd, @"blend_a", 0.0f),
                                                    0.0f, (float)(ED_ATMOS_PRESET_COUNT - 1u));
            st->blend_b       = (uint8_t)atm_clampf(atm_dict_f(sd, @"blend_b", 1.0f),
                                                    0.0f, (float)(ED_ATMOS_PRESET_COUNT - 1u));
            st->blend_t       = atm_clampf(atm_dict_f(sd, @"blend_t", 0.0f), 0.0f, 1.0f);
            st->sun_az_deg    = atm_wrap_deg(atm_dict_f(sd, @"sun_az_deg", st->sun_az_deg));
            st->sun_el_deg    = atm_clampf(atm_dict_f(sd, @"sun_el_deg", st->sun_el_deg),
                                           ED_ATMOS_EL_MIN_DEG, ED_ATMOS_EL_MAX_DEG);
            st->tod_hours     = atm_wrap_hours(atm_dict_f(sd, @"tod_hours", ED_ATMOS_TOD_DEFAULT_H));
            st->cycle_speed_hps = atm_clampf(atm_dict_f(sd, @"cycle_speed_hps", ED_ATMOS_CYCLE_DEFAULT_HPS),
                                             0.05f, 6.0f);

            id gObj = sd[@"grade"];
            if ([gObj isKindOfClass:[NSDictionary class]]) {
                NSDictionary *gd = (NSDictionary *)gObj;
                EdAtmosGrade *g = &st->grade;
                ed_atmos_reset_grade(st);
                atm_ns_to_f4(gd[@"lift"],  g->lift);
                atm_ns_to_f4(gd[@"gamma"], g->gamma);
                atm_ns_to_f4(gd[@"gain"],  g->gain);
                g->temperature         = atm_clampf(atm_dict_f(gd, @"temperature", 0.0f), -1.0f, 1.0f);
                g->tint                = atm_clampf(atm_dict_f(gd, @"tint", 0.0f), -1.0f, 1.0f);
                g->saturation          = atm_clampf(atm_dict_f(gd, @"saturation", 1.0f), 0.0f, 2.0f);
                g->contrast            = atm_clampf(atm_dict_f(gd, @"contrast", 1.0f), 0.5f, 1.8f);
                g->exposure_ev         = atm_clampf(atm_dict_f(gd, @"exposure_ev", 0.0f), -3.0f, 3.0f);
                g->sun_intensity_scale = atm_clampf(atm_dict_f(gd, @"sun_intensity_scale", 1.0f), 0.0f, 3.0f);
                g->fog_density_scale   = atm_clampf(atm_dict_f(gd, @"fog_density_scale", 1.0f), 0.0f, 4.0f);
                g->fog_height_scale    = atm_clampf(atm_dict_f(gd, @"fog_height_scale", 1.0f), 0.0f, 4.0f);
                g->volumetric_scale    = atm_clampf(atm_dict_f(gd, @"volumetric_scale", 1.0f), 0.0f, 3.0f);
                g->bloom_scale         = atm_clampf(atm_dict_f(gd, @"bloom_scale", 1.0f), 0.0f, 3.0f);
                g->vignette_scale      = atm_clampf(atm_dict_f(gd, @"vignette_scale", 1.0f), 0.0f, 3.0f);
            }
        } else if (root[@"active_mood"]) {
            uint32_t am = (uint32_t)atm_clampf(atm_dict_f(root, @"active_mood", 0.0f),
                                               0.0f, (float)(ED_ATMOS_PRESET_COUNT - 1u));
            st->active_preset = (uint8_t)am;
        }

        if (src != st->json_path) {
            snprintf(st->json_path, sizeof(st->json_path), "%s", src);
        }
        st->dirty = false;
        snprintf(st->status, sizeof(st->status), "Loaded %s", src);
        return true;
    }
}

/* -------------------------------------------------------------------------- */
/* 6. Interactive 2D Sun-Arc / Sky-Dome Dial                                  */
/* -------------------------------------------------------------------------- */

static EdVec2 atm_polar_to_pt(EdVec2 c, float radius, float az_deg, float el_deg) {
    /* Center = +85 deg (zenith), outer rim = -10 deg (sub-horizon twilight). */
    const float span = ED_ATMOS_EL_MAX_DEG - ED_ATMOS_EL_MIN_DEG; /* 95 deg */
    float frac = atm_clampf((ED_ATMOS_EL_MAX_DEG - el_deg) / span, 0.0f, 1.0f);
    float r = frac * radius;
    float az = az_deg * kAtmDeg2Rad;
    /* az=0 -> top (N, -Z), az=90 -> right (E, +X) */
    return (EdVec2){ c.x + sinf(az) * r, c.y - cosf(az) * r };
}

bool ed_atmos_draw_sun_dial(EdAtmosState *st, EdRect rect, const BowMood *preview_mood_or_null) {
    if (!st || rect.w < 40.0f || rect.h < 40.0f) return false;
    bool changed = false;

    const BowMood *pm = preview_mood_or_null
                            ? preview_mood_or_null
                            : &st->presets[st->active_preset % ED_ATMOS_PRESET_COUNT];

    float pad = 14.0f;
    float R = atm_maxf(18.0f, 0.5f * atm_minf(rect.w, rect.h) - pad);
    EdVec2 c = { rect.x + rect.w * 0.5f, rect.y + rect.h * 0.5f };
    const float span = ED_ATMOS_EL_MAX_DEG - ED_ATMOS_EL_MIN_DEG;
    float r_hor = R * (ED_ATMOS_EL_MAX_DEG / span); /* 0 deg horizon */
    float r_30  = R * ((ED_ATMOS_EL_MAX_DEG - 30.0f) / span);
    float r_60  = R * ((ED_ATMOS_EL_MAX_DEG - 60.0f) / span);

    /* Background card */
    ed_ui_draw_rect(rect, ED_UI_RAD_CARD, ED_COL_INPUT_WELL, ED_COL_BORDER, 1.0f);

    /* Concentric sky-dome tint from active mood (sub-horizon -> horizon -> mid -> zenith) */
    uint32_t col_sub = 0xFF141012u;
    uint32_t col_hor = atm_hdr_to_argb(pm->sky_hor_warm_oz[0] * 0.55f,
                                       pm->sky_hor_warm_oz[1] * 0.55f,
                                       pm->sky_hor_warm_oz[2] * 0.55f, 0.85f);
    uint32_t col_mid = atm_hdr_to_argb(pm->sky_mid_warm_miew[0] * 0.55f,
                                       pm->sky_mid_warm_miew[1] * 0.55f,
                                       pm->sky_mid_warm_miew[2] * 0.55f, 0.88f);
    uint32_t col_zen = atm_hdr_to_argb(pm->sky_zenith_star[0] * 0.9f,
                                       pm->sky_zenith_star[1] * 0.9f,
                                       pm->sky_zenith_star[2] * 0.9f, 0.92f);

    ed_ui_draw_circle(c, R,     col_sub, 0x38FFFFFFu, 1.0f);
    ed_ui_draw_circle(c, r_hor, col_hor, 0x88F0B24Cu, 1.25f);
    ed_ui_draw_circle(c, r_30,  col_mid, 0x28FFFFFFu, 1.0f);
    ed_ui_draw_circle(c, r_60,  col_zen, 0x22FFFFFFu, 1.0f);

    /* Cardinal crosshairs */
    ed_ui_draw_line((EdVec2){ c.x - R, c.y }, (EdVec2){ c.x + R, c.y }, 1.0f, 0x22FFFFFFu, true);
    ed_ui_draw_line((EdVec2){ c.x, c.y - R }, (EdVec2){ c.x, c.y + R }, 1.0f, 0x22FFFFFFu, true);

    /* 0..24h Time-of-Day solar path curve */
    const int segs = 32;
    for (int i = 0; i < segs; ++i) {
        float h0 = (24.0f * (float)i) / (float)segs;
        float h1 = (24.0f * (float)(i + 1)) / (float)segs;
        float az0 = 0.0f, el0 = 0.0f, az1 = 0.0f, el1 = 0.0f;
        ed_atmos_tod_to_sun(h0, &az0, &el0);
        ed_atmos_tod_to_sun(h1, &az1, &el1);
        EdVec2 p0 = atm_polar_to_pt(c, R, az0, el0);
        EdVec2 p1 = atm_polar_to_pt(c, R, az1, el1);
        bool day = (el0 >= 0.0f && el1 >= 0.0f);
        uint32_t lc = day ? 0x66F0B24Cu : 0x2CF0B24Cu;
        ed_ui_draw_line(p0, p1, day ? 1.2f : 0.9f, lc, !day);
    }

    /* Cardinal labels (N = -Z Arch) */
    ed_ui_label_at((EdRect){ c.x - 8.0f, c.y - R - 13.0f, 16.0f, 12.0f }, "N", ED_FONT_UI_SM, ED_COL_GOLD, 0);
    ed_ui_label_at((EdRect){ c.x - 8.0f, c.y + R + 1.0f,  16.0f, 12.0f }, "S", ED_FONT_UI_SM, ED_COL_TEXT_MUTED, 0);
    ed_ui_label_at((EdRect){ c.x + R + 2.0f, c.y - 6.0f,  12.0f, 12.0f }, "E", ED_FONT_UI_SM, ED_COL_TEXT_MUTED, 0);
    ed_ui_label_at((EdRect){ c.x - R - 14.0f, c.y - 6.0f, 12.0f, 12.0f }, "W", ED_FONT_UI_SM, ED_COL_TEXT_MUTED, 0);

    /* Pointer interaction */
    const EdInput *in = ed_ui_get_input();
    if (in) {
        float dx = in->mx - c.x;
        float dy = in->my - c.y;
        float dist = sqrtf(dx * dx + dy * dy);
        bool in_dial = (dist <= R + 6.0f) && !ed_ui_is_point_in_popup(in->mx, in->my);

        if (in->focus_lost || !(in->buttons & ED_MB_LEFT) || ed_ui_key_pressed(in, ED_KEY_ESC)) {
            if (st->drag_widget == ED_ATMOS_DRAG_SUN) st->drag_widget = ED_ATMOS_DRAG_NONE;
        }
        if ((in->pressed & ED_MB_LEFT) && in_dial && st->drag_widget == ED_ATMOS_DRAG_NONE) {
            if (in->mods & ED_MOD_OPT) {
                /* Alt-click resets sun override */
                st->override_sun = false;
                st->animate_cycle = false;
                ed_atmos_angles_from_sun_dir(pm->sun_dir_disc, &st->sun_az_deg, &st->sun_el_deg);
                changed = true;
            } else {
                st->drag_widget = ED_ATMOS_DRAG_SUN;
                st->animate_cycle = false;
            }
        }
        if (st->drag_widget == ED_ATMOS_DRAG_SUN) {
            ed_ui_set_cursor_hint(ED_CURSOR_CROSSHAIR);
            float frac = atm_clampf(dist / R, 0.0f, 1.0f);
            float new_el = ED_ATMOS_EL_MAX_DEG - frac * span;
            float new_az = (dist > 1.0f) ? atm_wrap_deg(atan2f(dx, -dy) * kAtmRad2Deg)
                                         : st->sun_az_deg;
            if (new_az != st->sun_az_deg || new_el != st->sun_el_deg || !st->override_sun) {
                ed_atmos_set_sun_angles(st, new_az, new_el);
                changed = true;
            }
        } else if (in_dial) {
            ed_ui_set_cursor_hint(ED_CURSOR_HAND);
        }
    }

    /* Sun ray + glowing marker */
    EdVec2 sp = atm_polar_to_pt(c, R, st->sun_az_deg, st->sun_el_deg);
    bool below = (st->sun_el_deg < 0.0f);
    bool eclipse = (pm->sun_col_eclipse[3] > 0.25f);
    uint32_t sun_col = atm_hdr_to_argb(pm->sun_col_eclipse[0],
                                       pm->sun_col_eclipse[1],
                                       pm->sun_col_eclipse[2], 1.0f);
    ed_ui_draw_line(c, sp, 1.0f, ed_col_with_alpha(ED_COL_GOLD, below ? 0.25f : 0.55f), false);
    ed_ui_draw_circle(sp, 10.0f, ed_col_with_alpha(sun_col, below ? 0.14f : 0.30f), 0u, 0.0f);
    if (eclipse) {
        ed_ui_draw_circle(sp, 5.5f, 0xFF14070Au, 0xFFF07A2Au, 1.8f);
    } else if (below) {
        ed_ui_draw_circle(sp, 4.5f, 0xFF241614u, 0xFFD97736u, 1.4f);
    } else {
        ed_ui_draw_circle(sp, 5.0f, sun_col, 0xFFFFF3D6u, 1.4f);
    }

    /* Compact corner readouts */
    char info[48];
    snprintf(info, sizeof(info), "Az %.0f°  El %+.0f°", st->sun_az_deg, st->sun_el_deg);
    ed_ui_label_at((EdRect){ rect.x + 6.0f, rect.y + rect.h - 16.0f, rect.w - 12.0f, 14.0f },
                   info, ED_FONT_MONO, ED_COL_TEXT_SECONDARY, -1);
    int hh = (int)floorf(st->tod_hours) % 24;
    int mm = (int)floorf((st->tod_hours - floorf(st->tod_hours)) * 60.0f) % 60;
    char clk[16];
    snprintf(clk, sizeof(clk), "%02d:%02d", hh, mm);
    ed_ui_label_at((EdRect){ rect.x + 6.0f, rect.y + 4.0f, rect.w - 12.0f, 14.0f },
                   clk, ED_FONT_MONO, ED_COL_GOLD, 1);
    return changed;
}

/* -------------------------------------------------------------------------- */
/* 7. Interactive 3-Way Color Disc (Lift / Gamma / Gain)                      */
/* -------------------------------------------------------------------------- */

static bool atm_draw_color_disc(EdAtmosState *st, EdRect rect,
                                const char *title, EdAtmosWheel wheel,
                                EdAtmosDrag drag_id, float rgba[4],
                                float neutral, float radius_scale) {
    bool changed = false;
    bool selected = (st->active_wheel == wheel);

    ed_ui_label_at((EdRect){ rect.x, rect.y, rect.w, 13.0f },
                   title, ED_FONT_UI_SM,
                   selected ? ED_COL_GOLD : ED_COL_TEXT_SECONDARY, 0);

    float disc_top = rect.y + 14.0f;
    float disc_h = atm_maxf(28.0f, rect.h - 16.0f);
    float R = atm_maxf(14.0f, 0.5f * atm_minf(rect.w - 4.0f, disc_h) - 2.0f);
    EdVec2 c = { rect.x + rect.w * 0.5f, disc_top + disc_h * 0.5f };

    /* Disc well + subtle 12-dot muted hue ring (no neon-blue/cyan) */
    uint32_t bd = selected ? ed_col_with_alpha(ED_COL_GOLD, 0.65f) : ED_COL_BORDER;
    ed_ui_draw_circle(c, R, ED_COL_INPUT_WELL, bd, selected ? 1.4f : 1.0f);
    ed_ui_draw_circle(c, R * 0.5f, 0u, 0x18FFFFFFu, 1.0f);
    ed_ui_draw_line((EdVec2){ c.x - R + 3.0f, c.y }, (EdVec2){ c.x + R - 3.0f, c.y }, 1.0f, 0x18FFFFFFu, false);
    ed_ui_draw_line((EdVec2){ c.x, c.y - R + 3.0f }, (EdVec2){ c.x, c.y + R - 3.0f }, 1.0f, 0x18FFFFFFu, false);

    static const float kS3 = 0.8660254f; /* sqrt(3)/2 */
    for (int i = 0; i < 12; ++i) {
        float ang = ((float)i / 12.0f) * 2.0f * kAtmPi;
        float ux = cosf(ang), uy = sinf(ang);
        float hr = 0.52f + 0.32f * ux;
        float hg = 0.52f + 0.32f * (-0.5f * ux + kS3 * uy);
        float hb = 0.52f + 0.32f * (-0.5f * ux - kS3 * uy);
        EdVec2 dp = { c.x + ux * (R - 3.5f), c.y - uy * (R - 3.5f) };
        ed_ui_draw_circle(dp, 2.0f, atm_pack_argb(hr, hg, hb, 0.72f), 0u, 0.0f);
    }

    /* Pointer drag / Alt-click reset */
    const EdInput *in = ed_ui_get_input();
    if (in) {
        float dx = in->mx - c.x;
        float dy = -(in->my - c.y); /* +Y up */
        float dist = sqrtf(dx * dx + dy * dy);
        bool inside = (dist <= R + 3.0f) && !ed_ui_is_point_in_popup(in->mx, in->my);

        if (in->focus_lost || !(in->buttons & ED_MB_LEFT) || ed_ui_key_pressed(in, ED_KEY_ESC)) {
            if (st->drag_widget == drag_id) st->drag_widget = ED_ATMOS_DRAG_NONE;
        }
        if ((in->pressed & ED_MB_LEFT) && inside && st->drag_widget == ED_ATMOS_DRAG_NONE) {
            st->active_wheel = wheel;
            if ((in->mods & ED_MOD_OPT) || in->clicks >= 2u) {
                rgba[0] = rgba[1] = rgba[2] = rgba[3] = neutral;
                changed = true;
            } else {
                st->drag_widget = drag_id;
            }
        }
        if (st->drag_widget == drag_id) {
            ed_ui_set_cursor_hint(ED_CURSOR_CROSSHAIR);
            float max_r = atm_maxf(4.0f, R - 4.0f);
            float ux = dx / max_r;
            float uy = dy / max_r;
            float ul = sqrtf(ux * ux + uy * uy);
            if (ul > 1.0f) { ux /= ul; uy /= ul; }
            /* Zero-sum 120-deg RGB chroma projection */
            float dr = ux * radius_scale;
            float dg = (-0.5f * ux + kS3 * uy) * radius_scale;
            float db = (-0.5f * ux - kS3 * uy) * radius_scale;
            float lo = (wheel == ED_ATMOS_WHEEL_LIFT) ? -0.5f : (wheel == ED_ATMOS_WHEEL_GAMMA ? 0.5f : 0.0f);
            float hi = (wheel == ED_ATMOS_WHEEL_LIFT) ?  0.5f : 2.0f;
            rgba[0] = atm_clampf(neutral + dr, lo, hi);
            rgba[1] = atm_clampf(neutral + dg, lo, hi);
            rgba[2] = atm_clampf(neutral + db, lo, hi);
            changed = true;
        }
    }

    /* Inverse-project current RGB delta back to puck position */
    float dr = (rgba[0] - neutral) / radius_scale;
    float dg = (rgba[1] - neutral) / radius_scale;
    float db = (rgba[2] - neutral) / radius_scale;
    float px = (2.0f / 3.0f) * (dr - 0.5f * dg - 0.5f * db);
    float py = (2.0f / 3.0f) * (kS3 * (dg - db));
    float pl = sqrtf(px * px + py * py);
    if (pl > 1.0f) { px /= pl; py /= pl; }

    float max_r = atm_maxf(4.0f, R - 4.0f);
    EdVec2 puck = { c.x + px * max_r, c.y - py * max_r };
    uint32_t pcol = atm_pack_argb(0.65f + 0.35f * px,
                                  0.65f + 0.35f * (-0.5f * px + kS3 * py),
                                  0.65f + 0.35f * (-0.5f * px - kS3 * py), 1.0f);
    ed_ui_draw_line(c, puck, 1.0f, 0x55FFFFFFu, false);
    ed_ui_draw_circle(puck, 4.0f, pcol, 0xFFFFFFFFu, 1.2f);
    return changed;
}

/* -------------------------------------------------------------------------- */
/* 8. Full Atmosphere Studio Panel                                            */
/* -------------------------------------------------------------------------- */

uint32_t ed_atmos_draw_panel(EdAtmosState *st, EdRect rect, const BowMood *live_mood_or_null) {
    if (!st) return ED_ATMOS_ACT_NONE;
    uint32_t acts = ED_ATMOS_ACT_NONE;

    if (!st->external_tick && st->animate_cycle) {
        atm_advance_cycle(st, ed_ui_get_dt());
        acts |= ED_ATMOS_ACT_SUN_CHANGED | ED_ATMOS_ACT_CHANGED;
    }
    if (live_mood_or_null && !st->override_sun && !st->override_mood) {
        ed_atmos_sync_sun_from_mood(st, live_mood_or_null);
    }

    /* Compute preview mood for the sky-dome dial */
    BowMood preview = live_mood_or_null
                          ? *live_mood_or_null
                          : st->presets[st->active_preset % ED_ATMOS_PRESET_COUNT];
    ed_atmos_apply_to_mood(st, &preview);

    if (!ed_ui_panel_begin("Atmosphere Studio", rect, true)) {
        ed_ui_panel_end();
        return acts;
    }
    ed_ui_push_id_str("ed_atmos_studio");

    /* Top bar: Enable toggle + Save / Load / Reset */
    {
        static const float w4[4] = { 1.1f, 0.85f, 0.85f, 0.85f };
        ed_ui_row_begin(4, w4);
        if (ed_ui_toggle("Live", &st->enabled)) {
            acts |= ED_ATMOS_ACT_CHANGED;
        }
        if (ed_ui_button(st->dirty ? "Save*" : "Save", ED_BTN_PRIMARY)) {
            if (ed_atmos_save(st, NULL)) {
                acts |= ED_ATMOS_ACT_SAVED;
                ed_ui_toast(ED_TOAST_OK, "Saved %s", st->json_path);
            } else {
                ed_ui_toast(ED_TOAST_ERR, "%s", st->status);
            }
        }
        if (ed_ui_button("Load", ED_BTN_DEFAULT)) {
            if (ed_atmos_load(st, NULL)) {
                acts |= ED_ATMOS_ACT_LOADED | ED_ATMOS_ACT_CHANGED;
                ed_ui_toast(ED_TOAST_OK, "Loaded %s", st->json_path);
            } else {
                ed_ui_toast(ED_TOAST_WARN, "%s", st->status);
            }
        }
        if (ed_ui_button("Reset", ED_BTN_GHOST)) {
            ed_atmos_reset_all(st);
            acts |= ED_ATMOS_ACT_RESET | ED_ATMOS_ACT_CHANGED;
        }
        ed_ui_row_end();
    }

    /* Section 1: 2D Sun-Arc / Sky-Dome Dial & Time-of-Day */
    if (ed_ui_section("Sun-Arc & Time of Day", true)) {
        EdRect dial_r = ed_ui_next_rect(148.0f);
        if (ed_atmos_draw_sun_dial(st, dial_r, &preview)) {
            acts |= ED_ATMOS_ACT_SUN_CHANGED | ED_ATMOS_ACT_CHANGED;
        }
        ed_ui_spacing(4.0f);

        float tod = st->tod_hours;
        if (ed_ui_slider_f32("Time of Day", &tod, 0.0f, 24.0f, "%.2fh", ED_ATMOS_TOD_DEFAULT_H) & ED_EDIT_CHANGED) {
            ed_atmos_set_tod(st, tod);
            acts |= ED_ATMOS_ACT_SUN_CHANGED | ED_ATMOS_ACT_CHANGED;
        }

        float az = st->sun_az_deg;
        float el = st->sun_el_deg;
        if (ed_ui_slider_f32("Azimuth", &az, 0.0f, 360.0f, "%.1f°", 21.8f) & ED_EDIT_CHANGED) {
            ed_atmos_set_sun_angles(st, az, st->sun_el_deg);
            acts |= ED_ATMOS_ACT_SUN_CHANGED | ED_ATMOS_ACT_CHANGED;
        }
        if (ed_ui_slider_f32("Elevation", &el, ED_ATMOS_EL_MIN_DEG, ED_ATMOS_EL_MAX_DEG, "%+.1f°", 14.5f) & ED_EDIT_CHANGED) {
            ed_atmos_set_sun_angles(st, st->sun_az_deg, el);
            acts |= ED_ATMOS_ACT_SUN_CHANGED | ED_ATMOS_ACT_CHANGED;
        }

        static const float w2[2] = { 1.0f, 1.2f };
        ed_ui_row_begin(2, w2);
        if (ed_ui_toggle("Animate Cycle", &st->animate_cycle)) {
            if (st->animate_cycle) st->override_sun = true;
            acts |= ED_ATMOS_ACT_SUN_CHANGED | ED_ATMOS_ACT_CHANGED;
        }
        if (ed_ui_slider_f32("h/s", &st->cycle_speed_hps, 0.05f, 6.0f, "%.2f", ED_ATMOS_CYCLE_DEFAULT_HPS) & ED_EDIT_CHANGED) {
            st->dirty = true;
        }
        ed_ui_row_end();
    }

    /* Section 2: 6 Cinematic Mood Presets + 2-Mood Blend Scrubber */
    if (ed_ui_section("Mood Presets & Blend", true)) {
        static const float w2[2] = { 1.0f, 1.0f };
        for (uint32_t row = 0u; row < 3u; ++row) {
            ed_ui_row_begin(2, w2);
            for (uint32_t col = 0u; col < 2u; ++col) {
                uint32_t idx = row * 2u + col;
                bool sel = st->override_mood && !st->blend_enabled && (st->active_preset == idx);
                if (ed_ui_chip(st->preset_names[idx], sel)) {
                    ed_atmos_select_preset(st, idx);
                    acts |= ED_ATMOS_ACT_PRESET_CHANGED | ED_ATMOS_ACT_CHANGED;
                }
            }
            ed_ui_row_end();
        }

        /* Compact 6-swatch palette strip */
        {
            EdRect sr = ed_ui_next_rect(6.0f);
            float sw = sr.w / (float)ED_ATMOS_PRESET_COUNT;
            for (uint32_t i = 0u; i < ED_ATMOS_PRESET_COUNT; ++i) {
                EdRect cell = { sr.x + sw * (float)i + 1.0f, sr.y, atm_maxf(2.0f, sw - 2.0f), sr.h };
                bool sel = st->override_mood && (st->active_preset == i);
                ed_ui_draw_rect(cell, 2.0f, kPresetSwatches[i],
                                sel ? 0xFFFFFFFFu : 0u, sel ? 1.0f : 0.0f);
            }
        }
        ed_ui_spacing(4.0f);

        /* 2-Mood Blend Scrubber */
        const char *names[ED_ATMOS_PRESET_COUNT];
        for (uint32_t i = 0u; i < ED_ATMOS_PRESET_COUNT; ++i) names[i] = st->preset_names[i];
        int ia = (int)st->blend_a;
        int ib = (int)st->blend_b;
        bool blend_on = st->blend_enabled;
        if (ed_ui_toggle("2-Mood Blend", &blend_on)) {
            st->blend_enabled = blend_on;
            if (blend_on) st->override_mood = true;
            st->dirty = true;
            acts |= ED_ATMOS_ACT_PRESET_CHANGED | ED_ATMOS_ACT_CHANGED;
        }
        if (ed_ui_dropdown("Mood A", &ia, names, (int)ED_ATMOS_PRESET_COUNT)) {
            ed_atmos_set_blend(st, (uint32_t)ia, st->blend_b, st->blend_t);
            acts |= ED_ATMOS_ACT_PRESET_CHANGED | ED_ATMOS_ACT_CHANGED;
        }
        if (ed_ui_dropdown("Mood B", &ib, names, (int)ED_ATMOS_PRESET_COUNT)) {
            ed_atmos_set_blend(st, st->blend_a, (uint32_t)ib, st->blend_t);
            acts |= ED_ATMOS_ACT_PRESET_CHANGED | ED_ATMOS_ACT_CHANGED;
        }

        float bt = st->blend_t;
        if (ed_ui_slider_f32("Blend A→B", &bt, 0.0f, 1.0f, "%.2f", 0.0f) & ED_EDIT_CHANGED) {
            ed_atmos_set_blend(st, st->blend_a, st->blend_b, bt);
            acts |= ED_ATMOS_ACT_PRESET_CHANGED | ED_ATMOS_ACT_CHANGED;
        }

        if (ed_ui_button("Bake Into Active Preset", ED_BTN_GHOST)) {
            ed_atmos_bake_to_active_preset(st);
            acts |= ED_ATMOS_ACT_PRESET_CHANGED | ED_ATMOS_ACT_CHANGED;
            ed_ui_toast(ED_TOAST_OK, "%s", st->status);
        }
    }

    /* Section 3: 3-Way Color Grading (Lift / Gamma / Gain) */
    if (ed_ui_section("3-Way Color Grading", true)) {
        EdAtmosGrade *g = &st->grade;
        bool gc = false;

        EdRect discs = ed_ui_next_rect(86.0f);
        float dw = discs.w / 3.0f;
        gc |= atm_draw_color_disc(st, (EdRect){ discs.x, discs.y, dw, discs.h },
                                  "Lift", ED_ATMOS_WHEEL_LIFT, ED_ATMOS_DRAG_LIFT,
                                  g->lift, 0.0f, 0.40f);
        gc |= atm_draw_color_disc(st, (EdRect){ discs.x + dw, discs.y, dw, discs.h },
                                  "Gamma", ED_ATMOS_WHEEL_GAMMA, ED_ATMOS_DRAG_GAMMA,
                                  g->gamma, 1.0f, 0.55f);
        gc |= atm_draw_color_disc(st, (EdRect){ discs.x + dw * 2.0f, discs.y, dw, discs.h },
                                  "Gain", ED_ATMOS_WHEEL_GAIN, ED_ATMOS_DRAG_GAIN,
                                  g->gain, 1.0f, 0.65f);
        ed_ui_spacing(2.0f);

        /* Active wheel R / G / B / Master sliders */
        float *wv = g->lift;
        float wmin = -0.5f, wmax = 0.5f, wdef = 0.0f;
        const char *wtag = "Lift";
        if (st->active_wheel == ED_ATMOS_WHEEL_GAMMA) {
            wv = g->gamma; wmin = 0.5f; wmax = 2.0f; wdef = 1.0f; wtag = "Gamma";
        } else if (st->active_wheel == ED_ATMOS_WHEEL_GAIN) {
            wv = g->gain;  wmin = 0.0f; wmax = 2.0f; wdef = 1.0f; wtag = "Gain";
        }
        ed_ui_push_id_str(wtag);
        if (ed_ui_slider_f32("R",      &wv[0], wmin, wmax, "%.2f", wdef) & ED_EDIT_CHANGED) gc = true;
        if (ed_ui_slider_f32("G",      &wv[1], wmin, wmax, "%.2f", wdef) & ED_EDIT_CHANGED) gc = true;
        if (ed_ui_slider_f32("B",      &wv[2], wmin, wmax, "%.2f", wdef) & ED_EDIT_CHANGED) gc = true;
        if (ed_ui_slider_f32("Master", &wv[3], wmin, wmax, "%.2f", wdef) & ED_EDIT_CHANGED) gc = true;
        ed_ui_pop_id();

        ed_ui_separator();
        if (ed_ui_slider_f32("Temperature", &g->temperature, -1.0f, 1.0f, "%+.2f", 0.0f) & ED_EDIT_CHANGED) gc = true;
        if (ed_ui_slider_f32("Tint",        &g->tint,        -1.0f, 1.0f, "%+.2f", 0.0f) & ED_EDIT_CHANGED) gc = true;
        if (ed_ui_slider_f32("Saturation",  &g->saturation,   0.0f, 2.0f, "%.2f",  1.0f) & ED_EDIT_CHANGED) gc = true;
        if (ed_ui_slider_f32("Contrast",    &g->contrast,     0.5f, 1.8f, "%.2f",  1.0f) & ED_EDIT_CHANGED) gc = true;
        if (ed_ui_slider_f32("Exposure EV", &g->exposure_ev, -3.0f, 3.0f, "%+.2f", 0.0f) & ED_EDIT_CHANGED) gc = true;

        if (gc) {
            st->dirty = true;
            acts |= ED_ATMOS_ACT_GRADE_CHANGED | ED_ATMOS_ACT_CHANGED;
        }
    }

    /* Section 4: Atmosphere & Post-Process Trims */
    if (ed_ui_section("Atmosphere & Post", true)) {
        EdAtmosGrade *g = &st->grade;
        bool ac = false;
        if (ed_ui_slider_f32("Sun Intensity", &g->sun_intensity_scale, 0.0f, 3.0f, "%.2fx", 1.0f) & ED_EDIT_CHANGED) ac = true;
        if (ed_ui_slider_f32("Fog Density",   &g->fog_density_scale,   0.0f, 4.0f, "%.2fx", 1.0f) & ED_EDIT_CHANGED) ac = true;
        if (ed_ui_slider_f32("Fog Height",    &g->fog_height_scale,    0.0f, 4.0f, "%.2fx", 1.0f) & ED_EDIT_CHANGED) ac = true;
        if (ed_ui_slider_f32("Volumetric",    &g->volumetric_scale,    0.0f, 3.0f, "%.2fx", 1.0f) & ED_EDIT_CHANGED) ac = true;
        if (ed_ui_slider_f32("Bloom",         &g->bloom_scale,         0.0f, 3.0f, "%.2fx", 1.0f) & ED_EDIT_CHANGED) ac = true;
        if (ed_ui_slider_f32("Vignette",      &g->vignette_scale,      0.0f, 3.0f, "%.2fx", 1.0f) & ED_EDIT_CHANGED) ac = true;

        if (ed_ui_button("Reset Grade & Trims", ED_BTN_GHOST)) {
            ed_atmos_reset_grade(st);
            ac = true;
        }
        if (ac) {
            st->dirty = true;
            acts |= ED_ATMOS_ACT_GRADE_CHANGED | ED_ATMOS_ACT_CHANGED;
        }
    }

    /* Compact status line */
    ed_ui_spacing(2.0f);
    ed_ui_label(st->status, ED_FONT_MONO, ED_COL_TEXT_MUTED);

    ed_ui_pop_id();
    ed_ui_panel_end();
    return acts;
}