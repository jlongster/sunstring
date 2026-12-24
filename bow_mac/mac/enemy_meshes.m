/*
 * bow v3 — Procedural Enemy Mega-VB / IB & Part-Pivot Bank (ObjC ARC, C23)
 *
 * Builds 5 faceted, floating-shard obsidian enemy archetypes x 4 LODs (LOD0..3)
 * into ONE 16 B EnemyVertC mega-VB + ONE uint16_t mega-IB + 40 x 16 B PartPivotC
 * bank (target < 96 KiB total).
 *
 * Local space: root at (0, 0, 0) on ground, +Y up, +Z forward, RH CCW outward.
 *   - slices[0][3]    : 4-tri 3D shard (opaque PSO).
 *   - slices[1..4][3] : 2-tri CCW unit billboard quad in [-1, 1]^2, z = 0
 *                       (for 8x8 hemi-oct impostors and S-LOD2 sun quads).
 *   - part_id == 0    : body/root
 *   - part_id == 1    : primary weakpoint (aligned with HordeArchSpec.head_y)
 *   - part_id == 2..7 : limbs, wings, orbiting ribs, breakable crystals
 *                       (Colossus breakable cyan crystals = part_id 5, 6, 7).
 */

#import "enemy_meshes.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

#define EM_PI     3.14159265358979323846f
#define EM_TWO_PI 6.28318530717958647692f

/* -------------------------------------------------------------------------- */
/* Canonical Archetype Specs (exact match with MSL horde_default_arch_spec)   */
/* -------------------------------------------------------------------------- */

void enemy_default_arch_specs(HordeArchSpec out[HORDE_ARCH_COUNT]) {
    if (!out) return;

    out[HORDE_ARCH_SKITTERER] = (HordeArchSpec){
        0.35f, 0.55f, 0.32f, 0.18f,
        7.5f,  9.5f,  30,    2.0f,
        1.0f,  0.0f,  0u,    HGRID_TIER_L0,
        10u,   0.0f,  1.0f,  1u
    };
    out[HORDE_ARCH_STALKER] = (HordeArchSpec){
        0.45f, 2.20f, 1.92f, 0.22f,
        8.0f,  9.0f,  160,   3.0f,
        0.65f, 0.0f,  0u,    HGRID_TIER_L0,
        35u,   0.0f,  1.0f,  1u
    };
    out[HORDE_ARCH_MANTA] = (HordeArchSpec){
        1.20f, 0.45f, 0.10f, 0.42f,
        13.0f, 18.0f, 80,    2.5f,
        0.80f, 5.0f,  1u,    HGRID_TIER_AIR,
        50u,   18.0f, 1.0f,  1u
    };
    out[HORDE_ARCH_BEARER] = (HordeArchSpec){
        0.75f, 2.60f, 1.45f, 0.55f,
        4.4f,  5.2f,  60,    2.5f,
        0.50f, 12.0f, 0u,    HGRID_TIER_L1,
        60u,   1.2f,  1.0f,  1u
    };
    out[HORDE_ARCH_COLOSSUS] = (HordeArchSpec){
        2.10f, 6.50f, 3.80f, 0.60f,
        2.8f,  3.5f,  900,   4.0f,
        0.08f, 22.0f, 0u,    HGRID_TIER_L2,
        250u,  0.0f,  0.25f, 1u
    };
    out[HORDE_ARCH_DAWN_SENTINEL] = (HordeArchSpec){
        0.50f, 2.25f, 1.92f, 0.24f,
        7.5f,  9.5f,  220,   2.0f,
        0.55f, 0.0f,  0u,    HGRID_TIER_L0,
        0u,    0.0f,  1.0f,  1u
    };
    out[HORDE_ARCH_DAWN_STAG] = (HordeArchSpec){
        0.65f, 2.35f, 1.85f, 0.28f,
        11.0f, 14.0f, 280,   2.0f,
        0.45f, 0.0f,  0u,    HGRID_TIER_L1,
        0u,    0.0f,  1.0f,  1u
    };
    out[HORDE_ARCH_RIFT_ARCHON] = (HordeArchSpec){
        0.70f, 3.20f, 2.65f, 0.34f,
        8.0f,  11.0f, 260,   3.0f,
        0.45f, 0.0f,  1u,    HGRID_TIER_AIR,
        120u,  4.0f,  1.0f,  1u
    };
}

/* -------------------------------------------------------------------------- */
/* Scalar / Vec3 Math & Exact GPU Packing                                     */
/* -------------------------------------------------------------------------- */

typedef struct V3 {
    float x, y, z;
} V3;

static inline V3 v3(float x, float y, float z) { return (V3){ x, y, z }; }
static inline V3 v3_add(V3 a, V3 b) { return v3(a.x + b.x, a.y + b.y, a.z + b.z); }
static inline V3 v3_sub(V3 a, V3 b) { return v3(a.x - b.x, a.y - b.y, a.z - b.z); }
static inline V3 v3_mul(V3 a, float s) { return v3(a.x * s, a.y * s, a.z * s); }
static inline V3 v3_lerp(V3 a, V3 b, float t) { return v3_add(a, v3_mul(v3_sub(b, a), t)); }
static inline float v3_dot(V3 a, V3 b) { return a.x * b.x + a.y * b.y + a.z * b.z; }
static inline V3 v3_cross(V3 a, V3 b) {
    return v3(a.y * b.z - a.z * b.y,
              a.z * b.x - a.x * b.z,
              a.x * b.y - a.y * b.x);
}
static inline float v3_len(V3 a) { return sqrtf(v3_dot(a, a)); }
static inline V3 v3_norm(V3 a) {
    float l = v3_len(a);
    return (l > 1e-8f) ? v3_mul(a, 1.0f / l) : v3(0.0f, 1.0f, 0.0f);
}
static inline float clampf(float x, float lo, float hi) {
    return x < lo ? lo : (x > hi ? hi : x);
}

/* IEEE-754 binary32 -> binary16, round-to-nearest-even, zero UB. */
static uint16_t pack_f16(float f) {
    uint32_t bits = 0;
    memcpy(&bits, &f, sizeof(bits));
    uint32_t sign = (bits >> 16u) & 0x8000u;
    int32_t  exp  = (int32_t)((bits >> 23u) & 0xFFu) - 127 + 15;
    uint32_t mant = bits & 0x007FFFFFu;

    if (exp <= 0) {
        if (exp < -10) return (uint16_t)sign;
        mant |= 0x00800000u;
        uint32_t shift = (uint32_t)(14 - exp);
        uint32_t half_m = mant >> shift;
        uint32_t rem = mant & ((1u << shift) - 1u);
        uint32_t mid = 1u << (shift - 1u);
        if (rem > mid || (rem == mid && (half_m & 1u))) half_m++;
        return (uint16_t)(sign | half_m);
    }
    if (exp >= 31) {
        if (((bits >> 23u) & 0xFFu) == 0xFFu && mant != 0u) {
            return (uint16_t)(sign | 0x7E00u); /* quiet NaN */
        }
        return (uint16_t)(sign | 0x7C00u); /* +/- Inf */
    }
    uint32_t half_m = mant >> 13u;
    uint32_t rem = mant & 0x1FFFu;
    if (rem > 0x1000u || (rem == 0x1000u && (half_m & 1u))) {
        half_m++;
        if (half_m == 0x0400u) {
            half_m = 0u;
            exp++;
            if (exp >= 31) return (uint16_t)(sign | 0x7C00u);
        }
    }
    return (uint16_t)(sign | ((uint32_t)exp << 10u) | half_m);
}

/* Exact match with horde_pack_oct_snorm16 in bow/shaders/horde_common.h. */
static void pack_oct_snorm16(V3 n, int16_t out[2]) {
    float l1 = fabsf(n.x) + fabsf(n.y) + fabsf(n.z);
    float inv_l1 = 1.0f / (l1 > 1e-8f ? l1 : 1e-8f);
    float px = n.x * inv_l1;
    float py = n.y * inv_l1;
    if (n.z < 0.0f) {
        float sx = (px >= 0.0f) ? 1.0f : -1.0f;
        float sy = (py >= 0.0f) ? 1.0f : -1.0f;
        float ox = (1.0f - fabsf(py)) * sx;
        float oy = (1.0f - fabsf(px)) * sy;
        px = ox;
        py = oy;
    }
    px = clampf(px, -1.0f, 1.0f);
    py = clampf(py, -1.0f, 1.0f);
    out[0] = (int16_t)lrintf(px * 32767.0f);
    out[1] = (int16_t)lrintf(py * 32767.0f);
}

static uint8_t mat_default_emiss(uint8_t mat) {
    if (mat == ENEMY_MAT_CYAN_CORE) return 255u;
    if (mat == ENEMY_MAT_EMBER)     return 210u;
    return 0u;
}

static float bake_ao(V3 p, V3 n, float arch_h, uint8_t mat) {
    if (mat == ENEMY_MAT_CYAN_CORE || mat == ENEMY_MAT_EMBER) return 1.0f;
    float h_t = clampf(p.y / (arch_h > 0.05f ? arch_h : 1.0f), 0.0f, 1.0f);
    float vert_ao = 0.45f + 0.55f * h_t;
    /* Subtle downward-facing facet darkening for crisp shard separation. */
    float hemi = 0.86f + 0.14f * clampf(n.y * 0.5f + 0.5f, 0.0f, 1.0f);
    return clampf(vert_ao * hemi, 0.45f, 1.0f);
}

static PartPivotC make_pivot(float px, float py, float pz, float mode,
                             float amp, float phase_off, float freq_mul, float bob_y) {
    PartPivotC p;
    p.pivot_axis[0] = pack_f16(px);
    p.pivot_axis[1] = pack_f16(py);
    p.pivot_axis[2] = pack_f16(pz);
    p.pivot_axis[3] = pack_f16(mode);
    p.amp_phase[0]  = pack_f16(amp);
    p.amp_phase[1]  = pack_f16(phase_off);
    p.amp_phase[2]  = pack_f16(freq_mul);
    p.amp_phase[3]  = pack_f16(bob_y);
    return p;
}

/* -------------------------------------------------------------------------- */
/* Dynamic Mega-Mesh Builder (with exact per-slice vertex deduplication)      */
/* -------------------------------------------------------------------------- */

typedef struct MeshBuilder {
    EnemyVertC *verts;
    uint32_t    v_count;
    uint32_t    v_cap;
    uint16_t   *indices;
    uint32_t    i_count;
    uint32_t    i_cap;
    uint32_t    slice_base_v;
    uint32_t    slice_base_i;
    float       arch_h;
    bool        oom;
} MeshBuilder;

static bool mb_init(MeshBuilder *mb, uint32_t v_cap, uint32_t i_cap) {
    memset(mb, 0, sizeof(*mb));
    mb->verts   = (EnemyVertC *)malloc((size_t)v_cap * sizeof(EnemyVertC));
    mb->indices = (uint16_t *)malloc((size_t)i_cap * sizeof(uint16_t));
    if (!mb->verts || !mb->indices) {
        free(mb->verts);
        free(mb->indices);
        mb->verts = NULL;
        mb->indices = NULL;
        mb->oom = true;
        return false;
    }
    mb->v_cap = v_cap;
    mb->i_cap = i_cap;
    mb->arch_h = 1.0f;
    return true;
}

