/*
 * bow v3 — Startup 8x8 Hemi-Octahedral Impostor Atlas Baker (MSL 3.2)
 *
 * Compile flags:
 *   xcrun -sdk macosx metal -std=metal3.2 -ffast-math -Wall -Wextra -Werror \
 *         -I bow_mac/mac -I shaders -c shaders/impostor_bake.metal
 *
 * Exact bindings (matches bow/shaders/horde_common.h §C):
 *   1. vertex impostor_bake_vs
 *        buf(0): device const EnemyVert*           vb
 *        buf(1): constant HordeImpostorBakeParams& params
 *      fragment impostor_bake_fs
 *        color(0): half4 albedo_alpha  (RGBA8Unorm: rgb = linear albedo/tint, a = 1.0)
 *        color(1): half4 normal_emiss  (RGBA8Unorm: rgb = local nrm * 0.5 + 0.5,
 *                                       a = mat code: 0=obs, 1/3=basalt, 2/3=ember, 1=core)
 *   2. kernel impostor_dilate_cs (16x16 TGs x 16x16 threads per 256x256 slice)
 *        tex(0): texture2d<half, access::read>  src_albedo
 *        tex(1): texture2d<half, access::read>  src_normal
 *        tex(2): texture2d<half, access::write> dst_albedo
 *        tex(3): texture2d<half, access::write> dst_normal
 *        buf(0): constant HordeImpostorBakeParams& params
 */

#include "horde_common.h"

struct ImpostorBakeVOut {
    float4 pos       [[position]];
    half4  nrm_ao;   /* xyz = local rest-pose normal, w = baked AO */
    uint   mat_id    [[flat]];
    uint   arch      [[flat]];
};

struct ImpostorBakeFOut {
    half4 albedo_alpha [[color(0)]];
    half4 normal_emiss [[color(1)]];
};

vertex ImpostorBakeVOut impostor_bake_vs(
    uint                              vid    [[vertex_id]],
    device const EnemyVert           *vb     [[buffer(0)]],
    constant HordeImpostorBakeParams &params [[buffer(1)]]
) {
    const EnemyVert v = vb[vid];
    const float3 local_pos = float3(v.pos_ao.xyz);
    const float  ao        = float(v.pos_ao.w);
    const float3 local_nrm = horde_unpack_oct_snorm16(v.nrm_oct);

    const uint grid = max(params.grid_dim, 1u);
    const uint gx   = params.view_idx % grid;
    const uint gy   = (params.view_idx / grid) % grid;

    /* Cell-center hemi-octahedral direction pointing from object toward camera. */
    const float2 cell_uv  = (float2(float(gx), float(gy)) + 0.5f) / float(grid);
    const float3 view_dir = horde_hemi_oct_decode(cell_uv);

    /* Right-handed orthonormal camera basis (camera looks along -view_dir). */
    const float3 ref_up = (abs(view_dir.y) > 0.999f)
        ? float3(0.0f, 0.0f, -1.0f)
        : float3(0.0f, 1.0f,  0.0f);
    const float3 right = normalize(cross(ref_up, view_dir));
    const float3 up    = cross(view_dir, right);

    const float  r   = max(params.bound_radius, 1e-3f);
    const float3 rel = local_pos - float3(0.0f, params.bound_center_y, 0.0f);

    /* Orthographic RH-ZO projection: +view_dir (nearer) -> z = 0, -view_dir -> z = 1. */
    const float ndc_x = dot(rel, right) / r;
    const float ndc_y = dot(rel, up) / r;
    const float ndc_z = 0.5f - dot(rel, view_dir) / (2.5f * r);

    ImpostorBakeVOut out;
    out.pos    = float4(ndc_x, ndc_y, ndc_z, 1.0f);
    out.nrm_ao = half4(half3(local_nrm), half(ao));
    out.mat_id = uint(v.meta.y);
    out.arch   = min(params.arch, HORDE_ARCH_COUNT - 1u);
    return out;
}

fragment ImpostorBakeFOut impostor_bake_fs(ImpostorBakeVOut in [[stage_in]]) {
    const float3 n_raw = float3(in.nrm_ao.xyz);
    const float  n_len = max(length(n_raw), 1e-5f);
    const half3  n     = half3(n_raw / n_len);
    const half   ao    = clamp(in.nrm_ao.w, 0.0h, 1.0h);

    const bool is_ally = horde_is_ally(in.arch);
    half3 albedo   = (is_ally ? half3(0.84h, 0.78h, 0.66h) : half3(0.018h, 0.014h, 0.014h)) * ao;
    half  mat_code = 0.0h;

    switch (in.mat_id) {
        case ENEMY_MAT_BASALT:
            albedo   = (is_ally ? half3(0.76h, 0.56h, 0.24h) : half3(0.042h, 0.036h, 0.034h)) * ao;
            mat_code = half(1.0f / 3.0f);
            break;
        case ENEMY_MAT_EMBER:
            /* Warm golden-white for Dawn, molten ember for Rift; HDR restored via mat_code. */
            albedo   = is_ally ? half3(1.000h, 0.900h, 0.620h) : half3(1.000h, 0.237h, 0.044h);
            mat_code = half(2.0f / 3.0f);
            break;
        case ENEMY_MAT_CYAN_CORE:
            /* Smoldering blood-crimson/magma for Rift (NO cyan!), radiant pale-gold for Dawn. */
            albedo   = is_ally ? half3(1.000h, 0.930h, 0.700h) : half3(1.000h, 0.145h, 0.020h);
            mat_code = 1.0h;
            break;
        default: /* ENEMY_MAT_OBSIDIAN */
            break;
    }

    ImpostorBakeFOut out;
    out.albedo_alpha = half4(albedo, 1.0h);
    out.normal_emiss = half4(n * 0.5h + 0.5h, mat_code);
    return out;
}

