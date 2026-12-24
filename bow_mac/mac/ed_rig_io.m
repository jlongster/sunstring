/*
 * bow Wave 8 — Lossless `.cjson` <-> `EdRig` <-> `.rig.json` I/O,
 *              Rig Reconstruction, TRKS Decomposition, Bind Edits & Picking
 *
 * ObjC ARC + C23 (-std=c23 -fobjc-arc -O3 -Wall -Wextra -Werror).
 * Uses NSJSONSerialization for reading and exact `%.9g` FP32 streaming for
 * writing `.cjson` v1 (preserving untouched `orig_m34` for 0-bit-diff round-trip).
 * Sidecar is strictly `<name>.rig.json` — NEVER `*.cjson` (pack_creatures.py rglob).
 */

#import "ed_rig.h"

#import <Foundation/Foundation.h>

#include <ctype.h>
#include <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define IO_PI      3.14159265358979323846f
#define IO_RAD2DEG (180.0f / IO_PI)

static const char *const kArchNames[ED_MAX_ARCHES] = {
    "ash_wolf",
    "wendigo",
    "wyvern",
    "blight_beetle",
    "behemoth",
    "dawn_sentinel",
    "dawn_stag",
    "rift_archon",
};

static const char *const kClipNames[BCR_CLIP_COUNT] = {
    "idle", "run", "attack", "hit"
};

static void io_set_err(char *err, size_t cap, const char *fmt, ...) {
    if (!err || cap == 0u) return;
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(err, cap, fmt, ap);
    va_end(ap);
}

static uint64_t io_fnv1a64(const void *data, size_t len) {
    const uint8_t *p = (const uint8_t *)data;
    uint64_t h = 14695981039346656037ull;
    for (size_t i = 0u; i < len; ++i) {
        h ^= (uint64_t)p[i];
        h *= 1099511628211ull;
    }
    return h;
}

const char *ed_rig_arch_name(uint32_t arch) {
    return (arch < ED_MAX_ARCHES) ? kArchNames[arch] : "unknown";
}

/* -------------------------------------------------------------------------- */
/* Exact Double-Precision Mat34 & TRKS (Modified Gram-Schmidt QR + Shepperd)  */
/* -------------------------------------------------------------------------- */

static inline EdMat34 io_m34_ident(void) {
    EdMat34 m = {{ 1,0,0,0, 0,1,0,0, 0,0,1,0 }};
    return m;
}

static EdMat34 io_m34_mul(const EdMat34 *a, const EdMat34 *b) {
    EdMat34 c;
    for (int i = 0; i < 3; ++i) {
        double a0 = a->r[i*4+0], a1 = a->r[i*4+1], a2 = a->r[i*4+2], a3 = a->r[i*4+3];
        c.r[i*4+0] = (float)(a0*b->r[0] + a1*b->r[4] + a2*b->r[8]);
        c.r[i*4+1] = (float)(a0*b->r[1] + a1*b->r[5] + a2*b->r[9]);
        c.r[i*4+2] = (float)(a0*b->r[2] + a1*b->r[6] + a2*b->r[10]);
        c.r[i*4+3] = (float)(a0*b->r[3] + a1*b->r[7] + a2*b->r[11] + a3);
    }
    return c;
}

static EdMat34 io_m34_inv(const EdMat34 *m) {
    double a00 = m->r[0], a01 = m->r[1], a02 = m->r[2];
    double a10 = m->r[4], a11 = m->r[5], a12 = m->r[6];
    double a20 = m->r[8], a21 = m->r[9], a22 = m->r[10];
    double c00 = a11*a22 - a12*a21;
    double c01 = a12*a20 - a10*a22;
    double c02 = a10*a21 - a11*a20;
    double det = a00*c00 + a01*c01 + a02*c02;
    if (!isfinite(det) || fabs(det) < 1e-12) return io_m34_ident();
    double inv = 1.0 / det;
    double i00 = c00*inv, i01 = (a02*a21 - a01*a22)*inv, i02 = (a01*a12 - a02*a11)*inv;
    double i10 = c01*inv, i11 = (a00*a22 - a02*a20)*inv, i12 = (a02*a10 - a00*a12)*inv;
    double i20 = c02*inv, i21 = (a01*a20 - a00*a21)*inv, i22 = (a00*a11 - a01*a10)*inv;
    double tx = m->r[3], ty = m->r[7], tz = m->r[11];
    EdMat34 o;
    o.r[0]  = (float)i00; o.r[1]  = (float)i01; o.r[2]  = (float)i02;
    o.r[3]  = (float)(-(i00*tx + i01*ty + i02*tz));
    o.r[4]  = (float)i10; o.r[5]  = (float)i11; o.r[6]  = (float)i12;
    o.r[7]  = (float)(-(i10*tx + i11*ty + i12*tz));
    o.r[8]  = (float)i20; o.r[9]  = (float)i21; o.r[10] = (float)i22;
    o.r[11] = (float)(-(i20*tx + i21*ty + i22*tz));
    return o;
}

static double io_m34_det(const EdMat34 *m) {
    double a00 = m->r[0], a01 = m->r[1], a02 = m->r[2];
    double a10 = m->r[4], a11 = m->r[5], a12 = m->r[6];
    double a20 = m->r[8], a21 = m->r[9], a22 = m->r[10];
    return a00*(a11*a22 - a12*a21) - a01*(a10*a22 - a12*a20) + a02*(a10*a21 - a11*a20);
}

static EdMat34 io_m34_from_qt(const float q_in[4], const float t[4]) {
    double l = sqrt((double)q_in[0]*q_in[0] + (double)q_in[1]*q_in[1] +
                    (double)q_in[2]*q_in[2] + (double)q_in[3]*q_in[3]);
    double x = 0, y = 0, z = 0, w = 1;
    if (isfinite(l) && l > 1e-12) {
        x = q_in[0]/l; y = q_in[1]/l; z = q_in[2]/l; w = q_in[3]/l;
    }
    double xx=x*x, yy=y*y, zz=z*z, xy=x*y, xz=x*z, yz=y*z, wx=w*x, wy=w*y, wz=w*z;
    EdMat34 m = {{
        (float)(1.0 - 2.0*(yy+zz)), (float)(2.0*(xy-wz)),       (float)(2.0*(xz+wy)),       t[0],
        (float)(2.0*(xy+wz)),       (float)(1.0 - 2.0*(xx+zz)), (float)(2.0*(yz-wx)),       t[1],
        (float)(2.0*(xz-wy)),       (float)(2.0*(yz+wx)),       (float)(1.0 - 2.0*(xx+yy)), t[2]
    }};
    return m;
}

static inline void io_m34_xform_pt(const EdMat34 *m, const float p[4], float o[4]) {
    float x = m->r[0]*p[0] + m->r[1]*p[1] + m->r[2]*p[2]  + m->r[3];
    float y = m->r[4]*p[0] + m->r[5]*p[1] + m->r[6]*p[2]  + m->r[7];
    float z = m->r[8]*p[0] + m->r[9]*p[1] + m->r[10]*p[2] + m->r[11];
    o[0] = x; o[1] = y; o[2] = z; o[3] = 1.0f;
}

void ed_rig_mat34_decompose(const EdMat34 *d, EdKeyTrks *out, const float prev_q[4]) {
    if (!d || !out) return;
    /* Columns of 3x3 linear part */
    double c0x = d->r[0], c0y = d->r[4], c0z = d->r[8];
    double c1x = d->r[1], c1y = d->r[5], c1z = d->r[9];
    double c2x = d->r[2], c2y = d->r[6], c2z = d->r[10];

    /* Modified Gram-Schmidt QR: A = R * U, U = [[sx, kxy, kxz],[0, sy, kyz],[0, 0, sz]] */
    double sx = sqrt(c0x*c0x + c0y*c0y + c0z*c0z);
    double q0x, q0y, q0z;
    if (sx > 1e-12) { q0x = c0x/sx; q0y = c0y/sx; q0z = c0z/sx; }
    else            { q0x = 1.0;    q0y = 0.0;    q0z = 0.0;    }

    double kxy = q0x*c1x + q0y*c1y + q0z*c1z;
    double u1x = c1x - kxy*q0x, u1y = c1y - kxy*q0y, u1z = c1z - kxy*q0z;
    double sy = sqrt(u1x*u1x + u1y*u1y + u1z*u1z);
    double q1x, q1y, q1z;
    if (sy > 1e-12) {
        q1x = u1x/sy; q1y = u1y/sy; q1z = u1z/sy;
    } else {
        double rx = (fabs(q0x) < 0.8) ? 1.0 : 0.0;
        double ry = (fabs(q0x) < 0.8) ? 0.0 : 1.0;
        q1x = q0y*0.0 - q0z*ry; q1y = q0z*rx - q0x*0.0; q1z = q0x*ry - q0y*rx;
        double l = sqrt(q1x*q1x + q1y*q1y + q1z*q1z);
        if (l > 1e-12) { q1x/=l; q1y/=l; q1z/=l; } else { q1x=0; q1y=1; q1z=0; }
    }

    double kxz = q0x*c2x + q0y*c2y + q0z*c2z;
    double u2x = c2x - kxz*q0x, u2y = c2y - kxz*q0y, u2z = c2z - kxz*q0z;
    double kyz = q1x*u2x + q1y*u2y + q1z*u2z;
    u2x -= kyz*q1x; u2y -= kyz*q1y; u2z -= kyz*q1z;
    double sz = sqrt(u2x*u2x + u2y*u2y + u2z*u2z);
    double q2x, q2y, q2z;
    if (sz > 1e-12) {
        q2x = u2x/sz; q2y = u2y/sz; q2z = u2z/sz;
    } else {
        q2x = q0y*q1z - q0z*q1y;
        q2y = q0z*q1x - q0x*q1z;
        q2z = q0x*q1y - q0y*q1x;
    }

    /* Enforce proper SO(3): det(R) = +1 */
    double cx = q0y*q1z - q0z*q1y;
    double cy = q0z*q1x - q0x*q1z;
    double cz = q0x*q1y - q0y*q1x;
    if (cx*q2x + cy*q2y + cz*q2z < 0.0) {
        q2x = -q2x; q2y = -q2y; q2z = -q2z;
        sz  = -sz;
    }

    /* Shepperd's method: R = [q0 q1 q2] -> unit quaternion (x, y, z, w) */
    double r00 = q0x, r01 = q1x, r02 = q2x;
    double r10 = q0y, r11 = q1y, r12 = q2y;
    double r20 = q0z, r21 = q1z, r22 = q2z;
    double tr = r00 + r11 + r22;
    double qx, qy, qz, qw;
    if (tr > 0.0) {
        double s = sqrt(tr + 1.0) * 2.0;
        qw = 0.25 * s;
        qx = (r21 - r12) / s;
        qy = (r02 - r20) / s;
        qz = (r10 - r01) / s;
    } else if (r00 > r11 && r00 > r22) {
        double s = sqrt(1.0 + r00 - r11 - r22) * 2.0;
        qw = (r21 - r12) / s;
        qx = 0.25 * s;
        qy = (r01 + r10) / s;
        qz = (r02 + r20) / s;
    } else if (r11 > r22) {
        double s = sqrt(1.0 + r11 - r00 - r22) * 2.0;
        qw = (r02 - r20) / s;
        qx = (r01 + r10) / s;
        qy = 0.25 * s;
        qz = (r12 + r21) / s;
    } else {
        double s = sqrt(1.0 + r22 - r00 - r11) * 2.0;
        qw = (r10 - r01) / s;
        qx = (r02 + r20) / s;
        qy = (r12 + r21) / s;
        qz = 0.25 * s;
    }
    double ql = sqrt(qx*qx + qy*qy + qz*qz + qw*qw);
    if (ql > 1e-12) { qx/=ql; qy/=ql; qz/=ql; qw/=ql; }
    else            { qx=0; qy=0; qz=0; qw=1; }

    if (prev_q != NULL) {
        double dot = qx*prev_q[0] + qy*prev_q[1] + qz*prev_q[2] + qw*prev_q[3];
        if (dot < 0.0) { qx = -qx; qy = -qy; qz = -qz; qw = -qw; }
    } else if (qw < 0.0) {
        qx = -qx; qy = -qy; qz = -qz; qw = -qw;
    }

    out->t[0] = d->r[3]; out->t[1] = d->r[7]; out->t[2] = d->r[11]; out->t[3] = 0.0f;
    out->q[0] = (float)qx; out->q[1] = (float)qy; out->q[2] = (float)qz; out->q[3] = (float)qw;
    out->s[0] = (float)sx; out->s[1] = (float)sy; out->s[2] = (float)sz; out->s[3] = 1.0f;
    out->k[0] = (float)kxy; out->k[1] = (float)kxz; out->k[2] = (float)kyz; out->k[3] = 0.0f;
}

void ed_rig_mat34_compose(const EdKeyTrks *k, EdMat34 *out) {
    if (!k || !out) return;
    double l = sqrt((double)k->q[0]*k->q[0] + (double)k->q[1]*k->q[1] +
                    (double)k->q[2]*k->q[2] + (double)k->q[3]*k->q[3]);
    double x = 0, y = 0, z = 0, w = 1;
    if (isfinite(l) && l > 1e-12) {
        x = k->q[0]/l; y = k->q[1]/l; z = k->q[2]/l; w = k->q[3]/l;
    }
    double xx=x*x, yy=y*y, zz=z*z, xy=x*y, xz=x*z, yz=y*z, wx=w*x, wy=w*y, wz=w*z;
    double q0x = 1.0 - 2.0*(yy+zz), q1x = 2.0*(xy-wz),       q2x = 2.0*(xz+wy);
    double q0y = 2.0*(xy+wz),       q1y = 1.0 - 2.0*(xx+zz), q2y = 2.0*(yz-wx);
    double q0z = 2.0*(xz-wy),       q1z = 2.0*(yz+wx),       q2z = 1.0 - 2.0*(xx+yy);

    double sx = k->s[0], sy = k->s[1], sz = k->s[2];
    double kxy = k->k[0], kxz = k->k[1], kyz = k->k[2];

    out->r[0]  = (float)(sx*q0x);
    out->r[1]  = (float)(kxy*q0x + sy*q1x);
    out->r[2]  = (float)(kxz*q0x + kyz*q1x + sz*q2x);
    out->r[3]  = k->t[0];

    out->r[4]  = (float)(sx*q0y);
    out->r[5]  = (float)(kxy*q0y + sy*q1y);
    out->r[6]  = (float)(kxz*q0y + kyz*q1y + sz*q2y);
    out->r[7]  = k->t[1];

    out->r[8]  = (float)(sx*q0z);
    out->r[9]  = (float)(kxy*q0z + sy*q1z);
    out->r[10] = (float)(kxz*q0z + kyz*q1z + sz*q2z);
    out->r[11] = k->t[2];
}

static EdKeyTrks io_key_ident(uint32_t frame) {
    EdKeyTrks k;
    memset(&k, 0, sizeof(k));
    k.q[3] = 1.0f;
    k.s[0] = 1.0f; k.s[1] = 1.0f; k.s[2] = 1.0f; k.s[3] = 1.0f;
    k.ease_cp[0] = 0.0f; k.ease_cp[1] = 0.0f; k.ease_cp[2] = 1.0f; k.ease_cp[3] = 1.0f;
    k.tick   = (int32_t)frame * ED_ANIM_TPF;
    k.interp = ED_INTERP_SQUAD;
    k.ease   = ED_EASE_LINEAR;
    return k;
}

/* -------------------------------------------------------------------------- */
/* Topology, Bind Matrices, Mirror Pairs & Role Classification                */
/* -------------------------------------------------------------------------- */

