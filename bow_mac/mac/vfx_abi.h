#ifndef BOW_VFX_ABI_H
#define BOW_VFX_ABI_H

/*
 * bow v3 — Frozen CPU <-> GPU VFX ABI (Phase 0 Contract)
 *
 * Compiles cleanly with zero warnings under BOTH:
 *   - clang -std=c23 -Wall -Wextra -Werror -fsyntax-only
 *   - clang -x objective-c -fobjc-arc -std=c23 -Wall -Wextra -Werror -fsyntax-only
 *   - xcrun -sdk macosx metal -std=metal3.2 -Wall -Wextra -Werror -fsyntax-only
 *
 * Non-negotiable invariants:
 *   - Only 32-bit scalars (float, vfx_u32 / uint32_t) cross the CPU<->GPU ABI.
 *   - ZERO 3-lane vectors (MSL float3/uint3 are 16 B, not 12 B).
 *   - Every ABI struct has alignof == 4 and sizeof % 16 == 0, with zero padding.
 *   - Locked 3-way with Blood 0.0.21 @repr(C, nopad), C23 _Static_assert, MSL static_assert.
 *   - Lives in bow/bow_mac/mac/ (Blood 0.0.21 Link rejects ".." and symlinks);
 *     Metal shaders compile with -I bow_mac/mac -I shaders and #include "vfx_abi.h".
 */

#ifdef __METAL_VERSION__
#include <metal_stdlib>
typedef uint32_t vfx_u32;
typedef int32_t  vfx_i32;
#define VFX_INLINE         inline
#define VFX_SA(cond, msg)  static_assert((cond), msg)
#define VFX_ALIGNOF(T)     alignof(T)
#define VFX_OFFSETOF(T, m) __builtin_offsetof(T, m)
#else
#include <stddef.h>
#include <stdint.h>
typedef uint32_t vfx_u32;
typedef int32_t  vfx_i32;
#if defined(__clang__) || defined(__GNUC__)
#define VFX_INLINE         static inline __attribute__((unused))
#else
#define VFX_INLINE         static inline
#endif
#ifdef __cplusplus
#define VFX_SA(cond, msg)  static_assert((cond), msg)
#define VFX_ALIGNOF(T)     alignof(T)
#else
#define VFX_SA(cond, msg)  _Static_assert((cond), msg)
#define VFX_ALIGNOF(T)     _Alignof(T)
#endif
#define VFX_OFFSETOF(T, m) offsetof(T, m)
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

/* ============================================================================
 * 1. Version, Hash & Capacity Constants
 * ============================================================================ */

#define VFX_ABI_VERSION             3u
/* FNV-1a 32-bit of:
 * "bow.vfx.abi.v3:hdr64,orr64,cmd64,frc48,lgt32,dst48,fx128,st64,batch43136,stride43264,frm512,death32" */
#define VFX_ABI_HASH                0xD794479Au

#define VFX_RING_SLOTS              3u
#define VFX_MAX_CMDS                512u
#define VFX_HERO_CMD_BASE           448u    /* [448..512) reserved for VFX_PRIO_HERO */
#define VFX_MAX_FORCES              64u
#define VFX_MAX_LIGHTS              64u
#define VFX_MAX_DISTORTERS          64u
#define VFX_MAX_EFFECTS             128u
#define VFX_STATE_CARRY_SLOTS       64u

#define VFX_BATCH_BYTES             43136u
#define VFX_BATCH_STRIDE            43264u  /* 169 * 256 B (3-slot ring = 129,792 B) */

#define VFX_MAX_CPU_SPAWN           262144u
#define VFX_MAX_GPU_SPAWN           131072u
#define VFX_MAX_GPU_EVENTS          16384u

/* Pool capacities */
#define VFX_A0_MIN_COUNT            500000u
#define VFX_A0_DEFAULT_COUNT        1000000u
#define VFX_A0_MAX_COUNT            1500000u
#define VFX_A0_KNOLL_DUST_COUNT     65536u

#define VFX_A1_CAP                  1048576u /* default 1M (16 MiB); 50% ambient, 50% burst */
#define VFX_A1_MAX_CAP              2097152u /* showcase 2M (32 MiB) */
#define VFX_A2_CAP                  65536u   /* stretched capsule sparks (ping-pong x2) */
#define VFX_A3_CAP                  16384u   /* 6-way lit smoke/dust/fire/plasma puffs */
#define VFX_A4_CAP                  51200u   /* opaque mesh particles (partitioned below) */
#define VFX_A4_VIS_CAP              32768u   /* visible MeshDraw32 instances across 8 buckets */
#define VFX_A4_SHADOW_CAP           2048u    /* shadow-casting hero shards (4 arch * 512) */
#define VFX_A4_SHADOW_BUCKET_CAP    512u
#define VFX_A4_ORRERY_BASE          0u
#define VFX_A4_ORRERY_CAP           2048u    /* [0, 2048): 192 levitating rocks + Orrery debris */
#define VFX_A4_ORRERY_ROCKS         192u
#define VFX_A4_LEAF_BASE            2048u
#define VFX_A4_LEAF_CAP             16384u   /* [2048, 18432): autumn leaves */
#define VFX_A4_DEBRIS_BASE          18432u
#define VFX_A4_DEBRIS_CAP           32768u   /* [18432, 51200): pow2 overwrite ring */
#define VFX_A4_ARCH_COUNT           4u
#define VFX_A4_LOD_COUNT            2u
#define VFX_A4_BUCKET_COUNT         8u       /* arch * 2 + lod */

/* A5 ribbons: 96*64 + 512*32 + 256*16 = 6144 + 16384 + 4096 = 26624 nodes (864 strips) */
#define VFX_A5_STRIPS               864u
#define VFX_A5_NODES                26624u
#define VFX_A5_STRIPS_64_BASE       0u
#define VFX_A5_STRIPS_64_COUNT      96u      /* [0..12) reserved for Orrery L4 ribbons */
#define VFX_A5_ORRERY_RIBBONS       12u
#define VFX_A5_STRIPS_32_BASE       96u
#define VFX_A5_STRIPS_32_COUNT      512u
#define VFX_A5_STRIPS_16_BASE       608u
#define VFX_A5_STRIPS_16_COUNT      256u
#define VFX_A5_BOLTS                64u
#define VFX_A5_SEGS                 4096u    /* 64 bolts * 64 max segs */

#define VFX_QUAD_REF_CAP            32768u   /* A1 > 2.25 px quad handoff */

/* Clustered lighting grid (16 * 9 * 16 = 2304 uint2 bitmasks = 18 KiB) */
#define VFX_CLUSTER_X               16u
#define VFX_CLUSTER_Y               9u
#define VFX_CLUSTER_Z               16u
#define VFX_CLUSTER_COUNT           2304u
#define VFX_CLUSTER_Z_NEAR          0.5f
#define VFX_CLUSTER_Z_FAR           220.0f

