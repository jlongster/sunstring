/*
 * bow v3 — Metal 3.2 Horde Host Module (Objective-C ARC, C23)
 *
 * Implements every entry point declared in horde_host.h:
 *   - Untracked Private planar 16 B SoA buffers (cull/vis/vel/hp/gen) with
 *     256 B-staggered base offsets to avoid SLC set-aliasing on M1 Pro.
 *   - 4-tier HGrid buffers (2-level RTS, 145 x 1024 = 148,480 cells).
 *   - Ping-pong GPU blast queues, deathEventsBuf (128 KiB) + deathCountBuf (128 B).
 *   - 3-slot Shared UMA rings for HordeBatch, HordeReadbackSlot, and HordeFrameGpu.
 *   - 512x512 RGBA16F terrain SDF, 256x256 RG8Snorm flow field (staged blit),
 *     512x512 R8Unorm contact AO, 512x256 R32F Hi-Z, and W*H LOD4 splat buffer.
 *   - Startup 8x8 hemi-octahedral impostor atlas bake (5 slices x 256x256).
 *   - Explicit MTLFence & MTLBarrierScope synchronization for all untracked
 *     resources, 40-bucket indirect draw loops, and 120 Hz EMA LOD governor.
 */

#import "horde_host.h"
#import "enemy_meshes.h"
#import "creature_pack.h"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <math.h>
#include <stdlib.h>
#include <string.h>

/* -------------------------------------------------------------------------- */
/* Host-Side Mirrors of GPU-Only Constants & Small Structs (horde_common.h)   */
/* -------------------------------------------------------------------------- */

#define HH_PASS_OPAQUE       0u
#define HH_PASS_DYING        1u
#define HH_PASS_SHADOW       2u

#define HH_OPAQUE_BUCKET_OFF 0u
#define HH_OPAQUE_BUCKETS    (HORDE_ARCH_COUNT * HORDE_LOD_COUNT)        /* 32 */
#define HH_DYING_BUCKET_OFF  (HH_OPAQUE_BUCKET_OFF + HH_OPAQUE_BUCKETS)  /* 32 */
#define HH_DYING_BUCKETS     HORDE_ARCH_COUNT                            /*  8 */
#define HH_SHADOW_BUCKET_OFF (HH_DYING_BUCKET_OFF + HH_DYING_BUCKETS)    /* 40 */
#define HH_SHADOW_BUCKETS    (HORDE_ARCH_COUNT * HORDE_SHADOW_LOD_COUNT) /* 24 */
#define HH_TOTAL_BUCKETS     (HH_SHADOW_BUCKET_OFF + HH_SHADOW_BUCKETS)  /* 64 */
#define HH_RETIRE_FRAMES     4u

#define HH_BLAST_QUEUE_BYTES 1152u /* 128 B header + 32 * 32 B slots */
#define HH_COUNTERS_BYTES    128u
#define HH_DEATH_CNT_BYTES   128u
#define HH_MACRO_CELL_BYTES  16u
#define HH_DRAW_REF_BYTES    8u
#define HH_DRAW_ARGS_BYTES   20u

#define HH_LIGHT_HAS_CLUSTERS_BIT 0x80000000u
#define HH_LIGHT_COUNT_MASK       0x0000FFFFu

/* Matches HORDE_BAT_BUF_* in bow/shaders/horde_common.h. */
#define HH_BAT_BUF_MATS      7u
#define HH_BAT_BUF_ARCH_META 8u

/* Staggered base offsets (multiples of 256 B) for planar SoA streams. */
#define HH_OFF_CULL 0u
#define HH_OFF_VIS  256u
#define HH_OFF_VEL  512u
#define HH_OFF_HP   768u
#define HH_OFF_GEN  1024u

typedef struct HHBucketMeta {
    uint32_t arch;
    uint32_t lod;
    uint32_t pass_kind;
    uint32_t mesh_slice_idx;
} HHBucketMeta;

typedef struct HHDrawPush {
    uint32_t bucket_idx;
    uint32_t arch;
    uint32_t lod;
    uint32_t light_count;
} HHDrawPush;

typedef struct HHImpostorBakeParams {
    uint32_t arch;
    uint32_t grid_dim;
    uint32_t tile_dim;
    uint32_t view_idx;
    float    bound_radius;
    float    bound_center_y;
    float    pad0;
    float    pad1;
} HHImpostorBakeParams;

HORDE_SA(sizeof(HHBucketMeta) == 16, "HHBucketMeta size");
HORDE_SA(sizeof(HHDrawPush) == 16, "HHDrawPush size");
HORDE_SA(sizeof(HHImpostorBakeParams) == 32, "HHImpostorBakeParams size");
HORDE_SA(sizeof(MTLDrawIndexedPrimitivesIndirectArguments) == HH_DRAW_ARGS_BYTES, "indirect args size");

static inline NSUInteger hh_align256(NSUInteger n) {
    return (n + 255u) & ~(NSUInteger)255u;
}

static inline uint32_t hh_div_up(uint32_t n, uint32_t d) {
    return (n + d - 1u) / d;
}

/* IEEE-754 FP32 -> FP16 (round-to-nearest-even, flush subnormals). */
static uint16_t hh_f32_to_f16(float f) {
    uint32_t x = 0u;
    memcpy(&x, &f, sizeof(x));
    uint32_t sign = (x >> 16u) & 0x8000u;
    int32_t  exp  = (int32_t)((x >> 23u) & 0xFFu) - 127 + 15;
    uint32_t mant = x & 0x007FFFFFu;
    if (exp <= 0) {
        return (uint16_t)sign;
    }
    if (exp >= 31) {
        return (uint16_t)(sign | 0x7C00u | ((exp == 143 && mant != 0u) ? 0x0200u : 0u));
    }
    uint32_t round_bit = 0x00001000u;
    uint32_t rem = mant & 0x00001FFFu;
    uint32_t h_mant = mant >> 13u;
    if (rem > round_bit || (rem == round_bit && (h_mant & 1u) != 0u)) {
        h_mant += 1u;
        if (h_mant == 0x0400u) {
            h_mant = 0u;
            exp += 1;
            if (exp >= 31) return (uint16_t)(sign | 0x7C00u);
        }
    }
    return (uint16_t)(sign | ((uint32_t)exp << 10u) | h_mant);
}

/* -------------------------------------------------------------------------- */
/* ARC-Managed Implementation Object                                          */
/* -------------------------------------------------------------------------- */

@interface HordeSystemImpl : NSObject {
@public
    id<MTLDevice>       device;
    id<MTLCommandQueue> queue;
    id<MTLLibrary>      hordeLib;

    uint32_t       maxCap;
    uint32_t       lastActiveCap;
    uint32_t       width;
    uint32_t       height;
    uint32_t       sampleCount;
    MTLPixelFormat colorFormat;
    MTLPixelFormat depthFormat;
    MTLPixelFormat shadowFormat;

    /* Procedural mega-VB/IB & pivots (also fallback when creatures.bcr is absent) */
    EnemyMeshBank meshBank;
    /* Optional Blender-rigged GPU BAT creature pack (creatures.bcr, BCR1) */
    CreaturePack  creaturePack;
    bool          hasSkinned;
    bool          archSkinned[HORDE_ARCH_COUNT];
    HordeArchSpec archSpecs[HORDE_ARCH_COUNT];
    /* 4-frame deferred buffer retirement ring for zero-stall hot-swap */
    NSMutableArray<id<MTLBuffer>> *retiredBufs[HH_RETIRE_FRAMES];
    uint32_t      retireCursor;

    /* Planar 16 B SoA (Private, Untracked, 256 B-staggered offsets) */
    id<MTLBuffer> cullBuf;
    id<MTLBuffer> visBuf;
    id<MTLBuffer> velBuf;
    id<MTLBuffer> hpBuf;
    id<MTLBuffer> genBuf;

    /* 4-tier HGrid (Private, Untracked) */
    id<MTLBuffer> entCellBuf;
    id<MTLBuffer> cellCountsBuf;
    id<MTLBuffer> cellStartsBuf;
    id<MTLBuffer> cellCursorBuf;
    id<MTLBuffer> blockSumsBuf;
    id<MTLBuffer> macroCellsBuf;
    id<MTLBuffer> sortedPosRBuf;
    id<MTLBuffer> sortedSlotBuf;

    /* Blasts, death bridge, counters, stuck arrows (Private, Untracked) */
    id<MTLBuffer> blastQBuf[2];
    uint32_t      blastPing;
    id<MTLBuffer> activeBlastsBuf;
    id<MTLBuffer> deathEventsBuf;
    id<MTLBuffer> deathCountBuf;
    id<MTLBuffer> countersBuf;
    id<MTLBuffer> resolvedArrowsBuf;

    /* Cull, indirect draws, AO accum & LOD4 splat (Private, Untracked) */
    id<MTLBuffer> packedBucketBuf;
    id<MTLBuffer> bucketCountsBuf;
    id<MTLBuffer> bucketCursorBuf;
    id<MTLBuffer> bucketEndsBuf;
    id<MTLBuffer> drawArgsBuf;
    id<MTLBuffer> drawRefsBuf;
    id<MTLBuffer> aoAccumBuf;
    id<MTLBuffer> lod4SplatBuf;

    /* Static metadata & dummy fallback (Shared, Untracked) */
    id<MTLBuffer> archSpecsBuf;
    id<MTLBuffer> bucketMetaBuf;
    id<MTLBuffer> meshSlicesBuf;
    id<MTLBuffer> dummyBuf;

    /* Triple-buffered Shared UMA rings */
    id<MTLBuffer> batchRingBuf;
    id<MTLBuffer> readbackRingBuf;
    id<MTLBuffer> frameRingBuf;
    bool          frameWritten[HORDE_RING_COUNT];

    /* Staged flow-field & terrain-SDF uploads (zero-stall, blitted before P0) */
    id<MTLBuffer> flowStagingBuf;
    bool          flowDirty;
    id<MTLBuffer> sdfStagingBuf;
    bool          sdfDirty;

    /* Textures (Private, Untracked) */
    id<MTLTexture> terrainSdfTex;
    id<MTLTexture> flowTex;
    id<MTLTexture> contactAoTex;
    id<MTLTexture> hizTex;
    id<MTLTexture> impAlbedoTex;
    id<MTLTexture> impNormalTex;
    id<MTLTexture> dummyShadowTex;
    bool           impostorsBaked;

    /* Samplers & depth-stencil states */
    id<MTLSamplerState>      linearClampSmp;
    id<MTLSamplerState>      shadowCmpSmp;
    id<MTLDepthStencilState> dsOpaque;
    id<MTLDepthStencilState> dsShadow;
    id<MTLDepthStencilState> dsLod4;

    /* Internal fences for untracked cross-encoder sync */
    id<MTLFence> blitFence;
    id<MTLFence> simDoneFence;
    id<MTLFence> hizDoneFence;
    id<MTLFence> renderDoneFence;
    id<MTLFence> lod4DoneFence;
    bool         simFencePending;
    bool         hizFencePending;
    bool         renderFencePending;
    bool         lod4FencePending;

    /* Sim compute PSOs (horde_sim.metal) */
    id<MTLComputePipelineState> psoPrepare;
    id<MTLComputePipelineState> psoClearGrid;
    id<MTLComputePipelineState> psoBulkSeed;
    id<MTLComputePipelineState> psoApplyDeltas;
    id<MTLComputePipelineState> psoHgridCount;
    id<MTLComputePipelineState> psoHgridScanBlocks;
    id<MTLComputePipelineState> psoHgridScanSpine;
    id<MTLComputePipelineState> psoHgridScanAdd;
    id<MTLComputePipelineState> psoHgridScatter;
    id<MTLComputePipelineState> psoStep;
    id<MTLComputePipelineState> psoArrowCcd;
    id<MTLComputePipelineState> psoMagnetism;
    id<MTLComputePipelineState> psoResolveAttach;
    id<MTLComputePipelineState> psoDigest;

    /* Render-side compute PSOs (horde_render.metal) */
    id<MTLComputePipelineState> psoCullClassify;
    id<MTLComputePipelineState> psoCullScan;
    id<MTLComputePipelineState> psoCullScatter;
    id<MTLComputePipelineState> psoAoSplat;
    id<MTLComputePipelineState> psoAoResolve;
    id<MTLComputePipelineState> psoLod4Clear;
    id<MTLComputePipelineState> psoHizBuild;

    /* Render PSOs (horde_render.metal) */
    id<MTLRenderPipelineState> psoShadow;
    id<MTLRenderPipelineState> psoOpaque;
    id<MTLRenderPipelineState> psoDying;
    id<MTLRenderPipelineState> psoImpostor;
    id<MTLRenderPipelineState> psoLod4;

    /* Skinned BAT render PSOs (horde_render.metal, active when hasSkinned) */
    id<MTLRenderPipelineState> psoSkinShadow;
    id<MTLRenderPipelineState> psoSkinOpaque;
    id<MTLRenderPipelineState> psoSkinDying;
    id<MTLRenderPipelineState> psoSkinImpostor;

    /* Optional external VFX dynamic light source (VfxProxyLight[] + uint2[2304]) */
    id<MTLBuffer> extClusterBuf;
    id<MTLBuffer> extLightBuf;
    NSUInteger    extLightOffset;
    uint32_t      extLightCount;

    /* Closed-loop 120 Hz GPU-time LOD governor + optional editor force-LOD */
    float   lodBias;
    float   gpuMsEma;
    bool    emaInit;
    int32_t forceLod; /* -1 = auto, 0..3 = forced */
}
@end

@implementation HordeSystemImpl
@end

struct HordeSystem {
    void *impl;
};

static inline HordeSystemImpl *hh_impl(const HordeSystem *h) {
    return (h != NULL && h->impl != NULL) ? (__bridge HordeSystemImpl *)h->impl : nil;
}

/* -------------------------------------------------------------------------- */
/* Resource & PSO Creation Helpers                                            */
/* -------------------------------------------------------------------------- */

static id<MTLBuffer> hh_new_buf(id<MTLDevice> dev, NSUInteger len, MTLResourceOptions opts, NSString *label) {
    NSUInteger sz = (len < 16u) ? 16u : len;
    id<MTLBuffer> b = [dev newBufferWithLength:sz options:opts];
    if (b != nil) b.label = label;
    return b;
}

static id<MTLComputePipelineState> hh_make_cpso(
    id<MTLDevice> dev,
    id<MTLLibrary> lib,
    NSString *name,
    bool required
) {
    if (lib == nil) return nil;
    id<MTLFunction> fn = [lib newFunctionWithName:name];
    if (fn == nil) {
        if (required) {
            NSLog(@"[horde] missing required compute kernel '%@'", name);
        }
        return nil;
    }
    NSError *err = nil;
    id<MTLComputePipelineState> pso = [dev newComputePipelineStateWithFunction:fn error:&err];
    if (pso == nil) {
        NSLog(@"[horde] failed to build compute PSO '%@': %@", name, err.localizedDescription);
    }
    return pso;
}

