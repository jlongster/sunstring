/*
 * bow v3 — P3 Compute-Splat & P6 Resolve/QuadRef Shaders (MSL 3.2)
 *
 * Target: Apple M1 Pro (Apple7), SIMD32, 128 B cache lines.
 *   - NO 64-bit atomics (Turitzin AoS 2xu32: R21|Gh11 + Gl11|B21, SCALE = 64).
 *   - NO simd_broadcast_first (safe 2-round simd_ballot + simd_shuffle peeling).
 *   - NO discard_fragment() in sprite FS (multiply premul output to 0).
 *   - ZERO 3-lane vectors in any GPU buffer struct.
 *   - Exact entry-point names & bindings locked to bow/shaders/vfx_common.h §4.
 */

#include "vfx_common.h"
#include "vfx_fields.h"

/* ============================================================================
 * 1. Constants & Per-Kind A1 Parameter Table
 * ============================================================================ */

constant float kVfxPi     = 3.14159265358979323846f;
constant float kVfxTwoPi  = 6.28318530717958647692f;
constant float kVfxGrav   = 14.5f; /* matches bow_core ballistics (m/s^2) */
constant float kVfxNearKill = 0.60f;
constant float3 kVfxLumaW = float3(0.2126f, 0.7152f, 0.0722f);

enum : uint {
    kKindFlagBounce = 1u << 0,
    kKindFlagQuench = 1u << 1,
    kKindFlagSplash = 1u << 2,
};

struct VfxSplatKindParams {
    float grav;
    float drag;
    float buoy;
    float curl_amp;
    float curl_freq;
    float wind_w;
    float force_w;
    float restitution;
    float radius_m;
    float emit_scale;
    float quad_alpha;
    uint  ramp_row;
    uint  flags;
    float tint_r;
    float tint_g;
    float tint_b;
};

/* Indexed by VFX_SPLAT_* (0..11) from vfx_abi.h */
constant VfxSplatKindParams kVfxSplatKinds[12] = {
    /* 0: EMBER */
    { 0.12f, 1.35f, 2.40f, 3.80f, 0.14f, 0.90f, 1.00f, 0.35f, 0.036f, 2.80f, 0.22f,
      VFX_RAMP_GOLD_EMBER,  kKindFlagBounce | kKindFlagQuench, 1.12f, 0.82f, 0.52f },
    /* 1: POLLEN */
    { 0.01f, 2.60f, 0.28f, 1.15f, 0.09f, 1.00f, 0.65f, 0.10f, 0.026f, 0.95f, 0.18f,
      VFX_RAMP_GOLD_EMBER,  0u,                                1.05f, 1.00f, 0.72f },
    /* 2: DUST */
    { 0.06f, 2.20f, 0.45f, 1.50f, 0.11f, 0.95f, 0.80f, 0.12f, 0.045f, 0.65f, 0.38f,
      VFX_RAMP_GOLD_EMBER,  kKindFlagBounce,                   0.85f, 0.74f, 0.58f },
    /* 3: SPARK */
    { 0.72f, 0.95f, 0.00f, 1.40f, 0.18f, 0.35f, 0.90f, 0.52f, 0.032f, 4.40f, 0.10f,
      VFX_RAMP_PLANCK,      kKindFlagBounce | kKindFlagQuench | kKindFlagSplash, 1.00f, 0.98f, 0.92f },
    /* 4: SOLAR */
    { 0.18f, 1.10f, 3.10f, 4.60f, 0.15f, 0.70f, 1.10f, 0.42f, 0.044f, 5.20f, 0.18f,
      VFX_RAMP_PLANCK,      kKindFlagBounce | kKindFlagQuench | kKindFlagSplash, 1.15f, 0.95f, 0.72f },
    /* 5: VORTEX (abyssal obsidian-crimson-violet) */
    { 0.00f, 1.40f, 0.60f, 5.20f, 0.16f, 0.40f, 1.35f, 0.30f, 0.038f, 3.80f, 0.16f,
      VFX_RAMP_VIOLET_CYAN, kKindFlagBounce,                   1.15f, 0.62f, 0.85f },
    /* 6: WATER (muted twilight-lit silver-slate spray; overridden in vfx_eval_a1_color) */
    { 0.92f, 0.60f, 0.00f, 0.60f, 0.20f, 0.45f, 0.60f, 0.15f, 0.034f, 1.55f, 0.32f,
      VFX_RAMP_PLANCK,      kKindFlagBounce,                   0.95f, 0.92f, 0.88f },
    /* 7: VOID (bruised abyssal violet-crimson) */
    { -0.04f, 1.65f, 0.90f, 4.20f, 0.13f, 0.30f, 1.25f, 0.20f, 0.042f, 2.20f, 0.48f,
      VFX_RAMP_VIOLET_CYAN, 0u,                                0.95f, 0.28f, 0.65f },
    /* 8: ORRERY_PLUME (blood-crimson -> molten-magma -> white-gold) */
    { 0.04f, 1.05f, 1.65f, 4.80f, 0.10f, 0.85f, 1.15f, 0.30f, 0.048f, 3.40f, 0.20f,
      VFX_RAMP_CRIMSON,     kKindFlagBounce | kKindFlagQuench, 1.20f, 0.90f, 0.62f },
    /* 9: CRIMSON */
    { 0.28f, 1.25f, 1.20f, 3.20f, 0.15f, 0.65f, 1.00f, 0.38f, 0.038f, 3.60f, 0.24f,
      VFX_RAMP_CRIMSON,     kKindFlagBounce | kKindFlagQuench, 1.25f, 0.72f, 0.55f },
    /* 10: GOLD */
    { 0.32f, 1.15f, 0.85f, 2.60f, 0.14f, 0.60f, 1.00f, 0.45f, 0.038f, 4.20f, 0.16f,
      VFX_RAMP_GOLD_EMBER,  kKindFlagBounce | kKindFlagQuench, 1.20f, 1.05f, 0.72f },
    /* 11: CYAN (frozen ABI slot -> eclipse scarlet-ember / blood-crimson) */
    { 0.08f, 1.20f, 1.10f, 3.90f, 0.15f, 0.50f, 1.15f, 0.40f, 0.036f, 4.00f, 0.14f,
      VFX_RAMP_CRIMSON,     kKindFlagBounce,                   1.30f, 0.58f, 0.36f },
};

/* ============================================================================
 * 2. Small Shared Helpers (Matrix Inverse, AABB Projection, Color, Shapes)
 * ============================================================================ */

inline uint vfx_effective_a1_cap(constant VfxFrameGpu& frame) {
    uint c = (frame.a1_cap >= 2u) ? frame.a1_cap : VFX_A1_CAP;
    return min(c, VFX_A1_MAX_CAP) & ~1u;
}

inline float vfx_effective_k_px(constant VfxFrameGpu& frame, constant CullUniforms& cull) {
    if (cull.lod_px.x > 0.0f) return cull.lod_px.x;
    float half_tan = max(tan(max(frame.fov_rad, 0.2f) * 0.5f), 0.1f);
    return (float(frame.height) * 0.5f) / half_tan;
}

inline float vfx_a1_size_env(float age_u) {
    float grow = smoothstep(0.0f, 0.08f, age_u);
    float shrink = 1.0f - 0.65f * smoothstep(0.45f, 1.0f, age_u);
    return max(0.20f, grow * shrink);
}

inline float vfx_a1_alpha_env(float age_u, uint seed4, float time) {
    float fade_in  = smoothstep(0.0f, 0.06f, age_u);
    float fade_out = 1.0f - smoothstep(0.62f, 1.0f, age_u);
    float flicker  = 0.84f + 0.16f * sin(time * (9.0f + float(seed4) * 0.9f) + float(seed4) * 1.7f);
    return fade_in * fade_out * flicker;
}

inline float3 vfx_eval_a1_color(uint kind, float age_u, uint seed4, float time,
                                texture2d<half> ramp_tex, sampler lin_clamp) {
    constant VfxSplatKindParams& kp = kVfxSplatKinds[min(kind, 11u)];
    float u = saturate(1.0f - age_u);
    float v = (float(kp.ramp_row) + 0.5f) * (1.0f / float(VFX_RAMP_H));
    float3 rc = (kind == VFX_SPLAT_WATER)
        ? mix(float3(0.16f, 0.17f, 0.20f), float3(1.05f, 0.96f, 0.86f), smoothstep(0.0f, 1.0f, u))
        : float3(ramp_tex.sample(lin_clamp, float2(u, v), level(0.0f)).rgb);
    float3 tint = float3(kp.tint_r, kp.tint_g, kp.tint_b);
    float env = vfx_a1_alpha_env(age_u, seed4, time);
    float hot_boost = 1.0f + 0.65f * (1.0f - smoothstep(0.0f, 0.18f, age_u));
    return max(rc, float3(0.0f)) * tint * (kp.emit_scale * env * hot_boost);
}

/* Well-conditioned 4x4 inverse (used on M = view_proj * prev_inv_view_proj, det ~ 1). */
inline bool vfx_invert_mat4(float4x4 m, thread float4x4& out_inv) {
    float a00 = m[0][0], a01 = m[1][0], a02 = m[2][0], a03 = m[3][0];
    float a10 = m[0][1], a11 = m[1][1], a12 = m[2][1], a13 = m[3][1];
    float a20 = m[0][2], a21 = m[1][2], a22 = m[2][2], a23 = m[3][2];
    float a30 = m[0][3], a31 = m[1][3], a32 = m[2][3], a33 = m[3][3];

    float b00 = a00 * a11 - a01 * a10;
    float b01 = a00 * a12 - a02 * a10;
    float b02 = a00 * a13 - a03 * a10;
    float b03 = a01 * a12 - a02 * a11;
    float b04 = a01 * a13 - a03 * a11;
    float b05 = a02 * a13 - a03 * a12;
    float b06 = a20 * a31 - a21 * a30;
    float b07 = a20 * a32 - a22 * a30;
    float b08 = a20 * a33 - a23 * a30;
    float b09 = a21 * a32 - a22 * a31;
    float b10 = a21 * a33 - a23 * a31;
    float b11 = a22 * a33 - a23 * a32;

    float det = b00 * b11 - b01 * b10 + b02 * b09 + b03 * b08 - b04 * b07 + b05 * b06;
    if (!(fabs(det) > 1e-10f)) return false;
    float id = 1.0f / det;

    out_inv = float4x4(
        float4(( a11 * b11 - a12 * b10 + a13 * b09) * id,
               (-a10 * b11 + a12 * b08 - a13 * b07) * id,
               ( a10 * b10 - a11 * b08 + a13 * b06) * id,
               (-a10 * b09 + a11 * b07 - a12 * b06) * id),
        float4((-a01 * b11 + a02 * b10 - a03 * b09) * id,
               ( a00 * b11 - a02 * b08 + a03 * b07) * id,
               (-a00 * b10 + a01 * b08 - a03 * b06) * id,
               ( a00 * b09 - a01 * b07 + a02 * b06) * id),
        float4(( a31 * b05 - a32 * b04 + a33 * b03) * id,
               (-a30 * b05 + a32 * b02 - a33 * b01) * id,
               ( a30 * b04 - a31 * b02 + a33 * b00) * id,
               (-a30 * b03 + a31 * b01 - a32 * b00) * id),
        float4((-a21 * b05 + a22 * b04 - a23 * b03) * id,
               ( a20 * b05 - a22 * b02 + a23 * b01) * id,
               (-a20 * b04 + a21 * b02 - a23 * b00) * id,
               ( a20 * b03 - a21 * b01 + a22 * b00) * id)
    );
    return true;
}

/* Projects an axis-aligned bounding box [bmin, bmax] to an inclusive 16x16 tile rect. */
inline bool vfx_project_aabb_tiles(float3 bmin, float3 bmax, float4x4 vp,
                                   uint2 dims, uint2 tiles,
                                   thread uint2& out_tmin, thread uint2& out_tmax) {
    bool any_front  = false;
    bool any_behind = false;
    float2 ndc_min  = float2(1e9f);
    float2 ndc_max  = float2(-1e9f);

    for (uint c = 0u; c < 8u; ++c) {
        float3 p = float3((c & 1u) ? bmax.x : bmin.x,
                          (c & 2u) ? bmax.y : bmin.y,
                          (c & 4u) ? bmax.z : bmin.z);
        float4 cp = vp * float4(p, 1.0f);
        if (cp.w > 0.08f) {
            any_front = true;
            float2 ndc = cp.xy * (1.0f / cp.w);
            ndc_min = min(ndc_min, ndc);
            ndc_max = max(ndc_max, ndc);
        } else {
            any_behind = true;
        }
    }
    if (!any_front) return false;
    if (any_behind) {
        out_tmin = uint2(0u);
        out_tmax = tiles - 1u;
        return true;
    }

    float2 uv_min = float2(ndc_min.x * 0.5f + 0.5f, 0.5f - ndc_max.y * 0.5f);
    float2 uv_max = float2(ndc_max.x * 0.5f + 0.5f, 0.5f - ndc_min.y * 0.5f);
    if (uv_max.x < 0.0f || uv_min.x > 1.0f || uv_max.y < 0.0f || uv_min.y > 1.0f) {
        return false;
    }

    float2 pmin = saturate(uv_min) * float2(dims);
    float2 pmax = saturate(uv_max) * float2(dims);
    int2 t0 = int2(floor(pmin)) / int(VFX_TILE_SIZE) - int2(1);
    int2 t1 = int2(floor(pmax)) / int(VFX_TILE_SIZE) + int2(1);
    out_tmin = uint2(clamp(t0, int2(0), int2(tiles) - 1));
    out_tmax = uint2(clamp(t1, int2(0), int2(tiles) - 1));
    return true;
}

