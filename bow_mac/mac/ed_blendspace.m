/*
 * bow — 2D Animation Blend-Space & Phase-Matched Clip Mixer (`ed_blendspace.m`)
 *
 * Compiles cleanly with:
 *   clang -std=c23 -fobjc-arc -O3 -Wall -Wextra -Werror
 */

#include "ed_blendspace.h"

#include <ctype.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define ED_BS_PI            3.14159265358979323846f
#define ED_BS_TAU           6.28318530717958647692f
#define ED_BS_WEIGHT_EPS    1e-5f
#define ED_BS_DUP_EPS       1e-6
#define ED_BS_BW_MAX_TRIS   64u
#define ED_BS_BW_MAX_EDGES  192u

/* -------------------------------------------------------------------------- */
/* 1. Small Scalar, Color & String Helpers                                    */
/* -------------------------------------------------------------------------- */

static inline float bs_clampf(float v, float lo, float hi) {
    if (!isfinite(v)) return lo;
    return v < lo ? lo : (v > hi ? hi : v);
}

static inline float bs_sanitize_coord(float v, float fallback) {
    if (!isfinite(v)) return fallback;
    if (v < -1e4f) return -1e4f;
    if (v >  1e4f) return  1e4f;
    return v;
}

static inline float bs_lerpf(float a, float b, float t) {
    return a + (b - a) * t;
}

static inline float bs_frac01(float v) {
    if (!isfinite(v)) return 0.0f;
    float f = v - floorf(v);
    if (f < 0.0f) f += 1.0f;
    if (f >= 1.0f) f = 0.0f;
    return f;
}

static inline float bs_smoothstep01(float u) {
    float t = bs_clampf(u, 0.0f, 1.0f);
    return t * t * (3.0f - 2.0f * t);
}

static inline void bs_copy_str(char *dst, size_t cap, const char *src) {
    if (!dst || cap == 0u) return;
    if (!src) { dst[0] = '\0'; return; }
    size_t n = strlen(src);
    if (n >= cap) n = cap - 1u;
    if (n > 0u) memcpy(dst, src, n);
    dst[n] = '\0';
}

static bool bs_str_icontains(const char *hay, const char *needle) {
    if (!hay || !needle || !needle[0]) return false;
    size_t nlen = strlen(needle);
    for (const char *p = hay; *p; ++p) {
        size_t i = 0u;
        while (i < nlen && p[i] &&
               tolower((unsigned char)p[i]) == tolower((unsigned char)needle[i])) {
            ++i;
        }
        if (i == nlen) return true;
    }
    return false;
}

static uint32_t bs_col_lerp(uint32_t a, uint32_t b, float t) {
    float u = bs_clampf(t, 0.0f, 1.0f);
    float aa = (float)((a >> 24u) & 0xFFu), ba = (float)((b >> 24u) & 0xFFu);
    float ar = (float)((a >> 16u) & 0xFFu), br = (float)((b >> 16u) & 0xFFu);
    float ag = (float)((a >>  8u) & 0xFFu), bg = (float)((b >>  8u) & 0xFFu);
    float ab = (float)( a         & 0xFFu), bb = (float)( b         & 0xFFu);
    uint32_t oa = (uint32_t)(aa + (ba - aa) * u + 0.5f);
    uint32_t or_ = (uint32_t)(ar + (br - ar) * u + 0.5f);
    uint32_t og = (uint32_t)(ag + (bg - ag) * u + 0.5f);
    uint32_t ob = (uint32_t)(ab + (bb - ab) * u + 0.5f);
    return (oa << 24u) | (or_ << 16u) | (og << 8u) | ob;
}

/* Weight color ramp: 0 = cool slate, 0.33 = cyan, 0.66 = emerald, 1 = gold */
static uint32_t bs_weight_color(float w) {
    float u = bs_clampf(w, 0.0f, 1.0f);
    if (u <= 0.001f) return 0xFF525B6Eu;
    if (u < 0.35f)   return bs_col_lerp(ED_COL_ACCENT, ED_COL_VEL_1, u / 0.35f);
    if (u < 0.70f)   return bs_col_lerp(ED_COL_VEL_1,  ED_COL_VEL_2, (u - 0.35f) / 0.35f);
    return bs_col_lerp(ED_COL_VEL_2, ED_COL_GOLD, (u - 0.70f) / 0.30f);
}

static const char *bs_default_clip_name(uint32_t idx) {
    static const char *const kNames[BCR_CLIP_COUNT] = { "Idle", "Run", "Attack", "Hit" };
    return (idx < BCR_CLIP_COUNT) ? kNames[idx] : "Clip";
}

static const char *bs_rig_clip_name(const EdRig *rig, uint32_t idx) {
    if (rig && idx < BCR_CLIP_COUNT && rig->clips[idx].name[0] != '\0') {
        return rig->clips[idx].name;
    }
    return bs_default_clip_name(idx);
}

static float bs_clip_fps(const EdRig *rig, uint32_t idx) {
    if (rig && idx < BCR_CLIP_COUNT) {
        float fps = rig->clips[idx].fps;
        if (isfinite(fps) && fps >= 1.0f && fps <= 240.0f) return fps;
    }
    return ED_BS_DEFAULT_FPS;
}

static float bs_clip_duration_s(const EdRig *rig, uint32_t idx) {
    if (rig && idx < BCR_CLIP_COUNT) {
        const EdClip *c = &rig->clips[idx];
        float fps = bs_clip_fps(rig, idx);
        if (c->frames > 0u) {
            float span = c->loop ? (float)c->frames
                                 : (float)(c->frames > 1u ? (c->frames - 1u) : 1u);
            float dur = span / fps;
            if (isfinite(dur) && dur > 1.0f / 120.0f) return dur;
        }
    }
    return 1.0f;
}

/* -------------------------------------------------------------------------- */
/* 2. Exact 1D Damped Harmonic Oscillator Step                                */
/* -------------------------------------------------------------------------- */

static void bs_spring_step_1d(float *x, float *v, float target,
                              float freq_hz, float zeta, float dt) {
    if (!x || !v) return;
    if (!isfinite(*x)) *x = target;
    if (!isfinite(*v)) *v = 0.0f;
    if (!(dt > 0.0f) || !isfinite(dt)) return;
    if (dt > 0.25f) dt = 0.25f;

    float f = bs_clampf(freq_hz, 0.2f, 30.0f);
    float z = bs_clampf(zeta, 0.05f, 4.0f);
    float omega = ED_BS_TAU * f;
    float p0 = *x - target;
    float v0 = *v;

    float p1 = 0.0f;
    float v1 = 0.0f;
    if (z < 0.999f) {
        /* Underdamped */
        float wd = omega * sqrtf(1.0f - z * z);
        float decay = expf(-z * omega * dt);
        float c = cosf(wd * dt);
        float s = sinf(wd * dt);
        float a = (v0 + z * omega * p0) / wd;
        p1 = decay * (p0 * c + a * s);
        v1 = decay * ((a * wd - z * omega * p0) * c - (p0 * wd + z * omega * a) * s);
    } else if (z <= 1.001f) {
        /* Critically damped */
        float decay = expf(-omega * dt);
        float a = v0 + omega * p0;
        p1 = decay * (p0 + a * dt);
        v1 = decay * (v0 - omega * a * dt);
    } else {
        /* Overdamped */
        float sq = sqrtf(z * z - 1.0f);
        float r1 = -omega * (z - sq);
        float r2 = -omega * (z + sq);
        float inv = 1.0f / (r1 - r2);
        float c1 = (v0 - r2 * p0) * inv;
        float c2 = p0 - c1;
        float e1 = expf(r1 * dt);
        float e2 = expf(r2 * dt);
        p1 = c1 * e1 + c2 * e2;
        v1 = c1 * r1 * e1 + c2 * r2 * e2;
    }

    if (!isfinite(p1) || !isfinite(v1)) {
        *x = target;
        *v = 0.0f;
        return;
    }
    if (fabsf(p1) < 1e-5f && fabsf(v1) < 1e-4f) {
        *x = target;
        *v = 0.0f;
        return;
    }
    *x = target + p1;
    *v = v1;
}

/* -------------------------------------------------------------------------- */
/* 3. Double-Precision 2D Geometry & Bowyer-Watson Delaunay                   */
/* -------------------------------------------------------------------------- */

typedef struct BsPt2 {
    double x, y;
} BsPt2;

typedef struct BsTriIdx {
    uint8_t a, b, c;
    uint8_t bad;
} BsTriIdx;

typedef struct BsEdgeIdx {
    uint8_t a, b;
    uint8_t shared;
    uint8_t pad;
} BsEdgeIdx;

static inline double bs_orient2d(BsPt2 a, BsPt2 b, BsPt2 c) {
    return (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x);
}

static inline double bs_dist2(BsPt2 a, BsPt2 b) {
    double dx = a.x - b.x;
    double dy = a.y - b.y;
    return dx * dx + dy * dy;
}

/* Returns true if `p` lies strictly inside the circumcircle of CCW (a, b, c). */
static bool bs_in_circumcircle(BsPt2 a, BsPt2 b, BsPt2 c, BsPt2 p, double eps_det) {
    double ax = a.x - p.x, ay = a.y - p.y;
    double bx = b.x - p.x, by = b.y - p.y;
    double cx = c.x - p.x, cy = c.y - p.y;
    double a2 = ax * ax + ay * ay;
    double b2 = bx * bx + by * by;
    double c2 = cx * cx + cy * cy;
    double det = a2 * (bx * cy - cx * by)
               - b2 * (ax * cy - cx * ay)
               + c2 * (ax * by - bx * ay);
    return det > eps_det;
}

/* Closest point on segment (a, b) to p; returns squared distance and t in [0, 1]. */
static double bs_project_seg(BsPt2 p, BsPt2 a, BsPt2 b, double *out_t, BsPt2 *out_q) {
    double abx = b.x - a.x;
    double aby = b.y - a.y;
    double len2 = abx * abx + aby * aby;
    double t = 0.0;
    if (len2 > 1e-20) {
        t = ((p.x - a.x) * abx + (p.y - a.y) * aby) / len2;
        if (t < 0.0) t = 0.0;
        if (t > 1.0) t = 1.0;
    }
    BsPt2 q = { a.x + abx * t, a.y + aby * t };
    if (out_t) *out_t = t;
    if (out_q) *out_q = q;
    return bs_dist2(p, q);
}

/* Collects unique enabled sample points (first-wins within ED_BS_DUP_EPS). */
static uint32_t bs_collect_unique(const EdBlendSpace *bs,
                                  BsPt2 out_pts[ED_BS_MAX_SAMPLES],
                                  uint8_t out_map[ED_BS_MAX_SAMPLES]) {
    uint32_t n = bs->sample_count > ED_BS_MAX_SAMPLES ? ED_BS_MAX_SAMPLES : bs->sample_count;
    uint32_t nu = 0u;
    const double dup2 = ED_BS_DUP_EPS * ED_BS_DUP_EPS;
    for (uint32_t i = 0u; i < n; ++i) {
        if (!bs->samples[i].enabled) continue;
        BsPt2 p = {
            (double)bs_sanitize_coord(bs->samples[i].x, 0.0f),
            (double)bs_sanitize_coord(bs->samples[i].y, 0.0f)
        };
        bool dup = false;
        for (uint32_t k = 0u; k < nu; ++k) {
            if (bs_dist2(p, out_pts[k]) <= dup2) {
                dup = true;
                break;
            }
        }
        if (!dup) {
            out_pts[nu] = p;
            out_map[nu] = (uint8_t)i;
            ++nu;
        }
    }
    return nu;
}

/* Andrew's monotone chain convex hull (CCW). Returns indices into `pts[0..nu-1]`. */
static uint32_t bs_convex_hull(const BsPt2 *pts, uint32_t nu, double area_eps,
                               uint8_t out_hull[ED_BS_MAX_HULL]) {
    if (nu == 0u) return 0u;
    if (nu == 1u) { out_hull[0] = 0u; return 1u; }

    uint8_t ord[ED_BS_MAX_SAMPLES];
    for (uint32_t i = 0u; i < nu; ++i) ord[i] = (uint8_t)i;
    /* Insertion sort (nu <= 12) */
    for (uint32_t i = 1u; i < nu; ++i) {
        uint8_t key = ord[i];
        int j = (int)i - 1;
        while (j >= 0) {
            BsPt2 a = pts[ord[j]];
            BsPt2 b = pts[key];
            if (a.x > b.x || (a.x == b.x && a.y > b.y)) {
                ord[j + 1] = ord[j];
                --j;
            } else {
                break;
            }
        }
        ord[j + 1] = key;
    }

    uint8_t h[ED_BS_MAX_SAMPLES * 2u];
    uint32_t k = 0u;
    /* Lower hull */
    for (uint32_t i = 0u; i < nu; ++i) {
        while (k >= 2u && bs_orient2d(pts[h[k - 2u]], pts[h[k - 1u]], pts[ord[i]]) <= area_eps) {
            --k;
        }
        h[k++] = ord[i];
    }
    /* Upper hull */
    uint32_t t = k + 1u;
    for (int i = (int)nu - 2; i >= 0; --i) {
        while (k >= t && bs_orient2d(pts[h[k - 2u]], pts[h[k - 1u]], pts[ord[i]]) <= area_eps) {
            --k;
        }
        h[k++] = ord[i];
    }
    if (k > 1u) --k; /* drop duplicate closing vertex */
    if (k > ED_BS_MAX_HULL) k = ED_BS_MAX_HULL;
    for (uint32_t i = 0u; i < k; ++i) out_hull[i] = h[i];
    return k;
}

