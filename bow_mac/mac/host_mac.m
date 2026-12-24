#if !__has_feature(objc_arc)
#error "bow_mac/mac/host_mac.m requires ARC: compile with -fobjc-arc"
#endif
#import <Cocoa/Cocoa.h>
#import <QuartzCore/QuartzCore.h>
#import <Metal/Metal.h>
#import <CoreGraphics/CoreGraphics.h>
#include <dispatch/dispatch.h>
#include <math.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "host_mac.h"
#include "platform_mesh.h"
#include "vfx_mac.h"
#include "horde_host.h"

#define BOW_PI 3.14159265358979323846f
#define BOW_TAU 6.28318530717958647692f
#define BOW_FRAME_STRIDE 768u
#define BOW_SHADOW_RES 2048u
#define BOW_POLLEN_COUNT 24000u
#define BOW_GRASS_TARGET 45000u
#define BOW_MAX_BURSTS 32u
#define BOW_BURST_PARTS 256u
#define BOW_ARROW_STRIDE (BOW_MAX_ARROWS * (uint32_t)sizeof(BowArrow))
#define BOW_BURST_STRIDE (BOW_MAX_BURSTS * 32u)
#define BOW_FLOW_BYTES (HORDE_FLOW_DIM * HORDE_FLOW_DIM * 2u)
#define BOW_CLUSTER_BYTES (VFX_CLUSTER_COUNT * 8u)
#define BOW_CAP_W 1920u
#define BOW_CAP_H 1080u

typedef struct { float px, py, pz, nx, ny, nz, path, pad; } TerrainVert;
typedef struct { float px, py, pz, nx, ny, nz, u, v; uint32_t mat; float sway; } MeshVert;
typedef struct { float x, y, z, yaw, height, width, lean, tint; } GrassInst;
typedef struct { float x, z, bed_y, pad; } WaterVert;
typedef struct { float inv_x, inv_y, weight; uint32_t is_first; } BloomParams;
typedef struct { float x, y, z, t0, nx, ny, nz; uint32_t kind_seed; } BowBurst;

_Static_assert(sizeof(TerrainVert) == 32, "TerrainVert");
_Static_assert(sizeof(MeshVert) == 40, "MeshVert");
_Static_assert(sizeof(GrassInst) == 32, "GrassInst");
_Static_assert(sizeof(WaterVert) == 16, "WaterVert");
_Static_assert(sizeof(BloomParams) == 16, "BloomParams");
_Static_assert(sizeof(BowBurst) == 32, "BowBurst");
_Static_assert(sizeof(BowFrame) <= BOW_FRAME_STRIDE && (BOW_FRAME_STRIDE % 256u) == 0u, "BowFrame stride");

static int cmp_float(const void *a, const void *b) {
    float x = *(const float *)a, y = *(const float *)b;
    return (x > y) - (x < y);
}

static void build_ground_light_vp(float sun_x, float sun_y, float sun_z,
                                  float focus_x, float focus_y, float focus_z,
                                  float half_ext, float out[16]) {
    float fx = -sun_x, fy = -sun_y, fz = -sun_z;
    float fl = sqrtf(fx * fx + fy * fy + fz * fz);
    if (fl > 1e-6f) { float inv = 1.0f / fl; fx *= inv; fy *= inv; fz *= inv; }
    else { fx = 0.0f; fy = -1.0f; fz = 0.0f; }

    /* s = normalize(cross(f, (0, 1, 0))) = normalize((-fz, 0, fx)) */
    float sx = -fz, sy = 0.0f, sz = fx;
    float sl = sqrtf(sx * sx + sz * sz);
    if (sl > 1e-6f) { float inv = 1.0f / sl; sx *= inv; sz *= inv; }
    else { sx = 1.0f; sy = 0.0f; sz = 0.0f; }

    /* u = cross(s, f) */
    float ux = sy * fz - sz * fy;
    float uy = sz * fx - sx * fz;
    float uz = sx * fy - sy * fx;

    /* Snap focus X/Y in light space to shadow texel grid to prevent shimmer. */
    float lx = sx * focus_x + sy * focus_y + sz * focus_z;
    float ly = ux * focus_x + uy * focus_y + uz * focus_z;
    float lz = -(fx * focus_x + fy * focus_y + fz * focus_z);
    float texel = (half_ext * 2.0f) / (float)BOW_SHADOW_RES;
    float slx = floorf(lx / texel + 0.5f) * texel;
    float sly = floorf(ly / texel + 0.5f) * texel;

    float wx = sx * slx + ux * sly - fx * lz;
    float wy = sy * slx + uy * sly - fy * lz;
    float wz = sz * slx + uz * sly - fz * lz;

    const float back = 180.0f, zn = 1.0f, zf = 360.0f;
    float ex = wx - fx * back, ey = wy - fy * back, ez = wz - fz * back;
    float tx = -(sx * ex + sy * ey + sz * ez);
    float ty = -(ux * ex + uy * ey + uz * ez);
    float tz =  (fx * ex + fy * ey + fz * ez);

    float ox = 1.0f / half_ext;
    float oy = 1.0f / half_ext;
    float oz = 1.0f / (zn - zf);
    float ow = zn * oz;

    out[0]  = sx * ox; out[1]  = ux * oy; out[2]  = -fx * oz; out[3]  = 0.0f;
    out[4]  = sy * ox; out[5]  = uy * oy; out[6]  = -fy * oz; out[7]  = 0.0f;
    out[8]  = sz * ox; out[9]  = uz * oy; out[10] = -fz * oz; out[11] = 0.0f;
    out[12] = tx * ox; out[13] = ty * oy; out[14] = tz * oz + ow; out[15] = 1.0f;
}

static float wrap_angle_rad(float a) {
    while (a > BOW_PI)  a -= BOW_TAU;
    while (a < -BOW_PI) a += BOW_TAU;
    return a;
}

/* Gribb-Hartmann inward-pointing normalized frustum planes for column-major
 * Metal clip matrices (x,y in [-w, w], z in [0, w]; inside <=> dot(n,p)+d >= 0). */
static void extract_frustum_planes(const float m[16], float out[24]) {
    const float r0[4] = { m[0], m[4], m[8],  m[12] };
    const float r1[4] = { m[1], m[5], m[9],  m[13] };
    const float r2[4] = { m[2], m[6], m[10], m[14] };
    const float r3[4] = { m[3], m[7], m[11], m[15] };
    float p[6][4] = {
        { r3[0] + r0[0], r3[1] + r0[1], r3[2] + r0[2], r3[3] + r0[3] }, /* left   */
        { r3[0] - r0[0], r3[1] - r0[1], r3[2] - r0[2], r3[3] - r0[3] }, /* right  */
        { r3[0] + r1[0], r3[1] + r1[1], r3[2] + r1[2], r3[3] + r1[3] }, /* bottom */
        { r3[0] - r1[0], r3[1] - r1[1], r3[2] - r1[2], r3[3] - r1[3] }, /* top    */
        { r2[0],         r2[1],         r2[2],         r2[3]         }, /* near   */
        { r3[0] - r2[0], r3[1] - r2[1], r3[2] - r2[2], r3[3] - r2[3] }, /* far    */
    };
    for (int i = 0; i < 6; i++) {
        float len = sqrtf(p[i][0] * p[i][0] + p[i][1] * p[i][1] + p[i][2] * p[i][2]);
        float inv = len > 1e-8f ? (1.0f / len) : 0.0f;
        out[i * 4 + 0] = p[i][0] * inv;
        out[i * 4 + 1] = p[i][1] * inv;
        out[i * 4 + 2] = p[i][2] * inv;
        out[i * 4 + 3] = p[i][3] * inv;
    }
}

static BOOL parse_horde_token(const char *s, size_t len, uint32_t *out) {
    while (len > 0 && (*s == ' ' || *s == '\t' || *s == '\n' || *s == '\r')) { s++; len--; }
    while (len > 0 && (s[len - 1] == ' ' || s[len - 1] == '\t' || s[len - 1] == '\n' || s[len - 1] == '\r')) len--;
    if (len == 0) return NO;
    uint64_t mult = 1u;
    if (s[len - 1] == 'k' || s[len - 1] == 'K') {
        if (len < 2) return NO;
        mult = 1000u;
        len--;
    }
    uint64_t acc = 0u;
    for (size_t i = 0; i < len; i++) {
        if (s[i] < '0' || s[i] > '9') return NO;
        acc = acc * 10u + (uint64_t)(s[i] - '0');
        if (acc > 0xFFFFFFFFu) return NO;
    }
    uint64_t tot = acc * mult;
    if (tot > 0xFFFFFFFFu) return NO;
    *out = (uint32_t)tot;
    return YES;
}

static const char *arrow_kind_label(uint32_t kind) {
    switch (kind) {
        case 0u: return "[1:Pierce]";
        case 1u: return "[2:Solar]";
        case 2u: return "[3:Vortex]";
        case 3u: return "[4:Volley]";
        default: return "[1:Pierce]";
    }
}

static uint32_t rng_u32(uint32_t *s) {
    *s = (*s) * 1664525u + 1013904223u;
    uint32_t x = *s;
    x = ((x >> 16u) ^ x) * 0x45d9f3bu;
    x = ((x >> 16u) ^ x) * 0x45d9f3bu;
    return (x >> 16u) ^ x;
}
static float rng_f32(uint32_t *s) {
    return (float)(rng_u32(s) & 0x00FFFFFFu) / 16777215.0f;
}

// ---- Tiny Procedural Mesh Builder (CCW front faces, RH +Y up) ----

typedef struct { float x, y, z; } V3;
static inline V3 v3(float x, float y, float z) { return (V3){x, y, z}; }
static inline V3 v3_add(V3 a, V3 b) { return v3(a.x + b.x, a.y + b.y, a.z + b.z); }
static inline V3 v3_sub(V3 a, V3 b) { return v3(a.x - b.x, a.y - b.y, a.z - b.z); }
static inline V3 v3_mul(V3 a, float s) { return v3(a.x * s, a.y * s, a.z * s); }
static inline float v3_dot(V3 a, V3 b) { return a.x * b.x + a.y * b.y + a.z * b.z; }
static inline V3 v3_cross(V3 a, V3 b) {
    return v3(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x);
}
static inline V3 v3_norm(V3 a) {
    float l = sqrtf(v3_dot(a, a));
    return l > 1e-6f ? v3_mul(a, 1.0f / l) : v3(0.0f, 1.0f, 0.0f);
}

typedef struct {
    MeshVert *v;
    uint32_t len, cap;
} MeshBuf;

static void mb_push(MeshBuf *m, V3 p, V3 n, float u, float v, uint32_t mat, float sway) {
    if (m->len == m->cap) {
        uint32_t nc = m->cap ? m->cap * 2u : 256u;
        MeshVert *nv = realloc(m->v, sizeof(MeshVert) * (size_t)nc);
        if (!nv) return;
        m->v = nv; m->cap = nc;
    }
    m->v[m->len++] = (MeshVert){ p.x, p.y, p.z, n.x, n.y, n.z, u, v, mat, sway };
}

static void mb_tri_flat(MeshBuf *m, V3 a, V3 b, V3 c, float ua, float va, float ub, float vb, float uc, float vc, uint32_t mat, float sa, float sb, float sc) {
    V3 n = v3_norm(v3_cross(v3_sub(b, a), v3_sub(c, a)));
    mb_push(m, a, n, ua, va, mat, sa);
    mb_push(m, b, n, ub, vb, mat, sb);
    mb_push(m, c, n, uc, vc, mat, sc);
}

static void mb_quad_flat(MeshBuf *m, V3 a, V3 b, V3 c, V3 d, uint32_t mat, float sway) {
    mb_tri_flat(m, a, b, c, 0, 0, 1, 0, 1, 1, mat, sway, sway, sway);
    mb_tri_flat(m, a, c, d, 0, 0, 1, 1, 0, 1, mat, sway, sway, sway);
}

static void mb_tapered_box(MeshBuf *m, float cx, float y0, float cz, float bx, float bz, float tx, float tz, float h, uint32_t mat) {
    float y1 = y0 + h;
    V3 p[8] = {
        v3(cx - bx, y0, cz - bz), v3(cx + bx, y0, cz - bz), v3(cx + bx, y0, cz + bz), v3(cx - bx, y0, cz + bz),
        v3(cx - tx, y1, cz - tz), v3(cx + tx, y1, cz - tz), v3(cx + tx, y1, cz + tz), v3(cx - tx, y1, cz + tz),
    };
    mb_quad_flat(m, p[3], p[2], p[6], p[7], mat, 0.0f); // +Z
    mb_quad_flat(m, p[1], p[0], p[4], p[5], mat, 0.0f); // -Z
    mb_quad_flat(m, p[2], p[1], p[5], p[6], mat, 0.0f); // +X
    mb_quad_flat(m, p[0], p[3], p[7], p[4], mat, 0.0f); // -X
    mb_quad_flat(m, p[7], p[6], p[5], p[4], mat, 0.0f); // +Y
    mb_quad_flat(m, p[0], p[1], p[2], p[3], mat, 0.0f); // -Y
}

static void mb_frustum(MeshBuf *m, float cx, float cz, float y0, float r0, float y1, float r1,
                       int segs, uint32_t mat, float sw0, float sw1, BOOL cap_bot, BOOL cap_top, BOOL flat) {
    float dy = y1 - y0;
    float dr = r0 - r1;
    float inv_l = 1.0f / fmaxf(sqrtf(dy * dy + dr * dr), 1e-5f);
    float nr = dy * inv_l, ny = dr * inv_l;
    for (int i = 0; i < segs; i++) {
        float a0 = BOW_TAU * (float)i / (float)segs;
        float a1 = BOW_TAU * (float)(i + 1) / (float)segs;
        float c0 = cosf(a0), s0 = sinf(a0), c1 = cosf(a1), s1 = sinf(a1);
        V3 b0 = v3(cx + c0 * r0, y0, cz + s0 * r0);
        V3 b1 = v3(cx + c1 * r0, y0, cz + s1 * r0);
        V3 t0 = v3(cx + c0 * r1, y1, cz + s0 * r1);
        V3 t1 = v3(cx + c1 * r1, y1, cz + s1 * r1);
        if (flat) {
            if (r1 > 1e-4f) {
                mb_tri_flat(m, b0, t0, t1, 0, 0, 0, 1, 1, 1, mat, sw0, sw1, sw1);
                mb_tri_flat(m, b0, t1, b1, 0, 0, 1, 1, 1, 0, mat, sw0, sw1, sw0);
            } else {
                mb_tri_flat(m, b0, t0, b1, 0, 0, 0.5f, 1, 1, 0, mat, sw0, sw1, sw0);
            }
        } else {
            V3 n0 = v3(c0 * nr, ny, s0 * nr);
            V3 n1 = v3(c1 * nr, ny, s1 * nr);
            if (r1 > 1e-4f) {
                mb_push(m, b0, n0, 0, 0, mat, sw0); mb_push(m, t0, n0, 0, 1, mat, sw1); mb_push(m, t1, n1, 1, 1, mat, sw1);
                mb_push(m, b0, n0, 0, 0, mat, sw0); mb_push(m, t1, n1, 1, 1, mat, sw1); mb_push(m, b1, n1, 1, 0, mat, sw0);
            } else {
                V3 nt = v3_norm(v3_add(n0, n1));
                mb_push(m, b0, n0, 0, 0, mat, sw0); mb_push(m, t0, nt, 0.5f, 1, mat, sw1); mb_push(m, b1, n1, 1, 0, mat, sw0);
            }
        }
        if (cap_top && r1 > 1e-4f) {
            mb_tri_flat(m, v3(cx, y1, cz), t1, t0, 0.5f, 1, 1, 1, 0, 1, mat, sw1, sw1, sw1);
        }
        if (cap_bot && r0 > 1e-4f) {
            mb_tri_flat(m, v3(cx, y0, cz), b0, b1, 0.5f, 0, 0, 0, 1, 0, mat, sw0, sw0, sw0);
        }
    }
}

static void mb_tube_seg(MeshBuf *m, V3 a, V3 b, float ra, float rb, int segs, uint32_t mat, float va, float vb) {
    V3 axis = v3_sub(b, a);
    V3 t = v3_norm(axis);
    V3 ref = fabsf(t.y) < 0.9f ? v3(0, 1, 0) : v3(1, 0, 0);
    V3 u = v3_norm(v3_cross(t, ref));
    V3 w = v3_cross(t, u);
    for (int i = 0; i < segs; i++) {
        float ang0 = BOW_TAU * (float)i / (float)segs;
        float ang1 = BOW_TAU * (float)(i + 1) / (float)segs;
        V3 d0 = v3_add(v3_mul(u, cosf(ang0)), v3_mul(w, sinf(ang0)));
        V3 d1 = v3_add(v3_mul(u, cosf(ang1)), v3_mul(w, sinf(ang1)));
        V3 p0 = v3_add(a, v3_mul(d0, ra));
        V3 p1 = v3_add(a, v3_mul(d1, ra));
        V3 q0 = v3_add(b, v3_mul(d0, rb));
        V3 q1 = v3_add(b, v3_mul(d1, rb));
        float u0 = (float)i / (float)segs, u1 = (float)(i + 1) / (float)segs;
        // cross(p1 - p0, q0 - p0) = cross(w, t) = +u (outward!)
        if (rb > 1e-4f) {
            mb_push(m, p0, d0, u0, va, mat, 0.0f); mb_push(m, p1, d1, u1, va, mat, 0.0f); mb_push(m, q1, d1, u1, vb, mat, 0.0f);
            mb_push(m, p0, d0, u0, va, mat, 0.0f); mb_push(m, q1, d1, u1, vb, mat, 0.0f); mb_push(m, q0, d0, u0, vb, mat, 0.0f);
        } else {
            V3 nt = v3_norm(v3_add(v3_add(d0, d1), v3_mul(t, 0.8f)));
            mb_push(m, p0, d0, u0, va, mat, 0.0f); mb_push(m, p1, d1, u1, va, mat, 0.0f); mb_push(m, b, nt, 0.5f, vb, mat, 0.0f);
        }
    }
}