/* Orthonormal basis from unit normal (Duff et al. 2017, branchless). */
inline void vfx_make_onb(float3 n, thread float3& t, thread float3& b) {
    float s = (n.z >= 0.0f) ? 1.0f : -1.0f;
    float a = -1.0f / (s + n.z);
    float k = n.x * n.y * a;
    t = float3(1.0f + s * n.x * n.x * a, s * k, -s * n.x);
    b = float3(k, s + n.y * n.y * a, -n.y);
}

inline float3 vfx_sample_unit_sphere(float u0, float u1) {
    float z = 1.0f - 2.0f * u0;
    float r = sqrt(max(0.0f, 1.0f - z * z));
    float phi = kVfxTwoPi * u1;
    return float3(r * cos(phi), r * sin(phi), z);
}

inline float3 vfx_sample_cone(float3 axis, float3 t, float3 b, float half_angle, float u0, float u1) {
    float ca = cos(clamp(half_angle, 0.0f, kVfxPi));
    float cz = mix(1.0f, ca, u0);
    float sz = sqrt(max(0.0f, 1.0f - cz * cz));
    float phi = kVfxTwoPi * u1;
    return t * (sz * cos(phi)) + b * (sz * sin(phi)) + axis * cz;
}

/* SIMD-coalesced counter add (1 atomic per SIMD-group when sum > 0). */
inline void vfx_simd_add_u32(device atomic_uint* dst, uint val, uint lane) {
    uint mask = uint(simd_vote::vote_t(simd_ballot(val != 0u)));
    if (mask == 0u) return;
    uint sum = simd_sum(val);
    if (lane == ctz(mask)) {
        atomic_fetch_add_explicit(dst, sum, memory_order_relaxed);
    }
}

/* ============================================================================
 * 3. Turitzin 2xu32 True-HDR-RGB 3D Depth-Tested Compute-Splat (M1-Safe)
 * ============================================================================ */

inline void vfx_splat_atomic_add(device atomic_uint* splat, uint pix, uint3 s) {
    uint i2 = pix * 2u;
    uint rg = s.x << 11u;
    uint gb = (s.y << 21u) | s.z;
    if (rg != 0u) {
        atomic_fetch_add_explicit(&splat[i2], rg, memory_order_relaxed);
    }
    if (gb != 0u) {
        uint old_y = atomic_fetch_add_explicit(&splat[i2 + 1u], gb, memory_order_relaxed);
        /* s.y <= 2047 guarantees carry <= 1 from G_lo (bits 21..31) into G_hi (bits 0..10). */
        if (((old_y >> 21u) + s.y) >> 11u) {
            atomic_fetch_add_explicit(&splat[i2], 1u, memory_order_relaxed);
        }
    }
}

inline uint3 vfx_decode_turitzin_q(uint x, uint y) {
    return uint3(x >> 11u,
                 ((x & 0x7FFu) << 11u) | (y >> 21u),
                 y & 0x1FFFFFu);
}

/*
 * SIMD-safe 3D depth-tested splat into AoS 2xu32 Turitzin buffer.
 * Callers pass `active` so all lanes in a SIMD-group stay converged through
 * the 2-round simd_ballot peeling loop (zero simd_broadcast_first).
 */
inline void splat3d_rgb(bool active,
                        device atomic_uint* splat,
                        device const uchar* hot_tile,
                        depth2d<float, access::read> depth_tex,
                        texture2d<half, access::read> half_lin_z,
                        float4 cp,
                        float3 rgb_hdr,
                        float d_px,
                        uint id,
                        constant VfxFrameGpu& frame,
                        uint lane) {
    uint2 dims = uint2(frame.width, frame.height);
    uint  pix  = 0u;
    uint3 q    = uint3(0u);
    bool  pending = false;

    /* NaN-safe clip-space guard BEFORE divide (all comparisons return false on NaN). */
    if (active && dims.x > 0u && dims.y > 0u &&
        (cp.w >= kVfxNearKill && cp.w <= kVfxFarZ) &&
        (cp.z >= 0.0f && cp.z <= cp.w) &&
        (fabs(cp.x) < cp.w && fabs(cp.y) < cp.w) &&
        (d_px > 0.0f) &&
        all(isfinite(rgb_hdr))) {

        float inv_w = 1.0f / cp.w;
        float2 uv = float2(cp.x * inv_w * 0.5f + 0.5f, 0.5f - cp.y * inv_w * 0.5f);
        int2 ip = int2(floor(uv * float2(dims)));

        if (uint(ip.x) < dims.x && uint(ip.y) < dims.y) {
            bool depth_ok;
            if ((frame.flags & VFX_FRAME_HALF_Z_SPLAT) != 0u && frame.half_w > 0u && frame.half_h > 0u) {
                uint2 hp = min(uint2(ip) >> 1u, uint2(frame.half_w - 1u, frame.half_h - 1u));
                depth_ok = (cp.w < float(half_lin_z.read(hp).x));
            } else {
                /* z_win in [0.04, 1.0] vs Min-resolved _depthTex: occludes world AND bow (z < 0.04). */
                float z_win = vfx_world_ndc_to_vp_z(cp.z * inv_w);
                depth_ok = (z_win < depth_tex.read(uint2(ip)));
            }

            if (depth_ok) {
                float cov = min(d_px * d_px, 1.0f) * smoothstep(kVfxNearKill, 2.0f, cp.w);
                /* Stable particle-ID hash prevents 120 Hz stochastic shimmer. */
                float h = float(vfx_pcg_hash(id) & 0xFFFFu) * (1.0f / 65536.0f);
                bool survive = true;
                if (cov < 0.02f) {
                    if (h >= cov * 50.0f) survive = false;
                    else cov = 0.02f;
                }

                if (survive) {
                    float3 qf = max(rgb_hdr, float3(0.0f)) * (cov * VFX_SPLAT_SCALE) + h;
                    q = min(uint3(clamp(qf, 0.0f, float(VFX_SPLAT_LANE_MAX_Q))),
                            uint3(VFX_SPLAT_LANE_MAX_Q));
                    if ((q.x | q.y | q.z) != 0u) {
                        pix = uint(ip.y) * dims.x + uint(ip.x);
                        uint tile = (uint(ip.y) >> 4u) * frame.tiles_x + (uint(ip.x) >> 4u);
                        bool under_cap = true;
                        if (hot_tile[tile] != 0u) {
                            uint cx = atomic_load_explicit(&splat[pix * 2u],      memory_order_relaxed);
                            uint cy = atomic_load_explicit(&splat[pix * 2u + 1u], memory_order_relaxed);
                            if ((cx >> 11u) >= VFX_SPLAT_CAP_RB_Q ||
                                (cx & 0x7FFu) >= VFX_SPLAT_CAP_GHI_Q ||
                                (cy & 0x1FFFFFu) >= VFX_SPLAT_CAP_RB_Q) {
                                under_cap = false;
                            }
                        }
                        pending = under_cap;
                    }
                }
            }
        }
    }

    /* Safe 2-round simd_ballot peeling: leader_lane is guaranteed active & pending. */
    for (uint it = 0u; it < 2u; ++it) {
        uint pmask = uint(simd_vote::vote_t(simd_ballot(pending)));
        if (pmask == 0u) return;
        uint leader_lane = ctz(pmask);
        uint leader_pix  = simd_shuffle(pix, ushort(leader_lane));
        bool match = pending && (pix == leader_pix);
        uint3 s = min(uint3(simd_sum(match ? q.x : 0u),
                            simd_sum(match ? q.y : 0u),
                            simd_sum(match ? q.z : 0u)),
                      uint3(VFX_SPLAT_LANE_MAX_Q));
        if (lane == leader_lane) {
            vfx_splat_atomic_add(splat, leader_pix, s);
        }
        if (match) pending = false;
    }

    if (pending) {
        vfx_splat_atomic_add(splat, pix, q);
    }
}

/* ============================================================================
 * 4. P3 Kernel 1: vfx_depth_down_540p
 * ============================================================================ */

kernel void vfx_depth_down_540p(
    constant VfxFrameGpu&            frame       [[buffer(VFX_B_FRAME)]],
    depth2d<float, access::read>     depth_tex   [[texture(VFX_T_DEPTH)]],
    texture2d<half, access::write>   half_lin_z  [[texture(VFX_T_HALF_LIN_Z)]],
    texture2d<float, access::write>  half_ssdc_z [[texture(VFX_T_HALF_SSDC_Z)]],
    uint2                            gid         [[thread_position_in_grid]]
) {
    if (gid.x >= frame.half_w || gid.y >= frame.half_h) return;
    if (frame.width == 0u || frame.height == 0u) return;

    uint2 max_p = uint2(frame.width - 1u, frame.height - 1u);
    uint2 base  = gid * 2u;

    float z_min = kVfxFarZ;
    float z_max = 0.0f;
    bool  valid = false;

    const uint2 kOff[4] = { uint2(0u, 0u), uint2(1u, 0u), uint2(0u, 1u), uint2(1u, 1u) };
    for (uint i = 0u; i < 4u; ++i) {
        float zb = depth_tex.read(min(base + kOff[i], max_p));
        if (vfx_is_viewmodel_z(zb)) continue; /* skip bow viewmodel z < 0.04 */
        float zl = vfx_vp_z_to_lin(zb);
        z_min = min(z_min, zl);
        z_max = max(z_max, zl);
        valid = true;
    }

    if (!valid) {
        z_min = kVfxFarZ;
        z_max = kVfxFarZ;
    }

    /* Checkerboard min/max preserves both foreground & background edges for bilateral upsample. */
    float z_chk = (((gid.x ^ gid.y) & 1u) == 0u) ? z_min : z_max;
    half_lin_z.write(half4(half(z_chk), 0.0h, 0.0h, 0.0h), gid);
    /* 2x2 max linear depth erodes 1-px depth-writing grass blades for SSDC. */
    half_ssdc_z.write(float4(z_max, 0.0f, 0.0f, 0.0f), gid);
}

/* ============================================================================
 * 5. P3 Kernel 2: vfx_hot_tile_seed
 * ============================================================================ */

inline bool vfx_sample_hot_dilated(device const uchar* hot_prev, int2 center, int rad, int2 tiles) {
    for (int dy = -rad; dy <= rad; ++dy) {
        int y = center.y + dy;
        if (y < 0 || y >= tiles.y) continue;
        int row = y * tiles.x;
        for (int dx = -rad; dx <= rad; ++dx) {
            int x = center.x + dx;
            if (x < 0 || x >= tiles.x) continue;
            if (hot_prev[uint(row + x)] != 0u) return true;
        }
    }
    return false;
}

