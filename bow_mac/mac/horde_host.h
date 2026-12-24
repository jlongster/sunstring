#ifndef BOW_HORDE_HOST_H
#define BOW_HORDE_HOST_H

/*
 * bow v3 — Metal 3.2 Horde Host Module API (C23 / Objective-C ARC)
 *
 * Owns all GPU-resident horde buffers (MTLResourceHazardTrackingModeUntracked,
 * Private for GPU-only SoA/HGrid/cull/death queues, Shared RING=3 for
 * HordeBatch staging and HordeReadbackSlot F-2 readbacks), PSOs, startup-baked
 * 8x8 hemi-oct impostor atlases, and the closed-loop 120 Hz LOD governor.
 *
 * Pure C23 translation units may include this header safely; Metal-typed
 * structs and entry points are guarded by `#ifdef __OBJC__`.
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "horde_abi.h"

#ifdef __OBJC__
#import <Metal/Metal.h>
#endif

#ifdef __cplusplus
extern "C" {
#endif

typedef struct HordeSystem HordeSystem;

/* Pure-C helpers (no Metal objects in signature). */
void        horde_destroy(HordeSystem *h);
void        horde_resize(HordeSystem *h, uint32_t width, uint32_t height);

/*
 * Returns the writable Shared staging slot for `slot` (0..HORDE_RING_COUNT-1)
 * with header counts and flags reset to 0. Caller populates header/deltas/
 * arrows/blasts/vortices/attachments before calling `horde_encode_sim`.
 */
HordeBatch *horde_begin_slot(HordeSystem *h, uint32_t slot);

/*
 * Uploads a `dim x dim` (must be HORDE_FLOW_DIM = 256) RG8Snorm flow field
 * (`dim * dim * 2` int8_t bytes, 128 KiB). Call only when the CPU flow field
 * finishes an update (e.g. every 6 frames).
 */
void        horde_upload_flow(HordeSystem *h, const int8_t *rg8_snorm, uint32_t dim);

/*
 * Zero-stall read of a completed (F-2) ring slot's combat readback and
 * HordeHitEvent slice. `*outHits` points into the Shared ring buffer and stays
 * valid until `readSlot` is next passed to `horde_encode_sim`. Returns false
 * if `readSlot` has not yet been written by the GPU (frame_tick == 0).
 */
bool        horde_read_combat(
                const HordeSystem *h,
                uint32_t readSlot,
                HordeCombatReadback *outReadback,
                const HordeHitEvent **outHits,
                uint32_t *outHitCount);

/*
 * Closed-loop 120 Hz GPU-time governor (4-frame EMA on F-2 gpu_ms).
 *   ema > 5.2 ms => lod_bias *= 0.92
 *   ema < 4.5 ms => lod_bias *= 1.01
 * Clamped to [0.65f, 1.15f]. Returns the updated lod_bias.
 */
float       horde_update_governor(HordeSystem *h, float gpu_ms);

/* Returns true if a valid creatures.bcr (BCR1) pack is active for GPU BAT skinning. */
bool        horde_has_skinned_creatures(const HordeSystem *h);

/*
 * Editor hot-swap & live archetype-spec hooks (zero waitUntilCompleted).
 * Retains replaced vb/ib/batBuf/archMetaBuf in a 4-frame retirement ring so up
 * to 3 in-flight command buffers finish safely, then asynchronously re-bakes
 * impostor atlas slices matching `dirtyArchMask` (0 => all present slices).
 */
bool        horde_hot_swap_pack(HordeSystem *h, const char *bcrPath, uint32_t dirtyArchMask);
/*
 * Tier-1 zero-stall live BAT patch (no waitUntilCompleted): allocates a new
 * Shared batBuf with [firstMat * 24, firstMat * 24 + byteLen) replaced by
 * batHalf4Bytes, and retires the previous batBuf in the 4-frame ring.
 */
