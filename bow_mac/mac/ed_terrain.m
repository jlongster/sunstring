/*
 * bow Wave 8 — Live 3D Terrain Sculpt, PBR Splat Paint & Scatter Brush
 */

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include "ed_terrain.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifndef ED_PI_F
#define ED_PI_F 3.14159265358979323846f
#endif

/* -------------------------------------------------------------------------- */
/* 1. Static Metadata & Scalar Math Helpers                                   */
/* -------------------------------------------------------------------------- */

static const EdSplatSwatchInfo kSwatches[ED_SPLAT_SWATCH_COUNT] = {
    { "Meadow Grass", "Grass", 0xFF5D8A3Eu, 0u },
    { "Dirt Path",    "Dirt",  0xFF8C6B4Au, 1u },
    { "Cliff Rock",   "Rock",  0xFF737882u, 2u },
    { "Moss",         "Moss",  0xFF3F6E3Au, 3u },
    { "Pond Sand",    "Sand",  0xFFC8B282u, 4u },
    { "Snow",         "Snow",  0xFFE6ECF2u, 5u },
};

static const char *const kSculptNames[ED_SCULPT_COUNT] = {
    "Raise", "Lower", "Smooth", "Flatten", "Noise", "Erode"
};

static const char *const kScatterNames[ED_SCAT_COUNT] = {
    "Pine", "Autumn Birch", "Boulder", "Standing Stone",
    "Target", "Lantern", "Wildflower"
};

static inline float clampf_ed(float v, float lo, float hi) {
    if (!isfinite(v)) return lo;
    return v < lo ? lo : (v > hi ? hi : v);
}

static inline float satf_ed(float v) {
    return clampf_ed(v, 0.0f, 1.0f);
}

static inline float lerpf_ed(float a, float b, float t) {
    return a + (b - a) * t;
}

static inline float smoothstepf_ed(float e0, float e1, float x) {
    float d = e1 - e0;
    if (fabsf(d) < 1e-6f) return x < e0 ? 0.0f : 1.0f;
    float u = satf_ed((x - e0) / d);
    return u * u * (3.0f - 2.0f * u);
}

static inline uint32_t xorshift32_ed(uint32_t *state) {
    uint32_t x = *state ? *state : 0x9E3779B9u;
    x ^= x << 13u;
    x ^= x >> 17u;
    x ^= x << 5u;
    *state = x;
    return x;
}

static inline float rand01_ed(uint32_t *state) {
    return (float)(xorshift32_ed(state) & 0x00FFFFFFu) * (1.0f / 16777216.0f);
}

static inline float hash2_ed(int32_t ix, int32_t iz) {
    uint32_t h = (uint32_t)ix * 374761393u + (uint32_t)iz * 668265263u + 1442695041u;
    h = (h ^ (h >> 13u)) * 1274126177u;
    h ^= h >> 16u;
    return (float)(h & 0x00FFFFFFu) * (1.0f / 16777216.0f);
}

static float vnoise2_ed(float x, float z) {
    float fx = floorf(x);
    float fz = floorf(z);
    int32_t ix = (int32_t)fx;
    int32_t iz = (int32_t)fz;
    float ux = x - fx;
    float uz = z - fz;
    ux = ux * ux * (3.0f - 2.0f * ux);
    uz = uz * uz * (3.0f - 2.0f * uz);
    float a = hash2_ed(ix,     iz);
    float b = hash2_ed(ix + 1, iz);
    float c = hash2_ed(ix,     iz + 1);
    float d = hash2_ed(ix + 1, iz + 1);
    return lerpf_ed(lerpf_ed(a, b, ux), lerpf_ed(c, d, ux), uz);
}

/* World-space 3-octave fBM in [-1, 1] (never boils during drag). */
static float fbm3_ed(float x, float z, float freq) {
    float sum = 0.0f;
    float amp = 0.55f;
    float norm = 0.0f;
    float f = freq;
    for (int i = 0; i < 3; ++i) {
        sum += (vnoise2_ed(x * f + (float)i * 19.3f, z * f - (float)i * 11.7f) * 2.0f - 1.0f) * amp;
        norm += amp;
        f *= 2.03f;
        amp *= 0.5f;
    }
    return norm > 0.0f ? clampf_ed(sum / norm, -1.0f, 1.0f) : 0.0f;
}

static inline float brush_falloff_w(float d, float r_in, float r_out) {
    if (d >= r_out) return 0.0f;
    if (d <= r_in)  return 1.0f;
    float u = satf_ed((d - r_in) / fmaxf(r_out - r_in, 1e-4f));
    return 1.0f - u * u * (3.0f - 2.0f * u);
}

static float landmark_weight(const EdDocument *doc, float x, float z, bool lock_landmarks) {
    if (!lock_landmarks) return 1.0f;
    float dx = x - ED_TERR_ARCH_X;
    float dz = z - ED_TERR_ARCH_Z;
    float w = smoothstepf_ed(ED_TERR_ARCH_LOCK_IN_M, ED_TERR_ARCH_LOCK_OUT_M,
                             sqrtf(dx * dx + dz * dz));
    if (w <= 0.0f) return 0.0f;
    if (doc) {
        uint32_t pn = doc->platform_count;
        if (pn > BOW_MAX_PLATFORMS) pn = BOW_MAX_PLATFORMS;
        for (uint32_t i = 0; i < pn; ++i) {
            const BowPlatform *p = &doc->platforms[i];
            float ox = fabsf(x - p->cx) - (p->hx + 0.5f);
            float oz = fabsf(z - p->cz) - (p->hz + 0.5f);
            float od = fmaxf(ox, oz);
            if (od <= 0.0f) return 0.0f;
            if (od < 2.0f) {
                w *= smoothstepf_ed(0.0f, 2.0f, od);
            }
        }
    }
    return w;
}

static bool rect_overlaps_pond(EdTerrRect r) {
    if (ed_terr_rect_is_empty(r)) return false;
    float wx0 = -ED_TERR_HALF_M + (float)r.x0 * ED_TERR_STEP_M;
    float wx1 = -ED_TERR_HALF_M + (float)r.x1 * ED_TERR_STEP_M;
    float wz0 = -ED_TERR_HALF_M + (float)r.z0 * ED_TERR_STEP_M;
    float wz1 = -ED_TERR_HALF_M + (float)r.z1 * ED_TERR_STEP_M;
    return !(wx1 < ED_TERR_POND_X0 || wx0 > ED_TERR_POND_X1 ||
             wz1 < ED_TERR_POND_Z0 || wz0 > ED_TERR_POND_Z1);
}

static void write_err(char *err, size_t cap, const char *msg) {
    if (err && cap > 0u) {
        snprintf(err, cap, "%s", msg ? msg : "error");
    }
}

/* -------------------------------------------------------------------------- */
/* 2. Defaults, Metadata & Lifecycle                                          */
/* -------------------------------------------------------------------------- */

void ed_terrain_default_params(EdBrushParams *out) {
    if (!out) return;
    memset(out, 0, sizeof(*out));
    out->tool           = ED_BRUSH_SCULPT;
    out->sculpt_mode    = ED_SCULPT_RAISE;
    out->swatch         = ED_SWATCH_DIRT;
    out->scatter_kind   = ED_SCAT_PINE;
    out->radius_m       = 10.0f;
    out->strength       = 0.55f;
    out->falloff        = 0.55f;
    out->target_y       = 2.0f;
    out->noise_freq     = 0.11f;
    out->talus_deg      = 36.0f;
    out->contour_step_m = 2.0f;
    out->show_contours  = true;
    out->lock_landmarks = true;
    out->erase_mode     = false;
    out->erase_all_kinds= false;
    out->grass_kill     = false;
    out->lock_target_y  = false;
    out->reseat_props   = true;

    out->presets[ED_SCAT_PINE] = (EdScatterPreset){
        .kind = ED_SCAT_PINE, .uses_prop_pool = true, .prop_kind = PROP_PINE,
        .scale_min = 0.75f, .scale_max = 1.45f, .min_spacing = 4.2f, .sink_m = 0.15f,
        .slope_min_deg = 0.0f, .slope_max_deg = 32.0f, .y_min = 0.15f, .y_max = 48.0f,
        .density = 3.0f, .align_normal = 0.0f, .base_radius = 1.1f
    };
    out->presets[ED_SCAT_BIRCH] = (EdScatterPreset){
        .kind = ED_SCAT_BIRCH, .uses_prop_pool = true, .prop_kind = PROP_AUTUMN,
        .scale_min = 0.70f, .scale_max = 1.35f, .min_spacing = 3.8f, .sink_m = 0.12f,
        .slope_min_deg = 0.0f, .slope_max_deg = 28.0f, .y_min = 0.15f, .y_max = 40.0f,
        .density = 3.0f, .align_normal = 0.05f, .base_radius = 0.95f
    };
    out->presets[ED_SCAT_BOULDER] = (EdScatterPreset){
        .kind = ED_SCAT_BOULDER, .uses_prop_pool = true, .prop_kind = PROP_BOULDER,
        .scale_min = 0.50f, .scale_max = 2.20f, .min_spacing = 2.5f, .sink_m = 0.24f,
        .slope_min_deg = 0.0f, .slope_max_deg = 55.0f, .y_min = -4.0f, .y_max = 75.0f,
        .density = 3.5f, .align_normal = 0.35f, .base_radius = 1.25f
    };
    out->presets[ED_SCAT_STONE] = (EdScatterPreset){
        .kind = ED_SCAT_STONE, .uses_prop_pool = true, .prop_kind = PROP_STONE,
        .scale_min = 0.80f, .scale_max = 1.40f, .min_spacing = 4.5f, .sink_m = 0.20f,
        .slope_min_deg = 0.0f, .slope_max_deg = 25.0f, .y_min = 0.0f, .y_max = 60.0f,
        .density = 2.0f, .align_normal = 0.0f, .base_radius = 0.85f
    };
    out->presets[ED_SCAT_TARGET] = (EdScatterPreset){
        .kind = ED_SCAT_TARGET, .uses_prop_pool = true, .prop_kind = PROP_TARGET,
        .scale_min = 0.95f, .scale_max = 1.05f, .min_spacing = 6.0f, .sink_m = 0.02f,
        .slope_min_deg = 0.0f, .slope_max_deg = 16.0f, .y_min = 0.1f, .y_max = 50.0f,
        .density = 1.5f, .align_normal = 0.0f, .base_radius = 0.80f
    };
    out->presets[ED_SCAT_LANTERN] = (EdScatterPreset){
        .kind = ED_SCAT_LANTERN, .uses_prop_pool = false, .prop_kind = 0u,
        .scale_min = 0.90f, .scale_max = 1.15f, .min_spacing = 5.0f, .sink_m = 0.05f,
        .slope_min_deg = 0.0f, .slope_max_deg = 18.0f, .y_min = 0.1f, .y_max = 55.0f,
        .density = 2.0f, .align_normal = 0.0f, .base_radius = 0.45f
    };
    out->presets[ED_SCAT_WILDFLOWER] = (EdScatterPreset){
        .kind = ED_SCAT_WILDFLOWER, .uses_prop_pool = false, .prop_kind = 0u,
        .scale_min = 0.65f, .scale_max = 1.30f, .min_spacing = 0.65f, .sink_m = 0.02f,
        .slope_min_deg = 0.0f, .slope_max_deg = 26.0f, .y_min = 0.15f, .y_max = 38.0f,
        .density = 14.0f, .align_normal = 0.70f, .base_radius = 0.25f
    };
}

const EdSplatSwatchInfo *ed_terrain_swatch_info(EdSplatSwatch sw) {
    uint32_t i = (uint32_t)sw;
    return &kSwatches[i < ED_SPLAT_SWATCH_COUNT ? i : 0u];
}

const char *ed_terrain_sculpt_name(EdSculptMode m) {
    uint32_t i = (uint32_t)m;
    return kSculptNames[i < ED_SCULPT_COUNT ? i : 0u];
}

const char *ed_terrain_scatter_name(EdScatterKind k) {
    uint32_t i = (uint32_t)k;
    return kScatterNames[i < ED_SCAT_COUNT ? i : 0u];
}

static void free_stroke_snapshots(EdTerrain *t) {
    for (uint32_t i = 0; i < ED_TERR_TILE_COUNT; ++i) {
        if (t->terr_tile_before[i]) {
            free(t->terr_tile_before[i]);
            t->terr_tile_before[i] = NULL;
        }
        t->terr_tile_touched[i] = 0u;
    }
    for (uint32_t i = 0; i < ED_SPLAT_TILE_COUNT; ++i) {
        if (t->splat_tile_before[i]) {
            free(t->splat_tile_before[i]);
            t->splat_tile_before[i] = NULL;
        }
        t->splat_tile_touched[i] = 0u;
    }
    free(t->scat_before_props);       t->scat_before_props = NULL;
    free(t->scat_before_prop_uids);   t->scat_before_prop_uids = NULL;
    free(t->scat_before_prop_groups); t->scat_before_prop_groups = NULL;
    free(t->scat_before_scat);        t->scat_before_scat = NULL;
    t->scat_before_prop_count = 0u;
    t->scat_before_scat_count = 0u;
}

bool ed_terrain_init(EdTerrain *t, uint32_t seed) {
    if (!t) return false;
    memset(t, 0, sizeof(*t));
    const size_t vc = (size_t)ED_TERR_VERT_COUNT;
    const size_t hc = (size_t)(ED_MAX_PROPS + ED_MAX_SCATTER);

    t->base_h    = (float *)calloc(vc, sizeof(float));
    t->delta     = (float *)calloc(vc, sizeof(float));
    t->total_h   = (float *)calloc(vc, sizeof(float));
    t->scratch_h = (float *)calloc(vc, sizeof(float));
    t->verts     = (EdTerrainVert *)calloc(vc, sizeof(EdTerrainVert));
    t->splat     = (uint8_t *)calloc(ED_SPLAT_TOTAL_BYTES, 1u);
    t->hash_head = (int32_t *)malloc(sizeof(int32_t) * ED_SCAT_HASH_CELLS);
    t->hash_next = (int32_t *)malloc(sizeof(int32_t) * hc);
    t->hash_xzr  = (float *)malloc(sizeof(float) * hc * 4u);

    if (!t->base_h || !t->delta || !t->total_h || !t->scratch_h ||
        !t->verts || !t->splat || !t->hash_head || !t->hash_next || !t->hash_xzr) {
        ed_terrain_shutdown(t);
        return false;
    }

    for (uint32_t i = 0; i < ED_RING_COUNT; ++i) {
        t->vb_slot_dirty[i]    = ed_terr_rect_empty();
        t->splat_slot_dirty[i] = ed_terr_rect_empty();
    }
    t->stroke_terr_dirty  = ed_terr_rect_empty();
    t->stroke_splat_dirty = ed_terr_rect_empty();
    t->pending_sync_rect  = ed_terr_rect_empty();
    t->rng_state = seed ? (seed ^ 0xA53C9E21u) : 0xA53C9E21u;

    ed_terrain_default_params(&t->params);
    t->initialized = true;
    ed_terrain_rebuild_all(t);
    return true;
}

void ed_terrain_shutdown(EdTerrain *t) {
    if (!t) return;
    free_stroke_snapshots(t);
    free(t->base_h);
    free(t->delta);
    free(t->total_h);
    free(t->scratch_h);
    free(t->verts);
    free(t->splat);
    free(t->hash_head);
    free(t->hash_next);
    free(t->hash_xzr);
    memset(t, 0, sizeof(*t));
}

