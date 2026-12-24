#ifndef BOW_PBR_TEXTURES_H
#define BOW_PBR_TEXTURES_H

/*
 * bow v5 — Procedural GPU-Baked PBR Texture & IBL Bank (C23 / ObjC ARC)
 *
 * Implements the locked bow v5 2-fetch PBR texture contract:
 *   - pbrAlbedoAo : 1024x1024 x 14, mipmapped, RGBA8Unorm_sRGB sample view
 *                   over RGBA8Unorm storage (RGB = sRGB albedo, A = linear AO).
 *   - pbrNrmRh    : 1024x1024 x 14, mipmapped, RGBA8Unorm
 *                   (RG = tangent normal xy*0.5+0.5, B = roughness, A = height).
 *   - folAlbedoA  : 512x512 x 4, mipmapped, RGBA8Unorm_sRGB sample view
 *                   over RGBA8Unorm storage (RGB = dilated sRGB, A = alpha).
 *   - folNrmRt    : 512x512 x 4, mipmapped, RGBA8Unorm
 *                   (RG = tangent normal xy*0.5+0.5, B = roughness, A = SSS).
 *   - detailNrm   : 512x512, mipmapped, RGBA8Unorm
 *                   (RG = micro normal, B = micro rough @ 0.5, A = micro AO).
 *   - brdfLut     : 256x256, RG16Float (GGX split-sum scale, bias).
 *   - skyIbl      : 128x128 cube, 6 mips, RGBA16Float (mip 0 sharp .. mip 5 r=1).
 *   - anisoSampler: linear/linear/mip-linear, repeat, maxAnisotropy = 16.
 *   - clampSampler: linear/linear/mip-linear, clamp-to-edge.
 *
 * Pure C23 translation units may include this header safely; Metal-typed
 * structs and entry points are guarded by `#ifdef __OBJC__`.
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __OBJC__
#import <Metal/Metal.h>
#endif

#ifdef __cplusplus
extern "C" {
#endif

#ifndef BOW_PBR_MAT_ENUM_DEFINED
#define BOW_PBR_MAT_ENUM_DEFINED
enum {
    PBR_MAT_MEADOW_GRASS = 0u,
    PBR_MAT_DIRT_PATH    = 1u,
    PBR_MAT_CLIFF_ROCK   = 2u,
    PBR_MAT_MOSS         = 3u,
    PBR_MAT_POND_SAND    = 4u,
    PBR_MAT_SNOW         = 5u,
    PBR_MAT_ASHLAR_STONE = 6u,
    PBR_MAT_FLAGSTONE    = 7u,
    PBR_MAT_BARK_PINE    = 8u,
    PBR_MAT_BARK_BIRCH   = 9u,
    PBR_MAT_TIMBER_WOOD  = 10u,
    PBR_MAT_LEATHER_WRAP = 11u,
    PBR_MAT_STRAW_TARGET = 12u,
    PBR_MAT_FORGED_METAL = 13u,
    PBR_MAT_COUNT        = 14u,
};

enum {
    FOL_PINE_BOUGH     = 0u,
    FOL_AUTUMN_CLUSTER = 1u,
    FOL_WILDFLOWER     = 2u,
    FOL_GRASS_REED     = 3u,
    FOL_CARD_COUNT     = 4u,
};
#endif /* BOW_PBR_MAT_ENUM_DEFINED */

enum {
    PBR_TEX_DIM     = 1024u,
    FOL_TEX_DIM     = 512u,
    DETAIL_TEX_DIM  = 512u,
    BRDF_LUT_DIM    = 256u,
    SKY_IBL_DIM     = 128u,
    SKY_IBL_MIPS    = 6u,
    PBR_MAX_ANISO   = 16u,
};

#ifdef __OBJC__

/* Owns all baked GPU textures and samplers under ARC. Zero-initialize before bake. */
typedef struct PbrTexBank {
    __strong id<MTLTexture>      pbrAlbedoAo;        /* RGBA8Unorm_sRGB sample view (1024^2 x 14, mipped) */
    __strong id<MTLTexture>      pbrAlbedoAoStorage; /* RGBA8Unorm backing storage (compute write / readback) */
    __strong id<MTLTexture>      pbrNrmRh;           /* RGBA8Unorm (1024^2 x 14, mipped) */
    __strong id<MTLTexture>      folAlbedoA;         /* RGBA8Unorm_sRGB sample view (512^2 x 4, mipped) */
    __strong id<MTLTexture>      folAlbedoAStorage;  /* RGBA8Unorm backing storage (compute write / readback) */
    __strong id<MTLTexture>      folNrmRt;           /* RGBA8Unorm (512^2 x 4, mipped) */
    __strong id<MTLTexture>      detailNrm;          /* RGBA8Unorm (512^2, mipped) */
    __strong id<MTLTexture>      brdfLut;            /* RG16Float (256^2, 1 mip) */
    __strong id<MTLTexture>      skyIbl;             /* RGBA16Float cube (128^2, 6 mips) */
    __strong id<MTLSamplerState> anisoSampler;       /* trilinear repeat, 16x anisotropy */
    __strong id<MTLSamplerState> clampSampler;       /* trilinear clamp-to-edge */
    double                       bakeWallMs;
    double                       bakeGpuMs;
    uint64_t                     vramBytes;          /* sum of backing texture allocatedSize */
} PbrTexBank;

/*
 * Allocates and bakes every PBR, foliage, detail, BRDF LUT, and sky IBL texture
 * in a SINGLE Metal command buffer (compute bake + blit mipmap generation),
 * waits for completion, and logs exact bake time (ms) and VRAM (MB).
 *
 * `pbrLib` must contain:
 *   pbr_bake_terrain, pbr_bake_arch, pbr_bake_foliage,
 *   pbr_bake_detail, pbr_bake_brdf_lut, pbr_bake_sky_ibl.
 *
 * Returns true on success; on failure releases any partial allocations in `out`.
 */
bool pbr_textures_bake(id<MTLDevice> dev,
                       id<MTLCommandQueue> queue,
                       id<MTLLibrary> pbrLib,
                       float sun_x,
                       float sun_y,
                       float sun_z,
                       PbrTexBank *out);

/* Releases all textures/samplers and zeroes stats. Safe on NULL or empty bank. */
void pbr_textures_release(PbrTexBank *bank);

/*
 * Writes a crisp 8x5 tiled binary PPM (P6) contact sheet (256x256 per tile,
 * 4 px gutter, 2084x1304 total) containing all 14 PBR albedos, all 14 PBR
 * reconstructed tangent normals, all 4 foliage cards (albedo composited over
 * a checkerboard + reconstructed normals), and detailNrm (normal + rough/AO).
 */
bool pbr_textures_dump_sheet(id<MTLDevice> dev,
                             id<MTLCommandQueue> queue,
                             const PbrTexBank *bank,
                             const char *ppm_path);

#endif /* __OBJC__ */

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* BOW_PBR_TEXTURES_H */