/*
 * bow Wave 8 — Cinematic Camera Sequencer & Deterministic MP4/WAV Recorder
 *              (`ed_camseq.m`)
 *
 * Implements the frozen `ed_camseq_*` contract in `ed_core.h` plus optional
 * companion helpers (event triggers, yaw/pitch <-> quat, 3D spline preview,
 * codec/backend selector, and synced offline 48 kHz WAV recording hook):
 *
 *   - Centripetal Catmull-Rom (alpha = 0.5, Barry-Goldman) for `pos` (no cusps,
 *     no self-intersections, safe on coincident knots).
 *   - Shoemake SQUAD (hemisphere-aligned, small-angle-safe log/exp/slerp) for
 *     `rot_q` (xyzw unit quaternion).
 *   - 1D Catmull-Rom for `fov_deg` and `roll_deg`, with `EdEase` per-segment
 *     easing (including `ED_EASE_STEP` for hard trailer cuts).
 *   - `.camseq.json` load/save (APFS-safe via `ed_persist_write_atomic`),
 *     accepting both `rot_q` and `yaw`/`pitch` (rad) as well as `time`/`time_s`,
 *     `fov`/`fov_deg`, `roll_deg`, `ease`, and `event_trigger`.
 *   - Deterministic offline/live `1920x1080` 60 fps recorder:
 *       1. `AVAssetWriter` (HEVC default with automatic H.264 fallback,
 *          `expectsMediaDataInRealTime = NO`, 32BGRA pixel buffer pool,
 *          Rec.709/sRGB tags, exact `CMTime` PTS, atomic `.tmp.mp4` -> rename).
 *       2. `ffmpeg` raw-BGRA pipe fallback (or forced via
 *          `BOW_CAMSEQ_RECORDER=ffmpeg` / `ed_camseq_set_record_options`).
 *       3. Synced offline 48 kHz stereo 16-bit PCM WAV writer & per-frame
 *          audio render hook (exact Bresenham sample count: 800 frames/video
 *          frame at 60 fps / 48 kHz), with optional `ffmpeg` A/V mux on end.
 *
 * Invariants:
 *   - Pure ObjC ARC + C23, zero warnings under `-Wall -Wextra -Werror`.
 *   - Zero dependency on `game_abi.h` or `audio_abi.h`.
 *   - Zero 3-lane vectors (all 3D vectors/quats are `float[4]` or scalars).
 *   - Printable ASCII UI labels only (guarantees `missing_glyphs == 0`).
 *
 * Required frameworks when linking: Foundation, AVFoundation, CoreMedia, CoreVideo.
 */

#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>

#include <errno.h>
#include <math.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

#include "ed_core.h"

extern char **environ;

/* -------------------------------------------------------------------------- */
/* Companion API Prototypes (exported for ed_ws_story.m & M10 host wire-up)   */
/* -------------------------------------------------------------------------- */

typedef enum : uint32_t {
    ED_CAMSEQ_CODEC_HEVC = 0u,
    ED_CAMSEQ_CODEC_H264 = 1u
} EdCamSeqCodec;

typedef enum : uint32_t {
    ED_CAMSEQ_BACKEND_AUTO   = 0u, /* AVAssetWriter, fallback to ffmpeg pipe */
    ED_CAMSEQ_BACKEND_AVF    = 1u,
    ED_CAMSEQ_BACKEND_FFMPEG = 2u
} EdCamSeqBackend;

typedef void (*EdCamSeqEventFn)(void *user, const char *event_trigger,
                                uint32_t key_idx, float time_s);
typedef void (*EdCamSeqAudioRenderFn)(void *user, float *interleaved_lr,
                                      uint32_t frames, uint32_t sample_rate,
                                      uint64_t frame_idx);

void        ed_camseq_quat_from_yaw_pitch(float yaw_rad, float pitch_rad,
                                          float roll_deg, float out_q[4]);
void        ed_camseq_quat_to_yaw_pitch(const float q[4], float *out_yaw_rad,
                                        float *out_pitch_rad, float *out_roll_deg);
void        ed_camseq_apply_to_cam(const EdCamSeqKey *k, EdCam *cam);
void        ed_camseq_key_from_cam(const EdCam *cam, float time_s, EdCamSeqKey *out);

void        ed_camseq_set_key_event(uint32_t idx, const char *event_trigger);
const char *ed_camseq_get_key_event(uint32_t idx);
void        ed_camseq_set_event_callback(EdCamSeqEventFn fn, void *user);
void        ed_camseq_step(EdCamSeq *seq, float dt, EdCam *cam);
int         ed_camseq_get_selected_key(void);
void        ed_camseq_set_selected_key(int idx);
void        ed_camseq_draw_3d_path(const EdCamSeq *seq);

void        ed_camseq_set_record_options(uint32_t codec, uint32_t backend,
                                         uint32_t bitrate_mbps, bool auto_mux_wav);
void        ed_camseq_set_audio_hook(EdCamSeqAudioRenderFn fn, void *user,
                                     const char *wav_path_or_null);
bool        ed_camseq_wav_begin(const char *wav_path, uint32_t sample_rate,
                                uint16_t channels);
bool        ed_camseq_wav_write_f32(const float *interleaved, uint32_t frames);
bool        ed_camseq_wav_end(void);
bool        ed_camseq_record_audio_f32(const float *interleaved_lr, uint32_t frames);
uint64_t    ed_camseq_record_frame_count(void);
const char *ed_camseq_record_last_error(void);
const char *ed_camseq_record_active_path(void);
const char *ed_camseq_record_wav_path(void);
void        ed_camseq_set_default_paths(const char *seq_json_path, const char *mp4_out_path);

/* -------------------------------------------------------------------------- */
/* Constants & Module State                                                   */
/* -------------------------------------------------------------------------- */

#define CS_PI           3.14159265358979323846f
#define CS_DEG2RAD      (CS_PI / 180.0f)
#define CS_RAD2DEG      (180.0f / CS_PI)
#define CS_EVENT_CAP    48u
#define CS_PATH_CAP     512u
#define CS_ERR_CAP      256u
#define CS_WAV_SR       48000u
#define CS_WAV_CH       2u
#define CS_DEFAULT_W    1920u
#define CS_DEFAULT_H    1080u
#define CS_DEFAULT_FPS  60.0f

static const char *const kEaseNames[ED_EASE_COUNT] = {
    "Custom", "Linear", "Smooth", "Snappy", "Antic", "Over", "Bounce", "Step"
};

static const char *const kEventPresets[] = {
    "",
    "orrery_erupt",
    "spawn_dawn",
    "spawn_rift",
    "army_clash",
    "boss_p1",
    "boss_p2",
    "boss_p3",
    "mood:0",
    "mood:3",
    "mood:4",
    "sfx:37",
    "sfx:44",
    "sfx:45",
    "vfx:24",
    "intensity:1.0",
    "victory"
};
#define CS_EVENT_PRESET_COUNT ((int)(sizeof(kEventPresets) / sizeof(kEventPresets[0])))

typedef struct CsUiState {
    int             sel_key;
    int             drag_key;
    bool            scrubbing;
    bool            follow_cam;
    bool            show_3d;
    bool            fired_zero;
    float           prev_playhead_s;
    float           drag_start_t;
    char            key_events[ED_MAX_CAMSEQ_KEYS][CS_EVENT_CAP];
    char            seq_path[CS_PATH_CAP];
    char            mp4_path[CS_PATH_CAP];
    EdCamSeqEventFn event_fn;
    void           *event_user;
    uint32_t        opt_codec;        /* EdCamSeqCodec */
    uint32_t        opt_backend;      /* EdCamSeqBackend */
    uint32_t        opt_bitrate_mbps; /* 0 => auto (24 Mbps HEVC / 32 Mbps H.264) */
    bool            opt_auto_mux_wav;
    bool            opt_record_wav;
} CsUiState;

static CsUiState g_cs = {
    .sel_key          = -1,
    .drag_key         = -1,
    .scrubbing        = false,
    .follow_cam       = true,
    .show_3d          = true,
    .fired_zero       = false,
    .prev_playhead_s  = 0.0f,
    .drag_start_t     = 0.0f,
    .seq_path         = "assets/story/trailer.camseq.json",
    .mp4_path         = "build/trailer_1080p60.mp4",
    .event_fn         = NULL,
    .event_user       = NULL,
    .opt_codec        = ED_CAMSEQ_CODEC_HEVC,
    .opt_backend      = ED_CAMSEQ_BACKEND_AUTO,
    .opt_bitrate_mbps = 24u,
    .opt_auto_mux_wav = false,
    .opt_record_wav   = true,
};

typedef struct CsWavState {
    FILE    *fp;
    uint32_t sample_rate;
    uint16_t channels;
    uint64_t data_bytes;
    uint64_t frames_written;
    char     path[CS_PATH_CAP];
    char     tmp_path[CS_PATH_CAP];
} CsWavState;

static CsWavState g_wav;

typedef struct CsRecState {
    bool      active;
    bool      using_ffmpeg;
    bool      owns_wav;
    uint32_t  w_px;
    uint32_t  h_px;
    float     fps;
    int32_t   timescale;
    int64_t   frame_dur;
    uint64_t  frames_written;
    uint64_t  audio_frames_emitted;
    int       ff_stdin_fd;
    pid_t     ff_pid;
    char      final_path[CS_PATH_CAP];
    char      tmp_path[CS_PATH_CAP];
    char      last_err[CS_ERR_CAP];

    EdCamSeqAudioRenderFn audio_fn;
    void                 *audio_user;
    char                  audio_wav_override[CS_PATH_CAP];
    float                *audio_scratch;
    uint32_t              audio_scratch_cap;
} CsRecState;

static CsRecState g_rec = {
    .ff_stdin_fd = -1,
    .ff_pid      = -1,
};

/* ARC-managed AVFoundation handles kept at file scope (outside C structs). */
static AVAssetWriter                        *g_av_writer  = nil;
static AVAssetWriterInput                   *g_av_input   = nil;
static AVAssetWriterInputPixelBufferAdaptor *g_av_adaptor = nil;

/* -------------------------------------------------------------------------- */
/* Scalar, Vector4 & Quaternion Math (Zero 3-Lane Vectors)                    */
/* -------------------------------------------------------------------------- */

static inline float cs_clampf(float v, float lo, float hi) {
    if (!isfinite(v)) return lo;
    return v < lo ? lo : (v > hi ? hi : v);
}

static inline float cs_finite_or(float v, float def) {
    return isfinite(v) ? v : def;
}

static inline void cs_set_err(const char *msg) {
    if (!msg) {
        g_rec.last_err[0] = '\0';
        return;
    }
    snprintf(g_rec.last_err, sizeof(g_rec.last_err), "%s", msg);
}

static inline void cs_q_norm(float q[4]) {
    float x = cs_finite_or(q[0], 0.0f);
    float y = cs_finite_or(q[1], 0.0f);
    float z = cs_finite_or(q[2], 0.0f);
    float w = cs_finite_or(q[3], 1.0f);
    float n2 = x * x + y * y + z * z + w * w;
    if (n2 < 1e-12f || !isfinite(n2)) {
        q[0] = 0.0f; q[1] = 0.0f; q[2] = 0.0f; q[3] = 1.0f;
        return;
    }
    float inv = 1.0f / sqrtf(n2);
    q[0] = x * inv; q[1] = y * inv; q[2] = z * inv; q[3] = w * inv;
}

static inline float cs_q_dot(const float a[4], const float b[4]) {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2] + a[3] * b[3];
}

static inline void cs_q_conj(const float q[4], float out[4]) {
    out[0] = -q[0]; out[1] = -q[1]; out[2] = -q[2]; out[3] = q[3];
}

static inline void cs_q_mul(const float a[4], const float b[4], float out[4]) {
    float x = a[3] * b[0] + a[0] * b[3] + a[1] * b[2] - a[2] * b[1];
    float y = a[3] * b[1] - a[0] * b[2] + a[1] * b[3] + a[2] * b[0];
    float z = a[3] * b[2] + a[0] * b[1] - a[1] * b[0] + a[2] * b[3];
    float w = a[3] * b[3] - a[0] * b[0] - a[1] * b[1] - a[2] * b[2];
    out[0] = x; out[1] = y; out[2] = z; out[3] = w;
}

static inline void cs_q_rot_vec(const float q[4], const float v[4], float out[4]) {
    /* t = 2 * cross(q.xyz, v.xyz); out = v + q.w * t + cross(q.xyz, t) */
    float tx = 2.0f * (q[1] * v[2] - q[2] * v[1]);
    float ty = 2.0f * (q[2] * v[0] - q[0] * v[2]);
    float tz = 2.0f * (q[0] * v[1] - q[1] * v[0]);
    out[0] = v[0] + q[3] * tx + (q[1] * tz - q[2] * ty);
    out[1] = v[1] + q[3] * ty + (q[2] * tx - q[0] * tz);
    out[2] = v[2] + q[3] * tz + (q[0] * ty - q[1] * tx);
    out[3] = 0.0f;
}

