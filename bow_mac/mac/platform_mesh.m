#if !__has_feature(objc_arc)
#error "bow_mac/mac/platform_mesh.m requires ARC: compile with -fobjc-arc"
#endif

#include "platform_mesh.h"
#include <math.h>
#include <stdlib.h>
#include <string.h>

#define PM_PI  3.14159265358979323846f
#define PM_TAU 6.28318530717958647692f

/* Matches bow_core/src/platforms.blood PLAT_FOUNDATION_SINK so above-ground
 * plinths, stringcourses, and recessed wall bays sit cleanly above terrain. */
#define PM_FOUNDATION_SINK 2.5f

typedef struct { float x, y, z; } PmV3;

/* Right-handed horizontal frame: U = (ux, 0, uz), Y = (0, 1, 0), V = (-uz, 0, ux).
 * Since U x Y = V and det([U, Y, V]) = +1 for unit (ux, uz), CCW winding in
 * (u, y, v) maps directly to CCW outward winding in world (x, y, z). */
typedef struct { float ox, oz, ux, uz; } PmFrame;

static inline PmV3 pm_v3(float x, float y, float z) { return (PmV3){x, y, z}; }
static inline PmV3 pm_sub(PmV3 a, PmV3 b) { return pm_v3(a.x - b.x, a.y - b.y, a.z - b.z); }
static inline PmV3 pm_add(PmV3 a, PmV3 b) { return pm_v3(a.x + b.x, a.y + b.y, a.z + b.z); }
static inline float pm_dot(PmV3 a, PmV3 b) { return a.x * b.x + a.y * b.y + a.z * b.z; }
static inline PmV3 pm_cross(PmV3 a, PmV3 b) {
    return pm_v3(a.y * b.z - a.z * b.y,
                 a.z * b.x - a.x * b.z,
                 a.x * b.y - a.y * b.x);
}
static inline PmV3 pm_lerp3(PmV3 a, PmV3 b, float t) {
    return pm_v3(a.x + (b.x - a.x) * t,
                 a.y + (b.y - a.y) * t,
                 a.z + (b.z - a.z) * t);
}
static inline float pm_clampf(float x, float lo, float hi) {
    return x < lo ? lo : (x > hi ? hi : x);
}
static inline float pm_lerpf(float a, float b, float t) {
    return a + (b - a) * t;
}
static inline float pm_ao(float ao) {
    return pm_clampf(ao, 0.40f, 1.00f);
}

static inline PmFrame pm_frame(float ox, float oz, float ux, float uz) {
    return (PmFrame){ ox, oz, ux, uz };
}
static inline PmFrame pm_frame_angle(float ox, float oz, float ang) {
    /* V points radially outward along (cos ang, 0, sin ang), so U = (sin ang, 0, -cos ang). */
    return (PmFrame){ ox, oz, sinf(ang), -cosf(ang) };
}
static inline PmV3 pm_fp(PmFrame f, float u, float y, float v) {
    return pm_v3(f.ox + f.ux * u - f.uz * v,
                 y,
                 f.oz + f.uz * u + f.ux * v);
}

/* Deterministic [0, 1) hash for subtle ancient-ruin weathering variation. */
static float pm_hash(float x, float z, uint32_t salt) {
    uint32_t hx = (uint32_t)(int32_t)lrintf(x * 13.0f);
    uint32_t hz = (uint32_t)(int32_t)lrintf(z * 17.0f);
    uint32_t h = hx * 0x27d4eb2du ^ hz * 0x165667b1u ^ (salt + 0x9e3779b9u);
    h ^= h >> 15;
    h *= 0x85ebca6bu;
    h ^= h >> 13;
    h *= 0xc2b2ae35u;
    h ^= h >> 16;
    return (float)(h & 0x00ffffffu) * (1.0f / 16777216.0f);
}

typedef struct {
    PlatVert *v;
    uint32_t  vlen, vcap;
    uint32_t *idx;
    uint32_t  ilen, icap;
    bool      oom;
} PmBuf;

static void pm_free(PmBuf *b) {
    free(b->v);
    free(b->idx);
    b->v = NULL;
    b->idx = NULL;
    b->vlen = b->vcap = b->ilen = b->icap = 0u;
}

static bool pm_reserve_v(PmBuf *b, uint32_t add) {
    if (b->oom) return false;
    if (add > UINT32_MAX - b->vlen) { b->oom = true; return false; }
    if (b->vlen + add <= b->vcap) return true;
    uint32_t nc = b->vcap ? b->vcap : 1024u;
    while (nc < b->vlen + add) {
        if (nc > UINT32_MAX / 2u) { b->oom = true; return false; }
        nc *= 2u;
    }
    PlatVert *nv = (PlatVert *)realloc(b->v, sizeof(PlatVert) * (size_t)nc);
    if (!nv) { b->oom = true; return false; }
    b->v = nv;
    b->vcap = nc;
    return true;
}

static bool pm_reserve_i(PmBuf *b, uint32_t add) {
    if (b->oom) return false;
    if (add > UINT32_MAX - b->ilen) { b->oom = true; return false; }
    if (b->ilen + add <= b->icap) return true;
    uint32_t nc = b->icap ? b->icap : 2048u;
    while (nc < b->ilen + add) {
        if (nc > UINT32_MAX / 2u) { b->oom = true; return false; }
        nc *= 2u;
    }
    uint32_t *ni = (uint32_t *)realloc(b->idx, sizeof(uint32_t) * (size_t)nc);
    if (!ni) { b->oom = true; return false; }
    b->idx = ni;
    b->icap = nc;
    return true;
}

static uint32_t pm_push_v(PmBuf *b, PmV3 p, PmV3 n, float ao, uint32_t mat) {
    uint32_t id = b->vlen++;
    b->v[id] = (PlatVert){ p.x, p.y, p.z, pm_ao(ao), n.x, n.y, n.z, mat };
    return id;
}

/* Emits a flat-shaded CCW triangle (a, b, c), dropping degenerate/non-finite tris. */
static void pm_tri(PmBuf *m, PmV3 a, PmV3 b, PmV3 c,
                   float aoa, float aob, float aoc, uint32_t mat) {
    PmV3 cr = pm_cross(pm_sub(b, a), pm_sub(c, a));
    float l2 = pm_dot(cr, cr);
    if (!(l2 > 1e-10f) || !isfinite(l2)) return;
    if (!pm_reserve_v(m, 3u) || !pm_reserve_i(m, 3u)) return;
    float inv = 1.0f / sqrtf(l2);
    PmV3 n = pm_v3(cr.x * inv, cr.y * inv, cr.z * inv);
    uint32_t i0 = pm_push_v(m, a, n, aoa, mat);
    uint32_t i1 = pm_push_v(m, b, n, aob, mat);
    uint32_t i2 = pm_push_v(m, c, n, aoc, mat);
    m->idx[m->ilen++] = i0;
    m->idx[m->ilen++] = i1;
    m->idx[m->ilen++] = i2;
}

/* Emits a flat-shaded CCW quad (a, b, c, d). Shares 4 vertices when strictly
 * planar; splits into independent flat-shaded triangles if warped or partially
 * degenerate so every triangle has an exact unit normal and non-zero area. */
static void pm_quad(PmBuf *m, PmV3 a, PmV3 b, PmV3 c, PmV3 d,
                    float aoa, float aob, float aoc, float aod, uint32_t mat) {
    PmV3 c0 = pm_cross(pm_sub(b, a), pm_sub(c, a));
    PmV3 c1 = pm_cross(pm_sub(c, a), pm_sub(d, a));
    float l0 = pm_dot(c0, c0);
    float l1 = pm_dot(c1, c1);
    bool ok0 = (l0 > 1e-10f) && isfinite(l0);
    bool ok1 = (l1 > 1e-10f) && isfinite(l1);
    if (!ok0 && !ok1) return;
    if (ok0 && ok1) {
        float inv0 = 1.0f / sqrtf(l0);
        float inv1 = 1.0f / sqrtf(l1);
        PmV3 n0 = pm_v3(c0.x * inv0, c0.y * inv0, c0.z * inv0);
        PmV3 n1 = pm_v3(c1.x * inv1, c1.y * inv1, c1.z * inv1);
        if (pm_dot(n0, n1) > 0.9995f) {
            PmV3 s = pm_add(n0, n1);
            float ls = 1.0f / sqrtf(pm_dot(s, s));
            PmV3 n = pm_v3(s.x * ls, s.y * ls, s.z * ls);
            if (!pm_reserve_v(m, 4u) || !pm_reserve_i(m, 6u)) return;
            uint32_t i0 = pm_push_v(m, a, n, aoa, mat);
            uint32_t i1 = pm_push_v(m, b, n, aob, mat);
            uint32_t i2 = pm_push_v(m, c, n, aoc, mat);
            uint32_t i3 = pm_push_v(m, d, n, aod, mat);
            m->idx[m->ilen++] = i0; m->idx[m->ilen++] = i1; m->idx[m->ilen++] = i2;
            m->idx[m->ilen++] = i0; m->idx[m->ilen++] = i2; m->idx[m->ilen++] = i3;
            return;
        }
    }
    if (ok0) pm_tri(m, a, b, c, aoa, aob, aoc, mat);
    if (ok1) pm_tri(m, a, c, d, aoa, aoc, aod, mat);
}

/*
 * General asymmetric tapered box in a right-handed horizontal frame PmFrame,
 * from y0 to y1 (CCW outward). Requires bu0 <= bu1, bv0 <= bv1, tu0 <= tu1, tv0 <= tv1.
 */
static void pm_fbox_asym(PmBuf *m, PmFrame f, float y0, float y1,
                         float bu0, float bu1, float bv0, float bv1,
                         float tu0, float tu1, float tv0, float tv1,
                         uint32_t mat_side, uint32_t mat_top, uint32_t mat_bot,
                         float ao_bot, float ao_top, float ao_cap_top,
                         bool cap_bot, bool cap_top) {
    if (y1 <= y0 + 1e-4f) return;
    PmV3 p[8] = {
        pm_fp(f, bu0, y0, bv0), pm_fp(f, bu1, y0, bv0),
        pm_fp(f, bu1, y0, bv1), pm_fp(f, bu0, y0, bv1),
        pm_fp(f, tu0, y1, tv0), pm_fp(f, tu1, y1, tv0),
        pm_fp(f, tu1, y1, tv1), pm_fp(f, tu0, y1, tv1),
    };
    pm_quad(m, p[3], p[2], p[6], p[7], ao_bot, ao_bot, ao_top, ao_top, mat_side); /* +V */
    pm_quad(m, p[1], p[0], p[4], p[5], ao_bot, ao_bot, ao_top, ao_top, mat_side); /* -V */
    pm_quad(m, p[2], p[1], p[5], p[6], ao_bot, ao_bot, ao_top, ao_top, mat_side); /* +U */
    pm_quad(m, p[0], p[3], p[7], p[4], ao_bot, ao_bot, ao_top, ao_top, mat_side); /* -U */
    if (cap_top) {
        pm_quad(m, p[7], p[6], p[5], p[4], ao_cap_top, ao_cap_top, ao_cap_top, ao_cap_top, mat_top); /* +Y */
    }
    if (cap_bot) {
        float ab = pm_ao(ao_bot * 0.85f);
        pm_quad(m, p[0], p[1], p[2], p[3], ab, ab, ab, ab, mat_bot); /* -Y */
    }
}

/* Centered tapered box in PmFrame. */
static void pm_fbox(PmBuf *m, PmFrame f,
                    float cu, float cv, float y0, float y1,
                    float bu, float bv, float tu, float tv,
                    uint32_t mat_side, uint32_t mat_top, uint32_t mat_bot,
                    float ao_bot, float ao_top, float ao_cap_top,
                    bool cap_bot, bool cap_top) {
    pm_fbox_asym(m, f, y0, y1,
                 cu - bu, cu + bu, cv - bv, cv + bv,
                 cu - tu, cu + tu, cv - tv, cv + tv,
                 mat_side, mat_top, mat_bot,
                 ao_bot, ao_top, ao_cap_top, cap_bot, cap_top);
}

