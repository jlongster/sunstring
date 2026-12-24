/*
 * bow — Live Audio Oscilloscope, 32-Band Spectrum & Loudness Visualizer (`ed_audio_viz.m`)
 *
 * Compiles cleanly under:
 *   clang -x objective-c -std=c23 -fobjc-arc -O3 -Wall -Wextra -Werror
 */

#import <Foundation/Foundation.h>

#include "ed_audio_viz.h"

#include <math.h>
#include <stdio.h>
#include <string.h>
#include <time.h>

#define AV_PI_F         3.14159265358979323846f
#define AV_TWO_PI_F     6.28318530717958647692f
#define AV_MIN_FREQ_HZ  60.0f
#define AV_MAX_FREQ_HZ  18000.0f
#define AV_LUFS_FLOOR   (-70.0f)
#define AV_CLIP_DB      (-0.15f)
#define AV_WARN_DB      (-1.0f)   /* matches audio_dsp.c -1.0 dBFS soft-limiter */
#define AV_PEAK_HOLD_S  0.55f
#define AV_METER_HOLD_S 1.10f
#define AV_REC_CHUNK    512u

/* Warm golden-hour amber -> ember orange -> crimson peak palette (sRGB 0xAARRGGBB) */
#define AV_COL_WELL      0xFF0C0E12u
#define AV_COL_CARD      0xFF14171Du
#define AV_COL_GRID      0x18FFFFFFu
#define AV_COL_GRID_ZERO 0x33F0B24Cu
#define AV_COL_TRACE_L   0xFFF5C45Eu /* golden-hour amber */
#define AV_COL_TRACE_R   0xFFE8634Au /* warm ember-crimson */
#define AV_COL_LOW       0xFFC98A2Eu /* deep burnished gold */
#define AV_COL_MID       0xFFF2B649u /* bright golden-hour amber */
#define AV_COL_HOT       0xFFF06428u /* ember orange */
#define AV_COL_PEAK      0xFFE02446u /* crimson peak */
#define AV_COL_CLIP      0xFFFF3B5Cu /* blazing clip */
#define AV_COL_CAP_LO    0xFFFFE29Eu /* warm ivory-gold cap */

/* -------------------------------------------------------------------------- */
/* 1. Small Numeric & Color Helpers                                           */
/* -------------------------------------------------------------------------- */

static inline float av_clampf(float v, float lo, float hi) {
    if (!isfinite(v)) return lo;
    return v < lo ? lo : (v > hi ? hi : v);
}

static inline float av_sanitize(float v) {
    return isfinite(v) ? v : 0.0f;
}

static inline float av_lin_to_db(float lin, float floor_db) {
    if (!isfinite(lin) || lin <= 1e-6f) return floor_db;
    float db = 20.0f * log10f(lin);
    return db < floor_db ? floor_db : (db > 6.0f ? 6.0f : db);
}

static inline float av_db_to_norm(float db) {
    return av_clampf((db - ED_AUDIO_VIZ_DB_FLOOR) / (0.0f - ED_AUDIO_VIZ_DB_FLOOR), 0.0f, 1.0f);
}

static inline uint32_t av_f32_to_u32(float f) {
    uint32_t u = 0u;
    memcpy(&u, &f, sizeof(u));
    return u;
}

static inline float av_u32_to_f32(uint32_t u) {
    float f = 0.0f;
    memcpy(&f, &u, sizeof(f));
    return f;
}

static inline void av_atomic_max_pos_f32(uint32_t *slot, float val) {
    if (!(val > 0.0f) || !isfinite(val)) return;
    uint32_t desired = av_f32_to_u32(val);
    uint32_t cur = __atomic_load_n(slot, __ATOMIC_RELAXED);
    while (desired > cur) {
        if (__atomic_compare_exchange_n(slot, &cur, desired, true,
                                        __ATOMIC_RELAXED, __ATOMIC_RELAXED)) {
            break;
        }
    }
}

static uint32_t av_lerp_argb(uint32_t a, uint32_t b, float t) {
    t = av_clampf(t, 0.0f, 1.0f);
    uint32_t aa = (a >> 24u) & 0xFFu, ar = (a >> 16u) & 0xFFu;
    uint32_t ag = (a >> 8u)  & 0xFFu, ab = a & 0xFFu;
    uint32_t ba = (b >> 24u) & 0xFFu, br = (b >> 16u) & 0xFFu;
    uint32_t bg = (b >> 8u)  & 0xFFu, bb = b & 0xFFu;
    uint32_t oa = (uint32_t)lroundf((float)aa + ((float)ba - (float)aa) * t);
    uint32_t or_ = (uint32_t)lroundf((float)ar + ((float)br - (float)ar) * t);
    uint32_t og = (uint32_t)lroundf((float)ag + ((float)bg - (float)ag) * t);
    uint32_t ob = (uint32_t)lroundf((float)ab + ((float)bb - (float)ab) * t);
    return (oa << 24u) | (or_ << 16u) | (og << 8u) | ob;
}

/* Warm golden-hour amber (0.0) -> ember orange (0.68) -> crimson peak (1.0). */
static uint32_t av_heat_color(float t) {
    t = av_clampf(t, 0.0f, 1.0f);
    if (t < 0.45f) return av_lerp_argb(AV_COL_LOW, AV_COL_MID, t / 0.45f);
    if (t < 0.78f) return av_lerp_argb(AV_COL_MID, AV_COL_HOT, (t - 0.45f) / 0.33f);
    return av_lerp_argb(AV_COL_HOT, AV_COL_PEAK, (t - 0.78f) / 0.22f);
}

static void av_set_status(EdAudioViz *viz, bool is_err, const char *msg) {
    if (!viz) return;
    viz->status_is_err = is_err;
    viz->status_timer_s = 5.0f;
    snprintf(viz->status, sizeof(viz->status), "%s", msg ? msg : "");
}

/* -------------------------------------------------------------------------- */
/* 2. K-Weighting Biquads (ITU-R BS.1770 approximation, bilinear @ fs)        */
/* -------------------------------------------------------------------------- */

static void av_init_kweight(EdAudioViz *viz, float fs) {
    if (fs < 8000.0f) fs = (float)BOW_AUDIO_SAMPLE_RATE;

    /* Stage 1: +4 dB high-shelf around 1681.97 Hz (head-related pre-filter) */
    {
        const double f0 = 1681.974450955533;
        const double g  = 3.999843853973347;
        const double q  = 0.7071752369554196;
        const double k  = tan(3.14159265358979323846 * f0 / (double)fs);
        const double vh = pow(10.0, g / 20.0);
        const double vb = pow(vh, 0.4996667741545416);
        const double a0 = 1.0 + k / q + k * k;
        viz->kw_shelf.b0 = (float)((vh + vb * k / q + k * k) / a0);
        viz->kw_shelf.b1 = (float)((2.0 * (k * k - vh)) / a0);
        viz->kw_shelf.b2 = (float)((vh - vb * k / q + k * k) / a0);
        viz->kw_shelf.a1 = (float)((2.0 * (k * k - 1.0)) / a0);
        viz->kw_shelf.a2 = (float)((1.0 - k / q + k * k) / a0);
        viz->kw_shelf.z1_l = viz->kw_shelf.z2_l = 0.0f;
        viz->kw_shelf.z1_r = viz->kw_shelf.z2_r = 0.0f;
    }

    /* Stage 2: RLB high-pass around 38.14 Hz */
    {
        const double f0 = 38.13547087602444;
        const double q  = 0.5003270373238773;
        const double k  = tan(3.14159265358979323846 * f0 / (double)fs);
        const double a0 = 1.0 + k / q + k * k;
        viz->kw_hpf.b0 = (float)(1.0 / a0);
        viz->kw_hpf.b1 = (float)(-2.0 / a0);
        viz->kw_hpf.b2 = (float)(1.0 / a0);
        viz->kw_hpf.a1 = (float)((2.0 * (k * k - 1.0)) / a0);
        viz->kw_hpf.a2 = (float)((1.0 - k / q + k * k) / a0);
        viz->kw_hpf.z1_l = viz->kw_hpf.z2_l = 0.0f;
        viz->kw_hpf.z1_r = viz->kw_hpf.z2_r = 0.0f;
    }
}

