#ifndef BOW_HORDE_ABI_H
#define BOW_HORDE_ABI_H

/*
 * bow v3 — Frozen Scene Graph, ECS & Massive-Horde Shared ABI (C23 + MSL 3.2)
 *
 * Contract rules (NON-NEGOTIABLE):
 *   1. Compiles cleanly with zero warnings under BOTH:
 *        clang -std=c23 -Wall -Wextra -Werror -fsyntax-only
 *        xcrun -sdk macosx metal -std=metal3.2 -Wall -Wextra -Werror -fsyntax-only
 *   2. ZERO 3-lane vectors (no float3, no simd<f32,3>, no float[3]) in any struct.
 *   3. Every struct has align == 4 (zero implicit padding holes) and matches
 *      Blood 0.0.21 `@repr(C, nopad) @derive(Copy)` byte-for-byte.
 *   4. Apple7 (M1 Pro): NO 64-bit atomics, NO Onesweep/decoupled lookback,
 *      NO MTLAccelerationStructure. All atomics are 32-bit relaxed.
 *   5. Lives in bow/bow_mac/mac/ (Blood 0.0.21 Link rejects `..` and symlinks).
 *      Metal shaders compile with `-I bow_mac/mac -I shaders` and include it directly.
 */

#ifdef __METAL_VERSION__
#include <metal_stdlib>
typedef uint32_t           h_u32;
typedef int32_t            h_i32;
typedef uint16_t           h_u16;
typedef uint8_t            h_u8;
typedef metal::atomic_uint h_atomic_u32;
#define HORDE_SA(cond, msg)   static_assert((cond), msg)
#define HORDE_ALIGNOF(T)      alignof(T)
#define HORDE_OFFSETOF(T, m)  __builtin_offsetof(T, m)
#else
#include <stddef.h>
#include <stdint.h>
typedef uint32_t h_u32;
typedef int32_t  h_i32;
typedef uint16_t h_u16;
typedef uint8_t  h_u8;
typedef uint32_t h_atomic_u32;
#ifdef __cplusplus
#define HORDE_SA(cond, msg)   static_assert((cond), msg)
#define HORDE_ALIGNOF(T)      alignof(T)
#elif defined(__STDC_VERSION__) && __STDC_VERSION__ >= 202311L
#define HORDE_SA(cond, msg)   static_assert((cond), msg)
#define HORDE_ALIGNOF(T)      alignof(T)
#else
#define HORDE_SA(cond, msg)   _Static_assert((cond), msg)
#define HORDE_ALIGNOF(T)      _Alignof(T)
#endif
#define HORDE_OFFSETOF(T, m)  offsetof(T, m)
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

/* -------------------------------------------------------------------------- */
/* Core Version & Capacity Constants                                          */
/* -------------------------------------------------------------------------- */

#define HORDE_ABI_VERSION          3u
#define HORDE_SLOT_NIL             0xFFFFFFFFu
#define HORDE_TEMP_BIT             0x80000000u /* frame-local TempId: bit31 | (lane<<24) | seq */
#define HORDE_GEN_RETIRED          0xFFFFFFFFu /* slot permanently retired once gen reaches this */

#define HORDE_MAX_CAP              131072u     /* 2^17 default pre-allocated capacity */
#define HORDE_STRETCH_CAP          262144u     /* 2^18 stretch capacity */

#define HORDE_ARCH_COUNT           8u
#define HORDE_ARCH_SKITTERER       0u          /* Ash Wolf (Rift): ground swarm dart */
#define HORDE_ARCH_STALKER         1u          /* Hollow Wendigo (Rift): tall stalker */
#define HORDE_ARCH_MANTA           2u          /* Gale Wyvern (Rift): flying, meteor crash */
#define HORDE_ARCH_BEARER          3u          /* Blight Beetle (Rift): grounded volatile */
#define HORDE_ARCH_COLOSSUS        4u          /* Elder Behemoth (Rift): armored titan */
#define HORDE_ARCH_DAWN_SENTINEL   5u          /* Dawn Sentinel (ALLY): melee guardian */
#define HORDE_ARCH_DAWN_STAG       6u          /* Dawn Stag (ALLY): swift radiant charger */
#define HORDE_ARCH_RIFT_ARCHON     7u          /* Rift Archon (Rift): hovering/flying caster */

#ifdef __METAL_VERSION__
inline bool horde_is_ally(h_u32 arch) {
    return (arch == HORDE_ARCH_DAWN_SENTINEL || arch == HORDE_ARCH_DAWN_STAG);
}
#elif defined(__clang__) || defined(__GNUC__)
static inline __attribute__((unused)) int horde_is_ally(h_u32 arch) {
    return (arch == HORDE_ARCH_DAWN_SENTINEL || arch == HORDE_ARCH_DAWN_STAG) ? 1 : 0;
}
#else
static inline int horde_is_ally(h_u32 arch) {
    return (arch == HORDE_ARCH_DAWN_SENTINEL || arch == HORDE_ARCH_DAWN_STAG) ? 1 : 0;
}
#endif

#define HORDE_PARTS_PER_ARCH       8u          /* 8 * 16 B = 128 B = 1 cache line / arch */
#define HORDE_TOTAL_PIVOTS         64u         /* HORDE_ARCH_COUNT * HORDE_PARTS_PER_ARCH */

#define HORDE_LOD_COUNT            4u          /* mesh/impostor LOD0..3 (+ LOD4 compute-splat) */
#define HORDE_SHADOW_LOD_COUNT     3u          /* S-LOD0..2 */

#define HORDE_MAX_DELTAS           4096u
#define HORDE_MAX_ARROW_SEGS       128u
#define HORDE_MAX_BLASTS           32u
#define HORDE_BLAST_DRAIN_CAP      16u         /* max GPU-queued chain blasts drained/frame */
#define HORDE_MAX_VORTICES         4u          /* 4 * 32 B = 128 B = 1 cache line */
#define HORDE_MAX_HIT_EVENTS       512u        /* 512 * 32 B = 16 KiB / ring slot */
#define HORDE_MAX_ATTACHMENTS      128u
#define HORDE_MAX_ATTACH_PER_HOST  16u
#define HORDE_MAX_DEPTH            8u          /* T3 scene-graph max depth (levels 0..7) */
#define HORDE_RING_COUNT           3u          /* triple-buffered Shared UMA ring */
#define HORDE_QUARANTINE_MIN_FREE  1024u       /* min ready FIFO slots before reuse */
#define HORDE_MAX_DYING_VIS        512u        /* visible dissolving enemies; overflow pops */
#define HORDE_MAX_CHAIN_GEN        8u          /* R = R0 * 0.94^gen, capped at gen 8 */
#define HORDE_MAX_SQUADS           64u
#define HORDE_MAX_PIERCE_HITS      16u         /* per-arrow sorted hit buffer in TG memory */

