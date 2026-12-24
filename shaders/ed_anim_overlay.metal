/*
 * bow Wave 8 — Post-Tonemap Native-Retina Animation Overlay Shaders (MSL 3.2)
 *
 * Renders inside bow.P8.composite onto BGRA8Unorm_sRGB with a single memoryless
 * Depth32Float scratch buffer (Clear 1.0 / DontCare) and premultiplied blending
 * (src = One, dst = OneMinusSourceAlpha).
 *
 * Passes:
 *   1. Fresnel Onion-Skin Ghosts (2-subpass Less/W -> Equal/no-W, [[invariant]])
 *   2. Perceptual Turbo/Viridis Weight-Paint Heatmap + Conformal 3D Brush Ring
 *      & X-Mirror Ring (2-subpass Less/W -> Equal/no-W, [[invariant]])
 *   3. Speed-Colored 3D Motion Arcs (AA screen-space ribbon, soft-occluded vs
 *      _depthTex with dashing) + Per-Frame Spacing Ticks & Keyframe Dots
 *   4. Crisp X-Ray Octahedral / Tapered-Capsule Bones + Joint Spheres
 *      (2-subpass Less/W -> Equal/no-W, [[invariant]], zero self-stacking!)
 *      + Local Bone Axes & Disconnected Parent Links
 *
 * Zero 3-lane buffer structs. All sRGB 0xAARRGGBB tokens are converted ONCE via
 * exact IEC 61966-2-1 sRGB -> linear before premultiplied output.
 */

#include <metal_stdlib>
using namespace metal;

#include "ed_anim_abi.h"

/* -------------------------------------------------------------------------- */
/* 1. Private GPU Buffer Structs (Zero 3-Lane Vectors, 16 B Aligned)          */
/* -------------------------------------------------------------------------- */

struct EdOvSkinnedVert32 { /* 32 B — matches SkinnedVert32C in creature_pack.h */
    half4  pos_ao;
    short2 nrm_oct;
    uchar4 color_rgba;
    uchar4 joints;
    uchar4 weights;
    uchar4 meta;
    uint   pad;
};
static_assert(sizeof(EdOvSkinnedVert32) == 32, "EdOvSkinnedVert32");

struct EdOvWeightVert { /* 48 B — live authoring LOD0 vertex for heatmap */
    float4 pos_w;     /* xyz = bind-model pos (m), w = active_bone weight [0,1] */
    float4 nrm_drop;  /* xyz = bind-model unit normal, w = dropped_w [0,1] */
    uchar4 joints;
    uchar4 weights;
    uint   pad0;
    uint   pad1;
};
static_assert(sizeof(EdOvWeightVert) == 48, "EdOvWeightVert");

struct EdOvBoneVert { /* 32 B — unit octahedral / tapered-capsule / sphere vert */
    float4 pos_t;     /* xyz = local unit pos, w = t along bone [0,1] */
    float4 nrm_e;     /* xyz = local unit normal, w = edge_flag (1=facet, 0=smooth) */
};
static_assert(sizeof(EdOvBoneVert) == 32, "EdOvBoneVert");

struct EdOvLineGpu { /* 32 B — local axis tick or disconnected parent link */
    float4 a;         /* xyz = world start, w = width_pt */
    float4 b;         /* xyz = world end,   w = as_type<float>(sRGB 0xAARRGGBB) */
};
static_assert(sizeof(EdOvLineGpu) == 32, "EdOvLineGpu");

struct EdOvWeightDraw { /* 32 B — hero transform for live weight heatmap */
    float4 hero_pos_s; /* xyz = world pos, w = uniform scale */
    float  yaw_rad;
    uint   bone_count;
    uint   pad0;
    uint   pad1;
};
static_assert(sizeof(EdOvWeightDraw) == 32, "EdOvWeightDraw");

struct EdOvFragFlags { /* 16 B */
    uint has_depth;
    uint is_capsule;
    uint show_ticks;
    uint pad0;
};
static_assert(sizeof(EdOvFragFlags) == 16, "EdOvFragFlags");

/* -------------------------------------------------------------------------- */
/* 2. Color, Math & Skinning Helpers                                          */
/* -------------------------------------------------------------------------- */

inline float ed_srgb_ch_to_lin(float c) {
    c = clamp(c, 0.0f, 1.0f);
    return (c <= 0.04045f) ? (c * (1.0f / 12.92f))
                           : pow((c + 0.055f) * (1.0f / 1.055f), 2.4f);
}

inline float4 ed_unpack_argb_lin(uint argb) {
    float a = float((argb >> 24u) & 0xFFu) * (1.0f / 255.0f);
    float r = float((argb >> 16u) & 0xFFu) * (1.0f / 255.0f);
    float g = float((argb >>  8u) & 0xFFu) * (1.0f / 255.0f);
    float b = float((argb >>  0u) & 0xFFu) * (1.0f / 255.0f);
    return float4(ed_srgb_ch_to_lin(r), ed_srgb_ch_to_lin(g), ed_srgb_ch_to_lin(b), a);
}

inline float4 ed_premul(float3 lin_rgb, float a) {
    float ca = clamp(a, 0.0f, 1.0f);
    return float4(lin_rgb * ca, ca);
}

inline float4x4 ed_load_m4(constant const float *m) {
    return float4x4(
        float4(m[0],  m[1],  m[2],  m[3]),
        float4(m[4],  m[5],  m[6],  m[7]),
        float4(m[8],  m[9],  m[10], m[11]),
        float4(m[12], m[13], m[14], m[15])
    );
}

inline float3 ed_safe_norm(float3 v, float3 fb) {
    float l2 = dot(v, v);
    return (l2 > 1e-12f) ? (v * rsqrt(l2)) : fb;
}

inline float3 ed_rot_yaw(float3 p, float yaw) {
    float cy = cos(yaw);
    float sy = sin(yaw);
    /* Matches horde_yaw_pitch_mat(yaw, 0): col0=(cy,0,-sy), col2=(sy,0,cy). */
    return float3(cy * p.x + sy * p.z, p.y, -sy * p.x + cy * p.z);
}

inline float3 ed_quat_rot(float4 q, float3 v) {
    float3 t = 2.0f * cross(q.xyz, v);
    return v + q.w * t + cross(q.xyz, t);
}

inline float3 ed_unpack_oct(short2 e) {
    float2 f = clamp(float2(e) * (1.0f / 32767.0f), float2(-1.0f), float2(1.0f));
    float3 n = float3(f.x, f.y, 1.0f - abs(f.x) - abs(f.y));
    float t = max(-n.z, 0.0f);
    n.x += (n.x >= 0.0f) ? -t : t;
    n.y += (n.y >= 0.0f) ? -t : t;
    return ed_safe_norm(n, float3(0.0f, 1.0f, 0.0f));
}

