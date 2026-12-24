#ifndef BOW_ED_ANIM_TOOLS_H
#define BOW_ED_ANIM_TOOLS_H

/*
 * bow Wave 9 — Advanced Animation Tooling Pack (`ed_anim_tools.h`)
 *
 *   1. Pose Library & Live Pose Blender (with -50%..+150% geodesic overshoot,
 *      5 starter poses via ed_pose_lib_seed_defaults, atomic poses.json I/O).
 *   2. 1-Click Smart Keyframe Reducer (iterative error-bounded RDP per bone
 *      track, preserving endpoints, locked keys, local extrema & foot contacts).
 *   3. Cross-Creature Animation Retargeter (semantic auto-map + manual pair
 *      override, rest-pose rotation delta conjugation, hip/limb scaling).
 *   4. Animation Event Markers (<= 32/clip, atomic events.json I/O, 1-click
 *      auto-detect footsteps, and clip-to-clip crossfade blend preview).
 *   5. Compact `ed_anim_tools_draw_panel` widget section for `ed_ws_anim.m`.
 *
 * Invariants:
 *   - Pure C23 / ObjC-ARC ABI. Zero 3-lane vectors (always float[4]).
 *   - Sidecars are `poses.json` and `events.json` (NEVER `*.cjson`).
 *   - Atomic writes delegate to `ed_bcr_write_atomic` (mkstemp + fsync + rename).
 *   - `EdAnimToolsState` is ~110 KB; store as static or heap-allocated.
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "ed_rig.h"

#ifdef __cplusplus
extern "C" {
#endif

/* -------------------------------------------------------------------------- */
/* 1. Constants & Enums                                                       */
/* -------------------------------------------------------------------------- */

#define ED_POSE_LIB_SCHEMA         1u
#define ED_POSE_LIB_MAX            32u
#define ED_POSE_NAME_CAP           32u
#define ED_POSE_BLEND_MIN          (-0.5f) /* -50% overshoot */
#define ED_POSE_BLEND_MAX          1.5f    /* +150% overshoot */

#define ED_REDUCE_DEFAULT_POS_M    0.004f
#define ED_REDUCE_DEFAULT_ROT_DEG  0.75f
#define ED_REDUCE_DEFAULT_SCALE    0.01f

#define ED_ANIM_EVENTS_SCHEMA      1u
#define ED_ANIM_MAX_EVENTS         32u
#define ED_ANIM_EVENT_LABEL_CAP    32u
#define ED_ANIM_EVENT_NO_BONE      0xFFu

typedef enum : uint8_t {
    ED_RT_NONE = 0u,
    /* Midline */
    ED_RT_ROOT,
    ED_RT_PELVIS,
    ED_RT_SPINE,
    ED_RT_SPINE2,
    ED_RT_CHEST,
    ED_RT_NECK,
    ED_RT_NECK2,
    ED_RT_HEAD,
    ED_RT_JAW,
    ED_RT_TAIL1,
    ED_RT_TAIL2,
    ED_RT_TAIL3,
    ED_RT_TAIL4,
    /* Front limbs / arms */
    ED_RT_CLAV_L,
    ED_RT_CLAV_R,
    ED_RT_F_UPPER_L,
    ED_RT_F_UPPER_R,
    ED_RT_F_LOWER_L,
    ED_RT_F_LOWER_R,
    ED_RT_F_END_L,
    ED_RT_F_END_R,
    /* Mid limbs (hexapods) */
    ED_RT_M_UPPER_L,
    ED_RT_M_UPPER_R,
    ED_RT_M_LOWER_L,
    ED_RT_M_LOWER_R,
    /* Hind limbs / legs */
    ED_RT_H_UPPER_L,
    ED_RT_H_UPPER_R,
    ED_RT_H_LOWER_L,
    ED_RT_H_LOWER_R,
    ED_RT_H_HOCK_L,
    ED_RT_H_HOCK_R,
    ED_RT_H_END_L,
    ED_RT_H_END_R,
    /* Wings */
    ED_RT_WING1_L,
    ED_RT_WING1_R,
    ED_RT_WING2_L,
    ED_RT_WING2_R,
    ED_RT_WING3_L,
    ED_RT_WING3_R,
    ED_RT_WING4_L,
    ED_RT_WING4_R,
    ED_RT_SLOT_COUNT
} EdRetargetSlot;

