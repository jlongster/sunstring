#ifndef BOW_ED_ANIM_COMPARE_H
#define BOW_ED_ANIM_COMPARE_H

/*
 * bow — Animation Quality Doctor, Clip Diff & BAT Budget Analyzer (`ed_anim_compare.h`)
 *
 * Analyzes any `EdRig` + `EdClip` across all 8 creature archetypes (biped,
 * quadruped, hexapod, winged) and provides:
 *   1. Foot-Skate / Sliding Detector: tracks limb-tip / foot bones (head or
 *      downward tail, e.g. blight_beetle tibia) near `y < 0.12 m`, measures
 *      horizontal drift in `cm/frame` (optionally subtracting treadmill_vel),
 *      flags exact skating frame ranges, and offers 1-click `Plant Feet`.
 *   2. Ground Penetration Check: checks all posed bone heads/tails and LOD0
 *      skinned vertices (Y-only LBS) against `y < -0.02 m`, plus 1-click
 *      `Lift to Floor` (uniform arc-preserving or per-frame).
 *   3. Loop Seam Continuity Score: max joint-angle (deg) and posed-bone
 *      position (m) jump between frame `N-1` and frame `0`, `0..100` score
 *      with grade `A+ / A / B / C`, plus 1-click `Heal Seam`.
 *   4. Pop / Jerk / Acceleration Spike Detector: flags sudden angular-velocity
 *      and angular-acceleration spikes `> 3 sigma` (plus >35 deg/frame
 *      matrix-lerp shrink warnings) with clickable `Jump to Frame`.
 *   5. Side-by-side 2-Clip Velocity / Energy / Angular Sparkline + overlay mode
 *      and quantitative `EdAnimClipDiff` (duration, speed, energy, BAT, score).
 *   6. BAT Memory & Compression Budget: `bones * frames * 24 B` (3 x half4),
 *      raw f32 comparison, per-rig total, and exact canonical FP16 max/RMS
 *      quantization error (rotation + translation mm).
 *   7. Compact `ed_anim_compare_draw_panel(...)` ready for `Animate -> Tools`.
 *
 * Invariants:
 *   - Pure C23 / ObjC-ARC ABI. Zero 3-lane vectors (always float[4]).
 *   - `EdAnimCompareState` is ~20 KB; store as static or heap-allocated.
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "ed_rig.h"
#include "ed_ui.h"

#ifdef __cplusplus
extern "C" {
#endif

/* -------------------------------------------------------------------------- */
/* 1. Constants & Enums                                                       */
/* -------------------------------------------------------------------------- */

#define ED_AC_MAX_SKATE_SPANS       32u
#define ED_AC_MAX_SPIKES            32u
#define ED_AC_BAT_BYTES_PER_BONE    24u    /* 3 x half4 = 12 x 2 B */
#define ED_AC_RAW_BYTES_PER_BONE    48u    /* 3 x float4 = 12 x 4 B */
#define ED_AC_DEFAULT_FOOT_Y_M      0.12f
#define ED_AC_DEFAULT_SKATE_CM      1.50f  /* cm/frame */
#define ED_AC_DEFAULT_GROUND_EPS_M  (-0.02f)
#define ED_AC_DEFAULT_SPIKE_SIGMA   3.0f
#define ED_AC_DEFAULT_MIN_SPIKE_DEG 4.0f   /* ignore tiny float-noise jitter */
#define ED_AC_DEFAULT_CLIP_BUDGET_B 16384u /* 16 KB / clip */
#define ED_AC_DEFAULT_RIG_BUDGET_B  65536u /* 64 KB / creature (4 clips) */
#define ED_AC_DEFAULT_SEAM_BLEND    4u
#define ED_AC_STATUS_MAX            160u

typedef enum : uint8_t {
    ED_AC_GRADE_A_PLUS = 0u, /* >= 95 */
    ED_AC_GRADE_A      = 1u, /* >= 85 */
    ED_AC_GRADE_B      = 2u, /* >= 70 */
    ED_AC_GRADE_C      = 3u  /* <  70 */
} EdAnimGrade;

typedef enum : uint8_t {
    ED_AC_METRIC_VELOCITY = 0u, /* mean bone-head linear speed (m/s) */
    ED_AC_METRIC_ENERGY   = 1u, /* mass-weighted kinetic energy proxy (J) */
    ED_AC_METRIC_ANGULAR  = 2u, /* max joint angular speed (deg/frame) */
    ED_AC_METRIC_COUNT    = 3u
} EdAnimSparkMetric;