static inline void av_biquad_step(EdAudioVizBiquad *bq, float *l, float *r) {
    float xl = *l;
    float yl = bq->b0 * xl + bq->z1_l;
    bq->z1_l = bq->b1 * xl - bq->a1 * yl + bq->z2_l;
    bq->z2_l = bq->b2 * xl - bq->a2 * yl;

    float xr = *r;
    float yr = bq->b0 * xr + bq->z1_r;
    bq->z1_r = bq->b1 * xr - bq->a1 * yr + bq->z2_r;
    bq->z2_r = bq->b2 * xr - bq->a2 * yr;

    *l = yl;
    *r = yr;
}

/* -------------------------------------------------------------------------- */
/* 3. Compact In-File 512-Point Radix-2 Cooley-Tukey FFT (zero deps)          */
/* -------------------------------------------------------------------------- */

static void av_fft512(const EdAudioViz *viz, float re[ED_AUDIO_VIZ_FFT_N],
                      float im[ED_AUDIO_VIZ_FFT_N]) {
    const uint32_t n = ED_AUDIO_VIZ_FFT_N;

    /* Bit-reversal permutation */
    uint32_t j = 0u;
    for (uint32_t i = 1u; i < n; ++i) {
        uint32_t bit = n >> 1u;
        while (j & bit) {
            j ^= bit;
            bit >>= 1u;
        }
        j ^= bit;
        if (i < j) {
            float tr = re[i]; re[i] = re[j]; re[j] = tr;
            float ti = im[i]; im[i] = im[j]; im[j] = ti;
        }
    }

    /* Iterative DIT butterflies using precomputed twiddles */
    for (uint32_t len = 2u; len <= n; len <<= 1u) {
        uint32_t half = len >> 1u;
        uint32_t step = n / len;
        for (uint32_t i = 0u; i < n; i += len) {
            uint32_t tw = 0u;
            for (uint32_t k = 0u; k < half; ++k) {
                float wr = viz->tw_cos[tw];
                float wi = viz->tw_sin[tw];
                uint32_t u = i + k;
                uint32_t v = u + half;
                float vr = re[v] * wr - im[v] * wi;
                float vi = re[v] * wi + im[v] * wr;
                re[v] = re[u] - vr;
                im[v] = im[u] - vi;
                re[u] += vr;
                im[u] += vi;
                tw += step;
            }
        }
    }
}

/* -------------------------------------------------------------------------- */
/* 4. Lifecycle & Lock-Free Producer                                          */
/* -------------------------------------------------------------------------- */

void ed_audio_viz_init(EdAudioViz *viz, uint32_t sample_rate) {
    if (!viz) return;
    memset(viz, 0, sizeof(*viz));

    viz->sample_rate = sample_rate >= 8000u ? sample_rate : BOW_AUDIO_SAMPLE_RATE;
    viz->trigger_lock = true;
    viz->split_scope  = false;
    viz->frozen       = false;

    /* Hann window (periodic/symmetric 512-pt) */
    for (uint32_t i = 0u; i < ED_AUDIO_VIZ_FFT_N; ++i) {
        viz->hann[i] = 0.5f * (1.0f - cosf(AV_TWO_PI_F * (float)i /
                                           (float)(ED_AUDIO_VIZ_FFT_N - 1u)));
    }
    /* Forward FFT twiddle factors: exp(-i * 2*pi*k / N) */
    for (uint32_t k = 0u; k < ED_AUDIO_VIZ_FFT_BINS; ++k) {
        float ang = -AV_TWO_PI_F * (float)k / (float)ED_AUDIO_VIZ_FFT_N;
        viz->tw_cos[k] = cosf(ang);
        viz->tw_sin[k] = sinf(ang);
    }

    /* Log-spaced center frequencies for the 32 bands */
    float nyq = 0.5f * (float)viz->sample_rate;
    float f_hi = AV_MAX_FREQ_HZ < nyq * 0.96f ? AV_MAX_FREQ_HZ : nyq * 0.96f;
    float f_lo = AV_MIN_FREQ_HZ;
    float ratio = f_hi / f_lo;
    for (uint32_t b = 0u; b < ED_AUDIO_VIZ_BANDS; ++b) {
        float t = ((float)b + 0.5f) / (float)ED_AUDIO_VIZ_BANDS;
        viz->band_hz[b] = f_lo * powf(ratio, t);
    }

    av_init_kweight(viz, (float)viz->sample_rate);
    ed_audio_viz_reset_peaks(viz);
    viz->vu_db_l        = ED_AUDIO_VIZ_DB_FLOOR;
    viz->vu_db_r        = ED_AUDIO_VIZ_DB_FLOOR;
    viz->peak_db_l      = ED_AUDIO_VIZ_DB_FLOOR;
    viz->peak_db_r      = ED_AUDIO_VIZ_DB_FLOOR;
    viz->lufs_momentary = AV_LUFS_FLOOR;
    viz->lufs_short     = AV_LUFS_FLOOR;
    viz->initialized    = true;
}

void ed_audio_viz_shutdown(EdAudioViz *viz) {
    if (!viz) return;
    if (viz->rec_writer) {
        (void)audio_wav_close(viz->rec_writer);
        viz->rec_writer = NULL;
    }
    viz->rec_frames_done = 0u;
    viz->rec_frames_target = 0u;
    viz->initialized = false;
}

void ed_audio_viz_reset_peaks(EdAudioViz *viz) {
    if (!viz) return;
    __atomic_store_n(&viz->latched_pk_l_u32, 0u, __ATOMIC_RELAXED);
    __atomic_store_n(&viz->latched_pk_r_u32, 0u, __ATOMIC_RELAXED);
    viz->hold_db_l    = ED_AUDIO_VIZ_DB_FLOOR;
    viz->hold_db_r    = ED_AUDIO_VIZ_DB_FLOOR;
    viz->hold_timer_l = 0.0f;
    viz->hold_timer_r = 0.0f;
    viz->max_db_l     = ED_AUDIO_VIZ_DB_FLOOR;
    viz->max_db_r     = ED_AUDIO_VIZ_DB_FLOOR;
    viz->clip_l       = false;
    viz->clip_r       = false;
    for (uint32_t b = 0u; b < ED_AUDIO_VIZ_BANDS; ++b) {
        viz->band_peak[b]   = viz->band_val[b];
        viz->band_hold_s[b] = 0.0f;
    }
}

