#if !__has_feature(objc_arc)
#error "bow_mac/mac/vfx_mac.m requires ARC: compile with -fobjc-arc"
#endif

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <math.h>
#include <os/lock.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "vfx_mac.h"
#include "orrery_mesh.h"

/* ============================================================================
 * 1. C23 Mirrors of MSL-Only Constants & Push Structs (vfx_common.h)
 * ============================================================================ */

enum : uint32_t {
    VFX_FC_SPLAT_1XU32 = 1u,

    VFX_CTRL_COUNT     = 8u,
    VFX_CTRL_BYTES     = 128u,
    VFX_QUOTA_BYTES    = 128u,
    VFX_SPLAT16_BYTES  = 16u,
    VFX_SPARK32_BYTES  = 32u,
    VFX_PUFF48_BYTES   = 48u,
    VFX_MESHPART_BYTES = 48u,
    VFX_MESHDRAW_BYTES = 32u,
    VFX_RIBHDR_BYTES   = 64u,
    VFX_RIBNODE_BYTES  = 32u,
    VFX_BOLTDESC_BYTES = 64u,
    VFX_BOLTSEG_BYTES  = 32u,
    VFX_GPUEVT_BYTES   = 32u,
    VFX_QUADREF_BYTES  = 8u,
    VFX_QUADCNT_BYTES  = 32u,
    VFX_DEATHPLN_BYTES = 32u,
    VFX_EMITPLN_BYTES  = 64u,

    VFX_RADIX_BINS     = 16u,
    VFX_RADIX_TG_SIZE  = 256u,
    VFX_RADIX_MAX_TGS  = 64u,
    VFX_BITONIC_MAX    = 4096u,

    VFX_FRAME_STRIDE   = 512u, /* sizeof(VfxFrameGpu) == 512, 256 B aligned */
    VFX_CULL_STRIDE    = 256u, /* >= sizeof(VfxCullUniforms) (80 B), 256 B aligned */
    VFX_STATS_STRIDE   = 64u,  /* sizeof(VfxStats) == 64 (vfx_common.h: slot * 64) */
};

/* Exact VfxIndirectTable byte offsets (vfx_common.h lines 366-379). */
enum : uint32_t {
    VFX_IND_A2_DRAW          = 0u,
    VFX_IND_A3_DRAW          = 16u,
    VFX_IND_A5_RIBBON_DRAW   = 32u,
    VFX_IND_A5_BOLT_DRAW     = 48u,
    VFX_IND_A4_DRAW          = 64u,  /* 8 * 20 B */
    VFX_IND_A4_SHADOW        = 224u, /* 4 * 20 B */
    VFX_IND_A4_DRAW_STRIDE   = 20u,
    VFX_IND_DISP_EMIT_P0     = 352u,
    VFX_IND_DISP_DEATH       = 368u,
    VFX_IND_DISP_EMIT_A1_CPU = 384u,
    VFX_IND_DISP_EMIT_A1_GPU = 400u,
    VFX_IND_DISP_SIM_A2      = 416u,
    VFX_IND_DISP_SIM_A3      = 432u,
    VFX_IND_TABLE_BYTES      = 448u,
};

/* Canonical buffer binding indices (all <= 24, exact match with vfx_common.h §3). */
enum : uint32_t {
    VFX_B_FRAME        = 0u,
    VFX_B_BATCH        = 1u,
    VFX_B_EFFECTS      = 2u,
    VFX_B_CTRLS        = 3u,
    VFX_B_CULL         = 4u,
    VFX_B_INDIRECT     = 5u,
    VFX_B_EMIT_PLAN    = 6u,
    VFX_B_EVENTS       = 7u,
    VFX_B_EVT_QUOTAS   = 8u,
    VFX_B_EVT_PREFIX   = 9u,
    VFX_B_A1           = 10u,
    VFX_B_A2_IN        = 11u,
    VFX_B_A2_OUT       = 12u,
    VFX_B_A3           = 13u,
    VFX_B_A3_DEAD      = 14u,
    VFX_B_A3_ALIVE_IN  = 15u,
    VFX_B_A3_ALIVE_OUT = 16u,
    VFX_B_A3_KEYS_A    = 17u,
    VFX_B_A3_KEYS_B    = 18u,
    VFX_B_A4           = 19u,
    VFX_B_A4_VIS       = 20u,
    VFX_B_A4_SHADOW    = 21u,
    VFX_B_STATS        = 22u,
    VFX_B_PARAMS       = 23u,
    VFX_B_AUX          = 24u,

    /* Aliased subsystem slots */
    VFX_B_A5_HDRS      = 11u,
    VFX_B_A5_NODES     = 12u,
    VFX_B_A5_SEGREFS   = 13u,
    VFX_B_A5_BOLTS     = 14u,
    VFX_B_A5_BOLTSEGS  = 15u,

    VFX_B_DEATH_EVTS   = 13u,
    VFX_B_DEATH_CNT    = 14u,
    VFX_B_DEATH_PLAN   = 15u,
    VFX_B_DEATH_PFX    = 16u,

    VFX_B_SPLAT        = 11u,
    VFX_B_HOT_PREV     = 12u,
    VFX_B_HOT_CURR     = 13u,
    VFX_B_HOT_NEXT     = 14u,
    VFX_B_QUAD_REFS    = 15u,
    VFX_B_QUAD_CNTS    = 16u,

    VFX_B_CLUSTERS     = 11u,
    VFX_B_RIPPLE_IMP   = 12u,
    VFX_B_RADIX_HIST   = 19u,
    VFX_B_MESH_VB      = 6u,
    VFX_B_A4_SLICES    = 24u,
};

/* Canonical texture binding indices (vfx_common.h §3). */
enum : uint32_t {
    VFX_T_HEIGHT      = 0u,
    VFX_T_BIOME       = 1u,
    VFX_T_CURL3D      = 2u,
    VFX_T_DEPTH       = 3u,
    VFX_T_HALF_LIN_Z  = 4u,
    VFX_T_HALF_SSDC_Z = 5u,
    VFX_T_SHADOW      = 6u,
    VFX_T_SIXWAY_POS  = 7u,
    VFX_T_SIXWAY_NEG  = 8u,
    VFX_T_DETAIL      = 9u,
    VFX_T_HAZE        = 10u,
    VFX_T_RAMP        = 11u,
    VFX_T_HALF_FX     = 12u,
    VFX_T_RIPPLE_IN   = 13u,
    VFX_T_RIPPLE_OUT  = 14u,
    VFX_T_SRC         = 0u,
    VFX_T_DST0        = 1u,
    VFX_T_DST1        = 2u,
};

/* Canonical sampler binding indices (vfx_common.h §3). */
enum : uint32_t {
    VFX_S_LINEAR_CLAMP  = 0u,
    VFX_S_LINEAR_REPEAT = 1u,
    VFX_S_POINT_CLAMP   = 2u,
    VFX_S_SHADOW_CMP    = 3u,
    VFX_S_COUNT         = 4u,
};

typedef struct { /* 80 B, exact match with CullUniforms */
    float    frustum[4];
    float    depth_proj[4];
    float    lod_px[4];
    float    fade_gov[4];
    uint32_t caps[4];
} VfxCullUniforms;

typedef struct { /* 16 B */
    uint32_t slice, arch, frame, seed;
} VfxBakeParams;

typedef struct { /* 16 B */
    uint32_t count, shift, num_groups, pad0;
} VfxSortParams;

typedef struct { /* 16 B */
    uint32_t part_id, flags;
    float    scale, pad0;
} VfxOrreryDrawParams;

typedef struct { /* 16 B */
    uint32_t bucket, arch, lod, is_shadow;
} VfxA4DrawParams;

typedef struct { /* 32 B */
    float    inv_w, inv_h;
    float    threshold, knee;
    float    clamp_max, weight;
    uint32_t mip, flags;
} VfxBloomParams;

_Static_assert(sizeof(VfxCullUniforms)     == 80, "VfxCullUniforms size");
_Static_assert(sizeof(VfxBakeParams)       == 16, "VfxBakeParams size");
_Static_assert(sizeof(VfxSortParams)       == 16, "VfxSortParams size");
_Static_assert(sizeof(VfxOrreryDrawParams) == 16, "VfxOrreryDrawParams size");
_Static_assert(sizeof(VfxA4DrawParams)     == 16, "VfxA4DrawParams size");
_Static_assert(sizeof(VfxBloomParams)      == 32, "VfxBloomParams size");
_Static_assert(sizeof(VfxFrameGpu)         <= VFX_FRAME_STRIDE, "VfxFrameGpu stride");
_Static_assert(sizeof(VfxCullUniforms)     <= VFX_CULL_STRIDE,  "VfxCullUniforms stride");
_Static_assert(sizeof(VfxStats)            == VFX_STATS_STRIDE, "VfxStats stride");

static const MTLResourceOptions kPrivUntracked =
    MTLResourceStorageModePrivate | MTLResourceHazardTrackingModeUntracked;

static const float kOrreryVeilRadius = 9.5f;
static const float kOrreryGodrayRadius = 26.0f;

static inline float vfx_lerpf(float a, float b, float t) {
    return a + (b - a) * t;
}
static inline uint32_t vfx_u32_max(uint32_t a, uint32_t b) {
    return a > b ? a : b;
}
static inline uint32_t vfx_u32_min(uint32_t a, uint32_t b) {
    return a < b ? a : b;
}
static inline NSUInteger vfx_align_up(NSUInteger v, NSUInteger a) {
    return (a <= 1u) ? v : ((v + a - 1u) & ~(a - 1u));
}
static inline NSUInteger vfx_mip_count(uint32_t w, uint32_t h) {
    uint32_t m = vfx_u32_max(w, h);
    NSUInteger n = 1u;
    while (m > 1u) { m >>= 1u; ++n; }
    return n;
}

/* ============================================================================
 * 2. Internal ARC-Managed State Object
 * ============================================================================ */

#define VFX_RETIRE_FRAMES 4u

@interface VfxStateObj : NSObject {
@public
    id<MTLDevice>       dev;
    id<MTLCommandQueue> queue;
    id<MTLLibrary>      lib;

    /* Config */
    MTLPixelFormat colorFmt;
    MTLPixelFormat depthFmt;
    MTLPixelFormat shadowFmt;
    uint32_t       sampleCount;
    uint32_t       a1Cap;
    bool           showcaseMode;
    bool           enableBloom;

    /* Current internal resolution */
    uint32_t width, height;
    uint32_t halfW, halfH;
    uint32_t tilesX, tilesY;

    /* Procedural Orrery + A4 mesh bank */
    OrreryMeshBank meshBank;

    /* Single Private + Untracked MTLHeap for persistent GPU pools */
    id<MTLHeap> poolHeap;

    /* Shared 3-slot CPU<->GPU rings & static tables */
    id<MTLBuffer> batchRingBuf;  /* 3 * VFX_BATCH_STRIDE (43264 B) */
    id<MTLBuffer> frameRingBuf;  /* 3 * 512 B */
    id<MTLBuffer> cullRingBuf;   /* 3 * 256 B */
    id<MTLBuffer> statsRingBuf;  /* 3 * 64 B */
    id<MTLBuffer> effectsBuf;    /* 128 * 128 B */
    id<MTLBuffer> a4SlicesBuf;   /* VfxMeshSlice[8] (128 B) */
    uint8_t       effectPoolId[VFX_MAX_EFFECTS];

    /* 4-frame deferred buffer retirement ring + staged heightfield upload */
    NSMutableArray<id<MTLBuffer>> *retiredBufs[VFX_RETIRE_FRAMES];
    uint32_t      retireCursor;
    id<MTLBuffer> heightStagingBuf;
    bool          heightDirty;

    /* Persistent GPU pools (Private + Untracked) */
    id<MTLBuffer> ctrlsBuf;      /* PoolCtrl[8] */
    id<MTLBuffer> evtQuotasBuf;  /* VfxEventQuota[4] */
    id<MTLBuffer> indirectBuf;   /* VfxIndirectTable (448 B) */
    id<MTLBuffer> emitPlanBuf;   /* VfxEmitPlan (64 B) */
    id<MTLBuffer> eventsBuf;     /* GpuEvent[16384] */
    id<MTLBuffer> evtPrefixBuf;  /* uint[16384] */
    id<MTLBuffer> a1Buf;         /* Splat16[a1Cap] */
    id<MTLBuffer> a2Buf[2];      /* Spark32[65536] ping-pong */
    id<MTLBuffer> a3Buf;         /* Puff48[16384] */
    id<MTLBuffer> a3DeadBuf;     /* uint[16384] */
    id<MTLBuffer> a3AliveBuf[2]; /* uint[16384] ping-pong */
    id<MTLBuffer> a3KeysBuf[2];  /* uint[16384] keys_a / keys_b */
    id<MTLBuffer> radixHistBuf;  /* uint[16 * 64] */
    id<MTLBuffer> a4Buf;         /* MeshPart48[51200] */
    id<MTLBuffer> a4VisBuf;      /* MeshDraw32[32768] */
    id<MTLBuffer> a4ShadowBuf;   /* MeshDraw32[2048] */
    id<MTLBuffer> a5HdrBuf;      /* RibbonHdr64[864] */
    id<MTLBuffer> a5NodeBuf;     /* RibbonNode32[26624] */
    id<MTLBuffer> a5SegRefBuf;   /* uint[26624] */
    id<MTLBuffer> a5BoltBuf;     /* BoltDesc64[64] */
    id<MTLBuffer> a5BoltSegBuf;  /* BoltSeg32[4096] */
    id<MTLBuffer> deathPlanBuf;  /* VfxDeathPlan (32 B) */
    id<MTLBuffer> deathPfxBuf;   /* uint4[4096] */
    id<MTLBuffer> quadRefsBuf;   /* QuadRef[32768] */
    id<MTLBuffer> quadCntsBuf;   /* BucketCounters (32 B) */
    id<MTLBuffer> clusterBuf;    /* uint2[2304] */
    id<MTLBuffer> rippleImpBuf;  /* atomic_uint[256 * 256] */

    /* External horde_host death-event source (nullable) */
    id<MTLBuffer> deathEventsBuf;
    id<MTLBuffer> deathCountBuf;

    /* Persistent baked / uploaded textures */
    id<MTLTexture> curl3dTex;
    id<MTLTexture> sixwayPosTex;
    id<MTLTexture> sixwayNegTex;
    id<MTLTexture> detailTex;
    id<MTLTexture> hazeTex;
    id<MTLTexture> rampTex;
    id<MTLTexture> heightTex;
    id<MTLTexture> biomeTex;
    id<MTLTexture> rippleTex[2];
    id<MTLTexture> dummyShadowTex;

    /* Resolution-dependent resources */
    id<MTLBuffer>  splatBuf;     /* 2 * u32 per pixel */
    id<MTLBuffer>  hotTile[2];   /* prev / next ping-pong (tilesX * tilesY uchar) */
    id<MTLBuffer>  hotTileCurr;  /* non-aliasing current-frame seeded hot_tile */
    id<MTLTexture> halfLinZTex;  /* R16Float */
    id<MTLTexture> halfSsdcZTex; /* R32Float */
    id<MTLTexture> halfFxTex;    /* RGBA16Float */
    id<MTLTexture> distortTex;   /* RGBA16Float */
    id<MTLTexture> bloomTex[VFX_BLOOM_MIPS]; /* RG11B10Float */

    /* Samplers & depth-stencil states */
    id<MTLSamplerState>      smp[VFX_S_COUNT];
    id<MTLDepthStencilState> dsOpaque;
    id<MTLDepthStencilState> dsReadOnly;
    id<MTLDepthStencilState> dsAlwaysNoWrite;

    /* Explicit internal fences for Untracked synchronization */
    id<MTLFence> fPre;
    id<MTLFence> fSplat;
    id<MTLFence> fHalf;
    id<MTLFence> fDistort;
    id<MTLFence> fResolve;
    id<MTLFence> fBloom;
    id<MTLFence> fPost;
    id<MTLFence> fUpload;

    /* Compute PSOs (P0 + P3) */
    id<MTLComputePipelineState> cInitPools;
    id<MTLComputePipelineState> cPrepare;
    id<MTLComputePipelineState> cClusterLights;
    id<MTLComputePipelineState> cStepRipples;
    id<MTLComputePipelineState> cDeathPlan;
    id<MTLComputePipelineState> cDeathSpawn;
    id<MTLComputePipelineState> cSimA2;
    id<MTLComputePipelineState> cSimA3;
    id<MTLComputePipelineState> cSimA4;
    id<MTLComputePipelineState> cSimA5;
    id<MTLComputePipelineState> cEmitP0;
    id<MTLComputePipelineState> cRibbonPrep;
    id<MTLComputePipelineState> cLightningGen;
    id<MTLComputePipelineState> cSortA3Bitonic;
    id<MTLComputePipelineState> cSortA3Count;
    id<MTLComputePipelineState> cSortA3Scan;
    id<MTLComputePipelineState> cSortA3Scatter;
    id<MTLComputePipelineState> cFinalizeInpass;

    id<MTLComputePipelineState> cDepthDown;
    id<MTLComputePipelineState> cHotTileSeed;
    id<MTLComputePipelineState> cSimSplatA1;
    id<MTLComputePipelineState> cSplatOrreryA0;
    id<MTLComputePipelineState> cPrepareEmitA1;
    id<MTLComputePipelineState> cEmitA1Cpu;
    id<MTLComputePipelineState> cEmitA1Gpu;
    id<MTLComputePipelineState> cFinalizeQuadArgs;

    /* Render PSOs (P1, P2, P4, P5, P6, P7) */
    id<MTLRenderPipelineState> pOrreryShadow;
    id<MTLRenderPipelineState> pA4Shadow;
    id<MTLRenderPipelineState> pOrreryOpaque;
    id<MTLRenderPipelineState> pA4Mesh;
    id<MTLRenderPipelineState> pOrreryShell;
    id<MTLRenderPipelineState> pA5Ribbon;
    id<MTLRenderPipelineState> pA5Bolt;
    id<MTLRenderPipelineState> pA2Spark;
    id<MTLRenderPipelineState> pA3Puff;
    id<MTLRenderPipelineState> pOrreryGodray;
    id<MTLRenderPipelineState> pDistort;
    id<MTLRenderPipelineState> pResolveSplat;
    id<MTLRenderPipelineState> pQuadRef;
    id<MTLRenderPipelineState> pBloomDown;
    id<MTLRenderPipelineState> pBloomUp;

    /* Ping-pong & per-slot latched state */
    uint32_t a2Ping;
    uint32_t a3Ping;
    uint32_t ripplePing;
    uint32_t hotPing;
    bool     hasPrevPost;
    bool     hasPrevInvVp;
    float    prevInvVp[16];
    uint32_t lastActiveA3;
    uint32_t recentA3Spawn[VFX_RING_SLOTS];

    bool           slotSubmitted[VFX_RING_SLOTS];
    bool           slotHasDistort[VFX_RING_SLOTS];
    bool           slotCallerFencedPre[VFX_RING_SLOTS];
    uint32_t       slotLightCount[VFX_RING_SLOTS];
    uint32_t       slotDistCount[VFX_RING_SLOTS];
    uint32_t       slotA0Count[VFX_RING_SLOTS];
    id<MTLBuffer>  slotA2Out[VFX_RING_SLOTS];
    id<MTLTexture> slotRippleTex[VFX_RING_SLOTS];
    VfxOrreryState slotOrrery[VFX_RING_SLOTS];
    VfxFrameGpu    slotFrame[VFX_RING_SLOTS];

