#ifndef BOW_ED_SHADER_GRAPH_H
#define BOW_ED_SHADER_GRAPH_H

/*
 * bow v11 — Visual Node-Based MSL 3.2 Material / Shader-Graph Editor (`ed_shader_graph.h`)
 *
 * - 20 functional node types + 1 singleton `PBR Surface` output node (up to 48 nodes,
 *   96 typed links across float / float2 / float3 / float4):
 *     * Inputs (8):     UV, WorldPos, Normal, ViewDir, Time, Float, Color (RGB), VertexColor
 *     * Math (9):       Add, Multiply, Mix/Lerp, Remap, Clamp/Saturate, Sine, Power,
 *                       Smoothstep, OneMinus (polymorphic with live type-coercion)
 *     * Procedural (3): FBM Noise, Voronoi/Cracks, Fresnel
 *     * Output (1):     PBR Surface (BaseColor, Metallic, Roughness, NormalStr, Emissive, AO)
 * - Cycle-safe Kahn topological sort, dead-node pruning, and live type-coercion.
 * - 4 built-in SUNSTRING presets (warm obsidian / golden-hour, zero neon-blue):
 *     * Molten Obsidian, Gilded Alabaster, Eclipse Corona, Mossy Limestone.
 * - Compiles directly to clean, standalone, warning-free MSL 3.2:
 *     * `inline EdSgSurface eval_user_surface_pbr(...)`
 *     * `inline float4 eval_user_surface(...)`
 *   with optional `xcrun metal -std=metal3.2 -Wall -Wextra -Werror -fsyntax-only` check,
 *   clipboard copy, atomic `.metal` export, and atomic `.sgraph.json` Save/Load.
 * - Live 64x64 CPU-evaluated PBR shader-ball preview (`ed_shader_graph_preview_swatch`),
 *   optional Metal texture upload to `ed_ui` image slot (default 7), and optional
 *   live `EdMatOverride` bridge.
 * - Pure C23 / ObjC-ARC header. Zero 3-lane vectors in C structs.
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "ed_ui.h"
#include "ed_mat_studio.h"

#ifdef __cplusplus
extern "C" {
#endif

/* -------------------------------------------------------------------------- */
/* 1. Constants & Capacities                                                  */
/* -------------------------------------------------------------------------- */

#define ED_SG_SCHEMA              1u
#define ED_SG_MAX_NODES           48u
#define ED_SG_MAX_LINKS           96u
#define ED_SG_MAX_INPUTS          6u
#define ED_SG_MAX_OUTPUTS         3u
#define ED_SG_ID_NONE             0xFFFFFFFFu

#define ED_SG_SWATCH_DIM          64u
#define ED_SG_SWATCH_PIXELS       (ED_SG_SWATCH_DIM * ED_SG_SWATCH_DIM)
#define ED_SG_DEFAULT_IMAGE_SLOT  7u    /* distinct from tmap (5) & mat_studio (6) */

#define ED_SG_ZOOM_MIN            0.35f
#define ED_SG_ZOOM_MAX            2.25f

#define ED_SG_MSL_CAP             32768u
#define ED_SG_DIAG_CAP            2048u
#define ED_SG_PATH_CAP            512u
#define ED_SG_NAME_CAP            48u

#define ED_SG_DEFAULT_GRAPH_PATH  "assets/materials/user_surface.sgraph.json"
#define ED_SG_DEFAULT_METAL_PATH  "shaders/user_surface.metal"

/* -------------------------------------------------------------------------- */
/* 2. Enums                                                                   */
/* -------------------------------------------------------------------------- */

typedef enum : uint8_t {
    ED_SG_TYPE_FLOAT  = 0u,
    ED_SG_TYPE_FLOAT2 = 1u,
    ED_SG_TYPE_FLOAT3 = 2u,
    ED_SG_TYPE_FLOAT4 = 3u,
    ED_SG_TYPE_COUNT  = 4u
} EdSgType;

