/*
 * bow v3 — GPU-Driven Horde Culling, LOD4 Splat, Contact AO, Hi-Z & Rendering
 *
 * Compile:
 *   xcrun -sdk macosx metal -std=metal3.2 -ffast-math -Wall -Wextra -Werror \
 *     -I bow_mac/mac -I shaders -c shaders/horde_render.metal -o horde_render.air
 *
 * Invariants (Apple7 / M1 Pro, TBDR, unified bow v3 contract):
 *   - NO 64-bit atomics, NO Onesweep/decoupled lookback, NO 3-lane buffer structs.
 *   - `[[instance_id]]` ALREADY includes `baseInstance`; `[[vertex_id]]` ALREADY
 *     includes `baseVertex` — never add them manually.
 *   - Detached parts (`part_mask` bit == 0) collapse to (0, 0, 0), NEVER NaN.
 *   - `horde_mesh_opaque_fs` has ZERO `discard_fragment()`, ZERO `[[sample_mask]]`,
 *     and ZERO `[[depth]]` writes to preserve full-speed 4x MSAA TBDR HSR.
 *   - `_hdrTex.a` signed mask: -0.7h body, -1.0h blood-crimson/magma weakpoint.
 *   - Split-viewport depth: viewmodel z < 0.04, world z_win = 0.04 + 0.96 * z_ndc.
 */

#include "horde_common.h"
#include "vfx_abi.h"

/* Optional function constant for callers specializing the unified FS path. */
constant bool kHordeIsDying [[function_constant(0)]];
constant bool kHordeIsDyingDefined = is_function_constant_defined(kHordeIsDying);

/* Bit 31 of HordeDrawPush.light_count signals a valid 16x9x16 uint2 clusterBuf. */
#define HORDE_LIGHT_HAS_CLUSTERS_BIT 0x80000000u
#define HORDE_LIGHT_COUNT_MASK       0x0000FFFFu

/* Matches bow.metal golden-hour sun radiance. */
constant float3 kHordeSunColor = float3(3.25f, 1.98f, 0.92f);

/* -------------------------------------------------------------------------- */
/* Small Math, Noise, Frustum & Atmosphere Helpers                            */
/* -------------------------------------------------------------------------- */

inline bool horde_sphere_in_planes(constant const float *planes, float3 c, float r) {
    for (uint i = 0u; i < 6u; ++i) {
        uint o = i * 4u;
        float d = planes[o] * c.x + planes[o + 1u] * c.y + planes[o + 2u] * c.z + planes[o + 3u];
        if (d < -r) return false;
    }
    return true;
}

inline float horde_hash31(float3 p) {
    float3 q = fract(p * 0.1031f);
    q += dot(q, q.yzx + 33.33f);
    return fract((q.x + q.y) * q.z);
}

inline float horde_vnoise3(float3 p) {
    float3 i = floor(p);
    float3 f = fract(p);
    float3 u = f * f * (3.0f - 2.0f * f);

    float n000 = horde_hash31(i + float3(0.0f, 0.0f, 0.0f));
    float n100 = horde_hash31(i + float3(1.0f, 0.0f, 0.0f));
    float n010 = horde_hash31(i + float3(0.0f, 1.0f, 0.0f));
    float n110 = horde_hash31(i + float3(1.0f, 1.0f, 0.0f));
    float n001 = horde_hash31(i + float3(0.0f, 0.0f, 1.0f));
    float n101 = horde_hash31(i + float3(1.0f, 0.0f, 1.0f));
    float n011 = horde_hash31(i + float3(0.0f, 1.0f, 1.0f));
    float n111 = horde_hash31(i + float3(1.0f, 1.0f, 1.0f));

    float nx00 = mix(n000, n100, u.x);
    float nx10 = mix(n010, n110, u.x);
    float nx01 = mix(n001, n101, u.x);
    float nx11 = mix(n011, n111, u.x);
    return mix(mix(nx00, nx10, u.y), mix(nx01, nx11, u.y), u.z);
}

/* Matches bow.metal eval_sky_base / apply_fog with configurable fog_scale. */
inline float3 horde_eval_sky_base(float3 rd, float3 sun_dir) {
    float y = clamp(rd.y, 0.0f, 1.0f);
    float sun_amt = max(dot(rd, sun_dir), 0.0f);
    float2 rd_xz = normalize(float2(rd.x, rd.z) + float2(1e-5f));
    float2 sd_xz = normalize(float2(sun_dir.x, sun_dir.z) + float2(1e-5f));
    float sun_az = clamp(dot(rd_xz, sd_xz) * 0.5f + 0.5f, 0.0f, 1.0f);

    float3 zenith   = float3(0.032f, 0.095f, 0.32f);
    float3 mid_cool = float3(0.14f, 0.21f, 0.44f);
    float3 mid_warm = float3(0.48f, 0.24f, 0.34f);
    float3 hor_cool = float3(0.46f, 0.36f, 0.44f);
    float3 hor_warm = float3(1.32f, 0.56f, 0.20f);

    float3 mid = mix(mid_cool, mid_warm, pow(sun_az, 1.65f));
    float3 hor = mix(hor_cool, hor_warm, pow(sun_az, 1.35f));

    float t1 = smoothstep(0.0f, 0.26f, pow(y, 0.70f));
    float t2 = smoothstep(0.16f, 0.82f, pow(y, 0.78f));
    float3 col = mix(mix(hor, mid, t1), zenith, t2);

    col += float3(1.10f, 0.48f, 0.14f) * pow(sun_amt, 6.0f) * 0.48f;
    col += float3(1.90f, 1.02f, 0.36f) * pow(sun_amt, 36.0f) * 0.68f;
    return col;
}

inline float3 horde_apply_fog(float3 col, float3 wp, float3 cam_pos, float3 sun_dir, float fog_scale) {
    float3 to_p = wp - cam_pos;
    float dist = length(to_p);
    float3 rd = to_p / max(dist, 1e-4f);

    float d_fog = 1.0f - exp(-pow(max(dist - 20.0f, 0.0f) * 0.0038f, 1.35f));
    float h_factor = exp(-max(wp.y - 0.5f, 0.0f) * 0.062f);
    float h_fog = (1.0f - exp(-max(dist - 24.0f, 0.0f) * 0.0040f)) * h_factor * 0.34f;
    float fog = clamp((d_fog * 0.80f + h_fog) * fog_scale, 0.0f, 0.86f);

    float3 fog_rd = normalize(float3(rd.x, clamp(rd.y * 0.35f, 0.0f, 0.18f), rd.z));
    float3 fog_col = horde_eval_sky_base(fog_rd, sun_dir) * 0.80f;
    float sun_amt = max(dot(rd, sun_dir), 0.0f);
    fog_col = mix(fog_col, float3(0.32f, 0.30f, 0.48f),
                  (1.0f - sun_amt) * 0.34f * smoothstep(55.0f, 175.0f, dist));
    return mix(col, fog_col, fog);
}

inline float3 horde_safe_normalize(float3 v, float3 fallback) {
    float l2 = dot(v, v);
    return (l2 > 1e-10f) ? (v * rsqrt(l2)) : fallback;
}

/* Impostor bounding sphere matching horde_host.m's startup baker. */
inline float2 horde_impostor_bounds(HordeArchSpec spec) {
    float cy = 0.5f * spec.height;
    float br = max(length(float2(spec.radius, cy)) * 1.18f, 0.35f);
    return float2(cy, br);
}

/* -------------------------------------------------------------------------- */
/* 1. Unified Main + Shadow GPU Cull & LOD Classify (+ LOD4 Atomic Splat)     */
/* -------------------------------------------------------------------------- */