void ed_audio_viz_push_pcm(EdAudioViz *viz, const float *interleaved_lr, uint32_t frames) {
    if (!viz || !interleaved_lr || frames == 0u) return;

    /* Track true peak across the entire incoming buffer even if we truncate. */
    float pk_l = 0.0f;
    float pk_r = 0.0f;
    uint32_t start = 0u;
    if (frames > ED_AUDIO_VIZ_RING_FRAMES) {
        uint32_t skip = frames - ED_AUDIO_VIZ_RING_FRAMES;
        for (uint32_t i = 0u; i < skip; ++i) {
            float al = fabsf(interleaved_lr[i * 2u + 0u]);
            float ar = fabsf(interleaved_lr[i * 2u + 1u]);
            if (al > pk_l) pk_l = al;
            if (ar > pk_r) pk_r = ar;
        }
        start = skip;
    }

    uint32_t wp = __atomic_load_n(&viz->write_pos, __ATOMIC_RELAXED);
    for (uint32_t i = start; i < frames; ++i) {
        float l = interleaved_lr[i * 2u + 0u];
        float r = interleaved_lr[i * 2u + 1u];
        uint32_t slot = wp & ED_AUDIO_VIZ_RING_MASK;
        viz->ring_l[slot] = l;
        viz->ring_r[slot] = r;
        float al = fabsf(l);
        float ar = fabsf(r);
        if (al > pk_l) pk_l = al;
        if (ar > pk_r) pk_r = ar;
        ++wp;
    }

    av_atomic_max_pos_f32(&viz->latched_pk_l_u32, pk_l);
    av_atomic_max_pos_f32(&viz->latched_pk_r_u32, pk_r);
    __atomic_store_n(&viz->write_pos, wp, __ATOMIC_RELEASE);
}

/* -------------------------------------------------------------------------- */
/* 5. Telemetry & 1-Click 10 s Preview WAV Export Hook                        */
/* -------------------------------------------------------------------------- */

void ed_audio_viz_set_meters(EdAudioViz *viz, const BowAudioMeters *meters) {
    if (!viz) return;
    if (meters) {
        viz->ext_meters = *meters;
        viz->has_ext_meters = true;
    } else {
        viz->has_ext_meters = false;
    }
}

void ed_audio_viz_set_export_cb(EdAudioViz *viz, EdAudioVizExportFn fn, void *userdata) {
    if (!viz) return;
    viz->export_cb = fn;
    viz->export_user = userdata;
}

void ed_audio_viz_set_export_path(EdAudioViz *viz, const char *path) {
    if (!viz) return;
    if (path && path[0] != '\0') {
        snprintf(viz->export_path, sizeof(viz->export_path), "%s", path);
    } else {
        viz->export_path[0] = '\0';
    }
}

static void av_resolve_export_path(const EdAudioViz *viz, char *out, size_t cap) {
    if (viz->export_path[0] != '\0') {
        snprintf(out, cap, "%s", viz->export_path);
        return;
    }
    @autoreleasepool {
        time_t now = time(NULL);
        struct tm tmv;
        localtime_r(&now, &tmv);
        char ts[32];
        strftime(ts, sizeof(ts), "%Y%m%d_%H%M%S", &tmv);
        NSString *home = NSHomeDirectory();
        const char *h = home.UTF8String ? home.UTF8String : "/tmp";
        snprintf(out, cap, "%s/Desktop/sunstring_preview_%s.wav", h, ts);
    }
}

bool ed_audio_viz_trigger_export(EdAudioViz *viz) {
    if (!viz) return false;
    if (!viz->initialized) ed_audio_viz_init(viz, BOW_AUDIO_SAMPLE_RATE);

    if (viz->rec_writer) {
        ed_audio_viz_cancel_export(viz);
        return true;
    }

    char path[ED_AUDIO_VIZ_PATH_MAX];
    av_resolve_export_path(viz, path, sizeof(path));
    snprintf(viz->last_export_path, sizeof(viz->last_export_path), "%s", path);

    if (viz->export_cb) {
        bool ok = viz->export_cb(path, ED_AUDIO_VIZ_EXPORT_SEC, viz->export_user);
        if (ok) {
            av_set_status(viz, false, "Exported 10s preview WAV");
        } else {
            av_set_status(viz, true, "WAV export callback failed");
        }
        return ok;
    }

    /* Fallback: stream 10 s of live PCM from the UI thread (zero audio-thread I/O). */
    BowAudioWavWriter *w = audio_wav_open(path);
    if (!w) {
        av_set_status(viz, true, "Failed to open preview WAV");
        return false;
    }
    viz->rec_writer = w;
    viz->rec_frames_done = 0u;
    viz->rec_frames_target = (uint32_t)lroundf(ED_AUDIO_VIZ_EXPORT_SEC * (float)viz->sample_rate);
    av_set_status(viz, false, "Recording 10s preview WAV...");
    return true;
}

void ed_audio_viz_cancel_export(EdAudioViz *viz) {
    if (!viz || !viz->rec_writer) return;
    bool ok = audio_wav_close(viz->rec_writer);
    viz->rec_writer = NULL;
    viz->rec_frames_target = 0u;
    av_set_status(viz, !ok, ok ? "Saved partial preview WAV" : "WAV close failed");
}

/* -------------------------------------------------------------------------- */
/* 6. Consumer Update: Meters, K-Weighted LUFS, Scope & 32-Band FFT           */
/* -------------------------------------------------------------------------- */

