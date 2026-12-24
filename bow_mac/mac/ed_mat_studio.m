/*
 * bow — Live PBR Material & Texture Inspector / 3D Shader-Ball Studio
 *
 * ObjC ARC + C23 (-std=c23 -fobjc-arc -O3 -Wall -Wextra -Werror).
 * Zero 3-lane vectors.
 */

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include "ed_mat_studio.h"

#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

/* -------------------------------------------------------------------------- */
/* 1. Static Catalog (14 PBR + 4 Foliage + 3 System = 21 Assets)              */
/* -------------------------------------------------------------------------- */

static const float kPi      = 3.14159265358979323846f;
static const float kTwoPi   = 6.28318530717958647692f;
static const float kDeg2Rad = 0.01745329251994329577f;
static const float kRad2Deg = 57.2957795130823208768f;

static const EdMatAssetInfo kAssets[ED_MAT_ASSET_TOTAL] = {
    /* 14 x 1024^2 PBR materials (PBR_MAT_*) */
    { ED_MAT_KIND_PBR, PBR_MAT_MEADOW_GRASS, 1024u, 1024u, 11u, 0xFF5A7A38u, false, 0,0,0, "meadow_grass", "Meadow Grass", "RGBA8_sRGB + RGBA8", "Terrain" },
    { ED_MAT_KIND_PBR, PBR_MAT_DIRT_PATH,    1024u, 1024u, 11u, 0xFF7B5E43u, false, 0,0,0, "dirt_path",    "Dirt Path",    "RGBA8_sRGB + RGBA8", "Terrain" },
    { ED_MAT_KIND_PBR, PBR_MAT_CLIFF_ROCK,   1024u, 1024u, 11u, 0xFF696B70u, false, 0,0,0, "cliff_rock",   "Cliff Rock",   "RGBA8_sRGB + RGBA8", "Terrain" },
    { ED_MAT_KIND_PBR, PBR_MAT_MOSS,         1024u, 1024u, 11u, 0xFF47632Bu, false, 0,0,0, "moss",         "Moss",         "RGBA8_sRGB + RGBA8", "Terrain" },
    { ED_MAT_KIND_PBR, PBR_MAT_POND_SAND,    1024u, 1024u, 11u, 0xFFB59D72u, false, 0,0,0, "pond_sand",    "Pond Sand",    "RGBA8_sRGB + RGBA8", "Terrain" },
    { ED_MAT_KIND_PBR, PBR_MAT_SNOW,         1024u, 1024u, 11u, 0xFFDCE3ECu, false, 0,0,0, "snow",         "Snow",         "RGBA8_sRGB + RGBA8", "Terrain" },
    { ED_MAT_KIND_PBR, PBR_MAT_ASHLAR_STONE, 1024u, 1024u, 11u, 0xFF8A857Cu, false, 0,0,0, "ashlar_stone", "Ashlar Stone", "RGBA8_sRGB + RGBA8", "Arch"    },
    { ED_MAT_KIND_PBR, PBR_MAT_FLAGSTONE,    1024u, 1024u, 11u, 0xFF75726Cu, false, 0,0,0, "flagstone",    "Flagstone",    "RGBA8_sRGB + RGBA8", "Arch"    },
    { ED_MAT_KIND_PBR, PBR_MAT_BARK_PINE,    1024u, 1024u, 11u, 0xFF563D2Du, false, 0,0,0, "bark_pine",    "Bark Pine",    "RGBA8_sRGB + RGBA8", "Arch"    },
    { ED_MAT_KIND_PBR, PBR_MAT_BARK_BIRCH,   1024u, 1024u, 11u, 0xFFCFC8BCu, false, 0,0,0, "bark_birch",   "Bark Birch",   "RGBA8_sRGB + RGBA8", "Arch"    },
    { ED_MAT_KIND_PBR, PBR_MAT_TIMBER_WOOD,  1024u, 1024u, 11u, 0xFF7C5636u, false, 0,0,0, "timber_wood",  "Timber Wood",  "RGBA8_sRGB + RGBA8", "Arch"    },
    { ED_MAT_KIND_PBR, PBR_MAT_LEATHER_WRAP, 1024u, 1024u, 11u, 0xFF6B3E26u, false, 0,0,0, "leather_wrap", "Leather Wrap", "RGBA8_sRGB + RGBA8", "Arch"    },
    { ED_MAT_KIND_PBR, PBR_MAT_STRAW_TARGET, 1024u, 1024u, 11u, 0xFFC29E4Fu, false, 0,0,0, "straw_target", "Straw Target", "RGBA8_sRGB + RGBA8", "Arch"    },
    { ED_MAT_KIND_PBR, PBR_MAT_FORGED_METAL, 1024u, 1024u, 11u, 0xFF6E747Eu, true,  0,0,0, "forged_metal", "Forged Metal", "RGBA8_sRGB + RGBA8", "Arch"    },

    /* 4 x 512^2 foliage cards (FOL_*) */
    { ED_MAT_KIND_FOLIAGE, FOL_PINE_BOUGH,     512u, 512u, 10u, 0xFF315435u, false, 0,0,0, "fol_pine_bough",     "Pine Bough",     "RGBA8_sRGB + RGBA8", "Foliage" },
    { ED_MAT_KIND_FOLIAGE, FOL_AUTUMN_CLUSTER, 512u, 512u, 10u, 0xFFC4632Bu, false, 0,0,0, "fol_autumn_cluster", "Autumn Cluster", "RGBA8_sRGB + RGBA8", "Foliage" },
    { ED_MAT_KIND_FOLIAGE, FOL_WILDFLOWER,     512u, 512u, 10u, 0xFFD9A93Eu, false, 0,0,0, "fol_wildflower",     "Wildflower",     "RGBA8_sRGB + RGBA8", "Foliage" },
    { ED_MAT_KIND_FOLIAGE, FOL_GRASS_REED,     512u, 512u, 10u, 0xFF6D8C42u, false, 0,0,0, "fol_grass_reed",     "Grass Reed",     "RGBA8_sRGB + RGBA8", "Foliage" },

    /* 3 system textures */
    { ED_MAT_KIND_DETAIL_NRM, 0u, 512u, 512u, 10u, 0xFF8080FFu, false, 0,0,0, "detail_nrm", "detailNrm", "RGBA8Unorm",      "System" },
    { ED_MAT_KIND_BRDF_LUT,   0u, 256u, 256u,  1u, 0xFFC45A20u, false, 0,0,0, "brdf_lut",   "brdfLut",   "RG16Float",       "System" },
    { ED_MAT_KIND_SKY_IBL,    0u, 128u, 128u,  6u, 0xFF6E98C8u, false, 0,0,0, "sky_ibl",    "skyIbl",    "RGBA16Float Cube","System" },
};

static uint64_t g_tmp_seq = 0u;

/* -------------------------------------------------------------------------- */
/* 2. Opaque ObjC-ARC GPU Holder                                              */
/* -------------------------------------------------------------------------- */

@interface EdMatStudioGpu : NSObject
@property (nonatomic, strong) id<MTLRenderPipelineState> pso;
@property (nonatomic, strong) id<MTLTexture>             previewTex;
@property (nonatomic, strong) id<MTLBuffer>              overrideBuf;
@property (nonatomic, assign) uint32_t                   syncedGen;
@end

@implementation EdMatStudioGpu
@end

static inline EdMatStudioGpu *em_gpu(const EdMatStudio *s) {
    return (s && s->gpu_opaque) ? (__bridge EdMatStudioGpu *)s->gpu_opaque : nil;
}

/* -------------------------------------------------------------------------- */
/* 3. Small Pure Helpers                                                      */
/* -------------------------------------------------------------------------- */

