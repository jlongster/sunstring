#ifndef BOW_ED_SFX_LAB_H
#define BOW_ED_SFX_LAB_H

/*
 * bow — In-Engine Procedural SFX & Synth Patch Designer (`ed_sfx_lab.h`)
 *
 * sfxr x Teenage Engineering in SUNSTRING's dark-obsidian & golden-hour theme.
 *
 *   - Offline / instant 48 kHz stereo synth engine (up to 4.0 s, reusable float
 *     buffer, zero external deps, zero allocations per render, deterministic
 *     from `patch.seed`, soft-limited strictly <= -1.0 dBFS, 0 NaN):
 *       * 2 oscillators: Sine / Tri / Saw (PolyBLEP) / Square (PolyBLEP) /
 *         FM-Bell / Karplus-Pluck, 30..4000 Hz, detune (cents), shape, mix.
 *       * Pitch envelope: start/end semitones (-48..+48) + exponential decay.
 *       * Noise generator: White / Pink / Crackle + mix.
 *       * Resonant TPT-ZDF SVF filter: LP / BP / HP, cutoff, Q, env-mod (oct).
 *       * ADSR + Hold amplitude envelope + explicit duration (0.05..4.0 s).
 *       * Soft-clip drive / saturation (gain-compensated).
 *       * Stereo ping-pong delay + dual-head +1 oct shimmer tail + width.
 *       * Master gain + soft-knee limiter (<= -1.0 dBFS ceiling).
 *   - 8 SUNSTRING presets (D tonal center, mapped to `audio_abi.h` SFX_* cues):
 *       Oathwood Twang, Solar Detonation, Vortex Singularity, Dawn War-Horn,
 *       Relic Chime, Cleat-Chain Snap, Rift Thunder, Cinder Snarl.
 *   - Actions: Audition (`on_play_pcm` callback + `NSSound` temp-WAV fallback +
 *     optional `on_viz_push` hook), Randomize, Mutate +/-15%, atomic 48 kHz
 *     16-bit stereo RIFF WAV export, and atomic `.sfx.json` Save/Load.
 *   - Live 256-point stereo min/max + RMS waveform & ADSR envelope curve canvas
 *     drawn via `ed_ui` SDF primitives.
 *
 * Invariants:
 *   - Pure C23 / ObjC-ARC ABI. Zero 3-lane vectors (no float[3] / float3).
 *   - Depends only on `audio_abi.h` and `ed_ui.h`.
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "audio_abi.h"
#include "ed_ui.h"

#ifdef __cplusplus
extern "C" {
#endif

/* -------------------------------------------------------------------------- */
/* 1. Constants & Enums                                                       */
/* -------------------------------------------------------------------------- */

#define ED_SFX_SCHEMA             1u
#define ED_SFX_SAMPLE_RATE        BOW_AUDIO_SAMPLE_RATE /* 48000 Hz */
#define ED_SFX_CHANNELS           2u
#define ED_SFX_MAX_DURATION_S     4.0f
#define ED_SFX_MIN_DURATION_S     0.05f
#define ED_SFX_MAX_FRAMES         (ED_SFX_SAMPLE_RATE * 4u) /* 192000 frames */
#define ED_SFX_WAVE_PTS           256u
#define ED_SFX_DELAY_CAP          32768u /* power-of-2 (~0.682 s @ 48 kHz) */
#define ED_SFX_DELAY_MASK         (ED_SFX_DELAY_CAP - 1u)
#define ED_SFX_KS_CAP             2048u  /* power-of-2 (down to 23.4 Hz) */
#define ED_SFX_KS_MASK            (ED_SFX_KS_CAP - 1u)
#define ED_SFX_LIMIT_DB           (-1.0f)
#define ED_SFX_LIMIT_CEIL         0.890f /* -1.012 dBFS (strictly <= -1.0 dBFS) */
#define ED_SFX_NAME_MAX           48u
#define ED_SFX_PATH_MAX           512u
#define ED_SFX_STATUS_MAX         160u

typedef enum : uint8_t {
    ED_SFX_WAVE_SINE    = 0u,
    ED_SFX_WAVE_TRI     = 1u,
    ED_SFX_WAVE_SAW     = 2u,
    ED_SFX_WAVE_SQUARE  = 3u,
    ED_SFX_WAVE_FM_BELL = 4u,
    ED_SFX_WAVE_KARPLUS = 5u,
    ED_SFX_WAVE_COUNT   = 6u
} EdSfxWave;

