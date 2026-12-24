#ifndef BOW_VFX_COMMON_H
#define BOW_VFX_COMMON_H

/*
 * bow v3 — Shared MSL 3.2 GPU-Only VFX Contract (Phase 0)
 *
 * Included by: vfx_fields.h, vfx_bake.metal, vfx_sim.metal, vfx_splat.metal,
 *              vfx_render.metal, vfx_orrery.metal, vfx_post.metal.
 *
 * Target: Apple M1 Pro (Apple7), Metal 3.2, SIMD32, 128 B cache lines.
 *   - NO 64-bit atomics.
 *   - NO Onesweep / decoupled lookback.
 *   - NO MTLAccelerationStructure.
 *   - ZERO 3-lane vectors in ANY GPU buffer struct (float3/uint3/half3 are 16/8 B).
 *   - NO discard_fragment() on A2/A3/A5 sprites (multiply alpha to 0).
 *   - ALL [[buffer(N)]] indices <= 24.
 */

#ifndef __METAL_VERSION__
#error "vfx_common.h is MSL 3.2 only; C/ObjC code must include vfx_abi.h."
#endif

#include <metal_stdlib>
using namespace metal;

#include "vfx_abi.h"

/* ============================================================================
 * 1. Function Constants & Compile-Time Pool Constants
 * ============================================================================ */

/* Optional fallback 1xu32 splat mode (default false -> Turitzin 2xu32).
 * Declare `constant bool kVfxSplat1xU32 [[function_constant(1)]];` in vfx_splat.metal if used. */
enum : uint {
    kVfxFcSplat1xU32 = 1u,
};

/* PoolCtrl array indices (buffer of PoolCtrl[VFX_CTRL_COUNT], 128 B stride = 1024 B) */
enum : uint {
    VFX_CTRL_A1_AMB   = 0u, /* A1 ambient/L3 sub-ring [0, a1_cap/2) */
    VFX_CTRL_A1_BURST = 1u, /* A1 burst sub-ring [a1_cap/2, a1_cap) */
    VFX_CTRL_A2       = 2u, /* A2 ping-pong sparks */
    VFX_CTRL_A3       = 3u, /* A3 dead-list + alive[2] puffs */
    VFX_CTRL_A4       = 4u, /* A4 debris ring head + active count */
    VFX_CTRL_A5_STRIP = 5u, /* A5 ribbon strips (vis_count = active seg refs) */
    VFX_CTRL_A5_BOLT  = 6u, /* A5 lightning bolts (vis_count = active BoltSeg32) */
    VFX_CTRL_EVENTS   = 7u, /* GpuEvent global queue (alive_out = pushed count) */
    VFX_CTRL_COUNT    = 8u,
};

/* A4 fixed visible-instance bucket partitions inside MeshDraw32[VFX_A4_VIS_CAP = 32768].
 * Eliminates a 2nd compaction pass: bucket = arch * 2 + lod.
 *   0,1 crystal (2K+2K) | 2,3 rock (2K+2K) | 4,5 obsidian (4K+4K) | 6,7 leaf (8K+8K) */
constant uint kVfxA4BucketBase[VFX_A4_BUCKET_COUNT] = {
    0u, 2048u, 4096u, 6144u, 8192u, 12288u, 16384u, 24576u
};
constant uint kVfxA4BucketCap[VFX_A4_BUCKET_COUNT] = {
    2048u, 2048u, 2048u, 2048u, 4096u, 4096u, 8192u, 8192u
};
inline uint vfx_a4_bucket_base(uint b) { return kVfxA4BucketBase[b & 7u]; }
inline uint vfx_a4_bucket_cap(uint b)  { return kVfxA4BucketCap[b & 7u]; }

/* A3 4-bit RTS radix sort constants (16 bins, 256 threads/TG, max 64 TGs for 16K) */
enum : uint {
    kVfxRadixBits   = 4u,
    kVfxRadixBins   = 16u,
    kVfxRadixTgSize = 256u,
    kVfxRadixMaxTgs = 64u, /* 16384 / 256; hist buf = 16 * 64 = 1024 uints */
    kVfxBitonicMax  = 4096u,
};

/* Splat16 velocity exponent table (m/s) */
constant float kVfxSplatVelScale[4] = { 2.0f, 8.0f, 32.0f, 128.0f };

/* Split-viewport depth constants (mirroring vfx_abi.h) */
constant float kVfxWorldZ0    = VFX_WORLD_Z0;
constant float kVfxWorldZSpan = VFX_WORLD_Z_SPAN;
constant float kVfxNearZ      = VFX_NEAR_Z;
constant float kVfxFarZ       = VFX_FAR_Z;

/* ============================================================================
 * 2. GPU-Only Pool & Auxiliary Structs (SYNTHESIS.md §3 — ZERO 3-Lane Vectors)
 * ============================================================================ */

/* A1: 16 B micro-splat.
 *   data.xy : pos 22:20:22 fixed-pt over [-512,512] x [-64,192] x [-512,512] m
 *             qx = x[0..21], qy = x[22..31] | (y[0..9] << 10), qz = y[10..31]
 *   data.z  : vel snorm 10:10:10 ([-511,511]) + 2b exp {2, 8, 32, 128} m/s in [30..31]
 *   data.w  : birth_tick:16 | life_q:8 (0=dead, *0.05s) | kind:4 | seed:4 */
struct Splat16 {
    uint4 data;
};

/* A2: 32 B stretched capsule spark (ping-pong compaction x2). */
struct Spark32 {
    float4 pos_age;      /*  0..15: xyz = world pos, w = as_type<float>(half2(age, inv_life)) */
    half4  vel_width;    /* 16..23: xyz = vel (m/s), w = half-width (m) */
    uint   stretch_meta; /* 24..27: half stretch:16 | kind:4 | mat:4 | seed:8 */
    uint   emit_rgb9e5;  /* 28..31: packed linear HDR emissive RGB9E5 */
};

/* A3: 48 B 6-way lit smoke / dust / fire / plasma puff. */
struct Puff48 {
    float4 pos_age;         /*  0..15: xyz = world pos, w = as_type<float>(half2(age, inv_life)) */
    half4  vel_rad;         /* 16..23: xyz = vel (m/s), w = radius (m) */
    half4  rot_ang_op_heat; /* 24..31: x=rot(rad), y=ang_vel(rad/s), z=opacity, w=heat [0,1] */
    uint   albedo_rgba8;    /* 32..35: RGBA8 */
    uint   emit_rgb9e5;     /* 36..39: RGB9E5 */
    uint   meta;            /* 40..43: arch:4 | frame:8 | ramp:4 | flags:16 */
    uint   seed_sh;         /* 44..47: seed:16 | effect_id:8 | pad:8 */
};

/* A4: 48 B opaque mesh particle (sim state). */
struct MeshPart48 {
    float4 pos_age;      /*  0..15: xyz = world pos, w = as_type<float>(half2(age, inv_life)) */
    half4  vel_scale;    /* 16..23: xyz = vel (m/s), w = uniform radius/scale (m) */
    half4  omega_heat;   /* 24..31: xyz = angular vel (rad/s), w = heat [0,1] */
    short4 quat_snorm16; /* 32..39: unit quat (x,y,z,w) snorm16 (no 120 Hz stall) */
    uint   rgba8;        /* 40..43: albedo tint RGBA8 */
    uint   meta;         /* 44..47: arch:3|cls:2|sleep:1|alive:1|sh:1|bnc:8|seed:16 */
};

/* A4: 32 B culled visible/shadow draw instance. */
struct MeshDraw32 {
    float4 pos_q;          /*  0..15: xyz = world pos, w = as_type<float>(quat_1010102) */
    half4  scale_xyz_heat; /* 16..23: xyz = anisotropic scale (m), w = heat [0,1] */
    uint   rgba8;          /* 24..27: albedo tint RGBA8 */
    uint   mat_fade;       /* 28..31: arch:4 | mat:4 | fade_u8:8 | flags:8 | seed:8 */
};

