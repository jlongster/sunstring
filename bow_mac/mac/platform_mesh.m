#if !__has_feature(objc_arc)
#error "bow_mac/mac/platform_mesh.m requires ARC: compile with -fobjc-arc"
#endif

#include "platform_mesh.h"
#include <math.h>
#include <stdlib.h>
#include <string.h>

#define PM_TAU 6.28318530717958647692f

typedef struct { float x, y, z; } PmV3;

static inline PmV3 pm_v3(float x, float y, float z) { return (PmV3){x, y, z}; }
static inline PmV3 pm_sub(PmV3 a, PmV3 b) { return pm_v3(a.x - b.x, a.y - b.y, a.z - b.z); }
static inline PmV3 pm_cross(PmV3 a, PmV3 b) {
    return pm_v3(a.y * b.z - a.z * b.y,
                 a.z * b.x - a.x * b.z,
                 a.x * b.y - a.y * b.x);
}
static inline PmV3 pm_norm(PmV3 a) {
    float l2 = a.x * a.x + a.y * a.y + a.z * a.z;
    if (l2 <= 1e-12f) return pm_v3(0.0f, 1.0f, 0.0f);
    float inv = 1.0f / sqrtf(l2);
    return pm_v3(a.x * inv, a.y * inv, a.z * inv);
}
static inline float pm_clampf(float x, float lo, float hi) {
    return x < lo ? lo : (x > hi ? hi : x);
}

typedef struct {
    PlatVert *v;
    uint32_t  vlen, vcap;
    uint32_t *idx;
    uint32_t  ilen, icap;
    bool      oom;
} PmBuf;

static void pm_free(PmBuf *b) {
    free(b->v);
    free(b->idx);
    b->v = NULL;
    b->idx = NULL;
    b->vlen = b->vcap = b->ilen = b->icap = 0u;
}

static bool pm_reserve_v(PmBuf *b, uint32_t add) {
    if (b->oom) return false;
    if (b->vlen + add <= b->vcap) return true;
    uint32_t nc = b->vcap ? b->vcap : 512u;
    while (nc < b->vlen + add) nc *= 2u;
    PlatVert *nv = (PlatVert *)realloc(b->v, sizeof(PlatVert) * (size_t)nc);
    if (!nv) { b->oom = true; return false; }
    b->v = nv;
    b->vcap = nc;
    return true;
}

static bool pm_reserve_i(PmBuf *b, uint32_t add) {
    if (b->oom) return false;
    if (b->ilen + add <= b->icap) return true;
    uint32_t nc = b->icap ? b->icap : 1024u;
    while (nc < b->ilen + add) nc *= 2u;
    uint32_t *ni = (uint32_t *)realloc(b->idx, sizeof(uint32_t) * (size_t)nc);
    if (!ni) { b->oom = true; return false; }
    b->idx = ni;
    b->icap = nc;
    return true;
}

static uint32_t pm_push_v(PmBuf *b, PmV3 p, PmV3 n, float ao, uint32_t mat) {
    uint32_t id = b->vlen++;
    b->v[id] = (PlatVert){ p.x, p.y, p.z, ao, n.x, n.y, n.z, mat };
    return id;
}

/* Emits a flat-shaded CCW triangle (a, b, c). */
static void pm_tri(PmBuf *m, PmV3 a, PmV3 b, PmV3 c,
                   float aoa, float aob, float aoc, uint32_t mat) {
    if (!pm_reserve_v(m, 3u) || !pm_reserve_i(m, 3u)) return;
    PmV3 n = pm_norm(pm_cross(pm_sub(b, a), pm_sub(c, a)));
    uint32_t i0 = pm_push_v(m, a, n, aoa, mat);
    uint32_t i1 = pm_push_v(m, b, n, aob, mat);
    uint32_t i2 = pm_push_v(m, c, n, aoc, mat);
    m->idx[m->ilen++] = i0;
    m->idx[m->ilen++] = i1;
    m->idx[m->ilen++] = i2;
}