    /* Thread-safe AIMD 120 Hz adaptive governor */
    os_unfair_lock govLock;
    bool           govInit;
    float          govEmaMs;
    float          govLastMs;
    float          govQ;
    uint32_t       govHold;
    uint32_t       govWarmup;
}
@end

@implementation VfxStateObj
- (void)dealloc {
    orrery_mesh_release(&meshBank);
}
@end

struct VfxSystem {
    void *obj; /* retained VfxStateObj */
};

static inline VfxStateObj *vfx_impl(const VfxSystem *vfx) {
    return (vfx && vfx->obj) ? (__bridge VfxStateObj *)vfx->obj : nil;
}

/* ============================================================================
 * 3. PSO, Sampler, Texture & Heap Allocation Helpers
 * ============================================================================ */

static id<MTLFunction> vfx_load_fn(id<MTLLibrary> lib, NSString *name) {
    id<MTLFunction> fn = [lib newFunctionWithName:name];
    if (!fn) {
        NSLog(@"[vfx_mac] ERROR: missing Metal function '%@'", name);
        return nil;
    }
    /* Specialize optional kVfxFcSplat1xU32 = false if the shader declares it. */
    NSDictionary<NSString *, MTLFunctionConstant *> *fc = fn.functionConstantsDictionary;
    if (fc.count > 0) {
        bool has_fc1 = false;
        for (MTLFunctionConstant *c in fc.allValues) {
            if (c.index == VFX_FC_SPLAT_1XU32) { has_fc1 = true; break; }
        }
        if (has_fc1) {
            MTLFunctionConstantValues *vals = [[MTLFunctionConstantValues alloc] init];
            bool splat_1x = false;
            [vals setConstantValue:&splat_1x type:MTLDataTypeBool atIndex:VFX_FC_SPLAT_1XU32];
            NSError *err = nil;
            id<MTLFunction> spec = [lib newFunctionWithName:name constantValues:vals error:&err];
            if (!spec) {
                NSLog(@"[vfx_mac] ERROR: failed specializing '%@': %@", name, err);
                return nil;
            }
            return spec;
        }
    }
    return fn;
}

static id<MTLComputePipelineState> vfx_make_cpso(id<MTLDevice> dev, id<MTLLibrary> lib,
                                                 NSString *name) {
    id<MTLFunction> fn = vfx_load_fn(lib, name);
    if (!fn) return nil;
    NSError *err = nil;
    MTLComputePipelineDescriptor *d = [[MTLComputePipelineDescriptor alloc] init];
    d.label = name;
    d.computeFunction = fn;
    id<MTLComputePipelineState> pso =
        [dev newComputePipelineStateWithDescriptor:d
                                           options:MTLPipelineOptionNone
                                        reflection:nil
                                             error:&err];
    if (!pso) {
        NSLog(@"[vfx_mac] ERROR: compute PSO '%@' failed: %@", name, err);
    }
    return pso;
}

typedef enum {
    VFX_PSO_OPAQUE = 0,
    VFX_PSO_PREMUL = 1,
    VFX_PSO_ADD    = 2,
    VFX_PSO_DISTORT = 3, /* RGB = Add(One, One), A = Min(One, One) */
} VfxPsoBlend;

static id<MTLRenderPipelineState> vfx_make_rpso(id<MTLDevice> dev, id<MTLLibrary> lib,
                                                NSString *label,
                                                NSString *vsName, NSString *fsName,
                                                MTLPixelFormat colorFmt,
                                                MTLPixelFormat depthFmt,
                                                uint32_t sampleCount,
                                                VfxPsoBlend blend,
                                                MTLColorWriteMask writeMask) {
    id<MTLFunction> vs = vfx_load_fn(lib, vsName);
    if (!vs) return nil;
    id<MTLFunction> fs = nil;
    if (fsName) {
        fs = vfx_load_fn(lib, fsName);
        if (!fs) return nil;
    }

    MTLRenderPipelineDescriptor *d = [[MTLRenderPipelineDescriptor alloc] init];
    d.label = label;
    d.vertexFunction = vs;
    d.fragmentFunction = fs;
    d.rasterSampleCount = sampleCount;
    d.depthAttachmentPixelFormat = depthFmt;

    if (colorFmt != MTLPixelFormatInvalid) {
        MTLRenderPipelineColorAttachmentDescriptor *ca = d.colorAttachments[0];
        ca.pixelFormat = colorFmt;
        ca.writeMask = writeMask;
        switch (blend) {
            case VFX_PSO_OPAQUE:
                ca.blendingEnabled = NO;
                break;
            case VFX_PSO_PREMUL:
                ca.blendingEnabled = YES;
                ca.rgbBlendOperation = MTLBlendOperationAdd;
                ca.alphaBlendOperation = MTLBlendOperationAdd;
                ca.sourceRGBBlendFactor = MTLBlendFactorOne;
                ca.destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
                ca.sourceAlphaBlendFactor = MTLBlendFactorOne;
                ca.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
                break;
            case VFX_PSO_ADD:
                ca.blendingEnabled = YES;
                ca.rgbBlendOperation = MTLBlendOperationAdd;
                ca.alphaBlendOperation = MTLBlendOperationAdd;
                ca.sourceRGBBlendFactor = MTLBlendFactorOne;
                ca.destinationRGBBlendFactor = MTLBlendFactorOne;
                ca.sourceAlphaBlendFactor = MTLBlendFactorOne;
                ca.destinationAlphaBlendFactor = MTLBlendFactorOne;
                break;
            case VFX_PSO_DISTORT:
                ca.blendingEnabled = YES;
                ca.rgbBlendOperation = MTLBlendOperationAdd;
                ca.sourceRGBBlendFactor = MTLBlendFactorOne;
                ca.destinationRGBBlendFactor = MTLBlendFactorOne;
                ca.alphaBlendOperation = MTLBlendOperationMin;
                ca.sourceAlphaBlendFactor = MTLBlendFactorOne;
                ca.destinationAlphaBlendFactor = MTLBlendFactorOne;
                break;
        }
    }

    NSError *err = nil;
    id<MTLRenderPipelineState> pso = [dev newRenderPipelineStateWithDescriptor:d error:&err];
    if (!pso) {
        NSLog(@"[vfx_mac] ERROR: render PSO '%@' (%@ / %@) failed: %@",
              label, vsName, fsName ?: @"<none>", err);
    }
    return pso;
}

static id<MTLTexture> vfx_make_tex(id<MTLDevice> dev, NSString *label,
                                   MTLTextureType type, MTLPixelFormat fmt,
                                   uint32_t w, uint32_t h, uint32_t depth,
                                   uint32_t arrayLen, bool mipmapped,
                                   MTLTextureUsage usage, bool untracked) {
    MTLTextureDescriptor *td = [[MTLTextureDescriptor alloc] init];
    td.textureType = type;
    td.pixelFormat = fmt;
    td.width = w;
    td.height = h;
    td.depth = depth;
    td.arrayLength = arrayLen;
    td.mipmapLevelCount = mipmapped ? vfx_mip_count(w, h) : 1u;
    td.usage = usage;
    td.storageMode = MTLStorageModePrivate;
    td.hazardTrackingMode = untracked ? MTLHazardTrackingModeUntracked : MTLHazardTrackingModeTracked;
    id<MTLTexture> t = [dev newTextureWithDescriptor:td];
    if (!t) {
        NSLog(@"[vfx_mac] ERROR: failed to allocate texture '%@' (%ux%ux%u arr=%u)",
              label, w, h, depth, arrayLen);
        return nil;
    }
    t.label = label;
    return t;
}

static id<MTLBuffer> vfx_heap_buf(VfxStateObj *s, NSUInteger len, NSString *label) {
    NSUInteger sz = (len < 256u) ? 256u : len;
    id<MTLBuffer> b = [s->poolHeap newBufferWithLength:sz options:kPrivUntracked];
    if (!b) {
        b = [s->dev newBufferWithLength:sz options:kPrivUntracked];
    }
    if (!b) {
        NSLog(@"[vfx_mac] ERROR: failed to allocate pool buffer '%@' (%lu B)",
              label, (unsigned long)sz);
        return nil;
    }
    b.label = label;
    return b;
}

static inline NSUInteger vfx_clamp_tg(id<MTLComputePipelineState> pso, NSUInteger want) {
    NSUInteger mx = pso.maxTotalThreadsPerThreadgroup;
    return (want <= mx) ? want : mx;
}

static void vfx_dispatch_1d(id<MTLComputeCommandEncoder> enc,
                            id<MTLComputePipelineState> pso,
                            uint32_t count, NSUInteger tg) {
    if (count == 0u) return;
    NSUInteger w = vfx_clamp_tg(pso, tg);
    [enc dispatchThreads:MTLSizeMake(count, 1u, 1u)
  threadsPerThreadgroup:MTLSizeMake(w, 1u, 1u)];
}

static void vfx_dispatch_2d(id<MTLComputeCommandEncoder> enc,
                            uint32_t w, uint32_t h, uint32_t tgx, uint32_t tgy) {
    if (w == 0u || h == 0u) return;
    [enc dispatchThreads:MTLSizeMake(w, h, 1u)
  threadsPerThreadgroup:MTLSizeMake(tgx, tgy, 1u)];
}

static void vfx_dispatch_3d(id<MTLComputeCommandEncoder> enc,
                            uint32_t w, uint32_t h, uint32_t d,
                            uint32_t tgx, uint32_t tgy, uint32_t tgz) {
    if (w == 0u || h == 0u || d == 0u) return;
    [enc dispatchThreads:MTLSizeMake(w, h, d)
  threadsPerThreadgroup:MTLSizeMake(tgx, tgy, tgz)];
}

/* ============================================================================
 * 4. Initialization Sub-Steps (PSOs, Pools, Startup Bake)
 * ============================================================================ */

static bool vfx_build_samplers_and_ds(VfxStateObj *s) {
    MTLSamplerDescriptor *sd = [[MTLSamplerDescriptor alloc] init];
    sd.minFilter = MTLSamplerMinMagFilterLinear;
    sd.magFilter = MTLSamplerMinMagFilterLinear;
    sd.mipFilter = MTLSamplerMipFilterLinear;
    sd.sAddressMode = MTLSamplerAddressModeClampToEdge;
    sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
    sd.rAddressMode = MTLSamplerAddressModeClampToEdge;
    sd.label = @"vfx.smp.linear_clamp";
    s->smp[VFX_S_LINEAR_CLAMP] = [s->dev newSamplerStateWithDescriptor:sd];

    sd.sAddressMode = MTLSamplerAddressModeRepeat;
    sd.tAddressMode = MTLSamplerAddressModeRepeat;
    sd.rAddressMode = MTLSamplerAddressModeRepeat;
    sd.label = @"vfx.smp.linear_repeat";
    s->smp[VFX_S_LINEAR_REPEAT] = [s->dev newSamplerStateWithDescriptor:sd];

    sd.minFilter = MTLSamplerMinMagFilterNearest;
    sd.magFilter = MTLSamplerMinMagFilterNearest;
    sd.mipFilter = MTLSamplerMipFilterNotMipmapped;
    sd.sAddressMode = MTLSamplerAddressModeClampToEdge;
    sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
    sd.rAddressMode = MTLSamplerAddressModeClampToEdge;
    sd.label = @"vfx.smp.point_clamp";
    s->smp[VFX_S_POINT_CLAMP] = [s->dev newSamplerStateWithDescriptor:sd];

    sd.minFilter = MTLSamplerMinMagFilterLinear;
    sd.magFilter = MTLSamplerMinMagFilterLinear;
    sd.mipFilter = MTLSamplerMipFilterNotMipmapped;
    sd.compareFunction = MTLCompareFunctionLessEqual;
    sd.label = @"vfx.smp.shadow_cmp";
    s->smp[VFX_S_SHADOW_CMP] = [s->dev newSamplerStateWithDescriptor:sd];

    for (uint32_t i = 0u; i < VFX_S_COUNT; ++i) {
        if (!s->smp[i]) return false;
    }

    MTLDepthStencilDescriptor *dd = [[MTLDepthStencilDescriptor alloc] init];
    dd.depthCompareFunction = MTLCompareFunctionLess;
    dd.depthWriteEnabled = YES;
    dd.label = @"vfx.ds.opaque";
    s->dsOpaque = [s->dev newDepthStencilStateWithDescriptor:dd];

    dd.depthCompareFunction = MTLCompareFunctionLess;
    dd.depthWriteEnabled = NO;
    dd.label = @"vfx.ds.readonly";
    s->dsReadOnly = [s->dev newDepthStencilStateWithDescriptor:dd];

    dd.depthCompareFunction = MTLCompareFunctionAlways;
    dd.depthWriteEnabled = NO;
    dd.label = @"vfx.ds.always_nowrite";
    s->dsAlwaysNoWrite = [s->dev newDepthStencilStateWithDescriptor:dd];

    return s->dsOpaque && s->dsReadOnly && s->dsAlwaysNoWrite;
}

static bool vfx_build_psos(VfxStateObj *s) {
    id<MTLDevice> dev = s->dev;
    id<MTLLibrary> lib = s->lib;

    /* P0 compute */
    s->cInitPools      = vfx_make_cpso(dev, lib, @"vfx_init_pools");
    s->cPrepare        = vfx_make_cpso(dev, lib, @"vfx_prepare");
    s->cClusterLights  = vfx_make_cpso(dev, lib, @"vfx_cluster_lights");
    s->cStepRipples    = vfx_make_cpso(dev, lib, @"vfx_step_ripples");
    s->cDeathPlan      = vfx_make_cpso(dev, lib, @"vfx_death_plan");
    s->cDeathSpawn     = vfx_make_cpso(dev, lib, @"vfx_death_spawn");
    s->cSimA2          = vfx_make_cpso(dev, lib, @"vfx_sim_a2");
    s->cSimA3          = vfx_make_cpso(dev, lib, @"vfx_sim_a3");
    s->cSimA4          = vfx_make_cpso(dev, lib, @"vfx_sim_a4");
    s->cSimA5          = vfx_make_cpso(dev, lib, @"vfx_sim_a5");
    s->cEmitP0         = vfx_make_cpso(dev, lib, @"vfx_emit_p0");
    s->cRibbonPrep     = vfx_make_cpso(dev, lib, @"vfx_ribbon_prep");
    s->cLightningGen   = vfx_make_cpso(dev, lib, @"vfx_lightning_gen");
    s->cSortA3Bitonic  = vfx_make_cpso(dev, lib, @"vfx_sort_a3_bitonic");
    s->cSortA3Count    = vfx_make_cpso(dev, lib, @"vfx_sort_a3_count");
    s->cSortA3Scan     = vfx_make_cpso(dev, lib, @"vfx_sort_a3_scan");
    s->cSortA3Scatter  = vfx_make_cpso(dev, lib, @"vfx_sort_a3_scatter");
    s->cFinalizeInpass = vfx_make_cpso(dev, lib, @"vfx_finalize_inpass");

    /* P3 compute */
    s->cDepthDown        = vfx_make_cpso(dev, lib, @"vfx_depth_down_540p");
    s->cHotTileSeed      = vfx_make_cpso(dev, lib, @"vfx_hot_tile_seed");
    s->cSimSplatA1       = vfx_make_cpso(dev, lib, @"vfx_sim_splat_a1");
    s->cSplatOrreryA0    = vfx_make_cpso(dev, lib, @"vfx_splat_orrery_a0");
    s->cPrepareEmitA1    = vfx_make_cpso(dev, lib, @"vfx_prepare_emit_a1");
    s->cEmitA1Cpu        = vfx_make_cpso(dev, lib, @"vfx_emit_a1_cpu");
    s->cEmitA1Gpu        = vfx_make_cpso(dev, lib, @"vfx_emit_a1_gpu");
    s->cFinalizeQuadArgs = vfx_make_cpso(dev, lib, @"vfx_finalize_quad_args");

    if (!s->cInitPools || !s->cPrepare || !s->cClusterLights || !s->cStepRipples ||
        !s->cDeathPlan || !s->cDeathSpawn || !s->cSimA2 || !s->cSimA3 ||
        !s->cSimA4 || !s->cSimA5 || !s->cEmitP0 || !s->cRibbonPrep ||
        !s->cLightningGen || !s->cSortA3Bitonic || !s->cSortA3Count ||
        !s->cSortA3Scan || !s->cSortA3Scatter || !s->cFinalizeInpass ||
        !s->cDepthDown || !s->cHotTileSeed || !s->cSimSplatA1 || !s->cSplatOrreryA0 ||
        !s->cPrepareEmitA1 || !s->cEmitA1Cpu || !s->cEmitA1Gpu || !s->cFinalizeQuadArgs) {
        return false;
    }

    const MTLColorWriteMask kRGB = MTLColorWriteMaskRed | MTLColorWriteMaskGreen | MTLColorWriteMaskBlue;
    const MTLColorWriteMask kAll = MTLColorWriteMaskAll;

    /* P1 shadow (depth-only) */
    s->pOrreryShadow = vfx_make_rpso(dev, lib, @"vfx.p1.orrery_shadow",
                                     @"vfx_orrery_shadow_vs", nil,
                                     MTLPixelFormatInvalid, s->shadowFmt, 1u,
                                     VFX_PSO_OPAQUE, MTLColorWriteMaskNone);
    s->pA4Shadow = vfx_make_rpso(dev, lib, @"vfx.p1.a4_shadow",
                                 @"vfx_a4_shadow_vs", nil,
                                 MTLPixelFormatInvalid, s->shadowFmt, 1u,
                                 VFX_PSO_OPAQUE, MTLColorWriteMaskNone);

    /* P2 opaque (4x MSAA, writes _hdrTex.a = 0.0h) */
    s->pOrreryOpaque = vfx_make_rpso(dev, lib, @"vfx.p2.orrery_opaque",
                                     @"vfx_orrery_opaque_vs", @"vfx_orrery_opaque_fs",
                                     s->colorFmt, s->depthFmt, s->sampleCount,
                                     VFX_PSO_OPAQUE, kAll);
    s->pA4Mesh = vfx_make_rpso(dev, lib, @"vfx.p2.a4_mesh",
                               @"vfx_a4_mesh_vs", @"vfx_a4_mesh_fs",
                               s->colorFmt, s->depthFmt, s->sampleCount,
                               VFX_PSO_OPAQUE, kAll);

    /* P2 transparent (4x MSAA, premul, RGB ONLY to preserve _hdrTex.a mask) */
    s->pOrreryShell = vfx_make_rpso(dev, lib, @"vfx.p2.orrery_shell",
                                    @"vfx_orrery_shell_vs", @"vfx_orrery_shell_fs",
                                    s->colorFmt, s->depthFmt, s->sampleCount,
                                    VFX_PSO_PREMUL, kRGB);
    s->pA5Ribbon = vfx_make_rpso(dev, lib, @"vfx.p2.a5_ribbon",
                                 @"vfx_a5_ribbon_vs", @"vfx_a5_ribbon_fs",
                                 s->colorFmt, s->depthFmt, s->sampleCount,
                                 VFX_PSO_PREMUL, kRGB);
    s->pA5Bolt = vfx_make_rpso(dev, lib, @"vfx.p2.a5_bolt",
                               @"vfx_a5_bolt_vs", @"vfx_a5_bolt_fs",
                               s->colorFmt, s->depthFmt, s->sampleCount,
                               VFX_PSO_PREMUL, kRGB);
    s->pA2Spark = vfx_make_rpso(dev, lib, @"vfx.p2.a2_spark",
                                @"vfx_a2_spark_vs", @"vfx_a2_spark_fs",
                                s->colorFmt, s->depthFmt, s->sampleCount,
                                VFX_PSO_PREMUL, kRGB);

    /* P4 half-res (RGBA16Float, no depth attachment, premul) */
    s->pA3Puff = vfx_make_rpso(dev, lib, @"vfx.p4.a3_puff",
                               @"vfx_a3_puff_vs", @"vfx_a3_puff_fs",
                               MTLPixelFormatRGBA16Float, MTLPixelFormatInvalid, 1u,
                               VFX_PSO_PREMUL, kAll);
    s->pOrreryGodray = vfx_make_rpso(dev, lib, @"vfx.p4.orrery_godray",
                                     @"vfx_orrery_godray_vs", @"vfx_orrery_godray_fs",
                                     MTLPixelFormatRGBA16Float, MTLPixelFormatInvalid, 1u,
                                     VFX_PSO_PREMUL, kAll);

    /* P5 half-res distortion (RGBA16Float, RGB=Add, A=Min) */
    s->pDistort = vfx_make_rpso(dev, lib, @"vfx.p5.distort",
                                @"vfx_distort_vs", @"vfx_distort_fs",
                                MTLPixelFormatRGBA16Float, MTLPixelFormatInvalid, 1u,
                                VFX_PSO_DISTORT, kAll);

    /* P6 1x resolve ([[color(0)]] programmable blending, no HW blend, RGB only) + QuadRef */
    s->pResolveSplat = vfx_make_rpso(dev, lib, @"vfx.p6.resolve_splat",
                                     @"vfx_resolve_splat_vs", @"vfx_resolve_splat_fs",
                                     s->colorFmt, s->depthFmt, 1u,
                                     VFX_PSO_OPAQUE, kRGB);
    s->pQuadRef = vfx_make_rpso(dev, lib, @"vfx.p6.quadref",
                                @"vfx_quadref_vs", @"vfx_quadref_fs",
                                s->colorFmt, s->depthFmt, 1u,
                                VFX_PSO_PREMUL, kRGB);

    if (!s->pOrreryShadow || !s->pA4Shadow || !s->pOrreryOpaque || !s->pA4Mesh ||
        !s->pOrreryShell || !s->pA5Ribbon || !s->pA5Bolt || !s->pA2Spark ||
        !s->pA3Puff || !s->pOrreryGodray || !s->pDistort ||
        !s->pResolveSplat || !s->pQuadRef) {
        return false;
    }

    /* P7 optional 5-mip RG11B10Float Jimenez bloom */
    if (s->enableBloom) {
        s->pBloomDown = vfx_make_rpso(dev, lib, @"vfx.p7.bloom_down",
                                      @"vfx_bloom_vs", @"vfx_bloom_down_fs",
                                      MTLPixelFormatRG11B10Float, MTLPixelFormatInvalid, 1u,
                                      VFX_PSO_OPAQUE, kAll);
        s->pBloomUp = vfx_make_rpso(dev, lib, @"vfx.p7.bloom_up",
                                    @"vfx_bloom_vs", @"vfx_bloom_up_fs",
                                    MTLPixelFormatRG11B10Float, MTLPixelFormatInvalid, 1u,
                                    VFX_PSO_ADD, kAll);
        if (!s->pBloomDown || !s->pBloomUp) return false;
    }

    return true;
}