#define HORDE_FLOW_DIM             256u        /* 256x256 RG8Snorm, 1.0 m/texel, [-128, 128] */
#define HORDE_SDF_DIM              512u        /* 512x512 RGBA16F {h, sdf, gx, gz}, 0.5 m/texel */
#define HORDE_AO_DIM               512u        /* 512x512 R8Unorm ground contact AO, 0.5 m/texel */
#define HORDE_HIZ_W                512u        /* optional 1-frame-old R32Float Hi-Z */
#define HORDE_HIZ_H                256u

#define HORDE_IMPOSTOR_GRID        8u          /* 8x8 hemi-octahedral views per archetype */
#define HORDE_IMPOSTOR_TILE        32u         /* 32x32 texels per view */
#define HORDE_IMPOSTOR_ATLAS_DIM   256u        /* 8 * 32 = 256x256 per 2DArray slice */

/* World, depth & Helion Orrery constants (matches unified bow v3 contract) */
#define HORDE_WORLD_HALF           128.0f      /* [-128, +128] m in X and Z */
#define HORDE_WORLD_SIZE           256.0f
#define HORDE_NEAR_Z               0.12f
#define HORDE_FAR_Z                520.0f
#define HORDE_VIEWMODEL_Z_MAX      0.04f       /* world z_win = 0.04 + 0.96 * z_ndc */
#define HORDE_SHADOW_HALF_DEFAULT  74.0f
#define HORDE_EPS_CRIT             0.35f       /* promote head hit if t_head <= t_body + 0.35m */
#define HORDE_ARROW_BODY_PAD       0.10f
#define HORDE_ARROW_HEAD_PAD       0.14f
#define HORDE_PBD_DIST             65.0f       /* <65m Jacobi PBD, >=65m density gradient */
#define HORDE_PBD_K_MAX            16u
#define HORDE_HDR_ALPHA_ALLY       (-0.5f)     /* _hdrTex.a signed mask for Dawn ally */
#define HORDE_HDR_ALPHA_BODY       (-0.7f)     /* _hdrTex.a signed mask for enemy body */
#define HORDE_HDR_ALPHA_WEAKPOINT  (-1.0f)     /* _hdrTex.a signed mask for weakpoint */

#define HORDE_ORRERY_CX            0.0f
#define HORDE_ORRERY_CY            28.5f
#define HORDE_ORRERY_CZ            (-48.0f)
#define HORDE_ORRERY_R_CORE        2.6f
#define HORDE_ORRERY_R_EH          1.55f
#define HORDE_ORRERY_R_RING        6.5f
#define HORDE_ORRERY_R_MAG         4.5f

/* -------------------------------------------------------------------------- */
/* 4-Tier Hierarchical Grid (HGrid) Constants                                 */
/* -------------------------------------------------------------------------- */

#define HGRID_TIER_L0              0u          /* ground 2.5D, r <= 0.5 m */
#define HGRID_TIER_L1              1u          /* ground 2.5D, 0.5 < r <= 1.0 m */
#define HGRID_TIER_L2              2u          /* ground 2.5D, 1.0 < r <= 4.0 m */
#define HGRID_TIER_AIR             3u          /* flying 3D, y in [0, 64] m */
#define HGRID_TIER_COUNT           4u

#define HGRID_L0_DIM               256u        /* h = 1 m, [-128, 128] m */
#define HGRID_L0_CELLS             65536u
#define HGRID_L0_H                 1.0f

#define HGRID_L1_DIM               128u        /* h = 2 m, [-128, 128] m */
#define HGRID_L1_CELLS             16384u
#define HGRID_L1_H                 2.0f

#define HGRID_L2_DIM               32u         /* h = 8 m, [-128, 128] m */
#define HGRID_L2_CELLS             1024u
#define HGRID_L2_H                 8.0f

#define HGRID_AIR_X                64u         /* h = 4 m, x/z in [-128, 128], y in [0, 64] */
#define HGRID_AIR_Y                16u
#define HGRID_AIR_Z                64u
#define HGRID_AIR_CELLS            65536u
#define HGRID_AIR_H                4.0f
#define HGRID_AIR_Y_MIN            0.0f
#define HGRID_AIR_Y_MAX            64.0f

#define HGRID_L0_OFF               0u
#define HGRID_L1_OFF               65536u
#define HGRID_L2_OFF               81920u
#define HGRID_AIR_OFF              82944u
#define HGRID_TOTAL_CELLS          148480u     /* 65536 + 16384 + 1024 + 65536 */

#define HGRID_MACRO_DIM            32u         /* 8 m 2.5D macro-cells for long-ray DDA */
#define HGRID_MACRO_CELLS          1024u
#define HGRID_MACRO_H              8.0f

/* 2-level RTS prefix-sum geometry: 145 * 1024 == 148480 exact (no remainder). */
#define HGRID_SCAN_TG_SIZE         256u
#define HGRID_SCAN_ITEMS_PER_THR   4u
#define HGRID_SCAN_BLOCK_ELEMS     1024u
#define HGRID_SCAN_BLOCKS          145u

/* -------------------------------------------------------------------------- */
/* Enums & Bitfields (unsigned 32-bit for C23 / MSL 3.2 parity)               */
/* -------------------------------------------------------------------------- */

enum {
    ARROW_KIND_PIERCE = 0u,
    ARROW_KIND_SOLAR  = 1u,
    ARROW_KIND_VORTEX = 2u,
    ARROW_KIND_VOLLEY = 3u,
    ARROW_KIND_COUNT  = 6u
};
/* Macros (matching game_abi.h) so both headers compose cleanly in any order. */
#ifndef ARROW_KIND_STORM
#define ARROW_KIND_STORM 4u
#endif
#ifndef ARROW_KIND_RIME
#define ARROW_KIND_RIME  5u
#endif