typedef enum : uint8_t {
    ED_EVT_FOOTSTEP   = 0u,
    ED_EVT_STRIKE     = 1u,
    ED_EVT_ROAR       = 2u,
    ED_EVT_VFX_BURST  = 3u,
    ED_EVT_WING_FLAP  = 4u,
    ED_EVT_WHOOSH     = 5u,
    ED_EVT_CUSTOM     = 6u,
    ED_EVT_KIND_COUNT = 7u
} EdAnimEventKind;

typedef enum : uint8_t {
    ED_AT_ACT_NONE              = 0u,
    ED_AT_ACT_POSE_BLENDED      = 1u,
    ED_AT_ACT_POSE_CAPTURED     = 2u,
    ED_AT_ACT_POSE_SAVED        = 3u,
    ED_AT_ACT_KEYS_REDUCED      = 4u,
    ED_AT_ACT_RETARGETED        = 5u,
    ED_AT_ACT_EVENTS_CHANGED    = 6u,
    ED_AT_ACT_EVENTS_SAVED      = 7u,
    ED_AT_ACT_CROSSFADE_CHANGED = 8u,
    ED_AT_ACT_JUMP_FRAME        = 9u
} EdAnimToolsAction;

/* -------------------------------------------------------------------------- */
/* 2. Pose Library & Live Pose Blender                                        */
/* -------------------------------------------------------------------------- */

typedef struct ED_ALIGN16 EdSavedPose {
    char      name[ED_POSE_NAME_CAP];
    uint32_t  bone_count;
    uint32_t  bone_mask;   /* 28-bit mask of captured bones */
    uint8_t   is_default;
    uint8_t   pad0[3];
    uint32_t  pad1;
    EdKeyTrks local[ED_MAX_BONES];
} EdSavedPose;

typedef struct EdPoseLib {
    char        creature[32];
    uint32_t    count;
    int32_t     selected;  /* -1 if none */
    bool        dirty;
    uint8_t     pad[7];
    EdSavedPose poses[ED_POSE_LIB_MAX];
} EdPoseLib;

void     ed_pose_lib_init(EdPoseLib *lib, const char *creature_name);
void     ed_pose_lib_clear(EdPoseLib *lib);
int      ed_pose_lib_find(const EdPoseLib *lib, const char *name);
int      ed_pose_lib_capture_sample(EdPoseLib *lib, const EdPoseSample *sample,
                                    uint32_t bone_mask, const char *name);
int      ed_pose_lib_capture(EdPoseLib *lib, const EdRig *rig, uint32_t clip_idx,
                             uint32_t frame, uint32_t bone_mask, const char *name);
bool     ed_pose_lib_remove(EdPoseLib *lib, uint32_t idx);

/* Seeds 5 tasteful starter poses: Rest, Low Crouch, Proud/Roar,
 * Coiled Anticipation, Sharp Recoil. Returns number of poses written. */
uint32_t ed_pose_lib_seed_defaults(EdPoseLib *lib, const EdRig *rig);

/* Builds `<assets_dir>/creatures/<creature_name>/poses.json`. */
void     ed_pose_lib_default_path(const char *assets_dir, const char *creature_name,
                                  char *out, size_t out_cap);
bool     ed_pose_lib_save(const EdPoseLib *lib, const EdRig *rig_opt, const char *path,
                          bool full_fsync, char *err, size_t err_cap);
bool     ed_pose_lib_load(EdPoseLib *lib, const EdRig *rig_opt, const char *path,
                          char *err, size_t err_cap);

