#ifndef BOW_ED_TERRAIN_H
#define BOW_ED_TERRAIN_H

/*
 * bow Wave 8 — Live 3D Terrain Sculpt, PBR Splat Paint & Scatter Brush
 *
 * Coordinate & Grid Contract (matches host_mac.m buildGeometry):
 *   - Height delta & VB: 221x221 (ED_TERR_DIM) vertex-aligned over [-220, +220] m,
 *     step = 2.0 m: x = -220 + ix * 2, z = -220 + iz * 2.
 *   - Never mutates bow_terrain_height(); layers h_total = h_base + delta.
 *   - Undo tiles: 14x14 tiles of 16x16 verts (196 tiles, 1 KiB f32/tile).
 *   - PBR Splat override: 256x256x2 RGBA8Unorm (ED_SPLAT_DIM x ED_SPLAT_LAYERS),
 *     texel-centered over [-220, +220] m, uv = (xz + 220) / 440:
 *       Slice 0: R=grass, G=dirt, B=rock, A=moss (normalized weights)
 *       Slice 1: R=sand,  G=snow, B=override_alpha (0=proc, 1=painted), A=grass_kill
 *   - Pure C23 & ObjC ARC compatible. Zero 3-lane vectors.
 *   - No dependency on game_abi.h or audio_abi.h.
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "ed_core.h"

#ifdef __OBJC__
#import <Metal/Metal.h>
#endif

#ifdef __cplusplus
extern "C" {
#endif

/* -------------------------------------------------------------------------- */
/* 1. Constants & Enums                                                       */
/* -------------------------------------------------------------------------- */

#define ED_TERR_HALF_M          220.0f
#define ED_TERR_SPAN_M          440.0f
#define ED_TERR_CELLS           (ED_TERR_DIM - 1u)                 /* 220 */
#define ED_TERR_STEP_M          (ED_TERR_SPAN_M / (float)ED_TERR_CELLS) /* 2.0 m */
#define ED_TERR_VERT_COUNT      (ED_TERR_DIM * ED_TERR_DIM)        /* 48,841 */
#define ED_TERR_TILE_COUNT      (ED_TERR_TILES_X * ED_TERR_TILES_Z)/* 196 */

#define ED_TERR_DELTA_MIN_M     (-30.0f)
#define ED_TERR_DELTA_MAX_M     (40.0f)
#define ED_TERR_HEIGHT_MIN_M    (-8.0f)
#define ED_TERR_HEIGHT_MAX_M    (80.0f)

/* Pond basin & Orrery Arch landmark coordinates (matches host_mac.m / vfx_abi.h) */
#define ED_TERR_POND_X0         (-32.0f)
#define ED_TERR_POND_X1         (10.0f)
#define ED_TERR_POND_Z0         (-28.0f)
#define ED_TERR_POND_Z1         (14.0f)
#define ED_TERR_ARCH_X          (0.0f)
#define ED_TERR_ARCH_Z          (-48.0f)
#define ED_TERR_ARCH_LOCK_IN_M  (4.5f)
#define ED_TERR_ARCH_LOCK_OUT_M (7.5f)
#define ED_TERR_SPAWN_GUARD_M   (6.0f)

/* Splat layout: 256x256x2 RGBA8Unorm = 524,288 B, 16x16 tiles of 16x16 texels */
#define ED_SPLAT_SWATCH_COUNT   6u
#define ED_SPLAT_SLICE_BYTES    (ED_SPLAT_DIM * ED_SPLAT_DIM * 4u)
#define ED_SPLAT_TOTAL_BYTES    (ED_SPLAT_SLICE_BYTES * ED_SPLAT_LAYERS)
#define ED_SPLAT_TILE           16u
#define ED_SPLAT_TILES_X        (ED_SPLAT_DIM / ED_SPLAT_TILE)     /* 16 */
#define ED_SPLAT_TILES_Z        (ED_SPLAT_DIM / ED_SPLAT_TILE)     /* 16 */
#define ED_SPLAT_TILE_COUNT     (ED_SPLAT_TILES_X * ED_SPLAT_TILES_Z) /* 256 */
#define ED_SPLAT_TILE_BYTES     (ED_SPLAT_TILE * ED_SPLAT_TILE * 4u * ED_SPLAT_LAYERS) /* 2048 B */