/*
 * HordeDeltaCmd.op payload conventions:
 *   SPAWN     (1): slot, gen, arg = arch:3 | squad:6 | state:4 | scale_q8:8 | seed:11;
 *                  px,py,pz = world pos (py < -999 => snap to terrain), pw = yaw (rad).
 *   KILL      (2): slot, gen (0=any), arg = cause:4 | emit_vfx:1;
 *                  px,py,pz = impulse dir*speed, pw = energy.
 *   DMG       (3): slot, gen (0=any), arg = damage_u16 | (cause:4<<16) | (crit:1<<20);
 *                  px,py,pz = knockback impulse, pw = 0.
 *   IMPULSE   (4): slot, gen (0=any), arg = set_airborne:1;
 *                  px,py,pz = delta velocity (m/s), pw = stagger_ticks.
 *   META      (5): slot, gen (0=any), arg = state:4 | squad:6 | part_mask:8 | mask_bits:14;
 *                  px = goal_yaw, py = speed_scale, pz = 0, pw = 0.
 *   TELEPORT  (6): slot, gen (0=any), arg = zero_vel:1;
 *                  px,py,pz = new world pos, pw = new yaw (rad).
 *   CLEAR_ALL (7): clears all slots [0, active_cap) silently (no DeathEvent spam).
 *   BULK_SEED (8): arg = count, slot = start_slot, gen = base_gen,
 *                  px = inner_r, py = outer_r, pz = center_x, pw = center_z.
 */
enum {
    DELTA_OP_NOP       = 0u,
    DELTA_OP_SPAWN     = 1u,
    DELTA_OP_KILL      = 2u,
    DELTA_OP_DMG       = 3u,
    DELTA_OP_IMPULSE   = 4u,
    DELTA_OP_META      = 5u,
    DELTA_OP_TELEPORT  = 6u,
    DELTA_OP_CLEAR_ALL = 7u,
    DELTA_OP_BULK_SEED = 8u
};

/* 16-state branchless LUT FSM (fits in 4 bits). */
enum {
    AI_STATE_IDLE        = 0u,
    AI_STATE_SPAWN_DROP  = 1u,
    AI_STATE_MARCH       = 2u,
    AI_STATE_CHASE       = 3u,
    AI_STATE_ORBIT       = 4u,
    AI_STATE_TELEGRAPH   = 5u,
    AI_STATE_ATTACK      = 6u,
    AI_STATE_LUNGE       = 7u,
    AI_STATE_RECOVER     = 8u,
    AI_STATE_STAGGER     = 9u,
    AI_STATE_AIRBORNE    = 10u,
    AI_STATE_VORTEX_PULL = 11u,
    AI_STATE_FUSE        = 12u, /* volatile swell (8..17 ticks @ 120 Hz) before blast */
    AI_STATE_CRASH       = 13u, /* Rift Manta diving as 5 m AoE meteor */
    AI_STATE_DYING       = 14u, /* ember dissolve */
    AI_STATE_DEAD        = 15u,
    AI_STATE_COUNT       = 16u
};

/* Bitmask in HordeCombatReadback.hit_flags (same-frame reticle + F-2 audio). */
enum {
    HIT_FLAG_BODY           = 1u << 0,
    HIT_FLAG_CRIT           = 1u << 1,
    HIT_FLAG_KILL           = 1u << 2,
    HIT_FLAG_HEAD_KILL      = 1u << 3,
    HIT_FLAG_PIERCE         = 1u << 4,
    HIT_FLAG_SKEWER         = 1u << 5,  /* >= 6 kills on a single arrow */
    HIT_FLAG_BLAST          = 1u << 6,
    HIT_FLAG_CHAIN          = 1u << 7,
    HIT_FLAG_VORTEX_DET     = 1u << 8,
    HIT_FLAG_SOLAR_COLLAPSE = 1u << 9,
    HIT_FLAG_ARMOR_RICOCHET = 1u << 10,
    HIT_FLAG_PART_BREAK     = 1u << 11,
    HIT_FLAG_OVERFLOW       = 1u << 12  /* hit event buffer exceeded 512 */
};

/* 4-bit death cause in BowDeathEvent.meta bits [8..11]. */
enum {
    DEATH_CAUSE_NONE   = 0u,
    DEATH_CAUSE_ARROW  = 1u,
    DEATH_CAUSE_CRIT   = 2u,
    DEATH_CAUSE_PIERCE = 3u,
    DEATH_CAUSE_SOLAR  = 4u,
    DEATH_CAUSE_VORTEX = 5u,
    DEATH_CAUSE_CHAIN  = 6u,
    DEATH_CAUSE_CRASH  = 7u,
    DEATH_CAUSE_ORRERY = 8u,
    DEATH_CAUSE_VOLLEY = 9u,
    DEATH_CAUSE_CPU    = 10u,
    DEATH_CAUSE_CLEAR  = 11u
};

/* CVD-safe 2-accent golden-hour enemy material IDs (EnemyVert.meta.y). */
enum {
    ENEMY_MAT_OBSIDIAN  = 0u, /* (0.018, 0.020, 0.032), rough 0.28, dual Fresnel rim */
    ENEMY_MAT_BASALT    = 1u, /* (0.045, 0.048, 0.068), armor (0.25x dmg, ricochet) */
    ENEMY_MAT_EMBER     = 2u, /* (1.35,  0.32,  0.06),  tell x2.8 */
    ENEMY_MAT_CYAN_CORE = 3u, /* (0.30,  3.60,  5.40),  weakpoint, fog * 0.35 */
    ENEMY_MAT_COUNT     = 4u
};

/* HordeSlotLoc.flags */
enum {
    HORDE_SLOT_ALIVE    = 1u << 0,
    HORDE_SLOT_PARENT   = 1u << 1,
    HORDE_SLOT_CHILD    = 1u << 2,
    HORDE_SLOT_ATTACHED = 1u << 3,
    HORDE_SLOT_DIRTY    = 1u << 4
};

/* HordeAttachment.policy */
enum {
    HORDE_ATTACH_CASCADE  = 0u,
    HORDE_ATTACH_DROP     = 1u,
    HORDE_ATTACH_TRANSFER = 2u
};

