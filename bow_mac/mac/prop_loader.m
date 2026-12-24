#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include "prop_loader.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* ============================================================================
 * Math & Packing Helpers (exact match with world_meshes_v5.m)
 * ============================================================================ */

static inline float hp_clampf(float v, float lo, float hi) {
    return v < lo ? lo : (v > hi ? hi : v);
}

static inline float hp_lerpf(float a, float b, float t) {
    return a + (b - a) * t;
}

static inline float hp_smoothstep(float t) {
    t = hp_clampf(t, 0.0f, 1.0f);
    return t * t * (3.0f - 2.0f * t);
}

static inline uint8_t hp_to_u8(float v) {
    return (uint8_t)lrintf(hp_clampf(v, 0.0f, 1.0f) * 255.0f);
}

static uint32_t hp_pack_oct_snorm16(float nx, float ny, float nz) {
    float l1 = fabsf(nx) + fabsf(ny) + fabsf(nz);
    float inv = 1.0f / (l1 > 1e-8f ? l1 : 1e-8f);
    float px = nx * inv;
    float py = ny * inv;
    if (nz < 0.0f) {
        float sx = (px >= 0.0f) ? 1.0f : -1.0f;
        float sy = (py >= 0.0f) ? 1.0f : -1.0f;
        float ox = (1.0f - fabsf(py)) * sx;
        float oy = (1.0f - fabsf(px)) * sy;
        px = ox;
        py = oy;
    }
    int16_t ix = (int16_t)lrintf(hp_clampf(px, -1.0f, 1.0f) * 32767.0f);
    int16_t iy = (int16_t)lrintf(hp_clampf(py, -1.0f, 1.0f) * 32767.0f);
    return (uint32_t)(uint16_t)ix | ((uint32_t)(uint16_t)iy << 16u);
}

/* ============================================================================
 * Art-Directed Glow Remapping (ZERO blue/cyan crystals!)
 * ============================================================================ */

void hero_prop_eval_glow(float purify_t, float pulse_phase, HeroPropGlow *out) {
    if (!out) return;
    float p = hp_smoothstep(isfinite(purify_t) ? purify_t : 0.0f);
    float ph = isfinite(pulse_phase) ? pulse_phase : 0.0f;
    float pulse = 0.84f + 0.16f * sinf(ph);

    /* Three-stop warm ramp:
     *   0.0 = smoldering blood-crimson / magma-ember
     *   0.5 = blazing molten amber-ember (no muddy/cool midpoint)
     *   1.0 = radiant warm sunlight-gold */
    float ar, ag, ab;
    float er, eg, eb;
    if (p < 0.5f) {
        float u = hp_smoothstep(p * 2.0f);
        ar = hp_lerpf(0.76f, 0.96f, u);
        ag = hp_lerpf(0.14f, 0.44f, u);
        ab = hp_lerpf(0.06f, 0.10f, u);

        er = hp_lerpf(3.60f, 4.80f, u);
        eg = hp_lerpf(0.38f, 1.55f, u);
        eb = hp_lerpf(0.07f, 0.18f, u);
    } else {
        float u = hp_smoothstep((p - 0.5f) * 2.0f);
        ar = hp_lerpf(0.96f, 0.99f, u);
        ag = hp_lerpf(0.44f, 0.86f, u);
        ab = hp_lerpf(0.10f, 0.52f, u);

        er = hp_lerpf(4.80f, 4.40f, u);
        eg = hp_lerpf(1.55f, 3.05f, u);
        eb = hp_lerpf(0.18f, 0.92f, u);
    }

    out->albedo_srgb[0]  = ar;
    out->albedo_srgb[1]  = ag;
    out->albedo_srgb[2]  = ab;
    out->albedo_srgb[3]  = p;

    out->emissive_hdr[0] = er * pulse;
    out->emissive_hdr[1] = eg * pulse;
    out->emissive_hdr[2] = eb * pulse;
    out->emissive_hdr[3] = pulse;
}

uint32_t hero_prop_glow_rgba8(float purify_t, float weight, float ao) {
    HeroPropGlow g;
    hero_prop_eval_glow(purify_t, 0.0f, &g);
    float w = hp_clampf(isfinite(weight) ? weight : 0.85f, 0.15f, 1.25f);
    /* Blend slightly toward deep charred crimson (corrupted) or burnished gold
     * (purified) on dimmer rune crevices, and hot ember/ivory-gold on peaks. */
    float p = g.albedo_srgb[3];
    float lo_r = hp_lerpf(0.34f, 0.72f, p);
    float lo_g = hp_lerpf(0.04f, 0.52f, p);
    float lo_b = hp_lerpf(0.02f, 0.20f, p);
    float hi_r = hp_lerpf(0.98f, 1.00f, p);
    float hi_g = hp_lerpf(0.30f, 0.93f, p);
    float hi_b = hp_lerpf(0.07f, 0.64f, p);
    float t = hp_clampf(w, 0.0f, 1.0f);
    float r = hp_lerpf(lo_r, hi_r, t);
    float gr = hp_lerpf(lo_g, hi_g, t);
    float b = hp_lerpf(lo_b, hi_b, t);
    return wv5_pack_rgba8(hp_to_u8(r), hp_to_u8(gr), hp_to_u8(b), hp_to_u8(ao));
}

