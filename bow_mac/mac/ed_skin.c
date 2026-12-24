/*
 * bow Wave 8 — Zero-Failure Auto-Skin, EdWeldGraph + BVH4 & Live 3D Weight Paint
 *
 * Exclusively implements ed_rig.h §5 (ed_skin_*).
 * Pure C23 (-std=c23 -O3 -Wall -Wextra -Werror), zero 3-lane vector structs.
 *
 * Key guarantees:
 *   - NEVER fails ("Bone Heat Weighting: failed" is impossible): handles triangle
 *     soup, non-manifold edges, holes, isolated vertices, zero-length bones, and
 *     degenerate/zero capsule radii.
 *   - Positive inverse-edge-length Laplacian smoothing is strictly convex and
 *     monotone (cannot produce negative or NaN weights).
 *   - ed_skin_quantize_lod0 always produces top-4 uint8_t weights summing to
 *     EXACTLY 255, re-sorted descending AFTER largest-remainder distribution
 *     (required for fast_2bone in horde_render.metal).
 *   - Live 3D weight-paint brush raycasts onto the currently deformed mesh and
 *     uses an anti-oscillation posed_snap4 captured at mouseDown.
 */

#include "ed_rig.h"

#include <float.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

/* -------------------------------------------------------------------------- */
/* 1. Small Scalar / Vec4 Helpers (Zero 3-Lane Structs)                       */
/* -------------------------------------------------------------------------- */

static inline float sk_clampf(float v, float lo, float hi) {
    if (!isfinite(v)) return lo;
    return v < lo ? lo : (v > hi ? hi : v);
}

static inline float sk_maxf(float a, float b) { return a > b ? a : b; }
static inline float sk_minf(float a, float b) { return a < b ? a : b; }

static inline float sk_smoothstep01(float t) {
    float x = sk_clampf(t, 0.0f, 1.0f);
    return x * x * (3.0f - 2.0f * x);
}

static inline float sk_dot3(float ax, float ay, float az,
                            float bx, float by, float bz) {
    return ax * bx + ay * by + az * bz;
}

static inline float sk_dist2(float ax, float ay, float az,
                             float bx, float by, float bz) {
    float dx = ax - bx, dy = ay - by, dz = az - bz;
    return dx * dx + dy * dy + dz * dz;
}

static inline void sk_mat34_mul_pt(const EdMat34 *m,
                                   float x, float y, float z,
                                   float *ox, float *oy, float *oz) {
    const float *r = m->r;
    *ox = r[0] * x + r[1] * y + r[2]  * z + r[3];
    *oy = r[4] * x + r[5] * y + r[6]  * z + r[7];
    *oz = r[8] * x + r[9] * y + r[10] * z + r[11];
}

static inline void sk_mat34_mul_dir(const EdMat34 *m,
                                    float x, float y, float z,
                                    float *ox, float *oy, float *oz) {
    const float *r = m->r;
    *ox = r[0] * x + r[1] * y + r[2]  * z;
    *oy = r[4] * x + r[5] * y + r[6]  * z;
    *oz = r[8] * x + r[9] * y + r[10] * z;
}

/* Closest point on segment [a, b] to p; returns squared distance and u in [0,1]. */
static float sk_pt_seg_dist2(float px, float py, float pz,
                             float ax, float ay, float az,
                             float bx, float by, float bz,
                             float *out_u,
                             float *out_cx, float *out_cy, float *out_cz) {
    float abx = bx - ax, aby = by - ay, abz = bz - az;
    float len2 = abx * abx + aby * aby + abz * abz;
    float u = 0.0f;
    if (len2 > 1e-12f) {
        u = ((px - ax) * abx + (py - ay) * aby + (pz - az) * abz) / len2;
        u = sk_clampf(u, 0.0f, 1.0f);
    }
    float cx = ax + abx * u;
    float cy = ay + aby * u;
    float cz = az + abz * u;
    if (out_u) *out_u = u;
    if (out_cx) *out_cx = cx;
    if (out_cy) *out_cy = cy;
    if (out_cz) *out_cz = cz;
    return sk_dist2(px, py, pz, cx, cy, cz);
}

/* Möller-Trumbore ray-triangle intersection (double-sided). */
static bool sk_ray_tri(float rox, float roy, float roz,
                       float rdx, float rdy, float rdz,
                       float v0x, float v0y, float v0z,
                       float v1x, float v1y, float v1z,
                       float v2x, float v2y, float v2z,
                       float t_min, float t_max,
                       float *out_t) {
    float e1x = v1x - v0x, e1y = v1y - v0y, e1z = v1z - v0z;
    float e2x = v2x - v0x, e2y = v2y - v0y, e2z = v2z - v0z;
    float px = rdy * e2z - rdz * e2y;
    float py = rdz * e2x - rdx * e2z;
    float pz = rdx * e2y - rdy * e2x;
    float det = e1x * px + e1y * py + e1z * pz;
    if (fabsf(det) < 1e-10f) return false;
    float inv_det = 1.0f / det;
    float tx = rox - v0x, ty = roy - v0y, tz = roz - v0z;
    float u = (tx * px + ty * py + tz * pz) * inv_det;
    if (u < 0.0f || u > 1.0f) return false;
    float qx = ty * e1z - tz * e1y;
    float qy = tz * e1x - tx * e1z;
    float qz = tx * e1y - ty * e1x;
    float v = (rdx * qx + rdy * qy + rdz * qz) * inv_det;
    if (v < 0.0f || (u + v) > 1.0f) return false;
    float t = (e2x * qx + e2y * qy + e2z * qz) * inv_det;
    if (t < t_min || t > t_max) return false;
    if (out_t) *out_t = t;
    return true;
}

/* Ericson RTCD closest point on triangle (a, b, c) to p; outputs barycentrics (b0,b1,b2). */
static float sk_pt_tri_closest(float px, float py, float pz,
                               float ax, float ay, float az,
                               float bx, float by, float bz,
                               float cx, float cy, float cz,
                               float *out_b0, float *out_b1, float *out_b2) {
    float abx = bx - ax, aby = by - ay, abz = bz - az;
    float acx = cx - ax, acy = cy - ay, acz = cz - az;
    float apx = px - ax, apy = py - ay, apz = pz - az;

    float d1 = sk_dot3(abx, aby, abz, apx, apy, apz);
    float d2 = sk_dot3(acx, acy, acz, apx, apy, apz);
    if (d1 <= 0.0f && d2 <= 0.0f) {
        *out_b0 = 1.0f; *out_b1 = 0.0f; *out_b2 = 0.0f;
        return sk_dist2(px, py, pz, ax, ay, az);
    }

    float bpx = px - bx, bpy = py - by, bpz = pz - bz;
    float d3 = sk_dot3(abx, aby, abz, bpx, bpy, bpz);
    float d4 = sk_dot3(acx, acy, acz, bpx, bpy, bpz);
    if (d3 >= 0.0f && d4 <= d3) {
        *out_b0 = 0.0f; *out_b1 = 1.0f; *out_b2 = 0.0f;
        return sk_dist2(px, py, pz, bx, by, bz);
    }

    float vc = d1 * d4 - d3 * d2;
    if (vc <= 0.0f && d1 >= 0.0f && d3 <= 0.0f) {
        float denom = d1 - d3;
        float v = denom > 1e-12f ? (d1 / denom) : 0.0f;
        *out_b0 = 1.0f - v; *out_b1 = v; *out_b2 = 0.0f;
        return sk_dist2(px, py, pz, ax + v * abx, ay + v * aby, az + v * abz);
    }

    float cpx = px - cx, cpy = py - cy, cpz = pz - cz;
    float d5 = sk_dot3(abx, aby, abz, cpx, cpy, cpz);
    float d6 = sk_dot3(acx, acy, acz, cpx, cpy, cpz);
    if (d6 >= 0.0f && d5 <= d6) {
        *out_b0 = 0.0f; *out_b1 = 0.0f; *out_b2 = 1.0f;
        return sk_dist2(px, py, pz, cx, cy, cz);
    }

    float vb = d5 * d2 - d1 * d6;
    if (vb <= 0.0f && d2 >= 0.0f && d6 <= 0.0f) {
        float denom = d2 - d6;
        float w = denom > 1e-12f ? (d2 / denom) : 0.0f;
        *out_b0 = 1.0f - w; *out_b1 = 0.0f; *out_b2 = w;
        return sk_dist2(px, py, pz, ax + w * acx, ay + w * acy, az + w * acz);
    }

    float va = d3 * d6 - d5 * d4;
    if (va <= 0.0f && (d4 - d3) >= 0.0f && (d5 - d6) >= 0.0f) {
        float denom = (d4 - d3) + (d5 - d6);
        float w = denom > 1e-12f ? ((d4 - d3) / denom) : 0.0f;
        *out_b0 = 0.0f; *out_b1 = 1.0f - w; *out_b2 = w;
        return sk_dist2(px, py, pz, bx + w * (cx - bx), by + w * (cy - by), bz + w * (cz - bz));
    }

    float sum = va + vb + vc;
    if (sum <= 1e-18f) {
        *out_b0 = 1.0f; *out_b1 = 0.0f; *out_b2 = 0.0f;
        return sk_dist2(px, py, pz, ax, ay, az);
    }
    float inv = 1.0f / sum;
    float v = vb * inv;
    float w = vc * inv;
    *out_b0 = 1.0f - v - w;
    *out_b1 = v;
    *out_b2 = w;
    return sk_dist2(px, py, pz,
                    ax + abx * v + acx * w,
                    ay + aby * v + acy * w,
                    az + abz * v + acz * w);
}

/* -------------------------------------------------------------------------- */
/* 2. Compact 4-Wide BVH (BVH4) over LOD0 Bind-Pose Triangles                 */
/* -------------------------------------------------------------------------- */

typedef struct ED_ALIGN16 SkBvh4Node { /* 128 B */
    float    minx[4], miny[4], minz[4];
    float    maxx[4], maxy[4], maxz[4];
    uint32_t child[4]; /* node index if count==0, else first tri_idx; UINT32_MAX = empty */
    uint32_t count[4]; /* 0 = internal node, >0 = leaf tri count */
} SkBvh4Node;

typedef struct SkBvh4 {
    SkBvh4Node *nodes;
    uint32_t    node_count;
    uint32_t    node_cap;
    uint32_t   *tri_idx;   /* [tri_count] */
    uint32_t   *tri_w;     /* [tri_count * 4] (w0, w1, w2, 0) */
    float      *tri_c4;    /* [tri_count * 4] centroids (used during build only, freed after) */
    uint32_t    tri_count;
} SkBvh4;

static void sk_bvh4_range_bounds(const SkBvh4 *b, const float *pos4,
                                 uint32_t start, uint32_t cnt,
                                 float bmin[4], float bmax[4]) {
    bmin[0] = bmin[1] = bmin[2] = FLT_MAX;
    bmax[0] = bmax[1] = bmax[2] = -FLT_MAX;
    bmin[3] = bmax[3] = 0.0f;
    for (uint32_t i = 0; i < cnt; ++i) {
        uint32_t t = b->tri_idx[start + i];
        const uint32_t *tw = &b->tri_w[t * 4u];
        for (uint32_t k = 0; k < 3u; ++k) {
            const float *p = &pos4[tw[k] * 4u];
            if (p[0] < bmin[0]) bmin[0] = p[0];
            if (p[1] < bmin[1]) bmin[1] = p[1];
            if (p[2] < bmin[2]) bmin[2] = p[2];
            if (p[0] > bmax[0]) bmax[0] = p[0];
            if (p[1] > bmax[1]) bmax[1] = p[1];
            if (p[2] > bmax[2]) bmax[2] = p[2];
        }
    }
}

