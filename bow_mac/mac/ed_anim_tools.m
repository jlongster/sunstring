/*
 * bow Wave 9 — Advanced Animation Tooling Pack (`ed_anim_tools.m`)
 *
 * Clean C23 / ARC-ObjC. Zero 3-lane vectors.
 */

#import <Foundation/Foundation.h>

#include <ctype.h>
#include <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "ed_anim_tools.h"
#include "ed_ui.h"

#define AT_PI      3.14159265358979323846f
#define AT_RAD2DEG (180.0f / AT_PI)
#define AT_DEG2RAD (AT_PI / 180.0f)

/* -------------------------------------------------------------------------- */
/* 0. Small Scalar, String, Quaternion, Mat34 & FK Helpers                    */
/* -------------------------------------------------------------------------- */

static void at_set_err(char *err, size_t cap, const char *fmt, ...)
    __attribute__((format(printf, 3, 4)));
static void at_set_err(char *err, size_t cap, const char *fmt, ...) {
    if (!err || cap == 0u) return;
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(err, cap, fmt, ap);
    va_end(ap);
}

static void at_set_status(EdAnimToolsState *st, bool is_err, const char *fmt, ...)
    __attribute__((format(printf, 3, 4)));
static void at_set_status(EdAnimToolsState *st, bool is_err, const char *fmt, ...) {
    if (!st) return;
    st->status_is_err = is_err;
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(st->status, sizeof(st->status), fmt, ap);
    va_end(ap);
}

static inline void at_copy_str(char *dst, size_t cap, const char *src) {
    if (!dst || cap == 0u) return;
    if (!src) { dst[0] = '\0'; return; }
    size_t n = strlen(src);
    if (n >= cap) n = cap - 1u;
    memcpy(dst, src, n);
    dst[n] = '\0';
}

static inline float at_clampf(float v, float lo, float hi) {
    return v < lo ? lo : (v > hi ? hi : v);
}

static inline float at_finite(float v, float fallback) {
    if (!isfinite(v)) return fallback;
    return (v == 0.0f) ? 0.0f : v; /* strip -0.0f */
}

static inline uint32_t at_all_mask(uint32_t bc) {
    if (bc == 0u) return 0u;
    if (bc >= ED_MAX_BONES) return (1u << ED_MAX_BONES) - 1u;
    return (1u << bc) - 1u;
}

static void at_to_lower(const char *src, char *dst, size_t cap) {
    if (!dst || cap == 0u) return;
    if (!src) { dst[0] = '\0'; return; }
    size_t i = 0u;
    for (; src[i] != '\0' && i + 1u < cap; ++i) {
        dst[i] = (char)tolower((unsigned char)src[i]);
    }
    dst[i] = '\0';
}

static bool at_str_ieq(const char *a, const char *b) {
    if (!a || !b) return false;
    while (*a && *b) {
        if (tolower((unsigned char)*a) != tolower((unsigned char)*b)) return false;
        ++a;
        ++b;
    }
    return *a == '\0' && *b == '\0';
}

static bool at_has_suffix(const char *s, const char *suf) {
    size_t ns = strlen(s), nf = strlen(suf);
    return ns >= nf && memcmp(s + ns - nf, suf, nf) == 0;
}

static bool at_has_prefix(const char *s, const char *pre) {
    size_t np = strlen(pre);
    return strncmp(s, pre, np) == 0;
}

static inline void at_q_ident(float q[4]) {
    q[0] = 0.0f; q[1] = 0.0f; q[2] = 0.0f; q[3] = 1.0f;
}

static inline void at_q_norm(float q[4]) {
    float l2 = q[0]*q[0] + q[1]*q[1] + q[2]*q[2] + q[3]*q[3];
    if (!isfinite(l2) || l2 < 1e-12f) { at_q_ident(q); return; }
    float inv = 1.0f / sqrtf(l2);
    q[0] *= inv; q[1] *= inv; q[2] *= inv; q[3] *= inv;
}

static inline float at_q_dot(const float a[4], const float b[4]) {
    return a[0]*b[0] + a[1]*b[1] + a[2]*b[2] + a[3]*b[3];
}

static inline void at_q_align(float q[4], const float ref[4]) {
    if (at_q_dot(q, ref) < 0.0f) {
        q[0] = -q[0]; q[1] = -q[1]; q[2] = -q[2]; q[3] = -q[3];
    }
}

static inline void at_q_conj(const float q[4], float out[4]) {
    out[0] = -q[0]; out[1] = -q[1]; out[2] = -q[2]; out[3] = q[3];
}

static inline void at_q_mul(const float a[4], const float b[4], float out[4]) {
    float x = a[3]*b[0] + a[0]*b[3] + a[1]*b[2] - a[2]*b[1];
    float y = a[3]*b[1] - a[0]*b[2] + a[1]*b[3] + a[2]*b[0];
    float z = a[3]*b[2] + a[0]*b[1] - a[1]*b[0] + a[2]*b[3];
    float w = a[3]*b[3] - a[0]*b[0] - a[1]*b[1] - a[2]*b[2];
    out[0] = x; out[1] = y; out[2] = z; out[3] = w;
}

static inline void at_q_axis_angle(float ax, float ay, float az, float rad, float out[4]) {
    float l2 = ax*ax + ay*ay + az*az;
    if (l2 < 1e-12f || !isfinite(rad)) { at_q_ident(out); return; }
    float inv = 1.0f / sqrtf(l2);
    float h = 0.5f * rad;
    float s = sinf(h) * inv;
    out[0] = ax * s; out[1] = ay * s; out[2] = az * s; out[3] = cosf(h);
}

static void at_q_euler_xyz(float rx, float ry, float rz, float out[4]) {
    float qx[4], qy[4], qz[4], qxy[4];
    at_q_axis_angle(1.0f, 0.0f, 0.0f, rx, qx);
    at_q_axis_angle(0.0f, 1.0f, 0.0f, ry, qy);
    at_q_axis_angle(0.0f, 0.0f, 1.0f, rz, qz);
    at_q_mul(qx, qy, qxy);
    at_q_mul(qxy, qz, out);
    at_q_norm(out);
}

static void at_q_rot_vec(const float q[4], const float v[4], float out[4]) {
    /* v' = v + 2 * w * (q.xyz x v) + 2 * (q.xyz x (q.xyz x v)) */
    float tx = 2.0f * (q[1]*v[2] - q[2]*v[1]);
    float ty = 2.0f * (q[2]*v[0] - q[0]*v[2]);
    float tz = 2.0f * (q[0]*v[1] - q[1]*v[0]);
    out[0] = v[0] + q[3]*tx + (q[1]*tz - q[2]*ty);
    out[1] = v[1] + q[3]*ty + (q[2]*tx - q[0]*tz);
    out[2] = v[2] + q[3]*tz + (q[0]*ty - q[1]*tx);
    out[3] = 0.0f;
}

/* Exact geodesic slerp / extrapolation for arbitrary w (including w < 0, w > 1). */
static void at_q_slerp_unclamped(const float a_in[4], const float b_in[4], float w, float out[4]) {
    float qa[4] = { a_in[0], a_in[1], a_in[2], a_in[3] };
    float qb[4] = { b_in[0], b_in[1], b_in[2], b_in[3] };
    at_q_norm(qa);
    at_q_norm(qb);
    at_q_align(qb, qa);

    float qai[4], dq[4];
    at_q_conj(qa, qai);
    at_q_mul(qai, qb, dq);
    at_q_norm(dq);
    if (dq[3] < 0.0f) {
        dq[0] = -dq[0]; dq[1] = -dq[1]; dq[2] = -dq[2]; dq[3] = -dq[3];
    }

    float vn = sqrtf(dq[0]*dq[0] + dq[1]*dq[1] + dq[2]*dq[2]);
    float half_ang = atan2f(vn, at_clampf(dq[3], -1.0f, 1.0f));
    float dqw[4];
    if (vn < 1e-6f) {
        /* Small-angle Taylor expansion avoids 0/0 for both interp & overshoot. */
        dqw[0] = dq[0] * w;
        dqw[1] = dq[1] * w;
        dqw[2] = dq[2] * w;
        dqw[3] = 1.0f;
        at_q_norm(dqw);
    } else {
        float nh = half_ang * w;
        float sc = sinf(nh) / vn;
        dqw[0] = dq[0] * sc;
        dqw[1] = dq[1] * sc;
        dqw[2] = dq[2] * sc;
        dqw[3] = cosf(nh);
    }
    at_q_mul(qa, dqw, out);
    at_q_norm(out);
}

static float at_q_angle_deg(const float a[4], const float b[4]) {
    float qa[4] = { a[0], a[1], a[2], a[3] };
    float qb[4] = { b[0], b[1], b[2], b[3] };
    at_q_norm(qa);
    at_q_norm(qb);
    float d = fabsf(at_q_dot(qa, qb));
    if (d >= 1.0f) return 0.0f;
    /* Use atan2 on relative vector norm for high precision near 0 deg. */
    float qai[4], dq[4];
    at_q_conj(qa, qai);
    at_q_mul(qai, qb, dq);
    float vn = sqrtf(dq[0]*dq[0] + dq[1]*dq[1] + dq[2]*dq[2]);
    return 2.0f * atan2f(vn, fabsf(dq[3])) * AT_RAD2DEG;
}

static void at_q_to_rotvec(const float q_in[4], float rv[4]) {
    float q[4] = { q_in[0], q_in[1], q_in[2], q_in[3] };
    at_q_norm(q);
    if (q[3] < 0.0f) { q[0] = -q[0]; q[1] = -q[1]; q[2] = -q[2]; q[3] = -q[3]; }
    float vn = sqrtf(q[0]*q[0] + q[1]*q[1] + q[2]*q[2]);
    float ang = 2.0f * atan2f(vn, q[3]);
    if (vn < 1e-6f) {
        rv[0] = 2.0f * q[0]; rv[1] = 2.0f * q[1]; rv[2] = 2.0f * q[2]; rv[3] = ang;
    } else {
        float sc = ang / vn;
        rv[0] = q[0] * sc; rv[1] = q[1] * sc; rv[2] = q[2] * sc; rv[3] = ang;
    }
}

static void at_bone_rest_q(const EdBone *eb, float out[4]) {
    out[0] = eb->rest_rot[0];
    out[1] = eb->rest_rot[1];
    out[2] = eb->rest_rot[2];
    out[3] = eb->rest_rot[3];
    float l2 = out[0]*out[0] + out[1]*out[1] + out[2]*out[2] + out[3]*out[3];
    if (isfinite(l2) && l2 >= 1e-8f) {
        at_q_norm(out);
        return;
    }
    /* Fallback: extract from bind_model upper-left 3x3. */
    const float *m = eb->bind_model.r;
    float tr = m[0] + m[5] + m[10];
    if (tr > 0.0f) {
        float s = sqrtf(tr + 1.0f) * 2.0f;
        out[3] = 0.25f * s;
        out[0] = (m[9] - m[6]) / s;
        out[1] = (m[2] - m[8]) / s;
        out[2] = (m[4] - m[1]) / s;
    } else if (m[0] > m[5] && m[0] > m[10]) {
        float s = sqrtf(fmaxf(1e-8f, 1.0f + m[0] - m[5] - m[10])) * 2.0f;
        out[3] = (m[9] - m[6]) / s;
        out[0] = 0.25f * s;
        out[1] = (m[1] + m[4]) / s;
        out[2] = (m[2] + m[8]) / s;
    } else if (m[5] > m[10]) {
        float s = sqrtf(fmaxf(1e-8f, 1.0f + m[5] - m[0] - m[10])) * 2.0f;
        out[3] = (m[2] - m[8]) / s;
        out[0] = (m[1] + m[4]) / s;
        out[1] = 0.25f * s;
        out[2] = (m[6] + m[9]) / s;
    } else {
        float s = sqrtf(fmaxf(1e-8f, 1.0f + m[10] - m[0] - m[5])) * 2.0f;
        out[3] = (m[4] - m[1]) / s;
        out[0] = (m[2] + m[8]) / s;
        out[1] = (m[6] + m[9]) / s;
        out[2] = 0.25f * s;
    }
    at_q_norm(out);
}

static inline float at_scale_blend(float sa, float sb, float w) {
    if (sa > 1e-4f && sb > 1e-4f) {
        float v = sa * expf(w * logf(sb / sa));
        return at_clampf(at_finite(v, 1.0f), 0.05f, 8.0f);
    }
    return at_finite(sa + (sb - sa) * w, 1.0f);
}

static EdMat34 at_m34_mul(const EdMat34 *a, const EdMat34 *b) {
    EdMat34 o;
    for (int row = 0; row < 3; ++row) {
        const float *ar = a->r + row * 4;
        float *orow = o.r + row * 4;
        orow[0] = ar[0]*b->r[0] + ar[1]*b->r[4] + ar[2]*b->r[8];
        orow[1] = ar[0]*b->r[1] + ar[1]*b->r[5] + ar[2]*b->r[9];
        orow[2] = ar[0]*b->r[2] + ar[1]*b->r[6] + ar[2]*b->r[10];
        orow[3] = ar[0]*b->r[3] + ar[1]*b->r[7] + ar[2]*b->r[11] + ar[3];
    }
    return o;
}

static EdKeyTrks at_key_ident(uint32_t frame) {
    EdKeyTrks k;
    memset(&k, 0, sizeof(k));
    k.q[3] = 1.0f;
    k.s[0] = 1.0f; k.s[1] = 1.0f; k.s[2] = 1.0f; k.s[3] = 1.0f;
    k.ease = ED_EASE_LINEAR;
    k.ease_cp[0] = 0.0f; k.ease_cp[1] = 0.0f; k.ease_cp[2] = 1.0f; k.ease_cp[3] = 1.0f;
    k.interp = ED_INTERP_SLERP;
    k.tick = (int32_t)frame * ED_ANIM_TPF;
    return k;
}

static void at_fk_from_local(const EdRig *r, EdPoseSample *ps) {
    if (!r || !ps || r->bone_count == 0u) return;
    uint32_t bc = r->bone_count <= ED_MAX_BONES ? r->bone_count : ED_MAX_BONES;
    ps->bone_count = bc;
    for (uint32_t ti = 0u; ti < bc; ++ti) {
        uint32_t b = r->topo[ti];
        if (b >= bc) b = ti;
        int16_t p = r->bones[b].parent;
        EdMat34 d;
        ed_rig_mat34_compose(&ps->local[b], &d);
        EdMat34 bd = at_m34_mul(&r->bones[b].bind_local, &d);
        ps->model[b] = (p >= 0 && (uint32_t)p < bc) ? at_m34_mul(&ps->model[p], &bd) : bd;
        ps->skin[b]  = at_m34_mul(&ps->model[b], &r->bones[b].inv_bind);
    }
}

static float at_rig_height(const EdRig *r) {
    if (!r) return 1.0f;
    if (isfinite(r->bounds_max[3]) && r->bounds_max[3] > 0.05f) return r->bounds_max[3];
    float dy = r->bounds_max[1] - r->bounds_min[1];
    if (isfinite(dy) && dy > 0.05f) return dy;
    float ymin = 1e9f, ymax = -1e9f;
    for (uint32_t b = 0u; b < r->bone_count && b < ED_MAX_BONES; ++b) {
        ymin = fminf(ymin, fminf(r->bones[b].head[1], r->bones[b].tail[1]));
        ymax = fmaxf(ymax, fmaxf(r->bones[b].head[1], r->bones[b].tail[1]));
    }
    if (ymax > ymin + 0.05f) return ymax - ymin;
    return 1.0f;
}

static float at_bone_len(const EdBone *b) {
    float dx = b->tail[0] - b->head[0];
    float dy = b->tail[1] - b->head[1];
    float dz = b->tail[2] - b->head[2];
    float l = sqrtf(dx*dx + dy*dy + dz*dz);
    return isfinite(l) ? l : 0.0f;
}

static int at_find_bone_by_name(const EdRig *r, const char *name) {
    if (!r || !name || name[0] == '\0') return -1;
    for (uint32_t b = 0u; b < r->bone_count && b < ED_MAX_BONES; ++b) {
        if (strcmp(r->bones[b].name, name) == 0) return (int)b;
    }
    for (uint32_t b = 0u; b < r->bone_count && b < ED_MAX_BONES; ++b) {
        if (at_str_ieq(r->bones[b].name, name)) return (int)b;
    }
    return -1;
}

static const char *at_rig_name(const EdRig *r) {
    if (!r) return "unknown";
    if (r->name[0] != '\0') return r->name;
    const char *an = ed_rig_arch_name(r->arch);
    return (an && an[0] != '\0') ? an : "unknown";
}

