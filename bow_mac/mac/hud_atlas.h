#ifndef BOW_HUD_ATLAS_H
#define BOW_HUD_ATLAS_H

/*
 * SUNSTRING (bow v6) — Native-Retina Minimalist HUD, Menus & CoreText SDF Atlas
 *
 * Aesthetic: Ghost of Tsushima / Elden Ring / BotW — carved alabaster-ivory,
 * burnished bronze, radiant sunlight-gold, and warm obsidian-umber ink over
 * open sky. Zero opaque neon gamer boxes; soft feathered dark scrims + SDF
 * umber halos guarantee WCAG >= 4.5:1 contrast even over bright golden sky.
 *
 * Rendered inside P8 (after AgX/bloom, target MTLPixelFormatBGRA8Unorm_sRGB)
 * in ONE instanced draw call of `BowHudQuad[<= 1024]` (premultiplied alpha).
 * Virtual 1920x1080 canvas scaled cleanly to native Retina drawable pixels.
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "game_abi.h"
#include "game_data.h"

#ifdef __OBJC__
#import <Metal/Metal.h>
#endif

#ifdef __cplusplus
extern "C" {
#endif

/* ============================================================================
 * 1. Shared Quad Kinds & Uniforms (exact match with shaders/hud.metal)
 * ============================================================================ */

#define BOW_HUD_VIRTUAL_W     1920.0f
#define BOW_HUD_VIRTUAL_H     1080.0f
#define BOW_HUD_ATLAS_DIM     1024u
#define BOW_HUD_RING_SLOTS    3u
#define BOW_HUD_MAX_GLYPHS    128u
#define BOW_HUD_MAX_MENU      8u

enum {
    HUD_Q_GLYPH      = 0u, /* CoreText SDF glyph + halo + drop shadow */
    HUD_Q_SCRIM      = 1u, /* soft feathered radial / linear / pill / veil scrim */
    HUD_Q_RULE       = 2u, /* tapered hairline gold rule + optional center diamond */
    HUD_Q_BLADE_BAR  = 3u, /* tapered etched HP / Focus / Boss / Combo blade bar */
    HUD_Q_DIAMOND    = 4u, /* SDF diamond / Orrery double-ring / 4-pt star / chevron */
    HUD_Q_ARROW_SLOT = 5u, /* 6-affinity vector SDF icon + frame + lock + CW CD sweep */
    HUD_Q_RETICLE    = 6u, /* minimalist bow reticle + Perfect Draw glint + hitmarker */
    HUD_Q_DMG_ARC    = 7u, /* directional peripheral crimson damage arc */
    HUD_Q_MENU_ROW   = 8u, /* hairline menu hover/focus highlight (no box!) */
};

/* Upper 16 bits of BowHudQuad.kind_flags */
enum {
    HUD_QF_FULLBLEED = 1u << 0, /* rect is normalized [0,1] drawable space */
    HUD_QF_CENTERED  = 1u << 1, /* rect.xy is center (used with rot) */
};

/* HUD_Q_SCRIM params.x modes */
enum {
    HUD_SCRIM_ELLIPSE  = 0u,
    HUD_SCRIM_HORIZ_LR = 1u, /* left -> right fade */
    HUD_SCRIM_VERT_TB  = 2u, /* top -> bottom fade */
    HUD_SCRIM_PILL     = 3u, /* soft feathered rounded band */
    HUD_SCRIM_VEIL     = 4u, /* full-screen subtle vignette veil */
};

/* HUD_Q_DIAMOND params.x shapes */
enum {
    HUD_SHAPE_DIAMOND     = 0u,
    HUD_SHAPE_DOUBLE_RING = 1u, /* Helion Orrery */
    HUD_SHAPE_STAR4       = 2u, /* relic / glint */
    HUD_SHAPE_TRI_UP      = 3u,
    HUD_SHAPE_TRI_DOWN    = 4u,
    HUD_SHAPE_DOT         = 5u,
    HUD_SHAPE_RING        = 6u,
};

typedef enum BowHudFont {
    HUD_FONT_SERIF        = 0, /* New York / Palatino / Georgia / Baskerville */
    HUD_FONT_SERIF_ITALIC = 1, /* Italic serif for poetic lore & subtitles */
    HUD_FONT_SANS         = 2, /* SF Pro / Helvetica Neue / Optima */
    HUD_FONT_COUNT        = 3,
} BowHudFont;

/* 32 B, align 4, zero 3-lane vectors — bound at [[buffer(0)]] in hud_vs/hud_fs. */
typedef struct BowHudUniforms {
    float draw_w, draw_h;    /*  0.. 7: native drawable size (px) */
    float scale, pad_x;      /*  8..15: min(draw_w/1920, draw_h/1080), X offset (px) */
    float pad_y, safe_top;   /* 16..23: Y offset (px), top notch inset (virtual px) */
    float time_s, atlas_inv; /* 24..31: real-time seconds, 1.0f / 1024.0f */
} BowHudUniforms;