static V3 ico_disp(V3 d, float rx, float ry, float rz, float wobble, float seed) {
    float n = 1.0f + wobble * (sinf(d.x * 3.7f + seed) * cosf(d.z * 3.3f - seed * 0.7f) * 0.65f
                             + sinf(d.y * 4.5f + d.x * 2.1f + seed * 1.3f) * 0.35f);
    return v3(d.x * rx * n, d.y * ry * n, d.z * rz * n);
}

static void mb_blob(MeshBuf *m, V3 center, float rx, float ry, float rz, float wobble, float seed,
                    uint32_t mat, float sway, BOOL smooth_normals) {
    const float phi = 1.6180339f;
    V3 iv[12] = {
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
    for (int i = 0; i < 20; i++) {
        V3 a = iv[f[i][0]], b = iv[f[i][1]], c = iv[f[i][2]];
        V3 ab = v3_norm(v3_add(a, b)), bc = v3_norm(v3_add(b, c)), ca = v3_norm(v3_add(c, a));
        V3 sub[4][3] = { {a, ab, ca}, {b, bc, ab}, {c, ca, bc}, {ab, bc, ca} };
        for (int s = 0; s < 4; s++) {
            V3 da = sub[s][0], db = sub[s][1], dc = sub[s][2];
            V3 pa = ico_disp(da, rx, ry, rz, wobble, seed);
            V3 pb = ico_disp(db, rx, ry, rz, wobble, seed);
            V3 pc = ico_disp(dc, rx, ry, rz, wobble, seed);
            V3 fn = v3_cross(v3_sub(pb, pa), v3_sub(pc, pa));
            V3 mid = v3_add(v3_add(pa, pb), pc);
            if (v3_dot(fn, mid) < 0.0f) { V3 tp = pb; pb = pc; pc = tp; V3 td = db; db = dc; dc = td; fn = v3_mul(fn, -1.0f); }
            fn = v3_norm(fn);
            float va = da.y * 0.5f + 0.5f, vb = db.y * 0.5f + 0.5f, vc = dc.y * 0.5f + 0.5f;
            V3 na = smooth_normals ? v3_norm(v3_add(v3_mul(da, 0.7f), v3_mul(fn, 0.3f))) : fn;
            V3 nb = smooth_normals ? v3_norm(v3_add(v3_mul(db, 0.7f), v3_mul(fn, 0.3f))) : fn;
            V3 nc = smooth_normals ? v3_norm(v3_add(v3_mul(dc, 0.7f), v3_mul(fn, 0.3f))) : fn;
            mb_push(m, v3_add(center, pa), na, 0, va, mat, sway);
            mb_push(m, v3_add(center, pb), nb, 0, vb, mat, sway);
            mb_push(m, v3_add(center, pc), nc, 0, vc, mat, sway);
        }
    }
}

static MeshBuf build_prop_mesh(uint32_t kind) {
    MeshBuf m = {0};
    if (kind == PROP_PINE) {
        mb_frustum(&m, 0, 0, -0.3f, 0.34f, 3.4f, 0.16f, 7, 0u, 0.0f, 0.12f, NO, NO, YES);
        mb_frustum(&m, 0, 0, 1.65f, 2.35f, 4.45f, 0.48f, 8, 1u, 0.18f, 0.38f, YES, NO, YES);
        mb_frustum(&m, 0, 0, 3.35f, 1.98f, 6.20f, 0.38f, 8, 1u, 0.34f, 0.58f, YES, NO, YES);
        mb_frustum(&m, 0, 0, 5.10f, 1.52f, 7.85f, 0.24f, 7, 1u, 0.54f, 0.80f, YES, NO, YES);
        mb_frustum(&m, 0, 0, 6.80f, 1.05f, 9.65f, 0.00f, 7, 1u, 0.76f, 1.05f, YES, NO, YES);
    } else if (kind == PROP_AUTUMN) {
        mb_frustum(&m, 0, 0, -0.3f, 0.36f, 3.5f, 0.18f, 7, 0u, 0.0f, 0.18f, NO, NO, YES);
        mb_tube_seg(&m, v3(0, 2.3f, 0), v3(0.95f, 3.85f, 0.35f), 0.14f, 0.08f, 5, 0u, 0, 1);
        mb_tube_seg(&m, v3(0, 2.5f, 0), v3(-0.85f, 3.95f, -0.30f), 0.13f, 0.07f, 5, 0u, 0, 1);
        mb_blob(&m, v3(0.0f, 5.05f, 0.0f), 2.15f, 1.75f, 2.05f, 0.16f, 1.2f, 2u, 0.65f, YES);
        mb_blob(&m, v3(1.15f, 4.25f, 0.45f), 1.45f, 1.18f, 1.38f, 0.15f, 3.7f, 2u, 0.52f, YES);
        mb_blob(&m, v3(-1.05f, 4.35f, -0.40f), 1.50f, 1.22f, 1.42f, 0.15f, 6.1f, 2u, 0.55f, YES);
        mb_blob(&m, v3(0.15f, 6.25f, -0.25f), 1.40f, 1.15f, 1.35f, 0.14f, 8.9f, 2u, 0.88f, YES);
    } else if (kind == PROP_BOULDER) {
        mb_blob(&m, v3(0.0f, 0.52f, 0.0f), 1.05f, 0.72f, 0.92f, 0.24f, 2.4f, 3u, 0.0f, NO);
    } else if (kind == PROP_ARCH) {
        const float px = 3.15f;
        for (int s = -1; s <= 1; s += 2) {
            float x = (float)s * px;
            // Stepped plinth, tall tapered pillar, and capstone.
            mb_tapered_box(&m, x, -0.4f, 0.0f, 1.12f, 1.05f, 0.96f, 0.90f, 0.95f, 4u);
            mb_tapered_box(&m, x, 0.55f, 0.0f, 0.84f, 0.78f, 0.64f, 0.62f, 6.10f, 4u);
            mb_tapered_box(&m, x, 6.65f, 0.0f, 0.78f, 0.74f, 0.96f, 0.88f, 0.55f, 4u);
        }
        // Massive weathered lintel + subtle upper crown stone.
        mb_tapered_box(&m, 0.0f, 7.20f, 0.0f, 4.65f, 0.92f, 4.35f, 0.84f, 1.18f, 4u);
        mb_tapered_box(&m, 0.0f, 8.38f, 0.0f, 1.55f, 0.72f, 1.25f, 0.60f, 0.42f, 4u);
    } else if (kind == PROP_STONE) {
        mb_tapered_box(&m, 0.0f, -0.4f, 0.0f, 0.62f, 0.42f, 0.46f, 0.30f, 2.85f, 4u);
        mb_tapered_box(&m, 0.04f, 2.45f, 0.0f, 0.46f, 0.30f, 0.18f, 0.14f, 0.95f, 4u);
    } else {
        // PROP_TARGET: wooden A-frame easel + tilted circular straw disc facing +Z.
        mb_tube_seg(&m, v3(-0.62f, -0.15f, 0.22f), v3(-0.18f, 2.15f, -0.12f), 0.055f, 0.048f, 6, 0u, 0, 1);
        mb_tube_seg(&m, v3( 0.62f, -0.15f, 0.22f), v3( 0.18f, 2.15f, -0.12f), 0.055f, 0.048f, 6, 0u, 0, 1);
        mb_tube_seg(&m, v3( 0.00f, -0.15f, -0.92f), v3(0.00f, 2.08f, -0.12f), 0.052f, 0.045f, 6, 0u, 0, 1);
        mb_tube_seg(&m, v3(-0.56f, 0.78f, 0.10f), v3(0.56f, 0.78f, 0.10f), 0.042f, 0.042f, 6, 0u, 0, 1);
        const float cy = 1.42f, cz = 0.08f, r = 0.74f, half_t = 0.10f;
        const float tilt = -0.16f; // leans slightly back
        const float ct = cosf(tilt), st = sinf(tilt);
        const int segs = 24;
        V3 fc = v3(0.0f, cy - half_t * st, cz + half_t * ct);
        V3 bc = v3(0.0f, cy + half_t * st, cz - half_t * ct);
        for (int i = 0; i < segs; i++) {
            float a0 = BOW_TAU * (float)i / (float)segs;
            float a1 = BOW_TAU * (float)(i + 1) / (float)segs;
            float c0 = cosf(a0), s0 = sinf(a0), c1 = cosf(a1), s1 = sinf(a1);
            V3 f0 = v3(c0 * r, cy + s0 * r * ct - half_t * st, cz + s0 * r * st + half_t * ct);
            V3 f1 = v3(c1 * r, cy + s1 * r * ct - half_t * st, cz + s1 * r * st + half_t * ct);
            V3 b0 = v3(c0 * r, cy + s0 * r * ct + half_t * st, cz + s0 * r * st - half_t * ct);
            V3 b1 = v3(c1 * r, cy + s1 * r * ct + half_t * st, cz + s1 * r * st - half_t * ct);
            // Front face (+Z): CCW is (fc, f0, f1)
            mb_tri_flat(&m, fc, f0, f1, 0, 0, c0, s0, c1, s1, 6u, 0, 0, 0);
            // Back face (-Z): CCW is (bc, b1, b0)
            mb_tri_flat(&m, bc, b1, b0, 0, 0, c1, s1, c0, s0, 5u, 0, 0, 0);
            // Straw rim
            mb_quad_flat(&m, f0, b0, b1, f1, 5u, 0.0f);
        }
    }
    return m;
}

static MeshBuf build_arrow_mesh(void) {
    MeshBuf m = {0};
    // World-space arrow (+Z = forward, ~0.865 m long; tip embeds 6.5 cm past contact point z=0).
    mb_tube_seg(&m, v3(0.0f, 0.0f, -0.80f), v3(0.0f, 0.0f, 0.0f), 0.0085f, 0.0080f, 7, 13u, 0.0f, 1.0f);
    mb_tube_seg(&m, v3(0.0f, 0.0f, 0.0f), v3(0.0f, 0.0f, 0.065f), 0.019f, 0.0f, 6, 15u, 0.0f, 1.0f);
    for (int k = 0; k < 3; k++) {
        float ang = (float)k * (BOW_TAU / 3.0f) + 0.35f;
        V3 dir = v3(cosf(ang), sinf(ang), 0.0f);
        V3 v0 = v3(0.0f, 0.0f, -0.785f);
        V3 v1 = v3(0.0f, 0.0f, -0.635f);
        V3 v2 = v3_add(v3(0.0f, 0.0f, -0.675f), v3_mul(dir, 0.030f));
        V3 v3p = v3_add(v3(0.0f, 0.0f, -0.770f), v3_mul(dir, 0.033f));
        mb_quad_flat(&m, v0, v1, v2, v3p, 14u, 0.0f);
    }
    return m;
}

static MeshBuf build_viewmodel_mesh(void) {
    MeshBuf m = {0};
    // 22-segment sleek wooden recurve bow in local space (grip at origin, limbs along Y, belly +Z).
    const int nseg = 22;
    const int ring = 10;
    V3 pts[23];
    float rx[23], rz[23];
    for (int i = 0; i <= nseg; i++) {
        float s = ((float)i / (float)nseg) * 2.0f - 1.0f; // -1..+1
        float as = fabsf(s);
        float y = s * 0.48f;
        // Classic recurve profile: riser slightly forward (-Z), limbs sweep back (+Z), tips flick forward.
        float z = -0.09f + 0.21f * as * as - 0.055f * powf(fmaxf(as - 0.68f, 0.0f) / 0.32f, 2.0f);
        pts[i] = v3(0.0f, y, z);
        float grip = as < 0.16f ? 1.0f : 0.0f;
        float tip_taper = (i == 0 || i == nseg) ? 0.35f : 1.0f;
        rx[i] = ((0.014f * (1.0f - 0.62f * as)) + grip * 0.004f) * tip_taper;
        rz[i] = ((0.011f * (1.0f - 0.58f * as)) + grip * 0.005f) * tip_taper;
    }
    for (int i = 0; i < nseg; i++) {
        V3 a = pts[i], b = pts[i + 1];
        V3 ta = v3_norm(v3_sub(pts[i < nseg ? i + 1 : i], pts[i > 0 ? i - 1 : i]));
        V3 tb = v3_norm(v3_sub(pts[i + 1 < nseg ? i + 2 : nseg], pts[i]));
        V3 ua = v3(1, 0, 0), wa = v3_norm(v3_cross(ua, ta));
        V3 ub = v3(1, 0, 0), wb = v3_norm(v3_cross(ub, tb));
        float smid = fabsf(((float)i + 0.5f) / (float)nseg * 2.0f - 1.0f);
        uint32_t mat = smid < 0.15f ? 11u : 10u;
        float va = (float)i / (float)nseg, vb = (float)(i + 1) / (float)nseg;
        for (int j = 0; j < ring; j++) {
            float a0 = BOW_TAU * (float)j / (float)ring;
            float a1 = BOW_TAU * (float)(j + 1) / (float)ring;
            float c0 = cosf(a0), s0 = sinf(a0), c1 = cosf(a1), s1 = sinf(a1);
            V3 p0 = v3_add(a, v3_add(v3_mul(ua, c0 * rx[i]), v3_mul(wa, s0 * rz[i])));
            V3 p1 = v3_add(a, v3_add(v3_mul(ua, c1 * rx[i]), v3_mul(wa, s1 * rz[i])));
            V3 q0 = v3_add(b, v3_add(v3_mul(ub, c0 * rx[i + 1]), v3_mul(wb, s0 * rz[i + 1])));
            V3 q1 = v3_add(b, v3_add(v3_mul(ub, c1 * rx[i + 1]), v3_mul(wb, s1 * rz[i + 1])));
            V3 na0 = v3_norm(v3_add(v3_mul(ua, c0), v3_mul(wa, s0)));
            V3 na1 = v3_norm(v3_add(v3_mul(ua, c1), v3_mul(wa, s1)));
            V3 nb0 = v3_norm(v3_add(v3_mul(ub, c0), v3_mul(wb, s0)));
            V3 nb1 = v3_norm(v3_add(v3_mul(ub, c1), v3_mul(wb, s1)));
            // Check outward winding: ua=(1,0,0), ta=(0,1,0) => wa=(0,0,1). (p0, q0, q1, p1) faces +X.
            mb_push(&m, p0, na0, (float)j / ring, va, mat, 0);
            mb_push(&m, q0, nb0, (float)j / ring, vb, mat, 0);
            mb_push(&m, q1, nb1, (float)(j + 1) / ring, vb, mat, 0);
            mb_push(&m, p0, na0, (float)j / ring, va, mat, 0);
            mb_push(&m, q1, nb1, (float)(j + 1) / ring, vb, mat, 0);
            mb_push(&m, p1, na1, (float)(j + 1) / ring, va, mat, 0);
        }
    }
    // Two-segment taut pale bowstring meeting at the exact nocking point (v.v = 0, 0.5, 1).
    V3 nock = v3(0.0f, 0.032f, pts[0].z);
    mb_tube_seg(&m, pts[0], nock, 0.0022f, 0.0022f, 6, 12u, 0.0f, 0.5f);
    mb_tube_seg(&m, nock, pts[nseg], 0.0022f, 0.0022f, 6, 12u, 0.5f, 1.0f);

    // Arrow in arrow-local space (nock at origin, shaft along -Z); viewmodel_vs anchors
    // the nock directly on the string midpoint and aims it cleanly across the riser rest.
    float z_tip = -0.56f;
    mb_tube_seg(&m, v3(0.0f, 0.0f, 0.0f), v3(0.0f, 0.0f, z_tip), 0.0044f, 0.0042f, 7, 13u, 0.0f, 1.0f);
    mb_tube_seg(&m, v3(0.0f, 0.0f, z_tip), v3(0.0f, 0.0f, z_tip - 0.058f), 0.010f, 0.0f, 6, 15u, 0.0f, 1.0f);
    for (int k = 0; k < 3; k++) {
        float ang = (float)k * (BOW_TAU / 3.0f) + 0.4f;
        V3 dir = v3(cosf(ang), sinf(ang), 0.0f);
        V3 v0 = v3(0.0f, 0.0f, -0.012f);
        V3 v1 = v3(0.0f, 0.0f, -0.112f);
        V3 v2 = v3_add(v3(0.0f, 0.0f, -0.088f), v3_mul(dir, 0.017f));
        V3 v3p = v3_add(v3(0.0f, 0.0f, -0.022f), v3_mul(dir, 0.019f));
        mb_quad_flat(&m, v0, v1, v2, v3p, 14u, 0.0f);
    }
    return m;
}

// ---- Input View (FPS mouse-lock + WASD/Arrows/Shift/Space/1-4/-/=/H/0/M/V/Scroll/Esc/Q/F/R) ----

@interface BowView : NSView {
    id<MTLDevice> _device;
    float _dx, _dy, _scrollDy;
    uint32_t _held, _edges;
    BOOL _cursorLocked, _ctrlDown, _cDown;
    NSTrackingArea *_tracking;
}
- (instancetype)initWithFrame:(NSRect)frame device:(id<MTLDevice>)device;
- (void)setCursorLocked:(BOOL)locked;
- (void)fillInput:(BowInput *)in width:(uint32_t)w height:(uint32_t)h dt:(float)dt;
@end

@implementation BowView
- (instancetype)initWithFrame:(NSRect)frame device:(id<MTLDevice>)device {
    if ((self = [super initWithFrame:frame])) { _device = device; self.wantsLayer = YES; }
    return self;
}
- (CALayer *)makeBackingLayer {
    CAMetalLayer *l = [CAMetalLayer layer];
    l.device = _device;
    l.pixelFormat = MTLPixelFormatBGRA8Unorm_sRGB;
    l.opaque = YES;
    l.framebufferOnly = YES;
    l.maximumDrawableCount = 3;
    l.displaySyncEnabled = YES;
    l.presentsWithTransaction = NO;
    l.allowsNextDrawableTimeout = YES;
    return l;
}
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)isOpaque { return YES; }
- (void)setCursorLocked:(BOOL)locked {
    if (_cursorLocked == locked) return;
    _cursorLocked = locked;
    if (locked) {
        CGAssociateMouseAndMouseCursorPosition(false);
        [NSCursor hide];
        _dx = 0.0f; _dy = 0.0f;
    } else {
        if (_held & BTN_DRAW) { _edges |= BTN_CANCEL; _held &= ~BTN_DRAW; }
        CGAssociateMouseAndMouseCursorPosition(true);
        [NSCursor unhide];
    }
}
- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (_tracking) [self removeTrackingArea:_tracking];
    NSTrackingAreaOptions o = NSTrackingMouseMoved | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect;
    _tracking = [[NSTrackingArea alloc] initWithRect:NSZeroRect options:o owner:self userInfo:nil];
    [self addTrackingArea:_tracking];
}
- (void)accumMouse:(NSEvent *)e {
    if (!_cursorLocked) return;
    _dx += (float)e.deltaX;
    _dy += (float)e.deltaY;
}
- (void)mouseMoved:(NSEvent *)e { [self accumMouse:e]; }
- (void)mouseDragged:(NSEvent *)e { [self accumMouse:e]; }
- (void)rightMouseDragged:(NSEvent *)e { [self accumMouse:e]; }
- (void)mouseDown:(NSEvent *)e {
    (void)e;
    if (!_cursorLocked) { [self setCursorLocked:YES]; return; }
    _held |= BTN_DRAW;
}
- (void)mouseUp:(NSEvent *)e { (void)e; _held &= ~BTN_DRAW; }
- (void)rightMouseDown:(NSEvent *)e { (void)e; if (_cursorLocked) _edges |= BTN_CANCEL; }
- (void)scrollWheel:(NSEvent *)e {
    float dy = (float)e.scrollingDeltaY;
    if (e.hasPreciseScrollingDeltas) dy *= 0.1f;
    _scrollDy += dy;
}
- (void)syncFlyDown {
    if (_ctrlDown || _cDown) _held |= BTN_FLY_DOWN;
    else _held &= ~BTN_FLY_DOWN;
}
- (void)flagsChanged:(NSEvent *)e {
    if (e.modifierFlags & NSEventModifierFlagShift) _held |= BTN_SPRINT;
    else _held &= ~BTN_SPRINT;
    _ctrlDown = (e.modifierFlags & NSEventModifierFlagControl) != 0;
    [self syncFlyDown];
}
- (void)setKey:(NSEvent *)e down:(BOOL)down {
    uint32_t bit = 0u;
    unsigned short kc = e.keyCode;
    if (kc == 126) bit = BTN_FWD;
    else if (kc == 125) bit = BTN_BACK;
    else if (kc == 123) bit = BTN_LEFT;
    else if (kc == 124) bit = BTN_RIGHT;
    else if (kc == 49) bit = BTN_JUMP;
    else {
        NSString *s = e.charactersIgnoringModifiers.lowercaseString;
        if ([s isEqualToString:@"w"]) bit = BTN_FWD;
        else if ([s isEqualToString:@"s"]) bit = BTN_BACK;
        else if ([s isEqualToString:@"a"]) bit = BTN_LEFT;
        else if ([s isEqualToString:@"d"]) bit = BTN_RIGHT;
        else if ([s isEqualToString:@"e"]) bit = BTN_FLY_UP;
        else if ([s isEqualToString:@"c"]) { _cDown = down; [self syncFlyDown]; }
        else if (down && !e.isARepeat) {
            if ([s isEqualToString:@"r"]) _edges |= BTN_RESET;
            else if ([s isEqualToString:@"q"]) _edges |= BTN_QUIT;
            else if ([s isEqualToString:@"f"]) [self.window toggleFullScreen:nil];
            else if ([s isEqualToString:@"1"]) _edges |= BTN_ARROW1;
            else if ([s isEqualToString:@"2"]) _edges |= BTN_ARROW2;
            else if ([s isEqualToString:@"3"]) _edges |= BTN_ARROW3;
            else if ([s isEqualToString:@"4"]) _edges |= BTN_ARROW4;
            else if ([s isEqualToString:@"-"] || [s isEqualToString:@"_"]) _edges |= BTN_HORDE_DOWN;
            else if ([s isEqualToString:@"="] || [s isEqualToString:@"+"]) _edges |= BTN_HORDE_UP;
            else if ([s isEqualToString:@"h"]) _edges |= BTN_HORDE_CYCLE;
            else if ([s isEqualToString:@"0"]) _edges |= BTN_HORDE_CLEAR;
            else if ([s isEqualToString:@"m"]) _edges |= BTN_MAGNET;
            else if ([s isEqualToString:@"v"]) _edges |= BTN_VFX_TOGGLE;
            else if ([s isEqualToString:@"g"]) _edges |= BTN_GOD_MODE;
        }
    }
    if (down && !e.isARepeat && kc == 53) {
        if (_cursorLocked) [self setCursorLocked:NO];
        else _edges |= BTN_QUIT;
        return;
    }
    if (bit) {
        if (down) _held |= bit;
        else _held &= ~bit;
    }
}
- (void)keyDown:(NSEvent *)e { [self setKey:e down:YES]; }
- (void)keyUp:(NSEvent *)e { [self setKey:e down:NO]; }
- (void)clearHeld { _held = 0u; _ctrlDown = NO; _cDown = NO; _dx = 0.0f; _dy = 0.0f; _scrollDy = 0.0f; }
- (void)fillInput:(BowInput *)in width:(uint32_t)w height:(uint32_t)h dt:(float)dt {
    in->dt_raw = dt;
    in->look_dx = _dx;
    in->look_dy = _dy;
    in->reserved0 = _scrollDy;
    in->buttons = _held | _edges;
    in->width = w;
    in->height = h;
    in->reserved1 = 0u;
    _dx = 0.0f; _dy = 0.0f; _scrollDy = 0.0f; _edges = 0u;
}
@end