/* A5: 64 B ribbon strip header. */
struct RibbonHdr64 {
    uint4  head_cnt_base_capkind; /*  0..15: x=head, y=count, z=node_base, w=cap:16|kind:8|flags:8 */
    uint2  owner_state;           /* 16..23: x=owner_id, y=VFX_RIBBON_{FREE,EMIT,DRAIN} */
    float2 life_minstep;          /* 24..31: x=node_life_s, y=min_step_m */
    float4 prev_pos_arc;          /* 32..47: xyz=prev_pos, w=arc_len */
    float4 prev_tan_t;            /* 48..63: xyz=prev_tangent, w=last_spawn_t */
};

/* A5: 32 B ribbon node (stored in pow2 ring [node_base .. node_base + cap)). */
struct RibbonNode32 {
    float4 pos_arc;   /*  0..15: xyz=world pos, w=arc_len */
    float  spawn_t;   /* 16..19: sim_time when pushed */
    uint   w_energy;  /* 20..23: as_type<uint>(half2(half_width_m, energy)) */
    uint   rmf_oct;   /* 24..27: Wang 2008 RMF normal, snorm16x2 */
    uint   tint_rgba8;/* 28..31: RGBA8 */
};

/* A5: 64 B lightning bolt descriptor. */
struct BoltDesc64 {
    float4 p0_w;      /*  0..15: xyz=start pos, w=base half-width (m) */
    float4 p1_jit;    /* 16..31: xyz=end pos, w=jitter amplitude (m) */
    float4 halo_core; /* 32..47: xyz=halo linear RGB, w=core intensity */
    uint2  seed_lvl;  /* 48..55: x=seed, y=levels:8|pal:8|active:8|pad:8 */
    float2 age_fork;  /* 56..63: x=age_norm [0,1], y=fork_prob [0,1] */
};

/* A5: 32 B generated lightning segment (capsule-SDF quad). */
struct BoltSeg32 {
    float4 a_wab; /*  0..15: xyz=endpoint A, w=as_type<float>(half2(wa, wb)) */
    float4 b_eup; /* 16..31: xyz=endpoint B, w=as_type<float>(half_e:16 | u_u8:8 | pal_u8:8) */
};

/* 128 B cache-line-isolated pool control block (one Apple7 cache line). */
struct alignas(128) PoolCtrl {
    atomic_uint alive_out;     /*  0 */
    atomic_uint dead_count;    /*  4 */
    atomic_uint vis_count;     /*  8 */
    atomic_uint gpu_spawn_req; /* 12 */
    uint        alive_in;      /* 16 */
    uint        emit_count;    /* 20 */
    uint        dead_base;     /* 24 */
    uint        sim_count;     /* 28 */
    uint        ring_head;     /* 32 */
    uint        ring_tail;     /* 36 */
    uint        capacity;      /* 40 */
    uint        ping;          /* 44: 0 or 1 (active read buffer index) */
    uint        pad[20];       /* 48..127 */
};

/* 128 B cache-line-isolated per-kind GPU event quota (array of VFX_EVT_KIND_COUNT = 4). */
struct alignas(128) VfxEventQuota {
    atomic_uint count;   /*  0 */
    uint        quota;   /*  4 */
    uint        pad[30]; /*  8..127 */
};

/* 32 B GPU->GPU secondary spawn event (cap VFX_MAX_GPU_EVENTS = 16,384). */
struct GpuEvent {
    float4 pos_noct;   /*  0..15: xyz=world pos, w=as_type<float>(normal_oct) */
    half4  vel_energy; /* 16..23: xyz=vel (m/s), w=energy */
    uint   meta;       /* 24..27: kind:6|depth:2|mat:4|count:12|t_hit:8 */
    uint   seed;       /* 28..31 */
};

/* 8 B A1 -> P6 quad handoff reference (for d_px > 2.25 px, cap 32,768). */
struct QuadRef {
    uint  particle_idx; /* 0..3: index into Splat16[] */
    half2 size_alpha;   /* 4..7: x=screen/world radius (m), y=alpha/fade */
};

/* 32 B QuadRef draw-indirect + overdraw counters.
 * First 16 B == MTLDrawPrimitivesIndirectArguments. */
struct BucketCounters {
    uint        vertex_count;   /*  0: 4 (TriangleStrip) */
    atomic_uint instance_count; /*  4: clamped to VFX_QUAD_REF_CAP in finalize */
    uint        vertex_start;   /*  8: 0 */
    uint        base_instance;  /* 12: 0 */
    atomic_uint area_256px;     /* 16: accumulated pixel area / 256 */
    atomic_uint splat_count;    /* 20 */
    atomic_uint culled_count;   /* 24 */
    atomic_uint overflow_count; /* 28 */
};

/* 80 B frustum/LOD/governor uniform. */
struct CullUniforms {
    float4 frustum;    /*  0..15: p00, p11, sqrt(1+p00^2), sqrt(1+p11^2) */
    float4 depth_proj; /* 16..31: -p22, p32, 0.12, 520.0 */
    float4 lod_px;     /* 32..47: K_px, stoch_px, quad_px, clamp_px */
    float4 fade_gov;   /* 48..63: kill_px, z_fade0, z_fade1, dist_scale */
    uint4  caps;       /* 64..79: max_quads, area_cap_256, width, height */
};

/* Exact Metal indirect argument structs */
struct VfxDrawArgs { /* 16 B == MTLDrawPrimitivesIndirectArguments */
    uint vertexCount;
    uint instanceCount;
    uint vertexStart;
    uint baseInstance;
};

struct VfxDrawIndexedArgs { /* 20 B == MTLDrawIndexedPrimitivesIndirectArguments */
    uint indexCount;
    uint instanceCount;
    uint indexStart;
    int  baseVertex;
    uint baseInstance;
};

struct VfxDispatchArgs { /* 12 B == MTLDispatchThreadgroupsIndirectArguments */
    uint x;
    uint y;
    uint z;
};

/* 32 B mesh vertex — exact byte match with bow/bow_mac/mac/orrery_mesh.h. */
struct VfxMeshVert {
    float px, py, pz, ao; /*  0..15 */
    float nx, ny, nz;     /* 16..27 */
    uint  mat_part;       /* 28..31: mat:8 | part:8 | u_u8:8 | v_u8:8 */
};

/* 32 B proportional death-bridge plan computed by vfx_death_plan (1 TG). */
struct VfxDeathPlan {
    uint event_count;  /*  0: min(raw_count, BOW_MAX_DEATH_EVENTS) */
    uint total_weight; /*  4: sum of weight_q (clamped >= 1 if event_count > 0) */
    uint shard_total;  /*  8: <= VFX_DEATH_BUDGET_SHARD (2048) */
    uint ember_total;  /* 12: <= VFX_DEATH_BUDGET_EMBER (65536) */
    uint spark_total;  /* 16: <= VFX_DEATH_BUDGET_SPARK (4096) */
    uint shard_base;   /* 20: reserved A4 debris ring start */
    uint ember_base;   /* 24: reserved A1 burst sub-ring start */
    uint spark_base;   /* 28: reserved A2 write start */
};

/* 64 B per-frame emit reservation plan (written by vfx_prepare & vfx_prepare_emit_a1). */
struct VfxEmitPlan {
    uint cpu_total;      /*  0: clamped <= VFX_MAX_CPU_SPAWN */
    uint gpu_total;      /*  4: clamped <= VFX_MAX_GPU_SPAWN */
    uint a1_amb_base;    /*  8 */
    uint a1_amb_count;   /* 12 */
    uint a1_burst_base;  /* 16 */
    uint a1_burst_count; /* 20 */
    uint a1_gpu_base;    /* 24 */
    uint a1_gpu_count;   /* 28 */
    uint a2_emit_count;  /* 32 */
    uint a3_emit_count;  /* 36 */
    uint a4_emit_count;  /* 40 */
    uint a5_emit_count;  /* 44 */
    uint evt_count;      /* 48: clamped <= VFX_MAX_GPU_EVENTS */
    uint dropped;        /* 52 */
    uint pad0;           /* 56 */
    uint pad1;           /* 60 */
};