void ed_blendspace_triangulate(EdBlendSpace *bs) {
    if (!bs) return;
    bs->tri_count = 0u;
    bs->hull_count = 0u;
    bs->boundary_count = 0u;
    bs->mesh_dirty = false;

    BsPt2 pts[ED_BS_MAX_SAMPLES + 3u];
    uint8_t umap[ED_BS_MAX_SAMPLES];
    uint32_t nu = bs_collect_unique(bs, pts, umap);
    if (nu == 0u) return;

    double minx = pts[0].x, maxx = pts[0].x;
    double miny = pts[0].y, maxy = pts[0].y;
    for (uint32_t i = 1u; i < nu; ++i) {
        if (pts[i].x < minx) minx = pts[i].x;
        if (pts[i].x > maxx) maxx = pts[i].x;
        if (pts[i].y < miny) miny = pts[i].y;
        if (pts[i].y > maxy) maxy = pts[i].y;
    }
    double dmax = fmax(fmax(maxx - minx, maxy - miny), 1.0);
    double area_eps = 1e-10 * dmax * dmax;

    /* Convex hull in unique-point indices -> sample indices */
    uint8_t uhull[ED_BS_MAX_HULL];
    uint32_t nh = bs_convex_hull(pts, nu, area_eps, uhull);
    bs->hull_count = nh;
    for (uint32_t i = 0u; i < nh; ++i) bs->hull[i] = umap[uhull[i]];

    if (nu < 3u || nh < 3u) {
        /* 1 point, 2 points, or all collinear: handled via chain projection. */
        return;
    }

    /* Super-triangle (CCW) enclosing all points with generous margin */
    double midx = 0.5 * (minx + maxx);
    double midy = 0.5 * (miny + maxy);
    uint8_t s0 = (uint8_t)nu;
    uint8_t s1 = (uint8_t)(nu + 1u);
    uint8_t s2 = (uint8_t)(nu + 2u);
    pts[s0] = (BsPt2){ midx - 20.0 * dmax, midy - 10.0 * dmax };
    pts[s1] = (BsPt2){ midx + 20.0 * dmax, midy - 10.0 * dmax };
    pts[s2] = (BsPt2){ midx,               midy + 30.0 * dmax };

    BsTriIdx tris[ED_BS_BW_MAX_TRIS];
    uint32_t nt = 1u;
    tris[0] = (BsTriIdx){ s0, s1, s2, 0u };

    const double eps_det = 1e-12 * dmax * dmax * dmax * dmax;
    const double new_area_eps = 1e-12 * dmax * dmax;

    for (uint32_t pi = 0u; pi < nu; ++pi) {
        BsPt2 p = pts[pi];
        uint32_t bad_cnt = 0u;
        for (uint32_t ti = 0u; ti < nt; ++ti) {
            bool inside = bs_in_circumcircle(pts[tris[ti].a], pts[tris[ti].b],
                                             pts[tris[ti].c], p, eps_det);
            tris[ti].bad = inside ? 1u : 0u;
            if (inside) ++bad_cnt;
        }

        /* Fallback: if `p` is cocircular/on-edge and missed eps_det, mark the
         * triangle(s) actually containing `p`. */
        if (bad_cnt == 0u) {
            for (uint32_t ti = 0u; ti < nt; ++ti) {
                BsPt2 a = pts[tris[ti].a], b = pts[tris[ti].b], c = pts[tris[ti].c];
                if (bs_orient2d(a, b, p) >= -new_area_eps &&
                    bs_orient2d(b, c, p) >= -new_area_eps &&
                    bs_orient2d(c, a, p) >= -new_area_eps) {
                    tris[ti].bad = 1u;
                    ++bad_cnt;
                }
            }
        }
        if (bad_cnt == 0u) continue;

        /* Gather directed edges of all bad triangles */
        BsEdgeIdx edges[ED_BS_BW_MAX_EDGES];
        uint32_t ne = 0u;
        for (uint32_t ti = 0u; ti < nt; ++ti) {
            if (!tris[ti].bad) continue;
            if (ne + 3u > ED_BS_BW_MAX_EDGES) break;
            edges[ne++] = (BsEdgeIdx){ tris[ti].a, tris[ti].b, 0u, 0u };
            edges[ne++] = (BsEdgeIdx){ tris[ti].b, tris[ti].c, 0u, 0u };
            edges[ne++] = (BsEdgeIdx){ tris[ti].c, tris[ti].a, 0u, 0u };
        }

        /* Mark interior (shared) edges of the polygonal cavity */
        for (uint32_t i = 0u; i < ne; ++i) {
            if (edges[i].shared) continue;
            for (uint32_t j = i + 1u; j < ne; ++j) {
                if ((edges[i].a == edges[j].b && edges[i].b == edges[j].a) ||
                    (edges[i].a == edges[j].a && edges[i].b == edges[j].b)) {
                    edges[i].shared = 1u;
                    edges[j].shared = 1u;
                }
            }
        }

        /* Compact out bad triangles */
        uint32_t keep = 0u;
        for (uint32_t ti = 0u; ti < nt; ++ti) {
            if (!tris[ti].bad) tris[keep++] = tris[ti];
        }
        nt = keep;

        /* Re-triangulate the cavity to `pi` (preserving CCW winding) */
        for (uint32_t i = 0u; i < ne; ++i) {
            if (edges[i].shared) continue;
            if (nt >= ED_BS_BW_MAX_TRIS) break;
            uint8_t ea = edges[i].a;
            uint8_t eb = edges[i].b;
            double o = bs_orient2d(pts[ea], pts[eb], p);
            if (o > new_area_eps) {
                tris[nt++] = (BsTriIdx){ ea, eb, (uint8_t)pi, 0u };
            } else if (o < -new_area_eps) {
                tris[nt++] = (BsTriIdx){ eb, ea, (uint8_t)pi, 0u };
            }
        }
    }

    /* Emit triangles that do not touch the super-triangle */
    for (uint32_t ti = 0u; ti < nt && bs->tri_count < ED_BS_MAX_TRIS; ++ti) {
        uint8_t a = tris[ti].a, b = tris[ti].b, c = tris[ti].c;
        if (a >= nu || b >= nu || c >= nu) continue;
        double o = bs_orient2d(pts[a], pts[b], pts[c]);
        if (fabs(o) <= area_eps) continue;
        if (o < 0.0) { uint8_t tmp = b; b = c; c = tmp; }
        bs->tris[bs->tri_count++] = (EdBsTri){ umap[a], umap[b], umap[c], 0u };
    }

    /* Degenerate fallback: fan-triangulate the convex hull if BW yielded none */
    if (bs->tri_count == 0u && nh >= 3u) {
        for (uint32_t i = 1u; i + 1u < nh && bs->tri_count < ED_BS_MAX_TRIS; ++i) {
            uint8_t a = uhull[0], b = uhull[i], c = uhull[i + 1u];
            if (bs_orient2d(pts[a], pts[b], pts[c]) > area_eps) {
                bs->tris[bs->tri_count++] = (EdBsTri){ umap[a], umap[b], umap[c], 0u };
            }
        }
    }

    /* Extract triangulation boundary edges (appear in exactly 1 triangle).
     * This preserves collinear sample points lying on convex-hull edges. */
    BsEdgeIdx all_e[ED_BS_MAX_TRIS * 3u];
    uint32_t nae = 0u;
    for (uint32_t ti = 0u; ti < bs->tri_count; ++ti) {
        EdBsTri t = bs->tris[ti];
        all_e[nae++] = (BsEdgeIdx){ t.i0, t.i1, 0u, 0u };
        all_e[nae++] = (BsEdgeIdx){ t.i1, t.i2, 0u, 0u };
        all_e[nae++] = (BsEdgeIdx){ t.i2, t.i0, 0u, 0u };
    }
    for (uint32_t i = 0u; i < nae; ++i) {
        if (all_e[i].shared) continue;
        for (uint32_t j = i + 1u; j < nae; ++j) {
            if ((all_e[i].a == all_e[j].b && all_e[i].b == all_e[j].a) ||
                (all_e[i].a == all_e[j].a && all_e[i].b == all_e[j].b)) {
                all_e[i].shared = 1u;
                all_e[j].shared = 1u;
            }
        }
    }
    for (uint32_t i = 0u; i < nae && bs->boundary_count < ED_BS_MAX_BOUNDARY; ++i) {
        if (!all_e[i].shared) {
            bs->boundary[bs->boundary_count++] = (EdBsEdge){ all_e[i].a, all_e[i].b, 0u, 0u };
        }
    }
}

/* -------------------------------------------------------------------------- */
/* 4. Weight Evaluation (Strictly >= 0, Finite, Sum == 1.0)                   */
/* -------------------------------------------------------------------------- */

static void bs_finalize_weights(const EdBlendSpace *bs, BsPt2 p, EdBsWeights *out) {
    uint32_t n = bs->sample_count > ED_BS_MAX_SAMPLES ? ED_BS_MAX_SAMPLES : bs->sample_count;
    double sum = 0.0;
    for (uint32_t i = 0u; i < ED_BS_MAX_SAMPLES; ++i) {
        float w = (i < n && bs->samples[i].enabled) ? out->w[i] : 0.0f;
        if (!isfinite(w) || w < 0.0f) w = 0.0f;
        out->w[i] = w;
        sum += (double)w;
    }

    if (!(sum > 0.0) || !isfinite(sum)) {
        /* Fallback to nearest enabled sample */
        int best = -1;
        double best_d2 = 1e300;
        for (uint32_t i = 0u; i < n; ++i) {
            if (!bs->samples[i].enabled) continue;
            BsPt2 sp = {
                (double)bs_sanitize_coord(bs->samples[i].x, 0.0f),
                (double)bs_sanitize_coord(bs->samples[i].y, 0.0f)
            };
            double d2 = bs_dist2(p, sp);
            if (d2 < best_d2) { best_d2 = d2; best = (int)i; }
        }
        if (best < 0) {
            out->valid = false;
            out->active_count = 0u;
            return;
        }
        out->w[best] = 1.0f;
        out->proj_x = bs_sanitize_coord(bs->samples[best].x, 0.0f);
        out->proj_y = bs_sanitize_coord(bs->samples[best].y, 0.0f);
        out->active_count = 1u;
        out->valid = true;
        return;
    }

    double inv = 1.0 / sum;
    float fsum = 0.0f;
    uint32_t max_i = 0u;
    float max_w = -1.0f;
    for (uint32_t i = 0u; i < n; ++i) {
        float w = (float)((double)out->w[i] * inv);
        if (!isfinite(w) || w < 0.0f) w = 0.0f;
        out->w[i] = w;
        fsum += w;
        if (w > max_w) { max_w = w; max_i = i; }
    }

    /* Absorb residual rounding into the dominant weight so sum == 1.0f */
    float rem = 1.0f - fsum;
    if (isfinite(rem) && out->w[max_i] + rem >= 0.0f) {
        out->w[max_i] += rem;
    }

    uint8_t ac = 0u;
    for (uint32_t i = 0u; i < n; ++i) {
        if (out->w[i] > ED_BS_WEIGHT_EPS) ++ac;
    }
    out->active_count = ac;
    out->valid = true;
}

static bool bs_eval_1d_axis(const EdBlendSpace *bs, BsPt2 p, bool use_y,
                            EdBsWeights *out) {
    uint32_t n = bs->sample_count > ED_BS_MAX_SAMPLES ? ED_BS_MAX_SAMPLES : bs->sample_count;
    uint8_t idx[ED_BS_MAX_SAMPLES];
    double  val[ED_BS_MAX_SAMPLES];
    uint32_t m = 0u;
    for (uint32_t i = 0u; i < n; ++i) {
        if (!bs->samples[i].enabled) continue;
        double v = use_y ? (double)bs_sanitize_coord(bs->samples[i].y, 0.0f)
                         : (double)bs_sanitize_coord(bs->samples[i].x, 0.0f);
        /* Deduplicate identical axis values (keep first) */
        bool dup = false;
        for (uint32_t k = 0u; k < m; ++k) {
            if (fabs(val[k] - v) <= ED_BS_DUP_EPS) { dup = true; break; }
        }
        if (!dup) { idx[m] = (uint8_t)i; val[m] = v; ++m; }
    }
    if (m == 0u) return false;

    for (uint32_t i = 1u; i < m; ++i) {
        uint8_t ki = idx[i];
        double  kv = val[i];
        int j = (int)i - 1;
        while (j >= 0 && val[j] > kv) {
            idx[j + 1] = idx[j];
            val[j + 1] = val[j];
            --j;
        }
        idx[j + 1] = ki;
        val[j + 1] = kv;
    }

    double q = use_y ? p.y : p.x;
    if (m == 1u || q <= val[0]) {
        out->w[idx[0]] = 1.0f;
        out->edge_a = (int8_t)idx[0];
        out->edge_b = (int8_t)idx[0];
        out->outside_hull = (q < val[0] - 1e-6) || (m == 1u && fabs(q - val[0]) > 1e-6);
        out->proj_x = use_y ? 0.0f : (float)val[0];
        out->proj_y = use_y ? (float)val[0] : 0.5f;
    } else if (q >= val[m - 1u]) {
        out->w[idx[m - 1u]] = 1.0f;
        out->edge_a = (int8_t)idx[m - 1u];
        out->edge_b = (int8_t)idx[m - 1u];
        out->outside_hull = (q > val[m - 1u] + 1e-6);
        out->proj_x = use_y ? 0.0f : (float)val[m - 1u];
        out->proj_y = use_y ? (float)val[m - 1u] : 0.5f;
    } else {
        for (uint32_t i = 0u; i + 1u < m; ++i) {
            if (q >= val[i] && q <= val[i + 1u]) {
                double span = val[i + 1u] - val[i];
                double t = (span > 1e-12) ? (q - val[i]) / span : 0.0;
                out->w[idx[i]]      = (float)(1.0 - t);
                out->w[idx[i + 1u]] = (float)t;
                out->edge_a = (int8_t)idx[i];
                out->edge_b = (int8_t)idx[i + 1u];
                out->outside_hull = false;
                out->proj_x = use_y ? 0.0f : (float)q;
                out->proj_y = use_y ? (float)q : 0.5f;
                break;
            }
        }
    }

    bs_finalize_weights(bs, p, out);
    return out->valid;
}

