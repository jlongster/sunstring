#ifndef BOW_WATER_SKY_V5_H
#define BOW_WATER_SKY_V5_H

/*
 * bow v5 — AAA Stylized-Realistic Golden-Hour Sky & Pond Water (MSL 3.2)
 *
 * Self-contained, zero-warning header (-std=metal3.2 -O3 -ffast-math -Wall -Wextra -Werror).
 * Zero symbol collisions with bow.metal, pbr_common.h, or pbr_shading.h
 * (all internal helpers are prefixed wsv5_ and declared inline).
 *
 * Sky:
 *   - Physical-feeling Rayleigh + Mie (Cornette-Shanks / dual-lobe HG) +
 *     Chappuis-band ozone absorption (twilight-violet / cobalt zenith,
 *     rosy anti-solar Belt of Venus, luminous amber-gold solar horizon)
 *   - Limb-darkened crisp sun disc + warm corona (occluded by clouds)
 *   - 2-layer sculpted volumetric-feeling procedural clouds:
 *       1) High wispy domain-warped cirrus filaments
 *       2) Billowy cumulus-stratus (FBM + inverted-billow puffs, 3-tap
 *          directional self-shadowing, Beer-Powder lighting, silver-lining
 *          forward scatter, warm peach-gold undersides, cool lavender-blue bellies)
 *   - 2-layer crisp twinkling stars near the cool zenith
 *   - Height-attenuated golden-hour aerial perspective (God Mode safe)
 *
 * Pond Water:
 *   - 4-octave animated Gerstner swell + 4-octave FBM capillary ripples
 *   - Dual-layer animated Voronoi underwater caustics with chromatic split
 *   - Beer-Lambert depth absorption (golden-teal shallows -> emerald-indigo deep)
 *   - Organic FBM + Voronoi-broken animated shoreline foam (no flat white oval!)
 *   - Schlick Fresnel reflecting skyIbl + live clouds + glittering GGX sun sparkles
 */

#ifndef __METAL_VERSION__
#error "water_sky_v5.h is MSL 3.2 only."
#endif

#include <metal_stdlib>
using namespace metal;
#include "game_abi.h"

/* ============================================================================
 * 1. Constants & Internal Noise / Math Helpers
 * ============================================================================ */

static constant constexpr float kWsv5Pi            = 3.14159265358979323846f;
static constant constexpr float kWsv5InvPi         = 0.31830988618379067154f;
static constant constexpr float kWsv5Inv4Pi        = 0.07957747154594766788f;
static constant constexpr uint  kWsv5PondSandLayer = 4u; /* matches PBR_MAT_POND_SAND */

inline float3 wsv5_safe_norm(float3 v, float3 fb = float3(0.0f, 1.0f, 0.0f)) {
    float l2 = dot(v, v);
    return (l2 > 1e-10f) ? (v * rsqrt(l2)) : fb;
}

inline float wsv5_hash21(float2 p) {
    float3 p3 = fract(float3(p.x, p.y, p.x) * 0.1031f);
    p3 += dot(p3, p3.yzx + 33.33f);
    return fract((p3.x + p3.y) * p3.z);
}

inline float2 wsv5_hash22(float2 p) {
    float3 p3 = fract(float3(p.x, p.y, p.x) * float3(0.1031f, 0.1030f, 0.0973f));
    p3 += dot(p3, p3.yzx + 33.33f);
    return fract((p3.xx + p3.yz) * p3.zy);
}

inline float wsv5_vnoise(float2 p) {
    float2 i = floor(p);
    float2 f = fract(p);
    float2 u = f * f * (3.0f - 2.0f * f);
    float a = wsv5_hash21(i);
    float b = wsv5_hash21(i + float2(1.0f, 0.0f));
    float c = wsv5_hash21(i + float2(0.0f, 1.0f));
    float d = wsv5_hash21(i + float2(1.0f, 1.0f));
    return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}

inline float2 wsv5_rot_oct(float2 p) {
    /* ~36.87 deg rotation * 2.03 lacunarity (no axis-aligned grid artifacts). */
    return float2(1.624f * p.x - 1.218f * p.y, 1.218f * p.x + 1.624f * p.y);
}

inline float wsv5_fbm3(float2 p) {
    float s = 0.0f;
    float a = 0.52f;
    for (int i = 0; i < 3; ++i) {
        s += a * wsv5_vnoise(p);
        p  = wsv5_rot_oct(p) + float2(17.1f, 31.7f);
        a *= 0.5f;
    }
    return s;
}

inline float wsv5_fbm4(float2 p) {
    float s = 0.0f;
    float a = 0.52f;
    for (int i = 0; i < 4; ++i) {
        s += a * wsv5_vnoise(p);
        p  = wsv5_rot_oct(p) + float2(13.7f, 29.3f);
        a *= 0.49f;
    }
    return s;
}

/* Rounded cumulus-like billow FBM (1 - |2n - 1|). */
inline float wsv5_billow3(float2 p) {
    float s = 0.0f;
    float a = 0.54f;
    for (int i = 0; i < 3; ++i) {
        float n = 1.0f - abs(wsv5_vnoise(p) * 2.0f - 1.0f);
        s += a * (n * n);
        p  = wsv5_rot_oct(p) + float2(7.3f, 19.9f);
        a *= 0.48f;
    }
    return s;
}

/* Henyey-Greenstein phase function (normalized over 4*pi). */
inline float wsv5_phase_hg(float cos_theta, float g) {
    float g2 = g * g;
    float d  = max(1.0f + g2 - 2.0f * g * cos_theta, 1e-4f);
    return kWsv5Inv4Pi * (1.0f - g2) / (d * sqrt(d));
}

/* Rayleigh phase function. */
inline float wsv5_phase_rayleigh(float cos_theta) {
    return (3.0f / (16.0f * kWsv5Pi)) * (1.0f + cos_theta * cos_theta);
}

/* ============================================================================
 * 2. AAA Golden-Hour Sky: Rayleigh + Mie + Ozone + Stars + Sun + 2-Layer Clouds
 * ============================================================================ */

struct SkyV5CloudResult {
    float3 color;              /* pre-lit cloud radiance (un-premultiplied) */
    float  alpha;              /* composite opacity [0, 1] */
    float  sun_transmittance;  /* occlusion factor for sun disc/corona [0, 1] */
};

/*
 * Physical-feeling Rayleigh + Mie + Chappuis-band ozone sky dome.
 * Calibrated to bow's HDR exposure (zenith ~0.03..0.34, warm horizon ~1.3..1.9).
 * Smoothly handles rd.y < 0 with warm sunlit ground bounce for IBL/reflections.
 */
inline float3 sky_v5_eval_base(float3 rd, float3 sun_dir, float turbidity = 1.0f) {
    float3 d   = wsv5_safe_norm(rd, float3(0.0f, 1.0f, 0.0f));
    float3 s   = wsv5_safe_norm(sun_dir, float3(0.0f, 0.25f, 0.968f));
    float  y   = max(d.y, 0.0f);
    float  mu  = clamp(dot(d, s), -1.0f, 1.0f);
    float  sun_amt = max(mu, 0.0f);
    float  sun_el  = clamp(s.y, -0.08f, 1.0f);
    float  turb    = clamp(turbidity, 0.4f, 2.2f);

    /* Approximate curved-atmosphere optical airmass (smooth at horizon). */
    float air_v = 1.0f / (y + 0.115f * pow(max(1.0f - y, 0.0f), 2.4f) + 0.035f);
    float air_s = 1.0f / (max(sun_el, 0.0f) + 0.13f);
    air_v = min(air_v, 11.5f);
    air_s = min(air_s, 7.8f);

    /* Scattering & Chappuis-band ozone absorption coefficients (scaled for golden hour). */
    const float3 beta_R = float3(0.058f, 0.135f, 0.345f);
    const float3 beta_M = float3(0.068f, 0.062f, 0.054f) * turb;
    const float3 beta_O = float3(0.042f, 0.118f, 0.008f); /* carves out green-yellow -> violet/cobalt! */

    /* Sun transmittance through slanted golden-hour path + view-path extinction. */
    float3 tau_s = (beta_R * 0.92f + beta_M * 0.75f + beta_O * 1.15f) * air_s;
    float3 tau_v = (beta_R * 0.42f + beta_M * 0.38f + beta_O * 0.55f) * air_v;
    float3 trans_s = exp(-tau_s);
    float3 trans_v = exp(-tau_v);

    /* Single-scattering integral approximation. */
    float  ph_R = wsv5_phase_rayleigh(mu) * 4.0f * kWsv5Pi;
    float  ph_M = mix(wsv5_phase_hg(mu, 0.72f), wsv5_phase_hg(mu, 0.91f), 0.32f) * 4.0f * kWsv5Pi;

    float3 scat_R = beta_R * ph_R * (1.0f - trans_v) / max(beta_R + beta_M + beta_O, float3(1e-4f));
    float3 scat_M = beta_M * ph_M * (1.0f - exp(-beta_M * air_v * 1.35f)) / max(beta_M, float3(1e-4f));

    /* Deep cobalt-violet ozone zenith + crisp golden-hour stylized anchor. */
    float  low_sun = 1.0f - smoothstep(0.04f, 0.48f, sun_el);
    float3 sun_irr = float3(2.95f, 2.35f, 1.85f);
    float3 phys    = (scat_R * mix(float3(0.55f, 0.70f, 1.15f), trans_s * 1.45f, 0.62f)
                    + scat_M * trans_s * 0.24f) * sun_irr;

    /* Twilight-violet / cobalt zenith reinforcement & rosy Belt of Venus opposite the sun. */
    float2 d_xz = float2(d.x, d.z);
    float2 s_xz = float2(s.x, s.z);
    float  az   = clamp(dot(d_xz * rsqrt(max(dot(d_xz, d_xz), 1e-6f)),
                            s_xz * rsqrt(max(dot(s_xz, s_xz), 1e-6f))) * 0.5f + 0.5f, 0.0f, 1.0f);

    float3 zenith_col = mix(float3(0.045f, 0.14f, 0.44f), float3(0.042f, 0.072f, 0.31f), low_sun);
    float3 mid_cool   = float3(0.16f, 0.18f, 0.44f);
    float3 mid_warm   = float3(0.56f, 0.25f, 0.36f);
    float3 hor_cool   = float3(0.48f, 0.33f, 0.46f);
    float3 hor_warm   = float3(1.48f, 0.60f, 0.20f);

    float3 mid = mix(mid_cool, mid_warm, pow(az, 1.55f));
    float3 hor = mix(hor_cool, hor_warm, pow(az, 1.30f));

    float  t1 = smoothstep(0.0f, 0.27f, pow(y, 0.68f));
    float  t2 = smoothstep(0.16f, 0.80f, pow(y, 0.76f));
    float3 art = mix(mix(hor, mid, t1), zenith_col, t2);

    /* Blend physical Rayleigh/Mie/ozone with art-directed golden-hour palette. */
    float3 col = mix(art, phys, 0.42f);

    /* Subtle ozone twilight-violet band in the upper-mid sky & anti-solar Belt of Venus. */
    float  venus_band = exp(-pow((y - 0.085f) * 11.5f, 2.0f)) * pow(1.0f - az, 1.4f) * low_sun;
    col += float3(0.28f, 0.11f, 0.22f) * venus_band;
    float  earth_shad = (1.0f - smoothstep(0.0f, 0.065f, y)) * pow(1.0f - az, 1.6f) * low_sun;
    col  = mix(col, float3(0.18f, 0.18f, 0.34f), earth_shad * 0.42f);

    /* Ozone violet tint near zenith during low sun. */
    float  zen_mask = smoothstep(0.32f, 0.90f, y) * low_sun;
    col = mix(col, col * float3(1.08f, 0.82f, 1.22f), zen_mask * 0.45f);

    /* Warm broad Mie halo + luminous inner aureole around the sun. */
    float  hor_boost = mix(0.65f, 1.22f, exp(-y * 4.5f));
    col += float3(1.18f, 0.50f, 0.15f) * pow(sun_amt, 5.5f)  * (0.44f * hor_boost * turb);
    col += float3(1.95f, 1.04f, 0.36f) * pow(sun_amt, 32.0f) * (0.62f * turb);

    /* Below-horizon warm sunlit meadow/earth bounce (for reflections & IBL). */
    if (d.y < 0.0f) {
        float3 gnd = mix(float3(0.14f, 0.11f, 0.08f), float3(0.30f, 0.19f, 0.10f), az * 0.65f);
        float  gt  = smoothstep(0.0f, 0.28f, -d.y);
        col = mix(col * 0.88f, gnd, gt);
    }
    return max(col, float3(0.0f));
}

