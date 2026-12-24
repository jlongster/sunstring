/*
 * bow Wave 8 — GPU Horde 3D Ray-Pick, Live SoA Inspector & 3D Debug Overlays
 *
 * Compile:
 *   xcrun -sdk macosx metal -std=metal3.2 -mmacosx-version-min=15.0 -O3 \
 *     -fno-fast-math -Wall -Wextra -Werror \
 *     -I bow_mac/mac -I shaders -I shaders/lib -c shaders/ed_horde_inspect.metal
 *
 * Invariants:
 *   - ZERO 3-lane vectors in ANY GPU buffer struct (float3 only in locals/params).
 *   - Apple7 (M1 Pro): 32-bit relaxed atomics only (NO 64-bit atomics).
 *   - Runs identically whether the horde simulation is live or paused.
 *   - Depth remap strictly obeys z_win = 0.04 + 0.96 * z_ndc (ed_depth_to_ndc).
 *
 * Entry points:
 *   1. ed_horde_inspect_clear_cs   (1 TG x 64)
 *   2. ed_horde_pick_cs            (ceil(active_cap / 256) TGs x 256)
 *   3. ed_horde_inspect_gather_cs  (1 TG x 64)
 *   4. ed_horde_page_gather_cs     (1 TG x 64)
 *   5. ed_dbg_flow_arrows_cs       (2D grid around focus)
 *   6. ed_dbg_sdf_contour_cs       (2D grid around focus)
 *   7. ed_dbg_bvh4_cs              (ceil(bvh_node_count / 64) TGs x 64)
 *   8. ed_dbg_hgrid_cs             (ceil(HGRID_MACRO_CELLS / 64) TGs x 64)
 *   9. ed_dbg_horde_colliders_cs   (ceil(active_cap / 256) TGs x 256)
 *  10. ed_dbg_lines_vs / ed_dbg_lines_fs
 *  11. ed_dbg_sdf_overlay_vs / ed_dbg_sdf_overlay_fs
 */

#include <metal_stdlib>
using namespace metal;

#include "horde_common.h"
#include "ed_anim_abi.h"

/* -------------------------------------------------------------------------- */
/* Local GPU-Shared Parameter Structs (16 B-aligned, zero 3-lane vectors)     */
/* -------------------------------------------------------------------------- */

struct alignas(16) EdHordePageReq { /* 16 B */
    uint start_slot;
    uint max_out;      /* e.g. 64 */
    uint arch_filter;  /* 0..7, or 0xFFu = all */
    uint active_cap;
};

struct alignas(16) EdDebugOverlayParams { /* 64 B */
    float4 cam_pos_r;       /* xyz = camera pos, w = near_z */
    float4 focus_pos_r;     /* xyz = overlay center, w = radius (m) */
    uint   overlay_mask;    /* ED_DBG_OV_* */
    uint   bvh_depth_max;   /* 0..12 */
    uint   hgrid_tier_mask; /* bits 0..3 = L0/L1/L2/AIR */
    uint   max_lines;       /* <= ED_MAX_DEBUG_LINES */
    uint   bvh_node_count;
    float  grid_step_m;     /* flow/sdf sample spacing (m) */
    float  sdf_iso_step_m;  /* contour spacing (m, default 2.0) */
    uint   grid_dim;        /* samples per axis (e.g. 32 or 64) */
};

static_assert(sizeof(EdHordePageReq)       == 16, "EdHordePageReq size");
static_assert(sizeof(EdDebugOverlayParams) == 64, "EdDebugOverlayParams size");

/* -------------------------------------------------------------------------- */
/* Exact sRGB -> Linear & Analytic Ray Helpers                                */
/* -------------------------------------------------------------------------- */

static inline float ed_srgb_ch_to_lin(float c) {
    return (c <= 0.04045f) ? (c * (1.0f / 12.92f))
                           : pow((c + 0.055f) * (1.0f / 1.055f), 2.4f);
}

static inline float4 ed_unpack_argb_lin_pm(uint argb) {
    float a = float((argb >> 24u) & 0xFFu) * (1.0f / 255.0f);
    float r = ed_srgb_ch_to_lin(float((argb >> 16u) & 0xFFu) * (1.0f / 255.0f));
    float g = ed_srgb_ch_to_lin(float((argb >>  8u) & 0xFFu) * (1.0f / 255.0f));
    float b = ed_srgb_ch_to_lin(float( argb         & 0xFFu) * (1.0f / 255.0f));
    return float4(r * a, g * a, b * a, a);
}

static inline uint ed_pack_argb_u8(float r, float g, float b, float a) {
    uint ur = uint(clamp(r, 0.0f, 1.0f) * 255.0f + 0.5f);
    uint ug = uint(clamp(g, 0.0f, 1.0f) * 255.0f + 0.5f);
    uint ub = uint(clamp(b, 0.0f, 1.0f) * 255.0f + 0.5f);
    uint ua = uint(clamp(a, 0.0f, 1.0f) * 255.0f + 0.5f);
    return (ua << 24u) | (ur << 16u) | (ug << 8u) | ub;
}

static inline float ed_ray_sphere_t(float3 ro, float3 rd, float3 c, float r, float t_max) {
    float3 oc = ro - c;
    float  b  = dot(oc, rd);
    float  cc = dot(oc, oc) - r * r;
    if (cc > 0.0f && b > 0.0f) return -1.0f;
    float disc = b * b - cc;
    if (disc < 0.0f) return -1.0f;
    float s = sqrt(disc);
    float t = -b - s;
    if (t < 0.0f) t = 0.0f; /* ray starts inside sphere */
    return (t <= t_max) ? t : -1.0f;
}