// ---- Host Runner ----

@interface BowRunner : NSObject <NSWindowDelegate> {
    BowConfig _cfg;
    NSString *_shotPath, *_shaderHint, *_benchHordeCsv, *_creaturesPath;
    id<MTLDevice> _dev;
    id<MTLCommandQueue> _queue;
    id<MTLLibrary> _lib, _vfxLib, _hordeLib;
    dispatch_semaphore_t _sem;
    id<MTLFence> _fHorde, _fPre, _fScene, _fLod4, _fVfx;

    id<MTLRenderPipelineState> _pTerrShadow, _pPropShadow, _pPlatShadow, _pArrowShadow;
    id<MTLRenderPipelineState> _pSky, _pTerrain, _pProp, _pPlat, _pArrow, _pGrass, _pWater, _pPollen, _pTrail, _pBurst, _pVm;
    id<MTLRenderPipelineState> _pBloomDown, _pBloomUp, _pComp;
    id<MTLDepthStencilState> _dsWrite, _dsSky, _dsReadOnly, _dsNone;
    id<MTLSamplerState> _sampLinear, _sampShadow;

    id<MTLBuffer> _frameRing, _arrowRing, _burstRing;
    id<MTLBuffer> _dummyZeroBuf, _dummyClusterBuf;
    id<MTLTexture> _dummyAoTex, _dummyRippleTex, _dummyDistortTex, _dummyDepthTex;

    id<MTLBuffer> _arrowVB;
    uint32_t _arrowVertCount, _slotArrowCount[3];
    BowBurst _bursts[BOW_MAX_BURSTS];
    uint32_t _burstHead, _burstSeq;
    id<MTLBuffer> _terrVB, _terrIB;
    uint32_t _terrIdxCount;
    id<MTLBuffer> _propVB[PROP_KIND_COUNT], _propInst[PROP_KIND_COUNT];
    uint32_t _propVertCount[PROP_KIND_COUNT], _propInstCount[PROP_KIND_COUNT];
    uint32_t _totalProps;
    BowPlatform _plats[BOW_MAX_PLATFORMS];
    uint32_t _platCount;
    PlatformMeshBank _platMesh;
    id<MTLBuffer> _grassBuf;
    uint32_t _grassCount;
    id<MTLBuffer> _waterVB, _waterIB;
    uint32_t _waterIdxCount;
    id<MTLBuffer> _vmVB;
    uint32_t _vmVertCount;

    id<MTLTexture> _shadowTex, _msaaColor, _msaaDepth, _hdrTex, _depthTex, _bloom[3], _offTex;
    uint32_t _drawW, _drawH, _renderW, _renderH, _frameIdx, _screenHz;

    uint64_t _world;
    VfxSystem *_vfx;
    HordeSystem *_horde;
    int8_t *_flowBuf;

    BowStats _lastStats;
    VfxStats _lastVfxStats;
    float _vfxBudgetQ, _hordeLodBias;
    _Atomic float _atomicGpuMs;
    _Atomic uint32_t _atomicGpuSeq;
    uint32_t _seenGpuSeq;

    BOOL _slotSubmitted[3];
    uint32_t _lastDoneSlot;
    BOOL _hasPrevCam, _forceVfxReset, _forceHordeClear;
    float _prevInvViewProj[16], _prevYaw, _prevPitch;

    VfxFrameGpu _slotVfxFrame[3];
    HordeFrameGpu _slotHordeFrame[3];
    BOOL _slotVfxOn[3], _slotHordeOn[3], _slotHordeRunSim[3];
    BowV3ShadeParams _slotShade[3];
    id<MTLTexture> _slotBloomTex[3], _slotDistortTex[3];

    BOOL _headless, _quit, _didInitialLock, _didShutdown;

    NSWindow *_window;
    BowView *_view;
    CAMetalLayer *_layer;
    id _link;
    NSTimer *_timer;
    double _lastTarget, _lastTitleTime, _fpsAccum;
    uint32_t _fpsFrames;
    float _fps;
}
- (instancetype)initWithConfig:(const BowConfig *)cfg;
- (BOOL)setup;
- (int32_t)runHeadless;
- (int32_t)runWindowed;
@end

@implementation BowRunner

- (instancetype)initWithConfig:(const BowConfig *)cfg {
    if ((self = [super init])) {
        _cfg = *cfg;
        _drawW = cfg->width ? cfg->width : 1280u;
        _drawH = cfg->height ? cfg->height : 720u;
        _renderW = _drawW;
        _renderH = _drawH;
        if (cfg->shot_path && cfg->shot_path[0]) _shotPath = [NSString stringWithUTF8String:cfg->shot_path];
        if (cfg->shader_path && cfg->shader_path[0]) _shaderHint = [NSString stringWithUTF8String:cfg->shader_path];
        if (cfg->bench_horde_csv && cfg->bench_horde_csv[0]) _benchHordeCsv = [NSString stringWithUTF8String:cfg->bench_horde_csv];
        if (cfg->creatures_path && cfg->creatures_path[0]) _creaturesPath = [NSString stringWithUTF8String:cfg->creatures_path];
        _headless = (cfg->headless || cfg->bench || cfg->demo_orrery || cfg->demo_blast || _benchHordeCsv != nil) ? YES : NO;
        _vfxBudgetQ = 1.0f;
        _hordeLodBias = 1.0f;
        _lastDoneSlot = UINT32_MAX;
        atomic_init(&_atomicGpuMs, 0.0f);
        atomic_init(&_atomicGpuSeq, 0u);
        _sem = dispatch_semaphore_create(3);
    }
    return self;
}

- (void)computeRenderSizeForDrawW:(uint32_t)dw h:(uint32_t)dh outW:(uint32_t *)ow outH:(uint32_t *)oh {
    dw = MAX(dw, 1u);
    dh = MAX(dh, 1u);
    if (_headless || _cfg.native_res != 0u || (dw <= BOW_CAP_W && dh <= BOW_CAP_H)) {
        *ow = dw;
        *oh = dh;
        return;
    }
    double sx = (double)BOW_CAP_W / (double)dw;
    double sy = (double)BOW_CAP_H / (double)dh;
    double s = sx < sy ? sx : sy;
    *ow = MAX(1u, (uint32_t)llround((double)dw * s));
    *oh = MAX(1u, (uint32_t)llround((double)dh * s));
}

- (id<MTLLibrary>)loadMetallibNamed:(NSString *)name {
    NSError *err = nil;
    NSMutableArray<NSString *> *cands = [NSMutableArray array];
    NSString *exeDir = [[NSProcessInfo processInfo].arguments.firstObject stringByDeletingLastPathComponent];
    if (exeDir.length) [cands addObject:[exeDir stringByAppendingPathComponent:name]];
    [cands addObject:[@"build" stringByAppendingPathComponent:name]];
    [cands addObject:name];
    for (NSString *p in cands) {
        if ([[NSFileManager defaultManager] fileExistsAtPath:p]) {
            id<MTLLibrary> lib = [_dev newLibraryWithURL:[NSURL fileURLWithPath:p] error:&err];
            if (lib) return lib;
            fprintf(stderr, "bow: failed loading %s: %s\n", p.UTF8String, err.localizedDescription.UTF8String);
        }
    }
    fprintf(stderr, "bow: metallib not found: %s\n", name.UTF8String);
    return nil;
}

- (BOOL)loadLibrary {
    NSError *err = nil;
    NSMutableArray<NSString *> *cands = [NSMutableArray array];
    if (_shaderHint) [cands addObject:_shaderHint];
    NSString *exeDir = [[NSProcessInfo processInfo].arguments.firstObject stringByDeletingLastPathComponent];
    if (exeDir.length) [cands addObject:[exeDir stringByAppendingPathComponent:@"bow.metallib"]];
    [cands addObject:@"build/bow.metallib"];
    [cands addObject:@"bow.metallib"];
    for (NSString *p in cands) {
        if ([[NSFileManager defaultManager] fileExistsAtPath:p]) {
            if ([p hasSuffix:@".metallib"]) {
                _lib = [_dev newLibraryWithURL:[NSURL fileURLWithPath:p] error:&err];
            } else {
                NSString *src = [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:&err];
                if (src) {
                    MTLCompileOptions *opt = [MTLCompileOptions new];
                    opt.mathMode = MTLMathModeFast;
                    _lib = [_dev newLibraryWithSource:src options:opt error:&err];
                }
            }
            if (_lib) return YES;
            fprintf(stderr, "bow: failed loading %s: %s\n", p.UTF8String, err.localizedDescription.UTF8String);
        }
    }
    NSString *src = [NSString stringWithContentsOfFile:@"shaders/bow.metal" encoding:NSUTF8StringEncoding error:&err];
    if (src) {
        MTLCompileOptions *opt = [MTLCompileOptions new];
        opt.mathMode = MTLMathModeFast;
        _lib = [_dev newLibraryWithSource:src options:opt error:&err];
    }
    if (!_lib) fprintf(stderr, "bow: no shader library found (%s)\n", err.localizedDescription.UTF8String);
    return _lib != nil;
}

- (id<MTLRenderPipelineState>)makePSO:(NSString *)vs fs:(NSString *)fs
                                color:(MTLPixelFormat)cfmt depth:(MTLPixelFormat)dfmt
                              samples:(NSUInteger)samples blend:(int)blend rgbOnly:(BOOL)rgbOnly {
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [_lib newFunctionWithName:vs];
    if (fs) d.fragmentFunction = [_lib newFunctionWithName:fs];
    if (!d.vertexFunction || (fs && !d.fragmentFunction)) {
        fprintf(stderr, "bow: missing shader fn %s / %s\n", vs.UTF8String, fs ? fs.UTF8String : "(none)");
        return nil;
    }
    d.rasterSampleCount = samples;
    d.depthAttachmentPixelFormat = dfmt;
    if (cfmt != MTLPixelFormatInvalid) {
        MTLRenderPipelineColorAttachmentDescriptor *ca = d.colorAttachments[0];
        ca.pixelFormat = cfmt;
        if (rgbOnly) {
            ca.writeMask = MTLColorWriteMaskRed | MTLColorWriteMaskGreen | MTLColorWriteMaskBlue;
        }
        if (blend == 1) { // alpha
            ca.blendingEnabled = YES;
            ca.sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
            ca.destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
            ca.sourceAlphaBlendFactor = MTLBlendFactorOne;
            ca.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        } else if (blend == 2) { // additive
            ca.blendingEnabled = YES;
            ca.sourceRGBBlendFactor = MTLBlendFactorOne;
            ca.destinationRGBBlendFactor = MTLBlendFactorOne;
            ca.sourceAlphaBlendFactor = MTLBlendFactorOne;
            ca.destinationAlphaBlendFactor = MTLBlendFactorOne;
        }
    }
    NSError *err = nil;
    id<MTLRenderPipelineState> pso = [_dev newRenderPipelineStateWithDescriptor:d error:&err];
    if (!pso) fprintf(stderr, "bow: PSO %s/%s failed: %s\n", vs.UTF8String, fs ? fs.UTF8String : "-", err.localizedDescription.UTF8String);
    return pso;
}

