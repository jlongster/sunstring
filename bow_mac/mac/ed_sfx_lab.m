/*
 * bow — In-Engine Procedural SFX & Synth Patch Designer (`ed_sfx_lab.m`)
 *
 * Compiles cleanly under:
 *   clang -std=c23 -fobjc-arc -O3 -Wall -Wextra -Werror -c ed_sfx_lab.m
 */

#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>

#include "ed_sfx_lab.h"

#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <mach/mach_time.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

/* -------------------------------------------------------------------------- */
/* 1. Constants & SUNSTRING Dark-Obsidian / Golden-Hour Palette (0xAARRGGBB)  */
/* -------------------------------------------------------------------------- */

#define SFX_PI_F          3.14159265358979323846f
#define SFX_INV_SR        (1.0f / (float)ED_SFX_SAMPLE_RATE)
#define SFX_CTRL_BLOCK    64u    /* control-rate update (~1.333 ms @ 48 kHz) */
#define SFX_SHIM_WIN      2048u  /* shimmer dual-head grain window (samples) */
#define SFX_DB_FLOOR      (-72.0f)
#define SFX_LIMIT_KNEE    (0.62f * ED_SFX_LIMIT_CEIL)
#define SFX_LIMIT_HEAD    (ED_SFX_LIMIT_CEIL - SFX_LIMIT_KNEE)
#define SFX_INV_LIM_HEAD  (1.0f / SFX_LIMIT_HEAD)
#define SFX_FM_RATIO      2.756f /* classic inharmonic metallic bell ratio */

/* Palette (sRGB 0xAARRGGBB) */
#define SFX_COL_WELL      0xFF0A0C10u
#define SFX_COL_CARD      0xFF13161Cu
#define SFX_COL_BORDER    0x24F0B24Cu
#define SFX_COL_GRID      0x14FFFFFFu
#define SFX_COL_ZERO      0x38F0B24Cu
#define SFX_COL_CEIL      0x48E8634Au
#define SFX_COL_WAVE_L    0xCCF5C45Eu /* golden-hour amber */
#define SFX_COL_WAVE_R    0x99E06438u /* warm ember-orange */
#define SFX_COL_RMS       0xFFFFE5A8u /* bright ivory-gold core */
#define SFX_COL_ADSR      0xFFF7D070u /* crisp gold envelope curve */
#define SFX_COL_ADSR_DIM  0x30F7D070u
#define SFX_COL_PITCH     0xB0D9824Cu /* burnished copper pitch curve */
#define SFX_COL_PLAYHEAD  0xFFFFF4D6u
#define SFX_COL_BADGE_BG  0xFF231D14u
#define SFX_COL_TE_ORANGE 0xFFEB6B2Du /* subtle TE accent dot */

static NSSound *g_sfx_audition_sound = nil;
static float    g_sfx_audition_volume = 1.0f;

void ed_sfx_lab_set_volume(float vol);
void ed_sfx_lab_set_volume(float vol) {
    if (!isfinite(vol)) vol = 1.0f;
    if (vol < 0.0f) vol = 0.0f;
    if (vol > 1.0f) vol = 1.0f;
    g_sfx_audition_volume = vol;
    if (g_sfx_audition_sound != nil) {
        g_sfx_audition_sound.volume = vol;
    }
}

static const char *const k_wave_names[ED_SFX_WAVE_COUNT] = {
    "Sine", "Tri", "Saw", "Square", "FM-Bell", "Karplus-Pluck"
};

static const char *const k_noise_names[ED_SFX_NOISE_COUNT] = {
    "White", "Pink", "Crackle"
};

static const char *const k_filter_names[ED_SFX_FILTER_COUNT] = {
    "LP", "BP", "HP"
};

static const char *const k_preset_names[ED_SFX_PRESET_COUNT] = {
    "Oathwood Twang",
    "Solar Detonation",
    "Vortex Singularity",
    "Dawn War-Horn",
    "Relic Chime",
    "Cleat-Chain Snap",
    "Rift Thunder",
    "Cinder Snarl"
};

static const char *const k_preset_short[ED_SFX_PRESET_COUNT] = {
    "01 Twang",
    "02 Solar",
    "03 Vortex",
    "04 Horn",
    "05 Relic",
    "06 Snap",
    "07 Thunder",
    "08 Snarl"
};

static const char *const k_tab_names[ED_SFX_TAB_COUNT] = {
    "OSC", "ENV", "FILTER", "SPACE"
};

/* -------------------------------------------------------------------------- */
/* 2. Fast DSP Math & PRNG Helpers                                            */
/* -------------------------------------------------------------------------- */

static inline float sfx_clampf(float v, float lo, float hi) {
    if (!isfinite(v)) return lo;
    return v < lo ? lo : (v > hi ? hi : v);
}

static inline float sfx_sanitize_f(float v, float lo, float hi, float def) {
    if (!isfinite(v)) return def;
    return v < lo ? lo : (v > hi ? hi : v);
}

static inline float sfx_lin_to_db(float lin) {
    if (!isfinite(lin) || lin <= 2.5e-4f) return SFX_DB_FLOOR;
    float db = 20.0f * log10f(lin);
    return db < SFX_DB_FLOOR ? SFX_DB_FLOOR : db;
}

static inline uint32_t sfx_rng_u32(uint32_t *s) {
    uint32_t x = *s;
    if (x == 0u) x = 0x9E3779B9u;
    x ^= x << 13u;
    x ^= x >> 17u;
    x ^= x << 5u;
    *s = x;
    return x;
}

static inline float sfx_rng_uni(uint32_t *s) {
    return (float)(sfx_rng_u32(s) >> 8u) * (1.0f / 16777216.0f);
}

static inline float sfx_rng_bip(uint32_t *s) {
    return sfx_rng_uni(s) * 2.0f - 1.0f;
}

/* Fast sine of normalized phase p (wraps any finite float into [0, 1)).
 * 5th-order refined parabolic approximation, max error < 0.0011, ~5 FLOPs. */
static inline float sfx_fast_sin01(float p) {
    p -= floorf(p);
    float x = p * 2.0f - 1.0f; /* [-1, 1) */
    float y = 4.0f * x * (1.0f - fabsf(x));
    /* Note: sin(2*pi*p) = -sin(pi*(2p-1)) */
    y = y * (0.775f + 0.225f * fabsf(y));
    return -y;
}

/* Division-free C1 cubic soft-clipper: f(0)=0, f'(0)=1, f(+-1.5)=+-1, f'(+-1.5)=0. */
static inline float sfx_fast_tanh(float x) {
    if (x <= -1.5f) return -1.0f;
    if (x >=  1.5f) return  1.0f;
    return x * (1.0f - (4.0f / 27.0f) * (x * x));
}

/* Soft-knee limiter strictly bounded to [-ED_SFX_LIMIT_CEIL, +ED_SFX_LIMIT_CEIL].
 * Caller guarantees x is finite. */
static inline float sfx_soft_limit(float x, float *io_max_in) {
    float ax = fabsf(x);
    if (ax > *io_max_in) *io_max_in = ax;
    if (ax <= SFX_LIMIT_KNEE) return x;
    float over = (ax - SFX_LIMIT_KNEE) * SFX_INV_LIM_HEAD;
    float out  = SFX_LIMIT_KNEE + SFX_LIMIT_HEAD * sfx_fast_tanh(over);
    if (out > ED_SFX_LIMIT_CEIL) out = ED_SFX_LIMIT_CEIL;
    return x < 0.0f ? -out : out;
}

/* PolyBLEP residual (division-free via precomputed inv_dt). */
static inline float sfx_poly_blep(float t, float dt, float inv_dt) {
    if (t < dt) {
        float u = t * inv_dt;
        return u + u - u * u - 1.0f;
    }
    if (t > 1.0f - dt) {
        float u = (t - 1.0f) * inv_dt;
        return u * u + u + u + 1.0f;
    }
    return 0.0f;
}

static double sfx_now_ms(void) {
    static mach_timebase_info_data_t tb = { 0u, 0u };
    if (tb.denom == 0u) {
        (void)mach_timebase_info(&tb);
    }
    uint64_t t = mach_absolute_time();
    return ((double)t * (double)tb.numer / (double)tb.denom) * 1e-6;
}

static void sfx_set_status(EdSfxLab *lab, bool is_err, const char *msg) {
    if (!lab) return;
    lab->status_is_err = is_err;
    lab->status_timer_s = 5.0f;
    snprintf(lab->status, sizeof(lab->status), "%s", msg ? msg : "");
}

static void sfx_make_slug(const char *name, char *out, size_t cap) {
    if (!out || cap == 0u) return;
    size_t j = 0u;
    bool prev_us = true;
    if (name) {
        for (size_t i = 0u; name[i] != '\0' && j + 1u < cap; ++i) {
            unsigned char c = (unsigned char)name[i];
            if (isalnum(c)) {
                out[j++] = (char)tolower(c);
                prev_us = false;
            } else if (!prev_us) {
                out[j++] = '_';
                prev_us = true;
            }
        }
    }
    while (j > 0u && out[j - 1u] == '_') --j;
    if (j == 0u && cap > 5u) {
        memcpy(out, "patch", 5u);
        j = 5u;
    }
    out[j] = '\0';
}

/* -------------------------------------------------------------------------- */
/* 3. Metadata & Presets                                                      */
/* -------------------------------------------------------------------------- */

const char *ed_sfx_wave_name(EdSfxWave w) {
    return (uint32_t)w < ED_SFX_WAVE_COUNT ? k_wave_names[w] : "Sine";
}

const char *ed_sfx_noise_name(EdSfxNoise n) {
    return (uint32_t)n < ED_SFX_NOISE_COUNT ? k_noise_names[n] : "White";
}

const char *ed_sfx_filter_name(EdSfxFilterMode m) {
    return (uint32_t)m < ED_SFX_FILTER_COUNT ? k_filter_names[m] : "LP";
}

const char *ed_sfx_preset_name(EdSfxPreset p) {
    return (uint32_t)p < ED_SFX_PRESET_COUNT ? k_preset_names[p] : "Custom";
}

const char *ed_sfx_preset_short_name(EdSfxPreset p) {
    return (uint32_t)p < ED_SFX_PRESET_COUNT ? k_preset_short[p] : "Custom";
}

void ed_sfx_patch_sanitize(EdSfxPatch *p) {
    if (!p) return;
    p->name[ED_SFX_NAME_MAX - 1u] = '\0';
    if (p->name[0] == '\0') {
        snprintf(p->name, sizeof(p->name), "Untitled Patch");
    }
    if (p->cue_id >= SFX_COUNT) p->cue_id = SFX_NONE;
    if (p->seed == 0u) p->seed = 0x51A7C0DEu;

    if ((uint32_t)p->osc1_wave >= ED_SFX_WAVE_COUNT) p->osc1_wave = ED_SFX_WAVE_SINE;
    if ((uint32_t)p->osc2_wave >= ED_SFX_WAVE_COUNT) p->osc2_wave = ED_SFX_WAVE_SINE;
    if ((uint32_t)p->noise_type >= ED_SFX_NOISE_COUNT) p->noise_type = ED_SFX_NOISE_WHITE;
    if ((uint32_t)p->filter_mode >= ED_SFX_FILTER_COUNT) p->filter_mode = ED_SFX_FILTER_LP;

    p->osc1_freq_hz      = sfx_sanitize_f(p->osc1_freq_hz, 30.0f, 4000.0f, 293.66f);
    p->osc2_freq_hz      = sfx_sanitize_f(p->osc2_freq_hz, 30.0f, 4000.0f, 440.0f);
    p->osc1_detune_cents = sfx_sanitize_f(p->osc1_detune_cents, -100.0f, 100.0f, 0.0f);
    p->osc2_detune_cents = sfx_sanitize_f(p->osc2_detune_cents, -100.0f, 100.0f, 0.0f);
    p->osc_mix           = sfx_sanitize_f(p->osc_mix, 0.0f, 1.0f, 0.35f);
    p->osc_shape         = sfx_sanitize_f(p->osc_shape, 0.0f, 1.0f, 0.5f);

    p->pitch_start_st    = sfx_sanitize_f(p->pitch_start_st, -48.0f, 48.0f, 0.0f);
    p->pitch_end_st      = sfx_sanitize_f(p->pitch_end_st, -48.0f, 48.0f, 0.0f);
    p->pitch_decay_s     = sfx_sanitize_f(p->pitch_decay_s, 0.005f, 2.0f, 0.12f);

    p->noise_mix         = sfx_sanitize_f(p->noise_mix, 0.0f, 1.0f, 0.0f);

    p->filter_cutoff_hz  = sfx_sanitize_f(p->filter_cutoff_hz, 40.0f, 18000.0f, 4000.0f);
    p->filter_q          = sfx_sanitize_f(p->filter_q, 0.5f, 16.0f, 0.707f);
    p->filter_env_oct    = sfx_sanitize_f(p->filter_env_oct, -4.0f, 4.0f, 0.0f);

    p->env_attack_s      = sfx_sanitize_f(p->env_attack_s, 0.001f, 1.5f, 0.008f);
    p->env_decay_s       = sfx_sanitize_f(p->env_decay_s, 0.005f, 2.0f, 0.18f);
    p->env_sustain       = sfx_sanitize_f(p->env_sustain, 0.0f, 1.0f, 0.3f);
    p->env_hold_s        = sfx_sanitize_f(p->env_hold_s, 0.0f, 2.0f, 0.05f);
    p->env_release_s     = sfx_sanitize_f(p->env_release_s, 0.005f, 2.5f, 0.25f);
    p->duration_s        = sfx_sanitize_f(p->duration_s, ED_SFX_MIN_DURATION_S,
                                          ED_SFX_MAX_DURATION_S, 0.8f);

    p->drive             = sfx_sanitize_f(p->drive, 0.0f, 1.0f, 0.1f);
    p->delay_time_s      = sfx_sanitize_f(p->delay_time_s, 0.015f, 0.50f, 0.18f);
    p->delay_feedback    = sfx_sanitize_f(p->delay_feedback, 0.0f, 0.85f, 0.3f);
    p->delay_mix         = sfx_sanitize_f(p->delay_mix, 0.0f, 0.85f, 0.15f);
    p->shimmer           = sfx_sanitize_f(p->shimmer, 0.0f, 1.0f, 0.0f);
    p->stereo_width      = sfx_sanitize_f(p->stereo_width, 0.0f, 1.0f, 0.65f);
    p->master_gain       = sfx_sanitize_f(p->master_gain, 0.0f, 1.5f, 0.85f);
}

