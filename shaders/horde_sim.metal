/*
 * bow v3 — GPU-Resident Massive-Horde Simulation, 4-Tier HGrid & Arrow CCD
 *
 * File: bow/shaders/horde_sim.metal
 * Compile:
 *   xcrun -sdk macosx metal -std=metal3.2 -O3 -fno-fast-math \
 *     -Wall -Wextra -Werror -I bow_mac/mac -I shaders \
 *     -c shaders/horde_sim.metal -o /tmp/horde_sim.air
 *
 * Contract:
 *   - MSL 3.2, MTLMathModeSafe (-fno-fast-math). No fast:: math calls.
 *   - Apple7 (M1 Pro): ZERO 64-bit atomics, ZERO Onesweep / decoupled lookback,
 *     ZERO MTLAccelerationStructure. All atomics are 32-bit relaxed.
 *   - ZERO 3-lane vectors (float3/half3/int3/uint3) in ANY buffer or
 *     threadgroup struct (float3 is used strictly in thread-local variables,
 *     parameters, and return values).
 *   - Exact 14 canonical kernel names & bindings from bow/shaders/horde_common.h.
 */

#include "horde_common.h"

/* -------------------------------------------------------------------------- */
/* Internal Constants & AI Bitfield Helpers                                   */
/* -------------------------------------------------------------------------- */

constant float kArchX         = 0.0f;
constant float kArchZ         = -48.0f;
constant float kPondX         = -11.0f;
constant float kPondZ         = -6.0f;
constant float kSeedMaxRadius = 112.0f;
constant float kSeedMaxHeight = 20.0f;
constant float kSeedMaxSlope  = 0.75f;
constant float kWorldClamp    = 124.0f;
constant float kSpawnMinDist  = 18.0f;
constant float kGravity       = 18.0f;
constant float kMaxSpeedClamp = 120.0f;

/* v5: Blight Beetle (HORDE_ARCH_BEARER = 3) is a 6-legged ground scuttler, not the
 * old v3 hovering Rift Bearer; keep all non-flying archetypes flush on ground_h. */
inline float horde_effective_hover_y(uint arch, HordeArchSpec spec) {
    (void)arch;
    return (spec.is_flying != 0u) ? spec.hover_y : 0.0f;
}

/* Colossus breakable crystal part_ids (5, 6, 7 -> mask 0xE0). */
constant uint kColossusCrystalFirst = 5u;
constant uint kColossusCrystalCount = 3u;
constant uint kColossusCrystalMask  = 0xE0u;

/* EnemyVel16.ai_bits: state:4|lod:2|kind:3|hit_oct:3|slot_id:6|squad_id:6|flags:8 */
constant uint kAiFlagStimDirty = 1u << 0u;
constant uint kAiFlagFuseArmed = 1u << 2u;
constant uint kAiFlagBlastDone = 1u << 3u;
constant uint kAiFlagCoreOpen  = 1u << 4u;
/* Astral-Rime chill/freeze timer in spare ai_flags bits [5..7]: 0..7 * 0.5s = 3.5s. */
constant uint kAiChillShift    = 5u;
constant uint kAiChillMask     = 0x7u << 5u;
constant uint kAiChillMax      = 7u;

/* Priority-ordered 16-bit FSM events (lowest set bit wins via ctz). */
enum : uint {
    kEvDie        = 0u,
    kEvFuse       = 1u,
    kEvCrash      = 2u,
    kEvVortex     = 3u,
    kEvAirborne   = 4u,
    kEvStagger    = 5u,
    kEvLanded     = 6u,
    kEvVortexEnd  = 7u,
    kEvTimerDone  = 8u,
    kEvInAttack   = 9u,
    kEvInOrbit    = 10u,
    kEvInChase    = 11u,
    kEvInMarch    = 12u,
    kEvRsv13      = 13u,
    kEvRsv14      = 14u,
    kEvNone       = 15u
};

/*
 * 256 B branchless 16-state LUT FSM: kFsmTrans[state][event] -> next_state.
 * States:
 *   0=IDLE, 1=SPAWN_DROP, 2=MARCH, 3=CHASE, 4=ORBIT, 5=TELEGRAPH, 6=ATTACK,
 *   7=LUNGE, 8=RECOVER, 9=STAGGER, 10=AIRBORNE, 11=VORTEX_PULL, 12=FUSE,
 *   13=CRASH, 14=DYING, 15=DEAD.
 */
constant uchar kFsmTrans[16][16] = {
    /* ev:  0   1   2   3   4   5   6   7   8   9  10  11  12  13  14  15 */
    /*  0 IDLE        */ { 14, 12, 13, 11, 10,  9,  0,  0,  2,  5,  4,  3,  2,  0,  0,  0 },
    /*  1 SPAWN_DROP  */ { 14, 12, 13, 11,  1,  1,  2,  1,  2,  1,  1,  1,  1,  1,  1,  1 },
    /*  2 MARCH       */ { 14, 12, 13, 11, 10,  9,  2,  2,  2,  5,  4,  3,  2,  2,  2,  2 },
    /*  3 CHASE       */ { 14, 12, 13, 11, 10,  9,  3,  3,  3,  5,  4,  3,  2,  3,  3,  3 },
    /*  4 ORBIT       */ { 14, 12, 13, 11, 10,  9,  4,  4,  3,  5,  4,  3,  2,  4,  4,  4 },
    /*  5 TELEGRAPH   */ { 14, 12, 13, 11, 10,  9,  5,  5,  7,  5,  5,  5,  5,  5,  5,  5 },
    /*  6 ATTACK      */ { 14, 12, 13, 11, 10,  9,  6,  6,  8,  6,  6,  6,  6,  6,  6,  6 },
    /*  7 LUNGE       */ { 14, 12, 13, 11, 10,  9,  7,  7,  8,  7,  7,  7,  7,  7,  7,  7 },
    /*  8 RECOVER     */ { 14, 12, 13, 11, 10,  9,  8,  8,  3,  8,  8,  8,  8,  8,  8,  8 },
    /*  9 STAGGER     */ { 14, 12, 13, 11, 10,  9,  9,  9,  3,  9,  9,  9,  9,  9,  9,  9 },
    /* 10 AIRBORNE    */ { 14, 12, 13, 11, 10, 10,  9, 10,  9, 10, 10, 10, 10, 10, 10, 10 },
    /* 11 VORTEX_PULL */ { 14, 12, 13, 11, 11, 11, 11, 10, 10, 11, 11, 11, 11, 11, 11, 11 },
    /* 12 FUSE        */ { 14, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12 },
    /* 13 CRASH       */ { 14, 13, 13, 13, 13, 13, 14, 13, 14, 13, 13, 13, 13, 13, 13, 13 },
    /* 14 DYING       */ { 14, 14, 14, 14, 14, 14, 14, 14, 15, 14, 14, 14, 14, 14, 14, 14 },
    /* 15 DEAD        */ { 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15 }
};

/* 32 B default state durations in 120 Hz ticks (TELEGRAPH = 90 = 0.75 s). */
constant ushort kFsmDurTicks[16] = {
    30u,   /* IDLE */
    360u,  /* SPAWN_DROP */
    120u,  /* MARCH */
    120u,  /* CHASE */
    140u,  /* ORBIT */
    90u,   /* TELEGRAPH (0.75 s vs 0.50-0.60 s bow draw) */
    24u,   /* ATTACK */
    32u,   /* LUNGE */
    54u,   /* RECOVER */
    42u,   /* STAGGER */
    180u,  /* AIRBORNE */
    180u,  /* VORTEX_PULL */
    16u,   /* FUSE */
    300u,  /* CRASH */
    HORDE_DYING_TICKS, /* DYING */
    0u     /* DEAD */
};

inline uint horde_pack_ai_bits(
    uint state, uint lod, uint kind, uint hit_oct,
    uint slot_id, uint squad_id, uint flags
) {
    return (state    & 0xFu)
         | ((lod      & 0x3u)  << 4u)
         | ((kind     & 0x7u)  << 6u)
         | ((hit_oct  & 0x7u)  << 9u)
         | ((slot_id  & 0x3Fu) << 12u)
         | ((squad_id & 0x3Fu) << 18u)
         | ((flags    & 0xFFu) << 24u);
}

inline uint horde_pack_ai_timers(uint state_ticks, uint cd_ticks) {
    return (min(state_ticks, 0xFFFFu)) | (min(cd_ticks, 0xFFFFu) << 16u);
}

inline uint horde_next_gen(uint prev_gen) {
    if (prev_gen == 0u) return 1u;
    if (prev_gen >= HORDE_GEN_RETIRED - 1u) return HORDE_GEN_RETIRED - 1u;
    return prev_gen + 1u;
}

inline float horde_wrap_angle(float a) {
    float x = a + HORDE_PI;
    x -= floor(x * (1.0f / HORDE_TWO_PI)) * HORDE_TWO_PI;
    return x - HORDE_PI;
}

inline float2 horde_safe_norm2(float2 v, float2 fallback) {
    float l2 = dot(v, v);
    if (l2 > 1e-12f) return v * rsqrt(l2);
    return fallback;
}

inline float3 horde_safe_norm3(float3 v, float3 fallback) {
    float l2 = dot(v, v);
    if (l2 > 1e-12f) return v * rsqrt(l2);
    return fallback;
}

inline uint horde_pack_f16x2(float a, float b) {
    half2 h = half2(half(clamp(a, -60000.0f, 60000.0f)),
                    half(clamp(b, -60000.0f, 60000.0f)));
    return as_type<uint>(h);
}

inline half4 horde_pack_vel_disp(float3 v) {
    float3 vc = clamp(v, float3(-kMaxSpeedClamp), float3(kMaxSpeedClamp));
    float spd = min(length(vc), kMaxSpeedClamp);
    return half4(half(vc.x), half(vc.y), half(vc.z), half(spd));
}

inline bool horde_sphere_in_frustum(constant HordeFrameGpu &frame, float3 c, float r) {
    for (uint i = 0u; i < 6u; ++i) {
        uint o = i * 4u;
        float d = frame.frustum_planes[o + 0u] * c.x
                + frame.frustum_planes[o + 1u] * c.y
                + frame.frustum_planes[o + 2u] * c.z
                + frame.frustum_planes[o + 3u];
        if (d < -r) return false;
    }
    return true;
}

inline float horde_arch_death_weight(uint arch) {
    switch (arch) {
        case HORDE_ARCH_SKITTERER: return 1.0f;
        case HORDE_ARCH_STALKER:   return 1.4f;
        case HORDE_ARCH_MANTA:     return 1.6f;
        case HORDE_ARCH_BEARER:        return 2.2f;
        case HORDE_ARCH_DAWN_SENTINEL: return 1.5f;
        case HORDE_ARCH_DAWN_STAG:     return 1.7f;
        case HORDE_ARCH_RIFT_ARCHON:   return 2.0f;
        default:                       return 4.0f; /* COLOSSUS */
    }
}

/*
 * Builds a BowDeathEvent (32 B). weight_q is Q6.10 fixed-point (1024 == 1.0).
 * 4096 * 65535 = 268M fits easily in uint32_t total_weight inside death_bridge.
 */
inline BowDeathEvent horde_make_death_event(
    constant HordeFrameGpu &frame,
    uint slot,
    uint arch,
    uint cause,
    uint chain_gen,
    float3 pos,
    float radius,
    float height,
    float3 impulse,
    float energy
) {
    float3 center = pos + float3(0.0f, 0.45f * height, 0.0f);
    float3 cam    = float3(frame.cam_x, frame.cam_y, frame.cam_z);
    float  dist   = length(center - cam);
    bool   vis    = horde_sphere_in_frustum(frame, center, radius + 2.0f);

    float w = 0.0f;
    if (vis) {
        w = clamp(18.0f / max(dist, 4.0f), 0.05f, 1.0f);
        bool is_arrow = (cause == DEATH_CAUSE_ARROW  ||
                         cause == DEATH_CAUSE_CRIT   ||
                         cause == DEATH_CAUSE_PIERCE ||
                         cause == DEATH_CAUSE_VOLLEY);
        if (is_arrow) {
            w = max(w, (cause == DEATH_CAUSE_CRIT && dist < 25.0f) ? 2.0f : 1.5f);
        }
        w *= horde_arch_death_weight(arch);
    }
    uint weight_q = uint(clamp(w * 1024.0f + 0.5f, 0.0f, 65535.0f));
    if (vis && weight_q == 0u) weight_q = 1u;

    BowDeathEvent ev;
    ev.px          = center.x;
    ev.py          = center.y;
    ev.pz          = center.z;
    ev.radius      = max(radius, 0.25f);
    ev.imp_xy_f16  = horde_pack_f16x2(clamp(impulse.x, -200.0f, 200.0f),
                                      clamp(impulse.y, -200.0f, 200.0f));
    ev.imp_z_e_f16 = horde_pack_f16x2(clamp(impulse.z, -200.0f, 200.0f),
                                      clamp(energy, 0.0f, 100.0f));
    ev.meta        = BOW_DEATH_META_PACK(arch, cause, min(chain_gen, 15u), weight_q);
    ev.seed        = horde_pcg_hash(slot ^ (frame.tick * 1664525u + 1013904223u) ^ (cause * 2246822519u));
    return ev;
}

/* Uniform SIMD32-aggregated death event append (1 atomic_fetch_add per SIMD32). */
inline uint horde_emit_death_simd(
    bool want,
    thread const BowDeathEvent &ev,
    device BowDeathEvent *death_events,
    device HordeDeathCountHeader &death_cnt
) {
    uint flag  = want ? 1u : 0u;
    uint total = simd_sum(flag);
    if (total == 0u) return 0u;
    uint local_off = simd_prefix_exclusive_sum(flag);
    uint base = 0u;
    if (simd_is_first()) {
        base = atomic_fetch_add_explicit(&death_cnt.raw_count, total, memory_order_relaxed);
    }
    base = simd_broadcast_first(base);
    if (want) {
        uint dst = base + local_off;
        if (dst < BOW_MAX_DEATH_EVENTS) {
            death_events[dst] = ev;
        }
    }
    return total;
}

/* Single-lane death event append (used by lane-0 arrow CCD resolver). */
inline void horde_emit_death_one(
    thread const BowDeathEvent &ev,
    device BowDeathEvent *death_events,
    device HordeDeathCountHeader &death_cnt,
    device HordeCombatReadback &readback
) {
    (void)readback;
    uint dst = atomic_fetch_add_explicit(&death_cnt.raw_count, 1u, memory_order_relaxed);
    if (dst < BOW_MAX_DEATH_EVENTS) {
        death_events[dst] = ev;
    }
}

inline void horde_push_blast(
    device HordeBlastQueue &q,
    thread const HordeBlastSlot &b
) {
    uint idx = atomic_fetch_add_explicit(&q.hdr.count, 1u, memory_order_relaxed);
    if (idx < HORDE_MAX_BLASTS) {
        q.slots[idx] = b;
    } else {
        atomic_fetch_add_explicit(&q.hdr.overflow, 1u, memory_order_relaxed);
    }
}

inline void horde_push_hit_event(
    device HordeHitEvent *hit_events,
    device HordeCombatReadback &readback,
    thread const HordeHitEvent &he,
    thread uint &out_flags
) {
    uint idx = atomic_fetch_add_explicit(&readback.hit_event_count, 1u, memory_order_relaxed);
    if (idx < HORDE_MAX_HIT_EVENTS) {
        hit_events[idx] = he;
    } else {
        out_flags |= HIT_FLAG_OVERFLOW;
    }
}

inline void horde_clear_slot(
    uint slot,
    device EnemyCull16 *cull,
    device EnemyVis16 *vis,
    device EnemyVel16 *vel,
    device atomic_int *hp,
    device uint *gen,
    bool bump_gen
) {
    cull[slot].pos_r = float4(0.0f, -1000.0f, 0.0f, -1.0f);
    EnemyVis16 v;
    v.rot_scale  = 0u;
    v.anim_state = (AI_STATE_DEAD & 0xFu) << 16u;
    v.fx_mask    = 0u;
    v.death_fuse = 0u;
    vis[slot]    = v;
    EnemyVel16 ev;
    ev.vel_disp  = half4(0.0h);
    ev.ai_bits   = AI_STATE_DEAD & 0xFu;
    ev.ai_timers = 0u;
    vel[slot]    = ev;
    atomic_store_explicit(&hp[slot], 0, memory_order_relaxed);
    if (bump_gen) {
        gen[slot] = horde_next_gen(gen[slot]);
    }
}

/* Quaternion helpers (x, y, z, w) for 1-hop stuck-arrow resolution. */
inline float4 horde_quat_mul(float4 a, float4 b) {
    return float4(
        a.w * b.x + a.x * b.w + a.y * b.z - a.z * b.y,
        a.w * b.y - a.x * b.z + a.y * b.w + a.z * b.x,
        a.w * b.z + a.x * b.y - a.y * b.x + a.z * b.w,
        a.w * b.w - a.x * b.x - a.y * b.y - a.z * b.z
    );
}

inline float4 horde_mat3_to_quat(float3x3 m) {
    /* Column-major: m[col][row]. */
    float m00 = m[0].x, m10 = m[0].y, m20 = m[0].z;
    float m01 = m[1].x, m11 = m[1].y, m21 = m[1].z;
    float m02 = m[2].x, m12 = m[2].y, m22 = m[2].z;
    float tr = m00 + m11 + m22;
    float4 q;
    if (tr > 0.0f) {
        float s = sqrt(tr + 1.0f) * 2.0f;
        q = float4((m21 - m12) / s, (m02 - m20) / s, (m10 - m01) / s, 0.25f * s);
    } else if (m00 > m11 && m00 > m22) {
        float s = sqrt(max(1.0f + m00 - m11 - m22, 1e-8f)) * 2.0f;
        q = float4(0.25f * s, (m01 + m10) / s, (m02 + m20) / s, (m21 - m12) / s);
    } else if (m11 > m22) {
        float s = sqrt(max(1.0f + m11 - m00 - m22, 1e-8f)) * 2.0f;
        q = float4((m01 + m10) / s, 0.25f * s, (m12 + m21) / s, (m02 - m20) / s);
    } else {
        float s = sqrt(max(1.0f + m22 - m00 - m11, 1e-8f)) * 2.0f;
        q = float4((m02 + m20) / s, (m12 + m21) / s, 0.25f * s, (m10 - m01) / s);
    }
    float l2 = dot(q, q);
    return (l2 > 1e-12f) ? (q * rsqrt(l2)) : float4(0.0f, 0.0f, 0.0f, 1.0f);
}

/* -------------------------------------------------------------------------- */
/* 1. horde_prepare_frame (1 TG x 64 threads)                                 */
/* -------------------------------------------------------------------------- */

kernel void horde_prepare_frame(
    constant HordeBatchHeader    &batch_hdr     [[buffer(0)]],
    constant HordeBlastSlot      *cpu_blasts    [[buffer(1)]],
    device   HordeBlastQueue     &blast_q_in    [[buffer(2)]],
    device   HordeBlastQueue     &blast_q_out   [[buffer(3)]],
    device   HordeBlastSlot      *active_blasts [[buffer(4)]],
    device   HordeDeathCountHeader &death_cnt   [[buffer(5)]],
    device   HordeCounters       &counters      [[buffer(6)]],
    device   HordeCombatReadback &readback      [[buffer(7)]],
    device   atomic_uint         *bucket_counts [[buffer(8)]],
    uint tid [[thread_index_in_threadgroup]]
) {
    threadgroup uint tg_meta[4]; /* [0]=cpu_cnt, [1]=drain_cnt, [2]=carry_cnt, [3]=total */

    if (tid == 0u) {
        atomic_store_explicit(&death_cnt.raw_count, 0u, memory_order_relaxed);

        atomic_store_explicit(&counters.alive_count,       0u, memory_order_relaxed);
        atomic_store_explicit(&counters.visible_main,      0u, memory_order_relaxed);
        atomic_store_explicit(&counters.visible_shadow,    0u, memory_order_relaxed);
        atomic_store_explicit(&counters.visible_dying,     0u, memory_order_relaxed);
        atomic_store_explicit(&counters.visible_lod4,      0u, memory_order_relaxed);
        atomic_store_explicit(&counters.total_main_refs,   0u, memory_order_relaxed);
        atomic_store_explicit(&counters.total_shadow_refs, 0u, memory_order_relaxed);
        atomic_store_explicit(&counters.digest_lo,         0u, memory_order_relaxed);
        atomic_store_explicit(&counters.digest_hi,         0u, memory_order_relaxed);
        atomic_store_explicit(&counters.overflow_flags,    0u, memory_order_relaxed);

        bool clear_all = (batch_hdr.flags & HORDE_BATCH_CLEAR_ALL) != 0u;
        uint raw_in    = clear_all ? 0u : atomic_load_explicit(&blast_q_in.hdr.count, memory_order_relaxed);
        uint in_cnt    = min(raw_in, HORDE_MAX_BLASTS);
        uint cpu_cnt   = clear_all ? 0u : min(batch_hdr.blast_count, HORDE_MAX_BLASTS);
        uint room      = HORDE_MAX_BLASTS - cpu_cnt;
        uint drain_cnt = min(in_cnt, min(room, HORDE_BLAST_DRAIN_CAP));
        uint carry_cnt = min(in_cnt - drain_cnt, HORDE_MAX_BLASTS);
        uint total     = cpu_cnt + drain_cnt;

        tg_meta[0] = cpu_cnt;
        tg_meta[1] = drain_cnt;
        tg_meta[2] = carry_cnt;
        tg_meta[3] = total;

        atomic_store_explicit(&blast_q_out.hdr.count,    carry_cnt, memory_order_relaxed);
        atomic_store_explicit(&blast_q_out.hdr.overflow, 0u,        memory_order_relaxed);
        blast_q_out.hdr.active_count = total;
        blast_q_out.hdr.epoch        = batch_hdr.tick;

        atomic_store_explicit(&readback.kills_total,       0u, memory_order_relaxed);
        atomic_store_explicit(&readback.kills_head,        0u, memory_order_relaxed);
        atomic_store_explicit(&readback.kills_pierce,      0u, memory_order_relaxed);
        atomic_store_explicit(&readback.kills_blast,       0u, memory_order_relaxed);
        atomic_store_explicit(&readback.kills_vortex,      0u, memory_order_relaxed);
        atomic_store_explicit(&readback.kills_chain,       0u, memory_order_relaxed);
        atomic_store_explicit(&readback.max_skewer,        0u, memory_order_relaxed);
        atomic_store_explicit(&readback.max_chain_gen,     0u, memory_order_relaxed);
        atomic_store_explicit(&readback.alive_count,       0u, memory_order_relaxed);
        atomic_store_explicit(&readback.best_magnet_key,   HORDE_MAGNET_KEY_NONE, memory_order_relaxed);
        atomic_store_explicit(&readback.hit_flags,         0u, memory_order_relaxed);
        atomic_store_explicit(&readback.player_dmg_u32,    0u, memory_order_relaxed);
        atomic_store_explicit(&readback.hit_event_count,   0u, memory_order_relaxed);
        atomic_store_explicit(&readback.player_hit_dir_q,  0u, memory_order_relaxed);
        atomic_store_explicit(&readback.ally_alive,        0u, memory_order_relaxed);
        readback.frame_tick = batch_hdr.tick;
    }

    if (tid < HORDE_TOTAL_BUCKETS) {
        atomic_store_explicit(&bucket_counts[tid], 0u, memory_order_relaxed);
    }

    threadgroup_barrier(mem_flags::mem_threadgroup);

    uint cpu_cnt   = tg_meta[0];
    uint drain_cnt = tg_meta[1];
    uint carry_cnt = tg_meta[2];

    if (tid < cpu_cnt) {
        active_blasts[tid] = cpu_blasts[tid];
    }
    if (tid < drain_cnt) {
        active_blasts[cpu_cnt + tid] = blast_q_in.slots[tid];
    }
    if (tid < carry_cnt) {
        blast_q_out.slots[tid] = blast_q_in.slots[drain_cnt + tid];
    }

    threadgroup_barrier(mem_flags::mem_device);
    if (tid == 0u) {
        atomic_store_explicit(&blast_q_in.hdr.count,    0u, memory_order_relaxed);
        atomic_store_explicit(&blast_q_in.hdr.overflow, 0u, memory_order_relaxed);
        blast_q_in.hdr.active_count = 0u;
    }
}

