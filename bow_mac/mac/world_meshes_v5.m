#import "world_meshes_v5.h"
#import <Foundation/Foundation.h>

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define WV5_PI  3.14159265358979323846f
#define WV5_TAU 6.28318530717958647692f

/* ---- Scalar / Vec3 / RNG helpers ---- */

typedef struct V3 { float x, y, z; } V3;
typedef struct V2 { float x, y; } V2;

static inline float clampf(float x, float lo, float hi) {
    return x < lo ? lo : (x > hi ? hi : x);
}
static inline float lerpf(float a, float b, float t) { return a + (b - a) * t; }
static inline float smooth01(float t) {
    t = clampf(t, 0.0f, 1.0f);
    return t * t * (3.0f - 2.0f * t);
}
static inline uint8_t to_u8(float x) {
    long v = lrintf(clampf(x, 0.0f, 1.0f) * 255.0f);
    return (uint8_t)(v < 0 ? 0 : (v > 255 ? 255 : v));
}

static inline V3 v3(float x, float y, float z) { return (V3){ x, y, z }; }
static inline V2 v2(float x, float y) { return (V2){ x, y }; }
static inline V3 v3_add(V3 a, V3 b) { return v3(a.x + b.x, a.y + b.y, a.z + b.z); }
static inline V3 v3_sub(V3 a, V3 b) { return v3(a.x - b.x, a.y - b.y, a.z - b.z); }
static inline V3 v3_mul(V3 a, float s) { return v3(a.x * s, a.y * s, a.z * s); }
static inline V3 v3_lerp(V3 a, V3 b, float t) {
    return v3(lerpf(a.x, b.x, t), lerpf(a.y, b.y, t), lerpf(a.z, b.z, t));
}
static inline float v3_dot(V3 a, V3 b) { return a.x * b.x + a.y * b.y + a.z * b.z; }
static inline V3 v3_cross(V3 a, V3 b) {
    return v3(a.y * b.z - a.z * b.y,
              a.z * b.x - a.x * b.z,
              a.x * b.y - a.y * b.x);
}
static inline float v3_len(V3 a) { return sqrtf(v3_dot(a, a)); }
static inline V3 v3_norm_or(V3 a, V3 fb) {
    float l = v3_len(a);
    return l > 1e-6f ? v3_mul(a, 1.0f / l) : fb;
}
static inline V3 v3_norm(V3 a) { return v3_norm_or(a, v3(0.0f, 1.0f, 0.0f)); }

static inline V3 v3_rot_axis(V3 p, V3 axis, float ang) {
    float c = cosf(ang), s = sinf(ang);
    return v3_add(v3_add(v3_mul(p, c), v3_mul(v3_cross(axis, p), s)),
                  v3_mul(axis, v3_dot(axis, p) * (1.0f - c)));
}

static inline uint32_t rng_next(uint32_t *st) {
    uint32_t x = *st;
    x ^= x << 13u;
    x ^= x >> 17u;
    x ^= x << 5u;
    *st = x ? x : 0x9E3779B9u;
    return *st;
}
static inline float rng_f01(uint32_t *st) {
    return (float)(rng_next(st) >> 8u) * (1.0f / 16777216.0f);
}
static inline float rng_range(uint32_t *st, float lo, float hi) {
    return lo + (hi - lo) * rng_f01(st);
}

/* Exact match with horde_pack_oct_snorm16 in bow/shaders/horde_common.h. */
static uint32_t pack_oct_snorm16(V3 n) {
    float l1 = fabsf(n.x) + fabsf(n.y) + fabsf(n.z);
    float inv = 1.0f / (l1 > 1e-8f ? l1 : 1e-8f);
    float px = n.x * inv;
    float py = n.y * inv;
    if (n.z < 0.0f) {
        float sx = (px >= 0.0f) ? 1.0f : -1.0f;
        float sy = (py >= 0.0f) ? 1.0f : -1.0f;
        float ox = (1.0f - fabsf(py)) * sx;
        float oy = (1.0f - fabsf(px)) * sy;
        px = ox;
        py = oy;
    }
    int16_t ix = (int16_t)lrintf(clampf(px, -1.0f, 1.0f) * 32767.0f);
    int16_t iy = (int16_t)lrintf(clampf(py, -1.0f, 1.0f) * 32767.0f);
    return (uint32_t)(uint16_t)ix | ((uint32_t)(uint16_t)iy << 16u);
}

static inline uint32_t pack_tint_ao(V3 srgb, float ao) {
    return wv5_pack_rgba8(to_u8(srgb.x), to_u8(srgb.y), to_u8(srgb.z), to_u8(ao));
}

static V3 ortho_tangent(V3 n, V3 t_hint, V3 b_hint, bool *out_bitan_neg) {
    V3 t = v3_sub(t_hint, v3_mul(n, v3_dot(n, t_hint)));
    if (v3_len(t) < 1e-5f) {
        V3 ref = fabsf(n.y) < 0.9f ? v3(0.0f, 1.0f, 0.0f) : v3(1.0f, 0.0f, 0.0f);
        t = v3_cross(ref, n);
    }
    t = v3_norm(t);
    V3 b_calc = v3_cross(n, t);
    *out_bitan_neg = (v3_dot(b_calc, b_hint) < 0.0f);
    return t;
}

static void tri_tangent_basis(V3 p0, V3 p1, V3 p2, V2 uv0, V2 uv1, V2 uv2,
                              V3 *out_t, V3 *out_b) {
    V3 e1 = v3_sub(p1, p0);
    V3 e2 = v3_sub(p2, p0);
    float du1 = uv1.x - uv0.x, dv1 = uv1.y - uv0.y;
    float du2 = uv2.x - uv0.x, dv2 = uv2.y - uv0.y;
    float det = du1 * dv2 - du2 * dv1;
    if (fabsf(det) > 1e-8f) {
        float inv = 1.0f / det;
        *out_t = v3_mul(v3_sub(v3_mul(e1, dv2), v3_mul(e2, dv1)), inv);
        *out_b = v3_mul(v3_sub(v3_mul(e2, du1), v3_mul(e1, du2)), inv);
    } else {
        *out_t = v3_norm_or(e1, v3(1.0f, 0.0f, 0.0f));
        *out_b = v3_norm_or(e2, v3(0.0f, 1.0f, 0.0f));
    }
}

/* ---- Dynamic Mesh Builder ---- */

typedef struct Mb {
    WorldVertV5 *verts;
    uint32_t     vcount, vcap;
    uint32_t    *idxs;
    uint32_t     icount, icap;
    uint32_t     sliceBaseV;
    uint32_t     sliceBaseI;
    bool         oom;
} Mb;

typedef struct MatSpec {
    uint8_t mat;
    uint8_t sub;
    uint8_t flags;
    V3      tint;
} MatSpec;

static void mb_free(Mb *m) {
    free(m->verts);
    free(m->idxs);
    memset(m, 0, sizeof(*m));
}

static void mb_begin_slice(Mb *m) {
    m->sliceBaseV = m->vcount;
    m->sliceBaseI = m->icount;
}

static WorldMeshSliceV5 mb_end_slice(const Mb *m) {
    return (WorldMeshSliceV5){
        .indexOffset = m->sliceBaseI,
        .indexCount  = m->icount - m->sliceBaseI,
        .baseVertex  = m->sliceBaseV,
        .vertexCount = m->vcount - m->sliceBaseV,
    };
}

static uint32_t mb_push_v(Mb *m, V3 p, V3 n, V2 uv, V3 t_hint, V3 b_hint,
                          V3 tint, float ao, uint8_t mat, uint8_t sub,
                          float wind_w, uint8_t flags, float uv_scale) {
    if (m->oom) return 0u;
    if (m->vcount == m->vcap) {
        uint32_t ncap = m->vcap ? m->vcap * 2u : 4096u;
        WorldVertV5 *nv = (WorldVertV5 *)realloc(m->verts, (size_t)ncap * sizeof(WorldVertV5));
        if (!nv) { m->oom = true; return 0u; }
        m->verts = nv;
        m->vcap = ncap;
    }
    V3 nn = v3_norm(n);
    bool bneg = false;
    V3 tt = ortho_tangent(nn, t_hint, b_hint, &bneg);
    uint8_t fl = (uint8_t)(flags & (uint8_t)~WV5_FLAG_BITAN_NEG);
    if (bneg) fl |= (uint8_t)WV5_FLAG_BITAN_NEG;

    uint32_t localIdx = m->vcount - m->sliceBaseV;
    m->verts[m->vcount++] = (WorldVertV5){
        .px = p.x, .py = p.y, .pz = p.z, .u = uv.x,
        .nx = nn.x, .ny = nn.y, .nz = nn.z, .v = uv.y,
        .tan_oct_sign = pack_oct_snorm16(tt),
        .color_rgba8  = pack_tint_ao(tint, ao),
        .meta         = wv5_pack_meta(mat, sub, to_u8(wind_w), fl),
        .uv_scale     = uv_scale,
    };
    return localIdx;
}

static void mb_push_tri_idx(Mb *m, uint32_t i0, uint32_t i1, uint32_t i2) {
    if (m->oom) return;
    if (m->icount + 3u > m->icap) {
        uint32_t ncap = m->icap ? m->icap * 2u : 8192u;
        uint32_t *ni = (uint32_t *)realloc(m->idxs, (size_t)ncap * sizeof(uint32_t));
        if (!ni) { m->oom = true; return; }
        m->idxs = ni;
        m->icap = ncap;
    }
    m->idxs[m->icount++] = i0;
    m->idxs[m->icount++] = i1;
    m->idxs[m->icount++] = i2;
}

static void mb_tri_uv(Mb *m,
                      V3 p0, V3 p1, V3 p2,
                      V3 n0, V3 n1, V3 n2,
                      V2 uv0, V2 uv1, V2 uv2,
                      float ao0, float ao1, float ao2,
                      MatSpec ms, float wind_w,
                      float aux0, float aux1, float aux2) {
    V3 th, bh;
    tri_tangent_basis(p0, p1, p2, uv0, uv1, uv2, &th, &bh);
    uint32_t i0 = mb_push_v(m, p0, n0, uv0, th, bh, ms.tint, ao0, ms.mat, ms.sub, wind_w, ms.flags, aux0);
    uint32_t i1 = mb_push_v(m, p1, n1, uv1, th, bh, ms.tint, ao1, ms.mat, ms.sub, wind_w, ms.flags, aux1);
    uint32_t i2 = mb_push_v(m, p2, n2, uv2, th, bh, ms.tint, ao2, ms.mat, ms.sub, wind_w, ms.flags, aux2);
    mb_push_tri_idx(m, i0, i1, i2);
}

/* CCW quad (p0, p1, p2, p3) -> (0,1,2), (0,2,3) with flat normal. */
static void mb_quad_flat(Mb *m,
                         V3 p0, V3 p1, V3 p2, V3 p3,
                         V2 uv0, V2 uv1, V2 uv2, V2 uv3,
                         float ao0, float ao1, float ao2, float ao3,
                         MatSpec ms, float wind_w) {
    V3 cr = v3_add(v3_cross(v3_sub(p1, p0), v3_sub(p2, p0)),
                   v3_cross(v3_sub(p2, p0), v3_sub(p3, p0)));
    if (v3_len(cr) < 1e-8f) return;
    V3 n = v3_norm(cr);
    V3 th, bh;
    tri_tangent_basis(p0, p1, p2, uv0, uv1, uv2, &th, &bh);
    uint32_t i0 = mb_push_v(m, p0, n, uv0, th, bh, ms.tint, ao0, ms.mat, ms.sub, wind_w, ms.flags, 1.0f);
    uint32_t i1 = mb_push_v(m, p1, n, uv1, th, bh, ms.tint, ao1, ms.mat, ms.sub, wind_w, ms.flags, 1.0f);
    uint32_t i2 = mb_push_v(m, p2, n, uv2, th, bh, ms.tint, ao2, ms.mat, ms.sub, wind_w, ms.flags, 1.0f);
    uint32_t i3 = mb_push_v(m, p3, n, uv3, th, bh, ms.tint, ao3, ms.mat, ms.sub, wind_w, ms.flags, 1.0f);
    mb_push_tri_idx(m, i0, i1, i2);
    mb_push_tri_idx(m, i0, i2, i3);
}

/* ---- Swept Curved Fluted Tube (trunks, roots, branches) ---- */

typedef struct SpinePt {
    V3    pos;
    float r;
    float wind;
    float ao;
    float flute; /* radial modulation amplitude [0..0.35] */
} SpinePt;