inline void ed_skin_lbs(float3 bind_p, float3 bind_n,
                        uchar4 joints, uchar4 weights,
                        device const float4 *mats, uint base_mat, uint bone_count,
                        bool fast_2bone,
                        thread float3 &out_p, thread float3 &out_n) {
    if (bone_count == 0u) {
        out_p = bind_p;
        out_n = bind_n;
        return;
    }
    uint max_j = bone_count - 1u;
    float4 r0 = float4(0.0f);
    float4 r1 = float4(0.0f);
    float4 r2 = float4(0.0f);

    if (fast_2bone) {
        float w0r = float(weights.x);
        float w1r = float(weights.y);
        float inv = 1.0f / max(w0r + w1r, 1.0f);
        uint m0 = (base_mat + min(uint(joints.x), max_j)) * 3u;
        float w0 = w0r * inv;
        r0 = mats[m0 + 0u] * w0;
        r1 = mats[m0 + 1u] * w0;
        r2 = mats[m0 + 2u] * w0;
        if (w1r > 0.0f) {
            uint m1 = (base_mat + min(uint(joints.y), max_j)) * 3u;
            float w1 = w1r * inv;
            r0 += mats[m1 + 0u] * w1;
            r1 += mats[m1 + 1u] * w1;
            r2 += mats[m1 + 2u] * w1;
        }
    } else {
        float4 wf = float4(weights) * (1.0f / 255.0f);
        float ws = wf.x + wf.y + wf.z + wf.w;
        if (ws <= 1e-5f) {
            out_p = bind_p;
            out_n = bind_n;
            return;
        }
        wf *= (1.0f / ws);
        uint4 ji = min(uint4(joints), uint4(max_j));
        for (uint k = 0u; k < 4u; ++k) {
            float wk = wf[k];
            if (wk <= 0.0f) continue;
            uint mk = (base_mat + ji[k]) * 3u;
            r0 += mats[mk + 0u] * wk;
            r1 += mats[mk + 1u] * wk;
            r2 += mats[mk + 2u] * wk;
        }
    }
    float4 bp = float4(bind_p, 1.0f);
    out_p = float3(dot(r0, bp), dot(r1, bp), dot(r2, bp));
    out_n = ed_safe_norm(float3(dot(r0.xyz, bind_n),
                                dot(r1.xyz, bind_n),
                                dot(r2.xyz, bind_n)),
                         float3(0.0f, 1.0f, 0.0f));
}

inline bool ed_is_occluded(float2 frag_xy, float z_ndc,
                           constant EdOverlayFrame &frame,
                           depth2d<float, access::read> depth_tex,
                           uint has_depth, float bias) {
    if (has_depth == 0u) return false;
    uint tw = depth_tex.get_width();
    uint th = depth_tex.get_height();
    if (tw == 0u || th == 0u) return false;
    float2 uv = clamp(frag_xy * float2(frame.vp_px[2], frame.vp_px[3]),
                      float2(0.0f), float2(0.999999f));
    uint2 coord = uint2(min(uint(uv.x * float(tw)), tw - 1u),
                        min(uint(uv.y * float(th)), th - 1u));
    float d_buf = depth_tex.read(coord);
    float scene_ndc = ed_depth_to_ndc(d_buf);
    if (scene_ndc < 0.0f) return false;
    return z_ndc > (scene_ndc + bias);
}

/* Google Turbo perceptual colormap (sRGB, Mikhailov 2019), x in [0, 1]. */
inline float3 ed_turbo_srgb(float x) {
    x = clamp(x, 0.0f, 1.0f);
    const float4 kRed   = float4(0.13572138f,  4.61539260f, -42.66032258f,  132.13108234f);
    const float4 kGreen = float4(0.09140261f,  2.19418839f,   4.84296658f,  -14.18503333f);
    const float4 kBlue  = float4(0.10667330f, 12.64194608f, -60.58204836f,  110.36276771f);
    const float2 kRed2  = float2(-152.94239396f,  59.28637943f);
    const float2 kGrn2  = float2(   4.27729857f,   2.82956604f);
    const float2 kBlu2  = float2( -89.90310912f,  27.34824973f);
    float4 v4 = float4(1.0f, x, x * x, x * x * x);
    float2 v2 = v4.zw * v4.z;
    return clamp(float3(dot(v4, kRed)   + dot(v2, kRed2),
                        dot(v4, kGreen) + dot(v2, kGrn2),
                        dot(v4, kBlue)  + dot(v2, kBlu2)),
                 float3(0.0f), float3(1.0f));
}

/* Viridis perceptual colormap (sRGB, 5-stop smooth fit), x in [0, 1]. */
inline float3 ed_viridis_srgb(float x) {
    x = clamp(x, 0.0f, 1.0f);
    const float3 c0 = float3(0.267f, 0.005f, 0.329f);
    const float3 c1 = float3(0.230f, 0.322f, 0.546f);
    const float3 c2 = float3(0.128f, 0.567f, 0.551f);
    const float3 c3 = float3(0.369f, 0.789f, 0.383f);
    const float3 c4 = float3(0.993f, 0.906f, 0.144f);
    float s = x * 4.0f;
    if (s < 1.0f) return mix(c0, c1, s);
    if (s < 2.0f) return mix(c1, c2, s - 1.0f);
    if (s < 3.0f) return mix(c2, c3, s - 2.0f);
    return mix(c3, c4, s - 3.0f);
}

/* 5-stop velocity ramp in linear RGB (u in [0, 1]). */
inline float3 ed_vel_ramp_lin(float u) {
    float s = clamp(u, 0.0f, 1.0f) * 4.0f;
    float3 c0 = ed_unpack_argb_lin(ED_COL_VEL_0).rgb;
    float3 c1 = ed_unpack_argb_lin(ED_COL_VEL_1).rgb;
    float3 c2 = ed_unpack_argb_lin(ED_COL_VEL_2).rgb;
    float3 c3 = ed_unpack_argb_lin(ED_COL_VEL_3).rgb;
    float3 c4 = ed_unpack_argb_lin(ED_COL_VEL_4).rgb;
    if (s < 1.0f) return mix(c0, c1, s);
    if (s < 2.0f) return mix(c1, c2, s - 1.0f);
    if (s < 3.0f) return mix(c2, c3, s - 2.0f);
    return mix(c3, c4, s - 3.0f);
}