HeroPropInstance hero_prop_make_instance(float x, float y, float z,
                                         float scale, float yaw,
                                         float purify_t, float time_s) {
    HeroPropInstance inst;
    memset(&inst, 0, sizeof(inst));
    float t = isfinite(time_s) ? time_s : 0.0f;
    float p = hp_clampf(isfinite(purify_t) ? purify_t : 0.0f, 0.0f, 1.0f);
    inst.px = x;
    inst.py = y;
    inst.pz = z;
    inst.scale = (isfinite(scale) && scale > 0.001f) ? scale : 1.0f;
    inst.yaw = isfinite(yaw) ? yaw : 0.0f;
    inst.purify_t = p;
    inst.spin = t * hp_lerpf(0.35f, 0.75f, p);
    inst.bob = sinf(t * 1.6f + x * 0.13f + z * 0.11f) * 0.14f;
    hero_prop_eval_glow(p, t * 2.1f + x * 0.35f, &inst.glow);
    return inst;
}

/* ============================================================================
 * Dynamic Mesh Builder
 * ============================================================================ */

typedef struct HpMesh {
    WorldVertV5 *verts;
    uint32_t     vcount, vcap;
    uint32_t    *idx;
    uint32_t     icount, icap;
    float        bmin[4];
    float        bmax[4];
    uint32_t     glowCount;
} HpMesh;

static void hm_init(HpMesh *m) {
    memset(m, 0, sizeof(*m));
    m->bmin[0] = m->bmin[1] = m->bmin[2] =  1e30f;
    m->bmax[0] = m->bmax[1] = m->bmax[2] = -1e30f;
}

static void hm_free(HpMesh *m) {
    free(m->verts);
    free(m->idx);
    memset(m, 0, sizeof(*m));
}

static bool hm_reserve_v(HpMesh *m, uint32_t need) {
    if (need <= m->vcap) return true;
    uint32_t nc = m->vcap ? m->vcap * 2u : 256u;
    while (nc < need) nc *= 2u;
    WorldVertV5 *nv = (WorldVertV5 *)realloc(m->verts, (size_t)nc * sizeof(WorldVertV5));
    if (!nv) return false;
    m->verts = nv;
    m->vcap = nc;
    return true;
}

static bool hm_reserve_i(HpMesh *m, uint32_t need) {
    if (need <= m->icap) return true;
    uint32_t nc = m->icap ? m->icap * 2u : 512u;
    while (nc < need) nc *= 2u;
    uint32_t *ni = (uint32_t *)realloc(m->idx, (size_t)nc * sizeof(uint32_t));
    if (!ni) return false;
    m->idx = ni;
    m->icap = nc;
    return true;
}

static void hm_expand_bounds(HpMesh *m, float x, float y, float z) {
    if (x < m->bmin[0]) m->bmin[0] = x;
    if (y < m->bmin[1]) m->bmin[1] = y;
    if (z < m->bmin[2]) m->bmin[2] = z;
    if (x > m->bmax[0]) m->bmax[0] = x;
    if (y > m->bmax[1]) m->bmax[1] = y;
    if (z > m->bmax[2]) m->bmax[2] = z;
}

