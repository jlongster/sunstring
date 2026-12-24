/*
 * bow — 1-Click Auto-Rig Templates & Procedural Clip-Polish Kit (`ed_rig_templates.m`)
 *
 * Clean C23 / ObjC-ARC (-std=c23 -fobjc-arc -O3 -Wall -Wextra -Werror).
 * Zero 3-lane vectors (always float[4] or scalars).
 */

#import <Foundation/Foundation.h>

#include <ctype.h>
#include <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "ed_rig_templates.h"
#include "ed_ui.h"

#define RT_PI      3.14159265358979323846f
#define RT_TAU     6.28318530717958647692f
#define RT_DEG2RAD (RT_PI / 180.0f)

#define RT_DF      (ED_BF_DEFORM)
#define RT_DFC     (ED_BF_DEFORM | ED_BF_CONNECTED)

/* -------------------------------------------------------------------------- */
/* 0. Scalar, String, Quaternion (xyzw) & Keyframe Helpers                    */
/* -------------------------------------------------------------------------- */

static inline float rt_clampf(float v, float lo, float hi) {
    return v < lo ? lo : (v > hi ? hi : v);
}

static inline float rt_lerpf(float a, float b, float t) {
    return a + (b - a) * t;
}

static inline float rt_smooth01(float t) {
    float x = rt_clampf(t, 0.0f, 1.0f);
    return x * x * (3.0f - 2.0f * x);
}

static inline float rt_canon_zero(float v) {
    return (v == 0.0f) ? 0.0f : v;
}

static bool rt_str_has_ci(const char *hay, const char *needle) {
    if (!hay || !needle || !needle[0]) return false;
    size_t nl = strlen(needle);
    for (const char *p = hay; *p; ++p) {
        size_t i = 0u;
        while (i < nl && p[i] &&
               tolower((unsigned char)p[i]) == tolower((unsigned char)needle[i])) {
            ++i;
        }
        if (i == nl) return true;
    }
    return false;
}

static void rt_set_msg(char *buf, size_t cap, const char *fmt, ...)
    __attribute__((format(printf, 3, 4)));
static void rt_set_msg(char *buf, size_t cap, const char *fmt, ...) {
    if (!buf || cap == 0u) return;
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, cap, fmt, ap);
    va_end(ap);
}

static void rt_set_status(EdRigTplState *st, bool is_err, const char *fmt, ...)
    __attribute__((format(printf, 3, 4)));
static void rt_set_status(EdRigTplState *st, bool is_err, const char *fmt, ...) {
    if (!st) return;
    st->status_is_err = is_err;
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(st->status, sizeof(st->status), fmt, ap);
    va_end(ap);
}

static inline void rt_q_norm(float q[4]) {
    float n2 = q[0]*q[0] + q[1]*q[1] + q[2]*q[2] + q[3]*q[3];
    if (!isfinite(n2) || n2 < 1e-12f) {
        q[0] = 0.0f; q[1] = 0.0f; q[2] = 0.0f; q[3] = 1.0f;
        return;
    }
    float inv = 1.0f / sqrtf(n2);
    q[0] = rt_canon_zero(q[0] * inv);
    q[1] = rt_canon_zero(q[1] * inv);
    q[2] = rt_canon_zero(q[2] * inv);
    q[3] = rt_canon_zero(q[3] * inv);
}

static inline void rt_q_mul(const float a[4], const float b[4], float out[4]) {
    float x = a[3]*b[0] + a[0]*b[3] + a[1]*b[2] - a[2]*b[1];
    float y = a[3]*b[1] - a[0]*b[2] + a[1]*b[3] + a[2]*b[0];
    float z = a[3]*b[2] + a[0]*b[1] - a[1]*b[0] + a[2]*b[3];
    float w = a[3]*b[3] - a[0]*b[0] - a[1]*b[1] - a[2]*b[2];
    out[0] = x; out[1] = y; out[2] = z; out[3] = w;
}

static inline void rt_q_conj(const float q[4], float out[4]) {
    out[0] = -q[0]; out[1] = -q[1]; out[2] = -q[2]; out[3] = q[3];
}

static inline void rt_q_from_euler_xyz(float rx, float ry, float rz, float out[4]) {
    float cx = cosf(0.5f * rx), sx = sinf(0.5f * rx);
    float cy = cosf(0.5f * ry), sy = sinf(0.5f * ry);
    float cz = cosf(0.5f * rz), sz = sinf(0.5f * rz);
    float qx[4] = { sx, 0.0f, 0.0f, cx };
    float qy[4] = { 0.0f, sy, 0.0f, cy };
    float qz[4] = { 0.0f, 0.0f, sz, cz };
    float tmp[4];
    rt_q_mul(qy, qx, tmp);
    rt_q_mul(tmp, qz, out);
    rt_q_norm(out);
}

/* SO(3) log map: unit quat -> rotation vector (axis * angle) in out[0..2], out[3]=0. */
static void rt_q_log(const float q_in[4], float out[4]) {
    float q[4] = { q_in[0], q_in[1], q_in[2], q_in[3] };
    rt_q_norm(q);
    if (q[3] < 0.0f) {
        q[0] = -q[0]; q[1] = -q[1]; q[2] = -q[2]; q[3] = -q[3];
    }
    float vlen = sqrtf(q[0]*q[0] + q[1]*q[1] + q[2]*q[2]);
    float scale;
    if (vlen < 1e-5f) {
        scale = 2.0f;
    } else {
        float half_ang = atan2f(vlen, q[3]);
        scale = (2.0f * half_ang) / vlen;
    }
    out[0] = q[0] * scale;
    out[1] = q[1] * scale;
    out[2] = q[2] * scale;
    out[3] = 0.0f;
}

/* SO(3) exp map: rotation vector v[0..2] -> unit quat out[4]. */
static void rt_q_exp(const float v[4], float out[4]) {
    float ang = sqrtf(v[0]*v[0] + v[1]*v[1] + v[2]*v[2]);
    if (!isfinite(ang) || ang < 1e-6f) {
        out[0] = 0.5f * v[0];
        out[1] = 0.5f * v[1];
        out[2] = 0.5f * v[2];
        out[3] = 1.0f;
        rt_q_norm(out);
        return;
    }
    float half = 0.5f * ang;
    float s = sinf(half) / ang;
    out[0] = v[0] * s;
    out[1] = v[1] * s;
    out[2] = v[2] * s;
    out[3] = cosf(half);
    rt_q_norm(out);
}

static void rt_q_slerp(const float a[4], const float b_in[4], float t, float out[4]) {
    float b[4] = { b_in[0], b_in[1], b_in[2], b_in[3] };
    float dot = a[0]*b[0] + a[1]*b[1] + a[2]*b[2] + a[3]*b[3];
    if (dot < 0.0f) {
        dot = -dot;
        b[0] = -b[0]; b[1] = -b[1]; b[2] = -b[2]; b[3] = -b[3];
    }
    if (dot > 0.9995f) {
        for (int i = 0; i < 4; ++i) out[i] = rt_lerpf(a[i], b[i], t);
        rt_q_norm(out);
        return;
    }
    float th = acosf(rt_clampf(dot, -1.0f, 1.0f));
    float inv_s = 1.0f / sinf(th);
    float wa = sinf((1.0f - t) * th) * inv_s;
    float wb = sinf(t * th) * inv_s;
    for (int i = 0; i < 4; ++i) out[i] = wa * a[i] + wb * b[i];
    rt_q_norm(out);
}

/* Right-multiplies q by delta Euler (rx, ry, rz) in radians. */
static inline void rt_q_apply_euler(float q[4], float rx, float ry, float rz) {
    float dq[4], res[4];
    rt_q_from_euler_xyz(rx, ry, rz, dq);
    rt_q_mul(q, dq, res);
    rt_q_norm(res);
    if (res[0]*q[0] + res[1]*q[1] + res[2]*q[2] + res[3]*q[3] < 0.0f) {
        res[0] = -res[0]; res[1] = -res[1]; res[2] = -res[2]; res[3] = -res[3];
    }
    memcpy(q, res, sizeof(res));
}

static EdKeyTrks rt_key_ident(uint32_t frame) {
    EdKeyTrks k;
    memset(&k, 0, sizeof(k));
    k.q[3] = 1.0f;
    k.s[0] = 1.0f; k.s[1] = 1.0f; k.s[2] = 1.0f; k.s[3] = 1.0f;
    k.ease_cp[0] = 0.42f; k.ease_cp[1] = 0.0f;
    k.ease_cp[2] = 0.58f; k.ease_cp[3] = 1.0f;
    k.tick   = (int32_t)frame * ED_ANIM_TPF;
    k.flags  = ED_KF_DIRTY;
    k.interp = ED_INTERP_SQUAD;
    k.kind   = ED_KK_NORMAL;
    k.ease   = ED_EASE_SMOOTH;
    return k;
}

static uint32_t rt_wrap_frame(int32_t f, uint32_t nf, bool loop) {
    if (nf == 0u) return 0u;
    if (loop) {
        int32_t n = (int32_t)nf;
        int32_t m = f % n;
        return (uint32_t)(m < 0 ? m + n : m);
    }
    if (f < 0) return 0u;
    if ((uint32_t)f >= nf) return nf - 1u;
    return (uint32_t)f;
}

static bool rt_reset_clip(EdClip *c, const char *name, uint32_t bc,
                          uint32_t frames, float fps, uint8_t loop) {
    if (!c || bc == 0u || bc > ED_MAX_BONES || frames == 0u ||
        frames > ED_RIG_MAX_CLIP_FRAMES) {
        return false;
    }
    EdKeyTrks *nk = (EdKeyTrks *)malloc((size_t)frames * bc * sizeof(EdKeyTrks));
    if (!nk) return false;
    for (uint32_t f = 0u; f < frames; ++f) {
        for (uint32_t b = 0u; b < bc; ++b) {
            nk[(size_t)f * bc + b] = rt_key_ident(f);
        }
    }
    free(c->keys);
    free(c->orig_m34);
    free(c->baked_f16);
    for (uint32_t li = 0u; li < ED_MAX_LAYERS; ++li) {
        free(c->layers[li].keys);
    }
    memset(c, 0, sizeof(*c));
    if (name && name[0]) {
        snprintf(c->name, sizeof(c->name), "%s", name);
    }
    c->frames         = frames;
    c->fps            = (isfinite(fps) && fps > 0.0f) ? fps : 24.0f;
    c->loop           = loop;
    c->dirty          = 1u;
    c->layer_count    = 1u;
    c->keys           = nk;
    c->mod_speed      = 1.0f;
    c->mod_exaggerate = 1.0f;
    snprintf(c->layers[0].name, sizeof(c->layers[0].name), "Base");
    c->layers[0].bone_mask = (bc >= 32u) ? 0xFFFFFFFFu : ((1u << bc) - 1u);
    c->layers[0].weight    = 1.0f;
    c->layers[0].kind      = ED_LAYER_KIND_BASE;
    return true;
}

static bool rt_ensure_clip_keys(EdRig *rig, uint32_t clip_idx, EdClip **out_c) {
    if (!rig || rig->bone_count == 0u || rig->bone_count > ED_MAX_BONES ||
        clip_idx >= BCR_CLIP_COUNT) {
        return false;
    }
    EdClip *c = &rig->clips[clip_idx];
    if (c->frames == 0u || !c->keys) return false;
    if (!isfinite(c->fps) || c->fps <= 0.0f) c->fps = 24.0f;
    *out_c = c;
    return true;
}

static float rt_rig_height(const EdRig *rig) {
    if (!rig) return 1.8f;
    if (isfinite(rig->bounds_max[3]) && rig->bounds_max[3] > 0.1f) {
        return rig->bounds_max[3];
    }
    float mny = 1e9f, mxy = -1e9f;
    for (uint32_t b = 0u; b < rig->bone_count; ++b) {
        float hy = rig->bones[b].head[1], ty = rig->bones[b].tail[1];
        if (hy < mny) mny = hy;
        if (ty < mny) mny = ty;
        if (hy > mxy) mxy = hy;
        if (ty > mxy) mxy = ty;
    }
    return (mxy > mny + 0.05f) ? (mxy - mny) : 1.5f;
}

/* Returns 1 for Left, 2 for Right, 0 for Midline. */
static int rt_name_side(const char *nm) {
    if (!nm) return 0;
    size_t n = strlen(nm);
    if (n >= 2u && (nm[n - 2u] == '.' || nm[n - 2u] == '_')) {
        char c = nm[n - 1u];
        if (c == 'L' || c == 'l') return 1;
        if (c == 'R' || c == 'r') return 2;
    }
    if (strstr(nm, "_FL_") || strstr(nm, "_ML_") || strstr(nm, "_HL_") ||
        strstr(nm, "_BL_") || strstr(nm, "_L_")) {
        return 1;
    }
    if (strstr(nm, "_FR_") || strstr(nm, "_MR_") || strstr(nm, "_HR_") ||
        strstr(nm, "_BR_") || strstr(nm, "_R_")) {
        return 2;
    }
    return 0;
}

static bool rt_left_to_right_name(const char *in, char out[32]) {
    if (!in) return false;
    size_t n = strlen(in);
    if (n == 0u || n >= 32u) return false;
    memcpy(out, in, n + 1u);
    if (n >= 2u && (in[n - 2u] == '.' || in[n - 2u] == '_')) {
        if (in[n - 1u] == 'L') { out[n - 1u] = 'R'; return true; }
        if (in[n - 1u] == 'l') { out[n - 1u] = 'r'; return true; }
    }
    static const char *const kPairs[][2] = {
        { "_FL_", "_FR_" }, { "_ML_", "_MR_" }, { "_HL_", "_HR_" },
        { "_BL_", "_BR_" }, { "_L_",  "_R_"  },
    };
    for (size_t i = 0u; i < sizeof(kPairs) / sizeof(kPairs[0]); ++i) {
        char *p = strstr(out, kPairs[i][0]);
        if (p) {
            memcpy(p, kPairs[i][1], strlen(kPairs[i][1]));
            return true;
        }
    }
    return false;
}

static int rt_find_bone(const EdRig *rig, const char *name) {
    for (uint32_t b = 0u; b < rig->bone_count; ++b) {
        if (strcmp(rig->bones[b].name, name) == 0) return (int)b;
    }
    return -1;
}

static inline void rt_hook_before(const EdRigTplHooks *h, const char *label) {
    if (h && h->before_edit) h->before_edit(h->user, label);
}

static inline void rt_hook_after(const EdRigTplHooks *h, bool cancelled) {
    if (h && h->after_edit) h->after_edit(h->user, cancelled);
}

/* -------------------------------------------------------------------------- */
/* 1. The 5 BCR1-Ready Skeleton Templates (+Y up, +Z forward, +X left)        */
/* -------------------------------------------------------------------------- */

#define BSPEC(nm, par, role, col, fl, sd, kg, hx, hy, hz, hr, tx, ty, tz, tr) \
    { nm, (int16_t)(par), (uint8_t)(role), (uint8_t)(col), (uint8_t)(fl),     \
      (uint8_t)(sd), 0u, 0u, (kg),                                            \
      { (hx), (hy), (hz), (hr) }, { (tx), (ty), (tz), (tr) } }

