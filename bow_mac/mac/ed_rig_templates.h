#ifndef BOW_ED_RIG_TEMPLATES_H
#define BOW_ED_RIG_TEMPLATES_H

/*
 * bow — 1-Click Auto-Rig Templates & Procedural Clip-Polish Kit (`ed_rig_templates.h`)
 *
 *   1. 5 BCR1-ready skeleton templates (all <= ED_MAX_BONES == 28, exact .L/.R
 *      symmetry, clean root at (0,0,0), +Y up, +Z forward, +X left):
 *        - Biped Warrior   (21 bones: 6 midline + L/R 4-bone arms + L/R 3-bone legs + cape)
 *        - Quadruped Beast (22 bones: 10 midline + 4x 3-bone legs)
 *        - Winged Wyvern   (23 bones: 11 midline + L/R 4-bone wings + L/R 2-bone legs)
 *        - Hexapod Beetle  (22 bones: 4 midline + 6x 3-bone legs)
 *        - Floating Archon (17 bones: 6 midline + L/R 3-bone arms + 5 mantle/ribbons)
 *      `ed_rig_tpl_autofit` scales & snaps proportionally to LOD0 AABB +
 *      cross-section centroids, preserves mesh by default, recomputes bind and
 *      inverse-bind matrices, and optionally invokes an `auto_skin` callback.
 *   2. 1-Click Procedural Clip-Polish Operators (undo-friendly before/after hooks):
 *        - Add Breathing (loop-exact integer cycles)
 *        - Add Anticipation & Follow-Through (SO(3) + translation kernel)
 *        - Add Tail/Cape/Wing Overlap (phase-delayed wave + motion lag)
 *        - Add Heavy Hit-React (damped-spring recoil impulse)
 *        - Generate Full 4-Clip Starter Set (idle, run, attack, hit)
 *        - Mirror L->R Skeleton (symmetrizes .R bind-pose bones from .L)
 *   3. 1-Click Export .glb helper (NSTask -> python3 export_glb.py --validate).
 *   4. Compact embeddable `ed_rig_tpl_draw_panel` using `ed_ui`.
 *
 * Invariants:
 *   - Pure C23 / ObjC-ARC ABI. Zero 3-lane vectors (always float[4]).
 *   - Does not depend on game_abi.h, audio_abi.h, or host_mac.h.
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "ed_rig.h"

#ifdef __cplusplus
extern "C" {
#endif

/* -------------------------------------------------------------------------- */
/* 1. Enums & Shared Callback Hooks                                           */
/* -------------------------------------------------------------------------- */

typedef enum : uint8_t {
    ED_RIG_TPL_BIPED     = 0u,
    ED_RIG_TPL_QUADRUPED = 1u,
    ED_RIG_TPL_WYVERN    = 2u,
    ED_RIG_TPL_HEXAPOD   = 3u,
    ED_RIG_TPL_ARCHON    = 4u,
    ED_RIG_TPL_COUNT     = 5u
} EdRigTplKind;

typedef enum : uint8_t {
    ED_RTPL_ACT_NONE        = 0u,
    ED_RTPL_ACT_AUTOFIT     = 1u,
    ED_RTPL_ACT_MIRROR_SKEL = 2u,
    ED_RTPL_ACT_BREATHING   = 3u,
    ED_RTPL_ACT_ANTICIPATE  = 4u,
    ED_RTPL_ACT_OVERLAP     = 5u,
    ED_RTPL_ACT_HIT_REACT   = 6u,
    ED_RTPL_ACT_STARTER_SET = 7u,
    ED_RTPL_ACT_EXPORT_GLB  = 8u
} EdRigTplAction;

typedef void (*EdRigTplAutoSkinFn)(EdRig *rig, void *user);

typedef struct EdRigTplHooks {
    void  *user;
    void (*before_edit)(void *user, const char *label);
    void (*after_edit)(void *user, bool cancelled);
} EdRigTplHooks;

/* -------------------------------------------------------------------------- */
/* 2. Skeleton Template Descriptors & Auto-Fit                                */
/* -------------------------------------------------------------------------- */

typedef struct EdRigTplBoneSpec {
    const char *name;
    int16_t     parent;     /* -1 for root; strictly < bone index */
    uint8_t     role;       /* EdBoneRole */
    uint8_t     collection; /* 0=core, 1=arms/wings, 2=legs, 3=secondary */
    uint8_t     flags;      /* ED_BF_* */
    uint8_t     side;       /* 0=C, 1=L (+X), 2=R (-X) */
    uint8_t     pad0, pad1;
    float       mass_kg;
    float       head[4];    /* xyz canonical (m), w = capsule radius (m) */
    float       tail[4];    /* xyz canonical (m), w = capsule radius (m) */
} EdRigTplBoneSpec;

