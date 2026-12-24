#ifndef BOW_ED_RIG_H
#define BOW_ED_RIG_H

/*
 * bow Wave 8 — Rigging, Animation, IK/Pins, Skinning, Procedural & BCR1 Baker Contract
 *
 * Key invariants:
 *   - ED_MAX_BONES == BCR_MAX_BONES == 28 (fits in one uint32_t bone mask).
 *   - ED_MAX_ARCHES == 8 (5 core + dawn_sentinel, dawn_stag, rift_archon).
 *   - Single EdBone[28] shared across 3 instant lenses: Pose (1), Bind (2), Weight (3).
 *   - Gauge-invariant TRKS decomposition: D_b = B_b^-1 * M_p^-1 * M_b * B_b = [R*U | t],
 *     with lossless orig_m34 passthrough when !(flags & ED_KF_DIRTY) and no ancestor dirty.
 *   - Sidecar is `<name>.rig.json` — NEVER name backups/sidecars `*.cjson`
 *     (pack_creatures.py runs rglob("*.cjson")).
 *   - Half-open loops: bake 0..N-1 (fc=N) when loop==1; 0..N (fc=N+1) for one-shots.
 *   - Canonicalize -0.0f -> +0.0f before FP16 conversion; clamp to [-65504, 65504].
 *   - Zero 3-lane vectors. Pure C23 compatible; Metal overlay hooks guarded by __OBJC__.
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "ed_anim_abi.h"
#include "creature_pack.h" /* BCR_MAX_BONES=28, BCR_LOD_COUNT=3, BCR_CLIP_COUNT=4 */