static id<MTLTexture> hh_new_tex2d(
    id<MTLDevice> dev,
    MTLPixelFormat fmt,
    uint32_t w,
    uint32_t h,
    uint32_t arrayLen,
    MTLTextureUsage usage,
    NSString *label
) {
    MTLTextureDescriptor *td = [[MTLTextureDescriptor alloc] init];
    td.textureType = (arrayLen > 1u) ? MTLTextureType2DArray : MTLTextureType2D;
    td.pixelFormat = fmt;
    td.width = w;
    td.height = h;
    td.depth = 1;
    td.mipmapLevelCount = 1;
    td.arrayLength = (arrayLen > 1u) ? arrayLen : 1;
    td.sampleCount = 1;
    td.storageMode = MTLStorageModePrivate;
    td.hazardTrackingMode = MTLHazardTrackingModeUntracked;
    td.usage = usage;
    id<MTLTexture> tex = [dev newTextureWithDescriptor:td];
    if (tex != nil) tex.label = label;
    return tex;
}

static void hh_bake_impostors(HordeSystemImpl *s, id<MTLLibrary> lib, uint32_t archMask, bool waitForCompletion) {
    if (lib == nil || archMask == 0u) return;
    id<MTLFunction> vs = [lib newFunctionWithName:@"impostor_bake_vs"];
    id<MTLFunction> fs = [lib newFunctionWithName:@"impostor_bake_fs"];
    if (vs == nil || fs == nil) {
        s->impostorsBaked = false;
        return;
    }

    MTLRenderPipelineDescriptor *rpd = [[MTLRenderPipelineDescriptor alloc] init];
    rpd.label = @"horde.impostor_bake";
    rpd.vertexFunction = vs;
    rpd.fragmentFunction = fs;
    rpd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    rpd.colorAttachments[1].pixelFormat = MTLPixelFormatRGBA8Unorm;
    rpd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;

    NSError *err = nil;
    id<MTLRenderPipelineState> bakePso = [s->device newRenderPipelineStateWithDescriptor:rpd error:&err];
    if (bakePso == nil) {
        NSLog(@"[horde] impostor_bake PSO failed: %@", err.localizedDescription);
        return;
    }

    id<MTLRenderPipelineState> skinBakePso = nil;
    if (s->hasSkinned) {
        id<MTLFunction> svs = [lib newFunctionWithName:@"impostor_skin_bake_vs"];
        id<MTLFunction> sfs = [lib newFunctionWithName:@"impostor_skin_bake_fs"];
        if (svs != nil && sfs != nil) {
            MTLRenderPipelineDescriptor *srpd = [[MTLRenderPipelineDescriptor alloc] init];
            srpd.label = @"horde.impostor_skin_bake";
            srpd.vertexFunction = svs;
            srpd.fragmentFunction = sfs;
            srpd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
            srpd.colorAttachments[1].pixelFormat = MTLPixelFormatRGBA8Unorm;
            srpd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
            skinBakePso = [s->device newRenderPipelineStateWithDescriptor:srpd error:&err];
            if (skinBakePso == nil) {
                NSLog(@"[horde] impostor_skin_bake PSO failed: %@", err.localizedDescription);
            }
        }
    }

    id<MTLComputePipelineState> dilatePso = hh_make_cpso(s->device, lib, @"impostor_dilate_cs", false);

    id<MTLTexture> bakeDepth = hh_new_tex2d(
        s->device, MTLPixelFormatDepth32Float,
        HORDE_IMPOSTOR_ATLAS_DIM, HORDE_IMPOSTOR_ATLAS_DIM, 1u,
        MTLTextureUsageRenderTarget, @"horde.imp_bake_depth");
    id<MTLTexture> tmpAlb = nil;
    id<MTLTexture> tmpNrm = nil;
    if (dilatePso != nil) {
        tmpAlb = hh_new_tex2d(s->device, MTLPixelFormatRGBA8Unorm,
                              HORDE_IMPOSTOR_ATLAS_DIM, HORDE_IMPOSTOR_ATLAS_DIM, 1u,
                              MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead,
                              @"horde.imp_tmp_alb");
        tmpNrm = hh_new_tex2d(s->device, MTLPixelFormatRGBA8Unorm,
                              HORDE_IMPOSTOR_ATLAS_DIM, HORDE_IMPOSTOR_ATLAS_DIM, 1u,
                              MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead,
                              @"horde.imp_tmp_nrm");
    }

    id<MTLFence> fence = [s->device newFence];
    id<MTLCommandBuffer> cb = [s->queue commandBuffer];
    cb.label = @"horde.impostor_bake_cb";

    bool bakedAny = false;
    for (uint32_t arch = 0u; arch < HORDE_ARCH_COUNT; ++arch) {
        if ((archMask & (1u << arch)) == 0u) continue;
        const bool useSkin = s->archSkinned[arch] && (skinBakePso != nil);
        EnemyMeshSlice sl = useSkin ? s->creaturePack.slices[arch][0] : s->meshBank.slices[arch][0];
        if (sl.indexCount == 0u) continue;

        float cy, br;
        if (useSkin) {
            /* Matches horde_skin_impostor_bounds() in horde_render.metal. */
            const BcrArchMeta *am = &s->creaturePack.archMeta[arch];
            cy = 0.5f * (am->bounds_min[1] + am->bounds_max[1]);
            float hx = fmaxf(fabsf(am->bounds_min[0]), fabsf(am->bounds_max[0]));
            float hy = 0.5f * fmaxf(am->bounds_max[1] - am->bounds_min[1], 0.1f);
            float hz = fmaxf(fabsf(am->bounds_min[2]), fabsf(am->bounds_max[2]));
            br = fmaxf(sqrtf(hx * hx + hy * hy + hz * hz) * 1.15f, 0.35f);
        } else {
            HordeArchSpec spec = s->archSpecs[arch];
            cy = 0.5f * spec.height;
            br = fmaxf(hypotf(spec.radius, cy) * 1.18f, 0.35f);
        }

        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        if (dilatePso != nil && tmpAlb != nil && tmpNrm != nil) {
            rp.colorAttachments[0].texture = tmpAlb;
            rp.colorAttachments[1].texture = tmpNrm;
        } else {
            rp.colorAttachments[0].texture = s->impAlbedoTex;
            rp.colorAttachments[0].slice = arch;
            rp.colorAttachments[1].texture = s->impNormalTex;
            rp.colorAttachments[1].slice = arch;
        }
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 0.0);
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;

        rp.colorAttachments[1].loadAction = MTLLoadActionClear;
        rp.colorAttachments[1].clearColor = MTLClearColorMake(0.5, 1.0, 0.5, 0.0);
        rp.colorAttachments[1].storeAction = MTLStoreActionStore;

        rp.depthAttachment.texture = bakeDepth;
        rp.depthAttachment.loadAction = MTLLoadActionClear;
        rp.depthAttachment.clearDepth = 1.0;
        rp.depthAttachment.storeAction = MTLStoreActionDontCare;

        id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
        if (bakedAny) {
            [re waitForFence:fence beforeStages:MTLRenderStageFragment];
        }
        bakedAny = true;
        [re setRenderPipelineState:useSkin ? skinBakePso : bakePso];
        [re setDepthStencilState:s->dsOpaque];
        [re setCullMode:MTLCullModeBack];
        [re setFrontFacingWinding:MTLWindingCounterClockwise];
        id<MTLBuffer> bakeIb = useSkin ? s->creaturePack.ib : s->meshBank.ib;
        if (useSkin) {
            [re setVertexBuffer:s->creaturePack.vb          offset:0 atIndex:0];
            [re setVertexBuffer:s->creaturePack.batBuf      offset:0 atIndex:2];
            [re setVertexBuffer:s->creaturePack.archMetaBuf offset:0 atIndex:3];
        } else {
            [re setVertexBuffer:s->meshBank.vb offset:0 atIndex:0];
        }

        const uint32_t totalViews = HORDE_IMPOSTOR_GRID * HORDE_IMPOSTOR_GRID;
        for (uint32_t vi = 0u; vi < totalViews; ++vi) {
            uint32_t gx = vi % HORDE_IMPOSTOR_GRID;
            uint32_t gy = vi / HORDE_IMPOSTOR_GRID;
            MTLViewport vp = {
                .originX = (double)(gx * HORDE_IMPOSTOR_TILE),
                .originY = (double)(gy * HORDE_IMPOSTOR_TILE),
                .width   = (double)HORDE_IMPOSTOR_TILE,
                .height  = (double)HORDE_IMPOSTOR_TILE,
                .znear   = 0.0,
                .zfar    = 1.0,
            };
            [re setViewport:vp];
            MTLScissorRect sc = {
                .x      = gx * HORDE_IMPOSTOR_TILE,
                .y      = gy * HORDE_IMPOSTOR_TILE,
                .width  = HORDE_IMPOSTOR_TILE,
                .height = HORDE_IMPOSTOR_TILE,
            };
            [re setScissorRect:sc];

            HHImpostorBakeParams params = {
                .arch           = arch,
                .grid_dim       = HORDE_IMPOSTOR_GRID,
                .tile_dim       = HORDE_IMPOSTOR_TILE,
                .view_idx       = vi,
                .bound_radius   = br,
                .bound_center_y = cy,
                .pad0           = 0.0f,
                .pad1           = 0.0f,
            };
            [re setVertexBytes:&params length:sizeof(params) atIndex:1];
            [re drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                           indexCount:sl.indexCount
                            indexType:MTLIndexTypeUInt16
                          indexBuffer:bakeIb
                    indexBufferOffset:(NSUInteger)sl.indexOffset * sizeof(uint16_t)
                        instanceCount:1
                           baseVertex:(NSInteger)sl.baseVertex
                         baseInstance:0];
        }
        [re updateFence:fence afterStages:MTLRenderStageFragment];
        [re endEncoding];

        if (dilatePso != nil && tmpAlb != nil && tmpNrm != nil) {
            id<MTLTexture> dstAlb = [s->impAlbedoTex newTextureViewWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                       textureType:MTLTextureType2D
                                                                            levels:NSMakeRange(0, 1)
                                                                            slices:NSMakeRange(arch, 1)];
            id<MTLTexture> dstNrm = [s->impNormalTex newTextureViewWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                       textureType:MTLTextureType2D
                                                                            levels:NSMakeRange(0, 1)
                                                                            slices:NSMakeRange(arch, 1)];
            HHImpostorBakeParams params = {
                .arch           = arch,
                .grid_dim       = HORDE_IMPOSTOR_GRID,
                .tile_dim       = HORDE_IMPOSTOR_TILE,
                .view_idx       = 0u,
                .bound_radius   = br,
                .bound_center_y = cy,
                .pad0           = 0.0f,
                .pad1           = 0.0f,
            };
            id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
            [ce waitForFence:fence];
            [ce setComputePipelineState:dilatePso];
            [ce setTexture:tmpAlb atIndex:0];
            [ce setTexture:tmpNrm atIndex:1];
            [ce setTexture:dstAlb atIndex:2];
            [ce setTexture:dstNrm atIndex:3];
            [ce setBytes:&params length:sizeof(params) atIndex:0];
            [ce dispatchThreadgroups:MTLSizeMake(HORDE_IMPOSTOR_ATLAS_DIM / 16u,
                                                 HORDE_IMPOSTOR_ATLAS_DIM / 16u, 1)
               threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
            [ce updateFence:fence];
            [ce endEncoding];
        }
    }

    if (bakedAny) {
        [cb commit];
        if (waitForCompletion) {
            [cb waitUntilCompleted];
        }
        s->impostorsBaked = true;
    }
}