/* Emits a flat-shaded CCW quad (a, b, c, d) using 4 vertices and 6 indices. */
static void pm_quad(PmBuf *m, PmV3 a, PmV3 b, PmV3 c, PmV3 d,
                    float aoa, float aob, float aoc, float aod, uint32_t mat) {
    if (!pm_reserve_v(m, 4u) || !pm_reserve_i(m, 6u)) return;
    PmV3 n = pm_norm(pm_cross(pm_sub(b, a), pm_sub(c, a)));
    uint32_t i0 = pm_push_v(m, a, n, aoa, mat);
    uint32_t i1 = pm_push_v(m, b, n, aob, mat);
    uint32_t i2 = pm_push_v(m, c, n, aoc, mat);
    uint32_t i3 = pm_push_v(m, d, n, aod, mat);
    m->idx[m->ilen++] = i0; m->idx[m->ilen++] = i1; m->idx[m->ilen++] = i2;
    m->idx[m->ilen++] = i0; m->idx[m->ilen++] = i2; m->idx[m->ilen++] = i3;
}

/*
 * Axis-aligned tapered box from y0 to y1 (CCW outward, matching host_mac.m).
 * Supports distinct side/top/bottom materials and bottom/top baked AO.
 */
static void pm_box(PmBuf *m,
                   float cx, float cz, float y0, float y1,
                   float bx, float bz, float tx, float tz,
                   uint32_t mat_side, uint32_t mat_top, uint32_t mat_bot,
                   float ao_bot, float ao_top, float ao_cap_top,
                   bool cap_bot, bool cap_top) {
    if (y1 <= y0 + 1e-4f) return;
    PmV3 p[8] = {
        pm_v3(cx - bx, y0, cz - bz), pm_v3(cx + bx, y0, cz - bz),
        pm_v3(cx + bx, y0, cz + bz), pm_v3(cx - bx, y0, cz + bz),
        pm_v3(cx - tx, y1, cz - tz), pm_v3(cx + tx, y1, cz - tz),
        pm_v3(cx + tx, y1, cz + tz), pm_v3(cx - tx, y1, cz + tz),
    };
    pm_quad(m, p[3], p[2], p[6], p[7], ao_bot, ao_bot, ao_top, ao_top, mat_side); /* +Z */
    pm_quad(m, p[1], p[0], p[4], p[5], ao_bot, ao_bot, ao_top, ao_top, mat_side); /* -Z */
    pm_quad(m, p[2], p[1], p[5], p[6], ao_bot, ao_bot, ao_top, ao_top, mat_side); /* +X */
    pm_quad(m, p[0], p[3], p[7], p[4], ao_bot, ao_bot, ao_top, ao_top, mat_side); /* -X */
    if (cap_top) {
        pm_quad(m, p[7], p[6], p[5], p[4], ao_cap_top, ao_cap_top, ao_cap_top, ao_cap_top, mat_top); /* +Y */
    }
    if (cap_bot) {
        pm_quad(m, p[0], p[1], p[2], p[3], ao_bot * 0.85f, ao_bot * 0.85f, ao_bot * 0.85f, ao_bot * 0.85f, mat_bot); /* -Y */
    }
}

/*
 * Flat-faceted vertical frustum (N-gon) centered at (cx, cz), CCW outward.
 * As angle increases in (cos a, sin a), points sweep +X -> +Z, so:
 *   side: (b0, t0, t1, b1)  -> outward
 *   top : (c,  t1, t0)      -> +Y
 *   bot : (c,  b0, b1)      -> -Y
 */
