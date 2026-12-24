#ifndef BOW_ED_ASSETS_H
#define BOW_ED_ASSETS_H

/*
 * bow Wave 9 — In-Engine Asset Browser (`ed_assets.h`)
 *
 * - Scans `<root>/assets/{creatures,creatures_extra,props,props_ruins,prefabs,
 *   levels,replays,trailer,materials}` (plus top-level `.bcr` files in `assets/`) and
 *   `<root>/shaders/`.
 * - Caches lightweight metadata keyed by (rel_path, size_bytes, mtime_sec):
 *   type, category, file size, mtime, and fast tri/vert/bone counts for
 *   `.cjson`, `.pjson`, and `.bcr` (without allocating NSJSONSerialization
 *   number trees).
 * - Renders a crisp `ed_ui` Asset Browser panel with category filter chips,
 *   search box, sort dropdown + direction toggle, virtualized list, inspector
 *   card, and 1-click actions (Spawn in World, Open in Playground, Open in
 *   Animate, Load Level, Import `.glb`… via NSOpenPanel -> `import_glb.py`,
 *   and Reveal in Finder via NSWorkspace).
 * - Pure C23 / ObjC-ARC ABI. Zero 3-lane vectors. Depends only on `ed_ui.h`.
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "ed_ui.h"

#ifdef __cplusplus
extern "C" {
#endif

#define ED_ASSETS_MAX_ITEMS     1024u
#define ED_ASSETS_PATH_CAP      512u
#define ED_ASSETS_REL_CAP       256u
#define ED_ASSETS_NAME_CAP      96u

typedef enum : uint8_t {
    ED_ASSET_CAT_ALL       = 0u,
    ED_ASSET_CAT_CREATURES = 1u, /* creatures, creatures_extra, top-level *.bcr */
    ED_ASSET_CAT_PROPS     = 2u, /* props, props_ruins */
    ED_ASSET_CAT_PREFABS   = 3u,
    ED_ASSET_CAT_LEVELS    = 4u,
    ED_ASSET_CAT_REPLAYS   = 5u,
    ED_ASSET_CAT_TRAILER   = 6u,
    ED_ASSET_CAT_MATERIALS = 7u,
    ED_ASSET_CAT_SHADERS   = 8u,
    ED_ASSET_CAT_COUNT     = 9u
} EdAssetCat;

typedef enum : uint8_t {
    ED_ASSET_TYPE_OTHER    = 0u,
    ED_ASSET_TYPE_CJSON    = 1u,
    ED_ASSET_TYPE_PJSON    = 2u,
    ED_ASSET_TYPE_BCR      = 3u,
    ED_ASSET_TYPE_GLB      = 4u,
    ED_ASSET_TYPE_BLEND    = 5u,
    ED_ASSET_TYPE_PREFAB   = 6u,
    ED_ASSET_TYPE_LEVEL    = 7u,
    ED_ASSET_TYPE_REPLAY   = 8u,
    ED_ASSET_TYPE_TRAILER  = 9u,
    ED_ASSET_TYPE_MATERIAL = 10u,
    ED_ASSET_TYPE_SHADER   = 11u,
    ED_ASSET_TYPE_JSON     = 12u,
    ED_ASSET_TYPE_COUNT    = 13u
} EdAssetType;

typedef enum : uint8_t {
    ED_ASSET_SORT_NAME  = 0u,
    ED_ASSET_SORT_TYPE  = 1u,
    ED_ASSET_SORT_SIZE  = 2u,
    ED_ASSET_SORT_MTIME = 3u,
    ED_ASSET_SORT_TRIS  = 4u,
    ED_ASSET_SORT_COUNT = 5u
} EdAssetSort;

typedef enum : uint8_t {
    ED_ASSET_ACT_NONE            = 0u,
    ED_ASSET_ACT_SELECTED        = 1u,
    ED_ASSET_ACT_RESCANNED       = 2u,
    ED_ASSET_ACT_SPAWN_WORLD     = 3u,
    ED_ASSET_ACT_OPEN_PLAYGROUND = 4u,
    ED_ASSET_ACT_OPEN_ANIMATE    = 5u,
    ED_ASSET_ACT_LOAD_LEVEL      = 6u,
    ED_ASSET_ACT_IMPORTED_GLB    = 7u,
    ED_ASSET_ACT_REVEALED        = 8u
} EdAssetAction;

typedef enum : uint8_t {
    ED_ASSET_IMPORT_PROP     = 0u,
    ED_ASSET_IMPORT_CREATURE = 1u
} EdAssetImportMode;

