/*
 * bow Wave 9 — Quake/Unreal-Style Drop-Down Developer Console (`ed_console.m`)
 *
 * ObjC ARC + C23 (-std=c23 -fobjc-arc -O3 -Wall -Wextra -Werror).
 * Zero 3-lane vectors.
 */

#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>

#include "ed_console.h"

#include <ctype.h>
#include <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>

/* -------------------------------------------------------------------------- */
/* 1. String & Parsing Helpers                                                */
/* -------------------------------------------------------------------------- */

static void copy_cstr(char *dst, size_t cap, const char *src) {
    if (!dst || cap == 0u) return;
    if (!src) { dst[0] = '\0'; return; }
    size_t n = strlen(src);
    if (n >= cap) n = cap - 1u;
    memcpy(dst, src, n);
    dst[n] = '\0';
}

static bool contains_ci(const char *hay, const char *needle) {
    if (!needle || !needle[0]) return true;
    if (!hay || !hay[0]) return false;
    size_t nl = strlen(needle);
    for (const char *p = hay; *p; ++p) {
        if (strncasecmp(p, needle, nl) == 0) return true;
    }
    return false;
}

static bool parse_f32(const char *s, float *out) {
    if (!s || !s[0] || !out) return false;
    char *end = NULL;
    float v = strtof(s, &end);
    if (end == s || *end != '\0' || !isfinite(v)) return false;
    *out = v;
    return true;
}

static bool parse_i32(const char *s, int32_t *out) {
    if (!s || !s[0] || !out) return false;
    char *end = NULL;
    long v = strtol(s, &end, 0);
    if (end == s || *end != '\0' || v < INT32_MIN || v > INT32_MAX) return false;
    *out = (int32_t)v;
    return true;
}

/* Parses "100", "5k", "1.5k", "100K". */
static bool parse_count_k(const char *s, uint32_t *out) {
    if (!s || !s[0] || !out) return false;
    char *end = NULL;
    double v = strtod(s, &end);
    if (end == s || !isfinite(v) || v < 0.0) return false;
    if (*end == 'k' || *end == 'K') {
        v *= 1000.0;
        ++end;
    }
    if (*end != '\0' || v > (double)UINT32_MAX) return false;
    *out = (uint32_t)(v + 0.5);
    return true;
}

static bool parse_bool_str(const char *s, bool *out) {
    if (!s || !s[0] || !out) return false;
    if (strcasecmp(s, "1") == 0 || strcasecmp(s, "true") == 0 ||
        strcasecmp(s, "on") == 0 || strcasecmp(s, "yes") == 0) {
        *out = true;
        return true;
    }
    if (strcasecmp(s, "0") == 0 || strcasecmp(s, "false") == 0 ||
        strcasecmp(s, "off") == 0 || strcasecmp(s, "no") == 0) {
        *out = false;
        return true;
    }
    return false;
}

static bool line_matches_filter(const EdConsole *con, const EdConLogLine *ln) {
    switch (con->filter) {
        case ED_CON_FILT_ALL:    break;
        case ED_CON_FILT_INFO:   if (ln->level != ED_CON_LVL_INFO && ln->level != ED_CON_LVL_CMD) return false; break;
        case ED_CON_FILT_WARN:   if (ln->level != ED_CON_LVL_WARN) return false; break;
        case ED_CON_FILT_ERR:    if (ln->level != ED_CON_LVL_ERR) return false; break;
        case ED_CON_FILT_SHADER: if (ln->cat != ED_CON_CAT_SHADER) return false; break;
        case ED_CON_FILT_ECS:    if (ln->cat != ED_CON_CAT_ECS) return false; break;
        case ED_CON_FILT_AUDIO:  if (ln->cat != ED_CON_CAT_AUDIO) return false; break;
        default: break;
    }
    if (con->search_len > 0u && !contains_ci(ln->text, con->search)) return false;
    return true;
}

static const char *level_tag(EdConLevel lvl, EdConCategory cat) {
    if (lvl == ED_CON_LVL_CMD)  return " > ";
    if (lvl == ED_CON_LVL_ERR)  return "ERR";
    if (lvl == ED_CON_LVL_WARN) return "WRN";
    switch (cat) {
        case ED_CON_CAT_SHADER: return "SHD";
        case ED_CON_CAT_ECS:    return "ECS";
        case ED_CON_CAT_AUDIO:  return "AUD";
        default:                return "INF";
    }
}

static uint32_t level_color(EdConLevel lvl, EdConCategory cat) {
    if (lvl == ED_CON_LVL_CMD)  return ED_COL_GOLD;
    if (lvl == ED_CON_LVL_ERR)  return ED_COL_ERR;
    if (lvl == ED_CON_LVL_WARN) return ED_COL_WARN;
    switch (cat) {
        case ED_CON_CAT_SHADER: return 0xFFA78BFAu;
        case ED_CON_CAT_ECS:    return 0xFF22D3EEu;
        case ED_CON_CAT_AUDIO:  return ED_COL_OK;
        default:                return ED_COL_TEXT_SECONDARY;
    }
}

/* -------------------------------------------------------------------------- */
/* 2. Logging & Clipboard                                                     */
/* -------------------------------------------------------------------------- */

void ed_console_clear(EdConsole *con) {
    if (!con) return;
    con->log_head = 0u;
    con->log_count = 0u;
    con->warn_count = 0u;
    con->err_count = 0u;
    con->scroll_y = 0.0f;
    con->auto_scroll = true;
}

void ed_console_log_str(EdConsole *con, EdConLevel lvl, EdConCategory cat, const char *msg) {
    if (!con || !msg) return;
    /* Split embedded newlines into distinct ring-buffer entries. */
    const char *p = msg;
    while (true) {
        const char *nl = strchr(p, '\n');
        size_t len = nl ? (size_t)(nl - p) : strlen(p);
        while (len > 0u && p[len - 1u] == '\r') --len;
        if (len >= ED_CON_LINE_MAX) len = ED_CON_LINE_MAX - 1u;

        EdConLogLine *slot = &con->lines[con->log_head];
        slot->seq = ++con->log_seq;
        slot->time_s = con->now_s;
        slot->level = lvl;
        slot->cat = cat;
        slot->len = (uint16_t)len;
        if (len > 0u) memcpy(slot->text, p, len);
        slot->text[len] = '\0';

        con->log_head = (con->log_head + 1u) % ED_CON_LOG_CAP;
        if (con->log_count < ED_CON_LOG_CAP) con->log_count++;
        if (lvl == ED_CON_LVL_WARN) con->warn_count++;
        else if (lvl == ED_CON_LVL_ERR) con->err_count++;

        if (!nl) break;
        p = nl + 1;
        if (*p == '\0') break;
    }
}

void ed_console_log(EdConsole *con, EdConLevel lvl, EdConCategory cat, const char *fmt, ...) {
    if (!con || !fmt) return;
    char buf[512];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    ed_console_log_str(con, lvl, cat, buf);
}

bool ed_console_copy_log(const EdConsole *con, bool filtered_only) {
    if (!con) return false;
    @autoreleasepool {
        NSMutableString *out = [NSMutableString stringWithCapacity:4096];
        uint32_t start = (con->log_count < ED_CON_LOG_CAP) ? 0u : con->log_head;
        for (uint32_t i = 0u; i < con->log_count; ++i) {
            const EdConLogLine *ln = &con->lines[(start + i) % ED_CON_LOG_CAP];
            if (filtered_only && !line_matches_filter(con, ln)) continue;
            [out appendFormat:@"[%6.2f][%s] %s\n",
             (double)ln->time_s, level_tag(ln->level, ln->cat), ln->text];
        }
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        [pb clearContents];
        return [pb setString:out forType:NSPasteboardTypeString] ? true : false;
    }
}

/* -------------------------------------------------------------------------- */
/* 3. CVar Registry                                                           */
/* -------------------------------------------------------------------------- */

EdCVar *ed_console_find_cvar(EdConsole *con, const char *name) {
    if (!con || !name || !name[0]) return NULL;
    for (uint32_t i = 0u; i < con->cvar_count; ++i) {
        if (strcasecmp(con->cvars[i].name, name) == 0) return &con->cvars[i];
    }
    return NULL;
}

static EdCVar *alloc_cvar(EdConsole *con, const char *name, const char *desc) {
    if (!con || !name || !name[0]) return NULL;
    EdCVar *cv = ed_console_find_cvar(con, name);
    if (!cv) {
        if (con->cvar_count >= ED_CON_MAX_CVARS) return NULL;
        cv = &con->cvars[con->cvar_count++];
    }
    memset(cv, 0, sizeof(*cv));
    copy_cstr(cv->name, sizeof(cv->name), name);
    copy_cstr(cv->desc, sizeof(cv->desc), desc ? desc : "");
    return cv;
}

