/*
 * SUNSTRING (bow v6 / Wave 7) — macOS AVAudioEngine Host & Offline WAV Recorder
 *
 * The AVAudioSourceNode render block captures ONLY the raw `BowAudioDsp *`
 * pointer: zero ObjC messaging, zero ARC retain/release, zero locks, zero heap
 * allocations, and zero syscalls on the real-time audio IO thread.
 *
 * Compile: clang -x objective-c -std=c23 -fobjc-arc -O3 -Wall -Wextra -Werror -c audio_mac.m
 * Link:    -framework AVFoundation -framework Foundation
 */

#import <AVFoundation/AVFoundation.h>
#import <Foundation/Foundation.h>

#include "audio_mac.h"

#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static _Atomic(BowAudioPcmTapFn) g_pcm_tap_fn = NULL;
static _Atomic(void *)           g_pcm_tap_user = NULL;

void audio_mac_set_pcm_tap(BowAudioPcmTapFn fn, void *userdata) {
    if (!fn) {
        atomic_store_explicit(&g_pcm_tap_fn, NULL, memory_order_release);
        atomic_store_explicit(&g_pcm_tap_user, NULL, memory_order_release);
    } else {
        atomic_store_explicit(&g_pcm_tap_user, userdata, memory_order_release);
        atomic_store_explicit(&g_pcm_tap_fn, fn, memory_order_release);
    }
}

static inline void audio_mac_emit_tap_planar(const float *l, const float *r, uint32_t n) {
    BowAudioPcmTapFn fn = atomic_load_explicit(&g_pcm_tap_fn, memory_order_acquire);
    if (!fn) return;
    void *user = atomic_load_explicit(&g_pcm_tap_user, memory_order_acquire);
    float tmp[256u * 2u];
    uint32_t off = 0u;
    while (off < n) {
        uint32_t chunk = (n - off > 256u) ? 256u : (n - off);
        for (uint32_t i = 0u; i < chunk; ++i) {
            tmp[i * 2u + 0u] = l[off + i];
            tmp[i * 2u + 1u] = r[off + i];
        }
        fn(user, tmp, chunk);
        off += chunk;
    }
}

static inline void audio_mac_emit_tap_interleaved(const float *lr, uint32_t n) {
    BowAudioPcmTapFn fn = atomic_load_explicit(&g_pcm_tap_fn, memory_order_acquire);
    if (!fn) return;
    void *user = atomic_load_explicit(&g_pcm_tap_user, memory_order_acquire);
    fn(user, lr, n);
}

/* ============================================================================
 * 1. Live AVAudioEngine Host
 * ============================================================================ */

struct BowAudioHost {
    BowAudioDsp *dsp;
    void        *engine_ref; /* CFBridgingRetain(AVAudioEngine *) */
    void        *source_ref; /* CFBridgingRetain(AVAudioSourceNode *) */
    bool         headless;
    bool         running;
};