/* 1. Biped Warrior — 21 bones (6 midline + 8 arm + 6 leg + 1 cape) */
static const EdRigTplBoneSpec kBipedBones[] = {
    BSPEC("root",        -1, ED_ROLE_ROOT,  0, 0,      0, 0.5f,  0.00f, 0.00f,  0.00f, 0.04f,  0.00f, 0.12f,  0.00f, 0.03f),
    BSPEC("pelvis",       0, ED_ROLE_SPINE, 0, RT_DF,  0, 12.0f, 0.00f, 0.94f,  0.00f, 0.14f,  0.00f, 1.08f,  0.00f, 0.13f),
    BSPEC("spine",        1, ED_ROLE_SPINE, 0, RT_DFC, 0, 11.0f, 0.00f, 1.08f,  0.00f, 0.13f,  0.00f, 1.28f, -0.01f, 0.14f),
    BSPEC("chest",        2, ED_ROLE_SPINE, 0, RT_DFC, 0, 14.0f, 0.00f, 1.28f, -0.01f, 0.15f,  0.00f, 1.50f,  0.00f, 0.14f),
    BSPEC("neck",         3, ED_ROLE_SPINE, 0, RT_DFC, 0, 2.0f,  0.00f, 1.50f,  0.00f, 0.06f,  0.00f, 1.60f,  0.01f, 0.06f),
    BSPEC("head",         4, ED_ROLE_HEAD,  0, RT_DFC, 0, 5.0f,  0.00f, 1.60f,  0.01f, 0.10f,  0.00f, 1.82f,  0.02f, 0.09f),
    BSPEC("clavicle.L",   3, ED_ROLE_LIMB,  1, RT_DF,  1, 1.5f,  0.05f, 1.46f,  0.00f, 0.06f,  0.19f, 1.47f, -0.01f, 0.06f),
    BSPEC("upper_arm.L",  6, ED_ROLE_LIMB,  1, RT_DFC, 1, 2.8f,  0.19f, 1.47f, -0.01f, 0.06f,  0.44f, 1.33f, -0.02f, 0.05f),
    BSPEC("forearm.L",    7, ED_ROLE_LIMB,  1, RT_DFC, 1, 1.8f,  0.44f, 1.33f, -0.02f, 0.05f,  0.66f, 1.18f,  0.03f, 0.04f),
    BSPEC("hand.L",       8, ED_ROLE_LIMB,  1, RT_DFC, 1, 0.8f,  0.66f, 1.18f,  0.03f, 0.04f,  0.78f, 1.12f,  0.05f, 0.03f),
    BSPEC("clavicle.R",   3, ED_ROLE_LIMB,  1, RT_DF,  2, 1.5f, -0.05f, 1.46f,  0.00f, 0.06f, -0.19f, 1.47f, -0.01f, 0.06f),
    BSPEC("upper_arm.R", 10, ED_ROLE_LIMB,  1, RT_DFC, 2, 2.8f, -0.19f, 1.47f, -0.01f, 0.06f, -0.44f, 1.33f, -0.02f, 0.05f),
    BSPEC("forearm.R",   11, ED_ROLE_LIMB,  1, RT_DFC, 2, 1.8f, -0.44f, 1.33f, -0.02f, 0.05f, -0.66f, 1.18f,  0.03f, 0.04f),
    BSPEC("hand.R",      12, ED_ROLE_LIMB,  1, RT_DFC, 2, 0.8f, -0.66f, 1.18f,  0.03f, 0.04f, -0.78f, 1.12f,  0.05f, 0.03f),
    BSPEC("thigh.L",      1, ED_ROLE_LIMB,  2, RT_DF,  1, 7.5f,  0.11f, 0.92f,  0.00f, 0.09f,  0.12f, 0.50f,  0.02f, 0.07f),
    BSPEC("shin.L",      14, ED_ROLE_LIMB,  2, RT_DFC, 1, 4.0f,  0.12f, 0.50f,  0.02f, 0.06f,  0.12f, 0.09f, -0.01f, 0.05f),
    BSPEC("foot.L",      15, ED_ROLE_FOOT,  2, RT_DFC, 1, 1.2f,  0.12f, 0.09f, -0.01f, 0.05f,  0.12f, 0.00f,  0.16f, 0.04f),
    BSPEC("thigh.R",      1, ED_ROLE_LIMB,  2, RT_DF,  2, 7.5f, -0.11f, 0.92f,  0.00f, 0.09f, -0.12f, 0.50f,  0.02f, 0.07f),
    BSPEC("shin.R",      17, ED_ROLE_LIMB,  2, RT_DFC, 2, 4.0f, -0.12f, 0.50f,  0.02f, 0.06f, -0.12f, 0.09f, -0.01f, 0.05f),
    BSPEC("foot.R",      18, ED_ROLE_FOOT,  2, RT_DFC, 2, 1.2f, -0.12f, 0.09f, -0.01f, 0.05f, -0.12f, 0.00f,  0.16f, 0.04f),
    BSPEC("cape",         3, ED_ROLE_TAIL,  3, RT_DF,  0, 1.5f,  0.00f, 1.46f, -0.11f, 0.12f,  0.00f, 0.72f, -0.22f, 0.14f),
};

/* 2. Quadruped Beast — 22 bones (10 midline + 4x 3-bone legs) */
static const EdRigTplBoneSpec kQuadBones[] = {
    BSPEC("root",      -1, ED_ROLE_ROOT,  0, 0,      0, 0.5f,  0.00f, 0.00f,  0.00f, 0.04f,  0.00f, 0.10f,  0.00f, 0.03f),
    BSPEC("pelvis",     0, ED_ROLE_SPINE, 0, RT_DF,  0, 12.0f, 0.00f, 0.68f, -0.38f, 0.16f,  0.00f, 0.70f, -0.14f, 0.16f),
    BSPEC("spine",      1, ED_ROLE_SPINE, 0, RT_DFC, 0, 12.0f, 0.00f, 0.70f, -0.14f, 0.16f,  0.00f, 0.72f,  0.14f, 0.17f),
    BSPEC("chest",      2, ED_ROLE_SPINE, 0, RT_DFC, 0, 16.0f, 0.00f, 0.72f,  0.14f, 0.19f,  0.00f, 0.74f,  0.42f, 0.18f),
    BSPEC("neck",       3, ED_ROLE_SPINE, 0, RT_DFC, 0, 5.0f,  0.00f, 0.74f,  0.42f, 0.12f,  0.00f, 0.94f,  0.62f, 0.10f),
    BSPEC("head",       4, ED_ROLE_HEAD,  0, RT_DFC, 0, 6.0f,  0.00f, 0.94f,  0.62f, 0.12f,  0.00f, 0.92f,  0.92f, 0.07f),
    BSPEC("jaw",        5, ED_ROLE_HEAD,  0, RT_DF,  0, 1.0f,  0.00f, 0.88f,  0.68f, 0.06f,  0.00f, 0.84f,  0.89f, 0.04f),
    BSPEC("tail1",      1, ED_ROLE_TAIL,  3, RT_DF,  0, 1.2f,  0.00f, 0.68f, -0.40f, 0.06f,  0.00f, 0.63f, -0.64f, 0.05f),
    BSPEC("tail2",      7, ED_ROLE_TAIL,  3, RT_DFC, 0, 0.8f,  0.00f, 0.63f, -0.64f, 0.05f,  0.00f, 0.56f, -0.88f, 0.04f),
    BSPEC("tail3",      8, ED_ROLE_TAIL,  3, RT_DFC, 0, 0.5f,  0.00f, 0.56f, -0.88f, 0.04f,  0.00f, 0.50f, -1.08f, 0.03f),
    BSPEC("f_upper.L",  3, ED_ROLE_LIMB,  1, RT_DF,  1, 3.5f,  0.16f, 0.66f,  0.34f, 0.07f,  0.16f, 0.38f,  0.29f, 0.05f),
    BSPEC("f_lower.L", 10, ED_ROLE_LIMB,  1, RT_DFC, 1, 2.0f,  0.16f, 0.38f,  0.29f, 0.05f,  0.16f, 0.09f,  0.34f, 0.04f),
    BSPEC("f_paw.L",   11, ED_ROLE_FOOT,  1, RT_DFC, 1, 0.8f,  0.16f, 0.09f,  0.34f, 0.04f,  0.16f, 0.00f,  0.44f, 0.04f),
    BSPEC("f_upper.R",  3, ED_ROLE_LIMB,  1, RT_DF,  2, 3.5f, -0.16f, 0.66f,  0.34f, 0.07f, -0.16f, 0.38f,  0.29f, 0.05f),
    BSPEC("f_lower.R", 13, ED_ROLE_LIMB,  1, RT_DFC, 2, 2.0f, -0.16f, 0.38f,  0.29f, 0.05f, -0.16f, 0.09f,  0.34f, 0.04f),
    BSPEC("f_paw.R",   14, ED_ROLE_FOOT,  1, RT_DFC, 2, 0.8f, -0.16f, 0.09f,  0.34f, 0.04f, -0.16f, 0.00f,  0.44f, 0.04f),
    BSPEC("h_thigh.L",  1, ED_ROLE_LIMB,  2, RT_DF,  1, 4.5f,  0.17f, 0.66f, -0.32f, 0.08f,  0.17f, 0.40f, -0.24f, 0.06f),
    BSPEC("h_shin.L",  16, ED_ROLE_LIMB,  2, RT_DFC, 1, 2.2f,  0.17f, 0.40f, -0.24f, 0.05f,  0.17f, 0.10f, -0.36f, 0.04f),
    BSPEC("h_paw.L",   17, ED_ROLE_FOOT,  2, RT_DFC, 1, 0.8f,  0.17f, 0.10f, -0.36f, 0.04f,  0.17f, 0.00f, -0.26f, 0.04f),
    BSPEC("h_thigh.R",  1, ED_ROLE_LIMB,  2, RT_DF,  2, 4.5f, -0.17f, 0.66f, -0.32f, 0.08f, -0.17f, 0.40f, -0.24f, 0.06f),
    BSPEC("h_shin.R",  19, ED_ROLE_LIMB,  2, RT_DFC, 2, 2.2f, -0.17f, 0.40f, -0.24f, 0.05f, -0.17f, 0.10f, -0.36f, 0.04f),
    BSPEC("h_paw.R",   20, ED_ROLE_FOOT,  2, RT_DFC, 2, 0.8f, -0.17f, 0.10f, -0.36f, 0.04f, -0.17f, 0.00f, -0.26f, 0.04f),
};

/* 3. Winged Wyvern — 23 bones (11 midline + L/R 4-bone wings + L/R 2-bone legs) */
static const EdRigTplBoneSpec kWyvernBones[] = {
    BSPEC("root",     -1, ED_ROLE_ROOT,  0, 0,      0, 0.5f,  0.00f, 0.00f,  0.00f, 0.05f,  0.00f, 0.14f,  0.00f, 0.04f),
    BSPEC("pelvis",    0, ED_ROLE_SPINE, 0, RT_DF,  0, 18.0f, 0.00f, 0.92f, -0.32f, 0.22f,  0.00f, 0.98f, -0.06f, 0.23f),
    BSPEC("spine",     1, ED_ROLE_SPINE, 0, RT_DFC, 0, 20.0f, 0.00f, 0.98f, -0.06f, 0.24f,  0.00f, 1.08f,  0.24f, 0.26f),
    BSPEC("chest",     2, ED_ROLE_SPINE, 0, RT_DFC, 0, 26.0f, 0.00f, 1.08f,  0.24f, 0.28f,  0.00f, 1.18f,  0.56f, 0.24f),
    BSPEC("neck1",     3, ED_ROLE_SPINE, 0, RT_DFC, 0, 7.0f,  0.00f, 1.18f,  0.56f, 0.15f,  0.00f, 1.38f,  0.84f, 0.12f),
    BSPEC("neck2",     4, ED_ROLE_SPINE, 0, RT_DFC, 0, 5.0f,  0.00f, 1.38f,  0.84f, 0.12f,  0.00f, 1.56f,  1.10f, 0.11f),
    BSPEC("head",      5, ED_ROLE_HEAD,  0, RT_DFC, 0, 8.0f,  0.00f, 1.56f,  1.10f, 0.14f,  0.00f, 1.52f,  1.48f, 0.08f),
    BSPEC("jaw",       6, ED_ROLE_HEAD,  0, RT_DF,  0, 1.5f,  0.00f, 1.48f,  1.16f, 0.08f,  0.00f, 1.42f,  1.44f, 0.05f),
    BSPEC("tail1",     1, ED_ROLE_TAIL,  3, RT_DF,  0, 5.0f,  0.00f, 0.90f, -0.34f, 0.14f,  0.00f, 0.82f, -0.78f, 0.10f),
    BSPEC("tail2",     8, ED_ROLE_TAIL,  3, RT_DFC, 0, 3.0f,  0.00f, 0.82f, -0.78f, 0.10f,  0.00f, 0.74f, -1.22f, 0.07f),
    BSPEC("tail3",     9, ED_ROLE_TAIL,  3, RT_DFC, 0, 1.5f,  0.00f, 0.74f, -1.22f, 0.07f,  0.00f, 0.68f, -1.62f, 0.04f),
    BSPEC("wing_1.L",  3, ED_ROLE_WING,  1, RT_DF,  1, 5.0f,  0.22f, 1.18f,  0.38f, 0.12f,  0.68f, 1.32f,  0.24f, 0.09f),
    BSPEC("wing_2.L", 11, ED_ROLE_WING,  1, RT_DFC, 1, 3.5f,  0.68f, 1.32f,  0.24f, 0.09f,  1.18f, 1.46f,  0.40f, 0.07f),
    BSPEC("wing_3.L", 12, ED_ROLE_WING,  1, RT_DFC, 1, 2.0f,  1.18f, 1.46f,  0.40f, 0.07f,  1.66f, 1.38f,  0.14f, 0.05f),
    BSPEC("wing_4.L", 13, ED_ROLE_WING,  1, RT_DFC, 1, 1.0f,  1.66f, 1.38f,  0.14f, 0.05f,  2.10f, 1.26f, -0.18f, 0.04f),
    BSPEC("wing_1.R",  3, ED_ROLE_WING,  1, RT_DF,  2, 5.0f, -0.22f, 1.18f,  0.38f, 0.12f, -0.68f, 1.32f,  0.24f, 0.09f),
    BSPEC("wing_2.R", 15, ED_ROLE_WING,  1, RT_DFC, 2, 3.5f, -0.68f, 1.32f,  0.24f, 0.09f, -1.18f, 1.46f,  0.40f, 0.07f),
    BSPEC("wing_3.R", 16, ED_ROLE_WING,  1, RT_DFC, 2, 2.0f, -1.18f, 1.46f,  0.40f, 0.07f, -1.66f, 1.38f,  0.14f, 0.05f),
    BSPEC("wing_4.R", 17, ED_ROLE_WING,  1, RT_DFC, 2, 1.0f, -1.66f, 1.38f,  0.14f, 0.05f, -2.10f, 1.26f, -0.18f, 0.04f),
    BSPEC("thigh.L",   1, ED_ROLE_LIMB,  2, RT_DF,  1, 6.0f,  0.22f, 0.88f, -0.22f, 0.11f,  0.24f, 0.46f, -0.06f, 0.08f),
    BSPEC("shin.L",   19, ED_ROLE_FOOT,  2, RT_DFC, 1, 3.5f,  0.24f, 0.46f, -0.06f, 0.07f,  0.24f, 0.00f, -0.14f, 0.06f),
    BSPEC("thigh.R",   1, ED_ROLE_LIMB,  2, RT_DF,  2, 6.0f, -0.22f, 0.88f, -0.22f, 0.11f, -0.24f, 0.46f, -0.06f, 0.08f),
    BSPEC("shin.R",   21, ED_ROLE_FOOT,  2, RT_DFC, 2, 3.5f, -0.24f, 0.46f, -0.06f, 0.07f, -0.24f, 0.00f, -0.14f, 0.06f),
};

