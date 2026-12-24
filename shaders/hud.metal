/*
 * SUNSTRING (bow v6) — Native-Retina Minimalist HUD & Menu Shader (P8)
 *
 * Single instanced draw call (`BowHudQuad[<= 1024]`, triangle strip, 4 verts)
 * rendered inside P8 after AgX/bloom into `MTLPixelFormatBGRA8Unorm_sRGB`.
 *
 * Outputs LINEAR PREMULTIPLIED ALPHA (`float4(rgb_lin * a, a)`):
 *   srcRGB = One, dstRGB = OneMinusSourceAlpha,
 *   srcA   = One, dstA   = OneMinusSourceAlpha.
 *
 * Zero 3-lane vectors in buffer-bound structs; zero discard_fragment();
 * zero isnan/isinf/isfinite (safe under -fmetal-math-mode=fast).
 */

#include <metal_stdlib>
#include "game_abi.h"

using namespace metal;

/* ============================================================================
 * Shared Constants & Uniforms (exact match with hud_atlas.h)
 * ============================================================================ */

enum : uint {
    HUD_Q_GLYPH      = 0u,
    HUD_Q_SCRIM      = 1u,
    HUD_Q_RULE       = 2u,
    HUD_Q_BLADE_BAR  = 3u,
    HUD_Q_DIAMOND    = 4u,
    HUD_Q_ARROW_SLOT = 5u,
    HUD_Q_RETICLE    = 6u,
    HUD_Q_DMG_ARC    = 7u,
    HUD_Q_MENU_ROW   = 8u,
};

enum : uint {
    HUD_QF_FULLBLEED = 1u << 0,
    HUD_QF_CENTERED  = 1u << 1,
};

enum : uint {
    HUD_SCRIM_ELLIPSE  = 0u,
    HUD_SCRIM_HORIZ_LR = 1u,
    HUD_SCRIM_VERT_TB  = 2u,
    HUD_SCRIM_PILL     = 3u,
    HUD_SCRIM_VEIL     = 4u,
};

enum : uint {
    HUD_SHAPE_DIAMOND     = 0u,
    HUD_SHAPE_DOUBLE_RING = 1u,
    HUD_SHAPE_STAR4       = 2u,
    HUD_SHAPE_TRI_UP      = 3u,
    HUD_SHAPE_TRI_DOWN    = 4u,
    HUD_SHAPE_DOT         = 5u,
    HUD_SHAPE_RING        = 6u,
};

struct BowHudUniforms { /* 32 B, align 4 */
    float draw_w, draw_h;
    float scale, pad_x;
    float pad_y, safe_top;
    float time_s, atlas_inv;
};
static_assert(sizeof(BowHudUniforms) == 32 && alignof(BowHudUniforms) == 4, "BowHudUniforms");

struct HudVaryings {
    float4 pos        [[position]];
    float2 local_uv;  /* [0, 1]^2 across quad */
    float2 size_vpx;  /* quad size in virtual px */
    float4 uv_rect    [[flat]];
    float4 params     [[flat]];
    float4 col_lin    [[flat]]; /* linear RGB + alpha (straight) */
    float4 halo_lin   [[flat]]; /* linear RGB + alpha (straight) */
    uint   kind_flags [[flat]];
};

/* ============================================================================
 * Color & SDF Utilities
 * ============================================================================ */

static inline float srgb_ch_to_lin(float c) {
    return (c <= 0.04045f) ? (c * (1.0f / 12.92f)) : pow((c + 0.055f) * (1.0f / 1.055f), 2.4f);
}

static inline float4 unpack_srgb_rgba8(uint packed) {
    float r = float(packed & 0xFFu) * (1.0f / 255.0f);
    float g = float((packed >> 8u) & 0xFFu) * (1.0f / 255.0f);
    float b = float((packed >> 16u) & 0xFFu) * (1.0f / 255.0f);
    float a = float((packed >> 24u) & 0xFFu) * (1.0f / 255.0f);
    return float4(srgb_ch_to_lin(r), srgb_ch_to_lin(g), srgb_ch_to_lin(b), a);
}

static inline float4 pm(float3 lin_rgb, float a) {
    float ca = saturate(a);
    return float4(lin_rgb * ca, ca);
}

/* Porter-Duff source-over for premultiplied RGBA. */
static inline float4 pm_over(float4 src, float4 dst) {
    return src + dst * (1.0f - src.a);
}

static inline float sd_box(float2 p, float2 b) {
    float2 d = abs(p) - b;
    return length(max(d, 0.0f)) + min(max(d.x, d.y), 0.0f);
}

static inline float sd_round_box(float2 p, float2 b, float r) {
    return sd_box(p, b - r) - r;
}

static inline float sd_diamond(float2 p, float r) {
    return (abs(p.x) + abs(p.y) - r) * 0.70710678f;
}

