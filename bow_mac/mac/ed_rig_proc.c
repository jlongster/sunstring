/*
 * bow Wave 8 — 8-Layer Animation Evaluator, SO(3) Curves, Tween Machine,
 *              Springs/Breath, Clip Modifiers & Procedural Gait Generator
 *
 * Pure C23 (-std=c23 -O3 -Wall -Wextra -Werror). Zero 3-lane vectors.
 */

#include "ed_rig.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

#define PR_PI      3.14159265358979323846f
#define PR_TAU     6.28318530717958647692f
#define PR_DEG2RAD (PR_PI / 180.0f)
#define PR_RAD2DEG (180.0f / PR_PI)

/* -------------------------------------------------------------------------- */
/* Compact Math Helpers (Quat xyzw, Vec4, Mat34)                              */
/* -------------------------------------------------------------------------- */

static inline float pr_clampf(float x, float lo, float hi) {
    return (x < lo) ? lo : ((x > hi) ? hi : x);
}

static inline float pr_lerpf(float a, float b, float t) {
    return a + (b - a) * t;
}

static inline void pr_q_ident(float q[4]) {
    q[0] = 0.0f; q[1] = 0.0f; q[2] = 0.0f; q[3] = 1.0f;
}

static inline float pr_q_dot(const float a[4], const float b[4]) {
    return a[0]*b[0] + a[1]*b[1] + a[2]*b[2] + a[3]*b[3];
}

static inline void pr_q_norm(float q[4]) {
    float l2 = pr_q_dot(q, q);
    if (!isfinite(l2) || l2 < 1e-16f) { pr_q_ident(q); return; }
    float inv = 1.0f / sqrtf(l2);
    q[0] *= inv; q[1] *= inv; q[2] *= inv; q[3] *= inv;
}

static inline void pr_q_conj(const float q[4], float o[4]) {
    o[0] = -q[0]; o[1] = -q[1]; o[2] = -q[2]; o[3] = q[3];
}

static inline void pr_q_mul(const float a[4], const float b[4], float o[4]) {
    float x = a[3]*b[0] + a[0]*b[3] + a[1]*b[2] - a[2]*b[1];
    float y = a[3]*b[1] - a[0]*b[2] + a[1]*b[3] + a[2]*b[0];
    float z = a[3]*b[2] + a[0]*b[1] - a[1]*b[0] + a[2]*b[3];
    float w = a[3]*b[3] - a[0]*b[0] - a[1]*b[1] - a[2]*b[2];
    o[0] = x; o[1] = y; o[2] = z; o[3] = w;
}

static inline void pr_q_align(float q[4], const float ref[4]) {
    if (pr_q_dot(q, ref) < 0.0f) {
        q[0] = -q[0]; q[1] = -q[1]; q[2] = -q[2]; q[3] = -q[3];
    }
}

/* Unit quaternion log: returns pure-imaginary half-angle vector (xyz, 0) */
static void pr_q_log(const float q_in[4], float v[4]) {
    float q[4] = { q_in[0], q_in[1], q_in[2], q_in[3] };
    pr_q_norm(q);
    if (q[3] < 0.0f) { q[0] = -q[0]; q[1] = -q[1]; q[2] = -q[2]; q[3] = -q[3]; }
    float vn = sqrtf(q[0]*q[0] + q[1]*q[1] + q[2]*q[2]);
    if (vn < 1e-6f) {
        v[0] = q[0]; v[1] = q[1]; v[2] = q[2]; v[3] = 0.0f;
        return;
    }
    float theta = atan2f(vn, q[3]);
    float s = theta / vn;
    v[0] = q[0] * s; v[1] = q[1] * s; v[2] = q[2] * s; v[3] = 0.0f;
}

/* Unit quaternion exp of pure-imaginary half-angle vector (xyz, 0) */
static void pr_q_exp(const float v[4], float q[4]) {
    float theta = sqrtf(v[0]*v[0] + v[1]*v[1] + v[2]*v[2]);
    if (!isfinite(theta) || theta < 1e-6f) {
        q[0] = v[0]; q[1] = v[1]; q[2] = v[2]; q[3] = 1.0f;
        pr_q_norm(q);
        return;
    }
    float s = sinf(theta) / theta;
    q[0] = v[0] * s; q[1] = v[1] * s; q[2] = v[2] * s; q[3] = cosf(theta);
}

static void pr_q_pow(const float q[4], float t, float out[4]) {
    float lv[4];
    pr_q_log(q, lv);
    lv[0] *= t; lv[1] *= t; lv[2] *= t;
    pr_q_exp(lv, out);
}

static void pr_q_axis_angle(float ax, float ay, float az, float rad, float out[4]) {
    float l = sqrtf(ax*ax + ay*ay + az*az);
    if (l < 1e-8f) { pr_q_ident(out); return; }
    float h = 0.5f * rad;
    float s = sinf(h) / l;
    out[0] = ax * s; out[1] = ay * s; out[2] = az * s; out[3] = cosf(h);
}

/* Unclamped shortest-arc slerp: qA * exp(t * log(qA^* * qB)) */
static void pr_q_slerp_unclamped(const float qa_in[4], const float qb_in[4],
                                 float t, bool long_way, float out[4]) {
    float qa[4] = { qa_in[0], qa_in[1], qa_in[2], qa_in[3] };
    float qb[4] = { qb_in[0], qb_in[1], qb_in[2], qb_in[3] };
    pr_q_norm(qa);
    pr_q_norm(qb);
    float d = pr_q_dot(qa, qb);
    if ((!long_way && d < 0.0f) || (long_way && d > 0.0f)) {
        qb[0] = -qb[0]; qb[1] = -qb[1]; qb[2] = -qb[2]; qb[3] = -qb[3];
    }
    float qai[4], dq[4], dqt[4];
    pr_q_conj(qa, qai);
    pr_q_mul(qai, qb, dq);
    if (!long_way) {
        pr_q_pow(dq, t, dqt);
    } else {
        float vn = sqrtf(dq[0]*dq[0] + dq[1]*dq[1] + dq[2]*dq[2]);
        if (vn < 1e-6f) {
            pr_q_ident(dqt);
        } else {
            float theta = atan2f(vn, dq[3]) * t;
            float s = sinf(theta) / vn;
            dqt[0] = dq[0]*s; dqt[1] = dq[1]*s; dqt[2] = dq[2]*s; dqt[3] = cosf(theta);
        }
    }
    pr_q_mul(qa, dqt, out);
    pr_q_norm(out);
}

/* Shoemake SQUAD intermediate tangent for q1 between q0 and q2 */
static void pr_q_squad_tangent(const float q0_in[4], const float q1_in[4],
                               const float q2_in[4], float s1[4]) {
    float q0[4] = { q0_in[0], q0_in[1], q0_in[2], q0_in[3] };
    float q1[4] = { q1_in[0], q1_in[1], q1_in[2], q1_in[3] };
    float q2[4] = { q2_in[0], q2_in[1], q2_in[2], q2_in[3] };
    pr_q_norm(q1);
    pr_q_align(q0, q1);
    pr_q_align(q2, q1);
    float q1i[4], a[4], b[4], la[4], lb[4], sum[4], e[4];
    pr_q_conj(q1, q1i);
    pr_q_mul(q1i, q0, a);
    pr_q_mul(q1i, q2, b);
    pr_q_log(a, la);
    pr_q_log(b, lb);
    sum[0] = -0.25f * (la[0] + lb[0]);
    sum[1] = -0.25f * (la[1] + lb[1]);
    sum[2] = -0.25f * (la[2] + lb[2]);
    sum[3] = 0.0f;
    pr_q_exp(sum, e);
    pr_q_mul(q1, e, s1);
    pr_q_norm(s1);
}

static void pr_q_squad(const float qm1[4], const float q0[4],
                       const float q1[4], const float q2[4],
                       float t, float out[4]) {
    if (t < 0.0f || t > 1.0f) {
        /* Overshoot/anticipate eases extrapolate cleanly via unclamped slerp */
        pr_q_slerp_unclamped(q0, q1, t, false, out);
        return;
    }
    float s0[4], s1[4], a[4], b[4];
    pr_q_squad_tangent(qm1, q0, q1, s0);
    pr_q_squad_tangent(q0, q1, q2, s1);
    pr_q_slerp_unclamped(q0, q1, t, false, a);
    pr_q_slerp_unclamped(s0, s1, t, false, b);
    pr_q_slerp_unclamped(a, b, 2.0f * t * (1.0f - t), false, out);
}

static float pr_scale_lerp(float a, float b, float t) {
    if (a > 1e-4f && b > 1e-4f) {
        return expf(pr_lerpf(logf(a), logf(b), t));
    }
    return pr_lerpf(a, b, t);
}

static inline EdMat34 pr_m34_ident(void) {
    EdMat34 m = {{ 1,0,0,0, 0,1,0,0, 0,0,1,0 }};
    return m;
}