/* Analytic ray vs vertical capsule (segment a=(cx, y0, cz) -> b=(cx, y1, cz), radius r). */
static inline float ed_ray_vcapsule_t(float3 ro, float3 rd, float3 base, float r, float h, float t_max) {
    float y0 = base.y + r;
    float y1 = max(y0, base.y + h - r);
    float best = -1.0f;

    /* Infinite vertical cylinder slab in XZ */
    float2 oc_xz = ro.xz - base.xz;
    float2 rd_xz = rd.xz;
    float  a     = dot(rd_xz, rd_xz);
    if (a > 1e-8f) {
        float b    = dot(oc_xz, rd_xz);
        float c    = dot(oc_xz, oc_xz) - r * r;
        float disc = b * b - a * c;
        if (disc >= 0.0f) {
            float s = sqrt(disc);
            float t = (-b - s) / a;
            if (t >= 0.0f && t <= t_max) {
                float y = ro.y + rd.y * t;
                if (y >= y0 && y <= y1) {
                    best = t;
                }
            }
        }
    }

    /* Bottom & top hemisphere caps */
    float tb = ed_ray_sphere_t(ro, rd, float3(base.x, y0, base.z), r, t_max);
    if (tb >= 0.0f && (best < 0.0f || tb < best)) best = tb;
    if (y1 > y0 + 1e-4f) {
        float tt = ed_ray_sphere_t(ro, rd, float3(base.x, y1, base.z), r, t_max);
        if (tt >= 0.0f && (best < 0.0f || tt < best)) best = tt;
    }
    return best;
}

static inline EdHordeSnap64 ed_read_snap64(
    uint slot,
    device const EnemyCull16 *cull,
    device const EnemyVis16  *vis,
    device const EnemyVel16  *vel,
    device const atomic_int  *hp,
    device const uint        *gen
) {
    EdHordeSnap64 s;
    float4 pr     = cull[slot].pos_r;
    EnemyVis16 v  = vis[slot];
    EnemyVel16 ev = vel[slot];
    s.px          = pr.x;
    s.py          = pr.y;
    s.pz          = pr.z;
    s.radius      = pr.w;
    s.rot_scale   = v.rot_scale;
    s.anim_state  = v.anim_state;
    s.fx_mask     = v.fx_mask;
    s.death_fuse  = v.death_fuse;
    s.vx          = float(ev.vel_disp.x);
    s.vy          = float(ev.vel_disp.y);
    s.vz          = float(ev.vel_disp.z);
    s.speed       = float(ev.vel_disp.w);
    s.ai_bits     = ev.ai_bits;
    s.ai_timers   = ev.ai_timers;
    s.hp          = atomic_load_explicit(&hp[slot], memory_order_relaxed);
    s.gen         = gen[slot];
    return s;
}

static inline EdHordeSnap64 ed_empty_snap64() {
    EdHordeSnap64 s = {};
    s.radius = -1.0f;
    return s;
}

static inline void ed_push_line(
    device EdDebugLine *lines,
    device atomic_uint *line_count,
    uint max_lines,
    float3 a,
    float3 b,
    uint col_a,
    uint col_b
) {
    uint idx = atomic_fetch_add_explicit(line_count, 1u, memory_order_relaxed);
    if (idx < max_lines) {
        EdDebugLine dl;
        dl.ax = a.x; dl.ay = a.y; dl.az = a.z; dl.rgba_a = col_a;
        dl.bx = b.x; dl.by = b.y; dl.bz = b.z; dl.rgba_b = col_b;
        lines[idx] = dl;
    }
}

static inline void ed_push_aabb(
    device EdDebugLine *lines,
    device atomic_uint *line_count,
    uint max_lines,
    float3 mn,
    float3 mx,
    uint col
) {
    uint base = atomic_fetch_add_explicit(line_count, 12u, memory_order_relaxed);
    if (base >= max_lines) return;
    float3 c0 = float3(mn.x, mn.y, mn.z);
    float3 c1 = float3(mx.x, mn.y, mn.z);
    float3 c2 = float3(mx.x, mn.y, mx.z);
    float3 c3 = float3(mn.x, mn.y, mx.z);
    float3 c4 = float3(mn.x, mx.y, mn.z);
    float3 c5 = float3(mx.x, mx.y, mn.z);
    float3 c6 = float3(mx.x, mx.y, mx.z);
    float3 c7 = float3(mn.x, mx.y, mx.z);
    const float3 ea[12] = { c0, c1, c2, c3, c4, c5, c6, c7, c0, c1, c2, c3 };
    const float3 eb[12] = { c1, c2, c3, c0, c5, c6, c7, c4, c4, c5, c6, c7 };
    for (uint i = 0u; i < 12u; ++i) {
        uint dst = base + i;
        if (dst < max_lines) {
            EdDebugLine dl;
            dl.ax = ea[i].x; dl.ay = ea[i].y; dl.az = ea[i].z; dl.rgba_a = col;
            dl.bx = eb[i].x; dl.by = eb[i].y; dl.bz = eb[i].z; dl.rgba_b = col;
            lines[dst] = dl;
        }
    }
}

static inline uint ed_lod_color(uint lod) {
    switch (lod) {
        case 0u: return 0xFF34D399u; /* LOD0 emerald */
        case 1u: return 0xFF22D3EEu; /* LOD1 cyan */
        case 2u: return 0xFFFBBF24u; /* LOD2 amber */
        case 3u: return 0xFFFB923Cu; /* LOD3 orange */
        default: return 0xFFE879F9u; /* LOD4 magenta */
    }
}

