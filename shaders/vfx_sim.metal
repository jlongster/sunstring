/*
 * bow v3 — VFX Pool Init & P0 Concurrent Compute Simulation (MSL 3.2)
 *
 * Implements all 18 canonical P0/init entry points from bow/shaders/vfx_common.h §4:
 *   vfx_init_pools, vfx_prepare, vfx_cluster_lights, vfx_step_ripples,
 *   vfx_death_plan, vfx_death_spawn,
 *   vfx_sim_a2, vfx_sim_a3, vfx_sim_a4, vfx_sim_a5,
 *   vfx_emit_p0, vfx_ribbon_prep, vfx_lightning_gen,
 *   vfx_sort_a3_bitonic, vfx_sort_a3_count, vfx_sort_a3_scan, vfx_sort_a3_scatter,
 *   vfx_finalize_inpass.
 *
 * Target: Apple M1 Pro (Apple7), Metal 3.2, SIMD32, 128 B cache lines.
 *   - NO 64-bit atomics, NO Onesweep / decoupled lookback, NO MTLAccelerationStructure.
 *   - ZERO 3-lane vectors in any buffer or threadgroup struct.
 *   - All [[buffer(N)]] indices <= 24.
 */

#include "vfx_common.h"
#include "vfx_fields.h"

/* ============================================================================
 * File-Local Constants & Bit-Packing Helpers
 * ============================================================================ */

constant float kPi            = 3.14159265358979323846f;
constant float kTwoPi         = 6.28318530717958647692f;
constant float kGravity       = 9.81f;
constant float kArrowGravity  = 14.5f; /* matches bow_core arrow ballistics (SYNTHESIS §7) */
constant float kLog2D2Min     = -6.11778738f; /* log2(0.12^2) */
constant float kLog2D2InvSpan = 1.0f / (18.04473495f - (-6.11778738f)); /* log2(520^2) - log2(0.12^2) */

constant uint  kA4SeedLeaves  = 8192u; /* ambient autumn leaves seeded in [2048, 10240) */
constant float kLeafMinX      = -95.0f;
constant float kLeafMaxX      =  95.0f;
constant float kLeafMinZ      = -100.0f;
constant float kLeafMaxZ      =  65.0f;

constant uint kEvtQuotas[VFX_EVT_KIND_COUNT] = {
    VFX_EVT_QUOTA_SPARK_BOUNCE,
    VFX_EVT_QUOTA_EMBER_SHATTER,
    VFX_EVT_QUOTA_FIREWORK,
    VFX_EVT_QUOTA_SPLASH_WATER
};

constant uint kEvtMaxDepth[VFX_EVT_KIND_COUNT] = { 2u, 2u, 2u, 1u };

/* Base death-bridge counts per horde archetype (0..4: Skitterer, Stalker, Manta, Bearer, Colossus) */
constant float kDeathBaseShard[5] = {   8.0f,  14.0f,  16.0f,  20.0f,   48.0f };
constant float kDeathBaseEmber[5] = { 180.0f, 280.0f, 340.0f, 520.0f, 1200.0f };
constant float kDeathBaseSpark[5] = {  16.0f,  24.0f,  28.0f,  40.0f,   72.0f };

/* Orrery L1 gimbal ring radii & tilts (SYNTHESIS §7) */
constant float kOrreryRingR[3]    = { VFX_ORRERY_R_RING, VFX_ORRERY_R_RING1, VFX_ORRERY_R_RING2 };
constant float kOrreryRingTilt[3] = { 28.0f * (kPi / 180.0f), -52.0f * (kPi / 180.0f), 74.0f * (kPi / 180.0f) };

static inline float3 vfx_safe_norm(float3 v, float3 fallback) {
    float l2 = dot(v, v);
    return (l2 > 1e-12f) ? (v * rsqrt(l2)) : fallback;
}

static inline void vfx_make_basis(float3 n, thread float3& t, thread float3& b) {
    float3 up = (fabs(n.y) < 0.92f) ? float3(0.0f, 1.0f, 0.0f) : float3(1.0f, 0.0f, 0.0f);
    t = vfx_safe_norm(cross(up, n), float3(1.0f, 0.0f, 0.0f));
    b = cross(n, t);
}

static inline float3 vfx_rand_unit_vec(uint h0, uint h1) {
    float z   = vfx_u01(h0) * 2.0f - 1.0f;
    float phi = vfx_u01(h1) * kTwoPi;
    float r   = sqrt(max(0.0f, 1.0f - z * z));
    return float3(r * cos(phi), z, r * sin(phi));
}

static inline float4 vfx_rand_quat(uint3 h) {
    float u1 = vfx_u01(h.x);
    float u2 = vfx_u01(h.y) * kTwoPi;
    float u3 = vfx_u01(h.z) * kTwoPi;
    float s1 = sqrt(max(0.0f, 1.0f - u1));
    float s2 = sqrt(max(0.0f, u1));
    return float4(s1 * sin(u2), s1 * cos(u2), s2 * sin(u3), s2 * cos(u3));
}

static inline float4 vfx_quat_conj(float4 q) {
    return float4(-q.x, -q.y, -q.z, q.w);
}

static inline float4 vfx_quat_integrate(float4 q, float3 omega, float dt) {
    float wlen = length(omega);
    if (wlen > 1e-5f && dt > 0.0f) {
        float ha = 0.5f * wlen * dt;
        float4 dq = float4(omega * (sin(ha) / wlen), cos(ha));
        q = vfx_quat_mul(dq, q);
        float ql = length(q);
        q = (ql > 1e-8f) ? (q / ql) : float4(0.0f, 0.0f, 0.0f, 1.0f);
    }
    return q;
}

static inline float vfx_pack_age(float age, float inv_life) {
    return as_type<float>(half2(half(age), half(inv_life)));
}

static inline float2 vfx_unpack_age(float w) {
    half2 h = as_type<half2>(w);
    return float2(float(h.x), float(h.y));
}

/* Spark32.stretch_meta: half stretch:16 | kind:4 | mat:4 | seed:8 */
static inline uint vfx_pack_spark_meta(float stretch, uint kind, uint mat, uint seed) {
    uint sh = uint(as_type<ushort>(half(stretch)));
    return sh | ((kind & 0xFu) << 16u) | ((mat & 0xFu) << 20u) | ((seed & 0xFFu) << 24u);
}

/* Puff48.meta: arch:4 | frame:8 | ramp:4 | flags:16 */
static inline uint vfx_pack_puff_meta(uint arch, uint frame_u8, uint ramp, uint flags) {
    return (arch & 0xFu) | ((frame_u8 & 0xFFu) << 4u) | ((ramp & 0xFu) << 12u) | ((flags & 0xFFFFu) << 16u);
}

/* MeshPart48.meta: arch:3 | cls:2 | sleep:1 | alive:1 | sh:1 | bnc:8 | seed:16 */
static inline uint vfx_pack_a4_meta(uint arch, uint cls, bool sleep, bool alive,
                                    bool sh, uint bnc, uint seed) {
    return (arch & 0x7u)
         | ((cls & 0x3u) << 3u)
         | ((sleep ? 1u : 0u) << 5u)
         | ((alive ? 1u : 0u) << 6u)
         | ((sh    ? 1u : 0u) << 7u)
         | ((min(bnc, 255u)) << 8u)
         | ((seed & 0xFFFFu) << 16u);
}

/* MeshDraw32.mat_fade: arch:4 | mat:4 | fade_u8:8 | flags:8 | seed:8 */
static inline uint vfx_pack_a4_mat_fade(uint arch, uint mat, float fade, uint flags, uint seed) {
    uint fu = uint(round(saturate(fade) * 255.0f));
    return (arch & 0xFu) | ((mat & 0xFu) << 4u) | ((fu & 0xFFu) << 8u)
         | ((flags & 0xFFu) << 16u) | ((seed & 0xFFu) << 24u);
}

/* Rotation-invariant log16(d^2) B2F sort key (0xFFFF reserved for dead/culled) */
static inline uint vfx_a3_sort_key(float3 pos, float3 cam_pos, uint slot) {
    float3 d = pos - cam_pos;
    float d2 = clamp(dot(d, d), VFX_NEAR_Z * VFX_NEAR_Z, VFX_FAR_Z * VFX_FAR_Z);
    float t  = saturate((log2(d2) - kLog2D2Min) * kLog2D2InvSpan);
    uint u16 = min(uint(round(t * 65534.0f)), 0xFFFEu);
    uint k16 = 0xFFFEu - u16;
    return (k16 << 16u) | (slot & 0xFFFFu);
}

/* 3-point piecewise-linear size curve */
static inline float vfx_eval_size_curve(constant const VfxEffectDesc& fx, float u) {
    float mt = clamp(fx.size_mid_t, 0.05f, 0.95f);
    if (u <= mt) {
        return mix(fx.size_birth, fx.size_mid, saturate(u / mt));
    }
    return mix(fx.size_mid, fx.size_death, saturate((u - mt) / (1.0f - mt)));
}

/* 4-stop RGBA8 color ramp */
static inline float4 vfx_eval_color_curve(constant const VfxEffectDesc& fx, float u) {
    float t = saturate(u) * 3.0f;
    if (t < 1.0f) return mix(vfx_unpack_rgba8(fx.col0), vfx_unpack_rgba8(fx.col1), t);
    if (t < 2.0f) return mix(vfx_unpack_rgba8(fx.col1), vfx_unpack_rgba8(fx.col2), t - 1.0f);
    return mix(vfx_unpack_rgba8(fx.col2), vfx_unpack_rgba8(fx.col3), t - 2.0f);
}

/* View-space sphere frustum test (RH camera looking down -Z) */
static inline bool vfx_sphere_in_frustum(float3 world_pos, float radius,
                                         float4x4 view_mat, constant CullUniforms& cull,
                                         constant VfxFrameGpu& frame,
                                         thread float& out_z_pos) {
    float3 vp = (view_mat * float4(world_pos, 1.0f)).xyz;
    float z = -vp.z;
    out_z_pos = z;
    float nz = (frame.near_z > 0.0f) ? frame.near_z : VFX_NEAR_Z;
    float fz = (frame.far_z  > nz)   ? frame.far_z  : VFX_FAR_Z;
    if (z + radius < nz || z - radius > fz) return false;
    float p00 = (cull.frustum.x > 0.0f) ? cull.frustum.x : fabs(frame.proj_mat[0]);
    float p11 = (cull.frustum.y > 0.0f) ? cull.frustum.y : fabs(frame.proj_mat[5]);
    float sx  = (cull.frustum.z > 0.0f) ? cull.frustum.z : sqrt(1.0f + p00 * p00);
    float sy  = (cull.frustum.w > 0.0f) ? cull.frustum.w : sqrt(1.0f + p11 * p11);
    if (fabs(vp.x) * p00 > z + radius * sx) return false;
    if (fabs(vp.y) * p11 > z + radius * sy) return false;
    return true;
}

/* Wang, Juttler, Zheng & Liu (2008) RMF double-reflection step */
static inline float3 vfx_rmf_step(float3 x0, float3 t0, float3 r0, float3 x1, float3 t1) {
    float3 v1 = x1 - x0;
    float c1 = dot(v1, v1);
    if (c1 < 1e-10f) return r0;
    float inv_c1 = 2.0f / c1;
    float3 rL = r0 - inv_c1 * dot(v1, r0) * v1;
    float3 tL = t0 - inv_c1 * dot(v1, t0) * v1;
    float3 v2 = t1 - tL;
    float c2 = dot(v2, v2);
    float3 r1 = (c2 > 1e-10f) ? (rL - (2.0f / c2) * dot(v2, rL) * v2) : rL;
    return vfx_safe_norm(r1, r0);
}

/* Point on one of the 3 Orrery gimbal rings */
static inline float3 vfx_orrery_ring_point(float3 center, uint ring_idx, float phi,
                                           float theta, float recoil_m) {
    uint ri = min(ring_idx, 2u);
    float r = max(1.8f, kOrreryRingR[ri] + recoil_m * (1.0f - 0.18f * float(ri)));
    float a = phi + theta;
    float3 p = float3(cos(a) * r, 0.0f, sin(a) * r);
    float tilt = kOrreryRingTilt[ri];
    float ct = cos(tilt), st = sin(tilt);
    /* Tilt around X, then gentle yaw stagger per ring */
    float3 pt = float3(p.x, p.y * ct - p.z * st, p.y * st + p.z * ct);
    float yaw = float(ri) * 1.04719755f;
    float cy = cos(yaw), sy = sin(yaw);
    return center + float3(pt.x * cy + pt.z * sy, pt.y, -pt.x * sy + pt.z * cy);
}

/* Inclined Lissajous/Keplerian orbit for the 12 Orrery L4 ribbons (R in [3.0, 7.2] m) */
static inline float3 vfx_orrery_ribbon_pos(uint idx, float t, float3 center,
                                           float core_scale, float recoil_m, float spin_mult) {
    float fi = float(idx);
    float frac = fi / float(VFX_A5_ORRERY_RIBBONS);
    float r_base = mix(3.0f, 7.2f, fract(frac * 1.61803399f + 0.13f));
    float r = max(2.2f, r_base * mix(0.85f, 1.0f, clamp(core_scale, 0.6f, 1.4f)) + recoil_m * 0.65f);
    /* Keplerian angular speed omega ~ r^-1.5 */
    float omega = (4.6f / pow(r_base, 1.25f)) * ((idx & 1u) != 0u ? -1.0f : 1.0f);
    float sm = clamp(spin_mult, 0.5f, 4.5f);
    float ph = t * omega * (0.75f + 0.25f * sm) + fi * 2.39996323f;
    /* Subtle Lissajous radial & vertical breathing */
    float r_mod = r * (1.0f + 0.08f * sin(ph * 2.0f + fi * 1.7f));
    float y_mod = r * 0.22f * sin(ph * 1.5f + fi * 0.9f);
    float3 p = float3(cos(ph) * r_mod, y_mod, sin(ph) * r_mod);
    float inc = mix(-1.18f, 1.18f, frac);
    float ci = cos(inc), si = sin(inc);
    float3 pi = float3(p.x, p.y * ci - p.z * si, p.y * si + p.z * ci);
    float node_yaw = fi * 0.52359878f + t * 0.08f;
    float cy = cos(node_yaw), sy = sin(node_yaw);
    return center + float3(pi.x * cy + pi.z * sy, pi.y, -pi.x * sy + pi.z * cy);
}

/* SIMD-coalesced, 3-layer-safe GPU->GPU event push (MUST be called uniformly across SIMD!) */
static inline void vfx_push_gpu_event(device GpuEvent* events,
                                      device VfxEventQuota* quotas,
                                      device atomic_uint* global_cnt,
                                      bool want, uint kind, uint depth, uint mat,
                                      uint count, float t_hit,
                                      float3 pos, float3 n, float3 vel, float energy,
                                      uint seed, uint lane) {
    uint k = min(kind, VFX_EVT_KIND_COUNT - 1u);
    bool ok = want && (count > 0u) && (depth < kEvtMaxDepth[k]);
    bool got_quota = false;
    for (uint qk = 0u; qk < VFX_EVT_KIND_COUNT; ++qk) {
        bool pred = ok && (k == qk);
        if (simd_any(pred)) {
            uint qcap = quotas[qk].quota;
            if (qcap == 0u) qcap = kEvtQuotas[qk];
            uint cur = atomic_load_explicit(&quotas[qk].count, memory_order_relaxed);
            bool allow = pred && (cur < qcap);
            uint qs = vfx_simd_append(&quotas[qk].count, allow, qcap, lane);
            if (qs != 0xFFFFFFFFu) got_quota = true;
        }
    }
    uint dst = vfx_simd_append(global_cnt, got_quota, VFX_MAX_GPU_EVENTS, lane);
    if (dst != 0xFFFFFFFFu) {
        GpuEvent ev;
        ev.pos_noct   = float4(pos, as_type<float>(vfx_pack_oct_snorm16(vfx_safe_norm(n, float3(0.0f, 1.0f, 0.0f)))));
        ev.vel_energy = half4(half3(clamp(vel, float3(-200.0f), float3(200.0f))), half(clamp(energy, 0.0f, 64.0f)));
        uint th_u8    = uint(round(saturate(t_hit) * 255.0f));
        ev.meta       = vfx_pack_evt_meta(k, depth, mat, min(count, 4095u), th_u8);
        ev.seed       = seed;
        events[dst]   = ev;
    }
}

/* Seed one Orrery L7 levitating rock (index 0..191) */
static inline MeshPart48 vfx_make_orrery_rock(uint i, float3 orr_c, uint salt) {
    uint3 h = vfx_pcg3d(uint3(i + 17u, 0x9E3779B9u, salt));
    uint3 h2 = vfx_pcg3d(uint3(h.x, h.y, 0xA5A5u));
    bool from_lintel = (i % 3u) == 0u;
    float y0 = from_lintel ? VFX_ARCH_CROWN_Y : 5.2f;
    float y1 = orr_c.y + 4.0f;
    float u  = vfx_u01(h.x);
    float y  = mix(y0, y1, u);
    float r0 = from_lintel ? mix(3.2f, 6.8f, vfx_u01(h.y)) : mix(6.5f, 13.5f, vfx_u01(h.y));
    float r1 = mix(3.0f, 7.8f, vfx_u01(h.z));
    float r  = mix(r0, r1, smoothstep(0.0f, 1.0f, u));
    float ang = vfx_u01(h2.x) * kTwoPi;
    float3 pos = float3(orr_c.x + cos(ang) * r, y, orr_c.z + sin(ang) * r);
    float scale = mix(0.08f, 0.34f, pow(vfx_u01(h2.y), 1.6f));
    uint arch = ((i & 3u) == 0u) ? VFX_MESH_OBSIDIAN : VFX_MESH_ROCK;
    float4 col = (arch == VFX_MESH_OBSIDIAN)
        ? float4(0.03f, 0.032f, 0.048f, 1.0f)
        : float4(mix(0.20f, 0.34f, vfx_u01(h2.z)),
                 mix(0.18f, 0.29f, vfx_u01(h2.z)),
                 mix(0.16f, 0.25f, vfx_u01(h2.z)), 1.0f);
    float3 omega = (vfx_rand_unit_vec(h.y, h2.z)) * mix(0.35f, 1.6f, vfx_u01(h.z));
    float heat = (arch == VFX_MESH_OBSIDIAN) ? mix(0.08f, 0.35f, u) : 0.0f;

    MeshPart48 mp;
    mp.pos_age      = float4(pos, vfx_pack_age(u * 12.0f, 1.0f / 12.0f));
    mp.vel_scale    = half4(0.0h, half(mix(0.55f, 1.35f, vfx_u01(h2.x))), 0.0h, half(scale));
    mp.omega_heat   = half4(half3(omega), half(heat));
    mp.quat_snorm16 = vfx_pack_quat_snorm16(vfx_rand_quat(h2));
    mp.rgba8        = vfx_pack_rgba8(col);
    mp.meta         = vfx_pack_a4_meta(arch, VFX_A4_CLS_ORRERY, false, true,
                                       scale >= 0.15f, 0u, h.x & 0xFFFFu);
    return mp;
}

/* Seed one ambient autumn leaf */
static inline MeshPart48 vfx_make_autumn_leaf(uint idx, uint salt, float water_y,
                                              texture2d<float> height_tex, sampler lin_clamp,
                                              bool spawn_high) {
    uint3 h  = vfx_pcg3d(uint3(idx + 101u, salt, 0x517CC1B7u));
    uint3 h2 = vfx_pcg3d(uint3(h.z, h.x, 0x27D4EB2Du));
    float x = mix(kLeafMinX, kLeafMaxX, vfx_u01(h.x));
    float z = mix(kLeafMinZ, kLeafMaxZ, vfx_u01(h.y));
    float th = max(vfx_sample_height(float2(x, z), height_tex, lin_clamp), water_y);
    float y = th + (spawn_high ? mix(10.0f, 24.0f, vfx_u01(h.z)) : mix(1.0f, 22.0f, vfx_u01(h.z)));
    float scale = mix(0.055f, 0.135f, vfx_u01(h2.x));
    float pal = vfx_u01(h2.y);
    float3 rgb;
    if (pal < 0.35f)      rgb = mix(float3(0.72f, 0.42f, 0.06f), float3(0.88f, 0.62f, 0.10f), pal / 0.35f);
    else if (pal < 0.72f) rgb = mix(float3(0.68f, 0.22f, 0.05f), float3(0.82f, 0.36f, 0.07f), (pal - 0.35f) / 0.37f);
    else                  rgb = mix(float3(0.46f, 0.10f, 0.05f), float3(0.62f, 0.18f, 0.06f), (pal - 0.72f) / 0.28f);
    float life = mix(18.0f, 36.0f, vfx_u01(h2.z));
    float3 omega = vfx_rand_unit_vec(h.x, h2.z) * mix(0.8f, 3.2f, vfx_u01(h2.y));

    MeshPart48 mp;
    mp.pos_age      = float4(x, y, z, vfx_pack_age(spawn_high ? 0.0f : (vfx_u01(h.z) * life * 0.5f), 1.0f / life));
    mp.vel_scale    = half4(half(vfx_u01(h2.x) - 0.5f), -0.6h, half(vfx_u01(h2.y) - 0.5f), half(scale));
    mp.omega_heat   = half4(half3(omega), 0.0h);
    mp.quat_snorm16 = vfx_pack_quat_snorm16(vfx_rand_quat(h2));
    mp.rgba8        = vfx_pack_rgba8(float4(rgb, 1.0f));
    mp.meta         = vfx_pack_a4_meta(VFX_MESH_LEAF, VFX_A4_CLS_LEAF, false, true,
                                       false, 0u, h.x & 0xFFFFu);
    return mp;
}

