#ifndef BOW_ED_SETTINGS_H
#define BOW_ED_SETTINGS_H

/*
 * bow — Persistent Game, Graphics, Audio, Editor & Keybind Settings (`ed_settings.h`)
 *
 * - Default path: `~/Library/Application Support/bow/settings.json`
 * - APFS-safe atomic write (temp file via `mkstemp` in target dir, full write,
 *   `fsync`, `close`, `rename`), creating parent directories automatically.
 * - Sections:
 *     * Graphics : Quality preset (Performance 120Hz / Balanced / Ultra / Custom),
 *                  Internal Res (720p / 1080p / 1440p / Native Retina),
 *                  GTAO, Volumetric Sun, Bloom, VFX, `budget_q` lock + value,
 *                  VSync & live display/120Hz ProMotion info.
 *     * Controls : Mouse Sensitivity (0.2x..3.0x), Invert Y, Base FOV (55..95 deg),
 *                  Weakpoint Magnetism, Head-Bob, Screen-Shake, Damage Popups.
 *     * Audio    : Master / SFX / Music / Ambience / Reverb sliders + Mute.
 *     * Editor   : UI Scale (0.85x..1.25x), Auto-Save (+ interval),
 *                  Live Shader Hot-Reload, Grid Snap (+ step in meters).
 *     * Keybinds : Click-to-rebind macOS virtual keycodes (ED_KEY_*) with
 *                  conflict detection and per-tab reset.
 * - Pure C23 / ObjC-ARC ABI. Zero 3-lane vectors.
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "ed_ui.h"
#include "game_abi.h"

#ifdef __cplusplus
extern "C" {
#endif

#define ED_SETTINGS_SCHEMA        1u
#define ED_SETTINGS_PATH_MAX      512u
#define ED_SETTINGS_STATUS_MAX    160u

#define ED_SET_SENS_MIN           0.2f
#define ED_SET_SENS_MAX           3.0f
#define ED_SET_FOV_MIN            55.0f
#define ED_SET_FOV_MAX            95.0f
#define ED_SET_BUDGET_Q_MIN       0.25f
#define ED_SET_BUDGET_Q_MAX       1.0f
#define ED_SET_UI_SCALE_MIN       0.85f
#define ED_SET_UI_SCALE_MAX       1.25f

typedef enum : uint8_t {
    ED_QUAL_PERF_120 = 0u, /* Performance 120Hz */
    ED_QUAL_BALANCED = 1u, /* Balanced */
    ED_QUAL_ULTRA    = 2u, /* Ultra */
    ED_QUAL_CUSTOM   = 3u, /* Custom (diverged from preset) */
    ED_QUAL_COUNT    = 4u
} EdQualityPreset;

typedef enum : uint8_t {
    ED_RES_720P   = 0u, /* 1280 x 720 */
    ED_RES_1080P  = 1u, /* 1920 x 1080 */
    ED_RES_1440P  = 2u, /* 2560 x 1440 */
    ED_RES_NATIVE = 3u, /* Native Retina (drawable backing size) */
    ED_RES_COUNT  = 4u
} EdInternalRes;

/* Matches game_abi.h SAVE_SET_POPUP_* (0=Crits, 1=All, 2=Off). */
typedef enum : uint8_t {
    ED_POPUP_CRITS = 0u,
    ED_POPUP_ALL   = 1u,
    ED_POPUP_OFF   = 2u,
    ED_POPUP_COUNT = 3u
} EdPopupMode;

/* Matches bow_core BOW_DIFF_* (0=Story, 1=Watcher [default], 2=Eclipse). */
enum : uint32_t {
    ED_DIFF_STORY   = 0u,
    ED_DIFF_WATCHER = 1u,
    ED_DIFF_ECLIPSE = 2u,
    ED_DIFF_COUNT   = 3u
};

typedef enum : uint8_t {
    ED_SET_TAB_GRAPHICS = 0u,
    ED_SET_TAB_CONTROLS = 1u,
    ED_SET_TAB_AUDIO    = 2u,
    ED_SET_TAB_EDITOR   = 3u,
    ED_SET_TAB_KEYBINDS = 4u,
    ED_SET_TAB_COUNT    = 5u
} EdSettingsTab;

