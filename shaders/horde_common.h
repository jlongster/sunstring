#ifndef BOW_HORDE_COMMON_H
#define BOW_HORDE_COMMON_H

/*
 * bow v3 — Shared MSL 3.2 Horde GPU Layouts, Binding Table & Inline Helpers
 *
 * Included by:
 *   - bow/shaders/horde_sim.metal     (compile with -std=metal3.2 -fno-fast-math)
 *   - bow/shaders/horde_render.metal  (compile with -std=metal3.2 -ffast-math)
 *   - bow/shaders/impostor_bake.metal (compile with -std=metal3.2 -ffast-math)
 *
 * Compile flags: -I bow_mac/mac -I shaders
 *
 * Rules:
 *   - ZERO 3-lane vectors in ANY GPU buffer struct (float3 is only allowed in
 *     local variables, function parameters, and return values).
 *   - NO 64-bit atomics (Apple7). Use 32-bit atomic_uint / atomic_int (relaxed).
 *   - NO Onesweep / decoupled lookback. HGrid uses 2-level RTS (145 x 1024).
 *   - `[[instance_id]]` in MSL ALREADY includes `baseInstance` — do NOT add
 *     `[[base_instance]]` when indexing `DrawRef[]`!
 *   - `horde_mesh_opaque_fs` MUST contain ZERO `discard_fragment()`, ZERO
 *     `[[sample_mask]]`, and ZERO `[[depth]]` writes (preserves TBDR HSR).
 */

#ifndef __METAL_VERSION__
#error "horde_common.h is MSL 3.2 only; C/ObjC code should include horde_abi.h"
#endif

#include <metal_stdlib>
using namespace metal;

#include "horde_abi.h"

/* -------------------------------------------------------------------------- */
/* GPU-Only Structs (SYNTHESIS.md §3.2 — ZERO 3-lane vectors)                 */
/* -------------------------------------------------------------------------- */

/*
 * Planar 16 B SoA horde streams (8 enemies / 128 B line; stagger bases +256 B):
 *   cull[N] : EnemyCull16  (16 B) — touched by cull & spatial queries only
 *   vis[N]  : EnemyVis16   (16 B) — touched by visible VS, sim & hit-react
 *   vel[N]  : EnemyVel16   (16 B) — touched by sim & arrow CCD
 *   hp[N]   : atomic_int   ( 4 B) — unique kill ownership via atomic_fetch_sub
 *   gen[N]  : uint         ( 4 B) — ABA guard matching HordeEntityId.gen
 * Total = 56 B/enemy -> 7.0 MiB @ 131,072 (29% of 24 MiB SLC).
 */
struct EnemyCull16 { /* 16 B */
    float4 pos_r;    /* xyz = world root (f32), w = radius (<= 0.0f means dead) */
};

struct EnemyVis16 {  /* 16 B */
    uint rot_scale;  /* yaw:12 | pitch:8 | scale:10 | flags:2 (HORDE_VIS_*) */
    uint anim_state; /* phase:10 | speed:6 | state:4 | arch:3 | lod:2 | rsv:7 */
    uint fx_mask;    /* part_mask:8 | hit_tick_lo:12 | hit_kind:2 | tint_seed:10 */
    uint death_fuse; /* death_tick:16 | fuse_ticks:8 | chain_gen:4 | squad_lo:4 */
};

struct EnemyVel16 {  /* 16 B */
    half4 vel_disp;  /* xyz = velocity (m/s), w = scalar speed (m/s) */
    uint  ai_bits;   /* state:4|lod:2|kind:3|hit_oct:3|slot_id:6|squad_id:6|flags:8 */
    uint  ai_timers; /* state_ticks:16 | cd_ticks:16 (120 Hz) */
};

struct EnemyVert {   /* 16 B — matches EnemyVertC in enemy_meshes.h */
    half4  pos_ao;   /* xyz = local rest-pose pos (m), w = baked vertical/crevice AO [0,1] */
    short2 nrm_oct;  /* octahedral normal, snorm16 [-32767, 32767] */
    uchar4 meta;     /* x = part_id (0..7), y = ENEMY_MAT_*, z = anim_w (0..255), w = emiss (0..255) */
};

/*
 * PartPivot (16 B — 8 parts/arch = 128 B = 1 cache line; 40 total = 640 B).
 *   pivot_axis.xyz : local pivot position (m), root at (0,0,0) on ground.
 *   pivot_axis.w   : mode (uint(round(w))):
 *                      0 = rot X (pitch/stride)
 *                      1 = rot Y (yaw/twist)
 *                      2 = rot Z (roll/sway)
 *                      3 = bob Y + gentle rot Y (hovering head/core)
 *                      4 = flap Z (wing, mirror via sign of amp_phase.x)
 *                      5 = continuous spin Y (orbiting shard/ring)
 *                      6 = breathe/pulse uniform scale around pivot
 *   amp_phase.x    : primary amplitude (rad for rot/flap, m for bob, frac for pulse)
 *   amp_phase.y    : phase offset (rad)
 *   amp_phase.z    : frequency multiplier (e.g. 0.5, 1.0, 2.0)
 *   amp_phase.w    : secondary vertical bob amplitude (m)
 */
struct PartPivot {   /* 16 B — matches PartPivotC in enemy_meshes.h */
    half4 pivot_axis;
    half4 amp_phase;
};

struct Affine3x4 {   /* 48 B (NEVER use MSL float4x3, which is 64 B!) */
    float4 r0;
    float4 r1;
    float4 r2;
};

struct DrawRef {     /* 8 B */
    uint   slot;     /* enemy slot in [0, active_cap) */
    half   fade_t;   /* LOD/dissolve factor [0, 1] */
    ushort flags;    /* b0 = incoming (~mask), b1 = dying, b2 = impostor */
};

struct HordeMeshSliceGpu { /* 16 B — matches EnemyMeshSlice in enemy_meshes.h */
    uint index_offset;
    uint index_count;
    uint base_vertex;
    uint vertex_count;
};

/* Exact layout of MTLDrawIndexedPrimitivesIndirectArguments (20 B). */
struct HordeDrawIndexedArgs { /* 20 B */
    uint indexCount;
    uint instanceCount;
    uint indexStart;
    int  baseVertex;
    uint baseInstance;
};

struct HordeBucketMeta { /* 16 B */
    uint arch;           /* 0..4 */
    uint lod;            /* 0..3 (or 0..2 for shadow) */
    uint pass_kind;      /* HORDE_PASS_OPAQUE / DYING / SHADOW */
    uint mesh_slice_idx; /* arch * 4 + mesh_lod (0..19) */
};

/* 8 m 2.5D macro-cell (32x32 = 1024, 16 KiB) for long-ray DDA / magnetism. */
struct HordeMacroCell { /* 16 B */
    atomic_int  min_y_mm;  /* init +1000000000 */
    atomic_int  max_y_mm;  /* init -1000000000 */
    atomic_uint count;
    atomic_uint tier_mask; /* bitmask of HGRID_TIER_* present */
};

struct alignas(128) HordeBlastQueueHeader { /* 128 B */
    atomic_uint count;        /* queued blasts waiting in slots[] */
    uint        active_count; /* drained count in active_blasts[] this frame */
    atomic_uint overflow;     /* dropped blasts beyond HORDE_MAX_BLASTS */
    uint        epoch;
    uint        pad[28];
};

struct HordeBlastQueue { /* 1152 B = 128 + 32 * 32 */
    HordeBlastQueueHeader hdr;
    HordeBlastSlot        slots[HORDE_MAX_BLASTS];
};

struct alignas(128) HordeDeathCountHeader { /* 128 B — deathCountBuf contract */
    atomic_uint raw_count; /* cleared to 0 at start of horde P0 */
    uint        pad[31];
};

