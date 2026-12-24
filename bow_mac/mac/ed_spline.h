#ifndef BOW_ED_SPLINE_H
#define BOW_ED_SPLINE_H

/*
 * bow — 3D Catmull-Rom / Centripetal Spline Scatter Tool (`ed_spline.h`)
 *
 * - Up to 8 named 3D Catmull-Rom splines (up to 64 control points each),
 *   open or closed loop, with Uniform (0.0), Centripetal (0.5, default), or
 *   Chordal (1.0) knot parameterization.
 * - Cached arc-length LUT (16 substeps/segment) so scatter spacing is truly
 *   uniform in meters regardless of control-point density.
 * - Deterministic PCG32 scatter/stamp of single `BowProp` kind or alternating
 *   pair, lateral offset (including `both_sides` avenue mode), tangent
 *   alignment (matching bow_core: +Z -> (sin yaw, cos yaw)), yaw offset,
 *   scale range, XZ jitter, and optional terrain-height snapping.
 * - Live 3D preview via `ed_gizmo` (smooth curve, lateral rails, draggable
 *   control-point handles, and ghost instance ticks) or an optional caller
 *   line callback.
 * - 1-click sample presets (Avenue, Circle Ring, S-Curve Trail, Perimeter Arc),
 *   1-click Bake-to-Props callback, atomic JSON Save/Load, and compact
 *   immediate-mode `ed_ui` panel (`ed_spline_draw_panel`).
 * - Pure C23 & ObjC-ARC compatible. Zero 3-lane vectors (all 3D vectors float[4]).
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "host_mac.h"
#include "ed_ui.h"
#include "ed_gizmo.h"

#ifdef __cplusplus
extern "C" {
#endif

/* -------------------------------------------------------------------------- */
/* 1. Constants & Enums                                                       */
/* -------------------------------------------------------------------------- */

#define ED_SPLINE_SCHEMA              1u
#define ED_SPLINE_MAX_SPLINES         8u
#define ED_SPLINE_MAX_POINTS          64u
#define ED_SPLINE_LUT_SUBSTEPS        16u
#define ED_SPLINE_MAX_LUT             (ED_SPLINE_MAX_POINTS * ED_SPLINE_LUT_SUBSTEPS + 1u)
#define ED_SPLINE_MAX_PREVIEW         512u
#define ED_SPLINE_NAME_CAP            48u
#define ED_SPLINE_PATH_CAP            512u
#define ED_SPLINE_SPACING_MIN_M       1.0f
#define ED_SPLINE_SPACING_MAX_M       30.0f
#define ED_SPLINE_DEFAULT_SEED        45079u

typedef enum : uint8_t {
    ED_SPLINE_MODE_UNIFORM     = 0u, /* alpha = 0.0 */
    ED_SPLINE_MODE_CENTRIPETAL = 1u, /* alpha = 0.5 (no cusps/self-loops) */
    ED_SPLINE_MODE_CHORDAL     = 2u, /* alpha = 1.0 */
    ED_SPLINE_MODE_COUNT       = 3u
} EdSplineMode;

typedef enum : uint8_t {
    ED_SPLINE_PRESET_AVENUE        = 0u,
    ED_SPLINE_PRESET_CIRCLE_RING   = 1u,
    ED_SPLINE_PRESET_S_CURVE_TRAIL = 2u,
    ED_SPLINE_PRESET_PERIMETER_ARC = 3u,
    ED_SPLINE_PRESET_COUNT         = 4u
} EdSplinePreset;

typedef enum : uint8_t {
    ED_SPLINE_ACT_NONE      = 0u,
    ED_SPLINE_ACT_EDITED    = 1u,
    ED_SPLINE_ACT_PRESET    = 2u,
    ED_SPLINE_ACT_BAKED     = 3u,
    ED_SPLINE_ACT_SAVED     = 4u,
    ED_SPLINE_ACT_LOADED    = 5u,
    ED_SPLINE_ACT_CREATED   = 6u,
    ED_SPLINE_ACT_DELETED   = 7u
} EdSplineAction;

/* -------------------------------------------------------------------------- */
/* 2. Callbacks                                                               */
/* -------------------------------------------------------------------------- */

/* Returns world-space terrain height (m) at (x, z). */
typedef float (*EdSplineTerrainFn)(void *user, float x, float z);

/* Commits `count` generated BowProp instances into the host document/scene.
 * Returns the number of props actually accepted/added. */
typedef uint32_t (*EdSplineBakeFn)(void *user, const BowProp *props,
                                   uint32_t count, const char *spline_name);

/* Optional custom 3D line sink for headless/custom preview rendering.
 * `a` and `b` are world-space float[4] (xyz, w=1); `col` is sRGB 0xAARRGGBB. */