static bool audio_mac_start_engine(BowAudioHost *host) {
    @autoreleasepool {
        AVAudioEngine *engine = [[AVAudioEngine alloc] init];
        if (!engine) return false;

        AVAudioOutputNode *outNode = engine.outputNode;
        AVAudioFormat *hwFmt = [outNode outputFormatForBus:0];
        if (!hwFmt || hwFmt.sampleRate <= 0.0 || hwFmt.channelCount == 0) {
            return false; /* No output device (headless / CI): gracefully no-op */
        }

        AVAudioFormat *srcFmt = [[AVAudioFormat alloc]
            initWithCommonFormat:AVAudioPCMFormatFloat32
                      sampleRate:(double)BOW_AUDIO_SAMPLE_RATE
                        channels:2
                     interleaved:NO];
        if (!srcFmt) return false;

        /* Capture ONLY the raw C pointer (never `host` or any ObjC object). */
        BowAudioDsp *rawDsp = host->dsp;
        AVAudioSourceNode *srcNode = [[AVAudioSourceNode alloc]
            initWithFormat:srcFmt
               renderBlock:^OSStatus(BOOL *isSilence,
                                     const AudioTimeStamp *timestamp,
                                     AVAudioFrameCount frameCount,
                                     AudioBufferList *outputData) {
            (void)timestamp;
            if (!outputData || outputData->mNumberBuffers == 0 || frameCount == 0) {
                if (isSilence) *isSilence = YES;
                return noErr;
            }
            if (outputData->mNumberBuffers >= 2) {
                float *l = (float *)outputData->mBuffers[0].mData;
                float *r = (float *)outputData->mBuffers[1].mData;
                if (l && r) {
                    audio_dsp_render_planar(rawDsp, l, r, (uint32_t)frameCount);
                    audio_mac_emit_tap_planar(l, r, (uint32_t)frameCount);
                    if (isSilence) *isSilence = NO;
                    return noErr;
                }
            } else if (outputData->mBuffers[0].mNumberChannels == 2 &&
                       outputData->mBuffers[0].mData != NULL) {
                float *lr = (float *)outputData->mBuffers[0].mData;
                audio_dsp_render_interleaved(rawDsp, lr, (uint32_t)frameCount);
                audio_mac_emit_tap_interleaved(lr, (uint32_t)frameCount);
                if (isSilence) *isSilence = NO;
                return noErr;
            }
            for (UInt32 b = 0; b < outputData->mNumberBuffers; ++b) {
                if (outputData->mBuffers[b].mData) {
                    memset(outputData->mBuffers[b].mData, 0, outputData->mBuffers[b].mDataByteSize);
                }
            }
            if (isSilence) *isSilence = YES;
            return noErr;
        }];
        if (!srcNode) return false;

        [engine attachNode:srcNode];
        [engine connect:srcNode to:engine.mainMixerNode format:srcFmt];
        [engine prepare];

        NSError *err = nil;
        if (![engine startAndReturnError:&err]) {
            (void)err;
            [engine detachNode:srcNode];
            return false;
        }

        host->engine_ref = (void *)CFBridgingRetain(engine);
        host->source_ref = (void *)CFBridgingRetain(srcNode);
        host->running = true;
        return true;
    }
}

BowAudioHost *audio_mac_create(bool headless, uint32_t seed) {
    BowAudioHost *host = (BowAudioHost *)calloc(1u, sizeof(BowAudioHost));
    if (!host) return NULL;

    host->dsp = audio_dsp_create(seed);
    if (!host->dsp) {
        free(host);
        return NULL;
    }

    host->headless = headless;
    host->running = false;
    if (!headless) {
        if (!audio_mac_start_engine(host)) {
            /* Fall back silently to headless mode when no audio hardware exists. */
            host->headless = true;
            host->running = false;
        }
    }
    return host;
}

void audio_mac_destroy(BowAudioHost *host) {
    if (!host) return;
    @autoreleasepool {
        if (host->engine_ref) {
            AVAudioEngine *engine = CFBridgingRelease(host->engine_ref);
            host->engine_ref = NULL;
            [engine stop];
            if (host->source_ref) {
                AVAudioSourceNode *src = CFBridgingRelease(host->source_ref);
                host->source_ref = NULL;
                [engine detachNode:src];
            }
        } else if (host->source_ref) {
            (void)CFBridgingRelease(host->source_ref);
            host->source_ref = NULL;
        }
    }
    host->running = false;
    audio_dsp_destroy(host->dsp);
    host->dsp = NULL;
    free(host);
}

bool audio_mac_is_running(const BowAudioHost *host) {
    return host != NULL && host->running;
}

bool audio_mac_is_headless(const BowAudioHost *host) {
    return host == NULL || host->headless;
}

BowAudioDsp *audio_mac_dsp(BowAudioHost *host) {
    return host ? host->dsp : NULL;
}

void audio_mac_set_frame(BowAudioHost *host, const BowAudioFrame *frame) {
    if (!host || !host->running || !frame) return;
    audio_dsp_set_frame(host->dsp, frame);
}

uint32_t audio_mac_push_events(BowAudioHost *host, const BowAudioEvent *events, uint32_t count) {
    if (!host || !host->running || !events || count == 0u) return 0u;
    return audio_dsp_push_events(host->dsp, events, count);
}