static void cs_q_log(const float q_in[4], float out[4]) {
    float q[4] = { q_in[0], q_in[1], q_in[2], q_in[3] };
    cs_q_norm(q);
    float vlen = sqrtf(q[0] * q[0] + q[1] * q[1] + q[2] * q[2]);
    if (vlen < 1e-6f) {
        out[0] = q[0]; out[1] = q[1]; out[2] = q[2]; out[3] = 0.0f;
        return;
    }
    float ang = atan2f(vlen, q[3]);
    float s = ang / vlen;
    out[0] = q[0] * s; out[1] = q[1] * s; out[2] = q[2] * s; out[3] = 0.0f;
}

static void cs_q_exp(const float v[4], float out[4]) {
    float ang = sqrtf(v[0] * v[0] + v[1] * v[1] + v[2] * v[2]);
    if (ang < 1e-6f) {
        out[0] = v[0]; out[1] = v[1]; out[2] = v[2]; out[3] = 1.0f;
        cs_q_norm(out);
        return;
    }
    float s = sinf(ang) / ang;
    out[0] = v[0] * s; out[1] = v[1] * s; out[2] = v[2] * s; out[3] = cosf(ang);
    cs_q_norm(out);
}

static void cs_q_slerp(const float a[4], const float b_in[4], float t,
                       bool shortest, float out[4]) {
    float b[4] = { b_in[0], b_in[1], b_in[2], b_in[3] };
    float d = cs_q_dot(a, b);
    if (shortest && d < 0.0f) {
        d = -d;
        b[0] = -b[0]; b[1] = -b[1]; b[2] = -b[2]; b[3] = -b[3];
    }
    d = cs_clampf(d, -1.0f, 1.0f);
    if (d > 0.9995f) {
        out[0] = a[0] + (b[0] - a[0]) * t;
        out[1] = a[1] + (b[1] - a[1]) * t;
        out[2] = a[2] + (b[2] - a[2]) * t;
        out[3] = a[3] + (b[3] - a[3]) * t;
        cs_q_norm(out);
        return;
    }
    float theta0 = acosf(d);
    float sin0   = sinf(theta0);
    if (fabsf(sin0) < 1e-6f) {
        out[0] = a[0]; out[1] = a[1]; out[2] = a[2]; out[3] = a[3];
        return;
    }
    float s0 = sinf((1.0f - t) * theta0) / sin0;
    float s1 = sinf(t * theta0) / sin0;
    out[0] = a[0] * s0 + b[0] * s1;
    out[1] = a[1] * s0 + b[1] * s1;
    out[2] = a[2] * s0 + b[2] * s1;
    out[3] = a[3] * s0 + b[3] * s1;
    cs_q_norm(out);
}

static void cs_q_squad_tangent(const float q_prev[4], const float q_cur[4],
                               const float q_next[4], float out_s[4]) {
    float inv[4], d_next[4], d_prev[4], l_next[4], l_prev[4], avg[4], e[4];
    cs_q_conj(q_cur, inv);
    cs_q_mul(inv, q_next, d_next);
    cs_q_mul(inv, q_prev, d_prev);
    if (d_next[3] < 0.0f) {
        d_next[0] = -d_next[0]; d_next[1] = -d_next[1];
        d_next[2] = -d_next[2]; d_next[3] = -d_next[3];
    }
    if (d_prev[3] < 0.0f) {
        d_prev[0] = -d_prev[0]; d_prev[1] = -d_prev[1];
        d_prev[2] = -d_prev[2]; d_prev[3] = -d_prev[3];
    }
    cs_q_log(d_next, l_next);
    cs_q_log(d_prev, l_prev);
    avg[0] = -0.25f * (l_next[0] + l_prev[0]);
    avg[1] = -0.25f * (l_next[1] + l_prev[1]);
    avg[2] = -0.25f * (l_next[2] + l_prev[2]);
    avg[3] = 0.0f;
    cs_q_exp(avg, e);
    cs_q_mul(q_cur, e, out_s);
    cs_q_norm(out_s);
}

static void cs_q_squad(const float q0_in[4], const float q1_in[4],
                       const float q2_in[4], const float q3_in[4],
                       float u, float out[4]) {
    float q0[4] = { q0_in[0], q0_in[1], q0_in[2], q0_in[3] };
    float q1[4] = { q1_in[0], q1_in[1], q1_in[2], q1_in[3] };
    float q2[4] = { q2_in[0], q2_in[1], q2_in[2], q2_in[3] };
    float q3[4] = { q3_in[0], q3_in[1], q3_in[2], q3_in[3] };
    cs_q_norm(q0); cs_q_norm(q1); cs_q_norm(q2); cs_q_norm(q3);

    /* Sequential hemisphere alignment around q1 -> q2. */
    if (cs_q_dot(q1, q0) < 0.0f) { q0[0]=-q0[0]; q0[1]=-q0[1]; q0[2]=-q0[2]; q0[3]=-q0[3]; }
    if (cs_q_dot(q1, q2) < 0.0f) { q2[0]=-q2[0]; q2[1]=-q2[1]; q2[2]=-q2[2]; q2[3]=-q2[3]; }
    if (cs_q_dot(q2, q3) < 0.0f) { q3[0]=-q3[0]; q3[1]=-q3[1]; q3[2]=-q3[2]; q3[3]=-q3[3]; }

    float s1[4], s2[4], sl_q[4], sl_s[4];
    cs_q_squad_tangent(q0, q1, q2, s1);
    cs_q_squad_tangent(q1, q2, q3, s2);
    cs_q_slerp(q1, q2, u, false, sl_q);
    cs_q_slerp(s1, s2, u, false, sl_s);
    float h = 2.0f * u * (1.0f - u);
    cs_q_slerp(sl_q, sl_s, h, true, out);
}

/* Centripetal Catmull-Rom (alpha = 0.5) via Barry-Goldman pyramid. */
static float cs_knot_dt(const float a[4], const float b[4]) {
    float dx = b[0] - a[0];
    float dy = b[1] - a[1];
    float dz = b[2] - a[2];
    float d2 = dx * dx + dy * dy + dz * dz;
    /* alpha = 0.5 => ||b - a||^0.5 = (d2)^0.25 */
    float dt = d2 > 1e-12f ? sqrtf(sqrtf(d2)) : 1e-3f;
    return dt < 1e-3f ? 1e-3f : dt;
}

static void cs_catmull_rom_centripetal(const float p0[4], const float p1[4],
                                       const float p2[4], const float p3[4],
                                       float u, float out[4]) {
    float t0 = 0.0f;
    float t1 = t0 + cs_knot_dt(p0, p1);
    float t2 = t1 + cs_knot_dt(p1, p2);
    float t3 = t2 + cs_knot_dt(p2, p3);
    float t  = t1 + u * (t2 - t1);

    float a1[4], a2[4], a3[4], b1[4], b2[4];
    float i10 = 1.0f / (t1 - t0);
    float i21 = 1.0f / (t2 - t1);
    float i32 = 1.0f / (t3 - t2);
    float i20 = 1.0f / (t2 - t0);
    float i31 = 1.0f / (t3 - t1);

    for (int k = 0; k < 3; ++k) {
        a1[k]  = ((t1 - t) * p0[k] + (t - t0) * p1[k]) * i10;
        a2[k]  = ((t2 - t) * p1[k] + (t - t1) * p2[k]) * i21;
        a3[k]  = ((t3 - t) * p2[k] + (t - t2) * p3[k]) * i32;
        b1[k]  = ((t2 - t) * a1[k] + (t - t0) * a2[k]) * i20;
        b2[k]  = ((t3 - t) * a2[k] + (t - t1) * a3[k]) * i31;
        out[k] = ((t2 - t) * b1[k] + (t - t1) * b2[k]) * i21;
        if (!isfinite(out[k])) out[k] = p1[k] + (p2[k] - p1[k]) * u;
    }
    out[3] = 1.0f;
}

static float cs_catmull_rom_1d(float v0, float v1, float v2, float v3, float u) {
    float u2 = u * u;
    float u3 = u2 * u;
    float r = 0.5f * ((2.0f * v1)
                    + (-v0 + v2) * u
                    + (2.0f * v0 - 5.0f * v1 + 4.0f * v2 - v3) * u2
                    + (-v0 + 3.0f * v1 - 3.0f * v2 + v3) * u3);
    return isfinite(r) ? r : (v1 + (v2 - v1) * u);
}

static float cs_eval_ease(uint32_t ease, float u) {
    u = cs_clampf(u, 0.0f, 1.0f);
    switch (ease) {
        case ED_EASE_LINEAR:
            return u;
        case ED_EASE_SMOOTH:
        case ED_EASE_CUSTOM:
            /* C2 quintic smootherstep */
            return u * u * u * (u * (u * 6.0f - 15.0f) + 10.0f);
        case ED_EASE_SNAPPY: {
            float inv = 1.0f - u;
            return 1.0f - inv * inv * inv * inv;
        }
        case ED_EASE_ANTICIPATE: {
            const float c1 = 1.70158f;
            return (c1 + 1.0f) * u * u * u - c1 * u * u;
        }
        case ED_EASE_OVERSHOOT: {
            const float c1 = 1.70158f;
            float x = u - 1.0f;
            return 1.0f + (c1 + 1.0f) * x * x * x + c1 * x * x;
        }
        case ED_EASE_BOUNCE: {
            const float n1 = 7.5625f, d1 = 2.75f;
            if (u < 1.0f / d1) return n1 * u * u;
            if (u < 2.0f / d1) { u -= 1.5f / d1; return n1 * u * u + 0.75f; }
            if (u < 2.5f / d1) { u -= 2.25f / d1; return n1 * u * u + 0.9375f; }
            u -= 2.625f / d1;
            return n1 * u * u + 0.984375f;
        }
        case ED_EASE_STEP:
            return 0.0f;
        default:
            return u;
    }
}

/* Matches bow's host_mac.m camera convention:
 *   fwd = (sin(yaw)*cos(pitch), sin(pitch), -cos(yaw)*cos(pitch))
 *   q   = R_y(-yaw) * R_x(pitch) * R_z(roll) */
void ed_camseq_quat_from_yaw_pitch(float yaw_rad, float pitch_rad,
                                   float roll_deg, float out_q[4]) {
    if (!out_q) return;
    float hy = -0.5f * cs_finite_or(yaw_rad, 0.0f);
    float hp =  0.5f * cs_clampf(pitch_rad, -1.53f, 1.53f);
    float hr =  0.5f * cs_finite_or(roll_deg, 0.0f) * CS_DEG2RAD;

    float qy[4] = { 0.0f, sinf(hy), 0.0f, cosf(hy) };
    float qx[4] = { sinf(hp), 0.0f, 0.0f, cosf(hp) };
    float qz[4] = { 0.0f, 0.0f, sinf(hr), cosf(hr) };
    float qyp[4];
    cs_q_mul(qy, qx, qyp);
    cs_q_mul(qyp, qz, out_q);
    cs_q_norm(out_q);
}

void ed_camseq_quat_to_yaw_pitch(const float q_in[4], float *out_yaw_rad,
                                 float *out_pitch_rad, float *out_roll_deg) {
    float q[4] = { 0.0f, 0.0f, 0.0f, 1.0f };
    if (q_in) { q[0] = q_in[0]; q[1] = q_in[1]; q[2] = q_in[2]; q[3] = q_in[3]; }
    cs_q_norm(q);

    const float fwd0[4] = { 0.0f, 0.0f, -1.0f, 0.0f };
    float fwd[4];
    cs_q_rot_vec(q, fwd0, fwd);

    float pitch = asinf(cs_clampf(fwd[1], -0.9999f, 0.9999f));
    float yaw   = (fabsf(fwd[0]) + fabsf(fwd[2]) > 1e-6f)
                  ? atan2f(fwd[0], -fwd[2]) : 0.0f;

    if (out_yaw_rad)   *out_yaw_rad   = yaw;
    if (out_pitch_rad) *out_pitch_rad = cs_clampf(pitch, -1.53f, 1.53f);
    if (out_roll_deg) {
        float qyp[4], inv[4], qr[4];
        ed_camseq_quat_from_yaw_pitch(yaw, pitch, 0.0f, qyp);
        cs_q_conj(qyp, inv);
        cs_q_mul(inv, q, qr);
        if (qr[3] < 0.0f) { qr[2] = -qr[2]; qr[3] = -qr[3]; }
        *out_roll_deg = 2.0f * atan2f(qr[2], qr[3]) * CS_RAD2DEG;
    }
}

