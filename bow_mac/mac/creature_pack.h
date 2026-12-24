#ifndef BOW_CREATURE_PACK_H
#define BOW_CREATURE_PACK_H

/*
 * bow v3 — Binary Creature Pack (`creatures.bcr`, BCR1) Loader (C23 / ObjC ARC)
 *
 * Loads Blender-rigged, 4-bone GPU-skinned creatures packed by
 * `bow/tools/pack_creatures.py` into untracked Shared Metal buffers:
 *   - vb          : SkinnedVert32C[total_verts]   (32 B/vert)
 *   - ib          : uint16_t[total_indices]       (relative to slice.baseVertex)
 *   - batBuf      : half4[total_bone_mats * 3]    (24 B per (clip, frame, bone))
 *   - archMetaBuf : BcrArchMeta[HORDE_ARCH_COUNT] (8 * 192 B = 1536 B)
 *
 * Zero 3-lane vectors, exact 16 B-aligned sections, byte-for-byte match with
 * `SkinnedVert32`, `CreatureClipMeta`, and `CreatureArchMeta` in
 * `bow/shaders/horde_common.h`.
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "horde_abi.h"
#include "enemy_meshes.h"

#ifdef __OBJC__
#import <Metal/Metal.h>
#endif

#ifdef __cplusplus
extern "C" {
#endif

#define BCR_MAGIC             0x31524342u /* "BCR1" little-endian */
#define BCR_VERSION           1u
#define BCR_ARCH_COUNT        HORDE_ARCH_COUNT /* 8 (v6); loader also accepts legacy 5 */
#define BCR_ARCH_COUNT_LEGACY 5u
#define BCR_MAX_BONES      28u
#define BCR_LOD_COUNT      3u          /* LOD0..2 in file; LOD3 is billboard quad */
#define BCR_CLIP_COUNT     4u          /* 0=idle, 1=run, 2=attack, 3=hit */
#define BCR_BONE_MAT_BYTES 24u         /* 3 * half4 = 12 IEEE-754 FP16s */
#define BCR_FLAG_HAS_QUAD  (1u << 0)   /* pad[0..3] holds LOD3 billboard quad slice */

typedef struct BcrHeader { /* 64 B, align 4 */
    uint32_t magic;           /*  0..3 : BCR_MAGIC ("BCR1") */
    uint32_t version;         /*  4..7 : BCR_VERSION (1) */
    uint32_t arch_count;      /*  8..11: BCR_ARCH_COUNT (8) or legacy 5 */
    uint32_t total_verts;     /* 12..15: SkinnedVert32C count (incl. quad) */
    uint32_t total_indices;   /* 16..19: uint16_t count (incl. quad) */
    uint32_t total_bone_mats; /* 20..23: 3x4 FP16 matrices (24 B each) */
    uint32_t verts_offset;    /* 24..27: 16 B-aligned byte offset */
    uint32_t indices_offset;  /* 28..31: 16 B-aligned byte offset */
    uint32_t bones_offset;    /* 32..35: 16 B-aligned byte offset */
    uint32_t flags;           /* 36..39: BCR_FLAG_* */
    uint32_t pad[6];          /* 40..63: [0..3] = quad {idxOff, idxCnt, baseV, vCnt} */
} BcrHeader;

typedef struct BcrClipMeta { /* 16 B, align 4 — matches MSL CreatureClipMeta */
    uint32_t first_mat;   /*  0..3 : index into bone_mats (stride = bone_count/frame) */
    uint32_t frame_count; /*  4..7 : frames in clip */
    uint32_t loop;        /*  8..11: 1 = looping, 0 = clamped */
    float    fps;         /* 12..15: playback framerate (e.g. 24.0) */
} BcrClipMeta;

typedef struct BcrArchMeta { /* 192 B (12 * 16 B), align 4 — matches MSL CreatureArchMeta */
    uint32_t       present;               /*   0..3  : 1 if loaded from .cjson */
    uint32_t       bone_count;            /*   4..7  : 1..BCR_MAX_BONES */
    uint32_t       head_bone;             /*   8..11 : 0..bone_count-1 */
    uint32_t       pad0;                  /*  12..15 */
    float          head_local[4];         /*  16..31 : x, y, z, head_r (Metal bind-pose m) */
    float          bounds_min[4];         /*  32..47 : x, y, z, 0 */
    float          bounds_max[4];         /*  48..63 : x, y, z, 0 */
    float          radius;                /*  64..67 : horizontal hitbox radius (m) */
    float          height;                /*  68..71 : vertical hitbox height (m) */
    float          pad1;                  /*  72..75 */
    float          pad2;                  /*  76..79 */
    EnemyMeshSlice lods[BCR_LOD_COUNT];   /*  80..127: LOD0, LOD1, LOD2 (3 * 16 B) */
    BcrClipMeta    clips[BCR_CLIP_COUNT]; /* 128..191: idle, run, attack, hit (4 * 16 B) */
} BcrArchMeta;