/* 2-layer crisp twinkling stars near the cool twilight zenith. */
inline float3 sky_v5_stars(float3 rd, float3 sun_dir, float time) {
    if (rd.y <= 0.22f) {
        return float3(0.0f);
    }
    float sun_amt = max(dot(rd, sun_dir), 0.0f);
    float mask    = smoothstep(0.22f, 0.64f, rd.y)
                  * (1.0f - smoothstep(0.28f, 0.82f, sun_amt));
    if (mask <= 1e-3f) {
        return float3(0.0f);
    }

    float2 dome = rd.xz / (rd.y + 0.28f);
    float3 acc  = float3(0.0f);

    /* Layer 0: sparse brighter stars; Layer 1: finer faint starfield. */
    for (int layer = 0; layer < 2; ++layer) {
        float  freq   = (layer == 0) ? 145.0f : 245.0f;
        float  thresh = (layer == 0) ? 0.9942f : 0.9925f;
        float  bright = (layer == 0) ? 0.95f : 0.42f;
        float2 sp     = dome * freq + float2(float(layer) * 41.7f, float(layer) * 19.3f);
        float2 si     = floor(sp);
        float2 sf     = fract(sp) - 0.5f;
        float  sr     = wsv5_hash21(si);
        if (sr > thresh) {
            float2 jit = (wsv5_hash22(si + 11.3f) - 0.5f) * 0.52f;
            float  d   = length(sf - jit);
            float  mag = saturate((sr - thresh) / (1.0f - thresh));
            float  tw  = 0.68f + 0.32f * sin(time * (1.7f + mag * 2.1f) + sr * 190.0f)
                                       * cos(time * 0.85f + sr * 73.0f);
            float  rad = mix(0.14f, 0.23f, mag);
            float  pt  = smoothstep(rad, 0.015f, d);
            /* Subtle spectral tint: cool blue-white -> white -> pale warm gold. */
            float  ct  = fract(sr * 57.3f);
            float3 tint = (ct < 0.5f)
                ? mix(float3(0.68f, 0.82f, 1.25f), float3(1.0f, 0.98f, 1.0f), ct * 2.0f)
                : mix(float3(1.0f, 0.98f, 1.0f), float3(1.22f, 0.96f, 0.72f), (ct - 0.5f) * 2.0f);
            acc += tint * (pt * pt * (0.45f + 0.85f * mag) * tw * bright);
        }
    }
    return acc * mask;
}

/* Crisp limb-darkened sun disc + tight warm corona. */
inline float3 sky_v5_sun_disc(float3 rd, float3 sun_dir) {
    float mu      = dot(rd, sun_dir);
    float sun_amt = max(mu, 0.0f);
    float corona1 = pow(sun_amt, 180.0f) * 1.65f;
    float corona2 = pow(sun_amt, 620.0f) * 3.10f;
    float disc_t  = smoothstep(0.99930f, 0.99972f, mu);
    /* Subtle solar limb darkening (warmer orange rim, blazing cream-gold core). */
    float core    = smoothstep(0.99935f, 0.99992f, mu);
    float3 disc_c = mix(float3(14.0f, 7.2f, 2.4f), float3(22.0f, 16.5f, 8.8f), core);
    float  hor_ok = smoothstep(-0.025f, 0.02f, rd.y);
    return (float3(1.0f, 0.72f, 0.36f) * corona1
          + float3(1.0f, 0.84f, 0.54f) * corona2
          + disc_c * disc_t) * hor_ok;
}

inline float wsv5_cumulus_density(float2 uv, float coverage, bool high_detail) {
    float2 warp = float2(wsv5_vnoise(uv * 0.55f + float2(3.1f, 7.4f)),
                         wsv5_vnoise(uv * 0.55f + float2(11.7f, 2.3f))) - 0.5f;
    float2 p = uv + warp * 0.42f;

    /* Broad cumulus-stratus banks + rounded billow puffs. */
    float macro  = wsv5_fbm3(p * float2(0.72f, 1.08f));
    float billow = wsv5_billow3(p * 1.48f + float2(5.2f, -3.8f));
    float base   = macro * 0.62f + billow * 0.46f;

    if (high_detail) {
        float erode = wsv5_vnoise(p * 4.8f + warp * 1.3f) * 0.65f
                    + wsv5_vnoise(p * 9.7f - float2(4.1f, 6.2f)) * 0.35f;
        base -= (1.0f - erode) * 0.16f;
    }

    float thresh = mix(0.68f, 0.36f, saturate(coverage));
    return smoothstep(thresh, thresh + 0.28f, base);
}

/*
 * 2-layer sculpted volumetric-feeling procedural clouds:
 *   - High wispy cirrus
 *   - Billowy cumulus-stratus with 3-tap self-shadowing (or 1-tap when fast=true),
 *     Beer-Powder lighting, silver-lining forward scattering, warm peach-gold
 *     undersides, and cool lavender-blue self-shadowed bellies.
 */
inline SkyV5CloudResult sky_v5_clouds(
    float3 rd,
    float3 sun_dir,
    float3 sky_bg,
    float  time,
    float  coverage = 0.50f,
    bool   fast     = false
) {
    SkyV5CloudResult out = { sky_bg, 0.0f, 1.0f };
    if (rd.y <= 0.015f) {
        return out;
    }

    float  mu      = clamp(dot(rd, sun_dir), -1.0f, 1.0f);
    float  sun_amt = max(mu, 0.0f);
    float2 s_xz    = float2(sun_dir.x, sun_dir.z);
    float  s_len   = length(s_xz);
    float2 sun_2d  = (s_len > 1e-4f) ? (s_xz / s_len) : float2(1.0f, 0.0f);

    /* ---- Layer 1: High wispy cirrus ---- */
    float3 cir_col = float3(0.0f);
    float  cir_a   = 0.0f;
    if (!fast && rd.y > 0.035f) {
        float2 huv  = rd.xz / (rd.y + 0.22f) * 0.92f + float2(time * 0.0042f, time * 0.0018f);
        float  hw   = wsv5_fbm3(huv * 0.85f);
        float2 str  = float2(huv.x * 0.55f + hw * 0.85f, huv.y * 2.65f - hw * 0.35f);
        float  cf   = wsv5_fbm4(str);
        float  wisp = smoothstep(0.50f, 0.82f, cf) * smoothstep(0.32f, 0.68f, hw + 0.12f);
        float  hfade = smoothstep(0.035f, 0.18f, rd.y) * (1.0f - smoothstep(0.82f, 0.99f, rd.y) * 0.25f);
        cir_a   = wisp * hfade * 0.42f;
        cir_col = mix(float3(0.86f, 0.52f, 0.56f), float3(2.25f, 1.28f, 0.62f), pow(sun_amt, 1.8f));
        cir_col += float3(1.1f, 0.72f, 0.38f) * pow(sun_amt, 12.0f) * 0.45f;
    }

    /* ---- Layer 2: Billowy cumulus-stratus ---- */
    float2 cuv = rd.xz / (rd.y + 0.165f) * 1.05f + float2(time * 0.0085f, -time * 0.0032f);
    float  d0  = wsv5_cumulus_density(cuv, coverage, !fast);

    float  cum_a   = 0.0f;
    float3 cum_col = float3(0.0f);
    float  sun_tr  = 1.0f - cir_a * 0.35f;

    if (d0 > 0.002f) {
        /* Directional self-shadow march toward the sun in the cloud layer. */
        float opt_d;
        if (fast) {
            float d1 = wsv5_cumulus_density(cuv + sun_2d * 0.16f, coverage, false);
            opt_d = d1 * 1.15f + d0 * 0.35f;
        } else {
            float d1 = wsv5_cumulus_density(cuv + sun_2d * 0.09f, coverage, false);
            float d2 = wsv5_cumulus_density(cuv + sun_2d * 0.24f, coverage, false);
            float d3 = wsv5_cumulus_density(cuv + sun_2d * 0.48f, coverage, false);
            opt_d = d0 * 0.25f + d1 * 0.65f + d2 * 0.55f + d3 * 0.40f;
        }

        /* Beer-Powder multiple-scattering approximation (Schneider 2015). */
        float beer   = exp(-opt_d * 1.85f);
        float powder = 1.0f - exp(-max(d0 * 2.4f + 0.12f, 0.0f));
        float lit    = saturate(beer * mix(1.0f, powder * 1.65f, 0.45f));

        /* Dual-lobe HG forward scattering for crisp backlit silver lining. */
        float hg_fwd  = wsv5_phase_hg(mu, 0.78f);
        float hg_back = wsv5_phase_hg(mu, -0.25f);
        float phase   = mix(hg_back, hg_fwd, 0.72f) * 4.0f * kWsv5Pi;
        float silver  = pow(sun_amt, 8.0f) * (1.0f - d0 * 0.68f) * (0.45f + 0.75f * beer)
                      + saturate(phase * 0.12f) * (1.0f - d0 * 0.55f) * beer;

        /* Palette: cool lavender-blue shadowed bellies -> warm peach-gold undersides -> blazing rim. */
        float3 belly_cool  = float3(0.18f, 0.17f, 0.36f);
        float3 belly_warm  = float3(0.42f, 0.24f, 0.34f);
        float3 shadow_col  = mix(belly_cool, belly_warm, pow(sun_amt, 1.6f) * 0.55f + (1.0f - d0) * 0.22f);

        float3 peach_lit   = float3(1.32f, 0.62f, 0.36f);
        float3 gold_lit    = float3(2.35f, 1.32f, 0.54f);
        float3 lit_col     = mix(peach_lit, gold_lit, pow(sun_amt, 1.9f));

        /* Subtle warm sunset under-lighting on cloud bases facing the horizon. */
        float  under_glow  = (1.0f - smoothstep(0.05f, 0.55f, rd.y)) * (0.30f + 0.70f * sun_amt);
        cum_col  = mix(shadow_col, lit_col, saturate(lit * 1.18f));
        cum_col += float3(0.65f, 0.28f, 0.14f) * under_glow * (1.0f - d0 * 0.45f) * 0.42f;
        cum_col += float3(2.40f, 1.52f, 0.68f) * silver * 0.78f;

        /* Soft vertical thickness & horizon aerial-perspective melt. */
        float h_fade   = smoothstep(0.018f, 0.155f, rd.y);
        float z_fade   = 1.0f - smoothstep(0.80f, 0.99f, rd.y) * 0.22f;
        float dist_fog = 1.0f - smoothstep(0.03f, 0.26f, rd.y);
        cum_col = mix(cum_col, sky_bg, dist_fog * 0.52f);

        cum_a   = saturate(pow(d0, 0.82f) * 0.90f) * h_fade * z_fade;
        sun_tr *= saturate(1.0f - cum_a * 0.92f);
    }

    /* Composite cumulus in front of cirrus. */
    float  tot_a = cum_a + cir_a * (1.0f - cum_a);
    float3 tot_c = (tot_a > 1e-5f)
        ? (cum_col * cum_a + cir_col * cir_a * (1.0f - cum_a)) / tot_a
        : sky_bg;

    out.color             = tot_c;
    out.alpha             = saturate(tot_a);
    out.sun_transmittance = saturate(sun_tr);
    return out;
}