/* HordeVortexSlot.flags */
enum {
    HORDE_VORTEX_ACTIVE      = 1u << 0,
    HORDE_VORTEX_DETONATE    = 1u << 1,
    HORDE_VORTEX_SOLAR_BOOST = 1u << 2
};

/* HordeBatchHeader.flags */
enum {
    HORDE_BATCH_CLEAR_ALL    = 1u << 0,
    HORDE_BATCH_BULK_SEED    = 1u << 1,
    HORDE_BATCH_PAUSE_SIM    = 1u << 2,
    HORDE_BATCH_FREEZE_AI    = 1u << 3,
    HORDE_BATCH_SPAWN_ALLIES = 1u << 4, /* seed Dawn allies [rift, rift+bulk_ally_count) */
    HORDE_BATCH_RUN_DIGEST   = 1u << 5
};

/* HordeFrameGpu.flags */
enum {
    HORDE_FRAME_HIZ_VALID     = 1u << 0,
    HORDE_FRAME_CAM_FLICK     = 1u << 1, /* >8 deg/frame: bypass Hi-Z */
    HORDE_FRAME_ENABLE_LOD4   = 1u << 2,
    HORDE_FRAME_ENABLE_AO     = 1u << 3,
    HORDE_FRAME_ENABLE_SHADOW = 1u << 4,
    HORDE_FRAME_DEBUG_LOD     = 1u << 5,
    HORDE_FRAME_GOD_MODE      = 1u << 6  /* suppress Rift melee damage to player */
};

/* EnemyVis16.rot_scale top 2 flag bits */
enum {
    HORDE_VIS_FLYING = 1u << 0,
    HORDE_VIS_DYING  = 1u << 1
};

/* EnemyVis16.fx_mask hit_kind (2 bits) */
enum {
    HORDE_HIT_KIND_NONE  = 0u,
    HORDE_HIT_KIND_BODY  = 1u,
    HORDE_HIT_KIND_CRIT  = 2u,
    HORDE_HIT_KIND_BLAST = 3u
};

/* Bit-packing macros (exact shared convention across Blood, C, and MSL). */
#define BOW_DEATH_META_PACK(arch, cause, gen, weight_q) \
    ((((h_u32)(arch)     & 0xFFu))        | \
     (((h_u32)(cause)    & 0x0Fu) <<  8u) | \
     (((h_u32)(gen)      & 0x0Fu) << 12u) | \
     (((h_u32)(weight_q) & 0xFFFFu) << 16u))

#define HORDE_ARROW_FP_PACK(kind, pierce_left, perfect, gen) \
    ((((h_u32)(kind)        & 0x0Fu))        | \
     (((h_u32)(pierce_left) & 0xFFu) <<  4u) | \
     (((h_u32)(perfect)     & 0x01u) << 12u) | \
     (((h_u32)(gen)         & 0xFFu) << 13u))
#define HORDE_ARROW_FP_KIND(fp)    ((fp) & 0x0Fu)
#define HORDE_ARROW_FP_PIERCE(fp)  (((fp) >> 4u) & 0xFFu)
#define HORDE_ARROW_FP_PERFECT(fp) (((fp) >> 12u) & 0x01u)
#define HORDE_ARROW_FP_GEN(fp)     (((fp) >> 13u) & 0xFFu)

#define HORDE_BLAST_KG_PACK(kind, gen, dmg_u16) \
    ((((h_u32)(kind)    & 0x0Fu))        | \
     (((h_u32)(gen)     & 0x0Fu) <<  4u) | \
     (((h_u32)(dmg_u16) & 0xFFFFu) << 16u))
#define HORDE_BLAST_KG_KIND(kg) ((kg) & 0x0Fu)
#define HORDE_BLAST_KG_GEN(kg)  (((kg) >> 4u) & 0x0Fu)
#define HORDE_BLAST_KG_DMG(kg)  (((kg) >> 16u) & 0xFFFFu)

#define HORDE_HIT_META_PACK(crit, kill, aoe, part, arch, dmg_u16) \
    ((((h_u32)(crit)    & 0x01u))        | \
     (((h_u32)(kill)    & 0x01u) <<  1u) | \
     (((h_u32)(aoe)     & 0x01u) <<  2u) | \
     (((h_u32)(part)    & 0x07u) <<  3u) | \
     (((h_u32)(arch)    & 0x07u) <<  6u) | \
     (((h_u32)(dmg_u16) & 0xFFFFu) << 16u))

/* Magnetism key: (score_u14 << 18) | (slot & 0x3FFFFu); 0xFFFFFFFFu = none. */
#define HORDE_MAGNET_KEY_NONE 0xFFFFFFFFu
#define HORDE_MAGNET_KEY_PACK(score_u14, slot) \
    ((((h_u32)(score_u14) & 0x3FFFu) << 18u) | ((h_u32)(slot) & 0x3FFFFu))
#define HORDE_MAGNET_KEY_SLOT(k)  ((k) & 0x3FFFFu)
#define HORDE_MAGNET_KEY_SCORE(k) (((k) >> 18u) & 0x3FFFu)

/* -------------------------------------------------------------------------- */
/* Shared DeathEvent (exact byte match with vfx_abi.h)                        */
/* -------------------------------------------------------------------------- */

#ifndef BOW_DEATH_EVENT_DEFINED
#define BOW_DEATH_EVENT_DEFINED
typedef struct BowDeathEvent { /* 32 B, align 4 */
    float px, py, pz, radius;           /*  0..15 */
    uint32_t imp_xy_f16, imp_z_e_f16;   /* 16..23: packed half2(ix,iy), half2(iz, energy) */
    uint32_t meta, seed;                /* 24..31: arch:8 | cause:4 | gen:4 | weight_q:16 */
} BowDeathEvent;
#define BOW_MAX_DEATH_EVENTS 4096u
#endif

/* -------------------------------------------------------------------------- */
/* Shared C / Blood / MSL Structs (SYNTHESIS.md §3.1, zero 3-lane vectors)    */
/* -------------------------------------------------------------------------- */

typedef struct HordeEntityId { /* 8 B, align 4 (gen == 0 is NIL) */
    uint32_t index; /* 0 */
    uint32_t gen;   /* 4 */
} HordeEntityId;