void ed_terrain_rebuild_all(EdTerrain *t) {
    if (!t || !t->initialized) return;
    const uint32_t V = ED_TERR_DIM;
    for (uint32_t iz = 0; iz < V; ++iz) {
        float z = -ED_TERR_HALF_M + (float)iz * ED_TERR_STEP_M;
        for (uint32_t ix = 0; ix < V; ++ix) {
            float x = -ED_TERR_HALF_M + (float)ix * ED_TERR_STEP_M;
            uint32_t idx = iz * V + ix;
            float bh = bow_terrain_height(x, z);
            float pf = bow_path_factor(x, z);
            if (!isfinite(bh)) bh = 0.0f;
            if (!isfinite(pf)) pf = 0.0f;
            t->base_h[idx] = bh;
            t->verts[idx] = (EdTerrainVert){ x, bh, z, 0.0f, 1.0f, 0.0f, pf, 0.0f };
        }
    }
    EdTerrRect full = { 0u, 0u, (uint16_t)(V - 1u), (uint16_t)(V - 1u) };
    ed_terrain_recompute_vb_rect(t, full);
    EdTerrRect sfull = { 0u, 0u, (uint16_t)(ED_SPLAT_DIM - 1u), (uint16_t)(ED_SPLAT_DIM - 1u) };
    for (uint32_t i = 0; i < ED_RING_COUNT; ++i) {
        t->splat_slot_dirty[i] = sfull;
    }
}

void ed_terrain_pull_from_doc(EdTerrain *t, const EdDocument *doc) {
    if (!t || !t->initialized || !doc) return;
    if (doc->terrain_delta) {
        memcpy(t->delta, doc->terrain_delta, sizeof(float) * ED_TERR_VERT_COUNT);
    } else {
        memset(t->delta, 0, sizeof(float) * ED_TERR_VERT_COUNT);
    }
    EdTerrRect full = { 0u, 0u, (uint16_t)(ED_TERR_DIM - 1u), (uint16_t)(ED_TERR_DIM - 1u) };
    ed_terrain_recompute_vb_rect(t, full);

    if (doc->splat_rgba) {
        memcpy(t->splat, doc->splat_rgba, ED_SPLAT_TOTAL_BYTES);
    } else {
        memset(t->splat, 0, ED_SPLAT_TOTAL_BYTES);
    }
    EdTerrRect sfull = { 0u, 0u, (uint16_t)(ED_SPLAT_DIM - 1u), (uint16_t)(ED_SPLAT_DIM - 1u) };
    for (uint32_t i = 0; i < ED_RING_COUNT; ++i) {
        t->splat_slot_dirty[i] = sfull;
    }
    t->splat_rev++;
}

void ed_terrain_push_to_doc(const EdTerrain *t, EdDocument *doc) {
    if (!t || !t->initialized || !doc) return;
    if (!doc->terrain_delta) {
        doc->terrain_delta = (float *)calloc(ED_TERR_VERT_COUNT, sizeof(float));
    }
    if (doc->terrain_delta) {
        memcpy(doc->terrain_delta, t->delta, sizeof(float) * ED_TERR_VERT_COUNT);
    }
    if (!doc->splat_rgba) {
        doc->splat_rgba = (uint8_t *)calloc(ED_SPLAT_TOTAL_BYTES, 1u);
    }
    if (doc->splat_rgba) {
        memcpy(doc->splat_rgba, t->splat, ED_SPLAT_TOTAL_BYTES);
    }
}

bool ed_terrain_has_delta(const EdTerrain *t) {
    if (!t || !t->initialized) return false;
    for (uint32_t i = 0; i < ED_TERR_VERT_COUNT; ++i) {
        if (fabsf(t->delta[i]) > 1e-5f) return true;
    }
    return false;
}

bool ed_terrain_has_splat(const EdTerrain *t) {
    if (!t || !t->initialized) return false;
    const uint8_t *s1 = t->splat + ED_SPLAT_SLICE_BYTES;
    for (uint32_t i = 0; i < ED_SPLAT_DIM * ED_SPLAT_DIM; ++i) {
        if (s1[i * 4u + 2u] != 0u || s1[i * 4u + 3u] != 0u) return true;
    }
    return false;
}

/* -------------------------------------------------------------------------- */
/* 3. Tile Copy / Snapshot Helpers                                            */
/* -------------------------------------------------------------------------- */

static void copy_terr_tile_out(const float *grid, uint32_t tx, uint32_t tz, float out[ED_TERR_TILE_VERTS]) {
    memset(out, 0, sizeof(float) * ED_TERR_TILE_VERTS);
    uint32_t bx = tx * ED_TERR_TILE;
    uint32_t bz = tz * ED_TERR_TILE;
    for (uint32_t lz = 0; lz < ED_TERR_TILE; ++lz) {
        uint32_t gz = bz + lz;
        if (gz >= ED_TERR_DIM) break;
        for (uint32_t lx = 0; lx < ED_TERR_TILE; ++lx) {
            uint32_t gx = bx + lx;
            if (gx >= ED_TERR_DIM) break;
            out[lz * ED_TERR_TILE + lx] = grid[gz * ED_TERR_DIM + gx];
        }
    }
}

static void copy_terr_tile_in(float *grid, uint32_t tx, uint32_t tz, const float src[ED_TERR_TILE_VERTS]) {
    uint32_t bx = tx * ED_TERR_TILE;
    uint32_t bz = tz * ED_TERR_TILE;
    for (uint32_t lz = 0; lz < ED_TERR_TILE; ++lz) {
        uint32_t gz = bz + lz;
        if (gz >= ED_TERR_DIM) break;
        for (uint32_t lx = 0; lx < ED_TERR_TILE; ++lx) {
            uint32_t gx = bx + lx;
            if (gx >= ED_TERR_DIM) break;
            grid[gz * ED_TERR_DIM + gx] = src[lz * ED_TERR_TILE + lx];
        }
    }
}

static void touch_terr_tile(EdTerrain *t, uint32_t tx, uint32_t tz) {
    if (!t->stroke_active || tx >= ED_TERR_TILES_X || tz >= ED_TERR_TILES_Z) return;
    uint32_t ti = tz * ED_TERR_TILES_X + tx;
    if (t->terr_tile_touched[ti]) return;
    float *buf = (float *)malloc(sizeof(float) * ED_TERR_TILE_VERTS);
    if (!buf) return;
    copy_terr_tile_out(t->delta, tx, tz, buf);
    t->terr_tile_before[ti]  = buf;
    t->terr_tile_touched[ti] = 1u;
}

static void copy_splat_tile_out(const uint8_t *splat, uint32_t tx, uint32_t tz,
                                uint8_t out[ED_SPLAT_TILE_BYTES]) {
    const uint32_t bx = tx * ED_SPLAT_TILE;
    const uint32_t bz = tz * ED_SPLAT_TILE;
    const size_t row_b = ED_SPLAT_TILE * 4u;
    const size_t half_b = ED_SPLAT_TILE * ED_SPLAT_TILE * 4u;
    for (uint32_t s = 0; s < ED_SPLAT_LAYERS; ++s) {
        const uint8_t *slice = splat + (size_t)s * ED_SPLAT_SLICE_BYTES;
        uint8_t *dst = out + (size_t)s * half_b;
        for (uint32_t lz = 0; lz < ED_SPLAT_TILE; ++lz) {
            memcpy(dst + (size_t)lz * row_b,
                   slice + ((size_t)(bz + lz) * ED_SPLAT_DIM + bx) * 4u,
                   row_b);
        }
    }
}

static void copy_splat_tile_in(uint8_t *splat, uint32_t tx, uint32_t tz,
                               const uint8_t src[ED_SPLAT_TILE_BYTES]) {
    const uint32_t bx = tx * ED_SPLAT_TILE;
    const uint32_t bz = tz * ED_SPLAT_TILE;
    const size_t row_b = ED_SPLAT_TILE * 4u;
    const size_t half_b = ED_SPLAT_TILE * ED_SPLAT_TILE * 4u;
    for (uint32_t s = 0; s < ED_SPLAT_LAYERS; ++s) {
        uint8_t *slice = splat + (size_t)s * ED_SPLAT_SLICE_BYTES;
        const uint8_t *in = src + (size_t)s * half_b;
        for (uint32_t lz = 0; lz < ED_SPLAT_TILE; ++lz) {
            memcpy(slice + ((size_t)(bz + lz) * ED_SPLAT_DIM + bx) * 4u,
                   in + (size_t)lz * row_b,
                   row_b);
        }
    }
}

static void touch_splat_tile(EdTerrain *t, uint32_t tx, uint32_t tz) {
    if (!t->stroke_active || tx >= ED_SPLAT_TILES_X || tz >= ED_SPLAT_TILES_Z) return;
    uint32_t ti = tz * ED_SPLAT_TILES_X + tx;
    if (t->splat_tile_touched[ti]) return;
    uint8_t *buf = (uint8_t *)malloc(ED_SPLAT_TILE_BYTES);
    if (!buf) return;
    copy_splat_tile_out(t->splat, tx, tz, buf);
    t->splat_tile_before[ti]  = buf;
    t->splat_tile_touched[ti] = 1u;
}

static void queue_terr_sync(EdTerrain *t, EdTerrRect r, uint32_t flags) {
    if (!ed_terr_rect_is_empty(r)) {
        t->pending_sync_rect = ed_terr_rect_union(t->pending_sync_rect, r);
        if (rect_overlaps_pond(r) && (flags & ED_TERR_SYNC_HEIGHT_TEX)) {
            flags |= ED_TERR_SYNC_WATER_BED;
        }
    }
    t->pending_sync_flags |= flags;
    t->stagger_flags      |= flags;
    if (t->stagger_phase == 0u &&
        (flags & (ED_TERR_SYNC_HEIGHT_TEX | ED_TERR_SYNC_TERRAIN_SDF |
                  ED_TERR_SYNC_FLOW_FIELD | ED_TERR_SYNC_PROPS_BVH))) {
        t->stagger_phase = 1u;
    }
}

static bool push_terr_tiles_undo(EdTerrain *t, const char *label) {
    uint32_t changed = 0u;
    float tmp[ED_TERR_TILE_VERTS];
    for (uint32_t ti = 0; ti < ED_TERR_TILE_COUNT; ++ti) {
        if (!t->terr_tile_touched[ti] || !t->terr_tile_before[ti]) continue;
        uint32_t tx = ti % ED_TERR_TILES_X;
        uint32_t tz = ti / ED_TERR_TILES_X;
        copy_terr_tile_out(t->delta, tx, tz, tmp);
        if (memcmp(t->terr_tile_before[ti], tmp, sizeof(tmp)) != 0) {
            changed++;
        } else {
            free(t->terr_tile_before[ti]);
            t->terr_tile_before[ti] = NULL;
            t->terr_tile_touched[ti] = 0u;
        }
    }
    if (changed == 0u) return false;

    size_t blob_sz = sizeof(EdTerrTileBlobHdr) + (size_t)changed * sizeof(EdTerrTileRec);
    uint8_t *bef = (uint8_t *)malloc(blob_sz);
    uint8_t *aft = (uint8_t *)malloc(blob_sz);
    if (!bef || !aft) { free(bef); free(aft); return false; }

    EdTerrTileBlobHdr hdr = { ED_HMAP_MAGIC, changed, 0u, 0u };
    memcpy(bef, &hdr, sizeof(hdr));
    memcpy(aft, &hdr, sizeof(hdr));
    EdTerrTileRec *br = (EdTerrTileRec *)(bef + sizeof(hdr));
    EdTerrTileRec *ar = (EdTerrTileRec *)(aft + sizeof(hdr));

    uint32_t k = 0u;
    for (uint32_t ti = 0; ti < ED_TERR_TILE_COUNT; ++ti) {
        if (!t->terr_tile_touched[ti] || !t->terr_tile_before[ti]) continue;
        uint32_t tx = ti % ED_TERR_TILES_X;
        uint32_t tz = ti / ED_TERR_TILES_X;
        br[k].tx = (uint16_t)tx; br[k].tz = (uint16_t)tz; br[k].pad0 = 0u;
        ar[k].tx = (uint16_t)tx; ar[k].tz = (uint16_t)tz; ar[k].pad0 = 0u;
        memcpy(br[k].delta, t->terr_tile_before[ti], sizeof(br[k].delta));
        copy_terr_tile_out(t->delta, tx, tz, ar[k].delta);
        k++;
    }

    uint32_t dmask = ED_REBUILD_TERRAIN | ED_REBUILD_SDF | ED_REBUILD_FLOW;
    bool ok = ed_undo_push(ED_DOM_LEVEL, ED_OP_TERR_TILE, label,
                           0x54455252ULL, 0ULL, dmask,
                           bef, (uint32_t)blob_sz, aft, (uint32_t)blob_sz);
    free(bef);
    free(aft);
    return ok;
}

static bool push_splat_tiles_undo(EdTerrain *t, const char *label) {
    uint32_t changed = 0u;
    uint8_t tmp[ED_SPLAT_TILE_BYTES];
    for (uint32_t ti = 0; ti < ED_SPLAT_TILE_COUNT; ++ti) {
        if (!t->splat_tile_touched[ti] || !t->splat_tile_before[ti]) continue;
        uint32_t tx = ti % ED_SPLAT_TILES_X;
        uint32_t tz = ti / ED_SPLAT_TILES_X;
        copy_splat_tile_out(t->splat, tx, tz, tmp);
        if (memcmp(t->splat_tile_before[ti], tmp, sizeof(tmp)) != 0) {
            changed++;
        } else {
            free(t->splat_tile_before[ti]);
            t->splat_tile_before[ti] = NULL;
            t->splat_tile_touched[ti] = 0u;
        }
    }
    if (changed == 0u) return false;

    size_t blob_sz = sizeof(EdTerrTileBlobHdr) + (size_t)changed * sizeof(EdSplatTileRec);
    uint8_t *bef = (uint8_t *)malloc(blob_sz);
    uint8_t *aft = (uint8_t *)malloc(blob_sz);
    if (!bef || !aft) { free(bef); free(aft); return false; }

    EdTerrTileBlobHdr hdr = { ED_SPLAT_MAGIC, changed, 0u, 0u };
    memcpy(bef, &hdr, sizeof(hdr));
    memcpy(aft, &hdr, sizeof(hdr));
    EdSplatTileRec *br = (EdSplatTileRec *)(bef + sizeof(hdr));
    EdSplatTileRec *ar = (EdSplatTileRec *)(aft + sizeof(hdr));

    uint32_t k = 0u;
    for (uint32_t ti = 0; ti < ED_SPLAT_TILE_COUNT; ++ti) {
        if (!t->splat_tile_touched[ti] || !t->splat_tile_before[ti]) continue;
        uint32_t tx = ti % ED_SPLAT_TILES_X;
        uint32_t tz = ti / ED_SPLAT_TILES_X;
        br[k].tx = (uint16_t)tx; br[k].tz = (uint16_t)tz; br[k].pad0 = 0u;
        ar[k].tx = (uint16_t)tx; ar[k].tz = (uint16_t)tz; ar[k].pad0 = 0u;
        memcpy(br[k].rgba, t->splat_tile_before[ti], ED_SPLAT_TILE_BYTES);
        copy_splat_tile_out(t->splat, tx, tz, ar[k].rgba);
        k++;
    }

    bool ok = ed_undo_push(ED_DOM_LEVEL, ED_OP_SPLAT, label,
                           0x53504C54ULL, 0ULL, ED_REBUILD_FLOW,
                           bef, (uint32_t)blob_sz, aft, (uint32_t)blob_sz);
    free(bef);
    free(aft);
    return ok;
}