/* Binary persistence magics (little-endian 'BHMP' / 'BSPL') */
#define ED_HMAP_MAGIC           0x504D4842u
#define ED_SPLAT_MAGIC          0x4C505342u
#define ED_HMAP_VERSION         1u

/* Spatial hash for Poisson-disk scatter (64x64 over [-220, 220] m) */
#define ED_SCAT_HASH_DIM        64u
#define ED_SCAT_HASH_CELLS      (ED_SCAT_HASH_DIM * ED_SCAT_HASH_DIM)

/* Scatter undo magic tag embedded in ED_OP_BLOB payload */
#define ED_TERR_UNDO_TAG_SCAT   0x54414353u /* 'SCAT' */

typedef enum : uint8_t {
    ED_BRUSH_SCULPT  = 0u,
    ED_BRUSH_PAINT   = 1u,
    ED_BRUSH_SCATTER = 2u
} EdBrushTool;

typedef enum : uint8_t {
    ED_SCULPT_RAISE   = 0u,
    ED_SCULPT_LOWER   = 1u,
    ED_SCULPT_SMOOTH  = 2u,
    ED_SCULPT_FLATTEN = 3u,
    ED_SCULPT_NOISE   = 4u,
    ED_SCULPT_ERODE   = 5u,
    ED_SCULPT_COUNT   = 6u
} EdSculptMode;

typedef enum : uint8_t {
    ED_SWATCH_GRASS = 0u, /* PBR_MAT_MEADOW_GRASS */
    ED_SWATCH_DIRT  = 1u, /* PBR_MAT_DIRT_PATH    */
    ED_SWATCH_ROCK  = 2u, /* PBR_MAT_CLIFF_ROCK   */
    ED_SWATCH_MOSS  = 3u, /* PBR_MAT_MOSS         */
    ED_SWATCH_SAND  = 4u, /* PBR_MAT_POND_SAND    */
    ED_SWATCH_SNOW  = 5u  /* PBR_MAT_SNOW         */
} EdSplatSwatch;

typedef enum : uint8_t {
    ED_SCAT_PINE       = 0u, /* -> doc->props (PROP_PINE)   */
    ED_SCAT_BIRCH      = 1u, /* -> doc->props (PROP_AUTUMN) */
    ED_SCAT_BOULDER    = 2u, /* -> doc->props (PROP_BOULDER)*/
    ED_SCAT_STONE      = 3u, /* -> doc->props (PROP_STONE)  */
    ED_SCAT_TARGET     = 4u, /* -> doc->props (PROP_TARGET) */
    ED_SCAT_LANTERN    = 5u, /* -> doc->scatter (preset 5)  */
    ED_SCAT_WILDFLOWER = 6u, /* -> doc->scatter (preset 6)  */
    ED_SCAT_COUNT      = 7u
} EdScatterKind;

/* Stroke-end & live GPU/sim sync dirty flags (3-frame staggered) */
enum : uint32_t {
    ED_TERR_SYNC_NONE        = 0u,
    ED_TERR_SYNC_HEIGHT_TEX  = 1u << 0, /* F+0: VFX heightTex (512^2 R32F) */
    ED_TERR_SYNC_TERRAIN_SDF = 1u << 1, /* F+1: Horde terrainSdfTex (512^2 RGBA16F) */
    ED_TERR_SYNC_FLOW_FIELD  = 1u << 2, /* F+2: FlowField (256^2 RG8Snorm) */
    ED_TERR_SYNC_SPLAT_TEX   = 1u << 3, /* Live / stroke-end: _splatTex (256^2x2) */
    ED_TERR_SYNC_WATER_BED   = 1u << 4, /* F+0: pond _waterVB.bed_y */
    ED_TERR_SYNC_GRASS       = 1u << 5, /* F+0: _grassBuf re-seat / kill */
    ED_TERR_SYNC_PROPS_BVH   = 1u << 6, /* F+0: props/BVH/obstacles changed */
    ED_TERR_SYNC_SCATTER     = 1u << 7, /* Live / stroke-end: doc->scatter[] */
    ED_TERR_SYNC_ALL         = 0xFFu
};