/* Axis-aligned tapered box from y0 to y1 (CCW outward). */
static void pm_box(PmBuf *m,
                   float cx, float cz, float y0, float y1,
                   float bx, float bz, float tx, float tz,
                   uint32_t mat_side, uint32_t mat_top, uint32_t mat_bot,
                   float ao_bot, float ao_top, float ao_cap_top,
                   bool cap_bot, bool cap_top) {
    pm_fbox(m, pm_frame(cx, cz, 1.0f, 0.0f), 0.0f, 0.0f, y0, y1,
            bx, bz, tx, tz,
            mat_side, mat_top, mat_bot,
            ao_bot, ao_top, ao_cap_top, cap_bot, cap_top);
}

/*
 * Exact-height (+Y) framed walkable deck covering [cx - hx, cx + hx] x [cz - hz, cz + hz]
 * with a flush carved stone coping border and a center-bright AO gradient.
 * Zero overlapping triangles, zero z-fighting.
 */
static void pm_deck_framed(PmBuf *m, float cx, float cz, float y,
                           float hx, float hz, float border,
                           uint32_t mat_border, uint32_t mat_center,
                           float ao_outer, float ao_inner, float ao_mid) {
    float bw = fminf(border, fminf(hx, hz) * 0.28f);
    PmV3 o0 = pm_v3(cx - hx, y, cz - hz);
    PmV3 o1 = pm_v3(cx + hx, y, cz - hz);
    PmV3 o2 = pm_v3(cx + hx, y, cz + hz);
    PmV3 o3 = pm_v3(cx - hx, y, cz + hz);
    if (bw <= 0.02f) {
        PmV3 c = pm_v3(cx, y, cz);
        pm_tri(m, c, o3, o2, ao_mid, ao_outer, ao_outer, mat_center);
        pm_tri(m, c, o2, o1, ao_mid, ao_outer, ao_outer, mat_center);
        pm_tri(m, c, o1, o0, ao_mid, ao_outer, ao_outer, mat_center);
        pm_tri(m, c, o0, o3, ao_mid, ao_outer, ao_outer, mat_center);
        return;
    }
    float ix = hx - bw, iz = hz - bw;
    PmV3 i0 = pm_v3(cx - ix, y, cz - iz);
    PmV3 i1 = pm_v3(cx + ix, y, cz - iz);
    PmV3 i2 = pm_v3(cx + ix, y, cz + iz);
    PmV3 i3 = pm_v3(cx - ix, y, cz + iz);
    /* 4 mitered border strips (+Y CCW) */
    pm_quad(m, o3, o2, i2, i3, ao_outer, ao_outer, ao_inner, ao_inner, mat_border); /* +Z */
    pm_quad(m, o2, o1, i1, i2, ao_outer, ao_outer, ao_inner, ao_inner, mat_border); /* +X */
    pm_quad(m, o1, o0, i0, i1, ao_outer, ao_outer, ao_inner, ao_inner, mat_border); /* -Z */
    pm_quad(m, o0, o3, i3, i0, ao_outer, ao_outer, ao_inner, ao_inner, mat_border); /* -X */
    /* Center flagstone fan (+Y CCW) */
    PmV3 c = pm_v3(cx, y, cz);
    pm_tri(m, c, i3, i2, ao_mid, ao_inner, ao_inner, mat_center);
    pm_tri(m, c, i2, i1, ao_mid, ao_inner, ao_inner, mat_center);
    pm_tri(m, c, i1, i0, ao_mid, ao_inner, ao_inner, mat_center);
    pm_tri(m, c, i0, i3, ao_mid, ao_inner, ao_inner, mat_center);
}

/*
 * Flat-faceted vertical frustum (N-gon) centered at (cx, cz), CCW outward.
 * Optional radial fluting: odd vertices scale by (1 - flute), even by (1 + flute).
 */
static void pm_frustum_ex(PmBuf *m,
                          float cx, float cz, float y0, float r0, float y1, float r1,
                          uint32_t segs, float phase, float flute0, float flute1,
                          uint32_t mat_side, uint32_t mat_top,
                          float ao_bot, float ao_top, float ao_flute_dip,
                          bool cap_bot, bool cap_top, bool inward) {
    if (y1 <= y0 + 1e-4f || segs < 3u) return;
    float step = PM_TAU / (float)segs;
    PmV3 cb = pm_v3(cx, y0, cz);
    PmV3 ct = pm_v3(cx, y1, cz);
    for (uint32_t i = 0u; i < segs; ++i) {
        uint32_t j = (i + 1u) % segs;
        float a0 = phase + (float)i * step;
        float a1 = phase + (float)j * step;
        float c0 = cosf(a0), s0 = sinf(a0);
        float c1 = cosf(a1), s1 = sinf(a1);
        float k0_b = (i & 1u) ? (1.0f - flute0) : (1.0f + flute0);
        float k1_b = (j & 1u) ? (1.0f - flute0) : (1.0f + flute0);
        float k0_t = (i & 1u) ? (1.0f - flute1) : (1.0f + flute1);
        float k1_t = (j & 1u) ? (1.0f - flute1) : (1.0f + flute1);
        float ab0 = (i & 1u) ? (ao_bot - ao_flute_dip) : ao_bot;
        float ab1 = (j & 1u) ? (ao_bot - ao_flute_dip) : ao_bot;
        float at0 = (i & 1u) ? (ao_top - ao_flute_dip) : ao_top;
        float at1 = (j & 1u) ? (ao_top - ao_flute_dip) : ao_top;
        PmV3 b0 = pm_v3(cx + c0 * r0 * k0_b, y0, cz + s0 * r0 * k0_b);
        PmV3 b1 = pm_v3(cx + c1 * r0 * k1_b, y0, cz + s1 * r0 * k1_b);
        PmV3 t0 = pm_v3(cx + c0 * r1 * k0_t, y1, cz + s0 * r1 * k0_t);
        PmV3 t1 = pm_v3(cx + c1 * r1 * k1_t, y1, cz + s1 * r1 * k1_t);
        if (r1 > 1e-4f && r0 > 1e-4f) {
            if (inward) {
                pm_quad(m, b1, t1, t0, b0, ab1, at1, at0, ab0, mat_side);
            } else {
                pm_quad(m, b0, t0, t1, b1, ab0, at0, at1, ab1, mat_side);
            }
        } else if (r0 > 1e-4f) {
            if (inward) pm_tri(m, b1, ct, b0, ab1, ao_top, ab0, mat_side);
            else        pm_tri(m, b0, ct, b1, ab0, ao_top, ab1, mat_side);
        } else if (r1 > 1e-4f) {
            if (inward) pm_tri(m, cb, t1, t0, ao_bot, at1, at0, mat_side);
            else        pm_tri(m, cb, t0, t1, ao_bot, at0, at1, mat_side);
        }
        if (cap_top && r1 > 1e-4f) {
            pm_tri(m, ct, t1, t0, ao_top, at1, at0, mat_top);
        }
        if (cap_bot && r0 > 1e-4f) {
            pm_tri(m, cb, b0, b1, ao_bot, ab0, ab1, mat_side);
        }
    }
}

static void pm_frustum(PmBuf *m,
                       float cx, float cz, float y0, float r0, float y1, float r1,
                       uint32_t segs, float phase,
                       uint32_t mat_side, uint32_t mat_top,
                       float ao_bot, float ao_top,
                       bool cap_bot, bool cap_top) {
    pm_frustum_ex(m, cx, cz, y0, r0, y1, r1, segs, phase, 0.0f, 0.0f,
                  mat_side, mat_top, ao_bot, ao_top, 0.0f, cap_bot, cap_top, false);
}

/* Flat +Y-facing concentric annulus (or disc when r_in <= 0) at exact height y. */
static void pm_ring_top_ao(PmBuf *m,
                           float cx, float cz, float y, float r_in, float r_out,
                           uint32_t segs, float phase, uint32_t mat,
                           float ao_in, float ao_out) {
    if (r_out <= r_in + 1e-4f || segs < 3u) return;
    float step = PM_TAU / (float)segs;
    PmV3 c = pm_v3(cx, y, cz);
    for (uint32_t i = 0u; i < segs; ++i) {
        uint32_t j = (i + 1u) % segs;
        float a0 = phase + (float)i * step;
        float a1 = phase + (float)j * step;
        float c0 = cosf(a0), s0 = sinf(a0);
        float c1 = cosf(a1), s1 = sinf(a1);
        PmV3 o0 = pm_v3(cx + c0 * r_out, y, cz + s0 * r_out);
        PmV3 o1 = pm_v3(cx + c1 * r_out, y, cz + s1 * r_out);
        if (r_in <= 1e-4f) {
            pm_tri(m, c, o1, o0, ao_in, ao_out, ao_out, mat);
        } else {
            PmV3 i0 = pm_v3(cx + c0 * r_in, y, cz + s0 * r_in);
            PmV3 i1 = pm_v3(cx + c1 * r_in, y, cz + s1 * r_in);
            pm_quad(m, i0, i1, o1, o0, ao_in, ao_in, ao_out, ao_out, mat);
        }
    }
}

/* Flat +Y-facing annulus with 1 crisp coplanar inlaid radial glyph tick in every
 * `stride`-th wedge (exact chord subdivision -> zero z-fighting, zero gaps). */
static void pm_ring_top_ticks(PmBuf *m,
                              float cx, float cz, float y, float r_in, float r_out,
                              uint32_t segs, float phase, uint32_t stride,
                              float u_in_half, float u_out_half,
                              uint32_t mat_bg, float ao_bg_in, float ao_bg_out,
                              uint32_t mat_tick, float ao_tick_in, float ao_tick_out) {
    if (r_out <= r_in + 1e-4f || segs < 3u || stride == 0u) return;
    float step = PM_TAU / (float)segs;
    for (uint32_t i = 0u; i < segs; ++i) {
        uint32_t j = (i + 1u) % segs;
        float a0 = phase + (float)i * step;
        float a1 = phase + (float)j * step;
        float c0 = cosf(a0), s0 = sinf(a0);
        float c1 = cosf(a1), s1 = sinf(a1);
        PmV3 i0 = pm_v3(cx + c0 * r_in,  y, cz + s0 * r_in);
        PmV3 i1 = pm_v3(cx + c1 * r_in,  y, cz + s1 * r_in);
        PmV3 o0 = pm_v3(cx + c0 * r_out, y, cz + s0 * r_out);
        PmV3 o1 = pm_v3(cx + c1 * r_out, y, cz + s1 * r_out);
        if ((i % stride) == 0u) {
            PmV3 ia = pm_lerp3(i0, i1, 0.5f - u_in_half);
            PmV3 ib = pm_lerp3(i0, i1, 0.5f + u_in_half);
            PmV3 oa = pm_lerp3(o0, o1, 0.5f - u_out_half);
            PmV3 ob = pm_lerp3(o0, o1, 0.5f + u_out_half);
            pm_quad(m, i0, ia, oa, o0, ao_bg_in, ao_bg_in, ao_bg_out, ao_bg_out, mat_bg);
            pm_quad(m, ia, ib, ob, oa, ao_tick_in, ao_tick_in, ao_tick_out, ao_tick_out, mat_tick);
            pm_quad(m, ib, i1, o1, ob, ao_bg_in, ao_bg_in, ao_bg_out, ao_bg_out, mat_bg);
        } else {
            pm_quad(m, i0, i1, o1, o0, ao_bg_in, ao_bg_in, ao_bg_out, ao_bg_out, mat_bg);
        }
    }
}

/*
 * Dark-iron/bronze tripod + fluted fire-brazier bowl cradling a layered,
 * faceted glowing ember mound (ao encodes ember heat: ~0.62 crimson -> 1.0 blazing gold).
 */