typedef enum : uint8_t {
    ED_SFX_NOISE_WHITE   = 0u,
    ED_SFX_NOISE_PINK    = 1u,
    ED_SFX_NOISE_CRACKLE = 2u,
    ED_SFX_NOISE_COUNT   = 3u
} EdSfxNoise;

typedef enum : uint8_t {
    ED_SFX_FILTER_LP    = 0u,
    ED_SFX_FILTER_BP    = 1u,
    ED_SFX_FILTER_HP    = 2u,
    ED_SFX_FILTER_COUNT = 3u
} EdSfxFilterMode;

typedef enum : uint8_t {
    ED_SFX_PRESET_OATHWOOD_TWANG     = 0u,
    ED_SFX_PRESET_SOLAR_DETONATION   = 1u,
    ED_SFX_PRESET_VORTEX_SINGULARITY = 2u,
    ED_SFX_PRESET_DAWN_WAR_HORN      = 3u,
    ED_SFX_PRESET_RELIC_CHIME        = 4u,
    ED_SFX_PRESET_CLEAT_CHAIN_SNAP   = 5u,
    ED_SFX_PRESET_RIFT_THUNDER       = 6u,
    ED_SFX_PRESET_CINDER_SNARL       = 7u,
    ED_SFX_PRESET_COUNT              = 8u
} EdSfxPreset;

typedef enum : uint8_t {
    ED_SFX_TAB_OSC    = 0u,
    ED_SFX_TAB_ENV    = 1u,
    ED_SFX_TAB_FILTER = 2u,
    ED_SFX_TAB_SPACE  = 3u,
    ED_SFX_TAB_COUNT  = 4u
} EdSfxTab;

typedef enum : uint8_t {
    ED_SFX_ACT_NONE       = 0u,
    ED_SFX_ACT_CHANGED    = 1u,
    ED_SFX_ACT_PRESET     = 2u,
    ED_SFX_ACT_AUDITION   = 3u,
    ED_SFX_ACT_RANDOMIZED = 4u,
    ED_SFX_ACT_MUTATED    = 5u,
    ED_SFX_ACT_EXPORTED   = 6u,
    ED_SFX_ACT_SAVED      = 7u,
    ED_SFX_ACT_LOADED     = 8u
} EdSfxAction;

/* -------------------------------------------------------------------------- */
/* 2. Patch, Render Stats & Callbacks                                         */
/* -------------------------------------------------------------------------- */

typedef struct EdSfxPatch {
    char            name[ED_SFX_NAME_MAX];
    uint32_t        cue_id;             /* optional SFX_* from audio_abi.h */
    uint32_t        seed;               /* deterministic PRNG seed */

    /* Oscillator 1 & 2 */
    EdSfxWave       osc1_wave;
    EdSfxWave       osc2_wave;
    EdSfxNoise      noise_type;
    EdSfxFilterMode filter_mode;

    float           osc1_freq_hz;       /* [30, 4000] Hz */
    float           osc2_freq_hz;       /* [30, 4000] Hz */
    float           osc1_detune_cents;  /* [-100, +100] cents */
    float           osc2_detune_cents;  /* [-100, +100] cents */
    float           osc_mix;            /* [0, 1] 0 = Osc1, 1 = Osc2 */
    float           osc_shape;          /* [0, 1] PW / FM index / KS damping */

    /* Pitch envelope */
    float           pitch_start_st;     /* [-48, +48] semitones */
    float           pitch_end_st;       /* [-48, +48] semitones */
    float           pitch_decay_s;      /* [0.005, 2.0] s */

    /* Noise generator */
    float           noise_mix;          /* [0, 1] */

    /* Resonant TPT-ZDF SVF filter */
    float           filter_cutoff_hz;   /* [40, 18000] Hz */
    float           filter_q;           /* [0.5, 16.0] */
    float           filter_env_oct;     /* [-4.0, +4.0] octaves */

    /* ADSR + Hold amplitude envelope & total buffer length */
    float           env_attack_s;       /* [0.001, 1.5] s */
    float           env_decay_s;        /* [0.005, 2.0] s */
    float           env_sustain;        /* [0.0, 1.0] */
    float           env_hold_s;         /* [0.0, 2.0] s */
    float           env_release_s;      /* [0.005, 2.5] s */
    float           duration_s;         /* [0.05, 4.0] s (includes delay tail) */

    /* Saturation, stereo shimmer/delay tail & master */
    float           drive;              /* [0.0, 1.0] */
    float           delay_time_s;       /* [0.015, 0.50] s */
    float           delay_feedback;     /* [0.0, 0.85] */
    float           delay_mix;          /* [0.0, 0.85] */
    float           shimmer;            /* [0.0, 1.0] +1 oct feedback blend */
    float           stereo_width;       /* [0.0, 1.0] */
    float           master_gain;        /* [0.0, 1.5] (pre soft-limiter) */
} EdSfxPatch;

