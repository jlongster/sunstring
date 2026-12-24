#ifndef BOW_VFX_FIELDS_H
#define BOW_VFX_FIELDS_H

/*
 * bow v3 — Unified Wind, Curl, Force Fields, Analytic Carriers, SDFs & 4-Layer Collisions
 *
 * MSL 3.2 only. Matches the exact inline signature contract in vfx_common.h §6
 * and SYNTHESIS.md §3, §6, §7.
 *
 * Target: Apple M1 Pro (Apple7), SIMD32, zero 64-bit atomics, zero 3-lane buffer structs.
 */

#include "vfx_common.h"

/* ============================================================================
 * 1. Internal Scalar / Noise / SDF Primitives
 * ============================================================================ */

inline float vfx_hash21(int2 p) {
    uint h = vfx_pcg_hash(uint(p.x) * 374761393u + uint(p.y) * 668265263u);
    return vfx_u01(h);
}

/* Smooth 2D value noise in [-1, 1] for zero-texture scrolling wind gusts. */
inline float vfx_vnoise2(float2 p) {
    float2 fl = floor(p);
    int2   i  = int2(fl);
    float2 f  = p - fl;
    float2 u  = f * f * (3.0f - 2.0f * f);
    float a = vfx_hash21(i);
    float b = vfx_hash21(i + int2(1, 0));
    float c = vfx_hash21(i + int2(0, 1));
    float d = vfx_hash21(i + int2(1, 1));
    return mix(mix(a, b, u.x), mix(c, d, u.x), u.y) * 2.0f - 1.0f;
}

inline float vfx_sd_box(float3 p, float3 b) {
    float3 q = fabs(p) - b;
    return length(max(q, float3(0.0f))) + min(max(q.x, max(q.y, q.z)), 0.0f);
}

inline float3 vfx_safe_normalize(float3 v, float3 fallback) {
    float l2 = dot(v, v);
    return (l2 > 1e-12f) ? (v * rsqrt(l2)) : fallback;
}

/* ============================================================================
 * 2. Terrain Heightfield & Pond Helpers
 * ============================================================================ */

/* Maps world XZ in [-220, +220] m -> [0, 1] UV. */
inline float2 vfx_height_uv(float2 xz) {
    return (xz + VFX_HEIGHT_HALF_M) * (0.5f / VFX_HEIGHT_HALF_M);
}

/* 1-tap bilinear terrain height (512^2 R32Float). */
inline float vfx_sample_height(float2 xz, texture2d<float> height_tex, sampler lin_clamp) {
    return height_tex.sample(lin_clamp, vfx_height_uv(xz), level(0.0f)).x;
}

/* Hit-only 1-gather exact bilinear terrain normal.
 * MSL gather() layout: x=(0,1), y=(1,1), z=(1,0), w=(0,0). */
inline float3 vfx_sample_height_normal(float2 xz, texture2d<float> height_tex, sampler lin_clamp) {
    const float kRes      = float(VFX_HEIGHT_RES);
    const float kInvTexel = kRes / (2.0f * VFX_HEIGHT_HALF_M);
    float2 uv = saturate(vfx_height_uv(xz));
    float4 g  = height_tex.gather(lin_clamp, uv, int2(0), component::x);
    float2 f  = fract(uv * kRes - 0.5f);
    float dhdx = mix(g.z - g.w, g.y - g.x, f.y) * kInvTexel;
    float dhdz = mix(g.x - g.w, g.y - g.z, f.x) * kInvTexel;
    return normalize(float3(-dhdx, 1.0f, -dhdz));
}

/* Pond ripple UV helper ([-32, 10] x [-28, 14] m); returns false if outside pond. */
inline bool vfx_pond_uv(float2 xz, thread float2& out_uv) {
    const float kInvW = 1.0f / (VFX_POND_MAX_X - VFX_POND_MIN_X);
    const float kInvH = 1.0f / (VFX_POND_MAX_Z - VFX_POND_MIN_Z);
    float2 uv = float2((xz.x - VFX_POND_MIN_X) * kInvW,
                       (xz.y - VFX_POND_MIN_Z) * kInvH);
    if (uv.x < 0.0f || uv.x >= 1.0f || uv.y < 0.0f || uv.y >= 1.0f) {
        return false;
    }
    out_uv = uv;
    return true;
}

/* ============================================================================
 * 3. Unified Wind & 64^3 Curl Sampling
 * ============================================================================ */