/* -------------------------------------------------------------------------- */
/* 2. Fixed-Layout Structs (Zero 3-Lane Vectors)                              */
/* -------------------------------------------------------------------------- */

/* Exact byte-for-byte match with host_mac.m's TerrainVert (32 B). */
typedef struct EdTerrainVert {
    float px, py, pz;
    float nx, ny, nz;
    float path;
    float pad;
} EdTerrainVert;

/* Inclusive 2D integer grid rectangle; empty when x0 > x1 or z0 > z1. */
typedef struct EdTerrRect {
    uint16_t x0, z0, x1, z1;
} EdTerrRect;

/* 32 B binary header for valley.hmap ('BHMP') and valley.splat ('BSPL'). */
typedef struct EdHmapHeader {
    uint32_t magic;
    uint32_t version;
    uint32_t dim;
    uint32_t slices;
    uint32_t base_seed;
    uint32_t crc32;
    float    half_m;
    float    reserved;
} EdHmapHeader;

typedef struct EdSplatSwatchInfo {
    const char *name;
    const char *short_name;
    uint32_t    color_argb; /* sRGB 0xAARRGGBB preview swatch */
    uint32_t    pbr_mat_id; /* 0..5 matching pbr_textures.h */
} EdSplatSwatchInfo;

typedef struct EdScatterPreset {
    EdScatterKind kind;
    bool          uses_prop_pool; /* true -> doc->props, false -> doc->scatter */
    uint8_t       prop_kind;      /* PROP_* when uses_prop_pool */
    uint8_t       pad0;
    float         scale_min;
    float         scale_max;
    float         min_spacing;    /* meters */
    float         sink_m;         /* meters below terrain surface */
    float         slope_min_deg;
    float         slope_max_deg;
    float         y_min;
    float         y_max;
    float         density;        /* candidate darts per (R=6m) stamp */
    float         align_normal;   /* 0 = upright, 1 = full surface normal */
    float         base_radius;    /* collision/spacing radius at scale 1 */
} EdScatterPreset;

typedef struct EdBrushParams {
    EdBrushTool   tool;
    EdSculptMode  sculpt_mode;
    EdSplatSwatch swatch;
    EdScatterKind scatter_kind;
    float         radius_m;       /* [0.8..45.0], sculpt clamped >= 2.0 m */
    float         strength;       /* [0.0..1.0] */
    float         falloff;        /* [0.05..1.0], inner_frac = 1 - falloff */
    float         target_y;       /* Flatten target elevation (m) */
    float         noise_freq;     /* [0.04..0.24] m^-1 (below 0.25 Nyquist) */
    float         talus_deg;      /* [15..60] deg for Erode (default 36) */
    float         contour_step_m; /* [0.5..10.0] m (default 2.0) */
    bool          show_contours;
    bool          lock_landmarks; /* protects Orrery Arch, platforms, spawn */
    bool          erase_mode;     /* Paint: clear override; Scatter: erase */
    bool          erase_all_kinds;/* Scatter erase ignores active preset */
    bool          grass_kill;     /* Paint: sets slice1.A when painting */
    bool          lock_target_y;  /* Flatten: keep manual target_y on drag */
    bool          reseat_props;   /* Sculpt: re-seat grounded props on stroke end */
    uint8_t       pad0;
    EdScatterPreset presets[ED_SCAT_COUNT];
} EdBrushParams;