static uint32_t sk_bvh4_split_range(SkBvh4 *b, uint32_t start, uint32_t cnt) {
    if (cnt <= 1u) return start + cnt;
    float cmin[4] = { FLT_MAX, FLT_MAX, FLT_MAX, 0.0f };
    float cmax[4] = { -FLT_MAX, -FLT_MAX, -FLT_MAX, 0.0f };
    for (uint32_t i = 0; i < cnt; ++i) {
        const float *c = &b->tri_c4[b->tri_idx[start + i] * 4u];
        for (int a = 0; a < 3; ++a) {
            if (c[a] < cmin[a]) cmin[a] = c[a];
            if (c[a] > cmax[a]) cmax[a] = c[a];
        }
    }
    float ex = cmax[0] - cmin[0];
    float ey = cmax[1] - cmin[1];
    float ez = cmax[2] - cmin[2];
    int axis = (ex >= ey && ex >= ez) ? 0 : ((ey >= ez) ? 1 : 2);
    float ext = (axis == 0) ? ex : ((axis == 1) ? ey : ez);
    if (ext <= 1e-7f) return start + (cnt >> 1u);

    float mid = 0.5f * (cmin[axis] + cmax[axis]);
    uint32_t i = start;
    uint32_t j = start + cnt - 1u;
    while (i <= j) {
        float v = b->tri_c4[b->tri_idx[i] * 4u + (uint32_t)axis];
        if (v < mid) {
            ++i;
        } else {
            uint32_t tmp = b->tri_idx[i];
            b->tri_idx[i] = b->tri_idx[j];
            b->tri_idx[j] = tmp;
            if (j == 0u) break;
            --j;
        }
    }
    if (i == start || i >= start + cnt) {
        return start + (cnt >> 1u);
    }
    return i;
}

static uint32_t sk_bvh4_alloc_node(SkBvh4 *b) {
    if (b->node_count >= b->node_cap) {
        uint32_t ncap = b->node_cap ? (b->node_cap * 2u) : 64u;
        SkBvh4Node *nn = (SkBvh4Node *)realloc(b->nodes, (size_t)ncap * sizeof(SkBvh4Node));
        if (!nn) return UINT32_MAX;
        b->nodes = nn;
        b->node_cap = ncap;
    }
    uint32_t idx = b->node_count++;
    SkBvh4Node *n = &b->nodes[idx];
    for (int c = 0; c < 4; ++c) {
        n->minx[c] = n->miny[c] = n->minz[c] = FLT_MAX;
        n->maxx[c] = n->maxy[c] = n->maxz[c] = -FLT_MAX;
        n->child[c] = UINT32_MAX;
        n->count[c] = 0u;
    }
    return idx;
}

static uint32_t sk_bvh4_build_rec(SkBvh4 *b, const float *pos4,
                                  uint32_t start, uint32_t cnt, int depth) {
    uint32_t nidx = sk_bvh4_alloc_node(b);
    if (nidx == UINT32_MAX) return UINT32_MAX;

    uint32_t r_start[4] = { start, 0, 0, 0 };
    uint32_t r_cnt[4]   = { cnt, 0, 0, 0 };
    int slots = 1;

    /* Collapse up to 2 binary splits into 4 children. */
    if (cnt > 4u && depth < 24) {
        uint32_t m = sk_bvh4_split_range(b, start, cnt);
        r_start[0] = start; r_cnt[0] = m - start;
        r_start[1] = m;     r_cnt[1] = (start + cnt) - m;
        slots = 2;
        for (int s = 0; s < 2 && slots < 4; ++s) {
            /* Split largest slot with > 4 tris. */
            int best = -1;
            uint32_t best_c = 4u;
            for (int k = 0; k < slots; ++k) {
                if (r_cnt[k] > best_c) { best_c = r_cnt[k]; best = k; }
            }
            if (best < 0) break;
            uint32_t bs = r_start[best], bc = r_cnt[best];
            uint32_t bm = sk_bvh4_split_range(b, bs, bc);
            r_start[best] = bs;  r_cnt[best] = bm - bs;
            r_start[slots] = bm; r_cnt[slots] = (bs + bc) - bm;
            ++slots;
        }
    }

    for (int c = 0; c < slots; ++c) {
        if (r_cnt[c] == 0u) continue;
        float bmin[4], bmax[4];
        sk_bvh4_range_bounds(b, pos4, r_start[c], r_cnt[c], bmin, bmax);
        uint32_t ch = UINT32_MAX;
        uint32_t cc = 0u;
        if (r_cnt[c] <= 4u || depth >= 24) {
            ch = r_start[c];
            cc = r_cnt[c];
        } else {
            ch = sk_bvh4_build_rec(b, pos4, r_start[c], r_cnt[c], depth + 1);
            if (ch == UINT32_MAX) {
                ch = r_start[c];
                cc = r_cnt[c];
            }
        }
        /* Re-fetch pointer after potential realloc in recursive call. */
        SkBvh4Node *n = &b->nodes[nidx];
        n->minx[c] = bmin[0]; n->miny[c] = bmin[1]; n->minz[c] = bmin[2];
        n->maxx[c] = bmax[0]; n->maxy[c] = bmax[1]; n->maxz[c] = bmax[2];
        n->child[c] = ch;
        n->count[c] = cc;
    }
    return nidx;
}

static void sk_bvh4_free(SkBvh4 *b) {
    if (!b) return;
    free(b->nodes);
    free(b->tri_idx);
    free(b->tri_w);
    free(b->tri_c4);
    free(b);
}

static SkBvh4 *sk_bvh4_build(const EdLodMesh *m, const uint32_t *v_to_w, const float *pos4) {
    if (!m || !m->indices || m->index_count < 3u) return NULL;
    uint32_t raw_tris = m->index_count / 3u;
    SkBvh4 *b = (SkBvh4 *)calloc(1, sizeof(SkBvh4));
    if (!b) return NULL;
    b->tri_w   = (uint32_t *)malloc((size_t)raw_tris * 4u * sizeof(uint32_t));
    b->tri_idx = (uint32_t *)malloc((size_t)raw_tris * sizeof(uint32_t));
    b->tri_c4  = (float *)malloc((size_t)raw_tris * 4u * sizeof(float));
    if (!b->tri_w || !b->tri_idx || !b->tri_c4) {
        sk_bvh4_free(b);
        return NULL;
    }
    uint32_t tc = 0u;
    for (uint32_t t = 0; t < raw_tris; ++t) {
        uint32_t i0 = m->indices[t * 3u + 0u];
        uint32_t i1 = m->indices[t * 3u + 1u];
        uint32_t i2 = m->indices[t * 3u + 2u];
        if (i0 >= m->vert_count || i1 >= m->vert_count || i2 >= m->vert_count) continue;
        uint32_t w0 = v_to_w[i0], w1 = v_to_w[i1], w2 = v_to_w[i2];
        if (w0 == w1 || w1 == w2 || w2 == w0) continue;
        b->tri_w[tc * 4u + 0u] = w0;
        b->tri_w[tc * 4u + 1u] = w1;
        b->tri_w[tc * 4u + 2u] = w2;
        b->tri_w[tc * 4u + 3u] = 0u;
        const float *p0 = &pos4[w0 * 4u];
        const float *p1 = &pos4[w1 * 4u];
        const float *p2 = &pos4[w2 * 4u];
        b->tri_c4[tc * 4u + 0u] = (p0[0] + p1[0] + p2[0]) * (1.0f / 3.0f);
        b->tri_c4[tc * 4u + 1u] = (p0[1] + p1[1] + p2[1]) * (1.0f / 3.0f);
        b->tri_c4[tc * 4u + 2u] = (p0[2] + p1[2] + p2[2]) * (1.0f / 3.0f);
        b->tri_c4[tc * 4u + 3u] = 0.0f;
        b->tri_idx[tc] = tc;
        ++tc;
    }
    if (tc == 0u) {
        sk_bvh4_free(b);
        return NULL;
    }
    b->tri_count = tc;
    b->node_cap = (tc / 2u) + 16u;
    b->nodes = (SkBvh4Node *)malloc((size_t)b->node_cap * sizeof(SkBvh4Node));
    if (!b->nodes || sk_bvh4_build_rec(b, pos4, 0u, tc, 0) == UINT32_MAX) {
        sk_bvh4_free(b);
        return NULL;
    }
    free(b->tri_c4);
    b->tri_c4 = NULL;
    return b;
}

static bool sk_bvh4_ray_any(const SkBvh4 *b, const float *pos4,
                            float rox, float roy, float roz,
                            float rdx, float rdy, float rdz,
                            float t_min, float t_max, uint32_t ignore_wid) {
    if (!b || b->node_count == 0u) return false;
    float invx = fabsf(rdx) > 1e-12f ? (1.0f / rdx) : (rdx >= 0.0f ? 1e12f : -1e12f);
    float invy = fabsf(rdy) > 1e-12f ? (1.0f / rdy) : (rdy >= 0.0f ? 1e12f : -1e12f);
    float invz = fabsf(rdz) > 1e-12f ? (1.0f / rdz) : (rdz >= 0.0f ? 1e12f : -1e12f);

    uint32_t stack[96];
    int sp = 0;
    stack[sp++] = 0u;
    while (sp > 0) {
        const SkBvh4Node *n = &b->nodes[stack[--sp]];
        for (int c = 0; c < 4; ++c) {
            uint32_t ch = n->child[c];
            if (ch == UINT32_MAX) continue;
            float tx0 = (n->minx[c] - rox) * invx;
            float tx1 = (n->maxx[c] - rox) * invx;
            float tlo = sk_maxf(t_min, sk_minf(tx0, tx1));
            float thi = sk_minf(t_max, sk_maxf(tx0, tx1));
            float ty0 = (n->miny[c] - roy) * invy;
            float ty1 = (n->maxy[c] - roy) * invy;
            tlo = sk_maxf(tlo, sk_minf(ty0, ty1));
            thi = sk_minf(thi, sk_maxf(ty0, ty1));
            float tz0 = (n->minz[c] - roz) * invz;
            float tz1 = (n->maxz[c] - roz) * invz;
            tlo = sk_maxf(tlo, sk_minf(tz0, tz1));
            thi = sk_minf(thi, sk_maxf(tz0, tz1));
            if (tlo > thi) continue;

            uint32_t cnt = n->count[c];
            if (cnt == 0u) {
                if (sp < 96) stack[sp++] = ch;
            } else {
                for (uint32_t i = 0; i < cnt; ++i) {
                    uint32_t t = b->tri_idx[ch + i];
                    const uint32_t *tw = &b->tri_w[t * 4u];
                    if (tw[0] == ignore_wid || tw[1] == ignore_wid || tw[2] == ignore_wid) {
                        continue;
                    }
                    const float *p0 = &pos4[tw[0] * 4u];
                    const float *p1 = &pos4[tw[1] * 4u];
                    const float *p2 = &pos4[tw[2] * 4u];
                    if (sk_ray_tri(rox, roy, roz, rdx, rdy, rdz,
                                   p0[0], p0[1], p0[2],
                                   p1[0], p1[1], p1[2],
                                   p2[0], p2[1], p2[2],
                                   t_min, t_max, NULL)) {
                        return true;
                    }
                }
            }
        }
    }
    return false;
}

static inline float sk_pt_aabb_dist2(float px, float py, float pz,
                                     float mnx, float mny, float mnz,
                                     float mxx, float mxy, float mxz) {
    float dx = (px < mnx) ? (mnx - px) : ((px > mxx) ? (px - mxx) : 0.0f);
    float dy = (py < mny) ? (mny - py) : ((py > mxy) ? (py - mxy) : 0.0f);
    float dz = (pz < mnz) ? (mnz - pz) : ((pz > mxz) ? (pz - mxz) : 0.0f);
    return dx * dx + dy * dy + dz * dz;
}