typedef struct EdRigTplInfo {
    const char             *name;
    const char             *short_label;
    const char             *summary;
    uint32_t                bone_count;   /* strictly <= ED_MAX_BONES (28) */
    uint32_t                head_bone;
    EdBodyPlan              body_plan;
    bool                    is_floating;
    bool                    is_upright;
    uint8_t                 pad0;
    float                   ref_size[4];  /* width, height, depth (m), w = 0 */
    const EdRigTplBoneSpec *bones;
} EdRigTplInfo;

typedef struct EdRigTplFitOpts {
    bool                preserve_mesh;     /* default true */
    bool                snap_centroids;    /* default true (LOD0 cross-sections) */
    bool                snap_feet_ground;  /* default true (non-floating rigs) */
    bool                uniform_scale;     /* default false (aspect-clamped AABB) */
    bool                run_auto_skin;     /* default true */
    bool                auto_detect_ik;    /* default true */
    bool                gen_starter_clips; /* default false (clean rest clips) */
    bool                enforce_symmetry;  /* default true (exact .L/.R mirror) */
    float               centroid_blend;    /* [0, 1], default 0.65f */
    float               target_height_m;   /* fallback when no LOD0; <=0 => ref */
    EdRigTplAutoSkinFn  auto_skin;         /* optional; NULL => ed_skin_autoskin */
    void               *auto_skin_user;
    void               *user;
    void              (*before_edit)(void *user, const char *label);
    void              (*after_edit)(void *user, bool cancelled);
} EdRigTplFitOpts;

const EdRigTplInfo *ed_rig_tpl_get_info(EdRigTplKind kind);
const char         *ed_rig_tpl_name(EdRigTplKind kind);
EdRigTplKind        ed_rig_tpl_guess_kind(const EdRig *rig);
EdRigTplFitOpts     ed_rig_tpl_default_fit_opts(void);

/* Fits `kind` onto `rig` (using LOD0 AABB + cross-section centroids when
 * present), recomputes topo/mirror/bind/inv_bind, resizes clips to match the
 * new bone_count, and optionally auto-skins. `opts` may be NULL. */
bool ed_rig_tpl_autofit(EdRig *rig, EdRigTplKind kind, const EdRigTplFitOpts *opts);

/* -------------------------------------------------------------------------- */
/* 3. 1-Click Procedural Clip-Polish & Skeleton Symmetry Operators            */
/* -------------------------------------------------------------------------- */

typedef struct EdTplBreathOpts {
    uint32_t cycles;     /* integer loop-exact cycles >= 1 (default 1) */
    float    amp_deg;    /* chest/spine pitch amplitude deg (default 2.4f) */
    float    scale_amp;  /* radial X/Z chest expansion (default 0.025f) */
    float    asymmetry;  /* inhale/exhale skew [-0.4, 0.4] (default 0.12f) */
    float    phase_rad;  /* phase offset (default 0.0f) */
    uint32_t bone_mask;  /* 0 = auto chest/spine/neck/head/clavicles */
} EdTplBreathOpts;

typedef struct EdTplAnticOpts {
    float    anticipation;  /* pre-motion dip [0, 1] (default 0.22f) */
    float    overshoot;     /* post-motion overshoot [0, 1] (default 0.28f) */
    int32_t  radius_frames; /* lookahead/lag frames 1..8 (default 2) */
    uint32_t bone_mask;     /* 0 = whole clip (all non-root bones) */
} EdTplAnticOpts;

typedef struct EdTplOverlapOpts {
    int32_t  root_bone;     /* -1 = auto tail/cape/mantle/ribbon/wing chains */
    float    amp_deg;       /* tip wave amplitude deg (default 14.0f) */
    float    phase_lag_rad; /* phase delay per link down chain (default 0.65f) */
    float    lag_frames;    /* existing-motion delay per link [0, 6] (default 1.5f) */
    uint32_t cycles;        /* integer wave cycles >= 1 (default 1) */
    uint8_t  axis;          /* 0=auto, 1=X(pitch), 2=Y(yaw), 3=Z(roll) */
    uint8_t  pad[3];
} EdTplOverlapOpts;

typedef struct EdTplHitReactOpts {
    uint32_t impact_frame;  /* frame of impact (default 1) */
    float    impulse_deg;   /* peak pitch-back recoil deg (default 24.0f) */
    float    knockback_m;   /* pelvis -Z recoil (m); <=0 => auto 0.06 * height */
    float    freq_hz;       /* damped spring frequency (default 3.8f) */
    float    damping;       /* damping ratio zeta in (0.05, 0.99] (default 0.42f) */
    float    yaw_twist_deg; /* asymmetric yaw twist deg (default 8.0f) */
    uint32_t bone_mask;     /* 0 = whole body weighted by role */
} EdTplHitReactOpts;