/* -------------------------------------------------------------------------- */
/* 1. Clear & Telemetry Snapshot (1 TG x 64 threads)                          */
/* -------------------------------------------------------------------------- */

kernel void ed_horde_inspect_clear_cs(
    constant HordeFrameGpu        &frame         [[buffer(0)]],
    constant EdHordeInspectReq    &req           [[buffer(1)]],
    device const HordeCounters    &counters      [[buffer(2)]],
    device const HordeBlastQueue  &blast_q       [[buffer(3)]],
    device const uint             *bucket_counts [[buffer(4)]],
    device atomic_uint            *arch_accum    [[buffer(5)]], /* [ED_MAX_ARCHES] */
    device EdHordeInspectOut      &out           [[buffer(6)]],
    uint tid [[thread_index_in_threadgroup]]
) {
    if (tid == 0u) {
        out.frame_tick = frame.tick;
        out.pick_seq   = req.pick_seq;
        atomic_store_explicit(&out.best_key, ED_PICK_KEY_NONE, memory_order_relaxed);
        out.hit_gen        = 0u;
        out.hit_t          = -1.0f;
        out.hit_x          = 0.0f;
        out.hit_y          = 0.0f;
        out.hit_z          = 0.0f;
        out.vis_main       = atomic_load_explicit(&counters.visible_main,   memory_order_relaxed);
        out.vis_shadow     = atomic_load_explicit(&counters.visible_shadow, memory_order_relaxed);
        out.vis_dying      = atomic_load_explicit(&counters.visible_dying,  memory_order_relaxed);
        out.vis_lod4       = atomic_load_explicit(&counters.visible_lod4,   memory_order_relaxed);
        out.overflow_flags = atomic_load_explicit(&counters.overflow_flags, memory_order_relaxed);
        out.blast_q_len    = atomic_load_explicit(&blast_q.hdr.count,       memory_order_relaxed);
        out.blast_q_ovf    = atomic_load_explicit(&blast_q.hdr.overflow,    memory_order_relaxed);
        out.pad0           = 0u;
    }
    if (tid < HORDE_TOTAL_BUCKETS) {
        out.bucket_counts[tid] = bucket_counts[tid];
    }
    if (tid < ED_MAX_ARCHES) {
        out.arch_alive[tid] = 0u;
        atomic_store_explicit(&arch_accum[tid], 0u, memory_order_relaxed);
    }
    if (tid < ED_MAX_WATCH) {
        out.snaps[tid] = ed_empty_snap64();
    }
}

/* -------------------------------------------------------------------------- */
/* 2. 3D GPU Ray-Pick + Per-Arch Live Count (ceil(active_cap/256) TGs x 256)  */
/* -------------------------------------------------------------------------- */