static bool hh_build_psos(HordeSystemImpl *s, id<MTLLibrary> renderLib, id<MTLLibrary> simLib) {
    id<MTLDevice> dev = s->device;
    id<MTLLibrary> sl = (simLib != nil) ? simLib : renderLib;

    /* Sim kernels (required for horde_encode_sim). */
    s->psoPrepare         = hh_make_cpso(dev, sl, @"horde_prepare_frame", true);
    s->psoClearGrid       = hh_make_cpso(dev, sl, @"horde_clear_grid", true);
    s->psoBulkSeed        = hh_make_cpso(dev, sl, @"horde_bulk_seed", true);
    s->psoApplyDeltas     = hh_make_cpso(dev, sl, @"horde_apply_deltas", true);
    s->psoHgridCount      = hh_make_cpso(dev, sl, @"horde_hgrid_count", true);
    s->psoHgridScanBlocks = hh_make_cpso(dev, sl, @"horde_hgrid_scan_blocks", true);
    s->psoHgridScanSpine  = hh_make_cpso(dev, sl, @"horde_hgrid_scan_spine", true);
    s->psoHgridScanAdd    = hh_make_cpso(dev, sl, @"horde_hgrid_scan_add", true);
    s->psoHgridScatter    = hh_make_cpso(dev, sl, @"horde_hgrid_scatter", true);
    s->psoStep            = hh_make_cpso(dev, sl, @"horde_step", true);
    s->psoArrowCcd        = hh_make_cpso(dev, sl, @"horde_arrow_ccd", true);
    s->psoMagnetism       = hh_make_cpso(dev, sl, @"horde_magnetism", false);
    s->psoResolveAttach   = hh_make_cpso(dev, sl, @"horde_resolve_attachments", false);
    s->psoDigest          = hh_make_cpso(dev, sl, @"horde_digest", false);

    /* Render-side compute kernels. */
    s->psoCullClassify = hh_make_cpso(dev, renderLib, @"horde_cull_classify", true);
    s->psoCullScan     = hh_make_cpso(dev, renderLib, @"horde_cull_scan", true);
    s->psoCullScatter  = hh_make_cpso(dev, renderLib, @"horde_cull_scatter", true);
    s->psoAoSplat      = hh_make_cpso(dev, renderLib, @"horde_ao_splat", true);
    s->psoAoResolve    = hh_make_cpso(dev, renderLib, @"horde_ao_resolve", true);
    s->psoLod4Clear    = hh_make_cpso(dev, renderLib, @"horde_lod4_clear", true);
    s->psoHizBuild     = hh_make_cpso(dev, renderLib, @"horde_hiz_build", false);

    if (!s->psoPrepare || !s->psoClearGrid || !s->psoBulkSeed || !s->psoApplyDeltas ||
        !s->psoHgridCount || !s->psoHgridScanBlocks || !s->psoHgridScanSpine ||
        !s->psoHgridScanAdd || !s->psoHgridScatter || !s->psoStep || !s->psoArrowCcd ||
        !s->psoCullClassify || !s->psoCullScan || !s->psoCullScatter ||
        !s->psoAoSplat || !s->psoAoResolve || !s->psoLod4Clear) {
        return false;
    }

    NSError *err = nil;

    /* Shadow PSO (fs: nil, Depth16Unorm). */
    {
        id<MTLFunction> vs = [renderLib newFunctionWithName:@"horde_shadow_vs"];
        if (vs == nil) { NSLog(@"[horde] missing horde_shadow_vs"); return false; }
        MTLRenderPipelineDescriptor *d = [[MTLRenderPipelineDescriptor alloc] init];
        d.label = @"horde.shadow";
        d.vertexFunction = vs;
        d.fragmentFunction = nil;
        d.depthAttachmentPixelFormat = s->shadowFormat;
        d.rasterSampleCount = 1;
        s->psoShadow = [dev newRenderPipelineStateWithDescriptor:d error:&err];
        if (s->psoShadow == nil) {
            NSLog(@"[horde] shadow PSO failed: %@", err.localizedDescription);
            return false;
        }
    }

    /* Main 3D Opaque PSO (strictly HSR-preserving, zero discard). */
    id<MTLFunction> meshVs = [renderLib newFunctionWithName:@"horde_mesh_vs"];
    if (meshVs == nil) { NSLog(@"[horde] missing horde_mesh_vs"); return false; }
    {
        id<MTLFunction> fs = [renderLib newFunctionWithName:@"horde_mesh_opaque_fs"];
        if (fs == nil) { NSLog(@"[horde] missing horde_mesh_opaque_fs"); return false; }
        MTLRenderPipelineDescriptor *d = [[MTLRenderPipelineDescriptor alloc] init];
        d.label = @"horde.opaque";
        d.vertexFunction = meshVs;
        d.fragmentFunction = fs;
        d.rasterSampleCount = s->sampleCount;
        d.colorAttachments[0].pixelFormat = s->colorFormat;
        d.colorAttachments[0].writeMask = MTLColorWriteMaskAll; /* writes signed _hdrTex.a */
        d.depthAttachmentPixelFormat = s->depthFormat;
        s->psoOpaque = [dev newRenderPipelineStateWithDescriptor:d error:&err];
        if (s->psoOpaque == nil) {
            NSLog(@"[horde] opaque PSO failed: %@", err.localizedDescription);
            return false;
        }
    }

    /* Dying dissolve PSO (specialized with kHordeIsDying = true). */
    {
        MTLFunctionConstantValues *fcv = [[MTLFunctionConstantValues alloc] init];
        bool isDying = true;
        [fcv setConstantValue:&isDying type:MTLDataTypeBool atIndex:0];
        id<MTLFunction> fs = [renderLib newFunctionWithName:@"horde_mesh_dying_fs"
                                             constantValues:fcv
                                                      error:&err];
        if (fs == nil) {
            fs = [renderLib newFunctionWithName:@"horde_mesh_dying_fs"];
        }
        if (fs == nil) { NSLog(@"[horde] missing horde_mesh_dying_fs"); return false; }
        MTLRenderPipelineDescriptor *d = [[MTLRenderPipelineDescriptor alloc] init];
        d.label = @"horde.dying";
        d.vertexFunction = meshVs;
        d.fragmentFunction = fs;
        d.rasterSampleCount = s->sampleCount;
        d.colorAttachments[0].pixelFormat = s->colorFormat;
        d.colorAttachments[0].writeMask = MTLColorWriteMaskAll;
        d.depthAttachmentPixelFormat = s->depthFormat;
        s->psoDying = [dev newRenderPipelineStateWithDescriptor:d error:&err];
        if (s->psoDying == nil) {
            NSLog(@"[horde] dying PSO failed: %@", err.localizedDescription);
            return false;
        }
    }

    /* LOD3 Hemi-Oct Impostor PSO (alpha cutout, drawn after opaque). */
    {
        id<MTLFunction> vs = [renderLib newFunctionWithName:@"horde_impostor_vs"];
        id<MTLFunction> fs = [renderLib newFunctionWithName:@"horde_impostor_fs"];
        if (vs != nil && fs != nil) {
            MTLRenderPipelineDescriptor *d = [[MTLRenderPipelineDescriptor alloc] init];
            d.label = @"horde.impostor";
            d.vertexFunction = vs;
            d.fragmentFunction = fs;
            d.rasterSampleCount = s->sampleCount;
            d.colorAttachments[0].pixelFormat = s->colorFormat;
            d.colorAttachments[0].writeMask = MTLColorWriteMaskAll;
            d.depthAttachmentPixelFormat = s->depthFormat;
            s->psoImpostor = [dev newRenderPipelineStateWithDescriptor:d error:&err];
            if (s->psoImpostor == nil) {
                NSLog(@"[horde] impostor PSO failed: %@", err.localizedDescription);
            }
        }
    }

    /* Optional GPU BAT skinned creature PSOs (used when creatures.bcr loads). */
    {
        id<MTLFunction> shVs = [renderLib newFunctionWithName:@"horde_skin_shadow_vs"];
        if (shVs != nil) {
            MTLRenderPipelineDescriptor *d = [[MTLRenderPipelineDescriptor alloc] init];
            d.label = @"horde.skin_shadow";
            d.vertexFunction = shVs;
            d.fragmentFunction = nil;
            d.depthAttachmentPixelFormat = s->shadowFormat;
            d.rasterSampleCount = 1;
            s->psoSkinShadow = [dev newRenderPipelineStateWithDescriptor:d error:&err];
            if (s->psoSkinShadow == nil) {
                NSLog(@"[horde] skin shadow PSO failed: %@", err.localizedDescription);
            }
        }

        id<MTLFunction> skVs = [renderLib newFunctionWithName:@"horde_skin_vs"];
        id<MTLFunction> skOpqFs = [renderLib newFunctionWithName:@"horde_skin_opaque_fs"];
        if (skVs != nil && skOpqFs != nil) {
            MTLRenderPipelineDescriptor *d = [[MTLRenderPipelineDescriptor alloc] init];
            d.label = @"horde.skin_opaque";
            d.vertexFunction = skVs;
            d.fragmentFunction = skOpqFs;
            d.rasterSampleCount = s->sampleCount;
            d.colorAttachments[0].pixelFormat = s->colorFormat;
            d.colorAttachments[0].writeMask = MTLColorWriteMaskAll;
            d.depthAttachmentPixelFormat = s->depthFormat;
            s->psoSkinOpaque = [dev newRenderPipelineStateWithDescriptor:d error:&err];
            if (s->psoSkinOpaque == nil) {
                NSLog(@"[horde] skin opaque PSO failed: %@", err.localizedDescription);
            }
        }

        if (skVs != nil) {
            MTLFunctionConstantValues *fcv = [[MTLFunctionConstantValues alloc] init];
            bool isDying = true;
            [fcv setConstantValue:&isDying type:MTLDataTypeBool atIndex:0];
            id<MTLFunction> skDyFs = [renderLib newFunctionWithName:@"horde_skin_dying_fs"
                                                     constantValues:fcv
                                                              error:&err];
            if (skDyFs == nil) {
                skDyFs = [renderLib newFunctionWithName:@"horde_skin_dying_fs"];
            }
            if (skDyFs != nil) {
                MTLRenderPipelineDescriptor *d = [[MTLRenderPipelineDescriptor alloc] init];
                d.label = @"horde.skin_dying";
                d.vertexFunction = skVs;
                d.fragmentFunction = skDyFs;
                d.rasterSampleCount = s->sampleCount;
                d.colorAttachments[0].pixelFormat = s->colorFormat;
                d.colorAttachments[0].writeMask = MTLColorWriteMaskAll;
                d.depthAttachmentPixelFormat = s->depthFormat;
                s->psoSkinDying = [dev newRenderPipelineStateWithDescriptor:d error:&err];
                if (s->psoSkinDying == nil) {
                    NSLog(@"[horde] skin dying PSO failed: %@", err.localizedDescription);
                }
            }
        }

        id<MTLFunction> impVs = [renderLib newFunctionWithName:@"horde_skin_impostor_vs"];
        id<MTLFunction> impFs = [renderLib newFunctionWithName:@"horde_skin_impostor_fs"];
        if (impVs != nil && impFs != nil) {
            MTLRenderPipelineDescriptor *d = [[MTLRenderPipelineDescriptor alloc] init];
            d.label = @"horde.skin_impostor";
            d.vertexFunction = impVs;
            d.fragmentFunction = impFs;
            d.rasterSampleCount = s->sampleCount;
            d.colorAttachments[0].pixelFormat = s->colorFormat;
            d.colorAttachments[0].writeMask = MTLColorWriteMaskAll;
            d.depthAttachmentPixelFormat = s->depthFormat;
            s->psoSkinImpostor = [dev newRenderPipelineStateWithDescriptor:d error:&err];
            if (s->psoSkinImpostor == nil) {
                NSLog(@"[horde] skin impostor PSO failed: %@", err.localizedDescription);
            }
        }
    }

    /* LOD4 1x post-resolve fullscreen splat PSO (no depth attachment; reads resolvedDepthTex). */
    {
        id<MTLFunction> vs = [renderLib newFunctionWithName:@"horde_lod4_vs"];
        id<MTLFunction> fs = [renderLib newFunctionWithName:@"horde_lod4_fs"];
        if (vs != nil && fs != nil) {
            MTLRenderPipelineDescriptor *d = [[MTLRenderPipelineDescriptor alloc] init];
            d.label = @"horde.lod4_resolve";
            d.vertexFunction = vs;
            d.fragmentFunction = fs;
            d.rasterSampleCount = 1;
            d.colorAttachments[0].pixelFormat = s->colorFormat;
            d.colorAttachments[0].writeMask = MTLColorWriteMaskAll;
            d.depthAttachmentPixelFormat = MTLPixelFormatInvalid;
            s->psoLod4 = [dev newRenderPipelineStateWithDescriptor:d error:&err];
            if (s->psoLod4 == nil) {
                NSLog(@"[horde] lod4 PSO failed: %@", err.localizedDescription);
            }
        }
    }

    return true;
}

static void hh_fill_bucket_meta(HHBucketMeta out[HH_TOTAL_BUCKETS]) {
    /* [0..19] OPAQUE: arch * 4 + lod */
    for (uint32_t a = 0u; a < HORDE_ARCH_COUNT; ++a) {
        for (uint32_t l = 0u; l < HORDE_LOD_COUNT; ++l) {
            uint32_t b = HH_OPAQUE_BUCKET_OFF + a * HORDE_LOD_COUNT + l;
            out[b] = (HHBucketMeta){ a, l, HH_PASS_OPAQUE, a * HORDE_LOD_COUNT + l };
        }
    }
    /* [20..24] DYING: 20 + arch (reuses LOD1 mesh) */
    for (uint32_t a = 0u; a < HORDE_ARCH_COUNT; ++a) {
        uint32_t b = HH_DYING_BUCKET_OFF + a;
        out[b] = (HHBucketMeta){ a, 1u, HH_PASS_DYING, a * HORDE_LOD_COUNT + 1u };
    }
    /* [25..39] SHADOW: 25 + arch * 3 + slod (S-LOD0->LOD1, S-LOD1->LOD2, S-LOD2->LOD3) */
    for (uint32_t a = 0u; a < HORDE_ARCH_COUNT; ++a) {
        for (uint32_t sl = 0u; sl < HORDE_SHADOW_LOD_COUNT; ++sl) {
            uint32_t b = HH_SHADOW_BUCKET_OFF + a * HORDE_SHADOW_LOD_COUNT + sl;
            out[b] = (HHBucketMeta){ a, sl, HH_PASS_SHADOW, a * HORDE_LOD_COUNT + (sl + 1u) };
        }
    }
}

/* -------------------------------------------------------------------------- */
/* Lifecycle                                                                  */
/* -------------------------------------------------------------------------- */

