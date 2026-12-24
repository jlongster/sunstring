/*
 * bow — Interactive Keybind & Shortcut Remapper (`ed_keybinds.m`)
 *
 * Compiles cleanly under:
 *   clang -std=c23 -fobjc-arc -O3 -Wall -Wextra -Werror -I bow/bow_mac/mac
 */

#import <Foundation/Foundation.h>

#include "ed_keybinds.h"

#include <ctype.h>
#include <errno.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

/* -------------------------------------------------------------------------- */
/* 1. Default Action Registry (51 actions across 4 categories)                */
/* -------------------------------------------------------------------------- */

static const char *const k_cat_names[ED_KB_CAT_COUNT] = {
    "Play", "Editor", "Animate", "Camera"
};

#define KB_DEF(id_, label_, cat_, key_, mods_) \
    { (id_), (label_), (cat_), 0u, 0u, 0u, { (uint16_t)(key_), (uint16_t)(mods_) } }

static const EdKbActionDesc k_actions[ED_KB_COUNT] = {
    /* Play (21) */
    [ED_KB_PLAY_MOVE_FWD]          = KB_DEF("play.move_fwd",          "Move Forward",         ED_KB_CAT_PLAY, ED_KEY_W,     ED_MOD_NONE),
    [ED_KB_PLAY_MOVE_BACK]         = KB_DEF("play.move_back",         "Move Backward",        ED_KB_CAT_PLAY, ED_KEY_S,     ED_MOD_NONE),
    [ED_KB_PLAY_MOVE_LEFT]         = KB_DEF("play.move_left",         "Strafe Left",          ED_KB_CAT_PLAY, ED_KEY_A,     ED_MOD_NONE),
    [ED_KB_PLAY_MOVE_RIGHT]        = KB_DEF("play.move_right",        "Strafe Right",         ED_KB_CAT_PLAY, ED_KEY_D,     ED_MOD_NONE),
    [ED_KB_PLAY_JUMP]              = KB_DEF("play.jump",              "Jump",                 ED_KB_CAT_PLAY, ED_KEY_SPACE, ED_MOD_NONE),
    [ED_KB_PLAY_DASH]              = KB_DEF("play.dash",              "Dash",                 ED_KB_CAT_PLAY, ED_KEY_Q,     ED_MOD_NONE),
    [ED_KB_PLAY_FOCUS_DRAW]        = KB_DEF("play.focus_draw",        "Focus / Draw",         ED_KB_CAT_PLAY, ED_KEY_F,     ED_MOD_NONE),
    [ED_KB_PLAY_ARROW_1]           = KB_DEF("play.arrow_1",           "Arrow 1: Starlight",   ED_KB_CAT_PLAY, ED_KEY_1,     ED_MOD_NONE),
    [ED_KB_PLAY_ARROW_2]           = KB_DEF("play.arrow_2",           "Arrow 2: Solar",       ED_KB_CAT_PLAY, ED_KEY_2,     ED_MOD_NONE),
    [ED_KB_PLAY_ARROW_3]           = KB_DEF("play.arrow_3",           "Arrow 3: Vortex",      ED_KB_CAT_PLAY, ED_KEY_3,     ED_MOD_NONE),
    [ED_KB_PLAY_ARROW_4]           = KB_DEF("play.arrow_4",           "Arrow 4: Gale",        ED_KB_CAT_PLAY, ED_KEY_4,     ED_MOD_NONE),
    [ED_KB_PLAY_ARROW_5]           = KB_DEF("play.arrow_5",           "Arrow 5: Storm Arc",   ED_KB_CAT_PLAY, ED_KEY_5,     ED_MOD_NONE),
    [ED_KB_PLAY_ARROW_6]           = KB_DEF("play.arrow_6",           "Arrow 6: Astral-Rime", ED_KB_CAT_PLAY, ED_KEY_6,     ED_MOD_NONE),
    [ED_KB_PLAY_GOD_MODE]          = KB_DEF("play.god_mode",          "God Mode",             ED_KB_CAT_PLAY, ED_KEY_G,     ED_MOD_NONE),
    [ED_KB_PLAY_TACTICAL_MAP]      = KB_DEF("play.tactical_map",      "Tactical Map",         ED_KB_CAT_PLAY, ED_KEY_M,     ED_MOD_NONE),
    [ED_KB_PLAY_LORE_CODEX]        = KB_DEF("play.lore_codex",        "Lore Codex",           ED_KB_CAT_PLAY, ED_KEY_J,     ED_MOD_NONE),
    [ED_KB_PLAY_PHOTO_MODE]        = KB_DEF("play.photo_mode",        "Photo Mode",           ED_KB_CAT_PLAY, ED_KEY_O,     ED_MOD_NONE),
    [ED_KB_PLAY_PAUSE]             = KB_DEF("play.pause",             "Pause",                ED_KB_CAT_PLAY, ED_KEY_ESC,   ED_MOD_NONE),
    [ED_KB_PLAY_TOGGLE_EDITOR]     = KB_DEF("play.toggle_editor",     "Toggle Editor",        ED_KB_CAT_PLAY, ED_KEY_TAB,   ED_MOD_NONE),
    [ED_KB_PLAY_TOGGLE_EDITOR_ALT] = KB_DEF("play.toggle_editor_alt", "Toggle Editor (Alt)",  ED_KB_CAT_PLAY, ED_KEY_F1,    ED_MOD_NONE),
    [ED_KB_PLAY_CONSOLE]           = KB_DEF("play.console",           "Console",              ED_KB_CAT_PLAY, ED_KEY_GRAVE, ED_MOD_NONE),

    /* Editor (18) */
    [ED_KB_ED_SELECT]              = KB_DEF("editor.select",          "Select Tool",          ED_KB_CAT_EDITOR, ED_KEY_Q,     ED_MOD_NONE),
    [ED_KB_ED_MOVE]                = KB_DEF("editor.move",            "Move Tool",            ED_KB_CAT_EDITOR, ED_KEY_W,     ED_MOD_NONE),
    [ED_KB_ED_ROTATE]              = KB_DEF("editor.rotate",          "Rotate Tool",          ED_KB_CAT_EDITOR, ED_KEY_E,     ED_MOD_NONE),
    [ED_KB_ED_SCALE]               = KB_DEF("editor.scale",           "Scale Tool",           ED_KB_CAT_EDITOR, ED_KEY_R,     ED_MOD_NONE),
    [ED_KB_ED_BRUSH]               = KB_DEF("editor.brush",           "Brush Tool",           ED_KB_CAT_EDITOR, ED_KEY_B,     ED_MOD_NONE),
    [ED_KB_ED_FOCUS]               = KB_DEF("editor.focus",           "Focus Selection",      ED_KB_CAT_EDITOR, ED_KEY_F,     ED_MOD_NONE),
    [ED_KB_ED_UNDO]                = KB_DEF("editor.undo",            "Undo",                 ED_KB_CAT_EDITOR, ED_KEY_Z,     ED_MOD_CMD),
    [ED_KB_ED_REDO]                = KB_DEF("editor.redo",            "Redo",                 ED_KB_CAT_EDITOR, ED_KEY_Z,     ED_MOD_CMD | ED_MOD_SHIFT),
    [ED_KB_ED_SAVE]                = KB_DEF("editor.save",            "Save",                 ED_KB_CAT_EDITOR, ED_KEY_S,     ED_MOD_CMD),
    [ED_KB_ED_PALETTE]             = KB_DEF("editor.palette",         "Command Palette",      ED_KB_CAT_EDITOR, ED_KEY_K,     ED_MOD_CMD),
    [ED_KB_ED_SETTINGS]            = KB_DEF("editor.settings",        "Settings",             ED_KB_CAT_EDITOR, ED_KEY_COMMA, ED_MOD_CMD),
    [ED_KB_ED_HELP]                = KB_DEF("editor.help",            "Shortcut Help",        ED_KB_CAT_EDITOR, ED_KEY_SLASH, ED_MOD_SHIFT),
    [ED_KB_ED_WS_1]                = KB_DEF("editor.ws_1",            "Workspace 1: World",   ED_KB_CAT_EDITOR, ED_KEY_1,     ED_MOD_CMD),
    [ED_KB_ED_WS_2]                = KB_DEF("editor.ws_2",            "Workspace 2: ECS",     ED_KB_CAT_EDITOR, ED_KEY_2,     ED_MOD_CMD),
    [ED_KB_ED_WS_3]                = KB_DEF("editor.ws_3",            "Workspace 3: Lab",     ED_KB_CAT_EDITOR, ED_KEY_3,     ED_MOD_CMD),
    [ED_KB_ED_WS_4]                = KB_DEF("editor.ws_4",            "Workspace 4: Animate", ED_KB_CAT_EDITOR, ED_KEY_4,     ED_MOD_CMD),
    [ED_KB_ED_WS_5]                = KB_DEF("editor.ws_5",            "Workspace 5: VFX",     ED_KB_CAT_EDITOR, ED_KEY_5,     ED_MOD_CMD),
    [ED_KB_ED_WS_6]                = KB_DEF("editor.ws_6",            "Workspace 6: Story",   ED_KB_CAT_EDITOR, ED_KEY_6,     ED_MOD_CMD),

    /* Animate (9) */
    [ED_KB_ANIM_PLAY_PAUSE]        = KB_DEF("animate.play_pause",     "Play / Pause",         ED_KB_CAT_ANIMATE, ED_KEY_SPACE, ED_MOD_NONE),
    [ED_KB_ANIM_KEY]               = KB_DEF("animate.key",            "Insert Keyframe",      ED_KB_CAT_ANIMATE, ED_KEY_I,     ED_MOD_NONE),
    [ED_KB_ANIM_PIN]               = KB_DEF("animate.pin",            "Toggle IK Pin",        ED_KB_CAT_ANIMATE, ED_KEY_P,     ED_MOD_NONE),
    [ED_KB_ANIM_LENS_1]            = KB_DEF("animate.lens_1",         "Lens 1: Pose",         ED_KB_CAT_ANIMATE, ED_KEY_1,     ED_MOD_NONE),
    [ED_KB_ANIM_LENS_2]            = KB_DEF("animate.lens_2",         "Lens 2: Arcs",         ED_KB_CAT_ANIMATE, ED_KEY_2,     ED_MOD_NONE),
    [ED_KB_ANIM_LENS_3]            = KB_DEF("animate.lens_3",         "Lens 3: Ghosts",       ED_KB_CAT_ANIMATE, ED_KEY_3,     ED_MOD_NONE),
    [ED_KB_ANIM_CURVES]            = KB_DEF("animate.curves",         "Toggle Curve Editor",  ED_KB_CAT_ANIMATE, ED_KEY_GRAVE, ED_MOD_OPT),
    [ED_KB_ANIM_MIRROR]            = KB_DEF("animate.mirror",         "Mirror Pose",          ED_KB_CAT_ANIMATE, ED_KEY_M,     ED_MOD_NONE),
    [ED_KB_ANIM_BAKE]              = KB_DEF("animate.bake",           "Bake Clip",            ED_KB_CAT_ANIMATE, ED_KEY_B,     ED_MOD_NONE),

    /* Camera (3) */
    [ED_KB_CAM_ORBIT]              = KB_DEF("camera.orbit",           "Orbit (Hold)",         ED_KB_CAT_CAMERA, ED_KB_VK_OPT,   ED_MOD_NONE),
    [ED_KB_CAM_PAN]                = KB_DEF("camera.pan",             "Pan (Hold)",           ED_KB_CAT_CAMERA, ED_KEY_SPACE,   ED_MOD_NONE),
    [ED_KB_CAM_FLY_FAST]           = KB_DEF("camera.fly_fast",        "Fly Fast (Hold)",      ED_KB_CAT_CAMERA, ED_KB_VK_SHIFT, ED_MOD_NONE),
};

