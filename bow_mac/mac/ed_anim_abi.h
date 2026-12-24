#ifndef BOW_ED_ANIM_ABI_H
#define BOW_ED_ANIM_ABI_H

/*
 * bow Wave 8 — Frozen Shared Editor, UI, Gizmo & Animation GPU ABI (C23 / ObjC-ARC / MSL 3.2)
 *
 * Contract rules (NON-NEGOTIABLE):
 *   1. Compiles cleanly with zero warnings under ALL THREE:
 *        clang -x c -std=c23 -Wall -Wextra -Werror -I bow_mac/mac -fsyntax-only
 *        clang -x objective-c -fobjc-arc -std=c23 -Wall -Wextra -Werror -I bow_mac/mac -fsyntax-only
 *        xcrun metal -std=metal3.2 -Wall -Wextra -Werror -x metal -I bow_mac/mac -fsyntax-only
 *   2. ZERO 3-lane vectors (no float3, simd_float3, uint3, int3, half3, or float[3]).
 *   3. Every GPU-shared struct has sizeof % 16 == 0, explicit padding, and locked static_assert.
 *   4. Apple7 (M1 Pro): 32-bit atomics only (no 64-bit atomics).
 *   5. All palette tokens are sRGB 0xAARRGGBB; convert once via exact srgb_to_linear in MSL
 *      before premultiplied blending (src=One, dst=OneMinusSourceAlpha) onto BGRA8Unorm_sRGB.
 *   6. Self-contained: NO dependency on game_abi.h, audio_abi.h, or host_mac.h.
 */

#ifdef __METAL_VERSION__
#include <metal_stdlib>
typedef uint32_t           ed_u32;
typedef int32_t            ed_i32;
typedef uint16_t           ed_u16;
typedef int16_t            ed_i16;
typedef uint8_t            ed_u8;
typedef metal::atomic_uint ed_atomic_u32;
#define ED_SA(cond, msg)   static_assert((cond), msg)
#define ED_ALIGNOF(T)      alignof(T)
#define ED_OFFSETOF(T, m)  __builtin_offsetof(T, m)
#define ED_ALIGN16         __attribute__((aligned(16)))
#define ED_INLINE          inline
#else
#include <stddef.h>
#include <stdint.h>
typedef uint32_t ed_u32;
typedef int32_t  ed_i32;
typedef uint16_t ed_u16;
typedef int16_t  ed_i16;
typedef uint8_t  ed_u8;
typedef uint32_t ed_atomic_u32;
#if defined(__cplusplus) || (defined(__STDC_VERSION__) && __STDC_VERSION__ >= 202311L)
#define ED_SA(cond, msg)   static_assert((cond), msg)
#define ED_ALIGNOF(T)      alignof(T)
#else
#define ED_SA(cond, msg)   _Static_assert((cond), msg)
#define ED_ALIGNOF(T)      _Alignof(T)
#endif
#define ED_OFFSETOF(T, m)  offsetof(T, m)
#define ED_ALIGN16         __attribute__((aligned(16)))
#if defined(__clang__) || defined(__GNUC__)
#define ED_INLINE          static inline __attribute__((unused))
#else
#define ED_INLINE          static inline
#endif
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

/* -------------------------------------------------------------------------- */
/* 1. Core Version & Capacity Constants                                       */
/* -------------------------------------------------------------------------- */

#define ED_ABI_VERSION              1u

/* 8 creature archetypes: 5 core + 3 Wave 8 additions */
#define ED_MAX_ARCHES               8u
#define ED_ARCH_ASH_WOLF            0u
#define ED_ARCH_WENDIGO             1u
#define ED_ARCH_WYVERN              2u
#define ED_ARCH_BLIGHT_BEETLE       3u
#define ED_ARCH_BEHEMOTH            4u
#define ED_ARCH_DAWN_SENTINEL       5u
#define ED_ARCH_DAWN_STAG           6u
#define ED_ARCH_RIFT_ARCHON         7u

/* Rig & animation capacities (ED_MAX_BONES fits in one uint32_t mask) */
#define ED_MAX_BONES                28u
#define ED_MAX_LAYERS               8u
#define ED_MAX_CHAINS               8u
#define ED_MAX_PINS                 32u
#define ED_MAX_COLLECTIONS          8u
#define ED_ANIM_TPF                 120  /* exact integer ticks per frame */