/* Full AAA golden-hour sky evaluation. */
inline float3 sky_v5_eval(
    float3 rd,
    float3 sun_dir,
    float  time,
    bool   with_disc      = true,
    float  cloud_coverage = 0.50f,
    float  turbidity      = 1.0f
) {
    float3 d   = wsv5_safe_norm(rd, float3(0.0f, 1.0f, 0.0f));
    float3 s   = wsv5_safe_norm(sun_dir, float3(0.0f, 0.25f, 0.968f));
    float3 bg  = sky_v5_eval_base(d, s, turbidity);
    float3 col = bg + sky_v5_stars(d, s, time);

    SkyV5CloudResult cl = sky_v5_clouds(d, s, bg, time, cloud_coverage, false);
    if (with_disc) {
        col += sky_v5_sun_disc(d, s) * cl.sun_transmittance;
    }
    return mix(col, cl.color, cl.alpha);
}

/* Lighter sky evaluation for water reflections (atmosphere + fast clouds, no stars/disc). */
inline float3 sky_v5_eval_fast(
    float3 rd,
    float3 sun_dir,
    float  time,
    float  cloud_coverage = 0.50f
) {
    float3 d  = wsv5_safe_norm(rd, float3(0.0f, 1.0f, 0.0f));
    float3 s  = wsv5_safe_norm(sun_dir, float3(0.0f, 0.25f, 0.968f));
    float3 bg = sky_v5_eval_base(d, s, 1.0f);
    SkyV5CloudResult cl = sky_v5_clouds(d, s, bg, time, cloud_coverage, true);
    return mix(bg, cl.color, cl.alpha);
}

/* Height-attenuated golden-hour aerial perspective (preserves God Mode clarity at y=60..220 m). */
inline float3 sky_v5_aerial_fog(float3 col, float3 wp, float3 cam_pos, float3 sun_dir) {
    float3 to_p = wp - cam_pos;
    float  dist = length(to_p);
    float3 rd   = to_p / max(dist, 1e-4f);

    float alt_t    = smoothstep(22.0f, 125.0f, cam_pos.y);
    float down     = saturate(-rd.y);
    float h_dist   = length(to_p.xz);
    float eff_dist = mix(dist, h_dist * 0.85f + dist * 0.15f, alt_t * down);
    float d_scale  = mix(1.0f, 0.24f, alt_t * (0.45f + 0.55f * down));
    float h_scale  = mix(1.0f, 0.36f, alt_t);
    float fog_cap  = mix(0.85f, 0.34f, alt_t * down);

    float d_fog    = (1.0f - exp(-pow(max(eff_dist - 20.0f, 0.0f) * 0.0037f, 1.35f))) * d_scale;
    float h_factor = exp(-max(wp.y - 0.5f, 0.0f) * 0.062f);
    float h_fog    = (1.0f - exp(-max(eff_dist - 24.0f, 0.0f) * 0.0040f)) * h_factor * 0.34f * h_scale;
    float fog      = clamp(d_fog * 0.80f + h_fog, 0.0f, fog_cap);

    float3 fog_rd  = wsv5_safe_norm(float3(rd.x, clamp(rd.y * 0.35f, 0.02f, 0.18f), rd.z));
    float3 fog_col = sky_v5_eval_base(fog_rd, sun_dir, 1.0f) * 0.78f;
    float  sun_amt = max(dot(rd, sun_dir), 0.0f);
    fog_col = mix(fog_col, float3(0.30f, 0.28f, 0.48f),
                  (1.0f - sun_amt) * 0.34f * smoothstep(55.0f, 175.0f, eff_dist));
    return mix(col, fog_col, fog);
}

/* ============================================================================
 * 3. AAA Pond Water: Gerstner/FBM Waves, Voronoi Caustics, Beer-Lambert, Foam
 * ============================================================================ */

struct WaterV5Wave {
    float  height;   /* vertical offset (m) */
    float3 normal;   /* unit world-space normal */
    float2 disp_xz;  /* horizontal Gerstner displacement (m) */
    float  crest;    /* [0, 1] wave-peak sharpness for subtle crest glint/foam */
};

struct WaterV5Result {
    float3 color;     /* linear HDR shaded water color (pre-fog) */
    float  alpha;     /* surface composite alpha [0, 1] */
    float3 normal;    /* final perturbed unit world-space normal */
    float3 refl_dir;  /* clamped reflection direction (for orrery/extra refl) */
    float  fresnel;   /* Schlick Fresnel factor [0, 1] */
    float  foam;      /* organic shoreline foam mask [0, 1] */
};

inline void wsv5_gerstner_accum(
    float2         xz,
    float          t,
    float2         dir,
    float          wavelength,
    float          amp,
    float          steep,
    float          speed_mul,
    thread float  &h,
    thread float2 &disp,
    thread float2 &grad,
    thread float  &crest
) {
    float k     = (2.0f * kWsv5Pi) / wavelength;
    float omega = sqrt(9.81f * k) * speed_mul;
    float ph    = k * dot(dir, xz) - omega * t;
    float s     = sin(ph);
    float c     = cos(ph);
    float q     = steep / max(k * amp * 4.0f, 1e-4f);
    float qa    = min(q * amp, 0.35f / k);

    h     += amp * s;
    disp  += dir * (qa * c);
    grad  += dir * (k * amp * c);
    crest += saturate(s * 0.5f + 0.5f) * (k * amp);
}

/* Optional vertex-shader displacement (smoothly damped to 0 at shoreline). */
inline float3 water_v5_gerstner_disp(float2 xz, float time, float depth) {
    float  damp  = smoothstep(0.0f, 0.55f, max(depth, 0.0f));
    float  h     = 0.0f;
    float2 disp  = float2(0.0f);
    float2 grad  = float2(0.0f);
    float  crest = 0.0f;

    wsv5_gerstner_accum(xz, time, float2( 0.86f,  0.51f), 4.6f, 0.018f, 0.38f, 0.55f, h, disp, grad, crest);
    wsv5_gerstner_accum(xz, time, float2(-0.42f,  0.91f), 2.9f, 0.011f, 0.34f, 0.60f, h, disp, grad, crest);
    wsv5_gerstner_accum(xz, time, float2( 0.64f, -0.77f), 1.8f, 0.006f, 0.28f, 0.65f, h, disp, grad, crest);
    wsv5_gerstner_accum(xz, time, float2(-0.93f, -0.36f), 1.15f, 0.0035f, 0.22f, 0.70f, h, disp, grad, crest);
    return float3(disp.x, h, disp.y) * damp;
}

inline float wsv5_capillary_fbm(float2 p, float t) {
    float s = 0.0f;
    s += 0.44f * wsv5_vnoise(p * 1.15f + float2( t * 0.46f, -t * 0.34f));
    s += 0.28f * wsv5_vnoise(p * 2.45f + float2(-t * 0.62f,  t * 0.51f));
    s += 0.17f * wsv5_vnoise(p * 5.10f + float2( t * 0.88f,  t * 0.69f));
    s += 0.11f * wsv5_vnoise(p * 10.4f + float2(-t * 1.15f, -t * 0.92f));
    return s;
}

/* 4-octave animated Gerstner swell + 4-octave FBM capillary ripples. */
inline WaterV5Wave water_v5_eval_waves(
    float2 xz,
    float  time,
    float  depth,
    float  cam_dist = 0.0f
) {
    float d     = max(depth, 0.0f);
    float shore = mix(0.32f, 1.0f, smoothstep(0.0f, 0.65f, d));
    float far_f = 1.0f - smoothstep(28.0f, 150.0f, cam_dist) * 0.68f;

    float  h     = 0.0f;
    float2 disp  = float2(0.0f);
    float2 grad  = float2(0.0f);
    float  crest = 0.0f;

    wsv5_gerstner_accum(xz, time, float2( 0.86f,  0.51f), 4.60f, 0.019f, 0.40f, 0.55f, h, disp, grad, crest);
    wsv5_gerstner_accum(xz, time, float2(-0.42f,  0.91f), 2.90f, 0.012f, 0.35f, 0.60f, h, disp, grad, crest);
    wsv5_gerstner_accum(xz, time, float2( 0.64f, -0.77f), 1.80f, 0.007f, 0.30f, 0.65f, h, disp, grad, crest);
    wsv5_gerstner_accum(xz, time, float2(-0.93f, -0.36f), 1.15f, 0.004f, 0.24f, 0.70f, h, disp, grad, crest);

    /* 4-octave animated FBM capillary micro-ripples (faded with distance to prevent aliasing). */
    const float eps = 0.085f;
    float c0 = wsv5_capillary_fbm(xz, time);
    float cx = wsv5_capillary_fbm(xz + float2(eps, 0.0f), time) - c0;
    float cz = wsv5_capillary_fbm(xz + float2(0.0f, eps), time) - c0;
    float cap_amp = mix(0.018f, 0.044f, smoothstep(0.0f, 0.75f, d)) * far_f;
    float2 cap_g  = float2(cx, cz) * (cap_amp / eps);

    float2 tot_g = grad * shore * mix(0.55f, 1.0f, far_f) + cap_g;

    WaterV5Wave w;
    w.height  = h * shore + (c0 - 0.5f) * cap_amp * 0.5f;
    w.disp_xz = disp * shore;
    w.normal  = wsv5_safe_norm(float3(-tot_g.x, 1.0f, -tot_g.y), float3(0.0f, 1.0f, 0.0f));
    w.crest   = saturate((crest * 6.5f - 0.28f) * shore);
    return w;
}

/* Fold bow's 256x256 damped ripple_tex gradient into the wave normal. */
inline float3 water_v5_apply_ripple_grad(float3 n, float2 ripple_grad) {
    float2 rg = clamp(ripple_grad, float2(-0.75f), float2(0.75f));
    return wsv5_safe_norm(float3(n.x - rg.x, n.y, n.z - rg.y), float3(0.0f, 1.0f, 0.0f));
}

/* Single-layer animated Voronoi cellular caustic (bright lacy F2-F1 ridges). */
inline float water_v5_voronoi_caustic(float2 uv, float time) {
    float2 i = floor(uv);
    float2 f = fract(uv);
    float  f1 = 8.0f;
    float  f2 = 8.0f;

    for (int y = -1; y <= 1; ++y) {
        for (int x = -1; x <= 1; ++x) {
            float2 nb  = float2(float(x), float(y));
            float2 rnd = wsv5_hash22(i + nb);
            float2 pt  = 0.5f + 0.42f * sin(time * 1.15f + 6.2831853f * rnd);
            float2 df  = nb + pt - f;
            float  d2  = dot(df, df);
            if (d2 < f1) {
                f2 = f1;
                f1 = d2;
            } else if (d2 < f2) {
                f2 = d2;
            }
        }
    }
    float edge = sqrt(max(f2, 0.0f)) - sqrt(max(f1, 0.0f));
    return pow(saturate(1.0f - edge * 2.15f), 3.4f);
}

inline float wsv5_caustic_dual(float2 p, float time) {
    float2 p0 = p * 1.25f + float2(time * 0.14f, -time * 0.10f);
    /* Second layer rotated ~41 deg, slightly finer, counter-drifting. */
    float2 p1 = float2(0.7547f * p.x - 0.6561f * p.y,
                       0.6561f * p.x + 0.7547f * p.y) * 1.68f
              + float2(-time * 0.12f, time * 0.16f);
    float c0 = water_v5_voronoi_caustic(p0, time);
    float c1 = water_v5_voronoi_caustic(p1, time * 1.18f + 3.7f);
    /* Constructive interference gives crisp dancing caustic knots. */
    return saturate(c0 * 0.62f + c1 * 0.55f + c0 * c1 * 1.35f);
}

