/*
 * bow Wave 8 — Metal 3.2 Post-Tonemap Animation Overlay Renderer (ObjC ARC)
 *
 * Exclusively implements ed_rig.h §8 (ed_anim_overlay_*), paired with
 * bow/shaders/ed_anim_overlay.metal inside bow.P8.composite:
 *   - Slices 1..G [0.12, 1.00]: 2-subpass Less/Equal [[invariant]] Fresnel
 *     onion-skin ghosts (past cyan->indigo, future amber->orange, treadmill
 *     unroll, Cycle-Check) + live perceptual Turbo/Viridis Weight-Paint Heatmap
 *     with conformal 3D brush ring & X-mirror ring.
 *   - Slice G+1 [0.10, 0.12]: p95 speed-colored AA 3D motion arcs (soft-occluded
 *     & dashed vs _depthTex) + per-frame spacing ticks & semantic keyframe dots.
 *   - Slice G+2 [0.02, 0.10]: 2-subpass Less/Equal [[invariant]] crisp X-ray
 *     octahedral / tapered-capsule bones + joint spheres (zero self-stacking!)
 *     + optional local bone axes & disconnected parent-link lines.
 *
 * Zero 3-lane structs. Triple-buffered (ED_RING_COUNT = 3), zero GPU stalls.
 */

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include "ed_rig.h"

#include <float.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

/* -------------------------------------------------------------------------- */
/* 1. Private GPU Structs (Exact Match with ed_anim_overlay.metal)            */
/* -------------------------------------------------------------------------- */

typedef struct ED_ALIGN16 EdOvWeightVert { /* 48 B */
    float   pos_w[4];
    float   nrm_drop[4];
    uint8_t joints[4];
    uint8_t weights[4];
    uint32_t pad0;
    uint32_t pad1;
} EdOvWeightVert;

typedef struct ED_ALIGN16 EdOvBoneVert { /* 32 B */
    float pos_t[4];
    float nrm_e[4];
} EdOvBoneVert;

typedef struct ED_ALIGN16 EdOvLineGpu { /* 32 B */
    float a[4]; /* xyz, w = width_pt */
    float b[4]; /* xyz, w = bitcast sRGB 0xAARRGGBB */
} EdOvLineGpu;

typedef struct ED_ALIGN16 EdOvWeightDraw { /* 32 B */
    float    hero_pos_s[4];
    float    yaw_rad;
    uint32_t bone_count;
    uint32_t pad0;
    uint32_t pad1;
} EdOvWeightDraw;

typedef struct ED_ALIGN16 EdOvFragFlags { /* 16 B */
    uint32_t has_depth;
    uint32_t is_capsule;
    uint32_t show_ticks;
    uint32_t pad0;
} EdOvFragFlags;

ED_SA(sizeof(EdOvWeightVert) == 48, "EdOvWeightVert");
ED_SA(sizeof(EdOvBoneVert)   == 32, "EdOvBoneVert");
ED_SA(sizeof(EdOvLineGpu)    == 32, "EdOvLineGpu");
ED_SA(sizeof(EdOvWeightDraw) == 32, "EdOvWeightDraw");
ED_SA(sizeof(EdOvFragFlags)  == 16, "EdOvFragFlags");

#define ED_OV_MAX_LINES (ED_MAX_BONES * 4u + 32u) /* 3 axes + 1 parent link per bone + root glyph */
#define ED_OV_MAX_GHOST_MATS ((ED_MAX_GHOSTS + 1u) * ED_MAX_BONES)

/* -------------------------------------------------------------------------- */
/* 2. Module State                                                            */
/* -------------------------------------------------------------------------- */

typedef struct EdOvSlot {
    id<MTLBuffer>  ghost_mats;  /* float4[3] * ED_OV_MAX_GHOST_MATS */
    id<MTLBuffer>  cur_mats;    /* float4[3] * ED_MAX_BONES */
    id<MTLBuffer>  arc_buf;     /* EdArcSampleGpu[ED_MAX_ARC_SAMPLES] */
    id<MTLBuffer>  bone_buf;    /* EdBoneInstGpu[ED_MAX_BONES] */
    id<MTLBuffer>  line_buf;    /* EdOvLineGpu[ED_OV_MAX_LINES] */
    id<MTLBuffer>  weight_vb;   /* dynamic EdOvWeightVert[] */
    id<MTLBuffer>  weight_ib;   /* dynamic uint16_t[] */
    id<MTLBuffer>  fb_skin_vb;  /* fallback SkinnedVert32C[] when skin_vb == nil */
    uint32_t       weight_vcap;
    uint32_t       weight_icap;
    uint32_t       fb_skin_vcap;

    EdOverlayFrame frame;
    EdGhostInstGpu ghosts[ED_MAX_GHOSTS];
    EdSkinBrushGpu skin_brush;
    EdOvWeightDraw weight_draw;
    uint32_t       ghost_count;
    uint32_t       bone_count;
    uint32_t       arc_count;
    uint32_t       line_count;
    uint32_t       weight_icount;
    uint32_t       weight_vcount;
    uint32_t       fb_skin_vcount;
    bool           weight_active;
    bool           show_ticks;
    bool           is_capsule;
    bool           valid;
} EdOvSlot;

static id<MTLDevice> g_dev = nil;
static id<MTLTexture> g_dummy_depth = nil;

/* PSOs (all BGRA8Unorm_sRGB + Depth32Float, premultiplied alpha) */
static id<MTLRenderPipelineState> g_pso_ghost_pre   = nil;
static id<MTLRenderPipelineState> g_pso_ghost_shade = nil;
static id<MTLRenderPipelineState> g_pso_wt_pre      = nil;
static id<MTLRenderPipelineState> g_pso_wt_shade    = nil;
static id<MTLRenderPipelineState> g_pso_arc_seg     = nil;
static id<MTLRenderPipelineState> g_pso_arc_dot     = nil;
static id<MTLRenderPipelineState> g_pso_bone_pre    = nil;
static id<MTLRenderPipelineState> g_pso_bone_shade  = nil;
static id<MTLRenderPipelineState> g_pso_joint_pre   = nil;
static id<MTLRenderPipelineState> g_pso_joint_shade = nil;
static id<MTLRenderPipelineState> g_pso_line        = nil;

/* Depth-stencil states */
static id<MTLDepthStencilState> g_ds_less_w   = nil;
static id<MTLDepthStencilState> g_ds_equal_nw = nil;
static id<MTLDepthStencilState> g_ds_always   = nil;

/* Static procedural unit meshes */
static id<MTLBuffer> g_oct_vb = nil;
static uint32_t      g_oct_vc = 0u;
static id<MTLBuffer> g_cap_vb = nil;
static uint32_t      g_cap_vc = 0u;
static id<MTLBuffer> g_sph_vb = nil;
static uint32_t      g_sph_vc = 0u;

static EdOvSlot g_slots[ED_RING_COUNT];
static bool     g_inited = false;

/* Optional live preview hooks set by ed_ws_anim.m (same module M6). */
static bool         g_has_pose_override = false;
static EdPoseSample g_pose_override;
static int32_t      g_arc_hov_bone  = -1;
static int32_t      g_arc_hov_frame = -1;

void ed_anim_overlay_set_pose_override(const EdPoseSample *pose_or_null);
void ed_anim_overlay_set_arc_hover(int32_t bone, int32_t frame);

void ed_anim_overlay_set_pose_override(const EdPoseSample *pose_or_null) {
    if (pose_or_null) {
        g_pose_override = *pose_or_null;
        g_has_pose_override = true;
    } else {
        g_has_pose_override = false;
    }
}

void ed_anim_overlay_set_arc_hover(int32_t bone, int32_t frame) {
    g_arc_hov_bone = bone;
    g_arc_hov_frame = frame;
}

/* -------------------------------------------------------------------------- */
/* 3. Small Math & Color Helpers                                              */
/* -------------------------------------------------------------------------- */

static inline float ov_clampf(float v, float lo, float hi) {
    if (!isfinite(v)) return lo;
    return v < lo ? lo : (v > hi ? hi : v);
}

static inline float ov_srgb_to_lin(float c) {
    c = ov_clampf(c, 0.0f, 1.0f);
    return (c <= 0.04045f) ? (c / 12.92f) : powf((c + 0.055f) / 1.055f, 2.4f);
}

static void ov_argb_to_lin4(uint32_t argb, float out[4]) {
    out[0] = ov_srgb_to_lin((float)((argb >> 16u) & 0xFFu) / 255.0f);
    out[1] = ov_srgb_to_lin((float)((argb >>  8u) & 0xFFu) / 255.0f);
    out[2] = ov_srgb_to_lin((float)((argb >>  0u) & 0xFFu) / 255.0f);
    out[3] = (float)((argb >> 24u) & 0xFFu) / 255.0f;
}

static inline float ov_u32_as_f32(uint32_t u) {
    float f;
    memcpy(&f, &u, sizeof(f));
    return f;
}

static inline void ov_mat34_pt(const EdMat34 *m, const float p[4], float out[4]) {
    const float *r = m->r;
    out[0] = r[0] * p[0] + r[1] * p[1] + r[2]  * p[2] + r[3];
    out[1] = r[4] * p[0] + r[5] * p[1] + r[6]  * p[2] + r[7];
    out[2] = r[8] * p[0] + r[9] * p[1] + r[10] * p[2] + r[11];
    out[3] = 1.0f;
}

static inline void ov_model_to_world(const float mp[4], const float hero_pos[4],
                                     float yaw, float out[4]) {
    float sc = (hero_pos[3] > 0.001f && isfinite(hero_pos[3])) ? hero_pos[3] : 1.0f;
    float cy = cosf(yaw), sy = sinf(yaw);
    float x = mp[0] * sc, y = mp[1] * sc, z = mp[2] * sc;
    out[0] = hero_pos[0] + cy * x + sy * z;
    out[1] = hero_pos[1] + y;
    out[2] = hero_pos[2] - sy * x + cy * z;
    out[3] = 1.0f;
}

