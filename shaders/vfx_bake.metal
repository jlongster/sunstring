/*
 * bow v3 — One-Time Startup Zero-Asset VFX Compute Bakers (MSL 3.2)
 *
 * Exact entry points & bindings (vfx_common.h §4):
 *   vfx_bake_curl3d         : tex(0:write 64^3 RGBA16F)
 *   vfx_bake_sixway_density : buf(23:VfxBakeParams) tex(0:write 64^3 R16F scratch)
 *   vfx_bake_sixway_project : buf(23:VfxBakeParams) tex(0:sample 64^3 R16F,
 *                                                       1:write sixway_pos,
 *                                                       2:write sixway_neg) smp(0)
 *   vfx_bake_detail_noise   : tex(0:write 256^2 RG8Unorm)
 *   vfx_bake_haze_noise     : tex(0:write 128^2 RG8Snorm)
 *   vfx_bake_ramp_lut       : tex(0:write 256x4 RGBA16F)
 *
 * (vfx_mac.m generates mipmaps via MTLBlitCommandEncoder for sixway_pos/neg & detail_noise.)
 */

#include "vfx_common.h"

constant float kBakeTwoPi = 6.28318530718f;
constant float kBakePi    = 3.14159265359f;

/* ============================================================================
 * 1. Periodic Gradient (Perlin) & Worley Noise Helpers
 * ============================================================================ */

inline uint bake_wrap_i(int x, int period) {
    int m = x % period;
    return uint(m < 0 ? m + period : m);
}

inline float3 bake_grad3(int3 cell, int period, uint seed) {
    uint3 c = uint3(bake_wrap_i(cell.x, period),
                    bake_wrap_i(cell.y, period),
                    bake_wrap_i(cell.z, period));
    uint3 h = vfx_pcg3d(c + uint3(seed * 17u, seed * 31u + 7u, seed * 53u + 13u));
    /* Uniform-ish unit vector on S^2 via cylindrical projection. */
    float z   = vfx_u01(h.x) * 2.0f - 1.0f;
    float phi = vfx_u01(h.y) * kBakeTwoPi;
    float r   = sqrt(max(0.0f, 1.0f - z * z));
    return float3(r * cos(phi), r * sin(phi), z);
}

inline float2 bake_grad2(int2 cell, int period, uint seed) {
    uint cx = bake_wrap_i(cell.x, period);
    uint cy = bake_wrap_i(cell.y, period);
    uint h  = vfx_pcg_hash(cx * 374761393u + cy * 668265263u + seed * 1442695041u);
    float a = vfx_u01(h) * kBakeTwoPi;
    return float2(cos(a), sin(a));
}

/* Periodic 3D quintic Perlin noise with exact analytic gradient (w.r.t. lattice coord p = uvw * period).
 * Returns float4(dN/dx, dN/dy, dN/dz, N). C2-continuous potential -> C1 divergence-free curl. */
inline float4 bake_perlin3_grad(float3 uvw, int period, uint seed) {
    float3 p  = uvw * float(period);
    float3 fl = floor(p);
    int3   i  = int3(fl);
    float3 f  = p - fl;

    float3 u  = f * f * f * (f * (f * 6.0f - 15.0f) + 10.0f);
    float3 du = 30.0f * f * f * (f * (f - 2.0f) + 1.0f);

    float3 ga = bake_grad3(i + int3(0, 0, 0), period, seed);
    float3 gb = bake_grad3(i + int3(1, 0, 0), period, seed);
    float3 gc = bake_grad3(i + int3(0, 1, 0), period, seed);
    float3 gd = bake_grad3(i + int3(1, 1, 0), period, seed);
    float3 ge = bake_grad3(i + int3(0, 0, 1), period, seed);
    float3 gf = bake_grad3(i + int3(1, 0, 1), period, seed);
    float3 gg = bake_grad3(i + int3(0, 1, 1), period, seed);
    float3 gh = bake_grad3(i + int3(1, 1, 1), period, seed);

    float va = dot(ga, f - float3(0.0f, 0.0f, 0.0f));
    float vb = dot(gb, f - float3(1.0f, 0.0f, 0.0f));
    float vc = dot(gc, f - float3(0.0f, 1.0f, 0.0f));
    float vd = dot(gd, f - float3(1.0f, 1.0f, 0.0f));
    float ve = dot(ge, f - float3(0.0f, 0.0f, 1.0f));
    float vf = dot(gf, f - float3(1.0f, 0.0f, 1.0f));
    float vg = dot(gg, f - float3(0.0f, 1.0f, 1.0f));
    float vh = dot(gh, f - float3(1.0f, 1.0f, 1.0f));

    float k0 = va;
    float k1 = vb - va;
    float k2 = vc - va;
    float k3 = ve - va;
    float k4 = va - vb - vc + vd;
    float k5 = va - vc - ve + vg;
    float k6 = va - vb - ve + vf;
    float k7 = -va + vb + vc - vd + ve - vf - vg + vh;

    float val = k0 + k1 * u.x + k2 * u.y + k3 * u.z
              + k4 * u.x * u.y + k5 * u.y * u.z + k6 * u.z * u.x
              + k7 * u.x * u.y * u.z;

    float3 g_interp = ga
        + u.x * (gb - ga)
        + u.y * (gc - ga)
        + u.z * (ge - ga)
        + u.x * u.y * (ga - gb - gc + gd)
        + u.y * u.z * (ga - gc - ge + gg)
        + u.z * u.x * (ga - gb - ge + gf)
        + u.x * u.y * u.z * (-ga + gb + gc - gd + ge - gf - gg + gh);

    float3 d_interp = du * float3(
        k1 + k4 * u.y + k6 * u.z + k7 * u.y * u.z,
        k2 + k5 * u.z + k4 * u.x + k7 * u.z * u.x,
        k3 + k6 * u.x + k5 * u.y + k7 * u.x * u.y);

    return float4(g_interp + d_interp, val);
}