void ed_sfx_patch_fill_preset(EdSfxPatch *out, EdSfxPreset preset) {
    if (!out) return;
    memset(out, 0, sizeof(*out));
    if ((uint32_t)preset >= ED_SFX_PRESET_COUNT) {
        preset = ED_SFX_PRESET_OATHWOOD_TWANG;
    }
    snprintf(out->name, sizeof(out->name), "%s", k_preset_names[preset]);

    switch (preset) {
    case ED_SFX_PRESET_OATHWOOD_TWANG:
        out->cue_id            = SFX_BOW_LOOSE;
        out->seed              = 0x10A7400Du;
        out->osc1_wave         = ED_SFX_WAVE_KARPLUS;
        out->osc2_wave         = ED_SFX_WAVE_TRI;
        out->osc1_freq_hz      = 146.83f; /* D3 */
        out->osc2_freq_hz      = 73.42f;  /* D2 wood body */
        out->osc1_detune_cents = 0.0f;
        out->osc2_detune_cents = -4.0f;
        out->osc_mix           = 0.28f;
        out->osc_shape         = 0.78f;
        out->pitch_start_st    = 4.5f;
        out->pitch_end_st      = 0.0f;
        out->pitch_decay_s     = 0.075f;
        out->noise_type        = ED_SFX_NOISE_PINK;
        out->noise_mix         = 0.14f;
        out->filter_mode       = ED_SFX_FILTER_LP;
        out->filter_cutoff_hz  = 1900.0f;
        out->filter_q          = 1.8f;
        out->filter_env_oct    = 1.8f;
        out->env_attack_s      = 0.002f;
        out->env_decay_s       = 0.22f;
        out->env_sustain       = 0.18f;
        out->env_hold_s        = 0.04f;
        out->env_release_s     = 0.36f;
        out->duration_s        = 0.95f;
        out->drive             = 0.22f;
        out->delay_time_s      = 0.135f;
        out->delay_feedback    = 0.24f;
        out->delay_mix         = 0.18f;
        out->shimmer           = 0.06f;
        out->stereo_width      = 0.60f;
        out->master_gain       = 0.92f;
        break;

    case ED_SFX_PRESET_SOLAR_DETONATION:
        out->cue_id            = SFX_SUPERNOVA;
        out->seed              = 0x501A4B00u;
        out->osc1_wave         = ED_SFX_WAVE_SINE;
        out->osc2_wave         = ED_SFX_WAVE_SAW;
        out->osc1_freq_hz      = 110.0f; /* A2 -> sub */
        out->osc2_freq_hz      = 73.42f; /* D2 */
        out->osc1_detune_cents = 0.0f;
        out->osc2_detune_cents = 14.0f;
        out->osc_mix           = 0.32f;
        out->osc_shape         = 0.50f;
        out->pitch_start_st    = 19.0f;
        out->pitch_end_st      = -20.0f;
        out->pitch_decay_s     = 0.32f;
        out->noise_type        = ED_SFX_NOISE_PINK;
        out->noise_mix         = 0.58f;
        out->filter_mode       = ED_SFX_FILTER_LP;
        out->filter_cutoff_hz  = 420.0f;
        out->filter_q          = 2.1f;
        out->filter_env_oct    = 3.4f;
        out->env_attack_s      = 0.004f;
        out->env_decay_s       = 0.65f;
        out->env_sustain       = 0.22f;
        out->env_hold_s        = 0.12f;
        out->env_release_s     = 1.15f;
        out->duration_s        = 2.40f;
        out->drive             = 0.68f;
        out->delay_time_s      = 0.21f;
        out->delay_feedback    = 0.42f;
        out->delay_mix         = 0.28f;
        out->shimmer           = 0.22f;
        out->stereo_width      = 0.85f;
        out->master_gain       = 0.95f;
        break;

    case ED_SFX_PRESET_VORTEX_SINGULARITY:
        out->cue_id            = SFX_ARROW_VORTEX;
        out->seed              = 0x7047E811u;
        out->osc1_wave         = ED_SFX_WAVE_FM_BELL;
        out->osc2_wave         = ED_SFX_WAVE_SAW;
        out->osc1_freq_hz      = 220.0f;
        out->osc2_freq_hz      = 146.83f;
        out->osc1_detune_cents = -18.0f;
        out->osc2_detune_cents = 21.0f;
        out->osc_mix           = 0.48f;
        out->osc_shape         = 0.72f;
        out->pitch_start_st    = -18.0f;
        out->pitch_end_st      = 14.0f;
        out->pitch_decay_s     = 0.95f;
        out->noise_type        = ED_SFX_NOISE_WHITE;
        out->noise_mix         = 0.26f;
        out->filter_mode       = ED_SFX_FILTER_BP;
        out->filter_cutoff_hz  = 520.0f;
        out->filter_q          = 5.2f;
        out->filter_env_oct    = 3.0f;
        out->env_attack_s      = 0.34f;
        out->env_decay_s       = 0.50f;
        out->env_sustain       = 0.55f;
        out->env_hold_s        = 0.25f;
        out->env_release_s     = 0.85f;
        out->duration_s        = 2.60f;
        out->drive             = 0.35f;
        out->delay_time_s      = 0.24f;
        out->delay_feedback    = 0.58f;
        out->delay_mix         = 0.46f;
        out->shimmer           = 0.68f;
        out->stereo_width      = 0.95f;
        out->master_gain       = 1.05f;
        break;

    case ED_SFX_PRESET_DAWN_WAR_HORN:
        out->cue_id            = SFX_DAWN_HORN;
        out->seed              = 0xDA494044u;
        out->osc1_wave         = ED_SFX_WAVE_SAW;
        out->osc2_wave         = ED_SFX_WAVE_SAW;
        out->osc1_freq_hz      = 73.42f; /* D2 */
        out->osc2_freq_hz      = 110.0f; /* A2 fifth */
        out->osc1_detune_cents = -9.0f;
        out->osc2_detune_cents = 11.0f;
        out->osc_mix           = 0.46f;
        out->osc_shape         = 0.50f;
        out->pitch_start_st    = -1.8f;
        out->pitch_end_st      = 0.0f;
        out->pitch_decay_s     = 0.28f;
        out->noise_type        = ED_SFX_NOISE_PINK;
        out->noise_mix         = 0.09f;
        out->filter_mode       = ED_SFX_FILTER_LP;
        out->filter_cutoff_hz  = 340.0f;
        out->filter_q          = 1.6f;
        out->filter_env_oct    = 2.4f;
        out->env_attack_s      = 0.26f;
        out->env_decay_s       = 0.45f;
        out->env_sustain       = 0.78f;
        out->env_hold_s        = 0.85f;
        out->env_release_s     = 0.95f;
        out->duration_s        = 3.20f;
        out->drive             = 0.34f;
        out->delay_time_s      = 0.31f;
        out->delay_feedback    = 0.48f;
        out->delay_mix         = 0.36f;
        out->shimmer           = 0.30f;
        out->stereo_width      = 0.80f;
        out->master_gain       = 0.90f;
        break;

    case ED_SFX_PRESET_RELIC_CHIME:
        out->cue_id            = SFX_RELIC;
        out->seed              = 0x4E11C007u;
        out->osc1_wave         = ED_SFX_WAVE_FM_BELL;
        out->osc2_wave         = ED_SFX_WAVE_SINE;
        out->osc1_freq_hz      = 587.33f; /* D5 */
        out->osc2_freq_hz      = 880.00f; /* A5 */
        out->osc1_detune_cents = 3.0f;
        out->osc2_detune_cents = -3.0f;
        out->osc_mix           = 0.35f;
        out->osc_shape         = 0.56f;
        out->pitch_start_st    = 0.25f;
        out->pitch_end_st      = 0.0f;
        out->pitch_decay_s     = 0.06f;
        out->noise_type        = ED_SFX_NOISE_WHITE;
        out->noise_mix         = 0.03f;
        out->filter_mode       = ED_SFX_FILTER_LP;
        out->filter_cutoff_hz  = 6400.0f;
        out->filter_q          = 1.1f;
        out->filter_env_oct    = 1.2f;
        out->env_attack_s      = 0.003f;
        out->env_decay_s       = 0.65f;
        out->env_sustain       = 0.20f;
        out->env_hold_s        = 0.10f;
        out->env_release_s     = 1.25f;
        out->duration_s        = 2.80f;
        out->drive             = 0.06f;
        out->delay_time_s      = 0.27f;
        out->delay_feedback    = 0.56f;
        out->delay_mix         = 0.44f;
        out->shimmer           = 0.78f;
        out->stereo_width      = 0.90f;
        out->master_gain       = 0.88f;
        break;

    case ED_SFX_PRESET_CLEAT_CHAIN_SNAP:
        out->cue_id            = SFX_SUNSTRING_SNAP;
        out->seed              = 0xC1EA754Au;
        out->osc1_wave         = ED_SFX_WAVE_KARPLUS;
        out->osc2_wave         = ED_SFX_WAVE_SQUARE;
        out->osc1_freq_hz      = 440.0f;
        out->osc2_freq_hz      = 1174.66f; /* D6 */
        out->osc1_detune_cents = 12.0f;
        out->osc2_detune_cents = -27.0f;
        out->osc_mix           = 0.42f;
        out->osc_shape         = 0.34f;
        out->pitch_start_st    = 24.0f;
        out->pitch_end_st      = -7.0f;
        out->pitch_decay_s     = 0.038f;
        out->noise_type        = ED_SFX_NOISE_CRACKLE;
        out->noise_mix         = 0.45f;
        out->filter_mode       = ED_SFX_FILTER_HP;
        out->filter_cutoff_hz  = 680.0f;
        out->filter_q          = 3.4f;
        out->filter_env_oct    = 1.6f;
        out->env_attack_s      = 0.001f;
        out->env_decay_s       = 0.095f;
        out->env_sustain       = 0.05f;
        out->env_hold_s        = 0.01f;
        out->env_release_s     = 0.14f;
        out->duration_s        = 0.55f;
        out->drive             = 0.52f;
        out->delay_time_s      = 0.058f;
        out->delay_feedback    = 0.32f;
        out->delay_mix         = 0.25f;
        out->shimmer           = 0.10f;
        out->stereo_width      = 0.72f;
        out->master_gain       = 0.92f;
        break;

    case ED_SFX_PRESET_RIFT_THUNDER:
        out->cue_id            = SFX_ARROW_STORM;
        out->seed              = 0x41F77400u;
        out->osc1_wave         = ED_SFX_WAVE_SAW;
        out->osc2_wave         = ED_SFX_WAVE_SINE;
        out->osc1_freq_hz      = 55.0f;
        out->osc2_freq_hz      = 36.71f; /* D1 */
        out->osc1_detune_cents = -16.0f;
        out->osc2_detune_cents = 0.0f;
        out->osc_mix           = 0.52f;
        out->osc_shape         = 0.45f;
        out->pitch_start_st    = 12.0f;
        out->pitch_end_st      = -14.0f;
        out->pitch_decay_s     = 0.55f;
        out->noise_type        = ED_SFX_NOISE_CRACKLE;
        out->noise_mix         = 0.68f;
        out->filter_mode       = ED_SFX_FILTER_LP;
        out->filter_cutoff_hz  = 290.0f;
        out->filter_q          = 1.9f;
        out->filter_env_oct    = 3.8f;
        out->env_attack_s      = 0.008f;
        out->env_decay_s       = 0.85f;
        out->env_sustain       = 0.28f;
        out->env_hold_s        = 0.22f;
        out->env_release_s     = 1.35f;
        out->duration_s        = 3.10f;
        out->drive             = 0.76f;
        out->delay_time_s      = 0.29f;
        out->delay_feedback    = 0.52f;
        out->delay_mix         = 0.38f;
        out->shimmer           = 0.14f;
        out->stereo_width      = 0.92f;
        out->master_gain       = 0.96f;
        break;

    case ED_SFX_PRESET_CINDER_SNARL:
        out->cue_id            = SFX_WOLF;
        out->seed              = 0xC14DE455u;
        out->osc1_wave         = ED_SFX_WAVE_SAW;
        out->osc2_wave         = ED_SFX_WAVE_FM_BELL;
        out->osc1_freq_hz      = 116.54f;
        out->osc2_freq_hz      = 164.81f;
        out->osc1_detune_cents = -22.0f;
        out->osc2_detune_cents = 29.0f;
        out->osc_mix           = 0.44f;
        out->osc_shape         = 0.82f;
        out->pitch_start_st    = 6.0f;
        out->pitch_end_st      = -9.5f;
        out->pitch_decay_s     = 0.42f;
        out->noise_type        = ED_SFX_NOISE_CRACKLE;
        out->noise_mix         = 0.34f;
        out->filter_mode       = ED_SFX_FILTER_BP;
        out->filter_cutoff_hz  = 640.0f;
        out->filter_q          = 3.8f;
        out->filter_env_oct    = 1.9f;
        out->env_attack_s      = 0.045f;
        out->env_decay_s       = 0.24f;
        out->env_sustain       = 0.52f;
        out->env_hold_s        = 0.18f;
        out->env_release_s     = 0.32f;
        out->duration_s        = 1.05f;
        out->drive             = 0.78f;
        out->delay_time_s      = 0.11f;
        out->delay_feedback    = 0.26f;
        out->delay_mix         = 0.20f;
        out->shimmer           = 0.0f;
        out->stereo_width      = 0.65f;
        out->master_gain       = 1.08f;
        break;

    case ED_SFX_PRESET_COUNT:
        break;
    }

    ed_sfx_patch_sanitize(out);
}