static void pm_frustum(PmBuf *m,
                       float cx, float cz, float y0, float r0, float y1, float r1,
                       uint32_t segs, float phase,
                       uint32_t mat_side, uint32_t mat_top,
                       float ao_bot, float ao_top,
                       bool cap_bot, bool cap_top) {
    if (y1 <= y0 + 1e-4f || segs < 3u) return;
    float step = PM_TAU / (float)segs;
    PmV3 cb = pm_v3(cx, y0, cz);
    PmV3 ct = pm_v3(cx, y1, cz);
    for (uint32_t i = 0u; i < segs; ++i) {
        float a0 = phase + (float)i * step;
        float a1 = phase + (float)(i + 1u) * step;
        float c0 = cosf(a0), s0 = sinf(a0);
        float c1 = cosf(a1), s1 = sinf(a1);
        PmV3 b0 = pm_v3(cx + c0 * r0, y0, cz + s0 * r0);
        PmV3 b1 = pm_v3(cx + c1 * r0, y0, cz + s1 * r0);
        PmV3 t0 = pm_v3(cx + c0 * r1, y1, cz + s0 * r1);
        PmV3 t1 = pm_v3(cx + c1 * r1, y1, cz + s1 * r1);
        if (r1 > 1e-4f) {
            pm_quad(m, b0, t0, t1, b1, ao_bot, ao_top, ao_top, ao_bot, mat_side);
        } else {
            pm_tri(m, b0, ct, b1, ao_bot, ao_top, ao_bot, mat_side);
        }
        if (cap_top && r1 > 1e-4f) {
            pm_tri(m, ct, t1, t0, ao_top, ao_top, ao_top, mat_top);
        }
        if (cap_bot && r0 > 1e-4f) {
            pm_tri(m, cb, b0, b1, ao_bot, ao_bot, ao_bot, mat_side);
        }
    }
}

/* Flat +Y-facing concentric annulus (or disc when r_in <= 0) at exact height y. */
static void pm_ring_top(PmBuf *m,
                        float cx, float cz, float y, float r_in, float r_out,
                        uint32_t segs, float phase, uint32_t mat, float ao) {
    if (r_out <= r_in + 1e-4f || segs < 3u) return;
    float step = PM_TAU / (float)segs;
    PmV3 c = pm_v3(cx, y, cz);
    for (uint32_t i = 0u; i < segs; ++i) {
        float a0 = phase + (float)i * step;
        float a1 = phase + (float)(i + 1u) * step;
        float c0 = cosf(a0), s0 = sinf(a0);
        float c1 = cosf(a1), s1 = sinf(a1);
        PmV3 o0 = pm_v3(cx + c0 * r_out, y, cz + s0 * r_out);
        PmV3 o1 = pm_v3(cx + c1 * r_out, y, cz + s1 * r_out);
        if (r_in <= 1e-4f) {
            pm_tri(m, c, o1, o0, ao, ao, ao, mat);
        } else {
            PmV3 i0 = pm_v3(cx + c0 * r_in, y, cz + s0 * r_in);
            PmV3 i1 = pm_v3(cx + c1 * r_in, y, cz + s1 * r_in);
            pm_quad(m, i0, i1, o1, o0, ao, ao, ao, ao, mat);
        }
    }
}