typedef struct EdScatUndoHdr {
    uint32_t tag;        /* ED_TERR_UNDO_TAG_SCAT */
    uint32_t flags;      /* b0 = has_props, b1 = has_scatter */
    uint32_t prop_count;
    uint32_t scat_count;
} EdScatUndoHdr;

static uint8_t *pack_scat_blob(bool has_props, const BowProp *props,
                               const uint64_t *uids, const uint64_t *groups, uint32_t pcnt,
                               bool has_scat, const EdScatterInstGpu *scat, uint32_t scnt,
                               uint32_t *out_len) {
    size_t sz = sizeof(EdScatUndoHdr);
    if (has_props) {
        sz += (size_t)pcnt * (sizeof(BowProp) + sizeof(uint64_t) * 2u);
    }
    if (has_scat) {
        sz += (size_t)scnt * sizeof(EdScatterInstGpu);
    }
    uint8_t *buf = (uint8_t *)malloc(sz);
    if (!buf) { *out_len = 0u; return NULL; }
    EdScatUndoHdr h = {
        ED_TERR_UNDO_TAG_SCAT,
        (has_props ? 1u : 0u) | (has_scat ? 2u : 0u),
        has_props ? pcnt : 0u,
        has_scat ? scnt : 0u
    };
    uint8_t *p = buf;
    memcpy(p, &h, sizeof(h)); p += sizeof(h);
    if (has_props && pcnt > 0u) {
        size_t bp = (size_t)pcnt * sizeof(BowProp);
        size_t bu = (size_t)pcnt * sizeof(uint64_t);
        memcpy(p, props, bp);  p += bp;
        memcpy(p, uids, bu);   p += bu;
        memcpy(p, groups, bu); p += bu;
    }
    if (has_scat && scnt > 0u) {
        size_t bs = (size_t)scnt * sizeof(EdScatterInstGpu);
        memcpy(p, scat, bs);
    }
    *out_len = (uint32_t)sz;
    return buf;
}

void ed_terrain_reset_delta(EdTerrain *t, EdDocument *doc, bool push_undo) {
    if (!t || !t->initialized) return;
    if (!ed_terrain_has_delta(t)) return;
    if (push_undo) {
        free_stroke_snapshots(t);
        bool prev = t->stroke_active;
        t->stroke_active = true;
        for (uint32_t tz = 0; tz < ED_TERR_TILES_Z; ++tz) {
            for (uint32_t tx = 0; tx < ED_TERR_TILES_X; ++tx) {
                touch_terr_tile(t, tx, tz);
            }
        }
        memset(t->delta, 0, sizeof(float) * ED_TERR_VERT_COUNT);
        (void)push_terr_tiles_undo(t, "Reset Terrain");
        free_stroke_snapshots(t);
        t->stroke_active = prev;
    } else {
        memset(t->delta, 0, sizeof(float) * ED_TERR_VERT_COUNT);
    }
    EdTerrRect full = { 0u, 0u, (uint16_t)(ED_TERR_DIM - 1u), (uint16_t)(ED_TERR_DIM - 1u) };
    ed_terrain_recompute_vb_rect(t, full);
    queue_terr_sync(t, full, ED_TERR_SYNC_HEIGHT_TEX | ED_TERR_SYNC_TERRAIN_SDF |
                             ED_TERR_SYNC_FLOW_FIELD | ED_TERR_SYNC_GRASS);
    if (doc) ed_terrain_push_to_doc(t, doc);
}

void ed_terrain_clear_splat(EdTerrain *t, EdDocument *doc, bool push_undo) {
    if (!t || !t->initialized) return;
    if (!ed_terrain_has_splat(t)) return;
    if (push_undo) {
        free_stroke_snapshots(t);
        bool prev = t->stroke_active;
        t->stroke_active = true;
        for (uint32_t tz = 0; tz < ED_SPLAT_TILES_Z; ++tz) {
            for (uint32_t tx = 0; tx < ED_SPLAT_TILES_X; ++tx) {
                touch_splat_tile(t, tx, tz);
            }
        }
        memset(t->splat, 0, ED_SPLAT_TOTAL_BYTES);
        (void)push_splat_tiles_undo(t, "Clear Splat");
        free_stroke_snapshots(t);
        t->stroke_active = prev;
    } else {
        memset(t->splat, 0, ED_SPLAT_TOTAL_BYTES);
    }
    EdTerrRect sfull = { 0u, 0u, (uint16_t)(ED_SPLAT_DIM - 1u), (uint16_t)(ED_SPLAT_DIM - 1u) };
    for (uint32_t i = 0; i < ED_RING_COUNT; ++i) {
        t->splat_slot_dirty[i] = sfull;
    }
    t->splat_rev++;
    queue_terr_sync(t, ed_terr_rect_empty(),
                    ED_TERR_SYNC_SPLAT_TEX | ED_TERR_SYNC_GRASS | ED_TERR_SYNC_FLOW_FIELD);
    if (doc) ed_terrain_push_to_doc(t, doc);
}

/* -------------------------------------------------------------------------- */
/* 4. Sampling, CPU Raycast & Live VB / Normal Recompute                      */
/* -------------------------------------------------------------------------- */

static float bilerp_grid(const float *grid, float x, float z) {
    float fx = clampf_ed((x + ED_TERR_HALF_M) / ED_TERR_STEP_M, 0.0f, (float)ED_TERR_CELLS);
    float fz = clampf_ed((z + ED_TERR_HALF_M) / ED_TERR_STEP_M, 0.0f, (float)ED_TERR_CELLS);
    uint32_t ix = (uint32_t)floorf(fx);
    uint32_t iz = (uint32_t)floorf(fz);
    if (ix >= ED_TERR_CELLS) ix = ED_TERR_CELLS - 1u;
    if (iz >= ED_TERR_CELLS) iz = ED_TERR_CELLS - 1u;
    float ux = fx - (float)ix;
    float uz = fz - (float)iz;
    const uint32_t V = ED_TERR_DIM;
    float h00 = grid[iz * V + ix];
    float h10 = grid[iz * V + ix + 1u];
    float h01 = grid[(iz + 1u) * V + ix];
    float h11 = grid[(iz + 1u) * V + ix + 1u];
    return lerpf_ed(lerpf_ed(h00, h10, ux), lerpf_ed(h01, h11, ux), uz);
}

float ed_terrain_sample_height(const EdTerrain *t, float x, float z) {
    if (!t || !t->initialized) return bow_terrain_height(x, z);
    return bilerp_grid(t->total_h, x, z);
}

float ed_terrain_sample_delta(const EdTerrain *t, float x, float z) {
    if (!t || !t->initialized) return 0.0f;
    return bilerp_grid(t->delta, x, z);
}

void ed_terrain_sample_normal(const EdTerrain *t, float x, float z, float out_n[4]) {
    if (!out_n) return;
    const float eps = 1.0f;
    float hl = ed_terrain_sample_height(t, x - eps, z);
    float hr = ed_terrain_sample_height(t, x + eps, z);
    float hd = ed_terrain_sample_height(t, x, z - eps);
    float hu = ed_terrain_sample_height(t, x, z + eps);
    float nx = -(hr - hl) / (2.0f * eps);
    float ny = 1.0f;
    float nz = -(hu - hd) / (2.0f * eps);
    float inv = 1.0f / sqrtf(fmaxf(nx * nx + ny * ny + nz * nz, 1e-12f));
    out_n[0] = nx * inv;
    out_n[1] = ny * inv;
    out_n[2] = nz * inv;
    out_n[3] = 0.0f;
}

float ed_terrain_sample_slope_deg(const EdTerrain *t, float x, float z) {
    float n[4];
    ed_terrain_sample_normal(t, x, z, n);
    return acosf(satf_ed(n[1])) * (180.0f / ED_PI_F);
}

/* Approximate procedural biome weights so painting smoothly blends from unpainted terrain. */
static void eval_proc_weights(const EdTerrain *t, float x, float z, float out_w[6]) {
    float h = ed_terrain_sample_height(t, x, z);
    float n[4];
    ed_terrain_sample_normal(t, x, z, n);
    float pf = satf_ed(bow_path_factor(x, z));
    float rock = smoothstepf_ed(0.84f, 0.62f, n[1]);
    float snow = smoothstepf_ed(26.0f, 38.0f, h) * smoothstepf_ed(0.55f, 0.78f, n[1]);
    float pdx = x - (-11.0f), pdz = z - (-6.0f);
    float pd = sqrtf(pdx * pdx + pdz * pdz);
    float sand = (1.0f - smoothstepf_ed(0.2f, 1.3f, h)) * (1.0f - smoothstepf_ed(10.0f, 18.0f, pd));
    float dirt = pf * (1.0f - rock * 0.7f);
    float moss = smoothstepf_ed(0.75f, 0.92f, n[1]) * 0.12f * (1.0f - snow) * (1.0f - dirt);
    float grass = fmaxf(0.0f, 1.0f - rock - snow - sand - dirt - moss);

    out_w[0] = grass; out_w[1] = dirt; out_w[2] = rock;
    out_w[3] = moss;  out_w[4] = sand; out_w[5] = snow;
    float sum = grass + dirt + rock + moss + sand + snow;
    if (sum > 1e-5f) {
        float inv = 1.0f / sum;
        for (int i = 0; i < 6; ++i) out_w[i] *= inv;
    } else {
        out_w[0] = 1.0f;
    }
}

EdSplatSwatch ed_terrain_sample_splat_dominant(const EdTerrain *t, float x, float z,
                                               float *out_override_alpha) {
    if (!t || !t->initialized) {
        if (out_override_alpha) *out_override_alpha = 0.0f;
        return ED_SWATCH_GRASS;
    }
    float u = satf_ed((x + ED_TERR_HALF_M) / ED_TERR_SPAN_M);
    float v = satf_ed((z + ED_TERR_HALF_M) / ED_TERR_SPAN_M);
    uint32_t ix = (uint32_t)(u * (float)(ED_SPLAT_DIM - 1u) + 0.5f);
    uint32_t iz = (uint32_t)(v * (float)(ED_SPLAT_DIM - 1u) + 0.5f);
    size_t off = ((size_t)iz * ED_SPLAT_DIM + ix) * 4u;
    const uint8_t *s0 = t->splat + off;
    const uint8_t *s1 = t->splat + ED_SPLAT_SLICE_BYTES + off;
    float ov = (float)s1[2] * (1.0f / 255.0f);
    if (out_override_alpha) *out_override_alpha = ov;

    float wp[6];
    eval_proc_weights(t, x, z, wp);
    float wt[6] = {
        (float)s0[0] / 255.0f, (float)s0[1] / 255.0f,
        (float)s0[2] / 255.0f, (float)s0[3] / 255.0f,
        (float)s1[0] / 255.0f, (float)s1[1] / 255.0f
    };
    uint32_t best = 0u;
    float best_v = -1.0f;
    for (uint32_t i = 0; i < 6u; ++i) {
        float c = lerpf_ed(wp[i], wt[i], ov);
        if (c > best_v) { best_v = c; best = i; }
    }
    return (EdSplatSwatch)best;
}

bool ed_terrain_raycast(const EdTerrain *t, const EdRay *ray, float max_dist,
                        float out_hit[4], float *out_t) {
    if (!ray || max_dist <= 0.0f) return false;
    const float bmin[4] = { -ED_TERR_HALF_M, -10.0f, -ED_TERR_HALF_M, 0.0f };
    const float bmax[4] = {  ED_TERR_HALF_M,  85.0f,  ED_TERR_HALF_M, 0.0f };

    float tmin = 0.0f;
    float tmax = max_dist;
    for (int a = 0; a < 3; ++a) {
        float o = ray->o[a];
        float d = ray->d[a];
        if (fabsf(d) < 1e-7f) {
            if (o < bmin[a] || o > bmax[a]) return false;
        } else {
            float inv = 1.0f / d;
            float t0 = (bmin[a] - o) * inv;
            float t1 = (bmax[a] - o) * inv;
            if (t0 > t1) { float tmp = t0; t0 = t1; t1 = tmp; }
            if (t0 > tmin) tmin = t0;
            if (t1 < tmax) tmax = t1;
            if (tmin > tmax) return false;
        }
    }

    float cur = tmin;
    float prev = cur;
    float px = ray->o[0] + ray->d[0] * cur;
    float py = ray->o[1] + ray->d[1] * cur;
    float pz = ray->o[2] + ray->d[2] * cur;
    float h0 = ed_terrain_sample_height(t, px, pz);
    if (py <= h0) {
        if (tmin > 0.0f) {
            if (out_hit) { out_hit[0] = px; out_hit[1] = h0; out_hit[2] = pz; out_hit[3] = 1.0f; }
            if (out_t) *out_t = tmin;
            return true;
        }
        return false;
    }

    for (int step = 0; step < 320 && cur < tmax; ++step) {
        float dt = clampf_ed(0.5f + 0.015f * cur, 0.5f, 2.0f);
        prev = cur;
        cur = fminf(cur + dt, tmax);
        px = ray->o[0] + ray->d[0] * cur;
        py = ray->o[1] + ray->d[1] * cur;
        pz = ray->o[2] + ray->d[2] * cur;
        float h = ed_terrain_sample_height(t, px, pz);
        if (py <= h) {
            /* 8-step bisection (~8 mm precision). */
            float lo = prev, hi = cur;
            for (int b = 0; b < 8; ++b) {
                float mid = 0.5f * (lo + hi);
                float mx = ray->o[0] + ray->d[0] * mid;
                float my = ray->o[1] + ray->d[1] * mid;
                float mz = ray->o[2] + ray->d[2] * mid;
                if (my <= ed_terrain_sample_height(t, mx, mz)) {
                    hi = mid;
                } else {
                    lo = mid;
                }
            }
            float th = 0.5f * (lo + hi);
            float hx = ray->o[0] + ray->d[0] * th;
            float hz = ray->o[2] + ray->d[2] * th;
            float hy = ed_terrain_sample_height(t, hx, hz);
            if (out_hit) { out_hit[0] = hx; out_hit[1] = hy; out_hit[2] = hz; out_hit[3] = 1.0f; }
            if (out_t) *out_t = th;
            return true;
        }
    }
    return false;
}

