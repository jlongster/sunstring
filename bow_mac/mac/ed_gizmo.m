/*
 * bow Wave 8 — 3D Editor Camera, Picking Ray, Transform Gizmos & Debug Draw
 *
 * Implements `ed_gizmo.h` strictly in C23 + Objective-C ARC + Metal 3.2:
 *   - Column-major RH-ZO matrices matching `bow_core/src/sim.blood` (z in [0, 1]).
 *   - Exact Retina-safe point-space projection/unprojection & split-viewport
 *     depth remap (`d in [0.04, 0.999999) -> z_ndc = (d - 0.04) / 0.96`).
 *   - 3D editor camera: RMB+WASD/QE fly + scroll speed, Opt+LMB/MMB orbit,
 *     MMB pan, Opt+RMB dolly, trackpad pinch/2-finger, smooth `F` focus lerp,
 *     and front/side/top/persp views (Numpad 1/3/7/5 and Ctrl+1/3/7/5).
 *   - Crisp screen-space-constant Q/W/E/R transform gizmos (local/world,
 *     grid/angle/scale snap, Shift 0.1x fine, Ctrl snap toggle, X/Y/Z axis lock,
 *     Opt+drag clone request, 1-step Undo-coalescing drag events) + 3D point handle.
 *   - 3D debug-draw batcher: AA lines, axes, AABB, OBB, capsule, sphere, ring,
 *     cone, analytic AA distance-faded ground grid, soft-occluded & X-ray modes,
 *     rendered post-tonemap at full native Retina in `bow.P8.composite`.
 *   - Zero 3-lane vectors in any struct.
 */

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <float.h>
#include <math.h>
#include <stdio.h>
#include <string.h>

#include "ed_gizmo.h"

/* -------------------------------------------------------------------------- */
/* 0. Constants & Internal GPU Structs (mirror shaders/ed_gizmo.metal)         */
/* -------------------------------------------------------------------------- */

#define EG_PI           3.14159265358979323846f
#define EG_TAU          6.28318530717958647692f
#define EG_DEG2RAD      (EG_PI / 180.0f)
#define EG_RAD2DEG      (180.0f / EG_PI)
#define EG_PITCH_MAX    1.53f

#define EG_DBG_LINE_CAP   16384u
#define EG_DBG_VERT_CAP   8192u
#define EG_GRID_CAP       8u
#define EG_HDL_LINE_CAP   2048u
#define EG_HDL_BG_CAP     1536u
#define EG_HDL_FG_CAP     3072u
#define EG_HDL_VERT_CAP   (EG_HDL_BG_CAP + EG_HDL_FG_CAP)

/* macOS Carbon numpad virtual keycodes (non-conflicting with SYNTHESIS §5.2) */
#define EG_KEY_KP_1     0x53u
#define EG_KEY_KP_3     0x55u
#define EG_KEY_KP_5     0x57u
#define EG_KEY_KP_7     0x59u

/* Highlight & neutral gizmo colors (sRGB 0xAARRGGBB) */
#define EG_COL_HOT      0xFFFFE082u
#define EG_COL_ACTIVE   ED_COL_BONE_SEL /* 0xFFFFD166 */
#define EG_COL_VIEW     0xFFE2E8F0u
#define EG_COL_RIM      0x34FFFFFFu
#define EG_COL_GUIDE    0x88FFD166u

typedef struct ED_ALIGN16 EdGizmoVert { /* 48 B — matches ed_gizmo.metal */
    float    pos[4];   /* xyz = world pos, w = 1 */
    float    nrm[4];   /* xyz = world normal (or uv.xy, r_px), w = shade_mode */
    uint32_t col;      /* sRGB 0xAARRGGBB */
    uint32_t flags;    /* ED_GPF_* */
    uint32_t pad0;
    uint32_t pad1;
} EdGizmoVert;

typedef struct ED_ALIGN16 EdGizmoPassParams { /* 16 B — matches ed_gizmo.metal */
    uint32_t has_depth;
    float    occ_alpha;
    float    pad0;
    float    pad1;
} EdGizmoPassParams;

ED_SA(sizeof(EdGizmoVert) == 48 && ED_ALIGNOF(EdGizmoVert) == 16, "EdGizmoVert");
ED_SA(sizeof(EdGizmoPassParams) == 16 && ED_ALIGNOF(EdGizmoPassParams) == 16, "EdGizmoPassParams");

/* -------------------------------------------------------------------------- */
/* 1. Compact Scalar / float[4] / Quat / Column-Major Mat4 Math               */
/* -------------------------------------------------------------------------- */

static inline float eg_clampf(float x, float lo, float hi) {
    return x < lo ? lo : (x > hi ? hi : x);
}

static inline float eg_maxf(float a, float b) { return a > b ? a : b; }
static inline float eg_minf(float a, float b) { return a < b ? a : b; }

static inline float eg_wrap_pi(float a) {
    while (a >  EG_PI) a -= EG_TAU;
    while (a < -EG_PI) a += EG_TAU;
    return a;
}

static inline float eg_snapf(float v, float step) {
    if (step <= 1e-6f || !isfinite(step)) return v;
    return roundf(v / step) * step;
}

static inline bool eg_fin3(const float v[4]) {
    return v && isfinite(v[0]) && isfinite(v[1]) && isfinite(v[2]);
}

static inline bool eg_fin4(const float v[4]) {
    return v && isfinite(v[0]) && isfinite(v[1]) && isfinite(v[2]) && isfinite(v[3]);
}

static inline void eg_vset(float o[4], float x, float y, float z, float w) {
    o[0] = x; o[1] = y; o[2] = z; o[3] = w;
}

static inline void eg_vcpy(float o[4], const float a[4]) {
    o[0] = a[0]; o[1] = a[1]; o[2] = a[2]; o[3] = a[3];
}

static inline void eg_vadd(float o[4], const float a[4], const float b[4]) {
    o[0] = a[0] + b[0]; o[1] = a[1] + b[1]; o[2] = a[2] + b[2]; o[3] = 0.0f;
}

static inline void eg_vsub(float o[4], const float a[4], const float b[4]) {
    o[0] = a[0] - b[0]; o[1] = a[1] - b[1]; o[2] = a[2] - b[2]; o[3] = 0.0f;
}

static inline void eg_vscale(float o[4], const float a[4], float s) {
    o[0] = a[0] * s; o[1] = a[1] * s; o[2] = a[2] * s; o[3] = 0.0f;
}

static inline void eg_vmadd(float o[4], const float a[4], const float b[4], float s) {
    o[0] = a[0] + b[0] * s; o[1] = a[1] + b[1] * s; o[2] = a[2] + b[2] * s; o[3] = 1.0f;
}

