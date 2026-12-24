#ifndef BOW_ED_MAT_STUDIO_H
#define BOW_ED_MAT_STUDIO_H

/*
 * bow — Live PBR Material & Texture Inspector / 3D Shader-Ball Studio
 *
 * Shared C23 / ObjC-ARC / MSL 3.2 ABI + Editor Module (`ed_mat_studio.h`):
 *   - Browses all 21 GPU-baked assets in `PbrTexBank`:
 *       * 14 x 1024^2 PBR materials (`PBR_MAT_*`, 11 mips 0..10)
 *       *  4 x  512^2 foliage cards (`FOL_*`, 10 mips 0..9)
 *       *  1 x  512^2 `detailNrm`   (RGBA8Unorm, 10 mips 0..9)
 *       *  1 x  256^2 `brdfLut`     (RG16Float, 1 mip 0)
 *       *  1 x  128^2 `skyIbl`      (RGBA16Float cubemap, 6 mips 0..5)
 *   - Offscreen 256x256 or 384x384 `RGBA8Unorm_sRGB` live preview rendered by
 *     `ed_mat_preview.metal` (1 fullscreen triangle, zero vertex buffers) and
 *     displayed in `ed_ui` via `ed_ui_set_image_slot` / `ed_ui_draw_image`.
 *   - 14 live-editable `EdMatOverride` records (32 B each, 16-byte aligned,
 *     ZERO 3-lane vectors) with APFS-safe atomic JSON Save/Load to
 *     `assets/materials/overrides.json`.
 *   - Callback hooks for Re-bake PBR, Export Contact Sheet PNG, and live
 *     override changes.
 *   - Compiles cleanly with zero warnings under:
 *       * clang -x c -std=c23 -Wall -Wextra -Werror
 *       * clang -x objective-c -std=c23 -fobjc-arc -O3 -Wall -Wextra -Werror
 *       * xcrun -sdk macosx metal -std=metal3.2 -Wall -Wextra -Werror
 */

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#include "ed_anim_abi.h"
#else
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include "ed_ui.h"
#include "pbr_textures.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

/* -------------------------------------------------------------------------- */
/* 1. Shared Constants & Enums (C23 / ObjC-ARC / MSL 3.2)                     */
/* -------------------------------------------------------------------------- */

#define ED_MAT_STUDIO_SCHEMA        1u
#define ED_MAT_OVERRIDE_COUNT       14u   /* matches PBR_MAT_COUNT */
#define ED_MAT_FOLIAGE_COUNT        4u    /* matches FOL_CARD_COUNT */
#define ED_MAT_SYSTEM_COUNT         3u    /* detailNrm, brdfLut, skyIbl */
#define ED_MAT_ASSET_TOTAL          21u   /* 14 + 4 + 3 */

#define ED_MAT_PREVIEW_DIM_SM       256u
#define ED_MAT_PREVIEW_DIM_DEFAULT  384u
#define ED_MAT_DEFAULT_IMAGE_SLOT   6u    /* within [0, ED_UI_MAX_IMAGE_SLOTS) */
#define ED_MAT_MAX_MIP              10u   /* 1024^2 -> mips 0..10 */
#define ED_MAT_PARALLAX_BASE_DEPTH  0.025f /* UV depth when parallax_str == 1.0 */

#define ED_MAT_OVERRIDES_REL_PATH   "assets/materials/overrides.json"
#define ED_MAT_SHEET_DEFAULT_PATH   "build/pbr_contact_sheet.png"

typedef enum : ed_u32 {
    ED_MAT_KIND_PBR        = 0u, /* 14 x 1024^2 pbrAlbedoAo / pbrNrmRh */
    ED_MAT_KIND_FOLIAGE    = 1u, /*  4 x  512^2 folAlbedoA  / folNrmRt */
    ED_MAT_KIND_DETAIL_NRM = 2u, /*  1 x  512^2 detailNrm              */
    ED_MAT_KIND_BRDF_LUT   = 3u, /*  1 x  256^2 brdfLut                */
    ED_MAT_KIND_SKY_IBL    = 4u, /*  1 x  128^2 skyIbl cubemap         */
    ED_MAT_KIND_COUNT      = 5u
} EdMatAssetKind;