/* Compact tile-snapshot undo record header (used by ED_OP_TERR_TILE / ED_OP_SPLAT) */
typedef struct EdTerrTileBlobHdr {
    uint32_t magic;      /* ED_HMAP_MAGIC or ED_SPLAT_MAGIC */
    uint32_t tile_count;
    uint32_t pad0;
    uint32_t pad1;
} EdTerrTileBlobHdr;

typedef struct EdTerrTileRec {
    uint16_t tx, tz;
    uint32_t pad0;
    float    delta[ED_TERR_TILE_VERTS]; /* 1024 B */
} EdTerrTileRec;

typedef struct EdSplatTileRec {
    uint16_t tx, tz;
    uint32_t pad0;
    uint8_t  rgba[ED_SPLAT_TILE_BYTES]; /* 2048 B: slice0 (1024) + slice1 (1024) */
} EdSplatTileRec;

/* Opaque-friendly full terrain editor state (heap-allocated buffers inside). */
typedef struct EdTerrain {
    bool           initialized;
    bool           stroke_active;
    bool           stroke_inverted;
    bool           stroke_smooth_override;
    EdBrushTool    stroke_tool;
    EdSculptMode   stroke_sculpt_mode;
    uint8_t        stagger_phase;     /* 0=idle, 1=F+0, 2=F+1, 3=F+2 */
    uint8_t        pad0;

    float         *base_h;            /* [ED_TERR_VERT_COUNT] from bow_terrain_height */
    float         *delta;             /* [ED_TERR_VERT_COUNT] editable height delta */
    float         *total_h;           /* [ED_TERR_VERT_COUNT] base_h + delta */
    float         *scratch_h;         /* [ED_TERR_VERT_COUNT] for Smooth/Erode */
    EdTerrainVert *verts;             /* [ED_TERR_VERT_COUNT] CPU mirror of _terrVB */
    uint8_t       *splat;             /* [ED_SPLAT_TOTAL_BYTES] 256x256x2 RGBA8 */

    /* 3-frame-safe live VB & splat dirty rectangles */
    EdTerrRect     vb_slot_dirty[ED_RING_COUNT];
    EdTerrRect     splat_slot_dirty[ED_RING_COUNT];
    EdTerrRect     stroke_terr_dirty;
    EdTerrRect     stroke_splat_dirty;
    EdTerrRect     pending_sync_rect;
    uint32_t       pending_sync_flags; /* ED_TERR_SYNC_* */
    uint32_t       stagger_flags;      /* remaining staggered ED_TERR_SYNC_* */
    uint32_t       terr_rev;
    uint32_t       splat_rev;
    uint32_t       rng_state;

    /* Arc-length stamp accumulator */
    float          last_stamp_xz[2];
    float          accum_dist_m;
    float          hold_accum_s;
    bool           has_last_stamp;
    bool           stroke_changed_props;
    bool           stroke_changed_scatter;
    uint8_t        pad1;

    /* Lazy 1-stroke undo snapshots (allocated lazily per touched tile) */
    uint8_t        terr_tile_touched[ED_TERR_TILE_COUNT];
    float         *terr_tile_before[ED_TERR_TILE_COUNT];
    uint8_t        splat_tile_touched[ED_SPLAT_TILE_COUNT];
    uint8_t       *splat_tile_before[ED_SPLAT_TILE_COUNT];

    /* Scatter 1-stroke snapshot (full compact copy of props/scatter before stroke) */
    BowProp          *scat_before_props;
    uint64_t         *scat_before_prop_uids;
    uint64_t         *scat_before_prop_groups;
    uint32_t          scat_before_prop_count;
    uint32_t          scat_before_scat_count;
    EdScatterInstGpu *scat_before_scat;

    /* Reusable 64x64 spatial hash for Poisson-disk scatter */
    int32_t       *hash_head;         /* [ED_SCAT_HASH_CELLS] */
    int32_t       *hash_next;         /* [ED_MAX_PROPS + ED_MAX_SCATTER] */
    float         *hash_xzr;          /* [(ED_MAX_PROPS + ED_MAX_SCATTER) * 4] (x,z,r,kind) */
    uint32_t       hash_count;
    uint32_t       pad2;

    EdBrushParams  params;
} EdTerrain;