/* -------------------------------------------------------------------------- */
/* 3. Pass 1: Fresnel Onion-Skin Ghosts (2-Subpass [[invariant]])             */
/* -------------------------------------------------------------------------- */

struct EdGhostVOut {
    float4 pos [[position, invariant]];
    float4 world_p; /* xyz = world pos, w = emissive (solid) or 1 */
    float4 world_n; /* xyz = world nrm, w = >0.5 solid (1 + rough), 0 ghost */
    float4 tint_a;  /* ghost: tint+alpha; solid: linear albedo + ao */
};

vertex EdGhostVOut ed_ov_ghost_vs(
    uint vid [[vertex_id]],
    constant EdOverlayFrame        &frame     [[buffer(0)]],
    device const EdOvSkinnedVert32 *verts     [[buffer(1)]],
    device const float4            *bat_mats  [[buffer(2)]],
    constant EdGhostInstGpu        &ghost     [[buffer(3)]],
    constant uint                  &bone_cnt  [[buffer(4)]]
) {
    EdOvSkinnedVert32 v = verts[vid];
    float3 bp = float3(v.pos_ao.xyz);
    float3 bn = ed_unpack_oct(v.nrm_oct);
    float3 sp, sn;
    ed_skin_lbs(bp, bn, v.joints, v.weights, bat_mats, ghost.bat_mat_off,
                bone_cnt, false, sp, sn);

    float sc = max(ghost.root_off[3], 0.001f);
    float3 wp = float3(ghost.root_off[0], ghost.root_off[1], ghost.root_off[2])
              + ed_rot_yaw(sp * sc, ghost.yaw_rad);
    float3 wn = ed_safe_norm(ed_rot_yaw(sn, ghost.yaw_rad), float3(0.0f, 1.0f, 0.0f));

    float4x4 vp = ed_load_m4(frame.view_proj);
    EdGhostVOut o;
    o.pos = vp * float4(wp, 1.0f);
    if ((ghost.flags & (1u << 7u)) != 0u) {
        float3 alb = float3(
            ed_srgb_ch_to_lin(float(v.color_rgba.r) * (1.0f / 255.0f)),
            ed_srgb_ch_to_lin(float(v.color_rgba.g) * (1.0f / 255.0f)),
            ed_srgb_ch_to_lin(float(v.color_rgba.b) * (1.0f / 255.0f)));
        float rough = clamp(float(v.color_rgba.a) * (1.0f / 255.0f), 0.08f, 0.98f);
        float ao    = clamp(float(v.pos_ao.w), 0.15f, 1.0f);
        float emi   = float(v.meta.z) * (1.0f / 255.0f);
        o.world_p = float4(wp, emi);
        o.world_n = float4(wn, 1.0f + rough);
        o.tint_a  = float4(alb, ao);
    } else {
        o.world_p = float4(wp, 1.0f);
        o.world_n = float4(wn, 0.0f);
        o.tint_a  = float4(ghost.tint_a[0], ghost.tint_a[1], ghost.tint_a[2], ghost.tint_a[3]);
    }
    return o;
}

fragment float4 ed_ov_ghost_fs(
    EdGhostVOut in [[stage_in]],
    constant EdOverlayFrame &frame [[buffer(0)]]
) {
    float3 N = ed_safe_norm(in.world_n.xyz, float3(0.0f, 1.0f, 0.0f));
    float3 V = ed_safe_norm(float3(frame.cam_pos[0], frame.cam_pos[1], frame.cam_pos[2])
                            - in.world_p.xyz, float3(0.0f, 0.0f, 1.0f));
    if (in.world_n.w > 0.5f) {
        /* 3-point studio-lit solid hero mesh (live-skinned via cur_mats). */
        if (dot(N, V) < 0.0f) N = -N;
        float rough = clamp(in.world_n.w - 1.0f, 0.08f, 0.98f);
        float ao    = clamp(in.tint_a.a, 0.15f, 1.0f);
        float emi   = max(in.world_p.w, 0.0f);
        float3 alb  = in.tint_a.rgb;

        float3 Lkey = normalize(float3(0.55f, 0.72f, 0.42f));
        float3 Lrim = normalize(float3(-0.62f, 0.48f, -0.62f));
        float3 H    = normalize(Lkey + V);
        float ndl   = max(dot(N, Lkey), 0.0f);
        float wrap  = clamp((dot(N, Lkey) + 0.35f) * (1.0f / 1.35f), 0.0f, 1.0f);
        float ndh   = max(dot(N, H), 0.0f);
        float ndv   = clamp(dot(N, V), 0.0f, 1.0f);
        float shin  = mix(64.0f, 6.0f, rough);
        float spec  = pow(ndh, shin) * (1.0f - 0.72f * rough) * ndl;
        float rim   = pow(1.0f - ndv, 2.8f) * (0.35f + 0.65f * max(dot(N, Lrim), 0.0f));

        float3 hemi = mix(float3(0.14f, 0.13f, 0.12f), float3(0.34f, 0.39f, 0.48f), N.y * 0.5f + 0.5f);
        float3 keyC = float3(1.55f, 1.40f, 1.18f);
        float3 lit  = alb * (hemi * (0.55f + 0.45f * ao) + keyC * mix(ndl, wrap, 0.25f) * (0.4f + 0.6f * ao))
                    + keyC * spec * 0.35f
                    + float3(0.55f, 0.66f, 0.85f) * rim * 0.28f
                    + alb * (emi * 2.8f);
        /* Soft filmic rolloff into linear [0, 1] for BGRA8Unorm_sRGB target. */
        float3 mapped = lit / (1.0f + lit * 0.42f);
        return float4(clamp(mapped, 0.0f, 1.0f), 1.0f);
    }
    float ndv = clamp(abs(dot(N, V)), 0.0f, 1.0f);
    float fpow = max(frame.params[2], 0.5f);
    float fres = pow(1.0f - ndv, fpow);

    /* Crisp silhouette Fresnel rim with delicate interior fill; zero self-stacking. */
    float3 col = in.tint_a.rgb * (0.65f + 0.85f * fres);
    float  a   = in.tint_a.a * (0.16f + 0.84f * fres);
    return ed_premul(col, a);
}

/* -------------------------------------------------------------------------- */
/* 4. Pass 2: Weight-Paint Heatmap + Conformal 3D Brush & X-Mirror Rings      */
/* -------------------------------------------------------------------------- */