inline float bake_perlin3(float3 uvw, int period, uint seed) {
    float3 p  = uvw * float(period);
    float3 fl = floor(p);
    int3   i  = int3(fl);
    float3 f  = p - fl;
    float3 u  = f * f * f * (f * (f * 6.0f - 15.0f) + 10.0f);

    float va = dot(bake_grad3(i + int3(0, 0, 0), period, seed), f - float3(0, 0, 0));
    float vb = dot(bake_grad3(i + int3(1, 0, 0), period, seed), f - float3(1, 0, 0));
    float vc = dot(bake_grad3(i + int3(0, 1, 0), period, seed), f - float3(0, 1, 0));
    float vd = dot(bake_grad3(i + int3(1, 1, 0), period, seed), f - float3(1, 1, 0));
    float ve = dot(bake_grad3(i + int3(0, 0, 1), period, seed), f - float3(0, 0, 1));
    float vf = dot(bake_grad3(i + int3(1, 0, 1), period, seed), f - float3(1, 0, 1));
    float vg = dot(bake_grad3(i + int3(0, 1, 1), period, seed), f - float3(0, 1, 1));
    float vh = dot(bake_grad3(i + int3(1, 1, 1), period, seed), f - float3(1, 1, 1));

    float x00 = mix(va, vb, u.x);
    float x10 = mix(vc, vd, u.x);
    float x01 = mix(ve, vf, u.x);
    float x11 = mix(vg, vh, u.x);
    return mix(mix(x00, x10, u.y), mix(x01, x11, u.y), u.z);
}

/* Periodic 2D quintic Perlin noise with exact analytic gradient. Returns float3(dN/dx, dN/dy, N). */
inline float3 bake_perlin2_grad(float2 uv, int period, uint seed) {
    float2 p  = uv * float(period);
    float2 fl = floor(p);
    int2   i  = int2(fl);
    float2 f  = p - fl;

    float2 u  = f * f * f * (f * (f * 6.0f - 15.0f) + 10.0f);
    float2 du = 30.0f * f * f * (f * (f - 2.0f) + 1.0f);

    float2 ga = bake_grad2(i + int2(0, 0), period, seed);
    float2 gb = bake_grad2(i + int2(1, 0), period, seed);
    float2 gc = bake_grad2(i + int2(0, 1), period, seed);
    float2 gd = bake_grad2(i + int2(1, 1), period, seed);

    float va = dot(ga, f - float2(0.0f, 0.0f));
    float vb = dot(gb, f - float2(1.0f, 0.0f));
    float vc = dot(gc, f - float2(0.0f, 1.0f));
    float vd = dot(gd, f - float2(1.0f, 1.0f));

    float k1 = vb - va;
    float k2 = vc - va;
    float k3 = va - vb - vc + vd;
    float val = va + k1 * u.x + k2 * u.y + k3 * u.x * u.y;

    float2 g_interp = ga + u.x * (gb - ga) + u.y * (gc - ga) + u.x * u.y * (ga - gb - gc + gd);
    float2 d_interp = du * float2(k1 + k3 * u.y, k2 + k3 * u.x);
    return float3(g_interp + d_interp, val);
}

