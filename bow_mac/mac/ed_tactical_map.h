#ifndef BOW_ED_TACTICAL_MAP_H
#define BOW_ED_TACTICAL_MAP_H

/*
 * bow — Interactive 2D Top-Down Valley & Tactical Map (`ed_tactical_map.h`)
 *
 * - Bakes the [-128, +128] m valley heightfield ONCE into a 256x256
 *   `MTLPixelFormatRGBA8Unorm_sRGB` `MTLTexture` using `bow_terrain_height()`
 *   and `bow_path_factor()` (NW hillshading, elevation tint, Mirror Tarn pond
 *   with shoreline, worn sandstone path, 2 m / 10 m topographic contours, and
 *   subtle 115 m walk-radius ring).
 * - Optional `SDF` obstacle mask composites cleanly onto the cached 256x256
 *   texture only when toggled or when `sdf_gen` changes (uses a single `ed_ui`
 *   image slot, default `ED_TMAP_DEFAULT_IMAGE_SLOT = 5u`).
 * - Toggleable overlays: FlowField arrows, SDF obstacle mask, Platforms
 *   (towers + steps + bridges + jump-pads), Shrines (crimson=bound,
 *   gold=purified), Relics (10), Landmarks, Player + view-cone, and Orrery.
 * - Interactive zoom (1x..6x anchored at cursor), RMB/MMB pan, hover POI &
 *   coordinate tooltip, and click-to-focus / click-to-teleport callback.
 * - Works as an Editor dock panel (`World` / `ECS`), embedded widget, compact
 *   corner minimap, or sleek toggleable `M` / `Tab` modal overlay.
 * - Pure C23 / ObjC-ARC ABI (opaque GPU handle; zero 3-lane vectors).
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "ed_ui.h"
#include "host_mac.h"

#ifdef __cplusplus
extern "C" {
#endif

#define ED_TMAP_TEX_DIM             256u
#define ED_TMAP_DEFAULT_IMAGE_SLOT  5u      /* distinct from ED_MAT_DEFAULT_IMAGE_SLOT (6u) */
#define ED_TMAP_WORLD_HALF          HORDE_WORLD_HALF /* 128.0 m */
#define ED_TMAP_WORLD_SIZE          HORDE_WORLD_SIZE /* 256.0 m */
#define ED_TMAP_WALK_RADIUS_M       115.0f
#define ED_TMAP_DEFAULT_WATER_Y     0.0f
#define ED_TMAP_MIN_ZOOM            1.0f
#define ED_TMAP_MAX_ZOOM            6.0f
#define ED_TMAP_MAX_LANDMARKS       32u
#define ED_TMAP_LABEL_MAX           32u

/* Overlay visibility bitmask */
enum : uint32_t {
    ED_TMAP_OV_NONE       = 0u,
    ED_TMAP_OV_FLOW       = 1u << 0, /* FlowField RG8Snorm arrows */
    ED_TMAP_OV_SDF        = 1u << 1, /* SDF obstacle mask */
    ED_TMAP_OV_PLATFORMS  = 1u << 2, /* 7 towers + steps + bridges + jump-pads */
    ED_TMAP_OV_SHRINES    = 1u << 3, /* 4 shrines (crimson=bound, gold=purified) */
    ED_TMAP_OV_RELICS     = 1u << 4, /* 10 relics */
    ED_TMAP_OV_LANDMARKS  = 1u << 5, /* named valley anchors */
    ED_TMAP_OV_PLAYER     = 1u << 6, /* player marker + FOV view-cone */
    ED_TMAP_OV_ORRERY     = 1u << 7, /* Helion Orrery concentric rings + shockwave */
    ED_TMAP_OV_GRID       = 1u << 8, /* subtle 32 m tactical grid */
    ED_TMAP_OV_DEFAULT    = ED_TMAP_OV_PLATFORMS | ED_TMAP_OV_SHRINES |
                            ED_TMAP_OV_RELICS    | ED_TMAP_OV_LANDMARKS |
                            ED_TMAP_OV_PLAYER    | ED_TMAP_OV_ORRERY,
    ED_TMAP_OV_ALL        = 0x1FFu
};