static inline float sd_segment(float2 p, float2 a, float2 b) {
    float2 pa = p - a;
    float2 ba = b - a;
    float h = saturate(dot(pa, ba) / max(dot(ba, ba), 1e-6f));
    return length(pa - ba * h);
}

static inline float sd_star4(float2 p, float r) {
    float2 q = abs(p);
    /* Concave 4-point astroid-like glint */
    float d1 = sd_segment(q, float2(0.0f, 0.0f), float2(r, 0.0f));
    float d2 = sd_segment(q, float2(0.0f, 0.0f), float2(0.0f, r));
    float core = (q.x + q.y) * 0.70710678f - r * 0.34f;
    float pinch = sqrt(max(q.x, 0.0f)) + sqrt(max(q.y, 0.0f)) - sqrt(max(r, 1e-4f));
    return min(min(core, pinch * sqrt(max(r, 1e-4f)) * 0.55f), min(d1, d2) - r * 0.04f);
}

static inline float sd_tri_up(float2 p, float r) {
    /* Y-down screen space: apex at (0, -r), base at y = +0.65*r */
    float2 q = float2(abs(p.x), -p.y);
    const float k = 1.7320508f;
    q.x -= r * 0.85f;
    q.y += r * 0.55f;
    if (q.x + k * q.y > 0.0f) {
        q = float2(q.x - k * q.y, -k * q.x - q.y) * 0.5f;
    }
    q.x -= clamp(q.x, -1.7f * r, 0.0f);
    return -length(q) * sign(q.y);
}

static inline float2 rot2(float2 p, float a) {
    float c = cos(a), s = sin(a);
    return float2(p.x * c - p.y * s, p.x * s + p.y * c);
}

/* ============================================================================
 * 6 Custom Vector SDF Arrow-Affinity Icons (p in [-1, 1], Y-down)
 * ============================================================================ */

static inline float sd_affinity_icon(uint aff, float2 p) {
    switch (aff % 6u) {
        case 0u: {
            /* STARLIGHT: sleek vertical piercing arrowhead + 4-pt dawn star */
            float shaft = sd_segment(p, float2(0.0f, -0.68f), float2(0.0f, 0.68f)) - 0.055f;
            float tip_l = sd_segment(p, float2(0.0f, -0.72f), float2(-0.30f, -0.18f)) - 0.055f;
            float tip_r = sd_segment(p, float2(0.0f, -0.72f), float2( 0.30f, -0.18f)) - 0.055f;
            float star  = sd_star4(p - float2(0.0f, 0.14f), 0.36f);
            float fl_l  = sd_segment(p, float2(0.0f, 0.52f), float2(-0.20f, 0.72f)) - 0.045f;
            float fl_r  = sd_segment(p, float2(0.0f, 0.52f), float2( 0.20f, 0.72f)) - 0.045f;
            return min(min(shaft, min(tip_l, tip_r)), min(star, min(fl_l, fl_r)));
        }
        case 1u: {
            /* SOLAR FLARE: radiant sun disc + 8 alternating rays */
            float core = length(p) - 0.27f;
            float ring = abs(length(p) - 0.40f) - 0.035f;
            float ang = atan2(p.y, p.x);
            float sector = 3.14159265f * 0.25f; /* 45 deg */
            float idx = floor((ang + sector * 0.5f) / sector);
            float la = ang - idx * sector;
            float2 rp = float2(cos(la), sin(la)) * length(p);
            bool major = (int(abs(idx)) & 1) == 0;
            float r_end = major ? 0.76f : 0.60f;
            float ray = sd_segment(rp, float2(0.46f, 0.0f), float2(r_end, 0.0f)) - (major ? 0.052f : 0.040f);
            return min(min(core, ring), ray);
        }
        case 2u: {
            /* RIFT VORTEX: eclipsed void ring + twin sweeping spiral arcs */
            float r = length(p);
            float eye = abs(r - 0.24f) - 0.058f;
            float a = atan2(p.y, p.x);
            float s1 = abs(r - (0.26f + 0.44f * fract((a + 3.14159265f) * (1.0f / 6.2831853f)))) - 0.048f;
            float s2 = abs(r - (0.26f + 0.44f * fract((a) * (1.0f / 6.2831853f)))) - 0.048f;
            float mask = max(r - 0.72f, 0.22f - r);
            float arms = max(min(s1, s2), mask);
            float dot_c = r - 0.085f;
            return min(min(eye, dot_c), arms);
        }
        case 3u: {
            /* GALE VOLLEY: three fanned soaring arrow-chevrons */
            float d = 1e4f;
            for (int i = -1; i <= 1; i++) {
                float ang = float(i) * 0.42f;
                float2 q = rot2(p - float2(float(i) * 0.16f, 0.08f + float(abs(i)) * 0.10f), -ang);
                float sh = sd_segment(q, float2(0.0f, -0.58f), float2(0.0f, 0.44f)) - 0.045f;
                float cl = sd_segment(q, float2(0.0f, -0.60f), float2(-0.20f, -0.28f)) - 0.045f;
                float cr = sd_segment(q, float2(0.0f, -0.60f), float2( 0.20f, -0.28f)) - 0.045f;
                d = min(d, min(sh, min(cl, cr)));
            }
            return d;
        }
        case 4u: {
            /* STORM ARC: crisp jagged lightning bolt */
            float b0 = sd_segment(p, float2( 0.18f, -0.72f), float2(-0.20f, -0.02f)) - 0.068f;
            float b1 = sd_segment(p, float2(-0.20f, -0.02f), float2( 0.16f, -0.02f)) - 0.062f;
            float b2 = sd_segment(p, float2( 0.16f, -0.02f), float2(-0.18f,  0.72f)) - 0.062f;
            return min(b0, min(b1, b2));
        }
        default: {
            /* ASTRAL-RIME: 6-fold delicate frost-crystal prism */
            float ang = atan2(p.y, p.x);
            float sector = 3.14159265f / 3.0f; /* 60 deg */
            float la = ang - sector * floor((ang + sector * 0.5f) / sector);
            float2 rp = float2(cos(la), abs(sin(la))) * length(p);
            float spoke = sd_segment(rp, float2(0.0f, 0.0f), float2(0.72f, 0.0f)) - 0.044f;
            float barb  = sd_segment(rp, float2(0.42f, 0.0f), float2(0.60f, 0.19f)) - 0.038f;
            float hex   = abs(length(p) - 0.22f) - 0.038f;
            return min(min(spoke, barb), hex);
        }
    }
}

