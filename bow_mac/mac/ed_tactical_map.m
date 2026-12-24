/*
 * bow — Interactive 2D Top-Down Valley & Tactical Map (`ed_tactical_map.m`)
 *
 * Compiles cleanly under:
 *   clang -std=c23 -fobjc-arc -O3 -Wall -Wextra -Werror -I bow_mac/mac
 */

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include "ed_tactical_map.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* -------------------------------------------------------------------------- */
/* 1. Constants, Palette (0xAARRGGBB) & Default Solen Vale Landmarks          */
/* -------------------------------------------------------------------------- */

#define TMAP_PI                 3.14159265358979323846f
#define TMAP_DEG2RAD            (TMAP_PI / 180.0f)
#define TMAP_TEX_PIXELS         (ED_TMAP_TEX_DIM * ED_TMAP_TEX_DIM)
#define TMAP_TEX_BYTES          (TMAP_TEX_PIXELS * 4u)

#define TMAP_COL_BG             0xFF0D1014u
#define TMAP_COL_GRID           0x22FFFFFFu
#define TMAP_COL_GRID_AXIS      0x3DF0B24Cu
#define TMAP_COL_FLOW           0xB8F5D08Au
#define TMAP_COL_FLOW_FAST      0xE6FFD166u
#define TMAP_COL_PLAT_TOWER     0xCC8C7E6Cu
#define TMAP_COL_PLAT_TOWER_BD  0xFFF0D9B5u
#define TMAP_COL_PLAT_STEP      0xA86B6258u
#define TMAP_COL_PLAT_BRIDGE    0xC0A67C52u
#define TMAP_COL_PLAT_BRIDGE_BD 0xFFE6C396u
#define TMAP_COL_PLAT_PAD       0xD834D399u
#define TMAP_COL_PLAT_PAD_BD    0xFFA7F3D0u
#define TMAP_COL_BRAZIER        0xFFFF9F43u
#define TMAP_COL_SHRINE_BOUND   0xFFE11D48u
#define TMAP_COL_SHRINE_RITUAL  0xFFFB7185u
#define TMAP_COL_SHRINE_PURE    0xFFF0B24Cu
#define TMAP_COL_SHRINE_PURE_HI 0xFFFFE599u
#define TMAP_COL_RELIC_OPEN     0xFFFFE4A0u
#define TMAP_COL_RELIC_DISC     0xFFF59E0Bu
#define TMAP_COL_RELIC_DONE     0x806B7280u
#define TMAP_COL_LM_TEXT        0xDCE2E8F0u
#define TMAP_COL_LM_PIN         0xCCCBD5E1u
#define TMAP_COL_LM_WATER       0xCC93C5B8u
#define TMAP_COL_LM_SPAWN       0xFF4ADE80u
#define TMAP_COL_PLAYER         0xFFFFFFFFu
#define TMAP_COL_PLAYER_RING    0xFFF0B24Cu
#define TMAP_COL_CONE_RAY       0x99FFE599u
#define TMAP_COL_CONE_FILL      0x2EFFE599u
#define TMAP_COL_ED_CAM         0xFF5E9EFFu
#define TMAP_COL_ORRERY_RING    0xE6F0B24Cu
#define TMAP_COL_ORRERY_CORE    0xFF1A0B10u
#define TMAP_COL_ORRERY_SHOCK   0xCCFF6B4Au
#define TMAP_COL_CROSSHAIR      0x99FFFFFFu
#define TMAP_COL_LABEL_BG       0xB80D0F13u

static const EdTMapLandmark k_default_landmarks[] = {
    { "Mirror Tarn",    -11.0f,  -6.0f, 15.0f, ED_TMAP_LM_WATER,  0, 0, 0 },
    { "Fourth Ring",    -11.0f,  -6.0f,  8.2f, ED_TMAP_LM_RUIN,   0, 0, 0 },
    { "Eclipse Plinth", -30.6f,  28.4f,  0.0f, ED_TMAP_LM_RUIN,   0, 0, 0 },
    { "Meridian Arch",    0.0f, -48.0f,  0.0f, ED_TMAP_LM_ANCHOR, 0, 0, 0 },
    { "Spawn Overlook",   0.0f,  34.0f,  0.0f, ED_TMAP_LM_SPAWN,  0, 0, 0 },
};

static const char *const k_shrine_codes[BOW_MAX_SHRINES] = { "S1", "S2", "S3", "S4" };
static const char *const k_shrine_names[BOW_MAX_SHRINES] = {
    "Hearth-Cleat", "Ridge-Cleat", "Tarn-Cleat", "Spire-Cleat"
};

@interface BowEdTMapGpu : NSObject
@property (nonatomic, strong) id<MTLDevice>  device;
@property (nonatomic, strong) id<MTLTexture> tex;
@end

@implementation BowEdTMapGpu
@end

/* -------------------------------------------------------------------------- */
/* 2. Small Math Helpers                                                      */
/* -------------------------------------------------------------------------- */

static inline float tm_clampf(float v, float lo, float hi) {
    if (!isfinite(v)) return lo;
    return v < lo ? lo : (v > hi ? hi : v);
}

static inline float tm_lerpf(float a, float b, float t) {
    return a + (b - a) * t;
}

static inline float tm_smoothstep(float e0, float e1, float x) {
    float d = e1 - e0;
    float t = (fabsf(d) > 1e-6f) ? tm_clampf((x - e0) / d, 0.0f, 1.0f) : 0.0f;
    return t * t * (3.0f - 2.0f * t);
}

static inline uint8_t tm_to_u8(float v) {
    float c = tm_clampf(v, 0.0f, 1.0f);
    return (uint8_t)(c * 255.0f + 0.5f);
}

static inline uint32_t tm_with_alpha(uint32_t argb, float a01) {
    uint32_t a = (uint32_t)(tm_clampf(a01, 0.0f, 1.0f) * 255.0f + 0.5f);
    return (argb & 0x00FFFFFFu) | (a << 24u);
}

static inline BowEdTMapGpu *tm_gpu(const EdTacticalMap *m) {
    return (m && m->gpu_opaque) ? (__bridge BowEdTMapGpu *)m->gpu_opaque : nil;
}

static inline float tm_sample_h(const EdTacticalMap *m, float wx, float wz) {
    float h = (m && m->height_fn) ? m->height_fn(wx, wz, m->sample_user)
                                  : bow_terrain_height(wx, wz);
    return isfinite(h) ? h : 0.0f;
}

static inline float tm_sample_path(const EdTacticalMap *m, float wx, float wz) {
    float p = (m && m->path_fn) ? m->path_fn(wx, wz, m->sample_user)
                                : bow_path_factor(wx, wz);
    return tm_clampf(p, 0.0f, 1.0f);
}

static void tm_clamp_view(EdTacticalMap *m) {
    m->zoom = tm_clampf(m->zoom, ED_TMAP_MIN_ZOOM, ED_TMAP_MAX_ZOOM);
    float vis_half = ED_TMAP_WORLD_HALF / m->zoom;
    float max_off = fmaxf(0.0f, ED_TMAP_WORLD_HALF - vis_half);
    m->center_x = tm_clampf(m->center_x, -max_off, max_off);
    m->center_z = tm_clampf(m->center_z, -max_off, max_off);
}

static uint32_t tm_hash_blocking_platforms(const EdTMapScene *scene) {
    if (!scene || !scene->platforms || scene->platform_count == 0u) return 0u;
    uint32_t h = 2166136261u;
    uint32_t n = scene->platform_count;
    if (n > BOW_MAX_PLATFORMS) n = BOW_MAX_PLATFORMS;
    for (uint32_t i = 0u; i < n; ++i) {
        const BowPlatform *p = &scene->platforms[i];
        if ((p->flags & PLAT_FLAG_BLOCK_CREATURES) == 0u) continue;
        uint32_t bx = 0u, bz = 0u, bhx = 0u, bhz = 0u;
        memcpy(&bx, &p->cx, 4u);
        memcpy(&bz, &p->cz, 4u);
        memcpy(&bhx, &p->hx, 4u);
        memcpy(&bhz, &p->hz, 4u);
        h = (h ^ bx) * 16777619u;
        h = (h ^ bz) * 16777619u;
        h = (h ^ bhx) * 16777619u;
        h = (h ^ bhz) * 16777619u;
    }
    return h;
}

/* -------------------------------------------------------------------------- */
/* 3. Cached 256x256 Terrain & Optional SDF Obstacle Texture Baking           */
/* -------------------------------------------------------------------------- */