static void pm_build_brazier(PmBuf *m, float cx, float cz, float y0, float scale, uint32_t seed) {
    const uint32_t segs = 12u;
    const float ph = PM_TAU / 24.0f + (float)(seed & 3u) * 0.13f;

    /* 1. Low beveled bronze/iron base pad + central stretcher ring */
    pm_frustum(m, cx, cz, y0, 0.28f * scale, y0 + 0.045f * scale, 0.24f * scale,
               6u, ph, PLAT_MAT_TRIM, PLAT_MAT_TRIM, 0.44f, 0.76f, false, true);
    pm_frustum(m, cx, cz, y0 + 0.11f * scale, 0.16f * scale, y0 + 0.155f * scale, 0.15f * scale,
               6u, ph, PLAT_MAT_TRIM, PLAT_MAT_TRIM, 0.46f, 0.72f, true, true);
    /* Short tapered center stem under the bowl */
    pm_frustum(m, cx, cz, y0 + 0.045f * scale, 0.09f * scale, y0 + 0.18f * scale, 0.12f * scale,
               6u, ph, PLAT_MAT_TRIM, PLAT_MAT_TRIM, 0.42f, 0.60f, false, false);

    /* 2. Three splayed tripod legs curving inward at the stretcher, then cradling the bowl */
    for (uint32_t k = 0u; k < 3u; ++k) {
        float ang = ph + (float)k * (PM_TAU / 3.0f);
        PmFrame lf = pm_frame_angle(cx, cz, ang);
        float hw = 0.040f * scale;
        /* Lower splayed foot -> knee at stretcher */
        pm_fbox_asym(m, lf, y0 + 0.01f * scale, y0 + 0.15f * scale,
                     -hw * 1.15f, hw * 1.15f, 0.20f * scale, 0.29f * scale,
                     -hw * 0.90f, hw * 0.90f, 0.12f * scale, 0.19f * scale,
                     PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                     0.46f, 0.78f, 0.78f, false, false);
        /* Upper sweeping cradle arm -> bowl rim */
        pm_fbox_asym(m, lf, y0 + 0.15f * scale, y0 + 0.36f * scale,
                     -hw * 0.90f, hw * 0.90f, 0.12f * scale, 0.19f * scale,
                     -hw * 0.95f, hw * 0.95f, 0.37f * scale, 0.45f * scale,
                     PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                     0.56f, 0.92f, 0.94f, false, false);
        /* Tall sculpted finial prong rising above the rim, aligned with each tripod leg */
        pm_fbox_asym(m, lf, y0 + 0.36f * scale, y0 + 0.56f * scale,
                     -hw * 0.95f, hw * 0.95f, 0.38f * scale, 0.46f * scale,
                     -hw * 0.40f, hw * 0.40f, 0.42f * scale, 0.46f * scale,
                     PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                     0.78f, 0.98f, 1.00f, false, true);
    }

    /* 3. Three smaller intermediate rim lugs between the tripod legs */
    for (uint32_t k = 0u; k < 3u; ++k) {
        float ang = ph + ((float)k + 0.5f) * (PM_TAU / 3.0f);
        PmFrame lf = pm_frame_angle(cx, cz, ang);
        float hw = 0.030f * scale;
        pm_fbox_asym(m, lf, y0 + 0.39f * scale, y0 + 0.49f * scale,
                     -hw, hw, 0.37f * scale, 0.44f * scale,
                     -hw * 0.50f, hw * 0.50f, 0.39f * scale, 0.43f * scale,
                     PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                     0.76f, 0.96f, 0.98f, false, true);
    }

    /* 4. Fluted 12-gon fire bowl (two-stage bell profile + dark-AO flute valleys) */
    pm_frustum_ex(m, cx, cz, y0 + 0.16f * scale, 0.15f * scale, y0 + 0.27f * scale, 0.33f * scale,
                  segs, ph, 0.04f, 0.085f,
                  PLAT_MAT_TRIM, PLAT_MAT_TRIM, 0.46f, 0.80f, 0.20f,
                  true, false, false);
    pm_frustum_ex(m, cx, cz, y0 + 0.27f * scale, 0.33f * scale, y0 + 0.36f * scale, 0.42f * scale,
                  segs, ph, 0.085f, 0.06f,
                  PLAT_MAT_TRIM, PLAT_MAT_TRIM, 0.72f, 0.94f, 0.18f,
                  false, false, false);

    /* 5. Thickened beveled bowl lip + flat rim + inward-sloping dark inner basin */
    pm_frustum(m, cx, cz, y0 + 0.36f * scale, 0.455f * scale, y0 + 0.425f * scale, 0.43f * scale,
               segs, ph, PLAT_MAT_TRIM, PLAT_MAT_TRIM, 0.68f, 0.98f, true, false);
    pm_ring_top_ao(m, cx, cz, y0 + 0.425f * scale, 0.34f * scale, 0.43f * scale,
                   segs, ph, PLAT_MAT_TRIM, 0.82f, 0.98f);
    pm_frustum_ex(m, cx, cz, y0 + 0.365f * scale, 0.30f * scale, y0 + 0.425f * scale, 0.34f * scale,
                  segs, ph, 0.0f, 0.0f,
                  PLAT_MAT_TRIM, PLAT_MAT_TRIM, 0.45f, 0.80f, 0.0f,
                  false, false, true);

    /* 6. Layered glowing ember mound (sealed basin floor + 3 faceted tiers + 5 coal chunks) */
    pm_ring_top_ao(m, cx, cz, y0 + 0.365f * scale, 0.0f, 0.305f * scale,
                   segs, ph, PLAT_MAT_EMBER, 0.70f, 0.60f);
    pm_frustum_ex(m, cx, cz, y0 + 0.37f * scale, 0.33f * scale, y0 + 0.45f * scale, 0.28f * scale,
                  10u, ph, 0.05f, 0.08f,
                  PLAT_MAT_EMBER, PLAT_MAT_EMBER, 0.62f, 0.80f, 0.06f,
                  false, true, false);
    pm_frustum_ex(m, cx, cz, y0 + 0.44f * scale, 0.28f * scale, y0 + 0.54f * scale, 0.17f * scale,
                  8u, ph + 0.27f, 0.07f, 0.09f,
                  PLAT_MAT_EMBER, PLAT_MAT_EMBER, 0.78f, 0.94f, 0.05f,
                  false, true, false);
    pm_frustum(m, cx, cz, y0 + 0.53f * scale, 0.17f * scale, y0 + 0.64f * scale, 0.0f,
               7u, ph + 0.51f, PLAT_MAT_EMBER, PLAT_MAT_EMBER, 0.92f, 1.00f, false, false);

    for (uint32_t c = 0u; c < 5u; ++c) {
        float ca = ph + (float)c * (PM_TAU * 0.2f) + 0.18f;
        float cr = (0.16f + 0.06f * pm_hash(cx, cz, seed * 17u + c)) * scale;
        float ch = (0.09f + 0.045f * pm_hash(cx, cz, seed * 31u + c + 9u)) * scale;
        float ex = cx + cosf(ca) * cr;
        float ez = cz + sinf(ca) * cr;
        float ey = y0 + 0.41f * scale;
        pm_frustum(m, ex, ez, ey, 0.085f * scale, ey + ch, 0.025f * scale,
                   5u, ca, PLAT_MAT_EMBER, PLAT_MAT_EMBER, 0.72f, 0.98f, false, true);
    }
}

/*
 * Builds a recessed blind-arched wall bay on a tower face in PmFrame (+V outward).
 * Assumes the recessed core back-wall sits at v = v_in; proud wall masonry is at v_out.
 */
static void pm_build_arch_bay(PmBuf *m, PmFrame f,
                              float u0, float u1, float y_bot, float y_top,
                              float v_in, float v_out) {
    const float span = u1 - u0;
    const float h = y_top - y_bot;
    if (span < 0.45f || h < 0.55f) return;

    const float uc = 0.5f * (u0 + u1);
    const float uh = 0.5f * span;
    const float sill_h = fminf(0.11f, h * 0.12f);

    /* Beveled projecting sill at the bottom of the alcove */
    pm_fbox_asym(m, f, y_bot, y_bot + sill_h,
                 u0 - 0.04f, u1 + 0.04f, v_in, v_out + 0.04f,
                 u0 - 0.02f, u1 + 0.02f, v_in, v_out + 0.02f,
                 PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                 0.48f, 0.84f, 0.86f, true, true);

    const float rise = fminf(uh * 0.68f, (h - sill_h) * 0.48f);
    const float y_spring = y_top - rise - fminf(0.14f, h * 0.12f);
    if (rise < 0.14f || y_spring <= y_bot + sill_h + 0.08f) {
        /* Fallback: crisp recessed flat-lintel panel */
        pm_fbox_asym(m, f, y_top - 0.14f, y_top,
                     u0, u1, v_in, v_out,
                     u0, u1, v_in, v_out,
                     PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                     0.42f, 0.82f, 0.84f, true, false);
        return;
    }

    /* Small carved impost capitals at the arch springing on both jambs */
    const float imp_h = 0.09f;
    pm_fbox_asym(m, f, y_spring - imp_h, y_spring,
                 u0 - 0.05f, u0 + 0.07f, v_in, v_out + 0.05f,
                 u0 - 0.06f, u0 + 0.09f, v_in, v_out + 0.06f,
                 PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                 0.46f, 0.86f, 0.88f, true, true);
    pm_fbox_asym(m, f, y_spring - imp_h, y_spring,
                 u1 - 0.07f, u1 + 0.05f, v_in, v_out + 0.05f,
                 u1 - 0.09f, u1 + 0.06f, v_in, v_out + 0.06f,
                 PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                 0.46f, 0.86f, 0.88f, true, true);

    /* Subtle dark recessed inner panel border / vertical relief strip for depth */
    const float v_niche = v_in + 0.025f;
    if (uh > 0.36f) {
        float nw = fminf(0.11f, uh * 0.16f);
        float ny0 = y_bot + sill_h + 0.16f;
        float ny1 = y_spring + rise * 0.42f;
        if (ny1 > ny0 + 0.25f) {
            pm_fbox_asym(m, f, ny0, ny1,
                         uc - nw, uc + nw, v_in, v_niche,
                         uc - nw * 0.92f, uc + nw * 0.92f, v_in, v_niche,
                         PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                         0.40f, 0.42f, 0.40f, true, true);
        }
    }

    /* 6-segment blind-arch spandrel + deep-AO soffit + proud archivolt trim rim */
    const uint32_t segs = 6u;
    const float rt = fminf(0.10f, (y_top - (y_spring + rise)) * 0.88f);
    const float v_rim = v_out + 0.048f;
    for (uint32_t i = 0u; i < segs; ++i) {
        float a0 = PM_PI * (1.0f - (float)i / (float)segs);
        float a1 = PM_PI * (1.0f - (float)(i + 1u) / (float)segs);
        float c0 = cosf(a0), s0 = sinf(a0);
        float c1 = cosf(a1), s1 = sinf(a1);

        float ua0 = uc + uh * c0, ya0 = y_spring + rise * s0;
        float ua1 = uc + uh * c1, ya1 = y_spring + rise * s1;

        /* Spandrel front face (+V) */
        pm_quad(m,
                pm_fp(f, ua0, ya0,   v_out),
                pm_fp(f, ua1, ya1,   v_out),
                pm_fp(f, ua1, y_top, v_out),
                pm_fp(f, ua0, y_top, v_out),
                0.76f, 0.76f, 0.68f, 0.68f, PLAT_MAT_LIMESTONE);

        /* Arch soffit / intrados (facing down & inward into alcove, deep AO) */
        pm_quad(m,
                pm_fp(f, ua0, ya0, v_in),
                pm_fp(f, ua1, ya1, v_in),
                pm_fp(f, ua1, ya1, v_out),
                pm_fp(f, ua0, ya0, v_out),
                0.40f, 0.40f, 0.54f, 0.54f, PLAT_MAT_TRIM);

        /* Proud archivolt / voussoir hood-mold */
        if (rt > 0.03f) {
            float uo0 = uc + (uh + rt) * c0;
            float yo0 = fminf(y_spring + (rise + rt) * s0, y_top);
            float uo1 = uc + (uh + rt) * c1;
            float yo1 = fminf(y_spring + (rise + rt) * s1, y_top);

            /* Front (+V) */
            pm_quad(m,
                    pm_fp(f, ua0, ya0, v_rim),
                    pm_fp(f, ua1, ya1, v_rim),
                    pm_fp(f, uo1, yo1, v_rim),
                    pm_fp(f, uo0, yo0, v_rim),
                    0.82f, 0.82f, 0.94f, 0.94f, PLAT_MAT_TRIM);
            /* Inner soffit */
            pm_quad(m,
                    pm_fp(f, ua0, ya0, v_out),
                    pm_fp(f, ua1, ya1, v_out),
                    pm_fp(f, ua1, ya1, v_rim),
                    pm_fp(f, ua0, ya0, v_rim),
                    0.46f, 0.46f, 0.74f, 0.74f, PLAT_MAT_TRIM);
            /* Outer extrados */
            pm_quad(m,
                    pm_fp(f, uo1, yo1, v_out),
                    pm_fp(f, uo0, yo0, v_out),
                    pm_fp(f, uo0, yo0, v_rim),
                    pm_fp(f, uo1, yo1, v_rim),
                    0.74f, 0.74f, 0.95f, 0.95f, PLAT_MAT_TRIM);
        }
    }

    /* Sculpted slightly-tapered keystone at the arch crown */
    float kw = pm_clampf(uh * 0.14f, 0.08f, 0.14f);
    float ky0 = y_spring + rise - 0.03f;
    float ky1 = fminf(y_spring + rise + rt + 0.05f, y_top + 0.02f);
    pm_fbox_asym(m, f, ky0, ky1,
                 uc - kw * 0.78f, uc + kw * 0.78f, v_out - 0.01f, v_rim + 0.035f,
                 uc - kw,         uc + kw,         v_out - 0.01f, v_rim + 0.050f,
                 PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                 0.62f, 0.96f, 0.98f, true, true);
}