/* Unified 2-layer scrolling wind + gust + 2-tap uphill-only terrain-floor look-ahead (+3 m, +8 m). */
inline float3 vfx_eval_wind(float3 pos, float3 wind, float gust, float time,
                            texture2d<float> height_tex, sampler lin_clamp) {
    float2 wh   = wind.xz;
    float  wlen = length(wh);
    float2 wdir = (wlen > 1e-4f) ? (wh / wlen) : float2(1.0f, 0.0f);
    float2 wperp = float2(-wdir.y, wdir.x);

    /* Layer 1: broad valley gust sweeping downwind; Layer 2: rotated faster cross-gust. */
    float2 scroll1 = wdir * (max(wlen, 1.5f) * 0.045f * time);
    float2 p1      = pos.xz * 0.022f - scroll1 + float2(0.0f, pos.y * 0.008f);
    float2 p2_raw  = pos.xz * 0.061f - wdir * (max(wlen, 1.5f) * 0.095f * time);
    float2 p2      = float2(0.80f * p2_raw.x - 0.60f * p2_raw.y,
                            0.60f * p2_raw.x + 0.80f * p2_raw.y) + float2(13.7f, -7.3f);

    float g1 = vfx_vnoise2(p1);
    float g2 = vfx_vnoise2(p2);
    float g_along = 0.68f * g1 + 0.32f * g2;
    float g_cross = 0.35f * g2 - 0.15f * g1;

    float3 w = wind * max(0.0f, 1.0f + gust * (0.35f + 0.65f * g_along));
    w.xz += wperp * (gust * max(wlen, 1.0f) * 0.35f * g_cross);

    /* 2-tap uphill-only terrain-floor look-ahead (+3 m, +8 m); skip when safely high. */
    float wh_new = length(w.xz);
    bool near_ground_band = (pos.y < 66.0f) && !(pos.y > 22.0f && dot(pos.xz, pos.xz) < 68.0f * 68.0f);
    if (wh_new > 1e-3f && near_ground_band) {
        float2 d = w.xz / wh_new;
        float h3 = vfx_sample_height(pos.xz + d * 3.0f, height_tex, lin_clamp);
        float h8 = vfx_sample_height(pos.xz + d * 8.0f, height_tex, lin_clamp);
        float s3 = max(0.0f, (h3 + 1.5f - pos.y) * (1.0f / 3.0f));
        float s8 = max(0.0f, (h8 + 2.5f - pos.y) * (1.0f / 8.0f));
        float slope = min(max(s3, s8), 1.5f);
        w.y += wh_new * slope;
    }
    return w;
}

/* 1-tap 64^3 curl_3d sampling (returns xyz = divergence-free curl, w = scalar FBM). */
inline float4 vfx_sample_curl(float3 pos, float freq, float time,
                              texture3d<half> curl_tex, sampler lin_repeat) {
    const float3 kScroll = float3(0.037f, 0.053f, -0.029f);
    float3 uvw = pos * freq + kScroll * time;
    return float4(curl_tex.sample(lin_repeat, uvw, level(0.0f)));
}

/* 2-tap rotation-covariant 64^3 curl_3d sampling: u(p) + 0.5 * R^T u(R p).
 * R is exact SO(3) (det = +1), so div(v) == 0 is preserved across both octaves. */
inline float3 vfx_sample_curl_2tap(float3 pos, float freq, float time,
                                   texture3d<half> curl_tex, sampler lin_repeat) {
    const float3x3 kR = float3x3(float3( 0.00f,  0.80f,  0.60f),
                                 float3(-0.80f,  0.36f, -0.48f),
                                 float3(-0.60f, -0.48f,  0.64f));
    const float3 kScroll1 = float3( 0.037f,  0.053f, -0.029f);
    const float3 kScroll2 = float3(-0.061f,  0.041f,  0.073f);
    float3 c1 = float3(curl_tex.sample(lin_repeat, pos * freq + kScroll1 * time, level(0.0f)).xyz);
    float3 q  = kR * (pos * (freq * 2.07f)) + kScroll2 * time;
    float3 c2 = float3(curl_tex.sample(lin_repeat, q, level(0.0f)).xyz);
    return c1 + 0.5f * (transpose(kR) * c2);
}

/* ============================================================================
 * 4. VfxForceField Evaluator (Vorticle, Attract, Shockwave Shell, Updraft)
 * ============================================================================ */

/* Evaluates one VfxForceField.
 * Sign convention: radial_mps is along outward r_hat = normalize(pos - center),
 * so negative radial_mps pulls inward and positive pushes outward. */