static void av_update_spectrum(EdAudioViz *viz, uint32_t wp, float dt) {
    float re[ED_AUDIO_VIZ_FFT_N];
    float im[ED_AUDIO_VIZ_FFT_N];
    uint32_t base = wp - ED_AUDIO_VIZ_FFT_N;
    for (uint32_t i = 0u; i < ED_AUDIO_VIZ_FFT_N; ++i) {
        uint32_t slot = (base + i) & ED_AUDIO_VIZ_RING_MASK;
        float l = av_sanitize(viz->ring_l[slot]);
        float r = av_sanitize(viz->ring_r[slot]);
        re[i] = 0.5f * (l + r) * viz->hann[i];
        im[i] = 0.0f;
    }

    av_fft512(viz, re, im);

    /* Magnitude spectrum with Hann coherent-gain (2x) and one-sided (2/N) scaling. */
    float mag[ED_AUDIO_VIZ_FFT_BINS];
    const float scale = 4.0f / (float)ED_AUDIO_VIZ_FFT_N;
    mag[0] = 0.0f;
    for (uint32_t k = 1u; k < ED_AUDIO_VIZ_FFT_BINS; ++k) {
        mag[k] = sqrtf(re[k] * re[k] + im[k] * im[k]) * scale;
    }

    float fs = (float)viz->sample_rate;
    float bin_hz = fs / (float)ED_AUDIO_VIZ_FFT_N;
    float nyq = 0.5f * fs;
    float f_hi = AV_MAX_FREQ_HZ < nyq * 0.96f ? AV_MAX_FREQ_HZ : nyq * 0.96f;
    float f_lo = AV_MIN_FREQ_HZ;
    float ratio = f_hi / f_lo;

    float atk = 1.0f - expf(-38.0f * dt);
    float rel = 1.0f - expf(-11.0f * dt);
    float cap_fall = 0.62f * dt;

    for (uint32_t b = 0u; b < ED_AUDIO_VIZ_BANDS; ++b) {
        float t0 = (float)b / (float)ED_AUDIO_VIZ_BANDS;
        float t1 = (float)(b + 1u) / (float)ED_AUDIO_VIZ_BANDS;
        float fk0 = (f_lo * powf(ratio, t0)) / bin_hz;
        float fk1 = (f_lo * powf(ratio, t1)) / bin_hz;
        if (fk0 < 1.0f) fk0 = 1.0f;
        if (fk1 > (float)(ED_AUDIO_VIZ_FFT_BINS - 1u)) fk1 = (float)(ED_AUDIO_VIZ_FFT_BINS - 1u);

        float m = 0.0f;
        if (fk1 - fk0 < 1.0f) {
            /* Fractional-bin linear interpolation keeps low bands smooth and non-empty. */
            float fc = 0.5f * (fk0 + fk1);
            uint32_t k0 = (uint32_t)floorf(fc);
            if (k0 < 1u) k0 = 1u;
            uint32_t k1 = k0 + 1u;
            if (k1 >= ED_AUDIO_VIZ_FFT_BINS) k1 = ED_AUDIO_VIZ_FFT_BINS - 1u;
            float frac = av_clampf(fc - (float)k0, 0.0f, 1.0f);
            m = mag[k0] * (1.0f - frac) + mag[k1] * frac;
        } else {
            uint32_t k0 = (uint32_t)floorf(fk0);
            uint32_t k1 = (uint32_t)ceilf(fk1);
            if (k0 < 1u) k0 = 1u;
            if (k1 >= ED_AUDIO_VIZ_FFT_BINS) k1 = ED_AUDIO_VIZ_FFT_BINS - 1u;
            for (uint32_t k = k0; k <= k1; ++k) {
                if (mag[k] > m) m = mag[k];
            }
        }

        float target = av_db_to_norm(av_lin_to_db(m, ED_AUDIO_VIZ_DB_FLOOR));
        float cur = viz->band_val[b];
        cur += (target - cur) * (target > cur ? atk : rel);
        viz->band_val[b] = av_clampf(cur, 0.0f, 1.0f);

        if (viz->band_val[b] >= viz->band_peak[b]) {
            viz->band_peak[b] = viz->band_val[b];
            viz->band_hold_s[b] = AV_PEAK_HOLD_S;
        } else if (viz->band_hold_s[b] > 0.0f) {
            viz->band_hold_s[b] -= dt;
        } else {
            viz->band_peak[b] -= cap_fall;
            if (viz->band_peak[b] < viz->band_val[b]) {
                viz->band_peak[b] = viz->band_val[b];
            }
        }
    }
}

static void av_update_scope(EdAudioViz *viz, uint32_t wp) {
    const uint32_t win = ED_AUDIO_VIZ_SCOPE_SAMPLES;
    const uint32_t search = 512u;
    uint32_t start = wp - win;

    if (viz->trigger_lock) {
        /* Search backward from (wp - win) for a clean rising zero-crossing on mid. */
        uint32_t begin = wp - win - search;
        for (uint32_t i = search; i >= 1u; --i) {
            uint32_t s0 = (begin + i - 1u) & ED_AUDIO_VIZ_RING_MASK;
            uint32_t s1 = (begin + i)      & ED_AUDIO_VIZ_RING_MASK;
            float m0 = 0.5f * (av_sanitize(viz->ring_l[s0]) + av_sanitize(viz->ring_r[s0]));
            float m1 = 0.5f * (av_sanitize(viz->ring_l[s1]) + av_sanitize(viz->ring_r[s1]));
            if (m0 <= 0.0f && m1 > 0.002f) {
                start = begin + i;
                break;
            }
        }
    }

    for (uint32_t i = 0u; i < win; ++i) {
        uint32_t slot = (start + i) & ED_AUDIO_VIZ_RING_MASK;
        viz->scope_l[i] = av_clampf(viz->ring_l[slot], -1.25f, 1.25f);
        viz->scope_r[i] = av_clampf(viz->ring_r[slot], -1.25f, 1.25f);
    }
}

