#ifndef BOW_VFX_MAC_H
#define BOW_VFX_MAC_H

/*
 * bow v3 — Metal 3.2 VFX Host Seam (Phase 0 Contract)
 *
 * Compiles cleanly in both pure C23 (opaque VfxSystem + non-Metal calls) and
 * Objective-C ARC (-x objective-c -fobjc-arc -std=c23).
 *
 * Pass ownership (SYNTHESIS.md §4.2):
 *   P0  vfx_encode_pre            : Concurrent compute (sim/emit A2-A5, death_bridge,
 *                                   clusters, ripples, A3 sort, finalize in-pass args).
 *   P1  vfx_encode_shadow         : Inside caller's 2048^2 Depth16Unorm shadow encoder
 *                                   (Orrery L1 + A4 hero shards LOD1).
 *   P2  vfx_encode_inpass_opaque  : Inside caller's 4x MSAA main encoder, viewport
 *                                   z in [0.04, 1.0], BEFORE _pSky (Orrery L1 + A4).
 *                                   Writes _hdrTex.a = 0.0h.
 *   P2  vfx_encode_inpass_trans   : Inside caller's 4x MSAA main encoder, viewport
 *                                   z in [0.04, 1.0], AFTER _pVm & _pWater
 *                                   (Orrery Fresnel shell + A5 ribbons/bolts + A2 sparks).
 *                                   Writes RGB ONLY (preserves _hdrTex.a mask), depthWrite=NO.
 *   P3-P7 vfx_encode_post         : After P2 resolves _hdrTex (1x RGBA16F, NO ShaderWrite)
 *                                   and _depthTex (1x Depth32F, Min, NO ShaderWrite):
 *                                   P3 compute splat (A0/A1 + depth_down + hot_tile + emit),
 *                                   P4 540p A3 6-way puffs + Orrery L8 god rays,
 *                                   P5 540p distortion (skipped if dist_count == 0),
 *                                   P6 1080p splat resolve+clear ([[color(0)]]) + QuadRef,
 *                                   P7 optional 5-mip RG11B10F Jimenez bloom.
 *   P8  caller's composite pass   : Reads vfx_get_outputs() (bloomTex, distortTex, hasDistort).
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include "vfx_abi.h"

#ifdef __OBJC__
#import <Metal/Metal.h>
#endif

#ifdef __cplusplus
extern "C" {
#endif

typedef struct VfxSystem VfxSystem;

/* Optional CPU heightfield sampler (e.g. bow_terrain_height) over [-220, +220] m. */
typedef float (*VfxHeightFn)(float x, float z);

/* ---- Pure-C-safe lifecycle / ring / telemetry calls ---- */

void      vfx_destroy(VfxSystem *vfx);

/* Recreates resolution-dependent textures/buffers (_splatBuf, _hotTile, _halfLinZ,
 * _halfSsdcZ, _halfFx, _distortTex, _bloom[0..4]). No-op if unchanged. */
bool      vfx_resize(VfxSystem *vfx, uint32_t width, uint32_t height);

/* Returns writable pointer to the shared VfxBatch for ring slot (0..VFX_RING_SLOTS-1).
 * Caller must only access slot after its in-flight semaphore has signaled. */
VfxBatch *vfx_begin_slot(VfxSystem *vfx, uint32_t slot);

/* Copies completed GPU telemetry for ring slot (typically F-2) into *out.
 * Returns true if valid stats were available for that slot. */
bool      vfx_read_stats(const VfxSystem *vfx, uint32_t slot, VfxStats *out);

/* Feeds total frame GPU duration (ms) from MTLCommandBuffer addCompletedHandler:
 * into the asymmetric-EMA AIMD governor (setpoint 5.5 ms, panic 6.5 ms).
 * Thread-safe with respect to main-thread reads. Returns updated budget_q in [0.15, 1.0]. */
float     vfx_update_governor(VfxSystem *vfx, float gpu_ms);

/* Live editor hooks (4-frame-safe, zero waitUntilCompleted). */
bool      vfx_update_effect_desc(VfxSystem *vfx, uint32_t idx, const VfxEffectDesc *desc);
bool      vfx_update_catalog(VfxSystem *vfx, const VfxEffectDesc *descs, uint32_t count);
/* Stages a 512x512 row-major R32Float heightfield upload into height_tex before next P0. */
void      vfx_update_heightfield(VfxSystem *vfx, const float *h512);

/* ---- Objective-C / Metal API ---- */
#ifdef __OBJC__

/* Non-owning descriptor passed to vfx_create (borrowed for the duration of the call). */
typedef struct VfxInitDesc {
    __unsafe_unretained id<MTLDevice>       device;
    __unsafe_unretained id<MTLCommandQueue> queue;
    __unsafe_unretained id<MTLLibrary>      vfxLib;        /* compiled build/vfx.metallib */
    VfxHeightFn                             heightFn;      /* optional if heightData != NULL */
    const float                            *heightData;    /* optional 512*512 row-major R32F */
    const uint8_t                          *biomeData;     /* optional 256*256*4 RGBA8Unorm */
    const VfxEffectDesc                    *effectCatalog; /* optional (NULL -> zeroed/default) */
    uint32_t                                effectCount;   /* clamped to VFX_MAX_EFFECTS (128) */
    uint32_t                                a1Cap;         /* 0 -> VFX_A1_CAP; max VFX_A1_MAX_CAP */
    uint32_t                                width;         /* initial internal width (e.g. 1920) */
    uint32_t                                height;        /* initial internal height (e.g. 1080) */
    MTLPixelFormat                          colorFormat;   /* 0 -> MTLPixelFormatRGBA16Float */
    MTLPixelFormat                          depthFormat;   /* 0 -> MTLPixelFormatDepth32Float */
    MTLPixelFormat                          shadowFormat;  /* 0 -> MTLPixelFormatDepth16Unorm */
    uint32_t                                sampleCount;   /* 0 -> 4 (P2 MSAA sample count) */
    bool                                    showcaseMode;  /* enables showcase A0/A1 density */
    bool                                    enableBloom;   /* enables P7 5-mip bloom in encode_post */
} VfxInitDesc;