#ifdef __cplusplus
extern "C" {
#endif

ED_SA(ED_MAX_BONES == BCR_MAX_BONES, "ED_MAX_BONES must match BCR_MAX_BONES");

#define ED_RIG_GIMBAL_WARN_DEG   81.4f
#define ED_RIG_ROTLERP_WARN_DEG  35.0f  /* >35 deg/frame matrix-lerp shrink warning */
#define ED_RIG_SOFT_IK_DEFAULT   0.06f  /* ds = 0.06 * Lmax */
#define ED_RIG_MAX_CLIP_FRAMES   512u
#define ED_RIG_MAX_SCRATCH_TAKES 8u
#define ED_RIG_CLIP_IDLE         0u
#define ED_RIG_CLIP_RUN          1u
#define ED_RIG_CLIP_ATTACK       2u
#define ED_RIG_CLIP_HIT          3u

/* -------------------------------------------------------------------------- */
/* 1. Enums & Bitflags                                                        */
/* -------------------------------------------------------------------------- */

typedef enum : uint8_t {
    ED_LENS_POSE   = 0u, /* key 1 */
    ED_LENS_BIND   = 1u, /* key 2 */
    ED_LENS_WEIGHT = 2u  /* key 3 */
} EdRigLens;

typedef enum : uint8_t {
    ED_PIV_SIDECAR   = 0u, /* <name>.rig.json (authoritative) */
    ED_PIV_GLB       = 1u, /* sibling <name>.glb skins[0].joints */
    ED_PIV_KINEMATIC = 2u, /* least-squares fixed-point solver */
    ED_PIV_CENTROID  = 3u  /* weighted vertex/seam centroid fallback */
} EdPivotSrc;

typedef enum : uint8_t {
    ED_ROLE_NONE   = 0u,
    ED_ROLE_ROOT   = 1u,
    ED_ROLE_SPINE  = 2u,
    ED_ROLE_HEAD   = 3u,
    ED_ROLE_TAIL   = 4u,
    ED_ROLE_LIMB   = 5u,
    ED_ROLE_FOOT   = 6u,
    ED_ROLE_WING   = 7u,
    ED_ROLE_PROP   = 8u
} EdBoneRole;

typedef enum : uint8_t {
    ED_INTERP_SQUAD = 0u,
    ED_INTERP_SLERP = 1u,
    ED_INTERP_STEP  = 2u,
    ED_INTERP_VIEW  = 3u
} EdRotInterp;

typedef enum : uint8_t {
    ED_EASE_CUSTOM     = 0u,
    ED_EASE_LINEAR     = 1u,
    ED_EASE_SMOOTH     = 2u,
    ED_EASE_SNAPPY     = 3u,
    ED_EASE_ANTICIPATE = 4u,
    ED_EASE_OVERSHOOT  = 5u,
    ED_EASE_BOUNCE     = 6u,
    ED_EASE_STEP       = 7u,
    ED_EASE_COUNT      = 8u
} EdEase;

typedef enum : uint8_t {
    ED_HANDLE_AUTO_CLAMP = 0u, /* Fritsch-Carlson */
    ED_HANDLE_ALIGNED    = 1u,
    ED_HANDLE_FREE       = 2u,
    ED_HANDLE_VECTOR     = 3u,
    ED_HANDLE_FLAT       = 4u
} EdHandleMode;

typedef enum : uint8_t {
    ED_KK_NORMAL    = 0u,
    ED_KK_BREAKDOWN = 1u,
    ED_KK_EXTREME   = 2u,
    ED_KK_HOLD      = 3u
} EdKeyKind;

typedef enum : uint8_t {
    ED_RV_EXPMAP       = 0u,
    ED_RV_SWING_TWIST  = 1u,
    ED_RV_EULER_UNWRAP = 2u
} EdRotView;

typedef enum : uint8_t {
    ED_LAYER_KIND_BASE     = 0u,
    ED_LAYER_KIND_OVERRIDE = 1u,
    ED_LAYER_KIND_ADDITIVE = 2u,
    ED_LAYER_KIND_SPRING   = 3u
} EdLayerKind;

typedef enum : uint8_t {
    ED_PLAN_BIPED   = 0u,
    ED_PLAN_QUAD    = 1u,
    ED_PLAN_HEXAPOD = 2u,
    ED_PLAN_WINGED  = 3u
} EdBodyPlan;

typedef enum : uint8_t {
    ED_GAIT_DEFAULT = 0u,
    ED_GAIT_WALK    = 1u,
    ED_GAIT_TROT    = 2u,
    ED_GAIT_GALLOP  = 3u,
    ED_GAIT_TRIPOD  = 4u,
    ED_GAIT_FLAP    = 5u,
    ED_GAIT_GLIDE   = 6u
} EdGaitStyle;

typedef enum : uint8_t {
    ED_SPRING_OFF    = 0u,
    ED_SPRING_TAIL   = 1u,
    ED_SPRING_EAR    = 2u,
    ED_SPRING_WING   = 3u,
    ED_SPRING_FLESH  = 4u,
    ED_SPRING_ARMOR  = 5u,
    ED_SPRING_TENDRIL = 6u,
    ED_SPRING_COUNT  = 7u
} EdSpringPreset;

typedef enum : uint8_t {
    ED_FALLOFF_FLAT     = 0u,
    ED_FALLOFF_BELL     = 1u,
    ED_FALLOFF_RAMP_IN  = 2u,
    ED_FALLOFF_RAMP_OUT = 3u
} EdFalloffKind;

typedef enum : uint8_t {
    ED_SBRUSH_ADD     = 0u,
    ED_SBRUSH_SUB     = 1u,
    ED_SBRUSH_REPLACE = 2u,
    ED_SBRUSH_SMOOTH  = 3u,
    ED_SBRUSH_AVERAGE = 4u
} EdSkinBrushMode;

typedef enum : uint8_t {
    ED_ARC_SPACE_WORLD      = 0u,
    ED_ARC_SPACE_ROOT_LOCAL = 1u,
    ED_ARC_SPACE_PARENT     = 2u
} EdArcSpace;

typedef enum : uint8_t {
    ED_ONION_OFF      = 0u,
    ED_ONION_FRAMES   = 1u,
    ED_ONION_KEYS     = 2u,
    ED_ONION_CYCLE    = 3u
} EdOnionMode;

/* EdKeyTrks.flags */
enum : uint8_t {
    ED_KF_DIRTY  = 1u << 0,
    ED_KF_SPARSE = 1u << 1,
    ED_KF_SEL    = 1u << 2,
    ED_KF_LOCK   = 1u << 3,
    ED_KF_LONG   = 1u << 4
};

/* EdBone.flags */
enum : uint8_t {
    ED_BF_DEFORM    = 1u << 0,
    ED_BF_LOCKED    = 1u << 1,
    ED_BF_HIDDEN    = 1u << 2,
    ED_BF_TRAIL     = 1u << 3,
    ED_BF_CONNECTED = 1u << 4
};

/* EdPinSpan.flags */
enum : uint8_t {
    ED_PIN_POS      = 1u << 0,
    ED_PIN_ROT      = 1u << 1,
    ED_PIN_GROUND_Y = 1u << 2,
    ED_PIN_USE_TAIL = 1u << 3, /* e.g. blight_beetle tibia */
    ED_PIN_ACTIVE   = 1u << 4
};

/* -------------------------------------------------------------------------- */
/* 2. Core Rig, Keyframe, IK, Pin, Spring & Mesh Structs                      */
/* -------------------------------------------------------------------------- */

typedef struct EdMat34 { /* 48 B, row-major 3x4: dot(row_i, float4(p, 1)) */
    float r[12];
} EdMat34;

typedef struct ED_ALIGN16 EdBone { /* 256 B */
    char     name[32];
    int16_t  parent;         /* -1 for root */
    int16_t  mirror;         /* self if midline */
    uint8_t  pivot_src;      /* EdPivotSrc */
    uint8_t  role;           /* EdBoneRole */
    uint8_t  collection;     /* 0..7 */
    uint8_t  flags;          /* ED_BF_* */
    float    roll;           /* rad */
    float    falloff_p;      /* auto-skin capsule exponent */
    float    weight_scale;   /* auto-skin multiplier */
    float    mass_kg;        /* for CoM & ballistic ghost */
    float    head[4];        /* xyz bind-model (m), w = capsule radius */
    float    tail[4];        /* xyz bind-model (m), w = capsule radius */
    float    rest_rot[4];    /* xyzw unit quat, bind-model */
    EdMat34  bind_local;
    EdMat34  bind_model;
    EdMat34  inv_bind;
    uint32_t pad[2];
} EdBone;

typedef struct ED_ALIGN16 EdKeyTrks { /* 96 B: exact 12-DOF delta-from-rest + ease */
    float   t[4];        /* t.xyz, w = 0 */
    float   q[4];        /* xyzw unit quat */
    float   s[4];        /* s.xyz, w = 1 */
    float   k[4];        /* shear (kxy, kxz, kyz, 0) */
    float   ease_cp[4];  /* 1D cubic Bezier (x1, y1, x2, y2) */
    int32_t tick;        /* frame * ED_ANIM_TPF */
    uint8_t flags;       /* ED_KF_* */
    uint8_t interp;      /* EdRotInterp */
    uint8_t kind;        /* EdKeyKind */
    uint8_t ease;        /* EdEase */
    int8_t  turns;       /* multi-turn winding hint */
    uint8_t handle_in;   /* EdHandleMode */
    uint8_t handle_out;  /* EdHandleMode */
    uint8_t pad0;
    float   tension;
} EdKeyTrks;

typedef struct ED_ALIGN16 EdLimbChain { /* 48 B */
    float   pole_local[4];   /* xyz in parent(root) space, w = pole_dist */
    float   last_v[4];       /* xyz flip-guard, w = soft_frac (default 0.06f) */
    uint8_t root, mid, end, chain_len;
    uint8_t ik_mode;         /* 0=FK, 1=2-bone, 2=FABRIK */
    uint8_t has_manual_pole;
    uint8_t pad0, pad1;
    float   max_stretch;     /* 1.0 = rigid */
    float   pad2;
} EdLimbChain;

typedef struct ED_ALIGN16 EdPinSpan { /* 64 B */
    float    pos_w[4];         /* xyz, w = sole_off (m) */
    float    rot_w[4];         /* xyzw */
    float    treadmill_vel[4]; /* xyz (m/s), w = 0 */
    uint16_t f_start, f_end;   /* inclusive frame range */
    uint8_t  bone, chain_len, flags, pad0;
    uint32_t pad1[2];
} EdPinSpan;

typedef struct ED_ALIGN16 EdSpringCfg { /* 48 B */
    float    freq_hz, damping, gravity, drag_fwd;
    float    lag_sec, max_angle_rad, stretch_amp, weight;
    float    bone_len;
    uint8_t  enabled, twist_lock, preset_id, pad0;
    uint32_t pad1[2];
} EdSpringCfg;

typedef struct ED_ALIGN16 EdBreathCfg { /* 32 B — periodic breath + harmonic noise */
    float    rate_hz, amp_rad, amp_scale, asymmetry;
    float    noise_amp, phase;
    uint32_t bone_mask;
    uint8_t  enabled, harmonics, pad0, pad1;
} EdBreathCfg;

typedef struct EdAnimLayer {
    char       name[24];
    uint32_t   bone_mask;   /* 28-bit mask; 0x0FFFFFFFu = all */
    float      weight;      /* [0, 1] (or >1 for additive) */
    uint8_t    kind;        /* EdLayerKind */
    uint8_t    muted;
    uint8_t    solo;
    uint8_t    locked;
    EdKeyTrks *keys;        /* [frames * bone_count], NULL for Base (uses EdClip.keys) or Spring */
} EdAnimLayer;

typedef struct EdClip {
    char        name[16];
    uint32_t    frames;
    float       fps;
    uint8_t     loop, dirty, rot_view, layer_count;
    uint32_t    preview_f0, preview_f1; /* 0,0 => full range */
    EdKeyTrks  *keys;                   /* [frames * bone_count] base layer */
    float      *orig_m34;               /* [frames * bone_count * 12] lossless passthrough */
    EdAnimLayer layers[ED_MAX_LAYERS];
    EdPinSpan   pins[ED_MAX_PINS];
    uint32_t    pin_count;
    EdSpringCfg springs[ED_MAX_BONES];
    EdBreathCfg breath;
    float       mod_speed;              /* default 1.0 */
    float       mod_exaggerate;         /* Push Pose 0..2.5x via log/exp, default 1.0 */
    float       mod_overlap_s;          /* follow-through lag (s), default 0.0 */
    float       mod_snap;               /* timing snap [0, 1], default 0.0 */
    float       treadmill_vel[4];       /* xyz (m/s), w = 0 */
    uint8_t     mod_pivot, mod_ground_pin, mute_layers, active_layer;
    uint16_t   *baked_f16;              /* [frames * bone_count * 12] cached 3xhalf4 */
} EdClip;

typedef struct ED_ALIGN16 EdLodVert { /* 48 B — unquantized authoring vertex */
    float   pos_ao[4];     /* xyz bind-model (m), w = AO [0, 1] */
    float   nrm[4];        /* xyz unit normal, w = 0 */
    uint8_t color_rgba[4]; /* sRGB RGB, A = roughness */
    uint8_t joints[4];     /* 0..bone_count-1 */
    uint8_t weights[4];    /* sum == 255, sorted descending */
    uint8_t meta[4];       /* mat_id, part_id, emissive, flags */
} EdLodVert;

typedef struct EdLodMesh {
    EdLodVert *verts;
    uint16_t  *indices;
    uint32_t   vert_count;
    uint32_t   index_count;
} EdLodMesh;

typedef struct EdWeldGraph {
    uint32_t  w_count;     /* unique welded positions */
    uint32_t  v_count;     /* LOD0 vertex count */
    uint32_t *v_to_w;      /* [v_count] */
    float    *pos4;        /* [w_count * 4] xyz, w = 1 */
    uint32_t *adj_off;     /* [w_count + 1] CSR offsets */
    uint32_t *adj_nbr;     /* [adj_off[w_count]] */
    float    *adj_len;     /* [adj_off[w_count]] edge lengths (m) */
    uint32_t *island_id;   /* [w_count] connected component */
    uint8_t  *part_id;     /* [w_count] dominant meta[1] */
    uint32_t  island_count;
    void     *bvh;         /* opaque BVH4 owned by ed_skin.c */
} EdWeldGraph;

typedef struct EdRig {
    uint32_t     arch;           /* 0..ED_MAX_ARCHES-1 */
    uint32_t     bone_count;     /* 1..ED_MAX_BONES */
    uint32_t     head_bone;      /* 0..bone_count-1 (blight_beetle == 6!) */
    uint32_t     chain_count;    /* 0..ED_MAX_CHAINS */
    char         name[32];
    char         source_dir[256];
    float        head_local[4];  /* xyz, w = head_r */
    float        bounds_min[4];  /* xyz, w = radius */
    float        bounds_max[4];  /* xyz, w = height */
    EdBone       bones[ED_MAX_BONES];
    uint8_t      topo[ED_MAX_BONES];
    EdLimbChain  chains[ED_MAX_CHAINS];
    EdClip       clips[BCR_CLIP_COUNT];
    EdLodMesh   *lods;           /* [BCR_LOD_COUNT] unquantized */
    EdWeldGraph *weld;           /* LOD0 position-welded graph + BVH4 */
    float       *weights_f32;    /* [weld->w_count * ED_MAX_BONES] dense authoring weights */
    float       *dropped_w;      /* [weld->w_count] mass dropped beyond top-4 */
    uint32_t     mesh_dirty_mask;
    uint32_t     clip_dirty_mask;
    uint32_t     collection_vis_mask; /* bits 0..7 */
    uint32_t     pad0;
    uint64_t     source_hash;
} EdRig;

typedef struct EdPoseSample {
    EdKeyTrks local[ED_MAX_BONES];
    EdMat34   model[ED_MAX_BONES]; /* P_b */
    EdMat34   skin[ED_MAX_BONES];  /* M_b = P_b * B_b^-1 */
    uint32_t  bone_count;
    uint32_t  valid_mask;
} EdPoseSample;

typedef struct EdBcrBakeStats {
    double   fk_ms, pack_ms, disk_ms, upload_ms;
    float    max_mat_err;
    uint32_t f16_diff_count;
    uint32_t total_bytes;
    uint32_t dirty_arch_mask;
    bool     impostor_queued;
    uint8_t  pad0, pad1, pad2;
} EdBcrBakeStats;

typedef struct EdAutoSkinCfg {
    bool  geodesic;
    bool  soft_visibility; /* BVH4 ray occlusion */
    bool  lock_parts;
    bool  rigid_islands;
    int   smooth_passes;   /* default 2 */
    float smooth_lambda;   /* default 0.45 */
    float prune_eps;       /* default 1/255 */
} EdAutoSkinCfg;

typedef struct EdSkinBrushCfg {
    EdSkinBrushMode mode;
    bool            mirror_x;
    bool            auto_normalize;
    bool            respect_locked;
    bool            front_faces_only;
    uint8_t         active_bone;
    uint8_t         pad0, pad1;
    float           radius_m;
    float           strength;      /* [0, 1] */
    float           target_weight; /* for REPLACE */
    float           falloff;       /* inner/outer [0, 1] */
} EdSkinBrushCfg;

/* Sparse per-stroke undo payload: {wid, before[28]} */
typedef struct EdSkinStrokeDelta {
    uint32_t *wids;        /* [count] */
    float    *before;      /* [count * ED_MAX_BONES] */
    float    *posed_snap4; /* [w_count * 4] anti-oscillation snapshot at mouseDown */
    uint32_t  count;
    uint32_t  cap;
    uint32_t  w_count;
    uint32_t  pad0;
} EdSkinStrokeDelta;

typedef struct EdSkinAudit {
    uint32_t unweighted_verts;
    uint32_t over4_verts;       /* dropped_w > 0.05 */
    uint32_t non_255_verts;
    uint32_t unsorted_verts;
    float    max_dropped_w;
    float    max_2bone_err;
} EdSkinAudit;

typedef struct EdGaitCfg {
    EdBodyPlan  plan;
    EdGaitStyle style;
    uint8_t     clip_idx;       /* 0..3 */
    uint8_t     in_place;
    uint32_t    frames;         /* e.g. 24 or 32 */
    float       fps;            /* default 24 */
    float       stride_m;
    float       lift_m;
    float       speed_mps;
    float       body_bob_m;
    float       spine_sway_rad;
} EdGaitCfg;

typedef struct EdFootSkateInfo {
    uint32_t bone;
    float    cur_cm_s;
    float    max_cm_s;
    uint32_t worst_frame;
} EdFootSkateInfo;

typedef struct EdComInfo {
    float pos_w[4];     /* xyz world CoM (m), w = total mass kg */
    float vel_w[4];     /* xyz (m/s), w = speed */
    float proj_gnd[4];  /* xyz plumb-line ground point, w = inside_support (0/1) */
} EdComInfo;

typedef struct EdArcCfg {
    uint32_t   bone_mask;       /* up to ED_MAX_ARC_BONES (8) set bits */
    EdArcSpace space;
    bool       enabled;
    bool       global_speed_scale;
    bool       show_ticks;
    float      width_pt;        /* default 2.25 */
    float      global_max_mps;  /* used when global_speed_scale */
    int32_t    range_before;    /* 0 = full clip */
    int32_t    range_after;
} EdArcCfg;

typedef struct EdOnionCfg {
    EdOnionMode mode;
    uint8_t     past_count;     /* 0..8 */
    uint8_t     future_count;   /* 0..8 (past+future <= ED_MAX_GHOSTS) */
    uint8_t     step_frames;    /* default 2 */
    bool        treadmill_unroll;
    uint8_t     pad0, pad1, pad2;
    float       alpha;          /* default 0.35 */
    float       fresnel_pow;    /* default 2.2 */
} EdOnionCfg;

typedef struct EdAnimOverlayDesc {
    const EdRig     *rig;
    uint32_t         clip_idx;
    float            frame_f;
    float            hero_pos[4];   /* xyz, w = uniform scale */
    float            hero_yaw_rad;
    uint32_t         sel_mask;
    int32_t          active_bone;   /* -1 if none */
    int32_t          hover_bone;    /* -1 if none */
    uint32_t         overlay_flags; /* ED_OVF_* */
    float            bone_alpha;
    EdArcCfg         arc;
    EdOnionCfg       onion;
    EdSkinBrushGpu   skin_brush;
} EdAnimOverlayDesc;

ED_SA(sizeof(EdMat34)     == 48,  "EdMat34");
ED_SA(sizeof(EdBone)      == 256 && ED_ALIGNOF(EdBone)      == 16, "EdBone");
ED_SA(sizeof(EdKeyTrks)   == 96  && ED_ALIGNOF(EdKeyTrks)   == 16, "EdKeyTrks");
ED_SA(sizeof(EdLimbChain) == 48  && ED_ALIGNOF(EdLimbChain) == 16, "EdLimbChain");
ED_SA(sizeof(EdPinSpan)   == 64  && ED_ALIGNOF(EdPinSpan)   == 16, "EdPinSpan");
ED_SA(sizeof(EdSpringCfg) == 48  && ED_ALIGNOF(EdSpringCfg) == 16, "EdSpringCfg");
ED_SA(sizeof(EdBreathCfg) == 32  && ED_ALIGNOF(EdBreathCfg) == 16, "EdBreathCfg");
ED_SA(sizeof(EdLodVert)   == 48  && ED_ALIGNOF(EdLodVert)   == 16, "EdLodVert");

/* -------------------------------------------------------------------------- */
/* 3. ed_rig_* — I/O, Hierarchy, Bind Edits, TRKS Math & Pose Evaluation      */
/* -------------------------------------------------------------------------- */

const char *ed_rig_arch_name(uint32_t arch); /* "ash_wolf" .. "rift_archon" */
bool ed_rig_load(const char *cjson_path, EdRig *out, char *err, size_t err_cap);
bool ed_rig_load_arch(const char *assets_dir, uint32_t arch, EdRig *out, char *err, size_t err_cap);
void ed_rig_free(EdRig *r);
bool ed_rig_save_atomic(const EdRig *r, const char *dir_path, bool full_fsync,
                        char *err, size_t err_cap);
bool ed_rig_save_sidecar(const EdRig *r, const char *rig_json_path, bool full_fsync,
                         char *err, size_t err_cap);
bool ed_rig_verify_roundtrip(const EdRig *r, float *out_max_err, uint32_t *out_f16_diffs);
bool ed_rig_validate(const EdRig *r, char *err, size_t err_cap);

bool ed_rig_rebuild_topo(EdRig *r);
void ed_rig_recompute_bind(EdRig *r);
void ed_rig_auto_mirror_pairs(EdRig *r); /* .L/.R, _L/_R, _FL_/_FR_, _ML_/_MR_, _HL_/_HR_ */
void ed_rig_update_bounds(EdRig *r);     /* union of bind + all baked frames */

/* Bind-lens topology edits (returns new bone index, or -1 if full/invalid) */
int  ed_rig_add_bone(EdRig *r, const char *name, int16_t parent,
                     const float head[4], const float tail[4]);
int  ed_rig_extrude_bone(EdRig *r, uint32_t parent_idx, const float new_tail[4]);
int  ed_rig_split_bone(EdRig *r, uint32_t bone_idx, float t01);
bool ed_rig_remove_bone(EdRig *r, uint32_t bone_idx, bool merge_weights_to_parent);
bool ed_rig_reparent_bone(EdRig *r, uint32_t bone_idx, int16_t new_parent);
int  ed_rig_mirror_bone(EdRig *r, uint32_t bone_idx);
/* preserve_deform=true => P' = M_skin * B'; false (Alt) => re-pivot */
void ed_rig_edit_bind_bone(EdRig *r, uint32_t bone_idx, const float new_head[4],
                           const float new_tail[4], float new_roll, bool preserve_deform);

/* Evaluation & TRKS decomposition */
void ed_rig_mat34_decompose(const EdMat34 *d, EdKeyTrks *out, const float prev_q[4]);
void ed_rig_mat34_compose(const EdKeyTrks *k, EdMat34 *out);
void ed_rig_eval_frame(const EdRig *r, uint32_t clip_idx, uint32_t frame, EdPoseSample *out);
void ed_rig_eval_pose_at(const EdRig *r, uint32_t clip_idx, float frame_f, EdPoseSample *out);
void ed_rig_eval_clip(EdRig *r, uint32_t clip_idx); /* fills baked_f16; < 0.15 ms */
void ed_rig_eval_all_dirty(EdRig *r);

/* Keyframe, pose, tween-machine & interval editing */
void ed_rig_set_key(EdRig *r, uint32_t clip_idx, uint32_t frame, uint32_t bone,
                    const EdKeyTrks *k, EdKeyKind kind);
void ed_rig_delete_key(EdRig *r, uint32_t clip_idx, uint32_t frame, uint32_t bone);
void ed_rig_reset_pose(EdRig *r, uint32_t clip_idx, uint32_t frame, uint32_t bone_mask);
void ed_rig_copy_pose(const EdRig *r, uint32_t clip_idx, uint32_t frame,
                      uint32_t bone_mask, EdPoseSample *clip_buf);
void ed_rig_paste_pose(EdRig *r, uint32_t clip_idx, uint32_t frame,
                       const EdPoseSample *clip_buf, bool flipped);
/* Tween Machine: w = 0.5 + 0.005 * pct (unclamped, e.g. pct in [-150, +150]).
 * Reads from immutable snapshots pose_a/pose_b to avoid self-compounding. */
void ed_rig_tween_pose(EdRig *r, uint32_t clip_idx, uint32_t frame, uint32_t bone_mask,
                       const EdPoseSample *pose_a, const EdPoseSample *pose_b,
                       float w, bool world_space);
void ed_rig_interval_apply(EdRig *r, uint32_t clip_idx, uint32_t f0, uint32_t f1,
                           uint32_t bone_mask, EdFalloffKind falloff,
                           const EdKeyTrks *delta_per_bone);
void ed_rig_push_pose(EdRig *r, uint32_t clip_idx, uint32_t frame,
                      uint32_t bone_mask, float factor /* 0..2.5 */);

/* Ease curves & SO(3) rotation-view lenses (out_v4: xyz = 3 channels, w = gimbal_warn 0/1) */
float ed_rig_ease_eval(EdEase ease, const float cp[4], float u01);
void  ed_rig_ease_preset_cp(EdEase ease, float out_cp[4]);
void  ed_rig_quat_to_view(const float q[4], const float prev_v4[4], EdRotView view, float out_v4[4]);
void  ed_rig_view_to_quat(const float v4[4], EdRotView view, float out_q[4]);

/* Physics cues, diagnostics & picking */
void  ed_rig_compute_com(const EdRig *r, const EdPoseSample *cur, const EdPoseSample *prev,
                         float dt, float ground_y, EdComInfo *out);
uint32_t ed_rig_measure_foot_skate(const EdRig *r, uint32_t clip_idx, uint32_t frame,
                                   EdFootSkateInfo *out, uint32_t max_out);
float ed_rig_max_rot_step_deg(const EdRig *r, uint32_t clip_idx, uint32_t *out_bone,
                              uint32_t *out_frame);
int   ed_rig_pick_bone_ray(const EdRig *r, const EdPoseSample *pose,
                           const float ro[4], const float rd[4], float *out_t);
int   ed_rig_pick_mesh_bone(const EdRig *r, const EdPoseSample *pose,
                            const float ro[4], const float rd[4],
                            float *out_t, float out_hit[4]);

/* -------------------------------------------------------------------------- */
/* 4. ed_ik_* — Zero-Pop Analytic 2-Bone IK, FABRIK & Ground-Lock Pins        */
/* -------------------------------------------------------------------------- */

uint32_t ed_ik_auto_detect_chains(EdRig *r);
float    ed_ik_soft_len(float d, float l_max, float soft_frac);
float    ed_ik_soft_inv(float d_soft, float l_max, float soft_frac);
bool     ed_ik_solve_2bone(const EdRig *r, EdLimbChain *ch, EdPoseSample *pose,
                           const float target_m[4], const float *pole_override_m);
bool     ed_ik_solve_fabrik(const EdRig *r, const uint8_t *chain_bones, uint32_t len,
                            EdPoseSample *pose, const float target_m[4],
                            uint32_t max_iters, float tol_m);
bool     ed_ik_solve_chain_to_target(EdRig *r, uint32_t chain_idx, EdPoseSample *pose,
                                     const float target_m[4]);
void     ed_ik_apply_pins_frame(const EdRig *r, const EdClip *c, uint32_t frame,
                                EdPoseSample *pose);
int      ed_ik_add_pin(EdRig *r, uint32_t clip_idx, const EdPinSpan *pin);
bool     ed_ik_remove_pin(EdRig *r, uint32_t clip_idx, uint32_t pin_idx);
void     ed_ik_bake_pin_range(EdRig *r, uint32_t clip_idx, uint32_t pin_idx);
uint32_t ed_ik_auto_detect_contacts(EdRig *r, uint32_t clip_idx, float height_eps_m,
                                    float vel_eps_mps);
void     ed_ik_snap_fk_to_ik(EdRig *r, uint32_t clip_idx, uint32_t frame, uint32_t chain_idx);

/* -------------------------------------------------------------------------- */
/* 5. ed_skin_* — Zero-Failure Auto-Skin, Weld Graph & 3D Weight Paint        */
/* -------------------------------------------------------------------------- */

bool ed_skin_build_weld(EdRig *r);
void ed_skin_free_weld(EdWeldGraph *w);
void ed_skin_autoskin(EdRig *r, const EdAutoSkinCfg *cfg);
void ed_skin_quantize_lod0(EdRig *r); /* descending u8[4], sum==255, re-sorted after remainder */
void ed_skin_transfer_lods(EdRig *r); /* LOD0 -> LOD1, LOD2 */
void ed_skin_normalize_all(EdRig *r, bool respect_locked);
void ed_skin_prune_below(EdRig *r, float eps);
void ed_skin_mirror_weights(EdRig *r, bool left_to_right);
void ed_skin_smooth_bone(EdRig *r, uint32_t bone, int passes, float lambda);

void ed_skin_brush_begin(const EdRig *r, const EdPoseSample *pose, EdSkinStrokeDelta *st);
bool ed_skin_brush_apply(EdRig *r, const EdSkinBrushCfg *cfg, const float hit_m[4],
                         const float hit_nrm_m[4], float dt, EdSkinStrokeDelta *st);
void ed_skin_brush_end(EdRig *r, EdSkinStrokeDelta *st);
void ed_skin_stroke_free(EdSkinStrokeDelta *st);
bool ed_skin_raycast_posed(const EdRig *r, const EdSkinStrokeDelta *st_or_null,
                           const EdPoseSample *pose, const float ro[4], const float rd[4],
                           float out_hit[4], float out_nrm[4], uint32_t *out_tri);
EdSkinAudit ed_skin_audit(const EdRig *r);

/* -------------------------------------------------------------------------- */
/* 6. ed_bcr_* — Sub-4 ms BCR1 Splicer, Validator & FP16 Packer               */
/* -------------------------------------------------------------------------- */

uint16_t ed_bcr_f32_to_f16_canon(float x); /* strips -0.0, clamps [-65504, 65504] */
void     ed_bcr_pack_clip_f16(const EdRig *r, uint32_t clip_idx, uint16_t *out_f16);
bool     ed_bcr_splice_pack(const void *base_bcr, size_t base_len, const EdRig *r,
                            uint8_t **out_bytes, size_t *out_len, EdBcrBakeStats *stats);
bool     ed_bcr_build_pack(const EdRig *const *rigs, uint32_t arch_count,
                           uint8_t **out_bytes, size_t *out_len, EdBcrBakeStats *stats);
bool     ed_bcr_write_atomic(const char *path, const void *bytes, size_t len,
                             bool full_fsync, char *err, size_t err_cap);
bool     ed_bcr_validate_memory(const void *bytes, size_t len, BcrHeader *out_hdr,
                                char *err, size_t err_cap);
bool     ed_bcr_needs_impostor_rebake(const EdRig *r, const uint16_t *prev_run_q_f16);

/* -------------------------------------------------------------------------- */
/* 7. ed_proc_* — Springs, Breath, Clip Modifiers, Loops & Gait Generator     */
/* -------------------------------------------------------------------------- */

EdBodyPlan  ed_proc_detect_body_plan(const EdRig *r);
EdSpringCfg ed_proc_spring_preset(EdSpringPreset preset, float bone_len_m);
void        ed_proc_eval_springs_clip(const EdRig *r, EdClip *c, EdPoseSample *frames_io,
                                      uint32_t warmup_cycles /* 2..8 */);
void        ed_proc_eval_breath_clip(const EdRig *r, const EdClip *c, EdPoseSample *frames_io);
void        ed_proc_apply_clip_mods(const EdRig *r, const EdClip *c, EdPoseSample *frames_io);
void        ed_proc_make_seamless_loop(EdRig *r, uint32_t clip_idx, uint32_t blend_frames);
void        ed_proc_mirror_half_cycle(EdRig *r, uint32_t clip_idx);
void        ed_proc_gen_gait(EdRig *r, const EdGaitCfg *cfg);
void        ed_proc_gen_starter_clip(EdRig *r, uint32_t clip_idx, EdBodyPlan plan);
void        ed_proc_bake_layers_to_base(EdRig *r, uint32_t clip_idx);

/* -------------------------------------------------------------------------- */
/* 8. Metal 3.2 Animation Overlay Renderer (ObjC ARC only, P8 slices 1..G+2)  */
/* -------------------------------------------------------------------------- */

#ifdef __OBJC__
@protocol MTLDevice, MTLLibrary, MTLRenderCommandEncoder, MTLTexture, MTLBuffer;
bool ed_anim_overlay_init(id<MTLDevice> dev, id<MTLLibrary> lib);
void ed_anim_overlay_update(uint32_t ring_slot, const EdOverlayFrame *frame,
                            const EdAnimOverlayDesc *desc);
/* P8 slices 1..G: 2-subpass Less/Equal [[invariant]] Fresnel onion ghosts. */
void ed_anim_overlay_encode_ghosts(id<MTLRenderCommandEncoder> enc, uint32_t ring_slot,
                                   id<MTLBuffer> skin_vb, id<MTLBuffer> skin_ib,
                                   const EnemyMeshSlice *lod0_slice);
/* P8 slice G+1 [0.10, 0.12]: velocity-colored SDF motion arcs + ticks. */
void ed_anim_overlay_encode_arcs(id<MTLRenderCommandEncoder> enc, uint32_t ring_slot,
                                 id<MTLTexture> depth_tex);
/* P8 slice G+2 [0.02, 0.10]: 2-subpass X-ray octahedral/capsule bones + axes. */
void ed_anim_overlay_encode_bones(id<MTLRenderCommandEncoder> enc, uint32_t ring_slot,
                                  id<MTLTexture> depth_tex);
void ed_anim_overlay_shutdown(void);
#endif

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* BOW_ED_RIG_H */