typedef enum : uint8_t {
    ED_AC_ACT_NONE          = 0u,
    ED_AC_ACT_SCANNED       = 1u,
    ED_AC_ACT_JUMP_FRAME    = 2u,
    ED_AC_ACT_PLANTED_FEET  = 3u,
    ED_AC_ACT_LIFTED_FLOOR  = 4u,
    ED_AC_ACT_HEALED_SEAM   = 5u,
    ED_AC_ACT_COMPARE_PICK  = 6u
} EdAnimCompareAction;

/* -------------------------------------------------------------------------- */
/* 2. Config, Report & Diff Structs                                           */
/* -------------------------------------------------------------------------- */

typedef struct EdAnimCompareCfg {
    float    foot_height_m;      /* default 0.12 m */
    float    skate_thresh_cm;    /* default 1.50 cm/frame */
    float    ground_eps_m;       /* default -0.02 m */
    float    spike_sigma;        /* default 3.0 */
    float    min_spike_deg;      /* default 4.0 deg/frame */
    uint32_t clip_budget_bytes;  /* default 16384 B */
    uint32_t rig_budget_bytes;   /* default 65536 B */
    uint32_t seam_blend_frames;  /* default 4 (0 = auto N/4) */
    bool     subtract_treadmill; /* default true */
    bool     check_lod0_verts;   /* default true */
    bool     lift_per_frame;     /* default false (uniform arc-preserving lift) */
    uint8_t  pad0;
} EdAnimCompareCfg;

typedef struct EdSkateSpan {
    float    anchor_w[4];    /* xyz mean grounded contact (m), w = 1 */
    float    max_cm_frame;   /* worst horizontal drift in span (cm/frame) */
    float    avg_cm_frame;   /* mean horizontal drift in span (cm/frame) */
    float    total_cm;       /* cumulative horizontal drift (cm) */
    uint16_t f_start;        /* inclusive start frame */
    uint16_t f_end;          /* inclusive end frame */
    uint8_t  bone;           /* 0 .. bone_count - 1 */
    uint8_t  use_tail;       /* 1 = tracked bone tail, 0 = head */
    uint8_t  pad0, pad1;
} EdSkateSpan;

typedef struct EdAnimSpike {
    float    ang_vel_deg;    /* deg/frame at `frame` */
    float    ang_acc_deg;    /* |d(omega)| deg/frame^2 at `frame` */
    float    z_score;        /* (val - mean) / sigma */
    uint16_t frame;
    uint8_t  bone;
    uint8_t  is_accel;       /* 1 = triggered primarily by accel/jerk */
    uint8_t  rotlerp_warn;   /* 1 = ang_vel_deg > ED_RIG_ROTLERP_WARN_DEG */
    uint8_t  pad0, pad1, pad2;
} EdAnimSpike;

typedef struct EdGroundPenInfo {
    float    min_y_m;          /* min(min_bone_y_m, min_vert_y_m) */
    float    min_bone_y_m;
    float    min_vert_y_m;
    uint32_t pen_frame_count;  /* frames with min_y < ground_eps_m */
    uint32_t pen_bone_hits;    /* (frame, bone) pairs below ground_eps_m */
    uint32_t pen_vert_hits;    /* (frame, vert) samples below ground_eps_m */
    uint32_t worst_bone;
    uint32_t worst_bone_frame;
    uint32_t worst_vert;
    uint32_t worst_vert_frame;
    uint32_t vert_stride;      /* 1 = every LOD0 vert checked */
    bool     has_lod0;
    uint8_t  pad0, pad1, pad2;
} EdGroundPenInfo;

typedef struct EdLoopSeamInfo {
    float       max_angle_deg;   /* worst local joint-angle jump (N-1 -> 0) */
    float       mean_angle_deg;
    float       max_pos_m;       /* worst posed bone-head jump (N-1 -> 0) */
    float       mean_pos_m;
    float       score;           /* 0 .. 100 */
    uint32_t    worst_angle_bone;
    uint32_t    worst_pos_bone;
    EdAnimGrade grade;           /* A+ / A / B / C */
    bool        is_loop;
    uint8_t     pad0, pad1;
} EdLoopSeamInfo;