typedef struct EdSfxRenderStats {
    uint32_t frames;
    uint32_t nan_count;     /* always 0 after sanitizer */
    float    duration_s;
    float    peak_lin;      /* max |L|, |R| */
    float    peak_db;       /* dBFS, <= -1.0 */
    float    rms_db;        /* combined stereo RMS dBFS */
    float    limiter_gr_db; /* max gain reduction in dB (>= 0) */
    float    render_ms;     /* wall-clock render time in ms */
} EdSfxRenderStats;

/* Optional audition playback callback (48 kHz interleaved stereo float). */
typedef void (*EdSfxPlayPcmFn)(const float *interleaved_lr,
                               uint32_t frames,
                               uint32_t sample_rate,
                               void *userdata);

/* Optional live visualizer push hook (e.g. forwarding to ed_audio_viz_push_pcm). */
typedef void (*EdSfxVizPushFn)(void *userdata,
                               const float *interleaved_lr,
                               uint32_t frames);

typedef struct EdSfxLab {
    EdSfxPatch       patch;
    EdSfxRenderStats stats;

    /* Reusable heap-allocated DSP buffers (allocated once in init, freed in shutdown) */
    float           *pcm;        /* ED_SFX_MAX_FRAMES * 2 interleaved L/R */
    float           *delay_l;    /* ED_SFX_DELAY_CAP */
    float           *delay_r;    /* ED_SFX_DELAY_CAP */
    uint32_t         pcm_cap_frames;
    uint32_t         pcm_frames;

    /* Precomputed 256-point waveform summary for crisp live canvas drawing */
    float            wave_min_l[ED_SFX_WAVE_PTS];
    float            wave_max_l[ED_SFX_WAVE_PTS];
    float            wave_min_r[ED_SFX_WAVE_PTS];
    float            wave_max_r[ED_SFX_WAVE_PTS];
    float            wave_rms[ED_SFX_WAVE_PTS];

    /* Callbacks */
    EdSfxPlayPcmFn   on_play_pcm;
    void            *play_user;
    EdSfxVizPushFn   on_viz_push;
    void            *viz_user;

    /* UI & audition state */
    uint32_t         rng_state;
    int32_t          active_preset; /* 0..7, or -1 when custom/modified */
    int32_t          active_tab;    /* EdSfxTab */
    float            playhead_s;
    float            status_timer_s;
    bool             initialized;
    bool             needs_render;
    bool             dirty;
    bool             playing;
    bool             auto_audition;
    bool             show_adsr_overlay;
    bool             show_pitch_overlay;
    bool             status_is_err;

    char             wav_path[ED_SFX_PATH_MAX];
    char             json_path[ED_SFX_PATH_MAX];
    char             last_export_path[ED_SFX_PATH_MAX];
    char             status[ED_SFX_STATUS_MAX];
} EdSfxLab;

/* -------------------------------------------------------------------------- */
/* 3. Lifecycle, Callbacks & Metadata                                         */
/* -------------------------------------------------------------------------- */

bool ed_sfx_lab_init(EdSfxLab *lab);
void ed_sfx_lab_shutdown(EdSfxLab *lab);

void ed_sfx_lab_set_play_cb(EdSfxLab *lab, EdSfxPlayPcmFn fn, void *userdata);
void ed_sfx_lab_set_viz_cb(EdSfxLab *lab, EdSfxVizPushFn fn, void *userdata);