static bool at_ensure_parent_dir(const char *path, char *err, size_t err_cap) {
    @autoreleasepool {
        NSString *nsPath = [NSString stringWithUTF8String:path];
        if (!nsPath) {
            at_set_err(err, err_cap, "invalid UTF-8 path");
            return false;
        }
        NSString *dir = [nsPath stringByDeletingLastPathComponent];
        if (dir.length == 0u) return true;
        NSError *nsErr = nil;
        BOOL ok = [[NSFileManager defaultManager] createDirectoryAtPath:dir
                                            withIntermediateDirectories:YES
                                                             attributes:nil
                                                                  error:&nsErr];
        if (!ok) {
            at_set_err(err, err_cap, "mkdir failed: %s",
                       nsErr.localizedDescription.UTF8String ?: "unknown");
            return false;
        }
        return true;
    }
}

static bool at_write_json_atomic(id obj, const char *path, bool full_fsync,
                                 char *err, size_t err_cap) {
    if (!path || path[0] == '\0') {
        at_set_err(err, err_cap, "empty output path");
        return false;
    }
    if (!at_ensure_parent_dir(path, err, err_cap)) return false;
    @autoreleasepool {
        if (![NSJSONSerialization isValidJSONObject:obj]) {
            at_set_err(err, err_cap, "invalid JSON payload");
            return false;
        }
        NSError *nsErr = nil;
        NSJSONWritingOptions opts = NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys;
        NSData *data = [NSJSONSerialization dataWithJSONObject:obj options:opts error:&nsErr];
        if (!data) {
            at_set_err(err, err_cap, "JSON encode failed: %s",
                       nsErr.localizedDescription.UTF8String ?: "unknown");
            return false;
        }
        return ed_bcr_write_atomic(path, data.bytes, (size_t)data.length,
                                   full_fsync, err, err_cap);
    }
}

static void at_read_f4(id val, float out[4], const float def[4]) {
    out[0] = def[0]; out[1] = def[1]; out[2] = def[2]; out[3] = def[3];
    if (![val isKindOfClass:[NSArray class]]) return;
    NSArray *arr = (NSArray *)val;
    NSUInteger n = arr.count < 4u ? arr.count : 4u;
    for (NSUInteger i = 0u; i < n; ++i) {
        id el = arr[i];
        if ([el isKindOfClass:[NSNumber class]]) {
            out[i] = at_finite([(NSNumber *)el floatValue], def[i]);
        }
    }
}

/* -------------------------------------------------------------------------- */
/* 1. Semantic Bone Classification & Side Detection                           */
/* -------------------------------------------------------------------------- */

/* Returns 0 = center, 1 = left, 2 = right. */
static int at_detect_side(const char *low, const EdBone *bone) {
    if (at_has_suffix(low, ".l") || at_has_suffix(low, "_l") || at_has_suffix(low, "-l") ||
        at_has_prefix(low, "l_") || at_has_prefix(low, "l.") ||
        strstr(low, "_l_") || strstr(low, "_fl_") || strstr(low, "_ml_") || strstr(low, "_hl_") ||
        strstr(low, "left")) {
        return 1;
    }
    if (at_has_suffix(low, ".r") || at_has_suffix(low, "_r") || at_has_suffix(low, "-r") ||
        at_has_prefix(low, "r_") || at_has_prefix(low, "r.") ||
        strstr(low, "_r_") || strstr(low, "_fr_") || strstr(low, "_mr_") || strstr(low, "_hr_") ||
        strstr(low, "right")) {
        return 2;
    }
    if (bone && fabsf(bone->head[0]) > 0.04f) {
        return (bone->head[0] > 0.0f) ? 1 : 2;
    }
    return 0;
}

static inline EdRetargetSlot at_side_slot(int side, EdRetargetSlot l, EdRetargetSlot r) {
    if (side == 1) return l;
    if (side == 2) return r;
    return ED_RT_NONE;
}

EdRetargetSlot ed_retarget_classify_bone(const EdBone *bone) {
    if (!bone) return ED_RT_NONE;
    char low[64];
    at_to_lower(bone->name, low, sizeof(low));
    if (low[0] == '\0') return ED_RT_NONE;

    int side = at_detect_side(low, bone);

    /* Decorative/prop exclusions */
    if (strstr(low, "crystal") || strstr(low, "mane") || strstr(low, "sac_") ||
        strstr(low, "antler") || strstr(low, "horn") || strstr(low, "weapon") ||
        strstr(low, "shield") || strstr(low, "cape") || strstr(low, "talon")) {
        return ED_RT_NONE;
    }

    /* Midline */
    if (strcmp(low, "root") == 0 || strcmp(low, "armature") == 0 || strcmp(low, "origin") == 0) {
        return ED_RT_ROOT;
    }
    if (strstr(low, "pelvis") || strstr(low, "hips") || strcmp(low, "hip") == 0 ||
        strstr(low, "abdomen")) {
        return ED_RT_PELVIS;
    }
    if (strstr(low, "chest") || strstr(low, "rib") || strstr(low, "thorax") ||
        strstr(low, "upper_torso")) {
        return ED_RT_CHEST;
    }
    if (strstr(low, "spine") || strstr(low, "torso") || strstr(low, "waist")) {
        if (strstr(low, "spine2") || strstr(low, "spine_2") || strstr(low, "spine.002") ||
            strstr(low, "spine_02")) {
            return ED_RT_SPINE2;
        }
        return ED_RT_SPINE;
    }
    if (strstr(low, "neck")) {
        if (strstr(low, "neck2") || strstr(low, "neck_2") || strstr(low, "neck.002") ||
            strstr(low, "neck_02")) {
            return ED_RT_NECK2;
        }
        return ED_RT_NECK;
    }
    if (strstr(low, "jaw") || strstr(low, "chin")) {
        return ED_RT_JAW;
    }
    if (strstr(low, "head") || strstr(low, "skull")) {
        return ED_RT_HEAD;
    }
    if (strstr(low, "tail")) {
        if (strstr(low, "4")) return ED_RT_TAIL4;
        if (strstr(low, "3")) return ED_RT_TAIL3;
        if (strstr(low, "2")) return ED_RT_TAIL2;
        return ED_RT_TAIL1;
    }

    /* Wings */
    if (strstr(low, "wing") || strstr(low, "elytra") || bone->role == ED_ROLE_WING) {
        if (strstr(low, "finger") || strstr(low, "rear") || strstr(low, "tip") || strstr(low, "4")) {
            return at_side_slot(side, ED_RT_WING4_L, ED_RT_WING4_R);
        }
        if (strstr(low, "outer") || strstr(low, "3") || strstr(low, "hand")) {
            return at_side_slot(side, ED_RT_WING3_L, ED_RT_WING3_R);
        }
        if (strstr(low, "mid") || strstr(low, "2") || strstr(low, "fore")) {
            return at_side_slot(side, ED_RT_WING2_L, ED_RT_WING2_R);
        }
        return at_side_slot(side, ED_RT_WING1_L, ED_RT_WING1_R);
    }

    /* Clavicle / shoulder */
    if (strstr(low, "clav") || strstr(low, "shoulder") || strstr(low, "scapula")) {
        return at_side_slot(side, ED_RT_CLAV_L, ED_RT_CLAV_R);
    }

    /* Hexapod middle legs */
    if (strstr(low, "_ml_") || strstr(low, "_mr_") || at_has_prefix(low, "m_")) {
        if (strstr(low, "tibia") || strstr(low, "lower") || strstr(low, "shin")) {
            return at_side_slot(side, ED_RT_M_LOWER_L, ED_RT_M_LOWER_R);
        }
        if (strstr(low, "femur") || strstr(low, "upper") || strstr(low, "thigh")) {
            return at_side_slot(side, ED_RT_M_UPPER_L, ED_RT_M_UPPER_R);
        }
    }

    bool is_front = at_has_prefix(low, "f_") || at_has_prefix(low, "fl_") ||
                    at_has_prefix(low, "fr_") || strstr(low, "front") ||
                    strstr(low, "_fl_") || strstr(low, "_fr_") ||
                    strstr(low, "arm") || strstr(low, "hand") || strstr(low, "fist") ||
                    strstr(low, "wrist") || strstr(low, "elbow") || strstr(low, "humerus") ||
                    strstr(low, "radius");
    bool is_hind  = at_has_prefix(low, "h_") || at_has_prefix(low, "b_") ||
                    at_has_prefix(low, "hl_") || at_has_prefix(low, "hr_") ||
                    strstr(low, "hind") || strstr(low, "back_") || strstr(low, "rear") ||
                    strstr(low, "_hl_") || strstr(low, "_hr_") ||
                    strstr(low, "thigh") || strstr(low, "shin") || strstr(low, "calf") ||
                    strstr(low, "hock") || strstr(low, "ankle") || strstr(low, "knee") ||
                    strstr(low, "leg") || strstr(low, "foot") || strstr(low, "hoof");
    if (is_front && (at_has_prefix(low, "f_") || strstr(low, "_fl_") || strstr(low, "_fr_") ||
                     strstr(low, "front") || strstr(low, "arm") || strstr(low, "hand") ||
                     strstr(low, "fist"))) {
        is_hind = false;
    }

    if (is_front) {
        if (strstr(low, "hand") || strstr(low, "fist") || strstr(low, "paw") ||
            strstr(low, "hoof") || strstr(low, "foot") || strstr(low, "wrist") ||
            strstr(low, "claw")) {
            return at_side_slot(side, ED_RT_F_END_L, ED_RT_F_END_R);
        }
        if (strstr(low, "forearm") || strstr(low, "farm") || strstr(low, "lower") ||
            strstr(low, "tibia") || strstr(low, "shin") || strstr(low, "radius") ||
            strstr(low, "elbow")) {
            return at_side_slot(side, ED_RT_F_LOWER_L, ED_RT_F_LOWER_R);
        }
        if (strstr(low, "upper") || strstr(low, "uarm") || strstr(low, "femur") ||
            strstr(low, "humerus") || strstr(low, "bicep") || strstr(low, "arm")) {
            return at_side_slot(side, ED_RT_F_UPPER_L, ED_RT_F_UPPER_R);
        }
    }

    if (is_hind || strstr(low, "paw") || strstr(low, "femur") || strstr(low, "tibia")) {
        if (strstr(low, "hock") || strstr(low, "metatars")) {
            return at_side_slot(side, ED_RT_H_HOCK_L, ED_RT_H_HOCK_R);
        }
        if (strstr(low, "foot") || strstr(low, "paw") || strstr(low, "hoof") ||
            strstr(low, "ankle") || strstr(low, "toe")) {
            return at_side_slot(side, ED_RT_H_END_L, ED_RT_H_END_R);
        }
        if (strstr(low, "shin") || strstr(low, "calf") || strstr(low, "lower") ||
            strstr(low, "tibia") || strstr(low, "knee")) {
            return at_side_slot(side, ED_RT_H_LOWER_L, ED_RT_H_LOWER_R);
        }
        if (strstr(low, "thigh") || strstr(low, "upper") || strstr(low, "femur")) {
            return at_side_slot(side, ED_RT_H_UPPER_L, ED_RT_H_UPPER_R);
        }
    }

    /* Role fallback */
    if (bone->role == ED_ROLE_ROOT && bone->parent < 0) return ED_RT_ROOT;
    if (bone->role == ED_ROLE_HEAD) return ED_RT_HEAD;
    if (bone->role == ED_ROLE_FOOT) return at_side_slot(side, ED_RT_H_END_L, ED_RT_H_END_R);
    return ED_RT_NONE;
}

const char *ed_retarget_slot_name(EdRetargetSlot slot) {
    static const char *const kNames[ED_RT_SLOT_COUNT] = {
        "none",
        "root", "pelvis", "spine", "spine2", "chest", "neck", "neck2", "head", "jaw",
        "tail1", "tail2", "tail3", "tail4",
        "clav.L", "clav.R", "f_upper.L", "f_upper.R", "f_lower.L", "f_lower.R",
        "f_end.L", "f_end.R",
        "m_upper.L", "m_upper.R", "m_lower.L", "m_lower.R",
        "h_upper.L", "h_upper.R", "h_lower.L", "h_lower.R",
        "h_hock.L", "h_hock.R", "h_end.L", "h_end.R",
        "wing1.L", "wing1.R", "wing2.L", "wing2.R",
        "wing3.L", "wing3.R", "wing4.L", "wing4.R"
    };
    return ((uint32_t)slot < (uint32_t)ED_RT_SLOT_COUNT) ? kNames[slot] : "none";
}

static bool at_is_foot_bone(const EdRig *rig, uint32_t b) {
    const EdBone *eb = &rig->bones[b];
    char low[64];
    at_to_lower(eb->name, low, sizeof(low));
    if (strstr(low, "hand") || strstr(low, "fist") || strstr(low, "wing") ||
        strstr(low, "finger") || strstr(low, "mand")) {
        return false;
    }
    if (strstr(low, "foot") || strstr(low, "feet") || strstr(low, "paw") ||
        strstr(low, "hoof") || strstr(low, "ankle")) {
        return true;
    }
    if (eb->role == ED_ROLE_FOOT) return true;
    /* Hexapod leaf tibia (e.g. blight_beetle). */
    if (strstr(low, "tibia")) {
        for (uint32_t c = 0u; c < rig->bone_count && c < ED_MAX_BONES; ++c) {
            if (rig->bones[c].parent == (int16_t)b) return false;
        }
        return true;
    }
    return false;
}

static float at_foot_posed_y(const EdBone *eb, const EdPoseSample *ps, uint32_t b) {
    float hy = ps->model[b].r[7];
    const float *sk = ps->skin[b].r;
    float ty = sk[4]*eb->tail[0] + sk[5]*eb->tail[1] + sk[6]*eb->tail[2] + sk[7];
    if (isfinite(ty) && ty < hy) return ty;
    return hy;
}

/* Finds local y-minima (touchdown frames) for a single foot track. */
static uint32_t at_find_foot_contacts(const float *y, uint32_t nf, bool loop,
                                      uint32_t *out_frames, uint32_t max_out) {
    if (!y || nf < 3u || !out_frames || max_out == 0u) return 0u;
    float ymin = y[0], ymax = y[0];
    for (uint32_t f = 1u; f < nf; ++f) {
        if (y[f] < ymin) ymin = y[f];
        if (y[f] > ymax) ymax = y[f];
    }
    float range = ymax - ymin;
    if (!isfinite(range) || range < 0.005f) return 0u;

    float thresh = ymin + 0.25f * range;
    uint32_t min_gap = nf / 8u;
    if (min_gap < 3u) min_gap = 3u;

    uint32_t count = 0u;
    for (uint32_t f = 0u; f < nf; ++f) {
        if (y[f] > thresh) continue;
        if (!loop && (f == 0u || f + 1u == nf)) continue;
        uint32_t fp = (f == 0u) ? (nf - 1u) : (f - 1u);
        uint32_t fn = (f + 1u == nf) ? 0u : (f + 1u);
        /* Accept strict local min, or entry of a flat stance plateau. */
        bool is_min = (y[f] <= y[fp] + 1e-5f) && (y[f] <= y[fn] + 1e-5f) &&
                      (y[f] < y[fp] - 1e-5f || y[f] < y[fn] - 1e-5f);
        if (!is_min) continue;

        /* Suppress duplicate hits inside the same stance window; keep the lower one. */
        if (count > 0u) {
            uint32_t prev = out_frames[count - 1u];
            if (f - prev < min_gap) {
                if (y[f] < y[prev] - 1e-4f) out_frames[count - 1u] = f;
                continue;
            }
        }
        if (count < max_out) out_frames[count++] = f;
    }

    /* Handle wrap-around spacing for looping clips. */
    if (loop && count >= 2u) {
        uint32_t wrap_gap = (nf - out_frames[count - 1u]) + out_frames[0];
        if (wrap_gap < min_gap) {
            if (y[out_frames[count - 1u]] < y[out_frames[0]] - 1e-4f) {
                out_frames[0] = out_frames[count - 1u];
            }
            --count;
        }
    }
    return count;
}

/* -------------------------------------------------------------------------- */
/* 2. Pose Blending & Pose Library                                            */
/* -------------------------------------------------------------------------- */

void ed_anim_blend_key(const EdKeyTrks *a, const EdKeyTrks *b, float w, EdKeyTrks *out) {
    if (!out) return;
    if (!a && !b) { *out = at_key_ident(0u); return; }
    if (!a) { *out = *b; return; }
    if (!b) { *out = *a; return; }

    EdKeyTrks r = *a;
    float wf = at_finite(w, 0.0f);
    for (int i = 0; i < 3; ++i) {
        r.t[i] = at_finite(a->t[i] + (b->t[i] - a->t[i]) * wf, 0.0f);
        r.s[i] = at_scale_blend(a->s[i], b->s[i], wf);
        r.k[i] = at_finite(a->k[i] + (b->k[i] - a->k[i]) * wf, 0.0f);
    }
    r.t[3] = 0.0f;
    r.s[3] = 1.0f;
    r.k[3] = 0.0f;
    at_q_slerp_unclamped(a->q, b->q, wf, r.q);
    *out = r;
}

