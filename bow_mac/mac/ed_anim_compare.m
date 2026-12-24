/*
 * bow — Animation Quality Doctor, Clip Diff & BAT Budget Analyzer (`ed_anim_compare.m`)
 *
 * Compiles cleanly under:
 *   clang -std=c23 -fobjc-arc -O3 -Wall -Wextra -Werror -I bow_mac/mac -c
 */

#import <Foundation/Foundation.h>

#include "ed_anim_compare.h"

#include <ctype.h>
#include <float.h>
#include <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define AC_PI_F    3.14159265358979323846f
#define AC_RAD2DEG (180.0f / AC_PI_F)
#define AC_DEG2RAD (AC_PI_F / 180.0f)

/* -------------------------------------------------------------------------- */
/* 1. Small Math & String Helpers                                             */
/* -------------------------------------------------------------------------- */

static inline float ac_clampf(float v, float lo, float hi) {
    if (!isfinite(v)) return lo;
    return (v < lo) ? lo : ((v > hi) ? hi : v);
}

static inline void ac_m34_mul_pt(const EdMat34 *m, const float p[4], float out[4]) {
    const float x = p[0], y = p[1], z = p[2];
    out[0] = m->r[0] * x + m->r[1] * y + m->r[2]  * z + m->r[3];
    out[1] = m->r[4] * x + m->r[5] * y + m->r[6]  * z + m->r[7];
    out[2] = m->r[8] * x + m->r[9] * y + m->r[10] * z + m->r[11];
    out[3] = 1.0f;
}

static inline float ac_m34_mul_pt_y(const EdMat34 *m, float x, float y, float z) {
    return m->r[4] * x + m->r[5] * y + m->r[6] * z + m->r[7];
}

static inline float ac_quat_angle_deg(const float a[4], const float b[4]) {
    float na2 = a[0]*a[0] + a[1]*a[1] + a[2]*a[2] + a[3]*a[3];
    float nb2 = b[0]*b[0] + b[1]*b[1] + b[2]*b[2] + b[3]*b[3];
    if (na2 < 1e-12f || nb2 < 1e-12f) return 0.0f;
    float d = (a[0]*b[0] + a[1]*b[1] + a[2]*b[2] + a[3]*b[3]) / sqrtf(na2 * nb2);
    d = fabsf(d);
    if (d >= 1.0f) return 0.0f;
    return 2.0f * acosf(d) * AC_RAD2DEG;
}

static inline float ac_f16_to_f32(uint16_t h) {
#if defined(__FLT16_MANT_DIG__)
    _Float16 fh = 0;
    memcpy(&fh, &h, sizeof(fh));
    return (float)fh;
#else
    uint32_t sign = ((uint32_t)h & 0x8000u) << 16u;
    uint32_t exp  = ((uint32_t)h >> 10u) & 0x1Fu;
    uint32_t mant = (uint32_t)h & 0x03FFu;
    uint32_t bits = 0u;
    if (exp == 0u) {
        if (mant == 0u) {
            bits = sign;
        } else {
            exp = 1u;
            while ((mant & 0x0400u) == 0u) { mant <<= 1u; exp--; }
            mant &= 0x03FFu;
            bits = sign | ((exp + (127u - 15u)) << 23u) | (mant << 13u);
        }
    } else if (exp == 31u) {
        bits = sign | 0x7F800000u | (mant << 13u);
    } else {
        bits = sign | ((exp + (127u - 15u)) << 23u) | (mant << 13u);
    }
    float out = 0.0f;
    memcpy(&out, &bits, sizeof(out));
    return out;
#endif
}

/* Solves A * out = v for upper-left 3x3 of row-major 3x4 (returns false if singular). */
static bool ac_m33_solve(const float a[9], const float v[4], float out[4]) {
    float c00 = a[4]*a[8] - a[5]*a[7];
    float c01 = a[5]*a[6] - a[3]*a[8];
    float c02 = a[3]*a[7] - a[4]*a[6];
    float det = a[0]*c00 + a[1]*c01 + a[2]*c02;
    if (!isfinite(det) || fabsf(det) < 1e-7f) return false;
    float inv = 1.0f / det;
    float c10 = a[2]*a[7] - a[1]*a[8];
    float c11 = a[0]*a[8] - a[2]*a[6];
    float c12 = a[1]*a[6] - a[0]*a[7];
    float c20 = a[1]*a[5] - a[2]*a[4];
    float c21 = a[2]*a[3] - a[0]*a[5];
    float c22 = a[0]*a[4] - a[1]*a[3];
    out[0] = (c00*v[0] + c10*v[1] + c20*v[2]) * inv;
    out[1] = (c01*v[0] + c11*v[1] + c21*v[2]) * inv;
    out[2] = (c02*v[0] + c12*v[1] + c22*v[2]) * inv;
    out[3] = 0.0f;
    return true;
}