static inline float em_clampf(float v, float lo, float hi, float fallback) {
    if (!isfinite(v)) return fallback;
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

static inline float em_wrap_pi(float a) {
    if (!isfinite(a)) return 0.0f;
    while (a >  kPi) a -= kTwoPi;
    while (a < -kPi) a += kTwoPi;
    return a;
}

static inline uint32_t em_clamp_dim(uint32_t dim) {
    if (dim == 0u) return ED_MAT_PREVIEW_DIM_DEFAULT;
    if (dim < 128u) return 128u;
    if (dim > 1024u) return 1024u;
    return dim;
}

static inline void em_copy_str(char *dst, size_t cap, const char *src) {
    if (!dst || cap == 0u) return;
    if (!src) { dst[0] = '\0'; return; }
    size_t n = strlen(src);
    if (n >= cap) n = cap - 1u;
    memcpy(dst, src, n);
    dst[n] = '\0';
}

static bool em_str_icontains(const char *hay, const char *needle) {
    if (!needle || needle[0] == '\0') return true;
    if (!hay) return false;
    size_t nlen = strlen(needle);
    for (const char *p = hay; *p; ++p) {
        size_t i = 0u;
        while (i < nlen && p[i] &&
               tolower((unsigned char)p[i]) == tolower((unsigned char)needle[i])) {
            ++i;
        }
        if (i == nlen) return true;
    }
    return false;
}

static inline void em_notify_override(EdMatStudio *s, uint32_t mat_idx) {
    s->override_gen++;
    s->dirty = true;
    if (s->callbacks.on_override_changed && mat_idx < ED_MAT_OVERRIDE_COUNT) {
        s->callbacks.on_override_changed(s->callbacks.user, mat_idx, &s->overrides[mat_idx]);
    }
}

/* -------------------------------------------------------------------------- */
/* 4. Override & Catalog API                                                  */
/* -------------------------------------------------------------------------- */

bool ed_mat_override_is_default(const EdMatOverride *ov) {
    if (!ov) return true;
    const EdMatOverride d = ed_mat_override_default();
    const float eps = 1e-4f;
    return fabsf(ov->tint_r       - d.tint_r)       <= eps &&
           fabsf(ov->tint_g       - d.tint_g)       <= eps &&
           fabsf(ov->tint_b       - d.tint_b)       <= eps &&
           fabsf(ov->uv_scale     - d.uv_scale)     <= eps &&
           fabsf(ov->normal_str   - d.normal_str)   <= eps &&
           fabsf(ov->rough_bias   - d.rough_bias)   <= eps &&
           fabsf(ov->ao_str       - d.ao_str)       <= eps &&
           fabsf(ov->parallax_str - d.parallax_str) <= eps;
}

EdMatOverride ed_mat_override_clamp(EdMatOverride ov) {
    ov.tint_r       = em_clampf(ov.tint_r,       0.0f,   2.0f, 1.0f);
    ov.tint_g       = em_clampf(ov.tint_g,       0.0f,   2.0f, 1.0f);
    ov.tint_b       = em_clampf(ov.tint_b,       0.0f,   2.0f, 1.0f);
    ov.uv_scale     = em_clampf(ov.uv_scale,     0.125f, 8.0f, 1.0f);
    ov.normal_str   = em_clampf(ov.normal_str,   0.0f,   3.0f, 1.0f);
    ov.rough_bias   = em_clampf(ov.rough_bias,  -0.8f,   0.8f, 0.0f);
    ov.ao_str       = em_clampf(ov.ao_str,       0.0f,   2.0f, 1.0f);
    ov.parallax_str = em_clampf(ov.parallax_str, 0.0f,   3.0f, 1.0f);
    return ov;
}

const EdMatAssetInfo *ed_mat_studio_asset_info(uint32_t flat_idx) {
    if (flat_idx >= ED_MAT_ASSET_TOTAL) return NULL;
    return &kAssets[flat_idx];
}

int32_t ed_mat_studio_find_slug(const char *slug) {
    if (!slug || !slug[0]) return -1;
    for (uint32_t i = 0u; i < ED_MAT_ASSET_TOTAL; ++i) {
        if (strcmp(kAssets[i].slug, slug) == 0) return (int32_t)i;
    }
    return -1;
}

/* -------------------------------------------------------------------------- */
/* 5. State Management & Uniform Packing                                      */
/* -------------------------------------------------------------------------- */

void ed_mat_studio_reset_view(EdMatStudio *s) {
    if (!s) return;
    s->yaw      = 0.52f;
    s->pitch    = 0.34f;
    s->cam_dist = 2.95f;
    s->pan_u    = 0.0f;
    s->pan_v    = 0.0f;
}

void ed_mat_studio_defaults(EdMatStudio *s, const char *overrides_path) {
    if (!s) return;
    void *keep_gpu = s->gpu_opaque;
    memset(s, 0, sizeof(*s));
    s->gpu_opaque    = keep_gpu;

    s->selected      = PBR_MAT_ASHLAR_STONE; /* shows relief/POM immediately */
    s->cat_filter    = 0;
    s->view_mode     = ED_MAT_VIEW_3D;
    s->shape         = ED_MAT_SHAPE_SPHERE;
    s->channel       = ED_MAT_CH_LIT;
    s->tile_count    = 1u;
    s->mip_level     = 0;
    s->preview_dim   = ED_MAT_PREVIEW_DIM_DEFAULT;
    s->image_slot    = ED_MAT_DEFAULT_IMAGE_SLOT;

    ed_mat_studio_reset_view(s);
    s->sun_azim      = 0.72f;  /* ~41 deg front-right golden hour */
    s->sun_elev      = 0.42f;  /* ~24 deg warm elevation          */
    s->exposure      = 0.90f;
    s->sun_intensity = 1.00f;
    s->ibl_intensity = 1.00f;
    s->rot_speed     = 0.42f;

    s->auto_rotate   = true;
    s->mip_lock_2d   = true;
    s->mip_lock_3d   = false;
    s->seam_grid     = false;
    s->use_detail    = false;
    s->sky_bg        = true;
    s->alpha_cut     = false;
    s->cube_cross    = false;
    s->checker       = true;
    s->dirty         = false;
    s->preview_ready = false;
    s->drag_mode     = ED_MAT_DRAG_NONE;
    s->override_gen  = 1u;

    EdMatOverride def = ed_mat_override_default();
    for (uint32_t i = 0u; i < ED_MAT_OVERRIDE_COUNT; ++i) {
        s->overrides[i] = def;
    }

    em_copy_str(s->overrides_path, sizeof(s->overrides_path),
                (overrides_path && overrides_path[0]) ? overrides_path : ED_MAT_OVERRIDES_REL_PATH);
    em_copy_str(s->sheet_path, sizeof(s->sheet_path), ED_MAT_SHEET_DEFAULT_PATH);
}

void ed_mat_studio_set_callbacks(EdMatStudio *s, EdMatStudioCallbacks cb) {
    if (!s) return;
    s->callbacks = cb;
}

void ed_mat_studio_set_image_slot(EdMatStudio *s, uint32_t slot_idx) {
    if (!s) return;
    if (slot_idx >= ED_UI_MAX_IMAGE_SLOTS) slot_idx = ED_MAT_DEFAULT_IMAGE_SLOT;
    EdMatStudioGpu *g = em_gpu(s);
    if (g && s->image_slot != slot_idx) {
        ed_ui_set_image_slot(s->image_slot, nil);
    }
    s->image_slot = slot_idx;
    if (g && g.previewTex) {
        ed_ui_set_image_slot(s->image_slot, g.previewTex);
    }
}

void ed_mat_studio_select(EdMatStudio *s, uint32_t flat_idx) {
    if (!s || flat_idx >= ED_MAT_ASSET_TOTAL) return;
    s->selected = flat_idx;
    const EdMatAssetInfo *info = &kAssets[flat_idx];
    int32_t max_mip = (int32_t)(info->mip_count > 0u ? info->mip_count - 1u : 0u);
    if (s->mip_level > max_mip) s->mip_level = max_mip;
    if (s->mip_level < 0) s->mip_level = 0;
}

void ed_mat_studio_select_pbr(EdMatStudio *s, uint32_t mat_idx) {
    if (!s || mat_idx >= ED_MAT_OVERRIDE_COUNT) return;
    ed_mat_studio_select(s, mat_idx);
}

void ed_mat_studio_reset_material(EdMatStudio *s, uint32_t mat_idx) {
    if (!s || mat_idx >= ED_MAT_OVERRIDE_COUNT) return;
    s->overrides[mat_idx] = ed_mat_override_default();
    em_notify_override(s, mat_idx);
}

void ed_mat_studio_reset_all(EdMatStudio *s) {
    if (!s) return;
    EdMatOverride def = ed_mat_override_default();
    for (uint32_t i = 0u; i < ED_MAT_OVERRIDE_COUNT; ++i) {
        s->overrides[i] = def;
    }
    s->override_gen++;
    s->dirty = true;
    if (s->callbacks.on_override_changed) {
        for (uint32_t i = 0u; i < ED_MAT_OVERRIDE_COUNT; ++i) {
            s->callbacks.on_override_changed(s->callbacks.user, i, &s->overrides[i]);
        }
    }
}

void ed_mat_studio_step(EdMatStudio *s, float dt) {
    if (!s) return;
    float cdt = em_clampf(dt, 0.0f, 0.25f, 0.0f);
    s->time_s += cdt;
    if (s->view_mode == ED_MAT_VIEW_3D && s->auto_rotate && s->drag_mode != ED_MAT_DRAG_ORBIT) {
        s->yaw = em_wrap_pi(s->yaw + s->rot_speed * cdt);
    }
}

void ed_mat_studio_build_uniforms(const EdMatStudio *s, EdMatPreviewUniforms *out) {
    if (!out) return;
    memset(out, 0, sizeof(*out));
    if (!s) {
        out->ov = ed_mat_override_default();
        return;
    }
    uint32_t sel = s->selected < ED_MAT_ASSET_TOTAL ? s->selected : 0u;
    const EdMatAssetInfo *info = &kAssets[sel];
    uint32_t max_mip = info->mip_count > 0u ? info->mip_count - 1u : 0u;

    uint32_t flags = ED_MAT_FLAG_NONE;
    bool lock = (s->view_mode == ED_MAT_VIEW_2D) ? s->mip_lock_2d : s->mip_lock_3d;
    if (lock)          flags |= ED_MAT_FLAG_MIP_LOCK;
    if (s->seam_grid)  flags |= ED_MAT_FLAG_SEAM_GRID;
    if (s->use_detail) flags |= ED_MAT_FLAG_USE_DETAIL;
    if (s->sky_bg)     flags |= ED_MAT_FLAG_SKY_BG;
    if (s->alpha_cut)  flags |= ED_MAT_FLAG_ALPHA_CUT;
    if (s->cube_cross) flags |= ED_MAT_FLAG_CUBE_CROSS;
    if (s->checker)    flags |= ED_MAT_FLAG_CHECKER;

    out->asset_kind    = (ed_u32)info->kind;
    out->asset_index   = info->layer;
    out->view_mode     = (ed_u32)s->view_mode;
    out->shape         = (ed_u32)s->shape;
    out->channel       = (ed_u32)s->channel;
    out->tile_count    = (s->tile_count == 4u) ? 4u : ((s->tile_count == 2u) ? 2u : 1u);
    out->flags         = flags;
    out->resolution    = em_clamp_dim(s->preview_dim);

    out->mip_level     = em_clampf((float)s->mip_level, 0.0f, (float)max_mip, 0.0f);
    out->yaw           = isfinite(s->yaw) ? s->yaw : 0.0f;
    out->pitch         = em_clampf(s->pitch, -1.35f, 1.35f, 0.34f);
    out->cam_dist      = em_clampf(s->cam_dist, 1.45f, 6.0f, 2.95f);

    out->sun_azim      = isfinite(s->sun_azim) ? s->sun_azim : 0.72f;
    out->sun_elev      = em_clampf(s->sun_elev, -0.25f, 1.50f, 0.42f);
    out->exposure      = em_clampf(s->exposure, 0.1f, 4.0f, 0.90f);
    out->sun_intensity = em_clampf(s->sun_intensity, 0.0f, 4.0f, 1.0f);

    out->pan_u         = isfinite(s->pan_u) ? s->pan_u : 0.0f;
    out->pan_v         = isfinite(s->pan_v) ? s->pan_v : 0.0f;
    out->ibl_intensity = em_clampf(s->ibl_intensity, 0.0f, 4.0f, 1.0f);
    out->time_s        = isfinite(s->time_s) ? s->time_s : 0.0f;

    if (info->kind == ED_MAT_KIND_PBR && info->layer < ED_MAT_OVERRIDE_COUNT) {
        out->ov = ed_mat_override_clamp(s->overrides[info->layer]);
    } else {
        out->ov = ed_mat_override_default();
    }
}

const EdMatOverride *ed_mat_studio_overrides(const EdMatStudio *s) {
    return s ? s->overrides : NULL;
}

uint32_t ed_mat_studio_override_gen(const EdMatStudio *s) {
    return s ? s->override_gen : 0u;
}

/* -------------------------------------------------------------------------- */
/* 6. APFS-Safe Atomic JSON Save / Load (`assets/materials/overrides.json`)   */
/* -------------------------------------------------------------------------- */

static bool em_atomic_write_bytes(const char *dst_path, const void *bytes, size_t len) {
    if (!dst_path || !dst_path[0] || (!bytes && len > 0u)) return false;

    @autoreleasepool {
        NSString *dst = [NSString stringWithUTF8String:dst_path];
        if (!dst) return false;
        NSString *dir = [dst stringByDeletingLastPathComponent];
        if (dir.length > 0) {
            NSError *dirErr = nil;
            if (![[NSFileManager defaultManager] createDirectoryAtPath:dir
                                           withIntermediateDirectories:YES
                                                            attributes:nil
                                                                 error:&dirErr]) {
                return false;
            }
        }

        NSString *base = [dst lastPathComponent];
        uint64_t seq = ++g_tmp_seq;
        /* Never name temp files *.cjson (pack_creatures.py rglobs *.cjson). */
        NSString *tmpName = [NSString stringWithFormat:@".%@.tmp.%d.%llu",
                             base, (int)getpid(), (unsigned long long)seq];
        NSString *tmp = (dir.length > 0) ? [dir stringByAppendingPathComponent:tmpName] : tmpName;
        const char *tmp_c = [tmp fileSystemRepresentation];
        const char *dst_c = [dst fileSystemRepresentation];
        if (!tmp_c || !dst_c) return false;

        int fd = open(tmp_c, O_WRONLY | O_CREAT | O_EXCL | O_TRUNC, 0644);
        if (fd < 0) return false;

        const uint8_t *p = (const uint8_t *)bytes;
        size_t rem = len;
        bool ok = true;
        while (rem > 0u) {
            ssize_t w = write(fd, p, rem);
            if (w < 0) {
                if (errno == EINTR) continue;
                ok = false;
                break;
            }
            p += (size_t)w;
            rem -= (size_t)w;
        }

        if (ok) {
#ifdef F_FULLFSYNC
            if (fcntl(fd, F_FULLFSYNC) != 0 && fsync(fd) != 0) ok = false;
#else
            if (fsync(fd) != 0) ok = false;
#endif
        }
        if (close(fd) != 0) ok = false;

        if (ok && rename(tmp_c, dst_c) != 0) {
            ok = false;
        }
        if (!ok) {
            unlink(tmp_c);
        }
        return ok;
    }
}

static float em_json_f32(NSDictionary *d, NSString *key, float fallback) {
    id v = d[key];
    if ([v isKindOfClass:[NSNumber class]]) {
        double dv = [(NSNumber *)v doubleValue];
        if (isfinite(dv)) return (float)dv;
    }
    return fallback;
}

static EdMatOverride em_parse_override_dict(NSDictionary *d) {
    EdMatOverride ov = ed_mat_override_default();
    if (![d isKindOfClass:[NSDictionary class]]) return ov;
    ov.tint_r       = em_json_f32(d, @"tint_r",       ov.tint_r);
    ov.tint_g       = em_json_f32(d, @"tint_g",       ov.tint_g);
    ov.tint_b       = em_json_f32(d, @"tint_b",       ov.tint_b);
    ov.uv_scale     = em_json_f32(d, @"uv_scale",     ov.uv_scale);
    ov.normal_str   = em_json_f32(d, @"normal_str",   ov.normal_str);
    ov.rough_bias   = em_json_f32(d, @"rough_bias",   ov.rough_bias);
    ov.ao_str       = em_json_f32(d, @"ao_str",       ov.ao_str);
    ov.parallax_str = em_json_f32(d, @"parallax_str", ov.parallax_str);
    return ed_mat_override_clamp(ov);
}

extern void ed_core_resolve_write_path(const char *rel_or_dev, char *out, size_t cap);
extern void ed_core_resolve_read_path(const char *rel_or_dev, char *out, size_t cap);

bool ed_mat_studio_save_overrides(EdMatStudio *s, const char *path_or_null) {
    if (!s) return false;
    const char *raw_path = (path_or_null && path_or_null[0]) ? path_or_null : s->overrides_path;
    if (!raw_path[0]) raw_path = ED_MAT_OVERRIDES_REL_PATH;
    char path_buf[1024];
    ed_core_resolve_write_path(raw_path, path_buf, sizeof(path_buf));
    const char *path = path_buf;

    @autoreleasepool {
        NSMutableDictionary *mats = [NSMutableDictionary dictionaryWithCapacity:ED_MAT_OVERRIDE_COUNT];
        for (uint32_t i = 0u; i < ED_MAT_OVERRIDE_COUNT; ++i) {
            EdMatOverride ov = ed_mat_override_clamp(s->overrides[i]);
            NSString *slug = [NSString stringWithUTF8String:kAssets[i].slug];
            mats[slug] = @{
                @"index":        @(i),
                @"tint_r":       @(ov.tint_r),
                @"tint_g":       @(ov.tint_g),
                @"tint_b":       @(ov.tint_b),
                @"uv_scale":     @(ov.uv_scale),
                @"normal_str":   @(ov.normal_str),
                @"rough_bias":   @(ov.rough_bias),
                @"ao_str":       @(ov.ao_str),
                @"parallax_str": @(ov.parallax_str),
            };
        }
        NSDictionary *root = @{
            @"schema":    @(ED_MAT_STUDIO_SCHEMA),
            @"count":     @(ED_MAT_OVERRIDE_COUNT),
            @"materials": mats,
        };

        NSError *err = nil;
        NSJSONWritingOptions opts = NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys;
        NSData *data = [NSJSONSerialization dataWithJSONObject:root options:opts error:&err];
        if (!data || err) return false;

        NSMutableData *buf = [data mutableCopy];
        const char nl = '\n';
        [buf appendBytes:&nl length:1u];

        if (!em_atomic_write_bytes(path, buf.bytes, (size_t)buf.length)) {
            return false;
        }
        s->dirty = false;
        return true;
    }
}

bool ed_mat_studio_load_overrides(EdMatStudio *s, const char *path_or_null) {
    if (!s) return false;
    const char *raw_path = (path_or_null && path_or_null[0]) ? path_or_null : s->overrides_path;
    if (!raw_path[0]) raw_path = ED_MAT_OVERRIDES_REL_PATH;
    char path_buf[1024];
    ed_core_resolve_read_path(raw_path, path_buf, sizeof(path_buf));
    const char *path = path_buf;

    @autoreleasepool {
        NSString *nsPath = [NSString stringWithUTF8String:path];
        if (!nsPath) return false;
        NSData *data = [NSData dataWithContentsOfFile:nsPath];
        if (!data || data.length == 0u) return false;

        NSError *err = nil;
        id root = [NSJSONSerialization JSONObjectWithData:data options:0 error:&err];
        if (err || ![root isKindOfClass:[NSDictionary class]]) return false;

        NSDictionary *rootDict = (NSDictionary *)root;
        id schemaObj = rootDict[@"schema"];
        if (schemaObj && [schemaObj isKindOfClass:[NSNumber class]]) {
            if ([(NSNumber *)schemaObj unsignedIntValue] > ED_MAT_STUDIO_SCHEMA) {
                return false;
            }
        }

        id matsObj = rootDict[@"materials"];
        EdMatOverride next[ED_MAT_OVERRIDE_COUNT];
        EdMatOverride def = ed_mat_override_default();
        for (uint32_t i = 0u; i < ED_MAT_OVERRIDE_COUNT; ++i) next[i] = def;

        if ([matsObj isKindOfClass:[NSDictionary class]]) {
            NSDictionary *md = (NSDictionary *)matsObj;
            for (uint32_t i = 0u; i < ED_MAT_OVERRIDE_COUNT; ++i) {
                NSString *slug = [NSString stringWithUTF8String:kAssets[i].slug];
                id entry = md[slug];
                if ([entry isKindOfClass:[NSDictionary class]]) {
                    next[i] = em_parse_override_dict((NSDictionary *)entry);
                }
            }
        } else if ([matsObj isKindOfClass:[NSArray class]]) {
            NSArray *ma = (NSArray *)matsObj;
            NSUInteger n = ma.count < ED_MAT_OVERRIDE_COUNT ? ma.count : ED_MAT_OVERRIDE_COUNT;
            for (NSUInteger i = 0u; i < n; ++i) {
                if ([ma[i] isKindOfClass:[NSDictionary class]]) {
                    next[i] = em_parse_override_dict((NSDictionary *)ma[i]);
                }
            }
        } else {
            return false;
        }

        memcpy(s->overrides, next, sizeof(next));
        s->override_gen++;
        s->dirty = false;
        if (s->callbacks.on_override_changed) {
            for (uint32_t i = 0u; i < ED_MAT_OVERRIDE_COUNT; ++i) {
                s->callbacks.on_override_changed(s->callbacks.user, i, &s->overrides[i]);
            }
        }
        return true;
    }
}

/* -------------------------------------------------------------------------- */
/* 7. Metal 3.2 Offscreen Preview Lifecycle & Render                          */
/* -------------------------------------------------------------------------- */

static id<MTLTexture> em_make_preview_tex(id<MTLDevice> dev, uint32_t dim) {
    MTLTextureDescriptor *td =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm_sRGB
                                                           width:dim
                                                          height:dim
                                                       mipmapped:NO];
    td.usage       = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    td.storageMode = MTLStorageModePrivate;
    id<MTLTexture> tex = [dev newTextureWithDescriptor:td];
    tex.label = @"bow.ed_mat_studio.preview";
    return tex;
}