/* 4. Hexapod Beetle — 22 bones (4 midline + 6x 3-bone legs) */
static const EdRigTplBoneSpec kHexapodBones[] = {
    BSPEC("root",      -1, ED_ROLE_ROOT,  0, 0,      0, 0.5f,  0.00f, 0.00f,  0.00f, 0.04f,  0.00f, 0.08f,  0.00f, 0.03f),
    BSPEC("thorax",     0, ED_ROLE_SPINE, 0, RT_DF,  0, 14.0f, 0.00f, 0.34f, -0.08f, 0.24f,  0.00f, 0.38f,  0.28f, 0.22f),
    BSPEC("abdomen",    1, ED_ROLE_SPINE, 0, RT_DF,  0, 18.0f, 0.00f, 0.34f, -0.08f, 0.28f,  0.00f, 0.30f, -0.68f, 0.18f),
    BSPEC("head",       1, ED_ROLE_HEAD,  0, RT_DFC, 0, 6.0f,  0.00f, 0.38f,  0.28f, 0.18f,  0.00f, 0.34f,  0.64f, 0.11f),
    BSPEC("f_coxa.L",   1, ED_ROLE_LIMB,  2, RT_DF,  1, 1.0f,  0.20f, 0.28f,  0.22f, 0.05f,  0.34f, 0.32f,  0.30f, 0.05f),
    BSPEC("f_femur.L",  4, ED_ROLE_LIMB,  2, RT_DFC, 1, 1.2f,  0.34f, 0.32f,  0.30f, 0.05f,  0.54f, 0.44f,  0.40f, 0.04f),
    BSPEC("f_tibia.L",  5, ED_ROLE_FOOT,  2, RT_DFC, 1, 0.8f,  0.54f, 0.44f,  0.40f, 0.04f,  0.66f, 0.00f,  0.48f, 0.03f),
    BSPEC("f_coxa.R",   1, ED_ROLE_LIMB,  2, RT_DF,  2, 1.0f, -0.20f, 0.28f,  0.22f, 0.05f, -0.34f, 0.32f,  0.30f, 0.05f),
    BSPEC("f_femur.R",  7, ED_ROLE_LIMB,  2, RT_DFC, 2, 1.2f, -0.34f, 0.32f,  0.30f, 0.05f, -0.54f, 0.44f,  0.40f, 0.04f),
    BSPEC("f_tibia.R",  8, ED_ROLE_FOOT,  2, RT_DFC, 2, 0.8f, -0.54f, 0.44f,  0.40f, 0.04f, -0.66f, 0.00f,  0.48f, 0.03f),
    BSPEC("m_coxa.L",   1, ED_ROLE_LIMB,  2, RT_DF,  1, 1.0f,  0.22f, 0.28f,  0.04f, 0.05f,  0.38f, 0.33f,  0.02f, 0.05f),
    BSPEC("m_femur.L", 10, ED_ROLE_LIMB,  2, RT_DFC, 1, 1.2f,  0.38f, 0.33f,  0.02f, 0.05f,  0.60f, 0.46f,  0.00f, 0.04f),
    BSPEC("m_tibia.L", 11, ED_ROLE_FOOT,  2, RT_DFC, 1, 0.8f,  0.60f, 0.46f,  0.00f, 0.04f,  0.74f, 0.00f, -0.02f, 0.03f),
    BSPEC("m_coxa.R",   1, ED_ROLE_LIMB,  2, RT_DF,  2, 1.0f, -0.22f, 0.28f,  0.04f, 0.05f, -0.38f, 0.33f,  0.02f, 0.05f),
    BSPEC("m_femur.R", 13, ED_ROLE_LIMB,  2, RT_DFC, 2, 1.2f, -0.38f, 0.33f,  0.02f, 0.05f, -0.60f, 0.46f,  0.00f, 0.04f),
    BSPEC("m_tibia.R", 14, ED_ROLE_FOOT,  2, RT_DFC, 2, 0.8f, -0.60f, 0.46f,  0.00f, 0.04f, -0.74f, 0.00f, -0.02f, 0.03f),
    BSPEC("h_coxa.L",   1, ED_ROLE_LIMB,  2, RT_DF,  1, 1.1f,  0.22f, 0.28f, -0.14f, 0.05f,  0.36f, 0.34f, -0.26f, 0.05f),
    BSPEC("h_femur.L", 16, ED_ROLE_LIMB,  2, RT_DFC, 1, 1.4f,  0.36f, 0.34f, -0.26f, 0.05f,  0.58f, 0.48f, -0.40f, 0.04f),
    BSPEC("h_tibia.L", 17, ED_ROLE_FOOT,  2, RT_DFC, 1, 0.9f,  0.58f, 0.48f, -0.40f, 0.04f,  0.72f, 0.00f, -0.54f, 0.03f),
    BSPEC("h_coxa.R",   1, ED_ROLE_LIMB,  2, RT_DF,  2, 1.1f, -0.22f, 0.28f, -0.14f, 0.05f, -0.36f, 0.34f, -0.26f, 0.05f),
    BSPEC("h_femur.R", 19, ED_ROLE_LIMB,  2, RT_DFC, 2, 1.4f, -0.36f, 0.34f, -0.26f, 0.05f, -0.58f, 0.48f, -0.40f, 0.04f),
    BSPEC("h_tibia.R", 20, ED_ROLE_FOOT,  2, RT_DFC, 2, 0.9f, -0.58f, 0.48f, -0.40f, 0.04f, -0.72f, 0.00f, -0.54f, 0.03f),
};

/* 5. Floating Archon — 17 bones (6 midline + L/R 3-bone arms + 5 mantle/ribbons) */
static const EdRigTplBoneSpec kArchonBones[] = {
    BSPEC("root",        -1, ED_ROLE_ROOT,  0, 0,      0, 0.5f,  0.00f, 0.00f,  0.00f, 0.04f,  0.00f, 0.14f,  0.00f, 0.03f),
    BSPEC("pelvis",       0, ED_ROLE_SPINE, 0, RT_DF,  0, 8.0f,  0.00f, 1.05f,  0.00f, 0.14f,  0.00f, 1.24f,  0.00f, 0.13f),
    BSPEC("spine",        1, ED_ROLE_SPINE, 0, RT_DFC, 0, 9.0f,  0.00f, 1.24f,  0.00f, 0.13f,  0.00f, 1.50f,  0.00f, 0.15f),
    BSPEC("chest",        2, ED_ROLE_SPINE, 0, RT_DFC, 0, 12.0f, 0.00f, 1.50f,  0.00f, 0.17f,  0.00f, 1.80f,  0.02f, 0.15f),
    BSPEC("head",         3, ED_ROLE_HEAD,  0, RT_DFC, 0, 4.5f,  0.00f, 1.80f,  0.02f, 0.11f,  0.00f, 2.08f,  0.04f, 0.09f),
    BSPEC("halo",         3, ED_ROLE_PROP,  3, RT_DF,  0, 2.0f,  0.00f, 1.92f, -0.16f, 0.22f,  0.00f, 2.32f, -0.16f, 0.22f),
    BSPEC("upper_arm.L",  3, ED_ROLE_LIMB,  1, RT_DF,  1, 2.4f,  0.22f, 1.72f,  0.00f, 0.07f,  0.48f, 1.58f, -0.02f, 0.06f),
    BSPEC("forearm.L",    6, ED_ROLE_LIMB,  1, RT_DFC, 1, 1.6f,  0.48f, 1.58f, -0.02f, 0.05f,  0.70f, 1.48f,  0.08f, 0.04f),
    BSPEC("hand.L",       7, ED_ROLE_LIMB,  1, RT_DFC, 1, 0.7f,  0.70f, 1.48f,  0.08f, 0.04f,  0.84f, 1.44f,  0.14f, 0.03f),
    BSPEC("upper_arm.R",  3, ED_ROLE_LIMB,  1, RT_DF,  2, 2.4f, -0.22f, 1.72f,  0.00f, 0.07f, -0.48f, 1.58f, -0.02f, 0.06f),
    BSPEC("forearm.R",    9, ED_ROLE_LIMB,  1, RT_DFC, 2, 1.6f, -0.48f, 1.58f, -0.02f, 0.05f, -0.70f, 1.48f,  0.08f, 0.04f),
    BSPEC("hand.R",      10, ED_ROLE_LIMB,  1, RT_DFC, 2, 0.7f, -0.70f, 1.48f,  0.08f, 0.04f, -0.84f, 1.44f,  0.14f, 0.03f),
    BSPEC("mantle1",      1, ED_ROLE_TAIL,  3, RT_DF,  0, 2.0f,  0.00f, 1.04f, -0.04f, 0.16f,  0.00f, 0.74f, -0.10f, 0.18f),
    BSPEC("mantle2",     12, ED_ROLE_TAIL,  3, RT_DFC, 0, 1.4f,  0.00f, 0.74f, -0.10f, 0.17f,  0.00f, 0.46f, -0.18f, 0.16f),
    BSPEC("mantle3",     13, ED_ROLE_TAIL,  3, RT_DFC, 0, 0.9f,  0.00f, 0.46f, -0.18f, 0.14f,  0.00f, 0.22f, -0.26f, 0.10f),
    BSPEC("ribbon.L",     3, ED_ROLE_TAIL,  3, RT_DF,  1, 0.8f,  0.26f, 1.66f, -0.10f, 0.08f,  0.42f, 0.88f, -0.24f, 0.07f),
    BSPEC("ribbon.R",     3, ED_ROLE_TAIL,  3, RT_DF,  2, 0.8f, -0.26f, 1.66f, -0.10f, 0.08f, -0.42f, 0.88f, -0.24f, 0.07f),
};

#undef BSPEC

#define RT_ARR_LEN(a) ((uint32_t)(sizeof(a) / sizeof((a)[0])))

ED_SA(RT_ARR_LEN(kBipedBones)   == 21u && RT_ARR_LEN(kBipedBones)   <= ED_MAX_BONES, "Biped <= 28");
ED_SA(RT_ARR_LEN(kQuadBones)    == 22u && RT_ARR_LEN(kQuadBones)    <= ED_MAX_BONES, "Quad <= 28");
ED_SA(RT_ARR_LEN(kWyvernBones)  == 23u && RT_ARR_LEN(kWyvernBones)  <= ED_MAX_BONES, "Wyvern <= 28");
ED_SA(RT_ARR_LEN(kHexapodBones) == 22u && RT_ARR_LEN(kHexapodBones) <= ED_MAX_BONES, "Hexapod <= 28");
ED_SA(RT_ARR_LEN(kArchonBones)  == 17u && RT_ARR_LEN(kArchonBones)  <= ED_MAX_BONES, "Archon <= 28");

static const EdRigTplInfo kTemplates[ED_RIG_TPL_COUNT] = {
    [ED_RIG_TPL_BIPED] = {
        "Biped Warrior", "Biped", "21b · clavicles, A-pose arms, IK legs, cape",
        RT_ARR_LEN(kBipedBones), 5u, ED_PLAN_BIPED, false, true, 0u,
        { 1.56f, 1.85f, 0.44f, 0.0f }, kBipedBones
    },
    [ED_RIG_TPL_QUADRUPED] = {
        "Quadruped Beast", "Quad", "22b · jaw, 3-bone tail, 4x 3-bone legs",
        RT_ARR_LEN(kQuadBones), 5u, ED_PLAN_QUAD, false, false, 0u,
        { 0.50f, 1.04f, 2.00f, 0.0f }, kQuadBones
    },
    [ED_RIG_TPL_WYVERN] = {
        "Winged Wyvern", "Wyvern", "23b · 2-neck, jaw, tail, 4b wings, 2b legs",
        RT_ARR_LEN(kWyvernBones), 6u, ED_PLAN_WINGED, false, false, 0u,
        { 4.20f, 1.66f, 3.10f, 0.0f }, kWyvernBones
    },
    [ED_RIG_TPL_HEXAPOD] = {
        "Hexapod Beetle", "Hexapod", "22b · thorax, abdomen, head, 6x 3b legs",
        RT_ARR_LEN(kHexapodBones), 3u, ED_PLAN_HEXAPOD, false, false, 0u,
        { 1.48f, 0.62f, 1.32f, 0.0f }, kHexapodBones
    },
    [ED_RIG_TPL_ARCHON] = {
        "Floating Archon", "Archon", "17b · halo, 3b arms, 5b mantle & ribbons",
        RT_ARR_LEN(kArchonBones), 4u, ED_PLAN_BIPED, true, true, 0u,
        { 1.68f, 2.32f, 0.52f, 0.0f }, kArchonBones
    },
};

const EdRigTplInfo *ed_rig_tpl_get_info(EdRigTplKind kind) {
    if ((uint32_t)kind >= (uint32_t)ED_RIG_TPL_COUNT) return NULL;
    return &kTemplates[kind];
}

const char *ed_rig_tpl_name(EdRigTplKind kind) {
    const EdRigTplInfo *info = ed_rig_tpl_get_info(kind);
    return info ? info->name : "Unknown";
}

EdRigTplKind ed_rig_tpl_guess_kind(const EdRig *rig) {
    if (!rig || rig->bone_count == 0u) return ED_RIG_TPL_BIPED;
    uint32_t feet = 0u;
    bool has_halo_or_mantle = false;
    for (uint32_t b = 0u; b < rig->bone_count; ++b) {
        if (rig->bones[b].role == ED_ROLE_FOOT) ++feet;
        if (rt_str_has_ci(rig->bones[b].name, "halo") ||
            rt_str_has_ci(rig->bones[b].name, "mantle") ||
            rt_str_has_ci(rig->bones[b].name, "ribbon")) {
            has_halo_or_mantle = true;
        }
    }
    EdBodyPlan plan = ed_proc_detect_body_plan(rig);
    if (plan == ED_PLAN_HEXAPOD) return ED_RIG_TPL_HEXAPOD;
    if (plan == ED_PLAN_WINGED)  return ED_RIG_TPL_WYVERN;
    if (plan == ED_PLAN_QUAD)    return ED_RIG_TPL_QUADRUPED;
    if (feet == 0u && has_halo_or_mantle) return ED_RIG_TPL_ARCHON;
    if (feet == 0u && rig->arch == ED_ARCH_RIFT_ARCHON) return ED_RIG_TPL_ARCHON;
    return ED_RIG_TPL_BIPED;
}

EdRigTplFitOpts ed_rig_tpl_default_fit_opts(void) {
    EdRigTplFitOpts o;
    memset(&o, 0, sizeof(o));
    o.preserve_mesh     = true;
    o.snap_centroids    = true;
    o.snap_feet_ground  = true;
    o.uniform_scale     = false;
    o.run_auto_skin     = true;
    o.auto_detect_ik    = true;
    o.gen_starter_clips = false;
    o.enforce_symmetry  = true;
    o.centroid_blend    = 0.65f;
    o.target_height_m   = 0.0f;
    return o;
}

/* -------------------------------------------------------------------------- */
/* 2. Auto-Fit: AABB Scaling + Cross-Section Centroid Snapping                */
/* -------------------------------------------------------------------------- */