/* Periodic 3D Worley (F1, F2) distances in cell units. */
inline float2 bake_worley3(float3 uvw, int period, uint seed) {
    float3 p  = uvw * float(period);
    float3 fl = floor(p);
    int3   i  = int3(fl);
    float3 f  = p - fl;

    float d1 = 8.0f;
    float d2 = 8.0f;
    for (int dz = -1; dz <= 1; ++dz) {
        for (int dy = -1; dy <= 1; ++dy) {
            for (int dx = -1; dx <= 1; ++dx) {
                int3  o = int3(dx, dy, dz);
                uint3 c = uint3(bake_wrap_i(i.x + dx, period),
                                bake_wrap_i(i.y + dy, period),
                                bake_wrap_i(i.z + dz, period));
                uint3 h = vfx_pcg3d(c + uint3(seed * 29u + 3u, seed * 43u + 11u, seed * 71u + 19u));
                float3 pt = float3(o) + float3(vfx_u01(h.x), vfx_u01(h.y), vfx_u01(h.z));
                float3 diff = pt - f;
                float  dist2 = dot(diff, diff);
                if (dist2 < d1) {
                    d2 = d1;
                    d1 = dist2;
                } else if (dist2 < d2) {
                    d2 = dist2;
                }
            }
        }
    }
    return float2(sqrt(d1), sqrt(d2));
}

/* Periodic 2D Worley F1 distance in cell units. */
inline float bake_worley2_f1(float2 uv, int period, uint seed) {
    float2 p  = uv * float(period);
    float2 fl = floor(p);
    int2   i  = int2(fl);
    float2 f  = p - fl;

    float d1 = 8.0f;
    for (int dy = -1; dy <= 1; ++dy) {
        for (int dx = -1; dx <= 1; ++dx) {
            uint cx = bake_wrap_i(i.x + dx, period);
            uint cy = bake_wrap_i(i.y + dy, period);
            uint h0 = vfx_pcg_hash(cx * 374761393u + cy * 668265263u + seed * 2246822519u);
            uint h1 = vfx_pcg_hash(h0 ^ 0x9E3779B9u);
            float2 diff = float2(float(dx) + vfx_u01(h0), float(dy) + vfx_u01(h1)) - f;
            d1 = min(d1, dot(diff, diff));
        }
    }
    return sqrt(d1);
}

inline float bake_remap(float v, float lo, float hi) {
    return saturate((v - lo) / max(hi - lo, 1e-5f));
}

/* ============================================================================
 * 2. Kernel: vfx_bake_curl3d (64^3 RGBA16Float)
 *    3-octave integer-period (4, 8, 16) analytic divergence-free curl .xyz + FBM .w
 * ============================================================================ */

kernel void vfx_bake_curl3d(
    texture3d<half, access::write> out_curl [[texture(0)]],
    uint3 gid [[thread_position_in_grid]])
{
    if (any(gid >= uint3(VFX_CURL_RES))) return;

    float3 uvw = (float3(gid) + 0.5f) * (1.0f / float(VFX_CURL_RES));
    const int   kPeriods[3] = { 4, 8, 16 };
    const float kWeights[3] = { 0.57f, 0.29f, 0.14f };

    float3 curl_sum = float3(0.0f);
    float  fbm_sum  = 0.0f;

    /* Linearity of curl keeps sum_k w_k * curl(Psi_k) strictly divergence-free. */
    for (uint o = 0u; o < 3u; ++o) {
        int   per = kPeriods[o];
        float w   = kWeights[o];
        uint  sb  = 101u + o * 37u;

        float4 px = bake_perlin3_grad(uvw, per, sb);
        float4 py = bake_perlin3_grad(uvw, per, sb + 11u);
        float4 pz = bake_perlin3_grad(uvw, per, sb + 23u);

        float3 c = float3(pz.y - py.z, px.z - pz.x, py.x - px.y);
        curl_sum += c * w;
        fbm_sum  += px.w * w;
    }

    /* Scale analytic lattice-space curl and FBM to ~[-1, 1] well-conditioned range. */
    float3 curl_out = curl_sum * 0.55f;
    float  fbm_out  = clamp(fbm_sum * 1.45f, -1.0f, 1.0f);
    out_curl.write(half4(half3(curl_out), half(fbm_out)), gid);
}