- (BOOL)makeDummies {
    _dummyZeroBuf = [_dev newBufferWithLength:64u options:MTLResourceStorageModeShared];
    _dummyClusterBuf = [_dev newBufferWithLength:BOW_CLUSTER_BYTES options:MTLResourceStorageModeShared];
    if (!_dummyZeroBuf || !_dummyClusterBuf) return NO;
    memset(_dummyZeroBuf.contents, 0, 64u);
    memset(_dummyClusterBuf.contents, 0, BOW_CLUSTER_BYTES);

    // contactAoTex: 1x1 R8Unorm, neutral = 1.0 (lit; 0 = occluded per horde_host.h).
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:1 height:1 mipmapped:NO];
    td.storageMode = MTLStorageModeShared;
    td.usage = MTLTextureUsageShaderRead;
    _dummyAoTex = [_dev newTextureWithDescriptor:td];
    if (!_dummyAoTex) return NO;
    const uint8_t aoLit = 255u;
    [_dummyAoTex replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:&aoLit bytesPerRow:1];

    // rippleTex: 1x1 RG16Float, zeroed.
    td.pixelFormat = MTLPixelFormatRG16Float;
    _dummyRippleTex = [_dev newTextureWithDescriptor:td];
    if (!_dummyRippleTex) return NO;
    const uint8_t zero8[8] = {0};
    [_dummyRippleTex replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:zero8 bytesPerRow:4];

    // distortTex: 1x1 RGBA16Float, zeroed.
    td.pixelFormat = MTLPixelFormatRGBA16Float;
    _dummyDistortTex = [_dev newTextureWithDescriptor:td];
    if (!_dummyDistortTex) return NO;
    [_dummyDistortTex replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:zero8 bytesPerRow:8];

    // depthTex fallback: 1x1 Depth32Float, cleared to 1.0.
    MTLTextureDescriptor *dd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float width:1 height:1 mipmapped:NO];
    dd.storageMode = MTLStorageModePrivate;
    dd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    _dummyDepthTex = [_dev newTextureWithDescriptor:dd];
    if (!_dummyDepthTex) return NO;
    id<MTLCommandBuffer> cb = [_queue commandBuffer];
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.depthAttachment.texture = _dummyDepthTex;
    rp.depthAttachment.loadAction = MTLLoadActionClear;
    rp.depthAttachment.clearDepth = 1.0;
    rp.depthAttachment.storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
    [enc endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    return YES;
}

- (BOOL)buildGeometry {
    // 1. Terrain 220x220 cells over [-220, 220] m (single source of truth via bow_terrain_height).
    const uint32_t N = 220u, V = N + 1u;
    const float half = 220.0f, step = (half * 2.0f) / (float)N;
    TerrainVert *tv = malloc(sizeof(TerrainVert) * (size_t)V * V);
    uint32_t *ti = malloc(sizeof(uint32_t) * (size_t)N * N * 6u);
    if (!tv || !ti) { free(tv); free(ti); return NO; }
    for (uint32_t iz = 0; iz < V; iz++) {
        float z = -half + (float)iz * step;
        for (uint32_t ix = 0; ix < V; ix++) {
            float x = -half + (float)ix * step;
            float y = bow_terrain_height(x, z);
            float pf = bow_path_factor(x, z);
            tv[iz * V + ix] = (TerrainVert){ x, y, z, 0, 1, 0, pf, 0 };
        }
    }
    for (uint32_t iz = 0; iz < V; iz++) {
        uint32_t zm = iz > 0 ? iz - 1 : 0, zp = iz + 1 < V ? iz + 1 : V - 1;
        for (uint32_t ix = 0; ix < V; ix++) {
            uint32_t xm = ix > 0 ? ix - 1 : 0, xp = ix + 1 < V ? ix + 1 : V - 1;
            float hx = (tv[iz * V + xp].py - tv[iz * V + xm].py) / ((float)(xp - xm) * step);
            float hz = (tv[zp * V + ix].py - tv[zm * V + ix].py) / ((float)(zp - zm) * step);
            V3 n = v3_norm(v3(-hx, 1.0f, -hz));
            tv[iz * V + ix].nx = n.x; tv[iz * V + ix].ny = n.y; tv[iz * V + ix].nz = n.z;
        }
    }
    uint32_t k = 0;
    for (uint32_t iz = 0; iz < N; iz++) {
        for (uint32_t ix = 0; ix < N; ix++) {
            uint32_t i00 = iz * V + ix, i10 = i00 + 1u, i01 = i00 + V, i11 = i01 + 1u;
            ti[k++] = i00; ti[k++] = i01; ti[k++] = i10;
            ti[k++] = i10; ti[k++] = i01; ti[k++] = i11;
        }
    }
    _terrVB = [_dev newBufferWithBytes:tv length:sizeof(TerrainVert) * (size_t)V * V options:MTLResourceStorageModeShared];
    _terrIB = [_dev newBufferWithBytes:ti length:sizeof(uint32_t) * (size_t)k options:MTLResourceStorageModeShared];
    _terrIdxCount = k;
    free(tv); free(ti);

    // 2. Deterministic props from bow_core, bucketed by kind.
    BowProp all[BOW_MAX_PROPS];
    _totalProps = bow_v3_fill_props(_world, all, BOW_MAX_PROPS);
    BowProp buckets[PROP_KIND_COUNT][BOW_MAX_PROPS];
    uint32_t bcnt[PROP_KIND_COUNT] = {0};
    for (uint32_t i = 0; i < _totalProps; i++) {
        uint32_t kd = all[i].kind;
        if (kd < PROP_KIND_COUNT) buckets[kd][bcnt[kd]++] = all[i];
    }
    for (uint32_t kd = 0; kd < PROP_KIND_COUNT; kd++) {
        MeshBuf mb = build_prop_mesh(kd);
        _propVertCount[kd] = mb.len;
        if (mb.len) _propVB[kd] = [_dev newBufferWithBytes:mb.v length:sizeof(MeshVert) * mb.len options:MTLResourceStorageModeShared];
        free(mb.v);
        _propInstCount[kd] = bcnt[kd];
        if (bcnt[kd]) _propInst[kd] = [_dev newBufferWithBytes:buckets[kd] length:sizeof(BowProp) * bcnt[kd] options:MTLResourceStorageModeShared];
    }

    // 2b. Elevated ancient limestone & timber archer platforms from bow_core (v4).
    _platCount = bow_v3_fill_platforms(_world, _plats, BOW_MAX_PLATFORMS);
    if (_platCount > BOW_MAX_PLATFORMS) _platCount = BOW_MAX_PLATFORMS;
    if (!platform_mesh_build(_dev, _plats, _platCount, &_platMesh)) {
        fprintf(stderr, "bow: platform_mesh_build failed\n");
        return NO;
    }

    // 3. ~45,000 wind-swaying grass blades scattered on meadow terrain within r < 68 m.
    GrassInst *gi = malloc(sizeof(GrassInst) * BOW_GRASS_TARGET);
    if (!gi) return NO;
    uint32_t rng = _cfg.seed ^ 0x67A55EEDu;
    uint32_t gc = 0, tries = 0;
    while (gc < BOW_GRASS_TARGET && tries < BOW_GRASS_TARGET * 6u) {
        tries++;
        float u = rng_f32(&rng);
        float r = (gc < 16000u) ? (sqrtf(u) * 44.0f) : (sqrtf(u) * 68.0f);
        float a = rng_f32(&rng) * BOW_TAU;
        float x = cosf(a) * r, z = sinf(a) * r;
        float y = bow_terrain_height(x, z);
        if (y < 0.55f || y > 16.0f) continue;
        if (bow_path_factor(x, z) > 0.16f) continue;
        BOOL inPlat = NO;
        for (uint32_t pi = 0u; pi < _platCount; pi++) {
            const BowPlatform *pl = &_plats[pi];
            if (pl->kind == PLAT_TOWER || pl->kind == PLAT_STEP) {
                if (fabsf(x - pl->cx) <= pl->hx + 0.40f && fabsf(z - pl->cz) <= pl->hz + 0.40f) {
                    inPlat = YES;
                    break;
                }
            } else if (pl->kind == PLAT_JUMPPAD) {
                float pr = fmaxf(pl->hx, pl->hz) * 1.12f + 0.25f;
                float dx = x - pl->cx, dz = z - pl->cz;
                if (dx * dx + dz * dz <= pr * pr) {
                    inPlat = YES;
                    break;
                }
            }
        }
        if (inPlat) continue;
        float hx = (bow_terrain_height(x + 0.6f, z) - bow_terrain_height(x - 0.6f, z)) / 1.2f;
        float hz = (bow_terrain_height(x, z + 0.6f) - bow_terrain_height(x, z - 0.6f)) / 1.2f;
        if (hx * hx + hz * hz > 0.18f) continue;
        float h = 0.30f + rng_f32(&rng) * 0.36f;
        float w = 0.080f + rng_f32(&rng) * 0.050f;
        gi[gc++] = (GrassInst){
            x, y - 0.03f, z,
            rng_f32(&rng) * BOW_TAU,
            h, w,
            0.08f + rng_f32(&rng) * 0.22f,
            rng_f32(&rng)
        };
    }
    _grassCount = gc;
    _grassBuf = [_dev newBufferWithBytes:gi length:sizeof(GrassInst) * (size_t)gc options:MTLResourceStorageModeShared];
    free(gi);

    // 4. Subdivided reflective pond water quad covering (-11, -6) basin.
    const uint32_t WN = 64u, WV = WN + 1u;
    const float wx0 = -32.0f, wz0 = -28.0f, ws = 42.0f / (float)WN;
    WaterVert *wv = malloc(sizeof(WaterVert) * (size_t)WV * WV);
    uint32_t *wi = malloc(sizeof(uint32_t) * (size_t)WN * WN * 6u);
    if (!wv || !wi) { free(wv); free(wi); return NO; }
    for (uint32_t iz = 0; iz < WV; iz++) {
        float z = wz0 + (float)iz * ws;
        for (uint32_t ix = 0; ix < WV; ix++) {
            float x = wx0 + (float)ix * ws;
            wv[iz * WV + ix] = (WaterVert){ x, z, bow_terrain_height(x, z), 0.0f };
        }
    }
    uint32_t wk = 0;
    for (uint32_t iz = 0; iz < WN; iz++) {
        for (uint32_t ix = 0; ix < WN; ix++) {
            uint32_t i00 = iz * WV + ix, i10 = i00 + 1u, i01 = i00 + WV, i11 = i01 + 1u;
            wi[wk++] = i00; wi[wk++] = i01; wi[wk++] = i10;
            wi[wk++] = i10; wi[wk++] = i01; wi[wk++] = i11;
        }
    }
    _waterVB = [_dev newBufferWithBytes:wv length:sizeof(WaterVert) * (size_t)WV * WV options:MTLResourceStorageModeShared];
    _waterIB = [_dev newBufferWithBytes:wi length:sizeof(uint32_t) * (size_t)wk options:MTLResourceStorageModeShared];
    _waterIdxCount = wk;
    free(wv); free(wi);

    // 5. Dynamic bow & arrow viewmodel + instanced 3D world arrow mesh.
    MeshBuf vm = build_viewmodel_mesh();
    _vmVertCount = vm.len;
    _vmVB = [_dev newBufferWithBytes:vm.v length:sizeof(MeshVert) * vm.len options:MTLResourceStorageModeShared];
    free(vm.v);

    MeshBuf am = build_arrow_mesh();
    _arrowVertCount = am.len;
    _arrowVB = [_dev newBufferWithBytes:am.v length:sizeof(MeshVert) * am.len options:MTLResourceStorageModeShared];
    free(am.v);

    return _terrVB && _terrIB && _grassBuf && _waterVB && _waterIB && _vmVB && _arrowVB;
}

- (BOOL)makeTargetsForDrawW:(uint32_t)dw height:(uint32_t)dh {
    dw = MAX(dw, 1u); dh = MAX(dh, 1u);
    uint32_t rw = dw, rh = dh;
    [self computeRenderSizeForDrawW:dw h:dh outW:&rw outH:&rh];
    _drawW = dw; _drawH = dh;

    if (_hdrTex && _depthTex && rw == _renderW && rh == _renderH && (!_headless || _offTex)) {
        return YES;
    }
    _renderW = rw; _renderH = rh;

    MTLTextureDescriptor *mc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:rw height:rh mipmapped:NO];
    mc.textureType = MTLTextureType2DMultisample;
    mc.sampleCount = 4;
    mc.storageMode = MTLStorageModeMemoryless;
    mc.usage = MTLTextureUsageRenderTarget;
    _msaaColor = [_dev newTextureWithDescriptor:mc];

    MTLTextureDescriptor *md = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float width:rw height:rh mipmapped:NO];
    md.textureType = MTLTextureType2DMultisample;
    md.sampleCount = 4;
    md.storageMode = MTLStorageModeMemoryless;
    md.usage = MTLTextureUsageRenderTarget;
    _msaaDepth = [_dev newTextureWithDescriptor:md];

    // 1x HDR color resolve target (NO ShaderWrite).
    MTLTextureDescriptor *hd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:rw height:rh mipmapped:NO];
    hd.storageMode = MTLStorageModePrivate;
    hd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    _hdrTex = [_dev newTextureWithDescriptor:hd];

    // 1x Min-resolved depth target (NO ShaderWrite).
    MTLTextureDescriptor *dd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float width:rw height:rh mipmapped:NO];
    dd.storageMode = MTLStorageModePrivate;
    dd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    _depthTex = [_dev newTextureWithDescriptor:dd];

    uint32_t bw = rw, bh = rh;
    for (int i = 0; i < 3; i++) {
        bw = MAX(bw / 2u, 1u); bh = MAX(bh / 2u, 1u);
        MTLTextureDescriptor *bd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:bw height:bh mipmapped:NO];
        bd.storageMode = MTLStorageModePrivate;
        bd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        _bloom[i] = [_dev newTextureWithDescriptor:bd];
        if (!_bloom[i]) return NO;
    }

    if (_headless) {
        MTLTextureDescriptor *od = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm_sRGB width:dw height:dh mipmapped:NO];
        od.storageMode = MTLStorageModeShared;
        od.usage = MTLTextureUsageRenderTarget;
        _offTex = [_dev newTextureWithDescriptor:od];
        if (!_offTex) return NO;
    }

    if (_vfx && !vfx_resize(_vfx, rw, rh)) {
        fprintf(stderr, "bow: vfx_resize(%u, %u) failed\n", rw, rh);
        return NO;
    }
    if (_horde) {
        horde_resize(_horde, rw, rh);
    }
    for (int i = 0; i < 3; i++) {
        _slotBloomTex[i] = nil;
        _slotDistortTex[i] = nil;
    }
    return _msaaColor && _msaaDepth && _hdrTex && _depthTex;
}

- (void)applyInitialWorldConfig {
    const float yawRad = _cfg.cam_yaw_deg * (BOW_PI / 180.0f);
    const float pitchRad = _cfg.cam_pitch_deg * (BOW_PI / 180.0f);
    if (_cfg.has_cam3) {
        float th = bow_terrain_height(_cfg.cam_x, _cfg.cam_z);
        uint32_t gm = (_cfg.god_mode != 0u || _cfg.cam_y > th + 3.0f) ? 1u : 0u;
        (void)bow_v3_set_pose3(_world, _cfg.cam_x, _cfg.cam_y, _cfg.cam_z, yawRad, pitchRad, gm);
    } else if (_cfg.has_cam) {
        if (_cfg.god_mode != 0u) {
            float th = bow_terrain_height(_cfg.cam_x, _cfg.cam_z);
            (void)bow_v3_set_pose3(_world, _cfg.cam_x, th, _cfg.cam_z, yawRad, pitchRad, 1u);
        } else {
            (void)bow_v3_set_pose(_world, _cfg.cam_x, _cfg.cam_z, yawRad, pitchRad);
        }
    } else if (_cfg.god_mode != 0u) {
        float th = bow_terrain_height(_cfg.cam_x, _cfg.cam_z);
        (void)bow_v3_set_pose3(_world, _cfg.cam_x, th, _cfg.cam_z, yawRad, pitchRad, 1u);
    }
    if (_cfg.arrow_kind > 0u && _cfg.arrow_kind < 4u) {
        (void)bow_v3_set_arrow_kind(_world, _cfg.arrow_kind);
    }
}