void ed_terrain_recompute_vb_rect(EdTerrain *t, EdTerrRect rect) {
    if (!t || !t->initialized || ed_terr_rect_is_empty(rect)) return;
    const uint32_t V = ED_TERR_DIM;
    uint32_t x0 = rect.x0 < V ? rect.x0 : V - 1u;
    uint32_t z0 = rect.z0 < V ? rect.z0 : V - 1u;
    uint32_t x1 = rect.x1 < V ? rect.x1 : V - 1u;
    uint32_t z1 = rect.z1 < V ? rect.z1 : V - 1u;

    for (uint32_t iz = z0; iz <= z1; ++iz) {
        for (uint32_t ix = x0; ix <= x1; ++ix) {
            uint32_t idx = iz * V + ix;
            float dh = clampf_ed(t->delta[idx], ED_TERR_DELTA_MIN_M, ED_TERR_DELTA_MAX_M);
            float th = clampf_ed(t->base_h[idx] + dh, ED_TERR_HEIGHT_MIN_M, ED_TERR_HEIGHT_MAX_M);
            t->delta[idx]    = th - t->base_h[idx];
            t->total_h[idx]  = th;
            t->verts[idx].py = th;
        }
    }

    /* Expand by +1 vertex halo for seam-free central-difference normals. */
    uint32_t nx0 = x0 > 0u ? x0 - 1u : 0u;
    uint32_t nz0 = z0 > 0u ? z0 - 1u : 0u;
    uint32_t nx1 = x1 + 1u < V ? x1 + 1u : V - 1u;
    uint32_t nz1 = z1 + 1u < V ? z1 + 1u : V - 1u;

    for (uint32_t iz = nz0; iz <= nz1; ++iz) {
        uint32_t zm = iz > 0u ? iz - 1u : 0u;
        uint32_t zp = iz + 1u < V ? iz + 1u : V - 1u;
        float dz = (float)(zp - zm) * ED_TERR_STEP_M;
        for (uint32_t ix = nx0; ix <= nx1; ++ix) {
            uint32_t xm = ix > 0u ? ix - 1u : 0u;
            uint32_t xp = ix + 1u < V ? ix + 1u : V - 1u;
            float dx = (float)(xp - xm) * ED_TERR_STEP_M;
            float hx = (t->total_h[iz * V + xp] - t->total_h[iz * V + xm]) / dx;
            float hz = (t->total_h[zp * V + ix] - t->total_h[zm * V + ix]) / dz;
            float inv = 1.0f / sqrtf(hx * hx + 1.0f + hz * hz);
            EdTerrainVert *v = &t->verts[iz * V + ix];
            v->nx = -hx * inv;
            v->ny = inv;
            v->nz = -hz * inv;
        }
    }

    EdTerrRect exp_r = { (uint16_t)nx0, (uint16_t)nz0, (uint16_t)nx1, (uint16_t)nz1 };
    for (uint32_t s = 0; s < ED_RING_COUNT; ++s) {
        t->vb_slot_dirty[s] = ed_terr_rect_union(t->vb_slot_dirty[s], exp_r);
    }
    t->terr_rev++;
}

bool ed_terrain_sync_vb_slot(EdTerrain *t, uint32_t slot,
                             EdTerrainVert *dst_verts, uint32_t dst_cap,
                             EdTerrRect *out_copied) {
    if (!t || !t->initialized || !dst_verts || dst_cap < ED_TERR_VERT_COUNT) return false;
    slot %= ED_RING_COUNT;
    EdTerrRect r = t->vb_slot_dirty[slot];
    if (ed_terr_rect_is_empty(r)) {
        if (out_copied) *out_copied = ed_terr_rect_empty();
        return false;
    }
    const uint32_t V = ED_TERR_DIM;
    const size_t row_verts = (size_t)(r.x1 - r.x0 + 1u);
    for (uint32_t iz = r.z0; iz <= r.z1; ++iz) {
        size_t off = (size_t)iz * V + r.x0;
        memcpy(dst_verts + off, t->verts + off, row_verts * sizeof(EdTerrainVert));
    }
    t->vb_slot_dirty[slot] = ed_terr_rect_empty();
    if (out_copied) *out_copied = r;
    return true;
}

void ed_terrain_bake_height_f32(const EdTerrain *t, float *out_h, uint32_t dim) {
    if (!out_h || dim == 0u) return;
    const float cell = ED_TERR_SPAN_M / (float)dim;
    for (uint32_t iz = 0; iz < dim; ++iz) {
        float z = -ED_TERR_HALF_M + ((float)iz + 0.5f) * cell;
        for (uint32_t ix = 0; ix < dim; ++ix) {
            float x = -ED_TERR_HALF_M + ((float)ix + 0.5f) * cell;
            out_h[(size_t)iz * dim + ix] = ed_terrain_sample_height(t, x, z);
        }
    }
}

/* -------------------------------------------------------------------------- */
/* 5. Sculpt, Paint & Scatter Stamp Kernels                                   */
/* -------------------------------------------------------------------------- */

void ed_terrain_stamp_sculpt(EdTerrain *t, const EdDocument *doc,
                             float cx, float cz, float k_step,
                             EdSculptMode mode, bool invert) {
    if (!t || !t->initialized) return;
    const float R = clampf_ed(t->params.radius_m, 2.0f, 45.0f);
    const float s = satf_ed(t->params.strength);
    if (s <= 1e-4f || k_step <= 0.0f) return;
    const float falloff = clampf_ed(t->params.falloff, 0.05f, 1.0f);
    const float r_in = R * (1.0f - falloff);
    const uint32_t V = ED_TERR_DIM;

    int32_t ix0 = (int32_t)floorf((cx - R + ED_TERR_HALF_M) / ED_TERR_STEP_M);
    int32_t iz0 = (int32_t)floorf((cz - R + ED_TERR_HALF_M) / ED_TERR_STEP_M);
    int32_t ix1 = (int32_t)ceilf ((cx + R + ED_TERR_HALF_M) / ED_TERR_STEP_M);
    int32_t iz1 = (int32_t)ceilf ((cz + R + ED_TERR_HALF_M) / ED_TERR_STEP_M);
    if (ix1 < 0 || iz1 < 0 || ix0 >= (int32_t)V || iz0 >= (int32_t)V) return;
    uint32_t x0 = (uint32_t)(ix0 < 0 ? 0 : ix0);
    uint32_t z0 = (uint32_t)(iz0 < 0 ? 0 : iz0);
    uint32_t x1 = (uint32_t)(ix1 >= (int32_t)V ? (int32_t)V - 1 : ix1);
    uint32_t z1 = (uint32_t)(iz1 >= (int32_t)V ? (int32_t)V - 1 : iz1);

    /* Erode transfers material to 4-neighbors, so snapshot/dirty +1 ring. */
    uint32_t sx0 = (mode == ED_SCULPT_ERODE && x0 > 0u) ? x0 - 1u : x0;
    uint32_t sz0 = (mode == ED_SCULPT_ERODE && z0 > 0u) ? z0 - 1u : z0;
    uint32_t sx1 = (mode == ED_SCULPT_ERODE && x1 + 1u < V) ? x1 + 1u : x1;
    uint32_t sz1 = (mode == ED_SCULPT_ERODE && z1 + 1u < V) ? z1 + 1u : z1;

    if (t->stroke_active) {
        for (uint32_t tz = sz0 / ED_TERR_TILE; tz <= sz1 / ED_TERR_TILE; ++tz) {
            for (uint32_t tx = sx0 / ED_TERR_TILE; tx <= sx1 / ED_TERR_TILE; ++tx) {
                touch_terr_tile(t, tx, tz);
            }
        }
    }

    if (mode == ED_SCULPT_SMOOTH) {
        uint32_t hx0 = x0 > 0u ? x0 - 1u : 0u;
        uint32_t hz0 = z0 > 0u ? z0 - 1u : 0u;
        uint32_t hx1 = x1 + 1u < V ? x1 + 1u : V - 1u;
        uint32_t hz1 = z1 + 1u < V ? z1 + 1u : V - 1u;
        for (uint32_t iz = hz0; iz <= hz1; ++iz) {
            memcpy(&t->scratch_h[iz * V + hx0], &t->total_h[iz * V + hx0],
                   sizeof(float) * (size_t)(hx1 - hx0 + 1u));
        }
        for (uint32_t iz = z0; iz <= z1; ++iz) {
            float wz = -ED_TERR_HALF_M + (float)iz * ED_TERR_STEP_M;
            uint32_t zm = iz > 0u ? iz - 1u : 0u;
            uint32_t zp = iz + 1u < V ? iz + 1u : V - 1u;
            for (uint32_t ix = x0; ix <= x1; ++ix) {
                float wx = -ED_TERR_HALF_M + (float)ix * ED_TERR_STEP_M;
                float d = hypotf(wx - cx, wz - cz);
                float w = brush_falloff_w(d, r_in, R) *
                          landmark_weight(doc, wx, wz, t->params.lock_landmarks);
                if (w <= 0.0f) continue;
                uint32_t xm = ix > 0u ? ix - 1u : 0u;
                uint32_t xp = ix + 1u < V ? ix + 1u : V - 1u;
                const float *sc = t->scratch_h;
                float h00 = sc[iz * V + ix];
                float h_avg = (4.0f * h00 +
                               2.0f * (sc[zm * V + ix] + sc[zp * V + ix] +
                                       sc[iz * V + xm] + sc[iz * V + xp]) +
                               (sc[zm * V + xm] + sc[zm * V + xp] +
                                sc[zp * V + xm] + sc[zp * V + xp])) * (1.0f / 16.0f);
                float alpha = satf_ed(s * w * 0.65f * clampf_ed(k_step * 18.0f, 0.25f, 1.0f));
                t->delta[iz * V + ix] += (h_avg - h00) * alpha;
            }
        }
    } else if (mode == ED_SCULPT_ERODE) {
        /* 2 iterations of mass-conserving 4-neighbor thermal talus erosion. */
        const float talus_rad = clampf_ed(t->params.talus_deg, 15.0f, 60.0f) * (ED_PI_F / 180.0f);
        const float T = ED_TERR_STEP_M * tanf(talus_rad);
        const int32_t ox[4] = { -1, 1, 0, 0 };
        const int32_t oz[4] = {  0, 0,-1, 1 };
        for (int iter = 0; iter < 2; ++iter) {
            for (uint32_t iz = sz0; iz <= sz1; ++iz) {
                for (uint32_t ix = sx0; ix <= sx1; ++ix) {
                    uint32_t idx = iz * V + ix;
                    t->scratch_h[idx] = t->base_h[idx] + t->delta[idx];
                }
            }
            for (uint32_t iz = z0; iz <= z1; ++iz) {
                float wz = -ED_TERR_HALF_M + (float)iz * ED_TERR_STEP_M;
                for (uint32_t ix = x0; ix <= x1; ++ix) {
                    float wx = -ED_TERR_HALF_M + (float)ix * ED_TERR_STEP_M;
                    float d = hypotf(wx - cx, wz - cz);
                    float w = brush_falloff_w(d, r_in, R) *
                              landmark_weight(doc, wx, wz, t->params.lock_landmarks);
                    if (w <= 0.0f) continue;
                    float hc = t->scratch_h[iz * V + ix];
                    float diff[4] = { 0.0f, 0.0f, 0.0f, 0.0f };
                    float dmax = 0.0f, dsum = 0.0f;
                    for (int k = 0; k < 4; ++k) {
                        int32_t nx = (int32_t)ix + ox[k];
                        int32_t nz = (int32_t)iz + oz[k];
                        if (nx < 0 || nz < 0 || nx >= (int32_t)V || nz >= (int32_t)V) continue;
                        float di = hc - t->scratch_h[(uint32_t)nz * V + (uint32_t)nx];
                        if (di > T) {
                            diff[k] = di - T;
                            dsum += diff[k];
                            if (di > dmax) dmax = di;
                        }
                    }
                    if (dsum > 1e-5f) {
                        float move_tot = 0.45f * s * w * (dmax - T);
                        for (int k = 0; k < 4; ++k) {
                            if (diff[k] <= 0.0f) continue;
                            uint32_t nx = (uint32_t)((int32_t)ix + ox[k]);
                            uint32_t nz = (uint32_t)((int32_t)iz + oz[k]);
                            float nwx = -ED_TERR_HALF_M + (float)nx * ED_TERR_STEP_M;
                            float nwz = -ED_TERR_HALF_M + (float)nz * ED_TERR_STEP_M;
                            float nw = landmark_weight(doc, nwx, nwz, t->params.lock_landmarks);
                            float dm = move_tot * (diff[k] / dsum) * nw;
                            t->delta[iz * V + ix] -= dm;
                            t->delta[nz * V + nx] += dm;
                        }
                    }
                }
            }
        }
    } else {
        const float freq = clampf_ed(t->params.noise_freq, 0.04f, 0.24f);
        const float sign = invert ? -1.0f : 1.0f;
        for (uint32_t iz = z0; iz <= z1; ++iz) {
            float wz = -ED_TERR_HALF_M + (float)iz * ED_TERR_STEP_M;
            for (uint32_t ix = x0; ix <= x1; ++ix) {
                float wx = -ED_TERR_HALF_M + (float)ix * ED_TERR_STEP_M;
                float d = hypotf(wx - cx, wz - cz);
                float w = brush_falloff_w(d, r_in, R) *
                          landmark_weight(doc, wx, wz, t->params.lock_landmarks);
                if (w <= 0.0f) continue;
                uint32_t idx = iz * V + ix;
                switch (mode) {
                    case ED_SCULPT_RAISE:
                        t->delta[idx] += sign * (s * 6.0f * k_step) * w;
                        break;
                    case ED_SCULPT_LOWER:
                        t->delta[idx] -= sign * (s * 6.0f * k_step) * w;
                        break;
                    case ED_SCULPT_FLATTEN: {
                        float a = satf_ed(s * w * 0.50f * clampf_ed(k_step * 18.0f, 0.25f, 1.0f));
                        t->delta[idx] += (t->params.target_y - t->total_h[idx]) * a;
                        break;
                    }
                    case ED_SCULPT_NOISE: {
                        float n = fbm3_ed(wx, wz, freq);
                        t->delta[idx] += sign * n * s * 4.0f * k_step * w;
                        break;
                    }
                    case ED_SCULPT_SMOOTH:
                    case ED_SCULPT_ERODE:
                    case ED_SCULPT_COUNT:
                        break;
                }
            }
        }
    }

    EdTerrRect dr = { (uint16_t)sx0, (uint16_t)sz0, (uint16_t)sx1, (uint16_t)sz1 };
    ed_terrain_recompute_vb_rect(t, dr);
    t->stroke_terr_dirty = ed_terr_rect_union(t->stroke_terr_dirty, dr);
}

