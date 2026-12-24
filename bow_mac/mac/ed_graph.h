#ifndef BOW_ED_GRAPH_H
#define BOW_ED_GRAPH_H

/*
 * bow Wave 9 — Interactive 2D Node-and-Bezier-Wire Graph Inspector (`ed_graph.h`)
 *
 * - Reusable pan/zoom 2D node-graph canvas built purely on `ed_ui`:
 *     * Subtle adaptive dot-grid background + optional tier/group backdrops.
 *     * MMB / Opt(Alt)-drag pan, cursor-centered scroll & pinch zoom, `F` fit-all.
 *     * Draggable rounded-rect nodes with colored headers, status badges,
 *       up to 2 inline progress bars, and pulsing glow on active/completed nodes.
 *     * Smooth cubic-Bezier directed wires (via `ed_ui_canvas_cubic`) with
 *       animated signal pulses, tangent-aligned arrowheads, dashed mode,
 *       and midpoint label pills.
 *     * Click & double-click callbacks plus immediate-mode `EdGraphEvent` return.
 * - 3 built-in live graph views (preserving user-dragged node positions):
 *     a. Creature AI FSM Graph (all 16 `AI_STATE_*` states in logical tiers;
 *        click a node to force-transition).
 *     b. Animation State/Blend Graph (`Idle <-> Run/Fly <-> Attack <-> Hit` +
 *        8-layer stack -> Final Pose, live weights, FPS, frame bar, crossfade).
 *     c. SUNSTRING Story & Quest Graph (`Prologue -> 4 Cleat-Shrines
 *        [Hearth/Ridge/Tarn/Spire] -> Fourth Ring -> Vael P1 -> Three Seals P2
 *        -> Heart P3 -> Radiant Dawn`; click any node to jump to that beat).
 * - Pure C23 / ObjC-ARC ABI. Depends only on `ed_ui.h`. Zero 3-lane vectors.
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "ed_ui.h"

#ifdef __cplusplus
extern "C" {
#endif

#define ED_GRAPH_MAX_NODES   64u
#define ED_GRAPH_MAX_EDGES   128u
#define ED_GRAPH_MAX_GROUPS  8u
#define ED_GRAPH_ID_NONE     0xFFFFFFFFu
#define ED_GRAPH_ZOOM_MIN    0.25f
#define ED_GRAPH_ZOOM_MAX    2.50f

/* -------------------------------------------------------------------------- */
/* 1. Core Reusable Graph Types                                               */
/* -------------------------------------------------------------------------- */

typedef enum : uint8_t {
    ED_GNODE_NORMAL    = 0u,
    ED_GNODE_ACTIVE    = 1u, /* pulsing glow + bright border */
    ED_GNODE_COMPLETED = 2u, /* soft emerald/gold glow */
    ED_GNODE_LOCKED    = 3u, /* dimmed slate */
    ED_GNODE_WARN      = 4u, /* amber/crimson highlight (e.g. crossfade / stagger) */
    ED_GNODE_MUTED     = 5u  /* muted layer / inactive */
} EdGraphNodeState;

typedef enum : uint8_t {
    ED_GSIDE_AUTO   = 0u,
    ED_GSIDE_LEFT   = 1u,
    ED_GSIDE_RIGHT  = 2u,
    ED_GSIDE_TOP    = 3u,
    ED_GSIDE_BOTTOM = 4u
} EdGraphSide;

typedef enum : uint8_t {
    ED_GVIEW_AI_FSM = 0u,
    ED_GVIEW_ANIM   = 1u,
    ED_GVIEW_STORY  = 2u,
    ED_GVIEW_COUNT  = 3u
} EdGraphViewKind;

typedef void (*EdGraphNodeFn)(void *user, uint32_t node_id, int32_t node_index);

