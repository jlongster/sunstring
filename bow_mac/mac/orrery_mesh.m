#if !__has_feature(objc_arc)
#error "bow_mac/mac/orrery_mesh.m requires ARC: compile with -fobjc-arc"
#endif

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "orrery_mesh.h"

#define OM_PI  3.14159265358979323846f
#define OM_TAU 6.28318530717958647692f

/* ============================================================================
 * Small Vector & Deterministic RNG Helpers (RH, +Y up, CCW front faces)
 * ============================================================================ */

typedef struct { float x, y, z; } OmV3;

static inline OmV3 om_v3(float x, float y, float z) {
    return (OmV3){ x, y, z };
}
static inline OmV3 om_add(OmV3 a, OmV3 b) {
    return om_v3(a.x + b.x, a.y + b.y, a.z + b.z);
}
static inline OmV3 om_sub(OmV3 a, OmV3 b) {
    return om_v3(a.x - b.x, a.y - b.y, a.z - b.z);
}
static inline OmV3 om_mul(OmV3 a, float s) {
    return om_v3(a.x * s, a.y * s, a.z * s);
}
static inline float om_dot(OmV3 a, OmV3 b) {
    return a.x * b.x + a.y * b.y + a.z * b.z;
}
static inline OmV3 om_cross(OmV3 a, OmV3 b) {
    return om_v3(a.y * b.z - a.z * b.y,
                 a.z * b.x - a.x * b.z,
                 a.x * b.y - a.y * b.x);
}
static inline float om_len(OmV3 a) {
    return sqrtf(om_dot(a, a));
}
static inline OmV3 om_norm(OmV3 a) {
    float l = om_len(a);
    return (l > 1e-8f) ? om_mul(a, 1.0f / l) : om_v3(0.0f, 1.0f, 0.0f);
}
static inline float om_clamp01(float x) {
    return x < 0.0f ? 0.0f : (x > 1.0f ? 1.0f : x);
}
static inline uint32_t om_u8(float x) {
    return (uint32_t)(om_clamp01(x) * 255.0f + 0.5f);
}
static inline bool om_finite3(OmV3 a) {
    return isfinite(a.x) && isfinite(a.y) && isfinite(a.z);
}

static inline OmV3 om_rot_x(OmV3 p, float a) {
    float c = cosf(a), s = sinf(a);
    return om_v3(p.x, p.y * c - p.z * s, p.y * s + p.z * c);
}
static inline OmV3 om_rot_y(OmV3 p, float a) {
    float c = cosf(a), s = sinf(a);
    return om_v3(p.x * c + p.z * s, p.y, -p.x * s + p.z * c);
}
static inline OmV3 om_rot_z(OmV3 p, float a) {
    float c = cosf(a), s = sinf(a);
    return om_v3(p.x * c - p.y * s, p.x * s + p.y * c, p.z);
}

static uint32_t om_rng_u32(uint32_t *state) {
    uint32_t s = *state * 747796405u + 2891336453u;
    *state = s;
    uint32_t w = ((s >> ((s >> 28u) + 4u)) ^ s) * 277803737u;
    return (w >> 22u) ^ w;
}
static float om_rng_f01(uint32_t *state) {
    return (float)(om_rng_u32(state) >> 8u) * (1.0f / 16777216.0f);
}
static float om_rng_range(uint32_t *state, float lo, float hi) {
    return lo + (hi - lo) * om_rng_f01(state);
}

/* ============================================================================
 * Growable Shared Vertex / Index Builder (slice-local uint32_t indices)
 * ============================================================================ */

typedef struct {
    VfxMeshVert *verts;
    uint32_t     vlen, vcap;
    uint32_t    *idxs;
    uint32_t     ilen, icap;
    uint32_t     slice_vbase;
    uint32_t     slice_ibase;
    bool         oom;
} OmBuilder;

static void om_free(OmBuilder *b) {
    free(b->verts);
    free(b->idxs);
    b->verts = NULL;
    b->idxs = NULL;
    b->vlen = b->vcap = b->ilen = b->icap = 0u;
}

static void om_begin_slice(OmBuilder *b) {
    b->slice_vbase = b->vlen;
    b->slice_ibase = b->ilen;
}

static VfxMeshSlice om_end_slice(const OmBuilder *b) {
    VfxMeshSlice s;
    s.indexOffset = b->slice_ibase;
    s.indexCount  = b->ilen - b->slice_ibase;
    s.baseVertex  = b->slice_vbase;
    s.vertexCount = b->vlen - b->slice_vbase;
    return s;
}

/* Returns slice-local vertex index. */
static uint32_t om_push_vert(OmBuilder *b, OmV3 p, OmV3 n, float ao,
                             uint32_t mat, uint32_t part, float u, float v) {
    if (b->oom) return 0u;
    if (b->vlen == b->vcap) {
        uint32_t nc = b->vcap ? b->vcap * 2u : 1024u;
        VfxMeshVert *nv = (VfxMeshVert *)realloc(b->verts, (size_t)nc * sizeof(VfxMeshVert));
        if (!nv) { b->oom = true; return 0u; }
        b->verts = nv;
        b->vcap = nc;
    }
    OmV3 nn = om_norm(n);
    VfxMeshVert mv;
    mv.px = p.x; mv.py = p.y; mv.pz = p.z;
    mv.ao = om_clamp01(ao);
    mv.nx = nn.x; mv.ny = nn.y; mv.nz = nn.z;
    mv.mat_part = vfx_pack_vert_mat_part(mat, part, om_u8(u), om_u8(v));
    uint32_t local = b->vlen - b->slice_vbase;
    b->verts[b->vlen++] = mv;
    return local;
}

static void om_push_idx3(OmBuilder *b, uint32_t i0, uint32_t i1, uint32_t i2) {
    if (b->oom) return;
    if (b->ilen + 3u > b->icap) {
        uint32_t nc = b->icap ? b->icap * 2u : 2048u;
        while (nc < b->ilen + 3u) nc *= 2u;
        uint32_t *ni = (uint32_t *)realloc(b->idxs, (size_t)nc * sizeof(uint32_t));
        if (!ni) { b->oom = true; return; }
        b->idxs = ni;
        b->icap = nc;
    }
    b->idxs[b->ilen++] = i0;
    b->idxs[b->ilen++] = i1;
    b->idxs[b->ilen++] = i2;
}

/* Emits a flat-shaded CCW triangle oriented so its geometric normal aligns with `outward`.
 * Silently skips degenerate triangles (area2 <= 1e-9). */
static void om_flat_tri(OmBuilder *b, OmV3 p0, OmV3 p1, OmV3 p2, OmV3 outward,
                        float ao0, float ao1, float ao2,
                        uint32_t mat, uint32_t part,
                        float u0, float v0, float u1, float v1, float u2, float v2) {
    OmV3 cr = om_cross(om_sub(p1, p0), om_sub(p2, p0));
    float l = om_len(cr);
    if (!(l > 1e-7f)) return;
    if (om_dot(cr, outward) < 0.0f) {
        OmV3 tp = p1; p1 = p2; p2 = tp;
        float ta = ao1; ao1 = ao2; ao2 = ta;
        float tu = u1; u1 = u2; u2 = tu;
        float tv = v1; v1 = v2; v2 = tv;
        cr = om_mul(cr, -1.0f);
    }
    OmV3 n = om_mul(cr, 1.0f / l);
    uint32_t i0 = om_push_vert(b, p0, n, ao0, mat, part, u0, v0);
    uint32_t i1 = om_push_vert(b, p1, n, ao1, mat, part, u1, v1);
    uint32_t i2 = om_push_vert(b, p2, n, ao2, mat, part, u2, v2);
    om_push_idx3(b, i0, i1, i2);
}