bool ed_mat_studio_init(EdMatStudio *s,
                        id<MTLDevice> dev,
                        id<MTLLibrary> lib,
                        uint32_t preview_dim,
                        uint32_t image_slot) {
    if (!s || !dev || !lib) return false;
    ed_mat_studio_shutdown(s);

    uint32_t dim  = em_clamp_dim(preview_dim);
    uint32_t slot = (image_slot < ED_UI_MAX_IMAGE_SLOTS) ? image_slot : ED_MAT_DEFAULT_IMAGE_SLOT;

    id<MTLFunction> vs = [lib newFunctionWithName:@"ed_mat_preview_vs"];
    id<MTLFunction> fs = [lib newFunctionWithName:@"ed_mat_preview_fs"];
    if (!vs || !fs) return false;

    MTLRenderPipelineDescriptor *pd = [[MTLRenderPipelineDescriptor alloc] init];
    pd.label = @"bow.ed_mat_studio.pso";
    pd.vertexFunction   = vs;
    pd.fragmentFunction = fs;
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm_sRGB;
    pd.colorAttachments[0].blendingEnabled = NO;

    NSError *err = nil;
    id<MTLRenderPipelineState> pso = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
    if (!pso || err) return false;

    id<MTLTexture> tex = em_make_preview_tex(dev, dim);
    if (!tex) return false;

    const NSUInteger ovBytes = (NSUInteger)(sizeof(EdMatOverride) * ED_MAT_OVERRIDE_COUNT);
    id<MTLBuffer> ovBuf = [dev newBufferWithBytes:s->overrides
                                           length:ovBytes
                                          options:MTLResourceStorageModeShared];
    if (!ovBuf) return false;
    ovBuf.label = @"bow.ed_mat_studio.overrides";

    EdMatStudioGpu *g = [[EdMatStudioGpu alloc] init];
    g.pso         = pso;
    g.previewTex  = tex;
    g.overrideBuf = ovBuf;
    g.syncedGen   = s->override_gen;

    s->gpu_opaque    = (void *)CFBridgingRetain(g);
    s->preview_dim   = dim;
    s->image_slot    = slot;
    s->preview_ready = false;
    ed_ui_set_image_slot(slot, tex);
    return true;
}