struct alignas(128) HordeCounters { /* 128 B */
    atomic_uint alive_count;
    atomic_uint visible_main;
    atomic_uint visible_shadow;
    atomic_uint visible_dying;
    atomic_uint visible_lod4;
    atomic_uint total_main_refs;
    atomic_uint total_shadow_refs;
    atomic_uint digest_lo;
    atomic_uint digest_hi;
    atomic_uint overflow_flags;
    uint        pad[22];
};

/* Optional dynamic point/spot light (matches SYNTHESIS §3.2 GpuLight, 32 B). */
struct HordeGpuLight { /* 32 B */
    float4 pos_r;      /* xyz = world pos, w = radius */
    half4  rgb_kind;   /* rgb = HDR radiance, w = kind (0=point, 1=spot) */
    uint   dir_oct;    /* packed oct direction for spot */
    uint   cone_cos;   /* packed half2(inner_cos, outer_cos) */
};

/* Per-draw push constant for horde_render.metal VS/FS (16 B, setBytes). */
struct HordeDrawPush { /* 16 B */
    uint bucket_idx;
    uint arch;
    uint lod;
    uint light_count;
};

/* Startup impostor baker uniform (32 B, setBytes). */
struct HordeImpostorBakeParams { /* 32 B */
    uint  arch;
    uint  grid_dim;       /* HORDE_IMPOSTOR_GRID (8) */
    uint  tile_dim;       /* HORDE_IMPOSTOR_TILE (32) */
    uint  view_idx;       /* 0..63 (gy * 8 + gx) */
    float bound_radius;   /* ortho half-extent (m) */
    float bound_center_y; /* archetype vertical center (m) */
    float pad0;
    float pad1;
};

static_assert(sizeof(EnemyCull16)             == 16,   "EnemyCull16 size");
static_assert(sizeof(EnemyVis16)              == 16,   "EnemyVis16 size");
static_assert(sizeof(EnemyVel16)              == 16,   "EnemyVel16 size");
static_assert(sizeof(EnemyVert)               == 16,   "EnemyVert size");
static_assert(sizeof(PartPivot)               == 16,   "PartPivot size");
static_assert(sizeof(Affine3x4)               == 48,   "Affine3x4 size");
static_assert(sizeof(DrawRef)                 == 8,    "DrawRef size");
static_assert(sizeof(HordeMeshSliceGpu)       == 16,   "HordeMeshSliceGpu size");
static_assert(sizeof(HordeDrawIndexedArgs)    == 20,   "HordeDrawIndexedArgs size");
static_assert(sizeof(HordeBucketMeta)         == 16,   "HordeBucketMeta size");
static_assert(sizeof(HordeMacroCell)          == 16,   "HordeMacroCell size");
static_assert(sizeof(HordeBlastQueueHeader)   == 128,  "HordeBlastQueueHeader size");
static_assert(alignof(HordeBlastQueueHeader)  == 128,  "HordeBlastQueueHeader align");
static_assert(sizeof(HordeBlastQueue)         == 1152, "HordeBlastQueue size");
static_assert(sizeof(HordeDeathCountHeader)   == 128,  "HordeDeathCountHeader size");
static_assert(alignof(HordeDeathCountHeader)  == 128,  "HordeDeathCountHeader align");
static_assert(sizeof(HordeCounters)           == 128,  "HordeCounters size");
static_assert(alignof(HordeCounters)          == 128,  "HordeCounters align");
static_assert(sizeof(HordeGpuLight)           == 32,   "HordeGpuLight size");
static_assert(sizeof(HordeDrawPush)           == 16,   "HordeDrawPush size");
static_assert(sizeof(HordeImpostorBakeParams) == 32,   "HordeImpostorBakeParams size");

/* -------------------------------------------------------------------------- */
/* GPU Skeletal Skinning (BAT) — matches creature_pack.h (BCR1)               */
/* -------------------------------------------------------------------------- */

#define HORDE_BAT_MAX_BONES     28u
#define HORDE_BAT_LOD_COUNT     3u
#define HORDE_BAT_CLIP_COUNT    4u
#define HORDE_BAT_CLIP_IDLE     0u
#define HORDE_BAT_CLIP_RUN      1u
#define HORDE_BAT_CLIP_ATTACK   2u
#define HORDE_BAT_CLIP_HIT      3u

/* VS buffer binding slots for skinned creature shaders (0..6 match legacy). */
#define HORDE_BAT_BUF_MATS      7u /* device const half4* (3 * half4 = 24 B / bone mat) */
#define HORDE_BAT_BUF_ARCH_META 8u /* constant CreatureArchMeta* [HORDE_ARCH_COUNT] */

/* Skinned creature material IDs (SkinnedVert32.meta.x). */
#define CREATURE_MAT_HIDE       0u /* organic hide / fur / dark chitin */
#define CREATURE_MAT_BONE       1u /* bone / horn / antler / ivory / stone-armor */
#define CREATURE_MAT_EMBER      2u /* ember / bioluminescent warm glow */
#define CREATURE_MAT_CYAN_CORE  3u /* cyan-rift weakpoint (hdr.a = -1.0h, fog * 0.35) */
#define CREATURE_MAT_MEMBRANE   4u /* thin wing membrane / tattered cloth / soft moss */
#define CREATURE_MAT_COUNT      5u

struct SkinnedVert32 { /* 32 B — matches SkinnedVert32C in creature_pack.h */
    half4  pos_ao;     /*  0..7 : xyz = Metal bind-pose pos (m), w = baked AO [0,1] */
    short2 nrm_oct;    /*  8..11: octahedral normal, snorm16 [-32767, 32767] */
    uchar4 color_rgba; /* 12..15: sRGB R, G, B, A = roughness (0=glossy, 255=matte) */
    uchar4 joints;     /* 16..19: 4 bone indices 0..bone_count-1 */
    uchar4 weights;    /* 20..23: 4 normalized weights summing to 255, sorted desc */
    uchar4 meta;       /* 24..27: x=mat_id, y=part_id, z=emissive, w=flags */
    uint   pad;        /* 28..31: 0 */
};

struct CreatureClipMeta { /* 16 B — matches BcrClipMeta in creature_pack.h */
    uint  first_mat;      /*  0..3 : index into bone_mats (stride = bone_count/frame) */
    uint  frame_count;    /*  4..7 : frames in clip */
    uint  loop;           /*  8..11: 1 = loop, 0 = clamp */
    float fps;            /* 12..15: playback framerate */
};

struct CreatureArchMeta { /* 192 B (12 * 16 B) — matches BcrArchMeta in creature_pack.h */
    uint              present;                     /*   0..3   */
    uint              bone_count;                  /*   4..7   */
    uint              head_bone;                   /*   8..11  */
    uint              pad0;                        /*  12..15  */
    float4            head_local;                  /*  16..31 : xyz, w = head_r */
    float4            bounds_min;                  /*  32..47 : xyz, w = 0 */
    float4            bounds_max;                  /*  48..63 : xyz, w = 0 */
    float             radius;                      /*  64..67  */
    float             height;                      /*  68..71  */
    float             pad1;                        /*  72..75  */
    float             pad2;                        /*  76..79  */
    HordeMeshSliceGpu lods[HORDE_BAT_LOD_COUNT];   /*  80..127 */
    CreatureClipMeta  clips[HORDE_BAT_CLIP_COUNT]; /* 128..191 */
};