void ed_audio_viz_update(EdAudioViz *viz, float dt) {
    if (!viz) return;
    if (!viz->initialized) ed_audio_viz_init(viz, BOW_AUDIO_SAMPLE_RATE);

    dt = av_clampf(dt, 1.0f / 240.0f, 0.25f);
    if (viz->status_timer_s > 0.0f) {
        viz->status_timer_s -= dt;
        if (viz->status_timer_s <= 0.0f) {
            viz->status_timer_s = 0.0f;
            if (!viz->rec_writer) viz->status[0] = '\0';
        }
    }

    uint32_t wp = __atomic_load_n(&viz->write_pos, __ATOMIC_ACQUIRE);
    uint32_t avail = wp - viz->read_pos;
    if (avail > ED_AUDIO_VIZ_RING_FRAMES) {
        viz->read_pos = wp - ED_AUDIO_VIZ_RING_FRAMES;
        avail = ED_AUDIO_VIZ_RING_FRAMES;
    }

    /* Consume latched atomic peaks from audio thread so transients are never missed. */
    float blk_pk_l = av_sanitize(av_u32_to_f32(
        __atomic_exchange_n(&viz->latched_pk_l_u32, 0u, __ATOMIC_RELAXED)));
    float blk_pk_r = av_sanitize(av_u32_to_f32(
        __atomic_exchange_n(&viz->latched_pk_r_u32, 0u, __ATOMIC_RELAXED)));

    /* Process newly arrived samples for RMS/VU, K-weighted LUFS, and optional WAV rec. */
    if (avail > 0u) {
        float fs = (float)viz->sample_rate;
        float a_vu = 1.0f - expf(-1.0f / (0.300f * fs)); /* 300 ms VU */
        float a_lm = 1.0f - expf(-1.0f / (0.400f * fs)); /* 400 ms momentary LUFS */
        float a_ls = 1.0f - expf(-1.0f / (3.000f * fs)); /* 3.0 s short-term LUFS */

        float rec_buf[AV_REC_CHUNK * 2u];
        uint32_t rec_n = 0u;
        uint32_t rp = viz->read_pos;

        for (uint32_t i = 0u; i < avail; ++i) {
            uint32_t slot = (rp + i) & ED_AUDIO_VIZ_RING_MASK;
            float l = av_sanitize(viz->ring_l[slot]);
            float r = av_sanitize(viz->ring_r[slot]);

            float al = fabsf(l);
            float ar = fabsf(r);
            if (al > blk_pk_l) blk_pk_l = al;
            if (ar > blk_pk_r) blk_pk_r = ar;

            viz->rms_sq_l += (l * l - viz->rms_sq_l) * a_vu;
            viz->rms_sq_r += (r * r - viz->rms_sq_r) * a_vu;

            float kl = l, kr = r;
            av_biquad_step(&viz->kw_shelf, &kl, &kr);
            av_biquad_step(&viz->kw_hpf, &kl, &kr);
            float ksum = kl * kl + kr * kr; /* BS.1770 stereo sum (G_L = G_R = 1.0) */
            if (!isfinite(ksum)) {
                ksum = 0.0f;
                av_init_kweight(viz, fs);
            }
            viz->lufs_ms_m += (ksum - viz->lufs_ms_m) * a_lm;
            viz->lufs_ms_s += (ksum - viz->lufs_ms_s) * a_ls;

            if (viz->rec_writer && viz->rec_frames_done < viz->rec_frames_target) {
                rec_buf[rec_n * 2u + 0u] = l;
                rec_buf[rec_n * 2u + 1u] = r;
                ++rec_n;
                ++viz->rec_frames_done;
                if (rec_n == AV_REC_CHUNK || viz->rec_frames_done >= viz->rec_frames_target) {
                    if (!audio_wav_write_f32(viz->rec_writer, rec_buf, rec_n)) {
                        (void)audio_wav_close(viz->rec_writer);
                        viz->rec_writer = NULL;
                        av_set_status(viz, true, "WAV write error");
                    }
                    rec_n = 0u;
                }
            }
        }

        if (viz->rec_writer && rec_n > 0u) {
            if (!audio_wav_write_f32(viz->rec_writer, rec_buf, rec_n)) {
                (void)audio_wav_close(viz->rec_writer);
                viz->rec_writer = NULL;
                av_set_status(viz, true, "WAV write error");
            }
        }
        if (viz->rec_writer && viz->rec_frames_done >= viz->rec_frames_target) {
            bool ok = audio_wav_close(viz->rec_writer);
            viz->rec_writer = NULL;
            viz->rec_frames_target = 0u;
            av_set_status(viz, !ok, ok ? "Saved 10s preview WAV" : "WAV close failed");
        }

        viz->read_pos = wp;
    } else {
        /* Gentle decay when audio stream is paused/silent. */
        float d = expf(-dt / 0.30f);
        viz->rms_sq_l *= d;
        viz->rms_sq_r *= d;
        viz->lufs_ms_m *= expf(-dt / 0.40f);
        viz->lufs_ms_s *= expf(-dt / 3.00f);
    }

    if (viz->frozen) return;

    /* Update VU & LUFS-approx readouts */
    viz->vu_db_l = av_lin_to_db(sqrtf(fmaxf(viz->rms_sq_l, 0.0f)), ED_AUDIO_VIZ_DB_FLOOR);
    viz->vu_db_r = av_lin_to_db(sqrtf(fmaxf(viz->rms_sq_r, 0.0f)), ED_AUDIO_VIZ_DB_FLOOR);

    viz->lufs_momentary = viz->lufs_ms_m > 1e-10f
        ? av_clampf(-0.691f + 10.0f * log10f(viz->lufs_ms_m), AV_LUFS_FLOOR, 6.0f)
        : AV_LUFS_FLOOR;
    viz->lufs_short = viz->lufs_ms_s > 1e-10f
        ? av_clampf(-0.691f + 10.0f * log10f(viz->lufs_ms_s), AV_LUFS_FLOOR, 6.0f)
        : AV_LUFS_FLOOR;

    /* Peak & peak-hold ballistics (dBFS) */
    float cur_pk_l = av_lin_to_db(blk_pk_l, ED_AUDIO_VIZ_DB_FLOOR);
    float cur_pk_r = av_lin_to_db(blk_pk_r, ED_AUDIO_VIZ_DB_FLOOR);
    float pk_decay = 28.0f * dt;
    float hold_decay = 18.0f * dt;

    viz->peak_db_l = cur_pk_l >= viz->peak_db_l ? cur_pk_l
        : fmaxf(ED_AUDIO_VIZ_DB_FLOOR, viz->peak_db_l - pk_decay);
    viz->peak_db_r = cur_pk_r >= viz->peak_db_r ? cur_pk_r
        : fmaxf(ED_AUDIO_VIZ_DB_FLOOR, viz->peak_db_r - pk_decay);

    if (cur_pk_l >= viz->hold_db_l) {
        viz->hold_db_l = cur_pk_l;
        viz->hold_timer_l = AV_METER_HOLD_S;
    } else if (viz->hold_timer_l > 0.0f) {
        viz->hold_timer_l -= dt;
    } else {
        viz->hold_db_l = fmaxf(viz->peak_db_l, viz->hold_db_l - hold_decay);
    }

    if (cur_pk_r >= viz->hold_db_r) {
        viz->hold_db_r = cur_pk_r;
        viz->hold_timer_r = AV_METER_HOLD_S;
    } else if (viz->hold_timer_r > 0.0f) {
        viz->hold_timer_r -= dt;
    } else {
        viz->hold_db_r = fmaxf(viz->peak_db_r, viz->hold_db_r - hold_decay);
    }

    if (cur_pk_l > viz->max_db_l) viz->max_db_l = cur_pk_l;
    if (cur_pk_r > viz->max_db_r) viz->max_db_r = cur_pk_r;
    if (cur_pk_l >= AV_CLIP_DB) viz->clip_l = true;
    if (cur_pk_r >= AV_CLIP_DB) viz->clip_r = true;

    av_update_scope(viz, wp);
    av_update_spectrum(viz, wp, dt);
}

/* -------------------------------------------------------------------------- */
/* 7. Drawing via ed_ui                                                       */
/* -------------------------------------------------------------------------- */

static void av_draw_grad_vbar(EdRect r, float frac, int segs, float gap_pt) {
    frac = av_clampf(frac, 0.0f, 1.0f);
    if (r.w <= 0.5f || r.h <= 1.0f || frac <= 0.002f) return;
    if (segs < 1) segs = 1;

    float total_gap = gap_pt * (float)(segs - 1);
    float seg_h = (r.h - total_gap) / (float)segs;
    if (seg_h < 1.0f) {
        /* Fallback to a single solid bar at very small heights. */
        float bh = r.h * frac;
        ed_ui_draw_rect((EdRect){ r.x, r.y + r.h - bh, r.w, bh },
                        1.0f, av_heat_color(frac), 0u, 0.0f);
        return;
    }

    float filled = frac * (float)segs;
    for (int s = 0; s < segs; ++s) {
        float sf = filled - (float)s;
        if (sf <= 0.0f) break;
        if (sf > 1.0f) sf = 1.0f;
        float t = ((float)s + 0.5f) / (float)segs;
        float y_bot = r.y + r.h - (float)s * (seg_h + gap_pt);
        float h = seg_h * sf;
        ed_ui_draw_rect((EdRect){ r.x, y_bot - h, r.w, h },
                        0.75f, av_heat_color(t), 0u, 0.0f);
    }
}

