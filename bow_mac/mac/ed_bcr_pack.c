/*
 * bow Wave 8 — Pure C23 BCR1 Baker, Single-Archetype Splicer & Validator
 *
 * Matches `bow/tools/pack_creatures.py` and `bow/bow_mac/mac/creature_pack.h`
 * byte-for-byte. Supports both 5-archetype (core) and 8-archetype (Wave 8)
 * `creatures.bcr` packs, with sub-4 ms single-archetype splicing and atomic
 * temp-file + rename writes.
 */

#if defined(__APPLE__) && !defined(_DARWIN_C_SOURCE)
#define _DARWIN_C_SOURCE
#endif

#include "ed_rig.h"

#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#if defined(__aarch64__) || defined(__ARM_NEON)
#include <arm_neon.h>
#endif

#define ED_BCR_MAX_FILE_BYTES (256u * 1024u * 1024u)
#define ED_BCR_MAX_VERTS_LOD  65535u
#define ED_BCR_FP16_MAX       65504.0f

static void bcr_set_err(char *err, size_t cap, const char *fmt, ...) {
    if (!err || cap == 0u) return;
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(err, cap, fmt, ap);
    va_end(ap);
}

static double bcr_now_ms(void) {
    struct timespec ts;
#if defined(CLOCK_MONOTONIC)
    if (clock_gettime(CLOCK_MONOTONIC, &ts) == 0) {
        return (double)ts.tv_sec * 1000.0 + (double)ts.tv_nsec * 1e-6;
    }
#endif
    return 0.0;
}

static inline uint64_t bcr_align16_u64(uint64_t n) {
    return (n + 15u) & ~(uint64_t)15u;
}

static inline bool bcr_range_ok(uint64_t off, uint64_t len, uint64_t file_len) {
    if ((off & 15u) != 0u) return false;
    if (off > file_len) return false;
    return len <= (file_len - off);
}

static inline bool bcr_slice_ok(EnemyMeshSlice sl, uint32_t total_v, uint32_t total_i) {
    if (sl.indexCount == 0u || (sl.indexCount % 3u) != 0u) return false;
    if (sl.vertexCount == 0u || sl.vertexCount > ED_BCR_MAX_VERTS_LOD) return false;
    if ((uint64_t)sl.baseVertex + (uint64_t)sl.vertexCount > (uint64_t)total_v) return false;
    if ((uint64_t)sl.indexOffset + (uint64_t)sl.indexCount > (uint64_t)total_i) return false;
    return true;
}

static inline bool bcr_finite4(const float v[4]) {
    return isfinite(v[0]) && isfinite(v[1]) && isfinite(v[2]) && isfinite(v[3]);
}

/* -------------------------------------------------------------------------- */
/* FP16 & Vertex Packing Helpers                                              */
/* -------------------------------------------------------------------------- */

uint16_t ed_bcr_f32_to_f16_canon(float x) {
    if (isnan(x)) return 0u;
    if (x > ED_BCR_FP16_MAX) x = ED_BCR_FP16_MAX;
    else if (x < -ED_BCR_FP16_MAX) x = -ED_BCR_FP16_MAX;
    if (x == 0.0f) return 0u; /* strip -0.0f (0x8000) -> +0.0f (0x0000) */

#if defined(__aarch64__) && defined(__ARM_FP16_FORMAT_IEEE)
    float32x4_t vf = vdupq_n_f32(x);
    float16x4_t vh = vcvt_f16_f32(vf);
    uint16_t bits = vget_lane_u16(vreinterpret_u16_f16(vh), 0);
    return (bits == 0x8000u) ? 0u : bits;
#elif defined(__FLT16_MANT_DIG__)
    _Float16 h = (_Float16)x;
    uint16_t bits = 0u;
    memcpy(&bits, &h, sizeof(bits));
    return (bits == 0x8000u) ? 0u : bits;
#else
    /* Exact IEEE-754 round-to-nearest-even software conversion */
    uint32_t u = 0u;
    memcpy(&u, &x, sizeof(u));
    uint32_t sign = (u >> 16u) & 0x8000u;
    int32_t  exp  = (int32_t)((u >> 23u) & 0xFFu) - 127 + 15;
    uint32_t mant = u & 0x007FFFFFu;
    uint16_t out  = 0u;
    if (exp <= 0) {
        if (exp < -10) {
            out = 0u;
        } else {
            mant |= 0x00800000u;
            uint32_t shift = (uint32_t)(14 - exp);
            uint32_t half  = 1u << (shift - 1u);
            uint32_t rem   = mant & ((1u << shift) - 1u);
            uint32_t m16   = mant >> shift;
            if (rem > half || (rem == half && (m16 & 1u) != 0u)) m16 += 1u;
            out = (uint16_t)(sign | m16);
        }
    } else if (exp >= 31) {
        out = (uint16_t)(sign | 0x7BFFu);
    } else {
        uint32_t rem = mant & 0x1FFFu;
        uint32_t m16 = mant >> 13u;
        if (rem > 0x1000u || (rem == 0x1000u && (m16 & 1u) != 0u)) {
            m16 += 1u;
            if (m16 == 0x400u) {
                m16 = 0u;
                exp += 1;
                if (exp >= 31) return (uint16_t)(sign | 0x7BFFu);
            }
        }
        out = (uint16_t)(sign | ((uint32_t)exp << 10u) | m16);
    }
    return (out == 0x8000u) ? 0u : out;
#endif
}

static void bcr_pack_oct_snorm16(float nx, float ny, float nz, int16_t out[2]) {
    double dx = (double)nx, dy = (double)ny, dz = (double)nz;
    double l2 = dx * dx + dy * dy + dz * dz;
    if (!isfinite(l2) || l2 <= 1e-20) {
        dx = 0.0; dy = 1.0; dz = 0.0;
    } else {
        double inv_l = 1.0 / sqrt(l2);
        dx *= inv_l; dy *= inv_l; dz *= inv_l;
    }
    double l1 = fabs(dx) + fabs(dy) + fabs(dz);
    if (l1 < 1e-8) l1 = 1e-8;
    double px = dx / l1;
    double py = dy / l1;
    if (dz < 0.0) {
        double sx = (px >= 0.0) ? 1.0 : -1.0;
        double sy = (py >= 0.0) ? 1.0 : -1.0;
        double opx = px;
        px = (1.0 - fabs(py)) * sx;
        py = (1.0 - fabs(opx)) * sy;
    }
    if (px < -1.0) px = -1.0; else if (px > 1.0) px = 1.0;
    if (py < -1.0) py = -1.0; else if (py > 1.0) py = 1.0;
    /* Match Python round() (round-to-even via rint) */
    out[0] = (int16_t)lrint(px * 32767.0);
    out[1] = (int16_t)lrint(py * 32767.0);
}