/* -------------------------------------------------------------------------- */
/* Skinned Creature (BAT) Impostor Baker — bakes representative `run` pose    */
/* -------------------------------------------------------------------------- */

struct ImpostorSkinBakeVOut {
    float4 pos       [[position]];
    half4  nrm_ao;   /* xyz = skinned local normal, w = baked AO */
    half4  srgb_em;  /* rgb = sRGB vertex color [0,1], w = emissive [0,1] */
    uint   mat_id    [[flat]];
    uint   arch      [[flat]];
};

vertex ImpostorSkinBakeVOut impostor_skin_bake_vs(
    uint                              vid       [[vertex_id]],
    device const SkinnedVert32       *vb        [[buffer(0)]],
    constant HordeImpostorBakeParams &params    [[buffer(1)]],
    device const half4               *bat_mats  [[buffer(2)]],
    constant CreatureArchMeta        *arch_meta [[buffer(3)]]
) {
    const SkinnedVert32 v = vb[vid];
    const uint arch = min(params.arch, HORDE_ARCH_COUNT - 1u);
    const CreatureArchMeta am = arch_meta[arch];

    const float3 bind_p = float3(v.pos_ao.xyz);
    const float  ao     = float(v.pos_ao.w);
    const float3 bind_n = horde_unpack_oct_snorm16(v.nrm_oct);

    /* Skin using a dynamic mid-stride frame of the `run` (or `fly`) clip. */
    float3 local_pos = bind_p;
    float3 local_nrm = bind_n;
    if (am.present != 0u && am.bone_count > 0u) {
        const CreatureClipMeta run_clip = am.clips[HORDE_BAT_CLIP_RUN];
        const uint fc = max(run_clip.frame_count, 1u);
        const uint f_idx = min(fc / 4u, fc - 1u);
        const uint frame_base = run_clip.first_mat + f_idx * am.bone_count;

        float4 b0 = float4(0.0f);
        float4 b1 = float4(0.0f);
        float4 b2 = float4(0.0f);
        const uint max_j = am.bone_count - 1u;
        for (uint k = 0u; k < 4u; ++k) {
            const uint wq = uint(v.weights[k]);
            if (wq == 0u) continue;
            const float w = float(wq) * (1.0f / 255.0f);
            const uint j = min(uint(v.joints[k]), max_j);
            const uint mo = (frame_base + j) * 3u;
            b0 += float4(bat_mats[mo + 0u]) * w;
            b1 += float4(bat_mats[mo + 1u]) * w;
            b2 += float4(bat_mats[mo + 2u]) * w;
        }
        const float4 p4 = float4(bind_p, 1.0f);
        local_pos = float3(dot(b0, p4), dot(b1, p4), dot(b2, p4));
        const float3 sn = float3(dot(b0.xyz, bind_n), dot(b1.xyz, bind_n), dot(b2.xyz, bind_n));
        const float sn_l2 = dot(sn, sn);
        local_nrm = (sn_l2 > 1e-10f) ? (sn * rsqrt(sn_l2)) : bind_n;
    }

    const uint grid = max(params.grid_dim, 1u);
    const uint gx   = params.view_idx % grid;
    const uint gy   = (params.view_idx / grid) % grid;

    const float2 cell_uv  = (float2(float(gx), float(gy)) + 0.5f) / float(grid);
    const float3 view_dir = horde_hemi_oct_decode(cell_uv);

    const float3 ref_up = (abs(view_dir.y) > 0.999f)
        ? float3(0.0f, 0.0f, -1.0f)
        : float3(0.0f, 1.0f,  0.0f);
    const float3 right = normalize(cross(ref_up, view_dir));
    const float3 up    = cross(view_dir, right);

    const float  r   = max(params.bound_radius, 1e-3f);
    const float3 rel = local_pos - float3(0.0f, params.bound_center_y, 0.0f);

    const float ndc_x = dot(rel, right) / r;
    const float ndc_y = dot(rel, up) / r;
    const float ndc_z = 0.5f - dot(rel, view_dir) / (2.5f * r);

    const float3 srgb = float3(v.color_rgba.xyz) * (1.0f / 255.0f);
    const float  em   = float(v.meta.z) * (1.0f / 255.0f);

    ImpostorSkinBakeVOut out;
    out.pos     = float4(ndc_x, ndc_y, ndc_z, 1.0f);
    out.nrm_ao  = half4(half3(local_nrm), half(ao));
    out.srgb_em = half4(half3(srgb), half(em));
    out.mat_id  = min(uint(v.meta.x), CREATURE_MAT_COUNT - 1u);
    out.arch    = arch;
    return out;
}