/* Frame-ring, GPU retirement, undo & workspace counts */
#define ED_RING_COUNT               3u
#define ED_RETIRE_FRAMES            4u   /* 3 in-flight + 1 encoding margin */
#define ED_MAX_UNDO                 128u
#define ED_UNDO_CAP                 ED_MAX_UNDO
#define ED_WS_COUNT                 6u   /* 0=WORLD,1=ECS,2=PLAYGROUND,3=ANIMATE,4=VFX,5=STORY */

/* Overlay, UI, gizmo & debug-line batch capacities */
#define ED_MAX_GHOSTS               16u
#define ED_MAX_ARC_BONES            8u
#define ED_ARC_SUBSTEPS             4u
#define ED_MAX_ARC_SAMPLES          4096u
#define ED_MAX_DEBUG_LINES          65536u
#define ED_MAX_UI_PRIMS             32768u
#define ED_MAX_GIZMO_PRIMS          8192u

/* ECS GPU inspection & Creature Playground */
#define ED_MAX_WATCH                4u
#define ED_HORDE_INSPECT_REQ_STRIDE 256u
#define ED_MAX_LAB_OBSTACLES        4u
#define ED_LAB_MAX_CAP              4096u
#define ED_LAB_DISC_RADIUS_M        64.0f /* 128 m diameter AA-grid studio disc */

/* Terrain sculpt, splat & scatter */
#define ED_TERR_DIM                 221u
#define ED_TERR_TILE                16u
#define ED_TERR_TILES_X             14u
#define ED_TERR_TILES_Z             14u
#define ED_TERR_TILE_VERTS          256u /* 16 * 16 */
#define ED_SPLAT_DIM                256u
#define ED_SPLAT_LAYERS             2u   /* 256x256x2 RGBA8 -> up to 8 (6 PBR swatches used) */
#define ED_MAX_PROPS                2048u
#define ED_MAX_SCATTER              8192u

/* ShaderForge function constant index for kBowDebugView (0..10) */
#define ED_FC_DEBUG_VIEW            10u

/* -------------------------------------------------------------------------- */
/* 2. Depth Remap & bow.P8.composite TBDR Scratch Depth Slices                */
/* -------------------------------------------------------------------------- */

/* World scene writes z_win = 0.04 + 0.96 * z_ndc; [0, 0.04) is FPS viewmodel. */
#define ED_WORLD_Z0                 0.04f
#define ED_WORLD_Z_SPAN             0.96f
#define ED_SKY_Z_MAX                0.999999f
#define ED_NEAR_Z                   0.12f
#define ED_FAR_Z                    520.0f

/* Single MTLStorageModeMemoryless Depth32Float, Clear(1.0)/DontCare, 0 B DRAM. */
#define ED_P8_GHOST_Z_BASE          0.12f
#define ED_P8_GHOST_Z_SPAN          0.88f /* ghost k in [1-(k+1)s, 1-ks], s = 0.88/G */
#define ED_P8_ARC_Z0                0.10f
#define ED_P8_ARC_Z1                0.12f
#define ED_P8_BONE_Z0               0.02f
#define ED_P8_BONE_Z1               0.10f
#define ED_P8_GIZMO_Z0              0.00f
#define ED_P8_GIZMO_Z1              0.02f

/* -------------------------------------------------------------------------- */
/* 3. Extended Horde Delta Ops & 32-bit GPU Pick Key                          */
/* -------------------------------------------------------------------------- */

/* Matches SYNTHESIS.md §3.4 without modifying horde_abi.h during Phase 0. */
#define ED_DELTA_OP_SET_HP          9u
#define ED_DELTA_OP_SET_VEL         10u

/* DELTA_OP_META mask_bits (arg >> 18): b0..b4 existing, b5..b8 editor extensions */
#define ED_META_BIT_STATE           (1u << 0)
#define ED_META_BIT_SQUAD           (1u << 1)
#define ED_META_BIT_PART_MASK       (1u << 2)
#define ED_META_BIT_YAW             (1u << 3)
#define ED_META_BIT_SPEED_SCALE     (1u << 4)
#define ED_META_BIT_SCALE           (1u << 5) /* pz = scale */
#define ED_META_BIT_PRIME_TIMERS    (1u << 6) /* reset state/fuse timers */
#define ED_META_BIT_ARCH            (1u << 7) /* (uint)pw & 7 */
#define ED_META_BIT_LOD_PIN         (1u << 8) /* pin_en:1 | lod:3 */