/* Emits a quad (p0, p1, p2, p3) with smooth per-vertex normals, enforcing CCW against `outward`. */
static void om_smooth_quad(OmBuilder *b,
                           OmV3 p0, OmV3 p1, OmV3 p2, OmV3 p3,
                           OmV3 n0, OmV3 n1, OmV3 n2, OmV3 n3,
                           float ao0, float ao1, float ao2, float ao3,
                           uint32_t mat, uint32_t part,
                           float u0, float v0, float u1, float v1,
                           float u2, float v2, float u3, float v3,
                           OmV3 outward) {
    OmV3 c0 = om_cross(om_sub(p1, p0), om_sub(p2, p0));
    OmV3 c1 = om_cross(om_sub(p2, p0), om_sub(p3, p0));
    if (om_len(c0) <= 1e-7f && om_len(c1) <= 1e-7f) return;
    uint32_t i0 = om_push_vert(b, p0, n0, ao0, mat, part, u0, v0);
    uint32_t i1 = om_push_vert(b, p1, n1, ao1, mat, part, u1, v1);
    uint32_t i2 = om_push_vert(b, p2, n2, ao2, mat, part, u2, v2);
    uint32_t i3 = om_push_vert(b, p3, n3, ao3, mat, part, u3, v3);
    if (om_len(c0) > 1e-7f) {
        if (om_dot(c0, outward) >= 0.0f) om_push_idx3(b, i0, i1, i2);
        else                             om_push_idx3(b, i0, i2, i1);
    }
    if (om_len(c1) > 1e-7f) {
        if (om_dot(c1, outward) >= 0.0f) om_push_idx3(b, i0, i2, i3);
        else                             om_push_idx3(b, i0, i3, i2);
    }
}

/* Emits a flat-shaded quad as two CCW triangles. */
static void om_flat_quad(OmBuilder *b, OmV3 p0, OmV3 p1, OmV3 p2, OmV3 p3,
                         OmV3 outward, float ao, uint32_t mat, uint32_t part) {
    om_flat_tri(b, p0, p1, p2, outward, ao, ao, ao, mat, part, 0.0f, 0.0f, 1.0f, 0.0f, 1.0f, 1.0f);
    om_flat_tri(b, p0, p2, p3, outward, ao, ao, ao, mat, part, 0.0f, 0.0f, 1.0f, 1.0f, 0.0f, 1.0f);
}

/* Centers a point array at its centroid and scales so max |p| == 1.0f. */
static void om_center_normalize(OmV3 *pts, uint32_t count) {
    if (count == 0u) return;
    OmV3 c = om_v3(0.0f, 0.0f, 0.0f);
    for (uint32_t i = 0u; i < count; ++i) c = om_add(c, pts[i]);
    c = om_mul(c, 1.0f / (float)count);
    float max_r = 0.0f;
    for (uint32_t i = 0u; i < count; ++i) {
        pts[i] = om_sub(pts[i], c);
        float r = om_len(pts[i]);
        if (r > max_r) max_r = r;
    }
    if (max_r > 1e-6f) {
        float inv = 1.0f / max_r;
        for (uint32_t i = 0u; i < count; ++i) pts[i] = om_mul(pts[i], inv);
    }
}

/* ============================================================================
 * 1. Helion Orrery Fractured Gimbal Rings (R = 6.5, 4.9, 3.4 m)
 * ============================================================================ */

typedef struct {
    float    dr;  /* normalized radial offset in [-1, 1] */
    float    dy;  /* normalized vertical offset in [-1, 1] */
    uint32_t mat; /* material of edge starting at this vertex -> next */
    float    ao;  /* baked AO of edge */
} OmProfPt;

/* 14-edge symmetric beveled cross-section (CCW in (e_r, e_y), star-shaped around (0,0)).
 * Features recessed outer glowing rune seam, hammered-gold lips & 45-deg chamfered bevels,
 * broad obsidian faces, and an inner equatorial glowing rune seam. */
static const OmProfPt kRingProfile[14] = {
    {  0.86f, -0.12f, VFX_VERT_MAT_RUNE,     0.96f }, /*  0 ->  1: outer recessed rune seam */
    {  0.86f,  0.12f, VFX_VERT_MAT_GOLD,     0.72f }, /*  1 ->  2: upper rune lip */
    {  1.00f,  0.19f, VFX_VERT_MAT_OBSIDIAN, 0.90f }, /*  2 ->  3: outer upper obsidian band */
    {  1.00f,  0.70f, VFX_VERT_MAT_GOLD,     0.98f }, /*  3 ->  4: top-outer gold bevel */
    {  0.58f,  1.00f, VFX_VERT_MAT_OBSIDIAN, 0.92f }, /*  4 ->  5: top obsidian flat */
    { -0.58f,  1.00f, VFX_VERT_MAT_GOLD,     0.96f }, /*  5 ->  6: top-inner gold bevel */
    { -1.00f,  0.70f, VFX_VERT_MAT_OBSIDIAN, 0.78f }, /*  6 ->  7: inner upper obsidian band */
    { -1.00f,  0.14f, VFX_VERT_MAT_RUNE,     0.95f }, /*  7 ->  8: inner glowing rune seam */
    { -1.00f, -0.14f, VFX_VERT_MAT_OBSIDIAN, 0.78f }, /*  8 ->  9: inner lower obsidian band */
    { -1.00f, -0.70f, VFX_VERT_MAT_GOLD,     0.96f }, /*  9 -> 10: bottom-inner gold bevel */
    { -0.58f, -1.00f, VFX_VERT_MAT_OBSIDIAN, 0.88f }, /* 10 -> 11: bottom obsidian flat */
    {  0.58f, -1.00f, VFX_VERT_MAT_GOLD,     0.98f }, /* 11 -> 12: bottom-outer gold bevel */
    {  1.00f, -0.70f, VFX_VERT_MAT_OBSIDIAN, 0.90f }, /* 12 -> 13: outer lower obsidian band */
    {  1.00f, -0.19f, VFX_VERT_MAT_GOLD,     0.72f }, /* 13 ->  0: lower rune lip */
};

static inline OmV3 om_ring_pt(float radius, float theta, float dr, float y) {
    float r = radius + dr;
    return om_v3(r * cosf(theta), y, r * sinf(theta));
}