struct EdWeightVOut {
    float4 pos [[position, invariant]];
    float4 world_p;   /* xyz = posed world pos, w = active_bone weight */
    float4 world_n;   /* xyz = posed world normal, w = dropped_w */
    float4 bind_p;    /* xyz = bind-model pos (for ED_SKIN_BF_BIND_RING), w = 1 */
};

vertex EdWeightVOut ed_ov_weight_vs(
    uint vid [[vertex_id]],
    constant EdOverlayFrame     &frame    [[buffer(0)]],
    device const EdOvWeightVert *verts    [[buffer(1)]],
    device const float4         *mats     [[buffer(2)]],
    constant EdOvWeightDraw     &draw     [[buffer(3)]],
    constant EdSkinBrushGpu     &brush    [[buffer(4)]]
) {
    EdOvWeightVert v = verts[vid];
    bool fast2 = (brush.flags & ED_SKIN_BF_FAST2BONE) != 0u;
    float3 sp, sn;
    ed_skin_lbs(v.pos_w.xyz, v.nrm_drop.xyz, v.joints, v.weights,
                mats, 0u, draw.bone_count, fast2, sp, sn);

    float sc = max(draw.hero_pos_s.w, 0.001f);
    float3 wp = draw.hero_pos_s.xyz + ed_rot_yaw(sp * sc, draw.yaw_rad);
    float3 wn = ed_safe_norm(ed_rot_yaw(sn, draw.yaw_rad), float3(0.0f, 1.0f, 0.0f));

    float4x4 vp = ed_load_m4(frame.view_proj);
    EdWeightVOut o;
    o.pos     = vp * float4(wp, 1.0f);
    o.world_p = float4(wp, v.pos_w.w);
    o.world_n = float4(wn, v.nrm_drop.w);
    o.bind_p  = float4(v.pos_w.xyz, 1.0f);
    return o;
}

fragment float4 ed_ov_weight_fs(
    EdWeightVOut in [[stage_in]],
    constant EdOverlayFrame &frame [[buffer(0)]],
    constant EdSkinBrushGpu &brush [[buffer(1)]]
) {
    float w = clamp(in.world_p.w, 0.0f, 1.0f);
    float dropped = clamp(in.world_n.w, 0.0f, 1.0f);

    /* Exact 0 (w < 1/255) = crisp dark slate (no sRGB washout!). */
    float3 base_lin;
    if (w < ED_WEIGHT_ZERO_EPS) {
        base_lin = float3(ed_srgb_ch_to_lin(ED_WEIGHT_ZERO_R * 2.2f),
                          ed_srgb_ch_to_lin(ED_WEIGHT_ZERO_G * 2.2f),
                          ed_srgb_ch_to_lin(ED_WEIGHT_ZERO_B * 2.2f));
    } else {
        float3 srgb = ((brush.flags & ED_SKIN_BF_VIRIDIS) != 0u)
                          ? ed_viridis_srgb(w)
                          : ed_turbo_srgb(w);
        base_lin = float3(ed_srgb_ch_to_lin(srgb.r),
                          ed_srgb_ch_to_lin(srgb.g),
                          ed_srgb_ch_to_lin(srgb.b));
    }

    /* Optional iso-weight contour hairlines every 0.1 (stronger at 0.5). */
    if ((brush.flags & ED_SKIN_BF_CONTOURS) != 0u && w >= ED_WEIGHT_ZERO_EPS) {
        float fw = max(fwidth(w), 1e-4f);
        float d10 = abs(fract(w * 10.0f + 0.5f) - 0.5f) / (fw * 10.0f);
        float c10 = 1.0f - smoothstep(0.6f, 1.5f, d10);
        float d50 = abs(w - 0.5f) / fw;
        float c50 = 1.0f - smoothstep(0.8f, 1.8f, d50);
        base_lin = mix(base_lin, base_lin * 0.28f, c10 * 0.45f);
        base_lin = mix(base_lin, float3(0.95f), c50 * 0.55f);
    }

    /* Optional >4-bone dropped-weight magenta warning stripes. */
    if ((brush.flags & ED_SKIN_BF_WARN_DROP5) != 0u && dropped > ED_WEIGHT_DROP_WARN) {
        float stripe = step(0.5f, fract((in.pos.x + in.pos.y) * 0.08f));
        float3 mag = ed_unpack_argb_lin(ED_COL_WEIGHT_DROP_WARN).rgb;
        base_lin = mix(base_lin, mag, stripe * 0.72f);
    }

    /* Soft studio shading so 3D form reads cleanly across all weights. */
    float3 N = ed_safe_norm(in.world_n.xyz, float3(0.0f, 1.0f, 0.0f));
    float3 V = ed_safe_norm(float3(frame.cam_pos[0], frame.cam_pos[1], frame.cam_pos[2])
                            - in.world_p.xyz, float3(0.0f, 0.0f, 1.0f));
    float3 L = normalize(float3(0.42f, 0.78f, 0.46f));
    float ndl = clamp(dot(N, L), 0.0f, 1.0f);
    float hemi = 0.5f + 0.5f * N.y;
    float rim = pow(1.0f - clamp(abs(dot(N, V)), 0.0f, 1.0f), 3.0f);
    float shade = 0.40f + 0.48f * ndl + 0.16f * hemi;
    float3 col = base_lin * shade + float3(0.18f, 0.22f, 0.30f) * rim * 0.45f;

    /* Conformal 3D brush ring (primary = gold/white, inner = falloff). */
    float3 rp = ((brush.flags & ED_SKIN_BF_BIND_RING) != 0u) ? in.bind_p.xyz : in.world_p.xyz;
    float r_out = brush.hit_pos_r[3];
    float alpha = clamp(brush.opacity > 0.0f ? brush.opacity : 0.94f, 0.05f, 1.0f);
    if (r_out > 1e-4f) {
        float3 hc = float3(brush.hit_pos_r[0], brush.hit_pos_r[1], brush.hit_pos_r[2]);
        float d = length(rp - hc);
        float fw = max(fwidth(d), r_out * 0.008f);
        float ring_o = 1.0f - smoothstep(fw * 0.9f, fw * 2.1f, abs(d - r_out));
        float r_in = r_out * clamp(brush.falloff, 0.0f, 0.98f);
        float ring_i = (r_in > 1e-4f)
                           ? (1.0f - smoothstep(fw * 0.6f, fw * 1.6f, abs(d - r_in)))
                           : 0.0f;
        float inside = 1.0f - smoothstep(r_out - fw, r_out + fw, d);
        float3 gold = ed_unpack_argb_lin(ED_COL_BONE_SEL).rgb;
        col = mix(col, float3(1.0f), inside * 0.08f * clamp(brush.strength, 0.15f, 1.0f));
        col = mix(col, float3(0.95f), ring_i * 0.55f);
        col = mix(col, gold * 1.15f, ring_o * 0.95f);
        alpha = max(alpha, max(ring_o, ring_i * 0.7f));
    }

    /* Conformal X-mirror ring (dashed cyan). */
    float mr_out = brush.mir_pos_r[3];
    if ((brush.flags & ED_SKIN_BF_MIRROR) != 0u && mr_out > 1e-4f) {
        float3 mc = float3(brush.mir_pos_r[0], brush.mir_pos_r[1], brush.mir_pos_r[2]);
        float3 dv = rp - mc;
        float d = length(dv);
        float fw = max(fwidth(d), mr_out * 0.008f);
        float ang = atan2(dv.y, dv.z + 1e-5f);
        float dash = smoothstep(0.30f, 0.45f, fract(ang * (12.0f / 6.2831853f)));
        float ring_m = (1.0f - smoothstep(fw * 0.85f, fw * 2.0f, abs(d - mr_out)))
                     * (0.35f + 0.65f * dash);
        float3 cyan = ed_unpack_argb_lin(ED_COL_BONE_PIN).rgb;
        col = mix(col, cyan * 1.1f, ring_m * 0.92f);
        alpha = max(alpha, ring_m * 0.92f);
    }

    return ed_premul(col, alpha);
}

