#ifndef BOW_ED_PHOTO_H
#define BOW_ED_PHOTO_H

/*
 * bow — Ghost of Tsushima-Style In-Game Photo Mode (`ed_photo.h`)
 *
 *   - Minimal floating corner drawer (toggleable with `H` to hide all UI before
 *     snapping; `Enter` / `C` to capture PNG; `Esc` to request exit).
 *   - Freeze / Slow-Mo presets: 0.0x, 0.05x, 0.25x, 1.0x.
 *   - FOV 24..105 deg with 35mm full-frame (36 mm horizontal) lens-mm readout
 *     and 1-click 18mm / 35mm / 50mm / 85mm prime chips.
 *   - Camera roll (-45..+45 deg) and exposure EV (-2..+2 EV, mult = 2^EV).
 *   - BowMood quick-pick: Golden / Dusk / Storm / Eclipse / Dawn (BOW_MOOD_*).
 *   - Composition overlays: Rule-of-Thirds, Golden-Ratio (phi), and 2.39:1
 *     anamorphic letterbox cinema bars (optionally baked into saved PNGs).
 *   - Hide Bow / Hide HUD toggles.
 *   - 1-click full-resolution sRGB PNG capture via ImageIO to
 *     `~/Desktop/sunstring_<YYYYMMDD_HHMMSS>.png` (collision-safe `_01`, `_02`...)
 *     with a subtle white shutter flash and `ed_ui_toast` feedback.
 *
 * Invariants:
 *   - Pure C23 / ObjC-ARC ABI. Zero 3-lane vectors (always float[4]).
 *   - Metal texture capture helper is guarded by `#ifdef __OBJC__`.
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "ed_ui.h"
#include "game_abi.h"

#ifdef __cplusplus
extern "C" {
#endif

/* -------------------------------------------------------------------------- */
/* 1. Constants & Enums                                                       */
/* -------------------------------------------------------------------------- */

#define ED_PHOTO_FOV_MIN_DEG      24.0f
#define ED_PHOTO_FOV_MAX_DEG      105.0f
#define ED_PHOTO_FOV_DEFAULT_DEG  60.0f
#define ED_PHOTO_ROLL_MIN_DEG     (-45.0f)
#define ED_PHOTO_ROLL_MAX_DEG     45.0f
#define ED_PHOTO_EV_MIN           (-2.0f)
#define ED_PHOTO_EV_MAX           2.0f
#define ED_PHOTO_CINEMA_ASPECT    2.39f
#define ED_PHOTO_SENSOR_HALF_MM   18.0f   /* 36 mm full-frame half-width */
#define ED_PHOTO_DRAWER_W_PT      276.0f
#define ED_PHOTO_DRAWER_H_PT      428.0f
#define ED_PHOTO_DRAWER_MARGIN_PT 16.0f
#define ED_PHOTO_FLASH_DUR_S      0.28f
#define ED_PHOTO_FLASH_PEAK_ALPHA 0.55f
#define ED_PHOTO_PATH_CAP         512u
#define ED_PHOTO_PRIME_COUNT      4u

typedef enum : uint8_t {
    ED_PHOTO_SPEED_FREEZE = 0u, /* 0.00x */
    ED_PHOTO_SPEED_005    = 1u, /* 0.05x */
    ED_PHOTO_SPEED_025    = 2u, /* 0.25x */
    ED_PHOTO_SPEED_100    = 3u, /* 1.00x */
    ED_PHOTO_SPEED_COUNT  = 4u
} EdPhotoSpeed;

typedef enum : uint8_t {
    ED_PHOTO_GRID_NONE   = 0u,
    ED_PHOTO_GRID_THIRDS = 1u,
    ED_PHOTO_GRID_GOLDEN = 2u,
    ED_PHOTO_GRID_COUNT  = 3u
} EdPhotoGrid;

typedef enum : uint8_t {
    ED_PHOTO_CORNER_BOTTOM_LEFT  = 0u,
    ED_PHOTO_CORNER_BOTTOM_RIGHT = 1u,
    ED_PHOTO_CORNER_TOP_LEFT     = 2u,
    ED_PHOTO_CORNER_TOP_RIGHT    = 3u,
    ED_PHOTO_CORNER_COUNT        = 4u
} EdPhotoCorner;