#if defined(__cplusplus) || (defined(__STDC_VERSION__) && __STDC_VERSION__ >= 202311L)
static_assert(sizeof(BowHudUniforms) == 32 && alignof(BowHudUniforms) == 4, "BowHudUniforms 32B");
#else
_Static_assert(sizeof(BowHudUniforms) == 32 && _Alignof(BowHudUniforms) == 4, "BowHudUniforms 32B");
#endif

/* ============================================================================
 * 2. Menu Actions & Per-Frame Input
 * ============================================================================ */

typedef enum BowHudAction {
    HUD_ACT_NONE         = 0,
    HUD_ACT_PLAY_STORY   = 1,
    HUD_ACT_PLAY_SANDBOX = 2,
    HUD_ACT_OPEN_EDITOR  = 3,
    HUD_ACT_RESUME       = 4,
    HUD_ACT_RESTART      = 5,
    HUD_ACT_TOGGLE_MUTE  = 6,
    HUD_ACT_RETURN_TITLE = 7,
    HUD_ACT_QUIT         = 8,
    HUD_ACT_SETTINGS     = 9,
    HUD_ACT_CYCLE_MAP    = 10,
} BowHudAction;

typedef struct BowHudMenuItem {
    float        x, y, w, h; /* virtual 1920x1080 hit rect */
    BowHudAction action;
    bool         disabled;
} BowHudMenuItem;

typedef struct BowHudGlyph {
    uint32_t codepoint;
    float    u0, v0, u1, v1; /* atlas UVs including SDF padding */
    float    w, h;           /* cell size in baked atlas pixels */
    float    bx, by;         /* offset from baseline pen (Y-down, baked px) */
    float    advance;        /* horizontal advance (baked px) */
} BowHudGlyph;

typedef struct BowHudFontFace {
    float       em_px;
    float       ascent_px;
    float       descent_px;
    float       cap_px;
    float       spread_px;
    float       digit_adv_px; /* tabular lining figure advance */
    uint32_t    glyph_count;
    BowHudGlyph glyphs[BOW_HUD_MAX_GLYPHS];
} BowHudFontFace;

typedef struct BowHudFrameInput {
    const BowHudState   *hud;          /* required (256 B snapshot) */
    const BowLoreTable  *lore;         /* optional; falls back to built-in defaults */
    const BowShrine     *shrines;      /* optional array[shrine_count] for compass */
    uint32_t             shrine_count;
    const BowRelic      *relics;       /* optional array[relic_count] for compass */
    uint32_t             relic_count;
    const BowBossState  *boss;         /* optional (for stagger & seal pips) */
    const BowPopup      *popups;       /* optional array[popup_count] */
    uint32_t             popup_count;

    /* Camera & viewport */
    const float         *view_proj;    /* optional col-major float[16] for 3D popups */
    float                cam_x, cam_y, cam_z;
    float                cam_yaw;      /* radians; 0 = -Z (North), + = CCW or CW (see yaw_cw) */
    bool                 yaw_cw;       /* true if +yaw turns toward +X (East) */
    float                draw_w, draw_h;      /* native Retina drawable pixels */
    float                backing_scale;       /* e.g. 2.0 on Retina */
    float                safe_top_pt;         /* top notch inset in points (0 -> auto >= 28) */
    float                dt_real;             /* unscaled frame delta (seconds) */

    /* Optional bow/reticle state (from BowFrame) */
    bool                 draw_reticle;
    float                bow_draw;     /* 0..1 */
    float                perfect_draw; /* 0..1 */
    float                hit_timer;    /* >0 shows crisp hitmarker */
    uint32_t             hit_kind;     /* 0=normal, 1=crit/gold, 2=freed, 3=synergy */
    bool                 muted;        /* overrides HUD_FLAG_MUTED if true */
    const char          *map_label;    /* optional active map name for Title screen (e.g. "SOLEN VALE") */
} BowHudFrameInput;

