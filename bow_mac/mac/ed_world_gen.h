#ifndef BOW_ED_WORLD_GEN_H
#define BOW_ED_WORLD_GEN_H

/*
 * bow — Procedural Terrain Erosion, Feature Stamps, Auto-Biome Splat Painter
 *       & Auto-Scatter Forest/Rocks (`ed_world_gen.h`)
 *
 * Operates directly on `EdTerrain`:
 *   - 221x221 f32 height-delta grid over [-220, +220] m (step = 2.0 m).
 *   - 256x256x2 RGBA8Unorm PBR splat override:
 *       Slice 0: R=grass, G=dirt, B=rock, A=moss (normalized with sand/snow)
 *       Slice 1: R=sand,  G=snow, B=override_alpha, A=grass_kill
 *   - Undo-friendly: emits the exact `ED_OP_TERR_TILE`, `ED_OP_SPLAT`, and
 *     `ED_TERR_UNDO_TAG_SCAT` (`ED_OP_BLOB`) payloads consumed by
 *     `ed_terrain_apply_undo()`, so Cmd+Z / Cmd+Shift+Z work with zero edits
 *     to `ed_terrain.m`.
 *   - Pure C23 & ObjC-ARC compatible. Zero 3-lane vectors.
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "ed_terrain.h"
#include "ed_ui.h"

#ifdef __cplusplus
extern "C" {
#endif

/* -------------------------------------------------------------------------- */
/* 1. Constants & Enums                                                       */
/* -------------------------------------------------------------------------- */

#define ED_WG_DEFAULT_SEED        45079u
#define ED_WG_DEFAULT_SPAWN_X     0.0f
#define ED_WG_DEFAULT_SPAWN_Z     34.0f
#define ED_WG_DEFAULT_SPAWN_R     8.0f
#define ED_WG_MAX_SCATTER_OUT     512u
#define ED_WG_MAX_DROPLETS        16000
#define ED_WG_MIN_DROPLETS        500
#define ED_WG_MAX_THERMAL_ITERS   32

typedef enum : uint8_t {
    ED_WG_STAMP_RIDGE        = 0u,
    ED_WG_STAMP_PLATEAU      = 1u,
    ED_WG_STAMP_CRATER       = 2u,
    ED_WG_STAMP_MESA         = 3u,
    ED_WG_STAMP_VALLEY_CARVE = 4u,
    ED_WG_STAMP_SMOOTH_ALL   = 5u,
    ED_WG_STAMP_RESET_DELTAS = 6u,
    ED_WG_STAMP_COUNT        = 7u
} EdWorldStampKind;

typedef enum : uint8_t {
    ED_WG_BIOME_LUSH_ALPINE      = 0u,
    ED_WG_BIOME_SCORCHED_ECLIPSE = 1u,
    ED_WG_BIOME_AUTUMN_GOLD      = 2u,
    ED_WG_BIOME_FROST_KISSED     = 3u,
    ED_WG_BIOME_COUNT            = 4u
} EdWorldBiome;

typedef enum : uint8_t {
    ED_WG_ACT_NONE          = 0u,
    ED_WG_ACT_ERODE_HYDRO   = 1u,
    ED_WG_ACT_ERODE_THERMAL = 2u,
    ED_WG_ACT_ERODE_BOTH    = 3u,
    ED_WG_ACT_STAMP         = 4u,
    ED_WG_ACT_RESET_DELTAS  = 5u,
    ED_WG_ACT_PAINT_BIOME   = 6u,
    ED_WG_ACT_CLEAR_SPLAT   = 7u,
    ED_WG_ACT_SCATTER       = 8u
} EdWorldGenAction;

/* -------------------------------------------------------------------------- */
/* 2. Generator State (Zero 3-Lane Vectors)                                   */
/* -------------------------------------------------------------------------- */

typedef struct EdWorldGen {
    /* Shared seed & protection guards */
    uint32_t         seed;
    float            spawn_x;
    float            spawn_z;
    float            spawn_guard_m;
    bool             protect_platforms;
    bool             protect_spawn;
    bool             protect_arch;
    bool             reseat_props;

    /* Hydraulic-droplet & thermal erosion */
    int32_t          droplets;          /* [500..16000], default 5000 */
    int32_t          droplet_steps;     /* [16..96], default 48 */
    int32_t          erode_radius;      /* [1..3] cells, default 2 */
    int32_t          thermal_iters;     /* [1..32], default 10 */
    float            erode_strength;    /* [0.1..2.0], default 1.0 */
    float            inertia;           /* [0.0..0.8], default 0.15 */
    float            sediment_cap;      /* [0.5..12.0], default 4.0 */
    float            erode_rate;        /* [0.05..0.9], default 0.30 */
    float            deposit_rate;      /* [0.05..0.9], default 0.30 */
    float            evaporate;         /* [0.005..0.15], default 0.02 */
    float            talus_deg;         /* [15..60], default 34.0 */
    float            thermal_rate;      /* [0.05..0.5], default 0.35 */

    /* Terrain feature stamps */
    EdWorldStampKind stamp_kind;
    EdWorldBiome     biome;
    uint8_t          pad0;
    uint8_t          pad1;
    float            stamp_radius_m;    /* [8..120], default 36.0 */
    float            stamp_amp_m;       /* [1..32], default 10.0 */
    float            stamp_x;           /* [-180..180], default 0.0 */
    float            stamp_z;           /* [-180..180], default 0.0 */
    float            stamp_yaw_deg;     /* [-180..180], default 0.0 */

    /* Auto-biome splat painter */
    float            biome_strength;    /* override_alpha [0..1], default 0.90 */
    float            biome_moisture;    /* [0..1], default 0.50 */
    float            biome_noise_scale; /* [0.01..0.10] m^-1, default 0.03 */
    float            biome_snow_offset; /* [-15..20] m, default 0.0 */
    bool             biome_keep_path;
    bool             biome_kill_grass;
    bool             scatter_replace_natural;
    bool             scatter_avoid_corridor;

    /* Auto-scatter forest & rocks */
    float            scatter_density;       /* [0.1..1.0], default 0.55 */
    float            scatter_min_spacing;   /* [1.5..16.0] m, default 4.5 */
    float            scatter_slope_max_deg; /* [5..55] deg, default 30.0 */
    float            scatter_radius_m;      /* [30..200] m, default 105.0 */
    float            scatter_tree_ratio;    /* [0..1], default 0.65 */
    int32_t          scatter_max_count;     /* [16..512], default 160 */

    /* Telemetry from most recent operation */
    float            last_op_ms;
    uint32_t         last_changed_count;
    char             last_status[64];
} EdWorldGen;