static void av_draw_scope(const EdAudioViz *viz, EdRect r) {
    if (r.w < 24.0f || r.h < 24.0f) return;
    ed_ui_draw_rect(r, ED_UI_RAD_CTRL, AV_COL_WELL, ED_COL_BORDER, 1.0f);
    ed_ui_push_clip(r);

    float pad = 4.0f;
    EdRect in = { r.x + pad, r.y + pad, r.w - pad * 2.0f, r.h - pad * 2.0f };
    if (in.w > 8.0f && in.h > 8.0f) {
        /* Vertical time graticule (4 divisions) */
        for (int i = 1; i < 4; ++i) {
            float gx = in.x + in.w * ((float)i * 0.25f);
            ed_ui_draw_line((EdVec2){ gx, in.y }, (EdVec2){ gx, in.y + in.h },
                            1.0f, AV_COL_GRID, true);
        }

        uint32_t pts = (uint32_t)av_clampf(in.w * 0.75f, 48.0f, 160.0f);
        if (pts > ED_AUDIO_VIZ_SCOPE_SAMPLES) pts = ED_AUDIO_VIZ_SCOPE_SAMPLES;
        float step_idx = (float)(ED_AUDIO_VIZ_SCOPE_SAMPLES - 1u) / (float)(pts - 1u);
        float step_x = in.w / (float)(pts - 1u);

        if (viz->split_scope && in.h >= 44.0f) {
            float mid_l = in.y + in.h * 0.26f;
            float mid_r = in.y + in.h * 0.74f;
            float amp   = in.h * 0.21f;
            float div_y = in.y + in.h * 0.50f;
            ed_ui_draw_line((EdVec2){ in.x, div_y }, (EdVec2){ in.x + in.w, div_y },
                            1.0f, AV_COL_GRID, false);
            ed_ui_draw_line((EdVec2){ in.x, mid_l }, (EdVec2){ in.x + in.w, mid_l },
                            1.0f, AV_COL_GRID_ZERO, false);
            ed_ui_draw_line((EdVec2){ in.x, mid_r }, (EdVec2){ in.x + in.w, mid_r },
                            1.0f, AV_COL_GRID_ZERO, false);

            for (uint32_t i = 0u; i + 1u < pts; ++i) {
                uint32_t i0 = (uint32_t)((float)i * step_idx);
                uint32_t i1 = (uint32_t)((float)(i + 1u) * step_idx);
                float x0 = in.x + (float)i * step_x;
                float x1 = x0 + step_x;
                ed_ui_draw_line((EdVec2){ x0, mid_l - viz->scope_l[i0] * amp },
                                (EdVec2){ x1, mid_l - viz->scope_l[i1] * amp },
                                1.35f, AV_COL_TRACE_L, false);
                ed_ui_draw_line((EdVec2){ x0, mid_r - viz->scope_r[i0] * amp },
                                (EdVec2){ x1, mid_r - viz->scope_r[i1] * amp },
                                1.35f, AV_COL_TRACE_R, false);
            }
        } else {
            float mid = in.y + in.h * 0.5f;
            float amp = in.h * 0.42f;
            ed_ui_draw_line((EdVec2){ in.x, mid - amp * 0.5f },
                            (EdVec2){ in.x + in.w, mid - amp * 0.5f },
                            1.0f, AV_COL_GRID, true);
            ed_ui_draw_line((EdVec2){ in.x, mid + amp * 0.5f },
                            (EdVec2){ in.x + in.w, mid + amp * 0.5f },
                            1.0f, AV_COL_GRID, true);
            ed_ui_draw_line((EdVec2){ in.x, mid }, (EdVec2){ in.x + in.w, mid },
                            1.0f, AV_COL_GRID_ZERO, false);

            /* Draw R slightly behind L for crisp stereo depth. */
            for (uint32_t i = 0u; i + 1u < pts; ++i) {
                uint32_t i0 = (uint32_t)((float)i * step_idx);
                uint32_t i1 = (uint32_t)((float)(i + 1u) * step_idx);
                float x0 = in.x + (float)i * step_x;
                float x1 = x0 + step_x;
                ed_ui_draw_line((EdVec2){ x0, mid - viz->scope_r[i0] * amp },
                                (EdVec2){ x1, mid - viz->scope_r[i1] * amp },
                                1.25f, 0xCCF06A4Eu, false);
            }
            for (uint32_t i = 0u; i + 1u < pts; ++i) {
                uint32_t i0 = (uint32_t)((float)i * step_idx);
                uint32_t i1 = (uint32_t)((float)(i + 1u) * step_idx);
                float x0 = in.x + (float)i * step_x;
                float x1 = x0 + step_x;
                ed_ui_draw_line((EdVec2){ x0, mid - viz->scope_l[i0] * amp },
                                (EdVec2){ x1, mid - viz->scope_l[i1] * amp },
                                1.40f, AV_COL_TRACE_L, false);
            }
        }

        ed_ui_label_at((EdRect){ in.x + 2.0f, in.y, 80.0f, 12.0f },
                       "SCOPE", ED_FONT_UI_SM, ED_COL_TEXT_MUTED, -1);
        ed_ui_label_at((EdRect){ in.x + in.w - 34.0f, in.y, 14.0f, 12.0f },
                       "L", ED_FONT_MONO, AV_COL_TRACE_L, 0);
        ed_ui_label_at((EdRect){ in.x + in.w - 18.0f, in.y, 14.0f, 12.0f },
                       "R", ED_FONT_MONO, AV_COL_TRACE_R, 0);
    }

    ed_ui_pop_clip();
}