static bool rt_mesh_aabb(const EdLodMesh *m, float mn[4], float mx[4]) {
    if (!m || !m->verts || m->vert_count == 0u) return false;
    mn[0] = mn[1] = mn[2] =  1e30f; mn[3] = 0.0f;
    mx[0] = mx[1] = mx[2] = -1e30f; mx[3] = 0.0f;
    uint32_t valid = 0u;
    for (uint32_t i = 0u; i < m->vert_count; ++i) {
        const float *p = m->verts[i].pos_ao;
        if (!isfinite(p[0]) || !isfinite(p[1]) || !isfinite(p[2])) continue;
        if (p[0] < mn[0]) mn[0] = p[0];
        if (p[1] < mn[1]) mn[1] = p[1];
        if (p[2] < mn[2]) mn[2] = p[2];
        if (p[0] > mx[0]) mx[0] = p[0];
        if (p[1] > mx[1]) mx[1] = p[1];
        if (p[2] > mx[2]) mx[2] = p[2];
        ++valid;
    }
    if (valid < 3u) return false;
    return (mx[0] - mn[0] > 1e-3f) || (mx[1] - mn[1] > 1e-3f) || (mx[2] - mn[2] > 1e-3f);
}

static void rt_snap_midline_pt(const EdLodMesh *m, float p[4], bool upright,
                               float cx, const float ext[4], float blend,
                               bool lock_x_zero) {
    double sx = 0.0, sy = 0.0, sz = 0.0, sw = 0.0;
    const float x_band = fmaxf(0.05f, 0.32f * ext[0]);
    const float slab   = fmaxf(0.03f, 0.07f * (upright ? ext[1] : ext[2]));
    const float max_d  = 0.20f * (upright ? ext[2] : ext[1]);
    for (uint32_t i = 0u; i < m->vert_count; ++i) {
        const float *v = m->verts[i].pos_ao;
        if (!isfinite(v[0]) || !isfinite(v[1]) || !isfinite(v[2])) continue;
        if (fabsf(v[0] - cx) > x_band) continue;
        float da = upright ? fabsf(v[1] - p[1]) : fabsf(v[2] - p[2]);
        if (da > slab) continue;
        float w = 1.0f - (da / slab);
        sx += (double)(v[0] * w);
        sy += (double)(v[1] * w);
        sz += (double)(v[2] * w);
        sw += (double)w;
    }
    if (sw < 3.0) return;
    if (upright) {
        float cz = (float)(sz / sw);
        float dz = rt_clampf((cz - p[2]) * blend, -max_d, max_d);
        p[2] += dz;
    } else {
        float cy = (float)(sy / sw);
        float dy = rt_clampf((cy - p[1]) * blend, -max_d, max_d);
        p[1] += dy;
    }
    if (!lock_x_zero) {
        float cxs = (float)(sx / sw);
        p[0] += rt_clampf((cxs - p[0]) * blend, -0.15f * ext[0], 0.15f * ext[0]);
    } else {
        p[0] = 0.0f;
    }
}

static void rt_snap_side_pt(const EdLodMesh *m, float p[4], int side,
                            bool slice_x, float cx, const float ext[4],
                            float blend) {
    const float max_ext = fmaxf(ext[0], fmaxf(ext[1], ext[2]));
    const float slab    = fmaxf(0.03f, 0.065f * (slice_x ? ext[0] : ext[1]));
    const float rad     = fmaxf(0.06f, 0.20f * max_ext);
    const float rad2    = rad * rad;
    const float max_d   = 0.12f * max_ext;
    double sx = 0.0, sy = 0.0, sz = 0.0, sw = 0.0;
    for (uint32_t i = 0u; i < m->vert_count; ++i) {
        const float *v = m->verts[i].pos_ao;
        if (!isfinite(v[0]) || !isfinite(v[1]) || !isfinite(v[2])) continue;
        if (side == 1 && v[0] < cx + 0.015f * ext[0]) continue;
        if (side == 2 && v[0] > cx - 0.015f * ext[0]) continue;
        float da = slice_x ? fabsf(v[0] - p[0]) : fabsf(v[1] - p[1]);
        if (da > slab) continue;
        float dx = v[0] - p[0], dy = v[1] - p[1], dz = v[2] - p[2];
        float d2 = dx*dx + dy*dy + dz*dz;
        if (d2 > rad2) continue;
        float w = (1.0f - da / slab) * (1.0f - sqrtf(d2) / rad);
        sx += (double)(v[0] * w);
        sy += (double)(v[1] * w);
        sz += (double)(v[2] * w);
        sw += (double)w;
    }
    if (sw < 2.0) return;
    float tx = (float)(sx / sw);
    float ty = (float)(sy / sw);
    float tz = (float)(sz / sw);
    if (slice_x) {
        p[1] += rt_clampf((ty - p[1]) * blend, -max_d, max_d);
        p[2] += rt_clampf((tz - p[2]) * blend, -max_d, max_d);
    } else {
        p[0] += rt_clampf((tx - p[0]) * blend, -max_d, max_d);
        p[2] += rt_clampf((tz - p[2]) * blend, -max_d, max_d);
    }
    if (side == 1 && p[0] < 0.02f * ext[0]) p[0] = 0.02f * ext[0];
    if (side == 2 && p[0] > -0.02f * ext[0]) p[0] = -0.02f * ext[0];
}

static void rt_sanitize_lod_joints(EdRig *rig) {
    if (!rig || !rig->lods || rig->bone_count == 0u) return;
    const uint32_t bc = rig->bone_count;
    for (uint32_t l = 0u; l < BCR_LOD_COUNT; ++l) {
        EdLodMesh *m = &rig->lods[l];
        if (!m->verts) continue;
        for (uint32_t i = 0u; i < m->vert_count; ++i) {
            EdLodVert *v = &m->verts[i];
            uint32_t sum = 0u;
            for (int k = 0; k < 4; ++k) {
                if (v->joints[k] >= bc) v->joints[k] = 0u;
                sum += v->weights[k];
            }
            if (sum != 255u) {
                v->joints[0] = (bc > 1u) ? 1u : 0u;
                v->joints[1] = v->joints[2] = v->joints[3] = 0u;
                v->weights[0] = 255u;
                v->weights[1] = v->weights[2] = v->weights[3] = 0u;
            }
        }
    }
}

bool ed_rig_tpl_autofit(EdRig *rig, EdRigTplKind kind, const EdRigTplFitOpts *opts_in) {
    const EdRigTplInfo *info = ed_rig_tpl_get_info(kind);
    if (!rig || !info) return false;

    EdRigTplFitOpts opts = opts_in ? *opts_in : ed_rig_tpl_default_fit_opts();
    opts.centroid_blend = rt_clampf(opts.centroid_blend, 0.0f, 1.0f);

    if (opts.before_edit) opts.before_edit(opts.user, "Auto-Fit Rig Template");

    /* Compute canonical template AABB over all bones. */
    float tmn[4] = { 1e30f, 1e30f, 1e30f, 0.0f };
    float tmx[4] = { -1e30f, -1e30f, -1e30f, 0.0f };
    for (uint32_t b = 1u; b < info->bone_count; ++b) {
        const EdRigTplBoneSpec *s = &info->bones[b];
        for (int a = 0; a < 3; ++a) {
            if (s->head[a] < tmn[a]) tmn[a] = s->head[a];
            if (s->tail[a] < tmn[a]) tmn[a] = s->tail[a];
            if (s->head[a] > tmx[a]) tmx[a] = s->head[a];
            if (s->tail[a] > tmx[a]) tmx[a] = s->tail[a];
        }
    }
    if (!info->is_floating && tmn[1] > 0.0f) tmn[1] = 0.0f;
    float text[4] = {
        fmaxf(0.1f, tmx[0] - tmn[0]),
        fmaxf(0.1f, tmx[1] - tmn[1]),
        fmaxf(0.1f, tmx[2] - tmn[2]),
        0.0f
    };
    float tcz = 0.5f * (tmn[2] + tmx[2]);

    /* Measure LOD0 mesh AABB if available. */
    const EdLodMesh *lod0 = (rig->lods && opts.preserve_mesh) ? &rig->lods[0] : NULL;
    float mmn[4] = { 0 }, mmx[4] = { 0 };
    bool has_mesh = rt_mesh_aabb(lod0, mmn, mmx);

    float sx = 1.0f, sy = 1.0f, sz = 1.0f;
    float off_x = 0.0f, off_y = 0.0f, off_z = 0.0f;
    float mext[4] = { info->ref_size[0], info->ref_size[1], info->ref_size[2], 0.0f };
    float mcx = 0.0f;

    if (has_mesh) {
        mext[0] = fmaxf(0.05f, mmx[0] - mmn[0]);
        mext[1] = fmaxf(0.05f, mmx[1] - mmn[1]);
        mext[2] = fmaxf(0.05f, mmx[2] - mmn[2]);
        mcx = 0.5f * (mmn[0] + mmx[0]);
        float mcz = 0.5f * (mmn[2] + mmx[2]);
        float sym_w = opts.enforce_symmetry
            ? (2.0f * fmaxf(fabsf(mmn[0]), fabsf(mmx[0])))
            : mext[0];
        if (sym_w < 0.05f) sym_w = mext[0];

        /* Leave a tiny 4% skin margin so joints sit inside the silhouette. */
        sy = (mext[1] * 0.96f) / text[1];
        if (opts.uniform_scale) {
            sx = sy;
            sz = sy;
        } else {
            float raw_sx = (sym_w * 0.94f) / text[0];
            float raw_sz = (mext[2] * 0.94f) / text[2];
            sx = rt_clampf(raw_sx, sy * 0.35f, sy * 2.8f);
            sz = rt_clampf(raw_sz, sy * 0.35f, sy * 2.8f);
        }
        off_x = opts.enforce_symmetry ? 0.0f : mcx;
        off_y = info->is_floating ? (mmn[1] - tmn[1] * sy) : mmn[1];
        off_z = mcz - tcz * sz;
    } else if (isfinite(opts.target_height_m) && opts.target_height_m > 0.05f) {
        float u = opts.target_height_m / info->ref_size[1];
        sx = sy = sz = u;
        mext[0] *= u; mext[1] *= u; mext[2] *= u;
    }
    const float sr = cbrtf(fmaxf(1e-6f, sx * sy * sz));

    /* Populate EdBone array. */
    memset(rig->bones, 0, sizeof(rig->bones));
    rig->bone_count = info->bone_count;
    rig->head_bone  = info->head_bone;
    for (uint32_t b = 0u; b < info->bone_count; ++b) {
        const EdRigTplBoneSpec *s = &info->bones[b];
        EdBone *eb = &rig->bones[b];
        snprintf(eb->name, sizeof(eb->name), "%s", s->name);
        eb->parent       = s->parent;
        eb->mirror       = (int16_t)b;
        eb->pivot_src    = ED_PIV_SIDECAR;
        eb->role         = s->role;
        eb->collection   = s->collection;
        eb->flags        = s->flags;
        eb->roll         = 0.0f;
        eb->falloff_p    = 2.0f;
        eb->weight_scale = 1.0f;
        eb->mass_kg      = fmaxf(0.1f, s->mass_kg * sr * sr * sr);
        eb->rest_rot[0]  = 0.0f;
        eb->rest_rot[1]  = 0.0f;
        eb->rest_rot[2]  = 0.0f;
        eb->rest_rot[3]  = 1.0f; /* identity keeps anisotropic scale shear-free */

        if (b == 0u) {
            /* Clean root strictly at (0, 0, 0). */
            eb->head[0] = 0.0f; eb->head[1] = 0.0f; eb->head[2] = 0.0f;
            eb->head[3] = fmaxf(0.01f, s->head[3] * sr);
            eb->tail[0] = 0.0f; eb->tail[1] = fmaxf(0.04f, s->tail[1] * sy); eb->tail[2] = 0.0f;
            eb->tail[3] = fmaxf(0.01f, s->tail[3] * sr);
        } else {
            eb->head[0] = rt_canon_zero(s->head[0] * sx + off_x);
            eb->head[1] = rt_canon_zero(s->head[1] * sy + off_y);
            eb->head[2] = rt_canon_zero(s->head[2] * sz + off_z);
            eb->head[3] = fmaxf(0.01f, s->head[3] * sr);
            eb->tail[0] = rt_canon_zero(s->tail[0] * sx + off_x);
            eb->tail[1] = rt_canon_zero(s->tail[1] * sy + off_y);
            eb->tail[2] = rt_canon_zero(s->tail[2] * sz + off_z);
            eb->tail[3] = fmaxf(0.01f, s->tail[3] * sr);
        }
    }

    /* Optional LOD0 cross-section centroid snapping. */
    if (has_mesh && opts.snap_centroids && opts.centroid_blend > 1e-4f &&
        lod0->vert_count >= 12u) {
        const float snap_cx = opts.enforce_symmetry ? 0.0f : mcx;
        for (uint32_t b = 1u; b < info->bone_count; ++b) {
            const EdRigTplBoneSpec *s = &info->bones[b];
            EdBone *eb = &rig->bones[b];
            if (s->side == 0u) {
                if (s->role == ED_ROLE_PROP || rt_str_has_ci(s->name, "cape") ||
                    rt_str_has_ci(s->name, "jaw")) {
                    continue;
                }
                rt_snap_midline_pt(lod0, eb->head, info->is_upright, snap_cx,
                                   mext, opts.centroid_blend, opts.enforce_symmetry);
                rt_snap_midline_pt(lod0, eb->tail, info->is_upright, snap_cx,
                                   mext, opts.centroid_blend, opts.enforce_symmetry);
            } else if (s->side == 1u || !opts.enforce_symmetry) {
                bool slice_x = (s->role == ED_ROLE_WING) ||
                               rt_str_has_ci(s->name, "arm") ||
                               rt_str_has_ci(s->name, "clav") ||
                               rt_str_has_ci(s->name, "hand") ||
                               rt_str_has_ci(s->name, "coxa") ||
                               rt_str_has_ci(s->name, "femur");
                rt_snap_side_pt(lod0, eb->head, (int)s->side, slice_x, snap_cx,
                                mext, opts.centroid_blend);
                rt_snap_side_pt(lod0, eb->tail, (int)s->side, slice_x, snap_cx,
                                mext, opts.centroid_blend);
            }
        }
    }

    /* Keep connected chains joined and prevent degenerate zero-length bones. */
    const float min_len = fmaxf(0.015f, 0.02f * fmaxf(mext[0], fmaxf(mext[1], mext[2])));
    for (uint32_t b = 1u; b < info->bone_count; ++b) {
        EdBone *eb = &rig->bones[b];
        if ((eb->flags & ED_BF_CONNECTED) && eb->parent >= 0) {
            const EdBone *pb = &rig->bones[eb->parent];
            eb->head[0] = pb->tail[0];
            eb->head[1] = pb->tail[1];
            eb->head[2] = pb->tail[2];
        }
        if (opts.snap_feet_ground && !info->is_floating && eb->role == ED_ROLE_FOOT) {
            float gnd_y = has_mesh ? mmn[1] : 0.0f;
            eb->tail[1] = gnd_y;
            if (eb->head[1] < gnd_y + min_len * 0.5f) {
                eb->head[1] = gnd_y + min_len * 0.5f;
            }
        }
        float dx = eb->tail[0] - eb->head[0];
        float dy = eb->tail[1] - eb->head[1];
        float dz = eb->tail[2] - eb->head[2];
        float len = sqrtf(dx*dx + dy*dy + dz*dz);
        if (len < min_len) {
            const EdRigTplBoneSpec *s = &info->bones[b];
            float rx = s->tail[0] - s->head[0];
            float ry = s->tail[1] - s->head[1];
            float rz = s->tail[2] - s->head[2];
            float rl = sqrtf(rx*rx + ry*ry + rz*rz);
            if (rl < 1e-5f) { rx = 0.0f; ry = 1.0f; rz = 0.0f; rl = 1.0f; }
            float k = min_len / rl;
            eb->tail[0] = eb->head[0] + rx * k;
            eb->tail[1] = eb->head[1] + ry * k;
            eb->tail[2] = eb->head[2] + rz * k;
        }
    }

    /* Enforce exact .L/.R symmetry and midline X == 0. */
    ed_rig_auto_mirror_pairs(rig);
    if (opts.enforce_symmetry) {
        for (uint32_t b = 0u; b < rig->bone_count; ++b) {
            EdBone *eb = &rig->bones[b];
            int sd = rt_name_side(eb->name);
            if (sd == 0) {
                eb->head[0] = 0.0f;
                eb->tail[0] = 0.0f;
            } else if (sd == 1 && eb->mirror >= 0 && (uint32_t)eb->mirror != b) {
                EdBone *rb = &rig->bones[eb->mirror];
                rb->head[0] = rt_canon_zero(-eb->head[0]);
                rb->head[1] = eb->head[1];
                rb->head[2] = eb->head[2];
                rb->head[3] = eb->head[3];
                rb->tail[0] = rt_canon_zero(-eb->tail[0]);
                rb->tail[1] = eb->tail[1];
                rb->tail[2] = eb->tail[2];
                rb->tail[3] = eb->tail[3];
                rb->roll    = rt_canon_zero(-eb->roll);
            }
        }
    }

    /* Recompute topological order, bind_model, inv_bind, and bind_local. */
    if (!ed_rig_rebuild_topo(rig)) {
        if (opts.after_edit) opts.after_edit(opts.user, true);
        return false;
    }
    ed_rig_recompute_bind(rig);

    /* Update head_local and bounds. */
    const EdBone *hb = &rig->bones[rig->head_bone];
    rig->head_local[0] = 0.5f * (hb->tail[0] - hb->head[0]);
    rig->head_local[1] = 0.5f * (hb->tail[1] - hb->head[1]);
    rig->head_local[2] = 0.5f * (hb->tail[2] - hb->head[2]);
    rig->head_local[3] = fmaxf(0.05f, hb->head[3] * 1.25f);
    if (has_mesh) {
        float rad = 0.5f * sqrtf(mext[0]*mext[0] + mext[2]*mext[2]);
        rig->bounds_min[0] = mmn[0]; rig->bounds_min[1] = mmn[1];
        rig->bounds_min[2] = mmn[2]; rig->bounds_min[3] = fmaxf(0.1f, rad);
        rig->bounds_max[0] = mmx[0]; rig->bounds_max[1] = mmx[1];
        rig->bounds_max[2] = mmx[2]; rig->bounds_max[3] = fmaxf(0.1f, mext[1]);
    } else {
        rig->bounds_min[0] = tmn[0] * sx; rig->bounds_min[1] = 0.0f;
        rig->bounds_min[2] = tmn[2] * sz;
        rig->bounds_min[3] = 0.5f * sqrtf(mext[0]*mext[0] + mext[2]*mext[2]);
        rig->bounds_max[0] = tmx[0] * sx; rig->bounds_max[1] = mext[1];
        rig->bounds_max[2] = tmx[2] * sz; rig->bounds_max[3] = mext[1];
    }
    rig->collection_vis_mask = 0xFFu;

    /* Resize all 4 BCR1 clips cleanly to the new bone_count. */
    static const char *const kClipNames[BCR_CLIP_COUNT] = { "idle", "run", "attack", "hit" };
    static const uint32_t    kClipFrames[BCR_CLIP_COUNT] = { 32u, 24u, 24u, 16u };
    static const uint8_t     kClipLoop[BCR_CLIP_COUNT]   = { 1u, 1u, 0u, 0u };
    for (uint32_t ci = 0u; ci < BCR_CLIP_COUNT; ++ci) {
        if (!rt_reset_clip(&rig->clips[ci], kClipNames[ci], rig->bone_count,
                           kClipFrames[ci], 24.0f, kClipLoop[ci])) {
            if (opts.after_edit) opts.after_edit(opts.user, true);
            return false;
        }
    }

    /* Mesh preservation & optional auto-skin. */
    if (!opts.preserve_mesh) {
        if (rig->lods) {
            for (uint32_t l = 0u; l < BCR_LOD_COUNT; ++l) {
                free(rig->lods[l].verts);
                free(rig->lods[l].indices);
            }
            free(rig->lods);
            rig->lods = NULL;
        }
        if (rig->weld) {
            ed_skin_free_weld(rig->weld);
            rig->weld = NULL;
        }
        free(rig->weights_f32); rig->weights_f32 = NULL;
        free(rig->dropped_w);   rig->dropped_w   = NULL;
    } else if (rig->lods) {
        rt_sanitize_lod_joints(rig);
        if (rig->weld && rig->weights_f32) {
            memset(rig->weights_f32, 0,
                   (size_t)rig->weld->w_count * ED_MAX_BONES * sizeof(float));
        }
        if (rig->weld && rig->dropped_w) {
            memset(rig->dropped_w, 0, (size_t)rig->weld->w_count * sizeof(float));
        }
        if (opts.run_auto_skin) {
            if (opts.auto_skin) {
                opts.auto_skin(rig, opts.auto_skin_user);
            } else if (rig->lods[0].vert_count > 0u) {
                if (!rig->weld) (void)ed_skin_build_weld(rig);
                if (rig->weld) {
                    EdAutoSkinCfg sc;
                    memset(&sc, 0, sizeof(sc));
                    sc.geodesic        = true;
                    sc.soft_visibility = true;
                    sc.smooth_passes   = 2;
                    sc.smooth_lambda   = 0.45f;
                    sc.prune_eps       = ED_WEIGHT_ZERO_EPS;
                    ed_skin_autoskin(rig, &sc);
                    ed_skin_quantize_lod0(rig);
                    ed_skin_transfer_lods(rig);
                }
            }
            rig->mesh_dirty_mask = 0x7u;
        }
    }

    if (opts.auto_detect_ik) {
        (void)ed_ik_auto_detect_chains(rig);
    } else {
        rig->chain_count = 0u;
    }

    if (opts.gen_starter_clips) {
        (void)ed_rig_tpl_gen_starter_set(rig, kind, NULL);
    } else {
        for (uint32_t ci = 0u; ci < BCR_CLIP_COUNT; ++ci) {
            ed_rig_eval_clip(rig, ci);
        }
        rig->clip_dirty_mask = 0xFu;
    }

    if (opts.after_edit) opts.after_edit(opts.user, false);
    return true;
}