void ed_camseq_apply_to_cam(const EdCamSeqKey *k, EdCam *cam) {
    if (!k || !cam) return;
    float yaw = 0.0f, pitch = 0.0f;
    ed_camseq_quat_to_yaw_pitch(k->rot_q, &yaw, &pitch, NULL);
    float pos[4] = {
        cs_finite_or(k->pos[0], cam->pos[0]),
        cs_finite_or(k->pos[1], cam->pos[1]),
        cs_finite_or(k->pos[2], cam->pos[2]),
        1.0f
    };
    ed_gizmo_cam_set_pose(cam, pos, yaw, pitch);
    cam->fov_deg = cs_clampf(k->fov_deg, 15.0f, 130.0f);
    cam->focusing = 0u;
}

void ed_camseq_key_from_cam(const EdCam *cam, float time_s, EdCamSeqKey *out) {
    if (!out) return;
    memset(out, 0, sizeof(*out));
    out->time_s   = time_s < 0.0f || !isfinite(time_s) ? 0.0f : time_s;
    out->fov_deg  = cam ? cs_clampf(cam->fov_deg, 15.0f, 130.0f) : 60.0f;
    out->roll_deg = 0.0f;
    out->ease     = ED_EASE_SMOOTH;
    if (cam) {
        out->pos[0] = cs_finite_or(cam->pos[0], 0.0f);
        out->pos[1] = cs_finite_or(cam->pos[1], 8.0f);
        out->pos[2] = cs_finite_or(cam->pos[2], 12.0f);
        out->pos[3] = 1.0f;
        ed_camseq_quat_from_yaw_pitch(cam->yaw, cam->pitch, 0.0f, out->rot_q);
    } else {
        out->pos[0] = 0.0f; out->pos[1] = 8.0f; out->pos[2] = 12.0f; out->pos[3] = 1.0f;
        out->rot_q[0] = 0.0f; out->rot_q[1] = 0.0f; out->rot_q[2] = 0.0f; out->rot_q[3] = 1.0f;
    }
}

/* -------------------------------------------------------------------------- */
/* 1. Sequence Lifecycle, Keyframes & Evaluation                              */
/* -------------------------------------------------------------------------- */

static void cs_recompute_duration(EdCamSeq *seq) {
    if (!seq) return;
    if (seq->key_count == 0u) {
        if (seq->duration_s <= 0.0f) seq->duration_s = 10.0f;
        return;
    }
    float last_t = seq->keys[seq->key_count - 1u].time_s;
    if (last_t > seq->duration_s || seq->duration_s <= 0.0f) {
        seq->duration_s = last_t > 0.1f ? last_t : 1.0f;
    }
}

static void cs_sort_keys(EdCamSeq *seq) {
    if (!seq || seq->key_count <= 1u) return;
    /* Insertion sort keeping sidecar event_trigger strings & sel_key aligned. */
    for (uint32_t i = 1u; i < seq->key_count; ++i) {
        EdCamSeqKey key = seq->keys[i];
        char ev[CS_EVENT_CAP];
        memcpy(ev, g_cs.key_events[i], CS_EVENT_CAP);
        bool was_sel = (g_cs.sel_key == (int)i);
        uint32_t j = i;
        while (j > 0u && seq->keys[j - 1u].time_s > key.time_s) {
            seq->keys[j] = seq->keys[j - 1u];
            memcpy(g_cs.key_events[j], g_cs.key_events[j - 1u], CS_EVENT_CAP);
            if (g_cs.sel_key == (int)(j - 1u)) g_cs.sel_key = (int)j;
            --j;
        }
        seq->keys[j] = key;
        memcpy(g_cs.key_events[j], ev, CS_EVENT_CAP);
        if (was_sel) g_cs.sel_key = (int)j;
    }
}

static void cs_ensure_writable_default_mp4(void) {
    if (strcmp(g_cs.mp4_path, "build/trailer_1080p60.mp4") != 0) return;
    @autoreleasepool {
        if ([[NSBundle mainBundle].bundlePath hasSuffix:@".app"]) {
            NSString *desk = [NSHomeDirectory() stringByAppendingPathComponent:@"Desktop/trailer_1080p60.mp4"];
            if (desk.UTF8String) {
                snprintf(g_cs.mp4_path, sizeof(g_cs.mp4_path), "%s", desk.UTF8String);
            }
        }
    }
}

void ed_camseq_init(EdCamSeq *seq) {
    cs_ensure_writable_default_mp4();
    if (!seq) return;
    memset(seq, 0, sizeof(*seq));
    snprintf(seq->name, sizeof(seq->name), "trailer_main");
    seq->duration_s = 12.0f;
    seq->playhead_s = 0.0f;
    seq->fps        = CS_DEFAULT_FPS;
    seq->playing    = false;
    seq->loop       = false;
    memset(g_cs.key_events, 0, sizeof(g_cs.key_events));
    g_cs.sel_key = -1;
    g_cs.drag_key = -1;
    g_cs.fired_zero = false;
    g_cs.prev_playhead_s = 0.0f;
}

void ed_camseq_clear(EdCamSeq *seq) {
    if (!seq) return;
    seq->key_count  = 0u;
    seq->playhead_s = 0.0f;
    seq->playing    = false;
    memset(seq->keys, 0, sizeof(seq->keys));
    memset(g_cs.key_events, 0, sizeof(g_cs.key_events));
    g_cs.sel_key = -1;
    g_cs.drag_key = -1;
    g_cs.fired_zero = false;
}

int ed_camseq_add_key(EdCamSeq *seq, const EdCamSeqKey *k) {
    if (!seq || !k) return -1;
    EdCamSeqKey nk = *k;
    nk.time_s   = (!isfinite(nk.time_s) || nk.time_s < 0.0f) ? 0.0f : nk.time_s;
    nk.fov_deg  = cs_clampf(nk.fov_deg > 0.0f ? nk.fov_deg : 60.0f, 15.0f, 130.0f);
    nk.roll_deg = cs_clampf(nk.roll_deg, -180.0f, 180.0f);
    if (nk.ease >= ED_EASE_COUNT) nk.ease = ED_EASE_SMOOTH;
    nk.pos[0] = cs_finite_or(nk.pos[0], 0.0f);
    nk.pos[1] = cs_finite_or(nk.pos[1], 0.0f);
    nk.pos[2] = cs_finite_or(nk.pos[2], 0.0f);
    nk.pos[3] = 1.0f;
    cs_q_norm(nk.rot_q);

    /* Replace in place if a key already sits within 5 ms. */
    for (uint32_t i = 0u; i < seq->key_count; ++i) {
        if (fabsf(seq->keys[i].time_s - nk.time_s) < 0.005f) {
            seq->keys[i] = nk;
            cs_recompute_duration(seq);
            return (int)i;
        }
    }
    if (seq->key_count >= ED_MAX_CAMSEQ_KEYS) return -1;

    uint32_t ins = seq->key_count;
    for (uint32_t i = 0u; i < seq->key_count; ++i) {
        if (nk.time_s < seq->keys[i].time_s) { ins = i; break; }
    }
    for (uint32_t i = seq->key_count; i > ins; --i) {
        seq->keys[i] = seq->keys[i - 1u];
        memcpy(g_cs.key_events[i], g_cs.key_events[i - 1u], CS_EVENT_CAP);
    }
    seq->keys[ins] = nk;
    g_cs.key_events[ins][0] = '\0';
    seq->key_count++;
    cs_recompute_duration(seq);
    return (int)ins;
}

bool ed_camseq_remove_key(EdCamSeq *seq, uint32_t idx) {
    if (!seq || idx >= seq->key_count) return false;
    for (uint32_t i = idx; i + 1u < seq->key_count; ++i) {
        seq->keys[i] = seq->keys[i + 1u];
        memcpy(g_cs.key_events[i], g_cs.key_events[i + 1u], CS_EVENT_CAP);
    }
    seq->key_count--;
    memset(&seq->keys[seq->key_count], 0, sizeof(EdCamSeqKey));
    g_cs.key_events[seq->key_count][0] = '\0';
    if (g_cs.sel_key == (int)idx) g_cs.sel_key = -1;
    else if (g_cs.sel_key > (int)idx) g_cs.sel_key--;
    return true;
}

bool ed_camseq_eval(const EdCamSeq *seq, float t_s, EdCamSeqKey *out) {
    if (!seq || !out || seq->key_count == 0u) return false;
    const uint32_t n = seq->key_count;
    t_s = cs_finite_or(t_s, 0.0f);

    if (n == 1u) {
        *out = seq->keys[0];
        out->time_s = t_s;
        out->pos[3] = 1.0f;
        cs_q_norm(out->rot_q);
        return true;
    }

    float t_first = seq->keys[0].time_s;
    float t_last  = seq->keys[n - 1u].time_s;
    float span    = t_last - t_first;
    if (span <= 1e-6f) {
        *out = seq->keys[0];
        out->time_s = t_s;
        cs_q_norm(out->rot_q);
        return true;
    }

    float t = t_s;
    if (seq->loop && seq->duration_s > 1e-4f) {
        t = fmodf(t, seq->duration_s);
        if (t < 0.0f) t += seq->duration_s;
    }

    if (t <= t_first) {
        *out = seq->keys[0];
        out->time_s = t_s;
        out->pos[3] = 1.0f;
        cs_q_norm(out->rot_q);
        return true;
    }
    if (t >= t_last) {
        if (seq->loop && seq->duration_s > t_last + 1e-4f && n >= 2u) {
            /* Smooth wrap segment from last key back to key 0. */
            float seg = seq->duration_s - t_last;
            float u = cs_eval_ease(seq->keys[n - 1u].ease, (t - t_last) / seg);
            const EdCamSeqKey *k0 = &seq->keys[n >= 3u ? n - 2u : 0u];
            const EdCamSeqKey *k1 = &seq->keys[n - 1u];
            const EdCamSeqKey *k2 = &seq->keys[0];
            const EdCamSeqKey *k3 = &seq->keys[n >= 3u ? 1u : n - 1u];
            if (k1->ease == ED_EASE_STEP) { *out = *k1; out->time_s = t_s; return true; }
            cs_catmull_rom_centripetal(k0->pos, k1->pos, k2->pos, k3->pos, u, out->pos);
            cs_q_squad(k0->rot_q, k1->rot_q, k2->rot_q, k3->rot_q, u, out->rot_q);
            out->fov_deg  = cs_clampf(cs_catmull_rom_1d(k0->fov_deg, k1->fov_deg, k2->fov_deg, k3->fov_deg, u), 15.0f, 130.0f);
            out->roll_deg = cs_clampf(cs_catmull_rom_1d(k0->roll_deg, k1->roll_deg, k2->roll_deg, k3->roll_deg, u), -180.0f, 180.0f);
            out->ease     = k1->ease;
            out->time_s   = t_s;
            return true;
        }
        *out = seq->keys[n - 1u];
        out->time_s = t_s;
        out->pos[3] = 1.0f;
        cs_q_norm(out->rot_q);
        return true;
    }

    uint32_t i = 0u;
    while (i + 1u < n - 1u && seq->keys[i + 1u].time_s <= t) {
        ++i;
    }
    const EdCamSeqKey *k1 = &seq->keys[i];
    const EdCamSeqKey *k2 = &seq->keys[i + 1u];
    float seg = k2->time_s - k1->time_s;
    float raw_u = seg > 1e-6f ? (t - k1->time_s) / seg : 0.0f;

    if (k1->ease == ED_EASE_STEP) {
        *out = *k1;
        out->time_s = t_s;
        out->pos[3] = 1.0f;
        cs_q_norm(out->rot_q);
        return true;
    }

    float u = cs_eval_ease(k1->ease, raw_u);

    if (n == 2u) {
        for (int c = 0; c < 3; ++c) {
            out->pos[c] = k1->pos[c] + (k2->pos[c] - k1->pos[c]) * u;
        }
        out->pos[3] = 1.0f;
        cs_q_slerp(k1->rot_q, k2->rot_q, u, true, out->rot_q);
        out->fov_deg  = cs_clampf(k1->fov_deg + (k2->fov_deg - k1->fov_deg) * u, 15.0f, 130.0f);
        out->roll_deg = cs_clampf(k1->roll_deg + (k2->roll_deg - k1->roll_deg) * u, -180.0f, 180.0f);
        out->ease     = k1->ease;
        out->time_s   = t_s;
        return true;
    }

    float p0[4], p3[4], q0[4], q3[4];
    float f0, f3, r0, r3;

    if (i > 0u) {
        const EdCamSeqKey *k0 = &seq->keys[i - 1u];
        memcpy(p0, k0->pos, sizeof(p0));
        memcpy(q0, k0->rot_q, sizeof(q0));
        f0 = k0->fov_deg; r0 = k0->roll_deg;
    } else if (seq->loop) {
        const EdCamSeqKey *k0 = &seq->keys[n - 1u];
        memcpy(p0, k0->pos, sizeof(p0));
        memcpy(q0, k0->rot_q, sizeof(q0));
        f0 = k0->fov_deg; r0 = k0->roll_deg;
    } else {
        /* Reflected virtual start point for natural zero-curvature exit. */
        p0[0] = 2.0f * k1->pos[0] - k2->pos[0];
        p0[1] = 2.0f * k1->pos[1] - k2->pos[1];
        p0[2] = 2.0f * k1->pos[2] - k2->pos[2];
        p0[3] = 1.0f;
        memcpy(q0, k1->rot_q, sizeof(q0));
        f0 = k1->fov_deg; r0 = k1->roll_deg;
    }

    if (i + 2u < n) {
        const EdCamSeqKey *k3 = &seq->keys[i + 2u];
        memcpy(p3, k3->pos, sizeof(p3));
        memcpy(q3, k3->rot_q, sizeof(q3));
        f3 = k3->fov_deg; r3 = k3->roll_deg;
    } else if (seq->loop) {
        const EdCamSeqKey *k3 = &seq->keys[0];
        memcpy(p3, k3->pos, sizeof(p3));
        memcpy(q3, k3->rot_q, sizeof(q3));
        f3 = k3->fov_deg; r3 = k3->roll_deg;
    } else {
        p3[0] = 2.0f * k2->pos[0] - k1->pos[0];
        p3[1] = 2.0f * k2->pos[1] - k1->pos[1];
        p3[2] = 2.0f * k2->pos[2] - k1->pos[2];
        p3[3] = 1.0f;
        memcpy(q3, k2->rot_q, sizeof(q3));
        f3 = k2->fov_deg; r3 = k2->roll_deg;
    }

    cs_catmull_rom_centripetal(p0, k1->pos, k2->pos, p3, u, out->pos);
    cs_q_squad(q0, k1->rot_q, k2->rot_q, q3, u, out->rot_q);
    out->fov_deg  = cs_clampf(cs_catmull_rom_1d(f0, k1->fov_deg, k2->fov_deg, f3, u), 15.0f, 130.0f);
    out->roll_deg = cs_clampf(cs_catmull_rom_1d(r0, k1->roll_deg, k2->roll_deg, r3, u), -180.0f, 180.0f);
    out->ease     = k1->ease;
    out->time_s   = t_s;
    return true;
}