/* Consolidated indirect draw & dispatch buffer (448 B, 16 B-aligned offsets documented).
 * vfx_mac.m issues draw*Indirect / dispatchThreadgroupsWithIndirectBuffer at these offsets. */
struct VfxIndirectTable {
    VfxDrawArgs        a2_draw;                        /*   0.. 15 (16 B) TriangleStrip, v=4 */
    VfxDrawArgs        a3_draw;                        /*  16.. 31 (16 B) TriangleStrip, v=8 */
    VfxDrawArgs        a5_ribbon_draw;                 /*  32.. 47 (16 B) TriangleStrip, v=6 */
    VfxDrawArgs        a5_bolt_draw;                   /*  48.. 63 (16 B) TriangleStrip, v=4 */
    VfxDrawIndexedArgs a4_draw[VFX_A4_BUCKET_COUNT];   /*  64..223 (160 B, stride 20) */
    VfxDrawIndexedArgs a4_shadow[VFX_A4_ARCH_COUNT];   /* 224..303 ( 80 B, stride 20) */
    atomic_uint        a4_counts[VFX_A4_BUCKET_COUNT]; /* 304..335 ( 32 B) */
    atomic_uint        a4_sh_counts[VFX_A4_ARCH_COUNT];/* 336..351 ( 16 B) */
    VfxDispatchArgs    disp_emit_p0;    uint _p0;      /* 352..367 (16 B) */
    VfxDispatchArgs    disp_death;      uint _p1;      /* 368..383 (16 B) */
    VfxDispatchArgs    disp_emit_a1_cpu; uint _p2;     /* 384..399 (16 B) */
    VfxDispatchArgs    disp_emit_a1_gpu; uint _p3;     /* 400..415 (16 B) */
    VfxDispatchArgs    disp_sim_a2;     uint _p4;      /* 416..431 (16 B) */
    VfxDispatchArgs    disp_sim_a3;     uint _p5;      /* 432..447 (16 B) */
};

/* Small setBytes push-constant structs (all 16 B or 32 B, align 4) */
struct VfxBakeParams { /* 16 B */
    uint slice;
    uint arch;
    uint frame;
    uint seed;
};

struct VfxSortParams { /* 16 B */
    uint count;
    uint shift;      /* 0, 4, 8, 12 (sorting upper 16-bit key: (k >> (16 + shift)) & 0xF) */
    uint num_groups;
    uint pad0;
};

struct VfxOrreryDrawParams { /* 16 B */
    uint  part_id;   /* VFX_ORRERY_PART_* */
    uint  flags;     /* bit 0: eclipse veil pass for shell */
    float scale;     /* 1.0 default; shell passes R_ph or veil radius */
    float pad0;
};

struct VfxA4DrawParams { /* 16 B */
    uint bucket;     /* 0..7 (or 0..3 for shadow) */
    uint arch;       /* VFX_MESH_* */
    uint lod;        /* 0 or 1 */
    uint is_shadow;  /* 0 or 1 */
};

struct VfxBloomParams { /* 32 B */
    float inv_w, inv_h;
    float threshold, knee;
    float clamp_max, weight;
    uint  mip, flags; /* mip == 0 applies 5-group Karis + soft_knee + clamp_max */
};

/* Compile-time layout locks */
static_assert(sizeof(Splat16)            == 16,  "Splat16 size");
static_assert(sizeof(Spark32)            == 32,  "Spark32 size");
static_assert(sizeof(Puff48)             == 48,  "Puff48 size");
static_assert(sizeof(MeshPart48)         == 48,  "MeshPart48 size");
static_assert(sizeof(MeshDraw32)         == 32,  "MeshDraw32 size");
static_assert(sizeof(RibbonHdr64)        == 64,  "RibbonHdr64 size");
static_assert(sizeof(RibbonNode32)       == 32,  "RibbonNode32 size");
static_assert(sizeof(BoltDesc64)         == 64,  "BoltDesc64 size");
static_assert(sizeof(BoltSeg32)          == 32,  "BoltSeg32 size");
static_assert(sizeof(PoolCtrl)           == 128 && alignof(PoolCtrl) == 128, "PoolCtrl size/align");
static_assert(sizeof(VfxEventQuota)      == 128 && alignof(VfxEventQuota) == 128, "VfxEventQuota size/align");
static_assert(sizeof(GpuEvent)           == 32,  "GpuEvent size");
static_assert(sizeof(QuadRef)            == 8,   "QuadRef size");
static_assert(sizeof(BucketCounters)     == 32,  "BucketCounters size");
static_assert(sizeof(CullUniforms)       == 80,  "CullUniforms size");
static_assert(sizeof(VfxDrawArgs)        == 16,  "VfxDrawArgs size");
static_assert(sizeof(VfxDrawIndexedArgs) == 20,  "VfxDrawIndexedArgs size");
static_assert(sizeof(VfxDispatchArgs)    == 12,  "VfxDispatchArgs size");
static_assert(sizeof(VfxMeshVert)        == 32 && alignof(VfxMeshVert) == 4, "VfxMeshVert size/align");
static_assert(sizeof(VfxDeathPlan)       == 32 && alignof(VfxDeathPlan) == 4, "VfxDeathPlan size/align");
static_assert(sizeof(VfxEmitPlan)        == 64 && alignof(VfxEmitPlan) == 4, "VfxEmitPlan size/align");
static_assert(sizeof(VfxIndirectTable)   == 448, "VfxIndirectTable size");
static_assert(sizeof(VfxBakeParams)      == 16,  "VfxBakeParams size");
static_assert(sizeof(VfxSortParams)      == 16,  "VfxSortParams size");
static_assert(sizeof(VfxOrreryDrawParams)== 16,  "VfxOrreryDrawParams size");
static_assert(sizeof(VfxA4DrawParams)    == 16,  "VfxA4DrawParams size");
static_assert(sizeof(VfxBloomParams)     == 32,  "VfxBloomParams size");

static_assert(__builtin_offsetof(VfxIndirectTable, a2_draw)          == 0,   "ind a2");
static_assert(__builtin_offsetof(VfxIndirectTable, a3_draw)          == 16,  "ind a3");
static_assert(__builtin_offsetof(VfxIndirectTable, a5_ribbon_draw)   == 32,  "ind a5r");
static_assert(__builtin_offsetof(VfxIndirectTable, a5_bolt_draw)     == 48,  "ind a5b");
static_assert(__builtin_offsetof(VfxIndirectTable, a4_draw)          == 64,  "ind a4");
static_assert(__builtin_offsetof(VfxIndirectTable, a4_shadow)        == 224, "ind a4s");
static_assert(__builtin_offsetof(VfxIndirectTable, a4_counts)        == 304, "ind a4c");
static_assert(__builtin_offsetof(VfxIndirectTable, a4_sh_counts)     == 336, "ind a4sc");
static_assert(__builtin_offsetof(VfxIndirectTable, disp_emit_p0)     == 352, "ind dp0");
static_assert(__builtin_offsetof(VfxIndirectTable, disp_death)       == 368, "ind dd");
static_assert(__builtin_offsetof(VfxIndirectTable, disp_emit_a1_cpu) == 384, "ind da1c");
static_assert(__builtin_offsetof(VfxIndirectTable, disp_emit_a1_gpu) == 400, "ind da1g");
static_assert(__builtin_offsetof(VfxIndirectTable, disp_sim_a2)      == 416, "ind dsa2");
static_assert(__builtin_offsetof(VfxIndirectTable, disp_sim_a3)      == 432, "ind dsa3");