static void mb_free(MeshBuilder *mb) {
    free(mb->verts);
    free(mb->indices);
    mb->verts = NULL;
    mb->indices = NULL;
}

static void mb_begin_slice(MeshBuilder *mb, float arch_h) {
    mb->slice_base_v = mb->v_count;
    mb->slice_base_i = mb->i_count;
    mb->arch_h = arch_h;
}

static EnemyMeshSlice mb_end_slice(const MeshBuilder *mb) {
    return (EnemyMeshSlice){
        .indexOffset = mb->slice_base_i,
        .indexCount  = mb->i_count - mb->slice_base_i,
        .baseVertex  = mb->slice_base_v,
        .vertexCount = mb->v_count - mb->slice_base_v,
    };
}

static uint16_t mb_push_vert_raw(MeshBuilder *mb, EnemyVertC v) {
    if (mb->oom) return 0;
    /* Exact 16-byte dedup within the current slice (preserves hard normals). */
    for (uint32_t i = mb->slice_base_v; i < mb->v_count; ++i) {
        if (memcmp(&mb->verts[i], &v, sizeof(EnemyVertC)) == 0) {
            return (uint16_t)(i - mb->slice_base_v);
        }
    }
    if (mb->v_count - mb->slice_base_v >= 65535u) {
        mb->oom = true;
        return 0;
    }
    if (mb->v_count == mb->v_cap) {
        uint32_t nc = mb->v_cap * 2u;
        EnemyVertC *nv = (EnemyVertC *)realloc(mb->verts, (size_t)nc * sizeof(EnemyVertC));
        if (!nv) { mb->oom = true; return 0; }
        mb->verts = nv;
        mb->v_cap = nc;
    }
    uint32_t rel = mb->v_count - mb->slice_base_v;
    mb->verts[mb->v_count++] = v;
    return (uint16_t)rel;
}

static void mb_push_idx(MeshBuilder *mb, uint16_t idx) {
    if (mb->oom) return;
    if (mb->i_count == mb->i_cap) {
        uint32_t nc = mb->i_cap * 2u;
        uint16_t *ni = (uint16_t *)realloc(mb->indices, (size_t)nc * sizeof(uint16_t));
        if (!ni) { mb->oom = true; return; }
        mb->indices = ni;
        mb->i_cap = nc;
    }
    mb->indices[mb->i_count++] = idx;
}

static EnemyVertC make_vert(V3 p, V3 n, float ao, uint8_t part, uint8_t mat,
                            uint8_t anim_w, uint8_t emiss) {
    EnemyVertC v;
    v.pos_ao[0] = pack_f16(p.x);
    v.pos_ao[1] = pack_f16(p.y);
    v.pos_ao[2] = pack_f16(p.z);
    v.pos_ao[3] = pack_f16(ao);
    pack_oct_snorm16(n, v.nrm_oct);
    v.meta[0] = part;
    v.meta[1] = mat;
    v.meta[2] = anim_w;
    v.meta[3] = emiss;
    return v;
}

/* Emits a flat-shaded CCW triangle guaranteed to face away from `ref_center`. */
static void mb_tri_out(MeshBuilder *mb, V3 a, V3 b, V3 c, V3 ref_center,
                       uint8_t part, uint8_t mat) {
    V3 cr = v3_cross(v3_sub(b, a), v3_sub(c, a));
    float len = v3_len(cr);
    if (len < 1e-7f) return;
    V3 n = v3_mul(cr, 1.0f / len);
    V3 mid = v3_mul(v3_add(v3_add(a, b), c), 1.0f / 3.0f);
    if (v3_dot(n, v3_sub(mid, ref_center)) < 0.0f) {
        V3 tmp = b; b = c; c = tmp;
        n = v3_mul(n, -1.0f);
    }
    uint8_t em = mat_default_emiss(mat);
    uint16_t ia = mb_push_vert_raw(mb, make_vert(a, n, bake_ao(a, n, mb->arch_h, mat), part, mat, 255u, em));
    uint16_t ib = mb_push_vert_raw(mb, make_vert(b, n, bake_ao(b, n, mb->arch_h, mat), part, mat, 255u, em));
    uint16_t ic = mb_push_vert_raw(mb, make_vert(c, n, bake_ao(c, n, mb->arch_h, mat), part, mat, 255u, em));
    mb_push_idx(mb, ia);
    mb_push_idx(mb, ib);
    mb_push_idx(mb, ic);
}

/* Emits a planar/near-planar flat-shaded CCW quad (4 verts, 2 tris) facing away from `ref_center`. */
static void mb_quad_out(MeshBuilder *mb, V3 a, V3 b, V3 c, V3 d, V3 ref_center,
                        uint8_t part, uint8_t mat) {
    V3 cr1 = v3_cross(v3_sub(b, a), v3_sub(c, a));
    V3 cr2 = v3_cross(v3_sub(c, a), v3_sub(d, a));
    V3 cr  = v3_add(cr1, cr2);
    float len = v3_len(cr);
    if (len < 1e-7f) return;
    V3 n = v3_mul(cr, 1.0f / len);
    V3 mid = v3_mul(v3_add(v3_add(a, b), v3_add(c, d)), 0.25f);
    if (v3_dot(n, v3_sub(mid, ref_center)) < 0.0f) {
        V3 tmp = b; b = d; d = tmp;
        n = v3_mul(n, -1.0f);
    }
    uint8_t em = mat_default_emiss(mat);
    uint16_t ia = mb_push_vert_raw(mb, make_vert(a, n, bake_ao(a, n, mb->arch_h, mat), part, mat, 255u, em));
    uint16_t ib = mb_push_vert_raw(mb, make_vert(b, n, bake_ao(b, n, mb->arch_h, mat), part, mat, 255u, em));
    uint16_t ic = mb_push_vert_raw(mb, make_vert(c, n, bake_ao(c, n, mb->arch_h, mat), part, mat, 255u, em));
    uint16_t id = mb_push_vert_raw(mb, make_vert(d, n, bake_ao(d, n, mb->arch_h, mat), part, mat, 255u, em));
    mb_push_idx(mb, ia);
    mb_push_idx(mb, ib);
    mb_push_idx(mb, ic);
    mb_push_idx(mb, ia);
    mb_push_idx(mb, ic);
    mb_push_idx(mb, id);
}

/* -------------------------------------------------------------------------- */
/* Convex Faceted-Shard Primitives                                            */
/* -------------------------------------------------------------------------- */

static void make_basis(V3 p0, V3 p1, V3 hint, V3 *out_x, V3 *out_y, V3 *out_z) {
    V3 y = v3_norm(v3_sub(p1, p0));
    V3 h = v3_norm(hint);
    if (fabsf(v3_dot(y, h)) > 0.96f) {
        h = (fabsf(y.z) < 0.85f) ? v3(0.0f, 0.0f, 1.0f) : v3(1.0f, 0.0f, 0.0f);
    }
    V3 x = v3_norm(v3_cross(y, h));
    V3 z = v3_cross(x, y);
    *out_x = x;
    *out_y = y;
    *out_z = z;
}

/* 4-tri tetrahedron. */
static void add_tetra(MeshBuilder *mb, V3 a, V3 b, V3 c, V3 d,
                      uint8_t part, uint8_t mat) {
    V3 ctr = v3_mul(v3_add(v3_add(a, b), v3_add(c, d)), 0.25f);
    mb_tri_out(mb, a, b, c, ctr, part, mat);
    mb_tri_out(mb, a, b, d, ctr, part, mat);
    mb_tri_out(mb, b, c, d, ctr, part, mat);
    mb_tri_out(mb, c, a, d, ctr, part, mat);
}

/* 4-tri oriented spike/shard from base `p0` to tip `p1`. */
static void add_spike4(MeshBuilder *mb, V3 p0, V3 p1, V3 hint,
                       float rx, float rz, float roll,
                       uint8_t part, uint8_t mat) {
    V3 ax, ay, az;
    make_basis(p0, p1, hint, &ax, &ay, &az);
    (void)ay;
    V3 base[3];
    for (int i = 0; i < 3; ++i) {
        float ang = roll + (float)i * (EM_TWO_PI / 3.0f);
        base[i] = v3_add(p0, v3_add(v3_mul(ax, cosf(ang) * rx),
                                    v3_mul(az, sinf(ang) * rz)));
    }
    add_tetra(mb, base[0], base[1], base[2], p1, part, mat);
}

/* 12-tri (24-vert) oriented tapered box / frustum. */
static void add_taper_box(MeshBuilder *mb, V3 p0, V3 p1, V3 hint,
                          float hx0, float hz0, float hx1, float hz1,
                          uint8_t part, uint8_t mat) {
    V3 ax, ay, az;
    make_basis(p0, p1, hint, &ax, &ay, &az);
    (void)ay;
    static const float sx[4] = { -1.0f,  1.0f, 1.0f, -1.0f };
    static const float sz[4] = { -1.0f, -1.0f, 1.0f,  1.0f };
    V3 b[4], t[4];
    for (int i = 0; i < 4; ++i) {
        b[i] = v3_add(p0, v3_add(v3_mul(ax, sx[i] * hx0), v3_mul(az, sz[i] * hz0)));
        t[i] = v3_add(p1, v3_add(v3_mul(ax, sx[i] * hx1), v3_mul(az, sz[i] * hz1)));
    }
    V3 ctr = v3_lerp(p0, p1, 0.5f);
    for (int i = 0; i < 4; ++i) {
        int j = (i + 1) & 3;
        mb_quad_out(mb, b[i], b[j], t[j], t[i], ctr, part, mat);
    }
    mb_quad_out(mb, b[0], b[3], b[2], b[1], ctr, part, mat);
    mb_quad_out(mb, t[0], t[1], t[2], t[3], ctr, part, mat);
}

/* (2 * sides)-tri double-ended obsidian shard / diamond. */
static void add_bipyramid(MeshBuilder *mb, V3 p0, V3 p1, V3 hint,
                          float mid_t, float rx, float rz,
                          int sides, float roll,
                          uint8_t part, uint8_t mat) {
    if (sides < 3 || sides > 12) return;
    V3 ax, ay, az;
    make_basis(p0, p1, hint, &ax, &ay, &az);
    (void)ay;
    V3 pm = v3_lerp(p0, p1, mid_t);
    V3 ring[12];
    for (int i = 0; i < sides; ++i) {
        float ang = roll + (float)i * (EM_TWO_PI / (float)sides);
        ring[i] = v3_add(pm, v3_add(v3_mul(ax, cosf(ang) * rx),
                                    v3_mul(az, sinf(ang) * rz)));
    }
    for (int i = 0; i < sides; ++i) {
        int j = (i + 1) % sides;
        mb_tri_out(mb, p0, ring[j], ring[i], pm, part, mat);
        mb_tri_out(mb, ring[i], ring[j], p1, pm, part, mat);
    }
}