/* ============================================================================
 * 3. Kernels: vfx_bake_sixway_density & vfx_bake_sixway_project
 *    4 archetypes (smoke, dust, fire, plasma) x 8 seamlessly looping frames.
 *    sixway_pos: (+X, +Y, +Z, alpha)
 *    sixway_neg: (-X, -Y, -Z, emissive_core)
 *    Stored un-premultiplied L6 / max(alpha, 1e-4), and 1.0 where alpha < 1e-3.
 * ============================================================================ */

inline float bake_fbm3(float3 uvw, uint seed) {
    float n = 0.0f;
    n += 0.55f * bake_perlin3(uvw, 4,  seed);
    n += 0.30f * bake_perlin3(uvw, 8,  seed + 13u);
    n += 0.15f * bake_perlin3(uvw, 16, seed + 29u);
    return n * 0.5f + 0.5f; /* ~[0, 1] */
}

/* 2-phase seamlessly looping advected FBM (phase u in [0, 1), drift is integer-compatible or blended). */
inline float bake_loop_fbm3(float3 uvw, float3 drift, float u, uint seed) {
    float u0 = fract(u);
    float u1 = fract(u + 0.5f);
    float w0 = sin(u0 * kBakePi);
    w0 *= w0;
    float w1 = 1.0f - w0;
    float n0 = bake_fbm3(uvw - drift * (u0 - 0.5f), seed);
    float n1 = bake_fbm3(uvw - drift * (u1 - 0.5f) + float3(0.37f, 0.19f, 0.61f), seed);
    return n0 * w0 + n1 * w1;
}