static_assert(sizeof(SkinnedVert32)    == 32,  "SkinnedVert32 size");
static_assert(sizeof(CreatureClipMeta) == 16,  "CreatureClipMeta size");
static_assert(sizeof(CreatureArchMeta) == 192, "CreatureArchMeta size");
static_assert(__builtin_offsetof(SkinnedVert32, nrm_oct)    == 8,  "SkinnedVert32.nrm_oct");
static_assert(__builtin_offsetof(SkinnedVert32, color_rgba) == 12, "SkinnedVert32.color_rgba");
static_assert(__builtin_offsetof(SkinnedVert32, joints)     == 16, "SkinnedVert32.joints");
static_assert(__builtin_offsetof(SkinnedVert32, weights)    == 20, "SkinnedVert32.weights");
static_assert(__builtin_offsetof(SkinnedVert32, meta)       == 24, "SkinnedVert32.meta");
static_assert(__builtin_offsetof(SkinnedVert32, pad)        == 28, "SkinnedVert32.pad");
static_assert(__builtin_offsetof(CreatureArchMeta, head_local) == 16,  "CreatureArchMeta.head_local");
static_assert(__builtin_offsetof(CreatureArchMeta, bounds_min) == 32,  "CreatureArchMeta.bounds_min");
static_assert(__builtin_offsetof(CreatureArchMeta, bounds_max) == 48,  "CreatureArchMeta.bounds_max");
static_assert(__builtin_offsetof(CreatureArchMeta, radius)     == 64,  "CreatureArchMeta.radius");
static_assert(__builtin_offsetof(CreatureArchMeta, lods)       == 80,  "CreatureArchMeta.lods");
static_assert(__builtin_offsetof(CreatureArchMeta, clips)      == 128, "CreatureArchMeta.clips");

/* -------------------------------------------------------------------------- */
/* Exact Indirect-Draw Bucket Layout (40 Buckets Total)                       */
/* -------------------------------------------------------------------------- */
/*
 *   [ 0..19] OPAQUE (20): arch * 4 + lod   (arch 0..4, lod 0..3)
 *              - lod 0..2: 3D mesh, `horde_mesh_vs` + `horde_mesh_opaque_fs`
 *              - lod 3, arch 0 (Skitterer): 4-tri 3D shard, opaque PSO
 *              - lod 3, arch 1..4: 2-tri hemi-oct impostor, `horde_impostor_*`
 *                (submitted AFTER all opaque mesh buckets in P2!)
 *   [20..24] DYING   (5): 20 + arch        (uses LOD1 mesh, capped at 512 total,
 *              `horde_mesh_vs` + `horde_mesh_dying_fs`, submitted AFTER opaque)
 *   [25..39] SHADOW (15): 25 + arch * 3 + slod (arch 0..4, slod 0..2)
 *              - slod 0 (0..20 m):  reuses mesh LOD1
 *              - slod 1 (20..55 m): reuses mesh LOD2
 *              - slod 2 (55..74 m): reuses mesh LOD3 (2-tri sun quad / 4-tri shard)
 *              - skip Skitterers > 40 m and all DYING
 *
 *   All 40 buckets share one `draw_refs` buffer of capacity `2 * maxCap`
 *   (main <= maxCap, shadow <= maxCap). `draw_args[b].baseInstance` stores the
 *   exclusive prefix-sum start offset of bucket `b` in `draw_refs`.
 *   `packed_bucket[slot]` (ushort) = `main_b | (shad_b << 8)`.
 */
#define HORDE_PASS_OPAQUE       0u
#define HORDE_PASS_DYING        1u
#define HORDE_PASS_SHADOW       2u

#define HORDE_OPAQUE_BUCKET_OFF 0u
#define HORDE_OPAQUE_BUCKETS    (HORDE_ARCH_COUNT * HORDE_LOD_COUNT)        /* 32 = 8 * 4 */
#define HORDE_DYING_BUCKET_OFF  (HORDE_OPAQUE_BUCKET_OFF + HORDE_OPAQUE_BUCKETS) /* 32 */
#define HORDE_DYING_BUCKETS     HORDE_ARCH_COUNT                            /* 8 */
#define HORDE_MAIN_BUCKETS      (HORDE_OPAQUE_BUCKETS + HORDE_DYING_BUCKETS) /* 40 */
#define HORDE_SHADOW_BUCKET_OFF HORDE_MAIN_BUCKETS                          /* 40 */
#define HORDE_SHADOW_BUCKETS    (HORDE_ARCH_COUNT * HORDE_SHADOW_LOD_COUNT) /* 24 = 8 * 3 */
#define HORDE_TOTAL_BUCKETS     (HORDE_MAIN_BUCKETS + HORDE_SHADOW_BUCKETS) /* 64 */

#define HORDE_BUCKET_LOD4       0xFEu /* main_b sentinel: compute-splat */
#define HORDE_BUCKET_NONE       0xFFu /* culled / dead sentinel */

/* Projected-height LOD thresholds: h_px = (world_h * proj[1][1] * H * 0.5) / view_z * lod_bias */
#define HORDE_LOD0_PX           48.0f
#define HORDE_LOD1_PX           24.0f
#define HORDE_LOD2_PX           12.0f
#define HORDE_LOD3_PX           5.8f

/* Shadow LOD distances from camera (meters). */
#define HORDE_SLOD0_DIST        20.0f
#define HORDE_SLOD1_DIST        55.0f
#define HORDE_SLOD2_DIST        74.0f
#define HORDE_SLOD_SKIT_MAX     40.0f

/* Dying dissolve duration in 120 Hz ticks (~0.35 s). */
#define HORDE_DYING_TICKS       42u

static_assert(HORDE_OPAQUE_BUCKETS == HORDE_ARCH_COUNT * HORDE_LOD_COUNT, "opaque buckets");
static_assert(HORDE_DYING_BUCKET_OFF == HORDE_OPAQUE_BUCKET_OFF + HORDE_OPAQUE_BUCKETS, "dying off");
static_assert(HORDE_MAIN_BUCKETS == HORDE_OPAQUE_BUCKETS + HORDE_DYING_BUCKETS, "main buckets");
static_assert(HORDE_SHADOW_BUCKET_OFF == HORDE_MAIN_BUCKETS, "shadow off");
static_assert(HORDE_SHADOW_BUCKETS == HORDE_ARCH_COUNT * HORDE_SHADOW_LOD_COUNT, "shadow buckets");
static_assert(HORDE_TOTAL_BUCKETS == HORDE_MAIN_BUCKETS + HORDE_SHADOW_BUCKETS, "total buckets");

inline uint horde_bucket_idx(uint arch, uint lod, uint pass) {
    if (pass == HORDE_PASS_OPAQUE) return HORDE_OPAQUE_BUCKET_OFF + arch * HORDE_LOD_COUNT + lod;
    if (pass == HORDE_PASS_DYING)  return HORDE_DYING_BUCKET_OFF + arch;
    return HORDE_SHADOW_BUCKET_OFF + arch * HORDE_SHADOW_LOD_COUNT + lod;
}

inline bool horde_bucket_is_impostor(uint arch, uint lod) {
    return (lod == 3u) && (arch != HORDE_ARCH_SKITTERER);
}