bool ed_rig_rebuild_topo(EdRig *r) {
    if (!r || r->bone_count == 0u || r->bone_count > ED_MAX_BONES) return false;
    const uint32_t bc = r->bone_count;
    uint8_t indeg[ED_MAX_BONES] = { 0 };
    uint8_t q[ED_MAX_BONES];
    uint32_t qh = 0u, qt = 0u;

    for (uint32_t b = 0u; b < bc; ++b) {
        int16_t p = r->bones[b].parent;
        if (p < -1 || p >= (int16_t)bc || p == (int16_t)b) return false;
        if (p >= 0) indeg[b] = 1u;
        else q[qt++] = (uint8_t)b;
    }
    uint32_t out_n = 0u;
    while (qh < qt) {
        uint8_t u = q[qh++];
        r->topo[out_n++] = u;
        for (uint32_t v = 0u; v < bc; ++v) {
            if (r->bones[v].parent == (int16_t)u && indeg[v] > 0u) {
                indeg[v] = 0u;
                q[qt++] = (uint8_t)v;
            }
        }
    }
    return (out_n == bc);
}

void ed_rig_recompute_bind(EdRig *r) {
    if (!r || r->bone_count == 0u) return;
    if (!ed_rig_rebuild_topo(r)) return;
    for (uint32_t ti = 0u; ti < r->bone_count; ++ti) {
        uint32_t b = r->topo[ti];
        EdBone *eb = &r->bones[b];
        eb->bind_model = io_m34_from_qt(eb->rest_rot, eb->head);
        eb->inv_bind   = io_m34_inv(&eb->bind_model);
        if (eb->parent >= 0) {
            eb->bind_local = io_m34_mul(&r->bones[eb->parent].inv_bind, &eb->bind_model);
        } else {
            eb->bind_local = eb->bind_model;
        }
    }
}

static bool io_flip_side_name(const char *in, char out[32]) {
    size_t n = strlen(in);
    if (n == 0u || n >= 32u) return false;
    memcpy(out, in, n + 1u);

    /* Suffix .L/.R, _L/_R, .l/.r, _l/_r */
    if (n >= 2u && (in[n-2] == '.' || in[n-2] == '_')) {
        char c = in[n-1];
        if (c == 'L') { out[n-1] = 'R'; return true; }
        if (c == 'R') { out[n-1] = 'L'; return true; }
        if (c == 'l') { out[n-1] = 'r'; return true; }
        if (c == 'r') { out[n-1] = 'l'; return true; }
    }
    /* Infix _FL_/_FR_, _ML_/_MR_, _HL_/_HR_, _L_/_R_ */
    static const char *const pairs[][2] = {
        { "_FL_", "_FR_" }, { "_ML_", "_MR_" }, { "_HL_", "_HR_" },
        { "_BL_", "_BR_" }, { "_L_",  "_R_"  },
    };
    for (size_t i = 0u; i < sizeof(pairs)/sizeof(pairs[0]); ++i) {
        for (int s = 0; s < 2; ++s) {
            const char *a = pairs[i][s];
            const char *b = pairs[i][1 - s];
            char *pos = strstr(out, a);
            if (pos) {
                memcpy(pos, b, strlen(b));
                return true;
            }
        }
    }
    return false;
}

void ed_rig_auto_mirror_pairs(EdRig *r) {
    if (!r) return;
    for (uint32_t b = 0u; b < r->bone_count; ++b) {
        r->bones[b].mirror = (int16_t)b;
        char flipped[32];
        if (io_flip_side_name(r->bones[b].name, flipped)) {
            for (uint32_t j = 0u; j < r->bone_count; ++j) {
                if (j != b && strcmp(r->bones[j].name, flipped) == 0) {
                    r->bones[b].mirror = (int16_t)j;
                    break;
                }
            }
        }
    }
}

static EdBoneRole io_classify_role(const char *nm) {
    if (strcmp(nm, "root") == 0) return ED_ROLE_ROOT;
    if (strstr(nm, "wing") != NULL || strstr(nm, "elytra") != NULL) return ED_ROLE_WING;
    if (strstr(nm, "tail") != NULL) return ED_ROLE_TAIL;
    if (strstr(nm, "paw") != NULL || strstr(nm, "foot") != NULL ||
        strstr(nm, "hoof") != NULL || strstr(nm, "tibia") != NULL) return ED_ROLE_FOOT;
    if (strstr(nm, "head") != NULL || strstr(nm, "jaw") != NULL ||
        strstr(nm, "mand") != NULL || strstr(nm, "neck") != NULL) return ED_ROLE_HEAD;
    if (strstr(nm, "pelvis") != NULL || strstr(nm, "spine") != NULL ||
        strstr(nm, "chest") != NULL || strstr(nm, "thorax") != NULL ||
        strstr(nm, "abdomen") != NULL || strstr(nm, "hip") != NULL) return ED_ROLE_SPINE;
    if (strstr(nm, "upper") != NULL || strstr(nm, "lower") != NULL ||
        strstr(nm, "thigh") != NULL || strstr(nm, "shin") != NULL ||
        strstr(nm, "hock") != NULL || strstr(nm, "femur") != NULL ||
        strstr(nm, "arm") != NULL || strstr(nm, "clav") != NULL ||
        strstr(nm, "hand") != NULL || strstr(nm, "fist") != NULL ||
        strstr(nm, "talon") != NULL || strstr(nm, "leg_") != NULL) return ED_ROLE_LIMB;
    if (strstr(nm, "crystal") != NULL || strstr(nm, "mane") != NULL ||
        strstr(nm, "sac") != NULL || strstr(nm, "horn") != NULL ||
        strstr(nm, "antler") != NULL) return ED_ROLE_PROP;
    return ED_ROLE_NONE;
}

static int io_find_bone(const EdRig *r, const char *name) {
    for (uint32_t i = 0u; i < r->bone_count; ++i) {
        if (strcmp(r->bones[i].name, name) == 0) return (int)i;
    }
    return -1;
}

static int io_find_bone_any(const EdRig *r, const char *const *cands, size_t n) {
    for (size_t i = 0u; i < n; ++i) {
        int idx = io_find_bone(r, cands[i]);
        if (idx >= 0) return idx;
    }
    return -1;
}

static int io_find_side_bone(const EdRig *r, const char *stem, const char *suffix) {
    char buf[64];
    snprintf(buf, sizeof(buf), "%s%s", stem, suffix);
    return io_find_bone(r, buf);
}

static int io_name_rule_parent(const EdRig *r, uint32_t b) {
    const char *nm = r->bones[b].name;
    size_t n = strlen(nm);
    if (strcmp(nm, "root") == 0) return -1;

    /* Extract optional .L/.R/_L/_R suffix */
    char stem[32];
    char suf[4] = "";
    memcpy(stem, nm, n + 1u);
    if (n >= 2u && (nm[n-2] == '.' || nm[n-2] == '_') &&
        (nm[n-1] == 'L' || nm[n-1] == 'R' || nm[n-1] == 'l' || nm[n-1] == 'r')) {
        suf[0] = nm[n-2]; suf[1] = nm[n-1]; suf[2] = '\0';
        stem[n-2] = '\0';
    }

    /* Axial */
    if (strcmp(stem, "pelvis") == 0 || strcmp(stem, "thorax") == 0 || strcmp(stem, "hips") == 0) {
        return io_find_bone(r, "root");
    }
    if (strcmp(stem, "abdomen") == 0) {
        static const char *const c[] = { "thorax", "pelvis", "root" };
        return io_find_bone_any(r, c, 3);
    }
    if (strcmp(stem, "sac_core") == 0) {
        static const char *const c[] = { "abdomen", "thorax", "root" };
        return io_find_bone_any(r, c, 3);
    }
    if (strcmp(stem, "spine") == 0 || strcmp(stem, "spine1") == 0) {
        static const char *const c[] = { "pelvis", "hips", "root" };
        return io_find_bone_any(r, c, 3);
    }
    if (strcmp(stem, "spine2") == 0) {
        static const char *const c[] = { "spine1", "spine", "pelvis" };
        return io_find_bone_any(r, c, 3);
    }
    if (strcmp(stem, "chest") == 0) {
        static const char *const c[] = { "spine2", "spine1", "spine", "pelvis", "root" };
        return io_find_bone_any(r, c, 5);
    }
    if (strcmp(stem, "neck") == 0 || strcmp(stem, "neck1") == 0) {
        static const char *const c[] = { "chest", "thorax", "spine1", "spine", "root" };
        return io_find_bone_any(r, c, 5);
    }
    if (strcmp(stem, "neck2") == 0) {
        static const char *const c[] = { "neck1", "neck", "chest" };
        return io_find_bone_any(r, c, 3);
    }
    if (strcmp(stem, "head") == 0) {
        static const char *const c[] = { "neck2", "neck1", "neck", "thorax", "chest", "root" };
        return io_find_bone_any(r, c, 6);
    }
    if (strcmp(stem, "jaw") == 0 || strcmp(stem, "mand") == 0 ||
        strstr(stem, "antler") != NULL || strstr(stem, "horn") != NULL ||
        strstr(stem, "ear") != NULL) {
        return io_find_bone(r, "head");
    }
    if (strcmp(stem, "tail") == 0 || strcmp(stem, "tail1") == 0) {
        static const char *const c[] = { "pelvis", "abdomen", "root" };
        return io_find_bone_any(r, c, 3);
    }
    if (strncmp(stem, "tail", 4) == 0 && isdigit((unsigned char)stem[4])) {
        int idx = atoi(stem + 4);
        if (idx > 1) {
            char prev[32];
            snprintf(prev, sizeof(prev), "tail%d", idx - 1);
            int p = io_find_bone(r, prev);
            if (p >= 0) return p;
        }
    }
    if (strcmp(stem, "elytra") == 0) {
        static const char *const c[] = { "thorax", "abdomen", "chest" };
        return io_find_bone_any(r, c, 3);
    }
    if (strstr(stem, "crystal") != NULL || strstr(stem, "mane") != NULL) {
        static const char *const c[] = { "chest", "spine1", "spine", "pelvis" };
        return io_find_bone_any(r, c, 4);
    }

    /* Insect legs: leg_FL_femur -> thorax, leg_FL_tibia -> leg_FL_femur */
    if (strncmp(nm, "leg_", 4) == 0) {
        const char *tib = strstr(nm, "_tibia");
        if (tib) {
            char fem[32];
            size_t pre = (size_t)(tib - nm);
            if (pre + 7u < sizeof(fem)) {
                memcpy(fem, nm, pre);
                memcpy(fem + pre, "_femur", 7u);
                int p = io_find_bone(r, fem);
                if (p >= 0) return p;
            }
        }
        if (strstr(nm, "_femur") != NULL) {
            static const char *const c[] = { "thorax", "pelvis", "root" };
            return io_find_bone_any(r, c, 3);
        }
    }

    /* Quadruped front/hind limbs */
    if (strcmp(stem, "f_upper") == 0) return io_find_bone(r, "chest");
    if (strcmp(stem, "f_lower") == 0) return io_find_side_bone(r, "f_upper", suf);
    if (strcmp(stem, "f_paw") == 0 || strcmp(stem, "f_hoof") == 0) return io_find_side_bone(r, "f_lower", suf);
    if (strcmp(stem, "h_thigh") == 0) return io_find_bone(r, "pelvis");
    if (strcmp(stem, "h_shin") == 0)  return io_find_side_bone(r, "h_thigh", suf);
    if (strcmp(stem, "h_paw") == 0 || strcmp(stem, "h_hoof") == 0) return io_find_side_bone(r, "h_shin", suf);

    /* Biped / giant arms */
    if (strcmp(stem, "clav") == 0 || strcmp(stem, "clavicle") == 0) return io_find_bone(r, "chest");
    if (strcmp(stem, "uarm") == 0 || strcmp(stem, "upper_arm") == 0 || strcmp(stem, "upperarm") == 0) {
        int p = io_find_side_bone(r, "clav", suf);
        if (p < 0) p = io_find_side_bone(r, "clavicle", suf);
        if (p < 0) p = io_find_bone(r, "chest");
        return p;
    }
    if (strcmp(stem, "farm") == 0 || strcmp(stem, "forearm") == 0) {
        int p = io_find_side_bone(r, "uarm", suf);
        if (p < 0) p = io_find_side_bone(r, "upper_arm", suf);
        if (p < 0) p = io_find_side_bone(r, "upperarm", suf);
        return p;
    }
    if (strcmp(stem, "hand") == 0 || strcmp(stem, "fist") == 0) {
        int p = io_find_side_bone(r, "farm", suf);
        if (p < 0) p = io_find_side_bone(r, "forearm", suf);
        return p;
    }
    if (strcmp(stem, "talon") == 0) return io_find_side_bone(r, "hand", suf);

    /* Biped / wyvern legs */
    if (strcmp(stem, "thigh") == 0 || strcmp(stem, "leg_upper") == 0) return io_find_bone(r, "pelvis");
    if (strcmp(stem, "shin") == 0) return io_find_side_bone(r, "thigh", suf);
    if (strcmp(stem, "leg_lower") == 0) return io_find_side_bone(r, "leg_upper", suf);
    if (strcmp(stem, "hock") == 0) return io_find_side_bone(r, "shin", suf);
    if (strcmp(stem, "hoof") == 0) {
        int p = io_find_side_bone(r, "hock", suf);
        if (p < 0) p = io_find_side_bone(r, "shin", suf);
        return p;
    }
    if (strcmp(stem, "foot") == 0) {
        int p = io_find_side_bone(r, "shin", suf);
        if (p < 0) p = io_find_side_bone(r, "leg_lower", suf);
        if (p < 0) p = io_find_side_bone(r, "hock", suf);
        return p;
    }

    /* Wings */
    if (strcmp(stem, "wing_inner") == 0) return io_find_bone(r, "chest");
    if (strcmp(stem, "wing_mid") == 0)   return io_find_side_bone(r, "wing_inner", suf);
    if (strcmp(stem, "wing_outer") == 0) return io_find_side_bone(r, "wing_mid", suf);
    if (strstr(stem, "wing_finger") != NULL) return io_find_side_bone(r, "wing_mid", suf);

    return -2; /* unmatched -> spatial/kinematic fallback */
}

/* Solve 3x3 linear system H * x = rhs in double */
static bool io_solve3x3(const double H[3][3], const double rhs[3], double x[3]) {
    double c00 = H[1][1]*H[2][2] - H[1][2]*H[2][1];
    double c01 = H[1][2]*H[2][0] - H[1][0]*H[2][2];
    double c02 = H[1][0]*H[2][1] - H[1][1]*H[2][0];
    double det = H[0][0]*c00 + H[0][1]*c01 + H[0][2]*c02;
    if (!isfinite(det) || fabs(det) < 1e-15) return false;
    double inv = 1.0 / det;
    x[0] = (c00*rhs[0] + (H[0][2]*H[2][1]-H[0][1]*H[2][2])*rhs[1] + (H[0][1]*H[1][2]-H[0][2]*H[1][1])*rhs[2]) * inv;
    x[1] = (c01*rhs[0] + (H[0][0]*H[2][2]-H[0][2]*H[2][0])*rhs[1] + (H[0][2]*H[1][0]-H[0][0]*H[1][2])*rhs[2]) * inv;
    x[2] = (c02*rhs[0] + (H[0][1]*H[2][0]-H[0][0]*H[2][1])*rhs[1] + (H[0][0]*H[1][1]-H[0][1]*H[1][0])*rhs[2]) * inv;
    return isfinite(x[0]) && isfinite(x[1]) && isfinite(x[2]);
}

