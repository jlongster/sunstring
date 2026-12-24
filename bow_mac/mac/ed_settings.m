/*
 * bow — Persistent Game, Graphics, Audio, Editor & Keybind Settings (`ed_settings.m`)
 *
 * Compiles cleanly under:
 *   clang -std=c23 -fobjc-arc -O3 -Wall -Wextra -Werror -I bow_mac/mac
 */

#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>

#include "ed_settings.h"
#include "ed_keybinds.h"

#include <errno.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

/* -------------------------------------------------------------------------- */
/* 1. Static Labels & Keybind Table                                           */
/* -------------------------------------------------------------------------- */

static const char *const k_tab_labels[ED_SET_TAB_COUNT] = {
    "Graphics", "Controls", "Audio", "Editor", "Keybinds"
};

static const char *const k_qual_labels[ED_QUAL_COUNT] = {
    "Performance 120Hz", "Balanced", "Ultra", "Custom"
};

static const char *const k_qual_keys[ED_QUAL_COUNT] = {
    "performance_120", "balanced", "ultra", "custom"
};

static const char *const k_res_labels[ED_RES_COUNT] = {
    "720p (1280×720)", "1080p (1920×1080)", "1440p (2560×1440)", "Native Retina"
};

static const char *const k_res_keys[ED_RES_COUNT] = {
    "720p", "1080p", "1440p", "native"
};

static const char *const k_popup_labels[ED_POPUP_COUNT] = {
    "Crits Only", "All Damage", "Off"
};

static const char *const k_popup_keys[ED_POPUP_COUNT] = {
    "crits", "all", "off"
};

static const char *const k_diff_labels[ED_DIFF_COUNT] = {
    "Story", "Watcher", "Eclipse"
};

static const char *const k_diff_keys[ED_DIFF_COUNT] = {
    "story", "watcher", "eclipse"
};

static const float k_snap_steps[5] = { 0.25f, 0.5f, 1.0f, 2.0f, 4.0f };
static const char *const k_snap_labels[5] = { "0.25 m", "0.5 m", "1.0 m", "2.0 m", "4.0 m" };

typedef struct BindMeta {
    const char *json_key;
    const char *label;
    uint16_t    def_key;
    uint16_t    pad;
} BindMeta;

static const BindMeta k_bind_meta[ED_BIND_COUNT] = {
    [ED_BIND_MOVE_FWD]   = { "move_fwd",   "Move Forward",        ED_KEY_W,     0 },
    [ED_BIND_MOVE_BACK]  = { "move_back",  "Move Backward",       ED_KEY_S,     0 },
    [ED_BIND_MOVE_LEFT]  = { "move_left",  "Strafe Left",         ED_KEY_A,     0 },
    [ED_BIND_MOVE_RIGHT] = { "move_right", "Strafe Right",        ED_KEY_D,     0 },
    [ED_BIND_JUMP]       = { "jump",       "Jump / Ascend",       ED_KEY_SPACE, 0 },
    [ED_BIND_DASH]       = { "dash",       "Gale-Dash",           ED_KEY_Q,     0 },
    [ED_BIND_WIND_GUIDE] = { "wind_guide", "Guiding Wind",        ED_KEY_Z,     0 },
    [ED_BIND_PAUSE]      = { "pause",      "Pause",                    ED_KEY_ESC, 0 },
    [ED_BIND_MAP]        = { "map",        "Tactical Map",             ED_KEY_M,   0 },
    [ED_BIND_MAGNET]     = { "magnet",     "Weakpoint Magnetism (⇧M)", ED_KEY_M,   0 },
    [ED_BIND_VFX_TOGGLE] = { "vfx_toggle", "Toggle VFX",          ED_KEY_V,     0 },
    [ED_BIND_GOD_MODE]   = { "god_mode",   "God Mode Free-Fly",   ED_KEY_G,     0 },
    [ED_BIND_ARMY_CLASH] = { "army_clash", "Dawn vs Rift Clash",  ED_KEY_K,     0 },
    [ED_BIND_ARROW_1]    = { "arrow_1",    "Arrow 1: Starlight",  ED_KEY_1,     0 },
    [ED_BIND_ARROW_2]    = { "arrow_2",    "Arrow 2: Solar",      ED_KEY_2,     0 },
    [ED_BIND_ARROW_3]    = { "arrow_3",    "Arrow 3: Vortex",     ED_KEY_3,     0 },
    [ED_BIND_ARROW_4]    = { "arrow_4",    "Arrow 4: Gale",       ED_KEY_4,     0 },
    [ED_BIND_ARROW_5]    = { "arrow_5",    "Arrow 5: Storm Arc",  ED_KEY_5,     0 },
    [ED_BIND_ARROW_6]    = { "arrow_6",    "Arrow 6: Astral-Rime",ED_KEY_6,     0 },
};

/* -------------------------------------------------------------------------- */
/* 2. Small Helpers                                                           */
/* -------------------------------------------------------------------------- */

static inline float st_clampf(float v, float lo, float hi, float def) {
    if (!isfinite(v)) return def;
    return v < lo ? lo : (v > hi ? hi : v);
}

static inline int32_t st_clampi(int32_t v, int32_t lo, int32_t hi) {
    return v < lo ? lo : (v > hi ? hi : v);
}

static void st_set_status(EdSettingsState *st, bool is_err, const char *msg) {
    if (!st) return;
    st->status_is_err = is_err;
    snprintf(st->status, sizeof(st->status), "%s", msg ? msg : "");
}

static bool st_equal(const EdSettings *a, const EdSettings *b) {
    return memcmp(a, b, sizeof(EdSettings)) == 0;
}

static void st_update_dirty(EdSettingsState *st) {
    st->dirty = !st_equal(&st->cur, &st->saved);
}

static float st_num_f(NSDictionary *d, NSString *key, float fallback) {
    id v = d[key];
    if ([v isKindOfClass:[NSNumber class]]) {
        float f = [(NSNumber *)v floatValue];
        return isfinite(f) ? f : fallback;
    }
    return fallback;
}

static int32_t st_num_i(NSDictionary *d, NSString *key, int32_t fallback) {
    id v = d[key];
    if ([v isKindOfClass:[NSNumber class]]) {
        return [(NSNumber *)v intValue];
    }
    return fallback;
}

static bool st_num_b(NSDictionary *d, NSString *key, bool fallback) {
    id v = d[key];
    if ([v isKindOfClass:[NSNumber class]]) {
        return [(NSNumber *)v boolValue];
    }
    return fallback;
}

static int st_enum_lookup(NSDictionary *d, NSString *key, const char *const *names,
                          int count, int fallback) {
    id v = d[key];
    if ([v isKindOfClass:[NSString class]]) {
        const char *cs = [(NSString *)v UTF8String];
        if (cs) {
            for (int i = 0; i < count; ++i) {
                if (strcmp(cs, names[i]) == 0) return i;
            }
        }
    } else if ([v isKindOfClass:[NSNumber class]]) {
        int iv = [(NSNumber *)v intValue];
        if (iv >= 0 && iv < count) return iv;
    }
    return fallback;
}