static void mb_curved_tube(Mb *m, const SpinePt *pts, int npts, int segs,
                           int flute_n, float flute_phase,
                           float u_rep, float v_per_m,
                           MatSpec ms, bool cap_end) {
    if (npts < 2 || segs < 3) return;
    V3 tangs[16];
    V3 us[16], ws[16];
    float arc[16];
    if (npts > 16) npts = 16;

    for (int k = 0; k < npts; k++) {
        V3 d;
        if (k == 0) d = v3_sub(pts[1].pos, pts[0].pos);
        else if (k == npts - 1) d = v3_sub(pts[k].pos, pts[k - 1].pos);
        else d = v3_sub(pts[k + 1].pos, pts[k - 1].pos);
        tangs[k] = v3_norm(d);
        arc[k] = (k == 0) ? 0.0f : arc[k - 1] + v3_len(v3_sub(pts[k].pos, pts[k - 1].pos));
    }
    /* Parallel-transport frame: (u, w, t) right-handed => cross(w, t) = +u (outward). */
    V3 ref = fabsf(tangs[0].y) < 0.9f ? v3(0.0f, 1.0f, 0.0f) : v3(1.0f, 0.0f, 0.0f);
    us[0] = v3_norm(v3_cross(tangs[0], ref));
    ws[0] = v3_cross(tangs[0], us[0]);
    for (int k = 1; k < npts; k++) {
        V3 u = v3_sub(us[k - 1], v3_mul(tangs[k], v3_dot(tangs[k], us[k - 1])));
        if (v3_len(u) < 1e-4f) {
            V3 r2 = fabsf(tangs[k].y) < 0.9f ? v3(0.0f, 1.0f, 0.0f) : v3(1.0f, 0.0f, 0.0f);
            u = v3_cross(tangs[k], r2);
        }
        us[k] = v3_norm(u);
        ws[k] = v3_cross(tangs[k], us[k]);
    }

    const int stride = segs + 1;
    uint32_t base = m->vcount - m->sliceBaseV;
    for (int k = 0; k < npts; k++) {
        float slope = 0.0f;
        if (k + 1 < npts) {
            float dl = arc[k + 1] - arc[k];
            if (dl > 1e-4f) slope = (pts[k].r - pts[k + 1].r) / dl;
        } else {
            float dl = arc[k] - arc[k - 1];
            if (dl > 1e-4f) slope = (pts[k - 1].r - pts[k].r) / dl;
        }
        for (int i = 0; i <= segs; i++) {
            float frac = (float)i / (float)segs;
            float ang = frac * WV5_TAU;
            float ca = cosf(ang), sa = sinf(ang);
            float fl = (flute_n > 0) ? pts[k].flute * cosf((float)flute_n * ang + flute_phase) : 0.0f;
            float rad = pts[k].r * (1.0f + fl);
            V3 dir = v3_add(v3_mul(us[k], ca), v3_mul(ws[k], sa));
            V3 circ = v3_add(v3_mul(us[k], -sa), v3_mul(ws[k], ca));
            V3 pos = v3_add(pts[k].pos, v3_mul(dir, rad));
            /* Perturb normal slightly for fluting & taper slope. */
            float dfl = (flute_n > 0) ? -pts[k].flute * (float)flute_n * sinf((float)flute_n * ang + flute_phase) : 0.0f;
            V3 nrm = v3_norm(v3_add(v3_add(dir, v3_mul(tangs[k], slope)), v3_mul(circ, -dfl * 0.45f)));
            float ao = clampf(pts[k].ao * (1.0f + fl * 0.55f), 0.25f, 1.0f);
            (void)mb_push_v(m, pos, nrm, v2(frac * u_rep, arc[k] * v_per_m),
                            circ, tangs[k], ms.tint, ao, ms.mat, ms.sub,
                            pts[k].wind, ms.flags, 1.0f);
        }
    }
    for (int k = 0; k < npts - 1; k++) {
        uint32_t r0 = base + (uint32_t)(k * stride);
        uint32_t r1 = r0 + (uint32_t)stride;
        for (int i = 0; i < segs; i++) {
            uint32_t p0 = r0 + (uint32_t)i;
            uint32_t p1 = p0 + 1u;
            uint32_t q0 = r1 + (uint32_t)i;
            uint32_t q1 = q0 + 1u;
            mb_push_tri_idx(m, p0, p1, q1);
            mb_push_tri_idx(m, p0, q1, q0);
        }
    }
    if (cap_end && pts[npts - 1].r > 1e-3f) {
        int k = npts - 1;
        V3 c = pts[k].pos;
        V3 n = tangs[k];
        for (int i = 0; i < segs; i++) {
            float a0 = (float)i / (float)segs * WV5_TAU;
            float a1 = (float)(i + 1) / (float)segs * WV5_TAU;
            V3 q0 = v3_add(c, v3_mul(v3_add(v3_mul(us[k], cosf(a0)), v3_mul(ws[k], sinf(a0))), pts[k].r));
            V3 q1 = v3_add(c, v3_mul(v3_add(v3_mul(us[k], cosf(a1)), v3_mul(ws[k], sinf(a1))), pts[k].r));
            /* cross(u, w) = +t => (c, q0, q1) is CCW facing +t. */
            mb_tri_uv(m, c, q0, q1, n, n, n,
                      v2(0.5f, 0.5f),
                      v2(0.5f + 0.5f * cosf(a0), 0.5f + 0.5f * sinf(a0)),
                      v2(0.5f + 0.5f * cosf(a1), 0.5f + 0.5f * sinf(a1)),
                      pts[k].ao, pts[k].ao, pts[k].ao, ms, pts[k].wind, 1.0f, 1.0f, 1.0f);
        }
    }
}

/* ---- Oriented 12-Edge Beveled Tapered Box (ashlar blocks, timber beams, trim) ---- */

static void make_oct_ring(V3 origin, V3 ax, V3 ay, V3 az,
                          float y, float hx, float hz, float ch, V3 out[8]) {
    float cx = clampf(ch, 0.0f, hx * 0.45f);
    float cz = clampf(ch, 0.0f, hz * 0.45f);
    /* CCW when viewed from +ay in right-handed (ax, ay, az). */
    const float lx[8] = {
         hx,      hx,      hx - cx, -hx + cx,
        -hx,     -hx,     -hx + cx,  hx - cx,
    };
    const float lz[8] = {
         hz - cz, -hz + cz, -hz,    -hz,
        -hz + cz,  hz - cz,  hz,     hz,
    };
    for (int i = 0; i < 8; i++) {
        out[i] = v3_add(origin,
                 v3_add(v3_mul(ax, lx[i]),
                 v3_add(v3_mul(ay, y), v3_mul(az, lz[i]))));
    }
}

static void mb_beveled_box_basis(Mb *m, V3 base_center, V3 ax, V3 ay, V3 az,
                                 float hx0, float hz0, float hx1, float hz1,
                                 float height, float bevel,
                                 MatSpec ms, float ao_bot, float ao_top,
                                 float uv_per_m, V2 uv_off) {
    float min_h = fminf(fminf(hx0, hz0), fminf(hx1, hz1));
    float b = clampf(bevel, 0.002f, fminf(min_h * 0.35f, height * 0.28f));

    V3 ring[4][8];
    float ry[4] = { 0.0f, b, height - b, height };
    float rao[4] = {
        ao_bot * 0.80f,
        lerpf(ao_bot, ao_top, 0.15f),
        lerpf(ao_bot, ao_top, 0.88f),
        ao_top * 0.90f,
    };
    make_oct_ring(base_center, ax, ay, az, ry[0], hx0 - b * 0.85f, hz0 - b * 0.85f, b * 0.55f, ring[0]);
    make_oct_ring(base_center, ax, ay, az, ry[1], hx0,             hz0,             b,         ring[1]);
    make_oct_ring(base_center, ax, ay, az, ry[2], hx1,             hz1,             b,         ring[2]);
    make_oct_ring(base_center, ax, ay, az, ry[3], hx1 - b * 0.85f, hz1 - b * 0.85f, b * 0.55f, ring[3]);

    /* Subtle pale edge-wear tint on chamfer faces. */
    MatSpec ms_bev = ms;
    ms_bev.tint = v3(clampf(ms.tint.x * 1.05f, 0.0f, 1.0f),
                     clampf(ms.tint.y * 1.04f, 0.0f, 1.0f),
                     clampf(ms.tint.z * 1.02f, 0.0f, 1.0f));

    /* 3 side bands (bottom bevel, main wall, top bevel) x 8 octagon segments. */
    float u_acc[9];
    u_acc[0] = 0.0f;
    for (int i = 0; i < 8; i++) {
        u_acc[i + 1] = u_acc[i] + v3_len(v3_sub(ring[1][(i + 1) & 7], ring[1][i]));
    }
    for (int band = 0; band < 3; band++) {
        for (int i = 0; i < 8; i++) {
            int j = (i + 1) & 7;
            bool is_bev = (band != 1) || ((i & 1) == 1);
            float u0 = uv_off.x + u_acc[i] * uv_per_m;
            float u1 = uv_off.x + u_acc[i + 1] * uv_per_m;
            float v0 = uv_off.y + ry[band] * uv_per_m;
            float v1 = uv_off.y + ry[band + 1] * uv_per_m;
            mb_quad_flat(m,
                         ring[band][i], ring[band][j], ring[band + 1][j], ring[band + 1][i],
                         v2(u0, v0), v2(u1, v0), v2(u1, v1), v2(u0, v1),
                         rao[band], rao[band], rao[band + 1], rao[band + 1],
                         is_bev ? ms_bev : ms, 0.0f);
        }
    }

    /* Top cap (+ay): (tc, ring[3][i], ring[3][j]) is CCW. */
    V3 tc = v3_add(base_center, v3_mul(ay, height));
    for (int i = 0; i < 8; i++) {
        int j = (i + 1) & 7;
        V3 d0 = v3_sub(ring[3][i], tc), d1 = v3_sub(ring[3][j], tc);
        mb_tri_uv(m, tc, ring[3][i], ring[3][j], ay, ay, ay,
                  uv_off,
                  v2(uv_off.x + v3_dot(d0, ax) * uv_per_m, uv_off.y + v3_dot(d0, az) * uv_per_m),
                  v2(uv_off.x + v3_dot(d1, ax) * uv_per_m, uv_off.y + v3_dot(d1, az) * uv_per_m),
                  ao_top, ao_top * 0.94f, ao_top * 0.94f, ms, 0.0f, 1.0f, 1.0f, 1.0f);
    }
    /* Bottom cap (-ay): (bc, ring[0][j], ring[0][i]) is CCW. */
    V3 bc = base_center;
    V3 nay = v3_mul(ay, -1.0f);
    for (int i = 0; i < 8; i++) {
        int j = (i + 1) & 7;
        V3 d0 = v3_sub(ring[0][i], bc), d1 = v3_sub(ring[0][j], bc);
        mb_tri_uv(m, bc, ring[0][j], ring[0][i], nay, nay, nay,
                  uv_off,
                  v2(uv_off.x + v3_dot(d1, ax) * uv_per_m, uv_off.y + v3_dot(d1, az) * uv_per_m),
                  v2(uv_off.x + v3_dot(d0, ax) * uv_per_m, uv_off.y + v3_dot(d0, az) * uv_per_m),
                  ao_bot * 0.72f, ao_bot * 0.72f, ao_bot * 0.72f, ms, 0.0f, 1.0f, 1.0f, 1.0f);
    }
}

static void mb_beveled_box_rot(Mb *m, V3 base_center, float yaw, float roll,
                               float hx0, float hz0, float hx1, float hz1,
                               float height, float bevel,
                               MatSpec ms, float ao_bot, float ao_top,
                               float uv_per_m, V2 uv_off) {
    float cy = cosf(yaw), sy = sinf(yaw);
    V3 ax = v3(cy, 0.0f, -sy);
    V3 ay = v3(0.0f, 1.0f, 0.0f);
    V3 az = v3(sy, 0.0f, cy);
    if (fabsf(roll) > 1e-5f) {
        ax = v3_rot_axis(ax, az, roll);
        ay = v3_rot_axis(ay, az, roll);
    }
    mb_beveled_box_basis(m, base_center, ax, ay, az, hx0, hz0, hx1, hz1,
                         height, bevel, ms, ao_bot, ao_top, uv_per_m, uv_off);
}