void ed_anim_blend_poses(const EdRig *rig, const EdPoseSample *a, const EdPoseSample *b,
                         float w, uint32_t bone_mask, EdPoseSample *out) {
    if (!out) return;
    if (!a && !b) { memset(out, 0, sizeof(*out)); return; }
    uint32_t bc = rig ? rig->bone_count : (a ? a->bone_count : b->bone_count);
    if (bc > ED_MAX_BONES) bc = ED_MAX_BONES;
    uint32_t all = at_all_mask(bc);
    uint32_t mask = (bone_mask == 0u) ? all : (bone_mask & all);

    EdPoseSample tmp;
    memset(&tmp, 0, sizeof(tmp));
    tmp.bone_count = bc;
    tmp.valid_mask = all;

    for (uint32_t i = 0u; i < bc; ++i) {
        const EdKeyTrks *ka = (a && i < a->bone_count) ? &a->local[i] : NULL;
        const EdKeyTrks *kb = (b && i < b->bone_count) ? &b->local[i] : NULL;
        if ((mask & (1u << i)) != 0u && ka && kb) {
            ed_anim_blend_key(ka, kb, w, &tmp.local[i]);
        } else if (ka) {
            tmp.local[i] = *ka;
        } else if (kb) {
            tmp.local[i] = *kb;
        } else {
            tmp.local[i] = at_key_ident(0u);
        }
    }
    if (rig) {
        at_fk_from_local(rig, &tmp);
    }
    *out = tmp;
}

void ed_pose_lib_init(EdPoseLib *lib, const char *creature_name) {
    if (!lib) return;
    memset(lib, 0, sizeof(*lib));
    lib->selected = -1;
    at_copy_str(lib->creature, sizeof(lib->creature), creature_name ? creature_name : "");
}

void ed_pose_lib_clear(EdPoseLib *lib) {
    if (!lib) return;
    lib->count = 0u;
    lib->selected = -1;
    lib->dirty = false;
}

int ed_pose_lib_find(const EdPoseLib *lib, const char *name) {
    if (!lib || !name || name[0] == '\0') return -1;
    for (uint32_t i = 0u; i < lib->count && i < ED_POSE_LIB_MAX; ++i) {
        if (at_str_ieq(lib->poses[i].name, name)) return (int)i;
    }
    return -1;
}

int ed_pose_lib_capture_sample(EdPoseLib *lib, const EdPoseSample *sample,
                               uint32_t bone_mask, const char *name) {
    if (!lib || !sample || sample->bone_count == 0u) return -1;
    char clean_name[ED_POSE_NAME_CAP];
    if (name && name[0] != '\0') {
        at_copy_str(clean_name, sizeof(clean_name), name);
    } else {
        snprintf(clean_name, sizeof(clean_name), "Pose %u", lib->count + 1u);
    }

    int idx = ed_pose_lib_find(lib, clean_name);
    if (idx < 0) {
        if (lib->count >= ED_POSE_LIB_MAX) return -1;
        idx = (int)lib->count++;
    }

    uint32_t bc = sample->bone_count <= ED_MAX_BONES ? sample->bone_count : ED_MAX_BONES;
    uint32_t all = at_all_mask(bc);
    uint32_t mask = (bone_mask == 0u) ? all : (bone_mask & all);
    if (mask == 0u) mask = all;

    EdSavedPose *sp = &lib->poses[idx];
    memset(sp, 0, sizeof(*sp));
    at_copy_str(sp->name, sizeof(sp->name), clean_name);
    sp->bone_count = bc;
    sp->bone_mask = mask;
    sp->is_default = 0u;
    for (uint32_t b = 0u; b < bc; ++b) {
        if ((mask & (1u << b)) != 0u) {
            sp->local[b] = sample->local[b];
            at_q_norm(sp->local[b].q);
            sp->local[b].t[3] = 0.0f;
            sp->local[b].s[3] = 1.0f;
            sp->local[b].k[3] = 0.0f;
        } else {
            sp->local[b] = at_key_ident(0u);
        }
    }
    lib->selected = idx;
    lib->dirty = true;
    return idx;
}

int ed_pose_lib_capture(EdPoseLib *lib, const EdRig *rig, uint32_t clip_idx,
                        uint32_t frame, uint32_t bone_mask, const char *name) {
    if (!lib || !rig || rig->bone_count == 0u || clip_idx >= BCR_CLIP_COUNT) return -1;
    EdPoseSample ps;
    ed_rig_eval_frame(rig, clip_idx, frame, &ps);
    return ed_pose_lib_capture_sample(lib, &ps, bone_mask, name);
}

bool ed_pose_lib_remove(EdPoseLib *lib, uint32_t idx) {
    if (!lib || idx >= lib->count) return false;
    if (idx + 1u < lib->count) {
        memmove(&lib->poses[idx], &lib->poses[idx + 1u],
                (size_t)(lib->count - idx - 1u) * sizeof(EdSavedPose));
    }
    --lib->count;
    if (lib->count == 0u) {
        lib->selected = -1;
    } else if (lib->selected >= (int32_t)lib->count) {
        lib->selected = (int32_t)lib->count - 1;
    }
    lib->dirty = true;
    return true;
}

/* Expresses a world-space delta (t_w, euler_xyz_w) inside bone b's bind frame. */
static void at_apply_world_delta(const EdBone *eb, const float t_w[4],
                                 float rx, float ry, float rz,
                                 float sx, float sy, float sz,
                                 EdKeyTrks *out) {
    float rb[4], rbi[4], qw[4], tmp[4];
    at_bone_rest_q(eb, rb);
    at_q_conj(rb, rbi);

    at_q_euler_xyz(rx, ry, rz, qw);
    at_q_mul(rbi, qw, tmp);
    at_q_mul(tmp, rb, out->q);
    at_q_norm(out->q);

    at_q_rot_vec(rbi, t_w, out->t);
    out->t[3] = 0.0f;
    out->s[0] = sx; out->s[1] = sy; out->s[2] = sz; out->s[3] = 1.0f;
}

uint32_t ed_pose_lib_seed_defaults(EdPoseLib *lib, const EdRig *rig) {
    if (!lib || !rig || rig->bone_count == 0u) return 0u;
    if (lib->creature[0] == '\0') {
        at_copy_str(lib->creature, sizeof(lib->creature), at_rig_name(rig));
    }
    const uint32_t bc = rig->bone_count <= ED_MAX_BONES ? rig->bone_count : ED_MAX_BONES;
    const float h = at_rig_height(rig);

    /* Find whether rig has a dedicated pelvis bone (prefer moving pelvis over root). */
    int pelvis_idx = -1;
    for (uint32_t b = 0u; b < bc; ++b) {
        if (ed_retarget_classify_bone(&rig->bones[b]) == ED_RT_PELVIS) {
            pelvis_idx = (int)b;
            break;
        }
    }
    const uint32_t hip_b = (pelvis_idx >= 0) ? (uint32_t)pelvis_idx : rig->topo[0];

    static const char *const kPoseNames[5] = {
        "Rest",
        "Low Crouch",
        "Proud/Roar",
        "Coiled Anticipation",
        "Sharp Recoil"
    };

    uint32_t written = 0u;
    for (uint32_t pi = 0u; pi < 5u; ++pi) {
        EdPoseSample ps;
        memset(&ps, 0, sizeof(ps));
        ps.bone_count = bc;
        ps.valid_mask = at_all_mask(bc);

        for (uint32_t b = 0u; b < bc; ++b) {
            ps.local[b] = at_key_ident(0u);
            if (pi == 0u) continue; /* Rest */

            const EdBone *eb = &rig->bones[b];
            EdRetargetSlot sl = ed_retarget_classify_bone(eb);
            char low[64];
            at_to_lower(eb->name, low, sizeof(low));
            int side = at_detect_side(low, eb);
            float sgn = (side == 2) ? -1.0f : 1.0f;
            bool is_mand = (strstr(low, "mand") != NULL);

            float tw[4] = { 0.0f, 0.0f, 0.0f, 0.0f };
            float rx = 0.0f, ry = 0.0f, rz = 0.0f;
            float sx = 1.0f, sy = 1.0f, sz = 1.0f;

            if (pi == 1u) {
                /* Low Crouch: grounded, coiled low, gaze locked forward. */
                if (b == hip_b) {
                    tw[1] = -0.15f * h; tw[2] = 0.04f * h; rx = 0.14f;
                } else if (sl == ED_RT_SPINE || sl == ED_RT_SPINE2) {
                    rx = 0.16f;
                } else if (sl == ED_RT_CHEST) {
                    rx = 0.10f;
                } else if (sl == ED_RT_NECK || sl == ED_RT_NECK2) {
                    rx = -0.14f;
                } else if (sl == ED_RT_HEAD) {
                    rx = -0.18f;
                } else if (sl == ED_RT_F_UPPER_L || sl == ED_RT_F_UPPER_R) {
                    rx = -0.32f; rz = sgn * 0.08f;
                } else if (sl == ED_RT_F_LOWER_L || sl == ED_RT_F_LOWER_R) {
                    rx = 0.48f;
                } else if (sl == ED_RT_H_UPPER_L || sl == ED_RT_H_UPPER_R) {
                    rx = -0.38f;
                } else if (sl == ED_RT_H_LOWER_L || sl == ED_RT_H_LOWER_R) {
                    rx = 0.56f;
                } else if (sl == ED_RT_H_END_L || sl == ED_RT_H_END_R ||
                           sl == ED_RT_F_END_L || sl == ED_RT_F_END_R) {
                    rx = -0.18f;
                } else if (sl >= ED_RT_TAIL1 && sl <= ED_RT_TAIL4) {
                    rx = 0.18f;
                } else if (sl >= ED_RT_WING1_L && sl <= ED_RT_WING4_R) {
                    rz = -sgn * 0.28f;
                }
            } else if (pi == 2u) {
                /* Proud/Roar: tall chest, head thrown back, jaw wide, wings flared. */
                if (b == hip_b) {
                    tw[1] = 0.05f * h; tw[2] = -0.02f * h; rx = -0.10f;
                } else if (sl == ED_RT_SPINE || sl == ED_RT_SPINE2) {
                    rx = -0.18f;
                } else if (sl == ED_RT_CHEST) {
                    rx = -0.22f; sx = 1.06f; sz = 1.06f;
                } else if (sl == ED_RT_NECK || sl == ED_RT_NECK2) {
                    rx = -0.24f;
                } else if (sl == ED_RT_HEAD) {
                    rx = -0.20f;
                } else if (sl == ED_RT_JAW) {
                    rx = 0.62f;
                } else if (is_mand) {
                    ry = sgn * 0.45f;
                } else if (sl == ED_RT_CLAV_L || sl == ED_RT_CLAV_R) {
                    rz = sgn * 0.14f; ry = -sgn * 0.12f;
                } else if (sl == ED_RT_F_UPPER_L || sl == ED_RT_F_UPPER_R) {
                    rx = -0.20f; rz = sgn * 0.24f;
                } else if (sl >= ED_RT_TAIL1 && sl <= ED_RT_TAIL4) {
                    rx = -0.20f;
                } else if (sl >= ED_RT_WING1_L && sl <= ED_RT_WING4_R) {
                    rz = sgn * 0.42f; ry = -sgn * 0.12f;
                }
            } else if (pi == 3u) {
                /* Coiled Anticipation: pulled back, twisted torso, eyes on target. */
                if (b == hip_b) {
                    tw[1] = -0.11f * h; tw[2] = -0.09f * h; rx = 0.08f; ry = 0.16f;
                } else if (sl == ED_RT_SPINE || sl == ED_RT_SPINE2) {
                    rx = -0.10f; ry = 0.18f; rz = -0.06f;
                } else if (sl == ED_RT_CHEST) {
                    rx = -0.12f; ry = 0.20f;
                } else if (sl == ED_RT_NECK || sl == ED_RT_NECK2) {
                    rx = 0.10f; ry = -0.18f;
                } else if (sl == ED_RT_HEAD) {
                    rx = 0.08f; ry = -0.20f;
                } else if (sl == ED_RT_JAW) {
                    rx = 0.18f;
                } else if (sl == ED_RT_F_UPPER_L || sl == ED_RT_F_UPPER_R) {
                    rx = (side == 2) ? 0.36f : -0.26f; rz = sgn * 0.14f;
                } else if (sl == ED_RT_F_LOWER_L || sl == ED_RT_F_LOWER_R) {
                    rx = -0.34f;
                } else if (sl == ED_RT_H_UPPER_L || sl == ED_RT_H_UPPER_R) {
                    rx = -0.28f;
                } else if (sl == ED_RT_H_LOWER_L || sl == ED_RT_H_LOWER_R) {
                    rx = 0.42f;
                } else if (sl >= ED_RT_TAIL1 && sl <= ED_RT_TAIL4) {
                    ry = -0.24f; rx = 0.08f;
                } else if (sl >= ED_RT_WING1_L && sl <= ED_RT_WING4_R) {
                    rz = sgn * 0.28f; ry = -sgn * 0.22f;
                }
            } else {
                /* Sharp Recoil: snapped back & twisted asymmetrically from impact. */
                if (b == hip_b) {
                    tw[1] = -0.04f * h; tw[2] = -0.12f * h; rx = -0.16f; ry = -0.10f;
                } else if (sl == ED_RT_SPINE || sl == ED_RT_SPINE2) {
                    rx = -0.24f; ry = -0.14f; rz = 0.09f;
                } else if (sl == ED_RT_CHEST) {
                    rx = -0.28f; ry = -0.16f; rz = 0.10f;
                } else if (sl == ED_RT_NECK || sl == ED_RT_NECK2) {
                    rx = -0.22f; rz = -0.10f;
                } else if (sl == ED_RT_HEAD) {
                    rx = -0.26f; ry = 0.14f; rz = -0.14f;
                } else if (sl == ED_RT_JAW) {
                    rx = 0.34f;
                } else if (is_mand) {
                    ry = sgn * 0.28f;
                } else if (sl == ED_RT_F_UPPER_L || sl == ED_RT_F_UPPER_R) {
                    rx = 0.28f; rz = sgn * 0.34f;
                } else if (sl == ED_RT_F_LOWER_L || sl == ED_RT_F_LOWER_R) {
                    rx = -0.22f;
                } else if (sl >= ED_RT_TAIL1 && sl <= ED_RT_TAIL4) {
                    rx = -0.24f; ry = 0.18f;
                } else if (sl >= ED_RT_WING1_L && sl <= ED_RT_WING4_R) {
                    rz = sgn * 0.50f; ry = -sgn * 0.26f;
                }
            }

            at_apply_world_delta(eb, tw, rx, ry, rz, sx, sy, sz, &ps.local[b]);
        }

        int idx = ed_pose_lib_capture_sample(lib, &ps, 0u, kPoseNames[pi]);
        if (idx >= 0) {
            lib->poses[idx].is_default = 1u;
            ++written;
        }
    }
    if (lib->count > 0u) lib->selected = 0;
    lib->dirty = false;
    return written;
}

void ed_pose_lib_default_path(const char *assets_dir, const char *creature_name,
                              char *out, size_t out_cap) {
    if (!out || out_cap == 0u) return;
    const char *base = (assets_dir && assets_dir[0] != '\0') ? assets_dir : "assets";
    const char *nm = (creature_name && creature_name[0] != '\0') ? creature_name : "unknown";
    snprintf(out, out_cap, "%s/creatures/%s/poses.json", base, nm);
}

bool ed_pose_lib_save(const EdPoseLib *lib, const EdRig *rig_opt, const char *path,
                      bool full_fsync, char *err, size_t err_cap) {
    if (!lib || !path || path[0] == '\0') {
        at_set_err(err, err_cap, "invalid arguments to ed_pose_lib_save");
        return false;
    }
    @autoreleasepool {
        NSMutableArray *posesArr = [NSMutableArray arrayWithCapacity:lib->count];
        for (uint32_t i = 0u; i < lib->count && i < ED_POSE_LIB_MAX; ++i) {
            const EdSavedPose *sp = &lib->poses[i];
            uint32_t bc = sp->bone_count <= ED_MAX_BONES ? sp->bone_count : ED_MAX_BONES;
            NSMutableArray *bonesArr = [NSMutableArray arrayWithCapacity:bc];
            for (uint32_t b = 0u; b < bc; ++b) {
                if ((sp->bone_mask & (1u << b)) == 0u) continue;
                const EdKeyTrks *k = &sp->local[b];
                NSMutableDictionary *bd = [@{
                    @"b": @(b),
                    @"t": @[@(at_finite(k->t[0], 0.0f)), @(at_finite(k->t[1], 0.0f)),
                            @(at_finite(k->t[2], 0.0f)), @(0.0f)],
                    @"q": @[@(at_finite(k->q[0], 0.0f)), @(at_finite(k->q[1], 0.0f)),
                            @(at_finite(k->q[2], 0.0f)), @(at_finite(k->q[3], 1.0f))],
                    @"s": @[@(at_finite(k->s[0], 1.0f)), @(at_finite(k->s[1], 1.0f)),
                            @(at_finite(k->s[2], 1.0f)), @(1.0f)],
                    @"k": @[@(at_finite(k->k[0], 0.0f)), @(at_finite(k->k[1], 0.0f)),
                            @(at_finite(k->k[2], 0.0f)), @(0.0f)],
                } mutableCopy];
                if (rig_opt && b < rig_opt->bone_count && rig_opt->bones[b].name[0] != '\0') {
                    NSString *bn = [NSString stringWithUTF8String:rig_opt->bones[b].name];
                    if (bn) bd[@"name"] = bn;
                }
                [bonesArr addObject:bd];
            }
            NSString *pn = [NSString stringWithUTF8String:sp->name] ?: @"Pose";
            [posesArr addObject:@{
                @"name": pn,
                @"bone_count": @(bc),
                @"bone_mask": @(sp->bone_mask),
                @"is_default": @(sp->is_default != 0u),
                @"bones": bonesArr,
            }];
        }
        NSString *cr = [NSString stringWithUTF8String:lib->creature] ?: @"";
        NSDictionary *root = @{
            @"schema": @(ED_POSE_LIB_SCHEMA),
            @"creature": cr,
            @"poses": posesArr,
        };
        return at_write_json_atomic(root, path, full_fsync, err, err_cap);
    }
}