/* 32-bit atomic_fetch_min pick key: 3.17 cm/LSB @ 520 m, up to 262,144 slots */
#define ED_PICK_KEY_NONE            0xFFFFFFFFu
#define ED_PICK_PACK(t14, slot) \
    ((((ed_u32)(t14) & 0x3FFFu) << 18u) | ((ed_u32)(slot) & 0x3FFFFu))
#define ED_PICK_SLOT(k)             ((ed_u32)(k) & 0x3FFFFu)
#define ED_PICK_T14(k)              (((ed_u32)(k) >> 18u) & 0x3FFFu)

/* -------------------------------------------------------------------------- */
/* 4. Obsidian-Slate + Golden-Hour Palette (sRGB 0xAARRGGBB)                  */
/* -------------------------------------------------------------------------- */

#define ED_COL_DOCK_BG              0xEB111318u
#define ED_COL_SURFACE              0xFF181B22u
#define ED_COL_RAISED               0xFF20242Eu
#define ED_COL_INPUT_WELL           0xFF0D0F13u
#define ED_COL_HOVER                0xFF272C38u
#define ED_COL_BORDER               0x1FFFFFFFu
#define ED_COL_INNER_RIM            0x14FFFFFFu
#define ED_COL_SCRIM                0x73000000u
#define ED_COL_SHADOW               0x8C000000u

#define ED_COL_TEXT_PRIMARY         0xFFF2F4F8u
#define ED_COL_TEXT_SECONDARY       0xFF9AA1B0u
#define ED_COL_TEXT_MUTED           0xFF5E6575u
#define ED_COL_TEXT_DISABLED        0xFF3F4552u

#define ED_COL_ACCENT               0xFF5E9EFFu
#define ED_COL_ACCENT_HOVER         0xFF78AEFFu
#define ED_COL_GOLD                 0xFFF0B24Cu /* Orrery / keyframe */

#define ED_COL_AXIS_X               0xFFF05454u
#define ED_COL_AXIS_Y               0xFF4ADE80u
#define ED_COL_AXIS_Z               0xFF3B82F6u

#define ED_COL_OK                   0xFF34D399u
#define ED_COL_WARN                 0xFFFBBF24u
#define ED_COL_ERR                  0xFFF87171u

#define ED_COL_BONE_C               0xFFCBD5E1u
#define ED_COL_BONE_L               0xFF93B4D8u
#define ED_COL_BONE_R               0xFFD8A49Bu
#define ED_COL_BONE_SEL             0xFFFFD166u
#define ED_COL_BONE_PIN             0xFF22D3EEu
#define ED_COL_BONE_SPRING          0xFFA78BFAu

#define ED_COL_GHOST_PAST_NEAR      0xFF38BDF8u
#define ED_COL_GHOST_PAST_FAR       0xFF4F46E5u
#define ED_COL_GHOST_FUT_NEAR       0xFFFBBF24u
#define ED_COL_GHOST_FUT_FAR        0xFFEA580Cu

/* 5-stop velocity arc ramp (sRGB 0xAARRGGBB): 0.00, 0.25, 0.50, 0.75, 1.00 */
#define ED_COL_VEL_0                0xFF2B5CFFu
#define ED_COL_VEL_1                0xFF22D3EEu
#define ED_COL_VEL_2                0xFF34D399u
#define ED_COL_VEL_3                0xFFFBBF24u
#define ED_COL_VEL_4                0xFFFF3B5Cu

/* Weight-paint exact-zero (w < 1/255) dark slate (linear-ish display token) */
#define ED_WEIGHT_ZERO_R            0.06f
#define ED_WEIGHT_ZERO_G            0.065f
#define ED_WEIGHT_ZERO_B            0.08f
#define ED_WEIGHT_ZERO_EPS          (1.0f / 255.0f)
#define ED_WEIGHT_DROP_WARN         0.05f
#define ED_COL_WEIGHT_DROP_WARN     0xFFFF2BD6u /* magenta stripe when dropped_w > 0.05 */

/* -------------------------------------------------------------------------- */
/* 5. Shared GPU Enums & Bitflags                                             */
/* -------------------------------------------------------------------------- */

typedef enum : ed_u16 {
    ED_PRIM_RECT    = 0u,
    ED_PRIM_SHADOW  = 1u,
    ED_PRIM_GLYPH   = 2u,
    ED_PRIM_LINE    = 3u,
    ED_PRIM_QBEZ    = 4u,
    ED_PRIM_CIRCLE  = 5u,
    ED_PRIM_DIAMOND = 6u,
    ED_PRIM_HSV     = 7u,
    ED_PRIM_IMAGE   = 8u
} EdPrimKind;