static void hm_compute_tangents(HpMesh *m) {
    uint32_t nv = m->vcount;
    if (nv == 0u) return;
    float *tx = (float *)calloc(nv, sizeof(float));
    float *ty = (float *)calloc(nv, sizeof(float));
    float *tz = (float *)calloc(nv, sizeof(float));
    float *bx = (float *)calloc(nv, sizeof(float));
    float *by = (float *)calloc(nv, sizeof(float));
    float *bz = (float *)calloc(nv, sizeof(float));
    if (!tx || !ty || !tz || !bx || !by || !bz) {
        free(tx); free(ty); free(tz); free(bx); free(by); free(bz);
        return;
    }

    for (uint32_t i = 0u; i + 2u < m->icount; i += 3u) {
        uint32_t i0 = m->idx[i], i1 = m->idx[i + 1u], i2 = m->idx[i + 2u];
        const WorldVertV5 *v0 = &m->verts[i0];
        const WorldVertV5 *v1 = &m->verts[i1];
        const WorldVertV5 *v2 = &m->verts[i2];
        float e1x = v1->px - v0->px, e1y = v1->py - v0->py, e1z = v1->pz - v0->pz;
        float e2x = v2->px - v0->px, e2y = v2->py - v0->py, e2z = v2->pz - v0->pz;
        float du1 = v1->u - v0->u, dv1 = v1->v - v0->v;
        float du2 = v2->u - v0->u, dv2 = v2->v - v0->v;
        float det = du1 * dv2 - du2 * dv1;
        if (fabsf(det) < 1e-8f) continue;
        float r = 1.0f / det;
        float sx = (dv2 * e1x - dv1 * e2x) * r;
        float sy = (dv2 * e1y - dv1 * e2y) * r;
        float sz = (dv2 * e1z - dv1 * e2z) * r;
        float ux = (du1 * e2x - du2 * e1x) * r;
        float uy = (du1 * e2y - du2 * e1y) * r;
        float uz = (du1 * e2z - du2 * e1z) * r;
        uint32_t ids[3] = { i0, i1, i2 };
        for (int k = 0; k < 3; k++) {
            uint32_t vi = ids[k];
            tx[vi] += sx; ty[vi] += sy; tz[vi] += sz;
            bx[vi] += ux; by[vi] += uy; bz[vi] += uz;
        }
    }

    for (uint32_t i = 0u; i < nv; i++) {
        WorldVertV5 *v = &m->verts[i];
        float nx = v->nx, ny = v->ny, nz = v->nz;
        float nl = sqrtf(nx * nx + ny * ny + nz * nz);
        if (nl > 1e-6f) { nx /= nl; ny /= nl; nz /= nl; }
        else { nx = 0.0f; ny = 1.0f; nz = 0.0f; }
        v->nx = nx; v->ny = ny; v->nz = nz;

        float dot = nx * tx[i] + ny * ty[i] + nz * tz[i];
        float ox = tx[i] - nx * dot;
        float oy = ty[i] - ny * dot;
        float oz = tz[i] - nz * dot;
        float ol = sqrtf(ox * ox + oy * oy + oz * oz);
        if (ol < 1e-5f) {
            float rx = fabsf(ny) < 0.9f ? 0.0f : 1.0f;
            float ry = fabsf(ny) < 0.9f ? 1.0f : 0.0f;
            float rz = 0.0f;
            ox = ny * rz - nz * ry;
            oy = nz * rx - nx * rz;
            oz = nx * ry - ny * rx;
            ol = sqrtf(ox * ox + oy * oy + oz * oz);
            if (ol < 1e-5f) { ox = 1.0f; oy = 0.0f; oz = 0.0f; ol = 1.0f; }
        }
        ox /= ol; oy /= ol; oz /= ol;

        float cx = ny * oz - nz * oy;
        float cy = nz * ox - nx * oz;
        float cz = nx * oy - ny * ox;
        bool bneg = (cx * bx[i] + cy * by[i] + cz * bz[i]) < 0.0f;

        v->tan_oct_sign = hp_pack_oct_snorm16(ox, oy, oz);
        uint32_t fl = (v->meta >> 24u) & 0xFFu;
        if (bneg) fl |= WV5_FLAG_BITAN_NEG;
        else      fl &= ~WV5_FLAG_BITAN_NEG;
        v->meta = (v->meta & 0x00FFFFFFu) | (fl << 24u);
    }

    free(tx); free(ty); free(tz); free(bx); free(by); free(bz);
}

static uint32_t hp_map_material(uint32_t pjson_mat,
                                uint32_t part_id,
                                uint8_t emissive_u8,
                                uint8_t src_r, uint8_t src_g, uint8_t src_b,
                                float ao,
                                uint32_t *out_rgba8,
                                float *out_uv_scale,
                                bool *out_is_glow) {
    uint8_t pbr_mat = (uint8_t)PBR_MAT_ASHLAR_STONE;
    uint8_t sub     = (uint8_t)WV5_SUB_DEFAULT;
    uint8_t flags   = (uint8_t)((part_id & HERO_PROP_PART_MASK) << HERO_PROP_PART_SHIFT);
    float uv_scale  = 1.0f;
    bool is_glow    = false;

    switch (pjson_mat) {
        case 0u: /* carved limestone / ashlar */
            pbr_mat = (uint8_t)PBR_MAT_ASHLAR_STONE;
            sub     = (uint8_t)WV5_SUB_DEFAULT;
            break;
        case 1u: /* burnished bronze / gold trim */
            pbr_mat = (uint8_t)PBR_MAT_FORGED_METAL;
            sub     = (uint8_t)WV5_SUB_RUNE_TRIM;
            break;
        case 2u: /* cushion moss */
            pbr_mat = (uint8_t)PBR_MAT_MOSS;
            sub     = (uint8_t)WV5_SUB_MOSS_CAP;
            break;
        case 3u: /* crystal / rune glow — ALWAYS remapped, ZERO blue/cyan! */
            pbr_mat = (uint8_t)PBR_MAT_FORGED_METAL;
            sub     = (uint8_t)WV5_SUB_RUNE_TRIM;
            flags  |= (uint8_t)(WV5_FLAG_EMISSIVE | HERO_PROP_FLAG_GLOW);
            is_glow = true;
            break;
        case 4u: /* charred obsidian / dark carved tablet */
        default:
            pbr_mat = (uint8_t)PBR_MAT_CLIFF_ROCK;
            sub     = (uint8_t)WV5_SUB_DEFAULT;
            break;
    }

    if (is_glow) {
        float luma = (0.2126f * (float)src_r + 0.7152f * (float)src_g + 0.0722f * (float)src_b) / 255.0f;
        float em_w = (float)emissive_u8 / 255.0f;
        float weight = hp_clampf(em_w > 0.05f ? (0.35f * luma + 0.65f * em_w) : fmaxf(luma, 0.55f),
                                 0.20f, 1.0f);
        uv_scale = weight;
        *out_rgba8 = hero_prop_glow_rgba8(0.0f, weight, ao); /* default: corrupted crimson-ember */
    } else {
        /* Guard against any stray bright cyan/blue tint on non-glow vertices. */
        uint8_t r = src_r, g = src_g, b = src_b;
        if (b > 110u && (float)b > (float)r * 1.35f && (float)b > (float)g * 1.10f) {
            uint8_t avg = (uint8_t)(((uint32_t)r + (uint32_t)g + (uint32_t)b) / 3u);
            r = avg; g = (uint8_t)((uint32_t)avg * 92u / 100u); b = (uint8_t)((uint32_t)avg * 80u / 100u);
        }
        *out_rgba8 = wv5_pack_rgba8(r, g, b, hp_to_u8(ao));
    }

    *out_uv_scale = uv_scale;
    *out_is_glow  = is_glow;
    /* wind_w MUST remain 0 so prop_vs never sways stone/bronze hero props. */
    return wv5_pack_meta(pbr_mat, sub, 0u, flags);
}

