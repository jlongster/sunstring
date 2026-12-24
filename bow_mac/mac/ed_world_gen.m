/*
 * bow — Procedural Terrain Erosion, Feature Stamps, Auto-Biome Splat Painter
 *       & Auto-Scatter Forest/Rocks (`ed_world_gen.m`)
 *
 * Compiled with: -std=c23 -fobjc-arc -O3 -Wall -Wextra -Werror
 */

#include "ed_world_gen.h"

#include <mach/mach_time.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define WG_PI_F      3.14159265358979323846f
#define WG_DEG2RAD_F (WG_PI_F / 180.0f)
#define WG_RAD2DEG_F (180.0f / WG_PI_F)
#define WG_SQRT2_F   1.41421356237309504880f

/* -------------------------------------------------------------------------- */
/* 1. Small Math, Timing, RNG & 2D Value Noise                                */
/* -------------------------------------------------------------------------- */

static inline float wg_clampf(float v, float lo, float hi) {
    return v < lo ? lo : (v > hi ? hi : v);
}

static inline int32_t wg_clampi(int32_t v, int32_t lo, int32_t hi) {
    return v < lo ? lo : (v > hi ? hi : v);
}

static inline float wg_satf(float v) {
    return wg_clampf(v, 0.0f, 1.0f);
}

static inline float wg_lerpf(float a, float b, float t) {
    return a + (b - a) * t;
}

static inline float wg_smoothstep(float e0, float e1, float x) {
    if (e1 <= e0) return x < e0 ? 0.0f : 1.0f;
    float t = wg_satf((x - e0) / (e1 - e0));
    return t * t * (3.0f - 2.0f * t);
}

static inline uint8_t wg_to_u8(float v) {
    int32_t iv = (int32_t)lrintf(wg_satf(v) * 255.0f);
    return (uint8_t)wg_clampi(iv, 0, 255);
}

static double wg_now_ms(void) {
    static mach_timebase_info_data_t tb = { 0u, 0u };
    if (tb.denom == 0u) {
        (void)mach_timebase_info(&tb);
        if (tb.denom == 0u) { tb.numer = 1u; tb.denom = 1u; }
    }
    uint64_t t = mach_absolute_time();
    return ((double)t * (double)tb.numer / (double)tb.denom) * 1e-6;
}

static inline uint32_t wg_pcg_next(uint32_t *state) {
    uint32_t x = *state;
    *state = x * 747796405u + 2891336453u;
    uint32_t w = ((x >> ((x >> 28u) + 4u)) ^ x) * 277803737u;
    return (w >> 22u) ^ w;
}

static inline float wg_rand01(uint32_t *state) {
    return (float)(wg_pcg_next(state) >> 8u) * (1.0f / 16777216.0f);
}

static inline float wg_hash2(int32_t ix, int32_t iz, uint32_t seed) {
    uint32_t h = (uint32_t)ix * 374761393u + (uint32_t)iz * 668265263u + seed * 1442695041u;
    h = (h ^ (h >> 13u)) * 1274126177u;
    h ^= h >> 16u;
    return (float)(h >> 8u) * (1.0f / 16777216.0f);
}

static float wg_noise2(float x, float z, uint32_t seed) {
    float fx = floorf(x);
    float fz = floorf(z);
    int32_t ix = (int32_t)fx;
    int32_t iz = (int32_t)fz;
    float ux = x - fx;
    float uz = z - fz;
    float sx = ux * ux * (3.0f - 2.0f * ux);
    float sz = uz * uz * (3.0f - 2.0f * uz);
    float a = wg_hash2(ix,      iz,      seed);
    float b = wg_hash2(ix + 1,  iz,      seed);
    float c = wg_hash2(ix,      iz + 1,  seed);
    float d = wg_hash2(ix + 1,  iz + 1,  seed);
    return wg_lerpf(wg_lerpf(a, b, sx), wg_lerpf(c, d, sx), sz);
}

static float wg_fbm2(float x, float z, uint32_t seed, int octaves) {
    float sum = 0.0f;
    float amp = 0.5f;
    float norm = 0.0f;
    float freq = 1.0f;
    for (int i = 0; i < octaves; ++i) {
        sum += amp * wg_noise2(x * freq, z * freq, seed + (uint32_t)i * 977u);
        norm += amp;
        amp *= 0.5f;
        freq *= 2.03f;
    }
    return norm > 0.0f ? (sum / norm) : 0.0f;
}

static float wg_ridged2(float x, float z, uint32_t seed, int octaves) {
    float sum = 0.0f;
    float amp = 0.5f;
    float norm = 0.0f;
    float freq = 1.0f;
    float weight = 1.0f;
    for (int i = 0; i < octaves; ++i) {
        float n = wg_noise2(x * freq, z * freq, seed + (uint32_t)i * 1301u);
        float r = 1.0f - fabsf(n * 2.0f - 1.0f);
        r = r * r * weight;
        weight = wg_clampf(r * 1.8f, 0.15f, 1.0f);
        sum += r * amp;
        norm += amp;
        amp *= 0.5f;
        freq *= 2.07f;
    }
    return norm > 0.0f ? (sum / norm) : 0.0f;
}

static inline float wg_clamp_delta(float base_h, float d) {
    d = wg_clampf(d, ED_TERR_DELTA_MIN_M, ED_TERR_DELTA_MAX_M);
    float tot = base_h + d;
    if (tot < ED_TERR_HEIGHT_MIN_M) d = ED_TERR_HEIGHT_MIN_M - base_h;
    if (tot > ED_TERR_HEIGHT_MAX_M) d = ED_TERR_HEIGHT_MAX_M - base_h;
    return wg_clampf(d, ED_TERR_DELTA_MIN_M, ED_TERR_DELTA_MAX_M);
}

/* -------------------------------------------------------------------------- */
/* 2. Metadata & Init                                                         */
/* -------------------------------------------------------------------------- */

static const char *const k_stamp_names[ED_WG_STAMP_COUNT] = {
    "Ridge",
    "Plateau",
    "Crater",
    "Mesa",
    "Valley Carve",
    "Smooth All",
    "Reset Deltas",
};

static const char *const k_biome_names[ED_WG_BIOME_COUNT] = {
    "Lush Alpine",
    "Scorched Eclipse",
    "Autumn Gold",
    "Frost-Kissed",
};

const char *ed_world_gen_stamp_name(EdWorldStampKind kind) {
    return (uint32_t)kind < ED_WG_STAMP_COUNT ? k_stamp_names[kind] : "Ridge";
}

const char *ed_world_gen_biome_name(EdWorldBiome biome) {
    return (uint32_t)biome < ED_WG_BIOME_COUNT ? k_biome_names[biome] : "Lush Alpine";
}

void ed_world_gen_init(EdWorldGen *wg, uint32_t seed) {
    if (!wg) return;
    memset(wg, 0, sizeof(*wg));
    wg->seed                    = seed ? seed : ED_WG_DEFAULT_SEED;
    wg->spawn_x                 = ED_WG_DEFAULT_SPAWN_X;
    wg->spawn_z                 = ED_WG_DEFAULT_SPAWN_Z;
    wg->spawn_guard_m           = ED_WG_DEFAULT_SPAWN_R;
    wg->protect_platforms       = true;
    wg->protect_spawn           = true;
    wg->protect_arch            = true;
    wg->reseat_props            = true;

    wg->droplets                = 5000;
    wg->droplet_steps           = 48;
    wg->erode_radius            = 2;
    wg->thermal_iters           = 10;
    wg->erode_strength          = 1.0f;
    wg->inertia                 = 0.15f;
    wg->sediment_cap            = 4.0f;
    wg->erode_rate              = 0.30f;
    wg->deposit_rate            = 0.30f;
    wg->evaporate               = 0.02f;
    wg->talus_deg               = 34.0f;
    wg->thermal_rate            = 0.35f;

    wg->stamp_kind              = ED_WG_STAMP_RIDGE;
    wg->biome                   = ED_WG_BIOME_LUSH_ALPINE;
    wg->stamp_radius_m          = 36.0f;
    wg->stamp_amp_m             = 10.0f;
    wg->stamp_x                 = 0.0f;
    wg->stamp_z                 = 0.0f;
    wg->stamp_yaw_deg           = 0.0f;

    wg->biome_strength          = 0.90f;
    wg->biome_moisture          = 0.50f;
    wg->biome_noise_scale       = 0.03f;
    wg->biome_snow_offset       = 0.0f;
    wg->biome_keep_path         = true;
    wg->biome_kill_grass        = true;

    wg->scatter_replace_natural = false;
    wg->scatter_avoid_corridor  = true;
    wg->scatter_density         = 0.55f;
    wg->scatter_min_spacing     = 4.5f;
    wg->scatter_slope_max_deg   = 30.0f;
    wg->scatter_radius_m        = 105.0f;
    wg->scatter_tree_ratio      = 0.65f;
    wg->scatter_max_count       = 160;

    snprintf(wg->last_status, sizeof(wg->last_status), "Ready");
}

/* -------------------------------------------------------------------------- */
/* 3. Undo & Sync Helpers (exact wire match with `ed_terrain.m`)              */
/* -------------------------------------------------------------------------- */

static bool wg_rect_overlaps_pond(EdTerrRect r) {
    if (ed_terr_rect_is_empty(r)) return false;
    float wx0 = -ED_TERR_HALF_M + (float)r.x0 * ED_TERR_STEP_M;
    float wx1 = -ED_TERR_HALF_M + (float)r.x1 * ED_TERR_STEP_M;
    float wz0 = -ED_TERR_HALF_M + (float)r.z0 * ED_TERR_STEP_M;
    float wz1 = -ED_TERR_HALF_M + (float)r.z1 * ED_TERR_STEP_M;
    return !(wx1 < ED_TERR_POND_X0 || wx0 > ED_TERR_POND_X1 ||
             wz1 < ED_TERR_POND_Z0 || wz0 > ED_TERR_POND_Z1);
}

