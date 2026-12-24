/*
 * bow Wave 8 — Conformal 3D Terrain Brush Ring, Inner Falloff & Contour Shader
 *
 * Two entry-point pairs (both compile cleanly under MSL 3.2 -Wall -Wextra -Werror):
 *   1. ed_terrain_brush_vs / ed_terrain_brush_fs (PRIMARY, P8 post-tonemap):
 *      Fullscreen triangle (3 verts, no VB). Reconstructs exact world-space
 *      position from resolved scene _depthTex (Depth32Float, z_win in [0.04, 1.0))
 *      via ed_depth_to_ndc() + EdGizmoFrame.inv_view_proj.
 *      Because it shades the exact depth-buffer surface with depth-write/test OFF,
 *      it has MATHEMATICALLY ZERO Z-FIGHTING and conforms cleanly to vertical cliffs.
 *      Outputs premultiplied LINEAR RGBA for src=One, dst=OneMinusSourceAlpha
 *      onto BGRA8Unorm_sRGB (matching ed_anim_abi.h rule 5).
 *
 *   2. ed_terrain_brush_mesh_vs / ed_terrain_brush_mesh_fs (OPTIONAL, forward pass):
 *      Drapes directly over the 221x221 TerrainVert buffer using [[invariant]]
 *      clip-space position (bind with depthCompare=LessEqual, depthWrite=NO).
 *
 * Zero 3-lane vectors in all shared/varying structs.
 */

#include <metal_stdlib>
#include "ed_anim_abi.h"

using namespace metal;

/* Matches host_mac.m TerrainVert / ed_terrain.h EdTerrainVert (32 B). */
struct EdTerrainVertGpu {
    float px, py, pz;
    float nx, ny, nz;
    float path;
    float pad;
};
static_assert(sizeof(EdTerrainVertGpu) == 32, "EdTerrainVertGpu");

struct EdBrushFsIn {
    float4 pos [[position]];
    float2 uv;
};

struct EdBrushMeshIn {
    float4 pos [[position, invariant]];
    float4 wp;  /* xyz = world pos, w = 1 */
    float4 nrm; /* xyz = world normal, w = 0 */
};

/* Exact IEC 61966-2-1 sRGB -> linear conversion. */
static inline float ed_tb_srgb_to_lin(float c) {
    return (c <= 0.04045f) ? (c * (1.0f / 12.92f))
                           : powr((c + 0.055f) * (1.0f / 1.055f), 2.4f);
}

static inline float4 ed_tb_unpack_argb_lin(uint argb) {
    float a = float((argb >> 24u) & 0xFFu) * (1.0f / 255.0f);
    float r = float((argb >> 16u) & 0xFFu) * (1.0f / 255.0f);
    float g = float((argb >>  8u) & 0xFFu) * (1.0f / 255.0f);
    float b = float((argb       ) & 0xFFu) * (1.0f / 255.0f);
    return float4(ed_tb_srgb_to_lin(r),
                  ed_tb_srgb_to_lin(g),
                  ed_tb_srgb_to_lin(b),
                  a);
}

static inline float4x4 ed_tb_load_mat4(constant const float *m) {
    return float4x4(float4(m[0],  m[1],  m[2],  m[3]),
                    float4(m[4],  m[5],  m[6],  m[7]),
                    float4(m[8],  m[9],  m[10], m[11]),
                    float4(m[12], m[13], m[14], m[15]));
}

/* Porter-Duff "over" in premultiplied linear RGBA. */
static inline float4 ed_tb_over(float4 dst, float4 src_lin, float src_a) {
    float a = saturate(src_a * src_lin.a);
    float4 s = float4(src_lin.rgb * a, a);
    return s + dst * (1.0f - a);
}

/*
 * Evaluates the conformal brush overlay at world position wp.xyz.
 *   fw_d: screen-space derivative of horizontal radius d (m/px)
 *   fw_y: screen-space derivative of elevation wp.y (m/px)
 *   ny:   surface normal Y in [0, 1] (used for gentle slope warning in Scatter)
 * Returns premultiplied linear RGBA.
 */
