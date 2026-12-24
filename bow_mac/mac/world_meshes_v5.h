#ifndef BOW_WORLD_MESHES_V5_H
#define BOW_WORLD_MESHES_V5_H

/*
 * bow v5 — Procedural UV-Mapped, Tangent-Framed World Prop & Foliage Mesh Bank
 *
 * Packs all 6 PROP_* world meshes (split into separate `opaque` and `foliage`
 * slices so opaque keeps 100% TBDR HSR with MTLCullModeBack and foliage cards
 * render with alpha-to-coverage / alpha > 0.45 and MTLCullModeNone) plus 2
 * crossed-card scatter tufts (wildflower, reed) into one shared WorldVertV5 VB
 * (48 B, align 4) and one shared uint32_t IB (MTLIndexTypeUInt32).
 *
 * Conventions:
 *   - Right-handed Y-up local space; all opaque triangles are CCW front-facing.
 *   - Indices inside each slice are LOCAL to that slice (0..vertexCount-1),
 *     matching OrreryMeshBank / EnemyMeshBank: callers MUST pass
 *     `baseVertex:(NSInteger)slice.baseVertex` and
 *     `indexBufferOffset:(NSUInteger)slice.indexOffset * sizeof(uint32_t)`.
 *   - `tan_oct_sign`: snorm16x2 octahedral unit tangent (lo=x, hi=y, exact
 *     match with `horde_pack_oct_snorm16` in bow/shaders/horde_common.h).
 *     Bitangent sign lives in `meta` flags bit 2 (`WV5_FLAG_BITAN_NEG`):
 *       B = cross(N, T) * ((flags & WV5_FLAG_BITAN_NEG) ? -1.0f : 1.0f).
 *   - `PROP_ARCH` preserves exact bow_core geometry: pillars at x = +/-3.15 m,
 *     4.46 m clear open span (|x| >= 2.23 m), local crown y = 8.80 m
 *     (= 14.0 m world-space crown on the 5.2 m arch knoll, matching
 *     ORRERY_ARCH_CROWN_Y and sim.blood arrow collision).
 *   - `PROP_TARGET` preserves exact v2 / sim.blood disc dimensions:
 *     cy = 1.42 m, cz = 0.08 m, r = 0.74 m, half_t = 0.10 m, tilt = -0.16 rad.
 *     Front-face vertices carry `sub_kind = WV5_SUB_TARGET_FACE`, polar UVs in
 *     [0, 1]^2 centered at (0.5, 0.5), and `uv_scale = radial_r` in [0, 1].
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "host_mac.h"
#include "pbr_textures.h"

#ifdef __OBJC__
#import <Metal/Metal.h>
#endif

#ifdef __cplusplus
extern "C" {
#endif

enum {
    WV5_FLAG_FOLIAGE_CARD = 1u << 0, /* sample folAlbedoA/folNrmRt instead of pbr* */
    WV5_FLAG_TWO_SIDED    = 1u << 1, /* double-sided lighting / no backface cull */
    WV5_FLAG_BITAN_NEG    = 1u << 2, /* B = -cross(N, T) */
    WV5_FLAG_EMISSIVE     = 1u << 3, /* subtle inlaid rune glow */
};

enum {
    WV5_SUB_DEFAULT      = 0u,
    WV5_SUB_TARGET_FACE  = 1u, /* painted archery target front face (uv_scale = r in [0,1]) */
    WV5_SUB_TARGET_STRAW = 2u, /* unpainted coiled straw rim / back */
    WV5_SUB_RUNE_TRIM    = 3u, /* inlaid bronze-gold rune trim / carved groove */
    WV5_SUB_MOSS_CAP     = 4u, /* mossy top slab / cushion moss */
    WV5_SUB_CANOPY_TIP   = 5u, /* outer sunlit foliage card */
};

enum {
    WV5_SCATTER_WILDFLOWER = 0u, /* crossed 3-card FOL_WILDFLOWER tuft */
    WV5_SCATTER_REED       = 1u, /* crossed 3-card FOL_GRASS_REED tuft */
    WV5_SCATTER_COUNT      = 2u,
};

typedef struct WorldVertV5 { /* 48 B, align 4 — zero 3-lane vectors */
    float    px, py, pz, u;   /*  0..15: local pos (m) + UV.x */
    float    nx, ny, nz, v;   /* 16..31: unit normal + UV.y */
    uint32_t tan_oct_sign;    /* 32..35: snorm16x2 octahedral tangent (lo=x, hi=y) */
    uint32_t color_rgba8;     /* 36..39: sRGB vertex tint RGB + linear AO in A */
    uint32_t meta;            /* 40..43: pbr_mat_or_fol:8 | sub_kind:8 | wind_w:8 | flags:8 */
    float    uv_scale;        /* 44..47: auxiliary (radial r for target, else 1.0) */
} WorldVertV5;