typedef struct HordeSlotLoc { /* 8 B, align 4 (16 / 128 B line) */
    uint32_t row;   /* 0 */
    uint16_t arch;  /* 4 */
    uint8_t  tier;  /* 6: 0=T0, 1=T1, 2=T2, 3=T3 */
    uint8_t  flags; /* 7: HORDE_SLOT_* */
} HordeSlotLoc;

typedef struct HordeTrs32 { /* 32 B, align 4 (4 / 128 B line) */
    float px, py, pz, scale; /*  0..15 */
    float qx, qy, qz, qw;    /* 16..31: unit quaternion (x,y,z,w) */
} HordeTrs32;

typedef struct HordeHierNode { /* 16 B, align 4 (8 / 128 B line) */
    uint32_t slot;            /*  0 */
    uint32_t parent_slot;     /*  4 */
    uint32_t seen_parent_gen; /*  8 */
    uint32_t flags;           /* 12: b0=dirty, b1..3=socket */
} HordeHierNode;

typedef struct HordeAttachment { /* 48 B, align 4 (rigid 1-hop stuck arrow) */
    float         qx, qy, qz, qw;       /*  0..15: local unit quat */
    float         lx, ly, lz, wobble_t; /* 16..31: local pos + wobble sec (0..0.6) */
    HordeEntityId host;                 /* 32..39: host slot + gen */
    uint32_t      next_on_host;         /* 40..43: HORDE_SLOT_NIL = end */
    uint16_t      part_id;              /* 44..45: 0..7 */
    uint8_t       policy;               /* 46: HORDE_ATTACH_* */
    uint8_t       flags;                /* 47: b0=active */
} HordeAttachment;

typedef struct HordeBvh4Node { /* 128 B, align 4 (exact 1 M1 Pro cache line) */
    float    min_x[4]; /*   0..15 */
    float    min_y[4]; /*  16..31 */
    float    min_z[4]; /*  32..47 */
    float    max_x[4]; /*  48..63 */
    float    max_y[4]; /*  64..79 */
    float    max_z[4]; /*  80..95 */
    uint32_t child[4]; /*  96..111: bit31=leaf, bits0..30=node or first prim */
    uint32_t meta[4];  /* 112..127: lo8=count, next8=layer, hi16=flags */
} HordeBvh4Node;

typedef struct HordeDeltaCmd { /* 32 B, align 4 (CPU -> GPU Shared ring) */
    uint32_t op, slot, gen, arg; /*  0..15 */
    float    px, py, pz, pw;     /* 16..31 */
} HordeDeltaCmd;

typedef struct HordeArrowSeg { /* 64 B, align 4 (clamped to t_world on CPU) */
    float    px, py, pz, r_body_pad; /*  0..15: prev pos + body pad (0.10 m) */
    float    dx, dy, dz, aoe_radius; /* 16..31: (next - prev)*t_world + blast R */
    uint32_t arrow_id;               /* 32..35 */
    uint32_t flags_pierce;           /* 36..39: kind:4|pierce_left:8|perfect:1|gen:8 */
    int32_t  damage;                 /* 40..43: base dmg (crit 2..4x) */
    float    knockback;              /* 44..47: impulse (m/s) */
    uint32_t recent_hits[4];         /* 48..63: cross-tick pierce dedup (HORDE_SLOT_NIL) */
} HordeArrowSeg;

typedef struct HordeBlastSlot { /* 32 B, align 4 (4 / 128 B line) */
    float    x, y, z, radius; /*  0..15: lethal R (knockback = 1.6 * R) */
    float    impulse;         /* 16..19: radial knockback speed (m/s) */
    uint32_t kind_gen;        /* 20..23: kind:4 | gen:4 | pad:8 | dmg:16 (0 => 200) */
    uint32_t sparks;          /* 24..27: VFX spark hint */
    uint32_t src_arrow;       /* 28..31: originating arrow_id or HORDE_SLOT_NIL */
} HordeBlastSlot;

typedef struct HordeVortexSlot { /* 32 B, align 4 (4 * 32 = 128 B) */
    float    x, y, z, radius; /*  0..15: pull R (default 20 m) */
    float    age;             /* 16..19: seconds elapsed */
    float    duration;        /* 20..23: total lifetime (default 1.35 s) */
    float    pull_k;          /* 24..27: inward acceleration scale */
    uint32_t flags;           /* 28..31: HORDE_VORTEX_* */
} HordeVortexSlot;

typedef struct HordeHitEvent { /* 32 B, align 4 (GPU -> CPU Shared ring) */
    float    hx, hy, hz, t; /*  0..15: world hit pos + segment t in [0, 1] */
    uint32_t entity_id;     /* 16..19: enemy slot */
    uint32_t entity_gen;    /* 20..23: enemy generation */
    uint32_t arrow_id;      /* 24..27: arrow_id (HORDE_SLOT_NIL for AoE/chain) */
    uint32_t meta;          /* 28..31: crit:1|kill:1|aoe:1|part:3|arch:3|pad:7|dmg:16 */
} HordeHitEvent;

typedef struct HordeAiCore { /* 16 B, align 4 (u32-only for MSL parity) */
    uint32_t bits;   /*  0: state:4|lod:2|kind:3|hit_oct:3|slot_id:6|squad_id:6|flags:8 */
    uint32_t timers; /*  4: state_ticks:16 | cd_ticks:16 (120 Hz) */
    uint32_t vitals; /*  8: hp:16 | poise:8 | seed:8 */
    uint32_t intent; /* 12: goal_yaw_u16 | speed_u8 (0.1 m/s) | anim_param_u8 */
} HordeAiCore;