/* ============================================================================
 * `.pjson` Loader
 * ============================================================================ */

static NSString *hp_find_pjson(const char *dir_or_null, NSString *filename) {
    NSFileManager *fm = [NSFileManager defaultManager];
    if (dir_or_null && dir_or_null[0] != '\0') {
        NSString *dir = [[NSString stringWithUTF8String:dir_or_null] stringByExpandingTildeInPath];
        NSString *p = [dir stringByAppendingPathComponent:filename];
        if ([fm fileExistsAtPath:p]) return p;
    }
    NSString *rel = [@"assets/props" stringByAppendingPathComponent:filename];
    NSString *exeDir = [[[NSProcessInfo processInfo].arguments.firstObject stringByResolvingSymlinksInPath]
                        stringByDeletingLastPathComponent];
    NSString *bundleRes = [[NSBundle mainBundle] resourcePath];
    NSMutableArray<NSString *> *cands = [NSMutableArray arrayWithCapacity:6];
    [cands addObject:rel];
    [cands addObject:[@"bow" stringByAppendingPathComponent:rel]];
    [cands addObject:[@".." stringByAppendingPathComponent:rel]];
    if (exeDir.length > 0u) {
        [cands addObject:[exeDir stringByAppendingPathComponent:rel]];
        [cands addObject:[[exeDir stringByDeletingLastPathComponent] stringByAppendingPathComponent:rel]];
    }
    if (bundleRes.length > 0u) {
        [cands addObject:[bundleRes stringByAppendingPathComponent:rel]];
    }
    for (NSString *c in cands) {
        if ([fm fileExistsAtPath:c]) return c;
    }
    return nil;
}

