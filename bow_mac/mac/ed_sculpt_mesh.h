#ifndef BOW_ED_SCULPT_MESH_H
#define BOW_ED_SCULPT_MESH_H

/*
 * bow — In-Editor Live 3D Creature Mesh Sculpt & Soft-Deform Brush
 * (`ed_sculpt_mesh.h`)
 *
 *   - Operates directly on `EdRig.lods[0]` bind-pose `EdLodVert` positions and
 *     normals, keeping `rig->weld->pos4` / `adj_len` in sync and setting
 *     `rig->mesh_dirty_mask |= 1u` (and `1u << lod` on LOD1/2 propagation).
 *   - Seam-safe: all 6 brush modes deform unique welded positions via
 *     `EdWeldGraph` and scatter back to every split UV/hard-edge/material
 *     corner so seams NEVER tear open.
 *   - Posed-mesh raycast + inverse-LBS delta projection:
 *       p_posed = A_w * p_bind + t_w  =>  dp_bind = A_w^-1 * dp_posed
 *     with Tikhonov-damped pseudoinverse fallback on near-singular blends so
 *     sculpting works smoothly while the creature is posed.
 *   - 6 Brush Modes:
 *       0. Grab/Move       — screen-plane elastic drag (frozen start weights)
 *       1. Inflate/Deflate — along welded vertex normal (Ctrl/invert = deflate)
 *       2. Smooth          — welded-neighbor Laplacian via `EdWeldGraph`
 *       3. Pinch/Crease    — pull toward brush center + subtle normal crease
 *       4. Flatten         — project toward brush reference plane
 *       5. Scale-Part      — scale selected `bone` or `part_id` around pivot
 *   - Pose-independent X-Symmetry (default ON): mirrors in bind space with
 *     max-weight normalized blending so midline vertices never double-move or
 *     drift off x = 0.
 *   - Controls: Radius, Strength, Falloff (Smooth / Sharp / Sphere / Flat),
 *     X-Symmetry, Lock Ground (y >= 0), Auto-Recompute Normals, Crease Angle
 *     (deg), 1-click Propagate -> LOD1/2 (idempotent BVH2 baseline-delta
 *     transfer, closest-triangle fallback), Recompute Bounds, 1-stroke Undo
 *     snapshot, Reset Mesh to .cjson, and compact `ed_sculpt_draw_panel`.
 *
 * Invariants:
 *   - Pure C23 / ObjC-ARC ABI. Zero 3-lane vectors (always float[4]).
 *   - Depends only on `ed_anim_abi.h`, `ed_rig.h`, and `ed_ui.h`.
 *   - Call `ed_sculpt_shutdown` to release heap buffers on teardown.
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "ed_anim_abi.h"
#include "ed_rig.h"
#include "ed_ui.h"

#ifdef __cplusplus
extern "C" {
#endif

/* -------------------------------------------------------------------------- */
/* 1. Constants & Enums                                                       */
/* -------------------------------------------------------------------------- */

#define ED_SCULPT_RADIUS_MIN_M     0.02f
#define ED_SCULPT_RADIUS_MAX_M     2.00f
#define ED_SCULPT_RADIUS_DEFAULT_M 0.22f
#define ED_SCULPT_STRENGTH_DEFAULT 0.55f
#define ED_SCULPT_CREASE_DEFAULT   45.0f
#define ED_SCULPT_MIDLINE_EPS_M    1e-4f

typedef enum : uint8_t {
    ED_SCULPT_GRAB       = 0u, /* Grab / Move (screen-plane elastic drag) */
    ED_SCULPT_INFLATE    = 1u, /* Inflate / Deflate (along welded normal) */
    ED_SCULPT_SMOOTH     = 2u, /* Smooth (welded-neighbor Laplacian) */
    ED_SCULPT_PINCH      = 3u, /* Pinch / Crease */
    ED_SCULPT_FLATTEN    = 4u, /* Flatten to brush plane */
    ED_SCULPT_SCALE_PART = 5u, /* Scale-Part (bone or part_id around pivot) */
    ED_SCULPT_MODE_COUNT = 6u
} EdSculptMode;