typedef struct HordeArchSpec { /* 64 B, align 4 (16 x 4 B scalars) */
    float    radius;       /*  0: horizontal bounding/capsule radius (m) */
    float    height;       /*  4: total vertical height (m) */
    float    head_y;       /*  8: rest-pose weakpoint center Y above root (m) */
    float    head_r;       /* 12: weakpoint sphere radius (m) */
    float    speed_min;    /* 16: cruise min speed (m/s) */
    float    speed_max;    /* 20: cruise max speed (m/s) */
    int32_t  hp;           /* 24: base HP (full-draw pierce = 100) */
    float    crit_mult;    /* 28: weakpoint damage multiplier (2..4x) */
    float    mass_inv;     /* 32: inverse mass for PBD & knockback */
    float    blast_r;      /* 36: death/crash explosion radius (0 = none) */
    uint32_t is_flying;    /* 40: 0 = ground/hover, 1 = 3D air */
    uint32_t hgrid_tier;   /* 44: HGRID_TIER_L0..AIR */
    uint32_t score_val;    /* 48: base kill score */
    float    hover_y;      /* 52: target altitude above terrain (0 = grounded) */
    float    armor_mult;   /* 56: body/armor damage multiplier (1.0 or 0.25) */
    uint32_t head_part_id; /* 60: bits 0..7 = part index 0..7 (default 1); bits 16..31 = signed int16 head_z (mm) */
} HordeArchSpec;

#define HORDE_HEAD_PART_MASK  0xFFu
#define HORDE_HEAD_Z_SHIFT    16u
#define HORDE_HEAD_Z_SCALE    1000.0f

#ifdef __METAL_VERSION__
#define HORDE_ABI_INLINE inline
#else
#define HORDE_ABI_INLINE static inline __attribute__((unused))
#endif

HORDE_ABI_INLINE h_u32 horde_arch_head_part(h_u32 head_part_id) {
    return head_part_id & HORDE_HEAD_PART_MASK;
}
HORDE_ABI_INLINE float horde_arch_head_z(h_u32 head_part_id) {
    int16_t mm = (int16_t)(h_u16)(head_part_id >> HORDE_HEAD_Z_SHIFT);
    return (float)mm * (1.0f / HORDE_HEAD_Z_SCALE);
}
HORDE_ABI_INLINE h_u32 horde_arch_pack_head(h_u32 part_id, float head_z) {
    float c = (head_z < -32.0f) ? -32.0f : ((head_z > 32.0f) ? 32.0f : head_z);
    h_i32 mm = (h_i32)(c * HORDE_HEAD_Z_SCALE + (c >= 0.0f ? 0.5f : -0.5f));
    return (part_id & HORDE_HEAD_PART_MASK) | (((h_u32)(h_u16)(int16_t)mm) << HORDE_HEAD_Z_SHIFT);
}

typedef struct HordeCombatReadback { /* 64 B, align 4 (Shared RING=3, read at F-2) */
    h_atomic_u32 kills_total;       /*  0 */
    h_atomic_u32 kills_head;        /*  4 */
    h_atomic_u32 kills_pierce;      /*  8 */
    h_atomic_u32 kills_blast;       /* 12 */
    h_atomic_u32 kills_vortex;      /* 16 */
    h_atomic_u32 kills_chain;       /* 20 */
    h_atomic_u32 max_skewer;        /* 24 */
    h_atomic_u32 max_chain_gen;     /* 28 */
    h_atomic_u32 alive_count;       /* 32 */
    h_atomic_u32 best_magnet_key;   /* 36: init HORDE_MAGNET_KEY_NONE, atomic_fetch_min */
    h_atomic_u32 hit_flags;         /* 40: HIT_FLAG_* */
    h_atomic_u32 player_dmg_u32;    /* 44: (was unused blasts_fired) melee dmg to player */
    uint32_t     frame_tick;        /* 48: tick written by GPU (0 = empty) */
    h_atomic_u32 hit_event_count;   /* 52: raw count; clamp to HORDE_MAX_HIT_EVENTS */
    h_atomic_u32 player_hit_dir_q;  /* 56: (was unused death_event_count) angle_u16 | (count_u16<<16) */
    h_atomic_u32 ally_alive;        /* 60: (was pad0) live Dawn ally count (arch 5,6) */
} HordeCombatReadback;

/* Per-ring-slot GPU -> CPU readback block (256 B-aligned sub-ranges & stride). */
typedef struct HordeReadbackSlot { /* 16640 B = 65 * 256 B, align 4 */
    HordeCombatReadback summary;                    /*   0..63 */
    uint32_t            _pad_hdr[48];               /*  64..255 */
    HordeHitEvent       hits[HORDE_MAX_HIT_EVENTS]; /* 256..16639 */
} HordeReadbackSlot;

typedef struct HordeBatchHeader { /* 64 B, align 4 */
    uint32_t tick;            /*  0 */
    uint32_t flags;           /*  4: HORDE_BATCH_* */
    uint32_t target_count;    /*  8: desired live horde size (director hint) */
    uint32_t active_cap;      /* 12: high-water slot count to scan (<= maxCap) */
    uint32_t delta_count;     /* 16: <= HORDE_MAX_DELTAS */
    uint32_t arrow_count;     /* 20: <= HORDE_MAX_ARROW_SEGS */
    uint32_t blast_count;     /* 24: <= HORDE_MAX_BLASTS */
    uint32_t vortex_count;    /* 28: <= HORDE_MAX_VORTICES */
    uint32_t attach_count;    /* 32: <= HORDE_MAX_ATTACHMENTS */
    uint32_t seed;            /* 36: per-frame deterministic RNG seed */
    uint32_t bulk_seed_count; /* 40: used when HORDE_BATCH_BULK_SEED is set */
    uint32_t bulk_ally_count; /* 44: (was pad0) Dawn allies seeded after Rift slots */
    float    sim_dt;          /* 48: clamped simulation dt (seconds) */
    float    sim_time;        /* 52: accumulated simulation time (seconds) */
    float    lod_bias;        /* 56: governor LOD multiplier [0.65, 1.15] */
    float    player_radius;   /* 60: player exclusion radius (m, e.g. 0.55) */
} HordeBatchHeader;

/*
 * Self-contained per-frame camera/world uniform (640 B = 5 * 128 B, align 4).
 * 100% decoupled from host_mac.h's BowFrame. All matrices are column-major
 * (matching MSL float4x4). Frustum & shadow planes are 6 x (nx, ny, nz, d),
 * normalized and inward-pointing: sphere (c, r) is inside iff dot(n, c) + d >= -r.
 */