/* -------------------------------------------------------------------------- */
/* 2. horde_clear_grid (ceil(148480/256) TGs x 256 threads)                   */
/* -------------------------------------------------------------------------- */

kernel void horde_clear_grid(
    device atomic_uint    *cell_counts [[buffer(0)]],
    device HordeMacroCell *macro_cells [[buffer(1)]],
    uint gid [[thread_position_in_grid]]
) {
    if (gid < HGRID_TOTAL_CELLS) {
        atomic_store_explicit(&cell_counts[gid], 0u, memory_order_relaxed);
    }
    if (gid < HGRID_MACRO_CELLS) {
        atomic_store_explicit(&macro_cells[gid].min_y_mm,  1000000000, memory_order_relaxed);
        atomic_store_explicit(&macro_cells[gid].max_y_mm, -1000000000, memory_order_relaxed);
        atomic_store_explicit(&macro_cells[gid].count,     0u,         memory_order_relaxed);
        atomic_store_explicit(&macro_cells[gid].tier_mask, 0u,         memory_order_relaxed);
    }
}

/* -------------------------------------------------------------------------- */
/* 3. horde_bulk_seed (ceil(active_cap/256) TGs x 256 threads)                */
/* -------------------------------------------------------------------------- */

inline void horde_seed_one_enemy(
    uint slot,
    uint idx,
    uint total_count,
    uint base_seed,
    uint forced_gen,
    constant HordeFrameGpu &frame,
    constant HordeArchSpec *arch_specs,
    texture2d<float> terrain_sdf,
    sampler linear_clamp,
    device EnemyCull16 *cull,
    device EnemyVis16 *vis,
    device EnemyVel16 *vel,
    device atomic_int *hp,
    device uint *gen
) {
    uint h0 = horde_pcg_hash(idx ^ base_seed);
    uint h1 = horde_pcg_hash(h0 + 0x9E3779B9u);
    uint h2 = horde_pcg_hash(h1 + 0x85EBCA6Bu);
    uint h3 = horde_pcg_hash(h2 + 0xC2B2AE35u);

    float u_arch  = horde_u01(h0);
    float u_band  = horde_u01(h1);
    float u_a     = horde_u01(h2);
    float u_b     = horde_u01(h3);
    float u_scale = horde_u01(horde_pcg_hash(h3 ^ 0x27D4EB2Du));

    /* v5 balanced heroic mix: ~82% Ash-Wolf (0), ~12% Hollow Wendigo (1),
     * ~3.8% Gale Wyvern (2), ~1.8% Blight Beetle (3), ~0.4% Elder Behemoth (4),
     * with Behemoths strictly capped at min(max(2, N/400), 18) and spaced evenly
     * across [0, total_count) so they spread across squads and survive the vanguard prefix. */
    uint col_cap = (total_count >= 200u) ? min(max(2u, total_count / 400u), 18u) : 0u;
    uint col_stride = (col_cap > 0u) ? max(total_count / col_cap, 1u) : 1u;
    uint col_off = col_stride >> 1u;
    bool is_col = (col_cap > 0u)
               && (idx >= col_off)
               && (((idx - col_off) % col_stride) == 0u)
               && (((idx - col_off) / col_stride) < col_cap);
    uint arch = HORDE_ARCH_SKITTERER;
    if (is_col) {
        arch = HORDE_ARCH_COLOSSUS;
    } else if (u_arch >= 0.985f) {
        arch = HORDE_ARCH_RIFT_ARCHON; /* ~1.5% ominous hovering caster */
    } else if (u_arch >= 0.967f) {
        arch = HORDE_ARCH_BEARER;      /* ~1.8% grounded volatile beetle */
    } else if (u_arch >= 0.929f) {
        arch = HORDE_ARCH_MANTA;       /* ~3.8% flying wyvern */
    } else if (u_arch >= 0.810f) {
        arch = HORDE_ARCH_STALKER;     /* ~11.9% wendigo */
    }

    HordeArchSpec spec = arch_specs[arch];
    float scale = (arch == HORDE_ARCH_COLOSSUS)
                ? (0.95f + 0.17f * u_scale)
                : (0.88f + 0.24f * u_scale);
    float r = spec.radius * scale;

    float2 player_xz = float2(frame.player_x, frame.player_z);
    float3 orr = float3(
        (frame.orrery_cy > 1.0f) ? frame.orrery_cx : HORDE_ORRERY_CX,
        (frame.orrery_cy > 1.0f) ? frame.orrery_cy : HORDE_ORRERY_CY,
        (frame.orrery_cy > 1.0f) ? frame.orrery_cz : HORDE_ORRERY_CZ
    );

    float crowd_t = clamp((float(total_count) - 20000.0f) / 90000.0f, 0.0f, 1.0f);
    float2 xz = float2(0.0f, -60.0f);
    float  y  = 0.0f;
    uint   init_state = AI_STATE_MARCH;
    float3 init_vel   = float3(0.0f);

    if (arch == HORDE_ARCH_MANTA) {
        if (u_band < 0.65f) {
            /* Sweeping flock ring & sky-drop around the Helion Orrery. */
            float ang = u_a * HORDE_TWO_PI;
            float rad = 10.0f + sqrt(u_b) * 48.0f;
            xz = float2(orr.x + cos(ang) * rad, orr.z + sin(ang) * rad);
            y  = orr.y + (horde_u01(h0 ^ h2) - 0.35f) * 32.0f;
            if (u_band < 0.18f) {
                init_state = AI_STATE_SPAWN_DROP;
                y = clamp(orr.y + 8.0f + u_b * 18.0f, 20.0f, 60.0f);
            }
        } else {
            /* High valley flank squadrons soaring inward. */
            float side = (u_a < 0.5f) ? -1.0f : 1.0f;
            xz = float2(side * (16.0f + (u_a * 2.0f - (side > 0.0f ? 1.0f : 0.0f)) * 78.0f),
                        mix(-106.0f, 18.0f, u_b));
            y  = 14.0f + horde_u01(h1 ^ h3) * 36.0f;
        }
        xz = clamp(xz, float2(-118.0f), float2(118.0f));
        float2 dp = xz - player_xz;
        float  dl = length(dp);
        if (dl < kSpawnMinDist + r) {
            xz = player_xz + horde_safe_norm2(dp, float2(0.0f, -1.0f)) * (kSpawnMinDist + r + 4.0f);
        }
        float4 ts = terrain_sdf.sample(linear_clamp, horde_world_to_uv(xz), level(0.0f));
        y = clamp(y, ts.x + 8.0f, HGRID_AIR_Y_MAX - 3.0f);
        float2 to_p = horde_safe_norm2(player_xz - xz, float2(0.0f, 1.0f));
        float2 tang = float2(-to_p.y, to_p.x) * ((h0 & 1u) != 0u ? 1.0f : -1.0f);
        float2 fdir = horde_safe_norm2(to_p * 0.55f + tang * 0.85f, to_p);
        float  spd  = mix(spec.speed_min, spec.speed_max, u_scale);
        init_vel = float3(fdir.x * spd, (init_state == AI_STATE_SPAWN_DROP) ? -4.5f : 0.0f, fdir.y * spd);
    } else {
        /* Scenic ground/hovering wave with deterministic SDF/pond/player rejection. */
        uint h_try = h2 ^ 0xA5A5A5A5u;
        float final_h = 0.0f;
        for (uint attempt = 0u; attempt < 8u; ++attempt) {
            float ta = (attempt == 0u) ? u_a : horde_u01(h_try);
            h_try = horde_pcg_hash(h_try + 17u);
            float tb = (attempt == 0u) ? u_b : horde_u01(h_try);
            h_try = horde_pcg_hash(h_try + 31u);

            if (arch == HORDE_ARCH_COLOSSUS) {
                /* Frame the stone arch and mid-far valley ridges. */
                float ang = (ta * 2.0f - 1.0f) * 1.05f;
                float dst = 38.0f + tb * 54.0f;
                xz = float2(player_xz.x + sin(ang) * dst, player_xz.y - cos(ang) * dst);
            } else if (u_band < 0.36f) {
                /* Stream 1: Stone Arch Surge pouring through (0, -48). */
                float z = mix(-108.0f, -6.0f, pow(tb, 0.85f));
                float dz_arch = abs(z - kArchZ);
                float half_w = (z < kArchZ)
                             ? (3.2f + dz_arch * mix(0.65f, 1.05f, crowd_t))
                             : (2.4f + dz_arch * mix(0.55f, 0.90f, crowd_t));
                /* Bias slightly east near the pond (-11, -6) to follow the ochre path. */
                float path_cx = (z > -38.0f) ? 6.5f * clamp((z + 38.0f) / 32.0f, 0.0f, 1.0f) : 0.0f;
                float s = (ta * 2.0f - 1.0f);
                xz = float2(kArchX + path_cx + s * half_w, z);
            } else if (u_band < 0.66f) {
                /* Stream 2: Twin East & West Valley Ridge crescent horns. */
                float side = (ta < 0.5f) ? -1.0f : 1.0f;
                float frac = (ta < 0.5f) ? (ta * 2.0f) : ((ta - 0.5f) * 2.0f);
                float z = mix(-96.0f, mix(26.0f, 68.0f, crowd_t), tb);
                float x = side * mix(16.0f, 102.0f, sqrt(frac));
                xz = float2(x, z);
            } else if (u_band < 0.88f) {
                /* Stream 3: Broad front amphitheater wave for immediate archery. */
                float spread = mix(1.22f, 2.35f, crowd_t); /* rad from -Z */
                float ang = (ta * 2.0f - 1.0f) * spread;
                float dst = mix(22.0f, 108.0f, sqrt(tb));
                xz = float2(player_xz.x + sin(ang) * dst, player_xz.y - cos(ang) * dst);
            } else {
                /* Stream 4: Orrery sky-drop ring & outer valley rim. */
                float ang = (ta * 2.0f - 1.0f) * mix(1.55f, HORDE_PI, crowd_t);
                float dst = mix(42.0f, 112.0f, sqrt(tb));
                if (u_band > 0.965f && arch <= HORDE_ARCH_STALKER) {
                    float oa = ta * HORDE_TWO_PI;
                    float orad = 10.0f + tb * 26.0f;
                    xz = float2(orr.x + cos(oa) * orad, orr.z + sin(oa) * orad);
                    init_state = AI_STATE_MARCH;
                } else {
                    xz = float2(sin(ang) * dst, -cos(ang) * dst);
                }
            }

            /* Keep inside scenic walkable valley & lower foothills (r <= 112 m). */
            float rl = length(xz);
            if (rl > kSeedMaxRadius) {
                xz *= (kSeedMaxRadius / rl);
            }

            /* Push outside 18 m player safety bubble. */
            float2 dp = xz - player_xz;
            float  dl = length(dp);
            float  min_p = kSpawnMinDist + r + 0.5f;
            if (dl < min_p) {
                xz = player_xz + horde_safe_norm2(dp, float2(0.0f, -1.0f)) * min_p;
            }

            /* Exact terrain_sdf obstacle/platform & pond push-out (never spawn inside r + 0.8 m). */
            float4 ts = terrain_sdf.sample(linear_clamp, horde_world_to_uv(xz), level(0.0f));
            float need_sdf = r + 0.8f;
            for (uint it = 0u; it < 3u && ts.y < need_sdf; ++it) {
                float2 g = float2(ts.z, ts.w);
                float2 gn = (dot(g, g) > 1e-6f)
                          ? normalize(g)
                          : horde_safe_norm2(xz - player_xz, float2(1.0f, 0.0f));
                xz += gn * (need_sdf - ts.y + 0.25f);
                xz = clamp(xz, float2(-120.0f), float2(120.0f));
                ts = terrain_sdf.sample(linear_clamp, horde_world_to_uv(xz), level(0.0f));
            }
            if (ts.x < frame.water_y - 0.05f) {
                float2 from_pond = horde_safe_norm2(xz - float2(kPondX, kPondZ), float2(1.0f, 0.0f));
                xz += from_pond * 8.0f;
                ts = terrain_sdf.sample(linear_clamp, horde_world_to_uv(xz), level(0.0f));
            }

            xz = clamp(xz, float2(-120.0f), float2(120.0f));
            dp = xz - player_xz;
            dl = length(dp);
            final_h = ts.x;

            /* Reject steep outer cliffs & high peaks (r <= 112 m, ground_h <= 20 m). */
            const float se = 1.5f;
            float hx = terrain_sdf.sample(linear_clamp, horde_world_to_uv(xz + float2(se, 0.0f)), level(0.0f)).x
                     - terrain_sdf.sample(linear_clamp, horde_world_to_uv(xz - float2(se, 0.0f)), level(0.0f)).x;
            float hz = terrain_sdf.sample(linear_clamp, horde_world_to_uv(xz + float2(0.0f, se)), level(0.0f)).x
                     - terrain_sdf.sample(linear_clamp, horde_world_to_uv(xz - float2(0.0f, se)), level(0.0f)).x;
            float slope = length(float2(hx, hz)) * (0.5f / se);

            bool ok_sdf   = (ts.y >= need_sdf);
            bool ok_water = (ts.x >= frame.water_y - 0.05f);
            bool ok_play  = (dl >= kSpawnMinDist + r);
            bool ok_elev  = (ts.x <= kSeedMaxHeight) && (slope <= kSeedMaxSlope) && (length(xz) <= kSeedMaxRadius);
            if (ok_sdf && ok_water && ok_play && ok_elev) {
                break;
            }
        }

        /* Pull any stubborn cliff/rim fallback inward toward the walkable valley floor. */
        {
            const float2 valley_c = float2(0.0f, -24.0f);
            float rl_f = length(xz);
            if (rl_f > kSeedMaxRadius) {
                xz *= (kSeedMaxRadius / rl_f);
            }
            float4 ts_e = terrain_sdf.sample(linear_clamp, horde_world_to_uv(xz), level(0.0f));
            for (uint it = 0u; it < 5u && (ts_e.x > kSeedMaxHeight || length(xz) > kSeedMaxRadius); ++it) {
                xz = mix(valley_c, xz, 0.78f);
                ts_e = terrain_sdf.sample(linear_clamp, horde_world_to_uv(xz), level(0.0f));
            }
        }

        /* Final hard clamp against player bubble, platform/obstacle SDF, and valley boundary. */
        float2 dp = xz - player_xz;
        float  dl = length(dp);
        if (dl < kSpawnMinDist + r) {
            xz = player_xz + horde_safe_norm2(dp, float2(0.0f, -1.0f)) * (kSpawnMinDist + r + 0.5f);
            float rl_p = length(xz);
            if (rl_p > kSeedMaxRadius) xz *= (kSeedMaxRadius / rl_p);
        }
        {
            float  need_sdf = r + 0.8f;
            float4 ts_f = terrain_sdf.sample(linear_clamp, horde_world_to_uv(xz), level(0.0f));
            for (uint it = 0u; it < 3u && ts_f.y < need_sdf; ++it) {
                float2 g = float2(ts_f.z, ts_f.w);
                float2 gn = (dot(g, g) > 1e-6f)
                          ? normalize(g)
                          : horde_safe_norm2(xz - player_xz, float2(1.0f, 0.0f));
                xz += gn * (need_sdf - ts_f.y + 0.20f);
                float rl_s = length(xz);
                if (rl_s > kSeedMaxRadius) xz *= (kSeedMaxRadius / rl_s);
                ts_f = terrain_sdf.sample(linear_clamp, horde_world_to_uv(xz), level(0.0f));
            }
            final_h = ts_f.x;
        }

        y = (arch == HORDE_ARCH_RIFT_ARCHON)
          ? (final_h + mix(2.4f, 6.2f, u_scale))
          : (final_h + horde_effective_hover_y(arch, spec));
        if (init_state == AI_STATE_SPAWN_DROP) {
            y = final_h + 14.0f + u_b * 14.0f;
            init_vel = float3(0.0f, -2.0f, 0.0f);
        }
    }

    float2 face = (length_squared(init_vel.xz) > 0.25f)
                ? init_vel.xz
                : (player_xz - xz);
    float yaw = atan2(face.x, face.y);
    uint squad_id = (idx >> 6u) & (HORDE_MAX_SQUADS - 1u);

    cull[slot].pos_r = float4(xz.x, y, xz.y, r);

    HordeVisUnpacked u;
    u.yaw        = yaw;
    u.pitch      = 0.0f;
    u.scale      = scale;
    u.flags      = (spec.is_flying != 0u) ? HORDE_VIS_FLYING : 0u;
    u.phase      = horde_u01(h1 ^ h2) * HORDE_TWO_PI;
    u.speed      = length(init_vel);
    u.state      = init_state;
    u.arch       = arch;
    u.lod        = 0u;
    u.part_mask  = 0xFFu;
    u.hit_tick   = 0u;
    u.hit_kind   = HORDE_HIT_KIND_NONE;
    u.tint_seed  = h0 & 0x3FFu;
    u.death_tick = 0u;
    u.fuse_ticks = 0u;
    u.chain_gen  = 0u;
    u.squad_lo   = squad_id & 0xFu;
    vis[slot]    = horde_pack_vis16(u);

    EnemyVel16 ev;
    ev.vel_disp  = horde_pack_vel_disp(init_vel);
    ev.ai_bits   = horde_pack_ai_bits(init_state, 0u, arch, 0u, idx & 0x3Fu, squad_id, 0u);
    ev.ai_timers = horde_pack_ai_timers(uint(kFsmDurTicks[init_state]) + (h3 & 31u), h2 & 63u);
    vel[slot]    = ev;

    atomic_store_explicit(&hp[slot], spec.hp, memory_order_relaxed);
    gen[slot] = (forced_gen != 0u) ? forced_gen : horde_next_gen(gen[slot]);
}

inline void horde_seed_one_ally(
    uint slot,
    uint ally_idx,
    uint ally_count,
    uint base_seed,
    constant HordeFrameGpu &frame,
    constant HordeArchSpec *arch_specs,
    texture2d<float> terrain_sdf,
    sampler linear_clamp,
    device EnemyCull16 *cull,
    device EnemyVis16 *vis,
    device EnemyVel16 *vel,
    device atomic_int *hp,
    device uint *gen
) {
    uint h0 = horde_pcg_hash((ally_idx + 0x517CC1B7u) ^ base_seed);
    uint h1 = horde_pcg_hash(h0 + 0x9E3779B9u);
    uint h2 = horde_pcg_hash(h1 + 0x85EBCA6Bu);
    uint h3 = horde_pcg_hash(h2 + 0xC2B2AE35u);

    float u_arch  = horde_u01(h0);
    float u_x     = horde_u01(h1);
    float u_z     = horde_u01(h2);
    float u_scale = horde_u01(h3);

    /* ~65% Dawn Sentinel (5), ~35% Dawn Stag (6). */
    uint arch = (u_arch < 0.65f) ? HORDE_ARCH_DAWN_SENTINEL : HORDE_ARCH_DAWN_STAG;
    HordeArchSpec spec = arch_specs[arch];
    float scale = (arch == HORDE_ARCH_DAWN_STAG)
                ? (0.98f + 0.16f * u_scale)
                : (0.92f + 0.16f * u_scale);
    float r = spec.radius * scale;

    /* Heroic sweeping crescent battle-line in southern/mid meadow (z in [4, 28]),
     * flanking the player and facing north (-Z) toward the surging Rift horde. */
    float span_t = clamp(float(ally_count) / 2400.0f, 0.0f, 1.0f);
    float half_w = mix(18.0f, 54.0f, sqrt(span_t));
    float2 player_xz = float2(frame.player_x, frame.player_z);

    float s   = u_x * 2.0f - 1.0f; /* [-1, 1] */
    float z_t = u_z;
    /* Dawn Stags: ~40% charge in the central front vanguard right alongside Sentinels
     * (so ground-level clash views are packed with radiant antlers), and ~60% sweep
     * the left/right cavalry flanks in a forward-leaning crescent. */
    if (arch == HORDE_ARCH_DAWN_STAG) {
        float u_role = (u_arch - 0.65f) * (1.0f / 0.35f);
        if (u_role < 0.40f) {
            s   = s * 0.55f;
            z_t = u_z * 0.72f;
        } else {
            s   = (s >= 0.0f ? 1.0f : -1.0f) * mix(0.32f, 1.0f, abs(s));
            z_t = u_z * 0.88f;
        }
    }
    float x = s * half_w;
    float arc_z = (1.0f - s * s) * 4.5f;
    float z = clamp(mix(4.0f, 23.5f, z_t) + arc_z, 4.0f, 28.0f);
    float2 xz = float2(x, z);

    /* Keep a comfortable clear bubble immediately around the player. */
    float2 dp = xz - player_xz;
    float  dl = length(dp);
    float  min_p = 4.5f + r;
    if (dl < min_p) {
        float2 side_dir = (dp.x >= 0.0f) ? float2(1.0f, 0.0f) : float2(-1.0f, 0.0f);
        xz = player_xz + horde_safe_norm2(dp, side_dir) * min_p;
        xz.y = clamp(xz.y, 4.0f, 28.0f);
    }

    /* Push clear of pond & terrain_sdf platforms/obstacles. */
    float need_sdf = r + 0.85f;
    float4 ts = terrain_sdf.sample(linear_clamp, horde_world_to_uv(xz), level(0.0f));
    for (uint it = 0u; it < 4u; ++it) {
        bool moved = false;
        if (ts.y < need_sdf) {
            float2 g = float2(ts.z, ts.w);
            float2 gn = (dot(g, g) > 1e-6f) ? normalize(g) : float2((xz.x >= 0.0f) ? 1.0f : -1.0f, 0.0f);
            xz += gn * (need_sdf - ts.y + 0.30f);
            moved = true;
        }
        if (ts.x < frame.water_y + 0.05f || length(xz - float2(kPondX, kPondZ)) < 11.5f) {
            float2 fp = horde_safe_norm2(xz - float2(kPondX, kPondZ), float2(1.0f, 0.5f));
            xz += fp * 6.5f;
            moved = true;
        }
        if (!moved) break;
        xz.x = clamp(xz.x, -90.0f, 90.0f);
        xz.y = clamp(xz.y, 4.0f, 28.0f);
        ts = terrain_sdf.sample(linear_clamp, horde_world_to_uv(xz), level(0.0f));
    }

    float yaw = HORDE_PI; /* +Z local forward rotated to face north (-Z) */
    uint squad_id = (ally_idx >> 6u) & (HORDE_MAX_SQUADS - 1u);

    cull[slot].pos_r = float4(xz.x, ts.x, xz.y, r);

    HordeVisUnpacked u;
    u.yaw        = yaw;
    u.pitch      = 0.0f;
    u.scale      = scale;
    u.flags      = 0u;
    u.phase      = horde_u01(h1 ^ h2) * HORDE_TWO_PI;
    u.speed      = 0.0f;
    u.state      = AI_STATE_MARCH;
    u.arch       = arch;
    u.lod        = 0u;
    u.part_mask  = 0xFFu;
    u.hit_tick   = 0u;
    u.hit_kind   = HORDE_HIT_KIND_NONE;
    u.tint_seed  = h0 & 0x3FFu;
    u.death_tick = 0u;
    u.fuse_ticks = 0u;
    u.chain_gen  = 0u;
    u.squad_lo   = squad_id & 0xFu;
    u.status     = HORDE_STATUS_NONE;
    vis[slot]    = horde_pack_vis16(u);

    EnemyVel16 ev;
    ev.vel_disp  = half4(0.0h);
    ev.ai_bits   = horde_pack_ai_bits(AI_STATE_MARCH, 0u, arch, 0u, ally_idx & 0x3Fu, squad_id, 0u);
    ev.ai_timers = horde_pack_ai_timers(uint(kFsmDurTicks[AI_STATE_MARCH]) + (h3 & 31u), slot % 39u);
    vel[slot]    = ev;

    atomic_store_explicit(&hp[slot], spec.hp, memory_order_relaxed);
    gen[slot] = horde_next_gen(gen[slot]);
}