static inline float sd_padlock(float2 p) {
    float body = sd_round_box(p - float2(0.0f, 0.16f), float2(0.30f, 0.24f), 0.05f);
    float2 sp = p - float2(0.0f, -0.08f);
    float shackle = max(abs(length(sp) - 0.18f) - 0.055f, sp.y - 0.02f);
    return min(body, shackle);
}

/* ============================================================================
 * Vertex Shader
 * ============================================================================ */

vertex HudVaryings hud_vs(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    constant BowHudUniforms &u [[buffer(0)]],
    const device BowHudQuad *quads [[buffer(1)]]
) {
    BowHudQuad q = quads[iid];
    float2 corner = float2(float(vid & 1u), float((vid >> 1u) & 1u));
    uint flags = (q.kind_flags >> 16u) & 0xFFFFu;

    float2 px_pos;
    float2 size_vpx = float2(max(q.rect[2], 0.001f), max(q.rect[3], 0.001f));

    if ((flags & HUD_QF_FULLBLEED) != 0u) {
        float2 npos = float2(q.rect[0], q.rect[1]) + corner * float2(q.rect[2], q.rect[3]);
        px_pos = npos * float2(u.draw_w, u.draw_h);
        size_vpx = float2(q.rect[2] * u.draw_w, q.rect[3] * u.draw_h) / max(u.scale, 0.01f);
    } else {
        float2 vpos;
        if ((flags & HUD_QF_CENTERED) != 0u || abs(q.rot) > 1e-5f) {
            float2 center = ((flags & HUD_QF_CENTERED) != 0u)
                ? float2(q.rect[0], q.rect[1])
                : float2(q.rect[0] + q.rect[2] * 0.5f, q.rect[1] + q.rect[3] * 0.5f);
            float2 rel = (corner - 0.5f) * size_vpx;
            vpos = center + rot2(rel, q.rot);
        } else {
            vpos = float2(q.rect[0], q.rect[1]) + corner * size_vpx;
        }
        px_pos = float2(u.pad_x, u.pad_y) + vpos * u.scale;
    }

    float2 ndc = float2(
        (px_pos.x / max(u.draw_w, 1.0f)) * 2.0f - 1.0f,
        1.0f - (px_pos.y / max(u.draw_h, 1.0f)) * 2.0f
    );

    HudVaryings out;
    out.pos        = float4(ndc, 0.0f, 1.0f);
    out.local_uv   = corner;
    out.size_vpx   = size_vpx;
    out.uv_rect    = float4(q.uv[0], q.uv[1], q.uv[2], q.uv[3]);
    out.params     = float4(q.params[0], q.params[1], q.params[2], q.params[3]);
    out.col_lin    = unpack_srgb_rgba8(q.color_rgba8);
    out.halo_lin   = unpack_srgb_rgba8(q.halo_rgba8);
    out.kind_flags = q.kind_flags;
    return out;
}

/* ============================================================================
 * Fragment Shader
 * ============================================================================ */