static bool tm_bake_base_cpu(EdTacticalMap *m, float water_y) {
    if (!m->base_rgba) {
        m->base_rgba = (uint8_t *)malloc(TMAP_TEX_BYTES);
    }
    if (!m->base_h) {
        m->base_h = (float *)malloc(TMAP_TEX_PIXELS * sizeof(float));
    }
    if (!m->base_rgba || !m->base_h) return false;

    const uint32_t dim = ED_TMAP_TEX_DIM;
    const float inv_dim = 1.0f / (float)dim;
    const float step_m = ED_TMAP_WORLD_SIZE * inv_dim; /* 1.0 m/texel */

    /* Pass 1: sample heightfield once over [-128, +128] m (row 0 = -Z / North). */
    for (uint32_t tz = 0u; tz < dim; ++tz) {
        float wz = -ED_TMAP_WORLD_HALF + ((float)tz + 0.5f) * step_m;
        float *row = m->base_h + (size_t)tz * dim;
        for (uint32_t tx = 0u; tx < dim; ++tx) {
            float wx = -ED_TMAP_WORLD_HALF + ((float)tx + 0.5f) * step_m;
            row[tx] = tm_sample_h(m, wx, wz);
        }
    }

    /* Pass 2: shade elevation, NW hillshade, pond, worn path, and contours (sRGB). */
    const float lx = -0.58f, ly = 0.68f, lz = -0.45f; /* warm NW golden-hour key */
    for (uint32_t tz = 0u; tz < dim; ++tz) {
        float wz = -ED_TMAP_WORLD_HALF + ((float)tz + 0.5f) * step_m;
        uint32_t tz0 = (tz > 0u) ? (tz - 1u) : 0u;
        uint32_t tz1 = (tz + 1u < dim) ? (tz + 1u) : (dim - 1u);
        for (uint32_t tx = 0u; tx < dim; ++tx) {
            float wx = -ED_TMAP_WORLD_HALF + ((float)tx + 0.5f) * step_m;
            uint32_t tx0 = (tx > 0u) ? (tx - 1u) : 0u;
            uint32_t tx1 = (tx + 1u < dim) ? (tx + 1u) : (dim - 1u);

            size_t idx = (size_t)tz * dim + tx;
            float h  = m->base_h[idx];
            float hx = (m->base_h[(size_t)tz * dim + tx1] - m->base_h[(size_t)tz * dim + tx0])
                       / ((float)(tx1 - tx0) * step_m);
            float hz = (m->base_h[(size_t)tz1 * dim + tx] - m->base_h[(size_t)tz0 * dim + tx])
                       / ((float)(tz1 - tz0) * step_m);

            float nx = -hx, ny = 1.0f, nz = -hz;
            float inv_n = 1.0f / sqrtf(nx * nx + ny * ny + nz * nz);
            nx *= inv_n; ny *= inv_n; nz *= inv_n;
            float ndl = tm_clampf(nx * lx + ny * ly + nz * lz, 0.0f, 1.0f);
            float shade = 0.52f + 0.62f * ndl;
            float slope = sqrtf(hx * hx + hz * hz);

            float r = 0.0f, g = 0.0f, b = 0.0f;
            float rel_h = h - water_y;

            if (rel_h <= 0.0f) {
                /* Mirror Tarn / pond: deep muted slate-teal (no neon/sci-fi blue). */
                float depth = tm_clampf(-rel_h / 2.6f, 0.0f, 1.0f);
                r = tm_lerpf(0.22f, 0.09f, depth);
                g = tm_lerpf(0.34f, 0.17f, depth);
                b = tm_lerpf(0.33f, 0.19f, depth);
                /* Subtle bathymetric ring & warm shoreline rim */
                float shore = 1.0f - tm_smoothstep(0.0f, 0.28f, -rel_h);
                r = tm_lerpf(r, 0.64f, shore * 0.60f);
                g = tm_lerpf(g, 0.61f, shore * 0.60f);
                b = tm_lerpf(b, 0.50f, shore * 0.55f);
            } else {
                /* Warm alpine-valley hypsometric ramp: meadow -> ochre -> slate -> peak */
                float t_low  = tm_smoothstep(0.0f, 8.0f, rel_h);
                float t_mid  = tm_smoothstep(6.0f, 18.0f, rel_h);
                float t_high = tm_smoothstep(16.0f, 34.0f, rel_h);

                r = tm_lerpf(0.23f, 0.34f, t_low);
                g = tm_lerpf(0.30f, 0.36f, t_low);
                b = tm_lerpf(0.18f, 0.21f, t_low);

                r = tm_lerpf(r, 0.45f, t_mid);
                g = tm_lerpf(g, 0.38f, t_mid);
                b = tm_lerpf(b, 0.27f, t_mid);

                r = tm_lerpf(r, 0.52f, t_high);
                g = tm_lerpf(g, 0.49f, t_high);
                b = tm_lerpf(b, 0.45f, t_high);

                /* Exposed cliff rock on steep slopes */
                float rock = tm_smoothstep(0.45f, 1.05f, slope);
                r = tm_lerpf(r, 0.33f, rock * 0.78f);
                g = tm_lerpf(g, 0.30f, rock * 0.78f);
                b = tm_lerpf(b, 0.28f, rock * 0.78f);

                /* Damp pebble bank just above water */
                float bank = 1.0f - tm_smoothstep(0.0f, 0.55f, rel_h);
                r = tm_lerpf(r, 0.46f, bank * 0.50f);
                g = tm_lerpf(g, 0.41f, bank * 0.50f);
                b = tm_lerpf(b, 0.31f, bank * 0.50f);

                /* Worn sandstone/ochre pilgrim path via bow_path_factor */
                float pf = tm_sample_path(m, wx, wz);
                if (pf > 0.01f) {
                    float pw = tm_smoothstep(0.08f, 0.85f, pf) * 0.85f;
                    r = tm_lerpf(r, 0.69f, pw);
                    g = tm_lerpf(g, 0.57f, pw);
                    b = tm_lerpf(b, 0.39f, pw);
                }

                r *= shade;
                g *= shade;
                b *= shade;

                /* Topographic contour lines: minor every 2 m, major every 10 m */
                float grad = fmaxf(slope * step_m, 0.14f);
                float f_min = fabsf(rel_h / 2.0f - roundf(rel_h / 2.0f)) * 2.0f;
                float f_maj = fabsf(rel_h / 10.0f - roundf(rel_h / 10.0f)) * 10.0f;
                float c_min = 1.0f - tm_smoothstep(0.0f, grad * 0.75f, f_min);
                float c_maj = 1.0f - tm_smoothstep(0.0f, grad * 1.05f, f_maj);
                if (c_min > 0.01f) {
                    float k = c_min * 0.22f;
                    r = tm_lerpf(r, 0.09f, k);
                    g = tm_lerpf(g, 0.08f, k);
                    b = tm_lerpf(b, 0.07f, k);
                }
                if (c_maj > 0.01f) {
                    float k = c_maj * 0.42f;
                    r = tm_lerpf(r, 0.86f, k * 0.45f);
                    g = tm_lerpf(g, 0.74f, k * 0.45f);
                    b = tm_lerpf(b, 0.52f, k * 0.45f);
                }
            }

            /* Subtle dim outside playable 115 m walk radius + crisp boundary ring */
            float rad = sqrtf(wx * wx + wz * wz);
            if (rad > ED_TMAP_WALK_RADIUS_M) {
                float out_t = tm_smoothstep(ED_TMAP_WALK_RADIUS_M,
                                            ED_TMAP_WALK_RADIUS_M + 10.0f, rad);
                float dim_k = tm_lerpf(1.0f, 0.52f, out_t);
                r *= dim_k; g *= dim_k; b *= dim_k;
            }
            float ring = 1.0f - tm_smoothstep(0.0f, 1.15f, fabsf(rad - ED_TMAP_WALK_RADIUS_M));
            if (ring > 0.01f) {
                r = tm_lerpf(r, 0.82f, ring * 0.35f);
                g = tm_lerpf(g, 0.68f, ring * 0.35f);
                b = tm_lerpf(b, 0.42f, ring * 0.35f);
            }

            uint8_t *px = m->base_rgba + idx * 4u;
            px[0] = tm_to_u8(r);
            px[1] = tm_to_u8(g);
            px[2] = tm_to_u8(b);
            px[3] = 255u;
        }
    }

    m->water_y = water_y;
    m->terrain_dirty = false;
    return true;
}

static void tm_upload_rgba(id<MTLTexture> tex, const uint8_t *rgba) {
    if (!tex || !rgba) return;
    MTLRegion region = MTLRegionMake2D(0, 0, ED_TMAP_TEX_DIM, ED_TMAP_TEX_DIM);
    [tex replaceRegion:region mipmapLevel:0 withBytes:rgba bytesPerRow:ED_TMAP_TEX_DIM * 4u];
}