static bool sk_bvh4_closest_tri(const SkBvh4 *b, const float *pos4,
                                float px, float py, float pz,
                                uint32_t out_w[4], float out_bary[4]) {
    if (!b || b->node_count == 0u) return false;
    float best_d2 = FLT_MAX;
    bool found = false;

    uint32_t stack[96];
    float    sdist[96];
    int sp = 0;
    stack[sp] = 0u;
    sdist[sp] = 0.0f;
    ++sp;

    while (sp > 0) {
        --sp;
        if (sdist[sp] >= best_d2) continue;
        const SkBvh4Node *n = &b->nodes[stack[sp]];
        /* Sort up to 4 children nearest-last so nearest is popped first. */
        int order[4];
        float cd2[4];
        int oc = 0;
        for (int c = 0; c < 4; ++c) {
            if (n->child[c] == UINT32_MAX) continue;
            float d2 = sk_pt_aabb_dist2(px, py, pz,
                                        n->minx[c], n->miny[c], n->minz[c],
                                        n->maxx[c], n->maxy[c], n->maxz[c]);
            if (d2 < best_d2) {
                order[oc] = c;
                cd2[oc] = d2;
                ++oc;
            }
        }
        for (int i = 1; i < oc; ++i) {
            int oi = order[i];
            float di = cd2[i];
            int j = i - 1;
            while (j >= 0 && cd2[j] < di) {
                order[j + 1] = order[j];
                cd2[j + 1] = cd2[j];
                --j;
            }
            order[j + 1] = oi;
            cd2[j + 1] = di;
        }
        for (int i = 0; i < oc; ++i) {
            int c = order[i];
            if (cd2[i] >= best_d2) continue;
            uint32_t ch = n->child[c];
            uint32_t cnt = n->count[c];
            if (cnt == 0u) {
                if (sp < 96) {
                    stack[sp] = ch;
                    sdist[sp] = cd2[i];
                    ++sp;
                }
            } else {
                for (uint32_t k = 0; k < cnt; ++k) {
                    uint32_t t = b->tri_idx[ch + k];
                    const uint32_t *tw = &b->tri_w[t * 4u];
                    const float *p0 = &pos4[tw[0] * 4u];
                    const float *p1 = &pos4[tw[1] * 4u];
                    const float *p2 = &pos4[tw[2] * 4u];
                    float b0, b1, b2;
                    float d2 = sk_pt_tri_closest(px, py, pz,
                                                 p0[0], p0[1], p0[2],
                                                 p1[0], p1[1], p1[2],
                                                 p2[0], p2[1], p2[2],
                                                 &b0, &b1, &b2);
                    if (d2 < best_d2) {
                        best_d2 = d2;
                        out_w[0] = tw[0]; out_w[1] = tw[1]; out_w[2] = tw[2]; out_w[3] = 0u;
                        out_bary[0] = b0; out_bary[1] = b1; out_bary[2] = b2; out_bary[3] = 0.0f;
                        found = true;
                    }
                }
            }
        }
    }
    return found;
}

/* -------------------------------------------------------------------------- */
/* 3. Top-4 Quantizer (Exact sum == 255, Re-Sorted Descending After Remainder)*/
/* -------------------------------------------------------------------------- */

static float sk_quantize_vec(const float *wf, uint32_t bone_count,
                             uint8_t out_j[4], uint8_t out_w[4]) {
    uint32_t bc = bone_count > ED_MAX_BONES ? ED_MAX_BONES : bone_count;
    if (bc == 0u) {
        out_j[0] = out_j[1] = out_j[2] = out_j[3] = 0u;
        out_w[0] = 255u; out_w[1] = out_w[2] = out_w[3] = 0u;
        return 0.0f;
    }

    float    top_w[4] = { 0.0f, 0.0f, 0.0f, 0.0f };
    uint32_t top_j[4] = { 0u, 0u, 0u, 0u };
    float    total = 0.0f;

    for (uint32_t b = 0; b < bc; ++b) {
        float w = wf[b];
        if (!isfinite(w) || w <= 0.0f) continue;
        total += w;
        if (w > top_w[3]) {
            top_w[3] = w;
            top_j[3] = b;
            for (int k = 3; k > 0 && top_w[k] > top_w[k - 1]; --k) {
                float tw = top_w[k]; top_w[k] = top_w[k - 1]; top_w[k - 1] = tw;
                uint32_t tj = top_j[k]; top_j[k] = top_j[k - 1]; top_j[k - 1] = tj;
            }
        }
    }

    float top_sum = top_w[0] + top_w[1] + top_w[2] + top_w[3];
    if (top_sum <= 1e-12f || total <= 1e-12f) {
        out_j[0] = out_j[1] = out_j[2] = out_j[3] = 0u;
        out_w[0] = 255u; out_w[1] = out_w[2] = out_w[3] = 0u;
        return 0.0f;
    }

    float dropped = sk_clampf((total - top_sum) / total, 0.0f, 1.0f);

    float    frac[4] = { 0.0f, 0.0f, 0.0f, 0.0f };
    uint32_t qw[4]   = { 0u, 0u, 0u, 0u };
    uint32_t qsum    = 0u;
    int      active  = 0;
    float    scale   = 255.0f / top_sum;

    for (int k = 0; k < 4; ++k) {
        if (top_w[k] > 0.0f) {
            float exact = top_w[k] * scale;
            float fl = floorf(exact);
            uint32_t u = (uint32_t)sk_clampf(fl, 0.0f, 255.0f);
            qw[k] = u;
            frac[k] = exact - fl;
            qsum += u;
            ++active;
        }
    }

    /* Largest-remainder (Hamilton) distribution so sum == 255 strictly. */
    while (qsum < 255u && active > 0) {
        int best = 0;
        float best_f = -1.0f;
        for (int k = 0; k < 4; ++k) {
            if (top_w[k] > 0.0f && frac[k] > best_f) {
                best_f = frac[k];
                best = k;
            }
        }
        qw[best] += 1u;
        frac[best] = -2.0f; /* give at most +1 before wrapping */
        ++qsum;
        if (best_f < -1.0f) {
            /* Guard if all slots already got +1 due to rounding. */
            qw[0] += (255u - qsum);
            qsum = 255u;
        }
    }
    while (qsum > 255u) {
        int best = 0;
        for (int k = 3; k >= 0; --k) {
            if (qw[k] > 0u) { best = k; break; }
        }
        qw[best] -= 1u;
        --qsum;
    }

    /* Re-sort descending by quantized u8 weight (tie-break: smaller joint). */
    for (int i = 1; i < 4; ++i) {
        uint32_t wi = qw[i], ji = top_j[i];
        int j = i - 1;
        while (j >= 0 && (qw[j] < wi || (qw[j] == wi && top_j[j] > ji))) {
            qw[j + 1] = qw[j];
            top_j[j + 1] = top_j[j];
            --j;
        }
        qw[j + 1] = wi;
        top_j[j + 1] = ji;
    }

    for (int k = 0; k < 4; ++k) {
        out_w[k] = (uint8_t)qw[k];
        out_j[k] = (qw[k] > 0u) ? (uint8_t)top_j[k] : 0u;
    }
    return dropped;
}

static void sk_normalize_row(float *row, const EdRig *r, bool respect_locked) {
    uint32_t bc = r->bone_count > ED_MAX_BONES ? ED_MAX_BONES : r->bone_count;
    if (bc == 0u) return;

    float locked_sum = 0.0f;
    float free_sum = 0.0f;
    int   first_free = -1;
    for (uint32_t b = 0; b < bc; ++b) {
        float w = row[b];
        if (!isfinite(w) || w < 0.0f) { w = 0.0f; row[b] = 0.0f; }
        if (respect_locked && (r->bones[b].flags & ED_BF_LOCKED)) {
            locked_sum += w;
        } else {
            free_sum += w;
            if (first_free < 0) first_free = (int)b;
        }
    }
    for (uint32_t b = bc; b < ED_MAX_BONES; ++b) row[b] = 0.0f;

    if (respect_locked && locked_sum >= 1.0f) {
        float inv = 1.0f / locked_sum;
        for (uint32_t b = 0; b < bc; ++b) {
            row[b] = (r->bones[b].flags & ED_BF_LOCKED) ? (row[b] * inv) : 0.0f;
        }
        return;
    }

    float rem = respect_locked ? (1.0f - locked_sum) : 1.0f;
    if (free_sum > 1e-12f) {
        float s = rem / free_sum;
        for (uint32_t b = 0; b < bc; ++b) {
            if (!(respect_locked && (r->bones[b].flags & ED_BF_LOCKED))) {
                row[b] *= s;
            }
        }
    } else if (first_free >= 0) {
        row[first_free] = rem;
    } else if (locked_sum > 1e-12f) {
        float inv = 1.0f / locked_sum;
        for (uint32_t b = 0; b < bc; ++b) row[b] *= inv;
    } else {
        row[0] = 1.0f;
    }
}

/* -------------------------------------------------------------------------- */
/* 4. EdWeldGraph Builder & Destructor                                        */
/* -------------------------------------------------------------------------- */

static inline uint32_t sk_hash_cell(int32_t ix, int32_t iy, int32_t iz) {
    uint32_t h = (uint32_t)ix * 73856093u
               ^ (uint32_t)iy * 19349663u
               ^ (uint32_t)iz * 83492791u;
    return h;
}

typedef struct SkEdge {
    uint32_t a, b;
} SkEdge;

static int sk_edge_cmp(const void *pa, const void *pb) {
    const SkEdge *ea = (const SkEdge *)pa;
    const SkEdge *eb = (const SkEdge *)pb;
    if (ea->a != eb->a) return (ea->a < eb->a) ? -1 : 1;
    if (ea->b != eb->b) return (ea->b < eb->b) ? -1 : 1;
    return 0;
}

void ed_skin_free_weld(EdWeldGraph *w) {
    if (!w) return;
    sk_bvh4_free((SkBvh4 *)w->bvh);
    free(w->v_to_w);
    free(w->pos4);
    free(w->adj_off);
    free(w->adj_nbr);
    free(w->adj_len);
    free(w->island_id);
    free(w->part_id);
    free(w);
}