/* Bitmask returned by ed_photo_handle_keys / ed_photo_draw */
enum : uint32_t {
    ED_PHOTO_ACT_NONE          = 0u,
    ED_PHOTO_ACT_CAPTURE       = 1u << 0, /* capture_pending latched; snap clean frame */
    ED_PHOTO_ACT_MOOD_CHANGED  = 1u << 1, /* mood_idx / mood_override changed */
    ED_PHOTO_ACT_SPEED_CHANGED = 1u << 2, /* speed_idx / time_scale changed */
    ED_PHOTO_ACT_CAM_CHANGED   = 1u << 3, /* fov_deg / roll_deg / exposure_ev changed */
    ED_PHOTO_ACT_TOGGLE_UI     = 1u << 4, /* ui_hidden toggled */
    ED_PHOTO_ACT_VIS_CHANGED   = 1u << 5, /* hide_bow / hide_hud / letterbox / grid changed */
    ED_PHOTO_ACT_RESET         = 1u << 6, /* camera & grade reset to defaults */
    ED_PHOTO_ACT_CLOSE         = 1u << 7  /* user pressed Esc or Close button */
};

/* -------------------------------------------------------------------------- */
/* 2. State                                                                   */
/* -------------------------------------------------------------------------- */

typedef struct EdPhotoState {
    bool          active;
    bool          ui_hidden;          /* toggled with H */
    bool          hide_bow;           /* default true */
    bool          hide_hud;           /* default true */
    bool          letterbox;          /* 2.39:1 cinema bars */
    bool          bake_letterbox_png; /* stamp 2.39:1 bars onto captured PNG (default true) */
    bool          mood_override;      /* true once user picks a BowMood chip */
    bool          capture_pending;    /* set on Capture click / Enter / C; cleared on save */

    EdPhotoSpeed  speed_idx;          /* default ED_PHOTO_SPEED_FREEZE */
    EdPhotoGrid   grid;               /* default ED_PHOTO_GRID_NONE */
    EdPhotoCorner corner;             /* default ED_PHOTO_CORNER_BOTTOM_LEFT */
    uint8_t       mood_idx;           /* BOW_MOOD_* (0..BOW_MOOD_COUNT-1) */

    float         time_scale;         /* 0.0, 0.05, 0.25, 1.0 */
    float         fov_deg;            /* [24, 105], default 60 */
    float         roll_deg;           /* [-45, +45], default 0 */
    float         exposure_ev;        /* [-2, +2], default 0 */

    float         flash_t;            /* [0, 1] remaining shutter-flash envelope */
    float         hide_hint_t;        /* brief fade timer when UI is first hidden (not on capture) */
    uint32_t      capture_count;      /* PNGs saved this session */
    bool          last_capture_ok;
    uint8_t       pad0, pad1, pad2;

    char          output_dir[ED_PHOTO_PATH_CAP];        /* empty => ~/Desktop */
    char          last_capture_path[ED_PHOTO_PATH_CAP]; /* full path of last saved PNG */
} EdPhotoState;

/* -------------------------------------------------------------------------- */
/* 3. Lifecycle, Optics & Mood Helpers                                        */
/* -------------------------------------------------------------------------- */

void  ed_photo_init(EdPhotoState *ps);
void  ed_photo_reset_params(EdPhotoState *ps);
void  ed_photo_set_active(EdPhotoState *ps, bool active, uint32_t current_mood_idx);
void  ed_photo_set_speed(EdPhotoState *ps, EdPhotoSpeed speed);
void  ed_photo_tick(EdPhotoState *ps, float dt_unscaled);

float ed_photo_time_scale(const EdPhotoState *ps);
float ed_photo_speed_value(EdPhotoSpeed speed);
float ed_photo_exposure_mult(const EdPhotoState *ps); /* exp2f(exposure_ev) */
float ed_photo_roll_rad(const EdPhotoState *ps);

/* 35mm full-frame (36 mm horizontal) equivalent focal length conversions.
 * Maps 18mm -> 90.0 deg, 35mm -> 54.4 deg, 50mm -> 39.6 deg, 85mm -> 24.0 deg. */