/* Return bitmask from draw calls */
enum : uint32_t {
    ED_TMAP_ACT_NONE      = 0u,
    ED_TMAP_ACT_FOCUS     = 1u << 0, /* user clicked to focus camera */
    ED_TMAP_ACT_TELEPORT  = 1u << 1, /* user clicked to teleport player */
    ED_TMAP_ACT_VIEW      = 1u << 2, /* zoom or pan changed */
    ED_TMAP_ACT_OVERLAYS  = 1u << 3, /* overlay toggle changed */
    ED_TMAP_ACT_REBAKED   = 1u << 4, /* terrain texture was baked/updated */
    ED_TMAP_ACT_CLOSED    = 1u << 5  /* modal was closed */
};

typedef enum : uint8_t {
    ED_TMAP_CLICK_FOCUS    = 0u,
    ED_TMAP_CLICK_TELEPORT = 1u
} EdTMapClickKind;

typedef enum : uint8_t {
    ED_TMAP_LM_ANCHOR  = 0u,
    ED_TMAP_LM_WATER   = 1u,
    ED_TMAP_LM_RUIN    = 2u,
    ED_TMAP_LM_SPAWN   = 3u
} EdTMapLandmarkKind;

typedef struct EdTMapLandmark {
    char               label[ED_TMAP_LABEL_MAX];
    float              x;
    float              z;
    float              radius;   /* optional ring radius in meters (0 = pin only) */
    EdTMapLandmarkKind kind;
    uint8_t            pad0, pad1, pad2;
} EdTMapLandmark;

/* Optional custom height/path samplers (NULL -> bow_terrain_height / bow_path_factor). */
typedef float (*EdTMapSampleFn)(float x, float z, void *user);

/* Fired when the user clicks the map to focus the camera or teleport the player. */
typedef void (*EdTMapClickFn)(EdTMapClickKind kind, float wx, float wy, float wz, void *user);

/* Read-only per-frame world snapshot fed into draw calls. Any pointer may be NULL. */
typedef struct EdTMapScene {
    /* Player pose (yaw=0 faces -Z / North: fwd = (sin(yaw), -cos(yaw))) */
    float                 player_x;
    float                 player_y;
    float                 player_z;
    float                 player_yaw;
    float                 player_fov_rad; /* <= 0 defaults to 72 deg */
    float                 water_y;        /* default 0.0 m */
    float                 time_s;         /* for subtle shrine/orrery pulse */
    bool                  has_player;

    /* Optional separate editor camera marker */
    bool                  has_ed_cam;
    uint8_t               pad0, pad1;
    float                 ed_cam_x;
    float                 ed_cam_z;
    float                 ed_cam_yaw;

    /* Helion Orrery (if !has_orrery, defaults to HORDE_ORRERY_CX/CZ) */
    float                 orrery_x;
    float                 orrery_z;
    float                 orrery_shock_r;
    float                 orrery_shock_str;
    uint32_t              orrery_tier;
    bool                  has_orrery;
    uint8_t               pad2, pad3, pad4;

    /* Optional world arrays */
    const BowPlatform    *platforms;
    uint32_t              platform_count;
    const BowShrine      *shrines;
    uint32_t              shrine_count;
    const BowRelic       *relics;
    uint32_t              relic_count;
    const EdTMapLandmark *landmarks;      /* NULL -> built-in Solen Vale anchors */
    uint32_t              landmark_count;

    /* Optional nav overlays (both cover [-128, +128] m) */
    const int8_t         *flow_rg8;       /* [flow_dim * flow_dim * 2] RG8Snorm */
    uint32_t              flow_dim;       /* 0 -> HORDE_FLOW_DIM (256) */
    const float          *sdf_rgba;       /* [sdf_dim * sdf_dim * 4] {h, sdf, gx, gz} */
    uint32_t              sdf_dim;        /* 0 -> HORDE_SDF_DIM (512) */
    uint32_t              sdf_gen;        /* bump whenever sdf_rgba contents change */

    /* Optional HUD counters shown in modal header */
    uint32_t              horde_alive;
    uint32_t              ally_alive;
} EdTMapScene;

