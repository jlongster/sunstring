/*
 * bow Wave 8 — Immediate-Mode Metal 3.2 SDF UI Shader (`ed_ui.metal`)
 *
 * Single-shader, instanced-quad (4-vertex triangle strip) SDF batcher for
 * `bow.P8.composite` slice G+4 (native Retina, BGRA8Unorm_sRGB, Depth32Float
 * Always / write NO, premultiplied alpha: src=One, dst=OneMinusSourceAlpha).
 *
 * Contract rules:
 *   - Zero 3-lane vector types in any struct (and avoided in helpers).
 *   - Zero discard_fragment() (returns half4(0.0h) for TBDR/HSR cleanliness).
 *   - Zero isnan/isinf/isfinite (CPU validates and counts EdAudit.nan_verts).
 *   - All palette colors arrive as sRGB 0xAARRGGBB and are converted once via
 *     exact srgb_to_linear before premultiplied blending.
 *   - Per-primitive physical-pixel scissor `clip[4]` enables 1-4 draw calls
 *     for the entire editor frame (1 per non-empty EdUiLayer).
 */

#include <metal_stdlib>
#include "ed_anim_abi.h"

using namespace metal;

/* -------------------------------------------------------------------------- */
/* 1. Interpolants (zero 3-lane vectors)                                      */
/* -------------------------------------------------------------------------- */

struct EdUiVsOut {
    float4 pos        [[position]];
    float2 pos_pt;                  /* logical pt, top-left origin */
    float2 uv;                      /* GLYPH/IMAGE atlas uv, or local [0,1] */
    float4 rect       [[flat]];     /* prim.rect (pt) */
    float4 p          [[flat]];     /* prim.p */
    float4 clip_px    [[flat]];     /* (x0, y0, x1, y1) physical px */
    float4 col0_lin   [[flat]];     /* linear RGBA (straight alpha) */
    float4 col1_lin   [[flat]];     /* linear RGBA (straight alpha) */
    float2 bw_soft    [[flat]];     /* (border, soft) in pt */
    uint   kind_flags [[flat]];     /* kind | (flags << 16) */
    uint   aux        [[flat]];
};

/* -------------------------------------------------------------------------- */
/* 2. Exact sRGB <-> Linear & Color Helpers                                   */
/* -------------------------------------------------------------------------- */

static inline float ed_srgb_to_lin(float c) {
    float x = clamp(c, 0.0f, 1.0f);
    return (x <= 0.04045f) ? (x * (1.0f / 12.92f))
                           : pow((x + 0.055f) * (1.0f / 1.055f), 2.4f);
}

static inline float4 ed_unpack_argb_lin(uint argb) {
    float a = float((argb >> 24u) & 0xFFu) * (1.0f / 255.0f);
    float r = float((argb >> 16u) & 0xFFu) * (1.0f / 255.0f);
    float g = float((argb >>  8u) & 0xFFu) * (1.0f / 255.0f);
    float b = float((argb       ) & 0xFFu) * (1.0f / 255.0f);
    return float4(ed_srgb_to_lin(r), ed_srgb_to_lin(g), ed_srgb_to_lin(b), a);
}

static inline float4 ed_premul(float4 c) {
    return float4(c.x * c.w, c.y * c.w, c.z * c.w, c.w);
}

static inline float4 ed_over_pm(float4 src_pm, float4 dst_pm) {
    return src_pm + dst_pm * (1.0f - src_pm.w);
}

static inline float4 ed_hsv_to_lin_rgba(float h, float s, float v, float a) {
    float hh = fract(h) * 6.0f;
    float r = clamp(abs(hh - 3.0f) - 1.0f, 0.0f, 1.0f);
    float g = clamp(2.0f - abs(hh - 2.0f), 0.0f, 1.0f);
    float b = clamp(2.0f - abs(hh - 4.0f), 0.0f, 1.0f);
    r = v * mix(1.0f, r, s);
    g = v * mix(1.0f, g, s);
    b = v * mix(1.0f, b, s);
    return float4(ed_srgb_to_lin(r), ed_srgb_to_lin(g), ed_srgb_to_lin(b), a);
}