static inline float eg_vdot(const float a[4], const float b[4]) {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

static inline float eg_vlen(const float a[4]) {
    return sqrtf(eg_vdot(a, a));
}

static inline void eg_vcross(float o[4], const float a[4], const float b[4]) {
    float x = a[1] * b[2] - a[2] * b[1];
    float y = a[2] * b[0] - a[0] * b[2];
    float z = a[0] * b[1] - a[1] * b[0];
    o[0] = x; o[1] = y; o[2] = z; o[3] = 0.0f;
}

static inline float eg_vnorm(float o[4], const float a[4]) {
    float l = eg_vlen(a);
    if (l > 1e-8f && isfinite(l)) {
        float inv = 1.0f / l;
        o[0] = a[0] * inv; o[1] = a[1] * inv; o[2] = a[2] * inv; o[3] = 0.0f;
        return l;
    }
    o[0] = 0.0f; o[1] = 0.0f; o[2] = 0.0f; o[3] = 0.0f;
    return 0.0f;
}

static inline void eg_onb(const float n_in[4], float u[4], float v[4], float n[4]) {
    if (eg_vnorm(n, n_in) < 1e-6f) {
        eg_vset(n, 0.0f, 1.0f, 0.0f, 0.0f);
    }
    float ref[4];
    if (fabsf(n[1]) < 0.92f) eg_vset(ref, 0.0f, 1.0f, 0.0f, 0.0f);
    else                      eg_vset(ref, 1.0f, 0.0f, 0.0f, 0.0f);
    float tmp[4];
    eg_vcross(tmp, ref, n);
    eg_vnorm(u, tmp);
    eg_vcross(v, n, u);
    eg_vnorm(v, v);
}

static inline void eg_qnorm(float o[4], const float q[4]) {
    if (!q || !eg_fin4(q)) {
        eg_vset(o, 0.0f, 0.0f, 0.0f, 1.0f);
        return;
    }
    float l2 = q[0]*q[0] + q[1]*q[1] + q[2]*q[2] + q[3]*q[3];
    if (l2 > 1e-12f) {
        float inv = 1.0f / sqrtf(l2);
        eg_vset(o, q[0]*inv, q[1]*inv, q[2]*inv, q[3]*inv);
    } else {
        eg_vset(o, 0.0f, 0.0f, 0.0f, 1.0f);
    }
}

static inline void eg_qconj(float o[4], const float q[4]) {
    eg_vset(o, -q[0], -q[1], -q[2], q[3]);
}

static inline void eg_qmul(float o[4], const float a[4], const float b[4]) {
    float x = a[3]*b[0] + a[0]*b[3] + a[1]*b[2] - a[2]*b[1];
    float y = a[3]*b[1] - a[0]*b[2] + a[1]*b[3] + a[2]*b[0];
    float z = a[3]*b[2] + a[0]*b[1] - a[1]*b[0] + a[2]*b[3];
    float w = a[3]*b[3] - a[0]*b[0] - a[1]*b[1] - a[2]*b[2];
    eg_vset(o, x, y, z, w);
}

static inline void eg_qaxis_angle(float o[4], const float axis[4], float rad) {
    float n[4];
    if (eg_vnorm(n, axis) < 1e-6f || !isfinite(rad)) {
        eg_vset(o, 0.0f, 0.0f, 0.0f, 1.0f);
        return;
    }
    float h = 0.5f * rad;
    float s = sinf(h);
    eg_vset(o, n[0]*s, n[1]*s, n[2]*s, cosf(h));
}

static inline void eg_qbasis(const float q_in[4], float ax[4], float ay[4], float az[4]) {
    float q[4];
    eg_qnorm(q, q_in);
    float x = q[0], y = q[1], z = q[2], w = q[3];
    float xx = x*x, yy = y*y, zz = z*z;
    float xy = x*y, xz = x*z, yz = y*z;
    float wx = w*x, wy = w*y, wz = w*z;
    eg_vset(ax, 1.0f - 2.0f*(yy + zz), 2.0f*(xy + wz),        2.0f*(xz - wy),        0.0f);
    eg_vset(ay, 2.0f*(xy - wz),        1.0f - 2.0f*(xx + zz), 2.0f*(yz + wx),        0.0f);
    eg_vset(az, 2.0f*(xz + wy),        2.0f*(yz - wx),        1.0f - 2.0f*(xx + yy), 0.0f);
}

static inline void eg_m4_mul(float out[16], const float a[16], const float b[16]) {
    float tmp[16];
    for (int c = 0; c < 4; ++c) {
        int cb = c * 4;
        float b0 = b[cb + 0], b1 = b[cb + 1], b2 = b[cb + 2], b3 = b[cb + 3];
        for (int r = 0; r < 4; ++r) {
            tmp[cb + r] = a[r]*b0 + a[4 + r]*b1 + a[8 + r]*b2 + a[12 + r]*b3;
        }
    }
    memcpy(out, tmp, sizeof(tmp));
}

static inline void eg_m4_mul_v4(float out[4], const float m[16], const float v[4]) {
    float x = v[0], y = v[1], z = v[2], w = v[3];
    out[0] = m[0]*x + m[4]*y + m[8]*z  + m[12]*w;
    out[1] = m[1]*x + m[5]*y + m[9]*z  + m[13]*w;
    out[2] = m[2]*x + m[6]*y + m[10]*z + m[14]*w;
    out[3] = m[3]*x + m[7]*y + m[11]*z + m[15]*w;
}

static inline uint32_t eg_col_mul_alpha(uint32_t argb, float mul) {
    float a = (float)((argb >> 24u) & 0xFFu) * (1.0f / 255.0f);
    return ed_col_with_alpha(argb, a * mul);
}

static inline void eg_cam_basis(float yaw, float pitch, float fwd[4], float right[4], float up[4]) {
    float cp = cosf(pitch);
    float sp = sinf(pitch);
    float sy = sinf(yaw);
    float cy = cosf(yaw);
    /* Matches host_mac.m: fwd = (sin(yaw)*cos(pitch), sin(pitch), -cos(yaw)*cos(pitch)). */
    eg_vset(fwd,   sy * cp,  sp, -cy * cp, 0.0f);
    eg_vset(right, cy,       0.0f, sy,     0.0f);
    eg_vset(up,   -sy * sp,  cp,  cy * sp, 0.0f);
}

static inline float eg_pt_seg_dist2(float px, float py, float ax, float ay, float bx, float by, float *out_t) {
    float abx = bx - ax, aby = by - ay;
    float apx = px - ax, apy = py - ay;
    float ab2 = abx * abx + aby * aby;
    float t = (ab2 > 1e-8f) ? eg_clampf((apx * abx + apy * aby) / ab2, 0.0f, 1.0f) : 0.0f;
    if (out_t) *out_t = t;
    float dx = apx - abx * t;
    float dy = apy - aby * t;
    return dx * dx + dy * dy;
}

static inline EdGizmoDelta eg_delta_identity(void) {
    EdGizmoDelta d;
    memset(&d, 0, sizeof(d));
    d.dquat[3]  = 1.0f;
    d.dscale[0] = 1.0f;
    d.dscale[1] = 1.0f;
    d.dscale[2] = 1.0f;
    d.dscale[3] = 1.0f;
    return d;
}

/* -------------------------------------------------------------------------- */
/* 2. Module State (CPU staging in BSS + RING=3 Metal 3.2 resources)          */
/* -------------------------------------------------------------------------- */

static EdGizmoFrame s_frame;
static bool         s_has_frame = false;
static uint32_t     s_nan_verts = 0u;

/* G+1 debug slice CPU staging */
static EdGizmoPrim  s_dbg_lines[EG_DBG_LINE_CAP];
static uint32_t     s_dbg_line_cnt = 0u;
static EdGizmoVert  s_dbg_verts[EG_DBG_VERT_CAP];
static uint32_t     s_dbg_vert_cnt = 0u;
static EdGizmoPrim  s_grids[EG_GRID_CAP];
static uint32_t     s_grid_cnt = 0u;

/* G+3 interactive handle slice CPU staging (bg mesh -> lines -> fg mesh) */
static EdGizmoVert  s_hdl_bg[EG_HDL_BG_CAP];
static uint32_t     s_hdl_bg_cnt = 0u;
static EdGizmoPrim  s_hdl_lines[EG_HDL_LINE_CAP];
static uint32_t     s_hdl_line_cnt = 0u;
static EdGizmoVert  s_hdl_fg[EG_HDL_FG_CAP];
static uint32_t     s_hdl_fg_cnt = 0u;

/* Latched camera drag mode (0=none, 1=fly, 2=orbit, 3=pan, 4=dolly) */
static uint8_t      s_cam_drag_mode = 0u;

/* Lightweight 3D point-handle drag state */
static uint64_t     s_pt_active_id = 0u;
static float        s_pt_p0[4]     = {0, 0, 0, 1};
static float        s_pt_off[4]    = {0, 0, 0, 0};
static float        s_pt_nrm[4]    = {0, 0, 1, 0};

/* Metal 3.2 backend objects (ARC-managed) */
static id<MTLDevice>              s_dev = nil;
static id<MTLRenderPipelineState> s_pso_line = nil;
static id<MTLRenderPipelineState> s_pso_mesh = nil;
static id<MTLRenderPipelineState> s_pso_grid = nil;
static id<MTLDepthStencilState>   s_ds_always = nil;
static id<MTLTexture>             s_dummy_depth = nil;
static id<MTLBuffer>              s_buf_dbg_line[ED_RING_COUNT];
static id<MTLBuffer>              s_buf_dbg_vert[ED_RING_COUNT];
static id<MTLBuffer>              s_buf_grid[ED_RING_COUNT];
static id<MTLBuffer>              s_buf_hdl_line[ED_RING_COUNT];
static id<MTLBuffer>              s_buf_hdl_vert[ED_RING_COUNT];
static bool                       s_gpu_ready = false;

/* -------------------------------------------------------------------------- */
/* 3. Projection, Unprojection & Analytic Ray Intersection                    */
/* -------------------------------------------------------------------------- */

static float eg_world_per_pt(const EdGizmoFrame *f, const float pos_ws[4]) {
    if (!f) return 0.01f;
    float h_pt = eg_maxf(f->vp_pt[1], 1.0f);
    if (f->vp_pt[3] > 0.0f) {
        return f->vp_pt[3] / h_pt;
    }
    float p4[4] = { pos_ws[0], pos_ws[1], pos_ws[2], 1.0f };
    float clip[4];
    eg_m4_mul_v4(clip, f->view_proj, p4);
    float depth = clip[3];
    if (depth <= 1e-4f || !isfinite(depth)) {
        float rel[4];
        eg_vsub(rel, pos_ws, f->cam_pos);
        depth = eg_maxf(eg_vdot(rel, f->cam_fwd), ED_NEAR_Z);
    }
    /* ||row1(VP).xyz|| == 1/tan(fov_y/2) for persp, 2/ortho_h for ortho. */
    float r1x = f->view_proj[1], r1y = f->view_proj[5], r1z = f->view_proj[9];
    float sy = sqrtf(r1x*r1x + r1y*r1y + r1z*r1z);
    if (sy > 1e-5f && isfinite(sy)) {
        return (2.0f * depth) / (h_pt * sy);
    }
    float fov = (f->cam_fwd[3] > 0.05f && f->cam_fwd[3] < 3.0f) ? f->cam_fwd[3] : (60.0f * EG_DEG2RAD);
    return (2.0f * depth * tanf(0.5f * fov)) / h_pt;
}

static void eg_frame_cam_axes(const EdGizmoFrame *f, float fwd[4], float right[4], float up[4]) {
    if (eg_vnorm(fwd, f->cam_fwd) < 1e-6f) {
        eg_vset(fwd, 0.0f, 0.0f, -1.0f, 0.0f);
    }
    /* Prefer exact right/up from VP rows 0 & 1 when well-conditioned. */
    float r0[4] = { f->view_proj[0], f->view_proj[4], f->view_proj[8], 0.0f };
    float r1[4] = { f->view_proj[1], f->view_proj[5], f->view_proj[9], 0.0f };
    if (eg_vnorm(right, r0) > 1e-5f && eg_vnorm(up, r1) > 1e-5f) {
        return;
    }
    float wup[4];
    if (fabsf(fwd[1]) < 0.98f) eg_vset(wup, 0.0f, 1.0f, 0.0f, 0.0f);
    else                        eg_vset(wup, 0.0f, 0.0f, 1.0f, 0.0f);
    float tmp[4];
    eg_vcross(tmp, fwd, wup);
    eg_vnorm(right, tmp);
    eg_vcross(up, right, fwd);
    eg_vnorm(up, up);
}

static void eg_to_cam_dir(const EdGizmoFrame *f, const float pos_ws[4], float out[4]) {
    if (f->vp_pt[3] > 0.0f) {
        eg_vset(out, -f->cam_fwd[0], -f->cam_fwd[1], -f->cam_fwd[2], 0.0f);
        if (eg_vnorm(out, out) < 1e-6f) eg_vset(out, 0.0f, 0.0f, 1.0f, 0.0f);
        return;
    }
    float d[4];
    eg_vsub(d, f->cam_pos, pos_ws);
    if (eg_vnorm(out, d) < 1e-6f) {
        eg_vset(out, -f->cam_fwd[0], -f->cam_fwd[1], -f->cam_fwd[2], 0.0f);
        if (eg_vnorm(out, out) < 1e-6f) eg_vset(out, 0.0f, 0.0f, 1.0f, 0.0f);
    }
}

EdGizmoFrame ed_gizmo_frame_make(const float view_proj[16], const float inv_view_proj[16],
                                 const float cam_pos[4], const float cam_fwd[4],
                                 float w_pt, float h_pt, float dpr, float ortho_h,
                                 uint32_t draw_w, uint32_t draw_h,
                                 uint32_t render_w, uint32_t render_h) {
    EdGizmoFrame f;
    memset(&f, 0, sizeof(f));
    if (view_proj)     memcpy(f.view_proj, view_proj, sizeof(f.view_proj));
    if (inv_view_proj) memcpy(f.inv_view_proj, inv_view_proj, sizeof(f.inv_view_proj));

    if (cam_pos) {
        f.cam_pos[0] = cam_pos[0];
        f.cam_pos[1] = cam_pos[1];
        f.cam_pos[2] = cam_pos[2];
        /* Note: EdCam.pos.w is 1.0f; treat <=0 or exact 1.0f as default ED_NEAR_Z. */
        float nz = cam_pos[3];
        f.cam_pos[3] = (isfinite(nz) && nz > 1e-4f && nz != 1.0f && nz < 50.0f) ? nz : ED_NEAR_Z;
    } else {
        f.cam_pos[3] = ED_NEAR_Z;
    }

    if (cam_fwd) {
        float fn[4];
        if (eg_vnorm(fn, cam_fwd) < 1e-6f) eg_vset(fn, 0.0f, 0.0f, -1.0f, 0.0f);
        f.cam_fwd[0] = fn[0];
        f.cam_fwd[1] = fn[1];
        f.cam_fwd[2] = fn[2];
        float fov = cam_fwd[3];
        if (isfinite(fov) && fov > 0.05f && fov < 3.05f) {
            f.cam_fwd[3] = fov;
        } else if (view_proj && ortho_h <= 0.0f) {
            float sy = sqrtf(view_proj[1]*view_proj[1] + view_proj[5]*view_proj[5] + view_proj[9]*view_proj[9]);
            f.cam_fwd[3] = (sy > 1e-5f) ? (2.0f * atanf(1.0f / sy)) : (60.0f * EG_DEG2RAD);
        } else {
            f.cam_fwd[3] = 60.0f * EG_DEG2RAD;
        }
    } else {
        eg_vset(f.cam_fwd, 0.0f, 0.0f, -1.0f, 60.0f * EG_DEG2RAD);
    }

    float sdpr = (isfinite(dpr) && dpr > 0.0f) ? dpr : 1.0f;
    float sw   = (isfinite(w_pt) && w_pt > 0.0f) ? w_pt : 1.0f;
    float sh   = (isfinite(h_pt) && h_pt > 0.0f) ? h_pt : 1.0f;
    float soh  = (isfinite(ortho_h) && ortho_h > 0.0f) ? ortho_h : 0.0f;
    f.vp_pt[0] = sw;
    f.vp_pt[1] = sh;
    f.vp_pt[2] = sdpr;
    f.vp_pt[3] = soh;

    uint32_t dw = (draw_w > 0u) ? draw_w : (uint32_t)eg_maxf(roundf(sw * sdpr), 1.0f);
    uint32_t dh = (draw_h > 0u) ? draw_h : (uint32_t)eg_maxf(roundf(sh * sdpr), 1.0f);
    uint32_t rw = (render_w > 0u) ? render_w : dw;
    uint32_t rh = (render_h > 0u) ? render_h : dh;
    f.vp_px[0] = (float)dw;
    f.vp_px[1] = (float)dh;
    f.vp_px[2] = (float)rw;
    f.vp_px[3] = (float)rh;
    return f;
}

EdRay ed_gizmo_ray_from_pt(const EdGizmoFrame *f, float mx_pt, float my_pt) {
    EdRay r;
    eg_vset(r.o, 0.0f, 0.0f, 0.0f, 1.0f);
    eg_vset(r.d, 0.0f, 0.0f, -1.0f, 0.0f);
    if (!f || !isfinite(mx_pt) || !isfinite(my_pt)) return r;

    float w_pt = eg_maxf(f->vp_pt[0], 1.0f);
    float h_pt = eg_maxf(f->vp_pt[1], 1.0f);
    float u = mx_pt / w_pt;
    float v = my_pt / h_pt;
    float nx = 2.0f * u - 1.0f;
    float ny = 1.0f - 2.0f * v;

    /* Unproject (ndc, 0, 1) and (ndc, 1, 1) — NEVER pass 0.04! */
    float n0[4] = { nx, ny, 0.0f, 1.0f };
    float n1[4] = { nx, ny, 1.0f, 1.0f };
    float c0[4], c1[4];
    eg_m4_mul_v4(c0, f->inv_view_proj, n0);
    eg_m4_mul_v4(c1, f->inv_view_proj, n1);

    if (fabsf(c0[3]) < 1e-8f || !eg_fin4(c0)) return r;
    float iw0 = 1.0f / c0[3];
    float p0[4] = { c0[0]*iw0, c0[1]*iw0, c0[2]*iw0, 1.0f };

    float dir[4];
    if (fabsf(c1[3]) >= 1e-8f && eg_fin4(c1)) {
        float iw1 = 1.0f / c1[3];
        float p1[4] = { c1[0]*iw1, c1[1]*iw1, c1[2]*iw1, 1.0f };
        eg_vsub(dir, p1, p0);
    } else {
        /* Infinite far plane fallback: c1.xyz is the homogeneous direction. */
        eg_vset(dir, c1[0], c1[1], c1[2], 0.0f);
    }

    if (eg_vnorm(r.d, dir) < 1e-8f) {
        eg_vset(r.d, f->cam_fwd[0], f->cam_fwd[1], f->cam_fwd[2], 0.0f);
        if (eg_vnorm(r.d, r.d) < 1e-8f) eg_vset(r.d, 0.0f, 0.0f, -1.0f, 0.0f);
    }
    eg_vcpy(r.o, p0);
    r.o[3] = 1.0f;
    r.d[3] = 0.0f;
    return r;
}

bool ed_gizmo_project_pt(const EdGizmoFrame *f, const float pos_ws[4],
                         float *out_x_pt, float *out_y_pt, float *out_z_ndc) {
    if (!f || !eg_fin3(pos_ws)) return false;
    float p4[4] = { pos_ws[0], pos_ws[1], pos_ws[2], 1.0f };
    float c[4];
    eg_m4_mul_v4(c, f->view_proj, p4);
    if (!eg_fin4(c) || c[3] <= 1e-6f) return false;
    float iw = 1.0f / c[3];
    float nx = c[0] * iw;
    float ny = c[1] * iw;
    float nz = c[2] * iw;
    if (!isfinite(nx) || !isfinite(ny) || !isfinite(nz)) return false;
    if (out_x_pt)  *out_x_pt  = (nx * 0.5f + 0.5f) * f->vp_pt[0];
    if (out_y_pt)  *out_y_pt  = (0.5f - ny * 0.5f) * f->vp_pt[1];
    if (out_z_ndc) *out_z_ndc = nz;
    return (nz >= 0.0f && nz <= 1.0f);
}

bool ed_gizmo_unproject_depth(const EdGizmoFrame *f, float mx_pt, float my_pt,
                              float d_buf, float out_ws[4]) {
    if (!f || !out_ws || !isfinite(mx_pt) || !isfinite(my_pt) || !isfinite(d_buf)) {
        return false;
    }
    float z_ndc = ed_depth_to_ndc(d_buf);
    if (z_ndc < 0.0f) return false;

    float w_pt = eg_maxf(f->vp_pt[0], 1.0f);
    float h_pt = eg_maxf(f->vp_pt[1], 1.0f);
    float u = mx_pt / w_pt;
    float v = my_pt / h_pt;
    float ndc[4] = { 2.0f * u - 1.0f, 1.0f - 2.0f * v, z_ndc, 1.0f };
    float p[4];
    eg_m4_mul_v4(p, f->inv_view_proj, ndc);
    if (!eg_fin4(p) || fabsf(p[3]) < 1e-8f) return false;
    float iw = 1.0f / p[3];
    float wx = p[0] * iw, wy = p[1] * iw, wz = p[2] * iw;
    if (!isfinite(wx) || !isfinite(wy) || !isfinite(wz)) return false;
    eg_vset(out_ws, wx, wy, wz, 1.0f);
    return true;
}

bool ed_gizmo_ray_plane(const EdRay *r, const float p0[4], const float n[4], float *out_t) {
    if (!r || !eg_fin3(r->o) || !eg_fin3(r->d) || !eg_fin3(p0) || !eg_fin3(n)) return false;
    float denom = eg_vdot(r->d, n);
    if (fabsf(denom) < 1e-6f) return false;
    float diff[4];
    eg_vsub(diff, p0, r->o);
    float t = eg_vdot(diff, n) / denom;
    if (!isfinite(t) || t < 0.0f) return false;
    if (out_t) *out_t = t;
    return true;
}

bool ed_gizmo_ray_sphere(const EdRay *r, const float c[4], float radius, float *out_t) {
    if (!r || !eg_fin3(r->o) || !eg_fin3(r->d) || !eg_fin3(c) || !isfinite(radius) || radius < 0.0f) {
        return false;
    }
    float oc[4];
    eg_vsub(oc, r->o, c);
    float a = eg_vdot(r->d, r->d);
    if (a < 1e-10f) return false;
    float b = eg_vdot(oc, r->d);
    float cc = eg_vdot(oc, oc) - radius * radius;
    float disc = b * b - a * cc;
    if (disc < 0.0f) return false;
    float sq = sqrtf(disc);
    float t0 = (-b - sq) / a;
    float t1 = (-b + sq) / a;
    float t = (t0 >= 0.0f) ? t0 : t1;
    if (t < 0.0f || !isfinite(t)) return false;
    if (out_t) *out_t = t;
    return true;
}

bool ed_gizmo_ray_aabb(const EdRay *r, const float bmin[4], const float bmax[4], float *out_t) {
    if (!r || !eg_fin3(r->o) || !eg_fin3(r->d) || !eg_fin3(bmin) || !eg_fin3(bmax)) return false;
    float tmin = -FLT_MAX;
    float tmax =  FLT_MAX;
    for (int i = 0; i < 3; ++i) {
        float mn = eg_minf(bmin[i], bmax[i]);
        float mx = eg_maxf(bmin[i], bmax[i]);
        float o = r->o[i];
        float d = r->d[i];
        if (fabsf(d) < 1e-8f) {
            if (o < mn || o > mx) return false;
        } else {
            float inv = 1.0f / d;
            float t1 = (mn - o) * inv;
            float t2 = (mx - o) * inv;
            if (t1 > t2) { float tmp = t1; t1 = t2; t2 = tmp; }
            if (t1 > tmin) tmin = t1;
            if (t2 < tmax) tmax = t2;
            if (tmin > tmax) return false;
        }
    }
    if (tmax < 0.0f) return false;
    float t = (tmin >= 0.0f) ? tmin : tmax;
    if (!isfinite(t)) return false;
    if (out_t) *out_t = t;
    return true;
}

bool ed_gizmo_ray_capsule(const EdRay *r, const float a[4], const float b[4],
                          float radius, float *out_t) {
    if (!r || !eg_fin3(r->o) || !eg_fin3(r->d) || !eg_fin3(a) || !eg_fin3(b) ||
        !isfinite(radius) || radius < 0.0f) {
        return false;
    }
    float ba[4], oa[4];
    eg_vsub(ba, b, a);
    eg_vsub(oa, r->o, a);
    float baba = eg_vdot(ba, ba);
    if (baba < 1e-10f) {
        return ed_gizmo_ray_sphere(r, a, radius, out_t);
    }
    float bard = eg_vdot(ba, r->d);
    float baoa = eg_vdot(ba, oa);
    float rdrd = eg_vdot(r->d, r->d);
    if (rdrd < 1e-10f) return false;
    float rdoa = eg_vdot(r->d, oa);
    float oaoa = eg_vdot(oa, oa);

    float best_t = FLT_MAX;
    bool hit = false;

    /* Infinite cylinder body clamped to [0, baba]. */
    float ca = baba * rdrd - bard * bard;
    float cb = baba * rdoa - baoa * bard;
    float cc = baba * oaoa - baoa * baoa - radius * radius * baba;
    if (ca > 1e-10f) {
        float h = cb * cb - ca * cc;
        if (h >= 0.0f) {
            float sq = sqrtf(h);
            float t0 = (-cb - sq) / ca;
            float t1 = (-cb + sq) / ca;
            float y0 = baoa + t0 * bard;
            if (t0 >= 0.0f && y0 >= 0.0f && y0 <= baba) {
                best_t = t0; hit = true;
            } else {
                float y1 = baoa + t1 * bard;
                if (t1 >= 0.0f && y1 >= 0.0f && y1 <= baba) {
                    best_t = t1; hit = true;
                }
            }
        }
    }

    /* Endcap spheres (also cleanly handles origin-inside and axial rays). */
    float ts = 0.0f;
    if (ed_gizmo_ray_sphere(r, a, radius, &ts) && ts < best_t) { best_t = ts; hit = true; }
    if (ed_gizmo_ray_sphere(r, b, radius, &ts) && ts < best_t) { best_t = ts; hit = true; }

    if (!hit || !isfinite(best_t)) return false;
    if (out_t) *out_t = best_t;
    return true;
}

bool ed_gizmo_ray_tri(const EdRay *r, const float v0[4], const float v1[4],
                      const float v2[4], float *out_t, float *out_u, float *out_v) {
    if (!r || !eg_fin3(r->o) || !eg_fin3(r->d) || !eg_fin3(v0) || !eg_fin3(v1) || !eg_fin3(v2)) {
        return false;
    }
    float e1[4], e2[4], pvec[4], tvec[4], qvec[4];
    eg_vsub(e1, v1, v0);
    eg_vsub(e2, v2, v0);
    eg_vcross(pvec, r->d, e2);
    float det = eg_vdot(e1, pvec);
    if (fabsf(det) < 1e-8f) return false;
    float inv_det = 1.0f / det;
    eg_vsub(tvec, r->o, v0);
    float u = eg_vdot(tvec, pvec) * inv_det;
    if (u < 0.0f || u > 1.0f) return false;
    eg_vcross(qvec, tvec, e1);
    float v = eg_vdot(r->d, qvec) * inv_det;
    if (v < 0.0f || (u + v) > 1.0f) return false;
    float t = eg_vdot(e2, qvec) * inv_det;
    if (!isfinite(t) || t < 0.0f) return false;
    if (out_t) *out_t = t;
    if (out_u) *out_u = u;
    if (out_v) *out_v = v;
    return true;
}

/* -------------------------------------------------------------------------- */
/* 4. Editor 3D Camera                                                        */
/* -------------------------------------------------------------------------- */

static void eg_cam_sync_pos_from_pivot(EdCam *c) {
    float fwd[4], right[4], up[4];
    eg_cam_basis(c->yaw, c->pitch, fwd, right, up);
    float dist = eg_clampf(c->pivot[3], 0.25f, 400.0f);
    c->pivot[3] = dist;
    eg_vmadd(c->pos, c->pivot, fwd, -dist);
    c->pos[3] = 1.0f;
}

static void eg_cam_sync_pivot_from_pos(EdCam *c) {
    float fwd[4], right[4], up[4];
    eg_cam_basis(c->yaw, c->pitch, fwd, right, up);
    float dist = (c->pivot[3] > 0.05f && isfinite(c->pivot[3])) ? eg_clampf(c->pivot[3], 0.25f, 400.0f) : 12.0f;
    eg_vmadd(c->pivot, c->pos, fwd, dist);
    c->pivot[3] = dist;
}

void ed_gizmo_cam_init(EdCam *c) {
    if (!c) return;
    memset(c, 0, sizeof(*c));
    eg_vset(c->pos, 0.0f, 8.0f, 18.0f, 1.0f);
    c->yaw        = 0.0f;
    c->pitch      = -0.35f;
    c->fov_deg    = 60.0f;
    c->fly_speed  = 14.0f;
    c->ortho_h    = 20.0f;
    c->focus_dist = 12.0f;
    c->pivot[3]   = 12.0f;
    c->is_ortho   = 0u;
    c->focusing   = 0u;
    eg_cam_sync_pivot_from_pos(c);
    eg_vset(c->focus_target, c->pivot[0], c->pivot[1], c->pivot[2], 1.0f);
}

void ed_gizmo_cam_set_pose(EdCam *c, const float pos[4], float yaw, float pitch) {
    if (!c) return;
    if (eg_fin3(pos)) {
        eg_vset(c->pos, pos[0], pos[1], pos[2], 1.0f);
    }
    if (isfinite(yaw))   c->yaw   = eg_wrap_pi(yaw);
    if (isfinite(pitch)) c->pitch = eg_clampf(pitch, -EG_PITCH_MAX, EG_PITCH_MAX);
    if (c->fov_deg < 10.0f || c->fov_deg > 140.0f || !isfinite(c->fov_deg)) c->fov_deg = 60.0f;
    if (c->fly_speed <= 0.0f || !isfinite(c->fly_speed)) c->fly_speed = 14.0f;
    if (c->ortho_h <= 0.0f || !isfinite(c->ortho_h)) c->ortho_h = 20.0f;
    c->focusing = 0u;
    eg_cam_sync_pivot_from_pos(c);
}

void ed_gizmo_cam_focus_aabb(EdCam *c, const float bmin[4], const float bmax[4]) {
    if (!c || !eg_fin3(bmin) || !eg_fin3(bmax)) return;
    float cx = 0.5f * (bmin[0] + bmax[0]);
    float cy = 0.5f * (bmin[1] + bmax[1]);
    float cz = 0.5f * (bmin[2] + bmax[2]);
    float ex = 0.5f * fabsf(bmax[0] - bmin[0]);
    float ey = 0.5f * fabsf(bmax[1] - bmin[1]);
    float ez = 0.5f * fabsf(bmax[2] - bmin[2]);
    float radius = eg_maxf(sqrtf(ex*ex + ey*ey + ez*ez), 0.35f);
    float fov_rad = eg_clampf(c->fov_deg > 0.0f ? c->fov_deg : 60.0f, 15.0f, 120.0f) * EG_DEG2RAD;
    float sh = eg_maxf(sinf(0.5f * fov_rad), 0.1f);
    float dist = eg_clampf((radius / sh) * 1.15f, 0.75f, 350.0f);
    eg_vset(c->focus_target, cx, cy, cz, 1.0f);
    c->focus_dist = dist;
    c->focusing   = 1u;
}

static void eg_cam_set_ortho_view(EdCam *c, float yaw, float pitch, float fov_rad) {
    if (!c->is_ortho) {
        float dist = eg_clampf(c->pivot[3], 0.25f, 400.0f);
        c->ortho_h = eg_clampf(2.0f * dist * tanf(0.5f * fov_rad), 0.2f, 600.0f);
        c->is_ortho = 1u;
    }
    c->yaw      = eg_wrap_pi(yaw);
    c->pitch    = eg_clampf(pitch, -EG_PITCH_MAX, EG_PITCH_MAX);
    c->focusing = 0u;
    eg_cam_sync_pos_from_pivot(c);
}

void ed_gizmo_cam_update(EdCam *c, const EdInput *in, EdRect vp_pt, float dt,
                         bool allow_nav, bool *out_locking_rmb) {
    if (out_locking_rmb) *out_locking_rmb = false;
    if (!c) return;

    float sdt = (isfinite(dt) && dt > 0.0f) ? eg_minf(dt, 0.1f) : 0.0f;
    float fov_rad = eg_clampf(c->fov_deg > 0.0f ? c->fov_deg : 60.0f, 15.0f, 120.0f) * EG_DEG2RAD;
    if (c->fly_speed <= 0.0f || !isfinite(c->fly_speed)) c->fly_speed = 14.0f;
    if (c->ortho_h <= 0.0f || !isfinite(c->ortho_h)) c->ortho_h = 20.0f;
    if (c->pivot[3] <= 0.05f || !isfinite(c->pivot[3])) c->pivot[3] = 12.0f;

    if (!in || !allow_nav || in->focus_lost) {
        s_cam_drag_mode = 0u;
    } else {
        bool in_vp = (vp_pt.w <= 0.0f || vp_pt.h <= 0.0f)
            ? true
            : ed_ui_rect_contains(vp_pt, in->mx, in->my);
        float vh = eg_maxf(vp_pt.h > 0.0f ? vp_pt.h : 720.0f, 100.0f);

        bool lmb   = (in->buttons & ED_MB_LEFT)   != 0u;
        bool rmb   = (in->buttons & ED_MB_RIGHT)  != 0u;
        bool mmb   = (in->buttons & ED_MB_MIDDLE) != 0u;
        bool opt   = (in->mods & ED_MOD_OPT)      != 0u;
        bool shift = (in->mods & ED_MOD_SHIFT)    != 0u;
        bool ctrl  = (in->mods & ED_MOD_CTRL)     != 0u;
        bool cmd   = (in->mods & ED_MOD_CMD)      != 0u;

        /* Release latched drag when its button goes up. */
        if (s_cam_drag_mode == 1u && !rmb) s_cam_drag_mode = 0u;
        if (s_cam_drag_mode == 2u && !lmb && !mmb) s_cam_drag_mode = 0u;
        if (s_cam_drag_mode == 3u && !mmb && !lmb) s_cam_drag_mode = 0u;
        if (s_cam_drag_mode == 4u && !rmb) s_cam_drag_mode = 0u;

        /* Latch a new drag when starting inside the viewport. */
        if (s_cam_drag_mode == 0u && in_vp && !cmd) {
            if (rmb && opt) {
                s_cam_drag_mode = 4u; /* Opt+RMB dolly */
            } else if (rmb) {
                s_cam_drag_mode = 1u; /* RMB flycam */
            } else if ((opt && shift && (lmb || mmb)) || (mmb && !opt)) {
                s_cam_drag_mode = 3u; /* MMB / Opt+Shift pan */
            } else if (opt && (lmb || mmb)) {
                s_cam_drag_mode = 2u; /* Opt+LMB / Opt+MMB orbit */
            }
        }

        if (s_cam_drag_mode == 1u) {
            /* RMB + WASD/QE flycam + scroll speed */
            if (out_locking_rmb) *out_locking_rmb = true;
            c->focusing = 0u;
            if (c->is_ortho) c->is_ortho = 0u;

            const float look_sens = 0.0032f;
            c->yaw   = eg_wrap_pi(c->yaw + in->dx * look_sens);
            c->pitch = eg_clampf(c->pitch - in->dy * look_sens, -EG_PITCH_MAX, EG_PITCH_MAX);

            if (fabsf(in->scroll_y) > 1e-4f) {
                float sy = in->precise_scroll ? (in->scroll_y * 0.05f) : in->scroll_y;
                c->fly_speed = eg_clampf(c->fly_speed * powf(1.12f, eg_clampf(sy, -12.0f, 12.0f)), 0.5f, 240.0f);
            }

            float fwd[4], right[4], up[4];
            eg_cam_basis(c->yaw, c->pitch, fwd, right, up);
            float mv[4] = {0, 0, 0, 0};
            if (in->held_nav & (ED_NAV_W | ED_NAV_UP))    eg_vadd(mv, mv, fwd);
            if (in->held_nav & (ED_NAV_S | ED_NAV_DOWN))  eg_vsub(mv, mv, fwd);
            if (in->held_nav & (ED_NAV_D | ED_NAV_RIGHT)) eg_vadd(mv, mv, right);
            if (in->held_nav & (ED_NAV_A | ED_NAV_LEFT))  eg_vsub(mv, mv, right);
            if (in->held_nav & ED_NAV_E) mv[1] += 1.0f;
            if (in->held_nav & ED_NAV_Q) mv[1] -= 1.0f;
            float ml = eg_vlen(mv);
            if (ml > 1e-5f && sdt > 0.0f) {
                if (ml > 1.0f) eg_vscale(mv, mv, 1.0f / ml);
                float mult = shift ? 3.0f : (ctrl ? 0.25f : 1.0f);
                eg_vmadd(c->pos, c->pos, mv, c->fly_speed * mult * sdt);
                c->pos[3] = 1.0f;
            }
            eg_cam_sync_pivot_from_pos(c);
        } else if (s_cam_drag_mode == 2u) {
            /* Turntable orbit around pivot */
            c->focusing = 0u;
            const float orb_sens = 0.0055f;
            c->yaw   = eg_wrap_pi(c->yaw + in->dx * orb_sens);
            c->pitch = eg_clampf(c->pitch - in->dy * orb_sens, -EG_PITCH_MAX, EG_PITCH_MAX);
            eg_cam_sync_pos_from_pivot(c);
        } else if (s_cam_drag_mode == 3u) {
            /* 1:1 screen-space pan at pivot depth */
            c->focusing = 0u;
            float fwd[4], right[4], up[4];
            eg_cam_basis(c->yaw, c->pitch, fwd, right, up);
            float upp = c->is_ortho
                ? (c->ortho_h / vh)
                : (2.0f * c->pivot[3] * tanf(0.5f * fov_rad) / vh);
            float dx_w = -in->dx * upp;
            float dy_w =  in->dy * upp;
            for (int i = 0; i < 3; ++i) {
                float d = right[i] * dx_w + up[i] * dy_w;
                c->pivot[i] += d;
                c->pos[i]   += d;
            }
        } else if (s_cam_drag_mode == 4u) {
            /* Opt+RMB smooth dolly */
            c->focusing = 0u;
            float zf = expf(eg_clampf((in->dy - in->dx) * 0.006f, -1.5f, 1.5f));
            if (c->is_ortho) {
                c->ortho_h = eg_clampf(c->ortho_h * zf, 0.2f, 600.0f);
            } else {
                c->pivot[3] = eg_clampf(c->pivot[3] * zf, 0.25f, 400.0f);
                eg_cam_sync_pos_from_pivot(c);
            }
        } else if (in_vp) {
            /* Trackpad pinch & scroll wheel */
            float zoom = 1.0f;
            if (fabsf(in->magnify) > 1e-5f) {
                zoom *= expf(eg_clampf(-in->magnify * 1.5f, -1.5f, 1.5f));
            }
            if (fabsf(in->scroll_x) > 1e-4f || fabsf(in->scroll_y) > 1e-4f) {
                if (in->precise_scroll && shift) {
                    c->focusing = 0u;
                    float fwd[4], right[4], up[4];
                    eg_cam_basis(c->yaw, c->pitch, fwd, right, up);
                    float upp = c->is_ortho
                        ? (c->ortho_h / vh)
                        : (2.0f * c->pivot[3] * tanf(0.5f * fov_rad) / vh);
                    for (int i = 0; i < 3; ++i) {
                        float d = -right[i] * (in->scroll_x * upp) + up[i] * (in->scroll_y * upp);
                        c->pivot[i] += d;
                        c->pos[i]   += d;
                    }
                } else if (in->precise_scroll && opt) {
                    c->focusing = 0u;
                    c->yaw   = eg_wrap_pi(c->yaw - in->scroll_x * 0.0045f);
                    c->pitch = eg_clampf(c->pitch + in->scroll_y * 0.0045f, -EG_PITCH_MAX, EG_PITCH_MAX);
                    eg_cam_sync_pos_from_pivot(c);
                } else if (in->precise_scroll) {
                    zoom *= expf(eg_clampf(-in->scroll_y * 0.006f, -1.5f, 1.5f));
                } else {
                    zoom *= powf(0.86f, eg_clampf(in->scroll_y, -10.0f, 10.0f));
                }
            }
            if (fabsf(zoom - 1.0f) > 1e-5f) {
                c->focusing = 0u;
                if (c->is_ortho) {
                    c->ortho_h = eg_clampf(c->ortho_h * zoom, 0.2f, 600.0f);
                } else {
                    c->pivot[3] = eg_clampf(c->pivot[3] * zoom, 0.25f, 400.0f);
                    eg_cam_sync_pos_from_pivot(c);
                }
            }

            /* Front / Side / Top / Persp views (Numpad 1/3/7/5 or Ctrl+1/3/7/5). */
            if (in->buttons == 0u && !cmd && !opt) {
                if (ed_ui_key_pressed(in, EG_KEY_KP_1) || (ctrl && !shift && ed_ui_key_pressed(in, ED_KEY_1))) {
                    bool opp = ed_ui_key_pressed(in, EG_KEY_KP_1) && ctrl;
                    eg_cam_set_ortho_view(c, opp ? EG_PI : 0.0f, 0.0f, fov_rad);
                } else if (ed_ui_key_pressed(in, EG_KEY_KP_3) || (ctrl && !shift && ed_ui_key_pressed(in, ED_KEY_3))) {
                    bool opp = ed_ui_key_pressed(in, EG_KEY_KP_3) && ctrl;
                    eg_cam_set_ortho_view(c, opp ? (0.5f * EG_PI) : (-0.5f * EG_PI), 0.0f, fov_rad);
                } else if (ed_ui_key_pressed(in, EG_KEY_KP_7) || (ctrl && !shift && ed_ui_key_pressed(in, ED_KEY_7))) {
                    bool opp = ed_ui_key_pressed(in, EG_KEY_KP_7) && ctrl;
                    eg_cam_set_ortho_view(c, 0.0f, opp ? EG_PITCH_MAX : -EG_PITCH_MAX, fov_rad);
                } else if (ed_ui_key_pressed(in, EG_KEY_KP_5) || (ctrl && !shift && ed_ui_key_pressed(in, ED_KEY_5))) {
                    float th = eg_maxf(tanf(0.5f * fov_rad), 0.05f);
                    if (c->is_ortho) {
                        c->is_ortho = 0u;
                        c->pivot[3] = eg_clampf(c->ortho_h / (2.0f * th), 0.25f, 400.0f);
                        eg_cam_sync_pos_from_pivot(c);
                    } else {
                        c->is_ortho = 1u;
                        c->ortho_h  = eg_clampf(2.0f * c->pivot[3] * th, 0.2f, 600.0f);
                    }
                }
            }
        }
    }

    /* Smooth exponential focus-selected lerp (`F`). */
    if (c->focusing) {
        float a = (sdt > 0.0f) ? (1.0f - expf(-12.0f * sdt)) : 1.0f;
        float target_d = eg_clampf(c->focus_dist, 0.25f, 400.0f);
        float dx = c->focus_target[0] - c->pivot[0];
        float dy = c->focus_target[1] - c->pivot[1];
        float dz = c->focus_target[2] - c->pivot[2];
        float dd = target_d - c->pivot[3];
        if ((dx*dx + dy*dy + dz*dz) < 1e-6f && fabsf(dd) < 1e-3f) {
            c->pivot[0] = c->focus_target[0];
            c->pivot[1] = c->focus_target[1];
            c->pivot[2] = c->focus_target[2];
            c->pivot[3] = target_d;
            if (c->is_ortho) {
                c->ortho_h = eg_clampf(2.0f * target_d * tanf(0.5f * fov_rad), 0.2f, 600.0f);
            }
            c->focusing = 0u;
        } else {
            c->pivot[0] += dx * a;
            c->pivot[1] += dy * a;
            c->pivot[2] += dz * a;
            c->pivot[3] += dd * a;
            if (c->is_ortho) {
                float th = eg_clampf(2.0f * target_d * tanf(0.5f * fov_rad), 0.2f, 600.0f);
                c->ortho_h += (th - c->ortho_h) * a;
            }
        }
        eg_cam_sync_pos_from_pivot(c);
    }
}

void ed_gizmo_cam_build_matrices(const EdCam *c, float aspect,
                                 float out_v[16], float out_p[16],
                                 float out_vp[16], float out_ivp[16]) {
    if (!c) return;
    float asp = (isfinite(aspect) && aspect > 0.05f) ? aspect : (16.0f / 9.0f);
    float fwd[4], s[4], u[4];
    eg_cam_basis(c->yaw, eg_clampf(c->pitch, -EG_PITCH_MAX, EG_PITCH_MAX), fwd, s, u);

    float ex = c->pos[0], ey = c->pos[1], ez = c->pos[2];
    float tx = -(s[0]*ex + s[1]*ey + s[2]*ez);
    float ty = -(u[0]*ex + u[1]*ey + u[2]*ez);
    float tz =  (fwd[0]*ex + fwd[1]*ey + fwd[2]*ez);

    /* Column-major RH look-at + exact analytic inverse (matches sim.blood). */
    float v[16] = {
        s[0], u[0], -fwd[0], 0.0f,
        s[1], u[1], -fwd[1], 0.0f,
        s[2], u[2], -fwd[2], 0.0f,
        tx,   ty,    tz,     1.0f
    };
    float iv[16] = {
         s[0],    s[1],    s[2],   0.0f,
         u[0],    u[1],    u[2],   0.0f,
        -fwd[0], -fwd[1], -fwd[2], 0.0f,
         ex,      ey,      ez,     1.0f
    };

    float p[16];
    float ip[16];
    memset(p, 0, sizeof(p));
    memset(ip, 0, sizeof(ip));

    if (c->is_ortho) {
        float hh = 0.5f * eg_clampf(c->ortho_h > 0.0f ? c->ortho_h : 20.0f, 0.05f, 1000.0f);
        float hw = hh * asp;
        const float n = -0.5f * ED_FAR_Z;
        const float f = ED_FAR_Z;
        float nf = n - f;
        p[0]  = 1.0f / hw;
        p[5]  = 1.0f / hh;
        p[10] = 1.0f / nf;
        p[14] = n / nf;
        p[15] = 1.0f;

        ip[0]  = hw;
        ip[5]  = hh;
        ip[10] = nf;
        ip[14] = -n;
        ip[15] = 1.0f;
    } else {
        float fov_rad = eg_clampf(c->fov_deg > 0.0f ? c->fov_deg : 60.0f, 15.0f, 120.0f) * EG_DEG2RAD;
        float t  = tanf(0.5f * fov_rad);
        float sy = 1.0f / t;
        float sx = sy / asp;
        const float n = ED_NEAR_Z;
        const float f = ED_FAR_Z;
        float nf = n - f;

        p[0]  = sx;
        p[5]  = sy;
        p[10] = f / nf;
        p[11] = -1.0f;
        p[14] = (f * n) / nf;

        ip[0]  = 1.0f / sx;
        ip[5]  = 1.0f / sy;
        ip[11] = nf / (f * n);
        ip[14] = -1.0f;
        ip[15] = 1.0f / n;
    }

    if (out_v)   memcpy(out_v, v, sizeof(v));
    if (out_p)   memcpy(out_p, p, sizeof(p));
    if (out_vp)  eg_m4_mul(out_vp, p, v);
    if (out_ivp) eg_m4_mul(out_ivp, iv, ip);
}

/* -------------------------------------------------------------------------- */
/* 5. Internal Batch Push Helpers (NaN-guarded, zero heap alloc)              */
/* -------------------------------------------------------------------------- */

static void eg_push_line_ex(const float a[4], const float b[4],
                            uint32_t col_a, uint32_t col_b,
                            float width_pt, uint32_t flags) {
    if (!eg_fin3(a) || !eg_fin3(b) || !isfinite(width_pt)) {
        s_nan_verts += 2u;
        return;
    }
    if ((col_a >> 24u) == 0u && ((col_b ? col_b : col_a) >> 24u) == 0u) return;

    EdGizmoPrim p;
    p.a[0] = a[0]; p.a[1] = a[1]; p.a[2] = a[2]; p.a[3] = (width_pt > 0.0f) ? width_pt : 1.5f;
    p.b[0] = b[0]; p.b[1] = b[1]; p.b[2] = b[2]; p.b[3] = 0.0f;
    p.col   = col_a;
    p.flags = flags;
    p.kind  = ED_GP_LINE;
    p.pad0  = (col_b != col_a) ? col_b : 0u;

    if (flags & ED_GPF_HANDLE) {
        if (s_hdl_line_cnt < EG_HDL_LINE_CAP) s_hdl_lines[s_hdl_line_cnt++] = p;
    } else {
        if (s_dbg_line_cnt < EG_DBG_LINE_CAP) s_dbg_lines[s_dbg_line_cnt++] = p;
    }
}

/* bucket: 0 = dbg (G+1), 1 = handle bg (G+3), 2 = handle fg (G+3) */
static void eg_push_tri(int bucket,
                        const float p0[4], const float n0[4],
                        const float p1[4], const float n1[4],
                        const float p2[4], const float n2[4],
                        uint32_t col, uint32_t flags) {
    if (!eg_fin3(p0) || !eg_fin3(p1) || !eg_fin3(p2) ||
        !eg_fin4(n0) || !eg_fin4(n1) || !eg_fin4(n2)) {
        s_nan_verts += 3u;
        return;
    }
    if ((col >> 24u) == 0u) return;

    EdGizmoVert *dst = NULL;
    uint32_t *cnt = NULL;
    uint32_t cap = 0u;
    if (bucket == 0)      { dst = s_dbg_verts; cnt = &s_dbg_vert_cnt; cap = EG_DBG_VERT_CAP; }
    else if (bucket == 1) { dst = s_hdl_bg;    cnt = &s_hdl_bg_cnt;   cap = EG_HDL_BG_CAP; }
    else                  { dst = s_hdl_fg;    cnt = &s_hdl_fg_cnt;   cap = EG_HDL_FG_CAP; }

    if (*cnt + 3u > cap) return;
    const float *ps[3] = { p0, p1, p2 };
    const float *ns[3] = { n0, n1, n2 };
    for (int i = 0; i < 3; ++i) {
        EdGizmoVert *v = &dst[(*cnt)++];
        eg_vset(v->pos, ps[i][0], ps[i][1], ps[i][2], 1.0f);
        eg_vcpy(v->nrm, ns[i]);
        v->col   = col;
        v->flags = flags;
        v->pad0  = 0u;
        v->pad1  = 0u;
    }
}

/* Double-sided unlit quad (emits both CCW and CW so MTLCullModeBack passes exactly 1). */
static void eg_push_quad_2s(int bucket,
                            const float p0[4], const float p1[4],
                            const float p2[4], const float p3[4],
                            uint32_t col, uint32_t flags) {
    const float n[4] = { 0.0f, 0.0f, 0.0f, 0.0f };
    eg_push_tri(bucket, p0, n, p1, n, p2, n, col, flags);
    eg_push_tri(bucket, p0, n, p2, n, p3, n, col, flags);
    eg_push_tri(bucket, p0, n, p2, n, p1, n, col, flags);
    eg_push_tri(bucket, p0, n, p3, n, p2, n, col, flags);
}

/* Outward-CCW shaded cone (16 segments + flat base cap). */
static void eg_push_solid_cone(int bucket, const float base[4], const float tip[4],
                               float r, uint32_t col, uint32_t flags) {
    if (!eg_fin3(base) || !eg_fin3(tip) || !isfinite(r) || r <= 1e-6f) {
        if (!eg_fin3(base) || !eg_fin3(tip) || !isfinite(r)) s_nan_verts += 3u;
        return;
    }
    float axis[4], u[4], v[4], n[4];
    eg_vsub(axis, tip, base);
    float h = eg_vlen(axis);
    if (h <= 1e-6f) return;
    eg_onb(axis, u, v, n);

    float inv_sl = 1.0f / sqrtf(h * h + r * r);
    float nr = h * inv_sl;
    float na = r * inv_sl;
    float n_cap[4] = { -n[0], -n[1], -n[2], 1.0f };

    const int segs = 16;
    for (int i = 0; i < segs; ++i) {
        float a0 = (float)i * (EG_TAU / (float)segs);
        float a1 = (float)(i + 1) * (EG_TAU / (float)segs);
        float am = 0.5f * (a0 + a1);
        float c0 = cosf(a0), s0 = sinf(a0);
        float c1 = cosf(a1), s1 = sinf(a1);
        float cm = cosf(am), sm = sinf(am);

        float d0[4] = { u[0]*c0 + v[0]*s0, u[1]*c0 + v[1]*s0, u[2]*c0 + v[2]*s0, 0.0f };
        float d1[4] = { u[0]*c1 + v[0]*s1, u[1]*c1 + v[1]*s1, u[2]*c1 + v[2]*s1, 0.0f };
        float dm[4] = { u[0]*cm + v[0]*sm, u[1]*cm + v[1]*sm, u[2]*cm + v[2]*sm, 0.0f };

        float p0[4], p1[4];
        eg_vmadd(p0, base, d0, r);
        eg_vmadd(p1, base, d1, r);

        float n0[4] = { d0[0]*nr + n[0]*na, d0[1]*nr + n[1]*na, d0[2]*nr + n[2]*na, 1.0f };
        float n1[4] = { d1[0]*nr + n[0]*na, d1[1]*nr + n[1]*na, d1[2]*nr + n[2]*na, 1.0f };
        float nt[4] = { dm[0]*nr + n[0]*na, dm[1]*nr + n[1]*na, dm[2]*nr + n[2]*na, 1.0f };

        /* Side: (p0, p1, tip) -> cross(p1-p0, tip-p0) points outward since u x v = n. */
        eg_push_tri(bucket, p0, n0, p1, n1, tip, nt, col, flags);
        /* Base cap: (base, p1, p0) -> outward normal is -n. */
        eg_push_tri(bucket, base, n_cap, p1, n_cap, p0, n_cap, col, flags);
    }
}

/* Outward-CCW shaded oriented box (12 tris). */
static void eg_push_solid_box(int bucket, const float c[4],
                              const float ax[4], const float ay[4], const float az[4],
                              float hx, float hy, float hz,
                              uint32_t col, uint32_t flags) {
    if (!eg_fin3(c) || !isfinite(hx) || !isfinite(hy) || !isfinite(hz)) {
        s_nan_verts += 8u;
        return;
    }
    const float *axes[3] = { ax, ay, az };
    const float  he[3]   = { hx, hy, hz };
    /* 6 faces: for axis k and sign s, (u, v) chosen so cross(u, v) == s * axes[k]. */
    static const int k_u[3] = { 1, 2, 0 };
    static const int k_v[3] = { 2, 0, 1 };
    for (int k = 0; k < 3; ++k) {
        int iu = k_u[k], iv = k_v[k];
        for (int si = 0; si < 2; ++si) {
            float s = (si == 0) ? 1.0f : -1.0f;
            float n[4] = { axes[k][0]*s, axes[k][1]*s, axes[k][2]*s, 1.0f };
            float fc[4];
            eg_vmadd(fc, c, axes[k], s * he[k]);
            float du[4], dv[4];
            eg_vscale(du, axes[iu], he[iu]);
            eg_vscale(dv, axes[iv], he[iv] * s); /* flip v when s=-1 to preserve CCW */
            float p0[4] = { fc[0]-du[0]-dv[0], fc[1]-du[1]-dv[1], fc[2]-du[2]-dv[2], 1.0f };
            float p1[4] = { fc[0]+du[0]-dv[0], fc[1]+du[1]-dv[1], fc[2]+du[2]-dv[2], 1.0f };
            float p2[4] = { fc[0]+du[0]+dv[0], fc[1]+du[1]+dv[1], fc[2]+du[2]+dv[2], 1.0f };
            float p3[4] = { fc[0]-du[0]+dv[0], fc[1]-du[1]+dv[1], fc[2]-du[2]+dv[2], 1.0f };
            eg_push_tri(bucket, p0, n, p1, n, p2, n, col, flags);
            eg_push_tri(bucket, p0, n, p2, n, p3, n, col, flags);
        }
    }
}

/* Analytic AA camera-facing billboard sphere (2 tris, shade_mode = 2.0f). */
static void eg_push_sdf_sphere(int bucket, const float c[4], float r_ws, float r_px,
                               uint32_t col, uint32_t flags) {
    if (!eg_fin3(c) || !isfinite(r_ws) || !isfinite(r_px) || r_ws <= 1e-6f) {
        if (!eg_fin3(c) || !isfinite(r_ws)) s_nan_verts += 4u;
        return;
    }
    if (!s_has_frame) return;
    float fwd[4], right[4], up[4];
    eg_frame_cam_axes(&s_frame, fwd, right, up);
    const float ext = 1.18f;
    float re = r_ws * ext;
    float p0[4] = { c[0] - right[0]*re - up[0]*re, c[1] - right[1]*re - up[1]*re, c[2] - right[2]*re - up[2]*re, 1.0f };
    float p1[4] = { c[0] + right[0]*re - up[0]*re, c[1] + right[1]*re - up[1]*re, c[2] + right[2]*re - up[2]*re, 1.0f };
    float p2[4] = { c[0] + right[0]*re + up[0]*re, c[1] + right[1]*re + up[1]*re, c[2] + right[2]*re + up[2]*re, 1.0f };
    float p3[4] = { c[0] - right[0]*re + up[0]*re, c[1] - right[1]*re + up[1]*re, c[2] - right[2]*re + up[2]*re, 1.0f };
    float rp = eg_maxf(r_px, 2.0f);
    float n0[4] = { -ext, -ext, rp, 2.0f };
    float n1[4] = {  ext, -ext, rp, 2.0f };
    float n2[4] = {  ext,  ext, rp, 2.0f };
    float n3[4] = { -ext,  ext, rp, 2.0f };
    eg_push_tri(bucket, p0, n0, p1, n1, p2, n2, col, flags);
    eg_push_tri(bucket, p0, n0, p2, n2, p3, n3, col, flags);
}

/* Double-sided rotation angle-sweep wedge fan from start_dir by sweep_rad around normal. */
static void eg_push_wedge(int bucket, const float c[4], const float normal[4],
                          const float start_dir[4], float r, float sweep_rad,
                          uint32_t col, uint32_t flags) {
    if (!eg_fin3(c) || !isfinite(r) || !isfinite(sweep_rad) || r <= 1e-6f) return;
    float ang = eg_clampf(sweep_rad, -EG_TAU, EG_TAU);
    if (fabsf(ang) < 0.005f) return;
    float n[4], u[4], v[4];
    if (eg_vnorm(n, normal) < 1e-6f) return;
    if (start_dir && eg_vlen(start_dir) > 1e-5f) {
        float proj[4];
        eg_vmadd(proj, start_dir, n, -eg_vdot(start_dir, n));
        if (eg_vnorm(u, proj) < 1e-5f) eg_onb(n, u, v, n);
        else { eg_vcross(v, n, u); eg_vnorm(v, v); }
    } else {
        eg_onb(n, u, v, n);
    }
    int segs = (int)eg_clampf(ceilf(fabsf(ang) / (EG_PI / 24.0f)), 2.0f, 48.0f);
    const float zn[4] = { 0.0f, 0.0f, 0.0f, 0.0f };
    for (int i = 0; i < segs; ++i) {
        float a0 = ang * ((float)i / (float)segs);
        float a1 = ang * ((float)(i + 1) / (float)segs);
        float p0[4] = { c[0] + (u[0]*cosf(a0) + v[0]*sinf(a0))*r,
                        c[1] + (u[1]*cosf(a0) + v[1]*sinf(a0))*r,
                        c[2] + (u[2]*cosf(a0) + v[2]*sinf(a0))*r, 1.0f };
        float p1[4] = { c[0] + (u[0]*cosf(a1) + v[0]*sinf(a1))*r,
                        c[1] + (u[1]*cosf(a1) + v[1]*sinf(a1))*r,
                        c[2] + (u[2]*cosf(a1) + v[2]*sinf(a1))*r, 1.0f };
        eg_push_tri(bucket, c, zn, p0, zn, p1, zn, col, flags);
        eg_push_tri(bucket, c, zn, p1, zn, p0, zn, col, flags);
    }
}

static void eg_push_ring_ex(const float c[4], const float normal[4], float r,
                            int segs, uint32_t col, float width_pt, uint32_t flags) {
    if (!eg_fin3(c) || !eg_fin3(normal) || !isfinite(r) || r <= 1e-6f) {
        if (!eg_fin3(c) || !eg_fin3(normal) || !isfinite(r)) s_nan_verts += 2u;
        return;
    }
    float u[4], v[4], n[4];
    eg_onb(normal, u, v, n);
    bool front_only = ((flags & ED_GPF_FRONT_ONLY) != 0u) && s_has_frame;
    float to_cam[4] = { 0, 0, 1, 0 };
    if (front_only) eg_to_cam_dir(&s_frame, c, to_cam);

    float prev_p[4];
    uint32_t prev_col = col;
    for (int i = 0; i <= segs; ++i) {
        float a = (float)(i % segs) * (EG_TAU / (float)segs);
        float ca = cosf(a), sa = sinf(a);
        float d[4] = { u[0]*ca + v[0]*sa, u[1]*ca + v[1]*sa, u[2]*ca + v[2]*sa, 0.0f };
        float cur_p[4];
        eg_vmadd(cur_p, c, d, r);
        uint32_t cur_col = col;
        if (front_only) {
            float nd = eg_vdot(d, to_cam);
            float t = eg_clampf((nd + 0.12f) / 0.28f, 0.0f, 1.0f);
            float fade = 0.18f + 0.82f * (t * t * (3.0f - 2.0f * t));
            cur_col = eg_col_mul_alpha(col, fade);
        }
        if (i > 0) {
            eg_push_line_ex(prev_p, cur_p, prev_col, cur_col, width_pt, flags);
        }
        eg_vcpy(prev_p, cur_p);
        prev_col = cur_col;
    }
}

/* -------------------------------------------------------------------------- */
/* 6. Public 3D Debug Primitives (P8 slice G+1 [0.10, 0.12])                  */
/* -------------------------------------------------------------------------- */

void ed_gizmo_prim(const EdGizmoPrim *p) {
    if (!p) return;
    if (!eg_fin4(p->a) || !eg_fin4(p->b)) {
        s_nan_verts += 2u;
        return;
    }
    bool is_hdl = (p->flags & ED_GPF_HANDLE) != 0u;
    int  fg_b   = is_hdl ? 2 : 0;
    int  bg_b   = is_hdl ? 1 : 0;
    switch ((EdGizmoPrimKind)p->kind) {
        case ED_GP_LINE:
            eg_push_line_ex(p->a, p->b, p->col, p->pad0 ? p->pad0 : p->col,
                            p->a[3] > 0.0f ? p->a[3] : 1.5f, p->flags);
            break;
        case ED_GP_CONE:
            eg_push_solid_cone(fg_b, p->a, p->b, p->a[3], p->col, p->flags);
            break;
        case ED_GP_BOX: {
            float hx = (p->b[0] > 0.0f) ? p->b[0] : p->a[3];
            float hy = (p->b[1] > 0.0f) ? p->b[1] : p->a[3];
            float hz = (p->b[2] > 0.0f) ? p->b[2] : p->a[3];
            float cy = cosf(p->b[3]), sy = sinf(p->b[3]);
            float ax[4] = { cy, 0.0f, -sy, 0.0f };
            float ay[4] = { 0.0f, 1.0f, 0.0f, 0.0f };
            float az[4] = { sy, 0.0f,  cy, 0.0f };
            eg_push_solid_box(fg_b, p->a, ax, ay, az, hx, hy, hz, p->col, p->flags);
            break;
        }
        case ED_GP_RING:
            eg_push_ring_ex(p->a, p->b, p->a[3], is_hdl ? 64 : 48, p->col,
                            p->b[3] > 0.0f ? p->b[3] : 1.75f, p->flags);
            break;
        case ED_GP_QUAD: {
            float u[4], v[4], n[4];
            eg_onb(p->b, u, v, n);
            float cr = cosf(p->b[3]), sr = sinf(p->b[3]);
            float ru[4] = { u[0]*cr + v[0]*sr, u[1]*cr + v[1]*sr, u[2]*cr + v[2]*sr, 0.0f };
            float rv[4] = { -u[0]*sr + v[0]*cr, -u[1]*sr + v[1]*cr, -u[2]*sr + v[2]*cr, 0.0f };
            float hs = eg_maxf(p->a[3], 1e-4f);
            float p0[4] = { p->a[0]-ru[0]*hs-rv[0]*hs, p->a[1]-ru[1]*hs-rv[1]*hs, p->a[2]-ru[2]*hs-rv[2]*hs, 1.0f };
            float p1[4] = { p->a[0]+ru[0]*hs-rv[0]*hs, p->a[1]+ru[1]*hs-rv[1]*hs, p->a[2]+ru[2]*hs-rv[2]*hs, 1.0f };
            float p2[4] = { p->a[0]+ru[0]*hs+rv[0]*hs, p->a[1]+ru[1]*hs+rv[1]*hs, p->a[2]+ru[2]*hs+rv[2]*hs, 1.0f };
            float p3[4] = { p->a[0]-ru[0]*hs+rv[0]*hs, p->a[1]-ru[1]*hs+rv[1]*hs, p->a[2]-ru[2]*hs+rv[2]*hs, 1.0f };
            eg_push_quad_2s(bg_b, p0, p1, p2, p3, p->col, p->flags);
            break;
        }
        case ED_GP_WEDGE:
            eg_push_wedge(bg_b, p->a, p->b, NULL, p->a[3], p->b[3], p->col, p->flags);
            break;
        case ED_GP_SPHERE: {
            float wpp = s_has_frame ? eg_world_per_pt(&s_frame, p->a) : 0.01f;
            float dpr = s_has_frame ? eg_maxf(s_frame.vp_pt[2], 1.0f) : 1.0f;
            float r_ws = (p->b[3] > 0.0f) ? (p->b[3] * wpp) : p->a[3];
            float r_px = (p->b[3] > 0.0f) ? (p->b[3] * dpr) : ((r_ws / eg_maxf(wpp, 1e-6f)) * dpr);
            eg_push_sdf_sphere(fg_b, p->a, r_ws, r_px, p->col, p->flags);
            break;
        }
        default:
            break;
    }
}

void ed_gizmo_line(const float a[4], const float b[4], uint32_t col, float width_pt, bool depth_cue) {
    uint32_t fl = depth_cue ? ED_GPF_DEPTH_CUE : ED_GPF_NONE;
    eg_push_line_ex(a, b, col, col, width_pt, fl);
}

void ed_gizmo_axes(const float pos[4], const float quat[4], float len_m, bool depth_cue) {
    if (!eg_fin3(pos) || !isfinite(len_m) || len_m <= 1e-6f) return;
    float ax[4], ay[4], az[4];
    eg_qbasis(quat, ax, ay, az);
    float ex[4], ey[4], ez[4];
    eg_vmadd(ex, pos, ax, len_m);
    eg_vmadd(ey, pos, ay, len_m);
    eg_vmadd(ez, pos, az, len_m);
    uint32_t fl = depth_cue ? ED_GPF_DEPTH_CUE : ED_GPF_NONE;
    eg_push_line_ex(pos, ex, ED_COL_AXIS_X, ED_COL_AXIS_X, 2.0f, fl);
    eg_push_line_ex(pos, ey, ED_COL_AXIS_Y, ED_COL_AXIS_Y, 2.0f, fl);
    eg_push_line_ex(pos, ez, ED_COL_AXIS_Z, ED_COL_AXIS_Z, 2.0f, fl);
}

static void eg_push_box_edges(const float c[8][4], uint32_t col, float width_pt, uint32_t fl) {
    static const uint8_t e[12][2] = {
        {0,1},{1,2},{2,3},{3,0},
        {4,5},{5,6},{6,7},{7,4},
        {0,4},{1,5},{2,6},{3,7}
    };
    for (int i = 0; i < 12; ++i) {
        eg_push_line_ex(c[e[i][0]], c[e[i][1]], col, col, width_pt, fl);
    }
}

void ed_gizmo_aabb(const float bmin[4], const float bmax[4], uint32_t col, bool depth_cue) {
    if (!eg_fin3(bmin) || !eg_fin3(bmax)) { s_nan_verts += 8u; return; }
    float c[8][4] = {
        { bmin[0], bmin[1], bmin[2], 1 }, { bmax[0], bmin[1], bmin[2], 1 },
        { bmax[0], bmin[1], bmax[2], 1 }, { bmin[0], bmin[1], bmax[2], 1 },
        { bmin[0], bmax[1], bmin[2], 1 }, { bmax[0], bmax[1], bmin[2], 1 },
        { bmax[0], bmax[1], bmax[2], 1 }, { bmin[0], bmax[1], bmax[2], 1 }
    };
    eg_push_box_edges(c, col, 1.5f, depth_cue ? ED_GPF_DEPTH_CUE : ED_GPF_NONE);
}

void ed_gizmo_obb(const float center[4], const float half_ext[4], const float quat[4],
                  uint32_t col, bool depth_cue) {
    if (!eg_fin3(center) || !eg_fin3(half_ext)) { s_nan_verts += 8u; return; }
    float ax[4], ay[4], az[4];
    eg_qbasis(quat, ax, ay, az);
    static const float sx[8] = { -1, 1, 1, -1, -1, 1, 1, -1 };
    static const float sy[8] = { -1,-1,-1, -1,  1, 1, 1,  1 };
    static const float sz[8] = { -1,-1, 1,  1, -1,-1, 1,  1 };
    float c[8][4];
    for (int i = 0; i < 8; ++i) {
        float hx = sx[i] * half_ext[0];
        float hy = sy[i] * half_ext[1];
        float hz = sz[i] * half_ext[2];
        eg_vset(c[i],
                center[0] + ax[0]*hx + ay[0]*hy + az[0]*hz,
                center[1] + ax[1]*hx + ay[1]*hy + az[1]*hz,
                center[2] + ax[2]*hx + ay[2]*hy + az[2]*hz, 1.0f);
    }
    eg_push_box_edges(c, col, 1.5f, depth_cue ? ED_GPF_DEPTH_CUE : ED_GPF_NONE);
}

void ed_gizmo_capsule(const float base[4], float r, float h, uint32_t col, bool depth_cue) {
    if (!eg_fin3(base) || !isfinite(r) || !isfinite(h) || r <= 1e-6f) {
        if (!eg_fin3(base) || !isfinite(r) || !isfinite(h)) s_nan_verts += 4u;
        return;
    }
    uint32_t fl = depth_cue ? ED_GPF_DEPTH_CUE : ED_GPF_NONE;
    float cyl_h = eg_maxf(h - 2.0f * r, 0.0f);
    float cb[4] = { base[0], base[1] + r,         base[2], 1.0f };
    float ct[4] = { base[0], base[1] + r + cyl_h, base[2], 1.0f };
    float ny[4] = { 0.0f, 1.0f, 0.0f, 0.0f };
    eg_push_ring_ex(cb, ny, r, 24, col, 1.4f, fl);
    if (cyl_h > 1e-4f) {
        eg_push_ring_ex(ct, ny, r, 24, col, 1.4f, fl);
        static const float dx[4] = { 1, -1, 0, 0 };
        static const float dz[4] = { 0, 0, 1, -1 };
        for (int i = 0; i < 4; ++i) {
            float p0[4] = { cb[0] + dx[i]*r, cb[1], cb[2] + dz[i]*r, 1.0f };
            float p1[4] = { ct[0] + dx[i]*r, ct[1], ct[2] + dz[i]*r, 1.0f };
            eg_push_line_ex(p0, p1, col, col, 1.4f, fl);
        }
    }
    /* Two orthogonal meridian hemisphere arcs (top & bottom). */
    const int segs = 12;
    for (int plane = 0; plane < 2; ++plane) {
        float px = (plane == 0) ? 1.0f : 0.0f;
        float pz = (plane == 1) ? 1.0f : 0.0f;
        for (int i = 0; i < segs; ++i) {
            float a0 = (float)i * (EG_PI / (float)segs);
            float a1 = (float)(i + 1) * (EG_PI / (float)segs);
            float c0 = cosf(a0), s0 = sinf(a0);
            float c1 = cosf(a1), s1 = sinf(a1);
            float t0[4] = { ct[0] + px*c0*r, ct[1] + s0*r, ct[2] + pz*c0*r, 1.0f };
            float t1[4] = { ct[0] + px*c1*r, ct[1] + s1*r, ct[2] + pz*c1*r, 1.0f };
            eg_push_line_ex(t0, t1, col, col, 1.4f, fl);
            float b0[4] = { cb[0] + px*c0*r, cb[1] - s0*r, cb[2] + pz*c0*r, 1.0f };
            float b1[4] = { cb[0] + px*c1*r, cb[1] - s1*r, cb[2] + pz*c1*r, 1.0f };
            eg_push_line_ex(b0, b1, col, col, 1.4f, fl);
        }
    }
}

void ed_gizmo_sphere(const float c[4], float r, uint32_t col, bool depth_cue) {
    if (!eg_fin3(c) || !isfinite(r) || r <= 1e-6f) {
        if (!eg_fin3(c) || !isfinite(r)) s_nan_verts += 4u;
        return;
    }
    uint32_t fl = depth_cue ? ED_GPF_DEPTH_CUE : ED_GPF_NONE;
    const float nx[4] = { 1, 0, 0, 0 };
    const float ny[4] = { 0, 1, 0, 0 };
    const float nz[4] = { 0, 0, 1, 0 };
    eg_push_ring_ex(c, nx, r, 32, col, 1.4f, fl);
    eg_push_ring_ex(c, ny, r, 32, col, 1.4f, fl);
    eg_push_ring_ex(c, nz, r, 32, col, 1.4f, fl);
    if (s_has_frame) {
        float tc[4];
        eg_to_cam_dir(&s_frame, c, tc);
        eg_push_ring_ex(c, tc, r, 32, eg_col_mul_alpha(col, 0.55f), 1.15f, fl);
    }
}

void ed_gizmo_ring(const float c[4], const float normal[4], float r, uint32_t col,
                   float width_pt, bool depth_cue) {
    uint32_t fl = depth_cue ? ED_GPF_DEPTH_CUE : ED_GPF_NONE;
    eg_push_ring_ex(c, normal, r, 48, col, width_pt > 0.0f ? width_pt : 1.5f, fl);
}

void ed_gizmo_cone(const float base[4], const float tip[4], float r, uint32_t col, bool depth_cue) {
    if (!eg_fin3(base) || !eg_fin3(tip) || !isfinite(r) || r <= 1e-6f) {
        if (!eg_fin3(base) || !eg_fin3(tip) || !isfinite(r)) s_nan_verts += 4u;
        return;
    }
    float axis[4], u[4], v[4], n[4];
    eg_vsub(axis, tip, base);
    if (eg_vlen(axis) <= 1e-6f) return;
    eg_onb(axis, u, v, n);
    uint32_t fl = depth_cue ? ED_GPF_DEPTH_CUE : ED_GPF_NONE;
    eg_push_ring_ex(base, n, r, 24, col, 1.4f, fl);
    for (int i = 0; i < 8; ++i) {
        float a = (float)i * (EG_TAU / 8.0f);
        float p[4] = { base[0] + (u[0]*cosf(a) + v[0]*sinf(a))*r,
                       base[1] + (u[1]*cosf(a) + v[1]*sinf(a))*r,
                       base[2] + (u[2]*cosf(a) + v[2]*sinf(a))*r, 1.0f };
        eg_push_line_ex(p, tip, col, col, 1.25f, fl);
    }
}

void ed_gizmo_grid(const float center[4], float half_extent_m, float step_m, uint32_t col) {
    if (!eg_fin3(center) || !isfinite(half_extent_m) || !isfinite(step_m)) {
        s_nan_verts += 4u;
        return;
    }
    if (s_grid_cnt >= EG_GRID_CAP) return;
    float stp = eg_maxf(step_m, 0.01f);
    float ext = eg_maxf(half_extent_m, stp);
    EdGizmoPrim g;
    memset(&g, 0, sizeof(g));
    eg_vset(g.a, center[0], center[1], center[2], ext);
    eg_vset(g.b, stp, 0.0f, 0.0f, 0.0f);
    g.col   = col;
    g.flags = ED_GPF_DEPTH_CUE;
    g.kind  = ED_GP_QUAD;
    s_grids[s_grid_cnt++] = g;
}

/* -------------------------------------------------------------------------- */
/* 7. Transform Gizmo State, Hit-Testing, Drag & Rendering                    */
/* -------------------------------------------------------------------------- */

void ed_gizmo_state_init(EdGizmoState *g) {
    if (!g) return;
    memset(g, 0, sizeof(*g));
    g->tool       = ED_TOOL_MOVE;
    g->space      = ED_SPACE_WORLD;
    g->pivot      = ED_PIVOT_ACTIVE;
    g->hot        = ED_GH_NONE;
    g->active     = ED_GH_NONE;
    g->axis_lock  = ED_LOCK_NONE;
    g->snap_move  = 1.0f;
    g->snap_deg   = 15.0f;
    g->snap_scale = 0.1f;
    g->screen_pt  = ED_GIZMO_SCREEN_PT;
    eg_vset(g->p0, 0, 0, 0, 1);
    eg_vset(g->q0, 0, 0, 0, 1);
    eg_vset(g->s0, 1, 1, 1, 1);
}

void ed_gizmo_begin(const EdGizmoFrame *f) {
    if (f) {
        s_frame = *f;
        s_has_frame = true;
    } else {
        s_has_frame = false;
    }
    s_nan_verts    = 0u;
    s_dbg_line_cnt = 0u;
    s_dbg_vert_cnt = 0u;
    s_grid_cnt     = 0u;
    s_hdl_bg_cnt   = 0u;
    s_hdl_line_cnt = 0u;
    s_hdl_fg_cnt   = 0u;
}

void ed_gizmo_end(uint32_t *out_nan_verts) {
    if (out_nan_verts) *out_nan_verts = s_nan_verts;
}

bool ed_gizmo_is_hot(const EdGizmoState *g) {
    return g && (g->hot != ED_GH_NONE);
}

bool ed_gizmo_is_active(const EdGizmoState *g) {
    return (g && g->active != ED_GH_NONE) || (s_pt_active_id != 0u);
}

void ed_gizmo_cancel(EdGizmoState *g) {
    if (g) {
        g->active        = ED_GH_NONE;
        g->hot           = ED_GH_NONE;
        g->axis_lock     = ED_LOCK_NONE;
        g->lock_is_local = false;
        g->accum_ang     = 0.0f;
        g->pad2          = 0.0f;
        eg_vset(g->s0, 1, 1, 1, 1);
    }
    s_pt_active_id = 0u;
}

static uint32_t eg_handle_col(uint32_t base, EdGizmoHandle h, EdGizmoHandle hot, EdGizmoHandle active) {
    if (active != ED_GH_NONE) {
        return (active == h) ? EG_COL_ACTIVE : eg_col_mul_alpha(base, 0.30f);
    }
    return (hot == h) ? EG_COL_HOT : base;
}

static void eg_gizmo_basis(const EdGizmoState *g, const float quat[4], float axes[3][4]) {
    bool use_local = (g->tool == ED_TOOL_SCALE) ||
                     (g->axis_lock != ED_LOCK_NONE ? g->lock_is_local : (g->space == ED_SPACE_LOCAL));
    if (use_local && quat) {
        eg_qbasis(quat, axes[0], axes[1], axes[2]);
    } else {
        eg_vset(axes[0], 1, 0, 0, 0);
        eg_vset(axes[1], 0, 1, 0, 0);
        eg_vset(axes[2], 0, 0, 1, 0);
    }
}

static void eg_sort_axes_b2f(const float axes[3][4], const float cam_fwd[4], int order[3]) {
    order[0] = 0; order[1] = 1; order[2] = 2;
    float d[3] = {
        eg_vdot(axes[0], cam_fwd),
        eg_vdot(axes[1], cam_fwd),
        eg_vdot(axes[2], cam_fwd)
    };
    /* Largest dot = farthest along cam_fwd = drawn first. */
    for (int i = 0; i < 2; ++i) {
        for (int j = i + 1; j < 3; ++j) {
            if (d[order[j]] > d[order[i]]) {
                int t = order[i]; order[i] = order[j]; order[j] = t;
            }
        }
    }
}

static void eg_axis_drag_plane(const float axis[4], const float to_cam[4], float out_n[4]) {
    /* Plane containing `axis` whose normal is as close to `to_cam` as possible. */
    float proj[4];
    eg_vmadd(proj, to_cam, axis, -eg_vdot(to_cam, axis));
    if (eg_vnorm(out_n, proj) < 1e-4f) {
        float u[4], v[4], n[4];
        eg_onb(axis, u, v, n);
        eg_vcpy(out_n, u);
    }
}

static void eg_project_dir_scr(const EdGizmoFrame *f, const float origin[4],
                               const float dir_ws[4], float step_ws, float out_t[2]) {
    float x0 = 0, y0 = 0, x1 = 0, y1 = 0;
    float p1[4];
    eg_vmadd(p1, origin, dir_ws, step_ws);
    bool ok0 = ed_gizmo_project_pt(f, origin, &x0, &y0, NULL);
    bool ok1 = ed_gizmo_project_pt(f, p1, &x1, &y1, NULL);
    if (ok0 && ok1) {
        float dx = x1 - x0, dy = y1 - y0;
        float l = sqrtf(dx*dx + dy*dy);
        if (l > 1e-4f) { out_t[0] = dx / l; out_t[1] = dy / l; return; }
    }
    out_t[0] = 1.0f; out_t[1] = 0.0f;
}

static EdGizmoHandle eg_hit_test(const EdGizmoFrame *f, const EdGizmoState *g,
                                 const float pos[4], const float axes[3][4],
                                 float S, float scr_pt, float mx, float my,
                                 float out_ring_r0[4]) {
    const float pad = ED_GIZMO_HIT_PAD_PT;
    float cx = 0, cy = 0;
    if (!ed_gizmo_project_pt(f, pos, &cx, &cy, NULL)) return ED_GH_NONE;

    float to_cam[4];
    eg_to_cam_dir(f, pos, to_cam);
    EdRay ray = ed_gizmo_ray_from_pt(f, mx, my);

    if (g->tool == ED_TOOL_MOVE) {
        /* 1. Center screen-space sphere */
        float dc2 = (mx - cx)*(mx - cx) + (my - cy)*(my - cy);
        if (dc2 <= 9.5f * 9.5f) return ED_GH_VIEW;

        /* 2. Plane squares (XY, YZ, XZ), flipped toward camera hemisphere */
        static const int pi[3][3] = { {0, 1, 2}, {1, 2, 0}, {0, 2, 1} };
        static const EdGizmoHandle ph[3] = { ED_GH_XY, ED_GH_YZ, ED_GH_XZ };
        float best_pt = FLT_MAX;
        EdGizmoHandle best_ph = ED_GH_NONE;
        for (int k = 0; k < 3; ++k) {
            int ia = pi[k][0], ib = pi[k][1], in_ = pi[k][2];
            if (fabsf(eg_vdot(axes[in_], to_cam)) < 0.14f) continue;
            float t = 0.0f;
            if (!ed_gizmo_ray_plane(&ray, pos, axes[in_], &t)) continue;
            float hit[4], rel[4];
            eg_vmadd(hit, ray.o, ray.d, t);
            eg_vsub(rel, hit, pos);
            float sa = (eg_vdot(axes[ia], to_cam) < -0.05f) ? -1.0f : 1.0f;
            float sb = (eg_vdot(axes[ib], to_cam) < -0.05f) ? -1.0f : 1.0f;
            float ua = eg_vdot(rel, axes[ia]) * sa;
            float ub = eg_vdot(rel, axes[ib]) * sb;
            if (ua >= 0.20f * S && ua <= 0.46f * S && ub >= 0.20f * S && ub <= 0.46f * S) {
                if (t < best_pt) { best_pt = t; best_ph = ph[k]; }
            }
        }
        if (best_ph != ED_GH_NONE) return best_ph;

        /* 3. Axis arrows */
        float best_d2 = pad * pad;
        EdGizmoHandle best = ED_GH_NONE;
        for (int i = 0; i < 3; ++i) {
            if (fabsf(eg_vdot(axes[i], to_cam)) > 0.985f) continue;
            float a[4], b[4];
            eg_vmadd(a, pos, axes[i], 0.14f * S);
            eg_vmadd(b, pos, axes[i], 1.02f * S);
            float ax = 0, ay = 0, bx = 0, by = 0;
            if (!ed_gizmo_project_pt(f, a, &ax, &ay, NULL)) continue;
            if (!ed_gizmo_project_pt(f, b, &bx, &by, NULL)) continue;
            float d2 = eg_pt_seg_dist2(mx, my, ax, ay, bx, by, NULL);
            if (d2 <= best_d2) { best_d2 = d2; best = (EdGizmoHandle)(ED_GH_X + i); }
        }
        return best;
    }

    if (g->tool == ED_TOOL_ROTATE) {
        float best_d2 = pad * pad;
        EdGizmoHandle best = ED_GH_NONE;

        /* 1. Outer screen-space ring */
        float r_view_pt = 1.15f * scr_pt;
        float dist_c = sqrtf((mx - cx)*(mx - cx) + (my - cy)*(my - cy));
        float dv = fabsf(dist_c - r_view_pt);
        if (dv <= pad) {
            best_d2 = dv * dv;
            best = ED_GH_VIEW;
        }

        /* 2. Three axis rings (front hemisphere) */
        const float R = 0.95f * S;
        const int segs = 48;
        for (int k = 0; k < 3; ++k) {
            float u[4], v[4], n[4];
            eg_onb(axes[k], u, v, n);
            float prev_x = 0, prev_y = 0, prev_d[4] = {0,0,0,0};
            bool prev_ok = false;
            for (int i = 0; i <= segs; ++i) {
                float a = (float)(i % segs) * (EG_TAU / (float)segs);
                float ca = cosf(a), sa = sinf(a);
                float d[4] = { u[0]*ca + v[0]*sa, u[1]*ca + v[1]*sa, u[2]*ca + v[2]*sa, 0.0f };
                float pt[4];
                eg_vmadd(pt, pos, d, R);
                float px = 0, py = 0;
                bool front = (eg_vdot(d, to_cam) >= -0.06f);
                bool ok = front && ed_gizmo_project_pt(f, pt, &px, &py, NULL);
                if (i > 0 && ok && prev_ok) {
                    float st = 0.0f;
                    float d2 = eg_pt_seg_dist2(mx, my, prev_x, prev_y, px, py, &st);
                    if (d2 <= best_d2) {
                        best_d2 = d2;
                        best = (EdGizmoHandle)(ED_GH_X + k);
                        if (out_ring_r0) {
                            float hm[4] = {
                                prev_d[0] + (d[0] - prev_d[0]) * st,
                                prev_d[1] + (d[1] - prev_d[1]) * st,
                                prev_d[2] + (d[2] - prev_d[2]) * st, 0.0f
                            };
                            eg_vnorm(out_ring_r0, hm);
                        }
                    }
                }
                prev_x = px; prev_y = py; prev_ok = ok;
                eg_vcpy(prev_d, d);
            }
        }
        return best;
    }

    if (g->tool == ED_TOOL_SCALE) {
        /* 1. Uniform center cube */
        float dc2 = (mx - cx)*(mx - cx) + (my - cy)*(my - cy);
        if (dc2 <= 10.5f * 10.5f) return ED_GH_ALL;

        /* 2. Axis shafts + cubes */
        float best_d2 = pad * pad;
        EdGizmoHandle best = ED_GH_NONE;
        for (int i = 0; i < 3; ++i) {
            if (fabsf(eg_vdot(axes[i], to_cam)) > 0.985f) continue;
            float a[4], b[4];
            eg_vmadd(a, pos, axes[i], 0.14f * S);
            eg_vmadd(b, pos, axes[i], 0.98f * S);
            float ax = 0, ay = 0, bx = 0, by = 0;
            if (!ed_gizmo_project_pt(f, a, &ax, &ay, NULL)) continue;
            if (!ed_gizmo_project_pt(f, b, &bx, &by, NULL)) continue;
            float d2 = eg_pt_seg_dist2(mx, my, ax, ay, bx, by, NULL);
            if (d2 <= best_d2) { best_d2 = d2; best = (EdGizmoHandle)(ED_GH_X + i); }
        }
        return best;
    }

    return ED_GH_NONE;
}

static void eg_draw_gizmo(const EdGizmoFrame *f, const EdGizmoState *g,
                          const float pos[4], const float axes[3][4], float S) {
    static const uint32_t k_ax_col[3] = { ED_COL_AXIS_X, ED_COL_AXIS_Y, ED_COL_AXIS_Z };
    float to_cam[4];
    eg_to_cam_dir(f, pos, to_cam);
    float dpr = eg_maxf(f->vp_pt[2], 1.0f);
    float wpp = eg_maxf(eg_world_per_pt(f, pos), 1e-6f);
    int order[3];
    eg_sort_axes_b2f(axes, f->cam_fwd, order);

    if (g->tool == ED_TOOL_MOVE) {
        /* Plane squares (XY=Z, YZ=X, XZ=Y) */
        static const int pi[3][3] = { {0, 1, 2}, {1, 2, 0}, {0, 2, 1} };
        static const EdGizmoHandle ph[3] = { ED_GH_XY, ED_GH_YZ, ED_GH_XZ };
        for (int k = 0; k < 3; ++k) {
            int ia = pi[k][0], ib = pi[k][1], in_ = pi[k][2];
            if (fabsf(eg_vdot(axes[in_], to_cam)) < 0.14f) continue;
            EdGizmoHandle h = ph[k];
            bool hi = (g->active == h) || (g->active == ED_GH_NONE && g->hot == h);
            uint32_t bc = eg_handle_col(k_ax_col[in_], h, g->hot, g->active);
            uint32_t fc = eg_col_mul_alpha(bc, hi ? 0.48f : 0.22f);
            float sa = (eg_vdot(axes[ia], to_cam) < -0.05f) ? -1.0f : 1.0f;
            float sb = (eg_vdot(axes[ib], to_cam) < -0.05f) ? -1.0f : 1.0f;
            float lo = 0.22f * S, hi_s = 0.44f * S;
            float p0[4], p1[4], p2[4], p3[4];
            for (int c = 0; c < 3; ++c) {
                float a = axes[ia][c] * sa, b = axes[ib][c] * sb;
                p0[c] = pos[c] + a*lo   + b*lo;
                p1[c] = pos[c] + a*hi_s + b*lo;
                p2[c] = pos[c] + a*hi_s + b*hi_s;
                p3[c] = pos[c] + a*lo   + b*hi_s;
            }
            p0[3] = p1[3] = p2[3] = p3[3] = 1.0f;
            uint32_t fl = ED_GPF_HANDLE | (hi ? ED_GPF_HOT : 0u);
            eg_push_quad_2s(1, p0, p1, p2, p3, fc, fl);
            float bw = hi ? 1.8f : 1.25f;
            eg_push_line_ex(p0, p1, bc, bc, bw, fl);
            eg_push_line_ex(p1, p2, bc, bc, bw, fl);
            eg_push_line_ex(p2, p3, bc, bc, bw, fl);
            eg_push_line_ex(p3, p0, bc, bc, bw, fl);
        }

        /* Active axis dashed guide line through drag-start p0 */
        if (g->active >= ED_GH_X && g->active <= ED_GH_Z) {
            int ai = (int)(g->active - ED_GH_X);
            float g0[4], g1[4];
            eg_vmadd(g0, g->p0, axes[ai], -4.5f * S);
            eg_vmadd(g1, g->p0, axes[ai],  4.5f * S);
            eg_push_line_ex(g0, g1, EG_COL_GUIDE, EG_COL_GUIDE, 1.2f, ED_GPF_HANDLE | ED_GPF_DASHED);
        }

        /* 3 axis shafts + shaded arrow cones (back-to-front) */
        for (int oi = 0; oi < 3; ++oi) {
            int i = order[oi];
            EdGizmoHandle h = (EdGizmoHandle)(ED_GH_X + i);
            if (g->active != h && fabsf(eg_vdot(axes[i], to_cam)) > 0.985f) continue;
            bool is_act = (g->active == h);
            bool is_hot = (g->active == ED_GH_NONE && g->hot == h);
            uint32_t col = eg_handle_col(k_ax_col[i], h, g->hot, g->active);
            uint32_t fl  = ED_GPF_HANDLE | (is_act ? ED_GPF_ACTIVE : 0u) | (is_hot ? ED_GPF_HOT : 0u);
            float p_start[4], p_neck[4], p_tip[4];
            eg_vmadd(p_start, pos, axes[i], 0.14f * S);
            eg_vmadd(p_neck,  pos, axes[i], 0.78f * S);
            eg_vmadd(p_tip,   pos, axes[i], 1.00f * S);
            eg_push_line_ex(p_start, p_neck, col, col, (is_act || is_hot) ? 3.0f : 2.25f, fl);
            eg_push_solid_cone(2, p_neck, p_tip, 0.068f * S, col, fl);
        }

        /* Center screen-space move sphere */
        {
            bool hi = (g->active == ED_GH_VIEW) || (g->active == ED_GH_NONE && g->hot == ED_GH_VIEW);
            uint32_t col = eg_handle_col(EG_COL_VIEW, ED_GH_VIEW, g->hot, g->active);
            float r_pt = hi ? 7.5f : 6.2f;
            eg_push_sdf_sphere(2, pos, r_pt * wpp, r_pt * dpr, col,
                               ED_GPF_HANDLE | (hi ? ED_GPF_HOT : 0u));
        }
        return;
    }

    if (g->tool == ED_TOOL_ROTATE) {
        const float R = 0.95f * S;
        /* Subtle view-facing silhouette rim */
        eg_push_ring_ex(pos, to_cam, R, 64, EG_COL_RIM, 1.0f, ED_GPF_HANDLE);

        /* Active rotation sweep wedge + radial start/current ticks */
        if (g->active >= ED_GH_X && g->active <= ED_GH_Z) {
            int ai = (int)(g->active - ED_GH_X);
            eg_push_wedge(1, pos, axes[ai], g->r0, R, g->accum_ang,
                          eg_col_mul_alpha(EG_COL_ACTIVE, 0.24f), ED_GPF_HANDLE);
            float t0[4], t1[4], qd[4], bx[4], by[4], bz[4];
            eg_vmadd(t0, pos, g->r0, R);
            eg_qaxis_angle(qd, axes[ai], g->accum_ang);
            eg_qbasis(qd, bx, by, bz);
            float rc[4] = {
                bx[0]*g->r0[0] + by[0]*g->r0[1] + bz[0]*g->r0[2],
                bx[1]*g->r0[0] + by[1]*g->r0[1] + bz[1]*g->r0[2],
                bx[2]*g->r0[0] + by[2]*g->r0[1] + bz[2]*g->r0[2], 0.0f
            };
            eg_vmadd(t1, pos, rc, R);
            eg_push_line_ex(pos, t0, EG_COL_GUIDE, EG_COL_GUIDE, 1.3f, ED_GPF_HANDLE | ED_GPF_DASHED);
            eg_push_line_ex(pos, t1, EG_COL_ACTIVE, EG_COL_ACTIVE, 1.8f, ED_GPF_HANDLE);
        } else if (g->active == ED_GH_VIEW) {
            eg_push_wedge(1, pos, to_cam, g->r0, 1.15f * S, g->accum_ang,
                          eg_col_mul_alpha(EG_COL_ACTIVE, 0.20f), ED_GPF_HANDLE);
        }

        /* 3 shaded axis rings (back hemisphere softly faded when not active) */
        for (int oi = 0; oi < 3; ++oi) {
            int i = order[oi];
            EdGizmoHandle h = (EdGizmoHandle)(ED_GH_X + i);
            bool is_act = (g->active == h);
            bool is_hot = (g->active == ED_GH_NONE && g->hot == h);
            uint32_t col = eg_handle_col(k_ax_col[i], h, g->hot, g->active);
            uint32_t fl  = ED_GPF_HANDLE | (is_act ? ED_GPF_ACTIVE : ED_GPF_FRONT_ONLY)
                         | (is_hot ? ED_GPF_HOT : 0u);
            eg_push_ring_ex(pos, axes[i], R, 64, col, (is_act || is_hot) ? 3.5f : 2.5f, fl);
        }

        /* Outer screen-space ring */
        {
            bool is_act = (g->active == ED_GH_VIEW);
            bool is_hot = (g->active == ED_GH_NONE && g->hot == ED_GH_VIEW);
            uint32_t col = eg_handle_col(EG_COL_VIEW, ED_GH_VIEW, g->hot, g->active);
            uint32_t fl  = ED_GPF_HANDLE | (is_act ? ED_GPF_ACTIVE : 0u) | (is_hot ? ED_GPF_HOT : 0u);
            eg_push_ring_ex(pos, to_cam, 1.15f * S, 64, col, (is_act || is_hot) ? 2.9f : 1.9f, fl);
        }
        return;
    }

    if (g->tool == ED_TOOL_SCALE) {
        for (int oi = 0; oi < 3; ++oi) {
            int i = order[oi];
            EdGizmoHandle h = (EdGizmoHandle)(ED_GH_X + i);
            if (g->active != h && fabsf(eg_vdot(axes[i], to_cam)) > 0.985f) continue;
            bool is_act = (g->active == h) || (g->active == ED_GH_ALL);
            bool is_hot = (g->active == ED_GH_NONE && g->hot == h);
            uint32_t col = eg_handle_col(k_ax_col[i], h, g->hot, g->active);
            if (g->active == ED_GH_ALL) col = EG_COL_ACTIVE;
            uint32_t fl  = ED_GPF_HANDLE | (is_act ? ED_GPF_ACTIVE : 0u) | (is_hot ? ED_GPF_HOT : 0u);
            float stretch = (g->active != ED_GH_NONE) ? eg_clampf(g->s0[i], 0.30f, 2.25f) : 1.0f;
            float p_start[4], p_end[4];
            eg_vmadd(p_start, pos, axes[i], 0.14f * S);
            eg_vmadd(p_end,   pos, axes[i], 0.90f * S * stretch);
            eg_push_line_ex(p_start, p_end, col, col, (is_act || is_hot) ? 3.0f : 2.25f, fl);
            float hs = ((is_act || is_hot) ? 0.072f : 0.062f) * S;
            eg_push_solid_box(2, p_end, axes[0], axes[1], axes[2], hs, hs, hs, col, fl);
        }

        /* Uniform center cube */
        {
            bool hi = (g->active == ED_GH_ALL) || (g->active == ED_GH_NONE && g->hot == ED_GH_ALL);
            uint32_t col = eg_handle_col(EG_COL_VIEW, ED_GH_ALL, g->hot, g->active);
            float hs = (hi ? 0.098f : 0.084f) * S;
            eg_push_solid_box(2, pos, axes[0], axes[1], axes[2], hs, hs, hs, col,
                              ED_GPF_HANDLE | (hi ? ED_GPF_HOT : 0u));
        }
    }
}

EdGizmoDelta ed_gizmo_manipulate(EdGizmoState *g, const EdInput *in,
                                 const float pos[4], const float quat[4],
                                 bool allow_hit) {
    EdGizmoDelta out = eg_delta_identity();
    if (!g || !s_has_frame || !eg_fin3(pos)) return out;

    if (g->tool == ED_TOOL_SELECT) {
        if (g->active != ED_GH_NONE) ed_gizmo_cancel(g);
        g->hot = ED_GH_NONE;
        return out;
    }

    float q_cur[4];
    eg_qnorm(q_cur, quat);
    float scr_pt = (g->screen_pt > 8.0f && isfinite(g->screen_pt)) ? g->screen_pt : ED_GIZMO_SCREEN_PT;
    float wpp    = eg_world_per_pt(&s_frame, pos);
    float S      = scr_pt * wpp;

    /* Check visibility for hit-testing & drawing. */
    float cx_pt = 0.0f, cy_pt = 0.0f, cz_ndc = 0.0f;
    bool visible = ed_gizmo_project_pt(&s_frame, pos, &cx_pt, &cy_pt, &cz_ndc);

    /* Freeze basis to drag-start q0 while dragging to prevent wobble. */
    float axes[3][4];
    eg_gizmo_basis(g, (g->active != ED_GH_NONE) ? g->q0 : q_cur, axes);

    if (g->active == ED_GH_NONE) {
        float ring_r0[4] = { 1, 0, 0, 0 };
        if (allow_hit && visible && in && !in->focus_lost) {
            g->hot = eg_hit_test(&s_frame, g, pos, axes, S, scr_pt, in->mx, in->my, ring_r0);
        } else {
            g->hot = ED_GH_NONE;
        }

        if (g->hot != ED_GH_NONE && in && ((in->pressed & ED_MB_LEFT) != 0u)) {
            g->active        = g->hot;
            g->axis_lock     = ED_LOCK_NONE;
            g->lock_is_local = false;
            eg_vset(g->p0, pos[0], pos[1], pos[2], 1.0f);
            eg_vcpy(g->q0, q_cur);
            eg_vset(g->s0, 1.0f, 1.0f, 1.0f, 1.0f);
            g->m0_pt[0]  = in->mx;
            g->m0_pt[1]  = in->my;
            g->u0        = 0.0f;
            g->accum_ang = 0.0f;
            g->pad2      = 0.0f;
            eg_vset(g->r0, 0, 0, 0, 0);
            g->t0_scr[0] = 1.0f;
            g->t0_scr[1] = 0.0f;

            float to_cam[4];
            eg_to_cam_dir(&s_frame, g->p0, to_cam);
            EdRay ray = ed_gizmo_ray_from_pt(&s_frame, in->mx, in->my);

            if (g->tool == ED_TOOL_MOVE) {
                if (g->active >= ED_GH_X && g->active <= ED_GH_Z) {
                    int ai = (int)(g->active - ED_GH_X);
                    eg_axis_drag_plane(axes[ai], to_cam, g->r0);
                    eg_project_dir_scr(&s_frame, g->p0, axes[ai], 0.25f * S, g->t0_scr);
                    float t = 0.0f;
                    if (ed_gizmo_ray_plane(&ray, g->p0, g->r0, &t)) {
                        float hit[4], rel[4];
                        eg_vmadd(hit, ray.o, ray.d, t);
                        eg_vsub(rel, hit, g->p0);
                        g->u0 = eg_vdot(rel, axes[ai]);
                    }
                } else {
                    float pn[4];
                    if (g->active == ED_GH_XY)      eg_vcpy(pn, axes[2]);
                    else if (g->active == ED_GH_YZ) eg_vcpy(pn, axes[0]);
                    else if (g->active == ED_GH_XZ) eg_vcpy(pn, axes[1]);
                    else                            eg_vset(pn, -s_frame.cam_fwd[0], -s_frame.cam_fwd[1], -s_frame.cam_fwd[2], 0.0f);
                    float t = 0.0f;
                    if (ed_gizmo_ray_plane(&ray, g->p0, pn, &t)) {
                        float hit[4];
                        eg_vmadd(hit, ray.o, ray.d, t);
                        eg_vsub(g->r0, hit, g->p0);
                    }
                }
            } else if (g->tool == ED_TOOL_ROTATE) {
                if (g->active >= ED_GH_X && g->active <= ED_GH_Z) {
                    int ai = (int)(g->active - ED_GH_X);
                    eg_vcpy(g->r0, ring_r0);
                    float t_ws[4], hp[4];
                    eg_vcross(t_ws, axes[ai], g->r0);
                    eg_vmadd(hp, g->p0, g->r0, 0.95f * S);
                    eg_project_dir_scr(&s_frame, hp, t_ws, 0.15f * S, g->t0_scr);
                } else if (g->active == ED_GH_VIEW) {
                    g->u0 = atan2f(-(in->my - cy_pt), in->mx - cx_pt);
                    float fwd[4], right[4], up[4];
                    eg_frame_cam_axes(&s_frame, fwd, right, up);
                    float ca = cosf(g->u0), sa = sinf(g->u0);
                    eg_vset(g->r0, right[0]*ca + up[0]*sa, right[1]*ca + up[1]*sa, right[2]*ca + up[2]*sa, 0.0f);
                }
            } else if (g->tool == ED_TOOL_SCALE) {
                if (g->active >= ED_GH_X && g->active <= ED_GH_Z) {
                    int ai = (int)(g->active - ED_GH_X);
                    eg_project_dir_scr(&s_frame, g->p0, axes[ai], 0.25f * S, g->t0_scr);
                }
            }

            out.events |= ED_GEV_STARTED;
            if (g->clone_on_drag || ((in->mods & ED_MOD_OPT) != 0u)) {
                out.events |= ED_GEV_CLONE_REQ;
            }
        }
    } else if (in) {
        /* Active drag: cancel on Esc, RMB press, or focus loss. */
        if (in->focus_lost || ed_ui_key_pressed(in, ED_KEY_ESC) || ((in->pressed & ED_MB_RIGHT) != 0u)) {
            eg_vsub(out.dpos, g->p0, pos);
            out.dpos[3] = 0.0f;
            float qc[4];
            eg_qconj(qc, q_cur);
            eg_qmul(out.dquat, g->q0, qc);
            eg_qnorm(out.dquat, out.dquat);
            for (int i = 0; i < 3; ++i) {
                out.dscale[i] = (g->s0[i] > 1e-4f) ? (1.0f / g->s0[i]) : 1.0f;
            }
            out.dscale[3] = 1.0f;
            out.events = ED_GEV_CANCELLED;
            ed_gizmo_cancel(g);
        } else {
            /* Mid-drag X/Y/Z axis-lock (double-tap toggles local; Shift = plane lock). */
            bool shift = (in->mods & ED_MOD_SHIFT) != 0u;
            bool do_snap = g->snap_on ^ ((in->mods & ED_MOD_CTRL) != 0u);
            float fine = shift ? 0.1f : 1.0f;

            if ((in->mods & (ED_MOD_CMD | ED_MOD_OPT | ED_MOD_CTRL)) == 0u) {
                EdAxisLock req = ED_LOCK_NONE;
                if (ed_ui_key_pressed(in, ED_KEY_X)) req = shift ? ED_LOCK_YZ : ED_LOCK_X;
                if (ed_ui_key_pressed(in, ED_KEY_Y)) req = shift ? ED_LOCK_XZ : ED_LOCK_Y;
                if (ed_ui_key_pressed(in, ED_KEY_Z)) req = shift ? ED_LOCK_XY : ED_LOCK_Z;
                if (req != ED_LOCK_NONE) {
                    if (g->axis_lock == req) {
                        if (!g->lock_is_local) g->lock_is_local = true;
                        else { g->axis_lock = ED_LOCK_NONE; g->lock_is_local = false; }
                    } else {
                        g->axis_lock = req;
                        g->lock_is_local = false;
                    }
                    eg_gizmo_basis(g, g->q0, axes);
                }
            }

            EdRay ray = ed_gizmo_ray_from_pt(&s_frame, in->mx, in->my);
            float wpp0 = eg_world_per_pt(&s_frame, g->p0);
            float dmx = in->mx - g->m0_pt[0];
            float dmy = in->my - g->m0_pt[1];

            if (g->tool == ED_TOOL_MOVE) {
                float off[4] = { 0, 0, 0, 0 };
                EdGizmoHandle eh = g->active;
                if (g->axis_lock == ED_LOCK_X)  eh = ED_GH_X;
                if (g->axis_lock == ED_LOCK_Y)  eh = ED_GH_Y;
                if (g->axis_lock == ED_LOCK_Z)  eh = ED_GH_Z;
                if (g->axis_lock == ED_LOCK_XY) eh = ED_GH_XY;
                if (g->axis_lock == ED_LOCK_YZ) eh = ED_GH_YZ;
                if (g->axis_lock == ED_LOCK_XZ) eh = ED_GH_XZ;

                if (eh >= ED_GH_X && eh <= ED_GH_Z) {
                    int ai = (int)(eh - ED_GH_X);
                    float pn[4];
                    if (eh == g->active && eg_vlen(g->r0) > 0.5f) {
                        eg_vcpy(pn, g->r0);
                    } else {
                        float tc[4];
                        eg_to_cam_dir(&s_frame, g->p0, tc);
                        eg_axis_drag_plane(axes[ai], tc, pn);
                    }
                    float du = 0.0f;
                    float t = 0.0f;
                    if (fabsf(eg_vdot(ray.d, pn)) >= 0.06f && ed_gizmo_ray_plane(&ray, g->p0, pn, &t)) {
                        float hit[4], rel[4];
                        eg_vmadd(hit, ray.o, ray.d, t);
                        eg_vsub(rel, hit, g->p0);
                        du = eg_clampf(eg_vdot(rel, axes[ai]) - ((eh == g->active) ? g->u0 : 0.0f), -500.0f, 500.0f);
                    } else {
                        du = (dmx * g->t0_scr[0] + dmy * g->t0_scr[1]) * wpp0;
                    }
                    du *= fine;
                    if (do_snap) du = eg_snapf(du, g->snap_move);
                    eg_vscale(off, axes[ai], du);
                } else {
                    float pn[4];
                    if (eh == ED_GH_XY)      eg_vcpy(pn, axes[2]);
                    else if (eh == ED_GH_YZ) eg_vcpy(pn, axes[0]);
                    else if (eh == ED_GH_XZ) eg_vcpy(pn, axes[1]);
                    else                     eg_vset(pn, -s_frame.cam_fwd[0], -s_frame.cam_fwd[1], -s_frame.cam_fwd[2], 0.0f);
                    float t = 0.0f;
                    if (fabsf(eg_vdot(ray.d, pn)) >= 0.06f && ed_gizmo_ray_plane(&ray, g->p0, pn, &t)) {
                        float hit[4], rel[4];
                        eg_vmadd(hit, ray.o, ray.d, t);
                        eg_vsub(rel, hit, g->p0);
                        if (eh == g->active) eg_vsub(off, rel, g->r0);
                        else                 eg_vcpy(off, rel);
                        float ol = eg_vlen(off);
                        if (ol > 500.0f) eg_vscale(off, off, 500.0f / ol);
                        eg_vscale(off, off, fine);
                        if (do_snap) {
                            if (eh == ED_GH_XY || eh == ED_GH_YZ || eh == ED_GH_XZ) {
                                int ia = (eh == ED_GH_YZ) ? 1 : 0;
                                int ib = (eh == ED_GH_XY) ? 1 : 2;
                                float ua = eg_snapf(eg_vdot(off, axes[ia]), g->snap_move);
                                float ub = eg_snapf(eg_vdot(off, axes[ib]), g->snap_move);
                                eg_vset(off, axes[ia][0]*ua + axes[ib][0]*ub,
                                             axes[ia][1]*ua + axes[ib][1]*ub,
                                             axes[ia][2]*ua + axes[ib][2]*ub, 0.0f);
                            } else {
                                off[0] = eg_snapf(off[0], g->snap_move);
                                off[1] = eg_snapf(off[1], g->snap_move);
                                off[2] = eg_snapf(off[2], g->snap_move);
                            }
                        }
                    }
                }

                float target[4];
                eg_vadd(target, g->p0, off);
                eg_vsub(out.dpos, target, pos);
                out.dpos[3] = 0.0f;
                if (eg_vdot(out.dpos, out.dpos) > 1e-12f) {
                    out.events |= ED_GEV_CHANGED;
                }
            } else if (g->tool == ED_TOOL_ROTATE) {
                float axis[4] = { 0, 1, 0, 0 };
                float raw_ang = 0.0f;
                if (g->active >= ED_GH_X && g->active <= ED_GH_Z) {
                    int ai = (int)(g->active - ED_GH_X);
                    eg_vcpy(axis, axes[ai]);
                    float r_pt = eg_maxf(0.95f * scr_pt, 24.0f);
                    raw_ang = ((dmx * g->t0_scr[0] + dmy * g->t0_scr[1]) / r_pt) * fine;
                } else if (g->active == ED_GH_VIEW) {
                    eg_to_cam_dir(&s_frame, g->p0, axis);
                    float p0x = cx_pt, p0y = cy_pt;
                    (void)ed_gizmo_project_pt(&s_frame, g->p0, &p0x, &p0y, NULL);
                    float cur_a = atan2f(-(in->my - p0y), in->mx - p0x);
                    float da = eg_wrap_pi(cur_a - g->u0);
                    g->u0 = cur_a;
                    g->pad2 += da * fine; /* unwrapped raw accumulator */
                    raw_ang = g->pad2;
                }
                if (do_snap) {
                    float step_rad = eg_maxf(g->snap_deg, 0.1f) * EG_DEG2RAD;
                    raw_ang = eg_snapf(raw_ang, step_rad);
                }
                g->accum_ang = raw_ang;

                float dq_tot[4], q_tgt[4], qc[4];
                eg_qaxis_angle(dq_tot, axis, raw_ang);
                eg_qmul(q_tgt, dq_tot, g->q0);
                eg_qnorm(q_tgt, q_tgt);
                eg_qconj(qc, q_cur);
                eg_qmul(out.dquat, q_tgt, qc);
                eg_qnorm(out.dquat, out.dquat);
                if (out.dquat[3] < 0.0f) {
                    eg_vset(out.dquat, -out.dquat[0], -out.dquat[1], -out.dquat[2], -out.dquat[3]);
                }
                if ((1.0f - out.dquat[3]) > 1e-9f) {
                    out.events |= ED_GEV_CHANGED;
                }
            } else if (g->tool == ED_TOOL_SCALE) {
                float denom = eg_maxf(scr_pt, 32.0f);
                float du = 0.0f;
                if (g->active >= ED_GH_X && g->active <= ED_GH_Z) {
                    du = (dmx * g->t0_scr[0] + dmy * g->t0_scr[1]) / denom;
                } else {
                    du = (dmx - dmy) * 0.70710678f / denom;
                }
                float fac = eg_clampf(1.0f + du * fine, 0.02f, 50.0f);
                if (do_snap) {
                    float st = eg_maxf(g->snap_scale, 0.01f);
                    fac = eg_maxf(eg_snapf(fac, st), st);
                }
                float ns[4] = { 1.0f, 1.0f, 1.0f, 1.0f };
                if (g->non_uniform_scale && g->active >= ED_GH_X && g->active <= ED_GH_Z) {
                    ns[(int)(g->active - ED_GH_X)] = fac;
                } else {
                    ns[0] = ns[1] = ns[2] = fac;
                }
                bool changed = false;
                for (int i = 0; i < 3; ++i) {
                    float prev = (g->s0[i] > 1e-4f) ? g->s0[i] : 1.0f;
                    out.dscale[i] = ns[i] / prev;
                    if (fabsf(out.dscale[i] - 1.0f) > 1e-5f) changed = true;
                    g->s0[i] = ns[i];
                }
                out.dscale[3] = 1.0f;
                if (changed) out.events |= ED_GEV_CHANGED;
            }

            /* Commit on LMB release (1-step Undo coalescing). */
            if (((in->released & ED_MB_LEFT) != 0u) || ((in->buttons & ED_MB_LEFT) == 0u)) {
                out.events |= ED_GEV_COMMITTED;
                g->active        = ED_GH_NONE;
                g->axis_lock     = ED_LOCK_NONE;
                g->lock_is_local = false;
                g->accum_ang     = 0.0f;
                g->pad2          = 0.0f;
                eg_vset(g->s0, 1.0f, 1.0f, 1.0f, 1.0f);
            }
        }
    }

    if (visible) {
        eg_draw_gizmo(&s_frame, g, pos, axes, S);
    }
    return out;
}

EdGizmoDelta ed_gizmo_manipulate_point(uint64_t id, const EdInput *in,
                                       const float pos[4], float radius_pt,
                                       uint32_t col, bool allow_hit) {
    EdGizmoDelta out = eg_delta_identity();
    if (!s_has_frame || !eg_fin3(pos) || id == 0u) return out;

    float r_pt = eg_maxf(isfinite(radius_pt) ? radius_pt : 6.0f, 3.0f);
    float px = 0.0f, py = 0.0f;
    bool visible = ed_gizmo_project_pt(&s_frame, pos, &px, &py, NULL);
    bool is_act  = (s_pt_active_id == id);
    bool is_hot  = false;

    if (!is_act) {
        if (s_pt_active_id == 0u && allow_hit && visible && in && !in->focus_lost) {
            float hr = r_pt + 4.5f;
            float d2 = (in->mx - px)*(in->mx - px) + (in->my - py)*(in->my - py);
            is_hot = (d2 <= hr * hr);
            if (is_hot && ((in->pressed & ED_MB_LEFT) != 0u)) {
                s_pt_active_id = id;
                is_act = true;
                eg_vset(s_pt_p0, pos[0], pos[1], pos[2], 1.0f);
                eg_vset(s_pt_nrm, -s_frame.cam_fwd[0], -s_frame.cam_fwd[1], -s_frame.cam_fwd[2], 0.0f);
                if (eg_vnorm(s_pt_nrm, s_pt_nrm) < 1e-6f) eg_vset(s_pt_nrm, 0, 0, 1, 0);
                EdRay ray = ed_gizmo_ray_from_pt(&s_frame, in->mx, in->my);
                float t = 0.0f;
                if (ed_gizmo_ray_plane(&ray, s_pt_p0, s_pt_nrm, &t)) {
                    float hit[4];
                    eg_vmadd(hit, ray.o, ray.d, t);
                    eg_vsub(s_pt_off, hit, s_pt_p0);
                } else {
                    eg_vset(s_pt_off, 0, 0, 0, 0);
                }
                out.events |= ED_GEV_STARTED;
            }
        }
    } else if (in) {
        if (in->focus_lost || ed_ui_key_pressed(in, ED_KEY_ESC) || ((in->pressed & ED_MB_RIGHT) != 0u)) {
            eg_vsub(out.dpos, s_pt_p0, pos);
            out.dpos[3] = 0.0f;
            out.events = ED_GEV_CANCELLED;
            s_pt_active_id = 0u;
            is_act = false;
        } else {
            EdRay ray = ed_gizmo_ray_from_pt(&s_frame, in->mx, in->my);
            float t = 0.0f;
            if (ed_gizmo_ray_plane(&ray, s_pt_p0, s_pt_nrm, &t)) {
                float hit[4], off[4], tgt[4];
                eg_vmadd(hit, ray.o, ray.d, t);
                eg_vsub(off, hit, s_pt_p0);
                eg_vsub(off, off, s_pt_off);
                if ((in->mods & ED_MOD_SHIFT) != 0u) eg_vscale(off, off, 0.1f);
                eg_vadd(tgt, s_pt_p0, off);
                eg_vsub(out.dpos, tgt, pos);
                out.dpos[3] = 0.0f;
                if (eg_vdot(out.dpos, out.dpos) > 1e-12f) out.events |= ED_GEV_CHANGED;
            }
            if (((in->released & ED_MB_LEFT) != 0u) || ((in->buttons & ED_MB_LEFT) == 0u)) {
                out.events |= ED_GEV_COMMITTED;
                s_pt_active_id = 0u;
                is_act = false;
            }
        }
    }

    if (visible) {
        float wpp = eg_world_per_pt(&s_frame, pos);
        float dpr = eg_maxf(s_frame.vp_pt[2], 1.0f);
        float dr  = (is_act || is_hot) ? (r_pt * 1.25f) : r_pt;
        uint32_t dc = is_act ? EG_COL_ACTIVE : (is_hot ? EG_COL_HOT : col);
        uint32_t fl = ED_GPF_HANDLE | (is_act ? ED_GPF_ACTIVE : 0u) | (is_hot ? ED_GPF_HOT : 0u);
        eg_push_sdf_sphere(2, pos, dr * wpp, dr * dpr, dc, fl);
    }
    return out;
}

/* -------------------------------------------------------------------------- */
/* 8. Metal 3.2 Backend (ObjC ARC)                                            */
/* -------------------------------------------------------------------------- */

static id<MTLRenderPipelineState> eg_make_pso(id<MTLDevice> dev, id<MTLLibrary> lib,
                                              NSString *label, NSString *vs_name, NSString *fs_name) {
    id<MTLFunction> vs = [lib newFunctionWithName:vs_name];
    id<MTLFunction> fs = [lib newFunctionWithName:fs_name];
    if (!vs || !fs) {
        fprintf(stderr, "ed_gizmo: missing shader function %s / %s\n",
                vs_name.UTF8String, fs_name.UTF8String);
        return nil;
    }
    MTLRenderPipelineDescriptor *d = [[MTLRenderPipelineDescriptor alloc] init];
    d.label = label;
    d.vertexFunction   = vs;
    d.fragmentFunction = fs;
    d.rasterSampleCount = 1;
    /* Matches bow.P8.composite: BGRA8Unorm_sRGB + memoryless Depth32Float scratch. */
    d.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
    MTLRenderPipelineColorAttachmentDescriptor *ca = d.colorAttachments[0];
    ca.pixelFormat                 = MTLPixelFormatBGRA8Unorm_sRGB;
    ca.blendingEnabled             = YES;
    ca.rgbBlendOperation           = MTLBlendOperationAdd;
    ca.alphaBlendOperation         = MTLBlendOperationAdd;
    ca.sourceRGBBlendFactor        = MTLBlendFactorOne;
    ca.destinationRGBBlendFactor   = MTLBlendFactorOneMinusSourceAlpha;
    ca.sourceAlphaBlendFactor      = MTLBlendFactorOne;
    ca.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;

    NSError *err = nil;
    id<MTLRenderPipelineState> pso = [dev newRenderPipelineStateWithDescriptor:d error:&err];
    if (!pso) {
        fprintf(stderr, "ed_gizmo: PSO %s failed: %s\n",
                label.UTF8String, err ? err.localizedDescription.UTF8String : "unknown");
    }
    return pso;
}

bool ed_gizmo_init(id<MTLDevice> dev, id<MTLLibrary> lib) {
    ed_gizmo_shutdown();
    if (!dev || !lib) return false;

    s_dev = dev;
    s_pso_line = eg_make_pso(dev, lib, @"ed.gizmo.line", @"ed_gizmo_line_vs", @"ed_gizmo_line_fs");
    s_pso_mesh = eg_make_pso(dev, lib, @"ed.gizmo.mesh", @"ed_gizmo_mesh_vs", @"ed_gizmo_mesh_fs");
    s_pso_grid = eg_make_pso(dev, lib, @"ed.gizmo.grid", @"ed_gizmo_grid_vs", @"ed_gizmo_grid_fs");
    if (!s_pso_line || !s_pso_mesh || !s_pso_grid) {
        ed_gizmo_shutdown();
        return false;
    }

    MTLDepthStencilDescriptor *dsd = [[MTLDepthStencilDescriptor alloc] init];
    dsd.label = @"ed.gizmo.always_nowrite";
    dsd.depthCompareFunction = MTLCompareFunctionAlways;
    dsd.depthWriteEnabled    = NO;
    s_ds_always = [dev newDepthStencilStateWithDescriptor:dsd];
    if (!s_ds_always) {
        ed_gizmo_shutdown();
        return false;
    }

    /* 1x1 fallback Depth32Float (never read when params.has_depth == 0; satisfies validation). */
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
                                                                                  width:1
                                                                                 height:1
                                                                              mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage       = MTLTextureUsageShaderRead;
    s_dummy_depth  = [dev newTextureWithDescriptor:td];
    if (!s_dummy_depth) {
        ed_gizmo_shutdown();
        return false;
    }

    const MTLResourceOptions opts = MTLResourceStorageModeShared;
    for (uint32_t i = 0; i < ED_RING_COUNT; ++i) {
        s_buf_dbg_line[i] = [dev newBufferWithLength:sizeof(EdGizmoPrim) * EG_DBG_LINE_CAP options:opts];
        s_buf_dbg_vert[i] = [dev newBufferWithLength:sizeof(EdGizmoVert) * EG_DBG_VERT_CAP options:opts];
        s_buf_grid[i]     = [dev newBufferWithLength:sizeof(EdGizmoPrim) * EG_GRID_CAP     options:opts];
        s_buf_hdl_line[i] = [dev newBufferWithLength:sizeof(EdGizmoPrim) * EG_HDL_LINE_CAP options:opts];
        s_buf_hdl_vert[i] = [dev newBufferWithLength:sizeof(EdGizmoVert) * EG_HDL_VERT_CAP options:opts];
        if (!s_buf_dbg_line[i] || !s_buf_dbg_vert[i] || !s_buf_grid[i] ||
            !s_buf_hdl_line[i] || !s_buf_hdl_vert[i]) {
            ed_gizmo_shutdown();
            return false;
        }
    }

    s_gpu_ready = true;
    return true;
}

static void eg_bind_common(id<MTLRenderCommandEncoder> enc, id<MTLTexture> depth_tex,
                           double z0, double z1, float occ_alpha) {
    uint32_t dw = (uint32_t)eg_maxf(s_frame.vp_px[0], 1.0f);
    uint32_t dh = (uint32_t)eg_maxf(s_frame.vp_px[1], 1.0f);
    [enc setViewport:(MTLViewport){ 0.0, 0.0, (double)dw, (double)dh, z0, z1 }];
    [enc setScissorRect:(MTLScissorRect){ 0, 0, dw, dh }];
    [enc setFrontFacingWinding:MTLWindingCounterClockwise];
    [enc setDepthStencilState:s_ds_always];
    [enc setVertexBytes:&s_frame length:sizeof(s_frame) atIndex:0];
    [enc setFragmentBytes:&s_frame length:sizeof(s_frame) atIndex:0];

    EdGizmoPassParams pp;
    pp.has_depth = (depth_tex != nil) ? 1u : 0u;
    pp.occ_alpha = occ_alpha;
    pp.pad0      = 0.0f;
    pp.pad1      = 0.0f;
    [enc setFragmentBytes:&pp length:sizeof(pp) atIndex:2];
    [enc setFragmentTexture:(depth_tex ? depth_tex : s_dummy_depth) atIndex:0];
}

void ed_gizmo_encode_lines(id<MTLRenderCommandEncoder> enc, uint32_t ring_slot,
                           id<MTLTexture> depth_tex) {
    if (!s_gpu_ready || !s_has_frame || !enc) return;
    if (s_grid_cnt == 0u && s_dbg_line_cnt == 0u && s_dbg_vert_cnt == 0u) return;

    uint32_t slot = ring_slot % ED_RING_COUNT;
    eg_bind_common(enc, depth_tex, (double)ED_P8_ARC_Z0, (double)ED_P8_ARC_Z1, 0.28f);

    if (s_grid_cnt > 0u) {
        memcpy(s_buf_grid[slot].contents, s_grids, sizeof(EdGizmoPrim) * (size_t)s_grid_cnt);
        [enc setCullMode:MTLCullModeNone];
        [enc setRenderPipelineState:s_pso_grid];
        [enc setVertexBuffer:s_buf_grid[slot] offset:0 atIndex:1];
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip
                vertexStart:0
                vertexCount:4
              instanceCount:s_grid_cnt];
    }

    if (s_dbg_vert_cnt > 0u) {
        memcpy(s_buf_dbg_vert[slot].contents, s_dbg_verts, sizeof(EdGizmoVert) * (size_t)s_dbg_vert_cnt);
        [enc setCullMode:MTLCullModeBack];
        [enc setRenderPipelineState:s_pso_mesh];
        [enc setVertexBuffer:s_buf_dbg_vert[slot] offset:0 atIndex:1];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle
                vertexStart:0
                vertexCount:s_dbg_vert_cnt];
    }

    if (s_dbg_line_cnt > 0u) {
        memcpy(s_buf_dbg_line[slot].contents, s_dbg_lines, sizeof(EdGizmoPrim) * (size_t)s_dbg_line_cnt);
        [enc setCullMode:MTLCullModeNone];
        [enc setRenderPipelineState:s_pso_line];
        [enc setVertexBuffer:s_buf_dbg_line[slot] offset:0 atIndex:1];
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip
                vertexStart:0
                vertexCount:4
              instanceCount:s_dbg_line_cnt];
    }
}