/* (4 * sides)-tri beveled crystal prism (pointed caps + quad waist). */
static void add_crystal_prism(MeshBuilder *mb, V3 p0, V3 p1, V3 hint,
                              float t0, float t1,
                              float rx0, float rz0, float rx1, float rz1,
                              int sides, float roll,
                              uint8_t part, uint8_t mat) {
    if (sides < 3 || sides > 12) return;
    V3 ax, ay, az;
    make_basis(p0, p1, hint, &ax, &ay, &az);
    (void)ay;
    V3 c0 = v3_lerp(p0, p1, t0);
    V3 c1 = v3_lerp(p0, p1, t1);
    V3 ctr = v3_lerp(c0, c1, 0.5f);
    V3 r0[12], r1[12];
    for (int i = 0; i < sides; ++i) {
        float ang = roll + (float)i * (EM_TWO_PI / (float)sides);
        float ca = cosf(ang), sa = sinf(ang);
        r0[i] = v3_add(c0, v3_add(v3_mul(ax, ca * rx0), v3_mul(az, sa * rz0)));
        r1[i] = v3_add(c1, v3_add(v3_mul(ax, ca * rx1), v3_mul(az, sa * rz1)));
    }
    for (int i = 0; i < sides; ++i) {
        int j = (i + 1) % sides;
        mb_tri_out(mb, p0, r0[j], r0[i], ctr, part, mat);
        mb_quad_out(mb, r0[i], r0[j], r1[j], r1[i], ctr, part, mat);
        mb_tri_out(mb, r1[i], r1[j], p1, ctr, part, mat);
    }
}

/* Faceted UV-gem ellipsoid: 2*segs*(rings-1) tris (quads on middle bands). */
static void add_gem_sphere(MeshBuilder *mb, V3 center,
                           float rx, float ry, float rz,
                           int segs, int rings,
                           uint8_t part, uint8_t mat) {
    if (segs < 3 || segs > 16 || rings < 2 || rings > 8) return;
    V3 bot = v3(center.x, center.y - ry, center.z);
    V3 top = v3(center.x, center.y + ry, center.z);
    V3 ring[7][16];
    for (int r = 1; r < rings; ++r) {
        float phi = -0.5f * EM_PI + EM_PI * ((float)r / (float)rings);
        float cp = cosf(phi), sp = sinf(phi);
        for (int s = 0; s < segs; ++s) {
            float th = (float)s * (EM_TWO_PI / (float)segs);
            ring[r - 1][s] = v3(center.x + cosf(th) * cp * rx,
                                center.y + sp * ry,
                                center.z + sinf(th) * cp * rz);
        }
    }
    for (int s = 0; s < segs; ++s) {
        int sn = (s + 1) % segs;
        mb_tri_out(mb, bot, ring[0][sn], ring[0][s], center, part, mat);
        for (int r = 0; r < rings - 2; ++r) {
            mb_quad_out(mb, ring[r][s], ring[r][sn], ring[r + 1][sn], ring[r + 1][s],
                        center, part, mat);
        }
        mb_tri_out(mb, ring[rings - 2][s], ring[rings - 2][sn], top, center, part, mat);
    }
}

/* 2-tri CCW unit billboard quad in [-1, 1]^2, z = 0, facing +Z. */
static void add_billboard_quad(MeshBuilder *mb) {
    V3 n = v3(0.0f, 0.0f, 1.0f);
    uint16_t i0 = mb_push_vert_raw(mb, make_vert(v3(-1.0f, -1.0f, 0.0f), n, 1.0f, 0u, ENEMY_MAT_OBSIDIAN, 0u, 0u));
    uint16_t i1 = mb_push_vert_raw(mb, make_vert(v3( 1.0f, -1.0f, 0.0f), n, 1.0f, 0u, ENEMY_MAT_OBSIDIAN, 0u, 0u));
    uint16_t i2 = mb_push_vert_raw(mb, make_vert(v3( 1.0f,  1.0f, 0.0f), n, 1.0f, 0u, ENEMY_MAT_OBSIDIAN, 0u, 0u));
    uint16_t i3 = mb_push_vert_raw(mb, make_vert(v3(-1.0f,  1.0f, 0.0f), n, 1.0f, 0u, ENEMY_MAT_OBSIDIAN, 0u, 0u));
    mb_push_idx(mb, i0); mb_push_idx(mb, i1); mb_push_idx(mb, i2);
    mb_push_idx(mb, i0); mb_push_idx(mb, i2); mb_push_idx(mb, i3);
}

/* -------------------------------------------------------------------------- */
/* Archetype 0: Cinder Skitterer (0.6 x 0.55 x 0.9 m) — 96 / 36 / 12 / 4 tris */
/* -------------------------------------------------------------------------- */

static void build_skitterer(MeshBuilder *mb, EnemyMeshSlice slices[HORDE_LOD_COUNT]) {
    const float H = 0.55f;
    const V3 UP = v3(0, 1, 0);
    const V3 FWD = v3(0, 0, 1);

    /* LOD0: 96 tris */
    mb_begin_slice(mb, H);
    /* Dart carapace (16) */
    add_crystal_prism(mb, v3(0, 0.22f, -0.32f), v3(0, 0.25f, 0.42f), UP,
                      0.28f, 0.72f, 0.16f, 0.11f, 0.20f, 0.14f, 4, 0.0f,
                      0, ENEMY_MAT_OBSIDIAN);
    /* Glowing ember dorsal spine: 3 x 6 = 18 */
    add_bipyramid(mb, v3(0, 0.30f,  0.14f), v3(0, 0.53f,  0.04f), FWD, 0.35f, 0.055f, 0.075f, 3, 0.0f, 0, ENEMY_MAT_EMBER);
    add_bipyramid(mb, v3(0, 0.30f, -0.02f), v3(0, 0.55f, -0.14f), FWD, 0.35f, 0.050f, 0.075f, 3, 0.0f, 0, ENEMY_MAT_EMBER);
    add_bipyramid(mb, v3(0, 0.27f, -0.16f), v3(0, 0.46f, -0.28f), FWD, 0.35f, 0.042f, 0.060f, 3, 0.0f, 0, ENEMY_MAT_EMBER);
    /* Side basalt carapace fins: 2 x 4 = 8 */
    for (int s = -1; s <= 1; s += 2) {
        float sx = (float)s;
        add_spike4(mb, v3(sx * 0.13f, 0.28f, 0.06f), v3(sx * 0.29f, 0.38f, -0.12f),
                   UP, 0.06f, 0.09f, 0.0f, 0, ENEMY_MAT_BASALT);
    }
    /* Forward mandibles (part 7): 2 x 4 = 8 */
    for (int s = -1; s <= 1; s += 2) {
        float sx = (float)s;
        add_spike4(mb, v3(sx * 0.11f, 0.21f, 0.28f), v3(sx * 0.06f, 0.19f, 0.45f),
                   UP, 0.045f, 0.040f, 0.0f, 7, ENEMY_MAT_OBSIDIAN);
    }
    /* Tiny cyan eye / weakpoint (part 1, head_y = 0.32): 8 */
    add_bipyramid(mb, v3(0, 0.24f, 0.27f), v3(0, 0.40f, 0.29f), FWD,
                  0.50f, 0.095f, 0.090f, 4, 0.0f, 1, ENEMY_MAT_CYAN_CORE);
    /* 4 scuttling shard-legs (parts 2..5): 4 x 8 = 32 */
    add_bipyramid(mb, v3(-0.14f, 0.24f,  0.16f), v3(-0.30f, 0.0f,  0.24f), FWD, 0.38f, 0.055f, 0.055f, 4, 0.0f, 2, ENEMY_MAT_OBSIDIAN);
    add_bipyramid(mb, v3( 0.14f, 0.24f,  0.16f), v3( 0.30f, 0.0f,  0.24f), FWD, 0.38f, 0.055f, 0.055f, 4, 0.0f, 3, ENEMY_MAT_OBSIDIAN);
    add_bipyramid(mb, v3(-0.15f, 0.22f, -0.14f), v3(-0.29f, 0.0f, -0.24f), FWD, 0.38f, 0.055f, 0.055f, 4, 0.0f, 4, ENEMY_MAT_OBSIDIAN);
    add_bipyramid(mb, v3( 0.15f, 0.22f, -0.14f), v3( 0.29f, 0.0f, -0.24f), FWD, 0.38f, 0.055f, 0.055f, 4, 0.0f, 5, ENEMY_MAT_OBSIDIAN);
    /* Tail stinger (part 6): 6 */
    add_bipyramid(mb, v3(0, 0.24f, -0.24f), v3(0, 0.38f, -0.45f), UP,
                  0.32f, 0.050f, 0.055f, 3, 0.0f, 6, ENEMY_MAT_OBSIDIAN);
    slices[0] = mb_end_slice(mb);

    /* LOD1: 36 tris */
    mb_begin_slice(mb, H);
    add_bipyramid(mb, v3(0, 0.22f, -0.34f), v3(0, 0.26f, 0.44f), UP, 0.58f, 0.21f, 0.14f, 4, 0.0f, 0, ENEMY_MAT_OBSIDIAN);
    add_spike4(mb, v3(0, 0.28f, 0.06f), v3(0, 0.54f, -0.14f), FWD, 0.075f, 0.16f, 0.0f, 0, ENEMY_MAT_EMBER);
    add_spike4(mb, v3(0, 0.26f, 0.22f), v3(0, 0.38f,  0.38f), FWD, 0.085f, 0.085f, 0.0f, 1, ENEMY_MAT_CYAN_CORE);
    add_spike4(mb, v3(-0.14f, 0.24f,  0.16f), v3(-0.30f, 0.0f,  0.24f), FWD, 0.06f, 0.06f, 0.0f, 2, ENEMY_MAT_OBSIDIAN);
    add_spike4(mb, v3( 0.14f, 0.24f,  0.16f), v3( 0.30f, 0.0f,  0.24f), FWD, 0.06f, 0.06f, 0.0f, 3, ENEMY_MAT_OBSIDIAN);
    add_spike4(mb, v3(-0.15f, 0.22f, -0.14f), v3(-0.29f, 0.0f, -0.24f), FWD, 0.06f, 0.06f, 0.0f, 4, ENEMY_MAT_OBSIDIAN);
    add_spike4(mb, v3( 0.15f, 0.22f, -0.14f), v3( 0.29f, 0.0f, -0.24f), FWD, 0.06f, 0.06f, 0.0f, 5, ENEMY_MAT_OBSIDIAN);
    add_spike4(mb, v3(0, 0.24f, -0.24f), v3(0, 0.38f, -0.45f), UP, 0.055f, 0.055f, 0.0f, 6, ENEMY_MAT_OBSIDIAN);
    slices[1] = mb_end_slice(mb);

    /* LOD2: 12 tris */
    mb_begin_slice(mb, H);
    add_bipyramid(mb, v3(0, 0.18f, -0.42f), v3(0, 0.24f, 0.44f), UP, 0.56f, 0.27f, 0.18f, 4, 0.0f, 0, ENEMY_MAT_OBSIDIAN);
    add_spike4(mb, v3(0, 0.26f, 0.08f), v3(0, 0.54f, -0.12f), FWD, 0.09f, 0.18f, 0.0f, 0, ENEMY_MAT_EMBER);
    slices[2] = mb_end_slice(mb);

    /* LOD3: 4-tri 3D dart shard (opaque PSO) */
    mb_begin_slice(mb, H);
    add_tetra(mb,
              v3( 0.00f, 0.20f,  0.44f),
              v3(-0.28f, 0.04f, -0.36f),
              v3( 0.28f, 0.04f, -0.36f),
              v3( 0.00f, 0.52f, -0.14f),
              0, ENEMY_MAT_OBSIDIAN);
    slices[3] = mb_end_slice(mb);
}