void audio_mac_submit(BowAudioHost *host,
                      const BowAudioFrame *frame,
                      const BowAudioEvent *events,
                      uint32_t count) {
    if (!host || !host->running) return;
    if (frame) audio_dsp_set_frame(host->dsp, frame);
    if (events && count > 0u) (void)audio_dsp_push_events(host->dsp, events, count);
}

void audio_mac_set_mix(BowAudioHost *host, const BowAudioMix *mix) {
    if (!host || !host->dsp || !mix) return;
    audio_dsp_set_mix(host->dsp, mix);
}

void audio_mac_get_mix(const BowAudioHost *host, BowAudioMix *out_mix) {
    if (!out_mix) return;
    audio_dsp_get_mix(host ? host->dsp : NULL, out_mix);
}

void audio_mac_set_muted(BowAudioHost *host, bool muted) {
    if (!host || !host->dsp) return;
    audio_dsp_set_muted(host->dsp, muted);
}

void audio_mac_request_reset(BowAudioHost *host) {
    if (!host || !host->dsp) return;
    if (host->running) {
        audio_dsp_request_reset(host->dsp);
    } else {
        audio_dsp_reset(host->dsp, 0u);
    }
}

void audio_mac_get_meters(const BowAudioHost *host, BowAudioMeters *out_meters) {
    if (!out_meters) return;
    audio_dsp_get_meters(host ? host->dsp : NULL, out_meters);
}

/* ============================================================================
 * 2. 48 kHz Stereo IEEE-Float32 WAV Writer (for --record & offline tests)
 * ============================================================================ */

struct BowAudioWavWriter {
    FILE    *fp;
    uint64_t data_bytes;
    bool     ok;
};

static void put_le16(uint8_t *p, uint16_t v) {
    p[0] = (uint8_t)(v & 0xFFu);
    p[1] = (uint8_t)((v >> 8) & 0xFFu);
}

static void put_le32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v & 0xFFu);
    p[1] = (uint8_t)((v >> 8) & 0xFFu);
    p[2] = (uint8_t)((v >> 16) & 0xFFu);
    p[3] = (uint8_t)((v >> 24) & 0xFFu);
}

static bool wav_write_header(FILE *fp, uint32_t data_bytes) {
    const uint16_t channels = 2u;
    const uint32_t sample_rate = BOW_AUDIO_SAMPLE_RATE;
    const uint16_t bits_per_sample = 32u;
    const uint16_t block_align = (uint16_t)(channels * (bits_per_sample / 8u));
    const uint32_t byte_rate = sample_rate * (uint32_t)block_align;
    const uint32_t riff_size = 36u + data_bytes;

    uint8_t hdr[44];
    memcpy(hdr + 0, "RIFF", 4);
    put_le32(hdr + 4, riff_size);
    memcpy(hdr + 8, "WAVE", 4);
    memcpy(hdr + 12, "fmt ", 4);
    put_le32(hdr + 16, 16u);            /* PCM/IEEE float fmt chunk size */
    put_le16(hdr + 20, 3u);             /* WAVE_FORMAT_IEEE_FLOAT */
    put_le16(hdr + 22, channels);
    put_le32(hdr + 24, sample_rate);
    put_le32(hdr + 28, byte_rate);
    put_le16(hdr + 32, block_align);
    put_le16(hdr + 34, bits_per_sample);
    memcpy(hdr + 36, "data", 4);
    put_le32(hdr + 40, data_bytes);
    return fwrite(hdr, 1u, sizeof(hdr), fp) == sizeof(hdr);
}

BowAudioWavWriter *audio_wav_open(const char *path) {
    if (!path || path[0] == '\0') return NULL;
    FILE *fp = fopen(path, "wb");
    if (!fp) return NULL;
    if (!wav_write_header(fp, 0u)) {
        fclose(fp);
        return NULL;
    }
    BowAudioWavWriter *w = (BowAudioWavWriter *)calloc(1u, sizeof(BowAudioWavWriter));
    if (!w) {
        fclose(fp);
        return NULL;
    }
    w->fp = fp;
    w->data_bytes = 0u;
    w->ok = true;
    return w;
}