bool ed_console_cvar_f32(EdConsole *con, const char *name, float *ptr, float def,
                         float min_v, float max_v, const char *desc,
                         EdCVarChangeFn on_change, void *user) {
    EdCVar *cv = alloc_cvar(con, name, desc);
    if (!cv) return false;
    cv->kind = ED_CVAR_F32;
    cv->ptr = ptr;
    cv->def.f = def;
    cv->val.f = ptr ? *ptr : def;
    cv->has_bounds = (max_v > min_v) && isfinite(min_v) && isfinite(max_v);
    cv->min_v = min_v;
    cv->max_v = max_v;
    cv->on_change = on_change;
    cv->user = user;
    return true;
}

bool ed_console_cvar_i32(EdConsole *con, const char *name, int32_t *ptr, int32_t def,
                         int32_t min_v, int32_t max_v, const char *desc,
                         EdCVarChangeFn on_change, void *user) {
    EdCVar *cv = alloc_cvar(con, name, desc);
    if (!cv) return false;
    cv->kind = ED_CVAR_I32;
    cv->ptr = ptr;
    cv->def.i = def;
    cv->val.i = ptr ? *ptr : def;
    cv->has_bounds = (max_v > min_v);
    cv->min_v = (float)min_v;
    cv->max_v = (float)max_v;
    cv->on_change = on_change;
    cv->user = user;
    return true;
}

bool ed_console_cvar_bool(EdConsole *con, const char *name, bool *ptr, bool def,
                          const char *desc, EdCVarChangeFn on_change, void *user) {
    EdCVar *cv = alloc_cvar(con, name, desc);
    if (!cv) return false;
    cv->kind = ED_CVAR_BOOL;
    cv->ptr = ptr;
    cv->def.b = def;
    cv->val.b = ptr ? *ptr : def;
    cv->on_change = on_change;
    cv->user = user;
    return true;
}

static void format_cvar(const EdCVar *cv, char *buf, size_t cap) {
    if (cv->kind == ED_CVAR_F32) {
        float v = cv->ptr ? *(const float *)cv->ptr : cv->val.f;
        snprintf(buf, cap, "%s = %.4g (f32, def %.4g)%s%s",
                 cv->name, (double)v, (double)cv->def.f,
                 cv->desc[0] ? " — " : "", cv->desc);
    } else if (cv->kind == ED_CVAR_I32) {
        int32_t v = cv->ptr ? *(const int32_t *)cv->ptr : cv->val.i;
        snprintf(buf, cap, "%s = %d (i32, def %d)%s%s",
                 cv->name, v, cv->def.i,
                 cv->desc[0] ? " — " : "", cv->desc);
    } else {
        bool v = cv->ptr ? *(const bool *)cv->ptr : cv->val.b;
        snprintf(buf, cap, "%s = %s (bool, def %s)%s%s",
                 cv->name, v ? "true" : "false", cv->def.b ? "true" : "false",
                 cv->desc[0] ? " — " : "", cv->desc);
    }
}

bool ed_console_set_cvar_str(EdConsole *con, const char *name, const char *val_str) {
    EdCVar *cv = ed_console_find_cvar(con, name);
    if (!cv || !val_str) return false;
    if (cv->kind == ED_CVAR_F32) {
        float v = 0.0f;
        if (!parse_f32(val_str, &v)) return false;
        if (cv->has_bounds) {
            if (v < cv->min_v) v = cv->min_v;
            if (v > cv->max_v) v = cv->max_v;
        }
        cv->val.f = v;
        if (cv->ptr) *(float *)cv->ptr = v;
    } else if (cv->kind == ED_CVAR_I32) {
        int32_t v = 0;
        if (!parse_i32(val_str, &v)) return false;
        if (cv->has_bounds) {
            if ((float)v < cv->min_v) v = (int32_t)cv->min_v;
            if ((float)v > cv->max_v) v = (int32_t)cv->max_v;
        }
        cv->val.i = v;
        if (cv->ptr) *(int32_t *)cv->ptr = v;
    } else {
        bool v = false;
        if (!parse_bool_str(val_str, &v)) return false;
        cv->val.b = v;
        if (cv->ptr) *(bool *)cv->ptr = v;
    }
    if (cv->on_change) cv->on_change(cv->user, cv->name);
    return true;
}

float ed_console_get_cvar_f32(const EdConsole *con, const char *name, float fallback) {
    const EdCVar *cv = ed_console_find_cvar((EdConsole *)con, name);
    if (!cv || cv->kind != ED_CVAR_F32) return fallback;
    return cv->ptr ? *(const float *)cv->ptr : cv->val.f;
}

int32_t ed_console_get_cvar_i32(const EdConsole *con, const char *name, int32_t fallback) {
    const EdCVar *cv = ed_console_find_cvar((EdConsole *)con, name);
    if (!cv || cv->kind != ED_CVAR_I32) return fallback;
    return cv->ptr ? *(const int32_t *)cv->ptr : cv->val.i;
}

bool ed_console_get_cvar_bool(const EdConsole *con, const char *name, bool fallback) {
    const EdCVar *cv = ed_console_find_cvar((EdConsole *)con, name);
    if (!cv || cv->kind != ED_CVAR_BOOL) return fallback;
    return cv->ptr ? *(const bool *)cv->ptr : cv->val.b;
}

/* -------------------------------------------------------------------------- */
/* 4. Built-In 30-Command Table                                               */
/* -------------------------------------------------------------------------- */

static bool require_hook(EdConsole *c, const void *fn, const char *name) {
    if (fn) return true;
    ed_console_log(c, ED_CON_LVL_WARN, ED_CON_CAT_GEN, "%s: host hook not bound", name);
    return false;
}

static bool cmd_help(EdConsole *c, void *u, int argc, const char *const *argv) {
    (void)u;
    const char *flt = (argc >= 2) ? argv[1] : NULL;
    uint32_t shown = 0u;
    for (uint32_t i = 0u; i < c->cmd_count; ++i) {
        const EdConCmd *cm = &c->cmds[i];
        if (flt && !contains_ci(cm->name, flt) && !contains_ci(cm->desc, flt)) continue;
        ed_console_log(c, ED_CON_LVL_INFO, ED_CON_CAT_GEN, "  %-18s %-24s %s",
                       cm->name, cm->usage, cm->desc);
        ++shown;
    }
    if (shown == 0u) {
        ed_console_log(c, ED_CON_LVL_WARN, ED_CON_CAT_GEN, "No commands matching '%s'", flt ? flt : "");
    } else if (!flt) {
        ed_console_log(c, ED_CON_LVL_INFO, ED_CON_CAT_GEN,
                       "%u commands, %u cvars (Tab completes, Shift+` toggles height)",
                       c->cmd_count, c->cvar_count);
    }
    return true;
}

static bool cmd_clear(EdConsole *c, void *u, int argc, const char *const *argv) {
    (void)u; (void)argc; (void)argv;
    ed_console_clear(c);
    return true;
}

static bool cmd_echo(EdConsole *c, void *u, int argc, const char *const *argv) {
    (void)u;
    char buf[ED_CON_LINE_MAX];
    size_t pos = 0u;
    for (int i = 1; i < argc && pos + 1u < sizeof(buf); ++i) {
        if (i > 1) buf[pos++] = ' ';
        size_t n = strlen(argv[i]);
        if (pos + n >= sizeof(buf)) n = sizeof(buf) - 1u - pos;
        memcpy(buf + pos, argv[i], n);
        pos += n;
    }
    buf[pos] = '\0';
    ed_console_log_str(c, ED_CON_LVL_INFO, ED_CON_CAT_GEN, buf);
    return true;
}

static bool cmd_history(EdConsole *c, void *u, int argc, const char *const *argv) {
    (void)u; (void)argc; (void)argv;
    uint32_t start = (c->hist_count < ED_CON_HIST_CAP) ? 0u : c->hist_head;
    for (uint32_t i = 0u; i < c->hist_count; ++i) {
        ed_console_log(c, ED_CON_LVL_INFO, ED_CON_CAT_GEN, "  %3u  %s",
                       i + 1u, c->hist[(start + i) % ED_CON_HIST_CAP]);
    }
    return true;
}

static bool cmd_copy(EdConsole *c, void *u, int argc, const char *const *argv) {
    (void)u;
    bool all = (argc >= 2 && strcasecmp(argv[1], "all") == 0);
    bool ok = ed_console_copy_log(c, !all);
    ed_console_log(c, ok ? ED_CON_LVL_INFO : ED_CON_LVL_ERR, ED_CON_CAT_GEN,
                   ok ? "Copied log to clipboard" : "Failed to copy log");
    return ok;
}

