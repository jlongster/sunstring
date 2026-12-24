#ifndef BOW_ED_GIZMO_H
#define BOW_ED_GIZMO_H

/*
 * bow Wave 8 — 3D Editor Camera, Picking Ray, Transform Gizmos & Debug Lines
 *
 * Coordinate & Unprojection Contract:
 *   - 3D renders full-bleed behind translucent docks (immune to 1663x1080 cap).
 *   - u = mx_pt / w_pt, v = my_pt / h_pt, ndc = (2*u - 1, 1 - 2*v).
 *   - Unproject (ndc, 0, 1) and (ndc, 1, 1) via inv_view_proj (divide by .w;
 *     NEVER pass 0.04!).
 *   - When sampling _depthTex at (u * render_w, v * render_h), reject d < 0.04
 *     (viewmodel) and d >= 0.999999 (sky), then remap z_ndc = (d - 0.04) / 0.96.
 *   - Gizmos render post-tonemap at native Retina in bow.P8.composite with
 *     constant ED_GIZMO_SCREEN_PT (96 pt) screen size.
 *   - Zero 3-lane vectors: all 3D positions/dirs/quats use float[4].
 */

#include <stdbool.h>
#include <stdint.h>

#include "ed_ui.h"

#ifdef __cplusplus
extern "C" {
#endif

#define ED_GIZMO_SCREEN_PT   96.0f
#define ED_GIZMO_HIT_PAD_PT  8.0f

typedef enum : uint8_t {
    ED_TOOL_SELECT = 0u, /* Q */
    ED_TOOL_MOVE   = 1u, /* W */
    ED_TOOL_ROTATE = 2u, /* E */
    ED_TOOL_SCALE  = 3u  /* R */
} EdTool;

typedef enum : uint8_t {
    ED_SPACE_WORLD = 0u,
    ED_SPACE_LOCAL = 1u
} EdCoordSpace;

typedef enum : uint8_t {
    ED_PIVOT_ACTIVE = 0u,
    ED_PIVOT_CENTER = 1u
} EdPivotMode;

typedef enum : uint8_t {
    ED_GH_NONE = 0u,
    ED_GH_X    = 1u,
    ED_GH_Y    = 2u,
    ED_GH_Z    = 3u,
    ED_GH_XY   = 4u,
    ED_GH_YZ   = 5u,
    ED_GH_XZ   = 6u,
    ED_GH_VIEW = 7u,
    ED_GH_ALL  = 8u
} EdGizmoHandle;

typedef enum : uint8_t {
    ED_LOCK_NONE = 0u,
    ED_LOCK_X    = 1u,
    ED_LOCK_Y    = 2u,
    ED_LOCK_Z    = 3u,
    ED_LOCK_XY   = 4u,
    ED_LOCK_YZ   = 5u,
    ED_LOCK_XZ   = 6u
} EdAxisLock;

/* EdGizmoDelta.events bitmask */
enum : uint32_t {
    ED_GEV_NONE      = 0u,
    ED_GEV_STARTED   = 1u << 0,
    ED_GEV_CHANGED   = 1u << 1,
    ED_GEV_COMMITTED = 1u << 2,
    ED_GEV_CANCELLED = 1u << 3,
    ED_GEV_CLONE_REQ = 1u << 4  /* Opt+drag clone requested on drag start */
};

typedef struct ED_ALIGN16 EdRay { /* 32 B; d.xyz unit, o.w=1, d.w=0 */
    float o[4];
    float d[4];
} EdRay;

typedef struct EdCam {
    float   pos[4];          /* xyz, w = 1 */
    float   pivot[4];        /* xyz, w = orbit distance (m) */
    float   yaw;             /* rad */
    float   pitch;           /* rad, clamped (-1.53, +1.53) */
    float   fov_deg;         /* default 60 */
    float   fly_speed;       /* m/s, default 14 */
    float   ortho_h;         /* world height when is_ortho != 0 */
    float   focus_dist;
    uint8_t is_ortho;
    uint8_t focusing;
    uint8_t pad0;
    uint8_t pad1;
    float   focus_target[4]; /* xyz, w = 1 */
} EdCam;

typedef struct EdGizmoState {
    EdTool        tool;
    EdCoordSpace  space;
    EdPivotMode   pivot;
    EdGizmoHandle hot;
    EdGizmoHandle active;
    EdAxisLock    axis_lock;
    bool          snap_on;
    bool          clone_on_drag;
    bool          non_uniform_scale;
    bool          lock_is_local; /* double-tap X/Y/Z */
    uint8_t       pad0, pad1;
    float         snap_move;     /* default 1.0 m */
    float         snap_deg;      /* default 15.0 deg */
    float         snap_scale;    /* default 0.1 */
    float         screen_pt;     /* default ED_GIZMO_SCREEN_PT (96) */
    float         p0[4];         /* drag-start world pos */
    float         q0[4];         /* drag-start world quat xyzw */
    float         r0[4];         /* drag-start hit vector / plane normal */
    float         s0[4];         /* drag-start scale (xyz, w=1) */
    float         t0_scr[2];     /* screen tangent */
    float         m0_pt[2];      /* drag-start mouse pt */
    float         u0;
    float         accum_ang;
    float         pad2, pad3;
} EdGizmoState;

typedef struct ED_ALIGN16 EdGizmoDelta { /* 64 B */
    float    dpos[4];   /* world delta translation (xyz, w=0) */
    float    dquat[4];  /* delta rotation quat (xyzw) */
    float    dscale[4]; /* multiplicative scale (xyz; uniform unless non_uniform_scale, w=1) */
    uint32_t events;    /* ED_GEV_* */
    uint32_t pad0, pad1, pad2;
} EdGizmoDelta;

ED_SA(sizeof(EdRay)        == 32, "EdRay");
ED_SA(sizeof(EdGizmoDelta) == 64, "EdGizmoDelta");

/* -------------------------------------------------------------------------- */
/* 1. Projection, Unprojection & Analytic Ray Intersection                    */
/* -------------------------------------------------------------------------- */

EdGizmoFrame ed_gizmo_frame_make(const float view_proj[16], const float inv_view_proj[16],
                                 const float cam_pos[4], const float cam_fwd[4],
                                 float w_pt, float h_pt, float dpr, float ortho_h,
                                 uint32_t draw_w, uint32_t draw_h,
                                 uint32_t render_w, uint32_t render_h);

EdRay ed_gizmo_ray_from_pt(const EdGizmoFrame *f, float mx_pt, float my_pt);
bool  ed_gizmo_project_pt(const EdGizmoFrame *f, const float pos_ws[4],
                          float *out_x_pt, float *out_y_pt, float *out_z_ndc);
bool  ed_gizmo_unproject_depth(const EdGizmoFrame *f, float mx_pt, float my_pt,
                               float d_buf, float out_ws[4]);

bool  ed_gizmo_ray_plane(const EdRay *r, const float p0[4], const float n[4], float *out_t);
bool  ed_gizmo_ray_sphere(const EdRay *r, const float c[4], float radius, float *out_t);
bool  ed_gizmo_ray_aabb(const EdRay *r, const float bmin[4], const float bmax[4], float *out_t);
bool  ed_gizmo_ray_capsule(const EdRay *r, const float a[4], const float b[4],
                           float radius, float *out_t);
bool  ed_gizmo_ray_tri(const EdRay *r, const float v0[4], const float v1[4],
                       const float v2[4], float *out_t, float *out_u, float *out_v);

/* -------------------------------------------------------------------------- */
/* 2. Editor 3D Camera (RMB+WASD/QE fly, Opt+LMB orbit, MMB pan, F focus)     */
/* -------------------------------------------------------------------------- */

void ed_gizmo_cam_init(EdCam *c);
void ed_gizmo_cam_set_pose(EdCam *c, const float pos[4], float yaw, float pitch);
void ed_gizmo_cam_update(EdCam *c, const EdInput *in, EdRect vp_pt, float dt,
                         bool allow_nav, bool *out_locking_rmb);
void ed_gizmo_cam_focus_aabb(EdCam *c, const float bmin[4], const float bmax[4]);
void ed_gizmo_cam_build_matrices(const EdCam *c, float aspect,
                                 float out_v[16], float out_p[16],
                                 float out_vp[16], float out_ivp[16]);

/* -------------------------------------------------------------------------- */
/* 3. Transform Gizmo Manipulation                                            */
/* -------------------------------------------------------------------------- */

void         ed_gizmo_state_init(EdGizmoState *g);
void         ed_gizmo_begin(const EdGizmoFrame *f);
void         ed_gizmo_end(uint32_t *out_nan_verts);
EdGizmoDelta ed_gizmo_manipulate(EdGizmoState *g, const EdInput *in,
                                 const float pos[4], const float quat[4],
                                 bool allow_hit);
/* Lightweight 3D point handle (e.g. IK pole, motion-arc key, lure, obstacle). */
EdGizmoDelta ed_gizmo_manipulate_point(uint64_t id, const EdInput *in,
                                       const float pos[4], float radius_pt,
                                       uint32_t col, bool allow_hit);
bool         ed_gizmo_is_hot(const EdGizmoState *g);
bool         ed_gizmo_is_active(const EdGizmoState *g);
void         ed_gizmo_cancel(EdGizmoState *g);

/* -------------------------------------------------------------------------- */
/* 4. 3D Debug Primitives (queued into P8 slice G+1 [0.10, 0.12])             */
/* -------------------------------------------------------------------------- */

void ed_gizmo_prim(const EdGizmoPrim *p);
void ed_gizmo_line(const float a[4], const float b[4], uint32_t col, float width_pt, bool depth_cue);
void ed_gizmo_axes(const float pos[4], const float quat[4], float len_m, bool depth_cue);
void ed_gizmo_aabb(const float bmin[4], const float bmax[4], uint32_t col, bool depth_cue);
void ed_gizmo_obb(const float center[4], const float half_ext[4], const float quat[4],
                  uint32_t col, bool depth_cue);
void ed_gizmo_capsule(const float base[4], float r, float h, uint32_t col, bool depth_cue);
void ed_gizmo_sphere(const float c[4], float r, uint32_t col, bool depth_cue);
void ed_gizmo_ring(const float c[4], const float normal[4], float r, uint32_t col,
                   float width_pt, bool depth_cue);
void ed_gizmo_cone(const float base[4], const float tip[4], float r, uint32_t col, bool depth_cue);
void ed_gizmo_grid(const float center[4], float half_extent_m, float step_m, uint32_t col);

/* -------------------------------------------------------------------------- */
/* 5. Metal 3.2 Backend (ObjC ARC only)                                       */
/* -------------------------------------------------------------------------- */

#ifdef __OBJC__
@protocol MTLDevice, MTLLibrary, MTLRenderCommandEncoder, MTLTexture;
bool ed_gizmo_init(id<MTLDevice> dev, id<MTLLibrary> lib);
/* P8 slice G+1 [0.10, 0.12]: debug lines/shapes (soft-occluded vs depth_tex). */
void ed_gizmo_encode_lines(id<MTLRenderCommandEncoder> enc, uint32_t ring_slot,
                           id<MTLTexture> depth_tex);
/* P8 slice G+3 [0.00, 0.02]: interactive transform gizmo handles. */
void ed_gizmo_encode_handles(id<MTLRenderCommandEncoder> enc, uint32_t ring_slot,
                             id<MTLTexture> depth_tex);
/* Convenience: encodes lines then handles (when no X-ray bones sit between). */
void ed_gizmo_encode(id<MTLRenderCommandEncoder> enc, uint32_t ring_slot,
                     id<MTLTexture> depth_tex);
void ed_gizmo_shutdown(void);
#endif

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* BOW_ED_GIZMO_H */