/* ============================================================================
 * 3. Canonical Binding Indices (ALL buffer indices <= 24)
 * ============================================================================ */

/* Shared buffer slots (used consistently across compute, VS, and FS) */
enum : uint {
    VFX_B_FRAME       = 0u,  /* constant VfxFrameGpu& */
    VFX_B_BATCH       = 1u,  /* device const VfxBatch* (offset = slot * VFX_BATCH_STRIDE) */
    VFX_B_EFFECTS     = 2u,  /* constant VfxEffectDesc* [128] */
    VFX_B_CTRLS       = 3u,  /* device PoolCtrl* [8] */
    VFX_B_CULL        = 4u,  /* constant CullUniforms& */
    VFX_B_INDIRECT    = 5u,  /* device VfxIndirectTable* */
    VFX_B_EMIT_PLAN   = 6u,  /* device VfxEmitPlan* */
    VFX_B_EVENTS      = 7u,  /* device GpuEvent* [16384] */
    VFX_B_EVT_QUOTAS  = 8u,  /* device VfxEventQuota* [4] */
    VFX_B_EVT_PREFIX  = 9u,  /* device uint* [16384] (inclusive prefix sum) */
    VFX_B_A1          = 10u, /* device Splat16* [a1_cap] */
    VFX_B_A2_IN       = 11u, /* device Spark32* [65536] (ping) */
    VFX_B_A2_OUT      = 12u, /* device Spark32* [65536] (pong) */
    VFX_B_A3          = 13u, /* device Puff48* [16384] */
    VFX_B_A3_DEAD     = 14u, /* device uint* [16384] */
    VFX_B_A3_ALIVE_IN = 15u, /* device uint* [16384] (ping) */
    VFX_B_A3_ALIVE_OUT= 16u, /* device uint* [16384] (pong) */
    VFX_B_A3_KEYS_A   = 17u, /* device uint* [16384] ((key16<<16)|slot) */
    VFX_B_A3_KEYS_B   = 18u, /* device uint* [16384] (radix scratch) */
    VFX_B_A4          = 19u, /* device MeshPart48* [51200] */
    VFX_B_A4_VIS      = 20u, /* device MeshDraw32* [32768] */
    VFX_B_A4_SHADOW   = 21u, /* device MeshDraw32* [2048] */
    VFX_B_STATS       = 22u, /* device VfxStats* (offset = slot * 64) */
    VFX_B_PARAMS      = 23u, /* constant <PushParams>& (setBytes) */
    VFX_B_AUX         = 24u, /* kernel-specific aux (see table below; max index == 24) */
};

/* Aliased compact slots for subsystems that don't touch A2/A3/A4 simultaneously */
enum : uint {
    /* A5 (reuses 11..15 in A5/init/render kernels; in emit_p0 uses 11..16? See table!) */
    VFX_B_A5_HDRS     = 11u, /* device RibbonHdr64* [864] */
    VFX_B_A5_NODES    = 12u, /* device RibbonNode32* [26624] */
    VFX_B_A5_SEGREFS  = 13u, /* device uint* [26624] ((strip_idx<<8)|seg_idx) */
    VFX_B_A5_BOLTS    = 14u, /* device BoltDesc64* [64] */
    VFX_B_A5_BOLTSEGS = 15u, /* device BoltSeg32* [4096] */

    /* Death bridge (vfx_death_plan / vfx_death_spawn) */
    VFX_B_DEATH_EVTS  = 13u, /* device const BowDeathEvent* [4096] */
    VFX_B_DEATH_CNT   = 14u, /* device const atomic_uint* (first uint = raw_count) */
    VFX_B_DEATH_PLAN  = 15u, /* device VfxDeathPlan* */
    VFX_B_DEATH_PFX   = 16u, /* device uint4* [4096] (inclusive: shard, ember, spark, 0) */

    /* Splat / P3 / P6 (reuses 11..16) */
    VFX_B_SPLAT       = 11u, /* device atomic_uint* [w * h * 2] (Turitzin 2xu32) */
    VFX_B_HOT_PREV    = 12u, /* device const uchar* [tiles_x * tiles_y] */
    VFX_B_HOT_CURR    = 13u, /* device uchar* [tiles_x * tiles_y] */
    VFX_B_HOT_NEXT    = 14u, /* device uchar* [tiles_x * tiles_y] */
    VFX_B_QUAD_REFS   = 15u, /* device QuadRef* [32768] */
    VFX_B_QUAD_CNTS   = 16u, /* device BucketCounters* */

    /* Clusters / Ripples / Sort / Mesh VB */
    VFX_B_CLUSTERS    = 11u, /* device uint2* [2304] */
    VFX_B_RIPPLE_IMP  = 12u, /* device atomic_uint* [256 * 256] (fixed-pt * 1024) */
    VFX_B_RADIX_HIST  = 19u, /* device uint* [16 * 64 = 1024] */
    VFX_B_MESH_VB     = 6u,  /* device const VfxMeshVert* (in A4 & Orrery VS) */
    VFX_B_A4_SLICES   = 24u, /* constant uint4* [8] (VfxMeshSlice[8]) */
};

/* Shared texture slots */
enum : uint {
    VFX_T_HEIGHT      = 0u,  /* texture2d<float> 512x512 R32Float */
    VFX_T_BIOME       = 1u,  /* texture2d<half>  256x256 RGBA8Unorm */
    VFX_T_CURL3D      = 2u,  /* texture3d<half>  64^3 RGBA16Float */
    VFX_T_DEPTH       = 3u,  /* depth2d<float>   full-res _depthTex (Depth32Float) */
    VFX_T_HALF_LIN_Z  = 4u,  /* texture2d<half>  half-res R16Float (checkerboard min/max) */
    VFX_T_HALF_SSDC_Z = 5u,  /* texture2d<float> half-res R32Float (2x2 max, t-1 in P0) */
    VFX_T_SHADOW      = 6u,  /* depth2d<float>   2048^2 _shadowTex (Depth16Unorm) */
    VFX_T_SIXWAY_POS  = 7u,  /* texture2d_array<half> 128^2 x 32 RGBA8Unorm (+X,+Y,+Z,alpha) */
    VFX_T_SIXWAY_NEG  = 8u,  /* texture2d_array<half> 128^2 x 32 RGBA8Unorm (-X,-Y,-Z,emissive) */
    VFX_T_DETAIL      = 9u,  /* texture2d<half>  256x256 RG8Unorm (FBM, Worley F1) */
    VFX_T_HAZE        = 10u, /* texture2d<half>  128x128 RG8Snorm (zero-mean) */
    VFX_T_RAMP        = 11u, /* texture2d<half>  256x4 RGBA16Float */
    VFX_T_HALF_FX     = 12u, /* texture2d<half>  half-res RGBA16Float (P4 output) */
    VFX_T_RIPPLE_IN   = 13u, /* texture2d<half>  256x256 RG16Float (h, h_prev) */
    VFX_T_RIPPLE_OUT  = 14u, /* texture2d<half, access::write> 256x256 RG16Float */
    VFX_T_SRC         = 0u,  /* bake / bloom input texture (see table) */
    VFX_T_DST0        = 1u,  /* bake output 0 */
    VFX_T_DST1        = 2u,  /* bake output 1 */
};

/* Shared sampler slots */
enum : uint {
    VFX_S_LINEAR_CLAMP  = 0u, /* linear, mip linear, clamp_to_edge */
    VFX_S_LINEAR_REPEAT = 1u, /* linear, mip linear, repeat */
    VFX_S_POINT_CLAMP   = 2u, /* nearest, clamp_to_edge */
    VFX_S_SHADOW_CMP    = 3u, /* linear, clamp_to_edge, compare_func::less_equal */
};