bool ed_pose_lib_load(EdPoseLib *lib, const EdRig *rig_opt, const char *path,
                      char *err, size_t err_cap) {
    if (!lib || !path || path[0] == '\0') {
        at_set_err(err, err_cap, "invalid arguments to ed_pose_lib_load");
        return false;
    }
    @autoreleasepool {
        NSString *nsPath = [NSString stringWithUTF8String:path];
        NSError *nsErr = nil;
        NSData *data = nsPath ? [NSData dataWithContentsOfFile:nsPath options:0 error:&nsErr] : nil;
        if (!data) {
            at_set_err(err, err_cap, "read failed: %s",
                       nsErr.localizedDescription.UTF8String ?: "not found");
            return false;
        }
        id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&nsErr];
        if (![obj isKindOfClass:[NSDictionary class]]) {
            at_set_err(err, err_cap, "invalid poses.json root");
            return false;
        }
        NSDictionary *root = (NSDictionary *)obj;
        NSArray *posesArr = [root[@"poses"] isKindOfClass:[NSArray class]] ? root[@"poses"] : nil;
        if (!posesArr) {
            at_set_err(err, err_cap, "poses.json missing 'poses' array");
            return false;
        }

        const char *cr = [root[@"creature"] isKindOfClass:[NSString class]]
                       ? [(NSString *)root[@"creature"] UTF8String]
                       : (rig_opt ? at_rig_name(rig_opt) : "");
        ed_pose_lib_init(lib, cr);

        static const float kDefT[4] = { 0.0f, 0.0f, 0.0f, 0.0f };
        static const float kDefQ[4] = { 0.0f, 0.0f, 0.0f, 1.0f };
        static const float kDefS[4] = { 1.0f, 1.0f, 1.0f, 1.0f };

        for (id item in posesArr) {
            if (lib->count >= ED_POSE_LIB_MAX) break;
            if (![item isKindOfClass:[NSDictionary class]]) continue;
            NSDictionary *pd = (NSDictionary *)item;
            EdSavedPose *sp = &lib->poses[lib->count];
            memset(sp, 0, sizeof(*sp));
            for (uint32_t b = 0u; b < ED_MAX_BONES; ++b) sp->local[b] = at_key_ident(0u);

            NSString *pn = [pd[@"name"] isKindOfClass:[NSString class]] ? pd[@"name"] : @"Pose";
            at_copy_str(sp->name, sizeof(sp->name), pn.UTF8String);
            uint32_t bc = rig_opt ? rig_opt->bone_count
                        : ([pd[@"bone_count"] isKindOfClass:[NSNumber class]]
                           ? [pd[@"bone_count"] unsignedIntValue] : ED_MAX_BONES);
            if (bc == 0u || bc > ED_MAX_BONES) bc = ED_MAX_BONES;
            sp->bone_count = bc;
            sp->is_default = ([pd[@"is_default"] isKindOfClass:[NSNumber class]] &&
                              [pd[@"is_default"] boolValue]) ? 1u : 0u;

            NSArray *bonesArr = [pd[@"bones"] isKindOfClass:[NSArray class]] ? pd[@"bones"] : nil;
            uint32_t mask = 0u;
            for (id bitem in bonesArr) {
                if (![bitem isKindOfClass:[NSDictionary class]]) continue;
                NSDictionary *bd = (NSDictionary *)bitem;
                int bi = -1;
                if (rig_opt && [bd[@"name"] isKindOfClass:[NSString class]]) {
                    bi = at_find_bone_by_name(rig_opt, [(NSString *)bd[@"name"] UTF8String]);
                }
                if (bi < 0 && [bd[@"b"] isKindOfClass:[NSNumber class]]) {
                    bi = [bd[@"b"] intValue];
                }
                if (bi < 0 || (uint32_t)bi >= bc) continue;
                EdKeyTrks *k = &sp->local[bi];
                *k = at_key_ident(0u);
                at_read_f4(bd[@"t"], k->t, kDefT);
                at_read_f4(bd[@"q"], k->q, kDefQ);
                at_read_f4(bd[@"s"], k->s, kDefS);
                at_read_f4(bd[@"k"], k->k, kDefT);
                k->t[3] = 0.0f; k->s[3] = 1.0f; k->k[3] = 0.0f;
                at_q_norm(k->q);
                mask |= (1u << (uint32_t)bi);
            }
            sp->bone_mask = mask;
            ++lib->count;
        }
        lib->selected = (lib->count > 0u) ? 0 : -1;
        lib->dirty = false;
        return true;
    }
}

void ed_pose_lib_blend_sample(const EdRig *rig, const EdPoseSample *base,
                              const EdSavedPose *target, float w,
                              uint32_t bone_mask, EdPoseSample *out) {
    if (!out) return;
    if (!base || !target) {
        if (base) *out = *base;
        else memset(out, 0, sizeof(*out));
        return;
    }
    EdPoseSample tgt;
    memset(&tgt, 0, sizeof(tgt));
    tgt.bone_count = target->bone_count <= ED_MAX_BONES ? target->bone_count : ED_MAX_BONES;
    tgt.valid_mask = target->bone_mask;
    for (uint32_t b = 0u; b < tgt.bone_count; ++b) tgt.local[b] = target->local[b];

    uint32_t eff = target->bone_mask;
    if (bone_mask != 0u) eff &= bone_mask;
    if (eff == 0u) {
        *out = *base;
        return;
    }
    ed_anim_blend_poses(rig, base, &tgt, w, eff, out);
}

void ed_pose_lib_apply_blend(EdRig *rig, uint32_t clip_idx, uint32_t frame,
                             const EdPoseSample *base_snap, const EdSavedPose *target,
                             float w, uint32_t bone_mask) {
    if (!rig || !target || clip_idx >= BCR_CLIP_COUNT || rig->bone_count == 0u) return;
    if (frame >= rig->clips[clip_idx].frames) return;

    EdPoseSample snap;
    if (base_snap) {
        snap = *base_snap;
    } else {
        ed_rig_eval_frame(rig, clip_idx, frame, &snap);
    }

    uint32_t bc = rig->bone_count <= ED_MAX_BONES ? rig->bone_count : ED_MAX_BONES;
    uint32_t eff = target->bone_mask & at_all_mask(bc);
    if (bone_mask != 0u) eff &= bone_mask;
    if (eff == 0u) return;

    for (uint32_t b = 0u; b < bc; ++b) {
        if ((eff & (1u << b)) == 0u) continue;
        EdKeyTrks blended;
        ed_anim_blend_key(&snap.local[b], &target->local[b], w, &blended);
        ed_rig_set_key(rig, clip_idx, frame, b, &blended, ED_KK_NORMAL);
    }
}

/* -------------------------------------------------------------------------- */
/* 3. 1-Click Smart Keyframe Reducer (Iterative Error-Bounded RDP)            */
/* -------------------------------------------------------------------------- */

EdKeyReduceCfg ed_anim_reduce_default_cfg(void) {
    EdKeyReduceCfg c;
    memset(&c, 0, sizeof(c));
    c.max_pos_err_m     = ED_REDUCE_DEFAULT_POS_M;
    c.max_rot_err_deg   = ED_REDUCE_DEFAULT_ROT_DEG;
    c.max_scale_err     = ED_REDUCE_DEFAULT_SCALE;
    c.bone_mask         = 0u;
    c.preserve_extrema  = true;
    c.preserve_contacts = true;
    c.preserve_locked   = true;
    c.allow_smooth_ease = true;
    c.dry_run           = false;
    return c;
}

typedef struct AtSegErr {
    float    max_norm;
    float    max_pos;
    float    max_rot;
    float    max_scl;
    uint32_t worst_f;
} AtSegErr;

static AtSegErr at_eval_seg_err(const EdKeyTrks *src, uint32_t a, uint32_t b,
                                EdEase ease, float inv_tp, float inv_tr, float inv_ts) {
    AtSegErr res = { 0.0f, 0.0f, 0.0f, 0.0f, a };
    if (b <= a + 1u) return res;
    float cp[4];
    ed_rig_ease_preset_cp(ease, cp);
    float inv_span = 1.0f / (float)(b - a);
    for (uint32_t f = a + 1u; f < b; ++f) {
        float u = (float)(f - a) * inv_span;
        float eu = (ease == ED_EASE_LINEAR) ? u : ed_rig_ease_eval(ease, cp, u);
        EdKeyTrks interp;
        ed_anim_blend_key(&src[a], &src[b], eu, &interp);

        float dx = interp.t[0] - src[f].t[0];
        float dy = interp.t[1] - src[f].t[1];
        float dz = interp.t[2] - src[f].t[2];
        float pe = sqrtf(dx*dx + dy*dy + dz*dz);
        float re = at_q_angle_deg(interp.q, src[f].q);
        float se = fmaxf(fabsf(interp.s[0] - src[f].s[0]),
                         fmaxf(fabsf(interp.s[1] - src[f].s[1]),
                               fabsf(interp.s[2] - src[f].s[2])));
        float ne = fmaxf(pe * inv_tp, fmaxf(re * inv_tr, se * inv_ts));
        if (pe > res.max_pos) res.max_pos = pe;
        if (re > res.max_rot) res.max_rot = re;
        if (se > res.max_scl) res.max_scl = se;
        if (ne > res.max_norm) {
            res.max_norm = ne;
            res.worst_f = f;
        }
    }
    return res;
}

uint32_t ed_anim_reduce_track(const EdKeyTrks *src, uint32_t frames,
                              const bool *must_keep,
                              float max_pos_err_m, float max_rot_err_deg,
                              float max_scale_err,
                              bool *out_keep, EdEase *out_seg_ease,
                              float *out_max_pos_err, float *out_max_rot_err,
                              float *out_max_scale_err) {
    if (out_max_pos_err)   *out_max_pos_err = 0.0f;
    if (out_max_rot_err)   *out_max_rot_err = 0.0f;
    if (out_max_scale_err) *out_max_scale_err = 0.0f;
    if (!src || !out_keep || frames == 0u) return 0u;
    if (frames > ED_RIG_MAX_CLIP_FRAMES) frames = ED_RIG_MAX_CLIP_FRAMES;

    for (uint32_t f = 0u; f < frames; ++f) {
        out_keep[f] = (must_keep && must_keep[f]);
        if (out_seg_ease) out_seg_ease[f] = ED_EASE_LINEAR;
    }
    out_keep[0] = true;
    out_keep[frames - 1u] = true;
    if (frames <= 2u) return frames;

    const float tp = fmaxf(max_pos_err_m,   1e-6f);
    const float tr = fmaxf(max_rot_err_deg, 1e-4f);
    const float ts = fmaxf(max_scale_err,   1e-5f);
    const float inv_tp = 1.0f / tp;
    const float inv_tr = 1.0f / tr;
    const float inv_ts = 1.0f / ts;

    /* Explicit interval stack (no recursion, bounded by frames). */
    uint16_t stk_a[ED_RIG_MAX_CLIP_FRAMES];
    uint16_t stk_b[ED_RIG_MAX_CLIP_FRAMES];
    uint32_t sp = 0u;

    uint32_t prev = 0u;
    for (uint32_t f = 1u; f < frames; ++f) {
        if (out_keep[f]) {
            if (f > prev + 1u && sp < ED_RIG_MAX_CLIP_FRAMES) {
                stk_a[sp] = (uint16_t)prev;
                stk_b[sp] = (uint16_t)f;
                ++sp;
            }
            prev = f;
        }
    }

    while (sp > 0u) {
        --sp;
        uint32_t a = stk_a[sp];
        uint32_t b = stk_b[sp];
        if (b <= a + 1u) continue;

        AtSegErr best = at_eval_seg_err(src, a, b, ED_EASE_LINEAR, inv_tp, inv_tr, inv_ts);
        EdEase best_ease = ED_EASE_LINEAR;
        if (out_seg_ease) {
            AtSegErr sm = at_eval_seg_err(src, a, b, ED_EASE_SMOOTH, inv_tp, inv_tr, inv_ts);
            if (sm.max_norm < best.max_norm) {
                best = sm;
                best_ease = ED_EASE_SMOOTH;
            }
        }

        if (best.max_norm > 1.0f && best.worst_f > a && best.worst_f < b) {
            uint32_t m = best.worst_f;
            out_keep[m] = true;
            if (m > a + 1u && sp < ED_RIG_MAX_CLIP_FRAMES) {
                stk_a[sp] = (uint16_t)a; stk_b[sp] = (uint16_t)m; ++sp;
            }
            if (b > m + 1u && sp < ED_RIG_MAX_CLIP_FRAMES) {
                stk_a[sp] = (uint16_t)m; stk_b[sp] = (uint16_t)b; ++sp;
            }
        } else if (out_seg_ease) {
            out_seg_ease[a] = best_ease;
        }
    }

    /* Final count & exact max error across all kept segments. */
    uint32_t kept = 0u;
    float mp = 0.0f, mr = 0.0f, ms = 0.0f;
    prev = 0u;
    for (uint32_t f = 0u; f < frames; ++f) {
        if (!out_keep[f]) continue;
        ++kept;
        if (f > prev + 1u) {
            EdEase e = out_seg_ease ? out_seg_ease[prev] : ED_EASE_LINEAR;
            AtSegErr se = at_eval_seg_err(src, prev, f, e, inv_tp, inv_tr, inv_ts);
            if (se.max_pos > mp) mp = se.max_pos;
            if (se.max_rot > mr) mr = se.max_rot;
            if (se.max_scl > ms) ms = se.max_scl;
        }
        prev = f;
    }
    if (out_max_pos_err)   *out_max_pos_err = mp;
    if (out_max_rot_err)   *out_max_rot_err = mr;
    if (out_max_scale_err) *out_max_scale_err = ms;
    return kept;
}

static uint32_t at_mark_scalar_extrema(const float *v, uint32_t nf, float min_prom,
                                       bool *out_mark) {
    if (nf < 3u) return 0u;
    float vmin = v[0], vmax = v[0];
    for (uint32_t f = 1u; f < nf; ++f) {
        if (v[f] < vmin) vmin = v[f];
        if (v[f] > vmax) vmax = v[f];
    }
    float range = vmax - vmin;
    float prom = fmaxf(min_prom, 0.20f * range);
    if (range <= prom) return 0u;

    uint32_t added = 0u;
    for (uint32_t f = 1u; f + 1u < nf; ++f) {
        bool is_max = (v[f] > v[f - 1u] && v[f] >= v[f + 1u]);
        bool is_min = (v[f] < v[f - 1u] && v[f] <= v[f + 1u]);
        if (!is_max && !is_min) continue;
        /* Check local prominence over a small window (up to 4 frames each side). */
        uint32_t f0 = (f > 4u) ? (f - 4u) : 0u;
        uint32_t f1 = (f + 4u < nf) ? (f + 4u) : (nf - 1u);
        float l_ext = v[f], r_ext = v[f];
        for (uint32_t i = f0; i < f; ++i) {
            l_ext = is_max ? fminf(l_ext, v[i]) : fmaxf(l_ext, v[i]);
        }
        for (uint32_t i = f + 1u; i <= f1; ++i) {
            r_ext = is_max ? fminf(r_ext, v[i]) : fmaxf(r_ext, v[i]);
        }
        float p = is_max ? fminf(v[f] - l_ext, v[f] - r_ext)
                         : fminf(l_ext - v[f], r_ext - v[f]);
        if (p >= prom && !out_mark[f]) {
            out_mark[f] = true;
            ++added;
        }
    }
    return added;
}