typedef struct EdGraphNode {
    uint32_t         id;
    EdVec2           pos;          /* graph-space top-left (pt at zoom=1) */
    EdVec2           size;         /* graph-space width/height */
    char             title[32];
    char             subtitle[40];
    char             badge[16];
    char             detail[40];   /* optional bottom mono line */
    uint32_t         header_col;   /* sRGB 0xAARRGGBB */
    uint32_t         glow_col;     /* 0 = use header_col / state default */
    uint32_t         bar0_col;     /* 0 = header_col */
    uint32_t         bar1_col;     /* 0 = ED_COL_GOLD */
    float            bar0;         /* < 0 = hidden, else [0, 1] */
    float            bar1;         /* < 0 = hidden, else [0, 1] */
    EdGraphNodeState state;
    bool             draggable;
    bool             show_ports;
    uint8_t          pad0;
} EdGraphNode;

typedef struct EdGraphEdge {
    uint32_t    from_id;
    uint32_t    to_id;
    char        label[24];
    uint32_t    color;        /* sRGB 0xAARRGGBB (0 = default muted wire) */
    float       width_pt;     /* 0 = default 1.6 pt */
    float       curve_offset; /* perpendicular offset in graph-space (separates A<->B) */
    float       pulse_speed;  /* cycles/sec when pulsing (0 = default 0.75) */
    float       pulse_phase;  /* [0, 1) */
    EdGraphSide from_side;
    EdGraphSide to_side;
    uint8_t     pulse_count;  /* 0 = none, 1..3 = animated dots */
    bool        active;       /* bright highlighted wire */
    bool        dashed;       /* dashed line (locked / interrupt) */
    bool        show_label;   /* always show label when zoom >= 0.5 (else on active/hover) */
    uint8_t     pad0, pad1;
} EdGraphEdge;

typedef struct EdGraphGroup {
    EdRect   rect;     /* graph-space bounds */
    char     label[28];
    uint32_t color;    /* sRGB 0xAARRGGBB tint */
} EdGraphGroup;

typedef struct EdGraphEvent {
    uint32_t clicked_id;        /* ED_GRAPH_ID_NONE if none */
    uint32_t double_clicked_id; /* ED_GRAPH_ID_NONE if none */
    uint32_t hovered_id;        /* ED_GRAPH_ID_NONE if none */
    uint32_t selected_id;       /* ED_GRAPH_ID_NONE if none */
    uint32_t dragged_id;        /* ED_GRAPH_ID_NONE if none */
    bool     has_click;
    bool     has_double_click;
    bool     fitted;
    bool     reset_requested;
} EdGraphEvent;

typedef struct EdGraph {
    EdGraphNode   nodes[ED_GRAPH_MAX_NODES];
    uint32_t      node_count;
    EdGraphEdge   edges[ED_GRAPH_MAX_EDGES];
    uint32_t      edge_count;
    EdGraphGroup  groups[ED_GRAPH_MAX_GROUPS];
    uint32_t      group_count;

    /* View transform (matches EdCanvas: pt = rect.xy + (data - pan) * zoom) */
    EdCanvas      canvas;
    EdVec2        target_pan;
    float         target_zoom;
    bool          animating_view;
    bool          needs_fit;
    bool          show_toolbar;
    bool          show_dot_grid;
    bool          allow_node_drag;
    bool          initialized_layout;
    uint8_t       pad0, pad1;

    /* Interaction state */
    bool          panning;
    bool          drag_moved;
    uint16_t      pad_u16;
    int32_t       drag_node_idx;
    uint32_t      selected_id;
    uint32_t      hovered_id;
    uint32_t      last_click_id;
    float         last_click_time_s;
    EdVec2        press_pt;
    EdVec2        drag_node_origin;
    float         time_s;

    /* Optional callbacks */
    EdGraphNodeFn on_click;
    EdGraphNodeFn on_double_click;
    EdGraphNodeFn on_node_moved;
    void         *user;
} EdGraph;

/* Core canvas API */
void         ed_graph_init(EdGraph *g);
void         ed_graph_clear(EdGraph *g);
int32_t      ed_graph_add_node(EdGraph *g, const EdGraphNode *node);
int32_t      ed_graph_add_edge(EdGraph *g, const EdGraphEdge *edge);
int32_t      ed_graph_add_group(EdGraph *g, EdRect rect, const char *label, uint32_t color);
EdGraphNode *ed_graph_find_node(EdGraph *g, uint32_t id);
void         ed_graph_fit_all(EdGraph *g, EdRect viewport_pt, float pad_pt, bool smooth);
EdVec2       ed_graph_to_pt(const EdGraph *g, EdVec2 data);
EdVec2       ed_graph_from_pt(const EdGraph *g, EdVec2 pt);
EdGraphEvent ed_graph_draw(EdGraph *g, const char *id, EdRect r);