/* Proxy light slot reservations */
#define VFX_LIGHT_SLOT_ORRERY_CORE  0u       /* R=200 m, r_s=8 m */
#define VFX_LIGHT_SLOT_ORRERY_AUX   1u       /* 1..3: rings / ground bounce */
#define VFX_LIGHT_SLOT_ARROW_BASE   4u       /* 4..19: flying / nocked arrows */
#define VFX_LIGHT_SLOT_DYN_BASE     20u      /* 20..63: bursts / embers */

/* Horde -> VFX death_bridge proportional per-frame budgets */
#define VFX_DEATH_BUDGET_SHARD      2048u
#define VFX_DEATH_BUDGET_EMBER      65536u
#define VFX_DEATH_BUDGET_SPARK      4096u

/* GPU->GPU event per-kind quotas (sum == VFX_MAX_GPU_EVENTS = 16384) */
#define VFX_EVT_QUOTA_SPARK_BOUNCE  8192u    /* max depth 2 */
#define VFX_EVT_QUOTA_EMBER_SHATTER 4096u    /* max depth 2 */
#define VFX_EVT_QUOTA_FIREWORK      2048u    /* max depth 2 */
#define VFX_EVT_QUOTA_SPLASH_WATER  2048u    /* max depth 1 */

/* Baked & auxiliary texture dimensions */
#define VFX_TILE_SIZE               16u      /* hot_tile is ceil(w/16) x ceil(h/16) */
#define VFX_BLOOM_MIPS              5u
#define VFX_CURL_RES                64u
#define VFX_SIXWAY_RES              128u
#define VFX_SIXWAY_VOL_RES          64u      /* startup scratch 3D density */
#define VFX_SIXWAY_ARCHS            4u
#define VFX_SIXWAY_FRAMES           8u
#define VFX_SIXWAY_SLICES           32u      /* arch * 8 + frame */
#define VFX_HEIGHT_RES              512u
#define VFX_HEIGHT_HALF_M           220.0f   /* [-220, +220] m in X and Z */
#define VFX_BIOME_RES               256u
#define VFX_DETAIL_RES              256u
#define VFX_HAZE_RES                128u
#define VFX_RAMP_W                  256u
#define VFX_RAMP_H                  4u
#define VFX_RIPPLE_RES              256u
#define VFX_POND_MIN_X              (-32.0f)
#define VFX_POND_MAX_X              10.0f
#define VFX_POND_MIN_Z              (-28.0f)
#define VFX_POND_MAX_Z              14.0f

/* Split-viewport depth contract (RH-ZO forward-Z, clearDepth = 1.0, Less) */
#define VFX_NEAR_Z                  0.12f
#define VFX_FAR_Z                   520.0f
#define VFX_WORLD_Z0                0.04f
#define VFX_WORLD_Z_SPAN            0.96f

/* Turitzin 2xu32 compute-splat constants (R21|Gh11 + Gl11|B21) */
#define VFX_SPLAT_SCALE             64.0f
#define VFX_SPLAT_INV_SCALE         (1.0f / 64.0f)
#define VFX_SPLAT_LANE_MAX_Q        2047u    /* ~32.0 HDR per SIMD-group add */
#define VFX_SPLAT_HOT_THRESH_Q      4096u    /* 64.0 HDR marks _hotNext[tile] = 1 */
#define VFX_SPLAT_CAP_RB_Q          0x4000u  /* 256.0 HDR cap in hot tiles */
#define VFX_SPLAT_CAP_GHI_Q         8u       /* 256.0 HDR (8 * 2048 / 64) */
#define VFX_SPLAT_LIFE_STEP_S       0.05f    /* Splat16 life_q in [1..255] -> 0.05..12.75 s */
#define VFX_SPLAT_LIFE_STEP_TICKS   6u       /* 6 ticks @ 120 Hz == 0.05 s */
#define VFX_SPLAT_QUAD_HANDOFF_PX   2.25f

/* Helion Orrery & PROP_ARCH exact world coordinates (meters) */
#define VFX_ORRERY_CX               0.0f
#define VFX_ORRERY_CY               28.5f
#define VFX_ORRERY_CZ               (-48.0f)
#define VFX_ORRERY_R_CORE           2.6f     /* full-eruption hitbox */
#define VFX_ORRERY_R_EH             1.55f    /* visual event-horizon void sphere */
#define VFX_ORRERY_R_PH             1.68f    /* photon ring radius */
#define VFX_ORRERY_R_RING           6.5f     /* outer ring radius (rings: 6.5, 4.9, 3.4 m) */
#define VFX_ORRERY_R_RING1          4.9f
#define VFX_ORRERY_R_RING2          3.4f
#define VFX_ORRERY_R_MAG            4.5f     /* arrow gravity-capture radius */
#define VFX_ARCH_CX                 0.0f
#define VFX_ARCH_CY                 5.05f
#define VFX_ARCH_CZ                 (-48.0f)
#define VFX_ARCH_CROWN_Y            14.0f
#define VFX_ARCH_GATE_R             6.6f

/* Internal 3D/VFX default resolution cap */
#define VFX_DEFAULT_MAX_W           1920u
#define VFX_DEFAULT_MAX_H           1080u

/* ============================================================================
 * 2. Enums & Bitflag Constants (all explicit vfx_u32 underlying type)
 * ============================================================================ */

/* Pool IDs (VfxEffectDesc.pool_id) */
enum : vfx_u32 {
    VFX_POOL_A0    = 0u, /* Stateless Orrery plasma (0 B) */
    VFX_POOL_A1    = 1u, /* Stateful micro-splats (Splat16, 16 B) */
    VFX_POOL_A2    = 2u, /* Stretched capsule sparks (Spark32, 32 B) */
    VFX_POOL_A3    = 3u, /* 6-way lit smoke/dust/fire/plasma (Puff48, 48 B) */
    VFX_POOL_A4    = 4u, /* Opaque mesh debris/leaves (MeshPart48, 48 B) */
    VFX_POOL_A5    = 5u, /* Ribbons & lightning (RibbonHdr64/Node32, BoltDesc64/Seg32) */
    VFX_POOL_COUNT = 6u,
};

/* Pool bitmasks (VfxForceField.kind_mask bits 8..15) */
enum : vfx_u32 {
    VFX_POOL_MASK_A0  = 1u << 0,
    VFX_POOL_MASK_A1  = 1u << 1,
    VFX_POOL_MASK_A2  = 1u << 2,
    VFX_POOL_MASK_A3  = 1u << 3,
    VFX_POOL_MASK_A4  = 1u << 4,
    VFX_POOL_MASK_A5  = 1u << 5,
    VFX_POOL_MASK_ALL = 0x3Fu,
};

/* Emitter shape kinds (VfxEffectDesc.shape_kind) */
enum : vfx_u32 {
    VFX_SHAPE_POINT      = 0u,
    VFX_SHAPE_SPHERE     = 1u,
    VFX_SHAPE_HEMISPHERE = 2u,
    VFX_SHAPE_CONE       = 3u,
    VFX_SHAPE_RING       = 4u,
    VFX_SHAPE_DISK       = 5u,
    VFX_SHAPE_SEGMENT    = 6u,
    VFX_SHAPE_BOX        = 7u,
    VFX_SHAPE_TORUS      = 8u,
};

