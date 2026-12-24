/*
 * bow — Live 3D Creature Vertex-Color, Roughness, Emissive & mat_id Paint Brush
 * (`ed_vpaint.m`)
 */

#include <float.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "ed_vpaint.h"

/* -------------------------------------------------------------------------- */
/* 1. Static Tables & Color / Math Helpers                                    */
/* -------------------------------------------------------------------------- */

static const EdVpaintSwatch k_vp_swatches[ED_VP_SWATCH_COUNT] = {
    { "Soot Obsidian",  0xFF1C1A1Eu, 0.78f, 0.00f, ED_VP_MAT_HIDE_FUR,     0u, 0u, 0u },
    { "Dried Blood",    0xFF4E1418u, 0.62f, 0.00f, ED_VP_MAT_HIDE_FUR,     0u, 0u, 0u },
    { "Stained Bone",   0xFFC8B696u, 0.58f, 0.00f, ED_VP_MAT_BONE_ARMOR,   0u, 0u, 0u },
    { "Molten Crimson", 0xFFD92B1Eu, 0.32f, 0.82f, ED_VP_MAT_EMBER,        0u, 0u, 0u },
    { "Magma Amber",    0xFFFF8C1Au, 0.24f, 0.96f, ED_VP_MAT_MAGMA_WEAKPT, 0u, 0u, 0u },
    { "Alabaster Ivory",0xFFEDE6D8u, 0.48f, 0.00f, ED_VP_MAT_BONE_ARMOR,   0u, 0u, 0u },
    { "Burnished Gold", 0xFFC9973Bu, 0.30f, 0.00f, ED_VP_MAT_BONE_ARMOR,   0u, 0u, 0u },
    { "Royal Crimson",  0xFF8C1628u, 0.70f, 0.00f, ED_VP_MAT_MEMBRANE,     0u, 0u, 0u },
    { "Dead Moss",      0xFF4A5236u, 0.88f, 0.00f, ED_VP_MAT_HIDE_FUR,     0u, 0u, 0u },
};

static const char *const k_vp_mode_labels[ED_VP_MODE_COUNT] = {
    "Color (sRGB)",
    "Tint / Multiply",
    "Roughness",
    "Emissive",
    "Material ID",
    "Smooth / Blur",
    "Eyedropper"
};

static const char *const k_vp_mode_short[ED_VP_MODE_COUNT] = {
    "Color", "Tint", "Rough", "Emis", "MatID", "Smooth", "Pick"
};

static const char *const k_vp_mat_labels[ED_VP_MAT_COUNT] = {
    "0: Hide / Fur",
    "1: Bone / Armor",
    "2: Ember",
    "3: Magma-Weakpt",
    "4: Membrane / Cloak"
};

static const char *const k_vp_mat_short[ED_VP_MAT_COUNT] = {
    "Hide", "Bone", "Ember", "Magma", "Cloak"
};

static const uint32_t k_vp_mat_tint[ED_VP_MAT_COUNT] = {
    0xFF8D7B68u, /* Hide/Fur */
    0xFFD8CCB4u, /* Bone/Armor */
    0xFFFF5A26u, /* Ember */
    0xFFFFB020u, /* Magma-Weakpt */
    0xFFA8324Cu  /* Membrane/Cloak */
};

static inline float vp_clampf(float v, float lo, float hi) {
    if (!isfinite(v)) return lo;
    return v < lo ? lo : (v > hi ? hi : v);
}

static inline float vp_lerpf(float a, float b, float t) {
    return a + (b - a) * t;
}

static inline uint8_t vp_u8(float v01) {
    return (uint8_t)lroundf(vp_clampf(v01, 0.0f, 1.0f) * 255.0f);
}

static inline float vp_srgb_to_lin(float c) {
    c = vp_clampf(c, 0.0f, 1.0f);
    return c <= 0.04045f ? (c / 12.92f) : powf((c + 0.055f) / 1.055f, 2.4f);
}

static inline float vp_lin_to_srgb(float c) {
    c = vp_clampf(c, 0.0f, 1.0f);
    return c <= 0.0031308f ? (c * 12.92f) : (1.055f * powf(c, 1.0f / 2.4f) - 0.055f);
}

static inline uint32_t vp_pack_argb(float r, float g, float b, float a) {
    return ((uint32_t)vp_u8(a) << 24u) |
           ((uint32_t)vp_u8(r) << 16u) |
           ((uint32_t)vp_u8(g) << 8u)  |
           (uint32_t)vp_u8(b);
}

static inline void vp_norm4(float v[4]) {
    float l2 = v[0] * v[0] + v[1] * v[1] + v[2] * v[2];
    if (l2 > 1e-12f && isfinite(l2)) {
        float inv = 1.0f / sqrtf(l2);
        v[0] *= inv; v[1] *= inv; v[2] *= inv;
    } else {
        v[0] = 0.0f; v[1] = 1.0f; v[2] = 0.0f;
    }
    v[3] = 0.0f;
}