/* -------------------------------------------------------------------------- */
/* Archetype 1: Hollow Stalker (0.9 x 2.2 x 0.7 m) — 236 / 96 / 32 / 2 tris   */
/* -------------------------------------------------------------------------- */

static void build_stalker(MeshBuilder *mb, EnemyMeshSlice slices[HORDE_LOD_COUNT]) {
    const float H = 2.20f;
    const V3 FWD = v3(0, 0, 1);

    /* LOD0: 236 tris */
    mb_begin_slice(mb, H);
    /* Upper chevron torso (24) */
    add_crystal_prism(mb, v3(0, 1.04f, 0.0f), v3(0, 1.66f, 0.02f), FWD,
                      0.22f, 0.80f, 0.15f, 0.11f, 0.31f, 0.19f, 6, 0.0f,
                      0, ENEMY_MAT_OBSIDIAN);
    /* Floating pelvis shard (8) */
    add_bipyramid(mb, v3(0, 0.78f, 0.0f), v3(0, 1.02f, 0.0f), FWD,
                  0.62f, 0.19f, 0.13f, 4, 0.0f, 0, ENEMY_MAT_OBSIDIAN);
    /* Glowing ember hollow-waist core (16) */
    add_crystal_prism(mb, v3(0, 0.94f, 0.02f), v3(0, 1.38f, 0.06f), FWD,
                      0.25f, 0.75f, 0.075f, 0.085f, 0.11f, 0.13f, 4, 0.0f,
                      0, ENEMY_MAT_EMBER);
    /* Basalt chevron collar blades L/R: 2 x 12 = 24 */
    for (int s = -1; s <= 1; s += 2) {
        float sx = (float)s;
        add_taper_box(mb, v3(sx * 0.12f, 1.48f, 0.02f), v3(sx * 0.28f, 1.78f, -0.06f),
                      FWD, 0.065f, 0.11f, 0.025f, 0.055f, 0, ENEMY_MAT_BASALT);
    }
    /* Hovering cyan-core head, dia 0.44 m (r = 0.22), centered at y = 1.92 (24) */
    add_gem_sphere(mb, v3(0, 1.92f, 0.02f), 0.21f, 0.22f, 0.21f, 6, 3,
                   1, ENEMY_MAT_CYAN_CORE);
    /* Menacing obsidian crown horns framing the head: 2 x 6 = 12 */
    for (int s = -1; s <= 1; s += 2) {
        float sx = (float)s;
        add_bipyramid(mb, v3(sx * 0.20f, 1.88f, -0.02f), v3(sx * 0.27f, 2.20f, -0.10f),
                      FWD, 0.30f, 0.042f, 0.055f, 3, 0.0f, 1, ENEMY_MAT_OBSIDIAN);
    }
    /* Legs L/R (parts 2, 3): 2 x (12 + 8 + 4) = 48 */
    for (int i = 0; i < 2; ++i) {
        float sx = (i == 0) ? -1.0f : 1.0f;
        uint8_t pid = (uint8_t)(2 + i);
        add_taper_box(mb, v3(sx * 0.17f, 0.92f, 0.0f), v3(sx * 0.20f, 0.50f, 0.07f),
                      FWD, 0.085f, 0.095f, 0.055f, 0.065f, pid, ENEMY_MAT_OBSIDIAN);
        add_bipyramid(mb, v3(sx * 0.20f, 0.46f, 0.06f), v3(sx * 0.19f, 0.0f, -0.02f),
                      FWD, 0.25f, 0.070f, 0.090f, 4, 0.0f, pid, ENEMY_MAT_OBSIDIAN);
        add_spike4(mb, v3(sx * 0.20f, 0.48f, 0.08f), v3(sx * 0.20f, 0.54f, 0.20f),
                   v3(0, 1, 0), 0.040f, 0.040f, 0.0f, pid, ENEMY_MAT_EMBER);
    }
    /* Arms / scythe blades L/R (parts 4, 5): 2 x (12 + 8) = 40 */
    for (int i = 0; i < 2; ++i) {
        float sx = (i == 0) ? -1.0f : 1.0f;
        uint8_t pid = (uint8_t)(4 + i);
        add_taper_box(mb, v3(sx * 0.35f, 1.54f, 0.0f), v3(sx * 0.40f, 1.12f, -0.06f),
                      FWD, 0.058f, 0.065f, 0.042f, 0.050f, pid, ENEMY_MAT_OBSIDIAN);
        add_bipyramid(mb, v3(sx * 0.40f, 1.08f, -0.05f), v3(sx * 0.36f, 0.56f, 0.28f),
                      FWD, 0.26f, 0.040f, 0.085f, 4, 0.0f, pid, ENEMY_MAT_OBSIDIAN);
    }
    /* Floating chevron shoulder pauldrons L/R (parts 6, 7): 2 x (12 + 8) = 40 */
    for (int i = 0; i < 2; ++i) {
        float sx = (i == 0) ? -1.0f : 1.0f;
        uint8_t pid = (uint8_t)(6 + i);
        add_taper_box(mb, v3(sx * 0.28f, 1.56f, 0.0f), v3(sx * 0.44f, 1.78f, -0.04f),
                      FWD, 0.085f, 0.14f, 0.045f, 0.09f, pid, ENEMY_MAT_BASALT);
        add_bipyramid(mb, v3(sx * 0.36f, 1.68f, -0.02f), v3(sx * 0.45f, 1.98f, -0.14f),
                      FWD, 0.32f, 0.050f, 0.075f, 4, 0.0f, pid, ENEMY_MAT_OBSIDIAN);
    }
    slices[0] = mb_end_slice(mb);

    /* LOD1: 96 tris */
    mb_begin_slice(mb, H);
    add_crystal_prism(mb, v3(0, 1.02f, 0.0f), v3(0, 1.66f, 0.02f), FWD,
                      0.25f, 0.80f, 0.15f, 0.11f, 0.31f, 0.18f, 4, 0.0f, 0, ENEMY_MAT_OBSIDIAN);
    add_bipyramid(mb, v3(0, 0.78f, 0.0f), v3(0, 1.02f, 0.0f), FWD, 0.60f, 0.18f, 0.12f, 4, 0.0f, 0, ENEMY_MAT_OBSIDIAN);
    add_bipyramid(mb, v3(0, 0.96f, 0.04f), v3(0, 1.36f, 0.06f), FWD, 0.50f, 0.10f, 0.12f, 4, 0.0f, 0, ENEMY_MAT_EMBER);
    add_bipyramid(mb, v3(0, 1.70f, 0.02f), v3(0, 2.14f, 0.02f), FWD, 0.50f, 0.22f, 0.22f, 4, 0.0f, 1, ENEMY_MAT_CYAN_CORE);
    add_spike4(mb, v3(-0.20f, 1.88f, -0.02f), v3(-0.27f, 2.20f, -0.10f), FWD, 0.045f, 0.055f, 0.0f, 1, ENEMY_MAT_OBSIDIAN);
    add_spike4(mb, v3( 0.20f, 1.88f, -0.02f), v3( 0.27f, 2.20f, -0.10f), FWD, 0.045f, 0.055f, 0.0f, 1, ENEMY_MAT_OBSIDIAN);
    add_bipyramid(mb, v3(-0.18f, 0.92f, 0.0f), v3(-0.19f, 0.0f, 0.02f), FWD, 0.35f, 0.09f, 0.10f, 4, 0.0f, 2, ENEMY_MAT_OBSIDIAN);
    add_bipyramid(mb, v3( 0.18f, 0.92f, 0.0f), v3( 0.19f, 0.0f, 0.02f), FWD, 0.35f, 0.09f, 0.10f, 4, 0.0f, 3, ENEMY_MAT_OBSIDIAN);
    add_bipyramid(mb, v3(-0.36f, 1.54f, 0.0f), v3(-0.36f, 0.60f, 0.22f), FWD, 0.35f, 0.06f, 0.08f, 4, 0.0f, 4, ENEMY_MAT_OBSIDIAN);
    add_bipyramid(mb, v3( 0.36f, 1.54f, 0.0f), v3( 0.36f, 0.60f, 0.22f), FWD, 0.35f, 0.06f, 0.08f, 4, 0.0f, 5, ENEMY_MAT_OBSIDIAN);
    add_bipyramid(mb, v3(-0.28f, 1.56f, 0.0f), v3(-0.45f, 1.96f, -0.10f), FWD, 0.40f, 0.08f, 0.12f, 4, 0.0f, 6, ENEMY_MAT_BASALT);
    add_bipyramid(mb, v3( 0.28f, 1.56f, 0.0f), v3( 0.45f, 1.96f, -0.10f), FWD, 0.40f, 0.08f, 0.12f, 4, 0.0f, 7, ENEMY_MAT_BASALT);
    slices[1] = mb_end_slice(mb);

    /* LOD2: 32 tris */
    mb_begin_slice(mb, H);
    add_bipyramid(mb, v3(0, 0.80f, 0.0f), v3(0, 1.68f, 0.0f), FWD, 0.72f, 0.34f, 0.19f, 4, 0.0f, 0, ENEMY_MAT_OBSIDIAN);
    add_bipyramid(mb, v3(0, 1.70f, 0.02f), v3(0, 2.16f, 0.02f), FWD, 0.50f, 0.23f, 0.23f, 4, 0.0f, 1, ENEMY_MAT_CYAN_CORE);
    add_spike4(mb, v3(-0.18f, 0.90f, 0.0f), v3(-0.19f, 0.0f, 0.0f), FWD, 0.11f, 0.11f, 0.0f, 2, ENEMY_MAT_OBSIDIAN);
    add_spike4(mb, v3( 0.18f, 0.90f, 0.0f), v3( 0.19f, 0.0f, 0.0f), FWD, 0.11f, 0.11f, 0.0f, 3, ENEMY_MAT_OBSIDIAN);
    add_spike4(mb, v3(-0.28f, 1.52f, 0.0f), v3(-0.45f, 1.94f, -0.06f), FWD, 0.09f, 0.12f, 0.0f, 6, ENEMY_MAT_OBSIDIAN);
    add_spike4(mb, v3( 0.28f, 1.52f, 0.0f), v3( 0.45f, 1.94f, -0.06f), FWD, 0.09f, 0.12f, 0.0f, 7, ENEMY_MAT_OBSIDIAN);
    slices[2] = mb_end_slice(mb);

    /* LOD3: 2-tri unit billboard quad (hemi-oct impostor / S-LOD2) */
    mb_begin_slice(mb, H);
    add_billboard_quad(mb);
    slices[3] = mb_end_slice(mb);
}

