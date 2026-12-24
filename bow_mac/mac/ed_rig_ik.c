/*
 * bow Wave 8 — Zero-Pop Analytic 2-Bone IK, FABRIK, Ground-Lock Pins & Mirroring
 *
 * Single-source FK: every solver writes directly into canonical EdKeyTrks local
 * delta-from-rest transforms (no dual DEF/FK/IK rig clutter, no manual pole_angle).
 *   - Analytic 2-bone IK: C1 soft-IK anti-pop + exact inverse, automatic bind-pose
 *     bend-plane pole vector, manual pole override, flip-guard `last_v`, and
 *     singularity-safe fallback when collinear/zero-length.
 *   - FABRIK multi-bone IK: cone & hinge-plane angular limits, writes back to FK.
 *   - 1-click Bone/Foot Pinning (Ground-Lock): world-space [f_start, f_end] with
 *     sole_off, treadmill_vel, ED_PIN_USE_TAIL (e.g. blight_beetle tibia), and
 *     automatic contact-span detection.
 *   - Gauge-invariant X-axis pose copy/paste-flipped (`M' = S * M * S`).
 */

#include "ed_rig.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

#define IK_PI  3.14159265358979323846f
#define IK_EPS 1e-6f

/* -------------------------------------------------------------------------- */
/* Compact 4-lane-safe Vec / Quat / Mat34 Math                                */
/* -------------------------------------------------------------------------- */