static void tm_composite_and_upload_sdf(EdTacticalMap *m, id<MTLTexture> tex,
                                        const EdTMapScene *scene) {
    uint8_t *buf = (uint8_t *)malloc(TMAP_TEX_BYTES);
    if (!buf) {
        tm_upload_rgba(tex, m->base_rgba);
        return;
    }
    memcpy(buf, m->base_rgba, TMAP_TEX_BYTES);

    const uint32_t dim = ED_TMAP_TEX_DIM;
    const float step_m = ED_TMAP_WORLD_SIZE / (float)dim;
    const float *sdf = (scene && scene->sdf_rgba) ? scene->sdf_rgba : NULL;
    const uint32_t sdim = (sdf && scene->sdf_dim > 0u) ? scene->sdf_dim : HORDE_SDF_DIM;

    for (uint32_t tz = 0u; tz < dim; ++tz) {
        float wz = -ED_TMAP_WORLD_HALF + ((float)tz + 0.5f) * step_m;
        uint32_t tz0 = (tz > 0u) ? (tz - 1u) : 0u;
        uint32_t tz1 = (tz + 1u < dim) ? (tz + 1u) : (dim - 1u);
        for (uint32_t tx = 0u; tx < dim; ++tx) {
            float wx = -ED_TMAP_WORLD_HALF + ((float)tx + 0.5f) * step_m;
            size_t idx = (size_t)tz * dim + tx;
            float dist = 99.0f;

            if (sdf) {
                uint32_t sx = (uint32_t)(((uint64_t)tx * sdim) / dim);
                uint32_t sz = (uint32_t)(((uint64_t)tz * sdim) / dim);
                if (sx >= sdim) sx = sdim - 1u;
                if (sz >= sdim) sz = sdim - 1u;
                float d = sdf[((size_t)sz * sdim + sx) * 4u + 1u];
                if (isfinite(d)) dist = d;
            } else {
                /* Fallback obstacle estimate: deep water, steep slope, blocking platforms. */
                float h = m->base_h[idx];
                uint32_t tx0 = (tx > 0u) ? (tx - 1u) : 0u;
                uint32_t tx1 = (tx + 1u < dim) ? (tx + 1u) : (dim - 1u);
                float hx = (m->base_h[(size_t)tz * dim + tx1] - m->base_h[(size_t)tz * dim + tx0])
                           / ((float)(tx1 - tx0) * step_m);
                float hz = (m->base_h[(size_t)tz1 * dim + tx] - m->base_h[(size_t)tz0 * dim + tx])
                           / ((float)(tz1 - tz0) * step_m);
                float slope = sqrtf(hx * hx + hz * hz);
                if (h < m->water_y - 0.55f || slope > 0.85f) {
                    dist = -0.5f;
                } else if (slope > 0.65f) {
                    dist = (0.85f - slope) * 10.0f;
                }
                if (scene && scene->platforms) {
                    uint32_t n = scene->platform_count;
                    if (n > BOW_MAX_PLATFORMS) n = BOW_MAX_PLATFORMS;
                    for (uint32_t i = 0u; i < n; ++i) {
                        const BowPlatform *p = &scene->platforms[i];
                        if ((p->flags & PLAT_FLAG_BLOCK_CREATURES) == 0u) continue;
                        float dx = fabsf(wx - p->cx) - p->hx;
                        float dz = fabsf(wz - p->cz) - p->hz;
                        float ox = fmaxf(dx, 0.0f), oz = fmaxf(dz, 0.0f);
                        float bd = sqrtf(ox * ox + oz * oz) + fminf(fmaxf(dx, dz), 0.0f);
                        if (bd < dist) dist = bd;
                    }
                }
            }

            if (dist < 2.5f) {
                uint8_t *px = buf + idx * 4u;
                float r = (float)px[0] / 255.0f;
                float g = (float)px[1] / 255.0f;
                float b = (float)px[2] / 255.0f;
                if (dist <= 0.0f) {
                    /* Diagonal hatch tint for blocked cells */
                    bool hatch = (((tx + tz) & 3u) == 0u);
                    float a = hatch ? 0.72f : 0.48f;
                    r = tm_lerpf(r, 0.88f, a);
                    g = tm_lerpf(g, 0.14f, a);
                    b = tm_lerpf(b, 0.24f, a);
                } else {
                    float a = (1.0f - dist / 2.5f) * 0.42f;
                    r = tm_lerpf(r, 0.96f, a);
                    g = tm_lerpf(g, 0.62f, a);
                    b = tm_lerpf(b, 0.18f, a);
                }
                px[0] = tm_to_u8(r);
                px[1] = tm_to_u8(g);
                px[2] = tm_to_u8(b);
            }
        }
    }

    tm_upload_rgba(tex, buf);
    free(buf);
}

/* -------------------------------------------------------------------------- */
/* 4. Lifecycle & Public Helpers                                              */
/* -------------------------------------------------------------------------- */

void ed_tactical_map_init(EdTacticalMap *m) {
    if (!m) return;
    memset(m, 0, sizeof(*m));
    m->zoom          = 1.0f;
    m->water_y       = ED_TMAP_DEFAULT_WATER_Y;
    m->overlays      = ED_TMAP_OV_DEFAULT;
    m->image_slot    = ED_TMAP_DEFAULT_IMAGE_SLOT;
    m->click_mode    = ED_TMAP_CLICK_FOCUS;
    m->terrain_dirty = true;
    m->follow_player = true;
}

void ed_tactical_map_shutdown(EdTacticalMap *m) {
    if (!m) return;
    if (m->gpu_opaque) {
        if (m->image_slot < ED_UI_MAX_IMAGE_SLOTS) {
            ed_ui_set_image_slot(m->image_slot, nil);
        }
        CFRelease(m->gpu_opaque);
        m->gpu_opaque = NULL;
    }
    free(m->base_rgba);
    m->base_rgba = NULL;
    free(m->base_h);
    m->base_h = NULL;
    m->terrain_dirty = true;
    m->sdf_uploaded = false;
}

void ed_tactical_map_reset_view(EdTacticalMap *m) {
    if (!m) return;
    m->center_x = 0.0f;
    m->center_z = 0.0f;
    m->zoom     = 1.0f;
    m->panning  = false;
}

void ed_tactical_map_focus_world(EdTacticalMap *m, float wx, float wz, float zoom) {
    if (!m) return;
    if (zoom > 0.0f) m->zoom = zoom;
    m->center_x = wx;
    m->center_z = wz;
    tm_clamp_view(m);
}

void ed_tactical_map_invalidate_terrain(EdTacticalMap *m) {
    if (!m) return;
    m->terrain_dirty = true;
}

void ed_tactical_map_set_click_cb(EdTacticalMap *m, EdTMapClickFn fn, void *user) {
    if (!m) return;
    m->click_cb   = fn;
    m->click_user = user;
}

void ed_tactical_map_set_samplers(EdTacticalMap *m, EdTMapSampleFn height_fn,
                                  EdTMapSampleFn path_fn, void *user) {
    if (!m) return;
    m->height_fn     = height_fn;
    m->path_fn       = path_fn;
    m->sample_user   = user;
    m->terrain_dirty = true;
}

void ed_tactical_map_set_image_slot(EdTacticalMap *m, uint32_t slot_idx) {
    if (!m) return;
    if (slot_idx >= ED_UI_MAX_IMAGE_SLOTS) slot_idx = ED_TMAP_DEFAULT_IMAGE_SLOT;
    BowEdTMapGpu *g = tm_gpu(m);
    if (g && m->image_slot != slot_idx && m->image_slot < ED_UI_MAX_IMAGE_SLOTS) {
        ed_ui_set_image_slot(m->image_slot, nil);
    }
    m->image_slot = slot_idx;
    if (g && g.tex) {
        ed_ui_set_image_slot(m->image_slot, g.tex);
    }
}

bool ed_tactical_map_init_gpu(EdTacticalMap *m, id<MTLDevice> dev, uint32_t image_slot) {
    if (!m || !dev) return false;
    uint32_t slot = (image_slot < ED_UI_MAX_IMAGE_SLOTS) ? image_slot : ED_TMAP_DEFAULT_IMAGE_SLOT;

    BowEdTMapGpu *g = tm_gpu(m);
    if (!g) {
        g = [[BowEdTMapGpu alloc] init];
        m->gpu_opaque = (void *)CFBridgingRetain(g);
    } else if (m->image_slot != slot && m->image_slot < ED_UI_MAX_IMAGE_SLOTS) {
        ed_ui_set_image_slot(m->image_slot, nil);
    }

    if (g.device != dev || !g.tex) {
        MTLTextureDescriptor *td =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm_sRGB
                                                               width:ED_TMAP_TEX_DIM
                                                              height:ED_TMAP_TEX_DIM
                                                           mipmapped:NO];
        td.usage = MTLTextureUsageShaderRead;
        td.storageMode = MTLStorageModeShared;
        id<MTLTexture> tex = [dev newTextureWithDescriptor:td];
        if (!tex) return false;
        tex.label = @"bow.ed_tactical_map.terrain_256";
        g.device = dev;
        g.tex = tex;
        m->terrain_dirty = true;
        m->sdf_uploaded = false;
    }

    m->image_slot = slot;
    ed_ui_set_image_slot(slot, g.tex);
    return true;
}

