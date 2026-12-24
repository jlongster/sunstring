#import "pbr_textures.h"
#import <Foundation/Foundation.h>

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static double pbr_now_ms(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) return 0.0;
    return (double)ts.tv_sec * 1000.0 + (double)ts.tv_nsec * 1e-6;
}

static NSUInteger pbr_mip_count(NSUInteger dim) {
    NSUInteger mips = 1u;
    while (dim > 1u) {
        dim >>= 1u;
        mips++;
    }
    return mips;
}

static id<MTLComputePipelineState> pbr_make_pso(id<MTLDevice> dev,
                                                id<MTLLibrary> lib,
                                                NSString *name) {
    id<MTLFunction> fn = [lib newFunctionWithName:name];
    if (!fn) {
        fprintf(stderr, "[pbr_textures] missing compute kernel '%s'\n", name.UTF8String);
        return nil;
    }
    NSError *err = nil;
    id<MTLComputePipelineState> pso = [dev newComputePipelineStateWithFunction:fn error:&err];
    if (!pso) {
        fprintf(stderr, "[pbr_textures] failed to build PSO '%s': %s\n",
                name.UTF8String,
                err ? err.localizedDescription.UTF8String : "unknown");
        return nil;
    }
    return pso;
}

static id<MTLTexture> pbr_make_tex(id<MTLDevice> dev,
                                   MTLTextureType type,
                                   MTLPixelFormat fmt,
                                   NSUInteger dim,
                                   NSUInteger arrayLen,
                                   NSUInteger mipCount,
                                   MTLTextureUsage usage,
                                   NSString *label) {
    MTLTextureDescriptor *td = [[MTLTextureDescriptor alloc] init];
    td.textureType = type;
    td.pixelFormat = fmt;
    td.width = dim;
    td.height = dim;
    td.depth = 1u;
    td.arrayLength = arrayLen;
    td.mipmapLevelCount = mipCount;
    td.sampleCount = 1u;
    td.storageMode = MTLStorageModePrivate;
    td.usage = usage;
    id<MTLTexture> tex = [dev newTextureWithDescriptor:td];
    if (!tex) {
        fprintf(stderr, "[pbr_textures] failed to allocate texture '%s' (%lux%lu x%lu mips=%lu)\n",
                label.UTF8String,
                (unsigned long)dim, (unsigned long)dim,
                (unsigned long)arrayLen, (unsigned long)mipCount);
        return nil;
    }
    tex.label = label;
    return tex;
}

void pbr_textures_release(PbrTexBank *bank) {
    if (!bank) return;
    bank->pbrAlbedoAo = nil;
    bank->pbrAlbedoAoStorage = nil;
    bank->pbrNrmRh = nil;
    bank->folAlbedoA = nil;
    bank->folAlbedoAStorage = nil;
    bank->folNrmRt = nil;
    bank->detailNrm = nil;
    bank->brdfLut = nil;
    bank->skyIbl = nil;
    bank->anisoSampler = nil;
    bank->clampSampler = nil;
    bank->bakeWallMs = 0.0;
    bank->bakeGpuMs = 0.0;
    bank->vramBytes = 0u;
}