- (BOOL)setup {
    if (bow_abi_version() != 3u) {
        fprintf(stderr, "bow: ABI version mismatch (got %u, expected 3)\n", bow_abi_version());
        return NO;
    }
    uint32_t initHorde = _cfg.no_horde ? 0u : MIN(_cfg.horde_count, HORDE_MAX_CAP);
    uint32_t initVfx = _cfg.no_vfx ? 0u : 1u;
    _world = bow_v3_create(_cfg.seed, initHorde, initVfx);
    if (_world == 0u) { fprintf(stderr, "bow: bow_v3_create failed\n"); return NO; }
    [self applyInitialWorldConfig];

    _dev = MTLCreateSystemDefaultDevice();
    if (!_dev) return NO;
    _queue = [_dev newCommandQueue];
    if (!_queue || ![self loadLibrary]) return NO;

    MTLPixelFormat hdr = MTLPixelFormatRGBA16Float;
    MTLPixelFormat dep = MTLPixelFormatDepth32Float;
    MTLPixelFormat shFmt = MTLPixelFormatDepth16Unorm;
    _pTerrShadow  = [self makePSO:@"terrain_shadow_vs" fs:nil color:MTLPixelFormatInvalid depth:shFmt samples:1 blend:0 rgbOnly:NO];
    _pPropShadow  = [self makePSO:@"prop_shadow_vs"     fs:nil color:MTLPixelFormatInvalid depth:shFmt samples:1 blend:0 rgbOnly:NO];
    _pPlatShadow  = [self makePSO:@"platform_shadow_vs" fs:nil color:MTLPixelFormatInvalid depth:shFmt samples:1 blend:0 rgbOnly:NO];
    _pArrowShadow = [self makePSO:@"arrow_shadow_vs"    fs:nil color:MTLPixelFormatInvalid depth:shFmt samples:1 blend:0 rgbOnly:NO];
    _pSky         = [self makePSO:@"sky_vs"      fs:@"sky_fs"      color:hdr depth:dep samples:4 blend:0 rgbOnly:NO];
    _pTerrain     = [self makePSO:@"terrain_vs"  fs:@"terrain_fs"  color:hdr depth:dep samples:4 blend:0 rgbOnly:NO];
    _pProp        = [self makePSO:@"prop_vs"     fs:@"prop_fs"     color:hdr depth:dep samples:4 blend:0 rgbOnly:NO];
    _pPlat        = [self makePSO:@"platform_vs" fs:@"platform_fs" color:hdr depth:dep samples:4 blend:0 rgbOnly:NO];
    _pArrow       = [self makePSO:@"arrow_vs"   fs:@"arrow_fs"   color:hdr depth:dep samples:4 blend:0 rgbOnly:NO];
    _pGrass       = [self makePSO:@"grass_vs"   fs:@"grass_fs"   color:hdr depth:dep samples:4 blend:0 rgbOnly:NO];
    // In-pass transparents write RGB only so _hdrTex.a (+1 viewmodel, -0.7/-1.0 enemy) stays intact.
    _pWater       = [self makePSO:@"water_vs"   fs:@"water_fs"   color:hdr depth:dep samples:4 blend:1 rgbOnly:YES];
    _pPollen      = [self makePSO:@"pollen_vs"  fs:@"pollen_fs"  color:hdr depth:dep samples:4 blend:2 rgbOnly:YES];
    _pTrail       = [self makePSO:@"trail_vs"   fs:@"trail_fs"   color:hdr depth:dep samples:4 blend:2 rgbOnly:YES];
    _pBurst       = [self makePSO:@"burst_vs"   fs:@"burst_fs"   color:hdr depth:dep samples:4 blend:1 rgbOnly:YES];
    _pVm          = [self makePSO:@"viewmodel_vs" fs:@"viewmodel_fs" color:hdr depth:dep samples:4 blend:0 rgbOnly:NO];
    _pBloomDown   = [self makePSO:@"fullscreen_vs" fs:@"bloom_down_fs" color:hdr depth:MTLPixelFormatInvalid samples:1 blend:0 rgbOnly:NO];
    _pBloomUp     = [self makePSO:@"fullscreen_vs" fs:@"bloom_up_fs"   color:hdr depth:MTLPixelFormatInvalid samples:1 blend:2 rgbOnly:NO];
    _pComp        = [self makePSO:@"fullscreen_vs" fs:@"composite_fs"  color:MTLPixelFormatBGRA8Unorm_sRGB depth:MTLPixelFormatInvalid samples:1 blend:0 rgbOnly:NO];
    if (!_pTerrShadow || !_pPropShadow || !_pPlatShadow || !_pArrowShadow || !_pSky || !_pTerrain || !_pProp || !_pPlat || !_pArrow ||
        !_pGrass || !_pWater || !_pPollen || !_pTrail || !_pBurst || !_pVm || !_pBloomDown || !_pBloomUp || !_pComp) return NO;

    MTLDepthStencilDescriptor *ds = [MTLDepthStencilDescriptor new];
    ds.depthCompareFunction = MTLCompareFunctionLess; ds.depthWriteEnabled = YES;
    _dsWrite = [_dev newDepthStencilStateWithDescriptor:ds];
    ds.depthCompareFunction = MTLCompareFunctionLessEqual; ds.depthWriteEnabled = NO;
    _dsSky = [_dev newDepthStencilStateWithDescriptor:ds];
    ds.depthCompareFunction = MTLCompareFunctionLess; ds.depthWriteEnabled = NO;
    _dsReadOnly = [_dev newDepthStencilStateWithDescriptor:ds];
    ds.depthCompareFunction = MTLCompareFunctionAlways; ds.depthWriteEnabled = NO;
    _dsNone = [_dev newDepthStencilStateWithDescriptor:ds];

    MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
    sd.minFilter = MTLSamplerMinMagFilterLinear; sd.magFilter = MTLSamplerMinMagFilterLinear;
    sd.sAddressMode = MTLSamplerAddressModeClampToEdge; sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
    _sampLinear = [_dev newSamplerStateWithDescriptor:sd];
    sd.compareFunction = MTLCompareFunctionLessEqual;
    _sampShadow = [_dev newSamplerStateWithDescriptor:sd];

    MTLTextureDescriptor *shd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:shFmt width:BOW_SHADOW_RES height:BOW_SHADOW_RES mipmapped:NO];
    shd.storageMode = MTLStorageModePrivate;
    shd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    _shadowTex = [_dev newTextureWithDescriptor:shd];

    _fHorde = [_dev newFence];
    _fPre   = [_dev newFence];
    _fScene = [_dev newFence];
    _fLod4  = [_dev newFence];
    _fVfx   = [_dev newFence];
    if (!_fHorde || !_fPre || !_fScene || !_fLod4 || !_fVfx) return NO;

    if (![self makeDummies]) return NO;

    _frameRing = [_dev newBufferWithLength:BOW_FRAME_STRIDE * 3u options:MTLResourceStorageModeShared];
    _arrowRing = [_dev newBufferWithLength:BOW_ARROW_STRIDE * 3u options:MTLResourceStorageModeShared];
    _burstRing = [_dev newBufferWithLength:BOW_BURST_STRIDE * 3u options:MTLResourceStorageModeShared];
    if (!_shadowTex || !_frameRing || !_arrowRing || !_burstRing) return NO;
    memset(_bursts, 0, sizeof(_bursts));
    memset(_burstRing.contents, 0, BOW_BURST_STRIDE * 3u);
    if (![self buildGeometry]) return NO;

    [self computeRenderSizeForDrawW:_drawW h:_drawH outW:&_renderW outH:&_renderH];

    // Boot VFX subsystem (unless --no-vfx).
    if (!_cfg.no_vfx) {
        _vfxLib = [self loadMetallibNamed:@"vfx.metallib"];
        if (!_vfxLib) return NO;
        float *hData = malloc(sizeof(float) * (size_t)VFX_HEIGHT_RES * VFX_HEIGHT_RES);
        uint8_t *bData = malloc((size_t)VFX_BIOME_RES * VFX_BIOME_RES * 4u);
        VfxEffectDesc *catalog = calloc(VFX_MAX_EFFECTS, sizeof(VfxEffectDesc));
        if (!hData || !bData || !catalog) { free(hData); free(bData); free(catalog); return NO; }
        uint32_t hOk = bow_v3_bake_heightfield(hData, VFX_HEIGHT_RES, bData, VFX_BIOME_RES);
        uint32_t catCount = bow_v3_fill_vfx_catalog(catalog, VFX_MAX_EFFECTS);
        VfxInitDesc vd = {
            .device = _dev,
            .queue = _queue,
            .vfxLib = _vfxLib,
            .heightFn = bow_terrain_height,
            .heightData = hOk ? hData : NULL,
            .biomeData = hOk ? bData : NULL,
            .effectCatalog = catCount > 0u ? catalog : NULL,
            .effectCount = catCount,
            .a1Cap = _cfg.vfx_showcase ? VFX_A1_MAX_CAP : VFX_A1_CAP,
            .width = _renderW,
            .height = _renderH,
            .colorFormat = hdr,
            .depthFormat = dep,
            .shadowFormat = shFmt,
            .sampleCount = 4u,
            .showcaseMode = (_cfg.vfx_showcase != 0u),
            .enableBloom = true,
        };
        _vfx = vfx_create(&vd);
        free(hData); free(bData); free(catalog);
        if (!_vfx) { fprintf(stderr, "bow: vfx_create failed\n"); return NO; }
    }

    // Boot Horde subsystem (unless --no-horde).
    if (!_cfg.no_horde) {
        _hordeLib = [self loadMetallibNamed:@"horde.metallib"];
        if (!_hordeLib) return NO;
        _flowBuf = malloc(BOW_FLOW_BYTES);
        float *sdfData = malloc(sizeof(float) * (size_t)HORDE_SDF_DIM * HORDE_SDF_DIM * 4u);
        if (!_flowBuf || !sdfData) { free(sdfData); return NO; }
        uint32_t sdfOk = bow_v3_bake_terrain_sdf(_world, sdfData, HORDE_SDF_DIM);
        HordeInitDesc hd = {
            .device = _dev,
            .queue = _queue,
            .hordeLib = _hordeLib,
            .simLib = nil,
            .maxCap = HORDE_MAX_CAP,
            .width = _renderW,
            .height = _renderH,
            .sampleCount = 4u,
            .colorFormat = hdr,
            .depthFormat = dep,
            .shadowFormat = shFmt,
            .terrainSdfRgba16f = NULL,
            .terrainSdfRgba32f = sdfOk ? sdfData : NULL,
            .archSpecs = NULL,
            .creaturePackPath = _creaturesPath ? _creaturesPath.UTF8String : NULL,
        };
        _horde = horde_create(&hd);
        free(sdfData);
        if (!_horde) { fprintf(stderr, "bow: horde_create failed\n"); return NO; }
    }

    // Wire GPU horde death events directly into VFX P0 death_bridge.
    if (_vfx && _horde) {
        HordeOutputs ho = {0};
        horde_get_outputs(_horde, 0u, &ho);
        vfx_set_death_source(_vfx, ho.deathEventsBuf, ho.deathCountBuf);
    }

    _lastStats.prop_count = _totalProps;
    _lastStats.grass_count = _grassCount;
    _lastStats.pollen_count = BOW_POLLEN_COUNT;
    return YES;
}

- (void)feedGpuMs:(float)ms {
    if (!(ms > 0.0f && ms < 1000.0f)) return;
    _lastStats.gpu_ms = ms;
    if (_vfx)   _vfxBudgetQ   = vfx_update_governor(_vfx, ms);
    if (_horde) _hordeLodBias = horde_update_governor(_horde, ms);
}

- (void)drainGpuTelemetry {
    uint32_t seq = atomic_load_explicit(&_atomicGpuSeq, memory_order_acquire);
    if (seq != _seenGpuSeq) {
        _seenGpuSeq = seq;
        float ms = atomic_load_explicit(&_atomicGpuMs, memory_order_relaxed);
        [self feedGpuMs:ms];
    }
}

- (void)syncDynamicForSlot:(NSUInteger)slot frame:(const BowFrame *)frame {
    if (frame->flags & FLAG_RESET) {
        memset(_bursts, 0, sizeof(_bursts));
        _burstHead = 0u;
    }
    if (frame->event_count > 0u) {
        BowEvent evs[BOW_MAX_EVENTS];
        uint32_t ne = bow_v3_fill_events(_world, evs, BOW_MAX_EVENTS);
        for (uint32_t i = 0; i < ne; i++) {
            _burstSeq = (_burstSeq + 1u) & 0x00FFFFFFu;
            _bursts[_burstHead] = (BowBurst){
                evs[i].x, evs[i].y, evs[i].z, frame->time,
                evs[i].nx, evs[i].ny, evs[i].nz,
                (evs[i].kind & 0xFFu) | (_burstSeq << 8u),
            };
            _burstHead = (_burstHead + 1u) % BOW_MAX_BURSTS;
        }
    }
    BowArrow *adst = (BowArrow *)((uint8_t *)_arrowRing.contents + slot * BOW_ARROW_STRIDE);
    _slotArrowCount[slot] = bow_v3_fill_arrows(_world, adst, BOW_MAX_ARROWS);
    memcpy((uint8_t *)_burstRing.contents + slot * BOW_BURST_STRIDE, _bursts, sizeof(_bursts));
}