typedef enum : ed_u32 {
    ED_MAT_VIEW_3D = 0u, /* rotating analytic/raymarched 3D shader-ball */
    ED_MAT_VIEW_2D = 1u  /* 2D tile & mip inspector                     */
} EdMatViewMode;

typedef enum : ed_u32 {
    ED_MAT_SHAPE_SPHERE   = 0u,
    ED_MAT_SHAPE_CUBE     = 1u, /* beveled rounded box */
    ED_MAT_SHAPE_CYLINDER = 2u, /* beveled capped cylinder */
    ED_MAT_SHAPE_PLANE    = 3u, /* rounded-corner flat swatch card */
    ED_MAT_SHAPE_COUNT    = 4u
} EdMatShape;

typedef enum : ed_u32 {
    ED_MAT_CH_LIT       = 0u,
    ED_MAT_CH_ALBEDO    = 1u,
    ED_MAT_CH_NORMAL    = 2u,
    ED_MAT_CH_ROUGHNESS = 3u,
    ED_MAT_CH_HEIGHT    = 4u, /* foliage: SSS translucency; brdfLut: R+G */
    ED_MAT_CH_AO        = 5u, /* brdfLut: G (bias) */
    ED_MAT_CH_ALPHA     = 6u,
    ED_MAT_CH_COUNT     = 7u
} EdMatChannel;

enum : ed_u32 {
    ED_MAT_FLAG_NONE       = 0u,
    ED_MAT_FLAG_MIP_LOCK   = 1u << 0, /* sample explicit mip_level instead of auto LOD */
    ED_MAT_FLAG_SEAM_GRID  = 1u << 1, /* overlay 1 px tile boundary lines in 2D        */
    ED_MAT_FLAG_USE_DETAIL = 1u << 2, /* RNM-blend detailNrm onto PBR materials        */
    ED_MAT_FLAG_SKY_BG     = 1u << 3, /* blurred skyIbl backdrop in 3D                 */
    ED_MAT_FLAG_ALPHA_CUT  = 1u << 4, /* 0.45 hard alpha cutout for foliage cards      */
    ED_MAT_FLAG_CUBE_CROSS = 1u << 5, /* 4x3 horizontal cross for skyIbl in 2D         */
    ED_MAT_FLAG_CHECKER    = 1u << 6  /* checkerboard behind transparent foliage       */
};

/* -------------------------------------------------------------------------- */
/* 2. Shared GPU Structs (sizeof % 16 == 0, ZERO 3-lane vectors)              */
/* -------------------------------------------------------------------------- */

typedef struct ED_ALIGN16 EdMatOverride { /* 32 B */
    float tint_r;       /* linear albedo tint R, default 1.0 [0.0, 2.0]  */
    float tint_g;       /* linear albedo tint G, default 1.0 [0.0, 2.0]  */
    float tint_b;       /* linear albedo tint B, default 1.0 [0.0, 2.0]  */
    float uv_scale;     /* UV repeat multiplier, default 1.0 [0.125, 8.0] */
    float normal_str;   /* tangent normal XY scale, default 1.0 [0.0, 3.0] */
    float rough_bias;   /* additive roughness bias, default 0.0 [-0.8, 0.8] */
    float ao_str;       /* AO strength mix(1, ao, s), default 1.0 [0.0, 2.0] */
    float parallax_str; /* POM depth scale (*0.025), default 1.0 [0.0, 3.0] */
} EdMatOverride;