static bool vfx_alloc_pools(VfxStateObj *s, const VfxInitDesc *desc) {
    id<MTLDevice> dev = s->dev;

    /* Shared CPU<->GPU rings */
    s->batchRingBuf = [dev newBufferWithLength:(NSUInteger)VFX_RING_SLOTS * VFX_BATCH_STRIDE
                                       options:MTLResourceStorageModeShared];
    s->frameRingBuf = [dev newBufferWithLength:(NSUInteger)VFX_RING_SLOTS * VFX_FRAME_STRIDE
                                       options:MTLResourceStorageModeShared];
    s->cullRingBuf  = [dev newBufferWithLength:(NSUInteger)VFX_RING_SLOTS * VFX_CULL_STRIDE
                                       options:MTLResourceStorageModeShared];
    s->statsRingBuf = [dev newBufferWithLength:256u /* >= 3 * 64 */
                                       options:MTLResourceStorageModeShared];
    s->effectsBuf   = [dev newBufferWithLength:(NSUInteger)VFX_MAX_EFFECTS * sizeof(VfxEffectDesc)
                                       options:MTLResourceStorageModeShared];
    s->a4SlicesBuf  = [dev newBufferWithLength:256u /* >= 8 * 16 */
                                       options:MTLResourceStorageModeShared];
    if (!s->batchRingBuf || !s->frameRingBuf || !s->cullRingBuf ||
        !s->statsRingBuf || !s->effectsBuf || !s->a4SlicesBuf) {
        NSLog(@"[vfx_mac] ERROR: failed to allocate shared ring buffers");
        return false;
    }
    s->batchRingBuf.label = @"vfx.ring.batch";
    s->frameRingBuf.label = @"vfx.ring.frame";
    s->cullRingBuf.label  = @"vfx.ring.cull";
    s->statsRingBuf.label = @"vfx.ring.stats";
    s->effectsBuf.label   = @"vfx.effects";
    s->a4SlicesBuf.label  = @"vfx.a4_slices";

    memset(s->batchRingBuf.contents, 0, s->batchRingBuf.length);
    memset(s->frameRingBuf.contents, 0, s->frameRingBuf.length);
    memset(s->cullRingBuf.contents,  0, s->cullRingBuf.length);
    memset(s->statsRingBuf.contents, 0, s->statsRingBuf.length);
    memset(s->effectsBuf.contents,   0, s->effectsBuf.length);
    memset(s->a4SlicesBuf.contents,  0, s->a4SlicesBuf.length);
    memset(s->effectPoolId,          0, sizeof(s->effectPoolId));

    if (desc->effectCatalog && desc->effectCount > 0u) {
        uint32_t n = vfx_u32_min(desc->effectCount, VFX_MAX_EFFECTS);
        memcpy(s->effectsBuf.contents, desc->effectCatalog, (size_t)n * sizeof(VfxEffectDesc));
        for (uint32_t i = 0u; i < n; ++i) {
            s->effectPoolId[i] = (uint8_t)(desc->effectCatalog[i].pool_id & 0xFFu);
        }
    }
    memcpy(s->a4SlicesBuf.contents, s->meshBank.a4, sizeof(s->meshBank.a4));

    /* Compute single Private + Untracked MTLHeap capacity */
    const NSUInteger szCtrls     = VFX_CTRL_COUNT * VFX_CTRL_BYTES;
    const NSUInteger szQuotas    = VFX_EVT_KIND_COUNT * VFX_QUOTA_BYTES;
    const NSUInteger szIndirect  = VFX_IND_TABLE_BYTES;
    const NSUInteger szEmitPlan  = VFX_EMITPLN_BYTES;
    const NSUInteger szEvents    = VFX_MAX_GPU_EVENTS * VFX_GPUEVT_BYTES;
    const NSUInteger szEvtPfx    = VFX_MAX_GPU_EVENTS * sizeof(uint32_t);
    const NSUInteger szA1        = (NSUInteger)s->a1Cap * VFX_SPLAT16_BYTES;
    const NSUInteger szA2        = VFX_A2_CAP * VFX_SPARK32_BYTES;
    const NSUInteger szA3        = VFX_A3_CAP * VFX_PUFF48_BYTES;
    const NSUInteger szA3U32     = VFX_A3_CAP * sizeof(uint32_t);
    const NSUInteger szRadixHist = VFX_RADIX_BINS * VFX_RADIX_MAX_TGS * sizeof(uint32_t);
    const NSUInteger szA4        = VFX_A4_CAP * VFX_MESHPART_BYTES;
    const NSUInteger szA4Vis     = VFX_A4_VIS_CAP * VFX_MESHDRAW_BYTES;
    const NSUInteger szA4Sh      = VFX_A4_SHADOW_CAP * VFX_MESHDRAW_BYTES;
    const NSUInteger szA5Hdr     = VFX_A5_STRIPS * VFX_RIBHDR_BYTES;
    const NSUInteger szA5Node    = VFX_A5_NODES * VFX_RIBNODE_BYTES;
    const NSUInteger szA5SegRef  = VFX_A5_NODES * sizeof(uint32_t);
    const NSUInteger szA5Bolt    = VFX_A5_BOLTS * VFX_BOLTDESC_BYTES;
    const NSUInteger szA5BoltSeg = VFX_A5_SEGS * VFX_BOLTSEG_BYTES;
    const NSUInteger szDeathPlan = VFX_DEATHPLN_BYTES;
    const NSUInteger szDeathPfx  = BOW_MAX_DEATH_EVENTS * 16u; /* uint4 */
    const NSUInteger szQuadRefs  = VFX_QUAD_REF_CAP * VFX_QUADREF_BYTES;
    const NSUInteger szQuadCnts  = VFX_QUADCNT_BYTES;
    const NSUInteger szClusters  = VFX_CLUSTER_COUNT * 8u; /* uint2 */
    const NSUInteger szRippleImp = VFX_RIPPLE_RES * VFX_RIPPLE_RES * sizeof(uint32_t);

    const NSUInteger sizes[] = {
        szCtrls, szQuotas, szIndirect, szEmitPlan, szEvents, szEvtPfx,
        szA1, szA2, szA2, szA3, szA3U32, szA3U32, szA3U32, szA3U32, szA3U32,
        szRadixHist, szA4, szA4Vis, szA4Sh,
        szA5Hdr, szA5Node, szA5SegRef, szA5Bolt, szA5BoltSeg,
        szDeathPlan, szDeathPfx, szQuadRefs, szQuadCnts, szClusters, szRippleImp,
    };
    NSUInteger heapBytes = 0u;
    for (size_t i = 0u; i < sizeof(sizes) / sizeof(sizes[0]); ++i) {
        NSUInteger req = sizes[i] < 256u ? 256u : sizes[i];
        MTLSizeAndAlign sa = [dev heapBufferSizeAndAlignWithLength:req options:kPrivUntracked];
        heapBytes = vfx_align_up(heapBytes, sa.align) + sa.size;
    }
    heapBytes = vfx_align_up(heapBytes + 262144u, 65536u);

    MTLHeapDescriptor *hd = [[MTLHeapDescriptor alloc] init];
    hd.size = heapBytes;
    hd.storageMode = MTLStorageModePrivate;
    hd.hazardTrackingMode = MTLHazardTrackingModeUntracked;
    hd.type = MTLHeapTypeAutomatic;
    s->poolHeap = [dev newHeapWithDescriptor:hd];
    if (!s->poolHeap) {
        NSLog(@"[vfx_mac] ERROR: failed to create pool MTLHeap (%lu B)", (unsigned long)heapBytes);
        return false;
    }
    s->poolHeap.label = @"vfx.pool_heap";

    s->ctrlsBuf      = vfx_heap_buf(s, szCtrls,     @"vfx.ctrls");
    s->evtQuotasBuf  = vfx_heap_buf(s, szQuotas,    @"vfx.evt_quotas");
    s->indirectBuf   = vfx_heap_buf(s, szIndirect,  @"vfx.indirect");
    s->emitPlanBuf   = vfx_heap_buf(s, szEmitPlan,  @"vfx.emit_plan");
    s->eventsBuf     = vfx_heap_buf(s, szEvents,    @"vfx.events");
    s->evtPrefixBuf  = vfx_heap_buf(s, szEvtPfx,    @"vfx.evt_prefix");
    s->a1Buf         = vfx_heap_buf(s, szA1,        @"vfx.a1");
    s->a2Buf[0]      = vfx_heap_buf(s, szA2,        @"vfx.a2.0");
    s->a2Buf[1]      = vfx_heap_buf(s, szA2,        @"vfx.a2.1");
    s->a3Buf         = vfx_heap_buf(s, szA3,        @"vfx.a3");
    s->a3DeadBuf     = vfx_heap_buf(s, szA3U32,     @"vfx.a3.dead");
    s->a3AliveBuf[0] = vfx_heap_buf(s, szA3U32,     @"vfx.a3.alive.0");
    s->a3AliveBuf[1] = vfx_heap_buf(s, szA3U32,     @"vfx.a3.alive.1");
    s->a3KeysBuf[0]  = vfx_heap_buf(s, szA3U32,     @"vfx.a3.keys.a");
    s->a3KeysBuf[1]  = vfx_heap_buf(s, szA3U32,     @"vfx.a3.keys.b");
    s->radixHistBuf  = vfx_heap_buf(s, szRadixHist, @"vfx.a3.radix_hist");
    s->a4Buf         = vfx_heap_buf(s, szA4,        @"vfx.a4");
    s->a4VisBuf      = vfx_heap_buf(s, szA4Vis,     @"vfx.a4.vis");
    s->a4ShadowBuf   = vfx_heap_buf(s, szA4Sh,      @"vfx.a4.shadow");
    s->a5HdrBuf      = vfx_heap_buf(s, szA5Hdr,     @"vfx.a5.hdrs");
    s->a5NodeBuf     = vfx_heap_buf(s, szA5Node,    @"vfx.a5.nodes");
    s->a5SegRefBuf   = vfx_heap_buf(s, szA5SegRef,  @"vfx.a5.segrefs");
    s->a5BoltBuf     = vfx_heap_buf(s, szA5Bolt,    @"vfx.a5.bolts");
    s->a5BoltSegBuf  = vfx_heap_buf(s, szA5BoltSeg, @"vfx.a5.boltsegs");
    s->deathPlanBuf  = vfx_heap_buf(s, szDeathPlan, @"vfx.death.plan");
    s->deathPfxBuf   = vfx_heap_buf(s, szDeathPfx,  @"vfx.death.pfx");
    s->quadRefsBuf   = vfx_heap_buf(s, szQuadRefs,  @"vfx.quad.refs");
    s->quadCntsBuf   = vfx_heap_buf(s, szQuadCnts,  @"vfx.quad.cnts");
    s->clusterBuf    = vfx_heap_buf(s, szClusters,  @"vfx.clusters");
    s->rippleImpBuf  = vfx_heap_buf(s, szRippleImp, @"vfx.ripple.imp");

    return s->ctrlsBuf && s->evtQuotasBuf && s->indirectBuf && s->emitPlanBuf &&
           s->eventsBuf && s->evtPrefixBuf && s->a1Buf && s->a2Buf[0] && s->a2Buf[1] &&
           s->a3Buf && s->a3DeadBuf && s->a3AliveBuf[0] && s->a3AliveBuf[1] &&
           s->a3KeysBuf[0] && s->a3KeysBuf[1] && s->radixHistBuf &&
           s->a4Buf && s->a4VisBuf && s->a4ShadowBuf &&
           s->a5HdrBuf && s->a5NodeBuf && s->a5SegRefBuf && s->a5BoltBuf && s->a5BoltSegBuf &&
           s->deathPlanBuf && s->deathPfxBuf && s->quadRefsBuf && s->quadCntsBuf &&
           s->clusterBuf && s->rippleImpBuf;
}

static bool vfx_alloc_static_textures(VfxStateObj *s) {
    id<MTLDevice> dev = s->dev;
    const MTLTextureUsage kRW = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;

    if (!dev.supports32BitFloatFiltering) {
        NSLog(@"[vfx_mac] WARNING: device does not report supports32BitFloatFiltering for height_tex");
    }

    s->curl3dTex = vfx_make_tex(dev, @"vfx.curl_3d", MTLTextureType3D, MTLPixelFormatRGBA16Float,
                                VFX_CURL_RES, VFX_CURL_RES, VFX_CURL_RES, 1u, false, kRW, true);
    s->sixwayPosTex = vfx_make_tex(dev, @"vfx.sixway_pos", MTLTextureType2DArray, MTLPixelFormatRGBA8Unorm,
                                   VFX_SIXWAY_RES, VFX_SIXWAY_RES, 1u, VFX_SIXWAY_SLICES, true, kRW, true);
    s->sixwayNegTex = vfx_make_tex(dev, @"vfx.sixway_neg", MTLTextureType2DArray, MTLPixelFormatRGBA8Unorm,
                                   VFX_SIXWAY_RES, VFX_SIXWAY_RES, 1u, VFX_SIXWAY_SLICES, true, kRW, true);
    s->detailTex = vfx_make_tex(dev, @"vfx.detail_noise", MTLTextureType2D, MTLPixelFormatRG8Unorm,
                                VFX_DETAIL_RES, VFX_DETAIL_RES, 1u, 1u, true, kRW, true);
    s->hazeTex = vfx_make_tex(dev, @"vfx.haze_noise", MTLTextureType2D, MTLPixelFormatRG8Snorm,
                              VFX_HAZE_RES, VFX_HAZE_RES, 1u, 1u, false, kRW, true);
    s->rampTex = vfx_make_tex(dev, @"vfx.ramp_lut", MTLTextureType2D, MTLPixelFormatRGBA16Float,
                              VFX_RAMP_W, VFX_RAMP_H, 1u, 1u, false, kRW, true);
    s->heightTex = vfx_make_tex(dev, @"vfx.height_tex", MTLTextureType2D, MTLPixelFormatR32Float,
                                VFX_HEIGHT_RES, VFX_HEIGHT_RES, 1u, 1u, false, MTLTextureUsageShaderRead, true);
    s->biomeTex = vfx_make_tex(dev, @"vfx.biome_tex", MTLTextureType2D, MTLPixelFormatRGBA8Unorm,
                               VFX_BIOME_RES, VFX_BIOME_RES, 1u, 1u, false, MTLTextureUsageShaderRead, true);
    s->rippleTex[0] = vfx_make_tex(dev, @"vfx.ripple.0", MTLTextureType2D, MTLPixelFormatRG16Float,
                                   VFX_RIPPLE_RES, VFX_RIPPLE_RES, 1u, 1u, false, kRW, true);
    s->rippleTex[1] = vfx_make_tex(dev, @"vfx.ripple.1", MTLTextureType2D, MTLPixelFormatRG16Float,
                                   VFX_RIPPLE_RES, VFX_RIPPLE_RES, 1u, 1u, false, kRW, true);
    s->dummyShadowTex = vfx_make_tex(dev, @"vfx.dummy_shadow", MTLTextureType2D, s->shadowFmt,
                                     1u, 1u, 1u, 1u, false,
                                     MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead, false);

    return s->curl3dTex && s->sixwayPosTex && s->sixwayNegTex && s->detailTex &&
           s->hazeTex && s->rampTex && s->heightTex && s->biomeTex &&
           s->rippleTex[0] && s->rippleTex[1] && s->dummyShadowTex;
}

static void vfx_encode_init_pools(VfxStateObj *s, id<MTLComputeCommandEncoder> enc,
                                  const VfxFrameGpu *fg) {
    [enc setComputePipelineState:s->cInitPools];
    [enc setBytes:fg length:sizeof(*fg) atIndex:VFX_B_FRAME];
    [enc setBuffer:s->ctrlsBuf     offset:0 atIndex:VFX_B_CTRLS];
    [enc setBuffer:s->indirectBuf  offset:0 atIndex:VFX_B_INDIRECT];
    [enc setBuffer:s->evtQuotasBuf offset:0 atIndex:VFX_B_EVT_QUOTAS];
    [enc setBuffer:s->a1Buf        offset:0 atIndex:VFX_B_A1];
    [enc setBuffer:s->a5HdrBuf     offset:0 atIndex:VFX_B_A5_HDRS];
    [enc setBuffer:s->a5NodeBuf    offset:0 atIndex:VFX_B_A5_NODES];
    [enc setBuffer:s->a3DeadBuf    offset:0 atIndex:VFX_B_A3_DEAD];
    [enc setBuffer:s->a4Buf        offset:0 atIndex:VFX_B_A4];
    [enc setBuffer:s->a5BoltBuf    offset:0 atIndex:VFX_B_AUX];
    [enc setTexture:s->heightTex   atIndex:VFX_T_HEIGHT];
    [enc setSamplerState:s->smp[VFX_S_LINEAR_CLAMP] atIndex:VFX_S_LINEAR_CLAMP];
    uint32_t n = vfx_u32_max(s->a1Cap, vfx_u32_max(VFX_A4_CAP, VFX_A5_NODES));
    vfx_dispatch_1d(enc, s->cInitPools, n, 256u);
}

