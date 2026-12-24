#ifndef BOW_ED_BLENDSPACE_H
#define BOW_ED_BLENDSPACE_H

/*
 * bow — 2D Animation Blend-Space & Phase-Matched Clip Mixer (`ed_blendspace.h`)
 *
 * Unreal-style 2D/1D BlendSpace for SUNSTRING's Animate workspace:
 *   1. Up to 12 draggable sample points in normalized parameter space:
 *        X: Strafe / Intensity in [-1, +1]
 *        Y: Speed              in [ 0, +1]
 *      Auto-seeded from the active EdRig's 4 clips:
 *        Idle (0, 0), Run (0, 1), Attack (+0.85, 0.55), Hit (-0.85, 0.35).
 *   2. Automatic Bowyer-Watson Delaunay triangulation (double precision,
 *      <= 12 points) with collinear-chain and convex-hull boundary projection
 *      fallback when the cursor lies outside the hull. Barycentric weights are
 *      guaranteed finite, >= 0.0f, and strictly summing to 1.0f (when >= 1
 *      enabled sample exists).
 *   3. Optional 1D/2D exact damped harmonic spring cursor, Auto-Orbit preview
 *      (smooth Lissajous sweep), and phase-matched normalized-time sync.
 *   4. Pose evaluation (`ed_blendspace_eval_pose`) with shortest-path
 *      quaternion NLERP or SLERP + position/scale/shear blend, optional
 *      upper-body / 28-bit bone-mask split (e.g. Run legs + Attack upper body),
 *      and full topological FK (model + skin matrices).
 *   5. 1-Click `Bake to New Clip`: bakes either the current blended pose-cycle
 *      (half-open loop) or a `Start -> End` transition into a real `EdClip`
 *      (keys + orig_m34 + canonical FP16 baked_f16) ready for `Bake -> Horde`.
 *   6. Crisp immediate-mode 2D triangle-mesh canvas (`ed_ui.h` SDF primitives)
 *      with glowing active triangle, weight-colored sample dots, draggable
 *      golden cursor, live weight bars, and compact drop-in panel.
 *
 * Invariants:
 *   - Pure C23 / ObjC-ARC ABI. Zero 3-lane vectors (always float[4] or scalars).
 *   - No dependency on game_abi.h, audio_abi.h, or host_mac.h.
 *   - Call `ed_blendspace_shutdown` to release any owned `baked_clip` buffers.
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

#define ED_BS_MAX_SAMPLES       12u
#define ED_BS_MAX_TRIS          32u
#define ED_BS_MAX_HULL          12u
#define ED_BS_MAX_BOUNDARY      24u
#define ED_BS_LABEL_CAP         20u

#define ED_BS_X_MIN             (-1.0f)
#define ED_BS_X_MAX             ( 1.0f)
#define ED_BS_Y_MIN             ( 0.0f)
#define ED_BS_Y_MAX             ( 1.0f)

#define ED_BS_DEFAULT_FPS       24.0f
#define ED_BS_DEFAULT_FRAMES    24u
#define ED_BS_DEFAULT_FREQ_HZ   4.5f
#define ED_BS_DEFAULT_DAMPING   0.85f
#define ED_BS_ALL_BONES_MASK    0x0FFFFFFFu

typedef enum : uint8_t {
    ED_BS_MODE_2D        = 0u, /* Full 2D Delaunay (X: Strafe, Y: Speed) */
    ED_BS_MODE_1D_SPEED  = 1u, /* 1D blend along Y (Speed 0..1) */
    ED_BS_MODE_1D_STRAFE = 2u  /* 1D blend along X (Strafe -1..+1) */
} EdBsMode;

typedef enum : uint8_t {
    ED_BS_ROT_NLERP = 0u, /* Hemisphere-aligned weighted NLERP (fast, symmetric) */
    ED_BS_ROT_SLERP = 1u  /* Shortest-path SLERP (exact 2-way, cumulative 3+) */
} EdBsRotMode;

typedef enum : uint8_t {
    ED_BS_MASK_SRC_CLIP  = 0u, /* Overlay a single rig clip on masked bones */
    ED_BS_MASK_SRC_POINT = 1u  /* Overlay a second 2D blendspace point */
} EdBsMaskSrc;

