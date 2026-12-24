/*
 * SUNSTRING (bow v6 / Wave 7) — Pure-C23 48 kHz Stereo Procedural Audio Engine
 *
 * Zero external assets. Zero ObjC/ARC. Zero heap allocations, locks, or syscalls
 * on the real-time audio render thread (only audio_dsp_create/destroy touch the
 * heap via a single 128-byte-aligned allocation).
 *
 * Compile: clang -std=c23 -O3 -Wall -Wextra -Werror -c audio_dsp.c
 */

#include "audio_mac.h"

#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

/* ============================================================================
 * 1. Constants & Tuning
 * ============================================================================ */

#define DSP_SR              48000.0f
#define DSP_INV_SR          (1.0f / 48000.0f)
#define DSP_PI              3.14159265358979323846f
#define DSP_TAU             6.28318530717958647692f
#define DSP_HALF_PI         1.57079632679489661923f
#define DSP_SUBBLOCK        64u

/* Strictly <= -1.0 dBFS (0.8912509f); 0.880f = -1.11 dBFS leaves margin for s16 rounding. */
#define DSP_LIM_CEIL        0.880f
#define DSP_LIM_LOOKAHEAD   72u     /* 1.5 ms @ 48 kHz */
#define DSP_LIM_BUCKETS     9u      /* 9 * 8 = 72 */
#define DSP_LIM_BUCKET_SZ   8u

#define DSP_ITD_CAP         32u     /* >= 20 smp (0.42 ms @ 48 kHz) */
#define DSP_KS_LEN          1024u   /* down to 46.875 Hz @ 48 kHz */
#define DSP_KS_MASK         (DSP_KS_LEN - 1u)
#define DSP_KS_POOL         12u     /* shared SFX Karplus-Strong lines */
#define DSP_HARP_VOICES     4u      /* dedicated music KS harp/koto lines */
#define DSP_SHATTER_GRAINS  16u     /* Poisson granular horde-shatter cloud */
#define DSP_CHIME_VOICES    4u      /* ambient shrine harmonic chimes */

/* 8x8 Hadamard FDN reverb sizes (SYNTHESIS.md §8) */
#define FDN_LINES           8u
#define FDN_LINE_CAP        4608u   /* > 4391 + 6 smp LFO margin */
#define FDN_PREDELAY_SMP    1824u   /* 38 ms @ 48 kHz */
#define FDN_ER_CAP          8192u   /* > 149 ms (7152 smp) */
#define FDN_ER_MASK         (FDN_ER_CAP - 1u)
#define FDN_AP_CAP          512u    /* > 443 smp */
#define FDN_SHIM_CAP        4096u   /* ~85 ms dual-window +12 st shifter */
#define FDN_SHIM_MASK       (FDN_SHIM_CAP - 1u)

/* Mirror Tarn pond & Helion Orrery world coordinates (SYNTHESIS.md §1.2) */
#define POND_X              (-11.0f)
#define POND_Z              (-6.0f)
#define ORRERY_X            0.0f
#define ORRERY_Z            (-48.0f)

/* Mood / Mode / Boss-phase tags matching hud_abi.blood & game_abi.h */
#define MOOD_GOLDEN         0u
#define MOOD_DUSK           1u
#define MOOD_STORM          2u
#define MOOD_ECLIPSE        3u
#define MOOD_DAWN           4u

#define MODE_PAUSED         3u
#define MODE_VICTORY        4u
#define BOSS_DAWN           6u

static const uint32_t k_fdn_delays[FDN_LINES] = {
    1499u, 1783u, 2111u, 2477u, 2887u, 3329u, 3821u, 4391u
};
static const float k_fdn_lfo_hz[FDN_LINES] = {
    0.37f, 0.43f, 0.49f, 0.53f, 0.58f, 0.62f, 0.67f, 0.71f
};
static const uint32_t k_er_taps[6] = {
    912u, 1488u, 2544u, 3792u, 5424u, 7152u /* 19, 31, 53, 79, 113, 149 ms */
};
static const float k_er_gains[6] = {
    0.30f, 0.24f, 0.19f, 0.15f, 0.11f, 0.08f
};
static const uint32_t k_ap_len_l[4] = { 149u, 211u, 307u, 431u };
static const uint32_t k_ap_len_r[4] = { 157u, 223u, 313u, 443u };

/* D major & D minor pentatonic scales, D5..D7 (11 steps) in Hz */
static const float k_pent_maj_hz[11] = {
    587.33f, 659.25f, 739.99f, 880.00f, 987.77f,
    1174.66f, 1318.51f, 1479.98f, 1760.00f, 1975.53f, 2349.32f
};
static const float k_pent_min_hz[11] = {
    587.33f, 698.46f, 783.99f, 880.00f, 1046.50f,
    1174.66f, 1396.91f, 1567.98f, 1760.00f, 2093.00f, 2349.32f
};

/* Helion Orrery drone root stepping D -> C -> Bb -> A -> G as shrines break (0..4) */
static const float k_orrery_root_hz[5] = {
    36.708f, /* D1  (0/4) */
    32.703f, /* C1  (1/4) */
    29.135f, /* Bb0 (2/4) */
    27.500f, /* A0  (3/4) */
    24.500f  /* G0  (4/4) */
};

/* Rime 6-partial inharmonic ice/glass bank */
static const float k_rime_ratios[6] = { 1.00f, 1.58f, 2.31f, 3.17f, 4.42f, 5.87f };

/* Modal chord tables: 4 chords x 6 voices (Hz), all centered on D */
/* 0: D Lydian (Golden Hour / Dusk): Dmaj9#11 -> E/D -> Bm11 -> Dmaj9 */
static const float k_chords_lydian[4][6] = {
    { 146.83f, 220.00f, 277.18f, 329.63f, 369.99f, 415.30f }, /* D3 A3 C#4 E4 F#4 G#4 */
    { 146.83f, 246.94f, 329.63f, 415.30f, 493.88f, 659.25f }, /* D3 B3 E4 G#4 B4 E5   */
    { 123.47f, 185.00f, 220.00f, 293.66f, 329.63f, 369.99f }, /* B2 F#3 A3 D4 E4 F#4  */
    { 146.83f, 220.00f, 293.66f, 369.99f, 440.00f, 554.37f }, /* D3 A3 D4 F#4 A4 C#5  */
};
/* 1: D Dorian / Epic D minor (Storm / Eclipse / high intensity): Dm11 -> Bbmaj7 -> C6 -> Asus4/A */
static const float k_chords_epic[4][6] = {
    { 146.83f, 220.00f, 261.63f, 329.63f, 349.23f, 440.00f }, /* D3 A3 C4 E4 F4 A4    */
    { 116.54f, 174.61f, 220.00f, 293.66f, 349.23f, 440.00f }, /* Bb2 F3 A3 D4 F4 A4   */
    { 130.81f, 196.00f, 261.63f, 329.63f, 392.00f, 440.00f }, /* C3 G3 C4 E4 G4 A4    */
    { 110.00f, 164.81f, 220.00f, 293.66f, 329.63f, 440.00f }, /* A2 E3 A3 D4 E4 A4    */
};
/* 2: Radiant Dawn (D Lydian-Ionian luminous bloom): Dmaj9 -> A/D -> Gmaj9#11 -> Dmaj9 */
static const float k_chords_dawn[4][6] = {
    { 146.83f, 220.00f, 293.66f, 369.99f, 554.37f, 659.25f }, /* D3 A3 D4 F#4 C#5 E5  */
    { 146.83f, 220.00f, 277.18f, 329.63f, 440.00f, 659.25f }, /* D3 A3 C#4 E4 A4 E5   */
    { 146.83f, 196.00f, 246.94f, 369.99f, 440.00f, 554.37f }, /* D3 G3 B3 F#4 A4 C#5  */
    { 146.83f, 220.00f, 369.99f, 440.00f, 587.33f, 739.99f }, /* D3 A3 F#4 A4 D5 F#5  */
};

/* Chord bass roots (Hz, octave 1) for sub-bass & cello ostinato */
static const float k_bass_lydian[4] = { 36.71f, 41.20f, 30.87f, 36.71f };
static const float k_bass_epic[4]   = { 36.71f, 29.14f, 32.70f, 27.50f };
static const float k_bass_dawn[4]   = { 36.71f, 36.71f, 36.71f, 36.71f };

/* Soaring climax melody (8 half-bar notes, Hz) */
static const float k_lead_epic[8] = {
    293.66f, 349.23f, 440.00f, 523.25f, 587.33f, 523.25f, 659.25f, 587.33f
};
static const float k_lead_dawn[8] = {
    369.99f, 440.00f, 587.33f, 659.25f, 739.99f, 659.25f, 587.33f, 880.00f
};

/* ============================================================================
 * 2. Fast Math, PRNG, Oscillators & Filters
 * ============================================================================ */

static inline float clampf(float x, float lo, float hi) {
    return x < lo ? lo : (x > hi ? hi : x);
}

static inline float lerpf(float a, float b, float t) {
    return a + (b - a) * t;
}

static inline float smoothstepf(float e0, float e1, float x) {
    float t = clampf((x - e0) / (e1 - e0), 0.0f, 1.0f);
    return t * t * (3.0f - 2.0f * t);
}

static inline float safe_f32(float x) {
    return isfinite(x) ? x : 0.0f;
}

/* Padé tanh(x) = x(27 + x^2) / (27 + 9x^2), exact clamp at |x| >= 3 */
static inline float pade_tanh(float x) {
    if (x >= 3.0f) return 1.0f;
    if (x <= -3.0f) return -1.0f;
    float x2 = x * x;
    return x * (27.0f + x2) / (27.0f + 9.0f * x2);
}

/* Fast sine for normalized phase p in [0, 1) (wraps arbitrary finite p). */
static inline float wrap01(float p) {
    p -= floorf(p);
    return p;
}

static inline float fast_sin01(float p) {
    p -= floorf(p);
    float x = p * 2.0f - 1.0f; /* [-1, 1) */
    /* Parabolic sine + precision refinement (max err ~0.001, zero NaN) */
    float y = 4.0f * x * (1.0f - fabsf(x));
    y = 0.225f * (y * fabsf(y) - y) + y;
    return -y; /* matches sin(2*pi*p) sign at p=0.25 -> +1 */
}

static inline float poly_blep(float t, float dt) {
    if (dt <= 0.0f) return 0.0f;
    if (t < dt) {
        t /= dt;
        return t + t - t * t - 1.0f;
    }
    if (t > 1.0f - dt) {
        t = (t - 1.0f) / dt;
        return t * t + t + t + 1.0f;
    }
    return 0.0f;
}

static inline float osc_saw(float *phase, float freq_hz) {
    float dt = clampf(freq_hz * DSP_INV_SR, 0.0f, 0.48f);
    float p = *phase;
    float v = 2.0f * p - 1.0f - poly_blep(p, dt);
    p += dt;
    if (p >= 1.0f) p -= 1.0f;
    *phase = p;
    return v;
}

static inline float osc_sq(float *phase, float freq_hz) {
    float dt = clampf(freq_hz * DSP_INV_SR, 0.0f, 0.48f);
    float p = *phase;
    float v = (p < 0.5f) ? 1.0f : -1.0f;
    v += poly_blep(p, dt);
    v -= poly_blep(p + 0.5f >= 1.0f ? p - 0.5f : p + 0.5f, dt);
    p += dt;
    if (p >= 1.0f) p -= 1.0f;
    *phase = p;
    return v;
}

static inline float osc_sin(float *phase, float freq_hz) {
    float p = *phase;
    float v = fast_sin01(p);
    p += freq_hz * DSP_INV_SR;
    p -= floorf(p);
    *phase = p;
    return v;
}

/* xoshiro128+ PRNG */
typedef struct Rng128 {
    uint32_t s[4];
} Rng128;

static inline uint32_t rotl32(uint32_t x, int k) {
    return (x << k) | (x >> (32 - k));
}

static void rng_seed(Rng128 *r, uint32_t seed) {
    uint32_t z = seed ^ 0x9E3779B9u;
    for (int i = 0; i < 4; ++i) {
        z += 0x6D2B79F5u;
        uint32_t t = (z ^ (z >> 15)) * (z | 1u);
        t ^= t + ((t ^ (t >> 7)) * (t | 61u));
        r->s[i] = t ^ (t >> 14);
        if (r->s[i] == 0u) r->s[i] = 0xA3C59AC3u + (uint32_t)i;
    }
}

static inline uint32_t rng_u32(Rng128 *r) {
    const uint32_t res = r->s[0] + r->s[3];
    const uint32_t t = r->s[1] << 9;
    r->s[2] ^= r->s[0];
    r->s[3] ^= r->s[1];
    r->s[1] ^= r->s[2];
    r->s[0] ^= r->s[3];
    r->s[2] ^= t;
    r->s[3] = rotl32(r->s[3], 11);
    return res;
}

static inline float rng_u01(Rng128 *r) {
    return (float)(rng_u32(r) >> 8) * (1.0f / 16777216.0f);
}

static inline float rng_bi(Rng128 *r) {
    return rng_u01(r) * 2.0f - 1.0f;
}

/* Cytomic TPT Zero-Delay-Feedback State Variable Filter */
typedef struct Svf {
    float ic1eq, ic2eq;
    float g, k, a1, a2, a3;
} Svf;

static inline void svf_set(Svf *f, float fc_hz, float q) {
    float fc = clampf(fc_hz, 20.0f, 19500.0f);
    float qq = clampf(q, 0.25f, 24.0f);
    float g = tanf(DSP_PI * fc * DSP_INV_SR);
    float k = 1.0f / qq;
    float a1 = 1.0f / (1.0f + g * (g + k));
    f->g = g;
    f->k = k;
    f->a1 = a1;
    f->a2 = g * a1;
    f->a3 = g * f->a2;
}

static inline void svf_tick(Svf *f, float v0, float *lp, float *bp, float *hp) {
    float v3 = v0 - f->ic2eq;
    float v1 = f->a1 * f->ic1eq + f->a2 * v3;
    float v2 = f->ic2eq + f->a2 * f->ic1eq + f->a3 * v3;
    f->ic1eq = 2.0f * v1 - f->ic1eq;
    f->ic2eq = 2.0f * v2 - f->ic2eq;
    if (lp) *lp = v2;
    if (bp) *bp = v1;
    if (hp) *hp = v0 - f->k * v1 - v2;
}

static inline float svf_lp(Svf *f, float v0) {
    float lp = 0.0f;
    svf_tick(f, v0, &lp, NULL, NULL);
    return lp;
}

static inline float svf_bp(Svf *f, float v0) {
    float bp = 0.0f;
    svf_tick(f, v0, NULL, &bp, NULL);
    return bp;
}

static inline float svf_hp(Svf *f, float v0) {
    float hp = 0.0f;
    svf_tick(f, v0, NULL, NULL, &hp);
    return hp;
}

static inline float onepole_coeff(float fc_hz) {
    float fc = clampf(fc_hz, 5.0f, 22000.0f);
    return 1.0f - expf(-DSP_TAU * fc * DSP_INV_SR);
}

static inline float slew_coeff(float tau_s, float dt_s) {
    if (tau_s <= 1e-5f) return 1.0f;
    return 1.0f - expf(-dt_s / tau_s);
}

/* Karplus-Strong plucked string resonator with fractional delay & damping */
typedef struct KsLine {
    float    buf[DSP_KS_LEN];
    uint32_t wpos;
    float    delay;
    float    damp;
    float    feedback;
    float    lp_z;
    uint32_t active;
    uint32_t owner; /* voice id + 1, or 0 if free */
} KsLine;

static void ks_pluck(KsLine *ks, Rng128 *rng, float freq_hz, float damp,
                     float feedback, float brightness, float amp) {
    float d = clampf(DSP_SR / clampf(freq_hz, 50.0f, 3200.0f), 12.0f, (float)(DSP_KS_LEN - 4u));
    ks->delay = d;
    ks->damp = clampf(damp, 0.05f, 0.92f);
    ks->feedback = clampf(feedback, 0.85f, 0.9985f);
    ks->lp_z = 0.0f;
    ks->wpos = 0u;
    ks->active = 1u;
    uint32_t n = (uint32_t)d + 4u;
    if (n > DSP_KS_LEN) n = DSP_KS_LEN;
    float z = 0.0f;
    float b = clampf(brightness, 0.08f, 1.0f);
    for (uint32_t i = 0; i < DSP_KS_LEN; ++i) {
        if (i < n) {
            float w = rng_bi(rng);
            /* Mix filtered noise with a crisp triangle pluck shape for warm pitch */
            float u = (float)i / (float)n;
            float tri = (u < 0.18f) ? (u / 0.18f) : (1.0f - (u - 0.18f) / 0.82f);
            tri = tri * 2.0f - 1.0f;
            z += b * (w - z);
            ks->buf[i] = (z * 0.65f + tri * 0.35f) * amp;
        } else {
            ks->buf[i] = 0.0f;
        }
    }
}

static inline float ks_tick(KsLine *ks) {
    if (!ks->active) return 0.0f;
    float rpos = (float)ks->wpos - ks->delay;
    if (rpos < 0.0f) rpos += (float)DSP_KS_LEN;
    uint32_t i0 = (uint32_t)rpos & DSP_KS_MASK;
    uint32_t i1 = (i0 + 1u) & DSP_KS_MASK;
    float frac = rpos - floorf(rpos);
    float s = ks->buf[i0] + (ks->buf[i1] - ks->buf[i0]) * frac;
    ks->lp_z += ks->damp * (s - ks->lp_z);
    float out = ks->lp_z * ks->feedback;
    ks->buf[ks->wpos] = out;
    ks->wpos = (ks->wpos + 1u) & DSP_KS_MASK;
    return out;
}

/* ============================================================================
 * 3. Engine State Structs
 * ============================================================================ */

typedef struct BowVoice {
    uint32_t active;
    uint32_t cue_id;
    uint32_t bus;
    uint32_t prio;
    uint32_t flags;
    uint32_t voice_key;
    uint32_t age_smp;
    uint32_t dur_smp;
    uint32_t start_seq;

    float    px, py, pz;
    float    gain;
    float    pitch;
    float    param;
    float    base_hz;
    float    d_ref;
    float    rev_scale;
    float    cur_env;   /* for voice-steal ranking */
    float    last_l, last_r;

    /* 3D spatialization (updated per 64-sample sub-block) */
    float    gl, gr;
    float    wet;
    float    air_a;
    float    air_z;
    float    itd_buf[DSP_ITD_CAP];
    uint32_t itd_w;
    uint32_t itd_dl, itd_dr;

    /* Oscillator phases & filter state */
    float    ph[6];
    float    aux[4];
    Svf      f1, f2;
    int32_t  ks_a, ks_b; /* indices into dsp->ks_pool, or -1 */
    Rng128   rng;
} BowVoice;

typedef struct ShatterGrain {
    uint32_t active;
    float    age, dur;
    float    freq, ph;
    float    amp, pan;
    float    lp_z;
} ShatterGrain;

typedef struct ChimeVoice {
    float    ph, freq, env, decay, pan;
} ChimeVoice;

typedef struct FdnReverb {
    float    hp_xl, hp_yl, hp_xr, hp_yr;
    float    er_l[FDN_ER_CAP];
    float    er_r[FDN_ER_CAP];
    uint32_t er_w;

    float    ap_l[4][FDN_AP_CAP];
    float    ap_r[4][FDN_AP_CAP];
    uint32_t ap_wl[4];
    uint32_t ap_wr[4];

    float    line[FDN_LINES][FDN_LINE_CAP];
    uint32_t line_w[FDN_LINES];
    float    damp_z[FDN_LINES];
    float    lfo_ph[FDN_LINES];
    float    fb_gain[FDN_LINES];
    float    damp_a[FDN_LINES];

    /* Dual-windowed +12 st octave shimmer shifter */
    float    shim_buf[FDN_SHIM_CAP];
    uint32_t shim_w;
    float    shim_ph;
    float    shim_amt;
    float    shim_lp;
} FdnReverb;