static bool cmd_cvar(EdConsole *c, void *u, int argc, const char *const *argv) {
    (void)u;
    char buf[220];
    if (argc == 1 || (argc == 2 && strcasecmp(argv[1], "list") == 0)) {
        for (uint32_t i = 0u; i < c->cvar_count; ++i) {
            format_cvar(&c->cvars[i], buf, sizeof(buf));
            ed_console_log(c, ED_CON_LVL_INFO, ED_CON_CAT_GEN, "  %s", buf);
        }
        if (c->cvar_count == 0u) ed_console_log_str(c, ED_CON_LVL_INFO, ED_CON_CAT_GEN, "  (no cvars registered)");
        return true;
    }
    if (argc >= 3 && strcasecmp(argv[1], "reset") == 0) {
        EdCVar *cv = ed_console_find_cvar(c, argv[2]);
        if (!cv) { ed_console_log(c, ED_CON_LVL_ERR, ED_CON_CAT_GEN, "Unknown cvar '%s'", argv[2]); return false; }
        cv->val = cv->def;
        if (cv->ptr) {
            if (cv->kind == ED_CVAR_F32) *(float *)cv->ptr = cv->def.f;
            else if (cv->kind == ED_CVAR_I32) *(int32_t *)cv->ptr = cv->def.i;
            else *(bool *)cv->ptr = cv->def.b;
        }
        if (cv->on_change) cv->on_change(cv->user, cv->name);
        format_cvar(cv, buf, sizeof(buf));
        ed_console_log(c, ED_CON_LVL_INFO, ED_CON_CAT_GEN, "Reset %s", buf);
        return true;
    }
    const char *name = argv[1];
    const char *val = (argc >= 3) ? argv[2] : NULL;
    if (argc >= 3 && strcasecmp(argv[1], "get") == 0) { name = argv[2]; val = NULL; }
    else if (argc >= 4 && strcasecmp(argv[1], "set") == 0) { name = argv[2]; val = argv[3]; }
    EdCVar *cv = ed_console_find_cvar(c, name);
    if (!cv) {
        ed_console_log(c, ED_CON_LVL_ERR, ED_CON_CAT_GEN, "Unknown cvar '%s'", name);
        return false;
    }
    if (val && !ed_console_set_cvar_str(c, name, val)) {
        ed_console_log(c, ED_CON_LVL_ERR, ED_CON_CAT_GEN, "Invalid value '%s' for %s", val, name);
        return false;
    }
    format_cvar(cv, buf, sizeof(buf));
    ed_console_log(c, ED_CON_LVL_INFO, ED_CON_CAT_GEN, "%s", buf);
    return true;
}

static bool cmd_spawn(EdConsole *c, void *u, int argc, const char *const *argv) {
    (void)u;
    if (argc < 2) { ed_console_log_str(c, ED_CON_LVL_WARN, ED_CON_CAT_ECS, "usage: spawn <arch|0..7> [count] [dist_m]"); return false; }
    if (!require_hook(c, (const void *)c->hooks.spawn, "spawn")) return false;
    uint32_t cnt = 1u;
    float dist = 16.0f;
    if (argc >= 3 && !parse_count_k(argv[2], &cnt)) { ed_console_log_str(c, ED_CON_LVL_ERR, ED_CON_CAT_ECS, "bad count"); return false; }
    if (argc >= 4 && !parse_f32(argv[3], &dist)) { ed_console_log_str(c, ED_CON_LVL_ERR, ED_CON_CAT_ECS, "bad dist"); return false; }
    bool ok = c->hooks.spawn(c->hooks.user, argv[1], cnt, dist);
    if (ok) {
        ed_console_log(c, ED_CON_LVL_INFO, ED_CON_CAT_ECS,
                       "Spawned %u x %s @ %.1fm", cnt, argv[1], (double)dist);
    } else {
        ed_console_log(c, ED_CON_LVL_ERR, ED_CON_CAT_ECS,
                       "Failed to spawn %s", argv[1]);
    }
    return ok;
}

static bool cmd_horde(EdConsole *c, void *u, int argc, const char *const *argv) {
    (void)u;
    uint32_t n = 0u;
    if (argc < 2 || !parse_count_k(argv[1], &n)) { ed_console_log_str(c, ED_CON_LVL_WARN, ED_CON_CAT_ECS, "usage: horde <N|Nk>"); return false; }
    if (!require_hook(c, (const void *)c->hooks.horde, "horde")) return false;
    bool ok = c->hooks.horde(c->hooks.user, n);
    if (ok) ed_console_log(c, ED_CON_LVL_INFO, ED_CON_CAT_ECS, "Horde target -> %u", n);
    return ok;
}

static bool cmd_allies(EdConsole *c, void *u, int argc, const char *const *argv) {
    (void)u;
    uint32_t n = 0u;
    if (argc < 2 || !parse_count_k(argv[1], &n)) { ed_console_log_str(c, ED_CON_LVL_WARN, ED_CON_CAT_ECS, "usage: allies <N|Nk>"); return false; }
    if (!require_hook(c, (const void *)c->hooks.allies, "allies")) return false;
    bool ok = c->hooks.allies(c->hooks.user, n);
    if (ok) ed_console_log(c, ED_CON_LVL_INFO, ED_CON_CAT_ECS, "Dawn allies target -> %u", n);
    return ok;
}

static bool cmd_clash(EdConsole *c, void *u, int argc, const char *const *argv) {
    (void)u;
    if (!require_hook(c, (const void *)c->hooks.clash, "clash")) return false;
    int32_t arg = -1;
    if (argc >= 2) {
        uint32_t n = 0u;
        if (!parse_count_k(argv[1], &n) || n > (uint32_t)INT32_MAX) {
            ed_console_log_str(c, ED_CON_LVL_ERR, ED_CON_CAT_ECS, "usage: clash [count]");
            return false;
        }
        arg = (int32_t)n;
    }
    return c->hooks.clash(c->hooks.user, arg);
}

static bool cmd_killall(EdConsole *c, void *u, int argc, const char *const *argv) {
    (void)u; (void)argc; (void)argv;
    if (!require_hook(c, (const void *)c->hooks.killall, "killall")) return false;
    bool ok = c->hooks.killall(c->hooks.user);
    if (ok) ed_console_log_str(c, ED_CON_LVL_INFO, ED_CON_CAT_ECS, "Cleared all active creatures");
    return ok;
}

static bool cmd_god(EdConsole *c, void *u, int argc, const char *const *argv) {
    (void)u;
    if (!require_hook(c, (const void *)c->hooks.god, "god")) return false;
    int32_t mode = -1;
    if (argc >= 2) {
        bool b = false;
        if (!parse_bool_str(argv[1], &b)) { ed_console_log_str(c, ED_CON_LVL_WARN, ED_CON_CAT_GEN, "usage: god [on|off]"); return false; }
        mode = b ? 1 : 0;
    }
    return c->hooks.god(c->hooks.user, mode);
}

static bool cmd_tp(EdConsole *c, void *u, int argc, const char *const *argv) {
    (void)u;
    float x = 0.0f, y = 0.0f, z = 0.0f;
    bool has_y = false;
    if (argc == 3 && parse_f32(argv[1], &x) && parse_f32(argv[2], &z)) {
        has_y = false;
    } else if (argc >= 4 && parse_f32(argv[1], &x) && parse_f32(argv[2], &y) && parse_f32(argv[3], &z)) {
        has_y = true;
    } else {
        ed_console_log_str(c, ED_CON_LVL_WARN, ED_CON_CAT_GEN, "usage: tp <x> [y] <z>");
        return false;
    }
    if (!require_hook(c, (const void *)c->hooks.tp, "tp")) return false;
    return c->hooks.tp(c->hooks.user, x, y, z, has_y);
}

static bool cmd_mood(EdConsole *c, void *u, int argc, const char *const *argv) {
    (void)u;
    if (argc < 2) { ed_console_log_str(c, ED_CON_LVL_WARN, ED_CON_CAT_GEN, "usage: mood <auto|0..4>"); return false; }
    int32_t m = -1;
    if (strcasecmp(argv[1], "auto") != 0 && (!parse_i32(argv[1], &m) || m < -1 || m > 4)) {
        ed_console_log_str(c, ED_CON_LVL_ERR, ED_CON_CAT_GEN, "mood must be auto or 0..4");
        return false;
    }
    if (!require_hook(c, (const void *)c->hooks.mood, "mood")) return false;
    return c->hooks.mood(c->hooks.user, m);
}