kernel void horde_cull_classify(
    constant HordeFrameGpu     &frame         [[buffer(0)]],
    constant HordeArchSpec     *arch_specs    [[buffer(1)]],
    device const EnemyCull16   *cull          [[buffer(2)]],
    device const EnemyVis16    *vis           [[buffer(3)]],
    device ushort              *packed_bucket [[buffer(4)]],
    device atomic_uint         *bucket_counts [[buffer(5)]],
    device atomic_uint         *lod4_splat    [[buffer(6)]],
    device HordeCounters       &counters      [[buffer(7)]],
    texture2d<float, access::read> hiz_tex    [[texture(0)]],
    uint gid [[thread_position_in_grid]],
    uint lid [[thread_index_in_threadgroup]]
) {
    threadgroup atomic_uint tg_counts[HORDE_TOTAL_BUCKETS];
    threadgroup atomic_uint tg_lod4;

    if (lid < HORDE_TOTAL_BUCKETS) {
        atomic_store_explicit(&tg_counts[lid], 0u, memory_order_relaxed);
    }
    if (lid == 0u) {
        atomic_store_explicit(&tg_lod4, 0u, memory_order_relaxed);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (gid < frame.active_cap) {
        uint main_b = HORDE_BUCKET_NONE;
        uint shad_b = HORDE_BUCKET_NONE;

        /* Stage 1: touch ONLY EnemyCull16 (16 B) to reject dead & far-outside slots. */
        float4 pr = cull[gid].pos_r;
        if (pr.w > 0.0f) {
            bool want_shadow = (frame.flags & HORDE_FRAME_ENABLE_SHADOW) != 0u;
            bool want_lod4   = (frame.flags & HORDE_FRAME_ENABLE_LOD4)   != 0u;
            bool use_hiz     = ((frame.flags & HORDE_FRAME_HIZ_VALID) != 0u) &&
                               ((frame.flags & HORDE_FRAME_CAM_FLICK) == 0u);

            float3 c_coarse = float3(pr.x, pr.y + pr.w * 2.0f, pr.z);
            float  r_coarse = max(pr.w * 3.5f, 0.75f);

            bool in_main_c = horde_sphere_in_planes(frame.frustum_planes, c_coarse, r_coarse);
            bool in_shad_c = want_shadow &&
                             horde_sphere_in_planes(frame.shadow_planes, c_coarse, r_coarse);

            if (in_main_c || in_shad_c) {
                /* Stage 2: load EnemyVis16 only for coarse-surviving enemies. */
                HordeVisUnpacked u = horde_unpack_vis16(vis[gid]);
                if (u.state != AI_STATE_DEAD) {
                    uint arch = u.arch;
                    HordeArchSpec spec = arch_specs[arch];
                    bool is_dying = ((u.flags & HORDE_VIS_DYING) != 0u) ||
                                    (u.state == AI_STATE_DYING);

                    float swell  = horde_fuse_swell(u.state, u.fuse_ticks);
                    float sc     = max(u.scale, 0.05f) * swell;
                    float half_h = 0.5f * spec.height * sc;
                    float3 center = float3(pr.x, pr.y + half_h, pr.z);
                    float bound_r = length(float2(max(pr.w, spec.radius * sc), half_h)) * 1.15f;

                    /* ---- Main frustum + projected-height LOD ---- */
                    if (in_main_c && horde_sphere_in_planes(frame.frustum_planes, center, bound_r)) {
                        float4x4 view = horde_mat4_from_arr(frame.view_mat);
                        float view_z = -(view * float4(center, 1.0f)).z;
                        float near_z = max(frame.near_z, HORDE_NEAR_Z);
                        float safe_z = max(view_z, near_z);

                        /* Use wingspan-aware height so flat flying Mantas hold LOD cleanly. */
                        float world_h = max(spec.height, spec.radius * 1.4f) * sc;
                        float k = frame.proj_mat[5] * float(frame.height) * 0.5f;
                        float bias = clamp(frame.lod_bias, 0.25f, 2.0f);
                        float h_px = (world_h * k * bias) / safe_z;

                        uint lod;
                        if (h_px > HORDE_LOD0_PX)      lod = 0u;
                        else if (h_px > HORDE_LOD1_PX) lod = 1u;
                        else if (h_px > HORDE_LOD2_PX) lod = 2u;
                        else if (h_px > HORDE_LOD3_PX) lod = 3u;
                        else                           lod = 4u;

                        /* Optional conservative 1-frame-old Hi-Z (bypass LOD0 & camera flicks). */
                        bool occluded = false;
                        if (use_hiz && lod > 0u && view_z > bound_r + 1.5f) {
                            float r_test = 1.15f * bound_r +
                                           spec.speed_max * clamp(frame.dt, 0.004f, 0.05f) + 0.25f;
                            float z_front = view_z - r_test;
                            if (z_front > near_z) {
                                float4x4 vp = horde_mat4_from_arr(frame.view_proj);
                                float4 clip = vp * float4(center, 1.0f);
                                if (clip.w > 0.0f) {
                                    float2 ndc_xy = clip.xy / clip.w;
                                    float2 uv = float2(ndc_xy.x * 0.5f + 0.5f, 0.5f - ndc_xy.y * 0.5f);
                                    float rx_uv = (r_test * abs(frame.proj_mat[0]) / z_front) * 0.5f;
                                    float ry_uv = (r_test * abs(frame.proj_mat[5]) / z_front) * 0.5f;
                                    float span_x = rx_uv * float(HORDE_HIZ_W) * 2.0f;
                                    float span_y = ry_uv * float(HORDE_HIZ_H) * 2.0f;
                                    if (span_x <= 3.0f && span_y <= 3.0f &&
                                        uv.x > rx_uv && uv.x < 1.0f - rx_uv &&
                                        uv.y > ry_uv && uv.y < 1.0f - ry_uv) {
                                        uint x0 = min(uint((uv.x - rx_uv) * float(HORDE_HIZ_W)), HORDE_HIZ_W - 1u);
                                        uint x1 = min(uint((uv.x + rx_uv) * float(HORDE_HIZ_W)), HORDE_HIZ_W - 1u);
                                        uint y0 = min(uint((uv.y - ry_uv) * float(HORDE_HIZ_H)), HORDE_HIZ_H - 1u);
                                        uint y1 = min(uint((uv.y + ry_uv) * float(HORDE_HIZ_H)), HORDE_HIZ_H - 1u);
                                        float hz = 0.0f;
                                        for (uint hy = y0; hy <= y1; ++hy) {
                                            for (uint hx = x0; hx <= x1; ++hx) {
                                                hz = max(hz, hiz_tex.read(uint2(hx, hy)).x);
                                            }
                                        }
                                        /* RH-ZO projection of z_front = -z_view. */
                                        float z_ndc = (-frame.proj_mat[10] * z_front + frame.proj_mat[14]) / z_front;
                                        float z_win = horde_ndc_to_win_z(clamp(z_ndc, 0.0f, 1.0f));
                                        if (z_win > hz + 2e-4f) {
                                            occluded = true;
                                        }
                                    }
                                }
                            }
                        }

                        if (!occluded) {
                            if (is_dying) {
                                if (lod <= 3u) {
                                    main_b = horde_bucket_idx(arch, 0u, HORDE_PASS_DYING);
                                    atomic_fetch_add_explicit(&tg_counts[main_b], 1u, memory_order_relaxed);
                                }
                            } else if (lod <= 3u) {
                                main_b = horde_bucket_idx(arch, lod, HORDE_PASS_OPAQUE);
                                atomic_fetch_add_explicit(&tg_counts[main_b], 1u, memory_order_relaxed);
                            } else if (want_lod4 && frame.width > 0u && frame.height > 0u) {
                                float4x4 vp = horde_mat4_from_arr(frame.view_proj);
                                float4 clip = vp * float4(center, 1.0f);
                                if (clip.w > 0.0f) {
                                    float3 ndc = clip.xyz / clip.w;
                                    if (ndc.z >= 0.0f && ndc.z <= 1.0f &&
                                        abs(ndc.x) <= 1.01f && abs(ndc.y) <= 1.01f) {
                                        float z_win = horde_ndc_to_win_z(ndc.z);
                                        int cx = int((ndc.x * 0.5f + 0.5f) * float(frame.width));
                                        int cy = int((0.5f - ndc.y * 0.5f) * float(frame.height));
                                        int w  = int(frame.width);
                                        int h  = int(frame.height);

                                        uint hit_age = (frame.tick - u.hit_tick) & 0xFFFu;
                                        uint is_hit  = (u.hit_kind != HORDE_HIT_KIND_NONE && hit_age < 10u) ? 1u : 0u;
                                        uint tint4   = u.tint_seed & 0xFu;

                                        int half_py = (h_px >= 3.8f) ? 1 : 0;
                                        int half_px = (h_px >= 4.4f && (arch == HORDE_ARCH_MANTA || arch == HORDE_ARCH_COLOSSUS)) ? 1 : 0;
                                        bool has_core = (arch != HORDE_ARCH_SKITTERER);

                                        uint p_body = horde_lod4_pack(z_win, arch, 0u, is_hit, tint4);
                                        uint p_core = horde_lod4_pack(z_win, arch, 1u, is_hit, tint4);

                                        for (int dy = -half_py; dy <= half_py; ++dy) {
                                            int py = cy + dy;
                                            if (py < 0 || py >= h) continue;
                                            for (int dx = -half_px; dx <= half_px; ++dx) {
                                                int px = cx + dx;
                                                if (px < 0 || px >= w) continue;
                                                bool core_px = has_core && (dx == 0) &&
                                                    ((arch == HORDE_ARCH_BEARER && dy == 0) ||
                                                     (arch != HORDE_ARCH_BEARER && dy == -half_py));
                                                uint val = core_px ? p_core : p_body;
                                                atomic_fetch_max_explicit(
                                                    &lod4_splat[uint(py) * frame.width + uint(px)],
                                                    val, memory_order_relaxed);
                                            }
                                        }
                                        main_b = HORDE_BUCKET_LOD4;
                                        atomic_fetch_add_explicit(&tg_lod4, 1u, memory_order_relaxed);
                                    }
                                }
                            } else if (h_px > 1.8f) {
                                main_b = horde_bucket_idx(arch, 3u, HORDE_PASS_OPAQUE);
                                atomic_fetch_add_explicit(&tg_counts[main_b], 1u, memory_order_relaxed);
                            }
                        }
                    }

                    /* ---- Shadow frustum (NO camera Hi-Z; skip DYING & Skitterers > 40 m) ---- */
                    if (in_shad_c && !is_dying) {
                        float3 cam_pos = float3(frame.cam_x, frame.cam_y, frame.cam_z);
                        float cam_dist = length(center - cam_pos);
                        float max_s = (frame.shadow_half > 1.0f) ? frame.shadow_half : HORDE_SLOD2_DIST;
                        bool skit_ok = (arch != HORDE_ARCH_SKITTERER) || (cam_dist <= HORDE_SLOD_SKIT_MAX);
                        if (skit_ok && cam_dist <= max_s &&
                            horde_sphere_in_planes(frame.shadow_planes, center, bound_r)) {
                            uint slod = (cam_dist < HORDE_SLOD0_DIST) ? 0u
                                      : ((cam_dist < HORDE_SLOD1_DIST) ? 1u : 2u);
                            shad_b = horde_bucket_idx(arch, slod, HORDE_PASS_SHADOW);
                            atomic_fetch_add_explicit(&tg_counts[shad_b], 1u, memory_order_relaxed);
                        }
                    }
                }
            }
        }

        packed_bucket[gid] = ushort((main_b & 0xFFu) | ((shad_b & 0xFFu) << 8u));
    }

    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (lid < HORDE_TOTAL_BUCKETS) {
        uint c = atomic_load_explicit(&tg_counts[lid], memory_order_relaxed);
        if (c > 0u) {
            atomic_fetch_add_explicit(&bucket_counts[lid], c, memory_order_relaxed);
        }
    }
    if (lid == 0u) {
        uint l4 = atomic_load_explicit(&tg_lod4, memory_order_relaxed);
        if (l4 > 0u) {
            atomic_fetch_add_explicit(&counters.visible_lod4, l4, memory_order_relaxed);
        }
    }
}

/* -------------------------------------------------------------------------- */
/* 2. 1-TG Exclusive Prefix Sum -> Indirect Draw Arguments (40 buckets)       */
/* -------------------------------------------------------------------------- */

kernel void horde_cull_scan(
    device const uint          *bucket_counts [[buffer(0)]],
    constant HordeBucketMeta   *bucket_meta   [[buffer(1)]],
    constant HordeMeshSliceGpu *mesh_slices   [[buffer(2)]],
    device HordeDrawIndexedArgs *draw_args    [[buffer(3)]],
    device atomic_uint         *bucket_cursor [[buffer(4)]],
    device uint                *bucket_ends   [[buffer(5)]],
    device HordeCounters       &counters      [[buffer(6)]],
    uint lid  [[thread_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]],
    uint sg   [[simdgroup_index_in_threadgroup]]
) {
    threadgroup uint tg_sg_sums[4];

    uint raw = (lid < HORDE_TOTAL_BUCKETS) ? bucket_counts[lid] : 0u;
    bool is_opaque = (lid < HORDE_OPAQUE_BUCKETS);
    bool is_dying  = (lid >= HORDE_DYING_BUCKET_OFF && lid < HORDE_MAIN_BUCKETS);
    bool is_shadow = (lid >= HORDE_SHADOW_BUCKET_OFF && lid < HORDE_TOTAL_BUCKETS);

    /* Cap total visible DYING dissolve instances to HORDE_MAX_DYING_VIS (512).
     * Buckets 32..39 (8 archetypes) all live inside SIMD32 group 1 on Apple7. */
    uint dying_in = is_dying ? raw : 0u;
    uint dying_pref = simd_prefix_exclusive_sum(dying_in);
    uint cnt = raw;
    if (is_dying) {
        uint rem = (dying_pref < HORDE_MAX_DYING_VIS) ? (HORDE_MAX_DYING_VIS - dying_pref) : 0u;
        cnt = min(raw, rem);
    }

    uint local_excl = simd_prefix_exclusive_sum(cnt);
    uint sg_sum     = simd_sum(cnt);
    if (lane == 0u && sg < 4u) {
        tg_sg_sums[sg] = sg_sum;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    uint sg_off = 0u;
    for (uint s = 0u; s < sg && s < 4u; ++s) {
        sg_off += tg_sg_sums[s];
    }
    uint base = sg_off + local_excl;

    if (lid < HORDE_TOTAL_BUCKETS) {
        HordeBucketMeta bm = bucket_meta[lid];
        HordeMeshSliceGpu ms = mesh_slices[min(bm.mesh_slice_idx, HORDE_ARCH_COUNT * HORDE_LOD_COUNT - 1u)];
        HordeDrawIndexedArgs a;
        a.indexCount    = ms.index_count;
        a.instanceCount = (ms.index_count > 0u) ? cnt : 0u;
        a.indexStart    = ms.index_offset;
        a.baseVertex    = int(ms.base_vertex);
        a.baseInstance  = base;
        draw_args[lid]  = a;

        atomic_store_explicit(&bucket_cursor[lid], base, memory_order_relaxed);
        bucket_ends[lid] = base + cnt;
    }

    /* Aggregate telemetry counters. */
    uint sum_opq = simd_sum(is_opaque ? cnt : 0u);
    uint sum_dy  = simd_sum(is_dying  ? cnt : 0u);
    uint sum_sh  = simd_sum(is_shadow ? cnt : 0u);
    if (lane == 0u) {
        if (sum_opq + sum_dy > 0u) {
            atomic_fetch_add_explicit(&counters.visible_main, sum_opq + sum_dy, memory_order_relaxed);
            atomic_fetch_add_explicit(&counters.total_main_refs, sum_opq + sum_dy, memory_order_relaxed);
        }
        if (sum_dy > 0u) {
            atomic_fetch_add_explicit(&counters.visible_dying, sum_dy, memory_order_relaxed);
        }
        if (sum_sh > 0u) {
            atomic_fetch_add_explicit(&counters.visible_shadow, sum_sh, memory_order_relaxed);
            atomic_fetch_add_explicit(&counters.total_shadow_refs, sum_sh, memory_order_relaxed);
        }
    }
}

/* -------------------------------------------------------------------------- */
/* 3. Convergent SIMD-Aggregated Scatter into DrawRef[2 * maxCap]             */
/* -------------------------------------------------------------------------- */

inline uint horde_simd_alloc_bucket(uint b, bool active, device atomic_uint *cursors) {
    uint dst = 0xFFFFFFFFu;
    bool pending = active;
    while (simd_any(pending)) {
        uint cur_b = simd_min(pending ? b : 0xFFFFFFFFu);
        bool match = pending && (b == cur_b);
        uint rank  = simd_prefix_exclusive_sum(match ? 1u : 0u);
        uint total = simd_sum(match ? 1u : 0u);
        uint base  = 0u;
        if (match && rank == 0u) {
            base = atomic_fetch_add_explicit(&cursors[cur_b], total, memory_order_relaxed);
        }
        base = simd_max((match && rank == 0u) ? base : 0u);
        if (match) {
            dst = base + rank;
            pending = false;
        }
    }
    return dst;
}

kernel void horde_cull_scatter(
    constant HordeFrameGpu   &frame         [[buffer(0)]],
    device const ushort      *packed_bucket [[buffer(1)]],
    device const EnemyVis16  *vis           [[buffer(2)]],
    device atomic_uint       *bucket_cursor [[buffer(3)]],
    device const uint        *bucket_ends   [[buffer(4)]],
    device DrawRef           *draw_refs     [[buffer(5)]],
    uint gid [[thread_position_in_grid]]
) {
    uint main_b = HORDE_BUCKET_NONE;
    uint shad_b = HORDE_BUCKET_NONE;
    if (gid < frame.active_cap) {
        uint pb = uint(packed_bucket[gid]);
        main_b = pb & 0xFFu;
        shad_b = (pb >> 8u) & 0xFFu;
    }

    bool has_main = (main_b < HORDE_MAIN_BUCKETS);
    uint dst_main = horde_simd_alloc_bucket(main_b, has_main, bucket_cursor);
    if (has_main && dst_main < bucket_ends[main_b]) {
        half fade_t = 0.0h;
        ushort flags = 0u;
        if (main_b >= HORDE_DYING_BUCKET_OFF) {
            EnemyVis16 v = vis[gid];
            uint death_tick = v.death_fuse & 0xFFFFu;
            uint age = (frame.tick - death_tick) & 0xFFFFu;
            fade_t = half(clamp(float(age) * (1.0f / float(HORDE_DYING_TICKS)), 0.0f, 1.0f));
            flags = 2u; /* b1 = dying */
        } else {
            uint arch = main_b / HORDE_LOD_COUNT;
            uint lod  = main_b % HORDE_LOD_COUNT;
            if (horde_bucket_is_impostor(arch, lod)) {
                flags = 4u; /* b2 = impostor */
            }
        }
        draw_refs[dst_main] = DrawRef{ gid, fade_t, flags };
    }

    bool has_shad = (shad_b >= HORDE_SHADOW_BUCKET_OFF && shad_b < HORDE_TOTAL_BUCKETS);
    uint dst_shad = horde_simd_alloc_bucket(shad_b, has_shad, bucket_cursor);
    if (has_shad && dst_shad < bucket_ends[shad_b]) {
        draw_refs[dst_shad] = DrawRef{ gid, 0.0h, 0u };
    }
}

/* -------------------------------------------------------------------------- */
/* 4 & 5. 512x512 Ground Contact-AO Splat & Resolve (0.5 m/texel)             */
/* -------------------------------------------------------------------------- */

kernel void horde_ao_splat(
    constant HordeFrameGpu   &frame    [[buffer(0)]],
    device const EnemyCull16 *cull     [[buffer(1)]],
    device const EnemyVis16  *vis      [[buffer(2)]],
    device atomic_uint       *ao_accum [[buffer(3)]],
    uint gid [[thread_position_in_grid]]
) {
    if (gid >= frame.active_cap) return;
    float4 pr = cull[gid].pos_r;
    if (pr.w <= 0.0f) return;

    EnemyVis16 v = vis[gid];
    uint flags = (v.rot_scale >> 30u) & 0x3u;
    if ((flags & (HORDE_VIS_FLYING | HORDE_VIS_DYING)) != 0u) return;
    uint state = horde_vis_state(v);
    if (state == AI_STATE_DEAD || state == AI_STATE_DYING || state == AI_STATE_AIRBORNE) return;

    uint arch = horde_vis_arch(v);
    float2 uv = horde_world_to_uv(pr.xz);
    if (uv.x <= 0.0f || uv.x >= 1.0f || uv.y <= 0.0f || uv.y >= 1.0f) return;

    float2 tc = uv * float(HORDE_AO_DIM) - 0.5f;
    float strength = (arch == HORDE_ARCH_BEARER) ? 105.0f
                   : ((arch == HORDE_ARCH_COLOSSUS) ? 260.0f
                   : ((arch == HORDE_ARCH_STALKER) ? 155.0f : 120.0f));

    if (pr.w <= 0.70f) {
        /* Fast 2x2 bilinear splat for Skitterers & Stalkers. */
        int x0 = int(floor(tc.x));
        int y0 = int(floor(tc.y));
        float fx = tc.x - float(x0);
        float fy = tc.y - float(y0);
        float w[4] = {
            (1.0f - fx) * (1.0f - fy),
            fx * (1.0f - fy),
            (1.0f - fx) * fy,
            fx * fy
        };
        for (int i = 0; i < 4; ++i) {
            int px = x0 + (i & 1);
            int py = y0 + (i >> 1);
            if (px >= 0 && px < int(HORDE_AO_DIM) && py >= 0 && py < int(HORDE_AO_DIM)) {
                uint add = uint(w[i] * strength + 0.5f);
                if (add > 0u) {
                    atomic_fetch_add_explicit(&ao_accum[uint(py) * HORDE_AO_DIM + uint(px)],
                                              add, memory_order_relaxed);
                }
            }
        }
    } else {
        /* Soft radial disc for Bearers & Colossi (0.5 m/texel => r_tex = 2 * r). */
        float r_tex = clamp(pr.w * 2.2f, 1.5f, 5.0f);
        int ir = int(ceil(r_tex));
        int cx = int(round(tc.x));
        int cy = int(round(tc.y));
        float inv_r2 = 1.0f / (r_tex * r_tex);
        for (int dy = -ir; dy <= ir; ++dy) {
            int py = cy + dy;
            if (py < 0 || py >= int(HORDE_AO_DIM)) continue;
            for (int dx = -ir; dx <= ir; ++dx) {
                int px = cx + dx;
                if (px < 0 || px >= int(HORDE_AO_DIM)) continue;
                float2 d = float2(float(px), float(py)) - tc;
                float t = 1.0f - dot(d, d) * inv_r2;
                if (t > 0.0f) {
                    uint add = uint(t * t * strength + 0.5f);
                    if (add > 0u) {
                        atomic_fetch_add_explicit(&ao_accum[uint(py) * HORDE_AO_DIM + uint(px)],
                                                  add, memory_order_relaxed);
                    }
                }
            }
        }
    }
}

kernel void horde_ao_resolve(
    device uint                     *ao_accum   [[buffer(0)]],
    texture2d<half, access::write>   contact_ao [[texture(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= HORDE_AO_DIM || gid.y >= HORDE_AO_DIM) return;
    uint idx = gid.y * HORDE_AO_DIM + gid.x;
    uint raw = ao_accum[idx];
    ao_accum[idx] = 0u;

    float occ = float(raw) * (1.0f / 255.0f);
    float lit = clamp(exp(-occ * 0.90f), 0.22f, 1.0f);
    contact_ao.write(half4(half(lit), 0.0h, 0.0h, 1.0h), gid);
}

/* -------------------------------------------------------------------------- */
/* 6. LOD4 Splat Buffer Clear                                                 */
/* -------------------------------------------------------------------------- */

kernel void horde_lod4_clear(
    device uint   *lod4_splat  [[buffer(0)]],
    constant uint &pixel_count [[buffer(1)]],
    uint gid [[thread_position_in_grid]]
) {
    if (gid < pixel_count) {
        lod4_splat[gid] = 0u;
    }
}

/* -------------------------------------------------------------------------- */
/* 7. Optional 1-Frame-Old Hi-Z Downsample (512x256 R32Float, z<0.04 -> 1.0)  */
/* -------------------------------------------------------------------------- */

kernel void horde_hiz_build(
    depth2d<float, access::read>    resolved_depth [[texture(0)]],
    texture2d<float, access::write> hiz_tex        [[texture(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= HORDE_HIZ_W || gid.y >= HORDE_HIZ_H) return;
    uint sw = resolved_depth.get_width();
    uint sh = resolved_depth.get_height();
    if (sw == 0u || sh == 0u) {
        hiz_tex.write(float4(1.0f, 0.0f, 0.0f, 1.0f), gid);
        return;
    }

    uint x0 = (gid.x * sw) / HORDE_HIZ_W;
    uint x1 = max(x0 + 1u, ((gid.x + 1u) * sw + HORDE_HIZ_W - 1u) / HORDE_HIZ_W);
    uint y0 = (gid.y * sh) / HORDE_HIZ_H;
    uint y1 = max(y0 + 1u, ((gid.y + 1u) * sh + HORDE_HIZ_H - 1u) / HORDE_HIZ_H);
    x1 = min(x1, sw);
    y1 = min(y1, sh);

    float max_z = 0.0f;
    for (uint y = y0; y < y1; ++y) {
        for (uint x = x0; x < x1; ++x) {
            float z = resolved_depth.read(uint2(x, y));
            if (horde_is_viewmodel_z(z)) z = 1.0f;
            max_z = max(max_z, z);
        }
    }
    hiz_tex.write(float4(max_z, 0.0f, 0.0f, 1.0f), gid);
}

/* -------------------------------------------------------------------------- */
/* Shared Procedural Analytical Vertex Animation                              */
/* -------------------------------------------------------------------------- */

inline void horde_animate_vertex(
    EnemyVert v,
    constant PartPivot *pivots,
    float3 root_pos,
    thread const HordeVisUnpacked &u,
    uint frame_tick,
    thread float3 &out_world_p,
    thread float3 &out_world_n,
    thread float  &out_flash,
    thread float  &out_tell
) {
    uint part_id    = min(uint(v.meta.x), HORDE_PARTS_PER_ARCH - 1u);
    uint part_alive = (u.part_mask >> part_id) & 1u;

    uint hit_age = (frame_tick - u.hit_tick) & 0xFFFu;
    float flash = (u.hit_kind != HORDE_HIT_KIND_NONE && hit_age < 12u)
                ? (1.0f - float(hit_age) * (1.0f / 12.0f))
                : 0.0f;
    out_flash = flash;

    if (u.state == AI_STATE_TELEGRAPH) {
        out_tell = 1.0f;
    } else if (u.state == AI_STATE_FUSE) {
        out_tell = clamp(1.0f - float(u.fuse_ticks) * (1.0f / 16.0f), 0.25f, 1.0f);
    } else {
        out_tell = 0.0f;
    }

    if (part_alive == 0u) {
        /* Collapse detached/broken part cleanly to root (0,0,0) local — NEVER NaN. */
        out_world_p = root_pos;
        out_world_n = float3(0.0f, 1.0f, 0.0f);
        return;
    }

    float3 local_p = float3(v.pos_ao.xyz);
    float3 local_n = horde_unpack_oct_snorm16(v.nrm_oct);
    float speed_norm = clamp(u.speed * (1.0f / 10.0f), 0.0f, 1.5f);

    float3 rest_piv, anim_piv;
    float3x3 R;
    horde_eval_part_transform(
        pivots[u.arch * HORDE_PARTS_PER_ARCH + part_id],
        u.phase, speed_norm, u.state, 1u,
        rest_piv, anim_piv, R);

    float3 p_anim = anim_piv + R * (local_p - rest_piv);
    float3 n_anim = R * local_n;

    /* Subtle SPAWN_DROP stretch. */
    if (u.state == AI_STATE_SPAWN_DROP) {
        p_anim.x *= 0.78f;
        p_anim.z *= 0.78f;
        p_anim.y *= 1.38f;
        n_anim.y *= 0.72f;
    }

    /* Hit-flinch backward kick & slight pitch tilt. */
    float flinch = flash * flash * 0.22f;
    p_anim.z -= flinch * 0.35f * clamp(p_anim.y, 0.0f, 1.5f);
    float pitch = clamp(u.pitch - flinch, -1.45f, 1.45f);

    /* Volatile fuse swell: 1.0 -> 1.45x. */
    float sc = max(u.scale, 0.01f) * horde_fuse_swell(u.state, u.fuse_ticks);
    float3x3 W = horde_yaw_pitch_mat(u.yaw, pitch);

    out_world_p = root_pos + W * (p_anim * sc);
    out_world_n = horde_safe_normalize(W * n_anim, float3(0.0f, 1.0f, 0.0f));
}

/* -------------------------------------------------------------------------- */
/* 8. Shadow Pass Vertex Shader (FS = nil, 16 B VOut)                         */
/* -------------------------------------------------------------------------- */

struct HordeShadowVOut {
    float4 pos [[position]];
};

vertex HordeShadowVOut horde_shadow_vs(
    constant HordeFrameGpu   &frame     [[buffer(0)]],
    device const EnemyVert   *vb        [[buffer(1)]],
    constant PartPivot       *pivots    [[buffer(2)]],
    device const EnemyCull16 *cull      [[buffer(3)]],
    device const EnemyVis16  *vis       [[buffer(4)]],
    device const DrawRef     *draw_refs [[buffer(5)]],
    constant HordeDrawPush   &push      [[buffer(6)]],
    uint vid [[vertex_id]],
    uint iid [[instance_id]]
) {
    /* NOTE: MSL [[instance_id]] already includes baseInstance; do NOT add it. */
    DrawRef ref = draw_refs[iid];
    float4 pr = cull[ref.slot].pos_r;
    HordeVisUnpacked u = horde_unpack_vis16(vis[ref.slot]);
    EnemyVert v = vb[vid];

    float3 wp;
    if (push.lod == 2u && push.arch != HORDE_ARCH_SKITTERER) {
        /* S-LOD2: 2-tri sun-facing quad, height-faded over the last 8 m. */
        HordeArchSpec spec = horde_default_arch_spec(u.arch);
        float sc = max(u.scale, 0.01f) * horde_fuse_swell(u.state, u.fuse_ticks);
        float3 cam_pos = float3(frame.cam_x, frame.cam_y, frame.cam_z);
        float max_s = (frame.shadow_half > 1.0f) ? frame.shadow_half : HORDE_SLOD2_DIST;
        float dist = length(pr.xyz - cam_pos);
        float fade = clamp((max_s - dist) * (1.0f / 8.0f), 0.0f, 1.0f);

        float3 sun_dir = horde_safe_normalize(float3(frame.sun_x, frame.sun_y, frame.sun_z),
                                              float3(0.0f, 1.0f, 0.0f));
        float3 right = horde_safe_normalize(cross(float3(0.0f, 1.0f, 0.0f), sun_dir),
                                            float3(1.0f, 0.0f, 0.0f));
        float3 up = float3(0.0f, 1.0f, 0.0f);

        /* Works for [-0.5,0.5], [-1,1], and [0,1] unit quad conventions. */
        float cx = (float(v.pos_ao.x) > 0.25f) ? 1.0f : -1.0f;
        float cy = (float(v.pos_ao.y) > 0.25f) ? 1.0f : 0.0f;
        wp = pr.xyz + right * (cx * spec.radius * sc) + up * (cy * spec.height * sc * fade);
    } else {
        float3 wn;
        float flash, tell;
        horde_animate_vertex(v, pivots, pr.xyz, u, frame.tick, wp, wn, flash, tell);
    }

    float4x4 lvp = horde_mat4_from_arr(frame.light_view_proj);
    HordeShadowVOut o;
    o.pos = lvp * float4(wp, 1.0f);
    return o;
}

/* -------------------------------------------------------------------------- */
/* 9. Main 3D Mesh VS & Strictly HSR-Preserving Split FS                      */
/* -------------------------------------------------------------------------- */

struct HordeMeshVOut {
    float4 pos       [[position]];
    float4 wp_fade;   /* xyz = world pos, w = dissolve fade_t [0, 1] */
    half4  nrm_ao;    /* xyz = world normal, w = baked vertical/crevice AO */
    half4  fx;        /* x = emiss, y = flash, z = tell, w = tint [0, 1] */
    uint   mat_flags [[flat]]; /* mat:4 | hit_kind:2 | arch:3 | lod:3 | seed:10 */
};

vertex HordeMeshVOut horde_mesh_vs(
    constant HordeFrameGpu   &frame     [[buffer(0)]],
    device const EnemyVert   *vb        [[buffer(1)]],
    constant PartPivot       *pivots    [[buffer(2)]],
    device const EnemyCull16 *cull      [[buffer(3)]],
    device const EnemyVis16  *vis       [[buffer(4)]],
    device const DrawRef     *draw_refs [[buffer(5)]],
    constant HordeDrawPush   &push      [[buffer(6)]],
    uint vid [[vertex_id]],
    uint iid [[instance_id]]
) {
    /* NOTE: MSL [[instance_id]] already includes baseInstance; do NOT add it. */
    DrawRef ref = draw_refs[iid];
    float4 pr = cull[ref.slot].pos_r;
    HordeVisUnpacked u = horde_unpack_vis16(vis[ref.slot]);
    EnemyVert v = vb[vid];

    float3 wp, wn;
    float flash, tell;
    horde_animate_vertex(v, pivots, pr.xyz, u, frame.tick, wp, wn, flash, tell);

    uint mat_id = min(uint(v.meta.y), ENEMY_MAT_COUNT - 1u);
    float emiss = float(v.meta.w) * (1.0f / 255.0f);
    float tint  = float(u.tint_seed & 0x3FFu) * (1.0f / 1023.0f);

    float4x4 vp = horde_mat4_from_arr(frame.view_proj);
    HordeMeshVOut o;
    o.pos       = vp * float4(wp, 1.0f);
    o.wp_fade   = float4(wp, float(ref.fade_t));
    o.nrm_ao    = half4(half3(wn), v.pos_ao.w);
    o.fx        = half4(half(emiss), half(flash), half(tell), half(tint));
    o.mat_flags = (mat_id & 0xFu)
                | ((u.hit_kind & 0x3u) << 4u)
                | ((u.arch & 0x7u) << 6u)
                | ((push.lod & 0x7u) << 9u)
                | ((u.tint_seed & 0x3FFu) << 12u);
    return o;
}

inline float horde_sample_shadow(
    depth2d<float> shadow_tex,
    sampler shadow_cmp,
    float4x4 light_vp,
    float3 wp,
    float3 n,
    float3 sun_dir,
    uint lod
) {
    if (lod >= 2u) return 1.0f;

    float ndl = clamp(dot(n, sun_dir), 0.0f, 1.0f);
    float3 biased = wp + n * (0.09f + (1.0f - ndl) * 0.16f);
    float4 lp = light_vp * float4(biased, 1.0f);
    float3 ndc = lp.xyz / max(lp.w, 1e-5f);
    float2 uv = float2(ndc.x * 0.5f + 0.5f, 0.5f - ndc.y * 0.5f);
    if (ndc.z <= 0.0f || ndc.z >= 1.0f ||
        uv.x <= 0.0f || uv.x >= 1.0f || uv.y <= 0.0f || uv.y >= 1.0f) {
        return 1.0f;
    }

    float z = ndc.z - 0.0007f;
    float sh;
    if (lod == 0u) {
        /* 5-tap cross/rotated PCF for hero LOD0. */
        const float texel = 1.0f / 2048.0f;
        float s = shadow_tex.sample_compare(shadow_cmp, uv, z) * 2.0f;
        s += shadow_tex.sample_compare(shadow_cmp, uv + float2(-0.85f, -0.55f) * texel, z);
        s += shadow_tex.sample_compare(shadow_cmp, uv + float2( 0.85f, -0.55f) * texel, z);
        s += shadow_tex.sample_compare(shadow_cmp, uv + float2(-0.55f,  0.85f) * texel, z);
        s += shadow_tex.sample_compare(shadow_cmp, uv + float2( 0.55f,  0.85f) * texel, z);
        sh = s * (1.0f / 6.0f);
    } else {
        /* 1-tap hardware bilinear PCF for LOD1. */
        sh = shadow_tex.sample_compare(shadow_cmp, uv, z);
    }

    float2 edge = min(uv, 1.0f - uv);
    float fade = smoothstep(0.01f, 0.09f, min(edge.x, edge.y));
    return mix(1.0f, sh, fade);
}

inline float3 horde_eval_proxy_light(
    VfxProxyLight lt,
    float3 wp,
    float3 N,
    float3 V,
    float3 albedo,
    float spec_pow,
    float spec_str
) {
    float3 to_l = float3(lt.px, lt.py, lt.pz) - wp;
    float d2 = dot(to_l, to_l);
    float d = sqrt(max(d2, 1e-6f));
    float u = d * lt.inv_r;
    if (u >= 1.0f || lt.inv_r <= 0.0f) return float3(0.0f);

    float w = 1.0f - u * u;
    w *= w;
    float rs2 = max(lt.src_radius * lt.src_radius, 0.04f);
    float att = w / (d2 + rs2);

    float3 L = to_l / d;
    float ndl = max(dot(N, L), 0.0f);
    float3 H = horde_safe_normalize(L + V, N);
    float spec = pow(max(dot(N, H), 0.0f), spec_pow) * spec_str;
    float3 rad = float3(lt.r, lt.g, lt.b);
    return rad * att * (albedo * (ndl * 0.85f + 0.15f) + spec * ndl);
}

inline float3 horde_eval_palette(
    uint mat_id,
    float3 N,
    float3 V,
    float3 L,
    float ao,
    float sh,
    float emiss,
    float tell,
    float tint,
    thread float3 &out_albedo,
    thread float  &out_spec_pow,
    thread float  &out_spec_str,
    thread half   &out_alpha,
    thread float  &out_fog_scale
) {
    float ndl = max(dot(N, L), 0.0f);
    float ndv = clamp(dot(N, V), 0.0f, 1.0f);
    float wrap = clamp((dot(N, L) + 0.35f) * (1.0f / 1.35f), 0.0f, 1.0f);
    float3 H = horde_safe_normalize(L + V, N);
    float ndh = max(dot(N, H), 0.0f);
    float fres = pow(1.0f - ndv, 3.0f);
    float v_ao = mix(0.45f, 1.0f, clamp(ao, 0.0f, 1.0f));
    float tint_mul = mix(0.88f, 1.14f, tint);

    /* Grim dark-fantasy hemisphere ambient (ashen-slate zenith, scorched umber bounce). */
    float3 amb = mix(float3(0.16f, 0.09f, 0.06f), float3(0.18f, 0.17f, 0.20f),
                     N.y * 0.5f + 0.5f) * v_ao;

    out_alpha = half(HORDE_HDR_ALPHA_BODY);
    out_fog_scale = 1.0f;

    if (mat_id == ENEMY_MAT_CYAN_CORE) {
        /* Dark-crusted smoldering blood-crimson & molten magma-ember weakpoint. */
        out_albedo = float3(0.04f, 0.01f, 0.008f);
        out_spec_pow = 42.0f;
        out_spec_str = 0.0f;
        out_alpha = half(HORDE_HDR_ALPHA_WEAKPOINT);
        out_fog_scale = 0.35f;

        float pulse = max(emiss, 0.70f) * (1.0f + 0.75f * tell);
        float core_mid = smoothstep(0.18f, 0.72f, ndv);
        float core_hot = pow(ndv, 2.4f);
        float3 crust   = float3(0.025f, 0.008f, 0.007f);
        float3 crimson = float3(1.55f, 0.055f, 0.015f);
        float3 magma   = float3(4.20f, 0.72f, 0.06f);
        float3 col_w = mix(crust, crimson, core_mid);
        col_w = mix(col_w, magma, core_hot * 0.85f) * pulse;
        return col_w;
    }

    if (mat_id == ENEMY_MAT_BASALT) {
        /* Charred basalt armor (0.25x dmg, ricochet). */
        out_albedo = float3(0.042f, 0.036f, 0.034f) * tint_mul;
        out_spec_pow = 22.0f;
        out_spec_str = 0.18f;
    } else {
        /* Soot-black obsidian shell & ember-seam base. */
        out_albedo = float3(0.018f, 0.014f, 0.014f) * tint_mul;
        out_spec_pow = 44.0f;
        out_spec_str = 0.42f;
    }

    float3 direct = kHordeSunColor * (ndl * 0.85f + wrap * 0.15f) * mix(0.10f, 1.0f, sh);
    float3 spec   = kHordeSunColor * (pow(ndh, out_spec_pow) * out_spec_str * sh);

    /* Dual Fresnel rim: warm backlit sun + muted smoky-ash zenith so crowds stay readable. */
    float back_sun = pow(max(dot(-V, L), 0.0f), 2.4f);
    float rim_scale = (mat_id == ENEMY_MAT_BASALT) ? 0.68f : 1.0f;
    float3 rim_warm = kHordeSunColor * (0.20f + 0.88f * back_sun) * fres *
                      mix(0.30f, 1.0f, sh) * (0.48f * rim_scale);
    float3 rim_cool = float3(0.28f, 0.24f, 0.25f) * (0.35f + 0.65f * max(N.y, 0.0f)) *
                      fres * (0.42f * rim_scale) * v_ao;

    float3 col = out_albedo * (amb + direct) + spec + rim_warm + rim_cool;

    if (mat_id == ENEMY_MAT_EMBER) {
        /* Cinder ember: capped below bloom mud; swells x2.8 on telegraph/fuse tell. */
        float e = max(emiss, 0.65f) * mix(1.0f, 2.8f, tell);
        col += float3(1.35f, 0.32f, 0.06f) * e;
    } else if (tell > 0.01f) {
        /* Subtle warm fuse/telegraph rim bleed on body plates. */
        col += float3(1.35f, 0.32f, 0.06f) * (fres * tell * 0.65f);
    }

    return col;
}

/* Shared shading body — ZERO discard_fragment(), ZERO sample_mask, ZERO depth write. */
inline half4 horde_mesh_shade(
    HordeMeshVOut in,
    constant HordeFrameGpu     &frame,
    constant HordeDrawPush     &push,
    device const VfxProxyLight *lights,
    device const uint2         *light_clusters,
    depth2d<float>              shadow_tex,
    texture2d<half>             contact_ao,
    sampler                     shadow_cmp,
    sampler                     linear_clamp,
    float3                      extra_emiss
) {
    uint mat_id   =  in.mat_flags & 0xFu;
    uint hit_kind = (in.mat_flags >> 4u) & 0x3u;
    uint lod      = (in.mat_flags >> 9u) & 0x7u;

    float3 wp = in.wp_fade.xyz;
    float3 cam_pos = float3(frame.cam_x, frame.cam_y, frame.cam_z);
    float3 V = horde_safe_normalize(cam_pos - wp, float3(0.0f, 0.0f, 1.0f));
    float3 N = horde_safe_normalize(float3(in.nrm_ao.xyz), float3(0.0f, 1.0f, 0.0f));
    float3 L = horde_safe_normalize(float3(frame.sun_x, frame.sun_y, frame.sun_z),
                                    float3(0.0f, 1.0f, 0.0f));

    float ao_map = 1.0f;
    if ((frame.flags & HORDE_FRAME_ENABLE_AO) != 0u) {
        float2 ao_uv = clamp(horde_world_to_uv(wp.xz), float2(0.0f), float2(1.0f));
        ao_map = float(contact_ao.sample(linear_clamp, ao_uv).x);
    }

    float sh = 1.0f;
    if ((frame.flags & HORDE_FRAME_ENABLE_SHADOW) != 0u && lod < 2u) {
        float4x4 lvp = horde_mat4_from_arr(frame.light_view_proj);
        sh = horde_sample_shadow(shadow_tex, shadow_cmp, lvp, wp, N, L, lod);
    } else {
        sh = mix(0.55f, 1.0f, ao_map);
    }

    float ao = float(in.nrm_ao.w) * mix(0.70f, 1.0f, ao_map);
    float3 albedo;
    float spec_pow, spec_str, fog_scale;
    half out_alpha;
    float3 col = horde_eval_palette(
        mat_id, N, V, L, ao, sh,
        float(in.fx.x), float(in.fx.z), float(in.fx.w),
        albedo, spec_pow, spec_str, out_alpha, fog_scale);

    /* Optional clustered VfxProxyLight evaluation (Orrery, arrows, blasts). */
    uint light_count = min(push.light_count & HORDE_LIGHT_COUNT_MASK, VFX_MAX_LIGHTS);
    bool has_clusters = (push.light_count & HORDE_LIGHT_HAS_CLUSTERS_BIT) != 0u;
    if (light_count > 0u && mat_id != ENEMY_MAT_CYAN_CORE) {
        if (has_clusters && frame.width > 0u && frame.height > 0u) {
            float4x4 view = horde_mat4_from_arr(frame.view_mat);
            float view_z = max(-(view * float4(wp, 1.0f)).z, VFX_CLUSTER_Z_NEAR);
            float2 suv = clamp(in.pos.xy / float2(float(frame.width), float(frame.height)),
                               float2(0.0f), float2(0.9999f));
            uint cx = min(uint(suv.x * float(VFX_CLUSTER_X)), VFX_CLUSTER_X - 1u);
            uint cy = min(uint(suv.y * float(VFX_CLUSTER_Y)), VFX_CLUSTER_Y - 1u);
            float z_norm = log(view_z / VFX_CLUSTER_Z_NEAR) /
                           log(VFX_CLUSTER_Z_FAR / VFX_CLUSTER_Z_NEAR);
            uint cz = min(uint(clamp(z_norm, 0.0f, 0.9999f) * float(VFX_CLUSTER_Z)),
                          VFX_CLUSTER_Z - 1u);
            uint2 mask = light_clusters[(cz * VFX_CLUSTER_Y + cy) * VFX_CLUSTER_X + cx];

            uint m0 = mask.x;
            while (m0 != 0u) {
                uint idx = ctz(m0);
                m0 &= (m0 - 1u);
                if (idx < light_count) {
                    col += horde_eval_proxy_light(lights[idx], wp, N, V, albedo, spec_pow, spec_str);
                }
            }
            uint m1 = mask.y;
            while (m1 != 0u) {
                uint idx = 32u + ctz(m1);
                m1 &= (m1 - 1u);
                if (idx < light_count) {
                    col += horde_eval_proxy_light(lights[idx], wp, N, V, albedo, spec_pow, spec_str);
                }
            }
        } else {
            uint cap = min(light_count, 16u);
            for (uint i = 0u; i < cap; ++i) {
                col += horde_eval_proxy_light(lights[i], wp, N, V, albedo, spec_pow, spec_str);
            }
        }
    }

    col += extra_emiss;

    /* Stateless tick-based form-preserving hit-flash (amber blast, gold crit, crisp body). */
    float flash = float(in.fx.y);
    if (flash > 0.001f) {
        float3 fcol = (hit_kind == HORDE_HIT_KIND_CRIT)
                    ? float3(4.2f, 2.5f, 0.55f)
                    : ((hit_kind == HORDE_HIT_KIND_BLAST)
                        ? float3(3.6f, 1.25f, 0.22f)
                        : float3(3.2f, 1.85f, 1.05f));
        float f_ndl  = max(dot(N, L), 0.0f);
        float f_fres = pow(1.0f - clamp(dot(N, V), 0.0f, 1.0f), 2.2f);
        float f_form = 0.28f + 0.42f * f_ndl + 0.55f * f_fres;
        col = mix(col, col * 0.35f + fcol * f_form, clamp(flash * flash * 0.65f, 0.0f, 0.65f));
    }

    if ((frame.flags & HORDE_FRAME_DEBUG_LOD) != 0u) {
        float3 dbg = (lod == 0u) ? float3(0.2f, 1.4f, 0.3f)
                   : ((lod == 1u) ? float3(1.4f, 1.2f, 0.2f)
                   : ((lod == 2u) ? float3(1.4f, 0.45f, 0.1f)
                                  : float3(0.9f, 0.2f, 1.4f)));
        col = mix(col, dbg, 0.55f);
    }

    col = horde_apply_fog(col, wp, cam_pos, L, fog_scale);
    col = clamp(col, float3(0.0f), float3(64.0f));
    return half4(half3(col), out_alpha);
}

/* Strictly HSR-preserving OPAQUE fragment shader (ZERO discard / sample_mask / depth). */
fragment half4 horde_mesh_opaque_fs(
    HordeMeshVOut               in             [[stage_in]],
    constant HordeFrameGpu     &frame          [[buffer(0)]],
    constant HordeDrawPush     &push           [[buffer(1)]],
    device const VfxProxyLight *lights         [[buffer(2)]],
    device const uint2         *light_clusters [[buffer(3)]],
    depth2d<float>              shadow_tex     [[texture(0)]],
    texture2d<half>             contact_ao     [[texture(1)]],
    sampler                     shadow_cmp     [[sampler(0)]],
    sampler                     linear_clamp   [[sampler(1)]]
) {
    return horde_mesh_shade(in, frame, push, lights, light_clusters,
                            shadow_tex, contact_ao, shadow_cmp, linear_clamp, float3(0.0f));
}

/* DYING ember-dissolve fragment shader (submitted AFTER all opaque buckets, <= 512). */
fragment half4 horde_mesh_dying_fs(
    HordeMeshVOut               in             [[stage_in]],
    constant HordeFrameGpu     &frame          [[buffer(0)]],
    constant HordeDrawPush     &push           [[buffer(1)]],
    device const VfxProxyLight *lights         [[buffer(2)]],
    device const uint2         *light_clusters [[buffer(3)]],
    depth2d<float>              shadow_tex     [[texture(0)]],
    texture2d<half>             contact_ao     [[texture(1)]],
    sampler                     shadow_cmp     [[sampler(0)]],
    sampler                     linear_clamp   [[sampler(1)]]
) {
    float3 extra = float3(0.0f);
    bool do_dying = kHordeIsDyingDefined ? kHordeIsDying : true;
    if (do_dying) {
        uint seed = (in.mat_flags >> 12u) & 0x3FFu;
        uint mat_id = in.mat_flags & 0xFu;
        float t = clamp(in.wp_fade.w, 0.0f, 1.0f);
        float3 np = in.wp_fade.xyz * 3.6f + float3(float(seed) * 0.17f, -t * 1.4f, float(seed) * 0.31f);
        float n = horde_vnoise3(np) * 0.72f + horde_vnoise3(np * 2.3f) * 0.28f;
        float edge = n - t * 1.12f;
        if (edge < 0.0f) {
            discard_fragment();
        }
        if (edge < 0.16f) {
            float g = 1.0f - edge * (1.0f / 0.16f);
            float3 ecol = (mat_id == ENEMY_MAT_CYAN_CORE)
                        ? float3(5.2f, 0.45f, 0.05f)
                        : float3(4.0f, 0.95f, 0.12f);
            extra = ecol * (g * g * 1.8f);
        }
    }
    return horde_mesh_shade(in, frame, push, lights, light_clusters,
                            shadow_tex, contact_ao, shadow_cmp, linear_clamp, extra);
}

/* -------------------------------------------------------------------------- */
/* 10. LOD3 8x8 Hemi-Octahedral Impostor VS / FS (arch 1..4, after opaque)    */
/* -------------------------------------------------------------------------- */

struct HordeImpVOut {
    float4 pos       [[position]];
    float4 wp_yaw;    /* xyz = world pos, w = yaw */
    float2 uv;        /* atlas UV in [0, 1]^2 */
    half4  fx;        /* x = flash, y = tell, z = tint, w = 0 */
    uint   meta      [[flat]]; /* arch:3 | hit_kind:2 */
};

vertex HordeImpVOut horde_impostor_vs(
    constant HordeFrameGpu   &frame      [[buffer(0)]],
    device const EnemyVert   *vb         [[buffer(1)]],
    constant PartPivot       *pivots     [[buffer(2)]],
    device const EnemyCull16 *cull       [[buffer(3)]],
    device const EnemyVis16  *vis        [[buffer(4)]],
    device const DrawRef     *draw_refs  [[buffer(5)]],
    constant HordeDrawPush   &push       [[buffer(6)]],
    constant HordeArchSpec   *arch_specs [[buffer(7)]],
    uint vid [[vertex_id]],
    uint iid [[instance_id]]
) {
    (void)pivots;
    (void)push;
    DrawRef ref = draw_refs[iid];
    float4 pr = cull[ref.slot].pos_r;
    HordeVisUnpacked u = horde_unpack_vis16(vis[ref.slot]);
    EnemyVert v = vb[vid];

    HordeArchSpec spec = arch_specs[u.arch];
    float2 b = horde_impostor_bounds(spec);
    float sc = max(u.scale, 0.01f) * horde_fuse_swell(u.state, u.fuse_ticks);
    float3 center = pr.xyz + float3(0.0f, b.x * sc, 0.0f);
    float half_ext = b.y * sc;

    float3 cam_pos = float3(frame.cam_x, frame.cam_y, frame.cam_z);
    float3 to_cam = horde_safe_normalize(cam_pos - center, float3(0.0f, 0.0f, 1.0f));
    float3 cam_right = horde_safe_normalize(cross(float3(0.0f, 1.0f, 0.0f), to_cam),
                                            float3(1.0f, 0.0f, 0.0f));
    float3 cam_up = cross(to_cam, cam_right);

    /* Works for [-0.5,0.5], [-1,1], and [0,1] unit quad conventions. */
    float cx = (float(v.pos_ao.x) > 0.25f) ? 1.0f : -1.0f;
    float cy = (float(v.pos_ao.y) > 0.25f) ? 1.0f : -1.0f;
    float3 wp = center + (cam_right * cx + cam_up * cy) * half_ext;

    /* Select nearest 8x8 hemi-octahedral view in enemy local space. */
    float3x3 W = horde_yaw_pitch_mat(u.yaw, 0.0f);
    float3 local_dir = transpose(W) * to_cam;
    float2 oct_uv = horde_hemi_oct_encode(local_dir);
    uint gx = min(uint(oct_uv.x * float(HORDE_IMPOSTOR_GRID)), HORDE_IMPOSTOR_GRID - 1u);
    uint gy = min(uint(oct_uv.y * float(HORDE_IMPOSTOR_GRID)), HORDE_IMPOSTOR_GRID - 1u);

    const float pad = 0.5f / float(HORDE_IMPOSTOR_TILE);
    float2 tile_uv = float2(cx * 0.5f + 0.5f, 0.5f - cy * 0.5f);
    tile_uv = clamp(tile_uv, float2(pad), float2(1.0f - pad));
    float2 atlas_uv = (float2(float(gx), float(gy)) + tile_uv) * (1.0f / float(HORDE_IMPOSTOR_GRID));

    uint hit_age = (frame.tick - u.hit_tick) & 0xFFFu;
    float flash = (u.hit_kind != HORDE_HIT_KIND_NONE && hit_age < 12u)
                ? (1.0f - float(hit_age) * (1.0f / 12.0f)) : 0.0f;
    float tell = (u.state == AI_STATE_TELEGRAPH) ? 1.0f
               : ((u.state == AI_STATE_FUSE) ? 0.85f : 0.0f);
    float tint = float(u.tint_seed & 0x3FFu) * (1.0f / 1023.0f);

    float4x4 vp = horde_mat4_from_arr(frame.view_proj);
    HordeImpVOut o;
    o.pos    = vp * float4(wp, 1.0f);
    o.wp_yaw = float4(wp, u.yaw);
    o.uv     = atlas_uv;
    o.fx     = half4(half(flash), half(tell), half(tint), 0.0h);
    o.meta   = (u.arch & 0x7u) | ((u.hit_kind & 0x3u) << 3u);
    return o;
}

fragment half4 horde_impostor_fs(
    HordeImpVOut            in           [[stage_in]],
    constant HordeFrameGpu &frame        [[buffer(0)]],
    constant HordeDrawPush &push         [[buffer(1)]],
    texture2d_array<half>   imp_albedo   [[texture(0)]],
    texture2d_array<half>   imp_normal   [[texture(1)]],
    sampler                 linear_clamp [[sampler(0)]]
) {
    (void)push;
    uint arch = in.meta & 0x7u;
    uint hit_kind = (in.meta >> 3u) & 0x3u;

    half4 alb = imp_albedo.sample(linear_clamp, in.uv, arch);
    if (alb.a < 0.45h) {
        discard_fragment();
    }
    half4 nrm = imp_normal.sample(linear_clamp, in.uv, arch);

    /* Decode material code: 0=obs, 0.33=basalt, 0.66=ember, 1.0=cyan. */
    float mc = float(nrm.a);
    uint mat_id = (mc > 0.82f) ? ENEMY_MAT_CYAN_CORE
                : ((mc > 0.50f) ? ENEMY_MAT_EMBER
                : ((mc > 0.16f) ? ENEMY_MAT_BASALT : ENEMY_MAT_OBSIDIAN));

    float3 n_local = float3(nrm.xyz) * 2.0f - 1.0f;
    float3 N = horde_safe_normalize(horde_yaw_pitch_mat(in.wp_yaw.w, 0.0f) * n_local,
                                    float3(0.0f, 1.0f, 0.0f));
    float3 wp = in.wp_yaw.xyz;
    float3 cam_pos = float3(frame.cam_x, frame.cam_y, frame.cam_z);
    float3 V = horde_safe_normalize(cam_pos - wp, float3(0.0f, 0.0f, 1.0f));
    float3 L = horde_safe_normalize(float3(frame.sun_x, frame.sun_y, frame.sun_z),
                                    float3(0.0f, 1.0f, 0.0f));

    float3 albedo;
    float spec_pow, spec_str, fog_scale;
    half out_alpha;
    float3 col = horde_eval_palette(
        mat_id, N, V, L, 0.80f, 0.85f,
        1.0f, float(in.fx.y), float(in.fx.z),
        albedo, spec_pow, spec_str, out_alpha, fog_scale);
    if (horde_is_ally(arch)) {
        float ndl_a = max(dot(N, L), 0.0f);
        float fres_a = pow(1.0f - clamp(dot(N, V), 0.0f, 1.0f), 3.0f);
        float3 base_a = float3(alb.rgb);
        col = base_a * (float3(0.32f, 0.28f, 0.22f) + kHordeSunColor * (ndl_a * 0.85f + 0.15f))
            + float3(1.85f, 1.48f, 0.78f) * (fres_a * 0.45f);
        if (mat_id == ENEMY_MAT_EMBER || mat_id == ENEMY_MAT_CYAN_CORE) {
            col += float3(3.6f, 2.9f, 1.5f);
        }
        out_alpha = half(HORDE_HDR_ALPHA_ALLY);
    }

    float flash = float(in.fx.x);
    if (flash > 0.001f) {
        float3 fcol = (hit_kind == HORDE_HIT_KIND_CRIT)
                    ? float3(4.6f, 3.3f, 0.95f)
                    : float3(3.4f, 2.0f, 1.15f);
        col = mix(col, fcol, clamp(flash * 0.82f, 0.0f, 0.85f));
    }

    if ((frame.flags & HORDE_FRAME_DEBUG_LOD) != 0u) {
        col = mix(col, float3(0.2f, 0.9f, 1.5f), 0.55f);
    }

    col = horde_apply_fog(col, wp, cam_pos, L, fog_scale);
    col = clamp(col, float3(0.0f), float3(64.0f));
    return half4(half3(col), out_alpha);
}

/* -------------------------------------------------------------------------- */
/* 11. LOD4 Fullscreen Depth-Tested Compute-Splat Resolve                     */
/* -------------------------------------------------------------------------- */

struct HordeLod4VOut {
    float4 pos [[position]];
};

vertex HordeLod4VOut horde_lod4_vs(uint vid [[vertex_id]]) {
    float2 uv = float2(float((vid << 1u) & 2u), float(vid & 2u));
    HordeLod4VOut o;
    o.pos = float4(uv.x * 2.0f - 1.0f, 1.0f - uv.y * 2.0f, 0.0f, 1.0f);
    return o;
}

fragment half4 horde_lod4_fs(
    HordeLod4VOut                in             [[stage_in]],
    constant HordeFrameGpu      &frame          [[buffer(0)]],
    device const uint           *lod4_splat     [[buffer(1)]],
    depth2d<float, access::read> resolved_depth [[texture(0)]]
) {
    uint2 pix = uint2(in.pos.xy);
    if (pix.x >= frame.width || pix.y >= frame.height) {
        discard_fragment();
    }

    uint packed = lod4_splat[pix.y * frame.width + pix.x];
    if (packed == 0u) {
        discard_fragment();
    }

    uint dw = resolved_depth.get_width();
    uint dh = resolved_depth.get_height();
    uint2 dpix = uint2(min(pix.x, max(dw, 1u) - 1u), min(pix.y, max(dh, 1u) - 1u));
    float z_scene = resolved_depth.read(dpix);

    /* Never overwrite the bow viewmodel (z_win < 0.04) or nearer world geometry. */
    if (horde_is_viewmodel_z(z_scene)) {
        discard_fragment();
    }
    float z_splat = horde_lod4_unpack_z(packed);
    if (z_splat > z_scene + 1.5e-4f) {
        discard_fragment();
    }

    uint p16     = packed & 0xFFFFu;
    uint arch    = p16 & 0x7u;
    uint is_core = (p16 >> 3u) & 0x1u;
    uint is_hit  = (p16 >> 4u) & 0x1u;
    float tint   = float((p16 >> 5u) & 0xFu) * (1.0f / 15.0f);

    /* Reconstruct world position from z_splat for seamless golden-hour fog. */
    float2 uv = (float2(pix) + 0.5f) / float2(float(frame.width), float(frame.height));
    float z_ndc = clamp((z_splat - HORDE_VIEWMODEL_Z_MAX) * (1.0f / (1.0f - HORDE_VIEWMODEL_Z_MAX)),
                        0.0f, 1.0f);
    float4x4 inv_vp = horde_mat4_from_arr(frame.inv_view_proj);
    float4 wp4 = inv_vp * float4(uv.x * 2.0f - 1.0f, 1.0f - uv.y * 2.0f, z_ndc, 1.0f);
    float3 wp = wp4.xyz / max(abs(wp4.w), 1e-5f);

    float3 cam_pos = float3(frame.cam_x, frame.cam_y, frame.cam_z);
    float3 L = horde_safe_normalize(float3(frame.sun_x, frame.sun_y, frame.sun_z),
                                    float3(0.0f, 1.0f, 0.0f));

    float3 col;
    float fog_scale = 1.0f;
    half out_alpha = half(HORDE_HDR_ALPHA_BODY);
    if (horde_is_ally(arch)) {
        /* Radiant alabaster-ivory & pale sunlight-gold Dawn ally silhouette at LOD4. */
        col = (is_core != 0u)
            ? float3(3.4f, 2.8f, 1.45f)
            : float3(0.95f, 0.84f, 0.62f) * mix(0.90f, 1.15f, tint);
        fog_scale = (is_core != 0u) ? 0.55f : 0.90f;
        out_alpha = half(HORDE_HDR_ALPHA_ALLY);
    } else if (is_core != 0u) {
        /* Smoldering blood-crimson / molten-ember glint at LOD4 distance. */
        col = float3(2.85f, 0.22f, 0.025f);
        fog_scale = 0.35f;
        out_alpha = half(HORDE_HDR_ALPHA_WEAKPOINT);
    } else {
        /* Charred soot-obsidian silhouette with faint smoky-ember lift so far swarms read. */
        float3 base = (arch == HORDE_ARCH_COLOSSUS)
                    ? float3(0.055f, 0.038f, 0.034f)
                    : float3(0.038f, 0.028f, 0.026f);
        col = base * mix(0.85f, 1.20f, tint) + float3(0.075f, 0.052f, 0.045f);
    }

    if (is_hit != 0u) {
        col = float3(3.8f, 3.2f, 1.6f);
    }

    if ((frame.flags & HORDE_FRAME_DEBUG_LOD) != 0u) {
        col = float3(1.6f, 0.15f, 0.9f);
    }

    col = horde_apply_fog(col, wp, cam_pos, L, fog_scale);
    col = clamp(col, float3(0.0f), float3(64.0f));
    return half4(half3(col), out_alpha);
}

/* -------------------------------------------------------------------------- */
/* 12. GPU Skeletal Skinning (BAT) — 4-Bone LBS & Organic Stylized Shading    */
/* -------------------------------------------------------------------------- */

/* Matches hh_bake_impostors() for skinned creatures (uses full AABB, no clip). */
inline float2 horde_skin_impostor_bounds(CreatureArchMeta am) {
    float cy = 0.5f * (am.bounds_min.y + am.bounds_max.y);
    float hx = max(abs(am.bounds_min.x), abs(am.bounds_max.x));
    float hy = 0.5f * max(am.bounds_max.y - am.bounds_min.y, 0.1f);
    float hz = max(abs(am.bounds_min.z), abs(am.bounds_max.z));
    float br = max(length(float3(hx, hy, hz)) * 1.15f, 0.35f);
    return float2(cy, br);
}

inline void horde_skin_select_clip(
    thread const HordeVisUnpacked &u,
    uint frame_tick,
    float fade_t,
    thread uint &out_clip_idx,
    thread float &out_u_norm
) {
    const float phase01 = fract(u.phase * (1.0f / HORDE_TWO_PI));
    switch (u.state) {
        case AI_STATE_IDLE:
        case AI_STATE_RECOVER:
            out_clip_idx = HORDE_BAT_CLIP_IDLE;
            out_u_norm   = phase01;
            break;
        case AI_STATE_TELEGRAPH:
            out_clip_idx = HORDE_BAT_CLIP_ATTACK;
            out_u_norm   = 0.10f + 0.30f * (0.5f - 0.5f * cos(u.phase));
            break;
        case AI_STATE_ATTACK:
            out_clip_idx = HORDE_BAT_CLIP_ATTACK;
            out_u_norm   = 0.25f + 0.72f * phase01;
            break;
        case AI_STATE_LUNGE:
            out_clip_idx = HORDE_BAT_CLIP_ATTACK;
            out_u_norm   = 0.38f + 0.56f * phase01;
            break;
        case AI_STATE_FUSE:
            out_clip_idx = HORDE_BAT_CLIP_ATTACK;
            out_u_norm   = clamp(1.0f - float(u.fuse_ticks) * (1.0f / 16.0f), 0.0f, 1.0f);
            break;
        case AI_STATE_STAGGER: {
            out_clip_idx = HORDE_BAT_CLIP_HIT;
            uint hit_age = (frame_tick - u.hit_tick) & 0xFFFu;
            out_u_norm = (hit_age < 120u)
                ? clamp(float(hit_age) * (1.0f / 60.0f), 0.0f, 1.0f)
                : (0.5f + 0.35f * sin(u.phase));
            break;
        }
        case AI_STATE_DYING:
            out_clip_idx = HORDE_BAT_CLIP_HIT;
            out_u_norm   = clamp(fade_t, 0.0f, 1.0f);
            break;
        default:
            /* MARCH, CHASE, ORBIT, SPAWN_DROP, AIRBORNE, VORTEX_PULL, CRASH.
             * u.phase is already integrated with speed in horde_sim.metal. */
            out_clip_idx = HORDE_BAT_CLIP_RUN;
            out_u_norm   = phase01;
            break;
    }
}

inline void horde_skin_eval_lbs(
    SkinnedVert32 v,
    CreatureArchMeta am,
    device const half4 *bat_mats,
    uint clip_idx,
    float u_norm,
    bool fast_2bone,
    bool need_normal,
    thread float3 &out_p,
    thread float3 &out_n
) {
    const float3 bind_p = float3(v.pos_ao.xyz);
    const float3 bind_n = need_normal ? horde_unpack_oct_snorm16(v.nrm_oct) : float3(0.0f, 1.0f, 0.0f);
    if (am.present == 0u || am.bone_count == 0u) {
        out_p = bind_p;
        out_n = bind_n;
        return;
    }

    const CreatureClipMeta cl = am.clips[min(clip_idx, HORDE_BAT_CLIP_COUNT - 1u)];
    const uint fc = max(cl.frame_count, 1u);
    const uint bc = am.bone_count;
    const uint max_j = bc - 1u;

    uint f0, f1;
    float frac;
    if (cl.loop != 0u) {
        float fp = fract(u_norm) * float(fc);
        f0 = min(uint(fp), fc - 1u);
        f1 = (f0 + 1u < fc) ? (f0 + 1u) : 0u;
        frac = fp - floor(fp);
    } else {
        float fp = clamp(u_norm, 0.0f, 1.0f) * float(fc - 1u);
        f0 = min(uint(fp), fc - 1u);
        f1 = min(f0 + 1u, fc - 1u);
        frac = fp - floor(fp);
    }

    const uint base0 = cl.first_mat + f0 * bc;
    float4 b0 = float4(0.0f);
    float4 b1 = float4(0.0f);
    float4 b2 = float4(0.0f);

    if (fast_2bone) {
        /* LOD2 & shadow pass: top-2 sorted weights on frame f0 (no f1 fetch). */
        const float w0_raw = float(v.weights.x);
        const float w1_raw = float(v.weights.y);
        const float inv_w  = 1.0f / max(w0_raw + w1_raw, 1.0f);
        const float w0 = w0_raw * inv_w;
        const uint m0 = (base0 + min(uint(v.joints.x), max_j)) * 3u;
        b0 = float4(bat_mats[m0 + 0u]) * w0;
        b1 = float4(bat_mats[m0 + 1u]) * w0;
        b2 = float4(bat_mats[m0 + 2u]) * w0;
        if (w1_raw > 0.0f) {
            const float w1 = w1_raw * inv_w;
            const uint m1 = (base0 + min(uint(v.joints.y), max_j)) * 3u;
            b0 += float4(bat_mats[m1 + 0u]) * w1;
            b1 += float4(bat_mats[m1 + 1u]) * w1;
            b2 += float4(bat_mats[m1 + 2u]) * w1;
        }
    } else {
        /* LOD0, LOD1 & DYING: full 4-bone LBS smoothly interpolated between f0 and f1. */
        const uint base1 = cl.first_mat + f1 * bc;
        for (uint k = 0u; k < 4u; ++k) {
            const uint wq = uint(v.weights[k]);
            if (wq == 0u) continue;
            const float w = float(wq) * (1.0f / 255.0f);
            const uint j = min(uint(v.joints[k]), max_j);
            const uint o0 = (base0 + j) * 3u;
            const uint o1 = (base1 + j) * 3u;
            const float4 r0 = mix(float4(bat_mats[o0 + 0u]), float4(bat_mats[o1 + 0u]), frac);
            const float4 r1 = mix(float4(bat_mats[o0 + 1u]), float4(bat_mats[o1 + 1u]), frac);
            const float4 r2 = mix(float4(bat_mats[o0 + 2u]), float4(bat_mats[o1 + 2u]), frac);
            b0 += r0 * w;
            b1 += r1 * w;
            b2 += r2 * w;
        }
    }

    const float4 p4 = float4(bind_p, 1.0f);
    out_p = float3(dot(b0, p4), dot(b1, p4), dot(b2, p4));
    if (need_normal) {
        out_n = float3(dot(b0.xyz, bind_n), dot(b1.xyz, bind_n), dot(b2.xyz, bind_n));
    } else {
        out_n = float3(0.0f, 1.0f, 0.0f);
    }
}

inline void horde_skin_animate_vertex(
    SkinnedVert32 v,
    CreatureArchMeta am,
    device const half4 *bat_mats,
    float3 root_pos,
    thread const HordeVisUnpacked &u,
    uint frame_tick,
    float fade_t,
    bool fast_2bone,
    bool need_normal,
    thread float3 &out_world_p,
    thread float3 &out_world_n,
    thread float  &out_flash,
    thread float  &out_tell
) {
    uint hit_age = (frame_tick - u.hit_tick) & 0xFFFu;
    float flash = (u.hit_kind != HORDE_HIT_KIND_NONE && hit_age < 12u)
                ? (1.0f - float(hit_age) * (1.0f / 12.0f))
                : 0.0f;
    out_flash = flash;

    if (u.state == AI_STATE_TELEGRAPH) {
        out_tell = 1.0f;
    } else if (u.state == AI_STATE_ATTACK || u.state == AI_STATE_LUNGE) {
        out_tell = 0.65f;
    } else if (u.state == AI_STATE_FUSE) {
        out_tell = clamp(1.0f - float(u.fuse_ticks) * (1.0f / 16.0f), 0.25f, 1.0f);
    } else {
        out_tell = 0.0f;
    }

    /* Breakable parts (e.g. Behemoth crystal spires 5, 6, 7): collapse to (0,0,0), NEVER NaN. */
    uint part_id = uint(v.meta.y);
    if (part_id >= 5u && part_id < 8u && ((u.part_mask >> part_id) & 1u) == 0u) {
        out_world_p = root_pos;
        out_world_n = float3(0.0f, 1.0f, 0.0f);
        return;
    }

    uint clip_idx;
    float u_norm;
    horde_skin_select_clip(u, frame_tick, fade_t, clip_idx, u_norm);

    float3 p_anim, n_anim;
    horde_skin_eval_lbs(v, am, bat_mats, clip_idx, u_norm, fast_2bone, need_normal, p_anim, n_anim);

    if (u.state == AI_STATE_SPAWN_DROP) {
        p_anim.x *= 0.82f;
        p_anim.z *= 0.82f;
        p_anim.y *= 1.28f;
        n_anim.y *= 0.78f;
    }

    /* Subtle hit-flinch kick on top of the hit/run clip. */
    float flinch = flash * flash * 0.16f;
    p_anim.z -= flinch * 0.28f * clamp(p_anim.y, 0.0f, 1.8f);
    float pitch = clamp(u.pitch - flinch, -1.45f, 1.45f);

    /* Volatile FUSE swell: 1.0 -> 1.45x. */
    float sc = max(u.scale, 0.01f) * horde_fuse_swell(u.state, u.fuse_ticks);
    float3x3 W = horde_yaw_pitch_mat(u.yaw, pitch);

    out_world_p = root_pos + W * (p_anim * sc);
    out_world_n = need_normal
        ? horde_safe_normalize(W * n_anim, float3(0.0f, 1.0f, 0.0f))
        : float3(0.0f, 1.0f, 0.0f);
}

vertex HordeShadowVOut horde_skin_shadow_vs(
    constant HordeFrameGpu     &frame     [[buffer(0)]],
    device const SkinnedVert32 *vb        [[buffer(1)]],
    device const EnemyCull16   *cull      [[buffer(3)]],
    device const EnemyVis16    *vis       [[buffer(4)]],
    device const DrawRef       *draw_refs [[buffer(5)]],
    constant HordeDrawPush     &push      [[buffer(6)]],
    device const half4         *bat_mats  [[buffer(HORDE_BAT_BUF_MATS)]],
    constant CreatureArchMeta  *arch_meta [[buffer(HORDE_BAT_BUF_ARCH_META)]],
    uint vid [[vertex_id]],
    uint iid [[instance_id]]
) {
    DrawRef ref = draw_refs[iid];
    float4 pr = cull[ref.slot].pos_r;
    HordeVisUnpacked u = horde_unpack_vis16(vis[ref.slot]);
    SkinnedVert32 v = vb[vid];
    CreatureArchMeta am = arch_meta[u.arch];

    float3 wp;
    if (push.lod == 2u) {
        /* S-LOD2: 2-tri sun-facing quad, height-faded over the last 8 m. */
        float sc = max(u.scale, 0.01f) * horde_fuse_swell(u.state, u.fuse_ticks);
        float3 cam_pos = float3(frame.cam_x, frame.cam_y, frame.cam_z);
        float max_s = (frame.shadow_half > 1.0f) ? frame.shadow_half : HORDE_SLOD2_DIST;
        float dist = length(pr.xyz - cam_pos);
        float fade = clamp((max_s - dist) * (1.0f / 8.0f), 0.0f, 1.0f);

        float3 sun_dir = horde_safe_normalize(float3(frame.sun_x, frame.sun_y, frame.sun_z),
                                              float3(0.0f, 1.0f, 0.0f));
        float3 right = horde_safe_normalize(cross(float3(0.0f, 1.0f, 0.0f), sun_dir),
                                            float3(1.0f, 0.0f, 0.0f));
        float3 up = float3(0.0f, 1.0f, 0.0f);

        float cx = (float(v.pos_ao.x) > 0.25f) ? 1.0f : -1.0f;
        float cy = (float(v.pos_ao.y) > 0.25f) ? 1.0f : 0.0f;
        float rad = max(am.radius, 0.25f);
        float hgt = max(am.height, 0.25f);
        wp = pr.xyz + right * (cx * rad * sc) + up * (cy * hgt * sc * fade);
    } else {
        float3 wn;
        float flash, tell;
        horde_skin_animate_vertex(
            v, am, bat_mats, pr.xyz, u, frame.tick, 0.0f,
            true, false, wp, wn, flash, tell);
    }

    float4x4 lvp = horde_mat4_from_arr(frame.light_view_proj);
    HordeShadowVOut o;
    o.pos = lvp * float4(wp, 1.0f);
    return o;
}

struct HordeSkinVOut {
    float4 pos       [[position]];
    float4 wp_fade;   /* xyz = world pos, w = dissolve fade_t [0, 1] */
    half4  nrm_ao;    /* xyz = world normal, w = baked AO [0, 1] */
    half4  col_rough; /* rgb = sRGB vertex color [0, 1], a = roughness [0, 1] */
    half4  fx;        /* x = emiss, y = flash, z = tell, w = local_y above root */
    half4  obj_p;     /* xyz = bind-pose object pos (swim-free micro-detail), w = 0 */
    uint   mat_flags [[flat]]; /* mat:4 | hit_kind:2 | arch:3 | lod:3 | seed:10 */
};

vertex HordeSkinVOut horde_skin_vs(
    constant HordeFrameGpu     &frame     [[buffer(0)]],
    device const SkinnedVert32 *vb        [[buffer(1)]],
    device const EnemyCull16   *cull      [[buffer(3)]],
    device const EnemyVis16    *vis       [[buffer(4)]],
    device const DrawRef       *draw_refs [[buffer(5)]],
    constant HordeDrawPush     &push      [[buffer(6)]],
    device const half4         *bat_mats  [[buffer(HORDE_BAT_BUF_MATS)]],
    constant CreatureArchMeta  *arch_meta [[buffer(HORDE_BAT_BUF_ARCH_META)]],
    uint vid [[vertex_id]],
    uint iid [[instance_id]]
) {
    DrawRef ref = draw_refs[iid];
    float4 pr = cull[ref.slot].pos_r;
    HordeVisUnpacked u = horde_unpack_vis16(vis[ref.slot]);
    SkinnedVert32 v = vb[vid];
    CreatureArchMeta am = arch_meta[u.arch];

    const bool fast_2bone = (push.lod >= 2u);
    float3 wp, wn;
    float flash, tell;
    horde_skin_animate_vertex(
        v, am, bat_mats, pr.xyz, u, frame.tick, float(ref.fade_t),
        fast_2bone, true, wp, wn, flash, tell);

    uint mat_id = min(uint(v.meta.x), CREATURE_MAT_COUNT - 1u);
    float emiss = float(v.meta.z) * (1.0f / 255.0f);
    half4 cr = half4(float4(v.color_rgba) * (1.0f / 255.0f));

    float4x4 vp = horde_mat4_from_arr(frame.view_proj);
    HordeSkinVOut o;
    o.pos       = vp * float4(wp, 1.0f);
    o.wp_fade   = float4(wp, float(ref.fade_t));
    o.nrm_ao    = half4(half3(wn), v.pos_ao.w);
    o.col_rough = cr;
    o.fx        = half4(half(emiss), half(flash), half(tell), half(clamp(wp.y - pr.y, 0.0f, 16.0f)));
    o.obj_p     = half4(v.pos_ao.xyz, 0.0h);
    o.mat_flags = (mat_id & 0xFu)
                | ((u.hit_kind & 0x3u) << 4u)
                | ((u.arch & 0x7u) << 6u)
                | ((push.lod & 0x7u) << 9u)
                | ((u.tint_seed & 0x3FFu) << 12u)
                | ((u.status & 0x7Fu) << 22u);
    return o;
}

/* Fast Trowbridge-Reitz GGX + Hammon height-correlated Smith V + Schlick Fresnel. */
inline float horde_ggx_spec(float ndh, float ndl, float ndv, float vdh, float rough, float f0) {
    float a = max(rough * rough, 0.008f);
    float a2 = a * a;
    float d_den = ndh * ndh * (a2 - 1.0f) + 1.0f;
    float D = a2 / max(HORDE_PI * d_den * d_den, 1e-4f);
    float vis = 0.5f / max(mix(2.0f * ndl * ndv, ndl + ndv, a), 0.04f);
    float omv = 1.0f - clamp(vdh, 0.0f, 1.0f);
    float omv2 = omv * omv;
    float F = f0 + (1.0f - f0) * (omv2 * omv2 * omv);
    return min(D * vis * F * ndl, 6.0f);
}

/* Tangent-plane normal perturbation (divergence-safe: no dfdx/dfdy needed). */
inline float3 horde_perturb_normal(float3 N, float3 grad, float strength) {
    float3 tg = grad - N * dot(N, grad);
    return horde_safe_normalize(N - tg * strength, N);
}

inline float3 horde_eval_creature_material(
    uint mat_id,
    bool is_ally,
    float3 srgb_col,
    float roughness,
    float3 N,
    float3 V,
    float3 L,
    float ao,
    float sh,
    float emiss,
    float tell,
    uint tint_seed,
    float3 local_p,
    float detail_fade,
    float anim_time,
    thread float3 &out_albedo,
    thread float  &out_spec_pow,
    thread float  &out_spec_str,
    thread half   &out_alpha,
    thread float  &out_fog_scale
) {
    /* Decode sRGB -> linear and apply subtle +-10% per-instance organic hue/value shift. */
    float3 base_lin = pow(clamp(srgb_col, float3(0.0f), float3(1.0f)), float3(2.2f));
    float s_val = float(tint_seed & 0x1Fu) * (1.0f / 31.0f);          /* 0..1 */
    float s_hue = float((tint_seed >> 5u) & 0x1Fu) * (1.0f / 31.0f);  /* 0..1 */
    float val_mul = mix(0.90f, 1.10f, s_val);
    float3 hue_mul = float3(
        mix(0.94f, 1.06f, s_hue),
        mix(0.98f, 1.02f, 1.0f - abs(s_hue * 2.0f - 1.0f)),
        mix(1.06f, 0.94f, s_hue)
    );
    float3 seed_off = float3(s_val * 13.7f, s_hue * 9.3f, (s_val + s_hue) * 7.1f);
    float ao_c = clamp(ao, 0.0f, 1.0f);

    out_alpha = half(HORDE_HDR_ALPHA_BODY);
    out_fog_scale = 1.0f;

    if (is_ally) {
        /* FACTION_DAWN (arch 5 Dawn Sentinel, arch 6 Dawn Stag):
         * Bypass enemy soot-darkening! Noble alabaster-ivory, burnished bronze/gold,
         * and crimson-gold cape vertex colors with crisp warm GGX specular, subtle
         * radiant pale-gold Fresnel rim, and warm golden-white mat_id==2/3 glow. */
        out_alpha = half(HORDE_HDR_ALPHA_ALLY);
        float3 d_alb = base_lin * mix(0.94f, 1.06f, s_val);
        float  d_rough = clamp(roughness, 0.10f, 0.92f);
        float  d_ao = mix(0.42f, 1.0f, ao_c);
        const bool is_cape = (mat_id == CREATURE_MAT_MEMBRANE);
        if (is_cape) {
            /* Dawn Sentinel's outward (-Z) cape sheet is baked as pale cream lining (the red
             * sheet faces +Z and is backface-culled). Remap cream cape cloth to deep royal
             * crimson while preserving sculpted fold shading, gold trim, and front tabard. */
            if (local_p.z < 0.05f && d_alb.r > 0.16f && d_alb.g > d_alb.r * 0.50f && d_alb.b > d_alb.r * 0.22f) {
                float fold = clamp(dot(d_alb, float3(0.2126f, 0.7152f, 0.0722f)) * 1.45f, 0.45f, 1.25f);
                d_alb = float3(0.30f, 0.011f, 0.014f) * fold * mix(0.94f, 1.06f, s_val);
            } else if (d_alb.r > d_alb.g * 2.4f) {
                d_alb *= float3(0.90f, 0.62f, 0.68f);
            }
            d_rough = clamp(d_rough, 0.66f, 0.92f);
        }

        if (detail_fade > 0.001f && mat_id != CREATURE_MAT_EMBER && mat_id != CREATURE_MAT_CYAN_CORE) {
            float3 dp = (local_p + seed_off) * 10.5f;
            float n0 = horde_vnoise3(dp);
            float g = (n0 - 0.5f) * detail_fade;
            d_alb *= 1.0f + g * 0.12f;
            d_rough = clamp(d_rough - g * 0.12f, 0.12f, 0.90f);
        }

        float ndl_raw = dot(N, L);
        float ndl = max(ndl_raw, 0.0f);
        float ndv = clamp(dot(N, V), 0.0f, 1.0f);
        float3 H = horde_safe_normalize(L + V, N);
        float ndh = max(dot(N, H), 0.0f);
        float vdh = max(dot(V, H), 0.0f);
        float fres = pow(1.0f - ndv, 3.0f);
        float back_sun = pow(saturate(dot(V, -L)), 2.2f);

        float hemi_t = N.y * 0.5f + 0.5f;
        float3 d_sky = float3(0.36f, 0.34f, 0.30f);
        float3 d_gnd = float3(0.26f, 0.19f, 0.12f);
        float3 d_amb = mix(d_gnd, d_sky, hemi_t) * d_ao;

        /* Detect burnished gold/bronze (warm yellow-amber hue) vs ivory/crimson for metallic F0. */
        float gold_w = saturate((d_alb.r - d_alb.b) * 1.8f) * saturate(d_alb.g / max(d_alb.r, 1e-3f) * 1.15f);
        bool is_plate = (mat_id == CREATURE_MAT_BONE);
        float rb = is_plate ? clamp(d_rough * 0.72f, 0.14f, 0.62f)
                            : (is_cape ? clamp(d_rough, 0.66f, 0.92f) : clamp(d_rough, 0.22f, 0.88f));
        float f0 = is_plate ? mix(0.06f, 0.28f, gold_w)
                            : (is_cape ? mix(0.022f, 0.18f, gold_w) : mix(0.045f, 0.18f, gold_w));
        float3 spec_tint = mix(float3(1.0f, 0.96f, 0.88f), float3(1.18f, 0.92f, 0.52f), gold_w);

        float a2 = rb * rb;
        out_albedo = d_alb;
        out_spec_pow = clamp(2.0f / max(a2 * a2, 1e-3f) - 2.0f, 8.0f, 150.0f);
        out_spec_str = mix(0.68f, 0.16f, rb);

        float wrap = clamp((ndl_raw + 0.28f) * (1.0f / 1.28f), 0.0f, 1.0f);
        float3 direct = kHordeSunColor * (ndl * 0.80f + wrap * 0.20f) * mix(0.18f, 1.0f, sh);
        float ggx = horde_ggx_spec(ndh, ndl, max(ndv, 0.04f), vdh, rb, f0);
        float3 spec = kHordeSunColor * spec_tint * (ggx * mix(0.20f, 1.0f, sh) * mix(0.60f, 1.0f, d_ao) * 1.25f);

        float3 col = d_alb * (d_amb + direct * mix(0.76f, 1.0f, d_ao)) + spec;

        if (is_cape) {
            /* Restrained deep ruby-crimson backlit translucency (no peach/cream washout). */
            float3 sss_dir = horde_safe_normalize(L + N * 0.30f, L);
            float sss_back = pow(saturate(dot(V, -sss_dir)), 2.6f);
            float3 sss_col = d_alb * float3(1.15f, 0.24f, 0.18f);
            col += kHordeSunColor * sss_col * (sss_back * 0.30f * mix(0.30f, 1.0f, sh));
        }

        /* Subtle radiant pale-gold Fresnel rim (restrained on crimson capes so velvet stays rich). */
        float rim_w = is_cape ? 0.18f : 1.0f;
        float3 dawn_rim = float3(1.85f, 1.50f, 0.82f) * fres * (0.28f + 0.55f * back_sun) * mix(0.45f, 1.0f, sh) * rim_w;
        col += dawn_rim;

        if (mat_id == CREATURE_MAT_EMBER || mat_id == CREATURE_MAT_CYAN_CORE) {
            /* Crisp warm golden-white visor, spear-tip & antler-tip radiance (~30% less bloom). */
            float pulse = 0.90f + 0.10f * sin(anim_time * 2.8f + s_hue * HORDE_TWO_PI);
            float e_int = max(emiss, 0.45f);
            float3 glow = mix(float3(2.80f, 2.05f, 0.88f), float3(4.60f, 3.95f, 2.35f), saturate(e_int));
            col += glow * (0.58f + 0.92f * e_int) * pulse;
            out_fog_scale = 0.55f;
        }
        return col;
    }

    if (mat_id == CREATURE_MAT_CYAN_CORE) {
        /* Grim dark-fantasy weakpoint (Beetle blight sac, Behemoth volcanic spires/core, Wendigo eyes):
         * charred obsidian-scab crust split by furious smoldering blood-crimson & molten magma-ember
         * fissures — ignores any legacy baked cyan/blue vertex tint; NEVER flat glowing candy. */
        out_albedo = float3(0.028f, 0.010f, 0.009f);
        out_spec_pow = 42.0f;
        out_spec_str = 0.0f;
        out_alpha = half(HORDE_HDR_ALPHA_WEAKPOINT);
        out_fog_scale = 0.35f;

        float pulse_rate = mix(2.2f, 9.5f, tell);
        float pulse = 0.80f + 0.20f * sin(anim_time * pulse_rate + s_val * HORDE_TWO_PI);

        /* Cracked volcanic/veined crust: dark slag plates (~55-65%) over razor-sharp molten fissures. */
        float fissure = 0.34f;
        float crust_mask = 0.52f;
        if (detail_fade > 0.001f) {
            float3 vp = local_p * 5.2f + seed_off + float3(0.0f, -anim_time * 0.14f, 0.0f);
            float n0 = horde_vnoise3(vp);
            float n1 = horde_vnoise3(vp * 2.35f + float3(3.1f, 1.7f, -2.4f));
            float r0 = 1.0f - abs(n0 * 2.0f - 1.0f);
            float r1 = 1.0f - abs(n1 * 2.0f - 1.0f);
            float raw_fiss = saturate(pow(r0, 4.0f) * 1.15f + pow(r1, 3.0f) * 0.55f);
            float raw_crust = smoothstep(0.28f, 0.68f, 1.0f - raw_fiss);
            fissure = mix(0.34f, raw_fiss, detail_fade);
            crust_mask = mix(0.52f, raw_crust, detail_fade);
            /* Subtle jagged slag-crust normal bump along fissure edges. */
            N = horde_perturb_normal(N, float3(n0 - 0.5f, n1 - 0.5f, (r0 - 0.5f) * 0.6f),
                                     0.38f * detail_fade);
        }

        float ndl = max(dot(N, L), 0.0f);
        float ndv = clamp(dot(N, V), 0.0f, 1.0f);
        float3 H = horde_safe_normalize(L + V, N);
        float ndh = max(dot(N, H), 0.0f);
        float vdh = max(dot(V, H), 0.0f);
        float fres = pow(1.0f - ndv, 3.0f);

        /* Deep inner fire reads hottest straight-on and inside cracks; grazing edges stay charred dark. */
        float core_depth = pow(ndv, 1.65f) * mix(0.45f, 1.0f, ao_c);
        float fire_drive = saturate(fissure * 0.82f + core_depth * (0.58f - 0.28f * crust_mask) + tell * 0.35f);
        float e_scale = (0.48f + 0.62f * max(emiss, 0.35f)) * (1.0f + 0.85f * tell) * pulse;

        float3 charred_crust = float3(0.016f, 0.009f, 0.009f);
        float3 dried_blood   = float3(0.16f, 0.012f, 0.007f);
        float3 blood_crimson = float3(1.45f, 0.048f, 0.012f);
        float3 molten_magma  = float3(4.10f, 0.68f, 0.055f);

        float3 crust_lit = charred_crust * (float3(0.16f, 0.12f, 0.11f) + kHordeSunColor * ndl * mix(0.15f, 0.85f, sh));
        float3 glow = mix(dried_blood, blood_crimson, smoothstep(0.16f, 0.56f, fire_drive));
        glow = mix(glow, molten_magma, smoothstep(0.58f, 0.94f, fire_drive));
        float glow_w = smoothstep(0.12f, 0.48f, fire_drive) * (1.0f - 0.52f * crust_mask * (1.0f - tell * 0.6f));

        /* Wet obsidian-slag GGX glint + restrained sinister crimson grazing rim. */
        float slag_rough = mix(0.24f, 0.58f, crust_mask);
        float glint = horde_ggx_spec(ndh, max(ndl, 0.06f), max(ndv, 0.05f), vdh, slag_rough, 0.055f);
        float3 out_c = crust_lit + glow * (glow_w * e_scale);
        out_c += kHordeSunColor * (glint * mix(0.25f, 0.70f, sh) * 0.45f)
               + float3(0.65f, 0.035f, 0.010f) * (fres * (0.28f + 0.55f * tell));
        return out_c;
    }

    /* Strip any legacy cyan/blue cast from baked vertex colors for a grim dark-fantasy palette. */
    float3 grim_lin = base_lin;
    grim_lin.b = min(grim_lin.b, max(grim_lin.r, grim_lin.g) * 0.84f);
    float grim_luma = dot(grim_lin, float3(0.2126f, 0.7152f, 0.0722f));
    float3 albedo = grim_lin * (val_mul * hue_mul);
    if (mat_id == CREATURE_MAT_HIDE || mat_id == CREATURE_MAT_EMBER) {
        /* Charred obsidian / soot-black / dried-blood umber hide & fur. */
        albedo = mix(float3(grim_luma), albedo, 0.62f) * float3(0.66f, 0.56f, 0.49f);
        albedo = mix(float3(0.018f, 0.011f, 0.010f), albedo, mix(0.45f, 1.0f, ao_c));
    } else if (mat_id == CREATURE_MAT_BONE) {
        /* Weathered, soot- and dried-blood-stained bone, horn, antler & dark chitin. */
        albedo = mix(float3(grim_luma), albedo, 0.55f) * float3(0.88f, 0.76f, 0.58f);
        albedo = mix(float3(0.065f, 0.024f, 0.016f), albedo, smoothstep(0.10f, 0.76f, ao_c));
    } else if (mat_id == CREATURE_MAT_MEMBRANE) {
        /* Tattered bruised-umber leather, dried-blood wing membrane & blighted moss. */
        albedo = mix(float3(grim_luma), albedo, 0.68f) * float3(0.76f, 0.60f, 0.50f);
    }
    float rough = clamp(roughness, 0.08f, 0.98f);
    float micro_ao = 1.0f;

    /* Multi-scale object-space procedural micro-grain (smoothly faded to 0 past 28 m). */
    if (detail_fade > 0.001f) {
        if (mat_id == CREATURE_MAT_HIDE || mat_id == CREATURE_MAT_EMBER) {
            /* Gritty directional fibrous fur / scarred hide stretched along spine (Z). */
            float3 fp = (local_p + seed_off) * float3(16.0f, 12.5f, 4.4f);
            float g0 = horde_vnoise3(fp);
            float gx = horde_vnoise3(fp + float3(0.42f, 0.0f, 0.0f)) - g0;
            float gy = horde_vnoise3(fp + float3(0.0f, 0.42f, 0.0f)) - g0;
            float g_fine = horde_vnoise3(fp * 2.35f + float3(5.2f, -3.7f, 1.9f));
            float fiber = (g0 * 0.65f + g_fine * 0.35f) - 0.5f;
            albedo *= 1.0f + fiber * (0.36f * detail_fade);
            rough = clamp(rough - fiber * (0.18f * detail_fade), 0.16f, 0.98f);
            micro_ao = 1.0f - max(-fiber, 0.0f) * (0.38f * detail_fade);
            N = horde_perturb_normal(N, float3(gx, gy, (g_fine - 0.5f) * 0.35f), 0.48f * detail_fade);
        } else if (mat_id == CREATURE_MAT_BONE) {
            /* Striated weathered bone / horn / chitin growth ridges + grime-stained pits. */
            float3 bp = (local_p + seed_off) * float3(11.0f, 11.0f, 11.0f);
            float n0 = horde_vnoise3(bp);
            float n1 = horde_vnoise3(bp * 2.6f + float3(-2.3f, 4.1f, 0.8f));
            float ridge = sin((local_p.y * 26.0f + local_p.z * 9.0f) + n0 * 4.8f) * 0.5f;
            float grain = (n1 - 0.5f) * 0.55f + ridge * 0.45f;
            albedo *= 1.0f + grain * (0.28f * detail_fade);
            /* Subtle dried-blood/soot stain in recessed striations. */
            float stain = saturate(-grain * 1.4f) * detail_fade;
            albedo = mix(albedo, albedo * float3(0.72f, 0.46f, 0.38f), stain * 0.55f);
            rough = clamp(rough - grain * (0.24f * detail_fade), 0.14f, 0.86f);
            micro_ao = 1.0f - max(-grain, 0.0f) * (0.40f * detail_fade);
            float r_dy = cos((local_p.y * 26.0f + local_p.z * 9.0f) + n0 * 4.8f);
            N = horde_perturb_normal(N, float3((n1 - 0.5f) * 0.6f, r_dy * 0.45f, (n0 - 0.5f) * 0.5f),
                                     0.34f * detail_fade);
        } else if (mat_id == CREATURE_MAT_MEMBRANE) {
            /* Darkened organic wing-membrane veining & blighted mottling. */
            float3 mp = (local_p + seed_off) * float3(8.5f, 8.5f, 5.5f);
            float m0 = horde_vnoise3(mp);
            float m_vein = 1.0f - abs(m0 * 2.0f - 1.0f);
            float m_var = (m0 - 0.5f) * 0.28f - m_vein * m_vein * 0.16f;
            albedo *= 1.0f + m_var * detail_fade;
            rough = clamp(rough + (m0 - 0.5f) * (0.16f * detail_fade), 0.24f, 0.96f);
        }
    }

    float ndl_raw = dot(N, L);
    float ndl = max(ndl_raw, 0.0f);
    float ndv = clamp(dot(N, V), 0.0f, 1.0f);
    float3 H = horde_safe_normalize(L + V, N);
    float ndh = max(dot(N, H), 0.0f);
    float vdh = max(dot(V, H), 0.0f);
    float fres = pow(1.0f - ndv, 3.0f);

    float v_ao = mix(0.24f, 1.0f, ao_c) * micro_ao;

    /* Grim dark-fantasy hemisphere ambient: scorched umber bounce, muted ashen-slate sky (no neon blue). */
    float hemi_t = N.y * 0.5f + 0.5f;
    float sun_side = saturate(dot(N, float3(L.x, 0.0f, L.z)) * 0.5f + 0.5f);
    float3 sky_col = mix(float3(0.16f, 0.16f, 0.20f), float3(0.28f, 0.20f, 0.16f), sun_side * 0.50f);
    float3 gnd_col = mix(float3(0.14f, 0.08f, 0.055f), float3(0.26f, 0.13f, 0.075f), sun_side * 0.55f);
    float3 amb = mix(gnd_col, sky_col, hemi_t) * v_ao;

    float back_sun = pow(saturate(dot(V, -L)), 2.4f);

    if (mat_id == CREATURE_MAT_BONE) {
        /* Weathered stained bone / horn / antler / striated chitin & dark armor plate. */
        float rb = clamp(rough * 0.78f, 0.14f, 0.80f);
        float a2 = rb * rb;
        out_albedo = albedo;
        out_spec_pow = clamp(2.0f / max(a2 * a2, 1e-3f) - 2.0f, 10.0f, 140.0f);
        out_spec_str = mix(0.56f, 0.14f, rb);

        float crev_ao = mix(0.20f, 1.0f, ao_c) * micro_ao;
        float wrap = clamp((ndl_raw + 0.18f) * (1.0f / 1.18f), 0.0f, 1.0f);
        float3 direct = kHordeSunColor * (ndl * 0.86f + wrap * 0.14f) * mix(0.08f, 1.0f, sh);
        float ggx = horde_ggx_spec(ndh, ndl, max(ndv, 0.04f), vdh, rb, 0.05f);
        float3 spec = kHordeSunColor * (ggx * sh * mix(0.55f, 1.0f, crev_ao) * 1.05f);
        float3 rim_warm = kHordeSunColor * (0.14f + 0.78f * back_sun) * fres *
                          mix(0.24f, 1.0f, sh) * 0.28f;
        float3 rim_ash = float3(0.26f, 0.23f, 0.23f) * fres * 0.16f * crev_ao;
        float3 col = albedo * (amb * (crev_ao / max(v_ao, 1e-3f)) + direct * mix(0.65f, 1.0f, crev_ao))
                   + spec + rim_warm + rim_ash;
        if (tell > 0.01f) {
            col += float3(1.85f, 0.18f, 0.025f) * (fres * tell * 0.45f);
        }
        return col;
    }

    if (mat_id == CREATURE_MAT_MEMBRANE) {
        /* Thin wing membrane / tattered cloth / blighted moss with blood-amber backlit SSS. */
        out_albedo = albedo;
        out_spec_pow = 14.0f;
        out_spec_str = mix(0.20f, 0.05f, rough);

        float wrap = clamp((abs(ndl_raw) + 0.42f) * (1.0f / 1.42f), 0.0f, 1.0f);
        float3 direct = kHordeSunColor * wrap * mix(0.14f, 1.0f, sh);
        float ggx = horde_ggx_spec(ndh, max(abs(ndl_raw), 0.05f), max(ndv, 0.04f), vdh,
                                   clamp(rough, 0.34f, 0.94f), 0.03f);
        float3 spec = kHordeSunColor * (ggx * sh * 0.55f);

        /* Distorted-normal backlit subsurface transmission (eclipse blood-crimson / amber glow). */
        float3 sss_dir = horde_safe_normalize(L + N * 0.32f, L);
        float sss_back = pow(saturate(dot(V, -sss_dir)), 2.4f);
        float sss_wrap = saturate((-ndl_raw + 0.32f) * 0.72f);
        float3 sss_tint = mix(albedo, albedo * float3(1.60f, 0.48f, 0.16f) + float3(0.20f, 0.032f, 0.006f), 0.65f);
        float3 sss = kHordeSunColor * sss_tint * (sss_back * 1.90f + sss_wrap * 0.38f)
                   * mix(0.36f, 1.0f, sh) * mix(0.55f, 1.0f, ao_c);

        float3 rim_warm = kHordeSunColor * (0.16f + 0.80f * back_sun) * fres * 0.30f;
        float3 rim_ash = float3(0.24f, 0.21f, 0.22f) * fres * 0.18f * v_ao;
        return albedo * (amb + direct) + spec + sss + rim_warm + rim_ash;
    }

    /* Default: CREATURE_MAT_HIDE (0) and lit base of CREATURE_MAT_EMBER (2). */
    float a2 = rough * rough;
    out_albedo = albedo;
    out_spec_pow = clamp(2.0f / max(a2 * a2, 1e-3f) - 2.0f, 4.0f, 110.0f);
    out_spec_str = mix(0.42f, 0.06f, rough);

    float wrap = clamp((ndl_raw + 0.32f) * (1.0f / 1.32f), 0.0f, 1.0f);
    float3 direct = kHordeSunColor * (ndl * 0.76f + wrap * 0.24f) * mix(0.08f, 1.0f, sh);
    float ggx = horde_ggx_spec(ndh, ndl, max(ndv, 0.04f), vdh, clamp(rough, 0.20f, 0.96f), 0.038f);
    float3 spec = kHordeSunColor * (ggx * sh * mix(0.48f, 1.0f, v_ao));

    /* Menacing backlit amber-sun rim + muted smoky-ash zenith rim for crisp dark silhouettes. */
    float3 rim_warm = kHordeSunColor * (0.14f + 0.90f * back_sun) * fres *
                      mix(0.24f, 1.0f, sh) * 0.34f * mix(0.55f, 1.0f, v_ao);
    float3 rim_ash = float3(0.26f, 0.23f, 0.24f) * (0.30f + 0.70f * max(N.y, 0.0f)) *
                     fres * 0.30f * v_ao;

    float3 col = albedo * (amb + direct * mix(0.66f, 1.0f, v_ao)) + spec + rim_warm + rim_ash;

    if (mat_id == CREATURE_MAT_EMBER) {
        /* Smoldering blood-crimson & molten magma-ember seams/eyes (never blue/cyan). */
        float pulse = (0.86f + 0.14f * sin(anim_time * 3.1f + s_hue * HORDE_TWO_PI)) * mix(1.0f, 2.4f, tell);
        float e_int = max(emiss, 0.30f) * max(grim_luma * 1.4f, 0.45f);
        float3 ember_col = mix(float3(1.65f, 0.08f, 0.015f), float3(3.60f, 0.62f, 0.05f), saturate(e_int));
        col += ember_col * (0.85f + 1.85f * e_int) * pulse;
    } else if (tell > 0.01f) {
        col += float3(1.95f, 0.16f, 0.02f) * (fres * tell * 0.62f);
    }

    return col;
}

/* Shared skinned shading body — ZERO discard_fragment(), ZERO sample_mask, ZERO depth write. */
inline half4 horde_skin_shade(
    HordeSkinVOut               in,
    constant HordeFrameGpu     &frame,
    constant HordeDrawPush     &push,
    device const VfxProxyLight *lights,
    device const uint2         *light_clusters,
    depth2d<float>              shadow_tex,
    texture2d<half>             contact_ao,
    sampler                     shadow_cmp,
    sampler                     linear_clamp,
    float3                      extra_emiss
) {
    uint mat_id   =  in.mat_flags & 0xFu;
    uint hit_kind = (in.mat_flags >> 4u) & 0x3u;
    uint arch     = (in.mat_flags >> 6u) & 0x7u;
    uint lod      = (in.mat_flags >> 9u) & 0x7u;
    uint seed     = (in.mat_flags >> 12u) & 0x3FFu;

    float3 wp = in.wp_fade.xyz;
    float3 cam_pos = float3(frame.cam_x, frame.cam_y, frame.cam_z);
    float3 to_cam = cam_pos - wp;
    float cam_dist = length(to_cam);
    float3 V = (cam_dist > 1e-5f) ? (to_cam / cam_dist) : float3(0.0f, 0.0f, 1.0f);
    float3 N = horde_safe_normalize(float3(in.nrm_ao.xyz), float3(0.0f, 1.0f, 0.0f));
    float3 L = horde_safe_normalize(float3(frame.sun_x, frame.sun_y, frame.sun_z),
                                    float3(0.0f, 1.0f, 0.0f));

    float ao_map = 1.0f;
    if ((frame.flags & HORDE_FRAME_ENABLE_AO) != 0u) {
        float2 ao_uv = clamp(horde_world_to_uv(wp.xz), float2(0.0f), float2(1.0f));
        ao_map = float(contact_ao.sample(linear_clamp, ao_uv).x);
    }

    float sh = 1.0f;
    if ((frame.flags & HORDE_FRAME_ENABLE_SHADOW) != 0u && lod < 2u) {
        float4x4 lvp = horde_mat4_from_arr(frame.light_view_proj);
        sh = horde_sample_shadow(shadow_tex, shadow_cmp, lvp, wp, N, L, lod);
    } else {
        sh = mix(0.55f, 1.0f, ao_map);
    }

    /* Grounded contact-AO boost near local_y < 0.25 m so paws, hooves & beetle legs feel planted. */
    float local_y = float(in.fx.w);
    uint status   = (in.mat_flags >> 22u) & 0x7Fu;
    bool is_ally  = horde_is_ally(arch);
    float foot_ao = (arch != HORDE_ARCH_MANTA && arch != HORDE_ARCH_RIFT_ARCHON)
                  ? mix(0.50f, 1.0f, smoothstep(0.0f, 0.25f, local_y))
                  : 1.0f;
    float ao = float(in.nrm_ao.w) * mix(0.68f, 1.0f, ao_map) * foot_ao;
    float detail_fade = 1.0f - smoothstep(10.0f, 28.0f, cam_dist);
    float anim_time = float(frame.tick) * (1.0f / 120.0f);
    float3 albedo;
    float spec_pow, spec_str, fog_scale;
    half out_alpha;
    float3 col = horde_eval_creature_material(
        mat_id, is_ally, float3(in.col_rough.xyz), float(in.col_rough.w),
        N, V, L, ao, sh,
        float(in.fx.x), float(in.fx.z), seed,
        float3(in.obj_p.xyz), detail_fade, anim_time,
        albedo, spec_pow, spec_str, out_alpha, fog_scale);

    /* Optional clustered VfxProxyLight evaluation (Orrery, arrows, blasts). */
    uint light_count = min(push.light_count & HORDE_LIGHT_COUNT_MASK, VFX_MAX_LIGHTS);
    bool has_clusters = (push.light_count & HORDE_LIGHT_HAS_CLUSTERS_BIT) != 0u;
    if (light_count > 0u && mat_id != CREATURE_MAT_CYAN_CORE) {
        if (has_clusters && frame.width > 0u && frame.height > 0u) {
            float4x4 view = horde_mat4_from_arr(frame.view_mat);
            float view_z = max(-(view * float4(wp, 1.0f)).z, VFX_CLUSTER_Z_NEAR);
            float2 suv = clamp(in.pos.xy / float2(float(frame.width), float(frame.height)),
                               float2(0.0f), float2(0.9999f));
            uint cx = min(uint(suv.x * float(VFX_CLUSTER_X)), VFX_CLUSTER_X - 1u);
            uint cy = min(uint(suv.y * float(VFX_CLUSTER_Y)), VFX_CLUSTER_Y - 1u);
            float z_norm = log(view_z / VFX_CLUSTER_Z_NEAR) /
                           log(VFX_CLUSTER_Z_FAR / VFX_CLUSTER_Z_NEAR);
            uint cz = min(uint(clamp(z_norm, 0.0f, 0.9999f) * float(VFX_CLUSTER_Z)),
                          VFX_CLUSTER_Z - 1u);
            uint2 mask = light_clusters[(cz * VFX_CLUSTER_Y + cy) * VFX_CLUSTER_X + cx];

            uint m0 = mask.x;
            while (m0 != 0u) {
                uint idx = ctz(m0);
                m0 &= (m0 - 1u);
                if (idx < light_count) {
                    col += horde_eval_proxy_light(lights[idx], wp, N, V, albedo, spec_pow, spec_str);
                }
            }
            uint m1 = mask.y;
            while (m1 != 0u) {
                uint idx = 32u + ctz(m1);
                m1 &= (m1 - 1u);
                if (idx < light_count) {
                    col += horde_eval_proxy_light(lights[idx], wp, N, V, albedo, spec_pow, spec_str);
                }
            }
        } else {
            uint cap = min(light_count, 16u);
            for (uint i = 0u; i < cap; ++i) {
                col += horde_eval_proxy_light(lights[i], wp, N, V, albedo, spec_pow, spec_str);
            }
        }
    }

    /* Astral-Rime chill/freeze: subtle pale frosted-silver-ivory rim (NOT neon cyan!). */
    if (!is_ally && HORDE_STATUS_KIND(status) == HORDE_STATUS_RIME) {
        uint ttl = HORDE_STATUS_TTL(status);
        if (ttl > 0u) {
            float fw = clamp(float(ttl) * (1.0f / 10.0f), 0.28f, 1.0f);
            float r_fres = pow(1.0f - clamp(dot(N, V), 0.0f, 1.0f), 2.4f);
            float3 frost_col = float3(0.92f, 0.90f, 0.86f);
            col = mix(col, col * 0.72f + frost_col * 0.34f, fw * 0.35f);
            col += frost_col * (r_fres * fw * 0.85f);
        }
    }

    col += extra_emiss;

    /* Form-preserving hit-flash (N.L + Fresnel, amber-gold crit / magma blast / warm-ivory body). */
    float flash = float(in.fx.y);
    if (flash > 0.001f) {
        float3 fcol = (hit_kind == HORDE_HIT_KIND_CRIT)
                    ? float3(4.4f, 2.35f, 0.45f)
                    : ((hit_kind == HORDE_HIT_KIND_BLAST)
                        ? float3(4.0f, 0.85f, 0.12f)
                        : float3(3.2f, 1.85f, 1.05f));
        float f_ndl  = max(dot(N, L), 0.0f);
        float f_fres = pow(1.0f - clamp(dot(N, V), 0.0f, 1.0f), 2.2f);
        float f_form = 0.28f + 0.42f * f_ndl + 0.55f * f_fres;
        col = mix(col, col * 0.35f + fcol * f_form, clamp(flash * flash * 0.65f, 0.0f, 0.65f));
    }

    if ((frame.flags & HORDE_FRAME_DEBUG_LOD) != 0u) {
        float3 dbg = (lod == 0u) ? float3(0.2f, 1.4f, 0.3f)
                   : ((lod == 1u) ? float3(1.4f, 1.2f, 0.2f)
                   : ((lod == 2u) ? float3(1.4f, 0.45f, 0.1f)
                                  : float3(0.9f, 0.2f, 1.4f)));
        col = mix(col, dbg, 0.55f);
    }

    col = horde_apply_fog(col, wp, cam_pos, L, fog_scale);
    col = clamp(col, float3(0.0f), float3(64.0f));
    return half4(half3(col), out_alpha);
}

/* Strictly HSR-preserving skinned OPAQUE FS (ZERO discard / sample_mask / depth). */
fragment half4 horde_skin_opaque_fs(
    HordeSkinVOut               in             [[stage_in]],
    constant HordeFrameGpu     &frame          [[buffer(0)]],
    constant HordeDrawPush     &push           [[buffer(1)]],
    device const VfxProxyLight *lights         [[buffer(2)]],
    device const uint2         *light_clusters [[buffer(3)]],
    depth2d<float>              shadow_tex     [[texture(0)]],
    texture2d<half>             contact_ao     [[texture(1)]],
    sampler                     shadow_cmp     [[sampler(0)]],
    sampler                     linear_clamp   [[sampler(1)]]
) {
    return horde_skin_shade(in, frame, push, lights, light_clusters,
                            shadow_tex, contact_ao, shadow_cmp, linear_clamp, float3(0.0f));
}

/* Skinned DYING ember-dissolve FS (submitted AFTER all opaque buckets, <= 512). */
fragment half4 horde_skin_dying_fs(
    HordeSkinVOut               in             [[stage_in]],
    constant HordeFrameGpu     &frame          [[buffer(0)]],
    constant HordeDrawPush     &push           [[buffer(1)]],
    device const VfxProxyLight *lights         [[buffer(2)]],
    device const uint2         *light_clusters [[buffer(3)]],
    depth2d<float>              shadow_tex     [[texture(0)]],
    texture2d<half>             contact_ao     [[texture(1)]],
    sampler                     shadow_cmp     [[sampler(0)]],
    sampler                     linear_clamp   [[sampler(1)]]
) {
    float3 extra = float3(0.0f);
    bool do_dying = kHordeIsDyingDefined ? kHordeIsDying : true;
    if (do_dying) {
        uint seed = (in.mat_flags >> 12u) & 0x3FFu;
        uint mat_id = in.mat_flags & 0xFu;
        float t = clamp(in.wp_fade.w, 0.0f, 1.0f);
        float3 np = in.wp_fade.xyz * 3.6f + float3(float(seed) * 0.17f, -t * 1.4f, float(seed) * 0.31f);
        float n = horde_vnoise3(np) * 0.72f + horde_vnoise3(np * 2.3f) * 0.28f;
        float edge = n - t * 1.12f;
        if (edge < 0.0f) {
            discard_fragment();
        }
        if (edge < 0.16f) {
            float g = 1.0f - edge * (1.0f / 0.16f);
            uint arch_d = (in.mat_flags >> 6u) & 0x7u;
            float3 ecol = horde_is_ally(arch_d)
                        ? float3(4.8f, 3.8f, 1.6f)
                        : ((mat_id == CREATURE_MAT_CYAN_CORE)
                            ? float3(5.2f, 0.45f, 0.05f)
                            : float3(4.0f, 0.95f, 0.12f));
            extra = ecol * (g * g * 1.8f);
        }
    }
    return horde_skin_shade(in, frame, push, lights, light_clusters,
                            shadow_tex, contact_ao, shadow_cmp, linear_clamp, extra);
}

/* Skinned LOD3 8x8 Hemi-Octahedral Impostor VS / FS (all 5 archetypes). */
vertex HordeImpVOut horde_skin_impostor_vs(
    constant HordeFrameGpu     &frame     [[buffer(0)]],
    device const SkinnedVert32 *vb        [[buffer(1)]],
    device const EnemyCull16   *cull      [[buffer(3)]],
    device const EnemyVis16    *vis       [[buffer(4)]],
    device const DrawRef       *draw_refs [[buffer(5)]],
    constant HordeDrawPush     &push      [[buffer(6)]],
    constant CreatureArchMeta  *arch_meta [[buffer(HORDE_BAT_BUF_ARCH_META)]],
    uint vid [[vertex_id]],
    uint iid [[instance_id]]
) {
    (void)push;
    DrawRef ref = draw_refs[iid];
    float4 pr = cull[ref.slot].pos_r;
    HordeVisUnpacked u = horde_unpack_vis16(vis[ref.slot]);
    SkinnedVert32 v = vb[vid];

    float2 b = horde_skin_impostor_bounds(arch_meta[u.arch]);
    float sc = max(u.scale, 0.01f) * horde_fuse_swell(u.state, u.fuse_ticks);
    float3 center = pr.xyz + float3(0.0f, b.x * sc, 0.0f);
    float half_ext = b.y * sc;

    float3 cam_pos = float3(frame.cam_x, frame.cam_y, frame.cam_z);
    float3 to_cam = horde_safe_normalize(cam_pos - center, float3(0.0f, 0.0f, 1.0f));
    float3 cam_right = horde_safe_normalize(cross(float3(0.0f, 1.0f, 0.0f), to_cam),
                                            float3(1.0f, 0.0f, 0.0f));
    float3 cam_up = cross(to_cam, cam_right);

    float cx = (float(v.pos_ao.x) > 0.25f) ? 1.0f : -1.0f;
    float cy = (float(v.pos_ao.y) > 0.25f) ? 1.0f : -1.0f;
    float3 wp = center + (cam_right * cx + cam_up * cy) * half_ext;

    float3x3 W = horde_yaw_pitch_mat(u.yaw, 0.0f);
    float3 local_dir = transpose(W) * to_cam;
    float2 oct_uv = horde_hemi_oct_encode(local_dir);
    uint gx = min(uint(oct_uv.x * float(HORDE_IMPOSTOR_GRID)), HORDE_IMPOSTOR_GRID - 1u);
    uint gy = min(uint(oct_uv.y * float(HORDE_IMPOSTOR_GRID)), HORDE_IMPOSTOR_GRID - 1u);

    const float pad = 0.5f / float(HORDE_IMPOSTOR_TILE);
    float2 tile_uv = float2(cx * 0.5f + 0.5f, 0.5f - cy * 0.5f);
    tile_uv = clamp(tile_uv, float2(pad), float2(1.0f - pad));
    float2 atlas_uv = (float2(float(gx), float(gy)) + tile_uv) * (1.0f / float(HORDE_IMPOSTOR_GRID));

    uint hit_age = (frame.tick - u.hit_tick) & 0xFFFu;
    float flash = (u.hit_kind != HORDE_HIT_KIND_NONE && hit_age < 12u)
                ? (1.0f - float(hit_age) * (1.0f / 12.0f)) : 0.0f;
    float tell = (u.state == AI_STATE_TELEGRAPH) ? 1.0f
               : ((u.state == AI_STATE_FUSE) ? 0.85f : 0.0f);

    float4x4 vp = horde_mat4_from_arr(frame.view_proj);
    HordeImpVOut o;
    o.pos    = vp * float4(wp, 1.0f);
    o.wp_yaw = float4(wp, u.yaw);
    o.uv     = atlas_uv;
    o.fx     = half4(half(flash), half(tell), 0.0h, 0.0h);
    o.meta   = (u.arch & 0x7u)
             | ((u.hit_kind & 0x3u) << 3u)
             | ((u.tint_seed & 0x3FFu) << 5u)
             | ((u.status & 0x7Fu) << 15u);
    return o;
}

fragment half4 horde_skin_impostor_fs(
    HordeImpVOut            in           [[stage_in]],
    constant HordeFrameGpu &frame        [[buffer(0)]],
    constant HordeDrawPush &push         [[buffer(1)]],
    texture2d_array<half>   imp_albedo   [[texture(0)]],
    texture2d_array<half>   imp_normal   [[texture(1)]],
    sampler                 linear_clamp [[sampler(0)]]
) {
    (void)push;
    uint arch     = in.meta & 0x7u;
    uint hit_kind = (in.meta >> 3u) & 0x3u;
    uint seed     = (in.meta >> 5u) & 0x3FFu;
    uint status   = (in.meta >> 15u) & 0x7Fu;
    bool is_ally  = horde_is_ally(arch);

    half4 alb = imp_albedo.sample(linear_clamp, in.uv, arch);
    if (alb.a < 0.45h) {
        discard_fragment();
    }
    half4 nrm = imp_normal.sample(linear_clamp, in.uv, arch);
    /* Sample discrete mat_code with nearest filtering so seams never bleed across IDs. */
    constexpr sampler kNearest(filter::nearest, address::clamp_to_edge);
    float mc = float(imp_normal.sample(kNearest, in.uv, arch).a);
    uint mat_id = min(uint(round(mc * 4.0f)), CREATURE_MAT_COUNT - 1u);

    float3 n_local = float3(nrm.xyz) * 2.0f - 1.0f;
    float3 N = horde_safe_normalize(horde_yaw_pitch_mat(in.wp_yaw.w, 0.0f) * n_local,
                                    float3(0.0f, 1.0f, 0.0f));
    float3 wp = in.wp_yaw.xyz;
    float3 cam_pos = float3(frame.cam_x, frame.cam_y, frame.cam_z);
    float3 V = horde_safe_normalize(cam_pos - wp, float3(0.0f, 0.0f, 1.0f));
    float3 L = horde_safe_normalize(float3(frame.sun_x, frame.sun_y, frame.sun_z),
                                    float3(0.0f, 1.0f, 0.0f));

    float3 albedo;
    float spec_pow, spec_str, fog_scale;
    half out_alpha;
    float anim_time = float(frame.tick) * (1.0f / 120.0f);
    float3 col = horde_eval_creature_material(
        mat_id, is_ally, float3(alb.rgb), 0.65f,
        N, V, L, 0.90f, 0.85f,
        0.90f, float(in.fx.y), seed,
        float3(0.0f), 0.0f, anim_time,
        albedo, spec_pow, spec_str, out_alpha, fog_scale);

    if (!is_ally && HORDE_STATUS_KIND(status) == HORDE_STATUS_RIME && HORDE_STATUS_TTL(status) > 0u) {
        float fw = clamp(float(HORDE_STATUS_TTL(status)) * (1.0f / 10.0f), 0.28f, 1.0f);
        float r_fres = pow(1.0f - clamp(dot(N, V), 0.0f, 1.0f), 2.4f);
        col += float3(0.92f, 0.90f, 0.86f) * (r_fres * fw * 0.75f);
    }

    float flash = float(in.fx.x);
    if (flash > 0.001f) {
        float3 fcol = (hit_kind == HORDE_HIT_KIND_CRIT)
                    ? float3(4.2f, 2.5f, 0.55f)
                    : float3(3.2f, 1.85f, 1.05f);
        col = mix(col, fcol, clamp(flash * 0.72f, 0.0f, 0.75f));
    }

    if ((frame.flags & HORDE_FRAME_DEBUG_LOD) != 0u) {
        col = mix(col, float3(0.2f, 0.9f, 1.5f), 0.55f);
    }

    col = horde_apply_fog(col, wp, cam_pos, L, fog_scale);
    col = clamp(col, float3(0.0f), float3(64.0f));
    return half4(half3(col), out_alpha);
}