bool ed_skin_build_weld(EdRig *r) {
    if (!r || !r->lods) return false;
    const EdLodMesh *m = &r->lods[0];
    if (!m->verts || m->vert_count == 0u) return false;

    if (r->weld) {
        ed_skin_free_weld(r->weld);
        r->weld = NULL;
    }
    free(r->weights_f32); r->weights_f32 = NULL;
    free(r->dropped_w);   r->dropped_w   = NULL;

    const uint32_t vc = m->vert_count;
    EdWeldGraph *w = (EdWeldGraph *)calloc(1, sizeof(EdWeldGraph));
    if (!w) return false;
    w->v_count = vc;
    w->v_to_w  = (uint32_t *)malloc((size_t)vc * sizeof(uint32_t));
    w->pos4    = (float *)malloc((size_t)vc * 4u * sizeof(float));
    if (!w->v_to_w || !w->pos4) {
        ed_skin_free_weld(w);
        return false;
    }

    /* Spatial hash for position welding (eps = 1e-4 m, 27-neighbor exact check). */
    const float eps = 1e-4f;
    const float inv_eps = 1.0f / eps;
    const float eps2 = eps * eps;
    uint32_t hcap = 16u;
    while (hcap < vc * 2u) hcap <<= 1u;
    uint32_t hmask = hcap - 1u;
    uint32_t *head = (uint32_t *)malloc((size_t)hcap * sizeof(uint32_t));
    uint32_t *next = (uint32_t *)malloc((size_t)vc * sizeof(uint32_t));
    if (!head || !next) {
        free(head); free(next);
        ed_skin_free_weld(w);
        return false;
    }
    for (uint32_t i = 0; i < hcap; ++i) head[i] = UINT32_MAX;

    uint32_t wc = 0u;
    for (uint32_t v = 0; v < vc; ++v) {
        float px = isfinite(m->verts[v].pos_ao[0]) ? m->verts[v].pos_ao[0] : 0.0f;
        float py = isfinite(m->verts[v].pos_ao[1]) ? m->verts[v].pos_ao[1] : 0.0f;
        float pz = isfinite(m->verts[v].pos_ao[2]) ? m->verts[v].pos_ao[2] : 0.0f;
        int32_t cx = (int32_t)floorf(sk_clampf(px * inv_eps, -1e8f, 1e8f));
        int32_t cy = (int32_t)floorf(sk_clampf(py * inv_eps, -1e8f, 1e8f));
        int32_t cz = (int32_t)floorf(sk_clampf(pz * inv_eps, -1e8f, 1e8f));

        uint32_t found = UINT32_MAX;
        for (int32_t dz = -1; dz <= 1 && found == UINT32_MAX; ++dz) {
            for (int32_t dy = -1; dy <= 1 && found == UINT32_MAX; ++dy) {
                for (int32_t dx = -1; dx <= 1; ++dx) {
                    uint32_t slot = sk_hash_cell(cx + dx, cy + dy, cz + dz) & hmask;
                    for (uint32_t cur = head[slot]; cur != UINT32_MAX; cur = next[cur]) {
                        const float *qp = &w->pos4[cur * 4u];
                        if (sk_dist2(px, py, pz, qp[0], qp[1], qp[2]) <= eps2) {
                            found = cur;
                            break;
                        }
                    }
                    if (found != UINT32_MAX) break;
                }
            }
        }
        if (found == UINT32_MAX) {
            found = wc++;
            w->pos4[found * 4u + 0u] = px;
            w->pos4[found * 4u + 1u] = py;
            w->pos4[found * 4u + 2u] = pz;
            w->pos4[found * 4u + 3u] = 1.0f;
            uint32_t slot = sk_hash_cell(cx, cy, cz) & hmask;
            next[found] = head[slot];
            head[slot] = found;
        }
        w->v_to_w[v] = found;
    }
    free(head);
    free(next);
    w->w_count = wc;

    /* Shrink pos4 to exact w_count. */
    float *p_shr = (float *)realloc(w->pos4, (size_t)wc * 4u * sizeof(float));
    if (p_shr) w->pos4 = p_shr;

    /* Build deduplicated CSR adjacency from LOD0 triangles. */
    w->adj_off = (uint32_t *)calloc((size_t)wc + 1u, sizeof(uint32_t));
    w->island_id = (uint32_t *)malloc((size_t)wc * sizeof(uint32_t));
    w->part_id = (uint8_t *)calloc((size_t)wc, sizeof(uint8_t));
    if (!w->adj_off || !w->island_id || !w->part_id) {
        ed_skin_free_weld(w);
        return false;
    }

    uint32_t tri_cnt = (m->indices && m->index_count >= 3u) ? (m->index_count / 3u) : 0u;
    if (tri_cnt > 0u) {
        SkEdge *edges = (SkEdge *)malloc((size_t)tri_cnt * 6u * sizeof(SkEdge));
        if (!edges) {
            ed_skin_free_weld(w);
            return false;
        }
        uint32_t ec = 0u;
        for (uint32_t t = 0; t < tri_cnt; ++t) {
            uint32_t i0 = m->indices[t * 3u + 0u];
            uint32_t i1 = m->indices[t * 3u + 1u];
            uint32_t i2 = m->indices[t * 3u + 2u];
            if (i0 >= vc || i1 >= vc || i2 >= vc) continue;
            uint32_t wa = w->v_to_w[i0], wb = w->v_to_w[i1], wd = w->v_to_w[i2];
            if (wa != wb) { edges[ec++] = (SkEdge){wa, wb}; edges[ec++] = (SkEdge){wb, wa}; }
            if (wb != wd) { edges[ec++] = (SkEdge){wb, wd}; edges[ec++] = (SkEdge){wd, wb}; }
            if (wd != wa) { edges[ec++] = (SkEdge){wd, wa}; edges[ec++] = (SkEdge){wa, wd}; }
        }
        if (ec > 0u) {
            qsort(edges, ec, sizeof(SkEdge), sk_edge_cmp);
            uint32_t uc = 1u;
            for (uint32_t i = 1u; i < ec; ++i) {
                if (edges[i].a != edges[uc - 1u].a || edges[i].b != edges[uc - 1u].b) {
                    edges[uc++] = edges[i];
                }
            }
            w->adj_nbr = (uint32_t *)malloc((size_t)uc * sizeof(uint32_t));
            w->adj_len = (float *)malloc((size_t)uc * sizeof(float));
            if (!w->adj_nbr || !w->adj_len) {
                free(edges);
                ed_skin_free_weld(w);
                return false;
            }
            for (uint32_t i = 0; i < uc; ++i) {
                w->adj_off[edges[i].a + 1u] += 1u;
                w->adj_nbr[i] = edges[i].b;
                const float *pa = &w->pos4[edges[i].a * 4u];
                const float *pb = &w->pos4[edges[i].b * 4u];
                float len = sqrtf(sk_dist2(pa[0], pa[1], pa[2], pb[0], pb[1], pb[2]));
                w->adj_len[i] = (isfinite(len) && len > 1e-5f) ? len : 1e-5f;
            }
            for (uint32_t i = 0; i < wc; ++i) {
                w->adj_off[i + 1u] += w->adj_off[i];
            }
        }
        free(edges);
    }

    /* Connected-component BFS for island_id. */
    for (uint32_t i = 0; i < wc; ++i) w->island_id[i] = UINT32_MAX;
    uint32_t *queue = (uint32_t *)malloc((size_t)wc * sizeof(uint32_t));
    if (!queue) {
        ed_skin_free_weld(w);
        return false;
    }
    uint32_t isl = 0u;
    for (uint32_t i = 0; i < wc; ++i) {
        if (w->island_id[i] != UINT32_MAX) continue;
        uint32_t qh = 0u, qt = 0u;
        w->island_id[i] = isl;
        queue[qt++] = i;
        while (qh < qt) {
            uint32_t u = queue[qh++];
            for (uint32_t e = w->adj_off[u]; e < w->adj_off[u + 1u]; ++e) {
                uint32_t nb = w->adj_nbr[e];
                if (w->island_id[nb] == UINT32_MAX) {
                    w->island_id[nb] = isl;
                    queue[qt++] = nb;
                }
            }
        }
        ++isl;
    }
    free(queue);
    w->island_count = isl;

    /* Dominant part_id (first/most frequent among 0..7, fallback raw meta[1]). */
    uint16_t *part_hist = (uint16_t *)calloc((size_t)wc * 8u, sizeof(uint16_t));
    for (uint32_t v = 0; v < vc; ++v) {
        uint32_t wid = w->v_to_w[v];
        uint8_t pid = m->verts[v].meta[1];
        if (part_hist && pid < 8u) {
            part_hist[wid * 8u + pid] += 1u;
        } else {
            w->part_id[wid] = pid;
        }
    }
    if (part_hist) {
        for (uint32_t i = 0; i < wc; ++i) {
            uint16_t best_c = 0u;
            uint8_t best_p = w->part_id[i];
            for (uint8_t p = 0; p < 8u; ++p) {
                if (part_hist[i * 8u + p] > best_c) {
                    best_c = part_hist[i * 8u + p];
                    best_p = p;
                }
            }
            w->part_id[i] = best_p;
        }
        free(part_hist);
    }

    /* Build BVH4 over LOD0 bind-pose triangles. */
    w->bvh = sk_bvh4_build(m, w->v_to_w, w->pos4);

    /* Allocate & seed dense authoring weights from existing LOD0 u8[4]. */
    float *wf = (float *)calloc((size_t)wc * ED_MAX_BONES, sizeof(float));
    float *dw = (float *)calloc((size_t)wc, sizeof(float));
    if (!wf || !dw) {
        free(wf); free(dw);
        ed_skin_free_weld(w);
        return false;
    }
    uint32_t bc = r->bone_count > ED_MAX_BONES ? ED_MAX_BONES : r->bone_count;
    for (uint32_t v = 0; v < vc; ++v) {
        uint32_t wid = w->v_to_w[v];
        const EdLodVert *lv = &m->verts[v];
        for (int k = 0; k < 4; ++k) {
            if (lv->weights[k] == 0u) continue;
            uint32_t j = lv->joints[k];
            if (j < bc) {
                wf[wid * ED_MAX_BONES + j] += (float)lv->weights[k] * (1.0f / 255.0f);
            }
        }
    }
    for (uint32_t i = 0; i < wc; ++i) {
        sk_normalize_row(&wf[i * ED_MAX_BONES], r, false);
    }

    r->weld = w;
    r->weights_f32 = wf;
    r->dropped_w = dw;
    return true;
}

/* -------------------------------------------------------------------------- */
/* 5. Bounded Geodesic Dijkstra Min-Heap (for Auto-Skin)                      */
/* -------------------------------------------------------------------------- */

typedef struct SkHeapItem {
    float    d;
    uint32_t v;
} SkHeapItem;

static inline void sk_heap_push(SkHeapItem *h, uint32_t *sz, float d, uint32_t v) {
    uint32_t i = (*sz)++;
    while (i > 0u) {
        uint32_t p = (i - 1u) >> 1u;
        if (h[p].d <= d) break;
        h[i] = h[p];
        i = p;
    }
    h[i].d = d;
    h[i].v = v;
}

static inline SkHeapItem sk_heap_pop(SkHeapItem *h, uint32_t *sz) {
    SkHeapItem top = h[0];
    uint32_t n = --(*sz);
    if (n > 0u) {
        SkHeapItem last = h[n];
        uint32_t i = 0u;
        for (;;) {
            uint32_t l = (i << 1u) + 1u;
            if (l >= n) break;
            uint32_t r = l + 1u;
            uint32_t c = (r < n && h[r].d < h[l].d) ? r : l;
            if (last.d <= h[c].d) break;
            h[i] = h[c];
            i = c;
        }
        h[i] = last;
    }
    return top;
}

/* -------------------------------------------------------------------------- */
/* 6. Zero-Failure 1-Click Auto-Skin                                          */
/* -------------------------------------------------------------------------- */

static void sk_laplacian_smooth_all(EdRig *r, int passes, float lambda,
                                    bool lock_parts, bool respect_locked) {
    const EdWeldGraph *w = r->weld;
    if (!w || !r->weights_f32 || passes <= 0 || w->w_count == 0u) return;
    float lam = sk_clampf(lambda, 0.0f, 0.95f);
    if (lam <= 1e-5f) return;

    const uint32_t wc = w->w_count;
    const uint32_t bc = r->bone_count > ED_MAX_BONES ? ED_MAX_BONES : r->bone_count;
    float *tmp = (float *)malloc((size_t)wc * ED_MAX_BONES * sizeof(float));
    if (!tmp) return;

    for (int pass = 0; pass < passes; ++pass) {
        memcpy(tmp, r->weights_f32, (size_t)wc * ED_MAX_BONES * sizeof(float));
        for (uint32_t i = 0; i < wc; ++i) {
            uint32_t e0 = w->adj_off[i];
            uint32_t e1 = w->adj_off[i + 1u];
            if (e0 == e1) continue;

            float wsum = 0.0f;
            float acc[ED_MAX_BONES];
            memset(acc, 0, sizeof(acc));
            uint8_t pi = w->part_id[i];

            for (uint32_t e = e0; e < e1; ++e) {
                uint32_t nb = w->adj_nbr[e];
                if (lock_parts && w->part_id[nb] != pi) continue;
                float iw = 1.0f / sk_maxf(w->adj_len[e], 1e-4f);
                wsum += iw;
                const float *nr = &tmp[nb * ED_MAX_BONES];
                for (uint32_t b = 0; b < bc; ++b) {
                    acc[b] += iw * nr[b];
                }
            }
            if (wsum <= 1e-12f) continue;
            float inv = 1.0f / wsum;
            float *dst = &r->weights_f32[i * ED_MAX_BONES];
            const float *src = &tmp[i * ED_MAX_BONES];
            for (uint32_t b = 0; b < bc; ++b) {
                if (respect_locked && (r->bones[b].flags & ED_BF_LOCKED)) {
                    dst[b] = src[b];
                } else {
                    dst[b] = (1.0f - lam) * src[b] + lam * (acc[b] * inv);
                }
            }
            sk_normalize_row(dst, r, respect_locked);
        }
    }
    free(tmp);
}