/* Small tapered gold astrolabe degree-tick crest protruding from the outer ring rim. */
static void om_add_ring_crest(OmBuilder *b, float radius, float theta,
                              float hw, float hh, float len_r, float half_ang,
                              uint32_t part) {
    float r0 = radius + hw * 0.94f;
    float r1 = radius + hw + len_r;
    float y0 = hh * 0.62f;
    float y1 = hh * 0.24f;
    float a0 = half_ang;
    float a1 = half_ang * 0.42f;

    OmV3 b0 = om_v3(r0 * cosf(theta - a0), -y0, r0 * sinf(theta - a0));
    OmV3 b1 = om_v3(r0 * cosf(theta + a0), -y0, r0 * sinf(theta + a0));
    OmV3 b2 = om_v3(r0 * cosf(theta + a0),  y0, r0 * sinf(theta + a0));
    OmV3 b3 = om_v3(r0 * cosf(theta - a0),  y0, r0 * sinf(theta - a0));

    OmV3 t0 = om_v3(r1 * cosf(theta - a1), -y1, r1 * sinf(theta - a1));
    OmV3 t1 = om_v3(r1 * cosf(theta + a1), -y1, r1 * sinf(theta + a1));
    OmV3 t2 = om_v3(r1 * cosf(theta + a1),  y1, r1 * sinf(theta + a1));
    OmV3 t3 = om_v3(r1 * cosf(theta - a1),  y1, r1 * sinf(theta - a1));

    OmV3 er = om_v3(cosf(theta), 0.0f, sinf(theta));
    OmV3 et = om_v3(-sinf(theta), 0.0f, cosf(theta));
    OmV3 ey = om_v3(0.0f, 1.0f, 0.0f);

    om_flat_quad(b, t0, t1, t2, t3, er,               1.00f, VFX_VERT_MAT_GOLD, part);
    om_flat_quad(b, b3, b2, t2, t3, ey,               0.95f, VFX_VERT_MAT_GOLD, part);
    om_flat_quad(b, b0, t0, t1, b1, om_mul(ey, -1.f), 0.88f, VFX_VERT_MAT_GOLD, part);
    om_flat_quad(b, b1, t1, t2, b2, et,               0.92f, VFX_VERT_MAT_GOLD, part);
    om_flat_quad(b, b0, b3, t3, t0, om_mul(et, -1.f), 0.92f, VFX_VERT_MAT_GOLD, part);
}

static VfxMeshSlice om_build_ring(OmBuilder *b, float radius, float hw, float hh,
                                  uint32_t arc_count, const float *arc_starts,
                                  const float *arc_spans, uint32_t steps_per_arc,
                                  uint32_t crests_per_arc, uint32_t seed) {
    enum { NP = 14 };
    om_begin_slice(b);
    uint32_t rng = seed;

    for (uint32_t a = 0u; a < arc_count; ++a) {
        float t_start = arc_starts[a];
        float t_span  = arc_spans[a];
        float dt      = t_span / (float)steps_per_arc;
        float max_jit = fminf(dt * 0.28f, 0.032f);

        /* Deterministic jagged fracture offsets at both arc ends (clamped < dt/3). */
        float jit_s[NP], jit_e[NP];
        float tilt_s = om_rng_range(&rng, -max_jit * 0.6f, max_jit * 0.6f);
        float tilt_e = om_rng_range(&rng, -max_jit * 0.6f, max_jit * 0.6f);
        for (uint32_t k = 0u; k < NP; ++k) {
            jit_s[k] = tilt_s * kRingProfile[k].dy + om_rng_range(&rng, -max_jit * 0.4f, max_jit * 0.4f);
            jit_e[k] = tilt_e * kRingProfile[k].dy + om_rng_range(&rng, -max_jit * 0.4f, max_jit * 0.4f);
        }

        /* Sweep sculpted 14-edge profile along the arc. */
        for (uint32_t s = 0u; s < steps_per_arc; ++s) {
            float u0 = (float)s / (float)steps_per_arc;
            float u1 = (float)(s + 1u) / (float)steps_per_arc;
            float tb0 = t_start + (float)s * dt;
            float tb1 = t_start + (float)(s + 1u) * dt;
            float tm  = 0.5f * (tb0 + tb1);
            OmV3 er_m = om_v3(cosf(tm), 0.0f, sinf(tm));

            for (uint32_t k = 0u; k < NP; ++k) {
                uint32_t kn = (k + 1u) % NP;
                float dr0 = kRingProfile[k].dr * hw;
                float y0  = kRingProfile[k].dy * hh;
                float dr1 = kRingProfile[kn].dr * hw;
                float y1  = kRingProfile[kn].dy * hh;

                float t00 = tb0 + ((s == 0u) ? jit_s[k] : 0.0f);
                float t01 = tb0 + ((s == 0u) ? jit_s[kn] : 0.0f);
                float t10 = tb1 + ((s + 1u == steps_per_arc) ? jit_e[k] : 0.0f);
                float t11 = tb1 + ((s + 1u == steps_per_arc) ? jit_e[kn] : 0.0f);

                OmV3 p00 = om_ring_pt(radius, t00, dr0, y0);
                OmV3 p01 = om_ring_pt(radius, t01, dr1, y1);
                OmV3 p11 = om_ring_pt(radius, t11, dr1, y1);
                OmV3 p10 = om_ring_pt(radius, t10, dr0, y0);

                /* Outward 2D normal of CCW edge (dr0,y0)->(dr1,y1) is (dy, -dr). */
                float edr = dr1 - dr0;
                float edy = y1 - y0;
                float el  = sqrtf(edr * edr + edy * edy);
                float nr  = (el > 1e-7f) ? (edy / el) : 1.0f;
                float ny  = (el > 1e-7f) ? (-edr / el) : 0.0f;

                OmV3 n0 = om_v3(nr * cosf(tb0), ny, nr * sinf(tb0));
                OmV3 n1 = om_v3(nr * cosf(tb1), ny, nr * sinf(tb1));
                OmV3 out_n = om_add(om_mul(er_m, nr), om_v3(0.0f, ny, 0.0f));

                float ao = kRingProfile[k].ao;
                uint32_t mat = kRingProfile[k].mat;
                float vk0 = (float)k / (float)NP;
                float vk1 = (float)(k + 1u) / (float)NP;

                om_smooth_quad(b, p00, p01, p11, p10,
                               n0, n0, n1, n1,
                               ao, ao, ao, ao,
                               mat, a,
                               u0, vk0, u0, vk1, u1, vk1, u1, vk0,
                               out_n);
            }
        }

        /* Fractured end-caps (start faces -e_t, end faces +e_t) with glowing rune core hint. */
        OmV3 c_start = om_ring_pt(radius, t_start + max_jit * 0.25f, 0.0f, 0.0f);
        OmV3 c_end   = om_ring_pt(radius, t_start + t_span - max_jit * 0.25f, 0.0f, 0.0f);
        OmV3 out_s   = om_v3(sinf(t_start), 0.0f, -cosf(t_start));
        OmV3 out_e   = om_v3(-sinf(t_start + t_span), 0.0f, cosf(t_start + t_span));

        for (uint32_t k = 0u; k < NP; ++k) {
            uint32_t kn = (k + 1u) % NP;
            float dr0 = kRingProfile[k].dr * hw;
            float y0  = kRingProfile[k].dy * hh;
            float dr1 = kRingProfile[kn].dr * hw;
            float y1  = kRingProfile[kn].dy * hh;

            uint32_t cap_mat = (k == 0u || k == 7u) ? VFX_VERT_MAT_RUNE : VFX_VERT_MAT_OBSIDIAN;
            OmV3 s0 = om_ring_pt(radius, t_start + jit_s[k], dr0, y0);
            OmV3 s1 = om_ring_pt(radius, t_start + jit_s[kn], dr1, y1);
            om_flat_tri(b, c_start, s1, s0, out_s, 0.55f, 0.85f, 0.85f, cap_mat, a,
                        0.5f, 0.5f, 0.5f + 0.5f * kRingProfile[kn].dr, 0.5f + 0.5f * kRingProfile[kn].dy,
                        0.5f + 0.5f * kRingProfile[k].dr,  0.5f + 0.5f * kRingProfile[k].dy);

            OmV3 e0 = om_ring_pt(radius, t_start + t_span + jit_e[k], dr0, y0);
            OmV3 e1 = om_ring_pt(radius, t_start + t_span + jit_e[kn], dr1, y1);
            om_flat_tri(b, c_end, e0, e1, out_e, 0.55f, 0.85f, 0.85f, cap_mat, a,
                        0.5f, 0.5f, 0.5f + 0.5f * kRingProfile[k].dr,  0.5f + 0.5f * kRingProfile[k].dy,
                        0.5f + 0.5f * kRingProfile[kn].dr, 0.5f + 0.5f * kRingProfile[kn].dy);
        }

        /* Sculpted gold astrolabe degree-tick crests spaced cleanly away from fracture gaps. */
        for (uint32_t c = 0u; c < crests_per_arc; ++c) {
            float frac = ((float)c + 0.5f) / (float)crests_per_arc;
            float tc = t_start + t_span * (0.14f + 0.72f * frac);
            float len_r = hw * ((c & 1u) ? 0.65f : 1.05f);
            float half_ang = (hw * 0.42f) / radius;
            om_add_ring_crest(b, radius, tc, hw, hh, len_r, half_ang, a);
        }
    }

    return om_end_slice(b);
}