bool ed_blendspace_eval_weights_const(const EdBlendSpace *bs, float x, float y,
                                      EdBsWeights *out) {
    if (!out) return false;
    memset(out, 0, sizeof(*out));
    out->active_tri = -1;
    out->edge_a = -1;
    out->edge_b = -1;
    if (!bs || bs->sample_count == 0u) return false;

    /* If caller forgot to triangulate after mutating samples, build into a
     * local stack copy so this function remains strictly const-safe. */
    EdBlendSpace tmp;
    const EdBlendSpace *src = bs;
    if (bs->mesh_dirty) {
        tmp = *bs;
        ed_blendspace_triangulate(&tmp);
        src = &tmp;
    }

    float sx = bs_sanitize_coord(x, 0.0f);
    float sy = bs_sanitize_coord(y, 0.0f);
    out->query_x = sx;
    out->query_y = sy;
    out->proj_x = sx;
    out->proj_y = sy;
    BsPt2 p = { (double)sx, (double)sy };

    if (src->mode == ED_BS_MODE_1D_SPEED) {
        return bs_eval_1d_axis(src, p, true, out);
    }
    if (src->mode == ED_BS_MODE_1D_STRAFE) {
        return bs_eval_1d_axis(src, p, false, out);
    }

    /* 2D mode: check Delaunay triangles first */
    if (src->tri_count > 0u) {
        int best_tri = -1;
        double best_min = -1e300;
        double bu = 0.0, bv = 0.0, bw = 0.0;

        for (uint32_t ti = 0u; ti < src->tri_count; ++ti) {
            EdBsTri tr = src->tris[ti];
            BsPt2 a = { (double)src->samples[tr.i0].x, (double)src->samples[tr.i0].y };
            BsPt2 b = { (double)src->samples[tr.i1].x, (double)src->samples[tr.i1].y };
            BsPt2 c = { (double)src->samples[tr.i2].x, (double)src->samples[tr.i2].y };
            double area2 = bs_orient2d(a, b, c);
            if (fabs(area2) <= 1e-18) continue;
            double inv = 1.0 / area2;
            double u = bs_orient2d(p, b, c) * inv;
            double v = bs_orient2d(a, p, c) * inv;
            double w = 1.0 - u - v;
            double mn = fmin(u, fmin(v, w));
            if (mn > best_min) {
                best_min = mn;
                best_tri = (int)ti;
                bu = u; bv = v; bw = w;
            }
        }

        if (best_tri >= 0 && best_min >= -1e-7) {
            EdBsTri tr = src->tris[best_tri];
            if (bu < 0.0) bu = 0.0;
            if (bv < 0.0) bv = 0.0;
            if (bw < 0.0) bw = 0.0;
            double s = bu + bv + bw;
            if (s > 0.0) {
                out->w[tr.i0] = (float)(bu / s);
                out->w[tr.i1] = (float)(bv / s);
                out->w[tr.i2] = (float)(bw / s);
            }
            out->active_tri = (int8_t)best_tri;
            out->outside_hull = false;
            out->proj_x = sx;
            out->proj_y = sy;
            bs_finalize_weights(src, p, out);
            return out->valid;
        }

        /* Outside hull: project onto nearest triangulation boundary edge first
         * (preserves collinear hull-edge samples), then convex hull edges. */
        double best_d2 = 1e300;
        double best_t = 0.0;
        BsPt2  best_q = p;
        int    best_a = -1, best_b = -1;

        for (uint32_t ei = 0u; ei < src->boundary_count; ++ei) {
            uint8_t ia = src->boundary[ei].a;
            uint8_t ib = src->boundary[ei].b;
            BsPt2 a = { (double)src->samples[ia].x, (double)src->samples[ia].y };
            BsPt2 b = { (double)src->samples[ib].x, (double)src->samples[ib].y };
            double t = 0.0;
            BsPt2 q;
            double d2 = bs_project_seg(p, a, b, &t, &q);
            if (d2 < best_d2) {
                best_d2 = d2; best_t = t; best_q = q;
                best_a = (int)ia; best_b = (int)ib;
            }
        }

        if (src->hull_count >= 2u) {
            for (uint32_t hi = 0u; hi < src->hull_count; ++hi) {
                uint8_t ia = src->hull[hi];
                uint8_t ib = src->hull[(hi + 1u) % src->hull_count];
                BsPt2 a = { (double)src->samples[ia].x, (double)src->samples[ia].y };
                BsPt2 b = { (double)src->samples[ib].x, (double)src->samples[ib].y };
                double t = 0.0;
                BsPt2 q;
                double d2 = bs_project_seg(p, a, b, &t, &q);
                if (d2 + 1e-12 < best_d2) {
                    best_d2 = d2; best_t = t; best_q = q;
                    best_a = (int)ia; best_b = (int)ib;
                }
            }
        }

        if (best_a >= 0 && best_b >= 0) {
            out->w[best_a] = (float)(1.0 - best_t);
            out->w[best_b] += (float)best_t;
            out->edge_a = (int8_t)best_a;
            out->edge_b = (int8_t)best_b;
            out->proj_x = (float)best_q.x;
            out->proj_y = (float)best_q.y;
            out->outside_hull = true;
            bs_finalize_weights(src, p, out);
            return out->valid;
        }
    }

    /* 0, 1, 2, or collinear unique samples */
    BsPt2 upts[ED_BS_MAX_SAMPLES];
    uint8_t umap[ED_BS_MAX_SAMPLES];
    uint32_t nu = bs_collect_unique(src, upts, umap);
    if (nu == 0u) return false;

    if (nu == 1u) {
        out->w[umap[0]] = 1.0f;
        out->edge_a = (int8_t)umap[0];
        out->edge_b = (int8_t)umap[0];
        out->proj_x = (float)upts[0].x;
        out->proj_y = (float)upts[0].y;
        out->outside_hull = (bs_dist2(p, upts[0]) > 1e-10);
        bs_finalize_weights(src, p, out);
        return out->valid;
    }

    /* Find farthest pair to define the collinear line direction */
    uint32_t fa = 0u, fb = 1u;
    double far_d2 = -1.0;
    for (uint32_t i = 0u; i < nu; ++i) {
        for (uint32_t j = i + 1u; j < nu; ++j) {
            double d2 = bs_dist2(upts[i], upts[j]);
            if (d2 > far_d2) { far_d2 = d2; fa = i; fb = j; }
        }
    }
    double dx = upts[fb].x - upts[fa].x;
    double dy = upts[fb].y - upts[fa].y;

    uint8_t ord[ED_BS_MAX_SAMPLES];
    double  proj[ED_BS_MAX_SAMPLES];
    for (uint32_t i = 0u; i < nu; ++i) {
        ord[i] = (uint8_t)i;
        proj[i] = (upts[i].x - upts[fa].x) * dx + (upts[i].y - upts[fa].y) * dy;
    }
    for (uint32_t i = 1u; i < nu; ++i) {
        uint8_t ko = ord[i];
        double  kp = proj[i];
        int j = (int)i - 1;
        while (j >= 0 && proj[j] > kp) {
            ord[j + 1] = ord[j];
            proj[j + 1] = proj[j];
            --j;
        }
        ord[j + 1] = ko;
        proj[j + 1] = kp;
    }

    double best_d2 = 1e300;
    double best_t = 0.0;
    BsPt2  best_q = upts[ord[0]];
    uint8_t best_a = umap[ord[0]], best_b = umap[ord[1]];
    for (uint32_t i = 0u; i + 1u < nu; ++i) {
        double t = 0.0;
        BsPt2 q;
        double d2 = bs_project_seg(p, upts[ord[i]], upts[ord[i + 1u]], &t, &q);
        if (d2 < best_d2) {
            best_d2 = d2; best_t = t; best_q = q;
            best_a = umap[ord[i]];
            best_b = umap[ord[i + 1u]];
        }
    }
    out->w[best_a] = (float)(1.0 - best_t);
    out->w[best_b] += (float)best_t;
    out->edge_a = (int8_t)best_a;
    out->edge_b = (int8_t)best_b;
    out->proj_x = (float)best_q.x;
    out->proj_y = (float)best_q.y;
    out->outside_hull = (best_d2 > 1e-10);
    bs_finalize_weights(src, p, out);
    return out->valid;
}

bool ed_blendspace_eval_weights(EdBlendSpace *bs, float x, float y,
                                EdBsWeights *out) {
    if (!bs) {
        if (out) { memset(out, 0, sizeof(*out)); out->active_tri = -1; out->edge_a = -1; out->edge_b = -1; }
        return false;
    }
    if (bs->mesh_dirty) ed_blendspace_triangulate(bs);
    return ed_blendspace_eval_weights_const(bs, x, y, out);
}

/* -------------------------------------------------------------------------- */
/* 5. Lifecycle, Seeding, Sample Editing & Step                               */
/* -------------------------------------------------------------------------- */

void ed_blendspace_free_clip(EdClip *clip) {
    if (!clip) return;
    free(clip->keys);
    free(clip->orig_m34);
    free(clip->baked_f16);
    for (uint32_t li = 0u; li < ED_MAX_LAYERS; ++li) {
        free(clip->layers[li].keys);
    }
    memset(clip, 0, sizeof(*clip));
}

void ed_blendspace_init(EdBlendSpace *bs) {
    if (!bs) return;
    memset(bs, 0, sizeof(*bs));
    bs->mode            = ED_BS_MODE_2D;
    bs->rot_mode        = ED_BS_ROT_NLERP;
    bs->preview_enabled = true;
    bs->playing         = true;
    bs->phase_sync      = true;
    bs->spring_enabled  = true;
    bs->auto_orbit      = false;
    bs->cur_x           = 0.0f;
    bs->cur_y           = 0.35f;
    bs->target_x        = 0.0f;
    bs->target_y        = 0.35f;
    bs->spring_freq_hz  = ED_BS_DEFAULT_FREQ_HZ;
    bs->spring_damping  = ED_BS_DEFAULT_DAMPING;
    bs->orbit_speed     = 0.65f;
    bs->blended_dur_s   = 1.0f;
    bs->blended_fps     = ED_BS_DEFAULT_FPS;

    bs->mask.clip_idx   = ED_RIG_CLIP_ATTACK;
    bs->mask.weight     = 1.0f;
    bs->mask.rate_scale = 1.0f;
    bs->mask.point_x    = 0.85f;
    bs->mask.point_y    = 0.55f;
    bs->mask.src        = ED_BS_MASK_SRC_CLIP;
    bs->mask.preset     = ED_BS_MASK_PRESET_UPPER;
    bs->mask.enabled    = false;
    bs->mask.sync_phase = true;

    bs_copy_str(bs->bake.name, sizeof(bs->bake.name), "bs_mix");
    bs->bake.mode         = ED_BS_BAKE_CYCLE;
    bs->bake.ease_smooth  = true;
    bs->bake.include_mask = true;
    bs->bake.frames       = ED_BS_DEFAULT_FRAMES;
    bs->bake.fps          = ED_BS_DEFAULT_FPS;
    bs->bake.start_x      = 0.0f;
    bs->bake.start_y      = 0.0f;
    bs->bake.end_x        = 0.0f;
    bs->bake.end_y        = 1.0f;
    bs->bake_target       = 0;

    bs->selected_sample = 0;
    bs->hovered_sample  = -1;
    bs->drag_kind       = ED_BS_DRAG_NONE;
    bs->seeded_arch     = 0xFFFFFFFFu;
    bs->initialized     = true;

    ed_blendspace_seed_from_rig(bs, NULL);
}

void ed_blendspace_shutdown(EdBlendSpace *bs) {
    if (!bs) return;
    if (bs->has_baked_clip) {
        ed_blendspace_free_clip(&bs->baked_clip);
        bs->has_baked_clip = false;
    }
    bs->drag_kind = ED_BS_DRAG_NONE;
    bs->initialized = false;
}

void ed_blendspace_seed_from_rig(EdBlendSpace *bs, const EdRig *rig) {
    if (!bs) return;
    static const struct {
        uint8_t clip;
        float   x, y;
        const char *fallback;
    } kSeed[4] = {
        { ED_RIG_CLIP_IDLE,    0.00f, 0.00f, "Idle"   },
        { ED_RIG_CLIP_RUN,     0.00f, 1.00f, "Run"    },
        { ED_RIG_CLIP_ATTACK,  0.85f, 0.55f, "Attack" },
        { ED_RIG_CLIP_HIT,    -0.85f, 0.35f, "Hit"    },
    };

    bs->sample_count = 0u;
    for (uint32_t i = 0u; i < 4u; ++i) {
        EdBsSample *s = &bs->samples[i];
        memset(s, 0, sizeof(*s));
        const char *nm = (rig && rig->clips[kSeed[i].clip].name[0] != '\0')
                       ? rig->clips[kSeed[i].clip].name
                       : kSeed[i].fallback;
        bs_copy_str(s->label, sizeof(s->label), nm);
        s->x            = kSeed[i].x;
        s->y            = kSeed[i].y;
        s->rate_scale   = 1.0f;
        s->phase_offset = 0.0f;
        s->clip_idx     = kSeed[i].clip;
        s->enabled      = 1u;
        s->sync_phase   = 1u;
        bs->sample_count++;
    }

    bs->selected_sample = 0;
    bs->hovered_sample  = -1;
    bs->drag_kind       = ED_BS_DRAG_NONE;
    bs->mesh_dirty      = true;
    ed_blendspace_triangulate(bs);
    ed_blendspace_eval_weights(bs, bs->cur_x, bs->cur_y, &bs->weights);

    if (rig) {
        bs->seeded_arch  = rig->arch;
        bs->seeded_bones = rig->bone_count;
        if (bs->mask.preset != ED_BS_MASK_PRESET_CUSTOM) {
            bs->mask.bone_mask = ed_blendspace_auto_mask(rig, bs->mask.preset);
        }
        bs->bake.fps = bs_clip_fps(rig, ED_RIG_CLIP_RUN);
    } else {
        bs->seeded_arch  = 0xFFFFFFFFu;
        bs->seeded_bones = 0u;
    }
}

int ed_blendspace_add_sample(EdBlendSpace *bs, const char *label,
                             uint8_t clip_idx, float x, float y) {
    if (!bs || bs->sample_count >= ED_BS_MAX_SAMPLES) return -1;
    uint32_t idx = bs->sample_count++;
    EdBsSample *s = &bs->samples[idx];
    memset(s, 0, sizeof(*s));
    uint8_t ci = (clip_idx < BCR_CLIP_COUNT) ? clip_idx : 0u;
    if (label && label[0] != '\0') {
        bs_copy_str(s->label, sizeof(s->label), label);
    } else {
        snprintf(s->label, sizeof(s->label), "%s %u", bs_default_clip_name(ci), idx + 1u);
    }
    s->x            = bs_clampf(x, ED_BS_X_MIN, ED_BS_X_MAX);
    s->y            = bs_clampf(y, ED_BS_Y_MIN, ED_BS_Y_MAX);
    s->rate_scale   = 1.0f;
    s->phase_offset = 0.0f;
    s->clip_idx     = ci;
    s->enabled      = 1u;
    s->sync_phase   = 1u;
    bs->selected_sample = (int8_t)idx;
    bs->mesh_dirty = true;
    ed_blendspace_triangulate(bs);
    ed_blendspace_eval_weights(bs, bs->cur_x, bs->cur_y, &bs->weights);
    return (int)idx;
}

bool ed_blendspace_remove_sample(EdBlendSpace *bs, uint32_t idx) {
    if (!bs || idx >= bs->sample_count || bs->sample_count <= 1u) return false;
    for (uint32_t i = idx; i + 1u < bs->sample_count; ++i) {
        bs->samples[i] = bs->samples[i + 1u];
    }
    bs->sample_count--;
    memset(&bs->samples[bs->sample_count], 0, sizeof(EdBsSample));
    if (bs->selected_sample >= (int8_t)bs->sample_count) {
        bs->selected_sample = (int8_t)bs->sample_count - 1;
    }
    bs->hovered_sample = -1;
    bs->drag_kind = ED_BS_DRAG_NONE;
    bs->mesh_dirty = true;
    ed_blendspace_triangulate(bs);
    ed_blendspace_eval_weights(bs, bs->cur_x, bs->cur_y, &bs->weights);
    return true;
}