static bool st_write_atomic(const char *path, const void *bytes, size_t len,
                            char *err, size_t err_cap) {
    if (!path || path[0] == '\0' || (!bytes && len > 0u)) {
        snprintf(err, err_cap, "invalid path or buffer");
        return false;
    }
    char tmp[ED_SETTINGS_PATH_MAX + 32];
    int n = snprintf(tmp, sizeof(tmp), "%s.tmp.XXXXXX", path);
    if (n <= 0 || (size_t)n >= sizeof(tmp)) {
        snprintf(err, err_cap, "path too long");
        return false;
    }
    int fd = mkstemp(tmp);
    if (fd < 0) {
        snprintf(err, err_cap, "mkstemp: %s", strerror(errno));
        return false;
    }
    const uint8_t *p = (const uint8_t *)bytes;
    size_t rem = len;
    while (rem > 0u) {
        ssize_t w = write(fd, p, rem);
        if (w < 0) {
            if (errno == EINTR) continue;
            int e = errno;
            close(fd);
            unlink(tmp);
            snprintf(err, err_cap, "write: %s", strerror(e));
            return false;
        }
        p += (size_t)w;
        rem -= (size_t)w;
    }
    if (fsync(fd) != 0) {
        int e = errno;
        close(fd);
        unlink(tmp);
        snprintf(err, err_cap, "fsync: %s", strerror(e));
        return false;
    }
    if (close(fd) != 0) {
        int e = errno;
        unlink(tmp);
        snprintf(err, err_cap, "close: %s", strerror(e));
        return false;
    }
    if (rename(tmp, path) != 0) {
        int e = errno;
        unlink(tmp);
        snprintf(err, err_cap, "rename: %s", strerror(e));
        return false;
    }
    return true;
}

/* -------------------------------------------------------------------------- */
/* 3. Defaults, Presets, Sanitization & Helpers                               */
/* -------------------------------------------------------------------------- */

void ed_settings_default_keybinds(EdSettings *s) {
    if (!s) return;
    for (uint32_t i = 0u; i < ED_BIND_COUNT; ++i) {
        s->keybinds[i] = k_bind_meta[i].def_key;
    }
    s->pad_kb = 0u;
}

void ed_settings_apply_preset(EdSettings *s, EdQualityPreset preset) {
    if (!s) return;
    switch (preset) {
        case ED_QUAL_PERF_120:
            s->quality        = ED_QUAL_PERF_120;
            s->internal_res   = ED_RES_1080P;
            s->gtao           = false;
            s->volumetric_sun = false;
            s->bloom          = true;
            s->vfx            = true;
            s->budget_q_lock  = true;
            s->budget_q       = 0.65f;
            break;
        case ED_QUAL_BALANCED:
            s->quality        = ED_QUAL_BALANCED;
            s->internal_res   = ED_RES_1080P;
            s->gtao           = true;
            s->volumetric_sun = true;
            s->bloom          = true;
            s->vfx            = true;
            s->budget_q_lock  = false;
            s->budget_q       = 0.85f;
            break;
        case ED_QUAL_ULTRA:
            s->quality        = ED_QUAL_ULTRA;
            s->internal_res   = ED_RES_NATIVE;
            s->gtao           = true;
            s->volumetric_sun = true;
            s->bloom          = true;
            s->vfx            = true;
            s->budget_q_lock  = true;
            s->budget_q       = 1.0f;
            break;
        case ED_QUAL_CUSTOM:
        case ED_QUAL_COUNT:
            s->quality = ED_QUAL_CUSTOM;
            break;
    }
}

EdQualityPreset ed_settings_detect_preset(const EdSettings *s) {
    if (!s) return ED_QUAL_BALANCED;
    for (uint32_t i = 0u; i < 3u; ++i) {
        EdSettings ref;
        memset(&ref, 0, sizeof(ref));
        ed_settings_apply_preset(&ref, (EdQualityPreset)i);
        if (s->internal_res   == ref.internal_res &&
            s->gtao           == ref.gtao &&
            s->volumetric_sun == ref.volumetric_sun &&
            s->bloom          == ref.bloom &&
            s->vfx            == ref.vfx &&
            s->budget_q_lock  == ref.budget_q_lock &&
            (!s->budget_q_lock || fabsf(s->budget_q - ref.budget_q) < 0.01f)) {
            return (EdQualityPreset)i;
        }
    }
    return ED_QUAL_CUSTOM;
}

void ed_settings_defaults(EdSettings *s) {
    if (!s) return;
    memset(s, 0, sizeof(*s));
    s->schema = ED_SETTINGS_SCHEMA;

    /* Graphics */
    ed_settings_apply_preset(s, ED_QUAL_BALANCED);
    s->vsync = true;

    /* Controls */
    s->difficulty          = ED_DIFF_WATCHER;
    s->mouse_sens          = 1.0f;
    s->base_fov_deg        = 72.0f;
    s->head_bob_scale      = 1.0f;
    s->screen_shake_scale  = 1.0f;
    s->invert_y            = false;
    s->weakpoint_magnetism = true;
    s->head_bob            = true;
    s->screen_shake        = true;
    s->damage_popups       = ED_POPUP_CRITS;

    /* Audio (matches BowAudioMix defaults in audio_mac.h) */
    s->audio_master   = 0.85f;
    s->audio_sfx      = 0.90f;
    s->audio_music    = 0.85f;
    s->audio_ambience = 0.75f;
    s->audio_reverb   = 0.85f;
    s->audio_muted    = false;

    /* Editor */
    s->ui_scale          = 1.0f;
    s->grid_snap_m       = 1.0f;
    s->auto_save_sec     = 120;
    s->auto_save         = true;
    s->shader_hot_reload = true;
    s->grid_snap         = true;

    ed_settings_default_keybinds(s);
}

void ed_settings_sanitize(EdSettings *s) {
    if (!s) return;
    s->schema = ED_SETTINGS_SCHEMA;
    if ((uint32_t)s->quality >= ED_QUAL_COUNT) s->quality = ED_QUAL_BALANCED;
    if ((uint32_t)s->internal_res >= ED_RES_COUNT) s->internal_res = ED_RES_1080P;
    if (s->difficulty >= ED_DIFF_COUNT) s->difficulty = ED_DIFF_WATCHER;
    if ((uint32_t)s->damage_popups >= ED_POPUP_COUNT) s->damage_popups = ED_POPUP_CRITS;

    s->budget_q           = st_clampf(s->budget_q, ED_SET_BUDGET_Q_MIN, ED_SET_BUDGET_Q_MAX, 0.85f);
    s->mouse_sens         = st_clampf(s->mouse_sens, ED_SET_SENS_MIN, ED_SET_SENS_MAX, 1.0f);
    s->base_fov_deg       = st_clampf(s->base_fov_deg, ED_SET_FOV_MIN, ED_SET_FOV_MAX, 72.0f);
    s->head_bob_scale     = st_clampf(s->head_bob_scale, 0.0f, 1.5f, 1.0f);
    s->screen_shake_scale = st_clampf(s->screen_shake_scale, 0.0f, 1.5f, 1.0f);

    s->audio_master   = st_clampf(s->audio_master,   0.0f, 2.0f, 0.85f);
    s->audio_sfx      = st_clampf(s->audio_sfx,      0.0f, 2.0f, 0.90f);
    s->audio_music    = st_clampf(s->audio_music,    0.0f, 2.0f, 0.85f);
    s->audio_ambience = st_clampf(s->audio_ambience, 0.0f, 2.0f, 0.75f);
    s->audio_reverb   = st_clampf(s->audio_reverb,   0.0f, 2.0f, 0.85f);

    s->ui_scale      = st_clampf(s->ui_scale, ED_SET_UI_SCALE_MIN, ED_SET_UI_SCALE_MAX, 1.0f);
    s->grid_snap_m   = st_clampf(s->grid_snap_m, 0.1f, 16.0f, 1.0f);
    s->auto_save_sec = st_clampi(s->auto_save_sec, 30, 600);

    for (uint32_t i = 0u; i < ED_BIND_COUNT; ++i) {
        if (s->keybinds[i] > 0x7Fu) s->keybinds[i] = k_bind_meta[i].def_key;
    }
    s->pad_ctrl0 = s->pad_ctrl1 = s->pad_ctrl2 = 0u;
    s->pad_aud0  = s->pad_aud1  = s->pad_aud2  = 0u;
    s->pad_ed0   = 0u;
    s->pad_kb    = 0u;
}