static bool hp_load_pjson(NSString *path, HpMesh *out) {
    if (!path) return false;
    NSError *err = nil;
    NSData *data = [NSData dataWithContentsOfFile:path options:0 error:&err];
    if (!data || data.length == 0u) return false;
    id rootObj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&err];
    if (![rootObj isKindOfClass:[NSDictionary class]]) return false;
    NSDictionary *root = (NSDictionary *)rootObj;

    NSArray *pos  = [root[@"positions"] isKindOfClass:[NSArray class]] ? root[@"positions"] : nil;
    NSArray *nrm  = [root[@"normals"]   isKindOfClass:[NSArray class]] ? root[@"normals"]   : nil;
    NSArray *uvs  = [root[@"uvs"]       isKindOfClass:[NSArray class]] ? root[@"uvs"]       : nil;
    NSArray *aos  = [root[@"ao"]        isKindOfClass:[NSArray class]] ? root[@"ao"]        : nil;
    NSArray *cols = [root[@"colors"]    isKindOfClass:[NSArray class]] ? root[@"colors"]    : nil;
    NSArray *meta = [root[@"meta"]      isKindOfClass:[NSArray class]] ? root[@"meta"]      : nil;
    NSArray *idxs = [root[@"indices"]   isKindOfClass:[NSArray class]] ? root[@"indices"]   : nil;

    if (!pos || !nrm || !idxs) return false;
    if (pos.count == 0u || (pos.count % 3u) != 0u) return false;
    NSUInteger nv = pos.count / 3u;
    if (nv > 262144u) return false;
    if (nrm.count != nv * 3u) return false;
    if (uvs  && uvs.count  != nv * 2u) return false;
    if (aos  && aos.count  != nv)      return false;
    if (cols && cols.count != nv * 4u) return false;
    if (meta && meta.count != nv * 4u) return false;
    if (idxs.count == 0u || (idxs.count % 3u) != 0u || idxs.count > 1048576u) return false;

    hm_init(out);
    if (!hm_reserve_v(out, (uint32_t)nv) || !hm_reserve_i(out, (uint32_t)idxs.count)) {
        hm_free(out);
        return false;
    }

    for (NSUInteger i = 0u; i < nv; i++) {
        float px = [pos[i * 3u + 0u] floatValue];
        float py = [pos[i * 3u + 1u] floatValue];
        float pz = [pos[i * 3u + 2u] floatValue];
        float nx = [nrm[i * 3u + 0u] floatValue];
        float ny = [nrm[i * 3u + 1u] floatValue];
        float nz = [nrm[i * 3u + 2u] floatValue];
        float u  = uvs ? [uvs[i * 2u + 0u] floatValue] : (px * 0.5f);
        float v  = uvs ? [uvs[i * 2u + 1u] floatValue] : (py * 0.5f);
        float ao = aos ? [aos[i] floatValue] : 0.85f;
        if (!isfinite(px) || !isfinite(py) || !isfinite(pz) ||
            !isfinite(nx) || !isfinite(ny) || !isfinite(nz) ||
            !isfinite(u)  || !isfinite(v)  || !isfinite(ao)) {
            hm_free(out);
            return false;
        }
        ao = hp_clampf(ao, 0.05f, 1.0f);

        uint8_t sr = cols ? (uint8_t)hp_clampf([cols[i * 4u + 0u] floatValue], 0.0f, 255.0f) : 185u;
        uint8_t sg = cols ? (uint8_t)hp_clampf([cols[i * 4u + 1u] floatValue], 0.0f, 255.0f) : 176u;
        uint8_t sb = cols ? (uint8_t)hp_clampf([cols[i * 4u + 2u] floatValue], 0.0f, 255.0f) : 160u;

        uint32_t mat_id  = meta ? (uint32_t)[meta[i * 4u + 0u] unsignedIntValue] : 0u;
        uint32_t part_id = meta ? (uint32_t)[meta[i * 4u + 1u] unsignedIntValue] : 0u;
        uint8_t  em_u8   = meta ? (uint8_t)hp_clampf([meta[i * 4u + 2u] floatValue], 0.0f, 255.0f) : 0u;

        uint32_t rgba8 = 0u;
        float uv_scale = 1.0f;
        bool is_glow = false;
        uint32_t packed_meta = hp_map_material(mat_id, part_id, em_u8, sr, sg, sb, ao,
                                               &rgba8, &uv_scale, &is_glow);
        if (is_glow) out->glowCount++;

        out->verts[i] = (WorldVertV5){
            .px = px, .py = py, .pz = pz, .u = u,
            .nx = nx, .ny = ny, .nz = nz, .v = v,
            .tan_oct_sign = 0u,
            .color_rgba8  = rgba8,
            .meta         = packed_meta,
            .uv_scale     = uv_scale,
        };
        hm_expand_bounds(out, px, py, pz);
    }
    out->vcount = (uint32_t)nv;

    for (NSUInteger i = 0u; i < idxs.count; i++) {
        NSInteger iv = [idxs[i] integerValue];
        if (iv < 0 || (NSUInteger)iv >= nv) {
            hm_free(out);
            return false;
        }
        out->idx[i] = (uint32_t)iv;
    }
    out->icount = (uint32_t)idxs.count;

    hm_compute_tangents(out);
    return true;
}

/* ============================================================================
 * Graceful Procedural Fallback Meshes (CCW, right-handed Y-up)
 * ============================================================================ */

static uint32_t hm_push_v(HpMesh *m,
                          float px, float py, float pz,
                          float nx, float ny, float nz,
                          float u, float v,
                          uint32_t pjson_mat, uint32_t part_id,
                          uint8_t r, uint8_t g, uint8_t b, float ao) {
    if (!hm_reserve_v(m, m->vcount + 1u)) return 0u;
    uint32_t rgba8 = 0u;
    float uv_scale = 1.0f;
    bool is_glow = false;
    uint32_t pm = hp_map_material(pjson_mat, part_id, pjson_mat == 3u ? 235u : 0u,
                                  r, g, b, ao, &rgba8, &uv_scale, &is_glow);
    if (is_glow) m->glowCount++;
    uint32_t id = m->vcount++;
    m->verts[id] = (WorldVertV5){
        .px = px, .py = py, .pz = pz, .u = u,
        .nx = nx, .ny = ny, .nz = nz, .v = v,
        .color_rgba8 = rgba8, .meta = pm, .uv_scale = uv_scale,
    };
    hm_expand_bounds(m, px, py, pz);
    return id;
}