EdKeyReduceStats ed_anim_reduce_clip(EdRig *rig, uint32_t clip_idx,
                                     const EdKeyReduceCfg *cfg_in) {
    EdKeyReduceStats st;
    memset(&st, 0, sizeof(st));
    if (!rig || clip_idx >= BCR_CLIP_COUNT || rig->bone_count == 0u) return st;

    EdClip *c = &rig->clips[clip_idx];
    if (!c->keys || c->frames == 0u) return st;

    EdKeyReduceCfg cfg = cfg_in ? *cfg_in : ed_anim_reduce_default_cfg();
    const uint32_t bc = rig->bone_count <= ED_MAX_BONES ? rig->bone_count : ED_MAX_BONES;
    const uint32_t nf = c->frames <= ED_RIG_MAX_CLIP_FRAMES ? c->frames : ED_RIG_MAX_CLIP_FRAMES;
    const uint32_t all = at_all_mask(bc);
    const uint32_t mask = (cfg.bone_mask == 0u) ? all : (cfg.bone_mask & all);
    if (mask == 0u) return st;

    EdKeyTrks *track = (EdKeyTrks *)calloc(nf, sizeof(EdKeyTrks));
    float *sig_a = (float *)calloc(nf, sizeof(float));
    float *sig_b = (float *)calloc(nf, sizeof(float));
    bool  *contact_grid = cfg.preserve_contacts
                        ? (bool *)calloc((size_t)bc * nf, sizeof(bool)) : NULL;
    if (!track || !sig_a || !sig_b) {
        free(track); free(sig_a); free(sig_b); free(contact_grid);
        return st;
    }

    /* Pre-detect foot contact frames once if requested. */
    if (contact_grid && nf >= 3u) {
        uint32_t foot_bones[ED_MAX_BONES];
        uint32_t foot_cnt = 0u;
        for (uint32_t b = 0u; b < bc; ++b) {
            if ((mask & (1u << b)) != 0u && at_is_foot_bone(rig, b)) {
                foot_bones[foot_cnt++] = b;
            }
        }
        if (foot_cnt > 0u) {
            float *fy = (float *)calloc((size_t)foot_cnt * nf, sizeof(float));
            if (fy) {
                for (uint32_t f = 0u; f < nf; ++f) {
                    EdPoseSample ps;
                    ed_rig_eval_frame(rig, clip_idx, f, &ps);
                    for (uint32_t fi = 0u; fi < foot_cnt; ++fi) {
                        uint32_t b = foot_bones[fi];
                        fy[(size_t)fi * nf + f] = at_foot_posed_y(&rig->bones[b], &ps, b);
                    }
                }
                uint32_t hits[ED_ANIM_MAX_EVENTS];
                for (uint32_t fi = 0u; fi < foot_cnt; ++fi) {
                    uint32_t nh = at_find_foot_contacts(fy + (size_t)fi * nf, nf,
                                                        c->loop != 0u, hits, ED_ANIM_MAX_EVENTS);
                    uint32_t b = foot_bones[fi];
                    for (uint32_t h = 0u; h < nh; ++h) {
                        contact_grid[(size_t)b * nf + hits[h]] = true;
                    }
                }
                free(fy);
            }
        }
        /* Also preserve pin-span endpoints. */
        uint32_t pc = c->pin_count <= ED_MAX_PINS ? c->pin_count : ED_MAX_PINS;
        for (uint32_t pi = 0u; pi < pc; ++pi) {
            uint32_t b = c->pins[pi].bone;
            if (b >= bc) continue;
            if (c->pins[pi].f_start < nf) contact_grid[(size_t)b * nf + c->pins[pi].f_start] = true;
            if (c->pins[pi].f_end   < nf) contact_grid[(size_t)b * nf + c->pins[pi].f_end]   = true;
        }
    }

    bool must_keep[ED_RIG_MAX_CLIP_FRAMES];
    bool is_ext[ED_RIG_MAX_CLIP_FRAMES];
    bool keep[ED_RIG_MAX_CLIP_FRAMES];
    EdEase seg_ease[ED_RIG_MAX_CLIP_FRAMES];

    for (uint32_t b = 0u; b < bc; ++b) {
        if ((mask & (1u << b)) == 0u) continue;
        ++st.bones_processed;

        uint32_t sparse_cnt = 0u;
        for (uint32_t f = 0u; f < nf; ++f) {
            track[f] = c->keys[(size_t)f * bc + b];
            if (f > 0u) at_q_align(track[f].q, track[f - 1u].q);
            if ((track[f].flags & ED_KF_SPARSE) != 0u) ++sparse_cnt;
            must_keep[f] = false;
            is_ext[f] = false;
            if (cfg.preserve_locked && (track[f].flags & ED_KF_LOCK) != 0u) {
                must_keep[f] = true;
            }
            if (contact_grid && contact_grid[(size_t)b * nf + f]) {
                must_keep[f] = true;
                is_ext[f] = true;
            }
        }

        if (cfg.preserve_extrema && nf >= 3u) {
            /* Pick dominant rotation-vector axis & dominant translation axis. */
            float rmin[4] = { 1e9f, 1e9f, 1e9f, 0.0f };
            float rmax[4] = { -1e9f, -1e9f, -1e9f, 0.0f };
            float tmin[4] = { 1e9f, 1e9f, 1e9f, 0.0f };
            float tmax[4] = { -1e9f, -1e9f, -1e9f, 0.0f };
            for (uint32_t f = 0u; f < nf; ++f) {
                float rv[4];
                at_q_to_rotvec(track[f].q, rv);
                for (int ax = 0; ax < 3; ++ax) {
                    if (rv[ax] < rmin[ax]) rmin[ax] = rv[ax];
                    if (rv[ax] > rmax[ax]) rmax[ax] = rv[ax];
                    if (track[f].t[ax] < tmin[ax]) tmin[ax] = track[f].t[ax];
                    if (track[f].t[ax] > tmax[ax]) tmax[ax] = track[f].t[ax];
                }
            }
            int rax = 0, tax = 1;
            if (rmax[1] - rmin[1] > rmax[rax] - rmin[rax]) rax = 1;
            if (rmax[2] - rmin[2] > rmax[rax] - rmin[rax]) rax = 2;
            if (tmax[0] - tmin[0] > tmax[tax] - tmin[tax]) tax = 0;
            if (tmax[2] - tmin[2] > tmax[tax] - tmin[tax]) tax = 2;
            for (uint32_t f = 0u; f < nf; ++f) {
                float rv[4];
                at_q_to_rotvec(track[f].q, rv);
                sig_a[f] = rv[rax] * AT_RAD2DEG;
                sig_b[f] = track[f].t[tax];
            }
            at_mark_scalar_extrema(sig_a, nf, fmaxf(2.0f * cfg.max_rot_err_deg, 1.5f), is_ext);
            at_mark_scalar_extrema(sig_b, nf, fmaxf(2.0f * cfg.max_pos_err_m, 0.008f), is_ext);
            for (uint32_t f = 1u; f + 1u < nf; ++f) {
                if (is_ext[f]) {
                    must_keep[f] = true;
                    ++st.extrema_kept;
                }
            }
        }

        uint32_t before = (sparse_cnt >= 2u) ? sparse_cnt : nf;
        float mp = 0.0f, mr = 0.0f, ms = 0.0f;
        uint32_t after = ed_anim_reduce_track(
            track, nf, must_keep,
            cfg.max_pos_err_m, cfg.max_rot_err_deg, cfg.max_scale_err,
            keep, cfg.allow_smooth_ease ? seg_ease : NULL,
            &mp, &mr, &ms);

        st.per_bone_before[b] = before;
        st.per_bone_after[b]  = after;
        st.keys_before += before;
        st.keys_after  += after;
        if (mp > st.max_pos_err_m)   st.max_pos_err_m = mp;
        if (mr > st.max_rot_err_deg) st.max_rot_err_deg = mr;
        if (ms > st.max_scale_err)   st.max_scale_err = ms;

        if (cfg.dry_run) continue;

        /* Write kept keys as sparse+dirty and re-interpolate removed in-betweens. */
        uint32_t prev = 0u;
        for (uint32_t f = 0u; f < nf; ++f) {
            if (!keep[f]) continue;
            EdKeyTrks *dk = &c->keys[(size_t)f * bc + b];
            uint8_t lock_bit = dk->flags & ED_KF_LOCK;
            *dk = track[f];
            dk->tick = (int32_t)f * ED_ANIM_TPF;
            dk->flags = (uint8_t)(lock_bit | ED_KF_SPARSE | ED_KF_DIRTY);
            dk->interp = ED_INTERP_SLERP;
            dk->ease = (uint8_t)(cfg.allow_smooth_ease ? seg_ease[f] : ED_EASE_LINEAR);
            ed_rig_ease_preset_cp((EdEase)dk->ease, dk->ease_cp);
            if (is_ext[f] && dk->kind == ED_KK_NORMAL) dk->kind = ED_KK_EXTREME;

            if (f > prev + 1u) {
                const EdKeyTrks *ka = &c->keys[(size_t)prev * bc + b];
                const EdKeyTrks *kb = dk;
                float inv_span = 1.0f / (float)(f - prev);
                for (uint32_t m = prev + 1u; m < f; ++m) {
                    float u = (float)(m - prev) * inv_span;
                    float eu = (ka->ease == ED_EASE_LINEAR)
                             ? u : ed_rig_ease_eval((EdEase)ka->ease, ka->ease_cp, u);
                    EdKeyTrks *dm = &c->keys[(size_t)m * bc + b];
                    ed_anim_blend_key(ka, kb, eu, dm);
                    dm->tick = (int32_t)m * ED_ANIM_TPF;
                    /* Clear SPARSE & DIRTY so dopesheet draws only kept keys. */
                    dm->flags = 0u;
                    dm->kind = ED_KK_NORMAL;
                }
            }
            prev = f;
        }
    }

    /* Keep orig_m34 consistent for reduced bones (and descendants) so
     * ed_rig_eval_frame evaluates the simplified in-betweens while untouched
     * bones retain lossless orig_m34 passthrough. */
    if (!cfg.dry_run) {
        if (c->orig_m34) {
            uint32_t prop_mask = mask;
            for (uint32_t ti = 0u; ti < bc; ++ti) {
                uint32_t b = rig->topo[ti];
                if (b >= bc) b = ti;
                int16_t p = rig->bones[b].parent;
                if (p >= 0 && (prop_mask & (1u << (uint32_t)p)) != 0u) {
                    prop_mask |= (1u << b);
                }
            }
            for (uint32_t f = 0u; f < nf; ++f) {
                EdPoseSample ps;
                memset(&ps, 0, sizeof(ps));
                ps.bone_count = bc;
                for (uint32_t b = 0u; b < bc; ++b) {
                    ps.local[b] = c->keys[(size_t)f * bc + b];
                }
                at_fk_from_local(rig, &ps);
                float *orow = c->orig_m34 + (size_t)f * bc * 12u;
                for (uint32_t b = 0u; b < bc; ++b) {
                    if ((prop_mask & (1u << b)) == 0u) continue;
                    memcpy(orow + (size_t)b * 12u, ps.skin[b].r, 12u * sizeof(float));
                }
            }
        }
        c->dirty = 1u;
        rig->clip_dirty_mask |= (1u << clip_idx);
        ed_rig_eval_clip(rig, clip_idx);
    }

    if (st.keys_before > 0u && st.keys_before >= st.keys_after) {
        st.reduction_pct = 100.0f * (float)(st.keys_before - st.keys_after) / (float)st.keys_before;
    }

    free(track);
    free(sig_a);
    free(sig_b);
    free(contact_grid);
    return st;
}

/* -------------------------------------------------------------------------- */
/* 4. Cross-Creature Animation Retargeter                                     */
/* -------------------------------------------------------------------------- */

static float at_rig_hip_height(const EdRig *r) {
    if (!r || r->bone_count == 0u) return 1.0f;
    float ground_y = 0.0f;
    if (isfinite(r->bounds_min[1]) && r->bounds_min[1] < 0.0f) ground_y = r->bounds_min[1];
    for (uint32_t b = 0u; b < r->bone_count && b < ED_MAX_BONES; ++b) {
        if (ed_retarget_classify_bone(&r->bones[b]) == ED_RT_PELVIS) {
            float hy = r->bones[b].head[1] - ground_y;
            if (isfinite(hy) && hy > 0.05f) return hy;
        }
    }
    return fmaxf(0.1f, 0.5f * at_rig_height(r));
}

static void at_retarget_refresh_counts(EdRetargetMap *map, const EdRig *src, const EdRig *dst) {
    uint32_t dbc = dst ? (dst->bone_count <= ED_MAX_BONES ? dst->bone_count : ED_MAX_BONES) : 0u;
    uint32_t sbc = src ? (src->bone_count <= ED_MAX_BONES ? src->bone_count : ED_MAX_BONES) : 0u;
    uint32_t cnt = 0u;
    for (uint32_t d = 0u; d < ED_MAX_BONES; ++d) {
        int16_t s = (d < dbc) ? map->dst_to_src[d] : -1;
        if (s >= 0 && (uint32_t)s < sbc) {
            ++cnt;
            float sl = at_bone_len(&src->bones[s]);
            float dl = at_bone_len(&dst->bones[d]);
            if (sl > 0.01f && dl > 0.01f) {
                map->limb_scale[d] = at_clampf(dl / sl, 0.1f, 10.0f);
            } else {
                map->limb_scale[d] = map->hip_scale;
            }
        } else {
            map->dst_to_src[d] = -1;
            map->limb_scale[d] = map->hip_scale;
        }
    }
    map->mapped_count = cnt;
}

uint32_t ed_retarget_auto_map(const EdRig *src, const EdRig *dst, EdRetargetMap *out) {
    if (!out) return 0u;
    memset(out, 0, sizeof(*out));
    for (uint32_t i = 0u; i < ED_MAX_BONES; ++i) {
        out->dst_to_src[i] = -1;
        out->limb_scale[i] = 1.0f;
    }
    out->hip_scale = 1.0f;
    out->transfer_root_trans = true;
    out->transfer_limb_trans = false;
    out->transfer_scale = false;
    out->preserve_sparse = true;

    if (!src || !dst || src->bone_count == 0u || dst->bone_count == 0u) return 0u;
    uint32_t sbc = src->bone_count <= ED_MAX_BONES ? src->bone_count : ED_MAX_BONES;
    uint32_t dbc = dst->bone_count <= ED_MAX_BONES ? dst->bone_count : ED_MAX_BONES;

    int16_t slot_to_src[ED_RT_SLOT_COUNT];
    for (uint32_t i = 0u; i < (uint32_t)ED_RT_SLOT_COUNT; ++i) slot_to_src[i] = -1;

    for (uint32_t s = 0u; s < sbc; ++s) {
        EdRetargetSlot sl = ed_retarget_classify_bone(&src->bones[s]);
        out->src_slot[s] = (uint8_t)sl;
        if (sl != ED_RT_NONE && slot_to_src[sl] < 0) {
            slot_to_src[sl] = (int16_t)s;
        }
    }

    uint32_t src_used = 0u;
    /* Pass 1: semantic slot match. */
    for (uint32_t d = 0u; d < dbc; ++d) {
        EdRetargetSlot sl = ed_retarget_classify_bone(&dst->bones[d]);
        out->dst_slot[d] = (uint8_t)sl;
        if (sl != ED_RT_NONE && slot_to_src[sl] >= 0) {
            int16_t s = slot_to_src[sl];
            if ((src_used & (1u << (uint32_t)s)) == 0u) {
                out->dst_to_src[d] = s;
                src_used |= (1u << (uint32_t)s);
            }
        }
    }

    /* Pass 2: exact case-insensitive name match for remaining unmapped bones. */
    for (uint32_t d = 0u; d < dbc; ++d) {
        if (out->dst_to_src[d] >= 0) continue;
        for (uint32_t s = 0u; s < sbc; ++s) {
            if ((src_used & (1u << s)) != 0u) continue;
            if (at_str_ieq(dst->bones[d].name, src->bones[s].name)) {
                out->dst_to_src[d] = (int16_t)s;
                src_used |= (1u << s);
                break;
            }
        }
    }

    float sh = at_rig_hip_height(src);
    float dh = at_rig_hip_height(dst);
    out->hip_scale = at_clampf(dh / fmaxf(sh, 0.05f), 0.1f, 10.0f);
    at_retarget_refresh_counts(out, src, dst);
    return out->mapped_count;
}

void ed_retarget_set_pair(EdRetargetMap *map, const EdRig *src, const EdRig *dst,
                          uint32_t dst_bone, int16_t src_bone) {
    if (!map || dst_bone >= ED_MAX_BONES) return;
    if (dst && dst_bone >= dst->bone_count) return;
    if (src_bone < 0 || (src && (uint32_t)src_bone >= src->bone_count)) {
        map->dst_to_src[dst_bone] = -1;
    } else {
        map->dst_to_src[dst_bone] = src_bone;
    }
    map->manual_mask |= (1u << dst_bone);
    at_retarget_refresh_counts(map, src, dst);
}