typedef struct EdBatBudgetInfo {
    uint32_t bone_count;
    uint32_t frames;
    uint32_t bat_bytes;          /* bones * frames * 24 */
    uint32_t raw_f32_bytes;      /* bones * frames * 48 */
    uint32_t rig_total_bytes;    /* sum across all 4 clips on the rig */
    uint32_t clip_budget_bytes;
    uint32_t rig_budget_bytes;
    uint32_t f16_clamped_count;  /* scalars with |v| > 65504 */
    float    f16_max_err;        /* max |f32 - f16| across all 12 matrix lanes */
    float    f16_max_rot_err;    /* max |f32 - f16| in upper 3x3 */
    float    f16_max_pos_err_mm; /* max |f32 - f16| in translation col (mm) */
    float    f16_rms_err;
    uint32_t f16_worst_frame;
    uint32_t f16_worst_bone;
} EdBatBudgetInfo;

typedef struct EdAnimReport {
    bool            valid;
    EdAnimGrade     overall_grade;
    uint8_t         foot_bone_count;
    uint8_t         pad0;
    char            clip_name[16];
    uint32_t        arch;
    uint32_t        clip_idx;        /* 0xFFFFFFFFu if standalone clip */
    uint32_t        bone_count;
    uint32_t        frames;
    float           fps;
    float           duration_s;
    float           overall_score;   /* 0 .. 100 composite quality score */
    uint32_t        foot_bone_mask;  /* 28-bit mask of tracked foot/tip bones */
    uint32_t        foot_tail_mask;  /* 28-bit mask where tail is tracked */

    /* 1. Foot-skate */
    EdSkateSpan     skate_spans[ED_AC_MAX_SKATE_SPANS];
    uint32_t        skate_span_count;   /* stored (<= ED_AC_MAX_SKATE_SPANS) */
    uint32_t        skate_total_spans;  /* total detected */
    uint32_t        skate_frame_hits;   /* total (frame, foot) skating steps */
    float           skate_max_cm_frame;
    float           skate_avg_cm_frame;

    /* 2. Ground penetration */
    EdGroundPenInfo ground;

    /* 3. Loop seam */
    EdLoopSeamInfo  seam;

    /* 4. Pop / jerk / acceleration spikes */
    EdAnimSpike     spikes[ED_AC_MAX_SPIKES];
    uint32_t        spike_count;        /* stored (<= ED_AC_MAX_SPIKES) */
    uint32_t        spike_total_count;  /* total detected */
    uint32_t        rotlerp_warn_count; /* steps > 35 deg/frame */
    float           omega_mean_deg;
    float           omega_sigma_deg;
    float           omega_max_deg;
    float           accel_mean_deg;
    float           accel_sigma_deg;

    /* 5. Per-frame curves (length == frames, capped at ED_RIG_MAX_CLIP_FRAMES) */
    float           vel_curve[ED_RIG_MAX_CLIP_FRAMES];    /* m/s */
    float           energy_curve[ED_RIG_MAX_CLIP_FRAMES]; /* J (proxy) */
    float           ang_curve[ED_RIG_MAX_CLIP_FRAMES];    /* deg/frame (max bone) */
    float           frame_min_y[ED_RIG_MAX_CLIP_FRAMES];  /* m */
    float           vel_mean, vel_peak;
    float           energy_mean, energy_peak;
    float           ang_mean, ang_peak;

    /* 6. BAT memory & FP16 precision */
    EdBatBudgetInfo bat;
} EdAnimReport;

typedef struct EdAnimClipDiff {
    bool    valid;
    uint8_t pad0, pad1, pad2;
    int32_t frame_delta;         /* B - A */
    int32_t bat_bytes_delta;     /* B - A */
    float   duration_delta_s;    /* B - A */
    float   score_delta;         /* B - A */
    float   vel_mean_pct;        /* (B - A) / A * 100 */
    float   vel_peak_pct;
    float   energy_mean_pct;
    float   energy_peak_pct;
    float   vel_curve_rms;       /* normalized-time RMS diff (m/s) */
    float   energy_curve_rms;    /* normalized-time RMS diff (J) */
    float   seam_score_delta;    /* B - A */
} EdAnimClipDiff;

/* -------------------------------------------------------------------------- */
/* 3. Panel State & Context                                                   */
/* -------------------------------------------------------------------------- */