typedef struct WorldMeshSliceV5 { /* 16 B, align 4 */
    uint32_t indexOffset; /*  0.. 3: start index in uint32_t elements (NOT bytes) */
    uint32_t indexCount;  /*  4.. 7: number of uint32_t indices (multiple of 3) */
    uint32_t baseVertex;  /*  8..11: vertex offset added to each slice-local index */
    uint32_t vertexCount; /* 12..15: number of WorldVertV5 vertices in slice */
} WorldMeshSliceV5;

static inline uint32_t wv5_pack_meta(uint8_t mat_or_fol,
                                     uint8_t sub_kind,
                                     uint8_t wind_w,
                                     uint8_t flags) {
    return (uint32_t)mat_or_fol
         | ((uint32_t)sub_kind << 8u)
         | ((uint32_t)wind_w   << 16u)
         | ((uint32_t)flags    << 24u);
}

static inline uint32_t wv5_pack_rgba8(uint8_t r, uint8_t g, uint8_t b, uint8_t a) {
    return (uint32_t)r
         | ((uint32_t)g << 8u)
         | ((uint32_t)b << 16u)
         | ((uint32_t)a << 24u);
}

#ifdef __cplusplus
static_assert(sizeof(WorldVertV5) == 48 && alignof(WorldVertV5) == 4, "WorldVertV5 size/align");
static_assert(offsetof(WorldVertV5, nx) == 16 && offsetof(WorldVertV5, tan_oct_sign) == 32, "WorldVertV5 off a");
static_assert(offsetof(WorldVertV5, color_rgba8) == 36 && offsetof(WorldVertV5, meta) == 40 && offsetof(WorldVertV5, uv_scale) == 44, "WorldVertV5 off b");
static_assert(sizeof(WorldMeshSliceV5) == 16 && alignof(WorldMeshSliceV5) == 4, "WorldMeshSliceV5 size/align");
#else
_Static_assert(sizeof(WorldVertV5) == 48 && _Alignof(WorldVertV5) == 4, "WorldVertV5 size/align");
_Static_assert(offsetof(WorldVertV5, nx) == 16 && offsetof(WorldVertV5, tan_oct_sign) == 32, "WorldVertV5 off a");
_Static_assert(offsetof(WorldVertV5, color_rgba8) == 36 && offsetof(WorldVertV5, meta) == 40 && offsetof(WorldVertV5, uv_scale) == 44, "WorldVertV5 off b");
_Static_assert(sizeof(WorldMeshSliceV5) == 16 && _Alignof(WorldMeshSliceV5) == 4, "WorldMeshSliceV5 size/align");
#endif

#ifdef __OBJC__

/* Owns vb and ib under ARC (__strong). Zero-initialize before calling world_meshes_v5_build. */
typedef struct WorldMeshBankV5 {
    __strong id<MTLBuffer> vb; /* WorldVertV5[totalVertices], MTLResourceStorageModeShared */
    __strong id<MTLBuffer> ib; /* uint32_t[totalIndices], MTLIndexTypeUInt32 */
    WorldMeshSliceV5       opaque[PROP_KIND_COUNT];    /* opaque TBDR HSR slices */
    WorldMeshSliceV5       foliage[PROP_KIND_COUNT];   /* alpha-cutout card slices (0 if none) */
    WorldMeshSliceV5       scatter[WV5_SCATTER_COUNT]; /* [0]=wildflower, [1]=reed */
    WorldMeshSliceV5       wildflower;                 /* copy of scatter[WV5_SCATTER_WILDFLOWER] */
    WorldMeshSliceV5       reed;                       /* copy of scatter[WV5_SCATTER_REED] */
    uint32_t               totalVertices;
    uint32_t               totalIndices;
    uint32_t               totalBytes;
} WorldMeshBankV5;

/* Builds all v5 prop + scatter meshes and uploads vb/ib. Returns false on failure. */
bool world_meshes_v5_build(id<MTLDevice> dev, WorldMeshBankV5 *out);

/* Releases vb/ib and zeroes all slice metadata. Safe on NULL or empty bank. */
void world_meshes_v5_release(WorldMeshBankV5 *bank);

#endif /* __OBJC__ */

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* BOW_WORLD_MESHES_V5_H */