static bool cmd_chapter(EdConsole *c, void *u, int argc, const char *const *argv) {
    (void)u;
    int32_t ch = 0;
    if (argc < 2 || !parse_i32(argv[1], &ch) || ch < 1 || ch > 5) {
        ed_console_log_str(c, ED_CON_LVL_WARN, ED_CON_CAT_GEN, "usage: chapter <1..5>");
        return false;
    }
    if (!require_hook(c, (const void *)c->hooks.chapter, "chapter")) return false;
    return c->hooks.chapter(c->hooks.user, (uint32_t)ch);
}

static bool cmd_purify(EdConsole *c, void *u, int argc, const char *const *argv) {
    (void)u;
    int32_t s = -1;
    if (argc >= 2 && strcasecmp(argv[1], "all") != 0) {
        if (!parse_i32(argv[1], &s) || s < 0 || s > 3) {
            ed_console_log_str(c, ED_CON_LVL_WARN, ED_CON_CAT_GEN, "usage: purify <0..3|all>");
            return false;
        }
    }
    if (!require_hook(c, (const void *)c->hooks.purify, "purify")) return false;
    return c->hooks.purify(c->hooks.user, s);
}

static bool cmd_unlock(EdConsole *c, void *u, int argc, const char *const *argv) {
    (void)u; (void)argc; (void)argv;
    if (!require_hook(c, (const void *)c->hooks.unlock, "unlock")) return false;
    return c->hooks.unlock(c->hooks.user);
}

static bool cmd_boss(EdConsole *c, void *u, int argc, const char *const *argv) {
    (void)u;
    int32_t ph = 1;
    if (argc >= 2 && (!parse_i32(argv[1], &ph) || ph < 1 || ph > 4)) {
        ed_console_log_str(c, ED_CON_LVL_WARN, ED_CON_CAT_GEN, "usage: boss [1..4]");
        return false;
    }
    if (!require_hook(c, (const void *)c->hooks.boss, "boss")) return false;
    return c->hooks.boss(c->hooks.user, (uint32_t)ph);
}

static bool cmd_dawn(EdConsole *c, void *u, int argc, const char *const *argv) {
    (void)u; (void)argc; (void)argv;
    if (!require_hook(c, (const void *)c->hooks.dawn, "dawn")) return false;
    return c->hooks.dawn(c->hooks.user);
}

static bool cmd_orrery(EdConsole *c, void *u, int argc, const char *const *argv) {
    (void)u;
    int32_t v = -1;
    if (argc >= 2 && strcasecmp(argv[1], "core") != 0) {
        if (!parse_i32(argv[1], &v) || v < 0 || v > 3) {
            ed_console_log_str(c, ED_CON_LVL_WARN, ED_CON_CAT_GEN, "usage: orrery [core|0..3]");
            return false;
        }
    }
    if (!require_hook(c, (const void *)c->hooks.orrery, "orrery")) return false;
    return c->hooks.orrery(c->hooks.user, v);
}

static bool cmd_timescale(EdConsole *c, void *u, int argc, const char *const *argv) {
    (void)u;
    float s = 1.0f;
    if (argc < 2 || !parse_f32(argv[1], &s) || s < 0.0f || s > 8.0f) {
        ed_console_log_str(c, ED_CON_LVL_WARN, ED_CON_CAT_GEN, "usage: timescale <0..8>");
        return false;
    }
    if (!require_hook(c, (const void *)c->hooks.timescale, "timescale")) return false;
    return c->hooks.timescale(c->hooks.user, s);
}

static bool cmd_debugview(EdConsole *c, void *u, int argc, const char *const *argv) {
    (void)u;
    int32_t v = 0;
    if (argc < 2 || !parse_i32(argv[1], &v) || v < 0 || v > 10) {
        ed_console_log_str(c, ED_CON_LVL_WARN, ED_CON_CAT_SHADER, "usage: debugview <0..10>");
        return false;
    }
    if (!require_hook(c, (const void *)c->hooks.debugview, "debugview")) return false;
    return c->hooks.debugview(c->hooks.user, (uint32_t)v);
}

static bool cmd_reload_shaders(EdConsole *c, void *u, int argc, const char *const *argv) {
    (void)u; (void)argc; (void)argv;
    if (!require_hook(c, (const void *)c->hooks.reload_shaders, "reload_shaders")) return false;
    bool ok = c->hooks.reload_shaders(c->hooks.user);
    ed_console_log(c, ok ? ED_CON_LVL_INFO : ED_CON_LVL_ERR, ED_CON_CAT_SHADER,
                   ok ? "Shaders reloaded" : "Shader reload failed");
    return ok;
}

static bool cmd_reload_creatures(EdConsole *c, void *u, int argc, const char *const *argv) {
    (void)u; (void)argc; (void)argv;
    if (!require_hook(c, (const void *)c->hooks.reload_creatures, "reload_creatures")) return false;
    bool ok = c->hooks.reload_creatures(c->hooks.user);
    ed_console_log(c, ok ? ED_CON_LVL_INFO : ED_CON_LVL_ERR, ED_CON_CAT_ECS,
                   ok ? "Creatures pack reloaded" : "Creature reload failed");
    return ok;
}

static bool cmd_save(EdConsole *c, void *u, int argc, const char *const *argv) {
    (void)u;
    if (!require_hook(c, (const void *)c->hooks.save, "save")) return false;
    return c->hooks.save(c->hooks.user, argc >= 2 ? argv[1] : NULL);
}

static bool cmd_load(EdConsole *c, void *u, int argc, const char *const *argv) {
    (void)u;
    if (!require_hook(c, (const void *)c->hooks.load, "load")) return false;
    return c->hooks.load(c->hooks.user, argc >= 2 ? argv[1] : NULL);
}

static bool cmd_shot(EdConsole *c, void *u, int argc, const char *const *argv) {
    (void)u;
    if (!require_hook(c, (const void *)c->hooks.shot, "shot")) return false;
    return c->hooks.shot(c->hooks.user, argc >= 2 ? argv[1] : NULL);
}

static bool cmd_record(EdConsole *c, void *u, int argc, const char *const *argv) {
    (void)u;
    if (argc < 2) { ed_console_log_str(c, ED_CON_LVL_WARN, ED_CON_CAT_GEN, "usage: record <out.mp4|stop> [30|60]"); return false; }
    if (!require_hook(c, (const void *)c->hooks.record, "record")) return false;
    int32_t fps = 60;
    if (argc >= 3 && (!parse_i32(argv[2], &fps) || (fps != 30 && fps != 60))) fps = 60;
    return c->hooks.record(c->hooks.user, argv[1], (uint32_t)fps);
}

static bool cmd_replay(EdConsole *c, void *u, int argc, const char *const *argv) {
    (void)u;
    if (argc < 2) { ed_console_log_str(c, ED_CON_LVL_WARN, ED_CON_CAT_GEN, "usage: replay <rec|stop|play|pause|load|save> [path]"); return false; }
    if (!require_hook(c, (const void *)c->hooks.replay, "replay")) return false;
    return c->hooks.replay(c->hooks.user, argv[1], argc >= 3 ? argv[2] : NULL);
}

static bool cmd_stats(EdConsole *c, void *u, int argc, const char *const *argv) {
    (void)u; (void)argc; (void)argv;
    if (!require_hook(c, (const void *)c->hooks.stats, "stats")) return false;
    return c->hooks.stats(c->hooks.user, c);
}

/* -------------------------------------------------------------------------- */
/* 5. Registration, Execution & Lifecycle                                     */
/* -------------------------------------------------------------------------- */

bool ed_console_register_cmd(EdConsole *con, const char *name, const char *usage,
                             const char *desc, EdConCmdFn fn, void *user) {
    if (!con || !name || !name[0] || !fn) return false;
    EdConCmd *slot = NULL;
    for (uint32_t i = 0u; i < con->cmd_count; ++i) {
        if (strcasecmp(con->cmds[i].name, name) == 0) { slot = &con->cmds[i]; break; }
    }
    if (!slot) {
        if (con->cmd_count >= ED_CON_MAX_CMDS) return false;
        slot = &con->cmds[con->cmd_count++];
    }
    copy_cstr(slot->name, sizeof(slot->name), name);
    copy_cstr(slot->usage, sizeof(slot->usage), usage ? usage : "");
    copy_cstr(slot->desc, sizeof(slot->desc), desc ? desc : "");
    slot->fn = fn;
    slot->user = user;
    return true;
}