static void bcr_canon_weights_u8(const uint8_t in_j[4], const uint8_t in_w[4],
                                 uint32_t bone_count, uint8_t out_j[4], uint8_t out_w[4]) {
    uint8_t j[4], w[4], ord[4];
    uint32_t sum = 0u;
    for (uint32_t k = 0u; k < 4u; ++k) {
        j[k] = (in_j[k] < bone_count) ? in_j[k] : 0u;
        w[k] = in_w[k];
        ord[k] = (uint8_t)k;
        sum += w[k];
    }
    if (sum == 0u) {
        out_j[0] = j[0]; out_j[1] = 0u; out_j[2] = 0u; out_j[3] = 0u;
        out_w[0] = 255u; out_w[1] = 0u; out_w[2] = 0u; out_w[3] = 0u;
        return;
    }
    if (sum != 255u) {
        double inv = 255.0 / (double)sum;
        int q[4];
        int qsum = 0;
        for (uint32_t k = 0u; k < 4u; ++k) {
            int v = (int)lrint((double)w[k] * inv);
            if (v < 0) v = 0;
            if (v > 255) v = 255;
            q[k] = v;
            qsum += v;
        }
        /* Sort descending before applying remainder */
        for (uint32_t a = 0u; a < 4u; ++a) {
            for (uint32_t b = a + 1u; b < 4u; ++b) {
                if (q[b] > q[a] || (q[b] == q[a] && ord[b] < ord[a])) {
                    int tq = q[a]; q[a] = q[b]; q[b] = tq;
                    uint8_t tj = j[a]; j[a] = j[b]; j[b] = tj;
                    uint8_t to = ord[a]; ord[a] = ord[b]; ord[b] = to;
                }
            }
        }
        int rem = 255 - qsum;
        for (uint32_t k = 0u; k < 4u && rem != 0; ++k) {
            if (rem > 0) {
                int add = 255 - q[k];
                if (add > rem) add = rem;
                q[k] += add;
                rem -= add;
            } else {
                int sub = q[k];
                if (sub > -rem) sub = -rem;
                q[k] -= sub;
                rem += sub;
            }
        }
        for (uint32_t k = 0u; k < 4u; ++k) {
            w[k] = (uint8_t)q[k];
            ord[k] = (uint8_t)k;
        }
    }
    /* Re-sort descending (critical for fast_2bone after remainder!) */
    for (uint32_t a = 0u; a < 4u; ++a) {
        for (uint32_t b = a + 1u; b < 4u; ++b) {
            if (w[b] > w[a] || (w[b] == w[a] && ord[b] < ord[a])) {
                uint8_t tw = w[a]; w[a] = w[b]; w[b] = tw;
                uint8_t tj = j[a]; j[a] = j[b]; j[b] = tj;
                uint8_t to = ord[a]; ord[a] = ord[b]; ord[b] = to;
            }
        }
    }
    for (uint32_t k = 0u; k < 4u; ++k) {
        out_j[k] = j[k];
        out_w[k] = w[k];
    }
}

static void bcr_pack_mat34_f16(const float m[12], uint16_t out[12]) {
    for (uint32_t i = 0u; i < 12u; ++i) {
        out[i] = ed_bcr_f32_to_f16_canon(m[i]);
    }
}

static void bcr_pack_vert(const EdLodVert *src, uint32_t bone_count, SkinnedVert32C *dst) {
    float ao = src->pos_ao[3];
    if (!isfinite(ao)) ao = 1.0f;
    if (ao < 0.0f) ao = 0.0f;
    if (ao > 1.0f) ao = 1.0f;
    dst->pos_ao[0] = ed_bcr_f32_to_f16_canon(src->pos_ao[0]);
    dst->pos_ao[1] = ed_bcr_f32_to_f16_canon(src->pos_ao[1]);
    dst->pos_ao[2] = ed_bcr_f32_to_f16_canon(src->pos_ao[2]);
    dst->pos_ao[3] = ed_bcr_f32_to_f16_canon(ao);
    bcr_pack_oct_snorm16(src->nrm[0], src->nrm[1], src->nrm[2], dst->nrm_oct);
    memcpy(dst->color_rgba, src->color_rgba, 4u);
    bcr_canon_weights_u8(src->joints, src->weights, bone_count, dst->joints, dst->weights);
    memcpy(dst->meta, src->meta, 4u);
    dst->pad = 0u;
}

static void bcr_write_billboard_quad(SkinnedVert32C *v_dst, uint16_t *i_dst) {
    static const float corners[4][4] = {
        { -0.5f, -0.5f, 0.0f, 1.0f },
        {  0.5f, -0.5f, 0.0f, 1.0f },
        {  0.5f,  0.5f, 0.0f, 1.0f },
        { -0.5f,  0.5f, 0.0f, 1.0f },
    };
    int16_t oct[2];
    bcr_pack_oct_snorm16(0.0f, 0.0f, 1.0f, oct);
    for (uint32_t k = 0u; k < 4u; ++k) {
        SkinnedVert32C *v = &v_dst[k];
        memset(v, 0, sizeof(*v));
        v->pos_ao[0] = ed_bcr_f32_to_f16_canon(corners[k][0]);
        v->pos_ao[1] = ed_bcr_f32_to_f16_canon(corners[k][1]);
        v->pos_ao[2] = ed_bcr_f32_to_f16_canon(corners[k][2]);
        v->pos_ao[3] = ed_bcr_f32_to_f16_canon(corners[k][3]);
        v->nrm_oct[0] = oct[0];
        v->nrm_oct[1] = oct[1];
        v->color_rgba[0] = 255u;
        v->color_rgba[1] = 255u;
        v->color_rgba[2] = 255u;
        v->color_rgba[3] = 128u;
        v->weights[0] = 255u;
    }
    static const uint16_t qidx[6] = { 0u, 1u, 2u, 0u, 2u, 3u };
    memcpy(i_dst, qidx, sizeof(qidx));
}