bool pbr_textures_bake(id<MTLDevice> dev,
                       id<MTLCommandQueue> queue,
                       id<MTLLibrary> pbrLib,
                       float sun_x,
                       float sun_y,
                       float sun_z,
                       PbrTexBank *out) {
    if (!out) return false;
    pbr_textures_release(out);
    if (!dev || !queue || !pbrLib) {
        fprintf(stderr, "[pbr_textures] invalid dev/queue/pbrLib\n");
        return false;
    }

    @autoreleasepool {
        const double t0 = pbr_now_ms();

        id<MTLComputePipelineState> psoTerrain = pbr_make_pso(dev, pbrLib, @"pbr_bake_terrain");
        id<MTLComputePipelineState> psoArch    = pbr_make_pso(dev, pbrLib, @"pbr_bake_arch");
        id<MTLComputePipelineState> psoFoliage = pbr_make_pso(dev, pbrLib, @"pbr_bake_foliage");
        id<MTLComputePipelineState> psoDetail  = pbr_make_pso(dev, pbrLib, @"pbr_bake_detail");
        id<MTLComputePipelineState> psoBrdf    = pbr_make_pso(dev, pbrLib, @"pbr_bake_brdf_lut");
        id<MTLComputePipelineState> psoSky     = pbr_make_pso(dev, pbrLib, @"pbr_bake_sky_ibl");
        if (!psoTerrain || !psoArch || !psoFoliage || !psoDetail || !psoBrdf || !psoSky) {
            return false;
        }

        const MTLTextureUsage rwUsage =
            MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        const MTLTextureUsage rwViewUsage =
            MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView;

        const NSUInteger pbrMips    = pbr_mip_count(PBR_TEX_DIM);
        const NSUInteger folMips    = pbr_mip_count(FOL_TEX_DIM);
        const NSUInteger detailMips = pbr_mip_count(DETAIL_TEX_DIM);

        out->pbrAlbedoAoStorage = pbr_make_tex(dev, MTLTextureType2DArray, MTLPixelFormatRGBA8Unorm,
                                               PBR_TEX_DIM, PBR_MAT_COUNT, pbrMips, rwViewUsage,
                                               @"bow.v5.pbrAlbedoAo.storage");
        out->pbrNrmRh = pbr_make_tex(dev, MTLTextureType2DArray, MTLPixelFormatRGBA8Unorm,
                                     PBR_TEX_DIM, PBR_MAT_COUNT, pbrMips, rwUsage,
                                     @"bow.v5.pbrNrmRh");
        out->folAlbedoAStorage = pbr_make_tex(dev, MTLTextureType2DArray, MTLPixelFormatRGBA8Unorm,
                                              FOL_TEX_DIM, FOL_CARD_COUNT, folMips, rwViewUsage,
                                              @"bow.v5.folAlbedoA.storage");
        out->folNrmRt = pbr_make_tex(dev, MTLTextureType2DArray, MTLPixelFormatRGBA8Unorm,
                                     FOL_TEX_DIM, FOL_CARD_COUNT, folMips, rwUsage,
                                     @"bow.v5.folNrmRt");
        out->detailNrm = pbr_make_tex(dev, MTLTextureType2D, MTLPixelFormatRGBA8Unorm,
                                      DETAIL_TEX_DIM, 1u, detailMips, rwUsage,
                                      @"bow.v5.detailNrm");
        out->brdfLut = pbr_make_tex(dev, MTLTextureType2D, MTLPixelFormatRG16Float,
                                    BRDF_LUT_DIM, 1u, 1u, rwUsage,
                                    @"bow.v5.brdfLut");
        out->skyIbl = pbr_make_tex(dev, MTLTextureTypeCube, MTLPixelFormatRGBA16Float,
                                   SKY_IBL_DIM, 1u, SKY_IBL_MIPS, rwViewUsage,
                                   @"bow.v5.skyIbl");

        if (!out->pbrAlbedoAoStorage || !out->pbrNrmRh ||
            !out->folAlbedoAStorage || !out->folNrmRt ||
            !out->detailNrm || !out->brdfLut || !out->skyIbl) {
            pbr_textures_release(out);
            return false;
        }

        /* sRGB sample views over the RGBA8Unorm compute-writable backing textures. */
        out->pbrAlbedoAo = [out->pbrAlbedoAoStorage newTextureViewWithPixelFormat:MTLPixelFormatRGBA8Unorm_sRGB];
        out->folAlbedoA  = [out->folAlbedoAStorage  newTextureViewWithPixelFormat:MTLPixelFormatRGBA8Unorm_sRGB];
        if (!out->pbrAlbedoAo || !out->folAlbedoA) {
            fprintf(stderr, "[pbr_textures] failed to create RGBA8Unorm_sRGB texture views\n");
            pbr_textures_release(out);
            return false;
        }
        out->pbrAlbedoAo.label = @"bow.v5.pbrAlbedoAo.srgb";
        out->folAlbedoA.label  = @"bow.v5.folAlbedoA.srgb";

        /* Per-mip cube views for pbr_bake_sky_ibl (mip 0..5, all 6 faces). */
        id<MTLTexture> skyMipViews[SKY_IBL_MIPS];
        for (uint32_t mip = 0u; mip < SKY_IBL_MIPS; mip++) {
            skyMipViews[mip] = [out->skyIbl newTextureViewWithPixelFormat:MTLPixelFormatRGBA16Float
                                                              textureType:MTLTextureTypeCube
                                                                   levels:NSMakeRange(mip, 1u)
                                                                   slices:NSMakeRange(0u, 6u)];
            if (!skyMipViews[mip]) {
                fprintf(stderr, "[pbr_textures] failed to create skyIbl mip %u view\n", mip);
                pbr_textures_release(out);
                return false;
            }
        }

        /* Samplers. */
        MTLSamplerDescriptor *sd = [[MTLSamplerDescriptor alloc] init];
        sd.minFilter = MTLSamplerMinMagFilterLinear;
        sd.magFilter = MTLSamplerMinMagFilterLinear;
        sd.mipFilter = MTLSamplerMipFilterLinear;
        sd.sAddressMode = MTLSamplerAddressModeRepeat;
        sd.tAddressMode = MTLSamplerAddressModeRepeat;
        sd.rAddressMode = MTLSamplerAddressModeRepeat;
        sd.maxAnisotropy = PBR_MAX_ANISO;
        sd.label = @"bow.v5.aniso16";
        out->anisoSampler = [dev newSamplerStateWithDescriptor:sd];

        MTLSamplerDescriptor *cd = [[MTLSamplerDescriptor alloc] init];
        cd.minFilter = MTLSamplerMinMagFilterLinear;
        cd.magFilter = MTLSamplerMinMagFilterLinear;
        cd.mipFilter = MTLSamplerMipFilterLinear;
        cd.sAddressMode = MTLSamplerAddressModeClampToEdge;
        cd.tAddressMode = MTLSamplerAddressModeClampToEdge;
        cd.rAddressMode = MTLSamplerAddressModeClampToEdge;
        cd.maxAnisotropy = 1u;
        cd.label = @"bow.v5.clamp";
        out->clampSampler = [dev newSamplerStateWithDescriptor:cd];

        if (!out->anisoSampler || !out->clampSampler) {
            fprintf(stderr, "[pbr_textures] failed to create sampler states\n");
            pbr_textures_release(out);
            return false;
        }

        /* Normalize sun direction (fallback to warm golden-hour angle if degenerate). */
        float slen = sqrtf(sun_x * sun_x + sun_y * sun_y + sun_z * sun_z);
        float sx = 0.62f, sy = 0.34f, sz = -0.707f;
        if (slen > 1e-5f) {
            sx = sun_x / slen;
            sy = sun_y / slen;
            sz = sun_z / slen;
        } else {
            float fl = sqrtf(sx * sx + sy * sy + sz * sz);
            sx /= fl; sy /= fl; sz /= fl;
        }

        /* Encode ALL baker kernels + mipmap generation in ONE command buffer. */
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        if (!cb) {
            fprintf(stderr, "[pbr_textures] failed to create command buffer\n");
            pbr_textures_release(out);
            return false;
        }
        cb.label = @"bow.v5.pbr_bake";

        id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
        if (!ce) {
            fprintf(stderr, "[pbr_textures] failed to create compute encoder\n");
            pbr_textures_release(out);
            return false;
        }
        ce.label = @"bow.v5.pbr_bake.compute";

        const MTLSize tg16 = MTLSizeMake(16u, 16u, 1u);
        const MTLSize pbrGrid = MTLSizeMake(PBR_TEX_DIM / 16u, PBR_TEX_DIM / 16u, 1u);
        const MTLSize folGrid = MTLSizeMake(FOL_TEX_DIM / 16u, FOL_TEX_DIM / 16u, 1u);
        const MTLSize dtlGrid = MTLSizeMake(DETAIL_TEX_DIM / 16u, DETAIL_TEX_DIM / 16u, 1u);
        const MTLSize lutGrid = MTLSizeMake(BRDF_LUT_DIM / 16u, BRDF_LUT_DIM / 16u, 1u);

        /* 1. Terrain PBR layers 0..5 */
        [ce setComputePipelineState:psoTerrain];
        [ce setTexture:out->pbrAlbedoAoStorage atIndex:0];
        [ce setTexture:out->pbrNrmRh atIndex:1];
        for (uint32_t layer = 0u; layer <= PBR_MAT_SNOW; layer++) {
            [ce setBytes:&layer length:sizeof(layer) atIndex:0];
            [ce dispatchThreadgroups:pbrGrid threadsPerThreadgroup:tg16];
        }

        /* 2. Architecture / prop PBR layers 6..13 */
        [ce setComputePipelineState:psoArch];
        [ce setTexture:out->pbrAlbedoAoStorage atIndex:0];
        [ce setTexture:out->pbrNrmRh atIndex:1];
        for (uint32_t layer = PBR_MAT_ASHLAR_STONE; layer < PBR_MAT_COUNT; layer++) {
            [ce setBytes:&layer length:sizeof(layer) atIndex:0];
            [ce dispatchThreadgroups:pbrGrid threadsPerThreadgroup:tg16];
        }

        /* 3. Alpha-cutout foliage cards 0..3 */
        [ce setComputePipelineState:psoFoliage];
        [ce setTexture:out->folAlbedoAStorage atIndex:0];
        [ce setTexture:out->folNrmRt atIndex:1];
        for (uint32_t layer = 0u; layer < FOL_CARD_COUNT; layer++) {
            [ce setBytes:&layer length:sizeof(layer) atIndex:0];
            [ce dispatchThreadgroups:folGrid threadsPerThreadgroup:tg16];
        }

        /* 4. Tileable micro-detail normal/roughness/AO */
        [ce setComputePipelineState:psoDetail];
        [ce setTexture:out->detailNrm atIndex:0];
        [ce dispatchThreadgroups:dtlGrid threadsPerThreadgroup:tg16];

        /* 5. GGX split-sum BRDF LUT */
        [ce setComputePipelineState:psoBrdf];
        [ce setTexture:out->brdfLut atIndex:0];
        [ce dispatchThreadgroups:lutGrid threadsPerThreadgroup:tg16];

        /* 6. Prefiltered sky IBL cubemap (mips 0..5, faces 0..5) */
        [ce setComputePipelineState:psoSky];
        for (uint32_t mip = 0u; mip < SKY_IBL_MIPS; mip++) {
            const NSUInteger dim = (NSUInteger)SKY_IBL_DIM >> mip;
            const NSUInteger tw = dim < 16u ? dim : 16u;
            const float rough = (float)mip / (float)(SKY_IBL_MIPS - 1u);
            const float sunDirRough[4] = { sx, sy, sz, rough };
            [ce setTexture:skyMipViews[mip] atIndex:0];
            [ce setBytes:sunDirRough length:sizeof(sunDirRough) atIndex:0];
            [ce dispatchThreadgroups:MTLSizeMake(dim / tw, dim / tw, 6u)
               threadsPerThreadgroup:MTLSizeMake(tw, tw, 1u)];
        }
        [ce endEncoding];

        /* 7. Generate full mip chains (sRGB views give gamma-correct linear-space filtering). */
        id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
        if (!be) {
            fprintf(stderr, "[pbr_textures] failed to create blit encoder\n");
            pbr_textures_release(out);
            return false;
        }
        be.label = @"bow.v5.pbr_bake.mips";
        [be generateMipmapsForTexture:out->pbrAlbedoAo];
        [be generateMipmapsForTexture:out->pbrNrmRh];
        [be generateMipmapsForTexture:out->folAlbedoA];
        [be generateMipmapsForTexture:out->folNrmRt];
        [be generateMipmapsForTexture:out->detailNrm];
        [be endEncoding];

        [cb commit];
        [cb waitUntilCompleted];

        if (cb.status != MTLCommandBufferStatusCompleted) {
            fprintf(stderr, "[pbr_textures] bake command buffer failed (status=%lu): %s\n",
                    (unsigned long)cb.status,
                    cb.error ? cb.error.localizedDescription.UTF8String : "unknown");
            pbr_textures_release(out);
            return false;
        }

        const double t1 = pbr_now_ms();
        out->bakeWallMs = t1 - t0;
        out->bakeGpuMs = (cb.GPUEndTime > cb.GPUStartTime)
                             ? (cb.GPUEndTime - cb.GPUStartTime) * 1000.0
                             : 0.0;

        /* Sum only backing storage textures (views alias parent storage). */
        out->vramBytes = (uint64_t)out->pbrAlbedoAoStorage.allocatedSize
                       + (uint64_t)out->pbrNrmRh.allocatedSize
                       + (uint64_t)out->folAlbedoAStorage.allocatedSize
                       + (uint64_t)out->folNrmRt.allocatedSize
                       + (uint64_t)out->detailNrm.allocatedSize
                       + (uint64_t)out->brdfLut.allocatedSize
                       + (uint64_t)out->skyIbl.allocatedSize;

        printf("[pbr_textures] baked %ux%u^2 PBR + %ux%u^2 foliage + detail/brdf/skyIBL "
               "in %.2f ms wall (%.2f ms gpu), VRAM %.2f MB\n",
               (unsigned)PBR_MAT_COUNT, (unsigned)PBR_TEX_DIM,
               (unsigned)FOL_CARD_COUNT, (unsigned)FOL_TEX_DIM,
               out->bakeWallMs, out->bakeGpuMs,
               (double)out->vramBytes / (1024.0 * 1024.0));
        return true;
    }
}