/*
 * Builds a recessed rectangular paneled wall bay (lower tower story) in PmFrame.
 */
static void pm_build_panel_bay(PmBuf *m, PmFrame f,
                               float u0, float u1, float y_bot, float y_top,
                               float v_in, float v_out) {
    if (u1 - u0 < 0.40f || y_top - y_bot < 0.45f) return;
    float sill_h = fminf(0.10f, (y_top - y_bot) * 0.14f);
    float head_h = fminf(0.14f, (y_top - y_bot) * 0.18f);
    /* Lower beveled sill */
    pm_fbox_asym(m, f, y_bot, y_bot + sill_h,
                 u0, u1, v_in, v_out + 0.02f,
                 u0, u1, v_in, v_out,
                 PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                 0.46f, 0.78f, 0.80f, false, true);
    /* Upper carved lintel with deep-AO underside */
    pm_fbox_asym(m, f, y_top - head_h, y_top,
                 u0, u1, v_in, v_out,
                 u0, u1, v_in, v_out + 0.02f,
                 PLAT_MAT_LIMESTONE, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                 0.42f, 0.72f, 0.72f, true, false);
    /* Subtle recessed chamfered inner frame tablet (adds crisp double-step shadow) */
    float pad_u = fminf(0.16f, (u1 - u0) * 0.14f);
    float pad_y = fminf(0.14f, (y_top - y_bot - sill_h - head_h) * 0.16f);
    float ty0 = y_bot + sill_h + pad_y;
    float ty1 = y_top - head_h - pad_y;
    if (ty1 > ty0 + 0.20f && (u1 - u0) > pad_u * 2.0f + 0.25f) {
        pm_fbox_asym(m, f, ty0, ty1,
                     u0 + pad_u, u1 - pad_u, v_in, v_in + 0.055f,
                     u0 + pad_u + 0.02f, u1 - pad_u - 0.02f, v_in, v_in + 0.045f,
                     PLAT_MAT_LIMESTONE, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                     0.44f, 0.62f, 0.68f, true, true);
    }
}