fragment ImpostorBakeFOut impostor_skin_bake_fs(ImpostorSkinBakeVOut in [[stage_in]]) {
    const float3 n_raw = float3(in.nrm_ao.xyz);
    const float  n_len = max(length(n_raw), 1e-5f);
    const half3  n     = half3(n_raw / n_len);
    const float  ao    = clamp(float(in.nrm_ao.w), 0.25f, 1.0f);

    /* Store sRGB-encoded vertex color modulated by gentle AO (keeps 8-bit dark precision). */
    const bool is_ally = horde_is_ally(in.arch);
    float3 srgb = clamp(float3(in.srgb_em.xyz), float3(0.0f), float3(1.0f));
    if (!is_ally) {
        if (in.mat_id == CREATURE_MAT_CYAN_CORE) {
            /* Smoldering blood-crimson/magma weakpoint — strip any legacy cyan/teal. */
            srgb = float3(0.95f, 0.22f, 0.06f);
        } else {
            srgb.b = min(srgb.b, max(srgb.r, srgb.g) * 0.88f);
        }
    } else if (in.mat_id == CREATURE_MAT_CYAN_CORE) {
        srgb = float3(1.0f, 0.94f, 0.72f);
    }
    if (in.mat_id != CREATURE_MAT_CYAN_CORE && in.mat_id != CREATURE_MAT_EMBER) {
        srgb *= pow(mix(is_ally ? 0.72f : 0.55f, 1.0f, ao), 1.0f / 2.2f);
    }
    const half mat_code = half(float(min(in.mat_id, CREATURE_MAT_COUNT - 1u)) * 0.25f);

    ImpostorBakeFOut out;
    out.albedo_alpha = half4(half3(srgb), 1.0h);
    out.normal_emiss = half4(n * 0.5h + 0.5h, mat_code);
    return out;
}

/*
 * Tile-clamped nearest-opaque gutter dilation (radius 3 texels).
 * Copies the closest opaque neighbor's RGB + normal/mat_code WITHOUT averaging
 * discrete mat_code values, while preserving alpha = 0 on background texels.
 */
kernel void impostor_dilate_cs(
    texture2d<half, access::read>     src_albedo [[texture(0)]],
    texture2d<half, access::read>     src_normal [[texture(1)]],
    texture2d<half, access::write>    dst_albedo [[texture(2)]],
    texture2d<half, access::write>    dst_normal [[texture(3)]],
    constant HordeImpostorBakeParams &params     [[buffer(0)]],
    uint2                             gid        [[thread_position_in_grid]]
) {
    const uint w = dst_albedo.get_width();
    const uint h = dst_albedo.get_height();
    if (gid.x >= w || gid.y >= h) return;

    const half4 cur_alb = src_albedo.read(gid);
    if (cur_alb.a > 0.5h) {
        dst_albedo.write(cur_alb, gid);
        dst_normal.write(src_normal.read(gid), gid);
        return;
    }

    const uint tile_dim = max(params.tile_dim, 1u);
    const int2 tile_min = int2((gid / tile_dim) * tile_dim);
    const int2 tile_max = int2(min(uint2(tile_min) + tile_dim, uint2(w, h))) - int2(1);
    const int2 p        = int2(gid);

    constexpr int kRadius = 3;
    int   best_d2  = kRadius * kRadius * 2 + 1;
    half4 best_alb = half4(0.0h, 0.0h, 0.0h, 0.0h);
    half4 best_nrm = half4(0.5h, 0.5h, 1.0h, 0.0h);

    for (int dy = -kRadius; dy <= kRadius; ++dy) {
        const int ny = p.y + dy;
        if (ny < tile_min.y || ny > tile_max.y) continue;
        for (int dx = -kRadius; dx <= kRadius; ++dx) {
            const int nx = p.x + dx;
            if (nx < tile_min.x || nx > tile_max.x) continue;
            const int d2 = dx * dx + dy * dy;
            if (d2 == 0 || d2 >= best_d2) continue;
            const half4 sa = src_albedo.read(uint2(uint(nx), uint(ny)));
            if (sa.a > 0.5h) {
                best_d2  = d2;
                best_alb = half4(sa.rgb, 0.0h);
                best_nrm = src_normal.read(uint2(uint(nx), uint(ny)));
            }
        }
    }

    dst_albedo.write(best_alb, gid);
    dst_normal.write(best_nrm, gid);
}