static inline float4 ed_checker_lin(float2 pos_pt, float cell_pt) {
    float2 c = floor(pos_pt / max(cell_pt, 1.0f));
    float parity = fmod(abs(c.x + c.y), 2.0f);
    /* Crisp dark-slate alpha checkerboard (linearized ~#282D38 / #15181F) */
    float4 a = float4(0.0212f, 0.0262f, 0.0395f, 1.0f);
    float4 b = float4(0.0075f, 0.0091f, 0.0137f, 1.0f);
    return (parity < 0.5f) ? a : b;
}

/* -------------------------------------------------------------------------- */
/* 3. Exact 2D SDFs & Analytic Gaussian Rounded-Box Shadow                    */
/* -------------------------------------------------------------------------- */

/* p relative to box center, b = half extents, r = (tl, tr, br, bl) */
static inline float ed_sd_round_box(float2 p, float2 b, float4 r) {
    float r_top = (p.x > 0.0f) ? r.y : r.x;
    float r_bot = (p.x > 0.0f) ? r.z : r.w;
    float rad = (p.y > 0.0f) ? r_bot : r_top;
    rad = clamp(rad, 0.0f, min(b.x, b.y));
    float2 q = abs(p) - b + float2(rad, rad);
    return min(max(q.x, q.y), 0.0f) + length(max(q, float2(0.0f, 0.0f))) - rad;
}

/* Exact 2D segment distance, returns (dist, t_clamped) */
static inline float2 ed_sd_segment(float2 p, float2 a, float2 b) {
    float2 pa = p - a;
    float2 ba = b - a;
    float denom = max(dot(ba, ba), 1e-8f);
    float h = clamp(dot(pa, ba) / denom, 0.0f, 1.0f);
    return float2(length(pa - ba * h), h);
}

/* Exact analytic quadratic Bezier SDF (Inigo Quilez) with collinear guard */
static inline float ed_sd_qbez(float2 pos, float2 A, float2 B, float2 C) {
    float2 a = B - A;
    float2 b = A - 2.0f * B + C;
    float2 c = a * 2.0f;
    float2 d = A - pos;

    float bb = dot(b, b);
    if (bb < 1e-6f) {
        return ed_sd_segment(pos, A, C).x;
    }

    float kk = 1.0f / bb;
    float kx = kk * dot(a, b);
    float ky = kk * (2.0f * dot(a, a) + dot(d, b)) * (1.0f / 3.0f);
    float kz = kk * dot(d, a);

    float p = ky - kx * kx;
    float p3 = p * p * p;
    float q = kx * (2.0f * kx * kx - 3.0f * ky) + kz;
    float h = q * q + 4.0f * p3;

    float res;
    if (h >= 0.0f) {
        float sh = sqrt(h);
        float2 x = (float2(sh, -sh) - float2(q, q)) * 0.5f;
        float2 uv = sign(x) * pow(max(abs(x), float2(1e-12f, 1e-12f)), float2(1.0f / 3.0f));
        float t = clamp(uv.x + uv.y - kx, 0.0f, 1.0f);
        float2 qv = d + (c + b * t) * t;
        res = dot(qv, qv);
    } else {
        float z = sqrt(max(-p, 0.0f));
        float denom = max(p * z * 2.0f, -1e30f);
        float arg = (abs(denom) > 1e-12f) ? clamp(q / denom, -1.0f, 1.0f) : 0.0f;
        float v = acos(arg) * (1.0f / 3.0f);
        float m = cos(v);
        float n = sin(v) * 1.73205081f;
        float t0 = clamp(( m + m) * z - kx, 0.0f, 1.0f);
        float t1 = clamp((-n - m) * z - kx, 0.0f, 1.0f);
        float t2 = clamp(( n - m) * z - kx, 0.0f, 1.0f);
        float2 q0 = d + (c + b * t0) * t0;
        float2 q1 = d + (c + b * t1) * t1;
        float2 q2 = d + (c + b * t2) * t2;
        res = min(dot(q0, q0), min(dot(q1, q1), dot(q2, q2)));
    }
    return sqrt(max(res, 0.0f));
}