static inline float ik_dot(const float a[4], const float b[4]) {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

static inline float ik_len(const float a[4]) {
    return sqrtf(ik_dot(a, a));
}

static inline void ik_sub(const float a[4], const float b[4], float o[4]) {
    o[0] = a[0] - b[0]; o[1] = a[1] - b[1]; o[2] = a[2] - b[2]; o[3] = 0.0f;
}

static inline void ik_scale(const float a[4], float s, float o[4]) {
    o[0] = a[0] * s; o[1] = a[1] * s; o[2] = a[2] * s; o[3] = 0.0f;
}

static inline void ik_cross(const float a[4], const float b[4], float o[4]) {
    float x = a[1] * b[2] - a[2] * b[1];
    float y = a[2] * b[0] - a[0] * b[2];
    float z = a[0] * b[1] - a[1] * b[0];
    o[0] = x; o[1] = y; o[2] = z; o[3] = 0.0f;
}

static inline bool ik_norm(const float a[4], float o[4]) {
    float l = ik_len(a);
    if (!isfinite(l) || l < 1e-8f) {
        o[0] = 0.0f; o[1] = 0.0f; o[2] = 0.0f; o[3] = 0.0f;
        return false;
    }
    float inv = 1.0f / l;
    o[0] = a[0] * inv; o[1] = a[1] * inv; o[2] = a[2] * inv; o[3] = 0.0f;
    return true;
}

static inline void ik_any_ortho(const float u[4], float o[4]) {
    float ref[4] = { 0.0f, 0.0f, 1.0f, 0.0f };
    if (fabsf(u[2]) > 0.85f) { ref[0] = 1.0f; ref[2] = 0.0f; }
    float c[4];
    ik_cross(u, ref, c);
    if (!ik_norm(c, o)) { o[0] = 0.0f; o[1] = 1.0f; o[2] = 0.0f; o[3] = 0.0f; }
}

static inline EdMat34 ik_m34_ident(void) {
    EdMat34 m = {{ 1,0,0,0, 0,1,0,0, 0,0,1,0 }};
    return m;
}

static EdMat34 ik_m34_mul(const EdMat34 *a, const EdMat34 *b) {
    EdMat34 c;
    for (int i = 0; i < 3; ++i) {
        const float *ar = &a->r[i * 4];
        c.r[i * 4 + 0] = ar[0] * b->r[0] + ar[1] * b->r[4] + ar[2] * b->r[8];
        c.r[i * 4 + 1] = ar[0] * b->r[1] + ar[1] * b->r[5] + ar[2] * b->r[9];
        c.r[i * 4 + 2] = ar[0] * b->r[2] + ar[1] * b->r[6] + ar[2] * b->r[10];
        c.r[i * 4 + 3] = ar[0] * b->r[3] + ar[1] * b->r[7] + ar[2] * b->r[11] + ar[3];
    }
    return c;
}

static EdMat34 ik_m34_inv(const EdMat34 *m) {
    double a00 = m->r[0], a01 = m->r[1], a02 = m->r[2];
    double a10 = m->r[4], a11 = m->r[5], a12 = m->r[6];
    double a20 = m->r[8], a21 = m->r[9], a22 = m->r[10];
    double c00 = a11 * a22 - a12 * a21;
    double c01 = a12 * a20 - a10 * a22;
    double c02 = a10 * a21 - a11 * a20;
    double det = a00 * c00 + a01 * c01 + a02 * c02;
    if (!isfinite(det) || fabs(det) < 1e-12) return ik_m34_ident();
    double inv = 1.0 / det;
    double i00 = c00 * inv, i01 = (a02 * a21 - a01 * a22) * inv, i02 = (a01 * a12 - a02 * a11) * inv;
    double i10 = c01 * inv, i11 = (a00 * a22 - a02 * a20) * inv, i12 = (a02 * a10 - a00 * a12) * inv;
    double i20 = c02 * inv, i21 = (a01 * a20 - a00 * a21) * inv, i22 = (a00 * a11 - a01 * a10) * inv;
    double tx = m->r[3], ty = m->r[7], tz = m->r[11];
    EdMat34 out;
    out.r[0]  = (float)i00; out.r[1]  = (float)i01; out.r[2]  = (float)i02;
    out.r[3]  = (float)(-(i00 * tx + i01 * ty + i02 * tz));
    out.r[4]  = (float)i10; out.r[5]  = (float)i11; out.r[6]  = (float)i12;
    out.r[7]  = (float)(-(i10 * tx + i11 * ty + i12 * tz));
    out.r[8]  = (float)i20; out.r[9]  = (float)i21; out.r[10] = (float)i22;
    out.r[11] = (float)(-(i20 * tx + i21 * ty + i22 * tz));
    return out;
}

static inline void ik_m34_xform_pt(const EdMat34 *m, const float p[4], float o[4]) {
    float x = m->r[0] * p[0] + m->r[1] * p[1] + m->r[2]  * p[2] + m->r[3];
    float y = m->r[4] * p[0] + m->r[5] * p[1] + m->r[6]  * p[2] + m->r[7];
    float z = m->r[8] * p[0] + m->r[9] * p[1] + m->r[10] * p[2] + m->r[11];
    o[0] = x; o[1] = y; o[2] = z; o[3] = 1.0f;
}

static inline void ik_m34_get_pos(const EdMat34 *m, float o[4]) {
    o[0] = m->r[3]; o[1] = m->r[7]; o[2] = m->r[11]; o[3] = 1.0f;
}

/* Shortest-arc rotation matrix rotating unit `from` to unit `to` (about origin) */
static EdMat34 ik_rot_from_to(const float from[4], const float to[4]) {
    float f[4], t[4];
    if (!ik_norm(from, f) || !ik_norm(to, t)) return ik_m34_ident();
    float c = ik_dot(f, t);
    if (c > 0.999999f) return ik_m34_ident();
    float q[4];
    if (c < -0.999999f) {
        float ax[4];
        ik_any_ortho(f, ax);
        q[0] = ax[0]; q[1] = ax[1]; q[2] = ax[2]; q[3] = 0.0f;
    } else {
        float v[4];
        ik_cross(f, t, v);
        q[0] = v[0]; q[1] = v[1]; q[2] = v[2]; q[3] = 1.0f + c;
        float inv = 1.0f / sqrtf(q[0]*q[0] + q[1]*q[1] + q[2]*q[2] + q[3]*q[3]);
        q[0] *= inv; q[1] *= inv; q[2] *= inv; q[3] *= inv;
    }
    float x = q[0], y = q[1], z = q[2], w = q[3];
    float xx = x*x, yy = y*y, zz = z*z;
    float xy = x*y, xz = x*z, yz = y*z;
    float wx = w*x, wy = w*y, wz = w*z;
    EdMat34 r = {{
        1.0f - 2.0f*(yy + zz), 2.0f*(xy - wz),        2.0f*(xz + wy),        0.0f,
        2.0f*(xy + wz),        1.0f - 2.0f*(xx + zz), 2.0f*(yz - wx),        0.0f,
        2.0f*(xz - wy),        2.0f*(yz + wx),        1.0f - 2.0f*(xx + yy), 0.0f
    }};
    return r;
}

static EdMat34 ik_rot_from_quat(const float q_in[4]) {
    float l = sqrtf(q_in[0]*q_in[0] + q_in[1]*q_in[1] + q_in[2]*q_in[2] + q_in[3]*q_in[3]);
    if (!isfinite(l) || l < 1e-8f) return ik_m34_ident();
    float inv = 1.0f / l;
    float x = q_in[0]*inv, y = q_in[1]*inv, z = q_in[2]*inv, w = q_in[3]*inv;
    float xx = x*x, yy = y*y, zz = z*z;
    float xy = x*y, xz = x*z, yz = y*z;
    float wx = w*x, wy = w*y, wz = w*z;
    EdMat34 r = {{
        1.0f - 2.0f*(yy + zz), 2.0f*(xy - wz),        2.0f*(xz + wy),        0.0f,
        2.0f*(xy + wz),        1.0f - 2.0f*(xx + zz), 2.0f*(yz - wx),        0.0f,
        2.0f*(xz - wy),        2.0f*(yz + wx),        1.0f - 2.0f*(xx + yy), 0.0f
    }};
    return r;
}

/* Rotate bone `b`'s model matrix around its own head by world-space rotation `R_w`,
 * write back into `pose->local[b]`, and update `pose->model` & `pose->skin` for
 * `b` and all its descendants. */
static void ik_update_fk_subtree(const EdRig *r, EdPoseSample *pose, uint32_t dirty_mask) {
    uint32_t prop = dirty_mask;
    for (uint32_t ti = 0u; ti < r->bone_count; ++ti) {
        uint32_t b = r->topo[ti];
        int16_t p = r->bones[b].parent;
        if (p >= 0 && (prop & (1u << (uint32_t)p)) != 0u) {
            prop |= (1u << b);
        }
        if ((prop & (1u << b)) == 0u) continue;
        EdMat34 d;
        ed_rig_mat34_compose(&pose->local[b], &d);
        EdMat34 bd = ik_m34_mul(&r->bones[b].bind_local, &d);
        if (p >= 0) {
            pose->model[b] = ik_m34_mul(&pose->model[p], &bd);
        } else {
            pose->model[b] = bd;
        }
        pose->skin[b] = ik_m34_mul(&pose->model[b], &r->bones[b].inv_bind);
    }
}

static void ik_apply_world_rot_to_bone(const EdRig *r, EdPoseSample *pose,
                                       uint32_t b, const EdMat34 *r_w) {
    EdMat34 p_old = pose->model[b];
    EdMat34 p_new = ik_m34_mul(r_w, &p_old);
    /* Keep pivot (head) anchored */
    p_new.r[3]  = p_old.r[3];
    p_new.r[7]  = p_old.r[7];
    p_new.r[11] = p_old.r[11];

    int16_t par = r->bones[b].parent;
    EdMat34 parent_bind = (par >= 0)
        ? ik_m34_mul(&pose->model[par], &r->bones[b].bind_local)
        : r->bones[b].bind_local;
    EdMat34 inv_pb = ik_m34_inv(&parent_bind);
    EdMat34 d_new  = ik_m34_mul(&inv_pb, &p_new);

    float prev_q[4] = {
        pose->local[b].q[0], pose->local[b].q[1],
        pose->local[b].q[2], pose->local[b].q[3]
    };
    EdKeyTrks nk = pose->local[b];
    ed_rig_mat34_decompose(&d_new, &nk, prev_q);
    /* Preserve metadata (tick, ease, interp, kind, etc.) */
    memcpy(pose->local[b].t, nk.t, 16u);
    memcpy(pose->local[b].q, nk.q, 16u);
    memcpy(pose->local[b].s, nk.s, 16u);
    memcpy(pose->local[b].k, nk.k, 16u);
    pose->local[b].flags |= ED_KF_DIRTY;

    ik_update_fk_subtree(r, pose, 1u << b);
}

static void ik_set_bone_world_rot(const EdRig *r, EdPoseSample *pose,
                                  uint32_t b, const float rot_q[4]) {
    EdMat34 target_r = ik_rot_from_quat(rot_q);
    /* Extract current rotation of model[b] via decompose */
    EdKeyTrks cur_k;
    ed_rig_mat34_decompose(&pose->model[b], &cur_k, NULL);
    EdMat34 cur_r = ik_rot_from_quat(cur_k.q);
    /* Transpose of cur_r */
    EdMat34 cur_rt = {{
        cur_r.r[0], cur_r.r[4], cur_r.r[8],  0.0f,
        cur_r.r[1], cur_r.r[5], cur_r.r[9],  0.0f,
        cur_r.r[2], cur_r.r[6], cur_r.r[10], 0.0f
    }};
    EdMat34 delta = ik_m34_mul(&target_r, &cur_rt);
    ik_apply_world_rot_to_bone(r, pose, b, &delta);
}

/* -------------------------------------------------------------------------- */
/* Soft-IK (C1 Anti-Pop + Exact Inverse)                                      */
/* -------------------------------------------------------------------------- */

float ed_ik_soft_len(float d, float l_max, float soft_frac) {
    if (!isfinite(d) || d <= 0.0f) return 0.0f;
    if (!isfinite(l_max) || l_max <= IK_EPS) return 0.0f;
    if (soft_frac <= 0.0f) return (d < l_max) ? d : l_max;
    if (soft_frac > 0.5f) soft_frac = 0.5f;
    float ds = soft_frac * l_max;
    float da = l_max - ds;
    if (ds <= IK_EPS || d <= da) return (d < l_max) ? d : l_max;
    return l_max - ds * expf(-(d - da) / ds);
}

float ed_ik_soft_inv(float d_soft, float l_max, float soft_frac) {
    if (!isfinite(d_soft) || d_soft <= 0.0f) return 0.0f;
    if (!isfinite(l_max) || l_max <= IK_EPS) return 0.0f;
    if (soft_frac <= 0.0f) return d_soft;
    if (soft_frac > 0.5f) soft_frac = 0.5f;
    float ds = soft_frac * l_max;
    float da = l_max - ds;
    if (ds <= IK_EPS || d_soft <= da) return d_soft;
    float u = (l_max - d_soft) / ds;
    if (u < 1e-6f) u = 1e-6f;
    return da - ds * logf(u);
}

/* -------------------------------------------------------------------------- */
/* Auto-Detect Limb Chains                                                    */
/* -------------------------------------------------------------------------- */

static void ik_compute_bind_pole(const EdRig *r, EdLimbChain *ch) {
    const float *a = r->bones[ch->root].head;
    const float *b = r->bones[ch->mid].head;
    const float *c = (ch->end == ch->mid) ? r->bones[ch->mid].tail : r->bones[ch->end].head;

    float ac[4], ab[4], u[4], proj[4], bend[4];
    ik_sub(c, a, ac);
    ik_sub(b, a, ab);
    float l_ac = ik_len(ac);
    float pole_dist = fmaxf(0.25f, l_ac * 0.65f);
    bool ok = false;
    if (ik_norm(ac, u)) {
        float t = ik_dot(ab, u);
        ik_scale(u, t, proj);
        ik_sub(ab, proj, bend);
        if (ik_len(bend) > 0.01f * fmaxf(l_ac, 0.1f)) {
            ok = ik_norm(bend, bend);
        }
    }
    if (!ok) {
        /* Fallback bend hint: forward (+Z) for legs/knees, up (+Y) for insect legs */
        float hint[4] = { 0.0f, 0.0f, 1.0f, 0.0f };
        if (strstr(r->bones[ch->root].name, "femur") != NULL) {
            hint[1] = 1.0f; hint[2] = 0.0f;
        } else if (strstr(r->bones[ch->root].name, "f_upper") != NULL ||
                   strstr(r->bones[ch->root].name, "arm") != NULL) {
            hint[2] = -1.0f;
        }
        if (ik_norm(ac, u)) {
            float t = ik_dot(hint, u);
            ik_scale(u, t, proj);
            ik_sub(hint, proj, bend);
            if (!ik_norm(bend, bend)) ik_any_ortho(u, bend);
        } else {
            memcpy(bend, hint, 16u);
        }
    }

    float pole_w[4] = {
        b[0] + bend[0] * pole_dist,
        b[1] + bend[1] * pole_dist,
        b[2] + bend[2] * pole_dist,
        1.0f
    };
    int16_t par = r->bones[ch->root].parent;
    if (par >= 0) {
        ik_m34_xform_pt(&r->bones[par].inv_bind, pole_w, ch->pole_local);
    } else {
        memcpy(ch->pole_local, pole_w, 16u);
    }
    ch->pole_local[3] = pole_dist;
    ch->last_v[0] = bend[0];
    ch->last_v[1] = bend[1];
    ch->last_v[2] = bend[2];
    ch->last_v[3] = ED_RIG_SOFT_IK_DEFAULT;
}

uint32_t ed_ik_auto_detect_chains(EdRig *r) {
    if (!r || r->bone_count < 2u) return 0u;
    r->chain_count = 0u;

    /* Pass 1: feet / paws / hooves / hands / fists with 2-bone or 3-bone limb parents */
    for (uint32_t b = 0u; b < r->bone_count && r->chain_count < ED_MAX_CHAINS; ++b) {
        const EdBone *eb = &r->bones[b];
        if (eb->role != ED_ROLE_FOOT) continue;
        int16_t mid = eb->parent;
        if (mid < 0) continue;
        int16_t root = r->bones[mid].parent;
        if (root >= 0 && r->bones[root].role == ED_ROLE_LIMB &&
            r->bones[mid].role == ED_ROLE_LIMB) {
            EdLimbChain ch;
            memset(&ch, 0, sizeof(ch));
            ch.root = (uint8_t)root;
            ch.mid  = (uint8_t)mid;
            ch.end  = (uint8_t)b;
            ch.chain_len = 2u;
            ch.ik_mode   = 1u; /* 2-bone */
            ch.max_stretch = 1.0f;
            /* Check for 3-segment digitigrade leg (e.g. wendigo thigh->shin->hock->hoof) */
            int16_t gp = r->bones[root].parent;
            if (gp >= 0 && r->bones[gp].role == ED_ROLE_LIMB &&
                strstr(r->bones[gp].name, "clav") == NULL) {
                ch.root = (uint8_t)gp;
                ch.chain_len = 3u;
                ch.ik_mode   = 2u; /* FABRIK */
            }
            ik_compute_bind_pole(r, &ch);
            r->chains[r->chain_count++] = ch;
        } else if (r->bones[mid].role == ED_ROLE_LIMB) {
            /* 2-bone insect leg where foot IS the tibia (end == mid uses tail) */
            EdLimbChain ch;
            memset(&ch, 0, sizeof(ch));
            ch.root = (uint8_t)mid;
            ch.mid  = (uint8_t)b;
            ch.end  = (uint8_t)b; /* sentinel: effector is mid's tail */
            ch.chain_len = 2u;
            ch.ik_mode   = 1u;
            ch.max_stretch = 1.0f;
            ik_compute_bind_pole(r, &ch);
            r->chains[r->chain_count++] = ch;
        }
    }

    /* Pass 2: if no feet found, or space left, check 2-bone tibia/arm/wing chains */
    for (uint32_t b = 0u; b < r->bone_count && r->chain_count < ED_MAX_CHAINS; ++b) {
        const char *nm = r->bones[b].name;
        bool is_end = (strstr(nm, "tibia") != NULL ||
                       strstr(nm, "hand") != NULL ||
                       strstr(nm, "fist") != NULL ||
                       strstr(nm, "wing_outer") != NULL);
        if (!is_end) continue;
        bool dup = false;
        for (uint32_t i = 0u; i < r->chain_count; ++i) {
            if (r->chains[i].end == b || r->chains[i].mid == b) { dup = true; break; }
        }
        if (dup) continue;
        int16_t mid = r->bones[b].parent;
        if (mid < 0) continue;
        if (strstr(nm, "tibia") != NULL) {
            EdLimbChain ch;
            memset(&ch, 0, sizeof(ch));
            ch.root = (uint8_t)mid;
            ch.mid  = (uint8_t)b;
            ch.end  = (uint8_t)b;
            ch.chain_len = 2u;
            ch.ik_mode   = 1u;
            ch.max_stretch = 1.0f;
            ik_compute_bind_pole(r, &ch);
            r->chains[r->chain_count++] = ch;
        } else {
            int16_t root = r->bones[mid].parent;
            if (root < 0) continue;
            EdLimbChain ch;
            memset(&ch, 0, sizeof(ch));
            ch.root = (uint8_t)root;
            ch.mid  = (uint8_t)mid;
            ch.end  = (uint8_t)b;
            ch.chain_len = 2u;
            ch.ik_mode   = 1u;
            ch.max_stretch = 1.0f;
            ik_compute_bind_pole(r, &ch);
            r->chains[r->chain_count++] = ch;
        }
    }

    return r->chain_count;
}

/* -------------------------------------------------------------------------- */
/* Analytic 2-Bone IK (Singularity-Safe + Soft-IK + Auto/Manual Pole)         */
/* -------------------------------------------------------------------------- */

bool ed_ik_solve_2bone(const EdRig *r, EdLimbChain *ch, EdPoseSample *pose,
                       const float target_m[4], const float *pole_override_m) {
    if (!r || !ch || !pose || !target_m) return false;
    if (ch->root >= r->bone_count || ch->mid >= r->bone_count || ch->end >= r->bone_count) {
        return false;
    }
    if (!isfinite(target_m[0]) || !isfinite(target_m[1]) || !isfinite(target_m[2])) {
        return false;
    }

    const uint32_t br = ch->root;
    const uint32_t bm = ch->mid;
    const uint32_t be = ch->end;
    const bool use_mid_tail = (be == bm);

    float a[4], b[4], c[4];
    ik_m34_get_pos(&pose->model[br], a);
    ik_m34_get_pos(&pose->model[bm], b);
    if (use_mid_tail) {
        ik_m34_xform_pt(&pose->skin[bm], r->bones[bm].tail, c);
    } else {
        ik_m34_get_pos(&pose->model[be], c);
    }

    float ab[4], bc[4], at[4];
    ik_sub(b, a, ab);
    ik_sub(c, b, bc);
    ik_sub(target_m, a, at);

    float l1 = ik_len(ab);
    float l2 = ik_len(bc);
    if (l1 < IK_EPS || l2 < IK_EPS) return false;

    float l_max = l1 + l2;
    float l_min = fabsf(l1 - l2) + 1e-4f * l_max;
    float d_raw = ik_len(at);
    float soft_frac = (ch->last_v[3] > 0.0f && ch->last_v[3] <= 0.5f)
        ? ch->last_v[3] : ED_RIG_SOFT_IK_DEFAULT;
    float d = ed_ik_soft_len(d_raw, l_max * 0.9999f, soft_frac);
    if (d < l_min) d = l_min;
    if (d > l_max * 0.9999f) d = l_max * 0.9999f;

    /* Unit target direction u */
    float u[4];
    if (!ik_norm(at, u)) {
        float ac[4];
        ik_sub(c, a, ac);
        if (!ik_norm(ac, u)) { u[0] = 0.0f; u[1] = -1.0f; u[2] = 0.0f; u[3] = 0.0f; }
    }

    /* Resolve pole vector in model space */
    float pole_w[4];
    if (pole_override_m && isfinite(pole_override_m[0]) &&
        isfinite(pole_override_m[1]) && isfinite(pole_override_m[2])) {
        pole_w[0] = pole_override_m[0];
        pole_w[1] = pole_override_m[1];
        pole_w[2] = pole_override_m[2];
        pole_w[3] = 1.0f;
    } else {
        int16_t par = r->bones[br].parent;
        if (par >= 0) {
            ik_m34_xform_pt(&pose->model[par], ch->pole_local, pole_w);
        } else {
            memcpy(pole_w, ch->pole_local, 16u);
            pole_w[3] = 1.0f;
        }
    }

    float ap[4], proj[4], v[4];
    ik_sub(pole_w, a, ap);
    ik_scale(u, ik_dot(ap, u), proj);
    ik_sub(ap, proj, v);

    /* Singularity guard: if pole is collinear with target, fall back to current bend,
     * then flip-guard last_v, then arbitrary orthogonal axis. */
    if (!ik_norm(v, v)) {
        ik_scale(u, ik_dot(ab, u), proj);
        ik_sub(ab, proj, v);
        if (!ik_norm(v, v)) {
            float lv[4] = { ch->last_v[0], ch->last_v[1], ch->last_v[2], 0.0f };
            ik_scale(u, ik_dot(lv, u), proj);
            ik_sub(lv, proj, v);
            if (!ik_norm(v, v)) ik_any_ortho(u, v);
        }
    }
    ch->last_v[0] = v[0];
    ch->last_v[1] = v[1];
    ch->last_v[2] = v[2];

    /* Law of cosines for desired mid joint b_new and end effector c_new */
    float cos_a = (l1 * l1 + d * d - l2 * l2) / (2.0f * l1 * d);
    if (cos_a < -1.0f) cos_a = -1.0f;
    if (cos_a >  1.0f) cos_a =  1.0f;
    float sin_a = sqrtf(fmaxf(0.0f, 1.0f - cos_a * cos_a));

    float b_new[4] = {
        a[0] + (u[0] * cos_a + v[0] * sin_a) * l1,
        a[1] + (u[1] * cos_a + v[1] * sin_a) * l1,
        a[2] + (u[2] * cos_a + v[2] * sin_a) * l1,
        1.0f
    };
    float c_new[4] = {
        a[0] + u[0] * d,
        a[1] + u[1] * d,
        a[2] + u[2] * d,
        1.0f
    };

    /* 1. Rotate root bone so (b - a) aligns with (b_new - a) */
    float ab_new[4];
    ik_sub(b_new, a, ab_new);
    EdMat34 r0 = ik_rot_from_to(ab, ab_new);
    ik_apply_world_rot_to_bone(r, pose, br, &r0);

    /* 2. Re-read mid & end after root rotation; rotate mid so (c - b) aligns with (c_new - b) */
    float b_cur[4], c_cur[4], bc_cur[4], bc_new[4];
    ik_m34_get_pos(&pose->model[bm], b_cur);
    if (use_mid_tail) {
        ik_m34_xform_pt(&pose->skin[bm], r->bones[bm].tail, c_cur);
    } else {
        ik_m34_get_pos(&pose->model[be], c_cur);
    }
    ik_sub(c_cur, b_cur, bc_cur);
    ik_sub(c_new, b_cur, bc_new);
    EdMat34 r1 = ik_rot_from_to(bc_cur, bc_new);
    ik_apply_world_rot_to_bone(r, pose, bm, &r1);

    return true;
}

/* -------------------------------------------------------------------------- */
/* FABRIK Multi-Bone IK (with Cone & Hinge-Plane Limits)                      */
/* -------------------------------------------------------------------------- */

static void ik_clamp_cone(const float ref_dir[4], float dir[4], float max_rad) {
    float rf[4], d[4];
    if (!ik_norm(ref_dir, rf) || !ik_norm(dir, d)) return;
    float c = ik_dot(rf, d);
    float c_min = cosf(max_rad);
    if (c >= c_min) { memcpy(dir, d, 16u); return; }
    float proj[4], perp[4];
    ik_scale(rf, c, proj);
    ik_sub(d, proj, perp);
    if (!ik_norm(perp, perp)) ik_any_ortho(rf, perp);
    float s_min = sinf(max_rad);
    dir[0] = rf[0] * c_min + perp[0] * s_min;
    dir[1] = rf[1] * c_min + perp[1] * s_min;
    dir[2] = rf[2] * c_min + perp[2] * s_min;
    dir[3] = 0.0f;
}

bool ed_ik_solve_fabrik(const EdRig *r, const uint8_t *chain_bones, uint32_t len,
                        EdPoseSample *pose, const float target_m[4],
                        uint32_t max_iters, float tol_m) {
    if (!r || !chain_bones || !pose || !target_m || len == 0u || len > ED_MAX_BONES) {
        return false;
    }
    if (!isfinite(target_m[0]) || !isfinite(target_m[1]) || !isfinite(target_m[2])) {
        return false;
    }
    for (uint32_t i = 0u; i < len; ++i) {
        if (chain_bones[i] >= r->bone_count) return false;
    }
    if (max_iters == 0u) max_iters = 12u;
    if (tol_m <= 0.0f) tol_m = 1e-4f;

    /* Points: p[0..len-1] = bone heads, p[len] = last bone's tail (if len == 1 or leaf)
     * or if chain_bones[len-1] is an end-effector bone, we solve len joints p[0..len-1]
     * when len >= 3, else include tail as p[len]. */
    uint32_t n_pts = (len >= 2u) ? len : 2u;
    bool include_tail = (len == 1u);
    /* If caller passed [root, mid, end] where end is the effector head, n_pts = len. */
    float p[ED_MAX_BONES + 1u][4];
    float seg[ED_MAX_BONES];
    float bind_dir[ED_MAX_BONES][4];
    float hinge_n[ED_MAX_BONES][4];
    bool  has_hinge[ED_MAX_BONES];

    for (uint32_t i = 0u; i < len; ++i) {
        ik_m34_get_pos(&pose->model[chain_bones[i]], p[i]);
    }
    if (include_tail) {
        uint32_t last = chain_bones[len - 1u];
        ik_m34_xform_pt(&pose->skin[last], r->bones[last].tail, p[len]);
    }

    float total_len = 0.0f;
    for (uint32_t i = 0u; i + 1u < n_pts; ++i) {
        float d[4];
        ik_sub(p[i + 1u], p[i], d);
        seg[i] = ik_len(d);
        if (seg[i] < IK_EPS) seg[i] = IK_EPS;
        total_len += seg[i];

        const float *bh0 = r->bones[chain_bones[i]].head;
        const float *bh1 = (i + 1u < len)
            ? r->bones[chain_bones[i + 1u]].head
            : r->bones[chain_bones[i]].tail;
        float bd[4];
        ik_sub(bh1, bh0, bd);
        if (!ik_norm(bd, bind_dir[i])) {
            bind_dir[i][0] = 0.0f; bind_dir[i][1] = -1.0f; bind_dir[i][2] = 0.0f; bind_dir[i][3] = 0.0f;
        }
        has_hinge[i] = false;
        if (i > 0u && r->bones[chain_bones[i]].role == ED_ROLE_LIMB) {
            float cr[4];
            ik_cross(bind_dir[i - 1u], bind_dir[i], cr);
            if (ik_len(cr) > 0.15f && ik_norm(cr, hinge_n[i])) {
                has_hinge[i] = true;
            }
        }
    }

    float root_pos[4];
    memcpy(root_pos, p[0], 16u);

    float to_t[4];
    ik_sub(target_m, root_pos, to_t);
    float dist = ik_len(to_t);

    if (dist >= total_len * 0.9999f) {
        /* Unreachable: stretch smoothly along target direction */
        float u[4];
        if (!ik_norm(to_t, u)) return false;
        for (uint32_t i = 0u; i + 1u < n_pts; ++i) {
            p[i + 1u][0] = p[i][0] + u[0] * seg[i];
            p[i + 1u][1] = p[i][1] + u[1] * seg[i];
            p[i + 1u][2] = p[i][2] + u[2] * seg[i];
            p[i + 1u][3] = 1.0f;
        }
    } else {
        const float max_cone_rad = 1.95f; /* ~112 deg per joint safety cone */
        for (uint32_t it = 0u; it < max_iters; ++it) {
            float err_v[4];
            ik_sub(p[n_pts - 1u], target_m, err_v);
            if (ik_len(err_v) <= tol_m) break;

            /* Backward reaching */
            p[n_pts - 1u][0] = target_m[0];
            p[n_pts - 1u][1] = target_m[1];
            p[n_pts - 1u][2] = target_m[2];
            p[n_pts - 1u][3] = 1.0f;
            for (int32_t i = (int32_t)n_pts - 2; i >= 0; --i) {
                float d[4], u[4];
                ik_sub(p[i], p[i + 1], d);
                if (!ik_norm(d, u)) {
                    u[0] = -bind_dir[i][0]; u[1] = -bind_dir[i][1]; u[2] = -bind_dir[i][2]; u[3] = 0.0f;
                }
                p[i][0] = p[i + 1][0] + u[0] * seg[i];
                p[i][1] = p[i + 1][1] + u[1] * seg[i];
                p[i][2] = p[i + 1][2] + u[2] * seg[i];
                p[i][3] = 1.0f;
            }

            /* Forward reaching with cone + soft hinge-plane constraint */
            memcpy(p[0], root_pos, 16u);
            for (uint32_t i = 0u; i + 1u < n_pts; ++i) {
                float d[4], u[4];
                ik_sub(p[i + 1u], p[i], d);
                if (!ik_norm(d, u)) memcpy(u, bind_dir[i], 16u);

                if (i > 0u) {
                    float prev_d[4];
                    ik_sub(p[i], p[i - 1u], prev_d);
                    if (has_hinge[i]) {
                        /* Softly bias limb joint toward its bind hinge plane */
                        float off = ik_dot(u, hinge_n[i]) * 0.35f;
                        u[0] -= hinge_n[i][0] * off;
                        u[1] -= hinge_n[i][1] * off;
                        u[2] -= hinge_n[i][2] * off;
                        (void)ik_norm(u, u);
                    }
                    float cone = (r->bones[chain_bones[i]].role == ED_ROLE_SPINE ||
                                  r->bones[chain_bones[i]].role == ED_ROLE_TAIL)
                        ? 0.95f : max_cone_rad;
                    ik_clamp_cone(prev_d, u, cone);
                }

                p[i + 1u][0] = p[i][0] + u[0] * seg[i];
                p[i + 1u][1] = p[i][1] + u[1] * seg[i];
                p[i + 1u][2] = p[i][2] + u[2] * seg[i];
                p[i + 1u][3] = 1.0f;
            }
        }
    }

    /* Write solved joint directions back into FK bone rotations root -> tip */
    for (uint32_t i = 0u; i + 1u < n_pts; ++i) {
        uint32_t b = chain_bones[i];
        float cur_a[4], cur_b[4], from[4], to[4];
        ik_m34_get_pos(&pose->model[b], cur_a);
        if (i + 1u < len) {
            ik_m34_get_pos(&pose->model[chain_bones[i + 1u]], cur_b);
        } else {
            ik_m34_xform_pt(&pose->skin[b], r->bones[b].tail, cur_b);
        }
        ik_sub(cur_b, cur_a, from);
        ik_sub(p[i + 1u], cur_a, to);
        EdMat34 rw = ik_rot_from_to(from, to);
        ik_apply_world_rot_to_bone(r, pose, b, &rw);
    }
    return true;
}

bool ed_ik_solve_chain_to_target(EdRig *r, uint32_t chain_idx, EdPoseSample *pose,
                                 const float target_m[4]) {
    if (!r || !pose || !target_m || chain_idx >= r->chain_count) return false;
    EdLimbChain *ch = &r->chains[chain_idx];
    if (ch->ik_mode == 1u || ch->chain_len <= 2u) {
        return ed_ik_solve_2bone(r, ch, pose, target_m, NULL);
    }
    /* Walk up from end to root */
    uint8_t rev[ED_MAX_BONES];
    uint32_t cnt = 0u;
    int32_t cur = (int32_t)ch->end;
    while (cur >= 0 && cnt < ED_MAX_BONES) {
        rev[cnt++] = (uint8_t)cur;
        if ((uint32_t)cur == ch->root) break;
        cur = r->bones[cur].parent;
    }
    if (cnt < 2u) return false;
    uint8_t seq[ED_MAX_BONES];
    for (uint32_t i = 0u; i < cnt; ++i) seq[i] = rev[cnt - 1u - i];
    return ed_ik_solve_fabrik(r, seq, cnt, pose, target_m, 16u, 1e-4f);
}

/* -------------------------------------------------------------------------- */
/* 1-Click Bone / Foot Pinning (Ground-Lock)                                  */
/* -------------------------------------------------------------------------- */

void ed_ik_apply_pins_frame(const EdRig *r, const EdClip *c, uint32_t frame,
                            EdPoseSample *pose) {
    if (!r || !c || !pose || c->pin_count == 0u) return;
    float fps = (c->fps > 0.0f) ? c->fps : 24.0f;

    for (uint32_t i = 0u; i < c->pin_count && i < ED_MAX_PINS; ++i) {
        const EdPinSpan *pin = &c->pins[i];
        if ((pin->flags & ED_PIN_ACTIVE) == 0u) continue;
        if (frame < pin->f_start || frame > pin->f_end) continue;
        if (pin->bone >= r->bone_count) continue;

        float dt = (float)(frame - pin->f_start) / fps;
        float target[4] = {
            pin->pos_w[0] + pin->treadmill_vel[0] * dt,
            pin->pos_w[1] + pin->treadmill_vel[1] * dt + pin->pos_w[3], /* + sole_off */
            pin->pos_w[2] + pin->treadmill_vel[2] * dt,
            1.0f
        };
        if ((pin->flags & ED_PIN_GROUND_Y) != 0u) {
            target[1] = pin->pos_w[3]; /* ground y = 0 + sole_off */
        }

        if ((pin->flags & ED_PIN_POS) != 0u) {
            bool use_tail = (pin->flags & ED_PIN_USE_TAIL) != 0u;
            uint32_t clen = (pin->chain_len >= 1u) ? pin->chain_len : 2u;
            /* Prefer matching registered 2-bone chain for consistent pole */
            bool solved = false;
            for (uint32_t ci = 0u; ci < r->chain_count; ++ci) {
                if (r->chains[ci].end == pin->bone) {
                    EdLimbChain tmp = r->chains[ci];
                    if (tmp.ik_mode == 1u || tmp.chain_len <= 2u) {
                        solved = ed_ik_solve_2bone(r, &tmp, pose, target, NULL);
                    }
                    break;
                }
            }
            if (!solved) {
                if (use_tail && r->bones[pin->bone].parent >= 0 && clen == 2u) {
                    EdLimbChain tmp;
                    memset(&tmp, 0, sizeof(tmp));
                    tmp.root = (uint8_t)r->bones[pin->bone].parent;
                    tmp.mid  = pin->bone;
                    tmp.end  = pin->bone;
                    tmp.chain_len = 2u;
                    tmp.ik_mode = 1u;
                    tmp.max_stretch = 1.0f;
                    ik_compute_bind_pole(r, &tmp);
                    (void)ed_ik_solve_2bone(r, &tmp, pose, target, NULL);
                } else {
                    uint8_t rev[ED_MAX_BONES];
                    uint32_t cnt = 0u;
                    int32_t cur = (int32_t)pin->bone;
                    uint32_t want = use_tail ? clen : (clen + 1u);
                    while (cur >= 0 && cnt < want && cnt < ED_MAX_BONES) {
                        rev[cnt++] = (uint8_t)cur;
                        cur = r->bones[cur].parent;
                    }
                    if (cnt >= 1u) {
                        uint8_t seq[ED_MAX_BONES];
                        for (uint32_t k = 0u; k < cnt; ++k) seq[k] = rev[cnt - 1u - k];
                        (void)ed_ik_solve_fabrik(r, seq, cnt, pose, target, 14u, 1e-4f);
                    }
                }
            }
        }

        if ((pin->flags & ED_PIN_ROT) != 0u) {
            ik_set_bone_world_rot(r, pose, pin->bone, pin->rot_w);
        }
    }
}

int ed_ik_add_pin(EdRig *r, uint32_t clip_idx, const EdPinSpan *pin) {
    if (!r || !pin || clip_idx >= BCR_CLIP_COUNT) return -1;
    EdClip *c = &r->clips[clip_idx];
    if (c->pin_count >= ED_MAX_PINS || pin->bone >= r->bone_count) return -1;
    uint32_t idx = c->pin_count++;
    c->pins[idx] = *pin;
    if (c->pins[idx].f_end < c->pins[idx].f_start) {
        c->pins[idx].f_end = c->pins[idx].f_start;
    }
    if (c->frames > 0u && c->pins[idx].f_end >= c->frames) {
        c->pins[idx].f_end = (uint16_t)(c->frames - 1u);
    }
    if (c->pins[idx].chain_len == 0u) c->pins[idx].chain_len = 2u;
    c->dirty = 1u;
    r->clip_dirty_mask |= (1u << clip_idx);
    return (int)idx;
}

bool ed_ik_remove_pin(EdRig *r, uint32_t clip_idx, uint32_t pin_idx) {
    if (!r || clip_idx >= BCR_CLIP_COUNT) return false;
    EdClip *c = &r->clips[clip_idx];
    if (pin_idx >= c->pin_count) return false;
    for (uint32_t i = pin_idx + 1u; i < c->pin_count; ++i) {
        c->pins[i - 1u] = c->pins[i];
    }
    c->pin_count -= 1u;
    c->dirty = 1u;
    r->clip_dirty_mask |= (1u << clip_idx);
    return true;
}

void ed_ik_bake_pin_range(EdRig *r, uint32_t clip_idx, uint32_t pin_idx) {
    if (!r || clip_idx >= BCR_CLIP_COUNT) return;
    EdClip *c = &r->clips[clip_idx];
    if (!c->keys || pin_idx >= c->pin_count || c->frames == 0u) return;
    EdPinSpan pin = c->pins[pin_idx];
    uint32_t f0 = pin.f_start;
    uint32_t f1 = (pin.f_end < c->frames) ? pin.f_end : (c->frames - 1u);

    for (uint32_t f = f0; f <= f1; ++f) {
        EdPoseSample pose;
        ed_rig_eval_frame(r, clip_idx, f, &pose);
        ed_ik_apply_pins_frame(r, c, f, &pose);
        for (uint32_t b = 0u; b < r->bone_count; ++b) {
            if ((pose.local[b].flags & ED_KF_DIRTY) != 0u) {
                ed_rig_set_key(r, clip_idx, f, b, &pose.local[b], ED_KK_NORMAL);
            }
        }
    }
    c->dirty = 1u;
    r->clip_dirty_mask |= (1u << clip_idx);
}

uint32_t ed_ik_auto_detect_contacts(EdRig *r, uint32_t clip_idx, float height_eps_m,
                                    float vel_eps_mps) {
    if (!r || clip_idx >= BCR_CLIP_COUNT) return 0u;
    EdClip *c = &r->clips[clip_idx];
    if (c->frames < 2u) return 0u;
    if (height_eps_m <= 0.0f) height_eps_m = 0.06f;
    if (vel_eps_mps <= 0.0f) vel_eps_mps = 0.35f;
    float fps = (c->fps > 0.0f) ? c->fps : 24.0f;

    EdPoseSample *poses = (EdPoseSample *)malloc((size_t)c->frames * sizeof(EdPoseSample));
    if (!poses) return 0u;
    for (uint32_t f = 0u; f < c->frames; ++f) {
        ed_rig_eval_frame(r, clip_idx, f, &poses[f]);
    }

    uint32_t added = 0u;
    for (uint32_t b = 0u; b < r->bone_count && c->pin_count < ED_MAX_PINS; ++b) {
        bool is_tibia = (strstr(r->bones[b].name, "tibia") != NULL);
        if (r->bones[b].role != ED_ROLE_FOOT && !is_tibia) continue;

        float min_y = 1e9f;
        float pos[ED_RIG_MAX_CLIP_FRAMES][4];
        uint32_t nf = (c->frames <= ED_RIG_MAX_CLIP_FRAMES) ? c->frames : ED_RIG_MAX_CLIP_FRAMES;
        for (uint32_t f = 0u; f < nf; ++f) {
            if (is_tibia) {
                ik_m34_xform_pt(&poses[f].skin[b], r->bones[b].tail, pos[f]);
            } else {
                ik_m34_get_pos(&poses[f].model[b], pos[f]);
            }
            if (pos[f][1] < min_y) min_y = pos[f][1];
        }

        bool in_span = false;
        uint32_t s0 = 0u;
        for (uint32_t f = 0u; f <= nf; ++f) {
            bool contact = false;
            if (f < nf) {
                uint32_t fp = (f > 0u) ? (f - 1u) : (c->loop ? (nf - 1u) : 0u);
                float dx = pos[f][0] - pos[fp][0] - c->treadmill_vel[0] / fps;
                float dz = pos[f][2] - pos[fp][2] - c->treadmill_vel[2] / fps;
                float v_hz = sqrtf(dx * dx + dz * dz) * fps;
                contact = (pos[f][1] <= min_y + height_eps_m) && (v_hz <= vel_eps_mps);
            }
            if (contact && !in_span) {
                in_span = true;
                s0 = f;
            } else if (!contact && in_span) {
                in_span = false;
                uint32_t s1 = f - 1u;
                if (s1 > s0 && c->pin_count < ED_MAX_PINS) {
                    EdPinSpan pin;
                    memset(&pin, 0, sizeof(pin));
                    pin.pos_w[0] = pos[s0][0];
                    pin.pos_w[1] = 0.0f;
                    pin.pos_w[2] = pos[s0][2];
                    pin.pos_w[3] = fmaxf(0.0f, min_y);
                    EdKeyTrks rk;
                    ed_rig_mat34_decompose(&poses[s0].model[b], &rk, NULL);
                    memcpy(pin.rot_w, rk.q, 16u);
                    memcpy(pin.treadmill_vel, c->treadmill_vel, 16u);
                    pin.f_start   = (uint16_t)s0;
                    pin.f_end     = (uint16_t)s1;
                    pin.bone      = (uint8_t)b;
                    pin.chain_len = 2u;
                    pin.flags     = (uint8_t)(ED_PIN_POS | ED_PIN_GROUND_Y | ED_PIN_ACTIVE |
                                              (is_tibia ? ED_PIN_USE_TAIL : 0u));
                    if (ed_ik_add_pin(r, clip_idx, &pin) >= 0) added += 1u;
                }
            }
        }
    }

    free(poses);
    return added;
}

/* -------------------------------------------------------------------------- */
/* Zero-Pop FK <-> IK Snap                                                    */
/* -------------------------------------------------------------------------- */

void ed_ik_snap_fk_to_ik(EdRig *r, uint32_t clip_idx, uint32_t frame, uint32_t chain_idx) {
    if (!r || clip_idx >= BCR_CLIP_COUNT || chain_idx >= r->chain_count) return;
    EdClip *c = &r->clips[clip_idx];
    if (frame >= c->frames) return;

    EdPoseSample pose;
    ed_rig_eval_frame(r, clip_idx, frame, &pose);
    EdLimbChain *ch = &r->chains[chain_idx];

    /* Update pole_local & flip-guard from the current FK pose so switching to IK
     * produces literally zero pop, and write the current FK chain quats as keys. */
    float a[4], b[4], e[4], ae[4], ab[4], u[4], proj[4], bend[4];
    ik_m34_get_pos(&pose.model[ch->root], a);
    ik_m34_get_pos(&pose.model[ch->mid], b);
    if (ch->end == ch->mid) {
        ik_m34_xform_pt(&pose.skin[ch->mid], r->bones[ch->mid].tail, e);
    } else {
        ik_m34_get_pos(&pose.model[ch->end], e);
    }
    ik_sub(e, a, ae);
    ik_sub(b, a, ab);
    float dist = fmaxf(0.25f, ch->pole_local[3] > 0.01f ? ch->pole_local[3] : ik_len(ae) * 0.65f);
    if (ik_norm(ae, u)) {
        ik_scale(u, ik_dot(ab, u), proj);
        ik_sub(ab, proj, bend);
        if (ik_norm(bend, bend)) {
            float pole_w[4] = {
                b[0] + bend[0] * dist,
                b[1] + bend[1] * dist,
                b[2] + bend[2] * dist,
                1.0f
            };
            int16_t par = r->bones[ch->root].parent;
            if (par >= 0) {
                EdMat34 inv_p = ik_m34_inv(&pose.model[par]);
                ik_m34_xform_pt(&inv_p, pole_w, ch->pole_local);
            } else {
                memcpy(ch->pole_local, pole_w, 16u);
            }
            ch->pole_local[3] = dist;
            ch->last_v[0] = bend[0];
            ch->last_v[1] = bend[1];
            ch->last_v[2] = bend[2];
        }
    }

    /* Commit current chain bones straight to FK keys (zero-pop) */
    int32_t cur = (int32_t)ch->end;
    uint32_t guard = 0u;
    while (cur >= 0 && guard++ < ED_MAX_BONES) {
        ed_rig_set_key(r, clip_idx, frame, (uint32_t)cur, &pose.local[cur], ED_KK_NORMAL);
        if ((uint32_t)cur == ch->root) break;
        cur = r->bones[cur].parent;
    }
}

/* -------------------------------------------------------------------------- */
/* Pose Copy & Gauge-Invariant X-Axis Paste-Flipped                           */
/* -------------------------------------------------------------------------- */

static EdMat34 ik_mirror_x_m34(const EdMat34 *m) {
    /* S * M * S where S = diag(-1, 1, 1); det preserved (+1) */
    EdMat34 o = {{
         m->r[0], -m->r[1], -m->r[2], -m->r[3],
        -m->r[4],  m->r[5],  m->r[6],  m->r[7],
        -m->r[8],  m->r[9],  m->r[10], m->r[11]
    }};
    return o;
}

void ed_rig_copy_pose(const EdRig *r, uint32_t clip_idx, uint32_t frame,
                      uint32_t bone_mask, EdPoseSample *clip_buf) {
    if (!r || !clip_buf || clip_idx >= BCR_CLIP_COUNT) return;
    ed_rig_eval_frame(r, clip_idx, frame, clip_buf);
    uint32_t all = (r->bone_count >= 32u) ? 0xFFFFFFFFu : ((1u << r->bone_count) - 1u);
    clip_buf->valid_mask = bone_mask & all;
}

void ed_rig_paste_pose(EdRig *r, uint32_t clip_idx, uint32_t frame,
                       const EdPoseSample *clip_buf, bool flipped) {
    if (!r || !clip_buf || clip_idx >= BCR_CLIP_COUNT) return;
    EdClip *c = &r->clips[clip_idx];
    if (!c->keys || frame >= c->frames) return;

    if (!flipped) {
        for (uint32_t b = 0u; b < r->bone_count; ++b) {
            if ((clip_buf->valid_mask & (1u << b)) == 0u) continue;
            ed_rig_set_key(r, clip_idx, frame, b, &clip_buf->local[b], ED_KK_NORMAL);
        }
        return;
    }

    /* Gauge-invariant model-space X-reflection: M_dst = S * M_src * S */
    EdPoseSample cur;
    ed_rig_eval_frame(r, clip_idx, frame, &cur);
    EdMat34 target_skin[ED_MAX_BONES];
    uint32_t dst_mask = 0u;
    for (uint32_t b = 0u; b < r->bone_count; ++b) {
        target_skin[b] = cur.skin[b];
    }
    for (uint32_t src = 0u; src < r->bone_count; ++src) {
        if ((clip_buf->valid_mask & (1u << src)) == 0u) continue;
        int16_t m = r->bones[src].mirror;
        uint32_t dst = (m >= 0 && (uint32_t)m < r->bone_count) ? (uint32_t)m : src;
        target_skin[dst] = ik_mirror_x_m34(&clip_buf->skin[src]);
        dst_mask |= (1u << dst);
    }

    /* Decompose in topological order: D_b = B_b^-1 * M_p^-1 * M_b * B_b */
    for (uint32_t ti = 0u; ti < r->bone_count; ++ti) {
        uint32_t b = r->topo[ti];
        if ((dst_mask & (1u << b)) == 0u) continue;
        int16_t p = r->bones[b].parent;
        EdMat34 rel = target_skin[b];
        if (p >= 0) {
            EdMat34 inv_mp = ik_m34_inv(&target_skin[p]);
            rel = ik_m34_mul(&inv_mp, &target_skin[b]);
        }
        EdMat34 tmp = ik_m34_mul(&r->bones[b].inv_bind, &rel);
        EdMat34 d   = ik_m34_mul(&tmp, &r->bones[b].bind_model);
        EdKeyTrks k = c->keys[(size_t)frame * r->bone_count + b];
        float prev_q[4] = { k.q[0], k.q[1], k.q[2], k.q[3] };
        ed_rig_mat34_decompose(&d, &k, prev_q);
        ed_rig_set_key(r, clip_idx, frame, b, &k, ED_KK_NORMAL);
    }
}