static void mb_beveled_beam(Mb *m, V3 a, V3 b, float hx, float hz, float bevel,
                            MatSpec ms, float ao_a, float ao_b, float uv_per_m, V2 uv_off) {
    V3 d = v3_sub(b, a);
    float len = v3_len(d);
    if (len < 1e-4f) return;
    V3 ay = v3_mul(d, 1.0f / len);
    V3 ref = fabsf(ay.z) < 0.85f ? v3(0.0f, 0.0f, 1.0f) : v3(1.0f, 0.0f, 0.0f);
    V3 ax = v3_norm(v3_cross(ay, ref));
    V3 az = v3_cross(ax, ay);
    mb_beveled_box_basis(m, a, ax, ay, az, hx, hz, hx * 0.94f, hz * 0.94f,
                         len, bevel, ms, ao_a, ao_b, uv_per_m, uv_off);
}

/* ---- Curved 3x3-Vertex Foliage Card (stem at v=0.98, tip at v=0.02) ---- */

typedef struct CardDesc {
    V3      stem;          /* base attachment point (u=0.5, v=0.98) */
    V3      fwd;           /* unit direction from stem toward tip */
    V3      up_hint;       /* approximate card face normal before roll */
    float   roll;          /* twist around fwd (rad) */
    float   width;         /* full width (m) */
    float   length;        /* stem-to-tip length (m) */
    float   arch;          /* mid-span lift along card up (m) */
    float   droop;         /* tip droop along card up (negative = down, m) */
    float   camber;        /* transverse V-cup at edges (negative = cupped down, m) */
    V3      canopy_center; /* center for smooth spherical canopy normals */
    float   sphere_blend;  /* 0 = geometric normal, 1 = spherical canopy normal */
    float   up_bias;       /* extra +Y added to spherical canopy normal */
    V3      tint_stem;
    V3      tint_tip;
    float   ao_stem;
    float   ao_tip;
    float   wind_stem;
    float   wind_tip;
    uint8_t fol_layer;
    uint8_t sub_kind;
} CardDesc;

static void mb_foliage_card(Mb *m, const CardDesc *cd) {
    V3 f = v3_norm(cd->fwd);
    V3 uh = cd->up_hint;
    if (fabsf(v3_dot(f, uh)) > 0.96f) {
        uh = fabsf(f.x) < 0.8f ? v3(1.0f, 0.0f, 0.0f) : v3(0.0f, 0.0f, 1.0f);
    }
    V3 r = v3_norm(v3_cross(f, uh));
    V3 u = v3_cross(r, f); /* (r, f, u) right-handed: cross(r, f) = +u */
    if (fabsf(cd->roll) > 1e-5f) {
        r = v3_rot_axis(r, f, cd->roll);
        u = v3_rot_axis(u, f, cd->roll);
    }

    V3 gp[3][3];
    for (int iy = 0; iy < 3; iy++) {
        float s = (float)iy * 0.5f; /* 0 = stem, 0.5 = mid, 1 = tip */
        float lift = cd->arch * (4.0f * s * (1.0f - s)) + cd->droop * (s * s);
        for (int ix = 0; ix < 3; ix++) {
            float tx = (float)ix - 1.0f; /* -1, 0, +1 */
            float cup = cd->camber * fabsf(tx);
            gp[iy][ix] = v3_add(cd->stem,
                         v3_add(v3_mul(f, s * cd->length),
                         v3_add(v3_mul(r, tx * cd->width * 0.5f),
                                v3_mul(u, lift + cup))));
        }
    }

    uint32_t base = m->vcount - m->sliceBaseV;
    const uint8_t fl = (uint8_t)(WV5_FLAG_FOLIAGE_CARD | WV5_FLAG_TWO_SIDED);
    for (int iy = 0; iy < 3; iy++) {
        float s = (float)iy * 0.5f;
        float uv_v = 0.99f - s * 0.98f; /* stem at bottom v~1, tip at top v~0 */
        V3 tint = v3_lerp(cd->tint_stem, cd->tint_tip, s);
        float ao = lerpf(cd->ao_stem, cd->ao_tip, s);
        float ww = lerpf(cd->wind_stem, cd->wind_tip, s);
        for (int ix = 0; ix < 3; ix++) {
            float uv_u = (float)ix * 0.5f;
            V3 dp_du = (ix == 0) ? v3_sub(gp[iy][1], gp[iy][0])
                     : (ix == 2) ? v3_sub(gp[iy][2], gp[iy][1])
                                 : v3_sub(gp[iy][2], gp[iy][0]);
            V3 dp_ds = (iy == 0) ? v3_sub(gp[1][ix], gp[0][ix])
                     : (iy == 2) ? v3_sub(gp[2][ix], gp[1][ix])
                                 : v3_sub(gp[2][ix], gp[0][ix]);
            V3 gn = v3_norm_or(v3_cross(dp_du, dp_ds), u);
            if (gn.y < -0.25f) gn = v3_mul(gn, -1.0f);
            V3 sn = v3_add(v3_sub(gp[iy][ix], cd->canopy_center), v3(0.0f, cd->up_bias, 0.0f));
            sn = v3_norm_or(sn, v3(0.0f, 1.0f, 0.0f));
            V3 nrm = v3_norm(v3_lerp(gn, sn, cd->sphere_blend));
            /* +v points from tip toward stem (-dp_ds). */
            (void)mb_push_v(m, gp[iy][ix], nrm, v2(uv_u, uv_v),
                            dp_du, v3_mul(dp_ds, -1.0f),
                            tint, ao, cd->fol_layer, cd->sub_kind, ww, fl, 1.0f);
        }
    }
    for (int iy = 0; iy < 2; iy++) {
        for (int ix = 0; ix < 2; ix++) {
            uint32_t i00 = base + (uint32_t)(iy * 3 + ix);
            uint32_t i10 = i00 + 1u;
            uint32_t i01 = i00 + 3u;
            uint32_t i11 = i01 + 1u;
            mb_push_tri_idx(m, i00, i10, i11);
            mb_push_tri_idx(m, i00, i11, i01);
        }
    }
}

/* ============================================================================
 * (a) PROP_PINE — Alpine Pine (fluted trunk, roots, 16 branches, 64 bough cards)
 * ============================================================================ */

static V3 pine_trunk_pos(float y) {
    float t = clampf((y + 0.35f) / 9.30f, 0.0f, 1.0f);
    return v3(sinf(t * 2.6f) * 0.09f * t,
              y,
              cosf(t * 2.1f + 0.4f) * 0.06f * t - 0.02f * t);
}

static void build_pine(Mb *m, WorldMeshSliceV5 *out_op, WorldMeshSliceV5 *out_fol) {
    uint32_t rng = 0x51A7E001u;
    const MatSpec bark = { PBR_MAT_BARK_PINE, WV5_SUB_DEFAULT, 0u, v3(0.96f, 0.92f, 0.89f) };

    /* Opaque: trunk + 5 flared roots + 16 angled woody branches. */
    mb_begin_slice(m);
    {
        static const float ys[10] = { -0.35f, 0.05f, 0.55f, 1.45f, 2.60f, 3.90f, 5.20f, 6.50f, 7.80f, 8.95f };
        static const float rs[10] = {  0.46f, 0.38f, 0.31f, 0.27f, 0.24f, 0.20f, 0.16f, 0.12f, 0.075f, 0.032f };
        static const float fl[10] = {  0.22f, 0.19f, 0.12f, 0.06f, 0.03f, 0.02f, 0.01f, 0.00f, 0.00f, 0.00f };
        SpinePt sp[10];
        for (int i = 0; i < 10; i++) {
            float t = (float)i / 9.0f;
            sp[i] = (SpinePt){
                .pos   = pine_trunk_pos(ys[i]),
                .r     = rs[i],
                .wind  = t * t * 0.28f,
                .ao    = lerpf(0.48f, 0.90f, smooth01((ys[i] + 0.1f) / 2.2f)),
                .flute = fl[i],
            };
        }
        mb_curved_tube(m, sp, 10, 9, 5, 0.3f, 2.0f, 0.65f, bark, true);

        /* 5 flared buttress roots. */
        for (int i = 0; i < 5; i++) {
            float ang = (float)i * (WV5_TAU / 5.0f) + rng_range(&rng, -0.22f, 0.22f);
            float reach = rng_range(&rng, 0.70f, 0.92f);
            V3 dir = v3(cosf(ang), 0.0f, sinf(ang));
            SpinePt rp[3] = {
                { v3_add(v3(0.0f, 0.52f, 0.0f), v3_mul(dir, 0.16f)), 0.14f, 0.0f, 0.62f, 0.0f },
                { v3_add(v3(0.0f, 0.10f, 0.0f), v3_mul(dir, reach * 0.58f)), 0.10f, 0.0f, 0.52f, 0.0f },
                { v3_add(v3(0.0f, -0.32f, 0.0f), v3_mul(dir, reach)), 0.045f, 0.0f, 0.38f, 0.0f },
            };
            mb_curved_tube(m, rp, 3, 5, 0, 0.0f, 1.0f, 1.1f, bark, false);
        }

        /* 16 angled, slightly drooping-then-upturned woody branches. */
        const float golden = 2.3999632f;
        for (int i = 0; i < 16; i++) {
            float t = (float)i / 15.0f;
            float y = lerpf(1.75f, 7.15f, t) + rng_range(&rng, -0.14f, 0.14f);
            float ang = (float)i * golden + rng_range(&rng, -0.25f, 0.25f);
            float len = lerpf(1.65f, 0.62f, t) * rng_range(&rng, 0.90f, 1.12f);
            float r0 = lerpf(0.068f, 0.028f, t);
            V3 o = pine_trunk_pos(y);
            V3 dir = v3(cosf(ang), 0.0f, sinf(ang));
            float mid_dy = lerpf(-0.26f, 0.06f, t);
            float tip_dy = lerpf(-0.22f, 0.22f, t);
            SpinePt bp[3] = {
                { o, r0, 0.08f + t * 0.18f, 0.45f, 0.0f },
                { v3_add(o, v3_add(v3_mul(dir, len * 0.55f), v3(0.0f, mid_dy, 0.0f))),
                  r0 * 0.62f, 0.18f + t * 0.25f, 0.58f, 0.0f },
                { v3_add(o, v3_add(v3_mul(dir, len), v3(0.0f, tip_dy, 0.0f))),
                  r0 * 0.24f, 0.32f + t * 0.32f, 0.72f, 0.0f },
            };
            mb_curved_tube(m, bp, 3, 5, 0, 0.0f, 1.0f, 1.4f, bark, true);
        }
    }
    *out_op = mb_end_slice(m);

    /* Foliage: 7 organic whorls (60 cards) + 4 crown-leader spire cards = 64 cards. */
    mb_begin_slice(m);
    {
        static const int   w_cnt[7] = { 11,    10,    10,    9,     8,     7,     5 };
        static const float w_y[7]   = { 1.85f, 2.85f, 3.85f, 4.85f, 5.85f, 6.85f, 7.80f };
        static const float w_len[7] = { 2.35f, 2.18f, 1.98f, 1.72f, 1.42f, 1.12f, 0.86f };
        static const float w_wid[7] = { 1.72f, 1.62f, 1.48f, 1.32f, 1.12f, 0.92f, 0.74f };
        static const float w_pit[7] = { -0.24f, -0.18f, -0.12f, -0.05f, 0.04f, 0.16f, 0.32f };

        for (int w = 0; w < 7; w++) {
            float wt = (float)w / 6.0f;
            float base_ang = (float)w * 1.17f;
            int cnt = w_cnt[w];
            for (int i = 0; i < cnt; i++) {
                bool is_cross = (i & 1) == 1;
                float ang = base_ang + ((float)i / (float)cnt) * WV5_TAU + rng_range(&rng, -0.18f, 0.18f);
                float y = w_y[w] + rng_range(&rng, -0.22f, 0.24f) + (is_cross ? 0.14f : 0.0f);
                V3 tp = pine_trunk_pos(y);
                V3 rad = v3(cosf(ang), 0.0f, sinf(ang));
                float pitch = w_pit[w] + rng_range(&rng, -0.12f, 0.14f) + (is_cross ? 0.10f : -0.04f);
                V3 fwd = v3_norm(v3_add(v3_mul(rad, cosf(pitch)), v3(0.0f, sinf(pitch), 0.0f)));
                float len = w_len[w] * rng_range(&rng, 0.88f, 1.12f) * (is_cross ? 0.88f : 1.04f);
                float wid = w_wid[w] * rng_range(&rng, 0.90f, 1.10f);
                float roll = (is_cross ? ((i % 4 == 1) ? 0.58f : -0.58f) : 0.0f)
                           + rng_range(&rng, -0.22f, 0.22f);
                float warm = lerpf(0.90f, 1.00f, wt) + rng_range(&rng, -0.04f, 0.04f);
                CardDesc cd = {
                    .stem          = v3_add(tp, v3_mul(rad, lerpf(0.18f, 0.06f, wt))),
                    .fwd           = fwd,
                    .up_hint       = v3(0.0f, 1.0f, 0.0f),
                    .roll          = roll,
                    .width         = wid,
                    .length        = len,
                    .arch          = len * 0.09f,
                    .droop         = -len * lerpf(0.18f, 0.06f, wt),
                    .camber        = -wid * 0.13f,
                    .canopy_center = v3(tp.x, y - 0.85f, tp.z),
                    .sphere_blend  = 0.72f,
                    .up_bias       = 1.15f,
                    .tint_stem     = v3(0.76f, 0.84f, 0.82f),
                    .tint_tip      = v3(clampf(warm, 0.82f, 1.0f),
                                        clampf(warm * 0.99f, 0.84f, 1.0f),
                                        clampf(0.86f + wt * 0.06f, 0.80f, 0.96f)),
                    .ao_stem       = lerpf(0.38f, 0.56f, wt),
                    .ao_tip        = lerpf(0.88f, 1.00f, wt),
                    .wind_stem     = 0.14f + wt * 0.30f,
                    .wind_tip      = 0.42f + wt * 0.52f,
                    .fol_layer     = FOL_PINE_BOUGH,
                    .sub_kind      = (wt > 0.55f) ? WV5_SUB_CANOPY_TIP : WV5_SUB_DEFAULT,
                };
                mb_foliage_card(m, &cd);
            }
        }
        /* 4 upright crossed crown-leader spire cards reaching y ~ 9.65 m. */
        V3 top = pine_trunk_pos(8.35f);
        for (int i = 0; i < 4; i++) {
            float ang = (float)i * (WV5_PI * 0.5f) + 0.35f;
            V3 rad = v3(cosf(ang), 0.0f, sinf(ang));
            CardDesc cd = {
                .stem          = v3_add(top, v3(0.0f, (i & 1) ? 0.12f : -0.05f, 0.0f)),
                .fwd           = v3_norm(v3_add(v3_mul(rad, 0.28f), v3(0.0f, 0.96f, 0.0f))),
                .up_hint       = rad,
                .roll          = 0.0f,
                .width         = 0.68f,
                .length        = 1.28f,
                .arch          = 0.05f,
                .droop         = -0.04f,
                .camber        = -0.08f,
                .canopy_center = v3(top.x, 7.8f, top.z),
                .sphere_blend  = 0.80f,
                .up_bias       = 1.40f,
                .tint_stem     = v3(0.86f, 0.90f, 0.84f),
                .tint_tip      = v3(1.00f, 1.00f, 0.90f),
                .ao_stem       = 0.65f,
                .ao_tip        = 1.00f,
                .wind_stem     = 0.50f,
                .wind_tip      = 0.98f,
                .fol_layer     = FOL_PINE_BOUGH,
                .sub_kind      = WV5_SUB_CANOPY_TIP,
            };
            mb_foliage_card(m, &cd);
        }
    }
    *out_fol = mb_end_slice(m);
}