bool ed_blendspace_move_sample(EdBlendSpace *bs, uint32_t idx, float x, float y) {
    if (!bs || idx >= bs->sample_count) return false;
    bs->samples[idx].x = bs_clampf(x, ED_BS_X_MIN, ED_BS_X_MAX);
    bs->samples[idx].y = bs_clampf(y, ED_BS_Y_MIN, ED_BS_Y_MAX);
    bs->mesh_dirty = true;
    ed_blendspace_triangulate(bs);
    ed_blendspace_eval_weights(bs, bs->cur_x, bs->cur_y, &bs->weights);
    return true;
}

void ed_blendspace_set_cursor(EdBlendSpace *bs, float x, float y, bool snap) {
    if (!bs) return;
    float cx = bs_clampf(x, ED_BS_X_MIN, ED_BS_X_MAX);
    float cy = bs_clampf(y, ED_BS_Y_MIN, ED_BS_Y_MAX);
    if (bs->mode == ED_BS_MODE_1D_SPEED)  cx = 0.0f;
    if (bs->mode == ED_BS_MODE_1D_STRAFE) cy = 0.5f;
    bs->target_x = cx;
    bs->target_y = cy;
    if (snap || !bs->spring_enabled) {
        bs->cur_x = cx;
        bs->cur_y = cy;
        bs->vel_x = 0.0f;
        bs->vel_y = 0.0f;
        ed_blendspace_eval_weights(bs, bs->cur_x, bs->cur_y, &bs->weights);
    }
}

static void bs_compute_blended_timing(const EdBlendSpace *bs, const EdRig *rig,
                                      const EdBsWeights *w,
                                      float *out_dur_s, float *out_fps) {
    float dur = 0.0f;
    float fps = 0.0f;
    float wsum = 0.0f;
    uint32_t n = bs->sample_count > ED_BS_MAX_SAMPLES ? ED_BS_MAX_SAMPLES : bs->sample_count;
    for (uint32_t i = 0u; i < n; ++i) {
        float wi = w->w[i];
        if (wi <= ED_BS_WEIGHT_EPS) continue;
        float rate = bs_clampf(bs->samples[i].rate_scale, 0.05f, 8.0f);
        dur  += wi * (bs_clip_duration_s(rig, bs->samples[i].clip_idx) / rate);
        fps  += wi * bs_clip_fps(rig, bs->samples[i].clip_idx);
        wsum += wi;
    }
    if (wsum > 1e-5f) {
        dur /= wsum;
        fps /= wsum;
    } else {
        dur = 1.0f;
        fps = ED_BS_DEFAULT_FPS;
    }
    if (!isfinite(dur) || dur < 1.0f / 120.0f) dur = 1.0f;
    if (!isfinite(fps) || fps < 1.0f)          fps = ED_BS_DEFAULT_FPS;
    if (out_dur_s) *out_dur_s = dur;
    if (out_fps)   *out_fps   = fps;
}

void ed_blendspace_step(EdBlendSpace *bs, const EdRig *rig, float dt) {
    if (!bs) return;
    if (!isfinite(dt) || dt < 0.0f) dt = 0.0f;
    if (dt > 0.25f) dt = 0.25f;

    /* Smooth Lissajous auto-orbit sweeping across Idle, Run, Attack, Hit */
    if (bs->auto_orbit && bs->drag_kind != ED_BS_DRAG_CURSOR) {
        float spd = bs_clampf(bs->orbit_speed, 0.05f, 4.0f);
        bs->orbit_time_s += dt * spd;
        if (bs->orbit_time_s > 10000.0f) bs->orbit_time_s = fmodf(bs->orbit_time_s, ED_BS_TAU * 2.0f);
        float t = bs->orbit_time_s;
        if (bs->mode == ED_BS_MODE_1D_SPEED) {
            bs->target_x = 0.0f;
            bs->target_y = 0.5f + 0.48f * sinf(t);
        } else if (bs->mode == ED_BS_MODE_1D_STRAFE) {
            bs->target_x = 0.85f * sinf(t);
            bs->target_y = 0.5f;
        } else {
            bs->target_x = 0.72f * sinf(t);
            bs->target_y = 0.48f + 0.44f * sinf(t * 2.0f - 0.5f * ED_BS_PI);
            bs->target_y = bs_clampf(bs->target_y, ED_BS_Y_MIN, ED_BS_Y_MAX);
        }
    }

    if (bs->mode == ED_BS_MODE_1D_SPEED)  bs->target_x = 0.0f;
    if (bs->mode == ED_BS_MODE_1D_STRAFE) bs->target_y = 0.5f;

    if (bs->spring_enabled && dt > 0.0f) {
        bs_spring_step_1d(&bs->cur_x, &bs->vel_x, bs->target_x,
                          bs->spring_freq_hz, bs->spring_damping, dt);
        bs_spring_step_1d(&bs->cur_y, &bs->vel_y, bs->target_y,
                          bs->spring_freq_hz, bs->spring_damping, dt);
        bs->cur_x = bs_clampf(bs->cur_x, ED_BS_X_MIN, ED_BS_X_MAX);
        bs->cur_y = bs_clampf(bs->cur_y, ED_BS_Y_MIN, ED_BS_Y_MAX);
    } else if (!bs->spring_enabled) {
        bs->cur_x = bs->target_x;
        bs->cur_y = bs->target_y;
        bs->vel_x = 0.0f;
        bs->vel_y = 0.0f;
    }

    ed_blendspace_eval_weights(bs, bs->cur_x, bs->cur_y, &bs->weights);
    bs_compute_blended_timing(bs, rig, &bs->weights, &bs->blended_dur_s, &bs->blended_fps);

    if (bs->playing && dt > 0.0f) {
        bs->phase = bs_frac01(bs->phase + dt / bs->blended_dur_s);
        bs->free_time_s += dt;
        if (bs->free_time_s > 86400.0f) bs->free_time_s = fmodf(bs->free_time_s, 3600.0f);
    }
}

/* -------------------------------------------------------------------------- */
/* 6. Bone-Mask Auto-Detection                                                */
/* -------------------------------------------------------------------------- */

static bool bs_is_lower_name(const char *nm) {
    return bs_str_icontains(nm, "leg")    || bs_str_icontains(nm, "thigh") ||
           bs_str_icontains(nm, "calf")   || bs_str_icontains(nm, "shin")  ||
           bs_str_icontains(nm, "knee")   || bs_str_icontains(nm, "foot")  ||
           bs_str_icontains(nm, "ankle")  || bs_str_icontains(nm, "toe")   ||
           bs_str_icontains(nm, "hoof")   || bs_str_icontains(nm, "paw")   ||
           bs_str_icontains(nm, "hind")   || bs_str_icontains(nm, "tibia") ||
           bs_str_icontains(nm, "femur")  || bs_str_icontains(nm, "pelvis")||
           bs_str_icontains(nm, "hip")    || bs_str_icontains(nm, "tail")  ||
           bs_str_icontains(nm, "root");
}

static bool bs_is_head_name(const char *nm) {
    return bs_str_icontains(nm, "head")   || bs_str_icontains(nm, "neck")  ||
           bs_str_icontains(nm, "jaw")    || bs_str_icontains(nm, "skull") ||
           bs_str_icontains(nm, "snout")  || bs_str_icontains(nm, "horn")  ||
           bs_str_icontains(nm, "ear")    || bs_str_icontains(nm, "antler")||
           bs_str_icontains(nm, "mandible");
}

static bool bs_is_spine_name(const char *nm) {
    return bs_str_icontains(nm, "spine")  || bs_str_icontains(nm, "chest") ||
           bs_str_icontains(nm, "torso")  || bs_str_icontains(nm, "rib")   ||
           bs_str_icontains(nm, "thorax");
}

static bool bs_is_arm_name(const char *nm) {
    return bs_str_icontains(nm, "arm")    || bs_str_icontains(nm, "clav")  ||
           bs_str_icontains(nm, "should") || bs_str_icontains(nm, "elbow") ||
           bs_str_icontains(nm, "wrist")  || bs_str_icontains(nm, "hand")  ||
           bs_str_icontains(nm, "finger") || bs_str_icontains(nm, "claw")  ||
           bs_str_icontains(nm, "wing")   || bs_str_icontains(nm, "weapon")||
           bs_str_icontains(nm, "prop")   || bs_str_icontains(nm, "blade") ||
           bs_str_icontains(nm, "shield") || bs_str_icontains(nm, "bow");
}

uint32_t ed_blendspace_auto_mask(const EdRig *rig, EdBsMaskPreset preset) {
    if (!rig || rig->bone_count == 0u) return 0u;
    uint32_t bc = rig->bone_count > ED_MAX_BONES ? ED_MAX_BONES : rig->bone_count;
    uint32_t mask = 0u;

    for (uint32_t b = 0u; b < bc; ++b) {
        const EdBone *bn = &rig->bones[b];
        bool is_head  = (bn->role == ED_ROLE_HEAD) || (b == rig->head_bone && b > 0u) ||
                        bs_is_head_name(bn->name);
        bool is_spine = (bn->role == ED_ROLE_SPINE) || bs_is_spine_name(bn->name);
        bool is_arm   = (bn->role == ED_ROLE_WING) || (bn->role == ED_ROLE_PROP) ||
                        bs_is_arm_name(bn->name);
        bool is_lower = (bn->role == ED_ROLE_ROOT) || (bn->role == ED_ROLE_FOOT) ||
                        (bn->role == ED_ROLE_TAIL) || bs_is_lower_name(bn->name);

        if (preset == ED_BS_MASK_PRESET_HEAD) {
            if (is_head && !is_lower) mask |= (1u << b);
        } else if (preset == ED_BS_MASK_PRESET_SPINE) {
            if ((is_spine || is_head) && !is_lower) mask |= (1u << b);
        } else {
            if ((is_spine || is_head || is_arm) && !is_lower) mask |= (1u << b);
        }
    }

    /* Propagate upper-body mask to non-lower descendants of masked bones */
    if (preset == ED_BS_MASK_PRESET_UPPER || preset == ED_BS_MASK_PRESET_HEAD) {
        for (uint32_t pass = 0u; pass < 4u; ++pass) {
            bool changed = false;
            for (uint32_t b = 0u; b < bc; ++b) {
                if (mask & (1u << b)) continue;
                int16_t p = rig->bones[b].parent;
                if (p < 0 || (uint32_t)p >= bc) continue;
                if (!(mask & (1u << (uint32_t)p))) continue;
                const EdBone *bn = &rig->bones[b];
                if (bn->role == ED_ROLE_FOOT || bn->role == ED_ROLE_TAIL ||
                    bn->role == ED_ROLE_ROOT || bs_is_lower_name(bn->name)) {
                    continue;
                }
                mask |= (1u << b);
                changed = true;
            }
            if (!changed) break;
        }
    }

    return mask & ED_BS_ALL_BONES_MASK;
}

uint32_t ed_blendspace_auto_upper_mask(const EdRig *rig) {
    return ed_blendspace_auto_mask(rig, ED_BS_MASK_PRESET_UPPER);
}

/* -------------------------------------------------------------------------- */
/* 7. Quaternion, Matrix & Pose Blending                                      */
/* -------------------------------------------------------------------------- */

static inline float bs_q_dot(const float a[4], const float b[4]) {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2] + a[3] * b[3];
}

static void bs_q_norm(float q[4], const float fallback[4]) {
    double l2 = (double)q[0] * q[0] + (double)q[1] * q[1] +
                (double)q[2] * q[2] + (double)q[3] * q[3];
    if (isfinite(l2) && l2 > 1e-20) {
        float inv = (float)(1.0 / sqrt(l2));
        q[0] *= inv; q[1] *= inv; q[2] *= inv; q[3] *= inv;
    } else if (fallback) {
        q[0] = fallback[0]; q[1] = fallback[1]; q[2] = fallback[2]; q[3] = fallback[3];
    } else {
        q[0] = 0.0f; q[1] = 0.0f; q[2] = 0.0f; q[3] = 1.0f;
    }
}

static void bs_q_slerp_short(const float a_in[4], const float b_in[4],
                             float t, float out[4]) {
    float a[4] = { a_in[0], a_in[1], a_in[2], a_in[3] };
    float b[4] = { b_in[0], b_in[1], b_in[2], b_in[3] };
    bs_q_norm(a, NULL);
    bs_q_norm(b, a);

    float d = bs_q_dot(a, b);
    if (d < 0.0f) {
        d = -d;
        b[0] = -b[0]; b[1] = -b[1]; b[2] = -b[2]; b[3] = -b[3];
    }
    float u = bs_clampf(t, 0.0f, 1.0f);
    if (d > 0.9995f) {
        out[0] = a[0] + (b[0] - a[0]) * u;
        out[1] = a[1] + (b[1] - a[1]) * u;
        out[2] = a[2] + (b[2] - a[2]) * u;
        out[3] = a[3] + (b[3] - a[3]) * u;
        bs_q_norm(out, a);
        return;
    }
    if (d > 1.0f) d = 1.0f;
    float theta = acosf(d);
    float sin_t = sinf(theta);
    if (fabsf(sin_t) < 1e-6f) {
        out[0] = a[0]; out[1] = a[1]; out[2] = a[2]; out[3] = a[3];
        return;
    }
    float wa = sinf((1.0f - u) * theta) / sin_t;
    float wb = sinf(u * theta) / sin_t;
    out[0] = wa * a[0] + wb * b[0];
    out[1] = wa * a[1] + wb * b[1];
    out[2] = wa * a[2] + wb * b[2];
    out[3] = wa * a[3] + wb * b[3];
    bs_q_norm(out, a);
}

static EdMat34 bs_m34_mul(const EdMat34 *a, const EdMat34 *b) {
    EdMat34 o;
    for (int r = 0; r < 3; ++r) {
        const float *ar = &a->r[r * 4];
        o.r[r * 4 + 0] = ar[0] * b->r[0] + ar[1] * b->r[4] + ar[2] * b->r[8];
        o.r[r * 4 + 1] = ar[0] * b->r[1] + ar[1] * b->r[5] + ar[2] * b->r[9];
        o.r[r * 4 + 2] = ar[0] * b->r[2] + ar[1] * b->r[6] + ar[2] * b->r[10];
        o.r[r * 4 + 3] = ar[0] * b->r[3] + ar[1] * b->r[7] + ar[2] * b->r[11] + ar[3];
    }
    return o;
}

static EdKeyTrks bs_key_ident(void) {
    EdKeyTrks k;
    memset(&k, 0, sizeof(k));
    k.q[3] = 1.0f;
    k.s[0] = 1.0f; k.s[1] = 1.0f; k.s[2] = 1.0f; k.s[3] = 1.0f;
    k.ease_cp[0] = 0.42f; k.ease_cp[1] = 0.0f;
    k.ease_cp[2] = 0.58f; k.ease_cp[3] = 1.0f;
    k.flags  = ED_KF_DIRTY;
    k.interp = ED_INTERP_SLERP;
    k.ease   = ED_EASE_LINEAR;
    return k;
}