fragment float4 hud_fs(
    HudVaryings in [[stage_in]],
    constant BowHudUniforms &u [[buffer(0)]],
    texture2d<float> atlas [[texture(0)]],
    sampler samp [[sampler(0)]]
) {
    uint kind = in.kind_flags & 0xFFFFu;
    float2 uv = in.local_uv;
    float2 sz = in.size_vpx;
    float2 p_vpx = (uv - 0.5f) * sz;
    float px_aa = 0.65f / max(u.scale, 0.25f); /* ~0.65 native Retina px */

    /* Warm obsidian-umber & burnished gold linear constants */
    const float3 kUmber  = float3(0.0045f, 0.0030f, 0.0022f); /* #0E0A08 */
    const float3 kGold   = float3(0.791f,  0.515f,  0.144f);  /* #E6BE6A */
    const float3 kSun    = float3(1.000f,  0.871f,  0.480f);  /* #FFF0B8 */
    const float3 kBronze = float3(0.391f,  0.231f,  0.068f);  /* #A8844A */
    const float3 kAsh    = float3(0.195f,  0.168f,  0.138f);  /* #7A7268 */

    if (kind == HUD_Q_GLYPH) {
        float spread = max(in.params.x, 0.25f);
        float halo_w = max(in.params.y, 0.0f);
        float sh_dy  = in.params.z;
        float bias   = in.params.w;

        float2 uv0 = in.uv_rect.xy;
        float2 uv1 = in.uv_rect.zw;
        float2 auv = mix(uv0, uv1, uv);
        float s = atlas.sample(samp, auv).r;
        float sd = (s - 0.5f) * (2.0f * spread) + bias;
        float aa = max(fwidth(sd) * 0.60f, px_aa * 0.85f);

        float fill_a = smoothstep(-aa, aa, sd) * in.col_lin.a;
        float4 dst = float4(0.0f);

        if (in.halo_lin.a > 0.001f && (halo_w > 0.01f || sh_dy > 0.01f)) {
            float halo_a = smoothstep(-halo_w - aa * 1.45f, -halo_w * 0.10f + aa, sd);
            float sh_a = 0.0f;
            if (sh_dy > 0.01f) {
                float dy_uv = (sh_dy / max(sz.y, 1.0f)) * (uv1.y - uv0.y);
                float2 suv = clamp(auv - float2(0.0f, dy_uv), uv0, uv1);
                float ss = atlas.sample(samp, suv).r;
                float ssd = (ss - 0.5f) * (2.0f * spread) + bias;
                sh_a = smoothstep(-halo_w * 1.35f - aa * 1.9f, aa, ssd) * 0.78f;
            }
            dst = pm(in.halo_lin.rgb, max(halo_a, sh_a) * in.halo_lin.a);
        }
        return pm_over(pm(in.col_lin.rgb, fill_a), dst);
    }

    if (kind == HUD_Q_SCRIM) {
        uint mode = uint(in.params.x + 0.5f);
        float fx = max(in.params.y, 0.001f);
        float fy = max(in.params.z, 0.001f);
        float a = 0.0f;
        if (mode == HUD_SCRIM_ELLIPSE) {
            float2 q = (uv - 0.5f) * 2.0f;
            float r2 = dot(q, q);
            float t = saturate(1.0f - r2);
            a = t * t * (1.0f - 0.25f * (1.0f - t));
            a = pow(max(a, 0.0f), fx);
        } else if (mode == HUD_SCRIM_HORIZ_LR) {
            float t = 1.0f - smoothstep(fx, fy, uv.x);
            a = t * t * (3.0f - 2.0f * t);
        } else if (mode == HUD_SCRIM_VERT_TB) {
            float t = 1.0f - smoothstep(fx, fy, uv.y);
            a = t;
        } else if (mode == HUD_SCRIM_PILL) {
            float ex = smoothstep(0.0f, fx, uv.x) * smoothstep(1.0f, 1.0f - fx, uv.x);
            float ey = smoothstep(0.0f, fy, uv.y) * smoothstep(1.0f, 1.0f - fy, uv.y);
            a = ex * ey;
        } else {
            /* HUD_SCRIM_VEIL: subtle edge-weighted vignette veil */
            float2 q = (uv - 0.5f) * 2.0f;
            float vig = smoothstep(0.25f, 1.35f, length(q));
            a = mix(1.0f - fx, 1.0f, vig);
        }
        return pm(in.col_lin.rgb, a * in.col_lin.a);
    }

    if (kind == HUD_Q_RULE) {
        float thick = max(in.params.x, 0.75f);
        float taper = clamp(in.params.y, 0.02f, 0.49f);
        float dia_r = max(in.params.z, 0.0f);
        float glow  = max(in.params.w, 0.0f);

        float edge_x = smoothstep(0.0f, taper, uv.x) * smoothstep(1.0f, 1.0f - taper, uv.x);
        float gap = (dia_r > 0.5f) ? smoothstep(dia_r + 3.0f, dia_r + 8.0f, abs(p_vpx.x)) : 1.0f;
        float d_line = abs(p_vpx.y) - thick * 0.5f;
        float line_a = (1.0f - smoothstep(-px_aa, px_aa, d_line)) * edge_x * gap;
        float halo_a = (1.0f - smoothstep(0.0f, thick + 2.4f, abs(p_vpx.y))) * edge_x * gap * 0.75f;

        float4 out = pm(in.halo_lin.rgb, halo_a * in.halo_lin.a);
        if (glow > 0.01f) {
            float g = exp(-abs(p_vpx.y) * 0.45f) * edge_x * glow * 0.25f;
            out = pm_over(pm(in.col_lin.rgb, g * in.col_lin.a), out);
        }
        out = pm_over(pm(in.col_lin.rgb, line_a * in.col_lin.a), out);

        if (dia_r > 0.5f) {
            float dd = sd_diamond(p_vpx, dia_r);
            float dh = 1.0f - smoothstep(-px_aa, 2.2f + px_aa, dd);
            float df = 1.0f - smoothstep(-px_aa, px_aa, dd);
            out = pm_over(pm(in.halo_lin.rgb, dh * in.halo_lin.a), out);
            out = pm_over(pm(mix(in.col_lin.rgb, kSun, 0.35f), df * in.col_lin.a), out);
        }
        return out;
    }

    if (kind == HUD_Q_BLADE_BAR) {
        float fill_f   = saturate(in.params.x);
        float trail_f  = saturate(in.params.y);
        float notches  = max(in.params.z, 0.0f);
        float pulse    = saturate(in.params.w);
        float bg_a     = in.uv_rect.x;
        float brd_a    = in.uv_rect.y;
        float taper_px = max(in.uv_rect.z, 0.0f);
        float stag_f   = saturate(in.uv_rect.w);

        /* Reserve 4 vpx margin around the blade for crisp halo & stagger line. */
        float pad_x = 4.0f;
        float pad_y = (stag_f > 0.001f) ? 6.0f : 3.5f;
        float2 half_b = max(sz * 0.5f - float2(pad_x, pad_y), float2(2.0f, 1.0f));
        float2 bp = p_vpx + float2(0.0f, (stag_f > 0.001f) ? 1.5f : 0.0f);

        /* Subtle right-end blade taper (angled cut like a carved katana/arrow). */
        float rx = bp.x + half_b.x; /* 0 .. 2*half_b.x */
        float bw = half_b.x * 2.0f;
        float right_cut = (taper_px > 0.1f) ? (abs(bp.y) / max(half_b.y, 0.5f)) * taper_px : 0.0f;
        float d_bar = sd_box(bp + float2(right_cut * 0.5f, 0.0f), half_b - float2(right_cut * 0.5f, 0.0f));

        float alpha_mul = in.col_lin.a;
        float sh_a = (1.0f - smoothstep(0.0f, 3.2f, d_bar)) * 0.72f * alpha_mul;
        float inside = 1.0f - smoothstep(-px_aa, px_aa, d_bar);
        float4 out = pm(kUmber, sh_a);
        out = pm_over(pm(kUmber, inside * bg_a * alpha_mul), out);

        float t_x = rx / max(bw, 1.0f);
        if (trail_f > fill_f + 0.001f) {
            float tm = (1.0f - smoothstep(trail_f - px_aa / bw, trail_f + px_aa / bw, t_x))
                     * smoothstep(fill_f - px_aa / bw, fill_f + px_aa / bw, t_x);
            out = pm_over(pm(in.halo_lin.rgb, inside * tm * in.halo_lin.a), out);
        }

        if (fill_f > 0.001f) {
            float fm = 1.0f - smoothstep(fill_f - px_aa / bw, fill_f + px_aa / bw, t_x);
            /* Subtle vertical bevel sheen + bright leading edge glint */
            float sheen = mix(0.78f, 1.18f, saturate(0.5f - bp.y / max(half_b.y * 2.0f, 1.0f)));
            float tip = exp(-abs(t_x - fill_f) * bw * 0.35f) * 0.45f;
            float3 fc = in.col_lin.rgb * (sheen + pulse * 0.55f) + kSun * tip;
            out = pm_over(pm(fc, inside * fm * alpha_mul), out);
        }

        /* Etched division notches */
        if (notches >= 2.0f) {
            float seg = t_x * notches;
            float frac = abs(seg - round(seg));
            float dist_px = frac * (bw / notches);
            bool interior = (t_x > 0.06f && t_x < 0.94f);
            if (interior) {
                float na = (1.0f - smoothstep(0.35f, 0.35f + px_aa, dist_px)) * inside * 0.65f * alpha_mul;
                out = pm_over(pm(kUmber, na), out);
            }
        }

        /* Fine burnished-bronze hairline border */
        float brd = (1.0f - smoothstep(0.0f, 0.75f + px_aa, abs(d_bar))) * brd_a * alpha_mul;
        float3 bc = mix(kBronze, kGold, 0.35f + pulse * 0.5f);
        out = pm_over(pm(bc, brd), out);

        /* Optional boss stagger underline (radiant warm gold, zero cyan!) */
        if (stag_f > 0.001f) {
            float sy = bp.y - (half_b.y + 3.2f);
            float sm = (1.0f - smoothstep(0.6f, 0.6f + px_aa, abs(sy)))
                     * (1.0f - smoothstep(stag_f - px_aa / bw, stag_f + px_aa / bw, t_x))
                     * step(0.0f, t_x);
            out = pm_over(pm(kSun, sm * 0.92f * alpha_mul), out);
        }
        return out;
    }

    if (kind == HUD_Q_DIAMOND) {
        uint shape = uint(in.params.x + 0.5f);
        float stroke = max(in.params.y, 0.8f);
        float fill_k = saturate(in.params.z);
        float glow   = max(in.params.w, 0.0f);
        float r = min(sz.x, sz.y) * 0.36f;

        float d = 1e4f;
        if (shape == HUD_SHAPE_DIAMOND) {
            d = sd_diamond(p_vpx, r);
        } else if (shape == HUD_SHAPE_DOUBLE_RING) {
            float d1 = abs(length(p_vpx) - r) - stroke * 0.55f;
            float d2 = abs(length(p_vpx) - r * 0.56f) - stroke * 0.45f;
            float d3 = length(p_vpx) - r * 0.18f;
            d = min(min(d1, d2), d3);
        } else if (shape == HUD_SHAPE_STAR4) {
            d = sd_star4(p_vpx, r * 1.15f);
        } else if (shape == HUD_SHAPE_TRI_UP) {
            d = sd_tri_up(p_vpx, r * 0.9f);
        } else if (shape == HUD_SHAPE_TRI_DOWN) {
            d = sd_tri_up(float2(p_vpx.x, -p_vpx.y), r * 0.9f);
        } else if (shape == HUD_SHAPE_DOT) {
            d = length(p_vpx) - r;
        } else {
            d = abs(length(p_vpx) - r) - stroke * 0.5f;
        }

        float4 out = float4(0.0f);
        float halo_a = (1.0f - smoothstep(-px_aa, 2.0f + px_aa, d)) * in.halo_lin.a;
        out = pm_over(pm(in.halo_lin.rgb, halo_a), out);
        if (glow > 0.01f) {
            float ga = exp(-max(d, 0.0f) / max(r * 0.55f, 1.0f)) * glow * 0.42f * in.col_lin.a;
            out = pm_over(pm(in.col_lin.rgb, ga), out);
        }
        float fa = (1.0f - smoothstep(-px_aa, px_aa, d)) * fill_k;
        float sa = (1.0f - smoothstep(stroke * 0.5f - px_aa, stroke * 0.5f + px_aa, abs(d)));
        float cov = (shape == HUD_SHAPE_DOUBLE_RING || shape == HUD_SHAPE_RING)
                  ? (1.0f - smoothstep(-px_aa, px_aa, d))
                  : max(fa, sa);
        return pm_over(pm(in.col_lin.rgb, cov * in.col_lin.a), out);
    }

    if (kind == HUD_Q_ARROW_SLOT) {
        uint aff    = uint(in.params.x + 0.5f);
        float cd    = saturate(in.params.y); /* 0 = ready, 1 = full cooldown */
        float act   = saturate(in.params.z); /* 0 = idle, 1 = active */
        uint sbits  = uint(in.params.w + 0.5f);
        bool unlocked  = (sbits & 1u) != 0u;
        bool low_focus = (sbits & 2u) != 0u;
        bool ready_fl  = (sbits & 4u) != 0u;

        float r = min(sz.x, sz.y) * 0.40f;
        float dd = sd_diamond(p_vpx, r);
        float inside = 1.0f - smoothstep(-px_aa, px_aa, dd);
        float alpha_mul = in.col_lin.a;

        /* Soft radial dark scrim & active warm aura */
        float4 out = pm(kUmber, (1.0f - smoothstep(-2.0f, 6.0f, dd)) * 0.56f * alpha_mul);
        if (act > 0.01f || ready_fl) {
            float aura = exp(-max(dd, 0.0f) * 0.22f) * (act * 0.28f + (ready_fl ? 0.35f : 0.0f));
            out = pm_over(pm(kGold, aura * alpha_mul), out);
        }
        out = pm_over(pm(kUmber, inside * (unlocked ? 0.62f : 0.42f) * alpha_mul), out);

        /* Subtle warm tint wash inside active slot */
        if (unlocked && act > 0.01f) {
            out = pm_over(pm(in.col_lin.rgb, inside * 0.14f * act * alpha_mul), out);
        }

        /* Vector icon (or tiny etched padlock when locked) */
        float2 ip = p_vpx / max(r * 0.62f, 1.0f);
        float iaa = px_aa / max(r * 0.62f, 1.0f);
        if (unlocked) {
            float id = sd_affinity_icon(aff, ip);
            float ih = 1.0f - smoothstep(0.0f, 0.12f + iaa, id);
            float ic = 1.0f - smoothstep(-iaa, iaa, id);
            float3 icol = mix(in.col_lin.rgb, kSun, act * 0.22f + (ready_fl ? 0.45f : 0.0f));
            float dim = (cd > 0.01f) ? 0.42f : (low_focus ? 0.58f : mix(0.84f, 1.0f, act));
            out = pm_over(pm(kUmber, ih * 0.78f * alpha_mul), out);
            out = pm_over(pm(icol, ic * dim * alpha_mul), out);
        } else {
            float ld = sd_padlock(ip * 1.15f);
            float lc = 1.0f - smoothstep(-iaa, iaa, ld);
            out = pm_over(pm(kAsh, lc * 0.62f * alpha_mul), out);
        }

        /* Clockwise radial cooldown sweep from 12 o'clock */
        if (unlocked && cd > 0.002f) {
            float ang = atan2(p_vpx.x, -p_vpx.y); /* 0 at top, +CW */
            float frac = (ang < 0.0f) ? (ang + 6.2831853f) : ang;
            frac *= (1.0f / 6.2831853f);
            float sweep = 1.0f - smoothstep(cd - 0.012f, cd + 0.012f, frac);
            out = pm_over(pm(kUmber, inside * sweep * 0.68f * alpha_mul), out);
            /* Crisp sweeping leading-edge needle */
            float edge = exp(-abs(frac - cd) * 90.0f) * inside * step(2.0f, length(p_vpx));
            out = pm_over(pm(kGold, edge * 0.75f * alpha_mul), out);
        }

        /* Diamond frame (dashed when locked, double radiant gold when active) */
        float frame_w = mix(1.05f, 1.65f, act);
        float fa = 1.0f - smoothstep(frame_w * 0.5f - px_aa, frame_w * 0.5f + px_aa, abs(dd));
        if (!unlocked) {
            float dash = smoothstep(-0.15f, 0.15f, sin(atan2(p_vpx.y, p_vpx.x) * 12.0f));
            out = pm_over(pm(kAsh, fa * dash * 0.55f * alpha_mul), out);
        } else {
            float3 fc = mix(kBronze, mix(kGold, kSun, 0.35f), act);
            out = pm_over(pm(fc, fa * mix(0.72f, 0.98f, act) * alpha_mul), out);
            if (act > 0.25f) {
                float dd2 = sd_diamond(p_vpx, r + 4.0f);
                float fa2 = 1.0f - smoothstep(0.45f - px_aa, 0.45f + px_aa, abs(dd2));
                out = pm_over(pm(kGold, fa2 * 0.65f * act * alpha_mul), out);
            }
        }
        return out;
    }

    if (kind == HUD_Q_RETICLE) {
        float draw_t  = saturate(in.params.x);
        float perf_t  = saturate(in.params.y);
        float focus_f = saturate(in.params.z);
        float hit_a   = saturate(in.params.w);
        float vlock   = saturate(in.uv_rect.x);
        float htier   = in.uv_rect.y;
        float r = length(p_vpx);
        float am = in.col_lin.a;

        float4 out = float4(0.0f);
        /* Center ivory dot + umber halo */
        float dot_d = r - 1.55f;
        out = pm_over(pm(kUmber, (1.0f - smoothstep(0.0f, 1.8f + px_aa, dot_d)) * 0.85f * am), out);
        out = pm_over(pm(in.col_lin.rgb, (1.0f - smoothstep(-px_aa, px_aa, dot_d)) * am), out);

        /* Twin 52-deg contracting draw brackets (r: 34 -> 11 px) */
        if (draw_t > 0.01f) {
            float br = mix(34.0f, 11.0f, 1.0f - pow(1.0f - draw_t, 3.0f));
            float ang = abs(atan2(p_vpx.y, abs(p_vpx.x)));
            float span = 0.454f; /* 26 deg half-angle = 52 deg */
            float arc_m = 1.0f - smoothstep(span - 0.05f, span + 0.05f, ang);
            float bd = abs(r - br);
            float ba = smoothstep(0.0f, 0.15f, draw_t) * am;
            out = pm_over(pm(kUmber, (1.0f - smoothstep(0.8f, 2.4f + px_aa, bd)) * arc_m * 0.82f * ba), out);
            float3 bc = mix(in.col_lin.rgb, kSun, perf_t);
            out = pm_over(pm(bc, (1.0f - smoothstep(0.55f, 0.55f + px_aa, bd)) * arc_m * ba), out);
        }

        /* Left subtle dawn-gold Focus crescent (when drawing & focus < 1) */
        if (draw_t > 0.05f && focus_f < 0.995f && p_vpx.x < 0.0f) {
            float ang = atan2(-p_vpx.y, -p_vpx.x); /* -pi/2 bottom .. +pi/2 top */
            float t = (ang + 0.72f) / 1.44f;
            if (t >= 0.0f && t <= 1.0f) {
                float cd = abs(r - 40.0f);
                float cm = (1.0f - smoothstep(0.65f, 0.65f + px_aa, cd)) * (1.0f - smoothstep(focus_f - 0.02f, focus_f + 0.02f, t));
                out = pm_over(pm(kGold, cm * 0.68f * am), out);
            }
        }

        /* Perfect Draw 4-pt sunfire glint */
        if (perf_t > 0.05f) {
            float gd = sd_star4(p_vpx, mix(7.0f, 15.0f, perf_t));
            float ga = (1.0f - smoothstep(-px_aa, px_aa + 0.8f, gd)) * perf_t * am;
            out = pm_over(pm(kSun, ga), out);
        }

        /* Vortex-lock 45-deg diamond */
        if (vlock > 0.05f) {
            float vd = abs(sd_diamond(p_vpx, 22.0f));
            float va = (1.0f - smoothstep(0.6f, 0.6f + px_aa, vd)) * vlock * am;
            out = pm_over(pm(kGold, va), out);
        }

        /* Crisp X hitmarker */
        if (hit_a > 0.01f) {
            float2 q = abs(p_vpx);
            float hd = sd_segment(q, float2(5.5f, 5.5f), float2(12.5f, 12.5f));
            float3 hc = (htier >= 1.5f) ? kSun : ((htier >= 0.5f) ? kGold : in.col_lin.rgb);
            out = pm_over(pm(kUmber, (1.0f - smoothstep(0.9f, 2.3f + px_aa, hd)) * hit_a * 0.82f), out);
            out = pm_over(pm(hc, (1.0f - smoothstep(0.65f, 0.65f + px_aa, hd)) * hit_a), out);
        }
        return out;
    }

    if (kind == HUD_Q_DMG_ARC) {
        float dir   = in.params.x;
        float span  = max(in.params.y, 0.1f);
        float r_in  = in.params.z;
        float r_out = max(in.params.w, r_in + 0.05f);
        float2 q = (uv - 0.5f) * 2.0f;
        float r = length(q);
        float rm = smoothstep(r_in, r_out, r);
        float ang = atan2(q.x, -q.y);
        float da = abs(atan2(sin(ang - dir), cos(ang - dir)));
        float am = (span >= 3.10f) ? 1.0f : (1.0f - smoothstep(span * 0.25f, span, da));
        return pm(in.col_lin.rgb, rm * am * in.col_lin.a);
    }

    /* HUD_Q_MENU_ROW: delicate gold diamond + fading hairline underline (NO box!) */
    {
        float hov = saturate(max(in.params.x, in.params.y));
        if (hov <= 0.002f) return float4(0.0f);
        float fade_x = smoothstep(0.0f, 0.08f, uv.x) * (1.0f - smoothstep(0.35f, 1.0f, uv.x));
        float wash = fade_x * (1.0f - abs(uv.y - 0.5f) * 1.6f);
        float4 out = pm(kGold, max(wash, 0.0f) * 0.11f * hov * in.col_lin.a);

        /* Fading bottom hairline */
        float uy = abs((uv.y - 0.90f) * sz.y);
        float ul = (1.0f - smoothstep(0.45f, 0.45f + px_aa, uy)) * fade_x * 0.78f * hov;
        out = pm_over(pm(kGold, ul * in.col_lin.a), out);

        /* Left indicator diamond */
        float2 dp = float2(uv.x * sz.x - 10.0f, (uv.y - 0.5f) * sz.y);
        float dd = sd_diamond(dp, mix(2.5f, 4.5f, hov));
        float dh = 1.0f - smoothstep(0.0f, 2.0f + px_aa, dd);
        float df = 1.0f - smoothstep(-px_aa, px_aa, dd);
        out = pm_over(pm(kUmber, dh * 0.85f * hov * in.col_lin.a), out);
        out = pm_over(pm(kSun, df * hov * in.col_lin.a), out);
        return out;
    }
}