static inline float4 ed_tb_eval_brush(float4 wp,
                                      float ny,
                                      float fw_d,
                                      float fw_y,
                                      constant EdTerrainBrushGpu &b) {
    const float radius = max(b.center_r[3], 0.05f);
    const float2 delta = wp.xz - float2(b.center_r[0], b.center_r[2]);
    const float d = length(delta);

    const bool show_contours = (b.flags & ED_TERR_BF_CONTOURS) != 0u;
    const float max_r = show_contours ? (radius * 1.65f) : (radius + 6.0f * fw_d);
    if (d > max_r) {
        return float4(0.0f);
    }

    const float inner_frac   = clamp(b.params[0], 0.0f, 0.98f);
    const float strength     = saturate(b.params[1]);
    const float target_y     = b.params[2];
    const float contour_step = max(b.params[3], 0.25f);
    const float r_in         = radius * inner_frac;

    const bool is_invert    = (b.flags & ED_TERR_BF_INVERT) != 0u;
    const bool is_scatter   = (b.flags & ED_TERR_BF_SCATTER) != 0u;
    const bool lock_land    = (b.flags & ED_TERR_BF_LOCK_LAND) != 0u;

    float4 col_out = ed_tb_unpack_argb_lin(b.col_outer);
    float4 col_in  = ed_tb_unpack_argb_lin(b.col_inner);
    if (is_invert) {
        col_out = ed_tb_unpack_argb_lin(ED_COL_ERR);
        col_in  = ed_tb_unpack_argb_lin(ED_COL_WARN);
    }

    const float aa_d = max(fw_d, 1e-4f);
    const float aa_y = max(fw_y, 1e-3f);

    float4 acc = float4(0.0f);

    /* 1. Smoothstep falloff fill inside outer radius. */
    const float inside_mask = 1.0f - smoothstep(radius - 0.5f * aa_d, radius + 1.0f * aa_d, d);
    if (inside_mask > 0.0f) {
        const float u = saturate((d - r_in) / max(radius - r_in, 1e-4f));
        const float w = 1.0f - u * u * (3.0f - 2.0f * u);
        float4 fill_col = mix(col_out, col_in, w * 0.45f);
        float  fill_a   = w * (0.08f + 0.14f * strength) * inside_mask;

        /* Subtle slope-steepness warning tint in Scatter mode (ny < cos(40 deg) ~ 0.766). */
        if (is_scatter && !is_invert && ny < 0.766f) {
            float steep = smoothstep(0.766f, 0.55f, ny);
            float4 warn_c = ed_tb_unpack_argb_lin(ED_COL_ERR);
            fill_col = mix(fill_col, warn_c, steep * 0.75f);
            fill_a   = max(fill_a, steep * 0.18f * inside_mask);
        }

        /* Landmark-lock diagonal hatch around Orrery Arch (0, -48). */
        if (lock_land) {
            float arch_d = length(wp.xz - float2(0.0f, -48.0f));
            if (arch_d < 7.5f) {
                float lm = 1.0f - smoothstep(4.5f, 7.5f, arch_d);
                float stripe = smoothstep(0.35f, 0.65f,
                                          0.5f + 0.5f * sin((wp.x + wp.z) * 4.5f));
                float4 lock_c = ed_tb_unpack_argb_lin(ED_COL_WARN);
                fill_col = mix(fill_col, lock_c, lm * 0.85f);
                fill_a   = max(fill_a, lm * (0.10f + 0.24f * stripe) * inside_mask);
            }
        }

        acc = ed_tb_over(acc, fill_col, fill_a);
    }

    /* 2. Topographic elevation contours + target_y iso-contour. */
    if (show_contours) {
        /* Suppress contour lines on near-vertical depth-discontinuity edges. */
        const float edge_ok = 1.0f - smoothstep(contour_step * 0.45f, contour_step * 1.1f, aa_y);
        if (edge_ok > 0.001f) {
            const float fade_minor = 1.0f - smoothstep(radius * 0.85f, radius * 1.40f, d);
            if (fade_minor > 0.0f) {
                float gy = wp.y / contour_step;
                float dist_minor = abs(fract(gy + 0.5f) - 0.5f) * contour_step;
                float line_minor = 1.0f - smoothstep(0.55f * aa_y, 1.65f * aa_y, dist_minor);

                float major_step = contour_step * 5.0f;
                float gym = wp.y / major_step;
                float dist_major = abs(fract(gym + 0.5f) - 0.5f) * major_step;
                float line_major = 1.0f - smoothstep(0.75f * aa_y, 2.0f * aa_y, dist_major);

                float4 c_minor = float4(mix(col_out.rgb, float3(1.0f), 0.35f), 1.0f);
                acc = ed_tb_over(acc, c_minor, line_minor * 0.26f * fade_minor * edge_ok);
                acc = ed_tb_over(acc, col_in,  line_major * 0.42f * fade_minor * edge_ok);
            }

            /* Highlighted target_y iso-contour (extends to 1.65 * R). */
            const float fade_tgt = 1.0f - smoothstep(radius * 1.10f, radius * 1.65f, d);
            if (fade_tgt > 0.0f) {
                float dt_y = abs(wp.y - target_y);
                float line_tgt = 1.0f - smoothstep(0.70f * aa_y, 1.95f * aa_y, dt_y);
                acc = ed_tb_over(acc, col_in, line_tgt * 0.72f * fade_tgt * edge_ok);
            }
        }
    }

    /* 3. Inner falloff ring (crisp AA, softly dashed so it reads apart from outer). */
    if (r_in > 2.0f * aa_d && (radius - r_in) > 1.5f * aa_d) {
        float ang = atan2(delta.y, delta.x);
        float dash_count = clamp(floor(r_in * 3.0f), 12.0f, 48.0f);
        float dash = smoothstep(-0.20f, 0.20f, cos(ang * dash_count));
        float inner_ring = 1.0f - smoothstep(0.75f * aa_d, 1.95f * aa_d, abs(d - r_in));
        acc = ed_tb_over(acc, col_in, inner_ring * (0.35f + 0.50f * dash));
    }

    /* 4. Outer boundary ring with subtle dark halo for readability over bright snow/sand. */
    {
        float dist_o = abs(d - radius);
        float halo   = 1.0f - smoothstep(1.8f * aa_d, 3.6f * aa_d, dist_o);
        float outer  = 1.0f - smoothstep(1.05f * aa_d, 2.35f * aa_d, dist_o);
        acc = ed_tb_over(acc, float4(0.0f, 0.0f, 0.0f, 1.0f), halo * 0.42f);
        acc = ed_tb_over(acc, col_out, outer * 0.96f);
    }

    /* 5. Crisp center crosshair reticle (2.5 px dot + tiny 4-tick cross). */
    {
        float dot_r = max(2.2f * aa_d, 0.04f);
        float cdot  = 1.0f - smoothstep(dot_r * 0.5f, dot_r, d);
        float tick_len = min(radius * 0.14f, max(9.0f * aa_d, 0.35f));
        float ax = min(abs(delta.x), abs(delta.y));
        float cross_m = (1.0f - smoothstep(0.6f * aa_d, 1.5f * aa_d, ax)) *
                        (1.0f - smoothstep(tick_len - aa_d, tick_len + aa_d, d));
        acc = ed_tb_over(acc, col_in, max(cdot * 0.90f, cross_m * 0.55f));
    }

    return acc;
}