typedef enum : uint8_t {
    ED_SCULPT_FO_SMOOTH = 0u, /* 1 - (3t^2 - 2t^3) */
    ED_SCULPT_FO_SHARP  = 1u, /* (1 - t)^2 */
    ED_SCULPT_FO_SPHERE = 2u, /* sqrt(1 - t^2) */
    ED_SCULPT_FO_FLAT   = 3u, /* 1 for t < 1, else 0 */
    ED_SCULPT_FO_COUNT  = 4u
} EdSculptFalloff;

typedef enum : uint8_t {
    ED_SCULPT_SCOPE_BONE    = 0u, /* selected bone index (0..bone_count-1) */
    ED_SCULPT_SCOPE_PART_ID = 1u  /* selected meta[1] part_id (0..255) */
} EdSculptPartScope;

/* Action bitmask returned by ed_sculpt_update_viewport / ed_sculpt_draw_panel */
enum : uint32_t {
    ED_SCULPT_ACT_NONE            = 0u,
    ED_SCULPT_ACT_MESH_CHANGED    = 1u << 0,
    ED_SCULPT_ACT_STROKE_BEGIN    = 1u << 1,
    ED_SCULPT_ACT_STROKE_END      = 1u << 2,
    ED_SCULPT_ACT_NORMALS_UPDATED = 1u << 3,
    ED_SCULPT_ACT_BOUNDS_UPDATED  = 1u << 4,
    ED_SCULPT_ACT_LODS_PROPAGATED = 1u << 5,
    ED_SCULPT_ACT_UNDO            = 1u << 6,
    ED_SCULPT_ACT_RESET           = 1u << 7,
    ED_SCULPT_ACT_TOGGLED         = 1u << 8,
    ED_SCULPT_ACT_BAKE_REQUESTED  = 1u << 9
};

/* -------------------------------------------------------------------------- */
/* 2. Structs (Zero 3-Lane Vectors)                                           */
/* -------------------------------------------------------------------------- */

typedef struct ED_ALIGN16 EdSculptHit { /* 96 B */
    float    pos_m[4];      /* posed model-space hit (xyz, w = 1) */
    float    nrm_m[4];      /* posed model-space unit normal (xyz, w = 0) */
    float    bind_pos_m[4]; /* bind-space barycentric hit (xyz, w = 1) */
    float    bind_nrm_m[4]; /* bind-space unit normal (xyz, w = 0) */
    float    bary[4];       /* (b0, b1, b2, 0), sum == 1 */
    float    t;             /* ray parameter */
    uint32_t tri_idx;       /* LOD0 triangle index */
    uint32_t nearest_vert;  /* LOD0 corner vertex with largest bary weight */
    uint32_t valid;         /* 1 if hit, 0 otherwise */
} EdSculptHit;

typedef struct EdSculptLodSnap {
    float   *pos4;       /* [vert_count * 4] bind xyz, w = ao */
    float   *nrm4;       /* [vert_count * 4] bind unit normal, w = 0 */
    uint32_t vert_count;
    uint32_t pad0;
} EdSculptLodSnap;

/* 1-stroke undo snapshot (covers LOD0, or LOD0..2 for propagate/reset) */
typedef struct EdSculptUndoSnap {
    EdSculptLodSnap lods[BCR_LOD_COUNT];
    float           bounds_min[4];
    float           bounds_max[4];
    uint64_t        source_hash;
    uint32_t        arch;
    uint32_t        lod_mask;
    uint32_t        mesh_dirty_mask;
    bool            valid;
    char            label[27];
} EdSculptUndoSnap;

/* Unsculpted baseline positions for idempotent LOD0 -> LOD1/2 delta transfer */
typedef struct EdSculptBaseline {
    float   *pos4[BCR_LOD_COUNT];       /* [vert_count[l] * 4] */
    uint32_t vert_count[BCR_LOD_COUNT];
    uint32_t arch;
    uint64_t source_hash;
    bool     valid;
    uint8_t  pad0, pad1, pad2;
    uint32_t pad3;
} EdSculptBaseline;

typedef struct EdSculptPanelCtx {
    void       *user;
    void      (*on_before_edit)(void *user, const char *label);
    void      (*on_after_edit)(void *user, const char *label);
    const char *cjson_path;       /* optional override for Reset Mesh to .cjson */
    int32_t     active_bone;      /* synced when sync_active_bone && >= 0 */
    bool        sync_active_bone;
    bool        show_bake_button; /* default true when ctx == NULL */
    bool        default_open;     /* default true when ctx == NULL */
    uint8_t     pad0;
} EdSculptPanelCtx;