typedef enum : uint8_t {
    ED_SG_CAT_INPUT      = 0u,
    ED_SG_CAT_MATH       = 1u,
    ED_SG_CAT_PROCEDURAL = 2u,
    ED_SG_CAT_OUTPUT     = 3u,
    ED_SG_CAT_COUNT      = 4u
} EdSgCategory;

typedef enum : uint8_t {
    /* Inputs (8) */
    ED_SG_NODE_UV           = 0u,
    ED_SG_NODE_WORLD_POS    = 1u,
    ED_SG_NODE_NORMAL       = 2u,
    ED_SG_NODE_VIEW_DIR     = 3u,
    ED_SG_NODE_TIME         = 4u,
    ED_SG_NODE_FLOAT        = 5u,
    ED_SG_NODE_COLOR        = 6u,
    ED_SG_NODE_VERTEX_COLOR = 7u,

    /* Math (9) */
    ED_SG_NODE_ADD          = 8u,
    ED_SG_NODE_MULTIPLY     = 9u,
    ED_SG_NODE_MIX          = 10u,
    ED_SG_NODE_REMAP        = 11u,
    ED_SG_NODE_CLAMP        = 12u,
    ED_SG_NODE_SINE         = 13u,
    ED_SG_NODE_POWER        = 14u,
    ED_SG_NODE_SMOOTHSTEP   = 15u,
    ED_SG_NODE_ONE_MINUS    = 16u,

    /* Procedural (3) */
    ED_SG_NODE_FBM_NOISE    = 17u,
    ED_SG_NODE_VORONOI      = 18u,
    ED_SG_NODE_FRESNEL      = 19u,

    /* Output (1 singleton) */
    ED_SG_NODE_PBR_OUTPUT   = 20u,

    ED_SG_NODE_COUNT        = 21u
} EdSgNodeType;

typedef enum : uint8_t {
    ED_SG_PRESET_MOLTEN_OBSIDIAN  = 0u,
    ED_SG_PRESET_GILDED_ALABASTER = 1u,
    ED_SG_PRESET_ECLIPSE_CORONA   = 2u,
    ED_SG_PRESET_MOSSY_LIMESTONE  = 3u,
    ED_SG_PRESET_COUNT            = 4u
} EdSgPreset;

typedef enum : uint8_t {
    ED_SG_DRAG_NONE   = 0u,
    ED_SG_DRAG_PAN    = 1u,
    ED_SG_DRAG_NODE   = 2u,
    ED_SG_DRAG_WIRE   = 3u,
    ED_SG_DRAG_SLIDER = 4u,
    ED_SG_DRAG_COLOR  = 5u
} EdSgDragMode;

/* Bitmask returned by ed_shader_graph_draw / ed_shader_graph_draw_modal */
enum : uint32_t {
    ED_SG_ACT_NONE             = 0u,
    ED_SG_ACT_GRAPH_CHANGED    = 1u << 0,
    ED_SG_ACT_COMPILED         = 1u << 1,
    ED_SG_ACT_COMPILE_FAILED   = 1u << 2,
    ED_SG_ACT_COPIED_MSL       = 1u << 3,
    ED_SG_ACT_SAVED_METAL      = 1u << 4,
    ED_SG_ACT_SAVED_JSON       = 1u << 5,
    ED_SG_ACT_LOADED_JSON      = 1u << 6,
    ED_SG_ACT_PRESET_LOADED    = 1u << 7,
    ED_SG_ACT_OVERRIDE_UPDATED = 1u << 8
};

/* -------------------------------------------------------------------------- */
/* 3. Metadata, Graph Data & Evaluation Structs (ZERO 3-lane vectors)         */
/* -------------------------------------------------------------------------- */

typedef struct EdSgPinDesc {
    const char *name;
    EdSgType    type;
    bool        is_color;      /* show inline RGB swatch when unconnected */
    bool        uses_semantic; /* unconnected uses UV/Normal/ViewDir semantic */
    uint8_t     pad0;
    float       def[4];        /* default value (4-lane, never float[3]) */
    float       min_val;       /* inline slider lower bound */
    float       max_val;       /* inline slider upper bound */
} EdSgPinDesc;