static void bs_fk_full(const EdRig *rig, EdPoseSample *pose) {
    uint32_t bc = rig->bone_count > ED_MAX_BONES ? ED_MAX_BONES : rig->bone_count;
    /* Detect uninitialized topo[] (e.g. synthetic test rigs) */
    uint32_t seen = 0u;
    bool topo_ok = true;
    for (uint32_t ti = 0u; ti < bc; ++ti) {
        uint32_t b = rig->topo[ti];
        if (b >= bc || (seen & (1u << b))) { topo_ok = false; break; }
        seen |= (1u << b);
    }
    for (uint32_t ti = 0u; ti < bc; ++ti) {
        uint32_t b = topo_ok ? rig->topo[ti] : ti;
        int16_t p = rig->bones[b].parent;
        EdMat34 d;
        ed_rig_mat34_compose(&pose->local[b], &d);
        EdMat34 bd = bs_m34_mul(&rig->bones[b].bind_local, &d);
        if (p >= 0 && (uint32_t)p < bc) {
            pose->model[b] = bs_m34_mul(&pose->model[p], &bd);
        } else {
            pose->model[b] = bd;
        }
        pose->skin[b] = bs_m34_mul(&pose->model[b], &rig->bones[b].inv_bind);
    }
}

static float bs_sample_frame_f(const EdRig *rig, uint32_t clip_idx,
                               bool synced, float phase01, float phase_off,
                               float free_time_s, float rate_scale) {
    if (!rig || clip_idx >= BCR_CLIP_COUNT) return 0.0f;
    const EdClip *c = &rig->clips[clip_idx];
    if (c->frames <= 1u) return 0.0f;
    float rate = bs_clampf(rate_scale, 0.05f, 8.0f);
    if (synced) {
        float u = bs_frac01(phase01 + phase_off);
        return c->loop ? (u * (float)c->frames) : (u * (float)(c->frames - 1u));
    }
    float fps = bs_clip_fps(rig, clip_idx);
    float ff = free_time_s * fps * rate + phase_off * (float)c->frames;
    if (!isfinite(ff)) return 0.0f;
    if (c->loop) {
        ff = fmodf(ff, (float)c->frames);
        if (ff < 0.0f) ff += (float)c->frames;
        return ff;
    }
    return bs_clampf(ff, 0.0f, (float)(c->frames - 1u));
}

static bool bs_eval_layer_local(const EdBlendSpace *bs, const EdRig *rig,
                                const EdBsWeights *w, float phase01,
                                float free_time_s, EdKeyTrks out_local[ED_MAX_BONES]) {
    uint32_t bc = rig->bone_count > ED_MAX_BONES ? ED_MAX_BONES : rig->bone_count;
    uint32_t n  = bs->sample_count > ED_BS_MAX_SAMPLES ? ED_BS_MAX_SAMPLES : bs->sample_count;

    /* Gather active samples sorted by descending weight (dominant anchors quat hemisphere) */
    uint8_t  act_idx[ED_BS_MAX_SAMPLES];
    float    act_w[ED_BS_MAX_SAMPLES];
    uint32_t na = 0u;
    for (uint32_t i = 0u; i < n; ++i) {
        if (w->w[i] > ED_BS_WEIGHT_EPS && bs->samples[i].enabled) {
            act_idx[na] = (uint8_t)i;
            act_w[na]   = w->w[i];
            ++na;
        }
    }
    if (na == 0u) {
        for (uint32_t b = 0u; b < bc; ++b) out_local[b] = bs_key_ident();
        return false;
    }

    for (uint32_t i = 1u; i < na; ++i) {
        uint8_t ki = act_idx[i];
        float   kw = act_w[i];
        int j = (int)i - 1;
        while (j >= 0 && act_w[j] < kw) {
            act_idx[j + 1] = act_idx[j];
            act_w[j + 1]   = act_w[j];
            --j;
        }
        act_idx[j + 1] = ki;
        act_w[j + 1]   = kw;
    }

    /* Evaluate each active sample pose (dedup identical clip+frame_f) */
    EdPoseSample poses[ED_BS_MAX_SAMPLES];
    uint8_t      eval_clip[ED_BS_MAX_SAMPLES];
    float        eval_ff[ED_BS_MAX_SAMPLES];
    for (uint32_t k = 0u; k < na; ++k) {
        const EdBsSample *s = &bs->samples[act_idx[k]];
        uint8_t ci = (s->clip_idx < BCR_CLIP_COUNT) ? s->clip_idx : 0u;
        bool sync = bs->phase_sync && (s->sync_phase != 0u);
        float ff = bs_sample_frame_f(rig, ci, sync, phase01, s->phase_offset,
                                     free_time_s, s->rate_scale);
        eval_clip[k] = ci;
        eval_ff[k]   = ff;
        bool reused = false;
        for (uint32_t prev = 0u; prev < k; ++prev) {
            if (eval_clip[prev] == ci && fabsf(eval_ff[prev] - ff) < 1e-5f) {
                poses[k] = poses[prev];
                reused = true;
                break;
            }
        }
        if (!reused) {
            ed_rig_eval_pose_at(rig, ci, ff, &poses[k]);
        }
    }

    /* Fast path: single dominant sample */
    if (na == 1u) {
        for (uint32_t b = 0u; b < bc; ++b) {
            out_local[b] = poses[0].local[b];
            bs_q_norm(out_local[b].q, NULL);
            out_local[b].t[3] = 0.0f;
            out_local[b].s[3] = 1.0f;
            out_local[b].k[3] = 0.0f;
            out_local[b].flags |= ED_KF_DIRTY;
        }
        return true;
    }

    float wsum = 0.0f;
    for (uint32_t k = 0u; k < na; ++k) wsum += act_w[k];
    float inv_w = (wsum > 1e-8f) ? (1.0f / wsum) : 1.0f;

    for (uint32_t b = 0u; b < bc; ++b) {
        EdKeyTrks dst = bs_key_ident();
        dst.s[0] = 0.0f; dst.s[1] = 0.0f; dst.s[2] = 0.0f;

        float q_ref[4] = {
            poses[0].local[b].q[0], poses[0].local[b].q[1],
            poses[0].local[b].q[2], poses[0].local[b].q[3]
        };
        bs_q_norm(q_ref, NULL);

        float q_acc[4] = { 0.0f, 0.0f, 0.0f, 0.0f };
        float w_acc = 0.0f;

        for (uint32_t k = 0u; k < na; ++k) {
            float wk = act_w[k] * inv_w;
            const EdKeyTrks *lk = &poses[k].local[b];
            dst.t[0] += wk * lk->t[0];
            dst.t[1] += wk * lk->t[1];
            dst.t[2] += wk * lk->t[2];
            dst.s[0] += wk * lk->s[0];
            dst.s[1] += wk * lk->s[1];
            dst.s[2] += wk * lk->s[2];
            dst.k[0] += wk * lk->k[0];
            dst.k[1] += wk * lk->k[1];
            dst.k[2] += wk * lk->k[2];

            float qk[4] = { lk->q[0], lk->q[1], lk->q[2], lk->q[3] };
            bs_q_norm(qk, q_ref);

            if (bs->rot_mode == ED_BS_ROT_SLERP) {
                if (k == 0u) {
                    q_acc[0] = qk[0]; q_acc[1] = qk[1];
                    q_acc[2] = qk[2]; q_acc[3] = qk[3];
                    w_acc = wk;
                } else {
                    float next_w = w_acc + wk;
                    float alpha = (next_w > 1e-8f) ? (wk / next_w) : 0.0f;
                    float q_tmp[4];
                    bs_q_slerp_short(q_acc, qk, alpha, q_tmp);
                    q_acc[0] = q_tmp[0]; q_acc[1] = q_tmp[1];
                    q_acc[2] = q_tmp[2]; q_acc[3] = q_tmp[3];
                    w_acc = next_w;
                }
            } else {
                /* Shortest-path hemisphere-aligned NLERP */
                if (bs_q_dot(q_ref, qk) < 0.0f) {
                    qk[0] = -qk[0]; qk[1] = -qk[1];
                    qk[2] = -qk[2]; qk[3] = -qk[3];
                }
                q_acc[0] += wk * qk[0];
                q_acc[1] += wk * qk[1];
                q_acc[2] += wk * qk[2];
                q_acc[3] += wk * qk[3];
            }
        }

        bs_q_norm(q_acc, q_ref);
        dst.q[0] = q_acc[0]; dst.q[1] = q_acc[1];
        dst.q[2] = q_acc[2]; dst.q[3] = q_acc[3];
        dst.t[3] = 0.0f;
        dst.s[3] = 1.0f;
        dst.k[3] = 0.0f;
        out_local[b] = dst;
    }
    return true;
}

bool ed_blendspace_eval_pose_at(const EdBlendSpace *bs, const EdRig *rig,
                                float x, float y, float phase01,
                                float free_time_s, bool apply_mask,
                                EdPoseSample *out) {
    if (!out) return false;
    memset(out, 0, sizeof(*out));
    if (!bs || !rig || rig->bone_count == 0u) return false;

    uint32_t bc = rig->bone_count > ED_MAX_BONES ? ED_MAX_BONES : rig->bone_count;
    out->bone_count = bc;
    out->valid_mask = (bc >= 32u) ? 0xFFFFFFFFu : ((1u << bc) - 1u);

    EdBsWeights w;
    if (!ed_blendspace_eval_weights_const(bs, x, y, &w)) {
        for (uint32_t b = 0u; b < bc; ++b) out->local[b] = bs_key_ident();
        bs_fk_full(rig, out);
        return false;
    }

    float ph = bs_frac01(phase01);
    float ft = isfinite(free_time_s) ? free_time_s : 0.0f;
    bs_eval_layer_local(bs, rig, &w, ph, ft, out->local);

    /* Optional upper-body / bone-mask split */
    if (apply_mask && bs->mask.enabled && bs->mask.bone_mask != 0u &&
        bs->mask.weight > ED_BS_WEIGHT_EPS) {
        float mw = bs_clampf(bs->mask.weight, 0.0f, 1.0f);
        EdKeyTrks upper_local[ED_MAX_BONES];
        bool have_upper = false;

        if (bs->mask.src == ED_BS_MASK_SRC_POINT) {
            EdBsWeights uw;
            if (ed_blendspace_eval_weights_const(bs, bs->mask.point_x, bs->mask.point_y, &uw)) {
                have_upper = bs_eval_layer_local(bs, rig, &uw, ph, ft, upper_local);
            }
        } else {
            uint8_t ci = (bs->mask.clip_idx < BCR_CLIP_COUNT) ? bs->mask.clip_idx : 0u;
            float ff = bs_sample_frame_f(rig, ci, bs->mask.sync_phase, ph, 0.0f,
                                         ft, bs->mask.rate_scale);
            EdPoseSample up;
            ed_rig_eval_pose_at(rig, ci, ff, &up);
            for (uint32_t b = 0u; b < bc; ++b) upper_local[b] = up.local[b];
            have_upper = true;
        }

        if (have_upper) {
            for (uint32_t b = 0u; b < bc; ++b) {
                if (!(bs->mask.bone_mask & (1u << b))) continue;
                EdKeyTrks *dst = &out->local[b];
                const EdKeyTrks *src = &upper_local[b];
                for (int i = 0; i < 3; ++i) {
                    dst->t[i] = bs_lerpf(dst->t[i], src->t[i], mw);
                    dst->s[i] = bs_lerpf(dst->s[i], src->s[i], mw);
                    dst->k[i] = bs_lerpf(dst->k[i], src->k[i], mw);
                }
                float qm[4];
                bs_q_slerp_short(dst->q, src->q, mw, qm);
                dst->q[0] = qm[0]; dst->q[1] = qm[1];
                dst->q[2] = qm[2]; dst->q[3] = qm[3];
                dst->flags |= ED_KF_DIRTY;
            }
        }
    }

    bs_fk_full(rig, out);
    return true;
}

bool ed_blendspace_eval_pose(const EdBlendSpace *bs, const EdRig *rig,
                             EdPoseSample *out) {
    if (!bs) {
        if (out) memset(out, 0, sizeof(*out));
        return false;
    }
    return ed_blendspace_eval_pose_at(bs, rig, bs->cur_x, bs->cur_y,
                                      bs->phase, bs->free_time_s, true, out);
}

/* -------------------------------------------------------------------------- */
/* 8. 1-Click Bake to New Clip                                                */
/* -------------------------------------------------------------------------- */