#undef KB_DEF

/* Local sRGB 0xAARRGGBB badge/row tints derived from ED_COL_* */
#define KB_COL_AMBER_BG      0x2EFBBF24u
#define KB_COL_AMBER_BORDER  0x73FBBF24u
#define KB_COL_CRIMSON_BG    0x38F87171u
#define KB_COL_CRIMSON_BDR   0x8CF87171u
#define KB_COL_LISTEN_BG     0x265E9EFFu
#define KB_COL_LISTEN_BDR    0x995E9EFFu
#define KB_COL_ROW_ALT       0x0AFFFFFFu
#define KB_COL_CAT_TAG_BG    0xFF20242Eu

/* -------------------------------------------------------------------------- */
/* 2. Small Internal Helpers                                                  */
/* -------------------------------------------------------------------------- */

static void kb_set_status(EdKeybindsState *st, bool is_err, const char *msg) {
    if (!st) return;
    st->status_is_err = is_err;
    snprintf(st->status, sizeof(st->status), "%s", msg ? msg : "");
}

static void kb_update_dirty(EdKeybindsState *st) {
    bool d = false;
    for (uint32_t i = 0u; i < (uint32_t)ED_KB_COUNT; ++i) {
        if (!ed_kb_chord_eq(st->cur[i], st->saved[i])) {
            d = true;
            break;
        }
    }
    st->dirty = d;
}

static uint32_t kb_self_mod_bit(uint16_t keycode) {
    switch (keycode) {
        case ED_KB_VK_SHIFT:
        case ED_KB_VK_RSHIFT: return ED_MOD_SHIFT;
        case ED_KB_VK_CTRL:
        case ED_KB_VK_RCTRL:  return ED_MOD_CTRL;
        case ED_KB_VK_OPT:
        case ED_KB_VK_ROPT:   return ED_MOD_OPT;
        case ED_KB_VK_CMD:
        case ED_KB_VK_RCMD:   return ED_MOD_CMD;
        default:              return ED_MOD_NONE;
    }
}

static EdKeyChord kb_sanitize_chord(EdKeyChord c) {
    if (c.key > 0x7Fu) return ed_kb_unbound();
    uint32_t mods = (uint32_t)c.mods & ED_KB_MOD_MASK;
    mods &= ~kb_self_mod_bit(c.key);
    return (EdKeyChord){ c.key, (uint16_t)mods };
}

static bool kb_contains_ci(const char *hay, const char *needle) {
    if (!needle || needle[0] == '\0') return true;
    if (!hay) return false;
    size_t nlen = strlen(needle);
    for (const char *p = hay; *p != '\0'; ++p) {
        size_t i = 0u;
        while (i < nlen && p[i] != '\0') {
            unsigned char hc = (unsigned char)p[i];
            unsigned char nc = (unsigned char)needle[i];
            if (tolower(hc) != tolower(nc)) break;
            ++i;
        }
        if (i == nlen) return true;
    }
    return false;
}