typedef struct EdSgNodeInfo {
    EdSgNodeType type;
    EdSgCategory category;
    uint8_t      in_count;
    uint8_t      out_count;
    const char  *slug;         /* stable JSON identifier */
    const char  *title;        /* display header title */
    uint32_t     header_col;   /* sRGB 0xAARRGGBB */
    float        width;        /* default data-space width (pt @ 1x) */
    EdSgPinDesc  inputs[ED_SG_MAX_INPUTS];
    EdSgPinDesc  outputs[ED_SG_MAX_OUTPUTS];
} EdSgNodeInfo;

typedef struct EdSgNode {
    uint32_t     id;
    EdSgNodeType type;
    uint8_t      pad0, pad1, pad2;
    EdVec2       pos;          /* data-space top-left */
    float        in_val[ED_SG_MAX_INPUTS][4]; /* inline constants (4-lane) */
} EdSgNode;

typedef struct EdSgLink {
    uint32_t id;
    uint32_t from_node;
    uint32_t to_node;
    uint8_t  from_pin;
    uint8_t  to_pin;
    uint8_t  pad0, pad1;
} EdSgLink;

typedef struct EdSgEvalInput {
    float uv[2];
    float time_s;
    float pad0;
    float world_pos[4];        /* xyz used, w = 1 */
    float normal[4];           /* xyz used, w = 0 */
    float view_dir[4];         /* xyz used, w = 0 */
    float vertex_color[4];     /* rgba */
} EdSgEvalInput;

typedef struct EdSgSurfaceOut {
    float base_color[4];       /* rgb linear, a = 1 */
    float emissive[4];         /* rgb linear HDR, a = 0 */
    float metallic;
    float roughness;
    float normal_str;
    float ao;
} EdSgSurfaceOut;

typedef void (*EdSgCompiledFn)(void *user, const char *msl_src, size_t len, bool ok);
typedef void (*EdSgOverrideFn)(void *user, const EdMatOverride *ov);

typedef struct EdShaderGraph {
    /* Graph identity & topology */
    char         name[ED_SG_NAME_CAP];
    EdSgNode     nodes[ED_SG_MAX_NODES];
    uint32_t     node_count;
    EdSgLink     links[ED_SG_MAX_LINKS];
    uint32_t     link_count;
    uint32_t     next_node_id;
    uint32_t     next_link_id;
    uint32_t     output_node_id;
    uint32_t     graph_gen;
    int32_t      active_preset; /* EdSgPreset or -1 for custom */

    /* View transform (pt = rect.xy + (data - pan) * zoom) */
    EdCanvas     canvas;
    bool         needs_fit;
    bool         dirty;
    bool         swatch_dirty;
    bool         animate_preview;
    bool         check_with_xcrun;
    bool         show_msl_drawer;
    bool         drive_override;
    bool         add_menu_open;
    bool         preset_menu_open;
    bool         color_pop_open;
    bool         compile_ok;
    bool         syntax_checked;

    /* Interaction state */
    EdSgDragMode drag_mode;
    bool         wire_from_output;
    uint8_t      wire_pin;
    uint8_t      edit_pin;
    uint8_t      edit_channel;  /* 0..2 for RGB popover */
    uint8_t      pad_ui[3];
    uint32_t     selected_id;
    uint32_t     hovered_node_id;
    uint32_t     hovered_link_id;
    uint32_t     drag_node_id;
    uint32_t     wire_node_id;
    uint32_t     edit_node_id;
    EdVec2       press_pt;
    EdVec2       drag_origin;
    EdVec2       add_menu_pt;
    EdVec2       add_spawn_data;
    EdVec2       color_pop_pt;
    float        drag_start_val;
    float        msl_scroll_y;
    float        time_s;
    float        swatch_accum_s;

    /* Compilation output & diagnostics */
    uint32_t     compile_gen;
    uint32_t     msl_len;
    char         msl_buf[ED_SG_MSL_CAP];
    char         diag_buf[ED_SG_DIAG_CAP];

    /* Persistence paths */
    char         graph_path[ED_SG_PATH_CAP];
    char         metal_path[ED_SG_PATH_CAP];

    /* Live 64x64 CPU-evaluated RGBA8 (sRGB, R in LSB) preview swatch */
    uint32_t     image_slot;
    uint32_t     swatch_gen;
    uint32_t     swatch_rgba8[ED_SG_SWATCH_PIXELS];

    /* Optional callbacks & opaque ObjC-ARC GPU holder */
    EdSgCompiledFn on_compiled;
    EdSgOverrideFn on_override;
    void          *user;
    void          *gpu_opaque;
} EdShaderGraph;