/* Exact upward-pointing equilateral triangle SDF (top-left Y-down coords) */
static inline float ed_sd_tri_up(float2 p, float r) {
    const float k = 1.73205081f;
    float2 q = float2(abs(p.x), -p.y);
    q.x -= r;
    q.y += r / k;
    if (q.x + k * q.y > 0.0f) {
        q = float2(q.x - k * q.y, -k * q.x - q.y) * 0.5f;
    }
    q.x -= clamp(q.x, -2.0f * r, 0.0f);
    return -length(q) * sign(q.y);
}

/* Fast erf approximation (Evan Wallace) for Gaussian rounded-box shadow */
static inline float2 ed_erf2(float2 x) {
    float2 s = sign(x);
    float2 a = abs(x);
    float2 t = 1.0f + (0.278393f + (0.230389f + 0.078108f * (a * a)) * a) * a;
    t *= t;
    return s - s / (t * t);
}

static inline float ed_gaussian(float x, float sigma) {
    const float inv_sqrt_2pi = 0.39894228f;
    float u = x / sigma;
    return exp(-0.5f * u * u) * (inv_sqrt_2pi / sigma);
}

static inline float ed_rounded_box_shadow_x(float x, float y, float sigma, float corner, float2 half_sz) {
    float delta = min(half_sz.y - corner - abs(y), 0.0f);
    float curved = half_sz.x - corner + sqrt(max(0.0f, corner * corner - delta * delta));
    float2 integral = 0.5f + 0.5f * ed_erf2((float2(x, x) + float2(-curved, curved)) * (0.70710678f / sigma));
    return integral.y - integral.x;
}

static inline float ed_rounded_box_shadow(float2 lower, float2 upper, float2 pt, float sigma, float corner) {
    float2 center = (lower + upper) * 0.5f;
    float2 half_sz = max((upper - lower) * 0.5f, float2(0.0f, 0.0f));
    float2 p = pt - center;
    float s = max(sigma, 0.35f);
    float c = clamp(corner, 0.0f, min(half_sz.x, half_sz.y));

    /* Integrate vertical blur over 5-tap Gauss-like range along y */
    float low = p.y - half_sz.y;
    float high = p.y + half_sz.y;
    float start = clamp(-3.0f * s, low, high);
    float end = clamp(3.0f * s, low, high);
    if (end <= start) return 0.0f;

    float step_y = (end - start) * 0.25f;
    float y = start + step_y * 0.5f;
    float value = 0.0f;
    for (int i = 0; i < 4; ++i) {
        value += ed_rounded_box_shadow_x(p.x, p.y - y, s, c, half_sz) * ed_gaussian(y, s) * step_y;
        y += step_y;
    }
    return clamp(value, 0.0f, 1.0f);
}

/* -------------------------------------------------------------------------- */
/* 4. Vertex Shader                                                           */
/* -------------------------------------------------------------------------- */

