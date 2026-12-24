#ifndef BOW_AUDIO_MAC_H
#define BOW_AUDIO_MAC_H

/*
 * SUNSTRING (bow v6 / Wave 7) — 48 kHz Stereo Procedural Audio Engine & macOS Host
 *
 * Dual-compilable in pure C23 (-std=c23 -Wall -Wextra -Werror), Objective-C ARC
 * (-x objective-c -fobjc-arc -std=c23), and C++.
 *
 *   - audio_dsp.c : Pure C23, zero-asset, 64-voice procedural synth, 8x8 Hadamard
 *                   FDN alpine-valley reverb (+12 st Dawn shimmer), 5-bus mixer
 *                   with live peak meters, reactive D-modal generative music,
 *                   lock-free SPSC event ring (1024 x 32 B), wait-free triple-
 *                   buffered BowAudioFrame, and 1.5 ms lookahead soft-limiter
 *                   (strictly <= -1.0 dBFS). Zero heap allocs / locks / syscalls
 *                   on the audio render thread.
 *   - audio_mac.m : Thin AVAudioEngine + AVAudioSourceNode wrapper (captures ONLY
 *                   raw BowAudioDsp*), gracefully no-ops in headless mode, plus
 *                   frame-accurate offline 48 kHz stereo WAV recording helpers.
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "audio_abi.h"

#ifdef __cplusplus
extern "C" {
#endif

/* ============================================================================
 * 1. 5-Bus Mixer & Live Editor Meters
 * ============================================================================ */

typedef enum BowAudioMixBus {
    BOW_MIX_MASTER   = 0,
    BOW_MIX_SFX      = 1, /* covers FOLEY, SFX, FEEDBACK, CREATURES */
    BOW_MIX_MUSIC    = 2,
    BOW_MIX_AMBIENCE = 3,
    BOW_MIX_REVERB   = 4,
    BOW_MIX_COUNT    = 5
} BowAudioMixBus;

typedef struct BowAudioMix {
    float master;   /* default 0.85f, clamped [0, 2] */
    float sfx;      /* default 0.90f, clamped [0, 2] */
    float music;    /* default 0.85f, clamped [0, 2] */
    float ambience; /* default 0.75f, clamped [0, 2] */
    float reverb;   /* default 0.85f, clamped [0, 2] */
} BowAudioMix;

typedef struct BowAudioMeters {
    float    peak_l[BOW_MIX_COUNT]; /* decaying linear peak [0..1+] */
    float    peak_r[BOW_MIX_COUNT];
    float    rms_master;            /* smoothed master RMS (linear) */
    float    limiter_gr_db;         /* current limiter gain reduction in dB (<= 0) */
    float    intensity;             /* smoothed effective music intensity [0..1] */
    uint32_t active_voices;         /* 0..BOW_AUDIO_MAX_VOICES */
    uint32_t stolen_voices;         /* cumulative voice steals */
    uint32_t dropped_events;        /* cumulative SPSC ring overflows */
} BowAudioMeters;

static inline BowAudioMix audio_mix_default(void) {
    BowAudioMix m = { 0.85f, 0.90f, 0.85f, 0.75f, 0.85f };
    return m;
}

/* ============================================================================
 * 2. Pure-C23 DSP Engine API (audio_dsp.c)
 * ============================================================================ */

typedef struct BowAudioDsp BowAudioDsp;

/* Single-allocation lifecycle (never called on the audio thread). */
size_t       audio_dsp_size(void);
void         audio_dsp_init_inplace(BowAudioDsp *dsp, uint32_t seed);
BowAudioDsp *audio_dsp_create(uint32_t seed);
void         audio_dsp_destroy(BowAudioDsp *dsp);
void         audio_dsp_reset(BowAudioDsp *dsp, uint32_t seed);
/* Lock-free, RT-safe reset request consumed at the top of the next render call. */
void         audio_dsp_request_reset(BowAudioDsp *dsp);

/* Lock-free producer calls (main/sim thread -> audio thread). */
void     audio_dsp_set_frame(BowAudioDsp *dsp, const BowAudioFrame *frame);
bool     audio_dsp_push_event(BowAudioDsp *dsp, const BowAudioEvent *ev);
uint32_t audio_dsp_push_events(BowAudioDsp *dsp, const BowAudioEvent *events, uint32_t count);

/* Lock-free mixer & live meter access (Editor / main thread). */
void audio_dsp_set_mix(BowAudioDsp *dsp, const BowAudioMix *mix);
void audio_dsp_get_mix(const BowAudioDsp *dsp, BowAudioMix *out_mix);
void audio_dsp_set_muted(BowAudioDsp *dsp, bool muted);
bool audio_dsp_is_muted(const BowAudioDsp *dsp);
void audio_dsp_get_meters(const BowAudioDsp *dsp, BowAudioMeters *out_meters);