typedef struct ED_ALIGN16 EdMatPreviewUniforms { /* 112 B */
    ed_u32        asset_kind;    /* EdMatAssetKind */
    ed_u32        asset_index;   /* 0..13 PBR, 0..3 foliage, else 0 */
    ed_u32        view_mode;     /* EdMatViewMode */
    ed_u32        shape;         /* EdMatShape */

    ed_u32        channel;       /* EdMatChannel */
    ed_u32        tile_count;    /* 1, 2, or 4 */
    ed_u32        flags;         /* ED_MAT_FLAG_* */
    ed_u32        resolution;    /* preview RT dim (e.g. 256 or 384) */

    float         mip_level;     /* 0..10 (active when ED_MAT_FLAG_MIP_LOCK set) */
    float         yaw;           /* 3D object yaw (rad) */
    float         pitch;         /* 3D camera elevation (rad) */
    float         cam_dist;      /* 3D camera distance */

    float         sun_azim;      /* golden-hour sun azimuth (rad) */
    float         sun_elev;      /* golden-hour sun elevation (rad) */
    float         exposure;      /* linear pre-AgX exposure (default 0.90) */
    float         sun_intensity; /* direct sun multiplier (default 1.0) */

    float         pan_u;         /* 2D UV pan X */
    float         pan_v;         /* 2D UV pan Y */
    float         ibl_intensity; /* skyIbl multiplier (default 1.0) */
    float         time_s;        /* elapsed seconds */

    EdMatOverride ov;            /* offset 80, 32 B */
} EdMatPreviewUniforms;

ED_SA(sizeof(EdMatOverride) == 32,                       "EdMatOverride size");
ED_SA(ED_ALIGNOF(EdMatOverride) == 16,                   "EdMatOverride align");
ED_SA(ED_OFFSETOF(EdMatOverride, tint_r) == 0,           "EdMatOverride.tint_r");
ED_SA(ED_OFFSETOF(EdMatOverride, uv_scale) == 12,        "EdMatOverride.uv_scale");
ED_SA(ED_OFFSETOF(EdMatOverride, normal_str) == 16,      "EdMatOverride.normal_str");
ED_SA(ED_OFFSETOF(EdMatOverride, parallax_str) == 28,    "EdMatOverride.parallax_str");
ED_SA(sizeof(EdMatPreviewUniforms) == 112,               "EdMatPreviewUniforms size");
ED_SA(ED_ALIGNOF(EdMatPreviewUniforms) == 16,            "EdMatPreviewUniforms align");
ED_SA(ED_OFFSETOF(EdMatPreviewUniforms, ov) == 80,       "EdMatPreviewUniforms.ov");

/* -------------------------------------------------------------------------- */
/* 3. Host-Only Types & API (C23 / ObjC-ARC)                                  */
/* -------------------------------------------------------------------------- */

#ifndef __METAL_VERSION__

ED_SA(ED_MAT_OVERRIDE_COUNT == PBR_MAT_COUNT, "ED_MAT_OVERRIDE_COUNT == PBR_MAT_COUNT");
ED_SA(ED_MAT_FOLIAGE_COUNT  == FOL_CARD_COUNT, "ED_MAT_FOLIAGE_COUNT == FOL_CARD_COUNT");

/* Bitmask returned by ed_mat_studio_draw_* */
enum : uint32_t {
    ED_MAT_ACT_NONE             = 0u,
    ED_MAT_ACT_SELECTION        = 1u << 0,
    ED_MAT_ACT_OVERRIDE_CHANGED = 1u << 1,
    ED_MAT_ACT_SAVED            = 1u << 2,
    ED_MAT_ACT_LOADED           = 1u << 3,
    ED_MAT_ACT_RESET            = 1u << 4,
    ED_MAT_ACT_REBAKE           = 1u << 5,
    ED_MAT_ACT_EXPORT_SHEET     = 1u << 6
};

typedef enum : uint8_t {
    ED_MAT_DRAG_NONE  = 0u,
    ED_MAT_DRAG_ORBIT = 1u, /* 3D left-drag: yaw/pitch */
    ED_MAT_DRAG_PAN   = 2u, /* 2D left-drag: UV pan    */
    ED_MAT_DRAG_SUN   = 3u, /* right-drag or Shift+left-drag (or sun pad) */
    ED_MAT_DRAG_PAD   = 4u  /* compact sun-angle compass pad */
} EdMatDragMode;

typedef void (*EdMatRebakeFn)(void *user);
typedef void (*EdMatExportSheetFn)(void *user, const char *png_path);
typedef void (*EdMatOverrideChangedFn)(void *user, uint32_t mat_idx, const EdMatOverride *ov);

typedef struct EdMatStudioCallbacks {
    EdMatRebakeFn          on_rebake;
    EdMatExportSheetFn     on_export_sheet;
    EdMatOverrideChangedFn on_override_changed;
    void                  *user;
} EdMatStudioCallbacks;