bool ed_mat_studio_resize(EdMatStudio *s, id<MTLDevice> dev, uint32_t preview_dim) {
    EdMatStudioGpu *g = em_gpu(s);
    if (!s || !dev || !g) return false;
    uint32_t dim = em_clamp_dim(preview_dim);
    if (g.previewTex && s->preview_dim == dim) return true;
    id<MTLTexture> tex = em_make_preview_tex(dev, dim);
    if (!tex) return false;
    g.previewTex     = tex;
    s->preview_dim   = dim;
    s->preview_ready = false;
    ed_ui_set_image_slot(s->image_slot, tex);
    return true;
}

void ed_mat_studio_shutdown(EdMatStudio *s) {
    if (!s) return;
    if (s->gpu_opaque) {
        if (s->image_slot < ED_UI_MAX_IMAGE_SLOTS) {
            ed_ui_set_image_slot(s->image_slot, nil);
        }
        CFBridgingRelease(s->gpu_opaque);
        s->gpu_opaque = NULL;
    }
    s->preview_ready = false;
}

id<MTLTexture> ed_mat_studio_preview_texture(const EdMatStudio *s) {
    EdMatStudioGpu *g = em_gpu(s);
    return g ? g.previewTex : nil;
}

id<MTLBuffer> ed_mat_studio_override_buffer(EdMatStudio *s) {
    EdMatStudioGpu *g = em_gpu(s);
    if (!g || !g.overrideBuf) return nil;
    if (g.syncedGen != s->override_gen) {
        memcpy([g.overrideBuf contents], s->overrides,
               sizeof(EdMatOverride) * ED_MAT_OVERRIDE_COUNT);
        g.syncedGen = s->override_gen;
    }
    return g.overrideBuf;
}