void ed_settings_resolve_res(EdInternalRes res, uint32_t native_w, uint32_t native_h,
                             uint32_t *out_w, uint32_t *out_h) {
    uint32_t w = 1920u, h = 1080u;
    switch (res) {
        case ED_RES_720P:  w = 1280u; h = 720u;  break;
        case ED_RES_1080P: w = 1920u; h = 1080u; break;
        case ED_RES_1440P: w = 2560u; h = 1440u; break;
        case ED_RES_NATIVE:
            w = (native_w > 0u) ? native_w : 1920u;
            h = (native_h > 0u) ? native_h : 1080u;
            break;
        case ED_RES_COUNT:
            break;
    }
    if (out_w) *out_w = w;
    if (out_h) *out_h = h;
}

float ed_settings_effective_gain(const EdSettings *s, float bus_gain) {
    if (!s || s->audio_muted) return 0.0f;
    return st_clampf(bus_gain, 0.0f, 2.0f, 0.0f);
}

uint32_t ed_settings_pack_save_bits(const EdSettings *s, uint32_t existing_bits) {
    if (!s) return existing_bits;
    uint32_t b = existing_bits;
    b &= ~(SAVE_SET_MUTE | SAVE_SET_MAGNET |
           (SAVE_SET_POPUP_MASK << SAVE_SET_POPUP_SHIFT) |
           (SAVE_SET_QUALITY_MASK << SAVE_SET_QUALITY_SHIFT));
    if (s->audio_muted) b |= SAVE_SET_MUTE;
    if (s->weakpoint_magnetism) b |= SAVE_SET_MAGNET;
    b |= (((uint32_t)s->damage_popups & SAVE_SET_POPUP_MASK) << SAVE_SET_POPUP_SHIFT);
    uint32_t q = (s->quality <= ED_QUAL_ULTRA) ? (uint32_t)s->quality : 1u;
    b |= ((q & SAVE_SET_QUALITY_MASK) << SAVE_SET_QUALITY_SHIFT);
    return b;
}

void ed_settings_apply_save_bits(EdSettings *s, uint32_t bits) {
    if (!s) return;
    s->audio_muted = (bits & SAVE_SET_MUTE) != 0u;
    s->weakpoint_magnetism = (bits & SAVE_SET_MAGNET) != 0u;
    uint32_t pm = (bits >> SAVE_SET_POPUP_SHIFT) & SAVE_SET_POPUP_MASK;
    if (pm < ED_POPUP_COUNT) s->damage_popups = (EdPopupMode)pm;
    uint32_t q = (bits >> SAVE_SET_QUALITY_SHIFT) & SAVE_SET_QUALITY_MASK;
    if (q <= ED_QUAL_ULTRA) ed_settings_apply_preset(s, (EdQualityPreset)q);
}

const char *ed_settings_bind_label(EdBindAction act) {
    if ((uint32_t)act >= ED_BIND_COUNT) return "Unknown";
    return k_bind_meta[act].label;
}

const char *ed_settings_key_name(uint16_t k) {
    switch (k) {
        case ED_KEY_A: return "A"; case ED_KEY_B: return "B"; case ED_KEY_C: return "C";
        case ED_KEY_D: return "D"; case ED_KEY_E: return "E"; case ED_KEY_F: return "F";
        case ED_KEY_G: return "G"; case ED_KEY_H: return "H"; case ED_KEY_I: return "I";
        case ED_KEY_J: return "J"; case ED_KEY_K: return "K"; case ED_KEY_L: return "L";
        case ED_KEY_M: return "M"; case ED_KEY_N: return "N"; case ED_KEY_O: return "O";
        case ED_KEY_P: return "P"; case ED_KEY_Q: return "Q"; case ED_KEY_R: return "R";
        case ED_KEY_S: return "S"; case ED_KEY_T: return "T"; case ED_KEY_U: return "U";
        case ED_KEY_V: return "V"; case ED_KEY_W: return "W"; case ED_KEY_X: return "X";
        case ED_KEY_Y: return "Y"; case ED_KEY_Z: return "Z";
        case ED_KEY_0: return "0"; case ED_KEY_1: return "1"; case ED_KEY_2: return "2";
        case ED_KEY_3: return "3"; case ED_KEY_4: return "4"; case ED_KEY_5: return "5";
        case ED_KEY_6: return "6"; case ED_KEY_7: return "7"; case ED_KEY_8: return "8";
        case ED_KEY_9: return "9";
        case ED_KEY_SPACE:     return "Space";
        case ED_KEY_TAB:       return "Tab";
        case ED_KEY_RETURN:    return "Return";
        case ED_KEY_ESC:       return "Esc";
        case ED_KEY_BACKSPACE: return "Backspace";
        case ED_KEY_DELETE:    return "Delete";
        case ED_KEY_MINUS:     return "-";
        case ED_KEY_EQUAL:     return "=";
        case ED_KEY_LBRACKET:  return "[";
        case ED_KEY_RBRACKET:  return "]";
        case ED_KEY_BACKSLASH: return "\\";
        case ED_KEY_COMMA:     return ",";
        case ED_KEY_PERIOD:    return ".";
        case ED_KEY_SLASH:     return "/";
        case ED_KEY_GRAVE:     return "`";
        case ED_KEY_LEFT:      return "Left";
        case ED_KEY_RIGHT:     return "Right";
        case ED_KEY_UP:        return "Up";
        case ED_KEY_DOWN:      return "Down";
        case ED_KEY_F1: return "F1"; case ED_KEY_F2: return "F2";
        case ED_KEY_F3: return "F3"; case ED_KEY_F4: return "F4";
        case ED_KEY_F5: return "F5"; case ED_KEY_F6: return "F6";
        case ED_KEY_F7: return "F7"; case ED_KEY_F8: return "F8";
        default: return "Key";
    }
}

/* -------------------------------------------------------------------------- */
/* 4. Persistence (~/Library/Application Support/bow/settings.json)           */
/* -------------------------------------------------------------------------- */

bool ed_settings_default_path(char *out, size_t cap) {
    if (!out || cap == 0u) return false;
    out[0] = '\0';
    @autoreleasepool {
        NSArray<NSString *> *dirs =
            NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory,
                                                NSUserDomainMask, YES);
        NSString *base = (dirs.count > 0)
            ? dirs.firstObject
            : [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support"];
        NSString *full = [[base stringByAppendingPathComponent:@"bow"]
                          stringByAppendingPathComponent:@"settings.json"];
        const char *cs = full.fileSystemRepresentation;
        if (!cs || strlen(cs) >= cap) return false;
        snprintf(out, cap, "%s", cs);
        return true;
    }
}

static const char *st_resolve_path(EdSettingsState *st, const char *path_or_null,
                                   char *scratch, size_t cap) {
    if (path_or_null && path_or_null[0] != '\0') return path_or_null;
    if (st && st->file_path[0] != '\0') return st->file_path;
    if (ed_settings_default_path(scratch, cap)) return scratch;
    return NULL;
}