/* -------------------------------------------------------------------------- */
/* 2. Event Triggers & Playback Stepping                                      */
/* -------------------------------------------------------------------------- */

void ed_camseq_set_key_event(uint32_t idx, const char *event_trigger) {
    if (idx >= ED_MAX_CAMSEQ_KEYS) return;
    if (!event_trigger) { g_cs.key_events[idx][0] = '\0'; return; }
    snprintf(g_cs.key_events[idx], CS_EVENT_CAP, "%s", event_trigger);
}

const char *ed_camseq_get_key_event(uint32_t idx) {
    if (idx >= ED_MAX_CAMSEQ_KEYS) return "";
    return g_cs.key_events[idx];
}

void ed_camseq_set_event_callback(EdCamSeqEventFn fn, void *user) {
    g_cs.event_fn   = fn;
    g_cs.event_user = user;
}

int ed_camseq_get_selected_key(void) { return g_cs.sel_key; }
void ed_camseq_set_selected_key(int idx) { g_cs.sel_key = idx; }

void ed_camseq_set_default_paths(const char *seq_json_path, const char *mp4_out_path) {
    if (seq_json_path && seq_json_path[0]) {
        snprintf(g_cs.seq_path, sizeof(g_cs.seq_path), "%s", seq_json_path);
    }
    if (mp4_out_path && mp4_out_path[0]) {
        snprintf(g_cs.mp4_path, sizeof(g_cs.mp4_path), "%s", mp4_out_path);
    }
}

static void cs_fire_events_in_range(const EdCamSeq *seq, float t0, float t1, bool include_t0) {
    if (!seq || !g_cs.event_fn) return;
    for (uint32_t i = 0u; i < seq->key_count; ++i) {
        if (g_cs.key_events[i][0] == '\0') continue;
        float kt = seq->keys[i].time_s;
        bool hit = include_t0 ? (kt >= t0 && kt <= t1) : (kt > t0 && kt <= t1);
        if (hit) {
            g_cs.event_fn(g_cs.event_user, g_cs.key_events[i], i, kt);
        }
    }
}

void ed_camseq_step(EdCamSeq *seq, float dt, EdCam *cam) {
    if (!seq || !seq->playing) return;
    float dur = seq->duration_s > 0.05f ? seq->duration_s : 1.0f;
    float step = cs_clampf(dt, 0.0f, 0.5f);
    float prev = seq->playhead_s;
    float next = prev + step;
    bool inc0 = (!g_cs.fired_zero && prev <= 1e-4f);
    if (inc0) g_cs.fired_zero = true;

    if (next >= dur) {
        cs_fire_events_in_range(seq, prev, dur, inc0);
        if (seq->loop) {
            next = fmodf(next, dur);
            cs_fire_events_in_range(seq, 0.0f, next, true);
        } else {
            next = dur;
            seq->playing = false;
            g_cs.fired_zero = false;
        }
    } else {
        cs_fire_events_in_range(seq, prev, next, inc0);
    }

    seq->playhead_s = next;
    g_cs.prev_playhead_s = next;

    if (cam && g_cs.follow_cam && seq->key_count > 0u) {
        EdCamSeqKey k;
        if (ed_camseq_eval(seq, seq->playhead_s, &k)) {
            ed_camseq_apply_to_cam(&k, cam);
        }
    }
}

/* -------------------------------------------------------------------------- */
/* 3. `.camseq.json` Persistence                                              */
/* -------------------------------------------------------------------------- */

static bool cs_ensure_parent_dir(const char *path) {
    if (!path || !path[0]) return false;
    @autoreleasepool {
        NSString *ns = [NSString stringWithUTF8String:path];
        if (!ns) return false;
        NSString *dir = [ns stringByDeletingLastPathComponent];
        if (dir.length == 0) return true;
        NSError *err = nil;
        return [[NSFileManager defaultManager] createDirectoryAtPath:dir
                                         withIntermediateDirectories:YES
                                                          attributes:nil
                                                               error:&err];
    }
}

static uint32_t cs_parse_ease(id obj) {
    if ([obj isKindOfClass:[NSNumber class]]) {
        uint32_t v = (uint32_t)[(NSNumber *)obj unsignedIntValue];
        return v < ED_EASE_COUNT ? v : ED_EASE_SMOOTH;
    }
    if ([obj isKindOfClass:[NSString class]]) {
        NSString *s = [(NSString *)obj lowercaseString];
        if ([s isEqualToString:@"linear"])     return ED_EASE_LINEAR;
        if ([s isEqualToString:@"smooth"])     return ED_EASE_SMOOTH;
        if ([s isEqualToString:@"snappy"])     return ED_EASE_SNAPPY;
        if ([s hasPrefix:@"antic"])            return ED_EASE_ANTICIPATE;
        if ([s hasPrefix:@"over"])             return ED_EASE_OVERSHOOT;
        if ([s isEqualToString:@"bounce"])     return ED_EASE_BOUNCE;
        if ([s isEqualToString:@"step"])       return ED_EASE_STEP;
        if ([s isEqualToString:@"cut"])        return ED_EASE_STEP;
        if ([s isEqualToString:@"custom"])     return ED_EASE_CUSTOM;
    }
    return ED_EASE_SMOOTH;
}

bool ed_camseq_load(const char *json_path, EdCamSeq *out) {
    if (!json_path || !json_path[0] || !out) return false;
    @autoreleasepool {
        uint8_t *bytes = NULL;
        size_t len = 0;
        NSData *data = nil;
        if (ed_persist_read_file(json_path, &bytes, &len) && bytes && len > 0) {
            data = [NSData dataWithBytes:bytes length:len];
            free(bytes);
        } else {
            if (bytes) free(bytes);
            NSString *ns = [NSString stringWithUTF8String:json_path];
            data = ns ? [NSData dataWithContentsOfFile:ns] : nil;
        }
        if (!data) return false;

        NSError *err = nil;
        id root = [NSJSONSerialization JSONObjectWithData:data options:0 error:&err];
        if (![root isKindOfClass:[NSDictionary class]]) return false;
        NSDictionary *dict = (NSDictionary *)root;

        EdCamSeq tmp;
        ed_camseq_init(&tmp);

        id nameObj = dict[@"name"];
        if ([nameObj isKindOfClass:[NSString class]]) {
            snprintf(tmp.name, sizeof(tmp.name), "%s", [(NSString *)nameObj UTF8String]);
        }
        id durObj = dict[@"duration_s"] ?: dict[@"duration"];
        if ([durObj isKindOfClass:[NSNumber class]]) {
            tmp.duration_s = cs_clampf([durObj floatValue], 0.1f, 3600.0f);
        }
        id fpsObj = dict[@"fps"];
        if ([fpsObj isKindOfClass:[NSNumber class]]) {
            tmp.fps = cs_clampf([fpsObj floatValue], 1.0f, 240.0f);
        }
        id loopObj = dict[@"loop"];
        if ([loopObj isKindOfClass:[NSNumber class]]) {
            tmp.loop = [loopObj boolValue];
        }

        NSArray *keys = [dict[@"keys"] isKindOfClass:[NSArray class]] ? dict[@"keys"] : nil;
        if (!keys && [dict[@"keyframes"] isKindOfClass:[NSArray class]]) {
            keys = dict[@"keyframes"];
        }
        for (id item in keys) {
            if (![item isKindOfClass:[NSDictionary class]]) continue;
            if (tmp.key_count >= ED_MAX_CAMSEQ_KEYS) break;
            NSDictionary *kd = (NSDictionary *)item;

            EdCamSeqKey k;
            memset(&k, 0, sizeof(k));
            id tObj = kd[@"time_s"] ?: kd[@"time"];
            k.time_s = [tObj isKindOfClass:[NSNumber class]] ? [tObj floatValue] : 0.0f;
            id fObj = kd[@"fov_deg"] ?: kd[@"fov"];
            k.fov_deg = [fObj isKindOfClass:[NSNumber class]] ? [fObj floatValue] : 60.0f;
            id rObj = kd[@"roll_deg"] ?: kd[@"roll"];
            k.roll_deg = [rObj isKindOfClass:[NSNumber class]] ? [rObj floatValue] : 0.0f;
            k.ease = cs_parse_ease(kd[@"ease"]);

            NSArray *pa = [kd[@"pos"] isKindOfClass:[NSArray class]] ? kd[@"pos"] : nil;
            if (pa && pa.count >= 3u) {
                k.pos[0] = [pa[0] floatValue];
                k.pos[1] = [pa[1] floatValue];
                k.pos[2] = [pa[2] floatValue];
            } else {
                k.pos[0] = [kd[@"x"] floatValue];
                k.pos[1] = [kd[@"y"] floatValue];
                k.pos[2] = [kd[@"z"] floatValue];
            }
            k.pos[3] = 1.0f;

            NSArray *qa = [kd[@"rot_q"] isKindOfClass:[NSArray class]] ? kd[@"rot_q"] : nil;
            if (qa && qa.count >= 4u) {
                k.rot_q[0] = [qa[0] floatValue];
                k.rot_q[1] = [qa[1] floatValue];
                k.rot_q[2] = [qa[2] floatValue];
                k.rot_q[3] = [qa[3] floatValue];
                cs_q_norm(k.rot_q);
            } else {
                float yaw = 0.0f, pitch = 0.0f;
                if ([kd[@"yaw"] isKindOfClass:[NSNumber class]]) {
                    yaw = [kd[@"yaw"] floatValue];
                } else if ([kd[@"yaw_deg"] isKindOfClass:[NSNumber class]]) {
                    yaw = [kd[@"yaw_deg"] floatValue] * CS_DEG2RAD;
                }
                if ([kd[@"pitch"] isKindOfClass:[NSNumber class]]) {
                    pitch = [kd[@"pitch"] floatValue];
                } else if ([kd[@"pitch_deg"] isKindOfClass:[NSNumber class]]) {
                    pitch = [kd[@"pitch_deg"] floatValue] * CS_DEG2RAD;
                }
                ed_camseq_quat_from_yaw_pitch(yaw, pitch, k.roll_deg, k.rot_q);
            }

            int idx = ed_camseq_add_key(&tmp, &k);
            if (idx >= 0) {
                id evObj = kd[@"event_trigger"] ?: kd[@"event"];
                if ([evObj isKindOfClass:[NSString class]]) {
                    ed_camseq_set_key_event((uint32_t)idx, [(NSString *)evObj UTF8String]);
                }
            }
        }

        cs_recompute_duration(&tmp);
        *out = tmp;
        g_cs.sel_key = out->key_count > 0u ? 0 : -1;
        return true;
    }
}