typedef struct EdSculpt {
    /* Brush settings */
    bool              enabled;           /* active 3D sculpt tool toggle */
    bool              mirror_x;          /* X-symmetry (default true) */
    bool              lock_ground;       /* clamp sculpted y >= 0 (default true) */
    bool              auto_normals;      /* recompute normals on edit (default true) */
    bool              front_faces_only;  /* ignore back-facing verts (default false) */
    bool              invert;            /* Deflate / Magnify / Contrast */
    bool              part_soft_weights; /* blend Scale-Part by bone weight (default true) */
    EdSculptMode      mode;              /* default ED_SCULPT_GRAB */
    EdSculptFalloff   falloff;           /* default ED_SCULPT_FO_SMOOTH */
    EdSculptPartScope part_scope;        /* default ED_SCULPT_SCOPE_BONE */
    uint8_t           target_bone;       /* 0..ED_MAX_BONES-1 */
    uint8_t           target_part_id;    /* 0..255 (meta[1]) */

    float             radius_m;          /* [0.02, 2.00], default 0.22 */
    float             strength;          /* [0.02, 1.00], default 0.55 */
    float             crease_deg;        /* [0, 180], default 45.0 */
    float             pinch_crease;      /* [0, 1] normal-indent bias, default 0.25 */
    float             part_scale_uniform;/* [0.25, 3.0], default 1.0 */
    float             part_scale[4];     /* xyz per-axis multiplier, w = 1.0 */

    /* Live hover & active stroke state */
    bool              stroking;
    bool              stroke_dirty;
    bool              stroke_invert;
    EdSculptMode      stroke_mode;       /* resolved mode (e.g. Shift -> Smooth) */
    uint32_t          last_touched_verts;
    uint32_t          last_propagated_verts;
    uint32_t          stroke_arch;
    uint64_t          stroke_source_hash;
    uint32_t          stroke_w_count;
    uint32_t          stroke_v_count;
    uint32_t          stroke_cap_w;
    uint32_t          pad0;

    /* Per-welded-vertex stroke caches (reused across strokes, 0 alloc/frame) */
    uint32_t         *w_rep_v;           /* [w_count] representative LOD0 vert */
    float            *stroke_bind_pos4;  /* [w_count * 4] bind pos at stroke start */
    float            *cur_bind_pos4;     /* [w_count * 4] live bind pos */
    float            *cur_posed_pos4;    /* [w_count * 4] live posed pos */
    float            *bind_wnrm4;        /* [w_count * 4] welded bind normal */
    float            *posed_wnrm4;       /* [w_count * 4] welded posed normal */
    float            *scratch_pos4;      /* [w_count * 4] Laplacian scratch */
    EdMat34          *skin_m34;          /* [w_count] blended LBS matrix S_w */
    EdMat34          *inv_skin_m34;      /* [w_count] A_w^-1 (or damped pinv) */
    float            *grab_w_pri;        /* [w_count] frozen primary falloff */
    float            *grab_w_mir;        /* [w_count] frozen mirrored falloff */

    /* Grab / Flatten / Scale-Part stroke anchors (model space) */
    float             grab_origin_m[4];  /* posed hit at stroke begin, w = 1 */
    float             grab_cur_m[4];     /* current screen-plane point, w = 1 */
    float             grab_plane_n[4];   /* screen-plane unit normal, w = 0 */
    float             flat_pos_m[4];     /* posed flatten plane origin, w = 1 */
    float             flat_nrm_m[4];     /* posed flatten plane normal, w = 0 */
    float             flat_bind_pos[4];  /* bind flatten plane origin, w = 1 */
    float             flat_bind_nrm[4];  /* bind flatten plane normal, w = 0 */
    EdMat34           grab_inv_hit;      /* inverse-LBS 3x3 at Grab hit point */
    float             scale_drag_start_x;
    float             scale_drag_start_y;
    float             scale_drag_factor;
    bool              stroke_has_pose;
    uint8_t           pad1, pad2, pad3;

    EdSculptHit       hover;
    EdSculptUndoSnap  undo;
    EdSculptBaseline  baseline;
} EdSculpt;

ED_SA(sizeof(EdSculptHit) == 96 && ED_ALIGNOF(EdSculptHit) == 16, "EdSculptHit");