/* ============================================================================
 * 2. 24 Asymmetric Faceted Orbiting Shards (part = 0..23)
 *    Placed in Orrery-local orbit space (r in [4.0, 7.6] m) so rotating around
 *    the Orrery origin by per-part angular velocity orbits them naturally.
 * ============================================================================ */

static VfxMeshSlice om_build_shards(OmBuilder *b) {
    om_begin_slice(b);
    uint32_t rng = 0x51A7D024u;

    for (uint32_t i = 0u; i < 24u; ++i) {
        /* 5-sided asymmetric bipyramid with skewed waist: 5 + 10 + 5 = 20 tris/shard (480 total). */
        float sx = om_rng_range(&rng, 0.20f, 0.42f);
        float sy = om_rng_range(&rng, 0.52f, 1.05f);
        float sz = om_rng_range(&rng, 0.16f, 0.34f);

        OmV3 top = om_v3(om_rng_range(&rng, -0.15f, 0.15f) * sx,
                         sy,
                         om_rng_range(&rng, -0.15f, 0.15f) * sz);
        OmV3 bot = om_v3(om_rng_range(&rng, -0.18f, 0.18f) * sx,
                         -sy * om_rng_range(&rng, 0.65f, 0.95f),
                         om_rng_range(&rng, -0.18f, 0.18f) * sz);
        OmV3 hi[5], lo[5];
        for (uint32_t k = 0u; k < 5u; ++k) {
            float a0 = (float)k * (OM_TAU / 5.0f) + om_rng_range(&rng, -0.16f, 0.16f);
            float a1 = a0 + 0.22f + om_rng_range(&rng, -0.12f, 0.12f);
            float r0 = om_rng_range(&rng, 0.72f, 1.18f);
            float r1 = om_rng_range(&rng, 0.62f, 1.08f);
            hi[k] = om_v3(cosf(a0) * sx * r0, sy * om_rng_range(&rng, 0.12f, 0.34f), sinf(a0) * sz * r0);
            lo[k] = om_v3(cosf(a1) * sx * r1, -sy * om_rng_range(&rng, 0.10f, 0.30f), sinf(a1) * sz * r1);
        }

        /* Local tumble orientation + golden-angle orbital placement around the 3 rings. */
        float rx = om_rng_range(&rng, -0.9f, 0.9f);
        float ry = om_rng_range(&rng, 0.0f, OM_TAU);
        float rz = om_rng_range(&rng, -0.9f, 0.9f);

        float orb_ang = (float)i * 2.39996323f + om_rng_range(&rng, -0.15f, 0.15f);
        float orb_r   = 4.0f + (float)(i % 3u) * 1.45f + om_rng_range(&rng, -0.35f, 0.65f);
        float orb_y   = om_rng_range(&rng, -1.85f, 1.85f);
        OmV3  center  = om_v3(cosf(orb_ang) * orb_r, orb_y, sinf(orb_ang) * orb_r);

        #define XF(p) om_add(center, om_rot_y(om_rot_z(om_rot_x((p), rx), rz), ry))
        OmV3 wtop = XF(top);
        OmV3 wbot = XF(bot);
        OmV3 whi[5], wlo[5];
        for (uint32_t k = 0u; k < 5u; ++k) {
            whi[k] = XF(hi[k]);
            wlo[k] = XF(lo[k]);
        }
        #undef XF

        for (uint32_t k = 0u; k < 5u; ++k) {
            uint32_t kn = (k + 1u) % 5u;
            uint32_t m_top = (k == 0u) ? VFX_VERT_MAT_GOLD : VFX_VERT_MAT_OBSIDIAN;
            uint32_t m_mid = (k == 2u && (i % 3u == 0u)) ? VFX_VERT_MAT_RUNE : VFX_VERT_MAT_OBSIDIAN;
            uint32_t m_bot = (k == 3u) ? VFX_VERT_MAT_GOLD : VFX_VERT_MAT_OBSIDIAN;

            OmV3 o_top = om_sub(om_mul(om_add(om_add(wtop, whi[k]), whi[kn]), 1.0f / 3.0f), center);
            OmV3 o_m0  = om_sub(om_mul(om_add(om_add(whi[k], wlo[k]), wlo[kn]), 1.0f / 3.0f), center);
            OmV3 o_m1  = om_sub(om_mul(om_add(om_add(whi[k], wlo[kn]), whi[kn]), 1.0f / 3.0f), center);
            OmV3 o_bot = om_sub(om_mul(om_add(om_add(wbot, wlo[kn]), wlo[k]), 1.0f / 3.0f), center);

            om_flat_tri(b, wtop, whi[k], whi[kn], o_top, 1.0f, 0.88f, 0.88f, m_top, i,
                        0.5f, 1.0f, 0.0f, 0.65f, 1.0f, 0.65f);
            om_flat_tri(b, whi[k], wlo[k], wlo[kn], o_m0, 0.88f, 0.78f, 0.78f, m_mid, i,
                        0.0f, 0.65f, 0.0f, 0.35f, 1.0f, 0.35f);
            om_flat_tri(b, whi[k], wlo[kn], whi[kn], o_m1, 0.88f, 0.78f, 0.88f, m_mid, i,
                        0.0f, 0.65f, 1.0f, 0.35f, 1.0f, 0.65f);
            om_flat_tri(b, wbot, wlo[kn], wlo[k], o_bot, 0.95f, 0.78f, 0.78f, m_bot, i,
                        0.5f, 0.0f, 1.0f, 0.35f, 0.0f, 0.35f);
        }
    }

    return om_end_slice(b);
}

/* ============================================================================
 * 3. Two Sleek Polar Spires (part = 0: +Y north, part = 1: -Y south)
 * ============================================================================ */