void ed_console_init(EdConsole *con, const EdConsoleHooks *hooks) {
    if (!con) return;
    memset(con, 0, sizeof(*con));
    con->height_frac = 0.42f;
    con->tall_frac = 0.72f;
    con->auto_scroll = true;
    con->hist_pos = -1;
    con->ac_sel = -1;
    if (hooks) con->hooks = *hooks;

    ed_console_register_cmd(con, "help",             "[filter]",                 "List commands", cmd_help, NULL);
    ed_console_register_cmd(con, "clear",            "",                         "Clear log buffer", cmd_clear, NULL);
    ed_console_register_cmd(con, "echo",             "<text...>",                "Print a line", cmd_echo, NULL);
    ed_console_register_cmd(con, "history",          "",                         "Show command history", cmd_history, NULL);
    ed_console_register_cmd(con, "copy",             "[all]",                    "Copy log to clipboard", cmd_copy, NULL);
    ed_console_register_cmd(con, "cvar",             "[list|reset|name] [val]",  "Inspect or set CVars", cmd_cvar, NULL);
    ed_console_register_cmd(con, "spawn",            "<arch> [n] [dist]",        "Spawn creatures ahead", cmd_spawn, NULL);
    ed_console_register_cmd(con, "horde",            "<N|Nk>",                   "Set Rift horde target", cmd_horde, NULL);
    ed_console_register_cmd(con, "allies",           "<N|Nk>",                   "Set Dawn ally target", cmd_allies, NULL);
    ed_console_register_cmd(con, "clash",            "[count]",                  "Toggle/start 2-faction clash", cmd_clash, NULL);
    ed_console_register_cmd(con, "killall",          "",                         "Clear all creatures", cmd_killall, NULL);
    ed_console_register_cmd(con, "god",              "[on|off]",                 "Toggle God Mode free-fly", cmd_god, NULL);
    ed_console_register_cmd(con, "tp",               "<x> [y] <z>",              "Teleport player", cmd_tp, NULL);
    ed_console_register_cmd(con, "mood",             "<auto|0..4>",              "Override lighting mood", cmd_mood, NULL);
    ed_console_register_cmd(con, "chapter",          "<1..5>",                   "Jump story chapter", cmd_chapter, NULL);
    ed_console_register_cmd(con, "purify",           "<0..3|all>",               "Purify shrine(s)", cmd_purify, NULL);
    ed_console_register_cmd(con, "unlock",           "",                         "Unlock all arrows & upgrades", cmd_unlock, NULL);
    ed_console_register_cmd(con, "boss",             "[1..4]",                   "Trigger finale boss phase", cmd_boss, NULL);
    ed_console_register_cmd(con, "dawn",             "",                         "Trigger Radiant Dawn finale", cmd_dawn, NULL);
    ed_console_register_cmd(con, "orrery",           "[core|0..3]",              "Hit Orrery core or set tier", cmd_orrery, NULL);
    ed_console_register_cmd(con, "timescale",        "<0..8>",                   "Set simulation time scale", cmd_timescale, NULL);
    ed_console_register_cmd(con, "debugview",        "<0..10>",                  "Set shader debug view", cmd_debugview, NULL);
    ed_console_register_cmd(con, "reload_shaders",   "",                         "Hot-reload Metal shaders", cmd_reload_shaders, NULL);
    ed_console_register_cmd(con, "reload_creatures", "",                         "Hot-reload creatures.bcr", cmd_reload_creatures, NULL);
    ed_console_register_cmd(con, "save",             "[path]",                   "Save game/editor state", cmd_save, NULL);
    ed_console_register_cmd(con, "load",             "[path]",                   "Load game/editor state", cmd_load, NULL);
    ed_console_register_cmd(con, "shot",             "[path.png]",               "Capture screenshot", cmd_shot, NULL);
    ed_console_register_cmd(con, "record",           "<out.mp4|stop> [30|60]",   "Start/stop MP4 capture", cmd_record, NULL);
    ed_console_register_cmd(con, "replay",           "<rec|stop|play|load|save>","Control .keys input tape", cmd_replay, NULL);
    ed_console_register_cmd(con, "stats",            "",                         "Print frame/ECS/GPU stats", cmd_stats, NULL);

    ed_console_log_str(con, ED_CON_LVL_INFO, ED_CON_CAT_GEN,
                       "SUNSTRING Dev Console ready — type 'help' or press Tab.");
}

void ed_console_set_hooks(EdConsole *con, const EdConsoleHooks *hooks) {
    if (!con) return;
    if (hooks) con->hooks = *hooks;
    else memset(&con->hooks, 0, sizeof(con->hooks));
}

void ed_console_set_open(EdConsole *con, bool open) {
    if (!con) return;
    con->open = open;
    con->search_focused = false;
    con->ac_open = false;
    con->caret_blink_s = 0.0f;
}

void ed_console_toggle(EdConsole *con, bool toggle_tall) {
    if (!con) return;
    if (toggle_tall) {
        if (!con->open) {
            con->open = true;
            con->tall = true;
        } else {
            con->tall = !con->tall;
        }
    } else {
        con->open = !con->open;
    }
    con->search_focused = false;
    con->ac_open = false;
    con->caret_blink_s = 0.0f;
}

bool ed_console_is_open(const EdConsole *con) { return con && con->open; }
bool ed_console_is_visible(const EdConsole *con) { return con && (con->open || con->open_t > 0.002f); }
bool ed_console_wants_input(const EdConsole *con) { return con && con->open; }

static bool exec_single(EdConsole *con, char *stmt) {
    const char *argv[ED_CON_MAX_ARGS];
    int argc = 0;
    char *p = stmt;
    while (*p && argc < (int)ED_CON_MAX_ARGS) {
        while (*p && isspace((unsigned char)*p)) ++p;
        if (!*p) break;
        if (*p == '"' || *p == '\'') {
            char q = *p++;
            argv[argc++] = p;
            while (*p && *p != q) ++p;
            if (*p == q) *p++ = '\0';
        } else {
            argv[argc++] = p;
            while (*p && !isspace((unsigned char)*p)) ++p;
            if (*p) *p++ = '\0';
        }
    }
    if (argc == 0) return true;

    for (uint32_t i = 0u; i < con->cmd_count; ++i) {
        if (strcasecmp(con->cmds[i].name, argv[0]) == 0) {
            return con->cmds[i].fn(con, con->cmds[i].user, argc, argv);
        }
    }
    /* Direct CVar get/set: `<cvar> [val]` */
    EdCVar *cv = ed_console_find_cvar(con, argv[0]);
    if (cv) {
        if (argc >= 2 && !ed_console_set_cvar_str(con, argv[0], argv[1])) {
            ed_console_log(con, ED_CON_LVL_ERR, ED_CON_CAT_GEN,
                           "Invalid value '%s' for %s", argv[1], cv->name);
            return false;
        }
        char buf[220];
        format_cvar(cv, buf, sizeof(buf));
        ed_console_log(con, ED_CON_LVL_INFO, ED_CON_CAT_GEN, "%s", buf);
        return true;
    }
    if (con->hooks.on_unknown &&
        con->hooks.on_unknown(con->hooks.user, con, argc, argv)) {
        return true;
    }
    ed_console_log(con, ED_CON_LVL_ERR, ED_CON_CAT_GEN,
                   "Unknown command '%s' (try 'help')", argv[0]);
    return false;
}

bool ed_console_exec(EdConsole *con, const char *line) {
    if (!con || !line) return false;
    while (*line && isspace((unsigned char)*line)) ++line;
    if (!*line) return true;

    ed_console_log_str(con, ED_CON_LVL_CMD, ED_CON_CAT_GEN, line);
    con->auto_scroll = true;

    char buf[ED_CON_INPUT_MAX];
    copy_cstr(buf, sizeof(buf), line);

    bool all_ok = true;
    char *p = buf;
    while (*p) {
        char *start = p;
        char quote = 0;
        while (*p) {
            if (!quote && (*p == '"' || *p == '\'')) quote = *p;
            else if (quote && *p == quote) quote = 0;
            else if (!quote && *p == ';') break;
            ++p;
        }
        bool more = (*p == ';');
        if (more) *p++ = '\0';
        if (!exec_single(con, start)) all_ok = false;
        if (!more) break;
    }
    return all_ok;
}

static void push_history(EdConsole *con, const char *line) {
    if (!line || !line[0]) return;
    if (con->hist_count > 0u) {
        uint32_t last = (con->hist_head + ED_CON_HIST_CAP - 1u) % ED_CON_HIST_CAP;
        if (strcmp(con->hist[last], line) == 0) return;
    }
    copy_cstr(con->hist[con->hist_head], ED_CON_INPUT_MAX, line);
    con->hist_head = (con->hist_head + 1u) % ED_CON_HIST_CAP;
    if (con->hist_count < ED_CON_HIST_CAP) con->hist_count++;
}