/* ============================================================================
 * (b) PROP_AUTUMN — Birch/Maple (1 trunk -> 4 limbs -> 10 boughs, 72 cards)
 * ============================================================================ */

static void build_autumn(Mb *m, WorldMeshSliceV5 *out_op, WorldMeshSliceV5 *out_fol) {
    uint32_t rng = 0xA070B17Cu;
    const MatSpec birch = { PBR_MAT_BARK_BIRCH, WV5_SUB_DEFAULT, 0u, v3(0.98f, 0.96f, 0.93f) };
    V3 bough_tips[12];
    int n_lobes = 0;

    mb_begin_slice(m);
    {
        /* Graceful slightly-leaning trunk (-0.35..3.25 m). */
        SpinePt tr[7] = {
            { v3( 0.00f, -0.35f,  0.00f), 0.43f, 0.00f, 0.48f, 0.16f },
            { v3( 0.01f,  0.10f,  0.00f), 0.35f, 0.00f, 0.62f, 0.11f },
            { v3( 0.04f,  0.75f,  0.02f), 0.30f, 0.02f, 0.78f, 0.04f },
            { v3( 0.06f,  1.45f,  0.03f), 0.27f, 0.05f, 0.88f, 0.02f },
            { v3( 0.04f,  2.15f,  0.01f), 0.24f, 0.10f, 0.90f, 0.00f },
            { v3( 0.00f,  2.75f, -0.02f), 0.20f, 0.15f, 0.84f, 0.00f },
            { v3(-0.02f,  3.30f, -0.03f), 0.15f, 0.20f, 0.76f, 0.00f },
        };
        mb_curved_tube(m, tr, 7, 8, 4, 0.7f, 2.0f, 0.72f, birch, true);

        /* 4 flared surface roots. */
        for (int i = 0; i < 4; i++) {
            float ang = (float)i * (WV5_PI * 0.5f) + 0.45f + rng_range(&rng, -0.2f, 0.2f);
            V3 d = v3(cosf(ang), 0.0f, sinf(ang));
            SpinePt rp[3] = {
                { v3_add(v3(0.0f, 0.45f, 0.0f), v3_mul(d, 0.15f)), 0.13f, 0.0f, 0.60f, 0.0f },
                { v3_add(v3(0.0f, 0.08f, 0.0f), v3_mul(d, 0.44f)), 0.09f, 0.0f, 0.50f, 0.0f },
                { v3_add(v3(0.0f, -0.30f, 0.0f), v3_mul(d, 0.74f)), 0.04f, 0.0f, 0.38f, 0.0f },
            };
            mb_curved_tube(m, rp, 3, 5, 0, 0.0f, 1.0f, 1.1f, birch, false);
        }

        /* 4 primary limbs. */
        static const float l_ang[4]  = { 0.35f, 1.92f, 3.48f, 5.05f };
        static const float l_y0[4]   = { 2.15f, 2.45f, 2.65f, 2.95f };
        static const float l_y1[4]   = { 4.35f, 4.70f, 4.55f, 5.15f };
        static const float l_rad[4]  = { 1.32f, 1.18f, 1.28f, 0.92f };
        V3 limb_mid[4], limb_end[4];
        for (int i = 0; i < 4; i++) {
            V3 d = v3(cosf(l_ang[i]), 0.0f, sinf(l_ang[i]));
            V3 p0 = v3(0.02f, l_y0[i], 0.0f);
            V3 p1 = v3_add(v3(0.0f, lerpf(l_y0[i], l_y1[i], 0.38f), 0.0f), v3_mul(d, l_rad[i] * 0.36f));
            V3 p2 = v3_add(v3(0.0f, lerpf(l_y0[i], l_y1[i], 0.72f), 0.0f), v3_mul(d, l_rad[i] * 0.74f));
            V3 p3 = v3_add(v3(0.0f, l_y1[i], 0.0f), v3_mul(d, l_rad[i]));
            SpinePt lp[4] = {
                { p0, 0.145f, 0.14f, 0.72f, 0.0f },
                { p1, 0.115f, 0.22f, 0.70f, 0.0f },
                { p2, 0.088f, 0.30f, 0.64f, 0.0f },
                { p3, 0.062f, 0.38f, 0.58f, 0.0f },
            };
            mb_curved_tube(m, lp, 4, 6, 0, 0.0f, 1.2f, 1.0f, birch, true);
            limb_mid[i] = p2;
            limb_end[i] = p3;
        }

        /* 10 secondary boughs (2 off each of 4 primary limbs + 2 rising central crown boughs). */
        for (int i = 0; i < 4; i++) {
            for (int s = 0; s < 2; s++) {
                float side = (s == 0) ? -0.58f : 0.62f;
                float ang = l_ang[i] + side + rng_range(&rng, -0.15f, 0.15f);
                V3 d = v3(cosf(ang), 0.0f, sinf(ang));
                V3 start = (s == 0) ? limb_mid[i] : limb_end[i];
                float reach = (s == 0) ? 0.92f : 0.78f;
                float rise  = (s == 0) ? 0.68f : 0.86f;
                V3 mid = v3_add(start, v3_add(v3_mul(d, reach * 0.52f), v3(0.0f, rise * 0.62f, 0.0f)));
                V3 tip = v3_add(start, v3_add(v3_mul(d, reach), v3(0.0f, rise, 0.0f)));
                SpinePt bp[3] = {
                    { start, 0.062f, 0.34f, 0.60f, 0.0f },
                    { mid,   0.042f, 0.44f, 0.58f, 0.0f },
                    { tip,   0.022f, 0.54f, 0.62f, 0.0f },
                };
                mb_curved_tube(m, bp, 3, 5, 0, 0.0f, 1.0f, 1.3f, birch, true);
                bough_tips[n_lobes++] = tip;
            }
        }
        for (int c = 0; c < 2; c++) {
            float ang = (c == 0) ? 0.9f : 4.0f;
            V3 d = v3(cosf(ang), 0.0f, sinf(ang));
            V3 start = v3(-0.02f, 3.15f, -0.03f);
            V3 mid = v3_add(v3(0.0f, 4.75f, 0.0f), v3_mul(d, 0.35f));
            V3 tip = v3_add(v3(0.0f, (c == 0) ? 6.05f : 5.75f, 0.0f), v3_mul(d, 0.55f));
            SpinePt bp[3] = {
                { start, 0.095f, 0.22f, 0.68f, 0.0f },
                { mid,   0.058f, 0.38f, 0.60f, 0.0f },
                { tip,   0.026f, 0.56f, 0.65f, 0.0f },
            };
            mb_curved_tube(m, bp, 3, 5, 0, 0.0f, 1.0f, 1.2f, birch, true);
            bough_tips[n_lobes++] = tip;
        }
        /* 2 extra virtual crown/heart fill centers (no extra wood needed). */
        bough_tips[n_lobes++] = v3(0.08f, 6.25f, -0.10f);
        bough_tips[n_lobes++] = v3(-0.05f, 4.85f, 0.05f);
    }
    *out_op = mb_end_slice(m);

    /* Foliage: 12 lobes x 6 puffed, crossed, curved leaf cards = 72 cards! */
    mb_begin_slice(m);
    {
        static const V3 palette[4] = {
            { 1.00f, 0.96f, 0.86f }, /* sunlit honey-gold */
            { 1.00f, 0.89f, 0.78f }, /* golden-amber */
            { 0.98f, 0.82f, 0.74f }, /* burnt-orange */
            { 0.95f, 0.78f, 0.76f }, /* warm crimson-russet */
        };
        const V3 crown_center = v3(0.0f, 4.95f, 0.0f);
        for (int l = 0; l < n_lobes; l++) {
            V3 lc = bough_tips[l];
            V3 out_dir = v3_norm_or(v3_sub(lc, crown_center), v3(0.0f, 1.0f, 0.0f));
            bool is_top = (lc.y > 5.6f);
            bool is_core = (l == n_lobes - 1);
            for (int k = 0; k < 6; k++) {
                float az = (float)k * (WV5_TAU / 6.0f) + (float)l * 0.73f + rng_range(&rng, -0.28f, 0.28f);
                float el = (k < 4) ? rng_range(&rng, -0.20f, 0.55f) : rng_range(&rng, 0.45f, 1.12f);
                V3 dir = v3(cosf(az) * cosf(el), sinf(el), sinf(az) * cosf(el));
                dir = v3_norm(v3_lerp(dir, out_dir, is_core ? 0.0f : 0.30f));
                float sz = (is_core ? 1.65f : (is_top ? 1.38f : 1.48f)) * rng_range(&rng, 0.86f, 1.14f);
                V3 stem = v3_sub(lc, v3_mul(dir, sz * 0.36f));
                stem = v3_add(stem, v3(rng_range(&rng, -0.18f, 0.18f),
                                       rng_range(&rng, -0.14f, 0.16f),
                                       rng_range(&rng, -0.18f, 0.18f)));
                V3 col = palette[(l + k) & 3];
                float ht = clampf((lc.y - 3.6f) / 3.0f, 0.0f, 1.0f);
                V3 blend_center = v3_lerp(crown_center, lc, 0.38f);
                CardDesc cd = {
                    .stem          = stem,
                    .fwd           = dir,
                    .up_hint       = (k & 1) ? v3(0.0f, 1.0f, 0.0f) : v3_norm(v3(-sinf(az), 0.75f, cosf(az))),
                    .roll          = rng_range(&rng, -0.85f, 0.85f),
                    .width         = sz * 0.96f,
                    .length        = sz,
                    .arch          = sz * 0.14f,
                    .droop         = -sz * 0.10f,
                    .camber        = -sz * 0.16f,
                    .canopy_center = blend_center,
                    .sphere_blend  = 0.86f,
                    .up_bias       = 0.85f,
                    .tint_stem     = v3_mul(col, 0.84f),
                    .tint_tip      = v3(clampf(col.x * (0.96f + 0.06f * ht), 0.0f, 1.0f),
                                        clampf(col.y * (0.95f + 0.07f * ht), 0.0f, 1.0f),
                                        clampf(col.z * (0.94f + 0.06f * ht), 0.0f, 1.0f)),
                    .ao_stem       = is_core ? 0.42f : lerpf(0.50f, 0.68f, ht),
                    .ao_tip        = is_core ? 0.76f : lerpf(0.90f, 1.00f, ht),
                    .wind_stem     = 0.28f + ht * 0.26f,
                    .wind_tip      = 0.56f + ht * 0.40f,
                    .fol_layer     = FOL_AUTUMN_CLUSTER,
                    .sub_kind      = is_top ? WV5_SUB_CANOPY_TIP : WV5_SUB_DEFAULT,
                };
                mb_foliage_card(m, &cd);
            }
        }
    }
    *out_fol = mb_end_slice(m);
}