/* Real-time-safe render entry points (48 kHz, zero allocs/locks/syscalls). */
void audio_dsp_render_planar(BowAudioDsp *dsp, float *out_l, float *out_r, uint32_t n_frames);
void audio_dsp_render_interleaved(BowAudioDsp *dsp, float *out_lr, uint32_t n_frames);

/* Frame-accurate deterministic offline step for --record and tests.
 * Submits `frame` (optional) and `events[0..n_events)` (optional) directly, then
 * renders `n_frames` of interleaved stereo Float32 (`2 * n_frames` floats) into
 * `out_pcm_f32`. */
void audio_offline_step(BowAudioDsp *dsp,
                        const BowAudioFrame *frame,
                        const BowAudioEvent *events,
                        uint32_t n_events,
                        float *out_pcm_f32,
                        uint32_t n_frames);

/* ============================================================================
 * 3. macOS Live Audio Host & Offline WAV Recording (audio_mac.m)
 * ============================================================================ */

typedef struct BowAudioHost BowAudioHost;
typedef struct BowAudioWavWriter BowAudioWavWriter;

/* Creates the audio host. When `headless` is true (e.g. --shot, --bench*,
 * --no-audio) or if no audio output device is available, AVAudioEngine is not
 * started and live submit calls gracefully no-op (DSP stays usable offline). */
BowAudioHost *audio_mac_create(bool headless, uint32_t seed);
void          audio_mac_destroy(BowAudioHost *host);
bool          audio_mac_is_running(const BowAudioHost *host);
bool          audio_mac_is_headless(const BowAudioHost *host);
BowAudioDsp  *audio_mac_dsp(BowAudioHost *host);

/* Submit per-frame continuous state + queued events (safe in headless mode). */
void     audio_mac_set_frame(BowAudioHost *host, const BowAudioFrame *frame);
uint32_t audio_mac_push_events(BowAudioHost *host, const BowAudioEvent *events, uint32_t count);
void     audio_mac_submit(BowAudioHost *host,
                          const BowAudioFrame *frame,
                          const BowAudioEvent *events,
                          uint32_t count);

/* Mixer / mute / Editor peak meters (safe when host == NULL or headless). */
void audio_mac_set_mix(BowAudioHost *host, const BowAudioMix *mix);
void audio_mac_get_mix(const BowAudioHost *host, BowAudioMix *out_mix);
void audio_mac_set_muted(BowAudioHost *host, bool muted);
/* RT-safe "Stop All": requests voice/envelope/delay reset on the audio thread. */
void audio_mac_request_reset(BowAudioHost *host);
void audio_mac_get_meters(const BowAudioHost *host, BowAudioMeters *out_meters);

/* Optional lock-free, real-time-safe PCM tap (called on the audio IO thread;
 * must perform zero allocations, zero locks, zero syscalls, zero ObjC). */
typedef void (*BowAudioPcmTapFn)(void *userdata, const float *interleaved_lr, uint32_t n_frames);
void audio_mac_set_pcm_tap(BowAudioPcmTapFn fn, void *userdata);

/* Streaming 48 kHz stereo IEEE-float32 WAV writer (for frame-synced --record). */
BowAudioWavWriter *audio_wav_open(const char *path);
bool               audio_wav_write_f32(BowAudioWavWriter *w,
                                       const float *interleaved_lr,
                                       uint32_t n_frames);
bool               audio_wav_close(BowAudioWavWriter *w);

/* Convenience one-shot WAV write from an already-rendered interleaved buffer. */
bool audio_write_wav_f32(const char *path,
                         const float *interleaved_lr,
                         uint32_t n_frames);

/* Callback invoked once per simulation step by `audio_render_offline_wav`. */
typedef void (*BowAudioOfflineStepFn)(uint32_t step_idx,
                                      double time_s,
                                      BowAudioFrame *out_frame,
                                      BowAudioEvent *out_events,
                                      uint32_t max_events,
                                      uint32_t *out_n_events,
                                      void *userdata);

/* Renders `total_steps` at `step_hz` (e.g. 60 or 120 Hz, exact fractional
 * 48 kHz frame accumulation) to a 48 kHz stereo Float32 WAV file at `path`. */
bool audio_render_offline_wav(const char *path,
                              const BowAudioMix *mix,
                              uint32_t step_hz,
                              uint32_t total_steps,
                              uint32_t seed,
                              BowAudioOfflineStepFn step_fn,
                              void *userdata);

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* BOW_AUDIO_MAC_H */