bool ed_tactical_map_ensure_texture(EdTacticalMap *m, const EdTMapScene *scene) {
    if (!m) return false;
    BowEdTMapGpu *g = tm_gpu(m);
    if (!g || !g.tex) return false;

    float wy = (scene && isfinite(scene->water_y)) ? scene->water_y : m->water_y;
    bool need_bake = m->terrain_dirty || !m->base_rgba || !m->base_h ||
                     (fabsf(wy - m->water_y) > 0.05f);
    bool updated = false;

    if (need_bake) {
        if (!tm_bake_base_cpu(m, wy)) return false;
        updated = true;
    }

    bool want_sdf = (m->overlays & ED_TMAP_OV_SDF) != 0u;
    uint32_t sgen = (scene && scene->sdf_rgba) ? scene->sdf_gen : 0u;
    uint32_t phash = (scene && !scene->sdf_rgba) ? tm_hash_blocking_platforms(scene) : 0u;

    if (updated || want_sdf != m->sdf_uploaded ||
        (want_sdf && (sgen != m->uploaded_sdf_gen || phash != m->uploaded_plat_hash))) {
        if (want_sdf) {
            tm_composite_and_upload_sdf(m, g.tex, scene);
        } else {
            tm_upload_rgba(g.tex, m->base_rgba);
        }
        m->sdf_uploaded       = want_sdf;
        m->uploaded_sdf_gen   = sgen;
        m->uploaded_plat_hash = phash;
        updated = true;
    }

    ed_ui_set_image_slot(m->image_slot, g.tex);
    return updated;
}

id<MTLTexture> ed_tactical_map_get_texture(const EdTacticalMap *m) {
    BowEdTMapGpu *g = tm_gpu(m);
    return g ? g.tex : nil;
}

void ed_tactical_map_scene_from_frame(EdTMapScene *out, const BowFrame *frame) {
    if (!out) return;
    memset(out, 0, sizeof(*out));
    out->orrery_x = HORDE_ORRERY_CX;
    out->orrery_z = HORDE_ORRERY_CZ;
    out->water_y  = ED_TMAP_DEFAULT_WATER_Y;
    if (!frame) return;
    out->has_player       = true;
    out->player_x         = frame->player_x;
    out->player_y         = frame->player_y;
    out->player_z         = frame->player_z;
    out->player_yaw       = frame->yaw;
    out->player_fov_rad   = frame->fov_rad;
    out->water_y          = frame->water_y;
    out->time_s           = frame->time;
    out->has_orrery       = true;
    out->orrery_tier      = frame->orrery_tier;
    out->orrery_shock_r   = frame->shock_r;
    out->orrery_shock_str = frame->shock_str;
    out->horde_alive      = frame->horde_alive;
}

EdVec2 ed_tactical_map_world_to_pt(const EdTacticalMap *m, EdRect map_r, float wx, float wz) {
    float z = (m && m->zoom >= ED_TMAP_MIN_ZOOM) ? m->zoom : 1.0f;
    float cx = m ? m->center_x : 0.0f;
    float cz = m ? m->center_z : 0.0f;
    float vis_size = ED_TMAP_WORLD_SIZE / z;
    float u = (wx - (cx - vis_size * 0.5f)) / vis_size;
    float v = (wz - (cz - vis_size * 0.5f)) / vis_size;
    return (EdVec2){ map_r.x + u * map_r.w, map_r.y + v * map_r.h };
}

EdVec2 ed_tactical_map_pt_to_world(const EdTacticalMap *m, EdRect map_r, float px, float py) {
    float z = (m && m->zoom >= ED_TMAP_MIN_ZOOM) ? m->zoom : 1.0f;
    float cx = m ? m->center_x : 0.0f;
    float cz = m ? m->center_z : 0.0f;
    float vis_size = ED_TMAP_WORLD_SIZE / z;
    float u = (map_r.w > 1e-4f) ? ((px - map_r.x) / map_r.w) : 0.5f;
    float v = (map_r.h > 1e-4f) ? ((py - map_r.y) / map_r.h) : 0.5f;
    return (EdVec2){
        (cx - vis_size * 0.5f) + u * vis_size,
        (cz - vis_size * 0.5f) + v * vis_size
    };
}

bool ed_tactical_map_handle_toggle_key(EdTacticalMap *m, const EdInput *in,
                                       bool allow_m, bool allow_tab) {
    if (!m || !in) return false;
    if (ed_ui_is_text_active()) return false;
    if ((in->mods & (ED_MOD_CMD | ED_MOD_CTRL | ED_MOD_OPT)) != 0u) return false;
    bool hit = (allow_m && ed_ui_key_pressed(in, ED_KEY_M)) ||
               (allow_tab && ed_ui_key_pressed(in, ED_KEY_TAB));
    if (!hit) return false;
    m->modal_open = !m->modal_open;
    return true;
}

void ed_tactical_map_toggle(EdTacticalMap *m) {
    if (!m) return;
    m->modal_open = !m->modal_open;
}

/* -------------------------------------------------------------------------- */
/* 5. Overlay Drawing & Interactive Viewport                                  */
/* -------------------------------------------------------------------------- */

static void tm_draw_pill_label(EdVec2 center, const char *text, uint32_t fg) {
    if (!text || text[0] == '\0') return;
    float tw = ed_ui_measure_text(text, ED_FONT_UI_SM);
    EdRect br = { center.x - tw * 0.5f - 4.0f, center.y - 7.0f, tw + 8.0f, 14.0f };
    ed_ui_draw_rect(br, 3.0f, TMAP_COL_LABEL_BG, 0x24FFFFFFu, 0.75f);
    ed_ui_label_at(br, text, ED_FONT_UI_SM, fg, 0);
}

static void tm_draw_flow_arrows(const EdTacticalMap *m, const EdTMapScene *scene,
                                EdRect mr, float pt_per_m) {
    if (!scene || !scene->flow_rg8) return;
    uint32_t fdim = (scene->flow_dim > 0u) ? scene->flow_dim : HORDE_FLOW_DIM;
    float vis_half = ED_TMAP_WORLD_HALF / m->zoom;
    float x0 = fmaxf(-ED_TMAP_WORLD_HALF, m->center_x - vis_half);
    float x1 = fminf( ED_TMAP_WORLD_HALF, m->center_x + vis_half);
    float z0 = fmaxf(-ED_TMAP_WORLD_HALF, m->center_z - vis_half);
    float z1 = fminf( ED_TMAP_WORLD_HALF, m->center_z + vis_half);

    /* Keep arrows spaced ~18 pt apart so the overlay stays crisp & readable. */
    float step_m = fmaxf(4.0f, 18.0f / fmaxf(pt_per_m, 0.1f));
    if (step_m > 24.0f) step_m = 24.0f;
    float len_pt = tm_clampf(step_m * pt_per_m * 0.62f, 5.0f, 13.0f);
    float head_pt = fmaxf(2.4f, len_pt * 0.36f);

    float sx0 = ceilf(x0 / step_m) * step_m;
    float sz0 = ceilf(z0 / step_m) * step_m;

    for (float wz = sz0; wz <= z1; wz += step_m) {
        float fv = (wz + ED_TMAP_WORLD_HALF) / ED_TMAP_WORLD_SIZE;
        uint32_t fz = (uint32_t)tm_clampf(fv * (float)fdim, 0.0f, (float)(fdim - 1u));
        for (float wx = sx0; wx <= x1; wx += step_m) {
            float fu = (wx + ED_TMAP_WORLD_HALF) / ED_TMAP_WORLD_SIZE;
            uint32_t fx = (uint32_t)tm_clampf(fu * (float)fdim, 0.0f, (float)(fdim - 1u));
            size_t bi = ((size_t)fz * fdim + fx) * 2u;
            float dx = (float)scene->flow_rg8[bi + 0u] / 127.0f;
            float dz = (float)scene->flow_rg8[bi + 1u] / 127.0f;
            float mag = sqrtf(dx * dx + dz * dz);
            if (mag < 0.08f) continue;
            dx /= mag; dz /= mag;

            EdVec2 c = ed_tactical_map_world_to_pt(m, mr, wx, wz);
            float half_l = len_pt * 0.5f * tm_clampf(mag, 0.45f, 1.0f);
            EdVec2 p0 = { c.x - dx * half_l, c.y - dz * half_l };
            EdVec2 p1 = { c.x + dx * half_l, c.y + dz * half_l };
            uint32_t col = (mag > 0.7f) ? TMAP_COL_FLOW_FAST : TMAP_COL_FLOW;
            ed_ui_draw_line(p0, p1, 1.1f, col, false);

            float px = -dz, pz = dx;
            EdVec2 hl = { p1.x - dx * head_pt + px * head_pt * 0.55f,
                          p1.y - dz * head_pt + pz * head_pt * 0.55f };
            EdVec2 hr = { p1.x - dx * head_pt - px * head_pt * 0.55f,
                          p1.y - dz * head_pt - pz * head_pt * 0.55f };
            ed_ui_draw_line(p1, hl, 1.0f, col, false);
            ed_ui_draw_line(p1, hr, 1.0f, col, false);
        }
    }
}