static void pm_build_tower(PmBuf *m, const BowPlatform *p) {
    const float cx = p->cx, cz = p->cz, top_y = p->top_y;
    const float hx = fmaxf(p->hx, 0.9f), hz = fmaxf(p->hz, 0.9f);
    const float y0 = fminf(p->base_y, top_y - 1.0f) - 0.35f;
    const float raw_h = top_y - p->base_y;

    /* Estimate visible terrain line from bow_core's 2.5 m foundation sink. */
    float ground_y = (raw_h > 3.6f) ? (p->base_y + PM_FOUNDATION_SINK)
                                    : (p->base_y + raw_h * 0.10f);
    ground_y = pm_clampf(ground_y, y0 + 0.10f, top_y - 1.15f);
    const float vis_h = top_y - ground_y;

    const float cornice_h = pm_clampf(vis_h * 0.13f, 0.42f, 0.62f);
    const float cornice_bot = top_y - cornice_h;
    const float corbel_h = pm_clampf(vis_h * 0.09f, 0.24f, 0.42f);
    const float corbel_bot = cornice_bot - corbel_h;

    /* 1. Stepped flared base plinth (2 subtle tiered stone courses above ground) */
    const float p1_h = pm_clampf(vis_h * 0.11f, 0.18f, 0.56f);
    const float p2_h = pm_clampf(vis_h * 0.10f, 0.16f, 0.48f);
    const float p1_y = ground_y + p1_h;
    const float p2_y = fminf(p1_y + p2_h, corbel_bot - 0.30f);
    const float p1_bev = fminf(0.11f, p1_h * 0.35f);
    const float p2_bev = fminf(0.11f, fmaxf(p2_y - p1_y, 0.06f) * 0.35f);

    /* Deep buried foundation skirt (never floats on steep slopes) */
    pm_box(m, cx, cz, y0, ground_y,
           hx + 0.26f, hz + 0.26f, hx + 0.24f, hz + 0.24f,
           PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
           0.40f, 0.42f, 0.42f, false, false);
    /* Tier 1 visible flared dark-stone course + chamfered drip-cap */
    pm_box(m, cx, cz, ground_y, p1_y - p1_bev,
           hx + 0.24f, hz + 0.24f, hx + 0.20f, hz + 0.20f,
           PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
           0.40f, 0.68f, 0.72f, false, false);
    pm_box(m, cx, cz, p1_y - p1_bev, p1_y,
           hx + 0.20f, hz + 0.20f, hx + 0.10f, hz + 0.10f,
           PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
           0.68f, 0.86f, 0.86f, false, false);
    /* Tier 2 stepped limestone course + carved water-table bevel */
    if (p2_y > p1_y + 0.08f) {
        pm_box(m, cx, cz, p1_y, p2_y - p2_bev,
               hx + 0.10f, hz + 0.10f, hx + 0.06f, hz + 0.06f,
               PLAT_MAT_LIMESTONE, PLAT_MAT_LIMESTONE, PLAT_MAT_TRIM,
               0.48f, 0.78f, 0.80f, false, false);
        pm_box(m, cx, cz, p2_y - p2_bev, p2_y,
               hx + 0.08f, hz + 0.08f, hx - 0.10f, hz - 0.10f,
               PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
               0.70f, 0.90f, 0.90f, true, true);
    }

    /* 2. Recessed core masonry shaft (back-plane of the recessed wall bays) */
    const float wall_out_x = hx - 0.14f;
    const float wall_out_z = hz - 0.14f;
    const float recess = pm_clampf(fminf(hx, hz) * 0.065f, 0.10f, 0.22f);
    const float core_x = fmaxf(wall_out_x - recess, 0.35f);
    const float core_z = fmaxf(wall_out_z - recess, 0.35f);
    const float shaft_span = fmaxf(corbel_bot - p2_y, 0.20f);
    const bool has_mid = (shaft_span > 1.35f);
    const float mid_y = p2_y + shaft_span * 0.46f;
    const float mid_hh = 0.14f;

    if (has_mid) {
        /* Lower & upper recessed core segments with crisp alcove AO at top/bottom */
        pm_box(m, cx, cz, p2_y - 0.04f, mid_y,
               core_x, core_z, core_x, core_z,
               PLAT_MAT_LIMESTONE, PLAT_MAT_LIMESTONE, PLAT_MAT_TRIM,
               0.42f, 0.50f, 0.50f, false, false);
        pm_box(m, cx, cz, mid_y, corbel_bot,
               core_x, core_z, core_x, core_z,
               PLAT_MAT_LIMESTONE, PLAT_MAT_LIMESTONE, PLAT_MAT_TRIM,
               0.54f, 0.40f, 0.40f, false, false);
    } else {
        pm_box(m, cx, cz, p2_y - 0.04f, corbel_bot,
               core_x, core_z, core_x, core_z,
               PLAT_MAT_LIMESTONE, PLAT_MAT_LIMESTONE, PLAT_MAT_TRIM,
               0.44f, 0.42f, 0.42f, false, false);
    }

    /* Upper frieze band behind the corbels (deep AO right under the cornice!) */
    pm_box(m, cx, cz, corbel_bot, cornice_bot + 0.02f,
           wall_out_x, wall_out_z, wall_out_x, wall_out_z,
           PLAT_MAT_LIMESTONE, PLAT_MAT_LIMESTONE, PLAT_MAT_TRIM,
           0.68f, 0.40f, 0.40f, true, false);

    /* 3. Horizontal carved mid-height stringcourse molding band (3-part profile) */
    if (has_mid) {
        const float sx_in = wall_out_x + 0.01f, sz_in = wall_out_z + 0.01f;
        const float sx_out = wall_out_x + 0.16f, sz_out = wall_out_z + 0.16f;
        pm_box(m, cx, cz, mid_y - mid_hh, mid_y - 0.055f,
               sx_in, sz_in, sx_out, sz_out,
               PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
               0.42f, 0.78f, 0.78f, true, false);
        pm_box(m, cx, cz, mid_y - 0.055f, mid_y + 0.055f,
               sx_out, sz_out, sx_out, sz_out,
               PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
               0.82f, 0.94f, 0.94f, false, false);
        pm_box(m, cx, cz, mid_y + 0.055f, mid_y + mid_hh,
               sx_out, sz_out, sx_in, sz_in,
               PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
               0.90f, 0.98f, 0.98f, false, true);
    }

    /* 4. Four bold stepped corner buttress piers with asymmetric sloped cap-stones */
    const float min_h = fminf(hx, hz);
    const float b_in = pm_clampf(min_h * 0.24f, 0.34f, 0.78f); /* inward reach from hx */
    const float b_out0 = pm_clampf(min_h * 0.08f, 0.14f, 0.26f); /* lower proud reach past hx */
    const float b_out1 = b_out0 * 0.48f;                         /* upper proud reach past hx */
    const float b_out2 = -0.02f;                                 /* top necking reach */
    const float step1_y0 = has_mid ? (mid_y - 0.06f) : (p2_y + shaft_span * 0.42f);
    const float step1_y1 = fminf(step1_y0 + 0.28f, corbel_bot - 0.16f);
    const float step2_y0 = corbel_bot - 0.10f;
    const float step2_y1 = fminf(corbel_bot + 0.16f, cornice_bot - 0.06f);
    const PmFrame wf = pm_frame(cx, cz, 1.0f, 0.0f);

    for (int sx = -1; sx <= 1; sx += 2) {
        for (int sz = -1; sz <= 1; sz += 2) {
            /* Helper macro-free asymmetric corner bounds (ordered min..max) */
            float x_in0 = (float)sx * (hx - b_in);
            float z_in0 = (float)sz * (hz - b_in);
            float x_in1 = (float)sx * (hx - b_in * 0.88f);
            float z_in1 = (float)sz * (hz - b_in * 0.88f);

            float xf_o = (float)sx * (hx + b_out0 + 0.08f);
            float zf_o = (float)sz * (hz + b_out0 + 0.08f);
            float x0_o = (float)sx * (hx + b_out0);
            float z0_o = (float)sz * (hz + b_out0);
            float x1_o = (float)sx * (hx + b_out1);
            float z1_o = (float)sz * (hz + b_out1);
            float x2_o = (float)sx * (hx + b_out2);
            float z2_o = (float)sz * (hz + b_out2);
            float xc_o = (float)sx * (hx + 0.16f);
            float zc_o = (float)sz * (hz + 0.16f);

            /* Buttress flared plinth foot */
            pm_fbox_asym(m, wf, y0, p1_y + 0.06f,
                         fminf(x_in0, xf_o), fmaxf(x_in0, xf_o),
                         fminf(z_in0, zf_o), fmaxf(z_in0, zf_o),
                         fminf(x_in0, x0_o + (float)sx * 0.03f), fmaxf(x_in0, x0_o + (float)sx * 0.03f),
                         fminf(z_in0, z0_o + (float)sz * 0.03f), fmaxf(z_in0, z0_o + (float)sz * 0.03f),
                         PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                         0.40f, 0.76f, 0.84f, false, true);

            /* Lower bold buttress pier */
            if (step1_y0 > p1_y + 0.08f) {
                pm_fbox_asym(m, wf, p1_y + 0.04f, step1_y0,
                             fminf(x_in0, x0_o), fmaxf(x_in0, x0_o),
                             fminf(z_in0, z0_o), fmaxf(z_in0, z0_o),
                             fminf(x_in0, x0_o - (float)sx * 0.04f), fmaxf(x_in0, x0_o - (float)sx * 0.04f),
                             fminf(z_in0, z0_o - (float)sz * 0.04f), fmaxf(z_in0, z0_o - (float)sz * 0.04f),
                             PLAT_MAT_LIMESTONE, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                             0.48f, 0.88f, 0.88f, false, false);
            }

            /* Lower sloped cap-stone (weathering) */
            if (step1_y1 > step1_y0 + 0.04f) {
                float x0_lip = x0_o + (float)sx * 0.02f;
                float z0_lip = z0_o + (float)sz * 0.02f;
                pm_fbox_asym(m, wf, step1_y0, step1_y1,
                             fminf(x_in0, x0_lip), fmaxf(x_in0, x0_lip),
                             fminf(z_in0, z0_lip), fmaxf(z_in0, z0_lip),
                             fminf(x_in1, x1_o),   fmaxf(x_in1, x1_o),
                             fminf(z_in1, z1_o),   fmaxf(z_in1, z1_o),
                             PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                             0.70f, 0.96f, 0.98f, true, true);
            }

            /* Upper stepped buttress pier */
            if (step2_y0 > step1_y1 + 0.04f) {
                pm_fbox_asym(m, wf, step1_y1, step2_y0,
                             fminf(x_in1, x1_o), fmaxf(x_in1, x1_o),
                             fminf(z_in1, z1_o), fmaxf(z_in1, z1_o),
                             fminf(x_in1, x1_o - (float)sx * 0.03f), fmaxf(x_in1, x1_o - (float)sx * 0.03f),
                             fminf(z_in1, z1_o - (float)sz * 0.03f), fmaxf(z_in1, z1_o - (float)sz * 0.03f),
                             PLAT_MAT_LIMESTONE, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                             0.62f, 0.90f, 0.90f, false, false);
            }

            /* Upper sloped cap-stone */
            if (step2_y1 > step2_y0 + 0.04f) {
                float x1_lip = x1_o + (float)sx * 0.02f;
                float z1_lip = z1_o + (float)sz * 0.02f;
                pm_fbox_asym(m, wf, step2_y0, step2_y1,
                             fminf(x_in1, x1_lip), fmaxf(x_in1, x1_lip),
                             fminf(z_in1, z1_lip), fmaxf(z_in1, z1_lip),
                             fminf(x_in1, x2_o),   fmaxf(x_in1, x2_o),
                             fminf(z_in1, z2_o),   fmaxf(z_in1, z2_o),
                             PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                             0.68f, 0.94f, 0.96f, true, false);
            }

            /* Corner corbel flare catching the overhanging cornice */
            pm_fbox_asym(m, wf, step2_y1, cornice_bot + 0.01f,
                         fminf(x_in1, x2_o), fmaxf(x_in1, x2_o),
                         fminf(z_in1, z2_o), fmaxf(z_in1, z2_o),
                         fminf(x_in1, xc_o), fmaxf(x_in1, xc_o),
                         fminf(z_in1, zc_o), fmaxf(z_in1, zc_o),
                         PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                         0.42f, 0.70f, 0.70f, false, false);
        }
    }

    /* 5. Four wall faces: recessed paneled/arched bays, pilasters, corbels & low edge-curbs */
    const PmFrame faces[4] = {
        pm_frame(cx, cz,  1.0f,  0.0f), /* +Z */
        pm_frame(cx, cz, -1.0f,  0.0f), /* -Z */
        pm_frame(cx, cz,  0.0f, -1.0f), /* +X */
        pm_frame(cx, cz,  0.0f,  1.0f), /* -X */
    };
    const float face_w[4] = { hx, hx, hz, hz };
    const float face_d[4] = { hz, hz, hx, hx };
    const float face_vo[4] = { wall_out_z, wall_out_z, wall_out_x, wall_out_x };
    const float face_vi[4] = { core_z, core_z, core_x, core_x };

    const float mw = pm_clampf(min_h * 0.135f, 0.26f, 0.46f);

    for (uint32_t fi = 0u; fi < 4u; ++fi) {
        const PmFrame ff = faces[fi];
        const float fw = face_w[fi];
        const float fd = face_d[fi];
        const float v_out = face_vo[fi];
        const float v_in = face_vi[fi];
        const float u_clear = fw - b_in * 0.90f;

        /* Recessed wall bays between corner buttresses */
        if (u_clear > 0.55f && shaft_span > 0.70f) {
            const float jamb_w = pm_clampf(u_clear * 0.10f, 0.14f, 0.28f);
            const uint32_t n_bays = (u_clear * 2.0f >= 3.2f) ? 2u : 1u;
            const float pil_w = (n_bays == 2u) ? pm_clampf(u_clear * 0.14f, 0.26f, 0.42f) : 0.0f;
            const float inner_u = u_clear - jamb_w;

            /* Outer side jamb piers abutting the corner buttresses */
            for (int s = -1; s <= 1; s += 2) {
                float ju0 = (s < 0) ? (-u_clear - 0.06f) : inner_u;
                float ju1 = (s < 0) ? -inner_u : (u_clear + 0.06f);
                pm_fbox_asym(m, ff, p2_y, corbel_bot,
                             ju0, ju1, v_in, v_out,
                             ju0, ju1, v_in, v_out,
                             PLAT_MAT_LIMESTONE, PLAT_MAT_LIMESTONE, PLAT_MAT_TRIM,
                             0.48f, 0.76f, 0.76f, false, false);
            }

            /* Central dividing pilaster (with base & capital) on 2-bay faces */
            if (n_bays == 2u) {
                float phw = pil_w * 0.5f;
                pm_fbox_asym(m, ff, p2_y, corbel_bot,
                             -phw, phw, v_in, v_out + 0.03f,
                             -phw, phw, v_in, v_out + 0.02f,
                             PLAT_MAT_LIMESTONE, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                             0.52f, 0.84f, 0.84f, false, false);
                pm_fbox_asym(m, ff, p2_y, p2_y + 0.14f,
                             -phw - 0.04f, phw + 0.04f, v_in, v_out + 0.07f,
                             -phw - 0.01f, phw + 0.01f, v_in, v_out + 0.04f,
                             PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                             0.48f, 0.86f, 0.88f, false, true);
                pm_fbox_asym(m, ff, corbel_bot - 0.14f, corbel_bot,
                             -phw - 0.01f, phw + 0.01f, v_in, v_out + 0.04f,
                             -phw - 0.04f, phw + 0.04f, v_in, v_out + 0.07f,
                             PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                             0.58f, 0.82f, 0.82f, true, false);
            }

            for (uint32_t bi = 0u; bi < n_bays; ++bi) {
                float bu0, bu1;
                if (n_bays == 1u) {
                    bu0 = -inner_u;
                    bu1 =  inner_u;
                } else if (bi == 0u) {
                    bu0 = -inner_u;
                    bu1 = -pil_w * 0.5f;
                } else {
                    bu0 =  pil_w * 0.5f;
                    bu1 =  inner_u;
                }
                if (has_mid) {
                    pm_build_panel_bay(m, ff, bu0, bu1, p2_y, mid_y - mid_hh, v_in, v_out);
                    pm_build_arch_bay(m, ff, bu0, bu1, mid_y + mid_hh, corbel_bot, v_in, v_out);
                } else {
                    pm_build_arch_bay(m, ff, bu0, bu1, p2_y, corbel_bot, v_in, v_out);
                }
            }
        }

        /* 3-4 sculpted 3-stepped corbel/bracket blocks per side supporting the cornice */
        if (u_clear > 0.45f) {
            uint32_t n_corb = (u_clear * 2.0f >= 4.4f) ? 4u : ((u_clear * 2.0f >= 1.8f) ? 3u : 2u);
            float cw = pm_clampf(fw * 0.052f, 0.10f, 0.17f);
            float span_u = fmaxf(u_clear - cw - 0.16f, 0.15f);
            float y_c1 = corbel_bot + corbel_h * 0.34f;
            float y_c2 = corbel_bot + corbel_h * 0.68f;
            float v_c1 = v_out + (fd + 0.16f - v_out) * 0.42f;
            float v_c2 = v_out + (fd + 0.16f - v_out) * 0.76f;
            float v_c3 = fd + 0.18f;

            for (uint32_t ci = 0u; ci < n_corb; ++ci) {
                float t = (n_corb > 1u) ? ((float)ci / (float)(n_corb - 1u)) * 2.0f - 1.0f : 0.0f;
                float cu = t * span_u;
                /* Lower chamfered drop */
                pm_fbox_asym(m, ff, corbel_bot, y_c1,
                             cu - cw * 0.76f, cu + cw * 0.76f, v_out - 0.03f, v_out + 0.05f,
                             cu - cw * 0.88f, cu + cw * 0.88f, v_out - 0.03f, v_c1,
                             PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                             0.40f, 0.66f, 0.66f, true, false);
                /* Middle stepped bracket */
                pm_fbox_asym(m, ff, y_c1, y_c2,
                             cu - cw * 0.90f, cu + cw * 0.90f, v_out - 0.03f, v_c1 + 0.02f,
                             cu - cw * 0.96f, cu + cw * 0.96f, v_out - 0.03f, v_c2,
                             PLAT_MAT_LIMESTONE, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                             0.44f, 0.74f, 0.74f, true, false);
                /* Upper abacus block directly under cornice soffit */
                pm_fbox_asym(m, ff, y_c2, cornice_bot + 0.01f,
                             cu - cw * 1.04f, cu + cw * 1.04f, v_out - 0.03f, v_c3,
                             cu - cw * 1.08f, cu + cw * 1.08f, v_out - 0.03f, v_c3 + 0.02f,
                             PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                             0.48f, 0.56f, 0.56f, true, false);
            }
        }

        /* 2 tiny low weathered edge-curb stones per side (<= 0.18 m tall; open sightlines!) */
        float edge_half = fw - mw * 2.35f;
        if (edge_half > 0.65f) {
            for (int cs = -1; cs <= 1; cs += 2) {
                uint32_t salt = fi * 13u + (cs > 0 ? 7u : 3u);
                float h_rnd = pm_hash(cx, cz, salt);
                float l_rnd = pm_hash(cx, cz, salt + 41u);
                float ch = 0.135f + 0.045f * h_rnd; /* strictly in [0.135, 0.180] m */
                float cl = pm_clampf(edge_half * (0.22f + 0.08f * l_rnd), 0.24f, 0.48f);
                float cu = (float)cs * edge_half * 0.50f;
                float cd = 0.105f;
                float cv = fd - cd - 0.02f;
                pm_fbox_asym(m, ff, top_y, top_y + ch * 0.68f,
                             cu - cl, cu + cl, cv - cd, cv + cd,
                             cu - cl * 0.96f, cu + cl * 0.96f, cv - cd * 0.94f, cv + cd * 0.94f,
                             PLAT_MAT_LIMESTONE, PLAT_MAT_LIMESTONE, PLAT_MAT_TRIM,
                             0.50f, 0.88f, 0.88f, false, false);
                pm_fbox_asym(m, ff, top_y + ch * 0.68f, top_y + ch,
                             cu - cl * 0.96f, cu + cl * 0.96f, cv - cd * 0.94f, cv + cd * 0.94f,
                             cu - cl * 0.84f, cu + cl * 0.84f, cv - cd * 0.72f, cv + cd * 0.72f,
                             PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                             0.86f, 0.98f, 1.00f, false, true);
            }
        }
    }

    /* 6. Overhanging beveled double-stepped cornice & exact walkable top_y deck */
    const float ov1 = 0.18f;
    const float ov2 = 0.32f;
    const float cy1 = cornice_bot + cornice_h * 0.19f;
    const float cy2 = cornice_bot + cornice_h * 0.42f;
    const float cy3 = cornice_bot + cornice_h * 0.58f;
    const float cy4 = top_y - fminf(0.10f, cornice_h * 0.18f);

    /* Step 1: lower cornice flare + fascia */
    pm_box(m, cx, cz, cornice_bot, cy1,
           wall_out_x, wall_out_z, hx + ov1, hz + ov1,
           PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
           0.40f, 0.72f, 0.72f, true, false);
    pm_box(m, cx, cz, cy1, cy2,
           hx + ov1, hz + ov1, hx + ov1, hz + ov1,
           PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
           0.66f, 0.84f, 0.84f, false, false);
    /* Step 2: upper bolder cornice flare + carved limestone fascia */
    pm_box(m, cx, cz, cy2, cy3,
           hx + ov1, hz + ov1, hx + ov2, hz + ov2,
           PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
           0.42f, 0.84f, 0.84f, false, false);
    pm_box(m, cx, cz, cy3, cy4,
           hx + ov2, hz + ov2, hx + ov2, hz + ov2,
           PLAT_MAT_LIMESTONE, PLAT_MAT_LIMESTONE, PLAT_MAT_TRIM,
           0.82f, 0.96f, 0.96f, false, false);
    /* Upper beveled coping lip returning to exact [cx +- hx, cz +- hz] at top_y */
    pm_box(m, cx, cz, cy4, top_y,
           hx + ov2, hz + ov2, hx, hz,
           PLAT_MAT_TRIM, PLAT_MAT_DECK, PLAT_MAT_TRIM,
           0.90f, 0.99f, 0.99f, false, false);
    /* Exact top_y framed mossy flagstone deck (AO 0.82 edge -> 1.00 center) */
    pm_deck_framed(m, cx, cz, top_y, hx, hz, 0.24f,
                   PLAT_MAT_TRIM, PLAT_MAT_DECK, 0.84f, 0.92f, 1.00f);

    /* 7. Four sculpted corner ruin-merlons (subtle varied heights/bevels) + braziers */
    const float m_off_x = fmaxf(hx - mw - 0.05f, 0.20f);
    const float m_off_z = fmaxf(hz - mw - 0.05f, 0.20f);
    const bool has_braziers = (p->flags & PLAT_FLAG_HAS_BRAZIERS) != 0u;
    const float br_scale = pm_clampf(mw / 0.37f, 0.80f, 1.15f);

    uint32_t ci = 0u;
    for (int sx = -1; sx <= 1; sx += 2) {
        for (int sz = -1; sz <= 1; sz += 2, ++ci) {
            float mx = cx + (float)sx * m_off_x;
            float mz = cz + (float)sz * m_off_z;
            float r_h = pm_hash(cx, cz, 101u + ci * 19u);
            float r_b = pm_hash(cx, cz, 211u + ci * 23u);
            float mh = 0.58f + 0.16f * r_h; /* subtle ruin height variation 0.58..0.74 m */
            float cap_h = 0.13f + 0.03f * r_b;
            float cap_y0 = top_y + mh - cap_h;
            float neck_y = top_y + 0.12f + (mh - cap_h - 0.12f) * 0.55f;

            /* Stepped beveled base plinth collar */
            pm_box(m, mx, mz, top_y, top_y + 0.07f,
                   mw * 1.14f, mw * 1.14f, mw * 1.10f, mw * 1.10f,
                   PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                   0.48f, 0.78f, 0.80f, false, false);
            pm_box(m, mx, mz, top_y + 0.07f, top_y + 0.13f,
                   mw * 1.10f, mw * 1.10f, mw * 0.96f, mw * 0.96f,
                   PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                   0.78f, 0.90f, 0.90f, false, false);
            /* Lower & upper merlon shaft with subtle carved recessed waist band */
            pm_box(m, mx, mz, top_y + 0.13f, neck_y - 0.03f,
                   mw * 0.95f, mw * 0.95f, mw * 0.92f, mw * 0.92f,
                   PLAT_MAT_LIMESTONE, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                   0.72f, 0.90f, 0.86f, false, true);
            pm_box(m, mx, mz, neck_y - 0.03f, neck_y + 0.03f,
                   mw * 0.86f, mw * 0.86f, mw * 0.86f, mw * 0.86f,
                   PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                   0.52f, 0.60f, 0.60f, false, false);
            pm_box(m, mx, mz, neck_y + 0.03f, cap_y0,
                   mw * 0.92f, mw * 0.92f, mw * 0.89f, mw * 0.89f,
                   PLAT_MAT_LIMESTONE, PLAT_MAT_LIMESTONE, PLAT_MAT_TRIM,
                   0.80f, 0.68f, 0.68f, true, false);
            /* Double-beveled overhanging capstone */
            pm_box(m, mx, mz, cap_y0, cap_y0 + cap_h * 0.42f,
                   mw * 0.92f, mw * 0.92f, mw * 1.15f, mw * 1.15f,
                   PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                   0.48f, 0.88f, 0.88f, true, false);
            pm_box(m, mx, mz, cap_y0 + cap_h * 0.42f, top_y + mh,
                   mw * 1.15f, mw * 1.15f, mw * 0.92f, mw * 0.92f,
                   PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                   0.90f, 1.00f, 0.96f, false, true);

            if (has_braziers) {
                pm_build_brazier(m, mx, mz, top_y + mh, br_scale, ci + 1u);
            }
        }
    }
}