kernel void ed_horde_pick_cs(
    constant HordeFrameGpu     &frame      [[buffer(0)]],
    constant EdHordeInspectReq &req        [[buffer(1)]],
    constant HordeArchSpec     *arch_specs [[buffer(2)]],
    device const EnemyCull16   *cull       [[buffer(3)]],
    device const EnemyVis16    *vis        [[buffer(4)]],
    device atomic_uint         *arch_accum [[buffer(5)]], /* [ED_MAX_ARCHES] */
    device EdHordeInspectOut   &out        [[buffer(6)]],
    uint gid [[thread_position_in_grid]],
    uint tid [[thread_index_in_threadgroup]]
) {
    threadgroup atomic_uint tg_arch[ED_MAX_ARCHES];
    if (tid < ED_MAX_ARCHES) {
        atomic_store_explicit(&tg_arch[tid], 0u, memory_order_relaxed);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    uint local_key = ED_PICK_KEY_NONE;
    const bool do_pick = (req.pick_seq != 0u);
    const float t_cap  = clamp(req.t_max > 0.0f ? req.t_max : ED_FAR_Z, 0.05f, ED_FAR_Z);
    const float3 ro    = float3(req.ro_x, req.ro_y, req.ro_z);
    const float3 rd    = float3(req.rd_x, req.rd_y, req.rd_z);
    const float  pad_k = max(req.pad_r, 0.0f);

    if (gid < frame.active_cap) {
        float4 pr = cull[gid].pos_r;
        if (pr.w > 0.0f && isfinite(pr.x) && isfinite(pr.y) && isfinite(pr.z)) {
            EnemyVis16 v = vis[gid];
            uint arch_raw = (v.anim_state >> 20u) & 0x7u;
            uint state    = (v.anim_state >> 16u) & 0xFu;
            if (state != AI_STATE_DEAD) {
                atomic_fetch_add_explicit(&tg_arch[arch_raw], 1u, memory_order_relaxed);

                if (do_pick && gid <= 0x3FFFFu) {
                    uint arch_idx = min(arch_raw, HORDE_ARCH_COUNT - 1u);
                    HordeArchSpec spec = arch_specs[arch_idx];
                    uint  scale_q = (v.rot_scale >> 20u) & 0x3FFu;
                    float scale   = max(0.05f, float(scale_q) * (4.0f / 1023.0f));
                    float r       = max(pr.w, spec.radius * scale);
                    float h       = max(spec.height * scale, r * 1.5f);

                    /* Fast bounding-sphere reject with distance-scaled pixel-cone pad. */
                    float3 center = float3(pr.x, pr.y + 0.5f * h, pr.z);
                    float3 to_c   = center - ro;
                    float  proj_t = dot(to_c, rd);
                    float  cone_r = pad_k * max(proj_t, 1.0f);
                    float  br     = 0.5f * h + r + cone_r;

                    if (proj_t + br >= 0.0f && proj_t - br <= t_cap) {
                        float3 perp = to_c - rd * proj_t;
                        if (dot(perp, perp) <= br * br) {
                            float t_hit = ed_ray_vcapsule_t(ro, rd, pr.xyz, r + cone_r, h, t_cap);
                            float3 wp_c = float3(pr.x, pr.y + spec.head_y * scale, pr.z);
                            float  wp_r = max(spec.head_r * scale, 0.05f) + cone_r;
                            float  t_wp = ed_ray_sphere_t(ro, rd, wp_c, wp_r, t_cap);
                            if (t_wp >= 0.0f && (t_hit < 0.0f || t_wp < t_hit)) {
                                t_hit = t_wp;
                            }
                            if (t_hit >= 0.0f && t_hit <= t_cap) {
                                /* 14-bit depth: 3.17 cm/LSB @ 520 m; reserve 0x3FFF for NONE. */
                                float tn  = clamp(t_hit * (1.0f / ED_FAR_Z), 0.0f, 1.0f);
                                uint  t14 = min(0x3FFEu, uint(tn * 16382.0f + 0.5f));
                                local_key = ED_PICK_PACK(t14, gid);
                            }
                        }
                    }
                }
            }
        }
    }

    /* SIMD32-reduced 32-bit atomic_fetch_min (at most 1 atomic per 32 lanes). */
    if (do_pick) {
        uint best_simd = simd_min(local_key);
        if (best_simd != ED_PICK_KEY_NONE && simd_is_first()) {
            atomic_fetch_min_explicit(&out.best_key, best_simd, memory_order_relaxed);
        }
    }

    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (tid < ED_MAX_ARCHES) {
        uint c = atomic_load_explicit(&tg_arch[tid], memory_order_relaxed);
        if (c > 0u) {
            atomic_fetch_add_explicit(&arch_accum[tid], c, memory_order_relaxed);
        }
    }
}

/* -------------------------------------------------------------------------- */
/* 3. Gather Pick Winner + Watched SoA Snapshots (1 TG x 64 threads)          */
/* -------------------------------------------------------------------------- */

kernel void ed_horde_inspect_gather_cs(
    constant HordeFrameGpu     &frame      [[buffer(0)]],
    constant EdHordeInspectReq &req        [[buffer(1)]],
    constant HordeArchSpec     *arch_specs [[buffer(2)]],
    device const EnemyCull16   *cull       [[buffer(3)]],
    device const EnemyVis16    *vis        [[buffer(4)]],
    device const EnemyVel16    *vel        [[buffer(5)]],
    device const atomic_int    *hp         [[buffer(6)]],
    device const uint          *gen        [[buffer(7)]],
    device const atomic_uint   *arch_accum [[buffer(8)]], /* [ED_MAX_ARCHES] */
    device EdHordeInspectOut   &out        [[buffer(9)]],
    uint tid [[thread_index_in_threadgroup]]
) {
    if (tid < ED_MAX_ARCHES) {
        out.arch_alive[tid] = atomic_load_explicit(&arch_accum[tid], memory_order_relaxed);
    }

    uint best_key = atomic_load_explicit(&out.best_key, memory_order_relaxed);
    uint hit_slot = (best_key != ED_PICK_KEY_NONE) ? ED_PICK_SLOT(best_key) : HORDE_SLOT_NIL;

    if (tid == 0u && hit_slot < frame.active_cap) {
        float3 ro = float3(req.ro_x, req.ro_y, req.ro_z);
        float3 rd = float3(req.rd_x, req.rd_y, req.rd_z);
        float  t_q = float(ED_PICK_T14(best_key)) * (ED_FAR_Z / 16382.0f);
        float4 pr = cull[hit_slot].pos_r;
        EnemyVis16 v = vis[hit_slot];
        uint  arch_idx = min((v.anim_state >> 20u) & 0x7u, HORDE_ARCH_COUNT - 1u);
        float scale = max(0.05f, float((v.rot_scale >> 20u) & 0x3FFu) * (4.0f / 1023.0f));
        float r = max(pr.w, arch_specs[arch_idx].radius * scale);
        float h = max(arch_specs[arch_idx].height * scale, r * 1.5f);
        float t_exact = ed_ray_vcapsule_t(ro, rd, pr.xyz, r, h, ED_FAR_Z);
        float t_final = (t_exact >= 0.0f) ? t_exact : t_q;
        float3 hp_ws  = ro + rd * t_final;

        out.hit_gen = gen[hit_slot];
        out.hit_t   = t_final;
        out.hit_x   = hp_ws.x;
        out.hit_y   = hp_ws.y;
        out.hit_z   = hp_ws.z;
    }

    if (tid < ED_MAX_WATCH) {
        uint wcnt = min(req.watch_count, ED_MAX_WATCH);
        uint ws   = (tid < wcnt) ? req.watch_slots[tid] : HORDE_SLOT_NIL;
        /* Instant 1-roundtrip snapshot for a freshly picked creature when slot 0 is open. */
        if (tid == 0u && req.pick_seq != 0u && hit_slot < frame.active_cap) {
            ws = hit_slot;
        }
        if (ws < frame.active_cap) {
            out.snaps[tid] = ed_read_snap64(ws, cull, vis, vel, hp, gen);
        } else {
            out.snaps[tid] = ed_empty_snap64();
        }
    }
}

/* -------------------------------------------------------------------------- */
/* 4. Optional Paged 64-Row Live Window Gather (1 TG x 64 threads)            */
/* -------------------------------------------------------------------------- */

kernel void ed_horde_page_gather_cs(
    constant EdHordePageReq  &preq      [[buffer(0)]],
    device const EnemyCull16 *cull      [[buffer(1)]],
    device const EnemyVis16  *vis       [[buffer(2)]],
    device const EnemyVel16  *vel       [[buffer(3)]],
    device const atomic_int  *hp        [[buffer(4)]],
    device const uint        *gen       [[buffer(5)]],
    device EdHordeSnap64     *out_snaps [[buffer(6)]],
    device uint              *out_slots [[buffer(7)]],
    device atomic_uint       *out_count [[buffer(8)]],
    uint tid [[thread_index_in_threadgroup]]
) {
    if (tid == 0u) {
        atomic_store_explicit(out_count, 0u, memory_order_relaxed);
    }
    threadgroup_barrier(mem_flags::mem_device);

    const uint cap     = preq.active_cap;
    const uint max_out = min(preq.max_out, 64u);
    const uint stride  = 64u;
    /* Bounded linear scan (up to 4096 slots per page request) so cost stays < 5 us. */
    const uint scan_end = min(cap, preq.start_slot + 4096u);

    for (uint s = preq.start_slot + tid; s < scan_end; s += stride) {
        if (atomic_load_explicit(out_count, memory_order_relaxed) >= max_out) break;
        float4 pr = cull[s].pos_r;
        if (pr.w <= 0.0f) continue;
        EnemyVis16 v = vis[s];
        uint arch  = (v.anim_state >> 20u) & 0x7u;
        uint state = (v.anim_state >> 16u) & 0xFu;
        if (state == AI_STATE_DEAD) continue;
        if (preq.arch_filter != 0xFFu && arch != preq.arch_filter) continue;

        uint dst = atomic_fetch_add_explicit(out_count, 1u, memory_order_relaxed);
        if (dst < max_out) {
            out_slots[dst] = s;
            out_snaps[dst] = ed_read_snap64(s, cull, vis, vel, hp, gen);
        }
    }
}

/* -------------------------------------------------------------------------- */
/* 5. Debug Overlay: FlowField Arrows (2D dispatch grid_dim x grid_dim)       */
/* -------------------------------------------------------------------------- */

kernel void ed_dbg_flow_arrows_cs(
    constant EdDebugOverlayParams &p           [[buffer(0)]],
    device EdDebugLine            *lines       [[buffer(1)]],
    device atomic_uint            *line_count  [[buffer(2)]],
    texture2d<float>               terrain_sdf [[texture(0)]],
    texture2d<float>               flow_tex    [[texture(1)]],
    sampler                        lin_clamp   [[sampler(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= p.grid_dim || gid.y >= p.grid_dim) return;
    float step = max(p.grid_step_m, 0.5f);
    float half_n = 0.5f * float(p.grid_dim - 1u);
    float2 base_xz = floor(p.focus_pos_r.xz / step) * step;
    float2 xz = base_xz + (float2(gid) - float2(half_n)) * step;
    if (abs(xz.x) > HORDE_WORLD_HALF - 1.0f || abs(xz.y) > HORDE_WORLD_HALF - 1.0f) return;

    float2 uv   = horde_world_to_uv(xz);
    float4 ts   = terrain_sdf.sample(lin_clamp, uv, level(0.0f));
    float2 flow = flow_tex.sample(lin_clamp, uv, level(0.0f)).xy;
    float  mag  = length(flow);
    if (mag < 0.05f) return;

    float2 dir  = flow / mag;
    float2 perp = float2(-dir.y, dir.x);
    float  len  = step * 0.68f * clamp(mag, 0.25f, 1.0f);
    float  y    = ts.x + 0.18f;

    float3 a   = float3(xz.x, y, xz.y);
    float3 b   = float3(xz.x + dir.x * len, y, xz.y + dir.y * len);
    float  bl  = len * 0.28f;
    float3 l0  = b - float3(dir.x, 0.0f, dir.y) * bl + float3(perp.x, 0.0f, perp.y) * (bl * 0.65f);
    float3 r0  = b - float3(dir.x, 0.0f, dir.y) * bl - float3(perp.x, 0.0f, perp.y) * (bl * 0.65f);

    uint col_tail = (ts.y < 0.0f) ? 0xAAF87171u : 0xAA22D3EEu;
    uint col_tip  = (ts.y < 0.0f) ? 0xFFFF3B5Cu : ed_pack_argb_u8(
        mix(0.14f, 0.94f, mag), mix(0.83f, 0.70f, mag), mix(0.93f, 0.30f, mag), 0.95f);

    ed_push_line(lines, line_count, p.max_lines, a, b, col_tail, col_tip);
    ed_push_line(lines, line_count, p.max_lines, b, l0, col_tip, col_tip);
    ed_push_line(lines, line_count, p.max_lines, b, r0, col_tip, col_tip);
}

/* -------------------------------------------------------------------------- */
/* 6. Debug Overlay: terrain_sdf Iso-Contours (2D dispatch)                   */
/* -------------------------------------------------------------------------- */

kernel void ed_dbg_sdf_contour_cs(
    constant EdDebugOverlayParams &p           [[buffer(0)]],
    device EdDebugLine            *lines       [[buffer(1)]],
    device atomic_uint            *line_count  [[buffer(2)]],
    texture2d<float>               terrain_sdf [[texture(0)]],
    sampler                        lin_clamp   [[sampler(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x + 1u >= p.grid_dim || gid.y + 1u >= p.grid_dim) return;
    float step   = max(p.grid_step_m, 0.5f);
    float iso_s  = max(p.sdf_iso_step_m, 0.5f);
    float half_n = 0.5f * float(p.grid_dim - 1u);
    float2 base_xz = floor(p.focus_pos_r.xz / step) * step;
    float2 p00 = base_xz + (float2(gid) - float2(half_n)) * step;
    if (abs(p00.x) > HORDE_WORLD_HALF - step || abs(p00.y) > HORDE_WORLD_HALF - step) return;

    float2 p10 = p00 + float2(step, 0.0f);
    float2 p01 = p00 + float2(0.0f, step);
    float2 p11 = p00 + float2(step, step);

    float4 s00 = terrain_sdf.sample(lin_clamp, horde_world_to_uv(p00), level(0.0f));
    float4 s10 = terrain_sdf.sample(lin_clamp, horde_world_to_uv(p10), level(0.0f));
    float4 s01 = terrain_sdf.sample(lin_clamp, horde_world_to_uv(p01), level(0.0f));
    float4 s11 = terrain_sdf.sample(lin_clamp, horde_world_to_uv(p11), level(0.0f));

    /* Check 4 iso-levels: 0 (obstacle wall), +1*iso, +2*iso, +4*iso. */
    const float levels[4] = { 0.0f, iso_s, iso_s * 2.0f, iso_s * 4.0f };
    const uint  cols[4]   = { 0xFFF87171u, 0xCCFBBF24u, 0x9934D399u, 0x6622D3EEu };

    for (uint li = 0u; li < 4u; ++li) {
        float lv = levels[li];
        float d0 = s00.y - lv, d1 = s10.y - lv, d2 = s11.y - lv, d3 = s01.y - lv;
        float3 pts[4];
        uint cnt = 0u;
        if ((d0 < 0.0f) != (d1 < 0.0f)) {
            float t = d0 / (d0 - d1);
            pts[cnt++] = float3(mix(p00.x, p10.x, t), mix(s00.x, s10.x, t) + 0.14f, p00.y);
        }
        if ((d1 < 0.0f) != (d2 < 0.0f)) {
            float t = d1 / (d1 - d2);
            pts[cnt++] = float3(p10.x, mix(s10.x, s11.x, t) + 0.14f, mix(p10.y, p11.y, t));
        }
        if ((d2 < 0.0f) != (d3 < 0.0f)) {
            float t = d2 / (d2 - d3);
            pts[cnt++] = float3(mix(p11.x, p01.x, t), mix(s11.x, s01.x, t) + 0.14f, p11.y);
        }
        if ((d3 < 0.0f) != (d0 < 0.0f)) {
            float t = d3 / (d3 - d0);
            pts[cnt++] = float3(p00.x, mix(s01.x, s00.x, t) + 0.14f, mix(p01.y, p00.y, t));
        }
        if (cnt >= 2u) {
            ed_push_line(lines, line_count, p.max_lines, pts[0], pts[1], cols[li], cols[li]);
        }
        if (cnt == 4u) {
            ed_push_line(lines, line_count, p.max_lines, pts[2], pts[3], cols[li], cols[li]);
        }
    }
}

/* -------------------------------------------------------------------------- */
/* 7. Debug Overlay: BVH4 AABBs                                               */
/* -------------------------------------------------------------------------- */

kernel void ed_dbg_bvh4_cs(
    constant EdDebugOverlayParams &p          [[buffer(0)]],
    device const HordeBvh4Node    *nodes      [[buffer(1)]],
    device EdDebugLine            *lines      [[buffer(2)]],
    device atomic_uint            *line_count [[buffer(3)]],
    uint gid [[thread_position_in_grid]]
) {
    if (gid >= p.bvh_node_count) return;
    HordeBvh4Node n = nodes[gid];
    float max_r2 = p.focus_pos_r.w * p.focus_pos_r.w;

    for (uint k = 0u; k < 4u; ++k) {
        float3 mn = float3(n.min_x[k], n.min_y[k], n.min_z[k]);
        float3 mx = float3(n.max_x[k], n.max_y[k], n.max_z[k]);
        if (!(mx.x >= mn.x && mx.y >= mn.y && mx.z >= mn.z)) continue;
        float3 c = 0.5f * (mn + mx);
        float3 d = c - p.focus_pos_r.xyz;
        if (dot(d, d) > max_r2 && gid != 0u) continue;

        bool is_leaf = (n.child[k] & 0x80000000u) != 0u;
        uint depth_hint = (n.meta[k] >> 16u) & 0xFFu;
        if (p.bvh_depth_max > 0u && depth_hint > p.bvh_depth_max) continue;
        uint col = is_leaf ? 0xCC34D399u : 0x885E9EFFu;
        ed_push_aabb(lines, line_count, p.max_lines, mn, mx, col);
    }
}

/* -------------------------------------------------------------------------- */
/* 8. Debug Overlay: HGrid Occupied Macro-Cells                               */
/* -------------------------------------------------------------------------- */

kernel void ed_dbg_hgrid_cs(
    constant EdDebugOverlayParams &p           [[buffer(0)]],
    device const HordeMacroCell   *macro_cells [[buffer(1)]],
    device EdDebugLine            *lines       [[buffer(2)]],
    device atomic_uint            *line_count  [[buffer(3)]],
    uint gid [[thread_position_in_grid]]
) {
    if (gid >= HGRID_MACRO_CELLS) return;
    uint cnt = atomic_load_explicit(&macro_cells[gid].count, memory_order_relaxed);
    if (cnt == 0u) return;
    uint tmask = atomic_load_explicit(&macro_cells[gid].tier_mask, memory_order_relaxed);
    if ((tmask & p.hgrid_tier_mask) == 0u) return;

    uint cx = gid % HGRID_MACRO_DIM;
    uint cz = gid / HGRID_MACRO_DIM;
    float x0 = float(cx) * HGRID_MACRO_H - HORDE_WORLD_HALF;
    float z0 = float(cz) * HGRID_MACRO_H - HORDE_WORLD_HALF;
    float2 dc = float2(x0 + 0.5f * HGRID_MACRO_H, z0 + 0.5f * HGRID_MACRO_H) - p.focus_pos_r.xz;
    if (dot(dc, dc) > p.focus_pos_r.w * p.focus_pos_r.w) return;

    int min_mm = atomic_load_explicit(&macro_cells[gid].min_y_mm, memory_order_relaxed);
    int max_mm = atomic_load_explicit(&macro_cells[gid].max_y_mm, memory_order_relaxed);
    float y0 = (min_mm < 500000000)  ? float(min_mm) * 0.001f : 0.0f;
    float y1 = (max_mm > -500000000) ? max(float(max_mm) * 0.001f, y0 + 0.5f) : (y0 + 2.0f);

    uint col = 0x8822D3EEu;
    if ((tmask & (1u << HGRID_TIER_AIR)) != 0u)      col = 0x99A78BFAu;
    else if ((tmask & (1u << HGRID_TIER_L2)) != 0u)  col = 0x99FBBF24u;
    else if ((tmask & (1u << HGRID_TIER_L1)) != 0u)  col = 0x9934D399u;

    ed_push_aabb(lines, line_count, p.max_lines,
                 float3(x0, y0, z0),
                 float3(x0 + HGRID_MACRO_H, y1, z0 + HGRID_MACRO_H),
                 col);
}

/* -------------------------------------------------------------------------- */
/* 9. Debug Overlay: Horde Colliders, Weakpoints & LOD Colors                 */
/* -------------------------------------------------------------------------- */

kernel void ed_dbg_horde_colliders_cs(
    constant HordeFrameGpu        &frame      [[buffer(0)]],
    constant EdDebugOverlayParams &p          [[buffer(1)]],
    constant HordeArchSpec        *arch_specs [[buffer(2)]],
    device const EnemyCull16      *cull       [[buffer(3)]],
    device const EnemyVis16       *vis        [[buffer(4)]],
    device EdDebugLine            *lines      [[buffer(5)]],
    device atomic_uint            *line_count [[buffer(6)]],
    uint gid [[thread_position_in_grid]]
) {
    if (gid >= frame.active_cap) return;
    float4 pr = cull[gid].pos_r;
    if (pr.w <= 0.0f) return;

    float3 d = pr.xyz - p.focus_pos_r.xyz;
    if (dot(d, d) > p.focus_pos_r.w * p.focus_pos_r.w) return;

    EnemyVis16 v = vis[gid];
    uint state = (v.anim_state >> 16u) & 0xFu;
    if (state == AI_STATE_DEAD) return;
    uint arch  = min((v.anim_state >> 20u) & 0x7u, HORDE_ARCH_COUNT - 1u);
    uint lod   = (v.anim_state >> 23u) & 0x3u;
    float sc   = max(0.05f, float((v.rot_scale >> 20u) & 0x3FFu) * (4.0f / 1023.0f));

    HordeArchSpec spec = arch_specs[arch];
    float r = max(pr.w, spec.radius * sc);
    float h = max(spec.height * sc, r * 1.5f);

    bool show_col = (p.overlay_mask & (1u << 4)) != 0u; /* ED_DBG_OV_COLLIDERS */
    bool show_lod = (p.overlay_mask & (1u << 5)) != 0u; /* ED_DBG_OV_LOD_TINT */
    uint body_col = show_lod ? ed_lod_color(lod) : 0xCC4ADE80u;

    /* 8-segment base ring (always drawn for LOD tint or colliders) */
    constexpr uint kSeg = 8u;
    for (uint i = 0u; i < kSeg; ++i) {
        float a0 = float(i) * (HORDE_TWO_PI / float(kSeg));
        float a1 = float(i + 1u) * (HORDE_TWO_PI / float(kSeg));
        float2 u0 = float2(cos(a0), sin(a0));
        float2 u1 = float2(cos(a1), sin(a1));
        float3 b0 = float3(pr.x + u0.x * r, pr.y + 0.08f, pr.z + u0.y * r);
        float3 b1 = float3(pr.x + u1.x * r, pr.y + 0.08f, pr.z + u1.y * r);
        ed_push_line(lines, line_count, p.max_lines, b0, b1, body_col, body_col);

        if (show_col) {
            float3 t0 = float3(b0.x, pr.y + h, b0.z);
            float3 t1 = float3(b1.x, pr.y + h, b1.z);
            ed_push_line(lines, line_count, p.max_lines, t0, t1, body_col, body_col);
            if ((i & 1u) == 0u) {
                ed_push_line(lines, line_count, p.max_lines, b0, t0, body_col, body_col);
            }
            /* Cyan weakpoint equatorial + meridian ring */
            float  wy = pr.y + spec.head_y * sc;
            float  wr = max(spec.head_r * sc, 0.06f);
            float3 w0 = float3(pr.x + u0.x * wr, wy, pr.z + u0.y * wr);
            float3 w1 = float3(pr.x + u1.x * wr, wy, pr.z + u1.y * wr);
            ed_push_line(lines, line_count, p.max_lines, w0, w1, 0xFF22D3EEu, 0xFF22D3EEu);
        }
    }
}

/* -------------------------------------------------------------------------- */
/* 10. Post-P2 Debug Line Renderer (soft-occluded vs _depthTex)               */
/* -------------------------------------------------------------------------- */

struct EdDbgLineVOut {
    float4 pos   [[position]];
    float4 col;
    float  z_ndc;
};

vertex EdDbgLineVOut ed_dbg_lines_vs(
    constant EdGizmoFrame    &gf    [[buffer(0)]],
    device const EdDebugLine *lines [[buffer(1)]],
    uint vid [[vertex_id]]
) {
    uint line_idx = vid >> 1u;
    uint end_idx  = vid & 1u;
    EdDebugLine dl = lines[line_idx];
    float3 p = (end_idx == 0u) ? float3(dl.ax, dl.ay, dl.az) : float3(dl.bx, dl.by, dl.bz);
    uint   c = (end_idx == 0u) ? dl.rgba_a : dl.rgba_b;

    float4x4 vp = horde_mat4_from_arr(gf.view_proj);
    float4 clip = vp * float4(p, 1.0f);

    EdDbgLineVOut o;
    o.pos   = clip;
    o.col   = ed_unpack_argb_lin_pm(c);
    o.z_ndc = (abs(clip.w) > 1e-6f) ? (clip.z / clip.w) : 1.0f;
    return o;
}

fragment half4 ed_dbg_lines_fs(
    EdDbgLineVOut                in        [[stage_in]],
    constant EdGizmoFrame       &gf        [[buffer(0)]],
    depth2d<float, access::read> depth_tex [[texture(0)]]
) {
    float2 uv = in.pos.xy / max(float2(gf.vp_px[0], gf.vp_px[1]), float2(1.0f));
    uint rw = depth_tex.get_width();
    uint rh = depth_tex.get_height();
    float atten = 1.0f;
    if (rw > 0u && rh > 0u) {
        uint2 tc = uint2(clamp(uv * float2(rw, rh), float2(0.0f), float2(float(rw - 1u), float(rh - 1u))));
        float d_buf = depth_tex.read(tc);
        float scene_ndc = ed_depth_to_ndc(d_buf);
        if (scene_ndc >= 0.0f && in.z_ndc > scene_ndc + 0.00025f) {
            atten = 0.22f; /* soft X-ray depth cue when behind geometry */
        }
    }
    return half4(in.col * atten);
}

/* -------------------------------------------------------------------------- */
/* 11. Fullscreen Post-P2 SDF / Overdraw Overlay (zero 0.04 depth shift)      */
/* -------------------------------------------------------------------------- */

struct EdDbgFsVOut {
    float4 pos [[position]];
    float2 uv;
};

vertex EdDbgFsVOut ed_dbg_sdf_overlay_vs(uint vid [[vertex_id]]) {
    float2 p = float2((vid == 1u) ? 3.0f : -1.0f, (vid == 2u) ? 3.0f : -1.0f);
    EdDbgFsVOut o;
    o.pos = float4(p, 0.0f, 1.0f);
    o.uv  = float2(p.x * 0.5f + 0.5f, 0.5f - p.y * 0.5f);
    return o;
}

fragment half4 ed_dbg_sdf_overlay_fs(
    EdDbgFsVOut                   in          [[stage_in]],
    constant EdGizmoFrame        &gf          [[buffer(0)]],
    constant EdDebugOverlayParams &p          [[buffer(1)]],
    depth2d<float, access::read>  depth_tex   [[texture(0)]],
    texture2d<float>              terrain_sdf [[texture(1)]],
    sampler                       lin_clamp   [[sampler(0)]]
) {
    uint rw = depth_tex.get_width();
    uint rh = depth_tex.get_height();
    if (rw == 0u || rh == 0u) return half4(0.0h);

    uint2 tc = uint2(clamp(in.uv * float2(rw, rh), float2(0.0f), float2(float(rw - 1u), float(rh - 1u))));
    float z_ndc = ed_depth_to_ndc(depth_tex.read(tc));
    if (z_ndc < 0.0f) return half4(0.0h);

    float4x4 ivp = horde_mat4_from_arr(gf.inv_view_proj);
    float2 ndc = float2(in.uv.x * 2.0f - 1.0f, 1.0f - in.uv.y * 2.0f);
    float4 wp4 = ivp * float4(ndc, z_ndc, 1.0f);
    if (abs(wp4.w) < 1e-6f) return half4(0.0h);
    float3 wp = wp4.xyz / wp4.w;

    float2 tuv = horde_world_to_uv(wp.xz);
    if (tuv.x < 0.0f || tuv.x > 1.0f || tuv.y < 0.0f || tuv.y > 1.0f) return half4(0.0h);

    float4 ts = terrain_sdf.sample(lin_clamp, tuv, level(0.0f));
    if (abs(wp.y - ts.x) > 0.65f) return half4(0.0h);

    float sdf  = ts.y;
    float iso  = max(p.sdf_iso_step_m, 0.5f);
    float fw   = max(fwidth(sdf), 0.01f);
    float zero_line = 1.0f - smoothstep(0.0f, fw * 1.8f, abs(sdf));
    float band_d    = abs(fract(sdf / iso + 0.5f) - 0.5f) * iso;
    float iso_line  = 1.0f - smoothstep(0.0f, fw * 1.25f, band_d);

    float3 col = (sdf < 0.0f) ? float3(0.95f, 0.22f, 0.26f) : float3(0.12f, 0.78f, 0.88f);
    float  a   = (sdf < 0.0f ? 0.16f : 0.0f) + iso_line * 0.28f + zero_line * 0.75f;
    float  dist_fade = 1.0f - smoothstep(p.focus_pos_r.w * 0.7f, p.focus_pos_r.w, length(wp.xz - p.focus_pos_r.xz));
    a = clamp(a * dist_fade, 0.0f, 0.85f);
    if (a < 0.004f) return half4(0.0h);
    return half4(half3(col * a), half(a));
}