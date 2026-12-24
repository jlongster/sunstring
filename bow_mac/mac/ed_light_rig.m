/*
 * bow — In-Engine Dynamic Light & 3-Point Studio-Rig Designer (`ed_light_rig.m`)
 */

#import <Foundation/Foundation.h>

#include "ed_light_rig.h"

#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

/* -------------------------------------------------------------------------- */
/* 1. Math, Color & Hash Helpers                                              */
/* -------------------------------------------------------------------------- */

static const float kLrTau     = 6.28318530717958647692f;
static const float kLrDeg2Rad = 0.01745329251994329577f;
static const float kLrRad2Deg = 57.2957795130823208768f;

/* Warm SUNSTRING dark-obsidian UI accents (sRGB 0xAARRGGBB, zero neon-blue). */
static const uint32_t kLrColGoldDim   = 0x55F0B24Cu;
static const uint32_t kLrColAmber     = 0xFFE07A2Bu;
static const uint32_t kLrColSelBg     = 0x33F0B24Cu;
static const uint32_t kLrColSelBorder = 0xCCF0B24Cu;
static const uint32_t kLrColOffBulb   = 0x886E6259u;

static inline float lr_clampf(float v, float lo, float hi) {
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

static inline float lr_fin(float v, float fallback) {
    return isfinite(v) ? v : fallback;
}

static inline float lr_wrap_deg(float deg) {
    if (!isfinite(deg)) return 0.0f;
    float r = fmodf(deg, 360.0f);
    if (r < 0.0f) r += 360.0f;
    if (r >= 360.0f) r = 0.0f;
    return r;
}

static inline float lr_fracf(float x) {
    return x - floorf(x);
}

static inline uint32_t lr_hash_u32(uint32_t x) {
    x ^= x >> 16u;
    x *= 0x7FEB352Du;
    x ^= x >> 15u;
    x *= 0x846CA68Bu;
    x ^= x >> 16u;
    return x;
}

static inline float lr_hash01(uint32_t x) {
    return (float)(lr_hash_u32(x) & 0x00FFFFFFu) * (1.0f / 16777216.0f);
}

static inline uint32_t lr_pack_argb(float r, float g, float b, float a) {
    uint32_t ir = (uint32_t)lroundf(lr_clampf(lr_fin(r, 0.0f), 0.0f, 1.0f) * 255.0f);
    uint32_t ig = (uint32_t)lroundf(lr_clampf(lr_fin(g, 0.0f), 0.0f, 1.0f) * 255.0f);
    uint32_t ib = (uint32_t)lroundf(lr_clampf(lr_fin(b, 0.0f), 0.0f, 1.0f) * 255.0f);
    uint32_t ia = (uint32_t)lroundf(lr_clampf(lr_fin(a, 1.0f), 0.0f, 1.0f) * 255.0f);
    return (ia << 24u) | (ir << 16u) | (ig << 8u) | ib;
}

static inline uint32_t lr_with_alpha(uint32_t argb, float a) {
    uint32_t ia = (uint32_t)lroundf(lr_clampf(a, 0.0f, 1.0f) * 255.0f);
    return (argb & 0x00FFFFFFu) | (ia << 24u);
}

static inline void lr_az_el_to_dir(float az_deg, float el_deg, float out_dir[4]) {
    float az = az_deg * kLrDeg2Rad;
    float el = el_deg * kLrDeg2Rad;
    float ce = cosf(el);
    out_dir[0] = sinf(az) * ce;
    out_dir[1] = sinf(el);
    out_dir[2] = -cosf(az) * ce;
    out_dir[3] = 0.0f;
}

static void lr_set_status(EdLightRig *rig, bool is_err, const char *msg) {
    if (!rig) return;
    rig->status_is_err = is_err;
    snprintf(rig->status, sizeof(rig->status), "%s", msg ? msg : "");
}

static void lr_sanitize_scene_light(EdSceneLight *lt, uint32_t fallback_seed) {
    if (!lt) return;
    lt->name[ED_LIGHT_NAME_CAP - 1u] = '\0';
    for (int i = 0; i < 3; ++i) {
        lt->pos[i]   = lr_clampf(lr_fin(lt->pos[i], 0.0f), -4096.0f, 4096.0f);
        lt->color[i] = lr_clampf(lr_fin(lt->color[i], 1.0f), 0.0f, 1.0f);
    }
    lt->kelvin      = lr_clampf(lr_fin(lt->kelvin, ED_LIGHT_KELVIN_DEFAULT),
                                ED_LIGHT_KELVIN_MIN, ED_LIGHT_KELVIN_MAX);
    lt->intensity   = lr_clampf(lr_fin(lt->intensity, 12.0f),
                                ED_LIGHT_INTENSITY_MIN, ED_LIGHT_INTENSITY_MAX);
    lt->radius_m    = lr_clampf(lr_fin(lt->radius_m, 10.0f),
                                ED_LIGHT_RADIUS_MIN_M, ED_LIGHT_RADIUS_MAX_M);
    lt->flicker_amp = lr_clampf(lr_fin(lt->flicker_amp, 0.0f),
                                0.0f, ED_LIGHT_FLICKER_AMP_MAX);
    lt->flicker_hz  = lr_clampf(lr_fin(lt->flicker_hz, 4.0f),
                                ED_LIGHT_FLICKER_HZ_MIN, ED_LIGHT_FLICKER_HZ_MAX);
    if ((uint32_t)lt->pulse_mode >= (uint32_t)ED_LIGHT_PULSE_COUNT) {
        lt->pulse_mode = ED_LIGHT_PULSE_STEADY;
    }
    if (lt->seed == 0u) lt->seed = fallback_seed ? fallback_seed : 1u;
}

static void lr_sanitize_studio_light(EdStudioLight *sl) {
    if (!sl) return;
    sl->azimuth_deg   = lr_wrap_deg(sl->azimuth_deg);
    sl->elevation_deg = lr_clampf(lr_fin(sl->elevation_deg, 30.0f),
                                  ED_STUDIO_EL_MIN_DEG, ED_STUDIO_EL_MAX_DEG);
    sl->kelvin        = lr_clampf(lr_fin(sl->kelvin, 4500.0f),
                                  ED_LIGHT_KELVIN_MIN, ED_LIGHT_KELVIN_MAX);
    sl->intensity     = lr_clampf(lr_fin(sl->intensity, 1.0f),
                                  0.0f, ED_STUDIO_INTENSITY_MAX);
    for (int i = 0; i < 3; ++i) {
        sl->color[i] = lr_clampf(lr_fin(sl->color[i], 1.0f), 0.0f, 1.0f);
    }
}

/* -------------------------------------------------------------------------- */
/* 2. Blackbody (Tanner-Helland), sRGB & Pulse Evaluation                     */
/* -------------------------------------------------------------------------- */

void ed_light_kelvin_to_rgb(float kelvin, float out_rgb[3]) {
    if (!out_rgb) return;
    float k = lr_clampf(lr_fin(kelvin, 5400.0f),
                        ED_LIGHT_KELVIN_MIN, ED_LIGHT_KELVIN_MAX);
    double t = (double)k * 0.01;
    double r = 255.0;
    double g = 0.0;
    double b = 0.0;

    if (t <= 66.0) {
        r = 255.0;
        g = 99.4708025861 * log(t) - 161.1195681661;
        if (t <= 19.0) {
            b = 0.0;
        } else {
            b = 138.5177312231 * log(t - 10.0) - 305.0447927307;
        }
    } else {
        double tm = t - 60.0;
        r = 329.698727446 * pow(tm, -0.1332047592);
        g = 288.1221695283 * pow(tm, -0.0755148492);
        b = 255.0;
    }

    out_rgb[0] = lr_clampf((float)(r / 255.0), 0.0f, 1.0f);
    out_rgb[1] = lr_clampf((float)(g / 255.0), 0.0f, 1.0f);
    out_rgb[2] = lr_clampf((float)(b / 255.0), 0.0f, 1.0f);
}

float ed_light_srgb_to_linear(float c) {
    float x = lr_clampf(lr_fin(c, 0.0f), 0.0f, 1.0f);
    if (x <= 0.04045f) return x * (1.0f / 12.92f);
    return powf((x + 0.055f) * (1.0f / 1.055f), 2.4f);
}

float ed_light_pulse_factor(const EdSceneLight *lt, uint32_t slot_idx, float time_s) {
    if (!lt) return 1.0f;
    float amp = lr_clampf(lr_fin(lt->flicker_amp, 0.0f), 0.0f, ED_LIGHT_FLICKER_AMP_MAX);
    if (amp <= 1e-5f || lt->pulse_mode == ED_LIGHT_PULSE_STEADY) return 1.0f;

    float hz   = lr_clampf(lr_fin(lt->flicker_hz, 1.0f),
                           ED_LIGHT_FLICKER_HZ_MIN, ED_LIGHT_FLICKER_HZ_MAX);
    float t    = lr_fin(time_s, 0.0f);
    uint32_t s = lt->seed ? lt->seed : (slot_idx * 2654435761u + 0x9E3779B9u);
    float ph   = lr_hash01(s ^ (slot_idx * 0x27D4EB2Du));

    switch (lt->pulse_mode) {
        case ED_LIGHT_PULSE_STEADY:
            return 1.0f;

        case ED_LIGHT_PULSE_TORCH: {
            /* Four incommensurate harmonics for organic flame sway. */
            float u = (t * hz + ph * 11.0f) * kLrTau;
            float w = 0.48f * sinf(u * 0.53f + ph * 6.1f)
                    + 0.27f * sinf(u * 1.19f + 1.7f)
                    + 0.16f * sinf(u * 2.37f + 3.9f)
                    + 0.09f * sinf(u * 4.13f + 0.4f);
            return fmaxf(0.05f, 1.0f + amp * w);
        }

        case ED_LIGHT_PULSE_HEARTBEAT: {
            /* Crisp double-peak lub-dub envelope. */
            float p  = lr_fracf(t * hz + ph);
            float d0 = (p - 0.14f) / 0.048f;
            float d1 = (p - 0.31f) / 0.062f;
            float beat = expf(-d0 * d0) + 0.62f * expf(-d1 * d1);
            /* Centered slightly below 1.0 at rest, surging cleanly on systole. */
            float mod = 1.0f + amp * (beat * 1.15f - 0.32f);
            return fmaxf(0.05f, mod);
        }

        case ED_LIGHT_PULSE_RIFT_ARC: {
            /* Smoothly stepped erratic crackle plus sparse high-energy arcs. */
            float u    = t * hz * 2.0f + ph * 37.0f;
            float uf   = floorf(u);
            float frac = u - uf;
            int32_t ci = (int32_t)fmodf(uf, 1048576.0f);
            uint32_t k0 = (uint32_t)ci ^ s;
            uint32_t k1 = (uint32_t)(ci + 1) ^ s;
            float n0 = lr_hash01(k0);
            float n1 = lr_hash01(k1);
            float sm = frac * frac * (3.0f - 2.0f * frac);
            float base = (n0 + (n1 - n0) * sm) * 2.0f - 1.0f;
            float spike = (n0 > 0.84f) ? (1.0f - frac) * 1.35f : 0.0f;
            float drop  = (n0 < 0.10f) ? -0.65f : 0.0f;
            return fmaxf(0.0f, 1.0f + amp * (base * 0.65f + spike + drop));
        }

        case ED_LIGHT_PULSE_COUNT:
        default:
            return 1.0f;
    }
}

/* -------------------------------------------------------------------------- */
/* 3. Labels & Presets (SUNSTRING palette — ZERO neon-blue)                   */
/* -------------------------------------------------------------------------- */

static const char *const kPulseNames[ED_LIGHT_PULSE_COUNT] = {
    "Steady",
    "Torch Flicker",
    "Heartbeat",
    "Rift Arc"
};

static const char *const kPresetNames[ED_LIGHT_PRESET_COUNT] = {
    "Warm Brazier",
    "Amber Lantern",
    "Golden Shrine",
    "Molten Rift",
    "Eclipse Ember",
    "Dawn Sunbeam"
};

static const char *const kStudioSlotNames[ED_STUDIO_SLOT_COUNT] = {
    "Key",
    "Fill",
    "Rim"
};

static const char *const kStudioSlotShort[ED_STUDIO_SLOT_COUNT] = {
    "K",
    "F",
    "R"
};

static const char *const kStudioPresetNames[ED_STUDIO_PRESET_COUNT] = {
    "Hero Golden",
    "Neutral",
    "Dramatic Rim",
    "Eclipse"
};

typedef struct LrPresetDef {
    const char      *name;
    float            kelvin;
    bool             use_blackbody;
    float            custom_rgb[3]; /* sRGB [0,1] when !use_blackbody */
    float            intensity;
    float            radius_m;
    float            flicker_amp;
    float            flicker_hz;
    EdLightPulseMode pulse_mode;
    bool             cast_halo;
} LrPresetDef;

static const LrPresetDef kPresets[ED_LIGHT_PRESET_COUNT] = {
    /* 0: Warm Brazier (2200K) */
    { "Warm Brazier",  2200.0f, true,  { 0.0f, 0.0f, 0.0f }, 18.0f, 11.0f, 0.24f, 4.50f, ED_LIGHT_PULSE_TORCH,     true },
    /* 1: Amber Lantern (2700K) */
    { "Amber Lantern", 2700.0f, true,  { 0.0f, 0.0f, 0.0f },  9.5f,  7.5f, 0.12f, 3.00f, ED_LIGHT_PULSE_TORCH,     true },
    /* 2: Golden Shrine (4200K) */
    { "Golden Shrine", 4200.0f, true,  { 0.0f, 0.0f, 0.0f }, 28.0f, 16.0f, 0.10f, 0.80f, ED_LIGHT_PULSE_HEARTBEAT, true },
    /* 3: Molten Rift (crimson-amber) */
    { "Molten Rift",   1950.0f, false, { 1.00f, 0.29f, 0.05f }, 36.0f, 18.0f, 0.42f, 8.50f, ED_LIGHT_PULSE_RIFT_ARC,  true },
    /* 4: Eclipse Ember (deep blood-red) */
    { "Eclipse Ember", 1800.0f, false, { 0.84f, 0.07f, 0.08f }, 22.0f, 13.0f, 0.30f, 1.15f, ED_LIGHT_PULSE_HEARTBEAT, true },
    /* 5: Dawn Sunbeam (5400K) */
    { "Dawn Sunbeam",  5400.0f, true,  { 0.0f, 0.0f, 0.0f }, 42.0f, 24.0f, 0.00f, 1.00f, ED_LIGHT_PULSE_STEADY,    true }
};

typedef struct LrStudioLampDef {
    float az, el, kelvin, intensity;
    bool  use_blackbody;
    float custom_rgb[3];
} LrStudioLampDef;

static const LrStudioLampDef kStudioPresets[ED_STUDIO_PRESET_COUNT][ED_STUDIO_SLOT_COUNT] = {
    /* Hero Golden */
    {
        {  38.0f, 34.0f, 3800.0f, 2.60f, true,  { 0, 0, 0 } },
        { 305.0f, 16.0f, 5800.0f, 0.75f, true,  { 0, 0, 0 } },
        { 162.0f, 28.0f, 2600.0f, 2.10f, true,  { 0, 0, 0 } }
    },
    /* Neutral (warm-balanced <= 6200K, zero neon-blue) */
    {
        {  42.0f, 38.0f, 5600.0f, 2.00f, true,  { 0, 0, 0 } },
        { 310.0f, 20.0f, 6200.0f, 0.95f, true,  { 0, 0, 0 } },
        { 170.0f, 32.0f, 5400.0f, 1.25f, true,  { 0, 0, 0 } }
    },
    /* Dramatic Rim */
    {
        {  68.0f, 24.0f, 3200.0f, 1.85f, true,  { 0, 0, 0 } },
        { 285.0f,  8.0f, 4600.0f, 0.25f, true,  { 0, 0, 0 } },
        { 152.0f, 22.0f, 4400.0f, 3.40f, true,  { 0, 0, 0 } }
    },
    /* Eclipse */
    {
        {  52.0f, 20.0f, 2000.0f, 1.60f, false, { 1.00f, 0.30f, 0.08f } },
        { 295.0f, 10.0f, 1800.0f, 0.38f, false, { 0.76f, 0.08f, 0.10f } },
        { 175.0f, 18.0f, 2400.0f, 3.20f, false, { 1.00f, 0.48f, 0.12f } }
    }
};

const char *ed_light_pulse_name(EdLightPulseMode mode) {
    uint32_t i = (uint32_t)mode;
    return i < (uint32_t)ED_LIGHT_PULSE_COUNT ? kPulseNames[i] : kPulseNames[0];
}

const char *ed_light_preset_name(EdLightPresetId preset) {
    uint32_t i = (uint32_t)preset;
    return i < (uint32_t)ED_LIGHT_PRESET_COUNT ? kPresetNames[i] : kPresetNames[0];
}

const char *ed_studio_slot_name(EdStudioSlot slot) {
    uint32_t i = (uint32_t)slot;
    return i < (uint32_t)ED_STUDIO_SLOT_COUNT ? kStudioSlotNames[i] : kStudioSlotNames[0];
}

const char *ed_studio_preset_name(EdStudioPresetId preset) {
    uint32_t i = (uint32_t)preset;
    return i < (uint32_t)ED_STUDIO_PRESET_COUNT ? kStudioPresetNames[i] : kStudioPresetNames[0];
}

static void lr_preset_rgb(EdLightPresetId preset, float out_rgb[3]) {
    uint32_t i = (uint32_t)preset;
    if (i >= (uint32_t)ED_LIGHT_PRESET_COUNT) i = 0u;
    const LrPresetDef *d = &kPresets[i];
    if (d->use_blackbody) {
        ed_light_kelvin_to_rgb(d->kelvin, out_rgb);
    } else {
        out_rgb[0] = d->custom_rgb[0];
        out_rgb[1] = d->custom_rgb[1];
        out_rgb[2] = d->custom_rgb[2];
    }
}

/* -------------------------------------------------------------------------- */
/* 4. Lifecycle, CRUD, Presets & Studio Rig                                   */
/* -------------------------------------------------------------------------- */

void ed_light_rig_init(EdLightRig *rig, const char *path_or_null, bool load_now) {
    if (!rig) return;
    memset(rig, 0, sizeof(*rig));
    rig->selected         = -1;
    rig->next_seed        = 0x51A7C0DEu;
    rig->master_intensity = 1.0f;
    rig->enabled          = true;
    rig->show_gizmos      = true;
    rig->show_all_radii   = false;
    rig->dirty            = false;
    rig->active_tab       = ED_LIGHT_TAB_SCENE;
    rig->studio_drag_slot = -1;
    rig->studio_sel_slot  = 0;

    rig->studio.enabled   = true;
    rig->studio.orbit_deg = 0.0f;
    rig->studio.radius_m  = ED_STUDIO_RADIUS_DEFAULT_M;
    ed_light_rig_apply_studio_preset(rig, ED_STUDIO_PRESET_HERO_GOLDEN);
    rig->dirty = false;

    if (path_or_null && path_or_null[0] != '\0') {
        snprintf(rig->file_path, sizeof(rig->file_path), "%s", path_or_null);
    } else {
        (void)ed_light_rig_default_path(rig->file_path, sizeof(rig->file_path));
    }

    if (load_now) {
        (void)ed_light_rig_load(rig, NULL);
    }
}

void ed_light_rig_clear(EdLightRig *rig) {
    if (!rig) return;
    memset(rig->lights, 0, sizeof(rig->lights));
    rig->count    = 0u;
    rig->selected = -1;
    rig->dirty    = true;
    lr_set_status(rig, false, "Cleared all scene lights");
}

void ed_light_apply_preset(EdSceneLight *lt, EdLightPresetId preset) {
    if (!lt) return;
    uint32_t i = (uint32_t)preset;
    if (i >= (uint32_t)ED_LIGHT_PRESET_COUNT) i = 0u;
    const LrPresetDef *d = &kPresets[i];

    lt->kelvin      = d->kelvin;
    lr_preset_rgb((EdLightPresetId)i, lt->color);
    lt->intensity   = d->intensity;
    lt->radius_m    = d->radius_m;
    lt->flicker_amp = d->flicker_amp;
    lt->flicker_hz  = d->flicker_hz;
    lt->pulse_mode  = d->pulse_mode;
    lt->cast_halo   = d->cast_halo;
    lt->enabled     = true;
    if (lt->name[0] == '\0') {
        snprintf(lt->name, sizeof(lt->name), "%s", d->name);
    }
}

int32_t ed_light_rig_add(EdLightRig *rig, EdLightPresetId preset,
                         const float pos_ws[3], const char *name_or_null) {
    if (!rig || rig->count >= ED_LIGHT_RIG_MAX_LIGHTS) return -1;
    uint32_t idx = rig->count;
    EdSceneLight *lt = &rig->lights[idx];
    memset(lt, 0, sizeof(*lt));

    if (pos_ws) {
        lt->pos[0] = pos_ws[0];
        lt->pos[1] = pos_ws[1];
        lt->pos[2] = pos_ws[2];
    } else {
        lt->pos[0] = 0.0f;
        lt->pos[1] = 2.0f;
        lt->pos[2] = 0.0f;
    }

    rig->next_seed = lr_hash_u32(rig->next_seed + 0x9E3779B9u);
    lt->seed = rig->next_seed ? rig->next_seed : (idx + 1u);

    ed_light_apply_preset(lt, preset);
    if (name_or_null && name_or_null[0] != '\0') {
        snprintf(lt->name, sizeof(lt->name), "%s", name_or_null);
    } else {
        snprintf(lt->name, sizeof(lt->name), "%s %u",
                 ed_light_preset_name(preset), idx + 1u);
    }
    lr_sanitize_scene_light(lt, lt->seed);

    rig->count    = idx + 1u;
    rig->selected = (int32_t)idx;
    rig->dirty    = true;
    return (int32_t)idx;
}

int32_t ed_light_rig_duplicate(EdLightRig *rig, int32_t idx) {
    if (!rig || idx < 0 || (uint32_t)idx >= rig->count) return -1;
    if (rig->count >= ED_LIGHT_RIG_MAX_LIGHTS) return -1;

    uint32_t dst = rig->count;
    rig->lights[dst] = rig->lights[idx];
    EdSceneLight *lt = &rig->lights[dst];
    lt->pos[0] += 1.5f;
    rig->next_seed = lr_hash_u32(rig->next_seed + 0x9E3779B9u);
    lt->seed = rig->next_seed ? rig->next_seed : (dst + 1u);

    char base[ED_LIGHT_NAME_CAP];
    snprintf(base, sizeof(base), "%s", lt->name);
    snprintf(lt->name, sizeof(lt->name), "%.30s Copy", base);
    lr_sanitize_scene_light(lt, lt->seed);

    rig->count    = dst + 1u;
    rig->selected = (int32_t)dst;
    rig->dirty    = true;
    return (int32_t)dst;
}

bool ed_light_rig_remove(EdLightRig *rig, int32_t idx) {
    if (!rig || idx < 0 || (uint32_t)idx >= rig->count) return false;
    uint32_t u = (uint32_t)idx;
    if (u + 1u < rig->count) {
        memmove(&rig->lights[u], &rig->lights[u + 1u],
                (size_t)(rig->count - u - 1u) * sizeof(EdSceneLight));
    }
    rig->count -= 1u;
    memset(&rig->lights[rig->count], 0, sizeof(EdSceneLight));
    if (rig->count == 0u) {
        rig->selected = -1;
    } else if (rig->selected >= (int32_t)rig->count) {
        rig->selected = (int32_t)rig->count - 1;
    } else if (rig->selected > idx) {
        rig->selected -= 1;
    }
    rig->dirty = true;
    return true;
}

void ed_light_rig_seed_valley_braziers(EdLightRig *rig) {
    if (!rig) return;
    typedef struct SeedItem {
        const char     *name;
        EdLightPresetId preset;
        float           pos[3];
        float           intensity;
        float           radius_m;
    } SeedItem;

    static const SeedItem kValley[8] = {
        { "Knoll Brazier W",    ED_LIGHT_PRESET_WARM_BRAZIER,  {  -5.5f,  2.4f,  -4.0f }, 20.0f, 12.0f },
        { "Knoll Brazier E",    ED_LIGHT_PRESET_WARM_BRAZIER,  {   5.5f,  2.4f,  -4.0f }, 20.0f, 12.0f },
        { "Causeway Lantern W", ED_LIGHT_PRESET_AMBER_LANTERN, {  -7.5f,  2.1f, -18.0f }, 12.0f,  9.5f },
        { "Causeway Lantern E", ED_LIGHT_PRESET_AMBER_LANTERN, {   7.5f,  2.1f, -18.0f }, 12.0f,  9.5f },
        { "Shrine Beacon",      ED_LIGHT_PRESET_GOLDEN_SHRINE, {   0.0f,  4.8f, -34.0f }, 34.0f, 19.0f },
        { "Rift Fissure W",     ED_LIGHT_PRESET_MOLTEN_RIFT,   { -22.0f,  2.8f, -42.0f }, 38.0f, 20.0f },
        { "Eclipse Altar E",    ED_LIGHT_PRESET_ECLIPSE_EMBER, {  22.0f,  3.0f, -40.0f }, 26.0f, 15.0f },
        { "Ridge Dawn Shaft",   ED_LIGHT_PRESET_DAWN_SUNBEAM,  {   0.0f, 11.5f, -56.0f }, 48.0f, 28.0f }
    };

    memset(rig->lights, 0, sizeof(rig->lights));
    rig->count     = 0u;
    rig->selected  = -1;
    rig->next_seed = 0x51A7C0DEu;
    for (uint32_t i = 0u; i < 8u; ++i) {
        int32_t idx = ed_light_rig_add(rig, kValley[i].preset, kValley[i].pos, kValley[i].name);
        if (idx >= 0) {
            rig->lights[idx].intensity = kValley[i].intensity;
            rig->lights[idx].radius_m  = kValley[i].radius_m;
        }
    }
    rig->selected = 0;
    rig->enabled  = true;
    rig->dirty    = true;
    lr_set_status(rig, false, "Seeded 8 SUNSTRING valley braziers");
}

void ed_light_rig_apply_studio_preset(EdLightRig *rig, EdStudioPresetId preset) {
    if (!rig) return;
    uint32_t p = (uint32_t)preset;
    if (p >= (uint32_t)ED_STUDIO_PRESET_COUNT) p = 0u;
    rig->studio.active_preset = (EdStudioPresetId)p;
    for (uint32_t i = 0u; i < (uint32_t)ED_STUDIO_SLOT_COUNT; ++i) {
        const LrStudioLampDef *d = &kStudioPresets[p][i];
        EdStudioLight *sl = &rig->studio.lamps[i];
        sl->azimuth_deg   = d->az;
        sl->elevation_deg = d->el;
        sl->kelvin        = d->kelvin;
        sl->intensity     = d->intensity;
        sl->enabled       = true;
        if (d->use_blackbody) {
            ed_light_kelvin_to_rgb(d->kelvin, sl->color);
        } else {
            sl->color[0] = d->custom_rgb[0];
            sl->color[1] = d->custom_rgb[1];
            sl->color[2] = d->custom_rgb[2];
        }
    }
    rig->dirty = true;
}

/* -------------------------------------------------------------------------- */
/* 5. Evaluation                                                              */
/* -------------------------------------------------------------------------- */

uint32_t ed_light_rig_eval(const EdLightRig *rig, float time_s,
                           VfxProxyLight *out_lights, uint32_t max_lights) {
    if (!rig || !out_lights || max_lights == 0u || !rig->enabled) return 0u;
    float master = lr_clampf(lr_fin(rig->master_intensity, 1.0f), 0.0f, 4.0f);
    if (master <= 0.0f) return 0u;

    uint32_t n = rig->count > ED_LIGHT_RIG_MAX_LIGHTS ? ED_LIGHT_RIG_MAX_LIGHTS : rig->count;
    uint32_t written = 0u;
    for (uint32_t i = 0u; i < n && written < max_lights; ++i) {
        const EdSceneLight *lt = &rig->lights[i];
        if (!lt->enabled) continue;

        float rad = lr_clampf(lr_fin(lt->radius_m, 1.0f),
                              ED_LIGHT_RADIUS_MIN_M, ED_LIGHT_RADIUS_MAX_M);
        float inten = lr_clampf(lr_fin(lt->intensity, 0.0f),
                                ED_LIGHT_INTENSITY_MIN, ED_LIGHT_INTENSITY_MAX);
        float mod   = ed_light_pulse_factor(lt, i, time_s);
        float scale = inten * master * mod;
        if (scale <= 1e-5f) continue;

        float lr = ed_light_srgb_to_linear(lt->color[0]) * scale;
        float lg = ed_light_srgb_to_linear(lt->color[1]) * scale;
        float lb = ed_light_srgb_to_linear(lt->color[2]) * scale;

        VfxProxyLight *dst = &out_lights[written++];
        dst->px         = lr_fin(lt->pos[0], 0.0f);
        dst->py         = lr_fin(lt->pos[1], 0.0f);
        dst->pz         = lr_fin(lt->pos[2], 0.0f);
        dst->inv_r      = 1.0f / rad;
        dst->r          = lr;
        dst->g          = lg;
        dst->b          = lb;
        dst->src_radius = lt->cast_halo
            ? lr_clampf(rad * 0.045f, 0.22f, 1.25f)
            : 0.08f;
    }
    return written;
}

void ed_light_rig_eval_studio(const EdLightRig *rig,
                              EdStudioLightEval out_eval[ED_STUDIO_SLOT_COUNT]) {
    if (!out_eval) return;
    memset(out_eval, 0, sizeof(EdStudioLightEval) * (size_t)ED_STUDIO_SLOT_COUNT);
    if (!rig) return;

    float orbit = lr_wrap_deg(rig->studio.orbit_deg);
    for (uint32_t i = 0u; i < (uint32_t)ED_STUDIO_SLOT_COUNT; ++i) {
        const EdStudioLight *sl = &rig->studio.lamps[i];
        EdStudioLightEval   *ev = &out_eval[i];
        float az = lr_wrap_deg(sl->azimuth_deg + orbit);
        float el = lr_clampf(lr_fin(sl->elevation_deg, 30.0f),
                             ED_STUDIO_EL_MIN_DEG, ED_STUDIO_EL_MAX_DEG);
        lr_az_el_to_dir(az, el, ev->dir);

        float sr = lr_clampf(lr_fin(sl->color[0], 1.0f), 0.0f, 1.0f);
        float sg = lr_clampf(lr_fin(sl->color[1], 1.0f), 0.0f, 1.0f);
        float sb = lr_clampf(lr_fin(sl->color[2], 1.0f), 0.0f, 1.0f);
        bool  en = rig->studio.enabled && sl->enabled;
        float inten = en ? lr_clampf(lr_fin(sl->intensity, 0.0f),
                                     0.0f, ED_STUDIO_INTENSITY_MAX) : 0.0f;

        ev->color_srgb[0]   = sr;
        ev->color_srgb[1]   = sg;
        ev->color_srgb[2]   = sb;
        ev->color_srgb[3]   = 1.0f;
        ev->color_linear[0] = ed_light_srgb_to_linear(sr) * inten;
        ev->color_linear[1] = ed_light_srgb_to_linear(sg) * inten;
        ev->color_linear[2] = ed_light_srgb_to_linear(sb) * inten;
        ev->color_linear[3] = inten;
        ev->kelvin          = lr_clampf(lr_fin(sl->kelvin, 4500.0f),
                                        ED_LIGHT_KELVIN_MIN, ED_LIGHT_KELVIN_MAX);
        ev->intensity       = inten;
        ev->enabled         = en;
    }
}

uint32_t ed_light_rig_eval_studio_proxy(const EdLightRig *rig,
                                        const float target_ws[4], float dist_m,
                                        VfxProxyLight *out_lights, uint32_t max_lights) {
    if (!rig || !out_lights || max_lights == 0u || !rig->studio.enabled) return 0u;
    float d = dist_m > 0.0f ? dist_m : rig->studio.radius_m;
    d = lr_clampf(lr_fin(d, ED_STUDIO_RADIUS_DEFAULT_M),
                  ED_STUDIO_RADIUS_MIN_M, ED_STUDIO_RADIUS_MAX_M);
    float tx = target_ws ? lr_fin(target_ws[0], 0.0f) : 0.0f;
    float ty = target_ws ? lr_fin(target_ws[1], 1.0f) : 1.0f;
    float tz = target_ws ? lr_fin(target_ws[2], 0.0f) : 0.0f;

    EdStudioLightEval ev[ED_STUDIO_SLOT_COUNT];
    ed_light_rig_eval_studio(rig, ev);

    /* Inverse-square compensation so studio intensity reads consistently at `d`. */
    float cd_scale = d * d;
    float cutoff_r = d * 3.2f;
    uint32_t written = 0u;
    for (uint32_t i = 0u; i < (uint32_t)ED_STUDIO_SLOT_COUNT && written < max_lights; ++i) {
        if (!ev[i].enabled || ev[i].intensity <= 1e-5f) continue;
        VfxProxyLight *dst = &out_lights[written++];
        dst->px         = tx + ev[i].dir[0] * d;
        dst->py         = ty + ev[i].dir[1] * d;
        dst->pz         = tz + ev[i].dir[2] * d;
        dst->inv_r      = 1.0f / cutoff_r;
        dst->r          = ev[i].color_linear[0] * cd_scale;
        dst->g          = ev[i].color_linear[1] * cd_scale;
        dst->b          = ev[i].color_linear[2] * cd_scale;
        dst->src_radius = (i == (uint32_t)ED_STUDIO_FILL) ? 1.10f : 0.55f;
    }
    return written;
}

/* -------------------------------------------------------------------------- */
/* 6. 3D Gizmo Overlay & Picking / Manipulation                               */
/* -------------------------------------------------------------------------- */

static void lr_billboard_basis(const EdGizmoFrame *frame, const float p[4],
                               float out_n[4], float out_r[4], float out_u[4],
                               float *out_dist) {
    float nx = 0.0f, ny = 0.0f, nz = 1.0f;
    float dist = 12.0f;
    if (frame) {
        float dx = frame->cam_pos[0] - p[0];
        float dy = frame->cam_pos[1] - p[1];
        float dz = frame->cam_pos[2] - p[2];
        float len = sqrtf(dx * dx + dy * dy + dz * dz);
        if (isfinite(len) && len > 1e-4f) {
            nx = dx / len;
            ny = dy / len;
            nz = dz / len;
            dist = len;
        }
    }
    /* right = normalize(world_up x n) */
    float ux = 0.0f, uy = 1.0f, uz = 0.0f;
    if (fabsf(ny) > 0.96f) { ux = 0.0f; uy = 0.0f; uz = 1.0f; }
    float rx = uy * nz - uz * ny;
    float ry = uz * nx - ux * nz;
    float rz = ux * ny - uy * nx;
    float rl = sqrtf(rx * rx + ry * ry + rz * rz);
    if (rl > 1e-5f) { rx /= rl; ry /= rl; rz /= rl; }
    /* up = n x right */
    float bx = ny * rz - nz * ry;
    float by = nz * rx - nx * rz;
    float bz = nx * ry - ny * rx;

    out_n[0] = nx; out_n[1] = ny; out_n[2] = nz; out_n[3] = 0.0f;
    out_r[0] = rx; out_r[1] = ry; out_r[2] = rz; out_r[3] = 0.0f;
    out_u[0] = bx; out_u[1] = by; out_u[2] = bz; out_u[3] = 0.0f;
    if (out_dist) *out_dist = dist;
}

static float lr_bulb_radius_for_dist(float dist) {
    return lr_clampf(dist * 0.022f, 0.18f, 0.95f);
}

static void lr_draw_bulb_icon(const float p[4], const float n[4],
                              const float r[4], const float u[4],
                              float bulb_r, uint32_t col, bool selected,
                              bool enabled, bool cast_halo, float pulse) {
    float pr = bulb_r * (enabled ? lr_clampf(0.88f + 0.12f * pulse, 0.75f, 1.25f) : 0.85f);
    uint32_t core_col = selected ? 0xFFFFF4DCu : col;
    float    w_main   = selected ? 2.0f : 1.35f;

    /* Crisp core globe + billboarded rim */
    ed_gizmo_sphere(p, pr * 0.58f, lr_with_alpha(col, enabled ? 0.92f : 0.45f), false);
    ed_gizmo_ring(p, n, pr, core_col, w_main, false);

    /* Optional soft halo ring */
    if (enabled && cast_halo) {
        ed_gizmo_ring(p, n, pr * 2.05f,
                      lr_with_alpha(col, selected ? 0.42f : 0.22f), 1.0f, true);
    }

    /* 8 radiating sunburst rays (skip bottom-most ray where socket sits) */
    if (enabled) {
        float r0 = pr * 1.22f;
        float r1 = pr * (selected ? 1.82f : 1.58f);
        uint32_t ray_col = lr_with_alpha(col, selected ? 0.95f : 0.70f);
        for (int k = 0; k < 8; ++k) {
            if (k == 6) continue; /* straight down -> bulb socket */
            float ang = (float)k * (kLrTau * 0.125f);
            float ca = cosf(ang), sa = sinf(ang);
            float dx = r[0] * ca + u[0] * sa;
            float dy = r[1] * ca + u[1] * sa;
            float dz = r[2] * ca + u[2] * sa;
            float a[4] = { p[0] + dx * r0, p[1] + dy * r0, p[2] + dz * r0, 1.0f };
            float b[4] = { p[0] + dx * r1, p[1] + dy * r1, p[2] + dz * r1, 1.0f };
            ed_gizmo_line(a, b, ray_col, selected ? 1.5f : 1.1f, false);
        }
    }

    /* Compact bulb screw-base collar below the globe */
    uint32_t base_col = selected ? ED_COL_GOLD : lr_with_alpha(col, 0.65f);
    for (int s = 0; s < 2; ++s) {
        float yoff = -pr * (1.16f + (float)s * 0.24f);
        float hw   =  pr * (0.42f - (float)s * 0.10f);
        float a[4] = { p[0] + u[0] * yoff - r[0] * hw,
                       p[1] + u[1] * yoff - r[1] * hw,
                       p[2] + u[2] * yoff - r[2] * hw, 1.0f };
        float b[4] = { p[0] + u[0] * yoff + r[0] * hw,
                       p[1] + u[1] * yoff + r[1] * hw,
                       p[2] + u[2] * yoff + r[2] * hw, 1.0f };
        ed_gizmo_line(a, b, base_col, 1.4f, false);
    }
}

void ed_light_rig_draw_3d(const EdLightRig *rig, const EdGizmoFrame *frame,
                          float time_s, bool draw_studio,
                          const float studio_origin_ws[4]) {
    if (!rig || !rig->show_gizmos) return;

    static const float kAxisX[4] = { 1.0f, 0.0f, 0.0f, 0.0f };
    static const float kAxisY[4] = { 0.0f, 1.0f, 0.0f, 0.0f };
    static const float kAxisZ[4] = { 0.0f, 0.0f, 1.0f, 0.0f };

    uint32_t n = rig->count > ED_LIGHT_RIG_MAX_LIGHTS ? ED_LIGHT_RIG_MAX_LIGHTS : rig->count;
    for (uint32_t i = 0u; i < n; ++i) {
        const EdSceneLight *lt = &rig->lights[i];
        bool sel = ((int32_t)i == rig->selected);
        bool en  = rig->enabled && lt->enabled;
        float p[4] = {
            lr_fin(lt->pos[0], 0.0f),
            lr_fin(lt->pos[1], 0.0f),
            lr_fin(lt->pos[2], 0.0f),
            1.0f
        };
        float rad = lr_clampf(lr_fin(lt->radius_m, 1.0f),
                              ED_LIGHT_RADIUS_MIN_M, ED_LIGHT_RADIUS_MAX_M);
        float pulse = en ? ed_light_pulse_factor(lt, i, time_s) : 1.0f;
        uint32_t col = en
            ? lr_pack_argb(lt->color[0], lt->color[1], lt->color[2], 1.0f)
            : kLrColOffBulb;

        float bn[4], br[4], bu[4], dist = 12.0f;
        lr_billboard_basis(frame, p, bn, br, bu, &dist);
        float bulb_r = lr_bulb_radius_for_dist(dist);

        /* Wireframe attenuation radius sphere */
        if (sel || rig->show_all_radii) {
            float alpha = sel ? (en ? 0.62f : 0.30f) : (en ? 0.24f : 0.10f);
            float lw    = sel ? 1.45f : 0.95f;
            uint32_t rcol = lr_with_alpha(col, alpha);
            ed_gizmo_ring(p, kAxisX, rad, rcol, lw, true);
            ed_gizmo_ring(p, kAxisY, rad, rcol, lw, true);
            ed_gizmo_ring(p, kAxisZ, rad, rcol, lw, true);
            if (sel) {
                if (frame) {
                    ed_gizmo_ring(p, bn, rad, lr_with_alpha(ED_COL_GOLD, 0.38f), 1.1f, true);
                }
                /* Half-radius falloff guide + subtle plumb line to y = 0 */
                ed_gizmo_ring(p, kAxisY, rad * 0.5f, lr_with_alpha(col, 0.26f), 0.9f, true);
                if (p[1] > 0.25f) {
                    float gnd[4] = { p[0], 0.0f, p[2], 1.0f };
                    ed_gizmo_line(p, gnd, lr_with_alpha(col, 0.30f), 1.0f, true);
                    ed_gizmo_ring(gnd, kAxisY, 0.35f, lr_with_alpha(col, 0.35f), 1.0f, true);
                }
            }
        } else if (en) {
            ed_gizmo_ring(p, kAxisY, rad, lr_with_alpha(col, 0.14f), 0.85f, true);
        }

        lr_draw_bulb_icon(p, bn, br, bu, bulb_r, col, sel, en, lt->cast_halo, pulse);
    }

    /* Optional 3-Point Studio Rig visualization (Playground / Animate) */
    if (draw_studio && rig->studio.enabled) {
        float o[4] = {
            studio_origin_ws ? lr_fin(studio_origin_ws[0], 0.0f) : 0.0f,
            studio_origin_ws ? lr_fin(studio_origin_ws[1], 1.0f) : 1.0f,
            studio_origin_ws ? lr_fin(studio_origin_ws[2], 0.0f) : 0.0f,
            1.0f
        };
        float sr = lr_clampf(lr_fin(rig->studio.radius_m, ED_STUDIO_RADIUS_DEFAULT_M),
                             ED_STUDIO_RADIUS_MIN_M, ED_STUDIO_RADIUS_MAX_M);
        ed_gizmo_ring(o, kAxisY, sr, lr_with_alpha(ED_COL_GOLD, 0.22f), 1.0f, true);

        EdStudioLightEval ev[ED_STUDIO_SLOT_COUNT];
        ed_light_rig_eval_studio(rig, ev);
        for (uint32_t i = 0u; i < (uint32_t)ED_STUDIO_SLOT_COUNT; ++i) {
            if (!ev[i].enabled) continue;
            float lp[4] = {
                o[0] + ev[i].dir[0] * sr,
                o[1] + ev[i].dir[1] * sr,
                o[2] + ev[i].dir[2] * sr,
                1.0f
            };
            float tip[4] = {
                lp[0] - ev[i].dir[0] * 0.65f,
                lp[1] - ev[i].dir[1] * 0.65f,
                lp[2] - ev[i].dir[2] * 0.65f,
                1.0f
            };
            uint32_t col = lr_pack_argb(ev[i].color_srgb[0],
                                        ev[i].color_srgb[1],
                                        ev[i].color_srgb[2], 1.0f);
            bool sel = (rig->active_tab == ED_LIGHT_TAB_STUDIO &&
                        (int32_t)i == (int32_t)rig->studio_sel_slot);
            ed_gizmo_sphere(lp, sel ? 0.28f : 0.22f, col, false);
            ed_gizmo_cone(tip, lp, 0.34f, lr_with_alpha(col, 0.72f), false);
            ed_gizmo_line(lp, o, lr_with_alpha(col, sel ? 0.55f : 0.28f),
                          sel ? 1.4f : 1.0f, true);
        }
    }
}

uint32_t ed_light_rig_manipulate_3d(EdLightRig *rig, EdGizmoState *gz,
                                    const EdGizmoFrame *frame,
                                    const EdInput *in, bool allow_hit) {
    if (!rig || !in) return ED_LIGHT_ACT_NONE;
    uint32_t act = ED_LIGHT_ACT_NONE;

    if (gz && rig->selected >= 0 && (uint32_t)rig->selected < rig->count) {
        EdSceneLight *lt = &rig->lights[rig->selected];
        float pos4[4] = { lt->pos[0], lt->pos[1], lt->pos[2], 1.0f };
        static const float kIdQuat[4] = { 0.0f, 0.0f, 0.0f, 1.0f };
        EdGizmoDelta d = ed_gizmo_manipulate(gz, in, pos4, kIdQuat, allow_hit);

        if (d.events & ED_GEV_CLONE_REQ) {
            int32_t ni = ed_light_rig_duplicate(rig, rig->selected);
            if (ni >= 0) {
                /* Keep clone right at original spot before applying drag delta. */
                rig->lights[ni].pos[0] = pos4[0];
                lt = &rig->lights[ni];
                act |= ED_LIGHT_ACT_ADDED | ED_LIGHT_ACT_SEL_CHANGED | ED_LIGHT_ACT_CHANGED;
            }
        }
        if (d.events & ED_GEV_STARTED) {
            act |= ED_LIGHT_ACT_GIZMO_STARTED;
        }
        if (d.events & ED_GEV_CHANGED) {
            lt->pos[0] = lr_clampf(lt->pos[0] + lr_fin(d.dpos[0], 0.0f), -4096.0f, 4096.0f);
            lt->pos[1] = lr_clampf(lt->pos[1] + lr_fin(d.dpos[1], 0.0f), -4096.0f, 4096.0f);
            lt->pos[2] = lr_clampf(lt->pos[2] + lr_fin(d.dpos[2], 0.0f), -4096.0f, 4096.0f);
            float sf = lr_fin(d.dscale[0], 1.0f);
            if (gz->tool == ED_TOOL_SCALE && sf > 0.01f && fabsf(sf - 1.0f) > 1e-4f) {
                lt->radius_m = lr_clampf(lt->radius_m * sf,
                                         ED_LIGHT_RADIUS_MIN_M, ED_LIGHT_RADIUS_MAX_M);
            }
            rig->dirty = true;
            act |= ED_LIGHT_ACT_CHANGED;
        }
        if (d.events & ED_GEV_COMMITTED) {
            act |= ED_LIGHT_ACT_GIZMO_COMMIT;
        }
    }

    /* Click-to-pick bulb when not interacting with the active transform gizmo. */
    bool gz_busy = gz && (ed_gizmo_is_hot(gz) || ed_gizmo_is_active(gz));
    if (allow_hit && !gz_busy && frame && rig->show_gizmos &&
        (in->pressed & ED_MB_LEFT) && (in->mods & ED_MOD_OPT) == 0u) {
        EdRay ray = ed_gizmo_ray_from_pt(frame, in->mx, in->my);
        float best_t = 1e30f;
        int32_t best_i = -1;
        uint32_t n = rig->count > ED_LIGHT_RIG_MAX_LIGHTS ? ED_LIGHT_RIG_MAX_LIGHTS : rig->count;
        for (uint32_t i = 0u; i < n; ++i) {
            const EdSceneLight *lt = &rig->lights[i];
            float c[4] = { lt->pos[0], lt->pos[1], lt->pos[2], 1.0f };
            float dx = frame->cam_pos[0] - c[0];
            float dy = frame->cam_pos[1] - c[1];
            float dz = frame->cam_pos[2] - c[2];
            float dist = sqrtf(dx * dx + dy * dy + dz * dz);
            float hit_r = lr_bulb_radius_for_dist(dist) * 1.65f;
            float t = 0.0f;
            if (ed_gizmo_ray_sphere(&ray, c, hit_r, &t) && t > 0.0f && t < best_t) {
                best_t = t;
                best_i = (int32_t)i;
            }
        }
        if (best_i >= 0 && best_i != rig->selected) {
            rig->selected = best_i;
            act |= ED_LIGHT_ACT_SEL_CHANGED;
        }
    }

    return act;
}

/* -------------------------------------------------------------------------- */
/* 7. Immediate-Mode UI Workbench                                             */
/* -------------------------------------------------------------------------- */

static bool lr_draw_kelvin_ramp(EdLightRig *rig, float *kelvin, float rgb[3]) {
    EdRect r = ed_ui_next_rect(14.0f);
    if (r.w < 16.0f) return false;

    const int kSegs = 24;
    float sw = r.w / (float)kSegs;
    for (int i = 0; i < kSegs; ++i) {
        float t = ((float)i + 0.5f) / (float)kSegs;
        float k = ED_LIGHT_KELVIN_MIN + t * (ED_LIGHT_KELVIN_MAX - ED_LIGHT_KELVIN_MIN);
        float c[3];
        ed_light_kelvin_to_rgb(k, c);
        EdRect sr = { r.x + (float)i * sw, r.y, sw + 0.75f, r.h };
        float rad = (i == 0 || i == kSegs - 1) ? 3.0f : 0.0f;
        ed_ui_draw_rect(sr, rad, lr_pack_argb(c[0], c[1], c[2], 1.0f), 0u, 0.0f);
    }
    ed_ui_draw_rect(r, 3.0f, 0u, ED_COL_BORDER, 1.0f);

    bool changed = false;
    const EdInput *in = ed_ui_get_input();
    if (in) {
        if ((in->pressed & ED_MB_LEFT) && ed_ui_rect_contains(r, in->mx, in->my)) {
            rig->kelvin_dragging = true;
        }
        if ((in->buttons & ED_MB_LEFT) == 0u || in->focus_lost) {
            rig->kelvin_dragging = false;
        }
        if (rig->kelvin_dragging) {
            float u = lr_clampf((in->mx - r.x) / r.w, 0.0f, 1.0f);
            float nk = roundf((ED_LIGHT_KELVIN_MIN +
                               u * (ED_LIGHT_KELVIN_MAX - ED_LIGHT_KELVIN_MIN)) / 50.0f) * 50.0f;
            if (fabsf(nk - *kelvin) > 0.5f) {
                *kelvin = nk;
                ed_light_kelvin_to_rgb(nk, rgb);
                changed = true;
            }
            ed_ui_set_cursor_hint(ED_CURSOR_RESIZE_EW);
        }
    }

    float tcur = lr_clampf((*kelvin - ED_LIGHT_KELVIN_MIN) /
                           (ED_LIGHT_KELVIN_MAX - ED_LIGHT_KELVIN_MIN), 0.0f, 1.0f);
    EdVec2 mk = { r.x + tcur * r.w, r.y + r.h * 0.5f };
    ed_ui_draw_diamond(mk, 5.5f, 0xFF111318u, 0xFFFFFFFFu, 1.5f);
    return changed;
}

static void lr_draw_pulse_preview(const EdSceneLight *lt, uint32_t idx, float time_s) {
    EdRect r = ed_ui_next_rect(34.0f);
    if (r.w < 24.0f) return;

    ed_ui_draw_rect(r, ED_UI_RAD_CTRL, ED_COL_INPUT_WELL, ED_COL_BORDER, 1.0f);
    float pad = 4.0f;
    float x0 = r.x + pad, w = r.w - pad * 2.0f;
    float y0 = r.y + pad, h = r.h - pad * 2.0f;

    /* Baseline 1.0x reference line */
    float y_ref = y0 + h * (1.0f - (1.0f / 2.2f));
    ed_ui_draw_line((EdVec2){ x0, y_ref }, (EdVec2){ x0 + w, y_ref },
                    1.0f, 0x26FFFFFFu, true);

    uint32_t col = lr_pack_argb(lt->color[0], lt->color[1], lt->color[2], 0.95f);
    const int kPts = 48;
    const float kSpanS = 2.0f;
    EdVec2 prev = { 0.0f, 0.0f };
    for (int i = 0; i < kPts; ++i) {
        float u = (float)i / (float)(kPts - 1);
        float ts = time_s - (1.0f - u) * kSpanS;
        float f = lr_clampf(ed_light_pulse_factor(lt, idx, ts), 0.0f, 2.2f);
        EdVec2 cur = { x0 + u * w, y0 + h * (1.0f - f / 2.2f) };
        if (i > 0) ed_ui_draw_line(prev, cur, 1.5f, col, false);
        prev = cur;
    }
    ed_ui_draw_circle(prev, 3.2f, 0xFFFFF4DCu, col, 1.5f);
}

static uint32_t lr_draw_scene_tab(EdLightRig *rig, float time_s,
                                  const float spawn_pos_ws[4]) {
    uint32_t act = ED_LIGHT_ACT_NONE;
    float sp[3] = {
        spawn_pos_ws ? lr_fin(spawn_pos_ws[0], 0.0f) : 0.0f,
        spawn_pos_ws ? lr_fin(spawn_pos_ws[1], 2.0f) : 2.0f,
        spawn_pos_ws ? lr_fin(spawn_pos_ws[2], 0.0f) : 0.0f
    };

    /* CRUD row */
    static const float kW4[4] = { 1.0f, 0.85f, 0.85f, 0.85f };
    ed_ui_row_begin(4, kW4);
    if (ed_ui_button("+ Add", ED_BTN_PRIMARY)) {
        if (ed_light_rig_add(rig, ED_LIGHT_PRESET_WARM_BRAZIER, sp, NULL) >= 0) {
            act |= ED_LIGHT_ACT_ADDED | ED_LIGHT_ACT_SEL_CHANGED | ED_LIGHT_ACT_CHANGED;
            lr_set_status(rig, false, "Added light");
        } else {
            lr_set_status(rig, true, "Light cap reached (32/32)");
        }
    }
    if (ed_ui_button("Dup", ED_BTN_DEFAULT)) {
        if (ed_light_rig_duplicate(rig, rig->selected) >= 0) {
            act |= ED_LIGHT_ACT_ADDED | ED_LIGHT_ACT_SEL_CHANGED | ED_LIGHT_ACT_CHANGED;
        }
    }
    if (ed_ui_button("Del", ED_BTN_DANGER)) {
        if (ed_light_rig_remove(rig, rig->selected)) {
            act |= ED_LIGHT_ACT_REMOVED | ED_LIGHT_ACT_SEL_CHANGED | ED_LIGHT_ACT_CHANGED;
        }
    }
    if (ed_ui_button("Clear", ED_BTN_GHOST)) {
        if (rig->count > 0u) {
            ed_light_rig_clear(rig);
            act |= ED_LIGHT_ACT_REMOVED | ED_LIGHT_ACT_SEL_CHANGED | ED_LIGHT_ACT_CHANGED;
        }
    }
    ed_ui_row_end();

    if (ed_ui_button("Seed Valley Braziers", ED_BTN_DEFAULT)) {
        ed_light_rig_seed_valley_braziers(rig);
        act |= ED_LIGHT_ACT_SEEDED | ED_LIGHT_ACT_SEL_CHANGED | ED_LIGHT_ACT_CHANGED;
        ed_ui_toast(ED_TOAST_OK, "Seeded 8 valley braziers");
    }

    /* 6 SUNSTRING Presets (2 x 3 swatch grid) */
    if (ed_ui_section("SUNSTRING Presets", true)) {
        static const float kW2[2] = { 1.0f, 1.0f };
        for (uint32_t row = 0u; row < 3u; ++row) {
            ed_ui_row_begin(2, kW2);
            for (uint32_t col = 0u; col < 2u; ++col) {
                uint32_t pid = row * 2u + col;
                float prgb[3];
                lr_preset_rgb((EdLightPresetId)pid, prgb);
                EdRect br = ed_ui_next_rect(22.0f);
                ed_ui_push_id_u64(0x500u + pid);
                bool clicked = ed_ui_button_at(br, "", ED_BTN_DEFAULT);
                ed_ui_pop_id();
                EdRect sw = { br.x + 5.0f, br.y + 5.0f, 10.0f, br.h - 10.0f };
                ed_ui_draw_rect(sw, 2.5f,
                                lr_pack_argb(prgb[0], prgb[1], prgb[2], 1.0f),
                                0x44000000u, 1.0f);
                EdRect lr = { br.x + 19.0f, br.y, fmaxf(0.0f, br.w - 22.0f), br.h };
                ed_ui_label_at(lr, kPresetNames[pid], ED_FONT_UI_SM,
                               ED_COL_TEXT_PRIMARY, -1);
                if (clicked) {
                    if (rig->selected >= 0 && (uint32_t)rig->selected < rig->count) {
                        ed_light_apply_preset(&rig->lights[rig->selected], (EdLightPresetId)pid);
                        rig->dirty = true;
                        act |= ED_LIGHT_ACT_CHANGED;
                    } else if (ed_light_rig_add(rig, (EdLightPresetId)pid, sp, NULL) >= 0) {
                        act |= ED_LIGHT_ACT_ADDED | ED_LIGHT_ACT_SEL_CHANGED | ED_LIGHT_ACT_CHANGED;
                    }
                }
            }
            ed_ui_row_end();
        }
    }

    /* Scene Light List */
    char hdr[48];
    snprintf(hdr, sizeof(hdr), "Lights (%u / %u)", rig->count, ED_LIGHT_RIG_MAX_LIGHTS);
    if (ed_ui_section(hdr, true)) {
        if (rig->count == 0u) {
            ed_ui_label("No scene lights. Click + Add or Seed Valley Braziers.",
                        ED_FONT_UI_SM, ED_COL_TEXT_MUTED);
        } else {
            const float row_h = 21.0f;
            float view_h = fminf(152.0f, (float)rig->count * row_h + 2.0f);
            EdListRange rng = ed_ui_list_begin("lr_scene_list", (int)rig->count, row_h, view_h);
            for (int32_t i = rng.first; i < rng.last && i < (int32_t)rig->count; ++i) {
                if (i < 0) continue;
                EdSceneLight *lt = &rig->lights[i];
                bool sel = (i == rig->selected);
                EdRect rr = ed_ui_next_rect(row_h - 1.0f);

                ed_ui_push_id_u64(0x1000u + (uint64_t)i);
                bool hit = ed_ui_button_at(rr, "", ED_BTN_GHOST);
                ed_ui_pop_id();
                if (sel) {
                    ed_ui_draw_rect(rr, 3.5f, kLrColSelBg, kLrColSelBorder, 1.0f);
                }
                uint32_t dot = lt->enabled
                    ? lr_pack_argb(lt->color[0], lt->color[1], lt->color[2], 1.0f)
                    : kLrColOffBulb;
                ed_ui_draw_circle((EdVec2){ rr.x + 9.0f, rr.y + rr.h * 0.5f },
                                  4.2f, dot, 0x66000000u, 1.0f);

                char meta[32];
                snprintf(meta, sizeof(meta), "%.0fK %.0fm", lt->kelvin, lt->radius_m);
                float mw = 74.0f;
                EdRect nr = { rr.x + 18.0f, rr.y, fmaxf(0.0f, rr.w - 22.0f - mw), rr.h };
                EdRect mr = { rr.x + rr.w - mw - 4.0f, rr.y, mw, rr.h };
                ed_ui_label_at(nr, lt->name[0] ? lt->name : "Light",
                               sel ? ED_FONT_UI_SEMI : ED_FONT_UI_SM,
                               lt->enabled ? ED_COL_TEXT_PRIMARY : ED_COL_TEXT_MUTED, -1);
                ed_ui_label_at(mr, meta, ED_FONT_MONO, ED_COL_TEXT_SECONDARY, 1);

                if (hit && rig->selected != i) {
                    rig->selected = i;
                    act |= ED_LIGHT_ACT_SEL_CHANGED;
                }
            }
            ed_ui_list_end();
        }
    }

    /* Selected Light Inspector */
    if (rig->selected >= 0 && (uint32_t)rig->selected < rig->count) {
        EdSceneLight *lt = &rig->lights[rig->selected];
        if (ed_ui_section("Selected Light", true)) {
            ed_ui_push_id_u64(0x2000u + (uint64_t)rig->selected);
            if (ed_ui_input_text("lr_name", lt->name, sizeof(lt->name), "Light name")) {
                rig->dirty = true;
                act |= ED_LIGHT_ACT_CHANGED;
            }
            static const float kW2[2] = { 1.0f, 1.0f };
            ed_ui_row_begin(2, kW2);
            if (ed_ui_checkbox("Enabled", &lt->enabled)) {
                rig->dirty = true;
                act |= ED_LIGHT_ACT_CHANGED;
            }
            if (ed_ui_checkbox("Cast Halo", &lt->cast_halo)) {
                rig->dirty = true;
                act |= ED_LIGHT_ACT_CHANGED;
            }
            ed_ui_row_end();

            if (ed_ui_drag_xyz("Pos", &lt->pos[0], &lt->pos[1], &lt->pos[2],
                               0.1f, -4096.0f, 4096.0f) & ED_EDIT_CHANGED) {
                rig->dirty = true;
                act |= ED_LIGHT_ACT_CHANGED;
            }

            ed_ui_spacing(2.0f);
            if (lr_draw_kelvin_ramp(rig, &lt->kelvin, lt->color)) {
                rig->dirty = true;
                act |= ED_LIGHT_ACT_CHANGED;
            }
            static const float kWK[2] = { 2.6f, 1.0f };
            ed_ui_row_begin(2, kWK);
            if (ed_ui_slider_f32("Kelvin", &lt->kelvin,
                                 ED_LIGHT_KELVIN_MIN, ED_LIGHT_KELVIN_MAX,
                                 "%.0f K", ED_LIGHT_KELVIN_DEFAULT) & ED_EDIT_CHANGED) {
                ed_light_kelvin_to_rgb(lt->kelvin, lt->color);
                rig->dirty = true;
                act |= ED_LIGHT_ACT_CHANGED;
            }
            if (ed_ui_button("From K", ED_BTN_GHOST)) {
                ed_light_kelvin_to_rgb(lt->kelvin, lt->color);
                rig->dirty = true;
                act |= ED_LIGHT_ACT_CHANGED;
            }
            ed_ui_row_end();

            float rgba[4] = { lt->color[0], lt->color[1], lt->color[2], 1.0f };
            if (ed_ui_color_edit("Color", rgba, false) & ED_EDIT_CHANGED) {
                lt->color[0] = lr_clampf(rgba[0], 0.0f, 1.0f);
                lt->color[1] = lr_clampf(rgba[1], 0.0f, 1.0f);
                lt->color[2] = lr_clampf(rgba[2], 0.0f, 1.0f);
                rig->dirty = true;
                act |= ED_LIGHT_ACT_CHANGED;
            }

            if (ed_ui_slider_f32("Intensity", &lt->intensity,
                                 ED_LIGHT_INTENSITY_MIN, ED_LIGHT_INTENSITY_MAX,
                                 "%.1f cd", 18.0f) & ED_EDIT_CHANGED) {
                rig->dirty = true;
                act |= ED_LIGHT_ACT_CHANGED;
            }
            if (ed_ui_slider_f32("Radius", &lt->radius_m,
                                 ED_LIGHT_RADIUS_MIN_M, ED_LIGHT_RADIUS_MAX_M,
                                 "%.1f m", 11.0f) & ED_EDIT_CHANGED) {
                rig->dirty = true;
                act |= ED_LIGHT_ACT_CHANGED;
            }

            int pm = (int)lt->pulse_mode;
            if (ed_ui_dropdown("Pulse", &pm, kPulseNames, (int)ED_LIGHT_PULSE_COUNT)) {
                lt->pulse_mode = (EdLightPulseMode)lr_clampf((float)pm, 0.0f,
                                                             (float)(ED_LIGHT_PULSE_COUNT - 1u));
                rig->dirty = true;
                act |= ED_LIGHT_ACT_CHANGED;
            }
            if (lt->pulse_mode != ED_LIGHT_PULSE_STEADY) {
                if (ed_ui_slider_f32("Flicker Amp", &lt->flicker_amp,
                                     0.0f, ED_LIGHT_FLICKER_AMP_MAX,
                                     "%.2f", 0.20f) & ED_EDIT_CHANGED) {
                    rig->dirty = true;
                    act |= ED_LIGHT_ACT_CHANGED;
                }
                if (ed_ui_slider_f32("Flicker Hz", &lt->flicker_hz,
                                     ED_LIGHT_FLICKER_HZ_MIN, ED_LIGHT_FLICKER_HZ_MAX,
                                     "%.2f Hz", 4.0f) & ED_EDIT_CHANGED) {
                    rig->dirty = true;
                    act |= ED_LIGHT_ACT_CHANGED;
                }
            }
            lr_draw_pulse_preview(lt, (uint32_t)rig->selected, time_s);
            ed_ui_pop_id();
        }
    }

    return act;
}

static bool lr_draw_studio_dial(EdLightRig *rig) {
    EdRect box = ed_ui_next_rect(148.0f);
    if (box.w < 64.0f) return false;

    ed_ui_draw_rect(box, ED_UI_RAD_CARD, ED_COL_INPUT_WELL, ED_COL_BORDER, 1.0f);
    float rad = fminf(box.w, box.h) * 0.5f - 16.0f;
    if (rad < 16.0f) return false;
    EdVec2 c = { box.x + box.w * 0.5f, box.y + box.h * 0.5f };

    /* Concentric elevation rings: 0 deg (outer), 30 deg, 60 deg */
    ed_ui_draw_circle(c, rad, 0xFF14161Bu, kLrColGoldDim, 1.0f);
    ed_ui_draw_circle(c, rad * 0.667f, 0u, 0x22FFFFFFu, 1.0f);
    ed_ui_draw_circle(c, rad * 0.333f, 0u, 0x1AFFFFFFu, 1.0f);
    ed_ui_draw_line((EdVec2){ c.x - rad, c.y }, (EdVec2){ c.x + rad, c.y },
                    1.0f, 0x18FFFFFFu, false);
    ed_ui_draw_line((EdVec2){ c.x, c.y - rad }, (EdVec2){ c.x, c.y + rad },
                    1.0f, 0x18FFFFFFu, false);

    /* Subject center pip */
    ed_ui_draw_diamond(c, 4.5f, ED_COL_GOLD, 0xFF111318u, 1.0f);
    ed_ui_label_at((EdRect){ c.x - 18.0f, c.y - rad - 13.0f, 36.0f, 12.0f },
                   "FRONT", ED_FONT_UI_SM, ED_COL_TEXT_MUTED, 0);

    /* Compute pip positions (az=0 -> top/-Z, az=90 -> right/+X) */
    EdVec2 pips[ED_STUDIO_SLOT_COUNT];
    for (uint32_t i = 0u; i < (uint32_t)ED_STUDIO_SLOT_COUNT; ++i) {
        const EdStudioLight *sl = &rig->studio.lamps[i];
        float az = lr_wrap_deg(sl->azimuth_deg + rig->studio.orbit_deg) * kLrDeg2Rad;
        float el_t = lr_clampf((90.0f - sl->elevation_deg) / 90.0f, 0.06f, 1.0f);
        float pr = rad * el_t;
        pips[i] = (EdVec2){ c.x + sinf(az) * pr, c.y - cosf(az) * pr };
    }

    bool changed = false;
    const EdInput *in = ed_ui_get_input();
    if (in) {
        if ((in->pressed & ED_MB_LEFT) && ed_ui_rect_contains(box, in->mx, in->my)) {
            float best_d2 = 16.0f * 16.0f;
            int8_t best = -1;
            for (int8_t i = 0; i < (int8_t)ED_STUDIO_SLOT_COUNT; ++i) {
                float dx = in->mx - pips[i].x;
                float dy = in->my - pips[i].y;
                float d2 = dx * dx + dy * dy;
                if (d2 < best_d2) { best_d2 = d2; best = i; }
            }
            if (best >= 0) {
                rig->studio_drag_slot = best;
                rig->studio_sel_slot  = best;
            }
        }
        if ((in->buttons & ED_MB_LEFT) == 0u || in->focus_lost) {
            rig->studio_drag_slot = -1;
        }
        if (rig->studio_drag_slot >= 0 &&
            rig->studio_drag_slot < (int8_t)ED_STUDIO_SLOT_COUNT) {
            EdStudioLight *sl = &rig->studio.lamps[rig->studio_drag_slot];
            float dx = in->mx - c.x;
            float dy = in->my - c.y;
            float dist = sqrtf(dx * dx + dy * dy);
            float az = atan2f(dx, -dy) * kLrRad2Deg - rig->studio.orbit_deg;
            float el = 90.0f * (1.0f - lr_clampf(dist / rad, 0.055f, 1.0f));
            sl->azimuth_deg   = lr_wrap_deg(az);
            sl->elevation_deg = lr_clampf(el, 0.0f, ED_STUDIO_EL_MAX_DEG);
            changed = true;
            ed_ui_set_cursor_hint(ED_CURSOR_HAND);

            float azr = lr_wrap_deg(sl->azimuth_deg + rig->studio.orbit_deg) * kLrDeg2Rad;
            float pr  = rad * lr_clampf((90.0f - sl->elevation_deg) / 90.0f, 0.06f, 1.0f);
            pips[rig->studio_drag_slot] = (EdVec2){ c.x + sinf(azr) * pr, c.y - cosf(azr) * pr };
        }
    }

    for (uint32_t i = 0u; i < (uint32_t)ED_STUDIO_SLOT_COUNT; ++i) {
        const EdStudioLight *sl = &rig->studio.lamps[i];
        bool sel = ((int8_t)i == rig->studio_sel_slot);
        uint32_t col = sl->enabled
            ? lr_pack_argb(sl->color[0], sl->color[1], sl->color[2], 1.0f)
            : kLrColOffBulb;
        ed_ui_draw_line(c, pips[i], sel ? 1.5f : 1.0f,
                        lr_with_alpha(col, sel ? 0.65f : 0.30f), !sl->enabled);
        ed_ui_draw_circle(pips[i], sel ? 9.5f : 8.0f, col,
                          sel ? 0xFFFFFFFFu : 0xAA111318u, sel ? 1.75f : 1.0f);
        ed_ui_label_at((EdRect){ pips[i].x - 8.0f, pips[i].y - 7.0f, 16.0f, 14.0f },
                       kStudioSlotShort[i], ED_FONT_UI_SEMI, 0xFF111318u, 0);
    }
    return changed;
}

static uint32_t lr_draw_studio_tab(EdLightRig *rig) {
    uint32_t act = ED_LIGHT_ACT_NONE;

    if (ed_ui_toggle("Studio Rig Enabled", &rig->studio.enabled)) {
        rig->dirty = true;
        act |= ED_LIGHT_ACT_STUDIO_CHANGED | ED_LIGHT_ACT_CHANGED;
    }

    /* 4 Studio Presets (2 x 2) */
    static const float kW2[2] = { 1.0f, 1.0f };
    for (uint32_t row = 0u; row < 2u; ++row) {
        ed_ui_row_begin(2, kW2);
        for (uint32_t col = 0u; col < 2u; ++col) {
            uint32_t pid = row * 2u + col;
            bool active = ((uint32_t)rig->studio.active_preset == pid);
            if (ed_ui_chip(kStudioPresetNames[pid], active)) {
                ed_light_rig_apply_studio_preset(rig, (EdStudioPresetId)pid);
                act |= ED_LIGHT_ACT_STUDIO_CHANGED | ED_LIGHT_ACT_CHANGED;
            }
        }
        ed_ui_row_end();
    }

    ed_ui_spacing(4.0f);
    if (lr_draw_studio_dial(rig)) {
        rig->dirty = true;
        act |= ED_LIGHT_ACT_STUDIO_CHANGED | ED_LIGHT_ACT_CHANGED;
    }

    if (ed_ui_slider_f32("Orbit", &rig->studio.orbit_deg,
                         0.0f, 360.0f, "%.0f deg", 0.0f) & ED_EDIT_CHANGED) {
        rig->studio.orbit_deg = lr_wrap_deg(rig->studio.orbit_deg);
        rig->dirty = true;
        act |= ED_LIGHT_ACT_STUDIO_CHANGED | ED_LIGHT_ACT_CHANGED;
    }
    if (ed_ui_slider_f32("Rig Radius", &rig->studio.radius_m,
                         ED_STUDIO_RADIUS_MIN_M, ED_STUDIO_RADIUS_MAX_M,
                         "%.1f m", ED_STUDIO_RADIUS_DEFAULT_M) & ED_EDIT_CHANGED) {
        rig->dirty = true;
        act |= ED_LIGHT_ACT_STUDIO_CHANGED | ED_LIGHT_ACT_CHANGED;
    }

    /* Key / Fill / Rim lamp selector & controls */
    int sel = (int)lr_clampf((float)rig->studio_sel_slot, 0.0f, 2.0f);
    sel = ed_ui_tabs("lr_studio_slot", kStudioSlotNames, (int)ED_STUDIO_SLOT_COUNT, sel);
    rig->studio_sel_slot = (int8_t)sel;

    EdStudioLight *sl = &rig->studio.lamps[sel];
    ed_ui_push_id_u64(0x3000u + (uint64_t)sel);
    if (ed_ui_checkbox("Lamp Enabled", &sl->enabled)) {
        rig->dirty = true;
        act |= ED_LIGHT_ACT_STUDIO_CHANGED | ED_LIGHT_ACT_CHANGED;
    }
    if (ed_ui_slider_f32("Azimuth", &sl->azimuth_deg,
                         ED_STUDIO_AZ_MIN_DEG, ED_STUDIO_AZ_MAX_DEG,
                         "%.0f deg", 40.0f) & ED_EDIT_CHANGED) {
        sl->azimuth_deg = lr_wrap_deg(sl->azimuth_deg);
        rig->dirty = true;
        act |= ED_LIGHT_ACT_STUDIO_CHANGED | ED_LIGHT_ACT_CHANGED;
    }
    if (ed_ui_slider_f32("Elevation", &sl->elevation_deg,
                         ED_STUDIO_EL_MIN_DEG, ED_STUDIO_EL_MAX_DEG,
                         "%.0f deg", 30.0f) & ED_EDIT_CHANGED) {
        rig->dirty = true;
        act |= ED_LIGHT_ACT_STUDIO_CHANGED | ED_LIGHT_ACT_CHANGED;
    }
    if (lr_draw_kelvin_ramp(rig, &sl->kelvin, sl->color)) {
        rig->dirty = true;
        act |= ED_LIGHT_ACT_STUDIO_CHANGED | ED_LIGHT_ACT_CHANGED;
    }
    static const float kWK[2] = { 2.6f, 1.0f };
    ed_ui_row_begin(2, kWK);
    if (ed_ui_slider_f32("Kelvin", &sl->kelvin,
                         ED_LIGHT_KELVIN_MIN, ED_LIGHT_KELVIN_MAX,
                         "%.0f K", 4500.0f) & ED_EDIT_CHANGED) {
        ed_light_kelvin_to_rgb(sl->kelvin, sl->color);
        rig->dirty = true;
        act |= ED_LIGHT_ACT_STUDIO_CHANGED | ED_LIGHT_ACT_CHANGED;
    }
    if (ed_ui_button("From K", ED_BTN_GHOST)) {
        ed_light_kelvin_to_rgb(sl->kelvin, sl->color);
        rig->dirty = true;
        act |= ED_LIGHT_ACT_STUDIO_CHANGED | ED_LIGHT_ACT_CHANGED;
    }
    ed_ui_row_end();

    float rgba[4] = { sl->color[0], sl->color[1], sl->color[2], 1.0f };
    if (ed_ui_color_edit("Color", rgba, false) & ED_EDIT_CHANGED) {
        sl->color[0] = lr_clampf(rgba[0], 0.0f, 1.0f);
        sl->color[1] = lr_clampf(rgba[1], 0.0f, 1.0f);
        sl->color[2] = lr_clampf(rgba[2], 0.0f, 1.0f);
        rig->dirty = true;
        act |= ED_LIGHT_ACT_STUDIO_CHANGED | ED_LIGHT_ACT_CHANGED;
    }
    if (ed_ui_slider_f32("Intensity", &sl->intensity,
                         0.0f, ED_STUDIO_INTENSITY_MAX,
                         "%.2f", 1.5f) & ED_EDIT_CHANGED) {
        rig->dirty = true;
        act |= ED_LIGHT_ACT_STUDIO_CHANGED | ED_LIGHT_ACT_CHANGED;
    }
    ed_ui_pop_id();

    return act;
}

uint32_t ed_light_rig_draw_contents(EdLightRig *rig, float time_s,
                                    const float spawn_pos_ws[4]) {
    if (!rig) return ED_LIGHT_ACT_NONE;
    uint32_t act = ED_LIGHT_ACT_NONE;

    ed_ui_push_id_str("ed_light_rig");

    /* Header: Save / Load + global toggles */
    static const float kWH[3] = { 1.0f, 1.0f, 0.9f };
    ed_ui_row_begin(3, kWH);
    if (ed_ui_button(rig->dirty ? "Save *" : "Save",
                     rig->dirty ? ED_BTN_PRIMARY : ED_BTN_DEFAULT)) {
        if (ed_light_rig_save(rig, NULL)) {
            act |= ED_LIGHT_ACT_SAVED;
            ed_ui_toast(ED_TOAST_OK, "Saved lights.json");
        } else {
            ed_ui_toast(ED_TOAST_ERR, "Save failed: %s", rig->status);
        }
    }
    if (ed_ui_button("Load", ED_BTN_DEFAULT)) {
        if (ed_light_rig_load(rig, NULL)) {
            act |= ED_LIGHT_ACT_LOADED | ED_LIGHT_ACT_CHANGED | ED_LIGHT_ACT_SEL_CHANGED;
            ed_ui_toast(ED_TOAST_OK, "Loaded %u lights", rig->count);
        } else {
            ed_ui_toast(ED_TOAST_WARN, "%s", rig->status);
        }
    }
    ed_ui_badge(rig->dirty ? "DIRTY" : "SYNCED",
                rig->dirty ? 0x44E07A2Bu : 0x2234D399u,
                rig->dirty ? kLrColAmber : ED_COL_OK);
    ed_ui_row_end();

    static const float kWT[3] = { 1.0f, 1.0f, 1.1f };
    ed_ui_row_begin(3, kWT);
    if (ed_ui_checkbox("Active", &rig->enabled)) {
        rig->dirty = true;
        act |= ED_LIGHT_ACT_CHANGED;
    }
    (void)ed_ui_checkbox("Gizmos", &rig->show_gizmos);
    (void)ed_ui_checkbox("All Radii", &rig->show_all_radii);
    ed_ui_row_end();

    if (ed_ui_slider_f32("Master", &rig->master_intensity,
                         0.0f, 4.0f, "%.2fx", 1.0f) & ED_EDIT_CHANGED) {
        rig->dirty = true;
        act |= ED_LIGHT_ACT_CHANGED;
    }

    static const char *const kTabLabels[ED_LIGHT_TAB_COUNT] = {
        "Scene Lights",
        "3-Point Studio"
    };
    int tab = ed_ui_tabs("lr_tabs", kTabLabels, (int)ED_LIGHT_TAB_COUNT, (int)rig->active_tab);
    rig->active_tab = (EdLightRigTab)(tab == 1 ? ED_LIGHT_TAB_STUDIO : ED_LIGHT_TAB_SCENE);

    ed_ui_spacing(2.0f);
    if (rig->active_tab == ED_LIGHT_TAB_SCENE) {
        act |= lr_draw_scene_tab(rig, time_s, spawn_pos_ws);
    } else {
        act |= lr_draw_studio_tab(rig);
    }

    if (rig->status[0] != '\0') {
        ed_ui_separator();
        ed_ui_label(rig->status, ED_FONT_UI_SM,
                    rig->status_is_err ? ED_COL_ERR : ED_COL_TEXT_MUTED);
    }

    ed_ui_pop_id();
    return act;
}

uint32_t ed_light_rig_draw_panel(EdLightRig *rig, EdRect rect, float time_s,
                                 const float spawn_pos_ws[4]) {
    if (!rig) return ED_LIGHT_ACT_NONE;
    uint32_t act = ED_LIGHT_ACT_NONE;
    if (ed_ui_panel_begin("Light Rig", rect, true)) {
        act = ed_light_rig_draw_contents(rig, time_s, spawn_pos_ws);
    }
    ed_ui_panel_end();
    return act;
}

/* -------------------------------------------------------------------------- */
/* 8. APFS-Safe Atomic JSON Persistence                                       */
/* -------------------------------------------------------------------------- */

bool ed_light_rig_default_path(char *out, size_t cap) {
    if (!out || cap == 0u) return false;
    out[0] = '\0';
    @autoreleasepool {
        NSString *bundlePath = [NSBundle mainBundle].bundlePath;
        bool in_app = (bundlePath != nil && [bundlePath hasSuffix:@".app"]);
        if (in_app) {
            NSArray<NSString *> *dirs =
                NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory,
                                                    NSUserDomainMask, YES);
            NSString *base = (dirs.count > 0)
                ? dirs.firstObject
                : [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support"];
            NSString *full = [[base stringByAppendingPathComponent:@"bow"]
                              stringByAppendingPathComponent:@"lights.json"];
            const char *cs = full.fileSystemRepresentation;
            if (!cs || strlen(cs) >= cap) return false;
            snprintf(out, cap, "%s", cs);
            return true;
        }
        if (strlen(ED_LIGHT_DEFAULT_DEV_PATH) >= cap) return false;
        snprintf(out, cap, "%s", ED_LIGHT_DEFAULT_DEV_PATH);
        return true;
    }
}

static const char *lr_resolve_path(const EdLightRig *rig, const char *path_or_null,
                                   char *scratch, size_t cap) {
    if (path_or_null && path_or_null[0] != '\0') return path_or_null;
    if (rig && rig->file_path[0] != '\0') return rig->file_path;
    if (ed_light_rig_default_path(scratch, cap)) return scratch;
    return NULL;
}

static bool lr_write_atomic(const char *dst_path, const void *bytes, size_t len,
                            char *err, size_t err_cap) {
    if (!dst_path || !dst_path[0] || (!bytes && len > 0u)) {
        snprintf(err, err_cap, "invalid path or buffer");
        return false;
    }
    char tmp[ED_LIGHT_PATH_CAP + 32u];
    int n = snprintf(tmp, sizeof(tmp), "%s.tmp.XXXXXX", dst_path);
    if (n <= 0 || (size_t)n >= sizeof(tmp)) {
        snprintf(err, err_cap, "path too long");
        return false;
    }
    int fd = mkstemp(tmp);
    if (fd < 0) {
        snprintf(err, err_cap, "mkstemp: %s", strerror(errno));
        return false;
    }

    const uint8_t *p = (const uint8_t *)bytes;
    size_t rem = len;
    while (rem > 0u) {
        ssize_t w = write(fd, p, rem);
        if (w < 0) {
            if (errno == EINTR) continue;
            snprintf(err, err_cap, "write: %s", strerror(errno));
            close(fd);
            unlink(tmp);
            return false;
        }
        p   += (size_t)w;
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
        snprintf(err, err_cap, "close: %s", strerror(errno));
        unlink(tmp);
        return false;
    }
    if (rename(tmp, dst_path) != 0) {
        snprintf(err, err_cap, "rename: %s", strerror(errno));
        unlink(tmp);
        return false;
    }
    return true;
}

static float lr_json_f32(NSDictionary *d, NSString *key, float fallback) {
    id v = d[key];
    if ([v isKindOfClass:[NSNumber class]]) {
        return lr_fin([(NSNumber *)v floatValue], fallback);
    }
    return fallback;
}

static bool lr_json_bool(NSDictionary *d, NSString *key, bool fallback) {
    id v = d[key];
    if ([v isKindOfClass:[NSNumber class]]) {
        return [(NSNumber *)v boolValue] ? true : false;
    }
    return fallback;
}

static void lr_json_vec3(NSDictionary *d, NSString *key, float out[3], const float fb[3]) {
    out[0] = fb[0]; out[1] = fb[1]; out[2] = fb[2];
    id v = d[key];
    if ([v isKindOfClass:[NSArray class]]) {
        NSArray *a = (NSArray *)v;
        for (NSUInteger i = 0; i < 3u && i < a.count; ++i) {
            if ([a[i] isKindOfClass:[NSNumber class]]) {
                out[i] = lr_fin([(NSNumber *)a[i] floatValue], fb[i]);
            }
        }
    }
}

static EdLightPulseMode lr_parse_pulse(id v) {
    if ([v isKindOfClass:[NSString class]]) {
        const char *s = [(NSString *)v UTF8String];
        if (s) {
            for (uint32_t i = 0u; i < (uint32_t)ED_LIGHT_PULSE_COUNT; ++i) {
                if (strcmp(s, kPulseNames[i]) == 0) return (EdLightPulseMode)i;
            }
        }
    } else if ([v isKindOfClass:[NSNumber class]]) {
        int iv = [(NSNumber *)v intValue];
        if (iv >= 0 && iv < (int)ED_LIGHT_PULSE_COUNT) return (EdLightPulseMode)iv;
    }
    return ED_LIGHT_PULSE_STEADY;
}

bool ed_light_rig_save(EdLightRig *rig, const char *path_or_null) {
    if (!rig) return false;
    char scratch[ED_LIGHT_PATH_CAP];
    const char *path = lr_resolve_path(rig, path_or_null, scratch, sizeof(scratch));
    if (!path) {
        lr_set_status(rig, true, "No save path available");
        return false;
    }

    @autoreleasepool {
        NSString *nsPath = [NSString stringWithUTF8String:path];
        if (!nsPath) {
            lr_set_status(rig, true, "Invalid UTF-8 path");
            return false;
        }
        NSString *dir = [nsPath stringByDeletingLastPathComponent];
        if (dir.length > 0) {
            NSError *mkErr = nil;
            if (![[NSFileManager defaultManager] createDirectoryAtPath:dir
                                           withIntermediateDirectories:YES
                                                            attributes:nil
                                                                 error:&mkErr]) {
                char msg[ED_LIGHT_STATUS_CAP];
                snprintf(msg, sizeof(msg), "mkdir failed: %s",
                         mkErr.localizedDescription.UTF8String ?: "error");
                lr_set_status(rig, true, msg);
                return false;
            }
        }

        uint32_t n = rig->count > ED_LIGHT_RIG_MAX_LIGHTS ? ED_LIGHT_RIG_MAX_LIGHTS : rig->count;
        NSMutableArray *arr = [NSMutableArray arrayWithCapacity:n];
        for (uint32_t i = 0u; i < n; ++i) {
            EdSceneLight lt = rig->lights[i];
            lr_sanitize_scene_light(&lt, i + 1u);
            NSString *nm = [NSString stringWithUTF8String:lt.name] ?: @"Light";
            NSString *pm = [NSString stringWithUTF8String:ed_light_pulse_name(lt.pulse_mode)];
            [arr addObject:@{
                @"name":        nm,
                @"pos":         @[ @(lt.pos[0]), @(lt.pos[1]), @(lt.pos[2]) ],
                @"color":       @[ @(lt.color[0]), @(lt.color[1]), @(lt.color[2]) ],
                @"kelvin":      @(lt.kelvin),
                @"intensity":   @(lt.intensity),
                @"radius_m":    @(lt.radius_m),
                @"flicker_amp": @(lt.flicker_amp),
                @"flicker_hz":  @(lt.flicker_hz),
                @"pulse_mode":  pm,
                @"seed":        @(lt.seed),
                @"enabled":     @(lt.enabled ? YES : NO),
                @"cast_halo":   @(lt.cast_halo ? YES : NO)
            }];
        }

        static NSString *const kSlotKeys[ED_STUDIO_SLOT_COUNT] = { @"key", @"fill", @"rim" };
        NSMutableDictionary *lamps = [NSMutableDictionary dictionaryWithCapacity:3];
        for (uint32_t i = 0u; i < (uint32_t)ED_STUDIO_SLOT_COUNT; ++i) {
            EdStudioLight sl = rig->studio.lamps[i];
            lr_sanitize_studio_light(&sl);
            lamps[kSlotKeys[i]] = @{
                @"azimuth_deg":   @(sl.azimuth_deg),
                @"elevation_deg": @(sl.elevation_deg),
                @"kelvin":        @(sl.kelvin),
                @"intensity":     @(sl.intensity),
                @"color":         @[ @(sl.color[0]), @(sl.color[1]), @(sl.color[2]) ],
                @"enabled":       @(sl.enabled ? YES : NO)
            };
        }

        NSDictionary *studio = @{
            @"enabled":   @(rig->studio.enabled ? YES : NO),
            @"preset":    @((uint32_t)rig->studio.active_preset),
            @"orbit_deg": @(lr_wrap_deg(rig->studio.orbit_deg)),
            @"radius_m":  @(lr_clampf(lr_fin(rig->studio.radius_m, ED_STUDIO_RADIUS_DEFAULT_M),
                                      ED_STUDIO_RADIUS_MIN_M, ED_STUDIO_RADIUS_MAX_M)),
            @"lamps":     lamps
        };

        NSDictionary *root = @{
            @"schema":           @(ED_LIGHT_RIG_SCHEMA),
            @"enabled":          @(rig->enabled ? YES : NO),
            @"master_intensity": @(lr_clampf(lr_fin(rig->master_intensity, 1.0f), 0.0f, 4.0f)),
            @"lights":           arr,
            @"studio":           studio
        };

        NSError *jErr = nil;
        NSJSONWritingOptions opts = NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys;
        NSData *data = [NSJSONSerialization dataWithJSONObject:root options:opts error:&jErr];
        if (!data) {
            lr_set_status(rig, true, "JSON encode failed");
            return false;
        }

        char err[128] = {0};
        if (!lr_write_atomic(nsPath.fileSystemRepresentation, data.bytes, data.length,
                             err, sizeof(err))) {
            lr_set_status(rig, true, err);
            return false;
        }

        if (path_or_null && path_or_null[0] != '\0') {
            snprintf(rig->file_path, sizeof(rig->file_path), "%s", path_or_null);
        }
        rig->dirty = false;
        char ok[ED_LIGHT_STATUS_CAP];
        snprintf(ok, sizeof(ok), "Saved %u lights -> %s", n, path);
        lr_set_status(rig, false, ok);
        return true;
    }
}

bool ed_light_rig_load(EdLightRig *rig, const char *path_or_null) {
    if (!rig) return false;
    char scratch[ED_LIGHT_PATH_CAP];
    const char *path = lr_resolve_path(rig, path_or_null, scratch, sizeof(scratch));
    if (!path) {
        lr_set_status(rig, true, "No load path available");
        return false;
    }

    @autoreleasepool {
        NSString *nsPath = [NSString stringWithUTF8String:path];
        if (!nsPath) {
            lr_set_status(rig, true, "Invalid UTF-8 path");
            return false;
        }
        NSData *data = [NSData dataWithContentsOfFile:nsPath];
        if (!data) {
            char msg[ED_LIGHT_STATUS_CAP];
            snprintf(msg, sizeof(msg), "Not found: %s", path);
            lr_set_status(rig, true, msg);
            return false;
        }

        NSError *jErr = nil;
        id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&jErr];
        if (![obj isKindOfClass:[NSDictionary class]]) {
            lr_set_status(rig, true, "Invalid lights.json root object");
            return false;
        }
        NSDictionary *root = (NSDictionary *)obj;

        EdLightRig tmp = *rig;
        memset(tmp.lights, 0, sizeof(tmp.lights));
        tmp.count            = 0u;
        tmp.selected         = -1;
        tmp.enabled          = lr_json_bool(root, @"enabled", true);
        tmp.master_intensity = lr_clampf(lr_json_f32(root, @"master_intensity", 1.0f), 0.0f, 4.0f);

        id lightsObj = root[@"lights"];
        if ([lightsObj isKindOfClass:[NSArray class]]) {
            NSArray *arr = (NSArray *)lightsObj;
            static const float kZero3[3] = { 0.0f, 2.0f, 0.0f };
            for (id item in arr) {
                if (tmp.count >= ED_LIGHT_RIG_MAX_LIGHTS) break;
                if (![item isKindOfClass:[NSDictionary class]]) continue;
                NSDictionary *d = (NSDictionary *)item;
                EdSceneLight *lt = &tmp.lights[tmp.count];
                memset(lt, 0, sizeof(*lt));

                id nm = d[@"name"];
                if ([nm isKindOfClass:[NSString class]] && [(NSString *)nm UTF8String]) {
                    snprintf(lt->name, sizeof(lt->name), "%s", [(NSString *)nm UTF8String]);
                } else {
                    snprintf(lt->name, sizeof(lt->name), "Light %u", tmp.count + 1u);
                }

                lt->kelvin = lr_clampf(lr_json_f32(d, @"kelvin", ED_LIGHT_KELVIN_DEFAULT),
                                       ED_LIGHT_KELVIN_MIN, ED_LIGHT_KELVIN_MAX);
                float def_rgb[3];
                ed_light_kelvin_to_rgb(lt->kelvin, def_rgb);
                lr_json_vec3(d, @"pos", lt->pos, kZero3);
                lr_json_vec3(d, @"color", lt->color, def_rgb);

                lt->intensity   = lr_json_f32(d, @"intensity", 18.0f);
                lt->radius_m    = lr_json_f32(d, @"radius_m", 11.0f);
                lt->flicker_amp = lr_json_f32(d, @"flicker_amp", 0.0f);
                lt->flicker_hz  = lr_json_f32(d, @"flicker_hz", 4.0f);
                lt->pulse_mode  = lr_parse_pulse(d[@"pulse_mode"]);
                id sd = d[@"seed"];
                lt->seed        = [sd isKindOfClass:[NSNumber class]]
                    ? [(NSNumber *)sd unsignedIntValue] : (tmp.count + 1u);
                lt->enabled     = lr_json_bool(d, @"enabled", true);
                lt->cast_halo   = lr_json_bool(d, @"cast_halo", true);
                lr_sanitize_scene_light(lt, tmp.count + 1u);
                tmp.count += 1u;
            }
        }
        if (tmp.count > 0u) tmp.selected = 0;

        id stObj = root[@"studio"];
        if ([stObj isKindOfClass:[NSDictionary class]]) {
            NSDictionary *sd = (NSDictionary *)stObj;
            uint32_t pr = (uint32_t)lr_clampf(lr_json_f32(sd, @"preset", 0.0f),
                                              0.0f, (float)(ED_STUDIO_PRESET_COUNT - 1u));
            ed_light_rig_apply_studio_preset(&tmp, (EdStudioPresetId)pr);
            tmp.studio.enabled   = lr_json_bool(sd, @"enabled", true);
            tmp.studio.orbit_deg = lr_wrap_deg(lr_json_f32(sd, @"orbit_deg", 0.0f));
            tmp.studio.radius_m  = lr_clampf(lr_json_f32(sd, @"radius_m", ED_STUDIO_RADIUS_DEFAULT_M),
                                             ED_STUDIO_RADIUS_MIN_M, ED_STUDIO_RADIUS_MAX_M);

            id lampsObj = sd[@"lamps"];
            if ([lampsObj isKindOfClass:[NSDictionary class]]) {
                NSDictionary *ld = (NSDictionary *)lampsObj;
                static NSString *const kSlotKeys[ED_STUDIO_SLOT_COUNT] = { @"key", @"fill", @"rim" };
                for (uint32_t i = 0u; i < (uint32_t)ED_STUDIO_SLOT_COUNT; ++i) {
                    id lo = ld[kSlotKeys[i]];
                    if (![lo isKindOfClass:[NSDictionary class]]) continue;
                    NSDictionary *item = (NSDictionary *)lo;
                    EdStudioLight *sl = &tmp.studio.lamps[i];
                    sl->azimuth_deg   = lr_json_f32(item, @"azimuth_deg", sl->azimuth_deg);
                    sl->elevation_deg = lr_json_f32(item, @"elevation_deg", sl->elevation_deg);
                    sl->kelvin        = lr_json_f32(item, @"kelvin", sl->kelvin);
                    sl->intensity     = lr_json_f32(item, @"intensity", sl->intensity);
                    float def_rgb[3]  = { sl->color[0], sl->color[1], sl->color[2] };
                    lr_json_vec3(item, @"color", sl->color, def_rgb);
                    sl->enabled       = lr_json_bool(item, @"enabled", sl->enabled);
                    lr_sanitize_studio_light(sl);
                }
            }
        }

        if (path_or_null && path_or_null[0] != '\0') {
            snprintf(tmp.file_path, sizeof(tmp.file_path), "%s", path_or_null);
        }
        tmp.dirty = false;
        *rig = tmp;

        char ok[ED_LIGHT_STATUS_CAP];
        snprintf(ok, sizeof(ok), "Loaded %u lights <- %s", rig->count, path);
        lr_set_status(rig, false, ok);
        return true;
    }
}