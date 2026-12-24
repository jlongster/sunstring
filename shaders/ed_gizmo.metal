/*
 * bow Wave 8 — 3D Transform Gizmos, AA Debug Lines & Analytic Ground Grid (MSL 3.2)
 *
 * Renders post-tonemap at full native Retina inside `bow.P8.composite` onto
 * `MTLPixelFormatBGRA8Unorm_sRGB` (premultiplied alpha: src=One, dst=OneMinusSourceAlpha)
 * with scratch `Depth32Float` attachment (depthCompare=Always, depthWrite=NO):
 *   - Slice G+1 [0.10, 0.12]: debug lines, wireframe shapes, analytic ground grid
 *   - Slice G+3 [0.00, 0.02]: interactive Q/W/E/R transform gizmo handles
 *
 * Contract:
 *   - Includes `ed_anim_abi.h` (shared C23/MSL ABI).
 *   - ZERO 3-lane vector types in any struct (passes `tools/shader_abi_check.py`).
 *   - Soft occlusion reads `_depthTex` (internal 1080p-capped render_w x render_h),
 *     rejects d < 0.04 (viewmodel) and d >= 0.999999 (sky), remaps z_ndc = (d - 0.04) / 0.96,
 *     and compares against the true un-sliced world z_ndc (NOT viewport-sliced pos.z).
 *   - Compiles cleanly with 0 warnings under:
 *       -std=metal3.2 -mmacosx-version-min=15.0 -O3 -fpreserve-invariance -Wall -Wextra -Werror
 */

#include <metal_stdlib>
#include "ed_anim_abi.h"

using namespace metal;

/* -------------------------------------------------------------------------- */
/* 1. Shared GPU Structs (16 B-aligned, zero 3-lane vectors)                  */
/* -------------------------------------------------------------------------- */

struct ED_ALIGN16 EdGizmoVert { /* 48 B — matches ed_gizmo.m */
    float4 pos;   /* xyz = world pos, w = 1 */
    float4 nrm;   /* xyz = world normal (or billboard uv.xy, r_px), w = shade_mode */
    uint   col;   /* sRGB 0xAARRGGBB */
    uint   flags; /* ED_GPF_* */
    uint   pad0;
    uint   pad1;
};

struct ED_ALIGN16 EdGizmoPassParams { /* 16 B — push bytes at buffer(2) */
    uint  has_depth;
    float occ_alpha;  /* e.g. 0.28 for debug lines */
    float pad0;
    float pad1;
};

ED_SA(sizeof(EdGizmoVert) == 48 && ED_ALIGNOF(EdGizmoVert) == 16, "EdGizmoVert");
ED_SA(sizeof(EdGizmoPassParams) == 16 && ED_ALIGNOF(EdGizmoPassParams) == 16, "EdGizmoPassParams");

/* -------------------------------------------------------------------------- */
/* 2. Helpers: Matrix Load, Exact sRGB->Linear, Soft Depth Occlusion          */
/* -------------------------------------------------------------------------- */

static inline float4x4 ed_load_m4(constant const float *m) {
    return float4x4(
        float4(m[0],  m[1],  m[2],  m[3]),
        float4(m[4],  m[5],  m[6],  m[7]),
        float4(m[8],  m[9],  m[10], m[11]),
        float4(m[12], m[13], m[14], m[15])
    );
}

static inline float ed_srgb_to_lin(float c) {
    return (c <= 0.04045f) ? (c * (1.0f / 12.92f))
                           : powr((c + 0.055f) * (1.0f / 1.055f), 2.4f);
}

static inline float4 ed_unpack_argb_lin(uint argb) {
    const float inv255 = 1.0f / 255.0f;
    float a = float((argb >> 24u) & 0xFFu) * inv255;
    float r = float((argb >> 16u) & 0xFFu) * inv255;
    float g = float((argb >>  8u) & 0xFFu) * inv255;
    float b = float((argb       ) & 0xFFu) * inv255;
    return float4(ed_srgb_to_lin(r), ed_srgb_to_lin(g), ed_srgb_to_lin(b), a);
}

static inline float ed_linearize_z(float z_ndc, float near_z, float far_z) {
    float denom = max(far_z - z_ndc * (far_z - near_z), 1e-5f);
    return (near_z * far_z) / denom;
}

