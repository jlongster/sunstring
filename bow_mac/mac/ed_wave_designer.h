#ifndef BOW_ED_WAVE_DESIGNER_H
#define BOW_ED_WAVE_DESIGNER_H

/*
 * bow — Visual Wave & Army-Formation Designer (`ed_wave_designer.h`)
 *
 * - Edits up to 16 named Encounter / Wave Presets:
 *     * Total Rift count & Dawn Ally count (validated against HORDE_MAX_CAP).
 *     * 8-archetype percentage sliders (6 Rift + 2 Dawn) with per-faction
 *       auto-normalization and a stacked horizontal composition bar
 *       (Rift dark-crimson/ember vs Dawn ivory-gold).
 *     * 6 Army-Formation presets: Line, Wedge, Pincer, Phalanx, Surround,
 *       Cavalry Flank, with a 2D top-down tactical preview canvas (Local and
 *       full-Valley [-128, 128] m modes; drag in Valley mode to move center).
 *     * Spawn center (X, Z), radius, facing angle, deterministic seed, and
 *       BowMood ID (BOW_MOOD_GOLDEN_HOUR .. BOW_MOOD_RADIANT_DAWN).
 *     * 1-click Spawn / Test Wave callback + APFS-safe atomic JSON Save/Load
 *       (`assets/levels/waves.json`).
 * - Pure C23 / ObjC-ARC ABI. Zero 3-lane vectors.
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "ed_ui.h"
#include "game_abi.h"
#include "horde_abi.h"

#ifdef __cplusplus
extern "C" {
#endif

#define ED_WAVE_SCHEMA            1u
#define ED_WAVE_MAX_PRESETS       16u
#define ED_WAVE_DEFAULT_COUNT     8u
#define ED_WAVE_NAME_MAX          64u
#define ED_WAVE_PATH_MAX          512u
#define ED_WAVE_STATUS_MAX        160u
#define ED_WAVE_PREVIEW_MAX_DOTS  220u
#define ED_WAVE_MIN_RADIUS_M      6.0f
#define ED_WAVE_MAX_RADIUS_M      118.0f
#define ED_WAVE_DEFAULT_PATH      "assets/levels/waves.json"

typedef enum : uint8_t {
    ED_WAVE_FORM_LINE          = 0u,
    ED_WAVE_FORM_WEDGE         = 1u,
    ED_WAVE_FORM_PINCER        = 2u,
    ED_WAVE_FORM_PHALANX       = 3u,
    ED_WAVE_FORM_SURROUND      = 4u,
    ED_WAVE_FORM_CAVALRY_FLANK = 5u,
    ED_WAVE_FORM_COUNT         = 6u
} EdWaveFormation;

typedef enum : uint8_t {
    ED_WAVE_ACT_NONE     = 0u,
    ED_WAVE_ACT_SELECTED = 1u,
    ED_WAVE_ACT_CHANGED  = 2u,
    ED_WAVE_ACT_SPAWN    = 3u,
    ED_WAVE_ACT_SAVED    = 4u,
    ED_WAVE_ACT_LOADED   = 5u
} EdWaveAction;

typedef struct EdWavePreset {
    char            name[ED_WAVE_NAME_MAX];
    uint32_t        rift_count;                  /* 0 .. HORDE_MAX_CAP */
    uint32_t        dawn_count;                  /* 0 .. HORDE_MAX_CAP */
    float           arch_pct[HORDE_ARCH_COUNT];  /* Rift 6 sum to 100, Dawn 2 sum to 100 */
    float           center_x;                    /* [-HORDE_WORLD_HALF, +HORDE_WORLD_HALF] m */
    float           center_z;                    /* [-HORDE_WORLD_HALF, +HORDE_WORLD_HALF] m */
    float           radius;                      /* [ED_WAVE_MIN_RADIUS_M, ED_WAVE_MAX_RADIUS_M] m */
    float           facing_deg;                  /* [-180, 180] deg, 0 = facing +Z */
    uint32_t        mood;                        /* BOW_MOOD_* (0 .. BOW_MOOD_COUNT - 1) */
    uint32_t        seed;                        /* deterministic layout/spawn seed */
    EdWaveFormation formation;
    uint8_t         pad0, pad1, pad2;
} EdWavePreset;

typedef void (*EdWaveSpawnFn)(const EdWavePreset *preset, uint32_t preset_idx, void *userdata);

typedef struct EdWaveDesigner {
    EdWavePreset  presets[ED_WAVE_MAX_PRESETS];
    uint32_t      count;
    uint32_t      selected;
    uint32_t      last_spawn_idx;
    bool          auto_normalize;
    bool          valley_view;      /* false = zoomed Local, true = [-128, 128] m Valley */
    bool          dragging_center;
    bool          dirty;
    bool          status_is_err;
    uint8_t       pad0, pad1, pad2;

    EdWaveSpawnFn spawn_cb;
    void         *spawn_user;

    char          file_path[ED_WAVE_PATH_MAX];
    char          status[ED_WAVE_STATUS_MAX];
} EdWaveDesigner;

/* Lifecycle & defaults */
void ed_wave_designer_init(EdWaveDesigner *d, const char *json_path);
void ed_wave_designer_seed_defaults(EdWaveDesigner *d);
void ed_wave_designer_set_spawn_cb(EdWaveDesigner *d, EdWaveSpawnFn fn, void *userdata);

/* Preset management */
EdWavePreset       *ed_wave_designer_current(EdWaveDesigner *d);
const EdWavePreset *ed_wave_designer_get(const EdWaveDesigner *d, uint32_t idx);
bool                ed_wave_designer_add(EdWaveDesigner *d, const char *name);
bool                ed_wave_designer_duplicate(EdWaveDesigner *d, uint32_t idx);
bool                ed_wave_designer_remove(EdWaveDesigner *d, uint32_t idx);

/* Composition math & deterministic tactical formation sampling */
void ed_wave_preset_normalize(EdWavePreset *p);
void ed_wave_preset_set_arch_pct(EdWavePreset *p, uint32_t arch, float pct, bool auto_norm);
void ed_wave_preset_compute_counts(const EdWavePreset *p, uint32_t out_counts[HORDE_ARCH_COUNT]);

/* Samples world-space (x, z) for unit `idx` of `count` in faction `is_ally`. */
void ed_wave_sample_formation(const EdWavePreset *p,
                              uint32_t idx,
                              uint32_t count,
                              bool is_ally,
                              uint32_t arch,
                              float *out_x,
                              float *out_z);

/* Metadata lookups */
const char *ed_wave_formation_name(EdWaveFormation f);
const char *ed_wave_mood_name(uint32_t mood);
const char *ed_wave_arch_name(uint32_t arch);
uint32_t    ed_wave_arch_color(uint32_t arch); /* sRGB 0xAARRGGBB */

/* APFS-safe atomic JSON persistence (pass NULL path to use d->file_path) */
bool ed_wave_designer_save(EdWaveDesigner *d, const char *path);
bool ed_wave_designer_load(EdWaveDesigner *d, const char *path);

/* Immediate-mode UI via ed_ui */
EdWaveAction ed_wave_designer_draw(EdWaveDesigner *d, EdRect rect);
void         ed_wave_designer_draw_preview(EdWaveDesigner *d, EdRect rect, bool *out_changed);

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* BOW_ED_WAVE_DESIGNER_H */