/* Compute strip (node_base, cap) for A5 strip index 0..863 */
static inline uint2 vfx_a5_strip_layout(uint i) {
    if (i < VFX_A5_STRIPS_32_BASE) {
        return uint2(i * 64u, 64u);
    }
    if (i < VFX_A5_STRIPS_16_BASE) {
        return uint2(VFX_A5_STRIPS_64_COUNT * 64u + (i - VFX_A5_STRIPS_32_BASE) * 32u, 32u);
    }
    return uint2(VFX_A5_STRIPS_64_COUNT * 64u + VFX_A5_STRIPS_32_COUNT * 32u
                 + (i - VFX_A5_STRIPS_16_BASE) * 16u, 16u);
}

/* Binary search over a single component of inclusive uint4 prefix sum death_pfx[0..n-1] */
static inline uint vfx_bsearch_death_pfx(device const uint4* pfx, uint n, uint comp, uint k) {
    uint lo = 0u;
    uint hi = n;
    while (lo < hi) {
        uint mid = (lo + hi) >> 1u;
        uint v = pfx[mid][comp];
        if (k < v) hi = mid;
        else       lo = mid + 1u;
    }
    return lo;
}

/* Compute desired (shard, ember, spark) + weight for one BowDeathEvent */
static inline float4 vfx_death_desired(BowDeathEvent ev, float3 cam_pos, float3 cam_fwd,
                                       thread bool& out_crosshair) {
    uint cause = vfx_death_cause(ev.meta);
    out_crosshair = false;
    if (cause == 11u) return float4(0.0f); /* DEATH_CAUSE_CLEAR */

    uint arch = min(vfx_death_arch(ev.meta), 4u);
    uint wq   = vfx_death_weight_q(ev.meta);
    float w_norm = (wq > 0u) ? clamp(float(wq) * (1.0f / 256.0f), 0.25f, 4.0f) : 1.0f;
    half2 ze = as_type<half2>(ev.imp_z_e_f16);
    float energy = clamp(float(ze.y), 0.35f, 3.0f);

    float3 to_e = float3(ev.px, ev.py, ev.pz) - cam_pos;
    float dist = length(to_e);
    float3 dir = (dist > 1e-3f) ? (to_e / dist) : cam_fwd;
    float aim_dot = dot(dir, cam_fwd);
    out_crosshair = (aim_dot > 0.96f && dist < 120.0f);

    float dist_w = clamp(1.25f - dist * (0.75f / 180.0f), 0.35f, 1.25f);
    float aim_w  = out_crosshair ? 1.85f : 1.0f;
    float mult   = w_norm * (0.65f + 0.35f * energy) * dist_w * aim_w;

    return float4(kDeathBaseShard[arch] * mult,
                  kDeathBaseEmber[arch] * mult,
                  kDeathBaseSpark[arch] * mult,
                  max(float(wq), 1.0f) * aim_w);
}

/* Sample an emitter shape offset + outward direction */
static inline void vfx_sample_shape(uint shape_kind, bool shell, float r0, float r1,
                                    float cmd_radius, float spread_rad, float3 normal,
                                    float3 p0, float3 p1, uint3 h0, uint3 h1,
                                    thread float3& out_off, thread float3& out_dir) {
    float3 n = vfx_safe_norm(normal, float3(0.0f, 1.0f, 0.0f));
    float3 t, b;
    vfx_make_basis(n, t, b);

    float rad = max(cmd_radius, r0);
    float u0 = vfx_u01(h0.x);
    float u1 = vfx_u01(h0.y);
    float u2 = vfx_u01(h0.z);
    float u3 = vfx_u01(h1.x);

    out_off = float3(0.0f);
    out_dir = n;

    switch (shape_kind) {
        case VFX_SHAPE_SPHERE: {
            float3 d = vfx_rand_unit_vec(h0.x, h0.y);
            float rr = shell ? rad : (rad * pow(u2, 1.0f / 3.0f));
            out_off = d * rr;
            out_dir = d;
            break;
        }
        case VFX_SHAPE_HEMISPHERE: {
            float3 d = vfx_rand_unit_vec(h0.x, h0.y);
            if (dot(d, n) < 0.0f) d = -d;
            float rr = shell ? rad : (rad * pow(u2, 1.0f / 3.0f));
            out_off = d * rr;
            out_dir = d;
            break;
        }
        case VFX_SHAPE_CONE: {
            float phi = u0 * kTwoPi;
            float rr  = (shell ? 1.0f : sqrt(u1)) * rad;
            out_off = (t * cos(phi) + b * sin(phi)) * rr;
            float ang = clamp(spread_rad, 0.0f, kPi);
            float cos_a = mix(cos(ang), 1.0f, u2);
            float sin_a = sqrt(max(0.0f, 1.0f - cos_a * cos_a));
            float p2 = u3 * kTwoPi;
            out_dir = vfx_safe_norm(n * cos_a + (t * cos(p2) + b * sin(p2)) * sin_a, n);
            return;
        }
        case VFX_SHAPE_RING: {
            float phi = u0 * kTwoPi;
            float3 rd = t * cos(phi) + b * sin(phi);
            float rr = (r1 > r0 && !shell) ? mix(r0, r1, u1) : rad;
            out_off = rd * rr;
            out_dir = rd;
            break;
        }
        case VFX_SHAPE_DISK: {
            float phi = u0 * kTwoPi;
            float rr  = (shell ? 1.0f : sqrt(u1)) * rad;
            out_off = (t * cos(phi) + b * sin(phi)) * rr;
            out_dir = n;
            break;
        }
        case VFX_SHAPE_SEGMENT: {
            float3 seg = p1 - p0;
            out_off = seg * (u0 - 0.5f);
            float phi = u1 * kTwoPi;
            out_off += (t * cos(phi) + b * sin(phi)) * (rad * (shell ? 1.0f : sqrt(u2)));
            out_dir = n;
            break;
        }
        case VFX_SHAPE_BOX: {
            float3 ext = float3(max(rad, 0.01f), max(r1 > 0.0f ? r1 : rad, 0.01f), max(rad, 0.01f));
            float3 q = float3(u0, u1, u2) * 2.0f - 1.0f;
            if (shell) {
                uint face = h1.y % 3u;
                q[face] = (q[face] >= 0.0f) ? 1.0f : -1.0f;
            }
            out_off = t * (q.x * ext.x) + n * (q.y * ext.y) + b * (q.z * ext.z);
            out_dir = n;
            break;
        }
        case VFX_SHAPE_TORUS: {
            float major = max(rad, 0.05f);
            float minor = max(r1, major * 0.15f);
            float phi = u0 * kTwoPi;
            float th  = u1 * kTwoPi;
            float mr  = shell ? minor : (minor * sqrt(u2));
            float3 rd = t * cos(phi) + b * sin(phi);
            out_off = rd * (major + mr * cos(th)) + n * (mr * sin(th));
            out_dir = vfx_safe_norm(rd * cos(th) + n * sin(th), rd);
            break;
        }
        default: /* VFX_SHAPE_POINT */
            break;
    }

    /* Apply cone spread around out_dir when spread_rad > 0 */
    if (spread_rad > 1e-4f) {
        float3 dt, db;
        vfx_make_basis(out_dir, dt, db);
        float ang = clamp(spread_rad, 0.0f, kPi);
        float cos_a = mix(cos(ang), 1.0f, vfx_u01(h1.y));
        float sin_a = sqrt(max(0.0f, 1.0f - cos_a * cos_a));
        float phi   = vfx_u01(h1.z) * kTwoPi;
        out_dir = vfx_safe_norm(out_dir * cos_a + (dt * cos(phi) + db * sin(phi)) * sin_a, out_dir);
    }
}

/* ============================================================================
 * 1. vfx_init_pools (one-time / reset 1D grid-stride init)
 * ============================================================================ */

kernel void vfx_init_pools(
    constant VfxFrameGpu&     frame      [[buffer(VFX_B_FRAME)]],
    device PoolCtrl*          ctrls      [[buffer(VFX_B_CTRLS)]],
    device VfxIndirectTable*  indirect   [[buffer(VFX_B_INDIRECT)]],
    device VfxEventQuota*     evt_quotas [[buffer(VFX_B_EVT_QUOTAS)]],
    device Splat16*           a1         [[buffer(VFX_B_A1)]],
    device RibbonHdr64*       a5_hdrs    [[buffer(VFX_B_A5_HDRS)]],
    device RibbonNode32*      a5_nodes   [[buffer(VFX_B_A5_NODES)]],
    device uint*              a3_dead    [[buffer(VFX_B_A3_DEAD)]],
    device MeshPart48*        a4         [[buffer(VFX_B_A4)]],
    device BoltDesc64*        a5_bolts   [[buffer(VFX_B_AUX)]],
    texture2d<float>          height_tex [[texture(VFX_T_HEIGHT)]],
    sampler                   lin_clamp  [[sampler(VFX_S_LINEAR_CLAMP)]],
    uint                      gid        [[thread_position_in_grid]],
    uint                      grid_size  [[threads_per_grid]])
{
    uint stride = max(grid_size, 1u);
    uint a1_cap = clamp(frame.a1_cap > 0u ? frame.a1_cap : VFX_A1_CAP, 2u, VFX_A1_MAX_CAP);
    uint a1_half = a1_cap >> 1u;
    float3 orr_c = float3(
        (frame.orrery_cy != 0.0f) ? frame.orrery_cx : VFX_ORRERY_CX,
        (frame.orrery_cy != 0.0f) ? frame.orrery_cy : VFX_ORRERY_CY,
        (frame.orrery_cy != 0.0f) ? frame.orrery_cz : VFX_ORRERY_CZ
    );

    /* PoolCtrl[0..7] */
    for (uint i = gid; i < VFX_CTRL_COUNT; i += stride) {
        atomic_store_explicit(&ctrls[i].alive_out, 0u, memory_order_relaxed);
        atomic_store_explicit(&ctrls[i].dead_count, (i == VFX_CTRL_A3) ? VFX_A3_CAP : 0u, memory_order_relaxed);
        atomic_store_explicit(&ctrls[i].vis_count, 0u, memory_order_relaxed);
        atomic_store_explicit(&ctrls[i].gpu_spawn_req, 0u, memory_order_relaxed);
        ctrls[i].alive_in   = 0u;
        ctrls[i].emit_count = 0u;
        ctrls[i].dead_base  = 0u;
        ctrls[i].sim_count  = 0u;
        ctrls[i].ring_head  = 0u;
        ctrls[i].ring_tail  = 0u;
        ctrls[i].ping       = 0u;
        uint cap = 0u;
        switch (i) {
            case VFX_CTRL_A1_AMB:   cap = a1_half; break;
            case VFX_CTRL_A1_BURST: cap = a1_cap - a1_half; break;
            case VFX_CTRL_A2:       cap = VFX_A2_CAP; break;
            case VFX_CTRL_A3:       cap = VFX_A3_CAP; break;
            case VFX_CTRL_A4:       cap = VFX_A4_DEBRIS_CAP; break;
            case VFX_CTRL_A5_STRIP: cap = VFX_A5_STRIPS; break;
            case VFX_CTRL_A5_BOLT:  cap = VFX_A5_BOLTS; break;
            default:                cap = VFX_MAX_GPU_EVENTS; break;
        }
        ctrls[i].capacity = cap;
    }

    /* Indirect table */
    if (gid == 0u) {
        indirect->a2_draw        = { 4u, 0u, 0u, 0u };
        indirect->a3_draw        = { 8u, 0u, 0u, 0u };
        indirect->a5_ribbon_draw = { 6u, 0u, 0u, 0u };
        indirect->a5_bolt_draw   = { 4u, 0u, 0u, 0u };
        for (uint b = 0u; b < VFX_A4_BUCKET_COUNT; ++b) {
            indirect->a4_draw[b] = { 0u, 0u, 0u, 0, vfx_a4_bucket_base(b) };
            atomic_store_explicit(&indirect->a4_counts[b], 0u, memory_order_relaxed);
        }
        for (uint a = 0u; a < VFX_A4_ARCH_COUNT; ++a) {
            indirect->a4_shadow[a] = { 0u, 0u, 0u, 0, a * VFX_A4_SHADOW_BUCKET_CAP };
            atomic_store_explicit(&indirect->a4_sh_counts[a], 0u, memory_order_relaxed);
        }
        indirect->disp_emit_p0     = { 0u, 1u, 1u };
        indirect->disp_death       = { 0u, 1u, 1u };
        indirect->disp_emit_a1_cpu = { 0u, 1u, 1u };
        indirect->disp_emit_a1_gpu = { 0u, 1u, 1u };
        indirect->disp_sim_a2      = { 0u, 1u, 1u };
        indirect->disp_sim_a3      = { 0u, 1u, 1u };
    }

    /* Event quotas */
    for (uint i = gid; i < VFX_EVT_KIND_COUNT; i += stride) {
        atomic_store_explicit(&evt_quotas[i].count, 0u, memory_order_relaxed);
        evt_quotas[i].quota = kEvtQuotas[i];
    }

    /* Clear A1 (life_q = 0 => dead) */
    for (uint i = gid; i < a1_cap; i += stride) {
        a1[i].data = uint4(0u);
    }

    /* A3 dead-list: popping from top yields 0, 1, 2, ... */
    for (uint i = gid; i < VFX_A3_CAP; i += stride) {
        a3_dead[i] = (VFX_A3_CAP - 1u) - i;
    }

    /* A4 partitioned pool */
    for (uint i = gid; i < VFX_A4_CAP; i += stride) {
        if (i < VFX_A4_ORRERY_ROCKS) {
            a4[i] = vfx_make_orrery_rock(i, orr_c, 1u);
        } else if (i >= VFX_A4_LEAF_BASE && i < VFX_A4_LEAF_BASE + kA4SeedLeaves) {
            a4[i] = vfx_make_autumn_leaf(i - VFX_A4_LEAF_BASE, 1u, frame.water_y,
                                         height_tex, lin_clamp, false);
        } else {
            MeshPart48 dead;
            dead.pos_age      = float4(0.0f);
            dead.vel_scale    = half4(0.0h);
            dead.omega_heat   = half4(0.0h);
            dead.quat_snorm16 = short4(0, 0, 0, 32767);
            dead.rgba8        = 0u;
            dead.meta         = 0u;
            a4[i] = dead;
        }
    }

    /* A5 ribbon headers + pre-seeded 12 Orrery L4 orbiting ribbons */
    for (uint i = gid; i < VFX_A5_STRIPS; i += stride) {
        uint2 bc = vfx_a5_strip_layout(i);
        uint base = bc.x;
        uint cap  = bc.y;
        RibbonHdr64 hdr;
        if (i < VFX_A5_ORRERY_RIBBONS) {
            const float node_life = 2.4f;
            const float step_dt   = 0.035f;
            const uint  seed_cnt  = 64u;
            float t_now = frame.time;
            float arc = 0.0f;
            float3 prev_p = vfx_orrery_ribbon_pos(i, t_now - float(seed_cnt - 1u) * step_dt,
                                                  orr_c, 1.0f, 0.0f, 1.0f);
            float3 next_p = vfx_orrery_ribbon_pos(i, t_now - float(seed_cnt - 2u) * step_dt,
                                                  orr_c, 1.0f, 0.0f, 1.0f);
            float3 prev_t = vfx_safe_norm(next_p - prev_p, float3(1.0f, 0.0f, 0.0f));
            float3 prev_r, dummy_b;
            vfx_make_basis(prev_t, prev_r, dummy_b);

            bool is_gold = (i % 3u) == 0u;
            uint tint = is_gold
                ? vfx_pack_rgba8(float4(1.0f, 0.72f, 0.28f, 1.0f))
                : vfx_pack_rgba8(float4(1.00f, 0.18f, 0.06f, 1.0f));
            float hw = mix(0.08f, 0.16f, float(i % 4u) / 3.0f);

            for (uint k = 0u; k < seed_cnt; ++k) {
                float tk = t_now - float(seed_cnt - 1u - k) * step_dt;
                float3 pk = vfx_orrery_ribbon_pos(i, tk, orr_c, 1.0f, 0.0f, 1.0f);
                float3 tk_dir = prev_t;
                if (k > 0u) {
                    float3 dp = pk - prev_p;
                    float dl = length(dp);
                    arc += dl;
                    if (dl > 1e-4f) tk_dir = dp / dl;
                    prev_r = vfx_rmf_step(prev_p, prev_t, prev_r, pk, tk_dir);
                }
                RibbonNode32 nd;
                nd.pos_arc    = float4(pk, arc);
                nd.spawn_t    = tk;
                nd.w_energy   = as_type<uint>(half2(half(hw), half(1.35f)));
                nd.rmf_oct    = vfx_pack_oct_snorm16(prev_r);
                nd.tint_rgba8 = tint;
                a5_nodes[base + k] = nd;
                prev_p = pk;
                prev_t = tk_dir;
            }
            hdr.head_cnt_base_capkind = uint4(seed_cnt - 1u, seed_cnt, base, cap | (1u << 16u));
            hdr.owner_state           = uint2(0xFFFFFF00u | i, VFX_RIBBON_EMIT);
            hdr.life_minstep          = float2(node_life, 0.22f);
            hdr.prev_pos_arc          = float4(prev_p, arc);
            hdr.prev_tan_t            = float4(prev_t, t_now);
        } else {
            hdr.head_cnt_base_capkind = uint4(0u, 0u, base, cap);
            hdr.owner_state           = uint2(0u, VFX_RIBBON_FREE);
            hdr.life_minstep          = float2(0.5f, 0.15f);
            hdr.prev_pos_arc          = float4(0.0f);
            hdr.prev_tan_t            = float4(0.0f, 0.0f, 1.0f, 0.0f);
        }
        a5_hdrs[i] = hdr;
    }

    /* A5 bolts */
    for (uint i = gid; i < VFX_A5_BOLTS; i += stride) {
        BoltDesc64 b;
        b.p0_w      = float4(0.0f);
        b.p1_jit    = float4(0.0f);
        b.halo_core = float4(0.0f);
        b.seed_lvl  = uint2(0u, 0u);
        b.age_fork  = float2(0.0f);
        a5_bolts[i] = b;
    }
}

/* ============================================================================
 * 2. vfx_prepare (1 TG x 256)
 * ============================================================================ */