/* -------------------------------------------------------------------------- */
/* 3. Lifecycle & Metadata                                                    */
/* -------------------------------------------------------------------------- */

void        ed_world_gen_init(EdWorldGen *wg, uint32_t seed);
const char *ed_world_gen_stamp_name(EdWorldStampKind kind);
const char *ed_world_gen_biome_name(EdWorldBiome biome);

/* -------------------------------------------------------------------------- */
/* 4. Erosion & Feature Stamps (221x221 f32 height-delta grid)                */
/* -------------------------------------------------------------------------- */

/* Builds a [0..1] per-vertex editability mask (len = ED_TERR_VERT_COUNT).
 * 0 = fully locked (platform/spawn/arch), 1 = freely editable. */
void ed_world_gen_build_mask(const EdWorldGen *wg,
                             const BowPlatform *platforms, uint32_t platform_count,
                             float *out_mask);

/* Returns true if any height-delta tile changed. */
bool ed_world_gen_erode_hydraulic(EdWorldGen *wg, EdTerrain *terr,
                                  EdDocument *doc, EdHostBridge *host,
                                  bool push_undo);
bool ed_world_gen_erode_thermal(EdWorldGen *wg, EdTerrain *terr,
                                EdDocument *doc, EdHostBridge *host,
                                bool push_undo);
/* Runs hydraulic droplets followed by thermal relaxation as ONE undo entry. */
bool ed_world_gen_erode_both(EdWorldGen *wg, EdTerrain *terr,
                             EdDocument *doc, EdHostBridge *host,
                             bool push_undo);

/* Applies `kind` (using wg->stamp_* and wg->seed). */
bool ed_world_gen_apply_stamp(EdWorldGen *wg, EdWorldStampKind kind,
                              EdTerrain *terr, EdDocument *doc,
                              EdHostBridge *host, bool push_undo);

/* -------------------------------------------------------------------------- */
/* 5. Auto-Biome Splat Painter (256x256x2 RGBA8Unorm)                         */
/* -------------------------------------------------------------------------- */

bool ed_world_gen_paint_biome(EdWorldGen *wg, EdWorldBiome biome,
                              EdTerrain *terr, EdDocument *doc,
                              EdHostBridge *host, bool push_undo);

/* -------------------------------------------------------------------------- */
/* 6. Auto-Scatter Forest & Rocks                                             */
/* -------------------------------------------------------------------------- */

/* Pure generator: writes up to `max_out` newly scattered BowProp entries into
 * `out_props`, avoiding platforms, path, pond, arch, spawn, and existing props.
 * Returns the number of generated props. */
uint32_t ed_world_gen_scatter_props(const EdWorldGen *wg,
                                    const EdTerrain *terr,
                                    const BowPlatform *platforms, uint32_t platform_count,
                                    const BowProp *existing_props, uint32_t existing_count,
                                    BowProp *out_props, uint32_t max_out);

/* Generates and commits scattered props into `doc->props` (with undo & host
 * upload). Respects `wg->scatter_replace_natural` (preserves ARCH & TARGET). */
uint32_t ed_world_gen_apply_scatter(EdWorldGen *wg, EdTerrain *terr,
                                    EdDocument *doc, EdHostBridge *host,
                                    bool push_undo);

/* -------------------------------------------------------------------------- */
/* 7. Compact Immediate-Mode UI Panel (uses singleton `ed_ui.h`)              */
/* -------------------------------------------------------------------------- */

/* Draws controls directly inside the caller's currently open `ed_ui` panel. */
EdWorldGenAction ed_world_gen_draw_contents(EdWorldGen *wg, EdTerrain *terr,
                                            EdDocument *doc, EdHostBridge *host);

/* Draws a standalone scrollable "World Gen" panel inside `rect`. */
EdWorldGenAction ed_world_gen_draw_panel(EdWorldGen *wg, EdTerrain *terr,
                                         EdDocument *doc, EdHostBridge *host,
                                         EdRect rect);

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* BOW_ED_WORLD_GEN_H */