typedef struct MusicState {
    double   beat_pos;
    uint32_t last_step16;
    uint32_t bar_idx;
    float    bpm;
    float    intensity;     /* smoothed 0..1 */
    float    dawn_blend;    /* 0..1 Radiant Dawn resolution */
    float    epic_blend;    /* 0..1 Dorian/Epic vs Lydian */

    /* Layer 1: 6-voice detuned PolyBLEP pad (2 osc each) */
    float    pad_ph_a[6];
    float    pad_ph_b[6];
    float    pad_hz[6];
    Svf      pad_lp_l, pad_lp_r;
    float    pad_lfo_ph;

    /* Layer 2: 4-voice KS harp/koto + bell overtone */
    KsLine   harp[DSP_HARP_VOICES];
    float    harp_pan[DSP_HARP_VOICES];
    float    harp_bell_ph[DSP_HARP_VOICES];
    float    harp_bell_hz[DSP_HARP_VOICES];
    float    harp_bell_env[DSP_HARP_VOICES];
    uint32_t harp_next;
    uint32_t harp_note_idx;

    /* Layer 3: Pulsing spiccato low cellos / ostinato */
    float    cello_ph_a, cello_ph_b;
    float    cello_hz, cello_env;
    Svf      cello_lp;

    /* Layer 4: Taiko / Shime-daiko / Sub-bass */
    float    taiko_ph, taiko_ph2, taiko_env, taiko_pitch_env, taiko_slap_env;
    float    taiko_pan;
    Svf      taiko_slap_bp;
    float    shime_ph, shime_env, shime_pitch_env, shime_noise_env;
    float    sub_ph, sub_hz, sub_env;

    /* Layer 5: Distorted-brass braam + soaring choir-formant supersaw + riser */
    float    brass_ph[5];
    float    brass_hz, brass_env;
    Svf      brass_lp_l, brass_lp_r;
    float    choir_ph[4];
    float    choir_hz, choir_vib_ph;
    Svf      choir_f1_l, choir_f2_l, choir_f1_r, choir_f2_r;
    float    riser_env;
    Svf      riser_bp;
} MusicState;

struct BowAudioDsp {
    /* ---- Lock-free SPSC event ring (1024 x 32 B) ---- */
    alignas(128) _Atomic uint32_t ring_head; /* consumer (audio thread) */
    alignas(128) _Atomic uint32_t ring_tail; /* producer (sim/main thread) */
    BowAudioEvent ring[BOW_AUDIO_RING_CAP];

    /* ---- Wait-free triple-buffered BowAudioFrame ---- */
    alignas(128) _Atomic uint32_t tb_shared; /* bits 0..1 = idx, bit 2 = dirty */
    uint32_t      tb_write_idx;
    uint32_t      tb_read_idx;
    BowAudioFrame tb_buf[3];

    /* ---- Lock-free 5-bus mixer gains & live Editor meters ---- */
    _Atomic float    mix_gain[BOW_MIX_COUNT];
    _Atomic uint32_t muted;
    _Atomic bool     reset_requested;
    _Atomic float    meter_peak_l[BOW_MIX_COUNT];
    _Atomic float    meter_peak_r[BOW_MIX_COUNT];
    _Atomic float    meter_rms;
    _Atomic float    meter_gr_db;
    _Atomic float    meter_intensity;
    _Atomic uint32_t meter_active_voices;
    _Atomic uint32_t meter_stolen;
    _Atomic uint32_t meter_dropped;

    /* ---- Audio-thread-owned DSP state ---- */
    Rng128        rng;
    uint32_t      voice_seq;
    uint32_t      stolen_local;
    BowAudioFrame cur_frame;
    float         slew_lx, slew_ly, slew_lz, slew_yaw;
    float         slew_draw, prev_draw, draw_vel;
    float         slew_speed, slew_alt, slew_wind, slew_focus, slew_orr_dist;
    float         slew_mix[BOW_MIX_COUNT];
    float         slew_mute;
    uint32_t      auto_combo_step;
    float         auto_combo_timer;

    /* Continuous bow foley (stick-slip creak + taut harmonic hum) */
    float         creak_ph, creak_env;
    Svf           creak_f1, creak_f2;
    float         taut_ph1, taut_ph2, taut_ph3;

    /* Continuous world ambience */
    float         wind_pink_l, wind_pink_r;
    float         wind_lfo1, wind_lfo2;
    Svf           wind_bp_l, wind_bp_r, wind_hi_l, wind_hi_r;
    float         pond_lfo1, pond_lfo2, pond_drop_ph, pond_drop_hz, pond_drop_env;
    Svf           pond_bp;
    ChimeVoice    chimes[DSP_CHIME_VOICES];
    float         chime_timer;
    float         orr_hz, orr_ph[4], orr_pulse_ph;
    Svf           orr_lp;
    float         horde_z_l, horde_z_r, horde_lfo;
    Svf           horde_bp;
    float         hb_ph; /* Focus-Time heartbeat */

    /* Shot-noise-normalized Poisson granular horde-shatter cloud */
    ShatterGrain  grains[DSP_SHATTER_GRAINS];
    float         shatter_rate;     /* smoothed kills/sec */
    float         shatter_lambda;   /* active grains/sec */
    float         shatter_accum;
    float         shatter_roar_env;
    float         shatter_roar_gain;
    float         shatter_sub_ph;
    float         shatter_pan;
    Svf           shatter_roar_lp;

    /* 64-voice pool + shared KS lines + click-free steal tail */
    BowVoice      voices[BOW_AUDIO_MAX_VOICES];
    KsLine        ks_pool[DSP_KS_POOL];
    float         steal_tail_l, steal_tail_r;

    /* Reactive music & 8x8 FDN reverb */
    MusicState    music;
    FdnReverb     fdn;
    float         shimmer_boost; /* decays after shrine purify / sunstring snap */

    /* Ducking, vacuum dip, Focus-Time LPF */
    float         duck_env;
    float         vac_timer;
    float         vac_gain;
    Svf           focus_lp_l, focus_lp_r;

    /* Mastering: 30 Hz DC blocker, 10 kHz warmth, 72-smp lookahead limiter */
    float         dc_xl, dc_yl, dc_xr, dc_yr;
    float         warm_zl, warm_zr;
    float         lim_dl[DSP_LIM_LOOKAHEAD];
    float         lim_dr[DSP_LIM_LOOKAHEAD];
    float         lim_pk[DSP_LIM_LOOKAHEAD];
    float         lim_bkt[DSP_LIM_BUCKETS];
    uint32_t      lim_w;
    float         lim_gain;

    /* Local decaying meters */
    float         pk_l[BOW_MIX_COUNT];
    float         pk_r[BOW_MIX_COUNT];
    float         rms_sq;
};

/* ============================================================================
 * 4. ARM64 Denormal Flush (FPCR.FZ)
 * ============================================================================ */

static inline uint64_t dsp_enter_ftz(void) {
#if defined(__aarch64__)
    uint64_t prev = 0;
    __asm__ volatile("mrs %0, fpcr" : "=r"(prev));
    uint64_t next = prev | (1ull << 24);
    if (next != prev) {
        __asm__ volatile("msr fpcr, %0" :: "r"(next));
    }
    return prev;
#else
    return 0;
#endif
}

static inline void dsp_leave_ftz(uint64_t prev) {
#if defined(__aarch64__)
    __asm__ volatile("msr fpcr, %0" :: "r"(prev));
#else
    (void)prev;
#endif
}

/* ============================================================================
 * 5. 8x8 Hadamard FDN Alpine-Valley Reverb
 * ============================================================================ */

static void fdn_update_params(FdnReverb *r, uint32_t mood, float intensity, float shimmer_boost) {
    float rt_lo = 3.8f;
    float rt_hi = 1.35f;
    float shim = 0.02f + 0.05f * smoothstepf(0.7f, 1.0f, intensity) + shimmer_boost;
    if (mood == MOOD_STORM) {
        rt_lo = 4.4f; rt_hi = 1.25f;
    } else if (mood == MOOD_ECLIPSE) {
        rt_lo = 5.2f; rt_hi = 1.10f;
    } else if (mood == MOOD_DAWN) {
        rt_lo = 4.4f; rt_hi = 1.80f;
        shim = fmaxf(shim, 0.18f);
    }
    r->shim_amt += 0.05f * (clampf(shim, 0.0f, 0.24f) - r->shim_amt);

    for (uint32_t i = 0; i < FDN_LINES; ++i) {
        float d_s = (float)k_fdn_delays[i] * DSP_INV_SR;
        float g_lo = powf(10.0f, -3.0f * d_s / rt_lo);
        float g_hi = powf(10.0f, -3.0f * d_s / rt_hi);
        /* 1-pole damping coefficient matching high-freq decay ratio */
        float ratio = clampf(g_hi / fmaxf(g_lo, 1e-4f), 0.15f, 0.98f);
        r->fb_gain[i] = clampf(g_lo, 0.2f, 0.955f);
        r->damp_a[i] = clampf(0.22f + 0.62f * ratio, 0.18f, 0.88f);
    }
}

static inline float allpass_tick(float *buf, uint32_t *wpos, uint32_t len, float x, float g) {
    uint32_t w = *wpos;
    float d = buf[w];
    float v = x + g * d;
    buf[w] = v;
    *wpos = (w + 1u >= len) ? 0u : (w + 1u);
    return d - g * v;
}

static inline void fdn_tick(FdnReverb *r, float in_l, float in_r, float *out_l, float *out_r) {
    /* 120 Hz 1-pole HPF (R = exp(-2*pi*120/48000) = 0.9844) */
    const float hp_r = 0.9844f;
    float xl = in_l - r->hp_xl + hp_r * r->hp_yl;
    float xr = in_r - r->hp_xr + hp_r * r->hp_yr;
    r->hp_xl = in_l; r->hp_yl = xl;
    r->hp_xr = in_r; r->hp_yr = xr;

    /* Write into early-reflection / pre-delay line */
    uint32_t ew = r->er_w;
    r->er_l[ew] = xl;
    r->er_r[ew] = xr;

    float er_sum_l = 0.0f, er_sum_r = 0.0f;
    for (uint32_t t = 0; t < 6u; ++t) {
        uint32_t idx = (ew - k_er_taps[t]) & FDN_ER_MASK;
        float g = k_er_gains[t];
        if ((t & 1u) == 0u) {
            er_sum_l += r->er_l[idx] * g;
            er_sum_r += r->er_r[idx] * (g * 0.65f);
        } else {
            er_sum_l += r->er_l[idx] * (g * 0.65f);
            er_sum_r += r->er_r[idx] * g;
        }
    }

    uint32_t pd_idx = (ew - FDN_PREDELAY_SMP) & FDN_ER_MASK;
    float dl = r->er_l[pd_idx];
    float dr = r->er_r[pd_idx];
    r->er_w = (ew + 1u) & FDN_ER_MASK;

    /* 4-stage Schroeder allpass diffusion (g = 0.62) */
    for (uint32_t s = 0; s < 4u; ++s) {
        dl = allpass_tick(r->ap_l[s], &r->ap_wl[s], k_ap_len_l[s], dl, 0.62f);
        dr = allpass_tick(r->ap_r[s], &r->ap_wr[s], k_ap_len_r[s], dr, 0.62f);
    }

    /* Read 8 modulated FDN delay lines */
    float v[FDN_LINES];
    for (uint32_t i = 0; i < FDN_LINES; ++i) {
        float lfo = fast_sin01(r->lfo_ph[i]);
        r->lfo_ph[i] += k_fdn_lfo_hz[i] * DSP_INV_SR;
        if (r->lfo_ph[i] >= 1.0f) r->lfo_ph[i] -= 1.0f;

        float delay = (float)k_fdn_delays[i] + 4.5f * lfo;
        float rp = (float)r->line_w[i] - delay;
        if (rp < 0.0f) rp += (float)FDN_LINE_CAP;
        uint32_t i0 = (uint32_t)rp;
        if (i0 >= FDN_LINE_CAP) i0 -= FDN_LINE_CAP;
        uint32_t i1 = (i0 + 1u >= FDN_LINE_CAP) ? 0u : (i0 + 1u);
        float frac = rp - floorf(rp);
        float s = r->line[i][i0] + (r->line[i][i1] - r->line[i][i0]) * frac;

        /* 1-pole HF absorption damping */
        r->damp_z[i] += r->damp_a[i] * (s - r->damp_z[i]);
        v[i] = safe_f32(r->damp_z[i] * r->fb_gain[i]);
    }

    /* Unitary 8-point Walsh-Hadamard transform (scale = 1/sqrt(8)) */
    float a0 = v[0] + v[1], a1 = v[0] - v[1];
    float a2 = v[2] + v[3], a3 = v[2] - v[3];
    float a4 = v[4] + v[5], a5 = v[4] - v[5];
    float a6 = v[6] + v[7], a7 = v[6] - v[7];

    float b0 = a0 + a2, b1 = a1 + a3, b2 = a0 - a2, b3 = a1 - a3;
    float b4 = a4 + a6, b5 = a5 + a7, b6 = a4 - a6, b7 = a5 - a7;

    const float norm = 0.35355339f;
    float h[FDN_LINES];
    h[0] = (b0 + b4) * norm; h[1] = (b1 + b5) * norm;
    h[2] = (b2 + b6) * norm; h[3] = (b3 + b7) * norm;
    h[4] = (b0 - b4) * norm; h[5] = (b1 - b5) * norm;
    h[6] = (b2 - b6) * norm; h[7] = (b3 - b7) * norm;

    /* Dual-windowed +12 st octave shimmer (reads at 2x speed, Hann crossfade) */
    float mono_fb = 0.25f * (v[0] + v[2] + v[4] + v[6]);
    r->shim_buf[r->shim_w] = mono_fb;
    float shim_out = 0.0f;
    if (r->shim_amt > 0.002f) {
        for (int g = 0; g < 2; ++g) {
            float p = r->shim_ph + (g == 1 ? 0.5f : 0.0f);
            if (p >= 1.0f) p -= 1.0f;
            /* Delay decreases at 1 smp/smp -> pitch = +1 octave */
            float d = (1.0f - p) * (float)(FDN_SHIM_CAP - 32u) + 16.0f;
            float rp = (float)r->shim_w - d;
            if (rp < 0.0f) rp += (float)FDN_SHIM_CAP;
            uint32_t i0 = (uint32_t)rp & FDN_SHIM_MASK;
            uint32_t i1 = (i0 + 1u) & FDN_SHIM_MASK;
            float fr = rp - floorf(rp);
            float win = 0.5f - 0.5f * fast_sin01(p + 0.25f); /* Hann: 0 at 0 & 1 */
            shim_out += (r->shim_buf[i0] + (r->shim_buf[i1] - r->shim_buf[i0]) * fr) * win;
        }
        r->shim_lp += 0.32f * (shim_out - r->shim_lp);
        shim_out = r->shim_lp * r->shim_amt;
    }
    r->shim_w = (r->shim_w + 1u) & FDN_SHIM_MASK;
    r->shim_ph += 1.0f / (float)(FDN_SHIM_CAP - 32u);
    if (r->shim_ph >= 1.0f) r->shim_ph -= 1.0f;

    /* Inject diffused stereo input + gentle shimmer feedback (soft-clamped) */
    const float fb_trim = 1.0f - 0.35f * r->shim_amt;
    for (uint32_t i = 0; i < FDN_LINES; ++i) {
        float inj = ((i & 1u) == 0u ? dl : dr) * 0.36f;
        float sh = ((i & 2u) == 0u ? shim_out : -shim_out) * 0.35f;
        float nv = h[i] * fb_trim + inj + sh;
        if (fabsf(nv) > 2.5f) nv = 2.5f * pade_tanh(nv * 0.4f);
        r->line[i][r->line_w[i]] = nv;
        r->line_w[i] = (r->line_w[i] + 1u >= FDN_LINE_CAP) ? 0u : (r->line_w[i] + 1u);
    }

    float wl = (v[0] - v[1] + v[2] - v[3] + v[4] + v[5] - v[6] - v[7]) * 0.34f;
    float wr = (v[0] + v[1] - v[2] - v[3] + v[4] - v[5] + v[6] - v[7]) * 0.34f;
    *out_l = wl + er_sum_l * 0.45f + shim_out * 0.25f;
    *out_r = wr + er_sum_r * 0.45f - shim_out * 0.25f;
}

/* ============================================================================
 * 6. Voice Allocation, KS Pool & 47-Cue Triggering
 * ============================================================================ */

static void voice_release_ks(BowAudioDsp *dsp, BowVoice *v) {
    if (v->ks_a >= 0 && (uint32_t)v->ks_a < DSP_KS_POOL) {
        dsp->ks_pool[v->ks_a].active = 0u;
        dsp->ks_pool[v->ks_a].owner = 0u;
    }
    if (v->ks_b >= 0 && (uint32_t)v->ks_b < DSP_KS_POOL) {
        dsp->ks_pool[v->ks_b].active = 0u;
        dsp->ks_pool[v->ks_b].owner = 0u;
    }
    v->ks_a = -1;
    v->ks_b = -1;
}

static int32_t ks_alloc(BowAudioDsp *dsp, uint32_t owner_id) {
    for (uint32_t i = 0; i < DSP_KS_POOL; ++i) {
        if (dsp->ks_pool[i].owner == 0u) {
            dsp->ks_pool[i].owner = owner_id;
            return (int32_t)i;
        }
    }
    /* Steal oldest-looking slot 0..N round-robin via voice_seq */
    uint32_t idx = (dsp->voice_seq + owner_id) % DSP_KS_POOL;
    uint32_t prev = dsp->ks_pool[idx].owner;
    if (prev > 0u && prev <= BOW_AUDIO_MAX_VOICES) {
        BowVoice *pv = &dsp->voices[prev - 1u];
        if (pv->ks_a == (int32_t)idx) pv->ks_a = -1;
        if (pv->ks_b == (int32_t)idx) pv->ks_b = -1;
    }
    dsp->ks_pool[idx].owner = owner_id;
    return (int32_t)idx;
}

static BowVoice *voice_alloc(BowAudioDsp *dsp, uint32_t prio, uint32_t cue_id,
                             uint32_t voice_key, uint32_t *out_idx) {
    /* Retrigger matching non-zero voice_key cleanly */
    if (voice_key != 0u) {
        for (uint32_t i = 0; i < BOW_AUDIO_MAX_VOICES; ++i) {
            BowVoice *v = &dsp->voices[i];
            if (v->active && v->cue_id == cue_id && v->voice_key == voice_key) {
                dsp->steal_tail_l += v->last_l;
                dsp->steal_tail_r += v->last_r;
                voice_release_ks(dsp, v);
                *out_idx = i;
                return v;
            }
        }
    }
    /* Free slot first */
    for (uint32_t i = 0; i < BOW_AUDIO_MAX_VOICES; ++i) {
        if (!dsp->voices[i].active) {
            *out_idx = i;
            return &dsp->voices[i];
        }
    }
    /* Steal lowest-priority, then quietest/oldest voice */
    int32_t best = -1;
    float best_score = 1e9f;
    for (uint32_t i = 0; i < BOW_AUDIO_MAX_VOICES; ++i) {
        BowVoice *v = &dsp->voices[i];
        if (v->prio > prio) continue;
        float rem = 1.0f - (float)v->age_smp / (float)(v->dur_smp > 0u ? v->dur_smp : 1u);
        float score = (float)v->prio * 100.0f + v->cur_env * 10.0f + rem;
        if (score < best_score) {
            best_score = score;
            best = (int32_t)i;
        }
    }
    if (best < 0) return NULL;
    BowVoice *v = &dsp->voices[best];
    dsp->steal_tail_l += v->last_l;
    dsp->steal_tail_r += v->last_r;
    voice_release_ks(dsp, v);
    dsp->stolen_local += 1u;
    *out_idx = (uint32_t)best;
    return v;
}