/* -------------------------------------------------------------------------- */
/* 3. Lifecycle, Labels & Falloff                                             */
/* -------------------------------------------------------------------------- */

void        ed_sculpt_init(EdSculpt *sc);
void        ed_sculpt_shutdown(EdSculpt *sc);
void        ed_sculpt_clear_undo(EdSculpt *sc);
void        ed_sculpt_clear_baseline(EdSculpt *sc);
bool        ed_sculpt_capture_baseline(EdSculpt *sc, const EdRig *rig, bool force);

const char *ed_sculpt_mode_label(EdSculptMode mode);
const char *ed_sculpt_falloff_label(EdSculptFalloff fo);
float       ed_sculpt_eval_falloff(EdSculptFalloff fo, float t01);

/* -------------------------------------------------------------------------- */
/* 4. Posed-Mesh Raycast & Inverse-LBS Projection                             */
/* -------------------------------------------------------------------------- */

/* Raycasts LOD0 in model space (posed when `pose != NULL`). Uses the active
 * stroke's cached posed welded positions when available, otherwise delegates
 * to `ed_skin_raycast_posed` and fills barycentrics + bind-space hit. */
bool ed_sculpt_raycast(const EdRig *rig, const EdPoseSample *pose,
                       const EdSculpt *sc_or_null,
                       const float ro_m[4], const float rd_m[4],
                       EdSculptHit *out_hit);

/* Projects a posed-space displacement `delta_posed` (xyz, w=0) into bind space
 * for LOD0 vertex `vert_idx` via exact 3x3 inverse-LBS (with Tikhonov-damped
 * pseudoinverse fallback if the blended skin matrix is near-singular). */
void ed_sculpt_inv_lbs_delta(const EdRig *rig, const EdPoseSample *pose,
                             uint32_t vert_idx,
                             const float delta_posed[4],
                             float out_delta_bind[4]);

/* -------------------------------------------------------------------------- */
/* 5. Explicit Brush Stroke API                                               */
/* -------------------------------------------------------------------------- */

/* Begins a stroke at `hit` (snapshots 1-stroke undo, caches LBS/inv-LBS and
 * welded normals). `cam_fwd_m` sets the Grab screen plane (may be NULL to use
 * `-hit->nrm_m` or caller ray). `mode_override` may be ED_SCULPT_MODE_COUNT to
 * use `sc->mode`. */
bool     ed_sculpt_stroke_begin(EdSculpt *sc, EdRig *rig,
                                const EdPoseSample *pose,
                                const EdSculptHit *hit,
                                const float cam_fwd_m[4],
                                EdSculptMode mode_override,
                                bool invert);

/* Applies one step of Grab/Move using a new posed-space drag target point. */
uint32_t ed_sculpt_stroke_grab_to(EdSculpt *sc, EdRig *rig,
                                  const float target_posed_m[4]);

/* Applies one step of Grab/Move by intersecting ray (ro_m, rd_m) with the
 * stroke's screen plane. */
uint32_t ed_sculpt_stroke_grab_ray(EdSculpt *sc, EdRig *rig,
                                   const float ro_m[4], const float rd_m[4]);

/* Applies one step of Inflate, Smooth, Pinch, or Flatten at `hit`. */
uint32_t ed_sculpt_stroke_apply(EdSculpt *sc, EdRig *rig,
                                const EdSculptHit *hit, float dt);

/* Applies an elastic uniform/non-uniform Scale-Part factor relative to the
 * stroke-start bind positions. */
uint32_t ed_sculpt_stroke_scale_part(EdSculpt *sc, EdRig *rig,
                                     const float scale4[4]);

/* Commits the stroke: syncs weld graph, recomputes normals (if auto_normals)
 * and full bounds. Returns true if any vertex changed. */
bool     ed_sculpt_stroke_end(EdSculpt *sc, EdRig *rig);

/* Cancels an active stroke and restores the pre-stroke snapshot. */
void     ed_sculpt_stroke_cancel(EdSculpt *sc, EdRig *rig);

/* -------------------------------------------------------------------------- */
/* 6. Undo, Scale-Part, Normals, Bounds, LOD Propagation & Reset              */
/* -------------------------------------------------------------------------- */

