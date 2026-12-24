/*
 * bow — In-Editor Live 3D Creature Mesh Sculpt & Soft-Deform Brush
 * (`ed_sculpt_mesh.m`)
 *
 * Compiles cleanly with:
 *   clang -x objective-c -std=c23 -fobjc-arc -O3 -Wall -Wextra -Werror
 */

#include "ed_sculpt_mesh.h"

#include <float.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define SC_PI 3.14159265358979323846f

/* -------------------------------------------------------------------------- */
/* 1. Small Scalar / 4-Lane Math Helpers (Zero 3-Lane Vectors)                */
/* -------------------------------------------------------------------------- */

static inline float sc_clampf(float x, float lo, float hi) {
    return x < lo ? lo : (x > hi ? hi : x);
}

static inline float sc_dot4(const float a[4], const float b[4]) {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

static inline void sc_cross4(const float a[4], const float b[4], float out[4]) {
    float x = a[1] * b[2] - a[2] * b[1];
    float y = a[2] * b[0] - a[0] * b[2];
    float z = a[0] * b[1] - a[1] * b[0];
    out[0] = x; out[1] = y; out[2] = z; out[3] = 0.0f;
}

static inline float sc_len4(const float a[4]) {
    return sqrtf(a[0] * a[0] + a[1] * a[1] + a[2] * a[2]);
}

static inline bool sc_norm4(float v[4]) {
    float l2 = v[0] * v[0] + v[1] * v[1] + v[2] * v[2];
    if (!isfinite(l2) || l2 < 1e-18f) {
        v[0] = 0.0f; v[1] = 1.0f; v[2] = 0.0f; v[3] = 0.0f;
        return false;
    }
    float inv = 1.0f / sqrtf(l2);
    v[0] *= inv; v[1] *= inv; v[2] *= inv; v[3] = 0.0f;
    return true;
}

static inline float sc_dist2_4(const float a[4], const float b[4]) {
    float dx = a[0] - b[0];
    float dy = a[1] - b[1];
    float dz = a[2] - b[2];
    return dx * dx + dy * dy + dz * dz;
}

static inline bool sc_finite_xyz(const float v[4]) {
    return isfinite(v[0]) && isfinite(v[1]) && isfinite(v[2]);
}

static inline EdMat34 sc_m34_ident(void) {
    EdMat34 m = {{
        1.0f, 0.0f, 0.0f, 0.0f,
        0.0f, 1.0f, 0.0f, 0.0f,
        0.0f, 0.0f, 1.0f, 0.0f
    }};
    return m;
}

static inline void sc_m34_mul_pt(const EdMat34 *m, const float p[4], float out[4]) {
    const float *r = m->r;
    float x = r[0] * p[0] + r[1] * p[1] + r[2]  * p[2] + r[3];
    float y = r[4] * p[0] + r[5] * p[1] + r[6]  * p[2] + r[7];
    float z = r[8] * p[0] + r[9] * p[1] + r[10] * p[2] + r[11];
    out[0] = x; out[1] = y; out[2] = z; out[3] = 1.0f;
}

static inline void sc_m34_mul_dir(const EdMat34 *m, const float d[4], float out[4]) {
    const float *r = m->r;
    float x = r[0] * d[0] + r[1] * d[1] + r[2]  * d[2];
    float y = r[4] * d[0] + r[5] * d[1] + r[6]  * d[2];
    float z = r[8] * d[0] + r[9] * d[1] + r[10] * d[2];
    out[0] = x; out[1] = y; out[2] = z; out[3] = 0.0f;
}

static inline void sc_m34_mul_t_dir(const EdMat34 *m, const float d[4], float out[4]) {
    const float *r = m->r;
    float x = r[0] * d[0] + r[4] * d[1] + r[8]  * d[2];
    float y = r[1] * d[0] + r[5] * d[1] + r[9]  * d[2];
    float z = r[2] * d[0] + r[6] * d[1] + r[10] * d[2];
    out[0] = x; out[1] = y; out[2] = z; out[3] = 0.0f;
}

/* Exact 3x3 inverse of upper-left of `a` (returns false if |det| <= tol). */
static bool sc_m34_inv3_exact(const EdMat34 *a, float det_tol, EdMat34 *out) {
    const float *r = a->r;
    float a00 = r[0], a01 = r[1], a02 = r[2];
    float a10 = r[4], a11 = r[5], a12 = r[6];
    float a20 = r[8], a21 = r[9], a22 = r[10];

    float c00 =  (a11 * a22 - a12 * a21);
    float c01 = -(a10 * a22 - a12 * a20);
    float c02 =  (a10 * a21 - a11 * a20);
    float det = a00 * c00 + a01 * c01 + a02 * c02;
    if (!isfinite(det) || fabsf(det) <= det_tol) return false;

    float c10 = -(a01 * a22 - a02 * a21);
    float c11 =  (a00 * a22 - a02 * a20);
    float c12 = -(a00 * a21 - a01 * a20);
    float c20 =  (a01 * a12 - a02 * a11);
    float c21 = -(a00 * a12 - a02 * a10);
    float c22 =  (a00 * a11 - a01 * a10);

    float inv = 1.0f / det;
    out->r[0] = c00 * inv; out->r[1] = c10 * inv; out->r[2]  = c20 * inv; out->r[3]  = 0.0f;
    out->r[4] = c01 * inv; out->r[5] = c11 * inv; out->r[6]  = c21 * inv; out->r[7]  = 0.0f;
    out->r[8] = c02 * inv; out->r[9] = c12 * inv; out->r[10] = c22 * inv; out->r[11] = 0.0f;
    return true;
}

/* Computes A^-1 for upper-left 3x3, falling back to Tikhonov-damped
 * pseudoinverse (A^T A + lam I)^-1 A^T when A is near-singular. */
static EdMat34 sc_m34_inv3_safe(const EdMat34 *a) {
    const float *r = a->r;
    float frob2 = r[0]*r[0] + r[1]*r[1] + r[2]*r[2]
                + r[4]*r[4] + r[5]*r[5] + r[6]*r[6]
                + r[8]*r[8] + r[9]*r[9] + r[10]*r[10];
    if (!isfinite(frob2) || frob2 < 1e-10f) return sc_m34_ident();

    float s = frob2 * (1.0f / 3.0f);
    float det_tol = 1e-4f * s * sqrtf(s);
    if (det_tol < 1e-9f) det_tol = 1e-9f;

    EdMat34 inv;
    if (sc_m34_inv3_exact(a, det_tol, &inv)) return inv;

    /* G = A^T A + lam * I */
    float lam = fmaxf(1e-3f, 0.01f * frob2);
    EdMat34 g;
    memset(&g, 0, sizeof(g));
    for (int i = 0; i < 3; ++i) {
        for (int j = 0; j < 3; ++j) {
            float sum = r[0 + i] * r[0 + j]
                      + r[4 + i] * r[4 + j]
                      + r[8 + i] * r[8 + j];
            if (i == j) sum += lam;
            g.r[i * 4 + j] = sum;
        }
    }
    EdMat34 ginv;
    if (!sc_m34_inv3_exact(&g, 1e-18f, &ginv)) return sc_m34_ident();

    /* P = G^-1 * A^T */
    EdMat34 p;
    memset(&p, 0, sizeof(p));
    for (int i = 0; i < 3; ++i) {
        for (int j = 0; j < 3; ++j) {
            p.r[i * 4 + j] = ginv.r[i * 4 + 0] * r[j * 4 + 0]
                           + ginv.r[i * 4 + 1] * r[j * 4 + 1]
                           + ginv.r[i * 4 + 2] * r[j * 4 + 2];
        }
    }
    return p;
}

static void sc_apply_inv_lbs_clamped(const EdMat34 *inv_a,
                                     const float dp[4], float out_db[4]) {
    sc_m34_mul_dir(inv_a, dp, out_db);
    if (!sc_finite_xyz(out_db)) {
        out_db[0] = 0.0f; out_db[1] = 0.0f; out_db[2] = 0.0f; out_db[3] = 0.0f;
        return;
    }
    float lp2 = sc_dot4(dp, dp);
    float lb2 = sc_dot4(out_db, out_db);
    float max2 = lp2 * 16.0f; /* clamp ||db|| <= 4 * ||dp|| against tiny-scale bones */
    if (lb2 > max2 && lb2 > 1e-20f) {
        float s = sqrtf(max2 / lb2);
        out_db[0] *= s; out_db[1] *= s; out_db[2] *= s;
    }
    out_db[3] = 0.0f;
}

static EdMat34 sc_eval_vert_skin(const EdRig *rig, const EdPoseSample *pose,
                                 const EdLodVert *lv) {
    if (!rig || !pose || rig->bone_count == 0u) return sc_m34_ident();
    uint32_t bc = rig->bone_count > ED_MAX_BONES ? ED_MAX_BONES : rig->bone_count;
    if (pose->bone_count > 0u && pose->bone_count < bc) bc = pose->bone_count;

    EdMat34 s;
    memset(&s, 0, sizeof(s));
    float ws = 0.0f;
    for (int k = 0; k < 4; ++k) {
        uint8_t wu = lv->weights[k];
        if (wu == 0u) continue;
        uint8_t j = lv->joints[k];
        if (j >= bc) continue;
        float w = (float)wu * (1.0f / 255.0f);
        const float *m = pose->skin[j].r;
        for (int i = 0; i < 12; ++i) s.r[i] += w * m[i];
        ws += w;
    }
    if (ws <= 1e-6f) return sc_m34_ident();
    if (fabsf(ws - 1.0f) > 1e-4f) {
        float inv = 1.0f / ws;
        for (int i = 0; i < 12; ++i) s.r[i] *= inv;
    }
    return s;
}

static void sc_set_err(char *err, size_t cap, const char *msg) {
    if (err && cap > 0u) snprintf(err, cap, "%s", msg ? msg : "unknown error");
}

static bool sc_rig_has_lod0(const EdRig *rig) {
    return rig && rig->lods && rig->lods[0].verts && rig->lods[0].vert_count > 0u;
}

static bool sc_ensure_weld(EdRig *rig) {
    if (!sc_rig_has_lod0(rig)) return false;
    const uint32_t vc = rig->lods[0].vert_count;
    if (rig->weld && rig->weld->v_count == vc && rig->weld->w_count > 0u &&
        rig->weld->v_to_w && rig->weld->pos4) {
        return true;
    }
    return ed_skin_build_weld(rig);
}

/* -------------------------------------------------------------------------- */
/* 2. Labels, Falloff & Lifecycle                                             */
/* -------------------------------------------------------------------------- */

static const char *const k_mode_labels[ED_SCULPT_MODE_COUNT] = {
    "Grab", "Inflate", "Smooth", "Pinch", "Flatten", "Scale-Part"
};

static const char *const k_falloff_labels[ED_SCULPT_FO_COUNT] = {
    "Smooth", "Sharp", "Sphere", "Flat"
};

const char *ed_sculpt_mode_label(EdSculptMode mode) {
    return (uint32_t)mode < ED_SCULPT_MODE_COUNT ? k_mode_labels[mode] : "Grab";
}

const char *ed_sculpt_falloff_label(EdSculptFalloff fo) {
    return (uint32_t)fo < ED_SCULPT_FO_COUNT ? k_falloff_labels[fo] : "Smooth";
}

float ed_sculpt_eval_falloff(EdSculptFalloff fo, float t01) {
    if (!isfinite(t01) || t01 >= 1.0f) return 0.0f;
    if (t01 <= 0.0f) return 1.0f;
    switch (fo) {
        case ED_SCULPT_FO_SMOOTH: {
            float s = t01 * t01 * (3.0f - 2.0f * t01);
            return 1.0f - s;
        }
        case ED_SCULPT_FO_SHARP: {
            float u = 1.0f - t01;
            return u * u;
        }
        case ED_SCULPT_FO_SPHERE: {
            float u = 1.0f - t01 * t01;
            return u > 0.0f ? sqrtf(u) : 0.0f;
        }
        case ED_SCULPT_FO_FLAT:
            return 1.0f;
        default:
            return 1.0f - t01;
    }
}

static void sc_free_stroke_buffers(EdSculpt *sc) {
    free(sc->w_rep_v);          sc->w_rep_v = NULL;
    free(sc->stroke_bind_pos4); sc->stroke_bind_pos4 = NULL;
    free(sc->cur_bind_pos4);    sc->cur_bind_pos4 = NULL;
    free(sc->cur_posed_pos4);   sc->cur_posed_pos4 = NULL;
    free(sc->bind_wnrm4);       sc->bind_wnrm4 = NULL;
    free(sc->posed_wnrm4);      sc->posed_wnrm4 = NULL;
    free(sc->scratch_pos4);     sc->scratch_pos4 = NULL;
    free(sc->skin_m34);         sc->skin_m34 = NULL;
    free(sc->inv_skin_m34);     sc->inv_skin_m34 = NULL;
    free(sc->grab_w_pri);       sc->grab_w_pri = NULL;
    free(sc->grab_w_mir);       sc->grab_w_mir = NULL;
    sc->stroke_cap_w = 0u;
    sc->stroke_w_count = 0u;
    sc->stroke_v_count = 0u;
}

static bool sc_reserve_stroke_buffers(EdSculpt *sc, uint32_t wc) {
    if (wc == 0u) return false;
    if (sc->stroke_cap_w >= wc) return true;
    sc_free_stroke_buffers(sc);

    size_t n = (size_t)wc;
    sc->w_rep_v          = (uint32_t *)malloc(n * sizeof(uint32_t));
    sc->stroke_bind_pos4 = (float *)malloc(n * 4u * sizeof(float));
    sc->cur_bind_pos4    = (float *)malloc(n * 4u * sizeof(float));
    sc->cur_posed_pos4   = (float *)malloc(n * 4u * sizeof(float));
    sc->bind_wnrm4       = (float *)malloc(n * 4u * sizeof(float));
    sc->posed_wnrm4      = (float *)malloc(n * 4u * sizeof(float));
    sc->scratch_pos4     = (float *)malloc(n * 4u * sizeof(float));
    sc->skin_m34         = (EdMat34 *)malloc(n * sizeof(EdMat34));
    sc->inv_skin_m34     = (EdMat34 *)malloc(n * sizeof(EdMat34));
    sc->grab_w_pri       = (float *)malloc(n * sizeof(float));
    sc->grab_w_mir       = (float *)malloc(n * sizeof(float));

    if (!sc->w_rep_v || !sc->stroke_bind_pos4 || !sc->cur_bind_pos4 ||
        !sc->cur_posed_pos4 || !sc->bind_wnrm4 || !sc->posed_wnrm4 ||
        !sc->scratch_pos4 || !sc->skin_m34 || !sc->inv_skin_m34 ||
        !sc->grab_w_pri || !sc->grab_w_mir) {
        sc_free_stroke_buffers(sc);
        return false;
    }
    sc->stroke_cap_w = wc;
    return true;
}

void ed_sculpt_init(EdSculpt *sc) {
    if (!sc) return;
    memset(sc, 0, sizeof(*sc));
    sc->enabled            = false;
    sc->mirror_x           = true;
    sc->lock_ground        = true;
    sc->auto_normals       = true;
    sc->front_faces_only   = false;
    sc->invert             = false;
    sc->part_soft_weights  = true;
    sc->mode               = ED_SCULPT_GRAB;
    sc->falloff            = ED_SCULPT_FO_SMOOTH;
    sc->part_scope         = ED_SCULPT_SCOPE_BONE;
    sc->target_bone        = 0u;
    sc->target_part_id     = 0u;
    sc->radius_m           = ED_SCULPT_RADIUS_DEFAULT_M;
    sc->strength           = ED_SCULPT_STRENGTH_DEFAULT;
    sc->crease_deg         = ED_SCULPT_CREASE_DEFAULT;
    sc->pinch_crease       = 0.25f;
    sc->part_scale_uniform = 1.0f;
    sc->part_scale[0]      = 1.0f;
    sc->part_scale[1]      = 1.0f;
    sc->part_scale[2]      = 1.0f;
    sc->part_scale[3]      = 1.0f;
    sc->grab_inv_hit       = sc_m34_ident();
    sc->scale_drag_factor  = 1.0f;
}

void ed_sculpt_clear_undo(EdSculpt *sc) {
    if (!sc) return;
    for (uint32_t l = 0u; l < BCR_LOD_COUNT; ++l) {
        free(sc->undo.lods[l].pos4);
        free(sc->undo.lods[l].nrm4);
        sc->undo.lods[l].pos4 = NULL;
        sc->undo.lods[l].nrm4 = NULL;
        sc->undo.lods[l].vert_count = 0u;
    }
    sc->undo.valid = false;
    sc->undo.lod_mask = 0u;
    sc->undo.label[0] = '\0';
}

void ed_sculpt_clear_baseline(EdSculpt *sc) {
    if (!sc) return;
    for (uint32_t l = 0u; l < BCR_LOD_COUNT; ++l) {
        free(sc->baseline.pos4[l]);
        sc->baseline.pos4[l] = NULL;
        sc->baseline.vert_count[l] = 0u;
    }
    sc->baseline.valid = false;
}

static bool sc_baseline_matches(const EdSculpt *sc, const EdRig *rig) {
    if (!sc || !sc->baseline.valid || !sc_rig_has_lod0(rig)) return false;
    if (sc->baseline.arch != rig->arch || sc->baseline.source_hash != rig->source_hash) {
        return false;
    }
    for (uint32_t l = 0u; l < BCR_LOD_COUNT; ++l) {
        if (sc->baseline.vert_count[l] != rig->lods[l].vert_count) return false;
        if (rig->lods[l].vert_count > 0u && !sc->baseline.pos4[l]) return false;
    }
    return true;
}

bool ed_sculpt_capture_baseline(EdSculpt *sc, const EdRig *rig, bool force) {
    if (!sc || !sc_rig_has_lod0(rig)) return false;
    if (!force && sc_baseline_matches(sc, rig)) return true;

    ed_sculpt_clear_baseline(sc);
    for (uint32_t l = 0u; l < BCR_LOD_COUNT; ++l) {
        const EdLodMesh *m = &rig->lods[l];
        if (!m->verts || m->vert_count == 0u) continue;
        float *buf = (float *)malloc((size_t)m->vert_count * 4u * sizeof(float));
        if (!buf) {
            ed_sculpt_clear_baseline(sc);
            return false;
        }
        for (uint32_t v = 0u; v < m->vert_count; ++v) {
            buf[v * 4u + 0u] = m->verts[v].pos_ao[0];
            buf[v * 4u + 1u] = m->verts[v].pos_ao[1];
            buf[v * 4u + 2u] = m->verts[v].pos_ao[2];
            buf[v * 4u + 3u] = 1.0f;
        }
        sc->baseline.pos4[l] = buf;
        sc->baseline.vert_count[l] = m->vert_count;
    }
    sc->baseline.arch = rig->arch;
    sc->baseline.source_hash = rig->source_hash;
    sc->baseline.valid = true;
    return true;
}

void ed_sculpt_shutdown(EdSculpt *sc) {
    if (!sc) return;
    sc_free_stroke_buffers(sc);
    ed_sculpt_clear_undo(sc);
    ed_sculpt_clear_baseline(sc);
    sc->stroking = false;
    sc->stroke_dirty = false;
    sc->hover.valid = 0u;
}

/* -------------------------------------------------------------------------- */
/* 3. Weld Sync & Welded Smooth Normals                                       */
/* -------------------------------------------------------------------------- */

void ed_sculpt_sync_weld(EdRig *rig) {
    if (!sc_rig_has_lod0(rig) || !rig->weld) return;
    EdWeldGraph *w = rig->weld;
    const EdLodMesh *l0 = &rig->lods[0];
    if (w->v_count != l0->vert_count || w->w_count == 0u || !w->v_to_w || !w->pos4) return;

    for (uint32_t v = 0u; v < l0->vert_count; ++v) {
        uint32_t wi = w->v_to_w[v];
        if (wi >= w->w_count) continue;
        const float *p = l0->verts[v].pos_ao;
        w->pos4[wi * 4u + 0u] = p[0];
        w->pos4[wi * 4u + 1u] = p[1];
        w->pos4[wi * 4u + 2u] = p[2];
        w->pos4[wi * 4u + 3u] = 1.0f;
    }
    if (w->adj_off && w->adj_nbr && w->adj_len) {
        for (uint32_t wi = 0u; wi < w->w_count; ++wi) {
            const float *pa = &w->pos4[wi * 4u];
            uint32_t b = w->adj_off[wi];
            uint32_t e = w->adj_off[wi + 1u];
            for (uint32_t k = b; k < e; ++k) {
                uint32_t nb = w->adj_nbr[k];
                if (nb < w->w_count) {
                    w->adj_len[k] = sqrtf(sc_dist2_4(pa, &w->pos4[nb * 4u]));
                }
            }
        }
    }
}

/* Computes area-weighted welded normals from `pos4[w_count * 4]`. */
static void sc_compute_welded_normals(const EdLodMesh *m, const EdWeldGraph *w,
                                      const float *pos4, float *out_nrm4) {
    const uint32_t wc = w->w_count;
    memset(out_nrm4, 0, (size_t)wc * 4u * sizeof(float));

    const uint32_t tc = (m->indices ? m->index_count / 3u : 0u);
    double align_sum = 0.0;
    for (uint32_t t = 0u; t < tc; ++t) {
        uint32_t i0 = m->indices[t * 3u + 0u];
        uint32_t i1 = m->indices[t * 3u + 1u];
        uint32_t i2 = m->indices[t * 3u + 2u];
        if (i0 >= m->vert_count || i1 >= m->vert_count || i2 >= m->vert_count) continue;
        uint32_t w0 = w->v_to_w[i0];
        uint32_t w1 = w->v_to_w[i1];
        uint32_t w2 = w->v_to_w[i2];
        if (w0 >= wc || w1 >= wc || w2 >= wc) continue;

        const float *p0 = &pos4[w0 * 4u];
        const float *p1 = &pos4[w1 * 4u];
        const float *p2 = &pos4[w2 * 4u];
        float e1[4] = { p1[0] - p0[0], p1[1] - p0[1], p1[2] - p0[2], 0.0f };
        float e2[4] = { p2[0] - p0[0], p2[1] - p0[1], p2[2] - p0[2], 0.0f };
        float fn[4];
        sc_cross4(e1, e2, fn);
        if (!sc_finite_xyz(fn)) continue;

        out_nrm4[w0 * 4u + 0u] += fn[0]; out_nrm4[w0 * 4u + 1u] += fn[1]; out_nrm4[w0 * 4u + 2u] += fn[2];
        out_nrm4[w1 * 4u + 0u] += fn[0]; out_nrm4[w1 * 4u + 1u] += fn[1]; out_nrm4[w1 * 4u + 2u] += fn[2];
        out_nrm4[w2 * 4u + 0u] += fn[0]; out_nrm4[w2 * 4u + 1u] += fn[1]; out_nrm4[w2 * 4u + 2u] += fn[2];

        align_sum += (double)(sc_dot4(fn, m->verts[i0].nrm)
                            + sc_dot4(fn, m->verts[i1].nrm)
                            + sc_dot4(fn, m->verts[i2].nrm));
    }

    float sign = (align_sum < -1e-6) ? -1.0f : 1.0f;
    for (uint32_t wi = 0u; wi < wc; ++wi) {
        float *n = &out_nrm4[wi * 4u];
        n[0] *= sign; n[1] *= sign; n[2] *= sign;
        if (!sc_norm4(n)) {
            n[0] = 0.0f; n[1] = 1.0f; n[2] = 0.0f; n[3] = 0.0f;
        }
    }
}

static void sc_scatter_weld_to_lod0(EdRig *rig, const float *bind_pos4) {
    EdLodMesh *l0 = &rig->lods[0];
    EdWeldGraph *w = rig->weld;
    for (uint32_t v = 0u; v < l0->vert_count; ++v) {
        uint32_t wi = w->v_to_w[v];
        const float *p = &bind_pos4[wi * 4u];
        l0->verts[v].pos_ao[0] = p[0];
        l0->verts[v].pos_ao[1] = p[1];
        l0->verts[v].pos_ao[2] = p[2];
    }
    memcpy(w->pos4, bind_pos4, (size_t)w->w_count * 4u * sizeof(float));
    rig->mesh_dirty_mask |= 1u;
}

/* -------------------------------------------------------------------------- */
/* 4. Posed-Mesh Raycast & Inverse-LBS Projection                             */
/* -------------------------------------------------------------------------- */

static bool sc_ray_tri_mt(const float ro[4], const float rd[4],
                          const float p0[4], const float p1[4], const float p2[4],
                          float t_min, float t_max,
                          float *out_t, float *out_u, float *out_v) {
    float e1[4] = { p1[0] - p0[0], p1[1] - p0[1], p1[2] - p0[2], 0.0f };
    float e2[4] = { p2[0] - p0[0], p2[1] - p0[1], p2[2] - p0[2], 0.0f };
    float pvec[4];
    sc_cross4(rd, e2, pvec);
    float det = sc_dot4(e1, pvec);
    if (fabsf(det) < 1e-10f) return false;
    float inv_det = 1.0f / det;

    float tvec[4] = { ro[0] - p0[0], ro[1] - p0[1], ro[2] - p0[2], 0.0f };
    float u = sc_dot4(tvec, pvec) * inv_det;
    if (u < 0.0f || u > 1.0f) return false;

    float qvec[4];
    sc_cross4(tvec, e1, qvec);
    float v = sc_dot4(rd, qvec) * inv_det;
    if (v < 0.0f || u + v > 1.0f) return false;

    float t = sc_dot4(e2, qvec) * inv_det;
    if (t < t_min || t >= t_max) return false;

    *out_t = t;
    *out_u = u;
    *out_v = v;
    return true;
}

static void sc_bary_from_pt(const float p[4],
                            const float a[4], const float b[4], const float c[4],
                            float out_bary[4]) {
    float v0[4] = { b[0] - a[0], b[1] - a[1], b[2] - a[2], 0.0f };
    float v1[4] = { c[0] - a[0], c[1] - a[1], c[2] - a[2], 0.0f };
    float v2[4] = { p[0] - a[0], p[1] - a[1], p[2] - a[2], 0.0f };
    float d00 = sc_dot4(v0, v0);
    float d01 = sc_dot4(v0, v1);
    float d11 = sc_dot4(v1, v1);
    float d20 = sc_dot4(v2, v0);
    float d21 = sc_dot4(v2, v1);
    float denom = d00 * d11 - d01 * d01;
    if (fabsf(denom) < 1e-14f) {
        out_bary[0] = 1.0f; out_bary[1] = 0.0f; out_bary[2] = 0.0f; out_bary[3] = 0.0f;
        return;
    }
    float inv = 1.0f / denom;
    float bv = sc_clampf((d11 * d20 - d01 * d21) * inv, 0.0f, 1.0f);
    float bw = sc_clampf((d00 * d21 - d01 * d20) * inv, 0.0f, 1.0f);
    if (bv + bw > 1.0f) {
        float s = 1.0f / (bv + bw);
        bv *= s; bw *= s;
    }
    out_bary[0] = 1.0f - bv - bw;
    out_bary[1] = bv;
    out_bary[2] = bw;
    out_bary[3] = 0.0f;
}

static void sc_fill_hit_bind(const EdLodMesh *m, uint32_t tri,
                             const float bary[4], EdSculptHit *out) {
    uint32_t i0 = m->indices[tri * 3u + 0u];
    uint32_t i1 = m->indices[tri * 3u + 1u];
    uint32_t i2 = m->indices[tri * 3u + 2u];
    const EdLodVert *v0 = &m->verts[i0];
    const EdLodVert *v1 = &m->verts[i1];
    const EdLodVert *v2 = &m->verts[i2];
    float b0 = bary[0], b1 = bary[1], b2 = bary[2];

    for (int k = 0; k < 3; ++k) {
        out->bind_pos_m[k] = b0 * v0->pos_ao[k] + b1 * v1->pos_ao[k] + b2 * v2->pos_ao[k];
        out->bind_nrm_m[k] = b0 * v0->nrm[k]    + b1 * v1->nrm[k]    + b2 * v2->nrm[k];
    }
    out->bind_pos_m[3] = 1.0f;
    out->bind_nrm_m[3] = 0.0f;
    if (!sc_norm4(out->bind_nrm_m)) {
        float e1[4] = { v1->pos_ao[0] - v0->pos_ao[0], v1->pos_ao[1] - v0->pos_ao[1], v1->pos_ao[2] - v0->pos_ao[2], 0.0f };
        float e2[4] = { v2->pos_ao[0] - v0->pos_ao[0], v2->pos_ao[1] - v0->pos_ao[1], v2->pos_ao[2] - v0->pos_ao[2], 0.0f };
        sc_cross4(e1, e2, out->bind_nrm_m);
        sc_norm4(out->bind_nrm_m);
    }
    out->bary[0] = b0; out->bary[1] = b1; out->bary[2] = b2; out->bary[3] = 0.0f;
    out->tri_idx = tri;
    out->nearest_vert = (b0 >= b1 && b0 >= b2) ? i0 : ((b1 >= b2) ? i1 : i2);
    out->valid = 1u;
}

bool ed_sculpt_raycast(const EdRig *rig, const EdPoseSample *pose,
                       const EdSculpt *sc_or_null,
                       const float ro_m[4], const float rd_m[4],
                       EdSculptHit *out_hit) {
    if (out_hit) memset(out_hit, 0, sizeof(*out_hit));
    if (!sc_rig_has_lod0(rig) || !ro_m || !rd_m) return false;
    const EdLodMesh *m = &rig->lods[0];
    if (!m->indices || m->index_count < 3u) return false;
    if (!sc_finite_xyz(ro_m) || !sc_finite_xyz(rd_m)) return false;

    /* Fast path: active stroke already holds live posed welded positions (0 alloc). */
    if (sc_or_null && sc_or_null->stroking && sc_or_null->cur_posed_pos4 &&
        rig->weld && rig->weld->v_count == m->vert_count &&
        sc_or_null->stroke_w_count == rig->weld->w_count &&
        sc_or_null->stroke_arch == rig->arch &&
        sc_or_null->stroke_source_hash == rig->source_hash) {
        const uint32_t *v2w = rig->weld->v_to_w;
        const float *pp = sc_or_null->cur_posed_pos4;
        const uint32_t tc = m->index_count / 3u;
        float best_t = FLT_MAX, best_u = 0.0f, best_v = 0.0f;
        uint32_t best_tri = UINT32_MAX;

        for (uint32_t t = 0u; t < tc; ++t) {
            uint32_t i0 = m->indices[t * 3u + 0u];
            uint32_t i1 = m->indices[t * 3u + 1u];
            uint32_t i2 = m->indices[t * 3u + 2u];
            if (i0 >= m->vert_count || i1 >= m->vert_count || i2 >= m->vert_count) continue;
            float ht, hu, hv;
            if (sc_ray_tri_mt(ro_m, rd_m,
                              &pp[v2w[i0] * 4u], &pp[v2w[i1] * 4u], &pp[v2w[i2] * 4u],
                              1e-5f, best_t, &ht, &hu, &hv)) {
                best_t = ht; best_u = hu; best_v = hv; best_tri = t;
            }
        }
        if (best_tri == UINT32_MAX) return false;
        if (out_hit) {
            uint32_t i0 = m->indices[best_tri * 3u + 0u];
            uint32_t i1 = m->indices[best_tri * 3u + 1u];
            uint32_t i2 = m->indices[best_tri * 3u + 2u];
            const float *p0 = &pp[v2w[i0] * 4u];
            const float *p1 = &pp[v2w[i1] * 4u];
            const float *p2 = &pp[v2w[i2] * 4u];
            float e1[4] = { p1[0] - p0[0], p1[1] - p0[1], p1[2] - p0[2], 0.0f };
            float e2[4] = { p2[0] - p0[0], p2[1] - p0[1], p2[2] - p0[2], 0.0f };
            sc_cross4(e1, e2, out_hit->nrm_m);
            sc_norm4(out_hit->nrm_m);
            if (sc_dot4(out_hit->nrm_m, rd_m) > 0.0f) {
                out_hit->nrm_m[0] = -out_hit->nrm_m[0];
                out_hit->nrm_m[1] = -out_hit->nrm_m[1];
                out_hit->nrm_m[2] = -out_hit->nrm_m[2];
            }
            out_hit->pos_m[0] = ro_m[0] + rd_m[0] * best_t;
            out_hit->pos_m[1] = ro_m[1] + rd_m[1] * best_t;
            out_hit->pos_m[2] = ro_m[2] + rd_m[2] * best_t;
            out_hit->pos_m[3] = 1.0f;
            out_hit->t = best_t;
            float bary[4] = { 1.0f - best_u - best_v, best_u, best_v, 0.0f };
            sc_fill_hit_bind(m, best_tri, bary, out_hit);
        }
        return true;
    }

    /* Idle/hover path: reuse ed_skin_raycast_posed. */
    float hp[4] = { 0.0f, 0.0f, 0.0f, 1.0f };
    float hn[4] = { 0.0f, 1.0f, 0.0f, 0.0f };
    uint32_t tri = UINT32_MAX;
    if (!ed_skin_raycast_posed(rig, NULL, pose, ro_m, rd_m, hp, hn, &tri)) return false;
    if (tri >= m->index_count / 3u) return false;

    if (out_hit) {
        uint32_t i0 = m->indices[tri * 3u + 0u];
        uint32_t i1 = m->indices[tri * 3u + 1u];
        uint32_t i2 = m->indices[tri * 3u + 2u];
        float p0[4], p1[4], p2[4];
        EdMat34 s0 = sc_eval_vert_skin(rig, pose, &m->verts[i0]);
        EdMat34 s1 = sc_eval_vert_skin(rig, pose, &m->verts[i1]);
        EdMat34 s2 = sc_eval_vert_skin(rig, pose, &m->verts[i2]);
        sc_m34_mul_pt(&s0, m->verts[i0].pos_ao, p0);
        sc_m34_mul_pt(&s1, m->verts[i1].pos_ao, p1);
        sc_m34_mul_pt(&s2, m->verts[i2].pos_ao, p2);

        float bary[4];
        sc_bary_from_pt(hp, p0, p1, p2, bary);
        memcpy(out_hit->pos_m, hp, sizeof(hp));
        memcpy(out_hit->nrm_m, hn, sizeof(hn));
        if (sc_dot4(out_hit->nrm_m, rd_m) > 0.0f) {
            out_hit->nrm_m[0] = -out_hit->nrm_m[0];
            out_hit->nrm_m[1] = -out_hit->nrm_m[1];
            out_hit->nrm_m[2] = -out_hit->nrm_m[2];
        }
        float d[4] = { hp[0] - ro_m[0], hp[1] - ro_m[1], hp[2] - ro_m[2], 0.0f };
        float rd_l2 = sc_dot4(rd_m, rd_m);
        out_hit->t = rd_l2 > 1e-12f ? (sc_dot4(d, rd_m) / rd_l2) : sc_len4(d);
        sc_fill_hit_bind(m, tri, bary, out_hit);
    }
    return true;
}

void ed_sculpt_inv_lbs_delta(const EdRig *rig, const EdPoseSample *pose,
                             uint32_t vert_idx,
                             const float delta_posed[4],
                             float out_delta_bind[4]) {
    if (!out_delta_bind) return;
    if (!delta_posed) {
        out_delta_bind[0] = out_delta_bind[1] = out_delta_bind[2] = out_delta_bind[3] = 0.0f;
        return;
    }
    if (!sc_rig_has_lod0(rig) || !pose || vert_idx >= rig->lods[0].vert_count) {
        out_delta_bind[0] = delta_posed[0];
        out_delta_bind[1] = delta_posed[1];
        out_delta_bind[2] = delta_posed[2];
        out_delta_bind[3] = 0.0f;
        return;
    }
    EdMat34 s = sc_eval_vert_skin(rig, pose, &rig->lods[0].verts[vert_idx]);
    EdMat34 inv_s = sc_m34_inv3_safe(&s);
    sc_apply_inv_lbs_clamped(&inv_s, delta_posed, out_delta_bind);
}

/* -------------------------------------------------------------------------- */
/* 5. Smooth / Creased Normals & Bounds                                       */
/* -------------------------------------------------------------------------- */

/* Lightweight temporary position weld for LOD1/LOD2 (or when weld == NULL). */
static uint32_t *sc_build_temp_v2w(const EdLodMesh *m, uint32_t *out_wc) {
    const uint32_t vc = m->vert_count;
    uint32_t *v2w = (uint32_t *)malloc((size_t)vc * sizeof(uint32_t));
    if (!v2w) return NULL;

    uint32_t hcap = 16u;
    while (hcap < vc * 2u) hcap <<= 1u;
    uint32_t hmask = hcap - 1u;
    uint32_t *head = (uint32_t *)malloc((size_t)hcap * sizeof(uint32_t));
    uint32_t *next = (uint32_t *)malloc((size_t)vc * sizeof(uint32_t));
    uint32_t *rep  = (uint32_t *)malloc((size_t)vc * sizeof(uint32_t));
    if (!head || !next || !rep) {
        free(head); free(next); free(rep); free(v2w);
        return NULL;
    }
    for (uint32_t i = 0u; i < hcap; ++i) head[i] = UINT32_MAX;

    const float eps = 1e-4f;
    const float inv_eps = 1.0f / eps;
    const float eps2 = eps * eps;
    uint32_t wc = 0u;

    for (uint32_t v = 0u; v < vc; ++v) {
        const float *p = m->verts[v].pos_ao;
        float px = isfinite(p[0]) ? p[0] : 0.0f;
        float py = isfinite(p[1]) ? p[1] : 0.0f;
        float pz = isfinite(p[2]) ? p[2] : 0.0f;
        int32_t cx = (int32_t)floorf(sc_clampf(px * inv_eps, -1e7f, 1e7f));
        int32_t cy = (int32_t)floorf(sc_clampf(py * inv_eps, -1e7f, 1e7f));
        int32_t cz = (int32_t)floorf(sc_clampf(pz * inv_eps, -1e7f, 1e7f));

        uint32_t found = UINT32_MAX;
        for (int32_t dz = -1; dz <= 1 && found == UINT32_MAX; ++dz) {
            for (int32_t dy = -1; dy <= 1 && found == UINT32_MAX; ++dy) {
                for (int32_t dx = -1; dx <= 1; ++dx) {
                    uint32_t h = ((uint32_t)(cx + dx) * 73856093u)
                               ^ ((uint32_t)(cy + dy) * 19349663u)
                               ^ ((uint32_t)(cz + dz) * 83492791u);
                    for (uint32_t wi = head[h & hmask]; wi != UINT32_MAX; wi = next[wi]) {
                        const float *q = m->verts[rep[wi]].pos_ao;
                        float ex = px - q[0], ey = py - q[1], ez = pz - q[2];
                        if (ex * ex + ey * ey + ez * ez <= eps2) {
                            found = wi;
                            break;
                        }
                    }
                    if (found != UINT32_MAX) break;
                }
            }
        }
        if (found == UINT32_MAX) {
            found = wc++;
            rep[found] = v;
            uint32_t h = ((uint32_t)cx * 73856093u)
                       ^ ((uint32_t)cy * 19349663u)
                       ^ ((uint32_t)cz * 83492791u);
            next[found] = head[h & hmask];
            head[h & hmask] = found;
        }
        v2w[v] = found;
    }

    free(head); free(next); free(rep);
    *out_wc = wc;
    return v2w;
}

void ed_sculpt_recompute_normals_mesh(EdLodMesh *mesh,
                                      const EdWeldGraph *weld_or_null,
                                      float crease_deg) {
    if (!mesh || !mesh->verts || !mesh->indices ||
        mesh->vert_count == 0u || mesh->index_count < 3u) {
        return;
    }
    const uint32_t vc = mesh->vert_count;
    const uint32_t tc = mesh->index_count / 3u;
    const float deg = sc_clampf(isfinite(crease_deg) ? crease_deg : ED_SCULPT_CREASE_DEFAULT,
                                0.0f, 180.0f);
    const float cos_thresh = (deg >= 179.99f) ? -2.0f
                           : ((deg <= 0.01f)  ?  2.0f : cosf(deg * (SC_PI / 180.0f)));

    uint32_t *tmp_v2w = NULL;
    const uint32_t *v2w = NULL;
    uint32_t wc = 0u;
    if (weld_or_null && weld_or_null->v_count == vc &&
        weld_or_null->w_count > 0u && weld_or_null->v_to_w) {
        v2w = weld_or_null->v_to_w;
        wc  = weld_or_null->w_count;
    } else if (deg > 0.01f) {
        tmp_v2w = sc_build_temp_v2w(mesh, &wc);
        v2w = tmp_v2w;
    }

    float *fa4  = (float *)malloc((size_t)tc * 4u * sizeof(float)); /* area-weighted */
    float *fn4  = (float *)malloc((size_t)tc * 4u * sizeof(float)); /* unit */
    float *ref4 = (float *)calloc((size_t)vc * 4u, sizeof(float));  /* per-corner own sum */
    if (!fa4 || !fn4 || !ref4) {
        free(fa4); free(fn4); free(ref4); free(tmp_v2w);
        return;
    }

    /* 1. Face normals + winding check against existing vertex normals. */
    double align_sum = 0.0;
    for (uint32_t t = 0u; t < tc; ++t) {
        uint32_t i0 = mesh->indices[t * 3u + 0u];
        uint32_t i1 = mesh->indices[t * 3u + 1u];
        uint32_t i2 = mesh->indices[t * 3u + 2u];
        float *fa = &fa4[t * 4u];
        float *fn = &fn4[t * 4u];
        if (i0 >= vc || i1 >= vc || i2 >= vc) {
            fa[0] = fa[1] = fa[2] = fa[3] = 0.0f;
            fn[0] = fn[1] = fn[2] = fn[3] = 0.0f;
            continue;
        }
        const float *p0 = mesh->verts[i0].pos_ao;
        const float *p1 = mesh->verts[i1].pos_ao;
        const float *p2 = mesh->verts[i2].pos_ao;
        float e1[4] = { p1[0] - p0[0], p1[1] - p0[1], p1[2] - p0[2], 0.0f };
        float e2[4] = { p2[0] - p0[0], p2[1] - p0[1], p2[2] - p0[2], 0.0f };
        sc_cross4(e1, e2, fa);
        float l2 = sc_dot4(fa, fa);
        if (!isfinite(l2) || l2 < 1e-20f) {
            fa[0] = fa[1] = fa[2] = fa[3] = 0.0f;
            fn[0] = fn[1] = fn[2] = fn[3] = 0.0f;
            continue;
        }
        float inv = 1.0f / sqrtf(l2);
        fn[0] = fa[0] * inv; fn[1] = fa[1] * inv; fn[2] = fa[2] * inv; fn[3] = 1.0f;
        align_sum += (double)(sc_dot4(fa, mesh->verts[i0].nrm)
                            + sc_dot4(fa, mesh->verts[i1].nrm)
                            + sc_dot4(fa, mesh->verts[i2].nrm));
    }

    if (align_sum < -1e-6) {
        for (uint32_t t = 0u; t < tc; ++t) {
            fa4[t * 4u + 0u] = -fa4[t * 4u + 0u];
            fa4[t * 4u + 1u] = -fa4[t * 4u + 1u];
            fa4[t * 4u + 2u] = -fa4[t * 4u + 2u];
            fn4[t * 4u + 0u] = -fn4[t * 4u + 0u];
            fn4[t * 4u + 1u] = -fn4[t * 4u + 1u];
            fn4[t * 4u + 2u] = -fn4[t * 4u + 2u];
        }
    }

    /* 2. Accumulate each split vertex's own incident face normals. */
    for (uint32_t t = 0u; t < tc; ++t) {
        if (fn4[t * 4u + 3u] == 0.0f) continue;
        const float *fa = &fa4[t * 4u];
        for (uint32_t c = 0u; c < 3u; ++c) {
            uint32_t vi = mesh->indices[t * 3u + c];
            ref4[vi * 4u + 0u] += fa[0];
            ref4[vi * 4u + 1u] += fa[1];
            ref4[vi * 4u + 2u] += fa[2];
        }
    }

    /* 3. If crease_deg == 0 or no weld, each split vertex keeps its own faces. */
    if (!v2w || wc == 0u || deg <= 0.01f) {
        for (uint32_t v = 0u; v < vc; ++v) {
            float n[4] = { ref4[v * 4u + 0u], ref4[v * 4u + 1u], ref4[v * 4u + 2u], 0.0f };
            if (sc_norm4(n)) {
                memcpy(mesh->verts[v].nrm, n, sizeof(n));
            }
        }
        free(fa4); free(fn4); free(ref4); free(tmp_v2w);
        return;
    }

    /* 4. Build welded-vertex -> incident-triangle CSR to average across smooth
     *    UV/material seams while preserving hard edges above `crease_deg`. */
    uint32_t *w_off  = (uint32_t *)calloc((size_t)wc + 1u, sizeof(uint32_t));
    uint32_t *w_tris = (uint32_t *)malloc((size_t)tc * 3u * sizeof(uint32_t));
    uint32_t *w_cur  = (uint32_t *)malloc((size_t)wc * sizeof(uint32_t));
    if (!w_off || !w_tris || !w_cur) {
        for (uint32_t v = 0u; v < vc; ++v) {
            float n[4] = { ref4[v * 4u + 0u], ref4[v * 4u + 1u], ref4[v * 4u + 2u], 0.0f };
            if (sc_norm4(n)) memcpy(mesh->verts[v].nrm, n, sizeof(n));
        }
        free(w_off); free(w_tris); free(w_cur);
        free(fa4); free(fn4); free(ref4); free(tmp_v2w);
        return;
    }

    for (uint32_t t = 0u; t < tc; ++t) {
        if (fn4[t * 4u + 3u] == 0.0f) continue;
        for (uint32_t c = 0u; c < 3u; ++c) {
            uint32_t wi = v2w[mesh->indices[t * 3u + c]];
            if (wi < wc) w_off[wi + 1u]++;
        }
    }
    for (uint32_t wi = 0u; wi < wc; ++wi) {
        w_off[wi + 1u] += w_off[wi];
        w_cur[wi] = w_off[wi];
    }
    for (uint32_t t = 0u; t < tc; ++t) {
        if (fn4[t * 4u + 3u] == 0.0f) continue;
        for (uint32_t c = 0u; c < 3u; ++c) {
            uint32_t wi = v2w[mesh->indices[t * 3u + c]];
            if (wi < wc) w_tris[w_cur[wi]++] = t;
        }
    }

    for (uint32_t v = 0u; v < vc; ++v) {
        float rn[4] = { ref4[v * 4u + 0u], ref4[v * 4u + 1u], ref4[v * 4u + 2u], 0.0f };
        bool has_ref = sc_norm4(rn);
        if (!has_ref) {
            memcpy(rn, mesh->verts[v].nrm, sizeof(rn));
            if (!sc_norm4(rn)) continue;
        }
        uint32_t wi = v2w[v];
        float acc[4] = { 0.0f, 0.0f, 0.0f, 0.0f };
        if (wi < wc) {
            uint32_t b = w_off[wi], e = w_off[wi + 1u];
            for (uint32_t k = b; k < e; ++k) {
                uint32_t t = w_tris[k];
                const float *fn = &fn4[t * 4u];
                if (sc_dot4(fn, rn) >= cos_thresh) {
                    const float *fa = &fa4[t * 4u];
                    acc[0] += fa[0];
                    acc[1] += fa[1];
                    acc[2] += fa[2];
                }
            }
        }
        if (sc_norm4(acc)) {
            memcpy(mesh->verts[v].nrm, acc, sizeof(acc));
        } else if (has_ref) {
            memcpy(mesh->verts[v].nrm, rn, sizeof(rn));
        }
    }

    free(w_off); free(w_tris); free(w_cur);
    free(fa4); free(fn4); free(ref4); free(tmp_v2w);
}

void ed_sculpt_recompute_normals(EdRig *rig, uint32_t lod_idx, float crease_deg) {
    if (!rig || !rig->lods || lod_idx >= BCR_LOD_COUNT) return;
    EdLodMesh *m = &rig->lods[lod_idx];
    if (!m->verts || m->vert_count == 0u) return;
    const EdWeldGraph *w = (lod_idx == 0u) ? rig->weld : NULL;
    ed_sculpt_recompute_normals_mesh(m, w, crease_deg);
    rig->mesh_dirty_mask |= (1u << lod_idx);
}

void ed_sculpt_recompute_bounds(EdRig *rig, bool include_clips) {
    if (!sc_rig_has_lod0(rig)) return;
    if (include_clips) {
        ed_rig_update_bounds(rig);
    } else {
        const EdLodMesh *l0 = &rig->lods[0];
        float mn[4] = {  1e9f,  1e9f,  1e9f, rig->bounds_min[3] };
        float mx[4] = { -1e9f, -1e9f, -1e9f, rig->bounds_max[3] };
        for (uint32_t v = 0u; v < l0->vert_count; ++v) {
            const float *p = l0->verts[v].pos_ao;
            if (!sc_finite_xyz(p)) continue;
            for (int i = 0; i < 3; ++i) {
                if (p[i] < mn[i]) mn[i] = p[i];
                if (p[i] > mx[i]) mx[i] = p[i];
            }
        }
        if (mn[0] <= mx[0]) {
            memcpy(rig->bounds_min, mn, sizeof(mn));
            memcpy(rig->bounds_max, mx, sizeof(mx));
        }
    }
    if (!isfinite(rig->bounds_min[3]) || rig->bounds_min[3] <= 0.0f) {
        float rx = 0.5f * (rig->bounds_max[0] - rig->bounds_min[0]);
        float rz = 0.5f * (rig->bounds_max[2] - rig->bounds_min[2]);
        rig->bounds_min[3] = fmaxf(0.1f, sqrtf(rx * rx + rz * rz));
    }
    if (!isfinite(rig->bounds_max[3]) || rig->bounds_max[3] <= 0.0f) {
        rig->bounds_max[3] = fmaxf(0.1f, rig->bounds_max[1] - rig->bounds_min[1]);
    }
}

/* -------------------------------------------------------------------------- */
/* 6. 1-Stroke Undo Snapshot                                                  */
/* -------------------------------------------------------------------------- */

bool ed_sculpt_push_undo(EdSculpt *sc, const EdRig *rig,
                         uint32_t lod_mask, const char *label) {
    if (!sc || !sc_rig_has_lod0(rig)) return false;
    uint32_t mask = lod_mask & ((1u << BCR_LOD_COUNT) - 1u);
    if (mask == 0u) mask = 1u;

    for (uint32_t l = 0u; l < BCR_LOD_COUNT; ++l) {
        EdSculptLodSnap *sn = &sc->undo.lods[l];
        if (!(mask & (1u << l))) {
            sn->vert_count = 0u;
            continue;
        }
        const EdLodMesh *m = &rig->lods[l];
        if (!m->verts || m->vert_count == 0u) {
            mask &= ~(1u << l);
            sn->vert_count = 0u;
            continue;
        }
        if (sn->vert_count != m->vert_count || !sn->pos4 || !sn->nrm4) {
            free(sn->pos4); free(sn->nrm4);
            sn->pos4 = (float *)malloc((size_t)m->vert_count * 4u * sizeof(float));
            sn->nrm4 = (float *)malloc((size_t)m->vert_count * 4u * sizeof(float));
            if (!sn->pos4 || !sn->nrm4) {
                ed_sculpt_clear_undo(sc);
                return false;
            }
            sn->vert_count = m->vert_count;
        }
        for (uint32_t v = 0u; v < m->vert_count; ++v) {
            memcpy(&sn->pos4[v * 4u], m->verts[v].pos_ao, 16u);
            memcpy(&sn->nrm4[v * 4u], m->verts[v].nrm,    16u);
        }
    }
    if (mask == 0u) return false;

    memcpy(sc->undo.bounds_min, rig->bounds_min, 16u);
    memcpy(sc->undo.bounds_max, rig->bounds_max, 16u);
    sc->undo.arch = rig->arch;
    sc->undo.source_hash = rig->source_hash;
    sc->undo.lod_mask = mask;
    sc->undo.mesh_dirty_mask = rig->mesh_dirty_mask;
    sc->undo.valid = true;
    snprintf(sc->undo.label, sizeof(sc->undo.label), "%s", label ? label : "Sculpt");
    return true;
}

bool ed_sculpt_can_undo(const EdSculpt *sc, const EdRig *rig) {
    if (!sc || !sc->undo.valid || !sc_rig_has_lod0(rig)) return false;
    if (sc->undo.arch != rig->arch || sc->undo.source_hash != rig->source_hash) return false;
    for (uint32_t l = 0u; l < BCR_LOD_COUNT; ++l) {
        if (!(sc->undo.lod_mask & (1u << l))) continue;
        if (sc->undo.lods[l].vert_count != rig->lods[l].vert_count) return false;
        if (!sc->undo.lods[l].pos4 || !sc->undo.lods[l].nrm4) return false;
    }
    return true;
}

bool ed_sculpt_undo(EdSculpt *sc, EdRig *rig) {
    if (!ed_sculpt_can_undo(sc, rig)) return false;
    for (uint32_t l = 0u; l < BCR_LOD_COUNT; ++l) {
        if (!(sc->undo.lod_mask & (1u << l))) continue;
        const EdSculptLodSnap *sn = &sc->undo.lods[l];
        EdLodMesh *m = &rig->lods[l];
        for (uint32_t v = 0u; v < m->vert_count; ++v) {
            m->verts[v].pos_ao[0] = sn->pos4[v * 4u + 0u];
            m->verts[v].pos_ao[1] = sn->pos4[v * 4u + 1u];
            m->verts[v].pos_ao[2] = sn->pos4[v * 4u + 2u];
            memcpy(m->verts[v].nrm, &sn->nrm4[v * 4u], 16u);
        }
        rig->mesh_dirty_mask |= (1u << l);
    }
    memcpy(rig->bounds_min, sc->undo.bounds_min, 16u);
    memcpy(rig->bounds_max, sc->undo.bounds_max, 16u);
    if (sc->undo.lod_mask & 1u) ed_sculpt_sync_weld(rig);
    sc->undo.valid = false;
    return true;
}

/* -------------------------------------------------------------------------- */
/* 7. Scale-Part Helper (Bone or part_id)                                     */
/* -------------------------------------------------------------------------- */

static float sc_vert_bone_weight(const EdLodVert *lv, uint32_t bone, bool soft) {
    if (!soft) {
        return (lv->weights[0] > 0u && lv->joints[0] == bone) ? 1.0f : 0.0f;
    }
    float w = 0.0f;
    for (int k = 0; k < 4; ++k) {
        if (lv->joints[k] == bone && lv->weights[k] > 0u) {
            w += (float)lv->weights[k] * (1.0f / 255.0f);
        }
    }
    return sc_clampf(w, 0.0f, 1.0f);
}

static uint32_t sc_eval_scale_part_from_base(const EdRig *rig,
                                             const float *base_wpos4,
                                             const uint32_t *w_rep_v,
                                             EdSculptPartScope scope,
                                             uint32_t id,
                                             const float scale4[4],
                                             bool soft_weights,
                                             bool mirror_x,
                                             bool lock_ground,
                                             float *out_wpos4) {
    const EdWeldGraph *w = rig->weld;
    const EdLodMesh *l0 = &rig->lods[0];
    const uint32_t wc = w->w_count;
    const float sx = sc_clampf(isfinite(scale4[0]) ? scale4[0] : 1.0f, 0.05f, 8.0f);
    const float sy = sc_clampf(isfinite(scale4[1]) ? scale4[1] : 1.0f, 0.05f, 8.0f);
    const float sz = sc_clampf(isfinite(scale4[2]) ? scale4[2] : 1.0f, 0.05f, 8.0f);

    memcpy(out_wpos4, base_wpos4, (size_t)wc * 4u * sizeof(float));
    uint32_t touched = 0u;

    if (scope == ED_SCULPT_SCOPE_BONE) {
        if (id >= rig->bone_count) return 0u;
        int32_t mir_b = -1;
        if (mirror_x) {
            int16_t mb = rig->bones[id].mirror;
            if (mb >= 0 && (uint32_t)mb < rig->bone_count && (uint32_t)mb != id) {
                mir_b = (int32_t)mb;
            }
        }
        float piv0[4] = {
            rig->bones[id].head[0], rig->bones[id].head[1], rig->bones[id].head[2], 1.0f
        };
        float piv1[4] = { -piv0[0], piv0[1], piv0[2], 1.0f };
        if (mir_b >= 0 && sc_finite_xyz(rig->bones[mir_b].head)) {
            piv1[0] = rig->bones[mir_b].head[0];
            piv1[1] = rig->bones[mir_b].head[1];
            piv1[2] = rig->bones[mir_b].head[2];
        }
        if (!sc_finite_xyz(piv0)) { piv0[0] = piv0[1] = piv0[2] = 0.0f; }

        for (uint32_t wi = 0u; wi < wc; ++wi) {
            const EdLodVert *lv = &l0->verts[w_rep_v[wi]];
            float w0 = sc_vert_bone_weight(lv, id, soft_weights);
            float w1 = (mir_b >= 0) ? sc_vert_bone_weight(lv, (uint32_t)mir_b, soft_weights) : 0.0f;
            float wt = w0 + w1;
            if (wt <= 1e-5f) continue;

            const float *bp = &base_wpos4[wi * 4u];
            float d0[4] = {
                (bp[0] - piv0[0]) * (sx - 1.0f),
                (bp[1] - piv0[1]) * (sy - 1.0f),
                (bp[2] - piv0[2]) * (sz - 1.0f),
                0.0f
            };
            float d1[4] = { 0.0f, 0.0f, 0.0f, 0.0f };
            if (w1 > 1e-5f) {
                d1[0] = (bp[0] - piv1[0]) * (sx - 1.0f);
                d1[1] = (bp[1] - piv1[1]) * (sy - 1.0f);
                d1[2] = (bp[2] - piv1[2]) * (sz - 1.0f);
            }
            float wmax = fmaxf(w0, w1);
            float blend = wmax / wt;
            float nx = bp[0] + (d0[0] * w0 + d1[0] * w1) * blend;
            float ny = bp[1] + (d0[1] * w0 + d1[1] * w1) * blend;
            float nz = bp[2] + (d0[2] * w0 + d1[2] * w1) * blend;
            if (mirror_x && fabsf(bp[0]) <= ED_SCULPT_MIDLINE_EPS_M) nx = 0.0f;
            if (lock_ground && ny < 0.0f) ny = 0.0f;
            out_wpos4[wi * 4u + 0u] = nx;
            out_wpos4[wi * 4u + 1u] = ny;
            out_wpos4[wi * 4u + 2u] = nz;
            out_wpos4[wi * 4u + 3u] = 1.0f;
            ++touched;
        }
    } else {
        uint8_t pid = (uint8_t)(id & 0xFFu);
        float piv[4] = { 0.0f, 0.0f, 0.0f, 1.0f };
        uint32_t cnt = 0u;
        bool has_pos_x = false, has_neg_x = false;
        for (uint32_t wi = 0u; wi < wc; ++wi) {
            uint8_t wp = w->part_id ? w->part_id[wi] : l0->verts[w_rep_v[wi]].meta[1];
            if (wp != pid) continue;
            const float *bp = &base_wpos4[wi * 4u];
            piv[0] += bp[0]; piv[1] += bp[1]; piv[2] += bp[2];
            if (bp[0] >  0.01f) has_pos_x = true;
            if (bp[0] < -0.01f) has_neg_x = true;
            ++cnt;
        }
        if (cnt == 0u) return 0u;
        float inv = 1.0f / (float)cnt;
        piv[0] *= inv; piv[1] *= inv; piv[2] *= inv;
        if (mirror_x && has_pos_x && has_neg_x) piv[0] = 0.0f;

        for (uint32_t wi = 0u; wi < wc; ++wi) {
            uint8_t wp = w->part_id ? w->part_id[wi] : l0->verts[w_rep_v[wi]].meta[1];
            if (wp != pid) continue;
            const float *bp = &base_wpos4[wi * 4u];
            float nx = piv[0] + (bp[0] - piv[0]) * sx;
            float ny = piv[1] + (bp[1] - piv[1]) * sy;
            float nz = piv[2] + (bp[2] - piv[2]) * sz;
            if (mirror_x && has_pos_x && has_neg_x &&
                fabsf(bp[0]) <= ED_SCULPT_MIDLINE_EPS_M) {
                nx = 0.0f;
            }
            if (lock_ground && ny < 0.0f) ny = 0.0f;
            out_wpos4[wi * 4u + 0u] = nx;
            out_wpos4[wi * 4u + 1u] = ny;
            out_wpos4[wi * 4u + 2u] = nz;
            out_wpos4[wi * 4u + 3u] = 1.0f;
            ++touched;
        }
    }
    return touched;
}

uint32_t ed_sculpt_scale_part(EdSculpt *sc, EdRig *rig,
                              EdSculptPartScope scope, uint32_t id,
                              const float scale4[4], bool soft_weights) {
    if (!sc_ensure_weld(rig) || !scale4) return 0u;
    if (sc) {
        ed_sculpt_capture_baseline(sc, rig, false);
        ed_sculpt_push_undo(sc, rig, 1u, "Scale-Part");
    }

    const EdWeldGraph *w = rig->weld;
    const uint32_t wc = w->w_count;
    uint32_t *rep = (uint32_t *)malloc((size_t)wc * sizeof(uint32_t));
    float *out_p  = (float *)malloc((size_t)wc * 4u * sizeof(float));
    if (!rep || !out_p) { free(rep); free(out_p); return 0u; }

    for (uint32_t wi = 0u; wi < wc; ++wi) rep[wi] = 0u;
    for (uint32_t v = rig->lods[0].vert_count; v > 0u; --v) {
        rep[w->v_to_w[v - 1u]] = v - 1u;
    }

    bool mir = sc ? sc->mirror_x : true;
    bool gnd = sc ? sc->lock_ground : true;
    uint32_t touched = sc_eval_scale_part_from_base(rig, w->pos4, rep, scope, id,
                                                    scale4, soft_weights, mir, gnd, out_p);
    if (touched > 0u) {
        sc_scatter_weld_to_lod0(rig, out_p);
        ed_sculpt_sync_weld(rig);
        if (!sc || sc->auto_normals) {
            ed_sculpt_recompute_normals(rig, 0u, sc ? sc->crease_deg : ED_SCULPT_CREASE_DEFAULT);
        }
        ed_sculpt_recompute_bounds(rig, true);
        if (sc) sc->last_touched_verts = touched;
    }
    free(rep);
    free(out_p);
    return touched;
}

/* -------------------------------------------------------------------------- */
/* 8. Explicit Brush Stroke API (All 6 Modes)                                 */
/* -------------------------------------------------------------------------- */

static bool sc_stroke_valid(const EdSculpt *sc, const EdRig *rig) {
    return sc && sc->stroking && sc_rig_has_lod0(rig) && rig->weld &&
           rig->weld->w_count == sc->stroke_w_count &&
           rig->weld->v_count == sc->stroke_v_count &&
           rig->arch == sc->stroke_arch &&
           rig->source_hash == sc->stroke_source_hash;
}

static void sc_refresh_posed_cache(EdSculpt *sc) {
    const uint32_t wc = sc->stroke_w_count;
    if (!sc->stroke_has_pose) {
        memcpy(sc->cur_posed_pos4, sc->cur_bind_pos4, (size_t)wc * 4u * sizeof(float));
        memcpy(sc->posed_wnrm4, sc->bind_wnrm4, (size_t)wc * 4u * sizeof(float));
        return;
    }
    for (uint32_t wi = 0u; wi < wc; ++wi) {
        sc_m34_mul_pt(&sc->skin_m34[wi], &sc->cur_bind_pos4[wi * 4u],
                      &sc->cur_posed_pos4[wi * 4u]);
        /* Normal transforms by (A^-1)^T */
        sc_m34_mul_t_dir(&sc->inv_skin_m34[wi], &sc->bind_wnrm4[wi * 4u],
                         &sc->posed_wnrm4[wi * 4u]);
        sc_norm4(&sc->posed_wnrm4[wi * 4u]);
    }
}

bool ed_sculpt_stroke_begin(EdSculpt *sc, EdRig *rig,
                            const EdPoseSample *pose,
                            const EdSculptHit *hit,
                            const float cam_fwd_m[4],
                            EdSculptMode mode_override,
                            bool invert) {
    if (!sc || !hit || !hit->valid || !sc_ensure_weld(rig)) return false;
    if (sc->stroking) ed_sculpt_stroke_end(sc, rig);

    ed_sculpt_sync_weld(rig);
    ed_sculpt_capture_baseline(sc, rig, false);

    const EdWeldGraph *w = rig->weld;
    const EdLodMesh *l0 = &rig->lods[0];
    const uint32_t wc = w->w_count;
    if (!sc_reserve_stroke_buffers(sc, wc)) return false;

    EdSculptMode mode = ((uint32_t)mode_override < ED_SCULPT_MODE_COUNT)
                      ? mode_override : sc->mode;
    ed_sculpt_push_undo(sc, rig, 1u, ed_sculpt_mode_label(mode));

    sc->stroke_w_count     = wc;
    sc->stroke_v_count     = l0->vert_count;
    sc->stroke_arch        = rig->arch;
    sc->stroke_source_hash = rig->source_hash;
    sc->stroke_mode        = mode;
    sc->stroke_invert      = invert;
    sc->stroke_dirty       = false;
    sc->stroke_has_pose    = (pose != NULL && rig->bone_count > 0u);
    sc->last_touched_verts = 0u;

    for (uint32_t wi = 0u; wi < wc; ++wi) sc->w_rep_v[wi] = 0u;
    for (uint32_t v = l0->vert_count; v > 0u; --v) {
        sc->w_rep_v[w->v_to_w[v - 1u]] = v - 1u;
    }

    memcpy(sc->stroke_bind_pos4, w->pos4, (size_t)wc * 4u * sizeof(float));
    memcpy(sc->cur_bind_pos4,    w->pos4, (size_t)wc * 4u * sizeof(float));

    for (uint32_t wi = 0u; wi < wc; ++wi) {
        if (sc->stroke_has_pose) {
            sc->skin_m34[wi]     = sc_eval_vert_skin(rig, pose, &l0->verts[sc->w_rep_v[wi]]);
            sc->inv_skin_m34[wi] = sc_m34_inv3_safe(&sc->skin_m34[wi]);
        } else {
            sc->skin_m34[wi]     = sc_m34_ident();
            sc->inv_skin_m34[wi] = sc_m34_ident();
        }
    }

    sc_compute_welded_normals(l0, w, sc->cur_bind_pos4, sc->bind_wnrm4);
    sc_refresh_posed_cache(sc);

    /* Anchors for Grab & Flatten */
    memcpy(sc->grab_origin_m, hit->pos_m, 16u);
    memcpy(sc->grab_cur_m,    hit->pos_m, 16u);
    if (cam_fwd_m && sc_finite_xyz(cam_fwd_m) && sc_len4(cam_fwd_m) > 1e-6f) {
        sc->grab_plane_n[0] = -cam_fwd_m[0];
        sc->grab_plane_n[1] = -cam_fwd_m[1];
        sc->grab_plane_n[2] = -cam_fwd_m[2];
        sc->grab_plane_n[3] = 0.0f;
        sc_norm4(sc->grab_plane_n);
    } else {
        memcpy(sc->grab_plane_n, hit->nrm_m, 16u);
        sc_norm4(sc->grab_plane_n);
    }

    memcpy(sc->flat_pos_m,    hit->pos_m,      16u);
    memcpy(sc->flat_nrm_m,    hit->nrm_m,      16u);
    memcpy(sc->flat_bind_pos, hit->bind_pos_m, 16u);
    memcpy(sc->flat_bind_nrm, hit->bind_nrm_m, 16u);
    sc_norm4(sc->flat_nrm_m);
    sc_norm4(sc->flat_bind_nrm);

    /* Barycentric-blended inverse-LBS at hit triangle for symmetric Grab */
    if (sc->stroke_has_pose && l0->indices && hit->tri_idx < l0->index_count / 3u) {
        uint32_t w0 = w->v_to_w[l0->indices[hit->tri_idx * 3u + 0u]];
        uint32_t w1 = w->v_to_w[l0->indices[hit->tri_idx * 3u + 1u]];
        uint32_t w2 = w->v_to_w[l0->indices[hit->tri_idx * 3u + 2u]];
        EdMat34 sh;
        for (int i = 0; i < 12; ++i) {
            sh.r[i] = hit->bary[0] * sc->skin_m34[w0].r[i]
                    + hit->bary[1] * sc->skin_m34[w1].r[i]
                    + hit->bary[2] * sc->skin_m34[w2].r[i];
        }
        sc->grab_inv_hit = sc_m34_inv3_safe(&sh);
    } else {
        sc->grab_inv_hit = sc_m34_ident();
    }

    /* Freeze Grab falloff weights at stroke start (elastic, never slips off). */
    const float rad = fmaxf(ED_SCULPT_RADIUS_MIN_M, sc->radius_m);
    const float inv_r = 1.0f / rad;
    const float r2 = rad * rad;
    const float mir_b[4] = { -hit->bind_pos_m[0], hit->bind_pos_m[1], hit->bind_pos_m[2], 1.0f };
    const float mir_bn[4] = { -hit->bind_nrm_m[0], hit->bind_nrm_m[1], hit->bind_nrm_m[2], 0.0f };

    for (uint32_t wi = 0u; wi < wc; ++wi) {
        float wp = 0.0f, wm = 0.0f;
        float dp2 = sc_dist2_4(&sc->cur_posed_pos4[wi * 4u], hit->pos_m);
        if (dp2 < r2) {
            if (!sc->front_faces_only ||
                sc_dot4(&sc->posed_wnrm4[wi * 4u], hit->nrm_m) >= -0.05f) {
                wp = ed_sculpt_eval_falloff(sc->falloff, sqrtf(dp2) * inv_r);
            }
        }
        if (sc->mirror_x) {
            float dm2 = sc_dist2_4(&sc->stroke_bind_pos4[wi * 4u], mir_b);
            if (dm2 < r2) {
                if (!sc->front_faces_only ||
                    sc_dot4(&sc->bind_wnrm4[wi * 4u], mir_bn) >= -0.05f) {
                    wm = ed_sculpt_eval_falloff(sc->falloff, sqrtf(dm2) * inv_r);
                }
            }
        }
        sc->grab_w_pri[wi] = wp;
        sc->grab_w_mir[wi] = wm;
    }

    /* In Scale-Part mode, auto-pick the hit vertex's dominant bone / part_id. */
    if (mode == ED_SCULPT_SCALE_PART && hit->nearest_vert < l0->vert_count) {
        const EdLodVert *hv = &l0->verts[hit->nearest_vert];
        if (sc->part_scope == ED_SCULPT_SCOPE_BONE && hv->joints[0] < rig->bone_count) {
            sc->target_bone = hv->joints[0];
        } else if (sc->part_scope == ED_SCULPT_SCOPE_PART_ID) {
            sc->target_part_id = hv->meta[1];
        }
    }
    sc->scale_drag_factor = 1.0f;
    sc->stroking = true;
    return true;
}

uint32_t ed_sculpt_stroke_grab_to(EdSculpt *sc, EdRig *rig,
                                  const float target_posed_m[4]) {
    if (!sc_stroke_valid(sc, rig) || !target_posed_m || !sc_finite_xyz(target_posed_m)) {
        return 0u;
    }
    float drag_p[4] = {
        (target_posed_m[0] - sc->grab_origin_m[0]) * sc->strength,
        (target_posed_m[1] - sc->grab_origin_m[1]) * sc->strength,
        (target_posed_m[2] - sc->grab_origin_m[2]) * sc->strength,
        0.0f
    };
    /* Guard against grazing-angle ray-plane blowup. */
    float dl = sc_len4(drag_p);
    if (dl > 20.0f) {
        float s = 20.0f / dl;
        drag_p[0] *= s; drag_p[1] *= s; drag_p[2] *= s;
    }
    sc->grab_cur_m[0] = target_posed_m[0];
    sc->grab_cur_m[1] = target_posed_m[1];
    sc->grab_cur_m[2] = target_posed_m[2];
    sc->grab_cur_m[3] = 1.0f;

    float drag_b_hit[4];
    sc_apply_inv_lbs_clamped(&sc->grab_inv_hit, drag_p, drag_b_hit);
    float drag_b_mir[4] = { -drag_b_hit[0], drag_b_hit[1], drag_b_hit[2], 0.0f };

    const uint32_t wc = sc->stroke_w_count;
    uint32_t touched = 0u;
    for (uint32_t wi = 0u; wi < wc; ++wi) {
        float wp = sc->grab_w_pri[wi];
        float wm = sc->mirror_x ? sc->grab_w_mir[wi] : 0.0f;
        float wt = wp + wm;
        if (wt <= 1e-6f) continue;

        float db_pri[4] = { 0.0f, 0.0f, 0.0f, 0.0f };
        if (wp > 1e-6f) {
            if (sc->stroke_has_pose) {
                sc_apply_inv_lbs_clamped(&sc->inv_skin_m34[wi], drag_p, db_pri);
            } else {
                memcpy(db_pri, drag_p, sizeof(db_pri));
            }
        }
        float blend = fmaxf(wp, wm) / wt;
        const float *bp = &sc->stroke_bind_pos4[wi * 4u];
        float nx = bp[0] + (db_pri[0] * wp + drag_b_mir[0] * wm) * blend;
        float ny = bp[1] + (db_pri[1] * wp + drag_b_mir[1] * wm) * blend;
        float nz = bp[2] + (db_pri[2] * wp + drag_b_mir[2] * wm) * blend;
        if (sc->mirror_x && fabsf(bp[0]) <= ED_SCULPT_MIDLINE_EPS_M) nx = 0.0f;
        if (sc->lock_ground && ny < 0.0f) ny = 0.0f;

        sc->cur_bind_pos4[wi * 4u + 0u] = nx;
        sc->cur_bind_pos4[wi * 4u + 1u] = ny;
        sc->cur_bind_pos4[wi * 4u + 2u] = nz;
        sc->cur_bind_pos4[wi * 4u + 3u] = 1.0f;
        ++touched;
    }

    if (touched > 0u) {
        sc_scatter_weld_to_lod0(rig, sc->cur_bind_pos4);
        sc_refresh_posed_cache(sc);
        sc->stroke_dirty = true;
        sc->last_touched_verts = touched;
    }
    return touched;
}

uint32_t ed_sculpt_stroke_grab_ray(EdSculpt *sc, EdRig *rig,
                                   const float ro_m[4], const float rd_m[4]) {
    if (!sc_stroke_valid(sc, rig) || !ro_m || !rd_m) return 0u;
    float denom = sc_dot4(rd_m, sc->grab_plane_n);
    if (fabsf(denom) < 1e-5f) return 0u;
    float diff[4] = {
        sc->grab_origin_m[0] - ro_m[0],
        sc->grab_origin_m[1] - ro_m[1],
        sc->grab_origin_m[2] - ro_m[2],
        0.0f
    };
    float t = sc_dot4(diff, sc->grab_plane_n) / denom;
    if (!isfinite(t) || t <= 0.0f) return 0u;
    float pt[4] = {
        ro_m[0] + rd_m[0] * t,
        ro_m[1] + rd_m[1] * t,
        ro_m[2] + rd_m[2] * t,
        1.0f
    };
    return ed_sculpt_stroke_grab_to(sc, rig, pt);
}

uint32_t ed_sculpt_stroke_scale_part(EdSculpt *sc, EdRig *rig,
                                     const float scale4[4]) {
    if (!sc_stroke_valid(sc, rig) || !scale4) return 0u;
    uint32_t id = (sc->part_scope == ED_SCULPT_SCOPE_BONE)
                ? (uint32_t)sc->target_bone : (uint32_t)sc->target_part_id;
    uint32_t touched = sc_eval_scale_part_from_base(
        rig, sc->stroke_bind_pos4, sc->w_rep_v,
        sc->part_scope, id, scale4, sc->part_soft_weights,
        sc->mirror_x, sc->lock_ground, sc->cur_bind_pos4);
    if (touched > 0u) {
        sc_scatter_weld_to_lod0(rig, sc->cur_bind_pos4);
        sc_refresh_posed_cache(sc);
        sc->stroke_dirty = true;
        sc->last_touched_verts = touched;
    }
    return touched;
}

uint32_t ed_sculpt_stroke_apply(EdSculpt *sc, EdRig *rig,
                                const EdSculptHit *hit, float dt) {
    if (!sc_stroke_valid(sc, rig) || !hit || !hit->valid) return 0u;
    const EdSculptMode mode = sc->stroke_mode;
    if (mode == ED_SCULPT_GRAB) {
        return ed_sculpt_stroke_grab_to(sc, rig, hit->pos_m);
    }
    if (mode == ED_SCULPT_SCALE_PART) return 0u;

    const float cdt = sc_clampf(isfinite(dt) && dt > 0.0f ? dt : (1.0f / 60.0f),
                                1.0f / 240.0f, 0.1f);
    const float rate = 1.0f - expf(-10.0f * sc->strength * cdt);
    const float rad  = fmaxf(ED_SCULPT_RADIUS_MIN_M, sc->radius_m);
    const float inv_r = 1.0f / rad;
    const float r2   = rad * rad;
    const float sgn  = sc->stroke_invert ? -1.0f : 1.0f;
    const uint32_t wc = sc->stroke_w_count;
    const EdWeldGraph *w = rig->weld;

    const float mir_b[4]  = { -hit->bind_pos_m[0], hit->bind_pos_m[1], hit->bind_pos_m[2], 1.0f };
    const float mir_bn[4] = { -hit->bind_nrm_m[0], hit->bind_nrm_m[1], hit->bind_nrm_m[2], 0.0f };
    const float mir_fp[4] = { -sc->flat_bind_pos[0], sc->flat_bind_pos[1], sc->flat_bind_pos[2], 1.0f };
    const float mir_fn[4] = { -sc->flat_bind_nrm[0], sc->flat_bind_nrm[1], sc->flat_bind_nrm[2], 0.0f };

    if (mode == ED_SCULPT_SMOOTH) {
        if (!w->adj_off || !w->adj_nbr) return 0u;
        memcpy(sc->scratch_pos4, sc->cur_bind_pos4, (size_t)wc * 4u * sizeof(float));
    }

    uint32_t touched = 0u;
    const float inflate_step = sgn * rad * 0.65f * rate;
    const float pinch_step   = sgn * sc_clampf(rate * 1.15f, 0.0f, 0.65f);
    const float crease_step  = -sgn * sc->pinch_crease * rad * 0.35f * rate;
    const float flat_step    = sgn * sc_clampf(rate * 1.25f, 0.0f, 0.85f);
    const float smooth_step  = sc_clampf(rate * 1.35f, 0.0f, 0.65f);

    for (uint32_t wi = 0u; wi < wc; ++wi) {
        const float *pp = &sc->cur_posed_pos4[wi * 4u];
        const float *bp = (mode == ED_SCULPT_SMOOTH)
                        ? &sc->scratch_pos4[wi * 4u]
                        : &sc->cur_bind_pos4[wi * 4u];

        float wp = 0.0f, wm = 0.0f;
        float dp2 = sc_dist2_4(pp, hit->pos_m);
        if (dp2 < r2) {
            if (!sc->front_faces_only ||
                sc_dot4(&sc->posed_wnrm4[wi * 4u], hit->nrm_m) >= -0.05f) {
                wp = ed_sculpt_eval_falloff(sc->falloff, sqrtf(dp2) * inv_r);
            }
        }
        if (sc->mirror_x) {
            float dm2 = sc_dist2_4(bp, mir_b);
            if (dm2 < r2) {
                if (!sc->front_faces_only ||
                    sc_dot4(&sc->bind_wnrm4[wi * 4u], mir_bn) >= -0.05f) {
                    wm = ed_sculpt_eval_falloff(sc->falloff, sqrtf(dm2) * inv_r);
                }
            }
        }
        float wt = wp + wm;
        if (wt <= 1e-6f) continue;

        float nx = bp[0], ny = bp[1], nz = bp[2];

        if (mode == ED_SCULPT_SMOOTH) {
            uint32_t ab = w->adj_off[wi], ae = w->adj_off[wi + 1u];
            if (ae <= ab) continue;
            float ax = 0.0f, ay = 0.0f, az = 0.0f;
            uint32_t cnt = 0u;
            for (uint32_t k = ab; k < ae; ++k) {
                uint32_t nb = w->adj_nbr[k];
                if (nb >= wc) continue;
                ax += sc->scratch_pos4[nb * 4u + 0u];
                ay += sc->scratch_pos4[nb * 4u + 1u];
                az += sc->scratch_pos4[nb * 4u + 2u];
                ++cnt;
            }
            if (cnt == 0u) continue;
            float inv_c = 1.0f / (float)cnt;
            float alpha = fmaxf(wp, wm) * smooth_step;
            nx = bp[0] + (ax * inv_c - bp[0]) * alpha;
            ny = bp[1] + (ay * inv_c - bp[1]) * alpha;
            nz = bp[2] + (az * inv_c - bp[2]) * alpha;
        } else {
            float db_pri[4] = { 0.0f, 0.0f, 0.0f, 0.0f };
            float db_mir[4] = { 0.0f, 0.0f, 0.0f, 0.0f };

            if (wp > 1e-6f) {
                float dp_u[4] = { 0.0f, 0.0f, 0.0f, 0.0f };
                if (mode == ED_SCULPT_INFLATE) {
                    const float *pn = &sc->posed_wnrm4[wi * 4u];
                    dp_u[0] = pn[0] * inflate_step;
                    dp_u[1] = pn[1] * inflate_step;
                    dp_u[2] = pn[2] * inflate_step;
                } else if (mode == ED_SCULPT_PINCH) {
                    float to_c[4] = {
                        hit->pos_m[0] - pp[0],
                        hit->pos_m[1] - pp[1],
                        hit->pos_m[2] - pp[2],
                        0.0f
                    };
                    dp_u[0] = to_c[0] * pinch_step + hit->nrm_m[0] * crease_step;
                    dp_u[1] = to_c[1] * pinch_step + hit->nrm_m[1] * crease_step;
                    dp_u[2] = to_c[2] * pinch_step + hit->nrm_m[2] * crease_step;
                } else if (mode == ED_SCULPT_FLATTEN) {
                    float rel[4] = {
                        pp[0] - sc->flat_pos_m[0],
                        pp[1] - sc->flat_pos_m[1],
                        pp[2] - sc->flat_pos_m[2],
                        0.0f
                    };
                    float sd = sc_dot4(rel, sc->flat_nrm_m);
                    dp_u[0] = -sc->flat_nrm_m[0] * sd * flat_step;
                    dp_u[1] = -sc->flat_nrm_m[1] * sd * flat_step;
                    dp_u[2] = -sc->flat_nrm_m[2] * sd * flat_step;
                }
                if (sc->stroke_has_pose) {
                    sc_apply_inv_lbs_clamped(&sc->inv_skin_m34[wi], dp_u, db_pri);
                } else {
                    memcpy(db_pri, dp_u, sizeof(db_pri));
                }
            }

            if (wm > 1e-6f) {
                if (mode == ED_SCULPT_INFLATE) {
                    const float *bn = &sc->bind_wnrm4[wi * 4u];
                    db_mir[0] = bn[0] * inflate_step;
                    db_mir[1] = bn[1] * inflate_step;
                    db_mir[2] = bn[2] * inflate_step;
                } else if (mode == ED_SCULPT_PINCH) {
                    db_mir[0] = (mir_b[0] - bp[0]) * pinch_step + mir_bn[0] * crease_step;
                    db_mir[1] = (mir_b[1] - bp[1]) * pinch_step + mir_bn[1] * crease_step;
                    db_mir[2] = (mir_b[2] - bp[2]) * pinch_step + mir_bn[2] * crease_step;
                } else if (mode == ED_SCULPT_FLATTEN) {
                    float rel[4] = {
                        bp[0] - mir_fp[0], bp[1] - mir_fp[1], bp[2] - mir_fp[2], 0.0f
                    };
                    float sd = sc_dot4(rel, mir_fn);
                    db_mir[0] = -mir_fn[0] * sd * flat_step;
                    db_mir[1] = -mir_fn[1] * sd * flat_step;
                    db_mir[2] = -mir_fn[2] * sd * flat_step;
                }
            }

            float blend = fmaxf(wp, wm) / wt;
            nx = bp[0] + (db_pri[0] * wp + db_mir[0] * wm) * blend;
            ny = bp[1] + (db_pri[1] * wp + db_mir[1] * wm) * blend;
            nz = bp[2] + (db_pri[2] * wp + db_mir[2] * wm) * blend;
        }

        if (sc->mirror_x && fabsf(sc->stroke_bind_pos4[wi * 4u + 0u]) <= ED_SCULPT_MIDLINE_EPS_M) {
            nx = 0.0f;
        }
        if (sc->lock_ground && ny < 0.0f) ny = 0.0f;

        sc->cur_bind_pos4[wi * 4u + 0u] = nx;
        sc->cur_bind_pos4[wi * 4u + 1u] = ny;
        sc->cur_bind_pos4[wi * 4u + 2u] = nz;
        sc->cur_bind_pos4[wi * 4u + 3u] = 1.0f;
        ++touched;
    }

    if (touched > 0u) {
        sc_scatter_weld_to_lod0(rig, sc->cur_bind_pos4);
        sc_compute_welded_normals(&rig->lods[0], w, sc->cur_bind_pos4, sc->bind_wnrm4);
        sc_refresh_posed_cache(sc);
        sc->stroke_dirty = true;
        sc->last_touched_verts = touched;
    }
    return touched;
}

bool ed_sculpt_stroke_end(EdSculpt *sc, EdRig *rig) {
    if (!sc || !sc->stroking) return false;
    bool dirty = sc->stroke_dirty && sc_rig_has_lod0(rig);
    sc->stroking = false;
    sc->stroke_dirty = false;
    if (dirty) {
        ed_sculpt_sync_weld(rig);
        if (sc->auto_normals) {
            ed_sculpt_recompute_normals(rig, 0u, sc->crease_deg);
        }
        ed_sculpt_recompute_bounds(rig, true);
    }
    return dirty;
}

void ed_sculpt_stroke_cancel(EdSculpt *sc, EdRig *rig) {
    if (!sc || !sc->stroking) return;
    bool dirty = sc->stroke_dirty;
    sc->stroking = false;
    sc->stroke_dirty = false;
    if (dirty && rig) {
        ed_sculpt_undo(sc, rig);
    }
}

/* -------------------------------------------------------------------------- */
/* 9. Flat BVH2 Closest-Triangle & 1-Click Propagate -> LOD1/LOD2             */
/* -------------------------------------------------------------------------- */

typedef struct ScBvhNode {
    float    bmin[4];
    float    bmax[4];
    uint32_t left_or_first;
    uint32_t count; /* 0 => internal (children: left, left+1) */
    uint32_t pad0, pad1;
} ScBvhNode;

typedef struct ScBvh {
    ScBvhNode *nodes;
    uint32_t  *tri_ids;
    float     *tri_cent4;
    uint32_t   node_count;
    uint32_t   node_cap;
} ScBvh;

static float sc_aabb_dist2(const float p[4], const float mn[4], const float mx[4]) {
    float dx = p[0] < mn[0] ? (mn[0] - p[0]) : (p[0] > mx[0] ? (p[0] - mx[0]) : 0.0f);
    float dy = p[1] < mn[1] ? (mn[1] - p[1]) : (p[1] > mx[1] ? (p[1] - mx[1]) : 0.0f);
    float dz = p[2] < mn[2] ? (mn[2] - p[2]) : (p[2] > mx[2] ? (p[2] - mx[2]) : 0.0f);
    return dx * dx + dy * dy + dz * dz;
}

/* Ericson RTCD §5.1.5 closest point on triangle, returning barycentrics. */
static float sc_closest_pt_tri(const float p[4],
                               const float a[4], const float b[4], const float c[4],
                               float out_bary[4]) {
    float ab[4] = { b[0] - a[0], b[1] - a[1], b[2] - a[2], 0.0f };
    float ac[4] = { c[0] - a[0], c[1] - a[1], c[2] - a[2], 0.0f };
    float ap[4] = { p[0] - a[0], p[1] - a[1], p[2] - a[2], 0.0f };
    float d1 = sc_dot4(ab, ap);
    float d2 = sc_dot4(ac, ap);
    if (d1 <= 0.0f && d2 <= 0.0f) {
        out_bary[0] = 1.0f; out_bary[1] = 0.0f; out_bary[2] = 0.0f; out_bary[3] = 0.0f;
        return sc_dot4(ap, ap);
    }

    float bp[4] = { p[0] - b[0], p[1] - b[1], p[2] - b[2], 0.0f };
    float d3 = sc_dot4(ab, bp);
    float d4 = sc_dot4(ac, bp);
    if (d3 >= 0.0f && d4 <= d3) {
        out_bary[0] = 0.0f; out_bary[1] = 1.0f; out_bary[2] = 0.0f; out_bary[3] = 0.0f;
        return sc_dot4(bp, bp);
    }

    float vc = d1 * d4 - d3 * d2;
    if (vc <= 0.0f && d1 >= 0.0f && d3 <= 0.0f) {
        float v = d1 / (d1 - d3);
        out_bary[0] = 1.0f - v; out_bary[1] = v; out_bary[2] = 0.0f; out_bary[3] = 0.0f;
        float q[4] = { a[0] + v * ab[0], a[1] + v * ab[1], a[2] + v * ab[2], 1.0f };
        return sc_dist2_4(p, q);
    }

    float cp[4] = { p[0] - c[0], p[1] - c[1], p[2] - c[2], 0.0f };
    float d5 = sc_dot4(ab, cp);
    float d6 = sc_dot4(ac, cp);
    if (d6 >= 0.0f && d5 <= d6) {
        out_bary[0] = 0.0f; out_bary[1] = 0.0f; out_bary[2] = 1.0f; out_bary[3] = 0.0f;
        return sc_dot4(cp, cp);
    }

    float vb = d5 * d2 - d1 * d6;
    if (vb <= 0.0f && d2 >= 0.0f && d6 <= 0.0f) {
        float w = d2 / (d2 - d6);
        out_bary[0] = 1.0f - w; out_bary[1] = 0.0f; out_bary[2] = w; out_bary[3] = 0.0f;
        float q[4] = { a[0] + w * ac[0], a[1] + w * ac[1], a[2] + w * ac[2], 1.0f };
        return sc_dist2_4(p, q);
    }

    float va = d3 * d6 - d5 * d4;
    if (va <= 0.0f && (d4 - d3) >= 0.0f && (d5 - d6) >= 0.0f) {
        float w = (d4 - d3) / ((d4 - d3) + (d5 - d6));
        out_bary[0] = 0.0f; out_bary[1] = 1.0f - w; out_bary[2] = w; out_bary[3] = 0.0f;
        float q[4] = { b[0] + w * (c[0] - b[0]), b[1] + w * (c[1] - b[1]), b[2] + w * (c[2] - b[2]), 1.0f };
        return sc_dist2_4(p, q);
    }

    float denom = va + vb + vc;
    if (denom <= 1e-20f) {
        out_bary[0] = 1.0f; out_bary[1] = 0.0f; out_bary[2] = 0.0f; out_bary[3] = 0.0f;
        return sc_dot4(ap, ap);
    }
    float inv = 1.0f / denom;
    float v = vb * inv;
    float w = vc * inv;
    out_bary[0] = 1.0f - v - w; out_bary[1] = v; out_bary[2] = w; out_bary[3] = 0.0f;
    float q[4] = {
        a[0] + ab[0] * v + ac[0] * w,
        a[1] + ab[1] * v + ac[1] * w,
        a[2] + ab[2] * v + ac[2] * w,
        1.0f
    };
    return sc_dist2_4(p, q);
}

static void sc_bvh_subdivide(ScBvh *bvh, uint32_t ni, uint32_t first, uint32_t count,
                             const float *pos4, const uint16_t *idx, uint32_t depth) {
    float mn[4] = {  FLT_MAX,  FLT_MAX,  FLT_MAX, 0.0f };
    float mx[4] = { -FLT_MAX, -FLT_MAX, -FLT_MAX, 0.0f };
    float cmn[4] = {  FLT_MAX,  FLT_MAX,  FLT_MAX, 0.0f };
    float cmx[4] = { -FLT_MAX, -FLT_MAX, -FLT_MAX, 0.0f };

    for (uint32_t i = 0u; i < count; ++i) {
        uint32_t t = bvh->tri_ids[first + i];
        for (uint32_t c = 0u; c < 3u; ++c) {
            const float *p = &pos4[(uint32_t)idx[t * 3u + c] * 4u];
            for (int k = 0; k < 3; ++k) {
                if (p[k] < mn[k]) mn[k] = p[k];
                if (p[k] > mx[k]) mx[k] = p[k];
            }
        }
        const float *ct = &bvh->tri_cent4[t * 4u];
        for (int k = 0; k < 3; ++k) {
            if (ct[k] < cmn[k]) cmn[k] = ct[k];
            if (ct[k] > cmx[k]) cmx[k] = ct[k];
        }
    }
    memcpy(bvh->nodes[ni].bmin, mn, sizeof(mn));
    memcpy(bvh->nodes[ni].bmax, mx, sizeof(mx));

    if (count <= 4u || depth >= 28u || bvh->node_count + 2u > bvh->node_cap) {
        bvh->nodes[ni].left_or_first = first;
        bvh->nodes[ni].count = count;
        return;
    }

    float ex = cmx[0] - cmn[0], ey = cmx[1] - cmn[1], ez = cmx[2] - cmn[2];
    int axis = (ex >= ey && ex >= ez) ? 0 : ((ey >= ez) ? 1 : 2);
    float split = 0.5f * (cmn[axis] + cmx[axis]);

    uint32_t lo = first, hi = first + count - 1u;
    while (lo <= hi) {
        if (bvh->tri_cent4[bvh->tri_ids[lo] * 4u + (uint32_t)axis] < split) {
            ++lo;
        } else {
            uint32_t tmp = bvh->tri_ids[lo];
            bvh->tri_ids[lo] = bvh->tri_ids[hi];
            bvh->tri_ids[hi] = tmp;
            if (hi == 0u) break;
            --hi;
        }
    }
    uint32_t left_cnt = lo - first;
    if (left_cnt == 0u || left_cnt == count) left_cnt = count / 2u;

    uint32_t left = bvh->node_count;
    bvh->node_count += 2u;
    bvh->nodes[ni].left_or_first = left;
    bvh->nodes[ni].count = 0u;
    sc_bvh_subdivide(bvh, left,      first,            left_cnt,         pos4, idx, depth + 1u);
    sc_bvh_subdivide(bvh, left + 1u, first + left_cnt, count - left_cnt, pos4, idx, depth + 1u);
}

static bool sc_bvh_build(ScBvh *bvh, const float *pos4, uint32_t vc,
                         const uint16_t *idx, uint32_t tc) {
    memset(bvh, 0, sizeof(*bvh));
    if (!pos4 || !idx || tc == 0u || vc == 0u) return false;
    bvh->tri_ids   = (uint32_t *)malloc((size_t)tc * sizeof(uint32_t));
    bvh->tri_cent4 = (float *)malloc((size_t)tc * 4u * sizeof(float));
    bvh->node_cap  = tc * 2u + 2u;
    bvh->nodes     = (ScBvhNode *)malloc((size_t)bvh->node_cap * sizeof(ScBvhNode));
    if (!bvh->tri_ids || !bvh->tri_cent4 || !bvh->nodes) {
        free(bvh->tri_ids); free(bvh->tri_cent4); free(bvh->nodes);
        memset(bvh, 0, sizeof(*bvh));
        return false;
    }
    uint32_t valid = 0u;
    for (uint32_t t = 0u; t < tc; ++t) {
        uint32_t i0 = idx[t * 3u + 0u], i1 = idx[t * 3u + 1u], i2 = idx[t * 3u + 2u];
        if (i0 >= vc || i1 >= vc || i2 >= vc) continue;
        const float *p0 = &pos4[i0 * 4u], *p1 = &pos4[i1 * 4u], *p2 = &pos4[i2 * 4u];
        bvh->tri_cent4[t * 4u + 0u] = (p0[0] + p1[0] + p2[0]) * (1.0f / 3.0f);
        bvh->tri_cent4[t * 4u + 1u] = (p0[1] + p1[1] + p2[1]) * (1.0f / 3.0f);
        bvh->tri_cent4[t * 4u + 2u] = (p0[2] + p1[2] + p2[2]) * (1.0f / 3.0f);
        bvh->tri_cent4[t * 4u + 3u] = 1.0f;
        bvh->tri_ids[valid++] = t;
    }
    if (valid == 0u) {
        free(bvh->tri_ids); free(bvh->tri_cent4); free(bvh->nodes);
        memset(bvh, 0, sizeof(*bvh));
        return false;
    }
    bvh->node_count = 1u;
    sc_bvh_subdivide(bvh, 0u, 0u, valid, pos4, idx, 0u);
    return true;
}

static void sc_bvh_free(ScBvh *bvh) {
    free(bvh->nodes); free(bvh->tri_ids); free(bvh->tri_cent4);
    memset(bvh, 0, sizeof(*bvh));
}

static bool sc_bvh_closest(const ScBvh *bvh, const float *pos4, const uint16_t *idx,
                           const float p[4], uint32_t *out_tri, float out_bary[4]) {
    uint32_t stack[64];
    int sp = 0;
    stack[sp++] = 0u;
    float best_d2 = FLT_MAX;
    uint32_t best_t = UINT32_MAX;
    float best_b[4] = { 1.0f, 0.0f, 0.0f, 0.0f };

    while (sp > 0) {
        uint32_t ni = stack[--sp];
        const ScBvhNode *nd = &bvh->nodes[ni];
        if (sc_aabb_dist2(p, nd->bmin, nd->bmax) >= best_d2) continue;
        if (nd->count > 0u) {
            for (uint32_t i = 0u; i < nd->count; ++i) {
                uint32_t t = bvh->tri_ids[nd->left_or_first + i];
                float b[4];
                float d2 = sc_closest_pt_tri(
                    p,
                    &pos4[(uint32_t)idx[t * 3u + 0u] * 4u],
                    &pos4[(uint32_t)idx[t * 3u + 1u] * 4u],
                    &pos4[(uint32_t)idx[t * 3u + 2u] * 4u],
                    b);
                if (d2 < best_d2) {
                    best_d2 = d2;
                    best_t = t;
                    memcpy(best_b, b, sizeof(b));
                }
            }
        } else {
            uint32_t c0 = nd->left_or_first;
            uint32_t c1 = c0 + 1u;
            float d0 = sc_aabb_dist2(p, bvh->nodes[c0].bmin, bvh->nodes[c0].bmax);
            float d1 = sc_aabb_dist2(p, bvh->nodes[c1].bmin, bvh->nodes[c1].bmax);
            if (d0 < d1) {
                if (d1 < best_d2 && sp < 62) stack[sp++] = c1;
                if (d0 < best_d2 && sp < 63) stack[sp++] = c0;
            } else {
                if (d0 < best_d2 && sp < 62) stack[sp++] = c0;
                if (d1 < best_d2 && sp < 63) stack[sp++] = c1;
            }
        }
    }
    if (best_t == UINT32_MAX) return false;
    *out_tri = best_t;
    memcpy(out_bary, best_b, sizeof(best_b));
    return true;
}

uint32_t ed_sculpt_propagate_lods(EdSculpt *sc, EdRig *rig) {
    if (!sc_rig_has_lod0(rig)) return 0u;
    const EdLodMesh *l0 = &rig->lods[0];
    const bool use_base = sc_baseline_matches(sc, rig);
    const bool lock_gnd = sc ? sc->lock_ground : true;
    const float crease  = sc ? sc->crease_deg : ED_SCULPT_CREASE_DEFAULT;

    if (sc) ed_sculpt_push_undo(sc, rig, 0x7u, "Propagate LODs");

    float *tmp_ref = NULL;
    const float *ref0 = NULL;
    if (use_base) {
        ref0 = sc->baseline.pos4[0];
    } else {
        tmp_ref = (float *)malloc((size_t)l0->vert_count * 4u * sizeof(float));
        if (!tmp_ref) return 0u;
        for (uint32_t v = 0u; v < l0->vert_count; ++v) {
            tmp_ref[v * 4u + 0u] = l0->verts[v].pos_ao[0];
            tmp_ref[v * 4u + 1u] = l0->verts[v].pos_ao[1];
            tmp_ref[v * 4u + 2u] = l0->verts[v].pos_ao[2];
            tmp_ref[v * 4u + 3u] = 1.0f;
        }
        ref0 = tmp_ref;
    }

    ScBvh bvh;
    bool has_bvh = (l0->indices && l0->index_count >= 3u) &&
                   sc_bvh_build(&bvh, ref0, l0->vert_count, l0->indices, l0->index_count / 3u);

    uint32_t total = 0u;
    for (uint32_t lod = 1u; lod < BCR_LOD_COUNT; ++lod) {
        EdLodMesh *dm = &rig->lods[lod];
        if (!dm->verts || dm->vert_count == 0u) continue;
        const float *base_l = use_base ? sc->baseline.pos4[lod] : NULL;

        for (uint32_t v = 0u; v < dm->vert_count; ++v) {
            const float *qp = base_l ? &base_l[v * 4u] : dm->verts[v].pos_ao;
            uint32_t tri = 0u;
            float b[4] = { 1.0f, 0.0f, 0.0f, 0.0f };
            float np[4] = { qp[0], qp[1], qp[2], 1.0f };

            if (has_bvh && sc_bvh_closest(&bvh, ref0, l0->indices, qp, &tri, b)) {
                uint32_t i0 = l0->indices[tri * 3u + 0u];
                uint32_t i1 = l0->indices[tri * 3u + 1u];
                uint32_t i2 = l0->indices[tri * 3u + 2u];
                for (int k = 0; k < 3; ++k) {
                    if (use_base) {
                        float d0 = l0->verts[i0].pos_ao[k] - ref0[i0 * 4u + (uint32_t)k];
                        float d1 = l0->verts[i1].pos_ao[k] - ref0[i1 * 4u + (uint32_t)k];
                        float d2 = l0->verts[i2].pos_ao[k] - ref0[i2 * 4u + (uint32_t)k];
                        np[k] = qp[k] + (b[0] * d0 + b[1] * d1 + b[2] * d2);
                    } else {
                        np[k] = b[0] * l0->verts[i0].pos_ao[k]
                              + b[1] * l0->verts[i1].pos_ao[k]
                              + b[2] * l0->verts[i2].pos_ao[k];
                    }
                }
            } else {
                /* Nearest-vertex fallback when LOD0 is unindexed. */
                float best_d2 = FLT_MAX;
                uint32_t best_i = 0u;
                for (uint32_t i = 0u; i < l0->vert_count; ++i) {
                    float d2 = sc_dist2_4(qp, &ref0[i * 4u]);
                    if (d2 < best_d2) { best_d2 = d2; best_i = i; }
                }
                for (int k = 0; k < 3; ++k) {
                    np[k] = use_base
                          ? (qp[k] + (l0->verts[best_i].pos_ao[k] - ref0[best_i * 4u + (uint32_t)k]))
                          : l0->verts[best_i].pos_ao[k];
                }
            }
            if (lock_gnd && np[1] < 0.0f) np[1] = 0.0f;
            dm->verts[v].pos_ao[0] = np[0];
            dm->verts[v].pos_ao[1] = np[1];
            dm->verts[v].pos_ao[2] = np[2];
            ++total;
        }
        ed_sculpt_recompute_normals_mesh(dm, NULL, crease);
        rig->mesh_dirty_mask |= (1u << lod);
    }

    if (has_bvh) sc_bvh_free(&bvh);
    free(tmp_ref);
    if (sc) sc->last_propagated_verts = total;
    return total;
}

/* -------------------------------------------------------------------------- */
/* 10. Reset Mesh to .cjson                                                   */
/* -------------------------------------------------------------------------- */

bool ed_sculpt_reset_to_cjson(EdSculpt *sc, EdRig *rig,
                              const char *cjson_path_or_null,
                              char *err, size_t err_cap) {
    if (!sc_rig_has_lod0(rig)) {
        sc_set_err(err, err_cap, "no active rig mesh");
        return false;
    }
    char path[512];
    if (cjson_path_or_null && cjson_path_or_null[0] != '\0') {
        snprintf(path, sizeof(path), "%s", cjson_path_or_null);
    } else if (rig->source_dir[0] != '\0' && rig->name[0] != '\0') {
        snprintf(path, sizeof(path), "%s/%s.cjson", rig->source_dir, rig->name);
    } else {
        sc_set_err(err, err_cap, "rig has no source_dir/name for .cjson");
        return false;
    }

    EdRig tmp;
    memset(&tmp, 0, sizeof(tmp));
    if (!ed_rig_load(path, &tmp, err, err_cap)) {
        return false;
    }
    if (!sc_rig_has_lod0(&tmp) ||
        tmp.lods[0].vert_count != rig->lods[0].vert_count) {
        ed_rig_free(&tmp);
        sc_set_err(err, err_cap, ".cjson LOD0 vertex count mismatch");
        return false;
    }

    if (sc) {
        if (sc->stroking) { sc->stroking = false; sc->stroke_dirty = false; }
        ed_sculpt_push_undo(sc, rig, 0x7u, "Reset .cjson");
    }

    for (uint32_t l = 0u; l < BCR_LOD_COUNT; ++l) {
        EdLodMesh *dst = &rig->lods[l];
        const EdLodMesh *src = &tmp.lods[l];
        if (!dst->verts || !src->verts || dst->vert_count != src->vert_count) continue;
        for (uint32_t v = 0u; v < dst->vert_count; ++v) {
            dst->verts[v].pos_ao[0] = src->verts[v].pos_ao[0];
            dst->verts[v].pos_ao[1] = src->verts[v].pos_ao[1];
            dst->verts[v].pos_ao[2] = src->verts[v].pos_ao[2];
            memcpy(dst->verts[v].nrm, src->verts[v].nrm, 16u);
        }
        rig->mesh_dirty_mask |= (1u << l);
    }
    memcpy(rig->bounds_min, tmp.bounds_min, 16u);
    memcpy(rig->bounds_max, tmp.bounds_max, 16u);
    ed_rig_free(&tmp);

    ed_sculpt_sync_weld(rig);
    if (rig->clip_dirty_mask != 0u) ed_sculpt_recompute_bounds(rig, true);
    if (sc) {
        ed_sculpt_capture_baseline(sc, rig, true);
        sc->last_touched_verts = 0u;
    }
    return true;
}

/* -------------------------------------------------------------------------- */
/* 11. Viewport Driver & Brush GPU Descriptor                                 */
/* -------------------------------------------------------------------------- */

uint32_t ed_sculpt_update_viewport(EdSculpt *sc, EdRig *rig,
                                   const EdPoseSample *pose,
                                   const EdInput *in,
                                   const float ro_m[4], const float rd_m[4],
                                   const float cam_fwd_m[4],
                                   float dt, bool allow_hit) {
    if (!sc || !in) return ED_SCULPT_ACT_NONE;
    if (!sc->enabled || !sc_rig_has_lod0(rig)) {
        if (sc->stroking && rig) ed_sculpt_stroke_end(sc, rig);
        sc->hover.valid = 0u;
        return ED_SCULPT_ACT_NONE;
    }

    uint32_t act = ED_SCULPT_ACT_NONE;

    /* `[` / `]` quick brush radius adjust when not typing. */
    if (!ed_ui_is_text_active()) {
        if (ed_ui_key_pressed(in, ED_KEY_LBRACKET)) {
            sc->radius_m = sc_clampf(sc->radius_m * 0.85f,
                                     ED_SCULPT_RADIUS_MIN_M, ED_SCULPT_RADIUS_MAX_M);
        }
        if (ed_ui_key_pressed(in, ED_KEY_RBRACKET)) {
            sc->radius_m = sc_clampf(sc->radius_m * 1.18f,
                                     ED_SCULPT_RADIUS_MIN_M, ED_SCULPT_RADIUS_MAX_M);
        }
    }

    /* Cancel active stroke on Esc or focus loss. */
    if (sc->stroking && (in->focus_lost || ed_ui_key_pressed(in, ED_KEY_ESC))) {
        ed_sculpt_stroke_cancel(sc, rig);
        return ED_SCULPT_ACT_MESH_CHANGED | ED_SCULPT_ACT_UNDO;
    }

    /* Continue / finish active stroke. */
    if (sc->stroking) {
        if ((in->released & ED_MB_LEFT) || !(in->buttons & ED_MB_LEFT)) {
            bool dirty = ed_sculpt_stroke_end(sc, rig);
            act |= ED_SCULPT_ACT_STROKE_END;
            if (dirty) {
                act |= ED_SCULPT_ACT_MESH_CHANGED | ED_SCULPT_ACT_BOUNDS_UPDATED;
                if (sc->auto_normals) act |= ED_SCULPT_ACT_NORMALS_UPDATED;
            }
            return act;
        }

        if (sc->stroke_mode == ED_SCULPT_GRAB) {
            if (ed_sculpt_stroke_grab_ray(sc, rig, ro_m, rd_m) > 0u) {
                act |= ED_SCULPT_ACT_MESH_CHANGED;
            }
            memcpy(sc->hover.pos_m, sc->grab_cur_m, 16u);
            sc->hover.valid = 1u;
        } else if (sc->stroke_mode == ED_SCULPT_SCALE_PART) {
            float dpx = (in->mx - sc->scale_drag_start_x) - (in->my - sc->scale_drag_start_y);
            float f = expf(sc_clampf(dpx * 0.006f * sc->strength, -2.0f, 2.0f));
            sc->scale_drag_factor = f;
            float s4[4] = { f, f, f, 1.0f };
            if (ed_sculpt_stroke_scale_part(sc, rig, s4) > 0u) {
                act |= ED_SCULPT_ACT_MESH_CHANGED;
            }
        } else {
            EdSculptHit hit;
            if (ed_sculpt_raycast(rig, pose, sc, ro_m, rd_m, &hit)) {
                sc->hover = hit;
                if (ed_sculpt_stroke_apply(sc, rig, &hit, dt) > 0u) {
                    act |= ED_SCULPT_ACT_MESH_CHANGED;
                }
            }
        }
        return act;
    }

    /* Idle hover + LMB stroke start (skip Opt/Cmd camera orbit/pan). */
    if (!allow_hit || !ro_m || !rd_m || (in->mods & (ED_MOD_OPT | ED_MOD_CMD))) {
        sc->hover.valid = 0u;
        return act;
    }

    EdSculptHit hit;
    if (!ed_sculpt_raycast(rig, pose, NULL, ro_m, rd_m, &hit)) {
        sc->hover.valid = 0u;
        return act;
    }
    sc->hover = hit;
    ed_ui_set_cursor_hint(ED_CURSOR_CROSSHAIR);

    if (in->pressed & ED_MB_LEFT) {
        EdSculptMode ov = (in->mods & ED_MOD_SHIFT) ? ED_SCULPT_SMOOTH : ED_SCULPT_MODE_COUNT;
        bool inv = sc->invert ^ ((in->mods & ED_MOD_CTRL) != 0u);
        const float *fwd = cam_fwd_m ? cam_fwd_m : rd_m;
        if (ed_sculpt_stroke_begin(sc, rig, pose, &hit, fwd, ov, inv)) {
            sc->scale_drag_start_x = in->mx;
            sc->scale_drag_start_y = in->my;
            act |= ED_SCULPT_ACT_STROKE_BEGIN;
            if (sc->stroke_mode != ED_SCULPT_GRAB &&
                sc->stroke_mode != ED_SCULPT_SCALE_PART) {
                if (ed_sculpt_stroke_apply(sc, rig, &hit, dt) > 0u) {
                    act |= ED_SCULPT_ACT_MESH_CHANGED;
                }
            }
        }
    }
    return act;
}

void ed_sculpt_fill_brush_gpu(const EdSculpt *sc, EdSkinBrushGpu *out) {
    if (!out) return;
    memset(out, 0, sizeof(*out));
    if (!sc || !sc->enabled || !sc->hover.valid) return;

    out->hit_pos_r[0] = sc->hover.pos_m[0];
    out->hit_pos_r[1] = sc->hover.pos_m[1];
    out->hit_pos_r[2] = sc->hover.pos_m[2];
    out->hit_pos_r[3] = sc->radius_m;

    out->mir_pos_r[0] = -sc->hover.bind_pos_m[0];
    out->mir_pos_r[1] =  sc->hover.bind_pos_m[1];
    out->mir_pos_r[2] =  sc->hover.bind_pos_m[2];
    out->mir_pos_r[3] = sc->mirror_x ? sc->radius_m : 0.0f;

    out->active_bone = sc->target_bone;
    out->flags = ED_SKIN_BF_ACTIVE | (sc->mirror_x ? ED_SKIN_BF_MIRROR : 0u);
    out->opacity = 0.0f; /* ring only, no weight heatmap */
    out->strength = sc->strength;
    out->falloff = (sc->falloff == ED_SCULPT_FO_FLAT)   ? 0.95f
                 : (sc->falloff == ED_SCULPT_FO_SPHERE) ? 0.65f
                 : (sc->falloff == ED_SCULPT_FO_SHARP)  ? 0.20f : 0.45f;
}

/* -------------------------------------------------------------------------- */
/* 12. Compact Embeddable UI Panel                                            */
/* -------------------------------------------------------------------------- */

static void sc_notify_before(const EdSculptPanelCtx *ctx, const char *label) {
    if (ctx && ctx->on_before_edit) ctx->on_before_edit(ctx->user, label);
}

static void sc_notify_after(const EdSculptPanelCtx *ctx, const char *label) {
    if (ctx && ctx->on_after_edit) ctx->on_after_edit(ctx->user, label);
}

uint32_t ed_sculpt_draw_panel(EdSculpt *sc, EdRig *rig,
                              const EdSculptPanelCtx *ctx) {
    if (!sc) return ED_SCULPT_ACT_NONE;
    const bool def_open  = ctx ? ctx->default_open : true;
    const bool show_bake = ctx ? ctx->show_bake_button : true;
    const bool has_rig   = sc_rig_has_lod0(rig);

    if (ctx && ctx->sync_active_bone && ctx->active_bone >= 0 && has_rig &&
        (uint32_t)ctx->active_bone < rig->bone_count) {
        sc->target_bone = (uint8_t)ctx->active_bone;
    }

    uint32_t act = ED_SCULPT_ACT_NONE;
    ed_ui_push_id_str("ed_sculpt_mesh");

    if (ed_ui_section("Mesh Sculpt", def_open)) {
        /* Enable toggle + 1-stroke Undo */
        static const float k_top_w[2] = { 0.66f, 0.34f };
        ed_ui_row_begin(2, k_top_w);
        if (ed_ui_toggle("Sculpt Brush", &sc->enabled)) {
            act |= ED_SCULPT_ACT_TOGGLED;
            if (sc->enabled && has_rig) ed_sculpt_capture_baseline(sc, rig, false);
        }
        bool can_undo = has_rig && ed_sculpt_can_undo(sc, rig);
        if (ed_ui_button("Undo", can_undo ? ED_BTN_DEFAULT : ED_BTN_GHOST) && can_undo) {
            sc_notify_before(ctx, "Sculpt Undo");
            if (ed_sculpt_undo(sc, rig)) {
                act |= ED_SCULPT_ACT_UNDO | ED_SCULPT_ACT_MESH_CHANGED;
                ed_ui_toast(ED_TOAST_INFO, "Undid sculpt stroke");
            }
            sc_notify_after(ctx, "Sculpt Undo");
        }
        ed_ui_row_end();

        /* 6 Brush Modes (3x2 chip grid) */
        ed_ui_row_begin(3, NULL);
        for (uint32_t i = 0u; i < 3u; ++i) {
            if (ed_ui_chip(k_mode_labels[i], (uint32_t)sc->mode == i)) {
                sc->mode = (EdSculptMode)i;
            }
        }
        ed_ui_row_end();
        ed_ui_row_begin(3, NULL);
        for (uint32_t i = 3u; i < ED_SCULPT_MODE_COUNT; ++i) {
            if (ed_ui_chip(k_mode_labels[i], (uint32_t)sc->mode == i)) {
                sc->mode = (EdSculptMode)i;
            }
        }
        ed_ui_row_end();

        /* Core brush parameters */
        (void)ed_ui_slider_f32("Radius", &sc->radius_m,
                               ED_SCULPT_RADIUS_MIN_M, ED_SCULPT_RADIUS_MAX_M,
                               "%.2f m", ED_SCULPT_RADIUS_DEFAULT_M);
        (void)ed_ui_slider_f32("Strength", &sc->strength,
                               0.02f, 1.0f, "%.2f", ED_SCULPT_STRENGTH_DEFAULT);

        int fo_idx = (int)sc->falloff;
        if (ed_ui_dropdown("Falloff", &fo_idx, k_falloff_labels, (int)ED_SCULPT_FO_COUNT)) {
            if (fo_idx >= 0 && fo_idx < (int)ED_SCULPT_FO_COUNT) {
                sc->falloff = (EdSculptFalloff)fo_idx;
            }
        }

        if (sc->mode == ED_SCULPT_INFLATE ||
            sc->mode == ED_SCULPT_PINCH   ||
            sc->mode == ED_SCULPT_FLATTEN) {
            const char *inv_lbl = (sc->mode == ED_SCULPT_INFLATE) ? "Deflate (Ctrl)"
                                : (sc->mode == ED_SCULPT_PINCH)   ? "Expand (Ctrl)"
                                : "Contrast (Ctrl)";
            (void)ed_ui_checkbox(inv_lbl, &sc->invert);
        }
        if (sc->mode == ED_SCULPT_PINCH) {
            (void)ed_ui_slider_f32("Crease Depth", &sc->pinch_crease,
                                   0.0f, 1.0f, "%.2f", 0.25f);
        }

        /* Scale-Part sub-controls */
        if (sc->mode == ED_SCULPT_SCALE_PART) {
            ed_ui_separator();
            ed_ui_row_begin(2, NULL);
            if (ed_ui_chip("Bone", sc->part_scope == ED_SCULPT_SCOPE_BONE)) {
                sc->part_scope = ED_SCULPT_SCOPE_BONE;
            }
            if (ed_ui_chip("Part ID", sc->part_scope == ED_SCULPT_SCOPE_PART_ID)) {
                sc->part_scope = ED_SCULPT_SCOPE_PART_ID;
            }
            ed_ui_row_end();

            if (sc->part_scope == ED_SCULPT_SCOPE_BONE) {
                if (has_rig && rig->bone_count > 0u) {
                    const char *bnames[ED_MAX_BONES];
                    uint32_t bc = rig->bone_count > ED_MAX_BONES ? ED_MAX_BONES : rig->bone_count;
                    for (uint32_t b = 0u; b < bc; ++b) bnames[b] = rig->bones[b].name;
                    int bi = (sc->target_bone < bc) ? (int)sc->target_bone : 0;
                    if (ed_ui_dropdown("Bone", &bi, bnames, (int)bc) && bi >= 0 && (uint32_t)bi < bc) {
                        sc->target_bone = (uint8_t)bi;
                    }
                }
                (void)ed_ui_checkbox("Soft Skin Weights", &sc->part_soft_weights);
            } else {
                int32_t pid = (int32_t)sc->target_part_id;
                if (ed_ui_drag_i32("Part ID", &pid, 0.25f, 0, 255, 0) & ED_EDIT_CHANGED) {
                    sc->target_part_id = (uint8_t)pid;
                }
            }

            (void)ed_ui_slider_f32("Uniform", &sc->part_scale_uniform,
                                   0.25f, 3.0f, "%.2fx", 1.0f);
            (void)ed_ui_drag_xyz("Axis", &sc->part_scale[0], &sc->part_scale[1],
                                 &sc->part_scale[2], 0.01f, 0.1f, 4.0f);

            static const float k_sp_w[2] = { 0.70f, 0.30f };
            ed_ui_row_begin(2, k_sp_w);
            if (ed_ui_button("Apply Scale", ED_BTN_PRIMARY) && has_rig) {
                float s4[4] = {
                    sc->part_scale_uniform * sc->part_scale[0],
                    sc->part_scale_uniform * sc->part_scale[1],
                    sc->part_scale_uniform * sc->part_scale[2],
                    1.0f
                };
                uint32_t id = (sc->part_scope == ED_SCULPT_SCOPE_BONE)
                            ? (uint32_t)sc->target_bone : (uint32_t)sc->target_part_id;
                sc_notify_before(ctx, "Scale-Part");
                uint32_t n = ed_sculpt_scale_part(sc, rig, sc->part_scope, id,
                                                  s4, sc->part_soft_weights);
                sc_notify_after(ctx, "Scale-Part");
                if (n > 0u) {
                    act |= ED_SCULPT_ACT_MESH_CHANGED | ED_SCULPT_ACT_BOUNDS_UPDATED;
                    if (sc->auto_normals) act |= ED_SCULPT_ACT_NORMALS_UPDATED;
                    ed_ui_toast(ED_TOAST_OK, "Scaled %u welded verts", n);
                } else {
                    ed_ui_toast(ED_TOAST_WARN, "No vertices matched selection");
                }
            }
            if (ed_ui_button("1.0x", ED_BTN_GHOST)) {
                sc->part_scale_uniform = 1.0f;
                sc->part_scale[0] = sc->part_scale[1] = sc->part_scale[2] = 1.0f;
            }
            ed_ui_row_end();
        }

        /* Symmetry, constraints & normals */
        ed_ui_separator();
        ed_ui_row_begin(2, NULL);
        (void)ed_ui_checkbox("X-Symmetry", &sc->mirror_x);
        (void)ed_ui_checkbox("Lock Ground", &sc->lock_ground);
        ed_ui_row_end();

        ed_ui_row_begin(2, NULL);
        (void)ed_ui_checkbox("Auto Normals", &sc->auto_normals);
        (void)ed_ui_checkbox("Front Only", &sc->front_faces_only);
        ed_ui_row_end();

        (void)ed_ui_slider_f32("Crease Angle", &sc->crease_deg,
                               0.0f, 180.0f, "%.0f deg", ED_SCULPT_CREASE_DEFAULT);

        /* 1-click mesh operations */
        ed_ui_separator();
        ed_ui_row_begin(2, NULL);
        if (ed_ui_button("Normals", ED_BTN_DEFAULT) && has_rig) {
            sc_notify_before(ctx, "Recompute Normals");
            ed_sculpt_push_undo(sc, rig, 1u, "Normals");
            ed_sculpt_recompute_normals(rig, 0u, sc->crease_deg);
            sc_notify_after(ctx, "Recompute Normals");
            act |= ED_SCULPT_ACT_NORMALS_UPDATED | ED_SCULPT_ACT_MESH_CHANGED;
            ed_ui_toast(ED_TOAST_OK, "Normals recomputed (%.0f deg)", (double)sc->crease_deg);
        }
        if (ed_ui_button("Bounds", ED_BTN_DEFAULT) && has_rig) {
            ed_sculpt_recompute_bounds(rig, true);
            act |= ED_SCULPT_ACT_BOUNDS_UPDATED;
            ed_ui_toast(ED_TOAST_OK, "Bounds updated");
        }
        ed_ui_row_end();

        if (ed_ui_button("Propagate -> LOD1/2", ED_BTN_DEFAULT) && has_rig) {
            sc_notify_before(ctx, "Propagate LOD1/2");
            uint32_t n = ed_sculpt_propagate_lods(sc, rig);
            sc_notify_after(ctx, "Propagate LOD1/2");
            if (n > 0u) {
                act |= ED_SCULPT_ACT_LODS_PROPAGATED | ED_SCULPT_ACT_MESH_CHANGED;
                ed_ui_toast(ED_TOAST_OK, "Propagated to %u LOD1/2 verts", n);
            } else {
                ed_ui_toast(ED_TOAST_WARN, "No LOD1/2 vertices to update");
            }
        }

        if (ed_ui_button("Reset Mesh to .cjson", ED_BTN_DANGER) && has_rig) {
            char err[192] = { 0 };
            sc_notify_before(ctx, "Reset Mesh");
            if (ed_sculpt_reset_to_cjson(sc, rig, ctx ? ctx->cjson_path : NULL,
                                         err, sizeof(err))) {
                act |= ED_SCULPT_ACT_RESET | ED_SCULPT_ACT_MESH_CHANGED |
                       ED_SCULPT_ACT_BOUNDS_UPDATED;
                ed_ui_toast(ED_TOAST_INFO, "Mesh reset to .cjson");
            } else {
                ed_ui_toast(ED_TOAST_ERR, "Reset failed: %s", err);
            }
            sc_notify_after(ctx, "Reset Mesh");
        }

        if (show_bake && ed_ui_button("Bake -> Horde", ED_BTN_PRIMARY) && has_rig) {
            act |= ED_SCULPT_ACT_BAKE_REQUESTED;
        }

        /* Compact status readout */
        if (has_rig) {
            uint32_t vc = rig->lods[0].vert_count;
            uint32_t wc = (rig->weld && rig->weld->v_count == vc) ? rig->weld->w_count : 0u;
            ed_ui_label_fmt(ED_FONT_UI_SM, ED_COL_TEXT_MUTED,
                            "LOD0 %uv (%uw) · %u touched%s",
                            vc, wc, sc->last_touched_verts,
                            rig->mesh_dirty_mask ? " · dirty" : "");
        } else {
            ed_ui_label("No creature rig loaded", ED_FONT_UI_SM, ED_COL_TEXT_MUTED);
        }
    }

    ed_ui_pop_id();
    return act;
}