static VfxMeshSlice om_build_spires(OmBuilder *b) {
    om_begin_slice(b);

    /* 8-sided tapered obelisk-needle with flared gold collar & glowing rune throat.
     * Hovers cleanly outside the core at |y| in [3.85, 9.60] m. */
    static const float    kY[8]   = { 3.85f, 4.45f, 4.85f, 5.10f, 5.45f, 6.25f, 7.90f, 9.60f };
    static const float    kR[8]   = { 0.00f, 0.34f, 0.52f, 0.30f, 0.44f, 0.28f, 0.12f, 0.00f };
    static const uint32_t kMat[7] = {
        VFX_VERT_MAT_GOLD,     /* inner tip pointing at core */
        VFX_VERT_MAT_OBSIDIAN, /* lower flare */
        VFX_VERT_MAT_RUNE,     /* recessed glowing throat */
        VFX_VERT_MAT_GOLD,     /* upper collar */
        VFX_VERT_MAT_OBSIDIAN, /* main shaft lower */
        VFX_VERT_MAT_OBSIDIAN, /* main shaft upper */
        VFX_VERT_MAT_GOLD,     /* outer finial needle */
    };
    static const float    kAo[7]  = { 0.98f, 0.88f, 0.96f, 0.95f, 0.90f, 0.94f, 1.00f };
    enum { NSIDES = 8 };

    for (uint32_t pole = 0u; pole < 2u; ++pole) {
        float sgn = (pole == 0u) ? 1.0f : -1.0f;
        for (uint32_t seg = 0u; seg < 7u; ++seg) {
            float y0 = kY[seg] * sgn;
            float y1 = kY[seg + 1u] * sgn;
            float r0 = kR[seg];
            float r1 = kR[seg + 1u];
            uint32_t mat = kMat[seg];
            float ao = kAo[seg];
            float v0 = (float)seg / 7.0f;
            float v1 = (float)(seg + 1u) / 7.0f;

            for (uint32_t k = 0u; k < NSIDES; ++k) {
                uint32_t kn = (k + 1u) % NSIDES;
                /* Alternate slight fluting for crisp specular facets. */
                float f0 = (k & 1u) ? 0.84f : 1.0f;
                float f1 = (kn & 1u) ? 0.84f : 1.0f;
                float a0 = (float)k * (OM_TAU / (float)NSIDES);
                float a1 = (float)kn * (OM_TAU / (float)NSIDES);
                float am = 0.5f * (a0 + a1);
                if (kn == 0u) am = a0 + 0.5f * (OM_TAU / (float)NSIDES);
                OmV3 out_dir = om_v3(cosf(am), 0.15f * sgn * ((r0 > r1) ? 1.0f : -1.0f), sinf(am));
                float u0 = (float)k / (float)NSIDES;
                float u1 = (float)(k + 1u) / (float)NSIDES;

                if (r0 <= 1e-6f) {
                    OmV3 tip = om_v3(0.0f, y0, 0.0f);
                    OmV3 q0  = om_v3(cosf(a0) * r1 * f0, y1, sinf(a0) * r1 * f0);
                    OmV3 q1  = om_v3(cosf(a1) * r1 * f1, y1, sinf(a1) * r1 * f1);
                    om_flat_tri(b, tip, q0, q1, out_dir, 1.0f, ao, ao, mat, pole,
                                0.5f, v0, u0, v1, u1, v1);
                } else if (r1 <= 1e-6f) {
                    OmV3 p0  = om_v3(cosf(a0) * r0 * f0, y0, sinf(a0) * r0 * f0);
                    OmV3 p1  = om_v3(cosf(a1) * r0 * f1, y0, sinf(a1) * r0 * f1);
                    OmV3 tip = om_v3(0.0f, y1, 0.0f);
                    om_flat_tri(b, p0, p1, tip, out_dir, ao, ao, 1.0f, mat, pole,
                                u0, v0, u1, v0, 0.5f, v1);
                } else {
                    OmV3 p0 = om_v3(cosf(a0) * r0 * f0, y0, sinf(a0) * r0 * f0);
                    OmV3 p1 = om_v3(cosf(a1) * r0 * f1, y0, sinf(a1) * r0 * f1);
                    OmV3 q1 = om_v3(cosf(a1) * r1 * f1, y1, sinf(a1) * r1 * f1);
                    OmV3 q0 = om_v3(cosf(a0) * r1 * f0, y1, sinf(a0) * r1 * f0);
                    om_flat_tri(b, p0, p1, q1, out_dir, ao, ao, ao, mat, pole, u0, v0, u1, v0, u1, v1);
                    om_flat_tri(b, p0, q1, q0, out_dir, ao, ao, ao, mat, pole, u0, v0, u1, v1, u0, v1);
                }
            }
        }
    }

    return om_end_slice(b);
}

/* ============================================================================
 * 4. Smooth UV Sphere (pole triangle fans -> zero degenerate triangles)
 * ============================================================================ */

static VfxMeshSlice om_build_sphere(OmBuilder *b, float radius, uint32_t lon, uint32_t lat,
                                    uint32_t mat) {
    om_begin_slice(b);
    /* North pole (y = +R) at local index 0; interior rings r = 1..lat-1; south pole last. */
    uint32_t north = om_push_vert(b, om_v3(0.0f, radius, 0.0f), om_v3(0.0f, 1.0f, 0.0f),
                                  1.0f, mat, 0u, 0.5f, 0.0f);
    uint32_t ring_stride = lon + 1u;
    uint32_t ring_base = 1u;

    for (uint32_t r = 1u; r < lat; ++r) {
        float vf  = (float)r / (float)lat;
        float phi = vf * OM_PI;
        float sp  = sinf(phi);
        float cp  = cosf(phi);
        for (uint32_t s = 0u; s <= lon; ++s) {
            float uf = (float)s / (float)lon;
            float th = (s == lon) ? 0.0f : (uf * OM_TAU);
            OmV3 n = om_v3(sp * cosf(th), cp, sp * sinf(th));
            om_push_vert(b, om_mul(n, radius), n, 1.0f, mat, 0u, uf, vf);
        }
    }

    uint32_t south = om_push_vert(b, om_v3(0.0f, -radius, 0.0f), om_v3(0.0f, -1.0f, 0.0f),
                                  1.0f, mat, 0u, 0.5f, 1.0f);

    /* North cap: (north, s+1, s) is CCW when viewed from outside (+Y) because
     * theta increases from +X toward +Z (clockwise from above). */
    for (uint32_t s = 0u; s < lon; ++s) {
        uint32_t i0 = ring_base + s;
        uint32_t i1 = ring_base + s + 1u;
        om_push_idx3(b, north, i1, i0);
    }

    /* Interior quad strips */
    for (uint32_t r = 0u; r + 2u < lat; ++r) {
        uint32_t row0 = ring_base + r * ring_stride;
        uint32_t row1 = row0 + ring_stride;
        for (uint32_t s = 0u; s < lon; ++s) {
            uint32_t a = row0 + s;
            uint32_t c = row0 + s + 1u;
            uint32_t d = row1 + s;
            uint32_t e = row1 + s + 1u;
            om_push_idx3(b, a, c, e);
            om_push_idx3(b, a, e, d);
        }
    }

    /* South cap */
    uint32_t last_row = ring_base + (lat - 2u) * ring_stride;
    for (uint32_t s = 0u; s < lon; ++s) {
        uint32_t i0 = last_row + s;
        uint32_t i1 = last_row + s + 1u;
        om_push_idx3(b, south, i0, i1);
    }

    return om_end_slice(b);
}

/* ============================================================================
 * 5. A4 Procedural Mesh Slices (4 archetypes x 2 LODs, exact tri counts)
 *    crystal 24/8, rock 20/8, voronoi obsidian 16/6, curved leaf 6/2
 * ============================================================================ */

/* Helper for closed convex-ish flat-shaded polyhedron centered at origin. */
static void om_emit_hull_tri(OmBuilder *b, OmV3 p0, OmV3 p1, OmV3 p2,
                             uint32_t mat, float ao0, float ao1, float ao2) {
    OmV3 cen = om_mul(om_add(om_add(p0, p1), p2), 1.0f / 3.0f);
    om_flat_tri(b, p0, p1, p2, cen, ao0, ao1, ao2, mat, 0u,
                0.5f + 0.5f * p0.x, 0.5f + 0.5f * p0.y,
                0.5f + 0.5f * p1.x, 0.5f + 0.5f * p1.y,
                0.5f + 0.5f * p2.x, 0.5f + 0.5f * p2.y);
}