HordeSystem *horde_create(const HordeInitDesc *desc) {
    if (desc == NULL || desc->device == nil || desc->queue == nil || desc->hordeLib == nil) {
        return NULL;
    }

    @autoreleasepool {
        HordeSystemImpl *s = [[HordeSystemImpl alloc] init];
        s->device   = desc->device;
        s->queue    = desc->queue;
        s->hordeLib = desc->hordeLib;
        for (uint32_t r = 0u; r < HH_RETIRE_FRAMES; ++r) {
            s->retiredBufs[r] = [[NSMutableArray alloc] init];
        }
        s->retireCursor = 0u;

        uint32_t cap = (desc->maxCap == 0u) ? HORDE_MAX_CAP : desc->maxCap;
        if (cap > HORDE_STRETCH_CAP) cap = HORDE_STRETCH_CAP;
        s->maxCap       = cap;
        s->width        = (desc->width  > 0u) ? desc->width  : 1920u;
        s->height       = (desc->height > 0u) ? desc->height : 1080u;
        s->sampleCount  = (desc->sampleCount > 0u) ? desc->sampleCount : 4u;
        s->colorFormat  = (desc->colorFormat  != MTLPixelFormatInvalid) ? desc->colorFormat  : MTLPixelFormatRGBA16Float;
        s->depthFormat  = (desc->depthFormat  != MTLPixelFormatInvalid) ? desc->depthFormat  : MTLPixelFormatDepth32Float;
        s->shadowFormat = (desc->shadowFormat != MTLPixelFormatInvalid) ? desc->shadowFormat : MTLPixelFormatDepth16Unorm;
        s->lodBias       = 1.0f;
        s->gpuMsEma      = 0.0f;
        s->emaInit       = false;
        s->forceLod      = -1;
        s->lastActiveCap = 0u;

        if (desc->archSpecs != NULL) {
            memcpy(s->archSpecs, desc->archSpecs, sizeof(s->archSpecs));
        } else {
            enemy_default_arch_specs(s->archSpecs);
        }

        if (!enemy_meshes_build(s->device, &s->meshBank)) {
            NSLog(@"[horde] enemy_meshes_build failed");
            return NULL;
        }

        if (!hh_build_psos(s, desc->hordeLib, desc->simLib)) {
            return NULL;
        }

        /* Auto-load creatures.bcr (BCR1) for GPU BAT skeletal skinning if available. */
        s->hasSkinned = false;
        memset(s->archSkinned, 0, sizeof(s->archSkinned));
        if (creature_pack_load(s->device, desc->creaturePackPath, &s->creaturePack)) {
            if (s->psoSkinShadow != nil && s->psoSkinOpaque != nil && s->psoSkinDying != nil) {
                s->hasSkinned = true;
                for (uint32_t a = 0u; a < HORDE_ARCH_COUNT; ++a) {
                    s->archSkinned[a] = (s->creaturePack.archMeta[a].present != 0u);
                }
                creature_pack_apply_arch_specs(s->creaturePack.archMeta, s->archSpecs);
                NSLog(@"[horde] loaded creatures.bcr '%s': %u/%u arches (mask=0x%x), %u verts, %u indices, %u bone_mats, %.1f KiB (BAT %.1f KiB)",
                      s->creaturePack.loadedPath,
                      s->creaturePack.presentCount, HORDE_ARCH_COUNT,
                      s->creaturePack.presentMask,
                      s->creaturePack.totalVerts,
                      s->creaturePack.totalIndices,
                      s->creaturePack.totalBoneMats,
                      (double)s->creaturePack.totalBytes / 1024.0,
                      (double)(s->creaturePack.totalBoneMats * BCR_BONE_MAT_BYTES) / 1024.0);
            } else {
                NSLog(@"[horde] creatures.bcr found at '%s' but skinned PSOs unavailable; falling back to procedural enemy_meshes",
                      s->creaturePack.loadedPath);
            }
        } else {
            NSLog(@"[horde] creatures.bcr not found; using procedural enemy_meshes fallback (%u verts, %u indices, %.1f KiB)",
                  s->meshBank.totalVerts, s->meshBank.totalIndices,
                  (double)s->meshBank.totalBytes / 1024.0);
        }

        const MTLResourceOptions privOpts =
            MTLResourceStorageModePrivate | MTLResourceHazardTrackingModeUntracked;
        const MTLResourceOptions sharedOpts =
            MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked;

        id<MTLDevice> dev = s->device;
        const NSUInteger n = (NSUInteger)cap;

        /* Planar 16 B SoA buffers (staggered base offsets). */
        s->cullBuf = hh_new_buf(dev, hh_align256(n * 16u) + HH_OFF_CULL, privOpts, @"horde.cull16");
        s->visBuf  = hh_new_buf(dev, hh_align256(n * 16u) + HH_OFF_VIS,  privOpts, @"horde.vis16");
        s->velBuf  = hh_new_buf(dev, hh_align256(n * 16u) + HH_OFF_VEL,  privOpts, @"horde.vel16");
        s->hpBuf   = hh_new_buf(dev, hh_align256(n *  4u) + HH_OFF_HP,   privOpts, @"horde.hp");
        s->genBuf  = hh_new_buf(dev, hh_align256(n *  4u) + HH_OFF_GEN,  privOpts, @"horde.gen");

        /* 4-tier HGrid buffers. */
        s->entCellBuf    = hh_new_buf(dev, hh_align256(n * 4u), privOpts, @"horde.ent_cell");
        s->cellCountsBuf = hh_new_buf(dev, hh_align256((NSUInteger)HGRID_TOTAL_CELLS * 4u), privOpts, @"horde.cell_counts");
        s->cellStartsBuf = hh_new_buf(dev, hh_align256((NSUInteger)HGRID_TOTAL_CELLS * 4u), privOpts, @"horde.cell_starts");
        s->cellCursorBuf = hh_new_buf(dev, hh_align256((NSUInteger)HGRID_TOTAL_CELLS * 4u), privOpts, @"horde.cell_cursor");
        s->blockSumsBuf  = hh_new_buf(dev, hh_align256((NSUInteger)HGRID_SCAN_BLOCKS * 4u), privOpts, @"horde.block_sums");
        s->macroCellsBuf = hh_new_buf(dev, hh_align256((NSUInteger)HGRID_MACRO_CELLS * HH_MACRO_CELL_BYTES), privOpts, @"horde.macro_cells");
        s->sortedPosRBuf = hh_new_buf(dev, hh_align256(n * 16u), privOpts, @"horde.sorted_pos_r");
        s->sortedSlotBuf = hh_new_buf(dev, hh_align256(n * 4u),  privOpts, @"horde.sorted_slot");

        /* Blast queues, death bridge, counters, resolved stuck arrows. */
        s->blastQBuf[0]      = hh_new_buf(dev, hh_align256(HH_BLAST_QUEUE_BYTES), privOpts, @"horde.blast_q0");
        s->blastQBuf[1]      = hh_new_buf(dev, hh_align256(HH_BLAST_QUEUE_BYTES), privOpts, @"horde.blast_q1");
        s->activeBlastsBuf   = hh_new_buf(dev, hh_align256((NSUInteger)HORDE_MAX_BLASTS * sizeof(HordeBlastSlot)), privOpts, @"horde.active_blasts");
        s->deathEventsBuf    = hh_new_buf(dev, (NSUInteger)BOW_MAX_DEATH_EVENTS * sizeof(BowDeathEvent), privOpts, @"horde.death_events");
        s->deathCountBuf     = hh_new_buf(dev, HH_DEATH_CNT_BYTES, privOpts, @"horde.death_count");
        s->countersBuf       = hh_new_buf(dev, HH_COUNTERS_BYTES, privOpts, @"horde.counters");
        s->resolvedArrowsBuf = hh_new_buf(dev, hh_align256((NSUInteger)HORDE_MAX_ATTACHMENTS * sizeof(HordeTrs32)), privOpts, @"horde.resolved_arrows");

        /* Cull, indirect draw, AO accum & LOD4 splat. */
        s->packedBucketBuf = hh_new_buf(dev, hh_align256(n * sizeof(uint16_t)), privOpts, @"horde.packed_bucket");
        s->bucketCountsBuf = hh_new_buf(dev, hh_align256(HH_TOTAL_BUCKETS * 4u), privOpts, @"horde.bucket_counts");
        s->bucketCursorBuf = hh_new_buf(dev, hh_align256(HH_TOTAL_BUCKETS * 4u), privOpts, @"horde.bucket_cursor");
        s->bucketEndsBuf   = hh_new_buf(dev, hh_align256(HH_TOTAL_BUCKETS * 4u), privOpts, @"horde.bucket_ends");
        s->drawArgsBuf     = hh_new_buf(dev, hh_align256(HH_TOTAL_BUCKETS * HH_DRAW_ARGS_BYTES), privOpts, @"horde.draw_args");
        s->drawRefsBuf     = hh_new_buf(dev, hh_align256(2u * n * HH_DRAW_REF_BYTES), privOpts, @"horde.draw_refs");
        s->aoAccumBuf      = hh_new_buf(dev, (NSUInteger)HORDE_AO_DIM * HORDE_AO_DIM * 4u, privOpts, @"horde.ao_accum");
        s->lod4SplatBuf    = hh_new_buf(dev, hh_align256((NSUInteger)s->width * s->height * 4u), privOpts, @"horde.lod4_splat");

        /* Static metadata & dummy buffer. */
        s->archSpecsBuf  = hh_new_buf(dev, hh_align256(sizeof(s->archSpecs)), sharedOpts, @"horde.arch_specs");
        s->bucketMetaBuf = hh_new_buf(dev, hh_align256(HH_TOTAL_BUCKETS * sizeof(HHBucketMeta)), sharedOpts, @"horde.bucket_meta");
        s->meshSlicesBuf = hh_new_buf(dev, hh_align256(sizeof(s->meshBank.slices)), sharedOpts, @"horde.mesh_slices");
        s->dummyBuf      = hh_new_buf(dev, 256u, sharedOpts, @"horde.dummy");

        memcpy(s->archSpecsBuf.contents, s->archSpecs, sizeof(s->archSpecs));
        HHBucketMeta meta[HH_TOTAL_BUCKETS];
        hh_fill_bucket_meta(meta);
        memcpy(s->bucketMetaBuf.contents, meta, sizeof(meta));
        {
            EnemyMeshSlice activeSlices[HORDE_ARCH_COUNT][HORDE_LOD_COUNT];
            for (uint32_t a = 0u; a < HORDE_ARCH_COUNT; ++a) {
                const EnemyMeshSlice *src = s->archSkinned[a]
                    ? s->creaturePack.slices[a]
                    : s->meshBank.slices[a];
                memcpy(activeSlices[a], src, sizeof(activeSlices[a]));
            }
            memcpy(s->meshSlicesBuf.contents, activeSlices, sizeof(activeSlices));
        }
        memset(s->dummyBuf.contents, 0, 256u);

        /* 3-slot Shared UMA rings. */
        s->batchRingBuf    = hh_new_buf(dev, (NSUInteger)HORDE_RING_COUNT * sizeof(HordeBatch), sharedOpts, @"horde.batch_ring");
        s->readbackRingBuf = hh_new_buf(dev, (NSUInteger)HORDE_RING_COUNT * sizeof(HordeReadbackSlot), sharedOpts, @"horde.readback_ring");
        s->frameRingBuf    = hh_new_buf(dev, (NSUInteger)HORDE_RING_COUNT * HORDE_FRAME_GPU_STRIDE, sharedOpts, @"horde.frame_ring");
        memset(s->batchRingBuf.contents, 0, s->batchRingBuf.length);
        memset(s->readbackRingBuf.contents, 0, s->readbackRingBuf.length);
        memset(s->frameRingBuf.contents, 0, s->frameRingBuf.length);

        const NSUInteger flowBytes = (NSUInteger)HORDE_FLOW_DIM * HORDE_FLOW_DIM * 2u;
        s->flowStagingBuf = hh_new_buf(dev, flowBytes, sharedOpts, @"horde.flow_staging");
        memset(s->flowStagingBuf.contents, 0, flowBytes);
        s->flowDirty = false;

        /* Textures. */
        s->terrainSdfTex = hh_new_tex2d(dev, MTLPixelFormatRGBA16Float,
                                        HORDE_SDF_DIM, HORDE_SDF_DIM, 1u,
                                        MTLTextureUsageShaderRead, @"horde.terrain_sdf");
        s->flowTex       = hh_new_tex2d(dev, MTLPixelFormatRG8Snorm,
                                        HORDE_FLOW_DIM, HORDE_FLOW_DIM, 1u,
                                        MTLTextureUsageShaderRead, @"horde.flow_tex");
        s->contactAoTex  = hh_new_tex2d(dev, MTLPixelFormatR8Unorm,
                                        HORDE_AO_DIM, HORDE_AO_DIM, 1u,
                                        MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite,
                                        @"horde.contact_ao");
        s->hizTex        = hh_new_tex2d(dev, MTLPixelFormatR32Float,
                                        HORDE_HIZ_W, HORDE_HIZ_H, 1u,
                                        MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite,
                                        @"horde.hiz");
        s->impAlbedoTex  = hh_new_tex2d(dev, MTLPixelFormatRGBA8Unorm,
                                        HORDE_IMPOSTOR_ATLAS_DIM, HORDE_IMPOSTOR_ATLAS_DIM,
                                        HORDE_ARCH_COUNT,
                                        MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget | MTLTextureUsageShaderWrite,
                                        @"horde.imp_albedo");
        s->impNormalTex  = hh_new_tex2d(dev, MTLPixelFormatRGBA8Unorm,
                                        HORDE_IMPOSTOR_ATLAS_DIM, HORDE_IMPOSTOR_ATLAS_DIM,
                                        HORDE_ARCH_COUNT,
                                        MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget | MTLTextureUsageShaderWrite,
                                        @"horde.imp_normal");
        s->dummyShadowTex = hh_new_tex2d(dev, s->shadowFormat, 1u, 1u, 1u,
                                         MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget,
                                         @"horde.dummy_shadow");

        if (!s->cullBuf || !s->visBuf || !s->velBuf || !s->hpBuf || !s->genBuf ||
            !s->deathEventsBuf || !s->deathCountBuf || !s->drawRefsBuf ||
            !s->terrainSdfTex || !s->flowTex || !s->contactAoTex || !s->hizTex) {
            NSLog(@"[horde] GPU resource allocation failed");
            return NULL;
        }

        /* Samplers. */
        {
            MTLSamplerDescriptor *sd = [[MTLSamplerDescriptor alloc] init];
            sd.minFilter = MTLSamplerMinMagFilterLinear;
            sd.magFilter = MTLSamplerMinMagFilterLinear;
            sd.sAddressMode = MTLSamplerAddressModeClampToEdge;
            sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
            s->linearClampSmp = [dev newSamplerStateWithDescriptor:sd];

            MTLSamplerDescriptor *cs = [[MTLSamplerDescriptor alloc] init];
            cs.minFilter = MTLSamplerMinMagFilterLinear;
            cs.magFilter = MTLSamplerMinMagFilterLinear;
            cs.sAddressMode = MTLSamplerAddressModeClampToEdge;
            cs.tAddressMode = MTLSamplerAddressModeClampToEdge;
            cs.compareFunction = MTLCompareFunctionLessEqual;
            s->shadowCmpSmp = [dev newSamplerStateWithDescriptor:cs];
        }

        /* Depth-stencil states. */
        {
            MTLDepthStencilDescriptor *dd = [[MTLDepthStencilDescriptor alloc] init];
            dd.depthCompareFunction = MTLCompareFunctionLess;
            dd.depthWriteEnabled = YES;
            s->dsOpaque = [dev newDepthStencilStateWithDescriptor:dd];

            dd.depthCompareFunction = MTLCompareFunctionLessEqual;
            dd.depthWriteEnabled = YES;
            s->dsShadow = [dev newDepthStencilStateWithDescriptor:dd];

            dd.depthCompareFunction = MTLCompareFunctionAlways;
            dd.depthWriteEnabled = NO;
            s->dsLod4 = [dev newDepthStencilStateWithDescriptor:dd];
        }

        s->blitFence       = [dev newFence];
        s->simDoneFence    = [dev newFence];
        s->hizDoneFence    = [dev newFence];
        s->renderDoneFence = [dev newFence];
        s->lod4DoneFence   = [dev newFence];

        /* One-time startup initialization blit (zero Private buffers + upload SDF/flow/AO). */
        {
            const NSUInteger sdfTexels = (NSUInteger)HORDE_SDF_DIM * HORDE_SDF_DIM;
            const NSUInteger sdfBytes  = sdfTexels * 4u * sizeof(uint16_t);
            id<MTLBuffer> sdfStage = hh_new_buf(dev, sdfBytes, sharedOpts, @"horde.sdf_stage");
            uint16_t *dst = (uint16_t *)sdfStage.contents;
            if (desc->terrainSdfRgba16f != NULL) {
                memcpy(dst, desc->terrainSdfRgba16f, sdfBytes);
            } else if (desc->terrainSdfRgba32f != NULL) {
                const float *src = desc->terrainSdfRgba32f;
                for (NSUInteger i = 0u; i < sdfTexels * 4u; ++i) {
                    dst[i] = hh_f32_to_f16(src[i]);
                }
            } else {
                const uint16_t h0  = hh_f32_to_f16(0.0f);
                const uint16_t h64 = hh_f32_to_f16(64.0f);
                for (NSUInteger i = 0u; i < sdfTexels; ++i) {
                    dst[i * 4u + 0u] = h0;
                    dst[i * 4u + 1u] = h64;
                    dst[i * 4u + 2u] = h0;
                    dst[i * 4u + 3u] = h0;
                }
            }

            const NSUInteger aoBytes = (NSUInteger)HORDE_AO_DIM * HORDE_AO_DIM;
            id<MTLBuffer> aoStage = hh_new_buf(dev, aoBytes, sharedOpts, @"horde.ao_stage");
            memset(aoStage.contents, 0xFF, aoBytes); /* 1.0 = fully lit */

            id<MTLCommandBuffer> cb = [s->queue commandBuffer];
            cb.label = @"horde.init_cb";
            id<MTLBlitCommandEncoder> bl = [cb blitCommandEncoder];

            id<MTLBuffer> toZero[] = {
                s->cullBuf, s->visBuf, s->velBuf, s->hpBuf, s->genBuf,
                s->entCellBuf, s->cellCountsBuf, s->cellStartsBuf, s->cellCursorBuf,
                s->blockSumsBuf, s->macroCellsBuf, s->sortedPosRBuf, s->sortedSlotBuf,
                s->blastQBuf[0], s->blastQBuf[1], s->activeBlastsBuf,
                s->deathEventsBuf, s->deathCountBuf, s->countersBuf, s->resolvedArrowsBuf,
                s->packedBucketBuf, s->bucketCountsBuf, s->bucketCursorBuf, s->bucketEndsBuf,
                s->drawArgsBuf, s->drawRefsBuf, s->aoAccumBuf, s->lod4SplatBuf,
            };
            const size_t zeroCount = sizeof(toZero) / sizeof(toZero[0]);
            for (size_t i = 0u; i < zeroCount; ++i) {
                if (toZero[i] != nil) {
                    [bl fillBuffer:toZero[i] range:NSMakeRange(0, toZero[i].length) value:0];
                }
            }

            [bl copyFromBuffer:sdfStage
                  sourceOffset:0
             sourceBytesPerRow:(NSUInteger)HORDE_SDF_DIM * 8u
           sourceBytesPerImage:sdfBytes
                    sourceSize:MTLSizeMake(HORDE_SDF_DIM, HORDE_SDF_DIM, 1)
                     toTexture:s->terrainSdfTex
              destinationSlice:0
              destinationLevel:0
             destinationOrigin:MTLOriginMake(0, 0, 0)];

            [bl copyFromBuffer:s->flowStagingBuf
                  sourceOffset:0
             sourceBytesPerRow:(NSUInteger)HORDE_FLOW_DIM * 2u
           sourceBytesPerImage:flowBytes
                    sourceSize:MTLSizeMake(HORDE_FLOW_DIM, HORDE_FLOW_DIM, 1)
                     toTexture:s->flowTex
              destinationSlice:0
              destinationLevel:0
             destinationOrigin:MTLOriginMake(0, 0, 0)];

            [bl copyFromBuffer:aoStage
                  sourceOffset:0
             sourceBytesPerRow:(NSUInteger)HORDE_AO_DIM
           sourceBytesPerImage:aoBytes
                    sourceSize:MTLSizeMake(HORDE_AO_DIM, HORDE_AO_DIM, 1)
                     toTexture:s->contactAoTex
              destinationSlice:0
              destinationLevel:0
             destinationOrigin:MTLOriginMake(0, 0, 0)];

            [bl endEncoding];

            /* Clear 1x1 dummy shadow texture to 1.0 (unshadowed). */
            MTLRenderPassDescriptor *srp = [MTLRenderPassDescriptor renderPassDescriptor];
            srp.depthAttachment.texture = s->dummyShadowTex;
            srp.depthAttachment.loadAction = MTLLoadActionClear;
            srp.depthAttachment.clearDepth = 1.0;
            srp.depthAttachment.storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> sre = [cb renderCommandEncoderWithDescriptor:srp];
            [sre endEncoding];

            [cb commit];
            [cb waitUntilCompleted];
        }

        /* Startup 8x8 hemi-octahedral impostor bake (if impostor_bake_* is linked). */
        hh_bake_impostors(s, desc->hordeLib, 0xFFFFFFFFu, true);

        HordeSystem *h = (HordeSystem *)calloc(1u, sizeof(HordeSystem));
        if (h == NULL) return NULL;
        h->impl = (void *)CFBridgingRetain(s);
        return h;
    }
}