/* -------------------------------------------------------------------------- */
/* Clip FP16 Packing                                                          */
/* -------------------------------------------------------------------------- */

void ed_bcr_pack_clip_f16(const EdRig *r, uint32_t clip_idx, uint16_t *out_f16) {
    if (!r || !out_f16 || clip_idx >= BCR_CLIP_COUNT) return;
    if (r->bone_count == 0u || r->bone_count > ED_MAX_BONES) return;
    const EdClip *c = &r->clips[clip_idx];
    if (c->frames == 0u) return;

    const uint32_t bc = r->bone_count;
    const size_t total_f16 = (size_t)c->frames * (size_t)bc * 12u;

    /* Fast path: reuse cached baked_f16 when clip is clean */
    if (c->baked_f16 != NULL && c->dirty == 0u && (r->clip_dirty_mask & (1u << clip_idx)) == 0u) {
        memcpy(out_f16, c->baked_f16, total_f16 * sizeof(uint16_t));
        return;
    }

    /* Check if any clip-wide secondary motion (springs/breath/mods) is active */
    bool has_spring = false;
    if (!c->mute_layers) {
        for (uint32_t b = 0u; b < bc; ++b) {
            if (c->springs[b].enabled && c->springs[b].weight > 1e-6f) {
                has_spring = true;
                break;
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
                ed_rig_eval_frame(r, clip_idx, f, &poses[f]);
            }
            if (has_breath) ed_proc_eval_breath_clip(r, c, poses);
            if (has_mods)   ed_proc_apply_clip_mods(r, c, poses);
            if (has_spring) {
                EdClip tmp_c = *c;
                ed_proc_eval_springs_clip(r, &tmp_c, poses, c->loop ? 3u : 1u);
            }
            if (c->pin_count > 0u) {
                for (uint32_t f = 0u; f < c->frames; ++f) {
                    ed_ik_apply_pins_frame(r, c, f, &poses[f]);
                }
            }
            for (uint32_t f = 0u; f < c->frames; ++f) {
                for (uint32_t b = 0u; b < bc; ++b) {
                    bcr_pack_mat34_f16(poses[f].skin[b].r,
                                       out_f16 + ((size_t)f * bc + b) * 12u);
                }
            }
            free(poses);
            return;
        }
    }

    EdPoseSample pose;
    for (uint32_t f = 0u; f < c->frames; ++f) {
        ed_rig_eval_frame(r, clip_idx, f, &pose);
        for (uint32_t b = 0u; b < bc; ++b) {
            bcr_pack_mat34_f16(pose.skin[b].r, out_f16 + ((size_t)f * bc + b) * 12u);
        }
    }
}

/* -------------------------------------------------------------------------- */
/* Validation                                                                 */
/* -------------------------------------------------------------------------- */