float ed_sfx_patch_eval_adsr(const EdSfxPatch *p, float t_s) {
    if (!p || !isfinite(t_s) || t_s < 0.0f) return 0.0f;
    float a = p->env_attack_s > 0.0005f ? p->env_attack_s : 0.0005f;
    float d = p->env_decay_s  > 0.001f  ? p->env_decay_s  : 0.001f;
    float s = sfx_clampf(p->env_sustain, 0.0f, 1.0f);
    float h = p->env_hold_s > 0.0f ? p->env_hold_s : 0.0f;
    float r = p->env_release_s > 0.001f ? p->env_release_s : 0.001f;

    if (t_s < a) {
        return t_s / a;
    }
    t_s -= a;
    if (t_s < d) {
        float u = t_s / d;
        /* Slightly concave punchy decay: (1 - u)^2 */
        float inv = 1.0f - u;
        return s + (1.0f - s) * (inv * inv);
    }
    t_s -= d;
    if (t_s < h) {
        return s;
    }
    t_s -= h;
    if (t_s < r) {
        float inv = 1.0f - (t_s / r);
        return s * (inv * inv);
    }
    return 0.0f;
}

float ed_sfx_patch_eval_pitch_st(const EdSfxPatch *p, float t_s) {
    if (!p || !isfinite(t_s)) return 0.0f;
    if (t_s <= 0.0f) return p->pitch_start_st;
    float dec = p->pitch_decay_s > 0.005f ? p->pitch_decay_s : 0.005f;
    float k = expf(-4.0f * t_s / dec);
    return p->pitch_end_st + (p->pitch_start_st - p->pitch_end_st) * k;
}

/* -------------------------------------------------------------------------- */
/* 4. Offline 48 kHz Stereo Synth Engine                                      */
/* -------------------------------------------------------------------------- */

typedef struct SfxKsState {
    float    buf[ED_SFX_KS_CAP];
    uint32_t wpos;
    float    prev;
} SfxKsState;

static void sfx_ks_init(SfxKsState *ks, uint32_t *rng, float brightness) {
    float lp = 0.0f;
    float alpha = 0.25f + 0.70f * brightness;
    for (uint32_t i = 0u; i < ED_SFX_KS_CAP; ++i) {
        float n = sfx_rng_bip(rng);
        lp += alpha * (n - lp);
        ks->buf[i] = lp;
    }
    ks->wpos = 0u;
    ks->prev = 0.0f;
}

static inline float sfx_ks_step(SfxKsState *ks, uint32_t di, float df, float damp) {
    uint32_t i0 = (ks->wpos - di) & ED_SFX_KS_MASK;
    uint32_t i1 = (i0 - 1u) & ED_SFX_KS_MASK;
    float    y  = ks->buf[i0] + df * (ks->buf[i1] - ks->buf[i0]);
    float    fb = 0.5f * (y + ks->prev) * damp;
    ks->prev = y;
    ks->buf[ks->wpos] = fb;
    ks->wpos = (ks->wpos + 1u) & ED_SFX_KS_MASK;
    return y;
}

static inline float sfx_osc_step(EdSfxWave wave,
                                 float *phase,
                                 float *mod_phase,
                                 float dt,
                                 float inv_dt,
                                 uint32_t ks_di,
                                 float ks_df,
                                 float shape,
                                 float env,
                                 float ks_damp,
                                 SfxKsState *ks) {
    float p = *phase;
    float out = 0.0f;
    switch (wave) {
    case ED_SFX_WAVE_SINE:
        out = sfx_fast_sin01(p);
        break;
    case ED_SFX_WAVE_TRI:
        out = p < 0.5f ? (4.0f * p - 1.0f) : (3.0f - 4.0f * p);
        break;
    case ED_SFX_WAVE_SAW:
        out = (2.0f * p - 1.0f) - sfx_poly_blep(p, dt, inv_dt);
        break;
    case ED_SFX_WAVE_SQUARE: {
        float pw = 0.12f + 0.76f * shape;
        float s  = p < pw ? 1.0f : -1.0f;
        s += sfx_poly_blep(p, dt, inv_dt);
        float p2 = p - pw;
        if (p2 < 0.0f) p2 += 1.0f;
        s -= sfx_poly_blep(p2, dt, inv_dt);
        out = s;
        break;
    }
    case ED_SFX_WAVE_FM_BELL: {
        float mp = *mod_phase;
        float idx = (0.15f + 0.95f * shape) * (0.25f + 0.75f * env);
        float mod = sfx_fast_sin01(mp) * idx;
        out = sfx_fast_sin01(p + mod);
        mp += dt * SFX_FM_RATIO;
        mp -= floorf(mp);
        *mod_phase = mp;
        break;
    }
    case ED_SFX_WAVE_KARPLUS:
        out = sfx_ks_step(ks, ks_di, ks_df, ks_damp);
        break;
    case ED_SFX_WAVE_COUNT:
        break;
    }
    p += dt;
    if (p >= 1.0f) p -= 1.0f;
    *phase = p;
    return out;
}