/* -------------------------------------------------------------------------- */
/* Archetype 2: Rift Manta (2.8 x 0.45 x 2.4 m) — 140 / 52 / 16 / 2 tris      */
/* -------------------------------------------------------------------------- */

static void build_manta(MeshBuilder *mb, EnemyMeshSlice slices[HORDE_LOD_COUNT]) {
    const float H = 0.45f;
    const V3 UP = v3(0, 1, 0);

    /* LOD0: 140 tris */
    mb_begin_slice(mb, H);
    /* Sleek flattened fuselage (16) */
    add_crystal_prism(mb, v3(0, 0.22f, -0.58f), v3(0, 0.24f, 0.92f), UP,
                      0.25f, 0.72f, 0.26f, 0.11f, 0.34f, 0.15f, 4, 0.0f,
                      0, ENEMY_MAT_OBSIDIAN);
    /* Dorsal ridge (basalt + ember): 2 x 8 = 16 */
    add_bipyramid(mb, v3(0, 0.32f, -0.25f), v3(0, 0.36f, 0.55f), UP,
                  0.55f, 0.12f, 0.09f, 4, 0.0f, 0, ENEMY_MAT_BASALT);
    add_bipyramid(mb, v3(0, 0.35f, -0.45f), v3(0, 0.39f, 0.22f), UP,
                  0.50f, 0.06f, 0.06f, 4, 0.0f, 0, ENEMY_MAT_EMBER);
    /* Ventral cyan diamond weakpoint (part 1, head_y = 0.10, head_r = 0.42): 16 */
    add_crystal_prism(mb, v3(0, 0.10f, -0.36f), v3(0, 0.10f, 0.48f), UP,
                      0.35f, 0.65f, 0.34f, 0.095f, 0.34f, 0.095f, 4, 0.0f,
                      1, ENEMY_MAT_CYAN_CORE);
    /* Inner articulated wings L/R (parts 2, 3): 2 x (12 + 6) = 36 */
    for (int i = 0; i < 2; ++i) {
        float sx = (i == 0) ? -1.0f : 1.0f;
        uint8_t pid = (uint8_t)(2 + i);
        add_taper_box(mb, v3(sx * 0.22f, 0.24f, 0.18f), v3(sx * 0.84f, 0.26f, -0.06f),
                      UP, 0.42f, 0.065f, 0.28f, 0.045f, pid, ENEMY_MAT_OBSIDIAN);
        add_bipyramid(mb, v3(sx * 0.28f, 0.22f, -0.22f), v3(sx * 0.80f, 0.24f, -0.34f),
                      UP, 0.45f, 0.065f, 0.032f, 3, 0.0f, pid, ENEMY_MAT_EMBER);
    }
    /* Outer swept crescent wingtips L/R (parts 4, 5): 2 x (12 + 4) = 32 */
    for (int i = 0; i < 2; ++i) {
        float sx = (i == 0) ? -1.0f : 1.0f;
        uint8_t pid = (uint8_t)(4 + i);
        add_taper_box(mb, v3(sx * 0.82f, 0.26f, -0.06f), v3(sx * 1.24f, 0.30f, -0.44f),
                      UP, 0.24f, 0.040f, 0.10f, 0.022f, pid, ENEMY_MAT_OBSIDIAN);
        add_spike4(mb, v3(sx * 1.20f, 0.29f, -0.40f), v3(sx * 1.40f, 0.33f, -0.78f),
                   UP, 0.085f, 0.025f, 0.0f, pid, ENEMY_MAT_BASALT);
    }
    /* Segmented whip tail (part 6): 2 x 8 = 16 */
    add_bipyramid(mb, v3(0, 0.22f, -0.50f), v3(0, 0.23f, -0.96f), UP,
                  0.30f, 0.075f, 0.045f, 4, 0.0f, 6, ENEMY_MAT_OBSIDIAN);
    add_bipyramid(mb, v3(0, 0.23f, -0.92f), v3(0, 0.26f, -1.20f), UP,
                  0.35f, 0.055f, 0.032f, 4, 0.0f, 6, ENEMY_MAT_EMBER);
    /* Forward cephalic horns L/R (part 7): 2 x 4 = 8 */
    for (int s = -1; s <= 1; s += 2) {
        float sx = (float)s;
        add_spike4(mb, v3(sx * 0.20f, 0.24f, 0.68f), v3(sx * 0.34f, 0.26f, 1.18f),
                   UP, 0.085f, 0.045f, 0.0f, 7, ENEMY_MAT_OBSIDIAN);
    }
    slices[0] = mb_end_slice(mb);

    /* LOD1: 52 tris */
    mb_begin_slice(mb, H);
    add_bipyramid(mb, v3(0, 0.22f, -0.58f), v3(0, 0.24f, 0.94f), UP, 0.52f, 0.34f, 0.16f, 4, 0.0f, 0, ENEMY_MAT_OBSIDIAN);
    add_bipyramid(mb, v3(0, 0.10f, -0.36f), v3(0, 0.10f, 0.48f), UP, 0.50f, 0.36f, 0.10f, 4, 0.0f, 1, ENEMY_MAT_CYAN_CORE);
    add_bipyramid(mb, v3(-0.20f, 0.24f, 0.16f), v3(-0.88f, 0.26f, -0.08f), UP, 0.35f, 0.40f, 0.065f, 4, 0.0f, 2, ENEMY_MAT_OBSIDIAN);
    add_bipyramid(mb, v3( 0.20f, 0.24f, 0.16f), v3( 0.88f, 0.26f, -0.08f), UP, 0.35f, 0.40f, 0.065f, 4, 0.0f, 3, ENEMY_MAT_OBSIDIAN);
    add_spike4(mb, v3(-0.82f, 0.26f, -0.06f), v3(-1.40f, 0.32f, -0.76f), UP, 0.24f, 0.045f, 0.0f, 4, ENEMY_MAT_OBSIDIAN);
    add_spike4(mb, v3( 0.82f, 0.26f, -0.06f), v3( 1.40f, 0.32f, -0.76f), UP, 0.24f, 0.045f, 0.0f, 5, ENEMY_MAT_OBSIDIAN);
    add_spike4(mb, v3(0, 0.22f, -0.50f), v3(0, 0.25f, -1.20f), UP, 0.08f, 0.05f, 0.0f, 6, ENEMY_MAT_EMBER);
    add_spike4(mb, v3(-0.20f, 0.24f, 0.68f), v3(-0.34f, 0.26f, 1.18f), UP, 0.085f, 0.045f, 0.0f, 7, ENEMY_MAT_OBSIDIAN);
    add_spike4(mb, v3( 0.20f, 0.24f, 0.68f), v3( 0.34f, 0.26f, 1.18f), UP, 0.085f, 0.045f, 0.0f, 7, ENEMY_MAT_OBSIDIAN);
    slices[1] = mb_end_slice(mb);

    /* LOD2: 16 tris */
    mb_begin_slice(mb, H);
    add_tetra(mb, v3(0, 0.24f, 1.10f), v3(-0.32f, 0.22f, -0.25f), v3(0.32f, 0.22f, -0.25f), v3(0, 0.38f, -1.10f), 0, ENEMY_MAT_OBSIDIAN);
    add_tetra(mb, v3(0, 0.02f, 0.05f), v3(-0.36f, 0.16f, 0.05f), v3(0.36f, 0.16f, 0.05f), v3(0, 0.14f, 0.50f), 1, ENEMY_MAT_CYAN_CORE);
    add_spike4(mb, v3(-0.18f, 0.24f, 0.16f), v3(-1.38f, 0.30f, -0.68f), UP, 0.42f, 0.07f, 0.0f, 2, ENEMY_MAT_OBSIDIAN);
    add_spike4(mb, v3( 0.18f, 0.24f, 0.16f), v3( 1.38f, 0.30f, -0.68f), UP, 0.42f, 0.07f, 0.0f, 3, ENEMY_MAT_OBSIDIAN);
    slices[2] = mb_end_slice(mb);

    /* LOD3: 2-tri unit billboard quad */
    mb_begin_slice(mb, H);
    add_billboard_quad(mb);
    slices[3] = mb_end_slice(mb);
}

/* -------------------------------------------------------------------------- */
/* Archetype 3: Rift Bearer (1.5 x 2.6 x 1.5 m) — 216 / 88 / 28 / 2 tris      */
/* -------------------------------------------------------------------------- */