typedef struct HordeFrameGpu { /* 640 B, align 4 */
    float    view_proj[16];       /*   0..63  */
    float    inv_view_proj[16];   /*  64..127 */
    float    light_view_proj[16]; /* 128..191 */
    float    view_mat[16];        /* 192..255 */
    float    proj_mat[16];        /* 256..319 */
    float    frustum_planes[24];  /* 320..415: 6 x 4 */
    float    shadow_planes[24];   /* 416..511: 6 x 4 */
    float    cam_x, cam_y, cam_z, time;                      /* 512..527 */
    float    sun_x, sun_y, sun_z, dt;                        /* 528..543 */
    float    player_x, player_y, player_z, water_y;          /* 544..559 */
    float    aim_dx, aim_dy, aim_dz, lod_bias;               /* 560..575 */
    uint32_t width, height, tick, flags;                     /* 576..591 */
    uint32_t active_cap, magnet_on, seed, pad0;              /* 592..607 */
    float    orrery_cx, orrery_cy, orrery_cz, orrery_shock_r; /* 608..623 */
    float    orrery_shock_str, near_z, far_z, shadow_half;   /* 624..639 */
} HordeFrameGpu;

#define HORDE_FRAME_GPU_STRIDE 768u /* 256 B-aligned ring stride for HordeFrameGpu */

/*
 * Contiguous per-frame CPU -> GPU staging struct (146,944 B = 574 * 256 B).
 * Every sub-array starts on a 256 B boundary so Metal can bind any sub-range
 * directly in either `device` or `constant` address space on macOS.
 */
typedef struct HordeBatch { /* 146944 B, align 4 */
    HordeBatchHeader header;                             /*      0..63     */
    uint32_t         _pad_hdr[48];                       /*     64..255    */
    HordeDeltaCmd    deltas[HORDE_MAX_DELTAS];           /*    256..131327 */
    HordeArrowSeg    arrows[HORDE_MAX_ARROW_SEGS];       /* 131328..139519 */
    HordeBlastSlot   blasts[HORDE_MAX_BLASTS];           /* 139520..140543 */
    HordeVortexSlot  vortices[HORDE_MAX_VORTICES];       /* 140544..140671 */
    uint32_t         _pad_vtx[32];                       /* 140672..140799 */
    HordeAttachment  attachments[HORDE_MAX_ATTACHMENTS]; /* 140800..146943 */
} HordeBatch;

/* -------------------------------------------------------------------------- */
/* Compile-Time Layout Assertions (C23 & MSL 3.2)                             */
/* -------------------------------------------------------------------------- */

HORDE_SA(HGRID_L0_OFF == 0u, "HGRID_L0_OFF");
HORDE_SA(HGRID_L1_OFF == HGRID_L0_OFF + HGRID_L0_CELLS, "HGRID_L1_OFF");
HORDE_SA(HGRID_L2_OFF == HGRID_L1_OFF + HGRID_L1_CELLS, "HGRID_L2_OFF");
HORDE_SA(HGRID_AIR_OFF == HGRID_L2_OFF + HGRID_L2_CELLS, "HGRID_AIR_OFF");
HORDE_SA(HGRID_TOTAL_CELLS == HGRID_AIR_OFF + HGRID_AIR_CELLS, "HGRID_TOTAL_CELLS");
HORDE_SA(HGRID_SCAN_BLOCKS * HGRID_SCAN_BLOCK_ELEMS == HGRID_TOTAL_CELLS, "HGRID RTS exact");

HORDE_SA(sizeof(BowDeathEvent)       == 32     && HORDE_ALIGNOF(BowDeathEvent)       == 4, "BowDeathEvent");
HORDE_SA(sizeof(HordeEntityId)       == 8      && HORDE_ALIGNOF(HordeEntityId)       == 4, "HordeEntityId");
HORDE_SA(sizeof(HordeSlotLoc)        == 8      && HORDE_ALIGNOF(HordeSlotLoc)        == 4, "HordeSlotLoc");
HORDE_SA(sizeof(HordeTrs32)          == 32     && HORDE_ALIGNOF(HordeTrs32)          == 4, "HordeTrs32");
HORDE_SA(sizeof(HordeHierNode)       == 16     && HORDE_ALIGNOF(HordeHierNode)       == 4, "HordeHierNode");
HORDE_SA(sizeof(HordeAttachment)     == 48     && HORDE_ALIGNOF(HordeAttachment)     == 4, "HordeAttachment");
HORDE_SA(sizeof(HordeBvh4Node)       == 128    && HORDE_ALIGNOF(HordeBvh4Node)       == 4, "HordeBvh4Node");
HORDE_SA(sizeof(HordeDeltaCmd)       == 32     && HORDE_ALIGNOF(HordeDeltaCmd)       == 4, "HordeDeltaCmd");
HORDE_SA(sizeof(HordeArrowSeg)       == 64     && HORDE_ALIGNOF(HordeArrowSeg)       == 4, "HordeArrowSeg");
HORDE_SA(sizeof(HordeBlastSlot)      == 32     && HORDE_ALIGNOF(HordeBlastSlot)      == 4, "HordeBlastSlot");
HORDE_SA(sizeof(HordeVortexSlot)     == 32     && HORDE_ALIGNOF(HordeVortexSlot)     == 4, "HordeVortexSlot");
HORDE_SA(sizeof(HordeHitEvent)       == 32     && HORDE_ALIGNOF(HordeHitEvent)       == 4, "HordeHitEvent");
HORDE_SA(sizeof(HordeAiCore)         == 16     && HORDE_ALIGNOF(HordeAiCore)         == 4, "HordeAiCore");
HORDE_SA(sizeof(HordeArchSpec)       == 64     && HORDE_ALIGNOF(HordeArchSpec)       == 4, "HordeArchSpec");
HORDE_SA(sizeof(HordeCombatReadback) == 64     && HORDE_ALIGNOF(HordeCombatReadback) == 4, "HordeCombatReadback");
HORDE_SA(sizeof(HordeReadbackSlot)   == 16640  && HORDE_ALIGNOF(HordeReadbackSlot)   == 4, "HordeReadbackSlot");
HORDE_SA(sizeof(HordeBatchHeader)    == 64     && HORDE_ALIGNOF(HordeBatchHeader)    == 4, "HordeBatchHeader");
HORDE_SA(sizeof(HordeFrameGpu)       == 640    && HORDE_ALIGNOF(HordeFrameGpu)       == 4, "HordeFrameGpu");
HORDE_SA(sizeof(HordeBatch)          == 146944 && HORDE_ALIGNOF(HordeBatch)          == 4, "HordeBatch");
HORDE_SA((sizeof(HordeBatch) % 256u) == 0u, "HordeBatch 256B stride");
HORDE_SA((sizeof(HordeReadbackSlot) % 256u) == 0u, "HordeReadbackSlot 256B stride");
HORDE_SA(sizeof(HordeFrameGpu) <= HORDE_FRAME_GPU_STRIDE && (HORDE_FRAME_GPU_STRIDE % 256u) == 0u, "HordeFrameGpu stride");