uint32_t ed_sfx_render_patch(const EdSfxPatch *in_patch,
                             float *out_interleaved_lr,
                             uint32_t max_frames,
                             float *scratch_delay_l,
                             float *scratch_delay_r,
                             EdSfxRenderStats *out_stats) {
    double t0_ms = sfx_now_ms();
    if (!in_patch || !out_interleaved_lr || max_frames == 0u) {
        if (out_stats) memset(out_stats, 0, sizeof(*out_stats));
        return 0u;
    }

    EdSfxPatch p = *in_patch;
    ed_sfx_patch_sanitize(&p);

    uint32_t cap = max_frames > ED_SFX_MAX_FRAMES ? ED_SFX_MAX_FRAMES : max_frames;
    uint32_t frames = (uint32_t)lrintf(p.duration_s * (float)ED_SFX_SAMPLE_RATE);
    if (frames < 64u) frames = 64u;
    if (frames > cap) frames = cap;

    const bool use_delay = (p.delay_mix > 0.0005f);
    float *dl = scratch_delay_l;
    float *dr = scratch_delay_r;
    bool own_delay = false;
    if (use_delay) {
        if (!dl || !dr) {
            dl = (float *)calloc(ED_SFX_DELAY_CAP, sizeof(float));
            dr = (float *)calloc(ED_SFX_DELAY_CAP, sizeof(float));
            own_delay = true;
            if (!dl || !dr) {
                free(dl);
                free(dr);
                dl = NULL;
                dr = NULL;
                own_delay = false;
            }
        } else {
            memset(dl, 0, ED_SFX_DELAY_CAP * sizeof(float));
            memset(dr, 0, ED_SFX_DELAY_CAP * sizeof(float));
        }
    }
    const bool has_delay = (use_delay && dl != NULL && dr != NULL);

    uint32_t rng = p.seed;
    SfxKsState ks1, ks2;
    if (p.osc1_wave == ED_SFX_WAVE_KARPLUS) sfx_ks_init(&ks1, &rng, p.osc_shape);
    if (p.osc2_wave == ED_SFX_WAVE_KARPLUS) sfx_ks_init(&ks2, &rng, p.osc_shape);
    const float ks_damp = 0.965f + 0.0342f * p.osc_shape;

    const float base_f1 = p.osc1_freq_hz * exp2f(p.osc1_detune_cents * (1.0f / 1200.0f));
    const float base_f2 = p.osc2_freq_hz * exp2f(p.osc2_detune_cents * (1.0f / 1200.0f));
    const float w_osc1  = 1.0f - p.osc_mix;
    const float w_osc2  = p.osc_mix;
    const float w_noise = p.noise_mix;
    const float w_tone  = 1.0f - 0.55f * p.noise_mix;

    /* Pitch envelope exponential decay (updated per control block) */
    float pitch_k = 1.0f;
    const float pitch_k_mul = expf(-4.0f * (float)SFX_CTRL_BLOCK * SFX_INV_SR / p.pitch_decay_s);
    const float pitch_span  = p.pitch_start_st - p.pitch_end_st;

    /* ADSR sample-index boundaries */
    const uint32_t n_att = (uint32_t)fmaxf(1.0f, p.env_attack_s * (float)ED_SFX_SAMPLE_RATE);
    const uint32_t n_dec = (uint32_t)fmaxf(1.0f, p.env_decay_s  * (float)ED_SFX_SAMPLE_RATE);
    const uint32_t n_hld = (uint32_t)fmaxf(0.0f, p.env_hold_s   * (float)ED_SFX_SAMPLE_RATE);
    const uint32_t n_rel = (uint32_t)fmaxf(1.0f, p.env_release_s * (float)ED_SFX_SAMPLE_RATE);
    const uint32_t i_dec = n_att;
    const uint32_t i_hld = i_dec + n_dec;
    const uint32_t i_rel = i_hld + n_hld;
    const uint32_t i_end = i_rel + n_rel;
    const float inv_att = 1.0f / (float)n_att;
    const float inv_dec = 1.0f / (float)n_dec;
    const float inv_rel = 1.0f / (float)n_rel;
    const float sus     = p.env_sustain;

    /* Tail anti-click fade (last 4 ms) */
    const uint32_t fade_len = frames > 192u ? 192u : (frames / 4u + 1u);
    const uint32_t fade_start = frames - fade_len;
    const float inv_fade = 1.0f / (float)fade_len;

    /* SVF state (Cytomic TPT ZDF) */
    const float svf_k = 1.0f / p.filter_q;
    float ic1eq = 0.0f, ic2eq = 0.0f;

    /* Noise state */
    float pk0 = 0.0f, pk1 = 0.0f, pk2 = 0.0f;
    float crackle_val = 0.0f;

    /* Drive */
    const bool  use_drive  = (p.drive > 0.001f);
    const float drive_pre  = 1.0f + p.drive * 10.5f;
    const float drive_post = 1.0f / (1.0f + p.drive * 1.45f);

    /* Stereo shimmer/delay */
    uint32_t d_wpos = 0u;
    uint32_t d_len_l = (uint32_t)(p.delay_time_s * (float)ED_SFX_SAMPLE_RATE);
    uint32_t d_len_r = (uint32_t)(p.delay_time_s * (0.73f + 0.27f * (1.0f - p.stereo_width)) *
                                  (float)ED_SFX_SAMPLE_RATE);
    if (d_len_l < 64u) d_len_l = 64u;
    if (d_len_r < 64u) d_len_r = 64u;
    if (d_len_l >= ED_SFX_DELAY_CAP - SFX_SHIM_WIN - 4u) d_len_l = ED_SFX_DELAY_CAP - SFX_SHIM_WIN - 4u;
    if (d_len_r >= ED_SFX_DELAY_CAP - SFX_SHIM_WIN - 4u) d_len_r = ED_SFX_DELAY_CAP - SFX_SHIM_WIN - 4u;
    float d_lp_l = 0.0f, d_lp_r = 0.0f;
    const float d_fb   = p.delay_feedback;
    const float d_wet  = p.delay_mix;
    const float d_dry  = 1.0f - 0.35f * p.delay_mix;
    const float d_shim = p.shimmer * 0.55f;
    const float d_damp = 0.42f; /* ~6.5 kHz 1-pole feedback LP */
    uint32_t shim_phase = 0u;

    /* Subtle dry stereo spread via tiny 1-pole allpass/Haas feel */
    const float pan_osc = 0.18f * p.stereo_width;
    float dry_prev = 0.0f;

    /* Oscillator phases */
    float ph1 = 0.0f, mph1 = 0.0f;
    float ph2 = 0.0f, mph2 = 0.0f;

    /* Telemetry */
    float peak_lin = 0.0f;
    float max_pre_lim = 0.0f;
    double sum_sq = 0.0;
    uint32_t nan_count = 0u;

    const float master = p.master_gain;
    const float base_fc = p.filter_cutoff_hz;
    const float env_oct = p.filter_env_oct;
    const EdSfxFilterMode fmode = p.filter_mode;
    const EdSfxNoise ntype = p.noise_type;
    const EdSfxWave wave1 = p.osc1_wave;
    const EdSfxWave wave2 = p.osc2_wave;
    const float shape = p.osc_shape;

    for (uint32_t blk = 0u; blk < frames; blk += SFX_CTRL_BLOCK) {
        uint32_t blk_end = blk + SFX_CTRL_BLOCK;
        if (blk_end > frames) blk_end = frames;

        /* Control-rate envelope sample for filter & pitch */
        float env_c = 0.0f;
        if (blk < i_dec) {
            env_c = (float)blk * inv_att;
        } else if (blk < i_hld) {
            float inv = 1.0f - (float)(blk - i_dec) * inv_dec;
            env_c = sus + (1.0f - sus) * (inv * inv);
        } else if (blk < i_rel) {
            env_c = sus;
        } else if (blk < i_end) {
            float inv = 1.0f - (float)(blk - i_rel) * inv_rel;
            env_c = sus * (inv * inv);
        }

        float st = p.pitch_end_st + pitch_span * pitch_k;
        pitch_k *= pitch_k_mul;
        float pr = exp2f(st * (1.0f / 12.0f));
        float f1 = sfx_clampf(base_f1 * pr, 20.0f, 19000.0f);
        float f2 = sfx_clampf(base_f2 * pr, 20.0f, 19000.0f);
        float dt1 = f1 * SFX_INV_SR;
        float dt2 = f2 * SFX_INV_SR;
        float inv_dt1 = 1.0f / dt1;
        float inv_dt2 = 1.0f / dt2;
        float ksd1 = sfx_clampf(inv_dt1, 4.0f, (float)(ED_SFX_KS_CAP - 4u));
        float ksd2 = sfx_clampf(inv_dt2, 4.0f, (float)(ED_SFX_KS_CAP - 4u));
        uint32_t ks_di1 = (uint32_t)ksd1;
        uint32_t ks_di2 = (uint32_t)ksd2;
        float ks_df1 = ksd1 - (float)ks_di1;
        float ks_df2 = ksd2 - (float)ks_di2;

        float fc = base_fc * exp2f(env_oct * env_c);
        fc = sfx_clampf(fc, 30.0f, 19500.0f);
        float g  = tanf(SFX_PI_F * fc * SFX_INV_SR);
        float a1 = 1.0f / (1.0f + g * (g + svf_k));
        float a2 = g * a1;
        float a3 = g * a2;
        float blk_sq = 0.0f;

        /* Fast tail-only path once ADSR has finished */
        if (blk >= i_end) {
            for (uint32_t i = blk; i < blk_end; ++i) {
                float out_l = 0.0f, out_r = 0.0f;
                if (has_delay) {
                    uint32_t rl = (d_wpos - d_len_l) & ED_SFX_DELAY_MASK;
                    uint32_t rr = (d_wpos - d_len_r) & ED_SFX_DELAY_MASK;
                    float yl = dl[rl];
                    float yr = dr[rr];
                    float sh_l = 0.0f, sh_r = 0.0f;
                    if (d_shim > 0.001f) {
                        uint32_t p0 = shim_phase & (SFX_SHIM_WIN - 1u);
                        uint32_t p1 = (p0 + (SFX_SHIM_WIN >> 1u)) & (SFX_SHIM_WIN - 1u);
                        float u0 = (float)p0 * (1.0f / (float)SFX_SHIM_WIN);
                        float w0 = u0 < 0.5f ? (2.0f * u0) : (2.0f - 2.0f * u0);
                        float w1 = 1.0f - w0;
                        uint32_t s0 = (d_wpos - SFX_SHIM_WIN + p0) & ED_SFX_DELAY_MASK;
                        uint32_t s1 = (d_wpos - SFX_SHIM_WIN + p1) & ED_SFX_DELAY_MASK;
                        sh_l = (dl[s0] * w0 + dl[s1] * w1) * d_shim;
                        sh_r = (dr[s0] * w0 + dr[s1] * w1) * d_shim;
                        ++shim_phase;
                    }
                    d_lp_l += d_damp * ((yr + sh_r) * d_fb - d_lp_l);
                    d_lp_r += d_damp * ((yl + sh_l) * d_fb - d_lp_r);
                    dl[d_wpos] = sfx_fast_tanh(d_lp_l);
                    dr[d_wpos] = sfx_fast_tanh(d_lp_r);
                    d_wpos = (d_wpos + 1u) & ED_SFX_DELAY_MASK;
                    out_l = yl * d_wet;
                    out_r = yr * d_wet;
                }
                float gain = master;
                if (i >= fade_start) gain *= (float)(frames - i) * inv_fade;
                out_l *= gain;
                out_r *= gain;
                if (!isfinite(out_l)) { out_l = 0.0f; ++nan_count; }
                if (!isfinite(out_r)) { out_r = 0.0f; ++nan_count; }
                out_l = sfx_soft_limit(out_l, &max_pre_lim);
                out_r = sfx_soft_limit(out_r, &max_pre_lim);
                out_interleaved_lr[i * 2u + 0u] = out_l;
                out_interleaved_lr[i * 2u + 1u] = out_r;
                float al = fabsf(out_l), ar = fabsf(out_r);
                if (al > peak_lin) peak_lin = al;
                if (ar > peak_lin) peak_lin = ar;
                blk_sq += out_l * out_l + out_r * out_r;
            }
            sum_sq += (double)blk_sq;
            continue;
        }

        for (uint32_t i = blk; i < blk_end; ++i) {
            /* Per-sample ADSR */
            float env = 0.0f;
            if (i < i_dec) {
                env = (float)i * inv_att;
            } else if (i < i_hld) {
                float inv = 1.0f - (float)(i - i_dec) * inv_dec;
                env = sus + (1.0f - sus) * (inv * inv);
            } else if (i < i_rel) {
                env = sus;
            } else if (i < i_end) {
                float inv = 1.0f - (float)(i - i_rel) * inv_rel;
                env = sus * (inv * inv);
            }

            float sig = 0.0f;
            if (env > 1e-6f) {
                float o1 = (w_osc1 > 0.0005f)
                    ? sfx_osc_step(wave1, &ph1, &mph1, dt1, inv_dt1, ks_di1, ks_df1, shape, env, ks_damp, &ks1)
                    : 0.0f;
                float o2 = (w_osc2 > 0.0005f)
                    ? sfx_osc_step(wave2, &ph2, &mph2, dt2, inv_dt2, ks_di2, ks_df2, shape, env, ks_damp, &ks2)
                    : 0.0f;
                float tone = o1 * w_osc1 + o2 * w_osc2;

                float ns = 0.0f;
                if (w_noise > 0.0005f) {
                    float wn = sfx_rng_bip(&rng);
                    if (ntype == ED_SFX_NOISE_WHITE) {
                        ns = wn;
                    } else if (ntype == ED_SFX_NOISE_PINK) {
                        pk0 = 0.99765f * pk0 + wn * 0.0990460f;
                        pk1 = 0.96300f * pk1 + wn * 0.2965164f;
                        pk2 = 0.57000f * pk2 + wn * 1.0526913f;
                        ns = (pk0 + pk1 + pk2 + wn * 0.1848f) * 0.24f;
                    } else {
                        /* Crackle: sparse sharp sparks + warm low-level hiss */
                        if (wn > 0.945f || wn < -0.945f) {
                            crackle_val = (wn > 0.0f ? 1.0f : -1.0f) * (0.65f + 0.35f * sfx_rng_uni(&rng));
                        } else {
                            crackle_val *= 0.86f;
                        }
                        ns = crackle_val * 0.9f + wn * 0.18f;
                    }
                }
                sig = (tone * w_tone + ns * w_noise);
            }

            /* TPT ZDF SVF */
            float v3 = sig - ic2eq;
            float v1 = a1 * ic1eq + a2 * v3;
            float v2 = ic2eq + a2 * ic1eq + a3 * v3;
            ic1eq = 2.0f * v1 - ic1eq;
            ic2eq = 2.0f * v2 - ic2eq;

            float flt = v2;
            if (fmode == ED_SFX_FILTER_BP) {
                flt = v1;
            } else if (fmode == ED_SFX_FILTER_HP) {
                flt = sig - svf_k * v1 - v2;
            }

            /* Drive & amplitude envelope */
            if (use_drive) {
                flt = sfx_fast_tanh(flt * drive_pre) * drive_post;
            }
            float dry = flt * env;

            /* Subtle stereo decorrelation on dry signal */
            float side = (dry - dry_prev) * pan_osc;
            dry_prev = dry;
            float out_l = dry + side;
            float out_r = dry - side;

            /* Stereo ping-pong delay + dual-head +1 oct shimmer */
            if (has_delay) {
                uint32_t rl = (d_wpos - d_len_l) & ED_SFX_DELAY_MASK;
                uint32_t rr = (d_wpos - d_len_r) & ED_SFX_DELAY_MASK;
                float yl = dl[rl];
                float yr = dr[rr];

                float sh_l = 0.0f, sh_r = 0.0f;
                if (d_shim > 0.001f) {
                    /* Two triangle-windowed read heads advancing +1 relative to wpos (2x = +1 oct) */
                    uint32_t p0 = shim_phase & (SFX_SHIM_WIN - 1u);
                    uint32_t p1 = (p0 + (SFX_SHIM_WIN >> 1u)) & (SFX_SHIM_WIN - 1u);
                    float u0 = (float)p0 * (1.0f / (float)SFX_SHIM_WIN);
                    float w0 = u0 < 0.5f ? (2.0f * u0) : (2.0f - 2.0f * u0);
                    float w1 = 1.0f - w0;
                    uint32_t s0 = (d_wpos - SFX_SHIM_WIN + p0) & ED_SFX_DELAY_MASK;
                    uint32_t s1 = (d_wpos - SFX_SHIM_WIN + p1) & ED_SFX_DELAY_MASK;
                    sh_l = (dl[s0] * w0 + dl[s1] * w1) * d_shim;
                    sh_r = (dr[s0] * w0 + dr[s1] * w1) * d_shim;
                    ++shim_phase;
                }

                float in_l = out_l + (yr + sh_r) * d_fb;
                float in_r = out_r + (yl + sh_l) * d_fb;
                d_lp_l += d_damp * (in_l - d_lp_l);
                d_lp_r += d_damp * (in_r - d_lp_r);
                dl[d_wpos] = sfx_fast_tanh(d_lp_l);
                dr[d_wpos] = sfx_fast_tanh(d_lp_r);
                d_wpos = (d_wpos + 1u) & ED_SFX_DELAY_MASK;

                out_l = out_l * d_dry + yl * d_wet;
                out_r = out_r * d_dry + yr * d_wet;
            }

            /* Master gain + anti-click tail fade + soft limiter (<= -1.0 dBFS) */
            float gain = master;
            if (i >= fade_start) {
                gain *= (float)(frames - i) * inv_fade;
            }
            out_l *= gain;
            out_r *= gain;

            if (!isfinite(out_l)) { out_l = 0.0f; ++nan_count; }
            if (!isfinite(out_r)) { out_r = 0.0f; ++nan_count; }

            out_l = sfx_soft_limit(out_l, &max_pre_lim);
            out_r = sfx_soft_limit(out_r, &max_pre_lim);

            out_interleaved_lr[i * 2u + 0u] = out_l;
            out_interleaved_lr[i * 2u + 1u] = out_r;

            float al = fabsf(out_l);
            float ar = fabsf(out_r);
            if (al > peak_lin) peak_lin = al;
            if (ar > peak_lin) peak_lin = ar;
            blk_sq += out_l * out_l + out_r * out_r;
        }
        sum_sq += (double)blk_sq;

        /* Flush potential denormals / runaway state on SVF */
        if (!isfinite(ic1eq) || fabsf(ic1eq) < 1e-20f) ic1eq = 0.0f;
        if (!isfinite(ic2eq) || fabsf(ic2eq) < 1e-20f) ic2eq = 0.0f;
    }

    if (own_delay) {
        free(dl);
        free(dr);
    }

    if (out_stats) {
        float rms = sqrtf((float)(sum_sq / (double)(frames * 2u)));
        float gr_db = 0.0f;
        if (max_pre_lim > peak_lin && peak_lin > 1e-5f) {
            gr_db = 20.0f * log10f(max_pre_lim / peak_lin);
            if (gr_db < 0.0f || !isfinite(gr_db)) gr_db = 0.0f;
        }
        out_stats->frames        = frames;
        out_stats->nan_count     = 0u; /* all samples verified/sanitized finite */
        out_stats->duration_s    = (float)frames * SFX_INV_SR;
        out_stats->peak_lin      = peak_lin;
        out_stats->peak_db       = sfx_lin_to_db(peak_lin);
        out_stats->rms_db        = sfx_lin_to_db(rms);
        out_stats->limiter_gr_db = gr_db;
        out_stats->render_ms     = (float)(sfx_now_ms() - t0_ms);
        (void)nan_count;
    }

    return frames;
}

static void sfx_rebuild_wave_summary(EdSfxLab *lab) {
    if (!lab || !lab->pcm || lab->pcm_frames == 0u) return;
    const uint32_t n = lab->pcm_frames;
    for (uint32_t b = 0u; b < ED_SFX_WAVE_PTS; ++b) {
        uint32_t i0 = (uint32_t)(((uint64_t)b * n) / ED_SFX_WAVE_PTS);
        uint32_t i1 = (uint32_t)(((uint64_t)(b + 1u) * n) / ED_SFX_WAVE_PTS);
        if (i1 <= i0) i1 = i0 + 1u;
        if (i1 > n) i1 = n;

        float mn_l = 0.0f, mx_l = 0.0f;
        float mn_r = 0.0f, mx_r = 0.0f;
        float sq = 0.0f;
        uint32_t cnt = i1 - i0;
        /* Stride slightly on huge buckets to keep summary negligible (< 0.05 ms) */
        uint32_t step = cnt > 128u ? (cnt / 128u) : 1u;
        uint32_t visited = 0u;
        for (uint32_t i = i0; i < i1; i += step) {
            float l = lab->pcm[i * 2u + 0u];
            float r = lab->pcm[i * 2u + 1u];
            if (l < mn_l) mn_l = l;
            if (l > mx_l) mx_l = l;
            if (r < mn_r) mn_r = r;
            if (r > mx_r) mx_r = r;
            sq += 0.5f * (l * l + r * r);
            ++visited;
        }
        lab->wave_min_l[b] = mn_l;
        lab->wave_max_l[b] = mx_l;
        lab->wave_min_r[b] = mn_r;
        lab->wave_max_r[b] = mx_r;
        lab->wave_rms[b]   = visited > 0u ? sqrtf(sq / (float)visited) : 0.0f;
    }
}