/* Render modes (VfxEffectDesc.render_mode) */
enum : vfx_u32 {
    VFX_RENDER_SPLAT       = 0u,
    VFX_RENDER_SPARK       = 1u,
    VFX_RENDER_PUFF_6WAY   = 2u,
    VFX_RENDER_MESH_OPAQUE = 3u,
    VFX_RENDER_RIBBON      = 4u,
    VFX_RENDER_BOLT        = 5u,
};

/* Blend modes (VfxEffectDesc.atlas_child blend:4) */
enum : vfx_u32 {
    VFX_BLEND_PREMUL   = 0u, /* (One, OneMinusSourceAlpha) */
    VFX_BLEND_ADDITIVE = 1u, /* premul with alpha = 0 */
    VFX_BLEND_MIXED    = 2u, /* (lit*a + emit, a) */
    VFX_BLEND_OPAQUE   = 3u,
};

/* Color ramp LUT rows (ramp_lut 256x4 RGBA16Float) */
enum : vfx_u32 {
    VFX_RAMP_PLANCK      = 0u, /* 800-6500 K blackbody */
    VFX_RAMP_GOLD_EMBER  = 1u,
    VFX_RAMP_VIOLET_CYAN = 2u,
    VFX_RAMP_CRIMSON     = 3u,
};

/* A3 6-way atlas archetypes (arch:4) */
enum : vfx_u32 {
    VFX_PUFF_SMOKE  = 0u,
    VFX_PUFF_DUST   = 1u,
    VFX_PUFF_FIRE   = 2u,
    VFX_PUFF_PLASMA = 3u,
};

/* A4 mesh archetypes (arch:3 in MeshPart48.meta, bucket = arch*2 + lod) */
enum : vfx_u32 {
    VFX_MESH_CRYSTAL  = 0u, /* 24 / 8 tris */
    VFX_MESH_ROCK     = 1u, /* 20 / 8 tris */
    VFX_MESH_OBSIDIAN = 2u, /* 16 / 6 tris (Voronoi chunk) */
    VFX_MESH_LEAF     = 3u, /*  6 / 2 tris (curved leaf) */
};

/* A4 partition classes (cls:2 in MeshPart48.meta) */
enum : vfx_u32 {
    VFX_A4_CLS_ORRERY = 0u,
    VFX_A4_CLS_LEAF   = 1u,
    VFX_A4_CLS_DEBRIS = 2u,
};

/* VfxMeshVert.mat_part mat:8 IDs (shared by orrery_mesh.h & vfx_common.h) */
enum : vfx_u32 {
    VFX_VERT_MAT_OBSIDIAN    = 0u,
    VFX_VERT_MAT_GOLD        = 1u,
    VFX_VERT_MAT_RUNE        = 2u,
    VFX_VERT_MAT_VOID_CORE   = 3u,
    VFX_VERT_MAT_SHELL       = 4u,
    VFX_VERT_MAT_A4_CRYSTAL  = 5u,
    VFX_VERT_MAT_A4_ROCK     = 6u,
    VFX_VERT_MAT_A4_OBSIDIAN = 7u,
    VFX_VERT_MAT_A4_LEAF     = 8u,
};

/* Orrery draw-part selector (VfxOrreryDrawParams.part_id) */
enum : vfx_u32 {
    VFX_ORRERY_PART_RING0  = 0u,
    VFX_ORRERY_PART_RING1  = 1u,
    VFX_ORRERY_PART_RING2  = 2u,
    VFX_ORRERY_PART_SHARDS = 3u,
    VFX_ORRERY_PART_SPIRES = 4u,
    VFX_ORRERY_PART_CORE   = 5u,
    VFX_ORRERY_PART_SHELL  = 6u,
};

/* A1 Splat16 kind:4 (also used in VfxEffectDesc.atlas_child arch:4 for A1) */
enum : vfx_u32 {
    VFX_SPLAT_EMBER        = 0u,
    VFX_SPLAT_POLLEN       = 1u,
    VFX_SPLAT_DUST         = 2u,
    VFX_SPLAT_SPARK        = 3u,
    VFX_SPLAT_SOLAR        = 4u,
    VFX_SPLAT_VORTEX       = 5u,
    VFX_SPLAT_WATER        = 6u,
    VFX_SPLAT_VOID         = 7u,
    VFX_SPLAT_ORRERY_PLUME = 8u,
    VFX_SPLAT_CRIMSON      = 9u,
    VFX_SPLAT_GOLD         = 10u,
    VFX_SPLAT_CYAN         = 11u,
};

/* Surface material IDs (mat:4, 0..6 match host_mac.h EVT_*) */
enum : vfx_u32 {
    VFX_MAT_NONE     = 0u,
    VFX_MAT_DIRT     = 1u,
    VFX_MAT_WOOD     = 2u,
    VFX_MAT_STONE    = 3u,
    VFX_MAT_TARGET   = 4u,
    VFX_MAT_BULLSEYE = 5u,
    VFX_MAT_WATER    = 6u,
    VFX_MAT_OBSIDIAN = 7u,
    VFX_MAT_GOLD     = 8u,
    VFX_MAT_ENERGY   = 9u,
};

/* VfxEffectDesc.flags */
enum : vfx_u32 {
    VFX_EF_WIND        = 1u << 0, /*   1 */
    VFX_EF_CURL        = 1u << 1, /*   2 */
    VFX_EF_FORCES      = 1u << 2, /*   4 */
    VFX_EF_TERRAIN     = 1u << 3, /*   8 */
    VFX_EF_WATER       = 1u << 4, /*  16 */
    VFX_EF_SSDC        = 1u << 5, /*  32 */
    VFX_EF_SHADOW      = 1u << 6, /*  64 */
    VFX_EF_CHILD_HIT   = 1u << 7, /* 128 */
    VFX_EF_CHILD_DEATH = 1u << 8, /* 256 */
    VFX_EF_NO_SPAWN    = 1u << 9, /* 512 */
};

/* VfxEmitterCmd.meta flags:4 */
enum : vfx_u32 {
    VFX_CMD_SWEPT      = 1u << 0, /* 1: interpolate along p0 -> p1 */
    VFX_CMD_BALLISTIC  = 1u << 1, /* 2: parabolic arc mix(p0,p1,s) - 0.5*g*dt^2*s*(1-s) */
    VFX_CMD_UNDERWATER = 1u << 2, /* 4: spawned below water_y */
    VFX_CMD_SHELL      = 1u << 3, /* 8: emit on outer surface of shape */
};

/* VfxEmitterCmd.meta prio:2 */
enum : vfx_u32 {
    VFX_PRIO_AMBIENT = 0u, /* sheds first under governor */
    VFX_PRIO_HORDE   = 1u, /* scaled by budget_q */
    VFX_PRIO_HERO    = 2u, /* verbatim; tail [448..512) reserved */
};