static void pm_build_brazier(PmBuf *m, float cx, float cz, float y0, float scale) {
    const uint32_t segs = 8u;
    const float ph = PM_TAU / 16.0f;
    /* Dark-iron/stone pedestal foot */
    pm_frustum(m, cx, cz, y0, 0.24f * scale, y0 + 0.10f * scale, 0.16f * scale,
               segs, ph, PLAT_MAT_TRIM, PLAT_MAT_TRIM, 0.65f, 0.78f, false, false);
    /* Flared fire bowl */
    pm_frustum(m, cx, cz, y0 + 0.10f * scale, 0.16f * scale, y0 + 0.34f * scale, 0.42f * scale,
               segs, ph, PLAT_MAT_TRIM, PLAT_MAT_TRIM, 0.72f, 0.94f, false, false);
    /* Thickened bowl lip + outer rim annulus */
    pm_frustum(m, cx, cz, y0 + 0.34f * scale, 0.44f * scale, y0 + 0.40f * scale, 0.42f * scale,
               segs, ph, PLAT_MAT_TRIM, PLAT_MAT_TRIM, 0.88f, 0.96f, true, false);
    pm_ring_top(m, cx, cz, y0 + 0.40f * scale, 0.34f * scale, 0.42f * scale,
                segs, ph, PLAT_MAT_TRIM, 0.95f);
    /* Glowing warm amber ember mound (two-tier faceted dome) */
    pm_frustum(m, cx, cz, y0 + 0.38f * scale, 0.35f * scale, y0 + 0.50f * scale, 0.22f * scale,
               segs, ph, PLAT_MAT_EMBER, PLAT_MAT_EMBER, 0.78f, 1.0f, false, false);
    pm_frustum(m, cx, cz, y0 + 0.50f * scale, 0.22f * scale, y0 + 0.60f * scale, 0.0f,
               segs, ph, PLAT_MAT_EMBER, PLAT_MAT_EMBER, 0.95f, 1.0f, false, false);
    /* 4 small dark-iron corner rim prongs */
    for (uint32_t k = 0u; k < 4u; ++k) {
        float a = (float)k * (PM_TAU * 0.25f) + PM_TAU * 0.125f;
        float px = cx + cosf(a) * 0.39f * scale;
        float pz = cz + sinf(a) * 0.39f * scale;
        pm_box(m, px, pz, y0 + 0.38f * scale, y0 + 0.52f * scale,
               0.045f * scale, 0.045f * scale, 0.025f * scale, 0.025f * scale,
               PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
               0.80f, 0.95f, 0.95f, false, true);
    }
}