/*
 * Dual-layer animated Voronoi underwater caustics projected onto the submerged
 * pond bed along the refracted sun ray, with subtle RGB chromatic dispersion.
 */
inline float3 water_v5_caustics(
    float2 bed_xz,
    float  depth,
    float3 sun_dir,
    float  time,
    float3 water_n = float3(0.0f, 1.0f, 0.0f)
) {
    float d = max(depth, 0.0f);
    if (d <= 0.01f) {
        return float3(0.0f);
    }
    float3 s      = wsv5_safe_norm(sun_dir, float3(0.0f, 0.4f, 0.916f));
    float3 refr   = refract(-s, float3(0.0f, 1.0f, 0.0f), 1.0f / 1.333f);
    float2 proj   = bed_xz - (refr.xz / max(-refr.y, 0.35f)) * min(d, 2.2f) * 0.65f;
    proj += water_n.xz * min(d, 1.2f) * 0.32f;

    /* Subtle chromatic split scaling with water depth. */
    float2 disp_dir = float2(0.022f, 0.014f) * clamp(d * 0.85f, 0.15f, 1.25f);
    float  cr = wsv5_caustic_dual(proj + disp_dir, time);
    float  cg = wsv5_caustic_dual(proj,            time);
    float  cb = wsv5_caustic_dual(proj - disp_dir, time);

    float  fade_in  = smoothstep(0.015f, 0.16f, d);
    float  fade_out = exp(-d * 0.95f);
    return float3(cr, cg, cb) * (fade_in * fade_out);
}

/* Beer-Lambert transmittance: golden-teal shallows -> deep emerald-indigo center. */
inline float3 water_v5_absorption(float optical_depth) {
    const float3 sigma = float3(1.25f, 0.42f, 0.32f);
    return exp(-sigma * max(optical_depth, 0.0f));
}

/* Volumetric-feeling water body in-scattering. */
inline float3 water_v5_inscatter(float depth, float3 V, float3 sun_dir, float3 sun_col) {
    float  d       = max(depth, 0.0f);
    float3 shallow = float3(0.065f, 0.19f, 0.15f); /* crisp clear alpine-teal */
    float3 mid     = float3(0.020f, 0.095f, 0.11f); /* rich dark emerald-teal */
    float3 deep    = float3(0.010f, 0.036f, 0.068f); /* deep emerald-indigo */

    float3 body = mix(shallow, mid, smoothstep(0.08f, 0.72f, d));
    body        = mix(body, deep, smoothstep(0.65f, 1.95f, d));

    /* Subtle forward-scattered sunlit turquoise glow when looking toward the sun. */
    float fwd = pow(saturate(dot(V, -sun_dir)), 4.0f);
    float s_k = smoothstep(0.05f, 0.55f, d) * exp(-d * 0.55f);
    body += float3(0.08f, 0.24f, 0.19f) * sun_col * (fwd * s_k * 0.16f);
    return body;
}

/* Refracted submerged pond-bed XZ (clamped softly near shore). */
inline float2 water_v5_refract_bed_xz(float2 xz, float3 V, float3 N, float depth) {
    float  d     = clamp(depth, 0.0f, 1.8f);
    float2 shift = (N.xz * 0.42f - V.xz * 0.08f) * d;
    return xz + clamp(shift, float2(-0.55f), float2(0.55f));
}

/*
 * Organic FBM + Voronoi-broken animated shoreline foam (NOT a flat smooth white oval!).
 * Combines irregular lacy bubble breakup, dual lapping wave-wash rings, and a
 * broken contact meniscus right at the water's edge.
 */
inline float water_v5_shore_foam(float2 xz, float depth, float time, float wave_crest = 0.0f) {
    float d = max(depth, 0.0f);
    if (d > 0.85f && wave_crest <= 0.45f) {
        return 0.0f;
    }

    float2 warp = float2(wsv5_vnoise(xz * 0.95f + float2(time * 0.16f, -time * 0.12f)),
                         wsv5_vnoise(xz * 0.95f + float2(-time * 0.11f, time * 0.19f))) - 0.5f;
    float2 fp   = xz + warp * 0.58f;

    float n_macro = wsv5_fbm3(fp * 1.45f + float2(time * 0.18f, -time * 0.14f));
    float n_fine  = wsv5_vnoise(fp * 6.20f - float2(time * 0.35f, time * 0.27f));
    float n_lace  = water_v5_voronoi_caustic(fp * 2.85f, time * 0.45f);

    /* Irregularly warped effective depth breaks up any oval contour. */
    float d_warp = d + (n_macro - 0.48f) * 0.22f + (n_fine - 0.5f) * 0.06f;

    /* 1) Thin broken contact meniscus hugging the shoreline pebbles. */
    float contact = (1.0f - smoothstep(0.01f, 0.095f, max(d_warp, 0.0f)))
                  * smoothstep(0.0f, 0.018f, d)
                  * smoothstep(0.28f, 0.62f, n_macro * 0.65f + n_fine * 0.55f);

    /* 2) Dual animated lapping foam ribbons drifting gently toward shore. */
    float band_env = (1.0f - smoothstep(0.08f, 0.58f, d)) * smoothstep(0.01f, 0.06f, d);
    float ring0    = sin(d_warp * 24.0f + time * 1.85f) * 0.5f + 0.5f;
    float ring1    = sin(d_warp * 15.5f + time * 1.25f + 2.1f) * 0.5f + 0.5f;
    float rings    = max(smoothstep(0.58f, 0.92f, ring0), smoothstep(0.68f, 0.96f, ring1) * 0.7f);
    float breakup  = smoothstep(0.36f, 0.70f, n_macro * 0.55f + n_fine * 0.30f + n_lace * 0.55f);
    float lap_foam = rings * breakup * band_env;

    /* 3) Delicate lacy trailing bubbles just inside the shoreline. */
    float lace_env = (1.0f - smoothstep(0.04f, 0.34f, d)) * smoothstep(0.015f, 0.05f, d);
    float lace     = smoothstep(0.35f, 0.78f, n_lace) * smoothstep(0.38f, 0.68f, n_macro) * lace_env * 0.65f;

    /* 4) Very subtle speckles on sharper ripple crests. */
    float crest_f  = smoothstep(0.52f, 0.92f, wave_crest) * smoothstep(0.58f, 0.85f, n_fine) * 0.25f;

    return saturate(max(max(contact * 0.92f, lap_foam * 0.82f), lace) + crest_f);
}

/* Schlick Fresnel for water (IOR 1.333 -> F0 = 0.02; 0.028 default for crisp golden-hour sheen). */
inline float water_v5_fresnel(float NdotV, float f0 = 0.028f) {
    float x  = saturate(1.0f - NdotV);
    float x2 = x * x;
    return clamp(f0 + (1.0f - f0) * (x2 * x2 * x), f0, 0.98f);
}

inline float wsv5_d_ggx(float NdotH, float rough) {
    float a  = max(rough * rough, 1e-3f);
    float a2 = a * a;
    float f  = (NdotH * a2 - NdotH) * NdotH + 1.0f;
    return (a2 * kWsv5InvPi) / max(f * f, 1e-7f);
}

/* Crisp glittering dual-lobe GGX sun sparkles on animated ripples. */
inline float3 water_v5_sun_glitter(
    float3 N,
    float3 V,
    float3 L,
    float2 xz,
    float  time,
    float  cam_dist,
    float3 sun_col
) {
    float  NdotL = max(dot(N, L), 0.0f);
    if (NdotL <= 0.0f) {
        return float3(0.0f);
    }
    float  NdotV = max(dot(N, V), 1e-3f);
    float3 H     = wsv5_safe_norm(V + L, N);
    float  NdotH = saturate(dot(N, H));
    float  LdotH = saturate(dot(L, H));

    /* Widen tight sparkle lobe slightly with distance to avoid sub-pixel flicker. */
    float r_tight = mix(0.048f, 0.115f, smoothstep(12.0f, 110.0f, cam_dist));
    float r_broad = 0.21f;

    float d_tight = wsv5_d_ggx(NdotH, r_tight);
    float d_broad = wsv5_d_ggx(NdotH, r_broad);
    float F       = water_v5_fresnel(LdotH, 0.025f);
    float vis     = 0.25f / max(NdotV * 0.65f + NdotL * 0.35f + 0.08f, 0.08f);

    /* Animated high-frequency micro-facet twinkle inside the tight GGX cone. */
    float sp0 = wsv5_vnoise(xz * 9.5f  + float2( time * 2.1f, -time * 1.6f));
    float sp1 = wsv5_vnoise(xz * 15.3f + float2(-time * 1.8f,  time * 2.4f));
    float tw  = mix(0.65f, 1.95f, smoothstep(0.45f, 0.86f, sp0 * sp1 * 1.55f));
    tw = mix(tw, 1.0f, smoothstep(24.0f, 90.0f, cam_dist));

    float spec = (min(d_tight, 42.0f) * tw * 0.55f + d_broad * 0.22f) * F * vis * NdotL;
    return sun_col * float3(1.05f, 0.86f, 0.56f) * min(spec * 3.2f, 18.0f);
}

/*
 * Complete AAA pond water shading with caller-supplied submerged bed albedo/AO.
 * Blends baked skyIbl (mip 0..1) with live animated sky_v5_eval_fast clouds.
 */