/* Returns occlusion factor in [0, 1]: 0 = visible (in front), 1 = occluded (behind scene). */
static inline float ed_sample_occlusion(
    float2                       frag_px,
    float                        frag_z_ndc,
    constant EdGizmoFrame       &frame,
    constant EdGizmoPassParams  &params,
    depth2d<float, access::read> depth_tex,
    float                        bias_scale
) {
    if (params.has_depth == 0u || is_null_texture(depth_tex)) {
        return 0.0f;
    }
    uint tw = depth_tex.get_width();
    uint th = depth_tex.get_height();
    if (tw == 0u || th == 0u) {
        return 0.0f;
    }
    float2 draw_sz = max(float2(frame.vp_px[0], frame.vp_px[1]), float2(1.0f));
    float2 uv = clamp(frag_px / draw_sz, float2(0.0f), float2(1.0f));
    float2 fc = uv * float2(float(tw), float(th));
    uint2 dc = uint2(
        min(uint(max(fc.x, 0.0f)), tw - 1u),
        min(uint(max(fc.y, 0.0f)), th - 1u)
    );
    float d_buf = depth_tex.read(dc);
    float scene_z = ed_depth_to_ndc(d_buf);
    if (scene_z < 0.0f) {
        /* Viewmodel (d < 0.04) or sky (d >= 0.999999): never occludes editor overlays. */
        return 0.0f;
    }
    float ortho_h = frame.vp_pt[3];
    if (ortho_h > 0.0f) {
        float bias = 0.0004f * bias_scale;
        return smoothstep(bias, bias * 4.0f, frag_z_ndc - scene_z);
    }
    float near_z = (frame.cam_pos[3] > 1e-4f) ? frame.cam_pos[3] : ED_NEAR_Z;
    float far_z  = ED_FAR_Z;
    float zf = ed_linearize_z(clamp(frag_z_ndc, 0.0f, 1.0f), near_z, far_z);
    float zs = ed_linearize_z(scene_z, near_z, far_z);
    float bias = max(0.015f, zs * 0.0025f) * bias_scale;
    float soft = max(0.04f,  zs * 0.0060f) * bias_scale;
    return smoothstep(bias, bias + soft, zf - zs);
}

/* -------------------------------------------------------------------------- */
/* 3. AA Screen-Space-Expanded 3D Lines (Instanced 4-vert Triangle Strip)     */
/* -------------------------------------------------------------------------- */

struct EdLineVarying {
    float4 pos       [[position]];
    float4 col;      /* linear RGBA (unpremultiplied) */
    float4 seg_px;   /* x = along_px (0..len_px), y = across_px, z = len_px, w = half_w_px */
    float2 z_dpr;    /* x = true world z_ndc, y = dpr */
    uint   flags     [[flat]];
    uint   pad0      [[flat]];
};

