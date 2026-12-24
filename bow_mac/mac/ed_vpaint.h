#ifndef BOW_ED_VPAINT_H
#define BOW_ED_VPAINT_H

/*
 * bow — Live 3D Creature Vertex-Color, Roughness, Emissive & mat_id Paint Brush
 * (`ed_vpaint.h`)
 *
 *   - Operates directly on `EdRig.lods[0]` (`EdLodVert`):
 *       color_rgba[0..2] = sRGB RGB
 *       color_rgba[3]    = roughness (0..255)
 *       meta[0]          = mat_id (0=Hide/Fur, 1=Bone/Armor, 2=Ember,
 *                                  3=Magma-Weakpt, 4=Membrane/Cloak)
 *       meta[2]          = emissive (0..255)
 *       pos_ao[3]        = crevice AO [0, 1]
 *     Sets `rig->mesh_dirty_mask |= 1u` (and `1u << lod` on propagation) so
 *     `ed_bcr_splice_pack` / `Bake -> Horde` picks up edits immediately.
 *   - Posed-mesh raycast via `ed_skin_raycast_posed` (idle/hover) and cached
 *     posed-vertex Moller-Trumbore (during active strokes, zero per-frame alloc).
 *   - 7 brush modes: Color (sRGB), Tint/Multiply, Roughness, Emissive,
 *     Material ID, Smooth/Blur (seam-aware via `rig->weld`), Eyedropper.
 *   - 9 curated 1-click palette swatches (Soot Obsidian, Dried Blood, Stained
 *     Bone, Molten Crimson, Magma Amber, Alabaster Ivory, Burnished Gold,
 *     Royal Crimson, Dead Moss) with optional PBR sync.
 *   - Pose-independent X-Symmetry (mirrors hit in bind space; takes max weight
 *     so midline vertices never double-paint).
 *   - 1-click global ops: Darken / Grit, Brighten, Recalc Crevice AO.
 *   - 1-click Propagate to LOD1/LOD2 via flat-BVH closest-triangle barycentric
 *     match (linear-space RGB blend, weighted-majority mat_id, nearest-vertex
 *     fallback when unindexed).
 *   - Built-in 16-step LOD0 attribute undo/redo ring + optional host hooks.
 *   - Compact `ed_vpaint_draw_panel(vp, rig, ctx)` ready for Animate -> Tools.
 *
 * Invariants:
 *   - Pure C23 / ObjC-ARC ABI. Zero 3-lane vectors (always float[4]).
 *   - Call `ed_vpaint_shutdown` to release heap buffers on teardown.
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "ed_gizmo.h"
#include "ed_rig.h"
#include "ed_ui.h"

#ifdef __cplusplus
extern "C" {
#endif

/* -------------------------------------------------------------------------- */
/* 1. Constants & Enums                                                       */
/* -------------------------------------------------------------------------- */

#define ED_VP_MAT_COUNT        5u
#define ED_VP_SWATCH_COUNT     9u
#define ED_VP_UNDO_MAX         16u
#define ED_VP_RADIUS_MIN_M     0.02f
#define ED_VP_RADIUS_MAX_M     1.50f
#define ED_VP_RADIUS_DEFAULT_M 0.18f

typedef enum : uint8_t {
    ED_VP_MODE_COLOR      = 0u, /* Color (sRGB) */
    ED_VP_MODE_TINT       = 1u, /* Tint / Multiply (against stroke-start color) */
    ED_VP_MODE_ROUGHNESS  = 2u, /* color_rgba[3] */
    ED_VP_MODE_EMISSIVE   = 3u, /* meta[2] */
    ED_VP_MODE_MAT_ID     = 4u, /* meta[0] (0..4) */
    ED_VP_MODE_SMOOTH     = 5u, /* Seam-aware neighbor blur */
    ED_VP_MODE_EYEDROPPER = 6u, /* Sample color/roughness/emissive/mat_id */
    ED_VP_MODE_COUNT      = 7u
} EdVpaintMode;