typedef struct EdMatAssetInfo {
    EdMatAssetKind kind;
    uint32_t       layer;       /* 0..13 PBR, 0..3 foliage, else 0 */
    uint32_t       width;
    uint32_t       height;
    uint32_t       mip_count;
    uint32_t       swatch_argb; /* sRGB 0xAARRGGBB representative swatch */
    bool           is_metal;
    uint8_t        pad0, pad1, pad2;
    const char    *slug;        /* stable JSON key, e.g. "meadow_grass" */
    const char    *name;        /* display label, e.g. "Meadow Grass"   */
    const char    *format;      /* e.g. "RGBA8_sRGB + RGBA8"            */
    const char    *group;       /* "Terrain", "Arch", "Foliage", "System" */
} EdMatAssetInfo;

/* Identical layout in pure C23 and ObjC-ARC (Metal objects live in gpu_opaque). */
typedef struct EdMatStudio {
    /* Selection & browser filter */
    uint32_t       selected;       /* flat index in [0, ED_MAT_ASSET_TOTAL) */
    int32_t        cat_filter;     /* 0=All, 1=PBR, 2=Foliage, 3=System */
    char           search[48];

    /* Preview mode & inspection controls */
    EdMatViewMode  view_mode;
    EdMatShape     shape;
    EdMatChannel   channel;
    uint32_t       tile_count;     /* 1, 2, or 4 */
    int32_t        mip_level;      /* 0..10 */
    uint32_t       preview_dim;    /* 256 or 384 */
    uint32_t       image_slot;     /* ed_ui image slot [0, ED_UI_MAX_IMAGE_SLOTS) */

    /* View & golden-hour lighting */
    float          yaw;
    float          pitch;
    float          cam_dist;
    float          sun_azim;       /* rad */
    float          sun_elev;       /* rad */
    float          exposure;
    float          sun_intensity;
    float          ibl_intensity;
    float          pan_u;
    float          pan_v;
    float          time_s;
    float          rot_speed;      /* rad/s when auto_rotate is true */

    /* Toggles & interaction state */
    bool           auto_rotate;
    bool           mip_lock_2d;    /* default true: scrubber 0..10 acts directly */
    bool           mip_lock_3d;    /* default false: crisp analytic aniso LOD    */
    bool           seam_grid;
    bool           use_detail;
    bool           sky_bg;
    bool           alpha_cut;
    bool           cube_cross;
    bool           checker;
    bool           dirty;          /* unsaved override edits */
    bool           preview_ready;  /* true once offscreen RT was rendered */
    EdMatDragMode  drag_mode;

    /* Per-material live overrides (14 x 32 B = 448 B) */
    uint32_t       override_gen;   /* incremented on any override mutation */
    uint32_t       pad0;
    EdMatOverride  overrides[ED_MAT_OVERRIDE_COUNT];

    /* Persistence paths & host hooks */
    char                 overrides_path[512];
    char                 sheet_path[512];
    EdMatStudioCallbacks callbacks;

    /* Opaque ObjC-ARC GPU holder (owned between init and shutdown) */
    void          *gpu_opaque;
} EdMatStudio;

/* ---- Override & Catalog Helpers ---- */

ED_INLINE EdMatOverride ed_mat_override_default(void) {
    return (EdMatOverride){
        .tint_r       = 1.0f,
        .tint_g       = 1.0f,
        .tint_b       = 1.0f,
        .uv_scale     = 1.0f,
        .normal_str   = 1.0f,
        .rough_bias   = 0.0f,
        .ao_str       = 1.0f,
        .parallax_str = 1.0f
    };
}

bool                  ed_mat_override_is_default(const EdMatOverride *ov);
EdMatOverride         ed_mat_override_clamp(EdMatOverride ov);
const EdMatAssetInfo *ed_mat_studio_asset_info(uint32_t flat_idx);
int32_t               ed_mat_studio_find_slug(const char *slug);

/* ---- State, Overrides & Atomic JSON Persistence ---- */