/* -------------------------------------------------------------------------- */
/* 5. Pass 3: Speed-Colored 3D Motion Arcs + Spacing Ticks & Keyframe Dots    */
/* -------------------------------------------------------------------------- */

struct EdArcSegVOut {
    float4 pos [[position]];
    float  v_edge;   /* [-1, +1] across ribbon */
    float  speed_u;  /* [0, 1] */
    float  arc_len;  /* cumulative meters */
    float  z_ndc;
    float  half_px;
    uint   flags [[flat]];
};

vertex EdArcSegVOut ed_ov_arc_seg_vs(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    constant EdOverlayFrame     &frame   [[buffer(0)]],
    device const EdArcSampleGpu *samples [[buffer(1)]]
) {
    EdArcSegVOut o;
    EdArcSampleGpu s0 = samples[iid];
    EdArcSampleGpu s1 = samples[iid + 1u];

    if ((s0.flags & ED_ARC_F_BREAK) != 0u || s0.bone_idx != s1.bone_idx) {
        o.pos = float4(0.0f, 0.0f, 2.0f, 1.0f);
        o.v_edge = 0.0f; o.speed_u = 0.0f; o.arc_len = 0.0f;
        o.z_ndc = 1.0f; o.half_px = 1.0f; o.flags = ED_ARC_F_BREAK;
        return o;
    }

    float4x4 vp = ed_load_m4(frame.view_proj);
    float4 c0 = vp * float4(s0.pos_u[0], s0.pos_u[1], s0.pos_u[2], 1.0f);
    float4 c1 = vp * float4(s1.pos_u[0], s1.pos_u[1], s1.pos_u[2], 1.0f);
    if (c0.w <= 1e-4f || c1.w <= 1e-4f) {
        o.pos = float4(0.0f, 0.0f, 2.0f, 1.0f);
        o.v_edge = 0.0f; o.speed_u = 0.0f; o.arc_len = 0.0f;
        o.z_ndc = 1.0f; o.half_px = 1.0f; o.flags = ED_ARC_F_BREAK;
        return o;
    }

    float2 vp_sz = float2(frame.vp_px[0], frame.vp_px[1]);
    float2 n0 = c0.xy / c0.w;
    float2 n1 = c1.xy / c1.w;
    float2 dpx = (n1 - n0) * (vp_sz * 0.5f);
    float len_px = length(dpx);
    float2 dir = (len_px > 1e-4f) ? (dpx / len_px) : float2(1.0f, 0.0f);
    float2 perp = float2(-dir.y, dir.x);

    float dpr = max(frame.params[0], 1.0f);
    float w_pt = max(frame.arc_width_pt, 1.0f);
    float half_px = 0.5f * w_pt * dpr + 1.25f; /* +AA fringe */

    /* Triangle strip of 4 verts: (0,1) at s0, (2,3) at s1. */
    uint end_i = (vid >= 2u) ? 1u : 0u;
    float side = ((vid & 1u) == 0u) ? -1.0f : 1.0f;
    float4 cc = (end_i == 0u) ? c0 : c1;
    float2 off_ndc = (perp * (side * half_px)) * (2.0f / max(vp_sz, float2(1.0f)));
    cc.xy += off_ndc * cc.w;

    o.pos     = cc;
    o.v_edge  = side;
    o.speed_u = (end_i == 0u) ? s0.pos_u[3] : s1.pos_u[3];
    o.arc_len = (end_i == 0u) ? s0.arc_len_m : s1.arc_len_m;
    o.z_ndc   = clamp(cc.z / cc.w, 0.0f, 1.0f);
    o.half_px = half_px;
    o.flags   = uint(s0.flags);
    return o;
}

fragment float4 ed_ov_arc_seg_fs(
    EdArcSegVOut in [[stage_in]],
    constant EdOverlayFrame      &frame     [[buffer(0)]],
    constant EdOvFragFlags       &ff        [[buffer(1)]],
    depth2d<float, access::read>  depth_tex [[texture(0)]]
) {
    if ((in.flags & ED_ARC_F_BREAK) != 0u) return float4(0.0f);
    float dist_px = abs(in.v_edge) * in.half_px;
    float core_px = max(in.half_px - 1.25f, 0.5f);
    float aa = 1.0f - smoothstep(core_px - 0.6f, core_px + 0.9f, dist_px);
    if (aa <= 0.002f) return float4(0.0f);

    float3 col = ed_vel_ramp_lin(in.speed_u);
    /* Subtle dark outer edge for contrast against bright golden-hour sky. */
    float rim = smoothstep(core_px * 0.55f, core_px, dist_px);
    col = mix(col, col * 0.25f, rim * 0.35f);

    float a = 0.92f * aa;
    if ((in.flags & ED_ARC_F_PRE_DRAG) != 0u) {
        col = float3(0.55f, 0.60f, 0.70f);
        a *= 0.35f;
    }
    if (ed_is_occluded(in.pos.xy, in.z_ndc, frame, depth_tex, ff.has_depth, 2e-4f)) {
        float dash = step(0.42f, fract(in.arc_len * 18.0f));
        a *= (0.12f + 0.24f * dash);
    }
    return ed_premul(col, a);
}