/* -------------------------------------------------------------------------- */
/* 2. Built-In View A: Creature AI FSM (16 AI_STATE_* matching horde_abi.h)   */
/* -------------------------------------------------------------------------- */

enum : uint32_t {
    ED_GRAPH_AI_IDLE        = 0u,
    ED_GRAPH_AI_SPAWN_DROP  = 1u,
    ED_GRAPH_AI_MARCH       = 2u,
    ED_GRAPH_AI_CHASE       = 3u,
    ED_GRAPH_AI_ORBIT       = 4u,
    ED_GRAPH_AI_TELEGRAPH   = 5u,
    ED_GRAPH_AI_ATTACK      = 6u,
    ED_GRAPH_AI_LUNGE       = 7u,
    ED_GRAPH_AI_RECOVER     = 8u,
    ED_GRAPH_AI_STAGGER     = 9u,
    ED_GRAPH_AI_AIRBORNE    = 10u,
    ED_GRAPH_AI_VORTEX_PULL = 11u,
    ED_GRAPH_AI_FUSE        = 12u,
    ED_GRAPH_AI_CRASH       = 13u,
    ED_GRAPH_AI_DYING       = 14u,
    ED_GRAPH_AI_DEAD        = 15u,
    ED_GRAPH_AI_COUNT       = 16u
};

typedef void (*EdGraphForceAiFn)(void *user, uint32_t new_ai_state);

typedef struct EdGraphAiState {
    uint32_t         active_state;   /* 0..15, or ED_GRAPH_ID_NONE */
    uint32_t         prev_state;     /* 0..15, or ED_GRAPH_ID_NONE (pulses taken edge) */
    float            state_timer_s;  /* elapsed time in current state */
    float            state_dur_s;    /* 0 if open-ended */
    uint32_t         entity_slot;    /* display only (ED_GRAPH_ID_NONE = none) */
    uint32_t         state_counts[ED_GRAPH_AI_COUNT]; /* optional horde counts */
    EdGraphForceAiFn on_force_state;
    void            *user;
} EdGraphAiState;

void    ed_graph_sync_ai_fsm(EdGraph *g, const EdGraphAiState *st, bool reset_layout);
/* Returns forced AI_STATE_* (0..15) if user clicked a node this frame, else -1. */
int32_t ed_graph_draw_ai_fsm(EdGraph *g, EdRect r, const EdGraphAiState *st);

/* -------------------------------------------------------------------------- */
/* 3. Built-In View B: Animation State/Blend Graph (4 Clips + 8-Layer Stack)  */
/* -------------------------------------------------------------------------- */

enum : uint32_t {
    ED_GRAPH_CLIP_IDLE    = 0u,
    ED_GRAPH_CLIP_RUN_FLY = 1u,
    ED_GRAPH_CLIP_ATTACK  = 2u,
    ED_GRAPH_CLIP_HIT     = 3u,
    ED_GRAPH_CLIP_COUNT   = 4u
};

#define ED_GRAPH_ANIM_LAYER_ID_BASE 100u
#define ED_GRAPH_ANIM_OUTPUT_ID     200u

typedef struct EdGraphAnimClip {
    char  name[24];     /* empty => default ("Idle", "Run/Fly", "Attack", "Hit") */
    float weight;       /* [0, 1] */
    float fps;          /* e.g. 30.0 */
    float frame;        /* current frame */
    float frame_count;  /* total frames */
    bool  looping;
    uint8_t pad0, pad1, pad2;
} EdGraphAnimClip;

typedef struct EdGraphAnimLayer {
    char    name[24];   /* empty => default ("L0 Base", ...) */
    float   weight;     /* [0, 1] */
    float   fps;        /* 0 = hide */
    float   progress;   /* [0, 1], < 0 = hide */
    uint8_t blend_mode; /* 0 = Override, 1 = Additive, 2 = Masked */
    bool    muted;
    bool    solo;
    bool    active;
} EdGraphAnimLayer;