bool ed_camseq_save(const char *json_path, const EdCamSeq *seq, bool full_fsync) {
    if (!json_path || !json_path[0] || !seq) return false;
    @autoreleasepool {
        if (!cs_ensure_parent_dir(json_path)) return false;

        NSMutableArray *keysArr = [NSMutableArray arrayWithCapacity:seq->key_count];
        for (uint32_t i = 0u; i < seq->key_count && i < ED_MAX_CAMSEQ_KEYS; ++i) {
            const EdCamSeqKey *k = &seq->keys[i];
            float q[4] = { k->rot_q[0], k->rot_q[1], k->rot_q[2], k->rot_q[3] };
            cs_q_norm(q);
            float yaw = 0.0f, pitch = 0.0f, roll = 0.0f;
            ed_camseq_quat_to_yaw_pitch(q, &yaw, &pitch, &roll);
            (void)roll;

            float t   = cs_finite_or(k->time_s, 0.0f);
            float fov = cs_clampf(k->fov_deg, 15.0f, 130.0f);
            float rdg = cs_clampf(k->roll_deg, -180.0f, 180.0f);
            uint32_t ease = k->ease < ED_EASE_COUNT ? k->ease : ED_EASE_SMOOTH;
            NSString *ev = [NSString stringWithUTF8String:g_cs.key_events[i]] ?: @"";

            NSDictionary *kd = @{
                @"time":          @(t),
                @"time_s":        @(t),
                @"pos":           @[ @(cs_finite_or(k->pos[0], 0.0f)),
                                     @(cs_finite_or(k->pos[1], 0.0f)),
                                     @(cs_finite_or(k->pos[2], 0.0f)) ],
                @"yaw":           @(cs_finite_or(yaw, 0.0f)),
                @"pitch":         @(cs_finite_or(pitch, 0.0f)),
                @"rot_q":         @[ @(q[0]), @(q[1]), @(q[2]), @(q[3]) ],
                @"fov":           @(fov),
                @"fov_deg":       @(fov),
                @"roll_deg":      @(rdg),
                @"ease":          @(ease),
                @"event_trigger": ev
            };
            [keysArr addObject:kd];
        }

        NSString *nm = [NSString stringWithUTF8String:seq->name] ?: @"trailer_main";
        NSDictionary *root = @{
            @"schema":     @1,
            @"name":       nm,
            @"duration_s": @(cs_clampf(seq->duration_s, 0.1f, 3600.0f)),
            @"fps":        @(cs_clampf(seq->fps > 0.0f ? seq->fps : CS_DEFAULT_FPS, 1.0f, 240.0f)),
            @"loop":       @(seq->loop),
            @"keys":       keysArr
        };

        NSError *err = nil;
        NSJSONWritingOptions opts = NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys;
        NSData *data = [NSJSONSerialization dataWithJSONObject:root options:opts error:&err];
        if (!data) return false;

        char ebuf[256] = {0};
        return ed_persist_write_atomic(json_path, data.bytes, data.length,
                                       full_fsync, NULL, ebuf, sizeof(ebuf));
    }
}

/* -------------------------------------------------------------------------- */
/* 4. Synced Offline 48 kHz WAV Writer (16-bit Signed PCM, Little-Endian)     */
/* -------------------------------------------------------------------------- */

static void cs_put_u16_le(uint8_t *p, uint16_t v) {
    p[0] = (uint8_t)(v & 0xFFu);
    p[1] = (uint8_t)((v >> 8u) & 0xFFu);
}

static void cs_put_u32_le(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v & 0xFFu);
    p[1] = (uint8_t)((v >> 8u) & 0xFFu);
    p[2] = (uint8_t)((v >> 16u) & 0xFFu);
    p[3] = (uint8_t)((v >> 24u) & 0xFFu);
}

static bool cs_wav_write_header(FILE *fp, uint32_t sr, uint16_t ch, uint32_t data_bytes) {
    uint8_t h[44];
    const uint16_t bits = 16u;
    const uint16_t block_align = (uint16_t)(ch * (bits / 8u));
    const uint32_t byte_rate = sr * (uint32_t)block_align;
    memcpy(h + 0, "RIFF", 4);
    cs_put_u32_le(h + 4, 36u + data_bytes);
    memcpy(h + 8, "WAVE", 4);
    memcpy(h + 12, "fmt ", 4);
    cs_put_u32_le(h + 16, 16u);          /* PCM chunk size */
    cs_put_u16_le(h + 20, 1u);           /* WAVE_FORMAT_PCM */
    cs_put_u16_le(h + 22, ch);
    cs_put_u32_le(h + 24, sr);
    cs_put_u32_le(h + 28, byte_rate);
    cs_put_u16_le(h + 32, block_align);
    cs_put_u16_le(h + 34, bits);
    memcpy(h + 36, "data", 4);
    cs_put_u32_le(h + 40, data_bytes);
    return fwrite(h, 1, sizeof(h), fp) == sizeof(h);
}

bool ed_camseq_wav_begin(const char *wav_path, uint32_t sample_rate, uint16_t channels) {
    if (!wav_path || !wav_path[0]) return false;
    if (g_wav.fp) ed_camseq_wav_end();
    if (!cs_ensure_parent_dir(wav_path)) return false;

    uint32_t sr = sample_rate > 0u ? sample_rate : CS_WAV_SR;
    uint16_t ch = (channels == 1u || channels == 2u) ? channels : CS_WAV_CH;

    snprintf(g_wav.path, sizeof(g_wav.path), "%s", wav_path);
    snprintf(g_wav.tmp_path, sizeof(g_wav.tmp_path), "%s.tmp.%d", wav_path, (int)getpid());
    FILE *fp = fopen(g_wav.tmp_path, "wb");
    if (!fp) return false;
    if (!cs_wav_write_header(fp, sr, ch, 0u)) {
        fclose(fp);
        unlink(g_wav.tmp_path);
        return false;
    }
    g_wav.fp = fp;
    g_wav.sample_rate = sr;
    g_wav.channels = ch;
    g_wav.data_bytes = 0u;
    g_wav.frames_written = 0u;
    return true;
}

bool ed_camseq_wav_write_f32(const float *interleaved, uint32_t frames) {
    if (!g_wav.fp || !interleaved || frames == 0u) return false;
    const size_t total_samples = (size_t)frames * (size_t)g_wav.channels;
    int16_t buf[1024];
    size_t idx = 0u;
    while (idx < total_samples) {
        size_t chunk = total_samples - idx;
        if (chunk > 1024u) chunk = 1024u;
        for (size_t i = 0u; i < chunk; ++i) {
            float s = cs_clampf(interleaved[idx + i], -1.0f, 1.0f);
            int32_t q = (int32_t)lrintf(s * 32767.0f);
            if (q < -32768) q = -32768;
            if (q >  32767) q =  32767;
            buf[i] = (int16_t)q;
        }
        if (fwrite(buf, sizeof(int16_t), chunk, g_wav.fp) != chunk) return false;
        g_wav.data_bytes += (uint64_t)(chunk * sizeof(int16_t));
        idx += chunk;
    }
    g_wav.frames_written += frames;
    return true;
}

bool ed_camseq_wav_end(void) {
    if (!g_wav.fp) return false;
    uint32_t clamped = g_wav.data_bytes > 0xFFFFFFD0ULL
                       ? 0xFFFFFFD0u : (uint32_t)g_wav.data_bytes;
    bool ok = (fseek(g_wav.fp, 0, SEEK_SET) == 0)
           && cs_wav_write_header(g_wav.fp, g_wav.sample_rate, g_wav.channels, clamped)
           && (fflush(g_wav.fp) == 0);
    fclose(g_wav.fp);
    g_wav.fp = NULL;
    if (ok) {
        if (rename(g_wav.tmp_path, g_wav.path) != 0) {
            unlink(g_wav.tmp_path);
            ok = false;
        }
    } else {
        unlink(g_wav.tmp_path);
    }
    return ok;
}

void ed_camseq_set_audio_hook(EdCamSeqAudioRenderFn fn, void *user,
                              const char *wav_path_or_null) {
    g_rec.audio_fn   = fn;
    g_rec.audio_user = user;
    if (wav_path_or_null && wav_path_or_null[0]) {
        snprintf(g_rec.audio_wav_override, sizeof(g_rec.audio_wav_override),
                 "%s", wav_path_or_null);
    } else {
        g_rec.audio_wav_override[0] = '\0';
    }
}

bool ed_camseq_record_audio_f32(const float *interleaved_lr, uint32_t frames) {
    if (!g_wav.fp) return false;
    return ed_camseq_wav_write_f32(interleaved_lr, frames);
}

void ed_camseq_set_record_options(uint32_t codec, uint32_t backend,
                                  uint32_t bitrate_mbps, bool auto_mux_wav) {
    g_cs.opt_codec        = codec <= ED_CAMSEQ_CODEC_H264 ? codec : ED_CAMSEQ_CODEC_HEVC;
    g_cs.opt_backend      = backend <= ED_CAMSEQ_BACKEND_FFMPEG ? backend : ED_CAMSEQ_BACKEND_AUTO;
    g_cs.opt_bitrate_mbps = bitrate_mbps > 200u ? 200u : bitrate_mbps;
    g_cs.opt_auto_mux_wav = auto_mux_wav;
}

/* -------------------------------------------------------------------------- */
/* 5. Deterministic MP4 Recorder (AVAssetWriter HEVC/H.264 + ffmpeg Fallback) */
/* -------------------------------------------------------------------------- */

static const char *cs_find_ffmpeg(void) {
    static const char *const cands[] = {
        "/opt/homebrew/bin/ffmpeg",
        "/usr/local/bin/ffmpeg",
        "/usr/bin/ffmpeg"
    };
    for (size_t i = 0; i < sizeof(cands) / sizeof(cands[0]); ++i) {
        if (access(cands[i], X_OK) == 0) return cands[i];
    }
    return NULL;
}