/* -------------------------------------------------------------------------- */
/* 4. Metadata & Lifecycle                                                    */
/* -------------------------------------------------------------------------- */

const EdSgNodeInfo *ed_shader_graph_node_info(EdSgNodeType type);
const char         *ed_shader_graph_type_name(EdSgType type);
uint32_t            ed_shader_graph_type_color(EdSgType type); /* sRGB 0xAARRGGBB */
const char         *ed_shader_graph_preset_name(EdSgPreset preset);
const char         *ed_shader_graph_category_name(EdSgCategory cat);

/* Initializes graph with Molten Obsidian preset, emits initial MSL, and renders swatch. */
void ed_shader_graph_init(EdShaderGraph *g);
/* Resets graph to only the singleton PBR Surface output node. */
void ed_shader_graph_clear(EdShaderGraph *g);
/* Loads one of the 4 built-in SUNSTRING presets, emits MSL, and refreshes swatch. */
void ed_shader_graph_load_preset(EdShaderGraph *g, EdSgPreset preset);
/* Fits pan/zoom to frame all nodes inside `viewport_pt` with `pad_pt` margin. */
void ed_shader_graph_fit_all(EdShaderGraph *g, EdRect viewport_pt, float pad_pt);

/* -------------------------------------------------------------------------- */
/* 5. Graph Editing, Cycle-Safe Topo Sort & Type Resolution                   */
/* -------------------------------------------------------------------------- */

uint32_t        ed_shader_graph_add_node(EdShaderGraph *g, EdSgNodeType type, EdVec2 pos);
bool            ed_shader_graph_remove_node(EdShaderGraph *g, uint32_t node_id);
EdSgNode       *ed_shader_graph_find_node(EdShaderGraph *g, uint32_t node_id);
const EdSgNode *ed_shader_graph_find_node_const(const EdShaderGraph *g, uint32_t node_id);
bool            ed_shader_graph_uses_time(const EdShaderGraph *g);

/* Returns true if adding edge (from_node -> to_node) would create a cycle. */
bool     ed_shader_graph_would_cycle(const EdShaderGraph *g, uint32_t from_node, uint32_t to_node);
/* Connects from_node.from_pin -> to_node.to_pin (replaces prior link on that input).
 * Rejects invalid pins, self-links, and cycles (returns ED_SG_ID_NONE). */
uint32_t ed_shader_graph_add_link(EdShaderGraph *g,
                                  uint32_t from_node, uint8_t from_pin,
                                  uint32_t to_node, uint8_t to_pin);
bool     ed_shader_graph_remove_link(EdShaderGraph *g, uint32_t link_id);
bool     ed_shader_graph_disconnect_input(EdShaderGraph *g, uint32_t to_node, uint8_t to_pin);

/* Kahn's algorithm over node array indices [0, node_count).
 * Returns true iff acyclic (*out_count == g->node_count). */
bool ed_shader_graph_topo_sort(const EdShaderGraph *g,
                               uint32_t out_order[ED_SG_MAX_NODES],
                               uint32_t *out_count);

/* Computes resolved output pin types (handling polymorphic math nodes). */
void ed_shader_graph_resolve_types(const EdShaderGraph *g,
                                   EdSgType out_types[ED_SG_MAX_NODES][ED_SG_MAX_OUTPUTS]);

/* -------------------------------------------------------------------------- */
/* 6. MSL 3.2 Emission, Syntax Check, Clipboard & Persistence                 */
/* -------------------------------------------------------------------------- */

/* Pure MSL 3.2 emitter. Emits standalone `#include <metal_stdlib>` shader with
 * `eval_user_surface_pbr(...)` and `inline float4 eval_user_surface(...)`. */