static bool io_solve_kinematic_pivot(const EdRig *r, uint32_t p, uint32_t b,
                                     const float prior[4], float out_h[4], float *out_rms) {
    const uint32_t bc = r->bone_count;
    double H[3][3] = {{0}};
    double rhs[3] = {0};
    uint32_t total_f = 0u;

    for (uint32_t ci = 0u; ci < BCR_CLIP_COUNT; ++ci) {
        const EdClip *c = &r->clips[ci];
        if (!c->orig_m34) continue;
        for (uint32_t f = 0u; f < c->frames; ++f) {
            EdMat34 mp, mb;
            memcpy(mp.r, c->orig_m34 + ((size_t)f * bc + p) * 12u, 48u);
            memcpy(mb.r, c->orig_m34 + ((size_t)f * bc + b) * 12u, 48u);
            EdMat34 imp = io_m34_inv(&mp);
            EdMat34 rel = io_m34_mul(&imp, &mb);
            double E[3][3] = {
                { rel.r[0] - 1.0, rel.r[1],       rel.r[2]       },
                { rel.r[4],       rel.r[5] - 1.0, rel.r[6]       },
                { rel.r[8],       rel.r[9],       rel.r[10] - 1.0 }
            };
            double t[3] = { rel.r[3], rel.r[7], rel.r[11] };
            for (int i = 0; i < 3; ++i) {
                for (int j = 0; j < 3; ++j) {
                    H[i][j] += E[0][i]*E[0][j] + E[1][i]*E[1][j] + E[2][i]*E[2][j];
                }
                rhs[i] -= E[0][i]*t[0] + E[1][i]*t[1] + E[2][i]*t[2];
            }
            total_f += 1u;
        }
    }
    double trace = H[0][0] + H[1][1] + H[2][2];
    if (total_f == 0u || trace < 1e-3) {
        if (out_rms) *out_rms = 1.0f;
        return false;
    }
    const double lam = 1e-3;
    H[0][0] += lam; H[1][1] += lam; H[2][2] += lam;
    rhs[0] += lam * prior[0]; rhs[1] += lam * prior[1]; rhs[2] += lam * prior[2];

    double h[3];
    if (!io_solve3x3(H, rhs, h)) {
        if (out_rms) *out_rms = 1.0f;
        return false;
    }

    double err2 = 0.0;
    for (uint32_t ci = 0u; ci < BCR_CLIP_COUNT; ++ci) {
        const EdClip *c = &r->clips[ci];
        if (!c->orig_m34) continue;
        for (uint32_t f = 0u; f < c->frames; ++f) {
            EdMat34 mp, mb;
            memcpy(mp.r, c->orig_m34 + ((size_t)f * bc + p) * 12u, 48u);
            memcpy(mb.r, c->orig_m34 + ((size_t)f * bc + b) * 12u, 48u);
            EdMat34 imp = io_m34_inv(&mp);
            EdMat34 rel = io_m34_mul(&imp, &mb);
            double rx = (rel.r[0]-1.0)*h[0] + rel.r[1]*h[1] + rel.r[2]*h[2] + rel.r[3];
            double ry = rel.r[4]*h[0] + (rel.r[5]-1.0)*h[1] + rel.r[6]*h[2] + rel.r[7];
            double rz = rel.r[8]*h[0] + rel.r[9]*h[1] + (rel.r[10]-1.0)*h[2] + rel.r[11];
            err2 += rx*rx + ry*ry + rz*rz;
        }
    }
    float rms = (float)sqrt(err2 / (double)total_f);
    if (out_rms) *out_rms = rms;
    out_h[0] = (float)h[0]; out_h[1] = (float)h[1]; out_h[2] = (float)h[2]; out_h[3] = 0.0f;
    return true;
}

static bool io_would_cycle(const EdRig *r, uint32_t b, int16_t cand_p) {
    int16_t cur = cand_p;
    uint32_t steps = 0u;
    while (cur >= 0 && steps++ <= r->bone_count) {
        if ((uint32_t)cur == b) return true;
        cur = r->bones[cur].parent;
    }
    return false;
}

static void io_reconstruct_rig(EdRig *r) {
    const uint32_t bc = r->bone_count;
    const float height = fmaxf(0.25f, r->bounds_max[3]);

    /* 1. Weighted vertex centroids c_b (w^2) and seam centroids c_{p,b} (min(wp, wb)) */
    double csum[ED_MAX_BONES][4];
    double seam_w[ED_MAX_BONES][ED_MAX_BONES];
    double seam_p[ED_MAX_BONES][ED_MAX_BONES][4];
    memset(csum, 0, sizeof(csum));
    memset(seam_w, 0, sizeof(seam_w));
    memset(seam_p, 0, sizeof(seam_p));

    if (r->lods && r->lods[0].verts) {
        const EdLodMesh *l0 = &r->lods[0];
        for (uint32_t v = 0u; v < l0->vert_count; ++v) {
            const EdLodVert *lv = &l0->verts[v];
            for (int a = 0; a < 4; ++a) {
                uint8_t ja = lv->joints[a];
                float wa = (float)lv->weights[a] / 255.0f;
                if (wa <= 0.0f || ja >= bc) continue;
                double w2 = (double)wa * wa;
                csum[ja][0] += w2 * lv->pos_ao[0];
                csum[ja][1] += w2 * lv->pos_ao[1];
                csum[ja][2] += w2 * lv->pos_ao[2];
                csum[ja][3] += w2;
                for (int k = a + 1; k < 4; ++k) {
                    uint8_t jb = lv->joints[k];
                    float wb = (float)lv->weights[k] / 255.0f;
                    if (wb <= 0.0f || jb >= bc || jb == ja) continue;
                    double mw = (wa < wb) ? wa : wb;
                    seam_w[ja][jb] += mw; seam_w[jb][ja] += mw;
                    for (int d = 0; d < 3; ++d) {
                        seam_p[ja][jb][d] += mw * lv->pos_ao[d];
                        seam_p[jb][ja][d] += mw * lv->pos_ao[d];
                    }
                }
            }
        }
    }

    float cent[ED_MAX_BONES][4];
    for (uint32_t b = 0u; b < bc; ++b) {
        if (csum[b][3] > 1e-8) {
            cent[b][0] = (float)(csum[b][0] / csum[b][3]);
            cent[b][1] = (float)(csum[b][1] / csum[b][3]);
            cent[b][2] = (float)(csum[b][2] / csum[b][3]);
        } else {
            cent[b][0] = 0.0f; cent[b][1] = 0.0f; cent[b][2] = 0.0f;
        }
        cent[b][3] = 1.0f;
        r->bones[b].role         = (uint8_t)io_classify_role(r->bones[b].name);
        r->bones[b].flags        = ED_BF_DEFORM;
        r->bones[b].falloff_p    = 2.0f;
        r->bones[b].weight_scale = 1.0f;
        r->bones[b].mass_kg      = fmaxf(0.5f, (float)csum[b][3] * 0.05f);
        r->bones[b].rest_rot[0]  = 0.0f;
        r->bones[b].rest_rot[1]  = 0.0f;
        r->bones[b].rest_rot[2]  = 0.0f;
        r->bones[b].rest_rot[3]  = 1.0f; /* I so anisotropic scale stays shear-free */
        r->bones[b].parent       = -1;
    }

    /* 2. Name-rule hierarchy + spatial/kinematic fallback */
    for (uint32_t b = 0u; b < bc; ++b) {
        int p = io_name_rule_parent(r, b);
        if (p >= 0 && (uint32_t)p != b && !io_would_cycle(r, b, (int16_t)p)) {
            r->bones[b].parent = (int16_t)p;
        } else if (p == -2 && b > 0u) {
            /* Fallback: minimize 0.5*||c_b - c_p|| + 2.0*rms_pivot - 0.3*seam_w */
            float best_score = 1e9f;
            int best_p = 0;
            for (uint32_t cp = 0u; cp < bc; ++cp) {
                if (cp == b || io_would_cycle(r, b, (int16_t)cp)) continue;
                float dx = cent[b][0]-cent[cp][0], dy = cent[b][1]-cent[cp][1], dz = cent[b][2]-cent[cp][2];
                float dist = sqrtf(dx*dx + dy*dy + dz*dz);
                float h_tmp[4], rms = 0.5f;
                (void)io_solve_kinematic_pivot(r, cp, b, cent[b], h_tmp, &rms);
                float sw = fminf(5.0f, (float)seam_w[cp][b] * 0.1f);
                float score = 0.5f * dist + 2.0f * rms - 0.3f * sw;
                if (score < best_score) { best_score = score; best_p = (int)cp; }
            }
            r->bones[b].parent = (int16_t)best_p;
        }
    }
    if (!ed_rig_rebuild_topo(r)) {
        /* Guarantee acyclic fallback */
        for (uint32_t b = 0u; b < bc; ++b) r->bones[b].parent = (b == 0u) ? -1 : 0;
        (void)ed_rig_rebuild_topo(r);
    }

    /* 3. Kinematic fixed-point heads */
    float cap_r = fmaxf(0.02f, height * 0.045f);
    for (uint32_t b = 0u; b < bc; ++b) {
        int16_t p = r->bones[b].parent;
        if (p < 0) {
            r->bones[b].head[0] = 0.0f; r->bones[b].head[1] = 0.0f; r->bones[b].head[2] = 0.0f;
            r->bones[b].head[3] = cap_r;
            r->bones[b].pivot_src = ED_PIV_CENTROID;
            continue;
        }
        float prior[4];
        if (seam_w[p][b] > 1e-3) {
            prior[0] = (float)(seam_p[p][b][0] / seam_w[p][b]);
            prior[1] = (float)(seam_p[p][b][1] / seam_w[p][b]);
            prior[2] = (float)(seam_p[p][b][2] / seam_w[p][b]);
        } else {
            memcpy(prior, cent[b], 12u);
        }
        prior[3] = 1.0f;

        float kh[4], rms = 1.0f;
        bool ok = io_solve_kinematic_pivot(r, (uint32_t)p, b, prior, kh, &rms);
        float dx = kh[0]-prior[0], dy = kh[1]-prior[1], dz = kh[2]-prior[2];
        float dp = sqrtf(dx*dx + dy*dy + dz*dz);
        if (ok && rms <= 0.02f && dp <= 0.5f * height) {
            r->bones[b].head[0] = kh[0];
            r->bones[b].head[1] = kh[1];
            r->bones[b].head[2] = kh[2];
            r->bones[b].pivot_src = ED_PIV_KINEMATIC;
        } else {
            r->bones[b].head[0] = prior[0];
            r->bones[b].head[1] = prior[1];
            r->bones[b].head[2] = prior[2];
            r->bones[b].pivot_src = ED_PIV_CENTROID;
        }
        r->bones[b].head[3] = cap_r;
    }

    /* 4. Rest tails from child heads (or centroid / parent direction for leaves) */
    for (uint32_t b = 0u; b < bc; ++b) {
        float avg[4] = { 0, 0, 0, 0 };
        uint32_t cnt = 0u;
        for (uint32_t ch = 0u; ch < bc; ++ch) {
            if (r->bones[ch].parent != (int16_t)b) continue;
            if (r->bones[b].role == ED_ROLE_HEAD && strstr(r->bones[ch].name, "jaw") != NULL) continue;
            if (r->bones[b].role == ED_ROLE_SPINE && r->bones[ch].role == ED_ROLE_LIMB) continue;
            if (r->bones[b].role == ED_ROLE_SPINE && r->bones[ch].role == ED_ROLE_WING) continue;
            if (r->bones[b].role == ED_ROLE_SPINE && r->bones[ch].role == ED_ROLE_PROP) continue;
            avg[0] += r->bones[ch].head[0];
            avg[1] += r->bones[ch].head[1];
            avg[2] += r->bones[ch].head[2];
            cnt += 1u;
        }
        if (cnt == 0u) {
            for (uint32_t ch = 0u; ch < bc; ++ch) {
                if (r->bones[ch].parent == (int16_t)b) {
                    avg[0] += r->bones[ch].head[0];
                    avg[1] += r->bones[ch].head[1];
                    avg[2] += r->bones[ch].head[2];
                    cnt += 1u;
                }
            }
        }
        const float *h = r->bones[b].head;
        float t[4] = { h[0], h[1], h[2], cap_r * 0.6f };
        bool set = false;
        if (cnt > 0u) {
            float tx = avg[0]/(float)cnt, ty = avg[1]/(float)cnt, tz = avg[2]/(float)cnt;
            float d = sqrtf((tx-h[0])*(tx-h[0]) + (ty-h[1])*(ty-h[1]) + (tz-h[2])*(tz-h[2]));
            if (d > 0.02f) { t[0]=tx; t[1]=ty; t[2]=tz; set = true; }
        }
        if (!set && csum[b][3] > 1e-8) {
            float dx = cent[b][0]-h[0], dy = cent[b][1]-h[1], dz = cent[b][2]-h[2];
            float d = sqrtf(dx*dx + dy*dy + dz*dz);
            if (d > 0.025f) {
                /* Centroid sits roughly mid-bone, so extend ~1.6x */
                float sc = fminf(1.6f, (0.35f * height) / d);
                t[0] = h[0] + dx * sc; t[1] = h[1] + dy * sc; t[2] = h[2] + dz * sc;
                set = true;
            }
        }
        if (!set) {
            int16_t p = r->bones[b].parent;
            float len = fmaxf(0.06f, height * 0.12f);
            if (p >= 0) {
                float dx = h[0]-r->bones[p].head[0], dy = h[1]-r->bones[p].head[1], dz = h[2]-r->bones[p].head[2];
                float d = sqrtf(dx*dx + dy*dy + dz*dz);
                if (d > 1e-4f) { t[0]=h[0]+dx/d*len; t[1]=h[1]+dy/d*len; t[2]=h[2]+dz/d*len; set=true; }
            }
            if (!set) { t[1] = h[1] + len; }
        }
        memcpy(r->bones[b].tail, t, 16u);
    }

    ed_rig_auto_mirror_pairs(r);
    ed_rig_recompute_bind(r);
}

static void io_decompose_all_clips(EdRig *r) {
    const uint32_t bc = r->bone_count;
    for (uint32_t ci = 0u; ci < BCR_CLIP_COUNT; ++ci) {
        EdClip *c = &r->clips[ci];
        if (!c->orig_m34 || !c->keys || c->frames == 0u) continue;
        for (uint32_t f = 0u; f < c->frames; ++f) {
            for (uint32_t ti = 0u; ti < bc; ++ti) {
                uint32_t b = r->topo[ti];
                int16_t p = r->bones[b].parent;
                EdMat34 mb;
                memcpy(mb.r, c->orig_m34 + ((size_t)f * bc + b) * 12u, 48u);
                EdMat34 rel = mb;
                if (p >= 0) {
                    EdMat34 mp;
                    memcpy(mp.r, c->orig_m34 + ((size_t)f * bc + (uint32_t)p) * 12u, 48u);
                    EdMat34 imp = io_m34_inv(&mp);
                    rel = io_m34_mul(&imp, &mb);
                }
                EdMat34 tmp = io_m34_mul(&r->bones[b].inv_bind, &rel);
                EdMat34 d   = io_m34_mul(&tmp, &r->bones[b].bind_model);
                EdKeyTrks *k = &c->keys[(size_t)f * bc + b];
                *k = io_key_ident(f);
                const float *pq = (f > 0u) ? c->keys[(size_t)(f - 1u) * bc + b].q : NULL;
                ed_rig_mat34_decompose(&d, k, pq);
                k->flags = 0u; /* clean -> lossless orig_m34 passthrough */
            }
        }
    }
}

/* -------------------------------------------------------------------------- */
/* Sidecar `<name>.rig.json` Load & Save                                      */
/* -------------------------------------------------------------------------- */

static void io_read_f4(NSArray *arr, float out[4], const float def[4]) {
    for (NSUInteger i = 0; i < 4; ++i) {
        out[i] = (arr && i < arr.count && [arr[i] isKindOfClass:[NSNumber class]])
            ? [arr[i] floatValue] : def[i];
    }
}