inline WaterV5Result water_v5_shade(
    float3             wp,
    float3             cam_pos,
    float3             sun_dir,
    float3             sun_color,
    float              depth,
    float              time,
    float              shadow,
    float2             ripple_grad,
    float3             bed_albedo,
    float              bed_ao,
    texturecube<float> sky_ibl,
    sampler            ibl_samp,
    float              cloud_coverage = 0.50f
) {
    float  d        = max(depth, 0.0f);
    float3 to_cam   = cam_pos - wp;
    float  cam_dist = length(to_cam);
    float3 V        = to_cam / max(cam_dist, 1e-4f);
    float3 L        = wsv5_safe_norm(sun_dir, float3(0.0f, 0.25f, 0.968f));
    float  sh       = saturate(shadow);

    WaterV5Wave wave = water_v5_eval_waves(wp.xz, time, d, cam_dist);
    float3 N = water_v5_apply_ripple_grad(wave.normal, ripple_grad);

    /* Optical path length through the water column (longer at grazing angles). */
    float  NdotV     = clamp(dot(N, V), 0.0f, 1.0f);
    float  opt_depth = d / mix(0.66f, 1.0f, NdotV);
    float3 trans     = water_v5_absorption(opt_depth);

    /* Submerged pebbled bed lit by sun + sky ambient + chromatic Voronoi caustics. */
    float2 bed_xz   = water_v5_refract_bed_xz(wp.xz, V, N, d);
    float3 caustics = (d < 2.6f && cam_dist < 130.0f)
        ? water_v5_caustics(bed_xz, d, L, time, N)
        : float3(0.0f);
    float3 wet_bed  = pow(max(bed_albedo, float3(1e-4f)), float3(1.16f)) * 1.15f;
    float3 bed_amb  = sky_ibl.sample(ibl_samp, float3(0.0f, 1.0f, 0.0f), level(5.0f)).rgb * 0.62f;
    float3 bed_lit  = wet_bed * (bed_amb * saturate(bed_ao)
                               + sun_color * (max(L.y, 0.16f) * 0.58f * sh)
                               + sun_color * caustics * (2.35f * mix(0.28f, 1.0f, sh)));

    float3 body     = water_v5_inscatter(d, V, L, sun_color);
    float3 under    = mix(body, bed_lit, trans);

    /* Reflection: baked skyIbl + crisp live animated golden-hour sky & clouds. */
    float3 R = reflect(-V, N);
    R.y = max(R.y, 0.015f);
    R   = wsv5_safe_norm(R, float3(0.0f, 1.0f, 0.0f));

    float  refl_mip  = mix(0.20f, 0.95f, smoothstep(10.0f, 95.0f, cam_dist));
    float3 ibl_refl  = sky_ibl.sample(ibl_samp, R, level(refl_mip)).rgb;
    float3 live_refl = sky_v5_eval_fast(R, L, time, cloud_coverage);
    float3 sky_refl  = mix(ibl_refl, live_refl, 0.72f);

    /* Analytic alpine valley-rim & shoreline silhouette reflection so grazing water
     * reflects dark surrounding ridges/pines instead of flat milky horizon haze,
     * while staying open through the sunlit northern V-notch. */
    float2 r_xz      = R.xz * rsqrt(max(dot(R.xz, R.xz), 1e-6f));
    float  notch_dot = r_xz.x * 0.24f + r_xz.y * (-0.97077f);
    float  notch_k   = 1.0f - smoothstep(0.82f, 0.985f, notch_dot) * 0.68f;
    float  ridge_n   = wsv5_vnoise(r_xz * 3.8f + float2(1.7f, -2.3f));
    float  rim_h     = (0.20f + 0.14f * ridge_n) * notch_k;
    float  rim_mask  = 1.0f - smoothstep(rim_h * 0.65f, rim_h, R.y);
    float3 rim_col   = mix(float3(0.045f, 0.052f, 0.072f), float3(0.14f, 0.11f, 0.12f),
                           smoothstep(0.0f, rim_h, R.y));
    sky_refl = mix(sky_refl, rim_col, rim_mask * 0.72f);

    float  fresnel = water_v5_fresnel(NdotV, 0.026f)
                   * mix(0.42f, 0.86f, smoothstep(0.04f, 0.95f, d));
    float3 glitter = water_v5_sun_glitter(N, V, L, wp.xz, time, cam_dist, sun_color) * sh;

    float3 col = mix(under, sky_refl, fresnel) + glitter;

    /* Organic FBM-broken shoreline foam tinted by warm golden-hour sunlight. */
    float  foam     = water_v5_shore_foam(wp.xz, d, time, wave.crest);
    float3 foam_col = mix(float3(0.56f, 0.54f, 0.62f),
                          float3(0.96f, 0.86f, 0.72f) + sun_color * 0.08f,
                          mix(0.35f, 1.0f, sh));
    col = mix(col, foam_col, foam * 0.78f);

    /* Smooth feather right at depth = 0 so the water edge blends invisibly into wet sand. */
    float edge_a = smoothstep(0.0f, 0.075f, d);
    float alpha  = clamp(edge_a * (0.72f + 0.26f * smoothstep(0.05f, 0.45f, d) + fresnel * 0.22f)
                         + foam * 0.55f, 0.0f, 0.98f);

    WaterV5Result res;
    res.color    = col;
    res.alpha    = alpha;
    res.normal   = N;
    res.refl_dir = R;
    res.fresnel  = fresnel;
    res.foam     = foam;
    return res;
}

/* Convenience overload that samples PBR_MAT_POND_SAND (layer 4) at the refracted bed XZ. */
inline WaterV5Result water_v5_shade_textured(
    float3                 wp,
    float3                 cam_pos,
    float3                 sun_dir,
    float3                 sun_color,
    float                  depth,
    float                  time,
    float                  shadow,
    float2                 ripple_grad,
    texture2d_array<float> pbr_albedo_ao,
    sampler                pbr_samp,
    texturecube<float>     sky_ibl,
    sampler                ibl_samp,
    float                  bed_uv_scale   = 0.42f,
    uint                   bed_layer      = kWsv5PondSandLayer,
    float                  cloud_coverage = 0.50f
) {
    float  d      = max(depth, 0.0f);
    float3 V      = wsv5_safe_norm(cam_pos - wp, float3(0.0f, 1.0f, 0.0f));
    float2 quick_n = float2(
        sin(wp.x * 1.9f + time * 1.3f) * 0.08f,
        cos(wp.z * 2.1f - time * 1.1f) * 0.08f
    ) - ripple_grad * 0.25f;
    float2 bed_xz = water_v5_refract_bed_xz(wp.xz, V, float3(quick_n.x, 1.0f, quick_n.y), d);
    float4 bed_aa = pbr_albedo_ao.sample(pbr_samp, bed_xz * bed_uv_scale, bed_layer);
    return water_v5_shade(wp, cam_pos, sun_dir, sun_color, d, time, shadow, ripple_grad,
                          bed_aa.rgb, bed_aa.a, sky_ibl, ibl_samp, cloud_coverage);
}

/* ============================================================================
 * 4. bow v6 (SUNSTRING) — BowMood Dynamic 5-State Sky, Eclipse, Aurora & Water
 *    (0 Golden Hour, 1 Amber Dusk, 2 Storm Twilight, 3 Blood Eclipse, 4 Dawn)
 *    Strictly preserves the exact bow v5 Golden Hour look when mood == 0!
 *    ZERO bright blue/cyan crystals or neon cyan aurora.
 * ============================================================================ */

inline bool wsv5_mood_valid(constant BowMood &m) {
    float3 sc = float3(m.sun_col_eclipse[0], m.sun_col_eclipse[1], m.sun_col_eclipse[2]);
    return (m.post_params[0] > 0.01f) || (dot(sc, sc) > 1e-6f);
}

/* Returns 0.0 at exact Golden Hour (or zero-init), smoothly ramping to 1.0 for moods 1..4. */
inline float wsv5_mood_non_golden_w(constant BowMood &m) {
    if (!wsv5_mood_valid(m)) return 0.0f;
    float3 d_sun = float3(m.sun_col_eclipse[0] - 3.25f,
                          m.sun_col_eclipse[1] - 1.98f,
                          m.sun_col_eclipse[2] - 0.92f);
    float3 d_zen = float3(m.sky_zenith_star[0] - 0.032f,
                          m.sky_zenith_star[1] - 0.095f,
                          m.sky_zenith_star[2] - 0.32f);
    float3 d_hor = float3(m.sky_hor_warm_oz[0] - 1.32f,
                          m.sky_hor_warm_oz[1] - 0.56f,
                          m.sky_hor_warm_oz[2] - 0.20f);
    float  d_fx  = max(m.sun_col_eclipse[3], 0.0f)
                 + max(m.sky_mid_cool_aur[3], 0.0f)
                 + max(m.weather_fx[0], 0.0f)
                 + max(m.weather_fx[1], 0.0f)
                 + max(m.ambient_motes[3], 0.0f);
    float  d_cov = abs(m.cloud_dark_lo[3] - 0.43f) * 2.2f;
    float  dist  = length(d_sun) * 0.55f + length(d_zen) * 4.0f + length(d_hor) * 1.15f + d_fx * 2.0f + d_cov;
    return smoothstep(0.015f, 0.50f, dist);
}

/* Map BowMood cloud_dark_lo.w (lower = denser overcast) to [0.12, 0.94] coverage (0.43 -> 0.50). */
inline float wsv5_mood_cloud_coverage(constant BowMood &m) {
    if (!wsv5_mood_valid(m)) return 0.50f;
    return clamp(0.50f + (0.43f - m.cloud_dark_lo[3]) * 1.45f, 0.12f, 0.94f);
}

/* BowMood-driven atmospheric sky dome (blends seamlessly from exact v5 Golden Hour). */
inline float3 sky_v6_eval_base(float3 rd, float3 sun_dir, constant BowMood &m) {
    float mw = wsv5_mood_non_golden_w(m);
    if (mw <= 0.001f) {
        return sky_v5_eval_base(rd, sun_dir, 1.0f);
    }

    float3 d       = wsv5_safe_norm(rd, float3(0.0f, 1.0f, 0.0f));
    float3 s       = wsv5_safe_norm(sun_dir, float3(0.0f, 0.25f, 0.968f));
    float  y       = max(d.y, 0.0f);
    float  mu      = clamp(dot(d, s), -1.0f, 1.0f);
    float  sun_amt = max(mu, 0.0f);

    float2 d_xz = float2(d.x, d.z);
    float2 s_xz = float2(s.x, s.z);
    float  az   = clamp(dot(d_xz * rsqrt(max(dot(d_xz, d_xz), 1e-6f)),
                            s_xz * rsqrt(max(dot(s_xz, s_xz), 1e-6f))) * 0.5f + 0.5f, 0.0f, 1.0f);

    float3 zenith_col = max(float3(m.sky_zenith_star[0],   m.sky_zenith_star[1],   m.sky_zenith_star[2]),   float3(0.0f));
    float3 mid_cool   = max(float3(m.sky_mid_cool_aur[0],  m.sky_mid_cool_aur[1],  m.sky_mid_cool_aur[2]),  float3(0.0f));
    float3 mid_warm   = max(float3(m.sky_mid_warm_miew[0], m.sky_mid_warm_miew[1], m.sky_mid_warm_miew[2]), float3(0.0f));
    float3 hor_cool   = max(float3(m.sky_hor_cool_miet[0], m.sky_hor_cool_miet[1], m.sky_hor_cool_miet[2]), float3(0.0f));
    float3 hor_warm   = max(float3(m.sky_hor_warm_oz[0],   m.sky_hor_warm_oz[1],   m.sky_hor_warm_oz[2]),   float3(0.0f));
    float3 cor_col    = max(float3(m.corona_col_gain[0],   m.corona_col_gain[1],   m.corona_col_gain[2]),   float3(0.0f));

    float mie_w     = clamp(m.sky_mid_warm_miew[3], 0.0f, 2.5f);
    float mie_t     = clamp(m.sky_hor_cool_miet[3], 0.25f, 0.96f);
    float ozone     = clamp(m.sky_hor_warm_oz[3],   0.0f, 2.0f);
    float eclipse   = saturate(m.sun_col_eclipse[3]);
    float dawn_w    = saturate(m.ambient_motes[3]);
    float lightning = saturate(m.weather_fx[1]);

    float3 mid = mix(mid_cool, mid_warm, pow(az, 1.55f));
    float3 hor = mix(hor_cool, hor_warm, pow(az, 1.28f));

    float  t1  = smoothstep(0.0f, 0.28f, pow(y, 0.66f));
    float  t2  = smoothstep(0.16f, 0.82f, pow(y, 0.74f));
    float3 col = mix(mix(hor, mid, t1), zenith_col, t2);

    /* Subtle Chappuis ozone tint in upper sky + anti-solar Belt of Venus (luminous rose in Dawn). */
    float low_sun  = 1.0f - smoothstep(0.04f, 0.52f, s.y);
    float zen_mask = smoothstep(0.30f, 0.90f, y) * low_sun * saturate(ozone * 0.55f);
    col = mix(col, col * float3(1.10f, 0.80f, 1.18f), zen_mask * (0.42f * (1.0f - 0.5f * dawn_w)));

    float  venus = exp(-pow((y - 0.09f) * 10.5f, 2.0f)) * pow(1.0f - az, 1.35f) * low_sun;
    float3 venus_col = mix(mid_warm * 0.42f, float3(0.52f, 0.28f, 0.30f), dawn_w);
    col += venus_col * venus * (1.0f - 0.55f * eclipse);

    /* Radiant Dawn: crisp luminous cerulean-morning lift high opposite the rose-gold sun. */
    if (dawn_w > 0.001f) {
        float3 dawn_zen = float3(0.08f, 0.20f, 0.46f);
        float3 dawn_rose = float3(0.95f, 0.56f, 0.46f);
        col = mix(col, dawn_zen, dawn_w * smoothstep(0.28f, 0.88f, y) * (0.38f * (1.0f - 0.45f * az)));
        col += dawn_rose * (dawn_w * exp(-pow((y - 0.14f) * 7.5f, 2.0f)) * (0.12f + 0.18f * az));
    }

    /* Blood Eclipse: smoldering magma-crimson horizon band & brooding obsidian-violet vault. */
    if (eclipse > 0.001f) {
        float h_band = exp(-y * 8.5f);
        col += float3(0.42f, 0.038f, 0.022f) * (h_band * eclipse * (0.35f + 0.65f * pow(az, 1.4f)));
    }

    /* Broad Mie scattering halo + tight luminous aureole around the sun. */
    float hor_boost = mix(0.62f, 1.24f, exp(-y * 4.5f));
    float p_broad   = mix(3.8f, 7.5f, mie_t);
    float p_tight   = mix(18.0f, 44.0f, mie_t);
    float3 halo_c   = mix(hor_warm, cor_col, 0.35f + 0.45f * eclipse);
    float  ecl_mie  = 1.0f - 0.72f * eclipse;
    col += halo_c * (pow(sun_amt, p_broad) * 0.36f * hor_boost * mie_w * ecl_mie);
    col += cor_col * (pow(sun_amt, p_tight) * 0.48f * mie_w * ecl_mie);

    /* Storm sheet-lightning flash (white-gold with faint crimson edge, zero cyan). */
    if (lightning > 0.001f) {
        float lf = lightning * (0.45f + 0.55f * smoothstep(0.0f, 0.45f, y));
        col += float3(1.15f, 0.88f, 0.62f) * (lf * 0.42f);
    }

    /* Below-horizon ground bounce for reflections. */
    if (d.y < 0.0f) {
        float3 gnd = max(float3(m.amb_gnd_ibl[0], m.amb_gnd_ibl[1], m.amb_gnd_ibl[2]), float3(0.01f));
        float  gt  = smoothstep(0.0f, 0.28f, -d.y);
        col = mix(col * 0.86f, gnd * (0.85f + 0.35f * az), gt);
    }

    col = max(col, float3(0.0f));
    if (mw < 0.999f) {
        return mix(sky_v5_eval_base(rd, sun_dir, 1.0f), col, mw);
    }
    return col;
}