ED_SA(sizeof(EdTerrainVert)     == 32,   "EdTerrainVert");
ED_SA(sizeof(EdTerrRect)        == 8,    "EdTerrRect");
ED_SA(sizeof(EdHmapHeader)      == 32,   "EdHmapHeader");
ED_SA(sizeof(EdTerrTileBlobHdr) == 16,   "EdTerrTileBlobHdr");
ED_SA(sizeof(EdTerrTileRec)     == 1032, "EdTerrTileRec");
ED_SA(sizeof(EdSplatTileRec)    == 2056, "EdSplatTileRec");

/* -------------------------------------------------------------------------- */
/* 3. Lifecycle, Metadata & Document Binding                                  */
/* -------------------------------------------------------------------------- */

ED_INLINE EdTerrRect ed_terr_rect_empty(void) {
    return (EdTerrRect){ 0xFFFFu, 0xFFFFu, 0u, 0u };
}

ED_INLINE bool ed_terr_rect_is_empty(EdTerrRect r) {
    return r.x0 > r.x1 || r.z0 > r.z1;
}

ED_INLINE EdTerrRect ed_terr_rect_union(EdTerrRect a, EdTerrRect b) {
    if (ed_terr_rect_is_empty(a)) return b;
    if (ed_terr_rect_is_empty(b)) return a;
    return (EdTerrRect){
        a.x0 < b.x0 ? a.x0 : b.x0,
        a.z0 < b.z0 ? a.z0 : b.z0,
        a.x1 > b.x1 ? a.x1 : b.x1,
        a.z1 > b.z1 ? a.z1 : b.z1
    };
}

void ed_terrain_default_params(EdBrushParams *out);
const EdSplatSwatchInfo *ed_terrain_swatch_info(EdSplatSwatch sw);
const char *ed_terrain_sculpt_name(EdSculptMode m);
const char *ed_terrain_scatter_name(EdScatterKind k);

/* Initializes buffers & bakes base_h / path from bow_terrain_height & bow_path_factor. */
bool ed_terrain_init(EdTerrain *t, uint32_t seed);
void ed_terrain_shutdown(EdTerrain *t);

/* Rebuilds base_h, total_h, and all 221x221 vertices + normals. */
void ed_terrain_rebuild_all(EdTerrain *t);

/* Ensures doc->terrain_delta and doc->splat_rgba are allocated and synced. */
void ed_terrain_pull_from_doc(EdTerrain *t, const EdDocument *doc);
void ed_terrain_push_to_doc(const EdTerrain *t, EdDocument *doc);

bool ed_terrain_has_delta(const EdTerrain *t);
bool ed_terrain_has_splat(const EdTerrain *t);
void ed_terrain_reset_delta(EdTerrain *t, EdDocument *doc, bool push_undo);
void ed_terrain_clear_splat(EdTerrain *t, EdDocument *doc, bool push_undo);

/* -------------------------------------------------------------------------- */
/* 4. Sampling, CPU Raycast & Live VB / Normal Recompute                      */
/* -------------------------------------------------------------------------- */

float ed_terrain_sample_height(const EdTerrain *t, float x, float z);
float ed_terrain_sample_delta(const EdTerrain *t, float x, float z);
/* Writes unit normal into out_n[4] = {nx, ny, nz, 0}. */
void  ed_terrain_sample_normal(const EdTerrain *t, float x, float z, float out_n[4]);
float ed_terrain_sample_slope_deg(const EdTerrain *t, float x, float z);
EdSplatSwatch ed_terrain_sample_splat_dominant(const EdTerrain *t, float x, float z,
                                               float *out_override_alpha);