void ed_retarget_clear_override(EdRetargetMap *map, const EdRig *src,
                                const EdRig *dst, uint32_t dst_bone) {
    if (!map || dst_bone >= ED_MAX_BONES) return;
    EdRetargetMap fresh;
    ed_retarget_auto_map(src, dst, &fresh);
    map->dst_to_src[dst_bone] = fresh.dst_to_src[dst_bone];
    map->manual_mask &= ~(1u << dst_bone);
    at_retarget_refresh_counts(map, src, dst);
}

void ed_retarget_free_clip(EdClip *clip) {
    if (!clip) return;
    free(clip->keys);
    free(clip->orig_m34);
    free(clip->baked_f16);
    for (uint32_t li = 0u; li < ED_MAX_LAYERS; ++li) {
        free(clip->layers[li].keys);
    }
    memset(clip, 0, sizeof(*clip));
}

bool ed_retarget_clip(const EdRig *src, uint32_t src_clip_idx,
                      const EdRig *dst, const EdRetargetMap *map_in,
                      EdClip *out_clip, char *err, size_t err_cap) {
    if (!out_clip) {
        at_set_err(err, err_cap, "NULL out_clip");
        return false;
    }
    memset(out_clip, 0, sizeof(*out_clip));
    if (!src || !dst || src->bone_count == 0u || dst->bone_count == 0u ||
        src_clip_idx >= BCR_CLIP_COUNT) {
        at_set_err(err, err_cap, "invalid source/target rig or clip index");
        return false;
    }
    const EdClip *sc = &src->clips[src_clip_idx];
    if (sc->frames == 0u || !sc->keys) {
        at_set_err(err, err_cap, "source clip '%s' is empty", sc->name);
        return false;
    }

    EdRetargetMap auto_map;
    const EdRetargetMap *map = map_in;
    if (!map) {
        ed_retarget_auto_map(src, dst, &auto_map);
        map = &auto_map;
    }

    const uint32_t sbc = src->bone_count <= ED_MAX_BONES ? src->bone_count : ED_MAX_BONES;
    const uint32_t dbc = dst->bone_count <= ED_MAX_BONES ? dst->bone_count : ED_MAX_BONES;
    const uint32_t nf  = sc->frames <= ED_RIG_MAX_CLIP_FRAMES ? sc->frames : ED_RIG_MAX_CLIP_FRAMES;
    const float hscale = (map->scale_override > 0.01f) ? map->scale_override
                       : at_clampf(at_finite(map->hip_scale, 1.0f), 0.1f, 10.0f);

    EdKeyTrks *keys = (EdKeyTrks *)calloc((size_t)nf * dbc, sizeof(EdKeyTrks));
    uint16_t  *bf16 = (uint16_t *)calloc((size_t)nf * dbc * 12u, sizeof(uint16_t));
    if (!keys || !bf16) {
        free(keys);
        free(bf16);
        at_set_err(err, err_cap, "out of memory allocating retargeted clip");
        return false;
    }

    /* Cache normalized bind-model rest quaternions for src and dst. */
    float src_rb[ED_MAX_BONES][4], src_rbi[ED_MAX_BONES][4];
    float dst_rb[ED_MAX_BONES][4], dst_rbi[ED_MAX_BONES][4];
    for (uint32_t s = 0u; s < sbc; ++s) {
        at_bone_rest_q(&src->bones[s], src_rb[s]);
        at_q_conj(src_rb[s], src_rbi[s]);
    }
    for (uint32_t d = 0u; d < dbc; ++d) {
        at_bone_rest_q(&dst->bones[d], dst_rb[d]);
        at_q_conj(dst_rb[d], dst_rbi[d]);
    }

    for (uint32_t f = 0u; f < nf; ++f) {
        EdPoseSample sp;
        ed_rig_eval_frame(src, src_clip_idx, f, &sp);

        /* Accumulate source world-space skin rotation Q_skin_src[s] in topo order:
         * Q_skin_src[s] = Q_skin_src[p] * (R_b * Q_delta_s * R_b^-1). */
        float q_skin_src[ED_MAX_BONES][4];
        for (uint32_t s = 0u; s < sbc; ++s) at_q_ident(q_skin_src[s]);
        for (uint32_t ti = 0u; ti < sbc; ++ti) {
            uint32_t s = src->topo[ti];
            if (s >= sbc) s = ti;
            float tmp[4], dw[4];
            at_q_mul(src_rb[s], sp.local[s].q, tmp);
            at_q_mul(tmp, src_rbi[s], dw);
            at_q_norm(dw);
            int16_t ps = src->bones[s].parent;
            if (ps >= 0 && (uint32_t)ps < sbc) {
                at_q_mul(q_skin_src[ps], dw, q_skin_src[s]);
                at_q_norm(q_skin_src[s]);
            } else {
                memcpy(q_skin_src[s], dw, sizeof(dw));
            }
        }

        /* Solve target local delta Q_delta_dst[d] in topo order so intermediate
         * skipped bones (e.g. neck2, hock) are absorbed cleanly with zero drift:
         * Q_delta_dst[d] = R_bd^-1 * (Q_skin_dst[pd]^-1 * Q_skin_src[s]) * R_bd. */
        float q_skin_dst[ED_MAX_BONES][4];
        for (uint32_t d = 0u; d < dbc; ++d) at_q_ident(q_skin_dst[d]);

        for (uint32_t ti = 0u; ti < dbc; ++ti) {
            uint32_t d = dst->topo[ti];
            if (d >= dbc) d = ti;
            int16_t pd = dst->bones[d].parent;
            int16_t s = map->dst_to_src[d];
            EdKeyTrks *dk = &keys[(size_t)f * dbc + d];
            *dk = at_key_ident(f);

            if (s >= 0 && (uint32_t)s < sbc) {
                float rel_w[4];
                if (pd >= 0 && (uint32_t)pd < dbc) {
                    float qpi[4];
                    at_q_conj(q_skin_dst[pd], qpi);
                    at_q_mul(qpi, q_skin_src[s], rel_w);
                } else {
                    memcpy(rel_w, q_skin_src[s], sizeof(rel_w));
                }
                float tmp[4];
                at_q_mul(dst_rbi[d], rel_w, tmp);
                at_q_mul(tmp, dst_rb[d], dk->q);
                at_q_norm(dk->q);
                if (f > 0u) {
                    at_q_align(dk->q, keys[(size_t)(f - 1u) * dbc + d].q);
                }
                memcpy(q_skin_dst[d], q_skin_src[s], 16u);

                /* Translation transfer with rest-pose basis & height/limb scaling. */
                EdRetargetSlot dsl = (EdRetargetSlot)map->dst_slot[d];
                bool is_root_or_hip = (pd < 0 || dsl == ED_RT_ROOT || dsl == ED_RT_PELVIS);
                if ((is_root_or_hip && map->transfer_root_trans) ||
                    (!is_root_or_hip && map->transfer_limb_trans)) {
                    float sc_t = is_root_or_hip ? hscale
                               : ((map->scale_override > 0.01f) ? map->scale_override
                                  : at_clampf(at_finite(map->limb_scale[d], hscale), 0.1f, 10.0f));
                    float tw[4];
                    at_q_rot_vec(src_rb[s], sp.local[s].t, tw);
                    tw[0] *= sc_t; tw[1] *= sc_t; tw[2] *= sc_t; tw[3] = 0.0f;
                    at_q_rot_vec(dst_rbi[d], tw, dk->t);
                    dk->t[3] = 0.0f;
                }

                if (map->transfer_scale) {
                    dk->s[0] = at_finite(sp.local[s].s[0], 1.0f);
                    dk->s[1] = at_finite(sp.local[s].s[1], 1.0f);
                    dk->s[2] = at_finite(sp.local[s].s[2], 1.0f);
                    dk->s[3] = 1.0f;
                }

                const EdKeyTrks *sk = &sc->keys[(size_t)f * sbc + (uint32_t)s];
                dk->ease = sk->ease;
                memcpy(dk->ease_cp, sk->ease_cp, sizeof(dk->ease_cp));
                dk->kind = sk->kind;
                if (map->preserve_sparse) {
                    if ((sk->flags & ED_KF_SPARSE) != 0u || f == 0u || f + 1u == nf) {
                        dk->flags = (uint8_t)(ED_KF_SPARSE | ED_KF_DIRTY);
                    }
                } else {
                    dk->flags = (uint8_t)(ED_KF_SPARSE | ED_KF_DIRTY);
                }
            } else if (pd >= 0 && (uint32_t)pd < dbc) {
                memcpy(q_skin_dst[d], q_skin_dst[pd], 16u);
            }
        }
    }

    at_copy_str(out_clip->name, sizeof(out_clip->name), sc->name);
    out_clip->frames         = nf;
    out_clip->fps            = (isfinite(sc->fps) && sc->fps > 0.1f) ? sc->fps : 24.0f;
    out_clip->loop           = sc->loop;
    out_clip->dirty          = 1u;
    out_clip->rot_view       = sc->rot_view;
    out_clip->layer_count    = 1u;
    out_clip->keys           = keys;
    out_clip->orig_m34       = NULL; /* clean editable clip */
    out_clip->baked_f16      = bf16;
    out_clip->mod_speed      = 1.0f;
    out_clip->mod_exaggerate = 1.0f;
    out_clip->treadmill_vel[0] = sc->treadmill_vel[0] * hscale;
    out_clip->treadmill_vel[1] = sc->treadmill_vel[1] * hscale;
    out_clip->treadmill_vel[2] = sc->treadmill_vel[2] * hscale;
    out_clip->treadmill_vel[3] = 0.0f;

    at_copy_str(out_clip->layers[0].name, sizeof(out_clip->layers[0].name), "Base");
    out_clip->layers[0].bone_mask = at_all_mask(dbc);
    out_clip->layers[0].weight    = 1.0f;
    out_clip->layers[0].kind      = ED_LAYER_KIND_BASE;
    return true;
}

bool ed_retarget_apply_to_rig(const EdRig *src, uint32_t src_clip_idx,
                              EdRig *dst, uint32_t dst_clip_idx,
                              const EdRetargetMap *map,
                              char *err, size_t err_cap) {
    if (!dst || dst_clip_idx >= BCR_CLIP_COUNT) {
        at_set_err(err, err_cap, "invalid destination clip");
        return false;
    }
    EdClip tmp;
    if (!ed_retarget_clip(src, src_clip_idx, dst, map, &tmp, err, err_cap)) {
        return false;
    }
    /* Keep destination slot name if it already had one (idle/run/attack/hit). */
    if (dst->clips[dst_clip_idx].name[0] != '\0') {
        at_copy_str(tmp.name, sizeof(tmp.name), dst->clips[dst_clip_idx].name);
    }
    ed_retarget_free_clip(&dst->clips[dst_clip_idx]);
    dst->clips[dst_clip_idx] = tmp;
    dst->clip_dirty_mask |= (1u << dst_clip_idx);
    ed_rig_eval_clip(dst, dst_clip_idx);
    return true;
}

/* -------------------------------------------------------------------------- */
/* 5. Animation Event Markers & Crossfade Preview                             */
/* -------------------------------------------------------------------------- */

static const char *const kEvtKindNames[ED_EVT_KIND_COUNT] = {
    "FOOTSTEP", "STRIKE", "ROAR", "VFX_BURST", "WING_FLAP", "WHOOSH", "CUSTOM"
};

const char *ed_anim_event_kind_name(EdAnimEventKind kind) {
    return ((uint32_t)kind < (uint32_t)ED_EVT_KIND_COUNT) ? kEvtKindNames[kind] : "CUSTOM";
}

bool ed_anim_event_parse_kind(const char *s, EdAnimEventKind *out_kind) {
    if (!s || !out_kind) return false;
    for (uint32_t i = 0u; i < (uint32_t)ED_EVT_KIND_COUNT; ++i) {
        if (at_str_ieq(s, kEvtKindNames[i])) {
            *out_kind = (EdAnimEventKind)i;
            return true;
        }
    }
    return false;
}

uint32_t ed_anim_event_kind_color(EdAnimEventKind kind) {
    switch (kind) {
        case ED_EVT_FOOTSTEP:  return ED_COL_BONE_PIN;
        case ED_EVT_STRIKE:    return ED_COL_ERR;
        case ED_EVT_ROAR:      return ED_COL_GOLD;
        case ED_EVT_VFX_BURST: return ED_COL_BONE_SPRING;
        case ED_EVT_WING_FLAP: return ED_COL_ACCENT;
        case ED_EVT_WHOOSH:    return ED_COL_OK;
        case ED_EVT_CUSTOM:
        default:               return ED_COL_TEXT_SECONDARY;
    }
}

void ed_anim_events_init(EdAnimEventSet *set, const char *creature_name) {
    if (!set) return;
    memset(set, 0, sizeof(*set));
    at_copy_str(set->creature, sizeof(set->creature), creature_name ? creature_name : "");
}

static int at_evt_cmp(const EdAnimEvent *a, const EdAnimEvent *b) {
    if (a->frame != b->frame) return (a->frame < b->frame) ? -1 : 1;
    if (a->kind  != b->kind)  return (a->kind  < b->kind)  ? -1 : 1;
    if (a->bone_idx != b->bone_idx) return (a->bone_idx < b->bone_idx) ? -1 : 1;
    return strcmp(a->label, b->label);
}

void ed_anim_events_sort(EdClipEvents *ce) {
    if (!ce || ce->count <= 1u) return;
    uint32_t n = ce->count <= ED_ANIM_MAX_EVENTS ? ce->count : ED_ANIM_MAX_EVENTS;
    for (uint32_t i = 1u; i < n; ++i) {
        EdAnimEvent key = ce->items[i];
        uint32_t j = i;
        while (j > 0u && at_evt_cmp(&key, &ce->items[j - 1u]) < 0) {
            ce->items[j] = ce->items[j - 1u];
            --j;
        }
        ce->items[j] = key;
    }
}

int ed_anim_events_add(EdClipEvents *ce, uint32_t frame, EdAnimEventKind kind,
                       uint8_t bone_idx, const char *label) {
    if (!ce || ce->count >= ED_ANIM_MAX_EVENTS) return -1;
    if ((uint32_t)kind >= (uint32_t)ED_EVT_KIND_COUNT) kind = ED_EVT_CUSTOM;
    if (bone_idx >= ED_MAX_BONES) bone_idx = ED_ANIM_EVENT_NO_BONE;

    EdAnimEvent ev;
    memset(&ev, 0, sizeof(ev));
    ev.frame = frame;
    ev.kind = (uint8_t)kind;
    ev.bone_idx = bone_idx;
    if (label && label[0] != '\0') {
        at_copy_str(ev.label, sizeof(ev.label), label);
    } else {
        at_copy_str(ev.label, sizeof(ev.label), ed_anim_event_kind_name(kind));
    }

    uint32_t pos = ce->count;
    while (pos > 0u && at_evt_cmp(&ev, &ce->items[pos - 1u]) < 0) {
        ce->items[pos] = ce->items[pos - 1u];
        --pos;
    }
    ce->items[pos] = ev;
    ++ce->count;
    return (int)pos;
}

bool ed_anim_events_remove(EdClipEvents *ce, uint32_t idx) {
    if (!ce || idx >= ce->count) return false;
    if (idx + 1u < ce->count) {
        memmove(&ce->items[idx], &ce->items[idx + 1u],
                (size_t)(ce->count - idx - 1u) * sizeof(EdAnimEvent));
    }
    --ce->count;
    return true;
}

void ed_anim_events_clear_kind(EdClipEvents *ce, EdAnimEventKind kind) {
    if (!ce) return;
    uint32_t w = 0u;
    for (uint32_t i = 0u; i < ce->count && i < ED_ANIM_MAX_EVENTS; ++i) {
        if (ce->items[i].kind != (uint8_t)kind) {
            ce->items[w++] = ce->items[i];
        }
    }
    ce->count = w;
}

void ed_anim_events_default_path(const char *assets_dir, const char *creature_name,
                                 char *out, size_t out_cap) {
    if (!out || out_cap == 0u) return;
    const char *base = (assets_dir && assets_dir[0] != '\0') ? assets_dir : "assets";
    const char *nm = (creature_name && creature_name[0] != '\0') ? creature_name : "unknown";
    snprintf(out, out_cap, "%s/creatures/%s/events.json", base, nm);
}

static const char *at_clip_slot_name(const EdRig *rig_opt, uint32_t ci) {
    static const char *const kDef[BCR_CLIP_COUNT] = { "idle", "run", "attack", "hit" };
    if (rig_opt && ci < BCR_CLIP_COUNT && rig_opt->clips[ci].name[0] != '\0') {
        return rig_opt->clips[ci].name;
    }
    return (ci < BCR_CLIP_COUNT) ? kDef[ci] : "clip";
}