/* ---- Contact-sheet PPM writer (tiny 3x5 bitmap labels, 2x scaled) ---- */

static uint16_t pbr_glyph3x5(char c) {
    /* 5 rows of 3 bits (MSB = top-left, row 0 in bits 14..12). */
    switch (c) {
        case '0': return 0x7B6Fu; /* 111 101 101 101 111 */
        case '1': return 0x2497u; /* 010 010 010 010 111 */
        case '2': return 0x73E7u; /* 111 001 111 100 111 */
        case '3': return 0x73CFu; /* 111 001 111 001 111 */
        case '4': return 0x5BC9u; /* 101 101 111 001 001 */
        case '5': return 0x79CFu; /* 111 100 111 001 111 */
        case '6': return 0x79EFu; /* 111 100 111 101 111 */
        case '7': return 0x7249u; /* 111 001 001 001 001 */
        case '8': return 0x7BEFu; /* 111 101 111 101 111 */
        case '9': return 0x7BCFu; /* 111 101 111 001 111 */
        case 'A': return 0x2BEBu; /* 010 101 111 101 101 */
        case 'D': return 0x6B6Eu; /* 110 101 101 101 110 */
        case 'F': return 0x79E4u; /* 111 100 111 100 100 */
        case 'L': return 0x4927u; /* 100 100 100 100 111 */
        case 'N': return 0x5FEBu; /* 101 111 111 101 101 */
        case 'R': return 0x6BEBu; /* 110 101 111 101 101 */
        case 'T': return 0x7492u; /* 111 010 010 010 010 */
        default:  return 0u;
    }
}