static void voice_update_spatial(const BowAudioDsp *dsp, BowVoice *v) {
    if ((v->flags & BOW_AE_FLAG_2D) != 0u) {
        v->gl = 0.70710678f;
        v->gr = 0.70710678f;
        v->air_a = onepole_coeff(19000.0f);
        v->itd_dl = 0u;
        v->itd_dr = 0u;
        v->wet = ((v->flags & BOW_AE_FLAG_DRY) != 0u) ? 0.0f : clampf(0.18f * v->rev_scale, 0.0f, 0.75f);
        return;
    }
    float dx = v->px - dsp->slew_lx;
    float dy = v->py - dsp->slew_ly;
    float dz = v->pz - dsp->slew_lz;
    float d_xz = sqrtf(dx * dx + dz * dz);
    float d = sqrtf(dx * dx + dy * dy + dz * dz);

    float sy = sinf(dsp->slew_yaw);
    float cy = cosf(dsp->slew_yaw);
    /* Right-handed Y-up: fwd = (sin yaw, 0, -cos yaw), right = (cos yaw, 0, sin yaw) */
    float inv_xz = 1.0f / fmaxf(d_xz, 0.5f);
    float pan = clampf((dx * cy + dz * sy) * inv_xz, -1.0f, 1.0f);
    pan *= smoothstepf(0.2f, 1.4f, d);
    float front = clampf((dx * sy - dz * cy) * inv_xz, -1.0f, 1.0f);

    float att = 1.0f / (1.0f + powf(d / fmaxf(v->d_ref, 1.0f), 1.35f));
    float ang = (pan + 1.0f) * (DSP_PI * 0.25f);
    v->gl = cosf(ang) * att;
    v->gr = sinf(ang) * att;

    float fc = fmaxf(900.0f, 18000.0f * expf(-d / 65.0f));
    if (front < 0.0f) {
        fc *= lerpf(1.0f, 0.55f, -front); /* gentle rear darkening (-3 dB > 4 kHz) */
    }
    v->air_a = onepole_coeff(fc);

    /* ±0.42 ms (20 smp) ITD for nearby sources (d < 18 m) */
    if (d < 18.0f) {
        float fade = 1.0f - d / 18.0f;
        uint32_t smp = (uint32_t)(fabsf(pan) * 20.0f * fade);
        if (smp > 20u) smp = 20u;
        if (pan >= 0.0f) { v->itd_dl = smp; v->itd_dr = 0u; }
        else             { v->itd_dl = 0u;  v->itd_dr = smp; }
    } else {
        v->itd_dl = 0u;
        v->itd_dr = 0u;
    }

    if ((v->flags & BOW_AE_FLAG_DRY) != 0u) {
        v->wet = 0.0f;
    } else {
        float w = clampf(0.12f + 0.58f * (1.0f - expf(-d / 38.0f)), 0.12f, 0.72f);
        v->wet = clampf(w * v->rev_scale, 0.0f, 0.85f);
    }
}

static void dsp_trigger_shatter_cloud(BowAudioDsp *dsp, const BowAudioEvent *ev, float n_kills) {
    /* Shot-noise-normalized horde shatter:
     * G(N) = min(G_1 * (1 + 0.35 * log2(N)), 3.2 * G_1), G_1 = 0.16 (-16 dBFS),
     * plus live rate normalization A / sqrt(max(1, rate)). */
    const float g1 = 0.16f;
    float n = clampf(n_kills, 1.0f, 100000.0f);
    dsp->shatter_rate = clampf(dsp->shatter_rate + n, 0.0f, 50000.0f);
    float gn = fminf(g1 * (1.0f + 0.35f * log2f(n)), 3.2f * g1);
    float gain = clampf(ev->gain, 0.0f, 2.0f);

    float dist_att = 1.0f;
    float pan = 0.0f;
    uint32_t flags = (ev->meta >> BOW_AE_FLAGS_SHIFT) & BOW_AE_FLAGS_MASK;
    if ((flags & BOW_AE_FLAG_2D) == 0u) {
        float dx = ev->px - dsp->slew_lx;
        float dy = ev->py - dsp->slew_ly;
        float dz = ev->pz - dsp->slew_lz;
        float d = sqrtf(dx * dx + dy * dy + dz * dz);
        dist_att = 1.0f / (1.0f + powf(d / 28.0f, 1.15f));
        float sy = sinf(dsp->slew_yaw), cy = cosf(dsp->slew_yaw);
        pan = clampf((dx * cy + dz * sy) / fmaxf(sqrtf(dx * dx + dz * dz), 1.0f), -0.85f, 0.85f);
    }

    float lam = fminf(220.0f, 18.0f * sqrtf(n));
    if (lam > dsp->shatter_lambda) dsp->shatter_lambda = lam;
    float roar = gn * gain * dist_att;
    if (roar > dsp->shatter_roar_gain) dsp->shatter_roar_gain = roar;
    dsp->shatter_roar_env = fmaxf(dsp->shatter_roar_env, clampf(0.45f + 0.12f * log2f(n), 0.45f, 1.0f));
    dsp->shatter_pan = lerpf(dsp->shatter_pan, pan, 0.5f);
}

static void dsp_trigger_event(BowAudioDsp *dsp, const BowAudioEvent *ev) {
    if (!ev || ev->cue_id == SFX_NONE || ev->cue_id >= SFX_COUNT) return;
    if (!isfinite(ev->gain) || ev->gain <= 0.0001f) return;

    uint32_t bus   = (ev->meta >> BOW_AE_BUS_SHIFT)   & BOW_AE_BUS_MASK;
    uint32_t prio  = (ev->meta >> BOW_AE_PRIO_SHIFT)  & BOW_AE_PRIO_MASK;
    uint32_t flags = (ev->meta >> BOW_AE_FLAGS_SHIFT) & BOW_AE_FLAGS_MASK;
    uint32_t key   = (ev->meta >> BOW_AE_KEY_SHIFT)   & BOW_AE_KEY_MASK;
    if (bus >= AUDIO_BUS_COUNT) bus = AUDIO_BUS_SFX;

    float pitch = (isfinite(ev->pitch) && ev->pitch > 0.1f) ? clampf(ev->pitch, 0.25f, 4.0f) : 1.0f;
    float gain  = clampf(ev->gain, 0.0f, 2.5f);
    float param = isfinite(ev->param) ? ev->param : 0.0f;

    /* Vacuum dip for monumental cues */
    if ((flags & BOW_AE_FLAG_VACUUM_DIP) != 0u
        || ev->cue_id == SFX_SOLAR_COLLAPSE
        || ev->cue_id == SFX_SUPERNOVA
        || ev->cue_id == SFX_ORRERY_HIT
        || ev->cue_id == SFX_SUNSTRING_SNAP
        || ev->cue_id == SFX_BOSS_PHASE) {
        float dip_s = (ev->cue_id == SFX_SUNSTRING_SNAP) ? 0.055f : 0.048f;
        if (dip_s > dsp->vac_timer) dsp->vac_timer = dip_s;
    }

    if (ev->cue_id == SFX_SHRINE_PURIFY || ev->cue_id == SFX_SUNSTRING_SNAP) {
        dsp->shimmer_boost = 0.16f;
    }

    /* Horde shatter: feed granular cloud when N > 4, and normalize discrete crunch by 1/sqrt(rate) */
    if (ev->cue_id == SFX_HORDE_SHATTER) {
        float n = fmaxf(1.0f, param);
        dsp_trigger_shatter_cloud(dsp, ev, n);
        if (n > 4.0f && dsp->shatter_rate > 12.0f) {
            /* Still allow one punchy transient voice scaled by 1/sqrt(rate) */
            gain *= 1.35f / sqrtf(fmaxf(1.0f, dsp->shatter_rate * 0.08f));
        } else {
            gain *= 1.0f / sqrtf(fmaxf(1.0f, dsp->shatter_rate * 0.25f));
        }
    }

    uint32_t vidx = 0u;
    BowVoice *v = voice_alloc(dsp, prio, ev->cue_id, key, &vidx);
    if (!v) return;

    memset(v, 0, sizeof(*v));
    v->active = 1u;
    v->cue_id = ev->cue_id;
    v->bus = bus;
    v->prio = prio;
    v->flags = flags;
    v->voice_key = key;
    v->start_seq = ++dsp->voice_seq;
    v->px = safe_f32(ev->px);
    v->py = safe_f32(ev->py);
    v->pz = safe_f32(ev->pz);
    v->gain = gain;
    v->pitch = pitch;
    v->param = param;
    v->d_ref = 16.0f;
    v->rev_scale = 1.0f;
    v->ks_a = -1;
    v->ks_b = -1;
    v->cur_env = gain;
    rng_seed(&v->rng, dsp->voice_seq * 2654435761u ^ (ev->cue_id * 97u + 13u));

    uint32_t mood = bow_audio_mood_idx(dsp->cur_frame.state_bits);
    bool is_dark = (mood == MOOD_STORM || mood == MOOD_ECLIPSE);
    float dur_s = 0.4f;

    switch (ev->cue_id) {
    case SFX_BOW_LOOSE: {
        float dr = clampf(param > 0.0f ? param : 0.85f, 0.1f, 1.0f);
        float f0 = lerpf(92.0f, 168.0f, dr) * pitch;
        v->base_hz = f0;
        v->param = dr;
        v->ks_a = ks_alloc(dsp, vidx + 1u);
        v->ks_b = ks_alloc(dsp, vidx + 1u);
        if (v->ks_a >= 0) ks_pluck(&dsp->ks_pool[v->ks_a], &v->rng, f0, 0.42f, 0.992f, 0.65f, 0.55f);
        if (v->ks_b >= 0) ks_pluck(&dsp->ks_pool[v->ks_b], &v->rng, f0 * 1.011f, 0.36f, 0.990f, 0.55f, 0.42f);
        svf_set(&v->f1, 1800.0f, 2.2f);
        v->rev_scale = 0.75f;
        dur_s = 0.55f;
        break;
    }
    case SFX_PERFECT_GLINT:
        v->base_hz = 1174.66f * pitch; /* D6 */
        v->rev_scale = 1.35f;
        dur_s = 0.75f;
        break;
    case SFX_BOW_CANCEL:
        svf_set(&v->f1, 320.0f, 2.5f);
        v->rev_scale = 0.35f;
        dur_s = 0.18f;
        break;
    case SFX_ARROW_SWAP: {
        uint32_t ak = (uint32_t)clampf(param, 0.0f, 5.0f);
        v->base_hz = k_pent_maj_hz[ak] * 1.5f * pitch;
        svf_set(&v->f1, 1900.0f, 4.5f);
        v->rev_scale = 0.3f;
        dur_s = 0.14f;
        break;
    }
    case SFX_DASH:
        svf_set(&v->f1, 600.0f, 1.8f);
        v->rev_scale = 0.7f;
        dur_s = 0.32f;
        break;
    case SFX_BLINK:
        svf_set(&v->f1, 1800.0f, 3.0f);
        v->rev_scale = 1.1f;
        dur_s = 0.36f;
        break;
    case SFX_JUMP_PAD:
        svf_set(&v->f1, 500.0f, 2.0f);
        v->d_ref = 18.0f;
        v->rev_scale = 1.2f;
        dur_s = 0.72f;
        break;
    case SFX_MANTLE:
        svf_set(&v->f1, 920.0f, 1.6f);
        v->rev_scale = 0.4f;
        dur_s = 0.22f;
        break;
    case SFX_FOOTSTEP:
        v->d_ref = 8.0f;
        v->rev_scale = 0.35f;
        v->base_hz = (0.92f + 0.16f * rng_u01(&v->rng)) * pitch;
        svf_set(&v->f1, 1100.0f, 1.8f);
        dur_s = 0.20f;
        break;
    case SFX_ARROW_STARLIGHT:
        v->base_hz = 1174.66f * pitch;
        svf_set(&v->f1, 3200.0f, 2.4f);
        v->d_ref = 18.0f;
        v->rev_scale = 0.9f;
        dur_s = 0.34f;
        break;
    case SFX_ARROW_SOLAR:
        v->d_ref = 32.0f;
        v->rev_scale = 1.35f;
        svf_set(&v->f1, 1400.0f, 0.9f);
        svf_set(&v->f2, 3400.0f, 1.2f);
        dur_s = 1.35f;
        break;
    case SFX_ARROW_VORTEX:
        v->d_ref = 30.0f;
        v->rev_scale = 1.4f;
        svf_set(&v->f1, 260.0f, 2.6f);
        dur_s = 1.55f;
        break;
    case SFX_ARROW_GALE:
        v->d_ref = 22.0f;
        v->rev_scale = 1.15f;
        svf_set(&v->f1, 900.0f, 3.2f);
        svf_set(&v->f2, 1760.0f, 4.0f);
        dur_s = 0.68f;
        break;
    case SFX_ARROW_STORM:
        v->d_ref = 38.0f;
        v->rev_scale = 1.5f;
        svf_set(&v->f1, 480.0f, 0.85f);
        svf_set(&v->f2, 2600.0f, 1.1f);
        dur_s = 1.75f;
        break;
    case SFX_ARROW_RIME:
        v->d_ref = 24.0f;
        v->rev_scale = 1.3f;
        v->base_hz = 1180.0f * pitch;
        svf_set(&v->f1, 4800.0f, 1.4f);
        dur_s = 0.88f;
        break;
    case SFX_SUPERNOVA:
        v->d_ref = 48.0f;
        v->rev_scale = 1.55f;
        svf_set(&v->f1, 2200.0f, 1.0f);
        dur_s = 1.90f;
        break;
    case SFX_SOLAR_COLLAPSE:
        v->d_ref = 56.0f;
        v->rev_scale = 1.65f;
        svf_set(&v->f1, 1800.0f, 0.85f);
        svf_set(&v->f2, 3600.0f, 1.1f);
        dur_s = 2.45f;
        break;
    case SFX_COMBO_GEN:
        v->d_ref = 28.0f;
        v->rev_scale = 1.3f;
        svf_set(&v->f1, 1600.0f, 1.4f);
        dur_s = 0.95f;
        break;
    case SFX_WATER_SHOCK:
        v->d_ref = 24.0f;
        v->rev_scale = 1.0f;
        svf_set(&v->f1, 2100.0f, 2.0f);
        dur_s = 0.72f;
        break;
    case SFX_HIT_WOOD:
        v->d_ref = 14.0f;
        svf_set(&v->f1, 900.0f, 1.5f);
        dur_s = 0.18f;
        break;
    case SFX_HIT_STONE:
        v->d_ref = 14.0f;
        svf_set(&v->f1, 2600.0f, 1.8f);
        dur_s = 0.19f;
        break;
    case SFX_HIT_DIRT:
        v->d_ref = 12.0f;
        svf_set(&v->f1, 680.0f, 1.0f);
        dur_s = 0.20f;
        break;
    case SFX_HIT_WATER:
        v->d_ref = 15.0f;
        svf_set(&v->f1, 1250.0f, 1.5f);
        dur_s = 0.36f;
        break;
    case SFX_KILL_CHIME:
    case SFX_CRIT_PING: {
        uint32_t step = 0u;
        if (param >= 1.0f) {
            step = (uint32_t)(param - 1.0f);
        } else {
            step = dsp->auto_combo_step;
            if (dsp->auto_combo_step < 10u) dsp->auto_combo_step++;
            dsp->auto_combo_timer = 2.6f;
        }
        if (step > 10u) step = 10u;
        v->base_hz = (is_dark ? k_pent_min_hz[step] : k_pent_maj_hz[step]) * pitch;
        v->rev_scale = 1.2f;
        dur_s = (ev->cue_id == SFX_CRIT_PING) ? 0.58f : 0.46f;
        break;
    }
    case SFX_HORDE_SHATTER:
        v->d_ref = 24.0f;
        v->rev_scale = 1.0f;
        v->base_hz = (680.0f + 420.0f * rng_u01(&v->rng)) * pitch;
        svf_set(&v->f1, 1450.0f, 1.4f);
        dur_s = 0.34f;
        break;
    case SFX_ORB_PICKUP:
        v->base_hz = 880.0f * pitch;
        v->rev_scale = 1.0f;
        dur_s = 0.30f;
        break;
    case SFX_PLAYER_HIT:
        svf_set(&v->f1, 520.0f, 1.2f);
        v->rev_scale = 0.6f;
        dur_s = 0.42f;
        break;
    case SFX_IMMUNE:
        v->rev_scale = 0.5f;
        dur_s = 0.22f;
        break;
    case SFX_WOLF:
        v->d_ref = 20.0f;
        v->rev_scale = 1.15f;
        svf_set(&v->f1, 520.0f, 4.5f);
        svf_set(&v->f2, 1350.0f, 5.0f);
        dur_s = (param > 0.5f) ? 1.15f : 0.48f;
        break;
    case SFX_WENDIGO:
        v->d_ref = 28.0f;
        v->rev_scale = 1.45f;
        svf_set(&v->f1, 1650.0f, 9.5f);
        svf_set(&v->f2, 620.0f, 3.2f);
        dur_s = 1.25f;
        break;
    case SFX_WYVERN:
        v->d_ref = 32.0f;
        v->rev_scale = 1.35f;
        svf_set(&v->f1, 2100.0f, 3.0f);
        dur_s = 0.85f;
        break;
    case SFX_BEETLE_POP: {
        float st = clampf(param, 0.0f, 12.0f) * 0.8f;
        v->base_hz = powf(2.0f, st / 12.0f) * pitch;
        v->d_ref = 18.0f;
        svf_set(&v->f1, 3600.0f, 1.8f);
        dur_s = 0.34f;
        break;
    }
    case SFX_BEHEMOTH_ROAR:
        v->d_ref = 46.0f;
        v->rev_scale = 1.6f;
        svf_set(&v->f1, 280.0f, 2.8f);
        svf_set(&v->f2, 760.0f, 3.5f);
        dur_s = 2.15f;
        break;
    case SFX_BEHEMOTH_STEP:
        v->d_ref = 36.0f;
        v->rev_scale = 1.25f;
        svf_set(&v->f1, 420.0f, 1.1f);
        dur_s = 0.85f;
        break;
    case SFX_TELEGRAPH:
        v->d_ref = 26.0f;
        v->rev_scale = 0.85f;
        dur_s = 0.44f;
        break;
    case SFX_DAWN_HORN:
        v->d_ref = 48.0f;
        v->rev_scale = 1.65f;
        v->base_hz = 146.83f * pitch; /* D3 -> A3 noble brass fifth */
        svf_set(&v->f1, 520.0f, 1.6f);
        dur_s = 2.55f;
        break;
    case SFX_UI_HOVER:
        v->rev_scale = 0.0f;
        dur_s = 0.06f;
        break;
    case SFX_UI_CLICK:
        v->rev_scale = 0.0f;
        dur_s = 0.11f;
        break;
    case SFX_LANTERN:
        v->d_ref = 18.0f;
        v->rev_scale = 1.25f;
        svf_set(&v->f1, 780.0f, 1.4f);
        dur_s = 0.85f;
        break;
    case SFX_SHRINE_NODE: {
        uint32_t idx = (uint32_t)clampf(param, 0.0f, 5.0f);
        v->base_hz = k_pent_maj_hz[idx] * 0.5f * pitch;
        v->d_ref = 26.0f;
        v->rev_scale = 1.45f;
        dur_s = 1.15f;
        break;
    }
    case SFX_SHRINE_PURIFY:
        v->d_ref = 55.0f;
        v->rev_scale = 1.7f;
        svf_set(&v->f1, 1400.0f, 1.1f);
        dur_s = 3.10f;
        break;
    case SFX_RELIC:
        v->d_ref = 28.0f;
        v->rev_scale = 1.5f;
        dur_s = 1.65f;
        break;
    case SFX_ORRERY_HIT:
        v->d_ref = 65.0f;
        v->rev_scale = 1.8f;
        dur_s = 4.20f;
        break;
    case SFX_SUNSTRING_SNAP:
        v->d_ref = 65.0f;
        v->rev_scale = 1.85f;
        v->ks_a = ks_alloc(dsp, vidx + 1u);
        v->ks_b = ks_alloc(dsp, vidx + 1u);
        if (v->ks_a >= 0) ks_pluck(&dsp->ks_pool[v->ks_a], &v->rng, 146.83f * pitch, 0.52f, 0.9965f, 0.82f, 0.75f);
        if (v->ks_b >= 0) ks_pluck(&dsp->ks_pool[v->ks_b], &v->rng, 293.66f * pitch, 0.48f, 0.9960f, 0.78f, 0.55f);
        dur_s = 4.00f;
        break;
    case SFX_WIND_CALL:
        v->rev_scale = 1.4f;
        svf_set(&v->f1, 650.0f, 3.8f);
        dur_s = 1.40f;
        break;
    case SFX_BOSS_PHASE:
        v->d_ref = 65.0f;
        v->rev_scale = 1.75f;
        svf_set(&v->f1, 620.0f, 1.5f);
        dur_s = 2.90f;
        break;
    default:
        dur_s = 0.25f;
        break;
    }

    v->dur_smp = (uint32_t)(dur_s * DSP_SR);
    if (v->dur_smp < 960u) v->dur_smp = 960u;
    voice_update_spatial(dsp, v);
}

/* ============================================================================
 * 7. Per-Sample Voice Synthesis (all 47 cues, >=3 ms attack / >=10 ms release)
 * ============================================================================ */

