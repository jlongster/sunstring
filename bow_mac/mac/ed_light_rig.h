#ifndef BOW_ED_LIGHT_RIG_H
#define BOW_ED_LIGHT_RIG_H

/*
 * bow — In-Engine Dynamic Light & 3-Point Studio-Rig Designer (`ed_light_rig.h`)
 *
 *   - Up to 32 named Scene Point / Torch Lights:
 *       pos[3], color[3] (sRGB 0..1), kelvin (1800K..10000K, accurate
 *       Tanner-Helland blackbody via `ed_light_kelvin_to_rgb`), intensity (cd),
 *       radius_m, flicker_amp, flicker_hz, pulse_mode
 *       (Steady / Torch Flicker / Heartbeat / Rift Arc), enabled, cast_halo.
 *   - `ed_light_rig_eval()` emits linear-HDR `VfxProxyLight` records (vfx_abi.h)
 *     ready for the clustered dynamic light buffer.
 *   - `ed_light_rig_draw_3d()` renders crisp wireframe radius spheres, falloff
 *     rings, and billboarded bulb icons (plus optional 3-point studio lamps)
 *     via `ed_gizmo`.
 *   - 6 SUNSTRING Light Presets (zero neon-blue):
 *       Warm Brazier (2200K), Amber Lantern (2700K), Golden Shrine (4200K),
 *       Molten Rift (crimson-amber), Eclipse Ember (deep blood-red),
 *       Dawn Sunbeam (5400K).
 *   - 1-click `Seed Valley Braziers` demo set (8 curated valley lights).
 *   - 3-Point Studio Rig (Key / Fill / Rim) for Playground & Animate with
 *     azimuth, elevation, Kelvin, intensity, interactive 2D dome dial, and
 *     4 presets: Hero Golden, Neutral, Dramatic Rim, Eclipse.
 *   - APFS-safe atomic JSON Save/Load:
 *       `assets/levels/lights.json` (dev) or
 *       `~/Library/Application Support/bow/lights.json` (inside `.app`).
 *
 * Invariants:
 *   - Pure C23 / ObjC-ARC header. Depends only on ed_ui.h, ed_gizmo.h, vfx_abi.h.
 *   - Note: `EdSceneLight` / `EdStudioLight` are CPU-only editor structs; the
 *     GPU-shared output is `VfxProxyLight` (32 B scalar-only ABI).
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "ed_ui.h"
#include "ed_gizmo.h"
#include "vfx_abi.h"

#ifdef __cplusplus
extern "C" {
#endif

/* -------------------------------------------------------------------------- */
/* 1. Constants & Enums                                                       */
/* -------------------------------------------------------------------------- */

#define ED_LIGHT_RIG_SCHEMA        1u
#define ED_LIGHT_RIG_MAX_LIGHTS    32u
#define ED_LIGHT_NAME_CAP          40u
#define ED_LIGHT_PATH_CAP          512u
#define ED_LIGHT_STATUS_CAP        160u
#define ED_LIGHT_DEFAULT_DEV_PATH  "assets/levels/lights.json"

#define ED_LIGHT_KELVIN_MIN        1800.0f
#define ED_LIGHT_KELVIN_MAX        10000.0f
#define ED_LIGHT_KELVIN_DEFAULT    2700.0f

#define ED_LIGHT_INTENSITY_MIN     0.0f
#define ED_LIGHT_INTENSITY_MAX     250.0f
#define ED_LIGHT_RADIUS_MIN_M      0.5f
#define ED_LIGHT_RADIUS_MAX_M      80.0f
#define ED_LIGHT_FLICKER_AMP_MAX   1.0f
#define ED_LIGHT_FLICKER_HZ_MIN    0.1f
#define ED_LIGHT_FLICKER_HZ_MAX    24.0f

#define ED_STUDIO_AZ_MIN_DEG       0.0f
#define ED_STUDIO_AZ_MAX_DEG       360.0f
#define ED_STUDIO_EL_MIN_DEG       (-30.0f)
#define ED_STUDIO_EL_MAX_DEG       85.0f
#define ED_STUDIO_INTENSITY_MAX    10.0f
#define ED_STUDIO_RADIUS_MIN_M     2.0f
#define ED_STUDIO_RADIUS_MAX_M     24.0f
#define ED_STUDIO_RADIUS_DEFAULT_M 6.0f