void ed_skin_autoskin(EdRig *r, const EdAutoSkinCfg *cfg_in) {
    if (!r || !r->lods || r->bone_count == 0u) return;
    if (!r->weld || !r->weights_f32 || !r->dropped_w) {
        if (!ed_skin_build_weld(r)) return;
    }

    EdAutoSkinCfg cfg = {
        .geodesic        = true,
        .soft_visibility = true,
        .lock_parts      = false,
        .rigid_islands   = false,
        .smooth_passes   = 2,
        .smooth_lambda   = 0.45f,
        .prune_eps       = ED_WEIGHT_ZERO_EPS,
    };
    if (cfg_in) cfg = *cfg_in;
    if (cfg.smooth_passes < 0) cfg.smooth_passes = 0;
    if (cfg.smooth_passes > 16) cfg.smooth_passes = 16;

    const EdWeldGraph *w = r->weld;
    const SkBvh4 *bvh = (const SkBvh4 *)w->bvh;
    const uint32_t wc = w->w_count;
    const uint32_t bc = r->bone_count > ED_MAX_BONES ? ED_MAX_BONES : r->bone_count;
    if (wc == 0u) return;

    /* Collect deform bones; if none marked, use ALL bones so we never fail. */
    uint32_t def_bones[ED_MAX_BONES];
    uint32_t def_cnt = 0u;
    for (uint32_t b = 0; b < bc; ++b) {
        if (r->bones[b].flags & ED_BF_DEFORM) def_bones[def_cnt++] = b;
    }
    if (def_cnt == 0u) {
        for (uint32_t b = 0; b < bc; ++b) def_bones[def_cnt++] = b;
    }

    /* Preserve locked bone weights if lock_parts is enabled. */
    float *new_w = (float *)calloc((size_t)wc * ED_MAX_BONES, sizeof(float));
    float *euclid = (float *)malloc((size_t)wc * sizeof(float));
    float *rad_v  = (float *)malloc((size_t)wc * sizeof(float));
    float *vis_v  = (float *)malloc((size_t)wc * sizeof(float));
    float *geo_d  = cfg.geodesic ? (float *)malloc((size_t)wc * sizeof(float)) : NULL;
    uint32_t heap_cap = cfg.geodesic ? (wc * 4u + 16u) : 0u;
    SkHeapItem *heap = cfg.geodesic ? (SkHeapItem *)malloc((size_t)heap_cap * sizeof(SkHeapItem)) : NULL;
    if (!new_w || !euclid || !rad_v || !vis_v) {
        free(new_w); free(euclid); free(rad_v); free(vis_v); free(geo_d); free(heap);
        return;
    }

    /* Track nearest deform bone per vertex as absolute fallback. */
    uint32_t *nearest_b = (uint32_t *)calloc((size_t)wc, sizeof(uint32_t));
    float    *nearest_d = (float *)malloc((size_t)wc * sizeof(float));
    if (nearest_d) {
        for (uint32_t i = 0; i < wc; ++i) nearest_d[i] = FLT_MAX;
    }

    for (uint32_t di = 0; di < def_cnt; ++di) {
        uint32_t b = def_bones[di];
        const EdBone *bn = &r->bones[b];
        if (cfg.lock_parts && (bn->flags & ED_BF_LOCKED)) continue;

        float hx = isfinite(bn->head[0]) ? bn->head[0] : 0.0f;
        float hy = isfinite(bn->head[1]) ? bn->head[1] : 0.0f;
        float hz = isfinite(bn->head[2]) ? bn->head[2] : 0.0f;
        float tx = isfinite(bn->tail[0]) ? bn->tail[0] : hx;
        float ty = isfinite(bn->tail[1]) ? bn->tail[1] : (hy + 0.05f);
        float tz = isfinite(bn->tail[2]) ? bn->tail[2] : hz;
        float blen = sqrtf(sk_dist2(hx, hy, hz, tx, ty, tz));
        float def_r = sk_clampf(blen * 0.24f, 0.025f, 0.40f);
        float rh = (isfinite(bn->head[3]) && bn->head[3] > 1e-4f) ? bn->head[3] : def_r;
        float rt = (isfinite(bn->tail[3]) && bn->tail[3] > 1e-4f) ? bn->tail[3] : def_r;
        float r_avg = 0.5f * (rh + rt);
        float p_exp = (isfinite(bn->falloff_p) && bn->falloff_p >= 0.5f)
                          ? sk_clampf(bn->falloff_p, 0.5f, 8.0f) : 3.0f;
        float w_mul = (isfinite(bn->weight_scale) && bn->weight_scale > 0.0f)
                          ? sk_clampf(bn->weight_scale, 1e-3f, 100.0f) : 1.0f;

        float min_d = FLT_MAX;
        uint32_t min_i = 0u;

        for (uint32_t i = 0; i < wc; ++i) {
            const float *vp = &w->pos4[i * 4u];
            float u = 0.0f, cx, cy, cz;
            float d2 = sk_pt_seg_dist2(vp[0], vp[1], vp[2], hx, hy, hz, tx, ty, tz,
                                       &u, &cx, &cy, &cz);
            float d = sqrtf(d2);
            float rad = rh + (rt - rh) * u;
            euclid[i] = d;
            rad_v[i] = sk_maxf(rad, 1e-3f);
            if (d < min_d) { min_d = d; min_i = i; }
            if (nearest_b && nearest_d && d < nearest_d[i]) {
                nearest_d[i] = d;
                nearest_b[i] = b;
            }

            /* Soft BVH4 visibility (never hard-zeroes: keeps 0.08 floor). */
            float vis = 1.0f;
            if (cfg.soft_visibility && bvh && d > 0.004f) {
                float dx = cx - vp[0], dy = cy - vp[1], dz = cz - vp[2];
                float inv_d = 1.0f / d;
                dx *= inv_d; dy *= inv_d; dz *= inv_d;
                float t_min = sk_minf(0.002f, d * 0.1f);
                float t_max = sk_maxf(t_min, d - 0.002f);
                bool occ = (t_max > t_min) &&
                           sk_bvh4_ray_any(bvh, w->pos4, vp[0], vp[1], vp[2],
                                           dx, dy, dz, t_min, t_max, i);
                if (occ) {
                    /* Second probe toward bone midpoint to soften grazing self-hits. */
                    float mx = 0.5f * (hx + tx) - vp[0];
                    float my = 0.5f * (hy + ty) - vp[1];
                    float mz = 0.5f * (hz + tz) - vp[2];
                    float md = sqrtf(mx * mx + my * my + mz * mz);
                    bool occ2 = true;
                    if (md > 0.004f) {
                        float im = 1.0f / md;
                        occ2 = sk_bvh4_ray_any(bvh, w->pos4, vp[0], vp[1], vp[2],
                                               mx * im, my * im, mz * im,
                                               sk_minf(0.002f, md * 0.1f),
                                               md - 0.002f, i);
                    }
                    vis = occ2 ? 0.08f : 0.45f;
                }
            }
            vis_v[i] = vis;
        }

        /* Bounded geodesic Dijkstra along welded mesh edges. */
        bool has_geo = false;
        if (geo_d && heap && w->adj_nbr) {
            has_geo = true;
            for (uint32_t i = 0; i < wc; ++i) geo_d[i] = FLT_MAX;
            uint32_t hsz = 0u;
            float seed_r = sk_maxf(r_avg * 1.45f, min_d * 1.25f + 0.015f);
            float max_geo = sk_maxf(sk_maxf(blen * 2.8f, r_avg * 7.0f), 0.30f);

            for (uint32_t i = 0; i < wc; ++i) {
                if (euclid[i] <= seed_r && vis_v[i] > 0.3f) {
                    geo_d[i] = euclid[i];
                    if (hsz < heap_cap) sk_heap_push(heap, &hsz, euclid[i], i);
                }
            }
            if (hsz == 0u) {
                geo_d[min_i] = euclid[min_i];
                sk_heap_push(heap, &hsz, euclid[min_i], min_i);
            }
            while (hsz > 0u) {
                SkHeapItem it = sk_heap_pop(heap, &hsz);
                if (it.d > geo_d[it.v] || it.d > max_geo) continue;
                uint32_t e0 = w->adj_off[it.v];
                uint32_t e1 = w->adj_off[it.v + 1u];
                for (uint32_t e = e0; e < e1; ++e) {
                    uint32_t nb = w->adj_nbr[e];
                    if (cfg.lock_parts && w->part_id[nb] != w->part_id[it.v]) continue;
                    float nd = it.d + w->adj_len[e];
                    if (nd < geo_d[nb] && nd <= max_geo) {
                        geo_d[nb] = nd;
                        if (hsz >= heap_cap) {
                            uint32_t ncap = heap_cap * 2u;
                            SkHeapItem *nh = (SkHeapItem *)realloc(heap, (size_t)ncap * sizeof(SkHeapItem));
                            if (!nh) continue;
                            heap = nh;
                            heap_cap = ncap;
                        }
                        sk_heap_push(heap, &hsz, nd, nb);
                    }
                }
            }
        }

        /* Smooth capsule/geodesic kernel: w = w_mul * vis / (d_norm^p + eps). */
        const float k_eps = 1e-3f;
        uint32_t seed_island = w->island_id[min_i];
        for (uint32_t i = 0; i < wc; ++i) {
            float d = euclid[i];
            if (has_geo) {
                if (geo_d[i] < FLT_MAX * 0.5f) {
                    d = sk_maxf(d, geo_d[i]);
                } else if (w->island_id[i] == seed_island) {
                    /* Same island, beyond geodesic cutoff -> strongly attenuated. */
                    d = d * 2.6f + r_avg * 2.0f;
                } else {
                    /* Disconnected island (e.g. armor/horn/eye): gentle Euclidean fallback. */
                    d = d * 1.35f;
                }
            }
            float rad = rad_v[i];
            float d_out = sk_maxf(0.0f, d - rad * 0.5f) / rad;
            float d_in  = 0.35f * (d / rad);
            float d_norm = d_out + d_in;
            float denom = powf(d_norm, p_exp) + k_eps;
            float val = (w_mul * vis_v[i]) / denom;
            if (!isfinite(val) || val < 0.0f) val = 0.0f;
            new_w[i * ED_MAX_BONES + b] = val;
        }
    }

    /* Commit normalized weights (preserving locked bones when lock_parts is set). */
    for (uint32_t i = 0; i < wc; ++i) {
        float *dst = &r->weights_f32[i * ED_MAX_BONES];
        const float *src = &new_w[i * ED_MAX_BONES];
        float sum = 0.0f;
        for (uint32_t b = 0; b < bc; ++b) {
            if (cfg.lock_parts && (r->bones[b].flags & ED_BF_LOCKED)) continue;
            dst[b] = src[b];
            sum += src[b];
        }
        if (sum <= 1e-12f && nearest_b) {
            uint32_t nb = nearest_b[i];
            if (!(cfg.lock_parts && (r->bones[nb].flags & ED_BF_LOCKED))) {
                dst[nb] = 1.0f;
            }
        }
        sk_normalize_row(dst, r, cfg.lock_parts);
    }

    free(new_w);
    free(euclid);
    free(rad_v);
    free(vis_v);
    free(geo_d);
    free(heap);
    free(nearest_b);
    free(nearest_d);

    /* Positive inverse-edge-length Laplacian smoothing (default 2 passes). */
    sk_laplacian_smooth_all(r, cfg.smooth_passes, cfg.smooth_lambda,
                            cfg.lock_parts, cfg.lock_parts);

    /* Optional rigid-island lock for secondary disconnected pieces (teeth, plates, eyes). */
    if (cfg.rigid_islands && w->island_count > 1u) {
        uint32_t ic = w->island_count;
        uint32_t *icnt = (uint32_t *)calloc((size_t)ic, sizeof(uint32_t));
        float    *isum = (float *)calloc((size_t)ic * ED_MAX_BONES, sizeof(float));
        if (icnt && isum) {
            uint32_t max_cnt = 0u, main_isl = 0u;
            for (uint32_t i = 0; i < wc; ++i) {
                uint32_t id = w->island_id[i];
                icnt[id] += 1u;
                if (icnt[id] > max_cnt) { max_cnt = icnt[id]; main_isl = id; }
                const float *row = &r->weights_f32[i * ED_MAX_BONES];
                for (uint32_t b = 0; b < bc; ++b) isum[id * ED_MAX_BONES + b] += row[b];
            }
            for (uint32_t i = 0; i < wc; ++i) {
                uint32_t id = w->island_id[i];
                if (id == main_isl || icnt[id] * 4u > wc) continue;
                uint32_t best_b = 0u;
                float best_v = -1.0f;
                for (uint32_t b = 0; b < bc; ++b) {
                    if (isum[id * ED_MAX_BONES + b] > best_v) {
                        best_v = isum[id * ED_MAX_BONES + b];
                        best_b = b;
                    }
                }
                float *row = &r->weights_f32[i * ED_MAX_BONES];
                for (uint32_t b = 0; b < ED_MAX_BONES; ++b) row[b] = 0.0f;
                row[best_b] = 1.0f;
            }
        }
        free(icnt);
        free(isum);
    }

    if (cfg.prune_eps > 0.0f) {
        ed_skin_prune_below(r, cfg.prune_eps);
    } else {
        ed_skin_quantize_lod0(r);
    }
    ed_skin_transfer_lods(r);
}