static inline float voice_synth_sample(BowAudioDsp *dsp, BowVoice *v, float t, float u, bool ctrl) {
    float p = v->pitch;
    float s = 0.0f;

    switch (v->cue_id) {
    case SFX_BOW_LOOSE: {
        float ks = 0.0f;
        if (v->ks_a >= 0) ks += ks_tick(&dsp->ks_pool[v->ks_a]);
        if (v->ks_b >= 0) ks += ks_tick(&dsp->ks_pool[v->ks_b]);
        /* Fallback modal twang if KS stolen */
        float body = osc_sin(&v->ph[0], lerpf(145.0f, 54.0f, fminf(1.0f, t * 14.0f)) * p) * expf(-t * 24.0f);
        float mode = osc_sin(&v->ph[1], v->base_hz * 1.5f) * expf(-t * 14.0f) * 0.22f;
        /* Pitch-swept arrow whoosh */
        if (ctrl) {
            float wf = lerpf(2600.0f, 480.0f, fminf(1.0f, t * 5.2f)) * (0.75f + 0.35f * v->param);
            svf_set(&v->f1, wf, 2.2f);
        }
        float wenv = smoothstepf(0.0f, 0.035f, t) * expf(-t * 11.5f);
        float whoosh = svf_bp(&v->f1, rng_bi(&v->rng)) * wenv * (0.55f + 0.35f * v->param);
        s = ks * 0.72f + body * 0.50f + mode + whoosh;
        break;
    }
    case SFX_PERFECT_GLINT: {
        /* D6 / A6 / E7 + subtle F#7 shimmering harmonic triad */
        float env = expf(-t * 5.2f);
        float mod = osc_sin(&v->ph[4], v->base_hz * 2.0f) * 0.35f * expf(-t * 14.0f);
        float d6 = fast_sin01(v->ph[0] + mod); v->ph[0] = wrap01(v->ph[0] + v->base_hz * DSP_INV_SR);
        float a6 = osc_sin(&v->ph[1], v->base_hz * 1.4983f);
        float e7 = osc_sin(&v->ph[2], v->base_hz * 2.2449f) * expf(-t * 3.0f);
        float fs7 = osc_sin(&v->ph[3], v->base_hz * 2.5198f) * expf(-t * 7.5f);
        float shim = 0.85f + 0.15f * osc_sin(&v->ph[5], 11.0f);
        s = (d6 * 0.42f + a6 * 0.30f + e7 * 0.22f + fs7 * 0.12f) * env * shim;
        break;
    }
    case SFX_BOW_CANCEL: {
        if (ctrl) svf_set(&v->f1, lerpf(380.0f, 130.0f, u), 2.4f);
        float n = svf_bp(&v->f1, rng_bi(&v->rng)) * expf(-t * 16.0f);
        float th = osc_sin(&v->ph[0], lerpf(120.0f, 70.0f, u)) * expf(-t * 28.0f);
        s = n * 0.38f + th * 0.28f;
        break;
    }
    case SFX_ARROW_SWAP: {
        float tick = svf_bp(&v->f1, rng_bi(&v->rng)) * expf(-t * 55.0f);
        float glint = osc_sin(&v->ph[0], v->base_hz) * expf(-t * 32.0f);
        s = tick * 0.55f + glint * 0.22f;
        break;
    }
    case SFX_DASH: {
        if (ctrl) {
            float fc = (u < 0.3f) ? lerpf(320.0f, 2100.0f, u / 0.3f) : lerpf(2100.0f, 420.0f, (u - 0.3f) / 0.7f);
            svf_set(&v->f1, fc * p, 1.8f);
        }
        float env = smoothstepf(0.0f, 0.04f, t) * expf(-t * 8.5f);
        float air = svf_bp(&v->f1, rng_bi(&v->rng)) * 0.75f;
        float sub = osc_sin(&v->ph[0], lerpf(115.0f, 48.0f, u)) * expf(-t * 16.0f) * 0.35f;
        s = air * env + sub;
        break;
    }
    case SFX_BLINK: {
        float chirp_hz = (u < 0.35f) ? lerpf(280.0f, 2800.0f, u / 0.35f) : lerpf(1760.0f, 587.3f, (u - 0.35f) / 0.65f);
        float ch = osc_sin(&v->ph[0], chirp_hz * p) * expf(-t * 10.0f);
        float sp = osc_sin(&v->ph[1], 1174.66f * p) * expf(-t * 12.0f) * 0.35f;
        float sub = osc_sin(&v->ph[2], lerpf(190.0f, 44.0f, fminf(1.0f, t * 8.0f))) * expf(-t * 18.0f);
        s = ch * 0.35f + sp + sub * 0.45f;
        break;
    }
    case SFX_JUMP_PAD: {
        if (ctrl) svf_set(&v->f1, lerpf(260.0f, 2600.0f, u), 2.1f);
        float env = smoothstepf(0.0f, 0.08f, t) * (1.0f - u);
        float wind = svf_bp(&v->f1, rng_bi(&v->rng)) * 0.55f;
        float lift = 1.0f + 0.5f * u;
        float ch = (osc_sin(&v->ph[0], 293.66f * lift) + 0.7f * osc_sin(&v->ph[1], 440.0f * lift)
                  + 0.5f * osc_sin(&v->ph[2], 659.25f * lift)) * 0.16f;
        s = (wind + ch) * env;
        break;
    }
    case SFX_MANTLE: {
        float sc = svf_bp(&v->f1, rng_bi(&v->rng)) * expf(-t * 18.0f);
        float th = osc_sin(&v->ph[0], lerpf(130.0f, 58.0f, u)) * expf(-t * 24.0f);
        s = sc * 0.40f + th * 0.42f;
        break;
    }
    case SFX_FOOTSTEP: {
        uint32_t surf = (uint32_t)clampf(v->param, 0.0f, 4.0f);
        float bp = v->base_hz;
        float n = rng_bi(&v->rng);
        if (surf == AUDIO_SURF_WATER) {
            if (ctrl) svf_set(&v->f1, 1350.0f * bp, 1.4f);
            float b1 = osc_sin(&v->ph[0], lerpf(420.0f, 740.0f, u) * bp) * expf(-t * 22.0f);
            float b2 = osc_sin(&v->ph[1], lerpf(780.0f, 1200.0f, u) * bp) * expf(-fmaxf(0.0f, t - 0.04f) * 28.0f);
            s = svf_bp(&v->f1, n) * expf(-t * 16.0f) * 0.45f + (b1 + b2 * 0.6f) * 0.18f;
        } else if (surf == AUDIO_SURF_STONE) {
            if (ctrl) svf_set(&v->f1, 2200.0f * bp, 2.2f);
            float m = (osc_sin(&v->ph[0], 1150.0f * bp) + 0.5f * osc_sin(&v->ph[1], 2340.0f * bp)) * expf(-t * 48.0f);
            s = m * 0.30f + svf_bp(&v->f1, n) * expf(-t * 36.0f) * 0.35f;
        } else if (surf == AUDIO_SURF_TIMBER) {
            float m = (osc_sin(&v->ph[0], 165.0f * bp) + 0.55f * osc_sin(&v->ph[1], 312.0f * bp)) * expf(-t * 28.0f);
            s = m * 0.42f + svf_bp(&v->f1, n) * expf(-t * 38.0f) * 0.20f;
        } else if (surf == AUDIO_SURF_GRASS) {
            if (ctrl) svf_set(&v->f1, 2800.0f * bp, 1.2f);
            s = svf_bp(&v->f1, n) * expf(-t * 20.0f) * 0.32f
              + osc_sin(&v->ph[0], 85.0f * bp) * expf(-t * 35.0f) * 0.18f;
        } else { /* DIRT */
            if (ctrl) svf_set(&v->f1, 880.0f * bp, 1.1f);
            s = svf_bp(&v->f1, n) * expf(-t * 24.0f) * 0.35f
              + osc_sin(&v->ph[0], lerpf(108.0f, 52.0f, u) * bp) * expf(-t * 28.0f) * 0.32f;
        }
        break;
    }
    case SFX_ARROW_STARLIGHT: {
        /* Crisp radiant FM zip */
        float fc = lerpf(3200.0f, 620.0f, fminf(1.0f, t * 7.5f)) * p;
        float mod = osc_sin(&v->ph[1], fc * 2.5f) * 0.8f * expf(-t * 18.0f);
        float zip = fast_sin01(v->ph[0] + mod) * expf(-t * 12.0f);
        v->ph[0] = wrap01(v->ph[0] + fc * DSP_INV_SR);
        float ring = osc_sin(&v->ph[2], v->base_hz) * expf(-t * 9.5f) * 0.28f;
        float air = svf_bp(&v->f1, rng_bi(&v->rng)) * expf(-t * 15.0f) * 0.32f;
        s = zip * 0.45f + ring + air;
        break;
    }
    case SFX_ARROW_SOLAR: {
        /* Thunderous sub-bass boom (145->36 Hz) + molten roar + Poisson fire crackle */
        float sub_hz = (36.0f + 109.0f * expf(-t * 11.0f)) * p;
        float sub = pade_tanh(osc_sin(&v->ph[0], sub_hz) * 1.9f) * expf(-t * 3.2f);
        if (ctrl) svf_set(&v->f1, 240.0f + 1500.0f * expf(-t * 4.2f), 0.9f);
        float roar = svf_lp(&v->f1, rng_bi(&v->rng)) * expf(-t * 2.9f);
        /* Poisson crackle */
        if (rng_u01(&v->rng) < 0.0028f * expf(-t * 1.4f)) {
            v->aux[0] = 0.6f + 0.6f * rng_u01(&v->rng);
        }
        v->aux[0] *= 0.975f;
        float crack = svf_hp(&v->f2, rng_bi(&v->rng)) * v->aux[0];
        s = sub * 0.72f + roar * 0.58f + crack * 0.42f;
        break;
    }
    case SFX_ARROW_VORTEX: {
        /* Detuned sub-hum + reverse-suck (0..0.72s) -> 18 ms gap -> massive implosion */
        if (t < 0.72f) {
            float rt = t / 0.72f;
            float env = rt * rt;
            if (ctrl) svf_set(&v->f1, lerpf(180.0f, 2600.0f, env) * p, 2.8f);
            float hum = (osc_sin(&v->ph[0], 55.0f * p) + osc_sin(&v->ph[1], 56.8f * p)
                       + 0.6f * osc_sin(&v->ph[2], 82.4f * (1.0f + 0.35f * env) * p)) * 0.25f;
            float suck = svf_bp(&v->f1, rng_bi(&v->rng)) * env * 0.65f;
            s = hum * (0.35f + 0.65f * rt) + suck;
        } else if (t < 0.738f) {
            s = 0.0f; /* 18 ms eerie vacuum gap */
        } else {
            float it = t - 0.738f;
            float sub_hz = (29.0f + 165.0f * expf(-it * 13.0f)) * p;
            float sub = pade_tanh(osc_sin(&v->ph[3], sub_hz) * 2.2f) * expf(-it * 3.8f);
            if (ctrl) svf_set(&v->f1, 220.0f + 1800.0f * expf(-it * 7.0f), 1.0f);
            float burst = svf_lp(&v->f1, rng_bi(&v->rng)) * expf(-it * 4.5f);
            s = sub * 0.78f + burst * 0.55f;
        }
        break;
    }
    case SFX_ARROW_GALE: {
        /* Airy Dsus2 chord-whoosh + 7-arrow flutter */
        float env = smoothstepf(0.0f, 0.06f, t) * expf(-t * 4.8f);
        float flutter = 0.75f + 0.25f * osc_sin(&v->ph[4], 26.0f);
        if (ctrl) {
            float sw = 0.7f + 0.8f * sinf(DSP_PI * u);
            svf_set(&v->f1, 880.0f * sw * p, 3.2f);
            svf_set(&v->f2, 1760.0f * sw * p, 4.2f);
        }
        float n = rng_bi(&v->rng);
        float air = (svf_bp(&v->f1, n) + 0.7f * svf_bp(&v->f2, n)) * 0.58f;
        float ch = (osc_sin(&v->ph[0], 293.66f * p) + 0.8f * osc_sin(&v->ph[1], 329.63f * p)
                  + 0.9f * osc_sin(&v->ph[2], 440.0f * p) + 0.6f * osc_sin(&v->ph[3], 587.33f * p)) * 0.11f;
        s = (air + ch) * env * flutter;
        break;
    }
    case SFX_ARROW_STORM: {
        /* Brutal FM/noise dragon-lightning thunder-crack + rolling thunder */
        float arc_env = expf(-t * 14.0f);
        float mod = osc_sin(&v->ph[1], 4914.0f * p) * (3.2f * arc_env);
        float arc = pade_tanh(fast_sin01(v->ph[0] + mod) * 2.8f) * arc_env;
        v->ph[0] = wrap01(v->ph[0] + 1800.0f * p * DSP_INV_SR);
        float n = rng_bi(&v->rng);
        float snap = pade_tanh(svf_hp(&v->f2, n) * 2.5f) * expf(-t * 19.0f);
        /* 3 staggered rolling thunder peaks */
        float r_env = expf(-t * 2.4f)
                    + 0.65f * expf(-fabsf(t - 0.18f) * 10.0f)
                    + 0.45f * expf(-fabsf(t - 0.46f) * 6.5f);
        if (ctrl) svf_set(&v->f1, 110.0f + 520.0f * expf(-t * 3.2f), 0.85f);
        float thunder = pade_tanh(svf_lp(&v->f1, n) * 2.2f) * r_env * 0.55f;
        float sub = osc_sin(&v->ph[2], 31.0f + 52.0f * expf(-t * 6.0f)) * expf(-t * 2.8f) * 0.58f;
        s = arc * 0.48f + snap * 0.45f + thunder + sub;
        break;
    }
    case SFX_ARROW_RIME: {
        /* 6-partial crystalline shatter + sparkling frost hiss */
        float bank = 0.0f;
        for (int k = 0; k < 6; ++k) {
            float delay = (float)k * 0.014f;
            if (t >= delay) {
                float kt = t - delay;
                float amp = (1.0f / (1.0f + 0.45f * (float)k)) * expf(-kt * (6.5f + 2.2f * (float)k));
                bank += osc_sin(&v->ph[k], v->base_hz * k_rime_ratios[k]) * amp;
            }
        }
        float hiss = svf_hp(&v->f1, rng_bi(&v->rng)) * expf(-t * 8.5f) * 0.35f;
        s = bank * 0.30f + hiss;
        break;
    }
    case SFX_SUPERNOVA: {
        float sub = pade_tanh(osc_sin(&v->ph[0], 28.0f + 135.0f * expf(-t * 9.0f)) * 2.3f) * expf(-t * 2.2f);
        if (ctrl) svf_set(&v->f1, 260.0f + 2600.0f * expf(-t * 3.0f), 1.0f);
        float blast = svf_lp(&v->f1, rng_bi(&v->rng)) * expf(-t * 2.4f);
        float ch = (osc_sin(&v->ph[1], 146.83f) + 0.8f * osc_sin(&v->ph[2], 220.0f)
                  + 0.6f * osc_sin(&v->ph[3], 329.63f) + 0.5f * osc_sin(&v->ph[4], 587.33f))
                 * expf(-t * 2.0f) * 0.18f;
        s = sub * 0.72f + blast * 0.55f + ch;
        break;
    }
    case SFX_SOLAR_COLLAPSE: {
        if (t < 0.18f) {
            float ct = t / 0.18f;
            float crush = osc_sin(&v->ph[0], lerpf(240.0f, 38.0f, ct)) * ct;
            if (ctrl) svf_set(&v->f1, lerpf(300.0f, 3200.0f, ct), 2.5f);
            s = crush * 0.55f + svf_bp(&v->f1, rng_bi(&v->rng)) * ct * 0.55f;
        } else {
            float bt = t - 0.18f;
            float sub = pade_tanh(osc_sin(&v->ph[1], 24.0f + 120.0f * expf(-bt * 7.5f)) * 2.8f) * expf(-bt * 1.7f);
            float br = (osc_saw(&v->ph[2], 36.71f) + 0.7f * osc_saw(&v->ph[3], 55.0f)) * 0.25f * expf(-bt * 1.9f);
            if (ctrl) svf_set(&v->f1, 190.0f + 2200.0f * expf(-bt * 2.4f), 0.9f);
            float roar = svf_lp(&v->f1, rng_bi(&v->rng) + br) * expf(-bt * 1.8f);
            if (rng_u01(&v->rng) < 0.0035f * expf(-bt * 1.0f)) v->aux[0] = 1.0f;
            v->aux[0] *= 0.972f;
            float cr = svf_hp(&v->f2, rng_bi(&v->rng)) * v->aux[0] * 0.35f;
            s = sub * 0.78f + roar * 0.62f + cr;
        }
        break;
    }
    case SFX_COMBO_GEN: {
        float sub = osc_sin(&v->ph[0], 40.0f + 95.0f * expf(-t * 10.0f)) * expf(-t * 4.0f);
        float flare = (osc_sin(&v->ph[1], 587.33f * p) + 0.7f * osc_sin(&v->ph[2], 880.0f * p)
                     + 0.5f * osc_sin(&v->ph[3], 1318.5f * p)) * expf(-t * 4.5f) * 0.20f;
        float n = svf_bp(&v->f1, rng_bi(&v->rng)) * expf(-t * 6.0f) * 0.40f;
        s = sub * 0.52f + flare + n;
        break;
    }
    case SFX_WATER_SHOCK: {
        float buzz = fabsf(osc_sin(&v->ph[0], 120.0f * p)) * 2.0f - 1.0f;
        float zap = svf_bp(&v->f1, rng_bi(&v->rng) * buzz) * expf(-t * 4.5f);
        float bub = osc_sin(&v->ph[1], 380.0f + 620.0f * wrap01(t * 9.0f)) * expf(-t * 5.0f) * 0.22f;
        s = pade_tanh(zap * 1.8f) * 0.55f + bub;
        break;
    }
    case SFX_HIT_WOOD:
        s = (osc_sin(&v->ph[0], 195.0f * p) * 0.5f + osc_sin(&v->ph[1], 390.0f * p) * 0.3f
           + osc_sin(&v->ph[2], 740.0f * p) * 0.15f) * expf(-t * 28.0f)
          + svf_bp(&v->f1, rng_bi(&v->rng)) * expf(-t * 45.0f) * 0.35f;
        break;
    case SFX_HIT_STONE:
        s = (osc_sin(&v->ph[0], 980.0f * p) * 0.4f + osc_sin(&v->ph[1], 1890.0f * p) * 0.3f
           + osc_sin(&v->ph[2], 3420.0f * p) * 0.2f) * expf(-t * 36.0f)
          + svf_bp(&v->f1, rng_bi(&v->rng)) * expf(-t * 40.0f) * 0.42f;
        break;
    case SFX_HIT_DIRT:
        s = osc_sin(&v->ph[0], lerpf(120.0f, 48.0f, u) * p) * expf(-t * 22.0f) * 0.50f
          + svf_lp(&v->f1, rng_bi(&v->rng)) * expf(-t * 20.0f) * 0.45f;
        break;
    case SFX_HIT_WATER: {
        float sp = svf_bp(&v->f1, rng_bi(&v->rng)) * expf(-t * 11.0f) * 0.55f;
        float b1 = osc_sin(&v->ph[0], lerpf(340.0f, 580.0f, u)) * expf(-t * 14.0f);
        float b2 = osc_sin(&v->ph[1], lerpf(620.0f, 980.0f, u)) * expf(-fmaxf(0.0f, t - 0.05f) * 16.0f);
        s = sp + (b1 + b2 * 0.7f) * 0.22f;
        break;
    }
    case SFX_KILL_CHIME:
    case SFX_CRIT_PING: {
        float f = v->base_hz;
        float mod = osc_sin(&v->ph[1], f * 2.0f) * (0.45f * expf(-t * 18.0f));
        float bell = fast_sin01(v->ph[0] + mod) * expf(-t * 6.8f);
        v->ph[0] = wrap01(v->ph[0] + f * DSP_INV_SR);
        float ov = osc_sin(&v->ph[2], f * 3.0f) * expf(-t * 14.0f) * 0.16f;
        s = bell * 0.48f + ov;
        if (v->cue_id == SFX_CRIT_PING) {
            float dink = osc_sin(&v->ph[3], 4800.0f * p) * expf(-t * 26.0f) * 0.28f;
            float oct = osc_sin(&v->ph[4], f * 2.0f) * expf(-t * 9.0f) * 0.22f;
            s += dink + oct;
        }
        break;
    }
    case SFX_HORDE_SHATTER: {
        float cr = svf_bp(&v->f1, rng_bi(&v->rng)) * expf(-t * 15.0f);
        float sh = (osc_sin(&v->ph[0], v->base_hz) + 0.6f * osc_sin(&v->ph[1], v->base_hz * 1.73f))
                 * expf(-t * 22.0f) * 0.25f;
        float th = osc_sin(&v->ph[2], lerpf(110.0f, 42.0f, u)) * expf(-t * 16.0f) * 0.35f;
        s = cr * 0.45f + sh + th;
        break;
    }
    case SFX_ORB_PICKUP: {
        float f = (t < 0.08f) ? v->base_hz : v->base_hz * 1.3348f; /* A5 -> D6 */
        float env = (t < 0.08f) ? expf(-t * 14.0f) : expf(-(t - 0.08f) * 12.0f);
        s = (osc_sin(&v->ph[0], f) + 0.25f * osc_sin(&v->ph[1], f * 2.0f)) * env * 0.35f;
        break;
    }
    case SFX_PLAYER_HIT: {
        float sub = pade_tanh(osc_sin(&v->ph[0], 34.0f + 90.0f * expf(-t * 14.0f)) * 2.2f) * expf(-t * 7.5f);
        float grit = svf_lp(&v->f1, rng_bi(&v->rng)) * expf(-t * 14.0f);
        s = sub * 0.68f + grit * 0.42f;
        break;
    }
    case SFX_IMMUNE:
        s = (osc_sin(&v->ph[0], 410.0f * p) + 0.7f * osc_sin(&v->ph[1], 587.0f * p)
           + 0.4f * osc_sin(&v->ph[2], 930.0f * p)) * expf(-t * 20.0f) * 0.26f;
        break;
    case SFX_WOLF: {
        bool howl = (v->param > 0.5f);
        float f0 = howl
            ? (310.0f + 130.0f * sinf(DSP_PI * fminf(1.0f, u * 1.25f)))
            : (145.0f + 50.0f * sinf(DSP_PI * u));
        float src = osc_saw(&v->ph[0], f0 * p) + 0.35f * rng_bi(&v->rng);
        float am = howl ? (0.9f + 0.1f * osc_sin(&v->ph[1], 5.5f))
                        : (0.55f + 0.45f * osc_sin(&v->ph[1], 28.0f));
        if (ctrl) {
            svf_set(&v->f1, (howl ? 620.0f : 480.0f) * p, 4.5f);
            svf_set(&v->f2, (howl ? 1150.0f : 1420.0f) * p, 5.0f);
        }
        float env = smoothstepf(0.0f, 0.08f, t) * (1.0f - u);
        s = (svf_bp(&v->f1, src) * 0.75f + svf_bp(&v->f2, src) * 0.55f) * am * env * 0.65f;
        break;
    }
    case SFX_WENDIGO: {
        /* Eerie hollow odd-harmonic horn-shriek */
        float vib = 1.0f + 0.035f * osc_sin(&v->ph[2], 6.2f);
        float f0 = (220.0f + 170.0f * sinf(DSP_PI * u)) * vib * p;
        float bore = osc_sq(&v->ph[0], f0) * 0.5f + osc_sin(&v->ph[1], f0 * 3.0f) * 0.25f;
        float breath = rng_bi(&v->rng) * 0.45f;
        float env = smoothstepf(0.0f, 0.12f, t) * (1.0f - u * u);
        s = (svf_bp(&v->f2, bore) * 0.65f + svf_bp(&v->f1, bore + breath) * 0.70f) * env * 0.62f;
        break;
    }
    case SFX_WYVERN: {
        float f0 = lerpf(1950.0f, 980.0f, fminf(1.0f, u * 1.3f)) * p;
        float mod = osc_sin(&v->ph[1], f0 * 1.41f) * 1.35f;
        float cry = fast_sin01(v->ph[0] + mod);
        v->ph[0] = wrap01(v->ph[0] + f0 * DSP_INV_SR);
        float fl = 0.7f + 0.3f * osc_sin(&v->ph[2], 38.0f);
        float env = smoothstepf(0.0f, 0.05f, t) * expf(-t * 3.8f);
        s = (svf_bp(&v->f1, cry + 0.3f * rng_bi(&v->rng)) * fl) * env * 0.58f;
        break;
    }
    case SFX_BEETLE_POP: {
        if (t < 0.12f) {
            float ht = t / 0.12f;
            if (ctrl) svf_set(&v->f1, lerpf(2500.0f, 6200.0f, ht), 1.8f);
            s = svf_hp(&v->f1, rng_bi(&v->rng)) * ht * 0.38f;
        } else {
            float pt = t - 0.12f;
            float pop = osc_sin(&v->ph[0], (75.0f + 220.0f * expf(-pt * 28.0f)) * v->base_hz) * expf(-pt * 18.0f);
            float cr = rng_bi(&v->rng) * expf(-pt * 42.0f) * 0.45f;
            s = pop * 0.62f + cr;
        }
        break;
    }
    case SFX_BEHEMOTH_ROAR: {
        /* Earth-shaking 48 Hz sub-bass roar + cavernous formants */
        float f0 = lerpf(62.0f, 38.0f, u) * p;
        float raw = osc_saw(&v->ph[0], f0) + osc_saw(&v->ph[1], f0 * 1.023f) + 0.55f * rng_bi(&v->rng);
        float am = 0.65f + 0.35f * osc_sin(&v->ph[2], 19.0f);
        float sub = osc_sin(&v->ph[3], f0 * 0.5f) * 0.65f + osc_sin(&v->ph[4], f0) * 0.5f;
        float env = smoothstepf(0.0f, 0.16f, t) * (1.0f - smoothstepf(0.55f, 1.0f, u));
        float form = svf_bp(&v->f1, raw) * 0.85f + svf_bp(&v->f2, raw) * 0.55f;
        s = pade_tanh((form * am + sub) * 1.6f) * env * 0.78f;
        break;
    }
    case SFX_BEHEMOTH_STEP: {
        float sub = pade_tanh(osc_sin(&v->ph[0], (28.0f + 42.0f * expf(-t * 9.5f)) * p) * 2.2f) * expf(-t * 4.2f);
        float cr = svf_lp(&v->f1, rng_bi(&v->rng)) * expf(-t * 9.0f) * 0.52f;
        s = sub * 0.78f + cr;
        break;
    }
    case SFX_TELEGRAPH: {
        float env = smoothstepf(0.0f, 0.18f, t) * expf(-fmaxf(0.0f, t - 0.18f) * 10.0f);
        float a = osc_sin(&v->ph[0], lerpf(440.0f, 466.16f, u) * p);
        float b = osc_sin(&v->ph[1], lerpf(587.33f, 830.61f, u) * p) * 0.6f;
        s = (a + b) * env * 0.36f;
        break;
    }
    case SFX_DAWN_HORN: {
        /* Noble burnished-bronze brass war-horn: D3 -> soaring A3 + D4 */
        float f0 = v->base_hz * ((t < 0.38f) ? 1.0f : lerpf(1.0f, 1.4983f, smoothstepf(0.38f, 0.52f, t)));
        float vib = 1.0f + 0.006f * osc_sin(&v->ph[3], 5.2f) * smoothstepf(0.25f, 0.8f, t);
        f0 *= vib;
        float saw = osc_saw(&v->ph[0], f0 * 0.996f)
                  + osc_saw(&v->ph[1], f0 * 1.004f)
                  + 0.55f * osc_saw(&v->ph[2], f0 * 2.0f);
        float env = smoothstepf(0.0f, 0.18f, t) * (1.0f - smoothstepf(0.68f, 1.0f, u));
        if (ctrl) {
            float fc = 380.0f + 1950.0f * env * (0.7f + 0.3f * smoothstepf(0.35f, 0.65f, t));
            svf_set(&v->f1, fc, 1.55f);
        }
        float breath = rng_bi(&v->rng) * expf(-t * 14.0f) * 0.14f;
        s = pade_tanh(svf_lp(&v->f1, saw * 0.42f + breath) * 1.55f) * env * 0.66f;
        break;
    }
    case SFX_UI_HOVER:
        s = osc_sin(&v->ph[0], 2400.0f * p) * expf(-t * 75.0f) * 0.18f;
        break;
    case SFX_UI_CLICK:
        s = (osc_sin(&v->ph[0], 1400.0f * p) * 0.5f + osc_sin(&v->ph[1], 2800.0f * p) * 0.3f
           + osc_sin(&v->ph[2], 220.0f * p) * 0.4f) * expf(-t * 48.0f) * 0.28f;
        break;
    case SFX_LANTERN: {
        float wh = svf_bp(&v->f1, rng_bi(&v->rng)) * expf(-t * 7.0f) * 0.35f;
        float ch = (osc_sin(&v->ph[0], 587.33f * p) + 0.6f * osc_sin(&v->ph[1], 880.0f * p)) * expf(-t * 4.2f) * 0.28f;
        s = wh + ch;
        break;
    }
    case SFX_SHRINE_NODE: {
        float f = v->base_hz;
        s = (osc_sin(&v->ph[0], f) + 0.45f * osc_sin(&v->ph[1], f * 2.0f)
           + 0.20f * osc_sin(&v->ph[2], f * 3.0f)) * expf(-t * 3.2f) * 0.38f;
        break;
    }
    case SFX_SHRINE_PURIFY: {
        float env = smoothstepf(0.0f, 0.12f, t) * expf(-t * 1.15f);
        float sub = osc_sin(&v->ph[0], 36.71f + 60.0f * expf(-t * 8.0f)) * expf(-t * 2.0f) * 0.52f;
        float ch = (osc_sin(&v->ph[1], 146.83f) + osc_sin(&v->ph[2], 220.0f)
                  + 0.8f * osc_sin(&v->ph[3], 369.99f) + 0.7f * osc_sin(&v->ph[4], 659.25f)
                  + 0.5f * osc_sin(&v->ph[5], 1174.66f)) * 0.15f * env;
        float snap = svf_bp(&v->f1, rng_bi(&v->rng)) * expf(-t * 12.0f) * 0.45f;
        s = sub + ch + snap;
        break;
    }
    case SFX_RELIC: {
        static const float arp[4] = { 587.33f, 739.99f, 880.0f, 1318.51f };
        for (int k = 0; k < 4; ++k) {
            float dt = t - (float)k * 0.11f;
            if (dt >= 0.0f) {
                s += osc_sin(&v->ph[k], arp[k] * p) * expf(-dt * 3.2f) * 0.24f;
            }
        }
        break;
    }
    case SFX_ORRERY_HIT: {
        /* Monumental FM bronze gong: D2/A2/E3/F#4 + inharmonic bloom + 42 Hz sub */
        float mod = osc_sin(&v->ph[5], 73.42f * 1.414f) * (1.2f * expf(-t * 1.8f));
        float d2 = fast_sin01(v->ph[0] + mod) * expf(-t * 0.85f);
        v->ph[0] = wrap01(v->ph[0] + 73.42f * p * DSP_INV_SR);
        float a2 = osc_sin(&v->ph[1], 110.0f * p) * expf(-t * 0.95f) * 0.65f;
        float e3 = osc_sin(&v->ph[2], 164.81f * p) * expf(-t * 1.15f) * 0.45f;
        float fs4 = osc_sin(&v->ph[3], 369.99f * p) * expf(-t * 1.35f) * 0.30f;
        float sub = osc_sin(&v->ph[4], 42.0f) * expf(-t * 2.2f) * 0.65f;
        s = pade_tanh((d2 * 0.55f + a2 + e3 + fs4 + sub) * 1.15f) * 0.72f;
        break;
    }
    case SFX_SUNSTRING_SNAP: {
        /* Solo acoustic KS snap -> radiant Dawn Dmaj9 bloom */
        float ks = 0.0f;
        if (v->ks_a >= 0) ks += ks_tick(&dsp->ks_pool[v->ks_a]);
        if (v->ks_b >= 0) ks += ks_tick(&dsp->ks_pool[v->ks_b]);
        float bloom = smoothstepf(0.28f, 1.15f, t) * expf(-fmaxf(0.0f, t - 1.0f) * 0.75f);
        float ch = (osc_sin(&v->ph[0], 73.42f) + 0.85f * osc_sin(&v->ph[1], 146.83f)
                  + 0.75f * osc_sin(&v->ph[2], 220.0f) + 0.7f * osc_sin(&v->ph[3], 369.99f)
                  + 0.6f * osc_sin(&v->ph[4], 554.37f) + 0.55f * osc_sin(&v->ph[5], 659.25f)) * 0.16f;
        s = ks * 0.68f + ch * bloom;
        break;
    }
    case SFX_WIND_CALL: {
        float env = sinf(DSP_PI * u);
        if (ctrl) svf_set(&v->f1, 420.0f + 980.0f * env, 3.6f);
        float air = svf_bp(&v->f1, rng_bi(&v->rng)) * 0.55f;
        float wh = (osc_sin(&v->ph[0], 587.33f) + 0.6f * osc_sin(&v->ph[1], 880.0f)) * 0.12f;
        s = (air + wh) * env;
        break;
    }
    case SFX_BOSS_PHASE: {
        /* 42 Hz abyssal bell + dark brass braam */
        float bell = (osc_sin(&v->ph[0], 42.0f) * 0.75f + osc_sin(&v->ph[1], 84.0f) * 0.45f
                    + osc_sin(&v->ph[2], 118.8f) * 0.30f) * expf(-t * 1.15f);
        float env = smoothstepf(0.0f, 0.22f, t) * (1.0f - smoothstepf(0.6f, 1.0f, u));
        float saw = osc_saw(&v->ph[3], 36.71f) + osc_saw(&v->ph[4], 73.42f * 1.008f) + 0.7f * osc_saw(&v->ph[5], 110.0f);
        if (ctrl) svf_set(&v->f1, 240.0f + 1350.0f * env, 1.6f);
        float braam = pade_tanh(svf_lp(&v->f1, saw * 0.45f) * 2.2f) * env * 0.55f;
        s = bell * 0.58f + braam;
        break;
    }
    default:
        break;
    }

    /* Mandatory >= 3 ms (144 smp) attack and >= 10 ms (480 smp) release */
    float gate = 1.0f;
    if (v->age_smp < 144u) {
        gate = (float)v->age_smp * (1.0f / 144.0f);
    }
    uint32_t rem = v->dur_smp - v->age_smp;
    if (rem < 480u) {
        gate *= (float)rem * (1.0f / 480.0f);
    }
    return safe_f32(s * gate * v->gain);
}