vertex EdLineVarying ed_gizmo_line_vs(
    uint                        vid    [[vertex_id]],
    uint                        iid    [[instance_id]],
    constant EdGizmoFrame      &frame  [[buffer(0)]],
    device const EdGizmoPrim   *prims  [[buffer(1)]]
) {
    EdLineVarying out;
    out.pos    = float4(0.0f, 0.0f, 0.0f, 0.0f);
    out.col    = float4(0.0f);
    out.seg_px = float4(0.0f);
    out.z_dpr  = float2(0.0f, 1.0f);
    out.flags  = 0u;
    out.pad0   = 0u;

    EdGizmoPrim p = prims[iid];
    float4x4 vp = ed_load_m4(frame.view_proj);
    float4 ca = vp * float4(p.a[0], p.a[1], p.a[2], 1.0f);
    float4 cb = vp * float4(p.b[0], p.b[1], p.b[2], 1.0f);

    /* Clip segment against Metal RH-ZO near plane (clip.z >= 0) and w >= eps. */
    const float w_eps = 1e-4f;
    float da = ca.z;
    float db = cb.z;
    if ((da < 0.0f && db < 0.0f) || (ca.w < w_eps && cb.w < w_eps)) {
        return out;
    }

    float ta = 0.0f;
    float tb = 1.0f;
    if (da < 0.0f) {
        float denom = db - da;
        if (fabs(denom) < 1e-7f) return out;
        ta = clamp(-da / denom, 0.0f, 1.0f);
    } else if (db < 0.0f) {
        float denom = da - db;
        if (fabs(denom) < 1e-7f) return out;
        tb = clamp(1.0f - (-db / denom), 0.0f, 1.0f);
    }
    if (tb <= ta) {
        return out;
    }

    float4 c0 = mix(ca, cb, ta);
    float4 c1 = mix(ca, cb, tb);
    if (c0.w < w_eps || c1.w < w_eps) {
        return out;
    }

    float2 draw_sz = max(float2(frame.vp_px[0], frame.vp_px[1]), float2(1.0f));
    float  dpr     = max(frame.vp_pt[2], 1.0f);

    float  inv_w0 = 1.0f / c0.w;
    float  inv_w1 = 1.0f / c1.w;
    float2 ndc0   = c0.xy * inv_w0;
    float2 ndc1   = c1.xy * inv_w1;
    float  z0     = clamp(c0.z * inv_w0, 0.0f, 1.0f);
    float  z1     = clamp(c1.z * inv_w1, 0.0f, 1.0f);

    /* Convert NDC to top-left physical pixels for exact isotropic AA expansion. */
    float2 px0 = float2((ndc0.x * 0.5f + 0.5f) * draw_sz.x,
                        (0.5f - ndc0.y * 0.5f) * draw_sz.y);
    float2 px1 = float2((ndc1.x * 0.5f + 0.5f) * draw_sz.x,
                        (0.5f - ndc1.y * 0.5f) * draw_sz.y);

    float2 diff   = px1 - px0;
    float  len_px = length(diff);
    float2 dir    = (len_px > 1e-4f) ? (diff / len_px) : float2(1.0f, 0.0f);
    float2 nrm    = float2(-dir.y, dir.x);

    float width_pt  = (p.a[3] > 0.0f) ? p.a[3] : 1.5f;
    float half_w_px = max(0.5f * width_pt * dpr, 0.5f);
    float pad_px    = half_w_px + 1.25f;

    /* Triangle strip corners: (0: start,-), (1: start,+), (2: end,-), (3: end,+) */
    float end_sel  = (vid >= 2u) ? 1.0f : 0.0f;
    float side_sel = ((vid & 1u) != 0u) ? 1.0f : -1.0f;

    float along_px  = (end_sel > 0.5f) ? (len_px + pad_px) : (-pad_px);
    float across_px = side_sel * pad_px;
    float2 p_px     = px0 + dir * along_px + nrm * across_px;

    float2 ndc = float2((p_px.x / draw_sz.x) * 2.0f - 1.0f,
                        1.0f - (p_px.y / draw_sz.y) * 2.0f);
    float  z_ndc = mix(z0, z1, end_sel);

    uint   col_b_u = (p.pad0 != 0u) ? p.pad0 : p.col;
    float4 col_a   = ed_unpack_argb_lin(p.col);
    float4 col_b   = ed_unpack_argb_lin(col_b_u);
    float  t_col   = mix(ta, tb, end_sel);

    /* Output w = 1 so both screen-space capsule coords and z_ndc interpolate linearly. */
    out.pos    = float4(ndc.x, ndc.y, z_ndc, 1.0f);
    out.col    = mix(col_a, col_b, t_col);
    out.seg_px = float4(along_px, across_px, len_px, half_w_px);
    out.z_dpr  = float2(z_ndc, dpr);
    out.flags  = p.flags;
    return out;
}

fragment float4 ed_gizmo_line_fs(
    EdLineVarying                in        [[stage_in]],
    constant EdGizmoFrame       &frame     [[buffer(0)]],
    constant EdGizmoPassParams  &params    [[buffer(2)]],
    depth2d<float, access::read> depth_tex [[texture(0)]]
) {
    float along  = in.seg_px.x;
    float across = in.seg_px.y;
    float len_px = in.seg_px.z;
    float hw_px  = in.seg_px.w;

    /* Exact 2D round-capped capsule SDF in physical pixels. */
    float dx = along - clamp(along, 0.0f, len_px);
    float dist_px = sqrt(dx * dx + across * across);
    float cov = clamp(hw_px + 0.5f - dist_px, 0.0f, 1.0f);
    if (cov <= 0.001f) {
        return float4(0.0f);
    }

    float dpr = in.z_dpr.y;
    float alpha = in.col.a * cov;

    if ((in.flags & ED_GPF_DASHED) != 0u) {
        float period = 10.0f * dpr;
        float phase  = fmod(max(along, 0.0f), period);
        float dash   = 1.0f - smoothstep(5.5f * dpr - 0.75f, 5.5f * dpr + 0.75f, phase);
        alpha *= dash;
    }

    if ((in.flags & ED_GPF_DEPTH_CUE) != 0u) {
        float occ = ed_sample_occlusion(in.pos.xy, in.z_dpr.x, frame, params, depth_tex, 1.0f);
        if (occ > 0.001f) {
            float period = 8.0f * dpr;
            float phase  = fmod(max(along, 0.0f), period);
            float dash   = 1.0f - smoothstep(4.0f * dpr - 0.75f, 4.0f * dpr + 0.75f, phase);
            float occ_mul = params.occ_alpha * mix(0.25f, 1.0f, dash);
            alpha *= mix(1.0f, occ_mul, occ);
        }
    }

    return float4(in.col.rgb * alpha, alpha);
}