enum : ed_u16 {
    ED_PF_NONE      = 0u,
    ED_PF_GRAD_V    = 1u << 0,
    ED_PF_INNER_RIM = 1u << 1,
    ED_PF_DASHED    = 1u << 2,
    ED_PF_CHECKER   = 1u << 3,
    ED_PF_GRAD_H    = 1u << 4,
    ED_PF_HOLLOW    = 1u << 5
};

typedef enum : ed_u32 {
    ED_GP_LINE   = 0u,
    ED_GP_CONE   = 1u,
    ED_GP_BOX    = 2u,
    ED_GP_RING   = 3u,
    ED_GP_QUAD   = 4u,
    ED_GP_WEDGE  = 5u,
    ED_GP_SPHERE = 6u
} EdGizmoPrimKind;

enum : ed_u32 {
    ED_GPF_NONE      = 0u,
    ED_GPF_DEPTH_CUE = 1u << 0, /* attenuate/dash when behind _depthTex */
    ED_GPF_DASHED    = 1u << 1,
    ED_GPF_HOT       = 1u << 2,
    ED_GPF_ACTIVE    = 1u << 3,
    ED_GPF_HANDLE    = 1u << 4, /* route to P8 slice G+3 [0.00, 0.02] */
    ED_GPF_FRONT_ONLY = 1u << 5 /* fade back hemisphere of rotation rings */
};

/* EdOverlayFrame.flags */
enum : ed_u32 {
    ED_OVF_XRAY_HARD  = 1u << 0,
    ED_OVF_XRAY_GHOST = 1u << 1,
    ED_OVF_CAPSULE    = 1u << 2,
    ED_OVF_GHOST_ARC  = 1u << 3,
    ED_OVF_SHOW_AXES  = 1u << 4,
    ED_OVF_SHOW_COM   = 1u << 5,
    ED_OVF_CYCLE_CHK  = 1u << 6
};

/* EdArcSampleGpu.flags */
enum : ed_u16 {
    ED_ARC_F_INT_FRAME = 1u << 0,
    ED_ARC_F_KEY       = 1u << 1,
    ED_ARC_F_CUR       = 1u << 2,
    ED_ARC_F_HOV       = 1u << 3,
    ED_ARC_F_SEL       = 1u << 4,
    ED_ARC_F_PRE_DRAG  = 1u << 5,
    ED_ARC_F_BREAK     = 1u << 6
};

/* EdGhostInstGpu.flags */
enum : ed_u32 {
    ED_GHOST_F_PAST   = 1u << 0,
    ED_GHOST_F_FUTURE = 1u << 1,
    ED_GHOST_F_PINNED = 1u << 2,
    ED_GHOST_F_CYCLE  = 1u << 3
};

/* EdBoneInstGpu.flags */
enum : ed_u32 {
    ED_BONE_GF_SEL     = 1u << 0,
    ED_BONE_GF_ACTIVE  = 1u << 1,
    ED_BONE_GF_HOV     = 1u << 2,
    ED_BONE_GF_PINNED  = 1u << 3,
    ED_BONE_GF_SPRING  = 1u << 4,
    ED_BONE_GF_LOCKED  = 1u << 5,
    ED_BONE_GF_IK_END  = 1u << 6,
    ED_BONE_GF_HIDDEN  = 1u << 7,
    ED_BONE_GF_KEYED   = 1u << 8
};

/* EdSkinBrushGpu.flags */
enum : ed_u32 {
    ED_SKIN_BF_VIRIDIS    = 1u << 0,
    ED_SKIN_BF_CONTOURS   = 1u << 1,
    ED_SKIN_BF_WARN_DROP5 = 1u << 2,
    ED_SKIN_BF_FAST2BONE  = 1u << 3,
    ED_SKIN_BF_BIND_RING  = 1u << 4,
    ED_SKIN_BF_MIRROR     = 1u << 5,
    ED_SKIN_BF_ACTIVE     = 1u << 6
};

/* EdTerrainBrushGpu.flags */
enum : ed_u32 {
    ED_TERR_BF_VISIBLE   = 1u << 0,
    ED_TERR_BF_PAINT     = 1u << 1,
    ED_TERR_BF_SCATTER   = 1u << 2,
    ED_TERR_BF_CONTOURS  = 1u << 3,
    ED_TERR_BF_LOCK_LAND = 1u << 4,
    ED_TERR_BF_INVERT    = 1u << 5
};