static bool vfx_run_startup_bake_and_init(VfxStateObj *s, const VfxInitDesc *desc) {
    id<MTLDevice> dev = s->dev;
    id<MTLLibrary> lib = s->lib;

    /* Compile one-time baker PSOs (released when this function returns). */
    id<MTLComputePipelineState> cCurl   = vfx_make_cpso(dev, lib, @"vfx_bake_curl3d");
    id<MTLComputePipelineState> cSwDens = vfx_make_cpso(dev, lib, @"vfx_bake_sixway_density");
    id<MTLComputePipelineState> cSwProj = vfx_make_cpso(dev, lib, @"vfx_bake_sixway_project");
    id<MTLComputePipelineState> cDetail = vfx_make_cpso(dev, lib, @"vfx_bake_detail_noise");
    id<MTLComputePipelineState> cHaze   = vfx_make_cpso(dev, lib, @"vfx_bake_haze_noise");
    id<MTLComputePipelineState> cRamp   = vfx_make_cpso(dev, lib, @"vfx_bake_ramp_lut");
    if (!cCurl || !cSwDens || !cSwProj || !cDetail || !cHaze || !cRamp) {
        return false;
    }

    /* Temporary 64^3 R16Float scratch volume for 6-way smoke/dust/fire/plasma baking. */
    id<MTLTexture> swScratch = vfx_make_tex(
        dev, @"vfx.sixway_scratch", MTLTextureType3D, MTLPixelFormatR16Float,
        VFX_SIXWAY_VOL_RES, VFX_SIXWAY_VOL_RES, VFX_SIXWAY_VOL_RES, 1u, false,
        MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, true);
    if (!swScratch) return false;

    /* Staging buffers for height_tex (512^2 R32F), biome_tex (256^2 RGBA8), and zero ripple. */
    const NSUInteger hBytes = (NSUInteger)VFX_HEIGHT_RES * VFX_HEIGHT_RES * sizeof(float);
    const NSUInteger bBytes = (NSUInteger)VFX_BIOME_RES * VFX_BIOME_RES * 4u;
    const NSUInteger rBytes = (NSUInteger)VFX_RIPPLE_RES * VFX_RIPPLE_RES * 4u; /* RG16Float */

    id<MTLBuffer> hStage = [dev newBufferWithLength:hBytes options:MTLResourceStorageModeShared];
    id<MTLBuffer> bStage = [dev newBufferWithLength:bBytes options:MTLResourceStorageModeShared];
    id<MTLBuffer> rStage = [dev newBufferWithLength:rBytes options:MTLResourceStorageModeShared];
    if (!hStage || !bStage || !rStage) return false;

    if (desc->heightData) {
        memcpy(hStage.contents, desc->heightData, hBytes);
    } else if (desc->heightFn) {
        float *dst = (float *)hStage.contents;
        const float span = 2.0f * VFX_HEIGHT_HALF_M;
        const float inv  = 1.0f / (float)VFX_HEIGHT_RES;
        for (uint32_t iz = 0u; iz < VFX_HEIGHT_RES; ++iz) {
            float z = -VFX_HEIGHT_HALF_M + ((float)iz + 0.5f) * inv * span;
            for (uint32_t ix = 0u; ix < VFX_HEIGHT_RES; ++ix) {
                float x = -VFX_HEIGHT_HALF_M + ((float)ix + 0.5f) * inv * span;
                dst[iz * VFX_HEIGHT_RES + ix] = desc->heightFn(x, z);
            }
        }
    } else {
        memset(hStage.contents, 0, hBytes);
    }

    if (desc->biomeData) {
        memcpy(bStage.contents, desc->biomeData, bBytes);
    } else {
        memset(bStage.contents, 0, bBytes);
    }
    memset(rStage.contents, 0, rBytes);

    id<MTLCommandBuffer> cb = [s->queue commandBuffer];
    if (!cb) return false;
    cb.label = @"vfx.startup_bake_init";
    id<MTLFence> fInit = [dev newFence];

    /* 1. Upload height/biome, zero ripple_tex[0..1] and key control/aux buffers. */
    {
        id<MTLBlitCommandEncoder> bl = [cb blitCommandEncoder];
        bl.label = @"vfx.startup.upload_zero";
        [bl copyFromBuffer:hStage sourceOffset:0
         sourceBytesPerRow:VFX_HEIGHT_RES * sizeof(float)
       sourceBytesPerImage:hBytes
                sourceSize:MTLSizeMake(VFX_HEIGHT_RES, VFX_HEIGHT_RES, 1u)
                 toTexture:s->heightTex destinationSlice:0 destinationLevel:0
         destinationOrigin:MTLOriginMake(0, 0, 0)];
        [bl copyFromBuffer:bStage sourceOffset:0
         sourceBytesPerRow:VFX_BIOME_RES * 4u
       sourceBytesPerImage:bBytes
                sourceSize:MTLSizeMake(VFX_BIOME_RES, VFX_BIOME_RES, 1u)
                 toTexture:s->biomeTex destinationSlice:0 destinationLevel:0
         destinationOrigin:MTLOriginMake(0, 0, 0)];
        for (uint32_t i = 0u; i < 2u; ++i) {
            [bl copyFromBuffer:rStage sourceOffset:0
             sourceBytesPerRow:VFX_RIPPLE_RES * 4u
           sourceBytesPerImage:rBytes
                    sourceSize:MTLSizeMake(VFX_RIPPLE_RES, VFX_RIPPLE_RES, 1u)
                     toTexture:s->rippleTex[i] destinationSlice:0 destinationLevel:0
             destinationOrigin:MTLOriginMake(0, 0, 0)];
        }
        id<MTLBuffer> zeroBufs[] = {
            s->ctrlsBuf, s->evtQuotasBuf, s->indirectBuf, s->emitPlanBuf,
            s->deathPlanBuf, s->quadCntsBuf, s->clusterBuf, s->rippleImpBuf,
            s->radixHistBuf, s->a1Buf, s->a4Buf, s->a5HdrBuf, s->a5BoltBuf,
        };
        for (size_t i = 0u; i < sizeof(zeroBufs) / sizeof(zeroBufs[0]); ++i) {
            [bl fillBuffer:zeroBufs[i] range:NSMakeRange(0, zeroBufs[i].length) value:0];
        }
        [bl updateFence:fInit];
        [bl endEncoding];
    }

    /* 2. Bake procedural textures & run vfx_init_pools. */
    {
        id<MTLComputeCommandEncoder> ce =
            [cb computeCommandEncoderWithDispatchType:MTLDispatchTypeConcurrent];
        ce.label = @"vfx.startup.bake_and_init";
        [ce waitForFence:fInit];

        [ce setComputePipelineState:cCurl];
        [ce setTexture:s->curl3dTex atIndex:VFX_T_SRC];
        vfx_dispatch_3d(ce, VFX_CURL_RES, VFX_CURL_RES, VFX_CURL_RES, 8u, 8u, 4u);

        [ce setComputePipelineState:cDetail];
        [ce setTexture:s->detailTex atIndex:VFX_T_SRC];
        vfx_dispatch_2d(ce, VFX_DETAIL_RES, VFX_DETAIL_RES, 16u, 16u);

        [ce setComputePipelineState:cHaze];
        [ce setTexture:s->hazeTex atIndex:VFX_T_SRC];
        vfx_dispatch_2d(ce, VFX_HAZE_RES, VFX_HAZE_RES, 16u, 16u);

        [ce setComputePipelineState:cRamp];
        [ce setTexture:s->rampTex atIndex:VFX_T_SRC];
        vfx_dispatch_2d(ce, VFX_RAMP_W, VFX_RAMP_H, 64u, 4u);

        /* Initialize GPU pools concurrently with independent texture bakes. */
        VfxFrameGpu initFg;
        memset(&initFg, 0, sizeof(initFg));
        initFg.width     = s->width;
        initFg.height    = s->height;
        initFg.half_w    = s->halfW;
        initFg.half_h    = s->halfH;
        initFg.tiles_x   = s->tilesX;
        initFg.tiles_y   = s->tilesY;
        initFg.a1_cap    = s->a1Cap;
        initFg.a0_count  = s->showcaseMode ? VFX_A0_MAX_COUNT : VFX_A0_DEFAULT_COUNT;
        initFg.budget_q  = 1.0f;
        initFg.orrery_cx = VFX_ORRERY_CX;
        initFg.orrery_cy = VFX_ORRERY_CY;
        initFg.orrery_cz = VFX_ORRERY_CZ;
        initFg.near_z    = VFX_NEAR_Z;
        initFg.far_z     = VFX_FAR_Z;
        initFg.flags     = s->showcaseMode ? VFX_FRAME_SHOWCASE : 0u;
        vfx_encode_init_pools(s, ce, &initFg);

        /* 32-slice 6-way atlas (4 archetypes x 8 looping frames) reusing 64^3 scratch. */
        for (uint32_t arch = 0u; arch < VFX_SIXWAY_ARCHS; ++arch) {
            for (uint32_t fr = 0u; fr < VFX_SIXWAY_FRAMES; ++fr) {
                uint32_t slice = arch * VFX_SIXWAY_FRAMES + fr;
                VfxBakeParams bp = { slice, arch, fr, 0xB46E0000u ^ (arch * 997u + fr * 31u) };

                [ce memoryBarrierWithScope:MTLBarrierScopeTextures];
                [ce setComputePipelineState:cSwDens];
                [ce setBytes:&bp length:sizeof(bp) atIndex:VFX_B_PARAMS];
                [ce setTexture:swScratch atIndex:VFX_T_SRC];
                vfx_dispatch_3d(ce, VFX_SIXWAY_VOL_RES, VFX_SIXWAY_VOL_RES, VFX_SIXWAY_VOL_RES, 8u, 8u, 4u);

                [ce memoryBarrierWithScope:MTLBarrierScopeTextures];
                [ce setComputePipelineState:cSwProj];
                [ce setBytes:&bp length:sizeof(bp) atIndex:VFX_B_PARAMS];
                [ce setTexture:swScratch       atIndex:VFX_T_SRC];
                [ce setTexture:s->sixwayPosTex atIndex:VFX_T_DST0];
                [ce setTexture:s->sixwayNegTex atIndex:VFX_T_DST1];
                [ce setSamplerState:s->smp[VFX_S_LINEAR_CLAMP] atIndex:VFX_S_LINEAR_CLAMP];
                vfx_dispatch_2d(ce, VFX_SIXWAY_RES, VFX_SIXWAY_RES, 16u, 16u);
            }
        }

        [ce updateFence:fInit];
        [ce endEncoding];
    }

    /* 3. Generate mipmaps for sixway_pos, sixway_neg, and detail_noise. */
    {
        id<MTLBlitCommandEncoder> bl = [cb blitCommandEncoder];
        bl.label = @"vfx.startup.mipmaps";
        [bl waitForFence:fInit];
        [bl generateMipmapsForTexture:s->sixwayPosTex];
        [bl generateMipmapsForTexture:s->sixwayNegTex];
        [bl generateMipmapsForTexture:s->detailTex];
        [bl endEncoding];
    }

    /* 4. Clear 1x1 fallback dummy shadow texture to depth = 1.0. */
    {
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.depthAttachment.texture = s->dummyShadowTex;
        rp.depthAttachment.loadAction = MTLLoadActionClear;
        rp.depthAttachment.storeAction = MTLStoreActionStore;
        rp.depthAttachment.clearDepth = 1.0;
        id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
        re.label = @"vfx.startup.clear_dummy_shadow";
        [re endEncoding];
    }

    [cb commit];
    [cb waitUntilCompleted];
    if (cb.status == MTLCommandBufferStatusError) {
        NSLog(@"[vfx_mac] ERROR: startup bake/init command buffer failed: %@", cb.error);
        return false;
    }
    return true;
}

/* ============================================================================
 * 5. Public Lifecycle, Resize, Ring & Governor API
 * ============================================================================ */

VfxSystem *vfx_create(const VfxInitDesc *desc) {
    if (!desc || !desc->device || !desc->queue || !desc->vfxLib) {
        NSLog(@"[vfx_mac] ERROR: vfx_create requires non-nil device, queue, and vfxLib");
        return NULL;
    }

    @autoreleasepool {
        VfxStateObj *s = [[VfxStateObj alloc] init];
        s->dev          = desc->device;
        s->queue        = desc->queue;
        s->lib          = desc->vfxLib;
        s->colorFmt     = (desc->colorFormat  != MTLPixelFormatInvalid) ? desc->colorFormat  : MTLPixelFormatRGBA16Float;
        s->depthFmt     = (desc->depthFormat  != MTLPixelFormatInvalid) ? desc->depthFormat  : MTLPixelFormatDepth32Float;
        s->shadowFmt    = (desc->shadowFormat != MTLPixelFormatInvalid) ? desc->shadowFormat : MTLPixelFormatDepth16Unorm;
        s->sampleCount  = (desc->sampleCount > 0u) ? desc->sampleCount : 4u;
        s->showcaseMode = desc->showcaseMode;
        s->enableBloom  = desc->enableBloom;

        uint32_t cap = (desc->a1Cap == 0u) ? VFX_A1_CAP : desc->a1Cap;
        if (cap > VFX_A1_MAX_CAP) cap = VFX_A1_MAX_CAP;
        if (cap < 2u) cap = 2u;
        cap &= ~1u; /* even for 50/50 ambient/burst sub-ring split */
        s->a1Cap = cap;

        s->govLock   = OS_UNFAIR_LOCK_INIT;
        s->govInit   = false;
        s->govEmaMs  = 0.0f;
        s->govLastMs = 0.0f;
        s->govQ      = 1.0f;
        s->govHold   = 0u;
        s->govWarmup = 15u;

        s->fPre     = [s->dev newFence];
        s->fSplat   = [s->dev newFence];
        s->fHalf    = [s->dev newFence];
        s->fDistort = [s->dev newFence];
        s->fResolve = [s->dev newFence];
        s->fBloom   = [s->dev newFence];
        s->fPost    = [s->dev newFence];
        s->fUpload  = [s->dev newFence];
        for (uint32_t r = 0u; r < VFX_RETIRE_FRAMES; ++r) {
            s->retiredBufs[r] = [[NSMutableArray alloc] init];
        }
        s->retireCursor = 0u;
        s->heightDirty  = false;
        if (!s->fPre || !s->fSplat || !s->fHalf || !s->fDistort ||
            !s->fResolve || !s->fBloom || !s->fPost || !s->fUpload) {
            NSLog(@"[vfx_mac] ERROR: failed to create MTLFences");
            return NULL;
        }

        if (!orrery_mesh_build(s->dev, &s->meshBank)) return NULL;
        if (!vfx_build_samplers_and_ds(s)) return NULL;
        if (!vfx_build_psos(s)) return NULL;
        if (!vfx_alloc_pools(s, desc)) return NULL;
        if (!vfx_alloc_static_textures(s)) return NULL;

        VfxSystem *sys = (VfxSystem *)calloc(1u, sizeof(VfxSystem));
        if (!sys) return NULL;
        sys->obj = (__bridge_retained void *)s;

        uint32_t initW = (desc->width  > 0u) ? desc->width  : VFX_DEFAULT_MAX_W;
        uint32_t initH = (desc->height > 0u) ? desc->height : VFX_DEFAULT_MAX_H;
        if (!vfx_resize(sys, initW, initH) || !vfx_run_startup_bake_and_init(s, desc)) {
            vfx_destroy(sys);
            return NULL;
        }

        for (uint32_t i = 0u; i < VFX_RING_SLOTS; ++i) {
            s->slotA2Out[i]     = s->a2Buf[0];
            s->slotRippleTex[i] = s->rippleTex[0];
        }
        return sys;
    }
}

void vfx_destroy(VfxSystem *vfx) {
    if (!vfx) return;
    if (vfx->obj) {
        VfxStateObj *s = (__bridge_transfer VfxStateObj *)vfx->obj;
        vfx->obj = NULL;
        (void)s; /* released by ARC */
    }
    free(vfx);
}