/* -------------------------------------------------------------------------- */
/* 6. Autocomplete & Prompt Editing                                           */
/* -------------------------------------------------------------------------- */

static void rebuild_autocomplete(EdConsole *con) {
    con->ac_count = 0u;
    con->ac_sel = -1;
    uint32_t end = con->caret <= con->input_len ? con->caret : con->input_len;
    uint32_t start = end;
    while (start > 0u && !isspace((unsigned char)con->input[start - 1u])) --start;
    con->ac_token_start = start;
    uint32_t tlen = end - start;
    const char *tok = con->input + start;

    /* Determine whether we're completing arg 0 or arg 1 of help/cvar. */
    uint32_t first_end = 0u;
    while (first_end < con->input_len && isspace((unsigned char)con->input[first_end])) ++first_end;
    bool is_first = (start <= first_end);
    bool want_cmds = is_first;
    bool want_cvars = is_first;
    if (!is_first) {
        const char *w0 = con->input + first_end;
        if (strncasecmp(w0, "help ", 5) == 0) want_cmds = true;
        else if (strncasecmp(w0, "cvar ", 5) == 0) want_cvars = true;
    }
    if (!want_cmds && !want_cvars) return;

    if (want_cmds) {
        for (uint32_t i = 0u; i < con->cmd_count && con->ac_count < ED_CON_MAX_MATCHES; ++i) {
            if (tlen == 0u || strncasecmp(con->cmds[i].name, tok, tlen) == 0) {
                copy_cstr(con->ac_items[con->ac_count++], 40u, con->cmds[i].name);
            }
        }
    }
    if (want_cvars) {
        for (uint32_t i = 0u; i < con->cvar_count && con->ac_count < ED_CON_MAX_MATCHES; ++i) {
            if (tlen == 0u || strncasecmp(con->cvars[i].name, tok, tlen) == 0) {
                copy_cstr(con->ac_items[con->ac_count++], 40u, con->cvars[i].name);
            }
        }
    }
}

static void replace_token(EdConsole *con, const char *rep, size_t rlen, bool add_space) {
    uint32_t start = con->ac_token_start;
    uint32_t end = con->caret;
    if (start > end || end > con->input_len) return;
    size_t tail_len = con->input_len - end;
    size_t extra = (add_space && (tail_len == 0u || con->input[end] != ' ')) ? 1u : 0u;
    if (start + rlen + extra + tail_len + 1u > ED_CON_INPUT_MAX) return;
    memmove(con->input + start + rlen + extra, con->input + end, tail_len + 1u);
    memcpy(con->input + start, rep, rlen);
    if (extra) con->input[start + rlen] = ' ';
    con->input_len = (uint32_t)(start + rlen + extra + tail_len);
    con->caret = (uint32_t)(start + rlen + extra);
}

static void handle_tab(EdConsole *con, bool reverse) {
    if (!con->ac_open) {
        rebuild_autocomplete(con);
        if (con->ac_count == 0u) return;
        if (con->ac_count == 1u) {
            replace_token(con, con->ac_items[0], strlen(con->ac_items[0]), true);
            con->ac_open = false;
            return;
        }
        /* Complete longest common prefix first. */
        size_t lcp = strlen(con->ac_items[0]);
        for (uint32_t i = 1u; i < con->ac_count; ++i) {
            size_t k = 0u;
            while (k < lcp && tolower((unsigned char)con->ac_items[i][k]) ==
                              tolower((unsigned char)con->ac_items[0][k])) {
                ++k;
            }
            lcp = k;
        }
        uint32_t cur_len = con->caret - con->ac_token_start;
        if (lcp > cur_len) {
            replace_token(con, con->ac_items[0], lcp, false);
        }
        con->ac_open = true;
        con->ac_sel = 0;
        return;
    }
    if (con->ac_count == 0u) { con->ac_open = false; return; }
    int n = (int)con->ac_count;
    con->ac_sel = reverse ? ((con->ac_sel - 1 + n) % n) : ((con->ac_sel + 1) % n);
    const char *pick = con->ac_items[con->ac_sel];
    replace_token(con, pick, strlen(pick), false);
}

static void insert_text(char *buf, uint32_t *len, uint32_t *caret, uint32_t cap,
                        const char *txt, uint32_t tlen) {
    for (uint32_t i = 0u; i < tlen; ++i) {
        unsigned char c = (unsigned char)txt[i];
        if (c < 0x20u || c == 0x7Fu || c == '`' || c == '~') continue;
        if (*len + 1u >= cap) break;
        uint32_t pos = caret ? *caret : *len;
        if (pos > *len) pos = *len;
        memmove(buf + pos + 1u, buf + pos, (*len - pos) + 1u);
        buf[pos] = (char)c;
        (*len)++;
        if (caret) *caret = pos + 1u;
    }
}

static void handle_console_keys(EdConsole *con, const EdInput *in) {
    if (!in) return;
    bool cmd = (in->mods & ED_MOD_CMD) != 0u;
    bool ctrl = (in->mods & ED_MOD_CTRL) != 0u;
    bool shift = (in->mods & ED_MOD_SHIFT) != 0u;

    if (con->search_focused) {
        if (ed_ui_key_pressed(in, ED_KEY_ESC) || ed_ui_key_pressed(in, ED_KEY_RETURN)) {
            if (ed_ui_key_pressed(in, ED_KEY_ESC) && con->search_len > 0u) {
                con->search[0] = '\0';
                con->search_len = 0u;
            } else {
                con->search_focused = false;
            }
            return;
        }
        if (ed_ui_key_pressed(in, ED_KEY_BACKSPACE) && con->search_len > 0u) {
            con->search[--con->search_len] = '\0';
        }
        if (!cmd && !ctrl && in->text_len > 0u) {
            uint32_t tl = in->text_len > 32u ? 32u : in->text_len;
            insert_text(con->search, &con->search_len, NULL, sizeof(con->search),
                        in->text_utf8, tl);
        }
        return;
    }

    if (ed_ui_key_pressed(in, ED_KEY_ESC)) {
        if (con->ac_open) con->ac_open = false;
        else ed_console_set_open(con, false);
        return;
    }
    if (ed_ui_key_pressed(in, ED_KEY_TAB)) {
        handle_tab(con, shift);
        con->caret_blink_s = 0.0f;
        return;
    }
    if (ed_ui_key_pressed(in, ED_KEY_RETURN)) {
        if (con->input_len > 0u) {
            char line[ED_CON_INPUT_MAX];
            copy_cstr(line, sizeof(line), con->input);
            push_history(con, line);
            con->input[0] = '\0';
            con->input_len = 0u;
            con->caret = 0u;
            con->hist_pos = -1;
            con->ac_open = false;
            (void)ed_console_exec(con, line);
        }
        con->caret_blink_s = 0.0f;
        return;
    }
    if (ed_ui_key_pressed(in, ED_KEY_UP)) {
        if (con->hist_count > 0u) {
            if (con->hist_pos < 0) {
                copy_cstr(con->hist_draft, sizeof(con->hist_draft), con->input);
                con->hist_pos = 0;
            } else if ((uint32_t)(con->hist_pos + 1) < con->hist_count) {
                con->hist_pos++;
            }
            uint32_t idx = (con->hist_head + ED_CON_HIST_CAP - 1u - (uint32_t)con->hist_pos) % ED_CON_HIST_CAP;
            copy_cstr(con->input, sizeof(con->input), con->hist[idx]);
            con->input_len = (uint32_t)strlen(con->input);
            con->caret = con->input_len;
            con->ac_open = false;
            con->caret_blink_s = 0.0f;
        }
        return;
    }
    if (ed_ui_key_pressed(in, ED_KEY_DOWN)) {
        if (con->hist_pos >= 0) {
            con->hist_pos--;
            if (con->hist_pos < 0) {
                copy_cstr(con->input, sizeof(con->input), con->hist_draft);
            } else {
                uint32_t idx = (con->hist_head + ED_CON_HIST_CAP - 1u - (uint32_t)con->hist_pos) % ED_CON_HIST_CAP;
                copy_cstr(con->input, sizeof(con->input), con->hist[idx]);
            }
            con->input_len = (uint32_t)strlen(con->input);
            con->caret = con->input_len;
            con->ac_open = false;
            con->caret_blink_s = 0.0f;
        }
        return;
    }
    if (ed_ui_key_pressed(in, ED_KEY_LEFT) && con->caret > 0u) {
        con->caret = cmd ? 0u : (con->caret - 1u);
        con->ac_open = false;
        con->caret_blink_s = 0.0f;
    }
    if (ed_ui_key_pressed(in, ED_KEY_RIGHT) && con->caret < con->input_len) {
        con->caret = cmd ? con->input_len : (con->caret + 1u);
        con->ac_open = false;
        con->caret_blink_s = 0.0f;
    }
    if (ctrl && ed_ui_key_pressed(in, ED_KEY_A)) { con->caret = 0u; }
    if (ctrl && ed_ui_key_pressed(in, ED_KEY_E)) { con->caret = con->input_len; }
    if (ctrl && ed_ui_key_pressed(in, ED_KEY_U)) {
        memmove(con->input, con->input + con->caret, (con->input_len - con->caret) + 1u);
        con->input_len -= con->caret;
        con->caret = 0u;
        con->ac_open = false;
    }
    if (ctrl && ed_ui_key_pressed(in, ED_KEY_K)) {
        con->input[con->caret] = '\0';
        con->input_len = con->caret;
        con->ac_open = false;
    }
    if (ctrl && ed_ui_key_pressed(in, ED_KEY_L)) {
        ed_console_clear(con);
    }
    if (cmd && ed_ui_key_pressed(in, ED_KEY_V)) {
        @autoreleasepool {
            NSString *s = [[NSPasteboard generalPasteboard] stringForType:NSPasteboardTypeString];
            const char *u8 = s.UTF8String;
            if (u8) {
                insert_text(con->input, &con->input_len, &con->caret,
                            ED_CON_INPUT_MAX, u8, (uint32_t)strlen(u8));
                con->ac_open = false;
            }
        }
        return;
    }
    if (ed_ui_key_pressed(in, ED_KEY_BACKSPACE) && con->caret > 0u) {
        if (cmd) {
            memmove(con->input, con->input + con->caret, (con->input_len - con->caret) + 1u);
            con->input_len -= con->caret;
            con->caret = 0u;
        } else {
            memmove(con->input + con->caret - 1u, con->input + con->caret,
                    (con->input_len - con->caret) + 1u);
            con->caret--;
            con->input_len--;
        }
        con->ac_open = false;
        con->caret_blink_s = 0.0f;
    }
    if (ed_ui_key_pressed(in, ED_KEY_DELETE) && con->caret < con->input_len) {
        memmove(con->input + con->caret, con->input + con->caret + 1u,
                (con->input_len - con->caret));
        con->input_len--;
        con->ac_open = false;
        con->caret_blink_s = 0.0f;
    }
    if (!cmd && !ctrl && in->text_len > 0u) {
        uint32_t tl = in->text_len > 32u ? 32u : in->text_len;
        insert_text(con->input, &con->input_len, &con->caret,
                    ED_CON_INPUT_MAX, in->text_utf8, tl);
        con->ac_open = false;
        con->caret_blink_s = 0.0f;
    }
}