void horde_destroy(HordeSystem *h) {
    if (h == NULL) return;
    if (h->impl != NULL) {
        CFRelease(h->impl);
        h->impl = NULL;
    }
    free(h);
}

void horde_resize(HordeSystem *h, uint32_t width, uint32_t height) {
    HordeSystemImpl *s = hh_impl(h);
    if (s == nil || width == 0u || height == 0u) return;
    if (s->width == width && s->height == height) return;

    s->width  = width;
    s->height = height;
    NSUInteger needed = hh_align256((NSUInteger)width * (NSUInteger)height * 4u);
    if (s->lod4SplatBuf == nil || s->lod4SplatBuf.length < needed) {
        const MTLResourceOptions privOpts =
            MTLResourceStorageModePrivate | MTLResourceHazardTrackingModeUntracked;
        s->lod4SplatBuf = hh_new_buf(s->device, needed, privOpts, @"horde.lod4_splat");
    }
}

/* -------------------------------------------------------------------------- */
/* CPU Staging, Flow Upload, Readback & Governor                              */
/* -------------------------------------------------------------------------- */

HordeBatch *horde_begin_slot(HordeSystem *h, uint32_t slot) {
    HordeSystemImpl *s = hh_impl(h);
    if (s == nil) return NULL;
    uint32_t idx = slot % HORDE_RING_COUNT;
    uint8_t *base = (uint8_t *)s->batchRingBuf.contents + (NSUInteger)idx * sizeof(HordeBatch);
    HordeBatch *b = (HordeBatch *)base;
    memset(&b->header, 0, sizeof(b->header));
    b->header.lod_bias = s->lodBias;
    s->frameWritten[idx] = false;
    return b;
}

void horde_upload_flow(HordeSystem *h, const int8_t *rg8_snorm, uint32_t dim) {
    HordeSystemImpl *s = hh_impl(h);
    if (s == nil || rg8_snorm == NULL || dim != HORDE_FLOW_DIM) return;
    const size_t bytes = (size_t)HORDE_FLOW_DIM * HORDE_FLOW_DIM * 2u;
    memcpy(s->flowStagingBuf.contents, rg8_snorm, bytes);
    s->flowDirty = true;
}

bool horde_read_combat(
    const HordeSystem *h,
    uint32_t readSlot,
    HordeCombatReadback *outReadback,
    const HordeHitEvent **outHits,
    uint32_t *outHitCount
) {
    HordeSystemImpl *s = hh_impl(h);
    if (s == nil) return false;
    uint32_t idx = readSlot % HORDE_RING_COUNT;
    const uint8_t *base = (const uint8_t *)s->readbackRingBuf.contents +
                          (NSUInteger)idx * sizeof(HordeReadbackSlot);
    const HordeReadbackSlot *rs = (const HordeReadbackSlot *)base;
    if (rs->summary.frame_tick == 0u) {
        if (outHits != NULL) *outHits = NULL;
        if (outHitCount != NULL) *outHitCount = 0u;
        return false;
    }
    if (outReadback != NULL) {
        *outReadback = rs->summary;
    }
    uint32_t hc = rs->summary.hit_event_count;
    if (hc > HORDE_MAX_HIT_EVENTS) hc = HORDE_MAX_HIT_EVENTS;
    if (outHits != NULL) *outHits = rs->hits;
    if (outHitCount != NULL) *outHitCount = hc;
    return true;
}

float horde_update_governor(HordeSystem *h, float gpu_ms) {
    HordeSystemImpl *s = hh_impl(h);
    if (s == nil) return 1.0f;
    if (!(gpu_ms > 0.0f) || !isfinite(gpu_ms)) {
        return s->lodBias;
    }
    if (!s->emaInit) {
        s->gpuMsEma = gpu_ms;
        s->emaInit  = true;
    } else {
        s->gpuMsEma = s->gpuMsEma * 0.75f + gpu_ms * 0.25f;
    }
    if (s->gpuMsEma > 5.2f) {
        s->lodBias *= 0.92f;
    } else if (s->gpuMsEma < 4.5f) {
        s->lodBias *= 1.01f;
    }
    if (s->lodBias < 0.65f) s->lodBias = 0.65f;
    if (s->lodBias > 1.15f) s->lodBias = 1.15f;
    return s->lodBias;
}

bool horde_has_skinned_creatures(const HordeSystem *h) {
    HordeSystemImpl *s = hh_impl(h);
    return (s != nil) && s->hasSkinned;
}

static void hh_retire_buf(HordeSystemImpl *s, id<MTLBuffer> buf) {
    if (s == nil || buf == nil) return;
    NSMutableArray<id<MTLBuffer>> *bin = s->retiredBufs[s->retireCursor % HH_RETIRE_FRAMES];
    if (bin != nil) [bin addObject:buf];
}

static void hh_fill_active_slices(const HordeSystemImpl *s,
                                  EnemyMeshSlice out[HORDE_ARCH_COUNT][HORDE_LOD_COUNT]) {
    for (uint32_t a = 0u; a < HORDE_ARCH_COUNT; ++a) {
        const EnemyMeshSlice *src = s->archSkinned[a]
            ? s->creaturePack.slices[a]
            : s->meshBank.slices[a];
        memcpy(out[a], src, sizeof(out[a]));
        if (s->forceLod >= 0 && s->forceLod <= 2) {
            const uint32_t fl = (uint32_t)s->forceLod;
            if (src[fl].indexCount > 0u) {
                for (uint32_t l = 0u; l < 3u; ++l) {
                    out[a][l] = src[fl];
                }
            }
        }
    }
}

static float hh_effective_lod_bias(const HordeSystemImpl *s, float requested) {
    if (s->forceLod >= 0 && s->forceLod <= 3) {
        /* Matches horde_render.metal's clamp(frame.lod_bias, 0.25f, 2.0f). */
        static const float kForceBias[4] = { 2.0f, 0.75f, 0.40f, 0.25f };
        return kForceBias[s->forceLod];
    }
    return (requested > 0.0f) ? requested : s->lodBias;
}

bool horde_hot_swap_pack(HordeSystem *h, const char *bcrPath, uint32_t dirtyArchMask) {
    HordeSystemImpl *s = hh_impl(h);
    if (s == nil || bcrPath == NULL || bcrPath[0] == '\0') return false;
    if (s->psoSkinShadow == nil || s->psoSkinOpaque == nil || s->psoSkinDying == nil) {
        return false;
    }

    @autoreleasepool {
        CreaturePack nextPack = {0};
        if (!creature_pack_load(s->device, bcrPath, &nextPack)) {
            return false;
        }

        const MTLResourceOptions sharedOpts =
            MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked;
        id<MTLBuffer> newSlicesBuf = hh_new_buf(
            s->device, hh_align256(sizeof(s->meshBank.slices)),
            sharedOpts, @"horde.mesh_slices");
        if (newSlicesBuf == nil) {
            return false;
        }

        /* Retain replaced GPU buffers for 4 frames (zero waitUntilCompleted). */
        hh_retire_buf(s, s->creaturePack.vb);
        hh_retire_buf(s, s->creaturePack.ib);
        hh_retire_buf(s, s->creaturePack.batBuf);
        hh_retire_buf(s, s->creaturePack.archMetaBuf);
        hh_retire_buf(s, s->meshSlicesBuf);

        s->creaturePack = nextPack;
        s->hasSkinned   = true;
        for (uint32_t a = 0u; a < HORDE_ARCH_COUNT; ++a) {
            s->archSkinned[a] = (s->creaturePack.archMeta[a].present != 0u);
        }
        EnemyMeshSlice activeSlices[HORDE_ARCH_COUNT][HORDE_LOD_COUNT];
        hh_fill_active_slices(s, activeSlices);
        memcpy(newSlicesBuf.contents, activeSlices, sizeof(activeSlices));
        s->meshSlicesBuf = newSlicesBuf;

        creature_pack_apply_arch_specs(s->creaturePack.archMeta, s->archSpecs);
        if (s->archSpecsBuf != nil) {
            memcpy(s->archSpecsBuf.contents, s->archSpecs, sizeof(s->archSpecs));
        }

        const uint32_t allMask = (1u << HORDE_ARCH_COUNT) - 1u;
        const uint32_t bakeMask = (dirtyArchMask != 0u) ? (dirtyArchMask & allMask) : allMask;
        hh_bake_impostors(s, s->hordeLib, bakeMask, false);
        return true;
    }
}

bool horde_hot_swap_bat(HordeSystem *h, uint32_t arch, const void *batHalf4Bytes,
                        size_t byteLen, uint32_t firstMat) {
    HordeSystemImpl *s = hh_impl(h);
    if (s == nil || batHalf4Bytes == NULL || byteLen == 0u || arch >= HORDE_ARCH_COUNT) {
        return false;
    }
    if (!s->hasSkinned || !s->archSkinned[arch] || s->creaturePack.batBuf == nil) {
        return false;
    }
    id<MTLBuffer> oldBat = s->creaturePack.batBuf;
    const size_t oldLen = (size_t)oldBat.length;
    if (oldBat.contents == NULL || (size_t)firstMat > oldLen / (size_t)BCR_BONE_MAT_BYTES) {
        return false;
    }
    const size_t dstOff = (size_t)firstMat * (size_t)BCR_BONE_MAT_BYTES;
    if (byteLen > oldLen - dstOff) {
        return false;
    }

    @autoreleasepool {
        const MTLResourceOptions sharedOpts =
            MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked;
        id<MTLBuffer> newBat = hh_new_buf(s->device, (NSUInteger)oldLen, sharedOpts, @"horde.bat_hotswap");
        if (newBat == nil || newBat.contents == NULL) {
            return false;
        }
        const uint8_t *src = (const uint8_t *)oldBat.contents;
        uint8_t *dst = (uint8_t *)newBat.contents;
        if (dstOff > 0u) {
            memcpy(dst, src, dstOff);
        }
        memcpy(dst + dstOff, batHalf4Bytes, byteLen);
        const size_t tailOff = dstOff + byteLen;
        if (tailOff < oldLen) {
            memcpy(dst + tailOff, src + tailOff, oldLen - tailOff);
        }
        hh_retire_buf(s, oldBat);
        s->creaturePack.batBuf = newBat;
        return true;
    }
}

void horde_set_force_lod(HordeSystem *h, int32_t lod) {
    HordeSystemImpl *s = hh_impl(h);
    if (s == nil) return;
    const int32_t clamped = (lod < 0) ? -1 : ((lod > 3) ? 3 : lod);
    if (clamped == s->forceLod) return;
    s->forceLod = clamped;

    @autoreleasepool {
        const MTLResourceOptions sharedOpts =
            MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked;
        id<MTLBuffer> newSlicesBuf = hh_new_buf(
            s->device, hh_align256(sizeof(s->meshBank.slices)),
            sharedOpts, @"horde.mesh_slices");
        if (newSlicesBuf == nil) return;
        EnemyMeshSlice activeSlices[HORDE_ARCH_COUNT][HORDE_LOD_COUNT];
        hh_fill_active_slices(s, activeSlices);
        memcpy(newSlicesBuf.contents, activeSlices, sizeof(activeSlices));
        hh_retire_buf(s, s->meshSlicesBuf);
        s->meshSlicesBuf = newSlicesBuf;
    }
}

void horde_update_terrain_sdf(HordeSystem *h, const float *rgba512) {
    HordeSystemImpl *s = hh_impl(h);
    if (s == nil || rgba512 == NULL || s->terrainSdfTex == nil) return;

    @autoreleasepool {
        const NSUInteger sdfTexels = (NSUInteger)HORDE_SDF_DIM * HORDE_SDF_DIM;
        const NSUInteger sdfBytes  = sdfTexels * 4u * sizeof(uint16_t);
        const MTLResourceOptions sharedOpts =
            MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked;
        id<MTLBuffer> stage = hh_new_buf(s->device, sdfBytes, sharedOpts, @"horde.sdf_stage");
        if (stage == nil || stage.contents == NULL) return;
        uint16_t *dst = (uint16_t *)stage.contents;
        const NSUInteger count = sdfTexels * 4u;
        for (NSUInteger i = 0u; i < count; ++i) {
            dst[i] = hh_f32_to_f16(rgba512[i]);
        }
        s->sdfStagingBuf = stage;
        s->sdfDirty = true;
    }
}

void horde_update_arch_specs(HordeSystem *h, const HordeArchSpec *specs, uint32_t count) {
    HordeSystemImpl *s = hh_impl(h);
    if (s == nil || specs == NULL || count == 0u) return;
    const uint32_t n = (count < HORDE_ARCH_COUNT) ? count : HORDE_ARCH_COUNT;
    memcpy(s->archSpecs, specs, (size_t)n * sizeof(HordeArchSpec));
    if (s->archSpecsBuf != nil) {
        memcpy(s->archSpecsBuf.contents, s->archSpecs, sizeof(s->archSpecs));
    }
}

void horde_get_arch_specs(const HordeSystem *h, HordeArchSpec *out, uint32_t maxCount) {
    HordeSystemImpl *s = hh_impl(h);
    if (s == nil || out == NULL || maxCount == 0u) return;
    const uint32_t n = (maxCount < HORDE_ARCH_COUNT) ? maxCount : HORDE_ARCH_COUNT;
    memcpy(out, s->archSpecs, (size_t)n * sizeof(HordeArchSpec));
}

/* -------------------------------------------------------------------------- */
/* P0 Compute Pass: Sim + HGrid + Arrow CCD + Cull + LOD4 + Contact AO        */
/* -------------------------------------------------------------------------- */