static void pm_build_tower(PmBuf *m, const BowPlatform *p) {
    const float cx = p->cx, cz = p->cz, top_y = p->top_y;
    const float hx = fmaxf(p->hx, 0.9f), hz = fmaxf(p->hz, 0.9f);
    const float y0 = fminf(p->base_y, top_y - 1.0f) - 0.35f;
    const float deck_bot = top_y - 0.55f;
    const float shaft_h = fmaxf(deck_bot - y0, 0.45f);

    /* 1. Grounded dark-stone plinth skirt */
    const float plinth_h = fminf(0.85f, shaft_h * 0.30f);
    pm_box(m, cx, cz, y0, y0 + plinth_h,
           hx * 1.07f, hz * 1.07f, hx * 1.01f, hz * 1.01f,
           PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
           0.52f, 0.76f, 0.80f, false, true);

    /* 2. Slightly battered/tapered stone masonry bastion shaft */
    const float sb_x = hx * 0.99f, sb_z = hz * 0.99f;
    const float st_x = hx * 0.86f, st_z = hz * 0.86f;
    pm_box(m, cx, cz, y0 + plinth_h * 0.85f, deck_bot,
           sb_x, sb_z, st_x, st_z,
           PLAT_MAT_LIMESTONE, PLAT_MAT_LIMESTONE, PLAT_MAT_LIMESTONE,
           0.60f, 0.90f, 0.90f, false, false);

    /* Subtle carved horizontal belt course on taller towers */
    if (shaft_h > 2.6f) {
        float by = y0 + shaft_h * 0.58f;
        float t = 0.58f;
        float mx = sb_x + (st_x - sb_x) * t + 0.11f;
        float mz = sb_z + (st_z - sb_z) * t + 0.11f;
        pm_box(m, cx, cz, by - 0.12f, by + 0.12f,
               mx, mz, mx * 0.99f, mz * 0.99f,
               PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
               0.68f, 0.88f, 0.90f, true, true);
    }

    /* 3. Four sturdy battered corner buttress piers */
    const float bw_b = pm_clampf(fminf(hx, hz) * 0.22f, 0.36f, 0.78f);
    const float bw_t = bw_b * 0.68f;
    const float cap_y = deck_bot - fminf(0.28f, shaft_h * 0.18f);
    for (int sx = -1; sx <= 1; sx += 2) {
        for (int sz = -1; sz <= 1; sz += 2) {
            float px = cx + (float)sx * (hx * 0.88f);
            float pz = cz + (float)sz * (hz * 0.88f);
            pm_box(m, px, pz, y0, cap_y,
                   bw_b, bw_b, bw_t, bw_t,
                   PLAT_MAT_LIMESTONE, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                   0.55f, 0.88f, 0.88f, false, false);
            pm_box(m, px, pz, cap_y, deck_bot,
                   bw_t * 1.08f, bw_t * 1.08f, bw_t * 0.78f, bw_t * 0.78f,
                   PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                   0.68f, 0.82f, 0.85f, true, false);
        }
    }

    /* 4. Overhanging beveled carved cornice & slab deck (exact walkable top = top_y) */
    const float ov = 0.24f;
    /* Lower corbel flare */
    pm_box(m, cx, cz, deck_bot, top_y - 0.30f,
           st_x * 0.98f, st_z * 0.98f, hx + ov, hz + ov,
           PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
           0.50f, 0.82f, 0.82f, true, false);
    /* Main cornice fascia */
    pm_box(m, cx, cz, top_y - 0.30f, top_y - 0.09f,
           hx + ov, hz + ov, hx + ov, hz + ov,
           PLAT_MAT_LIMESTONE, PLAT_MAT_LIMESTONE, PLAT_MAT_TRIM,
           0.84f, 0.96f, 0.96f, false, false);
    /* Upper beveled lip -> exact top_y mossy flagstone deck */
    pm_box(m, cx, cz, top_y - 0.09f, top_y,
           hx + ov, hz + ov, hx, hz,
           PLAT_MAT_TRIM, PLAT_MAT_DECK, PLAT_MAT_TRIM,
           0.90f, 0.98f, 0.96f, false, true);

    /* 5. Four low corner merlons/pillars (~0.65 m tall; wide edges stay open!) */
    const float mw = pm_clampf(fminf(hx, hz) * 0.14f, 0.28f, 0.48f);
    const float m_off_x = fmaxf(hx - mw - 0.04f, 0.2f);
    const float m_off_z = fmaxf(hz - mw - 0.04f, 0.2f);
    const bool has_braziers = (p->flags & PLAT_FLAG_HAS_BRAZIERS) != 0u;
    const float br_scale = pm_clampf(mw / 0.38f, 0.80f, 1.15f);

    for (int sx = -1; sx <= 1; sx += 2) {
        for (int sz = -1; sz <= 1; sz += 2) {
            float mx = cx + (float)sx * m_off_x;
            float mz = cz + (float)sz * m_off_z;
            /* Pillar base collar */
            pm_box(m, mx, mz, top_y, top_y + 0.10f,
                   mw * 1.08f, mw * 1.08f, mw * 0.98f, mw * 0.98f,
                   PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                   0.68f, 0.86f, 0.88f, false, false);
            /* Pillar shaft */
            pm_box(m, mx, mz, top_y + 0.10f, top_y + 0.52f,
                   mw * 0.96f, mw * 0.96f, mw * 0.92f, mw * 0.92f,
                   PLAT_MAT_LIMESTONE, PLAT_MAT_LIMESTONE, PLAT_MAT_LIMESTONE,
                   0.80f, 0.94f, 0.94f, false, false);
            /* Beveled capstone reaching top_y + 0.65 m */
            pm_box(m, mx, mz, top_y + 0.52f, top_y + 0.65f,
                   mw * 1.12f, mw * 1.12f, mw * 0.94f, mw * 0.94f,
                   PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                   0.78f, 0.98f, 0.98f, true, true);
            if (has_braziers) {
                pm_build_brazier(m, mx, mz, top_y + 0.65f, br_scale);
            }
        }
    }
}

