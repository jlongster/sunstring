#ifndef BOW_ED_PREFABS_H
#define BOW_ED_PREFABS_H

/*
 * bow Wave 9 — Reusable Multi-Object Prefab / Stamp Library (`ed_prefabs.h`)
 *
 * - Stores relative-offset BowProp + BowPlatform clusters serialized as
 *   human-readable `*.prefab.json` via NSJSONSerialization with APFS-safe
 *   atomic writes (temp file + fsync/F_FULLFSYNC + rename).
 * - Supports yaw rotation (matching bow_core: +Z -> (sin yaw, cos yaw)),
 *   uniform scale, terrain-conforming Y snap (per-item or level-locked for
 *   bridges/twin towers), and min-corner foundation `base_y` sink.
 * - Pure C23 / ObjC-ARC ABI. Zero 3-lane vectors.
 * - Includes only `host_mac.h` so callers can include it in either order
 *   alongside `ed_ui.h` / `ed_core.h`.
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "host_mac.h"

#ifdef __cplusplus
extern "C" {
#endif

#define ED_PREFAB_SCHEMA        1u
#define ED_PREFAB_MAX_ITEMS     64u
#define ED_PREFAB_MAX_PROPS     128u
#define ED_PREFAB_MAX_PLATS     32u
#define ED_PREFAB_DEFAULT_SINK  1.5f

typedef float (*EdPrefabTerrainFn)(void *user, float x, float z);

typedef enum : uint8_t {
    ED_PREFAB_ACT_NONE     = 0u,
    ED_PREFAB_ACT_STAMPED  = 1u,
    ED_PREFAB_ACT_CREATED  = 2u,
    ED_PREFAB_ACT_SAVED    = 3u,
    ED_PREFAB_ACT_RELOADED = 4u,
    ED_PREFAB_ACT_DELETED  = 5u
} EdPrefabPanelAction;

typedef struct EdPrefabProp { /* 32 B — mirrors BowProp with relative offsets */
    float    dx, dy, dz;
    float    scale;
    float    yaw;
    uint32_t kind;   /* PROP_PINE..PROP_TARGET */
    float    tint;
    float    radius;
} EdPrefabProp;

typedef struct EdPrefabPlatform { /* 64 B — relative BowPlatform + level lock */
    float    dx, top_dy, dz, base_dy;
    float    hx, hz, deck_thick;
    uint32_t kind;       /* PLAT_TOWER..PLAT_JUMPPAD */
    float    launch_vy, nudge_x, nudge_z;
    uint32_t flags;      /* PLAT_FLAG_* */
    uint32_t keep_level; /* 1 = anchor top_y to stamp origin terrain (bridges/pairs) */
    uint32_t pad0, pad1, pad2;
} EdPrefabPlatform;

typedef struct EdPrefab {
    uint32_t         schema;
    uint32_t         prop_count;
    uint32_t         plat_count;
    float            default_sink;
    float            bounds_radius;
    bool             conform_default;
    bool             dirty;
    uint8_t          pad0, pad1;
    char             id[48];
    char             name[64];
    char             category[24];
    char             description[128];
    char             path[512];
    EdPrefabProp     props[ED_PREFAB_MAX_PROPS];
    EdPrefabPlatform plats[ED_PREFAB_MAX_PLATS];
} EdPrefab;

typedef struct EdPrefabStampOpts {
    float             origin_x;
    float             origin_y;
    float             origin_z;
    float             yaw_rad;
    float             scale;           /* <= 0 treated as 1.0 */
    float             base_y_sink;     /* >= 0; < 0 uses prefab.default_sink */
    float             prop_sink;       /* extra downward offset for props (m) */
    bool              conform_terrain; /* true = sample terrain_fn per item */
    bool              use_origin_y;    /* true = anchor_y is origin_y, not terrain(origin) */
    bool              snap_yaw_90;     /* true = quantize yaw_rad to 90 deg steps */
    uint8_t           pad0;
    EdPrefabTerrainFn terrain_fn;      /* nullable; falls back to bow_terrain_height */
    void             *terrain_user;
} EdPrefabStampOpts;

typedef struct EdPrefabStampResult {
    uint32_t props_added;
    uint32_t plats_added;
    uint32_t props_dropped;
    uint32_t plats_dropped;
} EdPrefabStampResult;