void ed_gizmo_encode_handles(id<MTLRenderCommandEncoder> enc, uint32_t ring_slot,
                             id<MTLTexture> depth_tex) {
    if (!s_gpu_ready || !s_has_frame || !enc) return;
    if (s_hdl_bg_cnt == 0u && s_hdl_line_cnt == 0u && s_hdl_fg_cnt == 0u) return;

    uint32_t slot = ring_slot % ED_RING_COUNT;
    eg_bind_common(enc, depth_tex, (double)ED_P8_GIZMO_Z0, (double)ED_P8_GIZMO_Z1, 0.35f);

    if (s_hdl_bg_cnt > 0u || s_hdl_fg_cnt > 0u) {
        uint8_t *dst = (uint8_t *)s_buf_hdl_vert[slot].contents;
        if (s_hdl_bg_cnt > 0u) {
            memcpy(dst, s_hdl_bg, sizeof(EdGizmoVert) * (size_t)s_hdl_bg_cnt);
        }
        if (s_hdl_fg_cnt > 0u) {
            memcpy(dst + sizeof(EdGizmoVert) * (size_t)s_hdl_bg_cnt,
                   s_hdl_fg, sizeof(EdGizmoVert) * (size_t)s_hdl_fg_cnt);
        }
    }

    /* 1. Translucent background meshes (plane squares, rotation sweep wedge). */
    if (s_hdl_bg_cnt > 0u) {
        [enc setCullMode:MTLCullModeBack];
        [enc setRenderPipelineState:s_pso_mesh];
        [enc setVertexBuffer:s_buf_hdl_vert[slot] offset:0 atIndex:1];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle
                vertexStart:0
                vertexCount:s_hdl_bg_cnt];
    }

    /* 2. Crisp AA lines (axis shafts, plane borders, rotation rings, drag guides). */
    if (s_hdl_line_cnt > 0u) {
        memcpy(s_buf_hdl_line[slot].contents, s_hdl_lines, sizeof(EdGizmoPrim) * (size_t)s_hdl_line_cnt);
        [enc setCullMode:MTLCullModeNone];
        [enc setRenderPipelineState:s_pso_line];
        [enc setVertexBuffer:s_buf_hdl_line[slot] offset:0 atIndex:1];
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip
                vertexStart:0
                vertexCount:4
              instanceCount:s_hdl_line_cnt];
    }

    /* 3. Shaded foreground meshes (arrow cones, scale cubes, center/point spheres). */
    if (s_hdl_fg_cnt > 0u) {
        [enc setCullMode:MTLCullModeBack];
        [enc setRenderPipelineState:s_pso_mesh];
        [enc setVertexBuffer:s_buf_hdl_vert[slot] offset:0 atIndex:1];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle
                vertexStart:s_hdl_bg_cnt
                vertexCount:s_hdl_fg_cnt];
    }
}

void ed_gizmo_encode(id<MTLRenderCommandEncoder> enc, uint32_t ring_slot,
                     id<MTLTexture> depth_tex) {
    ed_gizmo_encode_lines(enc, ring_slot, depth_tex);
    ed_gizmo_encode_handles(enc, ring_slot, depth_tex);
}

void ed_gizmo_shutdown(void) {
    s_gpu_ready   = false;
    s_pso_line    = nil;
    s_pso_mesh    = nil;
    s_pso_grid    = nil;
    s_ds_always   = nil;
    s_dummy_depth = nil;
    for (uint32_t i = 0; i < ED_RING_COUNT; ++i) {
        s_buf_dbg_line[i] = nil;
        s_buf_dbg_vert[i] = nil;
        s_buf_grid[i]     = nil;
        s_buf_hdl_line[i] = nil;
        s_buf_hdl_vert[i] = nil;
    }
    s_dev           = nil;
    s_cam_drag_mode = 0u;
    s_pt_active_id  = 0u;
}