static void tm_draw_platforms(const EdTacticalMap *m, const EdTMapScene *scene,
                              EdRect mr, float pt_per_m) {
    if (!scene || !scene->platforms || scene->platform_count == 0u) return;
    uint32_t n = scene->platform_count;
    if (n > BOW_MAX_PLATFORMS) n = BOW_MAX_PLATFORMS;

    /* Draw bridges & steps first, then towers, then jump-pads on top. */
    for (int pass = 0; pass < 3; ++pass) {
        for (uint32_t i = 0u; i < n; ++i) {
            const BowPlatform *p = &scene->platforms[i];
            int p_pass = (p->kind == PLAT_JUMPPAD) ? 2 : ((p->kind == PLAT_TOWER) ? 1 : 0);
            if (p_pass != pass) continue;

            EdVec2 c = ed_tactical_map_world_to_pt(m, mr, p->cx, p->cz);
            float hw = fmaxf(2.0f, p->hx * pt_per_m);
            float hh = fmaxf(2.0f, p->hz * pt_per_m);
            EdRect pr = { c.x - hw, c.y - hh, hw * 2.0f, hh * 2.0f };

            if (p->kind == PLAT_TOWER) {
                ed_ui_draw_rect(pr, 2.0f, TMAP_COL_PLAT_TOWER, TMAP_COL_PLAT_TOWER_BD, 1.25f);
                if ((p->flags & PLAT_FLAG_HAS_BRAZIERS) != 0u && hw >= 4.0f) {
                    float br = 1.6f;
                    ed_ui_draw_circle((EdVec2){ pr.x + 1.5f, pr.y + 1.5f }, br, TMAP_COL_BRAZIER, 0u, 0.0f);
                    ed_ui_draw_circle((EdVec2){ pr.x + pr.w - 1.5f, pr.y + 1.5f }, br, TMAP_COL_BRAZIER, 0u, 0.0f);
                    ed_ui_draw_circle((EdVec2){ pr.x + 1.5f, pr.y + pr.h - 1.5f }, br, TMAP_COL_BRAZIER, 0u, 0.0f);
                    ed_ui_draw_circle((EdVec2){ pr.x + pr.w - 1.5f, pr.y + pr.h - 1.5f }, br, TMAP_COL_BRAZIER, 0u, 0.0f);
                }
            } else if (p->kind == PLAT_BRIDGE) {
                ed_ui_draw_rect(pr, 1.0f, TMAP_COL_PLAT_BRIDGE, TMAP_COL_PLAT_BRIDGE_BD, 0.9f);
            } else if (p->kind == PLAT_STEP) {
                ed_ui_draw_rect(pr, 1.0f, TMAP_COL_PLAT_STEP, 0x88D6CCC2u, 0.75f);
            } else { /* PLAT_JUMPPAD */
                float rad = fmaxf(3.2f, fminf(hw, hh));
                ed_ui_draw_circle(c, rad, TMAP_COL_PLAT_PAD, TMAP_COL_PLAT_PAD_BD, 1.1f);
                float nl = sqrtf(p->nudge_x * p->nudge_x + p->nudge_z * p->nudge_z);
                if (nl > 0.2f) {
                    float dx = p->nudge_x / nl, dz = p->nudge_z / nl;
                    EdVec2 tip = { c.x + dx * (rad + 4.5f), c.y + dz * (rad + 4.5f) };
                    ed_ui_draw_line(c, tip, 1.3f, TMAP_COL_PLAT_PAD_BD, false);
                }
            }
        }
    }
}