struct EdArcDotVOut {
    float4 pos [[position]];
    float2 uv;       /* [-1, +1] */
    float  speed_u;
    float  z_ndc;
    float  rad_px;
    uint   flags [[flat]];
    uint   key_kind [[flat]];
};

vertex EdArcDotVOut ed_ov_arc_dot_vs(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    constant EdOverlayFrame     &frame   [[buffer(0)]],
    device const EdArcSampleGpu *samples [[buffer(1)]],
    constant EdOvFragFlags      &ff      [[buffer(2)]]
) {
    EdArcDotVOut o;
    EdArcSampleGpu s = samples[iid];
    bool is_key = (s.flags & ED_ARC_F_KEY) != 0u;
    bool is_cur = (s.flags & ED_ARC_F_CUR) != 0u;
    bool is_int = (s.flags & ED_ARC_F_INT_FRAME) != 0u && (ff.show_ticks != 0u);
    if (!is_key && !is_cur && !is_int) {
        o.pos = float4(0.0f, 0.0f, 2.0f, 1.0f);
        o.uv = float2(0.0f); o.speed_u = 0.0f; o.z_ndc = 1.0f;
        o.rad_px = 1.0f; o.flags = 0u; o.key_kind = 0u;
        return o;
    }

    float4x4 vp = ed_load_m4(frame.view_proj);
    float4 cc = vp * float4(s.pos_u[0], s.pos_u[1], s.pos_u[2], 1.0f);
    if (cc.w <= 1e-4f) {
        o.pos = float4(0.0f, 0.0f, 2.0f, 1.0f);
        o.uv = float2(0.0f); o.speed_u = 0.0f; o.z_ndc = 1.0f;
        o.rad_px = 1.0f; o.flags = 0u; o.key_kind = 0u;
        return o;
    }

    float dpr = max(frame.params[0], 1.0f);
    float r_pt = 2.4f;
    if (is_key) r_pt = ((s.flags & (ED_ARC_F_HOV | ED_ARC_F_SEL)) != 0u) ? 7.2f : 5.4f;
    if (is_cur) r_pt = max(r_pt, 6.4f);
    float rad_px = r_pt * dpr + 1.5f;

    float2 corner = float2(((vid & 1u) == 0u) ? -1.0f : 1.0f,
                           (vid < 2u) ? -1.0f : 1.0f);
    float2 vp_sz = max(float2(frame.vp_px[0], frame.vp_px[1]), float2(1.0f));
    cc.xy += (corner * rad_px * (2.0f / vp_sz)) * cc.w;

    o.pos      = cc;
    o.uv       = corner;
    o.speed_u  = s.pos_u[3];
    o.z_ndc    = clamp(cc.z / cc.w, 0.0f, 1.0f);
    o.rad_px   = rad_px;
    o.flags    = uint(s.flags);
    o.key_kind = uint(s.key_kind);
    return o;
}

fragment float4 ed_ov_arc_dot_fs(
    EdArcDotVOut in [[stage_in]],
    constant EdOverlayFrame      &frame     [[buffer(0)]],
    constant EdOvFragFlags       &ff        [[buffer(1)]],
    depth2d<float, access::read>  depth_tex [[texture(0)]]
) {
    if (in.flags == 0u) return float4(0.0f);
    float2 p = in.uv * in.rad_px;
    float r = max(in.rad_px - 1.5f, 1.0f);
    bool is_key = (in.flags & ED_ARC_F_KEY) != 0u;
    bool is_cur = (in.flags & ED_ARC_F_CUR) != 0u;
    bool is_hot = (in.flags & (ED_ARC_F_HOV | ED_ARC_F_SEL)) != 0u;

    float3 col = float3(1.0f);
    float a = 0.0f;

    if (is_key) {
        /* Semantic SDF: 0=diamond, 1=hollow diamond, 2=ringed diamond, 3=square */
        float sd = (in.key_kind == 3u)
                       ? (max(abs(p.x), abs(p.y)) - r * 0.72f)
                       : ((abs(p.x) + abs(p.y)) * 0.70710678f - r * 0.72f);
        float outer = 1.0f - smoothstep(-0.6f, 0.8f, sd);
        float fill  = 1.0f - smoothstep(-2.2f, -1.0f, sd);
        float3 kcol = is_hot ? float3(1.0f) : ed_unpack_argb_lin(ED_COL_GOLD).rgb;
        if (in.key_kind == 1u) {
            /* Breakdown: hollow cyan-tinted diamond */
            kcol = ed_unpack_argb_lin(ED_COL_BONE_PIN).rgb;
            float hole = 1.0f - smoothstep(-4.0f, -2.8f, sd);
            col = mix(float3(0.02f), kcol, fill);
            col = mix(col, float3(0.02f, 0.025f, 0.035f), hole);
        } else if (in.key_kind == 2u) {
            /* Extreme: bright ringed diamond */
            float core = 1.0f - smoothstep(-4.0f, -2.8f, sd);
            col = mix(float3(0.02f), kcol, fill);
            col = mix(col, float3(1.0f), core);
        } else {
            col = mix(float3(0.02f), kcol, fill);
        }
        a = outer * 0.98f;
    } else if (is_cur) {
        float d = length(p);
        float ring = 1.0f - smoothstep(0.6f, 1.8f, abs(d - r * 0.78f));
        float halo = 1.0f - smoothstep(1.6f, 3.0f, abs(d - r * 0.78f));
        col = mix(float3(0.02f), float3(1.0f), ring);
        a = halo * 0.95f;
    } else {
        /* Per-frame spacing tick dot. */
        float d = length(p) - r * 0.65f;
        float outer = 1.0f - smoothstep(-0.5f, 0.8f, d);
        float inner = 1.0f - smoothstep(-1.6f, -0.5f, d);
        col = mix(float3(0.02f), mix(ed_vel_ramp_lin(in.speed_u), float3(1.0f), 0.55f), inner);
        a = outer * 0.88f;
    }

    if (ed_is_occluded(in.pos.xy, in.z_ndc, frame, depth_tex, ff.has_depth, 2e-4f)) {
        a *= 0.42f;
    }
    return ed_premul(col, a);
}

/* -------------------------------------------------------------------------- */
/* 6. Pass 4: Crisp X-Ray Octahedral / Capsule Bones & Joint Spheres          */
/* -------------------------------------------------------------------------- */