static bool kb_write_atomic(const char *path, const void *bytes, size_t len,
                            char *err, size_t err_cap) {
    if (!path || path[0] == '\0' || (!bytes && len > 0u)) {
        snprintf(err, err_cap, "invalid path or buffer");
        return false;
    }
    char tmp[ED_KEYBINDS_PATH_MAX + 32];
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

static const char *kb_resolve_path(const EdKeybindsState *st, const char *override_path,
                                   char *scratch, size_t scratch_cap) {
    if (override_path && override_path[0] != '\0') return override_path;
    if (st && st->file_path[0] != '\0') return st->file_path;
    if (ed_keybinds_default_path(scratch, scratch_cap)) return scratch;
    return NULL;
}

/* -------------------------------------------------------------------------- */
/* 3. Keycode Names & Pretty Formatter                                        */
/* -------------------------------------------------------------------------- */

bool ed_keybinds_is_modifier_key(uint16_t keycode) {
    return keycode >= ED_KB_VK_RCMD && keycode <= ED_KB_VK_FN;
}

const char *ed_keybinds_key_name(uint16_t keycode) {
    switch (keycode) {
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

        case ED_KEY_MINUS:     return "-";
        case ED_KEY_EQUAL:     return "=";
        case ED_KEY_LBRACKET:  return "[";
        case ED_KEY_RBRACKET:  return "]";
        case ED_KEY_BACKSLASH: return "\\";
        case 0x29:             return ";";
        case 0x27:             return "'";
        case ED_KEY_COMMA:     return ",";
        case ED_KEY_PERIOD:    return ".";
        case ED_KEY_SLASH:     return "/";
        case ED_KEY_GRAVE:     return "`";

        case ED_KEY_RETURN:    return "Return";
        case ED_KEY_TAB:       return "Tab";
        case ED_KEY_SPACE:     return "Space";
        case ED_KEY_BACKSPACE: return "Backspace";
        case ED_KEY_DELETE:    return "Delete";
        case ED_KEY_ESC:       return "Esc";

        case ED_KEY_F1:  return "F1";  case ED_KEY_F2:  return "F2";
        case ED_KEY_F3:  return "F3";  case ED_KEY_F4:  return "F4";
        case ED_KEY_F5:  return "F5";  case ED_KEY_F6:  return "F6";
        case ED_KEY_F7:  return "F7";  case ED_KEY_F8:  return "F8";
        case 0x65:       return "F9";  case 0x6D:       return "F10";
        case 0x67:       return "F11"; case 0x6F:       return "F12";

        case ED_KEY_LEFT:  return "\xE2\x86\x90"; /* ← */
        case ED_KEY_RIGHT: return "\xE2\x86\x92"; /* → */
        case ED_KEY_DOWN:  return "\xE2\x86\x93"; /* ↓ */
        case ED_KEY_UP:    return "\xE2\x86\x91"; /* ↑ */
        case 0x73:         return "Home";
        case 0x77:         return "End";
        case 0x74:         return "PgUp";
        case 0x79:         return "PgDn";

        case 0x41: return "Num.";  case 0x43: return "Num*";
        case 0x45: return "Num+";  case 0x47: return "Clear";
        case 0x4B: return "Num/";  case 0x4C: return "Enter";
        case 0x4E: return "Num-";  case 0x51: return "Num=";
        case 0x52: return "Num0";  case 0x53: return "Num1";
        case 0x54: return "Num2";  case 0x55: return "Num3";
        case 0x56: return "Num4";  case 0x57: return "Num5";
        case 0x58: return "Num6";  case 0x59: return "Num7";
        case 0x5B: return "Num8";  case 0x5C: return "Num9";

        case ED_KB_VK_CMD:    return "Cmd";
        case ED_KB_VK_RCMD:   return "RCmd";
        case ED_KB_VK_SHIFT:  return "Shift";
        case ED_KB_VK_RSHIFT: return "RShift";
        case ED_KB_VK_OPT:    return "Option";
        case ED_KB_VK_ROPT:   return "ROption";
        case ED_KB_VK_CTRL:   return "Ctrl";
        case ED_KB_VK_RCTRL:  return "RCtrl";
        case ED_KB_VK_CAPS:   return "Caps";
        case ED_KB_VK_FN:     return "Fn";

        default: return NULL;
    }
}

const char *ed_keybinds_format(EdKeyChord chord, char *out, size_t cap) {
    if (!out || cap == 0u) return "";
    if (!ed_kb_is_bound(chord)) {
        snprintf(out, cap, "Unbound");
        return out;
    }
    EdKeyChord c = kb_sanitize_chord(chord);
    /* Crisp shorthand for Shift+/ -> "?" */
    if (c.key == ED_KEY_SLASH && c.mods == ED_MOD_SHIFT) {
        snprintf(out, cap, "?");
        return out;
    }

    const char *m_cmd   = (c.mods & ED_MOD_CMD)   ? "\xE2\x8C\x98" : ""; /* ⌘ */
    const char *m_shift = (c.mods & ED_MOD_SHIFT) ? "\xE2\x87\xA7" : ""; /* ⇧ */
    const char *m_opt   = (c.mods & ED_MOD_OPT)   ? "\xE2\x8C\xA5" : ""; /* ⌥ */
    const char *m_ctrl  = (c.mods & ED_MOD_CTRL)  ? "\xE2\x8C\x83" : ""; /* ⌃ */

    const char *kn = ed_keybinds_key_name(c.key);
    if (kn) {
        snprintf(out, cap, "%s%s%s%s%s", m_cmd, m_shift, m_opt, m_ctrl, kn);
    } else {
        snprintf(out, cap, "%s%s%s%s0x%02X", m_cmd, m_shift, m_opt, m_ctrl, (unsigned)c.key);
    }
    return out;
}

/* -------------------------------------------------------------------------- */
/* 4. Registry Metadata & Lifecycle                                           */
/* -------------------------------------------------------------------------- */

const EdKbActionDesc *ed_keybinds_desc(EdKbAction act) {
    if ((uint32_t)act >= (uint32_t)ED_KB_COUNT) return NULL;
    return &k_actions[(uint32_t)act];
}

const char *ed_keybinds_category_name(EdKbCategory cat) {
    if ((uint32_t)cat >= (uint32_t)ED_KB_CAT_COUNT) return "Unknown";
    return k_cat_names[(uint32_t)cat];
}

int32_t ed_keybinds_find_by_id(const char *id) {
    if (!id || id[0] == '\0') return -1;
    for (uint32_t i = 0u; i < (uint32_t)ED_KB_COUNT; ++i) {
        if (strcmp(k_actions[i].id, id) == 0) return (int32_t)i;
    }
    return -1;
}

void ed_keybinds_init(EdKeybindsState *st, const char *path_or_null,
                      bool load_now, bool auto_persist) {
    if (!st) return;
    memset(st, 0, sizeof(*st));
    for (uint32_t i = 0u; i < (uint32_t)ED_KB_COUNT; ++i) {
        st->cur[i]   = k_actions[i].def;
        st->saved[i] = k_actions[i].def;
        st->prev[i]  = k_actions[i].def;
    }
    st->rebinding_idx = -1;
    st->filter_cat    = ED_KB_FILTER_ALL;
    st->auto_persist  = auto_persist;

    if (path_or_null && path_or_null[0] != '\0') {
        snprintf(st->file_path, sizeof(st->file_path), "%s", path_or_null);
    }
    if (load_now) {
        (void)ed_keybinds_load(st, NULL);
    }
}

void ed_keybinds_set_change_cb(EdKeybindsState *st, EdKeybindsChangeFn fn, void *user) {
    if (!st) return;
    st->on_change   = fn;
    st->change_user = user;
}

/* -------------------------------------------------------------------------- */
/* 5. Queries, Matching & Live Per-Category Conflict Detection                */
/* -------------------------------------------------------------------------- */

EdKeyChord ed_keybinds_get(const EdKeybindsState *st, EdKbAction act) {
    if ((uint32_t)act >= (uint32_t)ED_KB_COUNT) return ed_kb_unbound();
    if (!st) return k_actions[(uint32_t)act].def;
    return st->cur[(uint32_t)act];
}

bool ed_keybinds_is_modified(const EdKeybindsState *st, EdKbAction act) {
    if (!st || (uint32_t)act >= (uint32_t)ED_KB_COUNT) return false;
    return !ed_kb_chord_eq(st->cur[(uint32_t)act], k_actions[(uint32_t)act].def);
}

uint32_t ed_keybinds_count_modified(const EdKeybindsState *st) {
    if (!st) return 0u;
    uint32_t n = 0u;
    for (uint32_t i = 0u; i < (uint32_t)ED_KB_COUNT; ++i) {
        if (!ed_kb_chord_eq(st->cur[i], k_actions[i].def)) ++n;
    }
    return n;
}

bool ed_keybinds_matches(const EdKeybindsState *st, EdKbAction act,
                         uint16_t keycode, uint32_t mods) {
    if ((uint32_t)act >= (uint32_t)ED_KB_COUNT || keycode > 0x7Fu) return false;
    EdKeyChord bound = st ? st->cur[(uint32_t)act] : k_actions[(uint32_t)act].def;
    if (!ed_kb_is_bound(bound)) return false;
    EdKeyChord probe = kb_sanitize_chord((EdKeyChord){ keycode, (uint16_t)(mods & ED_KB_MOD_MASK) });
    return ed_kb_chord_eq(kb_sanitize_chord(bound), probe);
}

bool ed_keybinds_pressed(const EdKeybindsState *st, EdKbAction act, const EdInput *in) {
    if (!in || (uint32_t)act >= (uint32_t)ED_KB_COUNT) return false;
    if (st && st->rebinding_idx >= 0) return false;
    uint8_t n = in->key_count > 8u ? 8u : in->key_count;
    for (uint8_t i = 0u; i < n; ++i) {
        if (ed_keybinds_matches(st, act, in->key_down[i], in->mods)) return true;
    }
    return false;
}

int32_t ed_keybinds_find_conflict(const EdKeybindsState *st, EdKbAction act,
                                  uint32_t *out_other_count) {
    if (out_other_count) *out_other_count = 0u;
    if (!st || (uint32_t)act >= (uint32_t)ED_KB_COUNT) return -1;
    uint32_t idx = (uint32_t)act;
    EdKeyChord c = st->cur[idx];
    if (!ed_kb_is_bound(c)) return -1;

    EdKbCategory cat = k_actions[idx].category;
    int32_t first = -1;
    uint32_t cnt = 0u;
    for (uint32_t j = 0u; j < (uint32_t)ED_KB_COUNT; ++j) {
        if (j == idx || k_actions[j].category != cat) continue;
        if (ed_kb_is_bound(st->cur[j]) && ed_kb_chord_eq(st->cur[j], c)) {
            if (first < 0) first = (int32_t)j;
            ++cnt;
        }
    }
    if (out_other_count) *out_other_count = cnt;
    return first;
}

int32_t ed_keybinds_find_conflict_for_chord(const EdKeybindsState *st,
                                            EdKbCategory cat, EdKeyChord chord,
                                            int32_t ignore_act) {
    if (!st || (uint32_t)cat >= (uint32_t)ED_KB_CAT_COUNT) return -1;
    EdKeyChord c = kb_sanitize_chord(chord);
    if (!ed_kb_is_bound(c)) return -1;
    for (uint32_t j = 0u; j < (uint32_t)ED_KB_COUNT; ++j) {
        if ((int32_t)j == ignore_act || k_actions[j].category != cat) continue;
        if (ed_kb_is_bound(st->cur[j]) && ed_kb_chord_eq(st->cur[j], c)) {
            return (int32_t)j;
        }
    }
    return -1;
}

uint32_t ed_keybinds_count_conflicts(const EdKeybindsState *st, int32_t cat_or_neg1) {
    if (!st) return 0u;
    uint32_t pairs = 0u;
    for (uint32_t i = 0u; i < (uint32_t)ED_KB_COUNT; ++i) {
        EdKbCategory ci = k_actions[i].category;
        if (cat_or_neg1 >= 0 && (int32_t)ci != cat_or_neg1) continue;
        if (!ed_kb_is_bound(st->cur[i])) continue;
        for (uint32_t j = i + 1u; j < (uint32_t)ED_KB_COUNT; ++j) {
            if (k_actions[j].category != ci) continue;
            if (ed_kb_is_bound(st->cur[j]) && ed_kb_chord_eq(st->cur[i], st->cur[j])) {
                ++pairs;
            }
        }
    }
    return pairs;
}

/* -------------------------------------------------------------------------- */
/* 6. Mutations & Click-to-Rebind                                             */
/* -------------------------------------------------------------------------- */

bool ed_keybinds_set(EdKeybindsState *st, EdKbAction act, EdKeyChord chord) {
    if (!st || (uint32_t)act >= (uint32_t)ED_KB_COUNT) return false;
    uint32_t i = (uint32_t)act;
    EdKeyChord nc = kb_sanitize_chord(chord);
    if (ed_kb_chord_eq(st->cur[i], nc)) return false;
    st->prev[i]     = st->cur[i];
    st->cur[i]      = nc;
    st->edit_seq[i] = ++st->seq_counter;
    kb_update_dirty(st);
    return true;
}

bool ed_keybinds_clear(EdKeybindsState *st, EdKbAction act) {
    return ed_keybinds_set(st, act, ed_kb_unbound());
}

bool ed_keybinds_swap(EdKeybindsState *st, EdKbAction a, EdKbAction b) {
    if (!st || a == b) return false;
    uint32_t ia = (uint32_t)a;
    uint32_t ib = (uint32_t)b;
    if (ia >= (uint32_t)ED_KB_COUNT || ib >= (uint32_t)ED_KB_COUNT) return false;

    EdKeyChord ca = st->cur[ia];
    EdKeyChord cb = st->cur[ib];

    if (!ed_kb_chord_eq(ca, cb)) {
        st->prev[ia]     = ca;
        st->prev[ib]     = cb;
        st->cur[ia]      = cb;
        st->cur[ib]      = ca;
        st->edit_seq[ia] = ++st->seq_counter;
        st->edit_seq[ib] = ++st->seq_counter;
        kb_update_dirty(st);
        return true;
    }

    if (!ed_kb_is_bound(ca)) return false;

    /* Active collision: keep the chord on the more recently edited action
     * (winner) and assign its displaced prior chord to the other (loser). */
    uint32_t win  = (st->edit_seq[ib] > st->edit_seq[ia]) ? ib : ia;
    uint32_t lose = (win == ia) ? ib : ia;

    EdKeyChord replacement = ed_kb_unbound();
    uint32_t target = lose;

    if (!ed_kb_chord_eq(st->prev[win], ca)) {
        replacement = st->prev[win];
        target = lose;
    } else if (!ed_kb_chord_eq(st->prev[lose], ca)) {
        replacement = st->prev[lose];
        target = win;
    } else if (!ed_kb_chord_eq(k_actions[win].def, ca)) {
        replacement = k_actions[win].def;
        target = lose;
    } else if (!ed_kb_chord_eq(k_actions[lose].def, ca)) {
        replacement = k_actions[lose].def;
        target = win;
    }

    st->prev[target]     = st->cur[target];
    st->cur[target]      = kb_sanitize_chord(replacement);
    st->edit_seq[target] = ++st->seq_counter;
    kb_update_dirty(st);
    return true;
}

bool ed_keybinds_reset_one(EdKeybindsState *st, EdKbAction act) {
    if (!st || (uint32_t)act >= (uint32_t)ED_KB_COUNT) return false;
    if (st->rebinding_idx == (int16_t)act) st->rebinding_idx = -1;
    bool ch = ed_keybinds_set(st, act, k_actions[(uint32_t)act].def);
    if (ch) {
        char msg[ED_KEYBINDS_STATUS_MAX];
        snprintf(msg, sizeof(msg), "Reset %s to default", k_actions[(uint32_t)act].label);
        kb_set_status(st, false, msg);
    }
    return ch;
}

void ed_keybinds_reset_all(EdKeybindsState *st) {
    if (!st) return;
    for (uint32_t i = 0u; i < (uint32_t)ED_KB_COUNT; ++i) {
        st->prev[i]     = st->cur[i];
        st->cur[i]      = k_actions[i].def;
        st->edit_seq[i] = 0u;
    }
    st->rebinding_idx = -1;
    kb_update_dirty(st);
    kb_set_status(st, false, "Reset all keybinds to defaults");
}

void ed_keybinds_revert(EdKeybindsState *st) {
    if (!st) return;
    for (uint32_t i = 0u; i < (uint32_t)ED_KB_COUNT; ++i) {
        st->prev[i] = st->cur[i];
        st->cur[i]  = st->saved[i];
    }
    st->rebinding_idx = -1;
    st->dirty = false;
    kb_set_status(st, false, "Reverted unsaved keybind changes");
}

void ed_keybinds_begin_rebind(EdKeybindsState *st, EdKbAction act) {
    if (!st || (uint32_t)act >= (uint32_t)ED_KB_COUNT) return;
    st->rebinding_idx = (int16_t)act;
    char msg[ED_KEYBINDS_STATUS_MAX];
    snprintf(msg, sizeof(msg), "Press a key for %s (Esc cancels, Backspace clears)",
             k_actions[(uint32_t)act].label);
    kb_set_status(st, false, msg);
}

void ed_keybinds_cancel_rebind(EdKeybindsState *st) {
    if (!st || st->rebinding_idx < 0) return;
    st->rebinding_idx = -1;
    kb_set_status(st, false, "Rebind cancelled");
}

bool ed_keybinds_is_rebinding(const EdKeybindsState *st) {
    return st && st->rebinding_idx >= 0 && st->rebinding_idx < (int16_t)ED_KB_COUNT;
}

uint32_t ed_keybinds_feed_key(EdKeybindsState *st, uint16_t keycode, uint32_t mods) {
    if (!ed_keybinds_is_rebinding(st)) return ED_KB_ACT_NONE;
    EdKbAction act = (EdKbAction)st->rebinding_idx;
    uint32_t m = mods & ED_KB_MOD_MASK;

    if (keycode == ED_KEY_ESC) {
        ed_keybinds_cancel_rebind(st);
        return ED_KB_ACT_CANCELLED;
    }
    if ((keycode == ED_KEY_BACKSPACE || keycode == ED_KEY_DELETE) && m == ED_MOD_NONE) {
        st->rebinding_idx = -1;
        bool ch = ed_keybinds_clear(st, act);
        char msg[ED_KEYBINDS_STATUS_MAX];
        snprintf(msg, sizeof(msg), "Cleared %s", k_actions[(uint32_t)act].label);
        kb_set_status(st, false, msg);
        return ED_KB_ACT_CLEARED | (ch ? ED_KB_ACT_CHANGED : 0u);
    }
    if (keycode > 0x7Fu || ed_keybinds_is_modifier_key(keycode)) {
        return ED_KB_ACT_NONE;
    }

    st->rebinding_idx = -1;
    EdKeyChord nc = ed_kb_chord(keycode, m);
    bool ch = ed_keybinds_set(st, act, nc);

    char fmt[ED_KEYBINDS_FMT_MAX];
    ed_keybinds_format(nc, fmt, sizeof(fmt));
    int32_t conf = ed_keybinds_find_conflict(st, act, NULL);
    char msg[ED_KEYBINDS_STATUS_MAX];
    if (conf >= 0) {
        snprintf(msg, sizeof(msg), "Bound %s to %s — conflicts with %s",
                 k_actions[(uint32_t)act].label, fmt, k_actions[(uint32_t)conf].label);
    } else {
        snprintf(msg, sizeof(msg), "Bound %s to %s", k_actions[(uint32_t)act].label, fmt);
    }
    kb_set_status(st, false, msg);
    return ED_KB_ACT_REBOUND | (ch ? ED_KB_ACT_CHANGED : 0u);
}

uint32_t ed_keybinds_handle_input(EdKeybindsState *st, const EdInput *in) {
    if (!ed_keybinds_is_rebinding(st) || !in) return ED_KB_ACT_NONE;
    if (in->focus_lost) {
        ed_keybinds_cancel_rebind(st);
        return ED_KB_ACT_CANCELLED;
    }
    uint8_t n = in->key_count > 8u ? 8u : in->key_count;
    for (uint8_t i = 0u; i < n; ++i) {
        uint32_t r = ed_keybinds_feed_key(st, in->key_down[i], in->mods);
        if (r != ED_KB_ACT_NONE) return r;
    }
    return ED_KB_ACT_NONE;
}

/* -------------------------------------------------------------------------- */
/* 7. Atomic JSON Persistence                                                 */
/* -------------------------------------------------------------------------- */

bool ed_keybinds_default_path(char *out, size_t cap) {
    if (!out || cap == 0u) return false;
    @autoreleasepool {
        NSString *home = NSHomeDirectory();
        if (!home || home.length == 0u) return false;
        NSString *p = [home stringByAppendingPathComponent:
                       @"Library/Application Support/bow/keybinds.json"];
        const char *fs = p.fileSystemRepresentation;
        if (!fs || fs[0] == '\0') return false;
        int n = snprintf(out, cap, "%s", fs);
        return n > 0 && (size_t)n < cap;
    }
}

bool ed_keybinds_load(EdKeybindsState *st, const char *path_or_null) {
    if (!st) return false;
    char scratch[ED_KEYBINDS_PATH_MAX];
    const char *src = kb_resolve_path(st, path_or_null, scratch, sizeof(scratch));
    if (!src) {
        kb_set_status(st, true, "Could not resolve keybinds path");
        return false;
    }

    @autoreleasepool {
        NSString *raw = [NSString stringWithUTF8String:src];
        if (!raw) {
            kb_set_status(st, true, "Invalid UTF-8 keybinds path");
            return false;
        }
        NSString *nsPath = [raw stringByExpandingTildeInPath];
        if (![[NSFileManager defaultManager] fileExistsAtPath:nsPath]) {
            snprintf(st->file_path, sizeof(st->file_path), "%s", nsPath.fileSystemRepresentation);
            kb_set_status(st, false, "Using default keybinds");
            return false;
        }

        NSError *err = nil;
        NSData *data = [NSData dataWithContentsOfFile:nsPath options:0 error:&err];
        if (!data) {
            char msg[ED_KEYBINDS_STATUS_MAX];
            const char *desc = err.localizedDescription.UTF8String;
            snprintf(msg, sizeof(msg), "Read failed: %s", desc ? desc : "unknown");
            kb_set_status(st, true, msg);
            return false;
        }

        id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&err];
        if (![obj isKindOfClass:[NSDictionary class]]) {
            kb_set_status(st, true, "Invalid keybinds.json (expected object)");
            return false;
        }
        NSDictionary *root = (NSDictionary *)obj;
        NSDictionary *bindings = [root[@"bindings"] isKindOfClass:[NSDictionary class]]
            ? (NSDictionary *)root[@"bindings"] : nil;
        if (!bindings) {
            kb_set_status(st, true, "Invalid keybinds.json (missing bindings)");
            return false;
        }

        EdKeyChord next[ED_KB_COUNT];
        for (uint32_t i = 0u; i < (uint32_t)ED_KB_COUNT; ++i) {
            next[i] = k_actions[i].def;
            NSString *k = [NSString stringWithUTF8String:k_actions[i].id];
            id entry = bindings[k];
            if (!entry) continue;

            if ([entry isKindOfClass:[NSNull class]]) {
                next[i] = ed_kb_unbound();
            } else if ([entry isKindOfClass:[NSNumber class]]) {
                int32_t kc = [(NSNumber *)entry intValue];
                next[i] = (kc >= 0 && kc <= 0x7F) ? ed_kb_chord((uint16_t)kc, 0u) : ed_kb_unbound();
            } else if ([entry isKindOfClass:[NSDictionary class]]) {
                NSDictionary *ed = (NSDictionary *)entry;
                id unb = ed[@"unbound"];
                if ([unb isKindOfClass:[NSNumber class]] && [(NSNumber *)unb boolValue]) {
                    next[i] = ed_kb_unbound();
                    continue;
                }
                id kv = ed[@"key"];
                if (!kv || [kv isKindOfClass:[NSNull class]]) {
                    next[i] = ed_kb_unbound();
                    continue;
                }
                if ([kv isKindOfClass:[NSNumber class]]) {
                    int32_t kc = [(NSNumber *)kv intValue];
                    uint32_t mods = 0u;
                    id mv = ed[@"mods"];
                    if ([mv isKindOfClass:[NSNumber class]]) {
                        int32_t mi = [(NSNumber *)mv intValue];
                        if (mi > 0) mods = (uint32_t)mi & ED_KB_MOD_MASK;
                    }
                    if (kc < 0 || kc == (int32_t)ED_KB_KEY_NONE || kc > 0x7F) {
                        next[i] = ed_kb_unbound();
                    } else {
                        next[i] = kb_sanitize_chord(ed_kb_chord((uint16_t)kc, mods));
                    }
                }
            }
        }

        for (uint32_t i = 0u; i < (uint32_t)ED_KB_COUNT; ++i) {
            st->cur[i]      = next[i];
            st->saved[i]    = next[i];
            st->prev[i]     = next[i];
            st->edit_seq[i] = 0u;
        }
        st->rebinding_idx = -1;
        st->dirty = false;
        snprintf(st->file_path, sizeof(st->file_path), "%s", nsPath.fileSystemRepresentation);
        kb_set_status(st, false, "Loaded keybinds.json");
        return true;
    }
}