bool     ed_sculpt_push_undo(EdSculpt *sc, const EdRig *rig,
                             uint32_t lod_mask, const char *label);
bool     ed_sculpt_can_undo(const EdSculpt *sc, const EdRig *rig);
bool     ed_sculpt_undo(EdSculpt *sc, EdRig *rig);

/* 1-shot Scale-Part on LOD0 (pushes undo if `sc != NULL`). Scales all welded
 * vertices belonging to `id` (bone index or part_id) around its pivot by
 * `scale4[0..2]`. Respects `mirror_x` and `lock_ground` when `sc != NULL`. */
uint32_t ed_sculpt_scale_part(EdSculpt *sc, EdRig *rig,
                              EdSculptPartScope scope, uint32_t id,
                              const float scale4[4], bool soft_weights);

/* Recomputes smooth/creased normals on a single `EdLodMesh`, averaging across
 * coincident (welded) split vertices only when the face-normal angle is
 * <= `crease_deg` (preserving hard edges above `crease_deg`). */
void     ed_sculpt_recompute_normals_mesh(EdLodMesh *mesh,
                                          const EdWeldGraph *weld_or_null,
                                          float crease_deg);

/* Recomputes smooth/creased normals on `rig->lods[lod_idx]` and marks it dirty. */
void     ed_sculpt_recompute_normals(EdRig *rig, uint32_t lod_idx, float crease_deg);

/* Recomputes `rig->bounds_min/max.xyz` (preserving gameplay radius/height in w).
 * `include_clips = true` calls `ed_rig_update_bounds` (bind + all clip frames);
 * `false` computes the fast bind-pose LOD0 AABB. */
void     ed_sculpt_recompute_bounds(EdRig *rig, bool include_clips);

/* Syncs `rig->weld->pos4` and `adj_len` in-place from `rig->lods[0]` without
 * discarding `rig->weights_f32` or changing weld topology. */
void     ed_sculpt_sync_weld(EdRig *rig);

/* Propagates LOD0 sculpted geometry to LOD1 and LOD2 via BVH2 closest-triangle
 * barycentric displacement transfer from `sc->baseline` (idempotent; falls back
 * to closest-point projection if no matching baseline exists), then recomputes
 * smooth/creased normals on LOD1/LOD2. Returns total updated vertex count. */
uint32_t ed_sculpt_propagate_lods(EdSculpt *sc, EdRig *rig);

/* Reloads bind-pose vertex positions, normals, and bounds from `<source_dir>/
 * <name>.cjson` (or `cjson_path_or_null`), preserving animations, weights, AO,
 * and vertex colors/materials. Pushes 1-stroke undo and refreshes baseline. */
bool     ed_sculpt_reset_to_cjson(EdSculpt *sc, EdRig *rig,
                                  const char *cjson_path_or_null,
                                  char *err, size_t err_cap);

/* -------------------------------------------------------------------------- */
/* 7. Viewport Driver, Brush GPU Descriptor & Compact Panel                   */
/* -------------------------------------------------------------------------- */

/* Per-frame viewport driver (model-space ray ro_m/rd_m and camera forward
 * cam_fwd_m). Handles `[`/`]` radius adjust, Shift-to-Smooth, Ctrl-to-Invert,
 * Esc-to-Cancel, hover raycast, and LMB strokes (skips Opt/Cmd camera drags).
 * Returns ED_SCULPT_ACT_* bitmask. */
uint32_t ed_sculpt_update_viewport(EdSculpt *sc, EdRig *rig,
                                   const EdPoseSample *pose,
                                   const EdInput *in,
                                   const float ro_m[4], const float rd_m[4],
                                   const float cam_fwd_m[4],
                                   float dt, bool allow_hit);

/* Populates an `EdSkinBrushGpu` ring descriptor for the current hover/stroke
 * cursor (hit_pos_r, mir_pos_r, radius, strength, flags). */
void     ed_sculpt_fill_brush_gpu(const EdSculpt *sc, EdSkinBrushGpu *out);

/* Compact embeddable UI panel section (e.g. Animate -> Tools).
 * `ctx` may be NULL. Returns ED_SCULPT_ACT_* bitmask. */
uint32_t ed_sculpt_draw_panel(EdSculpt *sc, EdRig *rig,
                              const EdSculptPanelCtx *ctx);

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* BOW_ED_SCULPT_MESH_H */