HORDE_SA(HORDE_OFFSETOF(BowDeathEvent, imp_xy_f16) == 16 && HORDE_OFFSETOF(BowDeathEvent, meta) == 24, "BowDeathEvent off");
HORDE_SA(HORDE_OFFSETOF(HordeTrs32, qx) == 16, "HordeTrs32 off");
HORDE_SA(HORDE_OFFSETOF(HordeAttachment, lx) == 16 && HORDE_OFFSETOF(HordeAttachment, host) == 32 &&
         HORDE_OFFSETOF(HordeAttachment, next_on_host) == 40 && HORDE_OFFSETOF(HordeAttachment, part_id) == 44, "HordeAttachment off");
HORDE_SA(HORDE_OFFSETOF(HordeBvh4Node, max_x) == 48 && HORDE_OFFSETOF(HordeBvh4Node, child) == 96 &&
         HORDE_OFFSETOF(HordeBvh4Node, meta) == 112, "HordeBvh4Node off");
HORDE_SA(HORDE_OFFSETOF(HordeDeltaCmd, px) == 16, "HordeDeltaCmd off");
HORDE_SA(HORDE_OFFSETOF(HordeArrowSeg, dx) == 16 && HORDE_OFFSETOF(HordeArrowSeg, arrow_id) == 32 &&
         HORDE_OFFSETOF(HordeArrowSeg, damage) == 40 && HORDE_OFFSETOF(HordeArrowSeg, recent_hits) == 48, "HordeArrowSeg off");
HORDE_SA(HORDE_OFFSETOF(HordeBlastSlot, impulse) == 16 && HORDE_OFFSETOF(HordeBlastSlot, src_arrow) == 28, "HordeBlastSlot off");
HORDE_SA(HORDE_OFFSETOF(HordeVortexSlot, age) == 16 && HORDE_OFFSETOF(HordeVortexSlot, flags) == 28, "HordeVortexSlot off");
HORDE_SA(HORDE_OFFSETOF(HordeHitEvent, entity_id) == 16 && HORDE_OFFSETOF(HordeHitEvent, meta) == 28, "HordeHitEvent off");
HORDE_SA(HORDE_OFFSETOF(HordeArchSpec, speed_min) == 16 && HORDE_OFFSETOF(HordeArchSpec, hp) == 24 &&
         HORDE_OFFSETOF(HordeArchSpec, mass_inv) == 32 && HORDE_OFFSETOF(HordeArchSpec, is_flying) == 40 &&
         HORDE_OFFSETOF(HordeArchSpec, score_val) == 48 && HORDE_OFFSETOF(HordeArchSpec, head_part_id) == 60, "HordeArchSpec off");
HORDE_SA(HORDE_OFFSETOF(HordeCombatReadback, kills_vortex) == 16 &&
         HORDE_OFFSETOF(HordeCombatReadback, alive_count) == 32 &&
         HORDE_OFFSETOF(HordeCombatReadback, player_dmg_u32) == 44 &&
         HORDE_OFFSETOF(HordeCombatReadback, frame_tick) == 48 &&
         HORDE_OFFSETOF(HordeCombatReadback, hit_event_count) == 52 &&
         HORDE_OFFSETOF(HordeCombatReadback, player_hit_dir_q) == 56 &&
         HORDE_OFFSETOF(HordeCombatReadback, ally_alive) == 60, "HordeCombatReadback off");
HORDE_SA(HORDE_OFFSETOF(HordeReadbackSlot, hits) == 256, "HordeReadbackSlot off");
HORDE_SA(HORDE_OFFSETOF(HordeBatchHeader, delta_count) == 16 &&
         HORDE_OFFSETOF(HordeBatchHeader, attach_count) == 32 &&
         HORDE_OFFSETOF(HordeBatchHeader, sim_dt) == 48, "HordeBatchHeader off");
HORDE_SA(HORDE_OFFSETOF(HordeFrameGpu, inv_view_proj) == 64 &&
         HORDE_OFFSETOF(HordeFrameGpu, light_view_proj) == 128 &&
         HORDE_OFFSETOF(HordeFrameGpu, view_mat) == 192 &&
         HORDE_OFFSETOF(HordeFrameGpu, proj_mat) == 256 &&
         HORDE_OFFSETOF(HordeFrameGpu, frustum_planes) == 320 &&
         HORDE_OFFSETOF(HordeFrameGpu, shadow_planes) == 416 &&
         HORDE_OFFSETOF(HordeFrameGpu, cam_x) == 512 &&
         HORDE_OFFSETOF(HordeFrameGpu, sun_x) == 528 &&
         HORDE_OFFSETOF(HordeFrameGpu, player_x) == 544 &&
         HORDE_OFFSETOF(HordeFrameGpu, aim_dx) == 560 &&
         HORDE_OFFSETOF(HordeFrameGpu, width) == 576 &&
         HORDE_OFFSETOF(HordeFrameGpu, active_cap) == 592 &&
         HORDE_OFFSETOF(HordeFrameGpu, orrery_cx) == 608 &&
         HORDE_OFFSETOF(HordeFrameGpu, orrery_shock_str) == 624, "HordeFrameGpu off");
HORDE_SA(HORDE_OFFSETOF(HordeBatch, deltas) == 256 &&
         HORDE_OFFSETOF(HordeBatch, arrows) == 131328 &&
         HORDE_OFFSETOF(HordeBatch, blasts) == 139520 &&
         HORDE_OFFSETOF(HordeBatch, vortices) == 140544 &&
         HORDE_OFFSETOF(HordeBatch, attachments) == 140800, "HordeBatch off");

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
} /* extern "C" */
#endif

#endif /* BOW_HORDE_ABI_H */