bool vfx_resize(VfxSystem *vfx, uint32_t width, uint32_t height) {
    VfxStateObj *s = vfx_impl(vfx);
    if (!s || width == 0u || height == 0u) return false;
    if (s->width == width && s->height == height && s->splatBuf != nil) {
        return true;
    }

    @autoreleasepool {
        id<MTLDevice> dev = s->dev;
        uint32_t hw = vfx_u32_max(1u, (width  + 1u) / 2u);
        uint32_t hh = vfx_u32_max(1u, (height + 1u) / 2u);
        uint32_t tx = (width  + VFX_TILE_SIZE - 1u) / VFX_TILE_SIZE;
        uint32_t ty = (height + VFX_TILE_SIZE - 1u) / VFX_TILE_SIZE;

        NSUInteger splatBytes = (NSUInteger)width * (NSUInteger)height * 2u * sizeof(uint32_t);
        NSUInteger hotBytes   = (NSUInteger)tx * (NSUInteger)ty;
        if (hotBytes < 256u) hotBytes = 256u;

        id<MTLBuffer> splat   = [dev newBufferWithLength:splatBytes options:kPrivUntracked];
        id<MTLBuffer> hot0    = [dev newBufferWithLength:hotBytes   options:kPrivUntracked];
        id<MTLBuffer> hot1    = [dev newBufferWithLength:hotBytes   options:kPrivUntracked];
        id<MTLBuffer> hotCurr = [dev newBufferWithLength:hotBytes   options:kPrivUntracked];
        if (!splat || !hot0 || !hot1 || !hotCurr) {
            NSLog(@"[vfx_mac] ERROR: vfx_resize(%ux%u) buffer allocation failed", width, height);
            return false;
        }
        splat.label   = @"vfx.splat_buf";
        hot0.label    = @"vfx.hot_tile.0";
        hot1.label    = @"vfx.hot_tile.1";
        hotCurr.label = @"vfx.hot_tile.curr";

        const MTLTextureUsage kRW = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        const MTLTextureUsage kRT = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;

        id<MTLTexture> linZ  = vfx_make_tex(dev, @"vfx.half_lin_z",  MTLTextureType2D, MTLPixelFormatR16Float,    hw, hh, 1u, 1u, false, kRW, true);
        id<MTLTexture> ssdcZ = vfx_make_tex(dev, @"vfx.half_ssdc_z", MTLTextureType2D, MTLPixelFormatR32Float,    hw, hh, 1u, 1u, false, kRW, true);
        id<MTLTexture> hfx   = vfx_make_tex(dev, @"vfx.half_fx",     MTLTextureType2D, MTLPixelFormatRGBA16Float, hw, hh, 1u, 1u, false, kRT, true);
        id<MTLTexture> dist  = vfx_make_tex(dev, @"vfx.distort_tex", MTLTextureType2D, MTLPixelFormatRGBA16Float, hw, hh, 1u, 1u, false, kRT, true);
        if (!linZ || !ssdcZ || !hfx || !dist) return false;

        id<MTLTexture> bloom[VFX_BLOOM_MIPS] = { nil };
        if (s->enableBloom) {
            uint32_t bw = hw, bh = hh;
            for (uint32_t i = 0u; i < VFX_BLOOM_MIPS; ++i) {
                NSString *lbl = [NSString stringWithFormat:@"vfx.bloom.%u", i];
                bloom[i] = vfx_make_tex(dev, lbl, MTLTextureType2D, MTLPixelFormatRG11B10Float,
                                        bw, bh, 1u, 1u, false, kRT, true);
                if (!bloom[i]) return false;
                bw = vfx_u32_max(1u, bw >> 1u);
                bh = vfx_u32_max(1u, bh >> 1u);
            }
        }

        /* Clear splatBuf & hotTile buffers to 0, halfSsdcZ to VFX_FAR_Z, distortTex to (0,0,0,1000). */
        NSUInteger ssdcBytes = (NSUInteger)hw * (NSUInteger)hh * sizeof(float);
        id<MTLBuffer> ssdcStage = [dev newBufferWithLength:ssdcBytes options:MTLResourceStorageModeShared];
        if (!ssdcStage) return false;
        float *sp = (float *)ssdcStage.contents;
        NSUInteger ssdcCount = (NSUInteger)hw * (NSUInteger)hh;
        for (NSUInteger i = 0u; i < ssdcCount; ++i) sp[i] = VFX_FAR_Z;

        id<MTLCommandBuffer> cb = [s->queue commandBuffer];
        if (!cb) return false;
        cb.label = @"vfx.resize_clear";
        {
            id<MTLBlitCommandEncoder> bl = [cb blitCommandEncoder];
            [bl fillBuffer:splat   range:NSMakeRange(0, splatBytes) value:0];
            [bl fillBuffer:hot0    range:NSMakeRange(0, hotBytes)   value:0];
            [bl fillBuffer:hot1    range:NSMakeRange(0, hotBytes)   value:0];
            [bl fillBuffer:hotCurr range:NSMakeRange(0, hotBytes)   value:0];
            [bl copyFromBuffer:ssdcStage sourceOffset:0
             sourceBytesPerRow:(NSUInteger)hw * sizeof(float)
           sourceBytesPerImage:ssdcBytes
                    sourceSize:MTLSizeMake(hw, hh, 1u)
                     toTexture:ssdcZ destinationSlice:0 destinationLevel:0
             destinationOrigin:MTLOriginMake(0, 0, 0)];
            [bl endEncoding];
        }
        {
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = dist;
            rp.colorAttachments[0].loadAction = MTLLoadActionClear;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            rp.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1000.0);
            id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
            [re endEncoding];
        }
        [cb commit];
        [cb waitUntilCompleted];
        if (cb.status == MTLCommandBufferStatusError) {
            NSLog(@"[vfx_mac] ERROR: vfx_resize clear failed: %@", cb.error);
            return false;
        }

        s->width        = width;
        s->height       = height;
        s->halfW        = hw;
        s->halfH        = hh;
        s->tilesX       = tx;
        s->tilesY       = ty;
        s->splatBuf     = splat;
        s->hotTile[0]   = hot0;
        s->hotTile[1]   = hot1;
        s->hotTileCurr  = hotCurr;
        s->halfLinZTex  = linZ;
        s->halfSsdcZTex = ssdcZ;
        s->halfFxTex    = hfx;
        s->distortTex   = dist;
        for (uint32_t i = 0u; i < VFX_BLOOM_MIPS; ++i) s->bloomTex[i] = bloom[i];
        s->hotPing      = 0u;
        s->hasPrevPost  = false;
        s->hasPrevInvVp = false;
        os_unfair_lock_lock(&s->govLock);
        if (s->govWarmup < 6u) s->govWarmup = 6u;
        s->govHold = 0u;
        os_unfair_lock_unlock(&s->govLock);
        return true;
    }
}

VfxBatch *vfx_begin_slot(VfxSystem *vfx, uint32_t slot) {
    VfxStateObj *s = vfx_impl(vfx);
    if (!s || slot >= VFX_RING_SLOTS) return NULL;
    uint8_t *base = (uint8_t *)s->batchRingBuf.contents;
    return (VfxBatch *)(void *)(base + (size_t)slot * VFX_BATCH_STRIDE);
}

bool vfx_read_stats(const VfxSystem *vfx, uint32_t slot, VfxStats *out) {
    VfxStateObj *s = vfx_impl(vfx);
    if (!s || !out || slot >= VFX_RING_SLOTS || !s->slotSubmitted[slot]) {
        return false;
    }
    const uint8_t *base = (const uint8_t *)s->statsRingBuf.contents;
    memcpy(out, base + (size_t)slot * VFX_STATS_STRIDE, sizeof(VfxStats));
    if (out->vfx_gpu_ms <= 0.0f) {
        os_unfair_lock_lock(&s->govLock);
        out->vfx_gpu_ms = s->govLastMs;
        os_unfair_lock_unlock(&s->govLock);
    }
    s->lastActiveA3 = vfx_u32_min(out->active_a3, VFX_A3_CAP);
    return true;
}

float vfx_update_governor(VfxSystem *vfx, float gpu_ms) {
    VfxStateObj *s = vfx_impl(vfx);
    if (!s) return 1.0f;

    os_unfair_lock_lock(&s->govLock);
    if (isfinite(gpu_ms) && gpu_ms > 0.0f) {
        s->govLastMs = gpu_ms;
        if (s->govWarmup > 0u) {
            /* Ignore initial/post-resize/post-reset warmup spikes so budget_q stays 1.0. */
            s->govWarmup--;
            float wq = s->govQ;
            os_unfair_lock_unlock(&s->govLock);
            return wq;
        }
        /* Clamp single-frame transient spikes before feeding the EMA. */
        float clamped_ms = fminf(gpu_ms, 12.0f);
        if (!s->govInit) {
            s->govEmaMs = fminf(clamped_ms, 6.0f);
            s->govInit  = true;
        } else {
            float sample_ms = fminf(clamped_ms, fmaxf(s->govEmaMs * 1.6f, 6.2f));
            float alpha = (sample_ms > s->govEmaMs) ? 0.30f : 0.12f;
            s->govEmaMs += alpha * (sample_ms - s->govEmaMs);
        }

        if (clamped_ms > 6.5f && s->govEmaMs > 5.8f) {
            /* Sustained panic multiplicative decrease (single-frame hitch ignored). */
            s->govQ = fmaxf(0.15f, s->govQ * 0.75f);
            s->govHold = 0u;
        } else if (s->govEmaMs > 5.5f) {
            /* Proportional multiplicative decrease toward 5.5 ms setpoint */
            float scale = fmaxf(0.80f, 5.5f / s->govEmaMs);
            s->govQ = fmaxf(0.15f, s->govQ * scale);
            s->govHold = 0u;
        } else if (s->govEmaMs < 4.8f) {
            /* Additive ramp-up after 10 consecutive frames under 4.8 ms */
            if (++s->govHold >= 10u) {
                s->govQ = fminf(1.0f, s->govQ + 0.04f);
            }
        } else {
            s->govHold = 0u;
        }
    }
    float q = s->govQ;
    os_unfair_lock_unlock(&s->govLock);
    return q;
}

static void vfx_retire_buf(VfxStateObj *s, id<MTLBuffer> buf) {
    if (!s || !buf) return;
    NSMutableArray<id<MTLBuffer>> *bin = s->retiredBufs[s->retireCursor % VFX_RETIRE_FRAMES];
    if (bin) [bin addObject:buf];
}

bool vfx_update_effect_desc(VfxSystem *vfx, uint32_t idx, const VfxEffectDesc *desc) {
    VfxStateObj *s = vfx_impl(vfx);
    if (!s || !desc || idx >= VFX_MAX_EFFECTS || !s->effectsBuf) return false;
    @autoreleasepool {
        const NSUInteger totalBytes = (NSUInteger)VFX_MAX_EFFECTS * sizeof(VfxEffectDesc);
        id<MTLBuffer> nextBuf = [s->dev newBufferWithLength:totalBytes
                                                    options:MTLResourceStorageModeShared];
        if (!nextBuf || !nextBuf.contents) return false;
        nextBuf.label = @"vfx.effects";
        memcpy(nextBuf.contents, s->effectsBuf.contents, totalBytes);
        memcpy((uint8_t *)nextBuf.contents + (size_t)idx * sizeof(VfxEffectDesc),
               desc, sizeof(VfxEffectDesc));
        vfx_retire_buf(s, s->effectsBuf);
        s->effectsBuf = nextBuf;
        s->effectPoolId[idx] = (uint8_t)(desc->pool_id & 0xFFu);
        return true;
    }
}

bool vfx_update_catalog(VfxSystem *vfx, const VfxEffectDesc *descs, uint32_t count) {
    VfxStateObj *s = vfx_impl(vfx);
    if (!s || !descs || count == 0u || !s->effectsBuf) return false;
    @autoreleasepool {
        const uint32_t n = vfx_u32_min(count, VFX_MAX_EFFECTS);
        const NSUInteger totalBytes = (NSUInteger)VFX_MAX_EFFECTS * sizeof(VfxEffectDesc);
        const size_t copyBytes = (size_t)n * sizeof(VfxEffectDesc);
        id<MTLBuffer> nextBuf = [s->dev newBufferWithLength:totalBytes
                                                    options:MTLResourceStorageModeShared];
        if (!nextBuf || !nextBuf.contents) return false;
        nextBuf.label = @"vfx.effects";
        memcpy(nextBuf.contents, descs, copyBytes);
        if (copyBytes < totalBytes) {
            memset((uint8_t *)nextBuf.contents + copyBytes, 0, totalBytes - copyBytes);
        }
        vfx_retire_buf(s, s->effectsBuf);
        s->effectsBuf = nextBuf;
        for (uint32_t i = 0u; i < n; ++i) {
            s->effectPoolId[i] = (uint8_t)(descs[i].pool_id & 0xFFu);
        }
        if (n < VFX_MAX_EFFECTS) {
            memset(s->effectPoolId + n, 0, (size_t)(VFX_MAX_EFFECTS - n));
        }
        return true;
    }
}

void vfx_update_heightfield(VfxSystem *vfx, const float *h512) {
    VfxStateObj *s = vfx_impl(vfx);
    if (!s || !h512 || !s->heightTex) return;
    @autoreleasepool {
        const NSUInteger hBytes = (NSUInteger)VFX_HEIGHT_RES * VFX_HEIGHT_RES * sizeof(float);
        id<MTLBuffer> stage = [s->dev newBufferWithLength:hBytes
                                                  options:MTLResourceStorageModeShared];
        if (!stage || !stage.contents) return;
        stage.label = @"vfx.height_stage";
        memcpy(stage.contents, h512, hBytes);
        s->heightStagingBuf = stage;
        s->heightDirty = true;
    }
}

void vfx_set_death_source(VfxSystem *vfx,
                          id<MTLBuffer> deathEventsBuf,
                          id<MTLBuffer> deathCountBuf) {
    VfxStateObj *s = vfx_impl(vfx);
    if (!s) return;
    if (deathEventsBuf && deathCountBuf) {
        s->deathEventsBuf = deathEventsBuf;
        s->deathCountBuf  = deathCountBuf;
    } else {
        s->deathEventsBuf = nil;
        s->deathCountBuf  = nil;
    }
}

VfxOutputs vfx_get_outputs(const VfxSystem *vfx, uint32_t slot) {
    VfxOutputs o;
    memset(&o, 0, sizeof(o));
    VfxStateObj *s = vfx_impl(vfx);
    if (!s || slot >= VFX_RING_SLOTS) return o;

    o.clusterBuf  = s->clusterBuf;
    o.lightBuf    = s->batchRingBuf;
    o.lightOffset = slot * VFX_BATCH_STRIDE + (uint32_t)offsetof(VfxBatch, lights);
    o.lightCount  = s->slotLightCount[slot];
    o.rippleTex   = s->slotRippleTex[slot] ?: s->rippleTex[s->ripplePing];
    o.distortTex  = s->distortTex;
    o.hasDistort  = s->slotHasDistort[slot];
    o.halfFxTex   = s->halfFxTex;
    o.halfLinZTex = s->halfLinZTex;
    o.heightTex   = s->heightTex;
    o.bloomTex    = s->enableBloom ? s->bloomTex[0] : nil;
    o.orreryState = s->slotOrrery[slot];
    return o;
}

/* ============================================================================
 * 6. Per-Frame Uniform Preparation & Scissor Helper
 * ============================================================================ */

static void vfx_fill_frame_and_cull(VfxStateObj *s, uint32_t slot,
                                    const VfxFrameGpu *inFrame,
                                    const VfxBatch *batch,
                                    bool hasDeathSrc,
                                    VfxFrameGpu *outFg,
                                    VfxCullUniforms *outCull) {
    os_unfair_lock_lock(&s->govLock);
    float q = s->govQ;
    os_unfair_lock_unlock(&s->govLock);

    VfxFrameGpu fg = *inFrame;
    fg.width   = s->width;
    fg.height  = s->height;
    fg.half_w  = s->halfW;
    fg.half_h  = s->halfH;
    fg.tiles_x = s->tilesX;
    fg.tiles_y = s->tilesY;
    fg.a1_cap  = s->a1Cap;
    if (fg.near_z <= 0.0f) fg.near_z = VFX_NEAR_Z;
    if (fg.far_z  <= fg.near_z) fg.far_z = VFX_FAR_Z;
    if (fg.orrery_cx == 0.0f && fg.orrery_cy == 0.0f && fg.orrery_cz == 0.0f) {
        fg.orrery_cx = (batch->orrery.core_scale > 0.0f) ? batch->orrery.cx : VFX_ORRERY_CX;
        fg.orrery_cy = (batch->orrery.core_scale > 0.0f) ? batch->orrery.cy : VFX_ORRERY_CY;
        fg.orrery_cz = (batch->orrery.core_scale > 0.0f) ? batch->orrery.cz : VFX_ORRERY_CZ;
    }
    fg.budget_q = (fg.budget_q > 0.0f) ? fminf(fg.budget_q, q) : q;

    if ((fg.flags & VFX_FRAME_HAS_PREV_VP) == 0u && s->hasPrevInvVp) {
        memcpy(fg.prev_inv_view_proj, s->prevInvVp, sizeof(s->prevInvVp));
        fg.flags |= VFX_FRAME_HAS_PREV_VP;
    }
    memcpy(s->prevInvVp, fg.inv_view_proj, sizeof(s->prevInvVp));
    s->hasPrevInvVp = true;

    if (hasDeathSrc) fg.flags |= VFX_FRAME_HAS_DEATH_SRC;
    else             fg.flags &= ~VFX_FRAME_HAS_DEATH_SRC;
    if (s->showcaseMode || (batch->header.flags & VFX_HDR_SHOWCASE)) {
        fg.flags |= VFX_FRAME_SHOWCASE;
    }
    if (s->enableBloom) fg.flags |= VFX_FRAME_BLOOM_ENABLE;
    if (s->width >= 2560u || s->height >= 1440u) {
        fg.flags |= VFX_FRAME_HALF_Z_SPLAT;
    }

    /* Distance- and governor-scaled A0 count (SYNTHESIS.md §7 & §8). */
    if (fg.a0_count == 0u) {
        float dx = fg.cam_x - fg.orrery_cx;
        float dy = fg.cam_y - fg.orrery_cy;
        float dz = fg.cam_z - fg.orrery_cz;
        float dist = sqrtf(dx * dx + dy * dy + dz * dz);
        float nearT = vfx_clampf((75.0f - dist) / 30.0f, 0.0f, 1.0f);
        if ((fg.flags & VFX_FRAME_SHOWCASE) || batch->orrery.flash_env > 0.1f) {
            nearT = 1.0f;
        }
        float hi = vfx_lerpf((float)VFX_A0_DEFAULT_COUNT, (float)VFX_A0_MAX_COUNT, nearT);
        float cnt = vfx_lerpf((float)VFX_A0_MIN_COUNT, hi, fg.budget_q);
        fg.a0_count = (uint32_t)cnt;
    } else {
        fg.a0_count = vfx_u32_min(fg.a0_count, VFX_A0_MAX_COUNT);
    }

    /* Column-major proj_mat: p00=[0], p11=[5], p22=[10], p32=[14]. */
    float p00 = fabsf(fg.proj_mat[0]);
    float p11 = fabsf(fg.proj_mat[5]);
    float p22 = fg.proj_mat[10];
    float p32 = fg.proj_mat[14];
    if (p11 < 1e-5f && fg.fov_rad > 0.05f) {
        p11 = 1.0f / tanf(0.5f * fg.fov_rad);
        float asp = (fg.aspect > 1e-4f) ? fg.aspect : ((float)s->width / (float)s->height);
        p00 = p11 / asp;
    }

    VfxCullUniforms cu;
    cu.frustum[0] = p00;
    cu.frustum[1] = p11;
    cu.frustum[2] = sqrtf(1.0f + p00 * p00);
    cu.frustum[3] = sqrtf(1.0f + p11 * p11);

    cu.depth_proj[0] = -p22;
    cu.depth_proj[1] = p32;
    cu.depth_proj[2] = fg.near_z;
    cu.depth_proj[3] = fg.far_z;

    cu.lod_px[0] = 0.5f * (float)s->height * p11; /* K_px: r_px = r_m * K_px / z */
    cu.lod_px[1] = vfx_lerpf(0.60f, 0.25f, fg.budget_q);
    cu.lod_px[2] = VFX_SPLAT_QUAD_HANDOFF_PX;
    cu.lod_px[3] = vfx_lerpf(120.0f, 200.0f, fg.budget_q);

    cu.fade_gov[0] = 600.0f;
    cu.fade_gov[1] = 0.60f;
    cu.fade_gov[2] = 2.00f;
    cu.fade_gov[3] = vfx_lerpf(0.45f, 1.00f, fg.budget_q);

    double areaPx = (double)vfx_lerpf(3.0f, 6.0f, fg.budget_q) * (double)s->width * (double)s->height;
    cu.caps[0] = VFX_QUAD_REF_CAP;
    cu.caps[1] = (uint32_t)(areaPx / 256.0 + 0.5);
    cu.caps[2] = s->width;
    cu.caps[3] = s->height;

    *outFg   = fg;
    *outCull = cu;

    uint8_t *fDst = (uint8_t *)s->frameRingBuf.contents + (size_t)slot * VFX_FRAME_STRIDE;
    uint8_t *cDst = (uint8_t *)s->cullRingBuf.contents  + (size_t)slot * VFX_CULL_STRIDE;
    memcpy(fDst, &fg, sizeof(fg));
    memcpy(cDst, &cu, sizeof(cu));
}

/* Projects a world-space bounding sphere around the Orrery into a half-res scissor rect.
 * Returns false if completely behind the camera or outside the viewport. */