- (BowFrame *)stepWorldForSlot:(uint32_t)slot input:(const BowInput *)in {
    [self drainGpuTelemetry];

    // Zero-stall readback from a guaranteed-completed ring slot.
    HordeCombatReadback combat;
    memset(&combat, 0, sizeof(combat));
    const HordeHitEvent *hits = NULL;
    uint32_t hitCount = 0u;
    bool hasCombat = false;
    uint32_t readSlot = _headless ? _lastDoneSlot : (_slotSubmitted[slot] ? slot : UINT32_MAX);
    if (readSlot != UINT32_MAX) {
        if (_horde) {
            hasCombat = horde_read_combat(_horde, readSlot, &combat, &hits, &hitCount);
        }
        if (_vfx) {
            (void)vfx_read_stats(_vfx, readSlot, &_lastVfxStats);
        }
    }

    VfxBatch *vfxBatch = _vfx ? vfx_begin_slot(_vfx, slot) : NULL;
    HordeBatch *hordeBatch = _horde ? horde_begin_slot(_horde, slot) : NULL;
    BowFrame *frame = (BowFrame *)((uint8_t *)_frameRing.contents + (NSUInteger)slot * BOW_FRAME_STRIDE);

    (void)bow_v3_step(_world,
                      in,
                      &_lastStats,
                      hasCombat ? &combat : NULL,
                      hasCombat ? hits : NULL,
                      hasCombat ? hitCount : 0u,
                      _vfxBudgetQ,
                      _hordeLodBias,
                      frame,
                      vfxBatch,
                      hordeBatch);

    if (_forceHordeClear && hordeBatch) {
        hordeBatch->header.flags |= HORDE_BATCH_CLEAR_ALL;
        _forceHordeClear = NO;
    }

    if (_horde && _flowBuf && (frame->flags & FLAG_FLOW_DIRTY)) {
        uint32_t written = bow_v3_fill_flow(_world, _flowBuf, BOW_FLOW_BYTES);
        if (written == BOW_FLOW_BYTES) {
            horde_upload_flow(_horde, _flowBuf, HORDE_FLOW_DIM);
        }
    }

    /* Keep the directional shadow frustum anchored on the valley floor when flying high in God Mode. */
    float shadowHalf = HORDE_SHADOW_HALF_DEFAULT;
    if ((frame->flags & FLAG_GOD_MODE) != 0u) {
        float gndBelow = bow_terrain_height(frame->player_x, frame->player_z);
        float alt = frame->cam_y - gndBelow;
        if (alt > 12.0f) {
            float cp = cosf(frame->pitch);
            float adx = sinf(frame->yaw) * cp;
            float ady = sinf(frame->pitch);
            float adz = -cosf(frame->yaw) * cp;
            float fx = frame->player_x + sinf(frame->yaw) * 26.0f;
            float fz = frame->player_z - cosf(frame->yaw) * 26.0f;
            if (ady < -0.15f) {
                float t = (2.0f - frame->cam_y) / ady;
                if (t < 0.0f) t = 0.0f;
                if (t > 140.0f) t = 140.0f;
                fx = frame->cam_x + adx * t;
                fz = frame->cam_z + adz * t;
            }
            if (fx < -95.0f) fx = -95.0f;
            if (fx >  95.0f) fx =  95.0f;
            if (fz < -95.0f) fz = -95.0f;
            if (fz >  95.0f) fz =  95.0f;
            float fy = bow_terrain_height(fx, fz);
            float s = (alt - 25.0f) / 110.0f;
            if (s < 0.0f) s = 0.0f;
            if (s > 1.0f) s = 1.0f;
            shadowHalf = HORDE_SHADOW_HALF_DEFAULT + s * (130.0f - HORDE_SHADOW_HALF_DEFAULT);
            build_ground_light_vp(frame->sun_x, frame->sun_y, frame->sun_z,
                                  fx, fy, fz, shadowHalf, frame->light_view_proj);
        }
    }

    [self syncDynamicForSlot:slot frame:frame];

    float yawDelta = _hasPrevCam ? wrap_angle_rad(frame->yaw - _prevYaw) : 0.0f;
    float pitchDelta = _hasPrevCam ? (frame->pitch - _prevPitch) : 0.0f;
    const float flickRad = 8.0f * (BOW_PI / 180.0f);
    BOOL camFlick = _hasPrevCam && (fabsf(yawDelta) > flickRad || fabsf(pitchDelta) > flickRad);
    float simDt = frame->sim_dt >= 0.0f ? frame->sim_dt : in->dt_raw;

    BOOL vfxOn = (_vfx != NULL) && ((frame->flags & FLAG_VFX_ON) != 0u);
    BOOL hordeOn = (_horde != NULL) && (
        ((frame->flags & FLAG_HORDE_ON) != 0u) ||
        frame->horde_target > 0u ||
        frame->horde_alive > 0u ||
        (hordeBatch && (hordeBatch->header.active_cap > 0u || hordeBatch->header.bulk_seed_count > 0u))
    );
    _slotVfxOn[slot] = vfxOn;
    _slotHordeOn[slot] = hordeOn;
    _slotHordeRunSim[slot] = (_horde != NULL);

    if (_vfx) {
        VfxFrameGpu vf;
        memset(&vf, 0, sizeof(vf));
        memcpy(vf.view_proj, frame->view_proj, sizeof(vf.view_proj));
        memcpy(vf.inv_view_proj, frame->inv_view_proj, sizeof(vf.inv_view_proj));
        memcpy(vf.prev_inv_view_proj, _hasPrevCam ? _prevInvViewProj : frame->inv_view_proj, sizeof(vf.prev_inv_view_proj));
        memcpy(vf.light_view_proj, frame->light_view_proj, sizeof(vf.light_view_proj));
        memcpy(vf.view_mat, frame->view_mat, sizeof(vf.view_mat));
        memcpy(vf.proj_mat, frame->proj_mat, sizeof(vf.proj_mat));
        vf.cam_x = frame->cam_x; vf.cam_y = frame->cam_y; vf.cam_z = frame->cam_z; vf.time = frame->time;
        vf.sun_x = frame->sun_x; vf.sun_y = frame->sun_y; vf.sun_z = frame->sun_z; vf.dt = simDt;
        vf.width = _renderW; vf.height = _renderH;
        vf.half_w = MAX(1u, _renderW / 2u); vf.half_h = MAX(1u, _renderH / 2u);
        vf.tiles_x = (_renderW + VFX_TILE_SIZE - 1u) / VFX_TILE_SIZE;
        vf.tiles_y = (_renderH + VFX_TILE_SIZE - 1u) / VFX_TILE_SIZE;
        vf.tick = frame->tick;
        vf.flags = VFX_FRAME_BLOOM_ENABLE;
        if (_horde) vf.flags |= VFX_FRAME_HAS_DEATH_SRC;
        if (_hasPrevCam) vf.flags |= VFX_FRAME_HAS_PREV_VP;
        if (_cfg.vfx_showcase) vf.flags |= VFX_FRAME_SHOWCASE;
        if (_forceVfxReset || (frame->flags & FLAG_RESET)) vf.flags |= VFX_FRAME_RESET;
        vf.fov_rad = frame->fov_rad; vf.aspect = frame->aspect;
        vf.draw = frame->draw; vf.budget_q = _vfxBudgetQ;
        vf.a0_count = 0u; // distance- and governor-scaled inside vfx_mac
        vf.a1_cap = _cfg.vfx_showcase ? VFX_A1_MAX_CAP : VFX_A1_CAP;
        vf.yaw_delta = yawDelta;
        vf.exposure = 1.0f;
        vf.orrery_cx = VFX_ORRERY_CX; vf.orrery_cy = VFX_ORRERY_CY; vf.orrery_cz = VFX_ORRERY_CZ;
        vf.water_y = frame->water_y;
        vf.near_z = VFX_NEAR_Z; vf.far_z = VFX_FAR_Z;
        _slotVfxFrame[slot] = vf;
    }

    if (_horde) {
        HordeFrameGpu hf;
        memset(&hf, 0, sizeof(hf));
        memcpy(hf.view_proj, frame->view_proj, sizeof(hf.view_proj));
        memcpy(hf.inv_view_proj, frame->inv_view_proj, sizeof(hf.inv_view_proj));
        memcpy(hf.light_view_proj, frame->light_view_proj, sizeof(hf.light_view_proj));
        memcpy(hf.view_mat, frame->view_mat, sizeof(hf.view_mat));
        memcpy(hf.proj_mat, frame->proj_mat, sizeof(hf.proj_mat));
        extract_frustum_planes(frame->view_proj, hf.frustum_planes);
        extract_frustum_planes(frame->light_view_proj, hf.shadow_planes);
        hf.cam_x = frame->cam_x; hf.cam_y = frame->cam_y; hf.cam_z = frame->cam_z; hf.time = frame->time;
        hf.sun_x = frame->sun_x; hf.sun_y = frame->sun_y; hf.sun_z = frame->sun_z; hf.dt = simDt;
        hf.player_x = frame->player_x; hf.player_y = frame->player_y; hf.player_z = frame->player_z;
        hf.water_y = frame->water_y;
        float cp = cosf(frame->pitch);
        hf.aim_dx = sinf(frame->yaw) * cp;
        hf.aim_dy = sinf(frame->pitch);
        hf.aim_dz = -cosf(frame->yaw) * cp;
        hf.lod_bias = _hordeLodBias;
        hf.width = _renderW; hf.height = _renderH;
        hf.tick = frame->tick;
        hf.flags = hordeOn ? (HORDE_FRAME_ENABLE_LOD4 | HORDE_FRAME_ENABLE_AO | HORDE_FRAME_ENABLE_SHADOW) : 0u;
        if (camFlick) hf.flags |= HORDE_FRAME_CAM_FLICK;
        hf.active_cap = hordeBatch ? hordeBatch->header.active_cap : 0u;
        hf.magnet_on = frame->magnet_on;
        hf.seed = _cfg.seed;
        hf.orrery_cx = HORDE_ORRERY_CX; hf.orrery_cy = HORDE_ORRERY_CY; hf.orrery_cz = HORDE_ORRERY_CZ;
        hf.orrery_shock_r = frame->shock_r;
        hf.orrery_shock_str = frame->shock_str;
        hf.near_z = HORDE_NEAR_Z; hf.far_z = HORDE_FAR_Z;
        hf.shadow_half = shadowHalf;
        _slotHordeFrame[slot] = hf;
    }

    memcpy(_prevInvViewProj, frame->inv_view_proj, sizeof(_prevInvViewProj));
    _prevYaw = frame->yaw;
    _prevPitch = frame->pitch;
    _hasPrevCam = YES;
    _forceVfxReset = NO;
    return frame;
}

- (void)bindSceneSlots:(id<MTLRenderCommandEncoder>)enc
           frameOffset:(NSUInteger)foff
                 shade:(const BowV3ShadeParams *)shade
              lightBuf:(id<MTLBuffer>)lightBuf
           lightOffset:(NSUInteger)lightOff
            clusterBuf:(id<MTLBuffer>)clusterBuf
                orrery:(const VfxOrreryState *)orrery
          contactAoTex:(id<MTLTexture>)aoTex
             rippleTex:(id<MTLTexture>)rippleTex {
    [enc setFrontFacingWinding:MTLWindingCounterClockwise];
    [enc setVertexBuffer:_frameRing offset:foff atIndex:0];
    [enc setFragmentBuffer:_frameRing offset:foff atIndex:0];
    [enc setFragmentTexture:_shadowTex atIndex:0];
    [enc setFragmentSamplerState:_sampShadow atIndex:0];

    [enc setVertexBytes:shade length:sizeof(*shade) atIndex:8];
    [enc setFragmentBytes:shade length:sizeof(*shade) atIndex:8];
    [enc setVertexBuffer:lightBuf offset:lightOff atIndex:9];
    [enc setFragmentBuffer:lightBuf offset:lightOff atIndex:9];
    [enc setVertexBuffer:clusterBuf offset:0 atIndex:10];
    [enc setFragmentBuffer:clusterBuf offset:0 atIndex:10];
    [enc setFragmentBytes:orrery length:sizeof(*orrery) atIndex:11];
    [enc setFragmentTexture:aoTex atIndex:4];
    [enc setFragmentTexture:rippleTex atIndex:5];
}

- (void)encodeOffscreen:(id<MTLCommandBuffer>)cb slot:(NSUInteger)slot {
    const uint32_t s32 = (uint32_t)slot;
    const NSUInteger foff = slot * BOW_FRAME_STRIDE;
    const NSUInteger aoff = slot * BOW_ARROW_STRIDE;
    const NSUInteger boff = slot * BOW_BURST_STRIDE;
    const uint32_t ac = _slotArrowCount[slot];
    const BOOL vfxOn = _slotVfxOn[slot];
    const BOOL hordeOn = _slotHordeOn[slot];
    const BOOL hordeRunSim = _slotHordeRunSim[slot];
    const HordeFrameGpu *hf = &_slotHordeFrame[slot];
    const VfxFrameGpu *vf = &_slotVfxFrame[slot];

    // P0a / P0b: Pre-scene GPU compute (horde sim -> vfx pre, fenced).
    id<MTLFence> preFence = nil;
    if (hordeRunSim && vfxOn) {
        horde_encode_sim(_horde, cb, s32, hf, nil, _fHorde);
        vfx_encode_pre(_vfx, cb, s32, vf, _fHorde, _fPre);
        preFence = _fPre;
    } else if (hordeRunSim) {
        horde_encode_sim(_horde, cb, s32, hf, nil, _fPre);
        preFence = _fPre;
    } else if (vfxOn) {
        vfx_encode_pre(_vfx, cb, s32, vf, nil, _fPre);
        preFence = _fPre;
    }

    VfxOutputs vfxOut;
    memset(&vfxOut, 0, sizeof(vfxOut));
    if (vfxOn) vfxOut = vfx_get_outputs(_vfx, s32);

    HordeOutputs hordeOut = {0};
    if (_horde) {
        horde_get_outputs(_horde, s32, &hordeOut);
        if (vfxOn && vfxOut.lightBuf && vfxOut.lightCount > 0u) {
            horde_set_light_source(_horde, vfxOut.clusterBuf, vfxOut.lightBuf, vfxOut.lightOffset, vfxOut.lightCount);
        } else {
            horde_set_light_source(_horde, nil, nil, 0, 0u);
        }
    }

    id<MTLBuffer> lightBuf = (vfxOn && vfxOut.lightBuf) ? vfxOut.lightBuf : _dummyZeroBuf;
    NSUInteger lightOff = (vfxOn && vfxOut.lightBuf) ? (NSUInteger)vfxOut.lightOffset : 0u;
    id<MTLBuffer> clusterBuf = (vfxOn && vfxOut.clusterBuf) ? vfxOut.clusterBuf : _dummyClusterBuf;
    id<MTLTexture> aoTex = (hordeOn && hordeOut.contactAoTex) ? hordeOut.contactAoTex : _dummyAoTex;
    id<MTLTexture> rippleTex = (vfxOn && vfxOut.rippleTex) ? vfxOut.rippleTex : _dummyRippleTex;
    VfxOrreryState orrery = vfxOut.orreryState;
    BowV3ShadeParams shade = {
        .light_count = vfxOn ? vfxOut.lightCount : 0u,
        .vfx_on      = vfxOn ? 1u : 0u,
        .horde_on    = hordeOn ? 1u : 0u,
        .has_distort = (vfxOn && vfxOut.hasDistort && vfxOut.distortTex != nil) ? 1u : 0u,
    };
    _slotShade[slot] = shade;
    _slotDistortTex[slot] = (vfxOn && vfxOut.distortTex) ? vfxOut.distortTex : _dummyDistortTex;

    // P1: 2048x2048 Depth16Unorm Directional Shadow Map
    {
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.depthAttachment.texture = _shadowTex;
        rp.depthAttachment.loadAction = MTLLoadActionClear;
        rp.depthAttachment.clearDepth = 1.0;
        rp.depthAttachment.storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
        enc.label = @"bow.P1.shadow";
        if (preFence) [enc waitForFence:preFence beforeStages:MTLRenderStageVertex];
        [enc setViewport:(MTLViewport){0, 0, BOW_SHADOW_RES, BOW_SHADOW_RES, 0.0, 1.0}];
        [enc setFrontFacingWinding:MTLWindingCounterClockwise];
        [enc setCullMode:MTLCullModeBack];
        [enc setDepthStencilState:_dsWrite];
        [enc setDepthBias:0.0012f slopeScale:2.2f clamp:0.01f];
        [enc setVertexBuffer:_frameRing offset:foff atIndex:0];

        [enc setRenderPipelineState:_pTerrShadow];
        [enc setVertexBuffer:_terrVB offset:0 atIndex:1];
        [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:_terrIdxCount indexType:MTLIndexTypeUInt32 indexBuffer:_terrIB indexBufferOffset:0];

        if (_platMesh.indexCount > 0u) {
            [enc setRenderPipelineState:_pPlatShadow];
            [enc setVertexBuffer:_platMesh.vb offset:0 atIndex:1];
            [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:_platMesh.indexCount indexType:MTLIndexTypeUInt32 indexBuffer:_platMesh.ib indexBufferOffset:0];
        }

        [enc setRenderPipelineState:_pPropShadow];
        for (uint32_t kd = 0; kd < PROP_KIND_COUNT; kd++) {
            if (!_propInstCount[kd] || !_propVertCount[kd]) continue;
            [enc setVertexBuffer:_propVB[kd] offset:0 atIndex:1];
            [enc setVertexBuffer:_propInst[kd] offset:0 atIndex:2];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:_propVertCount[kd] instanceCount:_propInstCount[kd]];
        }
        if (ac > 0u) {
            [enc setCullMode:MTLCullModeNone];
            [enc setRenderPipelineState:_pArrowShadow];
            [enc setVertexBuffer:_arrowVB offset:0 atIndex:1];
            [enc setVertexBuffer:_arrowRing offset:aoff atIndex:2];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:_arrowVertCount instanceCount:ac];
        }
        if (vfxOn) {
            vfx_encode_shadow(_vfx, enc, s32);
        }
        if (hordeOn) {
            [enc setDepthClipMode:MTLDepthClipModeClamp];
            horde_encode_shadow(_horde, enc, s32, hf);
        }
        [enc endEncoding];
    }

    // P2: Main 3D HDR Scene (4x MSAA memoryless TBDR -> resolve _hdrTex & Min-resolve _depthTex)
    {
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = _msaaColor;
        rp.colorAttachments[0].resolveTexture = _hdrTex;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].clearColor = MTLClearColorMake(0.1, 0.12, 0.2, 0.0);
        rp.colorAttachments[0].storeAction = MTLStoreActionMultisampleResolve;
        rp.depthAttachment.texture = _msaaDepth;
        rp.depthAttachment.resolveTexture = _depthTex;
        rp.depthAttachment.loadAction = MTLLoadActionClear;
        rp.depthAttachment.clearDepth = 1.0;
        rp.depthAttachment.storeAction = MTLStoreActionMultisampleResolve;
        rp.depthAttachment.depthResolveFilter = MTLMultisampleDepthResolveFilterMin;

        id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
        enc.label = @"bow.P2.main_msaa";
        if (preFence) {
            [enc waitForFence:preFence beforeStages:(MTLRenderStageVertex | MTLRenderStageFragment)];
        }
        [enc setViewport:(MTLViewport){0, 0, (double)_renderW, (double)_renderH, 0.04, 1.0}];
        [self bindSceneSlots:enc frameOffset:foff shade:&shade lightBuf:lightBuf lightOffset:lightOff
                  clusterBuf:clusterBuf orrery:&orrery contactAoTex:aoTex rippleTex:rippleTex];

        // Terrain
        [enc setCullMode:MTLCullModeBack];
        [enc setDepthStencilState:_dsWrite];
        [enc setRenderPipelineState:_pTerrain];
        [enc setVertexBuffer:_terrVB offset:0 atIndex:1];
        [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:_terrIdxCount indexType:MTLIndexTypeUInt32 indexBuffer:_terrIB indexBufferOffset:0];

        // Elevated archer platforms (v4, static CCW world-space VB/IB)
        if (_platMesh.indexCount > 0u) {
            [enc setRenderPipelineState:_pPlat];
            [enc setVertexBuffer:_platMesh.vb offset:0 atIndex:1];
            [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:_platMesh.indexCount indexType:MTLIndexTypeUInt32 indexBuffer:_platMesh.ib indexBufferOffset:0];
        }

        // Instanced props
        [enc setRenderPipelineState:_pProp];
        for (uint32_t kd = 0; kd < PROP_KIND_COUNT; kd++) {
            if (!_propInstCount[kd] || !_propVertCount[kd]) continue;
            [enc setVertexBuffer:_propVB[kd] offset:0 atIndex:1];
            [enc setVertexBuffer:_propInst[kd] offset:0 atIndex:2];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:_propVertCount[kd] instanceCount:_propInstCount[kd]];
        }

        // Instanced 3D world arrows (double-sided for fletching vanes)
        [enc setCullMode:MTLCullModeNone];
        if (ac > 0u) {
            [enc setRenderPipelineState:_pArrow];
            [enc setVertexBuffer:_arrowVB offset:0 atIndex:1];
            [enc setVertexBuffer:_arrowRing offset:aoff atIndex:2];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:_arrowVertCount instanceCount:ac];
        }

        // Instanced wind-swaying grass (double-sided)
        [enc setRenderPipelineState:_pGrass];
        [enc setVertexBuffer:_grassBuf offset:0 atIndex:1];
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:5 instanceCount:_grassCount];

        // VFX opaque (Orrery L1 + A4) & Horde opaque (LOD0..3 + dying dissolve)
        if (vfxOn) {
            vfx_encode_inpass_opaque(_vfx, enc, s32, _shadowTex);
        }
        if (hordeOn) {
            horde_encode_opaque(_horde, enc, s32, hf, _shadowTex);
        }
        if (vfxOn || hordeOn) {
            [enc setViewport:(MTLViewport){0, 0, (double)_renderW, (double)_renderH, 0.04, 1.0}];
            [self bindSceneSlots:enc frameOffset:foff shade:&shade lightBuf:lightBuf lightOffset:lightOff
                      clusterBuf:clusterBuf orrery:&orrery contactAoTex:aoTex rippleTex:rippleTex];
        }

        // Sky dome at z = 1.0 (after opaques for early-Z savings)
        [enc setCullMode:MTLCullModeNone];
        [enc setDepthStencilState:_dsSky];
        [enc setRenderPipelineState:_pSky];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];

        // Dynamic first-person bow & arrow viewmodel ([0, 0.04] depth slice, BEFORE transparents!)
        [enc setViewport:(MTLViewport){0, 0, (double)_renderW, (double)_renderH, 0.0, 0.04}];
        [enc setDepthStencilState:_dsWrite];
        [enc setCullMode:MTLCullModeNone];
        [enc setRenderPipelineState:_pVm];
        [enc setVertexBuffer:_vmVB offset:0 atIndex:1];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:_vmVertCount];

        // Restore world depth slice [0.04, 1.0] for in-pass transparents (RGB-only write mask).
        [enc setViewport:(MTLViewport){0, 0, (double)_renderW, (double)_renderH, 0.04, 1.0}];
        [enc setCullMode:MTLCullModeBack];
        [enc setDepthStencilState:_dsReadOnly];
        [enc setRenderPipelineState:_pWater];
        [enc setVertexBuffer:_waterVB offset:0 atIndex:1];
        [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:_waterIdxCount indexType:MTLIndexTypeUInt32 indexBuffer:_waterIB indexBufferOffset:0];

        if (vfxOn) {
            vfx_encode_inpass_trans(_vfx, enc, s32);
            [enc setViewport:(MTLViewport){0, 0, (double)_renderW, (double)_renderH, 0.04, 1.0}];
            [self bindSceneSlots:enc frameOffset:foff shade:&shade lightBuf:lightBuf lightOffset:lightOff
                      clusterBuf:clusterBuf orrery:&orrery contactAoTex:aoTex rippleTex:rippleTex];
        } else {
            // Legacy ambient pollen & analytic impact bursts only when VFX is OFF.
            [enc setCullMode:MTLCullModeNone];
            [enc setDepthStencilState:_dsReadOnly];
            [enc setRenderPipelineState:_pPollen];
            [enc drawPrimitives:MTLPrimitiveTypePoint vertexStart:0 vertexCount:BOW_POLLEN_COUNT];

            [enc setRenderPipelineState:_pBurst];
            [enc setVertexBuffer:_burstRing offset:boff atIndex:1];
            [enc drawPrimitives:MTLPrimitiveTypePoint vertexStart:0 vertexCount:BOW_MAX_BURSTS * BOW_BURST_PARTS];
        }

        // Subtle sunlit wind trails behind flying arrows (additive ribbons, RGB-only)
        if (ac > 0u) {
            [enc setCullMode:MTLCullModeNone];
            [enc setDepthStencilState:_dsReadOnly];
            [enc setRenderPipelineState:_pTrail];
            [enc setVertexBuffer:_arrowRing offset:aoff atIndex:1];
            [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:32 instanceCount:ac];
        }

        [enc updateFence:_fScene afterStages:MTLRenderStageFragment];
        [enc endEncoding];
    }

    // P3-P7: Horde LOD4 1x splat resolve + VFX post (or legacy 3-mip bloom when VFX is OFF).
    id<MTLFence> sceneFence = _fScene;
    if (hordeOn && (hf->flags & HORDE_FRAME_ENABLE_LOD4) != 0u) {
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = _hdrTex;
        rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
        enc.label = @"bow.P3.horde_lod4";
        [enc waitForFence:sceneFence beforeStages:MTLRenderStageFragment];
        [enc setViewport:(MTLViewport){0, 0, (double)_renderW, (double)_renderH, 0.0, 1.0}];
        horde_encode_lod4_post(_horde, enc, s32, hf, _depthTex);
        [enc updateFence:_fLod4 afterStages:MTLRenderStageFragment];
        [enc endEncoding];
        sceneFence = _fLod4;
    }

    if (vfxOn) {
        vfx_encode_post(_vfx, cb, s32, _hdrTex, _depthTex, _shadowTex, sceneFence, _fVfx);
        _slotBloomTex[slot] = vfxOut.bloomTex ? vfxOut.bloomTex : _bloom[0];
    } else {
        // Legacy 3-mip Karis-weighted downsample + 3x3 tent upsample bloom.
        id<MTLTexture> src = _hdrTex;
        for (int i = 0; i < 3; i++) {
            id<MTLTexture> dst = _bloom[i];
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = dst;
            rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
            if (i == 0) [enc waitForFence:sceneFence beforeStages:MTLRenderStageFragment];
            [enc setRenderPipelineState:_pBloomDown];
            [enc setDepthStencilState:_dsNone];
            [enc setFragmentTexture:src atIndex:0];
            [enc setFragmentSamplerState:_sampLinear atIndex:0];
            BloomParams bp = { 1.0f / (float)src.width, 1.0f / (float)src.height, 1.0f, i == 0 ? 1u : 0u };
            [enc setFragmentBytes:&bp length:sizeof(bp) atIndex:0];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
            src = dst;
        }
        for (int i = 2; i >= 1; i--) {
            id<MTLTexture> s = _bloom[i], d = _bloom[i - 1];
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = d;
            rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
            [enc setRenderPipelineState:_pBloomUp];
            [enc setDepthStencilState:_dsNone];
            [enc setFragmentTexture:s atIndex:0];
            [enc setFragmentSamplerState:_sampLinear atIndex:0];
            BloomParams bp = { 1.0f / (float)s.width, 1.0f / (float)s.height, 0.72f, 0u };
            [enc setFragmentBytes:&bp length:sizeof(bp) atIndex:0];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            if (i == 1) [enc updateFence:_fVfx afterStages:MTLRenderStageFragment];
            [enc endEncoding];
        }
        _slotBloomTex[slot] = _bloom[0];
    }
}