struct EdBoneVOut {
    float4 pos [[position, invariant]];
    float4 world_p;    /* xyz, w = z_ndc */
    float4 world_n;    /* xyz, w = is_joint (0=bone, 1=joint) */
    float4 color_lin [[flat]];
    uint   flags [[flat]];
    float  t_along;
};

inline void ed_bone_basis(float3 h, float3 t, float4 q,
                          thread float3 &ax_x, thread float3 &ax_y, thread float3 &ax_z,
                          thread float &len) {
    float3 d = t - h;
    len = length(d);
    ax_y = (len > 1e-5f) ? (d / len) : ed_safe_norm(ed_quat_rot(q, float3(0, 1, 0)), float3(0, 1, 0));
    float3 ref_z = ed_quat_rot(q, float3(0.0f, 0.0f, 1.0f));
    if (abs(dot(ref_z, ax_y)) > 0.96f) {
        ref_z = ed_quat_rot(q, float3(1.0f, 0.0f, 0.0f));
    }
    if (abs(dot(ref_z, ax_y)) > 0.96f) {
        ref_z = (abs(ax_y.x) < 0.8f) ? float3(1.0f, 0.0f, 0.0f) : float3(0.0f, 0.0f, 1.0f);
    }
    ax_x = ed_safe_norm(cross(ax_y, ref_z), float3(1.0f, 0.0f, 0.0f));
    ax_z = ed_safe_norm(cross(ax_x, ax_y), float3(0.0f, 0.0f, 1.0f));
}

vertex EdBoneVOut ed_ov_bone_vs(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    constant EdOverlayFrame    &frame [[buffer(0)]],
    device const EdOvBoneVert  *verts [[buffer(1)]],
    device const EdBoneInstGpu *bones [[buffer(2)]],
    constant EdOvFragFlags     &ff    [[buffer(3)]]
) {
    EdBoneInstGpu b = bones[iid];
    EdBoneVOut o;
    if ((b.flags & ED_BONE_GF_HIDDEN) != 0u) {
        o.pos = float4(0.0f, 0.0f, 2.0f, 1.0f);
        o.world_p = float4(0.0f); o.world_n = float4(0, 1, 0, 0);
        o.color_lin = float4(0.0f); o.flags = b.flags; o.t_along = 0.0f;
        return o;
    }

    float3 h = float3(b.head_r[0], b.head_r[1], b.head_r[2]);
    float3 t = float3(b.tail_r[0], b.tail_r[1], b.tail_r[2]);
    float4 q = float4(b.rot_q[0], b.rot_q[1], b.rot_q[2], b.rot_q[3]);
    float3 ax, ay, az;
    float len = 0.0f;
    ed_bone_basis(h, t, q, ax, ay, az, len);
    float draw_len = max(len, 0.02f);

    EdOvBoneVert v = verts[vid];
    float rh = max(b.head_r[3], 0.006f);
    float rt = max(b.tail_r[3], 0.004f);
    float3 lp = v.pos_t.xyz;
    float3 ln = v.nrm_e.xyz;
    float3 wp, wn;

    if (ff.is_capsule != 0u) {
        /* v.pos_t.w = 0 on head cap, 0..1 on shaft, 1 on tail cap;
         * v.pos_t.y encodes cap axial offset in [-1, 1] * radius. */
        float u = clamp(v.pos_t.w, 0.0f, 1.0f);
        float rad = mix(rh, rt, u);
        float3 center = h + ay * (u * draw_len);
        wp = center + (ax * lp.x + ay * lp.y + az * lp.z) * rad;
        wn = ed_safe_norm(ax * ln.x + ay * ln.y + az * ln.z, ay);
    } else {
        /* Octahedral bone: lp.y in [0, 1] along bone, lp.xz in [-1, 1] scaled by rh. */
        float rad = clamp(rh, 0.006f, draw_len * 0.42f);
        wp = h + ax * (lp.x * rad) + ay * (lp.y * draw_len) + az * (lp.z * rad);
        /* Inverse-transpose scaling for crisp flat facet normals. */
        float3 sn = float3(ln.x / rad, ln.y / draw_len, ln.z / rad);
        wn = ed_safe_norm(ax * sn.x + ay * sn.y + az * sn.z, ay);
    }

    float4x4 vp = ed_load_m4(frame.view_proj);
    float4 cc = vp * float4(wp, 1.0f);
    o.pos       = cc;
    o.world_p   = float4(wp, (cc.w > 1e-4f) ? clamp(cc.z / cc.w, 0.0f, 1.0f) : 1.0f);
    o.world_n   = float4(wn, 0.0f);
    o.color_lin = ed_unpack_argb_lin(b.color_rgba8);
    o.flags     = b.flags;
    o.t_along   = v.pos_t.w;
    return o;
}

vertex EdBoneVOut ed_ov_joint_vs(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    constant EdOverlayFrame    &frame [[buffer(0)]],
    device const EdOvBoneVert  *verts [[buffer(1)]],
    device const EdBoneInstGpu *bones [[buffer(2)]]
) {
    /* Even instance = head sphere, odd instance = tail sphere (smaller). */
    uint bi = iid >> 1u;
    bool is_tail = (iid & 1u) != 0u;
    EdBoneInstGpu b = bones[bi];
    EdBoneVOut o;
    if ((b.flags & ED_BONE_GF_HIDDEN) != 0u) {
        o.pos = float4(0.0f, 0.0f, 2.0f, 1.0f);
        o.world_p = float4(0.0f); o.world_n = float4(0, 1, 0, 1);
        o.color_lin = float4(0.0f); o.flags = b.flags; o.t_along = 0.0f;
        return o;
    }

    float3 c = is_tail ? float3(b.tail_r[0], b.tail_r[1], b.tail_r[2])
                       : float3(b.head_r[0], b.head_r[1], b.head_r[2]);
    float base_r = is_tail ? (b.tail_r[3] * 0.42f) : (b.head_r[3] * 0.56f);
    float rad = clamp(base_r, 0.0045f, 0.09f);
    if ((b.flags & ED_BONE_GF_PINNED) != 0u && !is_tail) rad *= 1.35f;

    EdOvBoneVert v = verts[vid];
    float3 wp = c + v.pos_t.xyz * rad;
    float3 wn = ed_safe_norm(v.nrm_e.xyz, float3(0.0f, 1.0f, 0.0f));

    float4x4 vp = ed_load_m4(frame.view_proj);
    float4 cc = vp * float4(wp, 1.0f);
    o.pos       = cc;
    o.world_p   = float4(wp, (cc.w > 1e-4f) ? clamp(cc.z / cc.w, 0.0f, 1.0f) : 1.0f);
    o.world_n   = float4(wn, 1.0f);
    o.color_lin = ed_unpack_argb_lin(b.color_rgba8);
    o.flags     = b.flags;
    o.t_along   = is_tail ? 1.0f : 0.0f;
    return o;
}