typedef enum : uint8_t {
    ED_VP_MAT_HIDE_FUR     = 0u, /* 0 = Hide/Fur */
    ED_VP_MAT_BONE_ARMOR   = 1u, /* 1 = Bone/Armor */
    ED_VP_MAT_EMBER        = 2u, /* 2 = Ember */
    ED_VP_MAT_MAGMA_WEAKPT = 3u, /* 3 = Magma-Weakpt */
    ED_VP_MAT_MEMBRANE     = 4u  /* 4 = Membrane/Cloak */
} EdVpaintMatId;

/* Channel mask for ed_vpaint_propagate_lods */
enum : uint32_t {
    ED_VP_CHAN_COLOR     = 1u << 0,
    ED_VP_CHAN_ROUGHNESS = 1u << 1,
    ED_VP_CHAN_EMISSIVE  = 1u << 2,
    ED_VP_CHAN_MAT_ID    = 1u << 3,
    ED_VP_CHAN_AO        = 1u << 4,
    ED_VP_CHAN_ALL       = 0x1Fu
};

/* Action bitmask returned by ed_vpaint_update_viewport / ed_vpaint_draw_panel */
enum : uint32_t {
    ED_VP_ACT_NONE            = 0u,
    ED_VP_ACT_MESH_CHANGED    = 1u << 0, /* LOD0 (or LOD1/2) attributes modified */
    ED_VP_ACT_STROKE_BEGIN    = 1u << 1,
    ED_VP_ACT_STROKE_END      = 1u << 2,
    ED_VP_ACT_LODS_PROPAGATED = 1u << 3, /* LOD1/LOD2 updated from LOD0 */
    ED_VP_ACT_SAMPLED         = 1u << 4, /* Eyedropper updated brush values */
    ED_VP_ACT_UNDO_REDO       = 1u << 5,
    ED_VP_ACT_BAKE_REQUESTED  = 1u << 6, /* User clicked "Bake -> Horde" */
    ED_VP_ACT_TOGGLED         = 1u << 7  /* vp->enabled toggled */
};

/* -------------------------------------------------------------------------- */
/* 2. Structs                                                                 */
/* -------------------------------------------------------------------------- */

typedef struct EdVpaintSwatch {
    const char *name;
    uint32_t    argb;      /* sRGB 0xAARRGGBB */
    float       roughness; /* [0, 1] */
    float       emissive;  /* [0, 1] */
    uint8_t     mat_id;    /* EdVpaintMatId */
    uint8_t     pad0, pad1, pad2;
} EdVpaintSwatch;

typedef struct EdVpaintVertAttr { /* 12 B compact LOD0 undo entry */
    uint8_t color_rgba[4];
    uint8_t meta[4];
    float   ao;
} EdVpaintVertAttr;

typedef struct EdVpaintUndoSnap {
    EdVpaintVertAttr *verts;
    uint32_t          vert_count;
    uint32_t          arch;
    uint64_t          source_hash;
} EdVpaintUndoSnap;

typedef struct ED_ALIGN16 EdVpaintHit { /* 96 B */
    float    pos_m[4];      /* posed model-space hit (xyz, w=1) */
    float    nrm_m[4];      /* posed model-space unit normal (xyz, w=0) */
    float    bind_pos_m[4]; /* bind-space barycentric hit (xyz, w=1) */
    float    bind_nrm_m[4]; /* bind-space unit normal (xyz, w=0) */
    float    bary[4];       /* (b0, b1, b2, 0), sum == 1 */
    float    t;             /* ray parameter */
    uint32_t tri_idx;       /* LOD0 triangle index */
    uint32_t nearest_vert;  /* LOD0 corner vertex with largest bary weight */
    uint32_t valid;         /* 1 if hit, 0 otherwise */
} EdVpaintHit;