/* Unclamped TRKS blend (supports overshoot e.g. w in [-0.5, +1.5] via geodesic
 * quaternion slerp/extrapolation and log-space positive scale blending). */
void     ed_anim_blend_key(const EdKeyTrks *a, const EdKeyTrks *b, float w, EdKeyTrks *out);

/* Blends two poses (also used for clip-to-clip crossfade preview).
 * `bone_mask == 0` blends all bones. If `rig != NULL`, recomputes model/skin FK. */
void     ed_anim_blend_poses(const EdRig *rig, const EdPoseSample *a, const EdPoseSample *b,
                             float w, uint32_t bone_mask, EdPoseSample *out);

void     ed_pose_lib_blend_sample(const EdRig *rig, const EdPoseSample *base,
                                  const EdSavedPose *target, float w,
                                  uint32_t bone_mask, EdPoseSample *out);

/* Writes blended pose into `rig->clips[clip_idx]` at `frame` from immutable
 * `base_snap` (if NULL, evaluates current frame first). */
void     ed_pose_lib_apply_blend(EdRig *rig, uint32_t clip_idx, uint32_t frame,
                                 const EdPoseSample *base_snap, const EdSavedPose *target,
                                 float w, uint32_t bone_mask);

/* -------------------------------------------------------------------------- */
/* 3. 1-Click Smart Keyframe Reducer                                          */
/* -------------------------------------------------------------------------- */

typedef struct EdKeyReduceCfg {
    float    max_pos_err_m;     /* default 0.004 m */
    float    max_rot_err_deg;   /* default 0.75 deg */
    float    max_scale_err;     /* default 0.01 */
    uint32_t bone_mask;         /* 0 => all bones */
    bool     preserve_extrema;  /* keep prominent local extrema */
    bool     preserve_contacts; /* keep foot y-minima & pin span endpoints */
    bool     preserve_locked;   /* keep ED_KF_LOCK keys */
    bool     allow_smooth_ease; /* pick ED_EASE_SMOOTH when it beats linear */
    bool     dry_run;           /* compute stats without mutating clip */
    uint8_t  pad[3];
} EdKeyReduceCfg;

typedef struct EdKeyReduceStats {
    uint32_t keys_before;
    uint32_t keys_after;
    uint32_t bones_processed;
    uint32_t extrema_kept;
    float    max_pos_err_m;
    float    max_rot_err_deg;
    float    max_scale_err;
    float    reduction_pct;
    uint32_t per_bone_before[ED_MAX_BONES];
    uint32_t per_bone_after[ED_MAX_BONES];
} EdKeyReduceStats;

EdKeyReduceCfg   ed_anim_reduce_default_cfg(void);

/* Pure per-track iterative RDP decimator. Returns number of kept keyframes.
 * `out_seg_ease` is optional (len `frames`); if non-NULL, picks LINEAR vs SMOOTH. */
uint32_t         ed_anim_reduce_track(const EdKeyTrks *src, uint32_t frames,
                                      const bool *must_keep,
                                      float max_pos_err_m, float max_rot_err_deg,
                                      float max_scale_err,
                                      bool *out_keep, EdEase *out_seg_ease,
                                      float *out_max_pos_err, float *out_max_rot_err,
                                      float *out_max_scale_err);

/* Simplifies `rig->clips[clip_idx]` base layer in place (unless cfg->dry_run). */
EdKeyReduceStats ed_anim_reduce_clip(EdRig *rig, uint32_t clip_idx,
                                     const EdKeyReduceCfg *cfg);

/* -------------------------------------------------------------------------- */
/* 4. Cross-Creature Animation Retargeter                                     */
/* -------------------------------------------------------------------------- */