vertex EdUiVsOut ed_ui_vs(
    uint vid                       [[vertex_id]],
    uint iid                       [[instance_id]],
    const device EdPrim *prims     [[buffer(0)]],
    constant EdUiFrameGpu &frame   [[buffer(1)]]
) {
    EdPrim pr = prims[iid];
    float w_pt    = max(frame.vp_pt[0], 1.0f);
    float h_pt    = max(frame.vp_pt[1], 1.0f);
    float inv_dpr = max(frame.vp_pt[3], 1e-4f);

    float4 clip_px = float4(float(pr.clip[0]), float(pr.clip[1]),
                            float(pr.clip[2]), float(pr.clip[3]));
    float4 clip_pt = clip_px * inv_dpr;

    /* Triangle-strip unit corner: (0,0), (1,0), (0,1), (1,1) */
    float2 corner = float2(float(vid & 1u), float((vid >> 1u) & 1u));

    float4 rect = float4(pr.rect[0], pr.rect[1], pr.rect[2], pr.rect[3]);
    float4 pv   = float4(pr.p[0], pr.p[1], pr.p[2], pr.p[3]);
    uint kind   = uint(pr.kind);
    uint flags  = uint(pr.flags);

    float2 pos_pt = float2(0.0f, 0.0f);
    float2 uv     = corner;
    bool   culled = (clip_px.z <= clip_px.x || clip_px.w <= clip_px.y);

    if (!culled) {
        if (kind == ED_PRIM_LINE) {
            float2 p0 = rect.xy;
            float2 p1 = rect.zw;
            float  hw = max(pr.border, inv_dpr) * 0.5f + max(inv_dpr, pr.soft) * 1.25f;
            float2 d  = p1 - p0;
            float  len = length(d);
            float2 dir = (len > 1e-5f) ? (d / len) : float2(1.0f, 0.0f);
            float2 nrm = float2(-dir.y, dir.x);

            /* Quick AABB reject against clip_pt */
            float2 bmin = min(p0, p1) - float2(hw, hw);
            float2 bmax = max(p0, p1) + float2(hw, hw);
            if (bmax.x <= clip_pt.x || bmin.x >= clip_pt.z ||
                bmax.y <= clip_pt.y || bmin.y >= clip_pt.w) {
                culled = true;
            } else {
                float along = mix(-hw, len + hw, corner.x);
                float across = mix(-hw, hw, corner.y);
                pos_pt = p0 + dir * along + nrm * across;
            }
        } else {
            float2 q0, q1;
            if (kind == ED_PRIM_SHADOW) {
                /* Optional packed i16 (dx, dy) in pt for raw ed_ui_draw_prim callers */
                if (pr.aux != 0u) {
                    short dx = short(pr.aux & 0xFFFFu);
                    short dy = short((pr.aux >> 16u) & 0xFFFFu);
                    rect.x += float(dx);
                    rect.y += float(dy);
                }
                float pad = ceil(max(pr.soft, 0.5f) * 3.0f + 1.0f);
                q0 = rect.xy - float2(pad, pad);
                q1 = rect.xy + rect.zw + float2(pad, pad);
            } else if (kind == ED_PRIM_QBEZ) {
                float2 p0 = rect.xy;
                float2 p1 = pv.xy;
                float2 p2 = rect.zw;
                float pad = max(pr.border, inv_dpr) * 0.5f + max(inv_dpr, pr.soft) * 1.5f;
                q0 = min(p0, min(p1, p2)) - float2(pad, pad);
                q1 = max(p0, max(p1, p2)) + float2(pad, pad);
            } else if (kind == ED_PRIM_GLYPH || kind == ED_PRIM_IMAGE) {
                q0 = rect.xy;
                q1 = rect.xy + rect.zw;
            } else {
                /* RECT, CIRCLE, DIAMOND, HSV */
                float pad = max(inv_dpr, pr.soft) * 1.25f;
                q0 = rect.xy - float2(pad, pad);
                q1 = rect.xy + rect.zw + float2(pad, pad);
            }

            /* Clamp axis-aligned quad to clip_pt to save TBDR fillrate */
            float2 c0 = max(q0, clip_pt.xy);
            float2 c1 = min(q1, clip_pt.zw);
            if (c1.x <= c0.x || c1.y <= c0.y) {
                culled = true;
            } else {
                pos_pt = mix(c0, c1, corner);
                if (kind == ED_PRIM_GLYPH || kind == ED_PRIM_IMAGE) {
                    float2 span = max(q1 - q0, float2(1e-5f, 1e-5f));
                    float2 t = (pos_pt - q0) / span;
                    uv = mix(pv.xy, pv.zw, t);
                } else {
                    float2 span = max(rect.zw, float2(1e-5f, 1e-5f));
                    uv = (pos_pt - rect.xy) / span;
                }
            }
        }
    }

    EdUiVsOut out;
    if (culled) {
        out.pos = float4(-2.0f, -2.0f, 0.0f, 1.0f);
    } else {
        float2 ndc = float2(pos_pt.x / w_pt * 2.0f - 1.0f,
                            1.0f - pos_pt.y / h_pt * 2.0f);
        out.pos = float4(ndc.x, ndc.y, 0.0f, 1.0f);
    }
    out.pos_pt     = pos_pt;
    out.uv         = uv;
    out.rect       = rect;
    out.p          = pv;
    out.clip_px    = clip_px;
    out.col0_lin   = ed_unpack_argb_lin(pr.col0);
    out.col1_lin   = ed_unpack_argb_lin(pr.col1);
    out.bw_soft    = float2(pr.border, pr.soft);
    out.kind_flags = kind | (flags << 16u);
    out.aux        = pr.aux;
    return out;
}