/* Internal POD animation & menu state (safe to memset). */
typedef struct BowHudAnimState {
    float          time_s;
    float          bars_alpha;
    float          bars_calm_s;
    float          compass_alpha;
    float          arrow_name_timer;
    uint32_t       last_arrow_kind;
    float          boss_trail_frac;
    float          boss_alpha;
    float          boss_epithet_s;
    uint32_t       last_boss_phase;
    float          menu_fade;
    uint32_t       last_mode;
    uint32_t       selected_idx;
    int32_t        hovered_idx;
    float          item_hover[BOW_HUD_MAX_MENU];
    uint32_t       menu_count;
    BowHudMenuItem menu_items[BOW_HUD_MAX_MENU];
    /* Card fade tracking */
    uint32_t       last_chapter;
    float          chapter_age;
    uint32_t       last_lore_id;
    float          lore_age;
    uint32_t       last_prompt_id;
    float          prompt_age;
    /* Last computed uniforms (for mouse hit-testing) */
    BowHudUniforms last_u;
    BowHudUniforms slot_u[BOW_HUD_RING_SLOTS];
    uint32_t       slot_count[BOW_HUD_RING_SLOTS];
    uint32_t       atlas_glyphs_baked;
    double         atlas_bake_ms;
    bool           atlas_from_cache;
    bool           has_fallback_lore;
} BowHudAnimState;

#ifdef __OBJC__

/* Owns Metal resources under ARC (__strong). Zero-initialize before bow_hud_init(). */
typedef struct BowHudRenderer {
    __strong id<MTLDevice>              device;
    __strong id<MTLTexture>             atlasTex;   /* 1024x1024 R8Unorm SDF */
    __strong id<MTLSamplerState>        sampler;    /* linear clamp-to-edge */
    __strong id<MTLRenderPipelineState> pso;        /* premultiplied alpha, P8 */
    __strong id<MTLBuffer>              quadBuf[BOW_HUD_RING_SLOTS]; /* BowHudQuad[1024] */
    MTLPixelFormat                      colorFormat;
    BowHudFontFace                      fonts[HUD_FONT_COUNT];
    BowHudAnimState                     st;
    BowLoreTable                        fallbackLore;
} BowHudRenderer;

/*
 * Bakes (or loads from `atlas_cache_path`, e.g. "build/hud_atlas.bin") the
 * 1024x1024 CoreText SDF glyph atlas, creates triple-buffered quad buffers,
 * and builds the P8 premultiplied-alpha PSO from `hudLib` (`hud_vs`/`hud_fs`).
 * `hudLib` may be nil if the caller supplies a PSO later via bow_hud_set_library()
 * or bow_hud_set_pso().
 */
bool bow_hud_init(id<MTLDevice> dev,
                  id<MTLLibrary> hudLib,
                  MTLPixelFormat colorFormat,
                  const char *atlas_cache_path,
                  BowHudRenderer *out);

/* Rebuilds the PSO from a (reloaded) MTLLibrary containing hud_vs and hud_fs. */
bool bow_hud_set_library(BowHudRenderer *r, id<MTLLibrary> hudLib);

/* Installs an externally-managed PSO (e.g. from ShaderForge). */
void bow_hud_set_pso(BowHudRenderer *r, id<MTLRenderPipelineState> pso);

/*
 * Builds the entire HUD/menu for the current frame into `quadBuf[slot % 3]`.
 * Returns the number of emitted BowHudQuad instances (0..BOW_MAX_HUD_QUADS).
 */
uint32_t bow_hud_build(BowHudRenderer *r, const BowHudFrameInput *in, uint32_t slot);

/*
 * Encodes the single instanced HUD draw call into an active P8 render encoder
 * (call right after `composite_fs` and before `[enc endEncoding]`).
 */
void bow_hud_encode(const BowHudRenderer *r, id<MTLRenderCommandEncoder> enc, uint32_t slot);

/*
 * Updates menu hover from native drawable-pixel cursor coords (origin top-left).
 * If `clicked` is true and the cursor is over an enabled item, returns its action.
 */
BowHudAction bow_hud_handle_mouse(BowHudRenderer *r, float draw_x, float draw_y, bool clicked);

/*
 * Keyboard menu navigation: `delta_row` (-1 up, +1 down), `confirm` (Enter/Space),
 * `cancel` (Esc -> HUD_ACT_RESUME when paused). Returns triggered action or NONE.
 */
BowHudAction bow_hud_handle_nav(BowHudRenderer *r, int delta_row, bool confirm, bool cancel);

/* Releases all Metal resources and zeroes state. Safe on NULL or empty renderer. */
void bow_hud_release(BowHudRenderer *r);

#endif /* __OBJC__ */

/* Pure-C helper: packs sRGB [0..255] RGBA into BowHudQuad.color_rgba8 / halo_rgba8. */
#if defined(__clang__) || defined(__GNUC__)
static inline __attribute__((unused)) uint32_t bow_hud_rgba8(uint8_t r, uint8_t g, uint8_t b, uint8_t a) {
#else
static inline uint32_t bow_hud_rgba8(uint8_t r, uint8_t g, uint8_t b, uint8_t a) {
#endif
    return (uint32_t)r | ((uint32_t)g << 8u) | ((uint32_t)b << 16u) | ((uint32_t)a << 24u);
}

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* BOW_HUD_ATLAS_H */