/* -------------------------------------------------------------------------- */
/* 6. Shared CPU <-> GPU Structs (Zero 3-Lane Vectors)                        */
/* -------------------------------------------------------------------------- */

typedef struct ED_ALIGN16 EdUiFrameGpu { /* 32 B */
    float vp_pt[4]; /* w_pt, h_pt, dpr, 1/dpr */
    float vp_px[4]; /* draw_w, draw_h, 1/draw_w, 1/draw_h */
} EdUiFrameGpu;

typedef struct ED_ALIGN16 EdPrim { /* 64 B, shared C23/MSL */
    float  rect[4];   /* x,y,w,h (pt) | LINE: p0,p1 | QBEZ: p0,p2 */
    float  p[4];      /* RECT: 4 radii | GLYPH/IMG: uv0,uv1 | QBEZ: p1,0,0 | HSV: hue,mode,0,0 */
    ed_u32 col0;      /* sRGB 0xAARRGGBB fill/stroke */
    ed_u32 col1;      /* sRGB 0xAARRGGBB border/grad/shadow */
    ed_u16 clip[4];   /* clamped physical px (x0,y0,x1,y1) */
    float  border;    /* stroke/border width (pt) */
    float  soft;      /* AA/shadow sigma (pt) */
    ed_u16 kind;      /* EdPrimKind */
    ed_u16 flags;     /* ED_PF_* */
    ed_u32 aux;       /* IMAGE: tex_slot | SHADOW: packed i16 dx,dy | GLYPH: font_id */
} EdPrim;

typedef struct ED_ALIGN16 EdGizmoFrame { /* 192 B, shared C23/MSL */
    float view_proj[16];     /*   0..63  */
    float inv_view_proj[16]; /*  64..127 */
    float cam_pos[4];        /* 128..143: xyz, w = near_z */
    float cam_fwd[4];        /* 144..159: xyz, w = fov_y_rad */
    float vp_pt[4];          /* 160..175: w_pt, h_pt, dpr, ortho_h (0 = persp) */
    float vp_px[4];          /* 176..191: draw_w, draw_h, render_w, render_h */
} EdGizmoFrame;

typedef struct ED_ALIGN16 EdGizmoPrim { /* 48 B, shared C23/MSL */
    float  a[4];   /* endpoints / center+radius (w = width_pt or radius) */
    float  b[4];   /* endpoint / normal+angle / half-extents+yaw */
    ed_u32 col;    /* sRGB 0xAARRGGBB */
    ed_u32 flags;  /* ED_GPF_* */
    ed_u32 kind;   /* EdGizmoPrimKind */
    ed_u32 pad0;
} EdGizmoPrim;

typedef struct ED_ALIGN16 EdDebugLine { /* 32 B — GPU-append post-P2 debug line */
    float  ax, ay, az;
    ed_u32 rgba_a; /* sRGB 0xAARRGGBB */
    float  bx, by, bz;
    ed_u32 rgba_b; /* sRGB 0xAARRGGBB */
} EdDebugLine;

typedef struct ED_ALIGN16 EdOverlayFrame { /* 192 B — P8 anim overlay uniforms */
    float  view_proj[16]; /*   0..63  */
    float  view[16];      /*  64..127 */
    float  cam_pos[4];    /* 128..143: xyz, w = near_z */
    float  vp_px[4];      /* 144..159: draw_w, draw_h, 1/draw_w, 1/draw_h */
    float  params[4];     /* 160..175: dpr, far_z, fresnel_pow, onion_alpha */
    ed_u32 flags;         /* 176..179: ED_OVF_* */
    float  bone_alpha;    /* 180..183 */
    float  arc_width_pt;  /* 184..187: default 2.25 */
    ed_u32 pad0;          /* 188..191 */
} EdOverlayFrame;

typedef struct ED_ALIGN16 EdArcSampleGpu { /* 32 B — polyline vertex + tick/key */
    float  pos_u[4];   /* xyz = world pos (m), w = normalized speed u in [0,1] */
    float  arc_len_m;  /* cumulative length for occluded dashing */
    float  frame_f;    /* fractional clip frame */
    ed_u16 flags;      /* ED_ARC_F_* */
    ed_u8  bone_idx;   /* 0..27 */
    ed_u8  key_kind;   /* 0=normal, 1=breakdown, 2=extreme, 3=hold */
    ed_u32 pad0;
} EdArcSampleGpu;

