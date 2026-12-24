#ifndef BOW_ORRERY_MESH_H
#define BOW_ORRERY_MESH_H

/*
 * bow v3 — Procedural Helion Orrery & A4 Mesh Bank (Phase 0 Contract)
 *
 * Zero external assets. Builds one shared vertex buffer (VfxMeshVert, 32 B) and
 * one shared index buffer (uint32_t, MTLIndexTypeUInt32) holding:
 *   - ring[0..2]   : 3 fractured obsidian-and-gold gimbal rings (R = 6.5, 4.9, 3.4 m)
 *   - shards       : 24 orbiting fractured shards (part = 0..23 in mat_part)
 *   - spires       : 2 polar spires (part = 0..1 in mat_part)
 *   - coreSphere   : event-horizon void sphere (radius = VFX_ORRERY_R_EH = 1.55 m)
 *   - shellSphere  : unit sphere (radius = 1.0 m; scaled in vfx_orrery_shell_vs)
 *   - a4[0..7]     : 4 archetypes x 2 LODs (index = arch * 2 + lod), each centered
 *                    at origin and normalized to ~1.0 m bounding radius:
 *                      arch 0 (VFX_MESH_CRYSTAL) : LOD0 ~24 tris, LOD1 ~8 tris
 *                      arch 1 (VFX_MESH_ROCK)    : LOD0 ~20 tris, LOD1 ~8 tris
 *                      arch 2 (VFX_MESH_OBSIDIAN): LOD0 ~16 tris, LOD1 ~6 tris (Voronoi)
 *                      arch 3 (VFX_MESH_LEAF)    : LOD0 ~6  tris, LOD1 ~2 tris (curved)
 *
 * All triangles are CCW front-facing in right-handed coordinates.
 * Index type is ALWAYS uint32_t (MTLIndexTypeUInt32).
 * Indices inside each slice are LOCAL to that slice (0..vertexCount-1), so
 * callers MUST pass slice.baseVertex when drawing (and slice.indexOffset * 4
 * as indexBufferOffset, or slice.indexOffset as VfxDrawIndexedArgs.indexStart).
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

#define VFX_MESH_INDEX_BYTES 4u /* uint32_t / MTLIndexTypeUInt32 */
#define VFX_ORRERY_RING_COUNT 3u

/* Exact byte match with VfxMeshVert in bow/shaders/vfx_common.h (zero 3-lane vectors). */
typedef struct VfxMeshVert { /* 32 B, align 4 */
    float    px, py, pz, ao; /*  0..15: local position (m) + baked vertex AO [0, 1] */
    float    nx, ny, nz;     /* 16..27: local unit normal */
    uint32_t mat_part;       /* 28..31: mat:8 | part:8 | u_u8:8 | v_u8:8 (vfx_pack_vert_mat_part) */
} VfxMeshVert;

/* Exact byte match with uint4 a4_slices[8] in vfx_finalize_inpass. */
typedef struct VfxMeshSlice { /* 16 B, align 4 */
    uint32_t indexOffset;    /*  0.. 3: start index in uint32_t elements (NOT bytes) */
    uint32_t indexCount;     /*  4.. 7: number of uint32_t indices (multiple of 3) */
    uint32_t baseVertex;     /*  8..11: vertex offset added to each index */
    uint32_t vertexCount;    /* 12..15: number of VfxMeshVert vertices in slice */
} VfxMeshSlice;

#ifdef __cplusplus
static_assert(sizeof(VfxMeshVert) == 32 && alignof(VfxMeshVert) == 4, "VfxMeshVert size/align");
static_assert(sizeof(VfxMeshSlice) == 16 && alignof(VfxMeshSlice) == 4, "VfxMeshSlice size/align");
static_assert(offsetof(VfxMeshVert, nx) == 16 && offsetof(VfxMeshVert, mat_part) == 28, "VfxMeshVert offsets");
#else
_Static_assert(sizeof(VfxMeshVert) == 32 && _Alignof(VfxMeshVert) == 4, "VfxMeshVert size/align");
_Static_assert(sizeof(VfxMeshSlice) == 16 && _Alignof(VfxMeshSlice) == 4, "VfxMeshSlice size/align");
_Static_assert(offsetof(VfxMeshVert, nx) == 16 && offsetof(VfxMeshVert, mat_part) == 28, "VfxMeshVert offsets");
#endif

#ifdef __OBJC__
/* Owns vb and ib under ARC (__strong). Zero-initialize before calling orrery_mesh_build. */
typedef struct OrreryMeshBank {
    __strong id<MTLBuffer> vb; /* VfxMeshVert[totalVertices], MTLResourceStorageModeShared or Private */
    __strong id<MTLBuffer> ib; /* uint32_t[totalIndices], MTLIndexTypeUInt32 */
    uint32_t     totalVertices;
    uint32_t     totalIndices;
    VfxMeshSlice ring[VFX_ORRERY_RING_COUNT];
    VfxMeshSlice shards;
    VfxMeshSlice spires;
    VfxMeshSlice coreSphere;
    VfxMeshSlice shellSphere;
    VfxMeshSlice a4[VFX_A4_BUCKET_COUNT]; /* [arch * 2 + lod] */
} OrreryMeshBank;

/* Builds all procedural Orrery + A4 meshes into out->vb / out->ib. Returns false on failure. */
bool orrery_mesh_build(id<MTLDevice> dev, OrreryMeshBank *out);

/* Releases vb/ib and zeroes all slice metadata. Safe on already-empty bank. */
void orrery_mesh_release(OrreryMeshBank *bank);
#endif /* __OBJC__ */

#ifdef __cplusplus
}
#endif

#endif /* BOW_ORRERY_MESH_H */