bool ed_bcr_validate_memory(const void *bytes, size_t len, BcrHeader *out_hdr,
                            char *err, size_t err_cap) {
    if (!bytes || len < sizeof(BcrHeader)) {
        bcr_set_err(err, err_cap, "buffer too small for BcrHeader (%zu B)", len);
        return false;
    }
    if (len > (size_t)ED_BCR_MAX_FILE_BYTES) {
        bcr_set_err(err, err_cap, "buffer exceeds 256 MiB (%zu B)", len);
        return false;
    }
    const uint8_t *p = (const uint8_t *)bytes;
    BcrHeader hdr;
    memcpy(&hdr, p, sizeof(hdr));

    if (hdr.magic != BCR_MAGIC || hdr.version != BCR_VERSION) {
        bcr_set_err(err, err_cap, "bad BCR1 magic/version (0x%08x v%u)", hdr.magic, hdr.version);
        return false;
    }
    if (hdr.arch_count == 0u || hdr.arch_count > ED_MAX_ARCHES) {
        bcr_set_err(err, err_cap, "unsupported arch_count %u (expected 1..%u)",
                    hdr.arch_count, (unsigned)ED_MAX_ARCHES);
        return false;
    }

    const uint64_t file_len = (uint64_t)len;
    const uint64_t min_len  = (uint64_t)sizeof(BcrHeader) +
                              (uint64_t)hdr.arch_count * (uint64_t)sizeof(BcrArchMeta);
    if (file_len < min_len) {
        bcr_set_err(err, err_cap, "truncated arch meta table (%zu < %llu)",
                    len, (unsigned long long)min_len);
        return false;
    }
    if (hdr.total_verts == 0u || hdr.total_indices == 0u || hdr.total_bone_mats == 0u) {
        bcr_set_err(err, err_cap, "empty counts (v=%u i=%u bm=%u)",
                    hdr.total_verts, hdr.total_indices, hdr.total_bone_mats);
        return false;
    }

    const uint64_t v_bytes = (uint64_t)hdr.total_verts * (uint64_t)sizeof(SkinnedVert32C);
    const uint64_t i_bytes = (uint64_t)hdr.total_indices * (uint64_t)sizeof(uint16_t);
    const uint64_t b_bytes = (uint64_t)hdr.total_bone_mats * (uint64_t)BCR_BONE_MAT_BYTES;

    if ((uint64_t)hdr.verts_offset < min_len ||
        !bcr_range_ok(hdr.verts_offset, v_bytes, file_len) ||
        !bcr_range_ok(hdr.indices_offset, i_bytes, file_len) ||
        !bcr_range_ok(hdr.bones_offset, b_bytes, file_len)) {
        bcr_set_err(err, err_cap, "section offset/size out of bounds or not 16B-aligned");
        return false;
    }

    BcrArchMeta metas[ED_MAX_ARCHES];
    memcpy(metas, p + sizeof(BcrHeader), (size_t)hdr.arch_count * sizeof(BcrArchMeta));
    const uint8_t *idx_raw = p + hdr.indices_offset;

    uint32_t present_count = 0u;
    for (uint32_t a = 0u; a < hdr.arch_count; ++a) {
        const BcrArchMeta *m = &metas[a];
        if (m->present == 0u) continue;
        if (m->present != 1u || m->bone_count == 0u || m->bone_count > BCR_MAX_BONES ||
            m->head_bone >= m->bone_count) {
            bcr_set_err(err, err_cap, "arch %u invalid bone metadata (present=%u bones=%u head=%u)",
                        a, m->present, m->bone_count, m->head_bone);
            return false;
        }
        if (!bcr_finite4(m->head_local) || !bcr_finite4(m->bounds_min) ||
            !bcr_finite4(m->bounds_max) || !isfinite(m->radius) || !isfinite(m->height) ||
            m->radius <= 0.0f || m->height <= 0.0f || m->head_local[3] <= 0.0f) {
            bcr_set_err(err, err_cap, "arch %u invalid bounds/hitbox", a);
            return false;
        }
        for (uint32_t l = 0u; l < BCR_LOD_COUNT; ++l) {
            EnemyMeshSlice sl = m->lods[l];
            if (!bcr_slice_ok(sl, hdr.total_verts, hdr.total_indices)) {
                bcr_set_err(err, err_cap, "arch %u lod %u slice out of bounds", a, l);
                return false;
            }
            for (uint32_t k = 0u; k < sl.indexCount; ++k) {
                uint16_t iv = 0u;
                memcpy(&iv, idx_raw + ((size_t)sl.indexOffset + k) * 2u, 2u);
                if (iv >= sl.vertexCount) {
                    bcr_set_err(err, err_cap, "arch %u lod %u index %u >= %u",
                                a, l, (unsigned)iv, sl.vertexCount);
                    return false;
                }
            }
        }
        for (uint32_t c = 0u; c < BCR_CLIP_COUNT; ++c) {
            BcrClipMeta cl = m->clips[c];
            if (cl.frame_count == 0u || !isfinite(cl.fps) || cl.fps <= 0.0f) {
                bcr_set_err(err, err_cap, "arch %u clip %u invalid (frames=%u fps=%g)",
                            a, c, cl.frame_count, (double)cl.fps);
                return false;
            }
            uint64_t need = (uint64_t)cl.frame_count * (uint64_t)m->bone_count;
            if ((uint64_t)cl.first_mat + need > (uint64_t)hdr.total_bone_mats) {
                bcr_set_err(err, err_cap, "arch %u clip %u bone mats out of bounds", a, c);
                return false;
            }
        }
        present_count += 1u;
    }

    if (present_count == 0u) {
        bcr_set_err(err, err_cap, "pack contains zero present archetypes");
        return false;
    }

    if ((hdr.flags & BCR_FLAG_HAS_QUAD) != 0u) {
        EnemyMeshSlice q = { hdr.pad[0], hdr.pad[1], hdr.pad[2], hdr.pad[3] };
        if (!bcr_slice_ok(q, hdr.total_verts, hdr.total_indices) ||
            q.indexCount != 6u || q.vertexCount != 4u) {
            bcr_set_err(err, err_cap, "invalid LOD3 billboard quad slice");
            return false;
        }
    }

    if (out_hdr) *out_hdr = hdr;
    return true;
}

/* -------------------------------------------------------------------------- */
/* Single-Rig Staging & Pack Assembly                                         */
/* -------------------------------------------------------------------------- */

static bool bcr_rig_counts_ok(const EdRig *r, uint32_t *out_v, uint32_t *out_i, uint32_t *out_bm) {
    if (!r || !r->lods) return false;
    if (r->bone_count == 0u || r->bone_count > BCR_MAX_BONES) return false;
    if (r->head_bone >= r->bone_count) return false;
    if (!bcr_finite4(r->head_local) || !bcr_finite4(r->bounds_min) || !bcr_finite4(r->bounds_max)) {
        return false;
    }
    if (r->head_local[3] <= 0.0f || r->bounds_min[3] <= 0.0f || r->bounds_max[3] <= 0.0f) {
        return false;
    }

    uint64_t tv = 0u, ti = 0u, tbm = 0u;
    for (uint32_t l = 0u; l < BCR_LOD_COUNT; ++l) {
        const EdLodMesh *lm = &r->lods[l];
        if (!lm->verts || !lm->indices) return false;
        if (lm->vert_count == 0u || lm->vert_count > ED_BCR_MAX_VERTS_LOD) return false;
        if (lm->index_count == 0u || (lm->index_count % 3u) != 0u) return false;
        tv += lm->vert_count;
        ti += lm->index_count;
    }
    for (uint32_t c = 0u; c < BCR_CLIP_COUNT; ++c) {
        const EdClip *cl = &r->clips[c];
        if (cl->frames == 0u || !isfinite(cl->fps) || cl->fps <= 0.0f) return false;
        tbm += (uint64_t)cl->frames * (uint64_t)r->bone_count;
    }
    if (tv > 0x0FFFFFFFu || ti > 0x0FFFFFFFu || tbm > 0x0FFFFFFFu) return false;
    *out_v  = (uint32_t)tv;
    *out_i  = (uint32_t)ti;
    *out_bm = (uint32_t)tbm;
    return true;
}