/*
 * ============================================================================
 * 4. CANONICAL ENTRY-POINT & BINDING TABLE (Single Source of Truth)
 * ============================================================================
 *
 * ---- vfx_bake.metal (one-time startup compute) ----
 *   vfx_bake_curl3d          : tex(0:write 64^3 RGBA16F)
 *   vfx_bake_sixway_density  : buf(23:VfxBakeParams) tex(0:write 64^3 R16F scratch)
 *   vfx_bake_sixway_project  : buf(23:VfxBakeParams) tex(0:sample 64^3 R16F, 1:write sixway_pos, 2:write sixway_neg) smp(0)
 *   vfx_bake_detail_noise    : tex(0:write 256^2 RG8Unorm)
 *   vfx_bake_haze_noise      : tex(0:write 128^2 RG8Snorm)
 *   vfx_bake_ramp_lut        : tex(0:write 256x4 RGBA16F)
 *   (vfx_mac.m generates mipmaps via MTLBlitCommandEncoder for sixway_pos/neg & detail_noise.)
 *
 * ---- vfx_sim.metal (init + P0 concurrent compute) ----
 *   vfx_init_pools      : buf(0:frame, 3:ctrls, 5:indirect, 8:evt_quotas, 10:a1, 11:a5_hdrs, 12:a5_nodes,
 *                             14:a3_dead, 19:a4, 24:a5_bolts [VFX_B_AUX]) tex(0:height) smp(0)
 *                         [Note: 1D dispatch; also clears a1 life_q=0, seeds 192 Orrery rocks + A4 leaves,
 *                          initializes 864 RibbonHdr64 (96x64, 512x32, 256x16) and 12 Orrery L4 strips.]
 *   vfx_prepare         : buf(0, 1, 2, 3, 5, 6:emit_plan, 8:evt_quotas, 15:death_plan, 16:quad_cnts, 22:stats) [1 TG x 256]
 *   vfx_cluster_lights  : buf(0, 1, 11:clusters) [grid 16x9x16, TG 8x9x1 or 4x3x4]
 *   vfx_step_ripples    : buf(0, 1, 12:ripple_imp) tex(0:height, 13:ripple_in, 14:ripple_out) smp(0) [256x256]
 *   vfx_death_plan      : buf(0, 3, 5, 13:death_evts, 14:death_cnt, 15:death_plan, 16:death_pfx) [1 TG x 256]
 *   vfx_death_spawn     : buf(0, 3, 10:a1, 12:a2_out, 13:death_evts, 15:death_plan, 16:death_pfx, 19:a4) [indirect disp_death]
 *   vfx_sim_a2          : buf(0, 1, 2, 3, 7:events, 8:evt_quotas, 11:a2_in, 12:a2_out, 24:ripple_imp)
 *                         tex(0:height, 2:curl3d, 5:half_ssdc_z) smp(0, 1, 2) [indirect disp_sim_a2]
 *   vfx_sim_a3          : buf(0, 1, 2, 3, 4:cull, 13:a3, 14:a3_dead, 15:a3_alive_in, 16:a3_alive_out, 17:a3_keys_a)
 *                         tex(0:height, 2:curl3d) smp(0, 1) [indirect disp_sim_a3]
 *   vfx_sim_a4          : buf(0, 1, 2, 3, 4:cull, 5:indirect, 7:events, 8:evt_quotas, 19:a4, 20:a4_vis, 21:a4_shadow, 24:ripple_imp)
 *                         tex(0:height, 2:curl3d, 5:half_ssdc_z) smp(0, 1, 2) [51200 threads, TG 256]
 *   vfx_sim_a5          : buf(0, 1, 2, 3, 11:a5_hdrs, 12:a5_nodes, 14:a5_bolts) [864 threads, TG 64]
 *   vfx_emit_p0         : buf(0, 1, 2, 3, 6:emit_plan, 12:a2_out, 13:a3, 14:a3_dead, 16:a3_alive_out, 17:a3_keys_a, 19:a4)
 *                         [indirect disp_emit_p0; spawns A2/A3/A4 from CPU VfxEmitterCmds via cmd_prefix binary search;
 *                          skips A0/A1/A5 cmds. A5 ribbon/bolt cmds are consumed inside vfx_sim_a5.]
 *   vfx_ribbon_prep     : buf(0, 3, 11:a5_hdrs, 12:a5_nodes, 13:a5_segrefs) [1 SIMD/strip, 864*32 or TG 32]
 *   vfx_lightning_gen   : buf(0, 1, 3, 14:a5_bolts, 15:a5_boltsegs) [1 SIMD/bolt, 64*32]
 *   vfx_sort_a3_bitonic : buf(3, 17:a3_keys_a) [1 TG x 1024, sorts N <= 4096 in-place]
 *   vfx_sort_a3_count   : buf(3, 17:keys_in, 19:radix_hist, 23:VfxSortParams) [num_groups x 256]
 *   vfx_sort_a3_scan    : buf(19:radix_hist, 23:VfxSortParams) [1 TG x 256]
 *   vfx_sort_a3_scatter : buf(3, 17:keys_in, 18:keys_out, 19:radix_hist, 23:VfxSortParams) [num_groups x 256]
 *   vfx_finalize_inpass : buf(0, 3, 5:indirect, 6:emit_plan, 22:stats, 24:a4_slices[8]) [1 TG x 32]
 *
 * ---- vfx_splat.metal (P3 compute + P6 render) ----
 *   vfx_depth_down_540p    : buf(0) tex(3:depth[read], 4:half_lin_z[write], 5:half_ssdc_z[write]) [half_w x half_h]
 *   vfx_hot_tile_seed      : buf(0, 1, 12:hot_prev, 13:hot_curr, 14:hot_next) [tiles_x x tiles_y]
 *   vfx_sim_splat_a1       : buf(0, 1, 2, 3, 4:cull, 7:events, 8:evt_quotas, 10:a1, 11:splat, 13:hot_curr,
 *                                15:quad_refs, 16:quad_cnts, 24:ripple_imp)
 *                            tex(0:height, 2:curl3d, 3:depth[read], 4:half_lin_z[read], 11:ramp) smp(0, 1)
 *   vfx_splat_orrery_a0    : buf(0, 1, 4:cull, 11:splat, 13:hot_curr) tex(3:depth[read], 4:half_lin_z[read])
 *   vfx_prepare_emit_a1    : buf(0, 1, 2, 3, 5:indirect, 6:emit_plan, 7:events, 9:evt_prefix) [1 TG x 256 or 1024]
 *   vfx_emit_a1_cpu        : buf(0, 1, 2, 3, 4:cull, 6:emit_plan, 10:a1, 11:splat, 13:hot_curr)
 *                            tex(3:depth[read], 4:half_lin_z[read], 11:ramp) smp(0) [indirect disp_emit_a1_cpu]
 *   vfx_emit_a1_gpu        : buf(0, 1, 2, 3, 4:cull, 6:emit_plan, 7:events, 9:evt_prefix, 10:a1, 11:splat, 13:hot_curr)
 *                            tex(3:depth[read], 4:half_lin_z[read], 11:ramp) smp(0) [indirect disp_emit_a1_gpu]
 *   vfx_finalize_quad_args : buf(0, 3, 4:cull, 6:emit_plan, 14:hot_next, 16:quad_cnts, 22:stats) [1 TG x 256]
 *   vfx_resolve_splat_vs   : (no bindings; fullscreen triangle, vertex_id 0..2)
 *   vfx_resolve_splat_fs   : buf(0, 11:splat, 14:hot_next) tex(3:depth[read], 4:half_lin_z, 12:half_fx) smp(0, 2)
 *                            + `half4 dst [[color(0)]]` (Apple7 programmable blending! Reads y_bg, vm_cov, enemy_mask;
 *                              PSO: blendingEnabled=NO, writeMask=RGB, depthWrite=NO, depthCompare=Always).
 *   vfx_quadref_vs         : buf(0, 10:a1, 15:quad_refs) [TriangleStrip, v=4, indirect quad_cnts@0, z in [0.04,1]]
 *   vfx_quadref_fs         : buf(0) tex(11:ramp) smp(0) [premul (One, OneMinusSrcAlpha), writeMask=RGB, depthReadOnly]
 *
 * ---- vfx_render.metal (P1/P2/P4 particle raster) ----
 *   vfx_a2_spark_vs        : buf(0, 12:a2_out) [P2 trans, TriangleStrip, v=4, indirect a2_draw]
 *   vfx_a2_spark_fs        : buf(0) [premul (One, OneMinusSrcAlpha), writeMask=RGB, depthReadOnly]
 *   vfx_a3_puff_vs         : buf(0, 1, 13:a3, 17:a3_keys_a) tex(6:shadow) smp(3) [P4 540p, TriangleStrip, v=8, indirect a3_draw]
 *   vfx_a3_puff_fs         : buf(0, 1) tex(4:half_lin_z, 7:sixway_pos, 8:sixway_neg, 9:detail, 11:ramp) smp(0, 1, 2)
 *                            [P4 540p, no depth att, premul (One, OneMinusSrcAlpha)]
 *   vfx_a4_mesh_vs         : buf(0, 6:mesh_vb, 20:a4_vis, 23:VfxA4DrawParams) tex(6:shadow) smp(3)
 *                            [P2 opaque, indexed Triangle UInt32, indirect a4_draw[0..7]]
 *   vfx_a4_mesh_fs         : buf(0, 1, 11:clusters) tex(6:shadow, 9:detail) smp(1, 3) [opaque, writes a = 0.0h]
 *   vfx_a4_shadow_vs       : buf(0, 6:mesh_vb, 21:a4_shadow, 23:VfxA4DrawParams) [P1 depth-only, indirect a4_shadow[0..3]]
 *   vfx_a5_ribbon_vs       : buf(0, 11:a5_hdrs, 12:a5_nodes, 13:a5_segrefs) [P2 trans, TriangleStrip, v=6, indirect a5_ribbon_draw]
 *   vfx_a5_ribbon_fs       : buf(0) tex(9:detail, 11:ramp) smp(0, 1) [premul, writeMask=RGB, depthReadOnly]
 *   vfx_a5_bolt_vs         : buf(0, 15:a5_boltsegs) [P2 trans, TriangleStrip, v=4, indirect a5_bolt_draw]
 *   vfx_a5_bolt_fs         : buf(0) tex(11:ramp) smp(0) [premul, writeMask=RGB, depthReadOnly]
 *
 * ---- vfx_orrery.metal (P1/P2/P4 Helion Orrery) ----
 *   vfx_orrery_shadow_vs   : buf(0, 1, 6:mesh_vb, 23:VfxOrreryDrawParams) [P1 depth-only, indexed UInt32]
 *   vfx_orrery_opaque_vs   : buf(0, 1, 6:mesh_vb, 23:VfxOrreryDrawParams) [P2 opaque, indexed UInt32]
 *   vfx_orrery_opaque_fs   : buf(0, 1, 23:VfxOrreryDrawParams) tex(6:shadow, 9:detail, 11:ramp) smp(0, 1, 3) [a = 0.0h]
 *   vfx_orrery_shell_vs    : buf(0, 1, 6:mesh_vb, 23:VfxOrreryDrawParams) [P2 trans, indexed UInt32]
 *   vfx_orrery_shell_fs    : buf(0, 1, 23:VfxOrreryDrawParams) tex(9:detail, 11:ramp) smp(0, 1) [premul, writeMask=RGB]
 *   vfx_orrery_godray_vs   : (no bindings; fullscreen tri, scissor-bounded in P4 540p)
 *   vfx_orrery_godray_fs   : buf(0, 1) tex(3:depth[read], 4:half_lin_z) smp(0, 2) [P4 540p, premul with a = 0]
 *
 * ---- vfx_post.metal (P5 distortion + P7 5-mip Jimenez bloom) ----
 *   vfx_distort_vs         : buf(0, 1) [P5 540p, TriangleStrip, v=4, instanceCount = dist_count]
 *   vfx_distort_fs         : buf(0, 1) tex(3:depth[read], 10:haze) smp(1) [RGB=Add(One,One), A=Min, clear(0,0,0,1000)]
 *   vfx_bloom_vs           : (no bindings; fullscreen tri, vertex_id 0..2)
 *   vfx_bloom_down_fs      : buf(23:VfxBloomParams) tex(0:src) smp(0) [no blend]
 *   vfx_bloom_up_fs        : buf(23:VfxBloomParams) tex(0:src) smp(0) [additive (One, One)]
 */