/* Subtle, menacing crimson-gold & deep-violet aurora curtains (Blood/Astral Eclipse; NO cyan/green!). */
inline float3 sky_v6_aurora(float3 rd, float time, float aurora_w) {
    if (aurora_w <= 0.005f || rd.y <= 0.07f) {
        return float3(0.0f);
    }
    float y_env = smoothstep(0.07f, 0.26f, rd.y) * (1.0f - smoothstep(0.68f, 0.96f, rd.y) * 0.65f);
    float2 p = rd.xz / (rd.y + 0.26f);
    float3 acc = float3(0.0f);

    for (int i = 0; i < 2; ++i) {
        float fi = float(i);
        float2 q = p * (0.68f + 0.26f * fi) + float2(fi * 3.7f, -fi * 2.1f);
        float drift = time * (0.045f - 0.015f * fi);
        float warp = wsv5_vnoise(float2(q.x * 0.85f + drift, q.y * 0.55f - drift * 0.6f)) * 1.45f
                   + wsv5_vnoise(float2(q.x * 1.9f - drift * 1.3f, q.y * 1.1f)) * 0.45f;
        float ribbon_d = abs(q.y + 0.85f - fi * 0.95f + sin(q.x * 1.15f + warp) * 0.62f);
        float band = exp(-ribbon_d * ribbon_d * 5.2f);
        /* Vertical shimmering curtain rays */
        float rays = 0.52f + 0.48f * wsv5_vnoise(float2(q.x * 8.5f + warp * 2.2f + time * 0.18f, fi * 9.3f));
        float rays2 = 0.65f + 0.35f * sin(q.x * 19.0f + warp * 4.0f - time * 0.55f);
        float h_grad = saturate((rd.y - 0.10f) * 2.1f);
        /* Lower fringe: smoldering antique-gold -> mid: blood-crimson -> upper veil: deep bruised violet */
        float3 c_lo  = float3(1.45f, 0.52f, 0.12f);
        float3 c_mid = float3(0.95f, 0.07f, 0.09f);
        float3 c_hi  = float3(0.32f, 0.025f, 0.18f);
        float3 c = (h_grad < 0.35f)
            ? mix(c_lo, c_mid, h_grad * (1.0f / 0.35f))
            : mix(c_mid, c_hi, (h_grad - 0.35f) * (1.0f / 0.65f));
        acc += c * (band * rays * rays2 * (i == 0 ? 0.42f : 0.28f));
    }
    return acc * (y_env * saturate(aurora_w));
}

/* Mood-scaled 2-layer twinkling stars (reaches lower & surrounds the sun during Blood Eclipse). */
inline float3 sky_v6_stars(float3 rd, float3 sun_dir, float time, float star_intensity, float eclipse) {
    if (star_intensity <= 0.01f) return float3(0.0f);
    float night_k = saturate(max((star_intensity - 0.55f) * 0.55f, eclipse));
    float y_lo = mix(0.22f, 0.055f, night_k);
    if (rd.y <= y_lo) return float3(0.0f);

    float sun_amt = max(dot(rd, sun_dir), 0.0f);
    float sun_mask = mix(1.0f - smoothstep(0.28f, 0.82f, sun_amt),
                         1.0f - smoothstep(0.965f, 0.996f, sun_amt),
                         saturate(eclipse * 0.95f));
    float mask = smoothstep(y_lo, mix(0.64f, 0.34f, night_k), rd.y) * sun_mask;
    if (mask <= 1e-3f) return float3(0.0f);

    float2 dome = rd.xz / (rd.y + 0.28f);
    float3 acc  = float3(0.0f);
    for (int layer = 0; layer < 2; ++layer) {
        float  freq   = (layer == 0) ? 145.0f : 245.0f;
        float  thresh = mix((layer == 0) ? 0.9942f : 0.9925f,
                            (layer == 0) ? 0.9910f : 0.9885f, night_k);
        float  bright = (layer == 0) ? 0.95f : 0.44f;
        float2 sp     = dome * freq + float2(float(layer) * 41.7f, float(layer) * 19.3f);
        float2 si     = floor(sp);
        float2 sf     = fract(sp) - 0.5f;
        float  sr     = wsv5_hash21(si);
        if (sr > thresh) {
            float2 jit = (wsv5_hash22(si + 11.3f) - 0.5f) * 0.52f;
            float  d   = length(sf - jit);
            float  mag = saturate((sr - thresh) / (1.0f - thresh));
            float  tw  = 0.68f + 0.32f * sin(time * (1.7f + mag * 2.1f) + sr * 190.0f)
                                       * cos(time * 0.85f + sr * 73.0f);
            float  rad = mix(0.14f, 0.24f, mag);
            float  pt  = smoothstep(rad, 0.015f, d);
            /* Ivory-silver -> warm white -> pale sunlight-gold / faint rose-ember (no neon cyan). */
            float  ct  = fract(sr * 57.3f);
            float3 tint = (ct < 0.5f)
                ? mix(float3(0.86f, 0.88f, 1.04f), float3(1.0f, 0.97f, 0.94f), ct * 2.0f)
                : mix(float3(1.0f, 0.97f, 0.94f), float3(1.28f, 0.88f, 0.62f), (ct - 0.5f) * 2.0f);
            acc += tint * (pt * pt * (0.45f + 0.85f * mag) * tw * bright);
        }
    }
    float gain = clamp(star_intensity * (1.0f / 0.55f), 0.0f, 5.5f);
    return acc * (mask * gain * mix(1.0f, 0.62f, night_k));
}

/* Sun disc + MENACING Berserk/Elden-Ring Blood/Astral Eclipse (obsidian void disc + blazing corona streamers). */
inline float3 sky_v6_apply_sun_eclipse(
    float3 col,
    float3 rd,
    float3 sun_dir,
    float  time,
    float  sun_tr,
    constant BowMood &m
) {
    float hor_ok = smoothstep(-0.025f, 0.02f, rd.y);
    if (hor_ok <= 1e-4f) return col;

    float  mu      = clamp(dot(rd, sun_dir), -1.0f, 1.0f);
    float  sun_amt = max(mu, 0.0f);
    float  eclipse = saturate(m.sun_col_eclipse[3]);
    float  disc_r  = clamp(m.sun_dir_disc[3] > 0.005f ? m.sun_dir_disc[3] : 0.022f, 0.012f, 0.055f);
    float3 sun_col = max(float3(m.sun_col_eclipse[0], m.sun_col_eclipse[1], m.sun_col_eclipse[2]), float3(0.0f));
    float3 cor_col = max(float3(m.corona_col_gain[0], m.corona_col_gain[1], m.corona_col_gain[2]), float3(0.0f));
    float  cor_g   = clamp(m.corona_col_gain[3], 0.0f, 10.0f);

    /* Fast small-angle distance in radians (accurate to <0.1% inside 25 deg). */
    float ang = sqrt(max(2.0f * (1.0f - mu), 0.0f));

    if (eclipse <= 0.001f) {
        float c1 = pow(sun_amt, 180.0f) * (0.68f * cor_g);
        float c2 = pow(sun_amt, 620.0f) * (1.25f * cor_g);
        float disc_t = 1.0f - smoothstep(disc_r * 0.84f, disc_r * 1.18f, ang);
        float core   = 1.0f - smoothstep(disc_r * 0.15f, disc_r * 0.96f, ang);
        float3 s_norm = sun_col / max(max(sun_col.r, max(sun_col.g, sun_col.b)), 0.25f);
        float  s_mag  = clamp(length(sun_col) * 0.26f, 0.25f, 1.35f);
        float3 disc_c = mix(s_norm * float3(14.0f, 9.5f, 5.5f),
                            mix(s_norm, float3(1.0f, 0.96f, 0.88f), 0.45f) * 22.0f, core) * s_mag;
        return col + (cor_col * c1 + mix(cor_col, float3(1.0f, 0.92f, 0.78f), 0.35f) * c2 + disc_c * disc_t)
                   * (hor_ok * sun_tr);
    }

    /* Eclipse: slightly larger iconic mythic disc so the void silhouette commands the valley. */
    float r_ecl = mix(disc_r, clamp(disc_r * 1.65f, 0.036f, 0.068f), eclipse);
    float3 up_ref = (abs(sun_dir.y) < 0.92f) ? float3(0.0f, 1.0f, 0.0f) : float3(1.0f, 0.0f, 0.0f);
    float3 tx = normalize(cross(up_ref, sun_dir));
    float3 ty = cross(sun_dir, tx);
    float2 tp = float2(dot(rd, tx), dot(rd, ty));

    /* During partial transition, the dark moon slides cleanly across the solar disc. */
    float2 moon_off = float2((1.0f - eclipse) * r_ecl * 1.85f, (1.0f - eclipse) * r_ecl * 0.35f);
    float  moon_d   = length(tp - moon_off);
    float  moon_in  = (mu > 0.5f) ? (1.0f - smoothstep(r_ecl * 0.94f, r_ecl * 1.02f, moon_d)) : 0.0f;

    /* Animated radial corona streamers (blood-crimson -> molten magma-gold -> white-gold rim). */
    float  theta   = atan2(tp.y, tp.x);
    float  ca = cos(theta), sa = sin(theta);
    float  st0 = wsv5_vnoise(float2(ca * 3.2f + time * 0.14f, sa * 3.2f - time * 0.11f) + 5.1f);
    float  st1 = wsv5_vnoise(float2(ca * 7.8f - time * 0.22f, sa * 7.8f + time * 0.17f) + 13.7f);
    float  streamers = 0.52f + 0.78f * (st0 * 0.62f + st1 * 0.38f);
    /* Subtle equatorial/cross flare reminiscent of Berserk & Elden Ring. */
    float  eq_flare  = 1.0f + 0.42f * pow(abs(ca), 6.0f) + 0.28f * pow(abs(sa), 10.0f);

    float  dr = max(ang - r_ecl * 0.97f, 0.0f);
    float  razor_rim  = exp(-abs(ang - r_ecl) / max(r_ecl * 0.065f, 0.0018f));
    float  chromo     = exp(-dr / max(r_ecl * 0.22f, 0.006f));
    float  inner_cor  = exp(-dr / max(r_ecl * 1.15f, 0.032f)) * streamers * eq_flare;
    float  outer_cor  = exp(-dr / max(r_ecl * 3.80f, 0.10f))  * (0.65f + 0.35f * st0);
    /* Subtle asymmetric "diamond ring" gleam + faint bleeding crimson drop below the limb. */
    float  diamond    = exp(-pow((theta - 0.72f), 2.0f) * 14.0f) * razor_rim;
    float  bleed      = smoothstep(0.0f, -1.0f, sa) * pow(max(-sa, 0.0f), 14.0f)
                      * exp(-dr / max(r_ecl * 2.4f, 0.06f)) * 0.65f;

    float  g_scale    = clamp(cor_g * 0.10f, 0.45f, 1.0f);
    float3 c_white_g  = float3(10.5f, 5.8f, 1.9f);
    float3 c_magma    = max(cor_col, float3(2.4f, 0.65f, 0.14f)) * 1.05f;
    float3 c_blood    = float3(1.55f, 0.065f, 0.022f);

    float3 ecl_glow = (c_white_g * (razor_rim * 0.90f + diamond * 1.25f)
                     + c_magma   * (chromo * 0.90f + inner_cor * 0.36f)
                     + c_blood   * (outer_cor * 0.32f + bleed * 0.85f))
                    * (g_scale * eclipse * (1.0f - moon_in * 0.98f));

    /* Residual solar disc while eclipse < 1.0 */
    if (eclipse < 0.999f) {
        float disc_t = 1.0f - smoothstep(disc_r * 0.85f, disc_r * 1.15f, ang);
        ecl_glow += float3(18.0f, 10.5f, 4.2f) * (disc_t * (1.0f - eclipse) * (1.0f - moon_in));
    }

    float tr_eff = mix(sun_tr, 1.0f, 0.35f * eclipse); /* corona pierces thin eclipse clouds */
    /* Carve stark abyssal obsidian hole through the sky dome. */
    col = mix(col, float3(0.0005f, 0.0001f, 0.0008f), moon_in * eclipse * hor_ok);
    return col + ecl_glow * (hor_ok * tr_eff);
}