static void build_bearer(MeshBuilder *mb, EnemyMeshSlice slices[HORDE_LOD_COUNT]) {
    const float H = 2.60f;
    const float CY = 1.45f;
    const V3 FWD = v3(0, 0, 1);

    /* LOD0: 216 tris */
    mb_begin_slice(mb, H);
    /* Huge pulsing dia 1.1 m (r = 0.55) cyan orb (part 1): 48 */
    add_gem_sphere(mb, v3(0, CY, 0), 0.55f, 0.55f, 0.55f, 8, 4,
                   1, ENEMY_MAT_CYAN_CORE);
    /* Crown & nadir obsidian anchor spires (part 0): 2 x 16 = 32 */
    add_crystal_prism(mb, v3(0, 2.06f, 0), v3(0, 2.60f, 0), FWD,
                      0.24f, 0.58f, 0.22f, 0.22f, 0.14f, 0.14f, 4, 0.0f,
                      0, ENEMY_MAT_OBSIDIAN);
    add_crystal_prism(mb, v3(0, 0.04f, 0), v3(0, 0.82f, 0), FWD,
                      0.45f, 0.80f, 0.12f, 0.12f, 0.22f, 0.22f, 4, 0.0f,
                      0, ENEMY_MAT_OBSIDIAN);
    /* 4 orbiting curved obsidian rib-shards cradling the orb (parts 2..5): 4 x 24 = 96 */
    for (int i = 0; i < 4; ++i) {
        float ang = (float)i * (0.5f * EM_PI);
        float ca = cosf(ang), sa = sinf(ang);
        V3 rad = v3(ca, 0.0f, sa);
        V3 p_bot = v3(ca * 0.34f, CY - 0.72f, sa * 0.34f);
        V3 p_mid = v3(ca * 0.70f, CY,         sa * 0.70f);
        V3 p_top = v3(ca * 0.34f, CY + 0.72f, sa * 0.34f);
        uint8_t pid = (uint8_t)(2 + i);
        add_taper_box(mb, p_bot, p_mid, rad, 0.055f, 0.040f, 0.11f, 0.065f, pid, ENEMY_MAT_OBSIDIAN);
        add_taper_box(mb, p_mid, p_top, rad, 0.11f,  0.065f, 0.050f, 0.038f, pid, ENEMY_MAT_OBSIDIAN);
    }
    /* Counter-rotating equatorial ember shards (part 6): 4 x 6 = 24 */
    for (int i = 0; i < 4; ++i) {
        float ang = ((float)i + 0.5f) * (0.5f * EM_PI);
        float ca = cosf(ang), sa = sinf(ang);
        V3 p0 = v3(ca * 0.66f, CY - 0.16f, sa * 0.66f);
        V3 p1 = v3(ca * 0.66f, CY + 0.16f, sa * 0.66f);
        add_bipyramid(mb, p0, p1, v3(ca, 0, sa), 0.50f, 0.11f, 0.065f, 3, 0.0f, 6, ENEMY_MAT_EMBER);
    }
    /* Upper/lower halo fin shards (part 7): 4 x 4 = 16 */
    for (int i = 0; i < 4; ++i) {
        float ang = ((float)i + 0.5f) * (0.5f * EM_PI);
        float ca = cosf(ang), sa = sinf(ang);
        float y_dir = (i & 1) ? 1.0f : -1.0f;
        add_spike4(mb, v3(ca * 0.28f, CY + y_dir * 0.66f, sa * 0.28f),
                   v3(ca * 0.56f, CY + y_dir * 0.96f, sa * 0.56f),
                   v3(0, 1, 0), 0.075f, 0.055f, 0.0f, 7, ENEMY_MAT_BASALT);
    }
    slices[0] = mb_end_slice(mb);

    /* LOD1: 88 tris */
    mb_begin_slice(mb, H);
    add_gem_sphere(mb, v3(0, CY, 0), 0.55f, 0.55f, 0.55f, 6, 3, 1, ENEMY_MAT_CYAN_CORE);
    add_bipyramid(mb, v3(0, 2.04f, 0), v3(0, 2.60f, 0), FWD, 0.35f, 0.20f, 0.20f, 4, 0.0f, 0, ENEMY_MAT_OBSIDIAN);
    add_bipyramid(mb, v3(0, 0.04f, 0), v3(0, 0.84f, 0), FWD, 0.65f, 0.20f, 0.20f, 4, 0.0f, 0, ENEMY_MAT_OBSIDIAN);
    for (int i = 0; i < 4; ++i) {
        float ang = (float)i * (0.5f * EM_PI);
        float ca = cosf(ang), sa = sinf(ang);
        add_bipyramid(mb, v3(ca * 0.64f, CY - 0.68f, sa * 0.64f),
                      v3(ca * 0.64f, CY + 0.68f, sa * 0.64f),
                      v3(ca, 0, sa), 0.50f, 0.12f, 0.09f, 4, 0.0f,
                      (uint8_t)(2 + i), ENEMY_MAT_OBSIDIAN);
        float ea = ang + 0.25f * EM_PI;
        float ec = cosf(ea), es = sinf(ea);
        add_spike4(mb, v3(ec * 0.64f, CY - 0.12f, es * 0.64f),
                   v3(ec * 0.68f, CY + 0.18f, es * 0.68f),
                   v3(ec, 0, es), 0.09f, 0.07f, 0.0f, 6, ENEMY_MAT_EMBER);
    }
    slices[1] = mb_end_slice(mb);

    /* LOD2: 28 tris */
    mb_begin_slice(mb, H);
    add_bipyramid(mb, v3(0, CY - 0.56f, 0), v3(0, CY + 0.56f, 0), FWD, 0.50f, 0.56f, 0.56f, 4, 0.0f, 1, ENEMY_MAT_CYAN_CORE);
    add_spike4(mb, v3(0, 2.02f, 0), v3(0, 2.58f, 0), FWD, 0.22f, 0.22f, 0.0f, 0, ENEMY_MAT_OBSIDIAN);
    for (int i = 0; i < 4; ++i) {
        float ang = (float)i * (0.5f * EM_PI);
        float ca = cosf(ang), sa = sinf(ang);
        add_spike4(mb, v3(ca * 0.64f, CY - 0.62f, sa * 0.64f),
                   v3(ca * 0.64f, CY + 0.66f, sa * 0.64f),
                   v3(ca, 0, sa), 0.13f, 0.10f, 0.0f, (uint8_t)(2 + i), ENEMY_MAT_OBSIDIAN);
    }
    slices[2] = mb_end_slice(mb);

    /* LOD3: 2-tri unit billboard quad */
    mb_begin_slice(mb, H);
    add_billboard_quad(mb);
    slices[3] = mb_end_slice(mb);
}

/* -------------------------------------------------------------------------- */
/* Archetype 4: Obsidian Colossus (4.2 x 6.5 x 2.8 m) — 612 / 240 / 80 / 2    */
/* -------------------------------------------------------------------------- */