inline float3 vfx_eval_one_force(float3 pos, float3 vel, uint pool_bit, VfxForceField f) {
    uint km = f.kind_mask;
    if ((vfx_force_pool_mask(km) & pool_bit) == 0u || f.inv_r <= 0.0f) {
        return float3(0.0f);
    }

    uint   kind   = vfx_force_kind(km);
    float3 d      = pos - float3(f.px, f.py, f.pz);
    float2 params = float2(as_type<half2>(f.param_u32)); /* (half_thick, falloff_pow) */
    float  ht     = params.x;
    float  fpow   = (params.y > 0.01f) ? params.y : 2.0f;
    float3 axis   = vfx_safe_normalize(float3(f.ax, f.ay, f.az), float3(0.0f, 1.0f, 0.0f));

    if (kind == VFX_FORCE_SHOCKWAVE_SHELL) {
        /* C1-smooth spherical shell centered at R = 1 / inv_r with half-thickness ht. */
        float R     = 1.0f / max(f.inv_r, 1e-5f);
        float half_t = max(ht, 0.25f);
        float r_out = R + half_t;
        float d2    = dot(d, d);
        if (d2 >= r_out * r_out) return float3(0.0f);
        float dist = sqrt(d2 + 1e-12f);
        float s    = (dist - R) / half_t;
        if (fabs(s) >= 1.0f) return float3(0.0f);

        float q = 1.0f - s * s;
        float w = (params.y <= 0.01f) ? (q * q) : pow(q, max(fpow, 1.5f));
        float3 r_hat = d / dist;
        float3 t_hat = cross(axis, r_hat);
        /* Gentle overspeed headroom when pushing outward so fast particles don't explode. */
        float rad = f.radial_mps;
        if (rad > 0.0f) {
            float vr = max(dot(vel, r_hat), 0.0f);
            rad *= saturate(1.0f - vr / (rad * 2.0f + 1.0f));
        }
        return (r_hat * rad + t_hat * f.swirl_mps + axis * f.axial_mps) * w;
    }

    if (kind == VFX_FORCE_UPDRAFT) {
        /* Axis-aligned cylindrical thermal column; ht sets axial half-height (default R). */
        float  d_ax   = dot(d, axis);
        float  h_half = (ht > 0.01f) ? ht : (1.0f / max(f.inv_r, 1e-5f));
        float  va     = fabs(d_ax) / h_half;
        if (va >= 1.0f) return float3(0.0f);

        float3 d_perp = d - axis * d_ax;
        float  rho2   = dot(d_perp, d_perp);
        float  u2     = rho2 * (f.inv_r * f.inv_r);
        if (u2 >= 1.0f) return float3(0.0f);

        float  rho   = sqrt(rho2 + 1e-12f);
        float  core  = rho * rsqrt(rho2 + 0.09f);
        float3 r_hat = d_perp / rho;
        float3 t_hat = cross(axis, r_hat);
        float  w     = pow(1.0f - u2, fpow) * (1.0f - va * va);
        return (r_hat * (f.radial_mps * core) + t_hat * (f.swirl_mps * core) + axis * f.axial_mps) * w;
    }

    /* Spherical range gate for VORTICLE and ATTRACT. */
    float d2 = dot(d, d);
    float u2 = d2 * (f.inv_r * f.inv_r);
    if (u2 >= 1.0f) return float3(0.0f);
    float w = pow(1.0f - u2, fpow);

    if (kind == VFX_FORCE_VORTICLE) {
        float  d_ax   = dot(d, axis);
        float3 d_perp = d - axis * d_ax;
        float  rho2   = dot(d_perp, d_perp);
        float  rho    = sqrt(rho2 + 1e-12f);
        float  core_r = max(ht, 0.25f);
        float  core   = rho * rsqrt(rho2 + core_r * core_r);
        float3 r_hat  = d_perp / rho;
        float3 t_hat  = cross(axis, r_hat);
        return (r_hat * (f.radial_mps * core) + t_hat * (f.swirl_mps * core) + axis * f.axial_mps) * w;
    }

    /* VFX_FORCE_ATTRACT (softened radial attractor/repulsor + optional swirl/axial). */
    float  core_r = max(ht, 0.35f);
    float  inv_s  = rsqrt(d2 + core_r * core_r);
    float3 r_soft = d * inv_s; /* smoothly vanishes at d == 0 */
    float3 t_hat  = cross(axis, r_soft);
    return (r_soft * f.radial_mps + t_hat * f.swirl_mps + axis * f.axial_mps) * w;
}