/* -------------------------------------------------------------------------- */
/* 3. 1-Click Procedural Clip-Polish Operators                                */
/* -------------------------------------------------------------------------- */

EdTplBreathOpts ed_rig_tpl_default_breath_opts(void) {
    return (EdTplBreathOpts){
        .cycles    = 1u,
        .amp_deg   = 2.4f,
        .scale_amp = 0.025f,
        .asymmetry = 0.12f,
        .phase_rad = 0.0f,
        .bone_mask = 0u,
    };
}

EdTplAnticOpts ed_rig_tpl_default_antic_opts(void) {
    return (EdTplAnticOpts){
        .anticipation  = 0.22f,
        .overshoot     = 0.28f,
        .radius_frames = 2,
        .bone_mask     = 0u,
    };
}

EdTplOverlapOpts ed_rig_tpl_default_overlap_opts(void) {
    return (EdTplOverlapOpts){
        .root_bone     = -1,
        .amp_deg       = 14.0f,
        .phase_lag_rad = 0.65f,
        .lag_frames    = 1.5f,
        .cycles        = 1u,
        .axis          = 0u,
        .pad           = { 0u, 0u, 0u },
    };
}

EdTplHitReactOpts ed_rig_tpl_default_hit_react_opts(void) {
    return (EdTplHitReactOpts){
        .impact_frame  = 1u,
        .impulse_deg   = 24.0f,
        .knockback_m   = 0.0f,
        .freq_hz       = 3.8f,
        .damping       = 0.42f,
        .yaw_twist_deg = 8.0f,
        .bone_mask     = 0u,
    };
}

/* 3a. Add Breathing (loop-exact integer cycles) */
bool ed_rig_tpl_add_breathing(EdRig *rig, uint32_t clip_idx,
                              const EdTplBreathOpts *opts_in,
                              const EdRigTplHooks *hooks) {
    EdClip *c = NULL;
    if (!rt_ensure_clip_keys(rig, clip_idx, &c)) return false;

    EdTplBreathOpts o = opts_in ? *opts_in : ed_rig_tpl_default_breath_opts();
    const uint32_t cycles = (o.cycles == 0u) ? 1u : (o.cycles > 16u ? 16u : o.cycles);
    const float amp_rad   = rt_clampf(o.amp_deg, -25.0f, 25.0f) * RT_DEG2RAD;
    const float s_amp     = rt_clampf(o.scale_amp, -0.2f, 0.2f);
    const float asym      = rt_clampf(o.asymmetry, -0.4f, 0.4f);
    const uint32_t bc     = rig->bone_count;
    const uint32_t nf     = c->frames;
    const float h         = rt_rig_height(rig);

    float rot_w[ED_MAX_BONES] = { 0 };
    float scl_w[ED_MAX_BONES] = { 0 };
    float lift_w[ED_MAX_BONES] = { 0 };
    float ph_off[ED_MAX_BONES] = { 0 };
    bool any = false;

    for (uint32_t b = 0u; b < bc; ++b) {
        if (o.bone_mask != 0u && !(o.bone_mask & (1u << b))) continue;
        const EdBone *eb = &rig->bones[b];
        if (eb->role == ED_ROLE_ROOT) continue;
        const char *nm = eb->name;
        if (rt_str_has_ci(nm, "chest") || rt_str_has_ci(nm, "thorax")) {
            rot_w[b] = -1.0f; scl_w[b] = 1.0f; lift_w[b] = 0.004f * h; ph_off[b] = 0.0f;
        } else if (rt_str_has_ci(nm, "spine")) {
            rot_w[b] = -0.55f; scl_w[b] = 0.55f; lift_w[b] = 0.002f * h; ph_off[b] = -0.25f;
        } else if (rt_str_has_ci(nm, "abdomen")) {
            rot_w[b] = 0.35f; scl_w[b] = 0.7f; ph_off[b] = -0.35f;
        } else if (rt_str_has_ci(nm, "neck")) {
            rot_w[b] = 0.45f; ph_off[b] = -0.45f;
        } else if (eb->role == ED_ROLE_HEAD && !rt_str_has_ci(nm, "jaw")) {
            rot_w[b] = 0.35f; ph_off[b] = -0.65f; /* gentle gaze counter-stabilize */
        } else if (rt_str_has_ci(nm, "clav")) {
            lift_w[b] = 0.005f * h; ph_off[b] = -0.2f;
        } else if (o.bone_mask != 0u) {
            rot_w[b] = -0.6f; scl_w[b] = 0.5f;
        }
        if (rot_w[b] != 0.0f || scl_w[b] != 0.0f || lift_w[b] != 0.0f) any = true;
    }
    if (!any) return false;

    rt_hook_before(hooks, "Add Breathing");
    const float denom = (c->loop || nf == 1u) ? (float)nf : (float)(nf - 1u);
    for (uint32_t f = 0u; f < nf; ++f) {
        float u = (float)f / denom;
        for (uint32_t b = 0u; b < bc; ++b) {
            if (rot_w[b] == 0.0f && scl_w[b] == 0.0f && lift_w[b] == 0.0f) continue;
            EdKeyTrks *k = &c->keys[(size_t)f * bc + b];
            if (k->flags & ED_KF_LOCK) continue;
            float th = RT_TAU * (float)cycles * u + o.phase_rad + ph_off[b];
            float w  = sinf(th + asym * sinf(th));
            if (rot_w[b] != 0.0f) {
                rt_q_apply_euler(k->q, amp_rad * rot_w[b] * w, 0.0f, 0.0f);
            }
            if (scl_w[b] != 0.0f) {
                float ds = s_amp * scl_w[b] * w;
                k->s[0] = fmaxf(0.1f, k->s[0] * (1.0f + ds));
                k->s[1] = fmaxf(0.1f, k->s[1] * (1.0f - 0.25f * ds));
                k->s[2] = fmaxf(0.1f, k->s[2] * (1.0f + ds));
            }
            if (lift_w[b] != 0.0f) {
                k->t[1] += lift_w[b] * w;
            }
            k->flags |= ED_KF_DIRTY;
        }
    }
    c->dirty = 1u;
    rig->clip_dirty_mask |= (1u << clip_idx);
    ed_rig_eval_clip(rig, clip_idx);
    rt_hook_after(hooks, false);
    return true;
}

/* 3b. Add Anticipation & Follow-Through (overshoot/settle kernel) */
bool ed_rig_tpl_add_anticipation(EdRig *rig, uint32_t clip_idx,
                                 const EdTplAnticOpts *opts_in,
                                 const EdRigTplHooks *hooks) {
    EdClip *c = NULL;
    if (!rt_ensure_clip_keys(rig, clip_idx, &c) || c->frames < 3u) return false;

    EdTplAnticOpts o = opts_in ? *opts_in : ed_rig_tpl_default_antic_opts();
    const float ant  = rt_clampf(o.anticipation, 0.0f, 1.0f);
    const float ovs  = rt_clampf(o.overshoot, 0.0f, 1.0f);
    const float setl = 0.35f * ovs;
    const int32_t r  = (o.radius_frames < 1) ? 1 : (o.radius_frames > 8 ? 8 : o.radius_frames);
    const uint32_t bc = rig->bone_count;
    const uint32_t nf = c->frames;
    const bool loop   = (c->loop != 0u);

    if (ant < 1e-4f && ovs < 1e-4f) return false;

    size_t total = (size_t)nf * bc;
    EdKeyTrks *snap = (EdKeyTrks *)malloc(total * sizeof(EdKeyTrks));
    if (!snap) return false;
    memcpy(snap, c->keys, total * sizeof(EdKeyTrks));

    rt_hook_before(hooks, "Add Anticipation & Follow-Through");
    for (uint32_t b = 0u; b < bc; ++b) {
        if (o.bone_mask != 0u) {
            if (!(o.bone_mask & (1u << b))) continue;
        } else if (rig->bones[b].role == ED_ROLE_ROOT) {
            continue;
        }
        for (uint32_t f = 0u; f < nf; ++f) {
            EdKeyTrks *dst = &c->keys[(size_t)f * bc + b];
            if (dst->flags & ED_KF_LOCK) continue;
            float env = 1.0f;
            if (!loop) {
                if (f == 0u || f == nf - 1u) continue;
                if (f == 1u || f == nf - 2u) env = 0.5f;
            }
            uint32_t fp1 = rt_wrap_frame((int32_t)f + r,     nf, loop);
            uint32_t fm1 = rt_wrap_frame((int32_t)f - r,     nf, loop);
            uint32_t fm2 = rt_wrap_frame((int32_t)f - 2 * r, nf, loop);

            const EdKeyTrks *k0  = &snap[(size_t)f   * bc + b];
            const EdKeyTrks *kp1 = &snap[(size_t)fp1 * bc + b];
            const EdKeyTrks *km1 = &snap[(size_t)fm1 * bc + b];
            const EdKeyTrks *km2 = &snap[(size_t)fm2 * bc + b];

            for (int a = 0; a < 3; ++a) {
                float df  = kp1->t[a] - k0->t[a];
                float db1 = k0->t[a]  - km1->t[a];
                float db2 = km1->t[a] - km2->t[a];
                dst->t[a] = k0->t[a] + env * (-ant * df + ovs * db1 - setl * db2);
            }

            float iq0[4], iqm1[4], iqm2[4], rel[4];
            float vf[4], vb1[4], vb2[4], dv[4];
            rt_q_conj(k0->q, iq0);
            rt_q_conj(km1->q, iqm1);
            rt_q_conj(km2->q, iqm2);
            rt_q_mul(iq0,  kp1->q, rel); rt_q_log(rel, vf);
            rt_q_mul(iqm1, k0->q,  rel); rt_q_log(rel, vb1);
            rt_q_mul(iqm2, km1->q, rel); rt_q_log(rel, vb2);

            for (int a = 0; a < 3; ++a) {
                dv[a] = env * (-ant * vf[a] + ovs * vb1[a] - setl * vb2[a]);
            }
            dv[3] = 0.0f;
            float mag = sqrtf(dv[0]*dv[0] + dv[1]*dv[1] + dv[2]*dv[2]);
            if (mag > 0.65f) {
                float s = 0.65f / mag;
                dv[0] *= s; dv[1] *= s; dv[2] *= s;
            }
            float dq[4], nq[4];
            rt_q_exp(dv, dq);
            rt_q_mul(k0->q, dq, nq);
            rt_q_norm(nq);
            if (nq[0]*k0->q[0] + nq[1]*k0->q[1] + nq[2]*k0->q[2] + nq[3]*k0->q[3] < 0.0f) {
                nq[0] = -nq[0]; nq[1] = -nq[1]; nq[2] = -nq[2]; nq[3] = -nq[3];
            }
            memcpy(dst->q, nq, sizeof(nq));
            dst->flags |= ED_KF_DIRTY;
        }
    }
    free(snap);

    c->dirty = 1u;
    rig->clip_dirty_mask |= (1u << clip_idx);
    ed_rig_eval_clip(rig, clip_idx);
    rt_hook_after(hooks, false);
    return true;
}