static bool em_bank_ready(const PbrTexBank *b) {
    return b &&
           b->pbrAlbedoAo && b->pbrNrmRh &&
           b->folAlbedoA  && b->folNrmRt &&
           b->detailNrm   && b->brdfLut  && b->skyIbl &&
           b->anisoSampler && b->clampSampler;
}

bool ed_mat_studio_render(EdMatStudio *s,
                          id<MTLCommandBuffer> cb,
                          const PbrTexBank *bank,
                          float dt) {
    if (!s) return false;
    ed_mat_studio_step(s, dt);

    EdMatStudioGpu *g = em_gpu(s);
    if (!g || !g.pso || !g.previewTex || !cb || !em_bank_ready(bank)) {
        return false;
    }

    (void)ed_mat_studio_override_buffer(s);

    EdMatPreviewUniforms u;
    ed_mat_studio_build_uniforms(s, &u);

    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture     = g.previewTex;
    rp.colorAttachments[0].loadAction  = MTLLoadActionDontCare; /* fullscreen tri */
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;

    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
    if (!enc) return false;
    enc.label = @"bow.ed_mat_studio.pass";

    MTLViewport vp = { 0.0, 0.0, (double)u.resolution, (double)u.resolution, 0.0, 1.0 };
    [enc setViewport:vp];
    [enc setCullMode:MTLCullModeNone];
    [enc setRenderPipelineState:g.pso];
    [enc setFragmentBytes:&u length:sizeof(u) atIndex:0];

    [enc setFragmentTexture:bank->pbrAlbedoAo atIndex:0];
    [enc setFragmentTexture:bank->pbrNrmRh    atIndex:1];
    [enc setFragmentTexture:bank->folAlbedoA  atIndex:2];
    [enc setFragmentTexture:bank->folNrmRt    atIndex:3];
    [enc setFragmentTexture:bank->detailNrm   atIndex:4];
    [enc setFragmentTexture:bank->brdfLut     atIndex:5];
    [enc setFragmentTexture:bank->skyIbl      atIndex:6];

    [enc setFragmentSamplerState:bank->anisoSampler atIndex:0];
    [enc setFragmentSamplerState:bank->clampSampler atIndex:1];

    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [enc endEncoding];

    ed_ui_set_image_slot(s->image_slot, g.previewTex);
    s->preview_ready = true;
    return true;
}

/* -------------------------------------------------------------------------- */
/* 8. Immediate-Mode `ed_ui` Widgets                                          */
/* -------------------------------------------------------------------------- */

static uint32_t em_draw_browser(EdMatStudio *s, float list_h) {
    uint32_t act = ED_MAT_ACT_NONE;
    static const char *const kCats[4] = { "All", "PBR", "Fol", "Sys" };
    s->cat_filter = ed_ui_tabs("mat_cat", kCats, 4, s->cat_filter);
    ed_ui_search_box("mat_search", s->search, sizeof(s->search), "Filter assets...");

    uint32_t matches[ED_MAT_ASSET_TOTAL];
    int match_n = 0;
    for (uint32_t i = 0u; i < ED_MAT_ASSET_TOTAL; ++i) {
        const EdMatAssetInfo *a = &kAssets[i];
        if (s->cat_filter == 1 && a->kind != ED_MAT_KIND_PBR) continue;
        if (s->cat_filter == 2 && a->kind != ED_MAT_KIND_FOLIAGE) continue;
        if (s->cat_filter == 3 && a->kind <  ED_MAT_KIND_DETAIL_NRM) continue;
        if (s->search[0] != '\0' &&
            !em_str_icontains(a->name, s->search) &&
            !em_str_icontains(a->slug, s->search) &&
            !em_str_icontains(a->group, s->search)) {
            continue;
        }
        matches[match_n++] = i;
    }

    const EdInput *in = ed_ui_get_input();
    const float row_h = 22.0f;
    EdListRange rg = ed_ui_list_begin("mat_asset_list", match_n, row_h, list_h);
    for (int r = rg.first; r < rg.last && r < match_n; ++r) {
        uint32_t idx = matches[r];
        const EdMatAssetInfo *a = &kAssets[idx];
        bool sel = (s->selected == idx);
        bool mod = (a->kind == ED_MAT_KIND_PBR) &&
                   !ed_mat_override_is_default(&s->overrides[a->layer]);

        EdRect rr = ed_ui_next_rect(row_h);
        bool hov = in && ed_ui_rect_contains(rr, in->mx, in->my) &&
                   !ed_ui_is_any_active() && s->drag_mode == ED_MAT_DRAG_NONE;
        if (hov && (in->pressed & ED_MB_LEFT) != 0u) {
            ed_mat_studio_select(s, idx);
            sel = true;
            act |= ED_MAT_ACT_SELECTION;
        }

        if (sel || hov) {
            uint32_t bg = sel ? 0x385E9EFFu : ED_COL_HOVER;
            uint32_t bd = sel ? ED_COL_ACCENT : 0u;
            ed_ui_draw_rect(rr, 3.0f, bg, bd, sel ? 1.0f : 0.0f);
        }

        /* Color swatch */
        EdRect sw = { rr.x + 5.0f, rr.y + 5.0f, 12.0f, 12.0f };
        ed_ui_draw_rect(sw, 2.0f, a->swatch_argb, ED_COL_BORDER, 1.0f);

        /* Compact right-side dimension tag */
        const char *tag = "1K";
        if (a->kind == ED_MAT_KIND_FOLIAGE || a->kind == ED_MAT_KIND_DETAIL_NRM) tag = "512";
        else if (a->kind == ED_MAT_KIND_BRDF_LUT) tag = "256";
        else if (a->kind == ED_MAT_KIND_SKY_IBL)  tag = "Cube";

        float tag_w = 32.0f;
        float dot_w = mod ? 10.0f : 0.0f;
        EdRect lr = { rr.x + 22.0f, rr.y,
                      fmaxf(16.0f, rr.w - 26.0f - tag_w - dot_w), rr.h };
        ed_ui_label_at(lr, a->name, sel ? ED_FONT_UI_SEMI : ED_FONT_UI,
                       sel ? ED_COL_TEXT_PRIMARY : ED_COL_TEXT_SECONDARY, -1);

        if (mod) {
            EdVec2 dc = { rr.x + rr.w - tag_w - 8.0f, rr.y + rr.h * 0.5f };
            ed_ui_draw_circle(dc, 2.8f, ED_COL_GOLD, 0u, 0.0f);
        }

        EdRect tr = { rr.x + rr.w - tag_w - 4.0f, rr.y, tag_w, rr.h };
        ed_ui_label_at(tr, tag, ED_FONT_MONO, ED_COL_TEXT_MUTED, 1);
    }
    ed_ui_list_end();

    if (match_n == 0) {
        ed_ui_label("No matching assets", ED_FONT_UI_SM, ED_COL_TEXT_MUTED);
    }
    return act;
}

