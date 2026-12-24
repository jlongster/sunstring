#ifndef BOW_ENEMY_MESHES_H
#define BOW_ENEMY_MESHES_H

/*
 * bow v3 — Procedural Enemy Mega-VB / IB & Part-Pivot Bank (C23 / ObjC ARC)
 *
 * Packs all 5 faceted-shard enemy archetypes x 4 LODs (LOD0..3) into a single
 * 16 B-per-vertex mega-VB and a single uint16_t mega-IB (target < 96 KiB total),
 * plus 40 x 16 B = 640 B of PartPivotC entries (8 parts/archetype = 128 B line).
 *
 * Conventions:
 *   - Local space: root at (0, 0, 0) on ground, +Y up, +Z forward.
 *   - Indices are uint16_t relative to `slice.baseVertex` (0..vertexCount-1).
 *   - `slices[0][3]` (Skitterer LOD3): 4-tri 3D shard (opaque PSO).
 *   - `slices[1..4][3]` (other LOD3): 2-tri unit billboard quad for hemi-oct
 *     impostors (and reused for S-LOD2 sun-facing shadow quads).
 *   - `part_id == 0`: body/root; `part_id == 1`: primary weakpoint (head/core);
 *     `part_id == 2..7`: limbs, wings, orbiting shards, breakable crystals.
 *   - `PartPivotC` encoding matches `PartPivot` in bow/shaders/horde_common.h:
 *       pivot_axis = half4(px, py, pz, mode)   [mode 0..6]
 *       amp_phase  = half4(amp, phase_off, freq_mul, bob_y)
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

typedef struct EnemyVertC { /* 16 B — exact match with MSL EnemyVert */
    uint16_t pos_ao[4];  /*  0..7 : packed IEEE-754 FP16 (x, y, z, ao) */
    int16_t  nrm_oct[2]; /*  8..11: octahedral normal snorm16 [-32767, 32767] */
    uint8_t  meta[4];    /* 12..15: { part_id, ENEMY_MAT_*, anim_w, emiss } */
} EnemyVertC;

typedef struct PartPivotC { /* 16 B — exact match with MSL PartPivot */
    uint16_t pivot_axis[4]; /*  0..7 : packed FP16 (px, py, pz, mode) */
    uint16_t amp_phase[4];  /*  8..15: packed FP16 (amp, phase_off, freq, bob_y) */
} PartPivotC;

typedef struct EnemyMeshSlice { /* 16 B — exact match with MSL HordeMeshSliceGpu */
    uint32_t indexOffset; /*  0: start index in uint16_t IB */
    uint32_t indexCount;  /*  4: number of indices (multiple of 3) */
    uint32_t baseVertex;  /*  8: added to each uint16_t index */
    uint32_t vertexCount; /* 12: number of vertices in this slice */
} EnemyMeshSlice;

HORDE_SA(sizeof(EnemyVertC)     == 16, "EnemyVertC size");
HORDE_SA(sizeof(PartPivotC)     == 16, "PartPivotC size");
HORDE_SA(sizeof(EnemyMeshSlice) == 16 && HORDE_ALIGNOF(EnemyMeshSlice) == 4, "EnemyMeshSlice size/align");
HORDE_SA(HORDE_OFFSETOF(EnemyVertC, nrm_oct) == 8 && HORDE_OFFSETOF(EnemyVertC, meta) == 12, "EnemyVertC off");
HORDE_SA(HORDE_OFFSETOF(PartPivotC, amp_phase) == 8, "PartPivotC off");

/* Fills `out[0..4]` with the canonical §8 archetype stats (matches MSL horde_default_arch_spec). */
void enemy_default_arch_specs(HordeArchSpec out[HORDE_ARCH_COUNT]);

#ifdef __OBJC__

typedef struct EnemyMeshBank {
    id<MTLBuffer>  vb;          /* EnemyVertC[totalVerts] */
    id<MTLBuffer>  ib;          /* uint16_t[totalIndices] */
    id<MTLBuffer>  pivotBuf;    /* PartPivotC[40] = 640 B */
    EnemyMeshSlice slices[HORDE_ARCH_COUNT][HORDE_LOD_COUNT]; /* [5][4] */
    uint32_t       totalVerts;
    uint32_t       totalIndices;
    uint32_t       totalBytes;  /* vb + ib + pivotBuf bytes */
} EnemyMeshBank;

/* Builds all 5 archetypes x LOD0..3 and uploads vb, ib, and pivotBuf. */
bool enemy_meshes_build(id<MTLDevice> dev, EnemyMeshBank *out);

#endif /* __OBJC__ */

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* BOW_ENEMY_MESHES_H */