static void pm_build_step(PmBuf *m, const BowPlatform *p) {
    const float cx = p->cx, cz = p->cz, top_y = p->top_y;
    const float hx = fmaxf(p->hx, 0.5f), hz = fmaxf(p->hz, 0.5f);
    const float y0 = fminf(p->base_y, top_y - 0.50f) - 0.25f;
    const float raw_h = top_y - p->base_y;

    float ground_y = (raw_h > 3.0f) ? (p->base_y + PM_FOUNDATION_SINK)
                                    : (p->base_y + raw_h * 0.10f);
    ground_y = pm_clampf(ground_y, y0 + 0.08f, top_y - 0.52f);

    const float cap_bot = top_y - 0.30f;
    const float vis_shaft = fmaxf(cap_bot - ground_y, 0.18f);

    /* 1. Stepped beveled plinth (grounded deep below terrain, crisp above ground) */
    const float p1_h = pm_clampf(vis_shaft * 0.28f, 0.09f, 0.28f);
    const float p1_y = ground_y + p1_h;
    const float p1_bev = fminf(0.06f, p1_h * 0.38f);

    pm_box(m, cx, cz, y0, ground_y,
           hx + 0.10f, hz + 0.10f, hx + 0.09f, hz + 0.09f,
           PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
           0.40f, 0.42f, 0.42f, false, false);
    pm_box(m, cx, cz, ground_y, p1_y - p1_bev,
           hx + 0.09f, hz + 0.09f, hx + 0.07f, hz + 0.07f,
           PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
           0.42f, 0.72f, 0.72f, false, false);
    pm_box(m, cx, cz, p1_y - p1_bev, p1_y,
           hx + 0.07f, hz + 0.07f, hx + 0.01f, hz + 0.01f,
           PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
           0.72f, 0.88f, 0.88f, false, true);

    float shaft_y0 = p1_y;
    if (vis_shaft > 1.15f) {
        float p2_y = p1_y + 0.18f;
        pm_box(m, cx, cz, p1_y, p2_y - 0.05f,
               hx + 0.01f, hz + 0.01f, hx, hz,
               PLAT_MAT_LIMESTONE, PLAT_MAT_LIMESTONE, PLAT_MAT_TRIM,
               0.50f, 0.78f, 0.78f, false, false);
        pm_box(m, cx, cz, p2_y - 0.05f, p2_y,
               hx, hz, hx - 0.03f, hz - 0.03f,
               PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
               0.74f, 0.90f, 0.90f, false, true);
        shaft_y0 = p2_y;
    }

    /* 2. Slightly battered weathered limestone shaft + subtle carved trim band */
    const float sb_x = hx - 0.03f, sb_z = hz - 0.03f;
    const float st_x = hx - 0.08f, st_z = hz - 0.08f;
    const float sh = cap_bot - shaft_y0;
    if (sh > 0.42f) {
        float ty = shaft_y0 + sh * 0.54f;
        float mx = pm_lerpf(sb_x, st_x, 0.54f);
        float mz = pm_lerpf(sb_z, st_z, 0.54f);
        pm_box(m, cx, cz, shaft_y0, ty,
               sb_x, sb_z, mx, mz,
               PLAT_MAT_LIMESTONE, PLAT_MAT_LIMESTONE, PLAT_MAT_TRIM,
               0.50f, 0.84f, 0.84f, false, false);
        pm_box(m, cx, cz, ty, cap_bot,
               mx, mz, st_x, st_z,
               PLAT_MAT_LIMESTONE, PLAT_MAT_LIMESTONE, PLAT_MAT_TRIM,
               0.82f, 0.46f, 0.46f, false, false);
        /* Carved beveled mid-shaft trim band */
        pm_box(m, cx, cz, ty - 0.075f, ty - 0.03f,
               mx, mz, mx + 0.065f, mz + 0.065f,
               PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
               0.44f, 0.80f, 0.80f, true, false);
        pm_box(m, cx, cz, ty - 0.03f, ty + 0.03f,
               mx + 0.065f, mz + 0.065f, mx + 0.065f, mz + 0.065f,
               PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
               0.82f, 0.94f, 0.94f, false, false);
        pm_box(m, cx, cz, ty + 0.03f, ty + 0.075f,
               mx + 0.065f, mz + 0.065f, mx, mz,
               PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
               0.90f, 0.96f, 0.96f, false, true);
    } else if (sh > 0.01f) {
        pm_box(m, cx, cz, shaft_y0, cap_bot,
               sb_x, sb_z, st_x, st_z,
               PLAT_MAT_LIMESTONE, PLAT_MAT_LIMESTONE, PLAT_MAT_TRIM,
               0.50f, 0.56f, 0.56f, false, false);
    }

    /* 3. Slightly overhanging chamfered stone cap (exact walkable top_y) */
    /* Dark carved under-lip + subtle shadow-reveal step */
    pm_box(m, cx, cz, cap_bot, top_y - 0.20f,
           st_x - 0.01f, st_z - 0.01f, hx + 0.09f, hz + 0.09f,
           PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
           0.40f, 0.78f, 0.78f, true, true);
    pm_box(m, cx, cz, top_y - 0.20f, top_y - 0.16f,
           hx + 0.08f, hz + 0.08f, hx + 0.13f, hz + 0.13f,
           PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
           0.58f, 0.90f, 0.90f, false, false);
    /* Warm-ivory/gold-tinted readable edge fascia (ao = 1.0 triggers step_rim in platform_fs) */
    pm_box(m, cx, cz, top_y - 0.16f, top_y - 0.065f,
           hx + 0.13f, hz + 0.13f, hx + 0.13f, hz + 0.13f,
           PLAT_MAT_LIMESTONE, PLAT_MAT_LIMESTONE, PLAT_MAT_TRIM,
           1.00f, 1.00f, 1.00f, false, false);
    /* Chamfered top bevel returning to exact [cx +- hx, cz +- hz] at top_y */
    pm_box(m, cx, cz, top_y - 0.065f, top_y,
           hx + 0.13f, hz + 0.13f, hx, hz,
           PLAT_MAT_LIMESTONE, PLAT_MAT_DECK, PLAT_MAT_TRIM,
           1.00f, 1.00f, 1.00f, false, false);
    /* Exact top_y framed flagstone cap */
    pm_deck_framed(m, cx, cz, top_y, hx, hz, 0.09f,
                   PLAT_MAT_TRIM, PLAT_MAT_DECK, 0.90f, 0.95f, 1.00f);
}