static EdKeybindsState g_kb;
static bool            g_kb_inited = false;

static void st_ensure_keybinds(const EdSettingsState *st, bool load_now) {
    bool ap = st ? st->auto_persist : false;
    if (!g_kb_inited) {
        ed_keybinds_init(&g_kb, NULL, load_now, ap);
        g_kb_inited = true;
    } else {
        g_kb.auto_persist = ap;
    }
}

const struct EdKeybindsState *ed_settings_get_keybinds(void) {
    if (!g_kb_inited) {
        st_ensure_keybinds(NULL, false);
    }
    return &g_kb;
}

bool ed_settings_is_rebinding(const EdSettingsState *st) {
    return (st && st->rebinding_idx >= 0) ||
           (g_kb_inited && ed_keybinds_is_rebinding(&g_kb));
}

bool ed_settings_flush_dirty(EdSettingsState *st) {
    if (!st) return false;
    bool saved = false;
    st->rebinding_idx = -1;
    if (g_kb_inited) {
        ed_keybinds_cancel_rebind(&g_kb);
        g_kb.auto_persist = st->auto_persist;
        if (st->auto_persist && g_kb.dirty && ed_keybinds_save(&g_kb, NULL)) {
            saved = true;
        }
    }
    if (st->auto_persist && st->dirty && ed_settings_save(st, NULL)) {
        saved = true;
    }
    return saved;
}

void ed_settings_state_init(EdSettingsState *st, const char *path_or_null, bool load_now) {
    if (!st) return;
    memset(st, 0, sizeof(*st));
    ed_settings_defaults(&st->cur);
    st->saved         = st->cur;
    st->active_tab    = ED_SET_TAB_GRAPHICS;
    st->rebinding_idx = -1;
    st->auto_persist  = false;

    if (path_or_null && path_or_null[0] != '\0') {
        snprintf(st->file_path, sizeof(st->file_path), "%s", path_or_null);
    } else {
        (void)ed_settings_default_path(st->file_path, sizeof(st->file_path));
    }

    if (load_now) {
        (void)ed_settings_load(st, NULL);
    }
    st_ensure_keybinds(st, load_now);
}

void ed_settings_set_apply_cb(EdSettingsState *st, EdSettingsApplyFn fn, void *user) {
    if (!st) return;
    st->on_apply   = fn;
    st->apply_user = user;
}

bool ed_settings_load(EdSettingsState *st, const char *path_or_null) {
    if (!st) return false;
    char scratch[ED_SETTINGS_PATH_MAX];
    const char *src = st_resolve_path(st, path_or_null, scratch, sizeof(scratch));
    if (!src) {
        st_set_status(st, true, "Could not resolve settings path");
        return false;
    }

    @autoreleasepool {
        NSString *nsPath = [[NSString stringWithUTF8String:src] stringByExpandingTildeInPath];
        if (!nsPath || ![[NSFileManager defaultManager] fileExistsAtPath:nsPath]) {
            ed_settings_defaults(&st->cur);
            st->saved = st->cur;
            st->dirty = false;
            st_set_status(st, false, "Using defaults");
            return false;
        }

        NSError *err = nil;
        NSData *data = [NSData dataWithContentsOfFile:nsPath options:0 error:&err];
        if (!data) {
            st_set_status(st, true, "Failed to read settings.json");
            return false;
        }
        id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&err];
        if (![obj isKindOfClass:[NSDictionary class]]) {
            st_set_status(st, true, "Malformed settings.json");
            return false;
        }

        NSDictionary *root = (NSDictionary *)obj;
        EdSettings s;
        ed_settings_defaults(&s);

        NSDictionary *gfx = [root[@"graphics"] isKindOfClass:[NSDictionary class]] ? root[@"graphics"] : nil;
        if (gfx) {
            s.quality        = (EdQualityPreset)st_enum_lookup(gfx, @"quality", k_qual_keys, ED_QUAL_COUNT, s.quality);
            s.internal_res   = (EdInternalRes)st_enum_lookup(gfx, @"internal_res", k_res_keys, ED_RES_COUNT, s.internal_res);
            s.gtao           = st_num_b(gfx, @"gtao", s.gtao);
            s.volumetric_sun = st_num_b(gfx, @"volumetric_sun", s.volumetric_sun);
            s.bloom          = st_num_b(gfx, @"bloom", s.bloom);
            s.vfx            = st_num_b(gfx, @"vfx", s.vfx);
            s.budget_q_lock  = st_num_b(gfx, @"budget_q_lock", s.budget_q_lock);
            s.budget_q       = st_num_f(gfx, @"budget_q", s.budget_q);
            s.vsync          = st_num_b(gfx, @"vsync", s.vsync);
        }

        NSDictionary *ctrl = [root[@"controls"] isKindOfClass:[NSDictionary class]] ? root[@"controls"] : nil;
        if (ctrl) {
            s.difficulty          = (uint32_t)st_enum_lookup(ctrl, @"difficulty", k_diff_keys,
                                                             (int)ED_DIFF_COUNT, (int)ED_DIFF_WATCHER);
            s.mouse_sens          = st_num_f(ctrl, @"mouse_sens", s.mouse_sens);
            s.invert_y            = st_num_b(ctrl, @"invert_y", s.invert_y);
            s.base_fov_deg        = st_num_f(ctrl, @"base_fov_deg", s.base_fov_deg);
            s.weakpoint_magnetism = st_num_b(ctrl, @"weakpoint_magnetism", s.weakpoint_magnetism);
            s.head_bob            = st_num_b(ctrl, @"head_bob", s.head_bob);
            s.head_bob_scale      = st_num_f(ctrl, @"head_bob_scale", s.head_bob_scale);
            s.screen_shake        = st_num_b(ctrl, @"screen_shake", s.screen_shake);
            s.screen_shake_scale  = st_num_f(ctrl, @"screen_shake_scale", s.screen_shake_scale);
            s.damage_popups       = (EdPopupMode)st_enum_lookup(ctrl, @"damage_popups", k_popup_keys,
                                                                ED_POPUP_COUNT, s.damage_popups);
        }

        NSDictionary *aud = [root[@"audio"] isKindOfClass:[NSDictionary class]] ? root[@"audio"] : nil;
        if (aud) {
            s.audio_master   = st_num_f(aud, @"master", s.audio_master);
            s.audio_sfx      = st_num_f(aud, @"sfx", s.audio_sfx);
            s.audio_music    = st_num_f(aud, @"music", s.audio_music);
            s.audio_ambience = st_num_f(aud, @"ambience", s.audio_ambience);
            s.audio_reverb   = st_num_f(aud, @"reverb", s.audio_reverb);
            s.audio_muted    = st_num_b(aud, @"muted", s.audio_muted);
        }

        NSDictionary *ed = [root[@"editor"] isKindOfClass:[NSDictionary class]] ? root[@"editor"] : nil;
        if (ed) {
            s.ui_scale          = st_num_f(ed, @"ui_scale", s.ui_scale);
            s.auto_save         = st_num_b(ed, @"auto_save", s.auto_save);
            s.auto_save_sec     = st_num_i(ed, @"auto_save_sec", s.auto_save_sec);
            s.shader_hot_reload = st_num_b(ed, @"shader_hot_reload", s.shader_hot_reload);
            s.grid_snap         = st_num_b(ed, @"grid_snap", s.grid_snap);
            s.grid_snap_m       = st_num_f(ed, @"grid_snap_m", s.grid_snap_m);
        }

        NSDictionary *kb = [root[@"keybinds"] isKindOfClass:[NSDictionary class]] ? root[@"keybinds"] : nil;
        if (kb) {
            for (uint32_t i = 0u; i < ED_BIND_COUNT; ++i) {
                NSString *k = [NSString stringWithUTF8String:k_bind_meta[i].json_key];
                int32_t code = st_num_i(kb, k, (int32_t)s.keybinds[i]);
                if (code >= 0 && code <= 0x7F) s.keybinds[i] = (uint16_t)code;
            }
        }

        ed_settings_sanitize(&s);
        st->cur   = s;
        st->saved = s;
        st->dirty = false;
        snprintf(st->file_path, sizeof(st->file_path), "%s", nsPath.fileSystemRepresentation);
        st_set_status(st, false, "Loaded settings.json");
        return true;
    }
}