static uint32_t tm_draw_canvas(EdTacticalMap *m, const EdTMapScene *scene,
                               EdRect mr, bool interactive, bool compact) {
    uint32_t act = ED_TMAP_ACT_NONE;
    if (mr.w < 16.0f || mr.h < 16.0f) return act;

    tm_clamp_view(m);
    if (ed_tactical_map_ensure_texture(m, scene)) {
        act |= ED_TMAP_ACT_REBAKED;
    }

    const EdInput *in = ed_ui_get_input();
    bool hovered = interactive && in && ed_ui_rect_contains(mr, in->mx, in->my);

    /* Input: zoom (scroll / pinch), pan (RMB / MMB drag), reset (R), click (LMB). */
    if (interactive && in) {
        if (in->focus_lost || (in->buttons & (ED_MB_RIGHT | ED_MB_MIDDLE)) == 0u) {
            m->panning = false;
        }
        if (hovered && (in->pressed & (ED_MB_RIGHT | ED_MB_MIDDLE)) != 0u) {
            m->panning = true;
            m->pan_start_mx = in->mx;
            m->pan_start_my = in->my;
            m->pan_start_cx = m->center_x;
            m->pan_start_cz = m->center_z;
        }
        if (m->panning) {
            float vis_size = ED_TMAP_WORLD_SIZE / m->zoom;
            m->center_x = m->pan_start_cx - (in->mx - m->pan_start_mx) * (vis_size / mr.w);
            m->center_z = m->pan_start_cz - (in->my - m->pan_start_my) * (vis_size / mr.h);
            tm_clamp_view(m);
            ed_ui_set_cursor_hint(ED_CURSOR_HAND);
            act |= ED_TMAP_ACT_VIEW;
        }

        if (hovered) {
            float zdelta = 0.0f;
            if (fabsf(in->scroll_y) > 0.001f) {
                zdelta += (in->precise_scroll ? in->scroll_y * 0.012f : in->scroll_y * 0.14f);
            }
            if (fabsf(in->magnify) > 0.001f) {
                zdelta += in->magnify * 1.4f;
            }
            if (fabsf(zdelta) > 1e-4f) {
                EdVec2 before = ed_tactical_map_pt_to_world(m, mr, in->mx, in->my);
                float next_z = tm_clampf(m->zoom * expf(tm_clampf(zdelta, -0.8f, 0.8f)),
                                         ED_TMAP_MIN_ZOOM, ED_TMAP_MAX_ZOOM);
                if (fabsf(next_z - m->zoom) > 1e-4f) {
                    m->zoom = next_z;
                    EdVec2 after = ed_tactical_map_pt_to_world(m, mr, in->mx, in->my);
                    m->center_x += (before.x - after.x);
                    m->center_z += (before.y - after.y);
                    tm_clamp_view(m);
                    act |= ED_TMAP_ACT_VIEW;
                }
            }

            if (!ed_ui_is_text_active() && ed_ui_key_pressed(in, ED_KEY_R) &&
                (in->mods & (ED_MOD_CMD | ED_MOD_CTRL | ED_MOD_OPT)) == 0u) {
                ed_tactical_map_reset_view(m);
                act |= ED_TMAP_ACT_VIEW;
            }

            EdVec2 hw = ed_tactical_map_pt_to_world(m, mr, in->mx, in->my);
            m->hover_x = tm_clampf(hw.x, -ED_TMAP_WORLD_HALF, ED_TMAP_WORLD_HALF);
            m->hover_z = tm_clampf(hw.y, -ED_TMAP_WORLD_HALF, ED_TMAP_WORLD_HALF);
            m->hover_y = tm_sample_h(m, m->hover_x, m->hover_z);
            m->has_hover = true;
            if (!m->panning) ed_ui_set_cursor_hint(ED_CURSOR_CROSSHAIR);

            if ((in->pressed & ED_MB_LEFT) != 0u && !m->panning) {
                bool force_tp = ((in->mods & ED_MOD_SHIFT) != 0u) || (in->clicks >= 2u);
                EdTMapClickKind kind = force_tp ? ED_TMAP_CLICK_TELEPORT : m->click_mode;
                m->last_click_x    = m->hover_x;
                m->last_click_y    = m->hover_y;
                m->last_click_z    = m->hover_z;
                m->last_click_kind = kind;
                m->has_last_click  = true;
                act |= (kind == ED_TMAP_CLICK_TELEPORT) ? ED_TMAP_ACT_TELEPORT : ED_TMAP_ACT_FOCUS;
                if (m->click_cb) {
                    m->click_cb(kind, m->last_click_x, m->last_click_y, m->last_click_z,
                                m->click_user);
                }
            }
        } else {
            m->has_hover = false;
        }
    } else if (!interactive) {
        m->has_hover = false;
    }

    float vis_half = ED_TMAP_WORLD_HALF / m->zoom;
    float vis_size = vis_half * 2.0f;
    float pt_per_m = mr.w / vis_size;
    float u0 = (m->center_x - vis_half + ED_TMAP_WORLD_HALF) / ED_TMAP_WORLD_SIZE;
    float v0 = (m->center_z - vis_half + ED_TMAP_WORLD_HALF) / ED_TMAP_WORLD_SIZE;
    float u1 = (m->center_x + vis_half + ED_TMAP_WORLD_HALF) / ED_TMAP_WORLD_SIZE;
    float v1 = (m->center_z + vis_half + ED_TMAP_WORLD_HALF) / ED_TMAP_WORLD_SIZE;

    ed_ui_draw_rect(mr, compact ? 6.0f : 4.0f, TMAP_COL_BG, ED_COL_BORDER, 1.0f);
    ed_ui_push_clip(mr);

    /* Base cached 256x256 RGBA8Unorm_sRGB terrain texture */
    BowEdTMapGpu *g = tm_gpu(m);
    if (g && g.tex) {
        ed_ui_draw_image(mr, m->image_slot, u0, v0, u1, v1, 0xFFFFFFFFu);
    } else {
        /* Fallback subtle ring when drawn before GPU init */
        EdVec2 o = ed_tactical_map_world_to_pt(m, mr, 0.0f, 0.0f);
        ed_ui_draw_circle(o, ED_TMAP_WALK_RADIUS_M * pt_per_m, 0xFF1A201Cu, 0x44F0B24Cu, 1.0f);
    }

    /* Optional 32 m tactical grid */
    if ((m->overlays & ED_TMAP_OV_GRID) != 0u) {
        for (float w = -96.0f; w <= 96.0f; w += 32.0f) {
            uint32_t col = (fabsf(w) < 0.5f) ? TMAP_COL_GRID_AXIS : TMAP_COL_GRID;
            EdVec2 vx = ed_tactical_map_world_to_pt(m, mr, w, 0.0f);
            EdVec2 vz = ed_tactical_map_world_to_pt(m, mr, 0.0f, w);
            ed_ui_draw_line((EdVec2){ vx.x, mr.y }, (EdVec2){ vx.x, mr.y + mr.h }, 0.75f, col, false);
            ed_ui_draw_line((EdVec2){ mr.x, vz.y }, (EdVec2){ mr.x + mr.w, vz.y }, 0.75f, col, false);
        }
    }

    /* FlowField arrows */
    if ((m->overlays & ED_TMAP_OV_FLOW) != 0u) {
        tm_draw_flow_arrows(m, scene, mr, pt_per_m);
    }

    /* Platforms */
    if ((m->overlays & ED_TMAP_OV_PLATFORMS) != 0u) {
        tm_draw_platforms(m, scene, mr, pt_per_m);
    }

    /* Landmarks */
    const EdTMapLandmark *lms = (scene && scene->landmarks) ? scene->landmarks : k_default_landmarks;
    uint32_t lm_count = (scene && scene->landmarks)
        ? (scene->landmark_count > ED_TMAP_MAX_LANDMARKS ? ED_TMAP_MAX_LANDMARKS : scene->landmark_count)
        : (uint32_t)(sizeof(k_default_landmarks) / sizeof(k_default_landmarks[0]));

    if ((m->overlays & ED_TMAP_OV_LANDMARKS) != 0u) {
        for (uint32_t i = 0u; i < lm_count; ++i) {
            const EdTMapLandmark *lm = &lms[i];
            EdVec2 p = ed_tactical_map_world_to_pt(m, mr, lm->x, lm->z);
            uint32_t col = TMAP_COL_LM_PIN;
            if (lm->kind == ED_TMAP_LM_WATER) col = TMAP_COL_LM_WATER;
            else if (lm->kind == ED_TMAP_LM_SPAWN) col = TMAP_COL_LM_SPAWN;
            if (lm->radius > 0.5f) {
                ed_ui_draw_circle(p, lm->radius * pt_per_m, 0u, tm_with_alpha(col, 0.42f), 1.0f);
            } else {
                ed_ui_draw_circle(p, 2.4f, col, 0xCC0D0F13u, 0.8f);
            }
            if (!compact && mr.w >= 260.0f && lm->kind != ED_TMAP_LM_ANCHOR) {
                float dy = (lm->kind == ED_TMAP_LM_WATER) ? -10.0f : 11.0f;
                tm_draw_pill_label((EdVec2){ p.x, p.y + dy }, lm->label, TMAP_COL_LM_TEXT);
            }
        }
    }

    float time_s = (scene && isfinite(scene->time_s)) ? scene->time_s : 0.0f;
    float pulse = 0.5f + 0.5f * sinf(time_s * 3.4f);

    /* Helion Orrery */
    if ((m->overlays & ED_TMAP_OV_ORRERY) != 0u) {
        float ox = (scene && scene->has_orrery) ? scene->orrery_x : HORDE_ORRERY_CX;
        float oz = (scene && scene->has_orrery) ? scene->orrery_z : HORDE_ORRERY_CZ;
        EdVec2 op = ed_tactical_map_world_to_pt(m, mr, ox, oz);
        float r_outer = fmaxf(compact ? 6.5f : 9.5f, HORDE_ORRERY_R_RING * pt_per_m);
        float r_mid   = r_outer * 0.68f;
        float r_core  = fmaxf(2.6f, r_outer * 0.34f);
        ed_ui_draw_circle(op, r_outer, 0x22F0B24Cu, TMAP_COL_ORRERY_RING, 1.5f);
        ed_ui_draw_circle(op, r_mid, 0u, tm_with_alpha(TMAP_COL_ORRERY_RING, 0.72f), 1.0f);
        ed_ui_draw_circle(op, r_core, TMAP_COL_ORRERY_CORE, 0xFFFFE599u, 1.2f);
        if (scene && scene->orrery_shock_r > 0.5f && scene->orrery_shock_str > 0.01f) {
            ed_ui_draw_circle(op, scene->orrery_shock_r * pt_per_m, 0u,
                              tm_with_alpha(TMAP_COL_ORRERY_SHOCK,
                                            tm_clampf(scene->orrery_shock_str, 0.1f, 0.9f)),
                              1.8f);
        }
        if (!compact && mr.w >= 210.0f) {
            char obuf[24];
            if (scene && scene->orrery_tier > 0u) {
                snprintf(obuf, sizeof(obuf), "ORRERY T%u", scene->orrery_tier);
            } else {
                snprintf(obuf, sizeof(obuf), "ORRERY");
            }
            tm_draw_pill_label((EdVec2){ op.x, op.y - r_outer - 9.0f }, obuf, ED_COL_GOLD);
        }
    }

    /* Relics (10) */
    if ((m->overlays & ED_TMAP_OV_RELICS) != 0u && scene && scene->relics) {
        uint32_t rn = scene->relic_count > BOW_MAX_RELICS ? BOW_MAX_RELICS : scene->relic_count;
        for (uint32_t i = 0u; i < rn; ++i) {
            const BowRelic *rl = &scene->relics[i];
            EdVec2 rp = ed_tactical_map_world_to_pt(m, mr, rl->px, rl->pz);
            bool done = (rl->flags & RELIC_FLAG_COLLECTED) != 0u;
            bool disc = (rl->flags & RELIC_FLAG_DISCOVERED) != 0u;
            if (done) {
                ed_ui_draw_diamond(rp, 3.2f, 0x30111318u, TMAP_COL_RELIC_DONE, 1.0f);
            } else {
                uint32_t fill = disc ? TMAP_COL_RELIC_DISC : TMAP_COL_RELIC_OPEN;
                ed_ui_draw_diamond(rp, compact ? 3.2f : 4.2f, fill, 0xE60D0F13u, 1.0f);
            }
        }
    }

    /* Shrines (4: crimson = bound, gold = purified) */
    if ((m->overlays & ED_TMAP_OV_SHRINES) != 0u && scene && scene->shrines) {
        uint32_t sn = scene->shrine_count > BOW_MAX_SHRINES ? BOW_MAX_SHRINES : scene->shrine_count;
        for (uint32_t i = 0u; i < sn; ++i) {
            const BowShrine *sh = &scene->shrines[i];
            EdVec2 sp = ed_tactical_map_world_to_pt(m, mr, sh->px, sh->pz);
            bool pure   = (sh->phase == SHRINE_PHASE_LIT || sh->phase == SHRINE_PHASE_PURIFYING);
            bool ritual = (sh->phase == SHRINE_PHASE_RITUAL);
            uint32_t col = pure ? TMAP_COL_SHRINE_PURE
                                : (ritual ? TMAP_COL_SHRINE_RITUAL : TMAP_COL_SHRINE_BOUND);
            uint32_t hi  = pure ? TMAP_COL_SHRINE_PURE_HI : 0xFFFFCCD5u;

            float sr = fmaxf(compact ? 5.0f : 7.0f, sh->radius * pt_per_m);
            ed_ui_draw_circle(sp, sr + (ritual ? pulse * 4.0f : 0.0f),
                              tm_with_alpha(col, ritual ? 0.28f : 0.18f),
                              tm_with_alpha(col, 0.85f), 1.3f);
            ed_ui_draw_diamond(sp, compact ? 4.2f : 5.6f, col, hi, 1.3f);
            if (!compact && mr.w >= 180.0f) {
                uint32_t sid = (sh->id < BOW_MAX_SHRINES) ? sh->id : i;
                tm_draw_pill_label((EdVec2){ sp.x, sp.y - sr - 8.5f }, k_shrine_codes[sid], hi);
            }
        }
    }

    /* Optional Editor Camera marker */
    if ((m->overlays & ED_TMAP_OV_PLAYER) != 0u && scene && scene->has_ed_cam) {
        EdVec2 cp = ed_tactical_map_world_to_pt(m, mr, scene->ed_cam_x, scene->ed_cam_z);
        float fx = sinf(scene->ed_cam_yaw), fz = -cosf(scene->ed_cam_yaw);
        ed_ui_draw_line(cp, (EdVec2){ cp.x + fx * 12.0f, cp.y + fz * 12.0f }, 1.4f, TMAP_COL_ED_CAM, false);
        ed_ui_draw_circle(cp, 3.2f, TMAP_COL_ED_CAM, 0xFF0D0F13u, 1.0f);
    }

    /* Player + FOV view-cone */
    if ((m->overlays & ED_TMAP_OV_PLAYER) != 0u && scene && scene->has_player) {
        EdVec2 pp = ed_tactical_map_world_to_pt(m, mr, scene->player_x, scene->player_z);
        float yaw = scene->player_yaw;
        float fov = (scene->player_fov_rad > 0.2f && scene->player_fov_rad < 2.6f)
                        ? scene->player_fov_rad : (72.0f * TMAP_DEG2RAD);
        float half_fov = fov * 0.5f;
        float cone_len = tm_clampf(22.0f * pt_per_m, compact ? 18.0f : 26.0f, compact ? 38.0f : 64.0f);

        /* Translucent radial fan approximation + crisp outer FOV rays */
        const int segs = 10;
        EdVec2 prev = { 0.0f, 0.0f };
        for (int s = 0; s <= segs; ++s) {
            float t = (float)s / (float)segs;
            float a = yaw - half_fov + t * fov;
            EdVec2 ep = { pp.x + sinf(a) * cone_len, pp.y - cosf(a) * cone_len };
            if (s == 0 || s == segs) {
                ed_ui_draw_line(pp, ep, 1.3f, TMAP_COL_CONE_RAY, false);
            } else {
                ed_ui_draw_line(pp, ep, 2.2f, TMAP_COL_CONE_FILL, false);
            }
            if (s > 0) {
                ed_ui_draw_line(prev, ep, 1.0f, tm_with_alpha(TMAP_COL_CONE_RAY, 0.40f), false);
            }
            prev = ep;
        }

        /* Crisp directional chevron + center dot */
        float fx = sinf(yaw), fz = -cosf(yaw);
        float rx = -fz, rz = fx;
        EdVec2 nose = { pp.x + fx * 7.5f, pp.y + fz * 7.5f };
        EdVec2 wl   = { pp.x - fx * 4.5f + rx * 4.5f, pp.y - fz * 4.5f + rz * 4.5f };
        EdVec2 wr   = { pp.x - fx * 4.5f - rx * 4.5f, pp.y - fz * 4.5f - rz * 4.5f };
        ed_ui_draw_circle(pp, 5.2f, 0xCC0D0F13u, TMAP_COL_PLAYER_RING, 1.5f);
        ed_ui_draw_line(nose, wl, 2.0f, TMAP_COL_PLAYER, false);
        ed_ui_draw_line(nose, wr, 2.0f, TMAP_COL_PLAYER, false);
        ed_ui_draw_circle(pp, 2.2f, TMAP_COL_PLAYER, 0u, 0.0f);
    }

    /* Last clicked marker ping */
    if (!compact && m->has_last_click) {
        EdVec2 lp = ed_tactical_map_world_to_pt(m, mr, m->last_click_x, m->last_click_z);
        uint32_t lc = (m->last_click_kind == ED_TMAP_CLICK_TELEPORT) ? ED_COL_OK : ED_COL_ACCENT;
        ed_ui_draw_circle(lp, 5.0f, 0u, tm_with_alpha(lc, 0.85f), 1.3f);
    }

    /* Hover crosshair */
    if (interactive && m->has_hover && in && !m->panning) {
        ed_ui_draw_line((EdVec2){ in->mx - 7.0f, in->my }, (EdVec2){ in->mx + 7.0f, in->my },
                        1.0f, TMAP_COL_CROSSHAIR, false);
        ed_ui_draw_line((EdVec2){ in->mx, in->my - 7.0f }, (EdVec2){ in->mx, in->my + 7.0f },
                        1.0f, TMAP_COL_CROSSHAIR, false);
    }

    /* Compass 'N' badge (top-center) & zoom badge (top-right) */
    tm_draw_pill_label((EdVec2){ mr.x + mr.w * 0.5f, mr.y + 11.0f }, "N", ED_COL_GOLD);
    if (!compact && m->zoom > 1.02f) {
        char zbuf[16];
        snprintf(zbuf, sizeof(zbuf), "%.1fx", m->zoom);
        tm_draw_pill_label((EdVec2){ mr.x + mr.w - 22.0f, mr.y + 11.0f }, zbuf, ED_COL_TEXT_PRIMARY);
    }

    ed_ui_pop_clip();

    /* Crisp outer frame */
    ed_ui_draw_rect(mr, compact ? 6.0f : 4.0f, 0u, ED_COL_BORDER, 1.0f);

    /* Hover POI tooltip */
    if (interactive && m->has_hover && !m->panning && !compact) {
        const char *poi = NULL;
        char tip[160];
        float best_d2 = 100.0f; /* 10 m snap */
        if (scene && scene->shrines && (m->overlays & ED_TMAP_OV_SHRINES)) {
            uint32_t sn = scene->shrine_count > BOW_MAX_SHRINES ? BOW_MAX_SHRINES : scene->shrine_count;
            for (uint32_t i = 0u; i < sn; ++i) {
                const BowShrine *sh = &scene->shrines[i];
                float dx = m->hover_x - sh->px, dz = m->hover_z - sh->pz;
                float d2 = dx * dx + dz * dz;
                if (d2 < best_d2) {
                    best_d2 = d2;
                    uint32_t sid = (sh->id < BOW_MAX_SHRINES) ? sh->id : i;
                    bool pure = (sh->phase == SHRINE_PHASE_LIT || sh->phase == SHRINE_PHASE_PURIFYING);
                    snprintf(tip, sizeof(tip), "%s %s (%s)  [%.0f, %.0f]",
                             k_shrine_codes[sid], k_shrine_names[sid],
                             pure ? "Purified" : "Bound", sh->px, sh->pz);
                    poi = tip;
                }
            }
        }
        if (!poi && (m->overlays & ED_TMAP_OV_ORRERY)) {
            float ox = (scene && scene->has_orrery) ? scene->orrery_x : HORDE_ORRERY_CX;
            float oz = (scene && scene->has_orrery) ? scene->orrery_z : HORDE_ORRERY_CZ;
            float dx = m->hover_x - ox, dz = m->hover_z - oz;
            if (dx * dx + dz * dz < 81.0f) {
                snprintf(tip, sizeof(tip), "Helion Orrery  [%.0f, %.0f]", ox, oz);
                poi = tip;
            }
        }
        if (poi) {
            ed_ui_tooltip(poi);
        }
    }

    return act;
}