/* Emits one segment of a slightly-arched longitudinal rib in PmFrame (along U). */
static void pm_arch_seg(PmBuf *m, PmFrame f,
                        float u0, float yb0, float yt0,
                        float u1, float yb1, float yt1,
                        float v0, float v1,
                        uint32_t mat_side, uint32_t mat_bot,
                        float ao_bot, float ao_top) {
    if (u1 <= u0 + 1e-4f || v1 <= v0 + 1e-4f) return;
    PmV3 p0 = pm_fp(f, u0, yb0, v0), p1 = pm_fp(f, u1, yb1, v0);
    PmV3 p2 = pm_fp(f, u1, yb1, v1), p3 = pm_fp(f, u0, yb0, v1);
    PmV3 p4 = pm_fp(f, u0, yt0, v0), p5 = pm_fp(f, u1, yt1, v0);
    PmV3 p6 = pm_fp(f, u1, yt1, v1), p7 = pm_fp(f, u0, yt0, v1);
    pm_quad(m, p3, p2, p6, p7, ao_bot, ao_bot, ao_top, ao_top, mat_side); /* +V */
    pm_quad(m, p1, p0, p4, p5, ao_bot, ao_bot, ao_top, ao_top, mat_side); /* -V */
    pm_quad(m, p7, p6, p5, p4, ao_top, ao_top, ao_top, ao_top, mat_side); /* +Y */
    pm_quad(m, p0, p1, p2, p3, ao_bot, ao_bot, ao_bot, ao_bot, mat_bot);  /* -Y */
}

static void pm_build_bridge(PmBuf *m, const BowPlatform *p) {
    const float cx = p->cx, cz = p->cz, top_y = p->top_y;
    const float hx = fmaxf(p->hx, 0.6f), hz = fmaxf(p->hz, 0.6f);
    const float thick = pm_clampf(p->deck_thick, 0.32f, 2.0f);
    const float y_bot = top_y - thick;
    const bool along_x = (hx >= hz);

    /* Right-handed bridge frame: U = along span [-L, +L], V = across width [-W, +W]. */
    const PmFrame bf = along_x ? pm_frame(cx, cz, 1.0f, 0.0f)
                               : pm_frame(cx, cz, 0.0f, 1.0f);
    const float L = along_x ? hx : hz;
    const float W = along_x ? hz : hx;

    const float plank_h = 0.055f;
    const float sub_top = top_y - plank_h + 0.01f;
    const float slab_bot = top_y - fminf(0.28f, thick * 0.44f);
    const float curb_w = pm_clampf(W * 0.11f, 0.11f, 0.19f);
    const float deck_w = fmaxf(W - curb_w * 1.45f, 0.25f);

    /* 1. Recessed dark-timber sub-deck (closes plank seams cleanly, zero sky leaks) */
    pm_fbox(m, bf, 0.0f, 0.0f, slab_bot, sub_top,
            L - 0.02f, W - 0.04f, L - 0.02f, W - 0.04f,
            PLAT_MAT_TRIM, PLAT_MAT_TIMBER, PLAT_MAT_TIMBER,
            0.44f, 0.62f, 0.46f, true, true);

    /* 2. Individual beveled warm oak deck planks (exact walkable top = top_y!) */
    const uint32_t n_planks = (uint32_t)pm_clampf(roundf((L * 2.0f) / 0.38f), 4.0f, 22.0f);
    const float pitch = (L * 2.0f) / (float)n_planks;
    const float gap = fminf(0.016f, pitch * 0.06f);
    for (uint32_t i = 0u; i < n_planks; ++i) {
        float u0 = -L + (float)i * pitch + gap;
        float u1 = -L + (float)(i + 1u) * pitch - gap;
        float uc = 0.5f * (u0 + u1);
        float uh = 0.5f * (u1 - u0);
        float r = pm_hash(cx, cz, 307u + i * 11u);
        float ao_p = 0.92f + 0.08f * r;
        pm_fbox(m, bf, uc, 0.0f, top_y - plank_h, top_y,
                uh, deck_w, uh - 0.008f, deck_w - 0.008f,
                PLAT_MAT_TIMBER, PLAT_MAT_TIMBER, PLAT_MAT_TIMBER,
                0.56f, 0.92f, ao_p, false, true);
    }

    /* 3. Graceful slightly-arched underside stone/timber truss ribs (ZERO pillars!) */
    const float arch_crown_y = slab_bot - 0.02f;
    const float arch_drop = pm_clampf(L * 0.16f, 0.24f, 0.48f);
    const float arch_end_y = fminf(y_bot - arch_drop * 0.55f, arch_crown_y - 0.36f);
    const float rib_thick = pm_clampf(thick * 0.24f, 0.14f, 0.22f);
    const float rib_hw = 0.105f;
    const uint32_t arch_segs = (uint32_t)pm_clampf(roundf((L * 2.0f) / 0.68f), 6.0f, 12.0f);

    for (int s = -1; s <= 1; s += 2) {
        float fs = (float)s;
        float kv = fs * (W - curb_w + 0.02f);

        /* Continuous beveled stone side fascia & low sill */
        pm_fbox(m, bf, 0.0f, kv, slab_bot - 0.05f, top_y + 0.05f,
                L, curb_w * 1.04f, L, curb_w * 0.96f,
                PLAT_MAT_LIMESTONE, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                0.52f, 0.92f, 0.94f, true, true);

        /* Longitudinal underside warm oak timber stringer */
        float sv = fs * fmaxf(W * 0.48f, 0.18f);
        pm_fbox(m, bf, 0.0f, sv, slab_bot - 0.14f, slab_bot + 0.01f,
                L * 0.96f, 0.095f, L * 0.96f, 0.095f,
                PLAT_MAT_TIMBER, PLAT_MAT_TIMBER, PLAT_MAT_TIMBER,
                0.42f, 0.62f, 0.62f, true, false);

        /* Arched outer stone rib + vertical timber spandrel truss struts */
        float rv = fs * (W - curb_w - 0.02f);
        float rv0 = rv - rib_hw, rv1 = rv + rib_hw;
        for (uint32_t i = 0u; i < arch_segs; ++i) {
            float t0 = ((float)i / (float)arch_segs) * 2.0f - 1.0f;
            float t1 = ((float)(i + 1u) / (float)arch_segs) * 2.0f - 1.0f;
            float u0 = t0 * (L - 0.08f);
            float u1 = t1 * (L - 0.08f);
            float yt0 = arch_crown_y - (arch_crown_y - arch_end_y) * (t0 * t0);
            float yt1 = arch_crown_y - (arch_crown_y - arch_end_y) * (t1 * t1);
            pm_arch_seg(m, bf, u0, yt0 - rib_thick, yt0, u1, yt1 - rib_thick, yt1,
                        rv0, rv1, PLAT_MAT_LIMESTONE, PLAT_MAT_TRIM, 0.46f, 0.78f);

            /* Timber spandrel strut from arch extrados up to deck fascia */
            if (i > 0u && (slab_bot - yt0) > 0.10f) {
                pm_fbox(m, bf, u0, rv, yt0 - 0.02f, slab_bot + 0.01f,
                        0.065f, rib_hw * 0.72f, 0.075f, rib_hw * 0.78f,
                        PLAT_MAT_TIMBER, PLAT_MAT_TIMBER, PLAT_MAT_TIMBER,
                        0.46f, 0.64f, 0.64f, false, false);
            }
        }

        /* Carved keystone collar at the crown of each arched rib */
        pm_fbox(m, bf, 0.0f, rv, arch_crown_y - rib_thick - 0.05f, slab_bot + 0.03f,
                0.13f, rib_hw * 1.28f, 0.16f, rib_hw * 1.32f,
                PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                0.56f, 0.88f, 0.88f, true, false);

        /* Segmented carved stone curb-blocks (low, open sightlines!) */
        float bol_margin = curb_w * 2.5f;
        float curb_span = (L - bol_margin) * 2.0f;
        if (curb_span > 0.55f) {
            uint32_t n_cb = (uint32_t)pm_clampf(roundf(curb_span / 0.95f), 2.0f, 8.0f);
            float cp = curb_span / (float)n_cb;
            for (uint32_t ci = 0u; ci < n_cb; ++ci) {
                float cu = -(L - bol_margin) + ((float)ci + 0.5f) * cp;
                float ch_len = cp * 0.42f;
                float ch = 0.16f + 0.045f * pm_hash(cx, cz, 401u + (s > 0 ? 17u : 0u) + ci);
                pm_fbox(m, bf, cu, kv, top_y + 0.05f, top_y + ch,
                        ch_len, curb_w * 0.90f, ch_len * 0.90f, curb_w * 0.74f,
                        PLAT_MAT_LIMESTONE, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                        0.62f, 0.96f, 0.99f, false, true);
            }
        }

        /* Low sculpted end-bollards with subtle glowing rune-lantern + end stone brackets */
        for (int e = -1; e <= 1; e += 2) {
            float fe = (float)e;
            float eu = fe * fmaxf(L - curb_w * 1.25f, 0.16f);
            float bw = curb_w * 1.12f;

            /* Stepped end-corbel stone bracket cradling the arch springing */
            float bu_in = eu - fe * 0.16f;
            float bu_out = fe * (L + 0.03f);
            pm_fbox_asym(m, bf, arch_end_y - rib_thick - 0.06f, slab_bot - 0.02f,
                         fminf(bu_in, bu_out), fmaxf(bu_in, bu_out),
                         rv - rib_hw * 1.25f, rv + rib_hw * 1.25f,
                         fminf(bu_in - fe * 0.06f, bu_out), fmaxf(bu_in - fe * 0.06f, bu_out),
                         rv - rib_hw * 1.38f, rv + rib_hw * 1.38f,
                         PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                         0.44f, 0.80f, 0.84f, true, true);

            /* Bollard base collar + shaft */
            pm_fbox(m, bf, eu, kv, top_y + 0.04f, top_y + 0.14f,
                    bw * 1.12f, bw * 1.12f, bw * 0.96f, bw * 0.96f,
                    PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                    0.56f, 0.86f, 0.86f, true, true);
            pm_fbox(m, bf, eu, kv, top_y + 0.14f, top_y + 0.31f,
                    bw * 0.92f, bw * 0.92f, bw * 0.88f, bw * 0.88f,
                    PLAT_MAT_LIMESTONE, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                    0.74f, 0.90f, 0.90f, false, true);

            /* Subtle glowing rune-lantern core (warm gold -> cyan accent) + 4 corner mullions */
            pm_fbox(m, bf, eu, kv, top_y + 0.31f, top_y + 0.43f,
                    bw * 0.56f, bw * 0.56f, bw * 0.56f, bw * 0.56f,
                    PLAT_MAT_RUNE, PLAT_MAT_RUNE, PLAT_MAT_RUNE,
                    0.65f, 0.96f, 0.96f, false, false);
            for (int mu = -1; mu <= 1; mu += 2) {
                for (int mv = -1; mv <= 1; mv += 2) {
                    pm_fbox(m, bf, eu + (float)mu * bw * 0.72f, kv + (float)mv * bw * 0.72f,
                            top_y + 0.31f, top_y + 0.43f,
                            bw * 0.16f, bw * 0.16f, bw * 0.15f, bw * 0.15f,
                            PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                            0.72f, 0.92f, 0.92f, false, false);
                }
            }

            /* Beveled lantern capstone */
            pm_fbox(m, bf, eu, kv, top_y + 0.43f, top_y + 0.50f,
                    bw * 1.14f, bw * 1.14f, bw * 0.98f, bw * 0.98f,
                    PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                    0.66f, 0.96f, 0.96f, true, false);
            pm_fbox(m, bf, eu, kv, top_y + 0.50f, top_y + 0.56f,
                    bw * 0.98f, bw * 0.98f, bw * 0.42f, bw * 0.42f,
                    PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                    0.92f, 1.00f, 1.00f, false, true);
        }
    }

    /* 4. Transverse underside timber/stone cross-ribs + subtle end-face rune-bracket accents */
    const uint32_t n_xribs = (uint32_t)pm_clampf(floorf((L * 2.0f) / 1.7f), 2.0f, 10.0f);
    for (uint32_t i = 0u; i <= n_xribs; ++i) {
        float t = ((float)i / (float)n_xribs) * 2.0f - 1.0f;
        float u = t * (L - 0.20f);
        float yt = arch_crown_y - (arch_crown_y - arch_end_y) * (t * t);
        float rb = fmaxf(yt - rib_thick * 0.45f, slab_bot - 0.34f);
        bool is_end = (i == 0u || i == n_xribs);
        pm_fbox(m, bf, u, 0.0f, rb, slab_bot + 0.01f,
                is_end ? 0.16f : 0.11f, W * 0.92f,
                is_end ? 0.19f : 0.13f, W * 0.98f,
                is_end ? PLAT_MAT_TRIM : PLAT_MAT_TIMBER,
                PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                0.42f, 0.66f, 0.66f, true, false);
    }

    /* Small inlaid glowing rune-stone keystone on each bridge end-face (reads from below) */
    for (int e = -1; e <= 1; e += 2) {
        float fe = (float)e;
        float eu = fe * (L - 0.01f);
        pm_fbox(m, bf, eu, 0.0f, slab_bot - 0.20f, slab_bot + 0.06f,
                0.08f, 0.28f, 0.10f, 0.34f,
                PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                0.52f, 0.86f, 0.88f, true, true);
        pm_fbox(m, bf, eu + fe * 0.06f, 0.0f, slab_bot - 0.12f, slab_bot - 0.01f,
                0.04f, 0.16f, 0.04f, 0.18f,
                PLAT_MAT_RUNE, PLAT_MAT_RUNE, PLAT_MAT_RUNE,
                0.65f, 1.00f, 1.00f, true, true);
    }
}