typedef struct EdVpaintPanelCtx {
    void *user;
    void (*on_before_edit)(void *user, const char *label);
    void (*on_after_edit)(void *user, const char *label);
    bool  show_bake_button; /* default true if ctx == NULL */
    bool  default_open;     /* section initial open state */
    uint8_t pad0, pad1;
} EdVpaintPanelCtx;

typedef struct EdVpaint {
    /* Brush settings */
    bool         enabled;             /* active 3D paint tool toggle */
    bool         mirror_x;            /* pose-independent X-symmetry (default true) */
    bool         front_faces_only;    /* ignore back-facing verts (default true) */
    bool         swatch_sets_pbr;     /* swatch click also sets rough/emis/mat_id */
    bool         auto_propagate_lods; /* propagate LOD0 -> LOD1/2 on stroke end */
    bool         ao_tint_rgb;         /* also subtly multiply RGB on Recalc AO */
    EdVpaintMode mode;                /* default ED_VP_MODE_COLOR */
    uint8_t      mat_id;              /* 0..ED_VP_MAT_COUNT-1 */
    int32_t      active_swatch;       /* 0..ED_VP_SWATCH_COUNT-1, or -1 */

    float        color_srgb[4];       /* sRGB [0..1] RGB, w = 1.0 */
    float        roughness;           /* [0, 1], default 0.65 */
    float        emissive;            /* [0, 1], default 0.0 */
    float        radius_m;            /* [0.02, 1.50], default 0.18 */
    float        strength;            /* [0.02, 1.0], default 0.65 */
    float        falloff;             /* [0, 1] softness (0=hard, 1=soft), default 0.55 */
    float        ao_strength;         /* [0.1, 2.0], default 1.0 */
    float        grit_amount;         /* [0.05, 0.50], default 0.18 */

    /* Live hover & active stroke state */
    bool              stroking;
    bool              stroke_dirty;
    uint8_t           pad0, pad1;
    uint32_t          last_touched_verts;
    uint32_t          last_propagated_verts;
    uint32_t          snap_vert_count;
    uint32_t          snap_arch;
    uint64_t          snap_source_hash;
    float            *posed_pos4;     /* [snap_vert_count * 4] */
    float            *posed_nrm4;     /* [snap_vert_count * 4] */
    EdVpaintVertAttr *stroke_before;  /* [snap_vert_count] pre-stroke attrs */
    EdVpaintHit       hover;

    /* Compact LOD0 undo/redo history */
    EdVpaintUndoSnap  undo_ring[ED_VP_UNDO_MAX];
    uint32_t          undo_count;     /* total valid snapshots in [0..undo_count) */
    uint32_t          undo_cursor;    /* index of next push / current redo boundary */
    EdVpaintUndoSnap  redo_tip;       /* current state saved on first undo */
    bool              has_redo_tip;
    uint8_t           pad2, pad3, pad4;
} EdVpaint;

ED_SA(sizeof(EdVpaintVertAttr) == 12, "EdVpaintVertAttr");
ED_SA(sizeof(EdVpaintHit)      == 96, "EdVpaintHit");

/* -------------------------------------------------------------------------- */
/* 3. Lifecycle, Swatches & Labels                                            */
/* -------------------------------------------------------------------------- */

void ed_vpaint_init(EdVpaint *vp);
void ed_vpaint_shutdown(EdVpaint *vp);
void ed_vpaint_clear_history(EdVpaint *vp);

const EdVpaintSwatch *ed_vpaint_swatches(uint32_t *out_count);
void                  ed_vpaint_apply_swatch(EdVpaint *vp, uint32_t idx, bool include_pbr);
const char           *ed_vpaint_mode_label(EdVpaintMode mode);
const char           *ed_vpaint_mat_label(uint8_t mat_id);

/* -------------------------------------------------------------------------- */
/* 4. Posed-Mesh Raycast, Eyedropper & Brush Strokes                          */
/* -------------------------------------------------------------------------- */

/* Raycasts LOD0 in model space. Uses vp->posed_pos4 (Moller-Trumbore) when an
 * active stroke snapshot matches LOD0, otherwise calls ed_skin_raycast_posed. */