typedef enum : uint8_t {
    ED_LIGHT_PULSE_STEADY    = 0u,
    ED_LIGHT_PULSE_TORCH     = 1u,
    ED_LIGHT_PULSE_HEARTBEAT = 2u,
    ED_LIGHT_PULSE_RIFT_ARC  = 3u,
    ED_LIGHT_PULSE_COUNT     = 4u
} EdLightPulseMode;

typedef enum : uint8_t {
    ED_LIGHT_PRESET_WARM_BRAZIER  = 0u, /* 2200K */
    ED_LIGHT_PRESET_AMBER_LANTERN = 1u, /* 2700K */
    ED_LIGHT_PRESET_GOLDEN_SHRINE = 2u, /* 4200K */
    ED_LIGHT_PRESET_MOLTEN_RIFT   = 3u, /* crimson-amber */
    ED_LIGHT_PRESET_ECLIPSE_EMBER = 4u, /* deep blood-red */
    ED_LIGHT_PRESET_DAWN_SUNBEAM  = 5u, /* 5400K */
    ED_LIGHT_PRESET_COUNT         = 6u
} EdLightPresetId;

typedef enum : uint8_t {
    ED_STUDIO_KEY        = 0u,
    ED_STUDIO_FILL       = 1u,
    ED_STUDIO_RIM        = 2u,
    ED_STUDIO_SLOT_COUNT = 3u
} EdStudioSlot;

typedef enum : uint8_t {
    ED_STUDIO_PRESET_HERO_GOLDEN  = 0u,
    ED_STUDIO_PRESET_NEUTRAL      = 1u,
    ED_STUDIO_PRESET_DRAMATIC_RIM = 2u,
    ED_STUDIO_PRESET_ECLIPSE      = 3u,
    ED_STUDIO_PRESET_COUNT        = 4u
} EdStudioPresetId;

typedef enum : uint8_t {
    ED_LIGHT_TAB_SCENE  = 0u,
    ED_LIGHT_TAB_STUDIO = 1u,
    ED_LIGHT_TAB_COUNT  = 2u
} EdLightRigTab;

/* Bitmask returned by ed_light_rig_draw_* and ed_light_rig_manipulate_3d */
enum : uint32_t {
    ED_LIGHT_ACT_NONE           = 0u,
    ED_LIGHT_ACT_CHANGED        = 1u << 0,
    ED_LIGHT_ACT_SEL_CHANGED    = 1u << 1,
    ED_LIGHT_ACT_ADDED          = 1u << 2,
    ED_LIGHT_ACT_REMOVED        = 1u << 3,
    ED_LIGHT_ACT_SEEDED         = 1u << 4,
    ED_LIGHT_ACT_STUDIO_CHANGED = 1u << 5,
    ED_LIGHT_ACT_SAVED          = 1u << 6,
    ED_LIGHT_ACT_LOADED         = 1u << 7,
    ED_LIGHT_ACT_GIZMO_STARTED  = 1u << 8,
    ED_LIGHT_ACT_GIZMO_COMMIT   = 1u << 9
};

/* -------------------------------------------------------------------------- */
/* 2. Data Structures                                                         */
/* -------------------------------------------------------------------------- */

typedef struct EdSceneLight {
    char             name[ED_LIGHT_NAME_CAP];
    float            pos[3];       /* world-space position (m) */
    float            color[3];     /* sRGB tint [0, 1] */
    float            kelvin;       /* 1800..10000 K */
    float            intensity;    /* luminous intensity (cd, linear HDR scale) */
    float            radius_m;     /* attenuation cutoff radius (m) */
    float            flicker_amp;  /* [0, 1] modulation depth */
    float            flicker_hz;   /* [0.1, 24] modulation rate (Hz) */
    uint32_t         seed;         /* deterministic per-light phase seed */
    EdLightPulseMode pulse_mode;
    bool             enabled;
    bool             cast_halo;
    uint8_t          pad0;
} EdSceneLight;