static void ov_mat34_to_quat(const EdMat34 *m, float yaw, float out_q[4]) {
    /* Extract orthonormalized 3x3 from row-major m, then left-multiply Ry(yaw). */
    const float *r = m->r;
    float c0x = r[0], c0y = r[4], c0z = r[8];
    float c1x = r[1], c1y = r[5], c1z = r[9];
    float l0 = sqrtf(c0x * c0x + c0y * c0y + c0z * c0z);
    if (l0 > 1e-6f) { c0x /= l0; c0y /= l0; c0z /= l0; }
    else { c0x = 1.0f; c0y = 0.0f; c0z = 0.0f; }
    float d01 = c0x * c1x + c0y * c1y + c0z * c1z;
    c1x -= d01 * c0x; c1y -= d01 * c0y; c1z -= d01 * c0z;
    float l1 = sqrtf(c1x * c1x + c1y * c1y + c1z * c1z);
    if (l1 > 1e-6f) { c1x /= l1; c1y /= l1; c1z /= l1; }
    else { c1x = 0.0f; c1y = 1.0f; c1z = 0.0f; }
    float c2x = c0y * c1z - c0z * c1y;
    float c2y = c0z * c1x - c0x * c1z;
    float c2z = c0x * c1y - c0y * c1x;

    float cy = cosf(yaw), sy = sinf(yaw);
    float m00 = cy * c0x + sy * c0z, m01 = cy * c1x + sy * c1z, m02 = cy * c2x + sy * c2z;
    float m10 = c0y,                 m11 = c1y,                 m12 = c2y;
    float m20 = -sy * c0x + cy * c0z, m21 = -sy * c1x + cy * c1z, m22 = -sy * c2x + cy * c2z;

    float tr = m00 + m11 + m22;
    float qx, qy, qz, qw;
    if (tr > 0.0f) {
        float s = sqrtf(tr + 1.0f) * 2.0f;
        qw = 0.25f * s;
        qx = (m21 - m12) / s;
        qy = (m02 - m20) / s;
        qz = (m10 - m01) / s;
    } else if (m00 > m11 && m00 > m22) {
        float s = sqrtf(fmaxf(1.0f + m00 - m11 - m22, 1e-8f)) * 2.0f;
        qw = (m21 - m12) / s;
        qx = 0.25f * s;
        qy = (m01 + m10) / s;
        qz = (m02 + m20) / s;
    } else if (m11 > m22) {
        float s = sqrtf(fmaxf(1.0f + m11 - m00 - m22, 1e-8f)) * 2.0f;
        qw = (m02 - m20) / s;
        qx = (m01 + m10) / s;
        qy = 0.25f * s;
        qz = (m12 + m21) / s;
    } else {
        float s = sqrtf(fmaxf(1.0f + m22 - m00 - m11, 1e-8f)) * 2.0f;
        qw = (m10 - m01) / s;
        qx = (m02 + m20) / s;
        qy = (m12 + m21) / s;
        qz = 0.25f * s;
    }
    float ql = sqrtf(qx * qx + qy * qy + qz * qz + qw * qw);
    if (ql > 1e-8f) { qx /= ql; qy /= ql; qz /= ql; qw /= ql; }
    else { qx = qy = qz = 0.0f; qw = 1.0f; }
    out_q[0] = qx; out_q[1] = qy; out_q[2] = qz; out_q[3] = qw;
}

static void ov_quat_rot(const float q[4], float vx, float vy, float vz, float out[4]) {
    float tx = 2.0f * (q[1] * vz - q[2] * vy);
    float ty = 2.0f * (q[2] * vx - q[0] * vz);
    float tz = 2.0f * (q[0] * vy - q[1] * vx);
    out[0] = vx + q[3] * tx + (q[1] * tz - q[2] * ty);
    out[1] = vy + q[3] * ty + (q[2] * tx - q[0] * tz);
    out[2] = vz + q[3] * tz + (q[0] * ty - q[1] * tx);
    out[3] = 0.0f;
}

static void ov_pack_oct_snorm16(float nx, float ny, float nz, int16_t out[2]) {
    float l = fabsf(nx) + fabsf(ny) + fabsf(nz);
    if (l < 1e-8f) { nx = 0.0f; ny = 1.0f; nz = 0.0f; l = 1.0f; }
    float x = nx / l, y = ny / l, z = nz / l;
    if (z < 0.0f) {
        float ox = (1.0f - fabsf(y)) * (x >= 0.0f ? 1.0f : -1.0f);
        float oy = (1.0f - fabsf(x)) * (y >= 0.0f ? 1.0f : -1.0f);
        x = ox; y = oy;
    }
    out[0] = (int16_t)lrintf(ov_clampf(x, -1.0f, 1.0f) * 32767.0f);
    out[1] = (int16_t)lrintf(ov_clampf(y, -1.0f, 1.0f) * 32767.0f);
}

static int ov_cmp_f32(const void *a, const void *b) {
    float fa = *(const float *)a, fb = *(const float *)b;
    return (fa < fb) ? -1 : ((fa > fb) ? 1 : 0);
}

static uint8_t ov_bone_side(const EdBone *b) {
    const char *n = b->name;
    size_t len = strlen(n);
    if (len >= 2u) {
        char c0 = n[len - 2u], c1 = n[len - 1u];
        if ((c0 == '.' || c0 == '_') && (c1 == 'L' || c1 == 'l')) return 1u;
        if ((c0 == '.' || c0 == '_') && (c1 == 'R' || c1 == 'r')) return 2u;
    }
    if (strstr(n, "_FL_") || strstr(n, "_ML_") || strstr(n, "_HL_") || strstr(n, "_L_")) return 1u;
    if (strstr(n, "_FR_") || strstr(n, "_MR_") || strstr(n, "_HR_") || strstr(n, "_R_")) return 2u;
    if (b->head[0] > 0.02f) return 1u;
    if (b->head[0] < -0.02f) return 2u;
    return 0u;
}

/* -------------------------------------------------------------------------- */
/* 4. Procedural Unit Meshes (Octahedron, Tapered Capsule, Joint Sphere)      */
/* -------------------------------------------------------------------------- */

static void ov_push_tri_flat(EdOvBoneVert *dst, uint32_t *cnt,
                             float ax, float ay, float az, float at,
                             float bx, float by, float bz, float bt,
                             float cx, float cy, float cz, float ct) {
    float e1x = bx - ax, e1y = by - ay, e1z = bz - az;
    float e2x = cx - ax, e2y = cy - ay, e2z = cz - az;
    float nx = e1y * e2z - e1z * e2y;
    float ny = e1z * e2x - e1x * e2z;
    float nz = e1x * e2y - e1y * e2x;
    float nl = sqrtf(nx * nx + ny * ny + nz * nz);
    if (nl > 1e-8f) { nx /= nl; ny /= nl; nz /= nl; }
    else { nx = 0.0f; ny = 1.0f; nz = 0.0f; }
    /* Ensure outward normal relative to bone center (0, 0.25, 0). */
    float mx = (ax + bx + cx) / 3.0f;
    float my = (ay + by + cy) / 3.0f - 0.25f;
    float mz = (az + bz + cz) / 3.0f;
    if (nx * mx + ny * my + nz * mz < 0.0f) {
        nx = -nx; ny = -ny; nz = -nz;
        float tx = bx, ty = by, tz = bz, tt = bt;
        bx = cx; by = cy; bz = cz; bt = ct;
        cx = tx; cy = ty; cz = tz; ct = tt;
    }
    uint32_t i = *cnt;
    dst[i + 0u] = (EdOvBoneVert){ {ax, ay, az, at}, {nx, ny, nz, 1.0f} };
    dst[i + 1u] = (EdOvBoneVert){ {bx, by, bz, bt}, {nx, ny, nz, 1.0f} };
    dst[i + 2u] = (EdOvBoneVert){ {cx, cy, cz, ct}, {nx, ny, nz, 1.0f} };
    *cnt = i + 3u;
}