static void pm_build_step(PmBuf *m, const BowPlatform *p) {
    const float cx = p->cx, cz = p->cz, top_y = p->top_y;
    const float hx = fmaxf(p->hx, 0.5f), hz = fmaxf(p->hz, 0.5f);
    const float y0 = fminf(p->base_y, top_y - 0.50f) - 0.25f;
    const float cap_bot = top_y - 0.28f;

    /* Slightly battered weathered stone jump-block */
    pm_box(m, cx, cz, y0, cap_bot,
           hx * 1.04f, hz * 1.04f, hx * 0.92f, hz * 0.92f,
           PLAT_MAT_LIMESTONE, PLAT_MAT_LIMESTONE, PLAT_MAT_LIMESTONE,
           0.58f, 0.88f, 0.88f, false, false);
    /* Dark carved under-lip for crisp silhouette separation */
    pm_box(m, cx, cz, cap_bot, top_y - 0.17f,
           hx * 0.91f, hz * 0.91f, hx + 0.12f, hz + 0.12f,
           PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
           0.56f, 0.86f, 0.86f, true, false);
    /* Warm-ivory/gold-tinted readable edge fascia (ao = 1.0 cues subtle highlight in shader) */
    pm_box(m, cx, cz, top_y - 0.17f, top_y - 0.06f,
           hx + 0.12f, hz + 0.12f, hx + 0.12f, hz + 0.12f,
           PLAT_MAT_LIMESTONE, PLAT_MAT_LIMESTONE, PLAT_MAT_TRIM,
           1.0f, 1.0f, 1.0f, false, false);
    /* Beveled top cap -> exact walkable top_y mossy flagstone */
    pm_box(m, cx, cz, top_y - 0.06f, top_y,
           hx + 0.12f, hz + 0.12f, hx, hz,
           PLAT_MAT_LIMESTONE, PLAT_MAT_DECK, PLAT_MAT_TRIM,
           1.0f, 1.0f, 0.96f, false, true);
}