/* -------------------------------------------------------------------------- */
/* Canonical Kernel / Shader Entry-Point & Binding Table                      */
/* -------------------------------------------------------------------------- */
/*
 * === A. bow/shaders/horde_sim.metal (MTLMathModeSafe / -fno-fast-math) ===
 *
 *  1. kernel horde_prepare_frame (1 TG x 64 threads)
 *       buf(0): constant HordeBatchHeader&   batch_hdr
 *       buf(1): constant HordeBlastSlot*     cpu_blasts      [HORDE_MAX_BLASTS]
 *       buf(2): device   HordeBlastQueue&    blast_q_in      (prev frame's queued)
 *       buf(3): device   HordeBlastQueue&    blast_q_out     (cleared for this frame)
 *       buf(4): device   HordeBlastSlot*     active_blasts   [HORDE_MAX_BLASTS]
 *       buf(5): device   HordeDeathCountHeader& death_cnt    (raw_count = 0)
 *       buf(6): device   HordeCounters&      counters        (zeroed)
 *       buf(7): device   HordeCombatReadback& readback       (zeroed; best_magnet_key=0xFFFFFFFF; frame_tick=tick)
 *       buf(8): device   atomic_uint*        bucket_counts   [40] (zeroed)
 *       (Drains cpu_blasts + up to HORDE_BLAST_DRAIN_CAP from blast_q_in into
 *        active_blasts; carries any remainder into blast_q_out; stores total
 *        drained count in blast_q_out.hdr.active_count.)
 *
 *  2. kernel horde_clear_grid (ceil(148480/256) TGs x 256 threads)
 *       buf(0): device   atomic_uint*        cell_counts     [HGRID_TOTAL_CELLS]
 *       buf(1): device   HordeMacroCell*     macro_cells     [HGRID_MACRO_CELLS]
 *
 *  3. kernel horde_bulk_seed (ceil(active_cap/256) TGs x 256 threads)
 *     (dispatched only when HORDE_BATCH_CLEAR_ALL or HORDE_BATCH_BULK_SEED is set)
 *       buf(0): constant HordeFrameGpu&      frame
 *       buf(1): constant HordeBatchHeader&   batch_hdr
 *       buf(2): constant HordeArchSpec*      arch_specs      [5]
 *       buf(3): device   EnemyCull16*        cull            [maxCap]
 *       buf(4): device   EnemyVis16*         vis             [maxCap]
 *       buf(5): device   EnemyVel16*         vel             [maxCap]
 *       buf(6): device   atomic_int*         hp              [maxCap]
 *       buf(7): device   uint*               gen             [maxCap]
 *       tex(0): texture2d<float>             terrain_sdf     (512x512 RGBA16F)
 *       smp(0): sampler                      linear_clamp
 *
 *  4. kernel horde_apply_deltas (ceil(delta_count/64) TGs x 64 threads)
 *       buf(0): constant HordeFrameGpu&      frame
 *       buf(1): constant HordeBatchHeader&   batch_hdr
 *       buf(2): constant HordeDeltaCmd*      deltas          [HORDE_MAX_DELTAS]
 *       buf(3): constant HordeArchSpec*      arch_specs      [5]
 *       buf(4): device   EnemyCull16*        cull            [maxCap]
 *       buf(5): device   EnemyVis16*         vis             [maxCap]
 *       buf(6): device   EnemyVel16*         vel             [maxCap]
 *       buf(7): device   atomic_int*         hp              [maxCap]
 *       buf(8): device   uint*               gen             [maxCap]
 *       buf(9): device   BowDeathEvent*      death_events    [4096]
 *       buf(10): device  HordeDeathCountHeader& death_cnt
 *       tex(0): texture2d<float>             terrain_sdf
 *       smp(0): sampler                      linear_clamp
 *
 *  5. kernel horde_hgrid_count (ceil(active_cap/256) TGs x 256 threads)
 *       buf(0): constant HordeFrameGpu&      frame
 *       buf(1): constant HordeArchSpec*      arch_specs      [5]
 *       buf(2): device const EnemyCull16*    cull            [maxCap]
 *       buf(3): device const EnemyVis16*     vis             [maxCap]
 *       buf(4): device   uint*               ent_cell        [maxCap] (HORDE_SLOT_NIL if dead)
 *       buf(5): device   atomic_uint*        cell_counts     [HGRID_TOTAL_CELLS]
 *       buf(6): device   HordeMacroCell*     macro_cells     [HGRID_MACRO_CELLS]
 *
 *  6. kernel horde_hgrid_scan_blocks (145 TGs x 256 threads, 4 items/thread)
 *       buf(0): device const uint*           cell_counts     [HGRID_TOTAL_CELLS]
 *       buf(1): device   uint*               cell_starts     [HGRID_TOTAL_CELLS]
 *       buf(2): device   uint*               block_sums      [HGRID_SCAN_BLOCKS]
 *
 *  7. kernel horde_hgrid_scan_spine (1 TG x 256 threads)
 *       buf(0): device   uint*               block_sums      [HGRID_SCAN_BLOCKS]
 *
 *  8. kernel horde_hgrid_scan_add (145 TGs x 256 threads, 4 items/thread)
 *       buf(0): device   uint*               cell_starts     [HGRID_TOTAL_CELLS]
 *       buf(1): device const uint*           block_sums      [HGRID_SCAN_BLOCKS]
 *       buf(2): device   atomic_uint*        cell_cursor     [HGRID_TOTAL_CELLS]
 *
 *  9. kernel horde_hgrid_scatter (ceil(active_cap/256) TGs x 256 threads)
 *       buf(0): constant HordeFrameGpu&      frame
 *       buf(1): device const EnemyCull16*    cull            [maxCap]
 *       buf(2): device const uint*           ent_cell        [maxCap]
 *       buf(3): device   atomic_uint*        cell_cursor     [HGRID_TOTAL_CELLS]
 *       buf(4): device   float4*             sorted_pos_r    [maxCap]
 *       buf(5): device   uint*               sorted_slot     [maxCap]
 *
 * 10. kernel horde_step (ceil(active_cap/256) TGs x 256 threads)
 *       buf(0):  constant HordeFrameGpu&     frame
 *       buf(1):  constant HordeBatchHeader&  batch_hdr
 *       buf(2):  constant HordeArchSpec*     arch_specs      [5]
 *       buf(3):  constant HordeVortexSlot*   vortices        [HORDE_MAX_VORTICES]
 *       buf(4):  device const HordeBlastSlot* active_blasts  [HORDE_MAX_BLASTS]
 *       buf(5):  device   HordeBlastQueue&   blast_q_out     (reads hdr.active_count, appends new)
 *       buf(6):  device   EnemyCull16*       cull            [maxCap]
 *       buf(7):  device   EnemyVis16*        vis             [maxCap]
 *       buf(8):  device   EnemyVel16*        vel             [maxCap]
 *       buf(9):  device   atomic_int*        hp              [maxCap]
 *       buf(10): device const uint*          gen             [maxCap]
 *       buf(11): device const uint*          cell_starts     [HGRID_TOTAL_CELLS]
 *       buf(12): device const uint*          cell_counts     [HGRID_TOTAL_CELLS]
 *       buf(13): device const float4*        sorted_pos_r    [maxCap]
 *       buf(14): device const uint*          sorted_slot     [maxCap]
 *       buf(15): device   BowDeathEvent*     death_events    [4096]
 *       buf(16): device   HordeDeathCountHeader& death_cnt
 *       buf(17): device   HordeCombatReadback& readback
 *       buf(18): device   HordeCounters&     counters
 *       tex(0):  texture2d<float>            terrain_sdf     (512x512 RGBA16F)
 *       tex(1):  texture2d<float>            flow_tex        (256x256 RG8Snorm)
 *       smp(0):  sampler                     linear_clamp
 *
 * 11. kernel horde_arrow_ccd (arrow_count TGs x 32 threads — 1 SIMD32/arrow)
 *       buf(0):  constant HordeFrameGpu&     frame
 *       buf(1):  constant HordeBatchHeader&  batch_hdr
 *       buf(2):  constant HordeArrowSeg*     arrows          [HORDE_MAX_ARROW_SEGS]
 *       buf(3):  constant HordeArchSpec*     arch_specs      [5]
 *       buf(4):  constant PartPivot*         pivots          [40]
 *       buf(5):  device   EnemyCull16*       cull            [maxCap]
 *       buf(6):  device   EnemyVis16*        vis             [maxCap]
 *       buf(7):  device   EnemyVel16*        vel             [maxCap]
 *       buf(8):  device   atomic_int*        hp              [maxCap]
 *       buf(9):  device const uint*          gen             [maxCap]
 *       buf(10): device const uint*          cell_starts     [HGRID_TOTAL_CELLS]
 *       buf(11): device const uint*          cell_counts     [HGRID_TOTAL_CELLS]
 *       buf(12): device const float4*        sorted_pos_r    [maxCap]
 *       buf(13): device const uint*          sorted_slot     [maxCap]
 *       buf(14): device const HordeMacroCell* macro_cells    [HGRID_MACRO_CELLS]
 *       buf(15): device   HordeBlastQueue&   blast_q_out
 *       buf(16): device   BowDeathEvent*     death_events    [4096]
 *       buf(17): device   HordeDeathCountHeader& death_cnt
 *       buf(18): device   HordeHitEvent*     hit_events      [HORDE_MAX_HIT_EVENTS]
 *       buf(19): device   HordeCombatReadback& readback
 *
 * 12. kernel horde_magnetism (ceil(active_cap/256) TGs x 256 threads; only if magnet_on)
 *       buf(0): constant HordeFrameGpu&      frame
 *       buf(1): constant HordeArchSpec*      arch_specs      [5]
 *       buf(2): device const EnemyCull16*    cull            [maxCap]
 *       buf(3): device const EnemyVis16*     vis             [maxCap]
 *       buf(4): device   HordeCombatReadback& readback
 *
 * 13. kernel horde_resolve_attachments (ceil(attach_count/64) TGs x 64 threads)
 *       buf(0): constant HordeBatchHeader&   batch_hdr
 *       buf(1): constant HordeAttachment*    attachments     [HORDE_MAX_ATTACHMENTS]
 *       buf(2): constant PartPivot*          pivots          [40]
 *       buf(3): device const EnemyCull16*    cull            [maxCap]
 *       buf(4): device const EnemyVis16*     vis             [maxCap]
 *       buf(5): device const uint*           gen             [maxCap]
 *       buf(6): device   HordeTrs32*         resolved_arrows [HORDE_MAX_ATTACHMENTS]
 *               (scale = 1.0 alive, 0.0 dropped, -1.0 cascaded/inactive)
 *
 * 14. kernel horde_digest (ceil(active_cap/256) TGs x 256 threads; optional)
 *       buf(0): constant HordeFrameGpu&      frame
 *       buf(1): device const EnemyCull16*    cull            [maxCap]
 *       buf(2): device const int*            hp              [maxCap]
 *       buf(3): device   HordeCounters&      counters
 *
 * === B. bow/shaders/horde_render.metal (MTLMathModeFast / -ffast-math) ===
 *
 *  1. kernel horde_cull_classify (ceil(active_cap/256) TGs x 256 threads)
 *       buf(0): constant HordeFrameGpu&      frame
 *       buf(1): constant HordeArchSpec*      arch_specs      [5]
 *       buf(2): device const EnemyCull16*    cull            [maxCap]
 *       buf(3): device const EnemyVis16*     vis             [maxCap]
 *       buf(4): device   ushort*             packed_bucket   [maxCap] (main_b | (shad_b<<8))
 *       buf(5): device   atomic_uint*        bucket_counts   [40]
 *       buf(6): device   atomic_uint*        lod4_splat      [width * height]
 *       buf(7): device   HordeCounters&      counters
 *       tex(0): texture2d<float>             hiz_tex         (512x256 R32F; used if HIZ_VALID)
 *
 *  2. kernel horde_cull_scan (1 TG x 64 threads)
 *       buf(0): device const uint*           bucket_counts   [40]
 *       buf(1): constant HordeBucketMeta*    bucket_meta     [40]
 *       buf(2): constant HordeMeshSliceGpu*  mesh_slices     [20]
 *       buf(3): device   HordeDrawIndexedArgs* draw_args     [40]
 *       buf(4): device   atomic_uint*        bucket_cursor   [40]
 *       buf(5): device   uint*               bucket_ends     [40] (for dying cap clamp)
 *       buf(6): device   HordeCounters&      counters
 *
 *  3. kernel horde_cull_scatter (ceil(active_cap/256) TGs x 256 threads)
 *       buf(0): constant HordeFrameGpu&      frame
 *       buf(1): device const ushort*         packed_bucket   [maxCap]
 *       buf(2): device const EnemyVis16*     vis             [maxCap]
 *       buf(3): device   atomic_uint*        bucket_cursor   [40]
 *       buf(4): device const uint*           bucket_ends     [40]
 *       buf(5): device   DrawRef*            draw_refs       [2 * maxCap]
 *
 *  4. kernel horde_ao_splat (ceil(active_cap/256) TGs x 256 threads)
 *       buf(0): constant HordeFrameGpu&      frame
 *       buf(1): device const EnemyCull16*    cull            [maxCap]
 *       buf(2): device const EnemyVis16*     vis             [maxCap]
 *       buf(3): device   atomic_uint*        ao_accum        [512 * 512]
 *
 *  5. kernel horde_ao_resolve (32x32 TGs x 16x16 threads = 512x512)
 *       buf(0): device   uint*               ao_accum        [512 * 512] (cleared after read)
 *       tex(0): texture2d<half, access::write> contact_ao    (512x512 R8Unorm; 1=lit, 0=dark)
 *
 *  6. kernel horde_lod4_clear (ceil(w*h/256) TGs x 256 threads; or blit fillBuffer)
 *       buf(0): device   uint*               lod4_splat      [width * height]
 *       buf(1): constant uint&               pixel_count
 *
 *  7. kernel horde_hiz_build (32x16 TGs x 16x16 threads = 512x256; optional)
 *       tex(0): texture2d<float, access::read>  resolved_depth (1x Depth32Float)
 *       tex(1): texture2d<float, access::write> hiz_tex        (512x256 R32Float; z<0.04 -> 1.0)
 *
 *  8. vertex horde_shadow_vs (FS = nil; 16 B VOut: float4 pos [[position]])
 *       buf(0): constant HordeFrameGpu&      frame
 *       buf(1): device const EnemyVert*      vb
 *       buf(2): constant PartPivot*          pivots          [40]
 *       buf(3): device const EnemyCull16*    cull
 *       buf(4): device const EnemyVis16*     vis
 *       buf(5): device const DrawRef*        draw_refs
 *       buf(6): constant HordeDrawPush&      push
 *
 *  9. vertex horde_mesh_vs  (same VS buffer slots 0..6 as horde_shadow_vs!)
 *     fragment horde_mesh_opaque_fs (NO discard, NO sample_mask, NO depth!)
 *     fragment horde_mesh_dying_fs  (ember dissolve with discard_fragment())
 *       buf(0): constant HordeFrameGpu&      frame
 *       buf(1): constant HordeDrawPush&      push
 *       buf(2): device const HordeGpuLight*  lights          (optional; read iff push.light_count > 0)
 *       buf(3): device const uint*           light_clusters  (optional; may be unbound/dummy)
 *       tex(0): depth2d<float>               shadow_tex      (2048x2048 Depth16Unorm)
 *       tex(1): texture2d<half>              contact_ao      (512x512 R8Unorm)
 *       smp(0): sampler                      shadow_cmp      (compare less_equal, linear, clamp)
 *       smp(1): sampler                      linear_clamp
 *       Output: half4 (rgb = HDR, a = -0.7h body / -1.0h weakpoint)
 *
 * 10. vertex horde_impostor_vs (buf 0..6 same as horde_shadow_vs + buf(7) arch_specs[5])
 *     fragment horde_impostor_fs (alpha-cutout discard_fragment(), drawn after opaque)
 *       buf(0): constant HordeFrameGpu&      frame
 *       buf(1): constant HordeDrawPush&      push
 *       tex(0): texture2d_array<half>        imp_albedo      (256x256 RGBA8Unorm x 5)
 *       tex(1): texture2d_array<half>        imp_normal      (256x256 RGBA8Unorm x 5)
 *       smp(0): sampler                      linear_clamp
 *       Output: half4 (rgb = HDR, a = -0.7h body / -1.0h weakpoint)
 *
 * 11. vertex horde_lod4_vs (fullscreen tri, vid 0..2, no VB)
 *     fragment horde_lod4_fs (depth-tested resolve, discard if empty or occluded)
 *       buf(0): constant HordeFrameGpu&      frame
 *       buf(1): device const uint*           lod4_splat      [width * height]
 *       tex(0): texture2d<float>             resolved_depth  (1x Depth32Float)
 *
 * === C. bow/shaders/impostor_bake.metal (startup baker) ===
 *
 *  1. vertex impostor_bake_vs
 *       buf(0): device const EnemyVert*           vb
 *       buf(1): constant HordeImpostorBakeParams& params
 *     fragment impostor_bake_fs
 *       color(0): half4 albedo_alpha  (RGBA8Unorm: rgb = albedo/tint, a = 1.0)
 *       color(1): half4 normal_emiss  (RGBA8Unorm: rgb = world-ish local nrm*0.5+0.5,
 *                                      a = mat/emiss code: 0=obs, 0.33=basalt, 0.66=ember, 1.0=cyan)
 *
 *  2. kernel impostor_dilate_cs (16x16 TGs x 16x16 threads per slice; optional)
 *       tex(0): texture2d<half, access::read>  src_albedo
 *       tex(1): texture2d<half, access::read>  src_normal
 *       tex(2): texture2d<half, access::write> dst_albedo
 *       tex(3): texture2d<half, access::write> dst_normal
 *       buf(0): constant HordeImpostorBakeParams& params
 */