kernel void vfx_prepare(
    constant VfxFrameGpu&     frame      [[buffer(VFX_B_FRAME)]],
    device const VfxBatch*    batch      [[buffer(VFX_B_BATCH)]],
    constant VfxEffectDesc*   effects    [[buffer(VFX_B_EFFECTS)]],
    device PoolCtrl*          ctrls      [[buffer(VFX_B_CTRLS)]],
    device VfxIndirectTable*  indirect   [[buffer(VFX_B_INDIRECT)]],
    device VfxEmitPlan*       emit_plan  [[buffer(VFX_B_EMIT_PLAN)]],
    device VfxEventQuota*     evt_quotas [[buffer(VFX_B_EVT_QUOTAS)]],
    device VfxDeathPlan*      death_plan [[buffer(VFX_B_DEATH_PLAN)]],
    device BucketCounters*    quad_cnts  [[buffer(VFX_B_QUAD_CNTS)]],
    device VfxStats*          stats      [[buffer(VFX_B_STATS)]],
    uint                      tid        [[thread_index_in_threadgroup]],
    uint                      lane       [[thread_index_in_simdgroup]],
    uint                      sg_id      [[simdgroup_index_in_threadgroup]])
{
    threadgroup uint4 tg_sum0[8]; /* a1_amb, a1_burst, a2, a3 */
    threadgroup uint2 tg_sum1[8]; /* a4, a5 */

    uint cmd_count = min(batch->header.cmd_count, VFX_MAX_CMDS);
    uint4 loc0 = uint4(0u);
    uint2 loc1 = uint2(0u);

    for (uint i = tid; i < cmd_count; i += 256u) {
        VfxEmitterCmd cmd = batch->cmds[i];
        uint cnt = cmd.count;
        if (cnt == 0u) continue;
        uint fx_id = min(vfx_cmd_effect_id(cmd.meta), VFX_MAX_EFFECTS - 1u);
        uint flags = effects[fx_id].flags;
        if ((flags & VFX_EF_NO_SPAWN) != 0u) continue;
        uint pool = effects[fx_id].pool_id;
        if (pool == VFX_POOL_A1) {
            uint prio = vfx_cmd_prio(cmd.meta);
            if (prio == VFX_PRIO_AMBIENT || fx_id == VFX_FX_AMBIENT_POLLEN || fx_id == VFX_FX_ORRERY_EMBER) {
                loc0.x += cnt;
            } else {
                loc0.y += cnt;
            }
        } else if (pool == VFX_POOL_A2) {
            loc0.z += cnt;
        } else if (pool == VFX_POOL_A3) {
            loc0.w += cnt;
        } else if (pool == VFX_POOL_A4) {
            loc1.x += cnt;
        } else if (pool == VFX_POOL_A5) {
            loc1.y += cnt;
        }
    }

    loc0 = uint4(simd_sum(loc0.x), simd_sum(loc0.y), simd_sum(loc0.z), simd_sum(loc0.w));
    loc1 = uint2(simd_sum(loc1.x), simd_sum(loc1.y));
    if (lane == 0u && sg_id < 8u) {
        tg_sum0[sg_id] = loc0;
        tg_sum1[sg_id] = loc1;
    }

    if (tid < VFX_A4_BUCKET_COUNT) {
        atomic_store_explicit(&indirect->a4_counts[tid], 0u, memory_order_relaxed);
    }
    if (tid < VFX_A4_ARCH_COUNT) {
        atomic_store_explicit(&indirect->a4_sh_counts[tid], 0u, memory_order_relaxed);
    }
    if (tid < VFX_EVT_KIND_COUNT) {
        atomic_store_explicit(&evt_quotas[tid].count, 0u, memory_order_relaxed);
        evt_quotas[tid].quota = kEvtQuotas[tid];
    }

    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (tid == 0u) {
        uint4 s0 = uint4(0u);
        uint2 s1 = uint2(0u);
        for (uint s = 0u; s < 8u; ++s) {
            s0 += tg_sum0[s];
            s1 += tg_sum1[s];
        }

        uint raw_cpu = (cmd_count > 0u) ? batch->cmd_prefix[cmd_count - 1u] : 0u;
        uint cpu_total = min(raw_cpu, VFX_MAX_CPU_SPAWN);
        bool paused = (batch->header.flags & VFX_HDR_PAUSED) != 0u;
        if (paused) cpu_total = 0u;

        /* Latch A2 & A3 alive_in from previous frame's alive_out */
        uint a2_in = min(atomic_load_explicit(&ctrls[VFX_CTRL_A2].alive_out, memory_order_relaxed), VFX_A2_CAP);
        uint a3_in = min(atomic_load_explicit(&ctrls[VFX_CTRL_A3].alive_out, memory_order_relaxed), VFX_A3_CAP);
        uint a3_dead = min(atomic_load_explicit(&ctrls[VFX_CTRL_A3].dead_count, memory_order_relaxed), VFX_A3_CAP);

        /* Reset per-frame atomic counters while preserving A1/A4 ring_head and A3 dead_count */
        uint a1_cap = clamp(frame.a1_cap > 0u ? frame.a1_cap : VFX_A1_CAP, 2u, VFX_A1_MAX_CAP);
        uint a1_half = a1_cap >> 1u;
        ctrls[VFX_CTRL_A1_AMB].capacity   = a1_half;
        ctrls[VFX_CTRL_A1_BURST].capacity = a1_cap - a1_half;
        atomic_store_explicit(&ctrls[VFX_CTRL_A1_AMB].alive_out, 0u, memory_order_relaxed);
        atomic_store_explicit(&ctrls[VFX_CTRL_A1_AMB].vis_count, 0u, memory_order_relaxed);
        atomic_store_explicit(&ctrls[VFX_CTRL_A1_AMB].gpu_spawn_req, 0u, memory_order_relaxed);
        atomic_store_explicit(&ctrls[VFX_CTRL_A1_BURST].alive_out, 0u, memory_order_relaxed);
        atomic_store_explicit(&ctrls[VFX_CTRL_A1_BURST].vis_count, 0u, memory_order_relaxed);
        atomic_store_explicit(&ctrls[VFX_CTRL_A1_BURST].gpu_spawn_req, 0u, memory_order_relaxed);

        ctrls[VFX_CTRL_A2].alive_in   = a2_in;
        ctrls[VFX_CTRL_A2].sim_count  = a2_in;
        ctrls[VFX_CTRL_A2].emit_count = s0.z;
        ctrls[VFX_CTRL_A2].ping      ^= 1u;
        atomic_store_explicit(&ctrls[VFX_CTRL_A2].alive_out, 0u, memory_order_relaxed);
        atomic_store_explicit(&ctrls[VFX_CTRL_A2].vis_count, 0u, memory_order_relaxed);
        atomic_store_explicit(&ctrls[VFX_CTRL_A2].gpu_spawn_req, 0u, memory_order_relaxed);

        ctrls[VFX_CTRL_A3].alive_in   = a3_in;
        ctrls[VFX_CTRL_A3].sim_count  = a3_in;
        ctrls[VFX_CTRL_A3].emit_count = s0.w;
        ctrls[VFX_CTRL_A3].dead_base  = a3_dead;
        ctrls[VFX_CTRL_A3].ping      ^= 1u;
        atomic_store_explicit(&ctrls[VFX_CTRL_A3].dead_count, a3_dead, memory_order_relaxed);
        atomic_store_explicit(&ctrls[VFX_CTRL_A3].alive_out, 0u, memory_order_relaxed);
        atomic_store_explicit(&ctrls[VFX_CTRL_A3].vis_count, 0u, memory_order_relaxed);
        atomic_store_explicit(&ctrls[VFX_CTRL_A3].gpu_spawn_req, 0u, memory_order_relaxed);

        ctrls[VFX_CTRL_A4].emit_count = s1.x;
        ctrls[VFX_CTRL_A4].ring_head &= (VFX_A4_DEBRIS_CAP - 1u);
        atomic_store_explicit(&ctrls[VFX_CTRL_A4].alive_out, 0u, memory_order_relaxed);
        atomic_store_explicit(&ctrls[VFX_CTRL_A4].vis_count, 0u, memory_order_relaxed);
        atomic_store_explicit(&ctrls[VFX_CTRL_A4].gpu_spawn_req, 0u, memory_order_relaxed);

        atomic_store_explicit(&ctrls[VFX_CTRL_A5_STRIP].alive_out, 0u, memory_order_relaxed);
        atomic_store_explicit(&ctrls[VFX_CTRL_A5_STRIP].vis_count, 0u, memory_order_relaxed);
        atomic_store_explicit(&ctrls[VFX_CTRL_A5_BOLT].alive_out, 0u, memory_order_relaxed);
        atomic_store_explicit(&ctrls[VFX_CTRL_A5_BOLT].vis_count, 0u, memory_order_relaxed);

        atomic_store_explicit(&ctrls[VFX_CTRL_EVENTS].alive_out, 0u, memory_order_relaxed);
        atomic_store_explicit(&ctrls[VFX_CTRL_EVENTS].vis_count, 0u, memory_order_relaxed);
        atomic_store_explicit(&ctrls[VFX_CTRL_EVENTS].gpu_spawn_req, 0u, memory_order_relaxed);

        /* Emit plan (A1 ring_head is advanced by vfx_death_plan then P3 vfx_prepare_emit_a1) */
        emit_plan->cpu_total      = cpu_total;
        emit_plan->gpu_total      = 0u;
        emit_plan->a1_amb_base    = ctrls[VFX_CTRL_A1_AMB].ring_head;
        emit_plan->a1_amb_count   = s0.x;
        emit_plan->a1_burst_base  = ctrls[VFX_CTRL_A1_BURST].ring_head;
        emit_plan->a1_burst_count = s0.y;
        emit_plan->a1_gpu_base    = 0u;
        emit_plan->a1_gpu_count   = 0u;
        emit_plan->a2_emit_count  = s0.z;
        emit_plan->a3_emit_count  = min(s0.w, a3_dead);
        emit_plan->a4_emit_count  = s1.x;
        emit_plan->a5_emit_count  = s1.y;
        emit_plan->evt_count      = 0u;
        emit_plan->dropped        = (raw_cpu > cpu_total && !paused) ? (raw_cpu - cpu_total) : 0u;
        emit_plan->pad0           = 0u;
        emit_plan->pad1           = 0u;

        /* Indirect dispatch args (TG size 256) */
        uint p0_req = s0.z + s0.w + s1.x;
        indirect->disp_sim_a2      = { (a2_in + 255u) >> 8u, 1u, 1u };
        indirect->disp_sim_a3      = { (a3_in + 255u) >> 8u, 1u, 1u };
        indirect->disp_emit_p0     = { (p0_req > 0u && cpu_total > 0u) ? ((cpu_total + 255u) >> 8u) : 0u, 1u, 1u };
        indirect->disp_death       = { 0u, 1u, 1u };
        indirect->disp_emit_a1_cpu = { 0u, 1u, 1u };
        indirect->disp_emit_a1_gpu = { 0u, 1u, 1u };

        /* Clear death plan (overwritten by vfx_death_plan when active) */
        death_plan->event_count  = 0u;
        death_plan->total_weight = 0u;
        death_plan->shard_total  = 0u;
        death_plan->ember_total  = 0u;
        death_plan->spark_total  = 0u;
        death_plan->shard_base   = 0u;
        death_plan->ember_base   = 0u;
        death_plan->spark_base   = 0u;

        /* Reset P3/P6 QuadRef counters */
        quad_cnts->vertex_count  = 4u;
        quad_cnts->vertex_start  = 0u;
        quad_cnts->base_instance = 0u;
        atomic_store_explicit(&quad_cnts->instance_count, 0u, memory_order_relaxed);
        atomic_store_explicit(&quad_cnts->area_256px,     0u, memory_order_relaxed);
        atomic_store_explicit(&quad_cnts->splat_count,    0u, memory_order_relaxed);
        atomic_store_explicit(&quad_cnts->culled_count,   0u, memory_order_relaxed);
        atomic_store_explicit(&quad_cnts->overflow_count, 0u, memory_order_relaxed);

        /* Reset per-slot telemetry */
        stats->active_a1     = 0u;
        stats->active_a2     = 0u;
        stats->active_a3     = 0u;
        stats->active_a4     = 0u;
        stats->active_a5     = 0u;
        stats->spawned_cpu   = 0u;
        stats->spawned_gpu   = 0u;
        stats->dropped       = emit_plan->dropped;
        stats->gpu_events    = 0u;
        stats->quad_overflow = 0u;
        stats->hot_tiles     = 0u;
        stats->tick_done     = frame.tick;
        stats->vfx_gpu_ms    = 0.0f;
        stats->area_frac     = 0.0f;
        stats->pad0          = 0.0f;
        stats->pad1          = 0.0f;
    }
}

/* ============================================================================
 * 3. vfx_cluster_lights (16x9x16 uint2, atomic-free, exp z in [0.5, 220] m)
 * ============================================================================ */

kernel void vfx_cluster_lights(
    constant VfxFrameGpu&  frame    [[buffer(VFX_B_FRAME)]],
    device const VfxBatch* batch    [[buffer(VFX_B_BATCH)]],
    device uint2*          clusters [[buffer(VFX_B_CLUSTERS)]],
    uint3                  gid      [[thread_position_in_grid]])
{
    if (gid.x >= VFX_CLUSTER_X || gid.y >= VFX_CLUSTER_Y || gid.z >= VFX_CLUSTER_Z) return;

    const float z_ratio = VFX_CLUSTER_Z_FAR / VFX_CLUSTER_Z_NEAR;
    float z0 = (gid.z == 0u) ? 0.0f
                             : VFX_CLUSTER_Z_NEAR * pow(z_ratio, float(gid.z) / float(VFX_CLUSTER_Z));
    float z1 = VFX_CLUSTER_Z_NEAR * pow(z_ratio, float(gid.z + 1u) / float(VFX_CLUSTER_Z));

    /* Screen-space tile UV (y=0 top -> NDC y=+1) */
    float u0 = float(gid.x)      / float(VFX_CLUSTER_X);
    float u1 = float(gid.x + 1u) / float(VFX_CLUSTER_X);
    float v0 = float(gid.y)      / float(VFX_CLUSTER_Y);
    float v1 = float(gid.y + 1u) / float(VFX_CLUSTER_Y);

    float ndc_x0 = u0 * 2.0f - 1.0f;
    float ndc_x1 = u1 * 2.0f - 1.0f;
    float ndc_y0 = 1.0f - v1 * 2.0f;
    float ndc_y1 = 1.0f - v0 * 2.0f;

    float inv_p00 = 1.0f / max(fabs(frame.proj_mat[0]), 1e-4f);
    float inv_p11 = 1.0f / max(fabs(frame.proj_mat[5]), 1e-4f);

    float x_n0 = ndc_x0 * z0 * inv_p00, x_n1 = ndc_x1 * z0 * inv_p00;
    float x_f0 = ndc_x0 * z1 * inv_p00, x_f1 = ndc_x1 * z1 * inv_p00;
    float y_n0 = ndc_y0 * z0 * inv_p11, y_n1 = ndc_y1 * z0 * inv_p11;
    float y_f0 = ndc_y0 * z1 * inv_p11, y_f1 = ndc_y1 * z1 * inv_p11;

    float3 bmin = float3(min(min(x_n0, x_n1), min(x_f0, x_f1)),
                         min(min(y_n0, y_n1), min(y_f0, y_f1)),
                         -z1);
    float3 bmax = float3(max(max(x_n0, x_n1), max(x_f0, x_f1)),
                         max(max(y_n0, y_n1), max(y_f0, y_f1)),
                         -z0);

    float4x4 view_mat = vfx_mat4_from_arr(frame.view_mat);
    uint light_count = min(batch->header.light_count, VFX_MAX_LIGHTS);
    uint2 mask = uint2(0u);

    for (uint i = 0u; i < light_count; ++i) {
        VfxProxyLight l = batch->lights[i];
        if (l.inv_r <= 0.0f) continue;
        float r = 1.0f / l.inv_r;
        float3 lv = (view_mat * float4(l.px, l.py, l.pz, 1.0f)).xyz;
        float3 d  = max(bmin - lv, max(float3(0.0f), lv - bmax));
        if (dot(d, d) <= r * r) {
            if (i < 32u) mask.x |= (1u << i);
            else         mask.y |= (1u << (i - 32u));
        }
    }

    uint idx = (gid.z * VFX_CLUSTER_Y + gid.y) * VFX_CLUSTER_X + gid.x;
    clusters[idx] = mask;
}

/* ============================================================================
 * 4. vfx_step_ripples (256x256 damped 2D wavefield over pond [-32,10]x[-28,14])
 * ============================================================================ */

kernel void vfx_step_ripples(
    constant VfxFrameGpu&            frame      [[buffer(VFX_B_FRAME)]],
    device const VfxBatch*           batch      [[buffer(VFX_B_BATCH)]],
    device atomic_uint*              ripple_imp [[buffer(VFX_B_RIPPLE_IMP)]],
    texture2d<float>                 height_tex [[texture(VFX_T_HEIGHT)]],
    texture2d<half>                  ripple_in  [[texture(VFX_T_RIPPLE_IN)]],
    texture2d<half, access::write>   ripple_out [[texture(VFX_T_RIPPLE_OUT)]],
    sampler                          lin_clamp  [[sampler(VFX_S_LINEAR_CLAMP)]],
    uint2                            gid        [[thread_position_in_grid]])
{
    if (gid.x >= VFX_RIPPLE_RES || gid.y >= VFX_RIPPLE_RES) return;

    half2 cur = ripple_in.read(gid).xy;
    bool paused = ((batch->header.flags & VFX_HDR_PAUSED) != 0u) || (batch->header.sim_dt <= 0.0f);
    if (paused) {
        ripple_out.write(half4(cur.x, cur.y, 0.0h, 0.0h), gid);
        return;
    }

    uint raw_imp = atomic_exchange_explicit(&ripple_imp[gid.y * VFX_RIPPLE_RES + gid.x],
                                            0u, memory_order_relaxed);
    float imp = min(float(raw_imp) * (1.0f / 1024.0f), 1.5f);

    float2 uv = (float2(gid) + 0.5f) * (1.0f / float(VFX_RIPPLE_RES));
    float2 xz = mix(float2(VFX_POND_MIN_X, VFX_POND_MIN_Z),
                    float2(VFX_POND_MAX_X, VFX_POND_MAX_Z), uv);
    float water_y = (batch->header.water_y != 0.0f) ? batch->header.water_y : frame.water_y;
    float th = vfx_sample_height(xz, height_tex, lin_clamp);
    float shore = smoothstep(0.0f, 0.35f, water_y - th);
    float edge  = min(min(uv.x, 1.0f - uv.x), min(uv.y, 1.0f - uv.y));
    shore *= smoothstep(0.0f, 0.04f, edge);

    /* Orrery shockwave ring kissing the pond surface (SYNTHESIS §7 L9) */
    VfxOrreryState orr = batch->orrery;
    if (orr.shock_str > 0.001f && orr.shock_r > 1.0f) {
        float3 wp = float3(xz.x, water_y, xz.y);
        float d = length(wp - float3(orr.cx, orr.cy, orr.cz));
        float band = 1.0f - saturate(fabs(d - orr.shock_r) * (1.0f / 1.4f));
        imp += band * band * clamp(orr.shock_str, 0.0f, 1.5f) * 0.45f;
    }

    uint xm = (gid.x > 0u) ? (gid.x - 1u) : 0u;
    uint xp = min(gid.x + 1u, VFX_RIPPLE_RES - 1u);
    uint ym = (gid.y > 0u) ? (gid.y - 1u) : 0u;
    uint yp = min(gid.y + 1u, VFX_RIPPLE_RES - 1u);

    float h      = float(cur.x);
    float h_prev = float(cur.y);
    float hL = float(ripple_in.read(uint2(xm, gid.y)).x);
    float hR = float(ripple_in.read(uint2(xp, gid.y)).x);
    float hD = float(ripple_in.read(uint2(gid.x, ym)).x);
    float hU = float(ripple_in.read(uint2(gid.x, yp)).x);

    float lap = (hL + hR + hD + hU) - 4.0f * h;
    /* SYNTHESIS §6: c2 = 0.10, damp = 0.985, shoreline mask */
    float h_next = (2.0f * h - h_prev + 0.10f * lap) * 0.985f - imp * 0.25f;
    h_next = clamp(h_next * shore, -2.0f, 2.0f);

    ripple_out.write(half4(half(h_next), half(h * shore), 0.0h, 0.0h), gid);
}

/* ============================================================================
 * 5. vfx_death_plan (1 TG x 256) — Horde -> VFX proportional budget planner
 * ============================================================================ */