static NSUInteger hh_write_frame_slot(HordeSystemImpl *s, uint32_t idx, const HordeFrameGpu *frame, uint32_t activeCap) {
    NSUInteger off = (NSUInteger)idx * HORDE_FRAME_GPU_STRIDE;
    HordeFrameGpu *dst = (HordeFrameGpu *)((uint8_t *)s->frameRingBuf.contents + off);
    *dst = *frame;
    dst->active_cap = activeCap;
    dst->lod_bias = hh_effective_lod_bias(s, dst->lod_bias);
    if (dst->width == 0u)  dst->width  = s->width;
    if (dst->height == 0u) dst->height = s->height;
    if (dst->near_z <= 0.0f) dst->near_z = HORDE_NEAR_Z;
    if (dst->far_z  <= 0.0f) dst->far_z  = HORDE_FAR_Z;
    if (dst->shadow_half <= 0.0f) dst->shadow_half = HORDE_SHADOW_HALF_DEFAULT;
    s->frameWritten[idx] = true;
    return off;
}

void horde_encode_sim(
    HordeSystem *h,
    id<MTLCommandBuffer> cb,
    uint32_t slot,
    const HordeFrameGpu *frame,
    id<MTLFence> waitFence,
    id<MTLFence> updateFence
) {
    HordeSystemImpl *s = hh_impl(h);
    if (s == nil || cb == nil || frame == NULL) return;

    const uint32_t idx = slot % HORDE_RING_COUNT;
    const NSUInteger batchBase = (NSUInteger)idx * sizeof(HordeBatch);
    HordeBatch *batch = (HordeBatch *)((uint8_t *)s->batchRingBuf.contents + batchBase);

    /* Clamp batch counts defensively against ABI limits. */
    if (batch->header.delta_count  > HORDE_MAX_DELTAS)      batch->header.delta_count  = HORDE_MAX_DELTAS;
    if (batch->header.arrow_count  > HORDE_MAX_ARROW_SEGS)  batch->header.arrow_count  = HORDE_MAX_ARROW_SEGS;
    if (batch->header.blast_count  > HORDE_MAX_BLASTS)      batch->header.blast_count  = HORDE_MAX_BLASTS;
    if (batch->header.vortex_count > HORDE_MAX_VORTICES)    batch->header.vortex_count = HORDE_MAX_VORTICES;
    if (batch->header.attach_count > HORDE_MAX_ATTACHMENTS) batch->header.attach_count = HORDE_MAX_ATTACHMENTS;

    /* Advance 4-frame deferred buffer retirement ring (3 in-flight CBs safe). */
    s->retireCursor = (s->retireCursor + 1u) % HH_RETIRE_FRAMES;
    [s->retiredBufs[s->retireCursor] removeAllObjects];

    uint32_t activeCap = (batch->header.active_cap > 0u) ? batch->header.active_cap : frame->active_cap;
    const bool doClear       = (batch->header.flags & HORDE_BATCH_CLEAR_ALL)    != 0u;
    const bool doSeed        = (batch->header.flags & HORDE_BATCH_BULK_SEED)    != 0u;
    const bool doSpawnAllies = (batch->header.flags & HORDE_BATCH_SPAWN_ALLIES) != 0u;
    if (doSeed || doSpawnAllies) {
        uint32_t riftWant = (batch->header.bulk_seed_count > batch->header.target_count)
                          ? batch->header.bulk_seed_count
                          : batch->header.target_count;
        uint64_t totalWant = (uint64_t)riftWant + (uint64_t)batch->header.bulk_ally_count;
        if (totalWant > (uint64_t)s->maxCap) totalWant = (uint64_t)s->maxCap;
        if ((uint32_t)totalWant > activeCap) {
            activeCap = (uint32_t)totalWant;
        }
    }
    if (doClear && activeCap == 0u) {
        activeCap = s->maxCap;
    }
    if (activeCap > s->maxCap) activeCap = s->maxCap;
    s->lastActiveCap = activeCap;
    batch->header.active_cap = activeCap;
    batch->header.lod_bias = hh_effective_lod_bias(s, batch->header.lod_bias);

    /* Ensure LOD4 splat buffer matches frame dimensions. */
    const uint32_t fw = (frame->width  > 0u) ? frame->width  : s->width;
    const uint32_t fh = (frame->height > 0u) ? frame->height : s->height;
    if (fw != s->width || fh != s->height) {
        horde_resize(h, fw, fh);
    }

    const NSUInteger frameOff  = hh_write_frame_slot(s, idx, frame, activeCap);
    const NSUInteger rbBase    = (NSUInteger)idx * sizeof(HordeReadbackSlot);
    const NSUInteger rbHitsOff = rbBase + offsetof(HordeReadbackSlot, hits);

    const NSUInteger offHdr    = batchBase + offsetof(HordeBatch, header);
    const NSUInteger offDeltas = batchBase + offsetof(HordeBatch, deltas);
    const NSUInteger offArrows = batchBase + offsetof(HordeBatch, arrows);
    const NSUInteger offBlasts = batchBase + offsetof(HordeBatch, blasts);
    const NSUInteger offVtx    = batchBase + offsetof(HordeBatch, vortices);
    const NSUInteger offAttach = batchBase + offsetof(HordeBatch, attachments);

    const bool wantLod4 = (frame->flags & HORDE_FRAME_ENABLE_LOD4) != 0u;
    const bool wantAo   = (frame->flags & HORDE_FRAME_ENABLE_AO)   != 0u;
    const bool pauseSim = (batch->header.flags & HORDE_BATCH_PAUSE_SIM) != 0u;

    /* Optional staged flow-field / terrain-SDF blit before P0 compute. */
    bool didFlowBlit = false;
    const bool doSdfBlit = s->sdfDirty && (s->sdfStagingBuf != nil);
    if (s->flowDirty || doSdfBlit) {
        id<MTLBlitCommandEncoder> bl = [cb blitCommandEncoder];
        bl.label = @"horde.staged_upload";
        if (waitFence != nil) [bl waitForFence:waitFence];
        if (doSdfBlit && s->simFencePending) [bl waitForFence:s->simDoneFence];
        if (s->flowDirty) {
            const NSUInteger flowBytes = (NSUInteger)HORDE_FLOW_DIM * HORDE_FLOW_DIM * 2u;
            [bl copyFromBuffer:s->flowStagingBuf
                  sourceOffset:0
             sourceBytesPerRow:(NSUInteger)HORDE_FLOW_DIM * 2u
           sourceBytesPerImage:flowBytes
                    sourceSize:MTLSizeMake(HORDE_FLOW_DIM, HORDE_FLOW_DIM, 1)
                     toTexture:s->flowTex
              destinationSlice:0
              destinationLevel:0
             destinationOrigin:MTLOriginMake(0, 0, 0)];
            s->flowDirty = false;
        }
        if (doSdfBlit) {
            const NSUInteger sdfBytes = (NSUInteger)HORDE_SDF_DIM * HORDE_SDF_DIM * 4u * sizeof(uint16_t);
            [bl copyFromBuffer:s->sdfStagingBuf
                  sourceOffset:0
             sourceBytesPerRow:(NSUInteger)HORDE_SDF_DIM * 8u
           sourceBytesPerImage:sdfBytes
                    sourceSize:MTLSizeMake(HORDE_SDF_DIM, HORDE_SDF_DIM, 1)
                     toTexture:s->terrainSdfTex
              destinationSlice:0
              destinationLevel:0
             destinationOrigin:MTLOriginMake(0, 0, 0)];
            hh_retire_buf(s, s->sdfStagingBuf);
            s->sdfStagingBuf = nil;
            s->sdfDirty = false;
        }
        [bl updateFence:s->blitFence];
        [bl endEncoding];
        didFlowBlit = true;
    }

    id<MTLBuffer> blastIn  = s->blastQBuf[s->blastPing];
    id<MTLBuffer> blastOut = s->blastQBuf[s->blastPing ^ 1u];
    s->blastPing ^= 1u;

    id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
    ce.label = @"horde.P0_sim_cull";
    if (didFlowBlit) {
        [ce waitForFence:s->blitFence];
    } else if (waitFence != nil) {
        [ce waitForFence:waitFence];
    }
    if (s->renderFencePending) {
        [ce waitForFence:s->renderDoneFence];
        s->renderFencePending = false;
    }
    if (s->lod4FencePending) {
        [ce waitForFence:s->lod4DoneFence];
        s->lod4FencePending = false;
    }
    if (s->hizFencePending) {
        [ce waitForFence:s->hizDoneFence];
        s->hizFencePending = false;
    }

    /* 1. horde_prepare_frame (1 TG x 64) */
    [ce setComputePipelineState:s->psoPrepare];
    [ce setBuffer:s->batchRingBuf    offset:offHdr    atIndex:0];
    [ce setBuffer:s->batchRingBuf    offset:offBlasts atIndex:1];
    [ce setBuffer:blastIn            offset:0         atIndex:2];
    [ce setBuffer:blastOut           offset:0         atIndex:3];
    [ce setBuffer:s->activeBlastsBuf offset:0         atIndex:4];
    [ce setBuffer:s->deathCountBuf   offset:0         atIndex:5];
    [ce setBuffer:s->countersBuf     offset:0         atIndex:6];
    [ce setBuffer:s->readbackRingBuf offset:rbBase    atIndex:7];
    [ce setBuffer:s->bucketCountsBuf offset:0         atIndex:8];
    [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];

    /* 2. horde_clear_grid (independent of prepare_frame) */
    if (activeCap > 0u) {
        [ce setComputePipelineState:s->psoClearGrid];
        [ce setBuffer:s->cellCountsBuf offset:0 atIndex:0];
        [ce setBuffer:s->macroCellsBuf offset:0 atIndex:1];
        [ce dispatchThreadgroups:MTLSizeMake(hh_div_up(HGRID_TOTAL_CELLS, 256u), 1, 1)
           threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
    }

    /* 6b. horde_lod4_clear (independent of prepare_frame & clear_grid) */
    if (wantLod4) {
        uint32_t pixCount = fw * fh;
        [ce setComputePipelineState:s->psoLod4Clear];
        [ce setBuffer:s->lod4SplatBuf offset:0 atIndex:0];
        [ce setBytes:&pixCount length:sizeof(pixCount) atIndex:1];
        [ce dispatchThreadgroups:MTLSizeMake(hh_div_up(pixCount, 256u), 1, 1)
           threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
    }

    [ce memoryBarrierWithScope:MTLBarrierScopeBuffers];

    /* 3. horde_bulk_seed (only on CLEAR_ALL / BULK_SEED / SPAWN_ALLIES) */
    if ((doClear || doSeed || doSpawnAllies) && activeCap > 0u) {
        [ce setComputePipelineState:s->psoBulkSeed];
        [ce setBuffer:s->frameRingBuf offset:frameOff    atIndex:0];
        [ce setBuffer:s->batchRingBuf offset:offHdr      atIndex:1];
        [ce setBuffer:s->archSpecsBuf offset:0           atIndex:2];
        [ce setBuffer:s->cullBuf      offset:HH_OFF_CULL atIndex:3];
        [ce setBuffer:s->visBuf       offset:HH_OFF_VIS  atIndex:4];
        [ce setBuffer:s->velBuf       offset:HH_OFF_VEL  atIndex:5];
        [ce setBuffer:s->hpBuf        offset:HH_OFF_HP   atIndex:6];
        [ce setBuffer:s->genBuf       offset:HH_OFF_GEN  atIndex:7];
        [ce setTexture:s->terrainSdfTex atIndex:0];
        [ce setSamplerState:s->linearClampSmp atIndex:0];
        [ce dispatchThreadgroups:MTLSizeMake(hh_div_up(activeCap, 256u), 1, 1)
           threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
        [ce memoryBarrierWithScope:MTLBarrierScopeBuffers];
    }

    /* 4. horde_apply_deltas */
    if (batch->header.delta_count > 0u) {
        [ce setComputePipelineState:s->psoApplyDeltas];
        [ce setBuffer:s->frameRingBuf   offset:frameOff    atIndex:0];
        [ce setBuffer:s->batchRingBuf   offset:offHdr      atIndex:1];
        [ce setBuffer:s->batchRingBuf   offset:offDeltas   atIndex:2];
        [ce setBuffer:s->archSpecsBuf   offset:0           atIndex:3];
        [ce setBuffer:s->cullBuf        offset:HH_OFF_CULL atIndex:4];
        [ce setBuffer:s->visBuf         offset:HH_OFF_VIS  atIndex:5];
        [ce setBuffer:s->velBuf         offset:HH_OFF_VEL  atIndex:6];
        [ce setBuffer:s->hpBuf          offset:HH_OFF_HP   atIndex:7];
        [ce setBuffer:s->genBuf         offset:HH_OFF_GEN  atIndex:8];
        [ce setBuffer:s->deathEventsBuf offset:0           atIndex:9];
        [ce setBuffer:s->deathCountBuf  offset:0           atIndex:10];
        [ce setTexture:s->terrainSdfTex atIndex:0];
        [ce setSamplerState:s->linearClampSmp atIndex:0];
        [ce dispatchThreadgroups:MTLSizeMake(hh_div_up(batch->header.delta_count, 64u), 1, 1)
           threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
        [ce memoryBarrierWithScope:MTLBarrierScopeBuffers];
    }

    if (activeCap > 0u) {
        const uint32_t entTgs = hh_div_up(activeCap, 256u);

        /* 5..9. 4-tier HGrid build (2-level RTS: 145 x 1024 = 148,480) */
        if (!pauseSim || batch->header.arrow_count > 0u) {
            [ce setComputePipelineState:s->psoHgridCount];
            [ce setBuffer:s->frameRingBuf  offset:frameOff    atIndex:0];
            [ce setBuffer:s->archSpecsBuf  offset:0           atIndex:1];
            [ce setBuffer:s->cullBuf       offset:HH_OFF_CULL atIndex:2];
            [ce setBuffer:s->visBuf        offset:HH_OFF_VIS  atIndex:3];
            [ce setBuffer:s->entCellBuf    offset:0           atIndex:4];
            [ce setBuffer:s->cellCountsBuf offset:0           atIndex:5];
            [ce setBuffer:s->macroCellsBuf offset:0           atIndex:6];
            [ce dispatchThreadgroups:MTLSizeMake(entTgs, 1, 1)
               threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
            [ce memoryBarrierWithScope:MTLBarrierScopeBuffers];

            [ce setComputePipelineState:s->psoHgridScanBlocks];
            [ce setBuffer:s->cellCountsBuf offset:0 atIndex:0];
            [ce setBuffer:s->cellStartsBuf offset:0 atIndex:1];
            [ce setBuffer:s->blockSumsBuf  offset:0 atIndex:2];
            [ce dispatchThreadgroups:MTLSizeMake(HGRID_SCAN_BLOCKS, 1, 1)
               threadsPerThreadgroup:MTLSizeMake(HGRID_SCAN_TG_SIZE, 1, 1)];
            [ce memoryBarrierWithScope:MTLBarrierScopeBuffers];

            [ce setComputePipelineState:s->psoHgridScanSpine];
            [ce setBuffer:s->blockSumsBuf offset:0 atIndex:0];
            [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1)
               threadsPerThreadgroup:MTLSizeMake(HGRID_SCAN_TG_SIZE, 1, 1)];
            [ce memoryBarrierWithScope:MTLBarrierScopeBuffers];

            [ce setComputePipelineState:s->psoHgridScanAdd];
            [ce setBuffer:s->cellStartsBuf offset:0 atIndex:0];
            [ce setBuffer:s->blockSumsBuf  offset:0 atIndex:1];
            [ce setBuffer:s->cellCursorBuf offset:0 atIndex:2];
            [ce dispatchThreadgroups:MTLSizeMake(HGRID_SCAN_BLOCKS, 1, 1)
               threadsPerThreadgroup:MTLSizeMake(HGRID_SCAN_TG_SIZE, 1, 1)];
            [ce memoryBarrierWithScope:MTLBarrierScopeBuffers];

            [ce setComputePipelineState:s->psoHgridScatter];
            [ce setBuffer:s->frameRingBuf  offset:frameOff    atIndex:0];
            [ce setBuffer:s->cullBuf       offset:HH_OFF_CULL atIndex:1];
            [ce setBuffer:s->entCellBuf    offset:0           atIndex:2];
            [ce setBuffer:s->cellCursorBuf offset:0           atIndex:3];
            [ce setBuffer:s->sortedPosRBuf offset:0           atIndex:4];
            [ce setBuffer:s->sortedSlotBuf offset:0           atIndex:5];
            [ce dispatchThreadgroups:MTLSizeMake(entTgs, 1, 1)
               threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
            [ce memoryBarrierWithScope:MTLBarrierScopeBuffers];
        }

        /* 10. horde_step */
        if (!pauseSim) {
            [ce setComputePipelineState:s->psoStep];
            [ce setBuffer:s->frameRingBuf    offset:frameOff    atIndex:0];
            [ce setBuffer:s->batchRingBuf    offset:offHdr      atIndex:1];
            [ce setBuffer:s->archSpecsBuf    offset:0           atIndex:2];
            [ce setBuffer:s->batchRingBuf    offset:offVtx      atIndex:3];
            [ce setBuffer:s->activeBlastsBuf offset:0           atIndex:4];
            [ce setBuffer:blastOut           offset:0           atIndex:5];
            [ce setBuffer:s->cullBuf         offset:HH_OFF_CULL atIndex:6];
            [ce setBuffer:s->visBuf          offset:HH_OFF_VIS  atIndex:7];
            [ce setBuffer:s->velBuf          offset:HH_OFF_VEL  atIndex:8];
            [ce setBuffer:s->hpBuf           offset:HH_OFF_HP   atIndex:9];
            [ce setBuffer:s->genBuf          offset:HH_OFF_GEN  atIndex:10];
            [ce setBuffer:s->cellStartsBuf   offset:0           atIndex:11];
            [ce setBuffer:s->cellCountsBuf   offset:0           atIndex:12];
            [ce setBuffer:s->sortedPosRBuf   offset:0           atIndex:13];
            [ce setBuffer:s->sortedSlotBuf   offset:0           atIndex:14];
            [ce setBuffer:s->deathEventsBuf  offset:0           atIndex:15];
            [ce setBuffer:s->deathCountBuf   offset:0           atIndex:16];
            [ce setBuffer:s->readbackRingBuf offset:rbBase      atIndex:17];
            [ce setBuffer:s->countersBuf     offset:0           atIndex:18];
            [ce setTexture:s->terrainSdfTex atIndex:0];
            [ce setTexture:s->flowTex       atIndex:1];
            [ce setSamplerState:s->linearClampSmp atIndex:0];
            [ce dispatchThreadgroups:MTLSizeMake(entTgs, 1, 1)
               threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
            [ce memoryBarrierWithScope:MTLBarrierScopeBuffers];
        }

        /* 11. horde_arrow_ccd (1 SIMD32 TG per arrow segment) */
        if (batch->header.arrow_count > 0u) {
            [ce setComputePipelineState:s->psoArrowCcd];
            [ce setBuffer:s->frameRingBuf      offset:frameOff    atIndex:0];
            [ce setBuffer:s->batchRingBuf      offset:offHdr      atIndex:1];
            [ce setBuffer:s->batchRingBuf      offset:offArrows   atIndex:2];
            [ce setBuffer:s->archSpecsBuf      offset:0           atIndex:3];
            [ce setBuffer:s->meshBank.pivotBuf offset:0           atIndex:4];
            [ce setBuffer:s->cullBuf           offset:HH_OFF_CULL atIndex:5];
            [ce setBuffer:s->visBuf            offset:HH_OFF_VIS  atIndex:6];
            [ce setBuffer:s->velBuf            offset:HH_OFF_VEL  atIndex:7];
            [ce setBuffer:s->hpBuf             offset:HH_OFF_HP   atIndex:8];
            [ce setBuffer:s->genBuf            offset:HH_OFF_GEN  atIndex:9];
            [ce setBuffer:s->cellStartsBuf     offset:0           atIndex:10];
            [ce setBuffer:s->cellCountsBuf     offset:0           atIndex:11];
            [ce setBuffer:s->sortedPosRBuf     offset:0           atIndex:12];
            [ce setBuffer:s->sortedSlotBuf     offset:0           atIndex:13];
            [ce setBuffer:s->macroCellsBuf     offset:0           atIndex:14];
            [ce setBuffer:blastOut             offset:0           atIndex:15];
            [ce setBuffer:s->deathEventsBuf    offset:0           atIndex:16];
            [ce setBuffer:s->deathCountBuf     offset:0           atIndex:17];
            [ce setBuffer:s->readbackRingBuf   offset:rbHitsOff   atIndex:18];
            [ce setBuffer:s->readbackRingBuf   offset:rbBase      atIndex:19];
            [ce dispatchThreadgroups:MTLSizeMake(batch->header.arrow_count, 1, 1)
               threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
            [ce memoryBarrierWithScope:MTLBarrierScopeBuffers];
        }

        /* 12. Optional horde_magnetism */
        if (frame->magnet_on != 0u && s->psoMagnetism != nil) {
            [ce setComputePipelineState:s->psoMagnetism];
            [ce setBuffer:s->frameRingBuf    offset:frameOff    atIndex:0];
            [ce setBuffer:s->archSpecsBuf    offset:0           atIndex:1];
            [ce setBuffer:s->cullBuf         offset:HH_OFF_CULL atIndex:2];
            [ce setBuffer:s->visBuf          offset:HH_OFF_VIS  atIndex:3];
            [ce setBuffer:s->readbackRingBuf offset:rbBase      atIndex:4];
            [ce dispatchThreadgroups:MTLSizeMake(entTgs, 1, 1)
               threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
        }

        /* 13. Optional horde_resolve_attachments */
        if (batch->header.attach_count > 0u && s->psoResolveAttach != nil) {
            [ce setComputePipelineState:s->psoResolveAttach];
            [ce setBuffer:s->batchRingBuf      offset:offHdr      atIndex:0];
            [ce setBuffer:s->batchRingBuf      offset:offAttach   atIndex:1];
            [ce setBuffer:s->meshBank.pivotBuf offset:0           atIndex:2];
            [ce setBuffer:s->cullBuf           offset:HH_OFF_CULL atIndex:3];
            [ce setBuffer:s->visBuf            offset:HH_OFF_VIS  atIndex:4];
            [ce setBuffer:s->genBuf            offset:HH_OFF_GEN  atIndex:5];
            [ce setBuffer:s->resolvedArrowsBuf offset:0           atIndex:6];
            [ce dispatchThreadgroups:MTLSizeMake(hh_div_up(batch->header.attach_count, 64u), 1, 1)
               threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
        }

        /* 14. Optional horde_digest */
        if ((batch->header.flags & HORDE_BATCH_RUN_DIGEST) != 0u && s->psoDigest != nil) {
            [ce setComputePipelineState:s->psoDigest];
            [ce setBuffer:s->frameRingBuf offset:frameOff    atIndex:0];
            [ce setBuffer:s->cullBuf      offset:HH_OFF_CULL atIndex:1];
            [ce setBuffer:s->hpBuf        offset:HH_OFF_HP   atIndex:2];
            [ce setBuffer:s->countersBuf  offset:0           atIndex:3];
            [ce dispatchThreadgroups:MTLSizeMake(entTgs, 1, 1)
               threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
        }

        /* B1. horde_cull_classify (reads cull/vis, writes packed_bucket/bucket_counts/lod4_splat) */
        [ce setComputePipelineState:s->psoCullClassify];
        [ce setBuffer:s->frameRingBuf    offset:frameOff    atIndex:0];
        [ce setBuffer:s->archSpecsBuf    offset:0           atIndex:1];
        [ce setBuffer:s->cullBuf         offset:HH_OFF_CULL atIndex:2];
        [ce setBuffer:s->visBuf          offset:HH_OFF_VIS  atIndex:3];
        [ce setBuffer:s->packedBucketBuf offset:0           atIndex:4];
        [ce setBuffer:s->bucketCountsBuf offset:0           atIndex:5];
        [ce setBuffer:s->lod4SplatBuf    offset:0           atIndex:6];
        [ce setBuffer:s->countersBuf     offset:0           atIndex:7];
        [ce setTexture:s->hizTex atIndex:0];
        [ce dispatchThreadgroups:MTLSizeMake(entTgs, 1, 1)
           threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];

        /* B4. horde_ao_splat (independent of cull_classify) */
        if (wantAo) {
            [ce setComputePipelineState:s->psoAoSplat];
            [ce setBuffer:s->frameRingBuf offset:frameOff    atIndex:0];
            [ce setBuffer:s->cullBuf      offset:HH_OFF_CULL atIndex:1];
            [ce setBuffer:s->visBuf       offset:HH_OFF_VIS  atIndex:2];
            [ce setBuffer:s->aoAccumBuf   offset:0           atIndex:3];
            [ce dispatchThreadgroups:MTLSizeMake(entTgs, 1, 1)
               threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
        }

        [ce memoryBarrierWithScope:MTLBarrierScopeBuffers];
    }

    /* B2. horde_cull_scan (always runs so draw_args[0..39] are zeroed when activeCap == 0) */
    [ce setComputePipelineState:s->psoCullScan];
    [ce setBuffer:s->bucketCountsBuf offset:0 atIndex:0];
    [ce setBuffer:s->bucketMetaBuf   offset:0 atIndex:1];
    [ce setBuffer:s->meshSlicesBuf   offset:0 atIndex:2];
    [ce setBuffer:s->drawArgsBuf     offset:0 atIndex:3];
    [ce setBuffer:s->bucketCursorBuf offset:0 atIndex:4];
    [ce setBuffer:s->bucketEndsBuf   offset:0 atIndex:5];
    [ce setBuffer:s->countersBuf     offset:0 atIndex:6];
    [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];

    /* B5. horde_ao_resolve (clears ao_accum after reading) */
    if (wantAo) {
        [ce setComputePipelineState:s->psoAoResolve];
        [ce setBuffer:s->aoAccumBuf offset:0 atIndex:0];
        [ce setTexture:s->contactAoTex atIndex:0];
        [ce dispatchThreadgroups:MTLSizeMake(HORDE_AO_DIM / 16u, HORDE_AO_DIM / 16u, 1)
           threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
    }

    if (activeCap > 0u) {
        [ce memoryBarrierWithScope:MTLBarrierScopeBuffers];

        /* B3. horde_cull_scatter */
        [ce setComputePipelineState:s->psoCullScatter];
        [ce setBuffer:s->frameRingBuf    offset:frameOff   atIndex:0];
        [ce setBuffer:s->packedBucketBuf offset:0          atIndex:1];
        [ce setBuffer:s->visBuf          offset:HH_OFF_VIS atIndex:2];
        [ce setBuffer:s->bucketCursorBuf offset:0          atIndex:3];
        [ce setBuffer:s->bucketEndsBuf   offset:0          atIndex:4];
        [ce setBuffer:s->drawRefsBuf     offset:0          atIndex:5];
        [ce dispatchThreadgroups:MTLSizeMake(hh_div_up(activeCap, 256u), 1, 1)
           threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
    }

    [ce memoryBarrierWithScope:(MTLBarrierScopeBuffers | MTLBarrierScopeTextures)];
    [ce updateFence:s->simDoneFence];
    s->simFencePending = true;
    if (updateFence != nil) {
        [ce updateFence:updateFence];
    }
    [ce endEncoding];
}

/* -------------------------------------------------------------------------- */
/* P1 Shadow, P2 Main Opaque/Impostor/Dying, LOD4 Post & Hi-Z                 */
/* -------------------------------------------------------------------------- */

static void hh_bind_common_vs(HordeSystemImpl *s, id<MTLRenderCommandEncoder> enc, NSUInteger frameOff) {
    [enc setVertexBuffer:s->frameRingBuf      offset:frameOff    atIndex:0];
    [enc setVertexBuffer:s->meshBank.vb       offset:0           atIndex:1];
    [enc setVertexBuffer:s->meshBank.pivotBuf offset:0           atIndex:2];
    [enc setVertexBuffer:s->cullBuf           offset:HH_OFF_CULL atIndex:3];
    [enc setVertexBuffer:s->visBuf            offset:HH_OFF_VIS  atIndex:4];
    [enc setVertexBuffer:s->drawRefsBuf       offset:0           atIndex:5];
}

void horde_encode_shadow(
    HordeSystem *h,
    id<MTLRenderCommandEncoder> enc,
    uint32_t slot,
    const HordeFrameGpu *frame
) {
    HordeSystemImpl *s = hh_impl(h);
    if (s == nil || enc == nil || s->psoShadow == nil) return;
    if (frame != NULL && (frame->flags & HORDE_FRAME_ENABLE_SHADOW) == 0u) return;

    const uint32_t idx = slot % HORDE_RING_COUNT;
    NSUInteger frameOff = (NSUInteger)idx * HORDE_FRAME_GPU_STRIDE;
    if (!s->frameWritten[idx] && frame != NULL) {
        uint32_t cap = (frame->active_cap > s->maxCap) ? s->maxCap : frame->active_cap;
        frameOff = hh_write_frame_slot(s, idx, frame, cap);
    }

    if (s->simFencePending) {
        [enc waitForFence:s->simDoneFence beforeStages:MTLRenderStageVertex];
    }

    [enc setDepthStencilState:s->dsShadow];
    [enc setDepthClipMode:MTLDepthClipModeClamp];
    [enc setFrontFacingWinding:MTLWindingCounterClockwise];
    hh_bind_common_vs(s, enc, frameOff);
    if (s->hasSkinned) {
        [enc setVertexBuffer:s->creaturePack.batBuf      offset:0 atIndex:HH_BAT_BUF_MATS];
        [enc setVertexBuffer:s->creaturePack.archMetaBuf offset:0 atIndex:HH_BAT_BUF_ARCH_META];
    }

    int boundSkin = -1;
    for (uint32_t a = 0u; a < HORDE_ARCH_COUNT; ++a) {
        const bool isSkin = s->archSkinned[a];
        if ((int)isSkin != boundSkin) {
            [enc setRenderPipelineState:isSkin ? s->psoSkinShadow : s->psoShadow];
            [enc setVertexBuffer:isSkin ? s->creaturePack.vb : s->meshBank.vb offset:0 atIndex:1];
            boundSkin = (int)isSkin;
        }
        id<MTLBuffer> ib = isSkin ? s->creaturePack.ib : s->meshBank.ib;
        for (uint32_t sl = 0u; sl < HORDE_SHADOW_LOD_COUNT; ++sl) {
            uint32_t b = HH_SHADOW_BUCKET_OFF + a * HORDE_SHADOW_LOD_COUNT + sl;
            /* S-LOD2 sun-facing quads are double-sided; 3D meshes cull backfaces. */
            const bool isQuad = (sl == 2u) && (isSkin || a != HORDE_ARCH_SKITTERER);
            [enc setCullMode:isQuad ? MTLCullModeNone : MTLCullModeBack];
            HHDrawPush push = { b, a, sl, 0u };
            [enc setVertexBytes:&push length:sizeof(push) atIndex:6];
            [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                             indexType:MTLIndexTypeUInt16
                           indexBuffer:ib
                     indexBufferOffset:0
                        indirectBuffer:s->drawArgsBuf
                  indirectBufferOffset:(NSUInteger)b * HH_DRAW_ARGS_BYTES];
        }
    }
}

void horde_encode_opaque(
    HordeSystem *h,
    id<MTLRenderCommandEncoder> enc,
    uint32_t slot,
    const HordeFrameGpu *frame,
    id<MTLTexture> shadowTex
) {
    HordeSystemImpl *s = hh_impl(h);
    if (s == nil || enc == nil || s->psoOpaque == nil) return;

    const uint32_t idx = slot % HORDE_RING_COUNT;
    NSUInteger frameOff = (NSUInteger)idx * HORDE_FRAME_GPU_STRIDE;
    if (!s->frameWritten[idx] && frame != NULL) {
        uint32_t cap = (frame->active_cap > s->maxCap) ? s->maxCap : frame->active_cap;
        frameOff = hh_write_frame_slot(s, idx, frame, cap);
    }

    if (s->simFencePending) {
        [enc waitForFence:s->simDoneFence beforeStages:(MTLRenderStageVertex | MTLRenderStageFragment)];
    }

    uint32_t packedLights = 0u;
    id<MTLBuffer> lBuf = s->dummyBuf;
    NSUInteger    lOff = 0u;
    id<MTLBuffer> cBuf = s->dummyBuf;
    if (s->extLightBuf != nil && s->extLightCount > 0u) {
        lBuf = s->extLightBuf;
        lOff = s->extLightOffset;
        packedLights = s->extLightCount & HH_LIGHT_COUNT_MASK;
        if (s->extClusterBuf != nil) {
            cBuf = s->extClusterBuf;
            packedLights |= HH_LIGHT_HAS_CLUSTERS_BIT;
        }
    }

    id<MTLTexture> shTex = (shadowTex != nil) ? shadowTex : s->dummyShadowTex;

    [enc setDepthStencilState:s->dsOpaque];
    [enc setDepthClipMode:MTLDepthClipModeClip];
    [enc setFrontFacingWinding:MTLWindingCounterClockwise];
    [enc setCullMode:MTLCullModeBack];
    hh_bind_common_vs(s, enc, frameOff);

    if (s->hasSkinned) {
        [enc setVertexBuffer:s->creaturePack.batBuf      offset:0 atIndex:HH_BAT_BUF_MATS];
        [enc setVertexBuffer:s->creaturePack.archMetaBuf offset:0 atIndex:HH_BAT_BUF_ARCH_META];
    }

    /* 1. Strictly HSR-preserving OPAQUE 3D buckets (LOD0..2 + legacy Skitterer LOD3). */
    [enc setFragmentBuffer:s->frameRingBuf offset:frameOff atIndex:0];
    [enc setFragmentBuffer:lBuf            offset:lOff     atIndex:2];
    [enc setFragmentBuffer:cBuf            offset:0        atIndex:3];
    [enc setFragmentTexture:shTex           atIndex:0];
    [enc setFragmentTexture:s->contactAoTex atIndex:1];
    [enc setFragmentSamplerState:s->shadowCmpSmp   atIndex:0];
    [enc setFragmentSamplerState:s->linearClampSmp atIndex:1];

    int boundSkin = -1;
    for (uint32_t a = 0u; a < HORDE_ARCH_COUNT; ++a) {
        const bool isSkin = s->archSkinned[a];
        if ((int)isSkin != boundSkin) {
            [enc setRenderPipelineState:isSkin ? s->psoSkinOpaque : s->psoOpaque];
            [enc setVertexBuffer:isSkin ? s->creaturePack.vb : s->meshBank.vb offset:0 atIndex:1];
            boundSkin = (int)isSkin;
        }
        id<MTLBuffer> ib = isSkin ? s->creaturePack.ib : s->meshBank.ib;
        uint32_t maxLod = (a == HORDE_ARCH_SKITTERER && !isSkin) ? HORDE_LOD_COUNT : 3u;
        for (uint32_t l = 0u; l < maxLod; ++l) {
            uint32_t b = HH_OPAQUE_BUCKET_OFF + a * HORDE_LOD_COUNT + l;
            HHDrawPush push = { b, a, l, packedLights };
            [enc setVertexBytes:&push   length:sizeof(push) atIndex:6];
            [enc setFragmentBytes:&push length:sizeof(push) atIndex:1];
            [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                             indexType:MTLIndexTypeUInt16
                           indexBuffer:ib
                     indexBufferOffset:0
                        indirectBuffer:s->drawArgsBuf
                  indirectBufferOffset:(NSUInteger)b * HH_DRAW_ARGS_BYTES];
        }
    }

    /* 2. LOD3 8x8 hemi-octahedral impostors (all skinned 0..4, legacy 1..4; AFTER opaque). */
    if (s->impostorsBaked && (s->psoImpostor != nil || s->psoSkinImpostor != nil)) {
        [enc setCullMode:MTLCullModeNone];
        [enc setFragmentBuffer:s->frameRingBuf offset:frameOff atIndex:0];
        [enc setFragmentTexture:s->impAlbedoTex atIndex:0];
        [enc setFragmentTexture:s->impNormalTex atIndex:1];
        [enc setFragmentSamplerState:s->linearClampSmp atIndex:0];

        int boundImpSkin = -1;
        for (uint32_t a = 0u; a < HORDE_ARCH_COUNT; ++a) {
            const bool isSkin = s->archSkinned[a];
            if (!isSkin && a == HORDE_ARCH_SKITTERER) continue;
            id<MTLRenderPipelineState> impPso = isSkin ? s->psoSkinImpostor : s->psoImpostor;
            if (impPso == nil) continue;
            if ((int)isSkin != boundImpSkin) {
                [enc setRenderPipelineState:impPso];
                if (isSkin) {
                    [enc setVertexBuffer:s->creaturePack.vb          offset:0 atIndex:1];
                    [enc setVertexBuffer:s->creaturePack.archMetaBuf offset:0 atIndex:HH_BAT_BUF_ARCH_META];
                } else {
                    [enc setVertexBuffer:s->meshBank.vb  offset:0 atIndex:1];
                    [enc setVertexBuffer:s->archSpecsBuf offset:0 atIndex:7];
                }
                boundImpSkin = (int)isSkin;
            }
            id<MTLBuffer> ib = isSkin ? s->creaturePack.ib : s->meshBank.ib;
            uint32_t b = HH_OPAQUE_BUCKET_OFF + a * HORDE_LOD_COUNT + 3u;
            HHDrawPush push = { b, a, 3u, 0u };
            [enc setVertexBytes:&push   length:sizeof(push) atIndex:6];
            [enc setFragmentBytes:&push length:sizeof(push) atIndex:1];
            [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                             indexType:MTLIndexTypeUInt16
                           indexBuffer:ib
                     indexBufferOffset:0
                        indirectBuffer:s->drawArgsBuf
                  indirectBufferOffset:(NSUInteger)b * HH_DRAW_ARGS_BYTES];
        }
    }

    /* 3. DYING ember-dissolve buckets (<= 512 total, AFTER opaque). */
    if (s->psoDying != nil || s->psoSkinDying != nil) {
        [enc setCullMode:MTLCullModeBack];
        if (s->hasSkinned) {
            [enc setVertexBuffer:s->creaturePack.batBuf      offset:0 atIndex:HH_BAT_BUF_MATS];
            [enc setVertexBuffer:s->creaturePack.archMetaBuf offset:0 atIndex:HH_BAT_BUF_ARCH_META];
        }
        [enc setFragmentBuffer:s->frameRingBuf offset:frameOff atIndex:0];
        [enc setFragmentBuffer:lBuf            offset:lOff     atIndex:2];
        [enc setFragmentBuffer:cBuf            offset:0        atIndex:3];
        [enc setFragmentTexture:shTex           atIndex:0];
        [enc setFragmentTexture:s->contactAoTex atIndex:1];
        [enc setFragmentSamplerState:s->shadowCmpSmp   atIndex:0];
        [enc setFragmentSamplerState:s->linearClampSmp atIndex:1];

        int boundDySkin = -1;
        for (uint32_t a = 0u; a < HORDE_ARCH_COUNT; ++a) {
            const bool isSkin = s->archSkinned[a];
            id<MTLRenderPipelineState> dyPso = isSkin ? s->psoSkinDying : s->psoDying;
            if (dyPso == nil) continue;
            if ((int)isSkin != boundDySkin) {
                [enc setRenderPipelineState:dyPso];
                [enc setVertexBuffer:isSkin ? s->creaturePack.vb : s->meshBank.vb offset:0 atIndex:1];
                boundDySkin = (int)isSkin;
            }
            id<MTLBuffer> ib = isSkin ? s->creaturePack.ib : s->meshBank.ib;
            uint32_t b = HH_DYING_BUCKET_OFF + a;
            HHDrawPush push = { b, a, 1u, packedLights };
            [enc setVertexBytes:&push   length:sizeof(push) atIndex:6];
            [enc setFragmentBytes:&push length:sizeof(push) atIndex:1];
            [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                             indexType:MTLIndexTypeUInt16
                           indexBuffer:ib
                     indexBufferOffset:0
                        indirectBuffer:s->drawArgsBuf
                  indirectBufferOffset:(NSUInteger)b * HH_DRAW_ARGS_BYTES];
        }
    }

    [enc updateFence:s->renderDoneFence afterStages:MTLRenderStageFragment];
    s->renderFencePending = true;
}

void horde_encode_lod4_post(
    HordeSystem *h,
    id<MTLRenderCommandEncoder> enc,
    uint32_t slot,
    const HordeFrameGpu *frame,
    id<MTLTexture> resolvedDepthTex
) {
    HordeSystemImpl *s = hh_impl(h);
    if (s == nil || enc == nil || s->psoLod4 == nil || resolvedDepthTex == nil) return;
    if (frame != NULL && (frame->flags & HORDE_FRAME_ENABLE_LOD4) == 0u) return;

    const uint32_t idx = slot % HORDE_RING_COUNT;
    NSUInteger frameOff = (NSUInteger)idx * HORDE_FRAME_GPU_STRIDE;
    if (!s->frameWritten[idx] && frame != NULL) {
        uint32_t cap = (frame->active_cap > s->maxCap) ? s->maxCap : frame->active_cap;
        frameOff = hh_write_frame_slot(s, idx, frame, cap);
    }

    if (s->simFencePending) {
        [enc waitForFence:s->simDoneFence beforeStages:MTLRenderStageFragment];
    }

    [enc setRenderPipelineState:s->psoLod4];
    [enc setDepthStencilState:s->dsLod4];
    [enc setCullMode:MTLCullModeNone];
    [enc setFragmentBuffer:s->frameRingBuf offset:frameOff atIndex:0];
    [enc setFragmentBuffer:s->lod4SplatBuf offset:0        atIndex:1];
    [enc setFragmentTexture:resolvedDepthTex atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [enc updateFence:s->lod4DoneFence afterStages:MTLRenderStageFragment];
    s->lod4FencePending = true;
}

void horde_encode_hiz(
    HordeSystem *h,
    id<MTLCommandBuffer> cb,
    id<MTLTexture> resolvedDepthTex
) {
    HordeSystemImpl *s = hh_impl(h);
    if (s == nil || cb == nil || resolvedDepthTex == nil || s->psoHizBuild == nil) return;

    id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
    ce.label = @"horde.hiz_build";
    [ce setComputePipelineState:s->psoHizBuild];
    [ce setTexture:resolvedDepthTex atIndex:0];
    [ce setTexture:s->hizTex        atIndex:1];
    [ce dispatchThreadgroups:MTLSizeMake(HORDE_HIZ_W / 16u, HORDE_HIZ_H / 16u, 1)
       threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
    [ce memoryBarrierWithScope:MTLBarrierScopeTextures];
    [ce updateFence:s->hizDoneFence];
    s->hizFencePending = true;
    [ce endEncoding];
}

/* -------------------------------------------------------------------------- */
/* Outputs & External Light Binding                                           */
/* -------------------------------------------------------------------------- */

void horde_get_debug_buffers(const HordeSystem *h, HordeDebugBuffers *out) {
    if (out == NULL) return;
    memset(out, 0, sizeof(*out));
    HordeSystemImpl *s = hh_impl(h);
    if (s == nil) return;
    out->cullBuf     = s->cullBuf;
    out->visBuf      = s->visBuf;
    out->velBuf      = s->velBuf;
    out->hpBuf       = s->hpBuf;
    out->genBuf      = s->genBuf;
    out->archSpecBuf = s->archSpecsBuf;
    out->vb          = s->hasSkinned ? s->creaturePack.vb : s->meshBank.vb;
    out->ib          = s->hasSkinned ? s->creaturePack.ib : s->meshBank.ib;
    out->batBuf      = s->hasSkinned ? s->creaturePack.batBuf : nil;
    out->archMetaBuf = s->hasSkinned ? s->creaturePack.archMetaBuf : nil;
    out->maxCap      = s->maxCap;
    out->activeCap   = s->lastActiveCap;
    out->isSkinned   = s->hasSkinned ? 1u : 0u;
    out->archCount   = HORDE_ARCH_COUNT;
}

void horde_get_outputs(const HordeSystem *h, uint32_t slot, HordeOutputs *out) {
    if (out == NULL) return;
    HordeSystemImpl *s = hh_impl(h);
    if (s == nil) {
        out->deathEventsBuf    = nil;
        out->deathCountBuf     = nil;
        out->contactAoTex      = nil;
        out->readbackBuf       = nil;
        out->readbackOffset    = 0u;
        out->lod4SplatBuf      = nil;
        out->resolvedArrowsBuf = nil;
        return;
    }
    uint32_t idx = slot % HORDE_RING_COUNT;
    out->deathEventsBuf    = s->deathEventsBuf;
    out->deathCountBuf     = s->deathCountBuf;
    out->contactAoTex      = s->contactAoTex;
    out->readbackBuf       = s->readbackRingBuf;
    out->readbackOffset    = (NSUInteger)idx * sizeof(HordeReadbackSlot);
    out->lod4SplatBuf      = s->lod4SplatBuf;
    out->resolvedArrowsBuf = s->resolvedArrowsBuf;
}

void horde_set_light_source(
    HordeSystem *h,
    id<MTLBuffer> clusterBuf,
    id<MTLBuffer> lightBuf,
    NSUInteger lightOffset,
    uint32_t lightCount
) {
    HordeSystemImpl *s = hh_impl(h);
    if (s == nil) return;
    if (lightBuf == nil || lightCount == 0u) {
        s->extClusterBuf  = nil;
        s->extLightBuf    = nil;
        s->extLightOffset = 0u;
        s->extLightCount  = 0u;
        return;
    }
    s->extClusterBuf  = clusterBuf;
    s->extLightBuf    = lightBuf;
    s->extLightOffset = lightOffset;
    s->extLightCount  = lightCount;
}