typedef void (*EdGraphAnimSelectFn)(void *user, uint32_t index);

typedef struct EdGraphAnimState {
    EdGraphAnimClip     clips[ED_GRAPH_CLIP_COUNT];
    EdGraphAnimLayer    layers[ED_MAX_LAYERS];
    uint32_t            active_clip;      /* 0..3 or ED_GRAPH_ID_NONE */
    uint32_t            prev_clip;        /* 0..3 or ED_GRAPH_ID_NONE */
    float               crossfade_t;      /* [0, 1] progress of prev -> active */
    float               crossfade_dur_s;  /* duration in seconds (0 = instant) */
    bool                crossfade_active;
    bool                is_flying;        /* labels clip 1 "Fly" vs "Run/Fly" */
    uint8_t             pad0, pad1;
    EdGraphAnimSelectFn on_select_clip;
    EdGraphAnimSelectFn on_select_layer;
    void               *user;
} EdGraphAnimState;

void         ed_graph_sync_anim(EdGraph *g, const EdGraphAnimState *st, bool reset_layout);
EdGraphEvent ed_graph_draw_anim(EdGraph *g, EdRect r, const EdGraphAnimState *st);

/* -------------------------------------------------------------------------- */
/* 4. Built-In View C: SUNSTRING Story & Quest Graph                          */
/* -------------------------------------------------------------------------- */

typedef enum : uint32_t {
    ED_STORY_PROLOGUE       = 0u,
    ED_STORY_SHRINE_HEARTH  = 1u,
    ED_STORY_SHRINE_RIDGE   = 2u,
    ED_STORY_SHRINE_TARN    = 3u,
    ED_STORY_SHRINE_SPIRE   = 4u,
    ED_STORY_FOURTH_RING    = 5u,
    ED_STORY_VAEL_P1        = 6u,
    ED_STORY_THREE_SEALS_P2 = 7u,
    ED_STORY_HEART_P3       = 8u,
    ED_STORY_RADIANT_DAWN   = 9u,
    ED_STORY_BEAT_COUNT     = 10u
} EdStoryBeatId;

typedef void (*EdGraphJumpBeatFn)(void *user, EdStoryBeatId beat);

typedef struct EdGraphStoryState {
    uint32_t          active_beat;    /* EdStoryBeatId or ED_GRAPH_ID_NONE */
    uint32_t          completed_mask; /* bit (1u << beat) */
    uint32_t          unlocked_mask;  /* 0 = auto-derive from completed_mask */
    uint32_t          seals_broken;   /* 0..3 for Three Seals P2 */
    float             beat_progress[ED_STORY_BEAT_COUNT]; /* [0, 1], < 0 = hidden */
    EdGraphJumpBeatFn on_jump_beat;
    void             *user;
} EdGraphStoryState;

void    ed_graph_sync_story(EdGraph *g, const EdGraphStoryState *st, bool reset_layout);
/* Returns EdStoryBeatId (0..9) if user clicked a beat node to jump, else -1. */
int32_t ed_graph_draw_story(EdGraph *g, EdRect r, const EdGraphStoryState *st);

/* -------------------------------------------------------------------------- */
/* 5. Unified 3-Tab Graph Inspector                                           */
/* -------------------------------------------------------------------------- */

typedef struct EdGraphInspector {
    EdGraphViewKind active_view;
    uint8_t         pad0, pad1, pad2;
    EdGraph         ai_graph;
    EdGraph         anim_graph;
    EdGraph         story_graph;
    int32_t         last_forced_ai_state; /* -1 or 0..15 */
    int32_t         last_jumped_beat;     /* -1 or 0..9 */
} EdGraphInspector;

void ed_graph_inspector_init(EdGraphInspector *ins);
void ed_graph_inspector_draw(EdGraphInspector *ins, EdRect r,
                             const EdGraphAiState *ai,
                             const EdGraphAnimState *anim,
                             const EdGraphStoryState *story);

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* BOW_ED_GRAPH_H */