void ed_terrain_stamp_paint(EdTerrain *t, float cx, float cz, float k_step,
                            EdSplatSwatch swatch, bool clear_override) {
    if (!t || !t->initialized) return;
    const float R = clampf_ed(t->params.radius_m, 0.8f, 45.0f);
    const float s = satf_ed(t->params.strength);
    if (s <= 1e-4f || k_step <= 0.0f) return;
    const float r_in = R * (1.0f - clampf_ed(t->params.falloff, 0.05f, 1.0f));
    const float cell = ED_TERR_SPAN_M / (float)ED_SPLAT_DIM;
    const uint32_t D = ED_SPLAT_DIM;
    const uint32_t L = (uint32_t)swatch < ED_SPLAT_SWATCH_COUNT ? (uint32_t)swatch : 0u;

    int32_t ix0 = (int32_t)floorf((cx - R + ED_TERR_HALF_M) / cell - 0.5f);
    int32_t iz0 = (int32_t)floorf((cz - R + ED_TERR_HALF_M) / cell - 0.5f);
    int32_t ix1 = (int32_t)ceilf ((cx + R + ED_TERR_HALF_M) / cell - 0.5f);
    int32_t iz1 = (int32_t)ceilf ((cz + R + ED_TERR_HALF_M) / cell - 0.5f);
    if (ix1 < 0 || iz1 < 0 || ix0 >= (int32_t)D || iz0 >= (int32_t)D) return;
    uint32_t x0 = (uint32_t)(ix0 < 0 ? 0 : ix0);
    uint32_t z0 = (uint32_t)(iz0 < 0 ? 0 : iz0);
    uint32_t x1 = (uint32_t)(ix1 >= (int32_t)D ? (int32_t)D - 1 : ix1);
    uint32_t z1 = (uint32_t)(iz1 >= (int32_t)D ? (int32_t)D - 1 : iz1);

    if (t->stroke_active) {
        for (uint32_t tz = z0 / ED_SPLAT_TILE; tz <= z1 / ED_SPLAT_TILE; ++tz) {
            for (uint32_t tx = x0 / ED_SPLAT_TILE; tx <= x1 / ED_SPLAT_TILE; ++tx) {
                touch_splat_tile(t, tx, tz);
            }
        }
    }

    const float rate = clampf_ed(k_step * 10.0f, 0.08f, 1.0f);
    for (uint32_t iz = z0; iz <= z1; ++iz) {
        float wz = -ED_TERR_HALF_M + ((float)iz + 0.5f) * cell;
        for (uint32_t ix = x0; ix <= x1; ++ix) {
            float wx = -ED_TERR_HALF_M + ((float)ix + 0.5f) * cell;
            float d = hypotf(wx - cx, wz - cz);
            float w = brush_falloff_w(d, r_in, R);
            if (w <= 0.0f) continue;
            float a = satf_ed(s * w * rate);
            size_t off = ((size_t)iz * D + ix) * 4u;
            uint8_t *s0 = t->splat + off;
            uint8_t *s1 = t->splat + ED_SPLAT_SLICE_BYTES + off;
            float ov = (float)s1[2] * (1.0f / 255.0f);
            float gk = (float)s1[3] * (1.0f / 255.0f);

            if (clear_override) {
                ov *= (1.0f - a);
                gk *= (1.0f - a);
                s1[2] = (uint8_t)lroundf(satf_ed(ov) * 255.0f);
                s1[3] = (uint8_t)lroundf(satf_ed(gk) * 255.0f);
                continue;
            }

            float wp[6] = {
                (float)s0[0] / 255.0f, (float)s0[1] / 255.0f,
                (float)s0[2] / 255.0f, (float)s0[3] / 255.0f,
                (float)s1[0] / 255.0f, (float)s1[1] / 255.0f
            };
            if (ov < 0.999f) {
                float proc[6];
                eval_proc_weights(t, wx, wz, proc);
                for (uint32_t i = 0; i < 6u; ++i) {
                    wp[i] = lerpf_ed(proc[i], wp[i], ov);
                }
            }
            float sum = 0.0f;
            for (uint32_t i = 0; i < 6u; ++i) {
                wp[i] = lerpf_ed(wp[i], (i == L) ? 1.0f : 0.0f, a);
                sum += wp[i];
            }
            if (sum > 1e-5f) {
                float inv = 1.0f / sum;
                for (uint32_t i = 0; i < 6u; ++i) wp[i] *= inv;
            }
            ov = satf_ed(ov + a * (1.0f - ov));
            if (t->params.grass_kill) {
                gk = satf_ed(gk + a * (1.0f - gk));
            } else if (L == ED_SWATCH_GRASS || L == ED_SWATCH_MOSS) {
                gk *= (1.0f - a);
            }

            s0[0] = (uint8_t)lroundf(satf_ed(wp[0]) * 255.0f);
            s0[1] = (uint8_t)lroundf(satf_ed(wp[1]) * 255.0f);
            s0[2] = (uint8_t)lroundf(satf_ed(wp[2]) * 255.0f);
            s0[3] = (uint8_t)lroundf(satf_ed(wp[3]) * 255.0f);
            s1[0] = (uint8_t)lroundf(satf_ed(wp[4]) * 255.0f);
            s1[1] = (uint8_t)lroundf(satf_ed(wp[5]) * 255.0f);
            s1[2] = (uint8_t)lroundf(ov * 255.0f);
            s1[3] = (uint8_t)lroundf(gk * 255.0f);
        }
    }

    EdTerrRect sr = { (uint16_t)x0, (uint16_t)z0, (uint16_t)x1, (uint16_t)z1 };
    for (uint32_t i = 0; i < ED_RING_COUNT; ++i) {
        t->splat_slot_dirty[i] = ed_terr_rect_union(t->splat_slot_dirty[i], sr);
    }
    t->stroke_splat_dirty = ed_terr_rect_union(t->stroke_splat_dirty, sr);
    t->pending_sync_flags |= ED_TERR_SYNC_SPLAT_TEX;
    t->splat_rev++;
}

/* 64x64 spatial hash helpers for Poisson-disk scatter */
static inline int32_t hash_cell_coord(float v) {
    float u = (v + ED_TERR_HALF_M) / ED_TERR_SPAN_M;
    int32_t c = (int32_t)floorf(u * (float)ED_SCAT_HASH_DIM);
    if (c < 0) c = 0;
    if (c >= (int32_t)ED_SCAT_HASH_DIM) c = (int32_t)ED_SCAT_HASH_DIM - 1;
    return c;
}

static void hash_insert(EdTerrain *t, float x, float z, float r, float is_prop) {
    uint32_t cap = ED_MAX_PROPS + ED_MAX_SCATTER;
    if (t->hash_count >= cap) return;
    uint32_t idx = t->hash_count++;
    int32_t cx = hash_cell_coord(x);
    int32_t cz = hash_cell_coord(z);
    uint32_t cell = (uint32_t)cz * ED_SCAT_HASH_DIM + (uint32_t)cx;
    t->hash_xzr[idx * 4u + 0u] = x;
    t->hash_xzr[idx * 4u + 1u] = z;
    t->hash_xzr[idx * 4u + 2u] = r;
    t->hash_xzr[idx * 4u + 3u] = is_prop;
    t->hash_next[idx] = t->hash_head[cell];
    t->hash_head[cell] = (int32_t)idx;
}

static void hash_rebuild(EdTerrain *t, const EdDocument *doc, bool include_scatter) {
    for (uint32_t i = 0; i < ED_SCAT_HASH_CELLS; ++i) t->hash_head[i] = -1;
    t->hash_count = 0u;
    uint32_t pn = doc->prop_count < ED_MAX_PROPS ? doc->prop_count : ED_MAX_PROPS;
    for (uint32_t i = 0; i < pn; ++i) {
        const BowProp *p = &doc->props[i];
        hash_insert(t, p->x, p->z, fmaxf(p->radius, 0.35f), 1.0f);
    }
    if (include_scatter) {
        uint32_t sn = doc->scatter_count < ED_MAX_SCATTER ? doc->scatter_count : ED_MAX_SCATTER;
        for (uint32_t i = 0; i < sn; ++i) {
            const EdScatterInstGpu *s = &doc->scatter[i];
            uint32_t pk = s->kind_tint & 0xFFu;
            float br = (pk < ED_SCAT_COUNT) ? t->params.presets[pk].base_radius : 0.25f;
            hash_insert(t, s->pos_scale[0], s->pos_scale[2], br * s->pos_scale[3], 0.0f);
        }
    }
}

static bool hash_has_neighbor(const EdTerrain *t, float x, float z, float r, float min_spacing) {
    const float cell_m = ED_TERR_SPAN_M / (float)ED_SCAT_HASH_DIM; /* 6.875 m */
    const float query_r = fmaxf(min_spacing, r + 4.0f);
    int32_t span = (int32_t)ceilf(query_r / cell_m);
    if (span < 1) span = 1;
    int32_t cx = hash_cell_coord(x);
    int32_t cz = hash_cell_coord(z);
    for (int32_t dz = -span; dz <= span; ++dz) {
        int32_t nz = cz + dz;
        if (nz < 0 || nz >= (int32_t)ED_SCAT_HASH_DIM) continue;
        for (int32_t dx = -span; dx <= span; ++dx) {
            int32_t nx = cx + dx;
            if (nx < 0 || nx >= (int32_t)ED_SCAT_HASH_DIM) continue;
            int32_t it = t->hash_head[(uint32_t)nz * ED_SCAT_HASH_DIM + (uint32_t)nx];
            while (it >= 0) {
                const float *e = &t->hash_xzr[(uint32_t)it * 4u];
                float req = fmaxf(min_spacing, 0.85f * (r + e[2]));
                float ddx = x - e[0];
                float ddz = z - e[1];
                if (ddx * ddx + ddz * ddz < req * req) return true;
                it = t->hash_next[it];
            }
        }
    }
    return false;
}

uint32_t ed_terrain_stamp_scatter(EdTerrain *t, EdDocument *doc,
                                  float cx, float cz, bool erase) {
    if (!t || !t->initialized || !doc) return 0u;
    const float R = clampf_ed(t->params.radius_m, 0.8f, 45.0f);
    const float s = satf_ed(t->params.strength);
    if (s <= 1e-4f) return 0u;
    const float r_in = R * (1.0f - clampf_ed(t->params.falloff, 0.05f, 1.0f));
    const uint32_t ki = (uint32_t)t->params.scatter_kind < ED_SCAT_COUNT
                            ? (uint32_t)t->params.scatter_kind : 0u;
    const EdScatterPreset *pr = &t->params.presets[ki];
    uint32_t count = 0u;

    if (erase) {
        const bool all = t->params.erase_all_kinds;
        if (all || pr->uses_prop_pool) {
            uint32_t i = 0u;
            while (i < doc->prop_count) {
                const BowProp *p = &doc->props[i];
                if (p->kind == PROP_ARCH && t->params.lock_landmarks) { ++i; continue; }
                if (!all && p->kind != pr->prop_kind) { ++i; continue; }
                float d = hypotf(p->x - cx, p->z - cz);
                if (d <= R) {
                    float prob = satf_ed(s * fmaxf(brush_falloff_w(d, r_in, R), 0.25f) * 1.5f);
                    if (rand01_ed(&t->rng_state) <= prob) {
                        uint32_t last = doc->prop_count - 1u;
                        doc->props[i]       = doc->props[last];
                        doc->prop_uids[i]   = doc->prop_uids[last];
                        doc->prop_groups[i] = doc->prop_groups[last];
                        doc->prop_count--;
                        t->stroke_changed_props = true;
                        count++;
                        continue;
                    }
                }
                ++i;
            }
        }
        if (all || !pr->uses_prop_pool) {
            uint32_t i = 0u;
            while (i < doc->scatter_count) {
                const EdScatterInstGpu *si = &doc->scatter[i];
                if (!all && (si->kind_tint & 0xFFu) != ki) { ++i; continue; }
                float d = hypotf(si->pos_scale[0] - cx, si->pos_scale[2] - cz);
                if (d <= R) {
                    float prob = satf_ed(s * fmaxf(brush_falloff_w(d, r_in, R), 0.25f) * 1.5f);
                    if (rand01_ed(&t->rng_state) <= prob) {
                        doc->scatter[i] = doc->scatter[doc->scatter_count - 1u];
                        doc->scatter_count--;
                        t->stroke_changed_scatter = true;
                        count++;
                        continue;
                    }
                }
                ++i;
            }
        }
        return count;
    }

    /* Paint (Poisson-disk dart throwing). */
    hash_rebuild(t, doc, !pr->uses_prop_pool);
    float area_scale = (R / 6.0f) * (R / 6.0f);
    uint32_t darts = (uint32_t)ceilf(fmaxf(pr->density, 0.25f) * area_scale * fmaxf(s, 0.15f));
    if (darts < 1u) darts = 1u;
    if (darts > 128u) darts = 128u;

    const float smin = fminf(pr->scale_min, pr->scale_max);
    const float smax = fmaxf(pr->scale_min, pr->scale_max);

    for (uint32_t d_i = 0; d_i < darts; ++d_i) {
        if (pr->uses_prop_pool && doc->prop_count >= ED_MAX_PROPS) break;
        if (!pr->uses_prop_pool && doc->scatter_count >= ED_MAX_SCATTER) break;

        float rr = R * sqrtf(rand01_ed(&t->rng_state));
        float th = 2.0f * ED_PI_F * rand01_ed(&t->rng_state);
        float x = cx + cosf(th) * rr;
        float z = cz + sinf(th) * rr;
        if (fabsf(x) > ED_TERR_HALF_M - 4.0f || fabsf(z) > ED_TERR_HALF_M - 4.0f) continue;

        /* Respect brush falloff probabilistically. */
        float fw = brush_falloff_w(rr, r_in, R);
        if (rand01_ed(&t->rng_state) > fmaxf(fw, 0.05f)) continue;

        /* Landmark, platform & player-spawn guard. */
        if (t->params.lock_landmarks) {
            if (landmark_weight(doc, x, z, true) < 0.99f) continue;
            if (hypotf(x, z) < ED_TERR_SPAWN_GUARD_M) continue;
        }

        float y = ed_terrain_sample_height(t, x, z);
        if (y < pr->y_min || y > pr->y_max) continue;

        float n[4];
        ed_terrain_sample_normal(t, x, z, n);
        float slope_deg = acosf(satf_ed(n[1])) * (180.0f / ED_PI_F);
        if (slope_deg < pr->slope_min_deg || slope_deg > pr->slope_max_deg) continue;

        float sc = lerpf_ed(smin, smax, rand01_ed(&t->rng_state));
        float rad = pr->base_radius * sc;
        if (hash_has_neighbor(t, x, z, rad, fmaxf(pr->min_spacing, 0.1f))) continue;

        float yaw = 2.0f * ED_PI_F * rand01_ed(&t->rng_state);
        if (pr->uses_prop_pool) {
            uint32_t idx = doc->prop_count++;
            doc->props[idx] = (BowProp){
                .x = x, .y = y - pr->sink_m, .z = z,
                .scale = sc, .yaw = yaw, .kind = pr->prop_kind,
                .tint = rand01_ed(&t->rng_state), .radius = rad
            };
            doc->prop_uids[idx]   = ed_uid_alloc(doc);
            doc->prop_groups[idx] = 0ULL;
            t->stroke_changed_props = true;
            hash_insert(t, x, z, rad, 1.0f);
        } else {
            uint32_t idx = doc->scatter_count++;
            uint32_t seed8 = xorshift32_ed(&t->rng_state) & 0xFFu;
            uint32_t tint8 = xorshift32_ed(&t->rng_state) & 0xFFu;
            float al = satf_ed(pr->align_normal);
            doc->scatter[idx] = (EdScatterInstGpu){
                .pos_scale = { x, y - pr->sink_m, z, sc },
                .yaw_rad   = yaw,
                .tilt_x    = asinf(clampf_ed(n[2], -0.95f, 0.95f)) * al,
                .tilt_z    = -asinf(clampf_ed(n[0], -0.95f, 0.95f)) * al,
                .kind_tint = (ki & 0xFFu) | (seed8 << 8u) | (tint8 << 16u)
            };
            t->stroke_changed_scatter = true;
            hash_insert(t, x, z, rad, 0.0f);
        }
        count++;
    }
    return count;
}