/* -------------------------------------------------------------------------- */
/* 1. Primary P8 Screen-Space Depth-Reconstructed Conformal Brush             */
/* -------------------------------------------------------------------------- */

vertex EdBrushFsIn ed_terrain_brush_vs(uint vid [[vertex_id]]) {
    /* Fullscreen triangle covering NDC [-1, 1]^2, top-left UV origin. */
    float2 uv = float2(float((vid << 1u) & 2u), float(vid & 2u));
    EdBrushFsIn o;
    o.uv  = uv;
    o.pos = float4(uv.x * 2.0f - 1.0f, 1.0f - uv.y * 2.0f, 0.0f, 1.0f);
    return o;
}

static inline float ed_tb_read_depth_filtered(depth2d<float, access::read> depth_tex,
                                              float2 uv,
                                              uint2 dims) {
    float2 fcoord = clamp(uv, float2(0.0f), float2(1.0f)) * float2(dims) - 0.5f;
    int2   p0     = int2(floor(fcoord));
    float2 f      = fcoord - float2(p0);
    int2   hi     = int2(dims) - int2(1);

    uint2 c00 = uint2(clamp(p0,               int2(0), hi));
    uint2 c10 = uint2(clamp(p0 + int2(1, 0),  int2(0), hi));
    uint2 c01 = uint2(clamp(p0 + int2(0, 1),  int2(0), hi));
    uint2 c11 = uint2(clamp(p0 + int2(1, 1),  int2(0), hi));

    float d00 = depth_tex.read(c00);
    float z00 = ed_depth_to_ndc(d00);
    if (z00 < 0.0f) {
        return -1.0f;
    }

    /* Edge-aware 2x2 bilinear blend avoids 1080p->Retina stair-stepping without
     * bleeding across sky or foreground silhouettes. */
    float w00 = (1.0f - f.x) * (1.0f - f.y);
    float w10 = f.x * (1.0f - f.y);
    float w01 = (1.0f - f.x) * f.y;
    float w11 = f.x * f.y;

    float z_sum = z00 * w00;
    float w_sum = w00;
    const float thr = 0.0025f;

    float z10 = ed_depth_to_ndc(depth_tex.read(c10));
    if (z10 >= 0.0f && abs(z10 - z00) < thr) { z_sum += z10 * w10; w_sum += w10; }
    float z01 = ed_depth_to_ndc(depth_tex.read(c01));
    if (z01 >= 0.0f && abs(z01 - z00) < thr) { z_sum += z01 * w01; w_sum += w01; }
    float z11 = ed_depth_to_ndc(depth_tex.read(c11));
    if (z11 >= 0.0f && abs(z11 - z00) < thr) { z_sum += z11 * w11; w_sum += w11; }

    return (w_sum > 1e-5f) ? (z_sum / w_sum) : z00;
}