static void pbr_draw_label(uint8_t *rgb, uint32_t imgW, uint32_t imgH,
                           uint32_t x0, uint32_t y0, const char *txt) {
    const size_t len = strlen(txt);
    if (len == 0u) return;
    const uint32_t scale = 2u;
    const uint32_t pad = 3u;
    const uint32_t bw = (uint32_t)len * 4u * scale - scale + pad * 2u;
    const uint32_t bh = 5u * scale + pad * 2u;
    for (uint32_t dy = 0u; dy < bh; dy++) {
        uint32_t y = y0 + dy;
        if (y >= imgH) break;
        for (uint32_t dx = 0u; dx < bw; dx++) {
            uint32_t x = x0 + dx;
            if (x >= imgW) break;
            uint8_t *p = rgb + ((size_t)y * imgW + x) * 3u;
            p[0] = (uint8_t)(p[0] >> 2);
            p[1] = (uint8_t)(p[1] >> 2);
            p[2] = (uint8_t)(p[2] >> 2);
        }
    }
    for (size_t i = 0u; i < len; i++) {
        uint16_t g = pbr_glyph3x5(txt[i]);
        uint32_t gx = x0 + pad + (uint32_t)i * 4u * scale;
        uint32_t gy = y0 + pad;
        for (uint32_t r = 0u; r < 5u; r++) {
            for (uint32_t c = 0u; c < 3u; c++) {
                if (!((g >> ((4u - r) * 3u + (2u - c))) & 1u)) continue;
                for (uint32_t sy = 0u; sy < scale; sy++) {
                    for (uint32_t sx = 0u; sx < scale; sx++) {
                        uint32_t x = gx + c * scale + sx;
                        uint32_t y = gy + r * scale + sy;
                        if (x >= imgW || y >= imgH) continue;
                        uint8_t *p = rgb + ((size_t)y * imgW + x) * 3u;
                        p[0] = 242u; p[1] = 240u; p[2] = 232u;
                    }
                }
            }
        }
    }
}