inline float3 vfx_eval_forces_tg(float3 pos, float3 vel, uint pool_bit,
                                 threadgroup const VfxForceField* forces, uint count) {
    float3 acc = float3(0.0f);
    uint n = min(count, VFX_MAX_FORCES);
    for (uint i = 0u; i < n; ++i) {
        if ((vfx_force_pool_mask(forces[i].kind_mask) & pool_bit) != 0u) {
            acc += vfx_eval_one_force(pos, vel, pool_bit, forces[i]);
        }
    }
    return acc;
}

inline float3 vfx_eval_forces_dev(float3 pos, float3 vel, uint pool_bit,
                                  device const VfxForceField* forces, uint count) {
    float3 acc = float3(0.0f);
    uint n = min(count, VFX_MAX_FORCES);
    for (uint i = 0u; i < n; ++i) {
        if ((vfx_force_pool_mask(forces[i].kind_mask) & pool_bit) != 0u) {
            acc += vfx_eval_one_force(pos, vel, pool_bit, forces[i]);
        }
    }
    return acc;
}

/* ============================================================================
 * 5. Analytic 3D Carrier Fields (SYNTHESIS.md §6 & §7)
 * ============================================================================ */

/* Kamchatnov/Ranada S^3 -> R^3 Hopf-fibration vortex (linked circles on nested tori).
 * Exact div(v) == 0 everywhere in R^3 via (1 + r^2)^-3; slowly precesses around Y with t. */
inline float3 vfx_field_hopf(float3 p_local, float t) {
    float ang = 0.25f * t;
    float ca  = cos(ang);
    float sa  = sin(ang);
    float3 q  = float3(ca * p_local.x + sa * p_local.z,
                       p_local.y,
                      -sa * p_local.x + ca * p_local.z);
    float inv = 1.0f / (1.0f + dot(q, q));
    float s   = inv * inv * inv;
    float3 v  = float3(2.0f * (q.x * q.y - q.z),
                       1.0f + q.y * q.y - q.x * q.x - q.z * q.z,
                       2.0f * (q.z * q.y + q.x)) * s;
    return float3(ca * v.x - sa * v.z,
                  v.y,
                  sa * v.x + ca * v.z);
}

/* Toroidal + poloidal vortex ring from Stokes stream fn psi = rho^2 * exp(-((rho-R)^2+y^2)/r^2).
 * Exact div(v) == 0 and singularity-free on the Y axis. */
inline float3 vfx_field_torus_vortex(float3 p_local, float R, float r, float swirl, float poloidal) {
    float inv_a2 = 1.0f / max(r * r, 1e-4f);
    float rho    = sqrt(p_local.x * p_local.x + p_local.z * p_local.z + 1e-12f);
    float dr     = rho - R;
    float e      = exp2(-1.44269504f * (dr * dr + p_local.y * p_local.y) * inv_a2);
    float vr_r   = poloidal * (2.0f * p_local.y * inv_a2) * e;
    float vy     = poloidal * 2.0f * (1.0f - rho * dr * inv_a2) * e;
    float vt_r   = swirl * e;
    return float3(p_local.x * vr_r - p_local.z * vt_r,
                  vy,
                  p_local.z * vr_r + p_local.x * vt_r);
}

/* Softened magnetic dipole: exact curl of A = (m x p) / (r^2 + eps2)^(3/2).
 * The +2*eps2 term keeps div(B) == 0 even at p == 0. */
inline float3 vfx_field_dipole(float3 p_local, float3 moment) {
    const float kEps2 = 0.25f;
    float r2   = dot(p_local, p_local);
    float inv  = rsqrt(r2 + kEps2);
    float inv2 = inv * inv;
    return (3.0f * dot(moment, p_local) * p_local - (r2 - 2.0f * kEps2) * moment) * (inv2 * inv2 * inv);
}