static bool vfx_orrery_godray_scissor(const VfxFrameGpu *fg, float radius,
                                      uint32_t vpW, uint32_t vpH,
                                      MTLScissorRect *outRect) {
    const float *m = fg->view_proj;
    float cx = fg->orrery_cx, cy = fg->orrery_cy, cz = fg->orrery_cz;
    float minX =  1e9f, maxX = -1e9f, minY =  1e9f, maxY = -1e9f;
    uint32_t inFront = 0u;

    for (uint32_t c = 0u; c < 8u; ++c) {
        float x = cx + ((c & 1u) ? radius : -radius);
        float y = cy + ((c & 2u) ? radius : -radius);
        float z = cz + ((c & 4u) ? radius : -radius);
        float px = m[0] * x + m[4] * y + m[8]  * z + m[12];
        float py = m[1] * x + m[5] * y + m[9]  * z + m[13];
        float pw = m[3] * x + m[7] * y + m[11] * z + m[15];
        if (pw <= 0.1f) {
            continue;
        }
        ++inFront;
        float invW = 1.0f / pw;
        float u = px * invW * 0.5f + 0.5f;
        float v = 0.5f - py * invW * 0.5f;
        if (u < minX) minX = u;
        if (u > maxX) maxX = u;
        if (v < minY) minY = v;
        if (v > maxY) maxY = v;
    }

    if (inFront == 0u) return false;
    if (inFront < 8u) {
        /* Straddling near plane: conservatively cover full half-res viewport. */
        *outRect = (MTLScissorRect){ 0u, 0u, vpW, vpH };
        return true;
    }
    if (maxX <= 0.0f || minX >= 1.0f || maxY <= 0.0f || minY >= 1.0f) {
        return false;
    }

    uint32_t x0 = (uint32_t)floorf(vfx_clampf(minX, 0.0f, 1.0f) * (float)vpW);
    uint32_t y0 = (uint32_t)floorf(vfx_clampf(minY, 0.0f, 1.0f) * (float)vpH);
    uint32_t x1 = (uint32_t)ceilf(vfx_clampf(maxX, 0.0f, 1.0f) * (float)vpW);
    uint32_t y1 = (uint32_t)ceilf(vfx_clampf(maxY, 0.0f, 1.0f) * (float)vpH);
    if (x1 > vpW) x1 = vpW;
    if (y1 > vpH) y1 = vpH;
    if (x1 <= x0 || y1 <= y0) return false;

    *outRect = (MTLScissorRect){ x0, y0, x1 - x0, y1 - y0 };
    return true;
}

/* ============================================================================
 * 7. P0 — Pre-Scene Concurrent Compute (vfx_encode_pre)
 * ============================================================================ */

void vfx_encode_pre(VfxSystem *vfx,
                    id<MTLCommandBuffer> cb,
                    uint32_t slot,
                    const VfxFrameGpu *frame,
                    id<MTLFence> waitFence,
                    id<MTLFence> updateFence) {
    VfxStateObj *s = vfx_impl(vfx);
    if (!s || !cb || !frame || slot >= VFX_RING_SLOTS) return;

    /* Advance 4-frame deferred buffer retirement ring (3 in-flight CBs safe). */
    s->retireCursor = (s->retireCursor + 1u) % VFX_RETIRE_FRAMES;
    [s->retiredBufs[s->retireCursor] removeAllObjects];

    const NSUInteger batchOff = (NSUInteger)slot * VFX_BATCH_STRIDE;
    const NSUInteger frameOff = (NSUInteger)slot * VFX_FRAME_STRIDE;
    const NSUInteger cullOff  = (NSUInteger)slot * VFX_CULL_STRIDE;
    const NSUInteger statsOff = (NSUInteger)slot * VFX_STATS_STRIDE;

    const VfxBatch *batch = (const VfxBatch *)(const void *)((const uint8_t *)s->batchRingBuf.contents + batchOff);
    const bool hasDeathSrc = (s->deathEventsBuf != nil && s->deathCountBuf != nil);
    const bool doReset = ((batch->header.flags & VFX_HDR_RESET) != 0u) ||
                         ((frame->flags & VFX_FRAME_RESET) != 0u);

    /* Opportunistically refresh lastActiveA3 from this slot's completed previous stats. */
    if (s->slotSubmitted[slot]) {
        const VfxStats *prevSt = (const VfxStats *)(const void *)((const uint8_t *)s->statsRingBuf.contents + statsOff);
        s->lastActiveA3 = vfx_u32_min(prevSt->active_a3, VFX_A3_CAP);
    }

    /* Count A3 CPU spawns in this batch for conservative bitonic vs. radix selection. */
    uint32_t cmdCount = vfx_u32_min(batch->header.cmd_count, VFX_MAX_CMDS);
    uint32_t a3Spawn = 0u;
    for (uint32_t i = 0u; i < cmdCount; ++i) {
        uint32_t fx = vfx_cmd_effect_id(batch->cmds[i].meta);
        if (fx < VFX_MAX_EFFECTS && s->effectPoolId[fx] == VFX_POOL_A3) {
            uint32_t c = batch->cmds[i].count;
            a3Spawn = (a3Spawn + c < VFX_A3_CAP) ? (a3Spawn + c) : VFX_A3_CAP;
        }
    }
    s->recentA3Spawn[slot] = a3Spawn;
    uint32_t a3Upper = s->lastActiveA3;
    for (uint32_t i = 0u; i < VFX_RING_SLOTS; ++i) a3Upper += s->recentA3Spawn[i];

    VfxFrameGpu fg;
    VfxCullUniforms cu;
    vfx_fill_frame_and_cull(s, slot, frame, batch, hasDeathSrc, &fg, &cu);

    if (doReset) {
        s->a2Ping = 0u;
        s->a3Ping = 0u;
        s->ripplePing = 0u;
        s->lastActiveA3 = 0u;
        a3Upper = a3Spawn;
        os_unfair_lock_lock(&s->govLock);
        if (s->govWarmup < 6u) s->govWarmup = 6u;
        s->govInit = false;
        s->govHold = 0u;
        os_unfair_lock_unlock(&s->govLock);
    }

    id<MTLBuffer>  a2In      = s->a2Buf[s->a2Ping];
    id<MTLBuffer>  a2Out     = s->a2Buf[s->a2Ping ^ 1u];
    id<MTLBuffer>  a3AliveIn = s->a3AliveBuf[s->a3Ping];
    id<MTLBuffer>  a3AliveOut= s->a3AliveBuf[s->a3Ping ^ 1u];
    id<MTLTexture> ripIn     = s->rippleTex[s->ripplePing];
    id<MTLTexture> ripOut    = s->rippleTex[s->ripplePing ^ 1u];

    /* Latch per-slot state for P1/P2/P3-P7 and vfx_get_outputs. */
    s->slotLightCount[slot]      = vfx_u32_min(batch->header.light_count, VFX_MAX_LIGHTS);
    s->slotDistCount[slot]       = vfx_u32_min(batch->header.dist_count,  VFX_MAX_DISTORTERS);
    s->slotHasDistort[slot]      = (s->slotDistCount[slot] > 0u);
    s->slotA0Count[slot]         = fg.a0_count;
    s->slotA2Out[slot]           = a2Out;
    s->slotRippleTex[slot]       = ripOut;
    s->slotOrrery[slot]          = batch->orrery;
    s->slotFrame[slot]           = fg;
    s->slotCallerFencedPre[slot] = (updateFence != nil);
    s->slotSubmitted[slot]       = true;

    bool didHeightBlit = false;
    if (s->heightDirty && s->heightStagingBuf != nil) {
        const NSUInteger hBytes = (NSUInteger)VFX_HEIGHT_RES * VFX_HEIGHT_RES * sizeof(float);
        id<MTLBlitCommandEncoder> bl = [cb blitCommandEncoder];
        bl.label = @"vfx.height_upload";
        if (waitFence)      [bl waitForFence:waitFence];
        if (s->hasPrevPost) [bl waitForFence:s->fPost];
        [bl copyFromBuffer:s->heightStagingBuf sourceOffset:0
         sourceBytesPerRow:(NSUInteger)VFX_HEIGHT_RES * sizeof(float)
       sourceBytesPerImage:hBytes
                sourceSize:MTLSizeMake(VFX_HEIGHT_RES, VFX_HEIGHT_RES, 1u)
                 toTexture:s->heightTex destinationSlice:0 destinationLevel:0
         destinationOrigin:MTLOriginMake(0, 0, 0)];
        [bl updateFence:s->fUpload];
        [bl endEncoding];
        vfx_retire_buf(s, s->heightStagingBuf);
        s->heightStagingBuf = nil;
        s->heightDirty = false;
        didHeightBlit = true;
    }

    id<MTLComputeCommandEncoder> enc =
        [cb computeCommandEncoderWithDispatchType:MTLDispatchTypeConcurrent];
    enc.label = @"vfx.P0.pre_compute";

    if (didHeightBlit) {
        [enc waitForFence:s->fUpload];
    } else {
        if (waitFence)      [enc waitForFence:waitFence];
        if (s->hasPrevPost) [enc waitForFence:s->fPost];
    }

    if (doReset) {
        vfx_encode_init_pools(s, enc, &fg);
        [enc memoryBarrierWithScope:MTLBarrierScopeBuffers];
    }

    /* Bind common persistent slots 0..3 once (re-bound only if overwritten). */
    [enc setBuffer:s->frameRingBuf offset:frameOff atIndex:VFX_B_FRAME];
    [enc setBuffer:s->batchRingBuf offset:batchOff atIndex:VFX_B_BATCH];
    [enc setBuffer:s->effectsBuf   offset:0        atIndex:VFX_B_EFFECTS];
    [enc setBuffer:s->ctrlsBuf     offset:0        atIndex:VFX_B_CTRLS];
    [enc setBuffer:s->cullRingBuf  offset:cullOff  atIndex:VFX_B_CULL];
    [enc setBuffer:s->indirectBuf  offset:0        atIndex:VFX_B_INDIRECT];
    [enc setBuffer:s->emitPlanBuf  offset:0        atIndex:VFX_B_EMIT_PLAN];
    [enc setBuffer:s->eventsBuf    offset:0        atIndex:VFX_B_EVENTS];
    [enc setBuffer:s->evtQuotasBuf offset:0        atIndex:VFX_B_EVT_QUOTAS];
    [enc setBuffer:s->statsRingBuf offset:statsOff atIndex:VFX_B_STATS];

    [enc setTexture:s->heightTex    atIndex:VFX_T_HEIGHT];
    [enc setTexture:s->curl3dTex    atIndex:VFX_T_CURL3D];
    [enc setTexture:s->halfSsdcZTex atIndex:VFX_T_HALF_SSDC_Z];
    [enc setSamplerState:s->smp[VFX_S_LINEAR_CLAMP]  atIndex:VFX_S_LINEAR_CLAMP];
    [enc setSamplerState:s->smp[VFX_S_LINEAR_REPEAT] atIndex:VFX_S_LINEAR_REPEAT];
    [enc setSamplerState:s->smp[VFX_S_POINT_CLAMP]   atIndex:VFX_S_POINT_CLAMP];

    /* ---- Stage 0: prepare || cluster_lights || step_ripples (consumes t-1 ripple_imp) ---- */
    [enc setComputePipelineState:s->cPrepare];
    [enc setBuffer:s->deathPlanBuf offset:0 atIndex:VFX_B_DEATH_PLAN];
    [enc setBuffer:s->quadCntsBuf  offset:0 atIndex:VFX_B_QUAD_CNTS];
    [enc dispatchThreadgroups:MTLSizeMake(1u, 1u, 1u)
        threadsPerThreadgroup:MTLSizeMake(vfx_clamp_tg(s->cPrepare, 256u), 1u, 1u)];

    [enc setComputePipelineState:s->cClusterLights];
    [enc setBuffer:s->clusterBuf offset:0 atIndex:VFX_B_CLUSTERS];
    vfx_dispatch_3d(enc, VFX_CLUSTER_X, VFX_CLUSTER_Y, VFX_CLUSTER_Z, 4u, 3u, 4u);

    [enc setComputePipelineState:s->cStepRipples];
    [enc setBuffer:s->rippleImpBuf offset:0 atIndex:VFX_B_RIPPLE_IMP];
    [enc setTexture:ripIn  atIndex:VFX_T_RIPPLE_IN];
    [enc setTexture:ripOut atIndex:VFX_T_RIPPLE_OUT];
    vfx_dispatch_2d(enc, VFX_RIPPLE_RES, VFX_RIPPLE_RES, 16u, 16u);

    [enc memoryBarrierWithScope:MTLBarrierScopeBuffers | MTLBarrierScopeTextures];

    /* ---- Stage 1: sim_a2 || sim_a3 || sim_a4 || sim_a5 ---- */
    [enc setComputePipelineState:s->cSimA2];
    [enc setBuffer:a2In            offset:0 atIndex:VFX_B_A2_IN];
    [enc setBuffer:a2Out           offset:0 atIndex:VFX_B_A2_OUT];
    [enc setBuffer:s->rippleImpBuf offset:0 atIndex:VFX_B_AUX];
    [enc dispatchThreadgroupsWithIndirectBuffer:s->indirectBuf
                           indirectBufferOffset:VFX_IND_DISP_SIM_A2
                          threadsPerThreadgroup:MTLSizeMake(vfx_clamp_tg(s->cSimA2, 256u), 1u, 1u)];

    [enc setComputePipelineState:s->cSimA3];
    [enc setBuffer:s->a3Buf        offset:0 atIndex:VFX_B_A3];
    [enc setBuffer:s->a3DeadBuf    offset:0 atIndex:VFX_B_A3_DEAD];
    [enc setBuffer:a3AliveIn       offset:0 atIndex:VFX_B_A3_ALIVE_IN];
    [enc setBuffer:a3AliveOut      offset:0 atIndex:VFX_B_A3_ALIVE_OUT];
    [enc setBuffer:s->a3KeysBuf[0] offset:0 atIndex:VFX_B_A3_KEYS_A];
    [enc dispatchThreadgroupsWithIndirectBuffer:s->indirectBuf
                           indirectBufferOffset:VFX_IND_DISP_SIM_A3
                          threadsPerThreadgroup:MTLSizeMake(vfx_clamp_tg(s->cSimA3, 256u), 1u, 1u)];

    [enc setComputePipelineState:s->cSimA4];
    [enc setBuffer:s->a4Buf        offset:0 atIndex:VFX_B_A4];
    [enc setBuffer:s->a4VisBuf     offset:0 atIndex:VFX_B_A4_VIS];
    [enc setBuffer:s->a4ShadowBuf  offset:0 atIndex:VFX_B_A4_SHADOW];
    [enc setBuffer:s->rippleImpBuf offset:0 atIndex:VFX_B_AUX];
    vfx_dispatch_1d(enc, s->cSimA4, VFX_A4_CAP, 256u);

    [enc setComputePipelineState:s->cSimA5];
    [enc setBuffer:s->a5HdrBuf  offset:0 atIndex:VFX_B_A5_HDRS];
    [enc setBuffer:s->a5NodeBuf offset:0 atIndex:VFX_B_A5_NODES];
    [enc setBuffer:s->a5BoltBuf offset:0 atIndex:VFX_B_A5_BOLTS];
    vfx_dispatch_1d(enc, s->cSimA5, VFX_A5_STRIPS, 64u);

    [enc memoryBarrierWithScope:MTLBarrierScopeBuffers];

    /* ---- Stage 1b: optional horde -> VFX death_plan (reserves A1/A2/A4 slices) ---- */
    if (hasDeathSrc) {
        [enc setComputePipelineState:s->cDeathPlan];
        [enc setBuffer:s->deathEventsBuf offset:0 atIndex:VFX_B_DEATH_EVTS];
        [enc setBuffer:s->deathCountBuf  offset:0 atIndex:VFX_B_DEATH_CNT];
        [enc setBuffer:s->deathPlanBuf   offset:0 atIndex:VFX_B_DEATH_PLAN];
        [enc setBuffer:s->deathPfxBuf    offset:0 atIndex:VFX_B_DEATH_PFX];
        [enc dispatchThreadgroups:MTLSizeMake(1u, 1u, 1u)
            threadsPerThreadgroup:MTLSizeMake(vfx_clamp_tg(s->cDeathPlan, 256u), 1u, 1u)];
        [enc memoryBarrierWithScope:MTLBarrierScopeBuffers];
    }

    /* ---- Stage 2: emit_p0 || death_spawn || ribbon_prep || lightning_gen ---- */
    [enc setComputePipelineState:s->cEmitP0];
    [enc setBuffer:a2Out           offset:0 atIndex:VFX_B_A2_OUT];
    [enc setBuffer:s->a3Buf        offset:0 atIndex:VFX_B_A3];
    [enc setBuffer:s->a3DeadBuf    offset:0 atIndex:VFX_B_A3_DEAD];
    [enc setBuffer:a3AliveOut      offset:0 atIndex:VFX_B_A3_ALIVE_OUT];
    [enc setBuffer:s->a3KeysBuf[0] offset:0 atIndex:VFX_B_A3_KEYS_A];
    [enc setBuffer:s->a4Buf        offset:0 atIndex:VFX_B_A4];
    [enc dispatchThreadgroupsWithIndirectBuffer:s->indirectBuf
                           indirectBufferOffset:VFX_IND_DISP_EMIT_P0
                          threadsPerThreadgroup:MTLSizeMake(vfx_clamp_tg(s->cEmitP0, 256u), 1u, 1u)];

    if (hasDeathSrc) {
        [enc setComputePipelineState:s->cDeathSpawn];
        [enc setBuffer:s->a1Buf          offset:0 atIndex:VFX_B_A1];
        [enc setBuffer:a2Out             offset:0 atIndex:VFX_B_A2_OUT];
        [enc setBuffer:s->deathEventsBuf offset:0 atIndex:VFX_B_DEATH_EVTS];
        [enc setBuffer:s->deathPlanBuf   offset:0 atIndex:VFX_B_DEATH_PLAN];
        [enc setBuffer:s->deathPfxBuf    offset:0 atIndex:VFX_B_DEATH_PFX];
        [enc setBuffer:s->a4Buf          offset:0 atIndex:VFX_B_A4];
        [enc dispatchThreadgroupsWithIndirectBuffer:s->indirectBuf
                               indirectBufferOffset:VFX_IND_DISP_DEATH
                              threadsPerThreadgroup:MTLSizeMake(vfx_clamp_tg(s->cDeathSpawn, 256u), 1u, 1u)];
    }

    [enc setComputePipelineState:s->cRibbonPrep];
    [enc setBuffer:s->a5HdrBuf    offset:0 atIndex:VFX_B_A5_HDRS];
    [enc setBuffer:s->a5NodeBuf   offset:0 atIndex:VFX_B_A5_NODES];
    [enc setBuffer:s->a5SegRefBuf offset:0 atIndex:VFX_B_A5_SEGREFS];
    [enc dispatchThreadgroups:MTLSizeMake(VFX_A5_STRIPS, 1u, 1u)
        threadsPerThreadgroup:MTLSizeMake(32u, 1u, 1u)];

    [enc setComputePipelineState:s->cLightningGen];
    [enc setBuffer:s->a5BoltBuf    offset:0 atIndex:VFX_B_A5_BOLTS];
    [enc setBuffer:s->a5BoltSegBuf offset:0 atIndex:VFX_B_A5_BOLTSEGS];
    [enc dispatchThreadgroups:MTLSizeMake(VFX_A5_BOLTS, 1u, 1u)
        threadsPerThreadgroup:MTLSizeMake(32u, 1u, 1u)];

    [enc memoryBarrierWithScope:MTLBarrierScopeBuffers];

    /* ---- Stage 3: A3 B2F sort (after emit_p0 appends new keys to a3_keys_a) ---- */
    if (a3Upper <= VFX_BITONIC_MAX && s->cSortA3Bitonic.maxTotalThreadsPerThreadgroup >= 1024u) {
        [enc setComputePipelineState:s->cSortA3Bitonic];
        [enc setBuffer:s->a3KeysBuf[0] offset:0 atIndex:VFX_B_A3_KEYS_A];
        [enc dispatchThreadgroups:MTLSizeMake(1u, 1u, 1u)
            threadsPerThreadgroup:MTLSizeMake(1024u, 1u, 1u)];
        [enc memoryBarrierWithScope:MTLBarrierScopeBuffers];
    } else {
        /* 4-pass 4-bit RTS radix sort (even pass count -> result returns to a3KeysBuf[0]). */
        for (uint32_t pass = 0u; pass < 4u; ++pass) {
            id<MTLBuffer> kIn  = s->a3KeysBuf[pass & 1u];
            id<MTLBuffer> kOut = s->a3KeysBuf[(pass & 1u) ^ 1u];
            VfxSortParams sp = { VFX_A3_CAP, pass * 4u, VFX_RADIX_MAX_TGS, 0u };

            [enc setComputePipelineState:s->cSortA3Count];
            [enc setBuffer:kIn             offset:0 atIndex:VFX_B_A3_KEYS_A];
            [enc setBuffer:s->radixHistBuf offset:0 atIndex:VFX_B_RADIX_HIST];
            [enc setBytes:&sp length:sizeof(sp)     atIndex:VFX_B_PARAMS];
            [enc dispatchThreadgroups:MTLSizeMake(VFX_RADIX_MAX_TGS, 1u, 1u)
                threadsPerThreadgroup:MTLSizeMake(VFX_RADIX_TG_SIZE, 1u, 1u)];
            [enc memoryBarrierWithScope:MTLBarrierScopeBuffers];

            [enc setComputePipelineState:s->cSortA3Scan];
            [enc setBuffer:s->radixHistBuf offset:0 atIndex:VFX_B_RADIX_HIST];
            [enc setBytes:&sp length:sizeof(sp)     atIndex:VFX_B_PARAMS];
            [enc dispatchThreadgroups:MTLSizeMake(1u, 1u, 1u)
                threadsPerThreadgroup:MTLSizeMake(VFX_RADIX_TG_SIZE, 1u, 1u)];
            [enc memoryBarrierWithScope:MTLBarrierScopeBuffers];

            [enc setComputePipelineState:s->cSortA3Scatter];
            [enc setBuffer:kIn             offset:0 atIndex:VFX_B_A3_KEYS_A];
            [enc setBuffer:kOut            offset:0 atIndex:VFX_B_A3_KEYS_B];
            [enc setBuffer:s->radixHistBuf offset:0 atIndex:VFX_B_RADIX_HIST];
            [enc setBytes:&sp length:sizeof(sp)     atIndex:VFX_B_PARAMS];
            [enc dispatchThreadgroups:MTLSizeMake(VFX_RADIX_MAX_TGS, 1u, 1u)
                threadsPerThreadgroup:MTLSizeMake(VFX_RADIX_TG_SIZE, 1u, 1u)];
            [enc memoryBarrierWithScope:MTLBarrierScopeBuffers];
        }
    }

    /* ---- Stage 4: finalize in-pass indirect draw args & stats ---- */
    [enc setComputePipelineState:s->cFinalizeInpass];
    [enc setBuffer:s->a4SlicesBuf offset:0 atIndex:VFX_B_A4_SLICES];
    [enc dispatchThreadgroups:MTLSizeMake(1u, 1u, 1u)
        threadsPerThreadgroup:MTLSizeMake(32u, 1u, 1u)];

    [enc updateFence:s->fPre];
    if (updateFence) [enc updateFence:updateFence];
    [enc endEncoding];

    s->a2Ping     ^= 1u;
    s->a3Ping     ^= 1u;
    s->ripplePing ^= 1u;
}