bool ed_blendspace_bake_clip(const EdBlendSpace *bs, const EdRig *rig,
                             const EdBsBakeCfg *cfg_in, EdClip *out_clip) {
    if (!bs || !rig || !out_clip) return false;
    if (rig->bone_count == 0u || rig->bone_count > ED_MAX_BONES) return false;

    EdBsBakeCfg cfg = cfg_in ? *cfg_in : bs->bake;
    const uint32_t bc = rig->bone_count;

    /* Resolve auto fps/frames from current blended timing */
    EdBsWeights w0;
    float ref_x = (cfg.mode == ED_BS_BAKE_TRANSITION) ? cfg.start_x : bs->cur_x;
    float ref_y = (cfg.mode == ED_BS_BAKE_TRANSITION) ? cfg.start_y : bs->cur_y;
    if (!ed_blendspace_eval_weights_const(bs, ref_x, ref_y, &w0)) return false;

    float auto_dur = 1.0f, auto_fps = ED_BS_DEFAULT_FPS;
    bs_compute_blended_timing(bs, rig, &w0, &auto_dur, &auto_fps);

    float fps = (isfinite(cfg.fps) && cfg.fps >= 1.0f && cfg.fps <= 240.0f)
              ? cfg.fps : auto_fps;
    uint32_t frames = cfg.frames;
    if (frames == 0u) {
        int est = (int)lroundf(auto_dur * fps);
        if (est < 8) est = 8;
        if (est > 120) est = 120;
        frames = (uint32_t)est;
    }
    if (frames < 2u) frames = 2u;
    if (frames > ED_RIG_MAX_CLIP_FRAMES) frames = ED_RIG_MAX_CLIP_FRAMES;

    size_t n_keys = (size_t)frames * (size_t)bc;
    size_t n_mats = n_keys * 12u;

    EdClip c;
    memset(&c, 0, sizeof(c));
    c.keys      = (EdKeyTrks *)calloc(n_keys, sizeof(EdKeyTrks));
    c.orig_m34  = (float *)calloc(n_mats, sizeof(float));
    c.baked_f16 = (uint16_t *)calloc(n_mats, sizeof(uint16_t));
    if (!c.keys || !c.orig_m34 || !c.baked_f16) {
        ed_blendspace_free_clip(&c);
        return false;
    }

    if (cfg.name[0] != '\0') {
        bs_copy_str(c.name, sizeof(c.name), cfg.name);
    } else {
        bs_copy_str(c.name, sizeof(c.name),
                    cfg.mode == ED_BS_BAKE_TRANSITION ? "bs_trans" : "bs_mix");
    }
    c.frames         = frames;
    c.fps            = fps;
    c.loop           = (cfg.mode == ED_BS_BAKE_CYCLE) ? 1u : 0u;
    c.dirty          = 1u;
    c.layer_count    = 1u;
    c.mod_speed      = 1.0f;
    c.mod_exaggerate = 1.0f;
    bs_copy_str(c.layers[0].name, sizeof(c.layers[0].name), "Base");
    c.layers[0].bone_mask = ED_BS_ALL_BONES_MASK;
    c.layers[0].weight    = 1.0f;
    c.layers[0].kind      = ED_LAYER_KIND_BASE;

    /* Blend treadmill velocity for cycle bakes */
    for (uint32_t i = 0u; i < bs->sample_count && i < ED_BS_MAX_SAMPLES; ++i) {
        if (w0.w[i] <= ED_BS_WEIGHT_EPS) continue;
        uint8_t ci = bs->samples[i].clip_idx;
        if (ci >= BCR_CLIP_COUNT) continue;
        for (int a = 0; a < 3; ++a) {
            c.treadmill_vel[a] += w0.w[i] * rig->clips[ci].treadmill_vel[a];
        }
    }

    float prev_q[ED_MAX_BONES][4];
    memset(prev_q, 0, sizeof(prev_q));

    float phase_acc = 0.0f;
    for (uint32_t f = 0u; f < frames; ++f) {
        float px = bs->cur_x;
        float py = bs->cur_y;
        float ph = 0.0f;
        float ft = (float)f / fps;

        if (cfg.mode == ED_BS_BAKE_CYCLE) {
            /* Half-open loop: 0..N-1 maps to [0, 1) */
            ph = (float)f / (float)frames;
        } else {
            float u = (float)f / (float)(frames - 1u);
            float eu = cfg.ease_smooth ? bs_smoothstep01(u) : u;
            px = bs_lerpf(cfg.start_x, cfg.end_x, eu);
            py = bs_lerpf(cfg.start_y, cfg.end_y, eu);
            ph = bs_frac01(phase_acc);
            if (f + 1u < frames) {
                EdBsWeights wf;
                float dur_f = 1.0f;
                if (ed_blendspace_eval_weights_const(bs, px, py, &wf)) {
                    bs_compute_blended_timing(bs, rig, &wf, &dur_f, NULL);
                }
                phase_acc += (1.0f / fps) / dur_f;
            }
        }

        EdPoseSample pose;
        ed_blendspace_eval_pose_at(bs, rig, px, py, ph, ft, cfg.include_mask, &pose);

        for (uint32_t b = 0u; b < bc; ++b) {
            EdKeyTrks k = pose.local[b];
            /* Enforce quaternion hemisphere continuity across baked frames */
            if (f > 0u && bs_q_dot(prev_q[b], k.q) < 0.0f) {
                k.q[0] = -k.q[0]; k.q[1] = -k.q[1];
                k.q[2] = -k.q[2]; k.q[3] = -k.q[3];
            }
            prev_q[b][0] = k.q[0]; prev_q[b][1] = k.q[1];
            prev_q[b][2] = k.q[2]; prev_q[b][3] = k.q[3];

            k.tick   = (int32_t)f * ED_ANIM_TPF;
            k.flags  = ED_KF_DIRTY;
            k.interp = ED_INTERP_SLERP;
            k.kind   = ED_KK_NORMAL;
            k.ease   = ED_EASE_LINEAR;
            k.ease_cp[0] = 0.42f; k.ease_cp[1] = 0.0f;
            k.ease_cp[2] = 0.58f; k.ease_cp[3] = 1.0f;

            size_t ki = (size_t)f * (size_t)bc + (size_t)b;
            c.keys[ki] = k;

            float    *om = c.orig_m34 + ki * 12u;
            uint16_t *bf = c.baked_f16 + ki * 12u;
            for (uint32_t m = 0u; m < 12u; ++m) {
                float v = pose.skin[b].r[m];
                if (!isfinite(v)) v = (m == 0u || m == 5u || m == 10u) ? 1.0f : 0.0f;
                if (v == 0.0f) v = 0.0f; /* strip -0.0f */
                om[m] = v;
                bf[m] = ed_bcr_f32_to_f16_canon(v);
            }
        }
    }

    *out_clip = c;
    return true;
}

bool ed_blendspace_bake_into_rig_slot(const EdBlendSpace *bs, EdRig *rig,
                                      uint32_t dst_slot,
                                      const EdBsBakeCfg *cfg_in) {
    if (!bs || !rig || dst_slot >= BCR_CLIP_COUNT) return false;
    EdBsBakeCfg cfg = cfg_in ? *cfg_in : bs->bake;
    if (cfg.name[0] == '\0' && rig->clips[dst_slot].name[0] != '\0') {
        bs_copy_str(cfg.name, sizeof(cfg.name), rig->clips[dst_slot].name);
    }

    EdClip fresh;
    if (!ed_blendspace_bake_clip(bs, rig, &cfg, &fresh)) return false;

    /* Preserve canonical slot name when user kept the generic default */
    if (rig->clips[dst_slot].name[0] != '\0' &&
        (strcmp(fresh.name, "bs_mix") == 0 || strcmp(fresh.name, "bs_trans") == 0)) {
        bs_copy_str(fresh.name, sizeof(fresh.name), rig->clips[dst_slot].name);
    }

    ed_blendspace_free_clip(&rig->clips[dst_slot]);
    rig->clips[dst_slot] = fresh;
    rig->clip_dirty_mask |= (1u << dst_slot);
    return true;
}

/* -------------------------------------------------------------------------- */
/* 9. Interactive 2D Triangle-Mesh Canvas & Panel (ed_ui)                     */
/* -------------------------------------------------------------------------- */

static inline EdVec2 bs_data_to_pt(EdRect plot, float x, float y) {
    float ux = (x - ED_BS_X_MIN) / (ED_BS_X_MAX - ED_BS_X_MIN);
    float uy = (y - ED_BS_Y_MIN) / (ED_BS_Y_MAX - ED_BS_Y_MIN);
    return (EdVec2){
        plot.x + ux * plot.w,
        plot.y + (1.0f - uy) * plot.h /* Y=1 (Run) at top, Y=0 (Idle) at bottom */
    };
}

static inline EdVec2 bs_pt_to_data(EdRect plot, float px, float py) {
    float ux = (plot.w > 1.0f) ? (px - plot.x) / plot.w : 0.5f;
    float uy = (plot.h > 1.0f) ? 1.0f - (py - plot.y) / plot.h : 0.0f;
    return (EdVec2){
        bs_clampf(ED_BS_X_MIN + ux * (ED_BS_X_MAX - ED_BS_X_MIN), ED_BS_X_MIN, ED_BS_X_MAX),
        bs_clampf(ED_BS_Y_MIN + uy * (ED_BS_Y_MAX - ED_BS_Y_MIN), ED_BS_Y_MIN, ED_BS_Y_MAX)
    };
}

/* Soft filled triangle via horizontal rect scanlines (ed_ui has no tri prim). */
static void bs_draw_tri_fill(EdVec2 p0, EdVec2 p1, EdVec2 p2, uint32_t col) {
    /* Sort by ascending y */
    if (p1.y < p0.y) { EdVec2 t = p0; p0 = p1; p1 = t; }
    if (p2.y < p0.y) { EdVec2 t = p0; p0 = p2; p2 = t; }
    if (p2.y < p1.y) { EdVec2 t = p1; p1 = p2; p2 = t; }

    float total_h = p2.y - p0.y;
    if (total_h < 1.0f) return;

    const float max_strips = 56.0f;
    float step = total_h / max_strips;
    if (step < 2.0f) step = 2.0f;

    for (float y = p0.y; y < p2.y; y += step) {
        float ym = y + 0.5f * step;
        if (ym > p2.y) ym = p2.y;
        float h = (y + step > p2.y) ? (p2.y - y) : (step + 0.25f);
        float xa = p0.x + (p2.x - p0.x) * ((ym - p0.y) / total_h);
        float xb;
        if (ym < p1.y) {
            float sh = p1.y - p0.y;
            xb = (sh > 0.001f) ? (p0.x + (p1.x - p0.x) * ((ym - p0.y) / sh)) : p0.x;
        } else {
            float sh = p2.y - p1.y;
            xb = (sh > 0.001f) ? (p1.x + (p2.x - p1.x) * ((ym - p1.y) / sh)) : p1.x;
        }
        if (xb < xa) { float t = xa; xa = xb; xb = t; }
        float w = xb - xa;
        if (w >= 0.5f) {
            ed_ui_draw_rect((EdRect){ xa, y, w, h }, 0.0f, col, 0u, 0.0f);
        }
    }
}