/* 3c. Add Tail/Cape/Wing Overlap (phase-delayed wave + motion lag) */
static bool rt_is_overlap_bone(const EdBone *eb) {
    if (eb->role == ED_ROLE_TAIL || eb->role == ED_ROLE_WING) return true;
    return rt_str_has_ci(eb->name, "tail") || rt_str_has_ci(eb->name, "cape") ||
           rt_str_has_ci(eb->name, "mantle") || rt_str_has_ci(eb->name, "ribbon");
}

bool ed_rig_tpl_add_overlap(EdRig *rig, uint32_t clip_idx,
                            const EdTplOverlapOpts *opts_in,
                            const EdRigTplHooks *hooks) {
    EdClip *c = NULL;
    if (!rt_ensure_clip_keys(rig, clip_idx, &c)) return false;

    EdTplOverlapOpts o = opts_in ? *opts_in : ed_rig_tpl_default_overlap_opts();
    const uint32_t bc = rig->bone_count;
    const uint32_t nf = c->frames;
    const bool loop   = (c->loop != 0u);
    const uint32_t cycles = (o.cycles == 0u) ? 1u : (o.cycles > 16u ? 16u : o.cycles);
    const float amp_rad   = rt_clampf(o.amp_deg, -45.0f, 45.0f) * RT_DEG2RAD;
    const float lag_f     = rt_clampf(o.lag_frames, 0.0f, 6.0f);

    int32_t depth[ED_MAX_BONES];
    for (uint32_t b = 0u; b < bc; ++b) depth[b] = -1;

    if (o.root_bone >= 0 && (uint32_t)o.root_bone < bc) {
        uint8_t q[ED_MAX_BONES];
        uint32_t qh = 0u, qt = 0u;
        depth[o.root_bone] = 0;
        q[qt++] = (uint8_t)o.root_bone;
        while (qh < qt) {
            uint8_t cur = q[qh++];
            for (uint32_t b = 0u; b < bc; ++b) {
                if (depth[b] < 0 && rig->bones[b].parent == (int16_t)cur) {
                    depth[b] = depth[cur] + 1;
                    q[qt++] = (uint8_t)b;
                }
            }
        }
    } else {
        /* Auto-detect all tail/cape/mantle/ribbon/wing chains in topo order. */
        for (uint32_t b = 0u; b < bc; ++b) {
            if (!rt_is_overlap_bone(&rig->bones[b])) continue;
            int16_t p = rig->bones[b].parent;
            if (p < 0 || !rt_is_overlap_bone(&rig->bones[p])) depth[b] = 0;
        }
        bool progressed = true;
        while (progressed) {
            progressed = false;
            for (uint32_t b = 0u; b < bc; ++b) {
                if (depth[b] >= 0 || !rt_is_overlap_bone(&rig->bones[b])) continue;
                int16_t p = rig->bones[b].parent;
                if (p >= 0 && depth[p] >= 0) {
                    depth[b] = depth[p] + 1;
                    progressed = true;
                }
            }
        }
    }

    int32_t max_d = -1;
    for (uint32_t b = 0u; b < bc; ++b) {
        if (depth[b] > max_d) max_d = depth[b];
    }
    if (max_d < 0) return false;

    size_t total = (size_t)nf * bc;
    EdKeyTrks *snap = (EdKeyTrks *)malloc(total * sizeof(EdKeyTrks));
    if (!snap) return false;
    memcpy(snap, c->keys, total * sizeof(EdKeyTrks));

    rt_hook_before(hooks, "Add Chain Overlap");
    const float denom = (loop || nf == 1u) ? (float)nf : (float)(nf - 1u);
    for (uint32_t b = 0u; b < bc; ++b) {
        if (depth[b] < 0) continue;
        const EdBone *eb = &rig->bones[b];
        const float d = (float)depth[b];
        const float gain = (max_d == 0) ? 0.85f : (0.50f + 0.50f * (d / (float)max_d));
        const int sd = rt_name_side(eb->name);
        const float side_sgn = (sd == 2) ? -1.0f : 1.0f;

        uint8_t ax = o.axis;
        if (ax == 0u) {
            if (eb->role == ED_ROLE_WING) ax = 3u; /* Z flap roll */
            else if (rt_str_has_ci(eb->name, "cape") || rt_str_has_ci(eb->name, "mantle")) ax = 1u;
            else ax = 2u; /* Y lateral sway for tails/ribbons */
        }

        for (uint32_t f = 0u; f < nf; ++f) {
            EdKeyTrks *dst = &c->keys[(size_t)f * bc + b];
            if (dst->flags & ED_KF_LOCK) continue;

            if (lag_f > 1e-3f && depth[b] > 0 && nf > 1u) {
                float sf = (float)f - d * lag_f;
                int32_t f0 = (int32_t)floorf(sf);
                float frac = sf - (float)f0;
                uint32_t i0 = rt_wrap_frame(f0, nf, loop);
                uint32_t i1 = rt_wrap_frame(f0 + 1, nf, loop);
                rt_q_slerp(snap[(size_t)i0 * bc + b].q,
                           snap[(size_t)i1 * bc + b].q, frac, dst->q);
            }

            float u = (float)f / denom;
            float env = loop ? 1.0f : sinf(RT_PI * u);
            float ph  = RT_TAU * (float)cycles * u - d * o.phase_lag_rad;
            float w1  = amp_rad * gain * env * sinf(ph);
            float w2  = 0.28f * amp_rad * gain * env * sinf(ph - 0.8f);

            float rx = 0.0f, ry = 0.0f, rz = 0.0f;
            if (ax == 1u)      { rx = w1; ry = w2 * side_sgn; }
            else if (ax == 2u) { ry = w1 * side_sgn; rx = w2; }
            else               { rz = w1 * side_sgn; rx = w2; }
            rt_q_apply_euler(dst->q, rx, ry, rz);
            dst->flags |= ED_KF_DIRTY;
        }
    }
    free(snap);

    c->dirty = 1u;
    rig->clip_dirty_mask |= (1u << clip_idx);
    ed_rig_eval_clip(rig, clip_idx);
    rt_hook_after(hooks, false);
    return true;
}

/* 3d. Add Heavy Hit-React (snappy damped-spring recoil impulse) */
bool ed_rig_tpl_add_hit_react(EdRig *rig, uint32_t clip_idx,
                              const EdTplHitReactOpts *opts_in,
                              const EdRigTplHooks *hooks) {
    EdClip *c = NULL;
    if (!rt_ensure_clip_keys(rig, clip_idx, &c) || c->frames < 2u) return false;

    EdTplHitReactOpts o = opts_in ? *opts_in : ed_rig_tpl_default_hit_react_opts();
    const uint32_t bc   = rig->bone_count;
    const uint32_t nf   = c->frames;
    const uint32_t f_imp = (o.impact_frame >= nf - 1u) ? 0u : o.impact_frame;
    const float imp_rad = rt_clampf(o.impulse_deg, -60.0f, 60.0f) * RT_DEG2RAD;
    const float yaw_rad = rt_clampf(o.yaw_twist_deg, -45.0f, 45.0f) * RT_DEG2RAD;
    const float h       = rt_rig_height(rig);
    const float kb_m    = (o.knockback_m > 0.0f) ? o.knockback_m : (0.06f * h);
    const float freq    = rt_clampf(o.freq_hz, 0.5f, 12.0f);
    const float zeta    = rt_clampf(o.damping, 0.08f, 0.95f);
    const float w0      = RT_TAU * freq;
    const float wd      = w0 * sqrtf(fmaxf(1e-4f, 1.0f - zeta * zeta));
    const float t_peak  = atan2f(wd, zeta * w0) / wd;
    const float peak    = fmaxf(0.1f, expf(-zeta * w0 * t_peak) * sinf(wd * t_peak));

    rt_hook_before(hooks, "Add Heavy Hit-React");
    const uint32_t span = nf - 1u - f_imp;
    for (uint32_t b = 0u; b < bc; ++b) {
        if (o.bone_mask != 0u && !(o.bone_mask & (1u << b))) continue;
        const EdBone *eb = &rig->bones[b];
        if (eb->role == ED_ROLE_ROOT) continue;
        const char *nm = eb->name;
        const int sd = rt_name_side(nm);
        const float sgn = (sd == 2) ? -1.0f : 1.0f;

        float pw = 0.0f, yw = 0.0f, rw = 0.0f, delay_s = 0.0f;
        bool is_pelvis = rt_str_has_ci(nm, "pelvis") || rt_str_has_ci(nm, "thorax");
        if (is_pelvis) {
            pw = -0.35f; yw = 0.45f;
        } else if (rt_str_has_ci(nm, "spine")) {
            pw = -0.55f; yw = 0.65f; delay_s = 0.015f;
        } else if (rt_str_has_ci(nm, "chest")) {
            pw = -0.75f; yw = 0.85f; delay_s = 0.025f;
        } else if (rt_str_has_ci(nm, "neck")) {
            pw = -0.50f; yw = -0.35f; delay_s = 0.04f;
        } else if (rt_str_has_ci(nm, "jaw")) {
            pw = 0.65f; delay_s = 0.045f; /* snap jaw open */
        } else if (eb->role == ED_ROLE_HEAD) {
            pw = -0.60f; yw = -0.50f; delay_s = 0.05f;
        } else if (eb->role == ED_ROLE_WING) {
            rw = 0.55f * sgn; pw = -0.25f; delay_s = 0.045f;
        } else if (rt_str_has_ci(nm, "upper_arm")) {
            rw = 0.45f * sgn; pw = -0.45f; delay_s = 0.035f;
        } else if (eb->role == ED_ROLE_TAIL) {
            pw = 0.35f; yw = 0.35f; delay_s = 0.06f;
        } else if (o.bone_mask != 0u) {
            pw = -0.5f;
        } else {
            continue;
        }

        for (uint32_t f = f_imp; f < nf; ++f) {
            EdKeyTrks *k = &c->keys[(size_t)f * bc + b];
            if (k->flags & ED_KF_LOCK) continue;
            float t = ((float)(f - f_imp) / c->fps) - delay_s;
            if (t <= 0.0f) continue;
            float g = (expf(-zeta * w0 * t) * sinf(wd * t)) / peak;
            float rem = (span > 0u) ? ((float)(nf - 1u - f) / (float)span) : 0.0f;
            float fade = rt_smooth01(rem / 0.25f);
            g *= fade;
            if (is_pelvis) {
                k->t[2] -= kb_m * g;
                k->t[1] -= 0.25f * kb_m * fmaxf(0.0f, g);
            }
            rt_q_apply_euler(k->q, imp_rad * pw * g, yaw_rad * yw * g, imp_rad * rw * g);
            k->flags |= ED_KF_DIRTY;
        }
    }
    c->dirty = 1u;
    rig->clip_dirty_mask |= (1u << clip_idx);
    ed_rig_eval_clip(rig, clip_idx);
    rt_hook_after(hooks, false);
    return true;
}