uint32_t ed_terrain_reseat_props(const EdTerrain *t, EdDocument *doc,
                                 float wx0, float wz0, float wx1, float wz1,
                                 bool skip_arch) {
    if (!t || !t->initialized || !doc) return 0u;
    uint32_t moved = 0u;
    for (uint32_t i = 0; i < doc->prop_count; ++i) {
        BowProp *p = &doc->props[i];
        if (skip_arch && p->kind == PROP_ARCH) continue;
        if (p->x < wx0 || p->x > wx1 || p->z < wz0 || p->z > wz1) continue;
        float ny = ed_terrain_sample_height(t, p->x, p->z);
        if (fabsf(p->y - ny) > 1e-3f) {
            p->y = ny;
            moved++;
        }
    }
    return moved;
}

/* -------------------------------------------------------------------------- */
/* 6. Stroke Lifecycle & Undo Application                                     */
/* -------------------------------------------------------------------------- */

void ed_terrain_stroke_begin(EdTerrain *t, EdDocument *doc, const float hit_ws[4],
                             bool invert, bool shift_mod) {
    if (!t || !t->initialized || !hit_ws) return;
    free_stroke_snapshots(t);
    t->stroke_active          = true;
    t->stroke_tool            = t->params.tool;
    t->stroke_inverted        = invert;
    t->stroke_smooth_override = (t->params.tool == ED_BRUSH_SCULPT) && shift_mod;
    t->stroke_sculpt_mode     = t->stroke_smooth_override ? ED_SCULPT_SMOOTH : t->params.sculpt_mode;
    t->stroke_terr_dirty      = ed_terr_rect_empty();
    t->stroke_splat_dirty     = ed_terr_rect_empty();
    t->has_last_stamp         = false;
    t->accum_dist_m           = 0.0f;
    t->hold_accum_s           = 0.0f;
    t->stroke_changed_props   = false;
    t->stroke_changed_scatter = false;

    if (t->stroke_tool == ED_BRUSH_SCULPT &&
        t->stroke_sculpt_mode == ED_SCULPT_FLATTEN &&
        !t->params.lock_target_y) {
        t->params.target_y = hit_ws[1];
    }

    if (t->stroke_tool == ED_BRUSH_SCATTER && doc) {
        t->scat_before_prop_count = doc->prop_count;
        t->scat_before_scat_count = doc->scatter_count;
        if (doc->prop_count > 0u) {
            t->scat_before_props       = (BowProp *)malloc(sizeof(BowProp) * doc->prop_count);
            t->scat_before_prop_uids   = (uint64_t *)malloc(sizeof(uint64_t) * doc->prop_count);
            t->scat_before_prop_groups = (uint64_t *)malloc(sizeof(uint64_t) * doc->prop_count);
            if (t->scat_before_props)
                memcpy(t->scat_before_props, doc->props, sizeof(BowProp) * doc->prop_count);
            if (t->scat_before_prop_uids)
                memcpy(t->scat_before_prop_uids, doc->prop_uids, sizeof(uint64_t) * doc->prop_count);
            if (t->scat_before_prop_groups)
                memcpy(t->scat_before_prop_groups, doc->prop_groups, sizeof(uint64_t) * doc->prop_count);
        }
        if (doc->scatter_count > 0u) {
            t->scat_before_scat = (EdScatterInstGpu *)malloc(sizeof(EdScatterInstGpu) * doc->scatter_count);
            if (t->scat_before_scat)
                memcpy(t->scat_before_scat, doc->scatter, sizeof(EdScatterInstGpu) * doc->scatter_count);
        }
    }
}

static void emit_one_stamp(EdTerrain *t, EdDocument *doc, float x, float z,
                           float k_step, bool invert, bool shift_mod) {
    switch (t->stroke_tool) {
        case ED_BRUSH_SCULPT: {
            EdSculptMode m = shift_mod ? ED_SCULPT_SMOOTH : t->stroke_sculpt_mode;
            ed_terrain_stamp_sculpt(t, doc, x, z, k_step, m, invert);
            break;
        }
        case ED_BRUSH_PAINT: {
            bool clr = t->params.erase_mode || shift_mod || invert;
            ed_terrain_stamp_paint(t, x, z, k_step, t->params.swatch, clr);
            break;
        }
        case ED_BRUSH_SCATTER: {
            bool er = t->params.erase_mode || shift_mod || invert;
            (void)ed_terrain_stamp_scatter(t, doc, x, z, er);
            break;
        }
    }
}

void ed_terrain_stroke_update(EdTerrain *t, EdDocument *doc, EdHostBridge *host,
                              const float hit_ws[4], float dt,
                              bool invert, bool shift_mod) {
    if (!t || !t->initialized || !t->stroke_active || !hit_ws) return;
    const float clamped_dt = clampf_ed(dt, 0.0f, 0.05f);
    const float R = fmaxf(t->params.radius_m, 0.8f);
    const float ds = fmaxf(0.5f, 0.25f * R);
    const float hx = hit_ws[0];
    const float hz = hit_ws[2];

    EdTerrRect prev_terr = t->stroke_terr_dirty;
    uint32_t prev_srev = t->splat_rev;
    bool stamped = false;

    if (!t->has_last_stamp) {
        emit_one_stamp(t, doc, hx, hz, 0.04f, invert, shift_mod);
        t->last_stamp_xz[0] = hx;
        t->last_stamp_xz[1] = hz;
        t->has_last_stamp = true;
        stamped = true;
    } else {
        float dx = hx - t->last_stamp_xz[0];
        float dz = hz - t->last_stamp_xz[1];
        float dist = hypotf(dx, dz);
        if (dist >= ds) {
            int steps = (int)floorf(dist / ds);
            if (steps > 16) steps = 16;
            for (int i = 1; i <= steps; ++i) {
                float u = (float)i / (float)steps;
                emit_one_stamp(t, doc,
                               t->last_stamp_xz[0] + dx * u,
                               t->last_stamp_xz[1] + dz * u,
                               0.04f, invert, shift_mod);
            }
            t->last_stamp_xz[0] = hx;
            t->last_stamp_xz[1] = hz;
            t->hold_accum_s = 0.0f;
            stamped = true;
        } else if (clamped_dt > 0.0f) {
            if (t->stroke_tool == ED_BRUSH_SCATTER) {
                t->hold_accum_s += clamped_dt;
                if (t->hold_accum_s >= 0.12f) {
                    t->hold_accum_s = 0.0f;
                    emit_one_stamp(t, doc, hx, hz, 0.04f, invert, shift_mod);
                    stamped = true;
                }
            } else {
                emit_one_stamp(t, doc, hx, hz, clamped_dt, invert, shift_mod);
                stamped = true;
            }
        }
    }

    if (!stamped || !host) return;

    if (t->stroke_tool == ED_BRUSH_SCULPT &&
        !ed_terr_rect_is_empty(t->stroke_terr_dirty)) {
        (void)prev_terr;
        ed_terrain_notify_host(t, host, t->stroke_terr_dirty, false);
    } else if (t->stroke_tool == ED_BRUSH_PAINT && t->splat_rev != prev_srev) {
        if (host->upload_splat) {
            host->upload_splat(host->user, t->splat, ED_SPLAT_DIM, ED_SPLAT_LAYERS);
        }
    } else if (t->stroke_tool == ED_BRUSH_SCATTER && doc) {
        if (t->stroke_changed_props && host->upload_props) {
            host->upload_props(host->user, doc->props, doc->prop_count);
        }
        if (t->stroke_changed_scatter && host->upload_scatter) {
            host->upload_scatter(host->user, doc->scatter, doc->scatter_count);
        }
    }
}

bool ed_terrain_stroke_end(EdTerrain *t, EdDocument *doc, EdHostBridge *host) {
    if (!t || !t->initialized || !t->stroke_active) return false;
    bool pushed = false;

    if (t->stroke_tool == ED_BRUSH_SCULPT) {
        char lbl[24];
        snprintf(lbl, sizeof(lbl), "Sculpt %s", ed_terrain_sculpt_name(t->stroke_sculpt_mode));
        pushed = push_terr_tiles_undo(t, lbl);
        if (!ed_terr_rect_is_empty(t->stroke_terr_dirty)) {
            EdTerrRect dr = t->stroke_terr_dirty;
            uint32_t flags = ED_TERR_SYNC_HEIGHT_TEX | ED_TERR_SYNC_TERRAIN_SDF |
                             ED_TERR_SYNC_FLOW_FIELD | ED_TERR_SYNC_GRASS;
            if (doc && t->params.reseat_props) {
                float wx0 = -ED_TERR_HALF_M + (float)dr.x0 * ED_TERR_STEP_M - 1.0f;
                float wz0 = -ED_TERR_HALF_M + (float)dr.z0 * ED_TERR_STEP_M - 1.0f;
                float wx1 = -ED_TERR_HALF_M + (float)dr.x1 * ED_TERR_STEP_M + 1.0f;
                float wz1 = -ED_TERR_HALF_M + (float)dr.z1 * ED_TERR_STEP_M + 1.0f;
                if (ed_terrain_reseat_props(t, doc, wx0, wz0, wx1, wz1,
                                            t->params.lock_landmarks) > 0u) {
                    flags |= ED_TERR_SYNC_PROPS_BVH;
                    if (host && host->upload_props) {
                        host->upload_props(host->user, doc->props, doc->prop_count);
                    }
                }
            }
            queue_terr_sync(t, dr, flags);
            if (doc) ed_terrain_push_to_doc(t, doc);
            if (host) ed_terrain_notify_host(t, host, dr, true);
        }
    } else if (t->stroke_tool == ED_BRUSH_PAINT) {
        char lbl[24];
        snprintf(lbl, sizeof(lbl), "Paint %s",
                 ed_terrain_swatch_info(t->params.swatch)->short_name);
        pushed = push_splat_tiles_undo(t, lbl);
        if (!ed_terr_rect_is_empty(t->stroke_splat_dirty)) {
            queue_terr_sync(t, ed_terr_rect_empty(),
                            ED_TERR_SYNC_SPLAT_TEX | ED_TERR_SYNC_GRASS | ED_TERR_SYNC_FLOW_FIELD);
            if (doc) ed_terrain_push_to_doc(t, doc);
            if (host && host->upload_splat) {
                host->upload_splat(host->user, t->splat, ED_SPLAT_DIM, ED_SPLAT_LAYERS);
            }
        }
    } else if (t->stroke_tool == ED_BRUSH_SCATTER && doc) {
        bool cp = t->stroke_changed_props;
        bool cs = t->stroke_changed_scatter;
        if (cp || cs) {
            uint32_t blen = 0u, alen = 0u;
            uint8_t *bef = pack_scat_blob(cp, t->scat_before_props, t->scat_before_prop_uids,
                                          t->scat_before_prop_groups, t->scat_before_prop_count,
                                          cs, t->scat_before_scat, t->scat_before_scat_count,
                                          &blen);
            uint8_t *aft = pack_scat_blob(cp, doc->props, doc->prop_uids, doc->prop_groups,
                                          doc->prop_count, cs, doc->scatter, doc->scatter_count,
                                          &alen);
            if (bef && aft) {
                uint32_t dm = cp ? (ED_REBUILD_BVH | ED_REBUILD_OBSTACLES |
                                    ED_REBUILD_SDF | ED_REBUILD_FLOW | ED_REBUILD_TARGETS)
                                 : ED_REBUILD_NONE;
                pushed = ed_undo_push(ED_DOM_LEVEL, ED_OP_BLOB, "Scatter Stroke",
                                      (uint64_t)ED_TERR_UNDO_TAG_SCAT, 0ULL, dm,
                                      bef, blen, aft, alen);
            }
            free(bef);
            free(aft);

            uint32_t sf = 0u;
            if (cp) {
                sf |= ED_TERR_SYNC_PROPS_BVH | ED_TERR_SYNC_TERRAIN_SDF | ED_TERR_SYNC_FLOW_FIELD;
                if (host && host->upload_props) {
                    host->upload_props(host->user, doc->props, doc->prop_count);
                }
                if (host && host->world_handle != 0ULL) {
                    (void)bow_ed_props_replace(host->world_handle, doc->props, doc->prop_count);
                    (void)bow_ed_rebuild_dirty(host->world_handle,
                                               ED_REBUILD_BVH | ED_REBUILD_OBSTACLES |
                                               ED_REBUILD_SDF | ED_REBUILD_FLOW | ED_REBUILD_TARGETS);
                }
            }
            if (cs) {
                sf |= ED_TERR_SYNC_SCATTER;
                if (host && host->upload_scatter) {
                    host->upload_scatter(host->user, doc->scatter, doc->scatter_count);
                }
            }
            queue_terr_sync(t, ed_terr_rect_empty(), sf);
        }
    }

    free_stroke_snapshots(t);
    t->stroke_active = false;
    t->has_last_stamp = false;
    t->stroke_terr_dirty = ed_terr_rect_empty();
    t->stroke_splat_dirty = ed_terr_rect_empty();
    return pushed;
}

void ed_terrain_stroke_cancel(EdTerrain *t, EdDocument *doc, EdHostBridge *host) {
    if (!t || !t->initialized || !t->stroke_active) return;

    if (t->stroke_tool == ED_BRUSH_SCULPT) {
        EdTerrRect dr = ed_terr_rect_empty();
        for (uint32_t ti = 0; ti < ED_TERR_TILE_COUNT; ++ti) {
            if (!t->terr_tile_touched[ti] || !t->terr_tile_before[ti]) continue;
            uint32_t tx = ti % ED_TERR_TILES_X;
            uint32_t tz = ti / ED_TERR_TILES_X;
            copy_terr_tile_in(t->delta, tx, tz, t->terr_tile_before[ti]);
            uint16_t x0 = (uint16_t)(tx * ED_TERR_TILE);
            uint16_t z0 = (uint16_t)(tz * ED_TERR_TILE);
            uint16_t x1 = (uint16_t)fminf((float)(x0 + ED_TERR_TILE - 1u), (float)(ED_TERR_DIM - 1u));
            uint16_t z1 = (uint16_t)fminf((float)(z0 + ED_TERR_TILE - 1u), (float)(ED_TERR_DIM - 1u));
            dr = ed_terr_rect_union(dr, (EdTerrRect){ x0, z0, x1, z1 });
        }
        if (!ed_terr_rect_is_empty(dr)) {
            ed_terrain_recompute_vb_rect(t, dr);
            if (host) ed_terrain_notify_host(t, host, dr, false);
        }
    } else if (t->stroke_tool == ED_BRUSH_PAINT) {
        EdTerrRect sr = ed_terr_rect_empty();
        for (uint32_t ti = 0; ti < ED_SPLAT_TILE_COUNT; ++ti) {
            if (!t->splat_tile_touched[ti] || !t->splat_tile_before[ti]) continue;
            uint32_t tx = ti % ED_SPLAT_TILES_X;
            uint32_t tz = ti / ED_SPLAT_TILES_X;
            copy_splat_tile_in(t->splat, tx, tz, t->splat_tile_before[ti]);
            uint16_t x0 = (uint16_t)(tx * ED_SPLAT_TILE);
            uint16_t z0 = (uint16_t)(tz * ED_SPLAT_TILE);
            sr = ed_terr_rect_union(sr, (EdTerrRect){
                x0, z0, (uint16_t)(x0 + ED_SPLAT_TILE - 1u), (uint16_t)(z0 + ED_SPLAT_TILE - 1u)
            });
        }
        if (!ed_terr_rect_is_empty(sr)) {
            for (uint32_t i = 0; i < ED_RING_COUNT; ++i) {
                t->splat_slot_dirty[i] = ed_terr_rect_union(t->splat_slot_dirty[i], sr);
            }
            t->splat_rev++;
            if (host && host->upload_splat) {
                host->upload_splat(host->user, t->splat, ED_SPLAT_DIM, ED_SPLAT_LAYERS);
            }
        }
    } else if (t->stroke_tool == ED_BRUSH_SCATTER && doc) {
        if (t->stroke_changed_props) {
            uint32_t n = t->scat_before_prop_count;
            if (n > 0u && t->scat_before_props && t->scat_before_prop_uids && t->scat_before_prop_groups) {
                memcpy(doc->props, t->scat_before_props, sizeof(BowProp) * n);
                memcpy(doc->prop_uids, t->scat_before_prop_uids, sizeof(uint64_t) * n);
                memcpy(doc->prop_groups, t->scat_before_prop_groups, sizeof(uint64_t) * n);
            }
            doc->prop_count = n;
            if (host && host->upload_props) host->upload_props(host->user, doc->props, n);
        }
        if (t->stroke_changed_scatter) {
            uint32_t n = t->scat_before_scat_count;
            if (n > 0u && t->scat_before_scat) {
                memcpy(doc->scatter, t->scat_before_scat, sizeof(EdScatterInstGpu) * n);
            }
            doc->scatter_count = n;
            if (host && host->upload_scatter) host->upload_scatter(host->user, doc->scatter, n);
        }
    }

    free_stroke_snapshots(t);
    t->stroke_active = false;
    t->has_last_stamp = false;
    t->stroke_terr_dirty = ed_terr_rect_empty();
    t->stroke_splat_dirty = ed_terr_rect_empty();
}