/* ============================================================================
 * 8. Reactive Generative D-Modal Music Engine
 * ============================================================================ */

static void music_step16(BowAudioDsp *dsp, uint32_t step16) {
    MusicState *m = &dsp->music;
    uint32_t s = step16 & 15u;
    if (s == 0u) {
        m->bar_idx = (m->bar_idx + 1u) & 3u;
    }
    uint32_t bar = m->bar_idx;
    float I = m->intensity;
    float dawn = m->dawn_blend;
    float active_i = I * (1.0f - dawn);

    /* Layer 2: Stochastic KS harp/koto/bell walk (8th notes, plus 16ths at high I) */
    if ((s & 1u) == 0u || (active_i > 0.65f && rng_u01(&dsp->rng) < 0.30f)) {
        float density = lerpf(0.28f, 0.68f, fmaxf(I, dawn * 0.75f));
        if (s == 0u || rng_u01(&dsp->rng) < density) {
            uint32_t hi = m->harp_next;
            m->harp_next = (hi + 1u) % DSP_HARP_VOICES;
            int32_t delta = (rng_u01(&dsp->rng) < 0.62f) ? 1 : -1;
            if (rng_u01(&dsp->rng) < 0.25f) delta *= 2;
            int32_t ni = ((int32_t)m->harp_note_idx + delta);
            if (ni < 0) ni = 1;
            if (ni > 5) ni = 4;
            m->harp_note_idx = (uint32_t)ni;

            float hz = m->pad_hz[ni] * ((rng_u01(&dsp->rng) < 0.55f) ? 2.0f : 1.0f);
            hz = clampf(hz, 196.0f, 1568.0f);
            float amp = 0.22f + 0.16f * rng_u01(&dsp->rng);
            ks_pluck(&m->harp[hi], &dsp->rng, hz, 0.46f, 0.9945f, 0.58f, amp);
            m->harp_pan[hi] = rng_bi(&dsp->rng) * 0.65f;
            m->harp_bell_hz[hi] = hz * 2.0f;
            m->harp_bell_env[hi] = amp * (0.28f + 0.35f * dawn);
        }
    }

    /* Layer 3: Pulsing low cellos / spiccato ostinato */
    if (active_i > 0.12f) {
        bool trig = (active_i > 0.52f) ? true : ((s & 1u) == 0u);
        if (trig) {
            float root = lerpf(k_bass_lydian[bar], k_bass_epic[bar], m->epic_blend) * 2.0f;
            static const float pat[16] = {
                1.0f, 1.0f, 1.5f, 1.0f, 1.0f, 1.5f, 1.2f, 1.5f,
                1.0f, 1.0f, 1.5f, 1.0f, 2.0f, 1.5f, 1.333f, 1.5f
            };
            m->cello_hz = root * pat[s];
            m->cello_env = ((s & 3u) == 0u) ? 1.0f : 0.72f;
        }
    }

    /* Layer 4: Driving Taiko / War-Drums + Sub-Bass */
    if (active_i > 0.22f) {
        bool hit_taiko = false;
        float vel = 0.0f;
        if (s == 0u) { hit_taiko = true; vel = 1.0f; }
        else if (s == 8u && active_i > 0.28f) { hit_taiko = true; vel = 0.88f; }
        else if ((s == 6u || s == 14u) && active_i > 0.42f) { hit_taiko = true; vel = 0.78f; }
        else if ((s == 3u || s == 10u || s == 12u) && active_i > 0.62f) { hit_taiko = true; vel = 0.82f; }
        else if ((s == 15u || s == 11u || s == 7u) && active_i > 0.82f) { hit_taiko = true; vel = 0.74f; }
        else if (bar == 3u && s >= 12u && active_i > 0.78f) { hit_taiko = true; vel = 0.92f; }

        if (hit_taiko) {
            m->taiko_env = fmaxf(m->taiko_env, vel);
            m->taiko_pitch_env = vel;
            m->taiko_slap_env = vel * 0.85f;
            m->taiko_pan = ((s & 2u) == 0u) ? -0.18f : 0.18f;
            m->sub_env = fmaxf(m->sub_env, vel);
        }

        /* Shime-daiko / bronze rim on driving offbeats */
        if (active_i > 0.45f) {
            bool hit_shime = (s == 4u || s == 12u)
                || (active_i > 0.68f && (s == 2u || s == 10u || s == 14u))
                || (active_i > 0.88f && (s & 1u) == 1u);
            if (hit_shime) {
                float sv = (s == 4u || s == 12u) ? 0.9f : 0.52f;
                m->shime_env = sv;
                m->shime_pitch_env = sv;
                m->shime_noise_env = sv * 0.7f;
            }
        }
    }

    /* Layer 5: Brass braam accent on bar downbeats & bar-3 push */
    if (s == 0u || (s == 12u && active_i > 0.78f)) {
        m->brass_env = (s == 0u) ? 1.0f : 0.78f;
    }
    if (bar == 3u && s == 0u && active_i > 0.68f) {
        m->riser_env = 0.01f;
    }
}