/* Zero-stall CPU heightfield raycast (slab clip + adaptive march + 8-step bisect).
 * Writes hit world pos to out_hit[4] = {x, y, z, 1} and optional distance to out_t. */
bool ed_terrain_raycast(const EdTerrain *t, const EdRay *ray, float max_dist,
                        float out_hit[4], float *out_t);

/* Recomputes total_h, verts[].py and central-diff normals on rect (+1 halo),
 * and unions the expanded rect into vb_slot_dirty[0..2]. */
void ed_terrain_recompute_vb_rect(EdTerrain *t, EdTerrRect rect);

/* Copies only vb_slot_dirty[slot] rows into dst_verts (cap >= ED_TERR_VERT_COUNT)
 * and clears vb_slot_dirty[slot]. Returns true if any vertex was updated. */
bool ed_terrain_sync_vb_slot(EdTerrain *t, uint32_t slot,
                             EdTerrainVert *dst_verts, uint32_t dst_cap,
                             EdTerrRect *out_copied);

/* Bakes texel-centered heightfield (e.g. 512x512 for VFX heightTex) over [-220, 220] m. */
void ed_terrain_bake_height_f32(const EdTerrain *t, float *out_h, uint32_t dim);

/* -------------------------------------------------------------------------- */
/* 5. Brush Stroke API (Sculpt / Paint / Scatter) & Undo                      */
/* -------------------------------------------------------------------------- */

void ed_terrain_stroke_begin(EdTerrain *t, EdDocument *doc, const float hit_ws[4],
                             bool invert, bool shift_mod);
void ed_terrain_stroke_update(EdTerrain *t, EdDocument *doc, EdHostBridge *host,
                              const float hit_ws[4], float dt,
                              bool invert, bool shift_mod);
/* Commits 1-stroke undo entry (if modified), sets stroke-end dirty flags, and
 * notifies host (mark_terrain_dirty / upload_splat / upload_props / upload_scatter). */
bool ed_terrain_stroke_end(EdTerrain *t, EdDocument *doc, EdHostBridge *host);
/* Restores pre-stroke tiles/instances and discards undo record (Esc). */
void ed_terrain_stroke_cancel(EdTerrain *t, EdDocument *doc, EdHostBridge *host);

/* Applies a single immediate stamp (used internally by stroke_update & tests). */
void ed_terrain_stamp_sculpt(EdTerrain *t, const EdDocument *doc,
                             float cx, float cz, float k_step,
                             EdSculptMode mode, bool invert);
void ed_terrain_stamp_paint(EdTerrain *t, float cx, float cz, float k_step,
                            EdSplatSwatch swatch, bool clear_override);
uint32_t ed_terrain_stamp_scatter(EdTerrain *t, EdDocument *doc,
                                  float cx, float cz, bool erase);

/* Re-seats grounded props inside world-space [x0..x1, z0..z1] (skips PROP_ARCH if locked). */
uint32_t ed_terrain_reseat_props(const EdTerrain *t, EdDocument *doc,
                                 float wx0, float wz0, float wx1, float wz1,
                                 bool skip_arch);

/* Applies undo/redo payloads produced by ed_terrain_stroke_end / reset / clear. */
bool ed_terrain_apply_undo(EdTerrain *t, EdDocument *doc, EdHostBridge *host,
                           const EdUndoEntry *e, const void *payload, uint32_t len);

/* -------------------------------------------------------------------------- */
/* 6. Stroke-End Dirty Flags & 3-Frame Staggered Sync                         */
/* -------------------------------------------------------------------------- */