static bool bcr_emit_rig(const EdRig *r,
                         SkinnedVert32C *vb, uint32_t *cur_v,
                         uint16_t *ib, uint32_t *cur_i,
                         uint16_t *bat, uint32_t *cur_bm,
                         BcrArchMeta *meta_out,
                         double *fk_ms_acc, double *pack_ms_acc,
                         float *max_err_io, uint32_t *f16_diff_io) {
    double t0 = bcr_now_ms();
    memset(meta_out, 0, sizeof(*meta_out));
    meta_out->present    = 1u;
    meta_out->bone_count = r->bone_count;
    meta_out->head_bone  = r->head_bone;
    memcpy(meta_out->head_local, r->head_local, 16u);
    meta_out->bounds_min[0] = r->bounds_min[0];
    meta_out->bounds_min[1] = r->bounds_min[1];
    meta_out->bounds_min[2] = r->bounds_min[2];
    meta_out->bounds_min[3] = 0.0f;
    meta_out->bounds_max[0] = r->bounds_max[0];
    meta_out->bounds_max[1] = r->bounds_max[1];
    meta_out->bounds_max[2] = r->bounds_max[2];
    meta_out->bounds_max[3] = 0.0f;
    meta_out->radius = r->bounds_min[3];
    meta_out->height = r->bounds_max[3];

    /* Clips (FK + FP16) */
    for (uint32_t c = 0u; c < BCR_CLIP_COUNT; ++c) {
        const EdClip *cl = &r->clips[c];
        uint32_t first_mat = *cur_bm;
        uint32_t mat_cnt   = cl->frames * r->bone_count;
        uint16_t *dst      = bat + (size_t)first_mat * 12u;
        ed_bcr_pack_clip_f16(r, c, dst);

        if (cl->orig_m34 && (max_err_io || f16_diff_io)) {
            size_t n = (size_t)mat_cnt * 12u;
            for (size_t k = 0u; k < n; ++k) {
                uint16_t ref = ed_bcr_f32_to_f16_canon(cl->orig_m34[k]);
                if (dst[k] != ref && f16_diff_io) (*f16_diff_io) += 1u;
            }
        }

        meta_out->clips[c].first_mat   = first_mat;
        meta_out->clips[c].frame_count = cl->frames;
        meta_out->clips[c].loop        = cl->loop ? 1u : 0u;
        meta_out->clips[c].fps         = cl->fps;
        *cur_bm += mat_cnt;
    }
    double t1 = bcr_now_ms();
    if (fk_ms_acc) *fk_ms_acc += (t1 - t0);

    /* LODs */
    for (uint32_t l = 0u; l < BCR_LOD_COUNT; ++l) {
        const EdLodMesh *lm = &r->lods[l];
        uint32_t base_v = *cur_v;
        uint32_t idx_o  = *cur_i;
        for (uint32_t v = 0u; v < lm->vert_count; ++v) {
            bcr_pack_vert(&lm->verts[v], r->bone_count, &vb[base_v + v]);
        }
        uint32_t kept = 0u;
        uint32_t tcnt = lm->index_count / 3u;
        for (uint32_t t = 0u; t < tcnt; ++t) {
            uint16_t i0 = lm->indices[t * 3u + 0u];
            uint16_t i1 = lm->indices[t * 3u + 1u];
            uint16_t i2 = lm->indices[t * 3u + 2u];
            if (i0 >= lm->vert_count || i1 >= lm->vert_count || i2 >= lm->vert_count) {
                return false;
            }
            if (i0 == i1 || i1 == i2 || i0 == i2) continue;
            const float *a = lm->verts[i0].pos_ao;
            const float *b = lm->verts[i1].pos_ao;
            const float *c = lm->verts[i2].pos_ao;
            double ux = (double)b[0] - a[0], uy = (double)b[1] - a[1], uz = (double)b[2] - a[2];
            double vx = (double)c[0] - a[0], vy = (double)c[1] - a[1], vz = (double)c[2] - a[2];
            double kx = uy * vz - uz * vy;
            double ky = uz * vx - ux * vz;
            double kz = ux * vy - uy * vx;
            if (kx * kx + ky * ky + kz * kz < 4e-20) continue;
            ib[idx_o + kept + 0u] = i0;
            ib[idx_o + kept + 1u] = i1;
            ib[idx_o + kept + 2u] = i2;
            kept += 3u;
        }
        if (kept == 0u) return false;
        meta_out->lods[l].indexOffset = idx_o;
        meta_out->lods[l].indexCount  = kept;
        meta_out->lods[l].baseVertex  = base_v;
        meta_out->lods[l].vertexCount = lm->vert_count;
        *cur_v += lm->vert_count;
        *cur_i += kept;
    }
    double t2 = bcr_now_ms();
    if (pack_ms_acc) *pack_ms_acc += (t2 - t1);
    return true;
}

static bool bcr_finalize_buffer(uint32_t arch_count, const BcrArchMeta *metas,
                                const SkinnedVert32C *vb, uint32_t total_v,
                                const uint16_t *ib, uint32_t total_i,
                                const uint16_t *bat, uint32_t total_bm,
                                EnemyMeshSlice quad,
                                uint8_t **out_bytes, size_t *out_len) {
    uint64_t meta_end = (uint64_t)sizeof(BcrHeader) +
                        (uint64_t)arch_count * (uint64_t)sizeof(BcrArchMeta);
    uint64_t v_bytes  = (uint64_t)total_v * (uint64_t)sizeof(SkinnedVert32C);
    uint64_t i_bytes  = (uint64_t)total_i * (uint64_t)sizeof(uint16_t);
    uint64_t b_bytes  = (uint64_t)total_bm * (uint64_t)BCR_BONE_MAT_BYTES;

    uint64_t v_off = bcr_align16_u64(meta_end);
    uint64_t i_off = bcr_align16_u64(v_off + v_bytes);
    uint64_t b_off = bcr_align16_u64(i_off + i_bytes);
    uint64_t fsize = bcr_align16_u64(b_off + b_bytes);
    if (fsize > (uint64_t)ED_BCR_MAX_FILE_BYTES) return false;

    uint8_t *buf = (uint8_t *)calloc(1u, (size_t)fsize);
    if (!buf) return false;

    BcrHeader hdr;
    memset(&hdr, 0, sizeof(hdr));
    hdr.magic           = BCR_MAGIC;
    hdr.version         = BCR_VERSION;
    hdr.arch_count      = arch_count;
    hdr.total_verts     = total_v;
    hdr.total_indices   = total_i;
    hdr.total_bone_mats = total_bm;
    hdr.verts_offset    = (uint32_t)v_off;
    hdr.indices_offset  = (uint32_t)i_off;
    hdr.bones_offset    = (uint32_t)b_off;
    hdr.flags           = BCR_FLAG_HAS_QUAD;
    hdr.pad[0]          = quad.indexOffset;
    hdr.pad[1]          = quad.indexCount;
    hdr.pad[2]          = quad.baseVertex;
    hdr.pad[3]          = quad.vertexCount;

    memcpy(buf, &hdr, sizeof(hdr));
    memcpy(buf + sizeof(hdr), metas, (size_t)arch_count * sizeof(BcrArchMeta));
    memcpy(buf + v_off, vb, (size_t)v_bytes);
    memcpy(buf + i_off, ib, (size_t)i_bytes);
    memcpy(buf + b_off, bat, (size_t)b_bytes);

    *out_bytes = buf;
    *out_len   = (size_t)fsize;
    return true;
}