bool audio_wav_write_f32(BowAudioWavWriter *w,
                         const float *interleaved_lr,
                         uint32_t n_frames) {
    if (!w || !w->fp || !w->ok) return false;
    if (n_frames == 0u) return true;
    if (!interleaved_lr) { w->ok = false; return false; }

    size_t n_floats = (size_t)n_frames * 2u;
    size_t n_bytes = n_floats * sizeof(float);
    if (w->data_bytes + (uint64_t)n_bytes > 0xFFFFFF00ull) {
        w->ok = false;
        return false;
    }
    if (fwrite(interleaved_lr, sizeof(float), n_floats, w->fp) != n_floats) {
        w->ok = false;
        return false;
    }
    w->data_bytes += (uint64_t)n_bytes;
    return true;
}

bool audio_wav_close(BowAudioWavWriter *w) {
    if (!w) return false;
    bool ok = w->ok;
    if (w->fp) {
        if (ok) {
            if (fseek(w->fp, 0L, SEEK_SET) != 0 ||
                !wav_write_header(w->fp, (uint32_t)w->data_bytes)) {
                ok = false;
            }
        }
        if (fclose(w->fp) != 0) ok = false;
        w->fp = NULL;
    }
    free(w);
    return ok;
}

bool audio_write_wav_f32(const char *path,
                         const float *interleaved_lr,
                         uint32_t n_frames) {
    BowAudioWavWriter *w = audio_wav_open(path);
    if (!w) return false;
    bool ok = audio_wav_write_f32(w, interleaved_lr, n_frames);
    bool closed = audio_wav_close(w);
    return ok && closed;
}

bool audio_render_offline_wav(const char *path,
                              const BowAudioMix *mix,
                              uint32_t step_hz,
                              uint32_t total_steps,
                              uint32_t seed,
                              BowAudioOfflineStepFn step_fn,
                              void *userdata) {
    if (!path || step_hz == 0u || total_steps == 0u || !step_fn) return false;

    BowAudioDsp *dsp = audio_dsp_create(seed);
    if (!dsp) return false;
    if (mix) audio_dsp_set_mix(dsp, mix);

    BowAudioWavWriter *w = audio_wav_open(path);
    if (!w) {
        audio_dsp_destroy(dsp);
        return false;
    }

    const uint32_t max_chunk = 2048u;
    float pcm[2048u * 2u];
    BowAudioEvent events[BOW_MAX_AUDIO_EVENTS];
    uint64_t prev_sample = 0u;
    bool ok = true;

    for (uint32_t step = 0u; step < total_steps && ok; ++step) {
        uint64_t next_sample = ((uint64_t)(step + 1u) * (uint64_t)BOW_AUDIO_SAMPLE_RATE) / (uint64_t)step_hz;
        uint32_t n_frames = (uint32_t)(next_sample - prev_sample);
        double time_s = (double)prev_sample / (double)BOW_AUDIO_SAMPLE_RATE;
        prev_sample = next_sample;

        BowAudioFrame frame;
        memset(&frame, 0, sizeof(frame));
        frame.orrery_dist = 80.0f;
        frame.wind_gust = 0.35f;
        uint32_t n_events = 0u;
        step_fn(step, time_s, &frame, events, BOW_MAX_AUDIO_EVENTS, &n_events, userdata);
        if (n_events > BOW_MAX_AUDIO_EVENTS) n_events = BOW_MAX_AUDIO_EVENTS;

        bool first = true;
        uint32_t rem = n_frames;
        while (rem > 0u && ok) {
            uint32_t c = rem > max_chunk ? max_chunk : rem;
            audio_offline_step(dsp,
                               first ? &frame : NULL,
                               first ? events : NULL,
                               first ? n_events : 0u,
                               pcm,
                               c);
            first = false;
            if (!audio_wav_write_f32(w, pcm, c)) ok = false;
            rem -= c;
        }
    }

    bool closed = audio_wav_close(w);
    audio_dsp_destroy(dsp);
    return ok && closed;
}