/* BowMood-driven 2-layer sculpted clouds (preserves exact v5 clouds in Golden Hour). */
inline SkyV5CloudResult sky_v6_clouds(
    float3 rd,
    float3 sun_dir,
    float3 sky_bg,
    float  time,
    constant BowMood &m,
    bool   fast = false
) {
    float mw = wsv5_mood_non_golden_w(m);
    if (mw <= 0.001f) {
        return sky_v5_clouds(rd, sun_dir, sky_bg, time, 0.50f, fast);
    }

    SkyV5CloudResult out = { sky_bg, 0.0f, 1.0f };
    if (rd.y <= 0.015f) return out;

    float  coverage  = wsv5_mood_cloud_coverage(m);
    float  c_spd     = clamp(m.cloud_rim_spd[3] > 0.01f ? m.cloud_rim_spd[3] : 1.0f, 0.1f, 4.0f);
    float  t_c       = time * c_spd;
    float3 c_dark    = max(float3(m.cloud_dark_lo[0], m.cloud_dark_lo[1], m.cloud_dark_lo[2]), float3(0.0f));
    float3 c_lit     = max(float3(m.cloud_lit_hi[0],  m.cloud_lit_hi[1],  m.cloud_lit_hi[2]),  float3(0.0f));
    float3 c_rim     = max(float3(m.cloud_rim_spd[0], m.cloud_rim_spd[1], m.cloud_rim_spd[2]), float3(0.0f));
    float3 hor_warm  = max(float3(m.sky_hor_warm_oz[0], m.sky_hor_warm_oz[1], m.sky_hor_warm_oz[2]), float3(0.0f));
    float  lightning = saturate(m.weather_fx[1]);

    float  mu      = clamp(dot(rd, sun_dir), -1.0f, 1.0f);
    float  sun_amt = max(mu, 0.0f);
    float2 s_xz    = float2(sun_dir.x, sun_dir.z);
    float  s_len   = length(s_xz);
    float2 sun_2d  = (s_len > 1e-4f) ? (s_xz / s_len) : float2(1.0f, 0.0f);

    /* Layer 1: High wispy cirrus */
    float3 cir_col = float3(0.0f);
    float  cir_a   = 0.0f;
    if (!fast && rd.y > 0.035f) {
        float2 huv   = rd.xz / (rd.y + 0.22f) * 0.92f + float2(t_c * 0.0042f, t_c * 0.0018f);
        float  hw    = wsv5_fbm3(huv * 0.85f);
        float2 str   = float2(huv.x * 0.55f + hw * 0.85f, huv.y * 2.65f - hw * 0.35f);
        float  cf    = wsv5_fbm4(str);
        float  wisp  = smoothstep(0.50f, 0.82f, cf) * smoothstep(0.32f, 0.68f, hw + 0.12f);
        float  hfade = smoothstep(0.035f, 0.18f, rd.y) * (1.0f - smoothstep(0.82f, 0.99f, rd.y) * 0.25f);
        cir_a   = wisp * hfade * 0.40f;
        cir_col = mix(mix(c_dark, c_lit, 0.48f), c_lit * 1.25f, pow(sun_amt, 1.8f))
                + c_rim * (pow(sun_amt, 12.0f) * 0.42f);
    }

    /* Layer 2: Billowy cumulus-stratus */
    float2 cuv = rd.xz / (rd.y + 0.165f) * 1.05f + float2(t_c * 0.0085f, -t_c * 0.0032f);
    float  d0  = wsv5_cumulus_density(cuv, coverage, !fast);

    float  cum_a   = 0.0f;
    float3 cum_col = float3(0.0f);
    float  sun_tr  = 1.0f - cir_a * 0.35f;

    if (d0 > 0.002f) {
        float opt_d;
        if (fast) {
            float d1 = wsv5_cumulus_density(cuv + sun_2d * 0.16f, coverage, false);
            opt_d = d1 * 1.15f + d0 * 0.35f;
        } else {
            float d1 = wsv5_cumulus_density(cuv + sun_2d * 0.09f, coverage, false);
            float d2 = wsv5_cumulus_density(cuv + sun_2d * 0.24f, coverage, false);
            float d3 = wsv5_cumulus_density(cuv + sun_2d * 0.48f, coverage, false);
            opt_d = d0 * 0.25f + d1 * 0.65f + d2 * 0.55f + d3 * 0.40f;
        }

        float beer   = exp(-opt_d * 1.85f);
        float powder = 1.0f - exp(-max(d0 * 2.4f + 0.12f, 0.0f));
        float lit    = saturate(beer * mix(1.0f, powder * 1.65f, 0.45f));

        float hg_fwd  = wsv5_phase_hg(mu, 0.78f);
        float hg_back = wsv5_phase_hg(mu, -0.25f);
        float phase   = mix(hg_back, hg_fwd, 0.72f) * 4.0f * kWsv5Pi;
        float silver  = pow(sun_amt, 8.0f) * (1.0f - d0 * 0.68f) * (0.45f + 0.75f * beer)
                      + saturate(phase * 0.12f) * (1.0f - d0 * 0.55f) * beer;

        float3 shadow_col = mix(c_dark, mix(c_dark, c_lit, 0.22f), pow(sun_amt, 1.6f) * 0.55f + (1.0f - d0) * 0.22f);
        float3 lit_col    = mix(c_lit * 0.85f, mix(c_lit, c_rim, 0.40f) * 1.28f, pow(sun_amt, 1.9f));
        float  under_glow = (1.0f - smoothstep(0.05f, 0.55f, rd.y)) * (0.30f + 0.70f * sun_amt);

        cum_col  = mix(shadow_col, lit_col, saturate(lit * 1.18f));
        cum_col += hor_warm * (under_glow * (1.0f - d0 * 0.45f) * 0.28f);
        cum_col += c_rim * (silver * 0.92f);

        if (lightning > 0.001f) {
            /* Internal white-gold/crimson sheet-lightning illumination through thin cloud edges. */
            float flash_k = lightning * (0.35f + 0.85f * (1.0f - d0 * 0.65f));
            cum_col += mix(float3(1.85f, 0.65f, 0.35f), float3(2.8f, 2.25f, 1.55f), 1.0f - d0 * 0.5f) * flash_k;
        }

        float h_fade   = smoothstep(0.018f, 0.155f, rd.y);
        float z_fade   = 1.0f - smoothstep(0.80f, 0.99f, rd.y) * 0.22f;
        float dist_fog = 1.0f - smoothstep(0.03f, 0.26f, rd.y);
        cum_col = mix(cum_col, sky_bg, dist_fog * 0.52f);

        cum_a   = saturate(pow(d0, 0.82f) * 0.92f) * h_fade * z_fade;
        sun_tr *= saturate(1.0f - cum_a * 0.92f);
    }

    float  tot_a = cum_a + cir_a * (1.0f - cum_a);
    float3 tot_c = (tot_a > 1e-5f)
        ? (cum_col * cum_a + cir_col * cir_a * (1.0f - cum_a)) / tot_a
        : sky_bg;

    out.color             = tot_c;
    out.alpha             = saturate(tot_a);
    out.sun_transmittance = saturate(sun_tr);
    return out;
}

/* Full BowMood-driven sky evaluation (exact v5 fast-path in Golden Hour). */
inline float3 sky_v6_eval(
    float3 rd,
    float3 sun_dir,
    float  time,
    constant BowMood &m,
    bool   with_disc = true
) {
    float mw = wsv5_mood_non_golden_w(m);
    if (mw <= 0.001f) {
        return sky_v5_eval(rd, sun_dir, time, with_disc, 0.50f, 1.0f);
    }
    float3 d       = wsv5_safe_norm(rd, float3(0.0f, 1.0f, 0.0f));
    float3 s       = wsv5_safe_norm(sun_dir, float3(0.0f, 0.25f, 0.968f));
    float  eclipse = saturate(m.sun_col_eclipse[3]);
    float  star_i  = max(m.sky_zenith_star[3], 0.0f);
    float  aur_w   = max(m.sky_mid_cool_aur[3], 0.0f);

    float3 bg  = sky_v6_eval_base(d, s, m);
    float3 col = bg + sky_v6_stars(d, s, time, star_i, eclipse) + sky_v6_aurora(d, time, aur_w);

    SkyV5CloudResult cl = sky_v6_clouds(d, s, bg, time, m, false);
    if (with_disc) {
        col = sky_v6_apply_sun_eclipse(col, d, s, time, cl.sun_transmittance, m);
    }
    return mix(col, cl.color, cl.alpha);
}

/* Fast BowMood-driven sky for water reflections (atmosphere + aurora + fast clouds). */
inline float3 sky_v6_eval_fast(
    float3 rd,
    float3 sun_dir,
    float  time,
    constant BowMood &m
) {
    float mw = wsv5_mood_non_golden_w(m);
    if (mw <= 0.001f) {
        return sky_v5_eval_fast(rd, sun_dir, time, 0.50f);
    }
    float3 d  = wsv5_safe_norm(rd, float3(0.0f, 1.0f, 0.0f));
    float3 s  = wsv5_safe_norm(sun_dir, float3(0.0f, 0.25f, 0.968f));
    float3 bg = sky_v6_eval_base(d, s, m);
    float  aur_w = max(m.sky_mid_cool_aur[3], 0.0f);
    float3 col = bg + sky_v6_aurora(d, time, aur_w) * 0.65f;
    SkyV5CloudResult cl = sky_v6_clouds(d, s, bg, time, m, true);
    return mix(col, cl.color, cl.alpha);
}