bool ed_keybinds_save(EdKeybindsState *st, const char *path_or_null) {
    if (!st) return false;
    char scratch[ED_KEYBINDS_PATH_MAX];
    const char *dst = kb_resolve_path(st, path_or_null, scratch, sizeof(scratch));
    if (!dst) {
        kb_set_status(st, true, "Could not resolve keybinds path");
        return false;
    }

    @autoreleasepool {
        NSString *raw = [NSString stringWithUTF8String:dst];
        if (!raw) {
            kb_set_status(st, true, "Invalid UTF-8 keybinds path");
            return false;
        }
        NSString *nsPath = [raw stringByExpandingTildeInPath];
        NSString *dir = [nsPath stringByDeletingLastPathComponent];
        NSError *err = nil;
        if (dir.length > 0u &&
            ![[NSFileManager defaultManager] createDirectoryAtPath:dir
                                       withIntermediateDirectories:YES
                                                        attributes:nil
                                                             error:&err]) {
            char msg[ED_KEYBINDS_STATUS_MAX];
            const char *desc = err.localizedDescription.UTF8String;
            snprintf(msg, sizeof(msg), "mkdir failed: %s", desc ? desc : "unknown");
            kb_set_status(st, true, msg);
            return false;
        }

        NSMutableDictionary *bindings =
            [NSMutableDictionary dictionaryWithCapacity:(NSUInteger)ED_KB_COUNT];
        for (uint32_t i = 0u; i < (uint32_t)ED_KB_COUNT; ++i) {
            NSString *k = [NSString stringWithUTF8String:k_actions[i].id];
            EdKeyChord c = kb_sanitize_chord(st->cur[i]);
            if (!ed_kb_is_bound(c)) {
                bindings[k] = @{ @"unbound": @YES };
            } else {
                bindings[k] = @{ @"key": @(c.key), @"mods": @(c.mods) };
            }
        }

        NSDictionary *root = @{
            @"schema":   @(ED_KEYBINDS_SCHEMA),
            @"bindings": bindings,
        };

        NSJSONWritingOptions opts = NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys;
        NSData *json = [NSJSONSerialization dataWithJSONObject:root options:opts error:&err];
        if (!json) {
            kb_set_status(st, true, "JSON encode failed");
            return false;
        }
        NSMutableData *out = [json mutableCopy];
        const char nl = '\n';
        [out appendBytes:&nl length:1u];

        char werr[128] = { 0 };
        const char *fs_path = nsPath.fileSystemRepresentation;
        if (!kb_write_atomic(fs_path, out.bytes, (size_t)out.length, werr, sizeof(werr))) {
            char msg[ED_KEYBINDS_STATUS_MAX];
            snprintf(msg, sizeof(msg), "Save failed: %s", werr);
            kb_set_status(st, true, msg);
            return false;
        }

        memcpy(st->saved, st->cur, sizeof(st->saved));
        st->dirty = false;
        snprintf(st->file_path, sizeof(st->file_path), "%s", fs_path);
        kb_set_status(st, false, "Saved keybinds.json");
        return true;
    }
}