/* Keplerian accretion disk (omega ~ r^-1.5) + collimated bipolar helical jets (Y-up). */
inline float3 vfx_field_accretion_jet(float3 p_local, float omega0, float jet_v) {
    const float kRIn2 = 1.0f;
    const float kRJet = 1.35f;
    float rho2  = p_local.x * p_local.x + p_local.z * p_local.z;
    float rho   = sqrt(rho2 + 1e-6f);
    float inv   = rsqrt(rho2 + kRIn2);
    float omega = omega0 * inv * sqrt(inv); /* Keplerian r^-1.5 */
    float k_acc = 0.35f * fabs(omega0);

    float jet_w = 1.0f - smoothstep(0.5f * kRJet, kRJet, rho);
    float ay    = fabs(p_local.y);
    float sgn   = (p_local.y >= 0.0f) ? 1.0f : -1.0f;
    float r_col = kRJet * (0.45f + 0.18f * sqrt(ay));
    float vr    = mix(-k_acc * smoothstep(kRJet * 0.6f, kRJet * 2.0f, rho),
                      4.0f * (r_col - rho), jet_w);
    float vy    = mix(-3.5f * p_local.y * inv,
                      sgn * jet_v * (0.4f + 0.6f * smoothstep(0.0f, 1.5f, ay)), jet_w);
    float om    = mix(omega, (omega0 >= 0.0f ? 6.0f : -6.0f) / (1.0f + 0.25f * ay), jet_w);
    float vr_r  = vr / rho;
    return float3(p_local.x * vr_r - p_local.z * om,
                  vy,
                  p_local.z * vr_r + p_local.x * om);
}

/* Aizawa (Langford) strange attractor derivative, mapped Y-up (tube axis = +Y). */
inline float3 vfx_field_aizawa_rhs(float3 p) {
    const float a = 0.95f, b = 0.70f, c = 0.60f, d = 3.50f, e = 0.25f, f = 0.10f;
    float x = p.x, y = p.z, z = p.y;
    float dx = (z - b) * x - d * y;
    float dy = d * x + (z - b) * y;
    float dz = c + a * z - (z * z * z) * (1.0f / 3.0f)
             - (x * x + y * y) * (1.0f + e * z) + f * z * x * x * x;
    return float3(dx, dz, dy);
}

/* Midpoint RK2 step on the Aizawa attractor with r > 3.5 escape-radius respawn. */
inline float3 vfx_field_aizawa_rk2(float3 p_local, float dt, uint seed) {
    float h = clamp(dt, 0.0f, 0.02f);
    uint  steps = (h > 0.01f) ? 2u : 1u;
    float hs = h / float(steps);
    float3 p = p_local;
    for (uint i = 0u; i < steps; ++i) {
        float3 k1 = vfx_field_aizawa_rhs(p);
        float3 k2 = vfx_field_aizawa_rhs(p + 0.5f * hs * k1);
        p += hs * k2;
    }
    if (!(dot(p, p) <= 12.25f)) { /* 3.5^2 escape guard */
        uint h0 = vfx_pcg_hash(seed ^ 0x9E3779B9u);
        uint h1 = vfx_pcg_hash(h0);
        float ang = vfx_u01(h0) * 6.2831853f;
        float rad = 0.10f + 0.35f * vfx_u01(h1);
        p = float3(cos(ang) * rad, (vfx_u01(vfx_pcg_hash(h1)) - 0.5f) * 0.2f, sin(ang) * rad);
    }
    return p;
}

/* SDF-guided velocity: tangential slip + surface hug + swirl + peel-off lift. */
inline float3 vfx_sdf_guided_flow(float3 vel, float d, float3 n, float hug, float swirl, float peel) {
    float3 nn      = vfx_safe_normalize(n, float3(0.0f, 1.0f, 0.0f));
    float3 axis    = (fabs(nn.y) < 0.99f) ? float3(0.0f, 1.0f, 0.0f) : float3(1.0f, 0.0f, 0.0f);
    float3 t_swirl = vfx_safe_normalize(cross(nn, axis), float3(1.0f, 0.0f, 0.0f));
    float  band    = 1.0f - smoothstep(0.0f, 3.0f, fabs(d));
    float  peel_c  = saturate(peel);
    float  stay    = 1.0f - peel_c;

    float3 v_tan   = vel - nn * dot(vel, nn);
    float3 v_hug   = -nn * (clamp(d * 8.0f, -6.0f, 6.0f) * hug * band * stay);
    float3 v_swirl = t_swirl * (swirl * band * (1.0f - 0.6f * peel_c));
    float3 v_peel  = nn * (peel_c * max(hug, 1.0f) * 2.5f * band);
    return mix(vel, v_tan, band * stay) + v_hug + v_swirl + v_peel;
}

/* ============================================================================
 * 6. Analytic SDFs (PROP_ARCH & Helion Orrery)
 * ============================================================================ */

/* X-mirrored 5-box trilithon matching host_mac.m PROP_ARCH at (0, 5.05, -48).
 * Pillars at x = +-3.15 m; lintel + crown stone reach y ~ 13.85..14.0 m. */