static void music_update_ctrl(BowAudioDsp *dsp, uint32_t mood, uint32_t mode, uint32_t boss_phase, float dt) {
    MusicState *m = &dsp->music;
    float raw_i = clampf(fmaxf(dsp->cur_frame.combat_intensity, dsp->cur_frame.trailer_intensity), 0.0f, 1.0f);
    if (boss_phase >= 1u && boss_phase <= 4u) raw_i = fmaxf(raw_i, 0.72f);
    float tau_i = (raw_i > m->intensity) ? 0.22f : 1.15f;
    m->intensity += slew_coeff(tau_i, dt) * (raw_i - m->intensity);

    float want_dawn = (mood == MOOD_DAWN || mode == MODE_VICTORY || boss_phase >= BOSS_DAWN) ? 1.0f : 0.0f;
    m->dawn_blend += slew_coeff(0.85f, dt) * (want_dawn - m->dawn_blend);

    float want_epic = (mood == MOOD_STORM || mood == MOOD_ECLIPSE || m->intensity > 0.42f) ? 1.0f : 0.0f;
    m->epic_blend += slew_coeff(1.2f, dt) * (want_epic - m->epic_blend);

    float active_i = m->intensity * (1.0f - m->dawn_blend);
    m->bpm = lerpf(76.0f, 122.0f, smoothstepf(0.20f, 0.95f, active_i));

    uint32_t bar = m->bar_idx;
    float c_slew = slew_coeff(0.18f, dt);
    for (int i = 0; i < 6; ++i) {
        float h_le = lerpf(k_chords_lydian[bar][i], k_chords_epic[bar][i], m->epic_blend);
        float target = lerpf(h_le, k_chords_dawn[bar][i], m->dawn_blend);
        m->pad_hz[i] += c_slew * (target - m->pad_hz[i]);
    }

    float sub_t = lerpf(lerpf(k_bass_lydian[bar], k_bass_epic[bar], m->epic_blend),
                        k_bass_dawn[bar], m->dawn_blend);
    m->sub_hz += c_slew * (sub_t - m->sub_hz);
    m->brass_hz += c_slew * (sub_t * 2.0f - m->brass_hz);

    uint32_t lead_idx = (uint32_t)(m->beat_pos * 0.5) & 7u;
    float lead_t = lerpf(k_lead_epic[lead_idx], k_lead_dawn[lead_idx], m->dawn_blend);
    m->choir_hz += slew_coeff(0.12f, dt) * (lead_t - m->choir_hz);

    /* Pad LPF opens smoothly with intensity and blooms wide in Radiant Dawn */
    m->pad_lfo_ph = wrap01(m->pad_lfo_ph + 0.14f * dt);
    float breath = 1.0f + 0.18f * fast_sin01(m->pad_lfo_ph);
    float pad_fc = lerpf(lerpf(1250.0f, 780.0f, m->epic_blend), 3400.0f, fmaxf(active_i, m->dawn_blend)) * breath;
    svf_set(&m->pad_lp_l, pad_fc, 0.78f);
    svf_set(&m->pad_lp_r, pad_fc * 1.06f, 0.78f);

    svf_set(&m->cello_lp, lerpf(480.0f, 2600.0f, active_i) * (0.65f + 0.65f * m->cello_env), 1.35f);
    svf_set(&m->taiko_slap_bp, 1150.0f, 1.5f);

    float br_fc = lerpf(460.0f, 3600.0f, smoothstepf(0.45f, 1.0f, active_i)) * (0.55f + 0.55f * m->brass_env);
    svf_set(&m->brass_lp_l, br_fc, 1.5f);
    svf_set(&m->brass_lp_r, br_fc * 1.04f, 1.5f);

    /* Choir "ah" formants (650 Hz & 1100 Hz, SYNTHESIS.md §8) */
    svf_set(&m->choir_f1_l, 650.0f, 4.2f);
    svf_set(&m->choir_f2_l, 1120.0f, 4.8f);
    svf_set(&m->choir_f1_r, 670.0f, 4.2f);
    svf_set(&m->choir_f2_r, 1090.0f, 4.8f);

    if (m->riser_env > 0.0f) {
        if (m->bar_idx == 3u && active_i > 0.65f) {
            m->riser_env = fminf(1.0f, m->riser_env + dt * 0.55f);
        } else {
            m->riser_env *= expf(-dt * 6.0f);
            if (m->riser_env < 0.002f) m->riser_env = 0.0f;
        }
        svf_set(&m->riser_bp, lerpf(600.0f, 6200.0f, m->riser_env), 2.2f);
    }
}

static inline void music_tick(BowAudioDsp *dsp, float *out_l, float *out_r, float *rev_l, float *rev_r) {
    MusicState *m = &dsp->music;
    m->beat_pos += (double)(m->bpm * (1.0f / 60.0f) * DSP_INV_SR);
    uint32_t step16 = (uint32_t)(m->beat_pos * 4.0);
    if (step16 != m->last_step16) {
        m->last_step16 = step16;
        music_step16(dsp, step16);
    }

    float I = m->intensity;
    float dawn = m->dawn_blend;
    float ai = I * (1.0f - dawn);

    /* Layer 1: 6-voice detuned PolyBLEP warm pad */
    float pl = 0.0f, pr = 0.0f;
    static const float det[6] = { 0.9955f, 1.0042f, 0.9968f, 1.0055f, 0.9948f, 1.0062f };
    for (int i = 0; i < 6; ++i) {
        float hz = m->pad_hz[i];
        float a = osc_saw(&m->pad_ph_a[i], hz * det[i]);
        float b = osc_saw(&m->pad_ph_b[i], hz / det[i]);
        if ((i & 1) == 0) { pl += a * 0.7f + b * 0.3f; pr += b * 0.7f + a * 0.3f; }
        else              { pl += b * 0.65f + a * 0.35f; pr += a * 0.65f + b * 0.35f; }
    }
    float pad_g = 0.048f * (1.0f + 0.35f * dawn + 0.25f * ai);
    pl = svf_lp(&m->pad_lp_l, pl) * pad_g;
    pr = svf_lp(&m->pad_lp_r, pr) * pad_g;

    /* Layer 2: 4-voice KS harp/koto + bell */
    float hl = 0.0f, hr = 0.0f;
    for (uint32_t i = 0; i < DSP_HARP_VOICES; ++i) {
        float hs = ks_tick(&m->harp[i]);
        if (m->harp_bell_env[i] > 0.0005f) {
            hs += osc_sin(&m->harp_bell_ph[i], m->harp_bell_hz[i]) * m->harp_bell_env[i];
            m->harp_bell_env[i] *= 0.99978f;
        }
        float pan = m->harp_pan[i];
        hl += hs * (0.5f - 0.45f * pan);
        hr += hs * (0.5f + 0.45f * pan);
    }
    float harp_g = 0.42f * (1.0f - 0.25f * ai + 0.35f * dawn);
    hl *= harp_g; hr *= harp_g;

    /* Layer 3: Pulsing low cellos / ostinato */
    float cl = 0.0f, cr = 0.0f;
    float cello_w = smoothstepf(0.14f, 0.55f, ai);
    if (cello_w > 0.001f && m->cello_env > 0.001f) {
        float cs = osc_saw(&m->cello_ph_a, m->cello_hz * 0.996f)
                 + osc_saw(&m->cello_ph_b, m->cello_hz * 1.004f);
        cs = pade_tanh(svf_lp(&m->cello_lp, cs * 0.5f) * (1.2f + 0.8f * ai)) * m->cello_env;
        m->cello_env *= (ai > 0.55f) ? 0.99955f : 0.99972f;
        float cg = 0.20f * cello_w;
        cl = cs * cg * 0.85f;
        cr = cs * cg * 1.05f;
    }

    /* Layer 4: Taiko / Shime-daiko / Sub-bass */
    float dl = 0.0f, dr = 0.0f;
    float drum_w = smoothstepf(0.22f, 0.78f, ai);
    if (drum_w > 0.001f) {
        if (m->taiko_env > 0.0005f) {
            float tf = 44.0f + 54.0f * m->taiko_pitch_env;
            float body = osc_sin(&m->taiko_ph, tf) + 0.32f * osc_sin(&m->taiko_ph2, tf * 1.58f);
            float slap = svf_bp(&m->taiko_slap_bp, rng_bi(&dsp->rng)) * m->taiko_slap_env * 0.45f;
            float tk = pade_tanh((body * m->taiko_env + slap) * (1.35f + 0.7f * ai)) * 0.38f * drum_w;
            dl += tk * (0.5f - 0.5f * m->taiko_pan) * 1.5f;
            dr += tk * (0.5f + 0.5f * m->taiko_pan) * 1.5f;
            m->taiko_env *= 0.99978f;
            m->taiko_pitch_env *= 0.99905f;
            m->taiko_slap_env *= 0.9972f;
        }
        if (m->shime_env > 0.0005f) {
            float sf = 142.0f + 105.0f * m->shime_pitch_env;
            float sh = (osc_sin(&m->shime_ph, sf) * m->shime_env
                      + rng_bi(&dsp->rng) * m->shime_noise_env * 0.35f) * 0.16f * drum_w;
            dl += sh * 0.75f;
            dr += sh * 1.15f;
            m->shime_env *= 0.99935f;
            m->shime_pitch_env *= 0.9985f;
            m->shime_noise_env *= 0.9965f;
        }
        float sub_w = smoothstepf(0.35f, 0.85f, ai);
        float sub = pade_tanh(osc_sin(&m->sub_ph, m->sub_hz) * 1.45f) * (0.45f + 0.55f * m->sub_env) * 0.24f * sub_w;
        m->sub_env *= 0.99985f;
        dl += sub; dr += sub;
    }

    /* Layer 5: Distorted-brass supersaw + soaring choir-formant climax / Dawn choir */
    float bl = 0.0f, br = 0.0f;
    float brass_w = smoothstepf(0.52f, 0.96f, ai);
    if (brass_w > 0.001f) {
        static const float bdet[5] = { 0.989f, 0.995f, 1.0f, 1.005f, 1.011f };
        float sl = 0.0f, sr = 0.0f;
        for (int i = 0; i < 5; ++i) {
            float mult = (i == 2) ? 1.5f : ((i >= 3) ? 2.0f : 1.0f);
            float v = osc_saw(&m->brass_ph[i], m->brass_hz * mult * bdet[i]);
            if (i < 2) sl += v;
            else if (i > 2) sr += v;
            else { sl += v * 0.65f; sr += v * 0.65f; }
        }
        float drive = 1.6f + 1.8f * smoothstepf(0.75f, 1.0f, ai);
        float bg = 0.22f * brass_w * (0.45f + 0.55f * m->brass_env);
        bl += pade_tanh(svf_lp(&m->brass_lp_l, sl * 0.35f) * drive) * bg;
        br += pade_tanh(svf_lp(&m->brass_lp_r, sr * 0.35f) * drive) * bg;
        m->brass_env *= 0.99996f;
    }

    float choir_w = fmaxf(smoothstepf(0.60f, 0.98f, ai), dawn * 0.92f);
    if (choir_w > 0.001f) {
        float vib = 1.0f + 0.0055f * osc_sin(&m->choir_vib_ph, 5.4f);
        float chz = m->choir_hz * vib;
        float c_l = osc_saw(&m->choir_ph[0], chz * 0.994f) + osc_saw(&m->choir_ph[1], chz * 1.003f);
        float c_r = osc_saw(&m->choir_ph[2], chz * 0.997f) + osc_saw(&m->choir_ph[3], chz * 1.006f);
        float fl = svf_bp(&m->choir_f1_l, c_l) * 0.65f + svf_bp(&m->choir_f2_l, c_l) * 0.50f;
        float fr = svf_bp(&m->choir_f1_r, c_r) * 0.65f + svf_bp(&m->choir_f2_r, c_r) * 0.50f;
        float cg = 0.20f * choir_w;
        bl += fl * cg;
        br += fr * cg;
    }

    if (m->riser_env > 0.001f) {
        float rs = svf_bp(&m->riser_bp, rng_bi(&dsp->rng)) * m->riser_env * 0.14f;
        bl += rs; br += rs;
    }

    *out_l = pl + hl + cl + dl + bl;
    *out_r = pr + hr + cr + dr + br;
    *rev_l = (pl * 0.45f + hl * 0.58f + cl * 0.25f + dl * 0.22f + bl * 0.52f);
    *rev_r = (pr * 0.45f + hr * 0.58f + cr * 0.25f + dr * 0.22f + br * 0.52f);
}

/* ============================================================================
 * 9. Sub-Block Render Core (64 samples)
 * ============================================================================ */

static void dsp_drain_transport(BowAudioDsp *dsp) {
    /* Wait-free triple-buffer pull for BowAudioFrame */
    uint32_t sh = atomic_load_explicit(&dsp->tb_shared, memory_order_acquire);
    if ((sh & 4u) != 0u) {
        uint32_t prev = atomic_exchange_explicit(&dsp->tb_shared, dsp->tb_read_idx, memory_order_acq_rel);
        dsp->tb_read_idx = prev & 3u;
        dsp->cur_frame = dsp->tb_buf[dsp->tb_read_idx];
    }

    /* Lock-free SPSC event ring drain */
    uint32_t head = atomic_load_explicit(&dsp->ring_head, memory_order_relaxed);
    uint32_t tail = atomic_load_explicit(&dsp->ring_tail, memory_order_acquire);
    uint32_t mask = BOW_AUDIO_RING_CAP - 1u;
    while (head != tail) {
        BowAudioEvent ev = dsp->ring[head & mask];
        head++;
        dsp_trigger_event(dsp, &ev);
    }
    atomic_store_explicit(&dsp->ring_head, head, memory_order_release);
}