static void em_handle_preview_input(EdMatStudio *s, EdRect pr) {
    const EdInput *in = ed_ui_get_input();
    if (!in) return;

    if (in->focus_lost || (in->buttons & (ED_MB_LEFT | ED_MB_RIGHT)) == 0u) {
        if (s->drag_mode == ED_MAT_DRAG_ORBIT ||
            s->drag_mode == ED_MAT_DRAG_PAN ||
            s->drag_mode == ED_MAT_DRAG_SUN) {
            s->drag_mode = ED_MAT_DRAG_NONE;
        }
    }

    bool hov = ed_ui_rect_contains(pr, in->mx, in->my) && !ed_ui_is_any_active();
    if (hov && s->drag_mode == ED_MAT_DRAG_NONE) {
        if ((in->pressed & ED_MB_LEFT) != 0u) {
            if (in->clicks >= 2u) {
                ed_mat_studio_reset_view(s);
            } else if ((in->mods & ED_MOD_SHIFT) != 0u) {
                s->drag_mode = ED_MAT_DRAG_SUN;
            } else {
                s->drag_mode = (s->view_mode == ED_MAT_VIEW_3D)
                    ? ED_MAT_DRAG_ORBIT : ED_MAT_DRAG_PAN;
            }
        } else if ((in->pressed & ED_MB_RIGHT) != 0u) {
            s->drag_mode = ED_MAT_DRAG_SUN;
        }

        if (s->view_mode == ED_MAT_VIEW_3D && fabsf(in->scroll_y) > 1e-4f) {
            float step = in->precise_scroll ? (in->scroll_y * 0.008f) : (in->scroll_y * 0.14f);
            s->cam_dist = em_clampf(s->cam_dist - step, 1.55f, 5.2f, 2.95f);
        }
    }

    if (s->drag_mode == ED_MAT_DRAG_ORBIT) {
        s->yaw   = em_wrap_pi(s->yaw + in->dx * 0.012f);
        s->pitch = em_clampf(s->pitch + in->dy * 0.010f, -1.30f, 1.30f, 0.34f);
        ed_ui_set_cursor_hint(ED_CURSOR_HAND);
    } else if (s->drag_mode == ED_MAT_DRAG_PAN) {
        float inv = 1.0f / fmaxf(pr.w, 64.0f);
        s->pan_u -= in->dx * inv;
        s->pan_v -= in->dy * inv;
        ed_ui_set_cursor_hint(ED_CURSOR_HAND);
    } else if (s->drag_mode == ED_MAT_DRAG_SUN) {
        s->sun_azim = em_wrap_pi(s->sun_azim + in->dx * 0.014f);
        s->sun_elev = em_clampf(s->sun_elev - in->dy * 0.011f, -0.15f, 1.48f, 0.42f);
        ed_ui_set_cursor_hint(ED_CURSOR_CROSSHAIR);
    } else if (hov) {
        ed_ui_set_cursor_hint(ED_CURSOR_HAND);
    }
}

static void em_draw_sun_pad(EdMatStudio *s, float size_pt) {
    EdRect row = ed_ui_next_rect(size_pt);
    float d = fminf(size_pt, row.w);
    EdRect pr = { row.x + (row.w - d) * 0.5f, row.y, d, d };
    float rad = d * 0.5f - 4.0f;
    EdVec2 c  = { pr.x + d * 0.5f, pr.y + d * 0.5f };

    ed_ui_draw_circle(c, rad, ED_COL_INPUT_WELL, ED_COL_BORDER, 1.0f);
    ed_ui_draw_circle(c, rad * 0.5f, 0u, 0x18FFFFFFu, 1.0f);
    ed_ui_draw_line((EdVec2){ c.x - rad, c.y }, (EdVec2){ c.x + rad, c.y }, 1.0f, 0x18FFFFFFu, false);
    ed_ui_draw_line((EdVec2){ c.x, c.y - rad }, (EdVec2){ c.x, c.y + rad }, 1.0f, 0x18FFFFFFu, false);

    const EdInput *in = ed_ui_get_input();
    if (in) {
        if (in->focus_lost || (in->buttons & ED_MB_LEFT) == 0u) {
            if (s->drag_mode == ED_MAT_DRAG_PAD) s->drag_mode = ED_MAT_DRAG_NONE;
        }
        float dx = in->mx - c.x;
        float dy = in->my - c.y;
        bool inside = (dx * dx + dy * dy) <= (rad + 4.0f) * (rad + 4.0f);
        if (inside && !ed_ui_is_any_active() && s->drag_mode == ED_MAT_DRAG_NONE &&
            (in->pressed & ED_MB_LEFT) != 0u) {
            s->drag_mode = ED_MAT_DRAG_PAD;
        }
        if (s->drag_mode == ED_MAT_DRAG_PAD && rad > 4.0f) {
            float nx = dx / rad;
            float ny = dy / rad;
            float r  = sqrtf(nx * nx + ny * ny);
            if (r > 1.0f) { nx /= r; ny /= r; r = 1.0f; }
            /* Center = zenith (90 deg), rim = horizon (0 deg), bottom = +Z front */
            s->sun_azim = atan2f(nx, ny);
            s->sun_elev = (1.0f - r) * (kPi * 0.48f);
            ed_ui_set_cursor_hint(ED_CURSOR_CROSSHAIR);
        }
    }

    float r_norm = 1.0f - em_clampf(s->sun_elev / (kPi * 0.48f), 0.0f, 1.0f, 0.5f);
    EdVec2 sp = {
        c.x + sinf(s->sun_azim) * r_norm * rad,
        c.y + cosf(s->sun_azim) * r_norm * rad
    };
    ed_ui_draw_line(c, sp, 1.25f, 0x80F0B24Cu, false);
    ed_ui_draw_circle(sp, 4.5f, ED_COL_GOLD, ED_COL_TEXT_PRIMARY, 1.0f);
}