/* ============================================================================
 * 5. Shared Inline Helpers
 * ============================================================================ */

/* ---- RNG (PCG) & Noise ---- */

inline uint vfx_pcg_hash(uint v) {
    uint state = v * 747796405u + 2891336453u;
    uint word  = ((state >> ((state >> 28u) + 4u)) ^ state) * 277803737u;
    return (word >> 22u) ^ word;
}

inline uint3 vfx_pcg3d(uint3 v) {
    v = v * 1664525u + 1013904223u;
    v.x += v.y * v.z;
    v.y += v.z * v.x;
    v.z += v.x * v.y;
    v ^= v >> 16u;
    v.x += v.y * v.z;
    v.y += v.z * v.x;
    v.z += v.x * v.y;
    return v;
}

inline float vfx_u01(uint h) {
    return float(h >> 8u) * (1.0f / 16777216.0f); /* [0, 1) with 24-bit precision */
}

/* Interleaved Gradient Noise (Jimenez 2014) in [0, 1) */
inline float vfx_ign(float2 pix) {
    return fract(52.9829189f * fract(dot(pix, float2(0.06711056f, 0.00583715f))));
}

/* ---- Matrix & Depth ---- */

inline float4x4 vfx_mat4_from_arr(constant const float* m) {
    return float4x4(float4(m[0],  m[1],  m[2],  m[3]),
                    float4(m[4],  m[5],  m[6],  m[7]),
                    float4(m[8],  m[9],  m[10], m[11]),
                    float4(m[12], m[13], m[14], m[15]));
}

inline float vfx_world_ndc_to_vp_z(float z_ndc) {
    return kVfxWorldZ0 + kVfxWorldZSpan * z_ndc;
}

inline bool vfx_is_viewmodel_z(float z_buf) {
    return z_buf < kVfxWorldZ0;
}

/* Call ONLY after !vfx_is_viewmodel_z(z_buf). Returns linear view-space depth in [0.12, 520] m. */
inline float vfx_vp_z_to_lin(float z_buf) {
    float zn = saturate((z_buf - kVfxWorldZ0) * (1.0f / kVfxWorldZSpan));
    return (kVfxNearZ * kVfxFarZ) / (kVfxFarZ - zn * (kVfxFarZ - kVfxNearZ));
}

/* ---- Octahedral Normal (snorm16x2) ---- */

inline uint vfx_pack_oct_snorm16(float3 n) {
    float inv_l1 = 1.0f / (fabs(n.x) + fabs(n.y) + fabs(n.z) + 1e-20f);
    float2 p = n.xy * inv_l1;
    if (n.z < 0.0f) {
        p = (1.0f - fabs(p.yx)) * select(float2(-1.0f), float2(1.0f), p >= 0.0f);
    }
    int2 s = int2(round(clamp(p, -1.0f, 1.0f) * 32767.0f));
    return (uint(s.x) & 0xFFFFu) | ((uint(s.y) & 0xFFFFu) << 16u);
}

inline float3 vfx_unpack_oct_snorm16(uint packed) {
    short sx = short(packed & 0xFFFFu);
    short sy = short((packed >> 16u) & 0xFFFFu);
    float2 f = clamp(float2(sx, sy) * (1.0f / 32767.0f), -1.0f, 1.0f);
    float3 n = float3(f.x, f.y, 1.0f - fabs(f.x) - fabs(f.y));
    float  t = max(-n.z, 0.0f);
    n.x += (n.x >= 0.0f) ? -t : t;
    n.y += (n.y >= 0.0f) ? -t : t;
    return normalize(n);
}