/* Initializes CPU state to clean defaults (does NOT allocate GPU resources).
 * Pass NULL for `overrides_path` to use ED_MAT_OVERRIDES_REL_PATH. */
void ed_mat_studio_defaults(EdMatStudio *s, const char *overrides_path);
void ed_mat_studio_set_callbacks(EdMatStudio *s, EdMatStudioCallbacks cb);
void ed_mat_studio_set_image_slot(EdMatStudio *s, uint32_t slot_idx);
void ed_mat_studio_select(EdMatStudio *s, uint32_t flat_idx);
void ed_mat_studio_select_pbr(EdMatStudio *s, uint32_t mat_idx);
void ed_mat_studio_reset_view(EdMatStudio *s);
void ed_mat_studio_reset_material(EdMatStudio *s, uint32_t mat_idx);
void ed_mat_studio_reset_all(EdMatStudio *s);
void ed_mat_studio_step(EdMatStudio *s, float dt);
void ed_mat_studio_build_uniforms(const EdMatStudio *s, EdMatPreviewUniforms *out);

const EdMatOverride *ed_mat_studio_overrides(const EdMatStudio *s);
uint32_t             ed_mat_studio_override_gen(const EdMatStudio *s);

/* APFS-safe atomic JSON write (temp file + F_FULLFSYNC/fsync + rename).
 * Creates parent directories if missing. NULL path uses s->overrides_path. */
bool ed_mat_studio_save_overrides(EdMatStudio *s, const char *path_or_null);
/* Loads overrides JSON (validates & clamps; missing entries keep defaults).
 * Returns false if file is missing, unreadable, or malformed JSON. */
bool ed_mat_studio_load_overrides(EdMatStudio *s, const char *path_or_null);

/* ---- Metal 3.2 Preview & ed_ui Integration (ObjC ARC only) ---- */

#ifdef __OBJC__

/* Creates the `ed_mat_preview_vs` / `ed_mat_preview_fs` PSO, the offscreen
 * `RGBA8Unorm_sRGB` preview texture (`preview_dim` = 256 or 384; 0 -> 384),
 * and a 448 B shared override buffer. Also binds `image_slot` in `ed_ui`. */
bool ed_mat_studio_init(EdMatStudio *s,
                        id<MTLDevice> dev,
                        id<MTLLibrary> lib,
                        uint32_t preview_dim,
                        uint32_t image_slot);

/* Recreates the offscreen preview texture at 256 or 384 (clamped [128, 1024]). */
bool ed_mat_studio_resize(EdMatStudio *s, id<MTLDevice> dev, uint32_t preview_dim);

/* Releases all Metal resources and clears the bound `ed_ui` image slot. */
void ed_mat_studio_shutdown(EdMatStudio *s);

id<MTLTexture> ed_mat_studio_preview_texture(const EdMatStudio *s);
/* Returns a 448 B MTLStorageModeShared buffer synced to s->overrides[0..13]. */
id<MTLBuffer>  ed_mat_studio_override_buffer(EdMatStudio *s);

/* Advances auto-rotation by `dt`, encodes the 1-triangle offscreen preview pass
 * into `cb`, and refreshes `ed_ui_set_image_slot(s->image_slot, tex)`.
 * Safe no-op if `bank` is NULL or any required texture/sampler is nil. */
bool ed_mat_studio_render(EdMatStudio *s,
                          id<MTLCommandBuffer> cb,
                          const PbrTexBank *bank,
                          float dt);

/* Draws the studio inside an already-open `ed_ui` panel (single-column). */
uint32_t ed_mat_studio_draw_contents(EdMatStudio *s, const PbrTexBank *bank);

/* Draws a self-contained panel (auto-splits into 2 columns when rect.w >= 540 pt). */
uint32_t ed_mat_studio_draw_panel(EdMatStudio *s, const PbrTexBank *bank, EdRect rect);

/* Draws a centered floating modal window when `*open` is true. */
uint32_t ed_mat_studio_draw_modal(EdMatStudio *s, const PbrTexBank *bank, bool *open);

#endif /* __OBJC__ */
#endif /* !__METAL_VERSION__ */

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
} /* extern "C" */
#endif

#endif /* BOW_ED_MAT_STUDIO_H */