/* -------------------------------------------------------------------------- */
/* 8. Immediate-Mode UI Panel & Modal                                         */
/* -------------------------------------------------------------------------- */

static bool kb_row_matches_filter(const EdKeybindsState *st, uint32_t i,
                                  const char *fmt_key, bool has_conflict) {
    const EdKbActionDesc *d = &k_actions[i];
    if (st->filter_cat >= 0 && (int8_t)d->category != st->filter_cat) return false;
    if (st->conflicts_only && !has_conflict) return false;
    if (st->search[0] == '\0') return true;
    if (kb_contains_ci(d->label, st->search)) return true;
    if (kb_contains_ci(d->id, st->search)) return true;
    if (kb_contains_ci(k_cat_names[d->category], st->search)) return true;
    if (kb_contains_ci(fmt_key, st->search)) return true;
    return false;
}

static uint32_t kb_draw_action_row(EdKeybindsState *st, uint32_t i, uint32_t vis_idx,
                                   bool show_cat_tag, int32_t conf_idx, uint32_t conf_cnt,
                                   const char *fmt_key) {
    uint32_t act = ED_KB_ACT_NONE;
    const EdKbActionDesc *d = &k_actions[i];
    bool listening = (st->rebinding_idx == (int16_t)i);
    bool modified  = !ed_kb_chord_eq(st->cur[i], d->def);
    bool has_conf  = (conf_idx >= 0);
    bool severe    = (conf_cnt >= 2u);

    float row_h = has_conf ? 48.0f : 28.0f;
    EdRect r = ed_ui_next_rect(row_h);
    if (r.w < 120.0f) return act;

    /* Row background & semantic border */
    uint32_t bg  = (vis_idx & 1u) ? KB_COL_ROW_ALT : 0x00000000u;
    uint32_t bdr = 0x00000000u;
    float    bw  = 0.0f;
    if (listening) {
        bg  = KB_COL_LISTEN_BG;
        bdr = KB_COL_LISTEN_BDR;
        bw  = 1.0f;
    } else if (has_conf) {
        bg  = severe ? 0x1AF87171u : 0x14FBBF24u;
        bdr = severe ? KB_COL_CRIMSON_BDR : KB_COL_AMBER_BORDER;
        bw  = 0.75f;
    }
    if (bg != 0u || bw > 0.0f) {
        ed_ui_draw_rect(r, ED_UI_RAD_CTRL, bg, bdr, bw);
    }

    ed_ui_push_id_u64(0xCB00u + (uint64_t)i);

    const float pad_x   = 8.0f;
    const float gap     = 6.0f;
    const float top_y   = r.y + 3.0f;
    const float ctrl_h  = 22.0f;
    const float reset_w = 54.0f;
    const float key_w   = fminf(132.0f, fmaxf(92.0f, r.w * 0.27f));

    float rx_reset = r.x + r.w - pad_x - reset_w;
    float rx_key   = rx_reset - gap - key_w;
    float lx       = r.x + pad_x;

    /* Modified gold dot */
    if (modified) {
        ed_ui_draw_circle((EdVec2){ lx + 3.0f, top_y + ctrl_h * 0.5f },
                          2.5f, ED_COL_GOLD, 0u, 0.0f);
        lx += 10.0f;
    }

    /* Optional compact category pill when viewing All */
    float label_right = rx_key - gap;
    if (show_cat_tag && (label_right - lx) > 170.0f) {
        const char *cn = k_cat_names[d->category];
        float tw = ceilf(ed_ui_measure_text(cn, ED_FONT_UI_SM) + 10.0f);
        EdRect tr = { label_right - tw, top_y + 3.0f, tw, 16.0f };
        ed_ui_draw_rect(tr, 4.0f, KB_COL_CAT_TAG_BG, ED_COL_BORDER, 0.5f);
        ed_ui_label_at(tr, cn, ED_FONT_UI_SM, ED_COL_TEXT_MUTED, 0);
        label_right = tr.x - gap;
    }

    /* Action label */
    uint32_t lbl_col = listening ? ED_COL_ACCENT_HOVER
        : (has_conf ? (severe ? ED_COL_ERR : ED_COL_WARN) : ED_COL_TEXT_PRIMARY);
    float lw = fmaxf(20.0f, label_right - lx);
    ed_ui_label_at((EdRect){ lx, top_y, lw, ctrl_h }, d->label, ED_FONT_UI, lbl_col, -1);

    /* Click-to-rebind keycap button */
    const char *btn_txt = listening ? "Press any key\xE2\x80\xA6" : fmt_key;
    EdBtnStyle btn_style = listening ? ED_BTN_PRIMARY
        : (ed_kb_is_bound(st->cur[i]) ? ED_BTN_DEFAULT : ED_BTN_GHOST);
    if (ed_ui_button_at((EdRect){ rx_key, top_y, key_w, ctrl_h }, btn_txt, btn_style)) {
        if (listening) {
            ed_keybinds_cancel_rebind(st);
            act |= ED_KB_ACT_CANCELLED;
        } else {
            ed_ui_clear_active(); /* unfocus search box while capturing key */
            ed_keybinds_begin_rebind(st, (EdKbAction)i);
        }
    }

    /* Reset One button */
    if (modified) {
        if (ed_ui_button_at((EdRect){ rx_reset, top_y, reset_w, ctrl_h }, "Reset", ED_BTN_GHOST)) {
            if (ed_keybinds_reset_one(st, (EdKbAction)i)) {
                act |= ED_KB_ACT_CHANGED | ED_KB_ACT_RESET;
            }
        }
    }

    /* Live per-category conflict badge + Swap button */
    if (has_conf) {
        float cy = r.y + 27.0f;
        float ch = 18.0f;
        float swap_w = 54.0f;
        float bx = r.x + pad_x;
        float max_bw = fmaxf(40.0f, r.w - pad_x * 2.0f - swap_w - gap);

        char badge[128];
        if (conf_cnt > 1u) {
            snprintf(badge, sizeof(badge), "Conflicts: %s (+%u)",
                     k_actions[(uint32_t)conf_idx].label, conf_cnt - 1u);
        } else {
            snprintf(badge, sizeof(badge), "Conflicts: %s",
                     k_actions[(uint32_t)conf_idx].label);
        }
        float tw = ceilf(ed_ui_measure_text(badge, ED_FONT_UI_SM) + 12.0f);
        float badge_w = fminf(max_bw, tw);
        uint32_t b_bg  = severe ? KB_COL_CRIMSON_BG  : KB_COL_AMBER_BG;
        uint32_t b_bdr = severe ? KB_COL_CRIMSON_BDR : KB_COL_AMBER_BORDER;
        uint32_t b_fg  = severe ? ED_COL_ERR         : ED_COL_WARN;

        EdRect br = { bx, cy, badge_w, ch };
        ed_ui_draw_rect(br, 9.0f, b_bg, b_bdr, 0.75f);
        ed_ui_label_at((EdRect){ br.x + 6.0f, br.y, fmaxf(0.0f, br.w - 12.0f), br.h },
                       badge, ED_FONT_UI_SM, b_fg, -1);

        EdRect sr = { br.x + br.w + gap, cy, swap_w, ch };
        if (ed_ui_button_at(sr, "Swap", severe ? ED_BTN_DANGER : ED_BTN_DEFAULT)) {
            if (ed_keybinds_swap(st, (EdKbAction)i, (EdKbAction)conf_idx)) {
                char msg[ED_KEYBINDS_STATUS_MAX];
                snprintf(msg, sizeof(msg), "Swapped %s and %s",
                         d->label, k_actions[(uint32_t)conf_idx].label);
                kb_set_status(st, false, msg);
                act |= ED_KB_ACT_CHANGED | ED_KB_ACT_SWAPPED;
            }
        }
    }

    ed_ui_pop_id();
    return act;
}