/* BowMood-driven height-attenuated aerial perspective (exact v5 fast-path in Golden Hour). */
inline float3 sky_v6_aerial_fog(
    float3 col,
    float3 wp,
    float3 cam_pos,
    float3 sun_dir,
    constant BowMood &m
) {
    float mw = wsv5_mood_non_golden_w(m);
    if (mw <= 0.001f) {
        return sky_v5_aerial_fog(col, wp, cam_pos, sun_dir);
    }
    float3 to_p = wp - cam_pos;
    float  dist = length(to_p);
    float3 rd   = to_p / max(dist, 1e-4f);

    float dens   = (m.fog_params[0] > 0.0f) ? m.fog_params[0] : 0.0037f;
    float h_dens = (m.fog_params[1] > 0.0f) ? m.fog_params[1] : 0.0040f;
    float h_wt   = (m.fog_params[2] > 0.0f) ? m.fog_params[2] : 0.34f;
    float cap    = (m.fog_params[3] > 0.0f) ? m.fog_params[3] : 0.85f;
    float fstart = max(m.fog_tint_start[3], 0.0f);
    float3 ftint = float3(m.fog_tint_start[0], m.fog_tint_start[1], m.fog_tint_start[2]);
    if (dot(ftint, ftint) < 1e-6f) ftint = float3(0.30f, 0.28f, 0.48f);

    float alt_t    = smoothstep(22.0f, 125.0f, cam_pos.y);
    float down     = saturate(-rd.y);
    float h_dist   = length(to_p.xz);
    float eff_dist = mix(dist, h_dist * 0.85f + dist * 0.15f, alt_t * down);
    float d_scale  = mix(1.0f, 0.24f, alt_t * (0.45f + 0.55f * down));
    float h_scale  = mix(1.0f, 0.36f, alt_t);
    float fog_cap  = mix(cap, min(cap, 0.34f), alt_t * down);

    float d_fog    = (1.0f - exp(-pow(max(eff_dist - fstart, 0.0f) * dens, 1.35f))) * d_scale;
    float h_factor = exp(-max(wp.y - 0.5f, 0.0f) * 0.062f);
    float h_fog    = (1.0f - exp(-max(eff_dist - (fstart + 4.0f), 0.0f) * h_dens)) * h_factor * h_wt * h_scale;
    float fog      = clamp(d_fog * 0.80f + h_fog, 0.0f, fog_cap);

    float3 fog_rd  = wsv5_safe_norm(float3(rd.x, clamp(rd.y * 0.35f, 0.02f, 0.18f), rd.z));
    float3 fog_col = sky_v6_eval_base(fog_rd, sun_dir, m) * 0.78f;
    float  sun_amt = max(dot(rd, sun_dir), 0.0f);
    fog_col = mix(fog_col, ftint,
                  (1.0f - sun_amt) * 0.42f * smoothstep(45.0f, 165.0f, eff_dist));
    return mix(col, fog_col, fog);
}

/* BowMood-driven Mirror Tarn pond water + subtle foreshadowing starry night-sky reflection (mood < 4). */
inline WaterV5Result water_v6_shade_textured(
    float3                 wp,
    float3                 cam_pos,
    float3                 sun_dir,
    float3                 sun_color,
    float                  depth,
    float                  time,
    float                  shadow,
    float2                 ripple_grad,
    texture2d_array<float> pbr_albedo_ao,
    sampler                pbr_samp,
    texturecube<float>     sky_ibl,
    sampler                ibl_samp,
    constant BowMood      &m,
    float                  bed_uv_scale = 0.42f,
    uint                   bed_layer    = kWsv5PondSandLayer
) {
    bool   m_ok    = wsv5_mood_valid(m);
    float  mw      = wsv5_mood_non_golden_w(m);
    float  d       = max(depth, 0.0f);
    float3 to_cam  = cam_pos - wp;
    float  cam_dist = length(to_cam);
    float3 V       = to_cam / max(cam_dist, 1e-4f);
    float3 L       = wsv5_safe_norm(sun_dir, float3(0.0f, 0.25f, 0.968f));

    WaterV5Result res;
    if (mw <= 0.001f) {
        res = water_v5_shade_textured(wp, cam_pos, L, sun_color, d, time, shadow, ripple_grad,
                                      pbr_albedo_ao, pbr_samp, sky_ibl, ibl_samp,
                                      bed_uv_scale, bed_layer, 0.50f);
    } else {
        float sh      = saturate(shadow);
        float chop    = clamp(m.world_fx[0] > 0.01f ? m.world_fx[0] : 1.0f, 0.22f, 2.5f);
        float clarity = clamp(m.world_fx[1] > 0.01f ? m.world_fx[1] : 1.0f, 0.45f, 1.8f);
        float eclipse = saturate(m.sun_col_eclipse[3]);
        float3 amb_sky = max(float3(m.amb_sky_gtao[0], m.amb_sky_gtao[1], m.amb_sky_gtao[2]), float3(0.01f));
        float3 ibl_tint = clamp(amb_sky / float3(0.18f, 0.25f, 0.48f), float3(0.08f), float3(2.2f))
                        * clamp(m.amb_gnd_ibl[3], 0.2f, 1.6f);

        WaterV5Wave wave = water_v5_eval_waves(wp.xz, time, d, cam_dist);
        float3 wn_chop = wsv5_safe_norm(float3(wave.normal.x * chop, wave.normal.y, wave.normal.z * chop));
        float3 N = water_v5_apply_ripple_grad(wn_chop, ripple_grad);

        float  NdotV     = clamp(dot(N, V), 0.0f, 1.0f);
        float  opt_depth = (d / mix(0.66f, 1.0f, NdotV)) / clarity;
        float3 trans     = water_v5_absorption(opt_depth);

        float2 bed_xz   = water_v5_refract_bed_xz(wp.xz, V, N, d);
        float4 bed_aa   = pbr_albedo_ao.sample(pbr_samp, bed_xz * bed_uv_scale, bed_layer);
        float3 caustics = (d < 2.6f && cam_dist < 130.0f)
            ? water_v5_caustics(bed_xz, d, L, time, N)
            : float3(0.0f);
        float3 wet_bed  = pow(max(bed_aa.rgb, float3(1e-4f)), float3(1.16f)) * 1.15f;
        float3 bed_amb  = sky_ibl.sample(ibl_samp, float3(0.0f, 1.0f, 0.0f), level(5.0f)).rgb * ibl_tint * 0.62f;
        float3 bed_lit  = wet_bed * (bed_amb * saturate(bed_aa.a)
                                   + sun_color * (max(L.y, 0.16f) * 0.58f * sh)
                                   + sun_color * caustics * (2.35f * mix(0.28f, 1.0f, sh)));

        float3 body = water_v5_inscatter(d, V, L, sun_color) * mix(float3(1.0f), ibl_tint, 0.65f);
        /* In Blood Eclipse, deepen the tarn toward dark obsidian-wine mirror water. */
        body = mix(body, float3(0.018f, 0.005f, 0.014f), eclipse * 0.72f);
        float3 under = mix(body, bed_lit, trans);

        float3 R = reflect(-V, N);
        R.y = max(R.y, 0.015f);
        R   = wsv5_safe_norm(R, float3(0.0f, 1.0f, 0.0f));

        float  refl_mip  = mix(0.20f, 0.95f, smoothstep(10.0f, 95.0f, cam_dist));
        float3 ibl_refl  = sky_ibl.sample(ibl_samp, R, level(refl_mip)).rgb * ibl_tint;
        float3 live_refl = sky_v6_eval_fast(R, L, time, m);
        float3 sky_refl  = mix(ibl_refl, live_refl, mix(0.72f, 0.88f, mw));

        float2 r_xz      = R.xz * rsqrt(max(dot(R.xz, R.xz), 1e-6f));
        float  notch_dot = r_xz.x * 0.24f + r_xz.y * (-0.97077f);
        float  notch_k   = 1.0f - smoothstep(0.82f, 0.985f, notch_dot) * 0.68f;
        float  ridge_n   = wsv5_vnoise(r_xz * 3.8f + float2(1.7f, -2.3f));
        float  rim_h     = (0.20f + 0.14f * ridge_n) * notch_k;
        float  rim_mask  = 1.0f - smoothstep(rim_h * 0.65f, rim_h, R.y);
        float3 rim_col   = mix(float3(0.045f, 0.052f, 0.072f), float3(0.14f, 0.11f, 0.12f),
                               smoothstep(0.0f, rim_h, R.y)) * ibl_tint;
        sky_refl = mix(sky_refl, rim_col, rim_mask * 0.72f);

        float  fresnel = water_v5_fresnel(NdotV, 0.026f)
                       * mix(0.42f, 0.86f, smoothstep(0.04f, 0.95f, d));
        float3 glitter = water_v5_sun_glitter(N, V, L, wp.xz, time, cam_dist, sun_color) * sh;
        float3 col = mix(under, sky_refl, fresnel) + glitter;

        float  foam     = water_v5_shore_foam(wp.xz, d, time, wave.crest * clamp(chop, 0.6f, 1.6f));
        float3 foam_sh  = clamp(amb_sky * 2.1f, float3(0.08f), float3(0.75f));
        float3 foam_lit = clamp(foam_sh * 0.65f + sun_color * 0.30f, float3(0.12f), float3(1.35f));
        float3 foam_col = mix(foam_sh, foam_lit, mix(0.35f, 1.0f, sh));
        col = mix(col, foam_col, foam * 0.78f);

        float edge_a = smoothstep(0.0f, 0.075f, d);
        float alpha  = clamp(edge_a * (0.72f + 0.26f * smoothstep(0.05f, 0.45f, d) + fresnel * 0.22f)
                             + foam * 0.55f, 0.0f, 0.98f);
        res.color    = col;
        res.alpha    = alpha;
        res.normal   = N;
        res.refl_dir = R;
        res.fresnel  = fresnel;
        res.foam     = foam;
    }

    /* Mirror Tarn foreshadowing (SUNSTRING): subtle starry night-sky reflection when mood < 4.
     * ~0.18 in Golden Hour, stronger in Amber Dusk (~0.36) and Blood Eclipse (~0.68), 0 in Radiant Dawn. */
    float dawn_w = m_ok ? saturate(m.ambient_motes[3]) : 0.0f;
    if (dawn_w < 0.99f && d > 0.12f) {
        float star_i  = m_ok ? max(m.sky_zenith_star[3], 0.0f) : 0.55f;
        float eclipse = m_ok ? saturate(m.sun_col_eclipse[3]) : 0.0f;
        float rain    = m_ok ? saturate(m.weather_fx[0]) : 0.0f;
        float night_t = saturate(max((star_i - 0.55f) * (1.0f / 2.2f), eclipse * 0.92f));
        float tarn_w  = (1.0f - dawn_w) * mix(0.18f, 0.68f, night_t) * (1.0f - 0.30f * rain);
        float depth_m = smoothstep(0.12f, 0.85f, d) * (1.0f - res.foam * 0.90f);
        /* Calm the reflection vector slightly so reflected stars shimmer gracefully instead of tearing. */
        float3 r_flat = reflect(-V, float3(0.0f, 1.0f, 0.0f));
        float3 r_star = wsv5_safe_norm(mix(r_flat, res.refl_dir, 0.38f), float3(0.0f, 1.0f, 0.0f));
        r_star.y = max(r_star.y, 0.08f);
        r_star = wsv5_safe_norm(r_star);

        float3 night_bg = mix(float3(0.012f, 0.008f, 0.028f), float3(0.028f, 0.006f, 0.024f), eclipse);
        float3 stars    = sky_v6_stars(r_star, L, time * 0.85f, 3.2f, max(eclipse, 0.85f));
        float  refl_k   = mix(0.28f, 1.0f, res.fresnel) * depth_m * tarn_w;
        res.color = mix(res.color, night_bg, refl_k * 0.52f) + stars * (refl_k * 1.15f);
    }

    return res;
}

#endif /* BOW_WATER_SKY_V5_H */