/* -------------------------------------------------------------------------- */
/* 7. Quantize, LOD Transfer, Normalize, Prune, Mirror, Smooth                */
/* -------------------------------------------------------------------------- */

void ed_skin_quantize_lod0(EdRig *r) {
    if (!r || !r->lods || !r->lods[0].verts || r->lods[0].vert_count == 0u) return;
    if (!r->weld || !r->weights_f32) {
        if (!ed_skin_build_weld(r)) return;
    }
    const EdWeldGraph *w = r->weld;
    const uint32_t wc = w->w_count;
    uint8_t *qj = (uint8_t *)malloc((size_t)wc * 4u);
    uint8_t *qw = (uint8_t *)malloc((size_t)wc * 4u);
    if (!qj || !qw) {
        free(qj); free(qw);
        return;
    }
    for (uint32_t i = 0; i < wc; ++i) {
        float drop = sk_quantize_vec(&r->weights_f32[i * ED_MAX_BONES],
                                     r->bone_count, &qj[i * 4u], &qw[i * 4u]);
        if (r->dropped_w) r->dropped_w[i] = drop;
    }
    EdLodMesh *m = &r->lods[0];
    for (uint32_t v = 0; v < m->vert_count; ++v) {
        uint32_t wid = w->v_to_w[v];
        memcpy(m->verts[v].joints,  &qj[wid * 4u], 4u);
        memcpy(m->verts[v].weights, &qw[wid * 4u], 4u);
    }
    free(qj);
    free(qw);
    r->mesh_dirty_mask |= 1u;
}

void ed_skin_transfer_lods(EdRig *r) {
    if (!r || !r->lods || r->bone_count == 0u) return;
    if (!r->weld || !r->weights_f32) {
        if (!ed_skin_build_weld(r)) return;
    }
    const EdWeldGraph *w = r->weld;
    const SkBvh4 *bvh = (const SkBvh4 *)w->bvh;
    const uint32_t bc = r->bone_count > ED_MAX_BONES ? ED_MAX_BONES : r->bone_count;

    for (uint32_t lod = 1u; lod < BCR_LOD_COUNT; ++lod) {
        EdLodMesh *dm = &r->lods[lod];
        if (!dm->verts || dm->vert_count == 0u) continue;
        for (uint32_t v = 0; v < dm->vert_count; ++v) {
            const float *p = dm->verts[v].pos_ao;
            float interp[ED_MAX_BONES];
            memset(interp, 0, sizeof(interp));
            uint32_t tw[4];
            float bary[4];
            if (bvh && sk_bvh4_closest_tri(bvh, w->pos4, p[0], p[1], p[2], tw, bary)) {
                const float *r0 = &r->weights_f32[tw[0] * ED_MAX_BONES];
                const float *r1 = &r->weights_f32[tw[1] * ED_MAX_BONES];
                const float *r2 = &r->weights_f32[tw[2] * ED_MAX_BONES];
                for (uint32_t b = 0; b < bc; ++b) {
                    interp[b] = bary[0] * r0[b] + bary[1] * r1[b] + bary[2] * r2[b];
                }
            } else {
                /* Fallback: nearest welded vertex (handles point-cloud/no-tri LOD0). */
                uint32_t best_w = 0u;
                float best_d2 = FLT_MAX;
                for (uint32_t i = 0; i < w->w_count; ++i) {
                    const float *qp = &w->pos4[i * 4u];
                    float d2 = sk_dist2(p[0], p[1], p[2], qp[0], qp[1], qp[2]);
                    if (d2 < best_d2) { best_d2 = d2; best_w = i; }
                }
                memcpy(interp, &r->weights_f32[best_w * ED_MAX_BONES],
                       (size_t)bc * sizeof(float));
            }
            (void)sk_quantize_vec(interp, bc, dm->verts[v].joints, dm->verts[v].weights);
        }
        r->mesh_dirty_mask |= (1u << lod);
    }
}

void ed_skin_normalize_all(EdRig *r, bool respect_locked) {
    if (!r || !r->weld || !r->weights_f32) return;
    for (uint32_t i = 0; i < r->weld->w_count; ++i) {
        sk_normalize_row(&r->weights_f32[i * ED_MAX_BONES], r, respect_locked);
    }
    ed_skin_quantize_lod0(r);
}

void ed_skin_prune_below(EdRig *r, float eps) {
    if (!r || !r->weld || !r->weights_f32) return;
    const uint32_t bc = r->bone_count > ED_MAX_BONES ? ED_MAX_BONES : r->bone_count;
    float thr = sk_maxf(eps, 0.0f);
    for (uint32_t i = 0; i < r->weld->w_count; ++i) {
        float *row = &r->weights_f32[i * ED_MAX_BONES];
        uint32_t best_b = 0u;
        float best_w = -1.0f;
        float kept = 0.0f;
        for (uint32_t b = 0; b < bc; ++b) {
            if (row[b] > best_w) { best_w = row[b]; best_b = b; }
            if (row[b] < thr) row[b] = 0.0f;
            else kept += row[b];
        }
        if (kept <= 1e-12f && bc > 0u) row[best_b] = 1.0f;
        sk_normalize_row(row, r, false);
    }
    ed_skin_quantize_lod0(r);
}

void ed_skin_mirror_weights(EdRig *r, bool left_to_right) {
    if (!r || !r->weld || !r->weights_f32 || r->bone_count == 0u) return;
    const EdWeldGraph *w = r->weld;
    const SkBvh4 *bvh = (const SkBvh4 *)w->bvh;
    const uint32_t wc = w->w_count;
    const uint32_t bc = r->bone_count > ED_MAX_BONES ? ED_MAX_BONES : r->bone_count;

    float *snap = (float *)malloc((size_t)wc * ED_MAX_BONES * sizeof(float));
    if (!snap) return;
    memcpy(snap, r->weights_f32, (size_t)wc * ED_MAX_BONES * sizeof(float));

    const float mid_eps = 2e-4f;
    for (uint32_t i = 0; i < wc; ++i) {
        const float *p = &w->pos4[i * 4u];
        float *dst = &r->weights_f32[i * ED_MAX_BONES];
        if (fabsf(p[0]) <= mid_eps) {
            /* Symmetrize midline vertices. */
            const float *src = &snap[i * ED_MAX_BONES];
            for (uint32_t b = 0; b < bc; ++b) {
                int16_t mb = r->bones[b].mirror;
                uint32_t mu = (mb >= 0 && (uint32_t)mb < bc) ? (uint32_t)mb : b;
                dst[b] = 0.5f * (src[b] + src[mu]);
            }
            sk_normalize_row(dst, r, false);
            continue;
        }
        /* +X is Left, -X is Right in Metal (+Y up, +Z forward). */
        bool is_dst = left_to_right ? (p[0] < -mid_eps) : (p[0] > mid_eps);
        if (!is_dst) continue;

        float mx = -p[0], my = p[1], mz = p[2];
        float src_w[ED_MAX_BONES];
        memset(src_w, 0, sizeof(src_w));
        uint32_t tw[4];
        float bary[4];
        if (bvh && sk_bvh4_closest_tri(bvh, w->pos4, mx, my, mz, tw, bary)) {
            for (uint32_t b = 0; b < bc; ++b) {
                src_w[b] = bary[0] * snap[tw[0] * ED_MAX_BONES + b]
                         + bary[1] * snap[tw[1] * ED_MAX_BONES + b]
                         + bary[2] * snap[tw[2] * ED_MAX_BONES + b];
            }
        } else {
            uint32_t best = i;
            float best_d2 = FLT_MAX;
            for (uint32_t j = 0; j < wc; ++j) {
                const float *qp = &w->pos4[j * 4u];
                float d2 = sk_dist2(mx, my, mz, qp[0], qp[1], qp[2]);
                if (d2 < best_d2) { best_d2 = d2; best = j; }
            }
            memcpy(src_w, &snap[best * ED_MAX_BONES], (size_t)bc * sizeof(float));
        }

        for (uint32_t b = 0; b < ED_MAX_BONES; ++b) dst[b] = 0.0f;
        for (uint32_t b = 0; b < bc; ++b) {
            int16_t mb = r->bones[b].mirror;
            uint32_t mu = (mb >= 0 && (uint32_t)mb < bc) ? (uint32_t)mb : b;
            dst[mu] += src_w[b];
        }
        sk_normalize_row(dst, r, false);
    }

    free(snap);
    ed_skin_quantize_lod0(r);
}

static void sk_set_bone_weight_norm(EdRig *r, uint32_t wid, uint32_t bone,
                                    float new_val, bool auto_norm, bool respect_locked) {
    const uint32_t bc = r->bone_count > ED_MAX_BONES ? ED_MAX_BONES : r->bone_count;
    if (bone >= bc) return;
    if (respect_locked && (r->bones[bone].flags & ED_BF_LOCKED)) return;

    float *row = &r->weights_f32[wid * ED_MAX_BONES];
    float nv = sk_clampf(new_val, 0.0f, 1.0f);
    if (!auto_norm) {
        row[bone] = nv;
        return;
    }

    float locked_other = 0.0f;
    float free_other = 0.0f;
    int   first_free_other = -1;
    for (uint32_t b = 0; b < bc; ++b) {
        if (b == bone) continue;
        float w = (isfinite(row[b]) && row[b] > 0.0f) ? row[b] : 0.0f;
        row[b] = w;
        if (respect_locked && (r->bones[b].flags & ED_BF_LOCKED)) {
            locked_other += w;
        } else {
            free_other += w;
            if (first_free_other < 0) first_free_other = (int)b;
        }
    }

    float max_avail = sk_maxf(0.0f, 1.0f - locked_other);
    nv = sk_minf(nv, max_avail);
    float rem = max_avail - nv;
    row[bone] = nv;

    if (free_other > 1e-12f) {
        float s = rem / free_other;
        for (uint32_t b = 0; b < bc; ++b) {
            if (b == bone) continue;
            if (respect_locked && (r->bones[b].flags & ED_BF_LOCKED)) continue;
            row[b] *= s;
        }
    } else if (rem > 1e-6f) {
        /* Give leftover weight to parent bone if unlocked, else first free, else keep on bone. */
        int16_t par = r->bones[bone].parent;
        if (par >= 0 && (uint32_t)par < bc && (uint32_t)par != bone &&
            !(respect_locked && (r->bones[par].flags & ED_BF_LOCKED))) {
            row[par] = rem;
        } else if (first_free_other >= 0) {
            row[first_free_other] = rem;
        } else {
            row[bone] = max_avail;
        }
    }
}