kernel void vfx_hot_tile_seed(
    constant VfxFrameGpu&   frame    [[buffer(VFX_B_FRAME)]],
    device const VfxBatch*  batch    [[buffer(VFX_B_BATCH)]],
    device const uchar*     hot_prev [[buffer(VFX_B_HOT_PREV)]],
    device uchar*           hot_curr [[buffer(VFX_B_HOT_CURR)]],
    device uchar*           hot_next [[buffer(VFX_B_HOT_NEXT)]],
    uint2                   gid      [[thread_position_in_grid]]
) {
    if (gid.x >= frame.tiles_x || gid.y >= frame.tiles_y) return;

    uint2 tiles = uint2(frame.tiles_x, frame.tiles_y);
    uint2 dims  = uint2(max(frame.width, 1u), max(frame.height, 1u));
    uint  idx   = gid.y * tiles.x + gid.x;

    /* Always clear _hotNext for P6 resolve_splat_fs (race-free 1:1 owner). */
    hot_next[idx] = 0u;

    float4x4 vp = vfx_mat4_from_arr(frame.view_proj);
    bool is_hot = false;

    /* 1) Race-free pull reprojection of _hotPrev via inverse(view_proj * prev_inv_view_proj). */
    if ((frame.flags & VFX_FRAME_HAS_PREV_VP) != 0u &&
        (frame.flags & VFX_FRAME_RESET) == 0u) {
        int rad = (fabs(frame.yaw_delta) > 0.04f) ? 2 : 1; /* 5x5 on fast yaw flicks, else 3x3 */
        float4x4 prev_inv_vp = vfx_mat4_from_arr(frame.prev_inv_view_proj);
        float4x4 reproj = vp * prev_inv_vp;
        float4x4 inv_reproj;

        if (vfx_invert_mat4(reproj, inv_reproj)) {
            float2 uv = (float2(gid) * float(VFX_TILE_SIZE) + float(VFX_TILE_SIZE) * 0.5f) / float2(dims);
            float2 ndc_xy = float2(uv.x * 2.0f - 1.0f, 1.0f - uv.y * 2.0f);
            /* Test near-mid (16 m) and Orrery-range (85 m) planes to cover translation parallax. */
            const float kZLin[2] = { 16.0f, 85.0f };
            for (uint k = 0u; k < 2u && !is_hot; ++k) {
                float zn = (kVfxFarZ * (1.0f - kVfxNearZ / kZLin[k])) / (kVfxFarZ - kVfxNearZ);
                float4 pp = inv_reproj * float4(ndc_xy, zn, 1.0f);
                if (pp.w > 1e-4f) {
                    float2 pndc = pp.xy * (1.0f / pp.w);
                    float2 puv  = float2(pndc.x * 0.5f + 0.5f, 0.5f - pndc.y * 0.5f);
                    if (puv.x >= -0.05f && puv.x <= 1.05f && puv.y >= -0.05f && puv.y <= 1.05f) {
                        int2 pt = int2(floor(puv * float2(dims))) / int(VFX_TILE_SIZE);
                        if (vfx_sample_hot_dilated(hot_prev, pt, rad, int2(tiles))) {
                            is_hot = true;
                        }
                    }
                }
            }
        } else {
            is_hot = vfx_sample_hot_dilated(hot_prev, int2(gid), rad, int2(tiles));
        }
    }

    /* 2) Stamp 1 on projected AABB of the Helion Orrery core + inner plasma. */
    if (!is_hot) {
        VfxOrreryState orr = batch->orrery;
        float3 oc = float3(orr.cx, orr.cy, orr.cz);
        if (orr.core_scale <= 0.0f && length_squared(oc) < 1e-4f) {
            oc = float3(frame.orrery_cx, frame.orrery_cy, frame.orrery_cz);
        }
        float orad = VFX_ORRERY_R_RING * (1.15f + 0.5f * saturate(orr.flash_env));
        uint2 tmin, tmax;
        if (vfx_project_aabb_tiles(oc - orad, oc + orad, vp, dims, tiles, tmin, tmax)) {
            if (gid.x >= tmin.x && gid.x <= tmax.x && gid.y >= tmin.y && gid.y <= tmax.y) {
                is_hot = true;
            }
        }
    }

    /* 3) Stamp 1 on projected AABBs of current-frame VfxEmitterCmd bursts (eliminates frame-0 lag). */
    if (!is_hot) {
        uint cmd_count = min(batch->header.cmd_count, VFX_MAX_CMDS);
        for (uint i = 0u; i < cmd_count; ++i) {
            VfxEmitterCmd cmd = batch->cmds[i];
            if (cmd.count < 32u) continue;
            float3 p0 = float3(cmd.p0x, cmd.p0y, cmd.p0z);
            float3 p1 = float3(cmd.p1x, cmd.p1y, cmd.p1z);
            float  r  = max(cmd.radius, 0.75f) + 0.5f;
            float3 bmin = min(p0, p1) - r;
            float3 bmax = max(p0, p1) + r;
            uint2 tmin, tmax;
            if (vfx_project_aabb_tiles(bmin, bmax, vp, dims, tiles, tmin, tmax)) {
                if (gid.x >= tmin.x && gid.x <= tmax.x && gid.y >= tmin.y && gid.y <= tmax.y) {
                    is_hot = true;
                    break;
                }
            }
        }
    }

    hot_curr[idx] = is_hot ? 1u : 0u;
}

/* ============================================================================
 * 6. P3 Kernel 3: vfx_splat_orrery_a0 (1.0-1.5M Stateless 0 B Particles)
 * ============================================================================ */

kernel void vfx_splat_orrery_a0(
    constant VfxFrameGpu&          frame      [[buffer(VFX_B_FRAME)]],
    device const VfxBatch*         batch      [[buffer(VFX_B_BATCH)]],
    constant CullUniforms&         cull       [[buffer(VFX_B_CULL)]],
    device atomic_uint*            splat      [[buffer(VFX_B_SPLAT)]],
    device const uchar*            hot_curr   [[buffer(VFX_B_HOT_CURR)]],
    depth2d<float, access::read>   depth_tex  [[texture(VFX_T_DEPTH)]],
    texture2d<half, access::read>  half_lin_z [[texture(VFX_T_HALF_LIN_Z)]],
    uint                           gid        [[thread_position_in_grid]],
    uint                           lane       [[thread_index_in_simdgroup]]
) {
    uint total = frame.a0_count;
    bool active = (gid < total);
    if (!simd_any(active)) return;

    VfxOrreryState orr = batch->orrery;
    float3 C = float3(orr.cx, orr.cy, orr.cz);
    if (orr.core_scale <= 0.0f && length_squared(C) < 1e-4f) {
        C = float3(frame.orrery_cx, frame.orrery_cy, frame.orrery_cz);
    }
    if (length_squared(C) < 1e-4f) {
        C = float3(VFX_ORRERY_CX, VFX_ORRERY_CY, VFX_ORRERY_CZ);
    }

    float3 cam_pos = float3(frame.cam_x, frame.cam_y, frame.cam_z);
    float4x4 vp    = vfx_mat4_from_arr(frame.view_proj);
    float k_px     = vfx_effective_k_px(frame, cull);
    float t        = frame.time;

    /* 4-phase hit choreography (SYNTHESIS.md §7). Guard zero-init idle state. */
    float ha = orr.hit_age;
    bool  hit_active = (ha > 0.0f && ha < 4.5f) ||
                       (orr.flash_env > 0.001f) ||
                       (orr.shock_str > 0.001f) ||
                       (fabs(orr.recoil_m) > 0.001f);
    float inhale = 0.0f;
    float det    = 0.0f;
    float spring = 0.0f;
    if (hit_active && ha >= 0.0f && ha < 4.5f) {
        if (ha < 0.09f) {
            inhale = smoothstep(0.0f, 0.09f, ha);
        } else {
            float tau = ha - 0.09f;
            det    = exp(-tau * 10.5f);
            spring = exp(-1.1f * tau) * cos(5.2f * tau) * 0.14f;
        }
    }
    uint  tier       = vfx_orrery_tier(orr.tier_seed);
    float tier_f     = float(min(tier, 3u)) * (1.0f / 3.0f);
    float core_s     = (orr.core_scale > 0.05f) ? clamp(orr.core_scale, 0.50f, 1.80f) : 1.0f;
    float spin_m     = (orr.spin_mult > 0.01f)  ? clamp(orr.spin_mult,  0.25f, 6.00f) : 1.0f;
    float flash      = max(saturate(orr.flash_env), det);
    float rad_scale  = clamp(mix(1.0f, core_s, 0.45f) * (1.0f - 0.36f * inhale + 0.48f * det + spring)
                             + 0.04f * orr.recoil_m, 0.48f, 1.95f);
    float t_eff      = t + orr.theta0 * 0.35f + 0.65f * det * spin_m;
    float norm_a0    = 1000000.0f / float(max(total, 1u));
    float3 flash_col = (tier >= 3u) ? float3(24.0f, 8.2f, 3.2f) : float3(18.0f, 6.2f, 1.2f);

    /* Partition: ~66% Keplerian disk, ~28% 18 Hopf fibers, ~6% (64K @ >=1M) knoll dust. */
    uint n_dust = (total >= 1000000u) ? VFX_A0_KNOLL_DUST_COUNT : ((total * 6u) / 100u);
    uint rem    = total - n_dust;
    uint n_disk = (rem * 70u) / 100u;
    uint n_hopf = rem - n_disk;

    float3 wp      = C;
    float3 rgb_hdr = float3(0.0f);
    float  r_world = 0.03f;

    if (active) {
        uint3 h3 = vfx_pcg3d(uint3(gid, 0xA0B1C2D3u, vfx_orrery_seed(orr.tier_seed) & 0xFFu));
        float u0 = vfx_u01(h3.x);
        float u1 = vfx_u01(h3.y);
        float u2 = vfx_u01(h3.z);

        if (gid < n_disk) {
            /* ---- L2a: Keplerian accretion disk r in [2.1, 11.5] m (3 spiral arms) ---- */
            uint per_arm = max(n_disk / 3u, 1u);
            uint arm     = min(gid / per_arm, 2u);
            uint ai      = gid - arm * per_arm;
            float s_arm  = (float(ai) + u0) / float(per_arm);

            /* Bias density toward the luminous inner edge while keeping SIMD lanes coherent. */
            float ur = pow(s_arm, 1.55f);
            float r0 = mix(2.1f, 11.5f, ur);
            float omega = 3.8f * pow(r0, -1.5f);

            /* Logarithmic spiral filament + subtle sub-filament braiding. */
            float gauss = (u1 + u2 - 1.0f); /* triangular [-1, 1] */
            float arm_spread = mix(0.28f, 0.92f, ur) * (1.0f + 0.55f * det);
            float phi = float(arm) * (kVfxTwoPi / 3.0f)
                      + 2.55f * log(r0 * (1.0f / 2.1f))
                      + gauss * arm_spread
                      + omega * t_eff;

            float r = r0 * rad_scale;
            float thick = (0.07f + 0.44f * ur) * (1.0f - 0.45f * inhale + 0.95f * det);
            float warp_y = 0.22f * ur * sin(2.0f * phi - t * 0.7f);
            float y_loc  = (u0 * 2.0f - 1.0f) * thick * (0.5f + 0.5f * fabs(gauss)) + warp_y;

            float cp_a = cos(phi), sp_a = sin(phi);
            float3 p_loc = float3(r * cp_a, y_loc, r * sp_a);
            float3 v_loc = float3(-sp_a, 0.0f, cp_a);

            /* Tilt disk (~26 deg X, ~9 deg Z) for dramatic 3/4 silhouette from spawn. */
            float tilt_x = 0.45f + 0.06f * sin(t * 0.19f);
            float tilt_z = 0.16f + 0.05f * cos(t * 0.13f);
            float cx = cos(tilt_x), sx = sin(tilt_x);
            float cz = cos(tilt_z), sz = sin(tilt_z);

            float3 p1 = float3(p_loc.x, p_loc.y * cx - p_loc.z * sx, p_loc.y * sx + p_loc.z * cx);
            float3 v1 = float3(v_loc.x, v_loc.y * cx - v_loc.z * sx, v_loc.y * sx + v_loc.z * cx);
            float3 p_w = float3(p1.x * cz - p1.y * sz, p1.x * sz + p1.y * cz, p1.z);
            float3 v_w = float3(v1.x * cz - v1.y * sz, v1.x * sz + v1.y * cz, v1.z);

            /* Shockwave ripple kick as R_sw crosses the disk. */
            float sw_boost = 0.0f;
            if (orr.shock_str > 0.001f) {
                float d_sw = length(p_w) - orr.shock_r;
                float sw = exp(-d_sw * d_sw * 0.40f) * orr.shock_str;
                p_w += normalize(p_w + float3(1e-5f)) * (sw * 1.35f);
                sw_boost = sw;
            }

            wp = C + p_w;

            /* Relativistic Doppler beaming: 1 + 0.45 * dot(v_hat, to_cam). */
            float3 to_cam = normalize(cam_pos - wp);
            float  vdot   = dot(normalize(v_w), to_cam);
            float  doppler = clamp(1.0f + 0.45f * vdot, 0.45f, 1.60f);

            /* Deep blood-crimson -> molten-orange -> antique solar-gold -> white-hot photon ring. */
            const float3 kOuter  = float3(1.45f, 0.055f, 0.018f);
            const float3 kOrange = float3(2.95f, 0.42f,  0.045f);
            const float3 kGold   = float3(4.10f, 1.95f,  0.38f);
            const float3 kPhoton = float3(8.20f, 5.40f,  2.65f);

            float3 base_col = mix(kGold, kOrange, smoothstep(0.06f, 0.38f, ur));
            base_col = mix(base_col, kOuter, smoothstep(0.42f, 0.95f, ur));
            base_col = mix(kPhoton, base_col, smoothstep(0.0f, 0.09f, ur));
            /* Subtle Doppler color shift (hotter white-gold approaching, deeper crimson receding). */
            base_col *= mix(float3(1.12f, 0.68f, 0.48f), float3(1.10f, 1.12f, 1.08f),
                            saturate(vdot * 0.5f + 0.5f));
            /* Tier 3 intensifies into blazing eclipse-crimson. */
            base_col = mix(base_col, float3(5.2f, 0.65f, 0.18f), tier_f * 0.34f);

            float ridge = exp(-gauss * gauss * 2.8f) * (0.65f + 0.35f * sin(phi * 4.0f - r0 * 1.9f + t * 1.8f));
            float outer_fade = 1.0f - smoothstep(0.84f, 1.0f, ur);
            float pulse = 0.92f + 0.08f * sin(t * (kVfxTwoPi * 0.42f));
            float energy = (0.20f + 0.32f * ridge) * doppler * outer_fade * pulse
                         * (1.0f + 0.35f * inhale + 0.9f * sw_boost) * norm_a0;

            rgb_hdr = mix(base_col, flash_col, flash * 0.30f) * energy;
            r_world = mix(0.032f, 0.056f, ur);

        } else if (gid < n_disk + n_hopf) {
            /* ---- L2b: 18 contiguous luminous Hopf-fibration S^3 -> R^3 braided fibers ---- */
            uint li = gid - n_disk;
            uint per_fiber = max(n_hopf / 18u, 1u);
            uint fid = min(li / per_fiber, 17u);
            uint fi  = li - fid * per_fiber;
            float s  = (float(fi) + u0) / float(per_fiber);

            uint  ring_id = fid / 6u; /* 0, 1, 2 -> 3 nested Clifford tori */
            uint  in_ring = fid - ring_id * 6u;
            const float kEta[3] = { 0.40f, 0.70f, 0.98f };
            float eta = kEta[ring_id] + 0.06f * sin(t * 0.37f + float(ring_id) * 1.9f);
            float phi_b = float(in_ring) * (kVfxTwoPi / 6.0f)
                        + float(ring_id) * 0.52f
                        + t_eff * (0.18f - 0.05f * float(ring_id));

            float xi1 = s * kVfxTwoPi + t_eff * 0.42f;
            float xi2 = xi1 + phi_b; /* linked (1,1) Villarceau circle on S^3 */

            float ce = cos(eta), se = sin(eta);
            float4 q = float4(ce * cos(xi1), ce * sin(xi1), se * cos(xi2), se * sin(xi2));

            /* Gentle SO(4) isoclinic tumble so the braided tori rotate smoothly in 4D. */
            float a4 = t * 0.21f + orr.theta1 * 0.20f;
            float ca4 = cos(a4), sa4 = sin(a4);
            float4 qr = float4(q.x * ca4 - q.w * sa4,
                               q.y * ca4 - q.z * sa4,
                               q.y * sa4 + q.z * ca4,
                               q.x * sa4 + q.w * ca4);

            /* Stereographic projection S^3 -> R^3 with smooth pole compression into [0.8, 7.5] m. */
            float denom = max(1.0f - qr.w, 0.22f);
            float3 p_loc = (qr.xyz / denom) * 2.35f;
            float  plen  = length(p_loc);
            float  p_cap = 7.5f * (plen / (plen + 3.2f)) * 1.38f;
            p_loc = (plen > 1e-4f) ? (p_loc * (clamp(p_cap, 1.75f, 7.6f) / plen)) : float3(0.0f, 2.0f, 0.0f);

            /* 3-strand helical micro-braid around each fiber. */
            uint  strand = fi % 3u;
            float ba = s * kVfxTwoPi * 14.0f + float(strand) * (kVfxTwoPi / 3.0f) - t * 3.2f;
            float br = (0.045f + 0.065f * u1) * (1.0f - 0.5f * inhale + 1.4f * det);
            p_loc += float3(cos(ba), sin(ba), cos(ba * 0.5f + float(fid))) * br;

            /* Subtle inhale pinch / detonation bloom. */
            p_loc *= mix(1.0f, rad_scale, 0.85f);

            float sw_boost = 0.0f;
            if (orr.shock_str > 0.001f) {
                float d_sw = length(p_loc) - orr.shock_r;
                float sw = exp(-d_sw * d_sw * 0.45f) * orr.shock_str;
                p_loc += normalize(p_loc + float3(1e-5f)) * (sw * 1.6f);
                sw_boost = sw;
            }

            wp = C + p_loc;

            /* Bruised abyssal-violet-crimson -> deep blood-crimson -> smoked molten-gold. */
            const float3 kAbyss   = float3(0.85f, 0.08f, 0.32f);
            const float3 kCrimson = float3(2.60f, 0.14f, 0.04f);
            const float3 kMolten  = float3(3.20f, 1.05f, 0.14f);
            float grad  = 0.5f + 0.5f * sin(xi1 * 2.0f - t * 2.1f + float(fid) * 0.7f);
            float node  = pow(0.5f + 0.5f * sin(s * kVfxTwoPi * 3.0f - t * 4.5f + float(fid) * 1.3f), 6.0f);
            float3 col  = mix(kAbyss, kCrimson, smoothstep(0.0f, 0.55f, grad));
            col = mix(col, kMolten, smoothstep(0.48f, 1.0f, grad)) + float3(3.6f, 1.35f, 0.28f) * node;
            col = mix(col, flash_col, flash * 0.22f);

            float energy = (0.095f + 0.08f * u2 + 0.18f * node)
                         * (1.0f + 0.40f * inhale + 0.85f * sw_boost + 0.25f * tier_f) * norm_a0;
            rgb_hdr = col * energy;
            r_world = 0.030f + 0.014f * node;

        } else {
            /* ---- L7: 64K rising knoll-to-Orrery levitating dust motes ---- */
            uint li = gid - (n_disk + n_hopf);
            bool from_lintel = ((li & 3u) == 0u);
            float y0 = from_lintel ? VFX_ARCH_CROWN_Y : 5.2f;
            float r0 = from_lintel ? mix(0.5f, 5.8f, sqrt(u1)) : mix(1.6f, 11.5f, sqrt(u1));

            float spd = mix(0.055f, 0.145f, u2) * (1.0f + 0.8f * inhale);
            float s   = fract(u0 + t * spd);
            float sy  = s * s * (1.55f - 0.55f * s); /* accelerates upward into gravity well */

            float r_end = 1.75f + 1.35f * u1;
            float r = mix(r0, r_end, pow(s, 1.30f)) * (1.0f - 0.28f * inhale + 0.35f * det);
            float ang = u2 * kVfxTwoPi * 7.0f + s * (3.2f + 2.4f * u1) + t * 0.22f;

            float y = mix(y0, C.y - 0.8f, sy);
            float3 p_w = float3(VFX_ARCH_CX + r * cos(ang), y, VFX_ARCH_CZ + r * sin(ang));

            float sw_boost = 0.0f;
            if (orr.shock_str > 0.001f) {
                float3 rel = p_w - C;
                float  d_sw = length(rel) - orr.shock_r;
                float  sw = exp(-d_sw * d_sw * 0.35f) * orr.shock_str;
                p_w += normalize(rel + float3(1e-5f)) * (sw * 2.2f);
                sw_boost = sw;
            }

            wp = p_w;

            float fade = smoothstep(0.0f, 0.12f, s) * (1.0f - smoothstep(0.84f, 1.0f, s));
            float glint = 0.65f + 0.35f * sin(t * 5.0f + float(li & 255u) * 0.41f);
            float3 col = mix(float3(2.25f, 1.18f, 0.30f), float3(2.85f, 0.18f, 0.05f), smoothstep(0.32f, 0.90f, s));
            rgb_hdr = col * (fade * glint * (0.48f + 0.9f * sw_boost + 0.45f * flash) * norm_a0);
            r_world = mix(0.042f, 0.068f, u2);
        }
    }

    float4 cp = active ? (vp * float4(wp, 1.0f)) : float4(0.0f);
    float d_px = (active && cp.w > 0.12f) ? ((2.0f * r_world * k_px) / cp.w) : 0.0f;

    splat3d_rgb(active, splat, hot_curr, depth_tex, half_lin_z,
                cp, rgb_hdr, d_px, gid ^ 0x51F15EEDu, frame, lane);
}