/* -------------------------------------------------------------------------- */
/* 4. Shaded 3D Mesh Primitives (Cones, Cubes, Quads, Wedges, SDF Spheres)    */
/* -------------------------------------------------------------------------- */

struct EdMeshVarying {
    float4 pos   [[position]];
    float4 col;  /* linear RGBA (unpremultiplied) */
    float4 nrm;  /* xyz = world normal (or uv.xy, r_px), w = shade_mode */
    float4 wp_z; /* xyz = world pos, w = true clip z_ndc */
    uint   flags [[flat]];
    uint   pad0  [[flat]];
};

vertex EdMeshVarying ed_gizmo_mesh_vs(
    uint                       vid   [[vertex_id]],
    constant EdGizmoFrame     &frame [[buffer(0)]],
    device const EdGizmoVert  *verts [[buffer(1)]]
) {
    EdGizmoVert v = verts[vid];
    float4x4 vp = ed_load_m4(frame.view_proj);
    float4 clip = vp * float4(v.pos.xyz, 1.0f);

    EdMeshVarying out;
    out.pos   = clip;
    out.col   = ed_unpack_argb_lin(v.col);
    out.nrm   = v.nrm;
    float z_ndc = (clip.w > 1e-5f) ? clamp(clip.z / clip.w, 0.0f, 1.0f) : 0.0f;
    out.wp_z  = float4(v.pos.xyz, z_ndc);
    out.flags = v.flags;
    out.pad0  = 0u;
    return out;
}