static uint32_t tm_draw_overlay_chips(EdTacticalMap *m, bool wide) {
    uint32_t act = ED_TMAP_ACT_NONE;
    static const struct { const char *label; uint32_t bit; } k_chips[] = {
        { "Flow",   ED_TMAP_OV_FLOW },
        { "SDF",    ED_TMAP_OV_SDF },
        { "Plats",  ED_TMAP_OV_PLATFORMS },
        { "Shrine", ED_TMAP_OV_SHRINES },
        { "Relics", ED_TMAP_OV_RELICS },
        { "Marks",  ED_TMAP_OV_LANDMARKS },
        { "Player", ED_TMAP_OV_PLAYER },
        { "Orrery", ED_TMAP_OV_ORRERY },
    };
    int cols = wide ? 8 : 4;
    int total = (int)(sizeof(k_chips) / sizeof(k_chips[0]));
    for (int i = 0; i < total; i += cols) {
        int n = (total - i < cols) ? (total - i) : cols;
        ed_ui_row_begin(n, NULL);
        for (int j = 0; j < n; ++j) {
            bool on = (m->overlays & k_chips[i + j].bit) != 0u;
            if (ed_ui_chip(k_chips[i + j].label, on)) {
                m->overlays ^= k_chips[i + j].bit;
                act |= ED_TMAP_ACT_OVERLAYS;
            }
        }
        ed_ui_row_end();
    }
    return act;
}