typedef enum PbrTileMode {
    TILE_SRGB_ALBEDO = 0,
    TILE_NORMAL_RG   = 1,
    TILE_FOL_ALPHA   = 2,
    TILE_DETAIL_RA   = 3,
} PbrTileMode;

static void pbr_blit_tile(uint8_t *dstRgb, uint32_t imgW, uint32_t imgH,
                          uint32_t col, uint32_t row, uint32_t tile, uint32_t gap,
                          const uint8_t *srcRgba, PbrTileMode mode, const char *label) {
    const uint32_t x0 = gap + col * (tile + gap);
    const uint32_t y0 = gap + row * (tile + gap);
    for (uint32_t y = 0u; y < tile; y++) {
        uint8_t *dr = dstRgb + ((size_t)(y0 + y) * imgW + x0) * 3u;
        const uint8_t *sr = srcRgba + (size_t)y * tile * 4u;
        for (uint32_t x = 0u; x < tile; x++) {
            const uint8_t r = sr[x * 4u + 0u];
            const uint8_t g = sr[x * 4u + 1u];
            const uint8_t b = sr[x * 4u + 2u];
            const uint8_t a = sr[x * 4u + 3u];
            if (mode == TILE_SRGB_ALBEDO) {
                dr[x * 3u + 0u] = r;
                dr[x * 3u + 1u] = g;
                dr[x * 3u + 2u] = b;
            } else if (mode == TILE_NORMAL_RG) {
                float nx = ((float)r / 255.0f) * 2.0f - 1.0f;
                float ny = ((float)g / 255.0f) * 2.0f - 1.0f;
                float nz2 = 1.0f - nx * nx - ny * ny;
                float nz = sqrtf(nz2 > 1e-4f ? nz2 : 1e-4f);
                int bz = (int)lrintf((nz * 0.5f + 0.5f) * 255.0f);
                if (bz < 0) bz = 0;
                if (bz > 255) bz = 255;
                dr[x * 3u + 0u] = r;
                dr[x * 3u + 1u] = g;
                dr[x * 3u + 2u] = (uint8_t)bz;
            } else if (mode == TILE_FOL_ALPHA) {
                uint32_t chk = (((x >> 4u) + (y >> 4u)) & 1u) ? 58u : 34u;
                uint32_t af = (uint32_t)a;
                uint32_t ia = 255u - af;
                dr[x * 3u + 0u] = (uint8_t)((r * af + chk * ia + 127u) / 255u);
                dr[x * 3u + 1u] = (uint8_t)((g * af + chk * ia + 127u) / 255u);
                dr[x * 3u + 2u] = (uint8_t)((b * af + chk * ia + 127u) / 255u);
            } else {
                /* TILE_DETAIL_RA: R=micro-roughness, G=micro-AO, B=micro-AO */
                dr[x * 3u + 0u] = b;
                dr[x * 3u + 1u] = a;
                dr[x * 3u + 2u] = a;
            }
        }
    }
    if (label) pbr_draw_label(dstRgb, imgW, imgH, x0 + 4u, y0 + 4u, label);
}