typedef struct ED_ALIGN16 EdGhostInstGpu { /* 48 B — 2-subpass Fresnel onion ghost */
    float  tint_a[4];   /* linear RGB, w = w_t * onion_alpha */
    float  root_off[4]; /* xyz = world/treadmill offset (m), w = uniform scale */
    ed_u32 bat_mat_off; /* frame * bone_count into preview BAT ring */
    ed_u32 flags;       /* ED_GHOST_F_* */
    float  yaw_rad;     /* hero entity yaw */
    float  pad0;
} EdGhostInstGpu;

typedef struct ED_ALIGN16 EdBoneInstGpu { /* 64 B — 1 per bone (<= 28) */
    float  head_r[4];   /* xyz = world head (m), w = head/oct radius (m) */
    float  tail_r[4];   /* xyz = world tail (m), w = tail radius (m) */
    float  rot_q[4];    /* xyzw = world unit quat (roll & axis ticks) */
    ed_u32 color_rgba8; /* packed sRGB 0xAARRGGBB */
    ed_u32 flags;       /* ED_BONE_GF_* */
    ed_u16 bone_idx;
    ed_u16 parent_idx;  /* 0xFFFF for root */
    float  length_m;
} EdBoneInstGpu;

typedef struct ED_ALIGN16 EdRigBoneMeta { /* 64 B — compact bind metadata */
    float  bind_head[4]; /* Metal bind-pose head (m), w = 1 */
    float  bind_tail[4]; /* Metal bind-pose tail (m), w = 1 */
    float  bind_q[4];    /* bind-pose world quat xyzw */
    float  bend_hint[2]; /* fallback pole oct-encoded in parent space */
    ed_i16 parent;       /* -1 for root */
    ed_u8  side;         /* 0=C, 1=L, 2=R */
    ed_u8  ik_role;      /* 0=FK, 1=2bone, 2=FABRIK */
    ed_u8  chain_len;
    ed_u8  flags;
    ed_u16 pad0;
} EdRigBoneMeta;

typedef struct ED_ALIGN16 EdSkinBrushGpu { /* 64 B — weight-paint heatmap + ring */
    float  hit_pos_r[4]; /* xyz = hit pos (m), w = outer radius (m) */
    float  mir_pos_r[4]; /* xyz = X-mirrored hit pos (m), w = outer radius (m) */
    ed_u32 active_bone;  /* 0..27 */
    ed_u32 flags;        /* ED_SKIN_BF_* */
    float  opacity;
    float  strength;
    float  falloff;      /* inner/outer ratio in [0, 1] */
    ed_u32 pad0;
    ed_u32 pad1;
    ed_u32 pad2;
} EdSkinBrushGpu;

typedef struct ED_ALIGN16 EdTerrainBrushGpu { /* 64 B — conformal terrain ring */
    float  center_r[4];  /* xyz = world hit (m), w = outer radius (m) */
    float  params[4];    /* inner_frac, strength, target_y, contour_step_m */
    ed_u32 col_outer;    /* sRGB 0xAARRGGBB */
    ed_u32 col_inner;    /* sRGB 0xAARRGGBB */
    ed_u32 flags;        /* ED_TERR_BF_* */
    ed_u32 layer_idx;    /* 0..5 PBR swatch or 0..6 scatter preset */
    ed_u32 pad[4];
} EdTerrainBrushGpu;

typedef struct ED_ALIGN16 EdScatterInstGpu { /* 32 B — instanced scatter foliage/rock */
    float  pos_scale[4]; /* xyz = world pos (m), w = uniform scale */
    float  yaw_rad;
    float  tilt_x;
    float  tilt_z;
    ed_u32 kind_tint;    /* preset:8 | seed:8 | tint_u8:8 | flags:8 */
} EdScatterInstGpu;

typedef struct ED_ALIGN16 EdLabStageGpu { /* 128 B — Playground 128 m studio disc */
    float  view_proj[16];     /*   0..63  */
    float  lure_pos_r[4];     /*  64..79 : xyz, w = radius (0 = hidden) */
    float  disc_params[4];    /*  80..95 : radius_m, grid_minor_m, grid_major_m, bg_luma */
    float  sun_dir_int[4];    /*  96..111: xyz unit, w = intensity */
    ed_u32 light_preset;      /* 112..115: 0=Golden, 1=Neutral, 2=Dark */
    ed_u32 obstacle_count;    /* 116..119: 0..ED_MAX_LAB_OBSTACLES */
    ed_u32 flags;             /* 120..123 */
    ed_u32 pad0;              /* 124..127 */
} EdLabStageGpu;