/* ============================================================================
 * (c) PROP_BOULDER — 2x Subdivided Icosahedron (320 tris), Stratified & Faceted
 * ============================================================================ */

static V3 sculpt_boulder_pt(V3 d, float *out_ao) {
    /* Base ellipsoid matching host_mac.m / sim.blood (center y=0.52). */
    float n1 = sinf(d.x * 3.4f + 1.1f) * cosf(d.z * 3.1f - 0.7f);
    float n2 = sinf(d.y * 4.8f + d.x * 2.3f + 2.4f) * cosf(d.z * 2.7f + 0.5f);
    float n3 = sinf(d.x * 7.3f - d.y * 6.1f + d.z * 5.7f);
    /* Tilted sedimentary/alpine strata ledges. */
    float sy = d.y * 0.94f + d.x * 0.26f - d.z * 0.18f;
    float strata_wave = sinf(sy * 11.5f + n1 * 0.65f);
    float strata = 0.065f * (strata_wave + 0.35f * sinf(sy * 23.0f));

    float scale = 1.0f + 0.16f * n1 + 0.08f * n2 + 0.03f * n3 + strata;
    V3 p = v3(d.x * 1.06f * scale, d.y * 0.74f * scale, d.z * 0.94f * scale);

    /* 7 crisp flat-ish fracture cleavage planes. */
    static const float planes[7][4] = {
        {  0.78f,  0.48f,  0.40f, 0.80f },
        { -0.82f,  0.36f,  0.44f, 0.82f },
        {  0.22f,  0.86f, -0.46f, 0.62f },
        { -0.35f,  0.62f, -0.70f, 0.76f },
        {  0.54f, -0.18f, -0.82f, 0.84f },
        { -0.18f,  0.22f,  0.96f, 0.82f },
        {  0.10f,  0.98f,  0.16f, 0.64f },
    };
    for (int i = 0; i < 7; i++) {
        V3 pn = v3_norm(v3(planes[i][0], planes[i][1], planes[i][2]));
        float dist = v3_dot(p, pn) - planes[i][3];
        if (dist > 0.0f) {
            p = v3_sub(p, v3_mul(pn, dist * 0.78f));
        }
    }
    /* Seat underside gently into the ground. */
    if (p.y < -0.58f) p.y = -0.58f + (p.y + 0.58f) * 0.25f;
    V3 wp = v3(p.x, p.y + 0.52f, p.z);

    float ground_ao = lerpf(0.52f, 1.0f, smooth01((wp.y + 0.08f) / 0.85f));
    float groove_ao = 0.90f + 0.10f * strata_wave;
    *out_ao = clampf(ground_ao * groove_ao, 0.42f, 1.0f);
    return wp;
}

static V2 box_uv(V3 p, V3 fn, float scale) {
    float ax = fabsf(fn.x), ay = fabsf(fn.y), az = fabsf(fn.z);
    if (ay >= ax && ay >= az) return v2(p.x * scale, p.z * scale);
    if (ax >= az)             return v2(p.z * scale, p.y * scale);
    return v2(p.x * scale, p.y * scale);
}

static void build_boulder(Mb *m, WorldMeshSliceV5 *out_op) {
    const float phi = 1.61803398875f;
    const V3 iv[12] = {
        v3_norm(v3(-1, phi, 0)), v3_norm(v3(1, phi, 0)), v3_norm(v3(-1, -phi, 0)), v3_norm(v3(1, -phi, 0)),
        v3_norm(v3(0, -1, phi)), v3_norm(v3(0, 1, phi)), v3_norm(v3(0, -1, -phi)), v3_norm(v3(0, 1, -phi)),
        v3_norm(v3(phi, 0, -1)), v3_norm(v3(phi, 0, 1)), v3_norm(v3(-phi, 0, -1)), v3_norm(v3(-phi, 0, 1)),
    };
    static const int f[20][3] = {
        {0,11,5},{0,5,1},{0,1,7},{0,7,10},{0,10,11},
        {1,5,9},{5,11,4},{11,10,2},{10,7,6},{7,1,8},
        {3,9,4},{3,4,2},{3,2,6},{3,6,8},{3,8,9},
        {4,9,5},{2,4,11},{6,2,10},{8,6,7},{9,8,1},
    };
    const V3 center = v3(0.0f, 0.52f, 0.0f);

    mb_begin_slice(m);
    for (int i = 0; i < 20; i++) {
        V3 a = iv[f[i][0]], b = iv[f[i][1]], c = iv[f[i][2]];
        V3 ab = v3_norm(v3_add(a, b)), bc = v3_norm(v3_add(b, c)), ca = v3_norm(v3_add(c, a));
        V3 l1[4][3] = { {a, ab, ca}, {b, bc, ab}, {c, ca, bc}, {ab, bc, ca} };
        for (int s1 = 0; s1 < 4; s1++) {
            V3 x = l1[s1][0], y = l1[s1][1], z = l1[s1][2];
            V3 xy = v3_norm(v3_add(x, y)), yz = v3_norm(v3_add(y, z)), zx = v3_norm(v3_add(z, x));
            V3 l2[4][3] = { {x, xy, zx}, {y, yz, xy}, {z, zx, yz}, {xy, yz, zx} };
            for (int s2 = 0; s2 < 4; s2++) {
                V3 da = l2[s2][0], db = l2[s2][1], dc = l2[s2][2];
                float aoa, aob, aoc;
                V3 pa = sculpt_boulder_pt(da, &aoa);
                V3 pb = sculpt_boulder_pt(db, &aob);
                V3 pc = sculpt_boulder_pt(dc, &aoc);
                V3 fn = v3_cross(v3_sub(pb, pa), v3_sub(pc, pa));
                V3 mid = v3_sub(v3_mul(v3_add(v3_add(pa, pb), pc), 1.0f / 3.0f), center);
                if (v3_dot(fn, mid) < 0.0f) {
                    V3 tp = pb; pb = pc; pc = tp;
                    V3 td = db; db = dc; dc = td;
                    float ta = aob; aob = aoc; aoc = ta;
                    fn = v3_mul(fn, -1.0f);
                }
                fn = v3_norm(fn);
                V3 na = v3_norm(v3_lerp(fn, da, 0.20f));
                V3 nb = v3_norm(v3_lerp(fn, db, 0.20f));
                V3 nc = v3_norm(v3_lerp(fn, dc, 0.20f));
                V2 uva = box_uv(pa, fn, 0.58f);
                V2 uvb = box_uv(pb, fn, 0.58f);
                V2 uvc = box_uv(pc, fn, 0.58f);
                float top_k = smooth01((fn.y - 0.55f) / 0.35f);
                MatSpec ms = {
                    PBR_MAT_CLIFF_ROCK,
                    WV5_SUB_DEFAULT,
                    0u,
                    v3_lerp(v3(0.95f, 0.96f, 0.98f), v3(0.93f, 0.97f, 0.90f), top_k),
                };
                mb_tri_uv(m, pa, pb, pc, na, nb, nc, uva, uvb, uvc,
                          aoa, aob, aoc, ms, 0.0f, 1.0f, 1.0f, 1.0f);
            }
        }
    }
    *out_op = mb_end_slice(m);
}

/* ============================================================================
 * (d) PROP_ARCH — Monumental Carved Ashlar Trilithon
 *     Pillars at x = +/-3.15 m, clear open span = 4.46 m (|x| >= 2.23 m),
 *     local crown y = 8.80 m (= 14.0 m world crown on the 5.2 m arch knoll).
 * ============================================================================ */

static V3 ashlar_tint(uint32_t *rng) {
    static const V3 pal[4] = {
        { 1.00f, 0.97f, 0.92f }, /* warm ivory */
        { 0.96f, 0.91f, 0.83f }, /* pale ochre */
        { 0.90f, 0.89f, 0.87f }, /* weathered grey */
        { 0.95f, 0.93f, 0.88f }, /* buff limestone */
    };
    V3 c = pal[rng_next(rng) & 3u];
    float j = rng_range(rng, 0.95f, 1.03f);
    return v3(clampf(c.x * j, 0.0f, 1.0f),
              clampf(c.y * j, 0.0f, 1.0f),
              clampf(c.z * j, 0.0f, 1.0f));
}