static bool ov_build_unit_meshes(id<MTLDevice> dev) {
    /* 1. Octahedral bone: 8 crisp flat-shaded faces, equator at y = 0.20. */
    {
        EdOvBoneVert v[24];
        uint32_t c = 0u;
        const float ey = 0.20f;
        const float ex[4] = { 1.0f, 0.0f, -1.0f,  0.0f };
        const float ez[4] = { 0.0f, 1.0f,  0.0f, -1.0f };
        for (int k = 0; k < 4; ++k) {
            int kn = (k + 1) & 3;
            /* Lower pyramid (head -> equator) */
            ov_push_tri_flat(v, &c,
                             0.0f, 0.0f, 0.0f, 0.0f,
                             ex[k], ey, ez[k], ey,
                             ex[kn], ey, ez[kn], ey);
            /* Upper pyramid (equator -> tail) */
            ov_push_tri_flat(v, &c,
                             ex[k], ey, ez[k], ey,
                             0.0f, 1.0f, 0.0f, 1.0f,
                             ex[kn], ey, ez[kn], ey);
        }
        g_oct_vb = [dev newBufferWithBytes:v length:sizeof(v)
                                   options:MTLResourceStorageModeShared];
        g_oct_vc = c;
        if (!g_oct_vb) return false;
    }

    /* 2. Tapered capsule: 12 segs, 4 head-cap rings + shaft + 4 tail-cap rings. */
    {
        enum { SEGS = 12, H_RINGS = 4, TOT_RINGS = H_RINGS * 2 + 2 };
        /* Each ring stores (u_along, y_cap, r_xz, ny, nr). */
        float ru[TOT_RINGS], ry[TOT_RINGS], rr[TOT_RINGS];
        for (int i = 0; i <= H_RINGS; ++i) {
            float phi = -0.5f * (float)M_PI + ((float)i / (float)H_RINGS) * (0.5f * (float)M_PI);
            ru[i] = 0.0f;
            ry[i] = sinf(phi);
            rr[i] = cosf(phi);
        }
        for (int i = 0; i <= H_RINGS; ++i) {
            float phi = ((float)i / (float)H_RINGS) * (0.5f * (float)M_PI);
            int idx = H_RINGS + 1 + i;
            ru[idx] = 1.0f;
            ry[idx] = sinf(phi);
            rr[idx] = cosf(phi);
        }
        uint32_t max_v = (uint32_t)(TOT_RINGS - 1) * (uint32_t)SEGS * 6u;
        EdOvBoneVert *v = (EdOvBoneVert *)malloc((size_t)max_v * sizeof(EdOvBoneVert));
        if (!v) return false;
        uint32_t c = 0u;
        for (int r = 0; r < TOT_RINGS - 1; ++r) {
            for (int s = 0; s < SEGS; ++s) {
                int sn = (s + 1) % SEGS;
                float a0 = ((float)s / (float)SEGS) * (2.0f * (float)M_PI);
                float a1 = ((float)sn / (float)SEGS) * (2.0f * (float)M_PI);
                float c0 = cosf(a0), s0 = sinf(a0);
                float c1 = cosf(a1), s1 = sinf(a1);
                EdOvBoneVert p00 = { {rr[r]*c0, ry[r], rr[r]*s0, ru[r]}, {rr[r]*c0, ry[r], rr[r]*s0, 0.0f} };
                EdOvBoneVert p10 = { {rr[r]*c1, ry[r], rr[r]*s1, ru[r]}, {rr[r]*c1, ry[r], rr[r]*s1, 0.0f} };
                EdOvBoneVert p01 = { {rr[r+1]*c0, ry[r+1], rr[r+1]*s0, ru[r+1]}, {rr[r+1]*c0, ry[r+1], rr[r+1]*s0, 0.0f} };
                EdOvBoneVert p11 = { {rr[r+1]*c1, ry[r+1], rr[r+1]*s1, ru[r+1]}, {rr[r+1]*c1, ry[r+1], rr[r+1]*s1, 0.0f} };
                v[c++] = p00; v[c++] = p01; v[c++] = p11;
                v[c++] = p00; v[c++] = p11; v[c++] = p10;
            }
        }
        g_cap_vb = [dev newBufferWithBytes:v length:(size_t)c * sizeof(EdOvBoneVert)
                                   options:MTLResourceStorageModeShared];
        g_cap_vc = c;
        free(v);
        if (!g_cap_vb) return false;
    }

    /* 3. Joint UV sphere: 12 x 8. */
    {
        enum { SEGS = 12, STACKS = 8 };
        uint32_t max_v = (uint32_t)STACKS * (uint32_t)SEGS * 6u;
        EdOvBoneVert *v = (EdOvBoneVert *)malloc((size_t)max_v * sizeof(EdOvBoneVert));
        if (!v) return false;
        uint32_t c = 0u;
        for (int r = 0; r < STACKS; ++r) {
            float p0 = -0.5f * (float)M_PI + ((float)r / (float)STACKS) * (float)M_PI;
            float p1 = -0.5f * (float)M_PI + ((float)(r + 1) / (float)STACKS) * (float)M_PI;
            float y0 = sinf(p0), r0 = cosf(p0);
            float y1 = sinf(p1), r1 = cosf(p1);
            for (int s = 0; s < SEGS; ++s) {
                int sn = (s + 1) % SEGS;
                float a0 = ((float)s / (float)SEGS) * (2.0f * (float)M_PI);
                float a1 = ((float)sn / (float)SEGS) * (2.0f * (float)M_PI);
                float c0 = cosf(a0), s0 = sinf(a0);
                float c1 = cosf(a1), s1 = sinf(a1);
                EdOvBoneVert q00 = { {r0*c0, y0, r0*s0, 0.0f}, {r0*c0, y0, r0*s0, 0.0f} };
                EdOvBoneVert q10 = { {r0*c1, y0, r0*s1, 0.0f}, {r0*c1, y0, r0*s1, 0.0f} };
                EdOvBoneVert q01 = { {r1*c0, y1, r1*s0, 0.0f}, {r1*c0, y1, r1*s0, 0.0f} };
                EdOvBoneVert q11 = { {r1*c1, y1, r1*s1, 0.0f}, {r1*c1, y1, r1*s1, 0.0f} };
                v[c++] = q00; v[c++] = q01; v[c++] = q11;
                v[c++] = q00; v[c++] = q11; v[c++] = q10;
            }
        }
        g_sph_vb = [dev newBufferWithBytes:v length:(size_t)c * sizeof(EdOvBoneVert)
                                   options:MTLResourceStorageModeShared];
        g_sph_vc = c;
        free(v);
        if (!g_sph_vb) return false;
    }
    return true;
}

/* -------------------------------------------------------------------------- */
/* 5. Init & Shutdown                                                         */
/* -------------------------------------------------------------------------- */

static id<MTLRenderPipelineState> ov_make_pso(id<MTLDevice> dev, id<MTLLibrary> lib,
                                              NSString *label, NSString *vs_name,
                                              NSString *fs_name_or_nil, bool color_write) {
    id<MTLFunction> vs = [lib newFunctionWithName:vs_name];
    if (!vs) {
        NSLog(@"[ed_anim_overlay] missing VS %@", vs_name);
        return nil;
    }
    id<MTLFunction> fs = nil;
    if (fs_name_or_nil) {
        fs = [lib newFunctionWithName:fs_name_or_nil];
        if (!fs) {
            NSLog(@"[ed_anim_overlay] missing FS %@", fs_name_or_nil);
            return nil;
        }
    }
    MTLRenderPipelineDescriptor *d = [[MTLRenderPipelineDescriptor alloc] init];
    d.label = label;
    d.vertexFunction = vs;
    d.fragmentFunction = fs;
    d.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
    MTLRenderPipelineColorAttachmentDescriptor *ca = d.colorAttachments[0];
    ca.pixelFormat = MTLPixelFormatBGRA8Unorm_sRGB;
    if (!color_write) {
        ca.writeMask = MTLColorWriteMaskNone;
        ca.blendingEnabled = NO;
    } else {
        ca.writeMask = MTLColorWriteMaskAll;
        ca.blendingEnabled = YES;
        ca.rgbBlendOperation = MTLBlendOperationAdd;
        ca.alphaBlendOperation = MTLBlendOperationAdd;
        ca.sourceRGBBlendFactor = MTLBlendFactorOne;
        ca.destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        ca.sourceAlphaBlendFactor = MTLBlendFactorOne;
        ca.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    }
    NSError *err = nil;
    id<MTLRenderPipelineState> pso = [dev newRenderPipelineStateWithDescriptor:d error:&err];
    if (!pso) {
        NSLog(@"[ed_anim_overlay] PSO %@ failed: %@", label, err);
    }
    return pso;
}