static void wg_queue_sync(EdTerrain *t, EdTerrRect r, uint32_t flags) {
    if (!ed_terr_rect_is_empty(r)) {
        t->pending_sync_rect = ed_terr_rect_union(t->pending_sync_rect, r);
        if (wg_rect_overlaps_pond(r) && (flags & ED_TERR_SYNC_HEIGHT_TEX)) {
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

static void wg_copy_terr_tile(const float *delta, uint32_t tx, uint32_t tz,
                              float out[ED_TERR_TILE_VERTS]) {
    const uint32_t bx = tx * ED_TERR_TILE;
    const uint32_t bz = tz * ED_TERR_TILE;
    for (uint32_t lz = 0u; lz < ED_TERR_TILE; ++lz) {
        uint32_t gz = bz + lz;
        float *dst = out + lz * ED_TERR_TILE;
        if (gz >= ED_TERR_DIM) {
            memset(dst, 0, sizeof(float) * ED_TERR_TILE);
            continue;
        }
        const float *src = delta + gz * ED_TERR_DIM;
        for (uint32_t lx = 0u; lx < ED_TERR_TILE; ++lx) {
            uint32_t gx = bx + lx;
            dst[lx] = (gx < ED_TERR_DIM) ? src[gx] : 0.0f;
        }
    }
}

static void wg_copy_splat_tile(const uint8_t *splat, uint32_t tx, uint32_t tz,
                               uint8_t out[ED_SPLAT_TILE_BYTES]) {
    const uint32_t bx = tx * ED_SPLAT_TILE;
    const uint32_t bz = tz * ED_SPLAT_TILE;
    const size_t row_b  = ED_SPLAT_TILE * 4u;
    const size_t half_b = ED_SPLAT_TILE * ED_SPLAT_TILE * 4u;
    for (uint32_t s = 0u; s < ED_SPLAT_LAYERS; ++s) {
        const uint8_t *slice = splat + (size_t)s * ED_SPLAT_SLICE_BYTES;
        uint8_t *dst = out + (size_t)s * half_b;
        for (uint32_t lz = 0u; lz < ED_SPLAT_TILE; ++lz) {
            memcpy(dst + (size_t)lz * row_b,
                   slice + ((size_t)(bz + lz) * ED_SPLAT_DIM + bx) * 4u,
                   row_b);
        }
    }
}

/* Diffs `before_delta` vs `t->delta`, pushes `ED_OP_TERR_TILE` undo if requested,
 * recomputes VB/normals, optionally re-seats props, and notifies host. */
static uint32_t wg_commit_terr_delta(const EdWorldGen *wg, EdTerrain *t,
                                     const float *before_delta,
                                     EdDocument *doc, EdHostBridge *host,
                                     const char *label, bool push_undo) {
    uint8_t changed_mask[ED_TERR_TILE_COUNT];
    memset(changed_mask, 0, sizeof(changed_mask));
    uint32_t changed = 0u;
    EdTerrRect dirty = ed_terr_rect_empty();

    float tb[ED_TERR_TILE_VERTS];
    float ta[ED_TERR_TILE_VERTS];
    for (uint32_t tz = 0u; tz < ED_TERR_TILES_Z; ++tz) {
        for (uint32_t tx = 0u; tx < ED_TERR_TILES_X; ++tx) {
            wg_copy_terr_tile(before_delta, tx, tz, tb);
            wg_copy_terr_tile(t->delta,     tx, tz, ta);
            if (memcmp(tb, ta, sizeof(tb)) != 0) {
                changed_mask[tz * ED_TERR_TILES_X + tx] = 1u;
                changed++;
                uint16_t x0 = (uint16_t)(tx * ED_TERR_TILE);
                uint16_t z0 = (uint16_t)(tz * ED_TERR_TILE);
                uint16_t x1 = (uint16_t)((x0 + ED_TERR_TILE - 1u < ED_TERR_DIM)
                                         ? (x0 + ED_TERR_TILE - 1u) : (ED_TERR_DIM - 1u));
                uint16_t z1 = (uint16_t)((z0 + ED_TERR_TILE - 1u < ED_TERR_DIM)
                                         ? (z0 + ED_TERR_TILE - 1u) : (ED_TERR_DIM - 1u));
                dirty = ed_terr_rect_union(dirty, (EdTerrRect){ x0, z0, x1, z1 });
            }
        }
    }
    if (changed == 0u) return 0u;

    if (push_undo) {
        size_t blob_sz = sizeof(EdTerrTileBlobHdr) + (size_t)changed * sizeof(EdTerrTileRec);
        uint8_t *bef = (uint8_t *)malloc(blob_sz);
        uint8_t *aft = (uint8_t *)malloc(blob_sz);
        if (bef && aft) {
            EdTerrTileBlobHdr hdr = { ED_HMAP_MAGIC, changed, 0u, 0u };
            memcpy(bef, &hdr, sizeof(hdr));
            memcpy(aft, &hdr, sizeof(hdr));
            EdTerrTileRec *br = (EdTerrTileRec *)(bef + sizeof(hdr));
            EdTerrTileRec *ar = (EdTerrTileRec *)(aft + sizeof(hdr));
            uint32_t k = 0u;
            for (uint32_t ti = 0u; ti < ED_TERR_TILE_COUNT; ++ti) {
                if (!changed_mask[ti]) continue;
                uint32_t tx = ti % ED_TERR_TILES_X;
                uint32_t tz = ti / ED_TERR_TILES_X;
                br[k].tx = (uint16_t)tx; br[k].tz = (uint16_t)tz; br[k].pad0 = 0u;
                ar[k].tx = (uint16_t)tx; ar[k].tz = (uint16_t)tz; ar[k].pad0 = 0u;
                wg_copy_terr_tile(before_delta, tx, tz, br[k].delta);
                wg_copy_terr_tile(t->delta,     tx, tz, ar[k].delta);
                k++;
            }
            uint32_t dmask = ED_REBUILD_TERRAIN | ED_REBUILD_SDF | ED_REBUILD_FLOW;
            (void)ed_undo_push(ED_DOM_LEVEL, ED_OP_TERR_TILE, label,
                               0x54455252ULL, 0ULL, dmask,
                               bef, (uint32_t)blob_sz, aft, (uint32_t)blob_sz);
        }
        free(bef);
        free(aft);
    }

    ed_terrain_recompute_vb_rect(t, dirty);
    uint32_t sflags = ED_TERR_SYNC_HEIGHT_TEX | ED_TERR_SYNC_TERRAIN_SDF |
                      ED_TERR_SYNC_FLOW_FIELD | ED_TERR_SYNC_GRASS;
    if (wg && wg->reseat_props && doc) {
        float wx0 = -ED_TERR_HALF_M + (float)dirty.x0 * ED_TERR_STEP_M;
        float wz0 = -ED_TERR_HALF_M + (float)dirty.z0 * ED_TERR_STEP_M;
        float wx1 = -ED_TERR_HALF_M + (float)dirty.x1 * ED_TERR_STEP_M;
        float wz1 = -ED_TERR_HALF_M + (float)dirty.z1 * ED_TERR_STEP_M;
        if (ed_terrain_reseat_props(t, doc, wx0, wz0, wx1, wz1, wg->protect_arch) > 0u) {
            sflags |= ED_TERR_SYNC_PROPS_BVH;
            if (host && host->upload_props) {
                host->upload_props(host->user, doc->props, doc->prop_count);
            }
        }
    }
    wg_queue_sync(t, dirty, sflags);
    if (doc) ed_terrain_push_to_doc(t, doc);
    if (host) ed_terrain_notify_host(t, host, dirty, true);
    return changed;
}

static uint32_t wg_commit_splat(EdTerrain *t, const uint8_t *before_splat,
                                EdDocument *doc, EdHostBridge *host,
                                const char *label, bool push_undo) {
    uint8_t changed_mask[ED_SPLAT_TILE_COUNT];
    memset(changed_mask, 0, sizeof(changed_mask));
    uint32_t changed = 0u;
    EdTerrRect dirty = ed_terr_rect_empty();

    uint8_t tb[ED_SPLAT_TILE_BYTES];
    uint8_t ta[ED_SPLAT_TILE_BYTES];
    for (uint32_t tz = 0u; tz < ED_SPLAT_TILES_Z; ++tz) {
        for (uint32_t tx = 0u; tx < ED_SPLAT_TILES_X; ++tx) {
            wg_copy_splat_tile(before_splat, tx, tz, tb);
            wg_copy_splat_tile(t->splat,     tx, tz, ta);
            if (memcmp(tb, ta, sizeof(tb)) != 0) {
                changed_mask[tz * ED_SPLAT_TILES_X + tx] = 1u;
                changed++;
                uint16_t x0 = (uint16_t)(tx * ED_SPLAT_TILE);
                uint16_t z0 = (uint16_t)(tz * ED_SPLAT_TILE);
                dirty = ed_terr_rect_union(dirty, (EdTerrRect){
                    x0, z0,
                    (uint16_t)(x0 + ED_SPLAT_TILE - 1u),
                    (uint16_t)(z0 + ED_SPLAT_TILE - 1u)
                });
            }
        }
    }
    if (changed == 0u) return 0u;

    if (push_undo) {
        size_t blob_sz = sizeof(EdTerrTileBlobHdr) + (size_t)changed * sizeof(EdSplatTileRec);
        uint8_t *bef = (uint8_t *)malloc(blob_sz);
        uint8_t *aft = (uint8_t *)malloc(blob_sz);
        if (bef && aft) {
            EdTerrTileBlobHdr hdr = { ED_SPLAT_MAGIC, changed, 0u, 0u };
            memcpy(bef, &hdr, sizeof(hdr));
            memcpy(aft, &hdr, sizeof(hdr));
            EdSplatTileRec *br = (EdSplatTileRec *)(bef + sizeof(hdr));
            EdSplatTileRec *ar = (EdSplatTileRec *)(aft + sizeof(hdr));
            uint32_t k = 0u;
            for (uint32_t ti = 0u; ti < ED_SPLAT_TILE_COUNT; ++ti) {
                if (!changed_mask[ti]) continue;
                uint32_t tx = ti % ED_SPLAT_TILES_X;
                uint32_t tz = ti / ED_SPLAT_TILES_X;
                br[k].tx = (uint16_t)tx; br[k].tz = (uint16_t)tz; br[k].pad0 = 0u;
                ar[k].tx = (uint16_t)tx; ar[k].tz = (uint16_t)tz; ar[k].pad0 = 0u;
                wg_copy_splat_tile(before_splat, tx, tz, br[k].rgba);
                wg_copy_splat_tile(t->splat,     tx, tz, ar[k].rgba);
                k++;
            }
            (void)ed_undo_push(ED_DOM_LEVEL, ED_OP_SPLAT, label,
                               0x53504C54ULL, 0ULL, ED_REBUILD_FLOW,
                               bef, (uint32_t)blob_sz, aft, (uint32_t)blob_sz);
        }
        free(bef);
        free(aft);
    }

    for (uint32_t i = 0u; i < ED_RING_COUNT; ++i) {
        t->splat_slot_dirty[i] = ed_terr_rect_union(t->splat_slot_dirty[i], dirty);
    }
    t->splat_rev++;
    wg_queue_sync(t, ed_terr_rect_empty(),
                  ED_TERR_SYNC_SPLAT_TEX | ED_TERR_SYNC_GRASS | ED_TERR_SYNC_FLOW_FIELD);
    if (doc) ed_terrain_push_to_doc(t, doc);
    if (host && host->upload_splat) {
        host->upload_splat(host->user, t->splat, ED_SPLAT_DIM, ED_SPLAT_LAYERS);
    }
    return changed;
}

/* -------------------------------------------------------------------------- */
/* 4. Protection Mask                                                         */
/* -------------------------------------------------------------------------- */

void ed_world_gen_build_mask(const EdWorldGen *wg,
                             const BowPlatform *platforms, uint32_t platform_count,
                             float *out_mask) {
    if (!out_mask) return;
    const uint32_t D = ED_TERR_DIM;
    const bool p_plat  = wg ? wg->protect_platforms : true;
    const bool p_spawn = wg ? wg->protect_spawn     : true;
    const bool p_arch  = wg ? wg->protect_arch      : true;
    const float sx     = wg ? wg->spawn_x           : ED_WG_DEFAULT_SPAWN_X;
    const float sz     = wg ? wg->spawn_z           : ED_WG_DEFAULT_SPAWN_Z;
    const float sr_in  = wg ? fmaxf(wg->spawn_guard_m, 1.0f) : ED_WG_DEFAULT_SPAWN_R;
    const float sr_out = sr_in + 5.0f;
    const uint32_t pn  = (p_plat && platforms)
                         ? (platform_count > BOW_MAX_PLATFORMS ? BOW_MAX_PLATFORMS : platform_count)
                         : 0u;

    for (uint32_t iz = 0u; iz < D; ++iz) {
        float wz = -ED_TERR_HALF_M + (float)iz * ED_TERR_STEP_M;
        float *row = out_mask + iz * D;
        for (uint32_t ix = 0u; ix < D; ++ix) {
            float wx = -ED_TERR_HALF_M + (float)ix * ED_TERR_STEP_M;
            float w = 1.0f;

            /* Soft 2-cell border clamp to keep outer skirt anchored. */
            if (ix == 0u || iz == 0u || ix == D - 1u || iz == D - 1u) {
                row[ix] = 0.0f;
                continue;
            }
            if (p_arch) {
                float dx = wx - ED_TERR_ARCH_X;
                float dz = wz - ED_TERR_ARCH_Z;
                w *= wg_smoothstep(ED_TERR_ARCH_LOCK_IN_M, ED_TERR_ARCH_LOCK_OUT_M,
                                   sqrtf(dx * dx + dz * dz));
            }
            if (p_spawn && w > 0.0f) {
                float dx = wx - sx;
                float dz = wz - sz;
                w *= wg_smoothstep(sr_in, sr_out, sqrtf(dx * dx + dz * dz));
            }
            for (uint32_t i = 0u; i < pn && w > 0.0f; ++i) {
                const BowPlatform *p = &platforms[i];
                float ox = fabsf(wx - p->cx) - (p->hx + 1.0f);
                float oz = fabsf(wz - p->cz) - (p->hz + 1.0f);
                float od = ox > oz ? ox : oz;
                if (od <= 0.0f) { w = 0.0f; break; }
                if (od < 3.0f) w *= wg_smoothstep(0.0f, 3.0f, od);
            }
            row[ix] = w;
        }
    }
}

/* -------------------------------------------------------------------------- */
/* 5. Hydraulic-Droplet & Thermal Erosion Kernels                             */
/* -------------------------------------------------------------------------- */

typedef struct WgKernelTap {
    int32_t offset;
    float   weight;
} WgKernelTap;

static uint32_t wg_build_brush_kernel(int32_t r, WgKernelTap *out, uint32_t cap) {
    uint32_t n = 0u;
    float wsum = 0.0f;
    float rf = (float)r;
    for (int32_t dz = -r; dz <= r; ++dz) {
        for (int32_t dx = -r; dx <= r; ++dx) {
            float d2 = (float)(dx * dx + dz * dz);
            if (d2 >= rf * rf + 0.001f && r > 0) continue;
            float w = fmaxf(0.0f, rf - sqrtf(d2) + 0.25f);
            if (w <= 0.0f || n >= cap) continue;
            out[n].offset = dz * (int32_t)ED_TERR_DIM + dx;
            out[n].weight = w;
            wsum += w;
            n++;
        }
    }
    if (n == 0u && cap > 0u) {
        out[0] = (WgKernelTap){ 0, 1.0f };
        return 1u;
    }
    float inv = wsum > 1e-6f ? (1.0f / wsum) : 1.0f;
    for (uint32_t i = 0u; i < n; ++i) out[i].weight *= inv;
    return n;
}

static inline float wg_sample_h_grad(const float *h, float px, float pz,
                                     float *out_gx, float *out_gz) {
    const int32_t D = (int32_t)ED_TERR_DIM;
    int32_t ix = (int32_t)px;
    int32_t iz = (int32_t)pz;
    float u = px - (float)ix;
    float v = pz - (float)iz;
    int32_t idx = iz * D + ix;
    float h00 = h[idx];
    float h10 = h[idx + 1];
    float h01 = h[idx + D];
    float h11 = h[idx + D + 1];
    *out_gx = (h10 - h00) * (1.0f - v) + (h11 - h01) * v;
    *out_gz = (h01 - h00) * (1.0f - u) + (h11 - h10) * u;
    return (h00 * (1.0f - u) + h10 * u) * (1.0f - v) +
           (h01 * (1.0f - u) + h11 * u) * v;
}

static void wg_run_hydraulic(const EdWorldGen *wg, float *h, const float *mask) {
    const int32_t D = (int32_t)ED_TERR_DIM;
    const int32_t r = wg_clampi(wg->erode_radius, 1, 3);
    const int32_t n_drops = wg_clampi(wg->droplets, ED_WG_MIN_DROPLETS, ED_WG_MAX_DROPLETS);
    const int32_t max_steps = wg_clampi(wg->droplet_steps, 16, 96);
    const float str     = wg_clampf(wg->erode_strength, 0.1f, 2.0f);
    const float inertia = wg_clampf(wg->inertia, 0.0f, 0.8f);
    const float cap_k   = wg_clampf(wg->sediment_cap, 0.5f, 12.0f) * str;
    const float e_rate  = wg_clampf(wg->erode_rate, 0.05f, 0.9f) * str;
    const float d_rate  = wg_clampf(wg->deposit_rate, 0.05f, 0.9f);
    const float evap    = wg_clampf(wg->evaporate, 0.005f, 0.15f);
    const float min_cap = 0.01f;
    const float gravity = 4.0f;
    const float lo      = (float)(r + 1);
    const float hi      = (float)(D - 2 - r);
    const float span    = hi - lo;
    if (span <= 1.0f) return;

    WgKernelTap taps[49];
    uint32_t tap_n = wg_build_brush_kernel(r, taps, 49u);

    uint32_t rng = wg->seed ^ 0x9E3779B9u;
    if (rng == 0u) rng = 1u;

    for (int32_t d = 0; d < n_drops; ++d) {
        float px = lo + wg_rand01(&rng) * span;
        float pz = lo + wg_rand01(&rng) * span;
        float dx = 0.0f, dz = 0.0f;
        float speed = 1.0f;
        float water = 1.0f;
        float sed = 0.0f;

        for (int32_t step = 0; step < max_steps; ++step) {
            int32_t ix = (int32_t)px;
            int32_t iz = (int32_t)pz;
            float u = px - (float)ix;
            float v = pz - (float)iz;

            float gx = 0.0f, gz = 0.0f;
            float h_old = wg_sample_h_grad(h, px, pz, &gx, &gz);

            dx = dx * inertia - gx * (1.0f - inertia);
            dz = dz * inertia - gz * (1.0f - inertia);
            float len2 = dx * dx + dz * dz;
            if (len2 < 1e-10f) {
                float ang = wg_rand01(&rng) * (2.0f * WG_PI_F);
                dx = cosf(ang);
                dz = sinf(ang);
            } else {
                float inv = 1.0f / sqrtf(len2);
                dx *= inv;
                dz *= inv;
            }

            float nx = px + dx;
            float nz = pz + dz;
            if (nx < lo || nx >= hi || nz < lo || nz >= hi) break;

            float ngx = 0.0f, ngz = 0.0f;
            float h_new = wg_sample_h_grad(h, nx, nz, &ngx, &ngz);
            float dh = h_new - h_old;

            float cap = fmaxf(-dh * speed * water * cap_k, min_cap);
            int32_t base = iz * D + ix;

            if (sed > cap || dh > 0.0f) {
                float dep = (dh > 0.0f) ? fminf(dh, sed) : (sed - cap) * d_rate;
                sed -= dep;
                float w00 = (1.0f - u) * (1.0f - v);
                float w10 = u * (1.0f - v);
                float w01 = (1.0f - u) * v;
                float w11 = u * v;
                h[base]         += dep * w00 * mask[base];
                h[base + 1]     += dep * w10 * mask[base + 1];
                h[base + D]     += dep * w01 * mask[base + D];
                h[base + D + 1] += dep * w11 * mask[base + D + 1];
            } else {
                float amt = fminf((cap - sed) * e_rate, -dh);
                if (amt > 0.0f) {
                    float actual = 0.0f;
                    for (uint32_t k = 0u; k < tap_n; ++k) {
                        int32_t ti = base + taps[k].offset;
                        float ds = amt * taps[k].weight * mask[ti];
                        h[ti] -= ds;
                        actual += ds;
                    }
                    sed += actual;
                }
            }

            float sp2 = speed * speed - dh * gravity;
            speed = sp2 > 0.01f ? sqrtf(sp2) : 0.1f;
            if (speed > 8.0f) speed = 8.0f;
            water *= (1.0f - evap);
            if (water < 0.02f) break;
            px = nx;
            pz = nz;
        }
    }
}

static void wg_run_thermal(const EdWorldGen *wg, float *h, float *scratch, const float *mask) {
    const int32_t D = (int32_t)ED_TERR_DIM;
    const int32_t iters = wg_clampi(wg->thermal_iters, 1, ED_WG_MAX_THERMAL_ITERS);
    const float talus_rad = wg_clampf(wg->talus_deg, 15.0f, 60.0f) * WG_DEG2RAD_F;
    const float t_card = tanf(talus_rad) * ED_TERR_STEP_M;
    const float t_diag = t_card * WG_SQRT2_F;
    const float rate   = wg_clampf(wg->thermal_rate, 0.05f, 0.5f) *
                         wg_clampf(wg->erode_strength, 0.1f, 2.0f) * 0.5f;

    static const int32_t k_off[8] = {
        -1, 1, -(int32_t)ED_TERR_DIM, (int32_t)ED_TERR_DIM,
        -(int32_t)ED_TERR_DIM - 1, -(int32_t)ED_TERR_DIM + 1,
         (int32_t)ED_TERR_DIM - 1,  (int32_t)ED_TERR_DIM + 1
    };
    const float k_talus[8] = {
        t_card, t_card, t_card, t_card,
        t_diag, t_diag, t_diag, t_diag
    };

    for (int32_t it = 0; it < iters; ++it) {
        memcpy(scratch, h, sizeof(float) * ED_TERR_VERT_COUNT);
        for (int32_t iz = 1; iz < D - 1; ++iz) {
            int32_t row = iz * D;
            for (int32_t ix = 1; ix < D - 1; ++ix) {
                int32_t i = row + ix;
                float mi = mask[i];
                if (mi <= 1e-4f) continue;
                float hi = h[i];
                float ex[8];
                float d_max = 0.0f;
                float d_sum = 0.0f;
                for (int k = 0; k < 8; ++k) {
                    float e = (hi - h[i + k_off[k]]) - k_talus[k];
                    if (e > 0.0f) {
                        ex[k] = e;
                        d_sum += e;
                        if (e > d_max) d_max = e;
                    } else {
                        ex[k] = 0.0f;
                    }
                }
                if (d_max <= 0.0f || d_sum <= 1e-6f) continue;
                float move = rate * d_max * mi;
                float inv_sum = move / d_sum;
                float moved = 0.0f;
                for (int k = 0; k < 8; ++k) {
                    if (ex[k] <= 0.0f) continue;
                    int32_t ni = i + k_off[k];
                    float amt = ex[k] * inv_sum * mask[ni];
                    scratch[ni] += amt;
                    moved += amt;
                }
                scratch[i] -= moved;
            }
        }
        memcpy(h, scratch, sizeof(float) * ED_TERR_VERT_COUNT);
    }
}

static bool wg_erode_common(EdWorldGen *wg, EdTerrain *terr,
                            EdDocument *doc, EdHostBridge *host,
                            bool do_hydro, bool do_thermal,
                            const char *label, bool push_undo) {
    if (!wg || !terr || !terr->initialized) return false;
    double t0 = wg_now_ms();

    const size_t nbytes = sizeof(float) * ED_TERR_VERT_COUNT;
    float *before  = (float *)malloc(nbytes);
    float *work_h  = (float *)malloc(nbytes);
    float *scratch = do_thermal ? (float *)malloc(nbytes) : NULL;
    float *mask    = (float *)malloc(nbytes);
    if (!before || !work_h || !mask || (do_thermal && !scratch)) {
        free(before); free(work_h); free(scratch); free(mask);
        return false;
    }

    memcpy(before, terr->delta, nbytes);
    for (uint32_t i = 0u; i < ED_TERR_VERT_COUNT; ++i) {
        work_h[i] = terr->base_h[i] + terr->delta[i];
    }
    ed_world_gen_build_mask(wg, doc ? doc->platforms : NULL,
                            doc ? doc->platform_count : 0u, mask);

    if (do_hydro)   wg_run_hydraulic(wg, work_h, mask);
    if (do_thermal) wg_run_thermal(wg, work_h, scratch, mask);

    for (uint32_t i = 0u; i < ED_TERR_VERT_COUNT; ++i) {
        if (mask[i] <= 0.0f) {
            terr->delta[i] = before[i];
        } else {
            float nd = work_h[i] - terr->base_h[i];
            terr->delta[i] = wg_clamp_delta(terr->base_h[i], nd);
        }
    }

    uint32_t changed = wg_commit_terr_delta(wg, terr, before, doc, host, label, push_undo);
    free(before); free(work_h); free(scratch); free(mask);

    wg->last_op_ms = (float)(wg_now_ms() - t0);
    wg->last_changed_count = changed;
    snprintf(wg->last_status, sizeof(wg->last_status),
             "%s: %u tiles (%.1f ms)", label, changed, wg->last_op_ms);
    return changed > 0u;
}

bool ed_world_gen_erode_hydraulic(EdWorldGen *wg, EdTerrain *terr,
                                  EdDocument *doc, EdHostBridge *host,
                                  bool push_undo) {
    return wg_erode_common(wg, terr, doc, host, true, false, "Hydraulic Erode", push_undo);
}

bool ed_world_gen_erode_thermal(EdWorldGen *wg, EdTerrain *terr,
                                EdDocument *doc, EdHostBridge *host,
                                bool push_undo) {
    return wg_erode_common(wg, terr, doc, host, false, true, "Thermal Erode", push_undo);
}

bool ed_world_gen_erode_both(EdWorldGen *wg, EdTerrain *terr,
                             EdDocument *doc, EdHostBridge *host,
                             bool push_undo) {
    return wg_erode_common(wg, terr, doc, host, true, true, "Erode Terrain", push_undo);
}

/* -------------------------------------------------------------------------- */
/* 6. Terrain Feature Stamps                                                  */
/* -------------------------------------------------------------------------- */

bool ed_world_gen_apply_stamp(EdWorldGen *wg, EdWorldStampKind kind,
                              EdTerrain *terr, EdDocument *doc,
                              EdHostBridge *host, bool push_undo) {
    if (!wg || !terr || !terr->initialized) return false;
    double t0 = wg_now_ms();

    if (kind == ED_WG_STAMP_RESET_DELTAS) {
        if (!ed_terrain_has_delta(terr)) {
            wg->last_op_ms = (float)(wg_now_ms() - t0);
            wg->last_changed_count = 0u;
            snprintf(wg->last_status, sizeof(wg->last_status), "Deltas already flat");
            return false;
        }
        ed_terrain_reset_delta(terr, doc, push_undo);
        EdTerrRect full = { 0u, 0u, (uint16_t)(ED_TERR_DIM - 1u), (uint16_t)(ED_TERR_DIM - 1u) };
        if (wg->reseat_props && doc) {
            if (ed_terrain_reseat_props(terr, doc, -ED_TERR_HALF_M, -ED_TERR_HALF_M,
                                        ED_TERR_HALF_M, ED_TERR_HALF_M, wg->protect_arch) > 0u) {
                if (host && host->upload_props) {
                    host->upload_props(host->user, doc->props, doc->prop_count);
                }
            }
        }
        if (host) ed_terrain_notify_host(terr, host, full, true);
        wg->last_op_ms = (float)(wg_now_ms() - t0);
        wg->last_changed_count = ED_TERR_TILE_COUNT;
        snprintf(wg->last_status, sizeof(wg->last_status),
                 "Reset Deltas (%.1f ms)", wg->last_op_ms);
        return true;
    }

    const uint32_t D = ED_TERR_DIM;
    const size_t nbytes = sizeof(float) * ED_TERR_VERT_COUNT;
    float *before = (float *)malloc(nbytes);
    float *mask   = (float *)malloc(nbytes);
    if (!before || !mask) { free(before); free(mask); return false; }
    memcpy(before, terr->delta, nbytes);
    ed_world_gen_build_mask(wg, doc ? doc->platforms : NULL,
                            doc ? doc->platform_count : 0u, mask);

    const float R   = wg_clampf(wg->stamp_radius_m, 8.0f, 120.0f);
    const float amp = wg_clampf(wg->stamp_amp_m, 1.0f, 32.0f);
    const float cx  = wg_clampf(wg->stamp_x, -180.0f, 180.0f);
    const float cz  = wg_clampf(wg->stamp_z, -180.0f, 180.0f);
    const float yaw = wg->stamp_yaw_deg * WG_DEG2RAD_F;
    const float cy  = cosf(yaw);
    const float sy  = sinf(yaw);
    const uint32_t seed = wg->seed;

    if (kind == ED_WG_STAMP_SMOOTH_ALL) {
        float *cur = (float *)malloc(nbytes);
        float *nxt = (float *)malloc(nbytes);
        if (!cur || !nxt) { free(cur); free(nxt); free(before); free(mask); return false; }
        for (uint32_t i = 0u; i < ED_TERR_VERT_COUNT; ++i) {
            cur[i] = terr->base_h[i] + terr->delta[i];
        }
        const float blend = wg_clampf(amp / 16.0f, 0.15f, 1.0f);
        for (int it = 0; it < 3; ++it) {
            memcpy(nxt, cur, nbytes);
            for (uint32_t iz = 1u; iz < D - 1u; ++iz) {
                uint32_t row = iz * D;
                for (uint32_t ix = 1u; ix < D - 1u; ++ix) {
                    uint32_t i = row + ix;
                    float m = mask[i] * blend;
                    if (m <= 1e-4f) continue;
                    float avg = (cur[i] * 4.0f +
                                 (cur[i - 1u] + cur[i + 1u] + cur[i - D] + cur[i + D]) * 2.0f +
                                 (cur[i - D - 1u] + cur[i - D + 1u] +
                                  cur[i + D - 1u] + cur[i + D + 1u])) * (1.0f / 16.0f);
                    nxt[i] = wg_lerpf(cur[i], avg, m);
                }
            }
            memcpy(cur, nxt, nbytes);
        }
        for (uint32_t i = 0u; i < ED_TERR_VERT_COUNT; ++i) {
            if (mask[i] > 0.0f) {
                terr->delta[i] = wg_clamp_delta(terr->base_h[i], cur[i] - terr->base_h[i]);
            }
        }
        free(cur);
        free(nxt);
    } else {
        int32_t ix0 = wg_clampi((int32_t)floorf((cx - R * 1.35f + ED_TERR_HALF_M) / ED_TERR_STEP_M), 1, (int32_t)D - 2);
        int32_t iz0 = wg_clampi((int32_t)floorf((cz - R * 1.35f + ED_TERR_HALF_M) / ED_TERR_STEP_M), 1, (int32_t)D - 2);
        int32_t ix1 = wg_clampi((int32_t)ceilf ((cx + R * 1.35f + ED_TERR_HALF_M) / ED_TERR_STEP_M), 1, (int32_t)D - 2);
        int32_t iz1 = wg_clampi((int32_t)ceilf ((cz + R * 1.35f + ED_TERR_HALF_M) / ED_TERR_STEP_M), 1, (int32_t)D - 2);

        for (int32_t iz = iz0; iz <= iz1; ++iz) {
            float wz = -ED_TERR_HALF_M + (float)iz * ED_TERR_STEP_M;
            for (int32_t ix = ix0; ix <= ix1; ++ix) {
                uint32_t idx = (uint32_t)iz * D + (uint32_t)ix;
                float m = mask[idx];
                if (m <= 1e-4f) continue;

                float wx = -ED_TERR_HALF_M + (float)ix * ED_TERR_STEP_M;
                float dx = wx - cx;
                float dz = wz - cz;
                /* Local rotated coordinates normalized by R */
                float lx = (dx * cy + dz * sy) / R;
                float lz = (-dx * sy + dz * cy) / R;
                float rn = sqrtf(lx * lx + lz * lz);
                float dh = 0.0f;

                switch (kind) {
                    case ED_WG_STAMP_RIDGE: {
                        float env_x = 1.0f - wg_smoothstep(0.35f, 1.25f, fabsf(lx));
                        float spine = (wg_fbm2(lx * 1.8f + 3.1f, 0.5f, seed, 3) - 0.5f) * 0.35f;
                        float az = fabsf(lz - spine);
                        float env_z = 1.0f - wg_smoothstep(0.0f, 0.72f, az);
                        float crest = powf(fmaxf(0.0f, 1.0f - az / 0.72f), 1.35f);
                        float rg = wg_ridged2(wx * 0.045f, wz * 0.045f, seed ^ 0x51A7u, 3);
                        dh = amp * env_x * env_z * (0.55f * crest + 0.65f * rg * crest);
                        break;
                    }
                    case ED_WG_STAMP_PLATEAU: {
                        float warp = (wg_fbm2(wx * 0.035f, wz * 0.035f, seed, 3) - 0.5f) * 0.24f;
                        float rw = rn + warp;
                        float top = 1.0f - wg_smoothstep(0.48f, 1.0f, rw);
                        float micro = (wg_fbm2(wx * 0.08f, wz * 0.08f, seed + 17u, 2) - 0.5f) * 0.08f;
                        dh = amp * top * (1.0f + micro);
                        break;
                    }
                    case ED_WG_STAMP_CRATER: {
                        float warp = (wg_fbm2(wx * 0.04f, wz * 0.04f, seed, 3) - 0.5f) * 0.14f;
                        float rw = fmaxf(0.0f, rn + warp);
                        if (rw < 1.15f) {
                            /* Parabolic bowl inside 0.72, raised ejecta rim around 0.78 */
                            float bowl = (rw < 0.78f)
                                ? -(1.0f - (rw / 0.78f) * (rw / 0.78f)) * 0.85f
                                : 0.0f;
                            float dr = (rw - 0.78f) / 0.18f;
                            float rim = expf(-dr * dr) * 0.52f;
                            float out_fade = 1.0f - wg_smoothstep(0.92f, 1.15f, rw);
                            float jag = 0.85f + 0.30f * wg_noise2(wx * 0.09f, wz * 0.09f, seed + 31u);
                            dh = amp * (bowl + rim * jag) * out_fade;
                        }
                        break;
                    }
                    case ED_WG_STAMP_MESA: {
                        float warp = (wg_fbm2(wx * 0.04f, wz * 0.04f, seed, 3) - 0.5f) * 0.22f;
                        float rw = rn + warp;
                        float base = 1.0f - wg_smoothstep(0.42f, 0.98f, rw);
                        /* 3 crisp geological strata terraces */
                        float steps = 3.0f;
                        float s = base * steps;
                        float sf = floorf(s);
                        float frac = s - sf;
                        float terraced = (sf + wg_smoothstep(0.18f, 0.52f, frac)) / steps;
                        dh = amp * wg_lerpf(base, terraced, 0.72f);
                        break;
                    }
                    case ED_WG_STAMP_VALLEY_CARVE: {
                        float env_x = 1.0f - wg_smoothstep(0.45f, 1.25f, fabsf(lx));
                        float meander = (wg_fbm2(lx * 1.4f + 7.3f, 1.2f, seed, 3) - 0.5f) * 0.45f;
                        float az = fabsf(lz - meander);
                        float trough = 1.0f - wg_smoothstep(0.12f, 0.68f, az);
                        float rough = 0.88f + 0.24f * wg_noise2(wx * 0.06f, wz * 0.06f, seed + 53u);
                        dh = -amp * env_x * trough * rough;
                        break;
                    }
                    default:
                        break;
                }

                if (fabsf(dh) > 1e-5f) {
                    terr->delta[idx] = wg_clamp_delta(terr->base_h[idx], before[idx] + dh * m);
                }
            }
        }
    }

    char label[48];
    snprintf(label, sizeof(label), "Stamp %s", ed_world_gen_stamp_name(kind));
    uint32_t changed = wg_commit_terr_delta(wg, terr, before, doc, host, label, push_undo);
    free(before);
    free(mask);

    wg->last_op_ms = (float)(wg_now_ms() - t0);
    wg->last_changed_count = changed;
    snprintf(wg->last_status, sizeof(wg->last_status),
             "%s: %u tiles (%.1f ms)", label, changed, wg->last_op_ms);
    return changed > 0u;
}

/* -------------------------------------------------------------------------- */
/* 7. Auto-Biome Splat Painter (256x256x2 RGBA8Unorm)                         */
/* -------------------------------------------------------------------------- */

bool ed_world_gen_paint_biome(EdWorldGen *wg, EdWorldBiome biome,
                              EdTerrain *terr, EdDocument *doc,
                              EdHostBridge *host, bool push_undo) {
    if (!wg || !terr || !terr->initialized || !terr->splat) return false;
    double t0 = wg_now_ms();

    uint8_t *before = (uint8_t *)malloc(ED_SPLAT_TOTAL_BYTES);
    if (!before) return false;
    memcpy(before, terr->splat, ED_SPLAT_TOTAL_BYTES);

    const uint32_t D = ED_SPLAT_DIM;
    const float cell = ED_TERR_SPAN_M / (float)D;
    const float alpha = wg_satf(wg->biome_strength);
    const float moist_bias = wg_satf(wg->biome_moisture) - 0.5f;
    const float nscale = wg_clampf(wg->biome_noise_scale, 0.01f, 0.10f);
    const float snow_off = wg_clampf(wg->biome_snow_offset, -15.0f, 20.0f);
    const uint32_t seed = wg->seed;

    uint8_t *s0 = terr->splat;
    uint8_t *s1 = terr->splat + ED_SPLAT_SLICE_BYTES;

    for (uint32_t iz = 0u; iz < D; ++iz) {
        float wz = -ED_TERR_HALF_M + ((float)iz + 0.5f) * cell;
        for (uint32_t ix = 0u; ix < D; ++ix) {
            float wx = -ED_TERR_HALF_M + ((float)ix + 0.5f) * cell;
            float y = ed_terrain_sample_height(terr, wx, wz);
            float n[4] = { 0.0f, 1.0f, 0.0f, 0.0f };
            ed_terrain_sample_normal(terr, wx, wz, n);
            float slope_deg = acosf(wg_satf(n[1])) * WG_RAD2DEG_F;

            float n_macro = wg_fbm2(wx * nscale, wz * nscale, seed ^ 0xB10u, 3);
            float n_fine  = wg_noise2(wx * nscale * 3.1f, wz * nscale * 3.1f, seed + 409u);
            float jitter  = (n_macro - 0.5f) * 2.0f; /* [-1, 1] */

            /* Distance to Mirror Tarn pond center (-11, -6) drives shore moisture/sand. */
            float pdx = wx - (-11.0f);
            float pdz = wz - (-6.0f);
            float pdist = sqrtf(pdx * pdx + pdz * pdz);
            float pond_wet = 1.0f - wg_smoothstep(12.0f, 26.0f, pdist);
            float shore = fmaxf(1.0f - wg_smoothstep(0.3f, 1.6f, y + jitter * 0.35f),
                                pond_wet * (1.0f - wg_smoothstep(0.8f, 2.2f, y)));
            float moist = wg_satf(n_macro + moist_bias + pond_wet * 0.45f -
                                  wg_smoothstep(10.0f, 35.0f, y) * 0.25f);

            /* 6 PBR swatch weights: 0=grass, 1=dirt, 2=rock, 3=moss, 4=sand, 5=snow */
            float w[6] = { 0.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f };
            float gkill = 0.0f;

            switch (biome) {
                case ED_WG_BIOME_LUSH_ALPINE: {
                    float rock = wg_smoothstep(22.0f, 36.0f, slope_deg + jitter * 6.0f);
                    float snow = wg_smoothstep(20.0f + snow_off, 30.0f + snow_off,
                                               y + jitter * 5.0f) *
                                 (1.0f - wg_smoothstep(32.0f, 46.0f, slope_deg));
                    float moss = wg_smoothstep(0.52f, 0.80f, moist) * (1.0f - rock * 0.6f);
                    float dirt = wg_smoothstep(0.55f, 0.85f, 1.0f - moist) * 0.45f +
                                 wg_smoothstep(14.0f, 24.0f, slope_deg) * 0.3f;
                    w[0] = fmaxf(0.05f, 1.0f - rock - snow * 0.9f) * (0.75f + 0.35f * n_fine);
                    w[1] = dirt * (1.0f - snow);
                    w[2] = rock * 1.45f;
                    w[3] = moss * 0.75f * (1.0f - snow);
                    w[4] = shore * 1.25f * (1.0f - rock * 0.7f);
                    w[5] = snow * 1.6f;
                    gkill = fmaxf(rock * 0.95f, fmaxf(snow * 0.85f, shore * 0.75f));
                    break;
                }
                case ED_WG_BIOME_SCORCHED_ECLIPSE: {
                    float rock = wg_smoothstep(14.0f, 28.0f, slope_deg + jitter * 7.0f);
                    float ash_sand = wg_smoothstep(0.45f, 0.78f, 1.0f - moist) * 0.75f + shore * 0.9f;
                    float high_rock = wg_smoothstep(12.0f, 26.0f, y + jitter * 4.0f) * 0.8f;
                    w[0] = 0.04f * wg_smoothstep(0.65f, 0.95f, moist) * (1.0f - rock);
                    w[1] = (0.75f + 0.4f * n_fine) * (1.0f - rock * 0.5f);
                    w[2] = 0.45f + rock * 1.6f + high_rock;
                    w[3] = wg_smoothstep(0.70f, 0.95f, moist) * 0.25f * (1.0f - rock);
                    w[4] = ash_sand;
                    w[5] = 0.0f;
                    gkill = wg_satf(0.68f + rock * 0.32f + ash_sand * 0.25f - w[0]);
                    break;
                }
                case ED_WG_BIOME_AUTUMN_GOLD: {
                    float rock = wg_smoothstep(24.0f, 38.0f, slope_deg + jitter * 6.0f);
                    float snow = wg_smoothstep(30.0f + snow_off, 42.0f + snow_off,
                                               y + jitter * 5.0f) *
                                 (1.0f - wg_smoothstep(30.0f, 44.0f, slope_deg));
                    float moss = wg_smoothstep(0.42f, 0.72f, moist);
                    float dirt = 0.42f + 0.55f * wg_smoothstep(0.35f, 0.75f, n_fine);
                    w[0] = (0.65f + 0.35f * (1.0f - n_fine)) * (1.0f - rock);
                    w[1] = dirt * (1.0f - rock * 0.5f);
                    w[2] = rock * 1.5f;
                    w[3] = moss * 0.9f * (1.0f - rock * 0.6f);
                    w[4] = shore * 1.15f;
                    w[5] = snow * 1.2f;
                    gkill = fmaxf(rock * 0.9f, fmaxf(snow * 0.8f, shore * 0.7f));
                    break;
                }
                case ED_WG_BIOME_FROST_KISSED:
                default: {
                    float north = wg_satf(-n[2] * 0.5f + 0.5f); /* shaded north-facing */
                    float rock = wg_smoothstep(26.0f, 40.0f, slope_deg + jitter * 5.0f);
                    float snow = wg_smoothstep(4.5f + snow_off, 14.0f + snow_off,
                                               y + jitter * 6.0f + north * 4.5f) *
                                 (1.0f - wg_smoothstep(30.0f, 45.0f, slope_deg));
                    float drift = wg_smoothstep(0.48f, 0.78f, n_macro) * 0.55f * (1.0f - rock);
                    snow = wg_satf(fmaxf(snow, drift));
                    w[0] = 0.35f * (1.0f - snow) * (1.0f - rock);
                    w[1] = 0.25f * (1.0f - snow) * (1.0f - rock * 0.5f);
                    w[2] = rock * 1.65f + 0.12f;
                    w[3] = 0.45f * moist * (1.0f - snow * 0.85f) * (1.0f - rock * 0.5f);
                    w[4] = shore * 0.9f * (1.0f - snow * 0.5f);
                    w[5] = snow * 1.9f;
                    gkill = fmaxf(rock * 0.95f, snow * 0.78f);
                    break;
                }
            }

            if (wg->biome_keep_path) {
                float pf = wg_satf(bow_path_factor(wx, wz));
                if (pf > 0.01f) {
                    float keep = 1.0f - pf * 0.88f;
                    for (int k = 0; k < 6; ++k) w[k] *= keep;
                    w[1] += pf * 1.35f;
                    gkill = fmaxf(gkill, pf * 0.95f);
                }
            }

            float sum = w[0] + w[1] + w[2] + w[3] + w[4] + w[5];
            if (sum > 1e-6f) {
                float inv = 1.0f / sum;
                for (int k = 0; k < 6; ++k) w[k] *= inv;
            } else {
                w[0] = 1.0f;
            }

            size_t o = ((size_t)iz * D + ix) * 4u;
            s0[o + 0u] = wg_to_u8(w[0]);
            s0[o + 1u] = wg_to_u8(w[1]);
            s0[o + 2u] = wg_to_u8(w[2]);
            s0[o + 3u] = wg_to_u8(w[3]);
            s1[o + 0u] = wg_to_u8(w[4]);
            s1[o + 1u] = wg_to_u8(w[5]);
            s1[o + 2u] = wg_to_u8(alpha);
            s1[o + 3u] = wg->biome_kill_grass ? wg_to_u8(gkill * alpha) : 0u;
        }
    }

    char label[48];
    snprintf(label, sizeof(label), "Biome %s", ed_world_gen_biome_name(biome));
    uint32_t changed = wg_commit_splat(terr, before, doc, host, label, push_undo);
    free(before);

    wg->last_op_ms = (float)(wg_now_ms() - t0);
    wg->last_changed_count = changed;
    snprintf(wg->last_status, sizeof(wg->last_status),
             "%s: %u tiles (%.1f ms)", label, changed, wg->last_op_ms);
    return changed > 0u;
}

/* -------------------------------------------------------------------------- */
/* 8. Auto-Scatter Forest & Rocks                                             */
/* -------------------------------------------------------------------------- */

static bool wg_hits_platform(const BowPlatform *plats, uint32_t pn,
                             float x, float z, float pad) {
    for (uint32_t i = 0u; i < pn; ++i) {
        const BowPlatform *p = &plats[i];
        if (fabsf(x - p->cx) < (p->hx + pad) &&
            fabsf(z - p->cz) < (p->hz + pad)) {
            return true;
        }
    }
    return false;
}

static inline int32_t wg_hash_cell(float v) {
    float u = (v + ED_TERR_HALF_M) / ED_TERR_SPAN_M;
    return wg_clampi((int32_t)floorf(u * (float)ED_SCAT_HASH_DIM),
                     0, (int32_t)ED_SCAT_HASH_DIM - 1);
}

uint32_t ed_world_gen_scatter_props(const EdWorldGen *wg,
                                    const EdTerrain *terr,
                                    const BowPlatform *platforms, uint32_t platform_count,
                                    const BowProp *existing_props, uint32_t existing_count,
                                    BowProp *out_props, uint32_t max_out) {
    if (!wg || !terr || !terr->initialized || !out_props || max_out == 0u) return 0u;

    const uint32_t target = (uint32_t)wg_clampi(
        wg->scatter_max_count, 1, (int32_t)(max_out < ED_WG_MAX_SCATTER_OUT ? max_out : ED_WG_MAX_SCATTER_OUT));
    const float density     = wg_clampf(wg->scatter_density, 0.1f, 1.0f);
    const float min_space   = wg_clampf(wg->scatter_min_spacing, 1.5f, 16.0f);
    const float slope_max   = wg_clampf(wg->scatter_slope_max_deg, 5.0f, 55.0f);
    const float radius_m    = wg_clampf(wg->scatter_radius_m, 30.0f, 200.0f);
    const float tree_ratio  = wg_satf(wg->scatter_tree_ratio);
    const uint32_t pn       = platforms
                              ? (platform_count > BOW_MAX_PLATFORMS ? BOW_MAX_PLATFORMS : platform_count)
                              : 0u;
    const uint32_t en       = existing_props
                              ? (existing_count > ED_MAX_PROPS ? ED_MAX_PROPS : existing_count)
                              : 0u;

    const uint32_t cap = en + target;
    int32_t *head = (int32_t *)malloc(sizeof(int32_t) * ED_SCAT_HASH_CELLS);
    int32_t *next = (int32_t *)malloc(sizeof(int32_t) * cap);
    float   *xzr  = (float *)malloc(sizeof(float) * cap * 4u);
    if (!head || !next || !xzr) {
        free(head); free(next); free(xzr);
        return 0u;
    }
    for (uint32_t i = 0u; i < ED_SCAT_HASH_CELLS; ++i) head[i] = -1;

    uint32_t hcount = 0u;
    for (uint32_t i = 0u; i < en; ++i) {
        float x = existing_props[i].x;
        float z = existing_props[i].z;
        float r = fmaxf(existing_props[i].radius, 0.5f);
        int32_t c = wg_hash_cell(z) * (int32_t)ED_SCAT_HASH_DIM + wg_hash_cell(x);
        xzr[hcount * 4u + 0u] = x;
        xzr[hcount * 4u + 1u] = z;
        xzr[hcount * 4u + 2u] = r;
        xzr[hcount * 4u + 3u] = 0.0f;
        next[hcount] = head[c];
        head[c] = (int32_t)hcount;
        hcount++;
    }

    const float cell_m = ED_TERR_SPAN_M / (float)ED_SCAT_HASH_DIM;
    const uint32_t max_attempts = target * 28u + 256u;
    uint32_t rng = wg->seed ^ 0xA5A55A5Au;
    if (rng == 0u) rng = 1u;

    /* Biome-adjusted tree & autumn-birch weights */
    float eff_tree = tree_ratio;
    float birch_prob = 0.35f;
    if (wg->biome == ED_WG_BIOME_SCORCHED_ECLIPSE) {
        eff_tree *= 0.30f;
        birch_prob = 0.10f;
    } else if (wg->biome == ED_WG_BIOME_AUTUMN_GOLD) {
        birch_prob = 0.72f;
    } else if (wg->biome == ED_WG_BIOME_FROST_KISSED) {
        birch_prob = 0.12f;
    }

    uint32_t placed = 0u;
    for (uint32_t att = 0u; att < max_attempts && placed < target; ++att) {
        /* Uniform disk sampling in [0, radius_m] */
        float rr = sqrtf(wg_rand01(&rng)) * radius_m;
        float ang = wg_rand01(&rng) * (2.0f * WG_PI_F);
        float x = cosf(ang) * rr;
        float z = sinf(ang) * rr;

        /* Organic grove clustering via low-frequency fBM */
        float grove = wg_fbm2(x * 0.028f + 11.0f, z * 0.028f - 7.0f, wg->seed + 71u, 2);
        if (grove < (1.0f - density) * 0.65f) continue;

        /* Avoid pond basin & shoreline */
        if (x >= ED_TERR_POND_X0 - 2.0f && x <= ED_TERR_POND_X1 + 2.0f &&
            z >= ED_TERR_POND_Z0 - 2.0f && z <= ED_TERR_POND_Z1 + 2.0f) {
            continue;
        }
        /* Avoid Orrery Arch & spawn */
        float adx = x - ED_TERR_ARCH_X, adz = z - ED_TERR_ARCH_Z;
        if (adx * adx + adz * adz < (ED_TERR_ARCH_LOCK_OUT_M + 3.5f) * (ED_TERR_ARCH_LOCK_OUT_M + 3.5f)) {
            continue;
        }
        float sdx = x - wg->spawn_x, sdz = z - wg->spawn_z;
        float sguard = wg->spawn_guard_m + 2.5f;
        if (sdx * sdx + sdz * sdz < sguard * sguard) continue;

        /* Avoid path */
        if (bow_path_factor(x, z) > 0.12f) continue;

        float y = ed_terrain_sample_height(terr, x, z);
        if (y < 0.65f || y > 48.0f) continue;

        float slope = ed_terrain_sample_slope_deg(terr, x, z);
        bool want_tree = (wg_rand01(&rng) < eff_tree) && (slope <= slope_max) && (y < 32.0f);
        if (!want_tree && slope > slope_max + 10.0f) continue;

        /* Keep central spawn -> Orrery sightline corridor open */
        if (wg->scatter_avoid_corridor && z >= -56.0f && z <= 38.0f) {
            float half_w = want_tree ? 8.5f : 5.5f;
            if (fabsf(x) < half_w) continue;
        }

        uint32_t kind = PROP_PINE;
        float sc = 1.0f;
        float base_r = 1.0f;
        float sink = 0.12f;
        if (want_tree) {
            bool is_birch = wg_rand01(&rng) < birch_prob;
            kind   = is_birch ? PROP_AUTUMN : PROP_PINE;
            sc     = wg_lerpf(0.78f, 1.38f, wg_rand01(&rng));
            base_r = is_birch ? 0.95f : 1.05f;
            sink   = 0.18f;
        } else {
            bool is_boulder = wg_rand01(&rng) < 0.58f;
            kind   = is_boulder ? PROP_BOULDER : PROP_STONE;
            sc     = is_boulder ? wg_lerpf(0.75f, 1.85f, wg_rand01(&rng))
                                : wg_lerpf(0.65f, 1.35f, wg_rand01(&rng));
            base_r = is_boulder ? 1.25f : 0.65f;
            sink   = is_boulder ? 0.28f * sc : 0.12f * sc;
        }
        float rad = base_r * sc;

        if (wg_hits_platform(platforms, pn, x, z, rad + 2.2f)) continue;

        /* Spatial hash Poisson-disk spacing check */
        float req = want_tree ? min_space : fmaxf(min_space * 0.65f, 1.5f);
        int32_t span_c = (int32_t)ceilf((req + rad + 3.0f) / cell_m);
        int32_t cx = wg_hash_cell(x);
        int32_t cz = wg_hash_cell(z);
        bool blocked = false;
        for (int32_t gz = cz - span_c; gz <= cz + span_c && !blocked; ++gz) {
            if (gz < 0 || gz >= (int32_t)ED_SCAT_HASH_DIM) continue;
            for (int32_t gx = cx - span_c; gx <= cx + span_c && !blocked; ++gx) {
                if (gx < 0 || gx >= (int32_t)ED_SCAT_HASH_DIM) continue;
                int32_t cur = head[gz * (int32_t)ED_SCAT_HASH_DIM + gx];
                while (cur >= 0) {
                    float ox = xzr[(uint32_t)cur * 4u + 0u];
                    float oz = xzr[(uint32_t)cur * 4u + 1u];
                    float orad = xzr[(uint32_t)cur * 4u + 2u];
                    float md = fmaxf(req, rad + orad + 0.6f);
                    float ddx = x - ox, ddz = z - oz;
                    if (ddx * ddx + ddz * ddz < md * md) { blocked = true; break; }
                    cur = next[cur];
                }
            }
        }
        if (blocked) continue;

        out_props[placed++] = (BowProp){
            .x      = x,
            .y      = y - sink,
            .z      = z,
            .scale  = sc,
            .yaw    = wg_rand01(&rng) * (2.0f * WG_PI_F),
            .kind   = kind,
            .tint   = wg_rand01(&rng),
            .radius = rad,
        };

        int32_t c = cz * (int32_t)ED_SCAT_HASH_DIM + cx;
        xzr[hcount * 4u + 0u] = x;
        xzr[hcount * 4u + 1u] = z;
        xzr[hcount * 4u + 2u] = rad;
        xzr[hcount * 4u + 3u] = 0.0f;
        next[hcount] = head[c];
        head[c] = (int32_t)hcount;
        hcount++;
    }

    free(head);
    free(next);
    free(xzr);
    return placed;
}

typedef struct WgScatUndoHdr {
    uint32_t tag;        /* ED_TERR_UNDO_TAG_SCAT */
    uint32_t flags;      /* b0 = has_props */
    uint32_t prop_count;
    uint32_t scat_count;
} WgScatUndoHdr;

static uint8_t *wg_pack_props_undo(const BowProp *props, const uint64_t *uids,
                                   const uint64_t *groups, uint32_t pcnt,
                                   uint32_t *out_len) {
    size_t sz = sizeof(WgScatUndoHdr) +
                (size_t)pcnt * (sizeof(BowProp) + sizeof(uint64_t) * 2u);
    uint8_t *buf = (uint8_t *)malloc(sz);
    if (!buf) { *out_len = 0u; return NULL; }
    WgScatUndoHdr h = { ED_TERR_UNDO_TAG_SCAT, 1u, pcnt, 0u };
    uint8_t *p = buf;
    memcpy(p, &h, sizeof(h)); p += sizeof(h);
    if (pcnt > 0u) {
        size_t bp = (size_t)pcnt * sizeof(BowProp);
        size_t bu = (size_t)pcnt * sizeof(uint64_t);
        memcpy(p, props, bp);  p += bp;
        memcpy(p, uids, bu);   p += bu;
        memcpy(p, groups, bu);
    }
    *out_len = (uint32_t)sz;
    return buf;
}

uint32_t ed_world_gen_apply_scatter(EdWorldGen *wg, EdTerrain *terr,
                                    EdDocument *doc, EdHostBridge *host,
                                    bool push_undo) {
    if (!wg || !terr || !terr->initialized || !doc) return 0u;
    double t0 = wg_now_ms();

    uint32_t bef_len = 0u;
    uint8_t *bef_blob = push_undo
        ? wg_pack_props_undo(doc->props, doc->prop_uids, doc->prop_groups,
                             doc->prop_count, &bef_len)
        : NULL;

    if (wg->scatter_replace_natural) {
        uint32_t keep = 0u;
        for (uint32_t i = 0u; i < doc->prop_count; ++i) {
            uint32_t k = doc->props[i].kind;
            bool is_nat = (k == PROP_PINE || k == PROP_AUTUMN ||
                           k == PROP_BOULDER || k == PROP_STONE);
            if (!is_nat) {
                if (keep != i) {
                    doc->props[keep]       = doc->props[i];
                    doc->prop_uids[keep]   = doc->prop_uids[i];
                    doc->prop_groups[keep] = doc->prop_groups[i];
                }
                keep++;
            }
        }
        doc->prop_count = keep;
    }

    uint32_t avail = (doc->prop_count < ED_MAX_PROPS) ? (ED_MAX_PROPS - doc->prop_count) : 0u;
    uint32_t want = avail < ED_WG_MAX_SCATTER_OUT ? avail : ED_WG_MAX_SCATTER_OUT;
    BowProp *gen = want > 0u ? (BowProp *)malloc(sizeof(BowProp) * want) : NULL;
    uint32_t added = 0u;
    if (gen) {
        added = ed_world_gen_scatter_props(wg, terr,
                                           doc->platforms, doc->platform_count,
                                           doc->props, doc->prop_count,
                                           gen, want);
        for (uint32_t i = 0u; i < added; ++i) {
            uint32_t idx = doc->prop_count++;
            doc->props[idx]       = gen[i];
            doc->prop_uids[idx]   = ed_uid_alloc(doc);
            doc->prop_groups[idx] = 0ULL;
        }
        free(gen);
    }

    if (push_undo && bef_blob) {
        uint32_t aft_len = 0u;
        uint8_t *aft_blob = wg_pack_props_undo(doc->props, doc->prop_uids, doc->prop_groups,
                                               doc->prop_count, &aft_len);
        if (aft_blob && (bef_len != aft_len || memcmp(bef_blob, aft_blob, bef_len) != 0)) {
            (void)ed_undo_push(ED_DOM_LEVEL, ED_OP_BLOB, "Auto-Scatter Props",
                               0x53434154ULL, 0ULL,
                               ED_REBUILD_BVH | ED_REBUILD_OBSTACLES | ED_REBUILD_FLOW,
                               bef_blob, bef_len, aft_blob, aft_len);
        }
        free(aft_blob);
    }
    free(bef_blob);

    if (added > 0u || wg->scatter_replace_natural) {
        wg_queue_sync(terr, ed_terr_rect_empty(),
                      ED_TERR_SYNC_PROPS_BVH | ED_TERR_SYNC_FLOW_FIELD);
        if (host && host->upload_props) {
            host->upload_props(host->user, doc->props, doc->prop_count);
        }
    }

    wg->last_op_ms = (float)(wg_now_ms() - t0);
    wg->last_changed_count = added;
    snprintf(wg->last_status, sizeof(wg->last_status),
             "Scattered %u props (%.1f ms)", added, wg->last_op_ms);
    return added;
}

/* -------------------------------------------------------------------------- */
/* 9. Compact Immediate-Mode UI Panel                                         */
/* -------------------------------------------------------------------------- */

EdWorldGenAction ed_world_gen_draw_contents(EdWorldGen *wg, EdTerrain *terr,
                                            EdDocument *doc, EdHostBridge *host) {
    if (!wg) return ED_WG_ACT_NONE;
    EdWorldGenAction act = ED_WG_ACT_NONE;

    ed_ui_push_id_str("ed_world_gen");

    /* Shared seed & protection toggles */
    {
        static const float w_seed[2] = { 0.72f, 0.28f };
        ed_ui_row_begin(2, w_seed);
        int32_t s = (int32_t)(wg->seed & 0x7FFFFFFFu);
        if (ed_ui_drag_i32("Seed", &s, 1.0f, 1, 999999, (int32_t)ED_WG_DEFAULT_SEED) & ED_EDIT_CHANGED) {
            wg->seed = (uint32_t)(s > 0 ? s : 1);
        }
        if (ed_ui_button("Rand", ED_BTN_GHOST)) {
            uint32_t st = wg->seed ^ (uint32_t)(mach_absolute_time() & 0xFFFFFFFFu);
            wg->seed = (wg_pcg_next(&st) % 999998u) + 1u;
        }
        ed_ui_row_end();

        ed_ui_row_begin(2, NULL);
        ed_ui_checkbox("Protect Plats", &wg->protect_platforms);
        ed_ui_checkbox("Protect Spawn", &wg->protect_spawn);
        ed_ui_row_end();
    }

    /* 1. Erosion */
    if (ed_ui_section("Erosion", true)) {
        (void)ed_ui_slider_i32("Droplets", &wg->droplets, 2000, 8000, 5000);
        (void)ed_ui_slider_i32("Thermal It", &wg->thermal_iters, 1, 24, 10);
        (void)ed_ui_slider_f32("Talus deg", &wg->talus_deg, 15.0f, 60.0f, "%.0f", 34.0f);
        (void)ed_ui_slider_f32("Strength", &wg->erode_strength, 0.2f, 2.0f, "%.2f", 1.0f);

        static const float w3[3] = { 0.44f, 0.28f, 0.28f };
        ed_ui_row_begin(3, w3);
        if (ed_ui_button("Erode All", ED_BTN_PRIMARY) && terr) {
            if (ed_world_gen_erode_both(wg, terr, doc, host, true)) {
                act = ED_WG_ACT_ERODE_BOTH;
                ed_ui_toast(ED_TOAST_OK, "%s", wg->last_status);
            }
        }
        if (ed_ui_button("Hydro", ED_BTN_DEFAULT) && terr) {
            if (ed_world_gen_erode_hydraulic(wg, terr, doc, host, true)) {
                act = ED_WG_ACT_ERODE_HYDRO;
            }
        }
        if (ed_ui_button("Thermal", ED_BTN_DEFAULT) && terr) {
            if (ed_world_gen_erode_thermal(wg, terr, doc, host, true)) {
                act = ED_WG_ACT_ERODE_THERMAL;
            }
        }
        ed_ui_row_end();
    }

    /* 2. Feature Stamps */
    if (ed_ui_section("Feature Stamps", true)) {
        int sk = (int)wg->stamp_kind;
        if (ed_ui_dropdown("Stamp", &sk, k_stamp_names, (int)ED_WG_STAMP_COUNT)) {
            wg->stamp_kind = (EdWorldStampKind)wg_clampi(sk, 0, (int)ED_WG_STAMP_COUNT - 1);
        }
        (void)ed_ui_slider_f32("Radius m", &wg->stamp_radius_m, 8.0f, 120.0f, "%.0f", 36.0f);
        (void)ed_ui_slider_f32("Amp m", &wg->stamp_amp_m, 1.0f, 32.0f, "%.1f", 10.0f);
        ed_ui_row_begin(2, NULL);
        (void)ed_ui_drag_f32("X", &wg->stamp_x, 0.5f, -180.0f, 180.0f, "%.0f", 0.0f);
        (void)ed_ui_drag_f32("Z", &wg->stamp_z, 0.5f, -180.0f, 180.0f, "%.0f", 0.0f);
        ed_ui_row_end();
        (void)ed_ui_slider_f32("Yaw deg", &wg->stamp_yaw_deg, -180.0f, 180.0f, "%.0f", 0.0f);

        static const float w2[2] = { 0.65f, 0.35f };
        ed_ui_row_begin(2, w2);
        if (ed_ui_button("Apply Stamp", ED_BTN_PRIMARY) && terr) {
            if (ed_world_gen_apply_stamp(wg, wg->stamp_kind, terr, doc, host, true)) {
                act = (wg->stamp_kind == ED_WG_STAMP_RESET_DELTAS)
                      ? ED_WG_ACT_RESET_DELTAS : ED_WG_ACT_STAMP;
                ed_ui_toast(ED_TOAST_OK, "%s", wg->last_status);
            }
        }
        if (ed_ui_button("Reset", ED_BTN_DANGER) && terr) {
            if (ed_world_gen_apply_stamp(wg, ED_WG_STAMP_RESET_DELTAS, terr, doc, host, true)) {
                act = ED_WG_ACT_RESET_DELTAS;
                ed_ui_toast(ED_TOAST_INFO, "%s", wg->last_status);
            }
        }
        ed_ui_row_end();
    }

    /* 3. Auto-Biome Splat Painter */
    if (ed_ui_section("Auto-Biome Splat", true)) {
        int bk = (int)wg->biome;
        if (ed_ui_dropdown("Biome", &bk, k_biome_names, (int)ED_WG_BIOME_COUNT)) {
            wg->biome = (EdWorldBiome)wg_clampi(bk, 0, (int)ED_WG_BIOME_COUNT - 1);
        }
        (void)ed_ui_slider_f32("Blend", &wg->biome_strength, 0.0f, 1.0f, "%.2f", 0.90f);
        (void)ed_ui_slider_f32("Moisture", &wg->biome_moisture, 0.0f, 1.0f, "%.2f", 0.50f);
        (void)ed_ui_slider_f32("Snow Off", &wg->biome_snow_offset, -15.0f, 20.0f, "%.0f", 0.0f);
        ed_ui_row_begin(2, NULL);
        ed_ui_checkbox("Keep Path", &wg->biome_keep_path);
        ed_ui_checkbox("Kill Grass", &wg->biome_kill_grass);
        ed_ui_row_end();

        static const float w2[2] = { 0.65f, 0.35f };
        ed_ui_row_begin(2, w2);
        if (ed_ui_button("Paint Biome", ED_BTN_PRIMARY) && terr) {
            if (ed_world_gen_paint_biome(wg, wg->biome, terr, doc, host, true)) {
                act = ED_WG_ACT_PAINT_BIOME;
                ed_ui_toast(ED_TOAST_OK, "%s", wg->last_status);
            }
        }
        if (ed_ui_button("Clear", ED_BTN_GHOST) && terr) {
            if (ed_terrain_has_splat(terr)) {
                ed_terrain_clear_splat(terr, doc, true);
                if (host && host->upload_splat) {
                    host->upload_splat(host->user, terr->splat, ED_SPLAT_DIM, ED_SPLAT_LAYERS);
                }
                snprintf(wg->last_status, sizeof(wg->last_status), "Cleared splat");
                act = ED_WG_ACT_CLEAR_SPLAT;
            }
        }
        ed_ui_row_end();
    }

    /* 4. Auto-Scatter Forest & Rocks */
    if (ed_ui_section("Auto-Scatter", true)) {
        (void)ed_ui_slider_f32("Density", &wg->scatter_density, 0.1f, 1.0f, "%.2f", 0.55f);
        (void)ed_ui_slider_f32("Spacing m", &wg->scatter_min_spacing, 1.5f, 16.0f, "%.1f", 4.5f);
        (void)ed_ui_slider_f32("Max Slope", &wg->scatter_slope_max_deg, 5.0f, 55.0f, "%.0f", 30.0f);
        (void)ed_ui_slider_f32("Tree Mix", &wg->scatter_tree_ratio, 0.0f, 1.0f, "%.2f", 0.65f);
        (void)ed_ui_slider_i32("Count", &wg->scatter_max_count, 16, 512, 160);
        ed_ui_checkbox("Replace Natural Props", &wg->scatter_replace_natural);
        if (ed_ui_button("Scatter Forest & Rocks", ED_BTN_PRIMARY) && terr && doc) {
            uint32_t n = ed_world_gen_apply_scatter(wg, terr, doc, host, true);
            if (n > 0u || wg->scatter_replace_natural) {
                act = ED_WG_ACT_SCATTER;
                ed_ui_toast(ED_TOAST_OK, "%s", wg->last_status);
            }
        }
    }

    ed_ui_separator();
    ed_ui_label_fmt(ED_FONT_UI_SM, ED_COL_TEXT_MUTED, "%s", wg->last_status);

    ed_ui_pop_id();
    return act;
}

EdWorldGenAction ed_world_gen_draw_panel(EdWorldGen *wg, EdTerrain *terr,
                                         EdDocument *doc, EdHostBridge *host,
                                         EdRect rect) {
    EdWorldGenAction act = ED_WG_ACT_NONE;
    if (ed_ui_panel_begin("World Gen", rect, true)) {
        act = ed_world_gen_draw_contents(wg, terr, doc, host);
    }
    ed_ui_panel_end();
    return act;
}