static void build_arch(Mb *m, WorldMeshSliceV5 *out_op) {
    uint32_t rng = 0xA2C47005u;
    const float px = 3.15f;
    const MatSpec mortar = { PBR_MAT_ASHLAR_STONE, WV5_SUB_DEFAULT, 0u, v3(0.56f, 0.53f, 0.48f) };
    const MatSpec bronze = { PBR_MAT_FORGED_METAL, WV5_SUB_RUNE_TRIM, 0u, v3(0.95f, 0.80f, 0.50f) };
    const MatSpec rune   = { PBR_MAT_FORGED_METAL, WV5_SUB_RUNE_TRIM, WV5_FLAG_EMISSIVE, v3(1.00f, 0.86f, 0.52f) };
    const MatSpec moss   = { PBR_MAT_MOSS, WV5_SUB_MOSS_CAP, 0u, v3(0.94f, 0.98f, 0.88f) };

    mb_begin_slice(m);

    for (int s = -1; s <= 1; s += 2) {
        const float sf = (float)s;
        const float x = sf * px;

        /* 2-tier stepped beveled plinth; inner edge stays at |x| = 2.23 m (4.46 m open span). */
        MatSpec p0m = { PBR_MAT_ASHLAR_STONE, WV5_SUB_DEFAULT, 0u, ashlar_tint(&rng) };
        mb_beveled_box_rot(m, v3(x + sf * 0.08f, -0.45f, 0.0f), 0.0f, 0.0f,
                           1.00f, 1.08f, 0.98f, 1.04f, 0.53f, 0.055f,
                           p0m, 0.52f, 0.78f, 0.45f, v2(rng_f01(&rng), rng_f01(&rng)));
        MatSpec p1m = { PBR_MAT_ASHLAR_STONE, WV5_SUB_DEFAULT, 0u, ashlar_tint(&rng) };
        mb_beveled_box_rot(m, v3(x, 0.08f, 0.0f), 0.0f, 0.0f,
                           0.92f, 0.94f, 0.88f, 0.88f, 0.47f, 0.05f,
                           p1m, 0.68f, 0.88f, 0.45f, v2(rng_f01(&rng), rng_f01(&rng)));

        /* Recessed dark mortar core so zero daylight leaks between ashlar courses. */
        mb_beveled_box_rot(m, v3(x, 0.52f, 0.0f), 0.0f, 0.0f,
                           0.76f, 0.70f, 0.57f, 0.55f, 6.08f, 0.02f,
                           mortar, 0.35f, 0.45f, 0.5f, v2(0.0f, 0.0f));

        /* 9 courses of individual beveled, slightly-offset running-bond ashlar blocks. */
        const int courses = 9;
        const float y_start = 0.55f, y_end = 6.55f;
        const float ch = (y_end - y_start) / (float)courses;
        const float gap = 0.022f;
        for (int c = 0; c < courses; c++) {
            float t0 = (float)c / (float)courses;
            float t1 = (float)(c + 1) / (float)courses;
            float hx0 = lerpf(0.85f, 0.66f, t0);
            float hx1 = lerpf(0.85f, 0.66f, t1);
            float hz0 = lerpf(0.79f, 0.63f, t0);
            float hz1 = lerpf(0.79f, 0.63f, t1);
            float yc = y_start + (float)c * ch + gap * 0.5f;
            float bh = ch - gap;
            float ao_b = lerpf(0.74f, 0.90f, t0);
            float ao_t = lerpf(0.82f, 0.96f, t1);

            if ((c & 1) == 0) {
                /* Split along X into 2 staggered blocks (keep inner face >= 2.23 m). */
                float split = rng_range(&rng, -0.14f, 0.14f);
                for (int b = 0; b < 2; b++) {
                    float x_lo = (b == 0) ? -hx0 : split + gap * 0.5f;
                    float x_hi = (b == 0) ? split - gap * 0.5f : hx0;
                    float bx = 0.5f * (x_lo + x_hi);
                    float bhx = 0.5f * (x_hi - x_lo);
                    float jz = rng_range(&rng, -0.016f, 0.016f);
                    float jx = rng_range(&rng, -0.010f, 0.010f);
                    float cx = x + bx + jx;
                    /* Clamp so inner face never narrows the 4.46 m open span. */
                    if (s > 0 && cx - bhx < 2.235f) cx = 2.235f + bhx;
                    if (s < 0 && cx + bhx > -2.235f) cx = -2.235f - bhx;
                    MatSpec bm = { PBR_MAT_ASHLAR_STONE, WV5_SUB_DEFAULT, 0u, ashlar_tint(&rng) };
                    mb_beveled_box_rot(m, v3(cx, yc, jz),
                                       rng_range(&rng, -0.008f, 0.008f),
                                       rng_range(&rng, -0.006f, 0.006f),
                                       bhx, hz0, bhx * (hx1 / hx0), hz1,
                                       bh, 0.042f, bm, ao_b, ao_t, 0.48f,
                                       v2(rng_f01(&rng), rng_f01(&rng)));
                }
            } else {
                /* Split along Z into 2 staggered blocks. */
                float split = rng_range(&rng, -0.12f, 0.12f);
                for (int b = 0; b < 2; b++) {
                    float z_lo = (b == 0) ? -hz0 : split + gap * 0.5f;
                    float z_hi = (b == 0) ? split - gap * 0.5f : hz0;
                    float bz = 0.5f * (z_lo + z_hi);
                    float bhz = 0.5f * (z_hi - z_lo);
                    float jx = rng_range(&rng, -0.012f, 0.012f);
                    float cx = x + jx;
                    if (s > 0 && cx - hx0 < 2.235f) cx = 2.235f + hx0;
                    if (s < 0 && cx + hx0 > -2.235f) cx = -2.235f - hx0;
                    MatSpec bm = { PBR_MAT_ASHLAR_STONE, WV5_SUB_DEFAULT, 0u, ashlar_tint(&rng) };
                    mb_beveled_box_rot(m, v3(cx, yc, bz + rng_range(&rng, -0.012f, 0.012f)),
                                       rng_range(&rng, -0.008f, 0.008f),
                                       rng_range(&rng, -0.006f, 0.006f),
                                       hx0, bhz, hx1, bhz * (hz1 / hz0),
                                       bh, 0.042f, bm, ao_b, ao_t, 0.48f,
                                       v2(rng_f01(&rng), rng_f01(&rng)));
                }
            }
        }

        /* 3-tier carved pillar capital (6.55..7.20 m) + bronze necking collar. */
        mb_beveled_box_rot(m, v3(x, 6.53f, 0.0f), 0.0f, 0.0f,
                           0.70f, 0.67f, 0.70f, 0.67f, 0.09f, 0.018f,
                           bronze, 0.75f, 0.90f, 0.9f, v2(0.1f, 0.2f));
        MatSpec cap1 = { PBR_MAT_ASHLAR_STONE, WV5_SUB_DEFAULT, 0u, ashlar_tint(&rng) };
        mb_beveled_box_rot(m, v3(x, 6.62f, 0.0f), 0.0f, 0.0f,
                           0.74f, 0.71f, 0.89f, 0.84f, 0.32f, 0.04f,
                           cap1, 0.72f, 0.92f, 0.48f, v2(rng_f01(&rng), rng_f01(&rng)));
        MatSpec cap2 = { PBR_MAT_ASHLAR_STONE, WV5_SUB_DEFAULT, 0u, ashlar_tint(&rng) };
        mb_beveled_box_rot(m, v3(x, 6.94f, 0.0f), 0.0f, 0.0f,
                           0.96f, 0.90f, 0.95f, 0.89f, 0.26f, 0.042f,
                           cap2, 0.80f, 0.94f, 0.48f, v2(rng_f01(&rng), rng_f01(&rng)));

        /* Inlaid bronze-gold rune trim on front (+Z) and back (-Z) pillar faces. */
        for (int fz = -1; fz <= 1; fz += 2) {
            float zf = (float)fz;
            float z_bot = zf * (lerpf(0.79f, 0.63f, 0.14f) + 0.012f);
            float z_top = zf * (lerpf(0.79f, 0.63f, 0.90f) + 0.012f);
            mb_beveled_beam(m, v3(x, 1.40f, z_bot), v3(x, 5.95f, z_top),
                            0.042f, 0.018f, 0.006f, rune, 0.85f, 0.95f, 1.2f, v2(0.0f, 0.0f));
            for (int g = 0; g < 3; g++) {
                float gy = 2.15f + (float)g * 1.45f;
                float gt = (gy - 0.55f) / 6.0f;
                float gz = zf * (lerpf(0.79f, 0.63f, gt) + 0.014f);
                mb_beveled_beam(m, v3(x - 0.20f, gy - 0.16f, gz), v3(x, gy + 0.06f, gz),
                                0.028f, 0.016f, 0.005f, rune, 0.88f, 0.96f, 1.2f, v2(0.2f, 0.1f));
                mb_beveled_beam(m, v3(x + 0.20f, gy - 0.16f, gz), v3(x, gy + 0.06f, gz),
                                0.028f, 0.016f, 0.005f, rune, 0.88f, 0.96f, 1.2f, v2(0.4f, 0.1f));
            }
        }
    }

    /* Recessed lintel backing core (prevents light leaks between voussoirs). */
    mb_beveled_box_rot(m, v3(0.0f, 7.28f, 0.0f), 0.0f, 0.0f,
                       4.30f, 0.76f, 4.10f, 0.72f, 1.00f, 0.03f,
                       mortar, 0.42f, 0.55f, 0.5f, v2(0.0f, 0.0f));

    /* 6 flanking beveled slightly-arched lintel/voussoir blocks + 1 proud center keystone. */
    static const float vx0[6] = { -4.60f, -3.12f, -1.78f,  0.50f,  1.80f,  3.14f };
    static const float vx1[6] = { -3.15f, -1.81f, -0.50f,  1.77f,  3.11f,  4.60f };
    for (int i = 0; i < 6; i++) {
        float cx = 0.5f * (vx0[i] + vx1[i]);
        float hx = 0.5f * (vx1[i] - vx0[i]);
        float norm_x = clampf(fabsf(cx) / 4.2f, 0.0f, 1.0f);
        float arch_rise = (1.0f - norm_x * norm_x) * 0.12f;
        float roll = -cx * 0.008f;
        bool outer = (i == 0 || i == 5);
        float y0 = 7.20f + (outer ? 0.0f : arch_rise * 0.75f);
        float bh = (8.38f - y0) + rng_range(&rng, -0.02f, 0.02f);
        MatSpec lm = { PBR_MAT_ASHLAR_STONE, WV5_SUB_DEFAULT, 0u, ashlar_tint(&rng) };
        mb_beveled_box_rot(m, v3(cx, y0, rng_range(&rng, -0.015f, 0.015f)),
                           0.0f, roll,
                           hx, 0.91f, hx * (outer ? 0.94f : 0.99f), 0.85f,
                           bh, 0.055f, lm, 0.74f, 0.96f, 0.44f,
                           v2(rng_f01(&rng), rng_f01(&rng)));
    }

    /* Proud carved keystone at x = 0 (tapered wider at top, projecting in +/-Z). */
    {
        MatSpec km = { PBR_MAT_ASHLAR_STONE, WV5_SUB_DEFAULT, 0u, v3(1.00f, 0.98f, 0.93f) };
        mb_beveled_box_rot(m, v3(0.0f, 7.22f, 0.0f), 0.0f, 0.0f,
                           0.44f, 0.99f, 0.58f, 0.96f, 1.32f, 0.06f,
                           km, 0.78f, 1.00f, 0.46f, v2(0.25f, 0.15f));
        /* Inlaid bronze-gold diamond rune medallion centered at (0, 7.88, +/-gz). */
        const float k_s = 0.70710678f; /* sin(pi/4) = cos(pi/4) */
        for (int fz = -1; fz <= 1; fz += 2) {
            float gz = (float)fz * 0.985f;
            float h0 = 0.19f, h1 = 0.10f;
            mb_beveled_box_rot(m, v3(k_s * h0, 7.88f - k_s * h0, gz), 0.0f, WV5_PI * 0.25f,
                               h0, 0.025f, h0, 0.025f, h0 * 2.0f, 0.012f,
                               bronze, 0.85f, 0.98f, 1.5f, v2(0.0f, 0.0f));
            mb_beveled_box_rot(m, v3(k_s * h1, 7.88f - k_s * h1, gz + (float)fz * 0.016f), 0.0f, WV5_PI * 0.25f,
                               h1, 0.016f, h1, 0.016f, h1 * 2.0f, 0.008f,
                               rune, 0.95f, 1.00f, 1.5f, v2(0.5f, 0.5f));
        }
        /* Subtle horizontal bronze frieze strips along lintel shoulders. */
        for (int fz = -1; fz <= 1; fz += 2) {
            float gz = (float)fz * 0.885f;
            mb_beveled_box_rot(m, v3(-2.35f, 8.12f, gz), 0.0f, 0.0f,
                               1.55f, 0.02f, 1.55f, 0.02f, 0.065f, 0.008f,
                               bronze, 0.82f, 0.94f, 1.0f, v2(0.0f, 0.0f));
            mb_beveled_box_rot(m, v3( 2.35f, 8.12f, gz), 0.0f, 0.0f,
                               1.55f, 0.02f, 1.55f, 0.02f, 0.065f, 0.008f,
                               bronze, 0.82f, 0.94f, 1.0f, v2(0.3f, 0.0f));
        }
    }

    /* 3-block upper crown peaking at exact y = 8.80 m (14.0 m world on 5.2 m knoll). */
    {
        MatSpec cm0 = { PBR_MAT_ASHLAR_STONE, WV5_SUB_DEFAULT, 0u, ashlar_tint(&rng) };
        MatSpec cm1 = { PBR_MAT_ASHLAR_STONE, WV5_SUB_DEFAULT, 0u, ashlar_tint(&rng) };
        MatSpec cm2 = { PBR_MAT_ASHLAR_STONE, WV5_SUB_DEFAULT, 0u, ashlar_tint(&rng) };
        mb_beveled_box_rot(m, v3(-1.08f, 8.36f, 0.0f), 0.0f, 0.0f,
                           0.44f, 0.70f, 0.36f, 0.60f, 0.34f, 0.045f,
                           cm0, 0.82f, 0.98f, 0.48f, v2(0.1f, 0.4f));
        mb_beveled_box_rot(m, v3( 1.08f, 8.36f, 0.0f), 0.0f, 0.0f,
                           0.44f, 0.70f, 0.36f, 0.60f, 0.34f, 0.045f,
                           cm1, 0.82f, 0.98f, 0.48f, v2(0.6f, 0.2f));
        mb_beveled_box_rot(m, v3( 0.00f, 8.38f, 0.0f), 0.0f, 0.0f,
                           0.62f, 0.74f, 0.50f, 0.62f, 0.42f, 0.05f,
                           cm2, 0.84f, 1.00f, 0.48f, v2(0.3f, 0.7f));
    }

    /* Mossy top cushion slabs on the outer lintel shoulders (y <= 8.50 m). */
    mb_beveled_box_rot(m, v3(-3.05f, 8.36f, 0.05f), 0.03f, 0.0f,
                       1.15f, 0.74f, 0.98f, 0.62f, 0.11f, 0.04f,
                       moss, 0.80f, 1.00f, 0.65f, v2(0.1f, 0.2f));
    mb_beveled_box_rot(m, v3( 2.95f, 8.36f, -0.04f), -0.02f, 0.0f,
                       1.08f, 0.72f, 0.92f, 0.58f, 0.10f, 0.038f,
                       moss, 0.80f, 1.00f, 0.65f, v2(0.5f, 0.6f));
    mb_beveled_box_rot(m, v3(-1.08f, 8.69f, 0.0f), 0.0f, 0.0f,
                       0.32f, 0.52f, 0.24f, 0.42f, 0.07f, 0.025f,
                       moss, 0.84f, 1.00f, 0.75f, v2(0.3f, 0.1f));
    mb_beveled_box_rot(m, v3( 1.08f, 8.69f, 0.0f), 0.0f, 0.0f,
                       0.30f, 0.50f, 0.22f, 0.40f, 0.07f, 0.025f,
                       moss, 0.84f, 1.00f, 0.75f, v2(0.7f, 0.4f));

    *out_op = mb_end_slice(m);
}