- (void)encodeComposite:(id<MTLCommandBuffer>)cb slot:(NSUInteger)slot target:(id<MTLTexture>)target {
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = target;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
    enc.label = @"bow.P8.composite";
    [enc waitForFence:_fVfx beforeStages:MTLRenderStageFragment];
    [enc setViewport:(MTLViewport){0, 0, (double)target.width, (double)target.height, 0.0, 1.0}];
    [enc setRenderPipelineState:_pComp];
    [enc setDepthStencilState:_dsNone];
    [enc setFragmentBuffer:_frameRing offset:slot * BOW_FRAME_STRIDE atIndex:0];
    [enc setFragmentBytes:&_slotShade[slot] length:sizeof(BowV3ShadeParams) atIndex:8];
    [enc setFragmentTexture:_hdrTex atIndex:0];
    [enc setFragmentTexture:(_slotBloomTex[slot] ? _slotBloomTex[slot] : _bloom[0]) atIndex:1];
    [enc setFragmentTexture:(_slotDistortTex[slot] ? _slotDistortTex[slot] : _dummyDistortTex) atIndex:2];
    [enc setFragmentTexture:(_depthTex ? _depthTex : _dummyDepthTex) atIndex:3];
    [enc setFragmentSamplerState:_sampLinear atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [enc endEncoding];
}

- (void)renderFrame:(float)dt {
    if (_quit) return;
    CGFloat scale = _window.backingScaleFactor > 0.0 ? _window.backingScaleFactor : 1.0;
    uint32_t dw = (uint32_t)MAX(1.0, round(_view.bounds.size.width * scale));
    uint32_t dh = (uint32_t)MAX(1.0, round(_view.bounds.size.height * scale));
    if (dw != _drawW || dh != _drawH) {
        // Drain in-flight work before resizing shared VFX/horde targets.
        for (int i = 0; i < 3; i++) dispatch_semaphore_wait(_sem, DISPATCH_TIME_FOREVER);
        for (int i = 0; i < 3; i++) dispatch_semaphore_signal(_sem);
        _layer.contentsScale = scale;
        _layer.drawableSize = CGSizeMake(dw, dh);
        if (![self makeTargetsForDrawW:dw height:dh]) return;
    }

    if (dispatch_semaphore_wait(_sem, DISPATCH_TIME_NOW) != 0) {
        _lastStats.dropped_frames++;
        return;
    }
    uint32_t slot = _frameIdx % 3u;
    _frameIdx++;

    BowInput in;
    [_view fillInput:&in width:_renderW height:_renderH dt:dt];
    BowFrame *frame = [self stepWorldForSlot:slot input:&in];
    if (frame->flags & FLAG_QUIT) {
        dispatch_semaphore_signal(_sem);
        [self stopLoop];
        return;
    }

    id<MTLCommandBuffer> cb = [_queue commandBuffer];
    [self encodeOffscreen:cb slot:slot];

    // P8: Acquire drawable LAST to minimize presentation latency at 120 Hz.
    id<CAMetalDrawable> drawable = [_layer nextDrawable];
    if (drawable) {
        [self encodeComposite:cb slot:slot target:drawable.texture];
        [cb presentDrawable:drawable];
    } else {
        _lastStats.dropped_frames++;
    }

    _slotSubmitted[slot] = YES;
    __block dispatch_semaphore_t sem = _sem;
    __weak BowRunner *weakSelf = self;
    [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
        double ms = (done.GPUEndTime - done.GPUStartTime) * 1000.0;
        BowRunner *s = weakSelf;
        if (s && ms > 0.0 && ms < 1000.0) {
            atomic_store_explicit(&s->_atomicGpuMs, (float)ms, memory_order_relaxed);
            atomic_fetch_add_explicit(&s->_atomicGpuSeq, 1u, memory_order_release);
        }
        dispatch_semaphore_signal(sem);
    }];
    [cb commit];

    double now = CACurrentMediaTime();
    _fpsAccum += dt; _fpsFrames++;
    if (now - _lastTitleTime >= 0.25) {
        if (_fpsAccum > 0.0) _fps = (float)((double)_fpsFrames / _fpsAccum);
        _fpsAccum = 0.0; _fpsFrames = 0; _lastTitleTime = now;
        _lastStats.fps = _fps;
        uint32_t combo = frame->combo > 0u ? frame->combo : 1u;
        const char *godTag = (frame->flags & FLAG_GOD_MODE) ? "[GOD] " : "";
        _window.title = [NSString stringWithFormat:
            @"bow %s— %.1f fps | GPU %.1f ms | horde %u | kills %u (x%u) | %s | score %u | 1-4 arrow, -/= horde, H refill, G fly, Esc cursor",
            godTag, _fps, _lastStats.gpu_ms, frame->horde_alive, frame->kills, combo,
            arrow_kind_label(frame->arrow_kind), frame->score];
    }
}

- (void)startDisplayLink {
    if (@available(macOS 14.0, *)) {
        CADisplayLink *link = [_view displayLinkWithTarget:self selector:@selector(tick:)];
        NSInteger hz = _window.screen.maximumFramesPerSecond;
        float maxHz = MAX(80.0f, (float)hz);
        link.preferredFrameRateRange = CAFrameRateRangeMake(80.0f, maxHz, maxHz);
        [link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
        _link = link; _screenHz = (uint32_t)hz;
    } else {
        _timer = [NSTimer timerWithTimeInterval:1.0 / 60.0 target:self selector:@selector(tick:) userInfo:nil repeats:YES];
        [[NSRunLoop mainRunLoop] addTimer:_timer forMode:NSRunLoopCommonModes];
    }
}

- (void)tick:(id)sender {
    double tTarget = CACurrentMediaTime() + 1.0 / 120.0;
    if (@available(macOS 14.0, *)) {
        if ([sender isKindOfClass:[CADisplayLink class]]) {
            CADisplayLink *dl = (CADisplayLink *)sender;
            tTarget = dl.targetTimestamp;
            NSInteger hz = _window.screen.maximumFramesPerSecond;
            if ((uint32_t)hz != _screenHz) {
                _screenHz = (uint32_t)hz;
                float maxHz = MAX(80.0f, (float)hz);
                dl.preferredFrameRateRange = CAFrameRateRangeMake(80.0f, maxHz, maxHz);
            }
        }
    }
    double dt = tTarget - _lastTarget;
    if (_lastTarget <= 0.0 || dt <= 0.0 || dt > 0.1) dt = 1.0 / 120.0;
    _lastTarget = tTarget;
    @autoreleasepool { [self renderFrame:(float)dt]; }
}

- (void)stopLoop {
    _quit = YES;
    [_view setCursorLocked:NO];
    if (_timer) { [_timer invalidate]; _timer = nil; }
    if (@available(macOS 14.0, *)) { if (_link) [(CADisplayLink *)_link invalidate]; }
    _link = nil;
    [NSApp stop:nil];
    NSEvent *ev = [NSEvent otherEventWithType:NSEventTypeApplicationDefined location:NSZeroPoint modifierFlags:0 timestamp:0 windowNumber:0 context:nil subtype:0 data1:0 data2:0];
    [NSApp postEvent:ev atStart:YES];
}

- (void)windowDidBecomeKey:(NSNotification *)n {
    (void)n;
    if (!_didInitialLock) { _didInitialLock = YES; [_view setCursorLocked:YES]; }
}
- (void)windowDidResignKey:(NSNotification *)n {
    (void)n;
    [_view setCursorLocked:NO];
    [_view clearHeld];
}
- (void)windowWillClose:(NSNotification *)n { (void)n; [self stopLoop]; }

- (void)shutdown {
    if (_didShutdown) return;
    _didShutdown = YES;
    [_view setCursorLocked:NO];
    if (_sem) {
        for (int i = 0; i < 3; i++) dispatch_semaphore_wait(_sem, DISPATCH_TIME_FOREVER);
        for (int i = 0; i < 3; i++) dispatch_semaphore_signal(_sem);
    }
    for (int i = 0; i < 3; i++) { _slotBloomTex[i] = nil; _slotDistortTex[i] = nil; }
    platform_mesh_release(&_platMesh);
    if (_vfx) { vfx_destroy(_vfx); _vfx = NULL; }
    if (_horde) { horde_destroy(_horde); _horde = NULL; }
    if (_world) { bow_v3_destroy(_world); _world = 0u; }
    if (_flowBuf) { free(_flowBuf); _flowBuf = NULL; }
}
- (void)dealloc {
    [self shutdown];
}

- (int32_t)runWindowed {
    NSApplication *app = [NSApplication sharedApplication];
    (void)[app setActivationPolicy:NSApplicationActivationPolicyRegular];
    NSRect rect = NSMakeRect(0, 0, _drawW, _drawH);
    _view = [[BowView alloc] initWithFrame:rect device:_dev];
    NSWindow *win = [[NSWindow alloc] initWithContentRect:rect
        styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable)
        backing:NSBackingStoreBuffered defer:NO];
    win.title = @"bow"; win.delegate = self; win.releasedWhenClosed = NO;
    [win setContentMinSize:NSMakeSize(640, 360)];
    [win setAcceptsMouseMovedEvents:YES];
    [win setContentView:_view];
    (void)[win makeFirstResponder:_view];
    [win center];
    [win makeKeyAndOrderFront:nil];
    if (@available(macOS 14.0, *)) [app activate];
    _window = win;
    _layer = (CAMetalLayer *)_view.layer;
    _layer.device = _dev;
    CGFloat scale = win.backingScaleFactor > 0.0 ? win.backingScaleFactor : 1.0;
    _layer.contentsScale = scale;
    CGSize ds = CGSizeMake(MAX(1.0, round(_view.bounds.size.width * scale)), MAX(1.0, round(_view.bounds.size.height * scale)));
    _layer.drawableSize = ds;
    if (![self makeTargetsForDrawW:(uint32_t)ds.width height:(uint32_t)ds.height]) { [self shutdown]; return 2; }
    [self startDisplayLink];
    [app run];
    [self shutdown];
    return 0;
}

- (void)aimAtTarget0FromX:(float)px z:(float)pz yawOffset:(float)yawOff withDrop:(BOOL)withDrop {
    BowProp props[BOW_MAX_PROPS];
    uint32_t n = bow_v3_fill_props(_world, props, BOW_MAX_PROPS);
    for (uint32_t i = 0; i < n; i++) {
        if (props[i].kind != PROP_TARGET) continue;
        BowProp p = props[i];
        const float tilt = -0.16f, ct = cosf(tilt), st = sinf(tilt);
        float lfy = (1.42f - 0.10f * st) * p.scale;
        float lfz = (0.08f + 0.10f * ct) * p.scale;
        float tx = p.x + lfz * sinf(p.yaw);
        float ty = p.y + lfy;
        float tz = p.z + lfz * cosf(p.yaw);
        float ey = bow_terrain_height(px, pz) + 1.72f;
        float dx = tx - px, dz = tz - pz;
        float horiz = sqrtf(dx * dx + dz * dz);
        float drop = 0.0f;
        if (withDrop) {
            float tof = horiz / 64.0f;
            drop = 0.5f * 14.5f * tof * tof;
        }
        float yaw = atan2f(dx, -dz) + yawOff;
        float pitch = atan2f((ty + drop) - ey, horiz);
        (void)bow_v3_set_pose(_world, px, pz, yaw, pitch);
        return;
    }
}

- (BowFrame *)stepSimOnly:(uint32_t)buttons slot:(uint32_t)slot {
    BowInput in = { 1.0f / 120.0f, 0.0f, 0.0f, 0.0f, buttons, _renderW, _renderH, 0u };
    return [self stepWorldForSlot:slot input:&in];
}

- (float)renderHeadlessSlot:(uint32_t)slot {
    id<MTLCommandBuffer> cb = [_queue commandBuffer];
    [self encodeOffscreen:cb slot:slot];
    [self encodeComposite:cb slot:slot target:_offTex];
    [cb commit];
    [cb waitUntilCompleted];
    _slotSubmitted[slot] = YES;
    _lastDoneSlot = slot;
    float ms = (float)((cb.GPUEndTime - cb.GPUStartTime) * 1000.0);
    [self feedGpuMs:ms];
    return ms;
}