bool ed_vpaint_raycast(const EdRig *rig, const EdPoseSample *pose,
                       const EdVpaint *vp_or_null,
                       const float ro_m[4], const float rd_m[4],
                       EdVpaintHit *out_hit);

/* Samples LOD0 attributes at `hit` (barycentric blend; dominant mat_id). */
bool ed_vpaint_sample_hit(EdVpaint *vp, const EdRig *rig, const EdVpaintHit *hit);

/* Explicit stroke API (also driven automatically by ed_vpaint_update_viewport). */
bool     ed_vpaint_stroke_begin(EdVpaint *vp, const EdRig *rig, const EdPoseSample *pose);
uint32_t ed_vpaint_stroke_apply(EdVpaint *vp, EdRig *rig, const EdPoseSample *pose,
                                const EdVpaintHit *hit, float dt);
bool     ed_vpaint_stroke_end(EdVpaint *vp, EdRig *rig);
void     ed_vpaint_stroke_cancel(EdVpaint *vp, EdRig *rig);

/* -------------------------------------------------------------------------- */
/* 5. Undo/Redo, Global 1-Click Ops & LOD1/LOD2 Propagation                   */
/* -------------------------------------------------------------------------- */

bool ed_vpaint_push_undo(EdVpaint *vp, const EdRig *rig);
bool ed_vpaint_can_undo(const EdVpaint *vp, const EdRig *rig);
bool ed_vpaint_can_redo(const EdVpaint *vp, const EdRig *rig);
bool ed_vpaint_undo(EdVpaint *vp, EdRig *rig);
bool ed_vpaint_redo(EdVpaint *vp, EdRig *rig);

/* 1-click LOD0 operations (return modified vertex count; set mesh_dirty_mask |= 1). */
uint32_t ed_vpaint_apply_darken_grit(EdRig *rig, float amount);
uint32_t ed_vpaint_apply_brighten(EdRig *rig, float amount);
uint32_t ed_vpaint_recalc_crevice_ao(EdRig *rig, float strength, bool tint_rgb);

/* Transfers LOD0 attributes (selected by ED_VP_CHAN_*) to LOD1 and LOD2 via
 * closest-triangle barycentric match (BVH-accelerated, nearest-vert fallback).
 * Sets `rig->mesh_dirty_mask |= (1u << lod)` and returns total verts updated. */
uint32_t ed_vpaint_propagate_lods(EdRig *rig, uint32_t chan_mask);

/* -------------------------------------------------------------------------- */
/* 6. Viewport Interaction, 3D Cursor & Embeddable Panel                      */
/* -------------------------------------------------------------------------- */

/* Per-frame viewport driver (model-space ray ro_m/rd_m). Handles `[` / `]`
 * radius adjust, hover raycast, LMB stroke (respecting Opt/Cmd/Ctrl), and
 * eyedropper. Returns ED_VP_ACT_* bitmask. */
uint32_t ed_vpaint_update_viewport(EdVpaint *vp, EdRig *rig,
                                   const EdPoseSample *pose,
                                   const EdInput *in,
                                   const float ro_m[4], const float rd_m[4],
                                   float dt, bool allow_hit);

/* Queues 3D outer/inner brush rings + normal tick (+ mirrored X ring) via
 * ed_gizmo_ring / ed_gizmo_line. Pass NULL offset and 1.0f scale when
 * model space == world space. */
void ed_vpaint_draw_cursor_3d(const EdVpaint *vp,
                              const float world_offset_or_null[4],
                              float world_scale);

/* Compact embeddable UI section for Animate -> Tools.
 * `ctx` may be NULL. Returns ED_VP_ACT_* bitmask. */
uint32_t ed_vpaint_draw_panel(EdVpaint *vp, EdRig *rig,
                              const EdVpaintPanelCtx *ctx);

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* BOW_ED_VPAINT_H */