/* ============================================================================
 * (e) PROP_STONE — Tapered Chiseled Megalith with Beveled Edges & Rune Groove
 * ============================================================================ */

static void build_stone(Mb *m, WorldMeshSliceV5 *out_op) {
    const MatSpec stone  = { PBR_MAT_ASHLAR_STONE, WV5_SUB_DEFAULT, 0u, v3(0.94f, 0.92f, 0.87f) };
    const MatSpec groove = { PBR_MAT_ASHLAR_STONE, WV5_SUB_DEFAULT, 0u, v3(0.52f, 0.50f, 0.46f) };
    const MatSpec rune   = { PBR_MAT_FORGED_METAL, WV5_SUB_RUNE_TRIM, WV5_FLAG_EMISSIVE, v3(1.00f, 0.85f, 0.50f) };

    mb_begin_slice(m);
    {
        /* 7-ring sculpted chamfered monolith (-0.42..3.40 m). */
        static const float ys[7]  = { -0.42f, 0.20f, 1.05f, 1.85f, 2.50f, 3.05f, 3.40f };
        static const float hxs[7] = {  0.64f, 0.59f, 0.54f, 0.49f, 0.44f, 0.30f, 0.14f };
        static const float hzs[7] = {  0.44f, 0.40f, 0.36f, 0.33f, 0.29f, 0.21f, 0.10f };
        static const float chs[7] = {  0.11f, 0.10f, 0.10f, 0.09f, 0.09f, 0.07f, 0.04f };
        static const float oxs[7] = {  0.00f, 0.01f, -0.01f, 0.02f, 0.04f, 0.05f, 0.04f };
        static const float aos[7] = {  0.48f, 0.68f, 0.86f, 0.93f, 0.97f, 0.99f, 1.00f };

        V3 rings[7][8];
        for (int k = 0; k < 7; k++) {
            make_oct_ring(v3(oxs[k], 0.0f, 0.0f),
                          v3(1.0f, 0.0f, 0.0f), v3(0.0f, 1.0f, 0.0f), v3(0.0f, 0.0f, 1.0f),
                          ys[k], hxs[k], hzs[k], chs[k], rings[k]);
        }
        float u_acc[9];
        u_acc[0] = 0.0f;
        for (int i = 0; i < 8; i++) {
            u_acc[i + 1] = u_acc[i] + v3_len(v3_sub(rings[2][(i + 1) & 7], rings[2][i]));
        }
        const float uvs = 0.52f;
        for (int k = 0; k < 6; k++) {
            for (int i = 0; i < 8; i++) {
                int j = (i + 1) & 7;
                MatSpec ms = stone;
                if (i & 1) ms.tint = v3(0.99f, 0.97f, 0.92f); /* pale chiseled bevel */
                mb_quad_flat(m,
                             rings[k][i], rings[k][j], rings[k + 1][j], rings[k + 1][i],
                             v2(u_acc[i] * uvs, ys[k] * uvs),
                             v2(u_acc[i + 1] * uvs, ys[k] * uvs),
                             v2(u_acc[i + 1] * uvs, ys[k + 1] * uvs),
                             v2(u_acc[i] * uvs, ys[k + 1] * uvs),
                             aos[k], aos[k], aos[k + 1], aos[k + 1], ms, 0.0f);
            }
        }
        /* Top apex cap. */
        V3 tc = v3(oxs[6], ys[6], 0.0f);
        V3 up = v3(0.0f, 1.0f, 0.0f);
        for (int i = 0; i < 8; i++) {
            int j = (i + 1) & 7;
            mb_tri_uv(m, tc, rings[6][i], rings[6][j], up, up, up,
                      v2(0.5f, 0.5f),
                      v2(0.5f + rings[6][i].x * uvs, 0.5f + rings[6][i].z * uvs),
                      v2(0.5f + rings[6][j].x * uvs, 0.5f + rings[6][j].z * uvs),
                      1.0f, 0.96f, 0.96f, stone, 0.0f, 1.0f, 1.0f, 1.0f);
        }

        /* Carved rune groove (dark recessed border + glowing bronze-gold inlay) on +/-Z. */
        for (int fz = -1; fz <= 1; fz += 2) {
            float zf = (float)fz;
            V3 a = v3(0.01f, 0.72f, zf * 0.378f);
            V3 b = v3(0.04f, 2.38f, zf * 0.298f);
            mb_beveled_beam(m, a, b, 0.068f, 0.010f, 0.004f, groove, 0.38f, 0.42f, 1.0f, v2(0.0f, 0.0f));
            mb_beveled_beam(m, v3_add(a, v3(0, 0.05f, zf * 0.009f)),
                               v3_add(b, v3(0, -0.05f, zf * 0.009f)),
                            0.024f, 0.010f, 0.003f, rune, 0.90f, 0.98f, 1.5f, v2(0.2f, 0.0f));
            for (int g = 0; g < 3; g++) {
                float t = 0.24f + (float)g * 0.28f;
                V3 gp = v3_lerp(a, b, t);
                gp.z += zf * 0.009f;
                float span = 0.14f - (float)g * 0.02f;
                mb_beveled_beam(m, v3(gp.x - span, gp.y - 0.11f, gp.z), gp,
                                0.018f, 0.009f, 0.003f, rune, 0.90f, 0.98f, 1.5f, v2(0.0f, 0.0f));
                mb_beveled_beam(m, v3(gp.x + span, gp.y - 0.11f, gp.z), gp,
                                0.018f, 0.009f, 0.003f, rune, 0.90f, 0.98f, 1.5f, v2(0.4f, 0.0f));
            }
        }

        /* 2 small weathered base packing stones. */
        mb_beveled_box_rot(m, v3(-0.56f, -0.22f, 0.14f), 0.35f, -0.08f,
                           0.24f, 0.20f, 0.18f, 0.15f, 0.44f, 0.045f,
                           stone, 0.46f, 0.80f, 0.65f, v2(0.2f, 0.3f));
        mb_beveled_box_rot(m, v3( 0.54f, -0.24f, -0.10f), -0.42f, 0.07f,
                           0.22f, 0.19f, 0.16f, 0.14f, 0.38f, 0.04f,
                           stone, 0.46f, 0.78f, 0.65f, v2(0.7f, 0.1f));
    }
    *out_op = mb_end_slice(m);
}

/* ============================================================================
 * (f) PROP_TARGET — Beveled Oak A-Frame Easel + Exact-Hitbox Coiled Straw Disc
 *     Exact v2 / sim.blood: cy=1.42, cz=0.08, r=0.74, half_t=0.10, tilt=-0.16
 * ============================================================================ */