/* 3e. Generate Full 4-Clip Starter Set (idle, run, attack, hit) */
bool ed_rig_tpl_gen_starter_set(EdRig *rig, EdRigTplKind kind,
                                const EdRigTplHooks *hooks) {
    if (!rig || rig->bone_count == 0u || rig->bone_count > ED_MAX_BONES) return false;
    if ((uint32_t)kind >= (uint32_t)ED_RIG_TPL_COUNT) {
        kind = ed_rig_tpl_guess_kind(rig);
    }
    const uint32_t bc = rig->bone_count;
    const float h = rt_rig_height(rig);

    rt_hook_before(hooks, "Generate 4-Clip Starter Set");

    /* --- Clip 0: IDLE (32f, 24fps, loop) --- */
    {
        const uint32_t nf = 32u;
        EdClip *c = &rig->clips[ED_RIG_CLIP_IDLE];
        if (!rt_reset_clip(c, "idle", bc, nf, 24.0f, 1u)) {
            rt_hook_after(hooks, true);
            return false;
        }
        for (uint32_t f = 0u; f < nf; ++f) {
            float u = (float)f / (float)nf;
            float s1 = sinf(RT_TAU * u);
            float c1 = cosf(RT_TAU * u);
            bool sp = (f % 8u) == 0u;
            for (uint32_t b = 0u; b < bc; ++b) {
                const EdBone *eb = &rig->bones[b];
                const char *nm = eb->name;
                EdKeyTrks *k = &c->keys[(size_t)f * bc + b];
                float sgn = (rt_name_side(nm) == 2) ? -1.0f : 1.0f;
                if (rt_str_has_ci(nm, "pelvis") || rt_str_has_ci(nm, "thorax")) {
                    k->t[1] = (kind == ED_RIG_TPL_ARCHON ? 0.045f : 0.008f) * h * s1;
                    if (kind == ED_RIG_TPL_ARCHON) rt_q_apply_euler(k->q, 0.03f * c1, 0.04f * s1, 0.0f);
                } else if (rt_str_has_ci(nm, "halo")) {
                    rt_q_apply_euler(k->q, 0.0f, 0.0f, 0.18f * s1);
                    k->t[1] = 0.015f * h * c1;
                } else if (rt_str_has_ci(nm, "upper_arm")) {
                    rt_q_apply_euler(k->q, 0.03f * s1, 0.0f, (0.04f * s1) * sgn);
                }
                if (sp) k->flags |= ED_KF_SPARSE;
            }
        }
        EdTplBreathOpts bo = ed_rig_tpl_default_breath_opts();
        bo.cycles = 1u;
        bo.amp_deg = (kind == ED_RIG_TPL_HEXAPOD) ? 1.6f : 2.8f;
        (void)ed_rig_tpl_add_breathing(rig, ED_RIG_CLIP_IDLE, &bo, NULL);
        EdTplOverlapOpts oo = ed_rig_tpl_default_overlap_opts();
        oo.amp_deg = (kind == ED_RIG_TPL_WYVERN) ? 10.0f : 7.5f;
        oo.lag_frames = 0.0f;
        (void)ed_rig_tpl_add_overlap(rig, ED_RIG_CLIP_IDLE, &oo, NULL);
    }

    /* --- Clip 1: RUN (24f, 24fps, loop) --- */
    {
        const uint32_t nf = 24u;
        EdClip *c = &rig->clips[ED_RIG_CLIP_RUN];
        if (!rt_reset_clip(c, "run", bc, nf, 24.0f, 1u)) {
            rt_hook_after(hooks, true);
            return false;
        }
        c->treadmill_vel[2] = h * ((kind == ED_RIG_TPL_WYVERN) ? 2.8f : 2.1f);
        for (uint32_t f = 0u; f < nf; ++f) {
            float u = (float)f / (float)nf;
            bool sp = (f % 4u) == 0u;
            for (uint32_t b = 0u; b < bc; ++b) {
                const EdBone *eb = &rig->bones[b];
                const char *nm = eb->name;
                EdKeyTrks *k = &c->keys[(size_t)f * bc + b];
                int sd = rt_name_side(nm);
                float sgn = (sd == 2) ? -1.0f : 1.0f;
                float leg_ph = (sd == 2) ? 0.5f : 0.0f;
                if (kind == ED_RIG_TPL_QUADRUPED && rt_str_has_ci(nm, "h_")) {
                    leg_ph += 0.5f; /* diagonal trot */
                } else if (kind == ED_RIG_TPL_HEXAPOD && rt_str_has_ci(nm, "m_")) {
                    leg_ph += 0.5f; /* alternating tripod (FL,MR,HL) vs (FR,ML,HR) */
                }
                float w = sinf(RT_TAU * (u + leg_ph));
                float lift = fmaxf(0.0f, cosf(RT_TAU * (u + leg_ph)));

                if (rt_str_has_ci(nm, "pelvis") || rt_str_has_ci(nm, "thorax")) {
                    if (kind == ED_RIG_TPL_WYVERN || kind == ED_RIG_TPL_ARCHON) {
                        k->t[1] = 0.06f * h * sinf(RT_TAU * u - 0.5f);
                        rt_q_apply_euler(k->q, (kind == ED_RIG_TPL_ARCHON ? 0.22f : 0.10f) +
                                              0.06f * cosf(RT_TAU * u), 0.0f, 0.0f);
                    } else {
                        k->t[1] = 0.032f * h * fabsf(sinf(RT_TAU * u));
                        rt_q_apply_euler(k->q, 0.10f, 0.07f * sinf(RT_TAU * u),
                                         0.04f * cosf(RT_TAU * u));
                    }
                } else if (rt_str_has_ci(nm, "spine") || rt_str_has_ci(nm, "chest")) {
                    rt_q_apply_euler(k->q, 0.06f * sinf(RT_TAU * 2.0f * u),
                                     -0.06f * sinf(RT_TAU * u), 0.0f);
                } else if (eb->role == ED_ROLE_HEAD && !rt_str_has_ci(nm, "jaw")) {
                    rt_q_apply_euler(k->q, -0.06f, 0.0f, 0.0f);
                } else if (eb->role == ED_ROLE_WING) {
                    float seg = rt_str_has_ci(nm, "4") ? 3.0f : (rt_str_has_ci(nm, "3") ? 2.0f
                              : (rt_str_has_ci(nm, "2") ? 1.0f : 0.0f));
                    float flap = (0.48f - 0.06f * seg) * sinf(RT_TAU * u - 0.45f * seg);
                    rt_q_apply_euler(k->q, 0.10f * cosf(RT_TAU * u - 0.45f * seg), 0.0f, flap * sgn);
                } else if (rt_str_has_ci(nm, "coxa")) {
                    rt_q_apply_euler(k->q, 0.0f, 0.34f * w * sgn, 0.10f * lift * sgn);
                } else if (rt_str_has_ci(nm, "femur")) {
                    rt_q_apply_euler(k->q, 0.0f, 0.0f, 0.28f * lift * sgn);
                } else if (rt_str_has_ci(nm, "tibia")) {
                    rt_q_apply_euler(k->q, 0.0f, 0.0f, -0.22f * lift * sgn);
                } else if (rt_str_has_ci(nm, "thigh") || rt_str_has_ci(nm, "f_upper")) {
                    float amp = (kind == ED_RIG_TPL_WYVERN) ? 0.18f : 0.52f;
                    rt_q_apply_euler(k->q, -amp * w, 0.0f, 0.0f);
                } else if (rt_str_has_ci(nm, "shin") || rt_str_has_ci(nm, "f_lower")) {
                    rt_q_apply_euler(k->q, 0.55f * lift, 0.0f, 0.0f);
                } else if (rt_str_has_ci(nm, "upper_arm")) {
                    if (kind == ED_RIG_TPL_ARCHON) {
                        rt_q_apply_euler(k->q, 0.28f + 0.06f * sinf(RT_TAU * u), 0.0f, 0.12f * sgn);
                    } else {
                        rt_q_apply_euler(k->q, 0.44f * w, 0.0f, 0.0f);
                    }
                } else if (rt_str_has_ci(nm, "forearm")) {
                    rt_q_apply_euler(k->q, -0.45f - 0.18f * lift, 0.0f, 0.0f);
                } else if (rt_str_has_ci(nm, "halo")) {
                    rt_q_apply_euler(k->q, 0.0f, 0.0f, RT_TAU * u);
                } else if (eb->role == ED_ROLE_TAIL) {
                    float trail = (kind == ED_RIG_TPL_ARCHON || rt_str_has_ci(nm, "cape")) ? 0.28f : 0.0f;
                    rt_q_apply_euler(k->q, trail + 0.12f * sinf(RT_TAU * u - 0.6f),
                                     0.16f * sinf(RT_TAU * u - 0.4f) * sgn, 0.0f);
                }
                if (sp) k->flags |= ED_KF_SPARSE;
            }
        }
        ed_rig_eval_clip(rig, ED_RIG_CLIP_RUN);
    }

    /* --- Clip 2: ATTACK (24f, 24fps, one-shot: windup -> strike -> recover) --- */
    {
        const uint32_t nf = 24u;
        EdClip *c = &rig->clips[ED_RIG_CLIP_ATTACK];
        if (!rt_reset_clip(c, "attack", bc, nf, 24.0f, 0u)) {
            rt_hook_after(hooks, true);
            return false;
        }
        for (uint32_t f = 0u; f < nf; ++f) {
            float u = (float)f / (float)(nf - 1u);
            /* Envelope: 0 -> -1 (windup @ 0.30) -> +1.15 (strike @ 0.50) -> 0 (recover) */
            float atk;
            if (u < 0.30f) {
                atk = -rt_smooth01(u / 0.30f);
            } else if (u < 0.50f) {
                atk = rt_lerpf(-1.0f, 1.15f, rt_smooth01((u - 0.30f) / 0.20f));
            } else {
                atk = rt_lerpf(1.15f, 0.0f, rt_smooth01((u - 0.50f) / 0.50f));
            }
            float jaw_open = (u > 0.18f && u < 0.62f)
                ? sinf(RT_PI * (u - 0.18f) / 0.44f) : 0.0f;
            bool sp = (f == 0u || f == 7u || f == 12u || f == 18u || f == nf - 1u);
            for (uint32_t b = 0u; b < bc; ++b) {
                const EdBone *eb = &rig->bones[b];
                const char *nm = eb->name;
                EdKeyTrks *k = &c->keys[(size_t)f * bc + b];
                float sgn = (rt_name_side(nm) == 2) ? -1.0f : 1.0f;
                if (rt_str_has_ci(nm, "pelvis") || rt_str_has_ci(nm, "thorax")) {
                    k->t[2] = 0.09f * h * atk;
                    k->t[1] = -0.025f * h * fmaxf(0.0f, atk);
                    rt_q_apply_euler(k->q, 0.18f * atk, 0.14f * atk, 0.0f);
                } else if (rt_str_has_ci(nm, "spine") || rt_str_has_ci(nm, "chest")) {
                    rt_q_apply_euler(k->q, 0.22f * atk, 0.24f * atk, 0.0f);
                } else if (rt_str_has_ci(nm, "neck")) {
                    rt_q_apply_euler(k->q, 0.20f * atk, -0.10f * atk, 0.0f);
                } else if (rt_str_has_ci(nm, "jaw")) {
                    rt_q_apply_euler(k->q, 0.52f * jaw_open, 0.0f, 0.0f);
                } else if (eb->role == ED_ROLE_HEAD) {
                    rt_q_apply_euler(k->q, 0.18f * atk, 0.0f, 0.0f);
                } else if (rt_str_has_ci(nm, "upper_arm")) {
                    float w_arm = (rt_name_side(nm) == 2) ? 1.0f : 0.45f;
                    rt_q_apply_euler(k->q, -0.85f * atk * w_arm, 0.0f, -0.25f * atk * sgn);
                } else if (rt_str_has_ci(nm, "forearm")) {
                    rt_q_apply_euler(k->q, -0.40f * fmaxf(0.0f, -atk), 0.0f, 0.0f);
                } else if (eb->role == ED_ROLE_WING) {
                    rt_q_apply_euler(k->q, 0.22f * atk, 0.0f, -0.42f * atk * sgn);
                } else if (eb->role == ED_ROLE_TAIL) {
                    rt_q_apply_euler(k->q, -0.22f * atk, -0.18f * atk, 0.0f);
                }
                if (sp) k->flags |= ED_KF_SPARSE;
            }
        }
        ed_rig_eval_clip(rig, ED_RIG_CLIP_ATTACK);
    }

    /* --- Clip 3: HIT (16f, 24fps, one-shot damped-spring recoil) --- */
    {
        EdClip *c = &rig->clips[ED_RIG_CLIP_HIT];
        if (!rt_reset_clip(c, "hit", bc, 16u, 24.0f, 0u)) {
            rt_hook_after(hooks, true);
            return false;
        }
        EdTplHitReactOpts ho = ed_rig_tpl_default_hit_react_opts();
        ho.impact_frame = 1u;
        ho.impulse_deg  = 26.0f;
        (void)ed_rig_tpl_add_hit_react(rig, ED_RIG_CLIP_HIT, &ho, NULL);
    }

    rig->clip_dirty_mask = 0xFu;
    rt_hook_after(hooks, false);
    return true;
}

/* 3f. Mirror L -> R Skeleton */
uint32_t ed_rig_tpl_mirror_skeleton_lr(EdRig *rig, bool snap_midline_x,
                                       bool preserve_deform,
                                       const EdRigTplHooks *hooks) {
    if (!rig || rig->bone_count == 0u || rig->bone_count > ED_MAX_BONES) return 0u;

    /* Dry-check whether any bone can be mirrored or snapped. */
    uint32_t pending_r = 0u, pending_m = 0u;
    for (uint32_t b = 0u; b < rig->bone_count; ++b) {
        const EdBone *eb = &rig->bones[b];
        int sd = rt_name_side(eb->name);
        if (sd == 1) {
            char rname[32];
            if (!rt_left_to_right_name(eb->name, rname)) continue;
            int ri = rt_find_bone(rig, rname);
            if (ri >= 0 && (uint32_t)ri != b && !(rig->bones[ri].flags & ED_BF_LOCKED)) {
                ++pending_r;
            }
        } else if (sd == 0 && snap_midline_x && !(eb->flags & ED_BF_LOCKED)) {
            if (eb->head[0] != 0.0f || eb->tail[0] != 0.0f) ++pending_m;
        }
    }
    if (pending_r == 0u && pending_m == 0u) return 0u;

    rt_hook_before(hooks, "Mirror L->R Skeleton");
    uint32_t updated = 0u;
    for (uint32_t b = 0u; b < rig->bone_count; ++b) {
        const EdBone src = rig->bones[b];
        int sd = rt_name_side(src.name);
        if (sd == 1) {
            char rname[32];
            if (!rt_left_to_right_name(src.name, rname)) continue;
            int ri = rt_find_bone(rig, rname);
            if (ri < 0 || (uint32_t)ri == b) continue;
            if (rig->bones[ri].flags & ED_BF_LOCKED) continue;

            float mh[4] = { rt_canon_zero(-src.head[0]), src.head[1], src.head[2], src.head[3] };
            float mt[4] = { rt_canon_zero(-src.tail[0]), src.tail[1], src.tail[2], src.tail[3] };
            float mr    = rt_canon_zero(-src.roll);
            if (preserve_deform) {
                ed_rig_edit_bind_bone(rig, (uint32_t)ri, mh, mt, mr, true);
            }
            EdBone *dst = &rig->bones[ri];
            memcpy(dst->head, mh, sizeof(mh));
            memcpy(dst->tail, mt, sizeof(mt));
            dst->roll         = mr;
            dst->rest_rot[0]  =  src.rest_rot[0];
            dst->rest_rot[1]  = rt_canon_zero(-src.rest_rot[1]);
            dst->rest_rot[2]  = rt_canon_zero(-src.rest_rot[2]);
            dst->rest_rot[3]  =  src.rest_rot[3];
            rt_q_norm(dst->rest_rot);
            dst->falloff_p    = src.falloff_p;
            dst->weight_scale = src.weight_scale;
            dst->mass_kg      = src.mass_kg;
            dst->role         = src.role;
            dst->collection   = src.collection;
            dst->flags        = (uint8_t)((src.flags & ~ED_BF_LOCKED) | (dst->flags & ED_BF_LOCKED));
            ++updated;
        } else if (sd == 0 && snap_midline_x && !(src.flags & ED_BF_LOCKED)) {
            if (src.head[0] != 0.0f || src.tail[0] != 0.0f) {
                float mh[4] = { 0.0f, src.head[1], src.head[2], src.head[3] };
                float mt[4] = { 0.0f, src.tail[1], src.tail[2], src.tail[3] };
                if (preserve_deform) {
                    ed_rig_edit_bind_bone(rig, b, mh, mt, src.roll, true);
                } else {
                    rig->bones[b].head[0] = 0.0f;
                    rig->bones[b].tail[0] = 0.0f;
                }
            }
        }
    }

    ed_rig_auto_mirror_pairs(rig);
    ed_rig_recompute_bind(rig);
    for (uint32_t ci = 0u; ci < BCR_CLIP_COUNT; ++ci) {
        if (rig->clips[ci].keys && rig->clips[ci].frames > 0u) {
            rig->clips[ci].dirty = 1u;
            ed_rig_eval_clip(rig, ci);
        }
    }
    rig->clip_dirty_mask = 0xFu;
    rt_hook_after(hooks, false);
    return updated;
}

/* -------------------------------------------------------------------------- */
/* 4. 1-Click glTF 2.0 `.glb` Export Helper (NSTask)                          */
/* -------------------------------------------------------------------------- */