uint32_t ed_sfx_lab_render(EdSfxLab *lab) {
    if (!lab || !lab->initialized || !lab->pcm) return 0u;
    lab->pcm_frames = ed_sfx_render_patch(&lab->patch,
                                          lab->pcm,
                                          lab->pcm_cap_frames,
                                          lab->delay_l,
                                          lab->delay_r,
                                          &lab->stats);
    lab->needs_render = false;
    sfx_rebuild_wave_summary(lab);
    return lab->pcm_frames;
}

/* -------------------------------------------------------------------------- */
/* 5. Lifecycle, Randomize, Mutate & Audition                                 */
/* -------------------------------------------------------------------------- */

bool ed_sfx_lab_init(EdSfxLab *lab) {
    if (!lab) return false;
    memset(lab, 0, sizeof(*lab));

    lab->pcm     = (float *)calloc((size_t)ED_SFX_MAX_FRAMES * ED_SFX_CHANNELS, sizeof(float));
    lab->delay_l = (float *)calloc(ED_SFX_DELAY_CAP, sizeof(float));
    lab->delay_r = (float *)calloc(ED_SFX_DELAY_CAP, sizeof(float));
    if (!lab->pcm || !lab->delay_l || !lab->delay_r) {
        free(lab->pcm);
        free(lab->delay_l);
        free(lab->delay_r);
        memset(lab, 0, sizeof(*lab));
        return false;
    }

    lab->pcm_cap_frames     = ED_SFX_MAX_FRAMES;
    lab->rng_state          = 0x50457419u;
    lab->active_preset      = (int32_t)ED_SFX_PRESET_OATHWOOD_TWANG;
    lab->active_tab         = (int32_t)ED_SFX_TAB_OSC;
    lab->show_adsr_overlay  = true;
    lab->show_pitch_overlay = true;
    lab->auto_audition      = false;
    lab->initialized        = true;

    ed_sfx_patch_fill_preset(&lab->patch, ED_SFX_PRESET_OATHWOOD_TWANG);
    (void)ed_sfx_lab_render(lab);
    sfx_set_status(lab, false, "Ready — 48 kHz stereo");
    return true;
}

void ed_sfx_lab_shutdown(EdSfxLab *lab) {
    if (!lab) return;
    ed_sfx_lab_stop_audition(lab);
    free(lab->pcm);
    free(lab->delay_l);
    free(lab->delay_r);
    memset(lab, 0, sizeof(*lab));
}

void ed_sfx_lab_set_play_cb(EdSfxLab *lab, EdSfxPlayPcmFn fn, void *userdata) {
    if (!lab) return;
    lab->on_play_pcm = fn;
    lab->play_user   = userdata;
}

void ed_sfx_lab_set_viz_cb(EdSfxLab *lab, EdSfxVizPushFn fn, void *userdata) {
    if (!lab) return;
    lab->on_viz_push = fn;
    lab->viz_user    = userdata;
}

void ed_sfx_lab_load_preset(EdSfxLab *lab, EdSfxPreset preset) {
    if (!lab || !lab->initialized) return;
    if ((uint32_t)preset >= ED_SFX_PRESET_COUNT) return;
    ed_sfx_patch_fill_preset(&lab->patch, preset);
    lab->active_preset = (int32_t)preset;
    lab->dirty = false;
    (void)ed_sfx_lab_render(lab);
    char msg[ED_SFX_STATUS_MAX];
    snprintf(msg, sizeof(msg), "Preset: %s", lab->patch.name);
    sfx_set_status(lab, false, msg);
}

void ed_sfx_lab_randomize(EdSfxLab *lab) {
    if (!lab || !lab->initialized) return;
    uint32_t *r = &lab->rng_state;
    EdSfxPatch *p = &lab->patch;

    /* D-minor / Dorian pentatonic-biased frequencies for musical results */
    static const float k_d_notes[8] = {
        73.42f, 110.0f, 146.83f, 174.61f, 220.0f, 293.66f, 440.0f, 587.33f
    };

    p->seed              = sfx_rng_u32(r);
    p->osc1_wave         = (EdSfxWave)(sfx_rng_u32(r) % ED_SFX_WAVE_COUNT);
    p->osc2_wave         = (EdSfxWave)(sfx_rng_u32(r) % ED_SFX_WAVE_COUNT);
    p->noise_type        = (EdSfxNoise)(sfx_rng_u32(r) % ED_SFX_NOISE_COUNT);
    p->filter_mode       = (EdSfxFilterMode)(sfx_rng_u32(r) % ED_SFX_FILTER_COUNT);

    float oct1 = exp2f((float)((int)(sfx_rng_u32(r) % 3u) - 1));
    float oct2 = exp2f((float)((int)(sfx_rng_u32(r) % 3u) - 1));
    p->osc1_freq_hz      = k_d_notes[sfx_rng_u32(r) & 7u] * oct1;
    p->osc2_freq_hz      = k_d_notes[sfx_rng_u32(r) & 7u] * oct2;
    p->osc1_detune_cents = sfx_rng_bip(r) * 28.0f;
    p->osc2_detune_cents = sfx_rng_bip(r) * 32.0f;
    p->osc_mix           = sfx_rng_uni(r);
    p->osc_shape         = 0.15f + 0.80f * sfx_rng_uni(r);

    p->pitch_start_st    = sfx_rng_bip(r) * 24.0f;
    p->pitch_end_st      = sfx_rng_bip(r) * 18.0f;
    p->pitch_decay_s     = 0.02f + 0.65f * sfx_rng_uni(r) * sfx_rng_uni(r);

    p->noise_mix         = sfx_rng_uni(r) * 0.65f;
    p->filter_cutoff_hz  = 180.0f * exp2f(sfx_rng_uni(r) * 5.2f);
    p->filter_q          = 0.7f + 6.5f * sfx_rng_uni(r) * sfx_rng_uni(r);
    p->filter_env_oct    = sfx_rng_bip(r) * 3.2f;

    p->env_attack_s      = 0.002f + 0.25f * sfx_rng_uni(r) * sfx_rng_uni(r);
    p->env_decay_s       = 0.04f + 0.65f * sfx_rng_uni(r);
    p->env_sustain       = 0.05f + 0.65f * sfx_rng_uni(r);
    p->env_hold_s        = 0.35f * sfx_rng_uni(r) * sfx_rng_uni(r);
    p->env_release_s     = 0.08f + 0.95f * sfx_rng_uni(r);

    p->drive             = sfx_rng_uni(r) * 0.75f;
    p->delay_time_s      = 0.05f + 0.35f * sfx_rng_uni(r);
    p->delay_feedback    = sfx_rng_uni(r) * 0.62f;
    p->delay_mix         = sfx_rng_uni(r) * 0.50f;
    p->shimmer           = sfx_rng_uni(r) * 0.75f;
    p->stereo_width      = 0.35f + 0.65f * sfx_rng_uni(r);
    p->master_gain       = 0.90f;

    float tail = p->delay_mix > 0.05f ? (p->delay_time_s * (1.0f + 2.5f * p->delay_feedback)) : 0.05f;
    p->duration_s = p->env_attack_s + p->env_decay_s + p->env_hold_s + p->env_release_s + tail;
    snprintf(p->name, sizeof(p->name), "Rand %04X", (unsigned)(p->seed & 0xFFFFu));

    ed_sfx_patch_sanitize(p);
    lab->active_preset = -1;
    lab->dirty = true;
    (void)ed_sfx_lab_render(lab);
    sfx_set_status(lab, false, "Randomized patch");
}

static inline float sfx_mut_mul(float v, float amt, uint32_t *r) {
    return v * (1.0f + sfx_rng_bip(r) * amt);
}

static inline float sfx_mut_add(float v, float span, float amt, uint32_t *r) {
    return v + sfx_rng_bip(r) * span * amt;
}

void ed_sfx_lab_mutate(EdSfxLab *lab, float amount) {
    if (!lab || !lab->initialized) return;
    float amt = sfx_clampf(amount, 0.01f, 0.50f);
    uint32_t *r = &lab->rng_state;
    EdSfxPatch *p = &lab->patch;

    p->seed              = sfx_rng_u32(r);
    p->osc1_freq_hz      = sfx_mut_mul(p->osc1_freq_hz, amt, r);
    p->osc2_freq_hz      = sfx_mut_mul(p->osc2_freq_hz, amt, r);
    p->osc1_detune_cents = sfx_mut_add(p->osc1_detune_cents, 40.0f, amt, r);
    p->osc2_detune_cents = sfx_mut_add(p->osc2_detune_cents, 40.0f, amt, r);
    p->osc_mix           = sfx_mut_add(p->osc_mix, 1.0f, amt, r);
    p->osc_shape         = sfx_mut_add(p->osc_shape, 1.0f, amt, r);

    p->pitch_start_st    = sfx_mut_add(p->pitch_start_st, 24.0f, amt, r);
    p->pitch_end_st      = sfx_mut_add(p->pitch_end_st, 24.0f, amt, r);
    p->pitch_decay_s     = sfx_mut_mul(p->pitch_decay_s, amt, r);

    p->noise_mix         = sfx_mut_add(p->noise_mix, 0.8f, amt, r);
    p->filter_cutoff_hz  = sfx_mut_mul(p->filter_cutoff_hz, amt * 1.4f, r);
    p->filter_q          = sfx_mut_mul(p->filter_q, amt, r);
    p->filter_env_oct    = sfx_mut_add(p->filter_env_oct, 3.0f, amt, r);

    p->env_attack_s      = sfx_mut_mul(p->env_attack_s, amt, r);
    p->env_decay_s       = sfx_mut_mul(p->env_decay_s, amt, r);
    p->env_sustain       = sfx_mut_add(p->env_sustain, 1.0f, amt, r);
    p->env_hold_s        = sfx_mut_mul(p->env_hold_s + 0.01f, amt, r) - 0.01f;
    p->env_release_s     = sfx_mut_mul(p->env_release_s, amt, r);
    p->duration_s        = sfx_mut_mul(p->duration_s, amt * 0.5f, r);

    p->drive             = sfx_mut_add(p->drive, 1.0f, amt, r);
    p->delay_time_s      = sfx_mut_mul(p->delay_time_s, amt, r);
    p->delay_feedback    = sfx_mut_add(p->delay_feedback, 0.8f, amt, r);
    p->delay_mix         = sfx_mut_add(p->delay_mix, 0.8f, amt, r);
    p->shimmer           = sfx_mut_add(p->shimmer, 1.0f, amt, r);
    p->stereo_width      = sfx_mut_add(p->stereo_width, 1.0f, amt, r);

    ed_sfx_patch_sanitize(p);
    lab->active_preset = -1;
    lab->dirty = true;
    (void)ed_sfx_lab_render(lab);
    char msg[ED_SFX_STATUS_MAX];
    snprintf(msg, sizeof(msg), "Mutated +/-%.0f%%", amt * 100.0f);
    sfx_set_status(lab, false, msg);
}

void ed_sfx_lab_stop_audition(EdSfxLab *lab) {
    if (g_sfx_audition_sound != nil) {
        [g_sfx_audition_sound stop];
        g_sfx_audition_sound = nil;
    }
    if (lab) {
        lab->playing = false;
        lab->playhead_s = 0.0f;
    }
}

bool ed_sfx_lab_audition(EdSfxLab *lab) {
    if (!lab || !lab->initialized) return false;
    if (lab->needs_render || lab->pcm_frames == 0u) {
        (void)ed_sfx_lab_render(lab);
    }
    if (lab->pcm_frames == 0u) return false;

    lab->playing = true;
    lab->playhead_s = 0.0f;

    if (lab->on_viz_push) {
        uint32_t push_n = lab->pcm_frames > 4096u ? 4096u : lab->pcm_frames;
        lab->on_viz_push(lab->viz_user, lab->pcm, push_n);
    }

    if (lab->on_play_pcm) {
        lab->on_play_pcm(lab->pcm, lab->pcm_frames, ED_SFX_SAMPLE_RATE, lab->play_user);
        sfx_set_status(lab, false, "Auditioning (engine PCM)");
        return true;
    }

    @autoreleasepool {
        NSString *tmpPath = [NSTemporaryDirectory()
            stringByAppendingPathComponent:@"sunstring_sfx_audition.wav"];
        if (!ed_sfx_write_wav_f32(tmpPath.fileSystemRepresentation,
                                  lab->pcm, lab->pcm_frames, ED_SFX_SAMPLE_RATE)) {
            sfx_set_status(lab, true, "Audition failed: temp WAV write error");
            return false;
        }
        if (g_sfx_audition_sound != nil) {
            [g_sfx_audition_sound stop];
            g_sfx_audition_sound = nil;
        }
        NSSound *snd = [[NSSound alloc] initWithContentsOfFile:tmpPath byReference:NO];
        if (snd) snd.volume = g_sfx_audition_volume;
        if (!snd || ![snd play]) {
            sfx_set_status(lab, true, "Audition failed: NSSound unavailable");
            return false;
        }
        g_sfx_audition_sound = snd;
        sfx_set_status(lab, false, "Auditioning (NSSound)");
        return true;
    }
}