typedef struct EdStudioLight {
    float   azimuth_deg;   /* [0, 360) deg; 0 = -Z, 90 = +X (matches host_mac.m) */
    float   elevation_deg; /* [-30, +85] deg */
    float   kelvin;        /* 1800..10000 K */
    float   intensity;     /* [0, 10] linear multiplier */
    float   color[3];      /* sRGB [0, 1] */
    bool    enabled;
    uint8_t pad0, pad1, pad2;
} EdStudioLight;

typedef struct EdStudioRig {
    EdStudioLight    lamps[ED_STUDIO_SLOT_COUNT]; /* Key, Fill, Rim */
    float            orbit_deg;                   /* global yaw offset [0, 360) */
    float            radius_m;                    /* 3D preview & proxy distance */
    EdStudioPresetId active_preset;
    bool             enabled;
    uint8_t          pad0, pad1;
} EdStudioRig;

/* Evaluated directional 3-point studio lamp (ready for Playground / Animate). */
typedef struct EdStudioLightEval {
    float   dir[4];          /* unit vector toward light (xyz, w=0) */
    float   color_srgb[4];   /* sRGB [0,1] (rgb, w=1) */
    float   color_linear[4]; /* linear HDR rgb * intensity (w=intensity) */
    float   kelvin;
    float   intensity;
    bool    enabled;
    uint8_t pad0, pad1, pad2;
    float   pad3;
} EdStudioLightEval;

typedef struct EdLightRig {
    EdSceneLight  lights[ED_LIGHT_RIG_MAX_LIGHTS];
    uint32_t      count;
    int32_t       selected;          /* -1 when none */
    uint32_t      next_seed;
    float         master_intensity;  /* [0, 4], default 1.0 */
    bool          enabled;           /* master bypass for scene lights */
    bool          show_gizmos;       /* draw 3D bulb icons & selected sphere */
    bool          show_all_radii;    /* draw full 3-axis spheres for all lights */
    bool          dirty;

    EdStudioRig   studio;

    /* Transient UI state (not serialized) */
    EdLightRigTab active_tab;
    int8_t        studio_drag_slot;  /* -1 none, 0..2 Key/Fill/Rim dial drag */
    int8_t        studio_sel_slot;   /* 0..2 focused lamp in inspector */
    bool          kelvin_dragging;
    bool          status_is_err;
    uint8_t       pad0, pad1, pad2;
    char          file_path[ED_LIGHT_PATH_CAP];
    char          status[ED_LIGHT_STATUS_CAP];
} EdLightRig;

/* -------------------------------------------------------------------------- */
/* 3. Color, Blackbody & Pulse Math                                           */
/* -------------------------------------------------------------------------- */

/* Accurate Tanner-Helland blackbody approximation, clamped to 1800K..10000K.
 * Writes normalized sRGB [0, 1] into out_rgb[0..2]. */
void  ed_light_kelvin_to_rgb(float kelvin, float out_rgb[3]);

/* Exact IEC 61966-2-1 sRGB [0,1] -> linear conversion (clamped, NaN-safe). */
float ed_light_srgb_to_linear(float c);

/* Evaluates the dimensionless intensity multiplier for a light at time_s. */
float ed_light_pulse_factor(const EdSceneLight *lt, uint32_t slot_idx, float time_s);

/* Human-readable enum labels (never NULL). */
const char *ed_light_pulse_name(EdLightPulseMode mode);
const char *ed_light_preset_name(EdLightPresetId preset);
const char *ed_studio_slot_name(EdStudioSlot slot);
const char *ed_studio_preset_name(EdStudioPresetId preset);

/* -------------------------------------------------------------------------- */
/* 4. Lifecycle, CRUD, Presets & Studio Rig                                   */
/* -------------------------------------------------------------------------- */

void    ed_light_rig_init(EdLightRig *rig, const char *path_or_null, bool load_now);
void    ed_light_rig_clear(EdLightRig *rig);

/* Applies a SUNSTRING preset to `lt` (preserves `pos`, `name` if non-empty, `seed`). */
void    ed_light_apply_preset(EdSceneLight *lt, EdLightPresetId preset);

/* Adds a new light initialized from `preset` at `pos_ws` (NULL -> {0, 2, 0}).
 * Returns new index [0..31], or -1 if full. */
int32_t ed_light_rig_add(EdLightRig *rig, EdLightPresetId preset,
                         const float pos_ws[3], const char *name_or_null);