typedef struct EdTacticalMap {
    /* View state in world meters */
    float           center_x;
    float           center_z;
    float           zoom;              /* [1.0, 6.0] */
    float           water_y;           /* water_y used for cached bake */
    uint32_t        overlays;          /* ED_TMAP_OV_* */
    uint32_t        image_slot;        /* [0, ED_UI_MAX_IMAGE_SLOTS) */
    EdTMapClickKind click_mode;        /* default FOCUS in editor; Shift/dbl-click = TELEPORT */
    bool            modal_open;        /* toggleable M / Tab map state */
    bool            panning;
    bool            terrain_dirty;
    bool            sdf_uploaded;
    bool            has_hover;
    bool            has_last_click;
    bool            follow_player;     /* used by minimap (or optional lock) */
    uint32_t        uploaded_sdf_gen;
    uint32_t        uploaded_plat_hash;

    /* Last hover & click world coordinates */
    float           hover_x;
    float           hover_y;
    float           hover_z;
    float           last_click_x;
    float           last_click_y;
    float           last_click_z;
    EdTMapClickKind last_click_kind;
    uint8_t         pad0, pad1, pad2;

    /* Pan drag anchor */
    float           pan_start_mx;
    float           pan_start_my;
    float           pan_start_cx;
    float           pan_start_cz;

    /* Optional custom samplers & click callback */
    EdTMapSampleFn  height_fn;
    EdTMapSampleFn  path_fn;
    void           *sample_user;
    EdTMapClickFn   click_cb;
    void           *click_user;

    /* Cached CPU 256x256 RGBA8 base terrain (sRGB) + optional height cache */
    uint8_t        *base_rgba;         /* ED_TMAP_TEX_DIM^2 * 4 (256 KiB) */
    float          *base_h;            /* ED_TMAP_TEX_DIM^2 (256 KiB) */
    void           *gpu_opaque;        /* retained ObjC holder (MTLDevice + MTLTexture) */
} EdTacticalMap;

/* Lifecycle */
void ed_tactical_map_init(EdTacticalMap *m);
void ed_tactical_map_shutdown(EdTacticalMap *m);
void ed_tactical_map_reset_view(EdTacticalMap *m);
void ed_tactical_map_focus_world(EdTacticalMap *m, float wx, float wz, float zoom);
void ed_tactical_map_invalidate_terrain(EdTacticalMap *m);
void ed_tactical_map_set_click_cb(EdTacticalMap *m, EdTMapClickFn fn, void *user);
void ed_tactical_map_set_samplers(EdTacticalMap *m, EdTMapSampleFn height_fn,
                                  EdTMapSampleFn path_fn, void *user);
void ed_tactical_map_set_image_slot(EdTacticalMap *m, uint32_t slot_idx);

/* Helper to populate an EdTMapScene baseline from a BowFrame (pointers left NULL). */
void ed_tactical_map_scene_from_frame(EdTMapScene *out, const BowFrame *frame);

/* Coordinate conversion for a given square/rect map viewport (in logical pt). */
EdVec2 ed_tactical_map_world_to_pt(const EdTacticalMap *m, EdRect map_r, float wx, float wz);
EdVec2 ed_tactical_map_pt_to_world(const EdTacticalMap *m, EdRect map_r, float px, float py);

/* Toggle helper for M / Tab (ignores when text input is active or Cmd/Ctrl/Opt held).
 * Returns true if `m->modal_open` changed. */
bool ed_tactical_map_handle_toggle_key(EdTacticalMap *m, const EdInput *in,
                                       bool allow_m, bool allow_tab);
void ed_tactical_map_toggle(EdTacticalMap *m);

/* Drawing entry points (call inside an active ed_ui_begin/end frame). */
uint32_t ed_tactical_map_draw_panel(EdTacticalMap *m, const EdTMapScene *scene,
                                    const char *title, EdRect r);
uint32_t ed_tactical_map_draw_embedded(EdTacticalMap *m, const EdTMapScene *scene,
                                       EdRect r, bool show_toolbar);
uint32_t ed_tactical_map_draw_modal(EdTacticalMap *m, const EdTMapScene *scene, bool *open);
uint32_t ed_tactical_map_draw_minimap(EdTacticalMap *m, const EdTMapScene *scene,
                                      EdRect r, float zoom);

#ifdef __OBJC__
@protocol MTLDevice, MTLTexture;
/* Binds the Metal device & `ed_ui` image slot and allocates the 256x256
 * `MTLPixelFormatRGBA8Unorm_sRGB` texture (baked lazily on first draw or via
 * `ed_tactical_map_ensure_texture`). */
bool           ed_tactical_map_init_gpu(EdTacticalMap *m, id<MTLDevice> dev, uint32_t image_slot);
bool           ed_tactical_map_ensure_texture(EdTacticalMap *m, const EdTMapScene *scene);
id<MTLTexture> ed_tactical_map_get_texture(const EdTacticalMap *m);
#endif

#ifdef __cplusplus
}
#endif

#endif /* BOW_ED_TACTICAL_MAP_H */