bool ed_bcr_build_pack(const EdRig *const *rigs, uint32_t arch_count,
                       uint8_t **out_bytes, size_t *out_len, EdBcrBakeStats *stats) {
    if (!rigs || !out_bytes || !out_len) return false;
    *out_bytes = NULL;
    *out_len   = 0u;
    if (arch_count == 0u || arch_count > ED_MAX_ARCHES) return false;

    EdBcrBakeStats st;
    memset(&st, 0, sizeof(st));

    uint64_t cap_v = 4u, cap_i = 6u, cap_bm = 0u;
    uint32_t present = 0u;
    for (uint32_t a = 0u; a < arch_count; ++a) {
        if (!rigs[a]) continue;
        uint32_t rv = 0u, ri = 0u, rbm = 0u;
        if (!bcr_rig_counts_ok(rigs[a], &rv, &ri, &rbm)) return false;
        cap_v  += rv;
        cap_i  += ri;
        cap_bm += rbm;
        present += 1u;
    }
    if (present == 0u || cap_bm == 0u) return false;

    SkinnedVert32C *vb  = (SkinnedVert32C *)malloc((size_t)cap_v * sizeof(SkinnedVert32C));
    uint16_t       *ib  = (uint16_t *)malloc((size_t)cap_i * sizeof(uint16_t));
    uint16_t       *bat = (uint16_t *)malloc((size_t)cap_bm * 12u * sizeof(uint16_t));
    if (!vb || !ib || !bat) {
        free(vb); free(ib); free(bat);
        return false;
    }

    BcrArchMeta metas[ED_MAX_ARCHES];
    memset(metas, 0, sizeof(metas));
    uint32_t cur_v = 0u, cur_i = 0u, cur_bm = 0u;

    for (uint32_t a = 0u; a < arch_count; ++a) {
        if (!rigs[a]) continue;
        if (!bcr_emit_rig(rigs[a], vb, &cur_v, ib, &cur_i, bat, &cur_bm,
                          &metas[a], &st.fk_ms, &st.pack_ms,
                          &st.max_mat_err, &st.f16_diff_count)) {
            free(vb); free(ib); free(bat);
            return false;
        }
        st.dirty_arch_mask |= (1u << a);
    }

    double tp0 = bcr_now_ms();
    EnemyMeshSlice quad = { cur_i, 6u, cur_v, 4u };
    bcr_write_billboard_quad(&vb[cur_v], &ib[cur_i]);
    cur_v += 4u;
    cur_i += 6u;

    bool ok = bcr_finalize_buffer(arch_count, metas, vb, cur_v, ib, cur_i, bat, cur_bm,
                                  quad, out_bytes, out_len);
    st.pack_ms += (bcr_now_ms() - tp0);
    free(vb); free(ib); free(bat);

    if (ok) {
        st.total_bytes = (uint32_t)(*out_len);
        st.impostor_queued = true;
        if (stats) *stats = st;
    }
    return ok;
}