static void dsp_render_subblock(BowAudioDsp *dsp, float *out_l, float *out_r, uint32_t n) {
    const float dt = (float)n * DSP_INV_SR;
    const BowAudioFrame *fr = &dsp->cur_frame;
    uint32_t sb = fr->state_bits;
    uint32_t mood = bow_audio_mood_idx(sb);
    uint32_t orr_tier = bow_audio_orrery_tier(sb);
    uint32_t shrines = bow_audio_shrines_lit(sb);
    if (shrines > 4u) shrines = 4u;
    uint32_t in_water = bow_audio_in_water(sb);
    uint32_t mode = bow_audio_mode(sb);
    uint32_t boss_phase = bow_audio_boss_phase(sb);
    bool perf_draw = (sb & BOW_AF_FLAG_PERFECT_DRAW) != 0u;
    bool flag_mute = (sb & BOW_AF_FLAG_MUTE) != 0u
                  || atomic_load_explicit(&dsp->muted, memory_order_relaxed) != 0u;

    /* Slew continuous parameters (8..30 ms) */
    float a_fast = slew_coeff(0.012f, dt);
    float a_med  = slew_coeff(0.030f, dt);
    dsp->slew_lx += a_fast * (safe_f32(fr->listener_x) - dsp->slew_lx);
    dsp->slew_ly += a_fast * (safe_f32(fr->listener_y) - dsp->slew_ly);
    dsp->slew_lz += a_fast * (safe_f32(fr->listener_z) - dsp->slew_lz);
    float dyaw = safe_f32(fr->listener_yaw) - dsp->slew_yaw;
    while (dyaw > DSP_PI) dyaw -= DSP_TAU;
    while (dyaw < -DSP_PI) dyaw += DSP_TAU;
    dsp->slew_yaw += a_fast * dyaw;

    float target_draw = clampf(safe_f32(fr->draw), 0.0f, 1.0f);
    dsp->prev_draw = dsp->slew_draw;
    dsp->slew_draw += a_fast * (target_draw - dsp->slew_draw);
    float inst_vel = fabsf(dsp->slew_draw - dsp->prev_draw) / fmaxf(dt, 1e-5f);
    dsp->draw_vel += slew_coeff(0.025f, dt) * (inst_vel - dsp->draw_vel);

    dsp->slew_speed += a_med * (clampf(safe_f32(fr->speed), 0.0f, 100.0f) - dsp->slew_speed);
    dsp->slew_alt   += a_med * (clampf(safe_f32(fr->altitude), 0.0f, 120.0f) - dsp->slew_alt);
    dsp->slew_wind  += a_med * (clampf(safe_f32(fr->wind_gust), 0.0f, 3.0f) - dsp->slew_wind);
    dsp->slew_focus += slew_coeff(0.06f, dt) * (clampf(safe_f32(fr->focus_time), 0.0f, 1.0f) - dsp->slew_focus);
    dsp->slew_orr_dist += a_med * (clampf(safe_f32(fr->orrery_dist), 1.0f, 300.0f) - dsp->slew_orr_dist);

    for (uint32_t b = 0; b < BOW_MIX_COUNT; ++b) {
        float tg = atomic_load_explicit(&dsp->mix_gain[b], memory_order_relaxed);
        dsp->slew_mix[b] += a_fast * (clampf(safe_f32(tg), 0.0f, 2.0f) - dsp->slew_mix[b]);
    }
    dsp->slew_mute += a_fast * ((flag_mute ? 0.0f : 1.0f) - dsp->slew_mute);

    if (dsp->auto_combo_timer > 0.0f) {
        dsp->auto_combo_timer -= dt;
        if (dsp->auto_combo_timer <= 0.0f) {
            dsp->auto_combo_timer = 0.0f;
            dsp->auto_combo_step = 0u;
        }
    }

    /* Update bow creak resonators */
    svf_set(&dsp->creak_f1, lerpf(190.0f, 410.0f, dsp->slew_draw), 6.5f);
    svf_set(&dsp->creak_f2, lerpf(680.0f, 1450.0f, dsp->slew_draw), 8.5f);

    /* Update world ambience filters */
    dsp->wind_lfo1 = wrap01(dsp->wind_lfo1 + 0.09f * dt);
    dsp->wind_lfo2 = wrap01(dsp->wind_lfo2 + 0.13f * dt);
    float wind_amt = clampf(0.22f + 0.35f * dsp->slew_wind + 0.008f * dsp->slew_alt
                          + 0.015f * dsp->slew_speed + (mood == MOOD_STORM ? 0.35f : 0.0f), 0.15f, 1.35f);
    svf_set(&dsp->wind_bp_l, 240.0f + 280.0f * (0.5f + 0.5f * fast_sin01(dsp->wind_lfo1)) * wind_amt, 1.6f);
    svf_set(&dsp->wind_bp_r, 270.0f + 310.0f * (0.5f + 0.5f * fast_sin01(dsp->wind_lfo2)) * wind_amt, 1.6f);
    svf_set(&dsp->wind_hi_l, 820.0f + 760.0f * (0.5f + 0.5f * fast_sin01(dsp->wind_lfo2 + 0.3f)), 3.2f);
    svf_set(&dsp->wind_hi_r, 900.0f + 820.0f * (0.5f + 0.5f * fast_sin01(dsp->wind_lfo1 + 0.6f)), 3.2f);

    /* Mirror Tarn pond proximity & pan */
    float pdx = POND_X - dsp->slew_lx, pdz = POND_Z - dsp->slew_lz;
    float pdist = sqrtf(pdx * pdx + pdz * pdz);
    float pond_g = clampf(1.0f / (1.0f + powf(fmaxf(0.0f, pdist - 10.0f) / 14.0f, 1.5f)), 0.0f, 1.0f);
    if (in_water) pond_g = 1.0f;
    dsp->pond_lfo1 = wrap01(dsp->pond_lfo1 + 0.28f * dt);
    dsp->pond_lfo2 = wrap01(dsp->pond_lfo2 + 0.41f * dt);
    svf_set(&dsp->pond_bp, 420.0f + 580.0f * (0.5f + 0.5f * fast_sin01(dsp->pond_lfo1)), 1.4f);

    /* Sparse shrine harmonic chimes */
    dsp->chime_timer -= dt;
    if (dsp->chime_timer <= 0.0f) {
        dsp->chime_timer = lerpf(2.4f, 0.9f, (float)shrines * 0.25f) * (0.6f + 0.8f * rng_u01(&dsp->rng));
        uint32_t ci = rng_u32(&dsp->rng) % DSP_CHIME_VOICES;
        uint32_t ni = 5u + (rng_u32(&dsp->rng) % 5u); /* D6..B6 */
        dsp->chimes[ci].freq = (mood == MOOD_ECLIPSE ? k_pent_min_hz[ni] : k_pent_maj_hz[ni]);
        dsp->chimes[ci].env = 0.032f + 0.018f * rng_u01(&dsp->rng);
        dsp->chimes[ci].decay = 0.999965f;
        dsp->chimes[ci].pan = rng_bi(&dsp->rng) * 0.85f;
    }

    /* Helion Orrery drone: D -> C -> Bb -> A -> G (resolves to D in Dawn) */
    float orr_target = (mood == MOOD_DAWN) ? 36.708f : k_orrery_root_hz[shrines];
    dsp->orr_hz += slew_coeff(0.65f, dt) * (orr_target - dsp->orr_hz);
    float orr_att = clampf(0.28f + 0.72f / (1.0f + powf(dsp->slew_orr_dist / 58.0f, 1.15f)), 0.22f, 1.0f);
    float orr_gain = orr_att * (0.11f + 0.035f * (float)(orr_tier & 3u));
    svf_set(&dsp->orr_lp, 190.0f + 160.0f * (float)(orr_tier & 3u), 1.4f);

    /* O(1) Horde Tide bed */
    float horde_g = (fr->horde_alive > 0u)
        ? clampf(log10f(1.0f + (float)fr->horde_alive) * 0.20f, 0.0f, 1.0f) * 0.14f
        : 0.0f;
    svf_set(&dsp->horde_bp, 180.0f + 220.0f * horde_g * 4.0f, 0.9f);

    /* Decay horde-shatter granular cloud state */
    dsp->shatter_rate *= expf(-dt * 2.5f);
    dsp->shatter_lambda *= expf(-dt * 3.8f);
    dsp->shatter_roar_env *= expf(-dt * 3.0f);
    if (dsp->shatter_roar_env < 0.001f) {
        dsp->shatter_roar_env = 0.0f;
        dsp->shatter_roar_gain = 0.0f;
    }
    svf_set(&dsp->shatter_roar_lp, 160.0f + 920.0f * dsp->shatter_roar_env, 0.85f);

    /* Focus-Time world LPF (18 kHz -> 650 Hz) */
    float focus_fc = 18000.0f * powf(650.0f / 18000.0f, dsp->slew_focus);
    svf_set(&dsp->focus_lp_l, focus_fc, 0.72f);
    svf_set(&dsp->focus_lp_r, focus_fc, 0.72f);

    /* Vacuum dip timer */
    if (dsp->vac_timer > 0.0f) {
        dsp->vac_timer -= dt;
        dsp->vac_gain += slew_coeff(0.004f, dt) * (0.125f - dsp->vac_gain); /* -18 dB */
    } else {
        dsp->vac_gain += slew_coeff(0.11f, dt) * (1.0f - dsp->vac_gain);
    }

    /* Update music & FDN reverb */
    dsp->shimmer_boost *= expf(-dt * 0.35f);
    music_update_ctrl(dsp, mood, mode, boss_phase, dt);
    fdn_update_params(&dsp->fdn, mood, dsp->music.intensity, dsp->shimmer_boost);

    /* Update 3D spatialization for active voices */
    uint32_t active_cnt = 0u;
    for (uint32_t i = 0; i < BOW_AUDIO_MAX_VOICES; ++i) {
        if (dsp->voices[i].active) {
            voice_update_spatial(dsp, &dsp->voices[i]);
            active_cnt++;
        }
    }

    float pause_sfx = (mode == MODE_PAUSED) ? 0.0f : 1.0f;
    float hb_hz = lerpf(68.0f, 108.0f, dsp->music.intensity) / 60.0f;
    float sub_pk_l[BOW_MIX_COUNT] = { 0 };
    float sub_pk_r[BOW_MIX_COUNT] = { 0 };
    const float warm_a = onepole_coeff(10500.0f);
    const float lim_att = 1.0f - expf(-1.0f / 18.0f); /* reaches target well inside 72 smp */
    const float lim_rel = 1.0f - expf(-1.0f / (0.085f * DSP_SR));

    for (uint32_t k = 0; k < n; ++k) {
        bool ctrl = (k == 0u);
        float sfx_wl = 0.0f, sfx_wr = 0.0f; /* world SFX (goes through Focus LPF) */
        float sfx_dl = 0.0f, sfx_dr = 0.0f; /* focus-bypass SFX (bow, UI, chimes) */
        float rev_in_l = 0.0f, rev_in_r = 0.0f;

        /* 1. 64-voice synth */
        if (pause_sfx > 0.0f) {
            for (uint32_t i = 0; i < BOW_AUDIO_MAX_VOICES; ++i) {
                BowVoice *v = &dsp->voices[i];
                if (!v->active) continue;
                float t = (float)v->age_smp * DSP_INV_SR;
                float u = (float)v->age_smp / (float)v->dur_smp;
                float s = voice_synth_sample(dsp, v, t, u, ctrl);
                v->age_smp++;
                if (v->age_smp >= v->dur_smp) {
                    voice_release_ks(dsp, v);
                    v->active = 0u;
                }
                /* Air absorption LPF */
                v->air_z += v->air_a * (s - v->air_z);
                float fs = v->air_z;

                /* ITD micro-delay */
                v->itd_buf[v->itd_w] = fs;
                float sl = v->itd_buf[(v->itd_w - v->itd_dl) & (DSP_ITD_CAP - 1u)] * v->gl;
                float sr = v->itd_buf[(v->itd_w - v->itd_dr) & (DSP_ITD_CAP - 1u)] * v->gr;
                v->itd_w = (v->itd_w + 1u) & (DSP_ITD_CAP - 1u);

                v->last_l = sl;
                v->last_r = sr;
                if (ctrl) v->cur_env = fabsf(sl) + fabsf(sr);

                if ((v->flags & BOW_AE_FLAG_BYPASS_FOCUS) != 0u) {
                    sfx_dl += sl; sfx_dr += sr;
                } else {
                    sfx_wl += sl; sfx_wr += sr;
                }
                rev_in_l += sl * v->wet;
                rev_in_r += sr * v->wet;
            }
        }

        /* Click-free voice-steal decay tail */
        sfx_dl += dsp->steal_tail_l;
        sfx_dr += dsp->steal_tail_r;
        dsp->steal_tail_l *= 0.9938f;
        dsp->steal_tail_r *= 0.9938f;

        /* 2. Continuous bow foley (stick-slip creak + taut full-draw hum) */
        if (dsp->slew_draw > 0.02f && pause_sfx > 0.0f) {
            float vel = clampf(dsp->draw_vel, 0.0f, 3.0f);
            if (vel > 0.04f) {
                float rate = 18.0f + 52.0f * vel * (0.6f + 0.4f * dsp->slew_draw);
                dsp->creak_ph += rate * DSP_INV_SR;
                if (dsp->creak_ph >= 1.0f) {
                    dsp->creak_ph -= 1.0f;
                    dsp->creak_env = (0.45f + 0.55f * rng_u01(&dsp->rng)) * clampf(vel * 0.7f, 0.0f, 1.0f);
                }
            }
            dsp->creak_env *= 0.991f;
            float exc = rng_bi(&dsp->rng) * dsp->creak_env;
            float crk = (svf_bp(&dsp->creak_f1, exc) * 0.65f + svf_bp(&dsp->creak_f2, exc) * 0.45f) * 0.16f;
            sfx_dl += crk; sfx_dr += crk;

            if (dsp->slew_draw > 0.88f) {
                float tg = (dsp->slew_draw - 0.88f) / 0.12f;
                float hum = (osc_sin(&dsp->taut_ph1, 293.66f) * 0.5f
                           + osc_sin(&dsp->taut_ph2, 440.0f) * 0.35f
                           + (perf_draw ? osc_sin(&dsp->taut_ph3, 587.33f) * 0.45f : 0.0f)) * tg * 0.028f;
                sfx_dl += hum; sfx_dr += hum;
                rev_in_l += hum * 0.35f; rev_in_r += hum * 0.35f;
            }
        }

        /* 3. Shot-noise-normalized Poisson granular horde-shatter cloud */
        if (dsp->shatter_roar_env > 0.001f && pause_sfx > 0.0f) {
            dsp->shatter_accum += dsp->shatter_lambda * DSP_INV_SR;
            if (dsp->shatter_accum >= 1.0f) {
                dsp->shatter_accum -= 1.0f;
                for (uint32_t g = 0; g < DSP_SHATTER_GRAINS; ++g) {
                    if (!dsp->grains[g].active) {
                        dsp->grains[g].active = 1u;
                        dsp->grains[g].age = 0.0f;
                        dsp->grains[g].dur = 0.022f + 0.048f * rng_u01(&dsp->rng);
                        dsp->grains[g].freq = 520.0f + 2400.0f * rng_u01(&dsp->rng);
                        dsp->grains[g].ph = 0.0f;
                        /* Normalize by 1 / sqrt(max(1, active_rate)) */
                        float norm = 1.0f / sqrtf(fmaxf(1.0f, dsp->shatter_lambda * 0.045f));
                        dsp->grains[g].amp = dsp->shatter_roar_gain * norm * (0.5f + 0.7f * rng_u01(&dsp->rng));
                        dsp->grains[g].pan = clampf(dsp->shatter_pan + rng_bi(&dsp->rng) * 0.65f, -0.95f, 0.95f);
                        dsp->grains[g].lp_z = 0.0f;
                        break;
                    }
                }
            }
            float gl_sum = 0.0f, gr_sum = 0.0f;
            for (uint32_t g = 0; g < DSP_SHATTER_GRAINS; ++g) {
                ShatterGrain *gr = &dsp->grains[g];
                if (!gr->active) continue;
                float gu = gr->age / gr->dur;
                float env = (gu < 0.15f ? gu / 0.15f : (1.0f - gu) / 0.85f);
                float gs = (rng_bi(&dsp->rng) * 0.65f + osc_sin(&gr->ph, gr->freq) * 0.35f) * env * gr->amp;
                gl_sum += gs * (0.5f - 0.5f * gr->pan);
                gr_sum += gs * (0.5f + 0.5f * gr->pan);
                gr->age += DSP_INV_SR;
                if (gr->age >= gr->dur) gr->active = 0u;
            }
            float roar = svf_lp(&dsp->shatter_roar_lp, rng_bi(&dsp->rng)) * dsp->shatter_roar_env * dsp->shatter_roar_gain * 0.85f;
            float rsub = osc_sin(&dsp->shatter_sub_ph, 34.0f + 22.0f * dsp->shatter_roar_env)
                       * dsp->shatter_roar_env * dsp->shatter_roar_gain * 0.62f;
            float sl = gl_sum + roar + rsub;
            float sr = gr_sum + roar + rsub;
            sfx_wl += sl; sfx_wr += sr;
            rev_in_l += sl * 0.42f; rev_in_r += sr * 0.42f;
        }

        /* 4. World ambience beds */
        float nl = rng_bi(&dsp->rng), nr = rng_bi(&dsp->rng);
        dsp->wind_pink_l = 0.94f * dsp->wind_pink_l + 0.06f * nl;
        dsp->wind_pink_r = 0.94f * dsp->wind_pink_r + 0.06f * nr;
        float amb_l = (svf_bp(&dsp->wind_bp_l, dsp->wind_pink_l * 4.5f) * 0.16f
                     + svf_bp(&dsp->wind_hi_l, nl) * 0.025f) * wind_amt;
        float amb_r = (svf_bp(&dsp->wind_bp_r, dsp->wind_pink_r * 4.5f) * 0.16f
                     + svf_bp(&dsp->wind_hi_r, nr) * 0.025f) * wind_amt;

        /* Pond lapping */
        if (pond_g > 0.01f) {
            float lap = (0.35f + 0.65f * (0.5f + 0.5f * fast_sin01(dsp->pond_lfo2)));
            float ps = svf_bp(&dsp->pond_bp, (nl + nr) * 0.5f) * lap * pond_g * 0.075f;
            if (rng_u01(&dsp->rng) < 0.00004f * pond_g) {
                dsp->pond_drop_hz = 520.0f + 680.0f * rng_u01(&dsp->rng);
                dsp->pond_drop_env = 0.035f * pond_g;
            }
            if (dsp->pond_drop_env > 0.0002f) {
                ps += osc_sin(&dsp->pond_drop_ph, dsp->pond_drop_hz) * dsp->pond_drop_env;
                dsp->pond_drop_hz *= 1.00018f;
                dsp->pond_drop_env *= 0.9992f;
            }
            amb_l += ps * 1.1f; amb_r += ps * 0.9f;
        }

        /* Shrine harmonic chimes */
        for (uint32_t ci = 0; ci < DSP_CHIME_VOICES; ++ci) {
            if (dsp->chimes[ci].env > 0.0001f) {
                float cs = osc_sin(&dsp->chimes[ci].ph, dsp->chimes[ci].freq) * dsp->chimes[ci].env;
                dsp->chimes[ci].env *= dsp->chimes[ci].decay;
                float cl = cs * (0.5f - 0.45f * dsp->chimes[ci].pan);
                float cr = cs * (0.5f + 0.45f * dsp->chimes[ci].pan);
                amb_l += cl; amb_r += cr;
                rev_in_l += cl * 0.75f; rev_in_r += cr * 0.75f;
            }
        }

        /* Deep Helion Orrery drone (0.42 Hz pulse) */
        dsp->orr_pulse_ph = wrap01(dsp->orr_pulse_ph + 0.42f * DSP_INV_SR);
        float opulse = 0.72f + 0.28f * fast_sin01(dsp->orr_pulse_ph);
        float orr_raw = osc_sin(&dsp->orr_ph[0], dsp->orr_hz) * 0.65f
                      + osc_sin(&dsp->orr_ph[1], dsp->orr_hz * 2.0f) * 0.55f
                      + osc_saw(&dsp->orr_ph[2], dsp->orr_hz * 3.0f) * 0.22f
                      + osc_sin(&dsp->orr_ph[3], dsp->orr_hz * 6.0f) * 0.08f;
        float orr_s = svf_lp(&dsp->orr_lp, orr_raw) * orr_gain * opulse;
        amb_l += orr_s; amb_r += orr_s;
        rev_in_l += orr_s * 0.35f; rev_in_r += orr_s * 0.35f;

        /* Horde tide bed */
        if (horde_g > 0.001f) {
            float hs = svf_bp(&dsp->horde_bp, dsp->wind_pink_l * 3.5f) * horde_g;
            amb_l += hs; amb_r += hs * 0.92f;
        }

        /* Focus-Time heartbeat */
        if (dsp->slew_focus > 0.05f) {
            dsp->hb_ph = wrap01(dsp->hb_ph + hb_hz * DSP_INV_SR);
            float lub = expf(-powf((dsp->hb_ph - 0.10f) * 28.0f, 2.0f));
            float dub = expf(-powf((dsp->hb_ph - 0.28f) * 32.0f, 2.0f)) * 0.7f;
            float hb = (lub + dub) * fast_sin01(dsp->hb_ph * 48.0f) * dsp->slew_focus * 0.18f;
            sfx_dl += hb; sfx_dr += hb;
        }

        /* 5. Reactive D-modal music */
        float mus_l = 0.0f, mus_r = 0.0f, mus_rl = 0.0f, mus_rr = 0.0f;
        music_tick(dsp, &mus_l, &mus_r, &mus_rl, &mus_rr);
        if (mode == MODE_PAUSED) { mus_l *= 0.35f; mus_r *= 0.35f; mus_rl *= 0.35f; mus_rr *= 0.35f; }

        /* 6. Sidechain ducking (SFX ducks Music -4.5 dB, Ambience -3.5 dB) + vacuum dip */
        float sfx_lvl = fmaxf(fabsf(sfx_wl + sfx_dl), fabsf(sfx_wr + sfx_dr));
        float da = (sfx_lvl > dsp->duck_env) ? 0.0026f : 0.000095f;
        dsp->duck_env += da * (sfx_lvl - dsp->duck_env);
        float d_amt = clampf(dsp->duck_env * 1.35f, 0.0f, 1.0f);
        float mus_duck = lerpf(1.0f, 0.595f, d_amt) * dsp->vac_gain;
        float amb_duck = lerpf(1.0f, 0.668f, d_amt) * dsp->vac_gain;

        /* Apply Focus-Time LPF to world SFX + ambience */
        float world_l = sfx_wl * dsp->slew_mix[BOW_MIX_SFX] + amb_l * dsp->slew_mix[BOW_MIX_AMBIENCE] * amb_duck;
        float world_r = sfx_wr * dsp->slew_mix[BOW_MIX_SFX] + amb_r * dsp->slew_mix[BOW_MIX_AMBIENCE] * amb_duck;
        if (dsp->slew_focus > 0.005f) {
            world_l = svf_lp(&dsp->focus_lp_l, world_l);
            world_r = svf_lp(&dsp->focus_lp_r, world_r);
        }

        float bus_sfx_l = (sfx_wl + sfx_dl) * dsp->slew_mix[BOW_MIX_SFX];
        float bus_sfx_r = (sfx_wr + sfx_dr) * dsp->slew_mix[BOW_MIX_SFX];
        float bus_amb_l = amb_l * dsp->slew_mix[BOW_MIX_AMBIENCE] * amb_duck;
        float bus_amb_r = amb_r * dsp->slew_mix[BOW_MIX_AMBIENCE] * amb_duck;
        float bus_mus_l = mus_l * dsp->slew_mix[BOW_MIX_MUSIC] * mus_duck;
        float bus_mus_r = mus_r * dsp->slew_mix[BOW_MIX_MUSIC] * mus_duck;

        /* 7. 8x8 Hadamard FDN reverb */
        float rl_in = rev_in_l * dsp->slew_mix[BOW_MIX_SFX] + mus_rl * dsp->slew_mix[BOW_MIX_MUSIC] * mus_duck;
        float rr_in = rev_in_r * dsp->slew_mix[BOW_MIX_SFX] + mus_rr * dsp->slew_mix[BOW_MIX_MUSIC] * mus_duck;
        float rev_l = 0.0f, rev_r = 0.0f;
        fdn_tick(&dsp->fdn, rl_in, rr_in, &rev_l, &rev_r);
        float bus_rev_l = rev_l * dsp->slew_mix[BOW_MIX_REVERB] * 0.72f;
        float bus_rev_r = rev_r * dsp->slew_mix[BOW_MIX_REVERB] * 0.72f;

        /* 8. Master sum -> 30 Hz DC blocker -> 10 kHz warmth -> Padé tanh -> 72-smp lookahead limiter */
        float ml = (world_l + sfx_dl * dsp->slew_mix[BOW_MIX_SFX] + bus_mus_l + bus_rev_l)
                 * dsp->slew_mix[BOW_MIX_MASTER] * dsp->slew_mute;
        float mr = (world_r + sfx_dr * dsp->slew_mix[BOW_MIX_SFX] + bus_mus_r + bus_rev_r)
                 * dsp->slew_mix[BOW_MIX_MASTER] * dsp->slew_mute;

        /* 30 Hz DC blocker (R = 0.99608) */
        float dcl = ml - dsp->dc_xl + 0.99608f * dsp->dc_yl;
        float dcr = mr - dsp->dc_xr + 0.99608f * dsp->dc_yr;
        dsp->dc_xl = ml; dsp->dc_yl = dcl;
        dsp->dc_xr = mr; dsp->dc_yr = dcr;

        /* Gentle 10.5 kHz warmth */
        dsp->warm_zl += warm_a * (dcl - dsp->warm_zl);
        dsp->warm_zr += warm_a * (dcr - dsp->warm_zr);
        ml = lerpf(dcl, dsp->warm_zl, 0.35f);
        mr = lerpf(dcr, dsp->warm_zr, 0.35f);

        /* Soft Padé tanh saturation (gentle headroom, rounds huge transients smoothly) */
        ml = safe_f32(1.18f * pade_tanh(ml * 0.85f));
        mr = safe_f32(1.18f * pade_tanh(mr * 0.85f));

        /* 72-sample (1.5 ms) lookahead limiter (9 buckets x 8 samples exact window max) */
        uint32_t lw = dsp->lim_w;
        float del_l = dsp->lim_dl[lw];
        float del_r = dsp->lim_dr[lw];
        float pk_in = fmaxf(fabsf(ml), fabsf(mr));
        dsp->lim_dl[lw] = ml;
        dsp->lim_dr[lw] = mr;
        dsp->lim_pk[lw] = pk_in;

        uint32_t bi = lw / DSP_LIM_BUCKET_SZ;
        uint32_t b0 = bi * DSP_LIM_BUCKET_SZ;
        float bm = 0.0f;
        for (uint32_t j = 0; j < DSP_LIM_BUCKET_SZ; ++j) {
            float v = dsp->lim_pk[b0 + j];
            if (v > bm) bm = v;
        }
        dsp->lim_bkt[bi] = bm;
        float win_pk = 0.0f;
        for (uint32_t j = 0; j < DSP_LIM_BUCKETS; ++j) {
            if (dsp->lim_bkt[j] > win_pk) win_pk = dsp->lim_bkt[j];
        }
        dsp->lim_w = (lw + 1u >= DSP_LIM_LOOKAHEAD) ? 0u : (lw + 1u);

        float target_g = (win_pk > DSP_LIM_CEIL) ? (DSP_LIM_CEIL / win_pk) : 1.0f;
        if (target_g < dsp->lim_gain) {
            dsp->lim_gain += lim_att * (target_g - dsp->lim_gain);
        } else {
            dsp->lim_gain += lim_rel * (target_g - dsp->lim_gain);
        }
        /* Strict brickwall safety clamp so |out| <= DSP_LIM_CEIL (-1.11 dBFS) ALWAYS */
        float del_pk = fmaxf(fabsf(del_l), fabsf(del_r));
        if (del_pk * dsp->lim_gain > DSP_LIM_CEIL && del_pk > 1e-9f) {
            dsp->lim_gain = DSP_LIM_CEIL / del_pk;
        }

        float ol = clampf(safe_f32(del_l * dsp->lim_gain), -DSP_LIM_CEIL, DSP_LIM_CEIL);
        float or_ = clampf(safe_f32(del_r * dsp->lim_gain), -DSP_LIM_CEIL, DSP_LIM_CEIL);
        out_l[k] = ol;
        out_r[k] = or_;

        /* Accumulate sub-block bus peaks & RMS */
        float al, ar;
        al = fabsf(ol);        if (al > sub_pk_l[BOW_MIX_MASTER])   sub_pk_l[BOW_MIX_MASTER] = al;
        ar = fabsf(or_);       if (ar > sub_pk_r[BOW_MIX_MASTER])   sub_pk_r[BOW_MIX_MASTER] = ar;
        al = fabsf(bus_sfx_l); if (al > sub_pk_l[BOW_MIX_SFX])      sub_pk_l[BOW_MIX_SFX] = al;
        ar = fabsf(bus_sfx_r); if (ar > sub_pk_r[BOW_MIX_SFX])      sub_pk_r[BOW_MIX_SFX] = ar;
        al = fabsf(bus_mus_l); if (al > sub_pk_l[BOW_MIX_MUSIC])    sub_pk_l[BOW_MIX_MUSIC] = al;
        ar = fabsf(bus_mus_r); if (ar > sub_pk_r[BOW_MIX_MUSIC])    sub_pk_r[BOW_MIX_MUSIC] = ar;
        al = fabsf(bus_amb_l); if (al > sub_pk_l[BOW_MIX_AMBIENCE]) sub_pk_l[BOW_MIX_AMBIENCE] = al;
        ar = fabsf(bus_amb_r); if (ar > sub_pk_r[BOW_MIX_AMBIENCE]) sub_pk_r[BOW_MIX_AMBIENCE] = ar;
        al = fabsf(bus_rev_l); if (al > sub_pk_l[BOW_MIX_REVERB])   sub_pk_l[BOW_MIX_REVERB] = al;
        ar = fabsf(bus_rev_r); if (ar > sub_pk_r[BOW_MIX_REVERB])   sub_pk_r[BOW_MIX_REVERB] = ar;
        dsp->rms_sq += 0.0001f * (0.5f * (ol * ol + or_ * or_) - dsp->rms_sq);
    }

    /* Publish decaying live meters (relaxed atomics, zero locks) */
    float pk_decay = expf(-dt * 4.5f);
    for (uint32_t b = 0; b < BOW_MIX_COUNT; ++b) {
        dsp->pk_l[b] = fmaxf(dsp->pk_l[b] * pk_decay, sub_pk_l[b]);
        dsp->pk_r[b] = fmaxf(dsp->pk_r[b] * pk_decay, sub_pk_r[b]);
        atomic_store_explicit(&dsp->meter_peak_l[b], dsp->pk_l[b], memory_order_relaxed);
        atomic_store_explicit(&dsp->meter_peak_r[b], dsp->pk_r[b], memory_order_relaxed);
    }
    atomic_store_explicit(&dsp->meter_rms, sqrtf(fmaxf(0.0f, dsp->rms_sq)), memory_order_relaxed);
    float gr_db = (dsp->lim_gain < 0.9999f) ? (20.0f * log10f(fmaxf(dsp->lim_gain, 1e-4f))) : 0.0f;
    atomic_store_explicit(&dsp->meter_gr_db, gr_db, memory_order_relaxed);
    atomic_store_explicit(&dsp->meter_intensity, dsp->music.intensity, memory_order_relaxed);
    atomic_store_explicit(&dsp->meter_active_voices, active_cnt, memory_order_relaxed);
    atomic_store_explicit(&dsp->meter_stolen, dsp->stolen_local, memory_order_relaxed);
}