static inline float vp_dot3(const float a[4], const float b[4]) {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

static inline void vp_mat34_pt(const EdMat34 *m, const float p[4], float out[4]) {
    out[0] = m->r[0] * p[0] + m->r[1] * p[1] + m->r[2]  * p[2] + m->r[3];
    out[1] = m->r[4] * p[0] + m->r[5] * p[1] + m->r[6]  * p[2] + m->r[7];
    out[2] = m->r[8] * p[0] + m->r[9] * p[1] + m->r[10] * p[2] + m->r[11];
    out[3] = 1.0f;
}

static inline void vp_mat34_dir(const EdMat34 *m, const float d[4], float out[4]) {
    out[0] = m->r[0] * d[0] + m->r[1] * d[1] + m->r[2]  * d[2];
    out[1] = m->r[4] * d[0] + m->r[5] * d[1] + m->r[6]  * d[2];
    out[2] = m->r[8] * d[0] + m->r[9] * d[1] + m->r[10] * d[2];
    out[3] = 0.0f;
}

static void vp_skin_vert(const EdLodVert *lv, const EdPoseSample *pose,
                         uint32_t bc, float out_p[4], float out_n[4]) {
    if (!pose || bc == 0u) {
        out_p[0] = lv->pos_ao[0]; out_p[1] = lv->pos_ao[1];
        out_p[2] = lv->pos_ao[2]; out_p[3] = 1.0f;
        out_n[0] = lv->nrm[0];    out_n[1] = lv->nrm[1];
        out_n[2] = lv->nrm[2];    out_n[3] = 0.0f;
        vp_norm4(out_n);
        return;
    }
    float px = 0.0f, py = 0.0f, pz = 0.0f;
    float nx = 0.0f, ny = 0.0f, nz = 0.0f;
    float ws = 0.0f;
    for (int k = 0; k < 4; ++k) {
        if (lv->weights[k] == 0u) continue;
        uint32_t j = lv->joints[k] < bc ? lv->joints[k] : 0u;
        float wk = (float)lv->weights[k] * (1.0f / 255.0f);
        float tp[4], tn[4];
        vp_mat34_pt(&pose->skin[j], lv->pos_ao, tp);
        vp_mat34_dir(&pose->skin[j], lv->nrm, tn);
        px += wk * tp[0]; py += wk * tp[1]; pz += wk * tp[2];
        nx += wk * tn[0]; ny += wk * tn[1]; nz += wk * tn[2];
        ws += wk;
    }
    if (ws > 1e-6f) {
        float inv = 1.0f / ws;
        out_p[0] = px * inv; out_p[1] = py * inv; out_p[2] = pz * inv; out_p[3] = 1.0f;
        out_n[0] = nx;       out_n[1] = ny;       out_n[2] = nz;       out_n[3] = 0.0f;
        vp_norm4(out_n);
    } else {
        out_p[0] = lv->pos_ao[0]; out_p[1] = lv->pos_ao[1];
        out_p[2] = lv->pos_ao[2]; out_p[3] = 1.0f;
        out_n[0] = lv->nrm[0];    out_n[1] = lv->nrm[1];
        out_n[2] = lv->nrm[2];    out_n[3] = 0.0f;
        vp_norm4(out_n);
    }
}

static inline float vp_hash3(float x, float y, float z) {
    /* Deterministic quantized 3D position hash in [0, 1] for subtle grit */
    int32_t ix = (int32_t)floorf(x * 37.0f);
    int32_t iy = (int32_t)floorf(y * 37.0f);
    int32_t iz = (int32_t)floorf(z * 37.0f);
    uint32_t h = (uint32_t)ix * 0x27D4EB2Du ^
                 (uint32_t)iy * 0x165667B1u ^
                 (uint32_t)iz * 0x9E3779B9u;
    h ^= h >> 15u;
    h *= 0x85EBCA6Bu;
    h ^= h >> 13u;
    return (float)(h & 0x00FFFFFFu) * (1.0f / 16777215.0f);
}

static inline float vp_brush_falloff(float dist, float radius, float softness) {
    if (radius <= 1e-6f || dist >= radius) return 0.0f;
    float u = dist / radius; /* [0, 1) */
    float s = vp_clampf(softness, 0.0f, 1.0f);
    float inner = 1.0f - s;
    if (u <= inner) return 1.0f;
    float span = 1.0f - inner;
    if (span <= 1e-5f) return 1.0f;
    float t = (u - inner) / span;
    /* Smoothstep 1 -> 0 */
    return 1.0f - t * t * (3.0f - 2.0f * t);
}

static inline bool vp_rig_has_lod0(const EdRig *rig) {
    return rig && rig->lods && rig->lods[0].verts && rig->lods[0].vert_count > 0u;
}

static inline bool vp_snap_matches(const EdVpaintUndoSnap *s, const EdRig *rig) {
    return s && s->verts && vp_rig_has_lod0(rig) &&
           s->vert_count == rig->lods[0].vert_count &&
           s->arch == rig->arch &&
           s->source_hash == rig->source_hash;
}

static void vp_capture_attrs(const EdLodMesh *m, EdVpaintVertAttr *dst) {
    for (uint32_t i = 0u; i < m->vert_count; ++i) {
        memcpy(dst[i].color_rgba, m->verts[i].color_rgba, 4u);
        memcpy(dst[i].meta,       m->verts[i].meta,       4u);
        dst[i].ao = m->verts[i].pos_ao[3];
    }
}

static void vp_restore_attrs(EdLodMesh *m, const EdVpaintVertAttr *src) {
    for (uint32_t i = 0u; i < m->vert_count; ++i) {
        memcpy(m->verts[i].color_rgba, src[i].color_rgba, 4u);
        memcpy(m->verts[i].meta,       src[i].meta,       4u);
        m->verts[i].pos_ao[3] = src[i].ao;
    }
}

static void vp_free_snap(EdVpaintUndoSnap *s) {
    if (!s) return;
    free(s->verts);
    memset(s, 0, sizeof(*s));
}

static bool vp_fill_snap(EdVpaintUndoSnap *s, const EdRig *rig,
                         const EdVpaintVertAttr *src_or_null) {
    if (!s || !vp_rig_has_lod0(rig)) return false;
    uint32_t vc = rig->lods[0].vert_count;
    EdVpaintVertAttr *buf = (EdVpaintVertAttr *)malloc((size_t)vc * sizeof(EdVpaintVertAttr));
    if (!buf) return false;
    if (src_or_null) {
        memcpy(buf, src_or_null, (size_t)vc * sizeof(EdVpaintVertAttr));
    } else {
        vp_capture_attrs(&rig->lods[0], buf);
    }
    free(s->verts);
    s->verts       = buf;
    s->vert_count  = vc;
    s->arch        = rig->arch;
    s->source_hash = rig->source_hash;
    return true;
}

static void vp_free_stroke_cache(EdVpaint *vp) {
    free(vp->posed_pos4);    vp->posed_pos4 = NULL;
    free(vp->posed_nrm4);    vp->posed_nrm4 = NULL;
    free(vp->stroke_before); vp->stroke_before = NULL;
    vp->snap_vert_count  = 0u;
    vp->snap_arch        = 0u;
    vp->snap_source_hash = 0u;
}

/* Exact Ericson closest point on triangle (a, b, c) to point p.
 * Returns squared distance and writes barycentric coords (b0, b1, b2, 0). */
static float vp_closest_pt_tri(const float p[4], const float a[4],
                               const float b[4], const float c[4],
                               float out_bary[4]) {
    float ab[4] = { b[0] - a[0], b[1] - a[1], b[2] - a[2], 0.0f };
    float ac[4] = { c[0] - a[0], c[1] - a[1], c[2] - a[2], 0.0f };
    float ap[4] = { p[0] - a[0], p[1] - a[1], p[2] - a[2], 0.0f };

    float d1 = vp_dot3(ab, ap);
    float d2 = vp_dot3(ac, ap);
    if (d1 <= 0.0f && d2 <= 0.0f) {
        out_bary[0] = 1.0f; out_bary[1] = 0.0f; out_bary[2] = 0.0f; out_bary[3] = 0.0f;
        return vp_dot3(ap, ap);
    }

    float bp[4] = { p[0] - b[0], p[1] - b[1], p[2] - b[2], 0.0f };
    float d3 = vp_dot3(ab, bp);
    float d4 = vp_dot3(ac, bp);
    if (d3 >= 0.0f && d4 <= d3) {
        out_bary[0] = 0.0f; out_bary[1] = 1.0f; out_bary[2] = 0.0f; out_bary[3] = 0.0f;
        return vp_dot3(bp, bp);
    }

    float vc = d1 * d4 - d3 * d2;
    if (vc <= 0.0f && d1 >= 0.0f && d3 <= 0.0f) {
        float denom = d1 - d3;
        float v = denom > 1e-12f ? (d1 / denom) : 0.0f;
        out_bary[0] = 1.0f - v; out_bary[1] = v; out_bary[2] = 0.0f; out_bary[3] = 0.0f;
        float dx = a[0] + v * ab[0] - p[0];
        float dy = a[1] + v * ab[1] - p[1];
        float dz = a[2] + v * ab[2] - p[2];
        return dx * dx + dy * dy + dz * dz;
    }

    float cp[4] = { p[0] - c[0], p[1] - c[1], p[2] - c[2], 0.0f };
    float d5 = vp_dot3(ab, cp);
    float d6 = vp_dot3(ac, cp);
    if (d6 >= 0.0f && d5 <= d6) {
        out_bary[0] = 0.0f; out_bary[1] = 0.0f; out_bary[2] = 1.0f; out_bary[3] = 0.0f;
        return vp_dot3(cp, cp);
    }

    float vb = d5 * d2 - d1 * d6;
    if (vb <= 0.0f && d2 >= 0.0f && d6 <= 0.0f) {
        float denom = d2 - d6;
        float w = denom > 1e-12f ? (d2 / denom) : 0.0f;
        out_bary[0] = 1.0f - w; out_bary[1] = 0.0f; out_bary[2] = w; out_bary[3] = 0.0f;
        float dx = a[0] + w * ac[0] - p[0];
        float dy = a[1] + w * ac[1] - p[1];
        float dz = a[2] + w * ac[2] - p[2];
        return dx * dx + dy * dy + dz * dz;
    }

    float va = d3 * d6 - d5 * d4;
    if (va <= 0.0f && (d4 - d3) >= 0.0f && (d5 - d6) >= 0.0f) {
        float denom = (d4 - d3) + (d5 - d6);
        float w = denom > 1e-12f ? ((d4 - d3) / denom) : 0.0f;
        out_bary[0] = 0.0f; out_bary[1] = 1.0f - w; out_bary[2] = w; out_bary[3] = 0.0f;
        float dx = b[0] + w * (c[0] - b[0]) - p[0];
        float dy = b[1] + w * (c[1] - b[1]) - p[1];
        float dz = b[2] + w * (c[2] - b[2]) - p[2];
        return dx * dx + dy * dy + dz * dz;
    }

    float sum = va + vb + vc;
    if (sum <= 1e-16f) {
        out_bary[0] = 1.0f; out_bary[1] = 0.0f; out_bary[2] = 0.0f; out_bary[3] = 0.0f;
        return vp_dot3(ap, ap);
    }
    float inv = 1.0f / sum;
    float v = vb * inv;
    float w = vc * inv;
    out_bary[0] = 1.0f - v - w; out_bary[1] = v; out_bary[2] = w; out_bary[3] = 0.0f;
    float dx = a[0] + ab[0] * v + ac[0] * w - p[0];
    float dy = a[1] + ab[1] * v + ac[1] * w - p[1];
    float dz = a[2] + ab[2] * v + ac[2] * w - p[2];
    return dx * dx + dy * dy + dz * dz;
}

static uint8_t vp_dominant_mat_id(uint8_t m0, uint8_t m1, uint8_t m2, const float b[4]) {
    float w0 = b[0] + (m1 == m0 ? b[1] : 0.0f) + (m2 == m0 ? b[2] : 0.0f);
    float w1 = b[1] + (m0 == m1 ? b[0] : 0.0f) + (m2 == m1 ? b[2] : 0.0f);
    float w2 = b[2] + (m0 == m2 ? b[0] : 0.0f) + (m1 == m2 ? b[1] : 0.0f);
    if (w1 > w0 && w1 >= w2) return m1;
    if (w2 > w0 && w2 > w1)  return m2;
    return m0;
}

/* -------------------------------------------------------------------------- */
/* 2. Lifecycle, Swatches & Labels                                            */
/* -------------------------------------------------------------------------- */

void ed_vpaint_init(EdVpaint *vp) {
    if (!vp) return;
    memset(vp, 0, sizeof(*vp));
    vp->mirror_x         = true;
    vp->front_faces_only = true;
    vp->mode             = ED_VP_MODE_COLOR;
    vp->mat_id           = ED_VP_MAT_HIDE_FUR;
    vp->active_swatch    = 1; /* Dried Blood */
    vp->radius_m         = ED_VP_RADIUS_DEFAULT_M;
    vp->strength         = 0.65f;
    vp->falloff          = 0.55f;
    vp->roughness        = 0.65f;
    vp->emissive         = 0.0f;
    vp->ao_strength      = 1.0f;
    vp->grit_amount      = 0.18f;
    ed_vpaint_apply_swatch(vp, 1u, false);
}

void ed_vpaint_clear_history(EdVpaint *vp) {
    if (!vp) return;
    for (uint32_t i = 0u; i < ED_VP_UNDO_MAX; ++i) {
        vp_free_snap(&vp->undo_ring[i]);
    }
    vp_free_snap(&vp->redo_tip);
    vp->undo_count   = 0u;
    vp->undo_cursor  = 0u;
    vp->has_redo_tip = false;
}

void ed_vpaint_shutdown(EdVpaint *vp) {
    if (!vp) return;
    vp_free_stroke_cache(vp);
    ed_vpaint_clear_history(vp);
    vp->stroking     = false;
    vp->stroke_dirty = false;
    vp->hover.valid  = 0u;
}

const EdVpaintSwatch *ed_vpaint_swatches(uint32_t *out_count) {
    if (out_count) *out_count = ED_VP_SWATCH_COUNT;
    return k_vp_swatches;
}

void ed_vpaint_apply_swatch(EdVpaint *vp, uint32_t idx, bool include_pbr) {
    if (!vp || idx >= ED_VP_SWATCH_COUNT) return;
    const EdVpaintSwatch *sw = &k_vp_swatches[idx];
    vp->color_srgb[0] = (float)((sw->argb >> 16u) & 0xFFu) * (1.0f / 255.0f);
    vp->color_srgb[1] = (float)((sw->argb >> 8u)  & 0xFFu) * (1.0f / 255.0f);
    vp->color_srgb[2] = (float)(sw->argb          & 0xFFu) * (1.0f / 255.0f);
    vp->color_srgb[3] = 1.0f;
    vp->active_swatch = (int32_t)idx;
    if (include_pbr) {
        vp->roughness = sw->roughness;
        vp->emissive  = sw->emissive;
        vp->mat_id    = sw->mat_id;
    }
}

const char *ed_vpaint_mode_label(EdVpaintMode mode) {
    if ((uint8_t)mode >= (uint8_t)ED_VP_MODE_COUNT) return k_vp_mode_labels[0];
    return k_vp_mode_labels[mode];
}

const char *ed_vpaint_mat_label(uint8_t mat_id) {
    if (mat_id >= ED_VP_MAT_COUNT) return k_vp_mat_labels[0];
    return k_vp_mat_labels[mat_id];
}

/* -------------------------------------------------------------------------- */
/* 3. Posed-Mesh Raycast & Eyedropper                                         */
/* -------------------------------------------------------------------------- */

static void vp_fill_hit_bind(const EdLodMesh *m, uint32_t tri_idx,
                             const float bary[4], EdVpaintHit *out) {
    uint32_t i0 = m->indices[tri_idx * 3u + 0u];
    uint32_t i1 = m->indices[tri_idx * 3u + 1u];
    uint32_t i2 = m->indices[tri_idx * 3u + 2u];
    if (i0 >= m->vert_count || i1 >= m->vert_count || i2 >= m->vert_count) return;
    const EdLodVert *v0 = &m->verts[i0];
    const EdLodVert *v1 = &m->verts[i1];
    const EdLodVert *v2 = &m->verts[i2];
    for (int c = 0; c < 3; ++c) {
        out->bind_pos_m[c] = bary[0] * v0->pos_ao[c] + bary[1] * v1->pos_ao[c] + bary[2] * v2->pos_ao[c];
        out->bind_nrm_m[c] = bary[0] * v0->nrm[c]    + bary[1] * v1->nrm[c]    + bary[2] * v2->nrm[c];
    }
    out->bind_pos_m[3] = 1.0f;
    vp_norm4(out->bind_nrm_m);
    out->bary[0] = bary[0]; out->bary[1] = bary[1]; out->bary[2] = bary[2]; out->bary[3] = 0.0f;
    out->tri_idx = tri_idx;
    if (bary[1] >= bary[0] && bary[1] >= bary[2])      out->nearest_vert = i1;
    else if (bary[2] >= bary[0] && bary[2] >= bary[1]) out->nearest_vert = i2;
    else                                               out->nearest_vert = i0;
}

bool ed_vpaint_raycast(const EdRig *rig, const EdPoseSample *pose,
                       const EdVpaint *vp_or_null,
                       const float ro_m[4], const float rd_m[4],
                       EdVpaintHit *out_hit) {
    if (out_hit) memset(out_hit, 0, sizeof(*out_hit));
    if (!vp_rig_has_lod0(rig) || !ro_m || !rd_m || !out_hit) return false;
    const EdLodMesh *m = &rig->lods[0];
    if (!m->indices || m->index_count < 3u) return false;

    uint32_t tri_count = m->index_count / 3u;

    /* Fast path during an active stroke: Moller-Trumbore over cached posed verts */
    if (vp_or_null && vp_or_null->posed_pos4 &&
        vp_or_null->snap_vert_count == m->vert_count &&
        vp_or_null->snap_arch == rig->arch &&
        vp_or_null->snap_source_hash == rig->source_hash) {
        EdRay ray;
        ray.o[0] = ro_m[0]; ray.o[1] = ro_m[1]; ray.o[2] = ro_m[2]; ray.o[3] = 1.0f;
        ray.d[0] = rd_m[0]; ray.d[1] = rd_m[1]; ray.d[2] = rd_m[2]; ray.d[3] = 0.0f;
        vp_norm4(ray.d);

        float best_t = FLT_MAX;
        float best_u = 0.0f, best_v = 0.0f;
        uint32_t best_tri = UINT32_MAX;
        const float *pp = vp_or_null->posed_pos4;

        for (uint32_t t = 0u; t < tri_count; ++t) {
            uint32_t i0 = m->indices[t * 3u + 0u];
            uint32_t i1 = m->indices[t * 3u + 1u];
            uint32_t i2 = m->indices[t * 3u + 2u];
            if (i0 >= m->vert_count || i1 >= m->vert_count || i2 >= m->vert_count) continue;
            float ht = 0.0f, hu = 0.0f, hv = 0.0f;
            if (ed_gizmo_ray_tri(&ray, &pp[i0 * 4u], &pp[i1 * 4u], &pp[i2 * 4u],
                                 &ht, &hu, &hv)) {
                if (ht > 1e-5f && ht < best_t) {
                    best_t = ht; best_u = hu; best_v = hv; best_tri = t;
                }
            }
        }
        if (best_tri == UINT32_MAX) return false;

        uint32_t i0 = m->indices[best_tri * 3u + 0u];
        uint32_t i1 = m->indices[best_tri * 3u + 1u];
        uint32_t i2 = m->indices[best_tri * 3u + 2u];
        const float *p0 = &pp[i0 * 4u];
        const float *p1 = &pp[i1 * 4u];
        const float *p2 = &pp[i2 * 4u];
        float e1[4] = { p1[0] - p0[0], p1[1] - p0[1], p1[2] - p0[2], 0.0f };
        float e2[4] = { p2[0] - p0[0], p2[1] - p0[1], p2[2] - p0[2], 0.0f };
        out_hit->nrm_m[0] = e1[1] * e2[2] - e1[2] * e2[1];
        out_hit->nrm_m[1] = e1[2] * e2[0] - e1[0] * e2[2];
        out_hit->nrm_m[2] = e1[0] * e2[1] - e1[1] * e2[0];
        vp_norm4(out_hit->nrm_m);
        if (vp_dot3(out_hit->nrm_m, ray.d) > 0.0f) {
            out_hit->nrm_m[0] = -out_hit->nrm_m[0];
            out_hit->nrm_m[1] = -out_hit->nrm_m[1];
            out_hit->nrm_m[2] = -out_hit->nrm_m[2];
        }
        out_hit->pos_m[0] = ray.o[0] + ray.d[0] * best_t;
        out_hit->pos_m[1] = ray.o[1] + ray.d[1] * best_t;
        out_hit->pos_m[2] = ray.o[2] + ray.d[2] * best_t;
        out_hit->pos_m[3] = 1.0f;
        out_hit->t = best_t;
        float bary[4] = { 1.0f - best_u - best_v, best_u, best_v, 0.0f };
        vp_fill_hit_bind(m, best_tri, bary, out_hit);
        out_hit->valid = 1u;
        return true;
    }

    /* Idle/hover path: delegate to ed_skin_raycast_posed, then recover barycentrics */
    float hit_m[4] = { 0.0f, 0.0f, 0.0f, 1.0f };
    float nrm_m[4] = { 0.0f, 1.0f, 0.0f, 0.0f };
    uint32_t tri_idx = 0u;
    if (!ed_skin_raycast_posed(rig, NULL, pose, ro_m, rd_m, hit_m, nrm_m, &tri_idx)) {
        return false;
    }
    if (tri_idx >= tri_count) return false;

    uint32_t i0 = m->indices[tri_idx * 3u + 0u];
    uint32_t i1 = m->indices[tri_idx * 3u + 1u];
    uint32_t i2 = m->indices[tri_idx * 3u + 2u];
    if (i0 >= m->vert_count || i1 >= m->vert_count || i2 >= m->vert_count) return false;

    uint32_t bc = rig->bone_count > ED_MAX_BONES ? ED_MAX_BONES : rig->bone_count;
    float p0[4], p1[4], p2[4], n0[4], n1[4], n2[4];
    vp_skin_vert(&m->verts[i0], pose, bc, p0, n0);
    vp_skin_vert(&m->verts[i1], pose, bc, p1, n1);
    vp_skin_vert(&m->verts[i2], pose, bc, p2, n2);

    float bary[4];
    (void)vp_closest_pt_tri(hit_m, p0, p1, p2, bary);

    memcpy(out_hit->pos_m, hit_m, sizeof(hit_m));
    out_hit->pos_m[3] = 1.0f;
    memcpy(out_hit->nrm_m, nrm_m, sizeof(nrm_m));
    vp_norm4(out_hit->nrm_m);
    float dx = hit_m[0] - ro_m[0];
    float dy = hit_m[1] - ro_m[1];
    float dz = hit_m[2] - ro_m[2];
    out_hit->t = sqrtf(dx * dx + dy * dy + dz * dz);
    vp_fill_hit_bind(m, tri_idx, bary, out_hit);
    out_hit->valid = 1u;
    return true;
}

bool ed_vpaint_sample_hit(EdVpaint *vp, const EdRig *rig, const EdVpaintHit *hit) {
    if (!vp || !vp_rig_has_lod0(rig) || !hit || !hit->valid) return false;
    const EdLodMesh *m = &rig->lods[0];
    if (!m->indices || (hit->tri_idx * 3u + 2u) >= m->index_count) return false;

    uint32_t i0 = m->indices[hit->tri_idx * 3u + 0u];
    uint32_t i1 = m->indices[hit->tri_idx * 3u + 1u];
    uint32_t i2 = m->indices[hit->tri_idx * 3u + 2u];
    if (i0 >= m->vert_count || i1 >= m->vert_count || i2 >= m->vert_count) return false;

    const EdLodVert *v0 = &m->verts[i0];
    const EdLodVert *v1 = &m->verts[i1];
    const EdLodVert *v2 = &m->verts[i2];
    const float *b = hit->bary;
    const float inv255 = 1.0f / 255.0f;

    for (int c = 0; c < 3; ++c) {
        float lin = b[0] * vp_srgb_to_lin((float)v0->color_rgba[c] * inv255) +
                    b[1] * vp_srgb_to_lin((float)v1->color_rgba[c] * inv255) +
                    b[2] * vp_srgb_to_lin((float)v2->color_rgba[c] * inv255);
        vp->color_srgb[c] = vp_lin_to_srgb(lin);
    }
    vp->color_srgb[3] = 1.0f;
    vp->roughness = vp_clampf((b[0] * (float)v0->color_rgba[3] +
                               b[1] * (float)v1->color_rgba[3] +
                               b[2] * (float)v2->color_rgba[3]) * inv255, 0.0f, 1.0f);
    vp->emissive  = vp_clampf((b[0] * (float)v0->meta[2] +
                               b[1] * (float)v1->meta[2] +
                               b[2] * (float)v2->meta[2]) * inv255, 0.0f, 1.0f);
    uint8_t mid = vp_dominant_mat_id(v0->meta[0], v1->meta[0], v2->meta[0], b);
    vp->mat_id = mid < ED_VP_MAT_COUNT ? mid : 0u;
    vp->active_swatch = -1;
    return true;
}

/* -------------------------------------------------------------------------- */
/* 4. Undo / Redo                                                             */
/* -------------------------------------------------------------------------- */

static bool vp_push_undo_attrs(EdVpaint *vp, const EdRig *rig,
                               const EdVpaintVertAttr *src_or_null) {
    if (!vp || !vp_rig_has_lod0(rig)) return false;

    /* Reset history if user switched to a different creature/mesh */
    if (vp->undo_count > 0u && !vp_snap_matches(&vp->undo_ring[0], rig)) {
        ed_vpaint_clear_history(vp);
    }

    /* Discard any redo tail */
    for (uint32_t i = vp->undo_cursor; i < vp->undo_count; ++i) {
        vp_free_snap(&vp->undo_ring[i]);
    }
    vp->undo_count = vp->undo_cursor;
    vp_free_snap(&vp->redo_tip);
    vp->has_redo_tip = false;

    if (vp->undo_count >= ED_VP_UNDO_MAX) {
        vp_free_snap(&vp->undo_ring[0]);
        memmove(&vp->undo_ring[0], &vp->undo_ring[1],
                (ED_VP_UNDO_MAX - 1u) * sizeof(EdVpaintUndoSnap));
        memset(&vp->undo_ring[ED_VP_UNDO_MAX - 1u], 0, sizeof(EdVpaintUndoSnap));
        vp->undo_count  = ED_VP_UNDO_MAX - 1u;
        vp->undo_cursor = vp->undo_count;
    }

    if (!vp_fill_snap(&vp->undo_ring[vp->undo_cursor], rig, src_or_null)) {
        return false;
    }
    vp->undo_cursor++;
    vp->undo_count = vp->undo_cursor;
    return true;
}

bool ed_vpaint_push_undo(EdVpaint *vp, const EdRig *rig) {
    return vp_push_undo_attrs(vp, rig, NULL);
}

bool ed_vpaint_can_undo(const EdVpaint *vp, const EdRig *rig) {
    return vp && vp->undo_cursor > 0u &&
           vp_snap_matches(&vp->undo_ring[vp->undo_cursor - 1u], rig);
}

bool ed_vpaint_can_redo(const EdVpaint *vp, const EdRig *rig) {
    if (!vp || !vp_rig_has_lod0(rig)) return false;
    if (vp->undo_cursor < vp->undo_count) {
        if (vp->undo_cursor + 1u < vp->undo_count) {
            return vp_snap_matches(&vp->undo_ring[vp->undo_cursor + 1u], rig);
        }
        return vp->has_redo_tip && vp_snap_matches(&vp->redo_tip, rig);
    }
    return false;
}

bool ed_vpaint_undo(EdVpaint *vp, EdRig *rig) {
    if (!ed_vpaint_can_undo(vp, rig)) return false;
    if (vp->undo_cursor == vp->undo_count) {
        if (vp_fill_snap(&vp->redo_tip, rig, NULL)) {
            vp->has_redo_tip = true;
        }
    }
    vp->undo_cursor--;
    vp_restore_attrs(&rig->lods[0], vp->undo_ring[vp->undo_cursor].verts);
    rig->mesh_dirty_mask |= 1u;
    return true;
}

bool ed_vpaint_redo(EdVpaint *vp, EdRig *rig) {
    if (!ed_vpaint_can_redo(vp, rig)) return false;
    vp->undo_cursor++;
    const EdVpaintUndoSnap *target = (vp->undo_cursor < vp->undo_count)
        ? &vp->undo_ring[vp->undo_cursor]
        : &vp->redo_tip;
    vp_restore_attrs(&rig->lods[0], target->verts);
    rig->mesh_dirty_mask |= 1u;
    return true;
}

/* -------------------------------------------------------------------------- */
/* 5. Brush Strokes                                                           */
/* -------------------------------------------------------------------------- */

bool ed_vpaint_stroke_begin(EdVpaint *vp, const EdRig *rig, const EdPoseSample *pose) {
    if (!vp || !vp_rig_has_lod0(rig)) return false;
    const EdLodMesh *m = &rig->lods[0];
    uint32_t vc = m->vert_count;

    if (vp->snap_vert_count != vc) {
        vp_free_stroke_cache(vp);
        vp->posed_pos4    = (float *)malloc((size_t)vc * 4u * sizeof(float));
        vp->posed_nrm4    = (float *)malloc((size_t)vc * 4u * sizeof(float));
        vp->stroke_before = (EdVpaintVertAttr *)malloc((size_t)vc * sizeof(EdVpaintVertAttr));
        if (!vp->posed_pos4 || !vp->posed_nrm4 || !vp->stroke_before) {
            vp_free_stroke_cache(vp);
            return false;
        }
        vp->snap_vert_count = vc;
    }

    uint32_t bc = rig->bone_count > ED_MAX_BONES ? ED_MAX_BONES : rig->bone_count;
    for (uint32_t v = 0u; v < vc; ++v) {
        vp_skin_vert(&m->verts[v], pose, bc,
                     &vp->posed_pos4[v * 4u], &vp->posed_nrm4[v * 4u]);
    }
    vp_capture_attrs(m, vp->stroke_before);
    vp->snap_arch        = rig->arch;
    vp->snap_source_hash = rig->source_hash;
    vp->stroking         = true;
    vp->stroke_dirty     = false;
    return true;
}

/* Computes per-vertex neighbor-averaged [r, g, b, rough, emis] in [0, 1] for Smooth. */
static float *vp_build_smooth_targets(const EdRig *rig) {
    const EdLodMesh *m = &rig->lods[0];
    uint32_t vc = m->vert_count;
    float *out = (float *)calloc((size_t)vc * 5u, sizeof(float));
    if (!out) return NULL;
    const float inv255 = 1.0f / 255.0f;

    const EdWeldGraph *w = rig->weld;
    if (w && w->v_count == vc && w->w_count > 0u && w->v_to_w && w->adj_off && w->adj_nbr) {
        uint32_t wc = w->w_count;
        float *wsum = (float *)calloc((size_t)wc * 6u, sizeof(float)); /* r,g,b,ro,em,cnt */
        if (wsum) {
            for (uint32_t v = 0u; v < vc; ++v) {
                uint32_t wi = w->v_to_w[v];
                if (wi >= wc) continue;
                const EdLodVert *lv = &m->verts[v];
                float *d = &wsum[wi * 6u];
                d[0] += (float)lv->color_rgba[0] * inv255;
                d[1] += (float)lv->color_rgba[1] * inv255;
                d[2] += (float)lv->color_rgba[2] * inv255;
                d[3] += (float)lv->color_rgba[3] * inv255;
                d[4] += (float)lv->meta[2]       * inv255;
                d[5] += 1.0f;
            }
            for (uint32_t wi = 0u; wi < wc; ++wi) {
                float *d = &wsum[wi * 6u];
                if (d[5] > 0.0f) {
                    float inv = 1.0f / d[5];
                    d[0] *= inv; d[1] *= inv; d[2] *= inv; d[3] *= inv; d[4] *= inv;
                }
            }
            for (uint32_t v = 0u; v < vc; ++v) {
                uint32_t wi = w->v_to_w[v];
                if (wi >= wc) continue;
                float acc[5] = { 0.0f, 0.0f, 0.0f, 0.0f, 0.0f };
                float cnt = 0.0f;
                uint32_t a0 = w->adj_off[wi], a1 = w->adj_off[wi + 1u];
                for (uint32_t e = a0; e < a1; ++e) {
                    uint32_t nb = w->adj_nbr[e];
                    if (nb >= wc || wsum[nb * 6u + 5u] <= 0.0f) continue;
                    const float *s = &wsum[nb * 6u];
                    for (int c = 0; c < 5; ++c) acc[c] += s[c];
                    cnt += 1.0f;
                }
                const float *self = &wsum[wi * 6u];
                for (int c = 0; c < 5; ++c) {
                    out[v * 5u + (uint32_t)c] = cnt > 0.0f
                        ? (acc[c] + self[c]) / (cnt + 1.0f)
                        : self[c];
                }
            }
            free(wsum);
            return out;
        }
    }

    /* Fallback: accumulate directly across LOD0 triangle edges */
    float *cnt = (float *)calloc((size_t)vc, sizeof(float));
    if (!cnt) { free(out); return NULL; }
    for (uint32_t v = 0u; v < vc; ++v) {
        const EdLodVert *lv = &m->verts[v];
        out[v * 5u + 0u] = (float)lv->color_rgba[0] * inv255;
        out[v * 5u + 1u] = (float)lv->color_rgba[1] * inv255;
        out[v * 5u + 2u] = (float)lv->color_rgba[2] * inv255;
        out[v * 5u + 3u] = (float)lv->color_rgba[3] * inv255;
        out[v * 5u + 4u] = (float)lv->meta[2]       * inv255;
        cnt[v] = 1.0f;
    }
    if (m->indices) {
        uint32_t tc = m->index_count / 3u;
        for (uint32_t t = 0u; t < tc; ++t) {
            uint32_t tri[3] = {
                m->indices[t * 3u + 0u],
                m->indices[t * 3u + 1u],
                m->indices[t * 3u + 2u]
            };
            if (tri[0] >= vc || tri[1] >= vc || tri[2] >= vc) continue;
            for (int a = 0; a < 3; ++a) {
                uint32_t va = tri[a];
                for (int b = 0; b < 3; ++b) {
                    if (a == b) continue;
                    const EdLodVert *lb = &m->verts[tri[b]];
                    out[va * 5u + 0u] += (float)lb->color_rgba[0] * inv255;
                    out[va * 5u + 1u] += (float)lb->color_rgba[1] * inv255;
                    out[va * 5u + 2u] += (float)lb->color_rgba[2] * inv255;
                    out[va * 5u + 3u] += (float)lb->color_rgba[3] * inv255;
                    out[va * 5u + 4u] += (float)lb->meta[2]       * inv255;
                    cnt[va] += 1.0f;
                }
            }
        }
    }
    for (uint32_t v = 0u; v < vc; ++v) {
        float inv = cnt[v] > 0.0f ? (1.0f / cnt[v]) : 1.0f;
        for (int c = 0; c < 5; ++c) out[v * 5u + (uint32_t)c] *= inv;
    }
    free(cnt);
    return out;
}

uint32_t ed_vpaint_stroke_apply(EdVpaint *vp, EdRig *rig, const EdPoseSample *pose,
                                const EdVpaintHit *hit, float dt) {
    if (!vp || !vp_rig_has_lod0(rig) || !hit || !hit->valid) return 0u;
    if (vp->mode == ED_VP_MODE_EYEDROPPER) {
        return ed_vpaint_sample_hit(vp, rig, hit) ? 1u : 0u;
    }

    EdLodMesh *m = &rig->lods[0];
    uint32_t vc = m->vert_count;
    bool has_cache = vp->posed_pos4 && vp->posed_nrm4 &&
                     vp->snap_vert_count == vc &&
                     vp->snap_arch == rig->arch &&
                     vp->snap_source_hash == rig->source_hash;
    uint32_t bc = rig->bone_count > ED_MAX_BONES ? ED_MAX_BONES : rig->bone_count;

    float radius = vp_clampf(vp->radius_m, ED_VP_RADIUS_MIN_M, ED_VP_RADIUS_MAX_M);
    float r2     = radius * radius;
    float str    = vp_clampf(vp->strength, 0.01f, 1.0f);
    /* Frame-rate-independent dab rate; dt <= 0 applies a single full-strength dab */
    float rate   = (dt > 0.0f)
        ? (1.0f - expf(-14.0f * str * vp_clampf(dt, 0.001f, 0.1f)))
        : str;

    float mir_pos[4] = { -hit->bind_pos_m[0], hit->bind_pos_m[1], hit->bind_pos_m[2], 1.0f };
    float mir_nrm[4] = { -hit->bind_nrm_m[0], hit->bind_nrm_m[1], hit->bind_nrm_m[2], 0.0f };

    float *smooth_tgt = NULL;
    if (vp->mode == ED_VP_MODE_SMOOTH) {
        smooth_tgt = vp_build_smooth_targets(rig);
        if (!smooth_tgt) return 0u;
    }

    const float inv255 = 1.0f / 255.0f;
    uint32_t touched = 0u;

    for (uint32_t v = 0u; v < vc; ++v) {
        EdLodVert *lv = &m->verts[v];
        float pp[4], pn[4];
        if (has_cache) {
            memcpy(pp, &vp->posed_pos4[v * 4u], sizeof(pp));
            memcpy(pn, &vp->posed_nrm4[v * 4u], sizeof(pn));
        } else {
            vp_skin_vert(lv, pose, bc, pp, pn);
        }

        float w = 0.0f;
        float dx = pp[0] - hit->pos_m[0];
        float dy = pp[1] - hit->pos_m[1];
        float dz = pp[2] - hit->pos_m[2];
        float d2 = dx * dx + dy * dy + dz * dz;
        if (d2 < r2) {
            if (!vp->front_faces_only || vp_dot3(pn, hit->nrm_m) > -0.15f) {
                w = vp_brush_falloff(sqrtf(d2), radius, vp->falloff);
            }
        }

        /* Pose-independent X-symmetry in bind space (max avoids midline double-paint) */
        if (vp->mirror_x) {
            float mx = lv->pos_ao[0] - mir_pos[0];
            float my = lv->pos_ao[1] - mir_pos[1];
            float mz = lv->pos_ao[2] - mir_pos[2];
            float md2 = mx * mx + my * my + mz * mz;
            if (md2 < r2) {
                if (!vp->front_faces_only || vp_dot3(lv->nrm, mir_nrm) > -0.15f) {
                    float wm = vp_brush_falloff(sqrtf(md2), radius, vp->falloff);
                    if (wm > w) w = wm;
                }
            }
        }

        if (w <= 1e-4f) continue;
        float a = vp_clampf(w * rate, 0.0f, 1.0f);
        bool changed = false;

        switch (vp->mode) {
            case ED_VP_MODE_COLOR: {
                for (int c = 0; c < 3; ++c) {
                    float cur = (float)lv->color_rgba[c] * inv255;
                    uint8_t nv = vp_u8(vp_lerpf(cur, vp->color_srgb[c], a));
                    if (nv != lv->color_rgba[c]) { lv->color_rgba[c] = nv; changed = true; }
                }
                break;
            }
            case ED_VP_MODE_TINT: {
                const uint8_t *base = (has_cache && vp->stroke_before)
                    ? vp->stroke_before[v].color_rgba
                    : lv->color_rgba;
                for (int c = 0; c < 3; ++c) {
                    float cur = (float)lv->color_rgba[c] * inv255;
                    float tgt = ((float)base[c] * inv255) * vp->color_srgb[c];
                    uint8_t nv = vp_u8(vp_lerpf(cur, tgt, a));
                    if (nv != lv->color_rgba[c]) { lv->color_rgba[c] = nv; changed = true; }
                }
                break;
            }
            case ED_VP_MODE_ROUGHNESS: {
                float cur = (float)lv->color_rgba[3] * inv255;
                uint8_t nv = vp_u8(vp_lerpf(cur, vp->roughness, a));
                if (nv != lv->color_rgba[3]) { lv->color_rgba[3] = nv; changed = true; }
                break;
            }
            case ED_VP_MODE_EMISSIVE: {
                float cur = (float)lv->meta[2] * inv255;
                uint8_t nv = vp_u8(vp_lerpf(cur, vp->emissive, a));
                if (nv != lv->meta[2]) { lv->meta[2] = nv; changed = true; }
                break;
            }
            case ED_VP_MODE_MAT_ID: {
                uint8_t tgt = vp->mat_id < ED_VP_MAT_COUNT ? vp->mat_id : 0u;
                if (w >= 0.35f && lv->meta[0] != tgt) {
                    lv->meta[0] = tgt;
                    changed = true;
                }
                break;
            }
            case ED_VP_MODE_SMOOTH: {
                const float *st = &smooth_tgt[v * 5u];
                for (int c = 0; c < 4; ++c) {
                    float cur = (float)lv->color_rgba[c] * inv255;
                    uint8_t nv = vp_u8(vp_lerpf(cur, st[c], a));
                    if (nv != lv->color_rgba[c]) { lv->color_rgba[c] = nv; changed = true; }
                }
                float ce = (float)lv->meta[2] * inv255;
                uint8_t ne = vp_u8(vp_lerpf(ce, st[4], a));
                if (ne != lv->meta[2]) { lv->meta[2] = ne; changed = true; }
                break;
            }
            default:
                break;
        }

        if (changed) touched++;
    }

    free(smooth_tgt);

    if (touched > 0u) {
        rig->mesh_dirty_mask |= 1u;
        vp->stroke_dirty = true;
        vp->last_touched_verts = touched;
    }
    return touched;
}

bool ed_vpaint_stroke_end(EdVpaint *vp, EdRig *rig) {
    if (!vp || !vp->stroking) return false;
    bool was_dirty = vp->stroke_dirty;
    if (was_dirty && vp->stroke_before && vp_rig_has_lod0(rig) &&
        vp->snap_vert_count == rig->lods[0].vert_count) {
        (void)vp_push_undo_attrs(vp, rig, vp->stroke_before);
    }
    vp->stroking     = false;
    vp->stroke_dirty = false;
    return was_dirty;
}

void ed_vpaint_stroke_cancel(EdVpaint *vp, EdRig *rig) {
    if (!vp || !vp->stroking) return;
    if (vp->stroke_dirty && vp->stroke_before && vp_rig_has_lod0(rig) &&
        vp->snap_vert_count == rig->lods[0].vert_count) {
        vp_restore_attrs(&rig->lods[0], vp->stroke_before);
        rig->mesh_dirty_mask |= 1u;
    }
    vp->stroking     = false;
    vp->stroke_dirty = false;
}

/* -------------------------------------------------------------------------- */
/* 6. Global 1-Click Operations                                               */
/* -------------------------------------------------------------------------- */

uint32_t ed_vpaint_apply_darken_grit(EdRig *rig, float amount) {
    if (!vp_rig_has_lod0(rig)) return 0u;
    EdLodMesh *m = &rig->lods[0];
    float amt = vp_clampf(amount, 0.02f, 0.75f);
    const float inv255 = 1.0f / 255.0f;
    uint32_t changed = 0u;

    for (uint32_t v = 0u; v < m->vert_count; ++v) {
        EdLodVert *lv = &m->verts[v];
        /* Spare glowing ember / magma weakpoints so silhouettes stay fiery */
        float emis = (float)lv->meta[2] * inv255;
        float glow_mask = 1.0f - vp_clampf(emis * 0.85f, 0.0f, 0.85f);
        if (lv->meta[0] == ED_VP_MAT_EMBER || lv->meta[0] == ED_VP_MAT_MAGMA_WEAKPT) {
            glow_mask *= 0.35f;
        }
        float ao   = vp_clampf(lv->pos_ao[3], 0.1f, 1.0f);
        float grit = vp_hash3(lv->pos_ao[0], lv->pos_ao[1], lv->pos_ao[2]); /* [0,1] */
        float k    = amt * glow_mask;
        /* Darken slightly more in crevices + deterministic micro-grit */
        float shade = 1.0f - k * (0.70f + 0.55f * (1.0f - ao) + 0.45f * (grit - 0.5f));
        shade = vp_clampf(shade, 0.15f, 1.05f);

        bool mod = false;
        for (int c = 0; c < 3; ++c) {
            float cur = (float)lv->color_rgba[c] * inv255;
            uint8_t nv = vp_u8(cur * shade);
            if (nv != lv->color_rgba[c]) { lv->color_rgba[c] = nv; mod = true; }
        }
        /* Push roughness slightly toward weathered matte */
        float ro = (float)lv->color_rgba[3] * inv255;
        uint8_t nr = vp_u8(ro + k * (0.28f + 0.22f * grit) * (1.0f - ro));
        if (nr != lv->color_rgba[3]) { lv->color_rgba[3] = nr; mod = true; }

        if (mod) changed++;
    }
    if (changed > 0u) rig->mesh_dirty_mask |= 1u;
    return changed;
}

uint32_t ed_vpaint_apply_brighten(EdRig *rig, float amount) {
    if (!vp_rig_has_lod0(rig)) return 0u;
    EdLodMesh *m = &rig->lods[0];
    float amt = vp_clampf(amount, 0.02f, 0.75f);
    const float inv255 = 1.0f / 255.0f;
    uint32_t changed = 0u;

    for (uint32_t v = 0u; v < m->vert_count; ++v) {
        EdLodVert *lv = &m->verts[v];
        bool mod = false;
        for (int c = 0; c < 3; ++c) {
            float cur = (float)lv->color_rgba[c] * inv255;
            /* Soft screen + multiplicative lift preserves hue without clipping flat */
            float lifted = cur * (1.0f + amt * 0.65f) + (1.0f - cur) * (amt * 0.16f);
            uint8_t nv = vp_u8(lifted);
            if (nv != lv->color_rgba[c]) { lv->color_rgba[c] = nv; mod = true; }
        }
        if (mod) changed++;
    }
    if (changed > 0u) rig->mesh_dirty_mask |= 1u;
    return changed;
}

uint32_t ed_vpaint_recalc_crevice_ao(EdRig *rig, float strength, bool tint_rgb) {
    if (!vp_rig_has_lod0(rig)) return 0u;
    EdLodMesh *m = &rig->lods[0];
    uint32_t vc = m->vert_count;
    float str = vp_clampf(strength, 0.05f, 2.5f);

    float *conc = (float *)calloc((size_t)vc, sizeof(float));
    float *cnt  = (float *)calloc((size_t)vc, sizeof(float));
    float *ao_b = (float *)calloc((size_t)vc, sizeof(float));
    if (!conc || !cnt || !ao_b) {
        free(conc); free(cnt); free(ao_b);
        return 0u;
    }

    float min_y = FLT_MAX, max_y = -FLT_MAX;
    for (uint32_t v = 0u; v < vc; ++v) {
        float y = m->verts[v].pos_ao[1];
        if (y < min_y) min_y = y;
        if (y > max_y) max_y = y;
    }
    float span_y = fmaxf(0.05f, max_y - min_y);

    const EdWeldGraph *w = rig->weld;
    if (w && w->v_count == vc && w->w_count > 0u && w->v_to_w && w->adj_off && w->adj_nbr && w->pos4) {
        for (uint32_t v = 0u; v < vc; ++v) {
            uint32_t wi = w->v_to_w[v];
            if (wi >= w->w_count) continue;
            const EdLodVert *lv = &m->verts[v];
            float n[4] = { lv->nrm[0], lv->nrm[1], lv->nrm[2], 0.0f };
            vp_norm4(n);
            const float *pi = &w->pos4[wi * 4u];
            uint32_t a0 = w->adj_off[wi], a1 = w->adj_off[wi + 1u];
            for (uint32_t e = a0; e < a1; ++e) {
                uint32_t nb = w->adj_nbr[e];
                if (nb >= w->w_count) continue;
                const float *pj = &w->pos4[nb * 4u];
                float d[4] = { pj[0] - pi[0], pj[1] - pi[1], pj[2] - pi[2], 0.0f };
                float l2 = vp_dot3(d, d);
                if (l2 < 1e-10f) continue;
                float inv = 1.0f / sqrtf(l2);
                d[0] *= inv; d[1] *= inv; d[2] *= inv;
                /* Positive dot => neighbor curves above tangent plane (concave crevice) */
                float c = vp_dot3(n, d);
                conc[v] += c;
                cnt[v]  += 1.0f;
            }
        }
    } else if (m->indices) {
        uint32_t tc = m->index_count / 3u;
        for (uint32_t t = 0u; t < tc; ++t) {
            uint32_t tri[3] = {
                m->indices[t * 3u + 0u],
                m->indices[t * 3u + 1u],
                m->indices[t * 3u + 2u]
            };
            if (tri[0] >= vc || tri[1] >= vc || tri[2] >= vc) continue;
            for (int a = 0; a < 3; ++a) {
                uint32_t va = tri[a];
                const EdLodVert *la = &m->verts[va];
                for (int b = 0; b < 3; ++b) {
                    if (a == b) continue;
                    const EdLodVert *lb = &m->verts[tri[b]];
                    float d[4] = {
                        lb->pos_ao[0] - la->pos_ao[0],
                        lb->pos_ao[1] - la->pos_ao[1],
                        lb->pos_ao[2] - la->pos_ao[2],
                        0.0f
                    };
                    float l2 = vp_dot3(d, d);
                    if (l2 < 1e-10f) continue;
                    float inv = 1.0f / sqrtf(l2);
                    d[0] *= inv; d[1] *= inv; d[2] *= inv;
                    conc[va] += vp_dot3(la->nrm, d);
                    cnt[va]  += 1.0f;
                }
            }
        }
    }

    for (uint32_t v = 0u; v < vc; ++v) {
        const EdLodVert *lv = &m->verts[v];
        float mean_c = cnt[v] > 0.0f ? (conc[v] / cnt[v]) : 0.0f;
        /* Concave (mean_c > 0) darkens strongly; convex ridges stay crisp & bright */
        float cavity = vp_clampf(1.0f - fmaxf(0.0f, mean_c) * 1.85f * str +
                                 fmaxf(0.0f, -mean_c) * 0.20f, 0.12f, 1.0f);
        /* Gentle hemisphere + ground-contact occlusion */
        float hemi   = 0.78f + 0.22f * vp_clampf(0.5f + 0.5f * lv->nrm[1], 0.0f, 1.0f);
        float h_norm = vp_clampf((lv->pos_ao[1] - min_y) / (span_y * 0.22f), 0.0f, 1.0f);
        float ground = 0.72f + 0.28f * h_norm;
        float ao     = vp_lerpf(1.0f, cavity * hemi * ground, vp_clampf(str, 0.0f, 1.25f));
        ao_b[v]      = vp_clampf(ao, 0.08f, 1.0f);
    }

    /* One light Laplacian smoothing pass over triangle edges to remove faceting */
    if (m->indices && m->index_count >= 3u) {
        memset(conc, 0, (size_t)vc * sizeof(float));
        memset(cnt,  0, (size_t)vc * sizeof(float));
        for (uint32_t v = 0u; v < vc; ++v) { conc[v] = ao_b[v] * 2.0f; cnt[v] = 2.0f; }
        uint32_t tc = m->index_count / 3u;
        for (uint32_t t = 0u; t < tc; ++t) {
            uint32_t i0 = m->indices[t * 3u + 0u];
            uint32_t i1 = m->indices[t * 3u + 1u];
            uint32_t i2 = m->indices[t * 3u + 2u];
            if (i0 >= vc || i1 >= vc || i2 >= vc) continue;
            conc[i0] += ao_b[i1] + ao_b[i2]; cnt[i0] += 2.0f;
            conc[i1] += ao_b[i0] + ao_b[i2]; cnt[i1] += 2.0f;
            conc[i2] += ao_b[i0] + ao_b[i1]; cnt[i2] += 2.0f;
        }
        for (uint32_t v = 0u; v < vc; ++v) {
            ao_b[v] = vp_clampf(conc[v] / cnt[v], 0.08f, 1.0f);
        }
    }

    const float inv255 = 1.0f / 255.0f;
    for (uint32_t v = 0u; v < vc; ++v) {
        EdLodVert *lv = &m->verts[v];
        float ao = ao_b[v];
        lv->pos_ao[3] = ao;
        if (tint_rgb && lv->meta[2] < 160u) {
            float mult = vp_lerpf(1.0f, ao, vp_clampf(0.35f * str, 0.0f, 0.65f));
            for (int c = 0; c < 3; ++c) {
                lv->color_rgba[c] = vp_u8(((float)lv->color_rgba[c] * inv255) * mult);
            }
        }
    }

    free(conc);
    free(cnt);
    free(ao_b);
    rig->mesh_dirty_mask |= 1u;
    return vc;
}

/* -------------------------------------------------------------------------- */
/* 7. Flat Binary BVH for LOD0 -> LOD1/LOD2 Barycentric Propagation           */
/* -------------------------------------------------------------------------- */

typedef struct VpBvhNode {
    float    bmin[4];
    float    bmax[4];
    uint32_t left_or_first; /* leaf: first index in tri_ids; inner: left child (right = left+1) */
    uint32_t count;         /* 0 => inner node, >0 => leaf tri count */
    uint32_t pad0, pad1;
} VpBvhNode;

typedef struct VpBvh {
    VpBvhNode       *nodes;
    uint32_t        *tri_ids;
    float           *centroids4;
    const EdLodMesh *mesh;
    uint32_t         node_count;
    uint32_t         node_cap;
} VpBvh;

static void vp_bvh_compute_bounds(const VpBvh *bvh, uint32_t first, uint32_t count,
                                  float bmin[4], float bmax[4]) {
    bmin[0] = bmin[1] = bmin[2] =  FLT_MAX; bmin[3] = 0.0f;
    bmax[0] = bmax[1] = bmax[2] = -FLT_MAX; bmax[3] = 0.0f;
    const EdLodMesh *m = bvh->mesh;
    for (uint32_t i = 0u; i < count; ++i) {
        uint32_t t = bvh->tri_ids[first + i];
        for (uint32_t k = 0u; k < 3u; ++k) {
            const float *p = m->verts[m->indices[t * 3u + k]].pos_ao;
            for (int c = 0; c < 3; ++c) {
                if (p[c] < bmin[c]) bmin[c] = p[c];
                if (p[c] > bmax[c]) bmax[c] = p[c];
            }
        }
    }
}

static void vp_bvh_subdivide(VpBvh *bvh, uint32_t node_idx, uint32_t depth) {
    VpBvhNode *n = &bvh->nodes[node_idx];
    if (n->count <= 4u || depth >= 24u || bvh->node_count + 2u > bvh->node_cap) return;

    float ex = n->bmax[0] - n->bmin[0];
    float ey = n->bmax[1] - n->bmin[1];
    float ez = n->bmax[2] - n->bmin[2];
    int axis = 0;
    if (ey > ex && ey >= ez) axis = 1;
    else if (ez > ex && ez > ey) axis = 2;

    float split = 0.5f * (n->bmin[axis] + n->bmax[axis]);
    uint32_t i = n->left_or_first;
    uint32_t j = i + n->count - 1u;
    while (i <= j) {
        uint32_t ti = bvh->tri_ids[i];
        if (bvh->centroids4[ti * 4u + (uint32_t)axis] < split) {
            i++;
        } else {
            uint32_t tmp = bvh->tri_ids[i];
            bvh->tri_ids[i] = bvh->tri_ids[j];
            bvh->tri_ids[j] = tmp;
            if (j == 0u) break;
            j--;
        }
    }

    uint32_t left_count = i - n->left_or_first;
    if (left_count == 0u || left_count == n->count) {
        left_count = n->count / 2u;
    }
    uint32_t right_count = n->count - left_count;
    uint32_t first = n->left_or_first;

    uint32_t left_idx  = bvh->node_count++;
    uint32_t right_idx = bvh->node_count++;

    bvh->nodes[left_idx].left_or_first  = first;
    bvh->nodes[left_idx].count          = left_count;
    vp_bvh_compute_bounds(bvh, first, left_count,
                          bvh->nodes[left_idx].bmin, bvh->nodes[left_idx].bmax);

    bvh->nodes[right_idx].left_or_first = first + left_count;
    bvh->nodes[right_idx].count         = right_count;
    vp_bvh_compute_bounds(bvh, first + left_count, right_count,
                          bvh->nodes[right_idx].bmin, bvh->nodes[right_idx].bmax);

    bvh->nodes[node_idx].left_or_first = left_idx;
    bvh->nodes[node_idx].count         = 0u;

    vp_bvh_subdivide(bvh, left_idx, depth + 1u);
    vp_bvh_subdivide(bvh, right_idx, depth + 1u);
}

static inline float vp_aabb_dist2(const float p[4], const float bmin[4], const float bmax[4]) {
    float d2 = 0.0f;
    for (int c = 0; c < 3; ++c) {
        float v = p[c];
        if (v < bmin[c]) { float d = bmin[c] - v; d2 += d * d; }
        else if (v > bmax[c]) { float d = v - bmax[c]; d2 += d * d; }
    }
    return d2;
}

static bool vp_bvh_closest(const VpBvh *bvh, const float p[4],
                           uint32_t *out_tri, float out_bary[4]) {
    if (!bvh || bvh->node_count == 0u) return false;
    uint32_t stack[64];
    uint32_t sp = 0u;
    stack[sp++] = 0u;

    float best_d2 = FLT_MAX;
    uint32_t best_tri = UINT32_MAX;
    float best_bary[4] = { 1.0f, 0.0f, 0.0f, 0.0f };
    const EdLodMesh *m = bvh->mesh;

    while (sp > 0u) {
        const VpBvhNode *n = &bvh->nodes[stack[--sp]];
        if (vp_aabb_dist2(p, n->bmin, n->bmax) >= best_d2) continue;
        if (n->count > 0u) {
            for (uint32_t i = 0u; i < n->count; ++i) {
                uint32_t t = bvh->tri_ids[n->left_or_first + i];
                const float *a = m->verts[m->indices[t * 3u + 0u]].pos_ao;
                const float *b = m->verts[m->indices[t * 3u + 1u]].pos_ao;
                const float *c = m->verts[m->indices[t * 3u + 2u]].pos_ao;
                float bary[4];
                float d2 = vp_closest_pt_tri(p, a, b, c, bary);
                if (d2 < best_d2) {
                    best_d2 = d2;
                    best_tri = t;
                    memcpy(best_bary, bary, sizeof(bary));
                }
            }
        } else {
            uint32_t li = n->left_or_first;
            uint32_t ri = li + 1u;
            float dl = vp_aabb_dist2(p, bvh->nodes[li].bmin, bvh->nodes[li].bmax);
            float dr = vp_aabb_dist2(p, bvh->nodes[ri].bmin, bvh->nodes[ri].bmax);
            /* Push farther child first so nearer is popped first */
            if (dl < dr) {
                if (dr < best_d2 && sp < 64u) stack[sp++] = ri;
                if (dl < best_d2 && sp < 64u) stack[sp++] = li;
            } else {
                if (dl < best_d2 && sp < 64u) stack[sp++] = li;
                if (dr < best_d2 && sp < 64u) stack[sp++] = ri;
            }
        }
    }
    if (best_tri == UINT32_MAX) return false;
    *out_tri = best_tri;
    memcpy(out_bary, best_bary, sizeof(best_bary));
    return true;
}

uint32_t ed_vpaint_propagate_lods(EdRig *rig, uint32_t chan_mask) {
    if (!vp_rig_has_lod0(rig) || chan_mask == 0u) return 0u;
    const EdLodMesh *src = &rig->lods[0];

    /* Build temporary BVH over valid LOD0 triangles */
    VpBvh bvh;
    memset(&bvh, 0, sizeof(bvh));
    bvh.mesh = src;
    uint32_t raw_tris = (src->indices && src->index_count >= 3u) ? (src->index_count / 3u) : 0u;
    if (raw_tris > 0u) {
        bvh.tri_ids    = (uint32_t *)malloc((size_t)raw_tris * sizeof(uint32_t));
        bvh.centroids4 = (float *)malloc((size_t)raw_tris * 4u * sizeof(float));
        bvh.node_cap   = raw_tris * 2u + 1u;
        bvh.nodes      = (VpBvhNode *)calloc((size_t)bvh.node_cap, sizeof(VpBvhNode));
        if (bvh.tri_ids && bvh.centroids4 && bvh.nodes) {
            uint32_t valid_tris = 0u;
            for (uint32_t t = 0u; t < raw_tris; ++t) {
                uint32_t i0 = src->indices[t * 3u + 0u];
                uint32_t i1 = src->indices[t * 3u + 1u];
                uint32_t i2 = src->indices[t * 3u + 2u];
                if (i0 >= src->vert_count || i1 >= src->vert_count || i2 >= src->vert_count) continue;
                bvh.tri_ids[valid_tris++] = t;
                const float *p0 = src->verts[i0].pos_ao;
                const float *p1 = src->verts[i1].pos_ao;
                const float *p2 = src->verts[i2].pos_ao;
                bvh.centroids4[t * 4u + 0u] = (p0[0] + p1[0] + p2[0]) * (1.0f / 3.0f);
                bvh.centroids4[t * 4u + 1u] = (p0[1] + p1[1] + p2[1]) * (1.0f / 3.0f);
                bvh.centroids4[t * 4u + 2u] = (p0[2] + p1[2] + p2[2]) * (1.0f / 3.0f);
                bvh.centroids4[t * 4u + 3u] = 1.0f;
            }
            if (valid_tris > 0u) {
                bvh.node_count = 1u;
                bvh.nodes[0].left_or_first = 0u;
                bvh.nodes[0].count = valid_tris;
                vp_bvh_compute_bounds(&bvh, 0u, valid_tris, bvh.nodes[0].bmin, bvh.nodes[0].bmax);
                vp_bvh_subdivide(&bvh, 0u, 0u);
            }
        }
    }

    const float inv255 = 1.0f / 255.0f;
    uint32_t total_updated = 0u;

    for (uint32_t lod = 1u; lod < BCR_LOD_COUNT; ++lod) {
        EdLodMesh *dst = &rig->lods[lod];
        if (!dst->verts || dst->vert_count == 0u) continue;

        for (uint32_t v = 0u; v < dst->vert_count; ++v) {
            EdLodVert *dv = &dst->verts[v];
            uint32_t tri = 0u;
            float b[4] = { 1.0f, 0.0f, 0.0f, 0.0f };

            if (bvh.node_count > 0u && vp_bvh_closest(&bvh, dv->pos_ao, &tri, b)) {
                const EdLodVert *v0 = &src->verts[src->indices[tri * 3u + 0u]];
                const EdLodVert *v1 = &src->verts[src->indices[tri * 3u + 1u]];
                const EdLodVert *v2 = &src->verts[src->indices[tri * 3u + 2u]];

                if (chan_mask & ED_VP_CHAN_COLOR) {
                    for (int c = 0; c < 3; ++c) {
                        float lin = b[0] * vp_srgb_to_lin((float)v0->color_rgba[c] * inv255) +
                                    b[1] * vp_srgb_to_lin((float)v1->color_rgba[c] * inv255) +
                                    b[2] * vp_srgb_to_lin((float)v2->color_rgba[c] * inv255);
                        dv->color_rgba[c] = vp_u8(vp_lin_to_srgb(lin));
                    }
                }
                if (chan_mask & ED_VP_CHAN_ROUGHNESS) {
                    float ro = (b[0] * (float)v0->color_rgba[3] +
                                b[1] * (float)v1->color_rgba[3] +
                                b[2] * (float)v2->color_rgba[3]) * inv255;
                    dv->color_rgba[3] = vp_u8(ro);
                }
                if (chan_mask & ED_VP_CHAN_EMISSIVE) {
                    float em = (b[0] * (float)v0->meta[2] +
                                b[1] * (float)v1->meta[2] +
                                b[2] * (float)v2->meta[2]) * inv255;
                    dv->meta[2] = vp_u8(em);
                }
                if (chan_mask & ED_VP_CHAN_MAT_ID) {
                    dv->meta[0] = vp_dominant_mat_id(v0->meta[0], v1->meta[0], v2->meta[0], b);
                }
                if (chan_mask & ED_VP_CHAN_AO) {
                    dv->pos_ao[3] = vp_clampf(b[0] * v0->pos_ao[3] +
                                              b[1] * v1->pos_ao[3] +
                                              b[2] * v2->pos_ao[3], 0.0f, 1.0f);
                }
            } else {
                /* Nearest-vertex fallback */
                float best_d2 = FLT_MAX;
                uint32_t best_v = 0u;
                for (uint32_t sv = 0u; sv < src->vert_count; ++sv) {
                    float dx = src->verts[sv].pos_ao[0] - dv->pos_ao[0];
                    float dy = src->verts[sv].pos_ao[1] - dv->pos_ao[1];
                    float dz = src->verts[sv].pos_ao[2] - dv->pos_ao[2];
                    float d2 = dx * dx + dy * dy + dz * dz;
                    if (d2 < best_d2) { best_d2 = d2; best_v = sv; }
                }
                const EdLodVert *sv = &src->verts[best_v];
                if (chan_mask & ED_VP_CHAN_COLOR) {
                    dv->color_rgba[0] = sv->color_rgba[0];
                    dv->color_rgba[1] = sv->color_rgba[1];
                    dv->color_rgba[2] = sv->color_rgba[2];
                }
                if (chan_mask & ED_VP_CHAN_ROUGHNESS) dv->color_rgba[3] = sv->color_rgba[3];
                if (chan_mask & ED_VP_CHAN_EMISSIVE)  dv->meta[2]       = sv->meta[2];
                if (chan_mask & ED_VP_CHAN_MAT_ID)    dv->meta[0]       = sv->meta[0];
                if (chan_mask & ED_VP_CHAN_AO)        dv->pos_ao[3]     = sv->pos_ao[3];
            }
            total_updated++;
        }
        rig->mesh_dirty_mask |= (1u << lod);
    }

    free(bvh.nodes);
    free(bvh.centroids4);
    free(bvh.tri_ids);
    return total_updated;
}

/* -------------------------------------------------------------------------- */
/* 8. Viewport Interaction & 3D Brush Cursor                                  */
/* -------------------------------------------------------------------------- */

uint32_t ed_vpaint_update_viewport(EdVpaint *vp, EdRig *rig,
                                   const EdPoseSample *pose,
                                   const EdInput *in,
                                   const float ro_m[4], const float rd_m[4],
                                   float dt, bool allow_hit) {
    if (!vp) return ED_VP_ACT_NONE;
    if (!vp->enabled || !vp_rig_has_lod0(rig) || !in) {
        if (vp->stroking) ed_vpaint_stroke_end(vp, rig);
        vp->hover.valid = 0u;
        return ED_VP_ACT_NONE;
    }

    uint32_t act = ED_VP_ACT_NONE;

    /* `[` / `]` brush radius adjust when not typing */
    if (!ed_ui_is_text_active() && (in->mods & (ED_MOD_CMD | ED_MOD_CTRL | ED_MOD_OPT)) == 0u) {
        if (ed_ui_key_pressed(in, ED_KEY_LBRACKET)) {
            vp->radius_m = vp_clampf(vp->radius_m * 0.82f, ED_VP_RADIUS_MIN_M, ED_VP_RADIUS_MAX_M);
        }
        if (ed_ui_key_pressed(in, ED_KEY_RBRACKET)) {
            vp->radius_m = vp_clampf(vp->radius_m * 1.22f, ED_VP_RADIUS_MIN_M, ED_VP_RADIUS_MAX_M);
        }
        if (vp->stroking && ed_ui_key_pressed(in, ED_KEY_ESC)) {
            ed_vpaint_stroke_cancel(vp, rig);
            return ED_VP_ACT_MESH_CHANGED;
        }
    }

    bool nav_mod = (in->mods & (ED_MOD_OPT | ED_MOD_CMD | ED_MOD_CTRL)) != 0u;
    bool hit = false;
    if ((allow_hit && !nav_mod) || vp->stroking) {
        hit = ed_vpaint_raycast(rig, pose, vp->stroking ? vp : NULL, ro_m, rd_m, &vp->hover);
    } else {
        vp->hover.valid = 0u;
    }

    if (hit) {
        ed_ui_set_cursor_hint(ED_CURSOR_CROSSHAIR);
    }

    if (in->focus_lost || ((in->buttons & ED_MB_LEFT) == 0u && vp->stroking)) {
        if (ed_vpaint_stroke_end(vp, rig)) {
            act |= ED_VP_ACT_STROKE_END;
            if (vp->auto_propagate_lods) {
                vp->last_propagated_verts = ed_vpaint_propagate_lods(rig, ED_VP_CHAN_ALL);
                act |= ED_VP_ACT_LODS_PROPAGATED | ED_VP_ACT_MESH_CHANGED;
            }
        }
        return act;
    }

    if (!vp->stroking && allow_hit && !nav_mod && hit && (in->pressed & ED_MB_LEFT) != 0u) {
        if (vp->mode == ED_VP_MODE_EYEDROPPER) {
            if (ed_vpaint_sample_hit(vp, rig, &vp->hover)) {
                act |= ED_VP_ACT_SAMPLED;
            }
        } else if (ed_vpaint_stroke_begin(vp, rig, pose)) {
            act |= ED_VP_ACT_STROKE_BEGIN;
            if (ed_vpaint_stroke_apply(vp, rig, pose, &vp->hover, 0.0f) > 0u) {
                act |= ED_VP_ACT_MESH_CHANGED;
            }
        }
    } else if (vp->stroking && hit && (in->buttons & ED_MB_LEFT) != 0u) {
        if (ed_vpaint_stroke_apply(vp, rig, pose, &vp->hover, dt) > 0u) {
            act |= ED_VP_ACT_MESH_CHANGED;
        }
    }

    return act;
}

static uint32_t vp_cursor_color(const EdVpaint *vp) {
    switch (vp->mode) {
        case ED_VP_MODE_COLOR:
        case ED_VP_MODE_TINT:
            return vp_pack_argb(vp->color_srgb[0], vp->color_srgb[1], vp->color_srgb[2], 0.95f);
        case ED_VP_MODE_ROUGHNESS:
            return vp_pack_argb(vp->roughness, vp->roughness, vp->roughness, 0.95f);
        case ED_VP_MODE_EMISSIVE:
            return 0xFFFF8C1Au;
        case ED_VP_MODE_MAT_ID:
            return k_vp_mat_tint[vp->mat_id < ED_VP_MAT_COUNT ? vp->mat_id : 0u];
        case ED_VP_MODE_SMOOTH:
            return 0xFF38BDF8u;
        case ED_VP_MODE_EYEDROPPER:
            return ED_COL_GOLD;
        default:
            return ED_COL_ACCENT;
    }
}

void ed_vpaint_draw_cursor_3d(const EdVpaint *vp,
                              const float world_offset_or_null[4],
                              float world_scale) {
    if (!vp || !vp->enabled || !vp->hover.valid) return;
    float s = (isfinite(world_scale) && world_scale > 1e-4f) ? world_scale : 1.0f;
    float ox = world_offset_or_null ? world_offset_or_null[0] : 0.0f;
    float oy = world_offset_or_null ? world_offset_or_null[1] : 0.0f;
    float oz = world_offset_or_null ? world_offset_or_null[2] : 0.0f;

    float c[4] = {
        ox + vp->hover.pos_m[0] * s + vp->hover.nrm_m[0] * 0.004f,
        oy + vp->hover.pos_m[1] * s + vp->hover.nrm_m[1] * 0.004f,
        oz + vp->hover.pos_m[2] * s + vp->hover.nrm_m[2] * 0.004f,
        1.0f
    };
    float r_out = vp->radius_m * s;
    float r_in  = r_out * (1.0f - vp_clampf(vp->falloff, 0.0f, 1.0f));
    uint32_t col = vp_cursor_color(vp);

    ed_gizmo_ring(c, vp->hover.nrm_m, r_out, 0xCCFFFFFFu, 1.75f, false);
    if (r_in > 0.005f && r_in < r_out * 0.96f) {
        ed_gizmo_ring(c, vp->hover.nrm_m, r_in, col, 1.25f, false);
    } else {
        ed_gizmo_ring(c, vp->hover.nrm_m, r_out * 0.92f, col, 1.25f, false);
    }

    float tip[4] = {
        c[0] + vp->hover.nrm_m[0] * fminf(0.08f, r_out * 0.45f),
        c[1] + vp->hover.nrm_m[1] * fminf(0.08f, r_out * 0.45f),
        c[2] + vp->hover.nrm_m[2] * fminf(0.08f, r_out * 0.45f),
        1.0f
    };
    ed_gizmo_line(c, tip, col, 1.5f, false);

    if (vp->mirror_x && vp->mode != ED_VP_MODE_EYEDROPPER) {
        float mc[4] = {
            ox - vp->hover.pos_m[0] * s - vp->hover.nrm_m[0] * 0.004f,
            oy + vp->hover.pos_m[1] * s + vp->hover.nrm_m[1] * 0.004f,
            oz + vp->hover.pos_m[2] * s + vp->hover.nrm_m[2] * 0.004f,
            1.0f
        };
        float mn[4] = { -vp->hover.nrm_m[0], vp->hover.nrm_m[1], vp->hover.nrm_m[2], 0.0f };
        ed_gizmo_ring(mc, mn, r_out, ed_col_with_alpha(col, 0.55f), 1.25f, false);
    }
}

/* -------------------------------------------------------------------------- */
/* 9. Compact Embeddable Panel (Animate -> Tools)                             */
/* -------------------------------------------------------------------------- */

static inline void vp_notify_before(const EdVpaintPanelCtx *ctx, const char *label) {
    if (ctx && ctx->on_before_edit) ctx->on_before_edit(ctx->user, label);
}

static inline void vp_notify_after(const EdVpaintPanelCtx *ctx, const char *label) {
    if (ctx && ctx->on_after_edit) ctx->on_after_edit(ctx->user, label);
}

uint32_t ed_vpaint_draw_panel(EdVpaint *vp, EdRig *rig,
                              const EdVpaintPanelCtx *ctx) {
    if (!vp) return ED_VP_ACT_NONE;
    uint32_t act = ED_VP_ACT_NONE;
    bool def_open  = ctx ? ctx->default_open : true;
    bool show_bake = ctx ? ctx->show_bake_button : true;
    bool has_mesh  = vp_rig_has_lod0(rig);

    ed_ui_push_id_str("ed_vpaint");
    if (!ed_ui_section("Vertex Paint (LOD0)", def_open)) {
        ed_ui_pop_id();
        return act;
    }

    /* Enable toggle + Undo / Redo */
    {
        static const float rw[3] = { 1.0f, 0.34f, 0.34f };
        ed_ui_row_begin(3, rw);
        if (ed_ui_toggle("Paint 3D", &vp->enabled)) {
            if (!vp->enabled && vp->stroking) ed_vpaint_stroke_end(vp, rig);
            act |= ED_VP_ACT_TOGGLED;
        }
        bool cu = ed_vpaint_can_undo(vp, rig);
        bool cr = ed_vpaint_can_redo(vp, rig);
        if (ed_ui_button("Undo", cu ? ED_BTN_DEFAULT : ED_BTN_GHOST) && cu) {
            vp_notify_before(ctx, "Vertex Paint Undo");
            if (ed_vpaint_undo(vp, rig)) {
                act |= ED_VP_ACT_UNDO_REDO | ED_VP_ACT_MESH_CHANGED;
            }
            vp_notify_after(ctx, "Vertex Paint Undo");
        }
        if (ed_ui_button("Redo", cr ? ED_BTN_DEFAULT : ED_BTN_GHOST) && cr) {
            vp_notify_before(ctx, "Vertex Paint Redo");
            if (ed_vpaint_redo(vp, rig)) {
                act |= ED_VP_ACT_UNDO_REDO | ED_VP_ACT_MESH_CHANGED;
            }
            vp_notify_after(ctx, "Vertex Paint Redo");
        }
        ed_ui_row_end();
    }

    if (!has_mesh) {
        ed_ui_label("No creature LOD0 loaded.", ED_FONT_UI_SM, ED_COL_TEXT_MUTED);
        ed_ui_pop_id();
        return act;
    }

    /* Brush mode chips (4 + 3 compact rows) */
    ed_ui_push_id_str("modes");
    ed_ui_row_begin(4, NULL);
    for (uint32_t i = 0u; i < 4u; ++i) {
        if (ed_ui_chip(k_vp_mode_short[i], (uint32_t)vp->mode == i)) {
            vp->mode = (EdVpaintMode)i;
        }
        if (ed_ui_is_item_hovered()) ed_ui_tooltip(k_vp_mode_labels[i]);
    }
    ed_ui_row_end();
    ed_ui_row_begin(3, NULL);
    for (uint32_t i = 4u; i < ED_VP_MODE_COUNT; ++i) {
        if (ed_ui_chip(k_vp_mode_short[i], (uint32_t)vp->mode == i)) {
            vp->mode = (EdVpaintMode)i;
        }
        if (ed_ui_is_item_hovered()) ed_ui_tooltip(k_vp_mode_labels[i]);
    }
    ed_ui_row_end();
    ed_ui_pop_id();

    /* Brush parameters */
    ed_ui_slider_f32("Radius", &vp->radius_m,
                     ED_VP_RADIUS_MIN_M, ED_VP_RADIUS_MAX_M, "%.2f m", ED_VP_RADIUS_DEFAULT_M);
    ed_ui_slider_f32("Strength", &vp->strength, 0.02f, 1.0f, "%.2f", 0.65f);
    ed_ui_slider_f32("Falloff", &vp->falloff, 0.0f, 1.0f, "%.2f", 0.55f);

    ed_ui_row_begin(2, NULL);
    ed_ui_checkbox("X-Symmetry", &vp->mirror_x);
    ed_ui_checkbox("Front Only", &vp->front_faces_only);
    ed_ui_row_end();

    /* Active channel controls */
    if (ed_ui_color_edit("Color (sRGB)", vp->color_srgb, false) & ED_EDIT_CHANGED) {
        vp->color_srgb[3] = 1.0f;
        vp->active_swatch = -1;
    }

    /* 9 curated 1-click palette swatches */
    {
        EdRect strip = ed_ui_next_rect(22.0f);
        float gap = 3.0f;
        float sw_w = (strip.w - gap * (float)(ED_VP_SWATCH_COUNT - 1u)) / (float)ED_VP_SWATCH_COUNT;
        if (sw_w > 4.0f) {
            for (uint32_t i = 0u; i < ED_VP_SWATCH_COUNT; ++i) {
                EdRect sr = { strip.x + (float)i * (sw_w + gap), strip.y + 1.0f, sw_w, strip.h - 2.0f };
                char id_buf[16];
                snprintf(id_buf, sizeof(id_buf), "##sw%u", i);
                if (ed_ui_button_at(sr, id_buf, ED_BTN_GHOST)) {
                    ed_vpaint_apply_swatch(vp, i, vp->swatch_sets_pbr);
                }
                bool hov = ed_ui_is_item_hovered();
                bool sel = (vp->active_swatch == (int32_t)i);
                uint32_t bdr = sel ? ED_COL_GOLD : (hov ? 0xCCFFFFFFu : 0x33FFFFFFu);
                float bw = sel ? 1.75f : (hov ? 1.25f : 0.75f);
                ed_ui_draw_rect(sr, 3.0f, k_vp_swatches[i].argb, bdr, bw);
                if (hov) ed_ui_tooltip(k_vp_swatches[i].name);
            }
        }
        ed_ui_checkbox("Swatch syncs PBR & MatID", &vp->swatch_sets_pbr);
    }

    ed_ui_slider_f32("Roughness", &vp->roughness, 0.0f, 1.0f, "%.2f", 0.65f);
    ed_ui_slider_f32("Emissive", &vp->emissive, 0.0f, 1.0f, "%.2f", 0.0f);

    /* Material ID picker (0..4) */
    ed_ui_label_fmt(ED_FONT_UI_SM, ED_COL_TEXT_MUTED,
                    "MAT ID  ·  %s", ed_vpaint_mat_label(vp->mat_id));
    ed_ui_push_id_str("matids");
    ed_ui_row_begin((int)ED_VP_MAT_COUNT, NULL);
    for (uint32_t i = 0u; i < ED_VP_MAT_COUNT; ++i) {
        if (ed_ui_chip(k_vp_mat_short[i], vp->mat_id == (uint8_t)i)) {
            vp->mat_id = (uint8_t)i;
        }
        if (ed_ui_is_item_hovered()) ed_ui_tooltip(k_vp_mat_labels[i]);
    }
    ed_ui_row_end();
    ed_ui_pop_id();

    ed_ui_separator();

    /* 1-click global adjustments */
    ed_ui_row_begin(2, NULL);
    if (ed_ui_button("Darken / Grit", ED_BTN_DEFAULT)) {
        vp_notify_before(ctx, "Darken / Grit");
        (void)ed_vpaint_push_undo(vp, rig);
        uint32_t n = ed_vpaint_apply_darken_grit(rig, vp->grit_amount);
        if (n > 0u) {
            act |= ED_VP_ACT_MESH_CHANGED;
            ed_ui_toast(ED_TOAST_INFO, "Darken / Grit: %u verts", n);
        }
        vp_notify_after(ctx, "Darken / Grit");
    }
    if (ed_ui_button("Brighten", ED_BTN_DEFAULT)) {
        vp_notify_before(ctx, "Brighten");
        (void)ed_vpaint_push_undo(vp, rig);
        uint32_t n = ed_vpaint_apply_brighten(rig, vp->grit_amount);
        if (n > 0u) {
            act |= ED_VP_ACT_MESH_CHANGED;
            ed_ui_toast(ED_TOAST_INFO, "Brighten: %u verts", n);
        }
        vp_notify_after(ctx, "Brighten");
    }
    ed_ui_row_end();

    {
        static const float aw[2] = { 1.0f, 0.52f };
        ed_ui_row_begin(2, aw);
        if (ed_ui_button("Recalc Crevice AO", ED_BTN_DEFAULT)) {
            vp_notify_before(ctx, "Recalc Crevice AO");
            (void)ed_vpaint_push_undo(vp, rig);
            uint32_t n = ed_vpaint_recalc_crevice_ao(rig, vp->ao_strength, vp->ao_tint_rgb);
            if (n > 0u) {
                act |= ED_VP_ACT_MESH_CHANGED;
                ed_ui_toast(ED_TOAST_OK, "Crevice AO updated (%u verts)", n);
            }
            vp_notify_after(ctx, "Recalc Crevice AO");
        }
        ed_ui_checkbox("Tint RGB", &vp->ao_tint_rgb);
        ed_ui_row_end();
    }

    /* LOD1/LOD2 propagation + optional Bake -> Horde trigger */
    ed_ui_checkbox("Auto-propagate on stroke end", &vp->auto_propagate_lods);
    if (show_bake) {
        ed_ui_row_begin(2, NULL);
    }
    if (ed_ui_button("Propagate LOD1/2", ED_BTN_DEFAULT)) {
        vp_notify_before(ctx, "Propagate LOD1/2");
        uint32_t n = ed_vpaint_propagate_lods(rig, ED_VP_CHAN_ALL);
        vp->last_propagated_verts = n;
        if (n > 0u) {
            act |= ED_VP_ACT_LODS_PROPAGATED | ED_VP_ACT_MESH_CHANGED;
            ed_ui_toast(ED_TOAST_OK, "Propagated to LOD1/2 (%u verts)", n);
        } else {
            ed_ui_toast(ED_TOAST_WARN, "No LOD1/2 vertices to update");
        }
        vp_notify_after(ctx, "Propagate LOD1/2");
    }
    if (show_bake) {
        if (ed_ui_button("Bake -> Horde", ED_BTN_PRIMARY)) {
            act |= ED_VP_ACT_BAKE_REQUESTED;
        }
        ed_ui_row_end();
    }

    ed_ui_label_fmt(ED_FONT_UI_SM, ED_COL_TEXT_MUTED,
                    "LOD0 %u v  ·  dirty 0x%X  ·  [ ] radius",
                    rig->lods[0].vert_count, rig->mesh_dirty_mask);

    ed_ui_pop_id();
    return act;
}