/* ---- Quaternions (xyzw, w = scalar) ---- */

inline short4 vfx_pack_quat_snorm16(float4 q) {
    float len = length(q);
    q = (len > 1e-8f) ? (q / len) : float4(0.0f, 0.0f, 0.0f, 1.0f);
    return short4(round(clamp(q, -1.0f, 1.0f) * 32767.0f));
}

inline float4 vfx_unpack_quat_snorm16(short4 s) {
    float4 q = float4(s) * (1.0f / 32767.0f);
    float len = length(q);
    return (len > 1e-8f) ? (q / len) : float4(0.0f, 0.0f, 0.0f, 1.0f);
}

/* Smallest-three 10:10:10:2 unit quaternion packing */
inline uint vfx_pack_quat_1010102(float4 q) {
    float len = length(q);
    q = (len > 1e-8f) ? (q / len) : float4(0.0f, 0.0f, 0.0f, 1.0f);
    float4 aq = fabs(q);
    uint idx = 0u;
    float mv = aq.x;
    if (aq.y > mv) { mv = aq.y; idx = 1u; }
    if (aq.z > mv) { mv = aq.z; idx = 2u; }
    if (aq.w > mv) { idx = 3u; }
    float sgn = (q[idx] < 0.0f) ? -1.0f : 1.0f;
    q *= sgn;
    float3 abc;
    if      (idx == 0u) abc = float3(q.y, q.z, q.w);
    else if (idx == 1u) abc = float3(q.x, q.z, q.w);
    else if (idx == 2u) abc = float3(q.x, q.y, q.w);
    else                abc = float3(q.x, q.y, q.z);
    /* Map [-1/sqrt(2), +1/sqrt(2)] -> [0, 1023] */
    uint3 u = uint3(round(saturate(abc * 0.70710678f + 0.5f) * 1023.0f));
    return (u.x & 0x3FFu) | ((u.y & 0x3FFu) << 10u) | ((u.z & 0x3FFu) << 20u) | (idx << 30u);
}

inline float4 vfx_unpack_quat_1010102(uint p) {
    uint idx = p >> 30u;
    float3 u = float3(float(p & 0x3FFu), float((p >> 10u) & 0x3FFu), float((p >> 20u) & 0x3FFu));
    float3 abc = (u * (1.0f / 1023.0f) - 0.5f) * 1.41421356f;
    float  d   = sqrt(max(0.0f, 1.0f - dot(abc, abc)));
    if      (idx == 0u) return float4(d, abc.x, abc.y, abc.z);
    else if (idx == 1u) return float4(abc.x, d, abc.y, abc.z);
    else if (idx == 2u) return float4(abc.x, abc.y, d, abc.z);
    else                return float4(abc.x, abc.y, abc.z, d);
}

inline float4 vfx_quat_mul(float4 a, float4 b) {
    return float4(a.w * b.xyz + b.w * a.xyz + cross(a.xyz, b.xyz),
                  a.w * b.w - dot(a.xyz, b.xyz));
}

inline float3 vfx_quat_rot(float4 q, float3 v) {
    float3 t = 2.0f * cross(q.xyz, v);
    return v + q.w * t + cross(q.xyz, t);
}

/* ---- Color Packing (RGBA8 & RGB9E5) ---- */

inline uint vfx_pack_rgba8(float4 c) {
    uint4 u = uint4(round(saturate(c) * 255.0f));
    return u.x | (u.y << 8u) | (u.z << 16u) | (u.w << 24u);
}

inline float4 vfx_unpack_rgba8(uint p) {
    return float4(float(p & 0xFFu),
                  float((p >> 8u) & 0xFFu),
                  float((p >> 16u) & 0xFFu),
                  float((p >> 24u) & 0xFFu)) * (1.0f / 255.0f);
}

inline uint vfx_pack_rgb9e5(float3 rgb) {
    const float kMax = 65408.0f; /* (511 / 512) * 2^16 */
    float3 c = clamp(rgb, 0.0f, kMax);
    float max_c = max(c.x, max(c.y, c.z));
    if (max_c < 1e-10f) return 0u;
    int exp_s = max(-16, int(floor(log2(max_c)))) + 1 + 15;
    float denom = exp2(float(exp_s - 15 - 9));
    uint max_m = uint(floor(max_c / denom + 0.5f));
    if (max_m == 512u) {
        denom *= 2.0f;
        exp_s += 1;
    }
    exp_s = clamp(exp_s, 0, 31);
    uint3 m = min(uint3(floor(c / denom + 0.5f)), uint3(511u));
    return m.x | (m.y << 9u) | (m.z << 18u) | (uint(exp_s) << 27u);
}

inline float3 vfx_unpack_rgb9e5(uint p) {
    int   e = int(p >> 27u) - 15 - 9;
    float s = exp2(float(e));
    return float3(float(p & 0x1FFu),
                  float((p >> 9u) & 0x1FFu),
                  float((p >> 18u) & 0x1FFu)) * s;
}

/* ---- Splat16 Packing (pos 22:20:22, vel 10:10:10+2, meta) ---- */

inline uint2 vfx_pack_splat16_pos(float3 p) {
    /* X,Z in [-512, 512] m (1024 m span, 22-bit); Y in [-64, 192] m (256 m span, 20-bit) */
    uint qx = uint(round(saturate((p.x + 512.0f) * (1.0f / 1024.0f)) * 4194303.0f));
    uint qy = uint(round(saturate((p.y +  64.0f) * (1.0f /  256.0f)) * 1048575.0f));
    uint qz = uint(round(saturate((p.z + 512.0f) * (1.0f / 1024.0f)) * 4194303.0f));
    uint lo = (qx & 0x3FFFFFu) | ((qy & 0x3FFu) << 22u);
    uint hi = ((qy >> 10u) & 0x3FFu) | ((qz & 0x3FFFFFu) << 10u);
    return uint2(lo, hi);
}

inline float3 vfx_unpack_splat16_pos(uint2 xy) {
    uint qx = xy.x & 0x3FFFFFu;
    uint qy = (xy.x >> 22u) | ((xy.y & 0x3FFu) << 10u);
    uint qz = xy.y >> 10u;
    return float3(float(qx) * (1024.0f / 4194303.0f) - 512.0f,
                  float(qy) * ( 256.0f / 1048575.0f) -  64.0f,
                  float(qz) * (1024.0f / 4194303.0f) - 512.0f);
}

inline uint vfx_pack_splat16_vel(float3 v) {
    float mv = max(fabs(v.x), max(fabs(v.y), fabs(v.z)));
    uint e = (mv <= 2.0f) ? 0u : ((mv <= 8.0f) ? 1u : ((mv <= 32.0f) ? 2u : 3u));
    float inv_s = 511.0f / kVfxSplatVelScale[e];
    int3 q = int3(round(clamp(v * inv_s, -511.0f, 511.0f)));
    return (uint(q.x) & 0x3FFu)
         | ((uint(q.y) & 0x3FFu) << 10u)
         | ((uint(q.z) & 0x3FFu) << 20u)
         | (e << 30u);
}

inline float3 vfx_unpack_splat16_vel(uint z) {
    /* Sign-extend 10-bit two's complement lanes */
    int qx = (int(z << 22u)) >> 22;
    int qy = (int(z << 12u)) >> 22;
    int qz = (int(z <<  2u)) >> 22;
    uint e = z >> 30u;
    float s = kVfxSplatVelScale[e] * (1.0f / 511.0f);
    return float3(float(qx), float(qy), float(qz)) * s;
}

inline uint vfx_pack_splat16_meta(uint birth_tick, uint life_q, uint kind, uint seed) {
    return (birth_tick & 0xFFFFu)
         | ((life_q & 0xFFu) << 16u)
         | ((kind   & 0x0Fu) << 24u)
         | ((seed   & 0x0Fu) << 28u);
}