bool ed_settings_save(EdSettingsState *st, const char *path_or_null) {
    if (!st) return false;
    ed_settings_sanitize(&st->cur);

    char scratch[ED_SETTINGS_PATH_MAX];
    const char *dst = st_resolve_path(st, path_or_null, scratch, sizeof(scratch));
    if (!dst) {
        st_set_status(st, true, "Could not resolve settings path");
        return false;
    }

    @autoreleasepool {
        NSString *nsPath = [[NSString stringWithUTF8String:dst] stringByExpandingTildeInPath];
        NSString *dir = [nsPath stringByDeletingLastPathComponent];
        NSError *err = nil;
        if (dir.length > 0 &&
            ![[NSFileManager defaultManager] createDirectoryAtPath:dir
                                       withIntermediateDirectories:YES
                                                        attributes:nil
                                                             error:&err]) {
            char msg[ED_SETTINGS_STATUS_MAX];
            snprintf(msg, sizeof(msg), "mkdir failed: %s",
                     err.localizedDescription.UTF8String ?: "unknown");
            st_set_status(st, true, msg);
            return false;
        }

        const EdSettings *s = &st->cur;
        NSMutableDictionary *kb = [NSMutableDictionary dictionaryWithCapacity:ED_BIND_COUNT];
        for (uint32_t i = 0u; i < ED_BIND_COUNT; ++i) {
            NSString *k = [NSString stringWithUTF8String:k_bind_meta[i].json_key];
            kb[k] = @(s->keybinds[i]);
        }

        NSDictionary *root = @{
            @"schema": @(ED_SETTINGS_SCHEMA),
            @"graphics": @{
                @"quality":        [NSString stringWithUTF8String:k_qual_keys[s->quality]],
                @"internal_res":   [NSString stringWithUTF8String:k_res_keys[s->internal_res]],
                @"gtao":           @(s->gtao),
                @"volumetric_sun": @(s->volumetric_sun),
                @"bloom":          @(s->bloom),
                @"vfx":            @(s->vfx),
                @"budget_q_lock":  @(s->budget_q_lock),
                @"budget_q":       @(s->budget_q),
                @"vsync":          @(s->vsync),
            },
            @"controls": @{
                @"difficulty":          @(s->difficulty),
                @"mouse_sens":          @(s->mouse_sens),
                @"invert_y":            @(s->invert_y),
                @"base_fov_deg":        @(s->base_fov_deg),
                @"weakpoint_magnetism": @(s->weakpoint_magnetism),
                @"head_bob":            @(s->head_bob),
                @"head_bob_scale":      @(s->head_bob_scale),
                @"screen_shake":        @(s->screen_shake),
                @"screen_shake_scale":  @(s->screen_shake_scale),
                @"damage_popups":       [NSString stringWithUTF8String:k_popup_keys[s->damage_popups]],
            },
            @"audio": @{
                @"master":   @(s->audio_master),
                @"sfx":      @(s->audio_sfx),
                @"music":    @(s->audio_music),
                @"ambience": @(s->audio_ambience),
                @"reverb":   @(s->audio_reverb),
                @"muted":    @(s->audio_muted),
            },
            @"editor": @{
                @"ui_scale":          @(s->ui_scale),
                @"auto_save":         @(s->auto_save),
                @"auto_save_sec":     @(s->auto_save_sec),
                @"shader_hot_reload": @(s->shader_hot_reload),
                @"grid_snap":         @(s->grid_snap),
                @"grid_snap_m":       @(s->grid_snap_m),
            },
            @"keybinds": kb,
        };

        NSJSONWritingOptions opts = NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys;
        NSData *json = [NSJSONSerialization dataWithJSONObject:root options:opts error:&err];
        if (!json) {
            st_set_status(st, true, "JSON encode failed");
            return false;
        }
        NSMutableData *out = [json mutableCopy];
        const char nl = '\n';
        [out appendBytes:&nl length:1u];

        char werr[128] = { 0 };
        const char *fs_path = nsPath.fileSystemRepresentation;
        if (!st_write_atomic(fs_path, out.bytes, (size_t)out.length, werr, sizeof(werr))) {
            char msg[ED_SETTINGS_STATUS_MAX];
            snprintf(msg, sizeof(msg), "Save failed: %s", werr);
            st_set_status(st, true, msg);
            return false;
        }

        st->saved = st->cur;
        st->dirty = false;
        snprintf(st->file_path, sizeof(st->file_path), "%s", fs_path);
        st_set_status(st, false, "Saved settings.json");
        return true;
    }
}

void ed_settings_revert(EdSettingsState *st) {
    if (!st) return;
    st->cur = st->saved;
    st->rebinding_idx = -1;
    st->dirty = false;
    if (g_kb_inited) {
        g_kb.auto_persist = st->auto_persist;
        ed_keybinds_revert(&g_kb);
    }
    st_set_status(st, false, "Reverted unsaved changes");
}

void ed_settings_reset_tab(EdSettingsState *st, EdSettingsTab tab) {
    if (!st) return;
    EdSettings def;
    ed_settings_defaults(&def);
    switch (tab) {
        case ED_SET_TAB_GRAPHICS:
            st->cur.quality        = def.quality;
            st->cur.internal_res   = def.internal_res;
            st->cur.gtao           = def.gtao;
            st->cur.volumetric_sun = def.volumetric_sun;
            st->cur.bloom          = def.bloom;
            st->cur.vfx            = def.vfx;
            st->cur.budget_q_lock  = def.budget_q_lock;
            st->cur.budget_q       = def.budget_q;
            st->cur.vsync          = def.vsync;
            break;
        case ED_SET_TAB_CONTROLS:
            st->cur.difficulty          = def.difficulty;
            st->cur.mouse_sens          = def.mouse_sens;
            st->cur.invert_y            = def.invert_y;
            st->cur.base_fov_deg        = def.base_fov_deg;
            st->cur.weakpoint_magnetism = def.weakpoint_magnetism;
            st->cur.head_bob            = def.head_bob;
            st->cur.head_bob_scale      = def.head_bob_scale;
            st->cur.screen_shake        = def.screen_shake;
            st->cur.screen_shake_scale  = def.screen_shake_scale;
            st->cur.damage_popups       = def.damage_popups;
            break;
        case ED_SET_TAB_AUDIO:
            st->cur.audio_master   = def.audio_master;
            st->cur.audio_sfx      = def.audio_sfx;
            st->cur.audio_music    = def.audio_music;
            st->cur.audio_ambience = def.audio_ambience;
            st->cur.audio_reverb   = def.audio_reverb;
            st->cur.audio_muted    = def.audio_muted;
            break;
        case ED_SET_TAB_EDITOR:
            st->cur.ui_scale          = def.ui_scale;
            st->cur.auto_save         = def.auto_save;
            st->cur.auto_save_sec     = def.auto_save_sec;
            st->cur.shader_hot_reload = def.shader_hot_reload;
            st->cur.grid_snap         = def.grid_snap;
            st->cur.grid_snap_m       = def.grid_snap_m;
            break;
        case ED_SET_TAB_KEYBINDS:
            ed_settings_default_keybinds(&st->cur);
            st->rebinding_idx = -1;
            if (g_kb_inited) {
                g_kb.auto_persist = st->auto_persist;
                ed_keybinds_reset_all(&g_kb);
            }
            break;
        case ED_SET_TAB_COUNT:
            break;
    }
    st_update_dirty(st);
    st_set_status(st, false, "Reset tab to defaults");
}