static void io_load_sidecar(EdRig *r, NSString *path) {
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) return;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![obj isKindOfClass:[NSDictionary class]]) return;
    NSDictionary *d = (NSDictionary *)obj;

    NSArray *bones = d[@"bones"];
    if ([bones isKindOfClass:[NSArray class]] && bones.count == r->bone_count) {
        bool names_match = true;
        for (uint32_t b = 0u; b < r->bone_count; ++b) {
            NSDictionary *bd = bones[b];
            if (![bd isKindOfClass:[NSDictionary class]]) { names_match = false; break; }
            NSString *nm = bd[@"name"];
            if (![nm isKindOfClass:[NSString class]] ||
                strcmp(nm.UTF8String, r->bones[b].name) != 0) {
                names_match = false; break;
            }
        }
        if (names_match) {
            for (uint32_t b = 0u; b < r->bone_count; ++b) {
                NSDictionary *bd = bones[b];
                EdBone *eb = &r->bones[b];
                if (bd[@"parent"]) eb->parent = (int16_t)[bd[@"parent"] intValue];
                if (bd[@"mirror"]) eb->mirror = (int16_t)[bd[@"mirror"] intValue];
                if (bd[@"role"])   eb->role   = (uint8_t)[bd[@"role"] unsignedIntValue];
                if (bd[@"collection"]) eb->collection = (uint8_t)([bd[@"collection"] unsignedIntValue] & 7u);
                if (bd[@"flags"])  eb->flags  = (uint8_t)[bd[@"flags"] unsignedIntValue];
                if (bd[@"roll"])   eb->roll   = [bd[@"roll"] floatValue];
                if (bd[@"falloff_p"]) eb->falloff_p = [bd[@"falloff_p"] floatValue];
                if (bd[@"weight_scale"]) eb->weight_scale = [bd[@"weight_scale"] floatValue];
                if (bd[@"mass_kg"]) eb->mass_kg = [bd[@"mass_kg"] floatValue];
                if ([bd[@"head"] isKindOfClass:[NSArray class]]) io_read_f4(bd[@"head"], eb->head, eb->head);
                if ([bd[@"tail"] isKindOfClass:[NSArray class]]) io_read_f4(bd[@"tail"], eb->tail, eb->tail);
                if ([bd[@"rest_rot"] isKindOfClass:[NSArray class]]) io_read_f4(bd[@"rest_rot"], eb->rest_rot, eb->rest_rot);
                eb->pivot_src = ED_PIV_SIDECAR;
            }
            if (!ed_rig_rebuild_topo(r)) {
                for (uint32_t b = 0u; b < r->bone_count; ++b) r->bones[b].parent = (b == 0u) ? -1 : 0;
                (void)ed_rig_rebuild_topo(r);
            }
            ed_rig_recompute_bind(r);
            io_decompose_all_clips(r);
        }
    }

    NSArray *chains = d[@"chains"];
    if ([chains isKindOfClass:[NSArray class]]) {
        r->chain_count = 0u;
        for (id item in chains) {
            if (r->chain_count >= ED_MAX_CHAINS) break;
            if (![item isKindOfClass:[NSDictionary class]]) continue;
            NSDictionary *cd = (NSDictionary *)item;
            EdLimbChain ch;
            memset(&ch, 0, sizeof(ch));
            ch.root = (uint8_t)[cd[@"root"] unsignedIntValue];
            ch.mid  = (uint8_t)[cd[@"mid"] unsignedIntValue];
            ch.end  = (uint8_t)[cd[@"end"] unsignedIntValue];
            ch.chain_len = (uint8_t)[cd[@"chain_len"] unsignedIntValue];
            ch.ik_mode   = (uint8_t)[cd[@"ik_mode"] unsignedIntValue];
            ch.has_manual_pole = (uint8_t)[cd[@"has_manual_pole"] unsignedIntValue];
            ch.max_stretch = cd[@"max_stretch"] ? [cd[@"max_stretch"] floatValue] : 1.0f;
            float def0[4] = { 0, 0, 1, ED_RIG_SOFT_IK_DEFAULT };
            io_read_f4(cd[@"pole_local"], ch.pole_local, def0);
            io_read_f4(cd[@"last_v"], ch.last_v, def0);
            if (ch.root < r->bone_count && ch.mid < r->bone_count && ch.end < r->bone_count) {
                r->chains[r->chain_count++] = ch;
            }
        }
    }

    NSArray *clips = d[@"clips"];
    if ([clips isKindOfClass:[NSArray class]]) {
        for (uint32_t ci = 0u; ci < BCR_CLIP_COUNT && ci < clips.count; ++ci) {
            NSDictionary *cd = clips[ci];
            if (![cd isKindOfClass:[NSDictionary class]]) continue;
            EdClip *c = &r->clips[ci];
            if (cd[@"mod_speed"])      c->mod_speed      = [cd[@"mod_speed"] floatValue];
            if (cd[@"mod_exaggerate"]) c->mod_exaggerate = [cd[@"mod_exaggerate"] floatValue];
            if (cd[@"mod_overlap_s"])  c->mod_overlap_s  = [cd[@"mod_overlap_s"] floatValue];
            if (cd[@"mod_snap"])       c->mod_snap       = [cd[@"mod_snap"] floatValue];
            if (cd[@"mod_ground_pin"]) c->mod_ground_pin = (uint8_t)[cd[@"mod_ground_pin"] unsignedIntValue];
            float z4[4] = { 0, 0, 0, 0 };
            if ([cd[@"treadmill_vel"] isKindOfClass:[NSArray class]]) {
                io_read_f4(cd[@"treadmill_vel"], c->treadmill_vel, z4);
            }
            NSArray *pins = cd[@"pins"];
            if ([pins isKindOfClass:[NSArray class]]) {
                c->pin_count = 0u;
                for (id pi in pins) {
                    if (c->pin_count >= ED_MAX_PINS || ![pi isKindOfClass:[NSDictionary class]]) continue;
                    NSDictionary *pd = (NSDictionary *)pi;
                    EdPinSpan ps;
                    memset(&ps, 0, sizeof(ps));
                    float qid[4] = { 0, 0, 0, 1 };
                    io_read_f4(pd[@"pos_w"], ps.pos_w, z4);
                    io_read_f4(pd[@"rot_w"], ps.rot_w, qid);
                    io_read_f4(pd[@"treadmill_vel"], ps.treadmill_vel, z4);
                    ps.f_start   = (uint16_t)[pd[@"f_start"] unsignedIntValue];
                    ps.f_end     = (uint16_t)[pd[@"f_end"] unsignedIntValue];
                    ps.bone      = (uint8_t)[pd[@"bone"] unsignedIntValue];
                    ps.chain_len = (uint8_t)[pd[@"chain_len"] unsignedIntValue];
                    ps.flags     = (uint8_t)[pd[@"flags"] unsignedIntValue];
                    if (ps.bone < r->bone_count) c->pins[c->pin_count++] = ps;
                }
            }
            NSArray *springs = cd[@"springs"];
            if ([springs isKindOfClass:[NSArray class]]) {
                for (id si in springs) {
                    if (![si isKindOfClass:[NSDictionary class]]) continue;
                    NSDictionary *sd = (NSDictionary *)si;
                    uint32_t b = [sd[@"bone"] unsignedIntValue];
                    if (b >= r->bone_count) continue;
                    EdSpringCfg *sc = &c->springs[b];
                    sc->enabled       = (uint8_t)[sd[@"enabled"] unsignedIntValue];
                    sc->preset_id     = (uint8_t)[sd[@"preset_id"] unsignedIntValue];
                    sc->twist_lock    = (uint8_t)[sd[@"twist_lock"] unsignedIntValue];
                    sc->freq_hz       = [sd[@"freq_hz"] floatValue];
                    sc->damping       = [sd[@"damping"] floatValue];
                    sc->gravity       = [sd[@"gravity"] floatValue];
                    sc->drag_fwd      = [sd[@"drag_fwd"] floatValue];
                    sc->max_angle_rad = [sd[@"max_angle_rad"] floatValue];
                    sc->stretch_amp   = [sd[@"stretch_amp"] floatValue];
                    sc->weight        = [sd[@"weight"] floatValue];
                }
            }
            NSArray *keys = cd[@"sparse_keys"];
            if ([keys isKindOfClass:[NSArray class]] && c->keys) {
                for (id ki in keys) {
                    if (![ki isKindOfClass:[NSDictionary class]]) continue;
                    NSDictionary *kd = (NSDictionary *)ki;
                    uint32_t f = [kd[@"f"] unsignedIntValue];
                    uint32_t b = [kd[@"b"] unsignedIntValue];
                    if (f >= c->frames || b >= r->bone_count) continue;
                    EdKeyTrks *k = &c->keys[(size_t)f * r->bone_count + b];
                    if ([kd[@"t"] isKindOfClass:[NSArray class]]) io_read_f4(kd[@"t"], k->t, k->t);
                    if ([kd[@"q"] isKindOfClass:[NSArray class]]) io_read_f4(kd[@"q"], k->q, k->q);
                    if ([kd[@"s"] isKindOfClass:[NSArray class]]) io_read_f4(kd[@"s"], k->s, k->s);
                    if ([kd[@"k"] isKindOfClass:[NSArray class]]) io_read_f4(kd[@"k"], k->k, k->k);
                    if ([kd[@"ease_cp"] isKindOfClass:[NSArray class]]) io_read_f4(kd[@"ease_cp"], k->ease_cp, k->ease_cp);
                    if (kd[@"flags"])  k->flags  = (uint8_t)[kd[@"flags"] unsignedIntValue];
                    if (kd[@"interp"]) k->interp = (uint8_t)[kd[@"interp"] unsignedIntValue];
                    if (kd[@"kind"])   k->kind   = (uint8_t)[kd[@"kind"] unsignedIntValue];
                    if (kd[@"ease"])   k->ease   = (uint8_t)[kd[@"ease"] unsignedIntValue];
                }
            }
        }
    }
}

bool ed_rig_save_sidecar(const EdRig *r, const char *rig_json_path, bool full_fsync,
                         char *err, size_t err_cap) {
    if (!r || !rig_json_path || rig_json_path[0] == '\0') {
        io_set_err(err, err_cap, "invalid arguments to ed_rig_save_sidecar");
        return false;
    }
    /* Guard against accidentally writing a *.cjson sidecar */
    size_t plen = strlen(rig_json_path);
    if (plen >= 6u && strcmp(rig_json_path + plen - 6u, ".cjson") == 0) {
        io_set_err(err, err_cap, "refusing to save sidecar with .cjson extension");
        return false;
    }

    @autoreleasepool {
        NSMutableArray *bones = [NSMutableArray arrayWithCapacity:r->bone_count];
        for (uint32_t b = 0u; b < r->bone_count; ++b) {
            const EdBone *eb = &r->bones[b];
            [bones addObject:@{
                @"name": [NSString stringWithUTF8String:eb->name] ?: @"",
                @"parent": @(eb->parent),
                @"mirror": @(eb->mirror),
                @"role": @(eb->role),
                @"collection": @(eb->collection),
                @"flags": @(eb->flags),
                @"roll": @(eb->roll),
                @"falloff_p": @(eb->falloff_p),
                @"weight_scale": @(eb->weight_scale),
                @"mass_kg": @(eb->mass_kg),
                @"head": @[@(eb->head[0]), @(eb->head[1]), @(eb->head[2]), @(eb->head[3])],
                @"tail": @[@(eb->tail[0]), @(eb->tail[1]), @(eb->tail[2]), @(eb->tail[3])],
                @"rest_rot": @[@(eb->rest_rot[0]), @(eb->rest_rot[1]), @(eb->rest_rot[2]), @(eb->rest_rot[3])],
            }];
        }

        NSMutableArray *chains = [NSMutableArray arrayWithCapacity:r->chain_count];
        for (uint32_t i = 0u; i < r->chain_count; ++i) {
            const EdLimbChain *ch = &r->chains[i];
            [chains addObject:@{
                @"root": @(ch->root), @"mid": @(ch->mid), @"end": @(ch->end),
                @"chain_len": @(ch->chain_len), @"ik_mode": @(ch->ik_mode),
                @"has_manual_pole": @(ch->has_manual_pole), @"max_stretch": @(ch->max_stretch),
                @"pole_local": @[@(ch->pole_local[0]), @(ch->pole_local[1]), @(ch->pole_local[2]), @(ch->pole_local[3])],
                @"last_v": @[@(ch->last_v[0]), @(ch->last_v[1]), @(ch->last_v[2]), @(ch->last_v[3])],
            }];
        }

        NSMutableArray *clips = [NSMutableArray arrayWithCapacity:BCR_CLIP_COUNT];
        for (uint32_t ci = 0u; ci < BCR_CLIP_COUNT; ++ci) {
            const EdClip *c = &r->clips[ci];
            NSMutableArray *pins = [NSMutableArray arrayWithCapacity:c->pin_count];
            for (uint32_t i = 0u; i < c->pin_count; ++i) {
                const EdPinSpan *ps = &c->pins[i];
                [pins addObject:@{
                    @"pos_w": @[@(ps->pos_w[0]), @(ps->pos_w[1]), @(ps->pos_w[2]), @(ps->pos_w[3])],
                    @"rot_w": @[@(ps->rot_w[0]), @(ps->rot_w[1]), @(ps->rot_w[2]), @(ps->rot_w[3])],
                    @"treadmill_vel": @[@(ps->treadmill_vel[0]), @(ps->treadmill_vel[1]), @(ps->treadmill_vel[2]), @(ps->treadmill_vel[3])],
                    @"f_start": @(ps->f_start), @"f_end": @(ps->f_end),
                    @"bone": @(ps->bone), @"chain_len": @(ps->chain_len), @"flags": @(ps->flags),
                }];
            }
            NSMutableArray *springs = [NSMutableArray array];
            for (uint32_t b = 0u; b < r->bone_count; ++b) {
                const EdSpringCfg *sc = &c->springs[b];
                if (!sc->enabled) continue;
                [springs addObject:@{
                    @"bone": @(b), @"enabled": @(sc->enabled), @"preset_id": @(sc->preset_id),
                    @"twist_lock": @(sc->twist_lock), @"freq_hz": @(sc->freq_hz),
                    @"damping": @(sc->damping), @"gravity": @(sc->gravity),
                    @"drag_fwd": @(sc->drag_fwd), @"max_angle_rad": @(sc->max_angle_rad),
                    @"stretch_amp": @(sc->stretch_amp), @"weight": @(sc->weight),
                }];
            }
            NSMutableArray *skeys = [NSMutableArray array];
            if (c->keys) {
                for (uint32_t f = 0u; f < c->frames; ++f) {
                    for (uint32_t b = 0u; b < r->bone_count; ++b) {
                        const EdKeyTrks *k = &c->keys[(size_t)f * r->bone_count + b];
                        if ((k->flags & (ED_KF_SPARSE | ED_KF_DIRTY)) == 0u) continue;
                        NSMutableDictionary *kd = [@{
                            @"f": @(f), @"b": @(b),
                            @"t": @[@(k->t[0]), @(k->t[1]), @(k->t[2]), @(0.0f)],
                            @"q": @[@(k->q[0]), @(k->q[1]), @(k->q[2]), @(k->q[3])],
                            @"s": @[@(k->s[0]), @(k->s[1]), @(k->s[2]), @(1.0f)],
                            @"ease_cp": @[@(k->ease_cp[0]), @(k->ease_cp[1]), @(k->ease_cp[2]), @(k->ease_cp[3])],
                            @"flags": @(k->flags), @"interp": @(k->interp),
                            @"kind": @(k->kind), @"ease": @(k->ease),
                        } mutableCopy];
                        if (fabsf(k->k[0]) > 1e-6f || fabsf(k->k[1]) > 1e-6f || fabsf(k->k[2]) > 1e-6f) {
                            kd[@"k"] = @[@(k->k[0]), @(k->k[1]), @(k->k[2]), @(0.0f)];
                        }
                        [skeys addObject:kd];
                    }
                }
            }
            [clips addObject:@{
                @"name": [NSString stringWithUTF8String:c->name] ?: @"",
                @"mod_speed": @(c->mod_speed),
                @"mod_exaggerate": @(c->mod_exaggerate),
                @"mod_overlap_s": @(c->mod_overlap_s),
                @"mod_snap": @(c->mod_snap),
                @"mod_ground_pin": @(c->mod_ground_pin),
                @"treadmill_vel": @[@(c->treadmill_vel[0]), @(c->treadmill_vel[1]), @(c->treadmill_vel[2]), @(0.0f)],
                @"pins": pins,
                @"springs": springs,
                @"sparse_keys": skeys,
            }];
        }

        NSDictionary *root = @{
            @"version": @(1),
            @"name": [NSString stringWithUTF8String:r->name] ?: @"",
            @"arch": @(r->arch),
            @"source_hash": [NSString stringWithFormat:@"%016llx", (unsigned long long)r->source_hash],
            @"bones": bones,
            @"chains": chains,
            @"clips": clips,
        };
        NSError *jerr = nil;
        NSData *data = [NSJSONSerialization dataWithJSONObject:root
                                                       options:NSJSONWritingPrettyPrinted
                                                         error:&jerr];
        if (!data) {
            io_set_err(err, err_cap, "JSON encode failed: %s",
                       jerr.localizedDescription.UTF8String ?: "unknown");
            return false;
        }
        return ed_bcr_write_atomic(rig_json_path, data.bytes, data.length, full_fsync, err, err_cap);
    }
}