EdTplBreathOpts   ed_rig_tpl_default_breath_opts(void);
EdTplAnticOpts    ed_rig_tpl_default_antic_opts(void);
EdTplOverlapOpts  ed_rig_tpl_default_overlap_opts(void);
EdTplHitReactOpts ed_rig_tpl_default_hit_react_opts(void);

bool ed_rig_tpl_add_breathing(EdRig *rig, uint32_t clip_idx,
                              const EdTplBreathOpts *opts,
                              const EdRigTplHooks *hooks);

bool ed_rig_tpl_add_anticipation(EdRig *rig, uint32_t clip_idx,
                                 const EdTplAnticOpts *opts,
                                 const EdRigTplHooks *hooks);

bool ed_rig_tpl_add_overlap(EdRig *rig, uint32_t clip_idx,
                            const EdTplOverlapOpts *opts,
                            const EdRigTplHooks *hooks);

bool ed_rig_tpl_add_hit_react(EdRig *rig, uint32_t clip_idx,
                              const EdTplHitReactOpts *opts,
                              const EdRigTplHooks *hooks);

/* Generates all 4 BCR1 starter clips (idle, run, attack, hit) tailored to `kind`
 * (pass ED_RIG_TPL_COUNT to auto-detect from `rig`). */
bool ed_rig_tpl_gen_starter_set(EdRig *rig, EdRigTplKind kind,
                                const EdRigTplHooks *hooks);

/* Symmetrizes .R (and _R / _FR_ / _MR_ / _HR_) bind-pose bones from .L.
 * Returns the number of right-side bones updated. */
uint32_t ed_rig_tpl_mirror_skeleton_lr(EdRig *rig, bool snap_midline_x,
                                       bool preserve_deform,
                                       const EdRigTplHooks *hooks);

/* -------------------------------------------------------------------------- */
/* 4. 1-Click glTF 2.0 `.glb` Export Helper                                   */
/* -------------------------------------------------------------------------- */

/* Launches `python3 <tools_dir>/export_glb.py <cjson_path> --out <out_glb_path>
 * --validate` via NSTask. Emits an `ed_ui_toast` when `show_toast` is true. */
bool ed_rig_tpl_export_glb(const char *tools_dir,
                           const char *cjson_path,
                           const char *out_glb_path,
                           bool show_toast,
                           char *out_msg, size_t out_msg_cap);

/* -------------------------------------------------------------------------- */
/* 5. Compact Embeddable `ed_ui` Panel                                        */
/* -------------------------------------------------------------------------- */

typedef struct EdRigTplState {
    int32_t sel_kind;               /* EdRigTplKind */
    int32_t active_tab;             /* 0=Rig, 1=Polish, 2=Export */
    bool    preserve_mesh;
    bool    snap_centroids;
    bool    snap_feet_ground;
    bool    uniform_scale;
    bool    run_auto_skin;
    bool    gen_starter_on_fit;
    bool    mirror_snap_mid;
    bool    mirror_preserve_deform;
    float   centroid_blend;

    /* Polish controls */
    int32_t breath_cycles;
    float   breath_amp_deg;
    float   antic_amt;
    float   overshoot_amt;
    float   overlap_amp_deg;
    float   overlap_lag_frames;
    float   hit_impulse_deg;
    int32_t hit_frame;
    bool    polish_sel_only;

    /* Export & status */
    bool    status_is_err;
    uint8_t pad0, pad1;
    char    out_glb_path[256];
    char    status[160];
} EdRigTplState;

typedef struct EdRigTplCtx {
    EdRig              *rig;
    uint32_t            clip_idx;
    uint32_t            sel_mask;
    int32_t             active_bone;    /* -1 if none */
    const char         *tools_dir;      /* nullable => "tools" */
    const char         *cjson_path;     /* nullable => <source_dir>/<name>.cjson */
    EdRigTplAutoSkinFn  auto_skin;      /* optional override */
    void               *auto_skin_user;
    void               *user;
    void              (*before_edit)(void *user, const char *label);
    void              (*after_edit)(void *user, bool cancelled);
} EdRigTplCtx;

void           ed_rig_tpl_state_init(EdRigTplState *st);
EdRigTplAction ed_rig_tpl_draw_panel(EdRigTplState *st, const EdRigTplCtx *ctx);

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* BOW_ED_RIG_TEMPLATES_H */