uint32_t ed_keybinds_draw_panel(EdKeybindsState *st, EdRect r) {
    if (!st || r.w < 220.0f || r.h < 160.0f) return ED_KB_ACT_NONE;
    uint32_t act = ED_KB_ACT_NONE;

    /* Process active click-to-rebind before widgets consume keys. */
    const EdInput *in = ed_ui_get_input();
    act |= ed_keybinds_handle_input(st, in);

    uint32_t total_conflicts = ed_keybinds_count_conflicts(st, -1);

    ed_ui_push_id_str("ed_keybinds");
    if (ed_ui_panel_begin("##ed_kb_root", r, false)) {
        /* Row 1: Search box + Conflicts-only filter chip */
        static const float k_srch_w[2] = { 0.74f, 0.26f };
        ed_ui_row_begin(2, k_srch_w);
        if (ed_ui_search_box("##kb_search", st->search, sizeof(st->search),
                             "Search action, id, or shortcut\xE2\x80\xA6")) {
            if (st->rebinding_idx >= 0) ed_keybinds_cancel_rebind(st);
        }
        char conf_lbl[32];
        if (total_conflicts > 0u) {
            snprintf(conf_lbl, sizeof(conf_lbl), "Conflicts (%u)", total_conflicts);
        } else {
            snprintf(conf_lbl, sizeof(conf_lbl), "Conflicts (0)");
        }
        if (ed_ui_chip(conf_lbl, st->conflicts_only)) {
            st->conflicts_only = !st->conflicts_only;
        }
        ed_ui_row_end();

        ed_ui_spacing(4.0f);

        /* Row 2: Category pills (All / Play / Editor / Animate / Camera) */
        ed_ui_row_begin(5, NULL);
        if (ed_ui_chip("All", st->filter_cat == ED_KB_FILTER_ALL)) {
            st->filter_cat = ED_KB_FILTER_ALL;
        }
        for (uint32_t c = 0u; c < (uint32_t)ED_KB_CAT_COUNT; ++c) {
            uint32_t cc = ed_keybinds_count_conflicts(st, (int32_t)c);
            char pill[32];
            if (cc > 0u) {
                snprintf(pill, sizeof(pill), "%s !%u", k_cat_names[c], cc);
            } else {
                snprintf(pill, sizeof(pill), "%s", k_cat_names[c]);
            }
            if (ed_ui_chip(pill, st->filter_cat == (int8_t)c)) {
                st->filter_cat = (int8_t)c;
            }
        }
        ed_ui_row_end();

        ed_ui_spacing(4.0f);

        /* Row 3: Compact hint / active rebind / conflict banner */
        if (ed_keybinds_is_rebinding(st)) {
            char hint[128];
            snprintf(hint, sizeof(hint),
                     "Listening: %s  \xC2\xB7  Press any key  \xC2\xB7  Esc cancels  \xC2\xB7  Backspace clears",
                     k_actions[(uint32_t)st->rebinding_idx].label);
            ed_ui_badge(hint, KB_COL_LISTEN_BG, ED_COL_ACCENT_HOVER);
        } else if (total_conflicts > 0u) {
            char warn[96];
            snprintf(warn, sizeof(warn),
                     "%u %s in same category \xE2\x80\x94 click Swap or rebind to resolve",
                     total_conflicts, total_conflicts == 1u ? "conflict" : "conflicts");
            ed_ui_badge(warn,
                        total_conflicts >= 2u ? KB_COL_CRIMSON_BG : KB_COL_AMBER_BG,
                        total_conflicts >= 2u ? ED_COL_ERR        : ED_COL_WARN);
        } else {
            ed_ui_label("Click a shortcut to rebind  \xC2\xB7  Esc cancels  \xC2\xB7  Backspace clears",
                        ED_FONT_UI_SM, ED_COL_TEXT_MUTED);
        }

        ed_ui_spacing(4.0f);

        /* Scrollable action list */
        EdRect avail = ed_ui_avail_rect();
        const float footer_h = 50.0f;
        EdRect body_r = { avail.x, avail.y, avail.w, fmaxf(40.0f, avail.h - footer_h) };

        if (ed_ui_panel_begin("##ed_kb_body", body_r, true)) {
            bool show_all = (st->filter_cat == ED_KB_FILTER_ALL);
            int32_t last_cat = -1;
            uint32_t vis_idx = 0u;

            for (uint32_t i = 0u; i < (uint32_t)ED_KB_COUNT; ++i) {
                char fmt[ED_KEYBINDS_FMT_MAX];
                ed_keybinds_format(st->cur[i], fmt, sizeof(fmt));
                uint32_t conf_cnt = 0u;
                int32_t conf_idx = ed_keybinds_find_conflict(st, (EdKbAction)i, &conf_cnt);
                if (!kb_row_matches_filter(st, i, fmt, conf_idx >= 0)) continue;

                if (show_all && (int32_t)k_actions[i].category != last_cat) {
                    if (last_cat >= 0) ed_ui_spacing(6.0f);
                    last_cat = (int32_t)k_actions[i].category;
                    EdRect hr = ed_ui_next_rect(18.0f);
                    ed_ui_label_at((EdRect){ hr.x + 4.0f, hr.y, hr.w - 8.0f, hr.h },
                                   k_cat_names[last_cat], ED_FONT_UI_SEMI,
                                   ED_COL_TEXT_SECONDARY, -1);
                    ed_ui_separator();
                }

                act |= kb_draw_action_row(st, i, vis_idx++, false, conf_idx, conf_cnt, fmt);
            }

            if (vis_idx == 0u) {
                ed_ui_spacing(18.0f);
                EdRect er = ed_ui_next_rect(24.0f);
                const char *empty = st->conflicts_only && total_conflicts == 0u
                    ? "No shortcut conflicts."
                    : "No shortcuts match the current filter.";
                ed_ui_label_at(er, empty, ED_FONT_UI, ED_COL_TEXT_MUTED, 0);
            }

            ed_ui_panel_end();
        }

        /* Footer: status line + Reset All / Revert / Save */
        float fy = avail.y + avail.h - footer_h + 6.0f;
        uint32_t mod_cnt = ed_keybinds_count_modified(st);
        char meta[64];
        snprintf(meta, sizeof(meta), "%u actions \xC2\xB7 %u modified",
                 (unsigned)ED_KB_COUNT, mod_cnt);
        float meta_w = fminf(180.0f, ceilf(ed_ui_measure_text(meta, ED_FONT_UI_SM) + 4.0f));

        const char *st_txt = st->status[0] ? st->status
            : (st->dirty ? "Unsaved changes"
                         : "~/Library/Application Support/bow/keybinds.json");
        uint32_t st_col = st->status_is_err ? ED_COL_ERR
            : (st->dirty ? ED_COL_WARN : ED_COL_TEXT_MUTED);
        ed_ui_label_at((EdRect){ avail.x, fy, fmaxf(40.0f, avail.w - meta_w - 8.0f), 16.0f },
                       st_txt, ED_FONT_UI_SM, st_col, -1);
        ed_ui_label_at((EdRect){ avail.x + avail.w - meta_w, fy, meta_w, 16.0f },
                       meta, ED_FONT_UI_SM, ED_COL_TEXT_MUTED, 1);

        float by = fy + 19.0f;
        float bh = 24.0f;
        float gap = 6.0f;
        if (ed_ui_button_at((EdRect){ avail.x, by, 88.0f, bh }, "Reset All", ED_BTN_GHOST)) {
            ed_keybinds_reset_all(st);
            act |= ED_KB_ACT_CHANGED | ED_KB_ACT_RESET;
        }

        float save_w = 104.0f;
        float rev_w  = 72.0f;
        float rx     = avail.x + avail.w - save_w;
        if (ed_ui_button_at((EdRect){ rx - rev_w - gap, by, rev_w, bh }, "Revert", ED_BTN_DEFAULT)) {
            ed_keybinds_revert(st);
            act |= ED_KB_ACT_RELOADED | ED_KB_ACT_CHANGED;
        }
        if (ed_ui_button_at((EdRect){ rx, by, save_w, bh },
                            st->dirty ? "Save *" : "Save", ED_BTN_PRIMARY)) {
            if (ed_keybinds_save(st, NULL)) {
                act |= ED_KB_ACT_SAVED;
                ed_ui_toast(ED_TOAST_OK, "Keybinds saved");
            } else {
                ed_ui_toast(ED_TOAST_ERR, "%s", st->status);
            }
        }

        /* Auto-persist only when explicitly enabled (never in headless runs). */
        if ((act & ED_KB_ACT_CHANGED) != 0u) {
            if (st->auto_persist && st->dirty && (act & ED_KB_ACT_SAVED) == 0u) {
                if (ed_keybinds_save(st, NULL)) {
                    act |= ED_KB_ACT_SAVED;
                }
            }
            if (st->on_change) {
                st->on_change(st, act, st->change_user);
            }
        }

        ed_ui_panel_end();
    }
    ed_ui_pop_id();
    return act;
}

uint32_t ed_keybinds_draw_modal(EdKeybindsState *st, bool *open) {
    if (!st || !open || !(*open)) return ED_KB_ACT_NONE;
    uint32_t act = ED_KB_ACT_NONE;
    bool was_open = *open;
    bool was_rebinding = ed_keybinds_is_rebinding(st);
    const EdInput *in = ed_ui_get_input();
    bool esc_cancels_rebind = was_rebinding && ed_ui_key_pressed(in, ED_KEY_ESC);

    bool modal_open = *open;
    if (ed_ui_modal_begin("ed_keybinds_modal", "Keybinds & Shortcuts", 640.0f, 560.0f, &modal_open)) {
        EdRect r = ed_ui_avail_rect();
        act |= ed_keybinds_draw_panel(st, r);
        ed_ui_modal_end();
    }

    if (esc_cancels_rebind && !modal_open) {
        modal_open = true;
    }
    *open = modal_open;

    if (was_open && !(*open)) {
        st->rebinding_idx = -1;
        if (st->auto_persist && st->dirty && ed_keybinds_save(st, NULL)) {
            act |= ED_KB_ACT_SAVED;
        }
        act |= ED_KB_ACT_CLOSED;
    }
    return act;
}