static void av_draw_spectrum(const EdAudioViz *viz, EdRect r) {
    if (r.w < 40.0f || r.h < 28.0f) return;
    ed_ui_draw_rect(r, ED_UI_RAD_CTRL, AV_COL_WELL, ED_COL_BORDER, 1.0f);
    ed_ui_push_clip(r);

    float pad_x = 5.0f;
    float pad_top = 14.0f;
    float pad_bot = r.h >= 58.0f ? 13.0f : 4.0f;
    EdRect plot = { r.x + pad_x, r.y + pad_top,
                    r.w - pad_x * 2.0f, r.h - pad_top - pad_bot };

    ed_ui_label_at((EdRect){ r.x + 6.0f, r.y + 2.0f, 120.0f, 11.0f },
                   "FFT 512 · 32 BAND", ED_FONT_UI_SM, ED_COL_TEXT_MUTED, -1);
    ed_ui_label_at((EdRect){ r.x + r.w - 58.0f, r.y + 2.0f, 52.0f, 11.0f },
                   "0 / -60dB", ED_FONT_UI_SM, ED_COL_TEXT_MUTED, 1);

    if (plot.w > 16.0f && plot.h > 8.0f) {
        /* Horizontal dB gridlines: -12, -24, -36, -48 dB */
        static const float k_db_lines[4] = { -12.0f, -24.0f, -36.0f, -48.0f };
        for (int i = 0; i < 4; ++i) {
            float y = plot.y + plot.h * (1.0f - av_db_to_norm(k_db_lines[i]));
            ed_ui_draw_line((EdVec2){ plot.x, y }, (EdVec2){ plot.x + plot.w, y },
                            1.0f, AV_COL_GRID, true);
        }

        float gap = plot.w >= 180.0f ? 2.0f : 1.0f;
        float bw = (plot.w - gap * (float)(ED_AUDIO_VIZ_BANDS - 1u)) / (float)ED_AUDIO_VIZ_BANDS;
        if (bw < 1.0f) {
            gap = 0.0f;
            bw = plot.w / (float)ED_AUDIO_VIZ_BANDS;
        }
        int segs = (int)av_clampf(plot.h / 6.0f, 4.0f, 12.0f);

        for (uint32_t b = 0u; b < ED_AUDIO_VIZ_BANDS; ++b) {
            float bx = plot.x + (float)b * (bw + gap);
            EdRect col = { bx, plot.y, bw, plot.h };
            av_draw_grad_vbar(col, viz->band_val[b], segs, 0.75f);

            /* Smooth peak-hold cap */
            float pk = viz->band_peak[b];
            if (pk > 0.015f) {
                float cy = plot.y + plot.h * (1.0f - pk);
                if (cy < plot.y) cy = plot.y;
                if (cy > plot.y + plot.h - 2.0f) cy = plot.y + plot.h - 2.0f;
                uint32_t cap_col = pk > 0.85f ? AV_COL_CLIP
                                 : (pk > 0.65f ? AV_COL_HOT : AV_COL_CAP_LO);
                ed_ui_draw_rect((EdRect){ bx, cy, bw, 2.0f }, 0.5f, cap_col, 0u, 0.0f);
            }
        }

        /* Frequency axis ticks */
        if (pad_bot >= 12.0f) {
            static const char *const k_lbl[5] = { "60", "250", "1k", "4k", "16k" };
            static const float k_hz[5] = { 60.0f, 250.0f, 1000.0f, 4000.0f, 16000.0f };
            float log_span = logf(AV_MAX_FREQ_HZ / AV_MIN_FREQ_HZ);
            for (int i = 0; i < 5; ++i) {
                float t = av_clampf(logf(k_hz[i] / AV_MIN_FREQ_HZ) / log_span, 0.0f, 1.0f);
                float lx = plot.x + t * plot.w - 14.0f;
                if (lx < plot.x) lx = plot.x;
                if (lx + 28.0f > plot.x + plot.w) lx = plot.x + plot.w - 28.0f;
                int align = (i == 0) ? -1 : ((i == 4) ? 1 : 0);
                ed_ui_label_at((EdRect){ lx, plot.y + plot.h + 1.0f, 28.0f, 11.0f },
                               k_lbl[i], ED_FONT_UI_SM, ED_COL_TEXT_MUTED, align);
            }
        }
    }

    ed_ui_pop_clip();
}

static void av_draw_meters(EdAudioViz *viz, EdRect r) {
    if (r.w < 56.0f || r.h < 40.0f) return;
    ed_ui_draw_rect(r, ED_UI_RAD_CTRL, AV_COL_WELL, ED_COL_BORDER, 1.0f);
    ed_ui_push_clip(r);

    /* Clicking the meter box clears latched peak-hold & clip LEDs. */
    const EdInput *in = ed_ui_get_input();
    if (in && (in->pressed & ED_MB_LEFT) && ed_ui_rect_contains(r, in->mx, in->my)) {
        ed_audio_viz_reset_peaks(viz);
    }

    float pad = 5.0f;
    float readout_h = r.h >= 112.0f ? 42.0f : 26.0f;
    float top_h = 12.0f;
    float bar_h = r.h - pad * 2.0f - top_h - readout_h - 4.0f;
    float bar_y = r.y + pad + top_h;

    if (bar_h > 14.0f) {
        float scale_w = r.w >= 86.0f ? 22.0f : 0.0f;
        float avail_w = r.w - pad * 2.0f - scale_w;
        float gap = 5.0f;
        float bw = (avail_w - gap) * 0.5f;
        if (bw > 18.0f) bw = 18.0f;
        float start_x = r.x + pad + (avail_w - (bw * 2.0f + gap)) * 0.5f;

        const float vu_db[2]   = { viz->vu_db_l, viz->vu_db_r };
        const float pk_db[2]   = { viz->peak_db_l, viz->peak_db_r };
        const float hold_db[2] = { viz->hold_db_l, viz->hold_db_r };
        const bool  clip[2]    = { viz->clip_l, viz->clip_r };
        const char *ch[2]      = { "L", "R" };

        int segs = (int)av_clampf(bar_h / 5.0f, 6.0f, 18.0f);
        for (int c = 0; c < 2; ++c) {
            float bx = start_x + (float)c * (bw + gap);
            /* Clip LED + channel label */
            uint32_t led = clip[c] ? AV_COL_CLIP
                         : (hold_db[c] >= AV_WARN_DB ? AV_COL_HOT : 0xFF232730u);
            ed_ui_draw_rect((EdRect){ bx, r.y + pad, bw, 3.0f }, 1.0f, led, 0u, 0.0f);
            ed_ui_label_at((EdRect){ bx, r.y + pad + 2.0f, bw, 10.0f },
                           ch[c], ED_FONT_UI_SM, ED_COL_TEXT_SECONDARY, 0);

            EdRect track = { bx, bar_y, bw, bar_h };
            ed_ui_draw_rect(track, 2.0f, 0xFF151820u, 0x14FFFFFFu, 1.0f);

            /* Faint peak envelope behind brighter VU/RMS body */
            float pk_n = av_db_to_norm(pk_db[c]);
            if (pk_n > 0.01f) {
                float ph = bar_h * pk_n;
                ed_ui_draw_rect((EdRect){ bx + 1.0f, bar_y + bar_h - ph, bw - 2.0f, ph },
                                1.0f, 0x44F08A3Cu, 0u, 0.0f);
            }

            av_draw_grad_vbar((EdRect){ bx + 1.0f, bar_y + 1.0f, bw - 2.0f, bar_h - 2.0f },
                              av_db_to_norm(vu_db[c]), segs, 0.75f);

            /* dBFS peak-hold cap */
            float hn = av_db_to_norm(hold_db[c]);
            if (hn > 0.01f) {
                float hy = bar_y + bar_h * (1.0f - hn);
                if (hy < bar_y) hy = bar_y;
                if (hy > bar_y + bar_h - 2.0f) hy = bar_y + bar_h - 2.0f;
                uint32_t hcol = hold_db[c] >= AV_CLIP_DB ? AV_COL_CLIP
                              : (hold_db[c] >= AV_WARN_DB ? AV_COL_HOT : AV_COL_CAP_LO);
                ed_ui_draw_rect((EdRect){ bx, hy, bw, 2.0f }, 0.5f, hcol, 0u, 0.0f);
            }
        }

        if (scale_w > 0.0f) {
            static const float k_ticks[4] = { 0.0f, -12.0f, -24.0f, -48.0f };
            static const char *const k_tlbl[4] = { "0", "-12", "-24", "-48" };
            float sx = r.x + r.w - pad - scale_w;
            for (int i = 0; i < 4; ++i) {
                float ty = bar_y + bar_h * (1.0f - av_db_to_norm(k_ticks[i])) - 5.0f;
                ed_ui_label_at((EdRect){ sx, ty, scale_w, 10.0f },
                               k_tlbl[i], ED_FONT_UI_SM, ED_COL_TEXT_MUTED, 1);
            }
        }
    }

    /* Numeric dBFS peak-hold & LUFS-approx readouts */
    float ry = r.y + r.h - pad - readout_h;
    float rw = r.w - pad * 2.0f;
    char buf[48];
    float max_pk = fmaxf(viz->max_db_l, viz->max_db_r);
    if (max_pk <= ED_AUDIO_VIZ_DB_FLOOR + 0.1f) {
        snprintf(buf, sizeof(buf), "PK  -inf");
    } else {
        snprintf(buf, sizeof(buf), "PK %+.1f", (double)max_pk);
    }
    uint32_t pk_col = (viz->clip_l || viz->clip_r) ? AV_COL_CLIP
                    : (max_pk >= AV_WARN_DB ? AV_COL_HOT : ED_COL_TEXT_PRIMARY);
    ed_ui_label_at((EdRect){ r.x + pad, ry, rw, 13.0f }, buf, ED_FONT_MONO, pk_col, 0);

    if (viz->lufs_momentary <= AV_LUFS_FLOOR + 0.5f) {
        snprintf(buf, sizeof(buf), "LU  -inf");
    } else {
        snprintf(buf, sizeof(buf), "LU %5.1f", (double)viz->lufs_momentary);
    }
    ed_ui_label_at((EdRect){ r.x + pad, ry + 13.0f, rw, 13.0f },
                   buf, ED_FONT_MONO, ED_COL_GOLD, 0);

    if (readout_h >= 40.0f) {
        if (viz->has_ext_meters) {
            snprintf(buf, sizeof(buf), "%uv %.1fGR",
                     viz->ext_meters.active_voices, (double)viz->ext_meters.limiter_gr_db);
        } else if (viz->lufs_short <= AV_LUFS_FLOOR + 0.5f) {
            snprintf(buf, sizeof(buf), "ST  -inf");
        } else {
            snprintf(buf, sizeof(buf), "ST %5.1f", (double)viz->lufs_short);
        }
        ed_ui_label_at((EdRect){ r.x + pad, ry + 26.0f, rw, 13.0f },
                       buf, ED_FONT_UI_SM, ED_COL_TEXT_MUTED, 0);
    }

    ed_ui_pop_clip();
}