/* -------------------------------------------------------------------------- */
/* `.cjson` Load, Free, Validate, Save & Round-Trip Verification              */
/* -------------------------------------------------------------------------- */

static void io_quantize_weights_f(const uint8_t j_in[4], const float w_in[4],
                                  uint32_t bc, uint8_t j_out[4], uint8_t w_out[4]) {
    float wf[4]; uint8_t jf[4], ord[4];
    double sum = 0.0;
    for (uint32_t k = 0u; k < 4u; ++k) {
        jf[k] = (j_in[k] < bc) ? j_in[k] : 0u;
        wf[k] = (isfinite(w_in[k]) && w_in[k] > 0.0f) ? w_in[k] : 0.0f;
        ord[k] = (uint8_t)k;
        sum += wf[k];
    }
    for (uint32_t a = 0u; a < 4u; ++a) {
        for (uint32_t b = a + 1u; b < 4u; ++b) {
            if (wf[b] > wf[a] || (wf[b] == wf[a] && ord[b] < ord[a])) {
                float tw = wf[a]; wf[a] = wf[b]; wf[b] = tw;
                uint8_t tj = jf[a]; jf[a] = jf[b]; jf[b] = tj;
                uint8_t to = ord[a]; ord[a] = ord[b]; ord[b] = to;
            }
        }
    }
    if (sum <= 1e-12) {
        j_out[0] = jf[0]; j_out[1] = 0; j_out[2] = 0; j_out[3] = 0;
        w_out[0] = 255;   w_out[1] = 0; w_out[2] = 0; w_out[3] = 0;
        return;
    }
    int q[4], qsum = 0;
    double inv = 255.0 / sum;
    for (uint32_t k = 0u; k < 4u; ++k) {
        int v = (int)lrint((double)wf[k] * inv);
        if (v < 0) v = 0;
        if (v > 255) v = 255;
        q[k] = v; qsum += v;
    }
    int rem = 255 - qsum;
    for (uint32_t k = 0u; k < 4u && rem != 0; ++k) {
        if (rem > 0) { int add = 255 - q[k]; if (add > rem) add = rem; q[k] += add; rem -= add; }
        else         { int sub = q[k]; if (sub > -rem) sub = -rem; q[k] -= sub; rem += sub; }
    }
    for (uint32_t k = 0u; k < 4u; ++k) ord[k] = (uint8_t)k;
    for (uint32_t a = 0u; a < 4u; ++a) {
        for (uint32_t b = a + 1u; b < 4u; ++b) {
            if (q[b] > q[a] || (q[b] == q[a] && ord[b] < ord[a])) {
                int tq = q[a]; q[a] = q[b]; q[b] = tq;
                uint8_t tj = jf[a]; jf[a] = jf[b]; jf[b] = tj;
                uint8_t to = ord[a]; ord[a] = ord[b]; ord[b] = to;
            }
        }
    }
    for (uint32_t k = 0u; k < 4u; ++k) { j_out[k] = jf[k]; w_out[k] = (uint8_t)q[k]; }
}

void ed_rig_free(EdRig *r) {
    if (!r) return;
    for (uint32_t ci = 0u; ci < BCR_CLIP_COUNT; ++ci) {
        EdClip *c = &r->clips[ci];
        free(c->keys);
        free(c->orig_m34);
        free(c->baked_f16);
        for (uint32_t li = 0u; li < ED_MAX_LAYERS; ++li) {
            free(c->layers[li].keys);
        }
    }
    if (r->lods) {
        for (uint32_t l = 0u; l < BCR_LOD_COUNT; ++l) {
            free(r->lods[l].verts);
            free(r->lods[l].indices);
        }
        free(r->lods);
    }
    if (r->weld) {
        ed_skin_free_weld(r->weld);
        r->weld = NULL;
    }
    free(r->weights_f32);
    free(r->dropped_w);
    memset(r, 0, sizeof(*r));
}

bool ed_rig_load(const char *cjson_path, EdRig *out, char *err, size_t err_cap) {
    if (!cjson_path || !out) {
        io_set_err(err, err_cap, "null argument to ed_rig_load");
        return false;
    }
    memset(out, 0, sizeof(*out));

    @autoreleasepool {
        NSString *path = [NSString stringWithUTF8String:cjson_path];
        if (!path) { io_set_err(err, err_cap, "invalid UTF-8 path"); return false; }
        NSError *nerr = nil;
        NSData *data = [NSData dataWithContentsOfFile:path options:NSDataReadingUncached error:&nerr];
        if (!data) {
            io_set_err(err, err_cap, "read '%s' failed: %s",
                       cjson_path, nerr.localizedDescription.UTF8String ?: "unknown");
            return false;
        }
        id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&nerr];
        if (![obj isKindOfClass:[NSDictionary class]]) {
            io_set_err(err, err_cap, "invalid JSON in '%s': %s",
                       cjson_path, nerr.localizedDescription.UTF8String ?: "not object");
            return false;
        }
        NSDictionary *d = (NSDictionary *)obj;
        uint32_t bc = [d[@"bone_count"] unsignedIntValue];
        uint32_t arch = [d[@"arch"] unsignedIntValue];
        uint32_t hb = [d[@"head_bone"] unsignedIntValue];
        if (bc == 0u || bc > ED_MAX_BONES || arch >= ED_MAX_ARCHES || hb >= bc) {
            io_set_err(err, err_cap, "invalid header (arch=%u bones=%u head=%u)", arch, bc, hb);
            return false;
        }

        out->arch = arch;
        out->bone_count = bc;
        out->head_bone = hb;
        out->collection_vis_mask = 0xFFu;
        out->source_hash = io_fnv1a64(data.bytes, data.length);

        NSString *nm = [d[@"name"] isKindOfClass:[NSString class]] ? d[@"name"] : @"creature";
        snprintf(out->name, sizeof(out->name), "%s", nm.UTF8String);
        NSString *dir = [path stringByDeletingLastPathComponent];
        snprintf(out->source_dir, sizeof(out->source_dir), "%s", dir.UTF8String ?: ".");

        NSArray *hl = d[@"head_local"];
        NSArray *bmin = d[@"bounds_min"];
        NSArray *bmax = d[@"bounds_max"];
        if (![hl isKindOfClass:[NSArray class]] || hl.count < 3 ||
            ![bmin isKindOfClass:[NSArray class]] || bmin.count < 3 ||
            ![bmax isKindOfClass:[NSArray class]] || bmax.count < 3) {
            io_set_err(err, err_cap, "missing head_local/bounds_min/bounds_max");
            return false;
        }
        out->head_local[0] = [hl[0] floatValue];
        out->head_local[1] = [hl[1] floatValue];
        out->head_local[2] = [hl[2] floatValue];
        out->head_local[3] = d[@"head_radius"] ? [d[@"head_radius"] floatValue] : 0.2f;
        out->bounds_min[0] = [bmin[0] floatValue];
        out->bounds_min[1] = [bmin[1] floatValue];
        out->bounds_min[2] = [bmin[2] floatValue];
        out->bounds_min[3] = d[@"radius"] ? [d[@"radius"] floatValue] : 0.5f;
        out->bounds_max[0] = [bmax[0] floatValue];
        out->bounds_max[1] = [bmax[1] floatValue];
        out->bounds_max[2] = [bmax[2] floatValue];
        out->bounds_max[3] = d[@"height"] ? [d[@"height"] floatValue] : 1.0f;

        NSArray *bnames = d[@"bone_names"];
        if (![bnames isKindOfClass:[NSArray class]] || bnames.count != bc) {
            io_set_err(err, err_cap, "bone_names count mismatch");
            return false;
        }
        for (uint32_t b = 0u; b < bc; ++b) {
            NSString *bn = [bnames[b] isKindOfClass:[NSString class]] ? bnames[b] : @"bone";
            snprintf(out->bones[b].name, sizeof(out->bones[b].name), "%s", bn.UTF8String);
        }

        /* Clips */
        NSArray *clips = d[@"clips"];
        if (![clips isKindOfClass:[NSArray class]] || clips.count < BCR_CLIP_COUNT) {
            io_set_err(err, err_cap, "expected %u clips", (unsigned)BCR_CLIP_COUNT);
            ed_rig_free(out);
            return false;
        }
        for (uint32_t ci = 0u; ci < BCR_CLIP_COUNT; ++ci) {
            NSDictionary *cd = clips[ci];
            if (![cd isKindOfClass:[NSDictionary class]]) {
                io_set_err(err, err_cap, "clip %u is not an object", ci);
                ed_rig_free(out);
                return false;
            }
            EdClip *c = &out->clips[ci];
            NSString *cn = [cd[@"name"] isKindOfClass:[NSString class]]
                ? cd[@"name"] : [NSString stringWithUTF8String:kClipNames[ci]];
            snprintf(c->name, sizeof(c->name), "%s", cn.UTF8String);
            c->frames = [cd[@"frames"] unsignedIntValue];
            c->fps    = [cd[@"fps"] floatValue];
            c->loop   = [cd[@"loop"] boolValue] ? 1u : 0u;
            c->mod_speed = 1.0f;
            c->mod_exaggerate = 1.0f;
            c->layer_count = 1u;
            snprintf(c->layers[0].name, sizeof(c->layers[0].name), "Base");
            c->layers[0].bone_mask = 0x0FFFFFFFu;
            c->layers[0].weight = 1.0f;
            c->layers[0].kind = ED_LAYER_KIND_BASE;

            NSArray *bm = cd[@"bones"];
            size_t need = (size_t)c->frames * bc * 12u;
            if (c->frames == 0u || c->frames > ED_RIG_MAX_CLIP_FRAMES ||
                ![bm isKindOfClass:[NSArray class]] || bm.count != need) {
                io_set_err(err, err_cap, "clip %u invalid frames/bones array", ci);
                ed_rig_free(out);
                return false;
            }
            c->orig_m34 = (float *)malloc(need * sizeof(float));
            c->keys     = (EdKeyTrks *)malloc((size_t)c->frames * bc * sizeof(EdKeyTrks));
            if (!c->orig_m34 || !c->keys) {
                io_set_err(err, err_cap, "out of memory loading clip %u", ci);
                ed_rig_free(out);
                return false;
            }
            for (size_t i = 0u; i < need; ++i) {
                c->orig_m34[i] = [bm[i] floatValue];
            }
        }

        /* LODs */
        NSArray *lods = d[@"lods"];
        if (![lods isKindOfClass:[NSArray class]] || lods.count < BCR_LOD_COUNT) {
            io_set_err(err, err_cap, "expected %u lods", (unsigned)BCR_LOD_COUNT);
            ed_rig_free(out);
            return false;
        }
        out->lods = (EdLodMesh *)calloc(BCR_LOD_COUNT, sizeof(EdLodMesh));
        if (!out->lods) { ed_rig_free(out); return false; }

        for (uint32_t l = 0u; l < BCR_LOD_COUNT; ++l) {
            NSDictionary *ld = lods[l];
            if (![ld isKindOfClass:[NSDictionary class]]) {
                io_set_err(err, err_cap, "lod %u invalid", l);
                ed_rig_free(out); return false;
            }
            NSArray *pos = ld[@"positions"];
            NSArray *nrm = ld[@"normals"];
            NSArray *ao  = ld[@"ao"];
            NSArray *col = ld[@"colors"];
            NSArray *jnt = ld[@"joints"];
            NSArray *wgt = ld[@"weights"];
            NSArray *met = ld[@"meta"];
            NSArray *idx = ld[@"indices"];
            if (![pos isKindOfClass:[NSArray class]] || pos.count == 0 || (pos.count % 3) != 0 ||
                ![idx isKindOfClass:[NSArray class]] || idx.count == 0 || (idx.count % 3) != 0) {
                io_set_err(err, err_cap, "lod %u missing positions/indices", l);
                ed_rig_free(out); return false;
            }
            uint32_t vc = (uint32_t)(pos.count / 3u);
            uint32_t ic = (uint32_t)idx.count;
            if (vc > 65535u ||
                ![nrm isKindOfClass:[NSArray class]] || nrm.count != (size_t)vc * 3u ||
                ![jnt isKindOfClass:[NSArray class]] || jnt.count != (size_t)vc * 4u ||
                ![wgt isKindOfClass:[NSArray class]] || wgt.count != (size_t)vc * 4u) {
                io_set_err(err, err_cap, "lod %u attribute length mismatch", l);
                ed_rig_free(out); return false;
            }
            EdLodMesh *lm = &out->lods[l];
            lm->vert_count  = vc;
            lm->index_count = ic;
            lm->verts   = (EdLodVert *)calloc(vc, sizeof(EdLodVert));
            lm->indices = (uint16_t *)malloc((size_t)ic * sizeof(uint16_t));
            if (!lm->verts || !lm->indices) { ed_rig_free(out); return false; }

            bool has_ao  = [ao  isKindOfClass:[NSArray class]] && ao.count  == vc;
            bool has_col = [col isKindOfClass:[NSArray class]] && col.count == (size_t)vc * 4u;
            bool has_met = [met isKindOfClass:[NSArray class]] && met.count == (size_t)vc * 4u;

            for (uint32_t v = 0u; v < vc; ++v) {
                EdLodVert *ev = &lm->verts[v];
                ev->pos_ao[0] = [pos[v*3u+0u] floatValue];
                ev->pos_ao[1] = [pos[v*3u+1u] floatValue];
                ev->pos_ao[2] = [pos[v*3u+2u] floatValue];
                ev->pos_ao[3] = has_ao ? [ao[v] floatValue] : 1.0f;
                ev->nrm[0] = [nrm[v*3u+0u] floatValue];
                ev->nrm[1] = [nrm[v*3u+1u] floatValue];
                ev->nrm[2] = [nrm[v*3u+2u] floatValue];
                ev->nrm[3] = 0.0f;
                if (has_col) {
                    for (uint32_t k = 0u; k < 4u; ++k) {
                        int cv = [col[v*4u+k] intValue];
                        ev->color_rgba[k] = (uint8_t)(cv < 0 ? 0 : (cv > 255 ? 255 : cv));
                    }
                } else {
                    ev->color_rgba[0] = ev->color_rgba[1] = ev->color_rgba[2] = 200u;
                    ev->color_rgba[3] = 128u;
                }
                uint8_t ji[4]; float wi[4];
                for (uint32_t k = 0u; k < 4u; ++k) {
                    int jv = [jnt[v*4u+k] intValue];
                    ji[k] = (jv >= 0 && (uint32_t)jv < bc) ? (uint8_t)jv : 0u;
                    wi[k] = [wgt[v*4u+k] floatValue];
                }
                io_quantize_weights_f(ji, wi, bc, ev->joints, ev->weights);
                if (has_met) {
                    for (uint32_t k = 0u; k < 4u; ++k) {
                        int mv = [met[v*4u+k] intValue];
                        ev->meta[k] = (uint8_t)(mv < 0 ? 0 : (mv > 255 ? 255 : mv));
                    }
                }
            }
            for (uint32_t i = 0u; i < ic; ++i) {
                uint32_t iv = [idx[i] unsignedIntValue];
                lm->indices[i] = (iv < vc) ? (uint16_t)iv : 0u;
            }
        }

        /* Reconstruct hierarchy, kinematic heads/tails, mirror pairs & TRKS keys */
        io_reconstruct_rig(out);
        io_decompose_all_clips(out);
        (void)ed_ik_auto_detect_chains(out);

        /* Override with authoritative `<name>.rig.json` sidecar if present */
        NSString *sidecar = [dir stringByAppendingPathComponent:
                             [NSString stringWithFormat:@"%s.rig.json", out->name]];
        if ([[NSFileManager defaultManager] fileExistsAtPath:sidecar]) {
            io_load_sidecar(out, sidecar);
        }

        /* Pre-warm cached FP16 BAT matrices */
        ed_rig_eval_all_dirty(out);
        return true;
    }
}