static uint32_t em_draw_inspector(EdMatStudio *s, const PbrTexBank *bank, float max_prev_pt) {
    uint32_t act = ED_MAT_ACT_NONE;
    uint32_t sel = s->selected < ED_MAT_ASSET_TOTAL ? s->selected : 0u;
    const EdMatAssetInfo *info = &kAssets[sel];
    int32_t max_mip = (int32_t)(info->mip_count > 0u ? info->mip_count - 1u : 0u);
    if (s->mip_level > max_mip) s->mip_level = max_mip;

    /* Header + 3D/2D mode switch */
    ed_ui_label_fmt(ED_FONT_UI_SEMI, ED_COL_TEXT_PRIMARY, "%s  ·  %ux%u",
                    info->name, info->width, info->height);
    static const char *const kModes[2] = { "3D Ball", "2D Tile" };
    s->view_mode = (EdMatViewMode)ed_ui_tabs("mat_view_mode", kModes, 2, (int)s->view_mode);

    /* Square offscreen preview image */
    EdRect avail = ed_ui_avail_rect();
    float side = fminf(fmaxf(avail.w, 120.0f), max_prev_pt);
    EdRect slot_r = ed_ui_next_rect(side);
    float dpr = ed_ui_get_dpr();
    float sq  = ed_ui_snap_pt(fminf(slot_r.w, slot_r.h), dpr);
    EdRect pr = {
        ed_ui_snap_pt(slot_r.x + (slot_r.w - sq) * 0.5f, dpr),
        ed_ui_snap_pt(slot_r.y, dpr),
        sq, sq
    };

    ed_ui_draw_rect(pr, ED_UI_RAD_CTRL, ED_COL_INPUT_WELL, ED_COL_BORDER, 1.0f);
    if (s->preview_ready) {
        EdRect ir = { pr.x + 1.0f, pr.y + 1.0f, fmaxf(0.0f, pr.w - 2.0f), fmaxf(0.0f, pr.h - 2.0f) };
        ed_ui_draw_image(ir, s->image_slot, 0.0f, 0.0f, 1.0f, 1.0f, 0xFFFFFFFFu);
    } else {
        ed_ui_label_at(pr, "Preview awaiting PbrTexBank", ED_FONT_UI_SM, ED_COL_TEXT_MUTED, 0);
    }
    em_handle_preview_input(s, pr);

    /* Compact metadata & interaction hint */
    uint32_t mip_w = info->width  >> (uint32_t)s->mip_level;
    uint32_t mip_h = info->height >> (uint32_t)s->mip_level;
    if (mip_w == 0u) mip_w = 1u;
    if (mip_h == 0u) mip_h = 1u;
    bool mip_locked = (s->view_mode == ED_MAT_VIEW_2D) ? s->mip_lock_2d : s->mip_lock_3d;
    if (mip_locked) {
        ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_MUTED, "%s  ·  m%d (%ux%u)",
                        info->format, s->mip_level, mip_w, mip_h);
    } else {
        ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_MUTED, "%s  ·  auto (%u mips)",
                        info->format, info->mip_count);
    }
    ed_ui_label(s->view_mode == ED_MAT_VIEW_3D
                    ? "Drag: orbit · Shift/R-drag: sun · Scroll: zoom"
                    : "Drag: pan · Shift/R-drag: sun · 2x-click: reset",
                ED_FONT_UI_SM, ED_COL_TEXT_MUTED);

    /* Mode-specific controls */
    if (s->view_mode == ED_MAT_VIEW_3D) {
        static const char *const kShapes[4] = { "Sphere", "Cube", "Cyl", "Plane" };
        ed_ui_row_begin(4, NULL);
        for (int i = 0; i < 4; ++i) {
            if (ed_ui_chip(kShapes[i], (int)s->shape == i)) {
                s->shape = (EdMatShape)i;
            }
        }
        ed_ui_row_end();

        ed_ui_row_begin(3, NULL);
        ed_ui_checkbox("Spin", &s->auto_rotate);
        ed_ui_checkbox("Sky BG", &s->sky_bg);
        ed_ui_checkbox("Mip Lock", &s->mip_lock_3d);
        ed_ui_row_end();

        if (s->mip_lock_3d && max_mip > 0) {
            ed_ui_slider_i32("Mip", &s->mip_level, 0, max_mip, 0);
        }
    } else {
        if (info->kind == ED_MAT_KIND_SKY_IBL) {
            ed_ui_row_begin(2, NULL);
            if (ed_ui_chip("Equirect", !s->cube_cross)) s->cube_cross = false;
            if (ed_ui_chip("4x3 Cross", s->cube_cross)) s->cube_cross = true;
            ed_ui_row_end();
        } else if (info->kind != ED_MAT_KIND_BRDF_LUT) {
            ed_ui_row_begin(3, NULL);
            if (ed_ui_chip("1x1", s->tile_count == 1u)) s->tile_count = 1u;
            if (ed_ui_chip("2x2", s->tile_count == 2u)) s->tile_count = 2u;
            if (ed_ui_chip("4x4", s->tile_count == 4u)) s->tile_count = 4u;
            ed_ui_row_end();
        }

        ed_ui_row_begin(2, NULL);
        ed_ui_checkbox("Seam Grid", &s->seam_grid);
        ed_ui_checkbox("Mip Lock", &s->mip_lock_2d);
        ed_ui_row_end();

        if (max_mip > 0) {
            uint32_t me = ed_ui_slider_i32("Mip", &s->mip_level, 0, max_mip, 0);
            if ((me & ED_EDIT_CHANGED) != 0u) s->mip_lock_2d = true;
        }
    }

    /* Channel selector (7 channels: 4 + 3 chips) */
    ed_ui_spacing(2.0f);
    ed_ui_row_begin(4, NULL);
    if (ed_ui_chip("Lit",    s->channel == ED_MAT_CH_LIT))       s->channel = ED_MAT_CH_LIT;
    if (ed_ui_chip("Albedo", s->channel == ED_MAT_CH_ALBEDO))    s->channel = ED_MAT_CH_ALBEDO;
    if (ed_ui_chip("Normal", s->channel == ED_MAT_CH_NORMAL))    s->channel = ED_MAT_CH_NORMAL;
    if (ed_ui_chip("Rough",  s->channel == ED_MAT_CH_ROUGHNESS)) s->channel = ED_MAT_CH_ROUGHNESS;
    ed_ui_row_end();

    const char *h_lbl = (info->kind == ED_MAT_KIND_FOLIAGE) ? "SSS" : "Height";
    ed_ui_row_begin(3, NULL);
    if (ed_ui_chip(h_lbl,   s->channel == ED_MAT_CH_HEIGHT)) s->channel = ED_MAT_CH_HEIGHT;
    if (ed_ui_chip("AO",    s->channel == ED_MAT_CH_AO))     s->channel = ED_MAT_CH_AO;
    if (ed_ui_chip("Alpha", s->channel == ED_MAT_CH_ALPHA))  s->channel = ED_MAT_CH_ALPHA;
    ed_ui_row_end();

    if (info->kind == ED_MAT_KIND_PBR) {
        ed_ui_checkbox("Blend detailNrm (RNM)", &s->use_detail);
    } else if (info->kind == ED_MAT_KIND_FOLIAGE) {
        ed_ui_row_begin(2, NULL);
        ed_ui_checkbox("Cutout 0.45", &s->alpha_cut);
        ed_ui_checkbox("Checker", &s->checker);
        ed_ui_row_end();
    }

    /* Golden-Hour Sun & IBL */
    if (ed_ui_section("Lighting (Golden Hour + IBL)", false)) {
        em_draw_sun_pad(s, 72.0f);
        float az_deg = s->sun_azim * kRad2Deg;
        float el_deg = s->sun_elev * kRad2Deg;
        if ((ed_ui_slider_f32("Sun Azim", &az_deg, -180.0f, 180.0f, "%.0f°", 41.0f) & ED_EDIT_CHANGED) != 0u) {
            s->sun_azim = az_deg * kDeg2Rad;
        }
        if ((ed_ui_slider_f32("Sun Elev", &el_deg, -8.0f, 85.0f, "%.0f°", 24.0f) & ED_EDIT_CHANGED) != 0u) {
            s->sun_elev = el_deg * kDeg2Rad;
        }
        ed_ui_slider_f32("Sun",      &s->sun_intensity, 0.0f, 3.0f, "%.2f", 1.00f);
        ed_ui_slider_f32("Sky IBL",  &s->ibl_intensity, 0.0f, 3.0f, "%.2f", 1.00f);
        ed_ui_slider_f32("Exposure", &s->exposure,      0.2f, 3.0f, "%.2f", 0.90f);
    }

    /* Per-material live EdMatOverride */
    if (ed_ui_section("Material Override", true)) {
        if (info->kind == ED_MAT_KIND_PBR && info->layer < ED_MAT_OVERRIDE_COUNT) {
            uint32_t mi = info->layer;
            EdMatOverride *ov = &s->overrides[mi];
            ed_ui_push_id_u64((uint64_t)mi + 0x4D415400ull);

            uint32_t chg = 0u;
            float rgba[4] = { ov->tint_r, ov->tint_g, ov->tint_b, 1.0f };
            uint32_t ce = ed_ui_color_edit("Tint", rgba, true);
            if ((ce & ED_EDIT_CHANGED) != 0u) {
                ov->tint_r = rgba[0];
                ov->tint_g = rgba[1];
                ov->tint_b = rgba[2];
                chg |= ED_EDIT_CHANGED;
            }
            chg |= ed_ui_slider_f32("UV Scale",   &ov->uv_scale,     0.125f, 8.0f, "%.2fx", 1.0f);
            chg |= ed_ui_slider_f32("Normal Str", &ov->normal_str,   0.0f,   3.0f, "%.2f",  1.0f);
            chg |= ed_ui_slider_f32("Rough Bias", &ov->rough_bias,  -0.8f,   0.8f, "%+.2f", 0.0f);
            chg |= ed_ui_slider_f32("AO Str",     &ov->ao_str,       0.0f,   2.0f, "%.2f",  1.0f);
            chg |= ed_ui_slider_f32("Parallax",   &ov->parallax_str, 0.0f,   3.0f, "%.2f",  1.0f);

            if ((chg & ED_EDIT_CHANGED) != 0u) {
                *ov = ed_mat_override_clamp(*ov);
                em_notify_override(s, mi);
                act |= ED_MAT_ACT_OVERRIDE_CHANGED;
            }

            ed_ui_row_begin(2, NULL);
            if (ed_ui_button("Reset", ED_BTN_DEFAULT)) {
                ed_mat_studio_reset_material(s, mi);
                act |= ED_MAT_ACT_RESET | ED_MAT_ACT_OVERRIDE_CHANGED;
                ed_ui_toast(ED_TOAST_INFO, "Reset %s", info->name);
            }
            if (ed_ui_button("Reset All", ED_BTN_GHOST)) {
                ed_mat_studio_reset_all(s);
                act |= ED_MAT_ACT_RESET | ED_MAT_ACT_OVERRIDE_CHANGED;
                ed_ui_toast(ED_TOAST_INFO, "Reset all 14 PBR overrides");
            }
            ed_ui_row_end();

            ed_ui_pop_id();
        } else {
            ed_ui_label("Overrides apply to the 14 PBR materials.",
                        ED_FONT_UI_SM, ED_COL_TEXT_MUTED);
        }
    }

    /* Persistence & Host Actions */
    if (ed_ui_section("Overrides & Bake", true)) {
        if (s->dirty) {
            ed_ui_badge("Unsaved changes", 0x38FBBF24u, ED_COL_WARN);
        } else {
            ed_ui_badge("Synced", 0x2834D399u, ED_COL_OK);
        }

        ed_ui_row_begin(2, NULL);
        if (ed_ui_button("Save JSON", s->dirty ? ED_BTN_PRIMARY : ED_BTN_DEFAULT)) {
            if (ed_mat_studio_save_overrides(s, NULL)) {
                act |= ED_MAT_ACT_SAVED;
                ed_ui_toast(ED_TOAST_OK, "Saved %s", s->overrides_path);
            } else {
                ed_ui_toast(ED_TOAST_ERR, "Failed to save %s", s->overrides_path);
            }
        }
        if (ed_ui_button("Load JSON", ED_BTN_DEFAULT)) {
            if (ed_mat_studio_load_overrides(s, NULL)) {
                act |= ED_MAT_ACT_LOADED | ED_MAT_ACT_OVERRIDE_CHANGED;
                ed_ui_toast(ED_TOAST_OK, "Loaded %s", s->overrides_path);
            } else {
                ed_ui_toast(ED_TOAST_WARN, "No valid %s", s->overrides_path);
            }
        }
        ed_ui_row_end();

        ed_ui_row_begin(2, NULL);
        if (ed_ui_button("Re-bake PBR", ED_BTN_DEFAULT)) {
            act |= ED_MAT_ACT_REBAKE;
            if (s->callbacks.on_rebake) {
                s->callbacks.on_rebake(s->callbacks.user);
            } else {
                ed_ui_toast(ED_TOAST_INFO, "Re-bake PBR requested");
            }
        }
        if (ed_ui_button("Export PNG", ED_BTN_DEFAULT)) {
            act |= ED_MAT_ACT_EXPORT_SHEET;
            if (s->callbacks.on_export_sheet) {
                s->callbacks.on_export_sheet(s->callbacks.user, s->sheet_path);
            } else {
                ed_ui_toast(ED_TOAST_INFO, "Export sheet requested");
            }
        }
        ed_ui_row_end();

        if (bank && bank->vramBytes > 0u) {
            double mb = (double)bank->vramBytes / (1024.0 * 1024.0);
            ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_MUTED,
                            "Bank: %.1f MB · %.1f ms", mb, bank->bakeWallMs);
        }
    }

    return act;
}