bool ed_rig_tpl_export_glb(const char *tools_dir,
                           const char *cjson_path,
                           const char *out_glb_path,
                           bool show_toast,
                           char *out_msg, size_t out_msg_cap) {
    if (!cjson_path || !cjson_path[0] || !out_glb_path || !out_glb_path[0]) {
        rt_set_msg(out_msg, out_msg_cap, "Missing .cjson or output .glb path");
        if (show_toast) ed_ui_toast(ED_TOAST_ERR, "Export .glb: missing path");
        return false;
    }
    const char *tdir = (tools_dir && tools_dir[0]) ? tools_dir : "tools";

    @autoreleasepool {
        NSString *nsTools = [NSString stringWithUTF8String:tdir];
        NSString *nsCjson = [NSString stringWithUTF8String:cjson_path];
        NSString *nsOut   = [NSString stringWithUTF8String:out_glb_path];
        if (!nsTools || !nsCjson || !nsOut) {
            rt_set_msg(out_msg, out_msg_cap, "Invalid UTF-8 path");
            if (show_toast) ed_ui_toast(ED_TOAST_ERR, "Export .glb: invalid UTF-8 path");
            return false;
        }
        NSString *script = [nsTools stringByAppendingPathComponent:@"export_glb.py"];
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:script]) {
            rt_set_msg(out_msg, out_msg_cap, "Missing %s", script.UTF8String);
            if (show_toast) ed_ui_toast(ED_TOAST_ERR, "Missing %s", script.UTF8String);
            return false;
        }
        if (![fm fileExistsAtPath:nsCjson]) {
            rt_set_msg(out_msg, out_msg_cap, "Missing input %s", nsCjson.UTF8String);
            if (show_toast) ed_ui_toast(ED_TOAST_ERR, "Missing %s", nsCjson.lastPathComponent.UTF8String);
            return false;
        }
        NSString *parentDir = [nsOut stringByDeletingLastPathComponent];
        if (parentDir.length > 0u) {
            [fm createDirectoryAtPath:parentDir withIntermediateDirectories:YES
                           attributes:nil error:nil];
        }

        NSTask *task = [[NSTask alloc] init];
        task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/env"];
        task.arguments = @[ @"python3", script, nsCjson, @"--out", nsOut, @"--validate" ];

        NSPipe *pipe = [NSPipe pipe];
        task.standardOutput = pipe;
        task.standardError  = pipe;

        NSError *launchErr = nil;
        if (![task launchAndReturnError:&launchErr]) {
            const char *why = launchErr.localizedDescription.UTF8String ?: "launch failed";
            rt_set_msg(out_msg, out_msg_cap, "Export launch failed: %s", why);
            if (show_toast) ed_ui_toast(ED_TOAST_ERR, "Export .glb failed: %s", why);
            return false;
        }

        /* Drain merged stdout/stderr before waitUntilExit to avoid pipe deadlock. */
        NSData *data = [pipe.fileHandleForReading readDataToEndOfFile];
        [task waitUntilExit];
        int code = task.terminationStatus;

        NSString *raw = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"";
        NSString *trimmed = [raw stringByTrimmingCharactersInSet:
                             [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        NSArray<NSString *> *lines = [trimmed componentsSeparatedByCharactersInSet:
                                      [NSCharacterSet newlineCharacterSet]];
        NSString *tail = (lines.count > 0u) ? lines.lastObject : @"";

        if (code == 0) {
            NSString *base = nsOut.lastPathComponent;
            rt_set_msg(out_msg, out_msg_cap, "Exported & validated %s", base.UTF8String);
            if (show_toast) {
                ed_ui_toast(ED_TOAST_OK, "Exported %s (validated)", base.UTF8String);
            }
            return true;
        }
        const char *detail = (tail.length > 0u) ? tail.UTF8String : "non-zero exit";
        rt_set_msg(out_msg, out_msg_cap, "export_glb.py (%d): %.110s", code, detail);
        if (show_toast) {
            ed_ui_toast(ED_TOAST_ERR, "Export .glb failed (%d): %.90s", code, detail);
        }
        return false;
    }
}

/* -------------------------------------------------------------------------- */
/* 5. Compact Embeddable `ed_ui` Panel                                        */
/* -------------------------------------------------------------------------- */

void ed_rig_tpl_state_init(EdRigTplState *st) {
    if (!st) return;
    memset(st, 0, sizeof(*st));
    st->sel_kind               = (int32_t)ED_RIG_TPL_BIPED;
    st->active_tab             = 0;
    st->preserve_mesh          = true;
    st->snap_centroids         = true;
    st->snap_feet_ground       = true;
    st->uniform_scale          = false;
    st->run_auto_skin          = true;
    st->gen_starter_on_fit     = true;
    st->mirror_snap_mid        = true;
    st->mirror_preserve_deform = true;
    st->centroid_blend         = 0.65f;

    st->breath_cycles          = 1;
    st->breath_amp_deg         = 2.4f;
    st->antic_amt              = 0.22f;
    st->overshoot_amt          = 0.28f;
    st->overlap_amp_deg        = 14.0f;
    st->overlap_lag_frames     = 1.5f;
    st->hit_impulse_deg        = 24.0f;
    st->hit_frame              = 1;
    st->polish_sel_only        = false;
}

EdRigTplAction ed_rig_tpl_draw_panel(EdRigTplState *st, const EdRigTplCtx *ctx) {
    if (!st || !ctx) return ED_RTPL_ACT_NONE;
    EdRigTplAction act = ED_RTPL_ACT_NONE;
    EdRig *rig = ctx->rig;
    const EdRigTplHooks hooks = {
        .user        = ctx->user,
        .before_edit = ctx->before_edit,
        .after_edit  = ctx->after_edit,
    };

    ed_ui_push_id_str("ed_rig_tpl");
    if (!ed_ui_section("Auto-Rig & Clip Polish", true)) {
        ed_ui_pop_id();
        return ED_RTPL_ACT_NONE;
    }

    static const char *const kTabs[3] = { "Rig", "Polish", "Export" };
    st->active_tab = ed_ui_tabs("rtpl_tabs", kTabs, 3, st->active_tab);
    ed_ui_spacing(4.0f);

    if (st->active_tab == 0) {
        static const char *const kNames[ED_RIG_TPL_COUNT] = {
            "Biped Warrior (21b)",
            "Quadruped Beast (22b)",
            "Winged Wyvern (23b)",
            "Hexapod Beetle (22b)",
            "Floating Archon (17b)",
        };
        int idx = (st->sel_kind >= 0 && st->sel_kind < (int32_t)ED_RIG_TPL_COUNT)
                ? st->sel_kind : 0;
        if (ed_ui_dropdown("Template", &idx, kNames, (int)ED_RIG_TPL_COUNT)) {
            st->sel_kind = idx;
        }
        const EdRigTplInfo *info = ed_rig_tpl_get_info((EdRigTplKind)st->sel_kind);
        if (info) {
            ed_ui_label(info->summary, ED_FONT_UI_SM, ED_COL_TEXT_SECONDARY);
        }

        static const float kHalf[2] = { 0.5f, 0.5f };
        ed_ui_row_begin(2, kHalf);
        ed_ui_checkbox("Snap Centroids", &st->snap_centroids);
        ed_ui_checkbox("Auto-Skin", &st->run_auto_skin);
        ed_ui_row_end();

        ed_ui_row_begin(2, kHalf);
        ed_ui_checkbox("Ground Feet", &st->snap_feet_ground);
        ed_ui_checkbox("Starter 4 Clips", &st->gen_starter_on_fit);
        ed_ui_row_end();

        ed_ui_row_begin(2, kHalf);
        ed_ui_checkbox("Keep Mesh", &st->preserve_mesh);
        ed_ui_checkbox("Uniform Scale", &st->uniform_scale);
        ed_ui_row_end();

        if (st->snap_centroids) {
            (void)ed_ui_slider_f32("Snap Blend", &st->centroid_blend, 0.0f, 1.0f, "%.2f", 0.65f);
        }

        ed_ui_spacing(2.0f);
        if (ed_ui_button("Auto-Fit Template", ED_BTN_PRIMARY) && rig) {
            EdRigTplFitOpts fo = ed_rig_tpl_default_fit_opts();
            fo.preserve_mesh     = st->preserve_mesh;
            fo.snap_centroids    = st->snap_centroids;
            fo.snap_feet_ground  = st->snap_feet_ground;
            fo.uniform_scale     = st->uniform_scale;
            fo.run_auto_skin     = st->run_auto_skin;
            fo.gen_starter_clips = st->gen_starter_on_fit;
            fo.centroid_blend    = st->centroid_blend;
            fo.auto_skin         = ctx->auto_skin;
            fo.auto_skin_user    = ctx->auto_skin_user;
            fo.user              = ctx->user;
            fo.before_edit       = ctx->before_edit;
            fo.after_edit        = ctx->after_edit;
            if (ed_rig_tpl_autofit(rig, (EdRigTplKind)st->sel_kind, &fo)) {
                rt_set_status(st, false, "Fitted %s (%u bones)",
                              ed_rig_tpl_name((EdRigTplKind)st->sel_kind), rig->bone_count);
                ed_ui_toast(ED_TOAST_OK, "Fitted %s (%u bones)",
                            ed_rig_tpl_name((EdRigTplKind)st->sel_kind), rig->bone_count);
                act = ED_RTPL_ACT_AUTOFIT;
            } else {
                rt_set_status(st, true, "Auto-fit failed");
                ed_ui_toast(ED_TOAST_ERR, "Auto-fit failed");
            }
        }

        ed_ui_separator();
        ed_ui_row_begin(2, kHalf);
        ed_ui_checkbox("Snap Mid X=0", &st->mirror_snap_mid);
        ed_ui_checkbox("Keep Deform", &st->mirror_preserve_deform);
        ed_ui_row_end();
        if (ed_ui_button("Mirror L -> R Skeleton", ED_BTN_DEFAULT) && rig) {
            uint32_t n = ed_rig_tpl_mirror_skeleton_lr(
                rig, st->mirror_snap_mid, st->mirror_preserve_deform, &hooks);
            rt_set_status(st, false, "Mirrored %u .R bone%s", n, n == 1u ? "" : "s");
            ed_ui_toast(ED_TOAST_OK, "Mirrored %u .R bone%s", n, n == 1u ? "" : "s");
            if (n > 0u) act = ED_RTPL_ACT_MIRROR_SKEL;
        }
    } else if (st->active_tab == 1) {
        const uint32_t mask = st->polish_sel_only ? ctx->sel_mask : 0u;
        ed_ui_checkbox("Selected Bones Only", &st->polish_sel_only);

        (void)ed_ui_slider_f32("Breath Deg", &st->breath_amp_deg, 0.0f, 10.0f, "%.1f", 2.4f);
        (void)ed_ui_slider_i32("Breath Cycles", &st->breath_cycles, 1, 6, 1);
        if (ed_ui_button("Add Breathing", ED_BTN_DEFAULT) && rig) {
            EdTplBreathOpts bo = ed_rig_tpl_default_breath_opts();
            bo.cycles    = (uint32_t)st->breath_cycles;
            bo.amp_deg   = st->breath_amp_deg;
            bo.bone_mask = mask;
            if (ed_rig_tpl_add_breathing(rig, ctx->clip_idx, &bo, &hooks)) {
                rt_set_status(st, false, "Added breathing (%d cyc)", st->breath_cycles);
                act = ED_RTPL_ACT_BREATHING;
            }
        }

        ed_ui_separator();
        (void)ed_ui_slider_f32("Anticipation", &st->antic_amt, 0.0f, 0.8f, "%.2f", 0.22f);
        (void)ed_ui_slider_f32("Overshoot", &st->overshoot_amt, 0.0f, 0.8f, "%.2f", 0.28f);
        if (ed_ui_button("Add Anticipation & Follow-Through", ED_BTN_DEFAULT) && rig) {
            EdTplAnticOpts ao = ed_rig_tpl_default_antic_opts();
            ao.anticipation = st->antic_amt;
            ao.overshoot    = st->overshoot_amt;
            ao.bone_mask    = mask;
            if (ed_rig_tpl_add_anticipation(rig, ctx->clip_idx, &ao, &hooks)) {
                rt_set_status(st, false, "Applied anticipation/overshoot");
                act = ED_RTPL_ACT_ANTICIPATE;
            }
        }

        ed_ui_separator();
        (void)ed_ui_slider_f32("Overlap Deg", &st->overlap_amp_deg, 0.0f, 35.0f, "%.1f", 14.0f);
        (void)ed_ui_slider_f32("Lag Frames", &st->overlap_lag_frames, 0.0f, 5.0f, "%.1f", 1.5f);
        if (ed_ui_button("Add Tail/Cape/Wing Overlap", ED_BTN_DEFAULT) && rig) {
            EdTplOverlapOpts oo = ed_rig_tpl_default_overlap_opts();
            oo.root_bone  = st->polish_sel_only ? ctx->active_bone : -1;
            oo.amp_deg    = st->overlap_amp_deg;
            oo.lag_frames = st->overlap_lag_frames;
            if (ed_rig_tpl_add_overlap(rig, ctx->clip_idx, &oo, &hooks)) {
                rt_set_status(st, false, "Added chain overlap");
                act = ED_RTPL_ACT_OVERLAP;
            } else {
                rt_set_status(st, true, "No tail/cape/wing chain found");
            }
        }

        ed_ui_separator();
        (void)ed_ui_slider_f32("Hit Impulse", &st->hit_impulse_deg, 4.0f, 45.0f, "%.1f", 24.0f);
        (void)ed_ui_slider_i32("Impact Frame", &st->hit_frame, 0, 32, 1);
        if (ed_ui_button("Add Heavy Hit-React", ED_BTN_DEFAULT) && rig) {
            EdTplHitReactOpts ho = ed_rig_tpl_default_hit_react_opts();
            ho.impact_frame = (uint32_t)(st->hit_frame < 0 ? 0 : st->hit_frame);
            ho.impulse_deg  = st->hit_impulse_deg;
            ho.bone_mask    = mask;
            if (ed_rig_tpl_add_hit_react(rig, ctx->clip_idx, &ho, &hooks)) {
                rt_set_status(st, false, "Added hit-react impulse");
                act = ED_RTPL_ACT_HIT_REACT;
            }
        }

        ed_ui_separator();
        if (ed_ui_button("Generate 4-Clip Starter Set", ED_BTN_PRIMARY) && rig) {
            if (ed_rig_tpl_gen_starter_set(rig, ED_RIG_TPL_COUNT, &hooks)) {
                rt_set_status(st, false, "Generated idle / run / attack / hit");
                ed_ui_toast(ED_TOAST_OK, "Generated 4-clip starter set");
                act = ED_RTPL_ACT_STARTER_SET;
            }
        }
    } else {
        char cjson_buf[320] = { 0 };
        if (ctx->cjson_path && ctx->cjson_path[0]) {
            snprintf(cjson_buf, sizeof(cjson_buf), "%s", ctx->cjson_path);
        } else if (rig && rig->source_dir[0] && rig->name[0]) {
            snprintf(cjson_buf, sizeof(cjson_buf), "%s/%s.cjson", rig->source_dir, rig->name);
        }
        if (!st->out_glb_path[0] && rig && rig->name[0]) {
            if (rig->source_dir[0]) {
                snprintf(st->out_glb_path, sizeof(st->out_glb_path),
                         "%s/%s.glb", rig->source_dir, rig->name);
            } else {
                snprintf(st->out_glb_path, sizeof(st->out_glb_path),
                         "%s.glb", rig->name);
            }
        }
        ed_ui_label(cjson_buf[0] ? cjson_buf : "No .cjson path",
                    ED_FONT_UI_SM, ED_COL_TEXT_SECONDARY);
        (void)ed_ui_input_text("out_glb", st->out_glb_path, sizeof(st->out_glb_path),
                               "path/to/creature.glb");
        ed_ui_spacing(2.0f);
        if (ed_ui_button("Export .glb (--validate)", ED_BTN_PRIMARY)) {
            char msg[160] = { 0 };
            bool ok = ed_rig_tpl_export_glb(ctx->tools_dir, cjson_buf,
                                            st->out_glb_path, true, msg, sizeof(msg));
            rt_set_status(st, !ok, "%s", msg);
            if (ok) act = ED_RTPL_ACT_EXPORT_GLB;
        }
    }

    if (st->status[0]) {
        ed_ui_spacing(2.0f);
        ed_ui_label(st->status, ED_FONT_UI_SM,
                    st->status_is_err ? ED_COL_ERR : ED_COL_OK);
    }
    ed_ui_pop_id();
    return act;
}