/* VfxHeader.flags */
enum : vfx_u32 {
    VFX_HDR_RESET    = 1u << 0,
    VFX_HDR_PAUSED   = 1u << 1,
    VFX_HDR_SHOWCASE = 1u << 2,
    VFX_HDR_ZOO      = 1u << 3,
};

/* VfxFrameGpu.flags */
enum : vfx_u32 {
    VFX_FRAME_HAS_DEATH_SRC = 1u << 0,
    VFX_FRAME_HAS_PREV_VP   = 1u << 1,
    VFX_FRAME_SHOWCASE      = 1u << 2,
    VFX_FRAME_HALF_Z_SPLAT  = 1u << 3, /* use _halfLinZ for splat depth test (>=1440p) */
    VFX_FRAME_BLOOM_ENABLE  = 1u << 4,
    VFX_FRAME_RESET         = 1u << 5,
};

/* VfxForceField.kind_mask kind:8 */
enum : vfx_u32 {
    VFX_FORCE_VORTICLE        = 0u,
    VFX_FORCE_ATTRACT         = 1u,
    VFX_FORCE_SHOCKWAVE_SHELL = 2u, /* r = 1/inv_r, param_u32 = half2(half_thick, falloff_pow) */
    VFX_FORCE_UPDRAFT         = 3u,
};

/* VfxDistorter.kind */
enum : vfx_u32 {
    VFX_DIST_SHOCKWAVE    = 0u, /* param_a = shell width w (m) */
    VFX_DIST_ANOMALY_LENS = 1u, /* param_a = Einstein radius R_E (m), param_b = spin */
    VFX_DIST_HEAT_HAZE    = 2u, /* param_a = freq, param_b = speed */
};

/* GpuEvent.meta kind:6 */
enum : vfx_u32 {
    VFX_EVT_SPARK_BOUNCE  = 0u, /* max depth 2, quota 8192 */
    VFX_EVT_EMBER_SHATTER = 1u, /* max depth 2, quota 4096 */
    VFX_EVT_FIREWORK      = 2u, /* max depth 2, quota 2048 */
    VFX_EVT_SPLASH_WATER  = 3u, /* max depth 1, quota 2048 */
    VFX_EVT_KIND_COUNT    = 4u,
};

/* A5 RibbonHdr64.owner_state.y */
enum : vfx_u32 {
    VFX_RIBBON_FREE  = 0u,
    VFX_RIBBON_EMIT  = 1u,
    VFX_RIBBON_DRAIN = 2u,
};

/* Named VfxEffectDesc catalog IDs (0..31 frozen; 32..127 open for variants/zoo) */
enum : vfx_u32 {
    VFX_FX_AMBIENT_POLLEN     = 0u,  /* A1: drifting golden-hour valley pollen */
    VFX_FX_ORRERY_EMBER       = 1u,  /* A1: L3 curl-noise ember plumes from ring gaps */
    VFX_FX_ORRERY_SPARK       = 2u,  /* A2: L3 orbiting hero spark streaks */
    VFX_FX_ARROW_TRAIL_PIERCE = 3u,  /* A5/A1: crisp white-gold pierce arrow trail */
    VFX_FX_ARROW_TRAIL_SOLAR  = 4u,  /* A5/A1: amber-white solar arrow trail */
    VFX_FX_ARROW_TRAIL_VORTEX = 5u,  /* A5/A1: violet-cyan vortex arrow trail */
    VFX_FX_ARROW_TRAIL_VOLLEY = 6u,  /* A5/A1: nimble volley arrow trail */
    VFX_FX_IMPACT_DIRT        = 7u,  /* A3/A1: dirt clod & dust puff */
    VFX_FX_IMPACT_WOOD        = 8u,  /* A2/A4: wood splinter burst */
    VFX_FX_IMPACT_STONE       = 9u,  /* A2: stone ricochet sparks */
    VFX_FX_IMPACT_TARGET      = 10u, /* A2/A1: target straw/paint burst */
    VFX_FX_IMPACT_BULLSEYE    = 11u, /* A2/A1: golden bullseye celebration burst */
    VFX_FX_IMPACT_WATER       = 12u, /* A1/A3: arrow-into-pond splash */
    VFX_FX_ENEMY_HIT          = 13u, /* A2: enemy impact sparks */
    VFX_FX_SHATTER_SKITTERER  = 14u, /* A4: skitterer obsidian shatter */
    VFX_FX_SHATTER_STALKER    = 15u, /* A4: stalker obsidian shatter */
    VFX_FX_SHATTER_MANTA      = 16u, /* A4: manta crystal/obsidian shatter */
    VFX_FX_SHATTER_BEARER     = 17u, /* A4: bearer heavy shatter */
    VFX_FX_SHATTER_COLOSSUS   = 18u, /* A4: colossus massive shatter */
    VFX_FX_SOLAR_BLAST        = 19u, /* A3: solar arrow detonation fireball */
    VFX_FX_SOLAR_EMBERS       = 20u, /* A1: solar blast trailing embers */
    VFX_FX_VORTEX_SWIRL       = 21u, /* A1: vortex singularity swirl motes */
    VFX_FX_VORTEX_SUPERNOVA   = 22u, /* A3/A1: vortex collapse supernova */
    VFX_FX_ORRERY_RING_HIT    = 23u, /* A2: glancing hit on Orrery gimbal ring */
    VFX_FX_ORRERY_CORE_ERUPT  = 24u, /* A1: full Orrery core detonation plume */
    VFX_FX_ORRERY_CORE_PLASMA = 25u, /* A3: Orrery core plasma cloud */
    VFX_FX_ORRERY_ARC         = 26u, /* A5: Orrery lightning bolt arc */
    VFX_FX_AUTUMN_LEAF        = 27u, /* A4: fluttering autumn leaf (APW aero) */
    VFX_FX_SPARK_BOUNCE       = 28u, /* A1: secondary bounce micro-sparks */
    VFX_FX_WATER_SPLASH       = 29u, /* A1: secondary water droplet splash */
    VFX_FX_WATER_STEAM        = 30u, /* A3: quenched-ember steam puff */
    VFX_FX_DUST_PUFF          = 31u, /* A3: generic soft ground dust puff */
    VFX_FX_NAMED_COUNT        = 32u,
    VFX_FX_NONE               = 255u, /* sentinel for atlas_child.child_fx */
};

/* ============================================================================
 * 3. Shared Cross-System Death Event (exact match with horde_abi.h)
 * ============================================================================ */

#ifndef BOW_DEATH_EVENT_DEFINED
#define BOW_DEATH_EVENT_DEFINED
typedef struct BowDeathEvent { /* 32 B, align 4 */
    float px, py, pz, radius;           /*  0..15 */
    uint32_t imp_xy_f16, imp_z_e_f16;   /* 16..23: packed half2(ix,iy), half2(iz, energy) */
    uint32_t meta, seed;                /* 24..31: arch:8 | cause:4 | gen:4 | weight_q:16 */
} BowDeathEvent;
#define BOW_MAX_DEATH_EVENTS 4096u
#endif

/* ============================================================================
 * 4. Locked Per-Frame & Catalog Structs (SYNTHESIS.md §2.1 & §2.2)
 * ============================================================================ */