/* Crystal LOD0: 6-sided elongated prism-bipyramid = 6 + 12 + 6 = 24 tris. */
static VfxMeshSlice om_build_a4_crystal_lod0(OmBuilder *b) {
    om_begin_slice(b);
    OmV3 pts[14];
    pts[0]  = om_v3( 0.04f,  1.00f, -0.02f);
    pts[13] = om_v3(-0.03f, -0.92f,  0.03f);
    static const float kRad[6] = { 0.42f, 0.34f, 0.45f, 0.38f, 0.33f, 0.44f };
    for (uint32_t k = 0u; k < 6u; ++k) {
        float a = (float)k * (OM_TAU / 6.0f);
        float r = kRad[k];
        pts[1u + k] = om_v3(cosf(a) * r, 0.36f + ((k & 1u) ? 0.07f : -0.04f), sinf(a) * r);
        pts[7u + k] = om_v3(cosf(a + 0.06f) * r * 0.90f, -0.34f + ((k & 1u) ? -0.05f : 0.05f),
                            sinf(a + 0.06f) * r * 0.90f);
    }
    om_center_normalize(pts, 14u);
    for (uint32_t k = 0u; k < 6u; ++k) {
        uint32_t kn = (k + 1u) % 6u;
        om_emit_hull_tri(b, pts[0], pts[1u + k], pts[1u + kn], VFX_VERT_MAT_A4_CRYSTAL, 1.0f, 0.92f, 0.92f);
        om_emit_hull_tri(b, pts[1u + k], pts[7u + k], pts[7u + kn], VFX_VERT_MAT_A4_CRYSTAL, 0.92f, 0.84f, 0.84f);
        om_emit_hull_tri(b, pts[1u + k], pts[7u + kn], pts[1u + kn], VFX_VERT_MAT_A4_CRYSTAL, 0.92f, 0.84f, 0.92f);
        om_emit_hull_tri(b, pts[13], pts[7u + kn], pts[7u + k], VFX_VERT_MAT_A4_CRYSTAL, 0.98f, 0.84f, 0.84f);
    }
    return om_end_slice(b);
}

/* Crystal LOD1: elongated 4-sided bipyramid = 4 + 4 = 8 tris. */
static VfxMeshSlice om_build_a4_crystal_lod1(OmBuilder *b) {
    om_begin_slice(b);
    OmV3 pts[6] = {
        om_v3( 0.02f,  1.00f,  0.00f),
        om_v3( 0.44f,  0.05f,  0.00f),
        om_v3( 0.00f, -0.04f,  0.36f),
        om_v3(-0.40f,  0.04f,  0.00f),
        om_v3( 0.00f, -0.05f, -0.38f),
        om_v3(-0.02f, -0.94f,  0.00f),
    };
    om_center_normalize(pts, 6u);
    for (uint32_t k = 0u; k < 4u; ++k) {
        uint32_t kn = (k + 1u) % 4u;
        om_emit_hull_tri(b, pts[0], pts[1u + k], pts[1u + kn], VFX_VERT_MAT_A4_CRYSTAL, 1.0f, 0.88f, 0.88f);
        om_emit_hull_tri(b, pts[5], pts[1u + kn], pts[1u + k], VFX_VERT_MAT_A4_CRYSTAL, 0.96f, 0.88f, 0.88f);
    }
    return om_end_slice(b);
}

/* Rock LOD0: displaced faceted icosahedron = 20 tris. */
static VfxMeshSlice om_build_a4_rock_lod0(OmBuilder *b) {
    om_begin_slice(b);
    const float t = 1.61803398875f;
    OmV3 pts[12] = {
        om_v3(-1.f,  t, 0.f), om_v3( 1.f,  t, 0.f), om_v3(-1.f, -t, 0.f), om_v3( 1.f, -t, 0.f),
        om_v3( 0.f, -1.f, t), om_v3( 0.f,  1.f, t), om_v3( 0.f, -1.f,-t), om_v3( 0.f,  1.f,-t),
        om_v3( t,  0.f,-1.f), om_v3( t,  0.f, 1.f), om_v3(-t,  0.f,-1.f), om_v3(-t,  0.f, 1.f),
    };
    static const float kScale[12] = {
        0.92f, 1.08f, 0.84f, 0.96f, 1.05f, 0.88f,
        0.94f, 1.12f, 0.86f, 1.02f, 0.98f, 0.82f,
    };
    for (uint32_t i = 0u; i < 12u; ++i) {
        OmV3 n = om_norm(pts[i]);
        pts[i] = om_v3(n.x * kScale[i] * 1.08f, n.y * kScale[i] * 0.82f, n.z * kScale[i] * 0.95f);
    }
    om_center_normalize(pts, 12u);
    static const uint8_t kFaces[20][3] = {
        {0,11,5}, {0,5,1},  {0,1,7},  {0,7,10}, {0,10,11},
        {1,5,9},  {5,11,4}, {11,10,2},{10,7,6}, {7,1,8},
        {3,9,4},  {3,4,2},  {3,2,6},  {3,6,8},  {3,8,9},
        {4,9,5},  {2,4,11}, {6,2,10}, {8,6,7},  {9,8,1},
    };
    for (uint32_t f = 0u; f < 20u; ++f) {
        OmV3 p0 = pts[kFaces[f][0]], p1 = pts[kFaces[f][1]], p2 = pts[kFaces[f][2]];
        float ao0 = 0.72f + 0.28f * om_clamp01(0.5f + 0.5f * p0.y);
        float ao1 = 0.72f + 0.28f * om_clamp01(0.5f + 0.5f * p1.y);
        float ao2 = 0.72f + 0.28f * om_clamp01(0.5f + 0.5f * p2.y);
        om_emit_hull_tri(b, p0, p1, p2, VFX_VERT_MAT_A4_ROCK, ao0, ao1, ao2);
    }
    return om_end_slice(b);
}

/* Rock LOD1: asymmetric displaced octahedron = 8 tris. */
static VfxMeshSlice om_build_a4_rock_lod1(OmBuilder *b) {
    om_begin_slice(b);
    OmV3 pts[6] = {
        om_v3( 0.12f,  0.80f, -0.08f),
        om_v3( 1.00f,  0.08f,  0.14f),
        om_v3(-0.08f, -0.06f,  0.90f),
        om_v3(-0.92f,  0.10f, -0.10f),
        om_v3( 0.10f, -0.10f, -0.84f),
        om_v3(-0.10f, -0.76f,  0.08f),
    };
    om_center_normalize(pts, 6u);
    for (uint32_t k = 0u; k < 4u; ++k) {
        uint32_t kn = (k + 1u) % 4u;
        om_emit_hull_tri(b, pts[0], pts[1u + k], pts[1u + kn], VFX_VERT_MAT_A4_ROCK, 0.96f, 0.85f, 0.85f);
        om_emit_hull_tri(b, pts[5], pts[1u + kn], pts[1u + k], VFX_VERT_MAT_A4_ROCK, 0.72f, 0.85f, 0.85f);
    }
    return om_end_slice(b);
}