kernel void vfx_bake_sixway_density(
    constant VfxBakeParams&        params  [[buffer(VFX_B_PARAMS)]],
    texture3d<half, access::write> out_vol [[texture(0)]],
    uint3 gid [[thread_position_in_grid]])
{
    if (any(gid >= uint3(VFX_SIXWAY_VOL_RES))) return;

    float3 uvw = (float3(gid) + 0.5f) * (1.0f / float(VFX_SIXWAY_VOL_RES));
    float3 p   = uvw * 2.0f - 1.0f; /* [-1, 1]^3; +X right, +Y top, +Z front/cam */

    float r = length(p);
    if (r >= 0.96f) {
        out_vol.write(half4(0.0h), gid);
        return;
    }

    uint  arch = params.arch & 3u;
    uint  frm  = params.frame % VFX_SIXWAY_FRAMES;
    uint  seed = (params.seed != 0u ? params.seed : 1337u) + arch * 97u;
    float u    = float(frm) * (1.0f / float(VFX_SIXWAY_FRAMES));
    float phi  = u * kBakeTwoPi;

    /* Closed circular orbit in [0, 1)^3 ensures exact frame-7 -> frame-0 periodicity. */
    float3 orbit = float3(cos(phi), sin(phi), 0.6f * sin(phi + 1.05f));
    float  edge  = 1.0f - smoothstep(0.76f, 0.95f, r);
    float  dens  = 0.0f;

    if (arch == VFX_PUFF_SMOKE) {
        /* Billowy cauliflower Perlin-Worley puff with soft multi-lobe silhouette. */
        float3 q   = uvw + orbit * 0.065f;
        float  fbm = bake_loop_fbm3(q, float3(0.04f, 0.14f, 0.02f), u, seed);
        float  w1  = 1.0f - saturate(bake_worley3(q, 4, seed + 5u).x);
        float  w2  = 1.0f - saturate(bake_worley3(q * 1.0f + orbit * 0.04f, 8, seed + 17u).x);
        float  pw  = mix(fbm, 0.65f * w1 + 0.35f * w2, 0.62f);

        float  env = 1.0f - smoothstep(0.28f, 0.90f, r);
        /* Subtle 3-lobe asymmetry so puffs don't read as spheres. */
        float  lobe = 0.16f * (1.0f - smoothstep(0.15f, 0.52f, length(p - float3( 0.24f,  0.14f,  0.08f))))
                    + 0.14f * (1.0f - smoothstep(0.15f, 0.50f, length(p - float3(-0.22f, -0.06f, -0.10f))));
        float  shape = saturate(env + lobe * edge);
        dens = bake_remap(pw * shape, 0.18f, 0.68f) * edge;
    } else if (arch == VFX_PUFF_DUST) {
        /* Softer, slightly flattened, wispy fine-grain dust cloud. */
        float3 pf  = float3(p.x, p.y * 1.18f, p.z);
        float  rf  = length(pf);
        float3 q   = uvw + orbit * 0.055f;
        float  fbm = bake_loop_fbm3(q, float3(0.12f, 0.06f, 0.03f), u, seed);
        float  w1  = 1.0f - saturate(bake_worley3(q, 6, seed + 9u).x);
        float  pw  = mix(fbm, w1, 0.35f);
        float  env = 1.0f - smoothstep(0.18f, 0.92f, rf);
        dens = bake_remap(pw * env, 0.14f, 0.78f) * 0.72f * edge;
    } else if (arch == VFX_PUFF_FIRE) {
        /* Upward-tapering turbulent flame plume with rising 2-phase loop & dense core. */
        float  taper = mix(0.95f, 1.55f, saturate(p.y * 0.5f + 0.5f));
        float3 pf    = float3(p.x * taper, (p.y + 0.10f) * 0.92f, p.z * taper);
        float  rf    = length(pf);
        float  fbm   = bake_loop_fbm3(uvw + orbit * 0.045f, float3(0.0f, 0.36f, 0.0f), u, seed);
        float  ridge = 1.0f - fabs(fbm * 2.0f - 1.0f);
        float  w1    = 1.0f - saturate(bake_worley3(uvw + orbit * 0.05f, 5, seed + 21u).x);
        float  turb  = 0.50f * fbm + 0.30f * ridge + 0.20f * w1;
        float  env   = 1.0f - smoothstep(0.16f, 0.88f, rf);
        dens = bake_remap(turb * env + 0.14f * env * env, 0.20f, 0.70f) * edge;
    } else {
        /* VFX_PUFF_PLASMA: filamentary cellular Worley (F2 - F1) + ridged FBM energy cloud. */
        float3 q     = uvw + orbit * 0.075f;
        float  fbm   = bake_loop_fbm3(q, float3(0.10f, 0.10f, -0.08f), u, seed);
        float  ridge = pow(1.0f - fabs(fbm * 2.0f - 1.0f), 1.6f);
        float2 wf    = bake_worley3(q, 5, seed + 33u);
        float  fil   = 1.0f - smoothstep(0.0f, 0.32f, wf.y - wf.x);
        float  env   = 1.0f - smoothstep(0.20f, 0.90f, r);
        float  shell = exp(-pow((r - 0.42f) * 3.2f, 2.0f));
        float  sig   = (0.45f * ridge + 0.40f * fil + 0.25f * (1.0f - saturate(wf.x))) * (0.65f * env + 0.55f * shell);
        dens = bake_remap(sig, 0.20f, 0.74f) * edge;
    }

    out_vol.write(half4(half(saturate(dens)), 0.0h, 0.0h, 0.0h), gid);
}

inline float bake_march_axis_tau(texture3d<half, access::sample> vol, sampler lin_clamp,
                                 float3 uvw, float3 dir, float rem_dist) {
    if (rem_dist <= 1e-4f) return 0.0f;
    const int kSteps = 12;
    float ds  = rem_dist * (1.0f / float(kSteps));
    float tau = 0.0f;
    for (int j = 0; j < kSteps; ++j) {
        float3 sp = uvw + dir * ((float(j) + 0.5f) * ds);
        tau += float(vol.sample(lin_clamp, sp, level(0.0f)).x);
    }
    return tau * ds;
}