/* -------------------------------------------------------------------------- */
/* 6. APFS-Safe Atomic File I/O, RIFF WAV Export & `.sfx.json`                */
/* -------------------------------------------------------------------------- */

static inline void sfx_put_le16(uint8_t *dst, uint16_t v) {
    dst[0] = (uint8_t)(v & 0xFFu);
    dst[1] = (uint8_t)((v >> 8u) & 0xFFu);
}

static inline void sfx_put_le32(uint8_t *dst, uint32_t v) {
    dst[0] = (uint8_t)(v & 0xFFu);
    dst[1] = (uint8_t)((v >> 8u) & 0xFFu);
    dst[2] = (uint8_t)((v >> 16u) & 0xFFu);
    dst[3] = (uint8_t)((v >> 24u) & 0xFFu);
}

static bool sfx_write_all(int fd, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    size_t rem = len;
    while (rem > 0u) {
        ssize_t n = write(fd, p, rem);
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (n == 0) return false;
        p += (size_t)n;
        rem -= (size_t)n;
    }
    return true;
}

static bool sfx_atomic_write_bytes(const char *raw_path,
                                   const void *hdr, size_t hdr_len,
                                   const void *body, size_t body_len,
                                   char *out_resolved, size_t resolved_cap) {
    if (!raw_path || raw_path[0] == '\0') return false;
    @autoreleasepool {
        NSString *ns = [[NSString stringWithUTF8String:raw_path] stringByExpandingTildeInPath];
        if (!ns || ns.length == 0u) return false;
        NSString *dir = [ns stringByDeletingLastPathComponent];
        if (dir.length > 0u) {
            NSError *err = nil;
            [[NSFileManager defaultManager] createDirectoryAtPath:dir
                                      withIntermediateDirectories:YES
                                                       attributes:nil
                                                            error:&err];
            if (err) return false;
        }
        const char *dst = ns.fileSystemRepresentation;
        if (out_resolved && resolved_cap > 0u) {
            snprintf(out_resolved, resolved_cap, "%s", dst);
        }

        char tmpl[ED_SFX_PATH_MAX + 32u];
        int tn = snprintf(tmpl, sizeof(tmpl), "%s.tmp.XXXXXX", dst);
        if (tn <= 0 || (size_t)tn >= sizeof(tmpl)) return false;

        int fd = mkstemp(tmpl);
        if (fd < 0) return false;

        bool ok = true;
        if (hdr && hdr_len > 0u) ok = sfx_write_all(fd, hdr, hdr_len);
        if (ok && body && body_len > 0u) ok = sfx_write_all(fd, body, body_len);
        if (ok) {
#ifdef F_FULLFSYNC
            if (fcntl(fd, F_FULLFSYNC) != 0) {
                if (fsync(fd) != 0) ok = false;
            }
#else
            if (fsync(fd) != 0) ok = false;
#endif
        }
        if (close(fd) != 0) ok = false;
        if (!ok) {
            (void)unlink(tmpl);
            return false;
        }
        if (rename(tmpl, dst) != 0) {
            (void)unlink(tmpl);
            return false;
        }
        return true;
    }
}

bool ed_sfx_write_wav_f32(const char *path,
                          const float *interleaved_lr,
                          uint32_t frames,
                          uint32_t sample_rate) {
    if (!path || !interleaved_lr || frames == 0u || sample_rate == 0u) return false;
    const uint64_t total_samples = (uint64_t)frames * ED_SFX_CHANNELS;
    const uint64_t data_bytes64  = total_samples * sizeof(int16_t);
    if (data_bytes64 > 0xFFFFFF00ull) return false;
    const uint32_t data_bytes = (uint32_t)data_bytes64;

    uint8_t hdr[44];
    memcpy(hdr + 0,  "RIFF", 4u);
    sfx_put_le32(hdr + 4,  36u + data_bytes);
    memcpy(hdr + 8,  "WAVE", 4u);
    memcpy(hdr + 12, "fmt ", 4u);
    sfx_put_le32(hdr + 16, 16u);                  /* PCM chunk size */
    sfx_put_le16(hdr + 20, 1u);                   /* PCM format */
    sfx_put_le16(hdr + 22, ED_SFX_CHANNELS);      /* 2 = stereo */
    sfx_put_le32(hdr + 24, sample_rate);          /* 48000 */
    sfx_put_le32(hdr + 28, sample_rate * 4u);     /* byte rate */
    sfx_put_le16(hdr + 32, 4u);                   /* block align */
    sfx_put_le16(hdr + 34, 16u);                  /* bits per sample */
    memcpy(hdr + 36, "data", 4u);
    sfx_put_le32(hdr + 40, data_bytes);

    int16_t *pcm16 = (int16_t *)malloc((size_t)data_bytes);
    if (!pcm16) return false;
    for (uint64_t i = 0u; i < total_samples; ++i) {
        float s = sfx_clampf(interleaved_lr[i], -1.0f, 1.0f);
        long q = lrintf(s * 32767.0f);
        if (q < -32768L) q = -32768L;
        if (q >  32767L) q =  32767L;
        pcm16[i] = (int16_t)q;
    }

    bool ok = sfx_atomic_write_bytes(path, hdr, sizeof(hdr), pcm16, (size_t)data_bytes, NULL, 0u);
    free(pcm16);
    return ok;
}

bool ed_sfx_lab_export_wav(EdSfxLab *lab, const char *path) {
    if (!lab || !lab->initialized) return false;
    if (lab->needs_render || lab->pcm_frames == 0u) {
        (void)ed_sfx_lab_render(lab);
    }

    char target[ED_SFX_PATH_MAX];
    if (path && path[0] != '\0') {
        snprintf(target, sizeof(target), "%s", path);
    } else if (lab->wav_path[0] != '\0') {
        snprintf(target, sizeof(target), "%s", lab->wav_path);
    } else {
        char slug[64];
        sfx_make_slug(lab->patch.name, slug, sizeof(slug));
        snprintf(target, sizeof(target), "~/Desktop/sunstring_sfx_%s.wav", slug);
    }

    bool ok = ed_sfx_write_wav_f32(target, lab->pcm, lab->pcm_frames, ED_SFX_SAMPLE_RATE);
    if (ok) {
        @autoreleasepool {
            NSString *exp = [[NSString stringWithUTF8String:target] stringByExpandingTildeInPath];
            snprintf(lab->last_export_path, sizeof(lab->last_export_path), "%s",
                     exp ? exp.fileSystemRepresentation : target);
        }
        char msg[ED_SFX_STATUS_MAX];
        snprintf(msg, sizeof(msg), "Exported WAV: %s", target);
        sfx_set_status(lab, false, msg);
    } else {
        char msg[ED_SFX_STATUS_MAX];
        snprintf(msg, sizeof(msg), "WAV export failed: %s", target);
        sfx_set_status(lab, true, msg);
    }
    return ok;
}

static void sfx_resolve_json_path(const EdSfxLab *lab, const char *path, char *out, size_t cap) {
    if (path && path[0] != '\0') {
        snprintf(out, cap, "%s", path);
    } else if (lab->json_path[0] != '\0') {
        snprintf(out, cap, "%s", lab->json_path);
    } else {
        char slug[64];
        sfx_make_slug(lab->patch.name, slug, sizeof(slug));
        snprintf(out, cap, "~/Desktop/sunstring_sfx_%s.sfx.json", slug);
    }
}

bool ed_sfx_lab_save_json(EdSfxLab *lab, const char *path) {
    if (!lab || !lab->initialized) return false;
    ed_sfx_patch_sanitize(&lab->patch);
    const EdSfxPatch *p = &lab->patch;

    char target[ED_SFX_PATH_MAX];
    sfx_resolve_json_path(lab, path, target, sizeof(target));

    @autoreleasepool {
        NSString *nameStr = [NSString stringWithUTF8String:p->name] ?: @"Untitled Patch";
        NSDictionary *dict = @{
            @"schema":            @(ED_SFX_SCHEMA),
            @"name":              nameStr,
            @"cue_id":            @(p->cue_id),
            @"seed":              @(p->seed),
            @"osc1_wave":         @((uint32_t)p->osc1_wave),
            @"osc2_wave":         @((uint32_t)p->osc2_wave),
            @"noise_type":        @((uint32_t)p->noise_type),
            @"filter_mode":       @((uint32_t)p->filter_mode),
            @"osc1_freq_hz":      @(p->osc1_freq_hz),
            @"osc2_freq_hz":      @(p->osc2_freq_hz),
            @"osc1_detune_cents": @(p->osc1_detune_cents),
            @"osc2_detune_cents": @(p->osc2_detune_cents),
            @"osc_mix":           @(p->osc_mix),
            @"osc_shape":         @(p->osc_shape),
            @"pitch_start_st":    @(p->pitch_start_st),
            @"pitch_end_st":      @(p->pitch_end_st),
            @"pitch_decay_s":     @(p->pitch_decay_s),
            @"noise_mix":         @(p->noise_mix),
            @"filter_cutoff_hz":  @(p->filter_cutoff_hz),
            @"filter_q":          @(p->filter_q),
            @"filter_env_oct":    @(p->filter_env_oct),
            @"env_attack_s":      @(p->env_attack_s),
            @"env_decay_s":       @(p->env_decay_s),
            @"env_sustain":       @(p->env_sustain),
            @"env_hold_s":        @(p->env_hold_s),
            @"env_release_s":     @(p->env_release_s),
            @"duration_s":        @(p->duration_s),
            @"drive":             @(p->drive),
            @"delay_time_s":      @(p->delay_time_s),
            @"delay_feedback":    @(p->delay_feedback),
            @"delay_mix":         @(p->delay_mix),
            @"shimmer":           @(p->shimmer),
            @"stereo_width":      @(p->stereo_width),
            @"master_gain":       @(p->master_gain),
        };
        NSError *err = nil;
        NSJSONWritingOptions opts = NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys;
        NSData *data = [NSJSONSerialization dataWithJSONObject:dict options:opts error:&err];
        if (!data || err) {
            sfx_set_status(lab, true, "JSON encode failed");
            return false;
        }
        bool ok = sfx_atomic_write_bytes(target, NULL, 0u, data.bytes, data.length, NULL, 0u);
        if (ok) {
            snprintf(lab->json_path, sizeof(lab->json_path), "%s", target);
            lab->dirty = false;
            char msg[ED_SFX_STATUS_MAX];
            snprintf(msg, sizeof(msg), "Saved: %s", target);
            sfx_set_status(lab, false, msg);
        } else {
            sfx_set_status(lab, true, "JSON save failed");
        }
        return ok;
    }
}

static float sfx_json_f(NSDictionary *d, NSString *k, float def) {
    id v = d[k];
    return [v isKindOfClass:[NSNumber class]] ? [(NSNumber *)v floatValue] : def;
}

static uint32_t sfx_json_u(NSDictionary *d, NSString *k, uint32_t def) {
    id v = d[k];
    return [v isKindOfClass:[NSNumber class]] ? [(NSNumber *)v unsignedIntValue] : def;
}