static void hm_push_tri(HpMesh *m, uint32_t a, uint32_t b, uint32_t c) {
    if (!hm_reserve_i(m, m->icount + 3u)) return;
    m->idx[m->icount++] = a;
    m->idx[m->icount++] = b;
    m->idx[m->icount++] = c;
}

static void hm_add_frustum(HpMesh *m,
                           float cx, float cz, float y0, float y1,
                           float r0, float r1, uint32_t sides, float yaw,
                           uint32_t mat, uint32_t part,
                           uint8_t cr, uint8_t cg, uint8_t cb, float ao) {
    const float tau = 6.28318530718f;
    float dy = y1 - y0;
    float dr = r0 - r1;
    for (uint32_t i = 0u; i < sides; i++) {
        float a0 = yaw + tau * (float)i / (float)sides;
        float a1 = yaw + tau * (float)(i + 1u) / (float)sides;
        float am = 0.5f * (a0 + a1);
        float c0 = cosf(a0), s0 = sinf(a0);
        float c1 = cosf(a1), s1 = sinf(a1);
        float nx = cosf(am) * dy, ny = dr, nz = sinf(am) * dy;
        float nl = sqrtf(nx * nx + ny * ny + nz * nz);
        if (nl > 1e-6f) { nx /= nl; ny /= nl; nz /= nl; }
        else { nx = cosf(am); ny = 0.0f; nz = sinf(am); }

        uint32_t v0 = hm_push_v(m, cx + c0 * r0, y0, cz + s0 * r0, nx, ny, nz, 0.0f, 0.0f, mat, part, cr, cg, cb, ao * 0.85f);
        uint32_t v1 = hm_push_v(m, cx + c1 * r0, y0, cz + s1 * r0, nx, ny, nz, 1.0f, 0.0f, mat, part, cr, cg, cb, ao * 0.85f);
        uint32_t v2 = hm_push_v(m, cx + c1 * r1, y1, cz + s1 * r1, nx, ny, nz, 1.0f, 1.0f, mat, part, cr, cg, cb, ao);
        uint32_t v3 = hm_push_v(m, cx + c0 * r1, y1, cz + s0 * r1, nx, ny, nz, 0.0f, 1.0f, mat, part, cr, cg, cb, ao);
        /* CCW outward in right-handed Y-up (angle increases +X -> +Z). */
        hm_push_tri(m, v0, v2, v1);
        hm_push_tri(m, v0, v3, v2);

        if (r1 > 0.005f) {
            uint32_t tc = hm_push_v(m, cx, y1, cz, 0.0f, 1.0f, 0.0f, 0.5f, 0.5f, mat, part, cr, cg, cb, ao);
            uint32_t t0 = hm_push_v(m, cx + c0 * r1, y1, cz + s0 * r1, 0.0f, 1.0f, 0.0f, 0.5f + 0.5f * c0, 0.5f + 0.5f * s0, mat, part, cr, cg, cb, ao);
            uint32_t t1 = hm_push_v(m, cx + c1 * r1, y1, cz + s1 * r1, 0.0f, 1.0f, 0.0f, 0.5f + 0.5f * c1, 0.5f + 0.5f * s1, mat, part, cr, cg, cb, ao);
            hm_push_tri(m, tc, t1, t0);
        }
    }
}

static void hm_add_crystal(HpMesh *m, float cx, float cy, float cz,
                           float r, float h_lo, float h_hi, uint32_t sides, uint32_t part) {
    hm_add_frustum(m, cx, cz, cy - h_lo, cy, 0.01f, r, sides, 0.0f, 3u, part, 240u, 90u, 30u, 0.95f);
    hm_add_frustum(m, cx, cz, cy, cy + h_hi, r, 0.01f, sides, 0.0f, 3u, part, 255u, 140u, 45u, 1.0f);
}