typedef struct VfxHeader { /* 64 B, align 4 */
    vfx_u32 abi_version, abi_hash, tick, flags;             /*  0..15 */
    float   sim_dt, sim_time, wind_x, wind_y;               /* 16..31 */
    float   wind_z, wind_gust, water_y, budget_q;           /* 32..47 */
    vfx_u32 cmd_count, force_count, light_count, dist_count;/* 48..63 */
} VfxHeader;

typedef struct VfxOrreryState { /* 64 B, align 4 */
    float   cx, cy, cz, core_scale;                         /*  0..15 */
    float   theta0, theta1, theta2, recoil_m;               /* 16..31 */
    float   hit_age, shock_r, shock_str, flash_env;         /* 32..47 */
    float   light_i, lens_mult, spin_mult;                  /* 48..59 */
    vfx_u32 tier_seed; /* tier:4 | ring_hit:4 | seed:24 */  /* 60..63 */
} VfxOrreryState;

typedef struct VfxEmitterCmd { /* 64 B, align 4 */
    float   p0x, p0y, p0z, radius;                          /*  0..15 */
    float   p1x, p1y, p1z, scale;                           /* 16..31 (p1==p0 for point) */
    float   vx, vy, vz, speed_scale;                        /* 32..47 */
    vfx_u32 normal_oct; /* snorm16x2 */                     /* 48..51 */
    vfx_u32 meta;       /* fx:8|mat:4|flags:4|prio:2|t0:7|t1:7 */ /* 52..55 */
    vfx_u32 count;                                          /* 56..59 */
    vfx_u32 seed;                                           /* 60..63 */
} VfxEmitterCmd;

typedef struct VfxForceField { /* 48 B, align 4 */
    float   px, py, pz, inv_r;                              /*  0..15 */
    float   ax, ay, az, radial_mps;                         /* 16..31 */
    float   swirl_mps, axial_mps;                           /* 32..39 */
    vfx_u32 kind_mask; /* kind:8 | pool_mask:8 | pad:16 */  /* 40..43 */
    vfx_u32 param_u32; /* half2(half_thick, falloff_pow) */ /* 44..47 */
} VfxForceField;

typedef struct VfxProxyLight { /* 32 B, align 4 */
    float   px, py, pz, inv_r;                              /*  0..15 */
    float   r, g, b, src_radius; /* linear HDR cd, r_s m */ /* 16..31 */
} VfxProxyLight;

typedef struct VfxDistorter { /* 48 B, align 4 */
    float   px, py, pz, radius;                             /*  0..15 */
    float   amp, param_a, ca, param_b;                      /* 16..31 */
    float   age, soft_m;                                    /* 32..39 */
    vfx_u32 kind, seed;                                     /* 40..47 */
} VfxDistorter;

typedef struct VfxEffectDesc { /* 128 B, align 4 */
    vfx_u32 pool_id, shape_kind, render_mode, flags;        /*   0..15 */
    float   life_min, life_max, speed_min, speed_max;       /*  16..31 */
    float   spread_rad, inherit_vel, shape_r0, shape_r1;    /*  32..47 */
    float   gravity_scale, drag, buoyancy, restitution;     /*  48..63 */
    float   curl_amp, curl_freq, wind_w, force_w;           /*  64..79 */
    float   size_birth, size_mid, size_death, size_mid_t;   /*  80..95 */
    vfx_u32 col0, col1, col2, col3; /* RGBA8 (R in LSB) */  /*  96..111 */
    float   emit_birth, emit_death, stretch;                /* 112..123 */
    vfx_u32 atlas_child; /* arch:4|ramp:4|blend:4|child_fx:8|child_cnt:8|rsv:4 */ /* 124..127 */
} VfxEffectDesc;

typedef struct VfxStats { /* 64 B, align 4 (3-slot F-2 readback; never in Sim.digest) */
    vfx_u32 active_a1, active_a2, active_a3, active_a4;     /*  0..15 */
    vfx_u32 active_a5, spawned_cpu, spawned_gpu, dropped;   /* 16..31 */
    vfx_u32 gpu_events, quad_overflow, hot_tiles, tick_done;/* 32..47 */
    float   vfx_gpu_ms, area_frac, pad0, pad1;              /* 48..63 */
} VfxStats;

/* Contiguous per-frame upload batch (43,136 B; ring stride VFX_BATCH_STRIDE = 43,264 B).
 * cmd_prefix[i] is the INCLUSIVE prefix sum of cmds[0..i].count (SoA for L1 binary search). */
typedef struct VfxBatch { /* 43,136 B, align 4 */
    VfxHeader      header;                          /*      0 ..     63 (    64 B) */
    VfxOrreryState orrery;                          /*     64 ..    127 (    64 B) */
    VfxEmitterCmd  cmds[VFX_MAX_CMDS];              /*    128 .. 32,895 (32,768 B) */
    vfx_u32        cmd_prefix[VFX_MAX_CMDS];        /* 32,896 .. 34,943 ( 2,048 B) */
    VfxForceField  forces[VFX_MAX_FORCES];          /* 34,944 .. 38,015 ( 3,072 B) */
    VfxProxyLight  lights[VFX_MAX_LIGHTS];          /* 38,016 .. 40,063 ( 2,048 B) */
    VfxDistorter   distorters[VFX_MAX_DISTORTERS];  /* 40,064 .. 43,135 ( 3,072 B) */
} VfxBatch;

/* Self-contained per-frame camera/render uniform (512 B, align 4, every row 16 B).
 * All matrices are column-major float[16] matching Metal float4x4 & BowFrame.
 * Decouples all VFX shaders from BowFrame edits. */
typedef struct VfxFrameGpu { /* 512 B, align 4 */
    float   view_proj[16];                          /*   0 ..  63 */
    float   inv_view_proj[16];                      /*  64 .. 127 */
    float   prev_inv_view_proj[16];                 /* 128 .. 191 */
    float   light_view_proj[16];                    /* 192 .. 255 */
    float   view_mat[16];                           /* 256 .. 319 */
    float   proj_mat[16];                           /* 320 .. 383 */
    float   cam_x, cam_y, cam_z, time;              /* 384 .. 399 */
    float   sun_x, sun_y, sun_z, dt;                /* 400 .. 415 */
    vfx_u32 width, height, half_w, half_h;          /* 416 .. 431 */
    vfx_u32 tiles_x, tiles_y, tick, flags;          /* 432 .. 447 */
    float   fov_rad, aspect, draw, budget_q;        /* 448 .. 463 */
    vfx_u32 a0_count, a1_cap;                       /* 464 .. 471 */
    float   yaw_delta, exposure;                    /* 472 .. 479 */
    float   orrery_cx, orrery_cy, orrery_cz, water_y; /* 480 .. 495 */
    float   near_z, far_z, pad0, pad1;              /* 496 .. 511 */
} VfxFrameGpu;

/* ============================================================================
 * 5. Compile-Time Size, Alignment & Offset Assertions
 * ============================================================================ */