kernel void horde_bulk_seed(
    constant HordeFrameGpu    &frame       [[buffer(0)]],
    constant HordeBatchHeader &batch_hdr   [[buffer(1)]],
    constant HordeArchSpec    *arch_specs  [[buffer(2)]],
    device   EnemyCull16      *cull        [[buffer(3)]],
    device   EnemyVis16       *vis         [[buffer(4)]],
    device   EnemyVel16       *vel         [[buffer(5)]],
    device   atomic_int       *hp          [[buffer(6)]],
    device   uint             *gen         [[buffer(7)]],
    texture2d<float>           terrain_sdf [[texture(0)]],
    sampler                    linear_clamp [[sampler(0)]],
    uint gid [[thread_position_in_grid]]
) {
    uint cap = (batch_hdr.active_cap > 0u) ? batch_hdr.active_cap : frame.active_cap;
    if (gid >= cap) return;

    bool do_clear        = (batch_hdr.flags & HORDE_BATCH_CLEAR_ALL)    != 0u;
    bool do_seed         = (batch_hdr.flags & HORDE_BATCH_BULK_SEED)    != 0u;
    bool do_spawn_allies = (batch_hdr.flags & HORDE_BATCH_SPAWN_ALLIES) != 0u;
    /* Seed full target_count in parallel when CPU also emits a vanguard prefix (0..vanguard-1). */
    uint want_rift = max(batch_hdr.bulk_seed_count, batch_hdr.target_count);
    uint rift_cnt  = min(want_rift, cap);
    uint ally_cnt  = (do_seed || do_spawn_allies)
                   ? min(batch_hdr.bulk_ally_count, cap - rift_cnt)
                   : 0u;
    uint base_seed = batch_hdr.seed ^ frame.seed ^ 0x9E3779B9u;

    if (do_seed && gid < rift_cnt) {
        horde_seed_one_enemy(
            gid, gid, rift_cnt, base_seed, 0u,
            frame, arch_specs, terrain_sdf, linear_clamp,
            cull, vis, vel, hp, gen
        );
    } else if ((do_seed || do_spawn_allies) && gid >= rift_cnt && gid < rift_cnt + ally_cnt) {
        horde_seed_one_ally(
            gid, gid - rift_cnt, ally_cnt, base_seed ^ 0xD1B54A35u,
            frame, arch_specs, terrain_sdf, linear_clamp,
            cull, vis, vel, hp, gen
        );
    } else if (do_clear || do_seed) {
        horde_clear_slot(gid, cull, vis, vel, hp, gen, true);
    } else if (do_spawn_allies && gid >= rift_cnt + ally_cnt) {
        /* Clear stale trailing ally slots when shrinking/toggling off allies. */
        if (cull[gid].pos_r.w > 0.0f && horde_is_ally(horde_vis_arch(vis[gid]))) {
            horde_clear_slot(gid, cull, vis, vel, hp, gen, true);
        }
    }
}

/* -------------------------------------------------------------------------- */
/* 4. horde_apply_deltas (ceil(delta_count/64) TGs x 64 threads)              */
/* -------------------------------------------------------------------------- */

kernel void horde_apply_deltas(
    constant HordeFrameGpu         &frame        [[buffer(0)]],
    constant HordeBatchHeader      &batch_hdr    [[buffer(1)]],
    device const HordeDeltaCmd     *deltas       [[buffer(2)]],
    constant HordeArchSpec         *arch_specs   [[buffer(3)]],
    device   EnemyCull16           *cull         [[buffer(4)]],
    device   EnemyVis16            *vis          [[buffer(5)]],
    device   EnemyVel16            *vel          [[buffer(6)]],
    device   atomic_int            *hp           [[buffer(7)]],
    device   uint                  *gen          [[buffer(8)]],
    device   BowDeathEvent         *death_events [[buffer(9)]],
    device   HordeDeathCountHeader &death_cnt    [[buffer(10)]],
    texture2d<float>                terrain_sdf  [[texture(0)]],
    sampler                         linear_clamp [[sampler(0)]],
    uint gid [[thread_position_in_grid]]
) {
    uint dcnt = min(batch_hdr.delta_count, HORDE_MAX_DELTAS);
    uint cap  = (batch_hdr.active_cap > 0u) ? batch_hdr.active_cap : frame.active_cap;

    bool emit_death = false;
    BowDeathEvent dev = {};

    if (gid < dcnt) {
        HordeDeltaCmd cmd = deltas[gid];
        uint slot = cmd.slot;

        switch (cmd.op) {
            case DELTA_OP_SPAWN: {
                if (slot < cap) {
                    uint arch     = min(cmd.arg & 0x7u, HORDE_ARCH_COUNT - 1u);
                    uint squad    = (cmd.arg >> 3u) & 0x3Fu;
                    uint state    = (cmd.arg >> 9u) & 0xFu;
                    uint scale_q8 = (cmd.arg >> 13u) & 0xFFu;
                    uint seed11   = (cmd.arg >> 21u) & 0x7FFu;
                    if (state == AI_STATE_DEAD) state = AI_STATE_MARCH;

                    HordeArchSpec spec = arch_specs[arch];
                    float scale = (scale_q8 == 0u)
                                ? 1.0f
                                : clamp(float(scale_q8) * (1.0f / 128.0f), 0.25f, 2.5f);
                    float py = cmd.py;
                    if (py < -999.0f) {
                        float4 ts = terrain_sdf.sample(
                            linear_clamp, horde_world_to_uv(float2(cmd.px, cmd.pz)), level(0.0f));
                        py = ts.x + horde_effective_hover_y(arch, spec);
                    }

                    cull[slot].pos_r = float4(cmd.px, py, cmd.pz, spec.radius * scale);

                    HordeVisUnpacked u;
                    u.yaw        = cmd.pw;
                    u.pitch      = 0.0f;
                    u.scale      = scale;
                    u.flags      = (spec.is_flying != 0u) ? HORDE_VIS_FLYING : 0u;
                    u.phase      = float(seed11 & 0x3FFu) * (HORDE_TWO_PI / 1024.0f);
                    u.speed      = 0.0f;
                    u.state      = state;
                    u.arch       = arch;
                    u.lod        = 0u;
                    u.part_mask  = 0xFFu;
                    u.hit_tick   = 0u;
                    u.hit_kind   = HORDE_HIT_KIND_NONE;
                    u.tint_seed  = seed11 & 0x3FFu;
                    u.death_tick = 0u;
                    u.fuse_ticks = 0u;
                    u.chain_gen  = 0u;
                    u.squad_lo   = squad & 0xFu;
                    vis[slot]    = horde_pack_vis16(u);

                    EnemyVel16 ev;
                    ev.vel_disp  = half4(0.0h);
                    ev.ai_bits   = horde_pack_ai_bits(state, 0u, arch, 0u, slot & 0x3Fu, squad, 0u);
                    ev.ai_timers = horde_pack_ai_timers(uint(kFsmDurTicks[state]), 0u);
                    vel[slot]    = ev;

                    atomic_store_explicit(&hp[slot], spec.hp, memory_order_relaxed);
                    gen[slot] = (cmd.gen != 0u) ? cmd.gen : horde_next_gen(gen[slot]);
                }
                break;
            }
            case DELTA_OP_KILL: {
                if (slot < cap && (cmd.gen == 0u || gen[slot] == cmd.gen)) {
                    int prev = atomic_exchange_explicit(&hp[slot], 0, memory_order_relaxed);
                    if (prev > 0) {
                        uint cause    = cmd.arg & 0xFu;
                        if (cause == DEATH_CAUSE_NONE) cause = DEATH_CAUSE_CPU;
                        bool emit_vfx = ((cmd.arg >> 4u) & 0x1u) != 0u;
                        float4 pr = cull[slot].pos_r;
                        HordeVisUnpacked u = horde_unpack_vis16(vis[slot]);
                        HordeArchSpec spec = arch_specs[u.arch];
                        if (emit_vfx && pr.w > 0.0f) {
                            u.state      = AI_STATE_DYING;
                            u.flags     |= HORDE_VIS_DYING;
                            u.death_tick = frame.tick & 0xFFFFu;
                            vis[slot]    = horde_pack_vis16(u);
                            dev = horde_make_death_event(
                                frame, slot, u.arch, cause, u.chain_gen,
                                pr.xyz, pr.w, spec.height * u.scale,
                                float3(cmd.px, cmd.py, cmd.pz),
                                (cmd.pw > 0.0f) ? cmd.pw : 1.0f
                            );
                            emit_death = true;
                        } else {
                            horde_clear_slot(slot, cull, vis, vel, hp, gen, false);
                        }
                    }
                }
                break;
            }
            case DELTA_OP_DMG: {
                if (slot < cap && (cmd.gen == 0u || gen[slot] == cmd.gen)) {
                    int  dmg     = int(cmd.arg & 0xFFFFu);
                    uint cause   = (cmd.arg >> 16u) & 0xFu;
                    uint is_crit = (cmd.arg >> 20u) & 0x1u;
                    if (cause == DEATH_CAUSE_NONE) cause = DEATH_CAUSE_CPU;
                    if (dmg > 0 && atomic_load_explicit(&hp[slot], memory_order_relaxed) > 0) {
                        int prev = atomic_fetch_sub_explicit(&hp[slot], dmg, memory_order_relaxed);
                        if (prev > 0) {
                            float4 pr = cull[slot].pos_r;
                            HordeVisUnpacked u = horde_unpack_vis16(vis[slot]);
                            HordeArchSpec spec = arch_specs[u.arch];
                            float3 imp = float3(cmd.px, cmd.py, cmd.pz);
                            float3 v3  = float3(vel[slot].vel_disp.xyz) + imp * spec.mass_inv;
                            vel[slot].vel_disp = horde_pack_vel_disp(v3);
                            vel[slot].ai_bits |= (kAiFlagStimDirty << 24u);
                            u.hit_tick = frame.tick & 0xFFFu;
                            u.hit_kind = (is_crit != 0u) ? HORDE_HIT_KIND_CRIT : HORDE_HIT_KIND_BODY;
                            if (prev - dmg <= 0) {
                                u.state      = AI_STATE_DYING;
                                u.flags     |= HORDE_VIS_DYING;
                                u.death_tick = frame.tick & 0xFFFFu;
                                dev = horde_make_death_event(
                                    frame, slot, u.arch, cause, u.chain_gen,
                                    pr.xyz, pr.w, spec.height * u.scale,
                                    imp, (is_crit != 0u) ? 1.8f : 1.0f
                                );
                                emit_death = true;
                            }
                            vis[slot] = horde_pack_vis16(u);
                        }
                    }
                }
                break;
            }
            case DELTA_OP_IMPULSE: {
                if (slot < cap && (cmd.gen == 0u || gen[slot] == cmd.gen) && cull[slot].pos_r.w > 0.0f) {
                    float3 v3 = float3(vel[slot].vel_disp.xyz) + float3(cmd.px, cmd.py, cmd.pz);
                    vel[slot].vel_disp = horde_pack_vel_disp(v3);
                    uint bits = vel[slot].ai_bits | (kAiFlagStimDirty << 24u);
                    HordeVisUnpacked u = horde_unpack_vis16(vis[slot]);
                    if ((cmd.arg & 1u) != 0u && u.state < AI_STATE_FUSE) {
                        u.state = AI_STATE_AIRBORNE;
                        bits = (bits & ~0xFu) | AI_STATE_AIRBORNE;
                        vel[slot].ai_timers = horde_pack_ai_timers(kFsmDurTicks[AI_STATE_AIRBORNE],
                                                                   vel[slot].ai_timers >> 16u);
                        vis[slot] = horde_pack_vis16(u);
                    } else if (cmd.pw > 0.5f && u.state < AI_STATE_FUSE) {
                        u.state = AI_STATE_STAGGER;
                        bits = (bits & ~0xFu) | AI_STATE_STAGGER;
                        vel[slot].ai_timers = horde_pack_ai_timers(uint(min(cmd.pw, 65535.0f)),
                                                                   vel[slot].ai_timers >> 16u);
                        vis[slot] = horde_pack_vis16(u);
                    }
                    vel[slot].ai_bits = bits;
                }
                break;
            }
            case DELTA_OP_META: {
                if (slot < cap && (cmd.gen == 0u || gen[slot] == cmd.gen) && cull[slot].pos_r.w > 0.0f) {
                    uint new_state = cmd.arg & 0xFu;
                    uint new_squad = (cmd.arg >> 4u) & 0x3Fu;
                    uint new_pmask = (cmd.arg >> 10u) & 0xFFu;
                    uint mask_bits = (cmd.arg >> 18u) & 0x3FFFu;
                    if (mask_bits == 0u) mask_bits = 0x7u;

                    HordeVisUnpacked u = horde_unpack_vis16(vis[slot]);
                    uint bits = vel[slot].ai_bits;
                    if ((mask_bits & 1u) != 0u) {
                        u.state = new_state;
                        bits = (bits & ~0xFu) | new_state;
                    }
                    if ((mask_bits & 2u) != 0u) {
                        u.squad_lo = new_squad & 0xFu;
                        bits = (bits & ~(0x3Fu << 18u)) | (new_squad << 18u);
                    }
                    if ((mask_bits & 4u) != 0u) {
                        u.part_mask = new_pmask;
                    }
                    if ((mask_bits & 8u) != 0u) {
                        u.yaw = cmd.px;
                    }
                    if ((mask_bits & 16u) != 0u && cmd.py >= 0.0f) {
                        float3 v3 = float3(vel[slot].vel_disp.xyz) * cmd.py;
                        vel[slot].vel_disp = horde_pack_vel_disp(v3);
                    }
                    vis[slot] = horde_pack_vis16(u);
                    vel[slot].ai_bits = bits | (kAiFlagStimDirty << 24u);
                }
                break;
            }
            case DELTA_OP_TELEPORT: {
                if (slot < cap && (cmd.gen == 0u || gen[slot] == cmd.gen) && cull[slot].pos_r.w > 0.0f) {
                    HordeVisUnpacked u = horde_unpack_vis16(vis[slot]);
                    float py = cmd.py;
                    if (py < -999.0f) {
                        float4 ts = terrain_sdf.sample(
                            linear_clamp, horde_world_to_uv(float2(cmd.px, cmd.pz)), level(0.0f));
                        py = ts.x + horde_effective_hover_y(u.arch, arch_specs[u.arch]);
                    }
                    cull[slot].pos_r.xyz = float3(cmd.px, py, cmd.pz);
                    u.yaw = cmd.pw;
                    if ((cmd.arg & 1u) != 0u) {
                        vel[slot].vel_disp = half4(0.0h);
                        u.speed = 0.0f;
                    }
                    vis[slot] = horde_pack_vis16(u);
                }
                break;
            }
            case DELTA_OP_CLEAR_ALL: {
                /* Skip if horde_bulk_seed already cleared in parallel (avoids racing DELTA_OP_SPAWN). */
                if ((batch_hdr.flags & HORDE_BATCH_CLEAR_ALL) == 0u) {
                    for (uint s = 0u; s < cap; ++s) {
                        horde_clear_slot(s, cull, vis, vel, hp, gen, false);
                    }
                }
                break;
            }
            case DELTA_OP_BULK_SEED: {
                /* Skip if horde_bulk_seed already seeded in parallel (avoids race & serial stall). */
                if ((batch_hdr.flags & HORDE_BATCH_BULK_SEED) == 0u) {
                    uint end_s = min(slot + cmd.arg, cap);
                    uint bseed = batch_hdr.seed ^ frame.seed ^ horde_pcg_hash(gid + 1u);
                    for (uint s = slot; s < end_s; ++s) {
                        horde_seed_one_enemy(
                            s, s - slot, max(cmd.arg, 1u), bseed, cmd.gen,
                            frame, arch_specs, terrain_sdf, linear_clamp,
                            cull, vis, vel, hp, gen
                        );
                    }
                }
                break;
            }
            default:
                break;
        }
    }

    (void)horde_emit_death_simd(emit_death, dev, death_events, death_cnt);
}

/* -------------------------------------------------------------------------- */
/* 5. horde_hgrid_count (ceil(active_cap/256) TGs x 256 threads)              */
/* -------------------------------------------------------------------------- */

kernel void horde_hgrid_count(
    constant HordeFrameGpu     &frame       [[buffer(0)]],
    constant HordeArchSpec     *arch_specs  [[buffer(1)]],
    device const EnemyCull16   *cull        [[buffer(2)]],
    device const EnemyVis16    *vis         [[buffer(3)]],
    device   uint              *ent_cell    [[buffer(4)]],
    device   atomic_uint       *cell_counts [[buffer(5)]],
    device   HordeMacroCell    *macro_cells [[buffer(6)]],
    uint gid [[thread_position_in_grid]]
) {
    if (gid >= frame.active_cap) return;

    float4 pr = cull[gid].pos_r;
    if (pr.w <= 0.0f) {
        ent_cell[gid] = HORDE_SLOT_NIL;
        return;
    }

    EnemyVis16 v = vis[gid];
    if (horde_vis_is_dying(v) || horde_vis_state(v) == AI_STATE_DEAD) {
        ent_cell[gid] = HORDE_SLOT_NIL;
        return;
    }

    uint arch = horde_vis_arch(v);
    HordeArchSpec spec = arch_specs[arch];
    uint tier = min(spec.hgrid_tier, HGRID_TIER_COUNT - 1u);
    uint cell = horde_cell_index(pr.xyz, tier);

    ent_cell[gid] = cell;
    atomic_fetch_add_explicit(&cell_counts[cell], 1u, memory_order_relaxed);

    /* Populate 8 m 2.5D macro-cell for long-ray DDA. */
    uint  mc    = horde_macro_cell_index(pr.xz);
    float scale = max(float((v.rot_scale >> 20u) & 0x3FFu) * (4.0f / 1023.0f), 0.5f);
    int   y0    = int(floor((pr.y - 0.5f) * 1000.0f));
    int   y1    = int(ceil((pr.y + spec.height * scale * 1.45f + 0.5f) * 1000.0f));
    atomic_fetch_min_explicit(&macro_cells[mc].min_y_mm, y0, memory_order_relaxed);
    atomic_fetch_max_explicit(&macro_cells[mc].max_y_mm, y1, memory_order_relaxed);
    atomic_fetch_add_explicit(&macro_cells[mc].count,    1u, memory_order_relaxed);
    atomic_fetch_or_explicit(&macro_cells[mc].tier_mask, (1u << tier), memory_order_relaxed);
}

/* -------------------------------------------------------------------------- */
/* 6–8. 2-Level Reduce-then-Scan Prefix Sum (145 * 1024 == 148,480 exact)     */
/* -------------------------------------------------------------------------- */