static void build_target(Mb *m, WorldMeshSliceV5 *out_op) {
    const MatSpec oak   = { PBR_MAT_TIMBER_WOOD,  WV5_SUB_DEFAULT,      0u, v3(0.96f, 0.92f, 0.86f) };
    const MatSpec iron  = { PBR_MAT_FORGED_METAL, WV5_SUB_DEFAULT,      0u, v3(0.82f, 0.80f, 0.78f) };
    const MatSpec face  = { PBR_MAT_STRAW_TARGET, WV5_SUB_TARGET_FACE,  0u, v3(1.00f, 1.00f, 1.00f) };
    const MatSpec straw = { PBR_MAT_STRAW_TARGET, WV5_SUB_TARGET_STRAW, 0u, v3(0.96f, 0.93f, 0.86f) };

    mb_begin_slice(m);
    {
        /* Sturdy beveled oak A-frame easel (exact v2 leg geometry + braces & iron hinge). */
        mb_beveled_beam(m, v3(-0.62f, -0.15f,  0.22f), v3(-0.18f, 2.15f, -0.12f),
                        0.052f, 0.046f, 0.010f, oak, 0.62f, 0.94f, 0.95f, v2(0.0f, 0.0f));
        mb_beveled_beam(m, v3( 0.62f, -0.15f,  0.22f), v3( 0.18f, 2.15f, -0.12f),
                        0.052f, 0.046f, 0.010f, oak, 0.62f, 0.94f, 0.95f, v2(0.3f, 0.2f));
        mb_beveled_beam(m, v3( 0.00f, -0.15f, -0.92f), v3( 0.00f, 2.08f, -0.12f),
                        0.048f, 0.044f, 0.010f, oak, 0.62f, 0.90f, 0.95f, v2(0.6f, 0.1f));
        /* Lower support shelf crossbar + 2 cradle pegs beneath the disc. */
        mb_beveled_beam(m, v3(-0.58f, 0.68f, 0.11f), v3(0.58f, 0.68f, 0.11f),
                        0.040f, 0.044f, 0.009f, oak, 0.80f, 0.80f, 1.0f, v2(0.1f, 0.5f));
        mb_beveled_beam(m, v3(-0.28f, 0.67f, 0.10f), v3(-0.28f, 0.69f, 0.26f),
                        0.028f, 0.024f, 0.006f, oak, 0.72f, 0.88f, 1.2f, v2(0.2f, 0.0f));
        mb_beveled_beam(m, v3( 0.28f, 0.67f, 0.10f), v3( 0.28f, 0.69f, 0.26f),
                        0.028f, 0.024f, 0.006f, oak, 0.72f, 0.88f, 1.2f, v2(0.5f, 0.0f));
        /* Upper rear cross-brace + rear stabilizer bar. */
        mb_beveled_beam(m, v3(-0.30f, 1.88f, -0.09f), v3(0.30f, 1.88f, -0.09f),
                        0.036f, 0.036f, 0.008f, oak, 0.76f, 0.76f, 1.0f, v2(0.4f, 0.3f));
        mb_beveled_beam(m, v3( 0.00f, 0.68f,  0.09f), v3(0.00f, 0.68f, -0.60f),
                        0.026f, 0.026f, 0.006f, oak, 0.70f, 0.76f, 1.1f, v2(0.8f, 0.2f));
        /* Forged-metal apex hinge bracket + crossbar strap plates. */
        mb_beveled_box_rot(m, v3(0.0f, 2.02f, -0.12f), 0.0f, 0.0f,
                           0.24f, 0.068f, 0.22f, 0.064f, 0.11f, 0.012f,
                           iron, 0.82f, 0.96f, 1.8f, v2(0.0f, 0.0f));

        /* Thick rounded coiled-straw disc (exact v2 / sim.blood frame). */
        const float cy = 1.42f, cz = 0.08f, r = 0.74f, half_t = 0.10f;
        const float tilt = -0.16f;
        const float ct = cosf(tilt), st = sinf(tilt);
        const V3 dc = v3(0.0f, cy, cz);
        const V3 dx = v3(1.0f, 0.0f, 0.0f);
        const V3 dy = v3(0.0f, ct, st);
        const V3 dz = v3(0.0f, -st, ct); /* front face normal (+Z, slightly +Y) */
        const int segs = 36;

        /* Helper lambda-like macro for disc-local (rad, z_off, cos, sin). */
        #define DISC_PT(rad_, z_, c_, s_) \
            v3_add(dc, v3_add(v3_mul(dx, (c_) * (rad_)), \
                       v3_add(v3_mul(dy, (s_) * (rad_)), v3_mul(dz, (z_)))))

        /* Front face (exact z = +half_t out to rn = 0.94, polar UVs centered at 0.5, 0.5). */
        static const float fr[3] = { 0.0f, 0.48f, 0.94f };
        V3 fc = DISC_PT(0.0f, half_t, 0.0f, 0.0f);
        for (int i = 0; i < segs; i++) {
            float a0 = WV5_TAU * (float)i / (float)segs;
            float a1 = WV5_TAU * (float)(i + 1) / (float)segs;
            float c0 = cosf(a0), s0 = sinf(a0), c1 = cosf(a1), s1 = sinf(a1);
            V3 m0 = DISC_PT(r * fr[1], half_t, c0, s0);
            V3 m1 = DISC_PT(r * fr[1], half_t, c1, s1);
            V3 o0 = DISC_PT(r * fr[2], half_t, c0, s0);
            V3 o1 = DISC_PT(r * fr[2], half_t, c1, s1);
            V2 uvc = v2(0.5f, 0.5f);
            V2 uvm0 = v2(0.5f + 0.5f * c0 * fr[1], 0.5f + 0.5f * s0 * fr[1]);
            V2 uvm1 = v2(0.5f + 0.5f * c1 * fr[1], 0.5f + 0.5f * s1 * fr[1]);
            V2 uvo0 = v2(0.5f + 0.5f * c0 * fr[2], 0.5f + 0.5f * s0 * fr[2]);
            V2 uvo1 = v2(0.5f + 0.5f * c1 * fr[2], 0.5f + 0.5f * s1 * fr[2]);
            mb_tri_uv(m, fc, m0, m1, dz, dz, dz, uvc, uvm0, uvm1,
                      1.0f, 0.99f, 0.99f, face, 0.0f, fr[0], fr[1], fr[1]);
            mb_tri_uv(m, m0, o0, o1, dz, dz, dz, uvm0, uvo0, uvo1,
                      0.99f, 0.93f, 0.93f, face, 0.0f, fr[1], fr[2], fr[2]);
            mb_tri_uv(m, m0, o1, m1, dz, dz, dz, uvm0, uvo1, uvm1,
                      0.99f, 0.93f, 0.99f, face, 0.0f, fr[1], fr[2], fr[1]);
        }

        /* Rounded 6-station straw rim profile from front shoulder to back shoulder. */
        static const float pr_rn[6] = { 0.94f, 0.985f, 1.00f,  1.00f,  0.985f, 0.94f };
        static const float pr_z[6]  = { 0.10f, 0.074f, 0.036f, -0.036f, -0.074f, -0.10f };
        static const float pr_nr[6] = { 0.25f, 0.72f,  0.96f,  0.96f,  0.72f,  0.25f };
        static const float pr_nz[6] = { 0.97f, 0.69f,  0.26f, -0.26f, -0.69f, -0.97f };
        static const float pr_ao[6] = { 0.92f, 0.90f,  0.86f,  0.84f,  0.82f,  0.80f };
        for (int k = 0; k < 5; k++) {
            for (int i = 0; i < segs; i++) {
                float a0 = WV5_TAU * (float)i / (float)segs;
                float a1 = WV5_TAU * (float)(i + 1) / (float)segs;
                float c0 = cosf(a0), s0 = sinf(a0), c1 = cosf(a1), s1 = sinf(a1);
                V3 rd0 = v3_add(v3_mul(dx, c0), v3_mul(dy, s0));
                V3 rd1 = v3_add(v3_mul(dx, c1), v3_mul(dy, s1));
                V3 p00 = DISC_PT(r * pr_rn[k],     pr_z[k],     c0, s0);
                V3 p10 = DISC_PT(r * pr_rn[k],     pr_z[k],     c1, s1);
                V3 p01 = DISC_PT(r * pr_rn[k + 1], pr_z[k + 1], c0, s0);
                V3 p11 = DISC_PT(r * pr_rn[k + 1], pr_z[k + 1], c1, s1);
                V3 n00 = v3_norm(v3_add(v3_mul(rd0, pr_nr[k]),     v3_mul(dz, pr_nz[k])));
                V3 n10 = v3_norm(v3_add(v3_mul(rd1, pr_nr[k]),     v3_mul(dz, pr_nz[k])));
                V3 n01 = v3_norm(v3_add(v3_mul(rd0, pr_nr[k + 1]), v3_mul(dz, pr_nz[k + 1])));
                V3 n11 = v3_norm(v3_add(v3_mul(rd1, pr_nr[k + 1]), v3_mul(dz, pr_nz[k + 1])));
                /* Polar UV on outer straw coil ring (stays inside [0,1]^2). */
                float rk0 = 0.88f + 0.022f * (float)k;
                float rk1 = 0.88f + 0.022f * (float)(k + 1);
                V2 uv00 = v2(0.5f + 0.5f * c0 * rk0, 0.5f + 0.5f * s0 * rk0);
                V2 uv10 = v2(0.5f + 0.5f * c1 * rk0, 0.5f + 0.5f * s1 * rk0);
                V2 uv01 = v2(0.5f + 0.5f * c0 * rk1, 0.5f + 0.5f * s0 * rk1);
                V2 uv11 = v2(0.5f + 0.5f * c1 * rk1, 0.5f + 0.5f * s1 * rk1);
                /* cross(p01 - p00, p10 - p00) = cross(-dz, +dy) = +dx (outward!). */
                mb_tri_uv(m, p00, p01, p11, n00, n01, n11, uv00, uv01, uv11,
                          pr_ao[k], pr_ao[k + 1], pr_ao[k + 1], straw, 0.0f,
                          pr_rn[k], pr_rn[k + 1], pr_rn[k + 1]);
                mb_tri_uv(m, p00, p11, p10, n00, n11, n10, uv00, uv11, uv10,
                          pr_ao[k], pr_ao[k + 1], pr_ao[k], straw, 0.0f,
                          pr_rn[k], pr_rn[k + 1], pr_rn[k]);
            }
        }

        /* Back face (z = -half_t, facing -dz). */
        V3 bc = DISC_PT(0.0f, -half_t, 0.0f, 0.0f);
        V3 ndz = v3_mul(dz, -1.0f);
        for (int i = 0; i < segs; i++) {
            float a0 = WV5_TAU * (float)i / (float)segs;
            float a1 = WV5_TAU * (float)(i + 1) / (float)segs;
            float c0 = cosf(a0), s0 = sinf(a0), c1 = cosf(a1), s1 = sinf(a1);
            V3 b0 = DISC_PT(r * 0.94f, -half_t, c0, s0);
            V3 b1 = DISC_PT(r * 0.94f, -half_t, c1, s1);
            mb_tri_uv(m, bc, b1, b0, ndz, ndz, ndz,
                      v2(0.5f, 0.5f),
                      v2(0.5f + 0.47f * c1, 0.5f + 0.47f * s1),
                      v2(0.5f + 0.47f * c0, 0.5f + 0.47f * s0),
                      0.78f, 0.82f, 0.82f, straw, 0.0f, 0.0f, 0.94f, 0.94f);
        }
        #undef DISC_PT
    }
    *out_op = mb_end_slice(m);
}

/* ============================================================================
 * (g) Scatter Tufts — Crossed 3-Card Wildflower & Reed/Grass Tufts
 * ============================================================================ */

static void build_scatter_tuft(Mb *m, uint8_t fol_layer, float width, float height,
                               float lean, float droop, float wind_tip,
                               WorldMeshSliceV5 *out_slice) {
    mb_begin_slice(m);
    for (int i = 0; i < 3; i++) {
        float ang = (float)i * (WV5_PI / 3.0f) + 0.18f;
        V3 n_dir = v3(cosf(ang), 0.0f, sinf(ang));
        float h_mul = (i == 0) ? 1.04f : (i == 1 ? 0.94f : 1.00f);
        float w_mul = (i == 1) ? 1.06f : 0.96f;
        float sgn = (i & 1) ? -1.0f : 1.0f;
        CardDesc cd = {
            .stem          = v3(n_dir.x * 0.02f * sgn, -0.035f, n_dir.z * 0.02f * sgn),
            .fwd           = v3_norm(v3_add(v3(0.0f, 1.0f, 0.0f), v3_mul(n_dir, lean * sgn))),
            .up_hint       = n_dir,
            .roll          = 0.0f,
            .width         = width * w_mul,
            .length        = height * h_mul,
            .arch          = height * 0.06f * sgn,
            .droop         = droop * sgn,
            .camber        = -width * 0.08f * sgn,
            .canopy_center = v3(0.0f, height * 0.18f, 0.0f),
            .sphere_blend  = 0.78f,
            .up_bias       = 1.25f,
            .tint_stem     = v3(0.84f, 0.88f, 0.82f),
            .tint_tip      = v3(1.00f, 1.00f, 0.97f),
            .ao_stem       = 0.52f,
            .ao_tip        = 1.00f,
            .wind_stem     = 0.0f,
            .wind_tip      = wind_tip,
            .fol_layer     = fol_layer,
            .sub_kind      = WV5_SUB_DEFAULT,
        };
        mb_foliage_card(m, &cd);
    }
    *out_slice = mb_end_slice(m);
}

/* ============================================================================
 * Public API
 * ============================================================================ */

void world_meshes_v5_release(WorldMeshBankV5 *bank) {
    if (!bank) return;
    bank->vb = nil;
    bank->ib = nil;
    memset(bank->opaque, 0, sizeof(bank->opaque));
    memset(bank->foliage, 0, sizeof(bank->foliage));
    memset(bank->scatter, 0, sizeof(bank->scatter));
    bank->wildflower = (WorldMeshSliceV5){ 0u, 0u, 0u, 0u };
    bank->reed = (WorldMeshSliceV5){ 0u, 0u, 0u, 0u };
    bank->totalVertices = 0u;
    bank->totalIndices = 0u;
    bank->totalBytes = 0u;
}

bool world_meshes_v5_build(id<MTLDevice> dev, WorldMeshBankV5 *out) {
    if (!out) return false;
    world_meshes_v5_release(out);
    if (!dev) {
        fprintf(stderr, "[world_meshes_v5] nil MTLDevice\n");
        return false;
    }

    Mb mb = { 0 };
    build_pine(&mb, &out->opaque[PROP_PINE], &out->foliage[PROP_PINE]);
    build_autumn(&mb, &out->opaque[PROP_AUTUMN], &out->foliage[PROP_AUTUMN]);
    build_boulder(&mb, &out->opaque[PROP_BOULDER]);
    build_arch(&mb, &out->opaque[PROP_ARCH]);
    build_stone(&mb, &out->opaque[PROP_STONE]);
    build_target(&mb, &out->opaque[PROP_TARGET]);
    build_scatter_tuft(&mb, FOL_WILDFLOWER, 0.58f, 0.64f, 0.12f, 0.05f, 0.86f,
                       &out->scatter[WV5_SCATTER_WILDFLOWER]);
    build_scatter_tuft(&mb, FOL_GRASS_REED, 0.74f, 1.06f, 0.16f, 0.11f, 0.94f,
                       &out->scatter[WV5_SCATTER_REED]);
    out->wildflower = out->scatter[WV5_SCATTER_WILDFLOWER];
    out->reed = out->scatter[WV5_SCATTER_REED];

    if (mb.oom || mb.vcount == 0u || mb.icount == 0u) {
        fprintf(stderr, "[world_meshes_v5] mesh build failed (oom=%d v=%u i=%u)\n",
                (int)mb.oom, (unsigned)mb.vcount, (unsigned)mb.icount);
        mb_free(&mb);
        world_meshes_v5_release(out);
        return false;
    }

    const NSUInteger vbBytes = (NSUInteger)mb.vcount * sizeof(WorldVertV5);
    const NSUInteger ibBytes = (NSUInteger)mb.icount * sizeof(uint32_t);
    out->vb = [dev newBufferWithBytes:mb.verts length:vbBytes options:MTLResourceStorageModeShared];
    out->ib = [dev newBufferWithBytes:mb.idxs  length:ibBytes options:MTLResourceStorageModeShared];
    if (!out->vb || !out->ib) {
        fprintf(stderr, "[world_meshes_v5] failed to allocate Metal VB/IB (%lu / %lu B)\n",
                (unsigned long)vbBytes, (unsigned long)ibBytes);
        mb_free(&mb);
        world_meshes_v5_release(out);
        return false;
    }
    out->vb.label = @"bow.v5.world_meshes.vb";
    out->ib.label = @"bow.v5.world_meshes.ib";
    out->totalVertices = mb.vcount;
    out->totalIndices = mb.icount;
    out->totalBytes = (uint32_t)(vbBytes + ibBytes);

    printf("[world_meshes_v5] built %u verts, %u tris (%.1f KiB) | "
           "pine=%u+%u autumn=%u+%u boulder=%u arch=%u stone=%u target=%u wf=%u reed=%u tris\n",
           (unsigned)mb.vcount, (unsigned)(mb.icount / 3u),
           (double)out->totalBytes / 1024.0,
           (unsigned)(out->opaque[PROP_PINE].indexCount / 3u),
           (unsigned)(out->foliage[PROP_PINE].indexCount / 3u),
           (unsigned)(out->opaque[PROP_AUTUMN].indexCount / 3u),
           (unsigned)(out->foliage[PROP_AUTUMN].indexCount / 3u),
           (unsigned)(out->opaque[PROP_BOULDER].indexCount / 3u),
           (unsigned)(out->opaque[PROP_ARCH].indexCount / 3u),
           (unsigned)(out->opaque[PROP_STONE].indexCount / 3u),
           (unsigned)(out->opaque[PROP_TARGET].indexCount / 3u),
           (unsigned)(out->wildflower.indexCount / 3u),
           (unsigned)(out->reed.indexCount / 3u));

    mb_free(&mb);
    return true;
}