uint32_t ed_terrain_pending_sync_flags(const EdTerrain *t, EdTerrRect *out_rect);
void     ed_terrain_clear_sync_flags(EdTerrain *t, uint32_t mask);
/* Advances the 3-frame staggered scheduler (F+0 height/water/grass/bvh,
 * F+1 terrain_sdf, F+2 flow_field) and returns the flags due THIS frame. */
uint32_t ed_terrain_pop_staggered_sync(EdTerrain *t, EdTerrRect *out_rect);
/* Converts a vertex rect to inclusive 14x14 tile indices [tx0..tx1, tz0..tz1]. */
void     ed_terrain_rect_to_tiles(EdTerrRect r, uint32_t *tx0, uint32_t *tz0,
                                  uint32_t *tx1, uint32_t *tz1);
/* Pushes dirty tiles to host->mark_terrain_dirty and (on stroke_ended) bow_ed_terrain_patch. */
void     ed_terrain_notify_host(EdTerrain *t, EdHostBridge *host,
                                EdTerrRect dirty_rect, bool stroke_ended);

/* Returns the live EdTerrain owned by ed_ws_world.m (NULL before init). */
EdTerrain *ed_ws_world_get_terrain(void);

/* Fills EdTerrainBrushGpu for shaders/ed_terrain_brush.metal. */
void ed_terrain_fill_brush_gpu(const EdTerrain *t, bool visible,
                               const float hit_ws[4], bool invert,
                               EdTerrainBrushGpu *out);

/* -------------------------------------------------------------------------- */
/* 7. Binary Persistence (valley.hmap / valley.splat)                         */
/* -------------------------------------------------------------------------- */

bool ed_terrain_save_hmap(const EdTerrain *t, const char *path, uint32_t base_seed,
                          bool full_fsync, const char *backup_dir,
                          char *err, size_t err_cap);
bool ed_terrain_load_hmap(EdTerrain *t, const char *path, uint32_t expected_seed,
                          bool allow_seed_mismatch, char *err, size_t err_cap);
bool ed_terrain_save_splat(const EdTerrain *t, const char *path, uint32_t base_seed,
                           bool full_fsync, const char *backup_dir,
                           char *err, size_t err_cap);
bool ed_terrain_load_splat(EdTerrain *t, const char *path, uint32_t expected_seed,
                           bool allow_seed_mismatch, char *err, size_t err_cap);

/* -------------------------------------------------------------------------- */
/* 8. Metal 3.2 Helpers (ObjC ARC only)                                       */
/* -------------------------------------------------------------------------- */

#ifdef __OBJC__
/* Copies vb_slot_dirty[slot] into a Shared MTLBuffer of EdTerrainVert[221*221]. */
bool ed_terrain_sync_mtl_vb(EdTerrain *t, uint32_t slot, id<MTLBuffer> shared_vb);

/* Creates a Private 256x256x2 RGBA8Unorm texture2d_array + 3-slot Shared staging. */
bool ed_terrain_splat_init_metal(id<MTLDevice> dev);
id<MTLTexture> ed_terrain_splat_texture(void);
/* Encodes copyFromBuffer blit for splat_slot_dirty[slot] into the Private splat tex. */
bool ed_terrain_splat_encode_upload(EdTerrain *t, id<MTLBlitCommandEncoder> blit,
                                    uint32_t slot);
void ed_terrain_splat_shutdown_metal(void);

/* Conformal screen-space 3D brush ring + inner falloff + contour PSO (P8, zero z-fight). */
bool ed_terrain_brush_init_metal(id<MTLDevice> dev, id<MTLLibrary> lib,
                                 MTLPixelFormat color_fmt, MTLPixelFormat depth_fmt);
void ed_terrain_brush_encode(id<MTLRenderCommandEncoder> enc,
                             const EdGizmoFrame *gframe,
                             const EdTerrainBrushGpu *brush,
                             id<MTLTexture> depth_tex);
void ed_terrain_brush_shutdown_metal(void);
#endif

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* BOW_ED_TERRAIN_H */