static bool ac_str_icontains(const char *hay, const char *needle) {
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

static void ac_set_status(EdAnimCompareState *st, bool is_err, const char *fmt, ...)
    __attribute__((format(printf, 3, 4)));

static void ac_set_status(EdAnimCompareState *st, bool is_err, const char *fmt, ...) {
    if (!st) return;
    st->status_is_err = is_err;
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(st->status, sizeof(st->status), fmt, ap);
    va_end(ap);
}

static void ac_insert_skate_span(EdAnimReport *rep, const EdSkateSpan *sp) {
    rep->skate_total_spans++;
    uint32_t n = rep->skate_span_count;
    if (n < ED_AC_MAX_SKATE_SPANS) {
        rep->skate_spans[n] = *sp;
        rep->skate_span_count = n + 1u;
        n++;
    } else if (sp->max_cm_frame <= rep->skate_spans[n - 1u].max_cm_frame) {
        return;
    } else {
        rep->skate_spans[n - 1u] = *sp;
    }
    /* Keep sorted worst-first by max_cm_frame */
    for (uint32_t i = n - 1u; i > 0u; --i) {
        if (rep->skate_spans[i].max_cm_frame > rep->skate_spans[i - 1u].max_cm_frame) {
            EdSkateSpan tmp = rep->skate_spans[i - 1u];
            rep->skate_spans[i - 1u] = rep->skate_spans[i];
            rep->skate_spans[i] = tmp;
        } else {
            break;
        }
    }
}

static void ac_insert_spike(EdAnimReport *rep, const EdAnimSpike *sp) {
    rep->spike_total_count++;
    uint32_t n = rep->spike_count;
    if (n < ED_AC_MAX_SPIKES) {
        rep->spikes[n] = *sp;
        rep->spike_count = n + 1u;
        n++;
    } else if (sp->z_score <= rep->spikes[n - 1u].z_score) {
        return;
    } else {
        rep->spikes[n - 1u] = *sp;
    }
    /* Keep sorted worst-first by z_score */
    for (uint32_t i = n - 1u; i > 0u; --i) {
        if (rep->spikes[i].z_score > rep->spikes[i - 1u].z_score) {
            EdAnimSpike tmp = rep->spikes[i - 1u];
            rep->spikes[i - 1u] = rep->spikes[i];
            rep->spikes[i] = tmp;
        } else {
            break;
        }
    }
}

/* -------------------------------------------------------------------------- */
/* 2. Defaults, Init & Grade Helpers                                          */
/* -------------------------------------------------------------------------- */

void ed_anim_compare_default_cfg(EdAnimCompareCfg *cfg) {
    if (!cfg) return;
    memset(cfg, 0, sizeof(*cfg));
    cfg->foot_height_m      = ED_AC_DEFAULT_FOOT_Y_M;
    cfg->skate_thresh_cm    = ED_AC_DEFAULT_SKATE_CM;
    cfg->ground_eps_m       = ED_AC_DEFAULT_GROUND_EPS_M;
    cfg->spike_sigma        = ED_AC_DEFAULT_SPIKE_SIGMA;
    cfg->min_spike_deg      = ED_AC_DEFAULT_MIN_SPIKE_DEG;
    cfg->clip_budget_bytes  = ED_AC_DEFAULT_CLIP_BUDGET_B;
    cfg->rig_budget_bytes   = ED_AC_DEFAULT_RIG_BUDGET_B;
    cfg->seam_blend_frames  = ED_AC_DEFAULT_SEAM_BLEND;
    cfg->subtract_treadmill = true;
    cfg->check_lod0_verts   = true;
    cfg->lift_per_frame     = false;
}

void ed_anim_compare_init(EdAnimCompareState *st) {
    if (!st) return;
    memset(st, 0, sizeof(*st));
    ed_anim_compare_default_cfg(&st->cfg);
    st->active_tab    = 0;
    st->clip_b_idx    = 1;
    st->metric        = ED_AC_METRIC_VELOCITY;
    st->overlay_mode  = false;
    st->auto_scan     = true;
    st->cached_clip_a = 0xFFFFFFFFu;
    st->cached_clip_b = 0xFFFFFFFFu;
}

void ed_anim_compare_invalidate(EdAnimCompareState *st) {
    if (!st) return;
    st->cached_rig    = NULL;
    st->cached_clip_a = 0xFFFFFFFFu;
    st->cached_clip_b = 0xFFFFFFFFu;
}

EdAnimGrade ed_anim_compare_grade_from_score(float score) {
    if (score >= 95.0f) return ED_AC_GRADE_A_PLUS;
    if (score >= 85.0f) return ED_AC_GRADE_A;
    if (score >= 70.0f) return ED_AC_GRADE_B;
    return ED_AC_GRADE_C;
}

const char *ed_anim_compare_grade_str(EdAnimGrade g) {
    switch (g) {
        case ED_AC_GRADE_A_PLUS: return "A+";
        case ED_AC_GRADE_A:      return "A";
        case ED_AC_GRADE_B:      return "B";
        default:                 return "C";
    }
}

uint32_t ed_anim_compare_grade_color(EdAnimGrade g) {
    switch (g) {
        case ED_AC_GRADE_A_PLUS: return ED_COL_OK;
        case ED_AC_GRADE_A:      return 0xFF4ADE80u;
        case ED_AC_GRADE_B:      return ED_COL_WARN;
        default:                 return ED_COL_ERR;
    }
}

/* -------------------------------------------------------------------------- */
/* 3. Foot / Limb-Tip Detection (All 8 Creatures)                             */
/* -------------------------------------------------------------------------- */

uint32_t ed_anim_compare_detect_feet(const EdRig *rig,
                                     uint32_t *out_foot_mask,
                                     uint32_t *out_tail_mask) {
    if (out_foot_mask) *out_foot_mask = 0u;
    if (out_tail_mask) *out_tail_mask = 0u;
    if (!rig || rig->bone_count == 0u) return 0u;

    const uint32_t bc = (rig->bone_count > ED_MAX_BONES) ? ED_MAX_BONES : rig->bone_count;
    uint32_t has_child = 0u;
    for (uint32_t b = 0u; b < bc; ++b) {
        int16_t p = rig->bones[b].parent;
        if (p >= 0 && (uint32_t)p < bc) has_child |= (1u << (uint32_t)p);
    }

    uint32_t chain_end_mask = 0u;
    uint32_t cc = (rig->chain_count > ED_MAX_CHAINS) ? ED_MAX_CHAINS : rig->chain_count;
    for (uint32_t i = 0u; i < cc; ++i) {
        if (rig->chains[i].end < bc) chain_end_mask |= (1u << rig->chains[i].end);
    }

    uint32_t fmask = 0u;
    uint32_t tmask = 0u;
    uint32_t count = 0u;

    for (uint32_t b = 0u; b < bc; ++b) {
        const EdBone *bn = &rig->bones[b];
        const uint8_t role = bn->role;
        const bool is_leaf = ((has_child & (1u << b)) == 0u);

        /* Exclude obvious non-ground extremities */
        if (role == ED_ROLE_WING || role == ED_ROLE_HEAD ||
            role == ED_ROLE_TAIL || role == ED_ROLE_PROP ||
            role == ED_ROLE_SPINE || role == ED_ROLE_ROOT) {
            continue;
        }
        if (ac_str_icontains(bn->name, "wing")   ||
            ac_str_icontains(bn->name, "head")   ||
            ac_str_icontains(bn->name, "jaw")    ||
            ac_str_icontains(bn->name, "ear")    ||
            ac_str_icontains(bn->name, "horn")   ||
            ac_str_icontains(bn->name, "antler") ||
            ac_str_icontains(bn->name, "tail")   ||
            ac_str_icontains(bn->name, "sword")  ||
            ac_str_icontains(bn->name, "shield") ||
            ac_str_icontains(bn->name, "weapon") ||
            ac_str_icontains(bn->name, "cape")) {
            continue;
        }

        bool is_foot = (role == ED_ROLE_FOOT);
        if (!is_foot && (chain_end_mask & (1u << b)) != 0u) {
            float min_bind_y = fminf(bn->head[1], bn->tail[1]);
            if (min_bind_y < 0.65f || ac_str_icontains(bn->name, "foot") ||
                ac_str_icontains(bn->name, "paw") || ac_str_icontains(bn->name, "hoof") ||
                ac_str_icontains(bn->name, "tibia") || ac_str_icontains(bn->name, "leg")) {
                is_foot = true;
            }
        }
        if (!is_foot && is_leaf) {
            if (ac_str_icontains(bn->name, "foot")   ||
                ac_str_icontains(bn->name, "paw")    ||
                ac_str_icontains(bn->name, "hoof")   ||
                ac_str_icontains(bn->name, "toe")    ||
                ac_str_icontains(bn->name, "ankle")  ||
                ac_str_icontains(bn->name, "tibia")  ||
                ac_str_icontains(bn->name, "tarsus") ||
                ac_str_icontains(bn->name, "talon")  ||
                ac_str_icontains(bn->name, "claw")) {
                is_foot = true;
            } else if (role == ED_ROLE_LIMB && fminf(bn->head[1], bn->tail[1]) < 0.35f) {
                is_foot = true;
            }
        }

        if (is_foot) {
            fmask |= (1u << b);
            /* Downward-pointing limb tips (e.g. blight_beetle tibia) touch at tail */
            if (bn->tail[1] < bn->head[1] - 0.005f) {
                tmask |= (1u << b);
            }
            count++;
        }
    }

    /* Fallback: if a rig has no tagged/named feet, pick the lowest leaf bones */
    if (count == 0u) {
        for (uint32_t b = 0u; b < bc; ++b) {
            if ((has_child & (1u << b)) != 0u) continue;
            const EdBone *bn = &rig->bones[b];
            if (fminf(bn->head[1], bn->tail[1]) < 0.25f) {
                fmask |= (1u << b);
                if (bn->tail[1] < bn->head[1] - 0.005f) tmask |= (1u << b);
                count++;
            }
        }
    }

    if (out_foot_mask) *out_foot_mask = fmask;
    if (out_tail_mask) *out_tail_mask = tmask;
    return count;
}

/* -------------------------------------------------------------------------- */
/* 4. Core Clip Analyzer & Diff                                               */
/* -------------------------------------------------------------------------- */

typedef struct AcSkateAccum {
    bool     active;
    uint16_t f_start;
    uint16_t f_end;
    uint32_t steps;
    float    max_cm;
    float    sum_cm;
    float    sum_x, sum_y, sum_z;
    uint32_t pos_n;
} AcSkateAccum;

static void ac_flush_skate(EdAnimReport *rep, AcSkateAccum *acc, uint32_t bone, bool use_tail) {
    if (!acc->active) return;
    if (acc->steps > 0u) {
        EdSkateSpan sp;
        memset(&sp, 0, sizeof(sp));
        float inv = (acc->pos_n > 0u) ? (1.0f / (float)acc->pos_n) : 1.0f;
        sp.anchor_w[0]  = acc->sum_x * inv;
        sp.anchor_w[1]  = fmaxf(0.0f, acc->sum_y * inv);
        sp.anchor_w[2]  = acc->sum_z * inv;
        sp.anchor_w[3]  = 1.0f;
        sp.max_cm_frame = acc->max_cm;
        sp.avg_cm_frame = acc->sum_cm / (float)acc->steps;
        sp.total_cm     = acc->sum_cm;
        sp.f_start      = acc->f_start;
        sp.f_end        = acc->f_end;
        sp.bone         = (uint8_t)bone;
        sp.use_tail     = use_tail ? 1u : 0u;
        ac_insert_skate_span(rep, &sp);
    }
    memset(acc, 0, sizeof(*acc));
}

bool ed_anim_compare_analyze(const EdRig *rig,
                             uint32_t clip_idx,
                             const EdAnimCompareCfg *cfg_in,
                             EdAnimReport *out) {
    if (!out) return false;
    memset(out, 0, sizeof(*out));
    if (!rig || clip_idx >= BCR_CLIP_COUNT) return false;
    if (rig->bone_count == 0u || rig->bone_count > ED_MAX_BONES) return false;

    const EdClip *c = &rig->clips[clip_idx];
    if (c->frames == 0u || (!c->keys && !c->orig_m34)) return false;

    EdAnimCompareCfg cfg;
    if (cfg_in) cfg = *cfg_in;
    else ed_anim_compare_default_cfg(&cfg);

    const uint32_t bc  = rig->bone_count;
    const uint32_t nf  = (c->frames > ED_RIG_MAX_CLIP_FRAMES) ? ED_RIG_MAX_CLIP_FRAMES : c->frames;
    const float    fps = (isfinite(c->fps) && c->fps > 0.1f) ? c->fps : 24.0f;
    const float    dt  = 1.0f / fps;

    out->arch       = rig->arch;
    out->clip_idx   = clip_idx;
    out->bone_count = bc;
    out->frames     = nf;
    out->fps        = fps;
    out->duration_s = (float)nf * dt;
    snprintf(out->clip_name, sizeof(out->clip_name), "%s", c->name[0] ? c->name : "clip");

    uint32_t foot_mask = 0u, tail_mask = 0u;
    out->foot_bone_count = (uint8_t)ed_anim_compare_detect_feet(rig, &foot_mask, &tail_mask);
    out->foot_bone_mask  = foot_mask;
    out->foot_tail_mask  = tail_mask;

    /* Precompute bone masses and half-lengths for kinetic energy proxy */
    float bone_mass[ED_MAX_BONES];
    float bone_rad[ED_MAX_BONES];
    for (uint32_t b = 0u; b < bc; ++b) {
        const EdBone *bn = &rig->bones[b];
        bone_mass[b] = (isfinite(bn->mass_kg) && bn->mass_kg > 0.01f) ? bn->mass_kg : 1.0f;
        float dx = bn->tail[0] - bn->head[0];
        float dy = bn->tail[1] - bn->head[1];
        float dz = bn->tail[2] - bn->head[2];
        float len = sqrtf(dx*dx + dy*dy + dz*dz);
        bone_rad[b] = fmaxf(0.10f, 0.5f * len);
    }

    /* LOD0 ground-check setup */
    const EdLodMesh *lod0 = (cfg.check_lod0_verts && rig->lods) ? &rig->lods[0] : NULL;
    const bool has_lod0 = (lod0 && lod0->verts && lod0->vert_count > 0u);
    uint32_t vstride = 1u;
    if (has_lod0) {
        uint64_t work = (uint64_t)lod0->vert_count * (uint64_t)nf;
        if (work > 262144u) {
            vstride = (uint32_t)((work + 262143u) / 262144u);
        }
    }
    out->ground.has_lod0     = has_lod0;
    out->ground.vert_stride  = vstride;
    out->ground.min_bone_y_m = FLT_MAX;
    out->ground.min_vert_y_m = FLT_MAX;
    out->ground.min_y_m      = FLT_MAX;

    /* Allocate compact per-frame angular velocity table [nf * bc] (<= 57 KB) */
    float *omega_all = (float *)calloc((size_t)nf * (size_t)bc, sizeof(float));
    if (!omega_all) return false;

    EdPoseSample *poses = (EdPoseSample *)calloc(3u, sizeof(EdPoseSample));
    if (!poses) {
        free(omega_all);
        return false;
    }
    EdPoseSample *pose0 = &poses[0];
    EdPoseSample *prev  = &poses[1];
    EdPoseSample *cur   = &poses[2];

    float head0[ED_MAX_BONES][4];
    float prev_head[ED_MAX_BONES][4];
    float prev_foot[ED_MAX_BONES][4];
    AcSkateAccum skate_acc[ED_MAX_BONES];
    memset(head0, 0, sizeof(head0));
    memset(prev_head, 0, sizeof(prev_head));
    memset(prev_foot, 0, sizeof(prev_foot));
    memset(skate_acc, 0, sizeof(skate_acc));

    const float tm_dx = cfg.subtract_treadmill ? (c->treadmill_vel[0] * dt) : 0.0f;
    const float tm_dz = cfg.subtract_treadmill ? (c->treadmill_vel[2] * dt) : 0.0f;

    double f16_sq_sum = 0.0;
    uint64_t f16_n = 0u;
    double skate_sum_cm = 0.0;
    uint32_t skate_steps_total = 0u;
    double vel_sum = 0.0, eng_sum = 0.0, ang_sum = 0.0;

    for (uint32_t f = 0u; f < nf; ++f) {
        ed_rig_eval_frame(rig, clip_idx, f, cur);
        if (f == 0u) *pose0 = *cur;

        float f_min_y = FLT_MAX;
        float f_vel_sum = 0.0f;
        float f_eng_sum = 0.0f;
        float f_ang_max = 0.0f;

        for (uint32_t b = 0u; b < bc; ++b) {
            const EdBone *bn = &rig->bones[b];
            const EdMat34 *sk = &cur->skin[b];

            float hp[4], tp[4];
            ac_m34_mul_pt(sk, bn->head, hp);
            ac_m34_mul_pt(sk, bn->tail, tp);
            if (f == 0u) memcpy(head0[b], hp, sizeof(hp));

            /* Ground penetration (bones) */
            float by = fminf(hp[1], tp[1]);
            if (isfinite(by)) {
                if (by < f_min_y) f_min_y = by;
                if (by < out->ground.min_bone_y_m) {
                    out->ground.min_bone_y_m    = by;
                    out->ground.worst_bone      = b;
                    out->ground.worst_bone_frame = f;
                }
                if (by < cfg.ground_eps_m) {
                    out->ground.pen_bone_hits++;
                }
            }

            /* BAT FP16 quantization error across all 12 skin-matrix scalars */
            for (uint32_t k = 0u; k < 12u; ++k) {
                float v = sk->r[k];
                if (!isfinite(v)) continue;
                if (fabsf(v) > 65504.0f) out->bat.f16_clamped_count++;
                uint16_t h = ed_bcr_f32_to_f16_canon(v);
                float vr = ac_f16_to_f32(h);
                float err = fabsf(v - vr);
                if (err > out->bat.f16_max_err) {
                    out->bat.f16_max_err     = err;
                    out->bat.f16_worst_frame = f;
                    out->bat.f16_worst_bone  = b;
                }
                if ((k & 3u) == 3u) {
                    float mm = err * 1000.0f;
                    if (mm > out->bat.f16_max_pos_err_mm) out->bat.f16_max_pos_err_mm = mm;
                } else {
                    if (err > out->bat.f16_max_rot_err) out->bat.f16_max_rot_err = err;
                }
                f16_sq_sum += (double)err * (double)err;
                f16_n++;
            }

            /* Foot-skate & kinematics vs previous frame */
            const bool is_foot  = ((foot_mask & (1u << b)) != 0u);
            const bool use_tail = ((tail_mask & (1u << b)) != 0u);
            const float *fp = use_tail ? tp : hp;

            if (f > 0u) {
                float dx = hp[0] - prev_head[b][0];
                float dy = hp[1] - prev_head[b][1];
                float dz = hp[2] - prev_head[b][2];
                float spd = sqrtf(dx*dx + dy*dy + dz*dz) * fps;
                f_vel_sum += spd;

                float ang_deg = ac_quat_angle_deg(prev->local[b].q, cur->local[b].q);
                omega_all[(size_t)f * bc + b] = ang_deg;
                if (ang_deg > f_ang_max) f_ang_max = ang_deg;
                if (ang_deg > out->omega_max_deg) out->omega_max_deg = ang_deg;
                if (ang_deg > ED_RIG_ROTLERP_WARN_DEG) out->rotlerp_warn_count++;

                float w_rad_s = ang_deg * AC_DEG2RAD * fps;
                float v_rot = bone_rad[b] * w_rad_s;
                f_eng_sum += 0.5f * bone_mass[b] * (spd * spd + v_rot * v_rot);

                if (is_foot) {
                    bool g_prev = (prev_foot[b][1] < cfg.foot_height_m);
                    bool g_cur  = (fp[1] < cfg.foot_height_m);
                    if (g_prev && g_cur) {
                        float fdx = (fp[0] - prev_foot[b][0]) - tm_dx;
                        float fdz = (fp[2] - prev_foot[b][2]) - tm_dz;
                        float drift_cm = sqrtf(fdx*fdx + fdz*fdz) * 100.0f;
                        if (drift_cm > cfg.skate_thresh_cm) {
                            AcSkateAccum *acc = &skate_acc[b];
                            if (!acc->active) {
                                acc->active  = true;
                                acc->f_start = (uint16_t)(f - 1u);
                                acc->sum_x   = prev_foot[b][0];
                                acc->sum_y   = prev_foot[b][1];
                                acc->sum_z   = prev_foot[b][2];
                                acc->pos_n   = 1u;
                            }
                            acc->f_end = (uint16_t)f;
                            acc->steps++;
                            acc->sum_cm += drift_cm;
                            if (drift_cm > acc->max_cm) acc->max_cm = drift_cm;
                            acc->sum_x += fp[0];
                            acc->sum_y += fp[1];
                            acc->sum_z += fp[2];
                            acc->pos_n++;

                            out->skate_frame_hits++;
                            skate_sum_cm += (double)drift_cm;
                            skate_steps_total++;
                            if (drift_cm > out->skate_max_cm_frame) {
                                out->skate_max_cm_frame = drift_cm;
                            }
                        } else {
                            ac_flush_skate(out, &skate_acc[b], b, use_tail);
                        }
                    } else {
                        ac_flush_skate(out, &skate_acc[b], b, use_tail);
                    }
                }
            }

            memcpy(prev_head[b], hp, sizeof(hp));
            if (is_foot) memcpy(prev_foot[b], fp, sizeof(prev_foot[b]));
        }

        /* Ground penetration (LOD0 vertices, Y-only 4-bone LBS) */
        if (has_lod0) {
            const float inv255 = 1.0f / 255.0f;
            for (uint32_t vi = 0u; vi < lod0->vert_count; vi += vstride) {
                const EdLodVert *v = &lod0->verts[vi];
                const float vx = v->pos_ao[0], vy = v->pos_ao[1], vz = v->pos_ao[2];
                float py = 0.0f;
                for (int k = 0; k < 4; ++k) {
                    uint8_t w = v->weights[k];
                    if (w == 0u) break;
                    uint8_t j = v->joints[k];
                    if (j >= bc) continue;
                    py += ((float)w * inv255) * ac_m34_mul_pt_y(&cur->skin[j], vx, vy, vz);
                }
                if (isfinite(py)) {
                    if (py < f_min_y) f_min_y = py;
                    if (py < out->ground.min_vert_y_m) {
                        out->ground.min_vert_y_m     = py;
                        out->ground.worst_vert       = vi;
                        out->ground.worst_vert_frame = f;
                    }
                    if (py < cfg.ground_eps_m) {
                        out->ground.pen_vert_hits++;
                    }
                }
            }
        }

        out->frame_min_y[f] = (f_min_y < FLT_MAX * 0.5f) ? f_min_y : 0.0f;
        if (out->frame_min_y[f] < cfg.ground_eps_m) {
            out->ground.pen_frame_count++;
        }

        if (f > 0u) {
            float mv = f_vel_sum / (float)bc;
            out->vel_curve[f]    = mv;
            out->energy_curve[f] = f_eng_sum;
            out->ang_curve[f]    = f_ang_max;
            if (mv > out->vel_peak) out->vel_peak = mv;
            if (f_eng_sum > out->energy_peak) out->energy_peak = f_eng_sum;
            if (f_ang_max > out->ang_peak) out->ang_peak = f_ang_max;
            vel_sum += (double)mv;
            eng_sum += (double)f_eng_sum;
            ang_sum += (double)f_ang_max;
        }

        *prev = *cur;
    }

    /* Flush any trailing foot-skate spans */
    for (uint32_t b = 0u; b < bc; ++b) {
        if (skate_acc[b].active) {
            ac_flush_skate(out, &skate_acc[b], b, (tail_mask & (1u << b)) != 0u);
        }
    }
    if (skate_steps_total > 0u) {
        out->skate_avg_cm_frame = (float)(skate_sum_cm / (double)skate_steps_total);
    }

    /* Finalize ground min_y */
    if (out->ground.min_bone_y_m > FLT_MAX * 0.5f) out->ground.min_bone_y_m = 0.0f;
    if (!has_lod0 || out->ground.min_vert_y_m > FLT_MAX * 0.5f) {
        out->ground.min_vert_y_m = out->ground.min_bone_y_m;
    }
    out->ground.min_y_m = fminf(out->ground.min_bone_y_m, out->ground.min_vert_y_m);

    /* Loop seam continuity: last frame (in `cur`) -> frame 0 (in `pose0`) */
    out->seam.is_loop = (c->loop != 0u);
    if (nf >= 2u) {
        double sa = 0.0, sp = 0.0;
        float wrap_vel = 0.0f, wrap_eng = 0.0f, wrap_ang = 0.0f;
        for (uint32_t b = 0u; b < bc; ++b) {
            float ad = ac_quat_angle_deg(cur->local[b].q, pose0->local[b].q);
            if (ad > out->seam.max_angle_deg) {
                out->seam.max_angle_deg    = ad;
                out->seam.worst_angle_bone = b;
            }
            sa += (double)ad;

            float dx = head0[b][0] - prev_head[b][0];
            float dy = head0[b][1] - prev_head[b][1];
            float dz = head0[b][2] - prev_head[b][2];
            float pd = sqrtf(dx*dx + dy*dy + dz*dz);
            if (pd > out->seam.max_pos_m) {
                out->seam.max_pos_m      = pd;
                out->seam.worst_pos_bone = b;
            }
            sp += (double)pd;

            if (c->loop) {
                omega_all[b] = ad; /* frame 0 wraps from N-1 */
                float spd = pd * fps;
                wrap_vel += spd;
                if (ad > wrap_ang) wrap_ang = ad;
                float vr = bone_rad[b] * (ad * AC_DEG2RAD * fps);
                wrap_eng += 0.5f * bone_mass[b] * (spd * spd + vr * vr);
            }
        }
        out->seam.mean_angle_deg = (float)(sa / (double)bc);
        out->seam.mean_pos_m     = (float)(sp / (double)bc);

        float ang_pen = fminf(60.0f, out->seam.max_angle_deg * 1.6f);
        float pos_pen = fminf(40.0f, (out->seam.max_pos_m * 100.0f) * 1.8f);
        out->seam.score = ac_clampf(100.0f - ang_pen - pos_pen, 0.0f, 100.0f);
        out->seam.grade = ed_anim_compare_grade_from_score(out->seam.score);

        if (c->loop) {
            out->vel_curve[0]    = wrap_vel / (float)bc;
            out->energy_curve[0] = wrap_eng;
            out->ang_curve[0]    = wrap_ang;
            if (out->vel_curve[0] > out->vel_peak) out->vel_peak = out->vel_curve[0];
            if (wrap_eng > out->energy_peak) out->energy_peak = wrap_eng;
            if (wrap_ang > out->ang_peak) out->ang_peak = wrap_ang;
            vel_sum += (double)out->vel_curve[0];
            eng_sum += (double)wrap_eng;
            ang_sum += (double)wrap_ang;
            out->vel_mean    = (float)(vel_sum / (double)nf);
            out->energy_mean = (float)(eng_sum / (double)nf);
            out->ang_mean    = (float)(ang_sum / (double)nf);
        } else {
            out->vel_curve[0]    = out->vel_curve[1];
            out->energy_curve[0] = out->energy_curve[1];
            out->ang_curve[0]    = out->ang_curve[1];
            out->vel_mean    = (float)(vel_sum / (double)(nf - 1u));
            out->energy_mean = (float)(eng_sum / (double)(nf - 1u));
            out->ang_mean    = (float)(ang_sum / (double)(nf - 1u));
        }
    } else {
        out->seam.score = 100.0f;
        out->seam.grade = ED_AC_GRADE_A_PLUS;
    }

    /* Pop / jerk / acceleration spike detector (> spike_sigma) */
    if (nf >= 3u) {
        const uint32_t f_start = c->loop ? 0u : 1u;
        double w_sum = 0.0, w_sq = 0.0;
        uint64_t w_n = 0u;
        double a_sum = 0.0, a_sq = 0.0;
        uint64_t a_n = 0u;

        for (uint32_t f = f_start; f < nf; ++f) {
            uint32_t fp = (f == 0u) ? (nf - 1u) : (f - 1u);
            bool has_prev_w = (c->loop != 0u) || (f >= 2u);
            for (uint32_t b = 0u; b < bc; ++b) {
                float w = omega_all[(size_t)f * bc + b];
                w_sum += (double)w;
                w_sq  += (double)w * (double)w;
                w_n++;
                if (has_prev_w) {
                    float acc = fabsf(w - omega_all[(size_t)fp * bc + b]);
                    a_sum += (double)acc;
                    a_sq  += (double)acc * (double)acc;
                    a_n++;
                }
            }
        }

        if (w_n > 1u) {
            double mu = w_sum / (double)w_n;
            double var = fmax(0.0, (w_sq / (double)w_n) - mu * mu);
            out->omega_mean_deg  = (float)mu;
            out->omega_sigma_deg = (float)sqrt(var);
        }
        if (a_n > 1u) {
            double mu = a_sum / (double)a_n;
            double var = fmax(0.0, (a_sq / (double)a_n) - mu * mu);
            out->accel_mean_deg  = (float)mu;
            out->accel_sigma_deg = (float)sqrt(var);
        }

        const float sig_thr = fmaxf(1.5f, cfg.spike_sigma);
        for (uint32_t f = f_start; f < nf; ++f) {
            uint32_t fp = (f == 0u) ? (nf - 1u) : (f - 1u);
            bool has_prev_w = (c->loop != 0u) || (f >= 2u);
            for (uint32_t b = 0u; b < bc; ++b) {
                float w = omega_all[(size_t)f * bc + b];
                float acc = has_prev_w ? fabsf(w - omega_all[(size_t)fp * bc + b]) : 0.0f;
                float zw = (out->omega_sigma_deg > 1e-4f)
                    ? ((w - out->omega_mean_deg) / out->omega_sigma_deg) : 0.0f;
                float za = (has_prev_w && out->accel_sigma_deg > 1e-4f)
                    ? ((acc - out->accel_mean_deg) / out->accel_sigma_deg) : 0.0f;

                bool hit_w = (zw > sig_thr && w >= cfg.min_spike_deg);
                bool hit_a = (za > sig_thr && acc >= cfg.min_spike_deg);
                if (hit_w || hit_a) {
                    EdAnimSpike sp;
                    memset(&sp, 0, sizeof(sp));
                    sp.ang_vel_deg  = w;
                    sp.ang_acc_deg  = acc;
                    sp.is_accel     = (!hit_w || (hit_a && za > zw)) ? 1u : 0u;
                    sp.z_score      = sp.is_accel ? za : zw;
                    sp.frame        = (uint16_t)f;
                    sp.bone         = (uint8_t)b;
                    sp.rotlerp_warn = (w > ED_RIG_ROTLERP_WARN_DEG) ? 1u : 0u;
                    ac_insert_spike(out, &sp);
                }
            }
        }
    }

    /* BAT memory & compression budget */
    out->bat.bone_count        = bc;
    out->bat.frames            = nf;
    out->bat.bat_bytes         = bc * nf * ED_AC_BAT_BYTES_PER_BONE;
    out->bat.raw_f32_bytes     = bc * nf * ED_AC_RAW_BYTES_PER_BONE;
    out->bat.clip_budget_bytes = cfg.clip_budget_bytes;
    out->bat.rig_budget_bytes  = cfg.rig_budget_bytes;
    out->bat.f16_rms_err       = (f16_n > 0u) ? (float)sqrt(f16_sq_sum / (double)f16_n) : 0.0f;
    uint32_t rig_tot = 0u;
    for (uint32_t ci = 0u; ci < BCR_CLIP_COUNT; ++ci) {
        rig_tot += bc * rig->clips[ci].frames * ED_AC_BAT_BYTES_PER_BONE;
    }
    out->bat.rig_total_bytes = rig_tot;

    /* Composite 0..100 quality score */
    float pen_skate = fminf(30.0f, (float)out->skate_total_spans * 5.0f +
                                   fmaxf(0.0f, out->skate_max_cm_frame - cfg.skate_thresh_cm) * 2.0f);
    float pen_gnd   = (out->ground.min_y_m < cfg.ground_eps_m)
        ? fminf(25.0f, (cfg.ground_eps_m - out->ground.min_y_m) * 200.0f + 4.0f)
        : 0.0f;
    float pen_seam  = c->loop ? ((100.0f - out->seam.score) * 0.30f) : 0.0f;
    float pen_spike = fminf(25.0f, (float)out->spike_total_count * 3.0f +
                                   (float)out->rotlerp_warn_count * 2.0f);
    out->overall_score = ac_clampf(100.0f - pen_skate - pen_gnd - pen_seam - pen_spike, 0.0f, 100.0f);
    out->overall_grade = ed_anim_compare_grade_from_score(out->overall_score);
    out->valid = true;

    free(poses);
    free(omega_all);
    return true;
}

bool ed_anim_compare_analyze_clip(const EdRig *rig,
                                  const EdClip *clip,
                                  const EdAnimCompareCfg *cfg,
                                  EdAnimReport *out) {
    if (!out) return false;
    memset(out, 0, sizeof(*out));
    if (!rig || !clip) return false;

    for (uint32_t i = 0u; i < BCR_CLIP_COUNT; ++i) {
        if (clip == &rig->clips[i]) {
            return ed_anim_compare_analyze(rig, i, cfg, out);
        }
    }

    /* Standalone / scratch EdClip: shallow-copy EdRig so ed_rig_eval_frame works unchanged */
    EdRig *tmp = (EdRig *)malloc(sizeof(EdRig));
    if (!tmp) return false;
    *tmp = *rig;
    tmp->clips[0] = *clip;
    bool ok = ed_anim_compare_analyze(tmp, 0u, cfg, out);
    if (ok) out->clip_idx = 0xFFFFFFFFu;
    free(tmp);
    return ok;
}

static float ac_sample_curve(const float *arr, uint32_t n, float u01) {
    if (!arr || n == 0u) return 0.0f;
    if (n == 1u) return arr[0];
    float fx = ac_clampf(u01, 0.0f, 1.0f) * (float)(n - 1u);
    uint32_t i0 = (uint32_t)fx;
    uint32_t i1 = (i0 + 1u < n) ? (i0 + 1u) : i0;
    float t = fx - (float)i0;
    return arr[i0] + (arr[i1] - arr[i0]) * t;
}

static float ac_pct_delta(float a, float b) {
    if (fabsf(a) < 1e-5f) return (fabsf(b) < 1e-5f) ? 0.0f : 100.0f;
    return ((b - a) / a) * 100.0f;
}

void ed_anim_compare_diff(const EdAnimReport *a,
                          const EdAnimReport *b,
                          EdAnimClipDiff *out) {
    if (!out) return;
    memset(out, 0, sizeof(*out));
    if (!a || !b || !a->valid || !b->valid) return;

    out->valid            = true;
    out->frame_delta      = (int32_t)b->frames - (int32_t)a->frames;
    out->bat_bytes_delta  = (int32_t)b->bat.bat_bytes - (int32_t)a->bat.bat_bytes;
    out->duration_delta_s = b->duration_s - a->duration_s;
    out->score_delta      = b->overall_score - a->overall_score;
    out->seam_score_delta = b->seam.score - a->seam.score;
    out->vel_mean_pct     = ac_pct_delta(a->vel_mean, b->vel_mean);
    out->vel_peak_pct     = ac_pct_delta(a->vel_peak, b->vel_peak);
    out->energy_mean_pct  = ac_pct_delta(a->energy_mean, b->energy_mean);
    out->energy_peak_pct  = ac_pct_delta(a->energy_peak, b->energy_peak);

    enum { SAMPLES = 32 };
    double vsq = 0.0, esq = 0.0;
    for (int i = 0; i < SAMPLES; ++i) {
        float u = (float)i / (float)(SAMPLES - 1);
        float dv = ac_sample_curve(b->vel_curve, b->frames, u) -
                   ac_sample_curve(a->vel_curve, a->frames, u);
        float de = ac_sample_curve(b->energy_curve, b->frames, u) -
                   ac_sample_curve(a->energy_curve, a->frames, u);
        vsq += (double)dv * (double)dv;
        esq += (double)de * (double)de;
    }
    out->vel_curve_rms    = (float)sqrt(vsq / (double)SAMPLES);
    out->energy_curve_rms = (float)sqrt(esq / (double)SAMPLES);
}

/* -------------------------------------------------------------------------- */
/* 5. 1-Click Auto-Fixes                                                      */
/* -------------------------------------------------------------------------- */

uint32_t ed_anim_compare_plant_feet(EdRig *rig,
                                    uint32_t clip_idx,
                                    const EdAnimReport *report_or_null) {
    if (!rig || clip_idx >= BCR_CLIP_COUNT) return 0u;
    EdClip *c = &rig->clips[clip_idx];
    if (!c->keys || c->frames < 2u || rig->bone_count == 0u) return 0u;

    EdAnimReport *owned = NULL;
    const EdAnimReport *rep = report_or_null;
    if (!rep || !rep->valid) {
        owned = (EdAnimReport *)malloc(sizeof(EdAnimReport));
        if (!owned) return 0u;
        if (!ed_anim_compare_analyze(rig, clip_idx, NULL, owned)) {
            free(owned);
            return 0u;
        }
        rep = owned;
    }

    if (rep->skate_span_count == 0u) {
        free(owned);
        return 0u;
    }

    if (rig->chain_count == 0u) {
        (void)ed_ik_auto_detect_chains(rig);
    }

    const uint32_t bc = rig->bone_count;
    const uint32_t nf = c->frames;
    const float fps = (c->fps > 0.1f) ? c->fps : 24.0f;
    uint32_t planted = 0u;

    EdClip *pin_clip = (EdClip *)calloc(1u, sizeof(EdClip));
    EdPoseSample *pose = (EdPoseSample *)calloc(1u, sizeof(EdPoseSample));
    if (!pin_clip || !pose) {
        free(pin_clip);
        free(pose);
        free(owned);
        return 0u;
    }
    pin_clip->fps    = fps;
    pin_clip->frames = nf;

    for (uint32_t si = 0u; si < rep->skate_span_count; ++si) {
        const EdSkateSpan *sp = &rep->skate_spans[si];
        if (sp->bone >= bc || sp->f_start >= nf) continue;
        uint32_t f0 = sp->f_start;
        uint32_t f1 = (sp->f_end < nf) ? sp->f_end : (nf - 1u);

        /* Anchor at start frame when treadmill_vel is active, else span mean */
        float anchor[4] = { sp->anchor_w[0], sp->anchor_w[1], sp->anchor_w[2], 0.0f };
        bool has_tm = (fabsf(c->treadmill_vel[0]) + fabsf(c->treadmill_vel[2])) > 1e-4f;
        if (has_tm) {
            ed_rig_eval_frame(rig, clip_idx, f0, pose);
            const float *src = sp->use_tail ? rig->bones[sp->bone].tail : rig->bones[sp->bone].head;
            ac_m34_mul_pt(&pose->skin[sp->bone], src, anchor);
            anchor[3] = 0.0f;
        }

        EdPinSpan pin;
        memset(&pin, 0, sizeof(pin));
        pin.pos_w[0] = anchor[0];
        pin.pos_w[1] = anchor[1];
        pin.pos_w[2] = anchor[2];
        pin.pos_w[3] = 0.0f; /* sole_off */
        pin.treadmill_vel[0] = c->treadmill_vel[0];
        pin.treadmill_vel[1] = 0.0f;
        pin.treadmill_vel[2] = c->treadmill_vel[2];
        pin.f_start   = (uint16_t)f0;
        pin.f_end     = (uint16_t)f1;
        pin.bone      = sp->bone;
        pin.chain_len = 2u;
        pin.flags     = (uint8_t)(ED_PIN_POS | ED_PIN_ACTIVE |
                                  (sp->use_tail ? ED_PIN_USE_TAIL : 0u));

        pin_clip->pins[0]   = pin;
        pin_clip->pin_count = 1u;

        bool any_written = false;
        for (uint32_t f = f0; f <= f1; ++f) {
            ed_rig_eval_frame(rig, clip_idx, f, pose);
            for (uint32_t b = 0u; b < bc; ++b) {
                pose->local[b].flags &= (uint8_t)~ED_KF_DIRTY;
            }
            ed_ik_apply_pins_frame(rig, pin_clip, f, pose);

            bool solved = false;
            for (uint32_t b = 0u; b < bc; ++b) {
                if ((pose->local[b].flags & ED_KF_DIRTY) != 0u) {
                    ed_rig_set_key(rig, clip_idx, f, b, &pose->local[b], ED_KK_NORMAL);
                    solved = true;
                }
            }

            /* Fallback for 1-bone / unchained feet: exact local-space XZ shift */
            if (!solved) {
                const EdBone *bn = &rig->bones[sp->bone];
                const float *src = sp->use_tail ? bn->tail : bn->head;
                float cur_p[4];
                ac_m34_mul_pt(&pose->skin[sp->bone], src, cur_p);
                float dt_s = (float)(f - f0) / fps;
                float dw[4] = {
                    (anchor[0] + c->treadmill_vel[0] * dt_s) - cur_p[0],
                    0.0f,
                    (anchor[2] + c->treadmill_vel[2] * dt_s) - cur_p[2],
                    0.0f
                };
                /* Compute (M_p * B_b)_3x3 and solve for delta_local */
                const EdMat34 *B = &bn->bind_model;
                float a33[9];
                if (bn->parent >= 0 && (uint32_t)bn->parent < bc) {
                    const EdMat34 *Mp = &pose->skin[(uint32_t)bn->parent];
                    for (int r = 0; r < 3; ++r) {
                        for (int col = 0; col < 3; ++col) {
                            a33[r*3 + col] = Mp->r[r*4 + 0] * B->r[0*4 + col]
                                           + Mp->r[r*4 + 1] * B->r[1*4 + col]
                                           + Mp->r[r*4 + 2] * B->r[2*4 + col];
                        }
                    }
                } else {
                    for (int r = 0; r < 3; ++r) {
                        for (int col = 0; col < 3; ++col) a33[r*3 + col] = B->r[r*4 + col];
                    }
                }
                float dl[4] = {0};
                if (ac_m33_solve(a33, dw, dl)) {
                    EdKeyTrks k = pose->local[sp->bone];
                    k.t[0] += dl[0];
                    k.t[1] += dl[1];
                    k.t[2] += dl[2];
                    k.flags |= ED_KF_DIRTY;
                    ed_rig_set_key(rig, clip_idx, f, sp->bone, &k, ED_KK_NORMAL);
                    solved = true;
                }
            }
            if (solved) any_written = true;
        }
        if (any_written) planted++;
    }

    if (planted > 0u) {
        c->dirty = 1u;
        rig->clip_dirty_mask |= (1u << clip_idx);
        ed_rig_eval_clip(rig, clip_idx);
    }

    free(pin_clip);
    free(pose);
    free(owned);
    return planted;
}

float ed_anim_compare_lift_to_floor(EdRig *rig,
                                    uint32_t clip_idx,
                                    float target_y_m,
                                    bool per_frame,
                                    const EdAnimReport *report_or_null) {
    if (!rig || clip_idx >= BCR_CLIP_COUNT) return 0.0f;
    EdClip *c = &rig->clips[clip_idx];
    if (!c->keys || c->frames == 0u || rig->bone_count == 0u) return 0.0f;

    EdAnimReport *owned = NULL;
    const EdAnimReport *rep = report_or_null;
    if (!rep || !rep->valid) {
        owned = (EdAnimReport *)malloc(sizeof(EdAnimReport));
        if (!owned) return 0.0f;
        if (!ed_anim_compare_analyze(rig, clip_idx, NULL, owned)) {
            free(owned);
            return 0.0f;
        }
        rep = owned;
    }

    float max_lift = target_y_m - rep->ground.min_y_m;
    if (max_lift <= 1e-4f) {
        free(owned);
        return 0.0f;
    }

    const uint32_t bc = rig->bone_count;
    const uint32_t nf = (c->frames > ED_RIG_MAX_CLIP_FRAMES) ? ED_RIG_MAX_CLIP_FRAMES : c->frames;
    EdPoseSample *pose = (EdPoseSample *)calloc(1u, sizeof(EdPoseSample));
    if (!pose) {
        free(owned);
        return 0.0f;
    }

    for (uint32_t f = 0u; f < nf; ++f) {
        float dy = per_frame ? (target_y_m - rep->frame_min_y[f]) : max_lift;
        if (dy <= 1e-4f) continue;
        ed_rig_eval_frame(rig, clip_idx, f, pose);
        for (uint32_t b = 0u; b < bc; ++b) {
            if (rig->bones[b].parent >= 0) continue;
            /* D_b' = (B_b^-1 * T(0,dy,0) * B_b) * D_b => dt_local = inv_bind_3x3 * (0,dy,0) */
            const EdMat34 *ib = &rig->bones[b].inv_bind;
            EdKeyTrks k = pose->local[b];
            k.t[0] += ib->r[1] * dy;
            k.t[1] += ib->r[5] * dy;
            k.t[2] += ib->r[9] * dy;
            k.flags |= ED_KF_DIRTY;
            ed_rig_set_key(rig, clip_idx, f, b, &k, ED_KK_NORMAL);
        }
    }

    c->dirty = 1u;
    rig->clip_dirty_mask |= (1u << clip_idx);
    ed_rig_eval_clip(rig, clip_idx);

    free(pose);
    free(owned);
    return max_lift;
}

bool ed_anim_compare_heal_seam(EdRig *rig, uint32_t clip_idx, uint32_t blend_frames) {
    if (!rig || clip_idx >= BCR_CLIP_COUNT) return false;
    EdClip *c = &rig->clips[clip_idx];
    if (!c->keys || c->frames < 3u) return false;
    ed_proc_make_seamless_loop(rig, clip_idx, blend_frames);
    c->dirty = 1u;
    rig->clip_dirty_mask |= (1u << clip_idx);
    ed_rig_eval_clip(rig, clip_idx);
    return true;
}

/* -------------------------------------------------------------------------- */
/* 6. Side-by-Side 2-Clip Sparklines                                          */
/* -------------------------------------------------------------------------- */

static const float *ac_pick_curve(const EdAnimReport *r, EdAnimSparkMetric m,
                                  float *out_mean, float *out_peak, const char **out_unit) {
    if (!r || !r->valid) {
        if (out_mean) *out_mean = 0.0f;
        if (out_peak) *out_peak = 0.0f;
        if (out_unit) *out_unit = "";
        return NULL;
    }
    switch (m) {
        case ED_AC_METRIC_ENERGY:
            if (out_mean) *out_mean = r->energy_mean;
            if (out_peak) *out_peak = r->energy_peak;
            if (out_unit) *out_unit = "J";
            return r->energy_curve;
        case ED_AC_METRIC_ANGULAR:
            if (out_mean) *out_mean = r->ang_mean;
            if (out_peak) *out_peak = r->ang_peak;
            if (out_unit) *out_unit = "deg";
            return r->ang_curve;
        default:
            if (out_mean) *out_mean = r->vel_mean;
            if (out_peak) *out_peak = r->vel_peak;
            if (out_unit) *out_unit = "m/s";
            return r->vel_curve;
    }
}

static void ac_draw_curve_line(EdRect plot, const float *vals, uint32_t n,
                               float y_max, uint32_t col, float w_pt, bool dashed) {
    if (!vals || n == 0u || y_max <= 1e-6f) return;
    if (n == 1u) {
        float py = plot.y + plot.h * (1.0f - ac_clampf(vals[0] / y_max, 0.0f, 1.0f));
        ed_ui_draw_line((EdVec2){ plot.x, py }, (EdVec2){ plot.x + plot.w, py }, w_pt, col, dashed);
        return;
    }
    uint32_t step = (n > 96u) ? (n / 96u) : 1u;
    EdVec2 prev = {
        plot.x,
        plot.y + plot.h * (1.0f - ac_clampf(vals[0] / y_max, 0.0f, 1.0f))
    };
    for (uint32_t i = step; i < n; i += step) {
        float u = (float)i / (float)(n - 1u);
        EdVec2 cur = {
            plot.x + u * plot.w,
            plot.y + plot.h * (1.0f - ac_clampf(vals[i] / y_max, 0.0f, 1.0f))
        };
        ed_ui_draw_line(prev, cur, w_pt, col, dashed);
        prev = cur;
    }
    if ((n - 1u) % step != 0u) {
        EdVec2 last = {
            plot.x + plot.w,
            plot.y + plot.h * (1.0f - ac_clampf(vals[n - 1u] / y_max, 0.0f, 1.0f))
        };
        ed_ui_draw_line(prev, last, w_pt, col, dashed);
    }
}

static void ac_draw_single_spark(EdRect card, const char *tag, const EdAnimReport *r,
                                 const float *vals, float mean, float peak, float y_max,
                                 const char *unit, uint32_t col, int32_t playhead) {
    ed_ui_draw_rect(card, ED_UI_RAD_CTRL, ED_COL_INPUT_WELL, ED_COL_BORDER, 1.0f);
    ed_ui_push_clip(card);

    char hdr[48];
    if (r && r->valid) {
        snprintf(hdr, sizeof(hdr), "%s: %s", tag, r->clip_name);
    } else {
        snprintf(hdr, sizeof(hdr), "%s: --", tag);
    }
    ed_ui_label_at((EdRect){ card.x + 5.0f, card.y + 2.0f, card.w - 10.0f, 12.0f },
                   hdr, ED_FONT_UI_SM, col, -1);

    EdRect plot = { card.x + 5.0f, card.y + 16.0f, fmaxf(8.0f, card.w - 10.0f),
                    fmaxf(8.0f, card.h - 31.0f) };
    /* Mean reference line */
    if (r && r->valid && y_max > 1e-6f) {
        float my = plot.y + plot.h * (1.0f - ac_clampf(mean / y_max, 0.0f, 1.0f));
        ed_ui_draw_line((EdVec2){ plot.x, my }, (EdVec2){ plot.x + plot.w, my },
                        1.0f, ed_col_with_alpha(col, 0.30f), true);
        ac_draw_curve_line(plot, vals, r->frames, y_max, col, 1.65f, false);

        /* Spike tick dots along top */
        for (uint32_t i = 0u; i < r->spike_count && i < 8u; ++i) {
            float u = (r->frames > 1u) ? ((float)r->spikes[i].frame / (float)(r->frames - 1u)) : 0.0f;
            ed_ui_draw_circle((EdVec2){ plot.x + u * plot.w, plot.y + 2.0f },
                              1.8f, ED_COL_ERR, 0u, 0.0f);
        }

        /* Playhead */
        if (playhead >= 0 && r->frames > 1u) {
            float u = ac_clampf((float)playhead / (float)(r->frames - 1u), 0.0f, 1.0f);
            float px = plot.x + u * plot.w;
            ed_ui_draw_line((EdVec2){ px, plot.y }, (EdVec2){ px, plot.y + plot.h },
                            1.0f, 0x88FFFFFFu, false);
        }

        char foot[48];
        snprintf(foot, sizeof(foot), "pk %.1f %s", (double)peak, unit);
        ed_ui_label_at((EdRect){ card.x + 5.0f, card.y + card.h - 14.0f, card.w - 10.0f, 12.0f },
                       foot, ED_FONT_UI_SM, ED_COL_TEXT_MUTED, -1);
    }

    ed_ui_pop_clip();
}

void ed_anim_compare_draw_sparklines(const EdAnimReport *a,
                                     const EdAnimReport *b,
                                     EdAnimSparkMetric metric,
                                     uint32_t playhead_frame,
                                     bool overlay,
                                     EdRect rect) {
    if (rect.w < 40.0f || rect.h < 36.0f) return;

    float ma = 0.0f, pa = 0.0f, mb = 0.0f, pb = 0.0f;
    const char *ua = "", *ub = "";
    const float *ca = ac_pick_curve(a, metric, &ma, &pa, &ua);
    const float *cb = ac_pick_curve(b, metric, &mb, &pb, &ub);
    const char *unit = ua[0] ? ua : ub;
    float y_max = fmaxf(fmaxf(pa, pb) * 1.12f, 0.05f);

    const uint32_t col_a = ED_COL_ACCENT;
    const uint32_t col_b = ED_COL_GOLD;

    if (overlay) {
        ed_ui_draw_rect(rect, ED_UI_RAD_CTRL, ED_COL_INPUT_WELL, ED_COL_BORDER, 1.0f);
        ed_ui_push_clip(rect);
        char hdr[64];
        snprintf(hdr, sizeof(hdr), "A:%s  vs  B:%s  (max %.1f %s)",
                 (a && a->valid) ? a->clip_name : "--",
                 (b && b->valid) ? b->clip_name : "--",
                 (double)y_max, unit);
        ed_ui_label_at((EdRect){ rect.x + 6.0f, rect.y + 2.0f, rect.w - 12.0f, 12.0f },
                       hdr, ED_FONT_UI_SM, ED_COL_TEXT_SECONDARY, -1);
        EdRect plot = { rect.x + 6.0f, rect.y + 16.0f, fmaxf(8.0f, rect.w - 12.0f),
                        fmaxf(8.0f, rect.h - 22.0f) };
        ed_ui_draw_line((EdVec2){ plot.x, plot.y + plot.h * 0.5f },
                        (EdVec2){ plot.x + plot.w, plot.y + plot.h * 0.5f },
                        1.0f, 0x12FFFFFFu, false);
        if (cb && b && b->valid) ac_draw_curve_line(plot, cb, b->frames, y_max, col_b, 1.5f, true);
        if (ca && a && a->valid) ac_draw_curve_line(plot, ca, a->frames, y_max, col_a, 1.8f, false);
        if (a && a->valid && a->frames > 1u) {
            float u = ac_clampf((float)playhead_frame / (float)(a->frames - 1u), 0.0f, 1.0f);
            float px = plot.x + u * plot.w;
            ed_ui_draw_line((EdVec2){ px, plot.y }, (EdVec2){ px, plot.y + plot.h },
                            1.0f, 0x88FFFFFFu, false);
        }
        ed_ui_pop_clip();
    } else {
        const float gap = 6.0f;
        float hw = (rect.w - gap) * 0.5f;
        EdRect ra = { rect.x, rect.y, hw, rect.h };
        EdRect rb = { rect.x + hw + gap, rect.y, hw, rect.h };
        ac_draw_single_spark(ra, "A", a, ca, ma, pa, y_max, unit, col_a, (int32_t)playhead_frame);
        ac_draw_single_spark(rb, "B", b, cb, mb, pb, y_max, unit, col_b, -1);
    }
}

/* -------------------------------------------------------------------------- */
/* 7. Compact Panel UI (`Animate -> Tools`)                                   */
/* -------------------------------------------------------------------------- */

static void ac_rescan(EdAnimCompareState *st, const EdAnimCompareCtx *ctx) {
    const EdRig *rig = ctx->rig;
    uint32_t ca = (ctx->clip_idx < BCR_CLIP_COUNT) ? ctx->clip_idx : 0u;
    if (st->clip_b_idx < 0 || (uint32_t)st->clip_b_idx >= BCR_CLIP_COUNT) {
        st->clip_b_idx = (int32_t)((ca + 1u) % BCR_CLIP_COUNT);
    }
    uint32_t cb = (uint32_t)st->clip_b_idx;

    (void)ed_anim_compare_analyze(rig, ca, &st->cfg, &st->rep_a);
    if (ctx->compare_clip) {
        (void)ed_anim_compare_analyze_clip(rig, ctx->compare_clip, &st->cfg, &st->rep_b);
    } else {
        (void)ed_anim_compare_analyze(rig, cb, &st->cfg, &st->rep_b);
    }
    ed_anim_compare_diff(&st->rep_a, &st->rep_b, &st->diff);

    st->cached_rig        = rig;
    st->cached_ext_b      = ctx->compare_clip;
    st->cached_hash       = rig->source_hash;
    st->cached_clip_a     = ca;
    st->cached_clip_b     = cb;
    st->cached_frames_a   = rig->clips[ca].frames;
    st->cached_frames_b   = ctx->compare_clip ? ctx->compare_clip->frames : rig->clips[cb].frames;
    st->cached_bones      = rig->bone_count;
    st->cached_dirty_mask = rig->clip_dirty_mask;
}

static void ac_fmt_bytes(uint32_t b, char *buf, size_t cap) {
    if (b >= 1024u) snprintf(buf, cap, "%.1f KB", (double)b / 1024.0);
    else snprintf(buf, cap, "%u B", b);
}

EdAnimCompareAction ed_anim_compare_draw_panel(EdAnimCompareState *st,
                                               const EdAnimCompareCtx *ctx) {
    if (!st || !ctx) return ED_AC_ACT_NONE;
    EdAnimCompareAction act = ED_AC_ACT_NONE;

    ed_ui_push_id_str("ed_anim_compare");

    EdRig *rig = ctx->rig;
    if (!rig || rig->bone_count == 0u || ctx->clip_idx >= BCR_CLIP_COUNT) {
        ed_ui_label("No active rig/clip to analyze.", ED_FONT_UI_SM, ED_COL_TEXT_MUTED);
        ed_ui_pop_id();
        return ED_AC_ACT_NONE;
    }

    const uint32_t ca = ctx->clip_idx;
    if (st->clip_b_idx < 0 || (uint32_t)st->clip_b_idx >= BCR_CLIP_COUNT) {
        st->clip_b_idx = (int32_t)((ca + 1u) % BCR_CLIP_COUNT);
    }
    uint32_t cb = (uint32_t)st->clip_b_idx;
    uint32_t fb = ctx->compare_clip ? ctx->compare_clip->frames : rig->clips[cb].frames;

    bool stale = (st->cached_rig != rig ||
                  st->cached_ext_b != ctx->compare_clip ||
                  st->cached_hash != rig->source_hash ||
                  st->cached_clip_a != ca ||
                  st->cached_clip_b != cb ||
                  st->cached_frames_a != rig->clips[ca].frames ||
                  st->cached_frames_b != fb ||
                  st->cached_bones != rig->bone_count ||
                  st->cached_dirty_mask != rig->clip_dirty_mask);
    if (stale && (st->auto_scan || !st->rep_a.valid)) {
        ac_rescan(st, ctx);
    }

    const EdAnimReport *r = &st->rep_a;

    /* Compact header: overall grade badge + score + Scan button */
    ed_ui_row_begin(3, (const float[]){ 0.24f, 0.48f, 0.28f });
    if (r->valid) {
        uint32_t gc = ed_anim_compare_grade_color(r->overall_grade);
        ed_ui_badge(ed_anim_compare_grade_str(r->overall_grade),
                    ed_col_with_alpha(gc, 0.22f), gc);
        ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_PRIMARY,
                        "%.0f/100  %uf", (double)r->overall_score, r->frames);
    } else {
        ed_ui_badge("--", ED_COL_RAISED, ED_COL_TEXT_MUTED);
        ed_ui_label("Empty clip", ED_FONT_UI_SM, ED_COL_TEXT_MUTED);
    }
    if (ed_ui_button("Scan", ED_BTN_GHOST)) {
        ac_rescan(st, ctx);
        ac_set_status(st, false, "Scanned %s (%u frames)", r->clip_name, r->frames);
        act = ED_AC_ACT_SCANNED;
    }
    ed_ui_row_end();

    static const char *const k_tabs[3] = { "Doctor", "Compare", "BAT" };
    st->active_tab = ed_ui_tabs("ac_tabs", k_tabs, 3, st->active_tab);
    ed_ui_spacing(2.0f);

    if (st->active_tab == 0) {
        /* ---------------- 1. Foot-Skate ---------------- */
        if (ed_ui_section("Foot-Skate", true)) {
            bool bad = (r->skate_total_spans > 0u);
            ed_ui_label_fmt(ED_FONT_MONO, bad ? ED_COL_WARN : ED_COL_OK,
                            "%u spans | max %.1f cm/f (%u feet)",
                            r->skate_total_spans, (double)r->skate_max_cm_frame,
                            (uint32_t)r->foot_bone_count);
            if (bad) {
                if (ed_ui_button("Plant Feet", ED_BTN_PRIMARY)) {
                    if (ctx->on_before_edit) ctx->on_before_edit(ctx->user, "Plant Feet");
                    uint32_t n = ed_anim_compare_plant_feet(rig, ca, r);
                    if (ctx->on_after_edit) ctx->on_after_edit(ctx->user, n == 0u);
                    ac_rescan(st, ctx);
                    ac_set_status(st, false, "Planted %u skating span(s)", n);
                    ed_ui_toast(ED_TOAST_OK, "Planted %u foot-skate span(s)", n);
                    act = ED_AC_ACT_PLANTED_FEET;
                }
                uint32_t show = (r->skate_span_count > 6u) ? 6u : r->skate_span_count;
                for (uint32_t i = 0u; i < show; ++i) {
                    const EdSkateSpan *sp = &r->skate_spans[i];
                    const char *bn = (sp->bone < rig->bone_count) ? rig->bones[sp->bone].name : "?";
                    ed_ui_push_id_u64(1000u + i);
                    ed_ui_row_begin(2, (const float[]){ 0.68f, 0.32f });
                    ed_ui_label_fmt(ED_FONT_UI_SM, ED_COL_TEXT_SECONDARY,
                                    "%.12s %.1fcm/f", bn, (double)sp->max_cm_frame);
                    char jb[20];
                    snprintf(jb, sizeof(jb), "F%u-%u", (uint32_t)sp->f_start, (uint32_t)sp->f_end);
                    if (ed_ui_button(jb, ED_BTN_GHOST)) {
                        if (ctx->out_jump_frame) *ctx->out_jump_frame = sp->f_start;
                        act = ED_AC_ACT_JUMP_FRAME;
                    }
                    ed_ui_row_end();
                    ed_ui_pop_id();
                }
            }
        }

        /* ---------------- 2. Ground Penetration ---------------- */
        if (ed_ui_section("Ground Floor", true)) {
            bool bad = (r->ground.min_y_m < st->cfg.ground_eps_m);
            ed_ui_label_fmt(ED_FONT_MONO, bad ? ED_COL_ERR : ED_COL_OK,
                            "min Y %.3fm | %u bad f",
                            (double)r->ground.min_y_m, r->ground.pen_frame_count);
            if (r->ground.has_lod0) {
                ed_ui_label_fmt(ED_FONT_UI_SM, ED_COL_TEXT_MUTED,
                                "bone %.3fm  LOD0 %.3fm (%u hits)",
                                (double)r->ground.min_bone_y_m,
                                (double)r->ground.min_vert_y_m,
                                r->ground.pen_vert_hits);
            }
            if (bad) {
                ed_ui_row_begin(2, (const float[]){ 0.62f, 0.38f });
                if (ed_ui_button("Lift to Floor", ED_BTN_PRIMARY)) {
                    if (ctx->on_before_edit) ctx->on_before_edit(ctx->user, "Lift to Floor");
                    float dy = ed_anim_compare_lift_to_floor(rig, ca, 0.0f,
                                                             st->cfg.lift_per_frame, r);
                    if (ctx->on_after_edit) ctx->on_after_edit(ctx->user, dy <= 0.0f);
                    ac_rescan(st, ctx);
                    ac_set_status(st, false, "Lifted +%.1f cm", (double)(dy * 100.0f));
                    ed_ui_toast(ED_TOAST_OK, "Lifted clip +%.1f cm to floor", (double)(dy * 100.0f));
                    act = ED_AC_ACT_LIFTED_FLOOR;
                }
                uint32_t wf = (r->ground.min_vert_y_m < r->ground.min_bone_y_m)
                    ? r->ground.worst_vert_frame : r->ground.worst_bone_frame;
                char jb[16];
                snprintf(jb, sizeof(jb), "Go F%u", wf);
                if (ed_ui_button(jb, ED_BTN_GHOST)) {
                    if (ctx->out_jump_frame) *ctx->out_jump_frame = wf;
                    act = ED_AC_ACT_JUMP_FRAME;
                }
                ed_ui_row_end();
                (void)ed_ui_checkbox("Per-frame lift", &st->cfg.lift_per_frame);
            }
        }

        /* ---------------- 3. Loop Seam ---------------- */
        if (ed_ui_section("Loop Seam", true)) {
            uint32_t sc = ed_anim_compare_grade_color(r->seam.grade);
            ed_ui_row_begin(2, (const float[]){ 0.72f, 0.28f });
            ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_PRIMARY,
                            "%.1f deg | %.1f cm",
                            (double)r->seam.max_angle_deg,
                            (double)(r->seam.max_pos_m * 100.0f));
            char gb[16];
            snprintf(gb, sizeof(gb), "%s %.0f",
                     ed_anim_compare_grade_str(r->seam.grade), (double)r->seam.score);
            ed_ui_badge(gb, ed_col_with_alpha(sc, 0.22f), sc);
            ed_ui_row_end();

            if (!r->seam.is_loop) {
                ed_ui_label("One-shot clip (loop = 0)", ED_FONT_UI_SM, ED_COL_TEXT_MUTED);
            }
            if (r->frames >= 3u && r->seam.score < 98.0f) {
                int32_t bf = (int32_t)st->cfg.seam_blend_frames;
                if (ed_ui_slider_i32("Blend Frames", &bf, 2, 16,
                                     (int32_t)ED_AC_DEFAULT_SEAM_BLEND) & ED_EDIT_CHANGED) {
                    st->cfg.seam_blend_frames = (uint32_t)bf;
                }
                if (ed_ui_button("Heal Seam", ED_BTN_PRIMARY)) {
                    if (ctx->on_before_edit) ctx->on_before_edit(ctx->user, "Heal Loop Seam");
                    bool ok = ed_anim_compare_heal_seam(rig, ca, st->cfg.seam_blend_frames);
                    if (ctx->on_after_edit) ctx->on_after_edit(ctx->user, !ok);
                    ac_rescan(st, ctx);
                    if (ok) {
                        ac_set_status(st, false, "Healed seam -> %.0f (%s)",
                                      (double)st->rep_a.seam.score,
                                      ed_anim_compare_grade_str(st->rep_a.seam.grade));
                    } else {
                        ac_set_status(st, true, "Heal seam failed");
                    }
                    if (ok) ed_ui_toast(ED_TOAST_OK, "Loop seam healed (%.0f)",
                                        (double)st->rep_a.seam.score);
                    act = ED_AC_ACT_HEALED_SEAM;
                }
            }
        }

        /* ---------------- 4. Pop / Jerk Spikes ---------------- */
        if (ed_ui_section("Pops & Jerk (>3s)", true)) {
            bool bad = (r->spike_total_count > 0u);
            ed_ui_label_fmt(ED_FONT_MONO, bad ? ED_COL_WARN : ED_COL_OK,
                            "%u spikes | max %.1f deg/f",
                            r->spike_total_count, (double)r->omega_max_deg);
            if (r->rotlerp_warn_count > 0u) {
                ed_ui_label_fmt(ED_FONT_UI_SM, ED_COL_ERR,
                                "%u step(s) > 35 deg/f (lerp shrink)",
                                r->rotlerp_warn_count);
            }
            uint32_t show = (r->spike_count > 8u) ? 8u : r->spike_count;
            for (uint32_t i = 0u; i < show; ++i) {
                const EdAnimSpike *sp = &r->spikes[i];
                const char *bn = (sp->bone < rig->bone_count) ? rig->bones[sp->bone].name : "?";
                ed_ui_push_id_u64(2000u + i);
                ed_ui_row_begin(2, (const float[]){ 0.70f, 0.30f });
                ed_ui_label_fmt(ED_FONT_UI_SM,
                                sp->rotlerp_warn ? ED_COL_ERR : ED_COL_TEXT_SECONDARY,
                                "%.10s %.0fd %.1fs",
                                bn, (double)(sp->is_accel ? sp->ang_acc_deg : sp->ang_vel_deg),
                                (double)sp->z_score);
                char jb[16];
                snprintf(jb, sizeof(jb), "F%u", (uint32_t)sp->frame);
                if (ed_ui_button(jb, ED_BTN_GHOST)) {
                    if (ctx->out_jump_frame) *ctx->out_jump_frame = sp->frame;
                    act = ED_AC_ACT_JUMP_FRAME;
                }
                ed_ui_row_end();
                ed_ui_pop_id();
            }
        }

        /* ---------------- Thresholds ---------------- */
        if (ed_ui_section("Thresholds", false)) {
            bool cfg_chg = false;
            if (ed_ui_slider_f32("Foot Y", &st->cfg.foot_height_m, 0.02f, 0.35f, "%.2f m",
                                 ED_AC_DEFAULT_FOOT_Y_M) & ED_EDIT_CHANGED) cfg_chg = true;
            if (ed_ui_slider_f32("Skate", &st->cfg.skate_thresh_cm, 0.25f, 6.0f, "%.2f cm",
                                 ED_AC_DEFAULT_SKATE_CM) & ED_EDIT_CHANGED) cfg_chg = true;
            if (ed_ui_slider_f32("Floor Eps", &st->cfg.ground_eps_m, -0.10f, 0.0f, "%.3f m",
                                 ED_AC_DEFAULT_GROUND_EPS_M) & ED_EDIT_CHANGED) cfg_chg = true;
            if (ed_ui_slider_f32("Spike Sigma", &st->cfg.spike_sigma, 2.0f, 6.0f, "%.1f",
                                 ED_AC_DEFAULT_SPIKE_SIGMA) & ED_EDIT_CHANGED) cfg_chg = true;
            if (ed_ui_checkbox("Subtract treadmill", &st->cfg.subtract_treadmill)) cfg_chg = true;
            if (ed_ui_checkbox("Check LOD0 verts", &st->cfg.check_lod0_verts)) cfg_chg = true;
            if (cfg_chg) ac_rescan(st, ctx);
        }
    } else if (st->active_tab == 1) {
        /* ---------------- Side-by-Side 2-Clip Compare ---------------- */
        if (!ctx->compare_clip) {
            static const char *const k_fallback[BCR_CLIP_COUNT] = { "idle", "run", "attack", "hit" };
            const char *items[BCR_CLIP_COUNT];
            for (uint32_t i = 0u; i < BCR_CLIP_COUNT; ++i) {
                items[i] = rig->clips[i].name[0] ? rig->clips[i].name : k_fallback[i];
            }
            int sel = st->clip_b_idx;
            if (ed_ui_dropdown("Clip B", &sel, items, (int)BCR_CLIP_COUNT)) {
                st->clip_b_idx = sel;
                ac_rescan(st, ctx);
                act = ED_AC_ACT_COMPARE_PICK;
            }
        }

        static const char *const k_mnames[ED_AC_METRIC_COUNT] = { "Vel", "Energy", "Ang" };
        ed_ui_row_begin(3, NULL);
        for (uint32_t m = 0u; m < ED_AC_METRIC_COUNT; ++m) {
            if (ed_ui_chip(k_mnames[m], st->metric == (EdAnimSparkMetric)m)) {
                st->metric = (EdAnimSparkMetric)m;
            }
        }
        ed_ui_row_end();

        EdRect sr = ed_ui_next_rect(88.0f);
        ed_anim_compare_draw_sparklines(&st->rep_a, &st->rep_b, st->metric,
                                        ctx->frame, st->overlay_mode, sr);
        (void)ed_ui_checkbox("Overlay A & B", &st->overlay_mode);

        if (st->diff.valid) {
            const EdAnimClipDiff *d = &st->diff;
            ed_ui_separator();
            ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_PRIMARY,
                            "Frames: %+d (%+.2fs)", d->frame_delta, (double)d->duration_delta_s);
            ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_SECONDARY,
                            "Vel mean %+.0f%% | pk %+.0f%%",
                            (double)d->vel_mean_pct, (double)d->vel_peak_pct);
            ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_SECONDARY,
                            "Eng mean %+.0f%% | pk %+.0f%%",
                            (double)d->energy_mean_pct, (double)d->energy_peak_pct);
            ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_MUTED,
                            "RMS dV %.2f m/s | dE %.1f J",
                            (double)d->vel_curve_rms, (double)d->energy_curve_rms);
            ed_ui_label_fmt(ED_FONT_MONO,
                            (d->score_delta >= 0.0f) ? ED_COL_OK : ED_COL_WARN,
                            "Score %+.0f | BAT %+d B",
                            (double)d->score_delta, d->bat_bytes_delta);
        }
    } else {
        /* ---------------- BAT Memory & FP16 Budget ---------------- */
        const EdBatBudgetInfo *bt = &r->bat;
        char s_clip[24], s_bud[24], s_rig[24], s_rbud[24], s_raw[24];
        ac_fmt_bytes(bt->bat_bytes, s_clip, sizeof(s_clip));
        ac_fmt_bytes(bt->clip_budget_bytes, s_bud, sizeof(s_bud));
        ac_fmt_bytes(bt->rig_total_bytes, s_rig, sizeof(s_rig));
        ac_fmt_bytes(bt->rig_budget_bytes, s_rbud, sizeof(s_rbud));
        ac_fmt_bytes(bt->raw_f32_bytes, s_raw, sizeof(s_raw));

        ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_PRIMARY,
                        "%u x %u x 24 B = %u B",
                        bt->bone_count, bt->frames, bt->bat_bytes);
        ed_ui_label_fmt(ED_FONT_UI_SM, ED_COL_TEXT_MUTED,
                        "Raw f32: %s (2.0x / -50%% via f16)", s_raw);

        float cf = (bt->clip_budget_bytes > 0u)
            ? ((float)bt->bat_bytes / (float)bt->clip_budget_bytes) : 0.0f;
        char clbl[48];
        snprintf(clbl, sizeof(clbl), "Clip %s / %s", s_clip, s_bud);
        ed_ui_progress_bar(clbl, ac_clampf(cf, 0.0f, 1.0f),
                           (cf > 1.0f) ? ED_COL_ERR : ((cf > 0.8f) ? ED_COL_WARN : ED_COL_OK));

        float rf = (bt->rig_budget_bytes > 0u)
            ? ((float)bt->rig_total_bytes / (float)bt->rig_budget_bytes) : 0.0f;
        char rlbl[48];
        snprintf(rlbl, sizeof(rlbl), "Rig %s / %s", s_rig, s_rbud);
        ed_ui_progress_bar(rlbl, ac_clampf(rf, 0.0f, 1.0f),
                           (rf > 1.0f) ? ED_COL_ERR : ((rf > 0.8f) ? ED_COL_WARN : ED_COL_ACCENT));

        ed_ui_separator();
        ed_ui_label("FP16 QUANTIZATION ERROR", ED_FONT_UI_SM, ED_COL_TEXT_MUTED);
        bool err_hi = (bt->f16_max_pos_err_mm > 5.0f || bt->f16_clamped_count > 0u);
        ed_ui_label_fmt(ED_FONT_MONO, err_hi ? ED_COL_WARN : ED_COL_OK,
                        "Max: %.5f  RMS: %.5f",
                        (double)bt->f16_max_err, (double)bt->f16_rms_err);
        ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_SECONDARY,
                        "Rot: %.5f  Pos: %.2f mm",
                        (double)bt->f16_max_rot_err, (double)bt->f16_max_pos_err_mm);
        const char *wb = (bt->f16_worst_bone < rig->bone_count)
            ? rig->bones[bt->f16_worst_bone].name : "?";
        ed_ui_label_fmt(ED_FONT_UI_SM, ED_COL_TEXT_MUTED,
                        "Worst: F%u %.14s | clamp %u",
                        bt->f16_worst_frame, wb, bt->f16_clamped_count);
    }

    if (st->status[0] != '\0') {
        ed_ui_spacing(2.0f);
        ed_ui_label(st->status, ED_FONT_UI_SM,
                    st->status_is_err ? ED_COL_ERR : ED_COL_TEXT_MUTED);
    }

    ed_ui_pop_id();
    return act;
}

EdAnimCompareAction ed_anim_compare_draw(EdAnimCompareState *st,
                                         const EdAnimCompareCtx *ctx,
                                         EdRect rect) {
    if (!st || !ctx) return ED_AC_ACT_NONE;
    EdAnimCompareAction act = ED_AC_ACT_NONE;
    if (!ed_ui_panel_begin("Anim Doctor", rect, true)) {
        return ED_AC_ACT_NONE;
    }
    act = ed_anim_compare_draw_panel(st, ctx);
    ed_ui_panel_end();
    return act;
}