VFX_SA(sizeof(BowDeathEvent)  == 32    && VFX_ALIGNOF(BowDeathEvent)  == 4, "BowDeathEvent size/align");
VFX_SA(sizeof(VfxHeader)      == 64    && VFX_ALIGNOF(VfxHeader)      == 4, "VfxHeader size/align");
VFX_SA(sizeof(VfxOrreryState) == 64    && VFX_ALIGNOF(VfxOrreryState) == 4, "VfxOrreryState size/align");
VFX_SA(sizeof(VfxEmitterCmd)  == 64    && VFX_ALIGNOF(VfxEmitterCmd)  == 4, "VfxEmitterCmd size/align");
VFX_SA(sizeof(VfxForceField)  == 48    && VFX_ALIGNOF(VfxForceField)  == 4, "VfxForceField size/align");
VFX_SA(sizeof(VfxProxyLight)  == 32    && VFX_ALIGNOF(VfxProxyLight)  == 4, "VfxProxyLight size/align");
VFX_SA(sizeof(VfxDistorter)   == 48    && VFX_ALIGNOF(VfxDistorter)   == 4, "VfxDistorter size/align");
VFX_SA(sizeof(VfxEffectDesc)  == 128   && VFX_ALIGNOF(VfxEffectDesc)  == 4, "VfxEffectDesc size/align");
VFX_SA(sizeof(VfxStats)       == 64    && VFX_ALIGNOF(VfxStats)       == 4, "VfxStats size/align");
VFX_SA(sizeof(VfxBatch)       == 43136 && VFX_ALIGNOF(VfxBatch)       == 4, "VfxBatch size/align");
VFX_SA(sizeof(VfxFrameGpu)    == 512   && VFX_ALIGNOF(VfxFrameGpu)    == 4, "VfxFrameGpu size/align");

VFX_SA(sizeof(VfxBatch) == VFX_BATCH_BYTES, "VFX_BATCH_BYTES mismatch");
VFX_SA(VFX_BATCH_STRIDE >= sizeof(VfxBatch) && (VFX_BATCH_STRIDE % 256u) == 0u, "VFX_BATCH_STRIDE align");
VFX_SA(VFX_A4_ORRERY_CAP + VFX_A4_LEAF_CAP + VFX_A4_DEBRIS_CAP == VFX_A4_CAP, "A4 partition sum");
VFX_SA(VFX_A5_STRIPS_64_COUNT + VFX_A5_STRIPS_32_COUNT + VFX_A5_STRIPS_16_COUNT == VFX_A5_STRIPS, "A5 strip sum");
VFX_SA(VFX_A5_STRIPS_64_COUNT * 64u + VFX_A5_STRIPS_32_COUNT * 32u + VFX_A5_STRIPS_16_COUNT * 16u == VFX_A5_NODES, "A5 node sum");
VFX_SA(VFX_CLUSTER_X * VFX_CLUSTER_Y * VFX_CLUSTER_Z == VFX_CLUSTER_COUNT, "cluster count");
VFX_SA(VFX_EVT_QUOTA_SPARK_BOUNCE + VFX_EVT_QUOTA_EMBER_SHATTER +
       VFX_EVT_QUOTA_FIREWORK + VFX_EVT_QUOTA_SPLASH_WATER == VFX_MAX_GPU_EVENTS, "event quota sum");

VFX_SA(VFX_OFFSETOF(BowDeathEvent, imp_xy_f16) == 16 &&
       VFX_OFFSETOF(BowDeathEvent, meta) == 24 &&
       VFX_OFFSETOF(BowDeathEvent, seed) == 28, "BowDeathEvent offsets");

VFX_SA(VFX_OFFSETOF(VfxHeader, sim_dt) == 16 &&
       VFX_OFFSETOF(VfxHeader, wind_z) == 32 &&
       VFX_OFFSETOF(VfxHeader, cmd_count) == 48 &&
       VFX_OFFSETOF(VfxHeader, dist_count) == 60, "VfxHeader offsets");

VFX_SA(VFX_OFFSETOF(VfxOrreryState, theta0) == 16 &&
       VFX_OFFSETOF(VfxOrreryState, hit_age) == 32 &&
       VFX_OFFSETOF(VfxOrreryState, light_i) == 48 &&
       VFX_OFFSETOF(VfxOrreryState, tier_seed) == 60, "VfxOrreryState offsets");

VFX_SA(VFX_OFFSETOF(VfxEmitterCmd, p1x) == 16 &&
       VFX_OFFSETOF(VfxEmitterCmd, vx) == 32 &&
       VFX_OFFSETOF(VfxEmitterCmd, normal_oct) == 48 &&
       VFX_OFFSETOF(VfxEmitterCmd, meta) == 52 &&
       VFX_OFFSETOF(VfxEmitterCmd, count) == 56 &&
       VFX_OFFSETOF(VfxEmitterCmd, seed) == 60, "VfxEmitterCmd offsets");

VFX_SA(VFX_OFFSETOF(VfxForceField, ax) == 16 &&
       VFX_OFFSETOF(VfxForceField, swirl_mps) == 32 &&
       VFX_OFFSETOF(VfxForceField, kind_mask) == 40 &&
       VFX_OFFSETOF(VfxForceField, param_u32) == 44, "VfxForceField offsets");

VFX_SA(VFX_OFFSETOF(VfxProxyLight, r) == 16 &&
       VFX_OFFSETOF(VfxProxyLight, src_radius) == 28, "VfxProxyLight offsets");

VFX_SA(VFX_OFFSETOF(VfxDistorter, amp) == 16 &&
       VFX_OFFSETOF(VfxDistorter, age) == 32 &&
       VFX_OFFSETOF(VfxDistorter, kind) == 40 &&
       VFX_OFFSETOF(VfxDistorter, seed) == 44, "VfxDistorter offsets");

VFX_SA(VFX_OFFSETOF(VfxEffectDesc, life_min) == 16 &&
       VFX_OFFSETOF(VfxEffectDesc, spread_rad) == 32 &&
       VFX_OFFSETOF(VfxEffectDesc, gravity_scale) == 48 &&
       VFX_OFFSETOF(VfxEffectDesc, curl_amp) == 64 &&
       VFX_OFFSETOF(VfxEffectDesc, size_birth) == 80 &&
       VFX_OFFSETOF(VfxEffectDesc, col0) == 96 &&
       VFX_OFFSETOF(VfxEffectDesc, emit_birth) == 112 &&
       VFX_OFFSETOF(VfxEffectDesc, atlas_child) == 124, "VfxEffectDesc offsets");

VFX_SA(VFX_OFFSETOF(VfxStats, active_a5) == 16 &&
       VFX_OFFSETOF(VfxStats, gpu_events) == 32 &&
       VFX_OFFSETOF(VfxStats, vfx_gpu_ms) == 48, "VfxStats offsets");