bool ed_anim_overlay_init(id<MTLDevice> dev, id<MTLLibrary> lib) {
    if (g_inited) ed_anim_overlay_shutdown();
    if (!dev || !lib) return false;
    g_dev = dev;

    g_pso_ghost_pre   = ov_make_pso(dev, lib, @"ed.ov.ghost.pre",   @"ed_ov_ghost_vs",   nil, false);
    g_pso_ghost_shade = ov_make_pso(dev, lib, @"ed.ov.ghost.shade", @"ed_ov_ghost_vs",   @"ed_ov_ghost_fs", true);
    g_pso_wt_pre      = ov_make_pso(dev, lib, @"ed.ov.wt.pre",      @"ed_ov_weight_vs",  nil, false);
    g_pso_wt_shade    = ov_make_pso(dev, lib, @"ed.ov.wt.shade",    @"ed_ov_weight_vs",  @"ed_ov_weight_fs", true);
    g_pso_arc_seg     = ov_make_pso(dev, lib, @"ed.ov.arc.seg",     @"ed_ov_arc_seg_vs", @"ed_ov_arc_seg_fs", true);
    g_pso_arc_dot     = ov_make_pso(dev, lib, @"ed.ov.arc.dot",     @"ed_ov_arc_dot_vs", @"ed_ov_arc_dot_fs", true);
    g_pso_bone_pre    = ov_make_pso(dev, lib, @"ed.ov.bone.pre",    @"ed_ov_bone_vs",    nil, false);
    g_pso_bone_shade  = ov_make_pso(dev, lib, @"ed.ov.bone.shade",  @"ed_ov_bone_vs",    @"ed_ov_bone_fs", true);
    g_pso_joint_pre   = ov_make_pso(dev, lib, @"ed.ov.joint.pre",   @"ed_ov_joint_vs",   nil, false);
    g_pso_joint_shade = ov_make_pso(dev, lib, @"ed.ov.joint.shade", @"ed_ov_joint_vs",   @"ed_ov_bone_fs", true);
    g_pso_line        = ov_make_pso(dev, lib, @"ed.ov.line",        @"ed_ov_line_vs",    @"ed_ov_line_fs", true);

    if (!g_pso_ghost_pre || !g_pso_ghost_shade || !g_pso_wt_pre || !g_pso_wt_shade ||
        !g_pso_arc_seg || !g_pso_arc_dot || !g_pso_bone_pre || !g_pso_bone_shade ||
        !g_pso_joint_pre || !g_pso_joint_shade || !g_pso_line) {
        ed_anim_overlay_shutdown();
        return false;
    }

    MTLDepthStencilDescriptor *dd = [[MTLDepthStencilDescriptor alloc] init];
    dd.depthCompareFunction = MTLCompareFunctionLess;
    dd.depthWriteEnabled = YES;
    g_ds_less_w = [dev newDepthStencilStateWithDescriptor:dd];

    dd.depthCompareFunction = MTLCompareFunctionEqual;
    dd.depthWriteEnabled = NO;
    g_ds_equal_nw = [dev newDepthStencilStateWithDescriptor:dd];

    dd.depthCompareFunction = MTLCompareFunctionAlways;
    dd.depthWriteEnabled = NO;
    g_ds_always = [dev newDepthStencilStateWithDescriptor:dd];

    MTLTextureDescriptor *td = [MTLTextureDescriptor
        texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
                                     width:1 height:1 mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    g_dummy_depth = [dev newTextureWithDescriptor:td];

    if (!ov_build_unit_meshes(dev)) {
        ed_anim_overlay_shutdown();
        return false;
    }

    MTLResourceOptions ro = MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked;
    for (uint32_t i = 0; i < ED_RING_COUNT; ++i) {
        EdOvSlot *s = &g_slots[i];
        memset(&s->frame, 0, sizeof(s->frame));
        s->ghost_mats = [dev newBufferWithLength:ED_OV_MAX_GHOST_MATS * sizeof(EdMat34) options:ro];
        s->cur_mats   = [dev newBufferWithLength:ED_MAX_BONES * sizeof(EdMat34) options:ro];
        s->arc_buf    = [dev newBufferWithLength:ED_MAX_ARC_SAMPLES * sizeof(EdArcSampleGpu) options:ro];
        s->bone_buf   = [dev newBufferWithLength:ED_MAX_BONES * sizeof(EdBoneInstGpu) options:ro];
        s->line_buf   = [dev newBufferWithLength:ED_OV_MAX_LINES * sizeof(EdOvLineGpu) options:ro];
        if (!s->ghost_mats || !s->cur_mats || !s->arc_buf || !s->bone_buf || !s->line_buf) {
            ed_anim_overlay_shutdown();
            return false;
        }
        s->valid = false;
    }

    g_inited = true;
    return true;
}

void ed_anim_overlay_shutdown(void) {
    for (uint32_t i = 0; i < ED_RING_COUNT; ++i) {
        EdOvSlot *s = &g_slots[i];
        s->ghost_mats = nil; s->cur_mats = nil; s->arc_buf = nil;
        s->bone_buf = nil; s->line_buf = nil;
        s->weight_vb = nil; s->weight_ib = nil; s->fb_skin_vb = nil;
        s->weight_vcap = s->weight_icap = s->fb_skin_vcap = 0u;
        s->valid = false;
    }
    g_oct_vb = nil; g_cap_vb = nil; g_sph_vb = nil;
    g_oct_vc = g_cap_vc = g_sph_vc = 0u;
    g_pso_ghost_pre = nil; g_pso_ghost_shade = nil;
    g_pso_wt_pre = nil; g_pso_wt_shade = nil;
    g_pso_arc_seg = nil; g_pso_arc_dot = nil;
    g_pso_bone_pre = nil; g_pso_bone_shade = nil;
    g_pso_joint_pre = nil; g_pso_joint_shade = nil;
    g_pso_line = nil;
    g_ds_less_w = nil; g_ds_equal_nw = nil; g_ds_always = nil;
    g_dummy_depth = nil;
    g_dev = nil;
    g_has_pose_override = false;
    g_inited = false;
}

/* -------------------------------------------------------------------------- */
/* 6. Per-Frame CPU Update (Ghosts, Heatmap, Motion Arcs, Bones, Lines)       */
/* -------------------------------------------------------------------------- */

static bool ov_frame_has_key(const EdRig *rig, const EdClip *c, uint32_t f, uint32_t mask) {
    if (!c->keys || f >= c->frames) return false;
    uint32_t bc = rig->bone_count;
    for (uint32_t b = 0; b < bc; ++b) {
        if (mask && !(mask & (1u << b))) continue;
        uint8_t fl = c->keys[f * bc + b].flags;
        if (fl & (ED_KF_SPARSE | ED_KF_DIRTY)) return true;
    }
    return false;
}

static bool ov_bone_is_pinned(const EdClip *c, uint32_t b, uint32_t f) {
    for (uint32_t i = 0; i < c->pin_count && i < ED_MAX_PINS; ++i) {
        const EdPinSpan *p = &c->pins[i];
        if ((p->flags & ED_PIN_ACTIVE) && p->bone == b && f >= p->f_start && f <= p->f_end) {
            return true;
        }
    }
    return false;
}

static bool ov_bone_is_ik_end(const EdRig *rig, uint32_t b) {
    for (uint32_t i = 0; i < rig->chain_count && i < ED_MAX_CHAINS; ++i) {
        if (rig->chains[i].ik_mode != 0u && rig->chains[i].end == b) return true;
    }
    return false;
}

static void ov_update_ghosts(EdOvSlot *s, const EdAnimOverlayDesc *desc) {
    s->ghost_count = 0u;
    const EdRig *rig = desc->rig;
    if (desc->onion.mode == ED_ONION_OFF || desc->clip_idx >= BCR_CLIP_COUNT) return;
    const EdClip *c = &rig->clips[desc->clip_idx];
    if (c->frames < 2u || desc->onion.alpha <= 0.005f) return;

    typedef struct { float frame_f; float dt_f; float t01; bool is_past; bool is_cycle; } GReq;
    GReq reqs[ED_MAX_GHOSTS];
    uint32_t rc = 0u;
    const int32_t fc = (int32_t)c->frames;
    const int32_t cur_i = (int32_t)lrintf(desc->frame_f);
    const uint32_t step = desc->onion.step_frames > 0u ? desc->onion.step_frames : 2u;

    if (desc->onion.mode == ED_ONION_CYCLE) {
        reqs[rc++] = (GReq){ 0.0f, 0.0f - desc->frame_f, 0.15f, true, true };
        if (fc > 2) {
            reqs[rc++] = (GReq){ (float)(fc - 1), (float)(fc - 1) - desc->frame_f, 0.15f, false, true };
        }
    } else if (desc->onion.mode == ED_ONION_FRAMES) {
        uint32_t pc = desc->onion.past_count > 8u ? 8u : desc->onion.past_count;
        uint32_t nc = desc->onion.future_count > 8u ? 8u : desc->onion.future_count;
        for (uint32_t k = pc; k >= 1u && rc < ED_MAX_GHOSTS; --k) {
            float dt_f = -(float)(k * step);
            float gf = desc->frame_f + dt_f;
            if (c->loop) {
                gf = fmodf(gf, (float)fc);
                if (gf < 0.0f) gf += (float)fc;
            } else if (gf < 0.0f) {
                continue;
            }
            float t01 = (pc > 1u) ? ((float)(k - 1u) / (float)(pc - 1u)) : 0.0f;
            reqs[rc++] = (GReq){ gf, dt_f, t01, true, false };
        }
        for (uint32_t k = nc; k >= 1u && rc < ED_MAX_GHOSTS; --k) {
            float dt_f = (float)(k * step);
            float gf = desc->frame_f + dt_f;
            if (c->loop) {
                gf = fmodf(gf, (float)fc);
            } else if (gf > (float)(fc - 1)) {
                continue;
            }
            float t01 = (nc > 1u) ? ((float)(k - 1u) / (float)(nc - 1u)) : 0.0f;
            reqs[rc++] = (GReq){ gf, dt_f, t01, false, false };
        }
    } else if (desc->onion.mode == ED_ONION_KEYS) {
        uint32_t pc = desc->onion.past_count > 8u ? 8u : desc->onion.past_count;
        uint32_t nc = desc->onion.future_count > 8u ? 8u : desc->onion.future_count;
        uint32_t found = 0u;
        for (int32_t d = 1; d < fc && found < pc && rc < ED_MAX_GHOSTS; ++d) {
            int32_t fi = cur_i - d;
            if (c->loop) fi = ((fi % fc) + fc) % fc;
            else if (fi < 0) break;
            if (ov_frame_has_key(rig, c, (uint32_t)fi, desc->sel_mask)) {
                float t01 = (pc > 1u) ? ((float)found / (float)(pc - 1u)) : 0.0f;
                reqs[rc++] = (GReq){ (float)fi, -(float)d, t01, true, false };
                ++found;
            }
        }
        found = 0u;
        for (int32_t d = 1; d < fc && found < nc && rc < ED_MAX_GHOSTS; ++d) {
            int32_t fi = cur_i + d;
            if (c->loop) fi %= fc;
            else if (fi >= fc) break;
            if (ov_frame_has_key(rig, c, (uint32_t)fi, desc->sel_mask)) {
                float t01 = (nc > 1u) ? ((float)found / (float)(nc - 1u)) : 0.0f;
                reqs[rc++] = (GReq){ (float)fi, (float)d, t01, false, false };
                ++found;
            }
        }
    }

    /* Sort far -> near (largest |dt_f| first). */
    for (uint32_t i = 1u; i < rc; ++i) {
        GReq ri = reqs[i];
        int32_t j = (int32_t)i - 1;
        while (j >= 0 && fabsf(reqs[j].dt_f) < fabsf(ri.dt_f)) {
            reqs[j + 1] = reqs[j];
            --j;
        }
        reqs[j + 1] = ri;
    }

    float pn[4], pf[4], fn[4], ff[4];
    ov_argb_to_lin4(ED_COL_GHOST_PAST_NEAR, pn);
    ov_argb_to_lin4(ED_COL_GHOST_PAST_FAR,  pf);
    ov_argb_to_lin4(ED_COL_GHOST_FUT_NEAR,  fn);
    ov_argb_to_lin4(ED_COL_GHOST_FUT_FAR,   ff);

    EdMat34 *dst_mats = (EdMat34 *)s->ghost_mats.contents;
    uint32_t bc = rig->bone_count;
    float fps = c->fps > 0.1f ? c->fps : 24.0f;
    float cy = cosf(desc->hero_yaw_rad), sy = sinf(desc->hero_yaw_rad);
    float sc = (desc->hero_pos[3] > 0.001f) ? desc->hero_pos[3] : 1.0f;

    for (uint32_t k = 0; k < rc; ++k) {
        EdPoseSample ps;
        memset(&ps, 0, sizeof(ps));
        ed_rig_eval_pose_at(rig, desc->clip_idx, reqs[k].frame_f, &ps);
        uint32_t off = k * bc;
        memcpy(&dst_mats[off], ps.skin, (size_t)bc * sizeof(EdMat34));

        const float *c0 = reqs[k].is_past ? pn : fn;
        const float *c1 = reqs[k].is_past ? pf : ff;
        float t = ov_clampf(reqs[k].t01, 0.0f, 1.0f);
        float wt = powf(1.0f - 0.62f * t, 1.25f);

        EdGhostInstGpu *gi = &s->ghosts[k];
        gi->tint_a[0] = c0[0] + (c1[0] - c0[0]) * t;
        gi->tint_a[1] = c0[1] + (c1[1] - c0[1]) * t;
        gi->tint_a[2] = c0[2] + (c1[2] - c0[2]) * t;
        gi->tint_a[3] = ov_clampf(wt * desc->onion.alpha, 0.02f, 0.95f);

        float ox = desc->hero_pos[0], oy = desc->hero_pos[1], oz = desc->hero_pos[2];
        if (desc->onion.treadmill_unroll && !reqs[k].is_cycle) {
            float dt_s = reqs[k].dt_f / fps;
            float vx = c->treadmill_vel[0] * dt_s * sc;
            float vy = c->treadmill_vel[1] * dt_s * sc;
            float vz = c->treadmill_vel[2] * dt_s * sc;
            ox += cy * vx + sy * vz;
            oy += vy;
            oz += -sy * vx + cy * vz;
        }
        gi->root_off[0] = ox;
        gi->root_off[1] = oy;
        gi->root_off[2] = oz;
        gi->root_off[3] = sc;
        gi->bat_mat_off = off;
        gi->flags = reqs[k].is_past ? ED_GHOST_F_PAST : ED_GHOST_F_FUTURE;
        if (reqs[k].is_cycle) gi->flags |= ED_GHOST_F_CYCLE;
        gi->yaw_rad = desc->hero_yaw_rad;
        gi->pad0 = 0.0f;
    }
    s->ghost_count = rc;
}

static void ov_update_weight_and_fallback(EdOvSlot *s, const EdAnimOverlayDesc *desc) {
    s->weight_active = false;
    s->weight_icount = 0u;
    s->weight_vcount = 0u;
    s->fb_skin_vcount = 0u;
    s->skin_brush = desc->skin_brush;
    s->weight_draw.hero_pos_s[0] = desc->hero_pos[0];
    s->weight_draw.hero_pos_s[1] = desc->hero_pos[1];
    s->weight_draw.hero_pos_s[2] = desc->hero_pos[2];
    s->weight_draw.hero_pos_s[3] = (desc->hero_pos[3] > 0.001f) ? desc->hero_pos[3] : 1.0f;
    s->weight_draw.yaw_rad = desc->hero_yaw_rad;
    s->weight_draw.bone_count = desc->rig ? desc->rig->bone_count : 0u;
    s->weight_draw.pad0 = s->weight_draw.pad1 = 0u;

    const EdRig *rig = desc->rig;
    if (!rig->lods || !rig->lods[0].verts || !rig->lods[0].indices) return;
    const EdLodMesh *m = &rig->lods[0];
    if (m->vert_count == 0u || m->index_count < 3u) return;

    bool want_wt = (desc->skin_brush.flags & ED_SKIN_BF_ACTIVE) != 0u;
    bool want_fb = (s->ghost_count > 0u);
    if (!want_wt && !want_fb) return;

    MTLResourceOptions ro = MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked;
    if (m->index_count > s->weight_icap || !s->weight_ib) {
        uint32_t ncap = m->index_count + 256u;
        s->weight_ib = [g_dev newBufferWithLength:(size_t)ncap * sizeof(uint16_t) options:ro];
        s->weight_icap = s->weight_ib ? ncap : 0u;
    }
    if (s->weight_ib) {
        memcpy(s->weight_ib.contents, m->indices, (size_t)m->index_count * sizeof(uint16_t));
        s->weight_icount = m->index_count;
    }

    if (want_wt && s->weight_ib) {
        if (m->vert_count > s->weight_vcap || !s->weight_vb) {
            uint32_t ncap = m->vert_count + 256u;
            s->weight_vb = [g_dev newBufferWithLength:(size_t)ncap * sizeof(EdOvWeightVert) options:ro];
            s->weight_vcap = s->weight_vb ? ncap : 0u;
        }
        if (s->weight_vb) {
            EdOvWeightVert *dv = (EdOvWeightVert *)s->weight_vb.contents;
            uint32_t ab = desc->skin_brush.active_bone;
            bool has_dense = (rig->weld && rig->weights_f32 &&
                              rig->weld->v_count == m->vert_count && ab < rig->bone_count);
            for (uint32_t v = 0; v < m->vert_count; ++v) {
                const EdLodVert *sv = &m->verts[v];
                float aw = 0.0f, drop = 0.0f;
                if (has_dense) {
                    uint32_t wid = rig->weld->v_to_w[v];
                    aw = rig->weights_f32[wid * ED_MAX_BONES + ab];
                    if (rig->dropped_w) drop = rig->dropped_w[wid];
                } else {
                    for (int k = 0; k < 4; ++k) {
                        if (sv->joints[k] == ab) aw += (float)sv->weights[k] * (1.0f / 255.0f);
                    }
                }
                dv[v].pos_w[0] = sv->pos_ao[0];
                dv[v].pos_w[1] = sv->pos_ao[1];
                dv[v].pos_w[2] = sv->pos_ao[2];
                dv[v].pos_w[3] = ov_clampf(aw, 0.0f, 1.0f);
                dv[v].nrm_drop[0] = sv->nrm[0];
                dv[v].nrm_drop[1] = sv->nrm[1];
                dv[v].nrm_drop[2] = sv->nrm[2];
                dv[v].nrm_drop[3] = ov_clampf(drop, 0.0f, 1.0f);
                memcpy(dv[v].joints,  sv->joints,  4u);
                memcpy(dv[v].weights, sv->weights, 4u);
                dv[v].pad0 = dv[v].pad1 = 0u;
            }
            s->weight_vcount = m->vert_count;
            s->weight_draw.hero_pos_s[0] = desc->hero_pos[0];
            s->weight_draw.hero_pos_s[1] = desc->hero_pos[1];
            s->weight_draw.hero_pos_s[2] = desc->hero_pos[2];
            s->weight_draw.hero_pos_s[3] = (desc->hero_pos[3] > 0.001f) ? desc->hero_pos[3] : 1.0f;
            s->weight_draw.yaw_rad = desc->hero_yaw_rad;
            s->weight_draw.bone_count = rig->bone_count;
            s->weight_draw.pad0 = s->weight_draw.pad1 = 0u;
            s->weight_active = true;
        }
    }

    if (want_fb && s->weight_ib) {
        if (m->vert_count > s->fb_skin_vcap || !s->fb_skin_vb) {
            uint32_t ncap = m->vert_count + 256u;
            s->fb_skin_vb = [g_dev newBufferWithLength:(size_t)ncap * sizeof(SkinnedVert32C) options:ro];
            s->fb_skin_vcap = s->fb_skin_vb ? ncap : 0u;
        }
        if (s->fb_skin_vb) {
            SkinnedVert32C *dv = (SkinnedVert32C *)s->fb_skin_vb.contents;
            for (uint32_t v = 0; v < m->vert_count; ++v) {
                const EdLodVert *sv = &m->verts[v];
                dv[v].pos_ao[0] = ed_bcr_f32_to_f16_canon(sv->pos_ao[0]);
                dv[v].pos_ao[1] = ed_bcr_f32_to_f16_canon(sv->pos_ao[1]);
                dv[v].pos_ao[2] = ed_bcr_f32_to_f16_canon(sv->pos_ao[2]);
                dv[v].pos_ao[3] = ed_bcr_f32_to_f16_canon(sv->pos_ao[3]);
                ov_pack_oct_snorm16(sv->nrm[0], sv->nrm[1], sv->nrm[2], dv[v].nrm_oct);
                memcpy(dv[v].color_rgba, sv->color_rgba, 4u);
                memcpy(dv[v].joints,     sv->joints,     4u);
                memcpy(dv[v].weights,    sv->weights,    4u);
                memcpy(dv[v].meta,       sv->meta,       4u);
                dv[v].pad = 0u;
            }
            s->fb_skin_vcount = m->vert_count;
        }
    }
}

static void ov_update_arcs(EdOvSlot *s, const EdAnimOverlayDesc *desc, const EdPoseSample *cur_pose) {
    s->arc_count = 0u;
    s->show_ticks = desc->arc.show_ticks;
    const EdRig *rig = desc->rig;
    if (!desc->arc.enabled || desc->arc.bone_mask == 0u || desc->clip_idx >= BCR_CLIP_COUNT) return;
    const EdClip *c = &rig->clips[desc->clip_idx];
    if (c->frames < 2u) return;

    uint32_t bones[ED_MAX_ARC_BONES];
    uint32_t nb = 0u;
    for (uint32_t b = 0; b < rig->bone_count && nb < ED_MAX_ARC_BONES; ++b) {
        if (desc->arc.bone_mask & (1u << b)) bones[nb++] = b;
    }
    if (nb == 0u) return;

    int32_t fc = (int32_t)c->frames;
    int32_t cur_i = (int32_t)lrintf(desc->frame_f);
    int32_t f0 = 0, f1 = c->loop ? fc : (fc - 1);
    if (desc->arc.range_before > 0 || desc->arc.range_after > 0) {
        f0 = cur_i - (desc->arc.range_before > 0 ? desc->arc.range_before : 8);
        f1 = cur_i + (desc->arc.range_after  > 0 ? desc->arc.range_after  : 8);
        if (!c->loop) {
            if (f0 < 0) f0 = 0;
            if (f1 > fc - 1) f1 = fc - 1;
        }
    }
    int32_t span = f1 - f0;
    if (span < 1) return;

    uint32_t sub = ED_ARC_SUBSTEPS;
    uint32_t max_per_bone = ED_MAX_ARC_SAMPLES / nb;
    while (sub > 1u && (uint32_t)span * sub + 1u > max_per_bone) sub >>= 1u;
    uint32_t steps = (uint32_t)span * sub + 1u;
    if (steps > max_per_bone) steps = max_per_bone;
    if (steps < 2u) return;

    EdArcSampleGpu *out = (EdArcSampleGpu *)s->arc_buf.contents;
    float *speeds = (float *)malloc((size_t)steps * sizeof(float));
    float fps = c->fps > 0.1f ? c->fps : 24.0f;
    float dt_step = (1.0f / (float)sub) / fps;
    uint32_t total = 0u;

    /* Current-frame root/parent reference for ROOT_LOCAL / PARENT arc spaces. */
    float cur_root_m[4] = { 0, 0, 0, 1 };
    ov_mat34_pt(&cur_pose->skin[0], rig->bones[0].head, cur_root_m);

    for (uint32_t bi = 0; bi < nb; ++bi) {
        uint32_t b = bones[bi];
        uint32_t base = total;
        int16_t par = rig->bones[b].parent;
        float cur_par_m[4] = { 0, 0, 0, 1 };
        if (par >= 0 && (uint32_t)par < rig->bone_count) {
            ov_mat34_pt(&cur_pose->skin[par], rig->bones[par].head, cur_par_m);
        }

        /* Track bone tail for limbs/feet (more expressive arc), else head. */
        const float *anchor = (rig->bones[b].role == ED_ROLE_FOOT ||
                               rig->bones[b].role == ED_ROLE_TAIL ||
                               rig->bones[b].role == ED_ROLE_WING)
                                  ? rig->bones[b].tail : rig->bones[b].head;

        float accum_len = 0.0f;
        for (uint32_t si = 0; si < steps; ++si) {
            float ff = (float)f0 + (float)si / (float)sub;
            float ef = ff;
            if (c->loop) {
                ef = fmodf(ef, (float)fc);
                if (ef < 0.0f) ef += (float)fc;
            } else {
                ef = ov_clampf(ef, 0.0f, (float)(fc - 1));
            }
            EdPoseSample ps;
            memset(&ps, 0, sizeof(ps));
            ed_rig_eval_pose_at(rig, desc->clip_idx, ef, &ps);

            float mp[4];
            ov_mat34_pt(&ps.skin[b], anchor, mp);
            if (desc->arc.space == ED_ARC_SPACE_ROOT_LOCAL) {
                float rm[4];
                ov_mat34_pt(&ps.skin[0], rig->bones[0].head, rm);
                mp[0] += cur_root_m[0] - rm[0];
                mp[1] += cur_root_m[1] - rm[1];
                mp[2] += cur_root_m[2] - rm[2];
            } else if (desc->arc.space == ED_ARC_SPACE_PARENT &&
                       par >= 0 && (uint32_t)par < rig->bone_count) {
                float pm[4];
                ov_mat34_pt(&ps.skin[par], rig->bones[par].head, pm);
                mp[0] += cur_par_m[0] - pm[0];
                mp[1] += cur_par_m[1] - pm[1];
                mp[2] += cur_par_m[2] - pm[2];
            }

            float wp[4];
            ov_model_to_world(mp, desc->hero_pos, desc->hero_yaw_rad, wp);

            EdArcSampleGpu *as = &out[base + si];
            as->pos_u[0] = wp[0];
            as->pos_u[1] = wp[1];
            as->pos_u[2] = wp[2];
            as->pos_u[3] = 0.0f;
            if (si > 0u) {
                const EdArcSampleGpu *pr = &out[base + si - 1u];
                float dx = wp[0] - pr->pos_u[0];
                float dy = wp[1] - pr->pos_u[1];
                float dz = wp[2] - pr->pos_u[2];
                float dl = sqrtf(dx * dx + dy * dy + dz * dz);
                accum_len += dl;
                float spd = dl / fmaxf(dt_step, 1e-5f);
                as->pos_u[3] = spd;
                if (speeds) speeds[si] = spd;
            } else if (speeds) {
                speeds[0] = 0.0f;
            }
            as->arc_len_m = accum_len;
            as->frame_f   = ef;
            as->bone_idx  = (uint8_t)b;
            as->key_kind  = 0u;
            as->pad0      = 0u;

            uint16_t fl = 0u;
            if ((si % sub) == 0u) {
                fl |= ED_ARC_F_INT_FRAME;
                int32_t fi = (int32_t)lrintf(ef);
                if (fi >= 0 && fi < fc) {
                    if (fi == cur_i) fl |= ED_ARC_F_CUR;
                    if (c->keys) {
                        const EdKeyTrks *kt = &c->keys[(uint32_t)fi * rig->bone_count + b];
                        if (kt->flags & (ED_KF_SPARSE | ED_KF_DIRTY)) {
                            fl |= ED_ARC_F_KEY;
                            as->key_kind = kt->kind;
                            if (kt->flags & ED_KF_SEL) fl |= ED_ARC_F_SEL;
                        }
                    }
                    if ((int32_t)b == g_arc_hov_bone && fi == g_arc_hov_frame) {
                        fl |= ED_ARC_F_HOV;
                    }
                }
            }
            if (si + 1u == steps) fl |= ED_ARC_F_BREAK;
            as->flags = fl;
        }
        out[base].pos_u[3] = out[base + 1u].pos_u[3];
        if (speeds) speeds[0] = out[base].pos_u[3];

        /* Normalize speed to [0, 1] using p95 (or global_max_mps). */
        float vmax = 1.0f;
        if (desc->arc.global_speed_scale && desc->arc.global_max_mps > 0.01f) {
            vmax = desc->arc.global_max_mps;
        } else if (speeds) {
            qsort(speeds, steps, sizeof(float), ov_cmp_f32);
            uint32_t p95 = (uint32_t)((float)(steps - 1u) * 0.95f);
            vmax = fmaxf(speeds[p95], 0.05f);
        }
        float inv_v = 1.0f / vmax;
        for (uint32_t si = 0; si < steps; ++si) {
            out[base + si].pos_u[3] = ov_clampf(out[base + si].pos_u[3] * inv_v, 0.0f, 1.0f);
        }
        total += steps;
    }
    free(speeds);
    s->arc_count = total;
}

void ed_anim_overlay_update(uint32_t ring_slot, const EdOverlayFrame *frame,
                            const EdAnimOverlayDesc *desc) {
    if (!g_inited) return;
    EdOvSlot *s = &g_slots[ring_slot % ED_RING_COUNT];
    s->valid = false;
    s->ghost_count = s->bone_count = s->arc_count = s->line_count = 0u;
    s->weight_active = false;
    if (!frame || !desc || !desc->rig || desc->rig->bone_count == 0u) return;

    const EdRig *rig = desc->rig;
    const uint32_t bc = rig->bone_count > ED_MAX_BONES ? ED_MAX_BONES : rig->bone_count;
    const EdClip *clip = (desc->clip_idx < BCR_CLIP_COUNT) ? &rig->clips[desc->clip_idx] : NULL;
    const uint32_t cur_f = (clip && clip->frames > 0u)
                               ? (uint32_t)ov_clampf(roundf(desc->frame_f), 0.0f, (float)(clip->frames - 1u))
                               : 0u;

    s->frame = *frame;
    s->frame.flags = desc->overlay_flags;
    s->frame.bone_alpha = (desc->bone_alpha > 0.0f) ? desc->bone_alpha : 0.88f;
    s->frame.arc_width_pt = (desc->arc.width_pt > 0.0f) ? desc->arc.width_pt : 2.25f;
    s->frame.params[2] = (desc->onion.fresnel_pow > 0.2f) ? desc->onion.fresnel_pow : 2.2f;
    s->frame.params[3] = desc->onion.alpha;
    s->is_capsule = (desc->overlay_flags & ED_OVF_CAPSULE) != 0u;

    /* Evaluate current pose (or use live bend-test wiggle override). */
    EdPoseSample cur_pose;
    memset(&cur_pose, 0, sizeof(cur_pose));
    if (g_has_pose_override && g_pose_override.bone_count == bc) {
        cur_pose = g_pose_override;
    } else if (clip && clip->frames > 0u) {
        ed_rig_eval_pose_at(rig, desc->clip_idx, desc->frame_f, &cur_pose);
    } else {
        for (uint32_t b = 0; b < bc; ++b) {
            cur_pose.model[b] = rig->bones[b].bind_model;
            cur_pose.skin[b] = (EdMat34){{ 1,0,0,0, 0,1,0,0, 0,0,1,0 }};
        }
        cur_pose.bone_count = bc;
    }
    memcpy(s->cur_mats.contents, cur_pose.skin, (size_t)bc * sizeof(EdMat34));

    /* 1. Onion ghosts + 2. Weight heatmap / fallback VB. */
    ov_update_ghosts(s, desc);
    ov_update_weight_and_fallback(s, desc);

    /* 3. Live speed-colored 3D motion arcs. */
    ov_update_arcs(s, desc, &cur_pose);

    /* 4. X-ray bones + local axes + disconnected parent links. */
    EdBoneInstGpu *db = (EdBoneInstGpu *)s->bone_buf.contents;
    EdOvLineGpu   *dl = (EdOvLineGpu *)s->line_buf.contents;
    uint32_t lc = 0u;
    float sc = (desc->hero_pos[3] > 0.001f) ? desc->hero_pos[3] : 1.0f;
    bool show_axes = (desc->overlay_flags & ED_OVF_SHOW_AXES) != 0u;
    uint32_t vis_mask = (rig->collection_vis_mask != 0u) ? rig->collection_vis_mask : 0xFFu;

    for (uint32_t b = 0; b < bc; ++b) {
        const EdBone *bn = &rig->bones[b];
        float hm[4], tm[4], hw[4], tw[4];
        ov_mat34_pt(&cur_pose.skin[b], bn->head, hm);
        ov_mat34_pt(&cur_pose.skin[b], bn->tail, tm);
        ov_model_to_world(hm, desc->hero_pos, desc->hero_yaw_rad, hw);
        ov_model_to_world(tm, desc->hero_pos, desc->hero_yaw_rad, tw);

        float dx = tw[0] - hw[0], dy = tw[1] - hw[1], dz = tw[2] - hw[2];
        float len = sqrtf(dx * dx + dy * dy + dz * dz);
        float def_r = ov_clampf(len * 0.14f, 0.008f, 0.075f);
        float rh = s->is_capsule
                       ? ((bn->head[3] > 1e-4f) ? bn->head[3] * sc : def_r * 1.15f)
                       : def_r;
        float rt = s->is_capsule
                       ? ((bn->tail[3] > 1e-4f) ? bn->tail[3] * sc : def_r * 0.75f)
                       : def_r * 0.65f;

        uint32_t gf = 0u;
        bool hidden = ((bn->flags & ED_BF_HIDDEN) != 0u) ||
                      ((vis_mask & (1u << (bn->collection & 7u))) == 0u);
        if (hidden) gf |= ED_BONE_GF_HIDDEN;
        if (desc->sel_mask & (1u << b)) gf |= ED_BONE_GF_SEL;
        if ((int32_t)b == desc->active_bone) gf |= (ED_BONE_GF_ACTIVE | ED_BONE_GF_SEL);
        if ((int32_t)b == desc->hover_bone)  gf |= ED_BONE_GF_HOV;
        if (bn->flags & ED_BF_LOCKED) gf |= ED_BONE_GF_LOCKED;
        if (clip && ov_bone_is_pinned(clip, b, cur_f)) gf |= ED_BONE_GF_PINNED;
        if (clip && clip->springs[b].enabled) gf |= ED_BONE_GF_SPRING;
        if (ov_bone_is_ik_end(rig, b)) gf |= ED_BONE_GF_IK_END;
        if (clip && clip->keys &&
            (clip->keys[cur_f * bc + b].flags & (ED_KF_SPARSE | ED_KF_DIRTY))) {
            gf |= ED_BONE_GF_KEYED;
        }

        uint32_t col = ED_COL_BONE_C;
        uint8_t side = ov_bone_side(bn);
        if (side == 1u) col = ED_COL_BONE_L;
        else if (side == 2u) col = ED_COL_BONE_R;
        if (gf & ED_BONE_GF_SPRING) col = ED_COL_BONE_SPRING;
        if (gf & ED_BONE_GF_PINNED) col = ED_COL_BONE_PIN;
        if (gf & ED_BONE_GF_SEL)    col = ED_COL_BONE_SEL;
        if (gf & ED_BONE_GF_HOV)    col = 0xFFFFFFFFu;

        /* Replace the ground-origin root bone's chunky vertical octahedron
         * (0,0,0 -> pelvis) with a sleek, flat ground-origin ring + diamond. */
        bool is_root_name = (strcmp(bn->name, "root") == 0 ||
                             strcmp(bn->name, "Root") == 0 ||
                             strcmp(bn->name, "ROOT") == 0);
        bool is_ground_root = (b == 0u) &&
                              (is_root_name || (bn->parent < 0 && bn->head[1] < 0.05f));

        db[b].head_r[0] = hw[0]; db[b].head_r[1] = hw[1]; db[b].head_r[2] = hw[2]; db[b].head_r[3] = rh;
        db[b].tail_r[0] = tw[0]; db[b].tail_r[1] = tw[1]; db[b].tail_r[2] = tw[2]; db[b].tail_r[3] = rt;
        ov_mat34_to_quat(&cur_pose.model[b], desc->hero_yaw_rad, db[b].rot_q);
        db[b].color_rgba8 = col;
        db[b].flags       = is_ground_root ? (gf | ED_BONE_GF_HIDDEN) : gf;
        db[b].bone_idx    = (uint16_t)b;
        db[b].parent_idx  = (bn->parent >= 0 && (uint32_t)bn->parent < bc)
                                ? (uint16_t)bn->parent : 0xFFFFu;
        db[b].length_m    = len;

        if (!hidden && is_ground_root) {
            bool r_hov = (gf & ED_BONE_GF_HOV) != 0u;
            bool r_sel = (gf & (ED_BONE_GF_SEL | ED_BONE_GF_ACTIVE)) != 0u;
            uint32_t ring_col = r_hov ? 0xE6FFFFFFu
                              : (r_sel ? ((ED_COL_BONE_SEL & 0x00FFFFFFu) | 0xCC000000u)
                                       : 0x66C8D0DCu);
            uint32_t dia_col  = r_hov ? 0xFFFFFFFFu
                              : (r_sel ? ((ED_COL_BONE_SEL & 0x00FFFFFFu) | 0xE6000000u)
                                       : 0x7AD8E0ECu);
            float lw = (r_hov || r_sel) ? 1.8f : 1.25f;
            float gy = hw[1] + 0.004f * sc;
            float rr = ov_clampf(0.18f * sc, 0.05f, 0.65f);
            float cy = cosf(desc->hero_yaw_rad);
            float sy = sinf(desc->hero_yaw_rad);
            const uint32_t segs = 16u;
            const float tau = 6.28318530718f;
            for (uint32_t si = 0u; si < segs && lc < ED_OV_MAX_LINES; ++si) {
                float a0 = tau * ((float)si / (float)segs);
                float a1 = tau * ((float)(si + 1u) / (float)segs);
                dl[lc++] = (EdOvLineGpu){
                    { hw[0] + cosf(a0) * rr, gy, hw[2] + sinf(a0) * rr, lw },
                    { hw[0] + cosf(a1) * rr, gy, hw[2] + sinf(a1) * rr, ov_u32_as_f32(ring_col) }
                };
            }
            /* Inscribed directional diamond (elongated tip along +Z forward). */
            float dr = rr * 0.62f;
            float df = rr * 0.92f;
            float pts[4][2] = {
                {  sy * df,  cy * df },
                {  cy * dr, -sy * dr },
                { -sy * dr, -cy * dr },
                { -cy * dr,  sy * dr }
            };
            for (uint32_t di = 0u; di < 4u && lc < ED_OV_MAX_LINES; ++di) {
                uint32_t dn = (di + 1u) & 3u;
                dl[lc++] = (EdOvLineGpu){
                    { hw[0] + pts[di][0], gy, hw[2] + pts[di][1], lw },
                    { hw[0] + pts[dn][0], gy, hw[2] + pts[dn][1], ov_u32_as_f32(dia_col) }
                };
            }
            /* Tiny origin cross + faint tether to pelvis only when selected/hovered. */
            float cr = rr * 0.22f;
            if (lc + 2u <= ED_OV_MAX_LINES) {
                dl[lc++] = (EdOvLineGpu){
                    { hw[0] - cr, gy, hw[2], 1.1f },
                    { hw[0] + cr, gy, hw[2], ov_u32_as_f32(dia_col) }
                };
                dl[lc++] = (EdOvLineGpu){
                    { hw[0], gy, hw[2] - cr, 1.1f },
                    { hw[0], gy, hw[2] + cr, ov_u32_as_f32(dia_col) }
                };
            }
            if ((r_sel || r_hov) && len > 0.02f && lc < ED_OV_MAX_LINES) {
                uint32_t tcol = (ring_col & 0x00FFFFFFu) | 0x48000000u;
                dl[lc++] = (EdOvLineGpu){
                    { hw[0], gy, hw[2], 1.0f },
                    { tw[0], tw[1], tw[2], ov_u32_as_f32(tcol) }
                };
            }
        }

        if (!hidden && show_axes && lc + 3u <= ED_OV_MAX_LINES) {
            float alen = ov_clampf(len * 0.35f, 0.03f, 0.16f);
            float ax[4], ay[4], az[4];
            ov_quat_rot(db[b].rot_q, alen, 0, 0, ax);
            ov_quat_rot(db[b].rot_q, 0, alen, 0, ay);
            ov_quat_rot(db[b].rot_q, 0, 0, alen, az);
            dl[lc++] = (EdOvLineGpu){ {hw[0], hw[1], hw[2], 1.4f},
                                      {hw[0]+ax[0], hw[1]+ax[1], hw[2]+ax[2], ov_u32_as_f32(ED_COL_AXIS_X)} };
            dl[lc++] = (EdOvLineGpu){ {hw[0], hw[1], hw[2], 1.4f},
                                      {hw[0]+ay[0], hw[1]+ay[1], hw[2]+ay[2], ov_u32_as_f32(ED_COL_AXIS_Y)} };
            dl[lc++] = (EdOvLineGpu){ {hw[0], hw[1], hw[2], 1.4f},
                                      {hw[0]+az[0], hw[1]+az[1], hw[2]+az[2], ov_u32_as_f32(ED_COL_AXIS_Z)} };
        }
    }

    /* Disconnected parent-link lines. */
    for (uint32_t b = 0; b < bc && lc < ED_OV_MAX_LINES; ++b) {
        if (db[b].flags & ED_BONE_GF_HIDDEN) continue;
        uint16_t p = db[b].parent_idx;
        if (p == 0xFFFFu || (db[p].flags & ED_BONE_GF_HIDDEN)) continue;
        float dx = db[b].head_r[0] - db[p].tail_r[0];
        float dy = db[b].head_r[1] - db[p].tail_r[1];
        float dz = db[b].head_r[2] - db[p].tail_r[2];
        if (dx * dx + dy * dy + dz * dz > 0.0004f) {
            dl[lc++] = (EdOvLineGpu){
                { db[p].tail_r[0], db[p].tail_r[1], db[p].tail_r[2], 1.1f },
                { db[b].head_r[0], db[b].head_r[1], db[b].head_r[2], ov_u32_as_f32(0x669AA1B0u) }
            };
        }
    }

    s->bone_count = bc;
    s->line_count = lc;
    s->valid = true;
}

/* -------------------------------------------------------------------------- */
/* 7. Metal Encoding (P8 Slices 1..G+2)                                       */
/* -------------------------------------------------------------------------- */

static inline void ov_set_vp(id<MTLRenderCommandEncoder> enc, const EdOverlayFrame *f,
                             double z0, double z1) {
    double w = f->vp_px[0] > 1.0f ? (double)f->vp_px[0] : 1.0;
    double h = f->vp_px[1] > 1.0f ? (double)f->vp_px[1] : 1.0;
    [enc setViewport:(MTLViewport){ 0.0, 0.0, w, h, z0, z1 }];
}

void ed_anim_overlay_encode_ghosts(id<MTLRenderCommandEncoder> enc, uint32_t ring_slot,
                                   id<MTLBuffer> skin_vb, id<MTLBuffer> skin_ib,
                                   const EnemyMeshSlice *lod0_slice) {
    if (!g_inited || !enc) return;
    const EdOvSlot *s = &g_slots[ring_slot % ED_RING_COUNT];
    if (!s->valid) return;

    bool have_ext = (skin_vb != nil && skin_ib != nil &&
                     lod0_slice != NULL && lod0_slice->indexCount >= 3u);
    bool have_fb  = (s->fb_skin_vb != nil && s->weight_ib != nil &&
                     s->fb_skin_vcount > 0u && s->weight_icount >= 3u);
    uint32_t g_cnt = (have_ext || have_fb) ? s->ghost_count : 0u;
    bool draw_solid_hero = (!s->weight_active && (have_ext || have_fb) && s->cur_mats != nil);
    uint32_t total_slices = g_cnt + ((s->weight_active || draw_solid_hero) ? 1u : 0u);
    if (total_slices == 0u) return;

    double slice_w = (double)ED_P8_GHOST_Z_SPAN / (double)total_slices;
    [enc setCullMode:MTLCullModeNone];

    /* 1. Fresnel onion-skin ghosts (far -> near). */
    if (g_cnt > 0u) {
        id<MTLBuffer> vb = have_ext ? skin_vb : s->fb_skin_vb;
        id<MTLBuffer> ib = have_ext ? skin_ib : s->weight_ib;
        NSUInteger idx_cnt = have_ext ? lod0_slice->indexCount : s->weight_icount;
        NSUInteger idx_off = have_ext ? ((NSUInteger)lod0_slice->indexOffset * sizeof(uint16_t)) : 0u;
        NSInteger  base_v  = have_ext ? (NSInteger)lod0_slice->baseVertex : 0;
        uint32_t   bc      = s->bone_count;

        [enc setVertexBytes:&s->frame length:sizeof(EdOverlayFrame) atIndex:0];
        [enc setVertexBuffer:vb offset:0 atIndex:1];
        [enc setVertexBuffer:s->ghost_mats offset:0 atIndex:2];
        [enc setVertexBytes:&bc length:sizeof(uint32_t) atIndex:4];
        [enc setFragmentBytes:&s->frame length:sizeof(EdOverlayFrame) atIndex:0];

        for (uint32_t k = 0; k < g_cnt; ++k) {
            double z1 = 1.0 - (double)k * slice_w;
            double z0 = z1 - slice_w;
            if (z0 < (double)ED_P8_GHOST_Z_BASE) z0 = (double)ED_P8_GHOST_Z_BASE;
            ov_set_vp(enc, &s->frame, z0, z1);
            [enc setVertexBytes:&s->ghosts[k] length:sizeof(EdGhostInstGpu) atIndex:3];

            /* Subpass A: depth prepass (Less, write YES, color None). */
            [enc setRenderPipelineState:g_pso_ghost_pre];
            [enc setDepthStencilState:g_ds_less_w];
            [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                            indexCount:idx_cnt
                             indexType:MTLIndexTypeUInt16
                           indexBuffer:ib
                     indexBufferOffset:idx_off
                         instanceCount:1
                            baseVertex:base_v
                          baseInstance:0];

            /* Subpass B: Fresnel shade (Equal, write NO, [[invariant]]). */
            [enc setRenderPipelineState:g_pso_ghost_shade];
            [enc setDepthStencilState:g_ds_equal_nw];
            [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                            indexCount:idx_cnt
                             indexType:MTLIndexTypeUInt16
                           indexBuffer:ib
                     indexBufferOffset:idx_off
                         instanceCount:1
                            baseVertex:base_v
                          baseInstance:0];
        }
    }

    /* 1b. Live-skinned solid 3-point-lit hero creature (Pose / Bind lenses). */
    if (draw_solid_hero) {
        id<MTLBuffer> vb = have_ext ? skin_vb : s->fb_skin_vb;
        id<MTLBuffer> ib = have_ext ? skin_ib : s->weight_ib;
        NSUInteger idx_cnt = have_ext ? lod0_slice->indexCount : s->weight_icount;
        NSUInteger idx_off = have_ext ? ((NSUInteger)lod0_slice->indexOffset * sizeof(uint16_t)) : 0u;
        NSInteger  base_v  = have_ext ? (NSInteger)lod0_slice->baseVertex : 0;
        uint32_t   bc      = s->bone_count;

        EdGhostInstGpu hero;
        memset(&hero, 0, sizeof(hero));
        hero.tint_a[0] = hero.tint_a[1] = hero.tint_a[2] = hero.tint_a[3] = 1.0f;
        hero.root_off[0] = s->weight_draw.hero_pos_s[0];
        hero.root_off[1] = s->weight_draw.hero_pos_s[1];
        hero.root_off[2] = s->weight_draw.hero_pos_s[2];
        hero.root_off[3] = s->weight_draw.hero_pos_s[3];
        hero.bat_mat_off = 0u;
        hero.flags = (1u << 7u);
        hero.yaw_rad = s->weight_draw.yaw_rad;

        double z0 = (double)ED_P8_GHOST_Z_BASE;
        double z1 = z0 + slice_w;
        ov_set_vp(enc, &s->frame, z0, z1);
        [enc setVertexBytes:&s->frame length:sizeof(EdOverlayFrame) atIndex:0];
        [enc setVertexBuffer:vb offset:0 atIndex:1];
        [enc setVertexBuffer:s->cur_mats offset:0 atIndex:2];
        [enc setVertexBytes:&hero length:sizeof(EdGhostInstGpu) atIndex:3];
        [enc setVertexBytes:&bc length:sizeof(uint32_t) atIndex:4];
        [enc setFragmentBytes:&s->frame length:sizeof(EdOverlayFrame) atIndex:0];

        [enc setRenderPipelineState:g_pso_ghost_pre];
        [enc setDepthStencilState:g_ds_less_w];
        [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                        indexCount:idx_cnt
                         indexType:MTLIndexTypeUInt16
                       indexBuffer:ib
                 indexBufferOffset:idx_off
                     instanceCount:1
                        baseVertex:base_v
                      baseInstance:0];

        [enc setRenderPipelineState:g_pso_ghost_shade];
        [enc setDepthStencilState:g_ds_equal_nw];
        [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                        indexCount:idx_cnt
                         indexType:MTLIndexTypeUInt16
                       indexBuffer:ib
                 indexBufferOffset:idx_off
                     instanceCount:1
                        baseVertex:base_v
                      baseInstance:0];
    }

    /* 2. Live Weight-Paint Heatmap + Conformal 3D Brush & X-Mirror Rings. */
    if (s->weight_active && s->weight_vb && s->weight_ib && s->weight_icount >= 3u) {
        double z0 = (double)ED_P8_GHOST_Z_BASE;
        double z1 = z0 + slice_w;
        ov_set_vp(enc, &s->frame, z0, z1);

        [enc setVertexBytes:&s->frame length:sizeof(EdOverlayFrame) atIndex:0];
        [enc setVertexBuffer:s->weight_vb offset:0 atIndex:1];
        [enc setVertexBuffer:s->cur_mats offset:0 atIndex:2];
        [enc setVertexBytes:&s->weight_draw length:sizeof(EdOvWeightDraw) atIndex:3];
        [enc setVertexBytes:&s->skin_brush length:sizeof(EdSkinBrushGpu) atIndex:4];
        [enc setFragmentBytes:&s->frame length:sizeof(EdOverlayFrame) atIndex:0];
        [enc setFragmentBytes:&s->skin_brush length:sizeof(EdSkinBrushGpu) atIndex:1];

        [enc setRenderPipelineState:g_pso_wt_pre];
        [enc setDepthStencilState:g_ds_less_w];
        [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                        indexCount:s->weight_icount
                         indexType:MTLIndexTypeUInt16
                       indexBuffer:s->weight_ib
                 indexBufferOffset:0];

        [enc setRenderPipelineState:g_pso_wt_shade];
        [enc setDepthStencilState:g_ds_equal_nw];
        [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                        indexCount:s->weight_icount
                         indexType:MTLIndexTypeUInt16
                       indexBuffer:s->weight_ib
                 indexBufferOffset:0];
    }

    ov_set_vp(enc, &s->frame, 0.0, 1.0);
    [enc setDepthStencilState:g_ds_always];
}

void ed_anim_overlay_encode_arcs(id<MTLRenderCommandEncoder> enc, uint32_t ring_slot,
                                 id<MTLTexture> depth_tex) {
    if (!g_inited || !enc) return;
    const EdOvSlot *s = &g_slots[ring_slot % ED_RING_COUNT];
    if (!s->valid || s->arc_count < 2u) return;

    EdOvFragFlags ff = {
        .has_depth  = (depth_tex != nil) ? 1u : 0u,
        .is_capsule = 0u,
        .show_ticks = s->show_ticks ? 1u : 0u,
        .pad0       = 0u,
    };
    id<MTLTexture> dt = depth_tex ? depth_tex : g_dummy_depth;

    ov_set_vp(enc, &s->frame, (double)ED_P8_ARC_Z0, (double)ED_P8_ARC_Z1);
    [enc setCullMode:MTLCullModeNone];
    [enc setDepthStencilState:g_ds_always];

    /* Ribbon segments */
    [enc setRenderPipelineState:g_pso_arc_seg];
    [enc setVertexBytes:&s->frame length:sizeof(EdOverlayFrame) atIndex:0];
    [enc setVertexBuffer:s->arc_buf offset:0 atIndex:1];
    [enc setFragmentBytes:&s->frame length:sizeof(EdOverlayFrame) atIndex:0];
    [enc setFragmentBytes:&ff length:sizeof(ff) atIndex:1];
    [enc setFragmentTexture:dt atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip
            vertexStart:0 vertexCount:4 instanceCount:(s->arc_count - 1u)];

    /* Spacing ticks & semantic keyframe dots */
    [enc setRenderPipelineState:g_pso_arc_dot];
    [enc setVertexBytes:&ff length:sizeof(ff) atIndex:2];
    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip
            vertexStart:0 vertexCount:4 instanceCount:s->arc_count];

    ov_set_vp(enc, &s->frame, 0.0, 1.0);
}