/* -------------------------------------------------------------------------- */
/* 6. Public Draw Entry Points                                                */
/* -------------------------------------------------------------------------- */

uint32_t ed_tactical_map_draw_embedded(EdTacticalMap *m, const EdTMapScene *scene,
                                       EdRect r, bool show_toolbar) {
    if (!m || r.w < 40.0f || r.h < 40.0f) return ED_TMAP_ACT_NONE;
    uint32_t act = ED_TMAP_ACT_NONE;

    ed_ui_push_id_str("ed_tactical_map");
    if (ed_ui_panel_begin("##tmap_embed", r, false)) {
        if (show_toolbar) {
            bool wide = (r.w >= 460.0f);
            act |= tm_draw_overlay_chips(m, wide);

            static const float k_w[4] = { 0.30f, 0.32f, 0.19f, 0.19f };
            ed_ui_row_begin(4, k_w);
            if (ed_ui_chip("Click: Focus", m->click_mode == ED_TMAP_CLICK_FOCUS)) {
                m->click_mode = ED_TMAP_CLICK_FOCUS;
            }
            if (ed_ui_chip("Click: Teleport", m->click_mode == ED_TMAP_CLICK_TELEPORT)) {
                m->click_mode = ED_TMAP_CLICK_TELEPORT;
            }
            if (ed_ui_chip("Grid", (m->overlays & ED_TMAP_OV_GRID) != 0u)) {
                m->overlays ^= ED_TMAP_OV_GRID;
                act |= ED_TMAP_ACT_OVERLAYS;
            }
            if (ed_ui_button("Fit", ED_BTN_GHOST)) {
                ed_tactical_map_reset_view(m);
                act |= ED_TMAP_ACT_VIEW;
            }
            ed_ui_row_end();
        }

        EdRect avail = ed_ui_avail_rect();
        float footer_h = show_toolbar ? 20.0f : 0.0f;
        float map_h = fmaxf(0.0f, avail.h - footer_h);
        float side = fminf(avail.w, map_h);
        if (side >= 24.0f) {
            EdRect mr = {
                ed_ui_snap_pt(avail.x + (avail.w - side) * 0.5f, ed_ui_get_dpr()),
                ed_ui_snap_pt(avail.y + (map_h - side) * 0.5f, ed_ui_get_dpr()),
                ed_ui_snap_pt(side, ed_ui_get_dpr()),
                ed_ui_snap_pt(side, ed_ui_get_dpr())
            };
            act |= tm_draw_canvas(m, scene, mr, true, false);
        }

        if (show_toolbar && avail.h >= 20.0f) {
            EdRect fr = { avail.x, avail.y + avail.h - 18.0f, avail.w, 18.0f };
            char buf[128];
            if (m->has_hover) {
                snprintf(buf, sizeof(buf), "X %+6.1f  Y %+5.1f  Z %+6.1f m   |   Shift+Click: Teleport",
                         m->hover_x, m->hover_y, m->hover_z);
            } else if (scene && scene->has_player) {
                snprintf(buf, sizeof(buf), "Player (%+.0f, %+.0f)  |  Scroll: Zoom  RMB: Pan  R: Fit",
                         scene->player_x, scene->player_z);
            } else {
                snprintf(buf, sizeof(buf), "Solen Vale 256x256 m  |  Scroll: Zoom  RMB: Pan  R: Fit");
            }
            ed_ui_label_at(fr, buf, ED_FONT_MONO, ED_COL_TEXT_SECONDARY, -1);
        }
        ed_ui_panel_end();
    }
    ed_ui_pop_id();
    return act;
}

uint32_t ed_tactical_map_draw_panel(EdTacticalMap *m, const EdTMapScene *scene,
                                    const char *title, EdRect r) {
    if (!m || r.w < 40.0f || r.h < 40.0f) return ED_TMAP_ACT_NONE;
    uint32_t act = ED_TMAP_ACT_NONE;
    const char *hdr = (title && title[0] != '\0') ? title : "Tactical Map";
    if (ed_ui_panel_begin(hdr, r, false)) {
        EdRect inner = ed_ui_avail_rect();
        act |= ed_tactical_map_draw_embedded(m, scene, inner, true);
        ed_ui_panel_end();
    }
    return act;
}

uint32_t ed_tactical_map_draw_modal(EdTacticalMap *m, const EdTMapScene *scene, bool *open) {
    if (!m) return ED_TMAP_ACT_NONE;
    bool *flag = open ? open : &m->modal_open;
    if (!(*flag)) return ED_TMAP_ACT_NONE;

    uint32_t act = ED_TMAP_ACT_NONE;
    bool was_open = *flag;
    if (ed_ui_modal_begin("ed_tactical_map_modal", "Solen Vale — Tactical Map",
                          660.0f, 680.0f, flag)) {
        /* Compact status strip: shrines lit, relics collected, live counts */
        uint32_t s_lit = 0u, s_tot = 0u, r_got = 0u, r_tot = 0u;
        if (scene && scene->shrines) {
            s_tot = scene->shrine_count > BOW_MAX_SHRINES ? BOW_MAX_SHRINES : scene->shrine_count;
            for (uint32_t i = 0u; i < s_tot; ++i) {
                if (scene->shrines[i].phase == SHRINE_PHASE_LIT) ++s_lit;
            }
        }
        if (scene && scene->relics) {
            r_tot = scene->relic_count > BOW_MAX_RELICS ? BOW_MAX_RELICS : scene->relic_count;
            for (uint32_t i = 0u; i < r_tot; ++i) {
                if ((scene->relics[i].flags & RELIC_FLAG_COLLECTED) != 0u) ++r_got;
            }
        }
        ed_ui_label_fmt(ED_FONT_UI_SM, ED_COL_TEXT_SECONDARY,
                        "Shrines %u/%u   ·   Relics %u/%u   ·   Rift %u   ·   Dawn %u   ·   [M / Tab / Esc] Close",
                        s_lit, s_tot ? s_tot : BOW_MAX_SHRINES,
                        r_got, r_tot ? r_tot : BOW_MAX_RELICS,
                        scene ? scene->horde_alive : 0u,
                        scene ? scene->ally_alive : 0u);

        EdRect avail = ed_ui_avail_rect();
        act |= ed_tactical_map_draw_embedded(m, scene, avail, true);
        ed_ui_modal_end();
    }
    if (was_open && !(*flag)) {
        m->modal_open = false;
        m->panning = false;
        act |= ED_TMAP_ACT_CLOSED;
    }
    return act;
}

uint32_t ed_tactical_map_draw_minimap(EdTacticalMap *m, const EdTMapScene *scene,
                                      EdRect r, float zoom) {
    if (!m || r.w < 32.0f || r.h < 32.0f) return ED_TMAP_ACT_NONE;
    float saved_cx = m->center_x, saved_cz = m->center_z, saved_z = m->zoom;
    uint32_t saved_ov = m->overlays;

    m->zoom = tm_clampf(zoom > 0.0f ? zoom : 2.2f, ED_TMAP_MIN_ZOOM, ED_TMAP_MAX_ZOOM);
    if (m->follow_player && scene && scene->has_player) {
        m->center_x = scene->player_x;
        m->center_z = scene->player_z;
    }
    m->overlays &= ~(ED_TMAP_OV_FLOW | ED_TMAP_OV_GRID);

    float side = fminf(r.w, r.h);
    EdRect mr = { r.x + (r.w - side) * 0.5f, r.y + (r.h - side) * 0.5f, side, side };
    uint32_t act = tm_draw_canvas(m, scene, mr, false, true);

    m->center_x = saved_cx;
    m->center_z = saved_cz;
    m->zoom     = saved_z;
    m->overlays = saved_ov;
    return act;
}