VFX_SA(VFX_OFFSETOF(VfxBatch, header)     == 0     &&
       VFX_OFFSETOF(VfxBatch, orrery)     == 64    &&
       VFX_OFFSETOF(VfxBatch, cmds)       == 128   &&
       VFX_OFFSETOF(VfxBatch, cmd_prefix) == 32896 &&
       VFX_OFFSETOF(VfxBatch, forces)     == 34944 &&
       VFX_OFFSETOF(VfxBatch, lights)     == 38016 &&
       VFX_OFFSETOF(VfxBatch, distorters) == 40064, "VfxBatch offsets");

VFX_SA(VFX_OFFSETOF(VfxFrameGpu, view_proj)          == 0   &&
       VFX_OFFSETOF(VfxFrameGpu, inv_view_proj)      == 64  &&
       VFX_OFFSETOF(VfxFrameGpu, prev_inv_view_proj) == 128 &&
       VFX_OFFSETOF(VfxFrameGpu, light_view_proj)    == 192 &&
       VFX_OFFSETOF(VfxFrameGpu, view_mat)           == 256 &&
       VFX_OFFSETOF(VfxFrameGpu, proj_mat)           == 320 &&
       VFX_OFFSETOF(VfxFrameGpu, cam_x)              == 384 &&
       VFX_OFFSETOF(VfxFrameGpu, sun_x)              == 400 &&
       VFX_OFFSETOF(VfxFrameGpu, width)              == 416 &&
       VFX_OFFSETOF(VfxFrameGpu, tiles_x)            == 432 &&
       VFX_OFFSETOF(VfxFrameGpu, fov_rad)            == 448 &&
       VFX_OFFSETOF(VfxFrameGpu, a0_count)           == 464 &&
       VFX_OFFSETOF(VfxFrameGpu, yaw_delta)          == 472 &&
       VFX_OFFSETOF(VfxFrameGpu, orrery_cx)          == 480 &&
       VFX_OFFSETOF(VfxFrameGpu, near_z)             == 496, "VfxFrameGpu offsets");

/* ============================================================================
 * 6. Inline Bit-Pack / Unpack Helpers (C23 & MSL 3.2 Compatible)
 * ============================================================================ */

/* VfxEmitterCmd.meta: effect_id:8 | mat:4 | flags:4 | prio:2 | t0_u7:7 | t1_u7:7 */
VFX_INLINE vfx_u32 vfx_pack_cmd_meta(vfx_u32 effect_id, vfx_u32 mat, vfx_u32 flags,
                                     vfx_u32 prio, vfx_u32 t0_u7, vfx_u32 t1_u7) {
    return (effect_id & 0xFFu)
         | ((mat      & 0x0Fu) << 8u)
         | ((flags    & 0x0Fu) << 12u)
         | ((prio     & 0x03u) << 16u)
         | ((t0_u7    & 0x7Fu) << 18u)
         | ((t1_u7    & 0x7Fu) << 25u);
}
VFX_INLINE vfx_u32 vfx_cmd_effect_id(vfx_u32 meta) { return meta & 0xFFu; }
VFX_INLINE vfx_u32 vfx_cmd_mat(vfx_u32 meta)       { return (meta >> 8u)  & 0x0Fu; }
VFX_INLINE vfx_u32 vfx_cmd_flags(vfx_u32 meta)     { return (meta >> 12u) & 0x0Fu; }
VFX_INLINE vfx_u32 vfx_cmd_prio(vfx_u32 meta)      { return (meta >> 16u) & 0x03u; }
VFX_INLINE vfx_u32 vfx_cmd_t0_u7(vfx_u32 meta)     { return (meta >> 18u) & 0x7Fu; }
VFX_INLINE vfx_u32 vfx_cmd_t1_u7(vfx_u32 meta)     { return (meta >> 25u) & 0x7Fu; }
VFX_INLINE float   vfx_cmd_t0(vfx_u32 meta)        { return (float)vfx_cmd_t0_u7(meta) * (1.0f / 127.0f); }
VFX_INLINE float   vfx_cmd_t1(vfx_u32 meta)        { return (float)vfx_cmd_t1_u7(meta) * (1.0f / 127.0f); }

/* VfxOrreryState.tier_seed: tier:4 | ring_hit:4 | seed:24 */
VFX_INLINE vfx_u32 vfx_pack_orrery_tier_seed(vfx_u32 tier, vfx_u32 ring_hit, vfx_u32 seed) {
    return (tier & 0x0Fu) | ((ring_hit & 0x0Fu) << 4u) | ((seed & 0xFFFFFFu) << 8u);
}
VFX_INLINE vfx_u32 vfx_orrery_tier(vfx_u32 ts)     { return ts & 0x0Fu; }
VFX_INLINE vfx_u32 vfx_orrery_ring_hit(vfx_u32 ts) { return (ts >> 4u) & 0x0Fu; }
VFX_INLINE vfx_u32 vfx_orrery_seed(vfx_u32 ts)     { return (ts >> 8u) & 0xFFFFFFu; }

/* VfxForceField.kind_mask: kind:8 | pool_mask:8 | pad:16 */
VFX_INLINE vfx_u32 vfx_pack_force_kind_mask(vfx_u32 kind, vfx_u32 pool_mask) {
    return (kind & 0xFFu) | ((pool_mask & 0xFFu) << 8u);
}
VFX_INLINE vfx_u32 vfx_force_kind(vfx_u32 km)      { return km & 0xFFu; }
VFX_INLINE vfx_u32 vfx_force_pool_mask(vfx_u32 km) { return (km >> 8u) & 0xFFu; }

/* VfxEffectDesc.atlas_child: arch:4 | ramp:4 | blend:4 | child_fx:8 | child_cnt:8 | rsv:4 */
VFX_INLINE vfx_u32 vfx_pack_atlas_child(vfx_u32 arch, vfx_u32 ramp, vfx_u32 blend,
                                        vfx_u32 child_fx, vfx_u32 child_cnt) {
    return (arch      & 0x0Fu)
         | ((ramp     & 0x0Fu) << 4u)
         | ((blend    & 0x0Fu) << 8u)
         | ((child_fx & 0xFFu) << 12u)
         | ((child_cnt & 0xFFu) << 20u);
}
VFX_INLINE vfx_u32 vfx_ac_arch(vfx_u32 ac)      { return ac & 0x0Fu; }
VFX_INLINE vfx_u32 vfx_ac_ramp(vfx_u32 ac)      { return (ac >> 4u)  & 0x0Fu; }
VFX_INLINE vfx_u32 vfx_ac_blend(vfx_u32 ac)     { return (ac >> 8u)  & 0x0Fu; }
VFX_INLINE vfx_u32 vfx_ac_child_fx(vfx_u32 ac)  { return (ac >> 12u) & 0xFFu; }
VFX_INLINE vfx_u32 vfx_ac_child_cnt(vfx_u32 ac) { return (ac >> 20u) & 0xFFu; }