void ed_skin_smooth_bone(EdRig *r, uint32_t bone, int passes, float lambda) {
    if (!r || !r->weld || !r->weights_f32 || bone >= r->bone_count || passes <= 0) return;
    const EdWeldGraph *w = r->weld;
    const uint32_t wc = w->w_count;
    float lam = sk_clampf(lambda, 0.0f, 0.95f);
    float *col = (float *)malloc((size_t)wc * sizeof(float));
    if (!col) return;

    for (int p = 0; p < passes; ++p) {
        for (uint32_t i = 0; i < wc; ++i) col[i] = r->weights_f32[i * ED_MAX_BONES + bone];
        for (uint32_t i = 0; i < wc; ++i) {
            uint32_t e0 = w->adj_off[i], e1 = w->adj_off[i + 1u];
            if (e0 == e1) continue;
            float wsum = 0.0f, acc = 0.0f;
            for (uint32_t e = e0; e < e1; ++e) {
                float iw = 1.0f / sk_maxf(w->adj_len[e], 1e-4f);
                wsum += iw;
                acc += iw * col[w->adj_nbr[e]];
            }
            if (wsum > 1e-12f) {
                float nv = (1.0f - lam) * col[i] + lam * (acc / wsum);
                sk_set_bone_weight_norm(r, i, bone, nv, true, true);
            }
        }
    }
    free(col);
    ed_skin_quantize_lod0(r);
}

/* -------------------------------------------------------------------------- */
/* 8. Live 3D Weight-Paint Brush & Posed-Mesh Raycast                         */
/* -------------------------------------------------------------------------- */

static void sk_eval_posed_weld(const EdRig *r, const EdPoseSample *pose, float *out_pos4) {
    const EdWeldGraph *w = r->weld;
    const uint32_t wc = w->w_count;
    const uint32_t bc = r->bone_count > ED_MAX_BONES ? ED_MAX_BONES : r->bone_count;

    if (!pose || bc == 0u || !r->weights_f32) {
        memcpy(out_pos4, w->pos4, (size_t)wc * 4u * sizeof(float));
        for (uint32_t i = 0; i < wc; ++i) out_pos4[i * 4u + 3u] = 1.0f;
        return;
    }

    for (uint32_t i = 0; i < wc; ++i) {
        const float *bp = &w->pos4[i * 4u];
        const float *rw = &r->weights_f32[i * ED_MAX_BONES];
        float ox = 0.0f, oy = 0.0f, oz = 0.0f, ws = 0.0f;
        for (uint32_t b = 0; b < bc; ++b) {
            float wb = rw[b];
            if (wb <= 1e-6f) continue;
            float px, py, pz;
            sk_mat34_mul_pt(&pose->skin[b], bp[0], bp[1], bp[2], &px, &py, &pz);
            ox += wb * px;
            oy += wb * py;
            oz += wb * pz;
            ws += wb;
        }
        if (ws > 1e-6f && isfinite(ox) && isfinite(oy) && isfinite(oz)) {
            float inv = 1.0f / ws;
            out_pos4[i * 4u + 0u] = ox * inv;
            out_pos4[i * 4u + 1u] = oy * inv;
            out_pos4[i * 4u + 2u] = oz * inv;
        } else {
            out_pos4[i * 4u + 0u] = bp[0];
            out_pos4[i * 4u + 1u] = bp[1];
            out_pos4[i * 4u + 2u] = bp[2];
        }
        /* w == 1.0f means "not yet snapshotted in EdSkinStrokeDelta"; 2.0f == recorded. */
        out_pos4[i * 4u + 3u] = 1.0f;
    }
}

void ed_skin_brush_begin(const EdRig *r, const EdPoseSample *pose, EdSkinStrokeDelta *st) {
    if (!st) return;
    memset(st, 0, sizeof(*st));
    if (!r || !r->weld || r->weld->w_count == 0u) return;
    uint32_t wc = r->weld->w_count;
    st->w_count = wc;
    st->posed_snap4 = (float *)malloc((size_t)wc * 4u * sizeof(float));
    if (st->posed_snap4) {
        sk_eval_posed_weld(r, pose, st->posed_snap4);
    }
}

static void sk_stroke_record(EdSkinStrokeDelta *st, const EdRig *r, uint32_t wid) {
    if (!st || !r->weights_f32) return;
    if (st->posed_snap4 && wid < st->w_count) {
        if (st->posed_snap4[wid * 4u + 3u] > 1.5f) return; /* O(1) already recorded */
        st->posed_snap4[wid * 4u + 3u] = 2.0f;
    } else {
        for (uint32_t i = 0; i < st->count; ++i) {
            if (st->wids[i] == wid) return;
        }
    }
    if (st->count >= st->cap) {
        uint32_t ncap = st->cap ? (st->cap * 2u) : 64u;
        uint32_t *nw = (uint32_t *)realloc(st->wids, (size_t)ncap * sizeof(uint32_t));
        float    *nb = (float *)realloc(st->before, (size_t)ncap * ED_MAX_BONES * sizeof(float));
        if (!nw || !nb) {
            if (nw) st->wids = nw;
            if (nb) st->before = nb;
            return;
        }
        st->wids = nw;
        st->before = nb;
        st->cap = ncap;
    }
    st->wids[st->count] = wid;
    memcpy(&st->before[st->count * ED_MAX_BONES],
           &r->weights_f32[wid * ED_MAX_BONES],
           ED_MAX_BONES * sizeof(float));
    st->count += 1u;
}

static bool sk_brush_dab(EdRig *r, const EdSkinBrushCfg *cfg, uint32_t bone,
                         const float *pos4, const float *nrm4_or_null,
                         float hx, float hy, float hz,
                         float hnx, float hny, float hnz,
                         float rate, EdSkinStrokeDelta *st) {
    const EdWeldGraph *w = r->weld;
    const uint32_t wc = w->w_count;
    if (bone >= r->bone_count) return false;
    if (cfg->respect_locked && (r->bones[bone].flags & ED_BF_LOCKED)) return false;

    float rad = sk_maxf(cfg->radius_m, 1e-4f);
    float rad2 = rad * rad;
    float inner = rad * sk_clampf(cfg->falloff, 0.0f, 0.99f);
    float inv_span = 1.0f / sk_maxf(rad - inner, 1e-5f);

    /* Pre-compute average weight for ED_SBRUSH_AVERAGE. */
    float avg_val = 0.0f;
    if (cfg->mode == ED_SBRUSH_AVERAGE) {
        float asum = 0.0f, aw = 0.0f;
        for (uint32_t i = 0; i < wc; ++i) {
            const float *p = &pos4[i * 4u];
            float d2 = sk_dist2(p[0], p[1], p[2], hx, hy, hz);
            if (d2 > rad2) continue;
            float d = sqrtf(d2);
            float f = (d <= inner) ? 1.0f : (1.0f - sk_smoothstep01((d - inner) * inv_span));
            asum += f * r->weights_f32[i * ED_MAX_BONES + bone];
            aw += f;
        }
        if (aw <= 1e-9f) return false;
        avg_val = asum / aw;
    }

    /* Snapshot column for ED_SBRUSH_SMOOTH so neighbor order doesn't bias. */
    float *col_snap = NULL;
    if (cfg->mode == ED_SBRUSH_SMOOTH) {
        col_snap = (float *)malloc((size_t)wc * sizeof(float));
        if (col_snap) {
            for (uint32_t i = 0; i < wc; ++i) {
                col_snap[i] = r->weights_f32[i * ED_MAX_BONES + bone];
            }
        }
    }

    bool changed = false;
    bool check_front = cfg->front_faces_only && nrm4_or_null &&
                       (hnx * hnx + hny * hny + hnz * hnz > 1e-6f);

    for (uint32_t i = 0; i < wc; ++i) {
        const float *p = &pos4[i * 4u];
        float d2 = sk_dist2(p[0], p[1], p[2], hx, hy, hz);
        if (d2 > rad2) continue;
        if (check_front) {
            const float *vn = &nrm4_or_null[i * 4u];
            if (sk_dot3(vn[0], vn[1], vn[2], hnx, hny, hnz) < -0.1f) continue;
        }
        float d = sqrtf(d2);
        float fall = (d <= inner) ? 1.0f : (1.0f - sk_smoothstep01((d - inner) * inv_span));
        float a = sk_clampf(fall * rate, 0.0f, 1.0f);
        if (a <= 1e-5f) continue;

        float cur = r->weights_f32[i * ED_MAX_BONES + bone];
        float nv = cur;
        switch (cfg->mode) {
            case ED_SBRUSH_ADD:
                nv = cur + a;
                break;
            case ED_SBRUSH_SUB:
                nv = cur - a;
                break;
            case ED_SBRUSH_REPLACE:
                nv = cur + (sk_clampf(cfg->target_weight, 0.0f, 1.0f) - cur) * a;
                break;
            case ED_SBRUSH_AVERAGE:
                nv = cur + (avg_val - cur) * a;
                break;
            case ED_SBRUSH_SMOOTH: {
                uint32_t e0 = w->adj_off[i], e1 = w->adj_off[i + 1u];
                if (e0 < e1 && col_snap) {
                    float ws = 0.0f, acc = 0.0f;
                    for (uint32_t e = e0; e < e1; ++e) {
                        float iw = 1.0f / sk_maxf(w->adj_len[e], 1e-4f);
                        ws += iw;
                        acc += iw * col_snap[w->adj_nbr[e]];
                    }
                    if (ws > 1e-12f) {
                        nv = cur + ((acc / ws) - cur) * a;
                    }
                }
                break;
            }
        }
        nv = sk_clampf(nv, 0.0f, 1.0f);
        if (fabsf(nv - cur) > 1e-6f) {
            sk_stroke_record(st, r, i);
            sk_set_bone_weight_norm(r, i, bone, nv, cfg->auto_normalize, cfg->respect_locked);
            changed = true;
        }
    }

    free(col_snap);
    return changed;
}