/* -------------------------------------------------------------------------- */
/* Shared Inline Helpers                                                      */
/* -------------------------------------------------------------------------- */

#define HORDE_PI     3.14159265358979323846f
#define HORDE_TWO_PI 6.28318530717958647692f

inline uint horde_pcg_hash(uint v) {
    uint state = v * 747796405u + 2891336453u;
    uint word  = ((state >> ((state >> 28u) + 4u)) ^ state) * 277803737u;
    return (word >> 22u) ^ word;
}

inline float horde_u01(uint v) {
    return float(v >> 8u) * (1.0f / 16777216.0f);
}

inline bool horde_is_viewmodel_z(float z_win) {
    return z_win < HORDE_VIEWMODEL_Z_MAX;
}

inline float horde_ndc_to_win_z(float z_ndc) {
    return HORDE_VIEWMODEL_Z_MAX + (1.0f - HORDE_VIEWMODEL_Z_MAX) * z_ndc;
}

inline float2 horde_world_to_uv(float2 xz) {
    return (xz + float2(HORDE_WORLD_HALF)) * (1.0f / HORDE_WORLD_SIZE);
}

inline float4x4 horde_mat4_from_arr(constant const float *m) {
    return float4x4(
        float4(m[0],  m[1],  m[2],  m[3]),
        float4(m[4],  m[5],  m[6],  m[7]),
        float4(m[8],  m[9],  m[10], m[11]),
        float4(m[12], m[13], m[14], m[15])
    );
}