/* -------------------------------------------------------------------------- */
/* 5. Fragment Shader                                                         */
/* -------------------------------------------------------------------------- */

static inline half4 ed_sample_image_slot(
    uint slot,
    float2 uv,
    sampler s,
    texture2d<half> t0, texture2d<half> t1, texture2d<half> t2, texture2d<half> t3,
    texture2d<half> t4, texture2d<half> t5, texture2d<half> t6, texture2d<half> t7
) {
    switch (slot & 7u) {
        case 0u: return t0.sample(s, uv);
        case 1u: return t1.sample(s, uv);
        case 2u: return t2.sample(s, uv);
        case 3u: return t3.sample(s, uv);
        case 4u: return t4.sample(s, uv);
        case 5u: return t5.sample(s, uv);
        case 6u: return t6.sample(s, uv);
        default: return t7.sample(s, uv);
    }
}

static inline float4 ed_shade_sdf_shape(
    float d,
    float aa,
    float4 fill_lin,
    float4 border_lin,
    float border_w,
    uint flags,
    float2 pos_pt,
    float top_y_pt
) {
    float outer_cov = 1.0f - smoothstep(-0.5f * aa, 0.5f * aa, d);
    if (outer_cov <= 0.0f) return float4(0.0f);

    float4 c = float4(0.0f);
    if ((flags & ED_PF_HOLLOW) == 0u) {
        float4 f = ed_premul(fill_lin);
        if ((flags & ED_PF_CHECKER) != 0u) {
            c = ed_over_pm(f, ed_checker_lin(pos_pt, 4.0f));
        } else {
            c = f;
        }
    }

    if (border_w > 0.0f && border_lin.w > 0.0f) {
        float b_mask = smoothstep(-border_w - 0.5f * aa, -border_w + 0.5f * aa, d);
        float4 b_pm = ed_premul(border_lin) * b_mask;
        c = ed_over_pm(b_pm, c);
    }

    if ((flags & ED_PF_INNER_RIM) != 0u) {
        /* Subtle 1-px top inner specular highlight (Linear/Figma tactile edge) */
        float rim_y = pos_pt.y - (top_y_pt + border_w);
        float rim_band = (1.0f - smoothstep(0.0f, aa * 1.15f, abs(rim_y - 0.5f * aa)))
                       * (1.0f - smoothstep(-border_w - aa, -border_w, d));
        float rim_a = 0.075f * clamp(rim_band, 0.0f, 1.0f);
        c = ed_over_pm(float4(rim_a, rim_a, rim_a, rim_a), c);
    }

    return c * outer_cov;
}