bool ed_anim_events_save(const EdAnimEventSet *set, const EdRig *rig_opt,
                         const char *path, bool full_fsync, char *err, size_t err_cap) {
    if (!set || !path || path[0] == '\0') {
        at_set_err(err, err_cap, "invalid arguments to ed_anim_events_save");
        return false;
    }
    @autoreleasepool {
        NSMutableArray *clipsArr = [NSMutableArray arrayWithCapacity:BCR_CLIP_COUNT];
        for (uint32_t ci = 0u; ci < BCR_CLIP_COUNT; ++ci) {
            const EdClipEvents *ce = &set->clips[ci];
            NSMutableArray *evArr = [NSMutableArray arrayWithCapacity:ce->count];
            for (uint32_t i = 0u; i < ce->count && i < ED_ANIM_MAX_EVENTS; ++i) {
                const EdAnimEvent *ev = &ce->items[i];
                NSString *kn = [NSString stringWithUTF8String:ed_anim_event_kind_name((EdAnimEventKind)ev->kind)] ?: @"CUSTOM";
                NSString *lb = [NSString stringWithUTF8String:ev->label] ?: @"";
                NSMutableDictionary *ed = [@{
                    @"frame": @(ev->frame),
                    @"kind": kn,
                    @"bone_idx": (ev->bone_idx < ED_MAX_BONES) ? @(ev->bone_idx) : @(-1),
                    @"label": lb,
                } mutableCopy];
                if (rig_opt && ev->bone_idx < rig_opt->bone_count &&
                    rig_opt->bones[ev->bone_idx].name[0] != '\0') {
                    NSString *bn = [NSString stringWithUTF8String:rig_opt->bones[ev->bone_idx].name];
                    if (bn) ed[@"bone"] = bn;
                }
                [evArr addObject:ed];
            }
            NSString *cn = [NSString stringWithUTF8String:at_clip_slot_name(rig_opt, ci)] ?: @"clip";
            [clipsArr addObject:@{
                @"index": @(ci),
                @"name": cn,
                @"events": evArr,
            }];
        }
        NSString *cr = [NSString stringWithUTF8String:set->creature] ?: @"";
        NSDictionary *root = @{
            @"schema": @(ED_ANIM_EVENTS_SCHEMA),
            @"creature": cr,
            @"clips": clipsArr,
        };
        return at_write_json_atomic(root, path, full_fsync, err, err_cap);
    }
}

bool ed_anim_events_load(EdAnimEventSet *set, const EdRig *rig_opt,
                         const char *path, char *err, size_t err_cap) {
    if (!set || !path || path[0] == '\0') {
        at_set_err(err, err_cap, "invalid arguments to ed_anim_events_load");
        return false;
    }
    @autoreleasepool {
        NSString *nsPath = [NSString stringWithUTF8String:path];
        NSError *nsErr = nil;
        NSData *data = nsPath ? [NSData dataWithContentsOfFile:nsPath options:0 error:&nsErr] : nil;
        if (!data) {
            at_set_err(err, err_cap, "read failed: %s",
                       nsErr.localizedDescription.UTF8String ?: "not found");
            return false;
        }
        id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&nsErr];
        if (![obj isKindOfClass:[NSDictionary class]]) {
            at_set_err(err, err_cap, "invalid events.json root");
            return false;
        }
        NSDictionary *root = (NSDictionary *)obj;
        NSArray *clipsArr = [root[@"clips"] isKindOfClass:[NSArray class]] ? root[@"clips"] : nil;
        if (!clipsArr) {
            at_set_err(err, err_cap, "events.json missing 'clips' array");
            return false;
        }

        const char *cr = [root[@"creature"] isKindOfClass:[NSString class]]
                       ? [(NSString *)root[@"creature"] UTF8String]
                       : (rig_opt ? at_rig_name(rig_opt) : "");
        ed_anim_events_init(set, cr);

        for (id citem in clipsArr) {
            if (![citem isKindOfClass:[NSDictionary class]]) continue;
            NSDictionary *cd = (NSDictionary *)citem;
            int ci = -1;
            if ([cd[@"index"] isKindOfClass:[NSNumber class]]) {
                ci = [cd[@"index"] intValue];
            } else if ([cd[@"name"] isKindOfClass:[NSString class]]) {
                const char *cn = [(NSString *)cd[@"name"] UTF8String];
                for (uint32_t k = 0u; k < BCR_CLIP_COUNT; ++k) {
                    if (at_str_ieq(cn, at_clip_slot_name(rig_opt, k))) { ci = (int)k; break; }
                }
            }
            if (ci < 0 || (uint32_t)ci >= BCR_CLIP_COUNT) continue;
            NSArray *evArr = [cd[@"events"] isKindOfClass:[NSArray class]] ? cd[@"events"] : nil;
            for (id eitem in evArr) {
                if (![eitem isKindOfClass:[NSDictionary class]]) continue;
                NSDictionary *ed = (NSDictionary *)eitem;
                uint32_t frame = [ed[@"frame"] isKindOfClass:[NSNumber class]]
                               ? [ed[@"frame"] unsignedIntValue] : 0u;
                EdAnimEventKind kind = ED_EVT_CUSTOM;
                if ([ed[@"kind"] isKindOfClass:[NSString class]]) {
                    (void)ed_anim_event_parse_kind([(NSString *)ed[@"kind"] UTF8String], &kind);
                } else if ([ed[@"kind"] isKindOfClass:[NSNumber class]]) {
                    uint32_t kv = [ed[@"kind"] unsignedIntValue];
                    if (kv < (uint32_t)ED_EVT_KIND_COUNT) kind = (EdAnimEventKind)kv;
                }
                int bi = -1;
                if (rig_opt && [ed[@"bone"] isKindOfClass:[NSString class]]) {
                    bi = at_find_bone_by_name(rig_opt, [(NSString *)ed[@"bone"] UTF8String]);
                }
                if (bi < 0 && [ed[@"bone_idx"] isKindOfClass:[NSNumber class]]) {
                    bi = [ed[@"bone_idx"] intValue];
                }
                uint8_t bidx = (bi >= 0 && (uint32_t)bi < ED_MAX_BONES)
                             ? (uint8_t)bi : ED_ANIM_EVENT_NO_BONE;
                const char *lb = [ed[@"label"] isKindOfClass:[NSString class]]
                               ? [(NSString *)ed[@"label"] UTF8String] : NULL;
                (void)ed_anim_events_add(&set->clips[ci], frame, kind, bidx, lb);
            }
        }
        set->dirty = false;
        return true;
    }
}

uint32_t ed_anim_events_auto_footsteps(const EdRig *rig, uint32_t clip_idx,
                                       EdClipEvents *out_events, bool replace_existing) {
    if (!rig || !out_events || clip_idx >= BCR_CLIP_COUNT || rig->bone_count == 0u) return 0u;
    const EdClip *c = &rig->clips[clip_idx];
    if (c->frames < 3u || !c->keys) return 0u;

    if (replace_existing) {
        ed_anim_events_clear_kind(out_events, ED_EVT_FOOTSTEP);
    }

    uint32_t bc = rig->bone_count <= ED_MAX_BONES ? rig->bone_count : ED_MAX_BONES;
    uint32_t nf = c->frames <= ED_RIG_MAX_CLIP_FRAMES ? c->frames : ED_RIG_MAX_CLIP_FRAMES;
    uint32_t feet[ED_MAX_BONES];
    uint32_t foot_cnt = 0u;
    for (uint32_t b = 0u; b < bc; ++b) {
        if (at_is_foot_bone(rig, b)) feet[foot_cnt++] = b;
    }
    if (foot_cnt == 0u) return 0u;

    float *fy = (float *)calloc((size_t)foot_cnt * nf, sizeof(float));
    if (!fy) return 0u;

    for (uint32_t f = 0u; f < nf; ++f) {
        EdPoseSample ps;
        ed_rig_eval_frame(rig, clip_idx, f, &ps);
        for (uint32_t fi = 0u; fi < foot_cnt; ++fi) {
            uint32_t b = feet[fi];
            fy[(size_t)fi * nf + f] = at_foot_posed_y(&rig->bones[b], &ps, b);
        }
    }

    uint32_t added = 0u;
    uint32_t hits[ED_ANIM_MAX_EVENTS];
    for (uint32_t fi = 0u; fi < foot_cnt; ++fi) {
        uint32_t b = feet[fi];
        uint32_t nh = at_find_foot_contacts(fy + (size_t)fi * nf, nf,
                                            c->loop != 0u, hits, ED_ANIM_MAX_EVENTS);
        for (uint32_t h = 0u; h < nh; ++h) {
            if (ed_anim_events_add(out_events, hits[h], ED_EVT_FOOTSTEP,
                                   (uint8_t)b, rig->bones[b].name) >= 0) {
                ++added;
            }
        }
    }

    free(fy);
    return added;
}

bool ed_anim_crossfade_preview(const EdRig *rig,
                               uint32_t clip_a, float frame_a,
                               uint32_t clip_b, float frame_b,
                               float alpha, uint32_t bone_mask,
                               EdPoseSample *out) {
    if (!rig || !out || rig->bone_count == 0u ||
        clip_a >= BCR_CLIP_COUNT || clip_b >= BCR_CLIP_COUNT) {
        return false;
    }
    EdPoseSample pa, pb;
    ed_rig_eval_pose_at(rig, clip_a, frame_a, &pa);
    ed_rig_eval_pose_at(rig, clip_b, frame_b, &pb);
    ed_anim_blend_poses(rig, &pa, &pb, alpha, bone_mask, out);
    return true;
}

/* -------------------------------------------------------------------------- */
/* 6. Compact Embeddable `ed_ui` Panel Section                                */
/* -------------------------------------------------------------------------- */

void ed_anim_tools_init(EdAnimToolsState *st) {
    if (!st) return;
    memset(st, 0, sizeof(*st));
    st->poses.selected = -1;
    st->reduce_cfg = ed_anim_reduce_default_cfg();
    st->rt_loaded_arch = -1;
    st->rt_src_clip = (int32_t)ED_RIG_CLIP_RUN;
    st->xfade_clip_b = (int32_t)ED_RIG_CLIP_RUN;
    st->xfade_alpha = 0.5f;
}

void ed_anim_tools_shutdown(EdAnimToolsState *st) {
    if (!st) return;
    if (st->rt_src_loaded) {
        ed_rig_free(&st->rt_src_rig);
        st->rt_src_loaded = false;
        st->rt_loaded_arch = -1;
    }
}

void ed_anim_tools_sync_rig(EdAnimToolsState *st, const EdRig *rig, const char *assets_dir) {
    if (!st || !rig || rig->bone_count == 0u) return;
    const char *nm = at_rig_name(rig);
    if (strcmp(st->loaded_creature, nm) == 0) return;

    at_copy_str(st->loaded_creature, sizeof(st->loaded_creature), nm);
    st->blend_pct = 0.0f;
    st->blend_dragging = false;
    st->has_last_reduce = false;
    st->rt_map_valid = false;
    st->rt_dst_bone_sel = 0;
    st->status[0] = '\0';
    st->status_is_err = false;

    char path[512], err[128];
    ed_pose_lib_default_path(assets_dir, nm, path, sizeof(path));
    if (!ed_pose_lib_load(&st->poses, rig, path, err, sizeof(err))) {
        ed_pose_lib_init(&st->poses, nm);
        (void)ed_pose_lib_seed_defaults(&st->poses, rig);
    }

    ed_anim_events_default_path(assets_dir, nm, path, sizeof(path));
    if (!ed_anim_events_load(&st->events, rig, path, err, sizeof(err))) {
        ed_anim_events_init(&st->events, nm);
    }

    /* Default retarget source to a different archetype. */
    if ((uint32_t)st->rt_src_arch == rig->arch) {
        st->rt_src_arch = (int32_t)((rig->arch + 1u) % ED_MAX_ARCHES);
    }
}

static EdAnimToolsAction at_draw_poses_tab(EdAnimToolsState *st, const EdAnimToolsCtx *ctx) {
    EdAnimToolsAction act = ED_AT_ACT_NONE;
    EdRig *rig = ctx->rig;
    const char *nm = at_rig_name(rig);
    char path[512], err[128];

    (void)ed_ui_input_text("at_pose_name", st->pose_name_buf, sizeof(st->pose_name_buf),
                           "Pose name...");
    static const float kW3[3] = { 1.0f, 1.0f, 0.9f };
    ed_ui_row_begin(3, kW3);
    if (ed_ui_button("Cap All", ED_BTN_PRIMARY)) {
        int idx = ed_pose_lib_capture(&st->poses, rig, ctx->clip_idx, ctx->frame,
                                      0u, st->pose_name_buf);
        if (idx >= 0) {
            st->pose_name_buf[0] = '\0';
            at_set_status(st, false, "Captured '%s'", st->poses.poses[idx].name);
            act = ED_AT_ACT_POSE_CAPTURED;
        } else {
            at_set_status(st, true, "Pose library full (%u)", ED_POSE_LIB_MAX);
        }
    }
    if (ed_ui_button("Cap Sel", ED_BTN_DEFAULT)) {
        uint32_t m = ctx->sel_mask ? ctx->sel_mask : 0u;
        int idx = ed_pose_lib_capture(&st->poses, rig, ctx->clip_idx, ctx->frame,
                                      m, st->pose_name_buf);
        if (idx >= 0) {
            st->pose_name_buf[0] = '\0';
            at_set_status(st, false, "Captured '%s' (%s)",
                          st->poses.poses[idx].name, m ? "sel" : "all");
            act = ED_AT_ACT_POSE_CAPTURED;
        }
    }
    if (ed_ui_button("Seed 5", ED_BTN_GHOST)) {
        uint32_t n = ed_pose_lib_seed_defaults(&st->poses, rig);
        at_set_status(st, false, "Seeded %u starter poses", n);
        act = ED_AT_ACT_POSE_CAPTURED;
    }
    ed_ui_row_end();

    /* Pose list (compact virtualized scroll). */
    float list_h = at_clampf((float)st->poses.count * 22.0f, 44.0f, 132.0f);
    EdListRange lr = ed_ui_list_begin("at_pose_list", (int)st->poses.count, 22.0f, list_h);
    int del_idx = -1;
    for (int i = lr.first; i < lr.last && i < (int)st->poses.count; ++i) {
        ed_ui_push_id_u64((uint64_t)i);
        static const float kWR[2] = { 1.0f, 0.18f };
        ed_ui_row_begin(2, kWR);
        bool sel = (st->poses.selected == i);
        if (ed_ui_chip(st->poses.poses[i].name, sel)) {
            st->poses.selected = i;
            st->blend_pct = 0.0f;
            st->blend_dragging = false;
        }
        if (ed_ui_button("x", ED_BTN_GHOST)) del_idx = i;
        ed_ui_row_end();
        ed_ui_pop_id();
    }
    ed_ui_list_end();
    if (del_idx >= 0) {
        (void)ed_pose_lib_remove(&st->poses, (uint32_t)del_idx);
    }

    /* Live Pose Blender (-50%..+150% overshoot). */
    if (st->poses.selected >= 0 && (uint32_t)st->poses.selected < st->poses.count) {
        const EdSavedPose *sp = &st->poses.poses[st->poses.selected];
        (void)ed_ui_checkbox("Selected bones only", &st->blend_sel_only);
        uint32_t mask = (st->blend_sel_only && ctx->sel_mask) ? ctx->sel_mask : 0u;
        uint32_t ef = ed_ui_slider_f32("Blend %", &st->blend_pct,
                                       -50.0f, 150.0f, "%.0f%%", 0.0f);
        if (ef & ED_EDIT_STARTED) {
            ed_rig_eval_frame(rig, ctx->clip_idx, ctx->frame, &st->blend_base);
            st->blend_dragging = true;
            if (ctx->on_before_edit) ctx->on_before_edit(ctx->user, "Blend Pose");
        }
        if (ef & ED_EDIT_CHANGED) {
            const EdPoseSample *base = st->blend_dragging ? &st->blend_base : NULL;
            ed_pose_lib_apply_blend(rig, ctx->clip_idx, ctx->frame,
                                    base, sp, st->blend_pct * 0.01f, mask);
            act = ED_AT_ACT_POSE_BLENDED;
        }
        if (ef & ED_EDIT_CANCELLED) {
            if (st->blend_dragging) {
                ed_pose_lib_apply_blend(rig, ctx->clip_idx, ctx->frame,
                                        &st->blend_base, sp, 0.0f, mask);
            }
            st->blend_dragging = false;
            st->blend_pct = 0.0f;
            if (ctx->on_after_edit) ctx->on_after_edit(ctx->user, true);
        } else if (ef & ED_EDIT_COMMITTED) {
            st->blend_dragging = false;
            if (ctx->on_after_edit) ctx->on_after_edit(ctx->user, false);
        }

        static const float kW2[2] = { 1.0f, 1.0f };
        ed_ui_row_begin(2, kW2);
        if (ed_ui_button("Apply 100%", ED_BTN_DEFAULT)) {
            if (ctx->on_before_edit) ctx->on_before_edit(ctx->user, "Apply Pose");
            ed_pose_lib_apply_blend(rig, ctx->clip_idx, ctx->frame, NULL, sp, 1.0f, mask);
            if (ctx->on_after_edit) ctx->on_after_edit(ctx->user, false);
            st->blend_pct = 100.0f;
            act = ED_AT_ACT_POSE_BLENDED;
        }
        if (ed_ui_button("Save JSON", st->poses.dirty ? ED_BTN_PRIMARY : ED_BTN_DEFAULT)) {
            ed_pose_lib_default_path(ctx->assets_dir, nm, path, sizeof(path));
            if (ed_pose_lib_save(&st->poses, rig, path, false, err, sizeof(err))) {
                st->poses.dirty = false;
                at_set_status(st, false, "Saved poses.json (%u)", st->poses.count);
                ed_ui_toast(ED_TOAST_OK, "Saved %s/poses.json", nm);
                act = ED_AT_ACT_POSE_SAVED;
            } else {
                at_set_status(st, true, "%s", err);
                ed_ui_toast(ED_TOAST_ERR, "Pose save failed: %s", err);
            }
        }
        ed_ui_row_end();
    }
    return act;
}