kernel void horde_hgrid_scan_blocks(
    device const uint *cell_counts [[buffer(0)]],
    device       uint *cell_starts [[buffer(1)]],
    device       uint *block_sums  [[buffer(2)]],
    uint tgid [[threadgroup_position_in_grid]],
    uint tid  [[thread_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]],
    uint sgid [[simdgroup_index_in_threadgroup]]
) {
    if (tgid >= HGRID_SCAN_BLOCKS) return;

    threadgroup uint sg_sums[8]; /* 256 / 32 = 8 SIMD-groups */

    uint base = tgid * HGRID_SCAN_BLOCK_ELEMS + tid * HGRID_SCAN_ITEMS_PER_THR;
    uint v0 = cell_counts[base + 0u];
    uint v1 = cell_counts[base + 1u];
    uint v2 = cell_counts[base + 2u];
    uint v3 = cell_counts[base + 3u];

    uint tsum    = v0 + v1 + v2 + v3;
    uint sg_excl = simd_prefix_exclusive_sum(tsum);
    uint sg_tot  = simd_sum(tsum);
    if (lane == 0u) {
        sg_sums[sgid] = sg_tot;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (sgid == 0u) {
        uint s      = (lane < 8u) ? sg_sums[lane] : 0u;
        uint s_excl = simd_prefix_exclusive_sum(s);
        uint b_tot  = simd_sum(s);
        if (lane < 8u) sg_sums[lane] = s_excl;
        if (lane == 0u) block_sums[tgid] = b_tot;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    uint off = sg_sums[sgid] + sg_excl;
    cell_starts[base + 0u] = off;
    cell_starts[base + 1u] = off + v0;
    cell_starts[base + 2u] = off + v0 + v1;
    cell_starts[base + 3u] = off + v0 + v1 + v2;
}

kernel void horde_hgrid_scan_spine(
    device uint *block_sums [[buffer(0)]],
    uint tid  [[thread_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]],
    uint sgid [[simdgroup_index_in_threadgroup]]
) {
    threadgroup uint sg_sums[8];

    uint v       = (tid < HGRID_SCAN_BLOCKS) ? block_sums[tid] : 0u;
    uint sg_excl = simd_prefix_exclusive_sum(v);
    uint sg_tot  = simd_sum(v);
    if (lane == 0u) {
        sg_sums[sgid] = sg_tot;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (sgid == 0u) {
        uint s      = (lane < 8u) ? sg_sums[lane] : 0u;
        uint s_excl = simd_prefix_exclusive_sum(s);
        if (lane < 8u) sg_sums[lane] = s_excl;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (tid < HGRID_SCAN_BLOCKS) {
        block_sums[tid] = sg_sums[sgid] + sg_excl;
    }
}

kernel void horde_hgrid_scan_add(
    device       uint        *cell_starts [[buffer(0)]],
    device const uint        *block_sums  [[buffer(1)]],
    device       atomic_uint *cell_cursor [[buffer(2)]],
    uint tgid [[threadgroup_position_in_grid]],
    uint tid  [[thread_index_in_threadgroup]]
) {
    if (tgid >= HGRID_SCAN_BLOCKS) return;

    uint add  = block_sums[tgid];
    uint base = tgid * HGRID_SCAN_BLOCK_ELEMS + tid * HGRID_SCAN_ITEMS_PER_THR;
    for (uint k = 0u; k < HGRID_SCAN_ITEMS_PER_THR; ++k) {
        uint s = cell_starts[base + k] + add;
        cell_starts[base + k] = s;
        atomic_store_explicit(&cell_cursor[base + k], s, memory_order_relaxed);
    }
}

/* -------------------------------------------------------------------------- */
/* 9. horde_hgrid_scatter (ceil(active_cap/256) TGs x 256 threads)            */
/* -------------------------------------------------------------------------- */

kernel void horde_hgrid_scatter(
    constant HordeFrameGpu   &frame        [[buffer(0)]],
    device const EnemyCull16 *cull         [[buffer(1)]],
    device const uint        *ent_cell     [[buffer(2)]],
    device   atomic_uint     *cell_cursor  [[buffer(3)]],
    device   float4          *sorted_pos_r [[buffer(4)]],
    device   uint            *sorted_slot  [[buffer(5)]],
    uint gid [[thread_position_in_grid]]
) {
    if (gid >= frame.active_cap) return;
    uint cell = ent_cell[gid];
    if (cell >= HGRID_TOTAL_CELLS) return;

    uint dst = atomic_fetch_add_explicit(&cell_cursor[cell], 1u, memory_order_relaxed);
    if (dst < frame.active_cap) {
        sorted_pos_r[dst] = cull[gid].pos_r;
        sorted_slot[dst]  = gid;
    }
}

/* -------------------------------------------------------------------------- */
/* 10. horde_step (ceil(active_cap/256) TGs x 256 threads)                    */
/* -------------------------------------------------------------------------- */

inline void horde_tier_2d_params(uint tier, thread uint &off, thread int &dim, thread float &inv_h) {
    if (tier == HGRID_TIER_L0) {
        off = HGRID_L0_OFF; dim = int(HGRID_L0_DIM); inv_h = 1.0f / HGRID_L0_H;
    } else if (tier == HGRID_TIER_L1) {
        off = HGRID_L1_OFF; dim = int(HGRID_L1_DIM); inv_h = 1.0f / HGRID_L1_H;
    } else {
        off = HGRID_L2_OFF; dim = int(HGRID_L2_DIM); inv_h = 1.0f / HGRID_L2_H;
    }
}

inline float2 horde_pbd_separate_2d(
    uint self_slot,
    uint tick,
    uint tier,
    float2 pos_xz,
    float r,
    float seed_ang,
    device const uint   *cell_starts,
    device const uint   *cell_counts,
    device const float4 *sorted_pos_r,
    device const uint   *sorted_slot
) {
    uint  off;
    int   dim;
    float inv_h;
    horde_tier_2d_params(tier, off, dim, inv_h);

    int cx = clamp(int(floor((pos_xz.x + HORDE_WORLD_HALF) * inv_h)), 0, dim - 1);
    int cz = clamp(int(floor((pos_xz.y + HORDE_WORLD_HALF) * inv_h)), 0, dim - 1);

    float2 corr = float2(0.0f);
    uint   hits = 0u;
    uint   checked = 0u;

    for (int dz = -1; dz <= 1 && checked < HORDE_PBD_K_MAX; ++dz) {
        int nz = cz + dz;
        if (nz < 0 || nz >= dim) continue;
        for (int dx = -1; dx <= 1 && checked < HORDE_PBD_K_MAX; ++dx) {
            int nx = cx + dx;
            if (nx < 0 || nx >= dim) continue;
            uint cell = off + uint(nz * dim + nx);
            uint cnt  = cell_counts[cell];
            if (cnt == 0u) continue;
            uint start = cell_starts[cell];
            uint rot   = (self_slot + tick) % cnt;
            uint take  = min(cnt, HORDE_PBD_K_MAX - checked);
            for (uint k = 0u; k < take; ++k) {
                uint idx = start + ((rot + k) % cnt);
                uint o_slot = sorted_slot[idx];
                if (o_slot == self_slot) continue;
                ++checked;
                float4 npr = sorted_pos_r[idx];
                float  md  = r + npr.w;
                float2 d   = pos_xz - npr.xz;
                float  d2  = dot(d, d);
                if (d2 < md * md) {
                    float  dist = sqrt(max(d2, 1e-8f));
                    float2 n    = (dist > 1e-4f) ? (d / dist) : float2(cos(seed_ang), sin(seed_ang));
                    corr += n * (md - dist);
                    ++hits;
                }
            }
        }
    }

    /* Smaller ground enemies also part around Colossi in their L2 cell. */
    if (tier < HGRID_TIER_L2) {
        int l2x = clamp(int(floor((pos_xz.x + HORDE_WORLD_HALF) * (1.0f / HGRID_L2_H))), 0, int(HGRID_L2_DIM) - 1);
        int l2z = clamp(int(floor((pos_xz.y + HORDE_WORLD_HALF) * (1.0f / HGRID_L2_H))), 0, int(HGRID_L2_DIM) - 1);
        uint l2c = HGRID_L2_OFF + uint(l2z * int(HGRID_L2_DIM) + l2x);
        uint cnt = min(cell_counts[l2c], 4u);
        uint start = cell_starts[l2c];
        for (uint k = 0u; k < cnt; ++k) {
            float4 npr = sorted_pos_r[start + k];
            float  md  = r + npr.w;
            float2 d   = pos_xz - npr.xz;
            float  d2  = dot(d, d);
            if (d2 < md * md) {
                float  dist = sqrt(max(d2, 1e-8f));
                float2 n    = (dist > 1e-4f) ? (d / dist) : float2(cos(seed_ang), sin(seed_ang));
                corr += n * (md - dist) * 1.4f;
                ++hits;
            }
        }
    }

    if (hits == 0u) return float2(0.0f);
    corr *= (0.85f / float(hits));
    float max_c = 0.5f * r;
    float cl2   = dot(corr, corr);
    if (cl2 > max_c * max_c) {
        corr *= (max_c * rsqrt(cl2));
    }
    return corr;
}

inline float2 horde_density_grad_push(
    uint tier,
    float2 pos_xz,
    float r,
    float dt,
    device const uint *cell_counts
) {
    uint  off;
    int   dim;
    float inv_h;
    horde_tier_2d_params(tier, off, dim, inv_h);

    int cx = clamp(int(floor((pos_xz.x + HORDE_WORLD_HALF) * inv_h)), 0, dim - 1);
    int cz = clamp(int(floor((pos_xz.y + HORDE_WORLD_HALF) * inv_h)), 0, dim - 1);
    int xm = max(cx - 1, 0), xp = min(cx + 1, dim - 1);
    int zm = max(cz - 1, 0), zp = min(cz + 1, dim - 1);

    float rho_max = (tier == HGRID_TIER_L2) ? 1.0f : 2.0f;
    float c_xm = max(0.0f, float(cell_counts[off + uint(cz * dim + xm)]) - rho_max);
    float c_xp = max(0.0f, float(cell_counts[off + uint(cz * dim + xp)]) - rho_max);
    float c_zm = max(0.0f, float(cell_counts[off + uint(zm * dim + cx)]) - rho_max);
    float c_zp = max(0.0f, float(cell_counts[off + uint(zp * dim + cx)]) - rho_max);

    float2 grad = float2(c_xp - c_xm, c_zp - c_zm) * (0.5f * inv_h);
    float  kappa = 1.65f;
    float2 push  = -kappa * grad * dt;
    float  max_p = 0.35f * r;
    float  pl2   = dot(push, push);
    if (pl2 > max_p * max_p) {
        push *= (max_p * rsqrt(pl2));
    }
    return push;
}

inline void horde_scan_tier_for_foe(
    uint self_slot,
    uint tick,
    uint tier,
    int half_ext,
    int stride,
    bool want_ally,
    float2 pos_xz,
    device const uint       *cell_starts,
    device const uint       *cell_counts,
    device const float4     *sorted_pos_r,
    device const uint       *sorted_slot,
    device const EnemyVis16 *vis,
    device const atomic_int *hp,
    thread uint   &checked,
    uint           max_check,
    thread uint   &best_slot,
    thread float4 &best_pr,
    thread uint   &best_arch,
    thread float  &best_d2
) {
    uint  off;
    int   dim;
    float inv_h;
    horde_tier_2d_params(tier, off, dim, inv_h);
    int cx = clamp(int(floor((pos_xz.x + HORDE_WORLD_HALF) * inv_h)), 0, dim - 1);
    int cz = clamp(int(floor((pos_xz.y + HORDE_WORLD_HALF) * inv_h)), 0, dim - 1);

    for (int dz = -half_ext; dz <= half_ext && checked < max_check; ++dz) {
        int nz = cz + dz * stride;
        if (nz < 0 || nz >= dim) continue;
        for (int dx = -half_ext; dx <= half_ext && checked < max_check; ++dx) {
            int nx = cx + dx * stride;
            if (nx < 0 || nx >= dim) continue;
            uint cell = off + uint(nz * dim + nx);
            uint cnt  = cell_counts[cell];
            if (cnt == 0u) continue;
            uint start = cell_starts[cell];
            uint rot   = (self_slot + tick) % cnt;
            uint take  = min(min(cnt, 4u), max_check - checked);
            for (uint k = 0u; k < take; ++k) {
                uint idx    = start + ((rot + k) % cnt);
                uint o_slot = sorted_slot[idx];
                if (o_slot == self_slot) continue;
                ++checked;
                float4 npr = sorted_pos_r[idx];
                float2 d   = npr.xz - pos_xz;
                float  d2  = dot(d, d);
                if (d2 >= best_d2) continue;
                EnemyVis16 ov = vis[o_slot];
                if (horde_vis_is_dying(ov) || horde_vis_state(ov) == AI_STATE_DEAD) continue;
                uint oa = horde_vis_arch(ov);
                if (horde_is_ally(oa) != want_ally) continue;
                if (atomic_load_explicit(&hp[o_slot], memory_order_relaxed) <= 0) continue;
                best_d2   = d2;
                best_slot = o_slot;
                best_pr   = npr;
                best_arch = oa;
            }
        }
    }
}

inline uint horde_find_nearest_foe(
    uint self_slot,
    uint tick,
    bool want_ally,
    bool wide_scan,
    float2 pos_xz,
    float max_dist,
    device const uint       *cell_starts,
    device const uint       *cell_counts,
    device const float4     *sorted_pos_r,
    device const uint       *sorted_slot,
    device const EnemyVis16 *vis,
    device const atomic_int *hp,
    thread float4 &out_pr,
    thread uint   &out_arch,
    thread float  &out_dist
) {
    uint   best_slot = HORDE_SLOT_NIL;
    float4 best_pr   = float4(0.0f);
    uint   best_arch = 0u;
    float  best_d2   = max_dist * max_dist;
    uint   checked   = 0u;
    const uint kMax  = 16u;

    /* Tight 3x3/5x5 melee-range check first: L1 (2m: Sentinels/Stags/Wendigos/Beetles) & L0 (1m: Wolves/Sentinels). */
    horde_scan_tier_for_foe(self_slot, tick, HGRID_TIER_L1, 1, 1, want_ally, pos_xz,
                            cell_starts, cell_counts, sorted_pos_r, sorted_slot, vis, hp,
                            checked, kMax, best_slot, best_pr, best_arch, best_d2);
    horde_scan_tier_for_foe(self_slot, tick, HGRID_TIER_L0, 2, 1, want_ally, pos_xz,
                            cell_starts, cell_counts, sorted_pos_r, sorted_slot, vis, hp,
                            checked, kMax, best_slot, best_pr, best_arch, best_d2);
    if (!want_ally && checked < kMax) {
        /* Dawn allies also engage Elder Behemoths in L2 (8m cells). */
        horde_scan_tier_for_foe(self_slot, tick, HGRID_TIER_L2, 1, 1, false, pos_xz,
                                cell_starts, cell_counts, sorted_pos_r, sorted_slot, vis, hp,
                                checked, kMax, best_slot, best_pr, best_arch, best_d2);
    }
    /* Wider strided 5x5 search (up to ~10..16 m) when no foe is immediately adjacent. */
    if (best_slot == HORDE_SLOT_NIL && wide_scan && checked < kMax) {
        int s_l1 = want_ally ? 2 : 3; /* L1 2m: +-8m (Rift) or +-12m (Dawn) */
        horde_scan_tier_for_foe(self_slot, tick, HGRID_TIER_L1, 2, s_l1, want_ally, pos_xz,
                                cell_starts, cell_counts, sorted_pos_r, sorted_slot, vis, hp,
                                checked, kMax, best_slot, best_pr, best_arch, best_d2);
        if (best_slot == HORDE_SLOT_NIL && checked < kMax) {
            int s_l0 = want_ally ? 4 : 6; /* L0 1m: +-8m (Rift) or +-12m (Dawn) */
            horde_scan_tier_for_foe(self_slot, tick, HGRID_TIER_L0, 2, s_l0, want_ally, pos_xz,
                                    cell_starts, cell_counts, sorted_pos_r, sorted_slot, vis, hp,
                                    checked, kMax, best_slot, best_pr, best_arch, best_d2);
        }
    }

    out_pr   = best_pr;
    out_arch = best_arch;
    out_dist = (best_slot != HORDE_SLOT_NIL) ? sqrt(max(best_d2, 0.0f)) : max_dist;
    return best_slot;
}

kernel void horde_step(
    constant HordeFrameGpu         &frame         [[buffer(0)]],
    constant HordeBatchHeader      &batch_hdr     [[buffer(1)]],
    constant HordeArchSpec         *arch_specs    [[buffer(2)]],
    constant HordeVortexSlot       *vortices      [[buffer(3)]],
    device const HordeBlastSlot    *active_blasts [[buffer(4)]],
    device   HordeBlastQueue       &blast_q_out   [[buffer(5)]],
    device   EnemyCull16           *cull          [[buffer(6)]],
    device   EnemyVis16            *vis           [[buffer(7)]],
    device   EnemyVel16            *vel           [[buffer(8)]],
    device   atomic_int            *hp            [[buffer(9)]],
    device const uint              *gen           [[buffer(10)]],
    device const uint              *cell_starts   [[buffer(11)]],
    device const uint              *cell_counts   [[buffer(12)]],
    device const float4            *sorted_pos_r  [[buffer(13)]],
    device const uint              *sorted_slot   [[buffer(14)]],
    device   BowDeathEvent         *death_events  [[buffer(15)]],
    device   HordeDeathCountHeader &death_cnt     [[buffer(16)]],
    device   HordeCombatReadback   &readback      [[buffer(17)]],
    device   HordeCounters         &counters      [[buffer(18)]],
    texture2d<float>                terrain_sdf   [[texture(0)]],
    texture2d<float>                flow_tex      [[texture(1)]],
    sampler                         linear_clamp  [[sampler(0)]],
    uint gid [[thread_position_in_grid]]
) {
    (void)gen;

    bool in_range = (gid < frame.active_cap);
    if (simd_all(!in_range)) return;

    uint  tick      = frame.tick;
    bool  paused    = (batch_hdr.flags & HORDE_BATCH_PAUSE_SIM) != 0u;
    bool  freeze_ai = (batch_hdr.flags & HORDE_BATCH_FREEZE_AI) != 0u;
    float dt        = paused ? 0.0f : clamp(batch_hdr.sim_dt, 0.0f, 0.05f);
    uint  dt_ticks  = (dt > 0.0f) ? max(1u, uint(round(dt * 120.0f))) : 0u;
    uint  n_blasts  = min(blast_q_out.hdr.active_count, HORDE_MAX_BLASTS);
    uint  n_vortex  = min(batch_hdr.vortex_count, HORDE_MAX_VORTICES);

    uint loc_alive      = 0u;
    uint loc_ally_alive = 0u;
    uint loc_kills      = 0u;
    uint loc_k_blast    = 0u;
    uint loc_k_vortex   = 0u;
    uint loc_k_chain    = 0u;
    uint loc_max_chain  = 0u;
    uint loc_hit_flags  = 0u;
    uint loc_player_dmg = 0u;
    uint loc_hit_dir_q  = 0u;
    bool emit_death     = false;
    BowDeathEvent dev   = {};

    if (in_range) {
        float4 pr = cull[gid].pos_r;
        if (pr.w > 0.0f) {
            HordeVisUnpacked u = horde_unpack_vis16(vis[gid]);
            EnemyVel16 ev_in   = vel[gid];
            uint arch          = u.arch;
            HordeArchSpec spec = arch_specs[arch];
            float3 pos         = pr.xyz;
            float  r           = pr.w;
            float  h_world     = spec.height * u.scale;
            float3 v3          = float3(ev_in.vel_disp.xyz);

            uint ai_bits   = ev_in.ai_bits;
            uint hit_oct   = (ai_bits >> 9u)  & 0x7u;
            uint slot_id   = (ai_bits >> 12u) & 0x3Fu;
            uint squad_id  = (ai_bits >> 18u) & 0x3Fu;
            uint ai_flags  = (ai_bits >> 24u) & 0xFFu;
            uint st_ticks  = ev_in.ai_timers & 0xFFFFu;
            uint cd_ticks  = (ev_in.ai_timers >> 16u) & 0xFFFFu;

            if (u.state == AI_STATE_DEAD) {
                cull[gid].pos_r.w = -1.0f;
            } else if (u.state == AI_STATE_DYING || (u.flags & HORDE_VIS_DYING) != 0u) {
                /* Dissolve timer (~0.35 s = HORDE_DYING_TICKS). */
                uint elapsed = (tick - u.death_tick) & 0xFFFFu;
                if (!paused && elapsed >= HORDE_DYING_TICKS) {
                    cull[gid].pos_r.w = -1.0f;
                    u.state  = AI_STATE_DEAD;
                    u.flags &= ~HORDE_VIS_DYING;
                    vis[gid] = horde_pack_vis16(u);
                    vel[gid].ai_bits = (ai_bits & ~0xFu) | AI_STATE_DEAD;
                } else if (dt > 0.0f) {
                    v3 *= max(0.0f, 1.0f - 6.0f * dt);
                    pos += v3 * dt;
                    cull[gid].pos_r.xyz = pos;
                    vel[gid].vel_disp   = horde_pack_vel_disp(v3);
                }
            } else if (paused) {
                if (atomic_load_explicit(&hp[gid], memory_order_relaxed) > 0) {
                    if (horde_is_ally(arch)) loc_ally_alive = 1u;
                    else                     loc_alive      = 1u;
                }
            } else {
                bool is_ally    = horde_is_ally(arch);
                bool stim_dirty = (ai_flags & kAiFlagStimDirty) != 0u;
                ai_flags &= ~kAiFlagStimDirty;

                /* Decay Astral-Rime chill timer (0..7 * 0.5 s = 3.5 s, 60 ticks/step). */
                uint chill_q = (ai_flags & kAiChillMask) >> kAiChillShift;
                if (chill_q > 0u && dt_ticks > 0u) {
                    uint prev_t = (tick >= dt_ticks) ? (tick - dt_ticks) : 0u;
                    if (((tick + (gid & 59u)) / 60u) != ((prev_t + (gid & 59u)) / 60u)) {
                        chill_q -= 1u;
                    }
                }

                uint ev_mask   = 0u;
                bool in_vortex = false;
                bool is_flying = (spec.is_flying != 0u);
                bool doomed    = (u.state == AI_STATE_FUSE || u.state == AI_STATE_CRASH);

                /* Pick up lethal melee hits dealt by a neighbor's atomic_fetch_sub (race-free). */
                if (!doomed && atomic_load_explicit(&hp[gid], memory_order_relaxed) <= 0) {
                    u.state      = AI_STATE_DYING;
                    u.flags     |= HORDE_VIS_DYING;
                    u.death_tick = tick & 0xFFFFu;
                    doomed       = true;
                    ev_mask     |= (1u << kEvDie);
                }

                /* ---- A. Active Blasts (lethal R + 1.6*R knockback; skip Dawn allies!) ---- */
                int    acc_dmg    = 0;
                uint   dmg_cause  = DEATH_CAUSE_SOLAR;
                uint   dmg_gen    = 0u;
                float3 dmg_imp    = float3(0.0f, 4.0f, 0.0f);
                float3 center     = pos + float3(0.0f, 0.45f * h_world, 0.0f);
                uint   blast_lim  = (is_ally || u.state == AI_STATE_DYING) ? 0u : n_blasts;

                for (uint bi = 0u; bi < blast_lim; ++bi) {
                    HordeBlastSlot b = active_blasts[bi];
                    if (b.radius <= 0.01f) continue;
                    float  r_kb = b.radius * 1.6f;
                    float3 diff = center - float3(b.x, b.y, b.z);
                    float  d2   = dot(diff, diff);
                    if (d2 >= r_kb * r_kb) continue;

                    float  d       = sqrt(max(d2, 1e-6f));
                    float3 dir     = (d > 1e-3f) ? (diff / d) : float3(0.0f, 1.0f, 0.0f);
                    float  falloff = 1.0f - d / r_kb;
                    float  imp_s   = max(b.impulse, 10.0f) * (0.35f + 0.65f * falloff) * spec.mass_inv;
                    v3 += (dir + float3(0.0f, 0.42f, 0.0f)) * imp_s;
                    stim_dirty = true;

                    if (imp_s > 6.5f && !is_flying && arch != HORDE_ARCH_COLOSSUS) {
                        ev_mask |= (1u << kEvAirborne);
                    } else {
                        ev_mask |= (1u << kEvStagger);
                    }

                    if (d <= b.radius + r && !doomed) {
                        uint b_kind = HORDE_BLAST_KG_KIND(b.kind_gen);
                        uint b_gen  = HORDE_BLAST_KG_GEN(b.kind_gen);
                        uint b_du   = HORDE_BLAST_KG_DMG(b.kind_gen);
                        int  b_dmg  = (b_du == 0u) ? 200 : int(b_du);
                        float ds = (d <= b.radius * 0.75f)
                                 ? 1.0f
                                 : mix(1.0f, 0.55f, clamp((d - b.radius * 0.75f) / max(b.radius * 0.25f, 0.01f), 0.0f, 1.0f));
                        if (arch == HORDE_ARCH_COLOSSUS) ds *= 0.5f;
                        /* Thermal Shatter: Solar/blast hit on a Rime-chilled enemy deals 2.2x! */
                        if (chill_q > 0u) {
                            ds *= 2.2f;
                            chill_q = 0u;
                        }
                        int add_d = max(1, int(float(b_dmg) * ds));
                        acc_dmg += add_d;
                        if (b_gen > 0u || b_kind == DEATH_CAUSE_CHAIN) {
                            dmg_cause = DEATH_CAUSE_CHAIN;
                        } else if (b_kind == ARROW_KIND_VORTEX || b_kind == DEATH_CAUSE_VORTEX) {
                            dmg_cause = DEATH_CAUSE_VORTEX;
                        } else if (b_kind == DEATH_CAUSE_CRASH) {
                            dmg_cause = DEATH_CAUSE_CRASH;
                        } else if (b_kind == DEATH_CAUSE_ORRERY) {
                            dmg_cause = DEATH_CAUSE_ORRERY;
                        } else {
                            dmg_cause = DEATH_CAUSE_SOLAR;
                        }
                        dmg_gen = max(dmg_gen, b_gen);
                        dmg_imp = (dir + float3(0.0f, 0.35f, 0.0f)) * max(b.impulse, 14.0f);
                        u.hit_tick = tick & 0xFFFu;
                        u.hit_kind = HORDE_HIT_KIND_BLAST;
                        loc_hit_flags |= HIT_FLAG_BLAST;
                        if (dmg_cause == DEATH_CAUSE_CHAIN) loc_hit_flags |= HIT_FLAG_CHAIN;
                    }
                }

                /* ---- B. Helion Orrery tier-3 shockwave stagger (Rift only) ---- */
                if (!is_ally && u.state != AI_STATE_DYING &&
                    frame.orrery_shock_r > 0.01f && frame.orrery_shock_str > 0.01f) {
                    float3 od = center - float3(frame.orrery_cx, frame.orrery_cy, frame.orrery_cz);
                    float  ol = length(od);
                    if (abs(ol - frame.orrery_shock_r) < 6.0f) {
                        float3 odir = horde_safe_norm3(float3(od.x, 0.25f * max(ol, 1.0f), od.z),
                                                       float3(0.0f, 1.0f, 0.0f));
                        float  band = 1.0f - abs(ol - frame.orrery_shock_r) * (1.0f / 6.0f);
                        v3 += odir * (frame.orrery_shock_str * band * 14.0f * spec.mass_inv * dt * 12.0f);
                        ev_mask |= (1u << kEvStagger);
                        stim_dirty = true;
                        u.hit_tick = tick & 0xFFFu;
                        u.hit_kind = HORDE_HIT_KIND_BLAST;
                    }
                }

                /* ---- C. VortexSlot[4] (pull + swirl + lift; skip Dawn allies!) ---- */
                uint vortex_lim = (is_ally || u.state == AI_STATE_DYING) ? 0u : n_vortex;
                for (uint vi = 0u; vi < vortex_lim; ++vi) {
                    HordeVortexSlot vx = vortices[vi];
                    if ((vx.flags & HORDE_VORTEX_ACTIVE) == 0u || vx.radius <= 0.01f) continue;
                    float3 to_v = float3(vx.x, vx.y, vx.z) - center;
                    float  d2   = dot(to_v, to_v);
                    if (d2 >= vx.radius * vx.radius) continue;

                    float  d      = sqrt(max(d2, 0.04f));
                    float3 radial = to_v / d;
                    float3 swirl  = horde_safe_norm3(float3(-radial.z, 0.0f, radial.x),
                                                     float3(1.0f, 0.0f, 0.0f));
                    float  t      = 1.0f - d / vx.radius;
                    float  k_base = (vx.pull_k > 0.01f) ? vx.pull_k : 28.0f;
                    bool   solar  = (vx.flags & HORDE_VORTEX_SOLAR_BOOST) != 0u;
                    float  k      = k_base * (0.45f + 1.35f * t) * clamp(spec.mass_inv, 0.15f, 1.0f);
                    if (solar) k *= 1.5f;

                    float3 acc = radial * k + swirl * (k * 0.62f) + float3(0.0f, k * 0.28f * t, 0.0f);
                    v3 += acc * dt;
                    /* Gentle tangential damping near core so enemies orbit cleanly. */
                    if (d < 3.0f) v3 *= max(0.0f, 1.0f - 2.5f * dt);
                    in_vortex  = true;
                    stim_dirty = true;

                    if ((vx.flags & HORDE_VORTEX_DETONATE) != 0u && !doomed &&
                        d <= vx.radius * (solar ? 1.0f : 0.65f)) {
                        acc_dmg  += solar ? 360 : 220;
                        dmg_cause = DEATH_CAUSE_VORTEX;
                        dmg_imp   = (-radial + float3(0.0f, 0.5f, 0.0f)) * (solar ? 28.0f : 20.0f);
                        u.hit_tick = tick & 0xFFFu;
                        u.hit_kind = HORDE_HIT_KIND_BLAST;
                        loc_hit_flags |= solar ? (HIT_FLAG_VORTEX_DET | HIT_FLAG_SOLAR_COLLAPSE)
                                               : HIT_FLAG_VORTEX_DET;
                    }
                }

                /* ---- D. Unique Kill Ownership on AoE Damage ---- */
                if (acc_dmg > 0 && !doomed) {
                    if (atomic_load_explicit(&hp[gid], memory_order_relaxed) > 0) {
                        int prev = atomic_fetch_sub_explicit(&hp[gid], acc_dmg, memory_order_relaxed);
                        if (prev > 0 && prev - acc_dmg <= 0) {
                            loc_kills = 1u;
                            loc_hit_flags |= HIT_FLAG_KILL;
                            if (dmg_cause == DEATH_CAUSE_CHAIN) {
                                loc_k_chain = 1u;
                                loc_max_chain = max(loc_max_chain, min(dmg_gen, HORDE_MAX_CHAIN_GEN));
                            } else if (dmg_cause == DEATH_CAUSE_VORTEX) {
                                loc_k_vortex = 1u;
                            } else {
                                loc_k_blast = 1u;
                            }

                            if (arch == HORDE_ARCH_BEARER || arch == HORDE_ARCH_COLOSSUS) {
                                /* Staggered volatile fuse: 8..17 ticks @ 120 Hz. */
                                uint fh = horde_pcg_hash(gid ^ (tick * 747796405u));
                                u.fuse_ticks = (arch == HORDE_ARCH_COLOSSUS)
                                             ? 14u
                                             : (8u + (fh % 10u));
                                u.chain_gen  = min(dmg_gen, HORDE_MAX_CHAIN_GEN + 1u);
                                ai_flags    |= kAiFlagFuseArmed;
                                ev_mask     |= (1u << kEvFuse);
                                doomed       = true;
                            } else if (arch == HORDE_ARCH_MANTA) {
                                ev_mask |= (1u << kEvCrash);
                                doomed   = true;
                            } else {
                                ev_mask |= (1u << kEvDie);
                                u.death_tick = tick & 0xFFFFu;
                                u.flags     |= HORDE_VIS_DYING;
                                dev = horde_make_death_event(
                                    frame, gid, arch, dmg_cause, dmg_gen,
                                    pos, r, h_world, dmg_imp, 1.6f
                                );
                                emit_death = true;
                            }
                            stim_dirty = true;
                        }
                    }
                }

                /* ---- E. Sample terrain_sdf & flow_tex ---- */
                float2 uv  = horde_world_to_uv(pos.xz);
                float4 ts  = terrain_sdf.sample(linear_clamp, uv, level(0.0f));
                float  ground_h = ts.x;

                float2 player_xz = float2(frame.player_x, frame.player_z);
                float2 to_p_xz   = player_xz - pos.xz;
                float  dist_p    = length(to_p_xz);
                float3 cam_pos   = float3(frame.cam_x, frame.cam_y, frame.cam_z);
                float  dist_cam  = length(pos - cam_pos);

                /* ---- F. Staggered 4-Tier AI LOD & Branchless 16-State FSM ---- */
                uint ai_lod = (dist_cam < 28.0f) ? 0u
                            : (dist_cam < 90.0f) ? 1u
                            : (dist_cam < 220.0f) ? 2u : 3u;
                uint sg_idx = gid >> 5u; /* contiguous SIMD32 slice, zero divergence */
                bool lod_think = (ai_lod == 0u)
                              || (ai_lod == 1u && ((sg_idx & 3u) == (tick & 3u)))
                              || (ai_lod == 2u && ((sg_idx % 12u) == (tick % 12u)))
                              || (ai_lod == 3u && ((sg_idx % 30u) == (tick % 30u)));

                st_ticks = (st_ticks > dt_ticks) ? (st_ticks - dt_ticks) : 0u;
                cd_ticks = (cd_ticks > dt_ticks) ? (cd_ticks - dt_ticks) : 0u;

                bool urgent_state = (u.state == AI_STATE_SPAWN_DROP ||
                                     u.state == AI_STATE_AIRBORNE   ||
                                     u.state == AI_STATE_VORTEX_PULL ||
                                     u.state == AI_STATE_TELEGRAPH  ||
                                     u.state == AI_STATE_ATTACK     ||
                                     u.state == AI_STATE_LUNGE      ||
                                     u.state == AI_STATE_FUSE       ||
                                     u.state == AI_STATE_CRASH);

                if (in_vortex && !doomed) ev_mask |= (1u << kEvVortex);
                if (!in_vortex && u.state == AI_STATE_VORTEX_PULL) ev_mask |= (1u << kEvVortexEnd);
                if (!is_flying && (u.state == AI_STATE_SPAWN_DROP || u.state == AI_STATE_AIRBORNE) &&
                    pos.y <= ground_h + horde_effective_hover_y(arch, spec) + 0.15f && v3.y <= 0.5f) {
                    ev_mask |= (1u << kEvLanded);
                }
                if (is_flying && u.state == AI_STATE_SPAWN_DROP &&
                    pos.y <= ground_h + spec.hover_y + 4.0f) {
                    ev_mask |= (1u << kEvLanded);
                }
                if (st_ticks == 0u) ev_mask |= (1u << kEvTimerDone);

                /* ---- F0. 2-Faction Target Acquisition (Dawn <-> Rift) ---- */
                uint   foe_slot = HORDE_SLOT_NIL;
                float4 foe_pr   = float4(0.0f);
                uint   foe_arch = 0u;
                float  foe_dist = 999.0f;
                bool   can_clash = (!freeze_ai && !doomed && u.state != AI_STATE_DYING &&
                                    u.state != AI_STATE_AIRBORNE && u.state != AI_STATE_VORTEX_PULL &&
                                    u.state != AI_STATE_SPAWN_DROP);
                if (can_clash && (is_ally || !is_flying || arch == HORDE_ARCH_RIFT_ARCHON)) {
                    bool do_scan = is_ally || lod_think || (u.state == AI_STATE_ATTACK) || (dist_cam < 65.0f);
                    if (do_scan) {
                        float scan_r = is_ally ? 16.0f : 10.0f;
                        foe_slot = horde_find_nearest_foe(
                            gid, tick, !is_ally, is_ally || lod_think, pos.xz, scan_r,
                            cell_starts, cell_counts, sorted_pos_r, sorted_slot, vis, hp,
                            foe_pr, foe_arch, foe_dist
                        );
                    }
                }
                bool has_foe   = (foe_slot != HORDE_SLOT_NIL);
                bool foe_melee = has_foe && (foe_dist <= (r + foe_pr.w + 1.4f));

                bool at_plat_wall = (!is_ally && !is_flying && !has_foe && ts.y < r + 0.4f &&
                                     frame.player_y > pos.y + 2.0f && dist_p < 18.0f);
                if (is_ally) {
                    if (!freeze_ai && u.state != AI_STATE_DYING) {
                        if (foe_melee) {
                            u.state = AI_STATE_ATTACK;
                            /* Strike every ~0.65 s (78 ticks @ 120 Hz), staggered by slot. */
                            if (cd_ticks == 0u) {
                                cd_ticks = 72u + (gid % 13u);
                                int mdmg = (arch == HORDE_ARCH_DAWN_STAG) ? 55 : 38;
                                int prev = atomic_fetch_sub_explicit(&hp[foe_slot], mdmg, memory_order_relaxed);
                                if (prev > 0 && prev - mdmg <= 0) {
                                    float2 kd = horde_safe_norm2(foe_pr.xz - pos.xz, float2(0.0f, -1.0f));
                                    float3 kimp = float3(kd.x * 11.0f, 4.2f, kd.y * 11.0f);
                                    BowDeathEvent mdev = horde_make_death_event(
                                        frame, foe_slot, foe_arch, DEATH_CAUSE_CHAIN, 0u,
                                        foe_pr.xyz, foe_pr.w, arch_specs[foe_arch].height, kimp, 1.45f
                                    );
                                    horde_emit_death_one(mdev, death_events, death_cnt, readback);
                                }
                            }
                        } else if (has_foe) {
                            u.state = AI_STATE_CHASE;
                        } else {
                            u.state = AI_STATE_MARCH;
                        }
                    }
                } else if (!freeze_ai && (lod_think || stim_dirty || urgent_state || st_ticks == 0u || foe_melee)) {
                    if (foe_melee && !doomed && u.state != AI_STATE_DYING &&
                        (ev_mask & ((1u << kEvDie) | (1u << kEvFuse) | (1u << kEvCrash) |
                                    (1u << kEvVortex) | (1u << kEvAirborne))) == 0u) {
                        u.state  = AI_STATE_ATTACK;
                        st_ticks = uint(kFsmDurTicks[AI_STATE_ATTACK]);
                        if (cd_ticks == 0u) {
                            cd_ticks = 88u + (u.tint_seed & 31u);
                            int mdmg = (arch == HORDE_ARCH_COLOSSUS)    ? 35
                                     : (arch == HORDE_ARCH_RIFT_ARCHON) ? 26
                                     : (arch == HORDE_ARCH_STALKER)     ? 22
                                     : (arch == HORDE_ARCH_BEARER)      ? 18 : 12;
                            int prev = atomic_fetch_sub_explicit(&hp[foe_slot], mdmg, memory_order_relaxed);
                            if (prev > 0 && prev - mdmg <= 0) {
                                /* Golden-spark BowDeathEvent (DEATH_CAUSE_CRIT -> gold burst + splat). */
                                float2 kd = horde_safe_norm2(foe_pr.xz - pos.xz, float2(0.0f, 1.0f));
                                float3 kimp = float3(kd.x * 8.5f, 3.8f, kd.y * 8.5f);
                                BowDeathEvent mdev = horde_make_death_event(
                                    frame, foe_slot, foe_arch, DEATH_CAUSE_CRIT, 0u,
                                    foe_pr.xyz, foe_pr.w, arch_specs[foe_arch].height, kimp, 1.6f
                                );
                                horde_emit_death_one(mdev, death_events, death_cnt, readback);
                            }
                        }
                    } else {
                        float atk_r = (arch == HORDE_ARCH_STALKER) ? 6.5f
                                    : (arch == HORDE_ARCH_COLOSSUS) ? 5.5f : 3.2f;
                        if (has_foe) {
                            ev_mask |= (1u << kEvInChase);
                        } else if (!is_flying && (dist_p <= atk_r || at_plat_wall) && cd_ticks == 0u) {
                            ev_mask |= (1u << kEvInAttack);
                        } else if (!is_flying && (dist_p < 13.0f || at_plat_wall) && cd_ticks > 0u) {
                            ev_mask |= (1u << kEvInOrbit);
                        } else if (dist_p < 28.0f) {
                            ev_mask |= (1u << kEvInChase);
                        } else {
                            ev_mask |= (1u << kEvInMarch);
                        }

                        uint ev_idx = ctz(ev_mask | (1u << kEvNone));
                        uint next_s = uint(kFsmTrans[u.state & 0xFu][ev_idx & 0xFu]);
                        if (next_s != u.state) {
                            if (u.state == AI_STATE_LUNGE || u.state == AI_STATE_ATTACK) {
                                cd_ticks = 150u + (u.tint_seed & 63u);
                            }
                            u.state  = next_s;
                            st_ticks = uint(kFsmDurTicks[next_s]);
                            if (next_s == AI_STATE_TELEGRAPH) {
                                /* 0.65..0.95 s (78..114 ticks) */
                                st_ticks = 78u + (u.tint_seed % 37u);
                            }
                        }
                    }
                } else if (freeze_ai && (ev_mask & ((1u << kEvDie) | (1u << kEvFuse) | (1u << kEvCrash))) != 0u) {
                    uint ev_idx = ctz(ev_mask | (1u << kEvNone));
                    u.state = uint(kFsmTrans[u.state & 0xFu][ev_idx & 0xFu]);
                }

                /* ---- F1. Rift Melee Damage to Player (elevated platforms >= 2.2m safe!) ---- */
                if (!is_ally && !freeze_ai && !has_foe &&
                    (frame.flags & HORDE_FRAME_GOD_MODE) == 0u &&
                    (u.state == AI_STATE_ATTACK || u.state == AI_STATE_LUNGE) &&
                    dist_p <= (r + 1.35f) && fabs(pos.y - frame.player_y) < 2.2f &&
                    cd_ticks == 0u) {
                    cd_ticks = 96u + (u.tint_seed & 31u);
                    uint pdmg = (arch == HORDE_ARCH_COLOSSUS)    ? 28u
                              : (arch == HORDE_ARCH_RIFT_ARCHON) ? 18u
                              : (arch == HORDE_ARCH_BEARER)      ? 16u
                              : (arch == HORDE_ARCH_STALKER)     ? 14u : 8u;
                    loc_player_dmg += pdmg;
                    float ang = atan2(pos.x - frame.player_x, pos.z - frame.player_z);
                    float ang_n = fract((ang + HORDE_PI) * (1.0f / HORDE_TWO_PI));
                    uint ang_u16 = uint(ang_n * 65535.0f + 0.5f) & 0xFFFFu;
                    loc_hit_dir_q = ang_u16 | (1u << 16u);
                }

                /* ---- G. Volatile Fuse Detonation (rolling ~60 m/s domino) ---- */
                if (u.state == AI_STATE_FUSE) {
                    u.fuse_ticks = (u.fuse_ticks > dt_ticks) ? (u.fuse_ticks - dt_ticks) : 0u;
                    v3 *= max(0.0f, 1.0f - 8.0f * dt);
                    if (u.fuse_ticks == 0u) {
                        if ((ai_flags & kAiFlagBlastDone) == 0u) {
                            ai_flags |= kAiFlagBlastDone;
                            if (u.chain_gen <= HORDE_MAX_CHAIN_GEN) {
                                float r0 = (spec.blast_r > 0.1f) ? spec.blast_r : 12.0f;
                                float rb = r0 * pow(0.94f, float(u.chain_gen));
                                uint  next_gen = min(u.chain_gen + 1u, 15u);
                                uint  bdmg = (arch == HORDE_ARCH_COLOSSUS) ? 360u : 200u;
                                HordeBlastSlot nb;
                                nb.x         = pos.x;
                                nb.y         = pos.y + 0.5f * h_world;
                                nb.z         = pos.z;
                                nb.radius    = rb;
                                nb.impulse   = (arch == HORDE_ARCH_COLOSSUS) ? 26.0f : 18.0f;
                                nb.kind_gen  = HORDE_BLAST_KG_PACK(DEATH_CAUSE_CHAIN, next_gen, bdmg);
                                nb.sparks    = (arch == HORDE_ARCH_COLOSSUS) ? 2048u : 1024u;
                                nb.src_arrow = HORDE_SLOT_NIL;
                                horde_push_blast(blast_q_out, nb);
                                loc_hit_flags |= (HIT_FLAG_BLAST | HIT_FLAG_CHAIN);
                                loc_max_chain  = max(loc_max_chain, u.chain_gen);
                            }
                            dev = horde_make_death_event(
                                frame, gid, arch, DEATH_CAUSE_CHAIN, u.chain_gen,
                                pos, r, h_world, float3(0.0f, 10.0f, 0.0f),
                                (arch == HORDE_ARCH_COLOSSUS) ? 5.0f : 2.6f
                            );
                            emit_death = true;
                        }
                        u.state      = AI_STATE_DYING;
                        u.flags     |= HORDE_VIS_DYING;
                        u.death_tick = tick & 0xFFFFu;
                    }
                }

                /* ---- H. Steering, Separation & Integration ---- */
                float seed01   = float(u.tint_seed) * (1.0f / 1023.0f);
                float seed_ang = seed01 * HORDE_TWO_PI;

                if (u.state == AI_STATE_DYING) {
                    /* Already transitioning to dissolve; keep pos/vel. */
                } else if (u.state == AI_STATE_CRASH) {
                    /* Rift Manta diving as a 5 m AoE meteor. */
                    v3.y -= 28.0f * dt;
                    v3.xz *= max(0.0f, 1.0f - 0.35f * dt);
                    pos += v3 * dt;
                    u.pitch = clamp(atan2(-v3.y, max(length(v3.xz), 0.5f)), -1.25f, 1.25f);
                    if (pos.y <= ground_h + 0.6f) {
                        pos.y = ground_h + 0.3f;
                        if ((ai_flags & kAiFlagBlastDone) == 0u) {
                            ai_flags |= kAiFlagBlastDone;
                            HordeBlastSlot nb;
                            nb.x         = pos.x;
                            nb.y         = pos.y + 0.5f;
                            nb.z         = pos.z;
                            nb.radius    = max(spec.blast_r, 5.0f);
                            nb.impulse   = 15.0f;
                            nb.kind_gen  = HORDE_BLAST_KG_PACK(DEATH_CAUSE_CRASH, 0u, 140u);
                            nb.sparks    = 768u;
                            nb.src_arrow = HORDE_SLOT_NIL;
                            horde_push_blast(blast_q_out, nb);
                            loc_hit_flags |= HIT_FLAG_BLAST;
                            dev = horde_make_death_event(
                                frame, gid, arch, DEATH_CAUSE_CRASH, 0u,
                                pos, r, h_world, float3(v3.x * 0.4f, 8.0f, v3.z * 0.4f), 2.2f
                            );
                            emit_death = true;
                        }
                        u.state      = AI_STATE_DYING;
                        u.flags     |= HORDE_VIS_DYING;
                        u.death_tick = tick & 0xFFFFu;
                    }
                } else if (is_flying) {
                    /* Flying Wyvern (2) & hovering Rift Archon (7, ~2.2..6.5 m above ground). */
                    bool   is_archon = (arch == HORDE_ARCH_RIFT_ARCHON);
                    float  cruise = mix(spec.speed_min, spec.speed_max, seed01) * ((chill_q > 0u) ? 0.25f : 1.0f);
                    float2 goal_xz = (is_archon && has_foe) ? (foe_pr.xz - pos.xz) : to_p_xz;
                    float  goal_d  = (is_archon && has_foe) ? foe_dist : dist_p;
                    float2 dir_p  = horde_safe_norm2(goal_xz, float2(0.0f, 1.0f));
                    float  side   = ((u.tint_seed & 1u) != 0u) ? 1.0f : -1.0f;
                    float2 tang   = float2(-dir_p.y, dir_p.x) * side;

                    float  orbit_r = is_archon ? (has_foe ? 2.5f : (14.0f + seed01 * 12.0f))
                                               : (20.0f + seed01 * 24.0f);
                    float  rad_w   = clamp((goal_d - orbit_r) * (is_archon ? 0.12f : 0.04f), -0.55f, 0.90f);
                    float2 d_xz    = horde_safe_norm2(dir_p * rad_w + tang * (is_archon && has_foe ? 0.30f : 0.90f), tang);

                    float  tgt_y;
                    if (is_archon) {
                        float bob = sin(batch_hdr.sim_time * (1.2f + 0.35f * seed01) + seed_ang) * 1.9f;
                        tgt_y = clamp(ground_h + spec.hover_y + bob, ground_h + 2.2f, ground_h + 6.5f);
                    } else {
                        float swoop = sin(batch_hdr.sim_time * (0.9f + 0.4f * seed01) + seed_ang) * 7.5f;
                        tgt_y = clamp(ground_h + spec.hover_y + swoop, ground_h + 6.5f, 58.0f);
                    }
                    if (u.state == AI_STATE_SPAWN_DROP) {
                        tgt_y = ground_h + spec.hover_y;
                    }
                    float3 want_v  = float3(d_xz.x * cruise,
                                            clamp((tgt_y - pos.y) * 1.4f, -10.0f, 9.0f),
                                            d_xz.y * cruise);
                    if (freeze_ai) want_v = float3(0.0f);

                    /* Light 3D separation inside own L_air cell (<= 8 neighbors). */
                    uint acell = horde_cell_index(pos, HGRID_TIER_AIR);
                    uint acnt  = cell_counts[acell];
                    if (acnt > 1u) {
                        uint astart = cell_starts[acell];
                        uint arot   = (gid + tick) % acnt;
                        uint atake  = min(acnt, 8u);
                        float3 sep  = float3(0.0f);
                        for (uint k = 0u; k < atake; ++k) {
                            uint idx = astart + ((arot + k) % acnt);
                            if (sorted_slot[idx] == gid) continue;
                            float4 npr = sorted_pos_r[idx];
                            float3 d   = pos - npr.xyz;
                            float  md  = (r + npr.w) * 1.6f;
                            float  d2  = dot(d, d);
                            if (d2 < md * md && d2 > 1e-6f) {
                                float dl = sqrt(d2);
                                sep += (d / dl) * (md - dl);
                            }
                        }
                        want_v += sep * 2.5f;
                    }

                    if (!in_vortex) {
                        float blend = clamp(dt * 3.2f, 0.0f, 1.0f);
                        v3 = mix(v3, want_v, blend);
                    }
                    pos += v3 * dt;
                    pos.xz = clamp(pos.xz, float2(-kWorldClamp), float2(kWorldClamp));
                    float4 ts2 = terrain_sdf.sample(linear_clamp, horde_world_to_uv(pos.xz), level(0.0f));
                    pos.y = is_archon
                          ? clamp(pos.y, ts2.x + 2.2f, min(ts2.x + 6.5f, HGRID_AIR_Y_MAX - 2.0f))
                          : clamp(pos.y, ts2.x + 4.5f, HGRID_AIR_Y_MAX - 2.0f);

                    float2 f_fly = (is_archon && has_foe) ? (foe_pr.xz - pos.xz) : v3.xz;
                    if (length_squared(f_fly) > 0.25f) {
                        float tgt_yaw = atan2(f_fly.x, f_fly.y);
                        u.yaw = horde_wrap_angle(u.yaw + horde_wrap_angle(tgt_yaw - u.yaw) * clamp(dt * 6.0f, 0.0f, 1.0f));
                    }
                    float p_lim = is_archon ? 0.22f : 0.75f;
                    float tgt_pitch = clamp(atan2(-v3.y, max(length(v3.xz), 0.5f)), -p_lim, p_lim);
                    u.pitch = mix(u.pitch, tgt_pitch, clamp(dt * 6.0f, 0.0f, 1.0f));
                } else {
                    /* Ground & hovering enemies (Skitterer, Stalker, Bearer, Colossus). */
                    bool ballistic = (u.state == AI_STATE_SPAWN_DROP ||
                                      u.state == AI_STATE_AIRBORNE   ||
                                      u.state == AI_STATE_VORTEX_PULL);

                    if (!ballistic && u.state != AI_STATE_FUSE) {
                        float2 dir_p  = horde_safe_norm2(to_p_xz, float2(0.0f, 1.0f));
                        float2 move_d = dir_p;
                        float  spd_mul = 1.0f;

                        if (is_ally) {
                            if (foe_melee) {
                                move_d  = horde_safe_norm2(foe_pr.xz - pos.xz, float2(0.0f, -1.0f));
                                spd_mul = 0.0f;
                            } else if (has_foe) {
                                move_d  = horde_safe_norm2(foe_pr.xz - pos.xz, float2(0.0f, -1.0f));
                                spd_mul = (arch == HORDE_ARCH_DAWN_STAG) ? 1.15f : 1.05f;
                            } else {
                                /* Sweeping heroic march north toward valley center (0, -28). */
                                float2 rally = float2((seed01 * 2.0f - 1.0f) * 28.0f, -28.0f);
                                float2 to_r  = rally - pos.xz;
                                float  dr    = length(to_r);
                                move_d  = horde_safe_norm2(to_r, float2(0.0f, -1.0f));
                                spd_mul = (dr > 3.5f) ? 0.92f : 0.0f;
                            }
                            /* Flow smoothly around pond & terrain_sdf platforms/obstacles. */
                            if (ts.y < r + 2.6f) {
                                float2 g = float2(ts.z, ts.w);
                                if (dot(g, g) > 1e-6f) {
                                    float2 gn = normalize(g);
                                    float2 tg = float2(-gn.y, gn.x);
                                    if (dot(tg, move_d) < 0.0f) tg = -tg;
                                    float aw = clamp((r + 2.6f - ts.y) * 0.45f, 0.0f, 1.0f);
                                    move_d = horde_safe_norm2(mix(move_d, tg * 0.75f + gn * 0.65f, aw), move_d);
                                }
                            }
                            float2 from_pond = pos.xz - float2(kPondX, kPondZ);
                            float  pd = length(from_pond);
                            if (pd < 13.5f) {
                                float2 pn = horde_safe_norm2(from_pond, float2(1.0f, 0.0f));
                                move_d = horde_safe_norm2(move_d + pn * 1.35f, pn);
                            }
                        } else if (has_foe) {
                            /* Rift enemy aggros onto nearby Dawn ally instead of running past! */
                            move_d  = horde_safe_norm2(foe_pr.xz - pos.xz, dir_p);
                            spd_mul = foe_melee ? 0.0f : 1.08f;
                        } else {
                            float2 flow   = flow_tex.sample(linear_clamp, uv, level(0.0f)).xy;
                            float  fl2    = dot(flow, flow);
                            float2 dir_f  = (fl2 > 0.01f) ? (flow * rsqrt(fl2)) : dir_p;
                            float  near_w = clamp((18.0f - dist_p) * (1.0f / 10.0f), 0.0f, 1.0f);
                            float2 base_d = horde_safe_norm2(mix(dir_f, dir_p, near_w), dir_p);

                            /* Tangential curl eliminates conga lines. */
                            float  curl_w = sin(pos.x * 0.09f - pos.z * 0.07f + batch_hdr.sim_time * 0.85f + seed_ang);
                            float  curl_bias = (seed01 * 2.0f - 1.0f) * 0.45f + curl_w * 0.55f;
                            float  curl_amp  = (u.state == AI_STATE_ORBIT) ? 0.90f
                                             : (u.state == AI_STATE_CHASE) ? 0.18f : 0.30f;
                            float2 perp   = float2(-base_d.y, base_d.x);
                            move_d = (u.state == AI_STATE_ORBIT)
                                   ? horde_safe_norm2(perp * (((u.tint_seed & 1u) != 0u) ? 1.0f : -1.0f) + base_d * 0.22f, perp)
                                   : horde_safe_norm2(base_d + perp * (curl_bias * curl_amp), base_d);

                            if (u.state == AI_STATE_IDLE || u.state == AI_STATE_TELEGRAPH ||
                                u.state == AI_STATE_RECOVER || u.state == AI_STATE_STAGGER) {
                                spd_mul = 0.0f;
                            } else if (u.state == AI_STATE_LUNGE) {
                                spd_mul = 1.65f;
                                move_d  = dir_p;
                            } else if (u.state == AI_STATE_ATTACK) {
                                spd_mul = 1.15f;
                                move_d  = dir_p;
                            } else if (u.state == AI_STATE_ORBIT) {
                                spd_mul = 0.72f;
                            }
                        }
                        if (!is_ally && chill_q > 0u) spd_mul *= 0.25f;
                        if (at_plat_wall && u.state != AI_STATE_TELEGRAPH &&
                            u.state != AI_STATE_STAGGER && u.state != AI_STATE_RECOVER) {
                            /* Prowl/orbit subtly along the platform base while snapping upward. */
                            float2 wg = float2(ts.z, ts.w);
                            float2 wn = (dot(wg, wg) > 1e-6f) ? normalize(wg) : -dir_p;
                            float  side = ((u.tint_seed & 1u) != 0u) ? 1.0f : -1.0f;
                            float2 tang = float2(-wn.y, wn.x) * side;
                            move_d = horde_safe_norm2(tang * 0.85f + dir_p * 0.25f, tang);
                            spd_mul = min(spd_mul, 0.52f);
                        }
                        if (freeze_ai) spd_mul = 0.0f;

                        float  cruise = mix(spec.speed_min, spec.speed_max, seed01) * spd_mul;
                        float2 want_v = move_d * cruise;
                        float  accel  = (u.state == AI_STATE_STAGGER) ? 4.5f : 7.5f;
                        v3.xz = mix(v3.xz, want_v, clamp(dt * accel, 0.0f, 1.0f));
                        v3.y  = 0.0f;
                    } else if (ballistic) {
                        if (!in_vortex) {
                            v3.y -= kGravity * dt;
                        }
                        v3.xz *= max(0.0f, 1.0f - 0.6f * dt);
                    }

                    /* Integrate velocity. */
                    pos += v3 * dt;

                    /* Split-impulse local separation (NOT fed back into vel!). */
                    if (!ballistic) {
                        uint tier = min(spec.hgrid_tier, HGRID_TIER_L2);
                        if (dist_cam < HORDE_PBD_DIST) {
                            pos.xz += horde_pbd_separate_2d(
                                gid, tick, tier, pos.xz, r, seed_ang,
                                cell_starts, cell_counts, sorted_pos_r, sorted_slot
                            );
                        } else {
                            pos.xz += horde_density_grad_push(tier, pos.xz, r, dt, cell_counts);
                        }
                    }

                    /* Player exclusion cylinder (skip when player is elevated on a bridge/tower or flying). */
                    if (fabs(frame.player_y - pos.y) < 2.6f) {
                        float  min_pr = max(batch_hdr.player_radius, 0.55f) + r + 0.55f;
                        float2 from_p = pos.xz - player_xz;
                        float  fp2    = dot(from_p, from_p);
                        if (fp2 < min_pr * min_pr) {
                            float2 n = horde_safe_norm2(from_p, float2(0.0f, -1.0f));
                            pos.xz = player_xz + n * min_pr;
                            float vn = dot(v3.xz, n);
                            if (vn < 0.0f) v3.xz -= n * vn;
                        }
                    }

                    /* Hard, non-penetrating terrain_sdf push-out AFTER PBD separation for ALL
                     * non-flying enemies (including LUNGE, AIRBORNE, and VORTEX_PULL). */
                    pos.xz = clamp(pos.xz, float2(-kWorldClamp), float2(kWorldClamp));
                    float4 ts2 = terrain_sdf.sample(linear_clamp, horde_world_to_uv(pos.xz), level(0.0f));
                    for (uint it = 0u; it < 3u && ts2.y < r; ++it) {
                        float2 g = float2(ts2.z, ts2.w);
                        float2 gn = (dot(g, g) > 1e-6f)
                                  ? normalize(g)
                                  : horde_safe_norm2(pos.xz - player_xz, float2(0.0f, -1.0f));
                        pos.xz += gn * (r - ts2.y + 0.02f);
                        float vn = dot(v3.xz, gn);
                        if (vn < 0.0f) v3.xz -= gn * vn;
                        pos.xz = clamp(pos.xz, float2(-kWorldClamp), float2(kWorldClamp));
                        ts2 = terrain_sdf.sample(linear_clamp, horde_world_to_uv(pos.xz), level(0.0f));
                    }

                    float eff_hover = horde_effective_hover_y(arch, spec);
                    float hover_bob = (eff_hover > 0.05f)
                                    ? (sin(batch_hdr.sim_time * 2.4f + seed_ang) * 0.22f)
                                    : 0.0f;
                    float floor_y = ts2.x + eff_hover + hover_bob;
                    if (ballistic) {
                        if (pos.y < floor_y) {
                            pos.y = floor_y;
                            if (v3.y < 0.0f) v3.y = 0.0f;
                            v3.xz *= 0.65f;
                        }
                    } else {
                        pos.y = floor_y;
                    }

                    /* Smooth facing yaw (creatures blocked below an elevated player snap/face up). */
                    bool blocked_below = (!is_ally && !has_foe && ts2.y < r + 0.4f && frame.player_y > pos.y + 2.0f && dist_p < 22.0f);
                    bool face_player = (!is_ally && !has_foe &&
                                        (blocked_below                 ||
                                         u.state == AI_STATE_TELEGRAPH ||
                                         u.state == AI_STATE_ATTACK    ||
                                         u.state == AI_STATE_ORBIT     ||
                                         u.state == AI_STATE_FUSE));
                    float2 fvec = has_foe     ? (foe_pr.xz - pos.xz)
                                : face_player ? (player_xz - pos.xz)
                                : (is_ally && dot(v3.xz, v3.xz) <= 0.09f) ? float2(0.0f, -1.0f)
                                : v3.xz;
                    if (dot(fvec, fvec) > 0.09f) {
                        float tgt_yaw = atan2(fvec.x, fvec.y);
                        float turn_k  = (arch == HORDE_ARCH_COLOSSUS) ? 3.5f : 8.5f;
                        u.yaw = horde_wrap_angle(u.yaw + horde_wrap_angle(tgt_yaw - u.yaw) * clamp(dt * turn_k, 0.0f, 1.0f));
                    }
                    float tgt_pitch = blocked_below
                                    ? clamp(atan2(-(frame.player_y - pos.y), max(dist_p, 1.0f)) * 0.42f, -0.28f, 0.0f)
                                    : 0.0f;
                    u.pitch = mix(u.pitch, tgt_pitch, clamp(dt * 8.0f, 0.0f, 1.0f));
                }

                /* Update animation phase & speed. */
                float spd = min(length(v3), 32.0f);
                u.speed = spd;
                float phase_rate = (u.state == AI_STATE_FUSE) ? 14.0f : (2.4f + spd * 0.62f);
                if (!is_ally && chill_q > 0u) phase_rate *= 0.35f;
                u.phase = fract((u.phase + dt * phase_rate) * (1.0f / HORDE_TWO_PI)) * HORDE_TWO_PI;

                ai_flags = (ai_flags & ~kAiChillMask) | ((chill_q & 0x7u) << kAiChillShift);
                u.status = (!is_ally && chill_q > 0u)
                         ? HORDE_STATUS_PACK(HORDE_STATUS_RIME, min(chill_q * 2u, 15u))
                         : HORDE_STATUS_NONE;

                if (u.state != AI_STATE_DYING && u.state != AI_STATE_DEAD &&
                    atomic_load_explicit(&hp[gid], memory_order_relaxed) > 0) {
                    if (is_ally) loc_ally_alive = 1u;
                    else         loc_alive      = 1u;
                }

                cull[gid].pos_r = float4(pos, r);
                vis[gid]        = horde_pack_vis16(u);

                EnemyVel16 ev_out;
                ev_out.vel_disp  = horde_pack_vel_disp(v3);
                ev_out.ai_bits   = horde_pack_ai_bits(u.state, ai_lod, arch, hit_oct, slot_id, squad_id, ai_flags);
                ev_out.ai_timers = horde_pack_ai_timers(st_ticks, cd_ticks);
                vel[gid]         = ev_out;
            }
        }
    }

    /* ---- I. Uniform SIMD32-Aggregated Telemetry & Death Events ---- */
    uint sg_alive      = simd_sum(loc_alive);
    uint sg_ally_alive = simd_sum(loc_ally_alive);
    uint sg_kills      = simd_sum(loc_kills);
    uint sg_k_blast    = simd_sum(loc_k_blast);
    uint sg_k_vortex   = simd_sum(loc_k_vortex);
    uint sg_k_chain    = simd_sum(loc_k_chain);
    uint sg_max_chain  = simd_max(loc_max_chain);
    uint sg_flags      = simd_or(loc_hit_flags);
    uint sg_pdmg       = simd_sum(loc_player_dmg);
    uint sg_phit_cnt   = simd_sum((loc_hit_dir_q != 0u) ? 1u : 0u);
    uint sg_phit_dir   = simd_max(loc_hit_dir_q);
    (void)horde_emit_death_simd(emit_death, dev, death_events, death_cnt);

    if (simd_is_first()) {
        if (sg_alive > 0u) {
            atomic_fetch_add_explicit(&counters.alive_count, sg_alive, memory_order_relaxed);
            atomic_fetch_add_explicit(&readback.alive_count, sg_alive, memory_order_relaxed);
        }
        if (sg_ally_alive > 0u) atomic_fetch_add_explicit(&readback.ally_alive,     sg_ally_alive, memory_order_relaxed);
        if (sg_kills > 0u)      atomic_fetch_add_explicit(&readback.kills_total,    sg_kills,      memory_order_relaxed);
        if (sg_k_blast > 0u)    atomic_fetch_add_explicit(&readback.kills_blast,    sg_k_blast,    memory_order_relaxed);
        if (sg_k_vortex > 0u)   atomic_fetch_add_explicit(&readback.kills_vortex,   sg_k_vortex,   memory_order_relaxed);
        if (sg_k_chain > 0u)    atomic_fetch_add_explicit(&readback.kills_chain,    sg_k_chain,    memory_order_relaxed);
        if (sg_max_chain > 0u)  atomic_fetch_max_explicit(&readback.max_chain_gen,  sg_max_chain,  memory_order_relaxed);
        if (sg_flags != 0u)     atomic_fetch_or_explicit(&readback.hit_flags,       sg_flags,      memory_order_relaxed);
        if (sg_pdmg > 0u) {
            /* Cap per-frame player melee damage addition defensively at 60. */
            uint cur_d = atomic_load_explicit(&readback.player_dmg_u32, memory_order_relaxed);
            if (cur_d < 60u) {
                atomic_fetch_add_explicit(&readback.player_dmg_u32, min(sg_pdmg, 60u - cur_d), memory_order_relaxed);
            }
            uint packed_dir = (sg_phit_dir & 0xFFFFu) | (min(sg_phit_cnt, 0xFFFFu) << 16u);
            atomic_store_explicit(&readback.player_hit_dir_q, packed_dir, memory_order_relaxed);
        }
    }
}

/* -------------------------------------------------------------------------- */
/* 11. horde_arrow_ccd (arrow_count TGs x 32 threads — 1 SIMD32 per arrow)    */
/* -------------------------------------------------------------------------- */

/* Packed hit info: is_crit:1 | is_break:1 | part_id:3 */
inline uint horde_pack_hit_info(uint is_crit, uint is_break, uint part_id) {
    return (is_crit & 1u) | ((is_break & 1u) << 1u) | ((part_id & 7u) << 2u);
}

inline float horde_ray_sphere_t(float3 ro, float3 rd, float3 c, float r) {
    float3 oc = ro - c;
    float  cv = dot(oc, oc) - r * r;
    if (cv <= 0.0f) return 0.0f; /* origin inside */
    float  a  = dot(rd, rd);
    if (a < 1e-12f) return 2.0f;
    float  b  = dot(oc, rd);
    if (b >= 0.0f) return 2.0f;
    float  disc = b * b - a * cv;
    if (disc < 0.0f) return 2.0f;
    float  t = (-b - sqrt(disc)) / a;
    return (t >= 0.0f && t <= 1.0f) ? t : 2.0f;
}

/* Exact vertical capsule centered on (0, [y0, y1], 0) with radius r. */
inline float horde_ray_vcapsule_t(float3 ro, float3 rd, float y0, float y1, float r) {
    float  cy = clamp(ro.y, y0, y1);
    float3 d0 = float3(ro.x, ro.y - cy, ro.z);
    if (dot(d0, d0) <= r * r) return 0.0f; /* origin inside */

    float a = rd.x * rd.x + rd.z * rd.z;
    if (a > 1e-12f) {
        float b    = ro.x * rd.x + ro.z * rd.z;
        float c    = ro.x * ro.x + ro.z * ro.z - r * r;
        float disc = b * b - a * c;
        if (disc >= 0.0f) {
            float t = (-b - sqrt(disc)) / a;
            if (t >= 0.0f && t <= 1.0f) {
                float hy = ro.y + rd.y * t;
                if (hy >= y0 && hy <= y1) return t;
            }
        }
    }

    float t0 = horde_ray_sphere_t(ro, rd, float3(0.0f, y0, 0.0f), r);
    float t1 = horde_ray_sphere_t(ro, rd, float3(0.0f, y1, 0.0f), r);
    return min(t0, t1);
}

inline float horde_test_arrow_enemy(
    uint slot,
    thread const HordeArrowSeg &seg,
    float3 p0,
    float3 delta,
    float seg_len,
    float body_pad,
    float head_pad,
    float dt,
    constant HordeArchSpec   *arch_specs,
    constant PartPivot       *pivots,
    device const EnemyCull16 *cull,
    device const EnemyVis16  *vis,
    device const EnemyVel16  *vel,
    device const atomic_int  *hp,
    thread uint &out_info
) {
    out_info = 0u;
    if (slot == seg.recent_hits[0] || slot == seg.recent_hits[1] ||
        slot == seg.recent_hits[2] || slot == seg.recent_hits[3]) {
        return 2.0f;
    }

    float4 pr = cull[slot].pos_r;
    if (pr.w <= 0.0f) return 2.0f;
    if (atomic_load_explicit(&hp[slot], memory_order_relaxed) <= 0) return 2.0f;

    EnemyVis16 vr = vis[slot];
    if (horde_vis_is_dying(vr)) return 2.0f;
    HordeVisUnpacked u = horde_unpack_vis16(vr);
    if (horde_is_ally(u.arch)) return 2.0f; /* zero friendly fire */
    if (u.state == AI_STATE_DEAD || u.state == AI_STATE_DYING) return 2.0f;

    HordeArchSpec spec = arch_specs[u.arch];
    float3 e_vel_dt = float3(vel[slot].vel_disp.xyz) * dt;
    float3 e_prev   = pr.xyz - e_vel_dt;
    float3 ro       = p0 - e_prev;
    float3 d_rel    = delta - e_vel_dt;

    float swell     = horde_fuse_swell(u.state, u.fuse_ticks);
    float eff_scale = u.scale * swell;
    float r_raw     = pr.w * swell;
    float r_body    = r_raw + body_pad;
    float h_tot     = spec.height * eff_scale;
    float y0        = min(r_raw, 0.5f * h_tot);
    float y1        = max(h_tot - r_raw, y0);

    float t_body = horde_ray_vcapsule_t(ro, d_rel, y0, y1, r_body);

    /* Weakpoint sphere using exact VS part-transform formula. */
    float3x3 root_R     = horde_yaw_pitch_mat(u.yaw, u.pitch);
    float    speed_norm = clamp(u.speed / max(spec.speed_max, 0.1f), 0.0f, 1.5f);
    uint     hp_id      = min(horde_arch_head_part(spec.head_part_id), HORDE_PARTS_PER_ARCH - 1u);
    float    head_z     = horde_arch_head_z(spec.head_part_id);
    uint     hp_alive   = (u.part_mask >> hp_id) & 1u;
    float    t_head     = 2.0f;
    if (hp_alive != 0u) {
        float3 rest_piv, anim_piv;
        float3x3 part_R;
        horde_eval_part_transform(
            pivots[u.arch * HORDE_PARTS_PER_ARCH + hp_id],
            u.phase, speed_norm, u.state, 1u,
            rest_piv, anim_piv, part_R
        );
        float3 head_local = anim_piv + part_R * (float3(0.0f, spec.head_y, head_z) - rest_piv);
        float3 head_off   = root_R * (head_local * eff_scale);
        t_head = horde_ray_sphere_t(ro, d_rel, head_off, spec.head_r * eff_scale + head_pad);
    }

    /* Colossus breakable part_mask crystals (parts 5, 6, 7). */
    float t_crys    = 2.0f;
    uint  crys_part = 0u;
    if (u.arch == HORDE_ARCH_COLOSSUS && (u.part_mask & kColossusCrystalMask) != 0u) {
        float r_crys = 0.55f * eff_scale + head_pad;
        for (uint ci = 0u; ci < kColossusCrystalCount; ++ci) {
            uint pid = kColossusCrystalFirst + ci;
            if (((u.part_mask >> pid) & 1u) == 0u) continue;
            PartPivot piv = pivots[HORDE_ARCH_COLOSSUS * HORDE_PARTS_PER_ARCH + pid];
            float3 rest_piv, anim_piv;
            float3x3 part_R;
            horde_eval_part_transform(piv, u.phase, speed_norm, u.state, 1u, rest_piv, anim_piv, part_R);
            if (dot(rest_piv, rest_piv) < 0.01f) continue;
            float3 c_off = root_R * (anim_piv * eff_scale);
            float  tc    = horde_ray_sphere_t(ro, d_rel, c_off, r_crys);
            if (tc < t_crys) {
                t_crys    = tc;
                crys_part = pid;
            }
        }
    }

    /* EPS_CRIT = 0.35 m headshot priority so shoulders never swallow crits. */
    float eps_t = HORDE_EPS_CRIT / max(seg_len, 1e-3f);
    if (t_head <= 1.0f && (t_body > 1.0f || t_head <= t_body + eps_t) && t_head <= t_crys + 1e-4f) {
        out_info = horde_pack_hit_info(1u, 0u, hp_id);
        return t_head;
    }
    if (t_crys <= 1.0f && (t_body > 1.0f || t_crys <= t_body + eps_t)) {
        out_info = horde_pack_hit_info(1u, 1u, crys_part);
        return t_crys;
    }
    if (t_body <= 1.0f) {
        out_info = horde_pack_hit_info(0u, 0u, 0u);
        return t_body;
    }
    return 2.0f;
}

inline void horde_tg_insert_hit(
    float t,
    uint slot,
    uint info,
    threadgroup float *tg_t,
    threadgroup uint  *tg_slot,
    threadgroup uint  *tg_info,
    threadgroup uint  &tg_cnt
) {
    uint n = tg_cnt;
    /* Deduplicate if this enemy was already visited from a neighbor cell. */
    for (uint i = 0u; i < n; ++i) {
        if (tg_slot[i] == slot) return;
    }
    if (n == HORDE_MAX_PIERCE_HITS) {
        uint last = HORDE_MAX_PIERCE_HITS - 1u;
        if (t > tg_t[last] || (t == tg_t[last] && slot >= tg_slot[last])) return;
        n = last;
    }
    uint pos = n;
    while (pos > 0u && (t < tg_t[pos - 1u] || (t == tg_t[pos - 1u] && slot < tg_slot[pos - 1u]))) {
        tg_t[pos]    = tg_t[pos - 1u];
        tg_slot[pos] = tg_slot[pos - 1u];
        tg_info[pos] = tg_info[pos - 1u];
        --pos;
    }
    tg_t[pos]    = t;
    tg_slot[pos] = slot;
    tg_info[pos] = info;
    if (tg_cnt < HORDE_MAX_PIERCE_HITS) tg_cnt += 1u;
}

inline void horde_ccd_scan_cell(
    uint cell,
    uint lane,
    bool is_piercing,
    thread const HordeArrowSeg &seg,
    float3 p0,
    float3 delta,
    float seg_len,
    float body_pad,
    float head_pad,
    float dt,
    constant HordeArchSpec   *arch_specs,
    constant PartPivot       *pivots,
    device const EnemyCull16 *cull,
    device const EnemyVis16  *vis,
    device const EnemyVel16  *vel,
    device const atomic_int  *hp,
    device const uint        *cell_starts,
    device const uint        *cell_counts,
    device const uint        *sorted_slot,
    thread float &best_t,
    thread uint  &best_slot,
    thread uint  &best_info,
    threadgroup float *tg_t,
    threadgroup uint  *tg_slot,
    threadgroup uint  *tg_info,
    threadgroup uint  &tg_cnt,
    threadgroup float *tg_cand_t,
    threadgroup uint  *tg_cand_slot,
    threadgroup uint  *tg_cand_info
) {
    uint cnt = cell_counts[cell];
    if (cnt == 0u) return;
    uint start = cell_starts[cell];

    for (uint base = 0u; base < cnt; base += 32u) {
        uint  k    = base + lane;
        float ht   = 2.0f;
        uint  slot = HORDE_SLOT_NIL;
        uint  info = 0u;
        if (k < cnt) {
            slot = sorted_slot[start + k];
            ht   = horde_test_arrow_enemy(
                slot, seg, p0, delta, seg_len, body_pad, head_pad, dt,
                arch_specs, pivots, cull, vis, vel, hp, info
            );
        }

        if (!is_piercing) {
            if (ht < best_t || (ht == best_t && ht <= 1.0f && slot < best_slot)) {
                best_t    = ht;
                best_slot = slot;
                best_info = info;
            }
        } else {
            bool any_hit = simd_any(ht <= 1.0f);
            if (any_hit) {
                tg_cand_t[lane]    = ht;
                tg_cand_slot[lane] = slot;
                tg_cand_info[lane] = info;
                simdgroup_barrier(mem_flags::mem_threadgroup);
                if (lane == 0u) {
                    for (uint l = 0u; l < 32u; ++l) {
                        if (tg_cand_t[l] <= 1.0f) {
                            horde_tg_insert_hit(
                                tg_cand_t[l], tg_cand_slot[l], tg_cand_info[l],
                                tg_t, tg_slot, tg_info, tg_cnt
                            );
                        }
                    }
                }
                simdgroup_barrier(mem_flags::mem_threadgroup);
            }
        }
    }
}

inline void horde_ccd_apply_hit(
    uint slot,
    float t,
    uint info,
    bool is_first_hit,
    thread const HordeArrowSeg &seg,
    float3 p0,
    float3 delta,
    float3 arrow_dir,
    uint kind,
    uint is_perfect,
    uint arrow_gen,
    constant HordeFrameGpu         &frame,
    constant HordeArchSpec         *arch_specs,
    device   EnemyCull16           *cull,
    device   EnemyVis16            *vis,
    device   EnemyVel16            *vel,
    device   atomic_int            *hp,
    device const uint              *gen,
    device   HordeBlastQueue       &blast_q_out,
    device   BowDeathEvent         *death_events,
    device   HordeDeathCountHeader &death_cnt,
    device   HordeHitEvent         *hit_events,
    device   HordeCombatReadback   &readback,
    thread uint &out_flags,
    thread uint &out_kills,
    thread uint &out_head_kills,
    thread uint &out_pierce_kills
) {
    float3 hit_pos  = p0 + delta * t;
    uint   is_crit  = info & 1u;
    uint   is_break = (info >> 1u) & 1u;
    uint   part_id  = (info >> 2u) & 7u;

    /* Solar arrow spawns its AoE blast on first impact. */
    uint is_aoe = 0u;
    if (is_first_hit && kind == ARROW_KIND_SOLAR) {
        HordeBlastSlot sb;
        sb.x         = hit_pos.x;
        sb.y         = hit_pos.y;
        sb.z         = hit_pos.z;
        sb.radius    = (seg.aoe_radius > 0.1f) ? seg.aoe_radius : 11.0f;
        sb.impulse   = max(seg.knockback, 22.0f);
        sb.kind_gen  = HORDE_BLAST_KG_PACK(ARROW_KIND_SOLAR, 0u,
                                           uint(clamp(seg.damage * 2, 180, 65535)));
        sb.sparks    = 4096u;
        sb.src_arrow = seg.arrow_id;
        horde_push_blast(blast_q_out, sb);
        out_flags |= HIT_FLAG_BLAST;
        is_aoe = 1u;
    } else if (is_first_hit && kind == ARROW_KIND_VORTEX) {
        /* CPU anchors the 1.35 s VortexSlot from this aoe=1 HitEvent. */
        is_aoe = 1u;
    }

    if (atomic_load_explicit(&hp[slot], memory_order_relaxed) <= 0) return;

    float4 pr = cull[slot].pos_r;
    HordeVisUnpacked u = horde_unpack_vis16(vis[slot]);
    if (horde_is_ally(u.arch)) return; /* zero friendly fire */
    HordeArchSpec spec = arch_specs[u.arch];

    float mult = 1.0f;
    if (u.arch == HORDE_ARCH_COLOSSUS) {
        bool crystals_left = (u.part_mask & kColossusCrystalMask) != 0u;
        if (is_break != 0u) {
            u.part_mask &= ~(1u << part_id);
            out_flags |= HIT_FLAG_PART_BREAK;
            mult = 2.0f;
            if ((u.part_mask & kColossusCrystalMask) == 0u) {
                vel[slot].ai_bits |= (kAiFlagCoreOpen << 24u);
            }
        } else if (is_crit != 0u) {
            mult = crystals_left ? 2.0f : spec.crit_mult;
        } else {
            mult = spec.armor_mult; /* 0.25x basalt armor */
            out_flags |= HIT_FLAG_ARMOR_RICOCHET;
        }
    } else if (is_crit != 0u) {
        mult = spec.crit_mult;
    } else {
        mult = spec.armor_mult;
    }
    if (is_perfect != 0u) mult *= 1.15f;

    /* Thermal Shatter: Solar arrow hitting a Rime-chilled enemy deals 2.2x! */
    uint cur_ab = vel[slot].ai_bits;
    uint cur_chill = (cur_ab >> (24u + kAiChillShift)) & 0x7u;
    if (kind == ARROW_KIND_SOLAR && cur_chill > 0u) {
        mult *= 2.2f;
        vel[slot].ai_bits = cur_ab & ~(kAiChillMask << 24u);
        u.status = HORDE_STATUS_NONE;
    }

    int dmg = max(1, int(round(float(max(seg.damage, 1)) * mult)));
    int prev = atomic_fetch_sub_explicit(&hp[slot], dmg, memory_order_relaxed);
    if (prev <= 0) return;

    bool killed = (prev - dmg <= 0);
    out_flags |= (is_crit != 0u) ? HIT_FLAG_CRIT : HIT_FLAG_BODY;

    /* Lateral zipper knockback for piercing arrows, forward impulse otherwise. */
    float3 side = horde_safe_norm3(cross(arrow_dir, float3(0.0f, 1.0f, 0.0f)),
                                   float3(1.0f, 0.0f, 0.0f));
    float  side_s = (dot(pr.xyz - hit_pos, side) >= 0.0f) ? 1.0f : -1.0f;
    float  kb     = (seg.knockback > 0.0f) ? seg.knockback : 6.0f;
    float3 imp    = (kind == ARROW_KIND_PIERCE)
                  ? (arrow_dir * (kb * 0.55f) + side * (side_s * clamp(kb * 0.85f, 4.0f, 7.0f)) + float3(0.0f, 1.8f, 0.0f))
                  : (arrow_dir * kb + float3(0.0f, 2.2f, 0.0f));

    float3 v3 = float3(vel[slot].vel_disp.xyz) + imp * spec.mass_inv;
    vel[slot].vel_disp = horde_pack_vel_disp(v3);
    vel[slot].ai_bits |= (kAiFlagStimDirty << 24u);

    u.hit_tick = frame.tick & 0xFFFu;
    u.hit_kind = (is_crit != 0u) ? HORDE_HIT_KIND_CRIT : HORDE_HIT_KIND_BODY;

    /* Astral-Rime: pack 3.5 s chill/freeze timer in spare ai_bits [29..31] + vis status. */
    if (kind == ARROW_KIND_RIME && !killed) {
        vel[slot].ai_bits = (vel[slot].ai_bits & ~(kAiChillMask << 24u))
                          | ((kAiChillMax << kAiChillShift) << 24u);
        u.status = HORDE_STATUS_PACK(HORDE_STATUS_RIME, 14u);
    }

    if (killed) {
        out_kills += 1u;
        out_flags |= HIT_FLAG_KILL;
        if (is_crit != 0u) {
            out_head_kills += 1u;
            out_flags |= HIT_FLAG_HEAD_KILL;
        }
        if (kind == ARROW_KIND_PIERCE) {
            out_pierce_kills += 1u;
        }

        uint cause = (is_crit != 0u) ? DEATH_CAUSE_CRIT
                   : (kind == ARROW_KIND_PIERCE) ? DEATH_CAUSE_PIERCE
                   : (kind == ARROW_KIND_SOLAR)  ? DEATH_CAUSE_SOLAR
                   : (kind == ARROW_KIND_VORTEX) ? DEATH_CAUSE_VORTEX
                   : (kind == ARROW_KIND_VOLLEY) ? DEATH_CAUSE_VOLLEY
                   : DEATH_CAUSE_ARROW;

        if (u.arch == HORDE_ARCH_BEARER && kind == ARROW_KIND_PIERCE) {
            /* Piercing arrow instant-detonates Rift Bearers (SYNTHESIS §8). */
            HordeBlastSlot nb;
            nb.x         = pr.x;
            nb.y         = pr.y + 0.5f * spec.height * u.scale;
            nb.z         = pr.z;
            nb.radius    = max(spec.blast_r, 12.0f);
            nb.impulse   = 18.0f;
            nb.kind_gen  = HORDE_BLAST_KG_PACK(DEATH_CAUSE_CHAIN, 1u, 200u);
            nb.sparks    = 1024u;
            nb.src_arrow = seg.arrow_id;
            horde_push_blast(blast_q_out, nb);
            out_flags |= (HIT_FLAG_BLAST | HIT_FLAG_CHAIN);
            vel[slot].ai_bits |= (kAiFlagBlastDone << 24u);
            u.state      = AI_STATE_DYING;
            u.flags     |= HORDE_VIS_DYING;
            u.death_tick = frame.tick & 0xFFFFu;
            BowDeathEvent dev = horde_make_death_event(
                frame, slot, u.arch, cause, arrow_gen & 0xFu,
                pr.xyz, pr.w, spec.height * u.scale, imp, 2.8f
            );
            horde_emit_death_one(dev, death_events, death_cnt, readback);
        } else if (u.arch == HORDE_ARCH_BEARER || u.arch == HORDE_ARCH_COLOSSUS) {
            uint fh = horde_pcg_hash(slot ^ (frame.tick * 747796405u));
            u.state      = AI_STATE_FUSE;
            u.fuse_ticks = (u.arch == HORDE_ARCH_COLOSSUS) ? 14u : (8u + (fh % 10u));
            u.chain_gen  = 0u;
            vel[slot].ai_bits = (vel[slot].ai_bits & ~0xFu) | AI_STATE_FUSE | (kAiFlagFuseArmed << 24u);
        } else if (u.arch == HORDE_ARCH_MANTA) {
            u.state = AI_STATE_CRASH;
            vel[slot].ai_bits = (vel[slot].ai_bits & ~0xFu) | AI_STATE_CRASH;
        } else {
            u.state      = AI_STATE_DYING;
            u.flags     |= HORDE_VIS_DYING;
            u.death_tick = frame.tick & 0xFFFFu;
            BowDeathEvent dev = horde_make_death_event(
                frame, slot, u.arch, cause, arrow_gen & 0xFu,
                pr.xyz, pr.w, spec.height * u.scale, imp,
                (is_crit != 0u) ? 2.0f : 1.25f
            );
            horde_emit_death_one(dev, death_events, death_cnt, readback);
        }
    }

    vis[slot] = horde_pack_vis16(u);

    HordeHitEvent he;
    he.hx         = hit_pos.x;
    he.hy         = hit_pos.y;
    he.hz         = hit_pos.z;
    he.t          = t;
    he.entity_id  = slot;
    he.entity_gen = gen[slot];
    he.arrow_id   = seg.arrow_id;
    he.meta       = HORDE_HIT_META_PACK(is_crit, killed ? 1u : 0u, is_aoe,
                                        part_id, u.arch, uint(min(dmg, 65535)));
    horde_push_hit_event(hit_events, readback, he, out_flags);
}

/* Storm-Arc (ARROW_KIND_STORM == 4): chain-damage up to 16 nearby Rift enemies
 * within 11 m (or 18 m when near/in the pond: y < 0.8 m or near kPondX/Z). */
inline void horde_ccd_storm_chain(
    uint src_slot,
    float3 hit_pos,
    thread const HordeArrowSeg     &seg,
    constant HordeFrameGpu         &frame,
    constant HordeArchSpec         *arch_specs,
    device   EnemyCull16           *cull,
    device   EnemyVis16            *vis,
    device   EnemyVel16            *vel,
    device   atomic_int            *hp,
    device const uint              *gen,
    device const uint              *cell_starts,
    device const uint              *cell_counts,
    device const uint              *sorted_slot,
    device   BowDeathEvent         *death_events,
    device   HordeDeathCountHeader &death_cnt,
    device   HordeHitEvent         *hit_events,
    device   HordeCombatReadback   &readback,
    thread uint &out_flags,
    thread uint &out_kills
) {
    bool wet = (hit_pos.y < 0.8f) || (length(hit_pos.xz - float2(kPondX, kPondZ)) < 14.0f);
    float rad = wet ? 18.0f : 11.0f;
    float rad2 = rad * rad;
    int chain_dmg = max(1, int(round(float(max(seg.damage, 1)) * (wet ? 0.90f : 0.75f))));
    uint chained = 0u;
    const uint kMaxChain = 16u;

    for (uint tier = 0u; tier < 3u && chained < kMaxChain; ++tier) {
        uint  off;
        int   dim;
        float inv_h;
        horde_tier_2d_params(tier, off, dim, inv_h);
        int x0 = clamp(int(floor((hit_pos.x - rad + HORDE_WORLD_HALF) * inv_h)), 0, dim - 1);
        int x1 = clamp(int(floor((hit_pos.x + rad + HORDE_WORLD_HALF) * inv_h)), 0, dim - 1);
        int z0 = clamp(int(floor((hit_pos.z - rad + HORDE_WORLD_HALF) * inv_h)), 0, dim - 1);
        int z1 = clamp(int(floor((hit_pos.z + rad + HORDE_WORLD_HALF) * inv_h)), 0, dim - 1);
        int step = (tier == HGRID_TIER_L0 && wet) ? 2 : 1;

        for (int cz = z0; cz <= z1 && chained < kMaxChain; cz += step) {
            for (int cx = x0; cx <= x1 && chained < kMaxChain; cx += step) {
                uint cell = off + uint(cz * dim + cx);
                uint cnt  = cell_counts[cell];
                if (cnt == 0u) continue;
                uint start = cell_starts[cell];
                uint take  = min(cnt, 8u);
                for (uint k = 0u; k < take && chained < kMaxChain; ++k) {
                    uint os = sorted_slot[start + k];
                    if (os == src_slot) continue;
                    float4 opr = cull[os].pos_r;
                    if (opr.w <= 0.0f) continue;
                    float3 diff = opr.xyz - hit_pos;
                    if (dot(diff, diff) > rad2) continue;
                    EnemyVis16 ov = vis[os];
                    if (horde_vis_is_dying(ov) || horde_vis_state(ov) == AI_STATE_DEAD) continue;
                    uint oa = horde_vis_arch(ov);
                    if (horde_is_ally(oa)) continue;
                    if (atomic_load_explicit(&hp[os], memory_order_relaxed) <= 0) continue;

                    int prev = atomic_fetch_sub_explicit(&hp[os], chain_dmg, memory_order_relaxed);
                    if (prev <= 0) continue;
                    ++chained;
                    bool killed = (prev - chain_dmg <= 0);
                    out_flags |= (HIT_FLAG_BODY | HIT_FLAG_CHAIN);

                    HordeVisUnpacked ou = horde_unpack_vis16(ov);
                    ou.hit_tick = frame.tick & 0xFFFu;
                    ou.hit_kind = HORDE_HIT_KIND_BLAST;
                    vel[os].ai_bits |= (kAiFlagStimDirty << 24u);

                    if (killed) {
                        out_kills += 1u;
                        out_flags |= HIT_FLAG_KILL;
                        ou.state      = AI_STATE_DYING;
                        ou.flags     |= HORDE_VIS_DYING;
                        ou.death_tick = frame.tick & 0xFFFFu;
                        float3 imp = horde_safe_norm3(diff, float3(0.0f, 1.0f, 0.0f)) * 9.0f + float3(0.0f, 3.5f, 0.0f);
                        BowDeathEvent dev = horde_make_death_event(
                            frame, os, oa, DEATH_CAUSE_CHAIN, 1u,
                            opr.xyz, opr.w, arch_specs[oa].height * ou.scale, imp, 1.55f
                        );
                        horde_emit_death_one(dev, death_events, death_cnt, readback);
                    }
                    vis[os] = horde_pack_vis16(ou);

                    HordeHitEvent he;
                    he.hx         = opr.x;
                    he.hy         = opr.y + 0.5f * arch_specs[oa].height * ou.scale;
                    he.hz         = opr.z;
                    he.t          = 1.0f;
                    he.entity_id  = os;
                    he.entity_gen = gen[os];
                    he.arrow_id   = seg.arrow_id;
                    he.meta       = HORDE_HIT_META_PACK(0u, killed ? 1u : 0u, 1u,
                                                        0u, oa, uint(min(chain_dmg, 65535)));
                    horde_push_hit_event(hit_events, readback, he, out_flags);
                }
            }
        }
    }
}

kernel void horde_arrow_ccd(
    constant HordeFrameGpu         &frame        [[buffer(0)]],
    constant HordeBatchHeader      &batch_hdr    [[buffer(1)]],
    constant HordeArrowSeg         *arrows       [[buffer(2)]],
    constant HordeArchSpec         *arch_specs   [[buffer(3)]],
    constant PartPivot             *pivots       [[buffer(4)]],
    device   EnemyCull16           *cull         [[buffer(5)]],
    device   EnemyVis16            *vis          [[buffer(6)]],
    device   EnemyVel16            *vel          [[buffer(7)]],
    device   atomic_int            *hp           [[buffer(8)]],
    device const uint              *gen          [[buffer(9)]],
    device const uint              *cell_starts  [[buffer(10)]],
    device const uint              *cell_counts  [[buffer(11)]],
    device const float4            *sorted_pos_r [[buffer(12)]],
    device const uint              *sorted_slot  [[buffer(13)]],
    device const HordeMacroCell    *macro_cells  [[buffer(14)]],
    device   HordeBlastQueue       &blast_q_out  [[buffer(15)]],
    device   BowDeathEvent         *death_events [[buffer(16)]],
    device   HordeDeathCountHeader &death_cnt    [[buffer(17)]],
    device   HordeHitEvent         *hit_events   [[buffer(18)]],
    device   HordeCombatReadback   &readback     [[buffer(19)]],
    uint tgid [[threadgroup_position_in_grid]],
    uint lane [[thread_index_in_simdgroup]]
) {
    (void)sorted_pos_r;

    uint n_arrows = min(batch_hdr.arrow_count, HORDE_MAX_ARROW_SEGS);
    if (tgid >= n_arrows) return;

    threadgroup float tg_t[HORDE_MAX_PIERCE_HITS];
    threadgroup uint  tg_slot[HORDE_MAX_PIERCE_HITS];
    threadgroup uint  tg_info[HORDE_MAX_PIERCE_HITS];
    threadgroup uint  tg_cnt;
    threadgroup float tg_cand_t[32];
    threadgroup uint  tg_cand_slot[32];
    threadgroup uint  tg_cand_info[32];

    if (lane == 0u) tg_cnt = 0u;
    simdgroup_barrier(mem_flags::mem_threadgroup);

    HordeArrowSeg seg = arrows[tgid];
    float3 p0      = float3(seg.px, seg.py, seg.pz);
    float3 delta   = float3(seg.dx, seg.dy, seg.dz);
    float3 p1      = p0 + delta;
    float  seg_len = length(delta);
    float3 adir    = (seg_len > 1e-6f) ? (delta / seg_len) : float3(0.0f, 0.0f, -1.0f);

    uint kind        = HORDE_ARROW_FP_KIND(seg.flags_pierce);
    uint pierce_left = max(HORDE_ARROW_FP_PIERCE(seg.flags_pierce), 1u);
    uint is_perfect  = HORDE_ARROW_FP_PERFECT(seg.flags_pierce);
    uint arrow_gen   = HORDE_ARROW_FP_GEN(seg.flags_pierce);
    bool is_piercing = (kind == ARROW_KIND_PIERCE || kind == ARROW_KIND_VOLLEY) && (pierce_left > 1u);

    float body_pad = (seg.r_body_pad > 0.0f) ? seg.r_body_pad : HORDE_ARROW_BODY_PAD;
    float head_pad = HORDE_ARROW_HEAD_PAD;
    float dt       = ((batch_hdr.flags & HORDE_BATCH_PAUSE_SIM) != 0u)
                   ? 0.0f : clamp(batch_hdr.sim_dt, 0.0f, 0.05f);
    /* Covers 1-step motion between HGrid scatter and arrow CCD. */
    float move_pad = 0.35f + max(body_pad, head_pad);

    float best_t    = 2.0f;
    uint  best_slot = HORDE_SLOT_NIL;
    uint  best_info = 0u;

    float3 bmin = min(p0, p1);
    float3 bmax = max(p0, p1);

    if (seg_len <= 4.0f) {
        /* Short segment: r_max-padded integer AABB over all 4 HGrid tiers. */
        const float tier_r[3] = { 0.65f, 1.35f, 3.60f };
        for (uint tier = 0u; tier < 3u; ++tier) {
            uint  off;
            int   dim;
            float inv_h;
            horde_tier_2d_params(tier, off, dim, inv_h);
            float pad = tier_r[tier] + move_pad;
            int x0 = clamp(int(floor((bmin.x - pad + HORDE_WORLD_HALF) * inv_h)), 0, dim - 1);
            int x1 = clamp(int(floor((bmax.x + pad + HORDE_WORLD_HALF) * inv_h)), 0, dim - 1);
            int z0 = clamp(int(floor((bmin.z - pad + HORDE_WORLD_HALF) * inv_h)), 0, dim - 1);
            int z1 = clamp(int(floor((bmax.z + pad + HORDE_WORLD_HALF) * inv_h)), 0, dim - 1);
            for (int cz = z0; cz <= z1; ++cz) {
                for (int cx = x0; cx <= x1; ++cx) {
                    horde_ccd_scan_cell(
                        off + uint(cz * dim + cx), lane, is_piercing,
                        seg, p0, delta, seg_len, body_pad, head_pad, dt,
                        arch_specs, pivots, cull, vis, vel, hp,
                        cell_starts, cell_counts, sorted_slot,
                        best_t, best_slot, best_info,
                        tg_t, tg_slot, tg_info, tg_cnt,
                        tg_cand_t, tg_cand_slot, tg_cand_info
                    );
                }
            }
        }

        /* L_air 3D tier. */
        float apad = 1.65f + move_pad;
        float ainv = 1.0f / HGRID_AIR_H;
        int ax0 = clamp(int(floor((bmin.x - apad + HORDE_WORLD_HALF) * ainv)), 0, int(HGRID_AIR_X) - 1);
        int ax1 = clamp(int(floor((bmax.x + apad + HORDE_WORLD_HALF) * ainv)), 0, int(HGRID_AIR_X) - 1);
        int ay0 = clamp(int(floor((bmin.y - apad - HGRID_AIR_Y_MIN) * ainv)), 0, int(HGRID_AIR_Y) - 1);
        int ay1 = clamp(int(floor((bmax.y + apad - HGRID_AIR_Y_MIN) * ainv)), 0, int(HGRID_AIR_Y) - 1);
        int az0 = clamp(int(floor((bmin.z - apad + HORDE_WORLD_HALF) * ainv)), 0, int(HGRID_AIR_Z) - 1);
        int az1 = clamp(int(floor((bmax.z + apad + HORDE_WORLD_HALF) * ainv)), 0, int(HGRID_AIR_Z) - 1);
        for (int cy = ay0; cy <= ay1; ++cy) {
            for (int cz = az0; cz <= az1; ++cz) {
                for (int cx = ax0; cx <= ax1; ++cx) {
                    uint cell = HGRID_AIR_OFF + uint((cy * int(HGRID_AIR_Z) + cz) * int(HGRID_AIR_X) + cx);
                    horde_ccd_scan_cell(
                        cell, lane, is_piercing,
                        seg, p0, delta, seg_len, body_pad, head_pad, dt,
                        arch_specs, pivots, cull, vis, vel, hp,
                        cell_starts, cell_counts, sorted_slot,
                        best_t, best_slot, best_info,
                        tg_t, tg_slot, tg_info, tg_cnt,
                        tg_cand_t, tg_cand_slot, tg_cand_info
                    );
                }
            }
        }
    } else {
        /* Long segment (L > 4 m): Amanatides-Woo 2D DDA over 8 m macro_cells. */
        const float inv_mh = 1.0f / HGRID_MACRO_H;
        const int   mdim   = int(HGRID_MACRO_DIM);
        float gx0 = (p0.x + HORDE_WORLD_HALF) * inv_mh;
        float gz0 = (p0.z + HORDE_WORLD_HALF) * inv_mh;
        float gdx = delta.x * inv_mh;
        float gdz = delta.z * inv_mh;

        int   mx     = clamp(int(floor(gx0)), 0, mdim - 1);
        int   mz     = clamp(int(floor(gz0)), 0, mdim - 1);
        int   step_x = (gdx > 1e-8f) ? 1 : ((gdx < -1e-8f) ? -1 : 0);
        int   step_z = (gdz > 1e-8f) ? 1 : ((gdz < -1e-8f) ? -1 : 0);
        float tdx    = (abs(gdx) > 1e-8f) ? (1.0f / abs(gdx)) : 1e9f;
        float tdz    = (abs(gdz) > 1e-8f) ? (1.0f / abs(gdz)) : 1e9f;
        float tmx    = (step_x > 0) ? ((float(mx + 1) - gx0) / gdx)
                     : (step_x < 0) ? ((float(mx)     - gx0) / gdx) : 1e9f;
        float tmz    = (step_z > 0) ? ((float(mz + 1) - gz0) / gdz)
                     : (step_z < 0) ? ((float(mz)     - gz0) / gdz) : 1e9f;
        if (tmx < 0.0f) tmx = 0.0f;
        if (tmz < 0.0f) tmz = 0.0f;

        float t_cur   = 0.0f;
        float max_pad = 3.60f + move_pad;
        float pad_t   = max_pad / seg_len;
        const float tier_r[3] = { 0.65f, 1.35f, 3.60f };

        for (uint step = 0u; step < 96u && t_cur <= 1.0f; ++step) {
            if (!is_piercing) {
                float g_best = simd_min(best_t);
                if (t_cur > g_best + pad_t) break;
            }
            float t_next = min(min(tmx, tmz), 1.0f);
            float ts0    = max(0.0f, t_cur  - pad_t);
            float ts1    = min(1.0f, t_next + pad_t);
            float3 s0    = p0 + delta * ts0;
            float3 s1    = p0 + delta * ts1;
            float3 smin  = min(s0, s1);
            float3 smax  = max(s0, s1);

            /* Check 3x3 macro neighborhood clamped to padded sub-AABB (no missed straddlers). */
            for (int omz = -1; omz <= 1; ++omz) {
                int nz = mz + omz;
                if (nz < 0 || nz >= mdim) continue;
                float mz0 = float(nz) * HGRID_MACRO_H - HORDE_WORLD_HALF;
                if (smax.z + max_pad < mz0 || smin.z - max_pad > mz0 + HGRID_MACRO_H) continue;
                for (int omx = -1; omx <= 1; ++omx) {
                    int nx = mx + omx;
                    if (nx < 0 || nx >= mdim) continue;
                    float mx0 = float(nx) * HGRID_MACRO_H - HORDE_WORLD_HALF;
                    if (smax.x + max_pad < mx0 || smin.x - max_pad > mx0 + HGRID_MACRO_H) continue;

                    uint mc   = uint(nz * mdim + nx);
                    uint mcnt = atomic_load_explicit(&macro_cells[mc].count, memory_order_relaxed);
                    if (mcnt == 0u) continue;
                    float my0 = float(atomic_load_explicit(&macro_cells[mc].min_y_mm, memory_order_relaxed)) * 0.001f;
                    float my1 = float(atomic_load_explicit(&macro_cells[mc].max_y_mm, memory_order_relaxed)) * 0.001f;
                    if (smax.y + max_pad < my0 || smin.y - max_pad > my1) continue;

                    uint tmask = atomic_load_explicit(&macro_cells[mc].tier_mask, memory_order_relaxed);
                    for (uint tier = 0u; tier < 3u; ++tier) {
                        if ((tmask & (1u << tier)) == 0u) continue;
                        uint  off;
                        int   dim;
                        float inv_h;
                        horde_tier_2d_params(tier, off, dim, inv_h);
                        int   sub = dim / mdim; /* 8, 4, or 1 */
                        float pad = tier_r[tier] + move_pad;
                        int x0 = max(nx * sub, int(floor((smin.x - pad + HORDE_WORLD_HALF) * inv_h)));
                        int x1 = min((nx + 1) * sub - 1, int(floor((smax.x + pad + HORDE_WORLD_HALF) * inv_h)));
                        int z0 = max(nz * sub, int(floor((smin.z - pad + HORDE_WORLD_HALF) * inv_h)));
                        int z1 = min((nz + 1) * sub - 1, int(floor((smax.z + pad + HORDE_WORLD_HALF) * inv_h)));
                        for (int cz = z0; cz <= z1; ++cz) {
                            for (int cx = x0; cx <= x1; ++cx) {
                                horde_ccd_scan_cell(
                                    off + uint(cz * dim + cx), lane, is_piercing,
                                    seg, p0, delta, seg_len, body_pad, head_pad, dt,
                                    arch_specs, pivots, cull, vis, vel, hp,
                                    cell_starts, cell_counts, sorted_slot,
                                    best_t, best_slot, best_info,
                                    tg_t, tg_slot, tg_info, tg_cnt,
                                    tg_cand_t, tg_cand_slot, tg_cand_info
                                );
                            }
                        }
                    }

                    if ((tmask & (1u << HGRID_TIER_AIR)) != 0u) {
                        float apad = 1.65f + move_pad;
                        float ainv = 1.0f / HGRID_AIR_H;
                        int ax0 = max(nx * 2, int(floor((smin.x - apad + HORDE_WORLD_HALF) * ainv)));
                        int ax1 = min(nx * 2 + 1, int(floor((smax.x + apad + HORDE_WORLD_HALF) * ainv)));
                        int az0 = max(nz * 2, int(floor((smin.z - apad + HORDE_WORLD_HALF) * ainv)));
                        int az1 = min(nz * 2 + 1, int(floor((smax.z + apad + HORDE_WORLD_HALF) * ainv)));
                        int ay0 = clamp(int(floor((smin.y - apad - HGRID_AIR_Y_MIN) * ainv)), 0, int(HGRID_AIR_Y) - 1);
                        int ay1 = clamp(int(floor((smax.y + apad - HGRID_AIR_Y_MIN) * ainv)), 0, int(HGRID_AIR_Y) - 1);
                        for (int cy = ay0; cy <= ay1; ++cy) {
                            for (int cz = az0; cz <= az1; ++cz) {
                                for (int cx = ax0; cx <= ax1; ++cx) {
                                    uint cell = HGRID_AIR_OFF + uint((cy * int(HGRID_AIR_Z) + cz) * int(HGRID_AIR_X) + cx);
                                    horde_ccd_scan_cell(
                                        cell, lane, is_piercing,
                                        seg, p0, delta, seg_len, body_pad, head_pad, dt,
                                        arch_specs, pivots, cull, vis, vel, hp,
                                        cell_starts, cell_counts, sorted_slot,
                                        best_t, best_slot, best_info,
                                        tg_t, tg_slot, tg_info, tg_cnt,
                                        tg_cand_t, tg_cand_slot, tg_cand_info
                                    );
                                }
                            }
                        }
                    }
                }
            }

            if (t_next >= 1.0f) break;
            if (tmx < tmz) {
                t_cur = tmx;
                tmx  += tdx;
                mx   += step_x;
            } else {
                t_cur = tmz;
                tmz  += tdz;
                mz   += step_z;
            }
            if (mx < 0 || mx >= mdim || mz < 0 || mz >= mdim) break;
        }
    }

    /* ---- Deterministic Resolution (zero 64-bit atomics) ---- */
    uint out_flags        = 0u;
    uint out_kills        = 0u;
    uint out_head_kills   = 0u;
    uint out_pierce_kills = 0u;

    if (!is_piercing) {
        float win_t    = simd_min(best_t);
        uint  cand_id  = (win_t <= 1.0f && best_t == win_t) ? best_slot : HORDE_SLOT_NIL;
        uint  win_slot = simd_min(cand_id);
        bool  is_win   = (win_slot != HORDE_SLOT_NIL && best_slot == win_slot && best_t == win_t);
        uint  win_lane = simd_min(is_win ? lane : 32u);
        if (lane == win_lane) {
            horde_ccd_apply_hit(
                win_slot, win_t, best_info, true,
                seg, p0, delta, adir, kind, is_perfect, arrow_gen,
                frame, arch_specs, cull, vis, vel, hp, gen,
                blast_q_out, death_events, death_cnt, hit_events, readback,
                out_flags, out_kills, out_head_kills, out_pierce_kills
            );
            if (kind == ARROW_KIND_STORM) {
                horde_ccd_storm_chain(
                    win_slot, p0 + delta * win_t, seg, frame, arch_specs,
                    cull, vis, vel, hp, gen, cell_starts, cell_counts, sorted_slot,
                    death_events, death_cnt, hit_events, readback,
                    out_flags, out_kills
                );
            }
        }
    } else {
        simdgroup_barrier(mem_flags::mem_threadgroup);
        if (lane == 0u) {
            uint take = min(tg_cnt, min(pierce_left, HORDE_MAX_PIERCE_HITS));
            if (take >= 2u) out_flags |= HIT_FLAG_PIERCE;
            for (uint i = 0u; i < take; ++i) {
                horde_ccd_apply_hit(
                    tg_slot[i], tg_t[i], tg_info[i], (i == 0u),
                    seg, p0, delta, adir, kind, is_perfect, arrow_gen,
                    frame, arch_specs, cull, vis, vel, hp, gen,
                    blast_q_out, death_events, death_cnt, hit_events, readback,
                    out_flags, out_kills, out_head_kills, out_pierce_kills
                );
            }
            if (out_kills >= 6u) out_flags |= HIT_FLAG_SKEWER;
        }
    }

    if (out_kills > 0u) {
        atomic_fetch_add_explicit(&readback.kills_total, out_kills, memory_order_relaxed);
        atomic_fetch_max_explicit(&readback.max_skewer,  out_kills, memory_order_relaxed);
    }
    if (out_head_kills > 0u)   atomic_fetch_add_explicit(&readback.kills_head,   out_head_kills,   memory_order_relaxed);
    if (out_pierce_kills > 0u) atomic_fetch_add_explicit(&readback.kills_pierce, out_pierce_kills, memory_order_relaxed);
    if (out_flags != 0u)        atomic_fetch_or_explicit(&readback.hit_flags,     out_flags,        memory_order_relaxed);
}

/* -------------------------------------------------------------------------- */
/* 12. horde_magnetism (ceil(active_cap/256) TGs x 256 threads)               */
/* -------------------------------------------------------------------------- */

kernel void horde_magnetism(
    constant HordeFrameGpu       &frame      [[buffer(0)]],
    constant HordeArchSpec       *arch_specs [[buffer(1)]],
    device const EnemyCull16     *cull       [[buffer(2)]],
    device const EnemyVis16      *vis        [[buffer(3)]],
    device   HordeCombatReadback &readback   [[buffer(4)]],
    uint gid [[thread_position_in_grid]]
) {
    if (frame.magnet_on == 0u) return;

    uint my_key = HORDE_MAGNET_KEY_NONE;
    if (gid < frame.active_cap) {
        float4 pr = cull[gid].pos_r;
        if (pr.w > 0.0f) {
            EnemyVis16 v = vis[gid];
            uint st = horde_vis_state(v);
            uint arch = horde_vis_arch(v);
            if (!horde_is_ally(arch) && !horde_vis_is_dying(v) && st != AI_STATE_DEAD && st != AI_STATE_DYING) {
                float sc   = float((v.rot_scale >> 20u) & 0x3FFu) * (4.0f / 1023.0f);
                HordeArchSpec spec = arch_specs[arch];

                float3 cam = float3(frame.cam_x, frame.cam_y, frame.cam_z);
                float3 aim = horde_safe_norm3(float3(frame.aim_dx, frame.aim_dy, frame.aim_dz),
                                              float3(0.0f, 0.0f, -1.0f));
                float3 tgt = pr.xyz + float3(0.0f, spec.head_y * sc, 0.0f);
                float3 to_t = tgt - cam;
                float  fwd  = dot(to_t, aim);

                if (fwd >= 2.0f && fwd <= 100.0f) {
                    float lat    = length(to_t - aim * fwd);
                    float td     = clamp((fwd - 25.0f) * (1.0f / 55.0f), 0.0f, 1.0f);
                    float th_max = mix(1.0f, 0.35f, td) * (HORDE_PI / 180.0f);
                    float max_l  = min(0.38f, fwd * tan(th_max));
                    if (lat <= max_l) {
                        float score = (lat / max(max_l, 1e-4f)) * 0.90f + (fwd * 0.01f) * 0.10f;
                        if (arch == HORDE_ARCH_BEARER) {
                            score *= 0.55f;
                        } else if (arch == HORDE_ARCH_COLOSSUS) {
                            score *= 0.70f;
                        }
                        uint score_u14 = min(uint(clamp(score, 0.0f, 1.0f) * 16382.0f + 0.5f), 16382u);
                        my_key = HORDE_MAGNET_KEY_PACK(score_u14, gid);
                    }
                }
            }
        }
    }

    uint sg_best = simd_min(my_key);
    if (simd_is_first() && sg_best < HORDE_MAGNET_KEY_NONE) {
        atomic_fetch_min_explicit(&readback.best_magnet_key, sg_best, memory_order_relaxed);
    }
}

/* -------------------------------------------------------------------------- */
/* 13. horde_resolve_attachments (ceil(attach_count/64) TGs x 64 threads)     */
/* -------------------------------------------------------------------------- */

kernel void horde_resolve_attachments(
    constant HordeBatchHeader &batch_hdr       [[buffer(0)]],
    constant HordeAttachment  *attachments     [[buffer(1)]],
    constant PartPivot        *pivots          [[buffer(2)]],
    device const EnemyCull16  *cull            [[buffer(3)]],
    device const EnemyVis16   *vis             [[buffer(4)]],
    device const uint         *gen             [[buffer(5)]],
    device   HordeTrs32       *resolved_arrows [[buffer(6)]],
    uint gid [[thread_position_in_grid]]
) {
    uint cnt = min(batch_hdr.attach_count, HORDE_MAX_ATTACHMENTS);
    if (gid >= cnt) return;

    HordeAttachment att = attachments[gid];
    if ((att.flags & 1u) == 0u || att.host.gen == 0u || att.host.index >= batch_hdr.active_cap) {
        resolved_arrows[gid] = HordeTrs32{ 0.0f, 0.0f, 0.0f, -1.0f, 0.0f, 0.0f, 0.0f, 1.0f };
        return;
    }

    uint   slot = att.host.index;
    float4 pr   = cull[slot].pos_r;
    EnemyVis16 vr = vis[slot];
    HordeVisUnpacked u = horde_unpack_vis16(vr);

    bool host_alive = (gen[slot] == att.host.gen)
                   && (pr.w > 0.0f)
                   && !horde_vis_is_dying(vr)
                   && (u.state != AI_STATE_DEAD)
                   && (u.state != AI_STATE_DYING);

    uint pid        = min(uint(att.part_id), HORDE_PARTS_PER_ARCH - 1u);
    uint part_alive = (u.part_mask >> pid) & 1u;

    if (!host_alive || part_alive == 0u) {
        float out_s = (att.policy == HORDE_ATTACH_DROP) ? 0.0f : -1.0f;
        resolved_arrows[gid] = HordeTrs32{
            pr.x, pr.y, pr.z, out_s,
            att.qx, att.qy, att.qz, att.qw
        };
        return;
    }

    HordeArchSpec spec = horde_default_arch_spec(u.arch);
    float speed_norm   = clamp(u.speed / max(spec.speed_max, 0.1f), 0.0f, 1.5f);
    float3 rest_piv, anim_piv;
    float3x3 part_R;
    horde_eval_part_transform(
        pivots[u.arch * HORDE_PARTS_PER_ARCH + pid],
        u.phase, speed_norm, u.state, 1u,
        rest_piv, anim_piv, part_R
    );

    float    eff_scale = u.scale * horde_fuse_swell(u.state, u.fuse_ticks);
    float3   local_p   = float3(att.lx, att.ly, att.lz);
    float3   anim_p    = anim_piv + part_R * (local_p - rest_piv);
    float3x3 root_R    = horde_yaw_pitch_mat(u.yaw, u.pitch);
    float3   world_p   = pr.xyz + root_R * (anim_p * eff_scale);

    /* Orthonormalize part_R in case mode == 6 (uniform breathe scale). */
    float3x3 part_ortho = float3x3(
        horde_safe_norm3(part_R[0], float3(1.0f, 0.0f, 0.0f)),
        horde_safe_norm3(part_R[1], float3(0.0f, 1.0f, 0.0f)),
        horde_safe_norm3(part_R[2], float3(0.0f, 0.0f, 1.0f))
    );
    float4 q_host  = horde_mat3_to_quat(root_R * part_ortho);
    float4 q_local = float4(att.qx, att.qy, att.qz, att.qw);
    float4 q_world = horde_quat_mul(q_host, q_local);

    if (att.wobble_t > 0.0f && att.wobble_t < 0.6f) {
        float wob   = exp(-att.wobble_t * 9.0f) * sin(att.wobble_t * 52.0f) * 0.14f;
        float4 qw   = float4(sin(0.5f * wob), 0.0f, 0.0f, cos(0.5f * wob));
        q_world     = horde_quat_mul(q_world, qw);
    }
    float ql2 = dot(q_world, q_world);
    q_world = (ql2 > 1e-12f) ? (q_world * rsqrt(ql2)) : float4(0.0f, 0.0f, 0.0f, 1.0f);

    resolved_arrows[gid] = HordeTrs32{
        world_p.x, world_p.y, world_p.z, 1.0f,
        q_world.x, q_world.y, q_world.z, q_world.w
    };
}

/* -------------------------------------------------------------------------- */
/* 14. horde_digest (ceil(active_cap/256) TGs x 256 threads; optional)        */
/* -------------------------------------------------------------------------- */

kernel void horde_digest(
    constant HordeFrameGpu   &frame    [[buffer(0)]],
    device const EnemyCull16 *cull     [[buffer(1)]],
    device const int         *hp       [[buffer(2)]],
    device   HordeCounters   &counters [[buffer(3)]],
    uint gid [[thread_position_in_grid]]
) {
    uint h_lo = 0u;
    uint h_hi = 0u;
    if (gid < frame.active_cap) {
        float4 pr = cull[gid].pos_r;
        if (pr.w > 0.0f) {
            uint h = horde_pcg_hash(gid ^ 0x9E3779B9u);
            h = horde_pcg_hash(h ^ as_type<uint>(pr.x));
            h = horde_pcg_hash(h ^ as_type<uint>(pr.y));
            h = horde_pcg_hash(h ^ as_type<uint>(pr.z));
            h = horde_pcg_hash(h ^ as_type<uint>(pr.w));
            h = horde_pcg_hash(h ^ as_type<uint>(hp[gid]));
            h_lo = h;
            h_hi = horde_pcg_hash(h + 0x85EBCA6Bu);
        }
    }

    /* Order-independent commutative/associative 64-bit (uint2) reduction. */
    uint sg_lo = simd_xor(h_lo);
    uint sg_hi = simd_sum(h_hi);
    if (simd_is_first()) {
        if (sg_lo != 0u) atomic_fetch_xor_explicit(&counters.digest_lo, sg_lo, memory_order_relaxed);
        if (sg_hi != 0u) atomic_fetch_add_explicit(&counters.digest_hi, sg_hi, memory_order_relaxed);
    }
}