static void pm_build_bridge(PmBuf *m, const BowPlatform *p) {
    const float cx = p->cx, cz = p->cz, top_y = p->top_y;
    const float hx = fmaxf(p->hx, 0.6f), hz = fmaxf(p->hz, 0.6f);
    const float thick = pm_clampf(p->deck_thick, 0.32f, 2.0f);
    const float y_bot = top_y - thick;
    const float slab_bot = y_bot + fminf(0.16f, thick * 0.38f);
    const bool along_x = (hx >= hz);

    /* 1. Main elevated stone-and-timber sky-bridge deck (exact walkable top = top_y) */
    pm_box(m, cx, cz, slab_bot, top_y,
           hx, hz, hx, hz,
           PLAT_MAT_TRIM, PLAT_MAT_TIMBER, PLAT_MAT_TIMBER,
           0.68f, 0.94f, 0.95f, true, true);

    /* 2. Side curb beams + small end-post bollards (no pillars underneath!) */
    const float curb_w = pm_clampf((along_x ? hz : hx) * 0.12f, 0.10f, 0.20f);
    const float curb_h = 0.22f;
    for (int s = -1; s <= 1; s += 2) {
        if (along_x) {
            float kz = cz + (float)s * (hz - curb_w + 0.04f);
            pm_box(m, cx, kz, slab_bot - 0.04f, top_y + curb_h,
                   hx, curb_w, hx, curb_w * 0.88f,
                   PLAT_MAT_LIMESTONE, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                   0.70f, 0.96f, 0.96f, true, true);
            /* Longitudinal underside timber stringer */
            float sz = cz + (float)s * fmaxf(hz * 0.58f, 0.2f);
            pm_box(m, cx, sz, y_bot + 0.04f, slab_bot,
                   hx * 0.98f, 0.11f, hx * 0.98f, 0.11f,
                   PLAT_MAT_TIMBER, PLAT_MAT_TIMBER, PLAT_MAT_TIMBER,
                   0.55f, 0.72f, 0.72f, true, false);
            /* Low end bollards */
            for (int e = -1; e <= 1; e += 2) {
                float ex = cx + (float)e * fmaxf(hx - curb_w * 1.4f, 0.15f);
                pm_box(m, ex, kz, top_y + curb_h, top_y + 0.42f,
                       curb_w * 1.15f, curb_w * 1.15f, curb_w * 0.90f, curb_w * 0.90f,
                       PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                       0.80f, 0.96f, 0.98f, false, true);
            }
        } else {
            float kx = cx + (float)s * (hx - curb_w + 0.04f);
            pm_box(m, kx, cz, slab_bot - 0.04f, top_y + curb_h,
                   curb_w, hz, curb_w * 0.88f, hz,
                   PLAT_MAT_LIMESTONE, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                   0.70f, 0.96f, 0.96f, true, true);
            float sx = cx + (float)s * fmaxf(hx * 0.58f, 0.2f);
            pm_box(m, sx, cz, y_bot + 0.04f, slab_bot,
                   0.11f, hz * 0.98f, 0.11f, hz * 0.98f,
                   PLAT_MAT_TIMBER, PLAT_MAT_TIMBER, PLAT_MAT_TIMBER,
                   0.55f, 0.72f, 0.72f, true, false);
            for (int e = -1; e <= 1; e += 2) {
                float ez = cz + (float)e * fmaxf(hz - curb_w * 1.4f, 0.15f);
                pm_box(m, kx, ez, top_y + curb_h, top_y + 0.42f,
                       curb_w * 1.15f, curb_w * 1.15f, curb_w * 0.90f, curb_w * 0.90f,
                       PLAT_MAT_TRIM, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
                       0.80f, 0.96f, 0.98f, false, true);
            }
        }
    }

    /* 3. Subtle underside transverse stone ribs */
    const float span = (along_x ? hx : hz) * 2.0f;
    uint32_t ribs = (uint32_t)pm_clampf(floorf(span / 2.4f), 2.0f, 16.0f);
    for (uint32_t i = 0u; i <= ribs; ++i) {
        float t = ((float)i / (float)ribs) * 2.0f - 1.0f;
        float pos = t * ((along_x ? hx : hz) - 0.22f);
        if (along_x) {
            pm_box(m, cx + pos, cz, y_bot, slab_bot + 0.02f,
                   0.14f, hz * 0.96f, 0.18f, hz * 1.02f,
                   PLAT_MAT_LIMESTONE, PLAT_MAT_LIMESTONE, PLAT_MAT_TRIM,
                   0.52f, 0.72f, 0.72f, true, false);
        } else {
            pm_box(m, cx, cz + pos, y_bot, slab_bot + 0.02f,
                   hx * 0.96f, 0.14f, hx * 1.02f, 0.18f,
                   PLAT_MAT_LIMESTONE, PLAT_MAT_LIMESTONE, PLAT_MAT_TRIM,
                   0.52f, 0.72f, 0.72f, true, false);
        }
    }
}