/* -------------------------------------------------------------------------- */
/* 7. Per-Frame Tick & Slide-Down Overlay Draw                                */
/* -------------------------------------------------------------------------- */

bool ed_console_tick_and_draw(EdConsole *con, const EdInput *in, float dt, bool allow_toggle) {
    if (!con) return false;
    float cdt = (isfinite(dt) && dt > 0.0f) ? fminf(dt, 0.1f) : 0.0f;
    con->now_s += cdt;
    con->caret_blink_s += cdt;

    bool toggled_this_frame = false;
    if (allow_toggle && in && ed_ui_key_pressed(in, ED_KEY_GRAVE)) {
        bool shift = (in->mods & ED_MOD_SHIFT) != 0u;
        ed_console_toggle(con, shift);
        toggled_this_frame = true;
    }

    float target = con->open ? 1.0f : 0.0f;
    float k = 1.0f - expf(-ED_UI_DECAY_RATE * cdt);
    con->open_t += (target - con->open_t) * k;
    if (fabsf(target - con->open_t) < 0.0015f) con->open_t = target;

    if (con->open && !toggled_this_frame) {
        handle_console_keys(con, in);
    }
    if (con->open_t <= 0.002f) return con->open;

    EdVec2 sz = ed_ui_get_size_pt();
    if (sz.x < 120.0f || sz.y < 100.0f) return con->open;
    float dpr = ed_ui_get_dpr();
    float frac = con->tall ? con->tall_frac : con->height_frac;
    if (frac < 0.25f) frac = 0.25f;
    if (frac > 0.80f) frac = 0.80f;
    float panel_h = ed_ui_snap_pt(fmaxf(160.0f, sz.y * frac), dpr);
    float panel_y = ed_ui_snap_pt(-panel_h * (1.0f - con->open_t), dpr);
    EdRect panel = { 0.0f, panel_y, sz.x, panel_h };

    EdUiLayer prev_layer = ed_ui_get_layer();
    ed_ui_set_layer(ED_LAYER_OVERLAY);
    ed_ui_push_id_str("ed_console");
    ed_ui_push_clip((EdRect){ 0.0f, 0.0f, sz.x, sz.y });

    /* Backdrop shadow, obsidian-slate body & golden-hour bottom accent */
    ed_ui_draw_shadow(panel, 0.0f, 18.0f, 0.0f, 6.0f, ED_COL_SHADOW);
    ed_ui_draw_rect(panel, 0.0f, 0xF20E1015u, 0u, 0.0f);
    ed_ui_draw_line((EdVec2){ 0.0f, panel_y + panel_h - 0.5f },
                    (EdVec2){ sz.x, panel_y + panel_h - 0.5f },
                    1.5f, ED_COL_GOLD, false);

    /* Header bar: title + 7 filter chips + search + Copy + Clear + Close */
    const float hdr_h = 30.0f;
    const float prm_h = 30.0f;
    EdRect hdr = { 0.0f, panel_y, sz.x, hdr_h };
    ed_ui_draw_rect(hdr, 0.0f, 0xFF151820u, 0u, 0.0f);
    ed_ui_draw_line((EdVec2){ 0.0f, panel_y + hdr_h },
                    (EdVec2){ sz.x, panel_y + hdr_h }, 1.0f, ED_COL_BORDER, false);

    float cx = 10.0f;
    ed_ui_label_at((EdRect){ cx, panel_y, 70.0f, hdr_h }, "CONSOLE",
                   ED_FONT_UI_SEMI, ED_COL_GOLD, -1);
    cx += 68.0f;

    static const char *const kFiltLbl[ED_CON_FILT_COUNT] = {
        "ALL", "INFO", "WARN", "ERR", "SHADER", "ECS", "AUDIO"
    };
    for (int i = 0; i < (int)ED_CON_FILT_COUNT; ++i) {
        float cw = ed_ui_measure_text(kFiltLbl[i], ED_FONT_UI_SM) + 14.0f;
        EdRect cr = { cx, panel_y + 5.0f, cw, 20.0f };
        if (cr.x + cr.w > sz.x - 240.0f) break;
        bool sel = ((int)con->filter == i);
        bool hov = con->open && in && ed_ui_rect_contains(cr, in->mx, in->my);
        uint32_t bg = sel ? 0x3A5E9EFFu : (hov ? ED_COL_HOVER : ED_COL_RAISED);
        uint32_t bd = sel ? ED_COL_ACCENT : ED_COL_BORDER;
        ed_ui_draw_rect(cr, 4.0f, bg, bd, 1.0f);
        ed_ui_label_at(cr, kFiltLbl[i], ED_FONT_UI_SM,
                       sel ? ED_COL_TEXT_PRIMARY : ED_COL_TEXT_SECONDARY, 0);
        if (hov && (in->pressed & ED_MB_LEFT)) {
            con->filter = (EdConFilter)i;
            con->auto_scroll = true;
        }
        cx += cw + 4.0f;
    }

    /* Right-aligned header actions */
    float rx = sz.x - 10.0f;
    EdRect close_r = { rx - 24.0f, panel_y + 5.0f, 24.0f, 20.0f }; rx -= 28.0f;
    EdRect clr_r   = { rx - 46.0f, panel_y + 5.0f, 46.0f, 20.0f }; rx -= 50.0f;
    EdRect copy_r  = { rx - 46.0f, panel_y + 5.0f, 46.0f, 20.0f }; rx -= 52.0f;
    float srch_w   = fminf(160.0f, fmaxf(70.0f, rx - cx - 8.0f));
    EdRect srch_r  = { rx - srch_w, panel_y + 5.0f, srch_w, 20.0f };

    if (ed_ui_button_at(close_r, "x", ED_BTN_GHOST)) ed_console_set_open(con, false);
    if (ed_ui_button_at(clr_r, "Clear", ED_BTN_GHOST)) ed_console_clear(con);
    if (ed_ui_button_at(copy_r, "Copy", ED_BTN_DEFAULT)) {
        if (ed_console_copy_log(con, true)) ed_ui_toast(ED_TOAST_OK, "Console log copied");
    }

    if (srch_w >= 70.0f) {
        bool s_hov = con->open && in && ed_ui_rect_contains(srch_r, in->mx, in->my);
        if (con->open && in && (in->pressed & ED_MB_LEFT)) {
            if (s_hov) con->search_focused = true;
            else if (ed_ui_rect_contains(panel, in->mx, in->my)) con->search_focused = false;
        }
        ed_ui_draw_rect(srch_r, 4.0f, ED_COL_INPUT_WELL,
                        con->search_focused ? ED_COL_ACCENT : ED_COL_BORDER, 1.0f);
        const char *stxt = con->search_len > 0u ? con->search : "Filter...";
        ed_ui_label_at((EdRect){ srch_r.x + 6.0f, srch_r.y, srch_r.w - 12.0f, srch_r.h },
                       stxt, ED_FONT_UI_SM,
                       con->search_len > 0u ? ED_COL_TEXT_PRIMARY : ED_COL_TEXT_MUTED, -1);
    }

    /* Filtered log index list */
    uint16_t vis[ED_CON_LOG_CAP];
    uint32_t vis_n = 0u;
    uint32_t start = (con->log_count < ED_CON_LOG_CAP) ? 0u : con->log_head;
    for (uint32_t i = 0u; i < con->log_count; ++i) {
        uint32_t slot = (start + i) % ED_CON_LOG_CAP;
        if (line_matches_filter(con, &con->lines[slot])) {
            vis[vis_n++] = (uint16_t)slot;
        }
    }

    /* Log viewport */
    const float row_h = 16.0f;
    EdRect log_r = { 0.0f, panel_y + hdr_h, sz.x, fmaxf(20.0f, panel_h - hdr_h - prm_h) };
    float total_h = (float)vis_n * row_h + 8.0f;
    float max_scroll = fmaxf(0.0f, total_h - log_r.h);

    if (con->open && in && ed_ui_rect_contains(log_r, in->mx, in->my) && fabsf(in->scroll_y) > 0.001f) {
        float step = in->precise_scroll ? in->scroll_y : (in->scroll_y * row_h * 3.0f);
        con->scroll_y -= step;
        if (con->scroll_y < 0.0f) con->scroll_y = 0.0f;
        if (con->scroll_y >= max_scroll - 2.0f) {
            con->scroll_y = max_scroll;
            con->auto_scroll = true;
        } else {
            con->auto_scroll = false;
        }
    }
    if (con->auto_scroll || con->scroll_y > max_scroll) con->scroll_y = max_scroll;

    ed_ui_push_clip(log_r);
    int32_t first = (int32_t)floorf(fmaxf(0.0f, con->scroll_y - 4.0f) / row_h);
    int32_t last = first + (int32_t)ceilf(log_r.h / row_h) + 2;
    if (first < 0) first = 0;
    if (last > (int32_t)vis_n) last = (int32_t)vis_n;

    for (int32_t i = first; i < last; ++i) {
        const EdConLogLine *ln = &con->lines[vis[i]];
        float ly = log_r.y + 4.0f + (float)i * row_h - con->scroll_y;
        char ts[16];
        snprintf(ts, sizeof(ts), "%6.1f", (double)ln->time_s);
        ed_ui_label_at((EdRect){ 8.0f, ly, 46.0f, row_h }, ts,
                       ED_FONT_MONO, ED_COL_TEXT_DISABLED, 1);
        uint32_t tc = level_color(ln->level, ln->cat);
        ed_ui_label_at((EdRect){ 60.0f, ly, 28.0f, row_h },
                       level_tag(ln->level, ln->cat), ED_FONT_MONO, tc, -1);
        uint32_t msg_col = (ln->level == ED_CON_LVL_INFO) ? ED_COL_TEXT_PRIMARY : tc;
        ed_ui_label_at((EdRect){ 92.0f, ly, fmaxf(20.0f, sz.x - 106.0f), row_h },
                       ln->text, ED_FONT_MONO, msg_col, -1);
    }
    if (max_scroll > 1.0f) {
        float thumb_h = fmaxf(18.0f, log_r.h * (log_r.h / total_h));
        float thumb_y = log_r.y + (log_r.h - thumb_h) * (con->scroll_y / max_scroll);
        ed_ui_draw_rect((EdRect){ sz.x - 6.0f, thumb_y, 4.0f, thumb_h },
                        2.0f, 0x55FFFFFFu, 0u, 0.0f);
    }
    ed_ui_pop_clip();

    /* Prompt bar */
    EdRect prm = { 0.0f, panel_y + panel_h - prm_h, sz.x, prm_h };
    ed_ui_draw_rect(prm, 0.0f, ED_COL_INPUT_WELL, 0u, 0.0f);
    ed_ui_draw_line((EdVec2){ 0.0f, prm.y }, (EdVec2){ sz.x, prm.y }, 1.0f, ED_COL_BORDER, false);
    ed_ui_label_at((EdRect){ 10.0f, prm.y, 16.0f, prm_h }, ">", ED_FONT_MONO, ED_COL_GOLD, -1);

    EdRect inp_r = { 26.0f, prm.y, fmaxf(40.0f, sz.x - 110.0f), prm_h };
    if (con->input_len == 0u) {
        ed_ui_label_at(inp_r, "Enter command or cvar (Tab to complete, ` to close)...",
                       ED_FONT_MONO, ED_COL_TEXT_MUTED, -1);
    } else {
        ed_ui_label_at(inp_r, con->input, ED_FONT_MONO, ED_COL_TEXT_PRIMARY, -1);
    }

    /* Blinking caret */
    if (con->open && !con->search_focused && fmodf(con->caret_blink_s, 1.0f) < 0.55f) {
        char prefix[ED_CON_INPUT_MAX];
        uint32_t cp = con->caret <= con->input_len ? con->caret : con->input_len;
        memcpy(prefix, con->input, cp);
        prefix[cp] = '\0';
        float cw = ed_ui_measure_text(prefix, ED_FONT_MONO);
        float kx = ed_ui_snap_pt(inp_r.x + cw, dpr);
        ed_ui_draw_line((EdVec2){ kx, prm.y + 6.0f },
                        (EdVec2){ kx, prm.y + prm_h - 6.0f },
                        1.5f, ED_COL_GOLD, false);
    }

    /* Line count indicator */
    char cnt_lbl[32];
    snprintf(cnt_lbl, sizeof(cnt_lbl), "%u/%u", vis_n, con->log_count);
    ed_ui_label_at((EdRect){ sz.x - 78.0f, prm.y, 68.0f, prm_h },
                   cnt_lbl, ED_FONT_MONO, ED_COL_TEXT_MUTED, 1);

    /* Autocomplete popup above prompt */
    if (con->open && con->ac_open && con->ac_count > 0u) {
        uint32_t show = con->ac_count > 8u ? 8u : con->ac_count;
        float ph = (float)show * 20.0f + 6.0f;
        float pw = 240.0f;
        EdRect pop = { 24.0f, fmaxf(panel_y + hdr_h + 2.0f, prm.y - ph - 2.0f), pw, ph };
        ed_ui_draw_shadow(pop, 6.0f, 10.0f, 0.0f, 3.0f, ED_COL_SHADOW);
        ed_ui_draw_rect(pop, 6.0f, ED_COL_SURFACE, ED_COL_ACCENT, 1.0f);
        for (uint32_t i = 0u; i < show; ++i) {
            EdRect ir = { pop.x + 3.0f, pop.y + 3.0f + (float)i * 20.0f, pw - 6.0f, 20.0f };
            bool sel = ((int32_t)i == con->ac_sel);
            bool hov = in && ed_ui_rect_contains(ir, in->mx, in->my);
            if (sel || hov) ed_ui_draw_rect(ir, 3.0f, 0x3A5E9EFFu, 0u, 0.0f);
            ed_ui_label_at((EdRect){ ir.x + 6.0f, ir.y, ir.w - 12.0f, ir.h },
                           con->ac_items[i], ED_FONT_MONO,
                           sel ? ED_COL_TEXT_PRIMARY : ED_COL_TEXT_SECONDARY, -1);
            if (hov && (in->pressed & ED_MB_LEFT)) {
                replace_token(con, con->ac_items[i], strlen(con->ac_items[i]), true);
                con->ac_open = false;
            }
        }
    }

    ed_ui_pop_clip();
    ed_ui_pop_id();
    ed_ui_set_layer(prev_layer);
    return con->open;
}