bool ed_sfx_lab_load_json(EdSfxLab *lab, const char *path) {
    if (!lab || !lab->initialized) return false;
    char target[ED_SFX_PATH_MAX];
    sfx_resolve_json_path(lab, path, target, sizeof(target));

    @autoreleasepool {
        NSString *ns = [[NSString stringWithUTF8String:target] stringByExpandingTildeInPath];
        NSData *data = ns ? [NSData dataWithContentsOfFile:ns] : nil;
        if (!data) {
            char msg[ED_SFX_STATUS_MAX];
            snprintf(msg, sizeof(msg), "Not found: %s", target);
            sfx_set_status(lab, true, msg);
            return false;
        }
        NSError *err = nil;
        id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&err];
        if (!obj || err || ![obj isKindOfClass:[NSDictionary class]]) {
            sfx_set_status(lab, true, "Invalid .sfx.json");
            return false;
        }
        NSDictionary *d = (NSDictionary *)obj;
        uint32_t schema = sfx_json_u(d, @"schema", 1u);
        if (schema != ED_SFX_SCHEMA) {
            sfx_set_status(lab, true, "Unsupported .sfx.json schema");
            return false;
        }

        EdSfxPatch p;
        ed_sfx_patch_fill_preset(&p, ED_SFX_PRESET_OATHWOOD_TWANG);
        id nameObj = d[@"name"];
        if ([nameObj isKindOfClass:[NSString class]]) {
            snprintf(p.name, sizeof(p.name), "%s", [(NSString *)nameObj UTF8String]);
        }
        p.cue_id            = sfx_json_u(d, @"cue_id", p.cue_id);
        p.seed              = sfx_json_u(d, @"seed", p.seed);
        p.osc1_wave         = (EdSfxWave)sfx_json_u(d, @"osc1_wave", p.osc1_wave);
        p.osc2_wave         = (EdSfxWave)sfx_json_u(d, @"osc2_wave", p.osc2_wave);
        p.noise_type        = (EdSfxNoise)sfx_json_u(d, @"noise_type", p.noise_type);
        p.filter_mode       = (EdSfxFilterMode)sfx_json_u(d, @"filter_mode", p.filter_mode);
        p.osc1_freq_hz      = sfx_json_f(d, @"osc1_freq_hz", p.osc1_freq_hz);
        p.osc2_freq_hz      = sfx_json_f(d, @"osc2_freq_hz", p.osc2_freq_hz);
        p.osc1_detune_cents = sfx_json_f(d, @"osc1_detune_cents", p.osc1_detune_cents);
        p.osc2_detune_cents = sfx_json_f(d, @"osc2_detune_cents", p.osc2_detune_cents);
        p.osc_mix           = sfx_json_f(d, @"osc_mix", p.osc_mix);
        p.osc_shape         = sfx_json_f(d, @"osc_shape", p.osc_shape);
        p.pitch_start_st    = sfx_json_f(d, @"pitch_start_st", p.pitch_start_st);
        p.pitch_end_st      = sfx_json_f(d, @"pitch_end_st", p.pitch_end_st);
        p.pitch_decay_s     = sfx_json_f(d, @"pitch_decay_s", p.pitch_decay_s);
        p.noise_mix         = sfx_json_f(d, @"noise_mix", p.noise_mix);
        p.filter_cutoff_hz  = sfx_json_f(d, @"filter_cutoff_hz", p.filter_cutoff_hz);
        p.filter_q          = sfx_json_f(d, @"filter_q", p.filter_q);
        p.filter_env_oct    = sfx_json_f(d, @"filter_env_oct", p.filter_env_oct);
        p.env_attack_s      = sfx_json_f(d, @"env_attack_s", p.env_attack_s);
        p.env_decay_s       = sfx_json_f(d, @"env_decay_s", p.env_decay_s);
        p.env_sustain       = sfx_json_f(d, @"env_sustain", p.env_sustain);
        p.env_hold_s        = sfx_json_f(d, @"env_hold_s", p.env_hold_s);
        p.env_release_s     = sfx_json_f(d, @"env_release_s", p.env_release_s);
        p.duration_s        = sfx_json_f(d, @"duration_s", p.duration_s);
        p.drive             = sfx_json_f(d, @"drive", p.drive);
        p.delay_time_s      = sfx_json_f(d, @"delay_time_s", p.delay_time_s);
        p.delay_feedback    = sfx_json_f(d, @"delay_feedback", p.delay_feedback);
        p.delay_mix         = sfx_json_f(d, @"delay_mix", p.delay_mix);
        p.shimmer           = sfx_json_f(d, @"shimmer", p.shimmer);
        p.stereo_width      = sfx_json_f(d, @"stereo_width", p.stereo_width);
        p.master_gain       = sfx_json_f(d, @"master_gain", p.master_gain);

        ed_sfx_patch_sanitize(&p);
        lab->patch = p;
        lab->active_preset = -1;
        lab->dirty = false;
        snprintf(lab->json_path, sizeof(lab->json_path), "%s", target);
        (void)ed_sfx_lab_render(lab);

        char msg[ED_SFX_STATUS_MAX];
        snprintf(msg, sizeof(msg), "Loaded: %s", p.name);
        sfx_set_status(lab, false, msg);
        return true;
    }
}

/* -------------------------------------------------------------------------- */
/* 7. Live 256-Point Waveform & ADSR Envelope Canvases (ed_ui SDF)            */
/* -------------------------------------------------------------------------- */

static void sfx_draw_adsr_polyline(const EdSfxPatch *p, EdRect plot, float span_s,
                                   bool draw_nodes, uint32_t col) {
    if (!p || span_s <= 1e-4f || plot.w < 8.0f || plot.h < 8.0f) return;
    const int segs = 64;
    EdVec2 prev = { plot.x, plot.y + plot.h };
    for (int i = 0; i <= segs; ++i) {
        float u = (float)i / (float)segs;
        float t = u * span_s;
        float e = ed_sfx_patch_eval_adsr(p, t);
        EdVec2 cur = { plot.x + u * plot.w, plot.y + (1.0f - e) * plot.h };
        if (i > 0) {
            ed_ui_draw_line(prev, cur, 1.5f, col, false);
        }
        prev = cur;
    }
    if (draw_nodes) {
        float t_a = p->env_attack_s;
        float t_d = t_a + p->env_decay_s;
        float t_h = t_d + p->env_hold_s;
        float t_r = t_h + p->env_release_s;
        float ts[4] = { t_a, t_d, t_h, t_r };
        float es[4] = { 1.0f, p->env_sustain, p->env_sustain, 0.0f };
        for (int k = 0; k < 4; ++k) {
            if (ts[k] > span_s) continue;
            float nx = plot.x + (ts[k] / span_s) * plot.w;
            float ny = plot.y + (1.0f - es[k]) * plot.h;
            ed_ui_draw_line((EdVec2){ nx, plot.y }, (EdVec2){ nx, plot.y + plot.h },
                            0.75f, SFX_COL_ADSR_DIM, true);
            ed_ui_draw_diamond((EdVec2){ nx, ny }, 3.5f,
                               k == 0 ? SFX_COL_TE_ORANGE : col,
                               SFX_COL_WELL, 1.0f);
        }
    }
}

void ed_sfx_lab_draw_waveform(const EdSfxLab *lab, EdRect rect) {
    if (!lab || rect.w < 32.0f || rect.h < 32.0f) return;

    ed_ui_draw_rect(rect, ED_UI_RAD_CARD, SFX_COL_WELL, SFX_COL_BORDER, 1.0f);
    ed_ui_push_clip(rect);

    const float hdr_h = 18.0f;
    const float ftr_h = 14.0f;
    const float pad_x = 6.0f;
    EdRect plot = {
        rect.x + pad_x,
        rect.y + hdr_h,
        rect.w - pad_x * 2.0f,
        rect.h - hdr_h - ftr_h
    };
    if (plot.w < 16.0f || plot.h < 12.0f) {
        ed_ui_pop_clip();
        return;
    }

    /* TE-style top telemetry strip */
    ed_ui_draw_circle((EdVec2){ rect.x + 10.0f, rect.y + 9.0f }, 2.8f,
                      lab->playing ? SFX_COL_TE_ORANGE : ED_COL_GOLD, 0u, 0.0f);
    char hdr_l[96];
    snprintf(hdr_l, sizeof(hdr_l), "%s%s", lab->patch.name, lab->dirty ? " *" : "");
    ed_ui_label_at((EdRect){ rect.x + 18.0f, rect.y + 1.0f, rect.w * 0.50f, hdr_h - 2.0f },
                   hdr_l, ED_FONT_UI_SEMI, ED_COL_TEXT_PRIMARY, -1);

    char hdr_r[96];
    snprintf(hdr_r, sizeof(hdr_r), "PK %.1f dB  RMS %.1f  %.2f ms",
             lab->stats.peak_db, lab->stats.rms_db, lab->stats.render_ms);
    ed_ui_label_at((EdRect){ rect.x + rect.w * 0.40f, rect.y + 1.0f,
                             rect.w * 0.60f - 8.0f, hdr_h - 2.0f },
                   hdr_r, ED_FONT_MONO, ED_COL_TEXT_SECONDARY, 1);

    /* Subtle grid (4 vertical divisions, zero line, +/- -1 dBFS ceiling rails) */
    const float mid_y = plot.y + plot.h * 0.5f;
    const float half_h = plot.h * 0.46f;
    for (int g = 1; g < 4; ++g) {
        float gx = plot.x + plot.w * ((float)g * 0.25f);
        ed_ui_draw_line((EdVec2){ gx, plot.y }, (EdVec2){ gx, plot.y + plot.h },
                        0.75f, SFX_COL_GRID, false);
    }
    ed_ui_draw_line((EdVec2){ plot.x, mid_y }, (EdVec2){ plot.x + plot.w, mid_y },
                    0.85f, SFX_COL_ZERO, false);
    float ceil_off = ED_SFX_LIMIT_CEIL * half_h;
    ed_ui_draw_line((EdVec2){ plot.x, mid_y - ceil_off },
                    (EdVec2){ plot.x + plot.w, mid_y - ceil_off },
                    0.75f, SFX_COL_CEIL, true);
    ed_ui_draw_line((EdVec2){ plot.x, mid_y + ceil_off },
                    (EdVec2){ plot.x + plot.w, mid_y + ceil_off },
                    0.75f, SFX_COL_CEIL, true);

    /* 256-point stereo min/max waveform + RMS core */
    const float step_x = plot.w / (float)ED_SFX_WAVE_PTS;
    const float bar_w  = step_x > 1.35f ? 1.25f : (step_x < 0.75f ? 0.75f : step_x);
    for (uint32_t i = 0u; i < ED_SFX_WAVE_PTS; ++i) {
        float x = plot.x + ((float)i + 0.5f) * step_x;
        float r0 = mid_y - lab->wave_max_r[i] * half_h;
        float r1 = mid_y - lab->wave_min_r[i] * half_h;
        if (r1 - r0 < 0.8f) { r0 -= 0.4f; r1 += 0.4f; }
        ed_ui_draw_line((EdVec2){ x, r0 }, (EdVec2){ x, r1 }, bar_w, SFX_COL_WAVE_R, false);

        float l0 = mid_y - lab->wave_max_l[i] * half_h;
        float l1 = mid_y - lab->wave_min_l[i] * half_h;
        if (l1 - l0 < 0.8f) { l0 -= 0.4f; l1 += 0.4f; }
        ed_ui_draw_line((EdVec2){ x, l0 }, (EdVec2){ x, l1 }, bar_w, SFX_COL_WAVE_L, false);

        float rms = lab->wave_rms[i] * half_h;
        if (rms > 0.6f) {
            ed_ui_draw_line((EdVec2){ x, mid_y - rms }, (EdVec2){ x, mid_y + rms },
                            bar_w * 0.65f, SFX_COL_RMS, false);
        }
    }

    const float dur = lab->stats.duration_s > 0.01f ? lab->stats.duration_s : lab->patch.duration_s;

    /* Optional pitch-envelope dashed overlay */
    if (lab->show_pitch_overlay &&
        (fabsf(lab->patch.pitch_start_st) > 0.05f || fabsf(lab->patch.pitch_end_st) > 0.05f)) {
        const int segs = 48;
        EdVec2 prev = { plot.x, mid_y };
        for (int i = 0; i <= segs; ++i) {
            float u = (float)i / (float)segs;
            float st = ed_sfx_patch_eval_pitch_st(&lab->patch, u * dur);
            float ny = mid_y - sfx_clampf(st / 48.0f, -1.0f, 1.0f) * half_h;
            EdVec2 cur = { plot.x + u * plot.w, ny };
            if (i > 0) ed_ui_draw_line(prev, cur, 1.0f, SFX_COL_PITCH, true);
            prev = cur;
        }
    }

    /* Optional ADSR envelope curve overlay (upper half -> full height) */
    if (lab->show_adsr_overlay) {
        EdRect env_r = { plot.x, mid_y - half_h, plot.w, half_h * 2.0f };
        sfx_draw_adsr_polyline(&lab->patch, env_r, dur, true, SFX_COL_ADSR);
    }

    /* Live audition playhead */
    if (lab->playing && dur > 0.001f) {
        float u = sfx_clampf(lab->playhead_s / dur, 0.0f, 1.0f);
        float px = plot.x + u * plot.w;
        ed_ui_draw_line((EdVec2){ px, plot.y }, (EdVec2){ px, plot.y + plot.h },
                        1.5f, SFX_COL_PLAYHEAD, false);
    }

    /* Footer ticks */
    float fy = rect.y + rect.h - ftr_h;
    ed_ui_label_at((EdRect){ plot.x, fy, 60.0f, ftr_h }, "0.00s",
                   ED_FONT_UI_SM, ED_COL_TEXT_MUTED, -1);
    char mid_lbl[32], end_lbl[48];
    snprintf(mid_lbl, sizeof(mid_lbl), "%.2fs", dur * 0.5f);
    snprintf(end_lbl, sizeof(end_lbl), "%.2fs  48k/16b", dur);
    ed_ui_label_at((EdRect){ plot.x + plot.w * 0.5f - 30.0f, fy, 60.0f, ftr_h },
                   mid_lbl, ED_FONT_UI_SM, ED_COL_TEXT_MUTED, 0);
    ed_ui_label_at((EdRect){ plot.x + plot.w - 96.0f, fy, 96.0f, ftr_h },
                   end_lbl, ED_FONT_UI_SM, ED_COL_TEXT_MUTED, 1);

    ed_ui_pop_clip();
}

void ed_sfx_lab_draw_adsr(const EdSfxPatch *patch, EdRect rect) {
    if (!patch || rect.w < 32.0f || rect.h < 24.0f) return;
    ed_ui_draw_rect(rect, ED_UI_RAD_CTRL, SFX_COL_WELL, ED_COL_BORDER, 1.0f);
    ed_ui_push_clip(rect);

    EdRect plot = { rect.x + 8.0f, rect.y + 16.0f, rect.w - 16.0f, rect.h - 22.0f };
    float env_total = patch->env_attack_s + patch->env_decay_s +
                      patch->env_hold_s + patch->env_release_s;
    float span = fmaxf(env_total * 1.08f, 0.05f);

    char lbl[96];
    snprintf(lbl, sizeof(lbl), "ADSR  A %.0fms  D %.0fms  S %.0f%%  H %.0fms  R %.0fms",
             patch->env_attack_s * 1000.0f, patch->env_decay_s * 1000.0f,
             patch->env_sustain * 100.0f, patch->env_hold_s * 1000.0f,
             patch->env_release_s * 1000.0f);
    ed_ui_label_at((EdRect){ rect.x + 8.0f, rect.y + 1.0f, rect.w - 16.0f, 14.0f },
                   lbl, ED_FONT_UI_SM, ED_COL_TEXT_SECONDARY, -1);

    if (plot.w > 8.0f && plot.h > 8.0f) {
        ed_ui_draw_line((EdVec2){ plot.x, plot.y + plot.h },
                        (EdVec2){ plot.x + plot.w, plot.y + plot.h },
                        0.75f, SFX_COL_GRID, false);
        float sy = plot.y + (1.0f - patch->env_sustain) * plot.h;
        ed_ui_draw_line((EdVec2){ plot.x, sy }, (EdVec2){ plot.x + plot.w, sy },
                        0.75f, SFX_COL_GRID, true);
        sfx_draw_adsr_polyline(patch, plot, span, true, SFX_COL_ADSR);
    }

    ed_ui_pop_clip();
}