void ed_settings_reset_all(EdSettingsState *st) {
    if (!st) return;
    ed_settings_defaults(&st->cur);
    st->rebinding_idx = -1;
    if (g_kb_inited) {
        g_kb.auto_persist = st->auto_persist;
        ed_keybinds_reset_all(&g_kb);
    }
    st_update_dirty(st);
    st_set_status(st, false, "Reset all settings to defaults");
}

/* -------------------------------------------------------------------------- */
/* 5. Tab UI Renderers                                                        */
/* -------------------------------------------------------------------------- */

static bool st_audio_slider_pct(const char *label, float *gain, float def_gain) {
    float pct = st_clampf(*gain * 100.0f, 0.0f, 100.0f, def_gain * 100.0f);
    uint32_t e = ed_ui_slider_f32(label, &pct, 0.0f, 100.0f, "%.0f%%", def_gain * 100.0f);
    if ((e & ED_EDIT_CHANGED) != 0u) {
        *gain = roundf(pct) * 0.01f;
        return true;
    }
    return false;
}

static uint32_t st_draw_graphics(EdSettings *s, const EdSettingsDisplayInfo *disp) {
    uint32_t act = ED_SET_ACT_NONE;
    EdInternalRes prev_res = s->internal_res;

    /* Query display metadata when caller omits it */
    uint32_t nat_w = disp ? disp->native_w : 0u;
    uint32_t nat_h = disp ? disp->native_h : 0u;
    uint32_t max_hz = disp ? disp->max_hz : 0u;
    float dpr = (disp && disp->dpr > 0.0f) ? disp->dpr : ed_ui_get_dpr();
    if (nat_w == 0u || nat_h == 0u || max_hz == 0u) {
        NSScreen *scr = [NSScreen mainScreen];
        if (scr) {
            CGFloat sc = scr.backingScaleFactor > 0.0 ? scr.backingScaleFactor : 1.0;
            if (nat_w == 0u) nat_w = (uint32_t)llround(scr.frame.size.width * sc);
            if (nat_h == 0u) nat_h = (uint32_t)llround(scr.frame.size.height * sc);
            if (max_hz == 0u) max_hz = (uint32_t)scr.maximumFramesPerSecond;
            if (dpr <= 0.0f) dpr = (float)sc;
        }
    }

    if (ed_ui_section("Quality & Resolution", true)) {
        int q = (int)s->quality;
        if (ed_ui_dropdown("Quality Preset", &q, k_qual_labels, ED_QUAL_COUNT)) {
            ed_settings_apply_preset(s, (EdQualityPreset)q);
            act |= ED_SET_ACT_CHANGED | ED_SET_ACT_GRAPHICS;
        }

        ed_ui_row_begin(3, NULL);
        if (ed_ui_chip("Performance 120Hz", s->quality == ED_QUAL_PERF_120)) {
            ed_settings_apply_preset(s, ED_QUAL_PERF_120);
            act |= ED_SET_ACT_CHANGED | ED_SET_ACT_GRAPHICS;
        }
        if (ed_ui_chip("Balanced", s->quality == ED_QUAL_BALANCED)) {
            ed_settings_apply_preset(s, ED_QUAL_BALANCED);
            act |= ED_SET_ACT_CHANGED | ED_SET_ACT_GRAPHICS;
        }
        if (ed_ui_chip("Ultra", s->quality == ED_QUAL_ULTRA)) {
            ed_settings_apply_preset(s, ED_QUAL_ULTRA);
            act |= ED_SET_ACT_CHANGED | ED_SET_ACT_GRAPHICS;
        }
        ed_ui_row_end();

        ed_ui_spacing(4.0f);
        int ri = (int)s->internal_res;
        if (ed_ui_dropdown("Internal Resolution", &ri, k_res_labels, ED_RES_COUNT)) {
            s->internal_res = (EdInternalRes)ri;
            s->quality = ed_settings_detect_preset(s);
            act |= ED_SET_ACT_CHANGED | ED_SET_ACT_GRAPHICS;
        }

        uint32_t rw = 0u, rh = 0u;
        ed_settings_resolve_res(s->internal_res, nat_w, nat_h, &rw, &rh);
        ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_SECONDARY,
                        "Target: %u × %u px   (Display: %u × %u @ %.1fx)",
                        rw, rh, nat_w, nat_h, dpr);
    }

    if (ed_ui_section("Lighting & Post-Processing", true)) {
        bool knob = false;
        if (ed_ui_toggle("GTAO (Ambient Occlusion)", &s->gtao)) knob = true;
        if (ed_ui_toggle("Volumetric Sun Shafts", &s->volumetric_sun)) knob = true;
        if (ed_ui_toggle("HDR Bloom", &s->bloom)) knob = true;
        if (ed_ui_toggle("GPU VFX & Particles", &s->vfx)) knob = true;
        if (knob) {
            s->quality = ed_settings_detect_preset(s);
            act |= ED_SET_ACT_CHANGED | ED_SET_ACT_GRAPHICS;
        }
    }

    if (ed_ui_section("Frame-Budget Governor & Display Sync", true)) {
        bool knob = false;
        if (ed_ui_toggle("Lock VFX budget_q (disable auto-governor)", &s->budget_q_lock)) {
            knob = true;
        }
        if (s->budget_q_lock) {
            if ((ed_ui_slider_f32("Locked budget_q", &s->budget_q,
                                  ED_SET_BUDGET_Q_MIN, ED_SET_BUDGET_Q_MAX,
                                  "%.2f", 0.85f) & ED_EDIT_CHANGED) != 0u) {
                knob = true;
            }
        } else if (disp && disp->live_budget_q > 0.0f) {
            ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_SECONDARY,
                            "Auto-governor active  ·  live budget_q = %.2f", disp->live_budget_q);
        } else {
            ed_ui_label("Auto-governor scales VFX density dynamically for 120 Hz.",
                        ED_FONT_UI_SM, ED_COL_TEXT_MUTED);
        }
        if (knob) {
            s->quality = ed_settings_detect_preset(s);
            act |= ED_SET_ACT_CHANGED | ED_SET_ACT_GRAPHICS;
        }

        if (ed_ui_toggle("VSync (CAMetalLayer displaySyncEnabled)", &s->vsync)) {
            act |= ED_SET_ACT_CHANGED | ED_SET_ACT_GRAPHICS;
        }

        /* Crisp VSync / 120Hz ProMotion info card */
        EdRect card = ed_ui_next_rect(44.0f);
        ed_ui_draw_rect(card, ED_UI_RAD_CTRL, ED_COL_INPUT_WELL, ED_COL_BORDER, 0.75f);
        char line1[128], line2[128];
        const char *promo = (max_hz >= 120u) ? "ProMotion 120Hz" : "Standard Refresh";
        snprintf(line1, sizeof(line1), "Display: %u Hz (%s)  ·  VSync: %s",
                 max_hz > 0u ? max_hz : 60u, promo, s->vsync ? "On (8.33 ms @ 120Hz)" : "Uncapped");
        if (disp && disp->live_fps > 0.0f) {
            snprintf(line2, sizeof(line2), "Live: %.1f FPS  ·  GPU %.2f ms%s%s",
                     disp->live_fps, disp->live_gpu_ms,
                     (disp->gpu_name && disp->gpu_name[0]) ? "  ·  " : "",
                     (disp->gpu_name && disp->gpu_name[0]) ? disp->gpu_name : "");
        } else {
            snprintf(line2, sizeof(line2), "GPU: %s",
                     (disp && disp->gpu_name && disp->gpu_name[0]) ? disp->gpu_name : "Apple Silicon Metal 3.2");
        }
        ed_ui_label_at((EdRect){ card.x + 10.0f, card.y + 5.0f, card.w - 20.0f, 17.0f },
                       line1, ED_FONT_MONO, (max_hz >= 120u) ? ED_COL_OK : ED_COL_TEXT_PRIMARY, -1);
        ed_ui_label_at((EdRect){ card.x + 10.0f, card.y + 22.0f, card.w - 20.0f, 17.0f },
                       line2, ED_FONT_UI_SM, ED_COL_TEXT_SECONDARY, -1);
    }

    if (s->internal_res != prev_res) {
        act |= ED_SET_ACT_RES_CHANGED;
    }
    return act;
}