bool ed_rig_load_arch(const char *assets_dir, uint32_t arch, EdRig *out, char *err, size_t err_cap) {
    if (!assets_dir || arch >= ED_MAX_ARCHES || !out) {
        io_set_err(err, err_cap, "invalid arguments to ed_rig_load_arch");
        return false;
    }
    const char *nm = ed_rig_arch_name(arch);
    char p[512];
    snprintf(p, sizeof(p), "%s/creatures/%s/%s.cjson", assets_dir, nm, nm);
    if (ed_rig_load(p, out, err, err_cap)) return true;
    snprintf(p, sizeof(p), "%s/creatures_extra/%s/%s.cjson", assets_dir, nm, nm);
    if (ed_rig_load(p, out, err, err_cap)) return true;
    snprintf(p, sizeof(p), "%s/creatures_extra/%s.cjson", assets_dir, nm);
    if (ed_rig_load(p, out, err, err_cap)) return true;
    snprintf(p, sizeof(p), "%s/%s/%s.cjson", assets_dir, nm, nm);
    return ed_rig_load(p, out, err, err_cap);
}

bool ed_rig_validate(const EdRig *r, char *err, size_t err_cap) {
    if (!r || r->bone_count == 0u || r->bone_count > ED_MAX_BONES) {
        io_set_err(err, err_cap, "invalid bone_count");
        return false;
    }
    if (r->head_bone >= r->bone_count) {
        io_set_err(err, err_cap, "head_bone %u >= bone_count %u", r->head_bone, r->bone_count);
        return false;
    }
    EdRig tmp = *r;
    if (!ed_rig_rebuild_topo(&tmp)) {
        io_set_err(err, err_cap, "bone hierarchy contains a cycle or invalid parent");
        return false;
    }
    for (uint32_t ci = 0u; ci < BCR_CLIP_COUNT; ++ci) {
        const EdClip *c = &r->clips[ci];
        if (c->frames == 0u || !isfinite(c->fps) || c->fps <= 0.0f) {
            io_set_err(err, err_cap, "clip %u invalid frames/fps", ci);
            return false;
        }
        EdPoseSample pose;
        for (uint32_t f = 0u; f < c->frames; ++f) {
            ed_rig_eval_frame(r, ci, f, &pose);
            for (uint32_t b = 0u; b < r->bone_count; ++b) {
                for (int i = 0; i < 12; ++i) {
                    float v = pose.skin[b].r[i];
                    if (!isfinite(v) || fabsf(v) > 60000.0f) {
                        io_set_err(err, err_cap, "clip %u frame %u bone %u non-finite or >60000", ci, f, b);
                        return false;
                    }
                }
                const float *mr = pose.skin[b].r;
                double c0 = sqrt((double)mr[0]*mr[0] + (double)mr[4]*mr[4] + (double)mr[8]*mr[8]);
                double c1 = sqrt((double)mr[1]*mr[1] + (double)mr[5]*mr[5] + (double)mr[9]*mr[9]);
                double c2 = sqrt((double)mr[2]*mr[2] + (double)mr[6]*mr[6] + (double)mr[10]*mr[10]);
                double det = io_m34_det(&pose.skin[b]);
                /* det is cubic (volume) scale: enforce >= 0.01 linear scale per axis,
                 * det > 0.01^3 (1e-6), and normalized orthogonality det/(c0*c1*c2) > 0.01
                 * (allows valid uniform shrink-away props such as rift_archon orb at s=0.067). */
                if (!isfinite(det) || c0 <= 0.01 || c1 <= 0.01 || c2 <= 0.01 ||
                    det <= 1e-6 || det <= 0.01 * c0 * c1 * c2) {
                    io_set_err(err, err_cap, "clip %u frame %u bone %u degenerate/inverted (det=%.4g cols=%.3g,%.3g,%.3g)",
                               ci, f, b, det, c0, c1, c2);
                    return false;
                }
            }
        }
    }
    return true;
}

bool ed_rig_verify_roundtrip(const EdRig *r, float *out_max_err, uint32_t *out_f16_diffs) {
    if (out_max_err) *out_max_err = 0.0f;
    if (out_f16_diffs) *out_f16_diffs = 0u;
    if (!r || r->bone_count == 0u) return false;

    float max_err = 0.0f;
    uint32_t diffs = 0u;
    const uint32_t bc = r->bone_count;

    for (uint32_t ci = 0u; ci < BCR_CLIP_COUNT; ++ci) {
        const EdClip *c = &r->clips[ci];
        if (!c->orig_m34) continue;
        EdPoseSample pose;
        for (uint32_t f = 0u; f < c->frames; ++f) {
            ed_rig_eval_frame(r, ci, f, &pose);
            for (uint32_t b = 0u; b < bc; ++b) {
                const float *ref = c->orig_m34 + ((size_t)f * bc + b) * 12u;
                for (uint32_t i = 0u; i < 12u; ++i) {
                    float e = fabsf(pose.skin[b].r[i] - ref[i]);
                    if (!isfinite(e) || e > max_err) max_err = e;
                    if (ed_bcr_f32_to_f16_canon(pose.skin[b].r[i]) !=
                        ed_bcr_f32_to_f16_canon(ref[i])) {
                        diffs += 1u;
                    }
                }
            }
        }
    }
    if (out_max_err) *out_max_err = max_err;
    if (out_f16_diffs) *out_f16_diffs = diffs;
    return isfinite(max_err) && max_err < 1e-5f && diffs == 0u;
}

void ed_rig_update_bounds(EdRig *r) {
    if (!r || !r->lods || !r->lods[0].verts || r->lods[0].vert_count == 0u) return;
    const EdLodMesh *l0 = &r->lods[0];
    float mn[4] = { 1e9f, 1e9f, 1e9f, r->bounds_min[3] };
    float mx[4] = { -1e9f, -1e9f, -1e9f, r->bounds_max[3] };

    for (uint32_t v = 0u; v < l0->vert_count; ++v) {
        const float *p = l0->verts[v].pos_ao;
        for (int i = 0; i < 3; ++i) {
            if (p[i] < mn[i]) mn[i] = p[i];
            if (p[i] > mx[i]) mx[i] = p[i];
        }
    }
    /* Expand with skinned LOD0 vertices (stride 1 for exactness; <= 4k verts is < 1 ms) */
    EdPoseSample pose;
    for (uint32_t ci = 0u; ci < BCR_CLIP_COUNT; ++ci) {
        const EdClip *c = &r->clips[ci];
        for (uint32_t f = 0u; f < c->frames; ++f) {
            ed_rig_eval_frame(r, ci, f, &pose);
            for (uint32_t v = 0u; v < l0->vert_count; ++v) {
                const EdLodVert *lv = &l0->verts[v];
                float sx = 0, sy = 0, sz = 0;
                for (int k = 0; k < 4; ++k) {
                    if (lv->weights[k] == 0u) continue;
                    float w = (float)lv->weights[k] * (1.0f / 255.0f);
                    const float *m = pose.skin[lv->joints[k]].r;
                    sx += w * (m[0]*lv->pos_ao[0] + m[1]*lv->pos_ao[1] + m[2]*lv->pos_ao[2] + m[3]);
                    sy += w * (m[4]*lv->pos_ao[0] + m[5]*lv->pos_ao[1] + m[6]*lv->pos_ao[2] + m[7]);
                    sz += w * (m[8]*lv->pos_ao[0] + m[9]*lv->pos_ao[1] + m[10]*lv->pos_ao[2] + m[11]);
                }
                if (sx < mn[0]) mn[0] = sx;
                if (sx > mx[0]) mx[0] = sx;
                if (sy < mn[1]) mn[1] = sy;
                if (sy > mx[1]) mx[1] = sy;
                if (sz < mn[2]) mn[2] = sz;
                if (sz > mx[2]) mx[2] = sz;
            }
        }
    }
    memcpy(r->bounds_min, mn, 16u);
    memcpy(r->bounds_max, mx, 16u);
}

/* Simple growable C string buffer for exact %.9g .cjson emission */
typedef struct IoBuf { char *data; size_t len, cap; } IoBuf;

static bool iob_reserve(IoBuf *b, size_t add) {
    if (b->len + add + 1u <= b->cap) return true;
    size_t nc = (b->cap == 0u) ? 4096u : b->cap;
    while (nc < b->len + add + 1u) nc *= 2u;
    char *nd = (char *)realloc(b->data, nc);
    if (!nd) return false;
    b->data = nd; b->cap = nc;
    return true;
}

static void iob_printf(IoBuf *b, const char *fmt, ...) {
    char tmp[256];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(tmp, sizeof(tmp), fmt, ap);
    va_end(ap);
    if (n <= 0) return;
    if ((size_t)n < sizeof(tmp)) {
        if (iob_reserve(b, (size_t)n)) {
            memcpy(b->data + b->len, tmp, (size_t)n);
            b->len += (size_t)n;
            b->data[b->len] = '\0';
        }
    } else if (iob_reserve(b, (size_t)n)) {
        va_start(ap, fmt);
        vsnprintf(b->data + b->len, (size_t)n + 1u, fmt, ap);
        va_end(ap);
        b->len += (size_t)n;
    }
}

bool ed_rig_save_atomic(const EdRig *r, const char *dir_path, bool full_fsync,
                        char *err, size_t err_cap) {
    if (!r || !dir_path || dir_path[0] == '\0' || !r->lods) {
        io_set_err(err, err_cap, "invalid arguments to ed_rig_save_atomic");
        return false;
    }
    if (!ed_rig_validate(r, err, err_cap)) return false;

    char cjson_path[512], rig_path[512];
    snprintf(cjson_path, sizeof(cjson_path), "%s/%s.cjson", dir_path, r->name);
    snprintf(rig_path, sizeof(rig_path), "%s/%s.rig.json", dir_path, r->name);

    /* 1. Save sidecar first (never *.cjson) */
    if (!ed_rig_save_sidecar(r, rig_path, full_fsync, err, err_cap)) return false;

    /* 2. Emit schema-v1 .cjson with %.9g FP32-exact floats */
    IoBuf sb = { NULL, 0u, 0u };
    if (!iob_reserve(&sb, 512u * 1024u)) {
        io_set_err(err, err_cap, "out of memory");
        return false;
    }
    iob_printf(&sb, "{\"version\":1,\"name\":\"%s\",\"arch\":%u,\"bone_count\":%u,\"bone_names\":[",
               r->name, r->arch, r->bone_count);
    for (uint32_t b = 0u; b < r->bone_count; ++b) {
        iob_printf(&sb, "%s\"%s\"", b ? "," : "", r->bones[b].name);
    }
    iob_printf(&sb, "],\"head_bone\":%u,\"head_local\":[%.9g,%.9g,%.9g],\"head_radius\":%.9g,",
               r->head_bone, (double)r->head_local[0], (double)r->head_local[1],
               (double)r->head_local[2], (double)r->head_local[3]);
    iob_printf(&sb, "\"bounds_min\":[%.9g,%.9g,%.9g],\"bounds_max\":[%.9g,%.9g,%.9g],",
               (double)r->bounds_min[0], (double)r->bounds_min[1], (double)r->bounds_min[2],
               (double)r->bounds_max[0], (double)r->bounds_max[1], (double)r->bounds_max[2]);
    iob_printf(&sb, "\"radius\":%.9g,\"height\":%.9g,\"clips\":[",
               (double)r->bounds_min[3], (double)r->bounds_max[3]);

    for (uint32_t ci = 0u; ci < BCR_CLIP_COUNT; ++ci) {
        const EdClip *c = &r->clips[ci];
        iob_printf(&sb, "%s{\"name\":\"%s\",\"fps\":%.9g,\"frames\":%u,\"loop\":%s,\"bones\":[",
                   ci ? "," : "", c->name, (double)c->fps, c->frames, c->loop ? "true" : "false");
        EdPoseSample pose;
        bool first = true;
        for (uint32_t f = 0u; f < c->frames; ++f) {
            ed_rig_eval_frame(r, ci, f, &pose);
            for (uint32_t b = 0u; b < r->bone_count; ++b) {
                for (int i = 0; i < 12; ++i) {
                    float v = pose.skin[b].r[i];
                    if (v == 0.0f) v = 0.0f;
                    iob_printf(&sb, "%s%.9g", first ? "" : ",", (double)v);
                    first = false;
                }
            }
        }
        iob_printf(&sb, "]}");
    }

    iob_printf(&sb, "],\"lods\":[");
    for (uint32_t l = 0u; l < BCR_LOD_COUNT; ++l) {
        const EdLodMesh *lm = &r->lods[l];
        iob_printf(&sb, "%s{\"lod\":%u,\"positions\":[", l ? "," : "", l);
        for (uint32_t v = 0u; v < lm->vert_count; ++v) {
            iob_printf(&sb, "%s%.9g,%.9g,%.9g", v ? "," : "",
                       (double)lm->verts[v].pos_ao[0], (double)lm->verts[v].pos_ao[1],
                       (double)lm->verts[v].pos_ao[2]);
        }
        iob_printf(&sb, "],\"normals\":[");
        for (uint32_t v = 0u; v < lm->vert_count; ++v) {
            iob_printf(&sb, "%s%.9g,%.9g,%.9g", v ? "," : "",
                       (double)lm->verts[v].nrm[0], (double)lm->verts[v].nrm[1],
                       (double)lm->verts[v].nrm[2]);
        }
        iob_printf(&sb, "],\"ao\":[");
        for (uint32_t v = 0u; v < lm->vert_count; ++v) {
            iob_printf(&sb, "%s%.9g", v ? "," : "", (double)lm->verts[v].pos_ao[3]);
        }
        iob_printf(&sb, "],\"colors\":[");
        for (uint32_t v = 0u; v < lm->vert_count; ++v) {
            const uint8_t *cc = lm->verts[v].color_rgba;
            iob_printf(&sb, "%s%u,%u,%u,%u", v ? "," : "", cc[0], cc[1], cc[2], cc[3]);
        }
        iob_printf(&sb, "],\"joints\":[");
        for (uint32_t v = 0u; v < lm->vert_count; ++v) {
            const uint8_t *jj = lm->verts[v].joints;
            iob_printf(&sb, "%s%u,%u,%u,%u", v ? "," : "", jj[0], jj[1], jj[2], jj[3]);
        }
        iob_printf(&sb, "],\"weights\":[");
        for (uint32_t v = 0u; v < lm->vert_count; ++v) {
            const uint8_t *ww = lm->verts[v].weights;
            iob_printf(&sb, "%s%.9g,%.9g,%.9g,%.9g", v ? "," : "",
                       (double)ww[0]/255.0, (double)ww[1]/255.0,
                       (double)ww[2]/255.0, (double)ww[3]/255.0);
        }
        iob_printf(&sb, "],\"meta\":[");
        for (uint32_t v = 0u; v < lm->vert_count; ++v) {
            const uint8_t *mm = lm->verts[v].meta;
            iob_printf(&sb, "%s%u,%u,%u,%u", v ? "," : "", mm[0], mm[1], mm[2], mm[3]);
        }
        iob_printf(&sb, "],\"indices\":[");
        for (uint32_t i = 0u; i < lm->index_count; ++i) {
            iob_printf(&sb, "%s%u", i ? "," : "", (unsigned)lm->indices[i]);
        }
        iob_printf(&sb, "]}");
    }
    iob_printf(&sb, "]}\n");

    bool ok = ed_bcr_write_atomic(cjson_path, sb.data, sb.len, full_fsync, err, err_cap);
    free(sb.data);
    return ok;
}