inline float4x4 horde_mat4_from_arr(thread const float *m) {
    return float4x4(
        float4(m[0],  m[1],  m[2],  m[3]),
        float4(m[4],  m[5],  m[6],  m[7]),
        float4(m[8],  m[9],  m[10], m[11]),
        float4(m[12], m[13], m[14], m[15])
    );
}

/* ---- EnemyVis16 pack / unpack (thread-local struct, never in buffers) ---- */

struct HordeVisUnpacked {
    float yaw;        /* [-pi, pi] */
    float pitch;      /* [-pi/2, pi/2] */
    float scale;      /* [0, 4.0] */
    uint  flags;      /* 2 bits: HORDE_VIS_* */
    float phase;      /* [0, 2*pi) */
    float speed;      /* [0, 32.0] m/s */
    uint  state;      /* 4 bits: AI_STATE_* */
    uint  arch;       /* 3 bits: 0..4 */
    uint  lod;        /* 2 bits: 0..3 */
    uint  part_mask;  /* 8 bits: 1 = intact, 0 = broken/collapsed */
    uint  hit_tick;   /* 12 bits: tick & 0xFFF */
    uint  hit_kind;   /* 2 bits: HORDE_HIT_KIND_* */
    uint  tint_seed;  /* 10 bits: 0..1023 */
    uint  death_tick; /* 16 bits: tick & 0xFFFF */
    uint  fuse_ticks; /* 8 bits: remaining fuse ticks (0 = inactive) */
    uint  chain_gen;  /* 4 bits: 0..8 */
    uint  squad_lo;   /* 4 bits: squad_id & 0xF */
    uint  status = 0u; /* 7 bits (anim_state.rsv): status_kind:3 | status_ttl:4 */
};

/* Matches BOW_STATUS_* in game_abi.h (packed in EnemyVis16.anim_state bits 25..31). */
#define HORDE_STATUS_NONE   0u
#define HORDE_STATUS_SHOCK  2u
#define HORDE_STATUS_RIME   3u
#define HORDE_STATUS_PACK(kind, ttl) ((((kind) & 0x7u)) | (((ttl) & 0xFu) << 3u))
#define HORDE_STATUS_KIND(s)         ((s) & 0x7u)
#define HORDE_STATUS_TTL(s)          (((s) >> 3u) & 0xFu)

inline EnemyVis16 horde_pack_vis16(thread const HordeVisUnpacked &u) {
    float yaw_n   = fract((u.yaw + HORDE_PI) * (1.0f / HORDE_TWO_PI));
    float pitch_n = clamp((u.pitch + 0.5f * HORDE_PI) * (1.0f / HORDE_PI), 0.0f, 1.0f);
    float scale_n = clamp(u.scale * 0.25f, 0.0f, 1.0f);
    float phase_n = fract(u.phase * (1.0f / HORDE_TWO_PI));
    float speed_n = clamp(u.speed * (1.0f / 32.0f), 0.0f, 1.0f);

    uint yaw_q   = uint(yaw_n   * 4095.0f + 0.5f) & 0xFFFu;
    uint pitch_q = uint(pitch_n *  255.0f + 0.5f) & 0xFFu;
    uint scale_q = uint(scale_n * 1023.0f + 0.5f) & 0x3FFu;
    uint phase_q = uint(phase_n * 1023.0f + 0.5f) & 0x3FFu;
    uint speed_q = uint(speed_n *   63.0f + 0.5f) & 0x3Fu;

    EnemyVis16 v;
    v.rot_scale = yaw_q
                | (pitch_q << 12u)
                | (scale_q << 20u)
                | ((u.flags & 0x3u) << 30u);
    v.anim_state = phase_q
                 | (speed_q << 10u)
                 | ((u.state  & 0xFu)  << 16u)
                 | ((u.arch   & 0x7u)  << 20u)
                 | ((u.lod    & 0x3u)  << 23u)
                 | ((u.status & 0x7Fu) << 25u);
    v.fx_mask = (u.part_mask & 0xFFu)
              | ((u.hit_tick  & 0xFFFu) << 8u)
              | ((u.hit_kind  & 0x3u)   << 20u)
              | ((u.tint_seed & 0x3FFu) << 22u);
    v.death_fuse = (u.death_tick & 0xFFFFu)
                 | ((u.fuse_ticks & 0xFFu) << 16u)
                 | ((u.chain_gen  & 0xFu)  << 24u)
                 | ((u.squad_lo   & 0xFu)  << 28u);
    return v;
}