fragment float4 ed_terrain_brush_fs(EdBrushFsIn in [[stage_in]],
                                    constant EdGizmoFrame &gf [[buffer(0)]],
                                    constant EdTerrainBrushGpu &brush [[buffer(1)]],
                                    depth2d<float, access::read> depth_tex [[texture(0)]]) {
    if ((brush.flags & ED_TERR_BF_VISIBLE) == 0u || brush.center_r[3] <= 0.0f) {
        discard_fragment();
    }

    const uint rw = depth_tex.get_width();
    const uint rh = depth_tex.get_height();
    if (rw == 0u || rh == 0u) {
        discard_fragment();
    }

    const float z_ndc = ed_tb_read_depth_filtered(depth_tex, in.uv, uint2(rw, rh));
    const float2 ndc = float2(in.uv.x * 2.0f - 1.0f, 1.0f - in.uv.y * 2.0f);
    const float4x4 ivp = ed_tb_load_mat4(gf.inv_view_proj);
    float4 hpos = ivp * float4(ndc.x, ndc.y, max(z_ndc, 0.0f), 1.0f);
    const float inv_w = (abs(hpos.w) > 1e-7f) ? (1.0f / hpos.w) : 0.0f;
    const float4 wp = float4(hpos.xyz * inv_w, 1.0f);

    /* Compute screen-space derivatives in uniform control flow before discarding. */
    const float2 ddx_xz = dfdx(wp.xz);
    const float2 ddy_xz = dfdy(wp.xz);
    const float  ddx_y  = dfdx(wp.y);
    const float  ddy_y  = dfdy(wp.y);

    if (z_ndc < 0.0f || inv_w == 0.0f) {
        discard_fragment();
    }

    /* Analytic pixel-footprint floor for crisp AA at Retina 2x over capped 3D depth. */
    const float3 cam_p = float3(gf.cam_pos[0], gf.cam_pos[1], gf.cam_pos[2]);
    const float  cam_d = length(wp.xyz - cam_p);
    const float  draw_h = max(gf.vp_px[1], 1.0f);
    const float  fov_y  = (gf.cam_fwd[3] > 0.05f) ? gf.cam_fwd[3] : 1.0471975f;
    const float  px_m   = (gf.vp_pt[3] > 0.0f)
                            ? (gf.vp_pt[3] / draw_h)
                            : (2.0f * cam_d * tan(0.5f * fov_y) / draw_h);

    const float2 rel = wp.xz - float2(brush.center_r[0], brush.center_r[2]);
    const float  d   = length(rel);
    const float2 dir = (d > 1e-4f) ? (rel / d) : float2(1.0f, 0.0f);
    const float  raw_fw_d = abs(dot(ddx_xz, dir)) + abs(dot(ddy_xz, dir));
    /* Clamp silhouette spikes so a foreground prop edge doesn't smear the ring. */
    const float  fw_d = clamp(raw_fw_d, max(px_m * 0.75f, 1e-4f), max(px_m * 4.0f, 0.04f));
    const float  raw_step_y = abs(ddx_y) + abs(ddy_y);
    const float  fw_y = max(raw_step_y, px_m * 0.35f);

    /* Reconstruct approximate surface normal Y for vertical-wall rejection & Scatter warning. */
    const float3 tx = float3(ddx_xz.x, ddx_y, ddx_xz.y);
    const float3 ty = float3(ddy_xz.x, ddy_y, ddy_xz.y);
    const float3 cr = cross(ty, tx);
    const float  cl = length(cr);
    const float  ny = (cl > 1e-8f) ? abs(cr.y / cl) : 1.0f;

    /* Fade out vertical walls (watchtowers/props), tall roofs/battlements, and
     * thin grass-blade depth discontinuities so the ring stays crisp on terrain. */
    const float slope_fade  = smoothstep(0.35f, 0.75f, ny);
    const float dy_c        = abs(wp.y - brush.center_r[1]);
    const float max_dy      = max(3.5f, brush.center_r[3] * 0.55f);
    const float height_fade = 1.0f - smoothstep(max_dy, max_dy + 3.0f, dy_c);
    const float disc_fade   = 1.0f - smoothstep(max(px_m * 4.5f, 0.18f),
                                                max(px_m * 10.0f, 0.55f),
                                                raw_step_y);
    const float surf_fade   = slope_fade * height_fade * disc_fade;
    if (surf_fade <= 1e-3f) {
        discard_fragment();
    }

    const float4 out_col = ed_tb_eval_brush(wp, ny, fw_d, fw_y, brush) * surf_fade;
    if (out_col.a <= 1e-4f) {
        discard_fragment();
    }
    return out_col;
}