inline float vfx_sd_bow_arch(float3 p) {
    float3 q = p - float3(VFX_ARCH_CX, VFX_ARCH_CY, VFX_ARCH_CZ);
    q.x = fabs(q.x);
    float d = vfx_sd_box(q - float3(3.15f, 0.075f, 0.0f), float3(1.04f, 0.475f, 0.975f)); /* plinth */
    d = min(d, vfx_sd_box(q - float3(3.15f, 3.600f, 0.0f), float3(0.74f, 3.050f, 0.700f))); /* pillar */
    d = min(d, vfx_sd_box(q - float3(3.15f, 6.925f, 0.0f), float3(0.87f, 0.275f, 0.810f))); /* capstone */
    d = min(d, vfx_sd_box(q - float3(0.00f, 7.790f, 0.0f), float3(4.50f, 0.590f, 0.880f))); /* lintel */
    d = min(d, vfx_sd_box(q - float3(0.00f, 8.590f, 0.0f), float3(1.40f, 0.210f, 0.660f))); /* crown */
    return d;
}

/* Helion Orrery void core sphere (R_eh = 1.55 m) + outer gimbal ring (R = 6.5 m, tilt 28 deg). */
inline float vfx_sd_orrery(float3 p, float3 center, float core_scale, float theta0) {
    float3 q = p - center;
    float d_core = length(q) - VFX_ORRERY_R_EH * max(core_scale, 0.1f);

    /* Undo Y spin (theta0) then X tilt (28 deg = 0.48869219 rad). */
    float cy = cos(theta0), sy = sin(theta0);
    float3 qy = float3(cy * q.x + sy * q.z, q.y, -sy * q.x + cy * q.z);
    const float kCt = 0.88294759f; /* cos(28 deg) */
    const float kSt = 0.46947156f; /* sin(28 deg) */
    float3 qr = float3(qy.x, kCt * qy.y + kSt * qy.z, -kSt * qy.y + kCt * qy.z);

    float2 t = float2(length(qr.xz) - VFX_ORRERY_R_RING, qr.y);
    float d_ring = length(t) - 0.32f;
    return min(d_core, d_ring);
}

/* ============================================================================
 * 7. 4-Layer Cheapest-First Collision Helpers (SYNTHESIS.md §6)
 * ============================================================================ */

/* Layer 1: 1-tap 512^2 R32Float heightfield + hit-only gather() normal + Coulomb bounce + sleep. */
inline bool vfx_collide_terrain(thread float3& pos, thread float3& vel, float radius,
                                float restitution, float friction,
                                texture2d<float> height_tex, sampler lin_clamp,
                                thread float3& out_n, thread bool& out_sleep) {
    out_sleep = false;
    float foot = pos.y - radius;
    if (foot > 66.0f) return false;
    if (foot > 16.5f && dot(pos.xz, pos.xz) < 68.0f * 68.0f) return false;

    float h = vfx_sample_height(pos.xz, height_tex, lin_clamp);
    if (foot >= h) return false;

    float3 n = vfx_sample_height_normal(pos.xz, height_tex, lin_clamp);
    pos.y = h + radius;

    float vn = dot(vel, n);
    if (vn < 0.0f) {
        float3 vt     = vel - n * vn;
        float  vt_len = length(vt);
        float  jn     = -(1.0f + restitution) * vn;
        float  damp   = (vt_len > 1e-5f) ? max(0.0f, 1.0f - friction * jn / vt_len) : 0.0f;
        float  vn_out = (-vn < 0.35f) ? 0.0f : (-vn * restitution);
        vel = vt * damp + n * vn_out;
        if (-vn < 0.35f && dot(vel, vel) < 0.12f) {
            out_sleep = true;
        }
    }
    out_n = n;
    return true;
}

/* Layer 2: Swept pond water crossing + atomic fixed-point (*1024) ripple impulse. */
inline bool vfx_collide_water(float prev_y, float3 pos, float water_y, float terrain_h,
                              float impulse, device atomic_uint* ripple_imp,
                              thread float& out_t_hit) {
    if (!(prev_y > water_y && pos.y <= water_y && terrain_h < water_y)) {
        return false;
    }
    out_t_hit = saturate((prev_y - water_y) / max(prev_y - pos.y, 1e-6f));
    if (ripple_imp != nullptr && impulse > 0.0f) {
        float2 uv;
        if (vfx_pond_uv(pos.xz, uv)) {
            uint2 px = min(uint2(uv * float(VFX_RIPPLE_RES)), uint2(VFX_RIPPLE_RES - 1u));
            uint  q  = uint(clamp(impulse * 1024.0f, 1.0f, 65535.0f));
            atomic_fetch_add_explicit(&ripple_imp[px.y * VFX_RIPPLE_RES + px.x], q, memory_order_relaxed);
        }
    }
    return true;
}