static void hp_build_fallback(uint32_t kind, HpMesh *m) {
    hm_init(m);
    if (kind == HERO_PROP_LEYLINE_SHRINE) {
        /* Stepped octagonal ashlar plinth (skirt to -0.8 m) */
        hm_add_frustum(m, 0.0f, 0.0f, -0.8f, 0.35f, 3.30f, 3.05f, 8u, 0.0f, 0u, 0u, 168u, 158u, 140u, 0.72f);
        hm_add_frustum(m, 0.0f, 0.0f,  0.35f, 0.85f, 2.45f, 2.20f, 8u, 0.0f, 0u, 0u, 182u, 172u, 152u, 0.82f);
        hm_add_frustum(m, 0.0f, 0.0f,  0.85f, 1.45f, 1.35f, 1.05f, 8u, 0.0f, 1u, 0u, 206u, 160u,  78u, 0.88f);
        /* 4 tapered obelisk ribs + bronze caps */
        for (uint32_t i = 0u; i < 4u; i++) {
            float a = (float)i * 1.5707963f + 0.785398f;
            float rx = cosf(a) * 2.05f, rz = sinf(a) * 2.05f;
            hm_add_frustum(m, rx, rz, 0.75f, 6.80f, 0.48f, 0.20f, 4u, a, 0u, 0u, 174u, 164u, 146u, 0.85f);
            hm_add_frustum(m, rx, rz, 6.80f, 7.65f, 0.22f, 0.02f, 4u, a, 1u, 0u, 214u, 168u,  82u, 0.95f);
        }
        /* Floating bronze collar ring (part 1) + levitating crystal core (part 2) */
        hm_add_frustum(m, 0.0f, 0.0f, 4.55f, 4.85f, 1.45f, 1.45f, 12u, 0.0f, 1u, 1u, 218u, 172u, 86u, 0.92f);
        hm_add_crystal(m, 0.0f, 4.90f, 0.0f, 0.78f, 1.75f, 3.80f, 6u, 2u);
    } else if (kind == HERO_PROP_LORE_MONOLITH) {
        hm_add_frustum(m, 0.0f, 0.0f, -0.4f, 0.35f, 0.78f, 0.64f, 6u, 0.0f, 0u, 0u, 156u, 148u, 134u, 0.75f);
        hm_add_frustum(m, 0.0f, 0.0f,  0.35f, 2.75f, 0.50f, 0.36f, 4u, 0.785398f, 4u, 0u, 72u, 64u, 60u, 0.86f);
        hm_add_frustum(m, 0.0f, 0.0f,  2.75f, 3.00f, 0.40f, 0.18f, 4u, 0.785398f, 1u, 0u, 212u, 166u, 80u, 0.92f);
        hm_add_crystal(m, 0.0f, 3.35f, 0.0f, 0.22f, 0.28f, 0.35f, 4u, 1u);
    } else {
        /* HERO_PROP_RESONANCE_PYLON */
        hm_add_frustum(m, 0.0f, 0.0f, -0.35f, 0.42f, 0.62f, 0.46f, 6u, 0.0f, 0u, 0u, 154u, 146u, 132u, 0.76f);
        for (uint32_t i = 0u; i < 3u; i++) {
            float a = (float)i * 2.0943951f;
            hm_add_frustum(m, cosf(a) * 0.36f, sinf(a) * 0.36f, 0.38f, 2.05f, 0.11f, 0.04f, 4u, a, 1u, 0u, 210u, 160u, 74u, 0.90f);
        }
        hm_add_crystal(m, 0.0f, 1.65f, 0.0f, 0.26f, 0.85f, 1.15f, 6u, 1u);
    }
    hm_compute_tangents(m);
}

/* ============================================================================
 * Public Bank API
 * ============================================================================ */

static void hp_copy_tinted(WorldVertV5 *dst, const HpMesh *src, float purify_t) {
    memcpy(dst, src->verts, (size_t)src->vcount * sizeof(WorldVertV5));
    for (uint32_t i = 0u; i < src->vcount; i++) {
        uint32_t fl = (dst[i].meta >> 24u) & 0xFFu;
        if ((fl & HERO_PROP_FLAG_GLOW) != 0u) {
            float ao = (float)((dst[i].color_rgba8 >> 24u) & 0xFFu) / 255.0f;
            dst[i].color_rgba8 = hero_prop_glow_rgba8(purify_t, dst[i].uv_scale, ao);
        }
    }
}