/* ============================================================================
 * 7. P3 Kernel 4: vfx_sim_splat_a1 (1M-2M Splat16 2-Sub-Ring + QuadRef Handoff)
 * ============================================================================ */

kernel void vfx_sim_splat_a1(
    constant VfxFrameGpu&          frame      [[buffer(VFX_B_FRAME)]],
    device const VfxBatch*         batch      [[buffer(VFX_B_BATCH)]],
    constant VfxEffectDesc*        effects    [[buffer(VFX_B_EFFECTS)]],
    device PoolCtrl*               ctrls      [[buffer(VFX_B_CTRLS)]],
    constant CullUniforms&         cull       [[buffer(VFX_B_CULL)]],
    device GpuEvent*               events     [[buffer(VFX_B_EVENTS)]],
    device VfxEventQuota*          evt_quotas [[buffer(VFX_B_EVT_QUOTAS)]],
    device Splat16*                a1         [[buffer(VFX_B_A1)]],
    device atomic_uint*            splat      [[buffer(VFX_B_SPLAT)]],
    device const uchar*            hot_curr   [[buffer(VFX_B_HOT_CURR)]],
    device QuadRef*                quad_refs  [[buffer(VFX_B_QUAD_REFS)]],
    device BucketCounters*         quad_cnts  [[buffer(VFX_B_QUAD_CNTS)]],
    device atomic_uint*            ripple_imp [[buffer(VFX_B_AUX)]],
    texture2d<float>               height_tex [[texture(VFX_T_HEIGHT)]],
    texture3d<half>                curl_tex   [[texture(VFX_T_CURL3D)]],
    depth2d<float, access::read>   depth_tex  [[texture(VFX_T_DEPTH)]],
    texture2d<half, access::read>  half_lin_z [[texture(VFX_T_HALF_LIN_Z)]],
    texture2d<half>                ramp_tex   [[texture(VFX_T_RAMP)]],
    sampler                        lin_clamp  [[sampler(VFX_S_LINEAR_CLAMP)]],
    sampler                        lin_repeat [[sampler(VFX_S_LINEAR_REPEAT)]],
    uint                           gid        [[thread_position_in_grid]],
    uint                           tid        [[thread_index_in_threadgroup]],
    uint                           tg_size    [[threads_per_threadgroup]],
    uint                           lane       [[thread_index_in_simdgroup]]
) {
    (void)effects;

    /* Cache VfxForceField[64] (3 KiB) in threadgroup SRAM before any divergence. */
    threadgroup VfxForceField tg_forces[VFX_MAX_FORCES];
    VfxHeader hdr = batch->header;
    uint force_count = min(hdr.force_count, VFX_MAX_FORCES);
    for (uint i = tid; i < force_count; i += tg_size) {
        tg_forces[i] = batch->forces[i];
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    uint a1_cap   = vfx_effective_a1_cap(frame);
    uint half_cap = a1_cap >> 1u;
    bool in_range = (gid < a1_cap);
    bool is_reset = ((frame.flags & VFX_FRAME_RESET) != 0u) || ((hdr.flags & VFX_HDR_RESET) != 0u);
    float dt      = ((hdr.flags & VFX_HDR_PAUSED) != 0u) ? 0.0f : clamp(hdr.sim_dt, 0.0f, 0.05f);

    bool   alive       = false;
    bool   want_splash = false;
    float3 splash_pos  = float3(0.0f);
    float3 splash_vel  = float3(0.0f);
    float  splash_thit = 0.0f;

    float3 pos   = float3(0.0f);
    float  age_u = 0.0f;
    uint   kind  = 0u;
    uint   seed4 = 0u;

    if (in_range) {
        Splat16 sp = a1[gid];
        uint meta   = sp.data.w;
        uint life_q = (meta >> 16u) & 0xFFu;

        if (life_q != 0u) {
            uint birth_tick = meta & 0xFFFFu;
            uint age_ticks  = (frame.tick - birth_tick) & 0xFFFFu;
            uint max_ticks  = life_q * VFX_SPLAT_LIFE_STEP_TICKS;

            if (is_reset || age_ticks >= max_ticks) {
                a1[gid].data.w = 0u;
            } else {
                alive = true;
                age_u = float(age_ticks) / float(max(max_ticks, 1u));
                kind  = min((meta >> 24u) & 0x0Fu, 11u);
                seed4 = (meta >> 28u) & 0x0Fu;

                pos = vfx_unpack_splat16_pos(sp.data.xy);
                float3 vel = vfx_unpack_splat16_vel(sp.data.z);

                if (dt > 0.0f) {
                    constant VfxSplatKindParams& kp = kVfxSplatKinds[kind];
                    float3 acc = float3(0.0f, -kVfxGrav * kp.grav + kp.buoy, 0.0f);

                    /* 1-tap 64^3 curl_3d */
                    if (kp.curl_amp > 0.0f) {
                        float4 c = vfx_sample_curl(pos, kp.curl_freq, hdr.sim_time, curl_tex, lin_repeat);
                        acc += c.xyz * kp.curl_amp;
                    }

                    /* Threadgroup-cached VfxForceField[] */
                    if (force_count > 0u && kp.force_w > 0.0f) {
                        acc += vfx_eval_forces_tg(pos, vel, VFX_POOL_MASK_A1, tg_forces, force_count) * kp.force_w;
                    }

                    /* Unified wind (global wind + gust + uphill look-ahead) */
                    float3 wind = float3(0.0f);
                    if (kp.wind_w > 0.0f) {
                        wind = vfx_eval_wind(pos, float3(hdr.wind_x, hdr.wind_y, hdr.wind_z),
                                             hdr.wind_gust, hdr.sim_time, height_tex, lin_clamp);
                    }

                    vel += acc * dt;
                    float damp = exp(-kp.drag * dt);
                    float3 target_v = wind * kp.wind_w;
                    vel = target_v + (vel - target_v) * damp;

                    float prev_y = pos.y;
                    pos += vel * dt;

                    /* Bounds & NaN guard before collision / repack. */
                    if (!all(isfinite(pos)) || !all(isfinite(vel)) ||
                        fabs(pos.x) > 510.0f || fabs(pos.z) > 510.0f ||
                        pos.y < -62.0f || pos.y > 190.0f) {
                        alive = false;
                        a1[gid].data.w = 0u;
                    } else {
                        /* Altitude-gated heightfield bounce (SYNTHESIS.md §6). */
                        float r_xz2 = pos.x * pos.x + pos.z * pos.z;
                        bool low_enough = (pos.y < 66.0f) && !(pos.y > 16.5f && r_xz2 < (68.0f * 68.0f));
                        if (low_enough) {
                            /* Pond water crossing (quench hot embers/sparks + ripple impulse). */
                            float wy = frame.water_y;
                            if ((kp.flags & kKindFlagQuench) != 0u && prev_y > wy && pos.y <= wy) {
                                float th = vfx_sample_height(pos.xz, height_tex, lin_clamp);
                                float t_hit = 0.0f;
                                if (vfx_collide_water(prev_y, pos, wy, th, 0.06f, ripple_imp, t_hit)) {
                                    if ((kp.flags & kKindFlagSplash) != 0u && seed4 == 0u) {
                                        want_splash = true;
                                        splash_pos  = float3(pos.x, wy + 0.02f, pos.z);
                                        splash_vel  = vel;
                                        splash_thit = t_hit;
                                    }
                                    alive = false;
                                    a1[gid].data.w = 0u;
                                }
                            }

                            if (alive && (kp.flags & kKindFlagBounce) != 0u) {
                                float3 hit_n = float3(0.0f, 1.0f, 0.0f);
                                bool   sleep = false;
                                vfx_collide_terrain(pos, vel, kp.radius_m, kp.restitution, 0.35f,
                                                    height_tex, lin_clamp, hit_n, sleep);
                            }
                        }

                        if (alive) {
                            uint2 pp = vfx_pack_splat16_pos(pos);
                            uint  pv = vfx_pack_splat16_vel(vel);
                            a1[gid].data = uint4(pp.x, pp.y, pv, meta);
                        }
                    }
                }
            }
        }
    }

    /* Optional rare water-splash secondary GpuEvent (quota-gated, depth = 1). */
    if (simd_any(want_splash)) {
        uint q_cur = atomic_load_explicit(&evt_quotas[VFX_EVT_SPLASH_WATER].count, memory_order_relaxed);
        uint q_max = evt_quotas[VFX_EVT_SPLASH_WATER].quota;
        if (q_max == 0u) q_max = VFX_EVT_QUOTA_SPLASH_WATER;
        bool can_push = want_splash && (q_cur < q_max);
        uint q_slot = vfx_simd_append(&evt_quotas[VFX_EVT_SPLASH_WATER].count, can_push, q_max, lane);
        uint e_slot = vfx_simd_append(&ctrls[VFX_CTRL_EVENTS].alive_out,
                                      q_slot != 0xFFFFFFFFu, VFX_MAX_GPU_EVENTS, lane);
        if (e_slot != 0xFFFFFFFFu) {
            GpuEvent ev;
            ev.pos_noct = float4(splash_pos, as_type<float>(vfx_pack_oct_snorm16(float3(0.0f, 1.0f, 0.0f))));
            float spd = length(splash_vel);
            ev.vel_energy = half4(half3(clamp(splash_vel * 0.25f, -32.0f, 32.0f)),
                                  half(clamp(spd * 0.12f, 0.2f, 3.0f)));
            uint th_u8 = uint(round(saturate(splash_thit) * 255.0f));
            ev.meta = vfx_pack_evt_meta(VFX_EVT_SPLASH_WATER, 1u, VFX_MAT_WATER, 4u, th_u8);
            ev.seed = vfx_pcg_hash(gid ^ (frame.tick * 1664525u));
            events[e_slot] = ev;
        }
    }

    /* Track active A1 counts per sub-ring (1 atomic/SIMD-group). */
    bool is_amb = (gid < half_cap);
    vfx_simd_add_u32(&ctrls[VFX_CTRL_A1_AMB].alive_out,   (alive &&  is_amb) ? 1u : 0u, lane);
    vfx_simd_add_u32(&ctrls[VFX_CTRL_A1_BURST].alive_out, (alive && !is_amb) ? 1u : 0u, lane);

    /* Project & decide: QuadRef handoff (d_px > 2.25 px) vs compute-splat. */
    float4x4 vp = vfx_mat4_from_arr(frame.view_proj);
    float k_px  = vfx_effective_k_px(frame, cull);
    float quad_thresh = (cull.lod_px.z > 0.0f) ? cull.lod_px.z : VFX_SPLAT_QUAD_HANDOFF_PX;
    float clamp_px    = (cull.lod_px.w > 0.0f) ? cull.lod_px.w : 28.0f;

    float4 cp         = float4(0.0f);
    float  d_px       = 0.0f;
    float  r_quad_m   = 0.0f;
    float  alpha_fade = 0.0f;
    uint   area_u     = 0u;
    bool   want_quad  = false;
    bool   want_splat = false;

    if (alive) {
        constant VfxSplatKindParams& kp = kVfxSplatKinds[kind];
        float r_world = kp.radius_m * vfx_a1_size_env(age_u) * (0.75f + 0.50f * (float(seed4) * (1.0f / 15.0f)));
        cp = vp * float4(pos, 1.0f);
        if (cp.w >= kVfxNearKill && cp.w <= kVfxFarZ &&
            cp.z >= 0.0f && cp.z <= cp.w &&
            fabs(cp.x) < cp.w * 1.08f && fabs(cp.y) < cp.w * 1.08f) {
            d_px = (2.0f * r_world * k_px) / cp.w;
            if (d_px > quad_thresh) {
                float d_clamped = min(d_px, clamp_px);
                r_quad_m   = r_world * (d_clamped / max(d_px, 1e-4f));
                alpha_fade = smoothstep(kVfxNearKill, 1.8f, cp.w);
                area_u     = max(1u, uint((d_clamped * d_clamped + 255.0f) * (1.0f / 256.0f)));
                want_quad  = true;
            } else {
                want_splat = true;
            }
        }
    }

    /* SIMD-coalesced QuadRef append with area_256px overdraw cap. */
    if (simd_any(want_quad)) {
        uint max_quads = (cull.caps.x > 0u) ? min(cull.caps.x, VFX_QUAD_REF_CAP) : VFX_QUAD_REF_CAP;
        uint area_cap  = (cull.caps.y > 0u) ? cull.caps.y : max(1u, (frame.width * frame.height) >> 8u);
        uint cur_area  = atomic_load_explicit(&quad_cnts->area_256px, memory_order_relaxed);
        uint cur_inst  = atomic_load_explicit(&quad_cnts->instance_count, memory_order_relaxed);

        bool eligible = want_quad && (cur_area < area_cap) && (cur_inst < max_quads);
        uint qslot = vfx_simd_append(&quad_cnts->instance_count, eligible, max_quads, lane);
        bool accepted = (qslot != 0xFFFFFFFFu);

        vfx_simd_add_u32(&quad_cnts->area_256px, accepted ? area_u : 0u, lane);
        vfx_simd_add_u32(&quad_cnts->overflow_count, (want_quad && !accepted) ? 1u : 0u, lane);

        if (accepted) {
            QuadRef qr;
            qr.particle_idx = gid;
            qr.size_alpha   = half2(half(r_quad_m), half(alpha_fade));
            quad_refs[qslot] = qr;
        } else if (want_quad) {
            /* Graceful fallback to 1-px splat on QuadRef/area overflow (no popping). */
            want_splat = true;
            d_px = 1.0f;
        }
    }

    float3 rgb_hdr = want_splat
        ? vfx_eval_a1_color(kind, age_u, seed4, frame.time, ramp_tex, lin_clamp)
        : float3(0.0f);

    splat3d_rgb(want_splat, splat, hot_curr, depth_tex, half_lin_z,
                cp, rgb_hdr, d_px, gid, frame, lane);
}

/* ============================================================================
 * 8. P3 Kernel 5: vfx_prepare_emit_a1 (1 TG x 256 or 1024)
 * ============================================================================ */

kernel void vfx_prepare_emit_a1(
    constant VfxFrameGpu&   frame      [[buffer(VFX_B_FRAME)]],
    device const VfxBatch*  batch      [[buffer(VFX_B_BATCH)]],
    constant VfxEffectDesc* effects    [[buffer(VFX_B_EFFECTS)]],
    device PoolCtrl*        ctrls      [[buffer(VFX_B_CTRLS)]],
    device VfxIndirectTable* indirect  [[buffer(VFX_B_INDIRECT)]],
    device VfxEmitPlan*     emit_plan  [[buffer(VFX_B_EMIT_PLAN)]],
    device const GpuEvent*  events     [[buffer(VFX_B_EVENTS)]],
    device uint*            evt_prefix [[buffer(VFX_B_EVT_PREFIX)]],
    uint                    tid        [[thread_index_in_threadgroup]],
    uint                    tg_size    [[threads_per_threadgroup]],
    uint                    lane       [[thread_index_in_simdgroup]],
    uint                    sg_id      [[simdgroup_index_in_threadgroup]]
) {
    threadgroup uint sg_sums[32];
    threadgroup uint sg_sums_b[32];
    threadgroup uint tg_running;
    threadgroup uint tg_amb_total;
    threadgroup uint tg_burst_total;

    uint num_sgs = min((tg_size + 31u) >> 5u, 32u);

    /* 1) Inclusive prefix sum over GpuEvent[0..evt_count-1].count. */
    uint raw_evts  = atomic_load_explicit(&ctrls[VFX_CTRL_EVENTS].alive_out, memory_order_relaxed);
    uint evt_count = min(raw_evts, VFX_MAX_GPU_EVENTS);
    uint running   = 0u;

    for (uint base = 0u; base < evt_count; base += tg_size) {
        uint idx = base + tid;
        uint c   = (idx < evt_count) ? vfx_evt_count(events[idx].meta) : 0u;
        uint inc = simd_prefix_inclusive_sum(c);
        if (lane == 31u || tid == tg_size - 1u) {
            sg_sums[sg_id] = inc;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);

        if (sg_id == 0u) {
            uint v = (lane < num_sgs) ? sg_sums[lane] : 0u;
            sg_sums[lane] = simd_prefix_exclusive_sum(v);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);

        uint total_inc = running + sg_sums[sg_id] + inc;
        if (idx < evt_count) {
            evt_prefix[idx] = total_inc;
        }
        if (tid == tg_size - 1u) {
            tg_running = total_inc;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        running = tg_running;
    }

    /* 2) Count CPU A1 spawns (ambient vs burst) within clamped [0, cpu_total). */
    uint cmd_count = min(batch->header.cmd_count, VFX_MAX_CMDS);
    uint cpu_raw   = (cmd_count > 0u) ? batch->cmd_prefix[cmd_count - 1u] : 0u;
    uint cpu_total = min(cpu_raw, VFX_MAX_CPU_SPAWN);

    uint local_amb   = 0u;
    uint local_burst = 0u;
    for (uint i = tid; i < cmd_count; i += tg_size) {
        uint end_p  = min(batch->cmd_prefix[i], cpu_total);
        uint prev_p = (i > 0u) ? min(batch->cmd_prefix[i - 1u], cpu_total) : 0u;
        uint cnt    = (end_p > prev_p) ? (end_p - prev_p) : 0u;
        if (cnt == 0u) continue;

        uint meta  = batch->cmds[i].meta;
        uint fx_id = vfx_cmd_effect_id(meta);
        if (fx_id >= VFX_MAX_EFFECTS) continue;
        VfxEffectDesc fx = effects[fx_id];
        if (fx.pool_id != VFX_POOL_A1 || (fx.flags & VFX_EF_NO_SPAWN) != 0u) continue;

        if (vfx_cmd_prio(meta) == VFX_PRIO_AMBIENT) local_amb   += cnt;
        else                                        local_burst += cnt;
    }

    uint s_amb   = simd_sum(local_amb);
    uint s_burst = simd_sum(local_burst);
    if (lane == 0u) {
        sg_sums[sg_id]   = s_amb;
        sg_sums_b[sg_id] = s_burst;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (sg_id == 0u) {
        uint va = (lane < num_sgs) ? sg_sums[lane]   : 0u;
        uint vb = (lane < num_sgs) ? sg_sums_b[lane] : 0u;
        uint ta = simd_sum(va);
        uint tb = simd_sum(vb);
        if (lane == 0u) {
            tg_amb_total   = ta;
            tg_burst_total = tb;
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    /* 3) Reserve contiguous A1 sub-ring slices & write indirect dispatch args (TG = 256). */
    if (tid == 0u) {
        uint a1_cap    = vfx_effective_a1_cap(frame);
        uint half_cap  = max(a1_cap >> 1u, 1u);
        uint amb_cnt   = min(tg_amb_total, half_cap);
        uint burst_cnt = min(tg_burst_total, half_cap);
        uint gpu_raw   = running;
        uint gpu_total = min(gpu_raw, min(VFX_MAX_GPU_SPAWN, half_cap));

        uint amb_base   = ctrls[VFX_CTRL_A1_AMB].ring_head % half_cap;
        ctrls[VFX_CTRL_A1_AMB].ring_head = (amb_base + amb_cnt) % half_cap;

        uint burst_base = ctrls[VFX_CTRL_A1_BURST].ring_head % half_cap;
        uint gpu_base   = (burst_base + burst_cnt) % half_cap;
        ctrls[VFX_CTRL_A1_BURST].ring_head = (gpu_base + gpu_total) % half_cap;

        /* Reset per-frame dense cursor used by vfx_emit_a1_cpu (1 atomic/SIMD-group). */
        atomic_store_explicit(&ctrls[VFX_CTRL_A1_AMB].vis_count,   0u, memory_order_relaxed);
        atomic_store_explicit(&ctrls[VFX_CTRL_A1_BURST].vis_count, 0u, memory_order_relaxed);

        emit_plan->cpu_total      = cpu_total;
        emit_plan->gpu_total      = gpu_total;
        emit_plan->a1_amb_base    = amb_base;
        emit_plan->a1_amb_count   = amb_cnt;
        emit_plan->a1_burst_base  = burst_base;
        emit_plan->a1_burst_count = burst_cnt;
        emit_plan->a1_gpu_base    = gpu_base;
        emit_plan->a1_gpu_count   = gpu_total;
        emit_plan->evt_count      = evt_count;
        emit_plan->dropped       += (gpu_raw - gpu_total) + (tg_amb_total - amb_cnt) + (tg_burst_total - burst_cnt);

        uint cpu_tgs = ((amb_cnt + burst_cnt) > 0u) ? ((cpu_total + 255u) >> 8u) : 0u;
        uint gpu_tgs = (gpu_total + 255u) >> 8u;
        indirect->disp_emit_a1_cpu = { cpu_tgs, 1u, 1u };
        indirect->disp_emit_a1_gpu = { gpu_tgs, 1u, 1u };
    }
}

/* ============================================================================
 * 9. P3 Kernel 6: vfx_emit_a1_cpu (CPU VfxEmitterCmd -> A1 + 0-Frame Splat)
 * ============================================================================ */

inline void vfx_sample_emitter_shape(uint shape_kind, bool shell,
                                     float r0, float r1, float3 n,
                                     float u0, float u1, float u2,
                                     thread float3& out_off, thread float3& out_dir) {
    float3 t, b;
    vfx_make_onb(n, t, b);
    out_off = float3(0.0f);
    out_dir = n;

    switch (shape_kind) {
        case VFX_SHAPE_SPHERE: {
            float3 d = vfx_sample_unit_sphere(u0, u1);
            float  r = shell ? r0 : (r0 * pow(u2, 1.0f / 3.0f));
            out_off = d * r;
            out_dir = d;
            break;
        }
        case VFX_SHAPE_HEMISPHERE: {
            float3 d = vfx_sample_unit_sphere(u0, u1);
            if (dot(d, n) < 0.0f) d = -d;
            float r = shell ? r0 : (r0 * pow(u2, 1.0f / 3.0f));
            out_off = d * r;
            out_dir = d;
            break;
        }
        case VFX_SHAPE_CONE: {
            float phi = kVfxTwoPi * u0;
            float rad = shell ? r0 : (r0 * sqrt(u1));
            out_off = (t * cos(phi) + b * sin(phi)) * rad;
            out_dir = n;
            break;
        }
        case VFX_SHAPE_RING: {
            float phi = kVfxTwoPi * u0;
            float3 rd = t * cos(phi) + b * sin(phi);
            float rad = mix(r0, max(r0, r1), shell ? 0.0f : u1);
            out_off = rd * rad;
            out_dir = normalize(rd * 0.7f + n * 0.3f);
            break;
        }
        case VFX_SHAPE_DISK: {
            float phi = kVfxTwoPi * u0;
            float rad = shell ? r0 : (r0 * sqrt(u1));
            out_off = (t * cos(phi) + b * sin(phi)) * rad;
            out_dir = n;
            break;
        }
        case VFX_SHAPE_BOX: {
            float3 box = float3(u0, u1, u2) * 2.0f - 1.0f;
            out_off = (t * box.x + b * box.y) * r0 + n * (box.z * max(r1, r0));
            out_dir = n;
            break;
        }
        case VFX_SHAPE_TORUS: {
            float phi   = kVfxTwoPi * u0;
            float theta = kVfxTwoPi * u1;
            float3 rd   = t * cos(phi) + b * sin(phi);
            float  mr   = max(r1, r0 * 0.15f) * (shell ? 1.0f : sqrt(u2));
            float3 td   = rd * cos(theta) + n * sin(theta);
            out_off = rd * r0 + td * mr;
            out_dir = td;
            break;
        }
        case VFX_SHAPE_POINT:
        case VFX_SHAPE_SEGMENT:
        default:
            break;
    }
}

kernel void vfx_emit_a1_cpu(
    constant VfxFrameGpu&          frame      [[buffer(VFX_B_FRAME)]],
    device const VfxBatch*         batch      [[buffer(VFX_B_BATCH)]],
    constant VfxEffectDesc*        effects    [[buffer(VFX_B_EFFECTS)]],
    device PoolCtrl*               ctrls      [[buffer(VFX_B_CTRLS)]],
    constant CullUniforms&         cull       [[buffer(VFX_B_CULL)]],
    device const VfxEmitPlan*      emit_plan  [[buffer(VFX_B_EMIT_PLAN)]],
    device Splat16*                a1         [[buffer(VFX_B_A1)]],
    device atomic_uint*            splat      [[buffer(VFX_B_SPLAT)]],
    device const uchar*            hot_curr   [[buffer(VFX_B_HOT_CURR)]],
    depth2d<float, access::read>   depth_tex  [[texture(VFX_T_DEPTH)]],
    texture2d<half, access::read>  half_lin_z [[texture(VFX_T_HALF_LIN_Z)]],
    texture2d<half>                ramp_tex   [[texture(VFX_T_RAMP)]],
    sampler                        lin_clamp  [[sampler(VFX_S_LINEAR_CLAMP)]],
    uint                           gid        [[thread_position_in_grid]],
    uint                           lane       [[thread_index_in_simdgroup]]
) {
    uint cpu_total = emit_plan->cpu_total;
    uint cmd_count = min(batch->header.cmd_count, VFX_MAX_CMDS);
    bool in_range  = (gid < cpu_total) && (cmd_count > 0u);
    if (!simd_any(in_range)) return;

    bool   emit_amb   = false;
    bool   emit_burst = false;
    float3 pos        = float3(0.0f);
    float3 vel        = float3(0.0f);
    uint   kind       = 0u;
    uint   life_q     = 1u;
    uint   seed4      = 0u;
    float  age_u      = 0.0f;

    if (in_range) {
        uint cmd_idx = vfx_bsearch_prefix(batch->cmd_prefix, cmd_count, gid);
        if (cmd_idx < cmd_count) {
            VfxEmitterCmd cmd = batch->cmds[cmd_idx];
            uint fx_id = vfx_cmd_effect_id(cmd.meta);
            if (fx_id < VFX_MAX_EFFECTS) {
                VfxEffectDesc fx = effects[fx_id];
                if (fx.pool_id == VFX_POOL_A1 && (fx.flags & VFX_EF_NO_SPAWN) == 0u) {
                    uint prev_p  = (cmd_idx > 0u) ? batch->cmd_prefix[cmd_idx - 1u] : 0u;
                    uint local_i = gid - prev_p;
                    uint3 r0 = vfx_pcg3d(uint3(cmd.seed, local_i, frame.tick));
                    uint3 r1 = vfx_pcg3d(uint3(r0.x ^ 0x9E3779B9u, r0.y + 17u, cmd_idx));

                    float s = (float(local_i) + vfx_u01(r0.x)) / float(max(cmd.count, 1u));
                    float u_t = mix(vfx_cmd_t0(cmd.meta), vfx_cmd_t1(cmd.meta), s);
                    float dt_frame = ((batch->header.flags & VFX_HDR_PAUSED) != 0u)
                                   ? 0.0f : clamp(batch->header.sim_dt, 0.0f, 0.05f);
                    float dt_rem = (1.0f - saturate(u_t)) * dt_frame;

                    uint   cflags = vfx_cmd_flags(cmd.meta);
                    float3 p0 = float3(cmd.p0x, cmd.p0y, cmd.p0z);
                    float3 p1 = float3(cmd.p1x, cmd.p1y, cmd.p1z);
                    float3 base_p = ((cflags & (VFX_CMD_SWEPT | VFX_CMD_BALLISTIC)) != 0u ||
                                     fx.shape_kind == VFX_SHAPE_SEGMENT)
                                  ? mix(p0, p1, s) : p0;
                    if ((cflags & VFX_CMD_BALLISTIC) != 0u) {
                        /* -0.5 * g * dt^2 * s * (1 - s) with g = (0, -kVfxGrav, 0) bows upward. */
                        base_p.y += 0.5f * kVfxGrav * dt_frame * dt_frame * s * (1.0f - s);
                    }

                    float3 n = vfx_unpack_oct_snorm16(cmd.normal_oct);
                    float  sc = (cmd.scale > 0.0f) ? cmd.scale : 1.0f;
                    float  sr0 = (cmd.radius > 0.0f) ? cmd.radius : (fx.shape_r0 * sc);
                    float  sr1 = fx.shape_r1 * sc;
                    float3 off, sdir;
                    vfx_sample_emitter_shape(fx.shape_kind, (cflags & VFX_CMD_SHELL) != 0u,
                                             sr0, sr1, n, vfx_u01(r0.y), vfx_u01(r0.z), vfx_u01(r1.x),
                                             off, sdir);

                    float3 st, sb;
                    vfx_make_onb(sdir, st, sb);
                    float3 dir = vfx_sample_cone(sdir, st, sb, fx.spread_rad, vfx_u01(r1.y), vfx_u01(r1.z));
                    float  spd = mix(fx.speed_min, fx.speed_max, vfx_u01(vfx_pcg_hash(r1.x))) * cmd.speed_scale;

                    pos = base_p + off;
                    vel = dir * spd + float3(cmd.vx, cmd.vy, cmd.vz) * fx.inherit_vel;

                    kind  = min(vfx_ac_arch(fx.atlas_child), 11u);
                    seed4 = r1.z & 0x0Fu;
                    float life_s = max(mix(fx.life_min, fx.life_max, vfx_u01(vfx_pcg_hash(r1.y))),
                                       VFX_SPLAT_LIFE_STEP_S);
                    life_q = clamp(uint(round(life_s * (1.0f / VFX_SPLAT_LIFE_STEP_S))), 1u, 255u);

                    /* Sub-frame pre-integration by dt_rem. */
                    if (dt_rem > 0.0f) {
                        constant VfxSplatKindParams& kp = kVfxSplatKinds[kind];
                        vel.y += (-kVfxGrav * kp.grav + kp.buoy) * dt_rem;
                        vel   *= exp(-kp.drag * dt_rem);
                        pos   += vel * dt_rem;
                        age_u  = saturate(dt_rem / life_s);
                    }

                    if (all(isfinite(pos)) && all(isfinite(vel))) {
                        if (vfx_cmd_prio(cmd.meta) == VFX_PRIO_AMBIENT) emit_amb   = true;
                        else                                            emit_burst = true;
                    }
                }
            }
        }
    }

    uint half_cap = max(vfx_effective_a1_cap(frame) >> 1u, 1u);
    uint rel_amb  = vfx_simd_append(&ctrls[VFX_CTRL_A1_AMB].vis_count,
                                    emit_amb, emit_plan->a1_amb_count, lane);
    uint rel_bst  = vfx_simd_append(&ctrls[VFX_CTRL_A1_BURST].vis_count,
                                    emit_burst, emit_plan->a1_burst_count, lane);

    uint slot = 0xFFFFFFFFu;
    if (rel_amb != 0xFFFFFFFFu) {
        slot = (emit_plan->a1_amb_base + rel_amb) % half_cap;
    } else if (rel_bst != 0xFFFFFFFFu) {
        slot = half_cap + ((emit_plan->a1_burst_base + rel_bst) % half_cap);
    }

    bool   spawned = (slot != 0xFFFFFFFFu);
    float4 cp      = float4(0.0f);
    float  d_px    = 0.0f;
    float3 rgb_hdr = float3(0.0f);

    if (spawned) {
        uint2 pp = vfx_pack_splat16_pos(pos);
        uint  pv = vfx_pack_splat16_vel(vel);
        uint  pm = vfx_pack_splat16_meta(frame.tick, life_q, kind, seed4);
        a1[slot].data = uint4(pp.x, pp.y, pv, pm);

        float4x4 vp = vfx_mat4_from_arr(frame.view_proj);
        float k_px  = vfx_effective_k_px(frame, cull);
        float r_w   = kVfxSplatKinds[kind].radius_m * vfx_a1_size_env(age_u);
        cp = vp * float4(pos, 1.0f);
        d_px = (cp.w > 0.12f) ? ((2.0f * r_w * k_px) / cp.w) : 0.0f;
        rgb_hdr = vfx_eval_a1_color(kind, age_u, seed4, frame.time, ramp_tex, lin_clamp);
    }

    splat3d_rgb(spawned, splat, hot_curr, depth_tex, half_lin_z,
                cp, rgb_hdr, d_px, spawned ? slot : gid, frame, lane);
}

/* ============================================================================
 * 10. P3 Kernel 7: vfx_emit_a1_gpu (0-Frame Secondary GpuEvent -> A1 + Splat)
 * ============================================================================ */

kernel void vfx_emit_a1_gpu(
    constant VfxFrameGpu&          frame      [[buffer(VFX_B_FRAME)]],
    device const VfxBatch*         batch      [[buffer(VFX_B_BATCH)]],
    constant VfxEffectDesc*        effects    [[buffer(VFX_B_EFFECTS)]],
    device PoolCtrl*               ctrls      [[buffer(VFX_B_CTRLS)]],
    constant CullUniforms&         cull       [[buffer(VFX_B_CULL)]],
    device const VfxEmitPlan*      emit_plan  [[buffer(VFX_B_EMIT_PLAN)]],
    device const GpuEvent*         events     [[buffer(VFX_B_EVENTS)]],
    device const uint*             evt_prefix [[buffer(VFX_B_EVT_PREFIX)]],
    device Splat16*                a1         [[buffer(VFX_B_A1)]],
    device atomic_uint*            splat      [[buffer(VFX_B_SPLAT)]],
    device const uchar*            hot_curr   [[buffer(VFX_B_HOT_CURR)]],
    depth2d<float, access::read>   depth_tex  [[texture(VFX_T_DEPTH)]],
    texture2d<half, access::read>  half_lin_z [[texture(VFX_T_HALF_LIN_Z)]],
    texture2d<half>                ramp_tex   [[texture(VFX_T_RAMP)]],
    sampler                        lin_clamp  [[sampler(VFX_S_LINEAR_CLAMP)]],
    uint                           gid        [[thread_position_in_grid]],
    uint                           lane       [[thread_index_in_simdgroup]]
) {
    (void)effects;
    (void)ctrls;

    uint gpu_total = emit_plan->gpu_total;
    uint evt_count = emit_plan->evt_count;
    bool active    = (gid < gpu_total) && (evt_count > 0u);
    if (!simd_any(active)) return;

    bool   spawned = false;
    uint   slot    = gid;
    float4 cp      = float4(0.0f);
    float  d_px    = 0.0f;
    float3 rgb_hdr = float3(0.0f);

    if (active) {
        uint evt_idx = vfx_bsearch_prefix(evt_prefix, evt_count, gid);
        if (evt_idx < evt_count) {
            GpuEvent ev = events[evt_idx];
            uint prev_p  = (evt_idx > 0u) ? evt_prefix[evt_idx - 1u] : 0u;
            uint local_i = gid - prev_p;
            uint3 r0 = vfx_pcg3d(uint3(ev.seed, local_i, frame.tick ^ 0xC0FFEEu));
            float u0 = vfx_u01(r0.x);
            float u1 = vfx_u01(r0.y);
            float u2 = vfx_u01(r0.z);
            float u3 = vfx_u01(vfx_pcg_hash(r0.x ^ r0.z));

            uint   ekind  = vfx_evt_kind(ev.meta);
            float  t_hit  = vfx_evt_t_hit(ev.meta);
            float3 n      = vfx_unpack_oct_snorm16(as_type<uint>(ev.pos_noct.w));
            float3 ev_vel = float3(ev.vel_energy.xyz);
            float  es     = sqrt(clamp(float(ev.vel_energy.w), 0.1f, 8.0f));

            float3 t, b;
            vfx_make_onb(n, t, b);

            uint   kind   = VFX_SPLAT_SPARK;
            float3 dir    = n;
            float  spd    = 4.0f;
            float  life_s = 0.4f;
            float  inh    = 0.25f;

            switch (ekind) {
                case VFX_EVT_SPARK_BOUNCE:
                    kind   = VFX_SPLAT_SPARK;
                    dir    = vfx_sample_cone(n, t, b, 1.15f, u0, u1);
                    spd    = mix(2.4f, 9.2f, u2) * es;
                    life_s = mix(0.20f, 0.65f, u3);
                    inh    = 0.30f;
                    break;
                case VFX_EVT_EMBER_SHATTER:
                    kind   = VFX_SPLAT_EMBER;
                    dir    = vfx_sample_cone(n, t, b, 1.45f, u0, u1);
                    spd    = mix(1.5f, 7.5f, u2) * es;
                    life_s = mix(0.45f, 1.40f, u3);
                    inh    = 0.35f;
                    break;
                case VFX_EVT_FIREWORK:
                    kind   = ((ev.seed & 1u) != 0u) ? VFX_SPLAT_CRIMSON : VFX_SPLAT_GOLD;
                    dir    = vfx_sample_unit_sphere(u0, u1);
                    spd    = mix(6.0f, 18.0f, u2) * es;
                    life_s = mix(0.60f, 1.60f, u3);
                    inh    = 0.15f;
                    break;
                case VFX_EVT_SPLASH_WATER:
                default:
                    kind   = VFX_SPLAT_WATER;
                    dir    = vfx_sample_cone(n, t, b, 0.72f, u0, u1);
                    spd    = mix(1.8f, 6.5f, u2) * es;
                    life_s = mix(0.30f, 0.85f, u3);
                    inh    = 0.20f;
                    break;
            }

            float3 pos = ev.pos_noct.xyz + n * 0.02f;
            float3 vel = dir * spd + ev_vel * inh;

            /* 0-frame secondary latency: pre-integrate by dt_rem = (1 - t_hit) * dt_frame. */
            float dt_frame = ((batch->header.flags & VFX_HDR_PAUSED) != 0u)
                           ? 0.0f : clamp(batch->header.sim_dt, 0.0f, 0.05f);
            float dt_rem = (1.0f - saturate(t_hit)) * dt_frame;
            float age_u  = 0.0f;
            if (dt_rem > 0.0f) {
                constant VfxSplatKindParams& kp = kVfxSplatKinds[kind];
                vel.y += (-kVfxGrav * kp.grav + kp.buoy) * dt_rem;
                vel   *= exp(-kp.drag * dt_rem);
                pos   += vel * dt_rem;
                age_u  = saturate(dt_rem / life_s);
            }

            if (all(isfinite(pos)) && all(isfinite(vel))) {
                uint half_cap = max(vfx_effective_a1_cap(frame) >> 1u, 1u);
                slot = half_cap + ((emit_plan->a1_gpu_base + gid) % half_cap); /* zero atomics */
                uint life_q = clamp(uint(round(life_s * (1.0f / VFX_SPLAT_LIFE_STEP_S))), 1u, 255u);
                uint seed4  = r0.z & 0x0Fu;

                uint2 pp = vfx_pack_splat16_pos(pos);
                uint  pv = vfx_pack_splat16_vel(vel);
                uint  pm = vfx_pack_splat16_meta(frame.tick, life_q, kind, seed4);
                a1[slot].data = uint4(pp.x, pp.y, pv, pm);

                float4x4 vp = vfx_mat4_from_arr(frame.view_proj);
                float k_px  = vfx_effective_k_px(frame, cull);
                float r_w   = kVfxSplatKinds[kind].radius_m * vfx_a1_size_env(age_u);
                cp = vp * float4(pos, 1.0f);
                d_px = (cp.w > 0.12f) ? ((2.0f * r_w * k_px) / cp.w) : 0.0f;
                rgb_hdr = vfx_eval_a1_color(kind, age_u, seed4, frame.time, ramp_tex, lin_clamp);
                spawned = true;
            }
        }
    }

    splat3d_rgb(spawned, splat, hot_curr, depth_tex, half_lin_z,
                cp, rgb_hdr, d_px, slot, frame, lane);
}

/* ============================================================================
 * 11. P3 Kernel 8: vfx_finalize_quad_args (1 TG x 256)
 * ============================================================================ */

kernel void vfx_finalize_quad_args(
    constant VfxFrameGpu&     frame     [[buffer(VFX_B_FRAME)]],
    device PoolCtrl*          ctrls     [[buffer(VFX_B_CTRLS)]],
    constant CullUniforms&    cull      [[buffer(VFX_B_CULL)]],
    device const VfxEmitPlan* emit_plan [[buffer(VFX_B_EMIT_PLAN)]],
    device const uchar*       hot_curr  [[buffer(VFX_B_HOT_CURR)]],
    device BucketCounters*    quad_cnts [[buffer(VFX_B_QUAD_CNTS)]],
    device VfxStats*          stats     [[buffer(VFX_B_STATS)]],
    uint                      tid       [[thread_index_in_threadgroup]],
    uint                      tg_size   [[threads_per_threadgroup]],
    uint                      lane      [[thread_index_in_simdgroup]],
    uint                      sg_id     [[simdgroup_index_in_threadgroup]]
) {
    threadgroup uint sg_sums[32];
    uint num_sgs   = min((tg_size + 31u) >> 5u, 32u);
    uint num_tiles = frame.tiles_x * frame.tiles_y;

    uint local_hot = 0u;
    for (uint i = tid; i < num_tiles; i += tg_size) {
        if (hot_curr[i] != 0u) ++local_hot;
    }
    uint s = simd_sum(local_hot);
    if (lane == 0u) sg_sums[sg_id] = s;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    uint total_hot = 0u;
    if (sg_id == 0u) {
        uint v = (lane < num_sgs) ? sg_sums[lane] : 0u;
        total_hot = simd_sum(v);
    }

    if (tid == 0u) {
        uint max_quads = (cull.caps.x > 0u) ? min(cull.caps.x, VFX_QUAD_REF_CAP) : VFX_QUAD_REF_CAP;
        uint raw_inst  = atomic_load_explicit(&quad_cnts->instance_count, memory_order_relaxed);
        quad_cnts->vertex_count  = 4u;
        atomic_store_explicit(&quad_cnts->instance_count, min(raw_inst, max_quads), memory_order_relaxed);
        quad_cnts->vertex_start  = 0u;
        quad_cnts->base_instance = 0u;

        uint amb_alive = atomic_load_explicit(&ctrls[VFX_CTRL_A1_AMB].alive_out,   memory_order_relaxed);
        uint bst_alive = atomic_load_explicit(&ctrls[VFX_CTRL_A1_BURST].alive_out, memory_order_relaxed);
        uint area_256  = atomic_load_explicit(&quad_cnts->area_256px,              memory_order_relaxed);
        uint overflow  = atomic_load_explicit(&quad_cnts->overflow_count,          memory_order_relaxed);
        float scr_256  = max(1.0f, float(frame.width * frame.height) * (1.0f / 256.0f));

        stats->active_a1     = amb_alive + bst_alive
                             + emit_plan->a1_amb_count
                             + emit_plan->a1_burst_count
                             + emit_plan->a1_gpu_count;
        stats->spawned_cpu   = emit_plan->cpu_total;
        stats->spawned_gpu   = emit_plan->gpu_total;
        stats->dropped       = emit_plan->dropped;
        stats->gpu_events    = emit_plan->evt_count;
        stats->quad_overflow = overflow;
        stats->hot_tiles     = total_hot;
        stats->tick_done     = frame.tick;
        stats->area_frac     = float(area_256) / scr_256;
    }
}

/* ============================================================================
 * 12. P6 Draw 1: vfx_resolve_splat_vs / vfx_resolve_splat_fs
 * ============================================================================ */

struct VfxResolveVsOut {
    float4 pos [[position]];
    float2 uv;
};

vertex VfxResolveVsOut vfx_resolve_splat_vs(uint vid [[vertex_id]]) {
    VfxResolveVsOut out;
    float2 uv = float2(float((vid << 1u) & 2u), float(vid & 2u));
    out.pos = float4(uv.x * 2.0f - 1.0f, 1.0f - uv.y * 2.0f, 0.0f, 1.0f);
    out.uv  = uv;
    return out;
}

inline float vfx_load_splat_luma(device const atomic_uint* splat, uint2 p, uint width) {
    uint i2 = (p.y * width + p.x) * 2u;
    uint x  = atomic_load_explicit(&splat[i2],      memory_order_relaxed);
    uint y  = atomic_load_explicit(&splat[i2 + 1u], memory_order_relaxed);
    if ((x | y) == 0u) return 0.0f;
    float3 c = float3(vfx_decode_turitzin_q(x, y)) * VFX_SPLAT_INV_SCALE;
    return dot(c, kVfxLumaW);
}

fragment half4 vfx_resolve_splat_fs(
    VfxResolveVsOut              in         [[stage_in]],
    half4                        dst        [[color(0)]],
    constant VfxFrameGpu&        frame      [[buffer(VFX_B_FRAME)]],
    device atomic_uint*          splat      [[buffer(VFX_B_SPLAT)]],
    device uchar*                hot_next   [[buffer(VFX_B_HOT_NEXT)]],
    depth2d<float, access::read> depth_tex  [[texture(VFX_T_DEPTH)]],
    texture2d<half>              half_lin_z [[texture(VFX_T_HALF_LIN_Z)]],
    texture2d<half>              half_fx    [[texture(VFX_T_HALF_FX)]],
    sampler                      lin_clamp  [[sampler(VFX_S_LINEAR_CLAMP)]],
    sampler                      pt_clamp   [[sampler(VFX_S_POINT_CLAMP)]]
) {
    uint2 dims = uint2(frame.width, frame.height);
    if (dims.x == 0u || dims.y == 0u) return dst;

    uint2 ip = uint2(in.pos.xy);
    bool  in_bounds = (ip.x < dims.x && ip.y < dims.y);
    uint2 ips = min(ip, dims - 1u);
    uint  pix = ips.y * dims.x + ips.x;

    /* 1) Read center & 4-neighbor splat luminance BEFORE zeroing in-place.
     *    In-quad neighbors come from quad_shuffle_xor (lockstep, zero race, 0 DRAM reads). */
    uint cx = in_bounds ? atomic_load_explicit(&splat[pix * 2u],      memory_order_relaxed) : 0u;
    uint cy = in_bounds ? atomic_load_explicit(&splat[pix * 2u + 1u], memory_order_relaxed) : 0u;
    uint3  q      = vfx_decode_turitzin_q(cx, cy);
    float3 col    = float3(q) * VFX_SPLAT_INV_SCALE;
    float  luma_c = dot(col, kVfxLumaW);

    float luma_qx = quad_shuffle_xor(luma_c, 1u);
    float luma_qy = quad_shuffle_xor(luma_c, 2u);

    uint2 p_ox = uint2(((ips.x & 1u) == 0u) ? ((ips.x > 0u) ? ips.x - 1u : 0u)
                                            : min(ips.x + 1u, dims.x - 1u), ips.y);
    uint2 p_oy = uint2(ips.x, ((ips.y & 1u) == 0u) ? ((ips.y > 0u) ? ips.y - 1u : 0u)
                                                   : min(ips.y + 1u, dims.y - 1u));
    float luma_ox = in_bounds ? vfx_load_splat_luma(splat, p_ox, dims.x) : 0.0f;
    float luma_oy = in_bounds ? vfx_load_splat_luma(splat, p_oy, dims.x) : 0.0f;
    float luma_wide = 0.40f * luma_c + 0.15f * (luma_qx + luma_qy + luma_ox + luma_oy);

    /* 2) Zero non-zero splat words in-place & flag _hotNext when max >= 4096 (64 HDR). */
    if (in_bounds && ((cx | cy) != 0u)) {
        if (cx != 0u) atomic_store_explicit(&splat[pix * 2u],      0u, memory_order_relaxed);
        if (cy != 0u) atomic_store_explicit(&splat[pix * 2u + 1u], 0u, memory_order_relaxed);
        uint max_q = max(q.x, max(q.y, q.z));
        if (max_q >= VFX_SPLAT_HOT_THRESH_Q) {
            uint tile = (ips.y >> 4u) * frame.tiles_x + (ips.x >> 4u);
            hot_next[tile] = 1u;
        }
    }

    if (!in_bounds) return dst;

    /* 3) Authoritative viewmodel hard gate (z < 0.04) + MSAA _hdrTex.a mask. */
    float z_buf = depth_tex.read(ips);
    if (vfx_is_viewmodel_z(z_buf)) return dst;

    float vm_cov     = saturate(float(dst.a));
    float enemy_mask = saturate(-float(dst.a));
    float vis_mask   = 1.0f - vm_cov;
    if (vis_mask <= 0.0001f) return dst;

    float3 bg   = max(float3(dst.rgb), float3(0.0f));
    float  y_bg = dot(bg, kVfxLumaW);

    /* 4) Depth-aware bilateral upsample of _halfFx via gather() on _halfLinZ. */
    float  z_lin = vfx_vp_z_to_lin(z_buf);
    float2 uv    = (float2(ips) + 0.5f) / float2(dims);
    float4 hz    = float4(half_lin_z.gather(pt_clamp, uv, int2(0), component::x));
    float4 dz    = fabs(hz - z_lin) / max(z_lin, 0.5f);

    float4 hfx;
    if (all(dz < 0.05f)) {
        /* 1-tap bilinear fast path on smooth depth regions. */
        hfx = float4(half_fx.sample(lin_clamp, uv, level(0.0f)));
    } else {
        float4 hr = float4(half_fx.gather(pt_clamp, uv, int2(0), component::x));
        float4 hg = float4(half_fx.gather(pt_clamp, uv, int2(0), component::y));
        float4 hb = float4(half_fx.gather(pt_clamp, uv, int2(0), component::z));
        float4 ha = float4(half_fx.gather(pt_clamp, uv, int2(0), component::w));

        float min_dz = min(min(dz.x, dz.y), min(dz.z, dz.w));
        if (min_dz > 0.25f) {
            /* Nearest-depth fallback across sharp silhouettes. */
            uint bi = (dz.x <= dz.y && dz.x <= dz.z && dz.x <= dz.w) ? 0u
                    : ((dz.y <= dz.z && dz.y <= dz.w) ? 1u
                    : ((dz.z <= dz.w) ? 2u : 3u));
            hfx = float4(hr[bi], hg[bi], hb[bi], ha[bi]);
        } else {
            /* Metal gather order: x=(i0,j1), y=(i1,j1), z=(i1,j0), w=(i0,j0). */
            float2 f  = fract(uv * float2(max(frame.half_w, 1u), max(frame.half_h, 1u)) - 0.5f);
            float4 bw = float4((1.0f - f.x) * f.y,
                               f.x * f.y,
                               f.x * (1.0f - f.y),
                               (1.0f - f.x) * (1.0f - f.y));
            float4 w  = bw * (exp(-dz * 32.0f) + 1e-5f);
            float  iw = 1.0f / max(w.x + w.y + w.z + w.w, 1e-6f);
            float4 wn = w * iw;
            hfx = float4(dot(hr, wn), dot(hg, wn), dot(hb, wn), dot(ha, wn));
        }
    }
    hfx = max(hfx, float4(0.0f));
    hfx.a = saturate(hfx.a);

    /* 5) Hue-preserving soft-knee + sky-adaptive Beer-Lambert dark-core backing. */
    float  hmc     = max(hfx.r, max(hfx.g, hfx.b));
    hfx.rgb       *= (5.5f / (5.5f + hmc));
    float  mc      = max(col.x, max(col.y, col.z));
    float3 emit    = col * (5.2f / (5.2f + mc));
    float  d_wide  = log2(1.0f + max(luma_wide, 0.0f));
    float  sigma   = mix(0.22f, 0.85f, smoothstep(0.25f, 1.40f, y_bg));
    float  splat_a = 1.0f - exp(-sigma * d_wide);

    /* 6) Readability ducking: enemy silhouette (0.35x) & draw-scaled aiming fovea (0.55x). */
    float  enemy_duck = mix(1.0f, 0.35f, enemy_mask);
    float2 dc         = (float2(ips) + 0.5f) - 0.5f * float2(dims);
    float  fovea      = 1.0f - smoothstep(12.0f, 32.0f, length(dc));
    float  fovea_duck = mix(1.0f, 0.55f, fovea * saturate(frame.draw));
    float  duck       = enemy_duck * fovea_duck * vis_mask;

    /* 7) Premultiplied composite (PSO: blendingEnabled=NO, writeMask=RGB). */
    float3 out_rgb = bg * (1.0f - hfx.a * duck) + hfx.rgb * duck;
    out_rgb = out_rgb * (1.0f - splat_a * duck) + emit * duck;

    return half4(half3(clamp(out_rgb, 0.0f, 65000.0f)), dst.a);
}

/* ============================================================================
 * 13. P6 Draw 2: vfx_quadref_vs / vfx_quadref_fs (A1 > 2.25 px Soft Sprites)
 * ============================================================================ */

struct VfxQuadRefVsOut {
    float4 pos   [[position]];
    float2 uv;
    float  age_u;
    float  alpha;
    uint   kind  [[flat]];
    uint   seed4 [[flat]];
};

vertex VfxQuadRefVsOut vfx_quadref_vs(
    constant VfxFrameGpu& frame     [[buffer(VFX_B_FRAME)]],
    device const Splat16* a1        [[buffer(VFX_B_A1)]],
    device const QuadRef* quad_refs [[buffer(VFX_B_QUAD_REFS)]],
    uint                  vid       [[vertex_id]],
    uint                  iid       [[instance_id]]
) {
    VfxQuadRefVsOut out;
    out.pos   = float4(0.0f, 0.0f, -2.0f, 1.0f);
    out.uv    = float2(0.0f);
    out.age_u = 0.0f;
    out.alpha = 0.0f;
    out.kind  = 0u;
    out.seed4 = 0u;

    uint a1_cap = vfx_effective_a1_cap(frame);
    QuadRef qr  = quad_refs[iid];
    if (qr.particle_idx >= a1_cap) return out;

    Splat16 sp  = a1[qr.particle_idx];
    uint meta   = sp.data.w;
    uint life_q = (meta >> 16u) & 0xFFu;
    if (life_q == 0u) return out;

    uint birth_tick = meta & 0xFFFFu;
    uint age_ticks  = (frame.tick - birth_tick) & 0xFFFFu;
    uint max_ticks  = life_q * VFX_SPLAT_LIFE_STEP_TICKS;
    if (age_ticks >= max_ticks) return out;

    float3 pos = vfx_unpack_splat16_pos(sp.data.xy);
    float4x4 vm = vfx_mat4_from_arr(frame.view_mat);
    float4x4 vp = vfx_mat4_from_arr(frame.view_proj);
    float3 right = float3(vm[0][0], vm[1][0], vm[2][0]);
    float3 up    = float3(vm[0][1], vm[1][1], vm[2][1]);

    float2 corner = float2((vid & 1u) ? 1.0f : -1.0f, (vid & 2u) ? 1.0f : -1.0f);
    float  r      = float(qr.size_alpha.x) * 1.45f;
    float3 wp     = pos + (right * corner.x + up * corner.y) * r;

    out.pos   = vp * float4(wp, 1.0f);
    out.uv    = corner;
    out.age_u = float(age_ticks) / float(max(max_ticks, 1u));
    out.alpha = saturate(float(qr.size_alpha.y));
    out.kind  = min((meta >> 24u) & 0x0Fu, 11u);
    out.seed4 = (meta >> 28u) & 0x0Fu;
    return out;
}

fragment half4 vfx_quadref_fs(
    VfxQuadRefVsOut       in        [[stage_in]],
    constant VfxFrameGpu& frame     [[buffer(VFX_B_FRAME)]],
    texture2d<half>       ramp_tex  [[texture(VFX_T_RAMP)]],
    sampler               lin_clamp [[sampler(VFX_S_LINEAR_CLAMP)]]
) {
    /* No discard_fragment(): multiply premul RGB and alpha cleanly to 0 outside unit disk. */
    float r2   = dot(in.uv, in.uv);
    float edge = saturate(1.0f - r2);
    float halo = edge * edge * edge;
    float core = exp(-r2 * 9.0f) * edge;

    uint   kind = min(in.kind, 11u);
    float3 col  = vfx_eval_a1_color(kind, in.age_u, in.seed4, frame.time, ramp_tex, lin_clamp);
    float3 rgb  = col * (0.55f * halo + 1.35f * core) * in.alpha;
    float  a    = saturate(halo * kVfxSplatKinds[kind].quad_alpha * in.alpha);

    return half4(half3(clamp(rgb, 0.0f, 64.0f)), half(a));
}