static uint32_t st_draw_controls(EdSettings *s) {
    uint32_t act = ED_SET_ACT_NONE;
    bool ch = false;

    if (ed_ui_section("Difficulty", true)) {
        ed_ui_row_begin(3, NULL);
        for (uint32_t i = 0u; i < ED_DIFF_COUNT; ++i) {
            if (ed_ui_chip(k_diff_labels[i], s->difficulty == i)) {
                if (s->difficulty != i) {
                    s->difficulty = i;
                    ch = true;
                }
            }
        }
        ed_ui_row_end();
        ed_ui_label("0.55× dmg / 1.0× balanced / 1.5× dmg & score",
                    ED_FONT_UI_SM, ED_COL_TEXT_MUTED);
    }

    if (ed_ui_section("Camera & Aim", true)) {
        if ((ed_ui_slider_f32("Mouse Sensitivity", &s->mouse_sens,
                              ED_SET_SENS_MIN, ED_SET_SENS_MAX, "%.2f×", 1.0f) & ED_EDIT_CHANGED) != 0u) {
            ch = true;
        }
        if (ed_ui_toggle("Invert Y Axis", &s->invert_y)) ch = true;
        if ((ed_ui_slider_f32("Base FOV", &s->base_fov_deg,
                              ED_SET_FOV_MIN, ED_SET_FOV_MAX, "%.0f°", 72.0f) & ED_EDIT_CHANGED) != 0u) {
            ch = true;
        }
        if (ed_ui_toggle("Weakpoint Magnetism", &s->weakpoint_magnetism)) ch = true;
    }

    if (ed_ui_section("Game Feel & Feedback", true)) {
        if (ed_ui_toggle("Head-Bob", &s->head_bob)) ch = true;
        if (s->head_bob) {
            if ((ed_ui_slider_f32("Head-Bob Intensity", &s->head_bob_scale,
                                  0.0f, 1.5f, "%.2f×", 1.0f) & ED_EDIT_CHANGED) != 0u) {
                ch = true;
            }
        }
        if (ed_ui_toggle("Screen-Shake", &s->screen_shake)) ch = true;
        if (s->screen_shake) {
            if ((ed_ui_slider_f32("Screen-Shake Intensity", &s->screen_shake_scale,
                                  0.0f, 1.5f, "%.2f×", 1.0f) & ED_EDIT_CHANGED) != 0u) {
                ch = true;
            }
        }
        int pm = (int)s->damage_popups;
        if (ed_ui_dropdown("Damage Popups", &pm, k_popup_labels, ED_POPUP_COUNT)) {
            s->damage_popups = (EdPopupMode)pm;
            ch = true;
        }
    }

    if (ch) act |= ED_SET_ACT_CHANGED | ED_SET_ACT_CONTROLS;
    return act;
}

static uint32_t st_draw_audio(EdSettings *s) {
    bool ch = false;
    if (ed_ui_section("5-Bus Procedural Mixer (48 kHz)", true)) {
        if (ed_ui_toggle("Mute All Audio", &s->audio_muted)) ch = true;
        ed_ui_spacing(4.0f);
        if (st_audio_slider_pct("Master",   &s->audio_master,   0.85f)) ch = true;
        if (st_audio_slider_pct("SFX",      &s->audio_sfx,      0.90f)) ch = true;
        if (st_audio_slider_pct("Music",    &s->audio_music,    0.85f)) ch = true;
        if (st_audio_slider_pct("Ambience", &s->audio_ambience, 0.75f)) ch = true;
        if (st_audio_slider_pct("Reverb",   &s->audio_reverb,   0.85f)) ch = true;

        ed_ui_spacing(6.0f);
        if (s->audio_muted) {
            ed_ui_badge("MUTED — output silenced", 0x33F87171u, ED_COL_ERR);
        } else {
            ed_ui_label("Alt-click any slider to restore its default mix level.",
                        ED_FONT_UI_SM, ED_COL_TEXT_MUTED);
        }
    }
    return ch ? (ED_SET_ACT_CHANGED | ED_SET_ACT_AUDIO) : ED_SET_ACT_NONE;
}

static uint32_t st_draw_editor(EdSettings *s) {
    bool ch = false;
    if (ed_ui_section("Interface & Workflow", true)) {
        if ((ed_ui_slider_f32("UI Scale", &s->ui_scale,
                              ED_SET_UI_SCALE_MIN, ED_SET_UI_SCALE_MAX,
                              "%.2f×", 1.0f) & ED_EDIT_CHANGED) != 0u) {
            ch = true;
        }
        if (ed_ui_toggle("Auto-Save", &s->auto_save)) ch = true;
        if (s->auto_save) {
            if ((ed_ui_slider_i32("Auto-Save Interval (s)", &s->auto_save_sec,
                                  30, 600, 120) & ED_EDIT_CHANGED) != 0u) {
                ch = true;
            }
        }
        if (ed_ui_toggle("Live Shader Hot-Reload", &s->shader_hot_reload)) ch = true;
    }

    if (ed_ui_section("Viewport Snapping", true)) {
        if (ed_ui_toggle("Grid Snap", &s->grid_snap)) ch = true;
        ed_ui_row_begin(5, NULL);
        for (int i = 0; i < 5; ++i) {
            bool sel = fabsf(s->grid_snap_m - k_snap_steps[i]) < 0.01f;
            if (ed_ui_chip(k_snap_labels[i], sel)) {
                s->grid_snap_m = k_snap_steps[i];
                s->grid_snap = true;
                ch = true;
            }
        }
        ed_ui_row_end();
        if ((ed_ui_drag_f32("Custom Snap (m)", &s->grid_snap_m,
                            0.05f, 0.1f, 16.0f, "%.2f m", 1.0f) & ED_EDIT_CHANGED) != 0u) {
            ch = true;
        }
    }
    return ch ? (ED_SET_ACT_CHANGED | ED_SET_ACT_EDITOR) : ED_SET_ACT_NONE;
}