bool ed_skin_brush_apply(EdRig *r, const EdSkinBrushCfg *cfg, const float hit_m[4],
                         const float hit_nrm_m[4], float dt, EdSkinStrokeDelta *st) {
    if (!r || !cfg || !hit_m || !r->weld || !r->weights_f32) return false;
    if (cfg->active_bone >= r->bone_count || cfg->radius_m <= 1e-5f) return false;

    const EdWeldGraph *w = r->weld;
    const float *pos4 = (st && st->posed_snap4 && st->w_count == w->w_count)
                            ? st->posed_snap4 : w->pos4;

    /* Compute approximate welded vertex normals when front_faces_only is set. */
    float *nrm4 = NULL;
    if (cfg->front_faces_only && r->lods && r->lods[0].indices) {
        const EdLodMesh *m = &r->lods[0];
        nrm4 = (float *)calloc((size_t)w->w_count * 4u, sizeof(float));
        if (nrm4) {
            uint32_t tc = m->index_count / 3u;
            for (uint32_t t = 0; t < tc; ++t) {
                uint32_t i0 = m->indices[t * 3u + 0u];
                uint32_t i1 = m->indices[t * 3u + 1u];
                uint32_t i2 = m->indices[t * 3u + 2u];
                if (i0 >= m->vert_count || i1 >= m->vert_count || i2 >= m->vert_count) continue;
                uint32_t w0 = w->v_to_w[i0], w1 = w->v_to_w[i1], w2 = w->v_to_w[i2];
                const float *p0 = &pos4[w0 * 4u];
                const float *p1 = &pos4[w1 * 4u];
                const float *p2 = &pos4[w2 * 4u];
                float e1x = p1[0] - p0[0], e1y = p1[1] - p0[1], e1z = p1[2] - p0[2];
                float e2x = p2[0] - p0[0], e2y = p2[1] - p0[1], e2z = p2[2] - p0[2];
                float nx = e1y * e2z - e1z * e2y;
                float ny = e1z * e2x - e1x * e2z;
                float nz = e1x * e2y - e1y * e2x;
                nrm4[w0 * 4u + 0u] += nx; nrm4[w0 * 4u + 1u] += ny; nrm4[w0 * 4u + 2u] += nz;
                nrm4[w1 * 4u + 0u] += nx; nrm4[w1 * 4u + 1u] += ny; nrm4[w1 * 4u + 2u] += nz;
                nrm4[w2 * 4u + 0u] += nx; nrm4[w2 * 4u + 1u] += ny; nrm4[w2 * 4u + 2u] += nz;
            }
            for (uint32_t i = 0; i < w->w_count; ++i) {
                float *n = &nrm4[i * 4u];
                float l = sqrtf(n[0] * n[0] + n[1] * n[1] + n[2] * n[2]);
                if (l > 1e-8f) { n[0] /= l; n[1] /= l; n[2] /= l; }
            }
        }
    }

    float dt_scale = (dt > 0.0f) ? sk_clampf(dt * 12.0f, 0.05f, 1.0f) : 1.0f;
    float rate = sk_clampf(cfg->strength * dt_scale, 0.0f, 1.0f);
    float hnx = hit_nrm_m ? hit_nrm_m[0] : 0.0f;
    float hny = hit_nrm_m ? hit_nrm_m[1] : 0.0f;
    float hnz = hit_nrm_m ? hit_nrm_m[2] : 0.0f;

    bool changed = sk_brush_dab(r, cfg, cfg->active_bone, pos4, nrm4,
                                hit_m[0], hit_m[1], hit_m[2],
                                hnx, hny, hnz, rate, st);

    /* Pose-aware X-symmetry: mirror via bind-space correspondence so asymmetric poses work! */
    if (cfg->mirror_x) {
        int16_t mb = r->bones[cfg->active_bone].mirror;
        uint32_t mir_bone = (mb >= 0 && (uint32_t)mb < r->bone_count)
                                ? (uint32_t)mb : cfg->active_bone;
        float mhx = -hit_m[0], mhy = hit_m[1], mhz = hit_m[2];
        float mnx = -hnx, mny = hny, mnz = hnz;

        /* Find closest posed vertex to hit, mirror its bind pos, find mirrored vertex. */
        uint32_t near_w = 0u;
        float best_d2 = FLT_MAX;
        for (uint32_t i = 0; i < w->w_count; ++i) {
            const float *p = &pos4[i * 4u];
            float d2 = sk_dist2(p[0], p[1], p[2], hit_m[0], hit_m[1], hit_m[2]);
            if (d2 < best_d2) { best_d2 = d2; near_w = i; }
        }
        const float *bp = &w->pos4[near_w * 4u];
        const SkBvh4 *bvh = (const SkBvh4 *)w->bvh;
        uint32_t tw[4];
        float bary[4];
        if (bvh && sk_bvh4_closest_tri(bvh, w->pos4, -bp[0], bp[1], bp[2], tw, bary)) {
            const float *p0 = &pos4[tw[0] * 4u];
            const float *p1 = &pos4[tw[1] * 4u];
            const float *p2 = &pos4[tw[2] * 4u];
            mhx = bary[0] * p0[0] + bary[1] * p1[0] + bary[2] * p2[0];
            mhy = bary[0] * p0[1] + bary[1] * p1[1] + bary[2] * p2[1];
            mhz = bary[0] * p0[2] + bary[1] * p1[2] + bary[2] * p2[2];
            if (nrm4) {
                const float *n0 = &nrm4[tw[0] * 4u];
                const float *n1 = &nrm4[tw[1] * 4u];
                const float *n2 = &nrm4[tw[2] * 4u];
                mnx = bary[0] * n0[0] + bary[1] * n1[0] + bary[2] * n2[0];
                mny = bary[0] * n0[1] + bary[1] * n1[1] + bary[2] * n2[1];
                mnz = bary[0] * n0[2] + bary[1] * n1[2] + bary[2] * n2[2];
            }
        }
        if (mir_bone != cfg->active_bone ||
            sk_dist2(mhx, mhy, mhz, hit_m[0], hit_m[1], hit_m[2]) > 1e-6f) {
            if (sk_brush_dab(r, cfg, mir_bone, pos4, nrm4,
                             mhx, mhy, mhz, mnx, mny, mnz, rate, st)) {
                changed = true;
            }
        }
    }

    free(nrm4);
    if (changed) {
        ed_skin_quantize_lod0(r);
    }
    return changed;
}

void ed_skin_brush_end(EdRig *r, EdSkinStrokeDelta *st) {
    if (!r || !st) return;
    if (st->count > 0u) {
        ed_skin_quantize_lod0(r);
        ed_skin_transfer_lods(r);
    }
}

void ed_skin_stroke_free(EdSkinStrokeDelta *st) {
    if (!st) return;
    free(st->wids);
    free(st->before);
    free(st->posed_snap4);
    memset(st, 0, sizeof(*st));
}

bool ed_skin_raycast_posed(const EdRig *r, const EdSkinStrokeDelta *st_or_null,
                           const EdPoseSample *pose, const float ro[4], const float rd[4],
                           float out_hit[4], float out_nrm[4], uint32_t *out_tri) {
    if (!r || !r->lods || !ro || !rd) return false;
    const EdLodMesh *m = &r->lods[0];
    if (!m->verts || !m->indices || m->vert_count == 0u || m->index_count < 3u) return false;

    const float *wpos4 = NULL;
    float *tmp_pos4 = NULL;
    bool use_weld = (r->weld && r->weld->v_count == m->vert_count && r->weld->w_count > 0u);

    if (use_weld) {
        if (st_or_null && st_or_null->posed_snap4 &&
            st_or_null->w_count == r->weld->w_count) {
            wpos4 = st_or_null->posed_snap4;
        } else if (pose) {
            tmp_pos4 = (float *)malloc((size_t)r->weld->w_count * 4u * sizeof(float));
            if (!tmp_pos4) return false;
            sk_eval_posed_weld(r, pose, tmp_pos4);
            wpos4 = tmp_pos4;
        } else {
            wpos4 = r->weld->pos4;
        }
    } else {
        /* Fallback when weld graph has not been built yet: skin LOD0 verts directly. */
        tmp_pos4 = (float *)malloc((size_t)m->vert_count * 4u * sizeof(float));
        if (!tmp_pos4) return false;
        uint32_t bc = r->bone_count > ED_MAX_BONES ? ED_MAX_BONES : r->bone_count;
        for (uint32_t v = 0; v < m->vert_count; ++v) {
            const EdLodVert *lv = &m->verts[v];
            if (!pose || bc == 0u) {
                tmp_pos4[v * 4u + 0u] = lv->pos_ao[0];
                tmp_pos4[v * 4u + 1u] = lv->pos_ao[1];
                tmp_pos4[v * 4u + 2u] = lv->pos_ao[2];
                tmp_pos4[v * 4u + 3u] = 1.0f;
            } else {
                float ox = 0.0f, oy = 0.0f, oz = 0.0f, ws = 0.0f;
                for (int k = 0; k < 4; ++k) {
                    if (lv->weights[k] == 0u) continue;
                    uint32_t j = lv->joints[k] < bc ? lv->joints[k] : 0u;
                    float wk = (float)lv->weights[k] * (1.0f / 255.0f);
                    float px, py, pz;
                    sk_mat34_mul_pt(&pose->skin[j], lv->pos_ao[0], lv->pos_ao[1], lv->pos_ao[2],
                                    &px, &py, &pz);
                    ox += wk * px; oy += wk * py; oz += wk * pz; ws += wk;
                }
                if (ws > 1e-6f) {
                    float inv = 1.0f / ws;
                    tmp_pos4[v * 4u + 0u] = ox * inv;
                    tmp_pos4[v * 4u + 1u] = oy * inv;
                    tmp_pos4[v * 4u + 2u] = oz * inv;
                } else {
                    tmp_pos4[v * 4u + 0u] = lv->pos_ao[0];
                    tmp_pos4[v * 4u + 1u] = lv->pos_ao[1];
                    tmp_pos4[v * 4u + 2u] = lv->pos_ao[2];
                }
                tmp_pos4[v * 4u + 3u] = 1.0f;
            }
        }
        wpos4 = tmp_pos4;
    }

    float best_t = FLT_MAX;
    uint32_t best_tri = UINT32_MAX;
    float best_nx = 0.0f, best_ny = 1.0f, best_nz = 0.0f;
    const uint32_t tc = m->index_count / 3u;
    const uint32_t *v2w = use_weld ? r->weld->v_to_w : NULL;

    for (uint32_t t = 0; t < tc; ++t) {
        uint32_t i0 = m->indices[t * 3u + 0u];
        uint32_t i1 = m->indices[t * 3u + 1u];
        uint32_t i2 = m->indices[t * 3u + 2u];
        if (i0 >= m->vert_count || i1 >= m->vert_count || i2 >= m->vert_count) continue;
        const float *p0 = &wpos4[(v2w ? v2w[i0] : i0) * 4u];
        const float *p1 = &wpos4[(v2w ? v2w[i1] : i1) * 4u];
        const float *p2 = &wpos4[(v2w ? v2w[i2] : i2) * 4u];
        float ht = 0.0f;
        if (sk_ray_tri(ro[0], ro[1], ro[2], rd[0], rd[1], rd[2],
                       p0[0], p0[1], p0[2], p1[0], p1[1], p1[2], p2[0], p2[1], p2[2],
                       1e-5f, best_t, &ht)) {
            best_t = ht;
            best_tri = t;
            float e1x = p1[0] - p0[0], e1y = p1[1] - p0[1], e1z = p1[2] - p0[2];
            float e2x = p2[0] - p0[0], e2y = p2[1] - p0[1], e2z = p2[2] - p0[2];
            best_nx = e1y * e2z - e1z * e2y;
            best_ny = e1z * e2x - e1x * e2z;
            best_nz = e1x * e2y - e1y * e2x;
        }
    }

    free(tmp_pos4);
    if (best_tri == UINT32_MAX) return false;

    if (out_hit) {
        out_hit[0] = ro[0] + rd[0] * best_t;
        out_hit[1] = ro[1] + rd[1] * best_t;
        out_hit[2] = ro[2] + rd[2] * best_t;
        out_hit[3] = 1.0f;
    }
    if (out_nrm) {
        float nl = sqrtf(best_nx * best_nx + best_ny * best_ny + best_nz * best_nz);
        if (nl > 1e-9f) {
            best_nx /= nl; best_ny /= nl; best_nz /= nl;
        } else {
            best_nx = 0.0f; best_ny = 1.0f; best_nz = 0.0f;
        }
        /* Orient geometric normal toward incoming ray. */
        if (sk_dot3(best_nx, best_ny, best_nz, rd[0], rd[1], rd[2]) > 0.0f) {
            best_nx = -best_nx; best_ny = -best_ny; best_nz = -best_nz;
        }
        out_nrm[0] = best_nx;
        out_nrm[1] = best_ny;
        out_nrm[2] = best_nz;
        out_nrm[3] = 0.0f;
    }
    if (out_tri) *out_tri = best_tri;
    (void)sk_mat34_mul_dir;
    return true;
}

/* -------------------------------------------------------------------------- */
/* 9. Skin Audit                                                              */
/* -------------------------------------------------------------------------- */

EdSkinAudit ed_skin_audit(const EdRig *r) {
    EdSkinAudit a;
    memset(&a, 0, sizeof(a));
    if (!r || !r->lods || !r->lods[0].verts) return a;

    const EdLodMesh *m = &r->lods[0];
    for (uint32_t v = 0; v < m->vert_count; ++v) {
        const uint8_t *w = m->verts[v].weights;
        uint32_t sum = (uint32_t)w[0] + (uint32_t)w[1] + (uint32_t)w[2] + (uint32_t)w[3];
        if (sum == 0u) a.unweighted_verts += 1u;
        if (sum != 255u) a.non_255_verts += 1u;
        if (w[0] < w[1] || w[1] < w[2] || w[2] < w[3]) a.unsorted_verts += 1u;
        float err2 = (float)((uint32_t)w[2] + (uint32_t)w[3]) * (1.0f / 255.0f);
        if (err2 > a.max_2bone_err) a.max_2bone_err = err2;
    }
    if (r->weld && r->dropped_w) {
        for (uint32_t i = 0; i < r->weld->w_count; ++i) {
            float dw = r->dropped_w[i];
            if (dw > a.max_dropped_w) a.max_dropped_w = dw;
            if (dw > ED_WEIGHT_DROP_WARN) a.over4_verts += 1u;
        }
    }
    return a;
}