fragment half4 ed_ui_fs(
    EdUiVsOut in                   [[stage_in]],
    constant EdUiFrameGpu &frame   [[buffer(1)]],
    texture2d<half> atlas          [[texture(0)]],
    texture2d<half> img0           [[texture(1)]],
    texture2d<half> img1           [[texture(2)]],
    texture2d<half> img2           [[texture(3)]],
    texture2d<half> img3           [[texture(4)]],
    texture2d<half> img4           [[texture(5)]],
    texture2d<half> img5           [[texture(6)]],
    texture2d<half> img6           [[texture(7)]],
    texture2d<half> img7           [[texture(8)]],
    sampler samp_linear            [[sampler(0)]]
) {
    /* Exact physical-pixel per-primitive scissor (no discard_fragment) */
    if (in.pos.x < in.clip_px.x || in.pos.x >= in.clip_px.z ||
        in.pos.y < in.clip_px.y || in.pos.y >= in.clip_px.w) {
        return half4(0.0h);
    }

    uint kind  = in.kind_flags & 0xFFFFu;
    uint flags = in.kind_flags >> 16u;
    float inv_dpr = max(frame.vp_pt[3], 1e-4f);
    float border  = in.bw_soft.x;
    float soft    = in.bw_soft.y;
    float aa      = max(inv_dpr, soft);

    if (kind == ED_PRIM_GLYPH) {
        half raw = atlas.sample(samp_linear, in.uv).r;
        if (raw <= 0.001h) return half4(0.0h);
        /* Linear-blend glyph gamma fix: prevents bloated white-on-dark text on sRGB RT */
        half fg_luma = clamp(half(in.col0_lin.x * 0.2126f +
                                  in.col0_lin.y * 0.7152f +
                                  in.col0_lin.z * 0.0722f), 0.0h, 1.0h);
        half gamma = mix(0.75h, 1.55h, fg_luma);
        half cov = pow(raw, gamma);
        half a = half(in.col0_lin.w) * cov;
        return half4(half(in.col0_lin.x) * a,
                     half(in.col0_lin.y) * a,
                     half(in.col0_lin.z) * a,
                     a);
    }

    if (kind == ED_PRIM_RECT) {
        float2 half_sz = max(in.rect.zw * 0.5f, float2(0.0f, 0.0f));
        float2 center  = in.rect.xy + half_sz;
        float  d       = ed_sd_round_box(in.pos_pt - center, half_sz, in.p);

        float4 fill = in.col0_lin;
        float4 bcol = in.col1_lin;
        if ((flags & ED_PF_GRAD_V) != 0u) {
            float t = clamp(in.uv.y, 0.0f, 1.0f);
            fill = mix(in.col0_lin, in.col1_lin, t);
            bcol = (in.aux != 0u) ? ed_unpack_argb_lin(in.aux) : float4(0.0f);
        } else if ((flags & ED_PF_GRAD_H) != 0u) {
            float t = clamp(in.uv.x, 0.0f, 1.0f);
            fill = mix(in.col0_lin, in.col1_lin, t);
            bcol = (in.aux != 0u) ? ed_unpack_argb_lin(in.aux) : float4(0.0f);
        }
        float4 c = ed_shade_sdf_shape(d, aa, fill, bcol, border, flags, in.pos_pt, in.rect.y);
        return half4(c);
    }

    if (kind == ED_PRIM_SHADOW) {
        float4 scol = (in.col0_lin.w > 0.0f) ? in.col0_lin : in.col1_lin;
        float a = ed_rounded_box_shadow(in.rect.xy, in.rect.xy + in.rect.zw,
                                        in.pos_pt, max(soft, 0.5f), in.p.x);
        float fa = scol.w * a;
        return half4(half(scol.x * fa), half(scol.y * fa), half(scol.z * fa), half(fa));
    }

    if (kind == ED_PRIM_LINE) {
        float2 p0 = in.rect.xy;
        float2 p1 = in.rect.zw;
        float2 dt = ed_sd_segment(in.pos_pt, p0, p1);
        float  hw = max(border, inv_dpr) * 0.5f;
        float  cov = 1.0f - smoothstep(-0.5f * aa, 0.5f * aa, dt.x - hw);
        if ((flags & ED_PF_DASHED) != 0u) {
            float2 ba = p1 - p0;
            float  len = max(length(ba), 1e-5f);
            float  along = dot(in.pos_pt - p0, ba / len);
            float  period = (in.p.x > 0.5f) ? in.p.x : 7.0f;
            float  duty   = (in.p.y > 0.05f && in.p.y < 0.95f) ? in.p.y : 0.55f;
            float  phase  = fract(along / period) * period;
            float  on_len = period * duty;
            float  dm = (1.0f - smoothstep(on_len - aa, on_len, phase))
                      * smoothstep(0.0f, aa, phase);
            cov *= dm;
        }
        float4 col = ((flags & ED_PF_GRAD_H) != 0u) ? mix(in.col0_lin, in.col1_lin, dt.y)
                                                    : in.col0_lin;
        return half4(ed_premul(col) * cov);
    }

    if (kind == ED_PRIM_QBEZ) {
        float d  = ed_sd_qbez(in.pos_pt, in.rect.xy, in.p.xy, in.rect.zw);
        float hw = max(border, inv_dpr) * 0.5f;
        float cov = 1.0f - smoothstep(-0.5f * aa, 0.5f * aa, d - hw);
        return half4(ed_premul(in.col0_lin) * cov);
    }

    if (kind == ED_PRIM_CIRCLE) {
        float2 half_sz = max(in.rect.zw * 0.5f, float2(0.0f, 0.0f));
        float2 center  = in.rect.xy + half_sz;
        float  rad     = min(half_sz.x, half_sz.y);
        float  d       = length(in.pos_pt - center) - rad;
        float4 c = ed_shade_sdf_shape(d, aa, in.col0_lin, in.col1_lin, border,
                                      flags, in.pos_pt, in.rect.y);
        return half4(c);
    }

    if (kind == ED_PRIM_DIAMOND) {
        float2 half_sz = max(in.rect.zw * 0.5f, float2(0.0f, 0.0f));
        float2 q       = in.pos_pt - (in.rect.xy + half_sz);
        float  rad     = max(min(half_sz.x, half_sz.y), 0.5f);
        uint   glyph   = in.aux & 0xFu;

        if (glyph == 3u) {
            /* ED_KG_STEPPED: crisp square */
            float d = ed_sd_round_box(q, float2(rad * 0.76f, rad * 0.76f), float4(0.9f));
            return half4(ed_shade_sdf_shape(d, aa, in.col0_lin, in.col1_lin, border,
                                            flags, in.pos_pt, in.rect.y));
        } else if (glyph == 4u) {
            /* ED_KG_BOUNCE: upward triangle */
            float d = ed_sd_tri_up(q + float2(0.0f, -rad * 0.12f), rad * 0.88f);
            return half4(ed_shade_sdf_shape(d, aa, in.col0_lin, in.col1_lin, border,
                                            flags, in.pos_pt, in.rect.y));
        } else if (glyph == 5u) {
            /* ED_KG_HOLD: compact horizontal bar */
            float d = ed_sd_round_box(q, float2(rad * 0.95f, rad * 0.34f), float4(rad * 0.30f));
            return half4(ed_shade_sdf_shape(d, aa, in.col0_lin, in.col1_lin, border,
                                            flags, in.pos_pt, in.rect.y));
        }

        /* Diamond SDF (45-deg rotated square) */
        float d = (abs(q.x) + abs(q.y) - rad) * 0.70710678f;
        uint  f = flags;
        float4 fill = in.col0_lin;
        float4 bcol = in.col1_lin;
        float  bw   = border;

        if (glyph == 1u) {
            /* ED_KG_BREAKDOWN: hollow diamond with dark interior */
            fill = float4(0.006f, 0.008f, 0.012f, 0.92f);
            if (bw <= 0.0f) { bw = 1.5f; bcol = in.col0_lin; }
        } else if (glyph == 6u) {
            /* ED_KG_LOOP_GHOST: dim ghost diamond */
            fill.w *= 0.25f;
            bcol.w *= 0.55f;
            if (bw <= 0.0f) { bw = 1.0f; bcol = float4(in.col0_lin.xyz, in.col0_lin.w * 0.55f); }
        }

        float4 c = ed_shade_sdf_shape(d, aa, fill, bcol, bw, f, in.pos_pt, in.rect.y);

        if (glyph == 2u) {
            /* ED_KG_EXTREME: ringed diamond (dark inset ring + bright center pip) */
            float d_ring = abs(d + rad * 0.34f) - max(inv_dpr * 0.75f, 0.55f);
            float r_cov = 1.0f - smoothstep(-0.5f * aa, 0.5f * aa, d_ring);
            float4 ring_pm = float4(0.0f, 0.0f, 0.0f, 0.78f * r_cov);
            c = ed_over_pm(ring_pm, c);
        }
        return half4(c);
    }

    if (kind == ED_PRIM_HSV) {
        float2 half_sz = max(in.rect.zw * 0.5f, float2(0.0f, 0.0f));
        float2 center  = in.rect.xy + half_sz;
        float  rad     = max(in.p.z, 0.0f);
        float  d       = ed_sd_round_box(in.pos_pt - center, half_sz, float4(rad));
        float2 t       = clamp(in.uv, float2(0.0f, 0.0f), float2(1.0f, 1.0f));
        int    mode    = int(in.p.y + 0.5f);

        float4 fill;
        uint   f = flags;
        if (mode == 0) {
            /* 2D SV square: x = S, y = 1 - V */
            fill = ed_hsv_to_lin_rgba(in.p.x, t.x, 1.0f - t.y, 1.0f);
        } else if (mode == 1) {
            /* 1D Hue rainbow bar */
            float hue = (in.rect.z >= in.rect.w) ? t.x : t.y;
            fill = ed_hsv_to_lin_rgba(hue, 1.0f, 1.0f, 1.0f);
        } else {
            /* 1D Alpha ramp over checkerboard */
            float a = (in.rect.z >= in.rect.w) ? t.x : (1.0f - t.y);
            fill = float4(in.col0_lin.x, in.col0_lin.y, in.col0_lin.z, a);
            f |= ED_PF_CHECKER;
        }
        float4 c = ed_shade_sdf_shape(d, aa, fill, in.col1_lin, border, f, in.pos_pt, in.rect.y);
        return half4(c);
    }

    if (kind == ED_PRIM_IMAGE) {
        half4 tex = ed_sample_image_slot(in.aux, in.uv, samp_linear,
                                         img0, img1, img2, img3, img4, img5, img6, img7);
        float4 col = float4(tex) * in.col0_lin;
        float4 pm  = ed_premul(col);
        if ((flags & ED_PF_CHECKER) != 0u) {
            pm = ed_over_pm(pm, ed_checker_lin(in.pos_pt, 4.0f));
        }
        if (soft > 0.0f || border > 0.0f) {
            float2 half_sz = max(in.rect.zw * 0.5f, float2(0.0f, 0.0f));
            float  d = ed_sd_round_box(in.pos_pt - (in.rect.xy + half_sz), half_sz, float4(soft));
            float  oc = 1.0f - smoothstep(-0.5f * inv_dpr, 0.5f * inv_dpr, d);
            if (border > 0.0f && in.col1_lin.w > 0.0f) {
                float bm = smoothstep(-border - 0.5f * inv_dpr, -border + 0.5f * inv_dpr, d);
                pm = ed_over_pm(ed_premul(in.col1_lin) * bm, pm);
            }
            pm *= oc;
        }
        return half4(pm);
    }

    return half4(0.0h);
}