fragment float4 ed_gizmo_mesh_fs(
    EdMeshVarying                in        [[stage_in]],
    constant EdGizmoFrame       &frame     [[buffer(0)]],
    constant EdGizmoPassParams  &params    [[buffer(2)]],
    depth2d<float, access::read> depth_tex [[texture(0)]]
) {
    float  mode  = in.nrm.w;
    float4 base  = in.col;
    float  alpha = base.a;
    float4 rgb_a = float4(base.rgb, alpha);

    if (mode > 1.5f) {
        /* Analytic AA billboard sphere (nrm.xy = local [-1.15, 1.15], nrm.z = radius_px). */
        float2 uv = in.nrm.xy;
        float  r2 = dot(uv, uv);
        float  r  = sqrt(r2);
        float  r_px = max(in.nrm.z, 2.0f);
        float  aa   = 1.15f / r_px;
        float  outer_cov = 1.0f - smoothstep(1.0f - aa, 1.0f + aa, r);
        if (outer_cov <= 0.001f) {
            return float4(0.0f);
        }
        /* Crisp 1.2 px dark rim so center/point handles pop against bright sky or snow. */
        float rim_t = smoothstep(1.0f - 2.4f / r_px, 1.0f - 0.9f / r_px, r);
        float nz = sqrt(max(1.0f - min(r2, 1.0f), 0.0f));
        float3 sn = float3(uv.x, uv.y, nz);
        float3 lk = normalize(float3(-0.35f, 0.55f, 0.76f));
        float  ndotl = max(dot(sn, lk), 0.0f);
        float  spec  = powr(max(dot(reflect(-lk, sn), float3(0.0f, 0.0f, 1.0f)), 0.0f), 24.0f);
        float3 lit   = base.rgb * (0.52f + 0.58f * ndotl) + float3(0.28f * spec);
        float3 rim_c = float3(0.012f, 0.015f, 0.022f);
        rgb_a.rgb = mix(lit, rim_c, rim_t * 0.85f);
        rgb_a.a   = alpha * outer_cov;
    } else if (mode > 0.5f) {
        /* Lit 3D gizmo mesh (cones, cubes): camera-relative key + soft hemisphere + rim. */
        float3 n = in.nrm.xyz;
        float  nl = length(n);
        if (nl > 1e-5f) {
            n /= nl;
            float3 fwd = normalize(float3(frame.cam_fwd[0], frame.cam_fwd[1], frame.cam_fwd[2]));
            float3 view_dir = (frame.vp_pt[3] > 0.0f)
                ? (-fwd)
                : normalize(float3(frame.cam_pos[0], frame.cam_pos[1], frame.cam_pos[2]) - in.wp_z.xyz);
            float3 world_up = (fabs(fwd.y) > 0.98f) ? float3(0.0f, 0.0f, 1.0f) : float3(0.0f, 1.0f, 0.0f);
            float3 right = normalize(cross(fwd, world_up));
            float3 up    = cross(right, fwd);
            float3 key   = normalize(view_dir * 0.78f + up * 0.48f - right * 0.38f);
            float  ndotl = max(dot(n, key), 0.0f);
            float  ndotv = max(dot(n, view_dir), 0.0f);
            float  hemi  = 0.5f + 0.5f * n.y;
            float  rim   = powr(1.0f - ndotv, 3.0f) * 0.22f;
            float3 h     = normalize(key + view_dir);
            float  spec  = powr(max(dot(n, h), 0.0f), 28.0f) * 0.20f;
            float  boost = ((in.flags & (ED_GPF_HOT | ED_GPF_ACTIVE)) != 0u) ? 1.18f : 1.0f;
            rgb_a.rgb = (base.rgb * (0.38f + 0.16f * hemi + 0.62f * ndotl) + float3(spec + rim)) * boost;
        }
    }

    if ((in.flags & ED_GPF_DEPTH_CUE) != 0u) {
        /* Compute exact un-sliced z_ndc for this fragment from world pos?
         * Note: in.wp_z.w is perspective-interpolated z_ndc; recover exact screen-linear
         * z_ndc by transforming via VP row 2 & 3 so large quads stay exact. */
        float4x4 vp = ed_load_m4(frame.view_proj);
        float4   cp = vp * float4(in.wp_z.xyz, 1.0f);
        float    zf = (cp.w > 1e-5f) ? clamp(cp.z / cp.w, 0.0f, 1.0f) : in.wp_z.w;
        float occ = ed_sample_occlusion(in.pos.xy, zf, frame, params, depth_tex, 1.0f);
        rgb_a.a *= mix(1.0f, params.occ_alpha, occ);
    }

    return float4(rgb_a.rgb * rgb_a.a, rgb_a.a);
}

/* -------------------------------------------------------------------------- */
/* 5. Analytic AA Distance-Faded Ground Grid (Instanced 4-vert Quad)          */
/* -------------------------------------------------------------------------- */

struct EdGridVarying {
    float4 pos    [[position]];
    float4 wp_ext;/* xyz = world pos, w = half_extent_m */
    float4 c_step;/* xyz = grid center, w = step_m */
    float4 col;   /* linear RGBA */
};

vertex EdGridVarying ed_gizmo_grid_vs(
    uint                      vid   [[vertex_id]],
    uint                      iid   [[instance_id]],
    constant EdGizmoFrame    &frame [[buffer(0)]],
    device const EdGizmoPrim *grids [[buffer(1)]]
) {
    EdGizmoPrim g = grids[iid];
    float cx  = g.a[0];
    float cy  = g.a[1];
    float cz  = g.a[2];
    float ext = max(g.a[3], 1.0f);
    float stp = max(g.b[0], 0.01f);

    float sx = ((vid & 1u) != 0u) ? 1.0f : -1.0f;
    float sz = (vid >= 2u) ? 1.0f : -1.0f;
    float4 wp = float4(cx + sx * ext, cy, cz + sz * ext, 1.0f);

    float4x4 vp = ed_load_m4(frame.view_proj);
    EdGridVarying out;
    out.pos    = vp * wp;
    out.wp_ext = float4(wp.xyz, ext);
    out.c_step = float4(cx, cy, cz, stp);
    out.col    = ed_unpack_argb_lin(g.col);
    return out;
}