static EdMat34 pr_m34_mul(const EdMat34 *a, const EdMat34 *b) {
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

static EdMat34 pr_m34_inv(const EdMat34 *m) {
    double a00 = m->r[0], a01 = m->r[1], a02 = m->r[2];
    double a10 = m->r[4], a11 = m->r[5], a12 = m->r[6];
    double a20 = m->r[8], a21 = m->r[9], a22 = m->r[10];
    double c00 = a11 * a22 - a12 * a21;
    double c01 = a12 * a20 - a10 * a22;
    double c02 = a10 * a21 - a11 * a20;
    double det = a00 * c00 + a01 * c01 + a02 * c02;
    if (!isfinite(det) || fabs(det) < 1e-12) return pr_m34_ident();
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

static inline void pr_m34_xform_pt(const EdMat34 *m, const float p[4], float o[4]) {
    float x = m->r[0]*p[0] + m->r[1]*p[1] + m->r[2]*p[2]  + m->r[3];
    float y = m->r[4]*p[0] + m->r[5]*p[1] + m->r[6]*p[2]  + m->r[7];
    float z = m->r[8]*p[0] + m->r[9]*p[1] + m->r[10]*p[2] + m->r[11];
    o[0] = x; o[1] = y; o[2] = z; o[3] = 1.0f;
}

static EdKeyTrks pr_key_ident(uint32_t frame) {
    EdKeyTrks k;
    memset(&k, 0, sizeof(k));
    k.q[3] = 1.0f;
    k.s[0] = 1.0f; k.s[1] = 1.0f; k.s[2] = 1.0f; k.s[3] = 1.0f;
    k.ease_cp[0] = 0.42f; k.ease_cp[1] = 0.0f;
    k.ease_cp[2] = 0.58f; k.ease_cp[3] = 1.0f;
    k.tick   = (int32_t)frame * ED_ANIM_TPF;
    k.interp = ED_INTERP_SQUAD;
    k.ease   = ED_EASE_LINEAR;
    return k;
}

static void pr_fk_full(const EdRig *r, EdPoseSample *pose) {
    for (uint32_t ti = 0u; ti < r->bone_count; ++ti) {
        uint32_t b = r->topo[ti];
        int16_t p = r->bones[b].parent;
        EdMat34 d;
        ed_rig_mat34_compose(&pose->local[b], &d);
        EdMat34 bd = pr_m34_mul(&r->bones[b].bind_local, &d);
        pose->model[b] = (p >= 0) ? pr_m34_mul(&pose->model[p], &bd) : bd;
        pose->skin[b]  = pr_m34_mul(&pose->model[b], &r->bones[b].inv_bind);
    }
}

static void pr_blend_key(const EdKeyTrks *a, const EdKeyTrks *b, float w, EdKeyTrks *out) {
    *out = *a;
    for (int i = 0; i < 3; ++i) {
        out->t[i] = pr_lerpf(a->t[i], b->t[i], w);
        out->s[i] = pr_scale_lerp(a->s[i], b->s[i], w);
        out->k[i] = pr_lerpf(a->k[i], b->k[i], w);
    }
    out->t[3] = 0.0f; out->s[3] = 1.0f; out->k[3] = 0.0f;
    pr_q_slerp_unclamped(a->q, b->q, w, false, out->q);
}

/* -------------------------------------------------------------------------- */
/* 1D Cubic Bezier Ease (Newton-Raphson + Bisection) & 7 Presets              */
/* -------------------------------------------------------------------------- */

void ed_rig_ease_preset_cp(EdEase ease, float out_cp[4]) {
    if (!out_cp) return;
    switch (ease) {
        case ED_EASE_LINEAR:     out_cp[0]=0.00f; out_cp[1]=0.00f; out_cp[2]=1.00f; out_cp[3]=1.00f; break;
        case ED_EASE_SMOOTH:     out_cp[0]=0.42f; out_cp[1]=0.00f; out_cp[2]=0.58f; out_cp[3]=1.00f; break;
        case ED_EASE_SNAPPY:     out_cp[0]=0.16f; out_cp[1]=1.00f; out_cp[2]=0.30f; out_cp[3]=1.00f; break;
        case ED_EASE_ANTICIPATE: out_cp[0]=0.36f; out_cp[1]=0.00f; out_cp[2]=0.66f; out_cp[3]=-0.56f; break;
        case ED_EASE_OVERSHOOT:  out_cp[0]=0.34f; out_cp[1]=1.56f; out_cp[2]=0.64f; out_cp[3]=1.00f; break;
        case ED_EASE_BOUNCE:     out_cp[0]=0.22f; out_cp[1]=1.35f; out_cp[2]=0.55f; out_cp[3]=1.00f; break;
        case ED_EASE_STEP:       out_cp[0]=1.00f; out_cp[1]=0.00f; out_cp[2]=1.00f; out_cp[3]=0.00f; break;
        default:                 out_cp[0]=0.42f; out_cp[1]=0.00f; out_cp[2]=0.58f; out_cp[3]=1.00f; break;
    }
}

static inline float pr_bez_val(float t, float p1, float p2) {
    float u = 1.0f - t;
    return 3.0f * u * u * t * p1 + 3.0f * u * t * t * p2 + t * t * t;
}

static inline float pr_bez_der(float t, float p1, float p2) {
    float u = 1.0f - t;
    return 3.0f * u * u * p1 + 6.0f * u * t * (p2 - p1) + 3.0f * t * t * (1.0f - p2);
}

static float pr_ease_bounce_out(float x) {
    const float n1 = 7.5625f;
    const float d1 = 2.75f;
    if (x < 1.0f / d1) {
        return n1 * x * x;
    } else if (x < 2.0f / d1) {
        x -= 1.5f / d1;
        return n1 * x * x + 0.75f;
    } else if (x < 2.5f / d1) {
        x -= 2.25f / d1;
        return n1 * x * x + 0.9375f;
    } else {
        x -= 2.625f / d1;
        return n1 * x * x + 0.984375f;
    }
}

float ed_rig_ease_eval(EdEase ease, const float cp[4], float u01) {
    if (!isfinite(u01)) return 0.0f;
    if (u01 <= 0.0f) return 0.0f;
    if (u01 >= 1.0f) return 1.0f;
    if (ease == ED_EASE_LINEAR) return u01;
    if (ease == ED_EASE_STEP)   return 0.0f;
    if (ease == ED_EASE_BOUNCE) return pr_ease_bounce_out(u01);

    float c[4];
    if (ease == ED_EASE_CUSTOM && cp != NULL) {
        c[0] = cp[0]; c[1] = cp[1]; c[2] = cp[2]; c[3] = cp[3];
    } else {
        ed_rig_ease_preset_cp(ease, c);
    }
    float x1 = pr_clampf(c[0], 0.0f, 1.0f);
    float y1 = c[1];
    float x2 = pr_clampf(c[2], 0.0f, 1.0f);
    float y2 = c[3];

    /* Safeguarded Newton-Raphson with bisection bracket */
    float lo = 0.0f, hi = 1.0f, t = u01;
    for (int i = 0; i < 8; ++i) {
        float fx = pr_bez_val(t, x1, x2) - u01;
        if (fabsf(fx) < 1e-6f) break;
        if (fx < 0.0f) lo = t; else hi = t;
        float df = pr_bez_der(t, x1, x2);
        if (fabsf(df) > 1e-5f) {
            float tn = t - fx / df;
            t = (tn > lo && tn < hi) ? tn : 0.5f * (lo + hi);
        } else {
            t = 0.5f * (lo + hi);
        }
    }
    return pr_bez_val(t, y1, y2);
}

/* -------------------------------------------------------------------------- */
/* SO(3) Rotation-View Lenses (Exp-Map, Swing-Twist, Unwrapped Euler)         */
/* -------------------------------------------------------------------------- */

static float pr_unwrap_angle(float a, float prev) {
    float d = a - prev;
    while (d >  PR_PI) { a -= PR_TAU; d -= PR_TAU; }
    while (d < -PR_PI) { a += PR_TAU; d += PR_TAU; }
    return a;
}

void ed_rig_quat_to_view(const float q_in[4], const float prev_v4[4],
                         EdRotView view, float out_v4[4]) {
    if (!q_in || !out_v4) return;
    float q[4] = { q_in[0], q_in[1], q_in[2], q_in[3] };
    pr_q_norm(q);
    out_v4[3] = 0.0f;

    if (view == ED_RV_EXPMAP) {
        float lv[4];
        pr_q_log(q, lv);
        /* Full rotation vector = 2 * log(q) */
        out_v4[0] = 2.0f * lv[0];
        out_v4[1] = 2.0f * lv[1];
        out_v4[2] = 2.0f * lv[2];
        if (prev_v4) {
            float ang = sqrtf(out_v4[0]*out_v4[0] + out_v4[1]*out_v4[1] + out_v4[2]*out_v4[2]);
            if (ang > 1e-4f) {
                float d0 = (out_v4[0]-prev_v4[0])*(out_v4[0]-prev_v4[0]) +
                           (out_v4[1]-prev_v4[1])*(out_v4[1]-prev_v4[1]) +
                           (out_v4[2]-prev_v4[2])*(out_v4[2]-prev_v4[2]);
                float k = (ang - PR_TAU) / ang;
                float ax = out_v4[0]*k, ay = out_v4[1]*k, az = out_v4[2]*k;
                float d1 = (ax-prev_v4[0])*(ax-prev_v4[0]) +
                           (ay-prev_v4[1])*(ay-prev_v4[1]) +
                           (az-prev_v4[2])*(az-prev_v4[2]);
                if (d1 < d0) { out_v4[0] = ax; out_v4[1] = ay; out_v4[2] = az; }
            }
        }
        return;
    }

    if (view == ED_RV_SWING_TWIST) {
        /* Decompose q = q_swing * q_twist around +Y axis */
        float qt[4] = { 0.0f, q[1], 0.0f, q[3] };
        float tl = sqrtf(qt[1]*qt[1] + qt[3]*qt[3]);
        if (tl < 1e-6f) { pr_q_ident(qt); } else { qt[1] /= tl; qt[3] /= tl; }
        float qti[4], qs[4], ls[4];
        pr_q_conj(qt, qti);
        pr_q_mul(q, qti, qs);
        pr_q_log(qs, ls);
        float twist = 2.0f * atan2f(qt[1], qt[3]);
        if (twist >  PR_PI) twist -= PR_TAU;
        if (twist < -PR_PI) twist += PR_TAU;
        if (prev_v4) twist = pr_unwrap_angle(twist, prev_v4[1]);
        out_v4[0] = 2.0f * ls[0];
        out_v4[1] = twist;
        out_v4[2] = 2.0f * ls[2];
        return;
    }

    /* ED_RV_EULER_UNWRAP: intrinsic XYZ (R = Rx * Ry * Rz) */
    float x = q[0], y = q[1], z = q[2], w = q[3];
    float r02 = 2.0f * (x*z + w*y);
    float r12 = 2.0f * (y*z - w*x);
    float r22 = 1.0f - 2.0f * (x*x + y*y);
    float r01 = 2.0f * (x*y - w*z);
    float r00 = 1.0f - 2.0f * (y*y + z*z);
    float r10 = 2.0f * (x*y + w*z);
    float r11 = 1.0f - 2.0f * (x*x + z*z);

    float sy = pr_clampf(r02, -1.0f, 1.0f);
    float ey = asinf(sy);
    float ex, ez;
    if (fabsf(sy) < 0.99999f) {
        ex = atan2f(-r12, r22);
        ez = atan2f(-r01, r00);
    } else {
        ex = atan2f(r10, r11);
        ez = 0.0f;
    }
    if (prev_v4) {
        ex = pr_unwrap_angle(ex, prev_v4[0]);
        ey = pr_unwrap_angle(ey, prev_v4[1]);
        ez = pr_unwrap_angle(ez, prev_v4[2]);
    }
    out_v4[0] = ex;
    out_v4[1] = ey;
    out_v4[2] = ez;
    out_v4[3] = (fabsf(ey) * PR_RAD2DEG > ED_RIG_GIMBAL_WARN_DEG) ? 1.0f : 0.0f;
}

void ed_rig_view_to_quat(const float v4[4], EdRotView view, float out_q[4]) {
    if (!v4 || !out_q) return;
    if (view == ED_RV_EXPMAP) {
        float hv[4] = { 0.5f * v4[0], 0.5f * v4[1], 0.5f * v4[2], 0.0f };
        pr_q_exp(hv, out_q);
        return;
    }
    if (view == ED_RV_SWING_TWIST) {
        float hs[4] = { 0.5f * v4[0], 0.0f, 0.5f * v4[2], 0.0f };
        float qs[4], qt[4];
        pr_q_exp(hs, qs);
        pr_q_axis_angle(0.0f, 1.0f, 0.0f, v4[1], qt);
        pr_q_mul(qs, qt, out_q);
        pr_q_norm(out_q);
        return;
    }
    /* Intrinsic XYZ: q = qx * qy * qz */
    float qx[4], qy[4], qz[4], qxy[4];
    pr_q_axis_angle(1.0f, 0.0f, 0.0f, v4[0], qx);
    pr_q_axis_angle(0.0f, 1.0f, 0.0f, v4[1], qy);
    pr_q_axis_angle(0.0f, 0.0f, 1.0f, v4[2], qz);
    pr_q_mul(qx, qy, qxy);
    pr_q_mul(qxy, qz, out_q);
    pr_q_norm(out_q);
}

/* -------------------------------------------------------------------------- */
/* 8-Layer Animation Evaluator                                                */
/* -------------------------------------------------------------------------- */

static void pr_eval_frame_internal(const EdRig *r, uint32_t clip_idx, uint32_t frame,
                                   bool apply_pins, EdPoseSample *out) {
    memset(out, 0, sizeof(*out));
    if (!r || clip_idx >= BCR_CLIP_COUNT || r->bone_count == 0u) return;
    const uint32_t bc = r->bone_count;
    const EdClip *c = &r->clips[clip_idx];
    out->bone_count = bc;
    out->valid_mask = (bc >= 32u) ? 0xFFFFFFFFu : ((1u << bc) - 1u);

    if (c->frames == 0u || !c->keys) {
        for (uint32_t b = 0u; b < bc; ++b) out->local[b] = pr_key_ident(0u);
        pr_fk_full(r, out);
        return;
    }
    if (frame >= c->frames) {
        frame = c->loop ? (frame % c->frames) : (c->frames - 1u);
    }

    /* 1. Base layer */
    uint32_t dirty_mask = 0u;
    const EdKeyTrks *base_row = c->keys + (size_t)frame * bc;
    for (uint32_t b = 0u; b < bc; ++b) {
        out->local[b] = base_row[b];
        if ((base_row[b].flags & ED_KF_DIRTY) != 0u) {
            dirty_mask |= (1u << b);
        }
    }

    /* 2. Composite up to 8 layers (Override / Additive; Spring is clip-wide) */
    if (!c->mute_layers && c->layer_count > 0u) {
        bool any_solo = false;
        uint32_t lc = (c->layer_count <= ED_MAX_LAYERS) ? c->layer_count : ED_MAX_LAYERS;
        for (uint32_t li = 0u; li < lc; ++li) {
            if (c->layers[li].solo) { any_solo = true; break; }
        }
        for (uint32_t li = 0u; li < lc; ++li) {
            const EdAnimLayer *ly = &c->layers[li];
            if (ly->kind == ED_LAYER_KIND_BASE) {
                if ((ly->muted || (any_solo && !ly->solo)) && ly->weight <= 0.0f) {
                    for (uint32_t b = 0u; b < bc; ++b) {
                        out->local[b] = pr_key_ident(frame);
                        dirty_mask |= (1u << b);
                    }
                } else if (ly->muted || (any_solo && !ly->solo)) {
                    for (uint32_t b = 0u; b < bc; ++b) {
                        out->local[b] = pr_key_ident(frame);
                        dirty_mask |= (1u << b);
                    }
                } else if (fabsf(ly->weight - 1.0f) > 1e-5f) {
                    EdKeyTrks id = pr_key_ident(frame);
                    float w = pr_clampf(ly->weight, 0.0f, 1.0f);
                    for (uint32_t b = 0u; b < bc; ++b) {
                        if ((ly->bone_mask & (1u << b)) == 0u) continue;
                        EdKeyTrks tmp;
                        pr_blend_key(&id, &out->local[b], w, &tmp);
                        out->local[b] = tmp;
                        dirty_mask |= (1u << b);
                    }
                }
                continue;
            }
            if (ly->muted || (any_solo && !ly->solo)) continue;
            if (fabsf(ly->weight) <= 1e-6f || !ly->keys) continue;
            if (ly->kind == ED_LAYER_KIND_SPRING) continue;

            const EdKeyTrks *lrow = ly->keys + (size_t)frame * bc;
            for (uint32_t b = 0u; b < bc; ++b) {
                if ((ly->bone_mask & (1u << b)) == 0u) continue;
                const EdKeyTrks *lk = &lrow[b];
                if (ly->kind == ED_LAYER_KIND_OVERRIDE) {
                    float w = pr_clampf(ly->weight, 0.0f, 1.0f);
                    EdKeyTrks tmp;
                    pr_blend_key(&out->local[b], lk, w, &tmp);
                    out->local[b] = tmp;
                    dirty_mask |= (1u << b);
                } else if (ly->kind == ED_LAYER_KIND_ADDITIVE) {
                    float w = ly->weight;
                    for (int i = 0; i < 3; ++i) {
                        out->local[b].t[i] += lk->t[i] * w;
                        out->local[b].s[i] *= pr_scale_lerp(1.0f, lk->s[i], w);
                        out->local[b].k[i] += lk->k[i] * w;
                    }
                    float dq[4], nq[4];
                    pr_q_pow(lk->q, w, dq);
                    pr_q_mul(out->local[b].q, dq, nq);
                    pr_q_norm(nq);
                    memcpy(out->local[b].q, nq, 16u);
                    dirty_mask |= (1u << b);
                }
            }
        }
    }

    /* 3. FK in topological order with lossless orig_m34 passthrough */
    uint32_t prop_dirty = dirty_mask;
    const float *orig_row = c->orig_m34 ? (c->orig_m34 + (size_t)frame * bc * 12u) : NULL;
    for (uint32_t ti = 0u; ti < bc; ++ti) {
        uint32_t b = r->topo[ti];
        int16_t p = r->bones[b].parent;
        if (p >= 0 && (prop_dirty & (1u << (uint32_t)p)) != 0u) {
            prop_dirty |= (1u << b);
        }
        if (orig_row != NULL && (prop_dirty & (1u << b)) == 0u) {
            memcpy(out->skin[b].r, orig_row + (size_t)b * 12u, 12u * sizeof(float));
            out->model[b] = pr_m34_mul(&out->skin[b], &r->bones[b].bind_model);
        } else {
            EdMat34 d;
            ed_rig_mat34_compose(&out->local[b], &d);
            EdMat34 bd = pr_m34_mul(&r->bones[b].bind_local, &d);
            out->model[b] = (p >= 0) ? pr_m34_mul(&out->model[p], &bd) : bd;
            out->skin[b]  = pr_m34_mul(&out->model[b], &r->bones[b].inv_bind);
        }
    }

    /* 4. Optional live ground-lock pins */
    if (apply_pins && c->pin_count > 0u) {
        ed_ik_apply_pins_frame(r, c, frame, out);
    }
}

void ed_rig_eval_frame(const EdRig *r, uint32_t clip_idx, uint32_t frame, EdPoseSample *out) {
    if (!out) return;
    pr_eval_frame_internal(r, clip_idx, frame, true, out);
}

void ed_rig_eval_pose_at(const EdRig *r, uint32_t clip_idx, float frame_f, EdPoseSample *out) {
    if (!out) return;
    if (!r || clip_idx >= BCR_CLIP_COUNT || r->bone_count == 0u) {
        memset(out, 0, sizeof(*out));
        return;
    }
    const EdClip *c = &r->clips[clip_idx];
    if (c->frames <= 1u || !isfinite(frame_f)) {
        ed_rig_eval_frame(r, clip_idx, 0u, out);
        return;
    }
    const uint32_t nf = c->frames;
    if (c->loop) {
        frame_f = fmodf(frame_f, (float)nf);
        if (frame_f < 0.0f) frame_f += (float)nf;
    } else {
        frame_f = pr_clampf(frame_f, 0.0f, (float)(nf - 1u));
    }

    float rf = roundf(frame_f);
    if (fabsf(frame_f - rf) < 1e-5f) {
        uint32_t fi = (uint32_t)rf;
        if (c->loop) fi %= nf;
        else if (fi >= nf) fi = nf - 1u;
        ed_rig_eval_frame(r, clip_idx, fi, out);
        return;
    }

    uint32_t f0 = (uint32_t)floorf(frame_f);
    float frac = frame_f - (float)f0;
    uint32_t f1  = c->loop ? ((f0 + 1u) % nf) : ((f0 + 1u < nf) ? (f0 + 1u) : (nf - 1u));
    uint32_t fm1 = c->loop ? ((f0 + nf - 1u) % nf) : ((f0 > 0u) ? (f0 - 1u) : 0u);
    uint32_t f2  = c->loop ? ((f1 + 1u) % nf) : ((f1 + 1u < nf) ? (f1 + 1u) : (nf - 1u));

    EdPoseSample pm1, p0, p1, p2;
    ed_rig_eval_frame(r, clip_idx, fm1, &pm1);
    ed_rig_eval_frame(r, clip_idx, f0,  &p0);
    ed_rig_eval_frame(r, clip_idx, f1,  &p1);
    ed_rig_eval_frame(r, clip_idx, f2,  &p2);

    memset(out, 0, sizeof(*out));
    out->bone_count = r->bone_count;
    out->valid_mask = p0.valid_mask;

    for (uint32_t b = 0u; b < r->bone_count; ++b) {
        const EdKeyTrks *k0 = &p0.local[b];
        const EdKeyTrks *k1 = &p1.local[b];
        if (k0->interp == ED_INTERP_STEP || k0->ease == ED_EASE_STEP) {
            out->local[b] = *k0;
            continue;
        }
        float u = ed_rig_ease_eval((EdEase)k0->ease, k0->ease_cp, frac);
        EdKeyTrks ko = *k0;
        for (int i = 0; i < 3; ++i) {
            ko.t[i] = pr_lerpf(k0->t[i], k1->t[i], u);
            ko.s[i] = pr_scale_lerp(k0->s[i], k1->s[i], u);
            ko.k[i] = pr_lerpf(k0->k[i], k1->k[i], u);
        }
        if (k0->interp == ED_INTERP_SQUAD && (k0->flags & ED_KF_LONG) == 0u) {
            pr_q_squad(pm1.local[b].q, k0->q, k1->q, p2.local[b].q, u, ko.q);
        } else {
            pr_q_slerp_unclamped(k0->q, k1->q, u, (k0->flags & ED_KF_LONG) != 0u, ko.q);
        }
        out->local[b] = ko;
    }
    pr_fk_full(r, out);
}

void ed_rig_eval_clip(EdRig *r, uint32_t clip_idx) {
    if (!r || clip_idx >= BCR_CLIP_COUNT || r->bone_count == 0u) return;
    EdClip *c = &r->clips[clip_idx];
    if (c->frames == 0u) return;

    const uint32_t bc = r->bone_count;
    const size_t n_f16 = (size_t)c->frames * bc * 12u;
    if (!c->baked_f16) {
        c->baked_f16 = (uint16_t *)malloc(n_f16 * sizeof(uint16_t));
        if (!c->baked_f16) return;
    }

    bool has_spring = false;
    if (!c->mute_layers) {
        for (uint32_t b = 0u; b < bc; ++b) {
            if (c->springs[b].enabled && c->springs[b].weight > 1e-6f) {
                has_spring = true; break;
            }
        }
    }
    bool has_breath = (!c->mute_layers && c->breath.enabled != 0u);
    bool has_mods = (fabsf(c->mod_exaggerate - 1.0f) > 1e-5f && c->mod_exaggerate >= 0.0f) ||
                    (fabsf(c->mod_overlap_s) > 1e-5f) ||
                    (c->mod_snap > 1e-5f) ||
                    (c->mod_ground_pin != 0u);

    if (has_spring || has_breath || has_mods) {
        EdPoseSample *poses = (EdPoseSample *)malloc((size_t)c->frames * sizeof(EdPoseSample));
        if (poses) {
            for (uint32_t f = 0u; f < c->frames; ++f) {
                pr_eval_frame_internal(r, clip_idx, f, false, &poses[f]);
            }
            if (has_breath) ed_proc_eval_breath_clip(r, c, poses);
            if (has_mods)   ed_proc_apply_clip_mods(r, c, poses);
            if (has_spring) ed_proc_eval_springs_clip(r, c, poses, c->loop ? 3u : 1u);
            if (c->pin_count > 0u) {
                for (uint32_t f = 0u; f < c->frames; ++f) {
                    ed_ik_apply_pins_frame(r, c, f, &poses[f]);
                }
            }
            for (uint32_t f = 0u; f < c->frames; ++f) {
                for (uint32_t b = 0u; b < bc; ++b) {
                    uint16_t *dst = c->baked_f16 + ((size_t)f * bc + b) * 12u;
                    for (uint32_t i = 0u; i < 12u; ++i) {
                        dst[i] = ed_bcr_f32_to_f16_canon(poses[f].skin[b].r[i]);
                    }
                }
            }
            free(poses);
            c->dirty = 0u;
            r->clip_dirty_mask &= ~(1u << clip_idx);
            return;
        }
    }

    EdPoseSample pose;
    for (uint32_t f = 0u; f < c->frames; ++f) {
        pr_eval_frame_internal(r, clip_idx, f, true, &pose);
        for (uint32_t b = 0u; b < bc; ++b) {
            uint16_t *dst = c->baked_f16 + ((size_t)f * bc + b) * 12u;
            for (uint32_t i = 0u; i < 12u; ++i) {
                dst[i] = ed_bcr_f32_to_f16_canon(pose.skin[b].r[i]);
            }
        }
    }
    c->dirty = 0u;
    r->clip_dirty_mask &= ~(1u << clip_idx);
}

void ed_rig_eval_all_dirty(EdRig *r) {
    if (!r) return;
    for (uint32_t c = 0u; c < BCR_CLIP_COUNT; ++c) {
        if (r->clips[c].dirty != 0u || (r->clip_dirty_mask & (1u << c)) != 0u ||
            !r->clips[c].baked_f16) {
            ed_rig_eval_clip(r, c);
        }
    }
}

/* -------------------------------------------------------------------------- */
/* Keyframe, Tween Machine, Interval Edit & Push Pose                         */
/* -------------------------------------------------------------------------- */

static EdKeyTrks *pr_active_layer_keys(EdClip *c, uint32_t bc) {
    if (c->active_layer > 0u && c->active_layer < c->layer_count &&
        c->active_layer < ED_MAX_LAYERS) {
        EdAnimLayer *ly = &c->layers[c->active_layer];
        if (ly->locked) return NULL;
        if (ly->kind == ED_LAYER_KIND_OVERRIDE || ly->kind == ED_LAYER_KIND_ADDITIVE) {
            if (!ly->keys && c->frames > 0u && bc > 0u) {
                ly->keys = (EdKeyTrks *)malloc((size_t)c->frames * bc * sizeof(EdKeyTrks));
                if (ly->keys) {
                    for (uint32_t f = 0u; f < c->frames; ++f) {
                        for (uint32_t b = 0u; b < bc; ++b) {
                            ly->keys[(size_t)f * bc + b] = pr_key_ident(f);
                        }
                    }
                }
            }
            return ly->keys;
        }
    }
    return c->keys;
}

void ed_rig_set_key(EdRig *r, uint32_t clip_idx, uint32_t frame, uint32_t bone,
                    const EdKeyTrks *k, EdKeyKind kind) {
    if (!r || !k || clip_idx >= BCR_CLIP_COUNT || bone >= r->bone_count) return;
    EdClip *c = &r->clips[clip_idx];
    if (frame >= c->frames) return;
    EdKeyTrks *arr = pr_active_layer_keys(c, r->bone_count);
    if (!arr) return;

    EdKeyTrks *dst = &arr[(size_t)frame * r->bone_count + bone];
    if ((dst->flags & ED_KF_LOCK) != 0u) return;
    *dst = *k;
    pr_q_norm(dst->q);
    if (frame > 0u) {
        pr_q_align(dst->q, arr[(size_t)(frame - 1u) * r->bone_count + bone].q);
    }
    dst->tick   = (int32_t)frame * ED_ANIM_TPF;
    dst->kind   = (uint8_t)kind;
    dst->flags |= (uint8_t)(ED_KF_DIRTY | ED_KF_SPARSE);
    c->dirty = 1u;
    r->clip_dirty_mask |= (1u << clip_idx);
}

void ed_rig_delete_key(EdRig *r, uint32_t clip_idx, uint32_t frame, uint32_t bone) {
    if (!r || clip_idx >= BCR_CLIP_COUNT || bone >= r->bone_count) return;
    EdClip *c = &r->clips[clip_idx];
    if (frame >= c->frames) return;
    EdKeyTrks *arr = pr_active_layer_keys(c, r->bone_count);
    if (!arr) return;

    const uint32_t bc = r->bone_count;
    EdKeyTrks *dst = &arr[(size_t)frame * bc + bone];
    if ((dst->flags & ED_KF_LOCK) != 0u) return;
    dst->flags &= (uint8_t)~ED_KF_SPARSE;

    /* Re-interpolate from nearest flanking sparse keys (or reset to neighbors) */
    int32_t prev_f = -1, next_f = -1;
    for (int32_t f = (int32_t)frame - 1; f >= 0; --f) {
        if ((arr[(size_t)f * bc + bone].flags & ED_KF_SPARSE) != 0u) { prev_f = f; break; }
    }
    for (uint32_t f = frame + 1u; f < c->frames; ++f) {
        if ((arr[(size_t)f * bc + bone].flags & ED_KF_SPARSE) != 0u) { next_f = (int32_t)f; break; }
    }
    if (prev_f >= 0 && next_f >= 0) {
        float u = (float)((int32_t)frame - prev_f) / (float)(next_f - prev_f);
        const EdKeyTrks *ka = &arr[(size_t)prev_f * bc + bone];
        const EdKeyTrks *kb = &arr[(size_t)next_f * bc + bone];
        float eu = ed_rig_ease_eval((EdEase)ka->ease, ka->ease_cp, u);
        pr_blend_key(ka, kb, eu, dst);
        dst->flags = ED_KF_DIRTY;
    } else if (prev_f >= 0) {
        *dst = arr[(size_t)prev_f * bc + bone];
        dst->flags = ED_KF_DIRTY;
    } else if (next_f >= 0) {
        *dst = arr[(size_t)next_f * bc + bone];
        dst->flags = ED_KF_DIRTY;
    } else {
        *dst = pr_key_ident(frame);
        dst->flags = ED_KF_DIRTY;
    }
    dst->tick = (int32_t)frame * ED_ANIM_TPF;
    c->dirty = 1u;
    r->clip_dirty_mask |= (1u << clip_idx);
}

void ed_rig_reset_pose(EdRig *r, uint32_t clip_idx, uint32_t frame, uint32_t bone_mask) {
    if (!r || clip_idx >= BCR_CLIP_COUNT) return;
    EdKeyTrks id = pr_key_ident(frame);
    for (uint32_t b = 0u; b < r->bone_count; ++b) {
        if ((bone_mask & (1u << b)) == 0u) continue;
        ed_rig_set_key(r, clip_idx, frame, b, &id, ED_KK_NORMAL);
    }
}

void ed_rig_tween_pose(EdRig *r, uint32_t clip_idx, uint32_t frame, uint32_t bone_mask,
                       const EdPoseSample *pose_a, const EdPoseSample *pose_b,
                       float w, bool world_space) {
    if (!r || !pose_a || !pose_b || clip_idx >= BCR_CLIP_COUNT) return;
    if (frame >= r->clips[clip_idx].frames || !isfinite(w)) return;

    if (!world_space) {
        for (uint32_t b = 0u; b < r->bone_count; ++b) {
            if ((bone_mask & (1u << b)) == 0u) continue;
            EdKeyTrks out;
            pr_blend_key(&pose_a->local[b], &pose_b->local[b], w, &out);
            ed_rig_set_key(r, clip_idx, frame, b, &out, ED_KK_BREAKDOWN);
        }
        return;
    }

    /* World/model-space breakdown: blend P_b in model space, decompose in topo order */
    EdPoseSample cur;
    ed_rig_eval_frame(r, clip_idx, frame, &cur);
    EdMat34 target_p[ED_MAX_BONES];
    for (uint32_t b = 0u; b < r->bone_count; ++b) {
        if ((bone_mask & (1u << b)) == 0u) {
            target_p[b] = cur.model[b];
            continue;
        }
        EdKeyTrks ka, kb, km;
        ed_rig_mat34_decompose(&pose_a->model[b], &ka, NULL);
        ed_rig_mat34_decompose(&pose_b->model[b], &kb, ka.q);
        pr_blend_key(&ka, &kb, w, &km);
        ed_rig_mat34_compose(&km, &target_p[b]);
    }
    for (uint32_t ti = 0u; ti < r->bone_count; ++ti) {
        uint32_t b = r->topo[ti];
        if ((bone_mask & (1u << b)) == 0u) continue;
        int16_t p = r->bones[b].parent;
        EdMat34 pb = (p >= 0)
            ? pr_m34_mul(&target_p[p], &r->bones[b].bind_local)
            : r->bones[b].bind_local;
        EdMat34 inv_pb = pr_m34_inv(&pb);
        EdMat34 d = pr_m34_mul(&inv_pb, &target_p[b]);
        EdKeyTrks k = cur.local[b];
        ed_rig_mat34_decompose(&d, &k, cur.local[b].q);
        ed_rig_set_key(r, clip_idx, frame, b, &k, ED_KK_BREAKDOWN);
    }
}

static float pr_falloff_weight(EdFalloffKind kind, float u) {
    u = pr_clampf(u, 0.0f, 1.0f);
    switch (kind) {
        case ED_FALLOFF_BELL:     return 0.5f - 0.5f * cosf(PR_TAU * u);
        case ED_FALLOFF_RAMP_IN:  return u * u * (3.0f - 2.0f * u);
        case ED_FALLOFF_RAMP_OUT: { float v = 1.0f - u; return v * v * (3.0f - 2.0f * v); }
        default:                  return 1.0f;
    }
}

void ed_rig_interval_apply(EdRig *r, uint32_t clip_idx, uint32_t f0, uint32_t f1,
                           uint32_t bone_mask, EdFalloffKind falloff,
                           const EdKeyTrks *delta_per_bone) {
    if (!r || !delta_per_bone || clip_idx >= BCR_CLIP_COUNT) return;
    EdClip *c = &r->clips[clip_idx];
    if (!c->keys || c->frames == 0u) return;
    if (f0 >= c->frames) return;
    if (f1 >= c->frames) f1 = c->frames - 1u;
    if (f1 < f0) { uint32_t t = f0; f0 = f1; f1 = t; }

    float span = (f1 > f0) ? (float)(f1 - f0) : 1.0f;
    for (uint32_t f = f0; f <= f1; ++f) {
        float u = (f1 > f0) ? ((float)(f - f0) / span) : 0.5f;
        float w = pr_falloff_weight(falloff, u);
        if (w <= 1e-6f) continue;
        for (uint32_t b = 0u; b < r->bone_count; ++b) {
            if ((bone_mask & (1u << b)) == 0u) continue;
            EdKeyTrks k = c->keys[(size_t)f * r->bone_count + b];
            const EdKeyTrks *dk = &delta_per_bone[b];
            for (int i = 0; i < 3; ++i) {
                k.t[i] += dk->t[i] * w;
                k.s[i] *= pr_scale_lerp(1.0f, dk->s[i], w);
                k.k[i] += dk->k[i] * w;
            }
            float dq[4], nq[4];
            pr_q_pow(dk->q, w, dq);
            pr_q_mul(k.q, dq, nq);
            pr_q_norm(nq);
            memcpy(k.q, nq, 16u);
            ed_rig_set_key(r, clip_idx, f, b, &k, (EdKeyKind)k.kind);
        }
    }
}

void ed_rig_push_pose(EdRig *r, uint32_t clip_idx, uint32_t frame,
                      uint32_t bone_mask, float factor) {
    if (!r || clip_idx >= BCR_CLIP_COUNT || !isfinite(factor)) return;
    EdClip *c = &r->clips[clip_idx];
    if (!c->keys || frame >= c->frames) return;
    factor = pr_clampf(factor, 0.0f, 2.5f);
    EdKeyTrks id = pr_key_ident(frame);
    for (uint32_t b = 0u; b < r->bone_count; ++b) {
        if ((bone_mask & (1u << b)) == 0u) continue;
        EdKeyTrks cur = c->keys[(size_t)frame * r->bone_count + b];
        EdKeyTrks out;
        pr_blend_key(&id, &cur, factor, &out);
        ed_rig_set_key(r, clip_idx, frame, b, &out, (EdKeyKind)cur.kind);
    }
}

/* -------------------------------------------------------------------------- */
/* Body Plan Detection & Spring Presets                                       */
/* -------------------------------------------------------------------------- */

EdBodyPlan ed_proc_detect_body_plan(const EdRig *r) {
    if (!r || r->bone_count == 0u) return ED_PLAN_BIPED;
    uint32_t wings = 0u, feet = 0u, tibias = 0u, quad_hints = 0u;
    for (uint32_t b = 0u; b < r->bone_count; ++b) {
        const char *nm = r->bones[b].name;
        if (r->bones[b].role == ED_ROLE_WING && strstr(nm, "elytra") == NULL) wings++;
        if (strstr(nm, "wing_") != NULL) wings++;
        if (strstr(nm, "tibia") != NULL) tibias++;
        if (r->bones[b].role == ED_ROLE_FOOT) feet++;
        if (strstr(nm, "f_upper") != NULL || strstr(nm, "h_thigh") != NULL ||
            strstr(nm, "f_paw") != NULL || strstr(nm, "h_paw") != NULL) {
            quad_hints++;
        }
    }
    if (tibias >= 6u || feet >= 6u) return ED_PLAN_HEXAPOD;
    if (wings >= 2u) return ED_PLAN_WINGED;
    if (feet >= 4u || quad_hints >= 4u) return ED_PLAN_QUAD;
    return ED_PLAN_BIPED;
}

EdSpringCfg ed_proc_spring_preset(EdSpringPreset preset, float bone_len_m) {
    EdSpringCfg s;
    memset(&s, 0, sizeof(s));
    s.bone_len  = (bone_len_m > 0.01f) ? bone_len_m : 0.25f;
    s.preset_id = (uint8_t)preset;
    s.weight    = 1.0f;
    s.twist_lock = 1u;
    switch (preset) {
        case ED_SPRING_TAIL:
            s.enabled = 1u; s.freq_hz = 2.6f; s.damping = 0.35f; s.gravity = 1.8f;
            s.drag_fwd = 0.25f; s.max_angle_rad = 0.75f; s.stretch_amp = 0.0f;
            break;
        case ED_SPRING_EAR:
            s.enabled = 1u; s.freq_hz = 5.2f; s.damping = 0.42f; s.gravity = 0.8f;
            s.drag_fwd = 0.15f; s.max_angle_rad = 0.45f; s.stretch_amp = 0.0f;
            break;
        case ED_SPRING_WING:
            s.enabled = 1u; s.freq_hz = 3.0f; s.damping = 0.50f; s.gravity = 0.4f;
            s.drag_fwd = 0.40f; s.max_angle_rad = 0.55f; s.stretch_amp = 0.0f;
            break;
        case ED_SPRING_FLESH:
            s.enabled = 1u; s.freq_hz = 4.0f; s.damping = 0.30f; s.gravity = 2.5f;
            s.drag_fwd = 0.10f; s.max_angle_rad = 0.30f; s.stretch_amp = 0.08f;
            break;
        case ED_SPRING_ARMOR:
            s.enabled = 1u; s.freq_hz = 7.5f; s.damping = 0.65f; s.gravity = 3.5f;
            s.drag_fwd = 0.05f; s.max_angle_rad = 0.18f; s.stretch_amp = 0.0f;
            break;
        case ED_SPRING_TENDRIL:
            s.enabled = 1u; s.freq_hz = 1.8f; s.damping = 0.22f; s.gravity = 1.2f;
            s.drag_fwd = 0.45f; s.max_angle_rad = 1.05f; s.stretch_amp = 0.05f;
            break;
        default:
            s.enabled = 0u; s.weight = 0.0f;
            break;
    }
    return s;
}

/* -------------------------------------------------------------------------- */
/* Closed-Form Damped Harmonic Oscillator (Springs / Jiggle / Follow-Through) */
/* -------------------------------------------------------------------------- */

static void pr_dho_step(float *x, float *v, float target, float omega, float zeta, float dt) {
    float p = *x - target;
    float vel = *v;
    if (omega <= 1e-4f || dt <= 0.0f) return;
    if (zeta < 0.9999f) {
        float wd = omega * sqrtf(fmaxf(1e-6f, 1.0f - zeta * zeta));
        float e  = expf(-zeta * omega * dt);
        float c  = cosf(wd * dt);
        float s  = sinf(wd * dt);
        float k  = (vel + zeta * omega * p) / wd;
        float pn = e * (p * c + k * s);
        float vn = e * ((k * wd - zeta * omega * p) * c - (p * wd + zeta * omega * k) * s);
        *x = target + pn;
        *v = vn;
    } else if (zeta <= 1.0001f) {
        float e  = expf(-omega * dt);
        float c2 = vel + omega * p;
        float pn = (p + c2 * dt) * e;
        float vn = (c2 - omega * (p + c2 * dt)) * e;
        *x = target + pn;
        *v = vn;
    } else {
        float g  = omega * sqrtf(zeta * zeta - 1.0f);
        float r1 = -zeta * omega + g;
        float r2 = -zeta * omega - g;
        float c1 = (vel - r2 * p) / (r1 - r2);
        float c2 = p - c1;
        float e1 = expf(r1 * dt), e2 = expf(r2 * dt);
        *x = target + c1 * e1 + c2 * e2;
        *v = c1 * r1 * e1 + c2 * r2 * e2;
    }
}

void ed_proc_eval_springs_clip(const EdRig *r, EdClip *c, EdPoseSample *frames_io,
                               uint32_t warmup_cycles) {
    if (!r || !c || !frames_io || c->frames == 0u || r->bone_count == 0u) return;
    const uint32_t nf = c->frames;
    const float fps = (c->fps > 0.0f) ? c->fps : 24.0f;
    const float frame_dt = 1.0f / fps;
    const uint32_t substeps = (uint32_t)ceilf(frame_dt * 120.0f);
    const uint32_t ns = (substeps < 1u) ? 1u : ((substeps > 16u) ? 16u : substeps);
    const float dt = frame_dt / (float)ns;

    uint32_t cycles = 1u;
    if (c->loop) {
        if (warmup_cycles < 2u) warmup_cycles = 2u;
        if (warmup_cycles > 8u) warmup_cycles = 8u;
        cycles = warmup_cycles + 1u;
    }

    /* Check if any Spring layer scales weights */
    float layer_w = 1.0f;
    uint32_t layer_mask = 0x0FFFFFFFu;
    for (uint32_t li = 0u; li < c->layer_count && li < ED_MAX_LAYERS; ++li) {
        if (c->layers[li].kind == ED_LAYER_KIND_SPRING) {
            if (c->layers[li].muted) return;
            layer_w = pr_clampf(c->layers[li].weight, 0.0f, 2.0f);
            layer_mask = c->layers[li].bone_mask;
            break;
        }
    }

    /* Evaluate in topological order so parent springs drive child springs */
    for (uint32_t ti = 0u; ti < r->bone_count; ++ti) {
        uint32_t b = r->topo[ti];
        if ((layer_mask & (1u << b)) == 0u) continue;
        const EdSpringCfg *sc = &c->springs[b];
        float w = sc->weight * layer_w;
        if (!sc->enabled || w <= 1e-5f || sc->freq_hz <= 1e-3f) continue;

        float omega = PR_TAU * pr_clampf(sc->freq_hz, 0.2f, 30.0f);
        float zeta  = pr_clampf(sc->damping, 0.02f, 4.0f);
        float max_a = (sc->max_angle_rad > 0.0f) ? sc->max_angle_rad : 0.8f;

        /* Initialize tip state at frame 0 */
        float tip[4], vel[4] = { 0, 0, 0, 0 };
        pr_m34_xform_pt(&frames_io[0].skin[b], r->bones[b].tail, tip);

        for (uint32_t cy = 0u; cy < cycles; ++cy) {
            bool commit = (cy + 1u == cycles);
            for (uint32_t f = 0u; f < nf; ++f) {
                EdPoseSample *ps = &frames_io[f];
                float head[4] = { ps->model[b].r[3], ps->model[b].r[7], ps->model[b].r[11], 1.0f };
                float tgt[4];
                pr_m34_xform_pt(&ps->skin[b], r->bones[b].tail, tgt);
                /* Static gravity sag + forward drag bias */
                float inv_w2 = 1.0f / (omega * omega);
                float tgt_b[4] = {
                    tgt[0] - c->treadmill_vel[0] * sc->drag_fwd * 0.05f,
                    tgt[1] - sc->gravity * inv_w2,
                    tgt[2] - (c->treadmill_vel[2] * sc->drag_fwd * 0.05f),
                    1.0f
                };
                for (uint32_t s = 0u; s < ns; ++s) {
                    pr_dho_step(&tip[0], &vel[0], tgt_b[0], omega, zeta, dt);
                    pr_dho_step(&tip[1], &vel[1], tgt_b[1], omega, zeta, dt);
                    pr_dho_step(&tip[2], &vel[2], tgt_b[2], omega, zeta, dt);
                }

                if (!commit) continue;

                float d0[4] = { tgt[0]-head[0], tgt[1]-head[1], tgt[2]-head[2], 0.0f };
                float d1[4] = { tip[0]-head[0], tip[1]-head[1], tip[2]-head[2], 0.0f };
                float l0 = sqrtf(d0[0]*d0[0] + d0[1]*d0[1] + d0[2]*d0[2]);
                float l1 = sqrtf(d1[0]*d1[0] + d1[1]*d1[1] + d1[2]*d1[2]);
                if (l0 < 1e-5f || l1 < 1e-5f) continue;
                d0[0]/=l0; d0[1]/=l0; d0[2]/=l0;
                d1[0]/=l1; d1[1]/=l1; d1[2]/=l1;

                float dot = pr_clampf(d0[0]*d1[0] + d0[1]*d1[1] + d0[2]*d1[2], -1.0f, 1.0f);
                float ang = acosf(dot) * pr_clampf(w, 0.0f, 1.5f);
                if (ang > max_a) ang = max_a;
                if (ang < 1e-5f) continue;

                float ax = d0[1]*d1[2] - d0[2]*d1[1];
                float ay = d0[2]*d1[0] - d0[0]*d1[2];
                float az = d0[0]*d1[1] - d0[1]*d1[0];
                float al = sqrtf(ax*ax + ay*ay + az*az);
                if (al < 1e-6f) continue;
                /* Transform world axis into bone's current local frame */
                EdMat34 inv_m = pr_m34_inv(&ps->model[b]);
                float lx = inv_m.r[0]*ax + inv_m.r[1]*ay + inv_m.r[2]*az;
                float ly = inv_m.r[4]*ax + inv_m.r[5]*ay + inv_m.r[6]*az;
                float lz = inv_m.r[8]*ax + inv_m.r[9]*ay + inv_m.r[10]*az;
                float dq[4], nq[4];
                pr_q_axis_angle(lx, ly, lz, ang, dq);
                pr_q_mul(ps->local[b].q, dq, nq);
                pr_q_norm(nq);
                memcpy(ps->local[b].q, nq, 16u);
                if (sc->stretch_amp > 1e-4f) {
                    float st = pr_clampf((l1 / l0 - 1.0f) * sc->stretch_amp * w, -0.25f, 0.25f);
                    ps->local[b].s[1] *= (1.0f + st);
                }
                ps->local[b].flags |= ED_KF_DIRTY;
                pr_fk_full(r, ps);
            }
        }
    }
}

/* -------------------------------------------------------------------------- */
/* Periodic Asymmetric Breathing + Integer-Harmonic Noise                     */
/* -------------------------------------------------------------------------- */

void ed_proc_eval_breath_clip(const EdRig *r, const EdClip *c, EdPoseSample *frames_io) {
    if (!r || !c || !frames_io || !c->breath.enabled || c->frames == 0u) return;
    const EdBreathCfg *br = &c->breath;
    const uint32_t nf = c->frames;
    const float fps = (c->fps > 0.0f) ? c->fps : 24.0f;
    const float dur = (float)nf / fps;
    /* Snap cycle count to nearest positive integer when looping for 0-seam wrap */
    float cyc = (br->rate_hz > 0.0f ? br->rate_hz : 0.4f) * dur;
    if (c->loop) cyc = fmaxf(1.0f, roundf(cyc));
    float asym = pr_clampf(br->asymmetry, -0.45f, 0.45f);
    uint32_t nh = (br->harmonics >= 1u && br->harmonics <= 6u) ? br->harmonics : 3u;
    uint32_t mask = (br->bone_mask != 0u) ? br->bone_mask : 0x0FFFFFFFu;

    for (uint32_t f = 0u; f < nf; ++f) {
        float u = (float)f / (float)nf;
        float ph = PR_TAU * (cyc * u) + br->phase;
        float wave = sinf(ph + asym * sinf(ph)); /* asymmetric inhale/exhale */
        EdPoseSample *ps = &frames_io[f];
        bool changed = false;

        for (uint32_t b = 0u; b < r->bone_count; ++b) {
            if ((mask & (1u << b)) == 0u) continue;
            if (br->bone_mask == 0u &&
                r->bones[b].role != ED_ROLE_SPINE && r->bones[b].role != ED_ROLE_HEAD) {
                continue;
            }
            float rx = wave * br->amp_rad;
            float rz = 0.0f;
            if (br->noise_amp > 1e-6f) {
                float n1 = 0.0f, n2 = 0.0f;
                for (uint32_t h = 1u; h <= nh; ++h) {
                    float amp = 1.0f / (float)(h * h);
                    float seed = (float)b * 1.731f + (float)h * 2.399f;
                    n1 += amp * sinf(PR_TAU * (float)h * u + seed);
                    n2 += amp * cosf(PR_TAU * (float)h * u + seed * 1.37f);
                }
                rx += n1 * br->noise_amp;
                rz += n2 * br->noise_amp * 0.7f;
            }
            float qx[4], qz[4], dq[4], nq[4];
            pr_q_axis_angle(1.0f, 0.0f, 0.0f, rx, qx);
            pr_q_axis_angle(0.0f, 0.0f, 1.0f, rz, qz);
            pr_q_mul(qx, qz, dq);
            pr_q_mul(ps->local[b].q, dq, nq);
            pr_q_norm(nq);
            memcpy(ps->local[b].q, nq, 16u);
            if (fabsf(br->amp_scale) > 1e-6f && r->bones[b].role == ED_ROLE_SPINE) {
                float sc = 1.0f + wave * br->amp_scale;
                ps->local[b].s[0] *= sc;
                ps->local[b].s[2] *= sc;
            }
            ps->local[b].flags |= ED_KF_DIRTY;
            changed = true;
        }
        if (changed) pr_fk_full(r, ps);
    }
}

/* -------------------------------------------------------------------------- */
/* Clip Modifiers (Exaggeration, Overlap, Timing Snap, Ground Pin)            */
/* -------------------------------------------------------------------------- */

void ed_proc_apply_clip_mods(const EdRig *r, const EdClip *c, EdPoseSample *frames_io) {
    if (!r || !c || !frames_io || c->frames == 0u) return;
    const uint32_t nf = c->frames;
    const uint32_t bc = r->bone_count;
    const float fps = (c->fps > 0.0f) ? c->fps : 24.0f;

    /* 1. Exaggeration / Push-Pose (0..2.5x via log/exp) */
    if (fabsf(c->mod_exaggerate - 1.0f) > 1e-5f && c->mod_exaggerate >= 0.0f) {
        float ex = pr_clampf(c->mod_exaggerate, 0.0f, 2.5f);
        EdKeyTrks id = pr_key_ident(0u);
        for (uint32_t f = 0u; f < nf; ++f) {
            for (uint32_t b = 0u; b < bc; ++b) {
                EdKeyTrks out;
                pr_blend_key(&id, &frames_io[f].local[b], ex, &out);
                frames_io[f].local[b] = out;
            }
        }
    }

    /* 2. Depth-weighted Overlap / Follow-through lag */
    if (fabsf(c->mod_overlap_s) > 1e-5f && nf > 1u) {
        uint8_t depth[ED_MAX_BONES] = { 0 };
        for (uint32_t ti = 0u; ti < bc; ++ti) {
            uint32_t b = r->topo[ti];
            int16_t p = r->bones[b].parent;
            depth[b] = (p >= 0) ? (uint8_t)(depth[p] + 1u) : 0u;
        }
        EdKeyTrks *snap = (EdKeyTrks *)malloc((size_t)nf * bc * sizeof(EdKeyTrks));
        if (snap) {
            for (uint32_t f = 0u; f < nf; ++f) {
                memcpy(snap + (size_t)f * bc, frames_io[f].local, (size_t)bc * sizeof(EdKeyTrks));
            }
            for (uint32_t f = 0u; f < nf; ++f) {
                for (uint32_t b = 0u; b < bc; ++b) {
                    if (depth[b] <= 1u) continue;
                    float lag_f = c->mod_overlap_s * fps * (float)(depth[b] - 1u) * 0.5f;
                    float sf = (float)f - lag_f;
                    if (c->loop) {
                        sf = fmodf(sf, (float)nf);
                        if (sf < 0.0f) sf += (float)nf;
                    } else {
                        sf = pr_clampf(sf, 0.0f, (float)(nf - 1u));
                    }
                    uint32_t i0 = (uint32_t)floorf(sf);
                    uint32_t i1 = c->loop ? ((i0 + 1u) % nf) : ((i0 + 1u < nf) ? i0 + 1u : nf - 1u);
                    float u = sf - (float)i0;
                    pr_blend_key(&snap[(size_t)i0 * bc + b], &snap[(size_t)i1 * bc + b],
                                 u, &frames_io[f].local[b]);
                }
            }
            free(snap);
        }
    }

    /* 3. Timing snap (quantize onto 2s/4s feel by blending toward snapped frame) */
    if (c->mod_snap > 1e-4f && nf > 2u) {
        float s = pr_clampf(c->mod_snap, 0.0f, 1.0f);
        uint32_t step = (s > 0.65f) ? 3u : 2u;
        for (uint32_t f = 0u; f < nf; ++f) {
            uint32_t qf = (f / step) * step;
            if (qf == f) continue;
            for (uint32_t b = 0u; b < bc; ++b) {
                EdKeyTrks out;
                pr_blend_key(&frames_io[f].local[b], &frames_io[qf].local[b], s, &out);
                frames_io[f].local[b] = out;
            }
        }
    }

    /* Recompute FK & optional ground pin */
    for (uint32_t f = 0u; f < nf; ++f) {
        pr_fk_full(r, &frames_io[f]);
        if (c->mod_ground_pin) {
            float min_y = 0.0f;
            for (uint32_t b = 0u; b < bc; ++b) {
                if (r->bones[b].role == ED_ROLE_FOOT ||
                    strstr(r->bones[b].name, "tibia") != NULL) {
                    float y = frames_io[f].model[b].r[7];
                    if (y < min_y) min_y = y;
                }
            }
            if (min_y < -1e-4f) {
                uint32_t root = r->topo[0];
                frames_io[f].local[root].t[1] -= min_y;
                pr_fk_full(r, &frames_io[f]);
            }
        }
    }
}

/* -------------------------------------------------------------------------- */
/* 1-Click Seamless Loop & Opposite-Phase Half-Cycle                          */
/* -------------------------------------------------------------------------- */

void ed_proc_make_seamless_loop(EdRig *r, uint32_t clip_idx, uint32_t blend_frames) {
    if (!r || clip_idx >= BCR_CLIP_COUNT) return;
    EdClip *c = &r->clips[clip_idx];
    if (!c->keys || c->frames < 3u) return;
    const uint32_t nf = c->frames;
    const uint32_t bc = r->bone_count;
    if (blend_frames == 0u) blend_frames = nf / 4u;
    if (blend_frames < 2u) blend_frames = 2u;
    if (blend_frames >= nf) blend_frames = nf - 1u;

    /* Half-open loop: frame nf wraps to frame 0, so blend [nf - blend_frames .. nf - 1]
     * smoothly toward frame 0 with weight u = (i + 1) / (blend_frames + 1). */
    EdPoseSample p0;
    ed_rig_eval_frame(r, clip_idx, 0u, &p0);
    for (uint32_t i = 0u; i < blend_frames; ++i) {
        uint32_t f = nf - blend_frames + i;
        float u = (float)(i + 1u) / (float)(blend_frames + 1u);
        float w = u * u * (3.0f - 2.0f * u);
        for (uint32_t b = 0u; b < bc; ++b) {
            EdKeyTrks cur = c->keys[(size_t)f * bc + b];
            EdKeyTrks out;
            pr_blend_key(&cur, &p0.local[b], w, &out);
            ed_rig_set_key(r, clip_idx, f, b, &out, (EdKeyKind)cur.kind);
        }
    }
    c->loop = 1u;
    c->dirty = 1u;
    r->clip_dirty_mask |= (1u << clip_idx);
}

void ed_proc_mirror_half_cycle(EdRig *r, uint32_t clip_idx) {
    if (!r || clip_idx >= BCR_CLIP_COUNT) return;
    EdClip *c = &r->clips[clip_idx];
    if (!c->keys || c->frames < 2u) return;
    uint32_t half = c->frames / 2u;
    uint32_t all = (r->bone_count >= 32u) ? 0xFFFFFFFFu : ((1u << r->bone_count) - 1u);
    EdPoseSample *snaps = (EdPoseSample *)malloc((size_t)half * sizeof(EdPoseSample));
    if (!snaps) return;
    for (uint32_t f = 0u; f < half; ++f) {
        ed_rig_copy_pose(r, clip_idx, f, all, &snaps[f]);
    }
    for (uint32_t f = 0u; f < half && (half + f) < c->frames; ++f) {
        ed_rig_paste_pose(r, clip_idx, half + f, &snaps[f], true);
    }
    free(snaps);
    c->loop = 1u;
    c->dirty = 1u;
    r->clip_dirty_mask |= (1u << clip_idx);
}

/* -------------------------------------------------------------------------- */
/* 1-Click Procedural Gait & Starter-Clip Generator                           */
/* -------------------------------------------------------------------------- */

static bool pr_resize_clip(EdClip *c, uint32_t bc, uint32_t frames, float fps, uint8_t loop) {
    if (frames == 0u || frames > ED_RIG_MAX_CLIP_FRAMES) return false;
    EdKeyTrks *nk = (EdKeyTrks *)malloc((size_t)frames * bc * sizeof(EdKeyTrks));
    if (!nk) return false;
    for (uint32_t f = 0u; f < frames; ++f) {
        for (uint32_t b = 0u; b < bc; ++b) {
            nk[(size_t)f * bc + b] = pr_key_ident(f);
            nk[(size_t)f * bc + b].flags = ED_KF_DIRTY;
        }
    }
    free(c->keys);
    c->keys = nk;
    free(c->baked_f16);
    c->baked_f16 = NULL;
    if (c->frames != frames) {
        free(c->orig_m34);
        c->orig_m34 = NULL;
        for (uint32_t li = 0u; li < ED_MAX_LAYERS; ++li) {
            free(c->layers[li].keys);
            c->layers[li].keys = NULL;
        }
    }
    c->frames = frames;
    c->fps    = (fps > 0.0f) ? fps : 24.0f;
    c->loop   = loop;
    c->dirty  = 1u;
    return true;
}

static float pr_chain_phase(const EdRig *r, const EdLimbChain *ch,
                            EdBodyPlan plan, EdGaitStyle style) {
    const float *h = r->bones[ch->end].head;
    const char *nm = r->bones[ch->end].name;
    bool is_right = (h[0] < -0.01f) || (strstr(nm, "_R") != NULL) ||
                    (strstr(nm, ".R") != NULL) || (strstr(nm, "_FR_") != NULL) ||
                    (strstr(nm, "_MR_") != NULL) || (strstr(nm, "_HR_") != NULL);
    bool is_front = (h[2] > 0.05f) || (strstr(nm, "f_") != NULL) || (strstr(nm, "_F") != NULL);
    bool is_mid   = (strstr(nm, "_ML_") != NULL) || (strstr(nm, "_MR_") != NULL);

    if (plan == ED_PLAN_HEXAPOD) {
        /* Alternating tripod: (FL, MR, HL) = 0.0, (FR, ML, HR) = 0.5 */
        if (is_mid) return is_right ? 0.0f : 0.5f;
        return is_right ? 0.5f : 0.0f;
    }
    if (plan == ED_PLAN_QUAD) {
        if (style == ED_GAIT_GALLOP) {
            if (is_front) return is_right ? 0.10f : 0.00f;
            return is_right ? 0.58f : 0.48f;
        }
        if (style == ED_GAIT_WALK) {
            if (is_front) return is_right ? 0.75f : 0.25f;
            return is_right ? 0.50f : 0.00f;
        }
        /* Default: diagonal trot */
        return (is_front == is_right) ? 0.0f : 0.5f;
    }
    /* Biped / Winged legs: opposite phase */
    return is_right ? 0.5f : 0.0f;
}

void ed_proc_gen_gait(EdRig *r, const EdGaitCfg *cfg) {
    if (!r || !cfg || cfg->clip_idx >= BCR_CLIP_COUNT || r->bone_count == 0u) return;
    if (r->chain_count == 0u) (void)ed_ik_auto_detect_chains(r);

    const uint32_t ci = cfg->clip_idx;
    const uint32_t bc = r->bone_count;
    const uint32_t nf = (cfg->frames >= 4u && cfg->frames <= ED_RIG_MAX_CLIP_FRAMES)
        ? cfg->frames : 24u;
    const float fps = (cfg->fps > 0.0f) ? cfg->fps : 24.0f;
    const float height = fmaxf(0.3f, r->bounds_max[3]);
    const float stride = (cfg->stride_m > 0.0f) ? cfg->stride_m : (height * 0.45f);
    const float lift   = (cfg->lift_m > 0.0f)   ? cfg->lift_m   : (height * 0.14f);
    const float bob    = (cfg->body_bob_m > 0.0f) ? cfg->body_bob_m : (height * 0.04f);
    const float sway   = (cfg->spine_sway_rad > 0.0f) ? cfg->spine_sway_rad : 0.08f;
    const EdBodyPlan plan = cfg->plan;
    const EdGaitStyle style = cfg->style;

    EdClip *c = &r->clips[ci];
    if (!pr_resize_clip(c, bc, nf, fps, 1u)) return;
    c->treadmill_vel[0] = 0.0f;
    c->treadmill_vel[1] = 0.0f;
    c->treadmill_vel[2] = cfg->in_place ? -(cfg->speed_mps > 0.0f ? cfg->speed_mps : stride * (fps / (float)nf)) : 0.0f;
    c->treadmill_vel[3] = 0.0f;

    uint32_t key_step = (nf >= 16u) ? (nf / 8u) : 2u;
    if (key_step < 1u) key_step = 1u;

    for (uint32_t f = 0u; f < nf; ++f) {
        float u = (float)f / (float)nf;
        float ph = PR_TAU * u;
        EdPoseSample pose;
        memset(&pose, 0, sizeof(pose));
        pose.bone_count = bc;
        for (uint32_t b = 0u; b < bc; ++b) pose.local[b] = pr_key_ident(f);

        /* Axial body, spine, head, tail & wing motion */
        for (uint32_t b = 0u; b < bc; ++b) {
            const EdBone *eb = &r->bones[b];
            if (eb->role == ED_ROLE_ROOT && b == r->topo[0]) {
                float bob_y = (plan == ED_PLAN_WINGED)
                    ? sinf(ph - 0.6f) * bob * 2.5f
                    : sinf(2.0f * ph) * bob;
                pose.local[b].t[1] = bob_y;
            } else if (eb->role == ED_ROLE_SPINE) {
                float pitch = (style == ED_GAIT_GALLOP) ? sinf(ph) * sway * 1.4f
                                                        : sinf(2.0f * ph) * sway * 0.4f;
                float yaw   = sinf(ph) * sway * 0.6f;
                float qx[4], qy[4];
                pr_q_axis_angle(1, 0, 0, pitch, qx);
                pr_q_axis_angle(0, 1, 0, yaw, qy);
                pr_q_mul(qx, qy, pose.local[b].q);
            } else if (eb->role == ED_ROLE_HEAD) {
                float pitch = -sinf(2.0f * ph) * sway * 0.35f;
                pr_q_axis_angle(1, 0, 0, pitch, pose.local[b].q);
            } else if (eb->role == ED_ROLE_TAIL) {
                float lag = (float)(b & 3u) * 0.45f;
                pr_q_axis_angle(0, 1, 0, sinf(ph - lag) * sway * 2.0f, pose.local[b].q);
            } else if (eb->role == ED_ROLE_WING) {
                bool is_r = (eb->head[0] < 0.0f) || strstr(eb->name, "_R") != NULL;
                float sgn = is_r ? -1.0f : 1.0f;
                float amp = (style == ED_GAIT_GLIDE) ? 0.08f : 0.48f;
                float lag = (strstr(eb->name, "outer") != NULL) ? 0.75f
                          : (strstr(eb->name, "mid") != NULL ? 0.35f : 0.0f);
                pr_q_axis_angle(0, 0, 1, sgn * sinf(ph - lag) * amp, pose.local[b].q);
            }
        }
        pr_fk_full(r, &pose);

        /* Limb IK targets for walking/running chains */
        if (plan != ED_PLAN_WINGED) {
            for (uint32_t k = 0u; k < r->chain_count; ++k) {
                const EdLimbChain *ch = &r->chains[k];
                const char *en = r->bones[ch->end].name;
                if (strstr(en, "wing") != NULL) continue;
                bool is_arm = (plan == ED_PLAN_BIPED) &&
                              (strstr(en, "hand") != NULL || strstr(en, "fist") != NULL);
                float lp = fmodf(u + pr_chain_phase(r, ch, plan, style) + (is_arm ? 0.5f : 0.0f), 1.0f);
                const float *rest = (ch->end == ch->mid)
                    ? r->bones[ch->mid].tail : r->bones[ch->end].head;
                float dz, dy;
                if (lp < 0.5f) {
                    /* Stance: sweep backward on ground */
                    float s = lp * 2.0f;
                    dz = pr_lerpf(0.5f * stride, -0.5f * stride, s);
                    dy = 0.0f;
                } else {
                    /* Swing: arc forward & up */
                    float s = (lp - 0.5f) * 2.0f;
                    dz = pr_lerpf(-0.5f * stride, 0.5f * stride, s);
                    dy = sinf(PR_PI * s) * lift;
                }
                if (is_arm) { dz *= 0.65f; dy *= 0.35f; }
                float tgt[4] = { rest[0], rest[1] + dy, rest[2] + dz, 1.0f };
                (void)ed_ik_solve_chain_to_target(r, k, &pose, tgt);
            }
        }

        bool is_sparse = ((f % key_step) == 0u);
        for (uint32_t b = 0u; b < bc; ++b) {
            EdKeyTrks *dst = &c->keys[(size_t)f * bc + b];
            *dst = pose.local[b];
            dst->tick   = (int32_t)f * ED_ANIM_TPF;
            dst->interp = ED_INTERP_SQUAD;
            dst->ease   = ED_EASE_SMOOTH;
            ed_rig_ease_preset_cp(ED_EASE_SMOOTH, dst->ease_cp);
            dst->flags  = (uint8_t)(ED_KF_DIRTY | (is_sparse ? ED_KF_SPARSE : 0u));
            dst->kind   = (uint8_t)((f == 0u || f == nf / 2u) ? ED_KK_EXTREME : ED_KK_NORMAL);
        }
    }
    r->clip_dirty_mask |= (1u << ci);
}

void ed_proc_gen_starter_clip(EdRig *r, uint32_t clip_idx, EdBodyPlan plan) {
    if (!r || clip_idx >= BCR_CLIP_COUNT || r->bone_count == 0u) return;
    const float h = fmaxf(0.3f, r->bounds_max[3]);
    if (clip_idx == ED_RIG_CLIP_RUN) {
        EdGaitCfg cfg;
        memset(&cfg, 0, sizeof(cfg));
        cfg.plan = plan;
        cfg.style = (plan == ED_PLAN_QUAD) ? ED_GAIT_TROT
                  : (plan == ED_PLAN_HEXAPOD ? ED_GAIT_TRIPOD
                  : (plan == ED_PLAN_WINGED ? ED_GAIT_FLAP : ED_GAIT_DEFAULT));
        cfg.clip_idx = (uint8_t)clip_idx;
        cfg.in_place = 1u;
        cfg.frames   = 24u;
        cfg.fps      = 24.0f;
        cfg.stride_m = h * 0.45f;
        cfg.lift_m   = h * 0.14f;
        cfg.body_bob_m = h * 0.04f;
        cfg.spine_sway_rad = 0.08f;
        ed_proc_gen_gait(r, &cfg);
        return;
    }

    const uint32_t bc = r->bone_count;
    const uint32_t nf = (clip_idx == ED_RIG_CLIP_HIT) ? 16u : 24u;
    const uint8_t loop = (clip_idx == ED_RIG_CLIP_IDLE) ? 1u : 0u;
    EdClip *c = &r->clips[clip_idx];
    if (!pr_resize_clip(c, bc, nf, 24.0f, loop)) return;

    for (uint32_t f = 0u; f < nf; ++f) {
        float u = loop ? ((float)f / (float)nf) : ((float)f / (float)(nf - 1u));
        bool is_sparse = (f == 0u || f == nf - 1u || (f % 4u) == 0u);
        for (uint32_t b = 0u; b < bc; ++b) {
            EdKeyTrks k = pr_key_ident(f);
            const EdBone *eb = &r->bones[b];
            if (clip_idx == ED_RIG_CLIP_IDLE) {
                float w = sinf(PR_TAU * u);
                if (eb->role == ED_ROLE_SPINE) {
                    pr_q_axis_angle(1, 0, 0, w * 0.045f, k.q);
                    k.s[0] = 1.0f + w * 0.015f;
                    k.s[2] = 1.0f + w * 0.015f;
                } else if (eb->role == ED_ROLE_HEAD) {
                    pr_q_axis_angle(1, 0, 0, -w * 0.03f, k.q);
                } else if (eb->role == ED_ROLE_TAIL) {
                    pr_q_axis_angle(0, 1, 0, sinf(PR_TAU * u - 0.5f) * 0.14f, k.q);
                } else if (eb->role == ED_ROLE_WING) {
                    float sgn = (eb->head[0] < 0.0f) ? -1.0f : 1.0f;
                    pr_q_axis_angle(0, 0, 1, sgn * w * 0.22f, k.q);
                }
            } else if (clip_idx == ED_RIG_CLIP_ATTACK) {
                /* Anticipation (0..0.3) -> strike lunge (0.3..0.55) -> recover (0.55..1) */
                float env = (u < 0.3f) ? (-sinf(PR_PI * (u / 0.3f)) * 0.45f)
                          : (u < 0.55f ? sinf(PR_PI * ((u - 0.3f) / 0.25f))
                          : (1.0f - (u - 0.55f) / 0.45f) * 0.15f * sinf(PR_PI * ((u - 0.55f) / 0.45f)));
                if (eb->role == ED_ROLE_ROOT && b == r->topo[0]) {
                    k.t[2] = env * h * 0.22f;
                } else if (eb->role == ED_ROLE_SPINE) {
                    pr_q_axis_angle(1, 0, 0, env * 0.32f, k.q);
                } else if (eb->role == ED_ROLE_HEAD) {
                    pr_q_axis_angle(1, 0, 0, env * 0.20f, k.q);
                } else if (strstr(eb->name, "jaw") != NULL || strstr(eb->name, "mand") != NULL) {
                    pr_q_axis_angle(1, 0, 0, fmaxf(0.0f, env) * 0.55f, k.q);
                }
            } else {
                /* HIT: snappy recoil + damped settle */
                float env = sinf(PR_PI * fminf(1.0f, u * 1.4f)) * expf(-3.0f * u);
                if (eb->role == ED_ROLE_ROOT && b == r->topo[0]) {
                    k.t[2] = -env * h * 0.12f;
                } else if (eb->role == ED_ROLE_SPINE) {
                    pr_q_axis_angle(1, 0, 0, -env * 0.38f, k.q);
                } else if (eb->role == ED_ROLE_HEAD) {
                    pr_q_axis_angle(1, 0, 0, -env * 0.28f, k.q);
                }
            }
            k.flags = (uint8_t)(ED_KF_DIRTY | (is_sparse ? ED_KF_SPARSE : 0u));
            k.ease  = ED_EASE_SMOOTH;
            ed_rig_ease_preset_cp(ED_EASE_SMOOTH, k.ease_cp);
            c->keys[(size_t)f * bc + b] = k;
        }
    }
    r->clip_dirty_mask |= (1u << clip_idx);
}

void ed_proc_bake_layers_to_base(EdRig *r, uint32_t clip_idx) {
    if (!r || clip_idx >= BCR_CLIP_COUNT || r->bone_count == 0u) return;
    EdClip *c = &r->clips[clip_idx];
    if (!c->keys || c->frames == 0u) return;

    const uint32_t nf = c->frames;
    const uint32_t bc = r->bone_count;
    EdPoseSample *poses = (EdPoseSample *)malloc((size_t)nf * sizeof(EdPoseSample));
    if (!poses) return;

    for (uint32_t f = 0u; f < nf; ++f) {
        pr_eval_frame_internal(r, clip_idx, f, false, &poses[f]);
    }
    if (!c->mute_layers && c->breath.enabled) {
        ed_proc_eval_breath_clip(r, c, poses);
    }
    ed_proc_apply_clip_mods(r, c, poses);
    if (!c->mute_layers) {
        ed_proc_eval_springs_clip(r, c, poses, c->loop ? 3u : 1u);
    }
    if (c->pin_count > 0u) {
        for (uint32_t f = 0u; f < nf; ++f) {
            ed_ik_apply_pins_frame(r, c, f, &poses[f]);
        }
    }

    for (uint32_t f = 0u; f < nf; ++f) {
        for (uint32_t b = 0u; b < bc; ++b) {
            EdKeyTrks *dst = &c->keys[(size_t)f * bc + b];
            *dst = poses[f].local[b];
            dst->flags |= ED_KF_DIRTY;
        }
    }
    free(poses);

    /* Clear non-base layers & reset modifiers to identity */
    for (uint32_t li = 1u; li < ED_MAX_LAYERS; ++li) {
        free(c->layers[li].keys);
        memset(&c->layers[li], 0, sizeof(c->layers[li]));
    }
    c->layer_count  = 1u;
    c->active_layer = 0u;
    c->layers[0].weight = 1.0f;
    c->layers[0].muted  = 0u;
    c->layers[0].solo   = 0u;
    for (uint32_t b = 0u; b < bc; ++b) c->springs[b].enabled = 0u;
    c->breath.enabled  = 0u;
    c->mod_exaggerate  = 1.0f;
    c->mod_overlap_s   = 0.0f;
    c->mod_snap        = 0.0f;
    c->mod_ground_pin  = 0u;
    c->dirty           = 1u;
    r->clip_dirty_mask |= (1u << clip_idx);
}