const char *ed_sfx_wave_name(EdSfxWave w);
const char *ed_sfx_noise_name(EdSfxNoise n);
const char *ed_sfx_filter_name(EdSfxFilterMode m);
const char *ed_sfx_preset_name(EdSfxPreset p);
const char *ed_sfx_preset_short_name(EdSfxPreset p);

/* -------------------------------------------------------------------------- */
/* 4. Presets, Patch Math, Randomize & Mutate                                 */
/* -------------------------------------------------------------------------- */

void  ed_sfx_patch_fill_preset(EdSfxPatch *out, EdSfxPreset preset);
void  ed_sfx_patch_sanitize(EdSfxPatch *p);
float ed_sfx_patch_eval_adsr(const EdSfxPatch *p, float t_s);
float ed_sfx_patch_eval_pitch_st(const EdSfxPatch *p, float t_s);

void  ed_sfx_lab_load_preset(EdSfxLab *lab, EdSfxPreset preset);
void  ed_sfx_lab_randomize(EdSfxLab *lab);
void  ed_sfx_lab_mutate(EdSfxLab *lab, float amount /* e.g. 0.15f for +/-15% */);

/* -------------------------------------------------------------------------- */
/* 5. Offline 48 kHz Stereo Synth Engine & Audition                           */
/* -------------------------------------------------------------------------- */

/* Renders `patch` into caller-provided interleaved stereo float buffer.
 * `scratch_delay_l/r` are optional (each ED_SFX_DELAY_CAP floats); if NULL and
 * delay_mix > 0, temporary scratch is allocated and freed for the call. */
uint32_t ed_sfx_render_patch(const EdSfxPatch *patch,
                             float *out_interleaved_lr,
                             uint32_t max_frames,
                             float *scratch_delay_l,
                             float *scratch_delay_r,
                             EdSfxRenderStats *out_stats);

/* Renders `lab->patch` into `lab->pcm` (zero alloc) & refreshes 256-pt wave. */
uint32_t ed_sfx_lab_render(EdSfxLab *lab);

/* Auditions current patch (renders if dirty). Uses `on_play_pcm` if set, else
 * plays a temp WAV via NSSound. Also pushes PCM to `on_viz_push` if set. */
bool ed_sfx_lab_audition(EdSfxLab *lab);
void ed_sfx_lab_stop_audition(EdSfxLab *lab);

/* -------------------------------------------------------------------------- */
/* 6. Atomic RIFF WAV Export & `.sfx.json` Persistence                        */
/* -------------------------------------------------------------------------- */

/* Writes 48 kHz 16-bit stereo PCM RIFF WAV atomically (mkstemp + fsync + rename). */
bool ed_sfx_write_wav_f32(const char *path,
                          const float *interleaved_lr,
                          uint32_t frames,
                          uint32_t sample_rate);

/* Exports `lab->pcm` to `path`, or `~/Desktop/sunstring_sfx_<slug>.wav` if NULL/empty. */
bool ed_sfx_lab_export_wav(EdSfxLab *lab, const char *path);

/* Saves/loads `lab->patch` as `.sfx.json` (atomic write).
 * If `path` is NULL/empty, uses `lab->json_path` or `~/Desktop/sunstring_sfx_<slug>.sfx.json`. */
bool ed_sfx_lab_save_json(EdSfxLab *lab, const char *path);
bool ed_sfx_lab_load_json(EdSfxLab *lab, const char *path);

/* -------------------------------------------------------------------------- */
/* 7. Immediate-Mode UI (ed_ui)                                               */
/* -------------------------------------------------------------------------- */

/* Standalone scrollable panel wrapper. */
EdSfxAction ed_sfx_lab_draw(EdSfxLab *lab, EdRect rect);

/* Drop-in contents for an already-open ed_ui panel. */
EdSfxAction ed_sfx_lab_draw_contents(EdSfxLab *lab);

/* Reusable 256-point stereo waveform + ADSR/pitch envelope canvas. */
void ed_sfx_lab_draw_waveform(const EdSfxLab *lab, EdRect rect);

/* Reusable standalone ADSR envelope curve canvas. */
void ed_sfx_lab_draw_adsr(const EdSfxPatch *patch, EdRect rect);

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* BOW_ED_SFX_LAB_H */