bool hero_props_load(id<MTLDevice> dev, const char *props_dir_or_null, HeroPropBank *out) {
    if (!dev || !out) return false;
    hero_props_release(out);

    static NSString *const kNames[HERO_PROP_COUNT] = {
        @"leyline_shrine.pjson",
        @"lore_monolith.pjson",
        @"resonance_pylon.pjson",
    };

    @autoreleasepool {
        HpMesh meshes[HERO_PROP_COUNT];
        bool fromFile[HERO_PROP_COUNT] = { false, false, false };
        uint32_t totalV = 0u;
        uint32_t totalI = 0u;

        for (uint32_t k = 0u; k < HERO_PROP_COUNT; k++) {
            NSString *path = hp_find_pjson(props_dir_or_null, kNames[k]);
            if (path && hp_load_pjson(path, &meshes[k])) {
                fromFile[k] = true;
            } else {
                fprintf(stderr, "bow: [prop_loader] %s unavailable; using procedural fallback\n",
                        kNames[k].UTF8String);
                hp_build_fallback(k, &meshes[k]);
                fromFile[k] = false;
            }
            /* 3 vertex copies per prop: mutable slices[k], corrupted[k], purified[k].
             * All 3 share the SAME slice-local index range (saves IB memory). */
            totalV += meshes[k].vcount * 3u;
            totalI += meshes[k].icount;
        }

        size_t vbBytes = (size_t)totalV * sizeof(WorldVertV5);
        size_t ibBytes = (size_t)totalI * sizeof(uint32_t);
        id<MTLBuffer> vb = [dev newBufferWithLength:vbBytes options:MTLResourceStorageModeShared];
        id<MTLBuffer> ib = [dev newBufferWithLength:ibBytes options:MTLResourceStorageModeShared];
        if (!vb || !ib) {
            for (uint32_t k = 0u; k < HERO_PROP_COUNT; k++) hm_free(&meshes[k]);
            return false;
        }
        vb.label = @"bow.hero_props.vb";
        ib.label = @"bow.hero_props.ib";

        WorldVertV5 *vdst = (WorldVertV5 *)vb.contents;
        uint32_t    *idst = (uint32_t *)ib.contents;
        uint32_t vcur = 0u, icur = 0u;

        for (uint32_t k = 0u; k < HERO_PROP_COUNT; k++) {
            const HpMesh *m = &meshes[k];
            memcpy(idst + icur, m->idx, (size_t)m->icount * sizeof(uint32_t));

            hp_copy_tinted(vdst + vcur, m, 0.0f);
            out->slices[k] = (WorldMeshSliceV5){ icur, m->icount, vcur, m->vcount };
            vcur += m->vcount;

            hp_copy_tinted(vdst + vcur, m, 0.0f);
            out->corrupted[k] = (WorldMeshSliceV5){ icur, m->icount, vcur, m->vcount };
            vcur += m->vcount;

            hp_copy_tinted(vdst + vcur, m, 1.0f);
            out->purified[k] = (WorldMeshSliceV5){ icur, m->icount, vcur, m->vcount };
            vcur += m->vcount;

            icur += m->icount;
            memcpy(out->boundsMin[k], m->bmin, sizeof(m->bmin));
            memcpy(out->boundsMax[k], m->bmax, sizeof(m->bmax));
            out->glowVertCount[k] = m->glowCount;
            out->fromFile[k] = fromFile[k];
            hm_free(&meshes[k]);
        }

        out->vb = vb;
        out->ib = ib;
        out->totalVertices = totalV;
        out->totalIndices  = totalI;
        out->totalBytes    = (uint32_t)(vbBytes + ibBytes);
        return true;
    }
}

void hero_prop_remap_glow(HeroPropBank *bank, uint32_t kind, float purify_t, float intensity) {
    if (!bank || !bank->vb || kind >= HERO_PROP_COUNT) return;
    WorldMeshSliceV5 s = bank->slices[kind];
    if (s.vertexCount == 0u) return;
    float gain = isfinite(intensity) ? hp_clampf(intensity, 0.0f, 2.0f) : 1.0f;
    WorldVertV5 *verts = (WorldVertV5 *)bank->vb.contents + s.baseVertex;
    for (uint32_t i = 0u; i < s.vertexCount; i++) {
        uint32_t fl = (verts[i].meta >> 24u) & 0xFFu;
        if ((fl & HERO_PROP_FLAG_GLOW) != 0u) {
            float ao = (float)((verts[i].color_rgba8 >> 24u) & 0xFFu) / 255.0f;
            verts[i].color_rgba8 = hero_prop_glow_rgba8(purify_t, verts[i].uv_scale * gain, ao);
        }
    }
}

WorldMeshSliceV5 hero_prop_slice_for_purity(const HeroPropBank *bank, uint32_t kind, float purify_t) {
    if (!bank || kind >= HERO_PROP_COUNT) return (WorldMeshSliceV5){ 0u, 0u, 0u, 0u };
    return (purify_t >= 0.5f) ? bank->purified[kind] : bank->corrupted[kind];
}

void hero_props_encode_slice(id<MTLRenderCommandEncoder> enc,
                             const HeroPropBank *bank,
                             WorldMeshSliceV5 slice,
                             uint32_t vbIndex,
                             uint32_t instanceCount,
                             uint32_t baseInstance) {
    if (!enc || !bank || !bank->vb || !bank->ib) return;
    if (slice.indexCount == 0u || instanceCount == 0u) return;
    [enc setVertexBuffer:bank->vb offset:0 atIndex:vbIndex];
    [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                    indexCount:(NSUInteger)slice.indexCount
                     indexType:MTLIndexTypeUInt32
                   indexBuffer:bank->ib
             indexBufferOffset:(NSUInteger)slice.indexOffset * sizeof(uint32_t)
                 instanceCount:(NSUInteger)instanceCount
                    baseVertex:(NSInteger)slice.baseVertex
                  baseInstance:(NSUInteger)baseInstance];
}

void hero_props_release(HeroPropBank *bank) {
    if (!bank) return;
    bank->vb = nil;
    bank->ib = nil;
    memset(bank->slices, 0, sizeof(bank->slices));
    memset(bank->corrupted, 0, sizeof(bank->corrupted));
    memset(bank->purified, 0, sizeof(bank->purified));
    memset(bank->boundsMin, 0, sizeof(bank->boundsMin));
    memset(bank->boundsMax, 0, sizeof(bank->boundsMax));
    memset(bank->glowVertCount, 0, sizeof(bank->glowVertCount));
    memset(bank->fromFile, 0, sizeof(bank->fromFile));
    bank->totalVertices = 0u;
    bank->totalIndices  = 0u;
    bank->totalBytes    = 0u;
}