bool ed_bcr_splice_pack(const void *base_bcr, size_t base_len, const EdRig *r,
                        uint8_t **out_bytes, size_t *out_len, EdBcrBakeStats *stats) {
    if (!r || !out_bytes || !out_len) return false;
    *out_bytes = NULL;
    *out_len   = 0u;
    if (r->arch >= ED_MAX_ARCHES) return false;

    /* If no base pack is supplied, build a fresh 5-arch or 8-arch pack. */
    if (!base_bcr || base_len == 0u) {
        uint32_t ac = (r->arch < HORDE_ARCH_COUNT) ? HORDE_ARCH_COUNT : ED_MAX_ARCHES;
        const EdRig *arr[ED_MAX_ARCHES] = { 0 };
        arr[r->arch] = r;
        return ed_bcr_build_pack(arr, ac, out_bytes, out_len, stats);
    }

    BcrHeader bh;
    if (!ed_bcr_validate_memory(base_bcr, base_len, &bh, NULL, 0u)) return false;

    uint32_t rv = 0u, ri = 0u, rbm = 0u;
    if (!bcr_rig_counts_ok(r, &rv, &ri, &rbm)) return false;

    const uint8_t *bp = (const uint8_t *)base_bcr;
    BcrArchMeta bmetas[ED_MAX_ARCHES];
    memset(bmetas, 0, sizeof(bmetas));
    memcpy(bmetas, bp + sizeof(BcrHeader), (size_t)bh.arch_count * sizeof(BcrArchMeta));

    /* Preserve 5-arch pack when splicing arch 0..4; promote to 8-arch if r->arch >= 5. */
    uint32_t out_ac = bh.arch_count;
    if (r->arch >= out_ac) {
        out_ac = (r->arch < HORDE_ARCH_COUNT) ? HORDE_ARCH_COUNT : ED_MAX_ARCHES;
    }

    uint64_t cap_v = 4u + rv, cap_i = 6u + ri, cap_bm = rbm;
    for (uint32_t a = 0u; a < out_ac; ++a) {
        if (a == r->arch || a >= bh.arch_count || bmetas[a].present == 0u) continue;
        for (uint32_t l = 0u; l < BCR_LOD_COUNT; ++l) {
            cap_v += bmetas[a].lods[l].vertexCount;
            cap_i += bmetas[a].lods[l].indexCount;
        }
        for (uint32_t c = 0u; c < BCR_CLIP_COUNT; ++c) {
            cap_bm += (uint64_t)bmetas[a].clips[c].frame_count * (uint64_t)bmetas[a].bone_count;
        }
    }

    SkinnedVert32C *vb  = (SkinnedVert32C *)malloc((size_t)cap_v * sizeof(SkinnedVert32C));
    uint16_t       *ib  = (uint16_t *)malloc((size_t)cap_i * sizeof(uint16_t));
    uint16_t       *bat = (uint16_t *)malloc((size_t)cap_bm * 12u * sizeof(uint16_t));
    if (!vb || !ib || !bat) {
        free(vb); free(ib); free(bat);
        return false;
    }

    EdBcrBakeStats st;
    memset(&st, 0, sizeof(st));
    st.dirty_arch_mask = (1u << r->arch);

    /* Check if LOD3 impostor needs rebake against previous run[fc/4] */
    const uint16_t *prev_run_q = NULL;
    if (r->arch < bh.arch_count && bmetas[r->arch].present == 1u &&
        bmetas[r->arch].bone_count == r->bone_count) {
        BcrClipMeta pr = bmetas[r->arch].clips[ED_RIG_CLIP_RUN];
        if (pr.frame_count > 0u) {
            uint32_t qf = pr.frame_count / 4u;
            size_t off_bytes = (size_t)(pr.first_mat + qf * r->bone_count) * BCR_BONE_MAT_BYTES;
            prev_run_q = (const uint16_t *)(bp + bh.bones_offset + off_bytes);
        }
    }

    const uint8_t *b_vb  = bp + bh.verts_offset;
    const uint8_t *b_ib  = bp + bh.indices_offset;
    const uint8_t *b_bat = bp + bh.bones_offset;

    BcrArchMeta ometas[ED_MAX_ARCHES];
    memset(ometas, 0, sizeof(ometas));
    uint32_t cur_v = 0u, cur_i = 0u, cur_bm = 0u;

    for (uint32_t a = 0u; a < out_ac; ++a) {
        if (a == r->arch) {
            /* If mesh is untouched and base has matching bone_count, we can still
             * emit directly from EdRig (fast: <0.3 ms) or copy base LODs verbatim. */
            if (r->mesh_dirty_mask == 0u && a < bh.arch_count && bmetas[a].present == 1u &&
                bmetas[a].bone_count == r->bone_count) {
                double t0 = bcr_now_ms();
                BcrArchMeta m = bmetas[a];
                m.head_bone = r->head_bone;
                memcpy(m.head_local, r->head_local, 16u);
                m.bounds_min[0] = r->bounds_min[0];
                m.bounds_min[1] = r->bounds_min[1];
                m.bounds_min[2] = r->bounds_min[2];
                m.bounds_min[3] = 0.0f;
                m.bounds_max[0] = r->bounds_max[0];
                m.bounds_max[1] = r->bounds_max[1];
                m.bounds_max[2] = r->bounds_max[2];
                m.bounds_max[3] = 0.0f;
                m.radius = r->bounds_min[3];
                m.height = r->bounds_max[3];
                for (uint32_t c = 0u; c < BCR_CLIP_COUNT; ++c) {
                    const EdClip *cl = &r->clips[c];
                    uint32_t fm = cur_bm;
                    uint32_t mc = cl->frames * r->bone_count;
                    uint16_t *dst = bat + (size_t)fm * 12u;
                    ed_bcr_pack_clip_f16(r, c, dst);
                    if (cl->orig_m34) {
                        size_t n = (size_t)mc * 12u;
                        for (size_t k = 0u; k < n; ++k) {
                            if (dst[k] != ed_bcr_f32_to_f16_canon(cl->orig_m34[k])) {
                                st.f16_diff_count += 1u;
                            }
                        }
                    }
                    m.clips[c] = (BcrClipMeta){ fm, cl->frames, cl->loop ? 1u : 0u, cl->fps };
                    cur_bm += mc;
                }
                double t1 = bcr_now_ms();
                st.fk_ms += (t1 - t0);
                /* Copy base LODs verbatim if they fit inside reserved capacity */
                uint64_t bv_need = 0u, bi_need = 0u;
                for (uint32_t l = 0u; l < BCR_LOD_COUNT; ++l) {
                    bv_need += bmetas[a].lods[l].vertexCount;
                    bi_need += bmetas[a].lods[l].indexCount;
                }
                if (bv_need <= rv && bi_need <= ri) {
                    for (uint32_t l = 0u; l < BCR_LOD_COUNT; ++l) {
                        EnemyMeshSlice sl = bmetas[a].lods[l];
                        memcpy(&vb[cur_v], b_vb + (size_t)sl.baseVertex * sizeof(SkinnedVert32C),
                               (size_t)sl.vertexCount * sizeof(SkinnedVert32C));
                        memcpy(&ib[cur_i], b_ib + (size_t)sl.indexOffset * sizeof(uint16_t),
                               (size_t)sl.indexCount * sizeof(uint16_t));
                        m.lods[l] = (EnemyMeshSlice){ cur_i, sl.indexCount, cur_v, sl.vertexCount };
                        cur_v += sl.vertexCount;
                        cur_i += sl.indexCount;
                    }
                    ometas[a] = m;
                    st.pack_ms += (bcr_now_ms() - t1);
                } else {
                    /* Rewind cur_bm and pack fresh from EdRig */
                    cur_bm = m.clips[0].first_mat;
                    st.f16_diff_count = 0u;
                    if (!bcr_emit_rig(r, vb, &cur_v, ib, &cur_i, bat, &cur_bm,
                                      &ometas[a], &st.fk_ms, &st.pack_ms,
                                      &st.max_mat_err, &st.f16_diff_count)) {
                        free(vb); free(ib); free(bat);
                        return false;
                    }
                }
            } else {
                if (!bcr_emit_rig(r, vb, &cur_v, ib, &cur_i, bat, &cur_bm,
                                  &ometas[a], &st.fk_ms, &st.pack_ms,
                                  &st.max_mat_err, &st.f16_diff_count)) {
                    free(vb); free(ib); free(bat);
                    return false;
                }
            }
            continue;
        }

        if (a >= bh.arch_count || bmetas[a].present == 0u) continue;

        double tp0 = bcr_now_ms();
        BcrArchMeta m = bmetas[a];
        for (uint32_t l = 0u; l < BCR_LOD_COUNT; ++l) {
            EnemyMeshSlice sl = bmetas[a].lods[l];
            memcpy(&vb[cur_v], b_vb + (size_t)sl.baseVertex * sizeof(SkinnedVert32C),
                   (size_t)sl.vertexCount * sizeof(SkinnedVert32C));
            memcpy(&ib[cur_i], b_ib + (size_t)sl.indexOffset * sizeof(uint16_t),
                   (size_t)sl.indexCount * sizeof(uint16_t));
            m.lods[l] = (EnemyMeshSlice){ cur_i, sl.indexCount, cur_v, sl.vertexCount };
            cur_v += sl.vertexCount;
            cur_i += sl.indexCount;
        }
        for (uint32_t c = 0u; c < BCR_CLIP_COUNT; ++c) {
            BcrClipMeta cl = bmetas[a].clips[c];
            uint32_t mc = cl.frame_count * m.bone_count;
            memcpy(bat + (size_t)cur_bm * 12u,
                   b_bat + (size_t)cl.first_mat * BCR_BONE_MAT_BYTES,
                   (size_t)mc * BCR_BONE_MAT_BYTES);
            m.clips[c].first_mat = cur_bm;
            cur_bm += mc;
        }
        ometas[a] = m;
        st.pack_ms += (bcr_now_ms() - tp0);
    }

    /* Check impostor rebake flag */
    if (r->mesh_dirty_mask != 0u || !prev_run_q) {
        st.impostor_queued = true;
    } else {
        BcrClipMeta nr = ometas[r->arch].clips[ED_RIG_CLIP_RUN];
        uint32_t qf = nr.frame_count / 4u;
        const uint16_t *new_run_q = bat + (size_t)(nr.first_mat + qf * r->bone_count) * 12u;
        st.impostor_queued = (memcmp(new_run_q, prev_run_q,
                                     (size_t)r->bone_count * BCR_BONE_MAT_BYTES) != 0);
    }

    double tf0 = bcr_now_ms();
    EnemyMeshSlice quad = { cur_i, 6u, cur_v, 4u };
    if ((bh.flags & BCR_FLAG_HAS_QUAD) != 0u) {
        memcpy(&vb[cur_v], b_vb + (size_t)bh.pad[2] * sizeof(SkinnedVert32C),
               4u * sizeof(SkinnedVert32C));
        memcpy(&ib[cur_i], b_ib + (size_t)bh.pad[0] * sizeof(uint16_t),
               6u * sizeof(uint16_t));
    } else {
        bcr_write_billboard_quad(&vb[cur_v], &ib[cur_i]);
    }
    cur_v += 4u;
    cur_i += 6u;

    bool ok = bcr_finalize_buffer(out_ac, ometas, vb, cur_v, ib, cur_i, bat, cur_bm,
                                  quad, out_bytes, out_len);
    st.pack_ms += (bcr_now_ms() - tf0);
    free(vb); free(ib); free(bat);

    if (ok) {
        st.total_bytes = (uint32_t)(*out_len);
        if (stats) *stats = st;
    }
    return ok;
}