kernel void vfx_bake_sixway_project(
    constant VfxBakeParams&              params    [[buffer(VFX_B_PARAMS)]],
    texture3d<half, access::sample>      vol       [[texture(VFX_T_SRC)]],
    texture2d_array<half, access::write> out_pos   [[texture(VFX_T_DST0)]],
    texture2d_array<half, access::write> out_neg   [[texture(VFX_T_DST1)]],
    sampler                              lin_clamp [[sampler(VFX_S_LINEAR_CLAMP)]],
    uint2 gid [[thread_position_in_grid]])
{
    if (any(gid >= uint2(VFX_SIXWAY_RES))) return;

    uint   slice = min(params.slice, VFX_SIXWAY_SLICES - 1u);
    uint   arch  = params.arch & 3u;
    float2 uv    = (float2(gid) + 0.5f) * (1.0f / float(VFX_SIXWAY_RES));
    /* Image y=0 is top (+Y in volume); x=1 is right (+X in volume). */
    float  vx    = uv.x;
    float  vy    = 1.0f - uv.y;

    /* Per-archetype extinction coefficient (in normalized [0, 1] volume thickness units). */
    const float kSigmaT[4]   = { 5.8f, 3.6f, 4.6f, 4.2f };
    const float kCoreGain[4] = { 0.85f, 0.70f, 1.45f, 1.55f };
    float sigma_t   = kSigmaT[arch];
    float core_gain = kCoreGain[arch];

    /* Pass 1: 48-step front-to-back (+Z -> -Z) density sample for exact +-Z optical depth. */
    const int   kZSteps = 48;
    const float dz      = 1.0f / float(kZSteps);
    half  rho_buf[kZSteps];
    float tau_total_z = 0.0f;

    for (int k = 0; k < kZSteps; ++k) {
        float vz = 1.0f - (float(k) + 0.5f) * dz;
        half  rk = vol.sample(lin_clamp, float3(vx, vy, vz), level(0.0f)).x;
        rho_buf[k] = rk;
        tau_total_z += float(rk) * dz;
    }

    if (tau_total_z < 1e-4f) {
        out_pos.write(half4(1.0h, 1.0h, 1.0h, 0.0h), gid, slice);
        out_neg.write(half4(1.0h, 1.0h, 1.0h, 0.0h), gid, slice);
        return;
    }

    /* Pass 2: front-to-back emission/scattering integration with 6-axis Beer-Lambert sweep. */
    float  T_v    = 1.0f;
    float  tau_pz = 0.0f;
    float3 L_pos  = float3(0.0f);
    float3 L_neg  = float3(0.0f);
    float  core   = 0.0f;

    float rem_px = max(0.0f, 0.98f - vx);
    float rem_nx = max(0.0f, vx - 0.02f);
    float rem_py = max(0.0f, 0.98f - vy);
    float rem_ny = max(0.0f, vy - 0.02f);
    float px2    = (vx * 2.0f - 1.0f) * (vx * 2.0f - 1.0f);
    float py2    = (vy * 2.0f - 1.0f) * (vy * 2.0f - 1.0f);

    for (int k = 0; k < kZSteps; ++k) {
        float rk = float(rho_buf[k]);
        float half_seg = 0.5f * rk * dz;
        float tau_z_front = tau_pz + half_seg;
        tau_pz += rk * dz;

        if (rk <= 1e-3f) continue;

        float vz  = 1.0f - (float(k) + 0.5f) * dz;
        float3 sp = float3(vx, vy, vz);
        float tau_z_back = max(0.0f, tau_total_z - tau_z_front);

        float tau_px = bake_march_axis_tau(vol, lin_clamp, sp, float3( 1.0f,  0.0f, 0.0f), rem_px);
        float tau_nx = bake_march_axis_tau(vol, lin_clamp, sp, float3(-1.0f,  0.0f, 0.0f), rem_nx);
        float tau_py = bake_march_axis_tau(vol, lin_clamp, sp, float3( 0.0f,  1.0f, 0.0f), rem_py);
        float tau_ny = bake_march_axis_tau(vol, lin_clamp, sp, float3( 0.0f, -1.0f, 0.0f), rem_ny);

        float3 T_pos = exp(-sigma_t * float3(tau_px, tau_py, tau_z_front));
        float3 T_neg = exp(-sigma_t * float3(tau_nx, tau_ny, tau_z_back));

        float dA = 1.0f - exp(-sigma_t * rk * dz);
        float w  = T_v * dA;

        L_pos += w * T_pos;
        L_neg += w * T_neg;

        float pz = vz * 2.0f - 1.0f;
        float r2 = px2 + py2 + pz * pz;
        float heat_k = saturate(rk * core_gain * (1.0f - 0.55f * r2));
        core += w * heat_k;

        T_v *= (1.0f - dA);
        if (T_v < 1e-3f) break;
    }

    float alpha = 1.0f - T_v;
    if (alpha < 1e-3f) {
        /* Write 1.0 in lighting channels so bilinear/mip filtering never bleeds dark halos. */
        out_pos.write(half4(1.0h, 1.0h, 1.0h, 0.0h), gid, slice);
        out_neg.write(half4(1.0h, 1.0h, 1.0h, 0.0h), gid, slice);
        return;
    }

    float inv_a = 1.0f / max(alpha, 1e-4f);
    out_pos.write(half4(half3(saturate(L_pos * inv_a)), half(saturate(alpha))), gid, slice);
    out_neg.write(half4(half3(saturate(L_neg * inv_a)), half(saturate(core * inv_a))), gid, slice);
}