static inline float ed_grid_line_mask(float2 coord, float2 deriv, float width_px) {
    float2 g = abs(fract(coord - 0.5f) - 0.5f) / max(deriv, float2(1e-5f));
    float  d = min(g.x, g.y);
    float  line = 1.0f - clamp(d - (width_px * 0.5f - 0.5f), 0.0f, 1.0f);
    /* Fade out when grid cells approach sub-pixel frequency (prevents moire). */
    float  freq = max(deriv.x, deriv.y);
    float  fade = 1.0f - smoothstep(0.28f, 0.75f, freq);
    return line * fade;
}

fragment float4 ed_gizmo_grid_fs(
    EdGridVarying                in        [[stage_in]],
    constant EdGizmoFrame       &frame     [[buffer(0)]],
    constant EdGizmoPassParams  &params    [[buffer(2)]],
    depth2d<float, access::read> depth_tex [[texture(0)]]
) {
    /* Compute screen-space derivatives in uniform control flow before early-out. */
    float  stp     = in.c_step.w;
    float2 c_minor = in.wp_ext.xz / stp;
    float2 d_minor = fwidth(c_minor);
    float2 d_ws    = max(fwidth(in.wp_ext.xz), float2(1e-5f));

    float2 rel = in.wp_ext.xz - in.c_step.xz;
    float  ext = in.wp_ext.w;
    float  r   = length(rel);
    if (r >= ext) {
        return float4(0.0f);
    }

    float  m_minor = ed_grid_line_mask(c_minor, d_minor, 1.0f);
    float2 c_major = c_minor * 0.1f;
    float2 d_major = d_minor * 0.1f;
    float  m_major = ed_grid_line_mask(c_major, d_major, 1.35f);

    /* Crisp X (red, along z=0) and Z (blue, along x=0) world origin axes. */
    float  ax_x = 1.0f - clamp(abs(in.wp_ext.z) / d_ws.y - 0.35f, 0.0f, 1.0f);
    float  ax_z = 1.0f - clamp(abs(in.wp_ext.x) / d_ws.x - 0.35f, 0.0f, 1.0f);

    float radial_fade = 1.0f - smoothstep(ext * 0.35f, ext, r);

    /* Gentle grazing-angle fade in perspective so the horizon never shimmers. */
    float graze = 1.0f;
    if (frame.vp_pt[3] <= 0.0f) {
        float3 to_cam = float3(frame.cam_pos[0], frame.cam_pos[1], frame.cam_pos[2]) - in.wp_ext.xyz;
        float  dist   = max(length(to_cam), 1e-4f);
        graze = smoothstep(0.015f, 0.14f, abs(to_cam.y) / dist);
    }

    float3 col_rgb = in.col.rgb;
    float  a_grid  = in.col.a * max(m_minor * 0.45f, m_major * 0.90f);

    float4 col_x = ed_unpack_argb_lin(ED_COL_AXIS_X);
    float4 col_z = ed_unpack_argb_lin(ED_COL_AXIS_Z);
    if (ax_x > 0.001f) {
        float ax_a = ax_x * max(in.col.a, 0.55f) * 0.85f;
        if (ax_a > a_grid) {
            col_rgb = mix(col_rgb, col_x.rgb, ax_x);
            a_grid  = ax_a;
        }
    }
    if (ax_z > 0.001f) {
        float az_a = ax_z * max(in.col.a, 0.55f) * 0.85f;
        if (az_a > a_grid) {
            col_rgb = mix(col_rgb, col_z.rgb, ax_z);
            a_grid  = az_a;
        }
    }

    float alpha = a_grid * radial_fade * graze;
    if (alpha <= 0.001f) {
        return float4(0.0f);
    }

    /* Soft-occlude grid against world scene depth so terrain sits naturally above it. */
    float4x4 vp = ed_load_m4(frame.view_proj);
    float4   cp = vp * float4(in.wp_ext.xyz, 1.0f);
    float    zf = (cp.w > 1e-5f) ? clamp(cp.z / cp.w, 0.0f, 1.0f) : 0.0f;
    float    occ = ed_sample_occlusion(in.pos.xy, zf, frame, params, depth_tex, 1.5f);
    alpha *= mix(1.0f, 0.12f, occ);

    return float4(col_rgb * alpha, alpha);
}