void ed_audio_viz_draw(EdAudioViz *viz, void *ui, EdRect rect) {
    (void)ui; /* ed_ui uses a global immediate-mode frame context */
    if (!viz || rect.w < 96.0f || rect.h < 64.0f) return;

    ed_audio_viz_update(viz, ed_ui_get_dt());

    ed_ui_push_id_str("ed_audio_viz");
    ed_ui_draw_rect(rect, ED_UI_RAD_CARD, AV_COL_CARD, ED_COL_BORDER, 1.0f);
    ed_ui_push_clip(rect);

    const float pad = 6.0f;
    const float hdr_h = 22.0f;
    const float gap = 6.0f;

    /* Header bar */
    float hx = rect.x + pad;
    float hy = rect.y + pad;
    float hw = rect.w - pad * 2.0f;
    float right_x = hx + hw;

    /* 1-click Export 10s Preview WAV button */
    char exp_lbl[32];
    EdBtnStyle exp_style = ED_BTN_PRIMARY;
    if (viz->rec_writer && viz->rec_frames_target > 0u) {
        float sec = (float)viz->rec_frames_done / (float)viz->sample_rate;
        snprintf(exp_lbl, sizeof(exp_lbl), "REC %.1f/10s", (double)sec);
        exp_style = ED_BTN_DANGER;
    } else {
        snprintf(exp_lbl, sizeof(exp_lbl), hw >= 320.0f ? "Export 10s WAV" : "10s WAV");
    }
    float exp_w = hw >= 320.0f ? 104.0f : 66.0f;
    right_x -= exp_w;
    if (ed_ui_button_at((EdRect){ right_x, hy, exp_w, hdr_h }, exp_lbl, exp_style)) {
        bool ok = ed_audio_viz_trigger_export(viz);
        if (viz->status[0] != '\0') {
            ed_ui_toast(ok ? ED_TOAST_OK : ED_TOAST_ERR, "%s", viz->status);
        }
    }

    /* Compact mode buttons if width permits */
    if (hw >= 250.0f) {
        float bw = 46.0f;
        right_x -= (bw + 4.0f);
        if (ed_ui_button_at((EdRect){ right_x, hy, bw, hdr_h },
                            viz->frozen ? "Live" : "Hold",
                            viz->frozen ? ED_BTN_PRIMARY : ED_BTN_GHOST)) {
            viz->frozen = !viz->frozen;
        }
    }
    if (hw >= 380.0f) {
        float bw = 46.0f;
        right_x -= (bw + 4.0f);
        if (ed_ui_button_at((EdRect){ right_x, hy, bw, hdr_h },
                            viz->split_scope ? "Dual" : "Split", ED_BTN_GHOST)) {
            viz->split_scope = !viz->split_scope;
        }
    }
    if (hw >= 440.0f) {
        float bw = 42.0f;
        right_x -= (bw + 4.0f);
        if (ed_ui_button_at((EdRect){ right_x, hy, bw, hdr_h }, "Rst", ED_BTN_GHOST)) {
            ed_audio_viz_reset_peaks(viz);
        }
    }

    float title_w = fmaxf(40.0f, right_x - hx - 6.0f);
    if (viz->status[0] != '\0' && title_w >= 160.0f) {
        ed_ui_label_at((EdRect){ hx, hy, title_w, hdr_h }, viz->status,
                       ED_FONT_UI_SM, viz->status_is_err ? ED_COL_ERR : ED_COL_GOLD, -1);
    } else {
        ed_ui_label_at((EdRect){ hx, hy, title_w, hdr_h }, "AUDIO VISUALIZER",
                       ED_FONT_UI_SEMI, ED_COL_TEXT_PRIMARY, -1);
    }

    /* Body: left (scope + 32-band spectrum) + right (L/R VU & LUFS meters) */
    EdRect body = {
        rect.x + pad,
        rect.y + pad + hdr_h + gap,
        rect.w - pad * 2.0f,
        rect.h - pad * 2.0f - hdr_h - gap
    };
    if (body.w > 40.0f && body.h > 28.0f) {
        float meter_w = body.w >= 360.0f ? 96.0f : (body.w >= 220.0f ? 74.0f : 0.0f);
        EdRect main_r = { body.x, body.y,
                          meter_w > 0.0f ? (body.w - meter_w - gap) : body.w,
                          body.h };

        if (main_r.w >= 380.0f && main_r.h < 230.0f) {
            /* Wide bottom-dock layout: side-by-side */
            float sw = (main_r.w - gap) * 0.44f;
            av_draw_scope(viz, (EdRect){ main_r.x, main_r.y, sw, main_r.h });
            av_draw_spectrum(viz, (EdRect){ main_r.x + sw + gap, main_r.y,
                                            main_r.w - sw - gap, main_r.h });
        } else {
            /* Inspector / tall layout: stacked */
            float sh = (main_r.h - gap) * 0.42f;
            av_draw_scope(viz, (EdRect){ main_r.x, main_r.y, main_r.w, sh });
            av_draw_spectrum(viz, (EdRect){ main_r.x, main_r.y + sh + gap,
                                            main_r.w, main_r.h - sh - gap });
        }

        if (meter_w > 0.0f) {
            av_draw_meters(viz, (EdRect){ body.x + body.w - meter_w, body.y,
                                          meter_w, body.h });
        }
    }

    ed_ui_pop_clip();
    ed_ui_pop_id();
}