/* -------------------------------------------------------------------------- */
/* Bind-Lens Bone Editing (add/extrude/split/remove/reparent/mirror/edit)     */
/* -------------------------------------------------------------------------- */

int ed_rig_add_bone(EdRig *r, const char *name, int16_t parent,
                    const float head[4], const float tail[4]) {
    if (!r || !head || !tail || r->bone_count >= ED_MAX_BONES) return -1;
    if (parent < -1 || parent >= (int16_t)r->bone_count) return -1;

    uint32_t old_bc = r->bone_count;
    uint32_t new_bc = old_bc + 1u;
    uint32_t nb = old_bc;

    /* Resize clip key & orig_m34 arrays */
    for (uint32_t ci = 0u; ci < BCR_CLIP_COUNT; ++ci) {
        EdClip *c = &r->clips[ci];
        if (c->frames == 0u) continue;
        EdKeyTrks *nk = (EdKeyTrks *)malloc((size_t)c->frames * new_bc * sizeof(EdKeyTrks));
        if (!nk) return -1;
        for (uint32_t f = 0u; f < c->frames; ++f) {
            if (c->keys) {
                memcpy(nk + (size_t)f * new_bc, c->keys + (size_t)f * old_bc,
                       (size_t)old_bc * sizeof(EdKeyTrks));
            }
            nk[(size_t)f * new_bc + nb] = io_key_ident(f);
            nk[(size_t)f * new_bc + nb].flags = ED_KF_DIRTY;
        }
        free(c->keys);
        c->keys = nk;
        if (c->orig_m34) {
            float *no = (float *)malloc((size_t)c->frames * new_bc * 12u * sizeof(float));
            if (no) {
                EdMat34 id = io_m34_ident();
                for (uint32_t f = 0u; f < c->frames; ++f) {
                    memcpy(no + (size_t)f * new_bc * 12u, c->orig_m34 + (size_t)f * old_bc * 12u,
                           (size_t)old_bc * 12u * sizeof(float));
                    memcpy(no + ((size_t)f * new_bc + nb) * 12u, id.r, 48u);
                }
                free(c->orig_m34);
                c->orig_m34 = no;
            }
        }
        for (uint32_t li = 0u; li < ED_MAX_LAYERS; ++li) {
            if (!c->layers[li].keys) continue;
            EdKeyTrks *nl = (EdKeyTrks *)malloc((size_t)c->frames * new_bc * sizeof(EdKeyTrks));
            if (nl) {
                for (uint32_t f = 0u; f < c->frames; ++f) {
                    memcpy(nl + (size_t)f * new_bc, c->layers[li].keys + (size_t)f * old_bc,
                           (size_t)old_bc * sizeof(EdKeyTrks));
                    nl[(size_t)f * new_bc + nb] = io_key_ident(f);
                }
                free(c->layers[li].keys);
                c->layers[li].keys = nl;
            }
        }
        free(c->baked_f16);
        c->baked_f16 = NULL;
        c->dirty = 1u;
    }

    EdBone *eb = &r->bones[nb];
    memset(eb, 0, sizeof(*eb));
    if (name && name[0]) snprintf(eb->name, sizeof(eb->name), "%s", name);
    else snprintf(eb->name, sizeof(eb->name), "bone_%u", nb);
    eb->parent = parent;
    eb->mirror = (int16_t)nb;
    eb->pivot_src = ED_PIV_SIDECAR;
    eb->role = (uint8_t)io_classify_role(eb->name);
    eb->flags = ED_BF_DEFORM;
    eb->falloff_p = 2.0f;
    eb->weight_scale = 1.0f;
    eb->mass_kg = 1.0f;
    memcpy(eb->head, head, 16u);
    memcpy(eb->tail, tail, 16u);
    if (eb->head[3] <= 0.0f) eb->head[3] = 0.04f;
    if (eb->tail[3] <= 0.0f) eb->tail[3] = 0.025f;
    eb->rest_rot[3] = 1.0f;

    r->bone_count = new_bc;
    ed_rig_auto_mirror_pairs(r);
    ed_rig_recompute_bind(r);
    r->clip_dirty_mask = 0xFu;
    r->mesh_dirty_mask |= 0x7u;
    return (int)nb;
}

int ed_rig_extrude_bone(EdRig *r, uint32_t parent_idx, const float new_tail[4]) {
    if (!r || !new_tail || parent_idx >= r->bone_count) return -1;
    char nm[32];
    snprintf(nm, sizeof(nm), "%.24s_ext", r->bones[parent_idx].name);
    int idx = ed_rig_add_bone(r, nm, (int16_t)parent_idx, r->bones[parent_idx].tail, new_tail);
    if (idx >= 0) r->bones[idx].flags |= ED_BF_CONNECTED;
    return idx;
}

int ed_rig_split_bone(EdRig *r, uint32_t bone_idx, float t01) {
    if (!r || bone_idx >= r->bone_count || r->bone_count >= ED_MAX_BONES) return -1;
    if (t01 < 0.05f) t01 = 0.05f;
    if (t01 > 0.95f) t01 = 0.95f;
    const float *h = r->bones[bone_idx].head;
    const float *t = r->bones[bone_idx].tail;
    float mid[4] = {
        h[0] + (t[0]-h[0])*t01, h[1] + (t[1]-h[1])*t01,
        h[2] + (t[2]-h[2])*t01, h[3] + (t[3]-h[3])*t01
    };
    float old_tail[4] = { t[0], t[1], t[2], t[3] };
    char nm[32];
    snprintf(nm, sizeof(nm), "%.26s_b", r->bones[bone_idx].name);
    int nb = ed_rig_add_bone(r, nm, (int16_t)bone_idx, mid, old_tail);
    if (nb < 0) return -1;
    memcpy(r->bones[bone_idx].tail, mid, 16u);
    r->bones[nb].flags |= ED_BF_CONNECTED;
    /* Reparent former children of bone_idx to nb */
    for (uint32_t b = 0u; b < r->bone_count; ++b) {
        if (b != (uint32_t)nb && r->bones[b].parent == (int16_t)bone_idx) {
            r->bones[b].parent = (int16_t)nb;
        }
    }
    ed_rig_recompute_bind(r);
    return nb;
}

bool ed_rig_remove_bone(EdRig *r, uint32_t bone_idx, bool merge_weights_to_parent) {
    if (!r || r->bone_count <= 1u || bone_idx >= r->bone_count) return false;
    const uint32_t old_bc = r->bone_count;
    const uint32_t new_bc = old_bc - 1u;
    int16_t par = r->bones[bone_idx].parent;
    uint8_t merge_dst = (par >= 0) ? (uint8_t)par : 0u;
    if (merge_dst == bone_idx) merge_dst = (bone_idx == 0u) ? 1u : 0u;

    /* Remap LOD vertex joints/weights */
    if (r->lods) {
        for (uint32_t l = 0u; l < BCR_LOD_COUNT; ++l) {
            EdLodMesh *lm = &r->lods[l];
            for (uint32_t v = 0u; v < lm->vert_count; ++v) {
                uint8_t ji[4]; float wi[4];
                for (int k = 0; k < 4; ++k) {
                    uint8_t j = lm->verts[v].joints[k];
                    float w = (float)lm->verts[v].weights[k];
                    if (j == bone_idx) {
                        if (merge_weights_to_parent) { j = merge_dst; }
                        else { j = 0u; w = 0.0f; }
                    }
                    if (j > bone_idx) j -= 1u;
                    ji[k] = j; wi[k] = w;
                }
                io_quantize_weights_f(ji, wi, new_bc, lm->verts[v].joints, lm->verts[v].weights);
            }
        }
    }

    /* Compact clip arrays */
    for (uint32_t ci = 0u; ci < BCR_CLIP_COUNT; ++ci) {
        EdClip *c = &r->clips[ci];
        if (c->keys && c->frames > 0u) {
            for (uint32_t f = 0u; f < c->frames; ++f) {
                uint32_t d = 0u;
                for (uint32_t b = 0u; b < old_bc; ++b) {
                    if (b == bone_idx) continue;
                    c->keys[(size_t)f * new_bc + d++] = c->keys[(size_t)f * old_bc + b];
                }
            }
        }
        if (c->orig_m34 && c->frames > 0u) {
            for (uint32_t f = 0u; f < c->frames; ++f) {
                uint32_t d = 0u;
                for (uint32_t b = 0u; b < old_bc; ++b) {
                    if (b == bone_idx) continue;
                    memmove(c->orig_m34 + ((size_t)f * new_bc + d) * 12u,
                            c->orig_m34 + ((size_t)f * old_bc + b) * 12u, 48u);
                    d++;
                }
            }
        }
        for (uint32_t b = bone_idx + 1u; b < old_bc; ++b) c->springs[b - 1u] = c->springs[b];
        memset(&c->springs[new_bc], 0, sizeof(EdSpringCfg));
        free(c->baked_f16);
        c->baked_f16 = NULL;
        c->dirty = 1u;
    }

    /* Compact bones & fix parent indices */
    for (uint32_t b = bone_idx + 1u; b < old_bc; ++b) r->bones[b - 1u] = r->bones[b];
    memset(&r->bones[new_bc], 0, sizeof(EdBone));
    r->bone_count = new_bc;
    int16_t new_par = (par > (int16_t)bone_idx) ? (int16_t)(par - 1) : par;
    for (uint32_t b = 0u; b < new_bc; ++b) {
        if (r->bones[b].parent == (int16_t)bone_idx) r->bones[b].parent = new_par;
        else if (r->bones[b].parent > (int16_t)bone_idx) r->bones[b].parent -= 1;
    }
    if (r->head_bone == bone_idx) r->head_bone = (new_par >= 0) ? (uint32_t)new_par : 0u;
    else if (r->head_bone > bone_idx) r->head_bone -= 1u;

    ed_rig_auto_mirror_pairs(r);
    ed_rig_recompute_bind(r);
    (void)ed_ik_auto_detect_chains(r);
    r->clip_dirty_mask = 0xFu;
    r->mesh_dirty_mask |= 0x7u;
    return true;
}

bool ed_rig_reparent_bone(EdRig *r, uint32_t bone_idx, int16_t new_parent) {
    if (!r || bone_idx >= r->bone_count) return false;
    if (new_parent < -1 || new_parent >= (int16_t)r->bone_count) return false;
    if (io_would_cycle(r, bone_idx, new_parent)) return false;

    /* Snapshot current skin matrices for bone_idx across all clips to preserve deformation */
    const uint32_t bc = r->bone_count;
    EdMat34 *saved[BCR_CLIP_COUNT] = { 0 };
    for (uint32_t ci = 0u; ci < BCR_CLIP_COUNT; ++ci) {
        uint32_t nf = r->clips[ci].frames;
        if (nf == 0u) continue;
        saved[ci] = (EdMat34 *)malloc((size_t)nf * bc * sizeof(EdMat34));
        if (saved[ci]) {
            EdPoseSample ps;
            for (uint32_t f = 0u; f < nf; ++f) {
                ed_rig_eval_frame(r, ci, f, &ps);
                memcpy(saved[ci] + (size_t)f * bc, ps.skin, (size_t)bc * sizeof(EdMat34));
            }
        }
    }

    r->bones[bone_idx].parent = new_parent;
    ed_rig_recompute_bind(r);

    for (uint32_t ci = 0u; ci < BCR_CLIP_COUNT; ++ci) {
        EdClip *c = &r->clips[ci];
        if (!saved[ci] || !c->keys) { free(saved[ci]); continue; }
        for (uint32_t f = 0u; f < c->frames; ++f) {
            EdMat34 mb = saved[ci][(size_t)f * bc + bone_idx];
            EdMat34 rel = mb;
            if (new_parent >= 0) {
                EdMat34 imp = io_m34_inv(&saved[ci][(size_t)f * bc + (uint32_t)new_parent]);
                rel = io_m34_mul(&imp, &mb);
            }
            EdMat34 tmp = io_m34_mul(&r->bones[bone_idx].inv_bind, &rel);
            EdMat34 d   = io_m34_mul(&tmp, &r->bones[bone_idx].bind_model);
            EdKeyTrks *k = &c->keys[(size_t)f * bc + bone_idx];
            const float *pq = (f > 0u) ? c->keys[(size_t)(f - 1u) * bc + bone_idx].q : NULL;
            ed_rig_mat34_decompose(&d, k, pq);
        }
        free(saved[ci]);
        c->dirty = 1u;
    }
    r->clip_dirty_mask = 0xFu;
    return true;
}

int ed_rig_mirror_bone(EdRig *r, uint32_t bone_idx) {
    if (!r || bone_idx >= r->bone_count) return -1;
    const EdBone *src = &r->bones[bone_idx];
    char nm[32];
    if (!io_flip_side_name(src->name, nm)) {
        snprintf(nm, sizeof(nm), "%.28s_R", src->name);
    }
    float mh[4] = { -src->head[0], src->head[1], src->head[2], src->head[3] };
    float mt[4] = { -src->tail[0], src->tail[1], src->tail[2], src->tail[3] };
    int16_t mp = src->parent;
    if (mp >= 0 && r->bones[mp].mirror >= 0) mp = r->bones[mp].mirror;

    int existing = io_find_bone(r, nm);
    if (existing >= 0 && (uint32_t)existing != bone_idx) {
        ed_rig_edit_bind_bone(r, (uint32_t)existing, mh, mt, -src->roll, true);
        return existing;
    }
    int nb = ed_rig_add_bone(r, nm, mp, mh, mt);
    if (nb >= 0) {
        r->bones[nb].roll = -src->roll;
        r->bones[nb].rest_rot[0] =  src->rest_rot[0];
        r->bones[nb].rest_rot[1] = -src->rest_rot[1];
        r->bones[nb].rest_rot[2] = -src->rest_rot[2];
        r->bones[nb].rest_rot[3] =  src->rest_rot[3];
        r->bones[nb].role = src->role;
        r->bones[nb].collection = src->collection;
        ed_rig_auto_mirror_pairs(r);
        ed_rig_recompute_bind(r);
    }
    return nb;
}