typedef enum : uint8_t {
    ED_BS_MASK_PRESET_UPPER  = 0u, /* Spine, chest, neck, head, arms/wings, props */
    ED_BS_MASK_PRESET_HEAD   = 1u, /* Neck, head, jaw */
    ED_BS_MASK_PRESET_SPINE  = 2u, /* Spine/chest + head */
    ED_BS_MASK_PRESET_CUSTOM = 3u
} EdBsMaskPreset;

typedef enum : uint8_t {
    ED_BS_BAKE_CYCLE      = 0u, /* Looping blended cycle at current cursor */
    ED_BS_BAKE_TRANSITION = 1u  /* One-shot Start (A) -> End (B) transition */
} EdBsBakeMode;

typedef enum : uint8_t {
    ED_BS_DRAG_NONE   = 0u,
    ED_BS_DRAG_CURSOR = 1u,
    ED_BS_DRAG_SAMPLE = 2u
} EdBsDragKind;

/* -------------------------------------------------------------------------- */
/* 2. Core Data Structures (Zero 3-Lane Vectors)                              */
/* -------------------------------------------------------------------------- */

typedef struct EdBsSample {
    char     label[ED_BS_LABEL_CAP];
    float    x;            /* [-1, +1] Strafe / Intensity */
    float    y;            /* [ 0, +1] Speed */
    float    rate_scale;   /* playback rate multiplier, default 1.0 */
    float    phase_offset; /* normalized [0, 1) phase offset */
    uint8_t  clip_idx;     /* 0..BCR_CLIP_COUNT-1 */
    uint8_t  enabled;      /* 1 = participates in blend */
    uint8_t  sync_phase;   /* 1 = lock to shared normalized phase */
    uint8_t  pad0;
} EdBsSample;

typedef struct EdBsTri {
    uint8_t i0, i1, i2;    /* CCW sample indices into EdBlendSpace.samples */
    uint8_t pad0;
} EdBsTri;

typedef struct EdBsEdge {
    uint8_t a, b;          /* sample indices into EdBlendSpace.samples */
    uint8_t pad0, pad1;
} EdBsEdge;

typedef struct EdBsWeights {
    float    w[ED_BS_MAX_SAMPLES]; /* >= 0, finite, sum == 1.0 when valid */
    float    query_x, query_y;     /* sanitized input (x, y) */
    float    proj_x, proj_y;       /* clamped/projected point on hull or chain */
    int8_t   active_tri;           /* index into tris[], or -1 if edge/1D/point */
    int8_t   edge_a, edge_b;       /* active segment endpoints when active_tri < 0 */
    uint8_t  active_count;         /* count of samples with w[i] > 1e-5f */
    bool     outside_hull;         /* true if projected onto hull/chain boundary */
    bool     valid;                /* true if >= 1 enabled sample */
    uint8_t  pad0, pad1;
} EdBsWeights;

typedef struct EdBsMaskCfg {
    uint32_t       bone_mask;   /* 28-bit mask (bit b => bone b uses upper) */
    float          weight;      /* [0, 1] blend weight of upper layer */
    float          rate_scale;  /* playback rate when !sync_phase, default 1.0 */
    float          point_x;     /* [-1, +1] when src == ED_BS_MASK_SRC_POINT */
    float          point_y;     /* [ 0, +1] when src == ED_BS_MASK_SRC_POINT */
    uint8_t        clip_idx;    /* 0..BCR_CLIP_COUNT-1 (default ATTACK) */
    EdBsMaskSrc    src;
    EdBsMaskPreset preset;
    bool           enabled;
    bool           sync_phase;  /* default true */
    uint8_t        pad0, pad1, pad2;
} EdBsMaskCfg;

typedef struct EdBsBakeCfg {
    char         name[16];      /* output clip name (empty => auto) */
    EdBsBakeMode mode;
    bool         ease_smooth;   /* smoothstep u for A -> B transition */
    bool         include_mask;  /* apply upper-body mask split during bake */
    uint8_t      pad0;
    uint32_t     frames;        /* 0 = auto from blended duration; max 512 */
    float        fps;           /* 0 = auto from blended fps (default 24) */
    float        start_x, start_y;
    float        end_x, end_y;
} EdBsBakeCfg;