/* GpuEvent.meta: kind:6 | depth:2 | mat:4 | count:12 | t_hit:8 */
VFX_INLINE vfx_u32 vfx_pack_evt_meta(vfx_u32 kind, vfx_u32 depth, vfx_u32 mat,
                                     vfx_u32 count, vfx_u32 t_hit_u8) {
    return (kind     & 0x3Fu)
         | ((depth   & 0x03u) << 6u)
         | ((mat     & 0x0Fu) << 8u)
         | ((count   & 0xFFFu) << 12u)
         | ((t_hit_u8 & 0xFFu) << 24u);
}
VFX_INLINE vfx_u32 vfx_evt_kind(vfx_u32 m)  { return m & 0x3Fu; }
VFX_INLINE vfx_u32 vfx_evt_depth(vfx_u32 m) { return (m >> 6u)  & 0x03u; }
VFX_INLINE vfx_u32 vfx_evt_mat(vfx_u32 m)   { return (m >> 8u)  & 0x0Fu; }
VFX_INLINE vfx_u32 vfx_evt_count(vfx_u32 m) { return (m >> 12u) & 0xFFFu; }
VFX_INLINE float   vfx_evt_t_hit(vfx_u32 m) { return (float)((m >> 24u) & 0xFFu) * (1.0f / 255.0f); }

/* BowDeathEvent.meta: arch:8 | cause:4 | gen:4 | weight_q:16 */
VFX_INLINE vfx_u32 vfx_pack_death_meta(vfx_u32 arch, vfx_u32 cause, vfx_u32 gen, vfx_u32 weight_q) {
    return (arch & 0xFFu) | ((cause & 0x0Fu) << 8u) | ((gen & 0x0Fu) << 12u) | ((weight_q & 0xFFFFu) << 16u);
}
VFX_INLINE vfx_u32 vfx_death_arch(vfx_u32 m)     { return m & 0xFFu; }
VFX_INLINE vfx_u32 vfx_death_cause(vfx_u32 m)    { return (m >> 8u)  & 0x0Fu; }
VFX_INLINE vfx_u32 vfx_death_gen(vfx_u32 m)      { return (m >> 12u) & 0x0Fu; }
VFX_INLINE vfx_u32 vfx_death_weight_q(vfx_u32 m) { return (m >> 16u) & 0xFFFFu; }

/* VfxMeshVert.mat_part: mat:8 | part:8 | u_u8:8 | v_u8:8 */
VFX_INLINE vfx_u32 vfx_pack_vert_mat_part(vfx_u32 mat, vfx_u32 part, vfx_u32 u_u8, vfx_u32 v_u8) {
    return (mat & 0xFFu) | ((part & 0xFFu) << 8u) | ((u_u8 & 0xFFu) << 16u) | ((v_u8 & 0xFFu) << 24u);
}
VFX_INLINE vfx_u32 vfx_vert_mat(vfx_u32 mp)  { return mp & 0xFFu; }
VFX_INLINE vfx_u32 vfx_vert_part(vfx_u32 mp) { return (mp >> 8u)  & 0xFFu; }
VFX_INLINE float   vfx_vert_u(vfx_u32 mp)    { return (float)((mp >> 16u) & 0xFFu) * (1.0f / 255.0f); }
VFX_INLINE float   vfx_vert_v(vfx_u32 mp)    { return (float)((mp >> 24u) & 0xFFu) * (1.0f / 255.0f); }

/* RGBA8 scalar pack (R in bits 0..7, A in bits 24..31) */
VFX_INLINE vfx_u32 vfx_pack_rgba8_u8(vfx_u32 r, vfx_u32 g, vfx_u32 b, vfx_u32 a) {
    return (r & 0xFFu) | ((g & 0xFFu) << 8u) | ((b & 0xFFu) << 16u) | ((a & 0xFFu) << 24u);
}

/* Scalar clamp / abs / octahedral normal pack (no <math.h> dependency) */
VFX_INLINE float vfx_absf(float x) { return x < 0.0f ? -x : x; }
VFX_INLINE float vfx_clampf(float x, float lo, float hi) {
    return x < lo ? lo : (x > hi ? hi : x);
}
VFX_INLINE vfx_u32 vfx_pack_oct_snorm16_xyz(float nx, float ny, float nz) {
    float inv_l1 = 1.0f / (vfx_absf(nx) + vfx_absf(ny) + vfx_absf(nz) + 1e-20f);
    float ox = nx * inv_l1;
    float oy = ny * inv_l1;
    if (nz < 0.0f) {
        float tx = (1.0f - vfx_absf(oy)) * (ox >= 0.0f ? 1.0f : -1.0f);
        float ty = (1.0f - vfx_absf(ox)) * (oy >= 0.0f ? 1.0f : -1.0f);
        ox = tx;
        oy = ty;
    }
    float fx = vfx_clampf(ox, -1.0f, 1.0f) * 32767.0f;
    float fy = vfx_clampf(oy, -1.0f, 1.0f) * 32767.0f;
    vfx_i32 ix = (vfx_i32)(fx >= 0.0f ? fx + 0.5f : fx - 0.5f);
    vfx_i32 iy = (vfx_i32)(fy >= 0.0f ? fy + 0.5f : fy - 0.5f);
    return ((vfx_u32)ix & 0xFFFFu) | (((vfx_u32)iy & 0xFFFFu) << 16u);
}

/* IEEE-754 float -> binary16 bits and half2 pack (for VfxForceField.param_u32, BowDeathEvent) */
VFX_INLINE vfx_u32 vfx_f32_to_f16_bits(float f) {
#ifdef __METAL_VERSION__
    return (vfx_u32)as_type<ushort>((half)f);
#else
    union { float f; vfx_u32 u; } v;
    v.f = f;
    vfx_u32 sign = (v.u >> 16u) & 0x8000u;
    vfx_i32 exp  = (vfx_i32)((v.u >> 23u) & 0xFFu) - 127 + 15;
    vfx_u32 mant = v.u & 0x7FFFFFu;
    if (exp <= 0) {
        if (exp < -10) return sign;
        mant |= 0x800000u;
        vfx_u32 shift = (vfx_u32)(14 - exp);
        vfx_u32 round_bit = 1u << (shift - 1u);
        return sign | ((mant + round_bit) >> shift);
    }
    if (exp >= 31) {
        if (exp == 143 && mant != 0u) return sign | 0x7E00u; /* qNaN */
        return sign | 0x7C00u; /* +/-Inf */
    }
    return sign | (((vfx_u32)exp << 10u) + ((mant + 0x1000u) >> 13u));
#endif
}

VFX_INLINE vfx_u32 vfx_pack_half2_f32(float a, float b) {
#ifdef __METAL_VERSION__
    return as_type<vfx_u32>(metal::half2((half)a, (half)b));
#else
    return (vfx_f32_to_f16_bits(a) & 0xFFFFu) | ((vfx_f32_to_f16_bits(b) & 0xFFFFu) << 16u);
#endif
}

/* A4 bucket index helper: arch in 0..3, lod in 0..1 */
VFX_INLINE vfx_u32 vfx_a4_bucket(vfx_u32 arch, vfx_u32 lod) {
    return (arch & 3u) * 2u + (lod & 1u);
}

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#undef VFX_INLINE
#undef VFX_SA
#undef VFX_ALIGNOF
#undef VFX_OFFSETOF

#endif /* BOW_VFX_ABI_H */