uint32_t ed_mat_studio_draw_contents(EdMatStudio *s, const PbrTexBank *bank) {
    if (!s) return ED_MAT_ACT_NONE;
    uint32_t act = ED_MAT_ACT_NONE;
    ed_ui_push_id_str("ed_mat_studio");
    if (ed_ui_section("Assets (21)", true)) {
        act |= em_draw_browser(s, 176.0f);
    }
    ed_ui_separator();
    act |= em_draw_inspector(s, bank, 260.0f);
    ed_ui_pop_id();
    return act;
}

uint32_t ed_mat_studio_draw_panel(EdMatStudio *s, const PbrTexBank *bank, EdRect rect) {
    if (!s || rect.w <= 1.0f || rect.h <= 1.0f) return ED_MAT_ACT_NONE;
    uint32_t act = ED_MAT_ACT_NONE;
    ed_ui_push_id_str("ed_mat_studio_panel");

    if (rect.w >= 540.0f) {
        float left_w = fminf(248.0f, fmaxf(200.0f, floorf(rect.w * 0.36f)));
        EdRect lr = { rect.x, rect.y, left_w, rect.h };
        EdRect rr = { rect.x + left_w, rect.y, rect.w - left_w, rect.h };

        if (ed_ui_panel_begin("Textures (21)", lr, false)) {
            float lh = fmaxf(120.0f, ed_ui_avail_rect().h - 56.0f);
            act |= em_draw_browser(s, lh);
            ed_ui_panel_end();
        }
        if (ed_ui_panel_begin("Material Studio", rr, true)) {
            act |= em_draw_inspector(s, bank, 320.0f);
            ed_ui_panel_end();
        }
    } else {
        if (ed_ui_panel_begin("Material Studio", rect, true)) {
            act |= ed_mat_studio_draw_contents(s, bank);
            ed_ui_panel_end();
        }
    }

    ed_ui_pop_id();
    return act;
}

uint32_t ed_mat_studio_draw_modal(EdMatStudio *s, const PbrTexBank *bank, bool *open) {
    if (!s || (open && !(*open))) return ED_MAT_ACT_NONE;
    uint32_t act = ED_MAT_ACT_NONE;
    if (ed_ui_modal_begin("ed_mat_studio_modal", "Material & Texture Studio", 740.0f, 620.0f, open)) {
        EdRect r = ed_ui_avail_rect();
        act |= ed_mat_studio_draw_panel(s, bank, r);
        ed_ui_modal_end();
    }
    return act;
}