float       ed_photo_fov_to_mm(float fov_deg);
float       ed_photo_mm_to_fov(float focal_mm);
const char *ed_photo_mood_label(uint32_t mood_idx);

/* Writes a column-major 4x4 Z-axis camera roll matrix for `roll_deg`. */
void ed_photo_build_roll_mat4(float roll_deg, float out_m[16]);

/* Applies exposure EV (post_params[0] *= 2^EV) to a caller-selected BowMood. */
void ed_photo_apply_mood(const EdPhotoState *ps, BowMood *mood_io);

/* Returns the unobstructed inner frame rect inside (w_pt x h_pt), accounting
 * for 2.39:1 letterbox (or pillarbox on ultrawide > 2.39:1) when enabled. */
EdRect ed_photo_frame_rect(float w_pt, float h_pt, bool letterbox);

/* Returns the floating corner drawer rect (zero rect when inactive or hidden). */
EdRect ed_photo_drawer_rect(const EdPhotoState *ps, float w_pt, float h_pt);

/* True when the host should suppress HUD / bow / photo drawer on this frame. */
bool ed_photo_should_hide_bow(const EdPhotoState *ps);
bool ed_photo_should_hide_hud(const EdPhotoState *ps);
bool ed_photo_should_hide_ui(const EdPhotoState *ps);

/* -------------------------------------------------------------------------- */
/* 4. Input, Overlays & Floating Corner Drawer                                */
/* -------------------------------------------------------------------------- */

/* Processes H (toggle UI), Enter/C (request capture), Esc (close).
 * Ignored while text input is active or Cmd/Ctrl/Opt is held. */
uint32_t ed_photo_handle_keys(EdPhotoState *ps, const EdInput *in);

/* Draws 2.39:1 letterbox bars, optional composition grid (inside the frame),
 * and the decaying white shutter flash (suppressed while capture_pending). */
void ed_photo_draw_overlays(const EdPhotoState *ps, float w_pt, float h_pt,
                            bool include_grid);

/* All-in-one per-frame update + overlay + floating corner drawer draw.
 * Call between ed_ui_begin() and ed_ui_end(). Returns ED_PHOTO_ACT_* bitmask. */
uint32_t ed_photo_draw(EdPhotoState *ps, const EdInput *in,
                       float w_pt, float h_pt, float dt_unscaled);

/* -------------------------------------------------------------------------- */
/* 5. Full-Resolution ImageIO PNG Capture                                     */
/* -------------------------------------------------------------------------- */

void ed_photo_request_capture(EdPhotoState *ps);
void ed_photo_trigger_flash(EdPhotoState *ps);

/* Builds `~/Desktop/sunstring_<YYYYMMDD_HHMMSS>.png` (or inside `dir_override`
 * if non-NULL and non-empty), appending `_01`, `_02`, ... on same-second clash. */
bool ed_photo_make_output_path(char *out_path, size_t cap, const char *dir_override);

/* Encodes an 8-bit/channel BGRA8 or RGBA8 buffer as an opaque sRGB PNG via
 * ImageIO. Optionally stamps 2.39:1 black letterbox bars onto the saved copy.
 * Clears ps->capture_pending, fires shutter flash + toast on `ps` (if non-NULL). */
bool ed_photo_capture_pixels(EdPhotoState *ps,
                             const void *pixels,
                             uint32_t width, uint32_t height,
                             size_t bytes_per_row,
                             bool is_bgra,
                             bool bake_letterbox,
                             const char *explicit_path_or_null,
                             char *out_path, size_t out_cap);

#ifdef __OBJC__
@protocol MTLTexture, MTLCommandQueue;
/* Captures a full-res MTLTexture (BGRA8Unorm[_sRGB], RGBA8Unorm[_sRGB], or
 * RGBA16Float). For MTLStorageModePrivate textures, pass a valid `queue` to
 * perform a synchronous blit into a temporary shared staging buffer. */
bool ed_photo_capture_texture(EdPhotoState *ps,
                              id<MTLTexture> tex,
                              id<MTLCommandQueue> queue_or_null,
                              bool bake_letterbox,
                              const char *explicit_path_or_null,
                              char *out_path, size_t out_cap);
#endif

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* BOW_ED_PHOTO_H */