- (float)stepAndRenderHeadless:(uint32_t)i buttons:(uint32_t)buttons lookDx:(float)lookDx outFrame:(BowFrame **)outFrame {
    BowInput in = { 1.0f / 120.0f, lookDx, 0.0f, 0.0f, buttons, _renderW, _renderH, 0u };
    uint32_t slot = i % 3u;
    BowFrame *fr = [self stepWorldForSlot:slot input:&in];
    float ms = [self renderHeadlessSlot:slot];
    if (outFrame) *outFrame = fr;
    return ms;
}

- (float)stepHeadless:(uint32_t)i walk:(BOOL)walk {
    uint32_t btns = 0u;
    float ldx = 0.0f;
    if (walk) {
        btns = (i % 90u < 60u) ? BTN_FWD : BTN_RIGHT;
        ldx = sinf((float)i * 0.04f) * 1.2f;
    }
    return [self stepAndRenderHeadless:i buttons:btns lookDx:ldx outFrame:NULL];
}

- (int32_t)writeShot {
    NSUInteger bpr = (((NSUInteger)_drawW * 4u) + 255u) & ~(NSUInteger)255u;
    uint8_t *px = malloc(bpr * (NSUInteger)_drawH);
    if (!px) return 3;
    [_offTex getBytes:px bytesPerRow:bpr fromRegion:MTLRegionMake2D(0, 0, _drawW, _drawH) mipmapLevel:0];
    uint64_t sR = 0, sG = 0, sB = 0, dark = 0, clip = 0, tot = (uint64_t)_drawW * _drawH;
    uint32_t mnR = 255, mnG = 255, mnB = 255, mxR = 0, mxG = 0, mxB = 0;
    for (uint32_t y = 0; y < _drawH; y++) {
        const uint8_t *s = px + (NSUInteger)y * bpr;
        for (uint32_t x = 0; x < _drawW; x++) {
            uint32_t r = s[x * 4u + 2u], g = s[x * 4u + 1u], b = s[x * 4u];
            sR += r; sG += g; sB += b;
            if (r < mnR) mnR = r; if (g < mnG) mnG = g; if (b < mnB) mnB = b;
            if (r > mxR) mxR = r; if (g > mxG) mxG = g; if (b > mxB) mxB = b;
            uint32_t mx = MAX(r, MAX(g, b));
            if (mx < 10u) dark++;
            if (mx > 245u) clip++;
        }
    }
    printf("shot %s %ux%u min=%u/%u/%u max=%u/%u/%u mean=%.1f/%.1f/%.1f dark_lt10=%.2f%% clip_gt245=%.2f%% props=%u grass=%u vfx=%u horde=%u\n",
           _shotPath.UTF8String, _drawW, _drawH, mnR, mnG, mnB, mxR, mxG, mxB,
           (double)sR / (double)tot, (double)sG / (double)tot, (double)sB / (double)tot,
           100.0 * (double)dark / (double)tot, 100.0 * (double)clip / (double)tot,
           _totalProps, _grassCount, _vfx ? 1u : 0u, _horde ? 1u : 0u);
    fflush(stdout);
    FILE *fp = fopen(_shotPath.UTF8String, "wb");
    int32_t rc = 0;
    if (!fp) { fprintf(stderr, "bow: cannot open %s\n", _shotPath.UTF8String); rc = 4; }
    else {
        fprintf(fp, "P6\n%u %u\n255\n", _drawW, _drawH);
        uint8_t *row = malloc((size_t)_drawW * 3u);
        if (!row) rc = 5;
        else {
            for (uint32_t y = 0; y < _drawH; y++) {
                const uint8_t *s = px + (NSUInteger)y * bpr;
                for (uint32_t x = 0; x < _drawW; x++) {
                    row[x * 3u + 0u] = s[x * 4u + 2u];
                    row[x * 3u + 1u] = s[x * 4u + 1u];
                    row[x * 3u + 2u] = s[x * 4u + 0u];
                }
                (void)fwrite(row, 1, (size_t)_drawW * 3u, fp);
            }
            free(row);
        }
        fclose(fp);
    }
    free(px);
    return rc;
}

- (int32_t)runBenchHorde {
    const char *csv = _benchHordeCsv.UTF8String;
    uint32_t tiers[64];
    uint32_t nTiers = 0u;
    const char *p = csv;
    while (*p && nTiers < 64u) {
        const char *comma = strchr(p, ',');
        size_t len = comma ? (size_t)(comma - p) : strlen(p);
        uint32_t val = 0u;
        if (!parse_horde_token(p, len, &val)) {
            fprintf(stderr, "bow: invalid --bench-horde token '%.*s'\n", (int)len, p);
            return 2;
        }
        tiers[nTiers++] = MIN(val, HORDE_MAX_CAP);
        if (!comma) break;
        p = comma + 1;
    }
    if (nTiers == 0u) { fprintf(stderr, "bow: empty --bench-horde list\n"); return 2; }

    const uint32_t warmup = 15u;
    const uint32_t measure = _cfg.frames ? _cfg.frames : 60u;
    float *samples = malloc(sizeof(float) * (size_t)measure);
    if (!samples) return 3;

    uint32_t vfxFlag = _vfx ? 1u : 0u;
    for (uint32_t t = 0u; t < nTiers; t++) {
        uint32_t target = _horde ? tiers[t] : 0u;
        if (_world) { bow_v3_destroy(_world); _world = 0u; }
        _world = bow_v3_create(_cfg.seed, target, vfxFlag);
        if (_world == 0u) { free(samples); fprintf(stderr, "bow: bow_v3_create failed in bench-horde\n"); return 3; }
        [self applyInitialWorldConfig];
        (void)bow_v3_set_horde_target(_world, target);
        _hasPrevCam = NO;
        _forceVfxReset = YES;
        _forceHordeClear = YES;
        _lastDoneSlot = UINT32_MAX;
        _slotSubmitted[0] = _slotSubmitted[1] = _slotSubmitted[2] = NO;
        _vfxBudgetQ = 1.0f;
        _hordeLodBias = 1.0f;

        uint32_t ns = 0u, slowFirst5 = 0u, alive = 0u;
        BOOL aborted = NO;
        float lastMs = 0.0f;
        for (uint32_t i = 0u; i < warmup + measure; i++) {
            BowFrame *fr = NULL;
            @autoreleasepool {
                lastMs = [self stepAndRenderHeadless:i buttons:0u lookDx:0.0f outFrame:&fr];
                if (fr) alive = fr->horde_alive;
            }
            if (i < 5u && lastMs > 45.0f) slowFirst5++;
            if (i == 4u && slowFirst5 == 5u) { aborted = YES; break; }
            if (i >= warmup) samples[ns++] = lastMs;
        }
        double vramMb = (double)_dev.currentAllocatedSize / (1024.0 * 1024.0);
        unsigned long long dig = (unsigned long long)bow_v3_digest(_world);
        if (aborted) {
            printf("horde=%u alive=%u vfx=%u ABORTED first5_gt_45ms last_ms=%.3f q=%.3f lod_bias=%.3f vram_mb=%.1f digest=%016llx\n",
                   tiers[t], alive, vfxFlag, lastMs, _vfxBudgetQ, _hordeLodBias, vramMb, dig);
        } else {
            qsort(samples, ns, sizeof(float), cmp_float);
            float p50 = ns ? samples[(ns * 50u) / 100u] : 0.0f;
            float p95 = ns ? samples[MIN((ns * 95u) / 100u, ns - 1u)] : 0.0f;
            float p99 = ns ? samples[MIN((ns * 99u) / 100u, ns - 1u)] : 0.0f;
            float fps = p50 > 0.0f ? 1000.0f / p50 : 0.0f;
            printf("horde=%u alive=%u vfx=%u p50=%.3f p95=%.3f p99=%.3f fps=%.1f q=%.3f lod_bias=%.3f vram_mb=%.1f digest=%016llx\n",
                   tiers[t], alive, vfxFlag, p50, p95, p99, fps, _vfxBudgetQ, _hordeLodBias, vramMb, dig);
        }
        fflush(stdout);
    }
    free(samples);
    return 0;
}

- (int32_t)runHeadlessInner {
    if (![self makeTargetsForDrawW:_drawW height:_drawH]) return 2;
    if (_benchHordeCsv) {
        return [self runBenchHorde];
    }
    if (_cfg.bench) {
        uint32_t frames = _cfg.frames ? _cfg.frames : 120u;
        uint32_t warmup = frames > 30u ? 15u : frames / 4u;
        float *samples = malloc(sizeof(float) * (size_t)frames);
        if (!samples) return 3;
        uint32_t ns = 0;
        for (uint32_t i = 0; i < frames; i++) {
            float ms = 0.0f;
            @autoreleasepool { ms = [self stepHeadless:i walk:YES]; }
            if (i >= warmup) samples[ns++] = ms;
        }
        qsort(samples, ns, sizeof(float), cmp_float);
        float p50 = ns ? samples[(ns * 50u) / 100u] : 0.0f;
        float p95 = ns ? samples[MIN((ns * 95u) / 100u, ns - 1u)] : 0.0f;
        float p99 = ns ? samples[MIN((ns * 99u) / 100u, ns - 1u)] : 0.0f;
        float fps = p50 > 0.0f ? 1000.0f / p50 : 0.0f;
        printf("bench res=%ux%u frames=%u warmup=%u gpu_ms p50=%.3f p95=%.3f p99=%.3f fps=%.1f props=%u (pine=%u autumn=%u boulder=%u arch=%u stone=%u target=%u) grass=%u vfx=%u q=%.3f lod_bias=%.3f digest=%016llx\n",
               _drawW, _drawH, frames, warmup, p50, p95, p99, fps,
               _totalProps, _propInstCount[0], _propInstCount[1], _propInstCount[2],
               _propInstCount[3], _propInstCount[4], _propInstCount[5],
               _grassCount, _vfx ? 1u : 0u, _vfxBudgetQ, _hordeLodBias,
               (unsigned long long)bow_v3_digest(_world));
        fflush(stdout);
        free(samples);
        return 0;
    }
    if (_cfg.demo_orrery) {
        if (!_cfg.has_cam && !_cfg.has_cam3) {
            const float px = 0.0f, pz = 12.0f;
            float ey = bow_terrain_height(px, pz) + 1.72f;
            float dx = VFX_ORRERY_CX - px, dz = VFX_ORRERY_CZ - pz;
            float horiz = sqrtf(dx * dx + dz * dz);
            float yaw = atan2f(dx, -dz);
            float pitch = atan2f(VFX_ORRERY_CY - ey, horiz);
            (void)bow_v3_set_pose(_world, px, pz, yaw, pitch);
        }
        uint32_t fi = 0u;
        BowFrame *fr = NULL;
        for (uint32_t i = 0; i < 40u; i++, fi++) {
            @autoreleasepool { (void)[self stepAndRenderHeadless:fi buttons:0u lookDx:0.0f outFrame:&fr]; }
        }
        (void)bow_v3_trigger_orrery_hit(_world, 1u);
        for (uint32_t i = 0; i < 24u; i++, fi++) {
            @autoreleasepool { (void)[self stepAndRenderHeadless:fi buttons:0u lookDx:0.0f outFrame:&fr]; }
        }
        if (fr) {
            printf("demo_orrery tier=%u shock_r=%.2f shock_str=%.2f alive=%u kills=%u score=%u\n",
                   fr->orrery_tier, fr->shock_r, fr->shock_str, fr->horde_alive, fr->kills, fr->score);
            fflush(stdout);
        }
        return _shotPath ? [self writeShot] : 0;
    }
    if (_cfg.demo_blast) {
        if (!_cfg.has_cam && !_cfg.has_cam3) {
            const float px = 0.0f, pz = 26.0f;
            const float tx = 0.0f, tz = -10.0f;
            float ey = bow_terrain_height(px, pz) + 1.72f;
            float ty = bow_terrain_height(tx, tz) + 0.8f;
            float dx = tx - px, dz = tz - pz;
            float horiz = sqrtf(dx * dx + dz * dz);
            float tof = horiz / 64.0f;
            float drop = 0.5f * 14.5f * tof * tof;
            float yaw = atan2f(dx, -dz);
            float pitch = atan2f((ty + drop) - ey, horiz);
            (void)bow_v3_set_pose(_world, px, pz, yaw, pitch);
        }
        uint32_t fi = 0u;
        BowFrame *fr = NULL;
        for (uint32_t i = 0; i < 45u; i++, fi++) {
            @autoreleasepool { (void)[self stepAndRenderHeadless:fi buttons:0u lookDx:0.0f outFrame:&fr]; }
        }
        (void)bow_v3_set_arrow_kind(_world, 1u); // Solar arrow (2)
        for (uint32_t i = 0; i < 80u; i++, fi++) {
            @autoreleasepool { (void)[self stepAndRenderHeadless:fi buttons:BTN_DRAW lookDx:0.0f outFrame:&fr]; }
        }
        uint32_t prevKills = fr ? fr->kills : 0u;
        @autoreleasepool { (void)[self stepAndRenderHeadless:fi++ buttons:0u lookDx:0.0f outFrame:&fr]; }
        for (uint32_t i = 0; i < 90u; i++, fi++) {
            @autoreleasepool { (void)[self stepAndRenderHeadless:fi buttons:0u lookDx:0.0f outFrame:&fr]; }
            if (fr && (fr->event_count > 0u || fr->kills > prevKills || fr->hit_timer > 0.01f)) { fi++; break; }
        }
        for (uint32_t i = 0; i < 15u; i++, fi++) {
            @autoreleasepool { (void)[self stepAndRenderHeadless:fi buttons:0u lookDx:0.0f outFrame:&fr]; }
        }
        if (fr) {
            printf("demo_blast arrow=%u alive=%u kills=%u combo=%u score=%u hit_kind=%u\n",
                   fr->arrow_kind, fr->horde_alive, fr->kills, fr->combo, fr->score, fr->hit_kind);
            fflush(stdout);
        }
        return _shotPath ? [self writeShot] : 0;
    }
    if (_cfg.demo_shoot) {
        float px = _cfg.has_cam ? _cfg.cam_x : 6.4f;
        float pz = _cfg.has_cam ? _cfg.cam_z : 18.2f;
        // Shot 1: fired from slightly left into the crimson ring so its shaft reads in 3/4 profile.
        [self aimAtTarget0FromX:px - 2.6f z:pz - 1.0f yawOffset:-0.042f withDrop:YES];
        for (uint32_t i = 0; i < 78u; i++) (void)[self stepSimOnly:BTN_DRAW slot:0u];
        for (uint32_t i = 0; i < 48u; i++) (void)[self stepSimOnly:0u slot:0u];
        // Shot 2: dead-center bullseye, capture ~0.11 s after impact (burst + hitmarker + nocked bow).
        [self aimAtTarget0FromX:px z:pz yawOffset:0.0f withDrop:YES];
        for (uint32_t i = 0; i < 82u; i++) (void)[self stepSimOnly:BTN_DRAW slot:0u];
        BowFrame *fr = [self stepSimOnly:0u slot:0u];
        for (uint32_t i = 0; i < 60u; i++) {
            fr = [self stepSimOnly:0u slot:0u];
            if (fr->event_count > 0u) break;
        }
        for (uint32_t i = 0; i < 14u; i++) fr = [self stepSimOnly:0u slot:0u];
        printf("demo_shoot score=%u last_hit=%u arrows=%u hit_timer=%.3f hit_kind=%u reload=%.2f\n",
               fr->score, fr->last_hit, fr->arrow_count, fr->hit_timer, fr->hit_kind, fr->reload);
        fflush(stdout);
        (void)[self renderHeadlessSlot:0u];
        return _shotPath ? [self writeShot] : 0;
    }
    if (_cfg.has_draw) {
        if (!_cfg.has_cam && !_cfg.has_cam3) [self aimAtTarget0FromX:5.8f z:19.2f yawOffset:0.0f withDrop:YES];
        BowFrame *fr = [self stepSimOnly:0u slot:0u];
        uint32_t extra = (_cfg.draw_hold >= 0.99f) ? 24u : 0u;
        for (uint32_t i = 0; i < 120u; i++) {
            if (fr->draw >= _cfg.draw_hold - 0.001f) {
                if (extra == 0u) break;
                extra--;
            }
            fr = [self stepSimOnly:BTN_DRAW slot:0u];
        }
        printf("draw_shot draw=%.3f aim=%.3f fov_deg=%.2f\n",
               fr->draw, fr->aim_blend, fr->fov_rad * (180.0f / BOW_PI));
        fflush(stdout);
        (void)[self renderHeadlessSlot:0u];
        return _shotPath ? [self writeShot] : 0;
    }
    uint32_t frames = _cfg.frames ? _cfg.frames : 8u;
    for (uint32_t i = 0; i < frames; i++) {
        @autoreleasepool { (void)[self stepHeadless:i walk:NO]; }
    }
    return _shotPath ? [self writeShot] : 0;
}

- (int32_t)runHeadless {
    int32_t rc = [self runHeadlessInner];
    [self shutdown];
    return rc;
}
@end

int32_t bow_mac_run(const BowConfig *cfg) {
    if (!cfg) return 1;
    @autoreleasepool {
        BowRunner *r = [[BowRunner alloc] initWithConfig:cfg];
        if (![r setup]) { fprintf(stderr, "bow: setup failed\n"); return 1; }
        BOOL headless = (cfg->headless || cfg->bench || cfg->demo_orrery || cfg->demo_blast ||
                         (cfg->bench_horde_csv && cfg->bench_horde_csv[0])) ? YES : NO;
        return headless ? [r runHeadless] : [r runWindowed];
    }
}