static EdAnimToolsAction at_draw_reduce_tab(EdAnimToolsState *st, const EdAnimToolsCtx *ctx) {
    EdAnimToolsAction act = ED_AT_ACT_NONE;
    float pos_mm = st->reduce_cfg.max_pos_err_m * 1000.0f;
    if (ed_ui_slider_f32("Pos err (mm)", &pos_mm, 0.5f, 25.0f, "%.1f", 4.0f) & ED_EDIT_CHANGED) {
        st->reduce_cfg.max_pos_err_m = pos_mm * 0.001f;
    }
    (void)ed_ui_slider_f32("Rot err (deg)", &st->reduce_cfg.max_rot_err_deg,
                           0.1f, 5.0f, "%.2f", ED_REDUCE_DEFAULT_ROT_DEG);
    (void)ed_ui_checkbox("Keep extrema", &st->reduce_cfg.preserve_extrema);
    (void)ed_ui_checkbox("Keep foot contacts", &st->reduce_cfg.preserve_contacts);
    (void)ed_ui_checkbox("Smooth ease fit", &st->reduce_cfg.allow_smooth_ease);
    (void)ed_ui_checkbox("Selected bones only", &st->reduce_sel_only);

    EdKeyReduceCfg run_cfg = st->reduce_cfg;
    run_cfg.bone_mask = (st->reduce_sel_only && ctx->sel_mask) ? ctx->sel_mask : 0u;

    static const float kW2[2] = { 0.8f, 1.2f };
    ed_ui_row_begin(2, kW2);
    if (ed_ui_button("Preview", ED_BTN_DEFAULT)) {
        run_cfg.dry_run = true;
        st->last_reduce = ed_anim_reduce_clip(ctx->rig, ctx->clip_idx, &run_cfg);
        st->has_last_reduce = true;
        at_set_status(st, false, "Dry run: %u -> %u keys (%.0f%%)",
                      st->last_reduce.keys_before, st->last_reduce.keys_after,
                      st->last_reduce.reduction_pct);
    }
    if (ed_ui_button("Simplify Clip", ED_BTN_PRIMARY)) {
        run_cfg.dry_run = false;
        if (ctx->on_before_edit) ctx->on_before_edit(ctx->user, "Simplify Keys");
        st->last_reduce = ed_anim_reduce_clip(ctx->rig, ctx->clip_idx, &run_cfg);
        if (ctx->on_after_edit) ctx->on_after_edit(ctx->user, false);
        st->has_last_reduce = true;
        at_set_status(st, false, "Reduced %u -> %u keys (-%.0f%%)",
                      st->last_reduce.keys_before, st->last_reduce.keys_after,
                      st->last_reduce.reduction_pct);
        ed_ui_toast(ED_TOAST_OK, "Keys %u -> %u (max %.1f mm / %.2f deg)",
                    st->last_reduce.keys_before, st->last_reduce.keys_after,
                    st->last_reduce.max_pos_err_m * 1000.0f,
                    st->last_reduce.max_rot_err_deg);
        act = ED_AT_ACT_KEYS_REDUCED;
    }
    ed_ui_row_end();

    if (st->has_last_reduce) {
        const EdKeyReduceStats *rs = &st->last_reduce;
        ed_ui_label_fmt(ED_FONT_MONO, ED_COL_OK, "%u -> %u keys (-%.1f%%)",
                        rs->keys_before, rs->keys_after, rs->reduction_pct);
        ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_SECONDARY,
                        "err: %.2f mm | %.2f deg | %u ext",
                        rs->max_pos_err_m * 1000.0f, rs->max_rot_err_deg, rs->extrema_kept);
    }
    return act;
}

static EdAnimToolsAction at_draw_retarget_tab(EdAnimToolsState *st, const EdAnimToolsCtx *ctx) {
    EdAnimToolsAction act = ED_AT_ACT_NONE;
    EdRig *dst = ctx->rig;
    const char *arch_names[ED_MAX_ARCHES];
    for (uint32_t i = 0u; i < ED_MAX_ARCHES; ++i) {
        const char *an = ed_rig_arch_name(i);
        arch_names[i] = an ? an : "?";
    }
    int src_arch = st->rt_src_arch;
    if (ed_ui_dropdown("Source", &src_arch, arch_names, (int)ED_MAX_ARCHES)) {
        st->rt_src_arch = src_arch;
        st->rt_map_valid = false;
    }

    static const char *const kClipNames[BCR_CLIP_COUNT] = { "idle", "run", "attack", "hit" };
    int src_clip = st->rt_src_clip;
    if (ed_ui_dropdown("Src Clip", &src_clip, kClipNames, (int)BCR_CLIP_COUNT)) {
        st->rt_src_clip = src_clip;
    }

    if (ed_ui_button("Load & Auto-Map", ED_BTN_DEFAULT)) {
        char err[128] = {0};
        const char *assets = (ctx->assets_dir && ctx->assets_dir[0]) ? ctx->assets_dir : "assets";
        if (st->rt_src_loaded && st->rt_loaded_arch != st->rt_src_arch) {
            ed_rig_free(&st->rt_src_rig);
            st->rt_src_loaded = false;
            st->rt_loaded_arch = -1;
        }
        if (!st->rt_src_loaded) {
            if (ed_rig_load_arch(assets, (uint32_t)st->rt_src_arch,
                                 &st->rt_src_rig, err, sizeof(err))) {
                st->rt_src_loaded = true;
                st->rt_loaded_arch = st->rt_src_arch;
            } else {
                at_set_status(st, true, "Load failed: %s", err);
            }
        }
        if (st->rt_src_loaded) {
            uint32_t n = ed_retarget_auto_map(&st->rt_src_rig, dst, &st->retarget);
            st->rt_map_valid = true;
            at_set_status(st, false, "Mapped %u/%u bones (scale %.2fx)",
                          n, dst->bone_count, st->retarget.hip_scale);
        }
    }

    if (st->rt_src_loaded && st->rt_map_valid) {
        ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_SECONDARY,
                        "Mapped %u/%u | hip %.2fx",
                        st->retarget.mapped_count, dst->bone_count, st->retarget.hip_scale);
        (void)ed_ui_drag_f32("Scale (0=auto)", &st->retarget.scale_override,
                             0.02f, 0.0f, 5.0f, "%.2f", 0.0f);
        (void)ed_ui_checkbox("Root/hip trans", &st->retarget.transfer_root_trans);
        (void)ed_ui_checkbox("Limb trans", &st->retarget.transfer_limb_trans);

        /* Compact single-pair manual override dropdowns. */
        const char *dst_names[ED_MAX_BONES];
        uint32_t dbc = dst->bone_count <= ED_MAX_BONES ? dst->bone_count : ED_MAX_BONES;
        for (uint32_t d = 0u; d < dbc; ++d) dst_names[d] = dst->bones[d].name;
        int dsel = (st->rt_dst_bone_sel >= 0 && (uint32_t)st->rt_dst_bone_sel < dbc)
                 ? st->rt_dst_bone_sel : 0;
        if (ed_ui_dropdown("Dst Bone", &dsel, dst_names, (int)dbc)) {
            st->rt_dst_bone_sel = dsel;
        }

        const char *src_opts[ED_MAX_BONES + 1u];
        src_opts[0] = "(unmapped)";
        uint32_t sbc = st->rt_src_rig.bone_count <= ED_MAX_BONES
                     ? st->rt_src_rig.bone_count : ED_MAX_BONES;
        for (uint32_t s = 0u; s < sbc; ++s) src_opts[s + 1u] = st->rt_src_rig.bones[s].name;
        int cur_s = (int)st->retarget.dst_to_src[dsel] + 1;
        if (cur_s < 0 || cur_s > (int)sbc) cur_s = 0;
        if (ed_ui_dropdown("<- Src", &cur_s, src_opts, (int)(sbc + 1u))) {
            ed_retarget_set_pair(&st->retarget, &st->rt_src_rig, dst,
                                 (uint32_t)dsel, (int16_t)(cur_s - 1));
        }

        if (ed_ui_button("Retarget -> Active Clip", ED_BTN_PRIMARY)) {
            char err[128] = {0};
            if (ctx->on_before_edit) ctx->on_before_edit(ctx->user, "Retarget Clip");
            if (ed_retarget_apply_to_rig(&st->rt_src_rig, (uint32_t)st->rt_src_clip,
                                         dst, ctx->clip_idx, &st->retarget,
                                         err, sizeof(err))) {
                if (ctx->on_after_edit) ctx->on_after_edit(ctx->user, false);
                at_set_status(st, false, "Retargeted %s.%s",
                              arch_names[st->rt_src_arch], kClipNames[st->rt_src_clip]);
                ed_ui_toast(ED_TOAST_OK, "Retargeted %u bones", st->retarget.mapped_count);
                act = ED_AT_ACT_RETARGETED;
            } else {
                if (ctx->on_after_edit) ctx->on_after_edit(ctx->user, true);
                at_set_status(st, true, "%s", err);
                ed_ui_toast(ED_TOAST_ERR, "Retarget failed: %s", err);
            }
        }
    }
    return act;
}

static EdAnimToolsAction at_draw_events_tab(EdAnimToolsState *st, const EdAnimToolsCtx *ctx) {
    EdAnimToolsAction act = ED_AT_ACT_NONE;
    EdRig *rig = ctx->rig;
    if (ctx->clip_idx >= BCR_CLIP_COUNT) return act;
    EdClipEvents *ce = &st->events.clips[ctx->clip_idx];
    const char *nm = at_rig_name(rig);

    int ksel = st->evt_kind_sel;
    if (ed_ui_dropdown("Kind", &ksel, kEvtKindNames, (int)ED_EVT_KIND_COUNT)) {
        st->evt_kind_sel = ksel;
    }
    (void)ed_ui_input_text("at_evt_lbl", st->evt_label_buf, sizeof(st->evt_label_buf),
                           "Label (optional)...");

    static const float kW3[3] = { 0.9f, 1.2f, 0.8f };
    ed_ui_row_begin(3, kW3);
    if (ed_ui_button("+Marker", ED_BTN_PRIMARY)) {
        uint8_t bi = (ctx->active_bone >= 0 && (uint32_t)ctx->active_bone < rig->bone_count)
                   ? (uint8_t)ctx->active_bone : ED_ANIM_EVENT_NO_BONE;
        if (ed_anim_events_add(ce, ctx->frame, (EdAnimEventKind)st->evt_kind_sel,
                               bi, st->evt_label_buf) >= 0) {
            st->events.dirty = true;
            st->evt_label_buf[0] = '\0';
            act = ED_AT_ACT_EVENTS_CHANGED;
        } else {
            at_set_status(st, true, "Max %u markers/clip", ED_ANIM_MAX_EVENTS);
        }
    }
    if (ed_ui_button("Auto Steps", ED_BTN_DEFAULT)) {
        uint32_t n = ed_anim_events_auto_footsteps(rig, ctx->clip_idx, ce, true);
        st->events.dirty = true;
        at_set_status(st, false, "Detected %u footsteps", n);
        act = ED_AT_ACT_EVENTS_CHANGED;
    }
    if (ed_ui_button("Save", st->events.dirty ? ED_BTN_PRIMARY : ED_BTN_DEFAULT)) {
        char path[512], err[128];
        ed_anim_events_default_path(ctx->assets_dir, nm, path, sizeof(path));
        if (ed_anim_events_save(&st->events, rig, path, false, err, sizeof(err))) {
            st->events.dirty = false;
            at_set_status(st, false, "Saved events.json");
            ed_ui_toast(ED_TOAST_OK, "Saved %s/events.json", nm);
            act = ED_AT_ACT_EVENTS_SAVED;
        } else {
            at_set_status(st, true, "%s", err);
        }
    }
    ed_ui_row_end();

    float lh = at_clampf((float)ce->count * 22.0f, 24.0f, 110.0f);
    EdListRange lr = ed_ui_list_begin("at_evt_list", (int)ce->count, 22.0f, lh);
    int del_i = -1;
    for (int i = lr.first; i < lr.last && i < (int)ce->count; ++i) {
        const EdAnimEvent *ev = &ce->items[i];
        ed_ui_push_id_u64((uint64_t)i);
        static const float kWR[3] = { 0.28f, 0.9f, 0.18f };
        ed_ui_row_begin(3, kWR);
        char fbuf[16];
        snprintf(fbuf, sizeof(fbuf), "F%u", ev->frame);
        if (ed_ui_button(fbuf, ED_BTN_GHOST)) {
            if (ctx->out_jump_frame) *ctx->out_jump_frame = ev->frame;
            act = ED_AT_ACT_JUMP_FRAME;
        }
        ed_ui_label_fmt(ED_FONT_UI_SM,
                        ed_anim_event_kind_color((EdAnimEventKind)ev->kind),
                        "%s", ev->label);
        if (ed_ui_button("x", ED_BTN_GHOST)) del_i = i;
        ed_ui_row_end();
        ed_ui_pop_id();
    }
    ed_ui_list_end();
    if (del_i >= 0) {
        (void)ed_anim_events_remove(ce, (uint32_t)del_i);
        st->events.dirty = true;
        act = ED_AT_ACT_EVENTS_CHANGED;
    }

    /* Clip-to-clip crossfade preview helper. */
    ed_ui_separator();
    bool xf_chg = ed_ui_toggle("Crossfade Preview", &st->xfade_enabled);
    if (st->xfade_enabled) {
        static const char *const kClipNames[BCR_CLIP_COUNT] = { "idle", "run", "attack", "hit" };
        int cb = st->xfade_clip_b;
        if (ed_ui_dropdown("To Clip", &cb, kClipNames, (int)BCR_CLIP_COUNT)) {
            st->xfade_clip_b = cb;
            xf_chg = true;
        }
        if (ed_ui_slider_f32("Alpha", &st->xfade_alpha, 0.0f, 1.0f, "%.2f", 0.5f) & ED_EDIT_CHANGED) {
            xf_chg = true;
        }
        (void)ed_anim_crossfade_preview(rig, ctx->clip_idx, ctx->frame_f,
                                        (uint32_t)st->xfade_clip_b, ctx->frame_f,
                                        st->xfade_alpha, 0u, &st->xfade_pose);
    }
    if (xf_chg && act == ED_AT_ACT_NONE) act = ED_AT_ACT_CROSSFADE_CHANGED;
    return act;
}

EdAnimToolsAction ed_anim_tools_draw_panel(EdAnimToolsState *st, const EdAnimToolsCtx *ctx) {
    if (!st || !ctx || !ctx->rig || ctx->rig->bone_count == 0u) return ED_AT_ACT_NONE;
    ed_anim_tools_sync_rig(st, ctx->rig, ctx->assets_dir);

    EdAnimToolsAction act = ED_AT_ACT_NONE;
    if (!ed_ui_section("Anim Tools", false)) return act;

    ed_ui_push_id_str("ed_anim_tools");
    static const char *const kTabs[4] = { "Poses", "Reduce", "Retarget", "Events" };
    st->active_tab = ed_ui_tabs("at_tabs", kTabs, 4, st->active_tab);
    ed_ui_spacing(4.0f);

    switch (st->active_tab) {
        case 0:  act = at_draw_poses_tab(st, ctx);    break;
        case 1:  act = at_draw_reduce_tab(st, ctx);   break;
        case 2:  act = at_draw_retarget_tab(st, ctx); break;
        default: act = at_draw_events_tab(st, ctx);   break;
    }

    if (st->status[0] != '\0') {
        ed_ui_spacing(2.0f);
        ed_ui_label(st->status, ED_FONT_UI_SM,
                    st->status_is_err ? ED_COL_ERR : ED_COL_TEXT_MUTED);
    }
    ed_ui_pop_id();
    return act;
}