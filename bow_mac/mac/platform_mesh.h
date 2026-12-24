#ifndef BOW_PLATFORM_MESH_H
#define BOW_PLATFORM_MESH_H

/*
 * bow v4 — Procedural Ancient Limestone & Timber Archer Platform Mesh Builder
 *
 * Given an array of BowPlatform descriptors from bow_core, builds one static
 * CCW world-space vertex buffer (PlatVert, 32 B) and uint32_t index buffer
 * (MTLIndexTypeUInt32) covering all towers, jump-steps, sky-bridges, and
 * inlaid-rune jump-pads.
 *
 * All triangles are CCW front-facing in right-handed Y-up coordinates.
 * Pure C23 translation units may include this header safely; Metal-typed
 * structs and entry points are guarded by `#ifdef __OBJC__`.
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include "host_mac.h"

#ifdef __OBJC__
#import <Metal/Metal.h>
#endif

#ifdef __cplusplus
extern "C" {
#endif

enum {
    PLAT_MAT_LIMESTONE = 0u, /* weathered limestone masonry */
    PLAT_MAT_TRIM      = 1u, /* carved trim / dark stone / iron brazier bowl */
    PLAT_MAT_DECK      = 2u, /* mossy deck flagstone */
    PLAT_MAT_TIMBER    = 3u, /* warm timber planks & beams */
    PLAT_MAT_EMBER     = 4u, /* pulsing HDR brazier ember glow */
    PLAT_MAT_RUNE      = 5u, /* pulsing HDR jump-pad rune cyan/gold glow */
};

/* Exact byte match with PlatVert in bow/shaders/bow.metal (32 B, align 4). */
typedef struct PlatVert {
    float    px, py, pz, ao; /*  0..15: world-space position (m) + baked AO [0, 1] */
    float    nx, ny, nz;     /* 16..27: world-space unit normal */
    uint32_t mat;            /* 28..31: PLAT_MAT_* */
} PlatVert;

#ifdef __cplusplus
static_assert(sizeof(PlatVert) == 32 && alignof(PlatVert) == 4, "PlatVert size/align");
static_assert(offsetof(PlatVert, nx) == 16 && offsetof(PlatVert, mat) == 28, "PlatVert offsets");
#else
_Static_assert(sizeof(PlatVert) == 32 && _Alignof(PlatVert) == 4, "PlatVert size/align");
_Static_assert(offsetof(PlatVert, nx) == 16 && offsetof(PlatVert, mat) == 28, "PlatVert offsets");
#endif

#ifdef __OBJC__
/* Owns vb and ib under ARC (__strong). Zero-initialize before calling platform_mesh_build. */
typedef struct PlatformMeshBank {
    __strong id<MTLBuffer> vb; /* PlatVert[vertexCount], MTLResourceStorageModeShared */
    __strong id<MTLBuffer> ib; /* uint32_t[indexCount], MTLIndexTypeUInt32 */
    uint32_t vertexCount;
    uint32_t indexCount;
} PlatformMeshBank;

/*
 * Builds a single static world-space VB/IB for `plats[0..count-1]`.
 * When `count == 0`, clears `out` and returns true. Returns false on OOM or
 * invalid `dev`/`out`.
 */
bool platform_mesh_build(id<MTLDevice> dev,
                         const BowPlatform *plats,
                         uint32_t count,
                         PlatformMeshBank *out);

/* Releases vb/ib and zeroes counts. Safe on an already-empty bank. */
void platform_mesh_release(PlatformMeshBank *bank);
#endif /* __OBJC__ */

#ifdef __cplusplus
}
#endif

#endif /* BOW_PLATFORM_MESH_H */