/* ============================================================================
 * 10. Public Pure-C23 API
 * ============================================================================ */

size_t audio_dsp_size(void) {
    return (sizeof(BowAudioDsp) + 127u) & ~(size_t)127u;
}

void audio_dsp_init_inplace(BowAudioDsp *dsp, uint32_t seed) {
    if (!dsp) return;
    memset(dsp, 0, sizeof(*dsp));

    atomic_init(&dsp->ring_head, 0u);
    atomic_init(&dsp->ring_tail, 0u);
    atomic_init(&dsp->tb_shared, 1u);
    dsp->tb_write_idx = 0u;
    dsp->tb_read_idx = 2u;

    BowAudioMix def = audio_mix_default();
    float mg[BOW_MIX_COUNT] = { def.master, def.sfx, def.music, def.ambience, def.reverb };
    for (uint32_t b = 0; b < BOW_MIX_COUNT; ++b) {
        atomic_init(&dsp->mix_gain[b], mg[b]);
        atomic_init(&dsp->meter_peak_l[b], 0.0f);
        atomic_init(&dsp->meter_peak_r[b], 0.0f);
        dsp->slew_mix[b] = mg[b];
    }
    atomic_init(&dsp->muted, 0u);
    atomic_init(&dsp->reset_requested, false);
    atomic_init(&dsp->meter_rms, 0.0f);
    atomic_init(&dsp->meter_gr_db, 0.0f);
    atomic_init(&dsp->meter_intensity, 0.0f);
    atomic_init(&dsp->meter_active_voices, 0u);
    atomic_init(&dsp->meter_stolen, 0u);
    atomic_init(&dsp->meter_dropped, 0u);

    rng_seed(&dsp->rng, seed == 0u ? 0x51A7B001u : seed);
    dsp->slew_mute = 1.0f;
    dsp->slew_orr_dist = 80.0f;
    dsp->slew_wind = 0.35f;
    dsp->cur_frame.orrery_dist = 80.0f;
    dsp->cur_frame.wind_gust = 0.35f;
    dsp->orr_hz = k_orrery_root_hz[0];
    dsp->vac_gain = 1.0f;
    dsp->lim_gain = 1.0f;
    dsp->chime_timer = 0.8f;

    for (uint32_t i = 0; i < BOW_AUDIO_MAX_VOICES; ++i) {
        dsp->voices[i].ks_a = -1;
        dsp->voices[i].ks_b = -1;
    }
    for (uint32_t i = 0; i < FDN_LINES; ++i) {
        dsp->fdn.lfo_ph[i] = (float)i * (1.0f / (float)FDN_LINES);
    }
    fdn_update_params(&dsp->fdn, MOOD_GOLDEN, 0.0f, 0.0f);

    dsp->music.bpm = 76.0f;
    dsp->music.last_step16 = 0xFFFFFFFFu;
    dsp->music.bar_idx = 3u; /* wraps to 0 on first step16 == 0 */
    for (int i = 0; i < 6; ++i) {
        dsp->music.pad_hz[i] = k_chords_lydian[0][i];
        dsp->music.pad_ph_a[i] = rng_u01(&dsp->rng);
        dsp->music.pad_ph_b[i] = rng_u01(&dsp->rng);
    }
    dsp->music.sub_hz = k_bass_lydian[0];
    dsp->music.brass_hz = k_bass_lydian[0] * 2.0f;
    dsp->music.choir_hz = k_lead_epic[0];
    svf_set(&dsp->focus_lp_l, 18000.0f, 0.72f);
    svf_set(&dsp->focus_lp_r, 18000.0f, 0.72f);
}

BowAudioDsp *audio_dsp_create(uint32_t seed) {
    size_t sz = audio_dsp_size();
    BowAudioDsp *dsp = (BowAudioDsp *)aligned_alloc(128u, sz);
    if (!dsp) return NULL;
    audio_dsp_init_inplace(dsp, seed);
    return dsp;
}

void audio_dsp_destroy(BowAudioDsp *dsp) {
    free(dsp);
}

void audio_dsp_reset(BowAudioDsp *dsp, uint32_t seed) {
    if (!dsp) return;
    BowAudioMix m;
    audio_dsp_get_mix(dsp, &m);
    bool muted = audio_dsp_is_muted(dsp);
    audio_dsp_init_inplace(dsp, seed);
    audio_dsp_set_mix(dsp, &m);
    audio_dsp_set_muted(dsp, muted);
}

void audio_dsp_set_frame(BowAudioDsp *dsp, const BowAudioFrame *frame) {
    if (!dsp || !frame) return;
    dsp->tb_buf[dsp->tb_write_idx] = *frame;
    uint32_t prev = atomic_exchange_explicit(&dsp->tb_shared, dsp->tb_write_idx | 4u, memory_order_acq_rel);
    dsp->tb_write_idx = prev & 3u;
}

bool audio_dsp_push_event(BowAudioDsp *dsp, const BowAudioEvent *ev) {
    if (!dsp || !ev || ev->cue_id == SFX_NONE || ev->cue_id >= SFX_COUNT) return false;
    uint32_t tail = atomic_load_explicit(&dsp->ring_tail, memory_order_relaxed);
    uint32_t head = atomic_load_explicit(&dsp->ring_head, memory_order_acquire);
    if ((tail - head) >= BOW_AUDIO_RING_CAP) {
        atomic_fetch_add_explicit(&dsp->meter_dropped, 1u, memory_order_relaxed);
        return false;
    }
    dsp->ring[tail & (BOW_AUDIO_RING_CAP - 1u)] = *ev;
    atomic_store_explicit(&dsp->ring_tail, tail + 1u, memory_order_release);
    return true;
}

uint32_t audio_dsp_push_events(BowAudioDsp *dsp, const BowAudioEvent *events, uint32_t count) {
    if (!dsp || !events || count == 0u) return 0u;
    uint32_t pushed = 0u;
    for (uint32_t i = 0; i < count; ++i) {
        if (events[i].cue_id == SFX_NONE) continue;
        if (audio_dsp_push_event(dsp, &events[i])) pushed++;
    }
    return pushed;
}

void audio_dsp_set_mix(BowAudioDsp *dsp, const BowAudioMix *mix) {
    if (!dsp || !mix) return;
    atomic_store_explicit(&dsp->mix_gain[BOW_MIX_MASTER],   clampf(safe_f32(mix->master),   0.0f, 2.0f), memory_order_relaxed);
    atomic_store_explicit(&dsp->mix_gain[BOW_MIX_SFX],      clampf(safe_f32(mix->sfx),      0.0f, 2.0f), memory_order_relaxed);
    atomic_store_explicit(&dsp->mix_gain[BOW_MIX_MUSIC],    clampf(safe_f32(mix->music),    0.0f, 2.0f), memory_order_relaxed);
    atomic_store_explicit(&dsp->mix_gain[BOW_MIX_AMBIENCE], clampf(safe_f32(mix->ambience), 0.0f, 2.0f), memory_order_relaxed);
    atomic_store_explicit(&dsp->mix_gain[BOW_MIX_REVERB],   clampf(safe_f32(mix->reverb),   0.0f, 2.0f), memory_order_relaxed);
}

void audio_dsp_get_mix(const BowAudioDsp *dsp, BowAudioMix *out_mix) {
    if (!out_mix) return;
    if (!dsp) { *out_mix = audio_mix_default(); return; }
    out_mix->master   = atomic_load_explicit(&dsp->mix_gain[BOW_MIX_MASTER],   memory_order_relaxed);
    out_mix->sfx      = atomic_load_explicit(&dsp->mix_gain[BOW_MIX_SFX],      memory_order_relaxed);
    out_mix->music    = atomic_load_explicit(&dsp->mix_gain[BOW_MIX_MUSIC],    memory_order_relaxed);
    out_mix->ambience = atomic_load_explicit(&dsp->mix_gain[BOW_MIX_AMBIENCE], memory_order_relaxed);
    out_mix->reverb   = atomic_load_explicit(&dsp->mix_gain[BOW_MIX_REVERB],   memory_order_relaxed);
}

void audio_dsp_set_muted(BowAudioDsp *dsp, bool muted) {
    if (!dsp) return;
    atomic_store_explicit(&dsp->muted, muted ? 1u : 0u, memory_order_relaxed);
}

bool audio_dsp_is_muted(const BowAudioDsp *dsp) {
    if (!dsp) return true;
    return atomic_load_explicit(&dsp->muted, memory_order_relaxed) != 0u;
}

void audio_dsp_get_meters(const BowAudioDsp *dsp, BowAudioMeters *out_meters) {
    if (!out_meters) return;
    memset(out_meters, 0, sizeof(*out_meters));
    if (!dsp) return;
    for (uint32_t b = 0; b < BOW_MIX_COUNT; ++b) {
        out_meters->peak_l[b] = atomic_load_explicit(&dsp->meter_peak_l[b], memory_order_relaxed);
        out_meters->peak_r[b] = atomic_load_explicit(&dsp->meter_peak_r[b], memory_order_relaxed);
    }
    out_meters->rms_master     = atomic_load_explicit(&dsp->meter_rms, memory_order_relaxed);
    out_meters->limiter_gr_db  = atomic_load_explicit(&dsp->meter_gr_db, memory_order_relaxed);
    out_meters->intensity      = atomic_load_explicit(&dsp->meter_intensity, memory_order_relaxed);
    out_meters->active_voices  = atomic_load_explicit(&dsp->meter_active_voices, memory_order_relaxed);
    out_meters->stolen_voices  = atomic_load_explicit(&dsp->meter_stolen, memory_order_relaxed);
    out_meters->dropped_events = atomic_load_explicit(&dsp->meter_dropped, memory_order_relaxed);
}

static void dsp_reset_rt_state(BowAudioDsp *dsp) {
    /* Discard pending SPSC events as the sole consumer (never touch ring_tail or atomic_init). */
    uint32_t tail = atomic_load_explicit(&dsp->ring_tail, memory_order_acquire);
    atomic_store_explicit(&dsp->ring_head, tail, memory_order_release);

    /* Zero only audio-thread-owned DSP state (voices, envelopes, filters, delay lines,
     * FDN reverb, music, limiter, local meters); leave ring, triple-buffer & atomics intact. */
    size_t off = offsetof(BowAudioDsp, voice_seq);
    memset((uint8_t *)dsp + off, 0, sizeof(*dsp) - off);

    for (uint32_t b = 0; b < BOW_MIX_COUNT; ++b) {
        dsp->slew_mix[b] = atomic_load_explicit(&dsp->mix_gain[b], memory_order_relaxed);
        atomic_store_explicit(&dsp->meter_peak_l[b], 0.0f, memory_order_relaxed);
        atomic_store_explicit(&dsp->meter_peak_r[b], 0.0f, memory_order_relaxed);
    }
    dsp->slew_mute = atomic_load_explicit(&dsp->muted, memory_order_relaxed) ? 0.0f : 1.0f;
    dsp->slew_orr_dist = 80.0f;
    dsp->slew_wind = 0.35f;
    dsp->cur_frame.orrery_dist = 80.0f;
    dsp->cur_frame.wind_gust = 0.35f;
    dsp->orr_hz = k_orrery_root_hz[0];
    dsp->vac_gain = 1.0f;
    dsp->lim_gain = 1.0f;
    dsp->chime_timer = 0.8f;

    for (uint32_t i = 0; i < BOW_AUDIO_MAX_VOICES; ++i) {
        dsp->voices[i].ks_a = -1;
        dsp->voices[i].ks_b = -1;
    }
    for (uint32_t i = 0; i < FDN_LINES; ++i) {
        dsp->fdn.lfo_ph[i] = (float)i * (1.0f / (float)FDN_LINES);
    }
    fdn_update_params(&dsp->fdn, MOOD_GOLDEN, 0.0f, 0.0f);

    dsp->music.bpm = 76.0f;
    dsp->music.last_step16 = 0xFFFFFFFFu;
    dsp->music.bar_idx = 3u;
    for (int i = 0; i < 6; ++i) {
        dsp->music.pad_hz[i] = k_chords_lydian[0][i];
        dsp->music.pad_ph_a[i] = rng_u01(&dsp->rng);
        dsp->music.pad_ph_b[i] = rng_u01(&dsp->rng);
    }
    dsp->music.sub_hz = k_bass_lydian[0];
    dsp->music.brass_hz = k_bass_lydian[0] * 2.0f;
    dsp->music.choir_hz = k_lead_epic[0];
    svf_set(&dsp->focus_lp_l, 18000.0f, 0.72f);
    svf_set(&dsp->focus_lp_r, 18000.0f, 0.72f);

    atomic_store_explicit(&dsp->meter_rms, 0.0f, memory_order_relaxed);
    atomic_store_explicit(&dsp->meter_gr_db, 0.0f, memory_order_relaxed);
    atomic_store_explicit(&dsp->meter_intensity, 0.0f, memory_order_relaxed);
    atomic_store_explicit(&dsp->meter_active_voices, 0u, memory_order_relaxed);
}

void audio_dsp_request_reset(BowAudioDsp *dsp) {
    if (!dsp) return;
    atomic_store_explicit(&dsp->reset_requested, true, memory_order_release);
}

void audio_dsp_render_planar(BowAudioDsp *dsp, float *out_l, float *out_r, uint32_t n_frames) {
    if (!out_l || !out_r || n_frames == 0u) return;
    if (!dsp) {
        memset(out_l, 0, n_frames * sizeof(float));
        memset(out_r, 0, n_frames * sizeof(float));
        return;
    }
    uint64_t prev_fpcr = dsp_enter_ftz();
    if (atomic_exchange_explicit(&dsp->reset_requested, false, memory_order_acq_rel)) {
        dsp_reset_rt_state(dsp);
    }
    dsp_drain_transport(dsp);
    uint32_t pos = 0u;
    while (pos < n_frames) {
        uint32_t chunk = n_frames - pos;
        if (chunk > DSP_SUBBLOCK) chunk = DSP_SUBBLOCK;
        dsp_render_subblock(dsp, out_l + pos, out_r + pos, chunk);
        pos += chunk;
    }
    dsp_leave_ftz(prev_fpcr);
}

void audio_dsp_render_interleaved(BowAudioDsp *dsp, float *out_lr, uint32_t n_frames) {
    if (!out_lr || n_frames == 0u) return;
    if (!dsp) {
        memset(out_lr, 0, (size_t)n_frames * 2u * sizeof(float));
        return;
    }
    float tmp_l[DSP_SUBBLOCK];
    float tmp_r[DSP_SUBBLOCK];
    uint64_t prev_fpcr = dsp_enter_ftz();
    if (atomic_exchange_explicit(&dsp->reset_requested, false, memory_order_acq_rel)) {
        dsp_reset_rt_state(dsp);
    }
    dsp_drain_transport(dsp);
    uint32_t pos = 0u;
    while (pos < n_frames) {
        uint32_t chunk = n_frames - pos;
        if (chunk > DSP_SUBBLOCK) chunk = DSP_SUBBLOCK;
        dsp_render_subblock(dsp, tmp_l, tmp_r, chunk);
        float *dst = out_lr + (size_t)pos * 2u;
        for (uint32_t i = 0; i < chunk; ++i) {
            dst[i * 2u]      = tmp_l[i];
            dst[i * 2u + 1u] = tmp_r[i];
        }
        pos += chunk;
    }
    dsp_leave_ftz(prev_fpcr);
}

void audio_offline_step(BowAudioDsp *dsp,
                        const BowAudioFrame *frame,
                        const BowAudioEvent *events,
                        uint32_t n_events,
                        float *out_pcm_f32,
                        uint32_t n_frames) {
    if (!dsp) {
        if (out_pcm_f32 && n_frames > 0u) {
            memset(out_pcm_f32, 0, (size_t)n_frames * 2u * sizeof(float));
        }
        return;
    }
    if (frame) {
        audio_dsp_set_frame(dsp, frame);
    }
    if (events && n_events > 0u) {
        audio_dsp_push_events(dsp, events, n_events);
    }
    if (out_pcm_f32 && n_frames > 0u) {
        audio_dsp_render_interleaved(dsp, out_pcm_f32, n_frames);
    } else if (n_frames > 0u) {
        float sink_l[DSP_SUBBLOCK];
        float sink_r[DSP_SUBBLOCK];
        uint32_t rem = n_frames;
        while (rem > 0u) {
            uint32_t c = rem > DSP_SUBBLOCK ? DSP_SUBBLOCK : rem;
            audio_dsp_render_planar(dsp, sink_l, sink_r, c);
            rem -= c;
        }
    }
}