inline HordeVisUnpacked horde_unpack_vis16(EnemyVis16 v) {
    HordeVisUnpacked u;
    uint yaw_q   =  v.rot_scale & 0xFFFu;
    uint pitch_q = (v.rot_scale >> 12u) & 0xFFu;
    uint scale_q = (v.rot_scale >> 20u) & 0x3FFu;
    u.flags      = (v.rot_scale >> 30u) & 0x3u;

    u.yaw   = (float(yaw_q)   * (1.0f / 4095.0f)) * HORDE_TWO_PI - HORDE_PI;
    u.pitch = (float(pitch_q) * (1.0f /  255.0f)) * HORDE_PI - 0.5f * HORDE_PI;
    u.scale =  float(scale_q) * (4.0f / 1023.0f);

    uint phase_q =  v.anim_state & 0x3FFu;
    uint speed_q = (v.anim_state >> 10u) & 0x3Fu;
    u.phase      = (float(phase_q) * (1.0f / 1023.0f)) * HORDE_TWO_PI;
    u.speed      =  float(speed_q) * (32.0f / 63.0f);
    u.state      = (v.anim_state >> 16u) & 0xFu;
    u.arch       = min((v.anim_state >> 20u) & 0x7u, HORDE_ARCH_COUNT - 1u);
    u.lod        = (v.anim_state >> 23u) & 0x3u;
    u.status     = (v.anim_state >> 25u) & 0x7Fu;

    u.part_mask  =  v.fx_mask & 0xFFu;
    u.hit_tick   = (v.fx_mask >> 8u)  & 0xFFFu;
    u.hit_kind   = (v.fx_mask >> 20u) & 0x3u;
    u.tint_seed  = (v.fx_mask >> 22u) & 0x3FFu;

    u.death_tick =  v.death_fuse & 0xFFFFu;
    u.fuse_ticks = (v.death_fuse >> 16u) & 0xFFu;
    u.chain_gen  = (v.death_fuse >> 24u) & 0xFu;
    u.squad_lo   = (v.death_fuse >> 28u) & 0xFu;
    return u;
}

inline uint horde_vis_arch(EnemyVis16 v) {
    return min((v.anim_state >> 20u) & 0x7u, HORDE_ARCH_COUNT - 1u);
}

inline uint horde_vis_state(EnemyVis16 v) {
    return (v.anim_state >> 16u) & 0xFu;
}

inline bool horde_vis_is_dying(EnemyVis16 v) {
    return ((v.rot_scale >> 30u) & HORDE_VIS_DYING) != 0u;
}

/* Volatile Bearer/Colossus swell: 1.0 -> 1.45x as fuse_ticks counts down. */
inline float horde_fuse_swell(uint state, uint fuse_ticks) {
    if (state != AI_STATE_FUSE) return 1.0f;
    float t = clamp(1.0f - float(fuse_ticks) * (1.0f / 16.0f), 0.0f, 1.0f);
    return 1.0f + 0.45f * t * t;
}

/* ---- Octahedral normal encoding (snorm16) ---- */

inline short2 horde_pack_oct_snorm16(float3 n) {
    float inv_l1 = 1.0f / max(abs(n.x) + abs(n.y) + abs(n.z), 1e-8f);
    float2 p = n.xy * inv_l1;
    if (n.z < 0.0f) {
        float2 s = float2(p.x >= 0.0f ? 1.0f : -1.0f, p.y >= 0.0f ? 1.0f : -1.0f);
        p = (1.0f - abs(p.yx)) * s;
    }
    p = clamp(p, float2(-1.0f), float2(1.0f));
    return short2(round(p * 32767.0f));
}

inline float3 horde_unpack_oct_snorm16(short2 e) {
    float2 f = clamp(float2(e) * (1.0f / 32767.0f), float2(-1.0f), float2(1.0f));
    float3 n = float3(f.x, f.y, 1.0f - abs(f.x) - abs(f.y));
    float t = max(-n.z, 0.0f);
    n.x += (n.x >= 0.0f) ? -t : t;
    n.y += (n.y >= 0.0f) ? -t : t;
    return normalize(n);
}

/* ---- Hemi-octahedral encoding for 8x8 impostor atlas (upper hemisphere +Y) ---- */

inline float2 horde_hemi_oct_encode(float3 d) {
    /* d points from object center toward camera, y clamped >= 0. */
    float3 v = float3(d.x, max(d.y, 0.0f), d.z);
    float inv_l1 = 1.0f / max(abs(v.x) + v.y + abs(v.z), 1e-6f);
    float2 p = float2(v.x, v.z) * inv_l1;
    return float2(p.x + p.y, p.x - p.y) * 0.5f + 0.5f; /* [0, 1]^2 */
}

inline float3 horde_hemi_oct_decode(float2 uv) {
    float2 e = uv * 2.0f - 1.0f;
    float2 p = float2(e.x + e.y, e.x - e.y) * 0.5f;
    float y = max(1.0f - abs(p.x) - abs(p.y), 0.0f);
    return normalize(float3(p.x, y, p.y));
}

/* ---- LOD4 32-bit atomic_fetch_max splat pack / unpack ---- */

inline uint horde_lod4_pack(float z_win, uint arch, uint is_core, uint is_hit, uint tint4) {
    /* Nearer = larger depth16 so atomic_fetch_max keeps the closest enemy; 0 = empty. */
    float inv_z = clamp(1.0f - z_win, 0.0f, 1.0f);
    uint d16 = max(1u, min(65535u, uint(inv_z * 65535.0f + 0.5f)));
    uint p16 = (arch & 0x7u)
             | ((is_core & 0x1u) << 3u)
             | ((is_hit  & 0x1u) << 4u)
             | ((tint4   & 0xFu) << 5u);
    return (d16 << 16u) | p16;
}

inline float horde_lod4_unpack_z(uint packed) {
    return 1.0f - float(packed >> 16u) * (1.0f / 65535.0f);
}

/* ---- EXACT shared procedural part animation (VS + arrow CCD + attachments) ---- */

/*
 * Computes the animated local-space transform for one part around its pivot:
 *   p_anim = out_pivot + out_rot * (p_local - rest_pivot)
 *   n_anim = normalize(out_rot * n_local)
 * When `part_alive == 0`, returns zero rotation and zero pivot so detached
 * parts collapse cleanly to (0, 0, 0) — NEVER NaN under MTLMathModeFast.
 */
inline void horde_eval_part_transform(
    PartPivot piv,
    float phase,
    float speed_norm,
    uint state,
    uint part_alive,
    thread float3 &out_rest_pivot,
    thread float3 &out_pivot,
    thread float3x3 &out_rot
) {
    out_rest_pivot = float3(piv.pivot_axis.xyz);
    if (part_alive == 0u) {
        out_pivot = float3(0.0f);
        out_rot   = float3x3(float3(0.0f), float3(0.0f), float3(0.0f));
        return;
    }

    uint  mode  = uint(clamp(round(float(piv.pivot_axis.w)), 0.0f, 6.0f));
    float amp   = float(piv.amp_phase.x);
    float poff  = float(piv.amp_phase.y);
    float freq  = float(piv.amp_phase.z);
    float bob_a = float(piv.amp_phase.w);

    float drive = clamp(0.30f + 0.70f * speed_norm, 0.25f, 1.5f);
    if (state == AI_STATE_TELEGRAPH) {
        drive *= 1.45f;
    } else if (state == AI_STATE_STAGGER) {
        drive *= 0.45f;
    }

    float arg = phase * (freq > 0.0f ? freq : 1.0f) + poff;
    float s_a = sin(arg);
    float c_a = cos(arg);

    float3 offset = float3(0.0f, bob_a * s_a, 0.0f);
    if (state == AI_STATE_TELEGRAPH) {
        offset.y += 0.08f;
    }

    float3x3 R = float3x3(
        float3(1.0f, 0.0f, 0.0f),
        float3(0.0f, 1.0f, 0.0f),
        float3(0.0f, 0.0f, 1.0f)
    );

    if (mode == 0u) {
        float a = amp * drive * s_a;
        float ca = cos(a), sa = sin(a);
        R = float3x3(float3(1, 0, 0), float3(0, ca, sa), float3(0, -sa, ca));
    } else if (mode == 1u) {
        float a = amp * drive * s_a;
        float ca = cos(a), sa = sin(a);
        R = float3x3(float3(ca, 0, -sa), float3(0, 1, 0), float3(sa, 0, ca));
    } else if (mode == 2u || mode == 4u) {
        float a = amp * (mode == 4u ? max(drive, 0.85f) : drive) * s_a;
        float ca = cos(a), sa = sin(a);
        R = float3x3(float3(ca, sa, 0), float3(-sa, ca, 0), float3(0, 0, 1));
    } else if (mode == 3u) {
        offset.y += amp * s_a;
        float a = 0.22f * c_a;
        float ca = cos(a), sa = sin(a);
        R = float3x3(float3(ca, 0, -sa), float3(0, 1, 0), float3(sa, 0, ca));
    } else if (mode == 5u) {
        float a = arg * (amp >= 0.0f ? 1.0f : -1.0f);
        float ca = cos(a), sa = sin(a);
        R = float3x3(float3(ca, 0, -sa), float3(0, 1, 0), float3(sa, 0, ca));
    } else if (mode == 6u) {
        float sc = max(0.25f, 1.0f + amp * s_a);
        R = float3x3(float3(sc, 0, 0), float3(0, sc, 0), float3(0, 0, sc));
    }

    out_pivot = out_rest_pivot + offset;
    out_rot   = R;
}