static bool cs_begin_avf(const char *tmp_path, uint32_t w, uint32_t h,
                         uint32_t codec, uint32_t bitrate_bps) {
    @autoreleasepool {
        NSString *nsPath = [NSString stringWithUTF8String:tmp_path];
        if (!nsPath) return false;
        [[NSFileManager defaultManager] removeItemAtPath:nsPath error:nil];
        NSURL *url = [NSURL fileURLWithPath:nsPath];

        NSError *err = nil;
        AVAssetWriter *writer = [[AVAssetWriter alloc] initWithURL:url
                                                          fileType:AVFileTypeMPEG4
                                                             error:&err];
        if (!writer || err) {
            cs_set_err(err.localizedDescription.UTF8String ?: "AVAssetWriter init failed");
            return false;
        }
        writer.shouldOptimizeForNetworkUse = YES;

        AVVideoCodecType try_codecs[2] = {
            (codec == ED_CAMSEQ_CODEC_H264) ? AVVideoCodecTypeH264 : AVVideoCodecTypeHEVC,
            (codec == ED_CAMSEQ_CODEC_H264) ? AVVideoCodecTypeHEVC : AVVideoCodecTypeH264
        };

        NSDictionary *chosen = nil;
        for (int i = 0; i < 2; ++i) {
            AVVideoCodecType ct = try_codecs[i];
            NSMutableDictionary *comp = [NSMutableDictionary dictionaryWithDictionary:@{
                AVVideoAverageBitRateKey: @(bitrate_bps),
                AVVideoExpectedSourceFrameRateKey: @((int)lrintf(g_rec.fps)),
                AVVideoMaxKeyFrameIntervalKey: @((int)lrintf(g_rec.fps * 2.0f)),
                AVVideoAllowFrameReorderingKey: @NO
            }];
            if ([ct isEqualToString:AVVideoCodecTypeH264]) {
                comp[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel;
            }
            NSDictionary *settings = @{
                AVVideoCodecKey: ct,
                AVVideoWidthKey: @(w),
                AVVideoHeightKey: @(h),
                AVVideoCompressionPropertiesKey: comp,
                AVVideoColorPropertiesKey: @{
                    AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                    AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
                }
            };
            if ([writer canApplyOutputSettings:settings forMediaType:AVMediaTypeVideo]) {
                chosen = settings;
                break;
            }
        }
        if (!chosen) {
            cs_set_err("AVAssetWriter supports neither HEVC nor H.264");
            return false;
        }

        AVAssetWriterInput *input =
            [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo
                                               outputSettings:chosen];
        /* Deterministic offline recording: never drop frames on backpressure. */
        input.expectsMediaDataInRealTime = NO;
        if (![writer canAddInput:input]) {
            cs_set_err("AVAssetWriter cannot add video input");
            return false;
        }
        [writer addInput:input];

        NSDictionary *pbAttrs = @{
            (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
            (id)kCVPixelBufferWidthKey: @(w),
            (id)kCVPixelBufferHeightKey: @(h),
            (id)kCVPixelBufferIOSurfacePropertiesKey: @{}
        };
        AVAssetWriterInputPixelBufferAdaptor *adaptor =
            [AVAssetWriterInputPixelBufferAdaptor
                assetWriterInputPixelBufferAdaptorWithAssetWriterInput:input
                                           sourcePixelBufferAttributes:pbAttrs];

        if (![writer startWriting]) {
            cs_set_err(writer.error.localizedDescription.UTF8String ?: "startWriting failed");
            return false;
        }
        [writer startSessionAtSourceTime:kCMTimeZero];

        g_av_writer  = writer;
        g_av_input   = input;
        g_av_adaptor = adaptor;
        return true;
    }
}

static bool cs_begin_ffmpeg(const char *tmp_path, uint32_t w, uint32_t h,
                            float fps, uint32_t codec, uint32_t bitrate_mbps) {
    const char *ff = cs_find_ffmpeg();
    if (!ff) {
        cs_set_err("ffmpeg binary not found");
        return false;
    }
    int pfd[2] = { -1, -1 };
    if (pipe(pfd) != 0) {
        cs_set_err("pipe() failed for ffmpeg");
        return false;
    }

    char size_s[32], fps_s[32], br_s[32];
    snprintf(size_s, sizeof(size_s), "%ux%u", w, h);
    snprintf(fps_s, sizeof(fps_s), "%.3f", fps);
    snprintf(br_s, sizeof(br_s), "%uM", bitrate_mbps > 0u ? bitrate_mbps : 24u);

    const char *vcodec = (codec == ED_CAMSEQ_CODEC_HEVC) ? "hevc_videotoolbox" : "libx264";
    const char *vtag   = (codec == ED_CAMSEQ_CODEC_HEVC) ? "hvc1" : "avc1";

    posix_spawn_file_actions_t fa;
    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_adddup2(&fa, pfd[0], STDIN_FILENO);
    posix_spawn_file_actions_addclose(&fa, pfd[0]);
    posix_spawn_file_actions_addclose(&fa, pfd[1]);
    posix_spawn_file_actions_addopen(&fa, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addopen(&fa, STDERR_FILENO, "/dev/null", O_WRONLY, 0);

    char *argv[] = {
        (char *)ff,
        (char *)"-y",
        (char *)"-loglevel", (char *)"error",
        (char *)"-f", (char *)"rawvideo",
        (char *)"-pix_fmt", (char *)"bgra",
        (char *)"-s", size_s,
        (char *)"-r", fps_s,
        (char *)"-i", (char *)"-",
        (char *)"-c:v", (char *)vcodec,
        (char *)"-b:v", br_s,
        (char *)"-pix_fmt", (char *)"yuv420p",
        (char *)"-tag:v", (char *)vtag,
        (char *)"-movflags", (char *)"+faststart",
        (char *)tmp_path,
        NULL
    };

    pid_t pid = -1;
    int rc = posix_spawn(&pid, ff, &fa, NULL, argv, environ);
    posix_spawn_file_actions_destroy(&fa);
    close(pfd[0]);
    if (rc != 0) {
        close(pfd[1]);
        cs_set_err("posix_spawn(ffmpeg) failed");
        return false;
    }

    /* Prevent SIGPIPE crashing the editor if ffmpeg exits early. */
    signal(SIGPIPE, SIG_IGN);
    g_rec.ff_stdin_fd = pfd[1];
    g_rec.ff_pid      = pid;
    return true;
}

static bool cs_write_all(int fd, const uint8_t *buf, size_t len) {
    size_t off = 0u;
    while (off < len) {
        ssize_t n = write(fd, buf + off, len - off);
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (n == 0) return false;
        off += (size_t)n;
    }
    return true;
}

static bool cs_mux_wav_into_mp4(const char *mp4_path, const char *wav_path) {
    const char *ff = cs_find_ffmpeg();
    if (!ff || !mp4_path[0] || !wav_path[0]) return false;
    char mux_tmp[CS_PATH_CAP];
    snprintf(mux_tmp, sizeof(mux_tmp), "%s.mux.%d.mp4", mp4_path, (int)getpid());

    posix_spawn_file_actions_t fa;
    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_addopen(&fa, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_addopen(&fa, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addopen(&fa, STDERR_FILENO, "/dev/null", O_WRONLY, 0);

    char *argv[] = {
        (char *)ff,
        (char *)"-y",
        (char *)"-loglevel", (char *)"error",
        (char *)"-i", (char *)mp4_path,
        (char *)"-i", (char *)wav_path,
        (char *)"-c:v", (char *)"copy",
        (char *)"-c:a", (char *)"aac",
        (char *)"-b:a", (char *)"256k",
        (char *)"-ar", (char *)"48000",
        (char *)"-shortest",
        (char *)"-movflags", (char *)"+faststart",
        mux_tmp,
        NULL
    };
    pid_t pid = -1;
    int rc = posix_spawn(&pid, ff, &fa, NULL, argv, environ);
    posix_spawn_file_actions_destroy(&fa);
    if (rc != 0) return false;
    int status = 0;
    while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
    if (WIFEXITED(status) && WEXITSTATUS(status) == 0) {
        if (rename(mux_tmp, mp4_path) == 0) return true;
    }
    unlink(mux_tmp);
    return false;
}

static void cs_derive_wav_path(const char *mp4_path, char *out, size_t cap) {
    snprintf(out, cap, "%s", mp4_path);
    char *dot = strrchr(out, '.');
    char *slash = strrchr(out, '/');
    if (dot && (!slash || dot > slash)) {
        *dot = '\0';
    }
    size_t n = strlen(out);
    if (n + 5u < cap) {
        memcpy(out + n, ".wav", 5u);
    }
}

bool ed_camseq_record_begin(const char *mp4_path, uint32_t w_px, uint32_t h_px, float fps) {
    if (g_rec.active) ed_camseq_record_end();
    cs_set_err(NULL);

    if (!mp4_path || !mp4_path[0]) {
        cs_set_err("empty mp4_path");
        return false;
    }
    if (!cs_ensure_parent_dir(mp4_path)) {
        cs_set_err("failed to create output directory");
        return false;
    }

    uint32_t w = w_px > 0u ? (w_px & ~1u) : CS_DEFAULT_W;
    uint32_t h = h_px > 0u ? (h_px & ~1u) : CS_DEFAULT_H;
    if (w < 16u || h < 16u) {
        cs_set_err("invalid video dimensions");
        return false;
    }
    float f = (isfinite(fps) && fps >= 1.0f && fps <= 240.0f) ? fps : CS_DEFAULT_FPS;

    uint32_t codec   = g_cs.opt_codec;
    uint32_t backend = g_cs.opt_backend;
    const char *env_rec = getenv("BOW_CAMSEQ_RECORDER");
    if (env_rec) {
        if (strcmp(env_rec, "ffmpeg") == 0) backend = ED_CAMSEQ_BACKEND_FFMPEG;
        else if (strcmp(env_rec, "avf") == 0) backend = ED_CAMSEQ_BACKEND_AVF;
    }
    const char *env_codec = getenv("BOW_CAMSEQ_CODEC");
    if (env_codec) {
        if (strcmp(env_codec, "h264") == 0) codec = ED_CAMSEQ_CODEC_H264;
        else if (strcmp(env_codec, "hevc") == 0) codec = ED_CAMSEQ_CODEC_HEVC;
    }

    uint32_t mbps = g_cs.opt_bitrate_mbps;
    if (mbps == 0u) mbps = (codec == ED_CAMSEQ_CODEC_HEVC) ? 24u : 32u;
    uint32_t bps = mbps * 1000u * 1000u;

    g_rec.w_px = w;
    g_rec.h_px = h;
    g_rec.fps  = f;
    float f_round = roundf(f);
    if (fabsf(f - f_round) < 1e-3f) {
        g_rec.timescale = (int32_t)f_round;
        g_rec.frame_dur = 1;
    } else {
        g_rec.timescale = (int32_t)llround((double)f * 1000.0);
        g_rec.frame_dur = 1000;
    }
    g_rec.frames_written       = 0u;
    g_rec.audio_frames_emitted = 0u;
    g_rec.using_ffmpeg         = false;
    g_rec.owns_wav             = false;
    g_rec.ff_stdin_fd          = -1;
    g_rec.ff_pid               = -1;
    snprintf(g_rec.final_path, sizeof(g_rec.final_path), "%s", mp4_path);
    snprintf(g_rec.tmp_path, sizeof(g_rec.tmp_path), "%s.tmp.%d.mp4", mp4_path, (int)getpid());

    bool ok = false;
    if (backend == ED_CAMSEQ_BACKEND_FFMPEG) {
        ok = cs_begin_ffmpeg(g_rec.tmp_path, w, h, f, codec, mbps);
        g_rec.using_ffmpeg = ok;
    } else if (backend == ED_CAMSEQ_BACKEND_AVF) {
        ok = cs_begin_avf(g_rec.tmp_path, w, h, codec, bps);
    } else {
        ok = cs_begin_avf(g_rec.tmp_path, w, h, codec, bps);
        if (!ok) {
            ok = cs_begin_ffmpeg(g_rec.tmp_path, w, h, f, codec, mbps);
            g_rec.using_ffmpeg = ok;
        }
    }
    if (!ok) return false;

    /* Open synced offline 48 kHz WAV if an audio hook or explicit path is set. */
    if ((g_rec.audio_fn || g_rec.audio_wav_override[0]) && !g_wav.fp) {
        char wp[CS_PATH_CAP];
        if (g_rec.audio_wav_override[0]) {
            snprintf(wp, sizeof(wp), "%s", g_rec.audio_wav_override);
        } else {
            cs_derive_wav_path(mp4_path, wp, sizeof(wp));
        }
        if (ed_camseq_wav_begin(wp, CS_WAV_SR, CS_WAV_CH)) {
            g_rec.owns_wav = true;
        }
    }

    g_rec.active = true;
    return true;
}

static void cs_pump_synced_audio(uint64_t frame_idx) {
    if (!g_rec.audio_fn || !g_wav.fp) return;
    /* Exact sample-accurate Bresenham boundary: at 60 fps / 48 kHz => 800/frame. */
    double target_d = ((double)(frame_idx + 1u) * (double)CS_WAV_SR) / (double)g_rec.fps;
    uint64_t target = (uint64_t)llround(target_d);
    if (target <= g_rec.audio_frames_emitted) return;
    uint32_t need = (uint32_t)(target - g_rec.audio_frames_emitted);
    if (need > CS_WAV_SR * 2u) need = CS_WAV_SR * 2u;

    uint32_t samples = need * CS_WAV_CH;
    if (samples > g_rec.audio_scratch_cap) {
        float *nb = (float *)realloc(g_rec.audio_scratch, (size_t)samples * sizeof(float));
        if (!nb) return;
        g_rec.audio_scratch = nb;
        g_rec.audio_scratch_cap = samples;
    }
    memset(g_rec.audio_scratch, 0, (size_t)samples * sizeof(float));
    g_rec.audio_fn(g_rec.audio_user, g_rec.audio_scratch, need, CS_WAV_SR, frame_idx);
    ed_camseq_wav_write_f32(g_rec.audio_scratch, need);
    g_rec.audio_frames_emitted += need;
}

bool ed_camseq_record_frame_bgra(const void *bgra_bytes, size_t bytes_per_row,
                                 uint64_t frame_idx) {
    if (!g_rec.active || !bgra_bytes) return false;
    const size_t row_bytes = (size_t)g_rec.w_px * 4u;
    if (bytes_per_row < row_bytes) {
        cs_set_err("bytes_per_row smaller than width * 4");
        return false;
    }

    const uint8_t *src = (const uint8_t *)bgra_bytes;

    if (g_rec.using_ffmpeg) {
        if (bytes_per_row == row_bytes) {
            if (!cs_write_all(g_rec.ff_stdin_fd, src, row_bytes * (size_t)g_rec.h_px)) {
                cs_set_err("ffmpeg pipe write failed");
                return false;
            }
        } else {
            for (uint32_t y = 0u; y < g_rec.h_px; ++y) {
                if (!cs_write_all(g_rec.ff_stdin_fd, src + (size_t)y * bytes_per_row, row_bytes)) {
                    cs_set_err("ffmpeg pipe row write failed");
                    return false;
                }
            }
        }
        cs_pump_synced_audio(frame_idx);
        g_rec.frames_written++;
        return true;
    }

    @autoreleasepool {
        if (!g_av_writer || !g_av_input || !g_av_adaptor) return false;
        /* Bounded backpressure wait (up to 5 s) so offline frames are never dropped. */
        int waits = 0;
        while (!g_av_input.readyForMoreMediaData) {
            if (g_av_writer.status != AVAssetWriterStatusWriting) {
                cs_set_err(g_av_writer.error.localizedDescription.UTF8String ?: "writer aborted");
                return false;
            }
            if (++waits > 10000) {
                cs_set_err("AVAssetWriterInput backpressure timeout");
                return false;
            }
            usleep(500);
        }

        CVPixelBufferRef pb = NULL;
        CVReturn cvr = kCVReturnError;
        CVPixelBufferPoolRef pool = g_av_adaptor.pixelBufferPool;
        if (pool) {
            cvr = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pb);
        } else {
            cvr = CVPixelBufferCreate(kCFAllocatorDefault, g_rec.w_px, g_rec.h_px,
                                      kCVPixelFormatType_32BGRA, NULL, &pb);
        }
        if (cvr != kCVReturnSuccess || !pb) {
            cs_set_err("CVPixelBuffer allocation failed");
            return false;
        }

        CVPixelBufferLockBaseAddress(pb, 0);
        uint8_t *dst = (uint8_t *)CVPixelBufferGetBaseAddress(pb);
        size_t dst_bpr = CVPixelBufferGetBytesPerRow(pb);
        if (dst_bpr == row_bytes && bytes_per_row == row_bytes) {
            memcpy(dst, src, row_bytes * (size_t)g_rec.h_px);
        } else {
            for (uint32_t y = 0u; y < g_rec.h_px; ++y) {
                memcpy(dst + (size_t)y * dst_bpr, src + (size_t)y * bytes_per_row, row_bytes);
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, 0);

        CMTime pts = CMTimeMake((int64_t)frame_idx * g_rec.frame_dur, g_rec.timescale);
        BOOL appended = [g_av_adaptor appendPixelBuffer:pb withPresentationTime:pts];
        CVPixelBufferRelease(pb);
        if (!appended) {
            cs_set_err(g_av_writer.error.localizedDescription.UTF8String ?: "appendPixelBuffer failed");
            return false;
        }

        cs_pump_synced_audio(frame_idx);
        g_rec.frames_written++;
        return true;
    }
}

bool ed_camseq_record_end(void) {
    if (!g_rec.active) return false;
    bool ok = true;

    if (g_rec.using_ffmpeg) {
        if (g_rec.ff_stdin_fd >= 0) {
            close(g_rec.ff_stdin_fd);
            g_rec.ff_stdin_fd = -1;
        }
        if (g_rec.ff_pid > 0) {
            int status = 0;
            while (waitpid(g_rec.ff_pid, &status, 0) < 0 && errno == EINTR) {}
            g_rec.ff_pid = -1;
            if (!(WIFEXITED(status) && WEXITSTATUS(status) == 0)) {
                cs_set_err("ffmpeg exited with non-zero status");
                ok = false;
            }
        }
    } else {
        @autoreleasepool {
            if (g_av_input && g_av_writer &&
                g_av_writer.status == AVAssetWriterStatusWriting) {
                [g_av_input markAsFinished];
                dispatch_semaphore_t sem = dispatch_semaphore_create(0);
                [g_av_writer finishWritingWithCompletionHandler:^{
                    dispatch_semaphore_signal(sem);
                }];
                dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
                if (g_av_writer.status != AVAssetWriterStatusCompleted) {
                    cs_set_err(g_av_writer.error.localizedDescription.UTF8String ?: "finishWriting failed");
                    ok = false;
                }
            } else {
                ok = false;
            }
            g_av_adaptor = nil;
            g_av_input   = nil;
            g_av_writer  = nil;
        }
    }

    if (ok) {
        if (rename(g_rec.tmp_path, g_rec.final_path) != 0) {
            cs_set_err("rename tmp mp4 -> final failed");
            unlink(g_rec.tmp_path);
            ok = false;
        }
    } else {
        unlink(g_rec.tmp_path);
    }

    bool wav_ok = false;
    if (g_rec.owns_wav) {
        wav_ok = ed_camseq_wav_end();
        g_rec.owns_wav = false;
    }

    const char *env_mux = getenv("BOW_CAMSEQ_MUX_AUDIO");
    bool do_mux = g_cs.opt_auto_mux_wav || (env_mux && strcmp(env_mux, "1") == 0);
    if (ok && wav_ok && do_mux && g_wav.path[0]) {
        (void)cs_mux_wav_into_mp4(g_rec.final_path, g_wav.path);
    }

    free(g_rec.audio_scratch);
    g_rec.audio_scratch = NULL;
    g_rec.audio_scratch_cap = 0u;
    g_rec.active = false;
    g_rec.using_ffmpeg = false;
    return ok;
}

bool ed_camseq_is_recording(void) { return g_rec.active; }
uint64_t ed_camseq_record_frame_count(void) { return g_rec.frames_written; }
const char *ed_camseq_record_last_error(void) { return g_rec.last_err; }
const char *ed_camseq_record_active_path(void) { return g_rec.final_path; }
const char *ed_camseq_record_wav_path(void) { return g_wav.path; }

/* -------------------------------------------------------------------------- */
/* 6. 3D Spline & Camera Frustum Preview                                      */
/* -------------------------------------------------------------------------- */

static void cs_draw_frustum(const EdCamSeqKey *k, float len, uint32_t col) {
    float q[4] = { k->rot_q[0], k->rot_q[1], k->rot_q[2], k->rot_q[3] };
    cs_q_norm(q);
    float half_h = tanf(cs_clampf(k->fov_deg, 15.0f, 130.0f) * 0.5f * CS_DEG2RAD) * len;
    float half_w = half_h * (16.0f / 9.0f);
    const float local_c[4][4] = {
        { -half_w,  half_h, -len, 0.0f },
        {  half_w,  half_h, -len, 0.0f },
        {  half_w, -half_h, -len, 0.0f },
        { -half_w, -half_h, -len, 0.0f }
    };
    float wc[4][4];
    for (int i = 0; i < 4; ++i) {
        float rv[4];
        cs_q_rot_vec(q, local_c[i], rv);
        wc[i][0] = k->pos[0] + rv[0];
        wc[i][1] = k->pos[1] + rv[1];
        wc[i][2] = k->pos[2] + rv[2];
        wc[i][3] = 1.0f;
        ed_gizmo_line(k->pos, wc[i], col, 1.25f, true);
    }
    for (int i = 0; i < 4; ++i) {
        ed_gizmo_line(wc[i], wc[(i + 1) & 3], col, 1.25f, true);
    }
}

void ed_camseq_draw_3d_path(const EdCamSeq *seq) {
    if (!seq || !g_cs.show_3d || seq->key_count == 0u) return;

    if (seq->key_count >= 2u) {
        const float t0 = seq->keys[0].time_s;
        const float t1 = seq->loop ? seq->duration_s : seq->keys[seq->key_count - 1u].time_s;
        const int steps = (int)(seq->key_count * 12u > 192u ? 192u : seq->key_count * 12u);
        EdCamSeqKey prev, cur;
        if (ed_camseq_eval(seq, t0, &prev)) {
            for (int s = 1; s <= steps; ++s) {
                float t = t0 + (t1 - t0) * ((float)s / (float)steps);
                if (ed_camseq_eval(seq, t, &cur)) {
                    ed_gizmo_line(prev.pos, cur.pos, ED_COL_GOLD, 2.0f, true);
                    prev = cur;
                }
            }
        }
    }

    for (uint32_t i = 0u; i < seq->key_count; ++i) {
        bool sel = (g_cs.sel_key == (int)i);
        bool has_ev = (g_cs.key_events[i][0] != '\0');
        uint32_t col = sel ? ED_COL_ACCENT : (has_ev ? ED_COL_OK : ED_COL_GOLD);
        cs_draw_frustum(&seq->keys[i], sel ? 2.2f : 1.4f, col);
    }

    EdCamSeqKey head;
    if (ed_camseq_eval(seq, seq->playhead_s, &head)) {
        ed_gizmo_sphere(head.pos, 0.35f, ED_COL_ACCENT_HOVER, false);
    }
}

/* -------------------------------------------------------------------------- */
/* 7. Interactive Timeline UI (`ed_camseq_draw_timeline`)                     */
/* -------------------------------------------------------------------------- */

void ed_camseq_draw_timeline(EdCamSeq *seq, EdRect r, EdCam *cam) {
    if (!seq || r.w < 120.0f || r.h < 64.0f) return;
    if (seq->duration_s <= 0.1f || !isfinite(seq->duration_s)) seq->duration_s = 10.0f;
    if (seq->fps <= 0.0f || !isfinite(seq->fps)) seq->fps = CS_DEFAULT_FPS;

    const EdInput *in = ed_ui_get_input();
    ed_ui_push_id_str("camseq_tl");
    ed_ui_push_clip(r);

    /* Background card */
    ed_ui_draw_rect(r, ED_UI_RAD_CTRL, ED_COL_INPUT_WELL, ED_COL_BORDER, 1.0f);

    const float pad = 6.0f;
    const float bar_h = 22.0f;
    const float gap = 4.0f;
    float x = r.x + pad;
    float y = r.y + pad;
    const float xmax = r.x + r.w - pad;

    /* --- Row 1: Transport + Key + File + Record --- */
    struct { const char *lbl; float w; EdBtnStyle st; int act; } btns[] = {
        { seq->playing ? "Pause" : "Play", 44.0f, seq->playing ? ED_BTN_PRIMARY : ED_BTN_DEFAULT, 1 },
        { "Stop",  38.0f, ED_BTN_DEFAULT, 2 },
        { seq->loop ? "Loop*" : "Loop", 44.0f, seq->loop ? ED_BTN_PRIMARY : ED_BTN_GHOST, 3 },
        { "+Key",  48.0f, ED_BTN_PRIMARY, 4 },
        { "-Key",  46.0f, ED_BTN_DEFAULT, 5 },
        { "Save",  40.0f, ED_BTN_GHOST,   6 },
        { "Load",  40.0f, ED_BTN_GHOST,   7 },
        { g_rec.active ? "StopRec" : "Rec", g_rec.active ? 56.0f : 38.0f,
          g_rec.active ? ED_BTN_DANGER : ED_BTN_DEFAULT, 8 },
    };

    for (size_t i = 0; i < sizeof(btns) / sizeof(btns[0]); ++i) {
        if (x + btns[i].w > xmax) break;
        EdRect br = { x, y, btns[i].w, bar_h };
        if (ed_ui_button_at(br, btns[i].lbl, btns[i].st)) {
            switch (btns[i].act) {
                case 1:
                    seq->playing = !seq->playing;
                    if (seq->playing && seq->playhead_s >= seq->duration_s - 1e-3f) {
                        seq->playhead_s = 0.0f;
                        g_cs.fired_zero = false;
                    }
                    break;
                case 2:
                    seq->playing = false;
                    seq->playhead_s = 0.0f;
                    g_cs.fired_zero = false;
                    if (cam && seq->key_count > 0u) {
                        EdCamSeqKey k;
                        if (ed_camseq_eval(seq, 0.0f, &k)) ed_camseq_apply_to_cam(&k, cam);
                    }
                    break;
                case 3:
                    seq->loop = !seq->loop;
                    break;
                case 4: {
                    EdCamSeqKey k;
                    ed_camseq_key_from_cam(cam, seq->playhead_s, &k);
                    int idx = ed_camseq_add_key(seq, &k);
                    if (idx >= 0) {
                        g_cs.sel_key = idx;
                        ed_ui_toast(ED_TOAST_OK, "CamSeq key #%d @ %.2fs", idx, k.time_s);
                    } else {
                        ed_ui_toast(ED_TOAST_WARN, "CamSeq full (%u keys)", ED_MAX_CAMSEQ_KEYS);
                    }
                    break;
                }
                case 5:
                    if (g_cs.sel_key >= 0 && (uint32_t)g_cs.sel_key < seq->key_count) {
                        ed_camseq_remove_key(seq, (uint32_t)g_cs.sel_key);
                    }
                    break;
                case 6:
                    if (ed_camseq_save(g_cs.seq_path, seq, true)) {
                        ed_ui_toast(ED_TOAST_OK, "Saved %s", g_cs.seq_path);
                    } else {
                        ed_ui_toast(ED_TOAST_ERR, "Failed saving %s", g_cs.seq_path);
                    }
                    break;
                case 7:
                    if (ed_camseq_load(g_cs.seq_path, seq)) {
                        ed_ui_toast(ED_TOAST_OK, "Loaded %u keys", seq->key_count);
                    } else {
                        ed_ui_toast(ED_TOAST_WARN, "Not found: %s", g_cs.seq_path);
                    }
                    break;
                case 8:
                    if (g_rec.active) {
                        uint64_t nf = g_rec.frames_written;
                        if (ed_camseq_record_end()) {
                            ed_ui_toast(ED_TOAST_OK, "Recorded %llu frames -> %s",
                                        (unsigned long long)nf, g_rec.final_path);
                        } else {
                            ed_ui_toast(ED_TOAST_ERR, "Rec end err: %s", g_rec.last_err);
                        }
                    } else {
                        cs_ensure_writable_default_mp4();
                        if (ed_camseq_record_begin(g_cs.mp4_path, CS_DEFAULT_W, CS_DEFAULT_H,
                                                   seq->fps)) {
                            ed_ui_toast(ED_TOAST_INFO, "Recording 1080p%.0f -> %s",
                                        seq->fps, g_cs.mp4_path);
                        } else {
                            ed_ui_toast(ED_TOAST_ERR, "Rec start err: %s", g_rec.last_err);
                        }
                    }
                    break;
                default: break;
            }
        }
        x += btns[i].w + gap;
    }

    /* Right-aligned timecode readout */
    if (xmax - x >= 92.0f) {
        char tc[64];
        if (g_rec.active) {
            snprintf(tc, sizeof(tc), "REC %llu | %.2f/%.1fs",
                     (unsigned long long)g_rec.frames_written,
                     seq->playhead_s, seq->duration_s);
        } else {
            snprintf(tc, sizeof(tc), "%.2f / %.1fs (%uk)",
                     seq->playhead_s, seq->duration_s, seq->key_count);
        }
        EdRect tr = { x, y, xmax - x, bar_h };
        ed_ui_label_at(tr, tc, ED_FONT_MONO,
                       g_rec.active ? ED_COL_ERR : ED_COL_TEXT_SECONDARY, 1);
    }

    /* --- Row 2: Ruler + Keyframe Track + FOV Mini-Curve --- */
    float info_h = (r.h >= 120.0f) ? 24.0f : 0.0f;
    float track_y = y + bar_h + gap;
    float track_h = (r.y + r.h - pad - info_h) - track_y;
    if (info_h > 0.0f) track_h -= gap;
    if (track_h < 24.0f) track_h = 24.0f;

    EdRect track = { r.x + pad, track_y, r.w - pad * 2.0f, track_h };
    ed_ui_draw_rect(track, 3.0f, ED_COL_SURFACE, ED_COL_BORDER, 1.0f);

    const float dur = seq->duration_s;
    const float inner_pad = 10.0f;
    const float tx0 = track.x + inner_pad;
    const float tw  = track.w - inner_pad * 2.0f;
    const float ruler_h = 16.0f;
    const float lane_y  = track.y + ruler_h + (track.h - ruler_h) * 0.45f;
    const float ev_y    = track.y + ruler_h + (track.h - ruler_h) * 0.80f;

    if (tw > 20.0f) {
        /* Ruler ticks */
        float step_s = 1.0f;
        if (dur > 60.0f) step_s = 10.0f;
        else if (dur > 24.0f) step_s = 5.0f;
        else if (dur > 12.0f) step_s = 2.0f;
        else if (dur < 3.0f) step_s = 0.5f;

        ed_ui_draw_line((EdVec2){ track.x, track.y + ruler_h },
                        (EdVec2){ track.x + track.w, track.y + ruler_h },
                        1.0f, ED_COL_BORDER, false);

        for (float ts = 0.0f; ts <= dur + 1e-4f; ts += step_s) {
            float px = tx0 + (ts / dur) * tw;
            ed_ui_draw_line((EdVec2){ px, track.y + ruler_h - 5.0f },
                            (EdVec2){ px, track.y + track.h },
                            1.0f, ed_col_with_alpha(ED_COL_BORDER, 0.08f), false);
            if (px + 24.0f <= track.x + track.w) {
                char lbl[16];
                snprintf(lbl, sizeof(lbl), step_s < 1.0f ? "%.1fs" : "%.0fs", ts);
                ed_ui_label_at((EdRect){ px + 2.0f, track.y + 1.0f, 28.0f, ruler_h - 2.0f },
                               lbl, ED_FONT_UI_SM, ED_COL_TEXT_MUTED, -1);
            }
        }

        /* Subtle FOV curve across track when >= 2 keys */
        if (seq->key_count >= 2u && track.h >= 48.0f) {
            const int segs = 48;
            EdVec2 prev_pt = { 0.0f, 0.0f };
            for (int s = 0; s <= segs; ++s) {
                float frac = (float)s / (float)segs;
                EdCamSeqKey ek;
                if (!ed_camseq_eval(seq, frac * dur, &ek)) break;
                float fn = cs_clampf((ek.fov_deg - 20.0f) / 90.0f, 0.0f, 1.0f);
                EdVec2 pt = {
                    tx0 + frac * tw,
                    track.y + track.h - 4.0f - fn * (track.h - ruler_h - 10.0f)
                };
                if (s > 0) {
                    ed_ui_draw_line(prev_pt, pt, 1.25f,
                                    ed_col_with_alpha(ED_COL_ACCENT, 0.35f), false);
                }
                prev_pt = pt;
            }
        }

        /* Track centerline */
        ed_ui_draw_line((EdVec2){ tx0, lane_y }, (EdVec2){ tx0 + tw, lane_y },
                        1.0f, ed_col_with_alpha(ED_COL_TEXT_MUTED, 0.35f), false);

        /* Mouse interaction: pick/drag key diamond or scrub playhead */
        if (in) {
            bool over_track = ed_ui_rect_contains(track, in->mx, in->my)
                           && !ed_ui_is_point_in_popup(in->mx, in->my);
            if ((in->pressed & ED_MB_LEFT) && over_track) {
                int hit = -1;
                float best_d = 9.0f;
                for (uint32_t i = 0u; i < seq->key_count; ++i) {
                    float kx = tx0 + cs_clampf(seq->keys[i].time_s / dur, 0.0f, 1.0f) * tw;
                    float dx = fabsf(in->mx - kx);
                    float dy = fabsf(in->my - lane_y);
                    if (dx <= best_d && dy <= 10.0f) {
                        best_d = dx;
                        hit = (int)i;
                    }
                }
                if (hit >= 0) {
                    g_cs.sel_key = hit;
                    g_cs.drag_key = hit;
                    g_cs.drag_start_t = seq->keys[hit].time_s;
                    seq->playhead_s = seq->keys[hit].time_s;
                    if (cam && g_cs.follow_cam) {
                        ed_camseq_apply_to_cam(&seq->keys[hit], cam);
                    }
                } else {
                    g_cs.scrubbing = true;
                    seq->playing = false;
                }
            }
            if ((in->buttons & ED_MB_LEFT) && g_cs.drag_key >= 0 &&
                (uint32_t)g_cs.drag_key < seq->key_count) {
                float nt = cs_clampf((in->mx - tx0) / tw, 0.0f, 1.0f) * dur;
                seq->keys[g_cs.drag_key].time_s = nt;
                seq->playhead_s = nt;
                cs_sort_keys(seq);
                g_cs.drag_key = g_cs.sel_key;
            } else if ((in->buttons & ED_MB_LEFT) && g_cs.scrubbing) {
                float nt = cs_clampf((in->mx - tx0) / tw, 0.0f, 1.0f) * dur;
                seq->playhead_s = nt;
                g_cs.fired_zero = (nt > 1e-4f);
                if (cam && g_cs.follow_cam && seq->key_count > 0u) {
                    EdCamSeqKey ek;
                    if (ed_camseq_eval(seq, nt, &ek)) ed_camseq_apply_to_cam(&ek, cam);
                }
            }
            if ((in->released & ED_MB_LEFT) || !(in->buttons & ED_MB_LEFT)) {
                g_cs.drag_key = -1;
                g_cs.scrubbing = false;
            }
        }

        /* Draw keyframe diamonds + event trigger pips */
        for (uint32_t i = 0u; i < seq->key_count; ++i) {
            float kx = tx0 + cs_clampf(seq->keys[i].time_s / dur, 0.0f, 1.0f) * tw;
            bool sel = (g_cs.sel_key == (int)i);
            bool is_step = (seq->keys[i].ease == ED_EASE_STEP);
            uint32_t fill = sel ? ED_COL_ACCENT : ED_COL_GOLD;
            uint32_t bord = sel ? ED_COL_TEXT_PRIMARY : ED_COL_INPUT_WELL;
            if (is_step) {
                ed_ui_draw_rect((EdRect){ kx - 4.5f, lane_y - 4.5f, 9.0f, 9.0f },
                                1.5f, fill, bord, 1.2f);
            } else {
                ed_ui_draw_diamond((EdVec2){ kx, lane_y }, sel ? 6.0f : 5.0f,
                                   fill, bord, 1.2f);
            }
            if (g_cs.key_events[i][0] != '\0' && track.h >= 44.0f) {
                ed_ui_draw_circle((EdVec2){ kx, ev_y }, 3.0f, ED_COL_OK, ED_COL_INPUT_WELL, 1.0f);
            }
        }

        /* Playhead line */
        float phx = tx0 + cs_clampf(seq->playhead_s / dur, 0.0f, 1.0f) * tw;
        ed_ui_draw_line((EdVec2){ phx, track.y }, (EdVec2){ phx, track.y + track.h },
                        1.75f, g_rec.active ? ED_COL_ERR : ED_COL_ACCENT_HOVER, false);
        ed_ui_draw_diamond((EdVec2){ phx, track.y + 6.0f }, 4.5f,
                           g_rec.active ? ED_COL_ERR : ED_COL_ACCENT_HOVER,
                           ED_COL_TEXT_PRIMARY, 1.0f);
    }

    /* --- Row 3: Selected Key Quick Strip (Ease / Event / Update / Codec) --- */
    if (info_h > 0.0f) {
        float iy = track.y + track.h + gap;
        float ix = r.x + pad;
        if (g_cs.sel_key >= 0 && (uint32_t)g_cs.sel_key < seq->key_count) {
            EdCamSeqKey *sk = &seq->keys[g_cs.sel_key];
            uint32_t eidx = sk->ease < ED_EASE_COUNT ? sk->ease : ED_EASE_SMOOTH;
            char elbl[24];
            snprintf(elbl, sizeof(elbl), "Ease:%s", kEaseNames[eidx]);
            if (ix + 88.0f <= xmax) {
                if (ed_ui_button_at((EdRect){ ix, iy, 88.0f, 20.0f }, elbl, ED_BTN_GHOST)) {
                    sk->ease = (eidx + 1u) % ED_EASE_COUNT;
                }
                ix += 92.0f;
            }
            const char *ev = g_cs.key_events[g_cs.sel_key];
            char evlbl[64];
            snprintf(evlbl, sizeof(evlbl), "Ev:%s", ev[0] ? ev : "none");
            if (ix + 116.0f <= xmax) {
                if (ed_ui_button_at((EdRect){ ix, iy, 116.0f, 20.0f }, evlbl, ED_BTN_GHOST)) {
                    int cur_p = 0;
                    for (int p = 0; p < CS_EVENT_PRESET_COUNT; ++p) {
                        if (strcmp(ev, kEventPresets[p]) == 0) { cur_p = p; break; }
                    }
                    int nxt = (cur_p + 1) % CS_EVENT_PRESET_COUNT;
                    ed_camseq_set_key_event((uint32_t)g_cs.sel_key, kEventPresets[nxt]);
                }
                ix += 120.0f;
            }
            if (ix + 62.0f <= xmax) {
                if (ed_ui_button_at((EdRect){ ix, iy, 62.0f, 20.0f }, "SetCam", ED_BTN_DEFAULT)) {
                    float keep_t = sk->time_s;
                    uint32_t keep_e = sk->ease;
                    ed_camseq_key_from_cam(cam, keep_t, sk);
                    sk->ease = keep_e;
                }
                ix += 66.0f;
            }
            if (xmax - ix >= 90.0f) {
                char info[96];
                snprintf(info, sizeof(info), "#%d t=%.2f fov=%.0f",
                         g_cs.sel_key, sk->time_s, sk->fov_deg);
                ed_ui_label_at((EdRect){ ix, iy, xmax - ix, 20.0f },
                               info, ED_FONT_MONO, ED_COL_TEXT_MUTED, 1);
            }
        } else {
            const char *clbl = (g_cs.opt_codec == ED_CAMSEQ_CODEC_HEVC) ? "HEVC" : "H.264";
            if (ix + 54.0f <= xmax) {
                if (ed_ui_button_at((EdRect){ ix, iy, 54.0f, 20.0f }, clbl, ED_BTN_GHOST)) {
                    g_cs.opt_codec = (g_cs.opt_codec == ED_CAMSEQ_CODEC_HEVC)
                                     ? ED_CAMSEQ_CODEC_H264 : ED_CAMSEQ_CODEC_HEVC;
                }
                ix += 58.0f;
            }
            if (ix + 62.0f <= xmax) {
                const char *flbl = g_cs.follow_cam ? "Lock:ON" : "Lock:OFF";
                if (ed_ui_button_at((EdRect){ ix, iy, 62.0f, 20.0f }, flbl, ED_BTN_GHOST)) {
                    g_cs.follow_cam = !g_cs.follow_cam;
                }
                ix += 66.0f;
            }
            if (xmax - ix >= 100.0f) {
                ed_ui_label_at((EdRect){ ix, iy, xmax - ix, 20.0f },
                               "1920x1080 60fps | Click +Key to add",
                               ED_FONT_UI_SM, ED_COL_TEXT_MUTED, 1);
            }
        }
    }

    ed_ui_pop_clip();
    ed_ui_pop_id();
}