typedef void (*EdSplineLineFn)(void *user, const float a[4], const float b[4],
                               uint32_t col, float width_pt, bool depth_cue);

typedef struct EdSplineCallbacks {
    EdSplineTerrainFn terrain_fn;    /* nullable: if NULL, keeps spline Y */
    void             *terrain_user;
    EdSplineBakeFn    bake_fn;       /* nullable: disables live bake commit */
    void             *bake_user;
    EdSplineLineFn    line_fn;       /* nullable: uses ed_gizmo_* directly */
    void             *line_user;
    float             preset_origin[4]; /* xyz anchor for 1-click presets, w=1 */
} EdSplineCallbacks;

/* -------------------------------------------------------------------------- */
/* 3. Data Types (Zero 3-Lane Vectors)                                        */
/* -------------------------------------------------------------------------- */

typedef struct EdSplineScatterCfg {
    uint32_t kind_a;           /* PROP_PINE..PROP_TARGET */
    uint32_t kind_b;           /* PROP_PINE..PROP_TARGET (used when alternate) */
    float    spacing_m;        /* [1.0, 30.0] m along arc length */
    float    lateral_offset;   /* [-25.0, 25.0] m along horizontal right normal */
    float    yaw_offset_deg;   /* [-180.0, 180.0] deg */
    float    scale_min;        /* [0.2, 4.0] */
    float    scale_max;        /* [0.2, 4.0] */
    float    jitter_m;         /* [0.0, 8.0] m XZ jitter radius */
    float    y_offset;         /* [-4.0, 8.0] m vertical offset (e.g. -0.15 sink) */
    uint32_t seed;             /* deterministic PCG32 seed */
    bool     alternate;        /* alternate kind_a / kind_b per step */
    bool     both_sides;       /* avenue mode: emit +lateral and -lateral */
    bool     align_to_tangent; /* yaw follows horizontal spline tangent */
    bool     mirror_yaw;       /* flip opposite side by 180 deg when both_sides */
    bool     ground_snap;      /* sample terrain_fn(x, z) per instance */
    bool     include_end;      /* open splines: allow stamp at final arc end */
    uint8_t  pad0, pad1;
} EdSplineScatterCfg;

typedef struct EdSpline {
    char               name[ED_SPLINE_NAME_CAP];
    uint32_t           uid;
    uint32_t           point_count;
    int32_t            selected_point; /* -1 if none */
    EdSplineMode       mode;
    bool               closed;
    bool               visible;
    bool               lut_dirty;
    float              points[ED_SPLINE_MAX_POINTS][4]; /* xyz, w=1 */
    EdSplineScatterCfg scatter;

    /* Cached arc-length parameterization LUT (rebuilt on demand) */
    uint32_t           lut_count;
    float              total_length_m;
    float              lut_s[ED_SPLINE_MAX_LUT]; /* cumulative arc length (m) */
    float              lut_u[ED_SPLINE_MAX_LUT]; /* global param in [0, seg_count] */
} EdSpline;

typedef struct EdSplineTool {
    EdSpline splines[ED_SPLINE_MAX_SPLINES];
    uint32_t count;
    int32_t  active;           /* 0..count-1, or -1 when empty */
    uint32_t next_uid;
    bool     show_preview;     /* master 3D preview toggle */
    bool     show_ghost_ticks; /* draw scattered prop ghost ticks */
    bool     show_handles;     /* draw/drag control-point handles */
    bool     show_hull;        /* draw faint control polygon */
    bool     show_inactive;    /* draw non-active visible splines dimmed */
    bool     snap_curve_vis;   /* drape preview curve onto terrain when ground_snap */
    uint8_t  pad0, pad1;
    uint32_t last_baked_count;
    uint32_t last_preview_count;
    char     json_path[ED_SPLINE_PATH_CAP];
    char     last_status[96];
} EdSplineTool;

/* -------------------------------------------------------------------------- */
/* 4. Lifecycle, Spline CRUD & Metadata                                       */
/* -------------------------------------------------------------------------- */

void        ed_spline_scatter_default(EdSplineScatterCfg *cfg);
void        ed_spline_tool_init(EdSplineTool *tool);
const char *ed_spline_mode_name(EdSplineMode mode);
const char *ed_spline_preset_name(EdSplinePreset preset);
const char *ed_spline_prop_kind_name(uint32_t kind);
float       ed_spline_mode_alpha(EdSplineMode mode);

/* Returns index of newly created spline, or -1 if at ED_SPLINE_MAX_SPLINES. */
int32_t     ed_spline_add(EdSplineTool *tool, const char *name);
int32_t     ed_spline_duplicate(EdSplineTool *tool, int32_t idx);
bool        ed_spline_remove(EdSplineTool *tool, int32_t idx);
EdSpline   *ed_spline_get_active(EdSplineTool *tool);