/* Voronoi obsidian chunk LOD0: sharply cleaved 4-sided skewed prism-bipyramid = 4 + 8 + 4 = 16 tris. */
static VfxMeshSlice om_build_a4_obsidian_lod0(OmBuilder *b) {
    om_begin_slice(b);
    OmV3 pts[10] = {
        om_v3( 0.24f,  0.92f, -0.10f), /* top sharp ridge apex */
        om_v3( 0.86f,  0.26f,  0.12f), /* upper skewed ring */
        om_v3( 0.10f,  0.42f,  0.54f),
        om_v3(-0.74f,  0.18f,  0.06f),
        om_v3(-0.18f,  0.34f, -0.46f),
        om_v3( 0.62f, -0.32f,  0.28f), /* lower skewed ring */
        om_v3(-0.16f, -0.24f,  0.44f),
        om_v3(-0.88f, -0.36f, -0.14f),
        om_v3( 0.14f, -0.40f, -0.52f),
        om_v3(-0.22f, -0.86f,  0.08f), /* bottom cleaved apex */
    };
    om_center_normalize(pts, 10u);
    for (uint32_t k = 0u; k < 4u; ++k) {
        uint32_t kn = (k + 1u) % 4u;
        om_emit_hull_tri(b, pts[0], pts[1u + k], pts[1u + kn], VFX_VERT_MAT_A4_OBSIDIAN, 1.0f, 0.90f, 0.90f);
        om_emit_hull_tri(b, pts[1u + k], pts[5u + k], pts[5u + kn], VFX_VERT_MAT_A4_OBSIDIAN, 0.90f, 0.80f, 0.80f);
        om_emit_hull_tri(b, pts[1u + k], pts[5u + kn], pts[1u + kn], VFX_VERT_MAT_A4_OBSIDIAN, 0.90f, 0.80f, 0.90f);
        om_emit_hull_tri(b, pts[9], pts[5u + kn], pts[5u + k], VFX_VERT_MAT_A4_OBSIDIAN, 0.86f, 0.80f, 0.80f);
    }
    return om_end_slice(b);
}

/* Voronoi obsidian chunk LOD1: sharp asymmetric triangular bipyramid = 3 + 3 = 6 tris. */
static VfxMeshSlice om_build_a4_obsidian_lod1(OmBuilder *b) {
    om_begin_slice(b);
    OmV3 pts[5] = {
        om_v3( 0.18f,  0.96f, -0.06f),
        om_v3( 0.82f, -0.04f,  0.18f),
        om_v3(-0.52f,  0.08f,  0.56f),
        om_v3(-0.44f, -0.10f, -0.58f),
        om_v3(-0.20f, -0.88f,  0.08f),
    };
    om_center_normalize(pts, 5u);
    for (uint32_t k = 0u; k < 3u; ++k) {
        uint32_t kn = (k + 1u) % 3u;
        om_emit_hull_tri(b, pts[0], pts[1u + k], pts[1u + kn], VFX_VERT_MAT_A4_OBSIDIAN, 1.0f, 0.86f, 0.86f);
        om_emit_hull_tri(b, pts[4], pts[1u + kn], pts[1u + k], VFX_VERT_MAT_A4_OBSIDIAN, 0.88f, 0.86f, 0.86f);
    }
    return om_end_slice(b);
}

/* Curved autumn leaf LOD0: cambered + V-folded 7-vertex blade = 6 tris. */
static VfxMeshSlice om_build_a4_leaf_lod0(OmBuilder *b) {
    om_begin_slice(b);
    OmV3 pts[7] = {
        om_v3( 0.00f, -0.08f, -0.98f), /* 0: stem base */
        om_v3(-0.62f,  0.16f, -0.34f), /* 1: lower-left lobe */
        om_v3( 0.62f,  0.16f, -0.34f), /* 2: lower-right lobe */
        om_v3( 0.00f,  0.10f,  0.02f), /* 3: center midrib */
        om_v3(-0.48f,  0.12f,  0.42f), /* 4: upper-left lobe */
        om_v3( 0.48f,  0.12f,  0.42f), /* 5: upper-right lobe */
        om_v3( 0.04f, -0.18f,  1.00f), /* 6: drooping apex tip */
    };
    static const float kUV[7][2] = {
        {0.5f, 0.0f}, {0.0f, 0.32f}, {1.0f, 0.32f}, {0.5f, 0.52f},
        {0.1f, 0.72f}, {0.9f, 0.72f}, {0.5f, 1.0f},
    };
    om_center_normalize(pts, 7u);
    static const uint8_t kTris[6][3] = {
        {0, 2, 3}, {0, 3, 1},
        {3, 2, 5}, {3, 4, 1},
        {3, 5, 6}, {3, 6, 4},
    };
    OmV3 up = om_v3(0.0f, 1.0f, 0.0f);
    for (uint32_t t = 0u; t < 6u; ++t) {
        uint32_t a = kTris[t][0], c = kTris[t][1], d = kTris[t][2];
        om_flat_tri(b, pts[a], pts[c], pts[d], up, 0.92f, 0.96f, 0.94f,
                    VFX_VERT_MAT_A4_LEAF, 0u,
                    kUV[a][0], kUV[a][1], kUV[c][0], kUV[c][1], kUV[d][0], kUV[d][1]);
    }
    return om_end_slice(b);
}

/* Curved autumn leaf LOD1: V-folded diamond = 2 tris. */
static VfxMeshSlice om_build_a4_leaf_lod1(OmBuilder *b) {
    om_begin_slice(b);
    OmV3 pts[4] = {
        om_v3( 0.00f, -0.06f, -1.00f), /* stem */
        om_v3( 0.58f,  0.14f,  0.00f), /* right */
        om_v3( 0.00f, -0.10f,  1.00f), /* tip */
        om_v3(-0.58f,  0.14f,  0.00f), /* left */
    };
    om_center_normalize(pts, 4u);
    OmV3 up = om_v3(0.0f, 1.0f, 0.0f);
    om_flat_tri(b, pts[0], pts[1], pts[2], up, 0.92f, 0.96f, 0.92f,
                VFX_VERT_MAT_A4_LEAF, 0u, 0.5f, 0.0f, 1.0f, 0.5f, 0.5f, 1.0f);
    om_flat_tri(b, pts[0], pts[2], pts[3], up, 0.92f, 0.92f, 0.96f,
                VFX_VERT_MAT_A4_LEAF, 0u, 0.5f, 0.0f, 0.5f, 1.0f, 0.0f, 0.5f);
    return om_end_slice(b);
}

/* ============================================================================
 * Validation & Public Entry Points
 * ============================================================================ */

static bool om_validate_slice(const OmBuilder *b, VfxMeshSlice s, const char *name) {
    if (s.vertexCount == 0u || s.indexCount == 0u || (s.indexCount % 3u) != 0u) {
        NSLog(@"[orrery_mesh] invalid slice %s: v=%u i=%u", name, s.vertexCount, s.indexCount);
        return false;
    }
    if (s.baseVertex + s.vertexCount > b->vlen || s.indexOffset + s.indexCount > b->ilen) {
        NSLog(@"[orrery_mesh] out-of-bounds slice %s", name);
        return false;
    }
    for (uint32_t i = 0u; i < s.vertexCount; ++i) {
        const VfxMeshVert *v = &b->verts[s.baseVertex + i];
        OmV3 p = om_v3(v->px, v->py, v->pz);
        OmV3 n = om_v3(v->nx, v->ny, v->nz);
        if (!om_finite3(p) || !om_finite3(n) || !isfinite(v->ao)) {
            NSLog(@"[orrery_mesh] non-finite vertex in %s[%u]", name, i);
            return false;
        }
        float nl = om_len(n);
        if (fabsf(nl - 1.0f) > 1e-3f) {
            NSLog(@"[orrery_mesh] non-unit normal (%.6f) in %s[%u]", nl, name, i);
            return false;
        }
    }
    for (uint32_t i = 0u; i < s.indexCount; i += 3u) {
        uint32_t i0 = b->idxs[s.indexOffset + i + 0u];
        uint32_t i1 = b->idxs[s.indexOffset + i + 1u];
        uint32_t i2 = b->idxs[s.indexOffset + i + 2u];
        if (i0 >= s.vertexCount || i1 >= s.vertexCount || i2 >= s.vertexCount) {
            NSLog(@"[orrery_mesh] index out of range in %s tri %u", name, i / 3u);
            return false;
        }
        const VfxMeshVert *v0 = &b->verts[s.baseVertex + i0];
        const VfxMeshVert *v1 = &b->verts[s.baseVertex + i1];
        const VfxMeshVert *v2 = &b->verts[s.baseVertex + i2];
        OmV3 p0 = om_v3(v0->px, v0->py, v0->pz);
        OmV3 p1 = om_v3(v1->px, v1->py, v1->pz);
        OmV3 p2 = om_v3(v2->px, v2->py, v2->pz);
        float area2 = om_len(om_cross(om_sub(p1, p0), om_sub(p2, p0)));
        if (!(area2 > 1e-8f)) {
            NSLog(@"[orrery_mesh] degenerate tri in %s tri %u (area2=%g)", name, i / 3u, area2);
            return false;
        }
    }
    return true;
}