/* align == 4 structs matching horde_abi.h / Blood @repr(C, nopad) convention */
typedef struct EdHordeSnap64 { /* 64 B, align 4 — unpacked copy of 5 SoA streams */
    float  px, py, pz, radius;                         /*  0..15: radius <= 0 => dead */
    ed_u32 rot_scale, anim_state, fx_mask, death_fuse; /* 16..31: EnemyVis16 raw */
    float  vx, vy, vz, speed;                          /* 32..47: vel (m/s) */
    ed_u32 ai_bits, ai_timers;                         /* 48..55 */
    ed_i32 hp;                                         /* 56..59 */
    ed_u32 gen;                                        /* 60..63: ABA generation */
} EdHordeSnap64;

typedef struct EdHordeInspectReq { /* 64 B, align 4 (CPU -> GPU, RING=3, 256 B stride) */
    float  ro_x, ro_y, ro_z, t_max;        /*  0..15: world ray origin + CPU BVH clamp */
    float  rd_x, rd_y, rd_z, pad_r;        /* 16..31: unit ray dir + pixel-cone rad */
    ed_u32 pick_seq, watch_count, pad0, pad1; /* 32..47: pick_seq==0 skips pick */
    ed_u32 watch_slots[ED_MAX_WATCH];      /* 48..63: 0xFFFFFFFFu = unused */
} EdHordeInspectReq;

typedef struct EdHordeInspectOut { /* 512 B = 2*256 B, align 4 (GPU -> CPU, read at F-2) */
    ed_u32        frame_tick;              /*   0..3   */
    ed_u32        pick_seq;                /*   4..7   */
    ed_atomic_u32 best_key;                /*   8..11  */
    ed_u32        hit_gen;                 /*  12..15  */
    float         hit_t, hit_x, hit_y, hit_z; /* 16..31 */
    ed_u32        vis_main, vis_shadow, vis_dying, vis_lod4; /* 32..47 */
    ed_u32        overflow_flags, blast_q_len, blast_q_ovf, pad0; /* 48..63 */
    ed_u32        bucket_counts[40];       /*  64..223: 20 opaque + 5 dying + 15 shadow */
    ed_u32        arch_alive[ED_MAX_ARCHES]; /* 224..255: per-arch live counts (0..7) */
    EdHordeSnap64 snaps[ED_MAX_WATCH];     /* 256..511 */
} EdHordeInspectOut;

typedef struct HordeArchVisual { /* 48 B, align 4; VS buf(9), FS buf(4) */
    float tint_r, tint_g, tint_b, tint_amt;
    float emissive_mul, rough_bias, rim_mul, anim_speed;
    float base_scale, spawn_weight, spawn_cdf, pad0;
} HordeArchVisual;

typedef struct HordeLightEnv { /* 64 B, align 4; FS buf(5) */
    float sun_r, sun_g, sun_b, pad0;
    float sky_r, sky_g, sky_b, amb_mul;
    float gnd_r, gnd_g, gnd_b, fog_mul;
    float rim_r, rim_g, rim_b, bg_luma;
} HordeLightEnv;

typedef struct BowEdMood { /* 112 B, align 4 */
    float sun_az_rad, sun_el_rad, sun_r, sun_g;
    float sun_b, sun_intensity, turbidity, cloud_cover;
    float zenith_r, zenith_g, zenith_b, star_vis;
    float horizon_r, horizon_g, horizon_b, venus_str;
    float fog_r, fog_g, fog_b, fog_density;
    float fog_height_falloff, vol_scatter, gtao_str, water_tint;
    float exposure_ev, bloom_str, wind_speed, wind_gust;
} BowEdMood;

/* -------------------------------------------------------------------------- */
/* 7. Compile-Time Layout Locks                                               */
/* -------------------------------------------------------------------------- */