bool ed_terrain_apply_undo(EdTerrain *t, EdDocument *doc, EdHostBridge *host,
                           const EdUndoEntry *e, const void *payload, uint32_t len) {
    if (!t || !t->initialized || !e || !payload) return false;

    if (e->op == ED_OP_TERR_TILE) {
        if (len < sizeof(EdTerrTileBlobHdr)) return false;
        EdTerrTileBlobHdr hdr;
        memcpy(&hdr, payload, sizeof(hdr));
        if (hdr.magic != ED_HMAP_MAGIC) return false;
        if (len < sizeof(hdr) + (size_t)hdr.tile_count * sizeof(EdTerrTileRec)) return false;
        const EdTerrTileRec *recs = (const EdTerrTileRec *)((const uint8_t *)payload + sizeof(hdr));
        EdTerrRect dr = ed_terr_rect_empty();
        for (uint32_t i = 0; i < hdr.tile_count; ++i) {
            uint32_t tx = recs[i].tx, tz = recs[i].tz;
            if (tx >= ED_TERR_TILES_X || tz >= ED_TERR_TILES_Z) continue;
            copy_terr_tile_in(t->delta, tx, tz, recs[i].delta);
            uint16_t x0 = (uint16_t)(tx * ED_TERR_TILE);
            uint16_t z0 = (uint16_t)(tz * ED_TERR_TILE);
            uint16_t x1 = (uint16_t)(x0 + ED_TERR_TILE - 1u < ED_TERR_DIM ? x0 + ED_TERR_TILE - 1u : ED_TERR_DIM - 1u);
            uint16_t z1 = (uint16_t)(z0 + ED_TERR_TILE - 1u < ED_TERR_DIM ? z0 + ED_TERR_TILE - 1u : ED_TERR_DIM - 1u);
            dr = ed_terr_rect_union(dr, (EdTerrRect){ x0, z0, x1, z1 });
        }
        if (!ed_terr_rect_is_empty(dr)) {
            ed_terrain_recompute_vb_rect(t, dr);
            queue_terr_sync(t, dr, ED_TERR_SYNC_HEIGHT_TEX | ED_TERR_SYNC_TERRAIN_SDF |
                                   ED_TERR_SYNC_FLOW_FIELD | ED_TERR_SYNC_GRASS);
            if (doc) ed_terrain_push_to_doc(t, doc);
            if (host) ed_terrain_notify_host(t, host, dr, true);
        }
        return true;
    }

    if (e->op == ED_OP_SPLAT) {
        if (len < sizeof(EdTerrTileBlobHdr)) return false;
        EdTerrTileBlobHdr hdr;
        memcpy(&hdr, payload, sizeof(hdr));
        if (hdr.magic != ED_SPLAT_MAGIC) return false;
        if (len < sizeof(hdr) + (size_t)hdr.tile_count * sizeof(EdSplatTileRec)) return false;
        const EdSplatTileRec *recs = (const EdSplatTileRec *)((const uint8_t *)payload + sizeof(hdr));
        EdTerrRect sr = ed_terr_rect_empty();
        for (uint32_t i = 0; i < hdr.tile_count; ++i) {
            uint32_t tx = recs[i].tx, tz = recs[i].tz;
            if (tx >= ED_SPLAT_TILES_X || tz >= ED_SPLAT_TILES_Z) continue;
            copy_splat_tile_in(t->splat, tx, tz, recs[i].rgba);
            uint16_t x0 = (uint16_t)(tx * ED_SPLAT_TILE);
            uint16_t z0 = (uint16_t)(tz * ED_SPLAT_TILE);
            sr = ed_terr_rect_union(sr, (EdTerrRect){
                x0, z0, (uint16_t)(x0 + ED_SPLAT_TILE - 1u), (uint16_t)(z0 + ED_SPLAT_TILE - 1u)
            });
        }
        if (!ed_terr_rect_is_empty(sr)) {
            for (uint32_t i = 0; i < ED_RING_COUNT; ++i) {
                t->splat_slot_dirty[i] = ed_terr_rect_union(t->splat_slot_dirty[i], sr);
            }
            t->splat_rev++;
            queue_terr_sync(t, ed_terr_rect_empty(),
                            ED_TERR_SYNC_SPLAT_TEX | ED_TERR_SYNC_GRASS | ED_TERR_SYNC_FLOW_FIELD);
            if (doc) ed_terrain_push_to_doc(t, doc);
            if (host && host->upload_splat) {
                host->upload_splat(host->user, t->splat, ED_SPLAT_DIM, ED_SPLAT_LAYERS);
            }
        }
        return true;
    }

    if (e->op == ED_OP_BLOB && doc && len >= sizeof(EdScatUndoHdr)) {
        EdScatUndoHdr h;
        memcpy(&h, payload, sizeof(h));
        if (h.tag != ED_TERR_UNDO_TAG_SCAT) return false;
        const uint8_t *p = (const uint8_t *)payload + sizeof(h);
        size_t rem = len - sizeof(h);
        if (h.flags & 1u) {
            if (h.prop_count > ED_MAX_PROPS) return false;
            size_t bp = (size_t)h.prop_count * sizeof(BowProp);
            size_t bu = (size_t)h.prop_count * sizeof(uint64_t);
            if (rem < bp + bu * 2u) return false;
            if (h.prop_count > 0u) {
                memcpy(doc->props, p, bp);
                memcpy(doc->prop_uids, p + bp, bu);
                memcpy(doc->prop_groups, p + bp + bu, bu);
            }
            doc->prop_count = h.prop_count;
            p += bp + bu * 2u;
            rem -= bp + bu * 2u;
            if (host && host->upload_props) host->upload_props(host->user, doc->props, doc->prop_count);
            if (host && host->world_handle != 0ULL) {
                (void)bow_ed_props_replace(host->world_handle, doc->props, doc->prop_count);
                (void)bow_ed_rebuild_dirty(host->world_handle,
                                           ED_REBUILD_BVH | ED_REBUILD_OBSTACLES |
                                           ED_REBUILD_SDF | ED_REBUILD_FLOW | ED_REBUILD_TARGETS);
            }
        }
        if (h.flags & 2u) {
            if (h.scat_count > ED_MAX_SCATTER) return false;
            size_t bs = (size_t)h.scat_count * sizeof(EdScatterInstGpu);
            if (rem < bs) return false;
            if (h.scat_count > 0u) memcpy(doc->scatter, p, bs);
            doc->scatter_count = h.scat_count;
            if (host && host->upload_scatter) host->upload_scatter(host->user, doc->scatter, doc->scatter_count);
        }
        return true;
    }

    return false;
}

/* -------------------------------------------------------------------------- */
/* 7. Stroke-End Dirty Flags, Staggered Sync & Brush GPU Uniforms             */
/* -------------------------------------------------------------------------- */

uint32_t ed_terrain_pending_sync_flags(const EdTerrain *t, EdTerrRect *out_rect) {
    if (!t || !t->initialized) {
        if (out_rect) *out_rect = ed_terr_rect_empty();
        return ED_TERR_SYNC_NONE;
    }
    if (out_rect) *out_rect = t->pending_sync_rect;
    return t->pending_sync_flags;
}

void ed_terrain_clear_sync_flags(EdTerrain *t, uint32_t mask) {
    if (!t || !t->initialized) return;
    t->pending_sync_flags &= ~mask;
    t->stagger_flags      &= ~mask;
    if ((t->pending_sync_flags & (ED_TERR_SYNC_HEIGHT_TEX | ED_TERR_SYNC_TERRAIN_SDF |
                                  ED_TERR_SYNC_FLOW_FIELD | ED_TERR_SYNC_WATER_BED |
                                  ED_TERR_SYNC_GRASS)) == 0u) {
        t->pending_sync_rect = ed_terr_rect_empty();
    }
    if (t->stagger_flags == 0u) t->stagger_phase = 0u;
}

uint32_t ed_terrain_pop_staggered_sync(EdTerrain *t, EdTerrRect *out_rect) {
    if (!t || !t->initialized || t->stagger_phase == 0u) {
        if (out_rect) *out_rect = ed_terr_rect_empty();
        return ED_TERR_SYNC_NONE;
    }
    if (out_rect) *out_rect = t->pending_sync_rect;
    uint32_t due = 0u;
    if (t->stagger_phase == 1u) {
        uint32_t m = ED_TERR_SYNC_HEIGHT_TEX | ED_TERR_SYNC_WATER_BED |
                     ED_TERR_SYNC_GRASS | ED_TERR_SYNC_PROPS_BVH |
                     ED_TERR_SYNC_SPLAT_TEX | ED_TERR_SYNC_SCATTER;
        due = t->stagger_flags & m;
        t->stagger_phase = 2u;
    } else if (t->stagger_phase == 2u) {
        due = t->stagger_flags & ED_TERR_SYNC_TERRAIN_SDF;
        t->stagger_phase = 3u;
    } else {
        due = t->stagger_flags & ED_TERR_SYNC_FLOW_FIELD;
        t->stagger_phase = 0u;
    }
    ed_terrain_clear_sync_flags(t, due);
    return due;
}

void ed_terrain_rect_to_tiles(EdTerrRect r, uint32_t *tx0, uint32_t *tz0,
                              uint32_t *tx1, uint32_t *tz1) {
    if (ed_terr_rect_is_empty(r)) {
        if (tx0) *tx0 = 0u;
        if (tz0) *tz0 = 0u;
        if (tx1) *tx1 = 0u;
        if (tz1) *tz1 = 0u;
        return;
    }
    uint32_t a = r.x0 / ED_TERR_TILE;
    uint32_t b = r.z0 / ED_TERR_TILE;
    uint32_t c = r.x1 / ED_TERR_TILE;
    uint32_t d = r.z1 / ED_TERR_TILE;
    if (c >= ED_TERR_TILES_X) c = ED_TERR_TILES_X - 1u;
    if (d >= ED_TERR_TILES_Z) d = ED_TERR_TILES_Z - 1u;
    if (tx0) *tx0 = a;
    if (tz0) *tz0 = b;
    if (tx1) *tx1 = c;
    if (tz1) *tz1 = d;
}

void ed_terrain_notify_host(EdTerrain *t, EdHostBridge *host,
                            EdTerrRect dirty_rect, bool stroke_ended) {
    if (!t || !t->initialized || !host || ed_terr_rect_is_empty(dirty_rect)) return;
    uint32_t tx0 = 0u, tz0 = 0u, tx1 = 0u, tz1 = 0u;
    ed_terrain_rect_to_tiles(dirty_rect, &tx0, &tz0, &tx1, &tz1);

    if (stroke_ended && host->world_handle != 0ULL) {
        float tile_buf[ED_TERR_TILE_VERTS];
        for (uint32_t tz = tz0; tz <= tz1; ++tz) {
            for (uint32_t tx = tx0; tx <= tx1; ++tx) {
                copy_terr_tile_out(t->delta, tx, tz, tile_buf);
                (void)bow_ed_terrain_patch(host->world_handle, tx, tz, tile_buf);
            }
        }
        (void)bow_ed_rebuild_dirty(host->world_handle,
                                   ED_REBUILD_TERRAIN | ED_REBUILD_SDF | ED_REBUILD_FLOW);
    }

    if (host->mark_terrain_dirty) {
        host->mark_terrain_dirty(host->user, tx0, tz0, tx1, tz1, stroke_ended);
    }
}

void ed_terrain_fill_brush_gpu(const EdTerrain *t, bool visible,
                               const float hit_ws[4], bool invert,
                               EdTerrainBrushGpu *out) {
    if (!out) return;
    memset(out, 0, sizeof(*out));
    if (!t || !t->initialized || !visible || !hit_ws) return;

    const EdBrushParams *p = &t->params;
    float r = (p->tool == ED_BRUSH_SCULPT)
                ? clampf_ed(p->radius_m, 2.0f, 45.0f)
                : clampf_ed(p->radius_m, 0.8f, 45.0f);
    float inner_frac = 1.0f - clampf_ed(p->falloff, 0.05f, 1.0f);
    float tgt_y = (p->tool == ED_BRUSH_SCULPT && p->sculpt_mode == ED_SCULPT_FLATTEN &&
                   (t->stroke_active || p->lock_target_y))
                    ? p->target_y : hit_ws[1];

    out->center_r[0] = hit_ws[0];
    out->center_r[1] = hit_ws[1];
    out->center_r[2] = hit_ws[2];
    out->center_r[3] = r;
    out->params[0]   = inner_frac;
    out->params[1]   = satf_ed(p->strength);
    out->params[2]   = tgt_y;
    out->params[3]   = clampf_ed(p->contour_step_m, 0.5f, 10.0f);

    uint32_t flags = ED_TERR_BF_VISIBLE;
    if (p->show_contours)  flags |= ED_TERR_BF_CONTOURS;
    if (p->lock_landmarks) flags |= ED_TERR_BF_LOCK_LAND;
    if (invert || (p->tool != ED_BRUSH_SCULPT && p->erase_mode)) {
        flags |= ED_TERR_BF_INVERT;
    }

    switch (p->tool) {
        case ED_BRUSH_SCULPT:
            out->col_outer = 0xFF22D3EEu; /* crisp cyan */
            out->col_inner = ED_COL_GOLD; /* golden-hour amber */
            out->layer_idx = (uint32_t)p->sculpt_mode;
            break;
        case ED_BRUSH_PAINT:
            flags |= ED_TERR_BF_PAINT;
            out->col_outer = ED_COL_GOLD;
            out->col_inner = ed_terrain_swatch_info(p->swatch)->color_argb;
            out->layer_idx = (uint32_t)p->swatch;
            break;
        case ED_BRUSH_SCATTER:
            flags |= ED_TERR_BF_SCATTER;
            out->col_outer = 0xFF4ADE80u; /* emerald-lime */
            out->col_inner = ED_COL_GOLD;
            out->layer_idx = (uint32_t)p->scatter_kind;
            break;
    }
    out->flags = flags;
}