/* -------------------------------------------------------------------------- */
/* 2. Optional Forward-Pass Invariant Terrain-Mesh Draped Brush               */
/* -------------------------------------------------------------------------- */

vertex EdBrushMeshIn ed_terrain_brush_mesh_vs(uint vid [[vertex_id]],
                                              constant EdGizmoFrame &gf [[buffer(0)]],
                                              const device EdTerrainVertGpu *verts [[buffer(2)]]) {
    EdTerrainVertGpu v = verts[vid];
    float4x4 vp = ed_tb_load_mat4(gf.view_proj);
    float4 wp = float4(v.px, v.py, v.pz, 1.0f);
    EdBrushMeshIn o;
    o.pos = vp * wp;
    o.wp  = wp;
    o.nrm = float4(v.nx, v.ny, v.nz, 0.0f);
    return o;
}

fragment float4 ed_terrain_brush_mesh_fs(EdBrushMeshIn in [[stage_in]],
                                         constant EdTerrainBrushGpu &brush [[buffer(1)]]) {
    if ((brush.flags & ED_TERR_BF_VISIBLE) == 0u || brush.center_r[3] <= 0.0f) {
        discard_fragment();
    }
    float d = length(in.wp.xz - float2(brush.center_r[0], brush.center_r[2]));
    float fw_d = max(fwidth(d), 1e-4f);
    float fw_y = max(fwidth(in.wp.y), 1e-3f);
    float4 out_col = ed_tb_eval_brush(in.wp, saturate(in.nrm.y), fw_d, fw_y, brush);
    if (out_col.a <= 1e-4f) {
        discard_fragment();
    }
    return out_col;
}