typedef struct EdBsAction {
    bool     pose_changed;      /* cursor, phase, weights, or mask changed */
    bool     samples_changed;   /* sample added/removed/moved/edited */
    bool     baked_new_clip;    /* st->baked_clip was freshly written */
    bool     baked_into_slot;   /* rig->clips[baked_slot_idx] was replaced */
    uint8_t  baked_slot_idx;    /* 0..BCR_CLIP_COUNT-1 when baked_into_slot */
    bool     preview_active;    /* true when live blendspace preview is enabled */
    uint8_t  pad0, pad1;
} EdBsAction;

typedef struct EdBlendSpace {
    /* Samples & cached Delaunay mesh */
    EdBsSample   samples[ED_BS_MAX_SAMPLES];
    uint32_t     sample_count;
    EdBsTri      tris[ED_BS_MAX_TRIS];
    uint32_t     tri_count;
    uint8_t      hull[ED_BS_MAX_HULL];
    uint32_t     hull_count;
    EdBsEdge     boundary[ED_BS_MAX_BOUNDARY];
    uint32_t     boundary_count;
    bool         mesh_dirty;

    /* Mode & playback */
    EdBsMode     mode;
    EdBsRotMode  rot_mode;
    bool         preview_enabled; /* live override in Animate viewport */
    bool         playing;
    bool         phase_sync;      /* normalized-time sync across clips */
    bool         spring_enabled;  /* damped spring cursor smoothing */
    bool         auto_orbit;      /* smooth Lissajous preview sweep */

    /* Cursor (current smoothed, target, and spring velocity) */
    float        cur_x, cur_y;
    float        target_x, target_y;
    float        vel_x, vel_y;
    float        spring_freq_hz;  /* default 4.5 Hz */
    float        spring_damping;  /* default 0.85 (1.0 = critical) */

    /* Phase & orbit clocks */
    float        phase;           /* normalized [0, 1) */
    float        free_time_s;     /* unsynced elapsed seconds */
    float        orbit_time_s;
    float        orbit_speed;     /* default 0.55 rad/s-ish scale */
    float        blended_dur_s;   /* last computed weighted cycle duration */
    float        blended_fps;     /* last computed weighted fps */

    /* Cached weights at (cur_x, cur_y) */
    EdBsWeights  weights;

    /* Optional upper-body / bone-mask split */
    EdBsMaskCfg  mask;

    /* Bake settings & last standalone baked clip (owned; free via shutdown) */
    EdBsBakeCfg  bake;
    int32_t      bake_target;     /* 0 = New Clip (st->baked_clip), 1..4 = rig slot 0..3 */
    EdClip       baked_clip;
    bool         has_baked_clip;

    /* UI interaction state */
    int8_t       selected_sample; /* -1 if none */
    int8_t       hovered_sample;  /* -1 if none */
    EdBsDragKind drag_kind;
    float        drag_orig_x, drag_orig_y;
    uint32_t     seeded_arch;     /* 0xFFFFFFFFu until seeded from a rig */
    uint32_t     seeded_bones;
    bool         initialized;
    uint8_t      pad0, pad1, pad2;
} EdBlendSpace;

/* -------------------------------------------------------------------------- */
/* 3. Lifecycle & Sample Management                                           */
/* -------------------------------------------------------------------------- */

void ed_blendspace_init(EdBlendSpace *bs);
void ed_blendspace_shutdown(EdBlendSpace *bs);
void ed_blendspace_free_clip(EdClip *clip);

/* Seeds the 4 canonical samples from `rig` (or defaults if `rig` is NULL):
 * Idle (0, 0), Run (0, 1), Attack (+0.85, 0.55), Hit (-0.85, 0.35),
 * and refreshes the auto-detected upper-body bone mask. */
void ed_blendspace_seed_from_rig(EdBlendSpace *bs, const EdRig *rig);

/* Returns new sample index (0..11), or -1 if full/invalid. */
int  ed_blendspace_add_sample(EdBlendSpace *bs, const char *label,
                              uint8_t clip_idx, float x, float y);