ED_SA(sizeof(EdUiFrameGpu)      == 32  && ED_ALIGNOF(EdUiFrameGpu)      == 16, "EdUiFrameGpu");
ED_SA(sizeof(EdPrim)            == 64  && ED_ALIGNOF(EdPrim)            == 16, "EdPrim");
ED_SA(sizeof(EdGizmoFrame)      == 192 && ED_ALIGNOF(EdGizmoFrame)      == 16, "EdGizmoFrame");
ED_SA(sizeof(EdGizmoPrim)       == 48  && ED_ALIGNOF(EdGizmoPrim)       == 16, "EdGizmoPrim");
ED_SA(sizeof(EdDebugLine)       == 32  && ED_ALIGNOF(EdDebugLine)       == 16, "EdDebugLine");
ED_SA(sizeof(EdOverlayFrame)    == 192 && ED_ALIGNOF(EdOverlayFrame)    == 16, "EdOverlayFrame");
ED_SA(sizeof(EdArcSampleGpu)    == 32  && ED_ALIGNOF(EdArcSampleGpu)    == 16, "EdArcSampleGpu");
ED_SA(sizeof(EdGhostInstGpu)    == 48  && ED_ALIGNOF(EdGhostInstGpu)    == 16, "EdGhostInstGpu");
ED_SA(sizeof(EdBoneInstGpu)     == 64  && ED_ALIGNOF(EdBoneInstGpu)     == 16, "EdBoneInstGpu");
ED_SA(sizeof(EdRigBoneMeta)     == 64  && ED_ALIGNOF(EdRigBoneMeta)     == 16, "EdRigBoneMeta");
ED_SA(sizeof(EdSkinBrushGpu)    == 64  && ED_ALIGNOF(EdSkinBrushGpu)    == 16, "EdSkinBrushGpu");
ED_SA(sizeof(EdTerrainBrushGpu) == 64  && ED_ALIGNOF(EdTerrainBrushGpu) == 16, "EdTerrainBrushGpu");
ED_SA(sizeof(EdScatterInstGpu)  == 32  && ED_ALIGNOF(EdScatterInstGpu)  == 16, "EdScatterInstGpu");
ED_SA(sizeof(EdLabStageGpu)     == 128 && ED_ALIGNOF(EdLabStageGpu)     == 16, "EdLabStageGpu");
ED_SA(sizeof(EdHordeSnap64)     == 64  && ED_ALIGNOF(EdHordeSnap64)     == 4,  "EdHordeSnap64");
ED_SA(sizeof(EdHordeInspectReq) == 64  && ED_ALIGNOF(EdHordeInspectReq) == 4,  "EdHordeInspectReq");
ED_SA(sizeof(EdHordeInspectOut) == 512 && ED_ALIGNOF(EdHordeInspectOut) == 4,  "EdHordeInspectOut");
ED_SA(sizeof(HordeArchVisual)   == 48  && ED_ALIGNOF(HordeArchVisual)   == 4,  "HordeArchVisual");
ED_SA(sizeof(HordeLightEnv)     == 64  && ED_ALIGNOF(HordeLightEnv)     == 4,  "HordeLightEnv");
ED_SA(sizeof(BowEdMood)           == 112 && ED_ALIGNOF(BowEdMood)           == 4,  "BowEdMood");

ED_SA(ED_OFFSETOF(EdPrim, clip) == 40 && ED_OFFSETOF(EdPrim, kind) == 56, "EdPrim offsets");
ED_SA(ED_OFFSETOF(EdOverlayFrame, flags) == 176, "EdOverlayFrame offsets");
ED_SA(ED_OFFSETOF(EdHordeInspectOut, bucket_counts) == 64 &&
      ED_OFFSETOF(EdHordeInspectOut, arch_alive)    == 224 &&
      ED_OFFSETOF(EdHordeInspectOut, snaps)         == 256, "EdHordeInspectOut offsets");

/* -------------------------------------------------------------------------- */
/* 8. Shared Scalar Helpers (C23 & MSL 3.2)                                   */
/* -------------------------------------------------------------------------- */

/* Remaps _depthTex sample d_buf in [0.04, 1.0) to NDC z in [0, 1).
 * Returns -1.0f for viewmodel (d < 0.04) or sky (d >= 0.999999). */
ED_INLINE float ed_depth_to_ndc(float d_buf) {
    if (d_buf < ED_WORLD_Z0 || d_buf >= ED_SKY_Z_MAX) return -1.0f;
    return (d_buf - ED_WORLD_Z0) * (1.0f / ED_WORLD_Z_SPAN);
}

/* Packs sRGB 0xAARRGGBB with scaled alpha in [0, 1]. */
ED_INLINE ed_u32 ed_col_with_alpha(ed_u32 argb, float a01) {
    float c = a01 < 0.0f ? 0.0f : (a01 > 1.0f ? 1.0f : a01);
    ed_u32 a = (ed_u32)(c * 255.0f + 0.5f);
    return (argb & 0x00FFFFFFu) | (a << 24u);
}

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
} /* extern "C" */
#endif

#endif /* BOW_ED_ANIM_ABI_H */