void orrery_mesh_release(OrreryMeshBank *bank) {
    if (!bank) return;
    bank->vb = nil;
    bank->ib = nil;
    bank->totalVertices = 0u;
    bank->totalIndices  = 0u;
    VfxMeshSlice z = { 0u, 0u, 0u, 0u };
    for (uint32_t i = 0u; i < VFX_ORRERY_RING_COUNT; ++i) bank->ring[i] = z;
    bank->shards      = z;
    bank->spires      = z;
    bank->coreSphere  = z;
    bank->shellSphere = z;
    for (uint32_t i = 0u; i < VFX_A4_BUCKET_COUNT; ++i) bank->a4[i] = z;
}

bool orrery_mesh_build(id<MTLDevice> dev, OrreryMeshBank *out) {
    if (!dev || !out) return false;
    orrery_mesh_release(out);

    OmBuilder b = { 0 };

    /* 3 fractured gimbal rings with deliberate asymmetric fracture gaps (18..30 deg). */
    static const float kR0Start[3] = { 0.12f, 2.28f, 4.30f };
    static const float kR0Span[3]  = { 1.82f, 1.66f, 1.72f }; /* gaps: 0.34, 0.36, 0.38 rad */
    static const float kR1Start[3] = { 0.65f, 2.75f, 4.88f };
    static const float kR1Span[3]  = { 1.70f, 1.74f, 1.60f }; /* gaps: 0.40, 0.39, 0.45 rad */
    static const float kR2Start[3] = { 1.15f, 3.30f, 5.28f };
    static const float kR2Span[3]  = { 1.68f, 1.54f, 1.66f }; /* gaps: 0.47, 0.44, 0.49 rad */

    out->ring[0] = om_build_ring(&b, VFX_ORRERY_R_RING,  0.38f, 0.72f, 3u, kR0Start, kR0Span, 14u, 4u, 0x1001u);
    out->ring[1] = om_build_ring(&b, VFX_ORRERY_R_RING1, 0.34f, 0.60f, 3u, kR1Start, kR1Span, 12u, 3u, 0x2002u);
    out->ring[2] = om_build_ring(&b, VFX_ORRERY_R_RING2, 0.28f, 0.48f, 3u, kR2Start, kR2Span, 10u, 2u, 0x3003u);

    out->shards      = om_build_shards(&b);
    out->spires      = om_build_spires(&b);
    out->coreSphere  = om_build_sphere(&b, VFX_ORRERY_R_EH, 24u, 16u, VFX_VERT_MAT_VOID_CORE);
    out->shellSphere = om_build_sphere(&b, 1.0f,            24u, 16u, VFX_VERT_MAT_SHELL);

    out->a4[vfx_a4_bucket(VFX_MESH_CRYSTAL,  0u)] = om_build_a4_crystal_lod0(&b);
    out->a4[vfx_a4_bucket(VFX_MESH_CRYSTAL,  1u)] = om_build_a4_crystal_lod1(&b);
    out->a4[vfx_a4_bucket(VFX_MESH_ROCK,     0u)] = om_build_a4_rock_lod0(&b);
    out->a4[vfx_a4_bucket(VFX_MESH_ROCK,     1u)] = om_build_a4_rock_lod1(&b);
    out->a4[vfx_a4_bucket(VFX_MESH_OBSIDIAN, 0u)] = om_build_a4_obsidian_lod0(&b);
    out->a4[vfx_a4_bucket(VFX_MESH_OBSIDIAN, 1u)] = om_build_a4_obsidian_lod1(&b);
    out->a4[vfx_a4_bucket(VFX_MESH_LEAF,     0u)] = om_build_a4_leaf_lod0(&b);
    out->a4[vfx_a4_bucket(VFX_MESH_LEAF,     1u)] = om_build_a4_leaf_lod1(&b);

    if (b.oom) {
        NSLog(@"[orrery_mesh] out of memory building procedural meshes");
        om_free(&b);
        orrery_mesh_release(out);
        return false;
    }

    bool ok = om_validate_slice(&b, out->ring[0],     "ring0")
           && om_validate_slice(&b, out->ring[1],     "ring1")
           && om_validate_slice(&b, out->ring[2],     "ring2")
           && om_validate_slice(&b, out->shards,      "shards")
           && om_validate_slice(&b, out->spires,      "spires")
           && om_validate_slice(&b, out->coreSphere,  "coreSphere")
           && om_validate_slice(&b, out->shellSphere, "shellSphere");

    static const uint32_t kExpectedA4Tris[VFX_A4_BUCKET_COUNT] = { 24u, 8u, 20u, 8u, 16u, 6u, 6u, 2u };
    static const char *const kA4Names[VFX_A4_BUCKET_COUNT] = {
        "a4_crystal_0", "a4_crystal_1", "a4_rock_0", "a4_rock_1",
        "a4_obsidian_0", "a4_obsidian_1", "a4_leaf_0", "a4_leaf_1",
    };
    for (uint32_t i = 0u; i < VFX_A4_BUCKET_COUNT && ok; ++i) {
        ok = om_validate_slice(&b, out->a4[i], kA4Names[i]);
        if (ok && out->a4[i].indexCount != kExpectedA4Tris[i] * 3u) {
            NSLog(@"[orrery_mesh] %s tri count %u != expected %u",
                  kA4Names[i], out->a4[i].indexCount / 3u, kExpectedA4Tris[i]);
            ok = false;
        }
    }

    if (!ok) {
        om_free(&b);
        orrery_mesh_release(out);
        return false;
    }

    NSUInteger vb_bytes = (NSUInteger)b.vlen * sizeof(VfxMeshVert);
    NSUInteger ib_bytes = (NSUInteger)b.ilen * sizeof(uint32_t);
    id<MTLBuffer> vb = [dev newBufferWithBytes:b.verts length:vb_bytes options:MTLResourceStorageModeShared];
    id<MTLBuffer> ib = [dev newBufferWithBytes:b.idxs  length:ib_bytes options:MTLResourceStorageModeShared];
    if (!vb || !ib) {
        NSLog(@"[orrery_mesh] failed to allocate Metal VB (%lu B) / IB (%lu B)",
              (unsigned long)vb_bytes, (unsigned long)ib_bytes);
        om_free(&b);
        orrery_mesh_release(out);
        return false;
    }
    vb.label = @"vfx.orrery_a4.vb";
    ib.label = @"vfx.orrery_a4.ib";

    out->vb = vb;
    out->ib = ib;
    out->totalVertices = b.vlen;
    out->totalIndices  = b.ilen;

    om_free(&b);
    return true;
}