inline float3 horde_transform_part_point(
    float3 local_p,
    PartPivot piv,
    float phase,
    float speed_norm,
    uint state,
    uint part_alive
) {
    float3 rest_piv, anim_piv;
    float3x3 R;
    horde_eval_part_transform(piv, phase, speed_norm, state, part_alive, rest_piv, anim_piv, R);
    return anim_piv + R * (local_p - rest_piv);
}

/* Forward is +Z in local archetype space; yaw rotates around +Y, pitch around +X. */
inline float3x3 horde_yaw_pitch_mat(float yaw, float pitch) {
    float cy = cos(yaw),   sy = sin(yaw);
    float cp = cos(pitch), sp = sin(pitch);
    /* Ry(yaw) * Rx(pitch), column-major */
    return float3x3(
        float3( cy,       0.0f, -sy),
        float3( sy * sp,  cp,    cy * sp),
        float3( sy * cp, -sp,    cy * cp)
    );
}

inline float3 horde_local_to_world(
    float3 local_p,
    float3 root_pos,
    float yaw,
    float pitch,
    float scale
) {
    return root_pos + horde_yaw_pitch_mat(yaw, pitch) * (local_p * scale);
}

/* ---- Default Archetype Specs (exact match with enemy_default_arch_specs) ---- */

inline HordeArchSpec horde_default_arch_spec(uint arch) {
    switch (arch) {
        case HORDE_ARCH_SKITTERER:
            return HordeArchSpec{
                0.35f, 0.55f, 0.32f, 0.18f,
                7.5f,  9.5f,  30,    2.0f,
                1.0f,  0.0f,  0u,    HGRID_TIER_L0,
                10u,   0.0f,  1.0f,  1u
            };
        case HORDE_ARCH_STALKER:
            return HordeArchSpec{
                0.45f, 2.20f, 1.92f, 0.22f,
                8.0f,  9.0f,  160,   3.0f,
                0.65f, 0.0f,  0u,    HGRID_TIER_L0,
                35u,   0.0f,  1.0f,  1u
            };
        case HORDE_ARCH_MANTA:
            return HordeArchSpec{
                1.20f, 0.45f, 0.10f, 0.42f,
                13.0f, 18.0f, 80,    2.5f,
                0.80f, 5.0f,  1u,    HGRID_TIER_AIR,
                50u,   18.0f, 1.0f,  1u
            };
        case HORDE_ARCH_BEARER:
            return HordeArchSpec{
                0.75f, 2.60f, 1.45f, 0.55f,
                4.4f,  5.2f,  60,    2.5f,
                0.50f, 12.0f, 0u,    HGRID_TIER_L1,
                60u,   1.2f,  1.0f,  1u
            };
        case HORDE_ARCH_DAWN_SENTINEL:
            return HordeArchSpec{
                0.50f, 2.25f, 1.92f, 0.24f,
                7.5f,  9.5f,  220,   2.0f,
                0.55f, 0.0f,  0u,    HGRID_TIER_L0,
                0u,    0.0f,  1.0f,  1u
            };
        case HORDE_ARCH_DAWN_STAG:
            return HordeArchSpec{
                0.65f, 2.35f, 1.85f, 0.28f,
                11.0f, 14.0f, 280,   2.0f,
                0.45f, 0.0f,  0u,    HGRID_TIER_L1,
                0u,    0.0f,  1.0f,  1u
            };
        case HORDE_ARCH_RIFT_ARCHON:
            return HordeArchSpec{
                0.70f, 3.20f, 2.65f, 0.34f,
                8.0f,  11.0f, 260,   3.0f,
                0.45f, 0.0f,  1u,    HGRID_TIER_AIR,
                120u,  4.0f,  1.0f,  1u
            };
        default: /* HORDE_ARCH_COLOSSUS */
            return HordeArchSpec{
                2.10f, 6.50f, 3.80f, 0.60f,
                2.8f,  3.5f,  900,   4.0f,
                0.08f, 22.0f, 0u,    HGRID_TIER_L2,
                250u,  0.0f,  0.25f, 1u
            };
    }
}

/* ---- 4-Tier HGrid Cell Indexing ---- */

inline uint horde_cell_index(float3 p, uint tier) {
    float wx = p.x + HORDE_WORLD_HALF;
    float wz = p.z + HORDE_WORLD_HALF;
    if (tier == HGRID_TIER_L0) {
        uint cx = uint(clamp(int(floor(wx * (1.0f / HGRID_L0_H))), 0, int(HGRID_L0_DIM) - 1));
        uint cz = uint(clamp(int(floor(wz * (1.0f / HGRID_L0_H))), 0, int(HGRID_L0_DIM) - 1));
        return HGRID_L0_OFF + cz * HGRID_L0_DIM + cx;
    }
    if (tier == HGRID_TIER_L1) {
        uint cx = uint(clamp(int(floor(wx * (1.0f / HGRID_L1_H))), 0, int(HGRID_L1_DIM) - 1));
        uint cz = uint(clamp(int(floor(wz * (1.0f / HGRID_L1_H))), 0, int(HGRID_L1_DIM) - 1));
        return HGRID_L1_OFF + cz * HGRID_L1_DIM + cx;
    }
    if (tier == HGRID_TIER_L2) {
        uint cx = uint(clamp(int(floor(wx * (1.0f / HGRID_L2_H))), 0, int(HGRID_L2_DIM) - 1));
        uint cz = uint(clamp(int(floor(wz * (1.0f / HGRID_L2_H))), 0, int(HGRID_L2_DIM) - 1));
        return HGRID_L2_OFF + cz * HGRID_L2_DIM + cx;
    }
    uint cx = uint(clamp(int(floor(wx * (1.0f / HGRID_AIR_H))), 0, int(HGRID_AIR_X) - 1));
    uint cy = uint(clamp(int(floor((p.y - HGRID_AIR_Y_MIN) * (1.0f / HGRID_AIR_H))), 0, int(HGRID_AIR_Y) - 1));
    uint cz = uint(clamp(int(floor(wz * (1.0f / HGRID_AIR_H))), 0, int(HGRID_AIR_Z) - 1));
    return HGRID_AIR_OFF + (cy * HGRID_AIR_Z + cz) * HGRID_AIR_X + cx;
}

inline uint horde_macro_cell_index(float2 xz) {
    uint cx = uint(clamp(int(floor((xz.x + HORDE_WORLD_HALF) * (1.0f / HGRID_MACRO_H))), 0, int(HGRID_MACRO_DIM) - 1));
    uint cz = uint(clamp(int(floor((xz.y + HORDE_WORLD_HALF) * (1.0f / HGRID_MACRO_H))), 0, int(HGRID_MACRO_DIM) - 1));
    return cz * HGRID_MACRO_DIM + cx;
}

#endif /* BOW_HORDE_COMMON_H */