static void build_colossus(MeshBuilder *mb, EnemyMeshSlice slices[HORDE_LOD_COUNT]) {
    const float H = 6.50f;
    const V3 FWD = v3(0, 0, 1);
    const V3 UP  = v3(0, 1, 0);

    /* LOD0: 612 tris */
    mb_begin_slice(mb, H);

    /* Giant dia 1.2 m (r = 0.60) glowing cyan chest core (part 1, head_y = 3.80): 60 */
    add_gem_sphere(mb, v3(0, 3.80f, 0.36f), 0.60f, 0.60f, 0.60f, 10, 4,
                   1, ENEMY_MAT_CYAN_CORE);

    /* Monolith torso & pelvis (part 0, basalt): 4 x 12 = 48 */
    add_taper_box(mb, v3(0, 2.75f, -0.38f), v3(0, 4.95f, -0.28f), FWD,
                  0.92f, 0.56f, 1.24f, 0.64f, 0, ENEMY_MAT_BASALT);
    add_taper_box(mb, v3(0, 4.45f,  0.02f), v3(0, 5.10f, -0.04f), FWD,
                  1.28f, 0.72f, 1.05f, 0.58f, 0, ENEMY_MAT_BASALT);
    add_taper_box(mb, v3(0, 2.40f, -0.05f), v3(0, 3.18f,  0.05f), FWD,
                  0.78f, 0.56f, 0.96f, 0.66f, 0, ENEMY_MAT_BASALT);
    add_taper_box(mb, v3(0, 1.95f, -0.02f), v3(0, 2.52f,  0.00f), FWD,
                  0.68f, 0.52f, 1.08f, 0.62f, 0, ENEMY_MAT_BASALT);

    /* 6 obsidian rib-cage struts framing the chest core (3 L, 3 R): 6 x 12 = 72 */
    for (int s = -1; s <= 1; s += 2) {
        float sx = (float)s;
        for (int r = 0; r < 3; ++r) {
            float ry = 3.30f + (float)r * 0.48f;
            float x0 = sx * (0.98f + (float)r * 0.10f);
            float x1 = sx * (0.58f + (r == 1 ? 0.08f : 0.0f));
            add_taper_box(mb, v3(x0, ry - 0.08f, -0.02f), v3(x1, ry + 0.08f, 0.78f),
                          UP, 0.12f, 0.14f, 0.075f, 0.09f, 0, ENEMY_MAT_OBSIDIAN);
        }
    }

    /* Ember furnace seams (waist, sternum, 2 flank vents, dorsal spine): 5 x 12 = 60 */
    add_taper_box(mb, v3(0, 2.48f, 0.02f), v3(0, 2.74f, 0.06f), FWD,
                  0.84f, 0.60f, 0.86f, 0.62f, 0, ENEMY_MAT_EMBER);
    add_taper_box(mb, v3(0, 2.95f, 0.52f), v3(0, 3.32f, 0.66f), FWD,
                  0.16f, 0.12f, 0.24f, 0.14f, 0, ENEMY_MAT_EMBER);
    add_taper_box(mb, v3(-0.98f, 3.15f, -0.18f), v3(-1.12f, 4.45f, -0.12f), FWD,
                  0.11f, 0.20f, 0.13f, 0.22f, 0, ENEMY_MAT_EMBER);
    add_taper_box(mb, v3( 0.98f, 3.15f, -0.18f), v3( 1.12f, 4.45f, -0.12f), FWD,
                  0.11f, 0.20f, 0.13f, 0.22f, 0, ENEMY_MAT_EMBER);
    add_taper_box(mb, v3(0, 2.90f, -0.92f), v3(0, 4.85f, -0.88f), FWD,
                  0.18f, 0.14f, 0.22f, 0.14f, 0, ENEMY_MAT_EMBER);

    /* Horned monolith head + ember visor: 16 + 12 = 28 */
    add_crystal_prism(mb, v3(0, 4.95f, 0.18f), v3(0, 5.78f, 0.26f), FWD,
                      0.22f, 0.78f, 0.36f, 0.34f, 0.44f, 0.38f, 4, 0.0f,
                      0, ENEMY_MAT_OBSIDIAN);
    add_taper_box(mb, v3(-0.32f, 5.38f, 0.56f), v3(0.32f, 5.38f, 0.56f), UP,
                  0.07f, 0.08f, 0.07f, 0.08f, 0, ENEMY_MAT_EMBER);

    /* 2 massive sweeping curved horns (2 segments each): 4 x 12 = 48 */
    for (int s = -1; s <= 1; s += 2) {
        float sx = (float)s;
        V3 h0 = v3(sx * 0.36f, 5.42f,  0.18f);
        V3 h1 = v3(sx * 0.88f, 5.95f, -0.02f);
        V3 h2 = v3(sx * 1.12f, 6.50f,  0.34f);
        add_taper_box(mb, h0, h1, FWD, 0.18f, 0.18f, 0.12f, 0.12f, 0, ENEMY_MAT_OBSIDIAN);
        add_taper_box(mb, h1, h2, FWD, 0.12f, 0.12f, 0.03f, 0.03f, 0, ENEMY_MAT_OBSIDIAN);
    }

    /* 2 dorsal monolith buttress fins: 2 x 12 = 24 */
    for (int s = -1; s <= 1; s += 2) {
        float sx = (float)s;
        add_taper_box(mb, v3(sx * 0.62f, 3.95f, -0.76f), v3(sx * 0.92f, 5.65f, -1.28f),
                      FWD, 0.18f, 0.28f, 0.06f, 0.12f, 0, ENEMY_MAT_BASALT);
    }

    /* Heavy striding legs L/R (parts 2, 3): 2 x (12 + 8 + 12 + 12 + 8) = 104 */
    for (int i = 0; i < 2; ++i) {
        float sx = (i == 0) ? -1.0f : 1.0f;
        uint8_t pid = (uint8_t)(2 + i);
        add_taper_box(mb, v3(sx * 0.90f, 2.35f, 0.0f), v3(sx * 0.98f, 1.25f, 0.14f),
                      FWD, 0.42f, 0.46f, 0.34f, 0.38f, pid, ENEMY_MAT_BASALT);
        add_bipyramid(mb, v3(sx * 0.98f, 1.12f, 0.42f), v3(sx * 0.98f, 1.62f, 0.56f),
                      FWD, 0.45f, 0.26f, 0.20f, 4, 0.0f, pid, ENEMY_MAT_OBSIDIAN);
        add_taper_box(mb, v3(sx * 0.98f, 1.22f, 0.12f), v3(sx * 1.02f, 0.28f, -0.02f),
                      FWD, 0.36f, 0.40f, 0.44f, 0.48f, pid, ENEMY_MAT_BASALT);
        add_taper_box(mb, v3(sx * 1.02f, 0.0f, 0.12f), v3(sx * 1.02f, 0.34f, 0.12f),
                      FWD, 0.54f, 0.72f, 0.44f, 0.52f, pid, ENEMY_MAT_OBSIDIAN);
        add_bipyramid(mb, v3(sx * 1.00f, 0.42f, 0.44f), v3(sx * 0.98f, 1.08f, 0.48f),
                      FWD, 0.50f, 0.10f, 0.09f, 4, 0.0f, pid, ENEMY_MAT_EMBER);
    }

    /* Floating shoulder pauldrons & massive gauntlets (part 4): 2 x (12*4 + 6) = 108 */
    for (int s = -1; s <= 1; s += 2) {
        float sx = (float)s;
        add_taper_box(mb, v3(sx * 1.26f, 4.18f, 0.0f), v3(sx * 1.98f, 4.92f, -0.06f),
                      FWD, 0.42f, 0.68f, 0.30f, 0.54f, 4, ENEMY_MAT_BASALT);
        add_taper_box(mb, v3(sx * 1.62f, 4.78f, -0.04f), v3(sx * 2.08f, 5.52f, -0.22f),
                      FWD, 0.22f, 0.36f, 0.06f, 0.12f, 4, ENEMY_MAT_OBSIDIAN);
        add_taper_box(mb, v3(sx * 1.68f, 4.02f, 0.02f), v3(sx * 1.82f, 2.75f, 0.16f),
                      FWD, 0.30f, 0.34f, 0.26f, 0.30f, 4, ENEMY_MAT_BASALT);
        add_taper_box(mb, v3(sx * 1.82f, 2.62f, 0.20f), v3(sx * 1.72f, 1.38f, 0.58f),
                      FWD, 0.34f, 0.40f, 0.42f, 0.48f, 4, ENEMY_MAT_OBSIDIAN);
        add_bipyramid(mb, v3(sx * 1.72f, 1.50f, 0.96f), v3(sx * 1.72f, 2.15f, 0.84f),
                      FWD, 0.45f, 0.18f, 0.14f, 3, 0.0f, 4, ENEMY_MAT_EMBER);
    }

    /* 3 breakable glowing cyan part_mask crystals (parts 5, 6, 7): 3 x (16 + 4) = 60 */
    const V3 c_base[3] = {
        v3(-1.52f, 4.72f,  0.24f),
        v3( 1.52f, 4.72f,  0.24f),
        v3( 0.00f, 5.32f, -0.42f),
    };
    const V3 c_tip[3] = {
        v3(-1.76f, 5.88f,  0.34f),
        v3( 1.76f, 5.88f,  0.34f),
        v3( 0.00f, 6.46f, -0.58f),
    };
    for (int i = 0; i < 3; ++i) {
        uint8_t pid = (uint8_t)(5 + i);
        add_crystal_prism(mb, c_base[i], c_tip[i], FWD,
                          0.22f, 0.68f, 0.24f, 0.24f, 0.19f, 0.19f, 4, 0.35f,
                          pid, ENEMY_MAT_CYAN_CORE);
        V3 off = (i == 0) ? v3(-0.24f, 0.05f, 0.16f)
               : (i == 1) ? v3( 0.24f, 0.05f, 0.16f)
                          : v3( 0.22f, 0.05f, -0.14f);
        add_spike4(mb, v3_add(c_base[i], v3_mul(off, 0.4f)),
                   v3_add(v3_lerp(c_base[i], c_tip[i], 0.62f), off),
                   FWD, 0.12f, 0.12f, 0.0f, pid, ENEMY_MAT_CYAN_CORE);
    }
    slices[0] = mb_end_slice(mb);

    /* LOD1: 240 tris */
    mb_begin_slice(mb, H);
    add_gem_sphere(mb, v3(0, 3.80f, 0.38f), 0.60f, 0.60f, 0.60f, 6, 3, 1, ENEMY_MAT_CYAN_CORE);
    add_taper_box(mb, v3(0, 2.75f, -0.22f), v3(0, 5.05f, -0.12f), FWD, 0.94f, 0.64f, 1.24f, 0.70f, 0, ENEMY_MAT_BASALT);
    add_taper_box(mb, v3(0, 1.95f, -0.02f), v3(0, 2.75f,  0.02f), FWD, 0.72f, 0.54f, 1.02f, 0.62f, 0, ENEMY_MAT_BASALT);
    add_taper_box(mb, v3(-1.02f, 3.35f, 0.10f), v3(-0.62f, 4.25f, 0.74f), UP, 0.16f, 0.18f, 0.12f, 0.14f, 0, ENEMY_MAT_OBSIDIAN);
    add_taper_box(mb, v3( 1.02f, 3.35f, 0.10f), v3( 0.62f, 4.25f, 0.74f), UP, 0.16f, 0.18f, 0.12f, 0.14f, 0, ENEMY_MAT_OBSIDIAN);
    add_taper_box(mb, v3(0, 2.50f, 0.04f), v3(0, 2.78f, 0.06f), FWD, 0.88f, 0.62f, 0.90f, 0.64f, 0, ENEMY_MAT_EMBER);
    add_bipyramid(mb, v3(0, 4.95f, 0.18f), v3(0, 5.80f, 0.24f), FWD, 0.50f, 0.44f, 0.38f, 4, 0.0f, 0, ENEMY_MAT_OBSIDIAN);
    add_bipyramid(mb, v3(-0.36f, 5.42f, 0.16f), v3(-1.12f, 6.50f, 0.30f), FWD, 0.35f, 0.18f, 0.18f, 4, 0.0f, 0, ENEMY_MAT_OBSIDIAN);
    add_bipyramid(mb, v3( 0.36f, 5.42f, 0.16f), v3( 1.12f, 6.50f, 0.30f), FWD, 0.35f, 0.18f, 0.18f, 4, 0.0f, 0, ENEMY_MAT_OBSIDIAN);
    for (int i = 0; i < 2; ++i) {
        float sx = (i == 0) ? -1.0f : 1.0f;
        uint8_t pid = (uint8_t)(2 + i);
        add_taper_box(mb, v3(sx * 0.92f, 2.35f, 0.0f), v3(sx * 0.98f, 1.20f, 0.10f), FWD, 0.42f, 0.46f, 0.36f, 0.40f, pid, ENEMY_MAT_BASALT);
        add_taper_box(mb, v3(sx * 0.98f, 1.20f, 0.08f), v3(sx * 1.02f, 0.0f, 0.06f), FWD, 0.38f, 0.42f, 0.50f, 0.62f, pid, ENEMY_MAT_OBSIDIAN);
        add_taper_box(mb, v3(sx * 1.26f, 4.18f, 0.0f), v3(sx * 2.04f, 5.25f, -0.10f), FWD, 0.42f, 0.66f, 0.20f, 0.40f, 4, ENEMY_MAT_BASALT);
        add_taper_box(mb, v3(sx * 1.72f, 4.00f, 0.06f), v3(sx * 1.74f, 1.40f, 0.52f), FWD, 0.32f, 0.36f, 0.42f, 0.46f, 4, ENEMY_MAT_OBSIDIAN);
    }
    for (int i = 0; i < 3; ++i) {
        add_bipyramid(mb, c_base[i], c_tip[i], FWD, 0.40f, 0.26f, 0.26f, 6, 0.0f,
                      (uint8_t)(5 + i), ENEMY_MAT_CYAN_CORE);
    }
    slices[1] = mb_end_slice(mb);

    /* LOD2: 80 tris */
    mb_begin_slice(mb, H);
    add_bipyramid(mb, v3(0, 3.18f, 0.42f), v3(0, 4.42f, 0.42f), FWD, 0.50f, 0.62f, 0.62f, 4, 0.0f, 1, ENEMY_MAT_CYAN_CORE);
    add_taper_box(mb, v3(0, 2.00f, -0.12f), v3(0, 5.35f, -0.08f), FWD, 0.92f, 0.62f, 1.28f, 0.72f, 0, ENEMY_MAT_BASALT);
    add_spike4(mb, v3(-0.36f, 5.30f, 0.10f), v3(-1.10f, 6.48f, 0.26f), FWD, 0.22f, 0.22f, 0.0f, 0, ENEMY_MAT_OBSIDIAN);
    add_spike4(mb, v3( 0.36f, 5.30f, 0.10f), v3( 1.10f, 6.48f, 0.26f), FWD, 0.22f, 0.22f, 0.0f, 0, ENEMY_MAT_OBSIDIAN);
    add_taper_box(mb, v3(-0.96f, 2.30f, 0.0f), v3(-1.00f, 0.0f, 0.04f), FWD, 0.44f, 0.48f, 0.48f, 0.56f, 2, ENEMY_MAT_OBSIDIAN);
    add_taper_box(mb, v3( 0.96f, 2.30f, 0.0f), v3( 1.00f, 0.0f, 0.04f), FWD, 0.44f, 0.48f, 0.48f, 0.56f, 3, ENEMY_MAT_OBSIDIAN);
    add_bipyramid(mb, v3(-1.72f, 1.50f, 0.32f), v3(-1.82f, 5.20f, -0.06f), FWD, 0.68f, 0.46f, 0.54f, 4, 0.0f, 4, ENEMY_MAT_BASALT);
    add_bipyramid(mb, v3( 1.72f, 1.50f, 0.32f), v3( 1.82f, 5.20f, -0.06f), FWD, 0.68f, 0.46f, 0.54f, 4, 0.0f, 4, ENEMY_MAT_BASALT);
    for (int i = 0; i < 3; ++i) {
        add_spike4(mb, c_base[i], c_tip[i], FWD, 0.28f, 0.28f, 0.0f,
                   (uint8_t)(5 + i), ENEMY_MAT_CYAN_CORE);
    }
    slices[2] = mb_end_slice(mb);

    /* LOD3: 2-tri unit billboard quad */
    mb_begin_slice(mb, H);
    add_billboard_quad(mb);
    slices[3] = mb_end_slice(mb);
}

/* -------------------------------------------------------------------------- */
/* PartPivot[40] Bank (8 parts x 5 archetypes, integer freq_mul for wrap!)    */
/* -------------------------------------------------------------------------- */