void ed_anim_overlay_encode_bones(id<MTLRenderCommandEncoder> enc, uint32_t ring_slot,
                                  id<MTLTexture> depth_tex) {
    if (!g_inited || !enc) return;
    const EdOvSlot *s = &g_slots[ring_slot % ED_RING_COUNT];
    if (!s->valid || s->bone_count == 0u) return;

    EdOvFragFlags ff = {
        .has_depth  = (depth_tex != nil) ? 1u : 0u,
        .is_capsule = s->is_capsule ? 1u : 0u,
        .show_ticks = 0u,
        .pad0       = 0u,
    };
    id<MTLTexture> dt = depth_tex ? depth_tex : g_dummy_depth;
    id<MTLBuffer> bvb = s->is_capsule ? g_cap_vb : g_oct_vb;
    uint32_t      bvc = s->is_capsule ? g_cap_vc : g_oct_vc;

    ov_set_vp(enc, &s->frame, (double)ED_P8_BONE_Z0, (double)ED_P8_BONE_Z1);
    [enc setCullMode:MTLCullModeNone];
    [enc setVertexBytes:&s->frame length:sizeof(EdOverlayFrame) atIndex:0];
    [enc setVertexBuffer:s->bone_buf offset:0 atIndex:2];
    [enc setVertexBytes:&ff length:sizeof(ff) atIndex:3];

    /* Subpass A: combined depth prepass for ALL bones + joint spheres (no self-stacking!). */
    [enc setDepthStencilState:g_ds_less_w];
    [enc setRenderPipelineState:g_pso_bone_pre];
    [enc setVertexBuffer:bvb offset:0 atIndex:1];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle
            vertexStart:0 vertexCount:bvc instanceCount:s->bone_count];

    [enc setRenderPipelineState:g_pso_joint_pre];
    [enc setVertexBuffer:g_sph_vb offset:0 atIndex:1];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle
            vertexStart:0 vertexCount:g_sph_vc instanceCount:(s->bone_count * 2u)];

    /* Subpass B: shade only exact frontmost fragments (Equal, write NO). */
    [enc setDepthStencilState:g_ds_equal_nw];
    [enc setFragmentBytes:&s->frame length:sizeof(EdOverlayFrame) atIndex:0];
    [enc setFragmentBytes:&ff length:sizeof(ff) atIndex:1];
    [enc setFragmentTexture:dt atIndex:0];

    [enc setRenderPipelineState:g_pso_bone_shade];
    [enc setVertexBuffer:bvb offset:0 atIndex:1];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle
            vertexStart:0 vertexCount:bvc instanceCount:s->bone_count];

    [enc setRenderPipelineState:g_pso_joint_shade];
    [enc setVertexBuffer:g_sph_vb offset:0 atIndex:1];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle
            vertexStart:0 vertexCount:g_sph_vc instanceCount:(s->bone_count * 2u)];

    /* Optional local bone axes & disconnected parent links. */
    if (s->line_count > 0u) {
        [enc setDepthStencilState:g_ds_always];
        [enc setRenderPipelineState:g_pso_line];
        [enc setVertexBuffer:s->line_buf offset:0 atIndex:1];
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip
                vertexStart:0 vertexCount:4 instanceCount:s->line_count];
    }

    ov_set_vp(enc, &s->frame, 0.0, 1.0);
    [enc setDepthStencilState:g_ds_always];
}