bool        horde_hot_swap_bat(HordeSystem *h, uint32_t arch, const void *batHalf4Bytes, size_t byteLen, uint32_t firstMat);
/* Forces LOD for Playground inspection: -1 = auto, 0..3 = clamped forced LOD. */
void        horde_set_force_lod(HordeSystem *h, int32_t lod);
/* Stages a 512x512x4 FP32 {h, sdf, gx, gz} upload to RGBA16Float terrain_sdf (zero-stall). */
void        horde_update_terrain_sdf(HordeSystem *h, const float *rgba512);
void        horde_update_arch_specs(HordeSystem *h, const HordeArchSpec *specs, uint32_t count);
void        horde_get_arch_specs(const HordeSystem *h, HordeArchSpec *out, uint32_t maxCount);

#ifdef __OBJC__

typedef struct HordeInitDesc {
    id<MTLDevice>       device;
    id<MTLCommandQueue> queue;
    id<MTLLibrary>      hordeLib;  /* horde_render + impostor_bake (+ horde_sim if simLib == nil) */
    id<MTLLibrary>      simLib;    /* optional separate MTLMathModeSafe library for horde_sim */
    uint32_t            maxCap;    /* 0 => HORDE_MAX_CAP (131072), clamped to HORDE_STRETCH_CAP */
    uint32_t            width;     /* initial internal 3D width (e.g. 1920) */
    uint32_t            height;    /* initial internal 3D height (e.g. 1080) */
    uint32_t            sampleCount;  /* 0 => 4 (main MSAA pass) */
    MTLPixelFormat      colorFormat;  /* 0 => MTLPixelFormatRGBA16Float */
    MTLPixelFormat      depthFormat;  /* 0 => MTLPixelFormatDepth32Float */
    MTLPixelFormat      shadowFormat; /* 0 => MTLPixelFormatDepth16Unorm */
    /*
     * Optional 512x512x4 {h, sdf, gx, gz} terrain/obstacle SDF (0.5 m/texel,
     * covering [-128, +128] m). Provide either packed FP16 (`terrainSdfRgba16f`)
     * or FP32 (`terrainSdfRgba32f`, converted to RGBA16Float at init). If both
     * are NULL, initializes a flat y=0 open-arena SDF.
     */
    const uint16_t      *terrainSdfRgba16f;
    const float         *terrainSdfRgba32f;
    /* Optional HordeArchSpec[HORDE_ARCH_COUNT]; NULL => enemy_default_arch_specs. */
    const HordeArchSpec *archSpecs;
    /* Optional path to creatures.bcr (BCR1); NULL => auto-discover default paths. */
    const char          *creaturePackPath;
} HordeInitDesc;

typedef struct HordeOutputs {
    id<MTLBuffer>  deathEventsBuf;    /* Private, 4096 * 32 B = 128 KiB (BowDeathEvent[]) */
    id<MTLBuffer>  deathCountBuf;     /* Private, 128 B, first uint = atomic_uint raw_count */
    id<MTLTexture> contactAoTex;      /* Private, 512x512 R8Unorm (1=lit, 0=occluded) */
    id<MTLBuffer>  readbackBuf;       /* Shared, RING=3 HordeReadbackSlot[] */
    NSUInteger     readbackOffset;    /* byte offset of `slot`'s HordeCombatReadback */
    id<MTLBuffer>  lod4SplatBuf;      /* Private, width * height * 4 B (packed u32) */
    id<MTLBuffer>  resolvedArrowsBuf; /* Private, 128 * sizeof(HordeTrs32) */
} HordeOutputs;

/* Creates the horde system, builds EnemyMeshBank, and bakes startup impostors. */
HordeSystem *horde_create(const HordeInitDesc *desc);

/*
 * P0 compute pass: prepare/clear, optional bulk_seed, apply_deltas, 4-tier
 * HGrid build (2-level RTS), horde_step, arrow_ccd, optional magnetism,
 * resolve_attachments, optional digest, cull+LOD classify/scan/scatter,
 * LOD4 splat, and ground contact-AO splat/resolve.
 *
 * Waits on `waitFence` (if non-nil) before the first dispatch and updates
 * `updateFence` (if non-nil) after the final dispatch so `vfx_mac`'s
 * `death_bridge` and P1/P2 render passes synchronize with zero stalls.
 */