static void pm_build_jumppad(PmBuf *m, const BowPlatform *p) {
    const float cx = p->cx, cz = p->cz, top_y = p->top_y;
    const float r = fmaxf(fmaxf(p->hx, p->hz), 0.9f);
    const float y0 = fminf(p->base_y, top_y - 0.32f) - 0.22f;
    const uint32_t segs = 16u;
    const float ph16 = PM_TAU / 32.0f;
    const float ph8  = PM_TAU / 16.0f;

    /* 1. Tiered octagonal outer plinth -> 16-gon carved stone medallion collar */
    /* Deep octagonal foundation skirt + visible lower flared tier
     * (apothem 1.16 * cos(pi/8) = 1.072 >= 1.05 so the 16-gon collar seats cleanly). */
    pm_frustum(m, cx, cz, y0, r * 1.28f, top_y - 0.12f, r * 1.22f,
               8u, ph8, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
               0.40f, 0.68f, false, false);
    pm_frustum(m, cx, cz, top_y - 0.12f, r * 1.22f, top_y - 0.065f, r * 1.16f,
               8u, ph8, PLAT_MAT_LIMESTONE, PLAT_MAT_LIMESTONE,
               0.68f, 0.90f, false, true);

    /* Upper 16-gon beveled dark-stone bezel collar (open top -> exact inlaid rings!) */
    pm_frustum(m, cx, cz, top_y - 0.065f, r * 1.05f, top_y, r * 0.96f,
               segs, ph16, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
               0.64f, 0.96f, true, false);

    /* Subtle slightly-proud beveled 16-gon outer medallion rim (frames the rune dish) */
    pm_frustum(m, cx, cz, top_y, r * 0.96f, top_y + 0.042f, r * 0.93f,
               segs, ph16, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
               0.84f, 0.99f, false, false);
    pm_ring_top_ao(m, cx, cz, top_y + 0.042f, r * 0.89f, r * 0.93f,
                   segs, ph16, PLAT_MAT_TRIM, 0.94f, 1.00f);
    pm_frustum_ex(m, cx, cz, top_y, r * 0.86f, top_y + 0.042f, r * 0.89f,
                  segs, ph16, 0.0f, 0.0f,
                  PLAT_MAT_TRIM, PLAT_MAT_TRIM, 0.62f, 0.94f, 0.0f,
                  false, false, true);

    /* 2. Exact top_y inlaid double concentric glowing cyan-gold rune rings +
     *    8 crisp coplanar radial glyph ticks (zero z-fighting at any altitude).
     *    ao = 1.00 => electric cyan, ao = 0.65 => warm gold in platform_fs. */
    pm_ring_top_ao(m, cx, cz, top_y, 0.00f,     r * 0.17f, segs, ph16, PLAT_MAT_RUNE, 1.00f, 0.96f);
    pm_ring_top_ao(m, cx, cz, top_y, r * 0.17f, r * 0.23f, segs, ph16, PLAT_MAT_TRIM, 0.66f, 0.78f);
    pm_ring_top_ao(m, cx, cz, top_y, r * 0.23f, r * 0.37f, segs, ph16, PLAT_MAT_DECK, 0.84f, 0.88f);
    /* Inner concentric glowing warm-gold rune ring */
    pm_ring_top_ao(m, cx, cz, top_y, r * 0.37f, r * 0.47f, segs, ph16, PLAT_MAT_RUNE, 0.65f, 0.65f);
    /* Carved dark-stone channel with 8 radial glyph ticks (gold -> cyan gradient!) */
    pm_ring_top_ticks(m, cx, cz, top_y, r * 0.47f, r * 0.69f, segs, ph16, 2u,
                      0.14f, 0.20f,
                      PLAT_MAT_TRIM, 0.70f, 0.74f,
                      PLAT_MAT_RUNE, 0.65f, 1.00f);
    /* Outer concentric glowing electric-cyan rune ring */
    pm_ring_top_ao(m, cx, cz, top_y, r * 0.69f, r * 0.81f, segs, ph16, PLAT_MAT_RUNE, 1.00f, 1.00f);
    /* Inner shadow groove tucked under the raised outer rim */
    pm_ring_top_ao(m, cx, cz, top_y, r * 0.81f, r * 0.86f, segs, ph16, PLAT_MAT_TRIM, 0.72f, 0.58f);

    /* 3. Four small angled inward-pointing bronze/stone rune-fins (cardinal) */
    const float fw = pm_clampf(r * 0.095f, 0.09f, 0.16f);
    for (uint32_t k = 0u; k < 4u; ++k) {
        float ang = (float)k * (PM_TAU * 0.25f);
        PmFrame ff = pm_frame_angle(cx, cz, ang);

        /* Broad seated bronze/stone fin base leaning inward */
        pm_fbox_asym(m, ff, top_y - 0.08f, top_y + 0.11f,
                     -fw, fw, r * 0.88f, r * 1.15f,
                     -fw * 0.76f, fw * 0.76f, r * 0.81f, r * 1.06f,
                     PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                     0.50f, 0.88f, 0.90f, false, false);
        /* Swept inward-pointing tapered fin crest */
        pm_fbox_asym(m, ff, top_y + 0.11f, top_y + 0.27f,
                     -fw * 0.76f, fw * 0.76f, r * 0.81f, r * 1.06f,
                     -fw * 0.34f, fw * 0.34f, r * 0.72f, r * 0.86f,
                     PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                     0.82f, 0.98f, 1.00f, false, true);
        /* Crisp glowing rune-inlay spine along the inward-facing angled edge */
        pm_fbox_asym(m, ff, top_y + 0.04f, top_y + 0.25f,
                     -fw * 0.24f, fw * 0.24f, r * 0.80f, r * 0.85f,
                     -fw * 0.14f, fw * 0.14f, r * 0.70f, r * 0.76f,
                     PLAT_MAT_RUNE, PLAT_MAT_RUNE, PLAT_MAT_RUNE,
                     0.65f, 1.00f, 1.00f, false, true);
    }

    /* 4. Four low diagonal carved stone bezel clasps reinforcing the octagon */
    for (uint32_t k = 0u; k < 4u; ++k) {
        float ang = ((float)k + 0.5f) * (PM_TAU * 0.25f);
        PmFrame ff = pm_frame_angle(cx, cz, ang);
        pm_fbox_asym(m, ff, top_y - 0.07f, top_y + 0.095f,
                     -fw * 0.72f, fw * 0.72f, r * 0.89f, r * 1.11f,
                     -fw * 0.52f, fw * 0.52f, r * 0.87f, r * 1.01f,
                     PLAT_MAT_LIMESTONE, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                     0.54f, 0.92f, 0.98f, false, true);
    }
}

bool platform_mesh_build(id<MTLDevice> dev,
                         const BowPlatform *plats,
                         uint32_t count,
                         PlatformMeshBank *out) {
    if (!dev || !out) return false;
    platform_mesh_release(out);
    if (count == 0u || !plats) return true;

    PmBuf buf = {0};
    for (uint32_t i = 0u; i < count; ++i) {
        const BowPlatform *p = &plats[i];
        switch (p->kind) {
            case PLAT_TOWER:   pm_build_tower(&buf, p);   break;
            case PLAT_STEP:    pm_build_step(&buf, p);    break;
            case PLAT_BRIDGE:  pm_build_bridge(&buf, p);  break;
            case PLAT_JUMPPAD: pm_build_jumppad(&buf, p); break;
            default:           pm_build_step(&buf, p);    break;
        }
        if (buf.oom) {
            pm_free(&buf);
            return false;
        }
    }

    if (buf.vlen == 0u || buf.ilen == 0u) {
        pm_free(&buf);
        return true;
    }

    id<MTLBuffer> vb = [dev newBufferWithBytes:buf.v
                                        length:sizeof(PlatVert) * (size_t)buf.vlen
                                       options:MTLResourceStorageModeShared];
    id<MTLBuffer> ib = [dev newBufferWithBytes:buf.idx
                                        length:sizeof(uint32_t) * (size_t)buf.ilen
                                       options:MTLResourceStorageModeShared];
    uint32_t vc = buf.vlen;
    uint32_t ic = buf.ilen;
    pm_free(&buf);

    if (!vb || !ib) return false;
    vb.label = @"bow.platforms.vb";
    ib.label = @"bow.platforms.ib";
    out->vb = vb;
    out->ib = ib;
    out->vertexCount = vc;
    out->indexCount = ic;
    return true;
}

void platform_mesh_release(PlatformMeshBank *bank) {
    if (!bank) return;
    bank->vb = nil;
    bank->ib = nil;
    bank->vertexCount = 0u;
    bank->indexCount = 0u;
}
