#ifndef BOW_ED_AUDIO_VIZ_H
#define BOW_ED_AUDIO_VIZ_H

/*
 * bow — Live Audio Oscilloscope, 32-Band Spectrum & Loudness Visualizer (`ed_audio_viz.h`)
 *
 * - Lock-free, wait-free, allocation-free PCM push from the 48 kHz audio render
 *   thread via `ed_audio_viz_push_pcm(viz, interleaved_lr, frames)`.
 * - Real-time stereo oscilloscope (rising zero-crossing trigger, Overlay/Split,
 *   Freeze toggle).
 * - 32-band log-spaced spectrum analyzer backed by a compact in-file 512-point
 *   radix-2 Cooley-Tukey FFT (zero external deps, Hann window, smooth attack/
 *   release ballistics, and smooth peak-hold caps).
 * - L/R VU (RMS) + dBFS peak-hold meters + K-weighted momentary (400 ms) and
 *   short-term (3 s) LUFS-approx readouts, with optional `BowAudioMeters` badge
 *   (active voices & limiter gain reduction).
 * - 1-click `Export 10s Preview WAV` hook: invokes `export_cb` when registered,
 *   or falls back to streaming 10 s of live PCM from the UI thread through
 *   `audio_wav_open` / `audio_wav_write_f32` / `audio_wav_close` (zero I/O on
 *   the audio thread).
 * - Drawn via `ed_ui` with a warm golden-hour amber -> crimson peak gradient.
 * - Pure C23 / ObjC-ARC ABI. Zero 3-lane vectors.
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "audio_abi.h"
#include "audio_mac.h"
#include "ed_ui.h"

#ifdef __cplusplus
extern "C" {
#endif

#define ED_AUDIO_VIZ_RING_FRAMES   4096u   /* power of 2 (~85.3 ms @ 48 kHz) */
#define ED_AUDIO_VIZ_RING_MASK     (ED_AUDIO_VIZ_RING_FRAMES - 1u)
#define ED_AUDIO_VIZ_FFT_N         512u    /* radix-2 FFT size */
#define ED_AUDIO_VIZ_FFT_BINS      (ED_AUDIO_VIZ_FFT_N / 2u)
#define ED_AUDIO_VIZ_BANDS         32u     /* log-spaced spectrum bands */
#define ED_AUDIO_VIZ_SCOPE_SAMPLES 256u    /* displayed waveform window */
#define ED_AUDIO_VIZ_DB_FLOOR      (-60.0f)
#define ED_AUDIO_VIZ_EXPORT_SEC    10.0f
#define ED_AUDIO_VIZ_PATH_MAX      512u
#define ED_AUDIO_VIZ_STATUS_MAX    160u

/* Callback invoked on 1-click "Export 10s Preview WAV". Return true on success. */
typedef bool (*EdAudioVizExportFn)(const char *out_path, float duration_s, void *userdata);

typedef struct EdAudioVizBiquad {
    float b0, b1, b2, a1, a2;
    float z1_l, z2_l, z1_r, z2_r;
} EdAudioVizBiquad;