void horde_encode_sim(
    HordeSystem *h,
    id<MTLCommandBuffer> cb,
    uint32_t slot,
    const HordeFrameGpu *frame,
    id<MTLFence> waitFence,
    id<MTLFence> updateFence);

/* P1 shadow pass (2048x2048 Depth16Unorm, fs:nil, MTLDepthClipModeClamp). */
void horde_encode_shadow(
    HordeSystem *h,
    id<MTLRenderCommandEncoder> enc,
    uint32_t slot,
    const HordeFrameGpu *frame);

/*
 * P2 main 4x MSAA pass: draws opaque 3D buckets (LOD0..2 + Skitterer LOD3,
 * zero discard/sample_mask), then LOD3 hemi-oct impostors, then DYING dissolve
 * buckets (<= 512). Writes _hdrTex.a = -0.7h (body) / -1.0h (weakpoint).
 */
void horde_encode_opaque(
    HordeSystem *h,
    id<MTLRenderCommandEncoder> enc,
    uint32_t slot,
    const HordeFrameGpu *frame,
    id<MTLTexture> shadowTex);

/*
 * Optional P3/P6 far-enemy LOD4 depth-tested fullscreen splat resolve, encoded
 * after `_msaaDepth` has been resolved into 1x `resolvedDepthTex`.
 */
void horde_encode_lod4_post(
    HordeSystem *h,
    id<MTLRenderCommandEncoder> enc,
    uint32_t slot,
    const HordeFrameGpu *frame,
    id<MTLTexture> resolvedDepthTex);

/*
 * Optional post-P2 Hi-Z downsample (512x256 R32Float, remapping z < 0.04 -> 1.0)
 * consumed on the following frame when HORDE_FRAME_HIZ_VALID is set.
 */
void horde_encode_hiz(
    HordeSystem *h,
    id<MTLCommandBuffer> cb,
    id<MTLTexture> resolvedDepthTex);

/*
 * Non-owning GPU buffer snapshot for editor picking/inspection (ed_ws_ecs / ed_ws_lab).
 * Note: planar SoA streams use 256 B-staggered base offsets inside their buffers
 * (cull=0, vis=256, vel=512, hp=768, gen=1024).
 */
typedef struct HordeDebugBuffers {
    __unsafe_unretained id<MTLBuffer> cullBuf;
    __unsafe_unretained id<MTLBuffer> visBuf;
    __unsafe_unretained id<MTLBuffer> velBuf;
    __unsafe_unretained id<MTLBuffer> hpBuf;
    __unsafe_unretained id<MTLBuffer> genBuf;
    __unsafe_unretained id<MTLBuffer> archSpecBuf;
    __unsafe_unretained id<MTLBuffer> vb;
    __unsafe_unretained id<MTLBuffer> ib;
    __unsafe_unretained id<MTLBuffer> batBuf;
    __unsafe_unretained id<MTLBuffer> archMetaBuf;
    uint32_t maxCap;
    uint32_t activeCap;
    uint32_t isSkinned;
    uint32_t archCount;
} HordeDebugBuffers;

/* Populates `out` with non-owning GPU handles for editor inspection/picking. */
void horde_get_debug_buffers(const HordeSystem *h, HordeDebugBuffers *out);

/* Populates `out` with GPU handles owned by `h` for the given ring `slot`. */
void horde_get_outputs(const HordeSystem *h, uint32_t slot, HordeOutputs *out);

/*
 * Connects VFX dynamic lights (Orrery, arrows, explosions; 32 B HordeGpuLight[])
 * so enemies receive dynamic lighting in `horde_encode_opaque`. Pass
 * `lightBuf = nil` or `lightCount = 0` to disable; `clusterBuf` is optional.
 */
void horde_set_light_source(
    HordeSystem *h,
    id<MTLBuffer> clusterBuf,
    id<MTLBuffer> lightBuf,
    NSUInteger lightOffset,
    uint32_t lightCount);

#endif /* __OBJC__ */

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* BOW_HORDE_HOST_H */