EdBsAction ed_blendspace_draw_canvas(EdBlendSpace *bs, const EdRig *rig,
                                     EdRect rect) {
    EdBsAction act;
    memset(&act, 0, sizeof(act));
    if (!bs || rect.w < 40.0f || rect.h < 40.0f) return act;
    act.preview_active = bs->preview_enabled;

    if (bs->mesh_dirty) ed_blendspace_triangulate(bs);
    ed_blendspace_eval_weights(bs, bs->cur_x, bs->cur_y, &bs->weights);

    /* Outer card & inner padded plot area */
    ed_ui_draw_rect(rect, ED_UI_RAD_CARD, ED_COL_INPUT_WELL, ED_COL_BORDER, 1.0f);
    const float pad_l = 22.0f, pad_r = 16.0f, pad_t = 18.0f, pad_b = 20.0f;
    EdRect plot = {
        rect.x + pad_l,
        rect.y + pad_t,
        rect.w - (pad_l + pad_r),
        rect.h - (pad_t + pad_b)
    };
    if (plot.w < 16.0f || plot.h < 16.0f) return act;

    /* ---- Pointer interaction ---- */
    const EdInput *in = ed_ui_get_input();
    if (in) {
        bool blocked = ed_ui_is_point_in_popup(in->mx, in->my);
        bool in_rect = !blocked && ed_ui_rect_contains(rect, in->mx, in->my);

        if (in->focus_lost) {
            bs->drag_kind = ED_BS_DRAG_NONE;
        }
        if (bs->drag_kind == ED_BS_DRAG_SAMPLE && ed_ui_key_pressed(in, ED_KEY_ESC)) {
            if (bs->selected_sample >= 0 && (uint32_t)bs->selected_sample < bs->sample_count) {
                ed_blendspace_move_sample(bs, (uint32_t)bs->selected_sample,
                                          bs->drag_orig_x, bs->drag_orig_y);
                act.samples_changed = true;
                act.pose_changed = true;
            }
            bs->drag_kind = ED_BS_DRAG_NONE;
        }

        /* Hover hit-test on samples */
        bs->hovered_sample = -1;
        float best_sd2 = 11.0f * 11.0f;
        if (in_rect && bs->drag_kind == ED_BS_DRAG_NONE) {
            for (uint32_t i = 0u; i < bs->sample_count; ++i) {
                EdVec2 sp = bs_data_to_pt(plot, bs->samples[i].x, bs->samples[i].y);
                float dx = in->mx - sp.x, dy = in->my - sp.y;
                float d2 = dx * dx + dy * dy;
                if (d2 < best_sd2) { best_sd2 = d2; bs->hovered_sample = (int8_t)i; }
            }
            ed_ui_set_cursor_hint(bs->hovered_sample >= 0 ? ED_CURSOR_HAND : ED_CURSOR_CROSSHAIR);
        }

        /* Mouse down */
        if (in_rect && (in->pressed & ED_MB_LEFT) && !ed_ui_is_any_active()) {
            EdVec2 dp = bs_pt_to_data(plot, in->mx, in->my);
            if ((in->mods & ED_MOD_OPT) && bs->sample_count < ED_BS_MAX_SAMPLES) {
                uint8_t ci = (bs->selected_sample >= 0 &&
                              (uint32_t)bs->selected_sample < bs->sample_count)
                           ? bs->samples[bs->selected_sample].clip_idx
                           : ED_RIG_CLIP_RUN;
                if (ed_blendspace_add_sample(bs, NULL, ci, dp.x, dp.y) >= 0) {
                    act.samples_changed = true;
                    act.pose_changed = true;
                }
            } else {
                EdVec2 cp = bs_data_to_pt(plot, bs->cur_x, bs->cur_y);
                float cd2 = (in->mx - cp.x) * (in->mx - cp.x) +
                            (in->my - cp.y) * (in->my - cp.y);
                bool force_sample = (in->mods & ED_MOD_SHIFT) != 0u;
                if (bs->hovered_sample >= 0 && (force_sample || best_sd2 <= cd2 || cd2 > 81.0f)) {
                    bs->selected_sample = bs->hovered_sample;
                    bs->drag_kind = ED_BS_DRAG_SAMPLE;
                    bs->drag_orig_x = bs->samples[bs->selected_sample].x;
                    bs->drag_orig_y = bs->samples[bs->selected_sample].y;
                } else {
                    bs->drag_kind = ED_BS_DRAG_CURSOR;
                    bs->auto_orbit = false;
                    ed_blendspace_set_cursor(bs, dp.x, dp.y, false);
                    act.pose_changed = true;
                }
            }
        }

        /* Active drag */
        if (bs->drag_kind != ED_BS_DRAG_NONE) {
            if (!(in->buttons & ED_MB_LEFT)) {
                bs->drag_kind = ED_BS_DRAG_NONE;
            } else {
                EdVec2 dp = bs_pt_to_data(plot, in->mx, in->my);
                if (bs->drag_kind == ED_BS_DRAG_SAMPLE &&
                    bs->selected_sample >= 0 &&
                    (uint32_t)bs->selected_sample < bs->sample_count) {
                    ed_blendspace_move_sample(bs, (uint32_t)bs->selected_sample, dp.x, dp.y);
                    ed_ui_set_cursor_hint(ED_CURSOR_HAND);
                    act.samples_changed = true;
                    act.pose_changed = true;
                } else if (bs->drag_kind == ED_BS_DRAG_CURSOR) {
                    ed_blendspace_set_cursor(bs, dp.x, dp.y, false);
                    ed_ui_set_cursor_hint(ED_CURSOR_CROSSHAIR);
                    act.pose_changed = true;
                }
            }
        }
    }

    ed_ui_push_clip(rect);

    /* ---- Subtle grid & axes ---- */
    uint32_t col_minor = 0x10FFFFFFu;
    uint32_t col_axis  = 0x26FFFFFFu;
    for (int i = 0; i <= 4; ++i) {
        float gx = -1.0f + 0.5f * (float)i;
        EdVec2 a = bs_data_to_pt(plot, gx, 0.0f);
        EdVec2 b = bs_data_to_pt(plot, gx, 1.0f);
        ed_ui_draw_line(a, b, (i == 2) ? 1.2f : 0.8f, (i == 2) ? col_axis : col_minor, false);

        float gy = 0.25f * (float)i;
        EdVec2 c = bs_data_to_pt(plot, -1.0f, gy);
        EdVec2 d = bs_data_to_pt(plot,  1.0f, gy);
        ed_ui_draw_line(c, d, (i == 0 || i == 4) ? 1.0f : 0.8f,
                        (i == 0) ? col_axis : col_minor, false);
    }

    /* Axis labels */
    ed_ui_label_at((EdRect){ plot.x, rect.y + 2.0f, plot.w, 14.0f },
                   "SPEED 1.0", ED_FONT_UI_SM, ED_COL_TEXT_MUTED, 0);
    ed_ui_label_at((EdRect){ plot.x, rect.y + rect.h - 15.0f, plot.w * 0.4f, 13.0f },
                   "-1", ED_FONT_MONO, ED_COL_TEXT_MUTED, -1);
    ed_ui_label_at((EdRect){ plot.x, rect.y + rect.h - 15.0f, plot.w, 13.0f },
                   "STRAFE / INTENSITY", ED_FONT_UI_SM, ED_COL_TEXT_MUTED, 0);
    ed_ui_label_at((EdRect){ plot.x + plot.w * 0.6f, rect.y + rect.h - 15.0f, plot.w * 0.4f, 13.0f },
                   "+1", ED_FONT_MONO, ED_COL_TEXT_MUTED, 1);

    /* ---- 1D track highlight or 2D Delaunay mesh ---- */
    if (bs->mode == ED_BS_MODE_1D_SPEED) {
        EdVec2 a = bs_data_to_pt(plot, 0.0f, 0.0f);
        EdVec2 b = bs_data_to_pt(plot, 0.0f, 1.0f);
        ed_ui_draw_line(a, b, 4.0f, ed_col_with_alpha(ED_COL_GOLD, 0.22f), false);
        ed_ui_draw_line(a, b, 1.5f, ed_col_with_alpha(ED_COL_GOLD, 0.75f), false);
    } else if (bs->mode == ED_BS_MODE_1D_STRAFE) {
        EdVec2 a = bs_data_to_pt(plot, -1.0f, 0.5f);
        EdVec2 b = bs_data_to_pt(plot,  1.0f, 0.5f);
        ed_ui_draw_line(a, b, 4.0f, ed_col_with_alpha(ED_COL_GOLD, 0.22f), false);
        ed_ui_draw_line(a, b, 1.5f, ed_col_with_alpha(ED_COL_GOLD, 0.75f), false);
    } else {
        /* Glowing active triangle fill */
        if (bs->weights.active_tri >= 0 &&
            (uint32_t)bs->weights.active_tri < bs->tri_count) {
            EdBsTri at = bs->tris[bs->weights.active_tri];
            EdVec2 p0 = bs_data_to_pt(plot, bs->samples[at.i0].x, bs->samples[at.i0].y);
            EdVec2 p1 = bs_data_to_pt(plot, bs->samples[at.i1].x, bs->samples[at.i1].y);
            EdVec2 p2 = bs_data_to_pt(plot, bs->samples[at.i2].x, bs->samples[at.i2].y);
            bs_draw_tri_fill(p0, p1, p2, ed_col_with_alpha(ED_COL_GOLD, 0.14f));
        }

        /* Inactive Delaunay edges */
        uint32_t col_edge = ed_col_with_alpha(ED_COL_ACCENT, 0.26f);
        for (uint32_t ti = 0u; ti < bs->tri_count; ++ti) {
            if ((int)ti == (int)bs->weights.active_tri) continue;
            EdBsTri tr = bs->tris[ti];
            EdVec2 p0 = bs_data_to_pt(plot, bs->samples[tr.i0].x, bs->samples[tr.i0].y);
            EdVec2 p1 = bs_data_to_pt(plot, bs->samples[tr.i1].x, bs->samples[tr.i1].y);
            EdVec2 p2 = bs_data_to_pt(plot, bs->samples[tr.i2].x, bs->samples[tr.i2].y);
            ed_ui_draw_line(p0, p1, 1.0f, col_edge, false);
            ed_ui_draw_line(p1, p2, 1.0f, col_edge, false);
            ed_ui_draw_line(p2, p0, 1.0f, col_edge, false);
        }

        /* Convex hull rim */
        if (bs->hull_count >= 2u) {
            uint32_t col_hull = ed_col_with_alpha(ED_COL_ACCENT, 0.42f);
            uint32_t limit = (bs->hull_count == 2u) ? 1u : bs->hull_count;
            for (uint32_t hi = 0u; hi < limit; ++hi) {
                uint8_t ia = bs->hull[hi];
                uint8_t ib = bs->hull[(hi + 1u) % bs->hull_count];
                EdVec2 pa = bs_data_to_pt(plot, bs->samples[ia].x, bs->samples[ia].y);
                EdVec2 pb = bs_data_to_pt(plot, bs->samples[ib].x, bs->samples[ib].y);
                ed_ui_draw_line(pa, pb, 1.25f, col_hull, false);
            }
        }

        /* Glowing active triangle outline (2-pass halo + crisp stroke) */
        if (bs->weights.active_tri >= 0 &&
            (uint32_t)bs->weights.active_tri < bs->tri_count) {
            EdBsTri at = bs->tris[bs->weights.active_tri];
            EdVec2 p0 = bs_data_to_pt(plot, bs->samples[at.i0].x, bs->samples[at.i0].y);
            EdVec2 p1 = bs_data_to_pt(plot, bs->samples[at.i1].x, bs->samples[at.i1].y);
            EdVec2 p2 = bs_data_to_pt(plot, bs->samples[at.i2].x, bs->samples[at.i2].y);
            uint32_t halo = ed_col_with_alpha(ED_COL_GOLD, 0.24f);
            uint32_t rim  = ed_col_with_alpha(ED_COL_GOLD, 0.92f);
            ed_ui_draw_line(p0, p1, 5.0f, halo, false);
            ed_ui_draw_line(p1, p2, 5.0f, halo, false);
            ed_ui_draw_line(p2, p0, 5.0f, halo, false);
            ed_ui_draw_line(p0, p1, 1.6f, rim, false);
            ed_ui_draw_line(p1, p2, 1.6f, rim, false);
            ed_ui_draw_line(p2, p0, 1.6f, rim, false);
        } else if (bs->weights.edge_a >= 0 && bs->weights.edge_b >= 0 &&
                   bs->weights.edge_a != bs->weights.edge_b) {
            EdVec2 pa = bs_data_to_pt(plot, bs->samples[bs->weights.edge_a].x,
                                      bs->samples[bs->weights.edge_a].y);
            EdVec2 pb = bs_data_to_pt(plot, bs->samples[bs->weights.edge_b].x,
                                      bs->samples[bs->weights.edge_b].y);
            ed_ui_draw_line(pa, pb, 4.5f, ed_col_with_alpha(ED_COL_VEL_1, 0.28f), false);
            ed_ui_draw_line(pa, pb, 1.8f, ed_col_with_alpha(ED_COL_VEL_1, 0.95f), false);
        }
    }

    /* ---- Transition A -> B preview path ---- */
    if (bs->bake.mode == ED_BS_BAKE_TRANSITION) {
        EdVec2 pa = bs_data_to_pt(plot, bs->bake.start_x, bs->bake.start_y);
        EdVec2 pb = bs_data_to_pt(plot, bs->bake.end_x,   bs->bake.end_y);
        ed_ui_draw_line(pa, pb, 1.5f, ed_col_with_alpha(ED_COL_BONE_SPRING, 0.85f), true);
        ed_ui_draw_diamond(pa, 5.0f, ED_COL_BONE_SPRING, ED_COL_INPUT_WELL, 1.2f);
        ed_ui_draw_diamond(pb, 5.0f, ED_COL_OK, ED_COL_INPUT_WELL, 1.2f);
        ed_ui_label_at((EdRect){ pa.x + 6.0f, pa.y - 7.0f, 18.0f, 14.0f },
                       "A", ED_FONT_UI_SM, ED_COL_BONE_SPRING, -1);
        ed_ui_label_at((EdRect){ pb.x + 6.0f, pb.y - 7.0f, 18.0f, 14.0f },
                       "B", ED_FONT_UI_SM, ED_COL_OK, -1);
    }

    /* ---- Barycentric weight spokes from projected cursor to active samples ---- */
    EdVec2 cur_pt  = bs_data_to_pt(plot, bs->cur_x, bs->cur_y);
    EdVec2 proj_pt = bs_data_to_pt(plot, bs->weights.proj_x, bs->weights.proj_y);
    for (uint32_t i = 0u; i < bs->sample_count; ++i) {
        float wi = bs->weights.w[i];
        if (wi <= 0.01f) continue;
        EdVec2 sp = bs_data_to_pt(plot, bs->samples[i].x, bs->samples[i].y);
        uint32_t sc = ed_col_with_alpha(bs_weight_color(wi), 0.25f + 0.55f * wi);
        ed_ui_draw_line(proj_pt, sp, 1.0f + 1.4f * wi, sc, true);
    }

    /* Hull-projection tether when cursor is outside hull */
    if (bs->weights.outside_hull && bs->weights.valid) {
        ed_ui_draw_line(cur_pt, proj_pt, 1.25f, ed_col_with_alpha(ED_COL_VEL_1, 0.80f), true);
        ed_ui_draw_circle(proj_pt, 4.0f, ed_col_with_alpha(ED_COL_VEL_1, 0.35f),
                          ED_COL_VEL_1, 1.4f);
    }

    /* ---- Sample dots & labels ---- */
    for (uint32_t i = 0u; i < bs->sample_count; ++i) {
        const EdBsSample *s = &bs->samples[i];
        float wi = bs->weights.w[i];
        EdVec2 sp = bs_data_to_pt(plot, s->x, s->y);
        bool sel = ((int)i == (int)bs->selected_sample);
        bool hov = ((int)i == (int)bs->hovered_sample);
        uint32_t col = s->enabled ? bs_weight_color(wi) : ED_COL_TEXT_DISABLED;

        if (s->enabled && wi > 0.01f) {
            float hr = 7.0f + 7.5f * wi;
            ed_ui_draw_circle(sp, hr, ed_col_with_alpha(col, 0.16f + 0.18f * wi),
                              ed_col_with_alpha(col, 0.45f * wi), 1.0f);
        }
        if (sel || hov) {
            ed_ui_draw_circle(sp, 8.5f, 0u,
                              sel ? ED_COL_TEXT_PRIMARY : ED_COL_ACCENT_HOVER, 1.4f);
        }
        float r = 4.5f + 2.0f * wi;
        ed_ui_draw_circle(sp, r, col, ED_COL_INPUT_WELL, 1.25f);

        char lbl[36];
        const char *nm = s->label[0] ? s->label : bs_rig_clip_name(rig, s->clip_idx);
        if (wi >= 0.005f) {
            snprintf(lbl, sizeof(lbl), "%s %d%%", nm, (int)lroundf(wi * 100.0f));
        } else {
            snprintf(lbl, sizeof(lbl), "%s", nm);
        }
        float tw = ed_ui_measure_text(lbl, ED_FONT_UI_SM);
        if (tw < 20.0f) tw = 48.0f;
        float lx = sp.x - 0.5f * tw;
        if (lx < rect.x + 4.0f) lx = rect.x + 4.0f;
        if (lx + tw > rect.x + rect.w - 4.0f) lx = rect.x + rect.w - 4.0f - tw;
        float ly = (s->y > 0.80f) ? (sp.y + 8.0f) : (sp.y - 19.0f);
        uint32_t tc = (wi > 0.05f || sel) ? ED_COL_TEXT_PRIMARY : ED_COL_TEXT_SECONDARY;
        ed_ui_label_at((EdRect){ lx, ly, tw + 4.0f, 13.0f }, lbl, ED_FONT_UI_SM, tc, -1);
    }

    /* ---- Spring target reticle & tether ---- */
    if (bs->spring_enabled) {
        EdVec2 tgt_pt = bs_data_to_pt(plot, bs->target_x, bs->target_y);
        float dx = tgt_pt.x - cur_pt.x, dy = tgt_pt.y - cur_pt.y;
        if (dx * dx + dy * dy > 4.0f) {
            ed_ui_draw_line(cur_pt, tgt_pt, 1.1f, ed_col_with_alpha(ED_COL_GOLD, 0.45f), true);
            ed_ui_draw_circle(tgt_pt, 4.0f, 0u, ed_col_with_alpha(ED_COL_GOLD, 0.65f), 1.2f);
        }
    }

    /* ---- Draggable golden cursor ---- */
    ed_ui_draw_circle(cur_pt, 12.0f, ed_col_with_alpha(ED_COL_GOLD, 0.18f),
                      ed_col_with_alpha(ED_COL_GOLD, 0.55f), 1.0f);
    ed_ui_draw_line((EdVec2){ cur_pt.x - 9.0f, cur_pt.y },
                    (EdVec2){ cur_pt.x + 9.0f, cur_pt.y },
                    1.0f, ed_col_with_alpha(ED_COL_GOLD, 0.70f), false);
    ed_ui_draw_line((EdVec2){ cur_pt.x, cur_pt.y - 9.0f },
                    (EdVec2){ cur_pt.x, cur_pt.y + 9.0f },
                    1.0f, ed_col_with_alpha(ED_COL_GOLD, 0.70f), false);
    ed_ui_draw_diamond(cur_pt, 5.5f, ED_COL_GOLD, ED_COL_TEXT_PRIMARY, 1.25f);

    /* Top-right compact coordinate readout */
    char coord[32];
    snprintf(coord, sizeof(coord), "(%+.2f, %.2f)", bs->cur_x, bs->cur_y);
    float cw = fminf(128.0f, fmaxf(60.0f, rect.w - 12.0f));
    ed_ui_label_at((EdRect){ rect.x + rect.w - cw - 6.0f, rect.y + 2.0f, cw, 14.0f },
                   coord, ED_FONT_MONO, ED_COL_GOLD, 1);

    ed_ui_pop_clip();
    return act;
}

static uint32_t bs_popcount28(uint32_t m) {
    m &= ED_BS_ALL_BONES_MASK;
    uint32_t c = 0u;
    while (m) { m &= (m - 1u); ++c; }
    return c;
}