typedef struct SkinnedVert32C { /* 32 B, align 4 — matches MSL SkinnedVert32 */
    uint16_t pos_ao[4];     /*  0..7 : IEEE-754 FP16 (x, y, z, ao) */
    int16_t  nrm_oct[2];    /*  8..11: octahedral normal snorm16 [-32767, 32767] */
    uint8_t  color_rgba[4]; /* 12..15: sRGB R, G, B, A = roughness 0..255 */
    uint8_t  joints[4];     /* 16..19: 4 bone indices 0..bone_count-1 */
    uint8_t  weights[4];    /* 20..23: 4 weights summing to 255, sorted descending */
    uint8_t  meta[4];       /* 24..27: mat_id, part_id, emissive, flags */
    uint32_t pad;           /* 28..31: 0 */
} SkinnedVert32C;

HORDE_SA(sizeof(BcrHeader)      == 64  && HORDE_ALIGNOF(BcrHeader)      == 4, "BcrHeader size/align");
HORDE_SA(sizeof(BcrClipMeta)    == 16  && HORDE_ALIGNOF(BcrClipMeta)    == 4, "BcrClipMeta size/align");
HORDE_SA(sizeof(BcrArchMeta)    == 192 && HORDE_ALIGNOF(BcrArchMeta)    == 4, "BcrArchMeta size/align");
HORDE_SA(sizeof(SkinnedVert32C) == 32  && HORDE_ALIGNOF(SkinnedVert32C) == 4, "SkinnedVert32C size/align");

HORDE_SA(HORDE_OFFSETOF(BcrArchMeta, head_local) == 16 &&
         HORDE_OFFSETOF(BcrArchMeta, bounds_min) == 32 &&
         HORDE_OFFSETOF(BcrArchMeta, bounds_max) == 48 &&
         HORDE_OFFSETOF(BcrArchMeta, radius)     == 64 &&
         HORDE_OFFSETOF(BcrArchMeta, lods)       == 80 &&
         HORDE_OFFSETOF(BcrArchMeta, clips)      == 128, "BcrArchMeta offsets");

HORDE_SA(HORDE_OFFSETOF(SkinnedVert32C, nrm_oct)    == 8  &&
         HORDE_OFFSETOF(SkinnedVert32C, color_rgba) == 12 &&
         HORDE_OFFSETOF(SkinnedVert32C, joints)     == 16 &&
         HORDE_OFFSETOF(SkinnedVert32C, weights)    == 20 &&
         HORDE_OFFSETOF(SkinnedVert32C, meta)       == 24 &&
         HORDE_OFFSETOF(SkinnedVert32C, pad)        == 28, "SkinnedVert32C offsets");

/*
 * Updates `specs[a]` hitbox geometry (radius, height, head_y, head_r, and
 * ground hgrid_tier for non-flying archetypes) from every present `meta[a]`,
 * leaving combat stats (hp, speed, crit_mult, blast_r, is_flying, etc.) intact.
 */
void creature_pack_apply_arch_specs(
    const BcrArchMeta meta[HORDE_ARCH_COUNT],
    HordeArchSpec specs[HORDE_ARCH_COUNT]);

#ifdef __OBJC__

typedef struct CreaturePack {
    id<MTLBuffer>  vb;          /* SkinnedVert32C[totalVerts] */
    id<MTLBuffer>  ib;          /* uint16_t[totalIndices] */
    id<MTLBuffer>  batBuf;      /* half4[totalBoneMats * 3] (24 B/mat) */
    id<MTLBuffer>  archMetaBuf; /* BcrArchMeta[HORDE_ARCH_COUNT] */
    BcrArchMeta    archMeta[HORDE_ARCH_COUNT];
    EnemyMeshSlice slices[HORDE_ARCH_COUNT][HORDE_LOD_COUNT]; /* LOD0..2 + LOD3 quad */
    EnemyMeshSlice quadSlice;
    uint32_t       presentMask; /* bit a = 1 if archMeta[a].present != 0 */
    uint32_t       presentCount;
    uint32_t       totalVerts;
    uint32_t       totalIndices;
    uint32_t       totalBoneMats;
    uint32_t       totalBytes;  /* file size in bytes */
    char           loadedPath[512];
} CreaturePack;

/*
 * Searches for and loads `creatures.bcr` in order:
 *   1. `explicitPath` (if non-NULL and non-empty)
 *   2. `<exe_dir>/creatures.bcr`
 *   3. `<exe_dir>/../assets/creatures.bcr`
 *   4. `assets/creatures.bcr`
 *   5. `build/creatures.bcr`
 * Validates header, alignments, section bounds, and per-arch slices/clips,
 * uploads untracked Shared Metal buffers, and populates `out`.
 * Returns true if at least one archetype was loaded cleanly.
 */
bool creature_pack_load(
    id<MTLDevice> dev,
    const char *explicitPath,
    CreaturePack *out);

#endif /* __OBJC__ */

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* BOW_CREATURE_PACK_H */