/* -------------------------------------------------------------------------- */
/* 8. Binary Persistence (valley.hmap / valley.splat)                         */
/* -------------------------------------------------------------------------- */

bool ed_terrain_save_hmap(const EdTerrain *t, const char *path, uint32_t base_seed,
                          bool full_fsync, const char *backup_dir,
                          char *err, size_t err_cap) {
    if (!t || !t->initialized || !path) { write_err(err, err_cap, "invalid args"); return false; }
    const size_t data_sz = sizeof(float) * ED_TERR_VERT_COUNT;
    const size_t tot_sz  = sizeof(EdHmapHeader) + data_sz;
    uint8_t *buf = (uint8_t *)malloc(tot_sz);
    if (!buf) { write_err(err, err_cap, "oom"); return false; }

    float *dst = (float *)(buf + sizeof(EdHmapHeader));
    for (uint32_t i = 0; i < ED_TERR_VERT_COUNT; ++i) {
        dst[i] = clampf_ed(t->delta[i], ED_TERR_DELTA_MIN_M, ED_TERR_DELTA_MAX_M);
    }
    EdHmapHeader hdr = {
        .magic     = ED_HMAP_MAGIC,
        .version   = ED_HMAP_VERSION,
        .dim       = ED_TERR_DIM,
        .slices    = 1u,
        .base_seed = base_seed,
        .crc32     = ed_persist_crc32(dst, data_sz),
        .half_m    = ED_TERR_HALF_M,
        .reserved  = 0.0f
    };
    memcpy(buf, &hdr, sizeof(hdr));
    bool ok = ed_persist_write_atomic(path, buf, tot_sz, full_fsync, backup_dir, err, err_cap);
    free(buf);
    return ok;
}

bool ed_terrain_load_hmap(EdTerrain *t, const char *path, uint32_t expected_seed,
                          bool allow_seed_mismatch, char *err, size_t err_cap) {
    if (!t || !t->initialized || !path) { write_err(err, err_cap, "invalid args"); return false; }
    uint8_t *data = NULL;
    size_t len = 0u;
    if (!ed_persist_read_file(path, &data, &len) || !data) {
        write_err(err, err_cap, "failed to read hmap");
        return false;
    }
    const size_t data_sz = sizeof(float) * ED_TERR_VERT_COUNT;
    if (len != sizeof(EdHmapHeader) + data_sz) {
        free(data); write_err(err, err_cap, "hmap size mismatch"); return false;
    }
    EdHmapHeader hdr;
    memcpy(&hdr, data, sizeof(hdr));
    if (hdr.magic != ED_HMAP_MAGIC || hdr.version != ED_HMAP_VERSION ||
        hdr.dim != ED_TERR_DIM || hdr.slices != 1u) {
        free(data); write_err(err, err_cap, "hmap header invalid"); return false;
    }
    if (!allow_seed_mismatch && expected_seed != 0u && hdr.base_seed != expected_seed) {
        free(data); write_err(err, err_cap, "hmap base_seed mismatch"); return false;
    }
    const uint8_t *payload = data + sizeof(hdr);
    if (ed_persist_crc32(payload, data_sz) != hdr.crc32) {
        free(data); write_err(err, err_cap, "hmap crc32 mismatch"); return false;
    }
    memcpy(t->delta, payload, data_sz);
    free(data);

    EdTerrRect full = { 0u, 0u, (uint16_t)(ED_TERR_DIM - 1u), (uint16_t)(ED_TERR_DIM - 1u) };
    ed_terrain_recompute_vb_rect(t, full);
    queue_terr_sync(t, full, ED_TERR_SYNC_HEIGHT_TEX | ED_TERR_SYNC_TERRAIN_SDF |
                             ED_TERR_SYNC_FLOW_FIELD | ED_TERR_SYNC_GRASS);
    return true;
}

bool ed_terrain_save_splat(const EdTerrain *t, const char *path, uint32_t base_seed,
                           bool full_fsync, const char *backup_dir,
                           char *err, size_t err_cap) {
    if (!t || !t->initialized || !path) { write_err(err, err_cap, "invalid args"); return false; }
    const size_t tot_sz = sizeof(EdHmapHeader) + ED_SPLAT_TOTAL_BYTES;
    uint8_t *buf = (uint8_t *)malloc(tot_sz);
    if (!buf) { write_err(err, err_cap, "oom"); return false; }

    uint8_t *dst = buf + sizeof(EdHmapHeader);
    memcpy(dst, t->splat, ED_SPLAT_TOTAL_BYTES);
    EdHmapHeader hdr = {
        .magic     = ED_SPLAT_MAGIC,
        .version   = ED_HMAP_VERSION,
        .dim       = ED_SPLAT_DIM,
        .slices    = ED_SPLAT_LAYERS,
        .base_seed = base_seed,
        .crc32     = ed_persist_crc32(dst, ED_SPLAT_TOTAL_BYTES),
        .half_m    = ED_TERR_HALF_M,
        .reserved  = 0.0f
    };
    memcpy(buf, &hdr, sizeof(hdr));
    bool ok = ed_persist_write_atomic(path, buf, tot_sz, full_fsync, backup_dir, err, err_cap);
    free(buf);
    return ok;
}

bool ed_terrain_load_splat(EdTerrain *t, const char *path, uint32_t expected_seed,
                           bool allow_seed_mismatch, char *err, size_t err_cap) {
    if (!t || !t->initialized || !path) { write_err(err, err_cap, "invalid args"); return false; }
    uint8_t *data = NULL;
    size_t len = 0u;
    if (!ed_persist_read_file(path, &data, &len) || !data) {
        write_err(err, err_cap, "failed to read splat");
        return false;
    }
    if (len != sizeof(EdHmapHeader) + ED_SPLAT_TOTAL_BYTES) {
        free(data); write_err(err, err_cap, "splat size mismatch"); return false;
    }
    EdHmapHeader hdr;
    memcpy(&hdr, data, sizeof(hdr));
    if (hdr.magic != ED_SPLAT_MAGIC || hdr.version != ED_HMAP_VERSION ||
        hdr.dim != ED_SPLAT_DIM || hdr.slices != ED_SPLAT_LAYERS) {
        free(data); write_err(err, err_cap, "splat header invalid"); return false;
    }
    if (!allow_seed_mismatch && expected_seed != 0u && hdr.base_seed != expected_seed) {
        free(data); write_err(err, err_cap, "splat base_seed mismatch"); return false;
    }
    const uint8_t *payload = data + sizeof(hdr);
    if (ed_persist_crc32(payload, ED_SPLAT_TOTAL_BYTES) != hdr.crc32) {
        free(data); write_err(err, err_cap, "splat crc32 mismatch"); return false;
    }
    memcpy(t->splat, payload, ED_SPLAT_TOTAL_BYTES);
    free(data);

    EdTerrRect sfull = { 0u, 0u, (uint16_t)(ED_SPLAT_DIM - 1u), (uint16_t)(ED_SPLAT_DIM - 1u) };
    for (uint32_t i = 0; i < ED_RING_COUNT; ++i) {
        t->splat_slot_dirty[i] = sfull;
    }
    t->splat_rev++;
    queue_terr_sync(t, ed_terr_rect_empty(),
                    ED_TERR_SYNC_SPLAT_TEX | ED_TERR_SYNC_GRASS | ED_TERR_SYNC_FLOW_FIELD);
    return true;
}

/* -------------------------------------------------------------------------- */
/* 9. Metal 3.2 Helpers (VB Sync, Private Splat Blit & Conformal Brush PSO)   */
/* -------------------------------------------------------------------------- */

static id<MTLTexture>             g_splat_tex = nil;
static id<MTLBuffer>              g_splat_stage[ED_RING_COUNT] = { nil, nil, nil };
static id<MTLRenderPipelineState> g_brush_pso = nil;
static id<MTLDepthStencilState>   g_brush_dss = nil;

bool ed_terrain_sync_mtl_vb(EdTerrain *t, uint32_t slot, id<MTLBuffer> shared_vb) {
    if (!t || !shared_vb) return false;
    if (shared_vb.length < sizeof(EdTerrainVert) * (size_t)ED_TERR_VERT_COUNT) return false;
    EdTerrainVert *dst = (EdTerrainVert *)shared_vb.contents;
    if (!dst) return false;
    return ed_terrain_sync_vb_slot(t, slot, dst, ED_TERR_VERT_COUNT, NULL);
}

bool ed_terrain_splat_init_metal(id<MTLDevice> dev) {
    if (!dev) return false;
    ed_terrain_splat_shutdown_metal();

    MTLTextureDescriptor *td = [[MTLTextureDescriptor alloc] init];
    td.textureType = MTLTextureType2DArray;
    td.pixelFormat = MTLPixelFormatRGBA8Unorm;
    td.width       = ED_SPLAT_DIM;
    td.height      = ED_SPLAT_DIM;
    td.arrayLength = ED_SPLAT_LAYERS;
    td.mipmapLevelCount = 1u;
    td.storageMode = MTLStorageModePrivate;
    td.usage       = MTLTextureUsageShaderRead;
    g_splat_tex = [dev newTextureWithDescriptor:td];
    if (!g_splat_tex) return false;
    g_splat_tex.label = @"ed.terrain.splat";

    for (uint32_t i = 0; i < ED_RING_COUNT; ++i) {
        g_splat_stage[i] = [dev newBufferWithLength:ED_SPLAT_TOTAL_BYTES
                                            options:MTLResourceStorageModeShared];
        if (!g_splat_stage[i]) {
            ed_terrain_splat_shutdown_metal();
            return false;
        }
        g_splat_stage[i].label = @"ed.terrain.splat_stage";
    }
    return true;
}

id<MTLTexture> ed_terrain_splat_texture(void) {
    return g_splat_tex;
}

bool ed_terrain_splat_encode_upload(EdTerrain *t, id<MTLBlitCommandEncoder> blit,
                                    uint32_t slot) {
    if (!t || !t->initialized || !blit || !g_splat_tex) return false;
    slot %= ED_RING_COUNT;
    id<MTLBuffer> stage = g_splat_stage[slot];
    if (!stage) return false;
    EdTerrRect r = t->splat_slot_dirty[slot];
    if (ed_terr_rect_is_empty(r)) return false;

    const NSUInteger w = (NSUInteger)(r.x1 - r.x0 + 1u);
    const NSUInteger h = (NSUInteger)(r.z1 - r.z0 + 1u);
    /* 256-byte aligned row stride packed tightly at slice_off (<= ED_SPLAT_SLICE_BYTES). */
    const NSUInteger row_bpr = (w * 4u + 255u) & ~(NSUInteger)255u;
    uint8_t *dst = (uint8_t *)stage.contents;

    for (uint32_t s = 0; s < ED_SPLAT_LAYERS; ++s) {
        const size_t slice_off = (size_t)s * ED_SPLAT_SLICE_BYTES;
        for (uint32_t lz = 0; lz < (uint32_t)h; ++lz) {
            size_t src_row = slice_off + ((size_t)(r.z0 + lz) * ED_SPLAT_DIM + r.x0) * 4u;
            size_t dst_row = slice_off + (size_t)lz * (size_t)row_bpr;
            memcpy(dst + dst_row, t->splat + src_row, (size_t)w * 4u);
        }
        [blit copyFromBuffer:stage
                sourceOffset:(NSUInteger)slice_off
           sourceBytesPerRow:row_bpr
         sourceBytesPerImage:row_bpr * h
                  sourceSize:MTLSizeMake(w, h, 1u)
                   toTexture:g_splat_tex
            destinationSlice:(NSUInteger)s
            destinationLevel:0u
           destinationOrigin:MTLOriginMake(r.x0, r.z0, 0u)];
    }

    t->splat_slot_dirty[slot] = ed_terr_rect_empty();
    return true;
}

void ed_terrain_splat_shutdown_metal(void) {
    g_splat_tex = nil;
    for (uint32_t i = 0; i < ED_RING_COUNT; ++i) {
        g_splat_stage[i] = nil;
    }
}

bool ed_terrain_brush_init_metal(id<MTLDevice> dev, id<MTLLibrary> lib,
                                 MTLPixelFormat color_fmt, MTLPixelFormat depth_fmt) {
    if (!dev || !lib) return false;
    ed_terrain_brush_shutdown_metal();

    id<MTLFunction> vs = [lib newFunctionWithName:@"ed_terrain_brush_vs"];
    id<MTLFunction> fs = [lib newFunctionWithName:@"ed_terrain_brush_fs"];
    if (!vs || !fs) return false;

    MTLRenderPipelineDescriptor *pd = [[MTLRenderPipelineDescriptor alloc] init];
    pd.label = @"ed.terrain.brush";
    pd.vertexFunction = vs;
    pd.fragmentFunction = fs;
    pd.colorAttachments[0].pixelFormat = color_fmt;
    pd.colorAttachments[0].blendingEnabled = YES;
    /* Premultiplied linear RGBA blending onto BGRA8Unorm_sRGB (ed_anim_abi.h rule 5). */
    pd.colorAttachments[0].sourceRGBBlendFactor        = MTLBlendFactorOne;
    pd.colorAttachments[0].destinationRGBBlendFactor   = MTLBlendFactorOneMinusSourceAlpha;
    pd.colorAttachments[0].rgbBlendOperation           = MTLBlendOperationAdd;
    pd.colorAttachments[0].sourceAlphaBlendFactor      = MTLBlendFactorOne;
    pd.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    pd.colorAttachments[0].alphaBlendOperation         = MTLBlendOperationAdd;
    pd.depthAttachmentPixelFormat = depth_fmt;

    NSError *err = nil;
    g_brush_pso = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
    if (!g_brush_pso) {
        return false;
    }

    MTLDepthStencilDescriptor *dd = [[MTLDepthStencilDescriptor alloc] init];
    dd.depthCompareFunction = MTLCompareFunctionAlways;
    dd.depthWriteEnabled    = NO;
    g_brush_dss = [dev newDepthStencilStateWithDescriptor:dd];
    return g_brush_dss != nil;
}

void ed_terrain_brush_encode(id<MTLRenderCommandEncoder> enc,
                             const EdGizmoFrame *gframe,
                             const EdTerrainBrushGpu *brush,
                             id<MTLTexture> depth_tex) {
    if (!enc || !g_brush_pso || !g_brush_dss || !gframe || !brush || !depth_tex) return;
    if ((brush->flags & ED_TERR_BF_VISIBLE) == 0u || brush->center_r[3] <= 0.0f) return;

    [enc setRenderPipelineState:g_brush_pso];
    [enc setDepthStencilState:g_brush_dss];
    [enc setCullMode:MTLCullModeNone];
    [enc setFragmentBytes:gframe length:sizeof(EdGizmoFrame) atIndex:0u];
    [enc setFragmentBytes:brush  length:sizeof(EdTerrainBrushGpu) atIndex:1u];
    [enc setFragmentTexture:depth_tex atIndex:0u];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0u vertexCount:3u];
}

void ed_terrain_brush_shutdown_metal(void) {
    g_brush_pso = nil;
    g_brush_dss = nil;
}