/* Non-owning handles owned by VfxSystem; valid until next vfx_resize or vfx_destroy. */
typedef struct VfxOutputs {
    __unsafe_unretained id<MTLBuffer>  clusterBuf;   /* 16*9*16 uint2 (18 KiB) */
    __unsafe_unretained id<MTLBuffer>  lightBuf;     /* buffer containing VfxProxyLight[] */
    uint32_t                           lightOffset;  /* byte offset of lights[0] for slot */
    uint32_t                           lightCount;   /* active lights in [0..VFX_MAX_LIGHTS] */
    __unsafe_unretained id<MTLTexture> rippleTex;    /* 256x256 RG16Float (current pond state) */
    __unsafe_unretained id<MTLTexture> distortTex;   /* half_w x half_h RGBA16Float */
    bool                               hasDistort;   /* true if P5 ran (dist_count > 0) */
    __unsafe_unretained id<MTLTexture> halfFxTex;    /* half_w x half_h RGBA16Float */
    __unsafe_unretained id<MTLTexture> halfLinZTex;  /* half_w x half_h R16Float */
    __unsafe_unretained id<MTLTexture> heightTex;    /* 512x512 R32Float */
    __unsafe_unretained id<MTLTexture> bloomTex;     /* bloom[0] RG11B10Float (nil if disabled) */
    VfxOrreryState                     orreryState;  /* latched state for slot */
} VfxOutputs;

/* Allocates MTLHeap pools, compiles PSOs, runs one-time startup bakers (~4-9 ms),
 * and initializes pools synchronously on desc->queue. Returns NULL on failure. */
VfxSystem *vfx_create(const VfxInitDesc *desc);

/* Connects horde_host's Private death-event buffers for P0 death_bridge.
 *   deathEventsBuf : BowDeathEvent[BOW_MAX_DEATH_EVENTS] (128 KiB)
 *   deathCountBuf  : 128 B aligned; first uint is atomic_uint raw_count
 * Pass nil, nil to detach. */
void vfx_set_death_source(VfxSystem *vfx,
                          id<MTLBuffer> deathEventsBuf,
                          id<MTLBuffer> deathCountBuf);

/* P0: Encodes pre-scene concurrent compute pass.
 * waitFence (nullable): waited before P0 (e.g. after horde P0 writes deathEventsBuf).
 * updateFence (nullable): updated at end of P0 (e.g. fPre waited by P1/P2). */
void vfx_encode_pre(VfxSystem *vfx,
                    id<MTLCommandBuffer> cb,
                    uint32_t slot,
                    const VfxFrameGpu *frame,
                    id<MTLFence> waitFence,
                    id<MTLFence> updateFence);

/* P1: Encodes Orrery L1 + A4 hero-shard shadow casters into caller's shadow encoder. */
void vfx_encode_shadow(VfxSystem *vfx,
                       id<MTLRenderCommandEncoder> enc,
                       uint32_t slot);

/* P2 (opaque): Encodes Orrery L1 + A4 (8 indirect draws) into caller's 4x MSAA encoder.
 * shadowTex may be nil (falls back to internal 1x1 depth=1.0 texture). */
void vfx_encode_inpass_opaque(VfxSystem *vfx,
                              id<MTLRenderCommandEncoder> enc,
                              uint32_t slot,
                              id<MTLTexture> shadowTex);

/* P2 (transparent): Encodes Orrery Fresnel shell + A5 ribbons/bolts + A2 sparks.
 * Caller has already set viewport z in [0.04, 1.0] and drawn _pVm and _pWater. */
void vfx_encode_inpass_trans(VfxSystem *vfx,
                             id<MTLRenderCommandEncoder> enc,
                             uint32_t slot);

/* P3-P6 (+ optional P7 5-mip bloom): Encodes post-scene VFX passes on cb.
 * hdrTex   : 1x RGBA16Float (NO ShaderWrite; P6 renders into it via Load->Store).
 * depthTex : 1x Depth32Float (Min-resolved, NO ShaderWrite).
 * shadowTex: 2048^2 Depth16Unorm (nullable; sampled by P4 A3 6-way puffs).
 * waitFence (nullable): e.g. fScene updated at end of P2.
 * updateFence (nullable): updated after the final pass (P6 or P7) for P8. */
void vfx_encode_post(VfxSystem *vfx,
                     id<MTLCommandBuffer> cb,
                     uint32_t slot,
                     id<MTLTexture> hdrTex,
                     id<MTLTexture> depthTex,
                     id<MTLTexture> shadowTex,
                     id<MTLFence> waitFence,
                     id<MTLFence> updateFence);

/* Returns current output handles for the given ring slot (for P2 world lighting/water & P8). */
VfxOutputs vfx_get_outputs(const VfxSystem *vfx, uint32_t slot);

#endif /* __OBJC__ */

#ifdef __cplusplus
}
#endif

#endif /* BOW_VFX_MAC_H */