typedef enum : uint8_t {
    ED_BIND_MOVE_FWD    = 0u,
    ED_BIND_MOVE_BACK   = 1u,
    ED_BIND_MOVE_LEFT   = 2u,
    ED_BIND_MOVE_RIGHT  = 3u,
    ED_BIND_JUMP        = 4u,
    ED_BIND_DASH        = 5u,
    ED_BIND_WIND_GUIDE  = 6u,
    ED_BIND_PAUSE       = 7u,
    ED_BIND_MAP         = 8u,
    ED_BIND_MAGNET      = 9u,
    ED_BIND_VFX_TOGGLE  = 10u,
    ED_BIND_GOD_MODE    = 11u,
    ED_BIND_ARMY_CLASH  = 12u,
    ED_BIND_ARROW_1     = 13u,
    ED_BIND_ARROW_2     = 14u,
    ED_BIND_ARROW_3     = 15u,
    ED_BIND_ARROW_4     = 16u,
    ED_BIND_ARROW_5     = 17u,
    ED_BIND_ARROW_6     = 18u,
    ED_BIND_COUNT       = 19u
} EdBindAction;

/* Return bitmask from ed_settings_draw_modal / ed_settings_draw_panel */
enum : uint32_t {
    ED_SET_ACT_NONE        = 0u,
    ED_SET_ACT_CHANGED     = 1u << 0,
    ED_SET_ACT_GRAPHICS    = 1u << 1,
    ED_SET_ACT_RES_CHANGED = 1u << 2,
    ED_SET_ACT_CONTROLS    = 1u << 3,
    ED_SET_ACT_AUDIO       = 1u << 4,
    ED_SET_ACT_EDITOR      = 1u << 5,
    ED_SET_ACT_KEYBINDS    = 1u << 6,
    ED_SET_ACT_SAVED       = 1u << 7,
    ED_SET_ACT_RELOADED    = 1u << 8,
    ED_SET_ACT_RESET       = 1u << 9,
    ED_SET_ACT_CLOSED      = 1u << 10
};

typedef struct EdSettings {
    uint32_t        schema;

    /* Graphics */
    EdQualityPreset quality;
    EdInternalRes   internal_res;
    bool            gtao;
    bool            volumetric_sun;
    bool            bloom;
    bool            vfx;
    bool            budget_q_lock;
    bool            vsync;
    float           budget_q;          /* [0.25, 1.0] used when budget_q_lock is true */

    /* Controls */
    uint32_t        difficulty;        /* 0=Story, 1=Watcher (default), 2=Eclipse */
    float           mouse_sens;        /* [0.2, 3.0] */
    float           base_fov_deg;      /* [55.0, 95.0] */
    float           head_bob_scale;    /* [0.0, 1.5] */
    float           screen_shake_scale;/* [0.0, 1.5] */
    bool            invert_y;
    bool            weakpoint_magnetism;
    bool            head_bob;
    bool            screen_shake;
    EdPopupMode     damage_popups;
    uint8_t         pad_ctrl0, pad_ctrl1, pad_ctrl2;

    /* Audio (matches BowAudioMix defaults; clamped [0.0, 2.0], UI slider 0..100%) */
    float           audio_master;
    float           audio_sfx;
    float           audio_music;
    float           audio_ambience;
    float           audio_reverb;
    bool            audio_muted;
    uint8_t         pad_aud0, pad_aud1, pad_aud2;

    /* Editor */
    float           ui_scale;          /* [0.85, 1.25] */
    float           grid_snap_m;       /* [0.1, 16.0] (presets: 0.25, 0.5, 1, 2, 4) */
    int32_t         auto_save_sec;     /* [30, 600] */
    bool            auto_save;
    bool            shader_hot_reload;
    bool            grid_snap;
    uint8_t         pad_ed0;

    /* Keybinds (macOS Carbon virtual keycodes, ED_KEY_*) */
    uint16_t        keybinds[ED_BIND_COUNT];
    uint16_t        pad_kb;
} EdSettings;