typedef struct EdPrefabLib {
    char     dir[512];
    uint32_t count;
    int32_t  selected;
    /* Compact panel UI state */
    float    stamp_yaw_deg;
    float    stamp_scale;
    float    stamp_sink;
    float    stamp_prop_sink;
    bool     conform_terrain;
    bool     snap_yaw_90;
    bool     confirm_delete;
    uint8_t  pad0;
    int32_t  cat_filter; /* 0 = All */
    char     search[48];
    char     new_name[48];
    char     new_cat[24];
    char     status[128];
    bool     status_is_err;
    uint8_t  pad1, pad2, pad3;
    EdPrefab items[ED_PREFAB_MAX_ITEMS];
} EdPrefabLib;

typedef struct EdPrefabPanelCtx {
    void             *user;
    /* Target world position for 1-click stamp */
    float             stamp_x;
    float             stamp_y;
    float             stamp_z;
    bool              use_stamp_y;
    uint8_t           pad0, pad1, pad2;
    EdPrefabTerrainFn terrain_fn;   /* nullable -> bow_terrain_height */
    void             *terrain_user;

    /* Optional direct destination arrays (used if on_stamp is NULL) */
    BowProp          *dst_props;
    uint32_t         *dst_prop_count;
    uint32_t          dst_prop_cap;
    BowPlatform      *dst_plats;
    uint32_t         *dst_plat_count;
    uint32_t          dst_plat_cap;

    /* Optional current selection for "From Selection" creation */
    const BowProp     *sel_props;
    uint32_t           sel_prop_count;
    const BowPlatform *sel_plats;
    uint32_t           sel_plat_count;

    /* Optional callback invoked on 1-click Stamp (e.g. to wrap in ed_tx_begin/commit) */
    bool (*on_stamp)(void *user,
                     const EdPrefab *pf,
                     const BowProp *props, uint32_t prop_count,
                     const BowPlatform *plats, uint32_t plat_count);
} EdPrefabPanelCtx;

_Static_assert(sizeof(EdPrefabProp) == 32, "EdPrefabProp size");
_Static_assert(sizeof(EdPrefabPlatform) == 64, "EdPrefabPlatform size");

/* Library lifecycle & directory scanning */
void     ed_prefabs_init(EdPrefabLib *lib, const char *prefabs_dir);
uint32_t ed_prefabs_scan(EdPrefabLib *lib);
int32_t  ed_prefabs_find(const EdPrefabLib *lib, const char *id_or_name);
const EdPrefab *ed_prefabs_get(const EdPrefabLib *lib, int32_t idx);

/* Atomic JSON load / save / delete */
bool ed_prefabs_load_file(const char *path, EdPrefab *out, char *err, size_t err_cap);
bool ed_prefabs_save_file(const char *path, const EdPrefab *pf, char *err, size_t err_cap);
bool ed_prefabs_add_and_save(EdPrefabLib *lib, const EdPrefab *pf, char *err, size_t err_cap);
bool ed_prefabs_delete_item(EdPrefabLib *lib, uint32_t idx, char *err, size_t err_cap);

/* Authoring & bounds */
void ed_prefabs_recompute_bounds(EdPrefab *pf);
bool ed_prefabs_create_from_selection(EdPrefab *out,
                                      const char *id,
                                      const char *name,
                                      const char *category,
                                      const BowProp *props, uint32_t prop_count,
                                      const BowPlatform *plats, uint32_t plat_count,
                                      EdPrefabTerrainFn terrain_fn, void *terrain_user,
                                      bool relative_to_terrain);

/* Transform & terrain-conforming stamp evaluation */
void ed_prefabs_default_opts(EdPrefabStampOpts *opts, float x, float z);
void ed_prefabs_eval_stamp(const EdPrefab *pf,
                           const EdPrefabStampOpts *opts,
                           BowProp *out_props, uint32_t max_props,
                           BowPlatform *out_plats, uint32_t max_plats,
                           EdPrefabStampResult *out_res);
bool ed_prefabs_stamp_append(const EdPrefab *pf,
                             const EdPrefabStampOpts *opts,
                             BowProp *io_props, uint32_t *io_prop_count, uint32_t prop_cap,
                             BowPlatform *io_plats, uint32_t *io_plat_count, uint32_t plat_cap,
                             EdPrefabStampResult *out_res);

/* Kind name helpers (JSON accepts both names and numeric IDs) */
const char *ed_prefabs_prop_kind_name(uint32_t kind);
bool        ed_prefabs_parse_prop_kind(const char *s, uint32_t *out_kind);
const char *ed_prefabs_plat_kind_name(uint32_t kind);
bool        ed_prefabs_parse_plat_kind(const char *s, uint32_t *out_kind);

/* Compact ed_ui widget block (call inside an active ed_ui panel). */
EdPrefabPanelAction ed_prefabs_draw_panel(EdPrefabLib *lib, const EdPrefabPanelCtx *ctx);

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* BOW_ED_PREFABS_H */