EdBsAction ed_blendspace_draw_panel(EdBlendSpace *bs, EdRig *rig, float dt) {
    EdBsAction act;
    memset(&act, 0, sizeof(act));
    if (!bs) return act;
    if (!bs->initialized) ed_blendspace_init(bs);

    if (rig && (bs->seeded_arch != rig->arch || bs->seeded_bones != rig->bone_count)) {
        ed_blendspace_seed_from_rig(bs, rig);
    }

    float prev_x = bs->cur_x, prev_y = bs->cur_y, prev_ph = bs->phase;
    ed_blendspace_step(bs, rig, dt);
    if (fabsf(bs->cur_x - prev_x) > 1e-5f || fabsf(bs->cur_y - prev_y) > 1e-5f ||
        fabsf(bs->phase - prev_ph) > 1e-5f) {
        act.pose_changed = true;
    }

    ed_ui_push_id_str("ed_blendspace");

    /* Mode selector + Live Preview */
    static const char *const kModes[3] = { "2D", "1D Spd", "1D Str" };
    int m = ed_ui_tabs("bs_mode", kModes, 3, (int)bs->mode);
    if (m != (int)bs->mode && m >= 0 && m <= 2) {
        bs->mode = (EdBsMode)m;
        ed_blendspace_set_cursor(bs, bs->target_x, bs->target_y, false);
        act.pose_changed = true;
    }

    /* Quick toggles row */
    ed_ui_row_begin(3, NULL);
    if (ed_ui_chip("Live", bs->preview_enabled)) {
        bs->preview_enabled = !bs->preview_enabled;
        act.pose_changed = true;
    }
    if (ed_ui_chip("Auto-Orbit", bs->auto_orbit)) {
        bs->auto_orbit = !bs->auto_orbit;
    }
    if (ed_ui_chip(bs->playing ? "Playing" : "Paused", bs->playing)) {
        bs->playing = !bs->playing;
    }
    ed_ui_row_end();

    /* Interactive 2D triangle-mesh canvas */
    EdRect avail = ed_ui_avail_rect();
    float ch = bs_clampf(avail.w * 0.72f, 150.0f, 230.0f);
    EdRect cr = ed_ui_next_rect(ch);
    EdBsAction ca = ed_blendspace_draw_canvas(bs, rig, cr);
    act.pose_changed    = act.pose_changed || ca.pose_changed;
    act.samples_changed = act.samples_changed || ca.samples_changed;

    /* Phase progress bar */
    char ph_lbl[48];
    snprintf(ph_lbl, sizeof(ph_lbl), "Phase %.2f  (%.2fs @ %.0f fps)",
             bs->phase, bs->blended_dur_s, bs->blended_fps);
    ed_ui_progress_bar(ph_lbl, bs->phase, ED_COL_GOLD);

    /* Live weight bars */
    for (uint32_t i = 0u; i < bs->sample_count; ++i) {
        const EdBsSample *s = &bs->samples[i];
        float wi = bs->weights.w[i];
        char wlbl[40];
        snprintf(wlbl, sizeof(wlbl), "%s  %5.1f%%", s->label, wi * 100.0f);
        ed_ui_progress_bar(wlbl, wi, s->enabled ? bs_weight_color(wi) : ED_COL_TEXT_DISABLED);
    }

    ed_ui_spacing(4.0f);

    /* Cursor, Spring & Sync controls */
    if (ed_ui_section("Smoothing & Sync", true)) {
        ed_ui_row_begin(3, NULL);
        if (ed_ui_chip("Spring", bs->spring_enabled)) {
            bs->spring_enabled = !bs->spring_enabled;
        }
        if (ed_ui_chip("Phase Sync", bs->phase_sync)) {
            bs->phase_sync = !bs->phase_sync;
            act.pose_changed = true;
        }
        if (ed_ui_chip(bs->rot_mode == ED_BS_ROT_SLERP ? "SLERP" : "NLERP",
                       bs->rot_mode == ED_BS_ROT_SLERP)) {
            bs->rot_mode = (bs->rot_mode == ED_BS_ROT_SLERP) ? ED_BS_ROT_NLERP : ED_BS_ROT_SLERP;
            act.pose_changed = true;
        }
        ed_ui_row_end();

        if (bs->spring_enabled) {
            ed_ui_slider_f32("Freq Hz", &bs->spring_freq_hz, 0.5f, 15.0f, "%.1f",
                             ED_BS_DEFAULT_FREQ_HZ);
            ed_ui_slider_f32("Damping", &bs->spring_damping, 0.15f, 2.0f, "%.2f",
                             ED_BS_DEFAULT_DAMPING);
        }
        if (bs->auto_orbit) {
            ed_ui_slider_f32("Orbit Spd", &bs->orbit_speed, 0.1f, 2.5f, "%.2f", 0.65f);
        }
    }

    /* Sample Points editor */
    const char *clip_names[BCR_CLIP_COUNT] = {
        bs_rig_clip_name(rig, 0u),
        bs_rig_clip_name(rig, 1u),
        bs_rig_clip_name(rig, 2u),
        bs_rig_clip_name(rig, 3u),
    };

    if (ed_ui_section("Samples", true)) {
        ed_ui_row_begin(3, NULL);
        if (ed_ui_button("Add Sample", ED_BTN_DEFAULT)) {
            if (bs->sample_count < ED_BS_MAX_SAMPLES) {
                if (ed_blendspace_add_sample(bs, NULL, ED_RIG_CLIP_RUN,
                                             bs->cur_x, bs->cur_y) >= 0) {
                    act.samples_changed = true;
                    act.pose_changed = true;
                }
            } else {
                ed_ui_toast(ED_TOAST_WARN, "BlendSpace full (%u max samples)", ED_BS_MAX_SAMPLES);
            }
        }
        if (ed_ui_button("Remove", ED_BTN_GHOST)) {
            if (bs->selected_sample >= 0 &&
                ed_blendspace_remove_sample(bs, (uint32_t)bs->selected_sample)) {
                act.samples_changed = true;
                act.pose_changed = true;
            }
        }
        if (ed_ui_button("Reset 4", ED_BTN_GHOST)) {
            ed_blendspace_seed_from_rig(bs, rig);
            act.samples_changed = true;
            act.pose_changed = true;
        }
        ed_ui_row_end();

        if (bs->selected_sample >= 0 && (uint32_t)bs->selected_sample < bs->sample_count) {
            EdBsSample *s = &bs->samples[bs->selected_sample];
            ed_ui_label_fmt(ED_FONT_UI_SM, ED_COL_TEXT_SECONDARY,
                            "Selected #%d: %s  (%u/%u pts, %u tris)",
                            (int)bs->selected_sample + 1, s->label,
                            bs->sample_count, ED_BS_MAX_SAMPLES, bs->tri_count);
            int ci = (int)s->clip_idx;
            if (ed_ui_dropdown("Clip", &ci, clip_names, (int)BCR_CLIP_COUNT)) {
                s->clip_idx = (uint8_t)ci;
                act.samples_changed = true;
                act.pose_changed = true;
            }
            float sx = s->x, sy = s->y;
            uint32_t ex = ed_ui_drag_f32("X Strafe", &sx, 0.01f, ED_BS_X_MIN, ED_BS_X_MAX, "%.2f", 0.0f);
            uint32_t ey = ed_ui_drag_f32("Y Speed",  &sy, 0.01f, ED_BS_Y_MIN, ED_BS_Y_MAX, "%.2f", 0.0f);
            if ((ex | ey) & ED_EDIT_CHANGED) {
                ed_blendspace_move_sample(bs, (uint32_t)bs->selected_sample, sx, sy);
                act.samples_changed = true;
                act.pose_changed = true;
            }
            if (ed_ui_drag_f32("Rate", &s->rate_scale, 0.02f, 0.1f, 4.0f, "%.2fx", 1.0f) & ED_EDIT_CHANGED) {
                act.samples_changed = true;
                act.pose_changed = true;
            }
            if (ed_ui_drag_f32("Phase Off", &s->phase_offset, 0.01f, 0.0f, 1.0f, "%.2f", 0.0f) & ED_EDIT_CHANGED) {
                act.samples_changed = true;
                act.pose_changed = true;
            }
            bool en = (s->enabled != 0u);
            bool sy_flag = (s->sync_phase != 0u);
            ed_ui_row_begin(2, NULL);
            if (ed_ui_checkbox("Enabled", &en)) {
                s->enabled = en ? 1u : 0u;
                bs->mesh_dirty = true;
                ed_blendspace_triangulate(bs);
                act.samples_changed = true;
                act.pose_changed = true;
            }
            if (ed_ui_checkbox("Sync", &sy_flag)) {
                s->sync_phase = sy_flag ? 1u : 0u;
                act.pose_changed = true;
            }
            ed_ui_row_end();
        }
    }

    /* Upper-body / bone-mask split */
    if (ed_ui_section("Upper-Body Mask Split", false)) {
        if (ed_ui_toggle("Enable Split", &bs->mask.enabled)) {
            if (bs->mask.enabled && bs->mask.bone_mask == 0u && rig) {
                bs->mask.bone_mask = ed_blendspace_auto_mask(rig, bs->mask.preset);
            }
            act.pose_changed = true;
        }
        if (bs->mask.enabled) {
            ed_ui_row_begin(3, NULL);
            if (ed_ui_chip("Upper", bs->mask.preset == ED_BS_MASK_PRESET_UPPER)) {
                bs->mask.preset = ED_BS_MASK_PRESET_UPPER;
                bs->mask.bone_mask = ed_blendspace_auto_mask(rig, bs->mask.preset);
                act.pose_changed = true;
            }
            if (ed_ui_chip("Head", bs->mask.preset == ED_BS_MASK_PRESET_HEAD)) {
                bs->mask.preset = ED_BS_MASK_PRESET_HEAD;
                bs->mask.bone_mask = ed_blendspace_auto_mask(rig, bs->mask.preset);
                act.pose_changed = true;
            }
            if (ed_ui_chip("Spine", bs->mask.preset == ED_BS_MASK_PRESET_SPINE)) {
                bs->mask.preset = ED_BS_MASK_PRESET_SPINE;
                bs->mask.bone_mask = ed_blendspace_auto_mask(rig, bs->mask.preset);
                act.pose_changed = true;
            }
            ed_ui_row_end();

            int uci = (int)bs->mask.clip_idx;
            if (ed_ui_dropdown("Upper Clip", &uci, clip_names, (int)BCR_CLIP_COUNT)) {
                bs->mask.clip_idx = (uint8_t)uci;
                act.pose_changed = true;
            }
            if (ed_ui_slider_f32("Mask Wt", &bs->mask.weight, 0.0f, 1.0f, "%.2f", 1.0f) & ED_EDIT_CHANGED) {
                act.pose_changed = true;
            }
            if (ed_ui_checkbox("Sync Upper Phase", &bs->mask.sync_phase)) {
                act.pose_changed = true;
            }
            uint32_t bc = rig ? rig->bone_count : 0u;
            ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_MUTED,
                            "Masked: %u / %u bones", bs_popcount28(bs->mask.bone_mask), bc);
        }
    }

    /* 1-Click Bake to New Clip */
    if (ed_ui_section("Bake to Clip", true)) {
        static const char *const kBakeModes[2] = { "Cycle", "A -> B" };
        int bm = ed_ui_tabs("bs_bake_mode", kBakeModes, 2, (int)bs->bake.mode);
        if (bm == 0 || bm == 1) bs->bake.mode = (EdBsBakeMode)bm;

        if (bs->bake.mode == ED_BS_BAKE_TRANSITION) {
            ed_ui_row_begin(2, NULL);
            if (ed_ui_button("Set A (Start)", ED_BTN_DEFAULT)) {
                bs->bake.start_x = bs->cur_x;
                bs->bake.start_y = bs->cur_y;
            }
            if (ed_ui_button("Set B (End)", ED_BTN_DEFAULT)) {
                bs->bake.end_x = bs->cur_x;
                bs->bake.end_y = bs->cur_y;
            }
            ed_ui_row_end();
            ed_ui_checkbox("Smooth Ease", &bs->bake.ease_smooth);
        }

        int32_t fr = (int32_t)bs->bake.frames;
        if (ed_ui_drag_i32("Frames", &fr, 1.0f, 0, (int32_t)ED_RIG_MAX_CLIP_FRAMES,
                           (int32_t)ED_BS_DEFAULT_FRAMES) & ED_EDIT_CHANGED) {
            bs->bake.frames = (uint32_t)(fr < 0 ? 0 : fr);
        }
        ed_ui_drag_f32("FPS", &bs->bake.fps, 1.0f, 0.0f, 120.0f, "%.0f", ED_BS_DEFAULT_FPS);
        ed_ui_input_text("bs_bake_name", bs->bake.name, sizeof(bs->bake.name), "bs_mix");

        const char *targets[5] = {
            "New Clip (Scratch)",
            clip_names[0], clip_names[1], clip_names[2], clip_names[3]
        };
        int tgt = (int)bs->bake_target;
        if (ed_ui_dropdown("Target", &tgt, targets, 5)) {
            bs->bake_target = (int32_t)tgt;
        }

        if (ed_ui_button("Bake to New Clip", ED_BTN_PRIMARY)) {
            if (!rig || rig->bone_count == 0u) {
                ed_ui_toast(ED_TOAST_WARN, "No active rig to bake");
            } else if (bs->bake_target <= 0) {
                EdClip fresh;
                if (ed_blendspace_bake_clip(bs, rig, &bs->bake, &fresh)) {
                    if (bs->has_baked_clip) ed_blendspace_free_clip(&bs->baked_clip);
                    bs->baked_clip = fresh;
                    bs->has_baked_clip = true;
                    act.baked_new_clip = true;
                    ed_ui_toast(ED_TOAST_OK, "Baked '%s' (%u f @ %.0f fps)",
                                fresh.name, fresh.frames, fresh.fps);
                } else {
                    ed_ui_toast(ED_TOAST_ERR, "BlendSpace bake failed");
                }
            } else {
                uint32_t slot = (uint32_t)(bs->bake_target - 1);
                if (ed_blendspace_bake_into_rig_slot(bs, rig, slot, &bs->bake)) {
                    act.baked_into_slot = true;
                    act.baked_slot_idx = (uint8_t)slot;
                    ed_ui_toast(ED_TOAST_OK, "Baked into '%s' — ready for Bake -> Horde",
                                rig->clips[slot].name);
                } else {
                    ed_ui_toast(ED_TOAST_ERR, "BlendSpace slot bake failed");
                }
            }
        }
    }

    ed_ui_pop_id();
    act.preview_active = bs->preview_enabled;
    return act;
}

EdBsAction ed_blendspace_draw(EdBlendSpace *bs, EdRig *rig, EdRect rect,
                              float dt) {
    EdBsAction act;
    memset(&act, 0, sizeof(act));
    if (!bs) return act;
    if (ed_ui_panel_begin("BlendSpace 2D", rect, true)) {
        act = ed_blendspace_draw_panel(bs, rig, dt);
    }
    ed_ui_panel_end();
    return act;
}