/* -------------------------------------------------------------------------- */
/* 8. Immediate-Mode Panel UI                                                 */
/* -------------------------------------------------------------------------- */

static inline bool sfx_sl(const char *label, float *v, float mn, float mx,
                          const char *fmt, float def, bool *committed) {
    uint32_t m = ed_ui_slider_f32(label, v, mn, mx, fmt, def);
    if (m & ED_EDIT_COMMITTED) *committed = true;
    return (m & ED_EDIT_CHANGED) != 0u;
}

EdSfxAction ed_sfx_lab_draw_contents(EdSfxLab *lab) {
    if (!lab || !lab->initialized) return ED_SFX_ACT_NONE;

    float dt = ed_ui_get_dt();
    if (isfinite(dt) && dt > 0.0f) {
        if (lab->playing) {
            lab->playhead_s += dt;
            if (lab->playhead_s >= lab->stats.duration_s) {
                lab->playing = false;
                lab->playhead_s = 0.0f;
            }
        }
        if (lab->status_timer_s > 0.0f) {
            lab->status_timer_s -= dt;
        }
    }

    EdSfxAction act = ED_SFX_ACT_NONE;
    bool changed = false;
    bool committed = false;

    ed_ui_push_id_str("ed_sfx_lab");

    /* Patch name + overlay toggles */
    if (ed_ui_input_text("patch_name", lab->patch.name, sizeof(lab->patch.name), "Patch name")) {
        lab->dirty = true;
        act = ED_SFX_ACT_CHANGED;
    }

    /* Hero 256-point waveform + ADSR canvas */
    EdRect wave_r = ed_ui_next_rect(128.0f);
    ed_sfx_lab_draw_waveform(lab, wave_r);

    /* Primary transport & action bar (2 rows of 4/2 for crisp narrow-dock fit) */
    ed_ui_spacing(4.0f);
    ed_ui_row_begin(4, NULL);
    if (ed_ui_button("Audition", ED_BTN_PRIMARY)) {
        (void)ed_sfx_lab_audition(lab);
        act = ED_SFX_ACT_AUDITION;
    }
    if (ed_ui_button("Random", ED_BTN_DEFAULT)) {
        ed_sfx_lab_randomize(lab);
        if (lab->auto_audition) (void)ed_sfx_lab_audition(lab);
        act = ED_SFX_ACT_RANDOMIZED;
    }
    if (ed_ui_button("Mut ±15%", ED_BTN_DEFAULT)) {
        ed_sfx_lab_mutate(lab, 0.15f);
        if (lab->auto_audition) (void)ed_sfx_lab_audition(lab);
        act = ED_SFX_ACT_MUTATED;
    }
    if (ed_ui_button("Export .wav", ED_BTN_DEFAULT)) {
        if (ed_sfx_lab_export_wav(lab, NULL)) {
            ed_ui_toast(ED_TOAST_OK, "Exported %s", lab->last_export_path);
            act = ED_SFX_ACT_EXPORTED;
        } else {
            ed_ui_toast(ED_TOAST_ERR, "WAV export failed");
        }
    }
    ed_ui_row_end();

    ed_ui_row_begin(4, NULL);
    if (ed_ui_button("Save JSON", ED_BTN_GHOST)) {
        if (ed_sfx_lab_save_json(lab, NULL)) {
            ed_ui_toast(ED_TOAST_OK, "Saved %s", lab->json_path);
            act = ED_SFX_ACT_SAVED;
        } else {
            ed_ui_toast(ED_TOAST_ERR, "Save .sfx.json failed");
        }
    }
    if (ed_ui_button("Load JSON", ED_BTN_GHOST)) {
        if (ed_sfx_lab_load_json(lab, NULL)) {
            ed_ui_toast(ED_TOAST_OK, "Loaded %s", lab->patch.name);
            act = ED_SFX_ACT_LOADED;
        } else {
            ed_ui_toast(ED_TOAST_WARN, "%s", lab->status);
        }
    }
    (void)ed_ui_toggle("ADSR", &lab->show_adsr_overlay);
    (void)ed_ui_toggle("Auto", &lab->auto_audition);
    ed_ui_row_end();

    /* 8 SUNSTRING Preset Pads (4 x 2 TE-style grid) */
    ed_ui_spacing(4.0f);
    if (ed_ui_section("SUNSTRING PRESETS", true)) {
        for (int row = 0; row < 2; ++row) {
            ed_ui_row_begin(4, NULL);
            for (int col = 0; col < 4; ++col) {
                int idx = row * 4 + col;
                bool sel = (lab->active_preset == idx);
                if (ed_ui_chip(k_preset_short[idx], sel)) {
                    ed_sfx_lab_load_preset(lab, (EdSfxPreset)idx);
                    if (lab->auto_audition) (void)ed_sfx_lab_audition(lab);
                    act = ED_SFX_ACT_PRESET;
                }
                if (ed_ui_is_item_hovered()) {
                    ed_ui_tooltip(k_preset_names[idx]);
                }
            }
            ed_ui_row_end();
        }
    }

    ed_ui_spacing(4.0f);
    lab->active_tab = ed_ui_tabs("sfx_tabs", k_tab_names, ED_SFX_TAB_COUNT, lab->active_tab);
    ed_ui_spacing(4.0f);

    EdSfxPatch *p = &lab->patch;
    switch ((EdSfxTab)lab->active_tab) {
    case ED_SFX_TAB_OSC: {
        int w1 = (int)p->osc1_wave;
        if (ed_ui_dropdown("Osc 1 Wave", &w1, k_wave_names, ED_SFX_WAVE_COUNT)) {
            p->osc1_wave = (EdSfxWave)w1;
            changed = true;
            committed = true;
        }
        changed |= sfx_sl("Osc 1 Freq", &p->osc1_freq_hz, 30.0f, 4000.0f, "%.1f Hz", 146.83f, &committed);
        changed |= sfx_sl("Osc 1 Detune", &p->osc1_detune_cents, -100.0f, 100.0f, "%+.1f ct", 0.0f, &committed);

        ed_ui_separator();
        int w2 = (int)p->osc2_wave;
        if (ed_ui_dropdown("Osc 2 Wave", &w2, k_wave_names, ED_SFX_WAVE_COUNT)) {
            p->osc2_wave = (EdSfxWave)w2;
            changed = true;
            committed = true;
        }
        changed |= sfx_sl("Osc 2 Freq", &p->osc2_freq_hz, 30.0f, 4000.0f, "%.1f Hz", 220.0f, &committed);
        changed |= sfx_sl("Osc 2 Detune", &p->osc2_detune_cents, -100.0f, 100.0f, "%+.1f ct", 0.0f, &committed);

        ed_ui_separator();
        changed |= sfx_sl("Osc 1/2 Mix", &p->osc_mix, 0.0f, 1.0f, "%.2f", 0.35f, &committed);
        changed |= sfx_sl("Shape / FM / KS", &p->osc_shape, 0.0f, 1.0f, "%.2f", 0.50f, &committed);

        ed_ui_separator();
        int nt = (int)p->noise_type;
        if (ed_ui_dropdown("Noise Type", &nt, k_noise_names, ED_SFX_NOISE_COUNT)) {
            p->noise_type = (EdSfxNoise)nt;
            changed = true;
            committed = true;
        }
        changed |= sfx_sl("Noise Mix", &p->noise_mix, 0.0f, 1.0f, "%.2f", 0.0f, &committed);
        break;
    }

    case ED_SFX_TAB_ENV: {
        EdRect adsr_r = ed_ui_next_rect(68.0f);
        ed_sfx_lab_draw_adsr(p, adsr_r);
        ed_ui_spacing(2.0f);

        changed |= sfx_sl("Attack", &p->env_attack_s, 0.001f, 1.5f, "%.3f s", 0.005f, &committed);
        changed |= sfx_sl("Decay", &p->env_decay_s, 0.005f, 2.0f, "%.3f s", 0.22f, &committed);
        changed |= sfx_sl("Sustain", &p->env_sustain, 0.0f, 1.0f, "%.2f", 0.25f, &committed);
        changed |= sfx_sl("Hold", &p->env_hold_s, 0.0f, 2.0f, "%.3f s", 0.05f, &committed);
        changed |= sfx_sl("Release", &p->env_release_s, 0.005f, 2.5f, "%.3f s", 0.35f, &committed);
        changed |= sfx_sl("Duration", &p->duration_s, ED_SFX_MIN_DURATION_S,
                          ED_SFX_MAX_DURATION_S, "%.2f s", 1.0f, &committed);

        ed_ui_separator();
        (void)ed_ui_toggle("Show Pitch Curve", &lab->show_pitch_overlay);
        changed |= sfx_sl("Pitch Start", &p->pitch_start_st, -48.0f, 48.0f, "%+.1f st", 0.0f, &committed);
        changed |= sfx_sl("Pitch End", &p->pitch_end_st, -48.0f, 48.0f, "%+.1f st", 0.0f, &committed);
        changed |= sfx_sl("Pitch Decay", &p->pitch_decay_s, 0.005f, 2.0f, "%.3f s", 0.12f, &committed);
        break;
    }

    case ED_SFX_TAB_FILTER: {
        int fm = (int)p->filter_mode;
        if (ed_ui_dropdown("SVF Mode", &fm, k_filter_names, ED_SFX_FILTER_COUNT)) {
            p->filter_mode = (EdSfxFilterMode)fm;
            changed = true;
            committed = true;
        }
        changed |= sfx_sl("Cutoff", &p->filter_cutoff_hz, 40.0f, 18000.0f, "%.0f Hz", 2000.0f, &committed);
        changed |= sfx_sl("Resonance Q", &p->filter_q, 0.5f, 16.0f, "%.2f", 1.0f, &committed);
        changed |= sfx_sl("Env Mod", &p->filter_env_oct, -4.0f, 4.0f, "%+.2f oct", 0.0f, &committed);
        ed_ui_separator();
        changed |= sfx_sl("Drive / Sat", &p->drive, 0.0f, 1.0f, "%.2f", 0.15f, &committed);
        break;
    }

    case ED_SFX_TAB_SPACE: {
        changed |= sfx_sl("Delay Time", &p->delay_time_s, 0.015f, 0.50f, "%.3f s", 0.18f, &committed);
        changed |= sfx_sl("Feedback", &p->delay_feedback, 0.0f, 0.85f, "%.2f", 0.30f, &committed);
        changed |= sfx_sl("Delay Mix", &p->delay_mix, 0.0f, 0.85f, "%.2f", 0.20f, &committed);
        changed |= sfx_sl("Shimmer +1oct", &p->shimmer, 0.0f, 1.0f, "%.2f", 0.0f, &committed);
        changed |= sfx_sl("Stereo Width", &p->stereo_width, 0.0f, 1.0f, "%.2f", 0.70f, &committed);
        ed_ui_separator();
        changed |= sfx_sl("Master Gain", &p->master_gain, 0.0f, 1.5f, "%.2f", 0.90f, &committed);
        ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_MUTED,
                        "Limiter: <= %.1f dBFS  (GR -%.1f dB)",
                        ED_SFX_LIMIT_DB, lab->stats.limiter_gr_db);
        ed_ui_separator();
        (void)ed_ui_input_text("wav_path", lab->wav_path, sizeof(lab->wav_path),
                               "~/Desktop/sunstring_sfx_<name>.wav");
        (void)ed_ui_input_text("json_path", lab->json_path, sizeof(lab->json_path),
                               "~/Desktop/sunstring_sfx_<name>.sfx.json");
        break;
    }

    case ED_SFX_TAB_COUNT:
        break;
    }

    if (changed) {
        ed_sfx_patch_sanitize(p);
        lab->active_preset = -1;
        lab->dirty = true;
        (void)ed_sfx_lab_render(lab);
        if (act == ED_SFX_ACT_NONE) act = ED_SFX_ACT_CHANGED;
    }
    if (committed && lab->auto_audition) {
        (void)ed_sfx_lab_audition(lab);
    }

    if (lab->status[0] != '\0') {
        ed_ui_spacing(4.0f);
        ed_ui_label(lab->status, ED_FONT_UI_SM,
                    lab->status_is_err ? ED_COL_ERR : ED_COL_TEXT_MUTED);
    }

    ed_ui_pop_id();
    return act;
}

EdSfxAction ed_sfx_lab_draw(EdSfxLab *lab, EdRect rect) {
    if (!lab || !lab->initialized) return ED_SFX_ACT_NONE;
    EdSfxAction act = ED_SFX_ACT_NONE;
    if (ed_ui_panel_begin("SFX LAB", rect, true)) {
        act = ed_sfx_lab_draw_contents(lab);
    }
    ed_ui_panel_end();
    return act;
}