typedef struct EdAudioViz {
    /* Lock-free SPSC ring (producer: audio thread, consumer: UI thread).
     * Accessed via __atomic_* acquire/release on 32-bit counters. */
    float    ring_l[ED_AUDIO_VIZ_RING_FRAMES];
    float    ring_r[ED_AUDIO_VIZ_RING_FRAMES];
    uint32_t write_pos;        /* monotonically wrapping frame counter */
    uint32_t read_pos;         /* UI thread last-consumed frame counter */
    uint32_t latched_pk_l_u32; /* atomic max |L| (IEEE-754 non-neg float bits) */
    uint32_t latched_pk_r_u32; /* atomic max |R| (IEEE-754 non-neg float bits) */

    /* Precomputed 512-pt Hann window & radix-2 FFT twiddles */
    float    hann[ED_AUDIO_VIZ_FFT_N];
    float    tw_cos[ED_AUDIO_VIZ_FFT_BINS];
    float    tw_sin[ED_AUDIO_VIZ_FFT_BINS];
    uint32_t sample_rate;

    /* Oscilloscope snapshot (UI thread) */
    float    scope_l[ED_AUDIO_VIZ_SCOPE_SAMPLES];
    float    scope_r[ED_AUDIO_VIZ_SCOPE_SAMPLES];

    /* 32-band log-spaced spectrum state (normalized [0, 1] over [DB_FLOOR, 0]) */
    float    band_val[ED_AUDIO_VIZ_BANDS];
    float    band_peak[ED_AUDIO_VIZ_BANDS];
    float    band_hold_s[ED_AUDIO_VIZ_BANDS];
    float    band_hz[ED_AUDIO_VIZ_BANDS];

    /* L/R VU (RMS), instantaneous peak, and peak-hold (linear & dBFS) */
    float    rms_sq_l;
    float    rms_sq_r;
    float    vu_db_l;
    float    vu_db_r;
    float    peak_db_l;
    float    peak_db_r;
    float    hold_db_l;
    float    hold_db_r;
    float    hold_timer_l;
    float    hold_timer_r;
    float    max_db_l;         /* latched until reset */
    float    max_db_r;

    /* K-weighted LUFS approximation (ITU-R BS.1770-style 2-stage biquad) */
    EdAudioVizBiquad kw_shelf;
    EdAudioVizBiquad kw_hpf;
    float    lufs_ms_m;        /* 400 ms momentary mean-square */
    float    lufs_ms_s;        /* 3.0 s short-term mean-square */
    float    lufs_momentary;   /* LUFS, clamped >= -70 */
    float    lufs_short;       /* LUFS, clamped >= -70 */

    /* Optional external mixer/DSP telemetry */
    BowAudioMeters ext_meters;
    bool           has_ext_meters;

    /* UI flags */
    bool     initialized;
    bool     frozen;
    bool     split_scope;
    bool     trigger_lock;
    bool     clip_l;
    bool     clip_r;
    bool     status_is_err;

    /* 1-click 10 s WAV preview export hook + live-capture fallback */
    EdAudioVizExportFn export_cb;
    void              *export_user;
    BowAudioWavWriter *rec_writer;
    uint32_t           rec_frames_done;
    uint32_t           rec_frames_target;
    float              status_timer_s;
    char               export_path[ED_AUDIO_VIZ_PATH_MAX];
    char               last_export_path[ED_AUDIO_VIZ_PATH_MAX];
    char               status[ED_AUDIO_VIZ_STATUS_MAX];
} EdAudioViz;

/* Lifecycle */
void ed_audio_viz_init(EdAudioViz *viz, uint32_t sample_rate);
void ed_audio_viz_shutdown(EdAudioViz *viz);
void ed_audio_viz_reset_peaks(EdAudioViz *viz);

/* Real-time-safe producer (audio render thread -> visualizer ring).
 * Zero allocations, zero locks, zero syscalls, zero ObjC. */
void ed_audio_viz_push_pcm(EdAudioViz *viz, const float *interleaved_lr, uint32_t frames);

/* Optional telemetry & 1-click 10 s WAV export hook (main/UI thread). */
void ed_audio_viz_set_meters(EdAudioViz *viz, const BowAudioMeters *meters);
void ed_audio_viz_set_export_cb(EdAudioViz *viz, EdAudioVizExportFn fn, void *userdata);
void ed_audio_viz_set_export_path(EdAudioViz *viz, const char *path);
bool ed_audio_viz_trigger_export(EdAudioViz *viz);
void ed_audio_viz_cancel_export(EdAudioViz *viz);

/* Consumer step (called automatically by `ed_audio_viz_draw`; safe headless). */
void ed_audio_viz_update(EdAudioViz *viz, float dt);

/* Immediate-mode draw via `ed_ui`.
 * Note: `ed_ui` uses a global frame context, so `ui` is reserved and may be NULL. */
void ed_audio_viz_draw(EdAudioViz *viz, void *ui, EdRect rect);

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* BOW_ED_AUDIO_VIZ_H */