typedef struct EdRetargetMap {
    int16_t  dst_to_src[ED_MAX_BONES]; /* -1 if unmapped */
    uint8_t  dst_slot[ED_MAX_BONES];   /* EdRetargetSlot */
    uint8_t  src_slot[ED_MAX_BONES];   /* EdRetargetSlot */
    uint32_t manual_mask;              /* bit d set if manually overridden */
    uint32_t mapped_count;
    float    hip_scale;                /* dst_hip_h / src_hip_h */
    float    scale_override;           /* 0 => auto hip_scale; >0 => explicit */
    float    limb_scale[ED_MAX_BONES]; /* per-dst-bone length ratio */
    bool     transfer_root_trans;      /* default true */
    bool     transfer_limb_trans;      /* default false */
    bool     transfer_scale;           /* default false */
    bool     preserve_sparse;          /* default true */
} EdRetargetMap;

EdRetargetSlot ed_retarget_classify_bone(const EdBone *bone);
const char    *ed_retarget_slot_name(EdRetargetSlot slot);
uint32_t       ed_retarget_auto_map(const EdRig *src, const EdRig *dst, EdRetargetMap *out);
void           ed_retarget_set_pair(EdRetargetMap *map, const EdRig *src, const EdRig *dst,
                                    uint32_t dst_bone, int16_t src_bone);
void           ed_retarget_clear_override(EdRetargetMap *map, const EdRig *src,
                                          const EdRig *dst, uint32_t dst_bone);

/* Transfers `src->clips[src_clip_idx]` into a newly allocated editable `out_clip`
 * sized for `dst` (caller owns buffers; release with `ed_retarget_free_clip`). */
bool           ed_retarget_clip(const EdRig *src, uint32_t src_clip_idx,
                                const EdRig *dst, const EdRetargetMap *map,
                                EdClip *out_clip, char *err, size_t err_cap);
void           ed_retarget_free_clip(EdClip *clip);

/* Convenience: retargets and installs into `dst->clips[dst_clip_idx]`, freeing
 * the previous clip buffers and re-evaluating `baked_f16`. */
bool           ed_retarget_apply_to_rig(const EdRig *src, uint32_t src_clip_idx,
                                        EdRig *dst, uint32_t dst_clip_idx,
                                        const EdRetargetMap *map,
                                        char *err, size_t err_cap);

/* -------------------------------------------------------------------------- */
/* 5. Animation Event Markers & Crossfade Preview                             */
/* -------------------------------------------------------------------------- */

typedef struct EdAnimEvent {
    uint32_t frame;
    uint8_t  kind;     /* EdAnimEventKind */
    uint8_t  bone_idx; /* 0..ED_MAX_BONES-1, or ED_ANIM_EVENT_NO_BONE */
    uint8_t  pad0, pad1;
    char     label[ED_ANIM_EVENT_LABEL_CAP];
} EdAnimEvent;

typedef struct EdClipEvents {
    EdAnimEvent items[ED_ANIM_MAX_EVENTS];
    uint32_t    count;
} EdClipEvents;

typedef struct EdAnimEventSet {
    char         creature[32];
    EdClipEvents clips[BCR_CLIP_COUNT];
    bool         dirty;
    uint8_t      pad[3];
} EdAnimEventSet;

const char *ed_anim_event_kind_name(EdAnimEventKind kind);
bool        ed_anim_event_parse_kind(const char *s, EdAnimEventKind *out_kind);
uint32_t    ed_anim_event_kind_color(EdAnimEventKind kind);

void        ed_anim_events_init(EdAnimEventSet *set, const char *creature_name);
int         ed_anim_events_add(EdClipEvents *ce, uint32_t frame, EdAnimEventKind kind,
                               uint8_t bone_idx, const char *label);
bool        ed_anim_events_remove(EdClipEvents *ce, uint32_t idx);
void        ed_anim_events_clear_kind(EdClipEvents *ce, EdAnimEventKind kind);
void        ed_anim_events_sort(EdClipEvents *ce);

/* Builds `<assets_dir>/creatures/<creature_name>/events.json`. */
void        ed_anim_events_default_path(const char *assets_dir, const char *creature_name,
                                        char *out, size_t out_cap);