bool ed_blendspace_remove_sample(EdBlendSpace *bs, uint32_t idx);
bool ed_blendspace_move_sample(EdBlendSpace *bs, uint32_t idx, float x, float y);

/* Sets target cursor (clamped to grid); if `snap` or !spring_enabled, also
 * moves current cursor immediately and zeroes spring velocity. */
void ed_blendspace_set_cursor(EdBlendSpace *bs, float x, float y, bool snap);

/* -------------------------------------------------------------------------- */
/* 4. Delaunay Triangulation, Weights & Spring/Phase Step                     */
/* -------------------------------------------------------------------------- */

/* Rebuilds Bowyer-Watson Delaunay triangles, convex hull & boundary edges. */
void ed_blendspace_triangulate(EdBlendSpace *bs);

/* Evaluates smooth barycentric / hull-projected weights at arbitrary (x, y).
 * Safe for points far outside the hull, collinear sets, duplicates, and NaN.
 * Rebuilds triangulation automatically if `bs->mesh_dirty` (const-safe via
 * `ed_blendspace_eval_weights_const` when already triangulated). */
bool ed_blendspace_eval_weights(EdBlendSpace *bs, float x, float y,
                                EdBsWeights *out);
bool ed_blendspace_eval_weights_const(const EdBlendSpace *bs, float x, float y,
                                      EdBsWeights *out);

/* Advances auto-orbit, damped spring cursor, cached weights, and phase clock. */
void ed_blendspace_step(EdBlendSpace *bs, const EdRig *rig, float dt);

/* -------------------------------------------------------------------------- */
/* 5. Bone-Mask Helpers & Pose Evaluation                                     */
/* -------------------------------------------------------------------------- */

uint32_t ed_blendspace_auto_mask(const EdRig *rig, EdBsMaskPreset preset);
uint32_t ed_blendspace_auto_upper_mask(const EdRig *rig);

/* Evaluates the blended pose at `bs`'s current cursor and phase. */
bool ed_blendspace_eval_pose(const EdBlendSpace *bs, const EdRig *rig,
                             EdPoseSample *out);

/* Evaluates the blended pose at an explicit (x, y), normalized phase [0, 1),
 * and unsynced free_time_s (used by baking and headless tests). */
bool ed_blendspace_eval_pose_at(const EdBlendSpace *bs, const EdRig *rig,
                                float x, float y, float phase01,
                                float free_time_s, bool apply_mask,
                                EdPoseSample *out);

/* -------------------------------------------------------------------------- */
/* 6. 1-Click Bake to New Clip                                                */
/* -------------------------------------------------------------------------- */

/* Allocates and populates a fresh `EdClip` (keys, orig_m34, canonical FP16
 * baked_f16). Caller owns `out_clip` and frees it via `ed_blendspace_free_clip`
 * (or transfers it into `EdRig.clips[]`, freed by `ed_rig_free`). */
bool ed_blendspace_bake_clip(const EdBlendSpace *bs, const EdRig *rig,
                             const EdBsBakeCfg *cfg, EdClip *out_clip);

/* Bakes into a temporary clip and atomically replaces `rig->clips[dst_slot]`,
 * marking `rig->clip_dirty_mask |= (1u << dst_slot)` for `Bake -> Horde`. */
bool ed_blendspace_bake_into_rig_slot(const EdBlendSpace *bs, EdRig *rig,
                                      uint32_t dst_slot,
                                      const EdBsBakeCfg *cfg);

/* -------------------------------------------------------------------------- */
/* 7. Immediate-Mode UI (ed_ui)                                               */
/* -------------------------------------------------------------------------- */

/* Draws only the interactive 2D triangle-mesh canvas inside `rect`. */
EdBsAction ed_blendspace_draw_canvas(EdBlendSpace *bs, const EdRig *rig,
                                     EdRect rect);

/* Compact drop-in panel (call inside an active `ed_ui_panel_begin`). */
EdBsAction ed_blendspace_draw_panel(EdBlendSpace *bs, EdRig *rig, float dt);

/* Standalone scrollable panel wrapper. */
EdBsAction ed_blendspace_draw(EdBlendSpace *bs, EdRig *rig, EdRect rect,
                              float dt);

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* BOW_ED_BLENDSPACE_H */