/* Layer 3: Sphere-gated analytic SDFs (PROP_ARCH + Helion Orrery) with 4-tap tetrahedral normal. */
inline bool vfx_collide_sdfs(thread float3& pos, thread float3& vel, float radius,
                             float restitution, float3 orrery_c, float core_scale,
                             float theta0, thread float3& out_n) {
    const float  kEps = 0.02f;
    const float3 k0 = float3( 1.0f, -1.0f, -1.0f);
    const float3 k1 = float3(-1.0f, -1.0f,  1.0f);
    const float3 k2 = float3(-1.0f,  1.0f, -1.0f);
    const float3 k3 = float3( 1.0f,  1.0f,  1.0f);

    /* Gate sphere centered vertically on the arch (y = 5.05 + 4.2 = 9.25 m, R = 6.6 m). */
    float3 da = pos - float3(VFX_ARCH_CX, VFX_ARCH_CY + 4.2f, VFX_ARCH_CZ);
    float  ra = VFX_ARCH_GATE_R + radius;
    if (dot(da, da) < ra * ra) {
        float d = vfx_sd_bow_arch(pos) - radius;
        if (d < 0.0f) {
            float3 n = vfx_safe_normalize(
                k0 * vfx_sd_bow_arch(pos + k0 * kEps) +
                k1 * vfx_sd_bow_arch(pos + k1 * kEps) +
                k2 * vfx_sd_bow_arch(pos + k2 * kEps) +
                k3 * vfx_sd_bow_arch(pos + k3 * kEps),
                float3(0.0f, 1.0f, 0.0f));
            pos -= n * d;
            float vn = dot(vel, n);
            if (vn < 0.0f) {
                float3 vt = vel - n * vn;
                vel = vt * 0.85f - n * (vn * restitution);
            }
            out_n = n;
            return true;
        }
    }

    /* Helion Orrery core + outer ring. */
    float3 do_ = pos - orrery_c;
    float  ro  = VFX_ORRERY_R_RING + 0.5f + radius;
    if (dot(do_, do_) < ro * ro) {
        float d = vfx_sd_orrery(pos, orrery_c, core_scale, theta0) - radius;
        if (d < 0.0f) {
            float3 n = vfx_safe_normalize(
                k0 * vfx_sd_orrery(pos + k0 * kEps, orrery_c, core_scale, theta0) +
                k1 * vfx_sd_orrery(pos + k1 * kEps, orrery_c, core_scale, theta0) +
                k2 * vfx_sd_orrery(pos + k2 * kEps, orrery_c, core_scale, theta0) +
                k3 * vfx_sd_orrery(pos + k3 * kEps, orrery_c, core_scale, theta0),
                float3(0.0f, 1.0f, 0.0f));
            pos -= n * d;
            float vn = dot(vel, n);
            if (vn < 0.0f) {
                float3 vt = vel - n * vn;
                vel = vt * 0.90f - n * (vn * restitution);
            }
            out_n = n;
            return true;
        }
    }

    return false;
}

/* Reconstructs RH view-space position from screen UV and positive linear depth d = -z_view. */
inline float3 vfx_ssdc_unproject(float2 uv, float d, float2 inv_f) {
    return float3((uv.x * 2.0f - 1.0f) * inv_f.x * d,
                  (1.0f - uv.y * 2.0f) * inv_f.y * d,
                  -d);
}

/* Layer 4: 1-frame-old half-res 2x2-max linear-depth SSDC (d < 90 m) with velocity-scaled
 * thickness heuristic and hit-only 5-tap edge-aware Turanszki normal.
 * Expects half_ssdc_z in positive linear view-space meters (<= near_z or >= 90 ignored). */