static void fill_part_pivots(PartPivotC piv[HORDE_TOTAL_PIVOTS]) {
    /* 0: Cinder Skitterer */
    PartPivotC *p = &piv[HORDE_ARCH_SKITTERER * HORDE_PARTS_PER_ARCH];
    p[0] = make_pivot( 0.00f, 0.24f,  0.00f, 0.0f,  0.07f, 0.0f,  2.0f, 0.025f);
    p[1] = make_pivot( 0.00f, 0.32f,  0.00f, 6.0f,  0.10f, 0.0f,  2.0f, 0.025f);
    p[2] = make_pivot(-0.14f, 0.22f,  0.16f, 0.0f,  0.55f, 0.0f,  2.0f, 0.0f);
    p[3] = make_pivot( 0.14f, 0.22f,  0.16f, 0.0f,  0.55f, EM_PI, 2.0f, 0.0f);
    p[4] = make_pivot(-0.15f, 0.20f, -0.14f, 0.0f,  0.55f, EM_PI, 2.0f, 0.0f);
    p[5] = make_pivot( 0.15f, 0.20f, -0.14f, 0.0f,  0.55f, 0.0f,  2.0f, 0.0f);
    p[6] = make_pivot( 0.00f, 0.26f, -0.24f, 1.0f,  0.28f, 0.5f,  2.0f, 0.020f);
    p[7] = make_pivot( 0.00f, 0.22f,  0.28f, 1.0f,  0.14f, 1.0f,  2.0f, 0.015f);

    /* 1: Hollow Stalker */
    p = &piv[HORDE_ARCH_STALKER * HORDE_PARTS_PER_ARCH];
    p[0] = make_pivot( 0.00f, 1.25f, 0.00f, 1.0f,  0.10f, 0.0f,  1.0f, 0.045f);
    p[1] = make_pivot( 0.00f, 1.92f, 0.00f, 3.0f,  0.045f, 0.4f, 1.0f, 0.0f);
    p[2] = make_pivot(-0.18f, 0.92f, 0.00f, 0.0f,  0.48f, 0.0f,  1.0f, 0.0f);
    p[3] = make_pivot( 0.18f, 0.92f, 0.00f, 0.0f,  0.48f, EM_PI, 1.0f, 0.0f);
    p[4] = make_pivot(-0.36f, 1.54f, 0.00f, 0.0f,  0.42f, EM_PI, 1.0f, 0.020f);
    p[5] = make_pivot( 0.36f, 1.54f, 0.00f, 0.0f,  0.42f, 0.0f,  1.0f, 0.020f);
    p[6] = make_pivot(-0.34f, 1.66f, 0.00f, 2.0f,  0.12f, 0.2f,  1.0f, 0.050f);
    p[7] = make_pivot( 0.34f, 1.66f, 0.00f, 2.0f, -0.12f, 0.2f,  1.0f, 0.050f);

    /* 2: Rift Manta (mode 4 flap Z: +amp lifts +X wing, -amp lifts -X wing) */
    p = &piv[HORDE_ARCH_MANTA * HORDE_PARTS_PER_ARCH];
    p[0] = make_pivot( 0.00f, 0.22f,  0.00f, 0.0f,  0.08f,  0.00f, 1.0f, 0.08f);
    p[1] = make_pivot( 0.00f, 0.10f,  0.00f, 6.0f,  0.10f,  0.00f, 2.0f, 0.08f);
    p[2] = make_pivot(-0.22f, 0.24f,  0.05f, 4.0f, -0.34f,  0.00f, 1.0f, 0.06f);
    p[3] = make_pivot( 0.22f, 0.24f,  0.05f, 4.0f,  0.34f,  0.00f, 1.0f, 0.06f);
    p[4] = make_pivot(-0.28f, 0.24f,  0.00f, 4.0f, -0.48f, -0.28f, 1.0f, 0.06f);
    p[5] = make_pivot( 0.28f, 0.24f,  0.00f, 4.0f,  0.48f, -0.28f, 1.0f, 0.06f);
    p[6] = make_pivot( 0.00f, 0.22f, -0.50f, 0.0f,  0.24f, -1.10f, 1.0f, 0.04f);
    p[7] = make_pivot( 0.00f, 0.24f,  0.65f, 0.0f,  0.10f,  0.30f, 1.0f, 0.08f);

    /* 3: Rift Bearer (mode 5 continuous spin Y; ribs 2..5 pre-spaced at 90 deg) */
    p = &piv[HORDE_ARCH_BEARER * HORDE_PARTS_PER_ARCH];
    p[0] = make_pivot(0.0f, 1.45f, 0.0f, 3.0f,  0.10f, 0.00f, 1.0f,  0.0f);
    p[1] = make_pivot(0.0f, 1.45f, 0.0f, 6.0f,  0.09f, 0.00f, 2.0f,  0.10f);
    p[2] = make_pivot(0.0f, 1.45f, 0.0f, 5.0f,  1.00f, 0.00f, 1.0f,  0.08f);
    p[3] = make_pivot(0.0f, 1.45f, 0.0f, 5.0f,  1.00f, 0.00f, 1.0f,  0.08f);
    p[4] = make_pivot(0.0f, 1.45f, 0.0f, 5.0f,  1.00f, 0.00f, 1.0f,  0.08f);
    p[5] = make_pivot(0.0f, 1.45f, 0.0f, 5.0f,  1.00f, 0.00f, 1.0f,  0.08f);
    p[6] = make_pivot(0.0f, 1.45f, 0.0f, 5.0f, -1.00f, 0.78f, 1.0f, -0.04f);
    p[7] = make_pivot(0.0f, 1.45f, 0.0f, 5.0f, -1.00f, 0.00f, 2.0f,  0.06f);

    /* 4: Obsidian Colossus (parts 5, 6, 7 = 3 breakable cyan crystals) */
    p = &piv[HORDE_ARCH_COLOSSUS * HORDE_PARTS_PER_ARCH];
    p[0] = make_pivot( 0.00f, 3.60f,  0.00f, 2.0f, 0.055f, 0.00f, 1.0f, 0.10f);
    p[1] = make_pivot( 0.00f, 3.80f,  0.00f, 6.0f, 0.080f, 0.00f, 2.0f, 0.10f);
    p[2] = make_pivot(-0.92f, 2.35f,  0.00f, 0.0f, 0.280f, 0.00f, 1.0f, 0.0f);
    p[3] = make_pivot( 0.92f, 2.35f,  0.00f, 0.0f, 0.280f, EM_PI, 1.0f, 0.0f);
    p[4] = make_pivot( 0.00f, 4.40f,  0.00f, 1.0f, 0.140f, 0.00f, 1.0f, 0.14f);
    p[5] = make_pivot(-1.60f, 5.20f,  0.28f, 3.0f, 0.080f, 0.00f, 2.0f, 0.0f);
    p[6] = make_pivot( 1.60f, 5.20f,  0.28f, 3.0f, 0.080f, 2.09f, 2.0f, 0.0f);
    p[7] = make_pivot( 0.00f, 5.85f, -0.48f, 3.0f, 0.090f, 4.19f, 2.0f, 0.0f);

    /* 5..7 fallback pivots: reuse Stalker (5), Skitterer (6), Bearer (7). */
    const size_t archBytes = (size_t)HORDE_PARTS_PER_ARCH * sizeof(PartPivotC);
    memcpy(&piv[HORDE_ARCH_DAWN_SENTINEL * HORDE_PARTS_PER_ARCH],
           &piv[HORDE_ARCH_STALKER       * HORDE_PARTS_PER_ARCH], archBytes);
    memcpy(&piv[HORDE_ARCH_DAWN_STAG     * HORDE_PARTS_PER_ARCH],
           &piv[HORDE_ARCH_SKITTERER     * HORDE_PARTS_PER_ARCH], archBytes);
    memcpy(&piv[HORDE_ARCH_RIFT_ARCHON   * HORDE_PARTS_PER_ARCH],
           &piv[HORDE_ARCH_BEARER        * HORDE_PARTS_PER_ARCH], archBytes);
}

/* -------------------------------------------------------------------------- */
/* Public Entry Point                                                         */
/* -------------------------------------------------------------------------- */

bool enemy_meshes_build(id<MTLDevice> dev, EnemyMeshBank *out) {
    if (!out) return false;
    *out = (EnemyMeshBank){0};
    if (!dev) return false;

    MeshBuilder mb;
    if (!mb_init(&mb, 6144u, 8192u)) return false;

    EnemyMeshSlice slices[HORDE_ARCH_COUNT][HORDE_LOD_COUNT];
    memset(slices, 0, sizeof(slices));

    build_skitterer(&mb, slices[HORDE_ARCH_SKITTERER]);
    build_stalker(&mb,   slices[HORDE_ARCH_STALKER]);
    build_manta(&mb,     slices[HORDE_ARCH_MANTA]);
    build_bearer(&mb,    slices[HORDE_ARCH_BEARER]);
    build_colossus(&mb,  slices[HORDE_ARCH_COLOSSUS]);

    /* Safe fallback slices for v6 archetypes 5..7 (reusing Stalker/Skitterer/Bearer). */
    memcpy(slices[HORDE_ARCH_DAWN_SENTINEL], slices[HORDE_ARCH_STALKER],   sizeof(slices[0]));
    memcpy(slices[HORDE_ARCH_DAWN_STAG],     slices[HORDE_ARCH_SKITTERER], sizeof(slices[0]));
    slices[HORDE_ARCH_DAWN_STAG][3] = slices[HORDE_ARCH_STALKER][3]; /* billboard quad for LOD3 impostor */
    memcpy(slices[HORDE_ARCH_RIFT_ARCHON],   slices[HORDE_ARCH_BEARER],    sizeof(slices[0]));

    if (mb.oom || mb.v_count == 0u || mb.i_count == 0u) {
        mb_free(&mb);
        return false;
    }

    PartPivotC pivots[HORDE_TOTAL_PIVOTS];
    fill_part_pivots(pivots);

    const NSUInteger vbBytes  = (NSUInteger)mb.v_count * sizeof(EnemyVertC);
    const NSUInteger ibBytes  = (NSUInteger)mb.i_count * sizeof(uint16_t);
    const NSUInteger pivBytes = sizeof(pivots);
    const MTLResourceOptions opts =
        MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked;

    id<MTLBuffer> vb  = [dev newBufferWithBytes:mb.verts   length:vbBytes  options:opts];
    id<MTLBuffer> ib  = [dev newBufferWithBytes:mb.indices length:ibBytes  options:opts];
    id<MTLBuffer> piv = [dev newBufferWithBytes:pivots     length:pivBytes options:opts];

    uint32_t totalVerts   = mb.v_count;
    uint32_t totalIndices = mb.i_count;
    mb_free(&mb);

    if (!vb || !ib || !piv) {
        return false;
    }

    vb.label  = @"horde.enemy.mega_vb";
    ib.label  = @"horde.enemy.mega_ib";
    piv.label = @"horde.enemy.pivots";

    out->vb           = vb;
    out->ib           = ib;
    out->pivotBuf     = piv;
    memcpy(out->slices, slices, sizeof(slices));
    out->totalVerts   = totalVerts;
    out->totalIndices = totalIndices;
    out->totalBytes   = (uint32_t)(vbBytes + ibBytes + pivBytes);
    return true;
}