/* ---- SIMD32-Coalesced Append (1 atomic per SIMD-group) ---- */

/* Returns allocated slot in [0, cap) when pred is true and space remains, else 0xFFFFFFFFu.
 * `lane` must be [[thread_index_in_simdgroup]]. Note: counter may exceed cap on overflow;
 * callers MUST clamp counter in finalize kernels before indirect draw/dispatch. */
inline uint vfx_simd_append(device atomic_uint* counter, bool pred, uint cap, uint lane) {
    uint mask = uint(simd_vote::vote_t(simd_ballot(pred)));
    if (mask == 0u) return 0xFFFFFFFFu;
    uint count = popcount(mask);
    uint first = ctz(mask);
    uint rank  = simd_prefix_exclusive_sum(pred ? 1u : 0u);
    uint base  = 0u;
    if (lane == first) {
        base = atomic_fetch_add_explicit(counter, count, memory_order_relaxed);
    }
    base = simd_shuffle(base, ushort(first));
    if (!pred) return 0xFFFFFFFFu;
    uint idx = base + rank;
    return (idx < cap) ? idx : 0xFFFFFFFFu;
}

/* ---- Folded-Matrix AgX Tonemap + Mild Punchy Look ---- */

/* Input : linear Rec.709/sRGB HDR radiance (already multiplied by exposure, e.g. ~0.80).
 * Output: linear Rec.709/sRGB in [0, 1] suitable for a BGRA8Unorm_sRGB drawable. */
inline float3 vfx_agx_tonemap(float3 color) {
    /* Column-major sRGB linear -> AgX inset matrix */
    const float3x3 kInset = float3x3(
        float3(0.84247906f, 0.04232804f, 0.04237565f),
        float3(0.07843360f, 0.87846864f, 0.07843360f),
        float3(0.07922375f, 0.07916613f, 0.87914297f)
    );
    /* Column-major AgX -> sRGB outset matrix */
    const float3x3 kOutset = float3x3(
        float3( 1.19687901f, -0.05289675f, -0.05297163f),
        float3(-0.09802088f,  1.15190313f, -0.09804345f),
        float3(-0.09902974f, -0.09896118f,  1.15107368f)
    );
    const float kMinEv = -12.47393f;
    const float kMaxEv =  4.026069f;

    float3 c = kInset * max(color, float3(0.0f));
    c = clamp(log2(max(c, float3(1e-10f))), kMinEv, kMaxEv);
    float3 x = (c - kMinEv) * (1.0f / (kMaxEv - kMinEv));

    /* 6th-order default contrast sigmoid approximation */
    float3 x2 = x * x;
    float3 x4 = x2 * x2;
    c =  15.5f    * x4 * x2
       - 40.14f   * x4 * x
       + 31.96f   * x4
       -  6.868f  * x2 * x
       +  0.4298f * x2
       +  0.1191f * x
       -  0.00232f;

    c = max(kOutset * c, float3(0.0f));

    /* Mild Punchy look (power 1.15, saturation 1.15) */
    const float3 kLumaW = float3(0.2126f, 0.7152f, 0.0722f);
    float luma = dot(c, kLumaW);
    c = pow(c, float3(1.15f));
    c = max(luma + 1.15f * (c - luma), float3(0.0f));

    /* Decode AgX 2.2 display encoding back to linear for _sRGB render target */
    return saturate(pow(c, float3(2.2f)));
}

/*
 * ============================================================================
 * 6. Expected `vfx_fields.h` Inline Function Signatures (Contract for M3/M4)
 * ============================================================================
 * `bow/shaders/vfx_fields.h` MUST `#include "vfx_common.h"` and provide these
 * exact `inline` functions (so vfx_sim.metal and vfx_splat.metal compile
 * against it with zero signature mismatches):
 *
 *   // Unified wind (global wind * scrolling 2D gust + 2-tap uphill floor look-ahead)
 *   inline float3 vfx_eval_wind(float3 pos, float3 wind, float gust, float time,
 *                               texture2d<float> height_tex, sampler lin_clamp);
 *
 *   // 1-tap and 2-tap rotation-covariant 64^3 curl_3d sampling (returns xyz=curl, w=fbm)
 *   inline float4 vfx_sample_curl(float3 pos, float freq, float time,
 *                                 texture3d<half> curl_tex, sampler lin_repeat);
 *   inline float3 vfx_sample_curl_2tap(float3 pos, float freq, float time,
 *                                      texture3d<half> curl_tex, sampler lin_repeat);
 *
 *   // Force-field accumulator (threadgroup-cached or device slice of VfxForceField)
 *   inline float3 vfx_eval_forces_tg(float3 pos, float3 vel, uint pool_bit,
 *                                    threadgroup const VfxForceField* forces, uint count);
 *   inline float3 vfx_eval_forces_dev(float3 pos, float3 vel, uint pool_bit,
 *                                     device const VfxForceField* forces, uint count);
 *
 *   // Analytic carrier fields (SYNTHESIS.md §6 & §7)
 *   inline float3 vfx_field_hopf(float3 p_local, float t);
 *   inline float3 vfx_field_torus_vortex(float3 p_local, float R, float r, float swirl, float poloidal);
 *   inline float3 vfx_field_dipole(float3 p_local, float3 moment);
 *   inline float3 vfx_field_accretion_jet(float3 p_local, float omega0, float jet_v);
 *   inline float3 vfx_sdf_guided_flow(float3 vel, float d, float3 n, float hug, float swirl, float peel);
 *
 *   // Analytic SDFs (PROP_ARCH at (0,5.05,-48), R_gate=6.6; Orrery core + outer ring)
 *   inline float  vfx_sd_bow_arch(float3 p);
 *   inline float  vfx_sd_orrery(float3 p, float3 center, float core_scale, float theta0);
 *
 *   // Terrain heightfield helpers ([-220, 220] m -> [0, 1] UV)
 *   inline float2 vfx_height_uv(float2 xz);
 *   inline float  vfx_sample_height(float2 xz, texture2d<float> height_tex, sampler lin_clamp);
 *   inline float3 vfx_sample_height_normal(float2 xz, texture2d<float> height_tex, sampler lin_clamp);
 *
 *   // 4-layer cheapest-first collision helpers (return true on hit; update pos/vel in-place)
 *   inline bool vfx_collide_terrain(thread float3& pos, thread float3& vel, float radius,
 *                                   float restitution, float friction,
 *                                   texture2d<float> height_tex, sampler lin_clamp,
 *                                   thread float3& out_n, thread bool& out_sleep);
 *
 *   inline bool vfx_collide_water(float prev_y, float3 pos, float water_y, float terrain_h,
 *                                 float impulse, device atomic_uint* ripple_imp,
 *                                 thread float& out_t_hit);
 *
 *   inline bool vfx_collide_sdfs(thread float3& pos, thread float3& vel, float radius,
 *                                float restitution, float3 orrery_c, float core_scale,
 *                                float theta0, thread float3& out_n);
 *
 *   inline bool vfx_collide_ssdc(thread float3& pos, thread float3& vel, float radius,
 *                                float dt, float restitution, constant VfxFrameGpu& frame,
 *                                texture2d<float> half_ssdc_z, sampler pt_clamp,
 *                                thread float3& out_n);
 *
 *   // Pond ripple UV helper ([-32,10] x [-28,14] m); returns false if outside pond.
 *   inline bool vfx_pond_uv(float2 xz, thread float2& out_uv);
 *
 *   // Binary search over INCLUSIVE prefix sum array `prefix[0..count-1]`.
 *   // Returns smallest i in [0, count) such that gid < prefix[i], or count if out of range.
 *   inline uint vfx_bsearch_prefix(device const uint* prefix, uint count, uint gid);
 */

#endif /* BOW_VFX_COMMON_H */