/* ============================================================================
 * 8. P1 (Shadow) & P2 (In-Pass 4x MSAA Opaque / Transparent)
 * ============================================================================ */

static void vfx_draw_slice(id<MTLRenderCommandEncoder> enc, id<MTLBuffer> ib, VfxMeshSlice sl) {
    if (sl.indexCount == 0u) return;
    [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                    indexCount:sl.indexCount
                     indexType:MTLIndexTypeUInt32
                   indexBuffer:ib
             indexBufferOffset:(NSUInteger)sl.indexOffset * VFX_MESH_INDEX_BYTES
                 instanceCount:1u
                    baseVertex:(NSInteger)sl.baseVertex
                  baseInstance:0u];
}

static void vfx_draw_orrery_l1(VfxStateObj *s, id<MTLRenderCommandEncoder> enc, bool bindFragParams) {
    const struct { uint32_t part; VfxMeshSlice sl; } parts[6] = {
        { VFX_ORRERY_PART_RING0,  s->meshBank.ring[0]    },
        { VFX_ORRERY_PART_RING1,  s->meshBank.ring[1]    },
        { VFX_ORRERY_PART_RING2,  s->meshBank.ring[2]    },
        { VFX_ORRERY_PART_SHARDS, s->meshBank.shards     },
        { VFX_ORRERY_PART_SPIRES, s->meshBank.spires     },
        { VFX_ORRERY_PART_CORE,   s->meshBank.coreSphere },
    };
    for (uint32_t i = 0u; i < 6u; ++i) {
        VfxOrreryDrawParams dp = { parts[i].part, 0u, 1.0f, 0.0f };
        [enc setVertexBytes:&dp length:sizeof(dp) atIndex:VFX_B_PARAMS];
        if (bindFragParams) {
            [enc setFragmentBytes:&dp length:sizeof(dp) atIndex:VFX_B_PARAMS];
        }
        vfx_draw_slice(enc, s->meshBank.ib, parts[i].sl);
    }
}

void vfx_encode_shadow(VfxSystem *vfx,
                       id<MTLRenderCommandEncoder> enc,
                       uint32_t slot) {
    VfxStateObj *s = vfx_impl(vfx);
    if (!s || !enc || slot >= VFX_RING_SLOTS) return;

    const NSUInteger frameOff = (NSUInteger)slot * VFX_FRAME_STRIDE;
    const NSUInteger batchOff = (NSUInteger)slot * VFX_BATCH_STRIDE;

    if (!s->slotCallerFencedPre[slot]) {
        [enc waitForFence:s->fPre beforeStages:MTLRenderStageVertex];
    }

    [enc setFrontFacingWinding:MTLWindingCounterClockwise];
    [enc setCullMode:MTLCullModeBack];
    [enc setDepthStencilState:s->dsOpaque];

    /* Orrery L1 shadow casters */
    [enc setRenderPipelineState:s->pOrreryShadow];
    [enc setVertexBuffer:s->frameRingBuf offset:frameOff atIndex:VFX_B_FRAME];
    [enc setVertexBuffer:s->batchRingBuf offset:batchOff atIndex:VFX_B_BATCH];
    [enc setVertexBuffer:s->meshBank.vb  offset:0        atIndex:VFX_B_MESH_VB];
    vfx_draw_orrery_l1(s, enc, false);

    /* A4 hero-shard shadow casters (4 archetypes, LOD1, indirect) */
    [enc setRenderPipelineState:s->pA4Shadow];
    [enc setVertexBuffer:s->frameRingBuf offset:frameOff atIndex:VFX_B_FRAME];
    [enc setVertexBuffer:s->meshBank.vb  offset:0        atIndex:VFX_B_MESH_VB];
    [enc setVertexBuffer:s->a4ShadowBuf  offset:0        atIndex:VFX_B_A4_SHADOW];
    for (uint32_t arch = 0u; arch < VFX_A4_ARCH_COUNT; ++arch) {
        [enc setCullMode:(arch == VFX_MESH_LEAF) ? MTLCullModeNone : MTLCullModeBack];
        VfxA4DrawParams dp = { arch, arch, 1u, 1u };
        [enc setVertexBytes:&dp length:sizeof(dp) atIndex:VFX_B_PARAMS];
        [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                         indexType:MTLIndexTypeUInt32
                       indexBuffer:s->meshBank.ib
                 indexBufferOffset:0u
                    indirectBuffer:s->indirectBuf
              indirectBufferOffset:VFX_IND_A4_SHADOW + (NSUInteger)arch * VFX_IND_A4_DRAW_STRIDE];
    }
}

void vfx_encode_inpass_opaque(VfxSystem *vfx,
                              id<MTLRenderCommandEncoder> enc,
                              uint32_t slot,
                              id<MTLTexture> shadowTex) {
    VfxStateObj *s = vfx_impl(vfx);
    if (!s || !enc || slot >= VFX_RING_SLOTS) return;

    const NSUInteger frameOff = (NSUInteger)slot * VFX_FRAME_STRIDE;
    const NSUInteger batchOff = (NSUInteger)slot * VFX_BATCH_STRIDE;
    id<MTLTexture> shTex = shadowTex ?: s->dummyShadowTex;

    if (!s->slotCallerFencedPre[slot]) {
        [enc waitForFence:s->fPre beforeStages:(MTLRenderStageVertex | MTLRenderStageFragment)];
    }

    [enc setFrontFacingWinding:MTLWindingCounterClockwise];
    [enc setCullMode:MTLCullModeBack];
    [enc setDepthStencilState:s->dsOpaque];

    /* Orrery L1 opaque (writes _hdrTex.a = 0.0h) */
    [enc setRenderPipelineState:s->pOrreryOpaque];
    [enc setVertexBuffer:s->frameRingBuf   offset:frameOff atIndex:VFX_B_FRAME];
    [enc setVertexBuffer:s->batchRingBuf   offset:batchOff atIndex:VFX_B_BATCH];
    [enc setVertexBuffer:s->meshBank.vb    offset:0        atIndex:VFX_B_MESH_VB];
    [enc setFragmentBuffer:s->frameRingBuf offset:frameOff atIndex:VFX_B_FRAME];
    [enc setFragmentBuffer:s->batchRingBuf offset:batchOff atIndex:VFX_B_BATCH];
    [enc setFragmentTexture:shTex          atIndex:VFX_T_SHADOW];
    [enc setFragmentTexture:s->detailTex   atIndex:VFX_T_DETAIL];
    [enc setFragmentTexture:s->rampTex     atIndex:VFX_T_RAMP];
    [enc setFragmentSamplerState:s->smp[VFX_S_LINEAR_CLAMP]  atIndex:VFX_S_LINEAR_CLAMP];
    [enc setFragmentSamplerState:s->smp[VFX_S_LINEAR_REPEAT] atIndex:VFX_S_LINEAR_REPEAT];
    [enc setFragmentSamplerState:s->smp[VFX_S_SHADOW_CMP]    atIndex:VFX_S_SHADOW_CMP];
    vfx_draw_orrery_l1(s, enc, true);

    /* A4 opaque mesh particles (8 indirect draws: 4 arch x 2 LOD) */
    [enc setRenderPipelineState:s->pA4Mesh];
    [enc setVertexBuffer:s->frameRingBuf   offset:frameOff atIndex:VFX_B_FRAME];
    [enc setVertexBuffer:s->meshBank.vb    offset:0        atIndex:VFX_B_MESH_VB];
    [enc setVertexBuffer:s->a4VisBuf       offset:0        atIndex:VFX_B_A4_VIS];
    [enc setVertexTexture:shTex            atIndex:VFX_T_SHADOW];
    [enc setVertexSamplerState:s->smp[VFX_S_SHADOW_CMP] atIndex:VFX_S_SHADOW_CMP];

    [enc setFragmentBuffer:s->frameRingBuf offset:frameOff atIndex:VFX_B_FRAME];
    [enc setFragmentBuffer:s->batchRingBuf offset:batchOff atIndex:VFX_B_BATCH];
    [enc setFragmentBuffer:s->clusterBuf   offset:0        atIndex:VFX_B_CLUSTERS];
    [enc setFragmentTexture:shTex          atIndex:VFX_T_SHADOW];
    [enc setFragmentTexture:s->detailTex   atIndex:VFX_T_DETAIL];
    [enc setFragmentSamplerState:s->smp[VFX_S_LINEAR_REPEAT] atIndex:VFX_S_LINEAR_REPEAT];
    [enc setFragmentSamplerState:s->smp[VFX_S_SHADOW_CMP]    atIndex:VFX_S_SHADOW_CMP];

    for (uint32_t b = 0u; b < VFX_A4_BUCKET_COUNT; ++b) {
        uint32_t arch = b >> 1u;
        uint32_t lod  = b & 1u;
        [enc setCullMode:(arch == VFX_MESH_LEAF) ? MTLCullModeNone : MTLCullModeBack];
        VfxA4DrawParams dp = { b, arch, lod, 0u };
        [enc setVertexBytes:&dp length:sizeof(dp) atIndex:VFX_B_PARAMS];
        [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                         indexType:MTLIndexTypeUInt32
                       indexBuffer:s->meshBank.ib
                 indexBufferOffset:0u
                    indirectBuffer:s->indirectBuf
              indirectBufferOffset:VFX_IND_A4_DRAW + (NSUInteger)b * VFX_IND_A4_DRAW_STRIDE];
    }
}

void vfx_encode_inpass_trans(VfxSystem *vfx,
                             id<MTLRenderCommandEncoder> enc,
                             uint32_t slot) {
    VfxStateObj *s = vfx_impl(vfx);
    if (!s || !enc || slot >= VFX_RING_SLOTS) return;

    const NSUInteger frameOff = (NSUInteger)slot * VFX_FRAME_STRIDE;
    const NSUInteger batchOff = (NSUInteger)slot * VFX_BATCH_STRIDE;
    id<MTLBuffer> a2Out = s->slotA2Out[slot] ?: s->a2Buf[s->a2Ping];

    [enc setFrontFacingWinding:MTLWindingCounterClockwise];
    [enc setDepthStencilState:s->dsReadOnly];

    /* 1. Orrery eclipse veil (R = 9.5 m, flags = 1) + photon/Fresnel shell (R = 1.68 m, flags = 0) */
    [enc setCullMode:MTLCullModeBack];
    [enc setRenderPipelineState:s->pOrreryShell];
    [enc setVertexBuffer:s->frameRingBuf   offset:frameOff atIndex:VFX_B_FRAME];
    [enc setVertexBuffer:s->batchRingBuf   offset:batchOff atIndex:VFX_B_BATCH];
    [enc setVertexBuffer:s->meshBank.vb    offset:0        atIndex:VFX_B_MESH_VB];
    [enc setFragmentBuffer:s->frameRingBuf offset:frameOff atIndex:VFX_B_FRAME];
    [enc setFragmentBuffer:s->batchRingBuf offset:batchOff atIndex:VFX_B_BATCH];
    [enc setFragmentTexture:s->detailTex   atIndex:VFX_T_DETAIL];
    [enc setFragmentTexture:s->rampTex     atIndex:VFX_T_RAMP];
    [enc setFragmentSamplerState:s->smp[VFX_S_LINEAR_CLAMP]  atIndex:VFX_S_LINEAR_CLAMP];
    [enc setFragmentSamplerState:s->smp[VFX_S_LINEAR_REPEAT] atIndex:VFX_S_LINEAR_REPEAT];
    {
        /* Eclipse veil uses Front culling so only the sky behind the Orrery is darkened. */
        [enc setCullMode:MTLCullModeFront];
        VfxOrreryDrawParams veil = { VFX_ORRERY_PART_SHELL, 1u, kOrreryVeilRadius, 0.0f };
        [enc setVertexBytes:&veil   length:sizeof(veil) atIndex:VFX_B_PARAMS];
        [enc setFragmentBytes:&veil length:sizeof(veil) atIndex:VFX_B_PARAMS];
        vfx_draw_slice(enc, s->meshBank.ib, s->meshBank.shellSphere);

        [enc setCullMode:MTLCullModeBack];
        VfxOrreryDrawParams ph = { VFX_ORRERY_PART_SHELL, 0u, VFX_ORRERY_R_PH, 0.0f };
        [enc setVertexBytes:&ph   length:sizeof(ph) atIndex:VFX_B_PARAMS];
        [enc setFragmentBytes:&ph length:sizeof(ph) atIndex:VFX_B_PARAMS];
        vfx_draw_slice(enc, s->meshBank.ib, s->meshBank.shellSphere);
    }

    /* 2. A5 ribbons (TriangleStrip, v=6, indirect) */
    [enc setCullMode:MTLCullModeNone];
    [enc setRenderPipelineState:s->pA5Ribbon];
    [enc setVertexBuffer:s->frameRingBuf   offset:frameOff atIndex:VFX_B_FRAME];
    [enc setVertexBuffer:s->a5HdrBuf       offset:0        atIndex:VFX_B_A5_HDRS];
    [enc setVertexBuffer:s->a5NodeBuf      offset:0        atIndex:VFX_B_A5_NODES];
    [enc setVertexBuffer:s->a5SegRefBuf    offset:0        atIndex:VFX_B_A5_SEGREFS];
    [enc setFragmentBuffer:s->frameRingBuf offset:frameOff atIndex:VFX_B_FRAME];
    [enc setFragmentTexture:s->detailTex   atIndex:VFX_T_DETAIL];
    [enc setFragmentTexture:s->rampTex     atIndex:VFX_T_RAMP];
    [enc setFragmentSamplerState:s->smp[VFX_S_LINEAR_CLAMP]  atIndex:VFX_S_LINEAR_CLAMP];
    [enc setFragmentSamplerState:s->smp[VFX_S_LINEAR_REPEAT] atIndex:VFX_S_LINEAR_REPEAT];
    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip
         indirectBuffer:s->indirectBuf
   indirectBufferOffset:VFX_IND_A5_RIBBON_DRAW];

    /* 3. A5 lightning bolts (TriangleStrip, v=4, indirect) */
    [enc setRenderPipelineState:s->pA5Bolt];
    [enc setVertexBuffer:s->frameRingBuf   offset:frameOff atIndex:VFX_B_FRAME];
    [enc setVertexBuffer:s->a5BoltSegBuf   offset:0        atIndex:VFX_B_A5_BOLTSEGS];
    [enc setFragmentBuffer:s->frameRingBuf offset:frameOff atIndex:VFX_B_FRAME];
    [enc setFragmentTexture:s->rampTex     atIndex:VFX_T_RAMP];
    [enc setFragmentSamplerState:s->smp[VFX_S_LINEAR_CLAMP] atIndex:VFX_S_LINEAR_CLAMP];
    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip
         indirectBuffer:s->indirectBuf
   indirectBufferOffset:VFX_IND_A5_BOLT_DRAW];

    /* 4. A2 stretched capsule sparks (TriangleStrip, v=4, indirect) */
    [enc setRenderPipelineState:s->pA2Spark];
    [enc setVertexBuffer:s->frameRingBuf   offset:frameOff atIndex:VFX_B_FRAME];
    [enc setVertexBuffer:a2Out             offset:0        atIndex:VFX_B_A2_OUT];
    [enc setFragmentBuffer:s->frameRingBuf offset:frameOff atIndex:VFX_B_FRAME];
    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip
         indirectBuffer:s->indirectBuf
   indirectBufferOffset:VFX_IND_A2_DRAW];
}

/* ============================================================================
 * 9. P3–P7 — Post-Scene Compute Splat, Half-Res, Distort, Resolve & Bloom
 * ============================================================================ */