static uint32_t st_draw_keybinds(EdSettingsState *st, EdRect r) {
    st_ensure_keybinds(st, st->auto_persist);
    g_kb.auto_persist = st->auto_persist;
    uint32_t kact = ed_keybinds_draw_panel(&g_kb, r);
    st->rebinding_idx = ed_keybinds_is_rebinding(&g_kb) ? 0 : -1;
    uint32_t act = ED_SET_ACT_NONE;
    if ((kact & (ED_KB_ACT_CHANGED | ED_KB_ACT_REBOUND | ED_KB_ACT_CLEARED |
                 ED_KB_ACT_SWAPPED | ED_KB_ACT_RESET)) != 0u) {
        act |= ED_SET_ACT_KEYBINDS;
    }
    if ((kact & ED_KB_ACT_RESET) != 0u)    act |= ED_SET_ACT_RESET;
    if ((kact & ED_KB_ACT_SAVED) != 0u)    act |= ED_SET_ACT_SAVED;
    if ((kact & ED_KB_ACT_RELOADED) != 0u) act |= ED_SET_ACT_RELOADED;
    return act;
}

/* -------------------------------------------------------------------------- */
/* 6. Public Panel & Modal Entry Points                                       */
/* -------------------------------------------------------------------------- */

uint32_t ed_settings_draw_panel(EdSettingsState *st, EdRect r,
                                const EdSettingsDisplayInfo *disp) {
    if (!st || r.w < 160.0f || r.h < 120.0f) return ED_SET_ACT_NONE;
    uint32_t act = ED_SET_ACT_NONE;

    ed_ui_push_id_str("ed_settings");
    if (ed_ui_panel_begin("##ed_settings_root", r, false)) {
        int next_tab = ed_ui_tabs("##set_tabs", k_tab_labels, ED_SET_TAB_COUNT, (int)st->active_tab);
        if (next_tab != (int)st->active_tab) {
            st->active_tab = (EdSettingsTab)st_clampi(next_tab, 0, ED_SET_TAB_COUNT - 1);
            st->rebinding_idx = -1;
            if (g_kb_inited) ed_keybinds_cancel_rebind(&g_kb);
        }
        ed_ui_spacing(4.0f);

        EdRect avail = ed_ui_avail_rect();
        if (st->active_tab == ED_SET_TAB_KEYBINDS) {
            act |= st_draw_keybinds(st, avail);
            ed_ui_panel_end();
            ed_ui_pop_id();
            return act;
        }

        float footer_h = 50.0f;
        EdRect body_r = { avail.x, avail.y, avail.w, fmaxf(40.0f, avail.h - footer_h) };

        if (ed_ui_panel_begin("##ed_settings_body", body_r, true)) {
            switch (st->active_tab) {
                case ED_SET_TAB_GRAPHICS: act |= st_draw_graphics(&st->cur, disp); break;
                case ED_SET_TAB_CONTROLS: act |= st_draw_controls(&st->cur);       break;
                case ED_SET_TAB_AUDIO:    act |= st_draw_audio(&st->cur);          break;
                case ED_SET_TAB_EDITOR:   act |= st_draw_editor(&st->cur);         break;
                case ED_SET_TAB_KEYBINDS: break;
                case ED_SET_TAB_COUNT:    break;
            }
            ed_ui_panel_end();
        }

        if ((act & ED_SET_ACT_CHANGED) != 0u) {
            ed_settings_sanitize(&st->cur);
            st_update_dirty(st);
            if (st->on_apply) st->on_apply(&st->cur, act, st->apply_user);
        }

        /* Footer: status line + action buttons */
        float fy = avail.y + avail.h - footer_h + 6.0f;
        EdRect sr = { avail.x, fy, avail.w, 16.0f };
        const char *st_txt = st->status[0] ? st->status
            : (st->dirty ? "Unsaved changes" : "~/Library/Application Support/bow/settings.json");
        uint32_t st_col = st->status_is_err ? ED_COL_ERR
            : (st->dirty ? ED_COL_WARN : ED_COL_TEXT_MUTED);
        ed_ui_label_at(sr, st_txt, ED_FONT_UI_SM, st_col, -1);

        float by = fy + 19.0f;
        float bh = 24.0f;
        float gap = 6.0f;
        if (ed_ui_button_at((EdRect){ avail.x, by, 86.0f, bh }, "Reset Tab", ED_BTN_GHOST)) {
            ed_settings_reset_tab(st, st->active_tab);
            act |= ED_SET_ACT_CHANGED | ED_SET_ACT_RESET;
            if (st->on_apply) st->on_apply(&st->cur, act, st->apply_user);
        }
        if (ed_ui_button_at((EdRect){ avail.x + 86.0f + gap, by, 82.0f, bh }, "Reset All", ED_BTN_GHOST)) {
            ed_settings_reset_all(st);
            act |= ED_SET_ACT_CHANGED | ED_SET_ACT_RESET;
            if (st->on_apply) st->on_apply(&st->cur, act, st->apply_user);
        }

        float save_w = 104.0f, rev_w = 72.0f;
        float rx = avail.x + avail.w - save_w;
        if (ed_ui_button_at((EdRect){ rx - rev_w - gap, by, rev_w, bh }, "Revert", ED_BTN_DEFAULT)) {
            ed_settings_revert(st);
            act |= ED_SET_ACT_RELOADED | ED_SET_ACT_CHANGED;
            if (st->on_apply) st->on_apply(&st->cur, act, st->apply_user);
        }
        if (ed_ui_button_at((EdRect){ rx, by, save_w, bh },
                            st->dirty ? "Save *" : "Save", ED_BTN_PRIMARY)) {
            if (ed_settings_save(st, NULL)) {
                act |= ED_SET_ACT_SAVED;
                ed_ui_toast(ED_TOAST_OK, "Settings saved");
            } else {
                ed_ui_toast(ED_TOAST_ERR, "%s", st->status);
            }
        }

        ed_ui_panel_end();
    }
    ed_ui_pop_id();
    return act;
}

uint32_t ed_settings_draw_modal(EdSettingsState *st, bool *open,
                                const EdSettingsDisplayInfo *disp) {
    if (!st || !open || !(*open)) return ED_SET_ACT_NONE;
    uint32_t act = ED_SET_ACT_NONE;
    bool was_open = *open;

    bool was_rebinding = (st->rebinding_idx >= 0) ||
                         (g_kb_inited && ed_keybinds_is_rebinding(&g_kb));
    const EdInput *in = ed_ui_get_input();
    bool esc_cancels_rebind = was_rebinding && ed_ui_key_pressed(in, ED_KEY_ESC);
    float mw = (st->active_tab == ED_SET_TAB_KEYBINDS) ? 640.0f : 580.0f;
    float mh = (st->active_tab == ED_SET_TAB_KEYBINDS) ? 560.0f : 540.0f;

    bool modal_open = *open;
    if (ed_ui_modal_begin("ed_settings_modal", "Settings", mw, mh, &modal_open)) {
        EdRect r = ed_ui_avail_rect();
        act |= ed_settings_draw_panel(st, r, disp);
        ed_ui_modal_end();
    }
    if (esc_cancels_rebind && !modal_open) {
        modal_open = true;
    }
    *open = modal_open;

    if (was_open && !(*open)) {
        if (ed_settings_flush_dirty(st)) {
            act |= ED_SET_ACT_SAVED;
        }
        act |= ED_SET_ACT_CLOSED;
    }
    return act;
}