typedef struct EdAnimCompareState {
    EdAnimCompareCfg  cfg;
    EdAnimReport      rep_a;
    EdAnimReport      rep_b;
    EdAnimClipDiff    diff;

    int32_t           active_tab;     /* 0=Doctor, 1=Compare, 2=BAT */
    int32_t           clip_b_idx;     /* 0 .. BCR_CLIP_COUNT - 1 */
    EdAnimSparkMetric metric;
    bool              overlay_mode;   /* overlay A & B on one chart in addition */
    bool              auto_scan;      /* rescan when rig/clip changes */
    bool              status_is_err;

    /* Cache key for auto-scan */
    const EdRig      *cached_rig;
    const EdClip     *cached_ext_b;
    uint64_t          cached_hash;
    uint32_t          cached_clip_a;
    uint32_t          cached_clip_b;
    uint32_t          cached_frames_a;
    uint32_t          cached_frames_b;
    uint32_t          cached_bones;
    uint32_t          cached_dirty_mask;

    char              status[ED_AC_STATUS_MAX];
} EdAnimCompareState;

typedef struct EdAnimCompareCtx {
    EdRig        *rig;
    uint32_t      clip_idx;        /* active clip A (0 .. BCR_CLIP_COUNT - 1) */
    uint32_t      frame;           /* current playhead frame */
    const EdClip *compare_clip;    /* optional external clip B (overrides clip_b_idx) */
    uint32_t     *out_jump_frame;  /* written when returning ED_AC_ACT_JUMP_FRAME */
    void         *user;
    void        (*on_before_edit)(void *user, const char *label);
    void        (*on_after_edit)(void *user, bool cancelled);
} EdAnimCompareCtx;

/* -------------------------------------------------------------------------- */
/* 4. Analysis, Diff, Auto-Fix & Metadata API                                 */
/* -------------------------------------------------------------------------- */

void        ed_anim_compare_default_cfg(EdAnimCompareCfg *cfg);
void        ed_anim_compare_init(EdAnimCompareState *st);
void        ed_anim_compare_invalidate(EdAnimCompareState *st);

/* Detects foot / limb-tip bones across all 8 archetypes; returns count. */
uint32_t    ed_anim_compare_detect_feet(const EdRig *rig,
                                        uint32_t *out_foot_mask,
                                        uint32_t *out_tail_mask);

/* Analyzes `rig->clips[clip_idx]`. Pass NULL `cfg` for defaults. */
bool        ed_anim_compare_analyze(const EdRig *rig,
                                    uint32_t clip_idx,
                                    const EdAnimCompareCfg *cfg,
                                    EdAnimReport *out);

/* Analyzes any `EdClip` (either inside `rig->clips` or a standalone scratch clip). */
bool        ed_anim_compare_analyze_clip(const EdRig *rig,
                                         const EdClip *clip,
                                         const EdAnimCompareCfg *cfg,
                                         EdAnimReport *out);

/* Computes quantitative diff between two valid reports (B relative to A). */
void        ed_anim_compare_diff(const EdAnimReport *a,
                                 const EdAnimReport *b,
                                 EdAnimClipDiff *out);

/* 1-click auto-fixes (mutate clip keys, mark dirty, and call ed_rig_eval_clip). */
uint32_t    ed_anim_compare_plant_feet(EdRig *rig,
                                       uint32_t clip_idx,
                                       const EdAnimReport *report_or_null);
float       ed_anim_compare_lift_to_floor(EdRig *rig,
                                          uint32_t clip_idx,
                                          float target_y_m,
                                          bool per_frame,
                                          const EdAnimReport *report_or_null);
bool        ed_anim_compare_heal_seam(EdRig *rig,
                                      uint32_t clip_idx,
                                      uint32_t blend_frames);

EdAnimGrade ed_anim_compare_grade_from_score(float score);
const char *ed_anim_compare_grade_str(EdAnimGrade g);
uint32_t    ed_anim_compare_grade_color(EdAnimGrade g); /* sRGB 0xAARRGGBB */

/* -------------------------------------------------------------------------- */
/* 5. Immediate-Mode UI (ed_ui)                                               */
/* -------------------------------------------------------------------------- */

/* Compact drop-in panel for `Animate -> Tools` (call inside an active ed_ui panel). */
EdAnimCompareAction ed_anim_compare_draw_panel(EdAnimCompareState *st,
                                               const EdAnimCompareCtx *ctx);

/* Standalone scrollable panel wrapper. */
EdAnimCompareAction ed_anim_compare_draw(EdAnimCompareState *st,
                                         const EdAnimCompareCtx *ctx,
                                         EdRect rect);

/* Reusable side-by-side (or overlaid) 2-clip sparkline card. */
void ed_anim_compare_draw_sparklines(const EdAnimReport *a,
                                     const EdAnimReport *b,
                                     EdAnimSparkMetric metric,
                                     uint32_t playhead_frame,
                                     bool overlay,
                                     EdRect rect);

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* BOW_ED_ANIM_COMPARE_H */