bool pbr_textures_dump_sheet(id<MTLDevice> dev,
                             id<MTLCommandQueue> queue,
                             const PbrTexBank *bank,
                             const char *ppm_path) {
    if (!dev || !queue || !bank || !ppm_path || !ppm_path[0]) return false;
    if (!bank->pbrAlbedoAoStorage || !bank->pbrNrmRh ||
        !bank->folAlbedoAStorage || !bank->folNrmRt || !bank->detailNrm) {
        fprintf(stderr, "[pbr_textures] dump_sheet: bank is incomplete\n");
        return false;
    }

    @autoreleasepool {
        const uint32_t tile = 256u;
        const uint32_t gap = 4u;
        const uint32_t cols = 8u;
        const uint32_t rows = 5u;
        const NSUInteger rowBytes = (NSUInteger)tile * 4u;
        const NSUInteger tileBytes = rowBytes * (NSUInteger)tile;
        /* 14 PBR albedo + 14 PBR nrm + 4 fol albedo + 4 fol nrm + 1 detail = 37 tiles. */
        const uint32_t totalTiles = PBR_MAT_COUNT * 2u + FOL_CARD_COUNT * 2u + 1u;
        const NSUInteger bufBytes = tileBytes * (NSUInteger)totalTiles;

        id<MTLBuffer> rb = [dev newBufferWithLength:bufBytes options:MTLResourceStorageModeShared];
        if (!rb) {
            fprintf(stderr, "[pbr_textures] dump_sheet: failed to alloc readback buffer\n");
            return false;
        }

        id<MTLCommandBuffer> cb = [queue commandBuffer];
        id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
        if (!cb || !be) return false;
        cb.label = @"bow.v5.pbr_dump_sheet";

        const MTLOrigin orig = MTLOriginMake(0u, 0u, 0u);
        const MTLSize sz = MTLSizeMake(tile, tile, 1u);
        const NSUInteger pbrMip = 2u; /* 1024 >> 2 == 256 */
        const NSUInteger folMip = 1u; /*  512 >> 1 == 256 */
        const NSUInteger dtlMip = 1u; /*  512 >> 1 == 256 */

        uint32_t slot = 0u;
        for (uint32_t i = 0u; i < PBR_MAT_COUNT; i++, slot++) {
            [be copyFromTexture:bank->pbrAlbedoAoStorage sourceSlice:i sourceLevel:pbrMip
                   sourceOrigin:orig sourceSize:sz
                       toBuffer:rb destinationOffset:(NSUInteger)slot * tileBytes
              destinationBytesPerRow:rowBytes destinationBytesPerImage:tileBytes];
        }
        for (uint32_t i = 0u; i < PBR_MAT_COUNT; i++, slot++) {
            [be copyFromTexture:bank->pbrNrmRh sourceSlice:i sourceLevel:pbrMip
                   sourceOrigin:orig sourceSize:sz
                       toBuffer:rb destinationOffset:(NSUInteger)slot * tileBytes
              destinationBytesPerRow:rowBytes destinationBytesPerImage:tileBytes];
        }
        for (uint32_t i = 0u; i < FOL_CARD_COUNT; i++, slot++) {
            [be copyFromTexture:bank->folAlbedoAStorage sourceSlice:i sourceLevel:folMip
                   sourceOrigin:orig sourceSize:sz
                       toBuffer:rb destinationOffset:(NSUInteger)slot * tileBytes
              destinationBytesPerRow:rowBytes destinationBytesPerImage:tileBytes];
        }
        for (uint32_t i = 0u; i < FOL_CARD_COUNT; i++, slot++) {
            [be copyFromTexture:bank->folNrmRt sourceSlice:i sourceLevel:folMip
                   sourceOrigin:orig sourceSize:sz
                       toBuffer:rb destinationOffset:(NSUInteger)slot * tileBytes
              destinationBytesPerRow:rowBytes destinationBytesPerImage:tileBytes];
        }
        [be copyFromTexture:bank->detailNrm sourceSlice:0u sourceLevel:dtlMip
               sourceOrigin:orig sourceSize:sz
                   toBuffer:rb destinationOffset:(NSUInteger)slot * tileBytes
          destinationBytesPerRow:rowBytes destinationBytesPerImage:tileBytes];

        [be endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        if (cb.status != MTLCommandBufferStatusCompleted) {
            fprintf(stderr, "[pbr_textures] dump_sheet: blit failed\n");
            return false;
        }

        const uint32_t imgW = cols * tile + (cols + 1u) * gap;
        const uint32_t imgH = rows * tile + (rows + 1u) * gap;
        const size_t imgBytes = (size_t)imgW * (size_t)imgH * 3u;
        uint8_t *img = (uint8_t *)malloc(imgBytes);
        if (!img) return false;
        for (size_t i = 0u; i < (size_t)imgW * (size_t)imgH; i++) {
            img[i * 3u + 0u] = 20u;
            img[i * 3u + 1u] = 22u;
            img[i * 3u + 2u] = 26u;
        }

        const uint8_t *base = (const uint8_t *)rb.contents;
        char lbl[16];
        for (uint32_t i = 0u; i < PBR_MAT_COUNT; i++) {
            uint32_t col = i % 7u;
            uint32_t band = (i / 7u) * 2u;
            snprintf(lbl, sizeof(lbl), "A%02u", (unsigned)i);
            pbr_blit_tile(img, imgW, imgH, col, band, tile, gap,
                          base + (size_t)i * tileBytes, TILE_SRGB_ALBEDO, lbl);
            snprintf(lbl, sizeof(lbl), "N%02u", (unsigned)i);
            pbr_blit_tile(img, imgW, imgH, col, band + 1u, tile, gap,
                          base + (size_t)(PBR_MAT_COUNT + i) * tileBytes, TILE_NORMAL_RG, lbl);
        }
        const uint32_t folBase = PBR_MAT_COUNT * 2u;
        for (uint32_t i = 0u; i < FOL_CARD_COUNT; i++) {
            snprintf(lbl, sizeof(lbl), "F%u", (unsigned)i);
            pbr_blit_tile(img, imgW, imgH, i, 4u, tile, gap,
                          base + (size_t)(folBase + i) * tileBytes, TILE_FOL_ALPHA, lbl);
            snprintf(lbl, sizeof(lbl), "FN%u", (unsigned)i);
            pbr_blit_tile(img, imgW, imgH, 4u + i, 4u, tile, gap,
                          base + (size_t)(folBase + FOL_CARD_COUNT + i) * tileBytes,
                          TILE_NORMAL_RG, lbl);
        }
        const uint8_t *dtlPtr = base + (size_t)(folBase + FOL_CARD_COUNT * 2u) * tileBytes;
        pbr_blit_tile(img, imgW, imgH, 7u, 0u, tile, gap, dtlPtr, TILE_NORMAL_RG, "DTL");
        pbr_blit_tile(img, imgW, imgH, 7u, 1u, tile, gap, dtlPtr, TILE_DETAIL_RA, "DRA");

        FILE *fp = fopen(ppm_path, "wb");
        if (!fp) {
            fprintf(stderr, "[pbr_textures] dump_sheet: cannot open '%s'\n", ppm_path);
            free(img);
            return false;
        }
        bool ok = (fprintf(fp, "P6\n%u %u\n255\n", (unsigned)imgW, (unsigned)imgH) > 0)
               && (fwrite(img, 1u, imgBytes, fp) == imgBytes);
        if (fclose(fp) != 0) ok = false;
        free(img);
        if (ok) {
            printf("[pbr_textures] wrote contact sheet %ux%u -> %s\n",
                   (unsigned)imgW, (unsigned)imgH, ppm_path);
        }
        return ok;
    }
}