bool ed_shader_graph_emit_msl(const EdShaderGraph *g,
                              char *out_buf, size_t cap, size_t *out_len);

/* Emits into `g->msl_buf` and optionally verifies via `xcrun metal -fsyntax-only`. */
bool ed_shader_graph_compile_msl(EdShaderGraph *g, bool run_metal_check);

/* Runs `xcrun metal -std=metal3.2 -Wall -Wextra -Werror -fsyntax-only` on `msl_src`. */
bool ed_shader_graph_check_msl_syntax(const char *msl_src,
                                      char *out_diag, size_t diag_cap);

/* Copies `g->msl_buf` (compiling first if empty) to macOS NSPasteboard. */
bool ed_shader_graph_copy_msl(EdShaderGraph *g);

/* APFS-safe atomic writes (temp file + fsync + rename; creates parent dirs). */
bool ed_shader_graph_save_metal(EdShaderGraph *g, const char *path_or_null);
bool ed_shader_graph_save_json(EdShaderGraph *g, const char *path_or_null);
bool ed_shader_graph_load_json(EdShaderGraph *g, const char *path_or_null);

/* -------------------------------------------------------------------------- */
/* 7. CPU Evaluation, 64x64 Preview Swatch & EdMatOverride Bridge             */
/* -------------------------------------------------------------------------- */

/* Evaluates the graph at a single surface sample (matches emitted MSL 3.2). */
void ed_shader_graph_eval_surface(const EdShaderGraph *g,
                                  const EdSgEvalInput *in,
                                  EdSgSurfaceOut *out);

/* Renders a 64x64 lit PBR shader-ball preview (sRGB RGBA8, R in LSB, A in MSB). */
void ed_shader_graph_preview_swatch(const EdShaderGraph *g,
                                    float time_s,
                                    uint32_t out_rgba8[ED_SG_SWATCH_PIXELS]);

/* Refreshes `g->swatch_rgba8` and uploads to GPU texture if initialized. */
void ed_shader_graph_refresh_swatch(EdShaderGraph *g, float time_s);

/* Samples the graph across a representative hemisphere and writes a clamped EdMatOverride. */
void ed_shader_graph_to_mat_override(const EdShaderGraph *g,
                                     float time_s,
                                     EdMatOverride *out_ov);

/* Convenience helper: pushes `ed_shader_graph_to_mat_override` into `studio->overrides[mat_idx]`. */
bool ed_shader_graph_apply_to_mat_studio(const EdShaderGraph *g,
                                         EdMatStudio *studio,
                                         uint32_t mat_idx,
                                         float time_s);

/* -------------------------------------------------------------------------- */
/* 8. Interactive ed_ui Editor & Optional Metal Swatch Texture (ObjC ARC)     */
/* -------------------------------------------------------------------------- */

#ifdef __OBJC__
@protocol MTLDevice;

/* Optional: creates a 64x64 RGBA8Unorm_sRGB texture bound to `image_slot`
 * (defaults to ED_SG_DEFAULT_IMAGE_SLOT = 7). Without this, the preview card
 * draws a crisp 16x16 downsampled SDF-rect fallback from `swatch_rgba8`. */
bool ed_shader_graph_init_gpu(EdShaderGraph *g, id<MTLDevice> dev, uint32_t image_slot);
void ed_shader_graph_shutdown_gpu(EdShaderGraph *g);
void ed_shader_graph_upload_swatch(EdShaderGraph *g);

/* Draws the full interactive shader-graph editor inside `rect`.
 * If `live_override_or_null` is non-NULL and `g->drive_override` is true,
 * updates it whenever the graph or animated preview changes. */
uint32_t ed_shader_graph_draw(EdShaderGraph *g,
                              EdRect rect,
                              EdMatOverride *live_override_or_null);

/* Draws a centered floating modal window when `*open` is true. */
uint32_t ed_shader_graph_draw_modal(EdShaderGraph *g,
                                    bool *open,
                                    EdMatOverride *live_override_or_null);
#endif /* __OBJC__ */

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* BOW_ED_SHADER_GRAPH_H */