inline bool vfx_collide_ssdc(thread float3& pos, thread float3& vel, float radius,
                             float dt, float restitution, constant VfxFrameGpu& frame,
                             texture2d<float> half_ssdc_z, sampler pt_clamp,
                             thread float3& out_n) {
    if ((frame.flags & VFX_FRAME_HAS_PREV_VP) == 0u || frame.half_w < 4u || frame.half_h < 4u) {
        return false;
    }
    float p00 = frame.proj_mat[0];
    float p11 = frame.proj_mat[5];
    if (fabs(p00) < 1e-4f || fabs(p11) < 1e-4f) return false;

    float4x4 V   = vfx_mat4_from_arr(frame.view_mat);
    float3x3 V3  = float3x3(V[0].xyz, V[1].xyz, V[2].xyz);
    float3   pv  = (V * float4(pos, 1.0f)).xyz;
    float    d_p = -pv.z;
    if (d_p <= max(frame.near_z, 0.25f) || d_p >= 90.0f) return false;

    float2 ndc = float2(pv.x * p00, pv.y * p11) / d_p;
    float2 uv  = float2(ndc.x * 0.5f + 0.5f, 0.5f - ndc.y * 0.5f);
    float2 texel = float2(1.0f / float(frame.half_w), 1.0f / float(frame.half_h));
    if (uv.x <= texel.x || uv.x >= 1.0f - texel.x ||
        uv.y <= texel.y || uv.y >= 1.0f - texel.y) {
        return false;
    }

    float d_c = half_ssdc_z.sample(pt_clamp, uv, level(0.0f)).x;
    if (d_c <= kVfxNearZ || d_c >= 90.0f) return false;

    float3 vv    = V3 * vel;
    float  vz    = max(-vv.z, 0.0f);
    float  thick = clamp(0.25f + vz * dt * 1.5f + 2.0f * radius, 0.25f, 1.20f);
    float  pen   = (d_p + radius) - d_c;
    if (pen <= 0.0f || pen > thick) return false;

    /* 5-tap edge-aware Turanszki normal (rejects silhouette bridges & 1-px spikes). */
    float2 uvL = uv - float2(texel.x, 0.0f);
    float2 uvR = uv + float2(texel.x, 0.0f);
    float2 uvU = uv - float2(0.0f, texel.y);
    float2 uvD = uv + float2(0.0f, texel.y);

    float dL = half_ssdc_z.sample(pt_clamp, uvL, level(0.0f)).x;
    float dR = half_ssdc_z.sample(pt_clamp, uvR, level(0.0f)).x;
    float dU = half_ssdc_z.sample(pt_clamp, uvU, level(0.0f)).x;
    float dD = half_ssdc_z.sample(pt_clamp, uvD, level(0.0f)).x;

    bool  use_r = fabs(dR - d_c) < fabs(dL - d_c);
    bool  use_d = fabs(dD - d_c) < fabs(dU - d_c);
    float dh    = use_r ? dR : dL;
    float dv    = use_d ? dD : dU;
    if (dh <= kVfxNearZ || dv <= kVfxNearZ || fabs(dh - d_c) > 0.8f || fabs(dv - d_c) > 0.8f) {
        return false;
    }

    float2 inv_f = float2(1.0f / p00, 1.0f / p11);
    float3 pC = vfx_ssdc_unproject(uv, d_c, inv_f);
    float3 pH = vfx_ssdc_unproject(use_r ? uvR : uvL, dh, inv_f);
    float3 pV = vfx_ssdc_unproject(use_d ? uvD : uvU, dv, inv_f);
    float3 dx = use_r ? (pH - pC) : (pC - pH);
    float3 dy = use_d ? (pC - pV) : (pV - pC);

    float3 nv   = cross(dx, dy);
    float  nlen = length(nv);
    if (nlen < 1e-6f) return false;
    nv /= nlen;
    if (nv.z < 0.0f) nv = -nv;

    float3 nw = vfx_safe_normalize(transpose(V3) * nv, float3(0.0f, 1.0f, 0.0f));
    float  vn = dot(vel, nw);
    if (vn >= 0.0f) return false;

    pos += nw * min(pen, 0.5f);
    float3 vt = vel - nw * vn;
    vel   = vt * 0.85f - nw * (vn * restitution);
    out_n = nw;
    return true;
}

/* ============================================================================
 * 8. Inclusive Prefix-Sum Binary Search
 * ============================================================================ */

/* Returns smallest i in [0, count) such that gid < prefix[i], or count if out of range. */
inline uint vfx_bsearch_prefix(device const uint* prefix, uint count, uint gid) {
    uint lo = 0u;
    uint hi = count;
    while (lo < hi) {
        uint mid = lo + ((hi - lo) >> 1u);
        if (gid < prefix[mid]) {
            hi = mid;
        } else {
            lo = mid + 1u;
        }
    }
    return lo;
}

#endif /* BOW_VFX_FIELDS_H */