kernel void vfx_death_plan(
    constant VfxFrameGpu&        frame      [[buffer(VFX_B_FRAME)]],
    device PoolCtrl*             ctrls      [[buffer(VFX_B_CTRLS)]],
    device VfxIndirectTable*     indirect   [[buffer(VFX_B_INDIRECT)]],
    device const BowDeathEvent*  death_evts [[buffer(VFX_B_DEATH_EVTS)]],
    device const atomic_uint*    death_cnt  [[buffer(VFX_B_DEATH_CNT)]],
    device VfxDeathPlan*         death_plan [[buffer(VFX_B_DEATH_PLAN)]],
    device uint4*                death_pfx  [[buffer(VFX_B_DEATH_PFX)]],
    uint                         tid        [[thread_index_in_threadgroup]],
    uint                         lane       [[thread_index_in_simdgroup]],
    uint                         sg_id      [[simdgroup_index_in_threadgroup]])
{
    threadgroup float4 tg_fsum[8];
    threadgroup uint4  tg_usum[8];
    threadgroup uint4  tg_carry[1];
    threadgroup float4 tg_scale[1];

    if ((frame.flags & VFX_FRAME_HAS_DEATH_SRC) == 0u) {
        if (tid == 0u) {
            death_plan->event_count = 0u;
            indirect->disp_death = { 0u, 1u, 1u };
        }
        return;
    }

    uint raw_n = atomic_load_explicit(death_cnt, memory_order_relaxed);
    uint n = min(raw_n, BOW_MAX_DEATH_EVENTS);
    if (n == 0u) {
        if (tid == 0u) {
            death_plan->event_count = 0u;
            indirect->disp_death = { 0u, 1u, 1u };
        }
        return;
    }

    float3 cam_pos = float3(frame.cam_x, frame.cam_y, frame.cam_z);
    float4x4 vm = vfx_mat4_from_arr(frame.view_mat);
    float3 cam_fwd = vfx_safe_norm(-float3(vm[0][2], vm[1][2], vm[2][2]), float3(0.0f, 0.0f, -1.0f));

    /* Pass 1: total desired (shard, ember, spark, weight) */
    float4 loc = float4(0.0f);
    for (uint i = tid; i < n; i += 256u) {
        bool xh = false;
        loc += vfx_death_desired(death_evts[i], cam_pos, cam_fwd, xh);
    }
    loc = float4(simd_sum(loc.x), simd_sum(loc.y), simd_sum(loc.z), simd_sum(loc.w));
    if (lane == 0u && sg_id < 8u) tg_fsum[sg_id] = loc;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (tid == 0u) {
        float4 tot = float4(0.0f);
        for (uint s = 0u; s < 8u; ++s) tot += tg_fsum[s];
        float s_sh = (tot.x > float(VFX_DEATH_BUDGET_SHARD)) ? (float(VFX_DEATH_BUDGET_SHARD) / tot.x) : 1.0f;
        float s_em = (tot.y > float(VFX_DEATH_BUDGET_EMBER)) ? (float(VFX_DEATH_BUDGET_EMBER) / tot.y) : 1.0f;
        float s_sp = (tot.z > float(VFX_DEATH_BUDGET_SPARK)) ? (float(VFX_DEATH_BUDGET_SPARK) / tot.z) : 1.0f;
        tg_scale[0] = float4(s_sh, s_em, s_sp, max(tot.w, 1.0f));
        tg_carry[0] = uint4(0u);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    float4 sc = tg_scale[0];
    const uint4 kCaps = uint4(VFX_DEATH_BUDGET_SHARD, VFX_DEATH_BUDGET_EMBER, VFX_DEATH_BUDGET_SPARK, 0u);

    /* Pass 2: stochastic rounding + crosshair floor + inclusive prefix sum (<= 16 blocks of 256) */
    uint num_blocks = (n + 255u) >> 8u;
    for (uint b = 0u; b < num_blocks; ++b) {
        uint i = (b << 8u) + tid;
        uint3 c = uint3(0u);
        if (i < n) {
            BowDeathEvent ev = death_evts[i];
            bool xh = false;
            float4 d = vfx_death_desired(ev, cam_pos, cam_fwd, xh);
            if (d.x + d.y + d.z > 0.0f) {
                uint3 rh = vfx_pcg3d(uint3(ev.seed, i, frame.tick));
                float f_sh = d.x * sc.x;
                float f_em = d.y * sc.y;
                float f_sp = d.z * sc.z;
                if (xh) {
                    f_sh = max(f_sh, 2.0f);
                    f_em = max(f_em, 24.0f);
                    f_sp = max(f_sp, 4.0f);
                }
                c.x = uint(floor(f_sh + vfx_u01(rh.x)));
                c.y = uint(floor(f_em + vfx_u01(rh.y)));
                c.z = uint(floor(f_sp + vfx_u01(rh.z)));
            }
        }

        uint3 inc = uint3(simd_prefix_inclusive_sum(c.x),
                          simd_prefix_inclusive_sum(c.y),
                          simd_prefix_inclusive_sum(c.z));
        if (lane == 31u && sg_id < 8u) {
            tg_usum[sg_id] = uint4(inc, 0u);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);

        uint3 sg_off = uint3(0u);
        for (uint s = 0u; s < sg_id; ++s) {
            sg_off += tg_usum[s].xyz;
        }
        uint4 pfx = min(uint4(tg_carry[0].xyz + sg_off + inc, 0u), kCaps);
        if (i < n) {
            death_pfx[i] = pfx;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (tid == 255u) {
            tg_carry[0] = pfx;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }

    if (tid == 0u) {
        uint shard_total = tg_carry[0].x;
        uint ember_total = tg_carry[0].y;
        uint spark_total = tg_carry[0].z;

        /* Reserve A4 debris ring slice (committed in vfx_finalize_inpass) */
        uint a4_off = (shard_total > 0u)
            ? atomic_fetch_add_explicit(&ctrls[VFX_CTRL_A4].gpu_spawn_req, shard_total, memory_order_relaxed)
            : 0u;
        uint shard_base = (ctrls[VFX_CTRL_A4].ring_head + a4_off) & (VFX_A4_DEBRIS_CAP - 1u);

        /* Reserve A1 burst sub-ring slice (before P3 vfx_prepare_emit_a1) */
        uint a1_cap    = clamp(frame.a1_cap > 0u ? frame.a1_cap : VFX_A1_CAP, 2u, VFX_A1_MAX_CAP);
        uint burst_cap = max(a1_cap - (a1_cap >> 1u), 1u);
        ember_total    = min(ember_total, burst_cap);
        uint ember_base = ctrls[VFX_CTRL_A1_BURST].ring_head % burst_cap;
        ctrls[VFX_CTRL_A1_BURST].ring_head = (ember_base + ember_total) % burst_cap;

        /* Reserve A2 output slice atomically (safe before/during/after vfx_sim_a2) */
        uint spark_base = (spark_total > 0u)
            ? atomic_fetch_add_explicit(&ctrls[VFX_CTRL_A2].alive_out, spark_total, memory_order_relaxed)
            : 0u;
        if (spark_base >= VFX_A2_CAP) {
            spark_total = 0u;
        } else {
            spark_total = min(spark_total, VFX_A2_CAP - spark_base);
        }

        death_plan->event_count  = n;
        death_plan->total_weight = uint(min(sc.w, 4.0e9f));
        death_plan->shard_total  = shard_total;
        death_plan->ember_total  = ember_total;
        death_plan->spark_total  = spark_total;
        death_plan->shard_base   = shard_base;
        death_plan->ember_base   = ember_base;
        death_plan->spark_base   = spark_base;

        uint total_work = shard_total + spark_total + ember_total;
        indirect->disp_death = { (total_work + 255u) >> 8u, 1u, 1u };
    }
}

/* ============================================================================
 * 6. vfx_death_spawn (indirect disp_death, TG 256, zero atomics)
 * ============================================================================ */

kernel void vfx_death_spawn(
    constant VfxFrameGpu&        frame      [[buffer(VFX_B_FRAME)]],
    device PoolCtrl*             ctrls      [[buffer(VFX_B_CTRLS)]],
    device Splat16*              a1         [[buffer(VFX_B_A1)]],
    device Spark32*              a2_out     [[buffer(VFX_B_A2_OUT)]],
    device const BowDeathEvent*  death_evts [[buffer(VFX_B_DEATH_EVTS)]],
    device const VfxDeathPlan*   death_plan [[buffer(VFX_B_DEATH_PLAN)]],
    device const uint4*          death_pfx  [[buffer(VFX_B_DEATH_PFX)]],
    device MeshPart48*           a4         [[buffer(VFX_B_A4)]],
    uint                         gid        [[thread_position_in_grid]])
{
    VfxDeathPlan plan = *death_plan;
    uint n = plan.event_count;
    uint sh_end = plan.shard_total;
    uint sp_end = sh_end + plan.spark_total;
    uint em_end = sp_end + plan.ember_total;
    if (n == 0u || gid >= em_end) return;

    if (gid < sh_end) {
        /* A4 tumbling obsidian/crystal shard */
        uint k  = gid;
        uint ei = vfx_bsearch_death_pfx(death_pfx, n, 0u, k);
        if (ei >= n) return;
        uint prev = (ei > 0u) ? death_pfx[ei - 1u].x : 0u;
        uint li = k - prev;
        BowDeathEvent ev = death_evts[ei];
        uint3 h0 = vfx_pcg3d(uint3(ev.seed, li, 0x1111u));
        uint3 h1 = vfx_pcg3d(uint3(h0.x, h0.y, 0x2222u));

        uint e_arch = min(vfx_death_arch(ev.meta), 4u);
        half2 ixy = as_type<half2>(ev.imp_xy_f16);
        half2 ize = as_type<half2>(ev.imp_z_e_f16);
        float3 imp = float3(float(ixy.x), float(ixy.y), float(ize.x));
        float energy = clamp(float(ize.y), 0.35f, 3.0f);
        float rad = clamp(ev.radius, 0.25f, 6.0f);

        float3 dir = vfx_rand_unit_vec(h0.x, h0.y);
        float3 pos = float3(ev.px, ev.py, ev.pz) + dir * (rad * mix(0.2f, 0.85f, vfx_u01(h0.z)));
        float spd = mix(4.5f, 14.0f, vfx_u01(h1.x)) * (0.75f + 0.35f * energy);
        float3 vel = dir * spd + float3(0.0f, mix(2.5f, 7.5f, vfx_u01(h1.y)), 0.0f) + imp * 0.45f;
        float3 omega = vfx_rand_unit_vec(h1.x, h1.z) * mix(5.0f, 18.0f, vfx_u01(h1.y));

        float sc_min = (e_arch == 4u) ? 0.18f : ((e_arch == 3u) ? 0.12f : 0.07f);
        float sc_max = (e_arch == 4u) ? 0.48f : ((e_arch == 3u) ? 0.28f : 0.20f);
        float scale  = mix(sc_min, sc_max, pow(vfx_u01(h1.z), 1.3f));
        float life   = mix(2.4f, 5.2f, vfx_u01(h0.z));
        uint m_arch  = (e_arch == 2u && (h0.x & 3u) == 0u) ? VFX_MESH_CRYSTAL : VFX_MESH_OBSIDIAN;
        float4 col   = (m_arch == VFX_MESH_CRYSTAL)
            ? float4(0.52f, 0.05f, 0.09f, 1.0f)
            : float4(0.025f, 0.028f, 0.044f, 1.0f);

        MeshPart48 mp;
        mp.pos_age      = float4(pos, vfx_pack_age(0.0f, 1.0f / life));
        mp.vel_scale    = half4(half3(clamp(vel, float3(-80.0f), float3(80.0f))), half(scale));
        mp.omega_heat   = half4(half3(omega), half(mix(0.55f, 1.0f, vfx_u01(h0.y))));
        mp.quat_snorm16 = vfx_pack_quat_snorm16(vfx_rand_quat(h1));
        mp.rgba8        = vfx_pack_rgba8(col);
        mp.meta         = vfx_pack_a4_meta(m_arch, VFX_A4_CLS_DEBRIS, false, true,
                                           scale >= 0.15f, 0u, h0.x & 0xFFFFu);
        uint slot = VFX_A4_DEBRIS_BASE + ((plan.shard_base + k) & (VFX_A4_DEBRIS_CAP - 1u));
        a4[slot] = mp;
    } else if (gid < sp_end) {
        /* A2 stretched capsule spark */
        uint k  = gid - sh_end;
        uint ei = vfx_bsearch_death_pfx(death_pfx, n, 2u, k);
        if (ei >= n) return;
        uint prev = (ei > 0u) ? death_pfx[ei - 1u].z : 0u;
        uint li = k - prev;
        BowDeathEvent ev = death_evts[ei];
        uint3 h0 = vfx_pcg3d(uint3(ev.seed, li, 0x3333u));
        uint3 h1 = vfx_pcg3d(uint3(h0.y, h0.z, 0x4444u));

        uint cause = vfx_death_cause(ev.meta);
        half2 ixy = as_type<half2>(ev.imp_xy_f16);
        half2 ize = as_type<half2>(ev.imp_z_e_f16);
        float3 imp = float3(float(ixy.x), float(ixy.y), float(ize.x));
        float energy = clamp(float(ize.y), 0.35f, 3.0f);
        float rad = clamp(ev.radius, 0.2f, 5.0f);

        float3 dir = vfx_rand_unit_vec(h0.x, h0.y);
        float3 pos = float3(ev.px, ev.py, ev.pz) + dir * (rad * 0.45f * vfx_u01(h0.z));
        float spd  = mix(10.0f, 32.0f, vfx_u01(h1.x)) * (0.8f + 0.3f * energy);
        float3 vel = dir * spd + float3(0.0f, 3.5f, 0.0f) + imp * 0.6f;
        float life = mix(0.22f, 0.68f, vfx_u01(h1.y));

        float3 emit_rgb;
        if (cause == 5u || cause == 8u)      emit_rgb = float3(1.6f, 4.8f, 8.5f); /* vortex / orrery */
        else if (cause == 4u || cause == 2u) emit_rgb = float3(9.5f, 5.6f, 1.8f); /* solar / crit */
        else if (cause == 6u)                emit_rgb = float3(8.5f, 2.2f, 0.7f); /* chain */
        else                                 emit_rgb = float3(6.8f, 3.4f, 0.9f);

        Spark32 sp;
        sp.pos_age      = float4(pos, vfx_pack_age(0.0f, 1.0f / life));
        sp.vel_width    = half4(half3(clamp(vel, float3(-120.0f), float3(120.0f))),
                                half(mix(0.014f, 0.036f, vfx_u01(h1.z))));
        sp.stretch_meta = vfx_pack_spark_meta(0.032f, 1u, VFX_MAT_OBSIDIAN, h0.x & 0xFFu);
        sp.emit_rgb9e5  = vfx_pack_rgb9e5(emit_rgb * (0.75f + 0.5f * vfx_u01(h1.z)));
        a2_out[plan.spark_base + k] = sp;
    } else {
        /* A1 burst sub-ring ember (Splat16) */
        uint k  = gid - sp_end;
        uint ei = vfx_bsearch_death_pfx(death_pfx, n, 1u, k);
        if (ei >= n) return;
        uint prev = (ei > 0u) ? death_pfx[ei - 1u].y : 0u;
        uint li = k - prev;
        BowDeathEvent ev = death_evts[ei];
        uint3 h0 = vfx_pcg3d(uint3(ev.seed, li, 0x5555u));
        uint3 h1 = vfx_pcg3d(uint3(h0.z, h0.x, 0x6666u));

        uint cause  = vfx_death_cause(ev.meta);
        uint e_arch = vfx_death_arch(ev.meta);
        half2 ixy = as_type<half2>(ev.imp_xy_f16);
        half2 ize = as_type<half2>(ev.imp_z_e_f16);
        float3 imp = float3(float(ixy.x), float(ixy.y), float(ize.x));
        float energy = clamp(float(ize.y), 0.35f, 3.0f);
        float rad = clamp(ev.radius, 0.2f, 5.5f);

        float3 dir = vfx_rand_unit_vec(h0.x, h0.y);
        float3 pos = float3(ev.px, ev.py, ev.pz) + dir * (rad * pow(vfx_u01(h0.z), 0.5f));
        float spd  = mix(2.0f, 16.0f, pow(vfx_u01(h1.x), 0.85f)) * (0.75f + 0.3f * energy);
        float3 vel = dir * spd + float3(0.0f, mix(1.0f, 5.0f, vfx_u01(h1.y)), 0.0f) + imp * 0.35f;

        uint kind = VFX_SPLAT_EMBER;
        if (cause == 5u)                   kind = VFX_SPLAT_VORTEX;
        else if (cause == 8u)              kind = VFX_SPLAT_CYAN;
        else if (cause == 4u)              kind = VFX_SPLAT_SOLAR;
        else if (cause == 2u)              kind = VFX_SPLAT_GOLD;
        else if (cause == 6u)              kind = VFX_SPLAT_CRIMSON;
        else if (e_arch == 1u && (h1.z & 3u) == 0u) kind = VFX_SPLAT_CYAN;

        uint life_q = clamp(uint(round(mix(0.55f, 2.35f, vfx_u01(h1.z)) / VFX_SPLAT_LIFE_STEP_S)), 1u, 255u);
        uint a1_cap    = clamp(frame.a1_cap > 0u ? frame.a1_cap : VFX_A1_CAP, 2u, VFX_A1_MAX_CAP);
        uint half_cap  = a1_cap >> 1u;
        uint burst_cap = max(ctrls[VFX_CTRL_A1_BURST].capacity, a1_cap - half_cap);
        uint slot = half_cap + ((plan.ember_base + k) % max(burst_cap, 1u));

        uint2 pxy = vfx_pack_splat16_pos(pos);
        uint  vz  = vfx_pack_splat16_vel(vel);
        uint  mw  = vfx_pack_splat16_meta(frame.tick, life_q, kind, h0.x & 0xFu);
        a1[slot].data = uint4(pxy.x, pxy.y, vz, mw);
    }
}

/* ============================================================================
 * 7. vfx_sim_a2 (indirect disp_sim_a2, TG 256) — Capsule sparks ping-pong
 * ============================================================================ */

kernel void vfx_sim_a2(
    constant VfxFrameGpu&   frame       [[buffer(VFX_B_FRAME)]],
    device const VfxBatch*  batch       [[buffer(VFX_B_BATCH)]],
    constant VfxEffectDesc* effects     [[buffer(VFX_B_EFFECTS)]],
    device PoolCtrl*        ctrls       [[buffer(VFX_B_CTRLS)]],
    device GpuEvent*        events      [[buffer(VFX_B_EVENTS)]],
    device VfxEventQuota*   evt_quotas  [[buffer(VFX_B_EVT_QUOTAS)]],
    device const Spark32*   a2_in       [[buffer(VFX_B_A2_IN)]],
    device Spark32*         a2_out      [[buffer(VFX_B_A2_OUT)]],
    device atomic_uint*     ripple_imp  [[buffer(VFX_B_AUX)]],
    texture2d<float>        height_tex  [[texture(VFX_T_HEIGHT)]],
    texture3d<half>         curl_tex    [[texture(VFX_T_CURL3D)]],
    texture2d<float>        half_ssdc_z [[texture(VFX_T_HALF_SSDC_Z)]],
    sampler                 lin_clamp   [[sampler(VFX_S_LINEAR_CLAMP)]],
    sampler                 lin_repeat  [[sampler(VFX_S_LINEAR_REPEAT)]],
    sampler                 pt_clamp    [[sampler(VFX_S_POINT_CLAMP)]],
    uint                    gid         [[thread_position_in_grid]],
    uint                    tid         [[thread_index_in_threadgroup]],
    uint                    lane        [[thread_index_in_simdgroup]])
{
    threadgroup VfxForceField tg_forces[VFX_MAX_FORCES];
    uint force_count = min(batch->header.force_count, VFX_MAX_FORCES);
    if (tid < force_count) {
        tg_forces[tid] = batch->forces[tid];
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    uint alive_in = ctrls[VFX_CTRL_A2].alive_in;
    bool paused = (batch->header.flags & VFX_HDR_PAUSED) != 0u;
    float dt = paused ? 0.0f : clamp(batch->header.sim_dt, 0.0f, 0.05f);
    float sim_t = batch->header.sim_time;
    float water_y = batch->header.water_y;
    float3 wind = float3(batch->header.wind_x, batch->header.wind_y, batch->header.wind_z);
    float3 cam_pos = float3(frame.cam_x, frame.cam_y, frame.cam_z);
    VfxOrreryState orr = batch->orrery;
    float3 orr_c = float3(orr.cx, orr.cy, orr.cz);
    float orr_drag = (effects[VFX_FX_ORRERY_SPARK].life_max > 0.0f)
        ? max(effects[VFX_FX_ORRERY_SPARK].drag, 0.1f) : 0.65f;

    bool alive = false;
    Spark32 sp;
    sp.pos_age = float4(0.0f);
    sp.vel_width = half4(0.0h);
    sp.stretch_meta = 0u;
    sp.emit_rgb9e5 = 0u;

    bool   ev_want = false;
    uint   ev_kind = VFX_EVT_SPARK_BOUNCE;
    uint   ev_mat  = VFX_MAT_STONE;
    uint   ev_cnt  = 0u;
    float  ev_thit = 1.0f;
    float3 ev_pos  = float3(0.0f);
    float3 ev_n    = float3(0.0f, 1.0f, 0.0f);
    float3 ev_vel  = float3(0.0f);
    float  ev_eng  = 1.0f;
    uint   ev_seed = 0u;

    if (gid < alive_in) {
        sp = a2_in[gid];
        float2 ai = vfx_unpack_age(sp.pos_age.w);
        float age = ai.x + dt;
        float inv_life = ai.y;
        if (inv_life > 0.0f && age * inv_life < 1.0f) {
            alive = true;
            if (dt > 0.0f) {
                float3 pos = sp.pos_age.xyz;
                float prev_y = pos.y;
                float3 vel = float3(sp.vel_width.xyz);
                float hw   = float(sp.vel_width.w);
                uint kind  = (sp.stretch_meta >> 16u) & 0xFu;
                uint mat   = (sp.stretch_meta >> 20u) & 0xFu;
                uint seed  = (sp.stretch_meta >> 24u) & 0xFFu;

                float g_scale = (kind == 2u) ? 0.15f : 1.0f; /* kind 2 = Orrery orbiting spark */
                float drag    = (kind == 2u) ? orr_drag : 0.85f;

                float3 acc = float3(0.0f, -kGravity * g_scale, 0.0f);
                float3 wv  = vfx_eval_wind(pos, wind, batch->header.wind_gust, sim_t, height_tex, lin_clamp);
                acc += (wv - vel) * 0.25f;
                float4 curl = vfx_sample_curl(pos, 0.08f, sim_t, curl_tex, lin_repeat);
                acc += curl.xyz * ((kind == 2u) ? 4.5f : 1.6f);
                if (force_count > 0u) {
                    acc += vfx_eval_forces_tg(pos, vel, VFX_POOL_MASK_A2, tg_forces, force_count);
                }

                vel += acc * dt;
                vel *= exp(-drag * dt);
                pos += vel * dt;

                /* Layer 2: water crossing (quench spark + splash event) */
                bool hit_any = false;
                if (prev_y > water_y && pos.y <= water_y) {
                    float th = vfx_sample_height(pos.xz, height_tex, lin_clamp);
                    float t_hit = 1.0f;
                    float imp = clamp(length(vel) * 0.06f, 0.05f, 0.8f);
                    if (vfx_collide_water(prev_y, pos, water_y, th, imp, ripple_imp, t_hit)) {
                        ev_want = true;
                        ev_kind = VFX_EVT_SPLASH_WATER;
                        ev_mat  = VFX_MAT_WATER;
                        ev_cnt  = 4u;
                        ev_thit = t_hit;
                        ev_pos  = float3(pos.x, water_y + 0.02f, pos.z);
                        ev_n    = float3(0.0f, 1.0f, 0.0f);
                        ev_vel  = float3(vel.x * 0.3f, fabs(vel.y) * 0.35f, vel.z * 0.3f);
                        ev_eng  = clamp(length(vel) * 0.1f, 0.2f, 2.0f);
                        ev_seed = vfx_pcg_hash(gid ^ (frame.tick * 2654435761u) ^ seed);
                        alive   = false;
                        hit_any = true;
                    }
                }

                /* Layer 1: terrain heightfield */
                if (alive) {
                    float3 hn = float3(0.0f, 1.0f, 0.0f);
                    bool slp = false;
                    float spd_pre = length(vel);
                    if (vfx_collide_terrain(pos, vel, max(hw, 0.02f), 0.48f, 0.25f,
                                            height_tex, lin_clamp, hn, slp)) {
                        hit_any = true;
                        if (spd_pre > 3.0f && ((seed & 1u) == 0u)) {
                            ev_want = true;
                            ev_kind = VFX_EVT_SPARK_BOUNCE;
                            ev_mat  = (mat != 0u) ? mat : VFX_MAT_STONE;
                            ev_cnt  = (spd_pre > 12.0f) ? 5u : 3u;
                            ev_thit = 0.8f;
                            ev_pos  = pos + hn * 0.02f;
                            ev_n    = hn;
                            ev_vel  = vel;
                            ev_eng  = clamp(spd_pre * 0.08f, 0.2f, 2.5f);
                            ev_seed = vfx_pcg_hash(gid ^ (frame.tick * 1664525u) ^ seed);
                        }
                        float3 em = vfx_unpack_rgb9e5(sp.emit_rgb9e5) * 0.72f;
                        sp.emit_rgb9e5 = vfx_pack_rgb9e5(em);
                        if (slp) alive = false;
                    }
                }

                /* Layer 3: analytic SDFs (arch + Orrery) */
                if (alive && !hit_any) {
                    float3 sn = float3(0.0f, 1.0f, 0.0f);
                    if (vfx_collide_sdfs(pos, vel, max(hw, 0.02f), 0.55f,
                                         orr_c, orr.core_scale, orr.theta0, sn)) {
                        hit_any = true;
                    }
                }

                /* Layer 4: SSDC for close sparks (< 90 m) */
                if (alive && !hit_any && ((frame.flags & VFX_FRAME_HAS_PREV_VP) != 0u)) {
                    float3 dc = pos - cam_pos;
                    if (dot(dc, dc) < 90.0f * 90.0f) {
                        float3 sn = float3(0.0f, 1.0f, 0.0f);
                        vfx_collide_ssdc(pos, vel, max(hw, 0.02f), dt, 0.45f,
                                         frame, half_ssdc_z, pt_clamp, sn);
                    }
                }

                sp.pos_age   = float4(pos, vfx_pack_age(age, inv_life));
                sp.vel_width = half4(half3(clamp(vel, float3(-180.0f), float3(180.0f))), half(hw));
            }
        }
    }

    vfx_push_gpu_event(events, evt_quotas, &ctrls[VFX_CTRL_EVENTS].alive_out,
                       ev_want, ev_kind, 0u, ev_mat, ev_cnt, ev_thit,
                       ev_pos, ev_n, ev_vel, ev_eng, ev_seed, lane);

    uint dst = vfx_simd_append(&ctrls[VFX_CTRL_A2].alive_out, alive, VFX_A2_CAP, lane);
    if (dst != 0xFFFFFFFFu) {
        a2_out[dst] = sp;
    }
}

/* ============================================================================
 * 8. vfx_sim_a3 (indirect disp_sim_a3, TG 256) — 6-way lit puffs + sort keys
 * ============================================================================ */

kernel void vfx_sim_a3(
    constant VfxFrameGpu&   frame        [[buffer(VFX_B_FRAME)]],
    device const VfxBatch*  batch        [[buffer(VFX_B_BATCH)]],
    constant VfxEffectDesc* effects      [[buffer(VFX_B_EFFECTS)]],
    device PoolCtrl*        ctrls        [[buffer(VFX_B_CTRLS)]],
    constant CullUniforms&  cull         [[buffer(VFX_B_CULL)]],
    device Puff48*          a3           [[buffer(VFX_B_A3)]],
    device uint*            a3_dead      [[buffer(VFX_B_A3_DEAD)]],
    device const uint*      a3_alive_in  [[buffer(VFX_B_A3_ALIVE_IN)]],
    device uint*            a3_alive_out [[buffer(VFX_B_A3_ALIVE_OUT)]],
    device uint*            a3_keys_a    [[buffer(VFX_B_A3_KEYS_A)]],
    texture2d<float>        height_tex   [[texture(VFX_T_HEIGHT)]],
    texture3d<half>         curl_tex     [[texture(VFX_T_CURL3D)]],
    sampler                 lin_clamp    [[sampler(VFX_S_LINEAR_CLAMP)]],
    sampler                 lin_repeat   [[sampler(VFX_S_LINEAR_REPEAT)]],
    uint                    gid          [[thread_position_in_grid]],
    uint                    tid          [[thread_index_in_threadgroup]],
    uint                    lane         [[thread_index_in_simdgroup]])
{
    threadgroup VfxForceField tg_forces[VFX_MAX_FORCES];
    uint force_count = min(batch->header.force_count, VFX_MAX_FORCES);
    if (tid < force_count) {
        tg_forces[tid] = batch->forces[tid];
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    uint alive_in = ctrls[VFX_CTRL_A3].alive_in;
    bool paused = (batch->header.flags & VFX_HDR_PAUSED) != 0u;
    float dt = paused ? 0.0f : clamp(batch->header.sim_dt, 0.0f, 0.05f);
    float sim_t = batch->header.sim_time;
    float3 wind = float3(batch->header.wind_x, batch->header.wind_y, batch->header.wind_z);
    float3 cam_pos = float3(frame.cam_x, frame.cam_y, frame.cam_z);
    float4x4 view_mat = vfx_mat4_from_arr(frame.view_mat);

    bool alive = false;
    bool died  = false;
    bool vis   = false;
    uint slot  = 0u;
    uint skey  = 0xFFFFFFFFu;

    if (gid < alive_in) {
        slot = a3_alive_in[gid];
        if (slot < VFX_A3_CAP) {
            Puff48 p = a3[slot];
            float2 ai = vfx_unpack_age(p.pos_age.w);
            float age = ai.x + dt;
            float inv_life = ai.y;
            float u = age * inv_life;
            if (inv_life <= 0.0f || u >= 1.0f) {
                died = true;
            } else {
                alive = true;
                float3 pos = p.pos_age.xyz;
                float3 vel = float3(p.vel_rad.xyz);
                float  rad = float(p.vel_rad.w);
                uint   seed16 = p.seed_sh & 0xFFFFu;
                uint   fx_id  = min((p.seed_sh >> 16u) & 0xFFu, VFX_MAX_EFFECTS - 1u);
                constant const VfxEffectDesc& fx = effects[fx_id];
                bool has_fx = (fx.life_max > 0.0f);

                if (dt > 0.0f) {
                    float g_sc  = has_fx ? fx.gravity_scale : 0.0f;
                    float buoy  = has_fx ? fx.buoyancy      : 1.4f;
                    float drag  = has_fx ? max(fx.drag, 0.0f) : 1.5f;
                    float ww    = has_fx ? fx.wind_w        : 0.7f;
                    float camp  = has_fx ? fx.curl_amp      : 1.8f;
                    float cfreq = has_fx ? max(fx.curl_freq, 0.01f) : 0.06f;
                    float fw    = has_fx ? fx.force_w       : 1.0f;
                    uint  ef    = has_fx ? fx.flags : (VFX_EF_WIND | VFX_EF_CURL | VFX_EF_FORCES | VFX_EF_TERRAIN);

                    float3 acc = float3(0.0f, -kGravity * g_sc + buoy, 0.0f);
                    if ((ef & VFX_EF_WIND) != 0u) {
                        float3 wv = vfx_eval_wind(pos, wind, batch->header.wind_gust, sim_t, height_tex, lin_clamp);
                        acc += (wv - vel) * ww;
                    }
                    if ((ef & VFX_EF_CURL) != 0u && camp > 0.0f) {
                        acc += vfx_sample_curl(pos, cfreq, sim_t * 0.6f, curl_tex, lin_repeat).xyz * camp;
                    }
                    if ((ef & VFX_EF_FORCES) != 0u && force_count > 0u && fw > 0.0f) {
                        acc += vfx_eval_forces_tg(pos, vel, VFX_POOL_MASK_A3, tg_forces, force_count) * fw;
                    }

                    vel += acc * dt;
                    vel *= exp(-drag * dt);
                    pos += vel * dt;

                    if (has_fx && (fx.size_birth + fx.size_mid + fx.size_death) > 0.0f) {
                        float u_prev = max(0.0f, (age - dt) * inv_life);
                        float s_prev = max(vfx_eval_size_curve(fx, u_prev), 1e-3f);
                        float s_curr = max(vfx_eval_size_curve(fx, u), 1e-3f);
                        rad = clamp(rad * (s_curr / s_prev), 0.05f, 32.0f);
                    } else {
                        rad = clamp(rad * (1.0f + 0.45f * dt), 0.05f, 32.0f);
                    }

                    if ((ef & VFX_EF_TERRAIN) != 0u && pos.y < 66.0f) {
                        float th = vfx_sample_height(pos.xz, height_tex, lin_clamp);
                        float floor_y = th + rad * 0.30f;
                        if (pos.y < floor_y) {
                            pos.y = floor_y;
                            if (vel.y < 0.0f) vel.y = 0.0f;
                        }
                    }

                    float rot     = float(p.rot_ang_op_heat.x) + float(p.rot_ang_op_heat.y) * dt;
                    float ang_vel = float(p.rot_ang_op_heat.y) * exp(-0.4f * dt);
                    float fade_in  = smoothstep(0.0f, 0.08f, u);
                    float fade_out = 1.0f - smoothstep(0.45f, 1.0f, u);
                    float base_a   = has_fx ? vfx_eval_color_curve(fx, u).a : 0.75f;
                    float op       = saturate(base_a * fade_in * fade_out);
                    float heat     = float(p.rot_ang_op_heat.w) * exp(-2.2f * dt);

                    uint arch  = p.meta & 0xFu;
                    uint ramp  = (p.meta >> 12u) & 0xFu;
                    uint mflg  = (p.meta >> 16u) & 0xFFFFu;
                    float fph  = fract(u * 1.25f + float(seed16 & 0xFFu) * (1.0f / 256.0f));
                    uint frm8  = uint(fph * 255.0f);

                    p.pos_age         = float4(pos, vfx_pack_age(age, inv_life));
                    p.vel_rad         = half4(half3(clamp(vel, float3(-100.0f), float3(100.0f))), half(rad));
                    p.rot_ang_op_heat = half4(half(rot), half(ang_vel), half(op), half(heat));
                    p.meta            = vfx_pack_puff_meta(arch, frm8, ramp, mflg);
                    a3[slot] = p;
                }

                float z_pos = 0.0f;
                if (vfx_sphere_in_frustum(pos, rad * 1.15f, view_mat, cull, frame, z_pos)) {
                    vis  = true;
                    skey = vfx_a3_sort_key(pos, cam_pos, slot);
                }
            }
        }
    }

    uint dead_dst = vfx_simd_append(&ctrls[VFX_CTRL_A3].dead_count, died, VFX_A3_CAP, lane);
    if (dead_dst != 0xFFFFFFFFu) a3_dead[dead_dst] = slot;

    uint alive_dst = vfx_simd_append(&ctrls[VFX_CTRL_A3].alive_out, alive, VFX_A3_CAP, lane);
    if (alive_dst != 0xFFFFFFFFu) a3_alive_out[alive_dst] = slot;

    uint key_dst = vfx_simd_append(&ctrls[VFX_CTRL_A3].vis_count, vis, VFX_A3_CAP, lane);
    if (key_dst != 0xFFFFFFFFu) a3_keys_a[key_dst] = skey;
}

/* ============================================================================
 * 9. vfx_sim_a4 (51200 threads, TG 256) — Opaque mesh shards, rocks & APW leaves
 * ============================================================================ */

kernel void vfx_sim_a4(
    constant VfxFrameGpu&    frame       [[buffer(VFX_B_FRAME)]],
    device const VfxBatch*   batch       [[buffer(VFX_B_BATCH)]],
    constant VfxEffectDesc*  effects     [[buffer(VFX_B_EFFECTS)]],
    device PoolCtrl*         ctrls       [[buffer(VFX_B_CTRLS)]],
    constant CullUniforms&   cull        [[buffer(VFX_B_CULL)]],
    device VfxIndirectTable* indirect    [[buffer(VFX_B_INDIRECT)]],
    device GpuEvent*         events      [[buffer(VFX_B_EVENTS)]],
    device VfxEventQuota*    evt_quotas  [[buffer(VFX_B_EVT_QUOTAS)]],
    device MeshPart48*       a4          [[buffer(VFX_B_A4)]],
    device MeshDraw32*       a4_vis      [[buffer(VFX_B_A4_VIS)]],
    device MeshDraw32*       a4_shadow   [[buffer(VFX_B_A4_SHADOW)]],
    device atomic_uint*      ripple_imp  [[buffer(VFX_B_AUX)]],
    texture2d<float>         height_tex  [[texture(VFX_T_HEIGHT)]],
    texture3d<half>          curl_tex    [[texture(VFX_T_CURL3D)]],
    texture2d<float>         half_ssdc_z [[texture(VFX_T_HALF_SSDC_Z)]],
    sampler                  lin_clamp   [[sampler(VFX_S_LINEAR_CLAMP)]],
    sampler                  lin_repeat  [[sampler(VFX_S_LINEAR_REPEAT)]],
    sampler                  pt_clamp    [[sampler(VFX_S_POINT_CLAMP)]],
    uint                     gid         [[thread_position_in_grid]],
    uint                     tid         [[thread_index_in_threadgroup]],
    uint                     lane        [[thread_index_in_simdgroup]])
{
    threadgroup VfxForceField tg_forces[VFX_MAX_FORCES];
    uint force_count = min(batch->header.force_count, VFX_MAX_FORCES);
    if (tid < force_count) {
        tg_forces[tid] = batch->forces[tid];
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    bool paused = (batch->header.flags & VFX_HDR_PAUSED) != 0u;
    float dt = paused ? 0.0f : clamp(batch->header.sim_dt, 0.0f, 0.05f);
    float sim_t = batch->header.sim_time;
    float water_y = batch->header.water_y;
    float3 wind = float3(batch->header.wind_x, batch->header.wind_y, batch->header.wind_z);
    float3 cam_pos = float3(frame.cam_x, frame.cam_y, frame.cam_z);
    float4x4 view_mat = vfx_mat4_from_arr(frame.view_mat);
    float4x4 lvp      = vfx_mat4_from_arr(frame.light_view_proj);
    VfxOrreryState orr = batch->orrery;
    float3 orr_c = float3(
        (orr.cy != 0.0f) ? orr.cx : VFX_ORRERY_CX,
        (orr.cy != 0.0f) ? orr.cy : VFX_ORRERY_CY,
        (orr.cy != 0.0f) ? orr.cz : VFX_ORRERY_CZ
    );
    float leaf_wind_w = (effects[VFX_FX_AUTUMN_LEAF].life_max > 0.0f)
        ? max(effects[VFX_FX_AUTUMN_LEAF].wind_w, 0.2f) : 1.0f;

    bool alive  = false;
    bool vis    = false;
    bool sh_vis = false;
    uint arch   = 0u;
    uint bucket = 0u;
    MeshDraw32 draw_inst;
    draw_inst.pos_q          = float4(0.0f);
    draw_inst.scale_xyz_heat = half4(0.0h);
    draw_inst.rgba8          = 0u;
    draw_inst.mat_fade       = 0u;

    bool   ev_want = false;
    float  ev_thit = 1.0f;
    float3 ev_pos  = float3(0.0f);
    float3 ev_vel  = float3(0.0f);
    float  ev_eng  = 1.0f;
    uint   ev_seed = 0u;

    if (gid < VFX_A4_CAP) {
        MeshPart48 mp = a4[gid];
        uint meta = mp.meta;
        if (((meta >> 6u) & 1u) != 0u) {
            alive = true;
            arch = min(meta & 0x7u, VFX_A4_ARCH_COUNT - 1u);
            uint cls   = (meta >> 3u) & 0x3u;
            bool sleep = ((meta >> 5u) & 1u) != 0u;
            bool sh    = ((meta >> 7u) & 1u) != 0u;
            uint bnc   = (meta >> 8u) & 0xFFu;
            uint seed  = (meta >> 16u) & 0xFFFFu;

            float3 pos   = mp.pos_age.xyz;
            float2 ai    = vfx_unpack_age(mp.pos_age.w);
            float  age   = ai.x;
            float  inv_l = ai.y;
            float3 vel   = float3(mp.vel_scale.xyz);
            float  scale = float(mp.vel_scale.w);
            float3 omega = float3(mp.omega_heat.xyz);
            float  heat  = float(mp.omega_heat.w);
            float4 q     = vfx_unpack_quat_snorm16(mp.quat_snorm16);
            float  fade  = 1.0f;
            bool   dirty = false;

            if (cls == VFX_A4_CLS_ORRERY) {
                /* L7: 192 spiraling levitating rocks rising from knoll (5.2) & lintel (14.0) to C */
                bool from_lintel = (gid % 3u) == 0u;
                float y0 = from_lintel ? VFX_ARCH_CROWN_Y : 5.2f;
                float y1 = orr_c.y + 4.0f;
                if (dt > 0.0f) {
                    float2 rel = pos.xz - orr_c.xz;
                    float r = max(length(rel), 0.25f);
                    float ang = atan2(rel.y, rel.x);
                    float u = saturate((pos.y - y0) / max(y1 - y0, 1.0f));
                    float sm = clamp(orr.spin_mult > 0.0f ? orr.spin_mult : 1.0f, 0.5f, 4.5f);
                    float d_ang = (0.28f + 0.65f * u) * sm * (((gid & 1u) != 0u) ? 1.0f : -0.7f);
                    ang += d_ang * dt;

                    float r_target = mix(from_lintel ? 5.0f : 9.8f, 3.4f + float(seed & 31u) * 0.14f, u);
                    r_target += orr.recoil_m * 0.85f * u;
                    /* Inhale pull / detonation kick */
                    if (orr.hit_age >= 0.0f && orr.hit_age < 0.09f) {
                        r_target *= 0.82f;
                    }
                    r = mix(r, r_target, 1.0f - exp(-1.2f * dt));
                    float rise = mix(0.65f, 1.45f, float(seed & 255u) * (1.0f / 255.0f)) * (0.85f + 0.45f * u);
                    pos.y += rise * dt;
                    pos.x = orr_c.x + cos(ang) * r;
                    pos.z = orr_c.z + sin(ang) * r;
                    q = vfx_quat_integrate(q, omega * (0.8f + 0.2f * sm), dt);
                    if (arch == VFX_MESH_OBSIDIAN) {
                        heat = clamp(mix(0.06f, 0.38f, u) + orr.flash_env * 0.5f, 0.0f, 1.0f);
                    }
                    if (pos.y > y1) {
                        mp = vfx_make_orrery_rock(gid, orr_c, frame.tick + 7u);
                        mp.pos_age.y = y0;
                        pos   = mp.pos_age.xyz;
                        scale = float(mp.vel_scale.w);
                        omega = float3(mp.omega_heat.xyz);
                        heat  = float(mp.omega_heat.w);
                        q     = vfx_unpack_quat_snorm16(mp.quat_snorm16);
                        seed  = (mp.meta >> 16u) & 0xFFFFu;
                        arch  = mp.meta & 0x7u;
                        sh    = scale >= 0.15f;
                    }
                    dirty = true;
                }
                float u_vis = saturate((pos.y - y0) / max(y1 - y0, 1.0f));
                fade = smoothstep(0.0f, 0.08f, u_vis) * (1.0f - smoothstep(0.88f, 1.0f, u_vis));
            } else if (cls == VFX_A4_CLS_LEAF) {
                /* Andersen-Pesavento-Wang (2005) quasi-steady 3D leaf flutter */
                bool is_ambient = (gid < VFX_A4_DEBRIS_BASE);
                if (dt > 0.0f) {
                    age += dt;
                    float3 f_acc = (force_count > 0u)
                        ? vfx_eval_forces_tg(pos, vel, VFX_POOL_MASK_A4, tg_forces, force_count)
                        : float3(0.0f);
                    if (sleep) {
                        if (dot(f_acc, f_acc) > 2.25f || batch->header.wind_gust > 1.35f) {
                            sleep = false;
                            vel += float3(0.0f, 1.2f, 0.0f) + f_acc * dt;
                        }
                    }
                    if (!sleep) {
                        float3 wv = vfx_eval_wind(pos, wind, batch->header.wind_gust, sim_t,
                                                  height_tex, lin_clamp) * leaf_wind_w;
                        float3 curl = vfx_sample_curl(pos, 0.055f, sim_t * 0.45f, curl_tex, lin_repeat).xyz;
                        float3 v_air = wv + curl * 1.4f;
                        float3 v_rel = vel - v_air;

                        /* Leaf-local frame: +Y = blade normal, +X = chord, +Z = span */
                        float4 qc = vfx_quat_conj(q);
                        float3 vl = vfx_quat_rot(qc, v_rel);
                        float3 wl = vfx_quat_rot(qc, omega);
                        float  spd = length(vl);
                        float  ut  = length(float2(vl.x, vl.z));
                        float  un  = vl.y;
                        float  inv_s = 1.0f / max(spd, 1e-4f);
                        float  sin_a = un * inv_s;
                        float  cos_a = ut * inv_s;
                        float  sin_2a = 2.0f * sin_a * cos_a;

                        /* Anisotropic quadratic drag (high normal, low tangential) */
                        const float kCdt = 0.22f;
                        const float kCdn = 2.15f;
                        float3 drag_l = -float3(kCdt * vl.x, kCdn * vl.y, kCdt * vl.z) * spd;

                        /* Quasi-steady translational + rotational circulation lift */
                        float2 t_hat = (ut > 1e-4f) ? (float2(vl.x, vl.z) / ut) : float2(1.0f, 0.0f);
                        float  gamma = 1.35f * spd * sin_2a + 0.28f * (wl.z * t_hat.x - wl.x * t_hat.y);
                        float3 lift_l = float3(-t_hat.x * un, ut, -t_hat.y * un) * (gamma * 0.65f);

                        /* Pitching/fluttering torque + linear/quadratic rotational damping */
                        float3 tau_l = float3(
                            -vl.z * un * 6.5f - (1.8f + 0.35f * fabs(wl.x)) * wl.x,
                            -1.2f * wl.y + 0.8f * sin(sim_t * 2.1f + float(seed)),
                             vl.x * un * 6.5f - (1.8f + 0.35f * fabs(wl.z)) * wl.z
                        );

                        float3 acc_w = vfx_quat_rot(q, drag_l + lift_l) + float3(0.0f, -2.35f, 0.0f) + f_acc;
                        acc_w = clamp(acc_w, float3(-35.0f), float3(35.0f));
                        vel = clamp(vel + acc_w * dt, float3(-22.0f), float3(22.0f));
                        wl  = clamp(wl + tau_l * dt, float3(-12.0f), float3(12.0f));
                        omega = vfx_quat_rot(q, wl);

                        pos += vel * dt;
                        q = vfx_quat_integrate(q, omega, dt);

                        float th = max(vfx_sample_height(pos.xz, height_tex, lin_clamp), water_y);
                        if (pos.y <= th + 0.03f) {
                            pos.y = th + 0.03f;
                            vel *= 0.25f;
                            vel.y = 0.0f;
                            omega *= 0.2f;
                            sleep = true;
                        }
                    }

                    bool oob = (pos.x < kLeafMinX - 10.0f || pos.x > kLeafMaxX + 10.0f ||
                                pos.z < kLeafMinZ - 10.0f || pos.z > kLeafMaxZ + 10.0f);
                    if ((inv_l > 0.0f && age * inv_l >= 1.0f) || oob) {
                        if (is_ambient) {
                            mp = vfx_make_autumn_leaf(gid - VFX_A4_LEAF_BASE, frame.tick + 31u,
                                                      water_y, height_tex, lin_clamp, true);
                            pos   = mp.pos_age.xyz;
                            ai    = vfx_unpack_age(mp.pos_age.w);
                            age   = ai.x; inv_l = ai.y;
                            vel   = float3(mp.vel_scale.xyz);
                            scale = float(mp.vel_scale.w);
                            omega = float3(mp.omega_heat.xyz);
                            q     = vfx_unpack_quat_snorm16(mp.quat_snorm16);
                            sleep = false;
                            seed  = (mp.meta >> 16u) & 0xFFFFu;
                        } else {
                            alive = false;
                        }
                    }
                    dirty = true;
                }
                if (alive && inv_l > 0.0f) {
                    float u = age * inv_l;
                    fade = smoothstep(0.0f, 0.04f, u) * (1.0f - smoothstep(0.90f, 1.0f, u));
                }
            } else {
                /* VFX_A4_CLS_DEBRIS: tumbling obsidian/crystal/rock shards */
                if (dt > 0.0f) {
                    age += dt;
                    if (inv_l <= 0.0f || age * inv_l >= 1.0f) {
                        alive = false;
                        dirty = true;
                    } else {
                        heat *= exp(-1.6f * dt);
                        float3 f_acc = (force_count > 0u)
                            ? vfx_eval_forces_tg(pos, vel, VFX_POOL_MASK_A4, tg_forces, force_count)
                            : float3(0.0f);
                        if (sleep && dot(f_acc, f_acc) > 6.25f) {
                            sleep = false;
                        }
                        if (!sleep) {
                            float prev_y = pos.y;
                            bool underwater = (pos.y < water_y);
                            float g = underwater ? -4.2f : -12.0f;
                            float drag = underwater ? 3.2f : 0.25f;
                            vel += (float3(0.0f, g, 0.0f) + f_acc) * dt;
                            vel *= exp(-drag * dt);
                            pos += vel * dt;
                            q = vfx_quat_integrate(q, omega, dt);
                            omega *= exp(-(underwater ? 2.5f : 0.15f) * dt);

                            /* Water crossing -> ripple + splash */
                            if (prev_y > water_y && pos.y <= water_y) {
                                float th = vfx_sample_height(pos.xz, height_tex, lin_clamp);
                                float t_hit = 1.0f;
                                float imp = clamp(scale * length(vel) * 0.65f, 0.08f, 1.4f);
                                if (vfx_collide_water(prev_y, pos, water_y, th, imp, ripple_imp, t_hit)) {
                                    ev_want = true;
                                    ev_thit = t_hit;
                                    ev_pos  = float3(pos.x, water_y + 0.03f, pos.z);
                                    ev_vel  = float3(vel.x * 0.25f, fabs(vel.y) * 0.4f, vel.z * 0.25f);
                                    ev_eng  = clamp(imp * 1.5f, 0.3f, 2.5f);
                                    ev_seed = vfx_pcg_hash(gid ^ (frame.tick * 747796405u));
                                    heat *= 0.2f;
                                }
                            }

                            /* Terrain bounce + sleep */
                            float3 hn = float3(0.0f, 1.0f, 0.0f);
                            bool out_slp = false;
                            bool hit_t = vfx_collide_terrain(pos, vel, scale * 0.65f, 0.38f, 0.42f,
                                                             height_tex, lin_clamp, hn, out_slp);
                            if (hit_t) {
                                bnc = min(bnc + 1u, 255u);
                                float3 vt = vel - hn * dot(vel, hn);
                                omega = cross(hn, vt) / max(scale, 0.06f) * 0.65f;
                                if (out_slp && bnc >= 2u) {
                                    vel   = float3(0.0f);
                                    omega = float3(0.0f);
                                    sleep = true;
                                }
                            } else {
                                float3 sn = float3(0.0f, 1.0f, 0.0f);
                                bool hit_s = vfx_collide_sdfs(pos, vel, scale * 0.65f, 0.45f,
                                                              orr_c, orr.core_scale, orr.theta0, sn);
                                if (!hit_s && scale >= 0.10f && ((frame.flags & VFX_FRAME_HAS_PREV_VP) != 0u)) {
                                    float3 dc = pos - cam_pos;
                                    if (dot(dc, dc) < 90.0f * 90.0f) {
                                        vfx_collide_ssdc(pos, vel, scale * 0.65f, dt, 0.38f,
                                                         frame, half_ssdc_z, pt_clamp, sn);
                                    }
                                }
                            }
                        }
                        dirty = true;
                    }
                }
                if (alive && inv_l > 0.0f) {
                    fade = 1.0f - smoothstep(0.82f, 1.0f, age * inv_l);
                }
            }

            if (dirty) {
                mp.pos_age      = float4(pos, vfx_pack_age(age, inv_l));
                mp.vel_scale    = half4(half3(clamp(vel, float3(-120.0f), float3(120.0f))), half(scale));
                mp.omega_heat   = half4(half3(clamp(omega, float3(-40.0f), float3(40.0f))), half(heat));
                mp.quat_snorm16 = vfx_pack_quat_snorm16(q);
                mp.meta         = vfx_pack_a4_meta(arch, cls, sleep, alive, sh, bnc, seed);
                a4[gid] = mp;
            }

            if (alive && fade > 0.01f) {
                float draw_scale = scale * fade;
                float z_pos = 0.0f;
                if (vfx_sphere_in_frustum(pos, draw_scale * 1.3f, view_mat, cull, frame, z_pos)) {
                    float k_px = (cull.lod_px.x > 0.0f)
                        ? cull.lod_px.x
                        : (0.5f * float(max(frame.height, 1u)) * max(fabs(frame.proj_mat[5]), 0.5f));
                    float d_px = (2.0f * draw_scale * k_px) / max(z_pos, VFX_NEAR_Z);
                    if (d_px >= 1.5f) {
                        uint lod = (arch == VFX_MESH_LEAF)
                            ? ((d_px < 8.0f  || z_pos > 28.0f) ? 1u : 0u)
                            : ((d_px < 14.0f || z_pos > 42.0f) ? 1u : 0u);
                        bucket = vfx_a4_bucket(arch, lod);
                        vis = true;
                    }
                }

                /* Hero shadow bucket: r >= 0.15 m, non-leaf, inside light_view_proj */
                if (arch != VFX_MESH_LEAF && draw_scale >= 0.15f) {
                    float4 lp = lvp * float4(pos, 1.0f);
                    if (fabs(lp.w) > 1e-5f) {
                        float3 lndc = lp.xyz / lp.w;
                        if (fabs(lndc.x) <= 1.05f && fabs(lndc.y) <= 1.05f &&
                            lndc.z >= -0.05f && lndc.z <= 1.05f) {
                            sh_vis = true;
                        }
                    }
                }

                if (vis || sh_vis) {
                    float3 aniso = float3(1.0f);
                    if (arch == VFX_MESH_CRYSTAL)       aniso = float3(0.65f, 1.45f, 0.65f);
                    else if (arch == VFX_MESH_OBSIDIAN) aniso = float3(1.15f, 0.72f, 0.92f);
                    else if (arch == VFX_MESH_LEAF)     aniso = float3(1.25f, 1.0f, 0.85f);
                    uint mat = (arch == VFX_MESH_OBSIDIAN) ? VFX_MAT_OBSIDIAN
                             : ((arch == VFX_MESH_CRYSTAL) ? VFX_MAT_ENERGY
                             : ((arch == VFX_MESH_LEAF)    ? VFX_MAT_WOOD : VFX_MAT_STONE));
                    uint flg = (sleep ? 1u : 0u) | (sh ? 2u : 0u);
                    draw_inst.pos_q          = float4(pos, as_type<float>(vfx_pack_quat_1010102(q)));
                    draw_inst.scale_xyz_heat = half4(half3(aniso * draw_scale), half(heat));
                    draw_inst.rgba8          = mp.rgba8;
                    draw_inst.mat_fade       = vfx_pack_a4_mat_fade(arch, mat, fade, flg, seed & 0xFFu);
                }
            }
        }
    }

    vfx_push_gpu_event(events, evt_quotas, &ctrls[VFX_CTRL_EVENTS].alive_out,
                       ev_want, VFX_EVT_SPLASH_WATER, 0u, VFX_MAT_WATER, 6u, ev_thit,
                       ev_pos, float3(0.0f, 1.0f, 0.0f), ev_vel, ev_eng, ev_seed, lane);

    uint alive_sum = simd_sum(alive ? 1u : 0u);
    if (lane == 0u && alive_sum > 0u) {
        atomic_fetch_add_explicit(&ctrls[VFX_CTRL_A4].alive_out, alive_sum, memory_order_relaxed);
    }

    /* 8 SIMD-compacted arch x LOD visible buckets */
    for (uint b = 0u; b < VFX_A4_BUCKET_COUNT; ++b) {
        uint dst = vfx_simd_append(&indirect->a4_counts[b], vis && (bucket == b),
                                   vfx_a4_bucket_cap(b), lane);
        if (dst != 0xFFFFFFFFu) {
            a4_vis[vfx_a4_bucket_base(b) + dst] = draw_inst;
        }
    }

    /* 4 SIMD-compacted hero shadow buckets (r >= 0.15 m) */
    for (uint a = 0u; a < VFX_A4_ARCH_COUNT; ++a) {
        uint sdst = vfx_simd_append(&indirect->a4_sh_counts[a], sh_vis && (arch == a),
                                    VFX_A4_SHADOW_BUCKET_CAP, lane);
        if (sdst != 0xFFFFFFFFu) {
            a4_shadow[a * VFX_A4_SHADOW_BUCKET_CAP + sdst] = draw_inst;
        }
    }
}

/* ============================================================================
 * 10. vfx_sim_a5 (864 threads, TG 64) — Ribbons (live-head + RMF) & Bolt descs
 * ============================================================================ */

static inline void vfx_ribbon_push_or_update(thread RibbonHdr64& hdr,
                                             device RibbonNode32* nodes,
                                             float3 new_pos, float sim_t,
                                             float half_w, float energy, uint tint,
                                             bool force_push) {
    uint head = hdr.head_cnt_base_capkind.x;
    uint cnt  = hdr.head_cnt_base_capkind.y;
    uint base = hdr.head_cnt_base_capkind.z;
    uint cap  = hdr.head_cnt_base_capkind.w & 0xFFFFu;
    uint mask = cap - 1u;
    float min_step = max(hdr.life_minstep.y, 0.04f);

    if (cnt == 0u) {
        float3 t0 = float3(0.0f, 0.0f, -1.0f);
        float3 r0, b0;
        vfx_make_basis(t0, r0, b0);
        RibbonNode32 nd;
        nd.pos_arc    = float4(new_pos, 0.0f);
        nd.spawn_t    = sim_t;
        nd.w_energy   = as_type<uint>(half2(half(half_w), half(energy)));
        nd.rmf_oct    = vfx_pack_oct_snorm16(r0);
        nd.tint_rgba8 = tint;
        nodes[base] = nd;
        hdr.head_cnt_base_capkind.x = 0u;
        hdr.head_cnt_base_capkind.y = 1u;
        hdr.prev_pos_arc = float4(new_pos, 0.0f);
        hdr.prev_tan_t   = float4(t0, sim_t);
        return;
    }

    uint anchor_idx = (cnt >= 2u) ? ((head + cap - 1u) & mask) : head;
    RibbonNode32 anchor = nodes[base + anchor_idx];
    float3 dp = new_pos - anchor.pos_arc.xyz;
    float dist = length(dp);
    float3 prev_t = vfx_safe_norm(hdr.prev_tan_t.xyz, float3(0.0f, 0.0f, -1.0f));
    float3 new_t  = (dist > 1e-4f) ? (dp / dist) : prev_t;
    float3 prev_r = vfx_unpack_oct_snorm16(anchor.rmf_oct);
    float3 new_r  = vfx_rmf_step(anchor.pos_arc.xyz, prev_t, prev_r, new_pos, new_t);
    float  new_arc = anchor.pos_arc.w + dist;

    RibbonNode32 nd;
    nd.pos_arc    = float4(new_pos, new_arc);
    nd.spawn_t    = sim_t;
    nd.w_energy   = as_type<uint>(half2(half(half_w), half(energy)));
    nd.rmf_oct    = vfx_pack_oct_snorm16(new_r);
    nd.tint_rgba8 = tint;

    if (cnt == 1u || force_push || dist >= min_step) {
        /* Distance-gated push (keeps previous live head committed) */
        if (cnt >= 2u) {
            RibbonNode32 cur_h = nodes[base + head];
            float3 dph = new_pos - cur_h.pos_arc.xyz;
            float dh = length(dph);
            if (dh > 1e-4f) {
                new_t = dph / dh;
                new_r = vfx_rmf_step(cur_h.pos_arc.xyz, prev_t,
                                     vfx_unpack_oct_snorm16(cur_h.rmf_oct), new_pos, new_t);
                nd.pos_arc.w = cur_h.pos_arc.w + dh;
                nd.rmf_oct   = vfx_pack_oct_snorm16(new_r);
            }
        }
        head = (head + 1u) & mask;
        cnt  = min(cnt + 1u, cap);
        nodes[base + head] = nd;
        hdr.head_cnt_base_capkind.x = head;
        hdr.head_cnt_base_capkind.y = cnt;
        hdr.prev_pos_arc = nd.pos_arc;
        hdr.prev_tan_t   = float4(new_t, sim_t);
    } else {
        /* Live-head overwrite */
        nodes[base + head] = nd;
        hdr.prev_pos_arc = nd.pos_arc;
        hdr.prev_tan_t.w = sim_t;
    }
}

kernel void vfx_sim_a5(
    constant VfxFrameGpu&   frame    [[buffer(VFX_B_FRAME)]],
    device const VfxBatch*  batch    [[buffer(VFX_B_BATCH)]],
    constant VfxEffectDesc* effects  [[buffer(VFX_B_EFFECTS)]],
    device PoolCtrl*        ctrls    [[buffer(VFX_B_CTRLS)]],
    device RibbonHdr64*     a5_hdrs  [[buffer(VFX_B_A5_HDRS)]],
    device RibbonNode32*    a5_nodes [[buffer(VFX_B_A5_NODES)]],
    device BoltDesc64*      a5_bolts [[buffer(VFX_B_A5_BOLTS)]],
    uint                    gid      [[thread_position_in_grid]],
    uint                    lane     [[thread_index_in_simdgroup]])
{
    bool paused = (batch->header.flags & VFX_HDR_PAUSED) != 0u;
    float sim_t = (batch->header.sim_time > 0.0f) ? batch->header.sim_time : frame.time;
    VfxOrreryState orr = batch->orrery;
    float3 orr_c = float3(
        (orr.cy != 0.0f) ? orr.cx : VFX_ORRERY_CX,
        (orr.cy != 0.0f) ? orr.cy : VFX_ORRERY_CY,
        (orr.cy != 0.0f) ? orr.cz : VFX_ORRERY_CZ
    );
    uint cmd_count = min(batch->header.cmd_count, VFX_MAX_CMDS);

    bool strip_active = false;
    if (gid < VFX_A5_STRIPS) {
        RibbonHdr64 hdr = a5_hdrs[gid];
        uint base = hdr.head_cnt_base_capkind.z;
        uint cap  = max(hdr.head_cnt_base_capkind.w & 0xFFFFu, 1u);
        uint mask = cap - 1u;

        if (gid < VFX_A5_ORRERY_RIBBONS) {
            /* 12 Orrery L4 orbiting Lissajous/Keplerian ribbons */
            if (!paused) {
                float cs = (orr.core_scale > 0.01f) ? orr.core_scale : 1.0f;
                float sm = (orr.spin_mult  > 0.01f) ? orr.spin_mult  : 1.0f;
                float3 hp = vfx_orrery_ribbon_pos(gid, sim_t, orr_c, cs, orr.recoil_m, sm);
                bool is_gold = (gid % 3u) == 0u;
                uint tint = is_gold
                    ? vfx_pack_rgba8(float4(1.0f, 0.72f, 0.28f, 1.0f))
                    : vfx_pack_rgba8(float4(1.00f, 0.18f, 0.06f, 1.0f));
                float hw = mix(0.08f, 0.16f, float(gid % 4u) / 3.0f) * (1.0f + 0.35f * orr.flash_env);
                float en = 1.35f + 2.2f * orr.flash_env;
                vfx_ribbon_push_or_update(hdr, a5_nodes, hp, sim_t, hw, en, tint, false);
                hdr.owner_state.y = VFX_RIBBON_EMIT;
                a5_hdrs[gid] = hdr;
            }
            strip_active = (hdr.head_cnt_base_capkind.y >= 2u);
        } else {
            /* Prune expired tail nodes */
            uint state = hdr.owner_state.y;
            uint cnt   = hdr.head_cnt_base_capkind.y;
            uint head  = hdr.head_cnt_base_capkind.x;
            float life = max(hdr.life_minstep.x, 0.05f);
            if (!paused && state != VFX_RIBBON_FREE && cnt > 0u) {
                while (cnt > 0u) {
                    uint oldest = (head + cap - (cnt - 1u)) & mask;
                    if (sim_t - a5_nodes[base + oldest].spawn_t >= life) {
                        --cnt;
                    } else {
                        break;
                    }
                }
                hdr.head_cnt_base_capkind.y = cnt;
                if (cnt == 0u && state == VFX_RIBBON_DRAIN) {
                    state = VFX_RIBBON_FREE;
                    hdr.owner_state.y = VFX_RIBBON_FREE;
                }
            }

            /* Consume matching CPU VFX_POOL_A5 ribbon command (deterministic owner->slot) */
            bool matched = false;
            if (!paused) {
                for (uint ci = 0u; ci < cmd_count; ++ci) {
                    VfxEmitterCmd cmd = batch->cmds[ci];
                    uint fx_id = min(vfx_cmd_effect_id(cmd.meta), VFX_MAX_EFFECTS - 1u);
                    constant const VfxEffectDesc& fx = effects[fx_id];
                    if (fx.pool_id != VFX_POOL_A5 || fx.render_mode != VFX_RENDER_RIBBON) continue;
                    uint prio  = vfx_cmd_prio(cmd.meta);
                    uint owner = cmd.seed;
                    uint target = (prio == VFX_PRIO_HERO)
                        ? (VFX_A5_ORRERY_RIBBONS + (owner % (VFX_A5_STRIPS_64_COUNT - VFX_A5_ORRERY_RIBBONS)))
                        : (VFX_A5_STRIPS_32_BASE + (owner % VFX_A5_STRIPS_32_COUNT));
                    if (target != gid) continue;

                    float3 p0 = float3(cmd.p0x, cmd.p0y, cmd.p0z);
                    float3 p1 = float3(cmd.p1x, cmd.p1y, cmd.p1z);
                    float sc  = (cmd.scale > 0.0f) ? cmd.scale : 1.0f;
                    float hw  = max((fx.size_birth > 0.0f ? fx.size_birth : 0.06f) * sc, 0.01f);
                    float en  = max(fx.emit_birth, 1.0f);
                    uint tint = (fx.col0 != 0u) ? fx.col0 : 0xFFFFFFFFu;
                    float nl  = (fx.life_max > 0.0f) ? fx.life_max : 0.45f;
                    uint kind = vfx_ac_arch(fx.atlas_child);

                    if (state != VFX_RIBBON_EMIT || hdr.owner_state.x != owner) {
                        hdr.head_cnt_base_capkind = uint4(0u, 0u, base, cap | ((kind & 0xFFu) << 16u));
                        hdr.owner_state  = uint2(owner, VFX_RIBBON_EMIT);
                        hdr.life_minstep = float2(nl, 0.18f);
                        vfx_ribbon_push_or_update(hdr, a5_nodes, p0, sim_t, hw, en, tint, true);
                        if (length(p1 - p0) > 1e-3f) {
                            vfx_ribbon_push_or_update(hdr, a5_nodes, p1, sim_t, hw, en, tint, true);
                        }
                        state = VFX_RIBBON_EMIT;
                    } else {
                        vfx_ribbon_push_or_update(hdr, a5_nodes, p1, sim_t, hw, en, tint, false);
                    }
                    matched = true;
                }
                if (!matched && state == VFX_RIBBON_EMIT && (sim_t - hdr.prev_tan_t.w) > 0.05f) {
                    hdr.owner_state.y = VFX_RIBBON_DRAIN;
                }
                a5_hdrs[gid] = hdr;
            }
            strip_active = (hdr.owner_state.y != VFX_RIBBON_FREE && hdr.head_cnt_base_capkind.y >= 2u);
        }
    }

    /* Update A5 BoltDesc64[0..63]: [0..24) Orrery L5 (8 idle / 24 on hit), [24..64) CPU cmds */
    if (gid < VFX_A5_BOLTS && !paused) {
        BoltDesc64 bd;
        bd.p0_w      = float4(0.0f);
        bd.p1_jit    = float4(0.0f);
        bd.halo_core = float4(0.0f);
        bd.seed_lvl  = uint2(0u, 0u);
        bd.age_fork  = float2(0.0f);

        if (gid < 24u) {
            bool on_hit = (orr.hit_age >= 0.0f && orr.hit_age < 1.35f) ||
                          (orr.flash_env > 0.05f) ||
                          (vfx_orrery_ring_hit(orr.tier_seed) != 0u);
            uint active_bolts = on_hit ? 24u : 8u;
            if (gid < active_bolts) {
                /* 24 Hz stepped seed + restrike flicker envelope */
                float t24 = sim_t * 24.0f + float(gid) * 0.37f;
                uint  step = uint(floor(max(t24, 0.0f)));
                float frac = fract(t24);
                uint3 h = vfx_pcg3d(uint3(gid + 1u, step, vfx_orrery_seed(orr.tier_seed) ^ 0xB017u));
                float duty = on_hit ? 0.92f : 0.68f;
                if (vfx_u01(h.x) < duty) {
                    float thetas[3] = { orr.theta0, orr.theta1, orr.theta2 };
                    float3 p0, p1;
                    float jit = 0.65f;
                    bool to_arch = (gid == 0u || gid == 1u) || (on_hit && gid >= 18u);
                    if (to_arch) {
                        /* Bridge outer ring / lower spire down to PROP_ARCH crown (0, 14, -48) */
                        float phi = vfx_u01(h.y) * kTwoPi;
                        p0 = (gid == 0u)
                            ? (orr_c + float3(0.0f, -3.2f, 0.0f))
                            : vfx_orrery_ring_point(orr_c, 0u, phi, thetas[0], orr.recoil_m);
                        float ax = (vfx_u01(h.z) * 2.0f - 1.0f) * 3.8f;
                        p1 = float3(VFX_ARCH_CX + ax, VFX_ARCH_CROWN_Y, VFX_ARCH_CZ);
                        jit = on_hit ? 1.55f : 1.05f;
                    } else if ((gid & 1u) == 0u) {
                        /* Bridge fracture gap along a single ring */
                        uint ri = gid % 3u;
                        float phi0 = float(h.y & 3u) * (kPi * 0.5f) + 0.12f;
                        float phi1 = phi0 + mix(0.42f, 0.95f, vfx_u01(h.z));
                        p0 = vfx_orrery_ring_point(orr_c, ri, phi0, thetas[ri], orr.recoil_m);
                        p1 = vfx_orrery_ring_point(orr_c, ri, phi1, thetas[ri], orr.recoil_m);
                        jit = 0.48f;
                    } else {
                        /* Bridge ring-to-ring or ring-to-orbiting-shard */
                        uint r0 = gid % 3u;
                        uint r1 = (r0 + 1u) % 3u;
                        float phi0 = vfx_u01(h.y) * kTwoPi;
                        float phi1 = phi0 + (vfx_u01(h.z) - 0.5f) * 0.9f;
                        p0 = vfx_orrery_ring_point(orr_c, r0, phi0, thetas[r0], orr.recoil_m);
                        if ((gid % 5u) == 1u) {
                            p1 = orr_c + vfx_rand_unit_vec(h.y, h.z) * (7.8f + orr.recoil_m);
                        } else {
                            p1 = vfx_orrery_ring_point(orr_c, r1, phi1, thetas[r1], orr.recoil_m);
                        }
                        jit = 0.62f;
                    }
                    uint tier = vfx_orrery_tier(orr.tier_seed);
                    uint pal  = (tier >= 2u && (gid & 3u) == 0u) ? VFX_RAMP_GOLD_EMBER : VFX_RAMP_VIOLET_CYAN;
                    float env = (1.0f - 0.45f * frac) * (on_hit ? (1.45f + orr.flash_env * 1.5f) : 1.0f);
                    bd.p0_w      = float4(p0, on_hit ? 0.055f : 0.036f);
                    bd.p1_jit    = float4(p1, jit);
                    bd.halo_core = float4(2.2f, 5.8f, 9.0f, 6.5f * env);
                    bd.seed_lvl  = uint2(h.x, 5u | (pal << 8u) | (1u << 16u));
                    bd.age_fork  = float2(frac, on_hit ? 0.35f : 0.20f);
                }
            }
        } else {
            uint slot_rel = gid - 24u;
            uint seen = 0u;
            for (uint ci = 0u; ci < cmd_count; ++ci) {
                VfxEmitterCmd cmd = batch->cmds[ci];
                uint fx_id = min(vfx_cmd_effect_id(cmd.meta), VFX_MAX_EFFECTS - 1u);
                constant const VfxEffectDesc& fx = effects[fx_id];
                if (fx.pool_id != VFX_POOL_A5 || fx.render_mode != VFX_RENDER_BOLT) continue;
                if ((seen % 40u) == slot_rel) {
                    float sc = (cmd.scale > 0.0f) ? cmd.scale : 1.0f;
                    float4 c = (fx.col0 != 0u) ? vfx_unpack_rgba8(fx.col0) : float4(1.0f, 0.42f, 0.10f, 1.0f);
                    uint pal = vfx_ac_ramp(fx.atlas_child);
                    bd.p0_w      = float4(cmd.p0x, cmd.p0y, cmd.p0z, max(fx.size_birth, 0.03f) * sc);
                    bd.p1_jit    = float4(cmd.p1x, cmd.p1y, cmd.p1z, max(cmd.radius, 0.5f));
                    bd.halo_core = float4(c.rgb * 6.0f, max(fx.emit_birth, 5.0f));
                    bd.seed_lvl  = uint2(cmd.seed ^ frame.tick, 5u | (pal << 8u) | (1u << 16u));
                    bd.age_fork  = float2(0.0f, 0.25f);
                }
                ++seen;
            }
        }
        a5_bolts[gid] = bd;
    }

    uint act_sum = simd_sum(strip_active ? 1u : 0u);
    if (lane == 0u && act_sum > 0u) {
        atomic_fetch_add_explicit(&ctrls[VFX_CTRL_A5_STRIP].alive_out, act_sum, memory_order_relaxed);
    }
}

/* ============================================================================
 * 11. vfx_emit_p0 (indirect disp_emit_p0, TG 256) — CPU emit A2 / A3 / A4
 * ============================================================================ */

kernel void vfx_emit_p0(
    constant VfxFrameGpu&     frame        [[buffer(VFX_B_FRAME)]],
    device const VfxBatch*    batch        [[buffer(VFX_B_BATCH)]],
    constant VfxEffectDesc*   effects      [[buffer(VFX_B_EFFECTS)]],
    device PoolCtrl*          ctrls        [[buffer(VFX_B_CTRLS)]],
    device const VfxEmitPlan* emit_plan    [[buffer(VFX_B_EMIT_PLAN)]],
    device Spark32*           a2_out       [[buffer(VFX_B_A2_OUT)]],
    device Puff48*            a3           [[buffer(VFX_B_A3)]],
    device const uint*        a3_dead      [[buffer(VFX_B_A3_DEAD)]],
    device uint*              a3_alive_out [[buffer(VFX_B_A3_ALIVE_OUT)]],
    device uint*              a3_keys_a    [[buffer(VFX_B_A3_KEYS_A)]],
    device MeshPart48*        a4           [[buffer(VFX_B_A4)]],
    uint                      gid          [[thread_position_in_grid]],
    uint                      lane         [[thread_index_in_simdgroup]])
{
    uint cpu_total = emit_plan->cpu_total;
    uint cmd_count = min(batch->header.cmd_count, VFX_MAX_CMDS);
    float dt = clamp(batch->header.sim_dt, 0.0f, 0.05f);
    float3 cam_pos = float3(frame.cam_x, frame.cam_y, frame.cam_z);

    bool is_a2 = false;
    bool is_a3 = false;
    bool is_a4 = false;

    Spark32    sp;
    Puff48     pf;
    MeshPart48 mp;
    sp.pos_age = float4(0.0f); sp.vel_width = half4(0.0h); sp.stretch_meta = 0u; sp.emit_rgb9e5 = 0u;
    pf.pos_age = float4(0.0f); pf.vel_rad = half4(0.0h); pf.rot_ang_op_heat = half4(0.0h);
    pf.albedo_rgba8 = 0u; pf.emit_rgb9e5 = 0u; pf.meta = 0u; pf.seed_sh = 0u;
    mp.pos_age = float4(0.0f); mp.vel_scale = half4(0.0h); mp.omega_heat = half4(0.0h);
    mp.quat_snorm16 = short4(0, 0, 0, 32767); mp.rgba8 = 0u; mp.meta = 0u;

    if (gid < cpu_total && cmd_count > 0u) {
        uint ci = vfx_bsearch_prefix(batch->cmd_prefix, cmd_count, gid);
        if (ci < cmd_count) {
            VfxEmitterCmd cmd = batch->cmds[ci];
            uint fx_id = min(vfx_cmd_effect_id(cmd.meta), VFX_MAX_EFFECTS - 1u);
            constant const VfxEffectDesc& fx = effects[fx_id];
            uint pool = fx.pool_id;
            if ((fx.flags & VFX_EF_NO_SPAWN) == 0u &&
                (pool == VFX_POOL_A2 || pool == VFX_POOL_A3 || pool == VFX_POOL_A4)) {
                uint prev_pfx = (ci > 0u) ? batch->cmd_prefix[ci - 1u] : 0u;
                uint li = gid - prev_pfx;
                uint3 h0 = vfx_pcg3d(uint3(cmd.seed, li, frame.tick ^ 0xA2A3A4u));
                uint3 h1 = vfx_pcg3d(uint3(h0.x, h0.y, h0.z ^ 0x9E3779B9u));
                uint3 h2 = vfx_pcg3d(uint3(h1.z, h0.x, li + 7u));

                uint cflags = vfx_cmd_flags(cmd.meta);
                uint mat    = vfx_cmd_mat(cmd.meta);
                float t0 = vfx_cmd_t0(cmd.meta);
                float t1 = max(t0, vfx_cmd_t1(cmd.meta));
                float s  = (float(li) + vfx_u01(h2.x)) / float(max(cmd.count, 1u));
                float u_frame = mix(t0, t1, s);

                float3 p0 = float3(cmd.p0x, cmd.p0y, cmd.p0z);
                float3 p1 = float3(cmd.p1x, cmd.p1y, cmd.p1z);
                float3 base_pos = ((cflags & (VFX_CMD_SWEPT | VFX_CMD_BALLISTIC)) != 0u)
                    ? mix(p0, p1, s) : p0;
                if ((cflags & VFX_CMD_BALLISTIC) != 0u) {
                    /* Parabolic arc: mix(p0,p1,s) - 0.5*g*dt^2*s*(1-s), g = (0, -14.5, 0) */
                    base_pos.y += 0.5f * kArrowGravity * (dt * dt) * s * (1.0f - s);
                }

                float3 nrm = vfx_unpack_oct_snorm16(cmd.normal_oct);
                float3 off, dir;
                vfx_sample_shape(fx.shape_kind, (cflags & VFX_CMD_SHELL) != 0u,
                                 fx.shape_r0, fx.shape_r1, cmd.radius, fx.spread_rad,
                                 nrm, p0, p1, h0, h1, off, dir);

                float sc = (cmd.scale > 0.0f) ? cmd.scale : 1.0f;
                float spd_sc = (cmd.speed_scale > 0.0f) ? cmd.speed_scale : 1.0f;
                float spd = mix(fx.speed_min, max(fx.speed_max, fx.speed_min), vfx_u01(h2.y)) * spd_sc;
                float3 vel = dir * spd + float3(cmd.vx, cmd.vy, cmd.vz) * fx.inherit_vel;
                float3 pos = base_pos + off;
                float life = max(mix(fx.life_min, max(fx.life_max, fx.life_min), vfx_u01(h2.z)), 0.05f);

                /* Sub-frame dt_rem pre-integration */
                float dt_rem = (1.0f - u_frame) * dt;
                vel.y += (-kGravity * fx.gravity_scale + fx.buoyancy) * dt_rem;
                vel   *= exp(-max(fx.drag, 0.0f) * dt_rem);
                pos   += vel * dt_rem;
                float age = min(dt_rem, life * 0.95f);

                float4 c0 = (fx.col0 != 0u) ? vfx_unpack_rgba8(fx.col0) : float4(1.0f);
                uint arch = vfx_ac_arch(fx.atlas_child);
                uint ramp = vfx_ac_ramp(fx.atlas_child);

                if (pool == VFX_POOL_A2) {
                    is_a2 = true;
                    float hw = max((fx.size_birth > 0.0f ? fx.size_birth : 0.02f) * sc, 0.004f);
                    float st = (fx.stretch > 0.0f) ? fx.stretch : 0.028f;
                    uint kind = (fx_id == VFX_FX_ORRERY_SPARK) ? 2u : (arch & 0xFu);
                    sp.pos_age      = float4(pos, vfx_pack_age(age, 1.0f / life));
                    sp.vel_width    = half4(half3(clamp(vel, float3(-180.0f), float3(180.0f))), half(hw));
                    sp.stretch_meta = vfx_pack_spark_meta(st, kind, mat, h0.x & 0xFFu);
                    sp.emit_rgb9e5  = vfx_pack_rgb9e5(c0.rgb * max(fx.emit_birth, 1.0f));
                } else if (pool == VFX_POOL_A3) {
                    is_a3 = true;
                    float rad = max((fx.size_birth > 0.0f ? fx.size_birth : 0.45f) * sc, 0.05f);
                    float rot = vfx_u01(h0.x) * kTwoPi;
                    float av  = (vfx_u01(h0.y) * 2.0f - 1.0f) * 1.4f;
                    float heat = (fx.emit_birth > 0.25f) ? saturate(fx.emit_birth * 0.25f) : 0.0f;
                    pf.pos_age         = float4(pos, vfx_pack_age(age, 1.0f / life));
                    pf.vel_rad         = half4(half3(clamp(vel, float3(-100.0f), float3(100.0f))), half(rad));
                    pf.rot_ang_op_heat = half4(half(rot), half(av), half(c0.a), half(heat));
                    pf.albedo_rgba8    = vfx_pack_rgba8(c0);
                    pf.emit_rgb9e5     = vfx_pack_rgb9e5(c0.rgb * max(fx.emit_birth, 0.0f));
                    pf.meta            = vfx_pack_puff_meta(arch & 3u, h1.x & 0xFFu, ramp, fx.flags & 0xFFFFu);
                    pf.seed_sh         = (h0.z & 0xFFFFu) | ((fx_id & 0xFFu) << 16u);
                } else {
                    is_a4 = true;
                    uint m_arch = min(arch, VFX_A4_ARCH_COUNT - 1u);
                    uint cls = (m_arch == VFX_MESH_LEAF) ? VFX_A4_CLS_LEAF : VFX_A4_CLS_DEBRIS;
                    float msc = max((fx.size_birth > 0.0f ? fx.size_birth : 0.12f) * sc, 0.02f);
                    float3 omega = vfx_rand_unit_vec(h1.x, h1.y) * mix(3.0f, 14.0f, vfx_u01(h2.y));
                    float heat = saturate(fx.emit_birth * 0.2f);
                    mp.pos_age      = float4(pos, vfx_pack_age(age, 1.0f / life));
                    mp.vel_scale    = half4(half3(clamp(vel, float3(-120.0f), float3(120.0f))), half(msc));
                    mp.omega_heat   = half4(half3(omega), half(heat));
                    mp.quat_snorm16 = vfx_pack_quat_snorm16(vfx_rand_quat(h2));
                    mp.rgba8        = vfx_pack_rgba8(c0);
                    mp.meta         = vfx_pack_a4_meta(m_arch, cls, false, true,
                                                       (m_arch != VFX_MESH_LEAF) && (msc >= 0.15f),
                                                       0u, h0.x & 0xFFFFu);
                }
            }
        }
    }

    /* A2 append */
    uint a2_dst = vfx_simd_append(&ctrls[VFX_CTRL_A2].alive_out, is_a2, VFX_A2_CAP, lane);
    if (a2_dst != 0xFFFFFFFFu) a2_out[a2_dst] = sp;

    /* A3 underflow-proof dead-list pop (dead_count is immutable during emit_p0;
     * vfx_finalize_inpass subtracts min(gpu_spawn_req, dead_count)). */
    uint cur_dead = min(atomic_load_explicit(&ctrls[VFX_CTRL_A3].dead_count, memory_order_relaxed), VFX_A3_CAP);
    uint pop_rank = vfx_simd_append(&ctrls[VFX_CTRL_A3].gpu_spawn_req, is_a3, cur_dead, lane);
    bool got_a3   = (pop_rank != 0xFFFFFFFFu);
    uint a3_slot  = got_a3 ? a3_dead[cur_dead - 1u - pop_rank] : 0u;
    uint a3_adst  = vfx_simd_append(&ctrls[VFX_CTRL_A3].alive_out, got_a3, VFX_A3_CAP, lane);
    bool a3_ok    = got_a3 && (a3_adst != 0xFFFFFFFFu);
    uint a3_kdst  = vfx_simd_append(&ctrls[VFX_CTRL_A3].vis_count, a3_ok, VFX_A3_CAP, lane);
    if (a3_ok) {
        a3[a3_slot] = pf;
        a3_alive_out[a3_adst] = a3_slot;
        if (a3_kdst != 0xFFFFFFFFu) {
            a3_keys_a[a3_kdst] = vfx_a3_sort_key(pf.pos_age.xyz, cam_pos, a3_slot);
        }
    }

    /* A4 debris pow2 overwrite ring (ring_head committed in vfx_finalize_inpass) */
    uint a4_off = vfx_simd_append(&ctrls[VFX_CTRL_A4].gpu_spawn_req, is_a4, 0x7FFFFFFFu, lane);
    if (a4_off != 0xFFFFFFFFu) {
        uint slot = VFX_A4_DEBRIS_BASE + ((ctrls[VFX_CTRL_A4].ring_head + a4_off) & (VFX_A4_DEBRIS_CAP - 1u));
        a4[slot] = mp;
    }
}

/* ============================================================================
 * 12. vfx_ribbon_prep (1 SIMD/strip, 864*32) — RMF parity scan + segref emit
 * ============================================================================ */

kernel void vfx_ribbon_prep(
    constant VfxFrameGpu&     frame      [[buffer(VFX_B_FRAME)]],
    device PoolCtrl*          ctrls      [[buffer(VFX_B_CTRLS)]],
    device const RibbonHdr64* a5_hdrs    [[buffer(VFX_B_A5_HDRS)]],
    device RibbonNode32*      a5_nodes   [[buffer(VFX_B_A5_NODES)]],
    device uint*              a5_segrefs [[buffer(VFX_B_A5_SEGREFS)]],
    uint                      gid        [[thread_position_in_grid]],
    uint                      lane       [[thread_index_in_simdgroup]])
{
    (void)frame;
    uint strip_idx = gid >> 5u;
    if (strip_idx >= VFX_A5_STRIPS) return;

    RibbonHdr64 hdr = a5_hdrs[strip_idx];
    uint state = hdr.owner_state.y;
    uint cap   = max(hdr.head_cnt_base_capkind.w & 0xFFFFu, 1u);
    uint cnt   = min(hdr.head_cnt_base_capkind.y, cap);
    if (state == VFX_RIBBON_FREE || cnt < 2u) return;

    uint head   = hdr.head_cnt_base_capkind.x;
    uint base   = hdr.head_cnt_base_capkind.z;
    uint mask   = cap - 1u;
    uint oldest = (head + cap - (cnt - 1u)) & mask;

    /* 1-SIMD parity scan on RMF normals (up to 64 nodes = 2 waves of 32) -> zero bowties.
     * last_r carries the already-flipped node 31 normal into wave 1, so no separate carry bit. */
    float3 last_r = float3(0.0f, 1.0f, 0.0f);
    for (uint w = 0u; w < 2u; ++w) {
        uint k = (w << 5u) + lane;
        bool valid = (k < cnt);
        uint nidx = base + ((oldest + min(k, cnt - 1u)) & mask);
        float3 r = valid ? vfx_unpack_oct_snorm16(a5_nodes[nidx].rmf_oct) : last_r;
        float3 prev_r = simd_shuffle(r, ushort(lane > 0u ? lane - 1u : 0u));
        if (lane == 0u) prev_r = (w == 0u) ? r : last_r;
        uint flip = (valid && k > 0u && dot(r, prev_r) < 0.0f) ? 1u : 0u;
        uint pfx  = simd_prefix_inclusive_sum(flip) & 1u;
        if (valid && pfx != 0u) {
            r = -r;
            a5_nodes[nidx].rmf_oct = vfx_pack_oct_snorm16(r);
        }
        last_r = simd_shuffle(r, 31u);
        if (cnt <= 32u) break;
    }

    /* Emit segment refs: (strip_idx << 8) | seg_idx, seg_idx in [0, cnt - 2] */
    uint seg_cnt = cnt - 1u;
    for (uint w = 0u; w < 2u; ++w) {
        uint s = (w << 5u) + lane;
        bool emit = (s < seg_cnt);
        uint dst = vfx_simd_append(&ctrls[VFX_CTRL_A5_STRIP].vis_count, emit, VFX_A5_NODES, lane);
        if (dst != 0xFFFFFFFFu) {
            a5_segrefs[dst] = (strip_idx << 8u) | (s & 0xFFu);
        }
        if (seg_cnt <= 32u) break;
    }
}

/* ============================================================================
 * 13. vfx_lightning_gen (1 SIMD/bolt, 64*32) — 5-level midpoint displacement
 * ============================================================================ */

kernel void vfx_lightning_gen(
    constant VfxFrameGpu&    frame       [[buffer(VFX_B_FRAME)]],
    device const VfxBatch*   batch       [[buffer(VFX_B_BATCH)]],
    device PoolCtrl*         ctrls       [[buffer(VFX_B_CTRLS)]],
    device const BoltDesc64* a5_bolts    [[buffer(VFX_B_A5_BOLTS)]],
    device BoltSeg32*        a5_boltsegs [[buffer(VFX_B_A5_BOLTSEGS)]],
    uint                     gid         [[thread_position_in_grid]],
    uint                     lane        [[thread_index_in_simdgroup]])
{
    (void)frame;
    uint bolt_idx = gid >> 5u;
    if (bolt_idx >= VFX_A5_BOLTS) return;

    BoltDesc64 b = a5_bolts[bolt_idx];
    uint active = (b.seed_lvl.y >> 16u) & 0xFFu;
    if (active == 0u) return;

    float3 p0   = b.p0_w.xyz;
    float  w0   = max(b.p0_w.w, 0.005f);
    float3 p1   = b.p1_jit.xyz;
    float  jit  = b.p1_jit.w;
    float  core = b.halo_core.w * (1.0f + 0.15f * batch->orrery.flash_env);
    uint   seed = b.seed_lvl.x;
    uint   lvls = clamp(b.seed_lvl.y & 0xFFu, 1u, 5u);
    uint   pal  = (b.seed_lvl.y >> 8u) & 0xFFu;
    float  fork_prob = saturate(b.age_fork.y);

    /* 33 points: lane i holds pt[i] (0..31), uniform p1 is pt[32] */
    float3 pt = mix(p0, p1, float(lane) * (1.0f / 32.0f));
    float amp = jit;

    for (uint L = 0u; L < 5u; ++L) {
        uint step   = 16u >> L;
        uint stride = step << 1u;
        ushort li   = ushort((lane >= step) ? (lane - step) : 0u);
        uint   ri   = lane + step;
        float3 a    = simd_shuffle(pt, li);
        float3 c_sh = simd_shuffle(pt, ushort(min(ri, 31u)));
        float3 c    = (ri < 32u) ? c_sh : p1;

        if (L < lvls && ((lane & (stride - 1u)) == step)) {
            float3 mid = 0.5f * (a + c);
            float3 dir = vfx_safe_norm(c - a, float3(0.0f, 1.0f, 0.0f));
            float3 u, v;
            vfx_make_basis(dir, u, v);
            uint3 h = vfx_pcg3d(uint3(seed, L + 1u, lane));
            float rx = vfx_u01(h.x) * 2.0f - 1.0f;
            float ry = vfx_u01(h.y) * 2.0f - 1.0f;
            pt = mid + (u * rx + v * ry) * amp;
        }
        amp *= 0.58f; /* SYNTHESIS §6: 0.58^L */
    }

    float3 next_sh = simd_shuffle(pt, ushort(min(lane + 1u, 31u)));
    float3 pt_b    = (lane < 31u) ? next_sh : p1;

    float ua = float(lane) * (1.0f / 32.0f);
    float ub = float(lane + 1u) * (1.0f / 32.0f);
    float ta = 0.45f + 0.55f * sin(ua * kPi);
    float tb = 0.45f + 0.55f * sin(ub * kPi);
    uint  u8 = uint(round(0.5f * (ua + ub) * 255.0f));

    uint dst = vfx_simd_append(&ctrls[VFX_CTRL_A5_BOLT].vis_count, true, VFX_A5_SEGS, lane);
    if (dst != 0xFFFFFFFFu) {
        BoltSeg32 seg;
        seg.a_wab = float4(pt, as_type<float>(half2(half(w0 * ta), half(w0 * tb))));
        uint eup  = uint(as_type<ushort>(half(core))) | ((u8 & 0xFFu) << 16u) | ((pal & 0xFFu) << 24u);
        seg.b_eup = float4(pt_b, as_type<float>(eup));
        a5_boltsegs[dst] = seg;
    }

    /* Short 2-segment jagged secondary forks */
    uint3 hf = vfx_pcg3d(uint3(seed ^ 0xF02Cu, lane, bolt_idx));
    bool do_fork = (lane >= 4u && lane <= 26u && ((lane & 3u) == 0u) && (vfx_u01(hf.x) < fork_prob));
    float3 f_mid = pt;
    float3 f_end = pt;
    if (do_fork) {
        float3 trunk = vfx_safe_norm(p1 - p0, float3(0.0f, -1.0f, 0.0f));
        float  flen  = clamp(length(p1 - p0) * 0.14f, 0.35f, 2.2f);
        float3 fdir  = vfx_safe_norm(trunk * 0.65f + vfx_rand_unit_vec(hf.y, hf.z) * 0.85f, trunk);
        f_mid = pt + fdir * (flen * 0.55f);
        float3 fdir2 = vfx_safe_norm(fdir + vfx_rand_unit_vec(hf.z, hf.x) * 0.55f, fdir);
        f_end = f_mid + fdir2 * (flen * 0.45f);
    }

    uint fd0 = vfx_simd_append(&ctrls[VFX_CTRL_A5_BOLT].vis_count, do_fork, VFX_A5_SEGS, lane);
    if (fd0 != 0xFFFFFFFFu) {
        BoltSeg32 seg;
        seg.a_wab = float4(pt, as_type<float>(half2(half(w0 * 0.55f), half(w0 * 0.28f))));
        uint eup  = uint(as_type<ushort>(half(core * 0.55f))) | ((u8 & 0xFFu) << 16u) | ((pal & 0xFFu) << 24u);
        seg.b_eup = float4(f_mid, as_type<float>(eup));
        a5_boltsegs[fd0] = seg;
    }
    uint fd1 = vfx_simd_append(&ctrls[VFX_CTRL_A5_BOLT].vis_count, do_fork, VFX_A5_SEGS, lane);
    if (fd1 != 0xFFFFFFFFu) {
        BoltSeg32 seg;
        seg.a_wab = float4(f_mid, as_type<float>(half2(half(w0 * 0.28f), half(0.005f))));
        uint eup  = uint(as_type<ushort>(half(core * 0.28f))) | ((u8 & 0xFFu) << 16u) | ((pal & 0xFFu) << 24u);
        seg.b_eup = float4(f_end, as_type<float>(eup));
        a5_boltsegs[fd1] = seg;
    }
}

/* ============================================================================
 * 14. vfx_sort_a3_bitonic (1 TG x 1024, in-place for N <= 4096, 16 KiB TG mem)
 * ============================================================================ */

kernel void vfx_sort_a3_bitonic(
    device PoolCtrl* ctrls     [[buffer(VFX_B_CTRLS)]],
    device uint*     a3_keys_a [[buffer(VFX_B_A3_KEYS_A)]],
    uint             tid       [[thread_index_in_threadgroup]],
    uint             tg_size   [[threads_per_threadgroup]])
{
    threadgroup uint s_keys[kVfxBitonicMax];

    uint n = min(atomic_load_explicit(&ctrls[VFX_CTRL_A3].vis_count, memory_order_relaxed), VFX_A3_CAP);
    if (n <= 1u || n > kVfxBitonicMax) return;

    uint m = 1u;
    while (m < n) m <<= 1u;

    uint stride = max(tg_size, 1u);
    for (uint i = tid; i < m; i += stride) {
        s_keys[i] = (i < n) ? a3_keys_a[i] : 0xFFFFFFFFu;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    uint half_m = m >> 1u;
    for (uint k = 2u; k <= m; k <<= 1u) {
        for (uint j = k >> 1u; j > 0u; j >>= 1u) {
            for (uint p = tid; p < half_m; p += stride) {
                uint low = p & (j - 1u);
                uint i   = ((p - low) << 1u) | low;
                uint ixj = i | j;
                bool asc = ((i & k) == 0u);
                uint a   = s_keys[i];
                uint b   = s_keys[ixj];
                if ((a > b) == asc) {
                    s_keys[i]   = b;
                    s_keys[ixj] = a;
                }
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }
    }

    for (uint i = tid; i < n; i += stride) {
        a3_keys_a[i] = s_keys[i];
    }
}

/* ============================================================================
 * 15-17. vfx_sort_a3_{count,scan,scatter} — 4-bit RTS radix sort (NO Onesweep!)
 *        Bin-major histogram: radix_hist[bin * num_groups + group_id]
 * ============================================================================ */

kernel void vfx_sort_a3_count(
    device PoolCtrl*        ctrls      [[buffer(VFX_B_CTRLS)]],
    device const uint*      keys_in    [[buffer(VFX_B_A3_KEYS_A)]],
    device uint*            radix_hist [[buffer(VFX_B_RADIX_HIST)]],
    constant VfxSortParams& params     [[buffer(VFX_B_PARAMS)]],
    uint                    gid        [[thread_position_in_grid]],
    uint                    tid        [[thread_index_in_threadgroup]],
    uint                    tgid       [[threadgroup_position_in_grid]],
    uint                    lane       [[thread_index_in_simdgroup]],
    uint                    sg_id      [[simdgroup_index_in_threadgroup]])
{
    threadgroup uint sg_hist[8][kVfxRadixBins];

    uint num_groups = clamp(params.num_groups, 1u, kVfxRadixMaxTgs);
    if (tgid >= num_groups) return;

    uint n = min(atomic_load_explicit(&ctrls[VFX_CTRL_A3].vis_count, memory_order_relaxed), VFX_A3_CAP);
    if (params.count > 0u) n = min(n, params.count);

    bool valid = (gid < n);
    uint d = valid ? ((keys_in[gid] >> (16u + params.shift)) & 0xFu) : 0u;

    uint mv = uint(simd_vote::vote_t(simd_ballot(valid)));
    uint m0 = uint(simd_vote::vote_t(simd_ballot((d & 1u) != 0u)));
    uint m1 = uint(simd_vote::vote_t(simd_ballot((d & 2u) != 0u)));
    uint m2 = uint(simd_vote::vote_t(simd_ballot((d & 4u) != 0u)));
    uint m3 = uint(simd_vote::vote_t(simd_ballot((d & 8u) != 0u)));

    if (lane < kVfxRadixBins && sg_id < 8u) {
        uint bm = mv
            & (((lane & 1u) != 0u) ? m0 : ~m0)
            & (((lane & 2u) != 0u) ? m1 : ~m1)
            & (((lane & 4u) != 0u) ? m2 : ~m2)
            & (((lane & 8u) != 0u) ? m3 : ~m3);
        sg_hist[sg_id][lane] = popcount(bm);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (tid < kVfxRadixBins) {
        uint sum = 0u;
        for (uint s = 0u; s < 8u; ++s) sum += sg_hist[s][tid];
        radix_hist[tid * num_groups + tgid] = sum;
    }
}

kernel void vfx_sort_a3_scan(
    device uint*            radix_hist [[buffer(VFX_B_RADIX_HIST)]],
    constant VfxSortParams& params     [[buffer(VFX_B_PARAMS)]],
    uint                    tid        [[thread_index_in_threadgroup]],
    uint                    lane       [[thread_index_in_simdgroup]],
    uint                    sg_id      [[simdgroup_index_in_threadgroup]])
{
    threadgroup uint sg_sums[8];
    threadgroup uint tg_carry;

    uint num_groups = clamp(params.num_groups, 1u, kVfxRadixMaxTgs);
    uint total = kVfxRadixBins * num_groups; /* <= 1024 */

    if (tid == 0u) tg_carry = 0u;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    for (uint base = 0u; base < total; base += 256u) {
        uint idx = base + tid;
        uint val = (idx < total) ? radix_hist[idx] : 0u;
        uint inc = simd_prefix_inclusive_sum(val);
        if (lane == 31u && sg_id < 8u) sg_sums[sg_id] = inc;
        threadgroup_barrier(mem_flags::mem_threadgroup);

        uint sg_off = 0u;
        for (uint s = 0u; s < sg_id; ++s) sg_off += sg_sums[s];
        uint excl = tg_carry + sg_off + (inc - val);
        if (idx < total) radix_hist[idx] = excl;

        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (tid == 255u) tg_carry = excl + val;
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }
}

kernel void vfx_sort_a3_scatter(
    device PoolCtrl*        ctrls      [[buffer(VFX_B_CTRLS)]],
    device const uint*      keys_in    [[buffer(VFX_B_A3_KEYS_A)]],
    device uint*            keys_out   [[buffer(VFX_B_A3_KEYS_B)]],
    device const uint*      radix_hist [[buffer(VFX_B_RADIX_HIST)]],
    constant VfxSortParams& params     [[buffer(VFX_B_PARAMS)]],
    uint                    gid        [[thread_position_in_grid]],
    uint                    tid        [[thread_index_in_threadgroup]],
    uint                    tgid       [[threadgroup_position_in_grid]],
    uint                    lane       [[thread_index_in_simdgroup]],
    uint                    sg_id      [[simdgroup_index_in_threadgroup]])
{
    threadgroup uint sg_off[8][kVfxRadixBins];

    uint num_groups = clamp(params.num_groups, 1u, kVfxRadixMaxTgs);
    if (tgid >= num_groups) return;

    uint n = min(atomic_load_explicit(&ctrls[VFX_CTRL_A3].vis_count, memory_order_relaxed), VFX_A3_CAP);
    if (params.count > 0u) n = min(n, params.count);

    bool valid = (gid < n);
    uint key = valid ? keys_in[gid] : 0xFFFFFFFFu;
    uint d   = (key >> (16u + params.shift)) & 0xFu;

    uint mv = uint(simd_vote::vote_t(simd_ballot(valid)));
    uint m0 = uint(simd_vote::vote_t(simd_ballot((d & 1u) != 0u)));
    uint m1 = uint(simd_vote::vote_t(simd_ballot((d & 2u) != 0u)));
    uint m2 = uint(simd_vote::vote_t(simd_ballot((d & 4u) != 0u)));
    uint m3 = uint(simd_vote::vote_t(simd_ballot((d & 8u) != 0u)));

    if (lane < kVfxRadixBins && sg_id < 8u) {
        uint bm = mv
            & (((lane & 1u) != 0u) ? m0 : ~m0)
            & (((lane & 2u) != 0u) ? m1 : ~m1)
            & (((lane & 4u) != 0u) ? m2 : ~m2)
            & (((lane & 8u) != 0u) ? m3 : ~m3);
        sg_off[sg_id][lane] = popcount(bm);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (tid < kVfxRadixBins) {
        uint run = radix_hist[tid * num_groups + tgid];
        for (uint s = 0u; s < 8u; ++s) {
            uint c = sg_off[s][tid];
            sg_off[s][tid] = run;
            run += c;
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (valid && sg_id < 8u) {
        uint eq = mv
            & (((d & 1u) != 0u) ? m0 : ~m0)
            & (((d & 2u) != 0u) ? m1 : ~m1)
            & (((d & 4u) != 0u) ? m2 : ~m2)
            & (((d & 8u) != 0u) ? m3 : ~m3);
        uint lower = (lane == 0u) ? 0u : ((1u << lane) - 1u);
        uint rank  = popcount(eq & lower);
        uint dst   = sg_off[sg_id][d] + rank;
        if (dst < n) keys_out[dst] = key;
    }
}

/* ============================================================================
 * 18. vfx_finalize_inpass (1 TG x 32) — Clamp counters, commit rings, draw args
 * ============================================================================ */

kernel void vfx_finalize_inpass(
    constant VfxFrameGpu&     frame     [[buffer(VFX_B_FRAME)]],
    device PoolCtrl*          ctrls     [[buffer(VFX_B_CTRLS)]],
    device VfxIndirectTable*  indirect  [[buffer(VFX_B_INDIRECT)]],
    device const VfxEmitPlan* emit_plan [[buffer(VFX_B_EMIT_PLAN)]],
    device VfxStats*          stats     [[buffer(VFX_B_STATS)]],
    constant uint4*           a4_slices [[buffer(VFX_B_A4_SLICES)]],
    uint                      tid       [[thread_index_in_threadgroup]])
{
    /* VfxMeshSlice = { x: indexOffset, y: indexCount, z: baseVertex, w: vertexCount } */
    if (tid < VFX_A4_BUCKET_COUNT) {
        uint cnt = min(atomic_load_explicit(&indirect->a4_counts[tid], memory_order_relaxed),
                       vfx_a4_bucket_cap(tid));
        atomic_store_explicit(&indirect->a4_counts[tid], cnt, memory_order_relaxed);
        uint4 sl = a4_slices[tid];
        indirect->a4_draw[tid] = { sl.y, cnt, sl.x, int(sl.z), vfx_a4_bucket_base(tid) };
    }

    if (tid < VFX_A4_ARCH_COUNT) {
        uint scnt = min(atomic_load_explicit(&indirect->a4_sh_counts[tid], memory_order_relaxed),
                        VFX_A4_SHADOW_BUCKET_CAP);
        atomic_store_explicit(&indirect->a4_sh_counts[tid], scnt, memory_order_relaxed);
        /* Hero shadow casters always render LOD1 (arch * 2 + 1) */
        uint4 sl = a4_slices[tid * 2u + 1u];
        indirect->a4_shadow[tid] = { sl.y, scnt, sl.x, int(sl.z), tid * VFX_A4_SHADOW_BUCKET_CAP };
    }

    if (tid == 0u) {
        uint raw_a2 = atomic_load_explicit(&ctrls[VFX_CTRL_A2].alive_out, memory_order_relaxed);
        uint a2_cnt = min(raw_a2, VFX_A2_CAP);
        atomic_store_explicit(&ctrls[VFX_CTRL_A2].alive_out, a2_cnt, memory_order_relaxed);
        indirect->a2_draw = { 4u, a2_cnt, 0u, 0u };

        uint a3_alive = min(atomic_load_explicit(&ctrls[VFX_CTRL_A3].alive_out, memory_order_relaxed), VFX_A3_CAP);
        uint a3_vis   = min(atomic_load_explicit(&ctrls[VFX_CTRL_A3].vis_count, memory_order_relaxed), VFX_A3_CAP);
        atomic_store_explicit(&ctrls[VFX_CTRL_A3].alive_out, a3_alive, memory_order_relaxed);
        atomic_store_explicit(&ctrls[VFX_CTRL_A3].vis_count, a3_vis,   memory_order_relaxed);
        indirect->a3_draw = { 8u, a3_vis, 0u, 0u };

        /* Commit A3 dead-list pops performed by vfx_emit_p0 */
        uint a3_dead   = min(atomic_load_explicit(&ctrls[VFX_CTRL_A3].dead_count, memory_order_relaxed), VFX_A3_CAP);
        uint raw_pop   = atomic_load_explicit(&ctrls[VFX_CTRL_A3].gpu_spawn_req, memory_order_relaxed);
        uint a3_popped = min(raw_pop, a3_dead);
        atomic_store_explicit(&ctrls[VFX_CTRL_A3].dead_count, a3_dead - a3_popped, memory_order_relaxed);

        /* Commit A4 debris ring head advances (vfx_death_plan + vfx_emit_p0) */
        uint a4_spawned = atomic_load_explicit(&ctrls[VFX_CTRL_A4].gpu_spawn_req, memory_order_relaxed);
        ctrls[VFX_CTRL_A4].ring_head = (ctrls[VFX_CTRL_A4].ring_head + a4_spawned) & (VFX_A4_DEBRIS_CAP - 1u);

        uint a5_segs = min(atomic_load_explicit(&ctrls[VFX_CTRL_A5_STRIP].vis_count, memory_order_relaxed), VFX_A5_NODES);
        atomic_store_explicit(&ctrls[VFX_CTRL_A5_STRIP].vis_count, a5_segs, memory_order_relaxed);
        indirect->a5_ribbon_draw = { 6u, a5_segs, 0u, 0u };

        uint a5_bsegs = min(atomic_load_explicit(&ctrls[VFX_CTRL_A5_BOLT].vis_count, memory_order_relaxed), VFX_A5_SEGS);
        atomic_store_explicit(&ctrls[VFX_CTRL_A5_BOLT].vis_count, a5_bsegs, memory_order_relaxed);
        indirect->a5_bolt_draw = { 4u, a5_bsegs, 0u, 0u };

        uint evt_cnt = min(atomic_load_explicit(&ctrls[VFX_CTRL_EVENTS].alive_out, memory_order_relaxed), VFX_MAX_GPU_EVENTS);
        atomic_store_explicit(&ctrls[VFX_CTRL_EVENTS].alive_out, evt_cnt, memory_order_relaxed);

        uint drop_a2 = (raw_a2 > VFX_A2_CAP) ? (raw_a2 - VFX_A2_CAP) : 0u;
        uint drop_a3 = (raw_pop > a3_dead)   ? (raw_pop - a3_dead)   : 0u;

        stats->active_a2   = a2_cnt;
        stats->active_a3   = a3_alive;
        stats->active_a4   = min(atomic_load_explicit(&ctrls[VFX_CTRL_A4].alive_out, memory_order_relaxed), VFX_A4_CAP);
        stats->active_a5   = min(atomic_load_explicit(&ctrls[VFX_CTRL_A5_STRIP].alive_out, memory_order_relaxed), VFX_A5_STRIPS);
        stats->spawned_cpu = emit_plan->cpu_total;
        stats->dropped     = emit_plan->dropped + drop_a2 + drop_a3;
        stats->gpu_events  = evt_cnt;
        stats->tick_done   = frame.tick;
    }
}