typedef struct EdAssetEntry {
    EdAssetCat  cat;
    EdAssetType type;
    bool        has_mesh_stats;
    int8_t      arch;          /* 0..7 for .cjson, else -1 */
    uint32_t    vert_count;    /* LOD0 for .cjson, total for .pjson/.bcr */
    uint32_t    tri_count;     /* LOD0 for .cjson, total for .pjson/.bcr */
    uint32_t    bone_count;    /* .cjson bone_count, .bcr sum of present arches */
    uint32_t    sub_count;     /* .bcr present arch count, else 0 */
    uint64_t    size_bytes;
    int64_t     mtime_sec;
    char        name[ED_ASSETS_NAME_CAP];   /* filename */
    char        ext[16];                    /* lowercase without dot */
    char        rel_path[ED_ASSETS_REL_CAP];
    char        abs_path[ED_ASSETS_PATH_CAP];
} EdAssetEntry;

typedef struct EdAssetImportOpts {
    EdAssetImportMode mode;
    uint8_t           arch;        /* 0..7 when mode == ED_ASSET_IMPORT_CREATURE */
    bool              auto_ground;
    uint8_t           pad0;
    float             scale;       /* <= 0 treated as 1.0 */
    float             rotate_y_deg;
} EdAssetImportOpts;

typedef struct EdAssetCallbacks {
    void *user;
    void (*on_spawn_world)(void *user, const EdAssetEntry *entry);
    void (*on_open_playground)(void *user, const EdAssetEntry *entry);
    void (*on_open_animate)(void *user, const EdAssetEntry *entry);
    void (*on_load_level)(void *user, const EdAssetEntry *entry);
    void (*on_imported)(void *user, const char *src_glb_path, const char *out_path,
                        EdAssetImportMode mode, uint8_t arch);
    void (*on_reveal)(void *user, const EdAssetEntry *entry);
} EdAssetCallbacks;

typedef struct EdAssetBrowser {
    char              root_dir[ED_ASSETS_PATH_CAP];    /* e.g. ".../bow" */
    char              python_bin[128];                 /* default "/usr/bin/env" -> "python3" */
    uint32_t          count;
    int32_t           selected;                        /* index into items[], or -1 */
    uint32_t          cat_counts[ED_ASSET_CAT_COUNT];
    uint32_t          cache_hits;
    uint32_t          cache_misses;

    /* Filter & sort UI state */
    EdAssetCat        cat_filter;
    EdAssetSort       sort_by;
    bool              sort_desc;
    bool              show_import_opts;
    bool              scanned_once;
    bool              status_is_err;
    uint8_t           pad0, pad1;
    char              search[64];
    char              status[160];

    /* Inline .glb importer options */
    EdAssetImportOpts import_opts;

    /* Cached filtered/sorted index list */
    uint32_t          visible[ED_ASSETS_MAX_ITEMS];
    uint32_t          visible_count;
    bool              filter_dirty;
    uint8_t           pad2, pad3, pad4;

    EdAssetEntry      items[ED_ASSETS_MAX_ITEMS];
} EdAssetBrowser;

/* Lifecycle & scanning */
void                ed_assets_init(EdAssetBrowser *ab, const char *bow_root_dir);
uint32_t            ed_assets_scan(EdAssetBrowser *ab);
int32_t             ed_assets_find_rel(const EdAssetBrowser *ab, const char *rel_path);
int32_t             ed_assets_find_abs(const EdAssetBrowser *ab, const char *abs_path);
const EdAssetEntry *ed_assets_get(const EdAssetBrowser *ab, int32_t idx);
const EdAssetEntry *ed_assets_selected(const EdAssetBrowser *ab);
void                ed_assets_rebuild_view(EdAssetBrowser *ab);

/* Labels & formatting helpers */
const char *ed_assets_cat_label(EdAssetCat cat);
const char *ed_assets_type_badge(EdAssetType type);
void        ed_assets_format_size(uint64_t bytes, char *out, size_t cap);

/* Quick metadata probe for a single .cjson / .pjson / .bcr file (returns true if parsed). */
bool ed_assets_probe_mesh_stats(const char *abs_path, EdAssetType type,
                                uint32_t *out_verts, uint32_t *out_tris,
                                uint32_t *out_bones, uint32_t *out_sub,
                                int8_t *out_arch);

/* OS & importer actions */
bool ed_assets_reveal_in_finder(const char *abs_path);
bool ed_assets_import_glb_file(EdAssetBrowser *ab,
                               const char *src_glb_path,
                               const char *dst_path_or_null,
                               const EdAssetImportOpts *opts,
                               char *out_written_path, size_t out_cap,
                               char *err_buf, size_t err_cap);
bool ed_assets_import_glb_dialog(EdAssetBrowser *ab,
                                 const EdAssetCallbacks *cb,
                                 char *out_written_path, size_t out_cap);

/* UI rendering:
 *   - ed_assets_draw_panel:  call inside an active ed_ui panel.
 *   - ed_assets_draw_docked: opens/closes its own "Assets" panel at `r`. */
EdAssetAction ed_assets_draw_panel(EdAssetBrowser *ab, const EdAssetCallbacks *cb);
EdAssetAction ed_assets_draw_docked(EdAssetBrowser *ab, EdRect r, const EdAssetCallbacks *cb);

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* BOW_ED_ASSETS_H */