int32_t ed_light_rig_duplicate(EdLightRig *rig, int32_t idx);
bool    ed_light_rig_remove(EdLightRig *rig, int32_t idx);

/* Replaces scene lights with a curated 8-light SUNSTRING valley brazier set. */
void    ed_light_rig_seed_valley_braziers(EdLightRig *rig);

/* Applies one of the 4 3-Point Studio Rig presets. */
void    ed_light_rig_apply_studio_preset(EdLightRig *rig, EdStudioPresetId preset);

/* -------------------------------------------------------------------------- */
/* 5. Evaluation (Scene VfxProxyLight[] & 3-Point Studio)                     */
/* -------------------------------------------------------------------------- */

/* Evaluates enabled scene lights at `time_s` into `out_lights[0..max_lights)`.
 * Returns number of VfxProxyLight entries written. */
uint32_t ed_light_rig_eval(const EdLightRig *rig, float time_s,
                           VfxProxyLight *out_lights, uint32_t max_lights);

/* Evaluates Key/Fill/Rim directional lamps (includes `studio.orbit_deg`). */
void     ed_light_rig_eval_studio(const EdLightRig *rig,
                                  EdStudioLightEval out_eval[ED_STUDIO_SLOT_COUNT]);

/* Convenience: projects enabled studio lamps onto a sphere of radius `dist_m`
 * (<= 0 uses `rig->studio.radius_m`) around `target_ws` as VfxProxyLight[]. */
uint32_t ed_light_rig_eval_studio_proxy(const EdLightRig *rig,
                                        const float target_ws[4], float dist_m,
                                        VfxProxyLight *out_lights, uint32_t max_lights);

/* -------------------------------------------------------------------------- */
/* 6. 3D Gizmo Overlay & Picking / Manipulation                               */
/* -------------------------------------------------------------------------- */

/* Draws wireframe radius spheres + crisp bulb icons via `ed_gizmo`.
 * `frame` may be NULL (falls back to world-aligned bulb icons).
 * When `draw_studio` is true and `rig->studio.enabled`, also draws Key/Fill/Rim
 * lamps around `studio_origin_ws` (NULL -> {0, 1, 0, 1}). */
void     ed_light_rig_draw_3d(const EdLightRig *rig, const EdGizmoFrame *frame,
                              float time_s, bool draw_studio,
                              const float studio_origin_ws[4]);

/* Picks scene-light bulbs on LMB click and drives `ed_gizmo_manipulate` on the
 * selected light (Move translates pos, Scale adjusts radius_m, Opt+drag clones).
 * Returns ED_LIGHT_ACT_* bitmask. */
uint32_t ed_light_rig_manipulate_3d(EdLightRig *rig, EdGizmoState *gz,
                                    const EdGizmoFrame *frame,
                                    const EdInput *in, bool allow_hit);

/* -------------------------------------------------------------------------- */
/* 7. Immediate-Mode UI Workbench                                             */
/* -------------------------------------------------------------------------- */

/* Draws the full scrollable panel inside `rect`. `spawn_pos_ws` (optional,
 * NULL -> {0, 2, 0, 1}) sets where newly added lights spawn. */
uint32_t ed_light_rig_draw_panel(EdLightRig *rig, EdRect rect, float time_s,
                                 const float spawn_pos_ws[4]);

/* Draws workbench widgets inside an already-open `ed_ui_panel_begin` scope. */
uint32_t ed_light_rig_draw_contents(EdLightRig *rig, float time_s,
                                    const float spawn_pos_ws[4]);

/* -------------------------------------------------------------------------- */
/* 8. Atomic JSON Persistence                                                 */
/* -------------------------------------------------------------------------- */

/* Resolves `~/Library/Application Support/bow/lights.json` inside a `.app`
 * bundle, otherwise `assets/levels/lights.json`. */
bool ed_light_rig_default_path(char *out, size_t cap);

/* APFS-safe atomic JSON write/read (NULL/empty path -> rig->file_path / default). */
bool ed_light_rig_save(EdLightRig *rig, const char *path_or_null);
bool ed_light_rig_load(EdLightRig *rig, const char *path_or_null);

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* BOW_ED_LIGHT_RIG_H */