void ed_rig_edit_bind_bone(EdRig *r, uint32_t bone_idx, const float new_head[4],
                           const float new_tail[4], float new_roll, bool preserve_deform) {
    if (!r || bone_idx >= r->bone_count || !new_head || !new_tail) return;
    const uint32_t bc = r->bone_count;

    /* Snapshot M_skin across all clips when preserve_deform == true (P' = M_skin * B') */
    EdMat34 *saved[BCR_CLIP_COUNT] = { 0 };
    if (preserve_deform) {
        for (uint32_t ci = 0u; ci < BCR_CLIP_COUNT; ++ci) {
            uint32_t nf = r->clips[ci].frames;
            if (nf == 0u) continue;
            saved[ci] = (EdMat34 *)malloc((size_t)nf * bc * sizeof(EdMat34));
            if (saved[ci]) {
                EdPoseSample ps;
                for (uint32_t f = 0u; f < nf; ++f) {
                    ed_rig_eval_frame(r, ci, f, &ps);
                    memcpy(saved[ci] + (size_t)f * bc, ps.skin, (size_t)bc * sizeof(EdMat34));
                }
            }
        }
    }

    EdBone *eb = &r->bones[bone_idx];
    memcpy(eb->head, new_head, 16u);
    memcpy(eb->tail, new_tail, 16u);
    if (eb->head[3] <= 0.0f) eb->head[3] = 0.04f;
    if (eb->tail[3] <= 0.0f) eb->tail[3] = 0.025f;
    eb->roll = new_roll;
    eb->pivot_src = ED_PIV_SIDECAR;
    ed_rig_recompute_bind(r);

    if (preserve_deform) {
        /* Re-decompose bone_idx and its direct children so M'_b == M_skin_b */
        for (uint32_t ci = 0u; ci < BCR_CLIP_COUNT; ++ci) {
            EdClip *c = &r->clips[ci];
            if (!saved[ci] || !c->keys) { free(saved[ci]); continue; }
            for (uint32_t f = 0u; f < c->frames; ++f) {
                for (uint32_t b = 0u; b < bc; ++b) {
                    if (b != bone_idx && r->bones[b].parent != (int16_t)bone_idx) continue;
                    int16_t p = r->bones[b].parent;
                    EdMat34 mb = saved[ci][(size_t)f * bc + b];
                    EdMat34 rel = mb;
                    if (p >= 0) {
                        EdMat34 imp = io_m34_inv(&saved[ci][(size_t)f * bc + (uint32_t)p]);
                        rel = io_m34_mul(&imp, &mb);
                    }
                    EdMat34 tmp = io_m34_mul(&r->bones[b].inv_bind, &rel);
                    EdMat34 d   = io_m34_mul(&tmp, &r->bones[b].bind_model);
                    EdKeyTrks *k = &c->keys[(size_t)f * bc + b];
                    const float *pq = (f > 0u) ? c->keys[(size_t)(f - 1u) * bc + b].q : NULL;
                    ed_rig_mat34_decompose(&d, k, pq);
                    k->flags |= ED_KF_DIRTY;
                }
            }
            free(saved[ci]);
            c->dirty = 1u;
        }
    } else {
        /* Re-pivot: keep local TRKS keys, mark bone dirty so FK uses new bind pivot */
        for (uint32_t ci = 0u; ci < BCR_CLIP_COUNT; ++ci) {
            EdClip *c = &r->clips[ci];
            if (!c->keys) continue;
            for (uint32_t f = 0u; f < c->frames; ++f) {
                c->keys[(size_t)f * bc + bone_idx].flags |= ED_KF_DIRTY;
            }
            c->dirty = 1u;
        }
    }
    r->clip_dirty_mask = 0xFu;
}

/* -------------------------------------------------------------------------- */
/* Physics Cues, Diagnostics & Ray Picking                                    */
/* -------------------------------------------------------------------------- */

void ed_rig_compute_com(const EdRig *r, const EdPoseSample *cur, const EdPoseSample *prev,
                        float dt, float ground_y, EdComInfo *out) {
    if (!out) return;
    memset(out, 0, sizeof(*out));
    if (!r || !cur || r->bone_count == 0u) return;

    double sx = 0, sy = 0, sz = 0, sm = 0;
    double px = 0, py = 0, pz = 0;
    float min_fx = 1e9f, max_fx = -1e9f, min_fz = 1e9f, max_fz = -1e9f;
    uint32_t n_feet = 0u;

    for (uint32_t b = 0u; b < r->bone_count; ++b) {
        float m = (r->bones[b].mass_kg > 0.0f) ? r->bones[b].mass_kg : 1.0f;
        float h[4] = { cur->model[b].r[3], cur->model[b].r[7], cur->model[b].r[11], 1.0f };
        float t[4];
        io_m34_xform_pt(&cur->skin[b], r->bones[b].tail, t);
        sx += m * 0.5 * (h[0] + t[0]);
        sy += m * 0.5 * (h[1] + t[1]);
        sz += m * 0.5 * (h[2] + t[2]);
        sm += m;
        if (prev) {
            float ph[4] = { prev->model[b].r[3], prev->model[b].r[7], prev->model[b].r[11], 1.0f };
            float pt[4];
            io_m34_xform_pt(&prev->skin[b], r->bones[b].tail, pt);
            px += m * 0.5 * (ph[0] + pt[0]);
            py += m * 0.5 * (ph[1] + pt[1]);
            pz += m * 0.5 * (ph[2] + pt[2]);
        }
        if (r->bones[b].role == ED_ROLE_FOOT && h[1] <= ground_y + 0.12f) {
            if (h[0] < min_fx) min_fx = h[0];
            if (h[0] > max_fx) max_fx = h[0];
            if (h[2] < min_fz) min_fz = h[2];
            if (h[2] > max_fz) max_fz = h[2];
            n_feet++;
        }
    }
    if (sm <= 1e-6) return;
    out->pos_w[0] = (float)(sx / sm);
    out->pos_w[1] = (float)(sy / sm);
    out->pos_w[2] = (float)(sz / sm);
    out->pos_w[3] = (float)sm;
    if (prev && dt > 1e-5f) {
        out->vel_w[0] = (float)((sx - px) / sm) / dt;
        out->vel_w[1] = (float)((sy - py) / sm) / dt;
        out->vel_w[2] = (float)((sz - pz) / sm) / dt;
        out->vel_w[3] = sqrtf(out->vel_w[0]*out->vel_w[0] +
                              out->vel_w[1]*out->vel_w[1] +
                              out->vel_w[2]*out->vel_w[2]);
    }
    out->proj_gnd[0] = out->pos_w[0];
    out->proj_gnd[1] = ground_y;
    out->proj_gnd[2] = out->pos_w[2];
    bool inside = (n_feet >= 2u &&
                   out->pos_w[0] >= min_fx - 0.05f && out->pos_w[0] <= max_fx + 0.05f &&
                   out->pos_w[2] >= min_fz - 0.05f && out->pos_w[2] <= max_fz + 0.05f);
    out->proj_gnd[3] = inside ? 1.0f : 0.0f;
}

uint32_t ed_rig_measure_foot_skate(const EdRig *r, uint32_t clip_idx, uint32_t frame,
                                   EdFootSkateInfo *out, uint32_t max_out) {
    if (!r || !out || max_out == 0u || clip_idx >= BCR_CLIP_COUNT) return 0u;
    const EdClip *c = &r->clips[clip_idx];
    if (c->frames < 2u) return 0u;
    float fps = (c->fps > 0.0f) ? c->fps : 24.0f;
    uint32_t nf = c->frames;

    EdPoseSample *poses = (EdPoseSample *)malloc((size_t)nf * sizeof(EdPoseSample));
    if (!poses) return 0u;
    for (uint32_t f = 0u; f < nf; ++f) ed_rig_eval_frame(r, clip_idx, f, &poses[f]);

    uint32_t count = 0u;
    for (uint32_t b = 0u; b < r->bone_count && count < max_out; ++b) {
        if (r->bones[b].role != ED_ROLE_FOOT) continue;
        bool use_tail = (strstr(r->bones[b].name, "tibia") != NULL);
        EdFootSkateInfo info = { b, 0.0f, 0.0f, 0u };
        for (uint32_t f = 0u; f < nf; ++f) {
            uint32_t fp = (f > 0u) ? (f - 1u) : (c->loop ? nf - 1u : 0u);
            float p0[4], p1[4];
            if (use_tail) {
                io_m34_xform_pt(&poses[fp].skin[b], r->bones[b].tail, p0);
                io_m34_xform_pt(&poses[f].skin[b],  r->bones[b].tail, p1);
            } else {
                p0[0]=poses[fp].model[b].r[3]; p0[1]=poses[fp].model[b].r[7]; p0[2]=poses[fp].model[b].r[11];
                p1[0]=poses[f].model[b].r[3];  p1[1]=poses[f].model[b].r[7];  p1[2]=poses[f].model[b].r[11];
            }
            if (p1[1] > 0.08f) continue; /* airborne */
            float dx = p1[0] - p0[0] - c->treadmill_vel[0] / fps;
            float dz = p1[2] - p0[2] - c->treadmill_vel[2] / fps;
            float cm_s = sqrtf(dx*dx + dz*dz) * fps * 100.0f;
            if (f == frame) info.cur_cm_s = cm_s;
            if (cm_s > info.max_cm_s) { info.max_cm_s = cm_s; info.worst_frame = f; }
        }
        out[count++] = info;
    }
    free(poses);
    return count;
}

float ed_rig_max_rot_step_deg(const EdRig *r, uint32_t clip_idx, uint32_t *out_bone,
                              uint32_t *out_frame) {
    if (out_bone) *out_bone = 0u;
    if (out_frame) *out_frame = 0u;
    if (!r || clip_idx >= BCR_CLIP_COUNT) return 0.0f;
    const EdClip *c = &r->clips[clip_idx];
    if (!c->keys || c->frames < 2u) return 0.0f;

    float best = 0.0f;
    uint32_t nf = c->frames;
    uint32_t end = c->loop ? nf : (nf - 1u);
    for (uint32_t f = 0u; f < end; ++f) {
        uint32_t fn = (f + 1u) % nf;
        for (uint32_t b = 0u; b < r->bone_count; ++b) {
            const float *qa = c->keys[(size_t)f  * r->bone_count + b].q;
            const float *qb = c->keys[(size_t)fn * r->bone_count + b].q;
            float d = fabsf(qa[0]*qb[0] + qa[1]*qb[1] + qa[2]*qb[2] + qa[3]*qb[3]);
            if (d > 1.0f) d = 1.0f;
            float deg = 2.0f * acosf(d) * IO_RAD2DEG;
            if (deg > best) {
                best = deg;
                if (out_bone) *out_bone = b;
                if (out_frame) *out_frame = f;
            }
        }
    }
    return best;
}

int ed_rig_pick_bone_ray(const EdRig *r, const EdPoseSample *pose,
                         const float ro[4], const float rd[4], float *out_t) {
    if (!r || !pose || !ro || !rd) return -1;
    int best_b = -1;
    float best_t = 1e9f;

    for (uint32_t b = 0u; b < r->bone_count; ++b) {
        if ((r->bones[b].flags & ED_BF_HIDDEN) != 0u) continue;
        float a[4] = { pose->model[b].r[3], pose->model[b].r[7], pose->model[b].r[11], 1.0f };
        float e[4];
        io_m34_xform_pt(&pose->skin[b], r->bones[b].tail, e);
        float abx = e[0]-a[0], aby = e[1]-a[1], abz = e[2]-a[2];
        float aox = ro[0]-a[0], aoy = ro[1]-a[1], aoz = ro[2]-a[2];
        float d11 = rd[0]*rd[0] + rd[1]*rd[1] + rd[2]*rd[2];
        float d12 = rd[0]*abx + rd[1]*aby + rd[2]*abz;
        float d22 = abx*abx + aby*aby + abz*abz;
        float r1  = rd[0]*aox + rd[1]*aoy + rd[2]*aoz;
        float r2  = abx*aox + aby*aoy + abz*aoz;
        float denom = d11*d22 - d12*d12;
        float s = 0.0f, t = 0.0f;
        if (d22 > 1e-8f && denom > 1e-8f) {
            t = (d12*r2 - d22*r1) / denom;
            s = (d11*r2 - d12*r1) / denom;
            if (s < 0.0f) { s = 0.0f; t = -r1 / fmaxf(d11, 1e-8f); }
            else if (s > 1.0f) { s = 1.0f; t = (d12 - r1) / fmaxf(d11, 1e-8f); }
        } else {
            t = -r1 / fmaxf(d11, 1e-8f);
        }
        if (t < 0.0f) continue;
        float cx = (ro[0] + rd[0]*t) - (a[0] + abx*s);
        float cy = (ro[1] + rd[1]*t) - (a[1] + aby*s);
        float cz = (ro[2] + rd[2]*t) - (a[2] + abz*s);
        float rad = fmaxf(0.03f, r->bones[b].head[3] * (1.0f - s) + r->bones[b].tail[3] * s);
        if (cx*cx + cy*cy + cz*cz <= rad*rad && t < best_t) {
            best_t = t;
            best_b = (int)b;
        }
    }
    if (best_b >= 0 && out_t) *out_t = best_t;
    return best_b;
}

static void io_skin_vert_pos(const EdLodVert *lv, const EdPoseSample *pose, float o[4]) {
    float sx = 0, sy = 0, sz = 0;
    for (int k = 0; k < 4; ++k) {
        if (lv->weights[k] == 0u) continue;
        float w = (float)lv->weights[k] * (1.0f / 255.0f);
        const float *m = pose->skin[lv->joints[k]].r;
        sx += w * (m[0]*lv->pos_ao[0] + m[1]*lv->pos_ao[1] + m[2]*lv->pos_ao[2] + m[3]);
        sy += w * (m[4]*lv->pos_ao[0] + m[5]*lv->pos_ao[1] + m[6]*lv->pos_ao[2] + m[7]);
        sz += w * (m[8]*lv->pos_ao[0] + m[9]*lv->pos_ao[1] + m[10]*lv->pos_ao[2] + m[11]);
    }
    o[0] = sx; o[1] = sy; o[2] = sz; o[3] = 1.0f;
}

int ed_rig_pick_mesh_bone(const EdRig *r, const EdPoseSample *pose,
                          const float ro[4], const float rd[4],
                          float *out_t, float out_hit[4]) {
    if (!r || !pose || !ro || !rd || !r->lods) return -1;
    const EdLodMesh *l0 = &r->lods[0];
    if (!l0->verts || !l0->indices || l0->index_count < 3u) return -1;

    float best_t = 1e9f;
    int best_bone = -1;
    uint32_t nt = l0->index_count / 3u;
    for (uint32_t ti = 0u; ti < nt; ++ti) {
        uint16_t i0 = l0->indices[ti*3u+0u];
        uint16_t i1 = l0->indices[ti*3u+1u];
        uint16_t i2 = l0->indices[ti*3u+2u];
        float p0[4], p1[4], p2[4];
        io_skin_vert_pos(&l0->verts[i0], pose, p0);
        io_skin_vert_pos(&l0->verts[i1], pose, p1);
        io_skin_vert_pos(&l0->verts[i2], pose, p2);
        /* Moller-Trumbore */
        float e1x=p1[0]-p0[0], e1y=p1[1]-p0[1], e1z=p1[2]-p0[2];
        float e2x=p2[0]-p0[0], e2y=p2[1]-p0[1], e2z=p2[2]-p0[2];
        float hx = rd[1]*e2z - rd[2]*e2y;
        float hy = rd[2]*e2x - rd[0]*e2z;
        float hz = rd[0]*e2y - rd[1]*e2x;
        float a = e1x*hx + e1y*hy + e1z*hz;
        if (fabsf(a) < 1e-7f) continue;
        float f = 1.0f / a;
        float sx=ro[0]-p0[0], sy=ro[1]-p0[1], sz=ro[2]-p0[2];
        float u = f * (sx*hx + sy*hy + sz*hz);
        if (u < 0.0f || u > 1.0f) continue;
        float qx = sy*e1z - sz*e1y;
        float qy = sz*e1x - sx*e1z;
        float qz = sx*e1y - sy*e1x;
        float v = f * (rd[0]*qx + rd[1]*qy + rd[2]*qz);
        if (v < 0.0f || u + v > 1.0f) continue;
        float t = f * (e2x*qx + e2y*qy + e2z*qz);
        if (t > 1e-4f && t < best_t) {
            best_t = t;
            float w = 1.0f - u - v;
            uint16_t pick_v = (w >= u && w >= v) ? i0 : ((u >= v) ? i1 : i2);
            best_bone = (int)l0->verts[pick_v].joints[0];
        }
    }
    if (best_bone >= 0) {
        if (out_t) *out_t = best_t;
        if (out_hit) {
            out_hit[0] = ro[0] + rd[0]*best_t;
            out_hit[1] = ro[1] + rd[1]*best_t;
            out_hit[2] = ro[2] + rd[2]*best_t;
            out_hit[3] = 1.0f;
        }
    }
    return best_bone;
}