/* Optional live display / runtime telemetry shown in the Graphics tab. */
typedef struct EdSettingsDisplayInfo {
    uint32_t    native_w;      /* backing px (0 -> auto-query NSScreen) */
    uint32_t    native_h;
    uint32_t    active_w;      /* current internal render target px */
    uint32_t    active_h;
    uint32_t    max_hz;        /* 0 -> auto-query NSScreen.maximumFramesPerSecond */
    float       dpr;           /* 0 -> ed_ui_get_dpr() */
    float       live_fps;      /* 0 -> hidden */
    float       live_gpu_ms;   /* 0 -> hidden */
    float       live_budget_q; /* <0 or 0 -> hidden */
    const char *gpu_name;      /* nullable */
} EdSettingsDisplayInfo;

typedef void (*EdSettingsApplyFn)(const EdSettings *s, uint32_t act_mask, void *user);

typedef struct EdSettingsState {
    EdSettings        cur;
    EdSettings        saved;           /* snapshot of last loaded/saved values */
    EdSettingsTab     active_tab;
    int8_t            rebinding_idx;   /* -1 = idle, 0..ED_BIND_COUNT-1 = listening */
    bool              dirty;
    bool              auto_persist;    /* if true, save atomically on modal close / commit */
    bool              status_is_err;
    uint8_t           pad0, pad1, pad2;

    EdSettingsApplyFn on_apply;
    void             *apply_user;

    char              file_path[ED_SETTINGS_PATH_MAX];
    char              status[ED_SETTINGS_STATUS_MAX];
} EdSettingsState;

/* Defaults, presets, validation & helpers */
void        ed_settings_defaults(EdSettings *s);
void        ed_settings_default_keybinds(EdSettings *s);
void        ed_settings_sanitize(EdSettings *s);
void        ed_settings_apply_preset(EdSettings *s, EdQualityPreset preset);
EdQualityPreset ed_settings_detect_preset(const EdSettings *s);
void        ed_settings_resolve_res(EdInternalRes res, uint32_t native_w, uint32_t native_h,
                                    uint32_t *out_w, uint32_t *out_h);
float       ed_settings_effective_gain(const EdSettings *s, float bus_gain);
uint32_t    ed_settings_pack_save_bits(const EdSettings *s, uint32_t existing_bits);
void        ed_settings_apply_save_bits(EdSettings *s, uint32_t bits);
const char *ed_settings_key_name(uint16_t keycode);
const char *ed_settings_bind_label(EdBindAction act);

/* Persistence (NULL/empty path -> ~/Library/Application Support/bow/settings.json) */
bool ed_settings_default_path(char *out, size_t cap);
void ed_settings_state_init(EdSettingsState *st, const char *path_or_null, bool load_now);
void ed_settings_set_apply_cb(EdSettingsState *st, EdSettingsApplyFn fn, void *user);
bool ed_settings_load(EdSettingsState *st, const char *path_or_null);
bool ed_settings_save(EdSettingsState *st, const char *path_or_null);
void ed_settings_revert(EdSettingsState *st);
void ed_settings_reset_tab(EdSettingsState *st, EdSettingsTab tab);
void ed_settings_reset_all(EdSettingsState *st);

/* Live keybind registry & close-time dirty flush (used by ed_core) */
struct EdKeybindsState;
const struct EdKeybindsState *ed_settings_get_keybinds(void);
bool                          ed_settings_is_rebinding(const EdSettingsState *st);
bool                          ed_settings_flush_dirty(EdSettingsState *st);

/* UI (call inside an active ed_ui_begin/end frame) */
uint32_t ed_settings_draw_panel(EdSettingsState *st, EdRect r,
                                const EdSettingsDisplayInfo *disp);
uint32_t ed_settings_draw_modal(EdSettingsState *st, bool *open,
                                const EdSettingsDisplayInfo *disp);

#ifdef __cplusplus
}
#endif

#endif /* BOW_ED_SETTINGS_H */