/* -------------------------------------------------------------------------- */
/* Atomic Disk Write & Impostor Dirty Check                                   */
/* -------------------------------------------------------------------------- */

bool ed_bcr_write_atomic(const char *path, const void *bytes, size_t len,
                         bool full_fsync, char *err, size_t err_cap) {
    if (!path || path[0] == '\0' || (!bytes && len > 0u)) {
        bcr_set_err(err, err_cap, "invalid arguments to ed_bcr_write_atomic");
        return false;
    }
    size_t plen = strlen(path);
    char *tmp = (char *)malloc(plen + 32u);
    if (!tmp) {
        bcr_set_err(err, err_cap, "out of memory");
        return false;
    }
    snprintf(tmp, plen + 32u, "%s.tmp.XXXXXX", path);

    int fd = mkstemp(tmp);
    if (fd < 0) {
        bcr_set_err(err, err_cap, "mkstemp('%s') failed: %s", tmp, strerror(errno));
        free(tmp);
        return false;
    }

    const uint8_t *p = (const uint8_t *)bytes;
    size_t written = 0u;
    while (written < len) {
        ssize_t n = write(fd, p + written, len - written);
        if (n < 0) {
            if (errno == EINTR) continue;
            bcr_set_err(err, err_cap, "write('%s') failed: %s", tmp, strerror(errno));
            close(fd);
            unlink(tmp);
            free(tmp);
            return false;
        }
        written += (size_t)n;
    }

    if (full_fsync) {
#if defined(__APPLE__) && defined(F_FULLFSYNC)
        if (fcntl(fd, F_FULLFSYNC) != 0) {
            (void)fsync(fd);
        }
#else
        (void)fsync(fd);
#endif
    }

    if (close(fd) != 0) {
        bcr_set_err(err, err_cap, "close('%s') failed: %s", tmp, strerror(errno));
        unlink(tmp);
        free(tmp);
        return false;
    }

    if (rename(tmp, path) != 0) {
        bcr_set_err(err, err_cap, "rename('%s' -> '%s') failed: %s", tmp, path, strerror(errno));
        unlink(tmp);
        free(tmp);
        return false;
    }

    free(tmp);
    return true;
}

bool ed_bcr_needs_impostor_rebake(const EdRig *r, const uint16_t *prev_run_q_f16) {
    if (!r || r->bone_count == 0u || r->bone_count > ED_MAX_BONES) return false;
    if (r->mesh_dirty_mask != 0u || !prev_run_q_f16) return true;
    const EdClip *run = &r->clips[ED_RIG_CLIP_RUN];
    if (run->frames == 0u) return false;

    uint32_t qf = run->frames / 4u;
    uint16_t cur[ED_MAX_BONES * 12u];
    if (run->baked_f16 && run->dirty == 0u &&
        (r->clip_dirty_mask & (1u << ED_RIG_CLIP_RUN)) == 0u) {
        memcpy(cur, run->baked_f16 + (size_t)qf * r->bone_count * 12u,
               (size_t)r->bone_count * 12u * sizeof(uint16_t));
    } else {
        EdPoseSample pose;
        ed_rig_eval_frame(r, ED_RIG_CLIP_RUN, qf, &pose);
        for (uint32_t b = 0u; b < r->bone_count; ++b) {
            bcr_pack_mat34_f16(pose.skin[b].r, cur + (size_t)b * 12u);
        }
    }
    return memcmp(cur, prev_run_q_f16, (size_t)r->bone_count * BCR_BONE_MAT_BYTES) != 0;
}