static void pm_build_jumppad(PmBuf *m, const BowPlatform *p) {
    const float cx = p->cx, cz = p->cz, top_y = p->top_y;
    const float r = fmaxf(fmaxf(p->hx, p->hz), 0.9f);
    const float y0 = fminf(p->base_y, top_y - 0.32f) - 0.22f;
    const uint32_t segs = 16u;
    const float ph = PM_TAU / 32.0f;

    /* 1. Low carved 16-gon stone plinth */
    pm_frustum(m, cx, cz, y0, r * 1.12f, top_y - 0.18f, r * 1.04f,
               segs, ph, PLAT_MAT_LIMESTONE, PLAT_MAT_LIMESTONE,
               0.58f, 0.88f, false, false);
    /* Beveled dark-stone collar (open top — filled by non-overlapping inlaid rings!) */
    pm_frustum(m, cx, cz, top_y - 0.18f, r * 1.05f, top_y, r * 0.94f,
               segs, ph, PLAT_MAT_TRIM, PLAT_MAT_TRIM,
               0.76f, 0.96f, true, false);

    /* 2. Exact top_y inlaid concentric rune rings (zero z-fighting at any altitude).
     *    ao = 1.0 => electric cyan, ao = 0.65 => warm gold accent in platform_fs. */
    pm_ring_top(m, cx, cz, top_y, 0.00f,     r * 0.22f, segs, ph, PLAT_MAT_RUNE, 1.00f);
    pm_ring_top(m, cx, cz, top_y, r * 0.22f, r * 0.42f, segs, ph, PLAT_MAT_TRIM, 0.86f);
    pm_ring_top(m, cx, cz, top_y, r * 0.42f, r * 0.52f, segs, ph, PLAT_MAT_RUNE, 0.65f);
    pm_ring_top(m, cx, cz, top_y, r * 0.52f, r * 0.70f, segs, ph, PLAT_MAT_DECK, 0.90f);
    pm_ring_top(m, cx, cz, top_y, r * 0.70f, r * 0.83f, segs, ph, PLAT_MAT_RUNE, 1.00f);
    pm_ring_top(m, cx, cz, top_y, r * 0.83f, r * 0.94f, segs, ph, PLAT_MAT_TRIM, 0.94f);

    /* 3. Four low cardinal rune-capped bezel lugs for instant grazing-angle readability */
    const float lw = pm_clampf(r * 0.11f, 0.12f, 0.24f);
    for (uint32_t k = 0u; k < 4u; ++k) {
        float a = (float)k * (PM_TAU * 0.25f);
        float lx = cx + cosf(a) * (r * 0.92f);
        float lz = cz + sinf(a) * (r * 0.92f);
        pm_box(m, lx, lz, top_y - 0.04f, top_y + 0.13f,
               lw, lw, lw * 0.68f, lw * 0.68f,
               PLAT_MAT_TRIM, PLAT_MAT_RUNE, PLAT_MAT_TRIM,
               0.78f, 0.96f, 1.00f, false, true);
    }
}

bool platform_mesh_build(id<MTLDevice> dev,
                         const BowPlatform *plats,
                         uint32_t count,
                         PlatformMeshBank *out) {
    if (!dev || !out) return false;
    platform_mesh_release(out);
    if (count == 0u || !plats) return true;

    PmBuf buf = {0};
    for (uint32_t i = 0u; i < count; ++i) {
        const BowPlatform *p = &plats[i];
        switch (p->kind) {
            case PLAT_TOWER:   pm_build_tower(&buf, p);   break;
            case PLAT_STEP:    pm_build_step(&buf, p);    break;
            case PLAT_BRIDGE:  pm_build_bridge(&buf, p);  break;
            case PLAT_JUMPPAD: pm_build_jumppad(&buf, p); break;
            default:           pm_build_step(&buf, p);    break;
        }
        if (buf.oom) {
            pm_free(&buf);
            return false;
        }
    }

    if (buf.vlen == 0u || buf.ilen == 0u) {
        pm_free(&buf);
        return true;
    }

    id<MTLBuffer> vb = [dev newBufferWithBytes:buf.v
                                        length:sizeof(PlatVert) * (size_t)buf.vlen
                                       options:MTLResourceStorageModeShared];
    id<MTLBuffer> ib = [dev newBufferWithBytes:buf.idx
                                        length:sizeof(uint32_t) * (size_t)buf.ilen
                                       options:MTLResourceStorageModeShared];
    uint32_t vc = buf.vlen;
    uint32_t ic = buf.ilen;
    pm_free(&buf);

    if (!vb || !ib) return false;
    vb.label = @"bow.platforms.vb";
    ib.label = @"bow.platforms.ib";
    out->vb = vb;
    out->ib = ib;
    out->vertexCount = vc;
    out->indexCount = ic;
    return true;
}

void platform_mesh_release(PlatformMeshBank *bank) {
    if (!bank) return;
    bank->vb = nil;
    bank->ib = nil;
    bank->vertexCount = 0u;
    bank->indexCount = 0u;
}