/* ============================================================================
 * 4. Kernel: vfx_bake_detail_noise (256^2 RG8Unorm: R = FBM, G = Worley F1)
 * ============================================================================ */

kernel void vfx_bake_detail_noise(
    texture2d<half, access::write> out_detail [[texture(0)]],
    uint2 gid [[thread_position_in_grid]])
{
    if (any(gid >= uint2(VFX_DETAIL_RES))) return;

    float2 uv = (float2(gid) + 0.5f) * (1.0f / float(VFX_DETAIL_RES));

    float fbm = 0.0f;
    fbm += 0.50f * bake_perlin2_grad(uv, 4,  401u).z;
    fbm += 0.25f * bake_perlin2_grad(uv, 8,  419u).z;
    fbm += 0.15f * bake_perlin2_grad(uv, 16, 433u).z;
    fbm += 0.10f * bake_perlin2_grad(uv, 32, 449u).z;
    float r = saturate(fbm * 0.72f + 0.5f);

    float w0 = bake_worley2_f1(uv, 8,  503u);
    float w1 = bake_worley2_f1(uv, 16, 521u);
    float g  = saturate(0.70f * w0 + 0.30f * w1);

    out_detail.write(half4(half(r), half(g), 0.0h, 1.0h), gid);
}

/* ============================================================================
 * 5. Kernel: vfx_bake_haze_noise (128^2 RG8Snorm: exact zero-mean 2D curl)
 * ============================================================================ */

kernel void vfx_bake_haze_noise(
    texture2d<half, access::write> out_haze [[texture(0)]],
    uint2 gid [[thread_position_in_grid]])
{
    if (any(gid >= uint2(VFX_HAZE_RES))) return;

    float2 uv = (float2(gid) + 0.5f) * (1.0f / float(VFX_HAZE_RES));

    /* 2D curl (-dP/dy, dP/dx) of a periodic potential has exact zero mean over the tile. */
    float2 g = float2(0.0f);
    g += 0.55f * bake_perlin2_grad(uv, 4,  701u).xy;
    g += 0.30f * bake_perlin2_grad(uv, 8,  719u).xy;
    g += 0.15f * bake_perlin2_grad(uv, 16, 733u).xy;

    float2 curl2 = clamp(float2(-g.y, g.x) * 0.65f, float2(-1.0f), float2(1.0f));
    out_haze.write(half4(half(curl2.x), half(curl2.y), 0.0h, 0.0h), gid);
}

/* ============================================================================
 * 6. Kernel: vfx_bake_ramp_lut (256x4 RGBA16Float, linear pre-AgX HDR)
 *    Row 0: Planckian 800-6500 K    | Row 1: Gold ember
 *    Row 2: Eclipse violet-crimson   | Row 3: Blood crimson
 * ============================================================================ */

/* Wyman, Sloan & Shirley (2013) analytic fit to CIE 1931 2-deg XYZ color matching functions. */
inline float3 bake_cie_xyz_1931(float nm) {
    float t1 = (nm - 442.0f) * ((nm < 442.0f) ? 0.0624f : 0.0374f);
    float t2 = (nm - 599.8f) * ((nm < 599.8f) ? 0.0264f : 0.0323f);
    float t3 = (nm - 501.1f) * ((nm < 501.1f) ? 0.0490f : 0.0382f);
    float x  = 0.362f * exp(-0.5f * t1 * t1)
             + 1.056f * exp(-0.5f * t2 * t2)
             - 0.065f * exp(-0.5f * t3 * t3);

    float y1 = (nm - 568.8f) * ((nm < 568.8f) ? 0.0213f : 0.0247f);
    float y2 = (nm - 530.9f) * ((nm < 530.9f) ? 0.0613f : 0.0322f);
    float y  = 0.821f * exp(-0.5f * y1 * y1)
             + 0.286f * exp(-0.5f * y2 * y2);

    float z1 = (nm - 437.0f) * ((nm < 437.0f) ? 0.0845f : 0.0278f);
    float z2 = (nm - 459.0f) * ((nm < 459.0f) ? 0.0385f : 0.0725f);
    float z  = 1.217f * exp(-0.5f * z1 * z1)
             + 0.681f * exp(-0.5f * z2 * z2);
    return float3(x, y, z);
}