bool        ed_anim_events_save(const EdAnimEventSet *set, const EdRig *rig_opt,
                                const char *path, bool full_fsync, char *err, size_t err_cap);
bool        ed_anim_events_load(EdAnimEventSet *set, const EdRig *rig_opt,
                                const char *path, char *err, size_t err_cap);

/* Detects local model-space y-minima of foot/paw/hoof bones across a clip.
 * Returns number of FOOTSTEP markers added. */
uint32_t    ed_anim_events_auto_footsteps(const EdRig *rig, uint32_t clip_idx,
                                          EdClipEvents *out_events, bool replace_existing);

/* Evaluates clip_a@frame_a and clip_b@frame_b and blends via ed_anim_blend_poses. */
bool        ed_anim_crossfade_preview(const EdRig *rig,
                                      uint32_t clip_a, float frame_a,
                                      uint32_t clip_b, float frame_b,
                                      float alpha, uint32_t bone_mask,
                                      EdPoseSample *out);

/* -------------------------------------------------------------------------- */
/* 6. Compact Embeddable `ed_ui` Panel Section                                */
/* -------------------------------------------------------------------------- */

typedef struct EdAnimToolsState {
    EdPoseLib        poses;
    EdAnimEventSet   events;
    EdRetargetMap    retarget;
    EdKeyReduceCfg   reduce_cfg;
    EdKeyReduceStats last_reduce;
    EdPoseSample     blend_base;
    EdPoseSample     xfade_pose;
    EdRig            rt_src_rig;

    int32_t  active_tab;       /* 0=Poses, 1=Reduce, 2=Retarget, 3=Events */
    float    blend_pct;        /* -50..+150 */
    bool     blend_dragging;
    bool     blend_sel_only;
    bool     has_last_reduce;
    bool     reduce_sel_only;

    int32_t  rt_src_arch;
    int32_t  rt_src_clip;
    int32_t  rt_loaded_arch;   /* -1 if none */
    int32_t  rt_dst_bone_sel;
    bool     rt_src_loaded;
    bool     rt_map_valid;

    bool     xfade_enabled;
    bool     status_is_err;
    int32_t  xfade_clip_b;
    float    xfade_alpha;      /* 0..1 */

    int32_t  evt_kind_sel;
    char     pose_name_buf[ED_POSE_NAME_CAP];
    char     evt_label_buf[ED_ANIM_EVENT_LABEL_CAP];
    char     loaded_creature[32];
    char     status[128];
} EdAnimToolsState;

typedef struct EdAnimToolsCtx {
    EdRig      *rig;
    const char *assets_dir;      /* nullable => "assets" */
    uint32_t    clip_idx;
    uint32_t    frame;
    float       frame_f;
    uint32_t    sel_mask;
    int32_t     active_bone;     /* -1 if none */
    uint32_t   *out_jump_frame;  /* optional; written on ED_AT_ACT_JUMP_FRAME */
    void       *user;
    void      (*on_before_edit)(void *user, const char *label);
    void      (*on_after_edit)(void *user, bool cancelled);
} EdAnimToolsCtx;

void              ed_anim_tools_init(EdAnimToolsState *st);
void              ed_anim_tools_shutdown(EdAnimToolsState *st);
void              ed_anim_tools_sync_rig(EdAnimToolsState *st, const EdRig *rig,
                                         const char *assets_dir);

/* Call inside an active `ed_ui` panel (ed_ui uses global immediate-mode state). */
EdAnimToolsAction ed_anim_tools_draw_panel(EdAnimToolsState *st, const EdAnimToolsCtx *ctx);

ED_SA(sizeof(EdAnimEvent) == 40, "EdAnimEvent");
ED_SA(ED_ALIGNOF(EdSavedPose) == 16, "EdSavedPose align");

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* BOW_ED_ANIM_TOOLS_H */