/* Control-point editing (automatically marks `lut_dirty = true`). */
int32_t     ed_spline_add_point(EdSpline *sp, float x, float y, float z);
int32_t     ed_spline_insert_point(EdSpline *sp, uint32_t at_idx, float x, float y, float z);
bool        ed_spline_remove_point(EdSpline *sp, uint32_t idx);
bool        ed_spline_set_point(EdSpline *sp, uint32_t idx, float x, float y, float z);
void        ed_spline_clear_points(EdSpline *sp);
void        ed_spline_reverse(EdSpline *sp);
void        ed_spline_snap_points_to_ground(EdSpline *sp,
                                            EdSplineTerrainFn terrain_fn,
                                            void *terrain_user);

/* 1-click sample presets centered at (cx, cy, cz). */
bool        ed_spline_apply_preset(EdSpline *sp, EdSplinePreset preset,
                                   float cx, float cy, float cz,
                                   EdSplineTerrainFn terrain_fn,
                                   void *terrain_user);

/* -------------------------------------------------------------------------- */
/* 5. Evaluation & Arc-Length Parameterization                                */
/* -------------------------------------------------------------------------- */

uint32_t ed_spline_segment_count(const EdSpline *sp);
void     ed_spline_rebuild_lut(EdSpline *sp);
float    ed_spline_length(EdSpline *sp);

/* Evaluates at normalized curve parameter `u01` in [0, 1].
 * `out_pos` (w=1) and `out_tan` (unit xyz, w=0) are each nullable. */
bool     ed_spline_eval_u(const EdSpline *sp, float u01,
                          float out_pos[4], float out_tan[4]);

/* Evaluates at arc-length distance `dist_m` in [0, total_length_m] (clamped,
 * or wrapped for closed splines). Uses cached LUT (builds temporary LUT if
 * `sp->lut_dirty` is true so `const` callers stay accurate). */
bool     ed_spline_eval_at_dist(const EdSpline *sp, float dist_m,
                                float out_pos[4], float out_tan[4]);

/* -------------------------------------------------------------------------- */
/* 6. Scatter Generation & 1-Click Bake                                       */
/* -------------------------------------------------------------------------- */

/* Returns expected instance count for `sp` (capped at `max_cap` if > 0). */
uint32_t ed_spline_estimate_count(EdSpline *sp, uint32_t max_cap);

/* Pure deterministic generator: writes up to `max_out` BowProp entries into
 * `out_props`. Returns number of generated props. */
uint32_t ed_spline_generate_props(const EdSpline *sp,
                                  EdSplineTerrainFn terrain_fn,
                                  void *terrain_user,
                                  BowProp *out_props, uint32_t max_out);

/* Generates props for `tool->splines[spline_idx]` and passes them to `bake_fn`.
 * Returns number of props accepted by `bake_fn`. */
uint32_t ed_spline_bake(EdSplineTool *tool, int32_t spline_idx,
                        EdSplineTerrainFn terrain_fn, void *terrain_user,
                        EdSplineBakeFn bake_fn, void *bake_user);

/* -------------------------------------------------------------------------- */
/* 7. Live 3D Preview (ed_gizmo or custom line callback)                      */
/* -------------------------------------------------------------------------- */

/* Draws visible splines, control-point handles, and ghost instance ticks.
 * When `cbs == NULL || cbs->line_fn == NULL`, submits to `ed_gizmo_*` and (if
 * `in != NULL && allow_hit && tool->show_handles`) lets the user drag active
 * control points via `ed_gizmo_manipulate_point`.
 * Returns true if a control point was moved or selected this frame. */
bool     ed_spline_draw_preview(EdSplineTool *tool, const EdInput *in,
                                bool allow_hit, const EdSplineCallbacks *cbs);

/* -------------------------------------------------------------------------- */
/* 8. JSON Persistence (Atomic NSJSONSerialization)                           */
/* -------------------------------------------------------------------------- */

bool     ed_spline_save_json(const EdSplineTool *tool, const char *path);
bool     ed_spline_load_json(EdSplineTool *tool, const char *path);

/* -------------------------------------------------------------------------- */
/* 9. Immediate-Mode UI Panel (`ed_ui.h`)                                     */
/* -------------------------------------------------------------------------- */

/* Draws controls inside the caller's currently open `ed_ui` panel. */
EdSplineAction ed_spline_draw_contents(EdSplineTool *tool,
                                       const EdSplineCallbacks *cbs);

/* Draws a standalone scrollable "Spline Scatter" panel inside `rect`. */
EdSplineAction ed_spline_draw_panel(EdSplineTool *tool,
                                    const EdSplineCallbacks *cbs,
                                    EdRect rect);

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* BOW_ED_SPLINE_H */