fragment float4 ed_ov_bone_fs(
    EdBoneVOut in [[stage_in]],
    constant EdOverlayFrame      &frame     [[buffer(0)]],
    constant EdOvFragFlags       &ff        [[buffer(1)]],
    depth2d<float, access::read>  depth_tex [[texture(0)]]
) {
    float3 N = ed_safe_norm(in.world_n.xyz, float3(0.0f, 1.0f, 0.0f));
    float3 V = ed_safe_norm(float3(frame.cam_pos[0], frame.cam_pos[1], frame.cam_pos[2])
                            - in.world_p.xyz, float3(0.0f, 0.0f, 1.0f));
    float3 L1 = normalize(V * 0.65f + float3(0.35f, 0.72f, 0.25f));
    float3 L2 = normalize(float3(-0.55f, -0.35f, -0.45f));

    float ndv = clamp(abs(dot(N, V)), 0.0f, 1.0f);
    float key = clamp(dot(N, L1), 0.0f, 1.0f);
    float fill = clamp(dot(N, L2), 0.0f, 1.0f) * 0.22f;
    float spec = pow(clamp(dot(N, normalize(L1 + V)), 0.0f, 1.0f), 28.0f) * 0.30f;
    float rim = pow(1.0f - ndv, 2.6f);

    float3 base = in.color_lin.rgb;
    if (in.world_n.w > 0.5f) {
        /* Slightly brighter joint spheres for crisp articulation. */
        base = mix(base, float3(1.0f), 0.18f);
    }

    float3 col = base * (0.34f + 0.62f * key + fill) + float3(spec);

    /* Crisp dark silhouette outline; gold/amber/white accent on active/pinned/hover. */
    bool is_hov = (in.flags & ED_BONE_GF_HOV) != 0u;
    bool is_sel = (in.flags & (ED_BONE_GF_SEL | ED_BONE_GF_ACTIVE)) != 0u;
    bool is_pin = (in.flags & ED_BONE_GF_PINNED) != 0u;
    if (is_hov) {
        col = mix(col, float3(1.0f), rim * 0.85f);
    } else if (is_pin) {
        float3 amber = ed_unpack_argb_lin(ED_COL_GOLD).rgb;
        col = mix(col, amber * 1.2f, rim * 0.78f);
    } else if (is_sel) {
        col = mix(col, float3(1.0f, 0.96f, 0.82f), rim * 0.65f);
    } else {
        col = mix(col, float3(0.02f, 0.025f, 0.035f), rim * 0.62f);
    }

    /* Subtle facet-normal discontinuity highlight for octahedral sharpness. */
    if (in.world_n.w < 0.5f && ff.is_capsule == 0u) {
        float dn = length(fwidth(N));
        float ridge = smoothstep(0.25f, 0.85f, dn);
        float3 rcol = (is_sel || is_hov) ? float3(1.0f) : float3(0.03f, 0.04f, 0.06f);
        col = mix(col, rcol, ridge * 0.45f);
    }

    float a = clamp(frame.bone_alpha > 0.0f ? frame.bone_alpha : 0.88f, 0.05f, 1.0f);
    if ((in.flags & ED_BONE_GF_LOCKED) != 0u) a *= 0.65f;

    bool occ = ed_is_occluded(in.pos.xy, in.world_p.w, frame, depth_tex, ff.has_depth, 3e-4f);
    if (occ) {
        if ((frame.flags & ED_OVF_XRAY_HARD) != 0u) {
            a *= 0.86f;
        } else {
            /* Soft-occluded X-ray ghost: clean rim, never hides creature form. */
            a *= (is_sel || is_hov) ? 0.68f : 0.44f;
            col = mix(col, base * 1.15f, rim * 0.45f);
        }
    }
    return ed_premul(col, a);
}

/* -------------------------------------------------------------------------- */
/* 7. Thin AA Screen-Space Lines (Bone Axes & Disconnected Parent Links)      */
/* -------------------------------------------------------------------------- */

struct EdLineVOut {
    float4 pos [[position]];
    float4 col_lin [[flat]];
    float  v_edge;
    float  half_px;
};

vertex EdLineVOut ed_ov_line_vs(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    constant EdOverlayFrame   &frame [[buffer(0)]],
    device const EdOvLineGpu  *lines [[buffer(1)]]
) {
    EdOvLineGpu ln = lines[iid];
    float4x4 vp = ed_load_m4(frame.view_proj);
    float4 c0 = vp * float4(ln.a.xyz, 1.0f);
    float4 c1 = vp * float4(ln.b.xyz, 1.0f);
    EdLineVOut o;
    if (c0.w <= 1e-4f || c1.w <= 1e-4f) {
        o.pos = float4(0.0f, 0.0f, 2.0f, 1.0f);
        o.col_lin = float4(0.0f); o.v_edge = 0.0f; o.half_px = 1.0f;
        return o;
    }
    float2 vp_sz = max(float2(frame.vp_px[0], frame.vp_px[1]), float2(1.0f));
    float2 dpx = (c1.xy / c1.w - c0.xy / c0.w) * (vp_sz * 0.5f);
    float l = length(dpx);
    float2 dir = (l > 1e-4f) ? (dpx / l) : float2(1.0f, 0.0f);
    float2 perp = float2(-dir.y, dir.x);
    float dpr = max(frame.params[0], 1.0f);
    float half_px = 0.5f * max(ln.a.w, 1.0f) * dpr + 1.0f;
    float side = ((vid & 1u) == 0u) ? -1.0f : 1.0f;
    float4 cc = (vid >= 2u) ? c1 : c0;
    cc.xy += (perp * (side * half_px) * (2.0f / vp_sz)) * cc.w;

    o.pos = cc;
    o.col_lin = ed_unpack_argb_lin(as_type<uint>(ln.b.w));
    o.v_edge = side;
    o.half_px = half_px;
    return o;
}

fragment float4 ed_ov_line_fs(EdLineVOut in [[stage_in]]) {
    float dist_px = abs(in.v_edge) * in.half_px;
    float core_px = max(in.half_px - 1.0f, 0.4f);
    float aa = 1.0f - smoothstep(core_px - 0.5f, core_px + 0.8f, dist_px);
    return ed_premul(in.col_lin.rgb, in.col_lin.a * aa);
}