inline float3 bake_planck_srgb_linear(float kelvin) {
    /* c2 = h*c/k_B = 1.438776877e7 nm*K. Integrate 380..740 nm (19 samples, 20 nm step). */
    const float kC2 = 1.438776877e7f;
    float3 xyz = float3(0.0f);
    for (int i = 0; i < 19; ++i) {
        float nm  = 380.0f + float(i) * 20.0f;
        float lm  = nm * 1e-3f; /* micrometers, avoids overflow in lambda^5 */
        float lm2 = lm * lm;
        float lm5 = lm2 * lm2 * lm;
        float ex  = min(kC2 / (nm * kelvin), 80.0f);
        float rad = 1.0f / (lm5 * max(exp(ex) - 1.0f, 1e-12f));
        xyz += bake_cie_xyz_1931(nm) * rad;
    }
    /* CIE XYZ (D65) -> linear Rec.709 / sRGB. */
    float3 rgb = float3(
         3.2404542f * xyz.x - 1.5371385f * xyz.y - 0.4985314f * xyz.z,
        -0.9692660f * xyz.x + 1.8760108f * xyz.y + 0.0415560f * xyz.z,
         0.0556434f * xyz.x - 0.2040259f * xyz.y + 1.0572252f * xyz.z);
    rgb = max(rgb, float3(0.0f));
    float m = max(rgb.x, max(rgb.y, rgb.z));
    return (m > 1e-20f) ? (rgb / m) : float3(0.0f);
}

inline float3 bake_ramp5(float t, float3 c0, float3 c1, float3 c2, float3 c3, float3 c4) {
    float s = saturate(t) * 4.0f;
    if (s < 1.0f) return mix(c0, c1, smoothstep(0.0f, 1.0f, s));
    if (s < 2.0f) return mix(c1, c2, smoothstep(0.0f, 1.0f, s - 1.0f));
    if (s < 3.0f) return mix(c2, c3, smoothstep(0.0f, 1.0f, s - 2.0f));
    return mix(c3, c4, smoothstep(0.0f, 1.0f, s - 3.0f));
}

kernel void vfx_bake_ramp_lut(
    texture2d<half, access::write> out_ramp [[texture(0)]],
    uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= VFX_RAMP_W || gid.y >= VFX_RAMP_H) return;

    float  t   = float(gid.x) * (1.0f / float(VFX_RAMP_W - 1u));
    float3 rgb = float3(0.0f);

    if (gid.y == VFX_RAMP_PLANCK) {
        float kelvin = mix(800.0f, 6500.0f, t);
        float3 chrom = bake_planck_srgb_linear(kelvin);
        /* Smooth perceptual radiance envelope: dark soot at 800 K -> bright white HDR at 6500 K. */
        float gain = smoothstep(0.0f, 0.18f, t) * mix(0.25f, 1.80f, pow(t, 1.15f));
        rgb = chrom * gain;
    } else if (gid.y == VFX_RAMP_GOLD_EMBER) {
        rgb = bake_ramp5(t,
            float3(0.012f, 0.001f, 0.000f),
            float3(0.620f, 0.075f, 0.006f),
            float3(1.180f, 0.340f, 0.032f),
            float3(1.500f, 0.880f, 0.240f),
            float3(1.900f, 1.620f, 1.180f));
    } else if (gid.y == VFX_RAMP_VIOLET_CYAN) {
        /* Frozen ABI slot -> deep eclipse violet-crimson -> blood-crimson -> molten-scarlet -> white-gold */
        rgb = bake_ramp5(t,
            float3(0.008f, 0.001f, 0.010f),
            float3(0.340f, 0.022f, 0.130f),
            float3(0.980f, 0.055f, 0.095f),
            float3(1.520f, 0.260f, 0.055f),
            float3(1.950f, 1.380f, 0.860f));
    } else {
        /* VFX_RAMP_CRIMSON: charred-ember -> blood-crimson -> molten-magma -> white-gold */
        rgb = bake_ramp5(t,
            float3(0.012f, 0.000f, 0.002f),
            float3(0.520f, 0.012f, 0.018f),
            float3(1.220f, 0.065f, 0.022f),
            float3(1.600f, 0.380f, 0.065f),
            float3(1.950f, 1.420f, 0.880f));
    }

    float a = smoothstep(0.0f, 0.12f, t);
    out_ramp.write(half4(half3(rgb), half(a)), gid);
}