void vfx_encode_post(VfxSystem *vfx,
                     id<MTLCommandBuffer> cb,
                     uint32_t slot,
                     id<MTLTexture> hdrTex,
                     id<MTLTexture> depthTex,
                     id<MTLTexture> shadowTex,
                     id<MTLFence> waitFence,
                     id<MTLFence> updateFence) {
    VfxStateObj *s = vfx_impl(vfx);
    if (!s || !cb || !hdrTex || !depthTex || slot >= VFX_RING_SLOTS) return;

    const NSUInteger frameOff = (NSUInteger)slot * VFX_FRAME_STRIDE;
    const NSUInteger batchOff = (NSUInteger)slot * VFX_BATCH_STRIDE;
    const NSUInteger cullOff  = (NSUInteger)slot * VFX_CULL_STRIDE;
    const NSUInteger statsOff = (NSUInteger)slot * VFX_STATS_STRIDE;
    id<MTLTexture> shTex = shadowTex ?: s->dummyShadowTex;

    id<MTLBuffer> hotPrev = s->hotTile[s->hotPing];
    id<MTLBuffer> hotNext = s->hotTile[s->hotPing ^ 1u];
    id<MTLBuffer> hotCurr = s->hotTileCurr;

    const uint32_t a0Count   = s->slotA0Count[slot];
    const uint32_t distCount = s->slotDistCount[slot];
    const VfxFrameGpu *fg    = &s->slotFrame[slot];

    /* ---- P3: Concurrent compute splat (depth_down, hot_tile, A1/A0, emit_a1) ---- */
    {
        id<MTLComputeCommandEncoder> enc =
            [cb computeCommandEncoderWithDispatchType:MTLDispatchTypeConcurrent];
        enc.label = @"vfx.P3.compute_splat";

        if (waitFence) [enc waitForFence:waitFence];
        [enc waitForFence:s->fPre];

        [enc setBuffer:s->frameRingBuf offset:frameOff atIndex:VFX_B_FRAME];
        [enc setBuffer:s->batchRingBuf offset:batchOff atIndex:VFX_B_BATCH];
        [enc setBuffer:s->effectsBuf   offset:0        atIndex:VFX_B_EFFECTS];
        [enc setBuffer:s->ctrlsBuf     offset:0        atIndex:VFX_B_CTRLS];
        [enc setBuffer:s->cullRingBuf  offset:cullOff  atIndex:VFX_B_CULL];
        [enc setBuffer:s->indirectBuf  offset:0        atIndex:VFX_B_INDIRECT];
        [enc setBuffer:s->emitPlanBuf  offset:0        atIndex:VFX_B_EMIT_PLAN];
        [enc setBuffer:s->eventsBuf    offset:0        atIndex:VFX_B_EVENTS];
        [enc setBuffer:s->evtQuotasBuf offset:0        atIndex:VFX_B_EVT_QUOTAS];
        [enc setBuffer:s->evtPrefixBuf offset:0        atIndex:VFX_B_EVT_PREFIX];
        [enc setBuffer:s->a1Buf        offset:0        atIndex:VFX_B_A1];
        [enc setBuffer:s->splatBuf     offset:0        atIndex:VFX_B_SPLAT];
        [enc setBuffer:hotPrev         offset:0        atIndex:VFX_B_HOT_PREV];
        [enc setBuffer:hotCurr         offset:0        atIndex:VFX_B_HOT_CURR];
        [enc setBuffer:hotNext         offset:0        atIndex:VFX_B_HOT_NEXT];
        [enc setBuffer:s->quadRefsBuf  offset:0        atIndex:VFX_B_QUAD_REFS];
        [enc setBuffer:s->quadCntsBuf  offset:0        atIndex:VFX_B_QUAD_CNTS];
        [enc setBuffer:s->statsRingBuf offset:statsOff atIndex:VFX_B_STATS];
        [enc setBuffer:s->rippleImpBuf offset:0        atIndex:VFX_B_AUX];

        [enc setTexture:s->heightTex    atIndex:VFX_T_HEIGHT];
        [enc setTexture:s->curl3dTex    atIndex:VFX_T_CURL3D];
        [enc setTexture:depthTex        atIndex:VFX_T_DEPTH];
        [enc setTexture:s->halfLinZTex  atIndex:VFX_T_HALF_LIN_Z];
        [enc setTexture:s->halfSsdcZTex atIndex:VFX_T_HALF_SSDC_Z];
        [enc setTexture:s->rampTex      atIndex:VFX_T_RAMP];
        [enc setSamplerState:s->smp[VFX_S_LINEAR_CLAMP]  atIndex:VFX_S_LINEAR_CLAMP];
        [enc setSamplerState:s->smp[VFX_S_LINEAR_REPEAT] atIndex:VFX_S_LINEAR_REPEAT];

        /* Stage 0: depth_down_540p || hot_tile_seed */
        [enc setComputePipelineState:s->cDepthDown];
        vfx_dispatch_2d(enc, s->halfW, s->halfH, 16u, 16u);

        [enc setComputePipelineState:s->cHotTileSeed];
        vfx_dispatch_2d(enc, s->tilesX, s->tilesY, 16u, 16u);

        [enc memoryBarrierWithScope:MTLBarrierScopeBuffers | MTLBarrierScopeTextures];

        /* Stage 1: sim_splat_a1 || splat_orrery_a0 */
        [enc setComputePipelineState:s->cSimSplatA1];
        vfx_dispatch_1d(enc, s->cSimSplatA1, s->a1Cap, 256u);

        if (a0Count > 0u) {
            [enc setComputePipelineState:s->cSplatOrreryA0];
            vfx_dispatch_1d(enc, s->cSplatOrreryA0, a0Count, 256u);
        }

        [enc memoryBarrierWithScope:MTLBarrierScopeBuffers];

        /* Stage 2: prepare_emit_a1 (1 TG) */
        [enc setComputePipelineState:s->cPrepareEmitA1];
        [enc dispatchThreadgroups:MTLSizeMake(1u, 1u, 1u)
            threadsPerThreadgroup:MTLSizeMake(vfx_clamp_tg(s->cPrepareEmitA1, 256u), 1u, 1u)];

        [enc memoryBarrierWithScope:MTLBarrierScopeBuffers];

        /* Stage 3: emit_a1_cpu || emit_a1_gpu (0-frame secondary latency) */
        [enc setComputePipelineState:s->cEmitA1Cpu];
        [enc dispatchThreadgroupsWithIndirectBuffer:s->indirectBuf
                               indirectBufferOffset:VFX_IND_DISP_EMIT_A1_CPU
                              threadsPerThreadgroup:MTLSizeMake(vfx_clamp_tg(s->cEmitA1Cpu, 256u), 1u, 1u)];

        [enc setComputePipelineState:s->cEmitA1Gpu];
        [enc dispatchThreadgroupsWithIndirectBuffer:s->indirectBuf
                               indirectBufferOffset:VFX_IND_DISP_EMIT_A1_GPU
                              threadsPerThreadgroup:MTLSizeMake(vfx_clamp_tg(s->cEmitA1Gpu, 256u), 1u, 1u)];

        [enc memoryBarrierWithScope:MTLBarrierScopeBuffers];

        /* Stage 4: finalize_quad_args (clamps QuadRef indirect count + updates stats) */
        [enc setComputePipelineState:s->cFinalizeQuadArgs];
        [enc dispatchThreadgroups:MTLSizeMake(1u, 1u, 1u)
            threadsPerThreadgroup:MTLSizeMake(vfx_clamp_tg(s->cFinalizeQuadArgs, 256u), 1u, 1u)];

        [enc updateFence:s->fSplat];
        [enc endEncoding];
    }

    /* ---- P4: Half-res A3 6-way puffs + scissor-bounded Orrery L8 god rays ---- */
    {
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = s->halfFxTex;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        rp.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 0.0);

        id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
        enc.label = @"vfx.P4.half_fx";
        [enc waitForFence:s->fSplat beforeStages:(MTLRenderStageVertex | MTLRenderStageFragment)];
        [enc setViewport:(MTLViewport){ 0.0, 0.0, (double)s->halfW, (double)s->halfH, 0.0, 1.0 }];
        [enc setCullMode:MTLCullModeNone];

        /* A3 sorted 8-vert octagonal 6-way puffs */
        [enc setRenderPipelineState:s->pA3Puff];
        [enc setVertexBuffer:s->frameRingBuf   offset:frameOff atIndex:VFX_B_FRAME];
        [enc setVertexBuffer:s->batchRingBuf   offset:batchOff atIndex:VFX_B_BATCH];
        [enc setVertexBuffer:s->a3Buf          offset:0        atIndex:VFX_B_A3];
        [enc setVertexBuffer:s->a3KeysBuf[0]   offset:0        atIndex:VFX_B_A3_KEYS_A];
        [enc setVertexTexture:shTex            atIndex:VFX_T_SHADOW];
        [enc setVertexSamplerState:s->smp[VFX_S_SHADOW_CMP] atIndex:VFX_S_SHADOW_CMP];

        [enc setFragmentBuffer:s->frameRingBuf offset:frameOff atIndex:VFX_B_FRAME];
        [enc setFragmentBuffer:s->batchRingBuf offset:batchOff atIndex:VFX_B_BATCH];
        [enc setFragmentTexture:s->halfLinZTex  atIndex:VFX_T_HALF_LIN_Z];
        [enc setFragmentTexture:s->sixwayPosTex atIndex:VFX_T_SIXWAY_POS];
        [enc setFragmentTexture:s->sixwayNegTex atIndex:VFX_T_SIXWAY_NEG];
        [enc setFragmentTexture:s->detailTex    atIndex:VFX_T_DETAIL];
        [enc setFragmentTexture:s->rampTex      atIndex:VFX_T_RAMP];
        [enc setFragmentSamplerState:s->smp[VFX_S_LINEAR_CLAMP]  atIndex:VFX_S_LINEAR_CLAMP];
        [enc setFragmentSamplerState:s->smp[VFX_S_LINEAR_REPEAT] atIndex:VFX_S_LINEAR_REPEAT];
        [enc setFragmentSamplerState:s->smp[VFX_S_POINT_CLAMP]   atIndex:VFX_S_POINT_CLAMP];
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip
             indirectBuffer:s->indirectBuf
       indirectBufferOffset:VFX_IND_A3_DRAW];

        /* Orrery L8 god rays (scissor-bounded) */
        MTLScissorRect sc;
        if (vfx_orrery_godray_scissor(fg, kOrreryGodrayRadius, s->halfW, s->halfH, &sc)) {
            [enc setScissorRect:sc];
            [enc setRenderPipelineState:s->pOrreryGodray];
            [enc setFragmentBuffer:s->frameRingBuf offset:frameOff atIndex:VFX_B_FRAME];
            [enc setFragmentBuffer:s->batchRingBuf offset:batchOff atIndex:VFX_B_BATCH];
            [enc setFragmentTexture:depthTex       atIndex:VFX_T_DEPTH];
            [enc setFragmentTexture:s->halfLinZTex atIndex:VFX_T_HALF_LIN_Z];
            [enc setFragmentSamplerState:s->smp[VFX_S_LINEAR_CLAMP] atIndex:VFX_S_LINEAR_CLAMP];
            [enc setFragmentSamplerState:s->smp[VFX_S_POINT_CLAMP]  atIndex:VFX_S_POINT_CLAMP];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0u vertexCount:3u];
        }

        [enc updateFence:s->fHalf afterStages:MTLRenderStageFragment];
        [enc endEncoding];
    }

    /* ---- P5: Half-res distortion (skipped when dist_count == 0) ---- */
    s->slotHasDistort[slot] = (distCount > 0u);
    if (distCount > 0u) {
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = s->distortTex;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        rp.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1000.0);

        id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
        enc.label = @"vfx.P5.distort";
        [enc waitForFence:s->fSplat beforeStages:MTLRenderStageVertex];
        [enc setViewport:(MTLViewport){ 0.0, 0.0, (double)s->halfW, (double)s->halfH, 0.0, 1.0 }];
        [enc setCullMode:MTLCullModeNone];
        [enc setRenderPipelineState:s->pDistort];
        [enc setVertexBuffer:s->frameRingBuf   offset:frameOff atIndex:VFX_B_FRAME];
        [enc setVertexBuffer:s->batchRingBuf   offset:batchOff atIndex:VFX_B_BATCH];
        [enc setFragmentBuffer:s->frameRingBuf offset:frameOff atIndex:VFX_B_FRAME];
        [enc setFragmentBuffer:s->batchRingBuf offset:batchOff atIndex:VFX_B_BATCH];
        [enc setFragmentTexture:depthTex       atIndex:VFX_T_DEPTH];
        [enc setFragmentTexture:s->hazeTex     atIndex:VFX_T_HAZE];
        [enc setFragmentSamplerState:s->smp[VFX_S_LINEAR_REPEAT] atIndex:VFX_S_LINEAR_REPEAT];
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip
                vertexStart:0u
                vertexCount:4u
              instanceCount:distCount];
        [enc updateFence:s->fDistort afterStages:MTLRenderStageFragment];
        [enc endEncoding];
    }

    /* ---- P6: Full-res splat resolve+clear ([[color(0)]]) + QuadRef indirect ---- */
    {
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = hdrTex;
        rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        /* Keep depthTex stored so caller's P8 composite can read it safely. */
        rp.depthAttachment.texture = depthTex;
        rp.depthAttachment.loadAction = MTLLoadActionLoad;
        rp.depthAttachment.storeAction = MTLStoreActionStore;

        id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
        enc.label = @"vfx.P6.resolve_splat";
        [enc waitForFence:s->fSplat beforeStages:(MTLRenderStageVertex | MTLRenderStageFragment)];
        [enc waitForFence:s->fHalf beforeStages:MTLRenderStageFragment];
        if (distCount > 0u) {
            [enc waitForFence:s->fDistort beforeStages:MTLRenderStageFragment];
        }
        [enc setCullMode:MTLCullModeNone];

        /* Draw 1: resolve_splat_fs (decodes & zeroes splatBuf, sets hotNext, upsamples halfFx) */
        [enc setViewport:(MTLViewport){ 0.0, 0.0, (double)s->width, (double)s->height, 0.0, 1.0 }];
        [enc setDepthStencilState:s->dsAlwaysNoWrite];
        [enc setRenderPipelineState:s->pResolveSplat];
        [enc setFragmentBuffer:s->frameRingBuf offset:frameOff atIndex:VFX_B_FRAME];
        [enc setFragmentBuffer:s->splatBuf     offset:0        atIndex:VFX_B_SPLAT];
        [enc setFragmentBuffer:hotNext         offset:0        atIndex:VFX_B_HOT_NEXT];
        [enc setFragmentTexture:depthTex       atIndex:VFX_T_DEPTH];
        [enc setFragmentTexture:s->halfLinZTex atIndex:VFX_T_HALF_LIN_Z];
        [enc setFragmentTexture:s->halfFxTex   atIndex:VFX_T_HALF_FX];
        [enc setFragmentSamplerState:s->smp[VFX_S_LINEAR_CLAMP] atIndex:VFX_S_LINEAR_CLAMP];
        [enc setFragmentSamplerState:s->smp[VFX_S_POINT_CLAMP]  atIndex:VFX_S_POINT_CLAMP];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0u vertexCount:3u];

        /* Draw 2: QuadRef handoff (A1 > 2.25 px, world viewport z in [0.04, 1.0]) */
        [enc setViewport:(MTLViewport){ 0.0, 0.0, (double)s->width, (double)s->height,
                                        (double)VFX_WORLD_Z0, 1.0 }];
        [enc setDepthStencilState:s->dsReadOnly];
        [enc setRenderPipelineState:s->pQuadRef];
        [enc setVertexBuffer:s->frameRingBuf   offset:frameOff atIndex:VFX_B_FRAME];
        [enc setVertexBuffer:s->a1Buf          offset:0        atIndex:VFX_B_A1];
        [enc setVertexBuffer:s->quadRefsBuf    offset:0        atIndex:VFX_B_QUAD_REFS];
        [enc setFragmentBuffer:s->frameRingBuf offset:frameOff atIndex:VFX_B_FRAME];
        [enc setFragmentTexture:s->rampTex     atIndex:VFX_T_RAMP];
        [enc setFragmentSamplerState:s->smp[VFX_S_LINEAR_CLAMP] atIndex:VFX_S_LINEAR_CLAMP];
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip
             indirectBuffer:s->quadCntsBuf
       indirectBufferOffset:0u];

        if (s->enableBloom) {
            [enc updateFence:s->fResolve afterStages:MTLRenderStageFragment];
        } else {
            [enc updateFence:s->fPost afterStages:MTLRenderStageFragment];
            if (updateFence) [enc updateFence:updateFence afterStages:MTLRenderStageFragment];
        }
        [enc endEncoding];
    }

    /* ---- P7: Optional 5-mip RG11B10Float Jimenez bloom ---- */
    if (s->enableBloom) {
        static const float kBloomWeights[VFX_BLOOM_MIPS] = { 1.0f, 0.85f, 0.65f, 0.45f, 0.30f };

        /* Downsample 0..4 (mip 0 applies 5-group Karis + soft_knee + clamp 16.0) */
        for (uint32_t i = 0u; i < VFX_BLOOM_MIPS; ++i) {
            id<MTLTexture> src = (i == 0u) ? hdrTex : s->bloomTex[i - 1u];
            id<MTLTexture> dst = s->bloomTex[i];
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = dst;
            rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;

            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
            enc.label = @"vfx.P7.bloom_down";
            [enc waitForFence:(i == 0u) ? s->fResolve : s->fBloom beforeStages:MTLRenderStageFragment];
            [enc setViewport:(MTLViewport){ 0.0, 0.0, (double)dst.width, (double)dst.height, 0.0, 1.0 }];
            [enc setCullMode:MTLCullModeNone];
            [enc setRenderPipelineState:s->pBloomDown];
            VfxBloomParams bp = {
                1.0f / (float)src.width, 1.0f / (float)src.height,
                1.0f, 0.5f, 16.0f, 1.0f,
                i, (i == 0u) ? 1u : 0u,
            };
            [enc setFragmentBytes:&bp length:sizeof(bp) atIndex:VFX_B_PARAMS];
            [enc setFragmentTexture:src atIndex:VFX_T_SRC];
            [enc setFragmentSamplerState:s->smp[VFX_S_LINEAR_CLAMP] atIndex:VFX_S_LINEAR_CLAMP];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0u vertexCount:3u];
            [enc updateFence:s->fBloom afterStages:MTLRenderStageFragment];
            [enc endEncoding];
        }

        /* Upsample 3..0 (additive 3x3 tent) */
        for (uint32_t step = 0u; step + 1u < VFX_BLOOM_MIPS; ++step) {
            uint32_t i = (VFX_BLOOM_MIPS - 2u) - step;
            id<MTLTexture> src = s->bloomTex[i + 1u];
            id<MTLTexture> dst = s->bloomTex[i];
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = dst;
            rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;

            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
            enc.label = @"vfx.P7.bloom_up";
            [enc waitForFence:s->fBloom beforeStages:MTLRenderStageFragment];
            [enc setViewport:(MTLViewport){ 0.0, 0.0, (double)dst.width, (double)dst.height, 0.0, 1.0 }];
            [enc setCullMode:MTLCullModeNone];
            [enc setRenderPipelineState:s->pBloomUp];
            VfxBloomParams bp = {
                1.0f / (float)src.width, 1.0f / (float)src.height,
                0.0f, 0.0f, 16.0f, kBloomWeights[i + 1u],
                i, 0u,
            };
            [enc setFragmentBytes:&bp length:sizeof(bp) atIndex:VFX_B_PARAMS];
            [enc setFragmentTexture:src atIndex:VFX_T_SRC];
            [enc setFragmentSamplerState:s->smp[VFX_S_LINEAR_CLAMP] atIndex:VFX_S_LINEAR_CLAMP];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0u vertexCount:3u];
            if (i == 0u) {
                [enc updateFence:s->fPost afterStages:MTLRenderStageFragment];
                if (updateFence) [enc updateFence:updateFence afterStages:MTLRenderStageFragment];
            } else {
                [enc updateFence:s->fBloom afterStages:MTLRenderStageFragment];
            }
            [enc endEncoding];
        }
    }

    s->hotPing    ^= 1u;
    s->hasPrevPost = true;
}