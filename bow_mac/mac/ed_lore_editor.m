/*
 * SUNSTRING — In-Engine Story, Lore & Stele Writer (`ed_lore_editor.m`)
 *
 * Compiles cleanly with zero warnings under:
 *   clang -std=c23 -fobjc-arc -O3 -Wall -Wextra -Werror -I bow_mac/mac -c
 */

#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>

#include "ed_lore_editor.h"

#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

/* -------------------------------------------------------------------------- */
/* 1. Dark-Obsidian & Antique-Gold Palette (sRGB 0xAARRGGBB)                  */
/* -------------------------------------------------------------------------- */

#define LE_COL_VOID          0xFF09070Bu
#define LE_COL_OBSIDIAN      0xFF0D0B10u
#define LE_COL_PANEL         0xFF131017u
#define LE_COL_CARD          0xFF18141Du
#define LE_COL_CARD_SEL      0xFF241C23u
#define LE_COL_CARD_HOV      0xFF1F1924u
#define LE_COL_HEADER_BG     0xFF110E14u
#define LE_COL_WELL          0xFF0B090Eu

#define LE_COL_GOLD_BRIGHT   0xFFF5C96Bu
#define LE_COL_GOLD          0xFFD4A24Cu
#define LE_COL_GOLD_DIM      0xFF8C6B32u
#define LE_COL_GOLD_LINE     0x6ED4A24Cu
#define LE_COL_GOLD_SUBTLE   0x33D4A24Cu
#define LE_COL_GOLD_BG       0x29D4A24Cu
#define LE_COL_BRONZE_LINE   0xFF4A3820u

#define LE_COL_IVORY         0xFFF4ECDEu
#define LE_COL_STONE         0xFFB8AC9Bu
#define LE_COL_ASH           0xFF756B61u
#define LE_COL_ASH_DIM       0xFF4A433Du

#define LE_COL_SEL_BG        0x4FD4A24Cu
#define LE_COL_OK            0xFF6EE7B7u
#define LE_COL_OK_BG         0x226EE7B7u
#define LE_COL_OK_LINE       0x556EE7B7u
#define LE_COL_WARN          0xFFF5B041u
#define LE_COL_WARN_BG       0x2EF5B041u
#define LE_COL_WARN_LINE     0x70F5B041u
#define LE_COL_ERR           0xFFF0646Bu
#define LE_COL_ERR_BG        0x33C93B42u
#define LE_COL_ERR_LINE      0x77C93B42u
#define LE_COL_SHADOW        0x99000000u
#define LE_COL_SCROLL_TRK    0x14FFFFFFu
#define LE_COL_SCROLL_THM    0x55D4A24Cu
#define LE_COL_BANNER_BG     0xE60C0A0Fu
#define LE_COL_HORIZON_GLOW  0x24D4A24Cu

/* -------------------------------------------------------------------------- */
/* 2. Category Metadata & Small Helpers                                       */
/* -------------------------------------------------------------------------- */

static const char *const k_cat_names[ED_LORE_CAT_COUNT] = {
    "Chapter", "Shrine", "Stele / Relic", "Secret",
    "Boss", "Dawn Host", "Prompt", "Ending"
};

static const char *const k_cat_short[ED_LORE_CAT_COUNT] = {
    "CH", "SHR", "STL", "SEC", "BOS", "DWN", "PRM", "END"
};

static const char *const k_cat_keys[ED_LORE_CAT_COUNT] = {
    "chapters", "shrines", "monoliths", "secrets",
    "bosses", "dawn", "prompts", "endings"
};

static const char *const k_filter_labels[ED_LORE_FILTER_COUNT] = {
    "All Categories",
    "Chapters",
    "Shrines",
    "Steles & Relics",
    "Secrets",
    "Bosses",
    "Dawn Hosts",
    "Prompts",
    "Endings"
};

static const char *const k_prev_labels[ED_LORE_PREV_COUNT] = {
    "Stele Card", "Codex Page", "Subtitle Banner"
};

static const uint32_t k_cat_default_base_id[ED_LORE_CAT_COUNT] = {
    1u, 10u, 20u, 40u, 50u, 70u, 60u, 1u
};

static const uint32_t k_cat_accent[ED_LORE_CAT_COUNT] = {
    0xFFF5C96Bu, /* chapter */
    0xFFE8742Cu, /* shrine */
    0xFFD4A24Cu, /* monolith */
    0xFFA56EE0u, /* secret */
    0xFFF0646Bu, /* boss */
    0xFFF7E7C4u, /* dawn */
    0xFFB8AC9Bu, /* prompt */
    0xFFF2BC49u  /* ending */
};

static float le_clampf(float v, float lo, float hi) {
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

static float le_hairline(void) {
    float dpr = ed_ui_get_dpr();
    return dpr > 1.0f ? (1.0f / dpr) : 1.0f;
}

static void le_copy(char *dst, size_t cap, const char *src) {
    if (!dst || cap == 0u) return;
    if (!src) { dst[0] = '\0'; return; }
    size_t n = strlen(src);
    if (n >= cap) {
        n = cap - 1u;
        /* Avoid splitting a trailing UTF-8 multibyte sequence. */
        while (n > 0u && ((unsigned char)src[n] & 0xC0u) == 0x80u) {
            --n;
        }
    }
    memcpy(dst, src, n);
    dst[n] = '\0';
}

static void le_copy_ns(char *dst, size_t cap, id obj) {
    if (!dst || cap == 0u) return;
    if ([obj isKindOfClass:[NSString class]]) {
        const char *cs = [(NSString *)obj UTF8String];
        le_copy(dst, cap, cs ? cs : "");
    } else {
        dst[0] = '\0';
    }
}

static NSString *le_ns(const char *s) {
    if (!s) return @"";
    NSString *r = [NSString stringWithUTF8String:s];
    return r ? r : @"";
}

static void le_set_status(EdLoreEditor *ed, bool is_err, const char *fmt, ...)
    __attribute__((format(printf, 3, 4)));

static void le_set_status(EdLoreEditor *ed, bool is_err, const char *fmt, ...) {
    if (!ed || !fmt) return;
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(ed->status, sizeof(ed->status), fmt, ap);
    va_end(ap);
    ed->status_is_err  = is_err;
    ed->status_timer_s = is_err ? 6.0f : 3.5f;
}

static bool le_is_utf8_cont(unsigned char c) {
    return (c & 0xC0u) == 0x80u;
}

static uint32_t le_utf8_prev(const char *s, uint32_t pos) {
    if (pos == 0u) return 0u;
    uint32_t p = pos - 1u;
    while (p > 0u && le_is_utf8_cont((unsigned char)s[p])) --p;
    return p;
}

static uint32_t le_utf8_next(const char *s, uint32_t len, uint32_t pos) {
    if (pos >= len) return len;
    uint32_t p = pos + 1u;
    while (p < len && le_is_utf8_cont((unsigned char)s[p])) ++p;
    return p;
}

static uint32_t le_utf8_snap(const char *s, uint32_t len, uint32_t pos) {
    if (pos >= len) return len;
    while (pos > 0u && le_is_utf8_cont((unsigned char)s[pos])) --pos;
    return pos;
}

static bool le_is_word_byte(unsigned char c) {
    return c >= 0x80u || isalnum(c) || c == '_' || c == '\'' || c == '-';
}

static bool le_is_space_byte(unsigned char c) {
    return c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\v' || c == '\f';
}

static bool le_ascii_icontains(const char *hay, const char *needle) {
    if (!hay || !needle) return false;
    if (needle[0] == '\0') return true;
    size_t nlen = strlen(needle);
    for (const char *p = hay; *p != '\0'; ++p) {
        size_t i = 0u;
        while (i < nlen && p[i] != '\0') {
            unsigned char a = (unsigned char)p[i];
            unsigned char b = (unsigned char)needle[i];
            if (tolower(a) != tolower(b)) break;
            ++i;
        }
        if (i == nlen) return true;
    }
    return false;
}

/* Matches "blue crystal" allowing any run of ASCII whitespace between words. */
static bool le_contains_blue_crystal(const char *hay) {
    if (!hay) return false;
    static const char k_a[] = "blue";
    static const char k_b[] = "crystal";
    for (const char *p = hay; *p != '\0'; ++p) {
        size_t i = 0u;
        while (i < 4u && p[i] != '\0' &&
               tolower((unsigned char)p[i]) == (unsigned char)k_a[i]) {
            ++i;
        }
        if (i != 4u) continue;
        const char *q = p + 4;
        if (!le_is_space_byte((unsigned char)*q)) continue;
        while (le_is_space_byte((unsigned char)*q)) ++q;
        size_t j = 0u;
        while (j < 7u && q[j] != '\0' &&
               tolower((unsigned char)q[j]) == (unsigned char)k_b[j]) {
            ++j;
        }
        if (j == 7u) return true;
    }
    return false;
}

static bool le_parse_uint(const char *s, uint32_t *out) {
    if (!s || s[0] == '\0') return false;
    uint64_t v = 0u;
    for (const char *p = s; *p != '\0'; ++p) {
        if (*p < '0' || *p > '9') return false;
        v = v * 10u + (uint64_t)(*p - '0');
        if (v > 0xFFFFFFFFULL) return false;
    }
    if (out) *out = (uint32_t)v;
    return true;
}

static const char *le_entry_badge(const EdLoreEntry *e) {
    if (!e) return "";
    if (e->category == ED_LORE_CAT_MONOLITH) {
        uint32_t n = 0u;
        if (le_parse_uint(e->id, &n) && n >= 21u && n <= 30u) {
            return "RLC";
        }
        return "STL";
    }
    return ed_lore_category_short(e->category);
}

const char *ed_lore_category_name(EdLoreCategory cat) {
    return (uint32_t)cat < ED_LORE_CAT_COUNT ? k_cat_names[cat] : "Unknown";
}

const char *ed_lore_category_short(EdLoreCategory cat) {
    return (uint32_t)cat < ED_LORE_CAT_COUNT ? k_cat_short[cat] : "???";
}

const char *ed_lore_category_json_key(EdLoreCategory cat) {
    return (uint32_t)cat < ED_LORE_CAT_COUNT ? k_cat_keys[cat] : "";
}

static EdLoreEntry *le_sel(EdLoreEditor *ed) {
    if (!ed || !ed->entries || ed->selected < 0 || (uint32_t)ed->selected >= ed->count) {
        return NULL;
    }
    return &ed->entries[ed->selected];
}

static const EdLoreEntry *le_sel_const(const EdLoreEditor *ed) {
    if (!ed || !ed->entries || ed->selected < 0 || (uint32_t)ed->selected >= ed->count) {
        return NULL;
    }
    return &ed->entries[ed->selected];
}

static void le_clamp_caret(EdLoreEditor *ed, const EdLoreEntry *e) {
    if (!ed || !e) return;
    uint32_t len = (uint32_t)strlen(e->body);
    ed->caret      = le_utf8_snap(e->body, len, ed->caret);
    ed->sel_anchor = le_utf8_snap(e->body, len, ed->sel_anchor);
}

static void le_sel_range(const EdLoreEditor *ed, uint32_t len, uint32_t *lo, uint32_t *hi) {
    uint32_t a = ed->sel_anchor > len ? len : ed->sel_anchor;
    uint32_t b = ed->caret > len ? len : ed->caret;
    if (a <= b) { *lo = a; *hi = b; }
    else        { *lo = b; *hi = a; }
}

static void le_clear_undo(EdLoreEditor *ed) {
    if (!ed) return;
    ed->undo_count     = 0u;
    ed->redo_count     = 0u;
    ed->last_edit_kind = 0u;
    const EdLoreEntry *e = le_sel_const(ed);
    ed->undo_entry_uid = e ? e->uid : 0u;
}

static bool le_entries_equal(const EdLoreEntry *a, const EdLoreEntry *b) {
    if (!a || !b) return false;
    return a->category == b->category &&
           strcmp(a->id, b->id) == 0 &&
           strcmp(a->act, b->act) == 0 &&
           strcmp(a->title, b->title) == 0 &&
           strcmp(a->subtitle, b->subtitle) == 0 &&
           strcmp(a->body, b->body) == 0;
}

static const EdLoreEntry *le_find_saved(const EdLoreEditor *ed, uint32_t uid) {
    if (!ed || !ed->saved || uid == 0u) return NULL;
    for (uint32_t i = 0u; i < ed->saved_count; ++i) {
        if (ed->saved[i].uid == uid) return &ed->saved[i];
    }
    return NULL;
}

static void le_snapshot_saved(EdLoreEditor *ed) {
    if (!ed || !ed->entries || !ed->saved) return;
    ed->saved_count = ed->count;
    if (ed->count > 0u) {
        memcpy(ed->saved, ed->entries, (size_t)ed->count * sizeof(EdLoreEntry));
    }
}

static void le_set_raw_json(EdLoreEditor *ed, const void *bytes, size_t len) {
    if (!ed) return;
    free(ed->raw_json);
    ed->raw_json     = NULL;
    ed->raw_json_len = 0u;
    if (!bytes || len == 0u) return;
    char *buf = (char *)malloc(len + 1u);
    if (!buf) return;
    memcpy(buf, bytes, len);
    buf[len]         = '\0';
    ed->raw_json     = buf;
    ed->raw_json_len = len;
}

/* -------------------------------------------------------------------------- */
/* 3. Lifecycle & Callbacks                                                   */
/* -------------------------------------------------------------------------- */

bool ed_lore_editor_init(EdLoreEditor *ed, const char *path_or_null, bool load_now) {
    if (!ed) return false;
    memset(ed, 0, sizeof(*ed));

    ed->entries = (EdLoreEntry *)calloc(ED_LORE_MAX_ENTRIES, sizeof(EdLoreEntry));
    ed->saved   = (EdLoreEntry *)calloc(ED_LORE_MAX_ENTRIES, sizeof(EdLoreEntry));
    ed->undo    = (EdLoreUndoStep *)calloc(ED_LORE_UNDO_CAP, sizeof(EdLoreUndoStep));
    ed->redo    = (EdLoreUndoStep *)calloc(ED_LORE_UNDO_CAP, sizeof(EdLoreUndoStep));
    if (!ed->entries || !ed->saved || !ed->undo || !ed->redo) {
        ed_lore_editor_shutdown(ed);
        return false;
    }

    ed->initialized    = true;
    ed->next_uid       = 1u;
    ed->selected       = -1;
    ed->filter         = (int32_t)ED_LORE_FILTER_ALL;
    ed->preview_mode   = ED_LORE_PREV_STELE;
    ed->schema_version = 1;
    ed->preferred_x    = -1.0f;
    le_copy(ed->title_name, sizeof(ed->title_name), "SUNSTRING");
    le_copy(ed->title_epigraph, sizeof(ed->title_epigraph), "THE HELD HOUR");

    if (path_or_null && path_or_null[0] != '\0') {
        le_copy(ed->source_path, sizeof(ed->source_path), path_or_null);
    }

    if (load_now) {
        (void)ed_lore_editor_load(ed, path_or_null);
    }
    return true;
}

void ed_lore_editor_shutdown(EdLoreEditor *ed) {
    if (!ed) return;
    free(ed->entries);
    free(ed->saved);
    free(ed->undo);
    free(ed->redo);
    free(ed->raw_json);
    memset(ed, 0, sizeof(*ed));
    ed->selected = -1;
}

void ed_lore_editor_set_on_saved(EdLoreEditor *ed, EdLoreSavedFn fn, void *userdata) {
    if (!ed) return;
    ed->on_saved      = fn;
    ed->on_saved_user = userdata;
}

/* -------------------------------------------------------------------------- */
/* 4. Path Resolution, JSON Load & Atomic Save                                */
/* -------------------------------------------------------------------------- */

bool ed_lore_editor_app_support_path(char *out, size_t cap) {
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
                          stringByAppendingPathComponent:@"lore.json"];
        const char *cs = full.fileSystemRepresentation;
        if (!cs || strlen(cs) >= cap) return false;
        snprintf(out, cap, "%s", cs);
        return true;
    }
}

static bool le_ns_path_in_signed_app(NSString *path) {
    if (!path || path.length == 0) return false;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *cur = [path stringByStandardizingPath];
    for (int depth = 0; depth < 64 && cur.length > 1; ++depth) {
        if ([[cur.pathExtension lowercaseString] isEqualToString:@"app"]) {
            NSString *sig = [cur stringByAppendingPathComponent:@"Contents/_CodeSignature"];
            if ([fm fileExistsAtPath:sig]) return true;
        }
        NSString *parent = [cur stringByDeletingLastPathComponent];
        if ([parent isEqualToString:cur]) break;
        cur = parent;
    }
    return false;
}

bool ed_lore_editor_is_signed_app_bundle(const char *path_or_null) {
    @autoreleasepool {
        if (path_or_null && path_or_null[0] != '\0') {
            NSString *p = [NSString stringWithUTF8String:path_or_null];
            if (!p) return false;
            if (![p isAbsolutePath]) {
                NSString *cwd = [[NSFileManager defaultManager] currentDirectoryPath];
                p = [cwd stringByAppendingPathComponent:p];
            }
            return le_ns_path_in_signed_app(p);
        }
        NSString *bp = [[NSBundle mainBundle] bundlePath];
        return le_ns_path_in_signed_app(bp);
    }
}

bool ed_lore_editor_resolve_save_path(const EdLoreEditor *ed,
                                      const char *path_or_null,
                                      char *out, size_t cap,
                                      bool *out_routed) {
    if (out_routed) *out_routed = false;
    if (!out || cap == 0u) return false;
    out[0] = '\0';

    const char *req = NULL;
    bool explicit_path = (path_or_null && path_or_null[0] != '\0');
    if (explicit_path) {
        req = path_or_null;
    } else if (ed && ed->source_path[0] != '\0') {
        req = ed->source_path;
    } else {
        req = "assets/levels/lore.json";
    }

    bool target_in_signed = ed_lore_editor_is_signed_app_bundle(req);
    bool main_is_signed   = (!explicit_path) && ed_lore_editor_is_signed_app_bundle(NULL);

    if (target_in_signed || main_is_signed) {
        if (!ed_lore_editor_app_support_path(out, cap)) return false;
        if (out_routed) *out_routed = true;
        return true;
    }

    if (strlen(req) >= cap) return false;
    snprintf(out, cap, "%s", req);
    return true;
}

static NSArray<NSString *> *le_sorted_keys(NSDictionary *dict) {
    return [[dict allKeys] sortedArrayUsingComparator:^NSComparisonResult(id a, id b) {
        NSString *sa = [a isKindOfClass:[NSString class]] ? (NSString *)a : [a description];
        NSString *sb = [b isKindOfClass:[NSString class]] ? (NSString *)b : [b description];
        uint32_t ua = 0u, ub = 0u;
        bool na = le_parse_uint(sa.UTF8String, &ua);
        bool nb = le_parse_uint(sb.UTF8String, &ub);
        if (na && nb) {
            if (ua < ub) return NSOrderedAscending;
            if (ua > ub) return NSOrderedDescending;
            return NSOrderedSame;
        }
        if (na != nb) return na ? NSOrderedAscending : NSOrderedDescending;
        return [sa compare:sb options:NSCaseInsensitiveSearch];
    }];
}

static EdLoreEntry *le_append_loaded(EdLoreEditor *ed, EdLoreCategory cat, const char *id_str) {
    if (!ed || !ed->entries || ed->count >= ED_LORE_MAX_ENTRIES) return NULL;
    EdLoreEntry *e = &ed->entries[ed->count++];
    memset(e, 0, sizeof(*e));
    e->uid           = ed->next_uid++;
    e->category      = cat;
    e->orig_category = cat;
    e->had_orig      = 1u;
    le_copy(e->id, sizeof(e->id), id_str);
    le_copy(e->orig_id, sizeof(e->orig_id), id_str);
    return e;
}

static bool le_parse_root_dict(EdLoreEditor *ed, NSDictionary *root) {
    if (!ed || ![root isKindOfClass:[NSDictionary class]]) return false;

    ed->count = 0u;
    id schemaObj = root[@"schema"];
    ed->schema_version = [schemaObj isKindOfClass:[NSNumber class]]
        ? [(NSNumber *)schemaObj intValue] : 1;

    NSDictionary *titleDict = root[@"title"];
    if ([titleDict isKindOfClass:[NSDictionary class]]) {
        if ([titleDict[@"name"] isKindOfClass:[NSString class]]) {
            le_copy_ns(ed->title_name, sizeof(ed->title_name), titleDict[@"name"]);
        }
        if ([titleDict[@"epigraph"] isKindOfClass:[NSString class]]) {
            le_copy_ns(ed->title_epigraph, sizeof(ed->title_epigraph), titleDict[@"epigraph"]);
        }
    }

    /* 1. chapters: { num, title, sub, [body] } */
    NSDictionary *chapters = root[@"chapters"];
    if ([chapters isKindOfClass:[NSDictionary class]]) {
        for (NSString *k in le_sorted_keys(chapters)) {
            NSDictionary *d = chapters[k];
            if (![d isKindOfClass:[NSDictionary class]]) continue;
            EdLoreEntry *e = le_append_loaded(ed, ED_LORE_CAT_CHAPTER, k.UTF8String);
            if (!e) break;
            le_copy_ns(e->act,      sizeof(e->act),      d[@"num"]);
            le_copy_ns(e->title,    sizeof(e->title),    d[@"title"]);
            le_copy_ns(e->subtitle, sizeof(e->subtitle), d[@"sub"]);
            le_copy_ns(e->body,     sizeof(e->body),     d[@"body"]);
        }
    }

    /* 2. shrines: { title, tag, line, [chapter] } */
    NSDictionary *shrines = root[@"shrines"];
    if ([shrines isKindOfClass:[NSDictionary class]]) {
        for (NSString *k in le_sorted_keys(shrines)) {
            NSDictionary *d = shrines[k];
            if (![d isKindOfClass:[NSDictionary class]]) continue;
            EdLoreEntry *e = le_append_loaded(ed, ED_LORE_CAT_SHRINE, k.UTF8String);
            if (!e) break;
            le_copy_ns(e->title,    sizeof(e->title),    d[@"title"]);
            le_copy_ns(e->subtitle, sizeof(e->subtitle), d[@"tag"]);
            le_copy_ns(e->body,     sizeof(e->body),     d[@"line"]);
            le_copy_ns(e->act,      sizeof(e->act),      d[@"chapter"] ?: d[@"act"]);
        }
    }

    /* 3. monoliths (steles & relics): { title, line, [speaker, chapter] } */
    NSDictionary *monoliths = root[@"monoliths"];
    if ([monoliths isKindOfClass:[NSDictionary class]]) {
        for (NSString *k in le_sorted_keys(monoliths)) {
            NSDictionary *d = monoliths[k];
            if (![d isKindOfClass:[NSDictionary class]]) continue;
            EdLoreEntry *e = le_append_loaded(ed, ED_LORE_CAT_MONOLITH, k.UTF8String);
            if (!e) break;
            le_copy_ns(e->title,    sizeof(e->title),    d[@"title"]);
            le_copy_ns(e->subtitle, sizeof(e->subtitle), d[@"speaker"] ?: d[@"sub"]);
            le_copy_ns(e->body,     sizeof(e->body),     d[@"line"]);
            le_copy_ns(e->act,      sizeof(e->act),      d[@"chapter"] ?: d[@"act"]);
        }
    }

    /* 4. secrets: { title, line, [sub, chapter] } */
    NSDictionary *secrets = root[@"secrets"];
    if ([secrets isKindOfClass:[NSDictionary class]]) {
        for (NSString *k in le_sorted_keys(secrets)) {
            NSDictionary *d = secrets[k];
            if (![d isKindOfClass:[NSDictionary class]]) continue;
            EdLoreEntry *e = le_append_loaded(ed, ED_LORE_CAT_SECRET, k.UTF8String);
            if (!e) break;
            le_copy_ns(e->title,    sizeof(e->title),    d[@"title"]);
            le_copy_ns(e->subtitle, sizeof(e->subtitle), d[@"sub"] ?: d[@"speaker"]);
            le_copy_ns(e->body,     sizeof(e->body),     d[@"line"]);
            le_copy_ns(e->act,      sizeof(e->act),      d[@"chapter"] ?: d[@"act"]);
        }
    }

    /* 5. bosses: { title, sub, [line, chapter] } */
    NSDictionary *bosses = root[@"bosses"];
    if ([bosses isKindOfClass:[NSDictionary class]]) {
        for (NSString *k in le_sorted_keys(bosses)) {
            NSDictionary *d = bosses[k];
            if (![d isKindOfClass:[NSDictionary class]]) continue;
            EdLoreEntry *e = le_append_loaded(ed, ED_LORE_CAT_BOSS, k.UTF8String);
            if (!e) break;
            le_copy_ns(e->title,    sizeof(e->title),    d[@"title"]);
            le_copy_ns(e->subtitle, sizeof(e->subtitle), d[@"sub"]);
            le_copy_ns(e->body,     sizeof(e->body),     d[@"line"]);
            le_copy_ns(e->act,      sizeof(e->act),      d[@"chapter"] ?: d[@"act"]);
        }
    }

    /* 6. dawn: { title, tag, line, [chapter] } */
    NSDictionary *dawn = root[@"dawn"];
    if ([dawn isKindOfClass:[NSDictionary class]]) {
        for (NSString *k in le_sorted_keys(dawn)) {
            NSDictionary *d = dawn[k];
            if (![d isKindOfClass:[NSDictionary class]]) continue;
            EdLoreEntry *e = le_append_loaded(ed, ED_LORE_CAT_DAWN, k.UTF8String);
            if (!e) break;
            le_copy_ns(e->title,    sizeof(e->title),    d[@"title"]);
            le_copy_ns(e->subtitle, sizeof(e->subtitle), d[@"tag"]);
            le_copy_ns(e->body,     sizeof(e->body),     d[@"line"]);
            le_copy_ns(e->act,      sizeof(e->act),      d[@"chapter"] ?: d[@"act"]);
        }
    }

    /* 7. prompts: "<string>" */
    NSDictionary *prompts = root[@"prompts"];
    if ([prompts isKindOfClass:[NSDictionary class]]) {
        for (NSString *k in le_sorted_keys(prompts)) {
            id val = prompts[k];
            if (![val isKindOfClass:[NSString class]]) continue;
            EdLoreEntry *e = le_append_loaded(ed, ED_LORE_CAT_PROMPT, k.UTF8String);
            if (!e) break;
            le_copy_ns(e->body, sizeof(e->body), val);
        }
    }

    /* 8. endings: <stem>_title / <stem>_sub */
    NSDictionary *endings = root[@"endings"];
    if ([endings isKindOfClass:[NSDictionary class]]) {
        NSMutableOrderedSet<NSString *> *stems = [NSMutableOrderedSet orderedSet];
        if (endings[@"victory_title"] || endings[@"victory_sub"]) [stems addObject:@"victory"];
        if (endings[@"defeat_title"]  || endings[@"defeat_sub"])  [stems addObject:@"defeat"];
        for (NSString *k in le_sorted_keys(endings)) {
            if ([k hasSuffix:@"_title"] && k.length > 6) {
                [stems addObject:[k substringToIndex:k.length - 6]];
            } else if ([k hasSuffix:@"_sub"] && k.length > 4) {
                [stems addObject:[k substringToIndex:k.length - 4]];
            }
        }
        for (NSString *stem in stems) {
            EdLoreEntry *e = le_append_loaded(ed, ED_LORE_CAT_ENDING, stem.UTF8String);
            if (!e) break;
            NSString *tk = [stem stringByAppendingString:@"_title"];
            NSString *sk = [stem stringByAppendingString:@"_sub"];
            NSString *gk = [stem stringByAppendingString:@"_tag"];
            le_copy_ns(e->title,    sizeof(e->title),    endings[tk]);
            le_copy_ns(e->body,     sizeof(e->body),     endings[sk]);
            le_copy_ns(e->subtitle, sizeof(e->subtitle), endings[gk]);
        }
    }

    return true;
}

bool ed_lore_editor_load(EdLoreEditor *ed, const char *path_or_null) {
    if (!ed || !ed->initialized) return false;

    @autoreleasepool {
        NSMutableArray<NSString *> *candidates = [NSMutableArray arrayWithCapacity:12];
        if (path_or_null && path_or_null[0] != '\0') {
            NSString *p = [NSString stringWithUTF8String:path_or_null];
            if (p) [candidates addObject:p];
        } else {
            /* Prefer user override when running inside a signed .app bundle. */
            if (ed_lore_editor_is_signed_app_bundle(NULL)) {
                char app_sup[ED_LORE_PATH_CAP];
                if (ed_lore_editor_app_support_path(app_sup, sizeof(app_sup))) {
                    NSString *ap = [NSString stringWithUTF8String:app_sup];
                    if (ap) [candidates addObject:ap];
                }
            }
            if (ed->source_path[0] != '\0') {
                NSString *sp = [NSString stringWithUTF8String:ed->source_path];
                if (sp) [candidates addObject:sp];
            }
            [candidates addObject:@"assets/levels/lore.json"];
            [candidates addObject:@"assets/lore.json"];
            [candidates addObject:@"bow/assets/levels/lore.json"];
            [candidates addObject:@"../assets/levels/lore.json"];
            NSString *bp = [[NSBundle mainBundle] bundlePath];
            if (bp.length > 0) {
                [candidates addObject:[bp stringByAppendingPathComponent:@"assets/levels/lore.json"]];
                [candidates addObject:[bp stringByAppendingPathComponent:@"Contents/Resources/assets/levels/lore.json"]];
                [candidates addObject:[bp stringByAppendingPathComponent:@"../assets/levels/lore.json"]];
            }
        }

        NSFileManager *fm = [NSFileManager defaultManager];
        for (NSString *path in candidates) {
            if (![fm fileExistsAtPath:path]) continue;
            NSData *data = [NSData dataWithContentsOfFile:path];
            if (!data || data.length == 0) continue;
            NSError *err = nil;
            id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:&err];
            if (err || ![json isKindOfClass:[NSDictionary class]]) {
                le_set_status(ed, true, "JSON parse error: %s",
                              err.localizedDescription.UTF8String ?: "invalid root");
                continue;
            }
            if (le_parse_root_dict(ed, (NSDictionary *)json)) {
                le_set_raw_json(ed, data.bytes, (size_t)data.length);
                le_snapshot_saved(ed);
                le_copy(ed->source_path, sizeof(ed->source_path), path.UTF8String);
                ed->loaded_from_file   = true;
                ed->routed_app_support = ed_lore_editor_is_signed_app_bundle(ed->source_path);
                ed->selected           = ed->count > 0u ? 0 : -1;
                ed->caret              = 0u;
                ed->sel_anchor         = 0u;
                ed->body_scroll_y      = 0.0f;
                ed->list_scroll_y      = 0.0f;
                le_clear_undo(ed);
                le_set_status(ed, false, "Loaded %u entries", ed->count);
                return true;
            }
        }
    }

    le_set_status(ed, true, "Could not load lore.json");
    return false;
}

static bool le_write_file_atomic(const char *dst_path, const void *bytes, size_t len,
                                 char *err_buf, size_t err_cap) {
    if (!dst_path || dst_path[0] == '\0' || (!bytes && len > 0u)) {
        if (err_buf && err_cap) snprintf(err_buf, err_cap, "invalid destination");
        return false;
    }

    @autoreleasepool {
        NSString *dst = [NSString stringWithUTF8String:dst_path];
        if (!dst) {
            if (err_buf && err_cap) snprintf(err_buf, err_cap, "invalid UTF-8 path");
            return false;
        }
        NSString *dir = [dst stringByDeletingLastPathComponent];
        if (dir.length == 0) dir = @".";
        NSError *mkErr = nil;
        if (![[NSFileManager defaultManager] createDirectoryAtPath:dir
                                       withIntermediateDirectories:YES
                                                        attributes:nil
                                                             error:&mkErr]) {
            if (err_buf && err_cap) {
                snprintf(err_buf, err_cap, "mkdir failed: %s",
                         mkErr.localizedDescription.UTF8String ?: "error");
            }
            return false;
        }

        NSString *tmpl = [dir stringByAppendingPathComponent:@".lore.json.tmp.XXXXXX"];
        const char *tmpl_cs = tmpl.fileSystemRepresentation;
        size_t tlen = strlen(tmpl_cs);
        char *tmp_path = (char *)malloc(tlen + 1u);
        if (!tmp_path) return false;
        memcpy(tmp_path, tmpl_cs, tlen + 1u);

        int fd = mkstemp(tmp_path);
        if (fd < 0) {
            if (err_buf && err_cap) snprintf(err_buf, err_cap, "mkstemp: %s", strerror(errno));
            free(tmp_path);
            return false;
        }

        const uint8_t *p = (const uint8_t *)bytes;
        size_t rem = len;
        bool ok = true;
        while (rem > 0u) {
            ssize_t w = write(fd, p, rem);
            if (w < 0) {
                if (errno == EINTR) continue;
                if (err_buf && err_cap) snprintf(err_buf, err_cap, "write: %s", strerror(errno));
                ok = false;
                break;
            }
            p   += (size_t)w;
            rem -= (size_t)w;
        }

        if (ok && fsync(fd) != 0) {
            if (err_buf && err_cap) snprintf(err_buf, err_cap, "fsync: %s", strerror(errno));
            ok = false;
        }
        if (close(fd) != 0 && ok) {
            if (err_buf && err_cap) snprintf(err_buf, err_cap, "close: %s", strerror(errno));
            ok = false;
        }
        if (ok && rename(tmp_path, dst.fileSystemRepresentation) != 0) {
            if (err_buf && err_cap) snprintf(err_buf, err_cap, "rename: %s", strerror(errno));
            ok = false;
        }
        if (!ok) {
            (void)unlink(tmp_path);
        }
        free(tmp_path);
        return ok;
    }
}

static NSMutableDictionary *le_clone_orig_entry(NSDictionary *orig_root,
                                                const EdLoreEntry *e) {
    if (e->had_orig && e->orig_category == e->category && e->orig_id[0] != '\0') {
        NSString *secKey = le_ns(ed_lore_category_json_key(e->orig_category));
        NSDictionary *sec = orig_root[secKey];
        if ([sec isKindOfClass:[NSDictionary class]]) {
            id item = sec[le_ns(e->orig_id)];
            if ([item isKindOfClass:[NSDictionary class]]) {
                return [(NSDictionary *)item mutableCopy];
            }
        }
    }
    return [NSMutableDictionary dictionary];
}

static void le_set_opt_str(NSMutableDictionary *d, NSString *key, const char *val) {
    if (val && val[0] != '\0') {
        d[key] = le_ns(val);
    } else {
        [d removeObjectForKey:key];
    }
}

bool ed_lore_editor_save(EdLoreEditor *ed, const char *path_or_null) {
    if (!ed || !ed->initialized) return false;

    /* Validate IDs before touching disk. */
    for (uint32_t i = 0u; i < ed->count; ++i) {
        if (ed->entries[i].id[0] == '\0') {
            le_set_status(ed, true, "Save blocked: empty ID in %s",
                          ed_lore_category_name(ed->entries[i].category));
            return false;
        }
        if (ed_lore_editor_has_duplicate_id(ed, (int32_t)i)) {
            le_set_status(ed, true, "Save blocked: duplicate ID \"%s\" in %s",
                          ed->entries[i].id,
                          ed_lore_category_name(ed->entries[i].category));
            return false;
        }
    }

    char dst_path[ED_LORE_PATH_CAP];
    bool routed = false;
    if (!ed_lore_editor_resolve_save_path(ed, path_or_null, dst_path, sizeof(dst_path), &routed)) {
        le_set_status(ed, true, "Save failed: could not resolve destination path");
        return false;
    }

    @autoreleasepool {
        NSDictionary *orig_root = nil;
        NSMutableDictionary *root = nil;
        if (ed->raw_json && ed->raw_json_len > 0u) {
            NSData *rd = [NSData dataWithBytesNoCopy:ed->raw_json
                                              length:ed->raw_json_len
                                        freeWhenDone:NO];
            id parsed = [NSJSONSerialization JSONObjectWithData:rd
                                                        options:NSJSONReadingMutableContainers
                                                          error:nil];
            if ([parsed isKindOfClass:[NSMutableDictionary class]]) {
                root      = (NSMutableDictionary *)parsed;
                orig_root = [root copy];
            }
        }
        if (!root) {
            root = [NSMutableDictionary dictionary];
            root[@"schema"] = @(ed->schema_version > 0 ? ed->schema_version : 1);
            root[@"title"]  = @{
                @"name":     le_ns(ed->title_name),
                @"epigraph": le_ns(ed->title_epigraph)
            };
            orig_root = @{};
        } else if (!root[@"schema"]) {
            root[@"schema"] = @(ed->schema_version > 0 ? ed->schema_version : 1);
        }

        NSMutableDictionary *secs[ED_LORE_CAT_COUNT];
        for (uint32_t c = 0u; c < ED_LORE_CAT_COUNT; ++c) {
            secs[c] = [NSMutableDictionary dictionary];
        }

        /* Preserve unknown keys inside `endings` (anything not *_title / *_sub / *_tag). */
        NSDictionary *orig_end = orig_root[@"endings"];
        if ([orig_end isKindOfClass:[NSDictionary class]]) {
            for (NSString *k in orig_end) {
                if (![k hasSuffix:@"_title"] && ![k hasSuffix:@"_sub"] && ![k hasSuffix:@"_tag"]) {
                    secs[ED_LORE_CAT_ENDING][k] = orig_end[k];
                }
            }
        }

        for (uint32_t i = 0u; i < ed->count; ++i) {
            const EdLoreEntry *e = &ed->entries[i];
            NSString *kid = le_ns(e->id);
            switch (e->category) {
                case ED_LORE_CAT_CHAPTER: {
                    NSMutableDictionary *d = le_clone_orig_entry(orig_root, e);
                    d[@"num"]   = le_ns(e->act);
                    d[@"title"] = le_ns(e->title);
                    d[@"sub"]   = le_ns(e->subtitle);
                    le_set_opt_str(d, @"body", e->body);
                    secs[e->category][kid] = d;
                    break;
                }
                case ED_LORE_CAT_SHRINE:
                case ED_LORE_CAT_DAWN: {
                    NSMutableDictionary *d = le_clone_orig_entry(orig_root, e);
                    d[@"title"] = le_ns(e->title);
                    d[@"tag"]   = le_ns(e->subtitle);
                    d[@"line"]  = le_ns(e->body);
                    le_set_opt_str(d, @"chapter", e->act);
                    secs[e->category][kid] = d;
                    break;
                }
                case ED_LORE_CAT_MONOLITH: {
                    NSMutableDictionary *d = le_clone_orig_entry(orig_root, e);
                    d[@"title"] = le_ns(e->title);
                    d[@"line"]  = le_ns(e->body);
                    le_set_opt_str(d, @"speaker", e->subtitle);
                    le_set_opt_str(d, @"chapter", e->act);
                    secs[e->category][kid] = d;
                    break;
                }
                case ED_LORE_CAT_SECRET: {
                    NSMutableDictionary *d = le_clone_orig_entry(orig_root, e);
                    d[@"title"] = le_ns(e->title);
                    d[@"line"]  = le_ns(e->body);
                    le_set_opt_str(d, @"sub", e->subtitle);
                    le_set_opt_str(d, @"chapter", e->act);
                    secs[e->category][kid] = d;
                    break;
                }
                case ED_LORE_CAT_BOSS: {
                    NSMutableDictionary *d = le_clone_orig_entry(orig_root, e);
                    d[@"title"] = le_ns(e->title);
                    d[@"sub"]   = le_ns(e->subtitle);
                    le_set_opt_str(d, @"line", e->body);
                    le_set_opt_str(d, @"chapter", e->act);
                    secs[e->category][kid] = d;
                    break;
                }
                case ED_LORE_CAT_PROMPT: {
                    secs[e->category][kid] = le_ns(e->body);
                    break;
                }
                case ED_LORE_CAT_ENDING: {
                    secs[e->category][[kid stringByAppendingString:@"_title"]] = le_ns(e->title);
                    secs[e->category][[kid stringByAppendingString:@"_sub"]]   = le_ns(e->body);
                    if (e->subtitle[0] != '\0') {
                        secs[e->category][[kid stringByAppendingString:@"_tag"]] = le_ns(e->subtitle);
                    }
                    break;
                }
                case ED_LORE_CAT_COUNT:
                    break;
            }
        }

        for (uint32_t c = 0u; c < ED_LORE_CAT_COUNT; ++c) {
            NSString *secKey = le_ns(k_cat_keys[c]);
            if (secs[c].count > 0 || orig_root[secKey] != nil) {
                root[secKey] = secs[c];
            }
        }

        NSJSONWritingOptions opts = NSJSONWritingPrettyPrinted |
                                    NSJSONWritingSortedKeys |
                                    NSJSONWritingWithoutEscapingSlashes;
        NSError *serErr = nil;
        NSData *jsonData = [NSJSONSerialization dataWithJSONObject:root options:opts error:&serErr];
        if (!jsonData || serErr) {
            le_set_status(ed, true, "Serialize failed: %s",
                          serErr.localizedDescription.UTF8String ?: "error");
            return false;
        }

        NSMutableData *outData = [jsonData mutableCopy];
        const char nl = '\n';
        [outData appendBytes:&nl length:1];

        char err_buf[128] = {0};
        if (!le_write_file_atomic(dst_path, outData.bytes, (size_t)outData.length,
                                  err_buf, sizeof(err_buf))) {
            le_set_status(ed, true, "Save failed: %s", err_buf);
            return false;
        }

        le_set_raw_json(ed, outData.bytes, (size_t)outData.length);
    }

    for (uint32_t i = 0u; i < ed->count; ++i) {
        ed->entries[i].had_orig      = 1u;
        ed->entries[i].orig_category = ed->entries[i].category;
        le_copy(ed->entries[i].orig_id, sizeof(ed->entries[i].orig_id), ed->entries[i].id);
    }
    le_snapshot_saved(ed);
    le_copy(ed->last_saved_path, sizeof(ed->last_saved_path), dst_path);
    le_copy(ed->source_path, sizeof(ed->source_path), dst_path);
    ed->loaded_from_file   = true;
    ed->routed_app_support = routed;
    ed->save_seq++;

    if (routed) {
        le_set_status(ed, false, "Saved to App Support (signed .app)");
    } else {
        le_set_status(ed, false, "Saved lore.json (%u entries)", ed->count);
    }

    if (ed->on_saved) {
        ed->on_saved(ed->last_saved_path, ed->on_saved_user);
    }
    return true;
}

/* -------------------------------------------------------------------------- */
/* 5. Entry CRUD, Selection & Dirty Queries                                   */
/* -------------------------------------------------------------------------- */

static bool le_id_exists(const EdLoreEditor *ed, EdLoreCategory cat, const char *id_str) {
    for (uint32_t i = 0u; i < ed->count; ++i) {
        if (ed->entries[i].category == cat && strcmp(ed->entries[i].id, id_str) == 0) {
            return true;
        }
    }
    return false;
}

static void le_next_id(const EdLoreEditor *ed, EdLoreCategory cat, char *out, size_t cap) {
    if (cat == ED_LORE_CAT_ENDING) {
        for (uint32_t n = 1u; n < 1000u; ++n) {
            snprintf(out, cap, "ending_%u", n);
            if (!le_id_exists(ed, cat, out)) return;
        }
        snprintf(out, cap, "ending_new");
        return;
    }
    uint32_t best = k_cat_default_base_id[(uint32_t)cat < ED_LORE_CAT_COUNT ? cat : 0u];
    for (uint32_t i = 0u; i < ed->count; ++i) {
        if (ed->entries[i].category != cat) continue;
        uint32_t v = 0u;
        if (le_parse_uint(ed->entries[i].id, &v) && v >= best) {
            best = v + 1u;
        }
    }
    for (uint32_t tries = 0u; tries < 10000u; ++tries, ++best) {
        snprintf(out, cap, "%u", best);
        if (!le_id_exists(ed, cat, out)) return;
    }
}

bool ed_lore_editor_select(EdLoreEditor *ed, int32_t idx) {
    if (!ed || !ed->initialized) return false;
    if (idx < 0 || (uint32_t)idx >= ed->count) {
        ed->selected      = -1;
        ed->caret         = 0u;
        ed->sel_anchor    = 0u;
        ed->body_focused  = false;
        ed->body_dragging = false;
        le_clear_undo(ed);
        return false;
    }
    if (ed->selected == idx) return true;
    ed->selected         = idx;
    ed->caret            = (uint32_t)strlen(ed->entries[idx].body);
    ed->sel_anchor       = ed->caret;
    ed->preferred_x      = -1.0f;
    ed->body_scroll_y    = 0.0f;
    ed->preview_scroll_y = 0.0f;
    ed->body_dragging    = false;
    ed->caret_blink_s    = 0.0f;
    le_clear_undo(ed);
    return true;
}

int32_t ed_lore_editor_new_entry(EdLoreEditor *ed, EdLoreCategory cat) {
    if (!ed || !ed->initialized || ed->count >= ED_LORE_MAX_ENTRIES) return -1;
    if ((uint32_t)cat >= ED_LORE_CAT_COUNT) cat = ED_LORE_CAT_MONOLITH;

    char new_id[ED_LORE_ID_CAP];
    le_next_id(ed, cat, new_id, sizeof(new_id));

    int32_t idx = (int32_t)ed->count;
    EdLoreEntry *e = &ed->entries[ed->count++];
    memset(e, 0, sizeof(*e));
    e->uid           = ed->next_uid++;
    e->category      = cat;
    e->orig_category = cat;
    e->had_orig      = 0u;
    le_copy(e->id, sizeof(e->id), new_id);

    if (cat == ED_LORE_CAT_CHAPTER) {
        le_copy(e->act, sizeof(e->act), "VI");
        le_copy(e->title, sizeof(e->title), "UNTITLED CHAPTER");
        le_copy(e->subtitle, sizeof(e->subtitle), "A quiet hour waits.");
    } else if (cat == ED_LORE_CAT_PROMPT) {
        le_copy(e->body, sizeof(e->body), "NEW PROMPT");
    } else {
        le_copy(e->title, sizeof(e->title), "UNTITLED INSCRIPTION");
        if (cat == ED_LORE_CAT_SHRINE || cat == ED_LORE_CAT_DAWN) {
            le_copy(e->subtitle, sizeof(e->subtitle), "ATTUNED");
        }
    }

    (void)ed_lore_editor_select(ed, idx);
    le_set_status(ed, false, "Created %s #%s", ed_lore_category_name(cat), new_id);
    return idx;
}

int32_t ed_lore_editor_duplicate(EdLoreEditor *ed, int32_t idx) {
    if (!ed || !ed->initialized || ed->count >= ED_LORE_MAX_ENTRIES) return -1;
    if (idx < 0 || (uint32_t)idx >= ed->count) return -1;

    EdLoreEntry copy = ed->entries[idx];
    char new_id[ED_LORE_ID_CAP];
    le_next_id(ed, copy.category, new_id, sizeof(new_id));

    copy.uid        = ed->next_uid++;
    copy.had_orig   = 0u;
    copy.orig_id[0] = '\0';
    le_copy(copy.id, sizeof(copy.id), new_id);
    if (copy.title[0] != '\0') {
        size_t tl = strlen(copy.title);
        if (tl + 7u < sizeof(copy.title)) {
            strcat(copy.title, " (COPY)");
        }
    }

    int32_t dst = idx + 1;
    if ((uint32_t)dst < ed->count) {
        memmove(&ed->entries[dst + 1], &ed->entries[dst],
                (size_t)(ed->count - (uint32_t)dst) * sizeof(EdLoreEntry));
    }
    ed->entries[dst] = copy;
    ed->count++;
    ed->selected = -1;
    (void)ed_lore_editor_select(ed, dst);
    le_set_status(ed, false, "Duplicated -> #%s", new_id);
    return dst;
}

bool ed_lore_editor_delete(EdLoreEditor *ed, int32_t idx) {
    if (!ed || !ed->initialized || idx < 0 || (uint32_t)idx >= ed->count) return false;
    char removed_id[ED_LORE_ID_CAP];
    le_copy(removed_id, sizeof(removed_id), ed->entries[idx].id);

    uint32_t u = (uint32_t)idx;
    if (u + 1u < ed->count) {
        memmove(&ed->entries[u], &ed->entries[u + 1u],
                (size_t)(ed->count - u - 1u) * sizeof(EdLoreEntry));
    }
    ed->count--;

    int32_t next_sel = -1;
    if (ed->count > 0u) {
        next_sel = (u >= ed->count) ? (int32_t)(ed->count - 1u) : (int32_t)u;
    }
    ed->selected = -1;
    (void)ed_lore_editor_select(ed, next_sel);
    le_set_status(ed, false, "Deleted #%s (unsaved)", removed_id);
    return true;
}

bool ed_lore_editor_revert_entry(EdLoreEditor *ed, int32_t idx) {
    if (!ed || !ed->initialized || idx < 0 || (uint32_t)idx >= ed->count) return false;
    const EdLoreEntry *orig = le_find_saved(ed, ed->entries[idx].uid);
    if (!orig) return false;
    if (le_entries_equal(&ed->entries[idx], orig)) return false;
    if (ed->selected == idx) ed_lore_editor_push_undo(ed);
    ed->entries[idx] = *orig;
    if (ed->selected == idx) {
        le_clamp_caret(ed, &ed->entries[idx]);
        ed->sel_anchor = ed->caret;
    }
    le_set_status(ed, false, "Reverted #%s", orig->id);
    return true;
}

bool ed_lore_editor_revert_all(EdLoreEditor *ed) {
    if (!ed || !ed->initialized || !ed->saved) return false;
    uint32_t keep_uid = 0u;
    const EdLoreEntry *cur = le_sel_const(ed);
    if (cur) keep_uid = cur->uid;

    ed->count = ed->saved_count;
    if (ed->saved_count > 0u) {
        memcpy(ed->entries, ed->saved, (size_t)ed->saved_count * sizeof(EdLoreEntry));
    }
    int32_t next_sel = ed->count > 0u ? 0 : -1;
    if (keep_uid != 0u) {
        for (uint32_t i = 0u; i < ed->count; ++i) {
            if (ed->entries[i].uid == keep_uid) { next_sel = (int32_t)i; break; }
        }
    }
    ed->selected = -1;
    (void)ed_lore_editor_select(ed, next_sel);
    le_set_status(ed, false, "Reverted all unsaved changes");
    return true;
}

bool ed_lore_editor_is_entry_dirty(const EdLoreEditor *ed, int32_t idx) {
    if (!ed || !ed->initialized || idx < 0 || (uint32_t)idx >= ed->count) return false;
    const EdLoreEntry *orig = le_find_saved(ed, ed->entries[idx].uid);
    if (!orig) return true;
    return !le_entries_equal(&ed->entries[idx], orig);
}

uint32_t ed_lore_editor_dirty_count(const EdLoreEditor *ed) {
    if (!ed || !ed->initialized) return 0u;
    uint32_t n = 0u;
    for (uint32_t i = 0u; i < ed->count; ++i) {
        if (ed_lore_editor_is_entry_dirty(ed, (int32_t)i)) ++n;
    }
    return n;
}

bool ed_lore_editor_is_dirty(const EdLoreEditor *ed) {
    if (!ed || !ed->initialized) return false;
    if (ed->count != ed->saved_count) return true;
    for (uint32_t i = 0u; i < ed->count; ++i) {
        if (ed_lore_editor_is_entry_dirty(ed, (int32_t)i)) return true;
    }
    return false;
}

bool ed_lore_editor_has_duplicate_id(const EdLoreEditor *ed, int32_t idx) {
    if (!ed || !ed->initialized || idx < 0 || (uint32_t)idx >= ed->count) return false;
    const EdLoreEntry *a = &ed->entries[idx];
    if (a->id[0] == '\0') return false;
    for (uint32_t i = 0u; i < ed->count; ++i) {
        if ((int32_t)i == idx) continue;
        if (ed->entries[i].category == a->category &&
            strcmp(ed->entries[i].id, a->id) == 0) {
            return true;
        }
    }
    return false;
}

bool ed_lore_editor_wants_text(const EdLoreEditor *ed) {
    if (!ed || !ed->initialized) return false;
    return ed->body_focused || ed_ui_is_text_active();
}

/* -------------------------------------------------------------------------- */
/* 6. 32-Step Undo/Redo, Multi-Line Body Editing & Clipboard                  */
/* -------------------------------------------------------------------------- */

static void le_capture_step(EdLoreUndoStep *s, const EdLoreEntry *e,
                            uint32_t caret, uint32_t anchor) {
    memset(s, 0, sizeof(*s));
    s->entry_uid  = e->uid;
    s->caret      = caret;
    s->sel_anchor = anchor;
    s->category   = e->category;
    memcpy(s->id,       e->id,       sizeof(s->id));
    memcpy(s->act,      e->act,      sizeof(s->act));
    memcpy(s->title,    e->title,    sizeof(s->title));
    memcpy(s->subtitle, e->subtitle, sizeof(s->subtitle));
    memcpy(s->body,     e->body,     sizeof(s->body));
}

static bool le_step_matches_entry(const EdLoreUndoStep *s, const EdLoreEntry *e) {
    return s->entry_uid == e->uid &&
           s->category == e->category &&
           strcmp(s->id, e->id) == 0 &&
           strcmp(s->act, e->act) == 0 &&
           strcmp(s->title, e->title) == 0 &&
           strcmp(s->subtitle, e->subtitle) == 0 &&
           strcmp(s->body, e->body) == 0;
}

static void le_apply_step(EdLoreEditor *ed, EdLoreEntry *e, const EdLoreUndoStep *s) {
    e->category = s->category;
    memcpy(e->id,       s->id,       sizeof(e->id));
    memcpy(e->act,      s->act,      sizeof(e->act));
    memcpy(e->title,    s->title,    sizeof(e->title));
    memcpy(e->subtitle, s->subtitle, sizeof(e->subtitle));
    memcpy(e->body,     s->body,     sizeof(e->body));
    ed->caret             = s->caret;
    ed->sel_anchor        = s->sel_anchor;
    le_clamp_caret(ed, e);
    ed->body_reveal_caret = true;
    ed->caret_blink_s     = 0.0f;
    ed->last_edit_kind    = 0u;
}

static void le_push_step_raw(EdLoreUndoStep *stack, uint32_t *count,
                             const EdLoreUndoStep *step) {
    if (*count >= ED_LORE_UNDO_CAP) {
        memmove(&stack[0], &stack[1], (ED_LORE_UNDO_CAP - 1u) * sizeof(EdLoreUndoStep));
        stack[ED_LORE_UNDO_CAP - 1u] = *step;
        *count = ED_LORE_UNDO_CAP;
    } else {
        stack[(*count)++] = *step;
    }
}

void ed_lore_editor_push_undo(EdLoreEditor *ed) {
    EdLoreEntry *e = le_sel(ed);
    if (!e || !ed->undo) return;
    if (ed->undo_entry_uid != e->uid) {
        le_clear_undo(ed);
    }
    if (ed->undo_count > 0u && le_step_matches_entry(&ed->undo[ed->undo_count - 1u], e)) {
        return;
    }
    EdLoreUndoStep snap;
    le_capture_step(&snap, e, ed->caret, ed->sel_anchor);
    le_push_step_raw(ed->undo, &ed->undo_count, &snap);
    ed->redo_count = 0u;
}

static void le_push_undo_coalesced(EdLoreEditor *ed, uint8_t kind) {
    EdLoreEntry *e = le_sel(ed);
    if (!e) return;
    bool same = (kind != 0u && kind == ed->last_edit_kind &&
                 ed->undo_entry_uid == e->uid &&
                 ed->undo_count > 0u &&
                 (ed->time_s - ed->last_type_time_s) < 0.45f);
    if (!same) {
        ed_lore_editor_push_undo(ed);
    }
    ed->last_edit_kind   = kind;
    ed->last_type_time_s = ed->time_s;
}

bool ed_lore_editor_undo(EdLoreEditor *ed) {
    EdLoreEntry *e = le_sel(ed);
    if (!e || !ed->undo || !ed->redo) return false;
    if (ed->undo_entry_uid != e->uid || ed->undo_count == 0u) return false;

    EdLoreUndoStep cur;
    le_capture_step(&cur, e, ed->caret, ed->sel_anchor);
    le_push_step_raw(ed->redo, &ed->redo_count, &cur);

    EdLoreUndoStep prev = ed->undo[--ed->undo_count];
    le_apply_step(ed, e, &prev);
    return true;
}

bool ed_lore_editor_redo(EdLoreEditor *ed) {
    EdLoreEntry *e = le_sel(ed);
    if (!e || !ed->undo || !ed->redo) return false;
    if (ed->undo_entry_uid != e->uid || ed->redo_count == 0u) return false;

    EdLoreUndoStep cur;
    le_capture_step(&cur, e, ed->caret, ed->sel_anchor);
    le_push_step_raw(ed->undo, &ed->undo_count, &cur);

    EdLoreUndoStep next = ed->redo[--ed->redo_count];
    le_apply_step(ed, e, &next);
    return true;
}

static bool le_body_replace_range(EdLoreEditor *ed, uint32_t lo, uint32_t hi,
                                  const char *utf8, size_t len, bool push_undo) {
    EdLoreEntry *e = le_sel(ed);
    if (!e) return false;
    uint32_t blen = (uint32_t)strlen(e->body);
    if (lo > blen) lo = blen;
    if (hi > blen) hi = blen;
    if (lo > hi) { uint32_t t = lo; lo = hi; hi = t; }

    /* Sanitize incoming text (normalize CRLF/CR -> LF, tab -> 2 spaces). */
    char clean[ED_LORE_BODY_CAP];
    size_t clen = 0u;
    if (utf8 && len > 0u) {
        for (size_t i = 0u; i < len && clen + 1u < sizeof(clean); ++i) {
            unsigned char c = (unsigned char)utf8[i];
            if (c == '\0') break;
            if (c == '\r') {
                if (i + 1u < len && utf8[i + 1u] == '\n') ++i;
                clean[clen++] = '\n';
            } else if (c == '\t') {
                if (clen + 2u < sizeof(clean)) {
                    clean[clen++] = ' ';
                    clean[clen++] = ' ';
                }
            } else if (c == '\n' || (c >= 0x20u && c != 0x7Fu)) {
                clean[clen++] = (char)c;
            }
        }
    }

    uint32_t keep_tail = blen - hi;
    uint32_t max_ins   = (ED_LORE_BODY_CAP - 1u) - (lo + keep_tail);
    if (clen > (size_t)max_ins) {
        clen = (size_t)max_ins;
        while (clen > 0u && le_is_utf8_cont((unsigned char)clean[clen])) --clen;
    }

    if (lo == hi && clen == 0u) return false;
    if (push_undo) ed_lore_editor_push_undo(ed);

    memmove(e->body + lo + clen, e->body + hi, (size_t)keep_tail + 1u);
    if (clen > 0u) memcpy(e->body + lo, clean, clen);

    ed->caret             = lo + (uint32_t)clen;
    ed->sel_anchor        = ed->caret;
    ed->preferred_x       = -1.0f;
    ed->body_reveal_caret = true;
    ed->caret_blink_s     = 0.0f;
    return true;
}

bool ed_lore_editor_body_insert(EdLoreEditor *ed, const char *utf8, size_t len) {
    EdLoreEntry *e = le_sel(ed);
    if (!e || !utf8 || len == 0u) return false;
    le_clamp_caret(ed, e);
    uint32_t lo = 0u, hi = 0u;
    le_sel_range(ed, (uint32_t)strlen(e->body), &lo, &hi);
    ed->last_edit_kind = 0u;
    return le_body_replace_range(ed, lo, hi, utf8, len, true);
}

bool ed_lore_editor_body_delete_sel(EdLoreEditor *ed) {
    EdLoreEntry *e = le_sel(ed);
    if (!e) return false;
    le_clamp_caret(ed, e);
    uint32_t lo = 0u, hi = 0u;
    le_sel_range(ed, (uint32_t)strlen(e->body), &lo, &hi);
    if (lo == hi) return false;
    ed->last_edit_kind = 0u;
    return le_body_replace_range(ed, lo, hi, NULL, 0u, true);
}

void ed_lore_editor_body_select_all(EdLoreEditor *ed) {
    const EdLoreEntry *e = le_sel_const(ed);
    if (!e) return;
    ed->sel_anchor    = 0u;
    ed->caret         = (uint32_t)strlen(e->body);
    ed->caret_blink_s = 0.0f;
}

bool ed_lore_editor_body_copy(const EdLoreEditor *ed) {
    const EdLoreEntry *e = le_sel_const(ed);
    if (!e) return false;
    uint32_t lo = 0u, hi = 0u;
    le_sel_range(ed, (uint32_t)strlen(e->body), &lo, &hi);
    if (lo == hi) return false;
    @autoreleasepool {
        NSString *ns = [[NSString alloc] initWithBytes:e->body + lo
                                                length:(NSUInteger)(hi - lo)
                                              encoding:NSUTF8StringEncoding];
        if (!ns) return false;
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        [pb clearContents];
        return [pb setString:ns forType:NSPasteboardTypeString] == YES;
    }
}

bool ed_lore_editor_body_cut(EdLoreEditor *ed) {
    if (!ed_lore_editor_body_copy(ed)) return false;
    return ed_lore_editor_body_delete_sel(ed);
}

bool ed_lore_editor_body_paste(EdLoreEditor *ed) {
    if (!le_sel(ed)) return false;
    @autoreleasepool {
        NSString *ns = [[NSPasteboard generalPasteboard] stringForType:NSPasteboardTypeString];
        if (!ns || ns.length == 0) return false;
        const char *cs = ns.UTF8String;
        if (!cs || cs[0] == '\0') return false;
        return ed_lore_editor_body_insert(ed, cs, strlen(cs));
    }
}

/* -------------------------------------------------------------------------- */
/* 7. Stats & Art-Direction Lint                                              */
/* -------------------------------------------------------------------------- */

EdLoreStats ed_lore_editor_compute_stats(const char *utf8) {
    EdLoreStats st = { 0u, 0u, 0u, 0u, 0.0f };
    if (!utf8 || utf8[0] == '\0') return st;

    bool in_word = false;
    st.lines = 1u;
    for (const unsigned char *p = (const unsigned char *)utf8; *p != '\0'; ++p) {
        st.bytes++;
        if (!le_is_utf8_cont(*p)) st.chars++;
        if (*p == '\n') st.lines++;
        if (le_is_space_byte(*p)) {
            in_word = false;
        } else if (!in_word) {
            in_word = true;
            st.words++;
        }
    }
    /* ~200 WPM comfortable narrative/subtitle pace (0.30 s / word). */
    if (st.words > 0u) {
        st.read_time_s = fmaxf(0.5f, (float)st.words * 0.30f);
    }
    return st;
}

uint32_t ed_lore_editor_lint_text(const char *utf8) {
    if (!utf8 || utf8[0] == '\0') return ED_LORE_LINT_NONE;
    uint32_t m = ED_LORE_LINT_NONE;
    if (le_contains_blue_crystal(utf8))        m |= ED_LORE_LINT_BLUE_CRYSTAL;
    if (le_ascii_icontains(utf8, "cyan"))      m |= ED_LORE_LINT_CYAN;
    if (le_ascii_icontains(utf8, "skitterer")) m |= ED_LORE_LINT_SKITTERER;
    if (le_ascii_icontains(utf8, "manta"))     m |= ED_LORE_LINT_MANTA;
    return m;
}

uint32_t ed_lore_editor_lint_entry(const EdLoreEntry *e) {
    if (!e) return ED_LORE_LINT_NONE;
    return ed_lore_editor_lint_text(e->title) |
           ed_lore_editor_lint_text(e->subtitle) |
           ed_lore_editor_lint_text(e->act) |
           ed_lore_editor_lint_text(e->body);
}

uint32_t ed_lore_editor_lint_all(const EdLoreEditor *ed, uint32_t *out_flagged_count) {
    uint32_t all = ED_LORE_LINT_NONE;
    uint32_t cnt = 0u;
    if (ed && ed->initialized) {
        for (uint32_t i = 0u; i < ed->count; ++i) {
            uint32_t m = ed_lore_editor_lint_entry(&ed->entries[i]);
            if (m != 0u) { all |= m; ++cnt; }
        }
    }
    if (out_flagged_count) *out_flagged_count = cnt;
    return all;
}

size_t ed_lore_editor_format_lint(uint32_t mask, char *out, size_t cap) {
    if (!out || cap == 0u) return 0u;
    if (mask == ED_LORE_LINT_NONE) {
        snprintf(out, cap, "AD LINT: OK");
        return strlen(out);
    }
    static const struct { uint32_t bit; const char *term; } k_terms[4] = {
        { ED_LORE_LINT_BLUE_CRYSTAL, "blue crystal" },
        { ED_LORE_LINT_CYAN,         "cyan" },
        { ED_LORE_LINT_SKITTERER,    "skitterer" },
        { ED_LORE_LINT_MANTA,        "manta" }
    };
    size_t pos = (size_t)snprintf(out, cap, "AD LINT: ");
    bool first = true;
    for (int i = 0; i < 4 && pos + 1u < cap; ++i) {
        if ((mask & k_terms[i].bit) == 0u) continue;
        int n = snprintf(out + pos, cap - pos, "%s\"%s\"",
                         first ? "" : ", ", k_terms[i].term);
        if (n > 0) {
            pos += (size_t)n < (cap - pos) ? (size_t)n : (cap - pos - 1u);
        }
        first = false;
    }
    return pos;
}

/* -------------------------------------------------------------------------- */
/* 8. Word-Wrap & Text Measurement Helpers                                    */
/* -------------------------------------------------------------------------- */

typedef struct LeWrapLine {
    uint32_t start; /* byte offset in source */
    uint32_t end;   /* byte offset in source (excludes trailing '\n') */
} LeWrapLine;

static float le_measure_slice(const char *s, uint32_t start, uint32_t end, EdFontId font) {
    if (!s || end <= start) return 0.0f;
    char tmp[ED_LORE_BODY_CAP];
    uint32_t n = end - start;
    if (n >= sizeof(tmp)) n = (uint32_t)sizeof(tmp) - 1u;
    memcpy(tmp, s + start, n);
    tmp[n] = '\0';
    float w = ed_ui_measure_text(tmp, font);
    if (w <= 0.0f) {
        /* Fallback for headless/uninitialized font atlas. */
        float cw = (font == ED_FONT_SERIF) ? 8.2f : 6.8f;
        uint32_t cps = 0u;
        for (uint32_t i = 0u; i < n; ++i) {
            if (!le_is_utf8_cont((unsigned char)tmp[i])) ++cps;
        }
        w = (float)cps * cw;
    }
    return w;
}

static uint32_t le_wrap_text(const char *s, uint32_t len, EdFontId font,
                             float max_w, LeWrapLine *out, uint32_t cap) {
    if (!out || cap == 0u) return 0u;
    if (max_w < 24.0f) max_w = 24.0f;
    if (!s || len == 0u) {
        out[0] = (LeWrapLine){ 0u, 0u };
        return 1u;
    }

    uint32_t n = 0u;
    uint32_t pos = 0u;
    while (pos <= len && n < cap) {
        /* Find end of hard line. */
        uint32_t nl = pos;
        while (nl < len && s[nl] != '\n') ++nl;

        if (nl == pos) {
            out[n++] = (LeWrapLine){ pos, pos };
        } else {
            uint32_t ls = pos;
            while (ls < nl && n < cap) {
                if (le_measure_slice(s, ls, nl, font) <= max_w) {
                    out[n++] = (LeWrapLine){ ls, nl };
                    break;
                }
                uint32_t cur = ls;
                uint32_t last_break = ls;
                uint32_t last_fit = ls;
                while (cur < nl) {
                    uint32_t nxt = le_utf8_next(s, nl, cur);
                    if (le_measure_slice(s, ls, nxt, font) > max_w) break;
                    last_fit = nxt;
                    if (s[cur] == ' ' || s[cur] == '\t') {
                        last_break = nxt;
                    }
                    cur = nxt;
                }
                uint32_t brk = (last_break > ls) ? last_break : last_fit;
                if (brk <= ls) brk = le_utf8_next(s, nl, ls);
                out[n++] = (LeWrapLine){ ls, brk };
                ls = brk;
            }
        }

        if (nl >= len) break;
        pos = nl + 1u;
        if (pos == len && n < cap) {
            /* Trailing newline produces a final empty line for the caret. */
            out[n++] = (LeWrapLine){ len, len };
            break;
        }
    }
    if (n == 0u) {
        out[0] = (LeWrapLine){ 0u, 0u };
        n = 1u;
    }
    return n;
}

static void le_draw_slice(EdRect r, const char *s, uint32_t start, uint32_t end,
                          EdFontId font, uint32_t col, int align) {
    if (!s || end <= start) return;
    /* Trim trailing spaces when centering/right-aligning wrapped preview lines. */
    if (align != -1) {
        while (end > start && (s[end - 1u] == ' ' || s[end - 1u] == '\t')) --end;
        if (end <= start) return;
    }
    char tmp[ED_LORE_BODY_CAP];
    uint32_t n = end - start;
    if (n >= sizeof(tmp)) n = (uint32_t)sizeof(tmp) - 1u;
    memcpy(tmp, s + start, n);
    tmp[n] = '\0';
    ed_ui_label_at(r, tmp, font, col, align);
}

static uint32_t le_line_for_offset(const LeWrapLine *lines, uint32_t n, uint32_t off) {
    for (uint32_t i = 0u; i < n; ++i) {
        if (off < lines[i].end) return i;
        if (off == lines[i].end) {
            /* Prefer next wrapped line only if it starts at `off`? Keep on current
             * unless it's a soft-wrap boundary and there is a following line. */
            if (i + 1u < n && lines[i + 1u].start == off && lines[i].end > lines[i].start) {
                return i + 1u;
            }
            return i;
        }
    }
    return n > 0u ? (n - 1u) : 0u;
}

static uint32_t le_offset_for_x(const char *s, LeWrapLine ln, EdFontId font, float rel_x) {
    if (rel_x <= 0.0f || ln.end <= ln.start) return ln.start;
    uint32_t cur = ln.start;
    float prev_w = 0.0f;
    while (cur < ln.end) {
        uint32_t nxt = le_utf8_next(s, ln.end, cur);
        float w = le_measure_slice(s, ln.start, nxt, font);
        if (rel_x <= (prev_w + w) * 0.5f) return cur;
        prev_w = w;
        cur = nxt;
    }
    return ln.end;
}

static float le_draw_pill(float x, float y, float h, const char *text,
                          uint32_t bg, uint32_t border, uint32_t fg, bool right_align) {
    if (!text || !text[0]) return 0.0f;
    float tw = ed_ui_measure_text(text, ED_FONT_UI_SM);
    if (tw <= 0.0f) tw = (float)strlen(text) * 6.0f;
    float bw = ceilf(tw + 14.0f);
    float bx = right_align ? (x - bw) : x;
    EdRect r = { bx, y, bw, h };
    ed_ui_draw_rect(r, h * 0.5f, bg, border, le_hairline());
    ed_ui_label_at((EdRect){ bx + 5.0f, y, bw - 10.0f, h }, text, ED_FONT_UI_SM, fg, 0);
    return bw;
}

static void le_draw_double_frame(EdRect r, float radius, uint32_t fill, bool corners) {
    float hl = le_hairline();
    ed_ui_draw_shadow(r, radius, 16.0f, 0.0f, 6.0f, LE_COL_SHADOW);
    ed_ui_draw_rect(r, radius, fill, LE_COL_GOLD_LINE, hl);
    if (r.w > 16.0f && r.h > 16.0f) {
        EdRect inner = { r.x + 5.0f, r.y + 5.0f, r.w - 10.0f, r.h - 10.0f };
        float ir = radius > 3.0f ? (radius - 3.0f) : 0.0f;
        ed_ui_draw_rect(inner, ir, 0u, LE_COL_GOLD_SUBTLE, hl);
        if (corners) {
            float dr = 2.5f;
            ed_ui_draw_diamond((EdVec2){ inner.x, inner.y }, dr, LE_COL_GOLD, 0u, 0.0f);
            ed_ui_draw_diamond((EdVec2){ inner.x + inner.w, inner.y }, dr, LE_COL_GOLD, 0u, 0.0f);
            ed_ui_draw_diamond((EdVec2){ inner.x, inner.y + inner.h }, dr, LE_COL_GOLD, 0u, 0.0f);
            ed_ui_draw_diamond((EdVec2){ inner.x + inner.w, inner.y + inner.h }, dr, LE_COL_GOLD, 0u, 0.0f);
        }
    }
}

static void le_draw_filigree_rule(float x0, float x1, float y) {
    if (x1 <= x0 + 16.0f) return;
    float cx = 0.5f * (x0 + x1);
    float hl = le_hairline();
    ed_ui_draw_line((EdVec2){ x0, y }, (EdVec2){ cx - 8.0f, y }, hl, LE_COL_GOLD_LINE, false);
    ed_ui_draw_line((EdVec2){ cx + 8.0f, y }, (EdVec2){ x1, y }, hl, LE_COL_GOLD_LINE, false);
    ed_ui_draw_diamond((EdVec2){ cx, y }, 3.2f, LE_COL_GOLD, LE_COL_GOLD_BRIGHT, hl);
}

/* -------------------------------------------------------------------------- */
/* 9. Live SUNSTRING Georgia-Serif Preview Card                               */
/* -------------------------------------------------------------------------- */

static const char *le_preview_body_text(const EdLoreEntry *e) {
    if (!e) return "";
    if (e->body[0] != '\0') return e->body;
    if (e->category == ED_LORE_CAT_CHAPTER || e->category == ED_LORE_CAT_BOSS) {
        return e->subtitle;
    }
    return "";
}

void ed_lore_editor_draw_preview(const EdLoreEditor *ed,
                                 const EdLoreEntry *e,
                                 EdLorePreviewMode mode,
                                 EdRect rect) {
    if (rect.w < 40.0f || rect.h < 40.0f) return;
    float hl = le_hairline();
    const char *game_name = (ed && ed->title_name[0]) ? ed->title_name : "SUNSTRING";
    const char *epigraph  = (ed && ed->title_epigraph[0]) ? ed->title_epigraph : "THE HELD HOUR";

    ed_ui_draw_rect(rect, ED_UI_RAD_CARD, LE_COL_VOID, LE_COL_GOLD_SUBTLE, hl);
    ed_ui_push_clip(rect);

    if (!e) {
        ed_ui_label_at(rect, "Select or create a lore entry to preview.",
                       ED_FONT_SERIF, LE_COL_ASH, 0);
        ed_ui_pop_clip();
        return;
    }

    char eyebrow[96];
    if (e->category == ED_LORE_CAT_CHAPTER && e->act[0] != '\0') {
        snprintf(eyebrow, sizeof(eyebrow), "CHAPTER %s", e->act);
    } else if (e->act[0] != '\0') {
        snprintf(eyebrow, sizeof(eyebrow), "%s  |  %s  |  #%s",
                 ed_lore_category_name(e->category), e->act, e->id);
    } else {
        snprintf(eyebrow, sizeof(eyebrow), "%s  |  #%s",
                 ed_lore_category_name(e->category), e->id);
    }

    const char *body_txt = le_preview_body_text(e);
    const char *title_txt = e->title[0] != '\0'
        ? e->title
        : (e->category == ED_LORE_CAT_PROMPT ? "HUD PROMPT" : "UNTITLED");
    bool show_sub = (e->subtitle[0] != '\0' && body_txt != e->subtitle);
    EdLoreStats st = ed_lore_editor_compute_stats(body_txt);

    LeWrapLine wlines[ED_LORE_MAX_WRAP];
    const float serif_lh = 22.0f;

    if (mode == ED_LORE_PREV_STELE) {
        float pad = 16.0f;
        float cw  = fminf(rect.w - pad * 2.0f, 380.0f);
        float ch  = fminf(rect.h - pad * 2.0f, 440.0f);
        if (cw < 80.0f) cw = rect.w - 8.0f;
        if (ch < 80.0f) ch = rect.h - 8.0f;
        EdRect card = {
            rect.x + 0.5f * (rect.w - cw),
            rect.y + 0.5f * (rect.h - ch),
            cw, ch
        };
        le_draw_double_frame(card, 6.0f, LE_COL_OBSIDIAN, true);

        float ix = card.x + 22.0f;
        float iw = fmaxf(40.0f, card.w - 44.0f);
        uint32_t wn = le_wrap_text(body_txt, (uint32_t)strlen(body_txt),
                                   ED_FONT_SERIF, iw, wlines, ED_LORE_MAX_WRAP);

        float content_h = 16.0f + 8.0f + 24.0f + (show_sub ? 18.0f : 0.0f) +
                          22.0f + (float)wn * serif_lh;
        float avail_h = card.h - 56.0f;
        float y = card.y + 22.0f + fmaxf(0.0f, 0.5f * (avail_h - content_h));

        ed_ui_push_clip((EdRect){ card.x + 10.0f, card.y + 10.0f, card.w - 20.0f, card.h - 34.0f });
        ed_ui_label_at((EdRect){ ix, y, iw, 16.0f }, eyebrow, ED_FONT_UI_SM, LE_COL_GOLD_DIM, 0);
        y += 22.0f;

        ed_ui_label_at((EdRect){ ix, y, iw, 24.0f }, title_txt, ED_FONT_SERIF, LE_COL_GOLD_BRIGHT, 0);
        y += 24.0f;

        if (show_sub) {
            ed_ui_label_at((EdRect){ ix, y, iw, 16.0f }, e->subtitle, ED_FONT_UI_SM, LE_COL_GOLD, 0);
            y += 18.0f;
        }

        y += 8.0f;
        le_draw_filigree_rule(ix + iw * 0.14f, ix + iw * 0.86f, y);
        y += 14.0f;

        if (body_txt[0] == '\0') {
            ed_ui_label_at((EdRect){ ix, y, iw, serif_lh }, "(empty inscription)",
                           ED_FONT_SERIF, LE_COL_ASH_DIM, 0);
        } else {
            for (uint32_t i = 0u; i < wn; ++i) {
                if (y > card.y + card.h - 28.0f) break;
                le_draw_slice((EdRect){ ix - 2.0f, y, iw + 4.0f, serif_lh },
                              body_txt, wlines[i].start, wlines[i].end,
                              ED_FONT_SERIF, LE_COL_IVORY, 0);
                y += serif_lh;
            }
        }
        ed_ui_pop_clip();

        char colophon[280];
        snprintf(colophon, sizeof(colophon), "%s  -  %s", game_name, epigraph);
        ed_ui_label_at((EdRect){ ix, card.y + card.h - 24.0f, iw, 14.0f },
                       colophon, ED_FONT_UI_SM, LE_COL_ASH_DIM, 0);

    } else if (mode == ED_LORE_PREV_CODEX) {
        float pad = 12.0f;
        EdRect page = { rect.x + pad, rect.y + pad, rect.w - pad * 2.0f, rect.h - pad * 2.0f };
        le_draw_double_frame(page, 4.0f, LE_COL_PANEL, false);

        float ix = page.x + 20.0f;
        float iw = fmaxf(40.0f, page.w - 40.0f);
        float y  = page.y + 14.0f;

        /* Running folio header */
        char hdr_l[160];
        snprintf(hdr_l, sizeof(hdr_l), "%s CODEX", game_name);
        ed_ui_label_at((EdRect){ ix, y, iw * 0.6f, 16.0f }, hdr_l, ED_FONT_UI_SM, LE_COL_GOLD_DIM, -1);
        ed_ui_label_at((EdRect){ ix, y, iw, 16.0f }, eyebrow, ED_FONT_UI_SM, LE_COL_ASH, 1);
        y += 20.0f;
        ed_ui_draw_line((EdVec2){ ix, y }, (EdVec2){ ix + iw, y }, hl, LE_COL_GOLD_SUBTLE, false);
        y += 14.0f;

        ed_ui_push_clip((EdRect){ page.x + 10.0f, y, page.w - 20.0f, fmaxf(10.0f, page.y + page.h - y - 30.0f) });
        ed_ui_label_at((EdRect){ ix, y, iw, 24.0f }, title_txt, ED_FONT_SERIF, LE_COL_GOLD_BRIGHT, -1);
        y += 26.0f;

        if (show_sub) {
            (void)le_draw_pill(ix, y, 18.0f, e->subtitle,
                               LE_COL_GOLD_BG, LE_COL_GOLD_LINE, LE_COL_GOLD_BRIGHT, false);
            y += 26.0f;
        } else {
            y += 6.0f;
        }

        /* Framed quote band with antique-gold left bar */
        float qx = ix + 14.0f;
        float qw = fmaxf(32.0f, iw - 24.0f);
        uint32_t wn = le_wrap_text(body_txt, (uint32_t)strlen(body_txt),
                                   ED_FONT_SERIF, qw, wlines, ED_LORE_MAX_WRAP);
        float qh = fmaxf(serif_lh, (float)wn * serif_lh) + 20.0f;
        float max_qh = fmaxf(36.0f, page.y + page.h - 36.0f - y);
        if (qh > max_qh) qh = max_qh;

        EdRect qbox = { ix, y, iw, qh };
        ed_ui_draw_rect(qbox, 3.0f, LE_COL_OBSIDIAN, LE_COL_GOLD_SUBTLE, hl);
        ed_ui_draw_rect((EdRect){ ix, y, 2.5f, qh }, 1.0f, LE_COL_GOLD, 0u, 0.0f);

        float qy = y + 10.0f;
        if (body_txt[0] == '\0') {
            ed_ui_label_at((EdRect){ qx, qy, qw, serif_lh }, "(no body text)",
                           ED_FONT_SERIF, LE_COL_ASH_DIM, -1);
        } else {
            for (uint32_t i = 0u; i < wn; ++i) {
                if (qy + serif_lh > qbox.y + qbox.h - 4.0f) break;
                le_draw_slice((EdRect){ qx, qy, qw + 4.0f, serif_lh },
                              body_txt, wlines[i].start, wlines[i].end,
                              ED_FONT_SERIF, LE_COL_IVORY, -1);
                qy += serif_lh;
            }
        }
        ed_ui_pop_clip();

        /* Footer schema key + read time */
        float fy = page.y + page.h - 26.0f;
        ed_ui_draw_line((EdVec2){ ix, fy - 4.0f }, (EdVec2){ ix + iw, fy - 4.0f },
                        hl, LE_COL_GOLD_SUBTLE, false);
        char path_lbl[96];
        snprintf(path_lbl, sizeof(path_lbl), "%s[\"%s\"]",
                 ed_lore_category_json_key(e->category), e->id);
        ed_ui_label_at((EdRect){ ix, fy, iw * 0.65f, 16.0f }, path_lbl, ED_FONT_MONO, LE_COL_ASH, -1);
        char rt_lbl[64];
        snprintf(rt_lbl, sizeof(rt_lbl), "%u w  |  %.1fs", st.words, (double)st.read_time_s);
        ed_ui_label_at((EdRect){ ix, fy, iw, 16.0f }, rt_lbl, ED_FONT_MONO, LE_COL_GOLD_DIM, 1);

    } else {
        /* ED_LORE_PREV_SUBTITLE: simulated 16:9 dusk horizon + lower-third banner */
        float pad = 12.0f;
        float vw  = rect.w - pad * 2.0f;
        float vh  = fminf(rect.h - pad * 2.0f, vw * 0.62f);
        if (vh < 130.0f) vh = rect.h - pad * 2.0f;
        EdRect vp = {
            rect.x + pad,
            rect.y + 0.5f * (rect.h - vh),
            vw, vh
        };
        ed_ui_draw_rect(vp, 6.0f, 0xFF100C12u, LE_COL_BRONZE_LINE, hl);

        /* Subtle Helion eclipse-ring silhouette & horizon line */
        float hy = vp.y + vp.h * 0.56f;
        float cx = vp.x + vp.w * 0.5f;
        float sr = fminf(vp.w, vp.h) * 0.22f;
        ed_ui_draw_circle((EdVec2){ cx, hy - sr * 0.45f }, sr,
                          0xFF140F14u, LE_COL_GOLD_SUBTLE, 1.5f);
        ed_ui_draw_circle((EdVec2){ cx, hy - sr * 0.45f }, sr * 1.28f,
                          0u, 0x1AD4A24Cu, hl);
        ed_ui_draw_rect((EdRect){ vp.x + 1.0f, hy, vp.w - 2.0f, vp.y + vp.h - hy - 1.0f },
                        0.0f, 0xFF0A080Cu, 0u, 0.0f);
        ed_ui_draw_line((EdVec2){ vp.x + 12.0f, hy }, (EdVec2){ vp.x + vp.w - 12.0f, hy },
                        hl, LE_COL_HORIZON_GLOW, false);
        ed_ui_label_at((EdRect){ vp.x + 10.0f, vp.y + 8.0f, vp.w - 20.0f, 14.0f },
                       "16:9 HUD PREVIEW", ED_FONT_UI_SM, LE_COL_ASH_DIM, -1);

        /* Lower-third subtitle banner */
        float bx = vp.x + 14.0f;
        float bw = fmaxf(60.0f, vp.w - 28.0f);
        float iw = fmaxf(40.0f, bw - 28.0f);
        uint32_t wn = le_wrap_text(body_txt, (uint32_t)strlen(body_txt),
                                   ED_FONT_SERIF, iw, wlines, ED_LORE_MAX_WRAP);
        uint32_t vis_n = wn > 3u ? 3u : wn;
        bool has_hdr = (e->title[0] != '\0' || e->subtitle[0] != '\0');
        float bh = 18.0f + (has_hdr ? 18.0f : 0.0f) + (float)vis_n * serif_lh + 10.0f;
        if (bh > vp.h - 24.0f) bh = vp.h - 24.0f;
        EdRect ban = { bx, vp.y + vp.h - bh - 12.0f, bw, bh };

        ed_ui_draw_rect(ban, 4.0f, LE_COL_BANNER_BG, LE_COL_GOLD_LINE, hl);
        /* Double-hairline top & bottom antique-gold accents */
        ed_ui_draw_line((EdVec2){ ban.x + 8.0f, ban.y + 3.5f },
                        (EdVec2){ ban.x + ban.w - 8.0f, ban.y + 3.5f },
                        hl, LE_COL_GOLD_SUBTLE, false);
        ed_ui_draw_line((EdVec2){ ban.x + 8.0f, ban.y + ban.h - 3.5f },
                        (EdVec2){ ban.x + ban.w - 8.0f, ban.y + ban.h - 3.5f },
                        hl, LE_COL_GOLD_SUBTLE, false);

        float by = ban.y + 10.0f;
        if (has_hdr) {
            char spk[288];
            if (show_sub && e->title[0] != '\0') {
                snprintf(spk, sizeof(spk), "%s  -  %s", e->title, e->subtitle);
            } else if (e->title[0] != '\0') {
                snprintf(spk, sizeof(spk), "%s", e->title);
            } else {
                snprintf(spk, sizeof(spk), "%s", e->subtitle);
            }
            ed_ui_label_at((EdRect){ ban.x + 14.0f, by, iw, 15.0f },
                           spk, ED_FONT_UI_SM, LE_COL_GOLD, 0);
            by += 17.0f;
        }
        if (body_txt[0] == '\0') {
            ed_ui_label_at((EdRect){ ban.x + 14.0f, by, iw, serif_lh },
                           "(empty subtitle)", ED_FONT_SERIF, LE_COL_ASH_DIM, 0);
        } else {
            for (uint32_t i = 0u; i < vis_n; ++i) {
                le_draw_slice((EdRect){ ban.x + 12.0f, by, iw + 4.0f, serif_lh },
                              body_txt, wlines[i].start, wlines[i].end,
                              ED_FONT_SERIF, LE_COL_IVORY, 0);
                by += serif_lh;
            }
        }

        /* Hold-duration readout */
        char hold[64];
        snprintf(hold, sizeof(hold), "HOLD ~%.1fs%s",
                 (double)fmaxf(1.5f, st.read_time_s),
                 wn > 3u ? "  (>3 lines)" : "");
        ed_ui_label_at((EdRect){ vp.x + 10.0f, vp.y + 8.0f, vp.w - 20.0f, 14.0f },
                       hold, ED_FONT_MONO, wn > 3u ? LE_COL_WARN : LE_COL_GOLD_DIM, 1);
    }

    ed_ui_pop_clip();
}

/* -------------------------------------------------------------------------- */
/* 10. Multi-Line Word-Wrapped Body Editor Widget                             */
/* -------------------------------------------------------------------------- */

static bool le_draw_body_editor(EdLoreEditor *ed, EdLoreEntry *e, EdRect box,
                                bool *out_save_req) {
    if (!ed || !e || box.w < 30.0f || box.h < 30.0f) return false;
    const EdInput *in = ed_ui_get_input();
    float hl = le_hairline();
    bool changed = false;

    const float pad_x  = 8.0f;
    const float pad_y  = 6.0f;
    const float sb_w   = 5.0f;
    const float line_h = 17.5f;
    const EdFontId font = ED_FONT_UI;
    float inner_w = fmaxf(24.0f, box.w - pad_x * 2.0f - sb_w - 2.0f);
    float inner_h = fmaxf(16.0f, box.h - pad_y * 2.0f);

    le_clamp_caret(ed, e);
    uint32_t blen = (uint32_t)strlen(e->body);

    LeWrapLine lines[ED_LORE_MAX_WRAP];
    uint32_t nlines = le_wrap_text(e->body, blen, font, inner_w, lines, ED_LORE_MAX_WRAP);
    float total_h = (float)nlines * line_h;
    float max_scroll = fmaxf(0.0f, total_h - inner_h);

    bool hovered = in && ed_ui_rect_contains(box, in->mx, in->my) &&
                   !ed_ui_is_point_in_popup(in->mx, in->my);
    if (hovered) ed_ui_set_cursor_hint(ED_CURSOR_IBEAM);

    if (in) {
        if (in->focus_lost) {
            ed->body_dragging = false;
        }
        if (hovered && fabsf(in->scroll_y) > 0.001f) {
            float step = in->precise_scroll ? 1.0f : 24.0f;
            ed->body_scroll_y = le_clampf(ed->body_scroll_y - in->scroll_y * step, 0.0f, max_scroll);
        }

        if ((in->pressed & ED_MB_LEFT) != 0u) {
            if (hovered) {
                ed_ui_clear_active();
                ed->body_focused  = true;
                ed->body_dragging = true;
                ed->caret_blink_s = 0.0f;
                ed->last_edit_kind = 0u;

                float ry = (in->my - (box.y + pad_y)) + ed->body_scroll_y;
                int32_t li = (int32_t)floorf(ry / line_h);
                if (li < 0) li = 0;
                if ((uint32_t)li >= nlines) li = (int32_t)nlines - 1;
                float rx = in->mx - (box.x + pad_x);
                uint32_t off = le_offset_for_x(e->body, lines[li], font, rx);

                if (in->clicks >= 3u) {
                    uint32_t a = off, b = off;
                    while (a > 0u && e->body[a - 1u] != '\n') --a;
                    while (b < blen && e->body[b] != '\n') ++b;
                    ed->sel_anchor = a;
                    ed->caret      = b;
                    ed->body_dragging = false;
                } else if (in->clicks == 2u) {
                    uint32_t a = off, b = off;
                    while (a > 0u && le_is_word_byte((unsigned char)e->body[a - 1u])) --a;
                    while (b < blen && le_is_word_byte((unsigned char)e->body[b])) ++b;
                    ed->sel_anchor = a;
                    ed->caret      = b;
                    ed->body_dragging = false;
                } else {
                    ed->caret = off;
                    if ((in->mods & ED_MOD_SHIFT) == 0u) ed->sel_anchor = off;
                }
                ed->preferred_x = -1.0f;
            } else {
                ed->body_focused  = false;
                ed->body_dragging = false;
            }
        } else if (ed->body_dragging) {
            if ((in->buttons & ED_MB_LEFT) == 0u) {
                ed->body_dragging = false;
            } else {
                float ry = (in->my - (box.y + pad_y)) + ed->body_scroll_y;
                int32_t li = (int32_t)floorf(ry / line_h);
                if (li < 0) li = 0;
                if ((uint32_t)li >= nlines) li = (int32_t)nlines - 1;
                float rx = in->mx - (box.x + pad_x);
                ed->caret = le_offset_for_x(e->body, lines[li], font, rx);
                ed->body_reveal_caret = true;
                ed->caret_blink_s = 0.0f;
            }
        }
    }

    if (ed_ui_is_text_active()) {
        ed->body_focused = false;
    }

    /* Keyboard handling */
    if (in && ed->body_focused) {
        bool cmd   = (in->mods & ED_MOD_CMD)   != 0u;
        bool shift = (in->mods & ED_MOD_SHIFT) != 0u;
        bool opt   = (in->mods & ED_MOD_OPT)   != 0u;
        bool ctrl  = (in->mods & ED_MOD_CTRL)  != 0u;

        uint8_t kc = in->key_count > 8u ? 8u : in->key_count;
        for (uint8_t i = 0u; i < kc; ++i) {
            uint16_t k = in->key_down[i];
            blen = (uint32_t)strlen(e->body);
            uint32_t lo = 0u, hi = 0u;
            le_sel_range(ed, blen, &lo, &hi);
            bool has_sel = (lo != hi);

            if (k == ED_KEY_ESC) {
                ed->body_focused = false;
                break;
            } else if (cmd && k == ED_KEY_A) {
                ed_lore_editor_body_select_all(ed);
            } else if (cmd && k == ED_KEY_C) {
                (void)ed_lore_editor_body_copy(ed);
            } else if (cmd && k == ED_KEY_X) {
                if (ed_lore_editor_body_cut(ed)) changed = true;
            } else if (cmd && k == ED_KEY_V) {
                if (ed_lore_editor_body_paste(ed)) changed = true;
            } else if (cmd && k == ED_KEY_Z) {
                if (shift ? ed_lore_editor_redo(ed) : ed_lore_editor_undo(ed)) changed = true;
            } else if (cmd && k == ED_KEY_Y) {
                if (ed_lore_editor_redo(ed)) changed = true;
            } else if (cmd && k == ED_KEY_S) {
                if (out_save_req) *out_save_req = true;
            } else if (k == ED_KEY_RETURN && !cmd && !ctrl) {
                ed->last_edit_kind = 0u;
                if (le_body_replace_range(ed, lo, hi, "\n", 1u, true)) changed = true;
            } else if (k == ED_KEY_TAB && !cmd && !ctrl) {
                ed->last_edit_kind = 0u;
                if (le_body_replace_range(ed, lo, hi, "  ", 2u, true)) changed = true;
            } else if (k == ED_KEY_BACKSPACE) {
                if (has_sel) {
                    if (ed_lore_editor_body_delete_sel(ed)) changed = true;
                } else if (ed->caret > 0u) {
                    uint32_t del_from = ed->caret;
                    if (cmd) {
                        uint32_t li = le_line_for_offset(lines, nlines, ed->caret);
                        del_from = lines[li].start;
                        if (del_from == ed->caret) del_from = le_utf8_prev(e->body, ed->caret);
                    } else if (opt) {
                        while (del_from > 0u && le_is_space_byte((unsigned char)e->body[del_from - 1u])) --del_from;
                        while (del_from > 0u && le_is_word_byte((unsigned char)e->body[del_from - 1u])) --del_from;
                        if (del_from == ed->caret) del_from = le_utf8_prev(e->body, ed->caret);
                    } else {
                        del_from = le_utf8_prev(e->body, ed->caret);
                    }
                    le_push_undo_coalesced(ed, (cmd || opt) ? 0u : 2u);
                    if (le_body_replace_range(ed, del_from, ed->caret, NULL, 0u, false)) changed = true;
                }
            } else if (k == ED_KEY_DELETE) {
                if (has_sel) {
                    if (ed_lore_editor_body_delete_sel(ed)) changed = true;
                } else if (ed->caret < blen) {
                    uint32_t del_to = le_utf8_next(e->body, blen, ed->caret);
                    le_push_undo_coalesced(ed, 2u);
                    if (le_body_replace_range(ed, ed->caret, del_to, NULL, 0u, false)) changed = true;
                }
            } else if (k == ED_KEY_LEFT) {
                uint32_t np = ed->caret;
                if (!shift && has_sel && !cmd && !opt) {
                    np = lo;
                } else if (cmd) {
                    uint32_t li = le_line_for_offset(lines, nlines, ed->caret);
                    np = lines[li].start;
                } else if (opt) {
                    while (np > 0u && le_is_space_byte((unsigned char)e->body[np - 1u])) --np;
                    while (np > 0u && le_is_word_byte((unsigned char)e->body[np - 1u])) --np;
                    if (np == ed->caret) np = le_utf8_prev(e->body, np);
                } else {
                    np = le_utf8_prev(e->body, np);
                }
                ed->caret = np;
                if (!shift) ed->sel_anchor = np;
                ed->preferred_x = -1.0f;
                ed->body_reveal_caret = true;
                ed->caret_blink_s = 0.0f;
                ed->last_edit_kind = 0u;
            } else if (k == ED_KEY_RIGHT) {
                uint32_t np = ed->caret;
                if (!shift && has_sel && !cmd && !opt) {
                    np = hi;
                } else if (cmd) {
                    uint32_t li = le_line_for_offset(lines, nlines, ed->caret);
                    np = lines[li].end;
                } else if (opt) {
                    while (np < blen && le_is_word_byte((unsigned char)e->body[np])) ++np;
                    while (np < blen && le_is_space_byte((unsigned char)e->body[np])) ++np;
                    if (np == ed->caret) np = le_utf8_next(e->body, blen, np);
                } else {
                    np = le_utf8_next(e->body, blen, np);
                }
                ed->caret = np;
                if (!shift) ed->sel_anchor = np;
                ed->preferred_x = -1.0f;
                ed->body_reveal_caret = true;
                ed->caret_blink_s = 0.0f;
                ed->last_edit_kind = 0u;
            } else if (k == ED_KEY_UP || k == ED_KEY_DOWN) {
                if (cmd) {
                    ed->caret = (k == ED_KEY_UP) ? 0u : blen;
                } else {
                    uint32_t li = le_line_for_offset(lines, nlines, ed->caret);
                    if (ed->preferred_x < 0.0f) {
                        ed->preferred_x = le_measure_slice(e->body, lines[li].start, ed->caret, font);
                    }
                    if (k == ED_KEY_UP) {
                        ed->caret = (li > 0u)
                            ? le_offset_for_x(e->body, lines[li - 1u], font, ed->preferred_x)
                            : 0u;
                    } else {
                        ed->caret = (li + 1u < nlines)
                            ? le_offset_for_x(e->body, lines[li + 1u], font, ed->preferred_x)
                            : blen;
                    }
                }
                if (!shift) ed->sel_anchor = ed->caret;
                ed->body_reveal_caret = true;
                ed->caret_blink_s = 0.0f;
                ed->last_edit_kind = 0u;
            }
        }

        /* Committed UTF-8 text input */
        if (ed->body_focused && !cmd && !ctrl && in->text_len > 0u) {
            uint32_t tlen = in->text_len > sizeof(in->text_utf8)
                ? (uint32_t)sizeof(in->text_utf8) : in->text_len;
            blen = (uint32_t)strlen(e->body);
            uint32_t lo = 0u, hi = 0u;
            le_sel_range(ed, blen, &lo, &hi);
            bool is_ws = (tlen == 1u && le_is_space_byte((unsigned char)in->text_utf8[0]));
            le_push_undo_coalesced(ed, (is_ws || lo != hi) ? 0u : 1u);
            if (le_body_replace_range(ed, lo, hi, in->text_utf8, tlen, false)) {
                changed = true;
            }
        }
    }

    if (changed) {
        blen = (uint32_t)strlen(e->body);
        nlines = le_wrap_text(e->body, blen, font, inner_w, lines, ED_LORE_MAX_WRAP);
        total_h = (float)nlines * line_h;
        max_scroll = fmaxf(0.0f, total_h - inner_h);
    }

    uint32_t caret_li = le_line_for_offset(lines, nlines, ed->caret);
    if (ed->body_reveal_caret) {
        float cy0 = (float)caret_li * line_h;
        float cy1 = cy0 + line_h;
        if (cy0 < ed->body_scroll_y) ed->body_scroll_y = cy0;
        if (cy1 > ed->body_scroll_y + inner_h) ed->body_scroll_y = cy1 - inner_h;
        ed->body_reveal_caret = false;
    }
    ed->body_scroll_y = le_clampf(ed->body_scroll_y, 0.0f, max_scroll);

    /* Draw box */
    uint32_t bdr = ed->body_focused ? LE_COL_GOLD : (hovered ? LE_COL_GOLD_LINE : LE_COL_GOLD_SUBTLE);
    ed_ui_draw_rect(box, ED_UI_RAD_CTRL, LE_COL_WELL, bdr, ed->body_focused ? 1.0f : hl);

    EdRect clip = { box.x + 2.0f, box.y + 2.0f, box.w - 4.0f, box.h - 4.0f };
    ed_ui_push_clip(clip);

    if (blen == 0u && !ed->body_focused) {
        ed_ui_label_at((EdRect){ box.x + pad_x, box.y + pad_y, inner_w, line_h },
                       "Write inscription, dialogue, or lore body...",
                       font, LE_COL_ASH_DIM, -1);
    }

    uint32_t sel_lo = 0u, sel_hi = 0u;
    le_sel_range(ed, blen, &sel_lo, &sel_hi);

    for (uint32_t i = 0u; i < nlines; ++i) {
        float ly = box.y + pad_y + (float)i * line_h - ed->body_scroll_y;
        if (ly + line_h < box.y || ly > box.y + box.h) continue;

        /* Selection highlight */
        if (sel_lo != sel_hi && sel_hi > lines[i].start && sel_lo <= lines[i].end) {
            uint32_t a = sel_lo > lines[i].start ? sel_lo : lines[i].start;
            uint32_t b = sel_hi < lines[i].end   ? sel_hi : lines[i].end;
            float x0 = box.x + pad_x + le_measure_slice(e->body, lines[i].start, a, font);
            float x1 = box.x + pad_x + le_measure_slice(e->body, lines[i].start, b, font);
            if (sel_hi > lines[i].end && b == lines[i].end) x1 += 5.0f;
            if (x1 > x0) {
                ed_ui_draw_rect((EdRect){ x0, ly + 1.0f, x1 - x0, line_h - 2.0f },
                                2.0f, LE_COL_SEL_BG, 0u, 0.0f);
            }
        }

        if (lines[i].end > lines[i].start) {
            le_draw_slice((EdRect){ box.x + pad_x, ly, inner_w + 4.0f, line_h },
                          e->body, lines[i].start, lines[i].end, font, LE_COL_IVORY, -1);
        }
    }

    /* Blinking antique-gold caret */
    if (ed->body_focused && fmodf(ed->caret_blink_s, 1.06f) < 0.56f) {
        float cx = box.x + pad_x +
                   le_measure_slice(e->body, lines[caret_li].start, ed->caret, font);
        float cy = box.y + pad_y + (float)caret_li * line_h - ed->body_scroll_y;
        if (cy + line_h >= box.y && cy <= box.y + box.h) {
            ed_ui_draw_rect((EdRect){ cx, cy + 1.5f, 1.5f, line_h - 3.0f },
                            0.5f, LE_COL_GOLD_BRIGHT, 0u, 0.0f);
        }
    }

    /* Thin vertical scrollbar */
    if (max_scroll > 0.5f) {
        EdRect trk = { box.x + box.w - sb_w - 2.0f, box.y + 4.0f, sb_w, box.h - 8.0f };
        ed_ui_draw_rect(trk, sb_w * 0.5f, LE_COL_SCROLL_TRK, 0u, 0.0f);
        float frac = inner_h / total_h;
        float th = fmaxf(18.0f, trk.h * frac);
        float ty = trk.y + (trk.h - th) * (ed->body_scroll_y / max_scroll);
        ed_ui_draw_rect((EdRect){ trk.x, ty, sb_w, th }, sb_w * 0.5f, LE_COL_SCROLL_THM, 0u, 0.0f);
    }

    ed_ui_pop_clip();
    return changed;
}

/* -------------------------------------------------------------------------- */
/* 11. Main Immediate-Mode UI                                                 */
/* -------------------------------------------------------------------------- */

static bool le_entry_matches(const EdLoreEditor *ed, const EdLoreEntry *e) {
    if (ed->filter > 0 && ed->filter < (int32_t)ED_LORE_FILTER_COUNT) {
        if ((int32_t)e->category != (ed->filter - 1)) return false;
    }
    if (ed->search[0] != '\0') {
        if (!le_ascii_icontains(e->id, ed->search) &&
            !le_ascii_icontains(e->title, ed->search) &&
            !le_ascii_icontains(e->subtitle, ed->search) &&
            !le_ascii_icontains(e->act, ed->search) &&
            !le_ascii_icontains(e->body, ed->search)) {
            return false;
        }
    }
    return true;
}

static bool le_input_field_undo(EdLoreEditor *ed, EdLoreEntry *e,
                                const char *id, char *buf, size_t cap,
                                const char *placeholder) {
    EdLoreUndoStep before;
    le_capture_step(&before, e, ed->caret, ed->sel_anchor);
    if (ed_ui_input_text(id, buf, cap, placeholder)) {
        if (ed->undo_entry_uid != e->uid) le_clear_undo(ed);
        bool same = (ed->last_edit_kind == 3u && ed->undo_count > 0u &&
                     (ed->time_s - ed->last_type_time_s) < 0.45f);
        if (!same) {
            le_push_step_raw(ed->undo, &ed->undo_count, &before);
            ed->redo_count = 0u;
        }
        ed->last_edit_kind   = 3u;
        ed->last_type_time_s = ed->time_s;
        return true;
    }
    return false;
}

uint32_t ed_lore_editor_draw(EdLoreEditor *ed, EdRect rect) {
    if (!ed || !ed->initialized || rect.w < 200.0f || rect.h < 140.0f) {
        return ED_LORE_ACT_NONE;
    }

    uint32_t act = ED_LORE_ACT_NONE;
    float dt = ed_ui_get_dt();
    if (dt > 0.0f && dt < 1.0f) {
        ed->time_s        += dt;
        ed->caret_blink_s += dt;
        if (ed->status_timer_s > 0.0f) {
            ed->status_timer_s = fmaxf(0.0f, ed->status_timer_s - dt);
        }
    }

    const EdInput *in = ed_ui_get_input();
    float hl = le_hairline();
    bool save_req = false;

    /* Global Cmd+S when hovered or focused inside the editor */
    if (in && (in->mods & ED_MOD_CMD) != 0u && ed_ui_key_pressed(in, ED_KEY_S) &&
        (ed->body_focused || ed_ui_rect_contains(rect, in->mx, in->my))) {
        save_req = true;
    }

    ed_ui_push_id_str("ed_lore_editor");
    ed_ui_draw_rect(rect, 0.0f, LE_COL_OBSIDIAN, LE_COL_GOLD_SUBTLE, hl);

    /* ---- Top Toolbar (34 pt) ---- */
    const float bar_h = 34.0f;
    EdRect bar = { rect.x, rect.y, rect.w, bar_h };
    ed_ui_draw_rect(bar, 0.0f, LE_COL_HEADER_BG, 0u, 0.0f);
    ed_ui_draw_line((EdVec2){ bar.x, bar.y + bar_h },
                    (EdVec2){ bar.x + bar.w, bar.y + bar_h },
                    hl, LE_COL_GOLD_SUBTLE, false);

    bool dirty = ed_lore_editor_is_dirty(ed);
    float tx = bar.x + 12.0f;
    ed_ui_draw_diamond((EdVec2){ tx + 3.0f, bar.y + bar_h * 0.5f }, 3.5f,
                       LE_COL_GOLD, 0u, 0.0f);
    tx += 12.0f;
    ed_ui_label_at((EdRect){ tx, bar.y, 110.0f, bar_h },
                   "LORE WRITER", ED_FONT_UI_SEMI, LE_COL_GOLD_BRIGHT, -1);
    tx += 96.0f;

    if (dirty) {
        ed_ui_draw_circle((EdVec2){ tx + 4.0f, bar.y + bar_h * 0.5f }, 3.5f,
                          LE_COL_WARN, 0u, 0.0f);
        tx += 12.0f;
    }

    char cnt_buf[48];
    uint32_t dcnt = ed_lore_editor_dirty_count(ed);
    if (dirty) {
        snprintf(cnt_buf, sizeof(cnt_buf), "%u entries (%u mod)", ed->count, dcnt);
    } else {
        snprintf(cnt_buf, sizeof(cnt_buf), "%u entries", ed->count);
    }
    ed_ui_label_at((EdRect){ tx, bar.y, 140.0f, bar_h },
                   cnt_buf, ED_FONT_UI_SM, LE_COL_ASH, -1);
    tx += 126.0f;

    /* Right-aligned toolbar actions */
    float rx = bar.x + bar.w - 10.0f;
    float save_w = 108.0f;
    EdRect save_r = { rx - save_w, bar.y + 6.0f, save_w, 22.0f };
    if (ed_ui_button_at(save_r, dirty ? "Save lore.json*" : "Save lore.json",
                        dirty ? ED_BTN_PRIMARY : ED_BTN_DEFAULT)) {
        save_req = true;
    }
    rx = save_r.x - 6.0f;

    float rev_w = 62.0f;
    EdRect rev_r = { rx - rev_w, bar.y + 6.0f, rev_w, 22.0f };
    if (ed_ui_button_at(rev_r, "Revert", ED_BTN_GHOST) && dirty) {
        if (ed_lore_editor_revert_all(ed)) act |= ED_LORE_ACT_REVERTED;
    }
    rx = rev_r.x - 8.0f;

    /* Global lint badge & transient status */
    uint32_t flagged_n = 0u;
    (void)ed_lore_editor_lint_all(ed, &flagged_n);
    if (flagged_n > 0u && rx - tx > 90.0f) {
        char lb[40];
        snprintf(lb, sizeof(lb), "%u LINT WARN", flagged_n);
        float pw = le_draw_pill(rx, bar.y + 8.0f, 18.0f, lb,
                                LE_COL_ERR_BG, LE_COL_ERR_LINE, LE_COL_ERR, true);
        rx -= pw + 8.0f;
    }
    if (ed->status[0] != '\0' && ed->status_timer_s > 0.0f && rx - tx > 60.0f) {
        ed_ui_label_at((EdRect){ tx, bar.y, rx - tx, bar_h }, ed->status,
                       ED_FONT_UI_SM, ed->status_is_err ? LE_COL_ERR : LE_COL_OK, 1);
    }

    /* ---- Body Split Layout ---- */
    float gap = 4.0f;
    EdRect work = { rect.x + gap, rect.y + bar_h + gap,
                    rect.w - gap * 2.0f, rect.h - bar_h - gap * 2.0f };
    float left_w = le_clampf(work.w * 0.25f, 200.0f, 270.0f);
    EdRect left_r = { work.x, work.y, left_w, work.h };
    float rem_x = work.x + left_w + gap;
    float rem_w = fmaxf(120.0f, work.w - left_w - gap);

    EdRect mid_r, prev_r;
    if (work.w >= 780.0f) {
        float mid_w = floorf(rem_w * 0.52f);
        mid_r  = (EdRect){ rem_x, work.y, mid_w, work.h };
        prev_r = (EdRect){ rem_x + mid_w + gap, work.y, rem_w - mid_w - gap, work.h };
    } else {
        float mid_h = floorf(work.h * 0.56f);
        mid_r  = (EdRect){ rem_x, work.y, rem_w, mid_h };
        prev_r = (EdRect){ rem_x, work.y + mid_h + gap, rem_w, work.h - mid_h - gap };
    }

    /* ---- Left Pane: Browser ---- */
    if (ed_ui_panel_begin("##le_left", left_r, false)) {
        (void)ed_ui_search_box("##le_search", ed->search, sizeof(ed->search), "Search lore...");
        (void)ed_ui_dropdown("##le_filter", &ed->filter, k_filter_labels,
                             (int)ED_LORE_FILTER_COUNT);

        static const float k_crud_w[3] = { 0.34f, 0.36f, 0.30f };
        ed_ui_row_begin(3, k_crud_w);
        if (ed_ui_button("+New", ED_BTN_DEFAULT)) {
            EdLoreCategory cat = (ed->filter > 0 && ed->filter < (int32_t)ED_LORE_FILTER_COUNT)
                ? (EdLoreCategory)(ed->filter - 1)
                : ED_LORE_CAT_MONOLITH;
            if (ed_lore_editor_new_entry(ed, cat) >= 0) act |= ED_LORE_ACT_CREATED;
        }
        if (ed_ui_button("Dup", ED_BTN_DEFAULT)) {
            if (ed_lore_editor_duplicate(ed, ed->selected) >= 0) act |= ED_LORE_ACT_DUPLICATED;
        }
        if (ed_ui_button("Delete", ED_BTN_DANGER)) {
            if (ed_lore_editor_delete(ed, ed->selected)) act |= ED_LORE_ACT_DELETED;
        }
        ed_ui_row_end();

        ed_ui_spacing(4.0f);
        EdRect list_r = ed_ui_avail_rect();
        if (list_r.w > 20.0f && list_r.h > 20.0f) {
            int32_t vis[ED_LORE_MAX_ENTRIES];
            uint32_t vis_n = 0u;
            for (uint32_t i = 0u; i < ed->count; ++i) {
                if (le_entry_matches(ed, &ed->entries[i])) vis[vis_n++] = (int32_t)i;
            }

            const float row_h = 34.0f;
            float total_h = (float)vis_n * row_h;
            float max_sc  = fmaxf(0.0f, total_h - list_r.h);
            bool lhov = in && ed_ui_rect_contains(list_r, in->mx, in->my) &&
                        !ed_ui_is_point_in_popup(in->mx, in->my);
            if (lhov && fabsf(in->scroll_y) > 0.001f) {
                float step = in->precise_scroll ? 1.0f : 28.0f;
                ed->list_scroll_y = le_clampf(ed->list_scroll_y - in->scroll_y * step, 0.0f, max_sc);
            }
            ed->list_scroll_y = le_clampf(ed->list_scroll_y, 0.0f, max_sc);

            ed_ui_draw_rect(list_r, ED_UI_RAD_CTRL, LE_COL_VOID, LE_COL_GOLD_SUBTLE, hl);
            ed_ui_push_clip(list_r);

            if (vis_n == 0u) {
                ed_ui_label_at(list_r, "No matching entries", ED_FONT_UI_SM, LE_COL_ASH, 0);
            } else {
                float rw = list_r.w - (max_sc > 0.5f ? 8.0f : 2.0f);
                for (uint32_t vi = 0u; vi < vis_n; ++vi) {
                    int32_t idx = vis[vi];
                    const EdLoreEntry *it = &ed->entries[idx];
                    float ry = list_r.y + (float)vi * row_h - ed->list_scroll_y;
                    if (ry + row_h < list_r.y || ry > list_r.y + list_r.h) continue;

                    EdRect rr = { list_r.x + 1.0f, ry, rw, row_h - 1.0f };
                    bool is_sel = (idx == ed->selected);
                    bool rhov   = lhov && ed_ui_rect_contains(rr, in->mx, in->my);
                    if (rhov && (in->pressed & ED_MB_LEFT) != 0u) {
                        if (ed_lore_editor_select(ed, idx)) act |= ED_LORE_ACT_SEL_CHANGED;
                        is_sel = true;
                    }

                    if (is_sel) {
                        ed_ui_draw_rect(rr, 3.0f, LE_COL_CARD_SEL, LE_COL_GOLD_LINE, hl);
                        ed_ui_draw_rect((EdRect){ rr.x, rr.y + 3.0f, 2.5f, rr.h - 6.0f },
                                        1.0f, LE_COL_GOLD_BRIGHT, 0u, 0.0f);
                    } else if (rhov) {
                        ed_ui_draw_rect(rr, 3.0f, LE_COL_CARD_HOV, 0u, 0.0f);
                    }

                    bool idirty = ed_lore_editor_is_entry_dirty(ed, idx);
                    bool ilint  = ed_lore_editor_lint_entry(it) != 0u;
                    bool idup   = ed_lore_editor_has_duplicate_id(ed, idx) || it->id[0] == '\0';

                    float lx = rr.x + 8.0f;
                    uint32_t acc = k_cat_accent[(uint32_t)it->category < ED_LORE_CAT_COUNT ? it->category : 0u];
                    char tag[48];
                    snprintf(tag, sizeof(tag), "%s #%s", le_entry_badge(it),
                             it->id[0] ? it->id : "?");
                    ed_ui_label_at((EdRect){ lx, rr.y + 2.0f, rr.w - 30.0f, 13.0f },
                                   tag, ED_FONT_MONO, idup ? LE_COL_ERR : acc, -1);

                    const char *disp = it->title[0] ? it->title : (it->body[0] ? it->body : "(empty)");
                    ed_ui_label_at((EdRect){ lx, rr.y + 15.0f, rr.w - 22.0f, 15.0f },
                                   disp, ED_FONT_UI_SM, is_sel ? LE_COL_IVORY : LE_COL_STONE, -1);

                    float dx = rr.x + rr.w - 9.0f;
                    if (idirty) {
                        ed_ui_draw_circle((EdVec2){ dx, rr.y + 10.0f }, 3.0f, LE_COL_WARN, 0u, 0.0f);
                        dx -= 9.0f;
                    }
                    if (ilint || idup) {
                        ed_ui_draw_diamond((EdVec2){ dx, rr.y + 10.0f }, 3.0f, LE_COL_ERR, 0u, 0.0f);
                    }
                }
            }

            if (max_sc > 0.5f) {
                EdRect trk = { list_r.x + list_r.w - 6.0f, list_r.y + 3.0f, 4.0f, list_r.h - 6.0f };
                ed_ui_draw_rect(trk, 2.0f, LE_COL_SCROLL_TRK, 0u, 0.0f);
                float th = fmaxf(18.0f, trk.h * (list_r.h / total_h));
                float ty = trk.y + (trk.h - th) * (ed->list_scroll_y / max_sc);
                ed_ui_draw_rect((EdRect){ trk.x, ty, 4.0f, th }, 2.0f, LE_COL_SCROLL_THM, 0u, 0.0f);
            }
            ed_ui_pop_clip();
        }
        ed_ui_panel_end();
    }

    /* ---- Middle Pane: Fields & Multi-Line Body Editor ---- */
    EdLoreEntry *sel = le_sel(ed);
    if (ed_ui_panel_begin("##le_mid", mid_r, false)) {
        if (!sel) {
            EdRect ar = ed_ui_avail_rect();
            ed_ui_label_at(ar, "No entry selected. Click +New to begin.",
                           ED_FONT_UI, LE_COL_ASH, 0);
        } else {
            ed_ui_push_id_u64((uint64_t)sel->uid);

            /* Row 1: ID | Category | Act/Chapter */
            static const float k_r1[3] = { 0.24f, 0.44f, 0.32f };
            ed_ui_row_begin(3, k_r1);
            ed_ui_label("ID", ED_FONT_UI_SM, LE_COL_ASH);
            ed_ui_label("Category", ED_FONT_UI_SM, LE_COL_ASH);
            ed_ui_label(sel->category == ED_LORE_CAT_CHAPTER ? "Numeral" : "Act / Chapter",
                        ED_FONT_UI_SM, LE_COL_ASH);
            ed_ui_row_end();

            ed_ui_row_begin(3, k_r1);
            if (le_input_field_undo(ed, sel, "##le_id", sel->id, sizeof(sel->id), "id")) {
                act |= ED_LORE_ACT_EDITED;
            }
            int cat_i = (int)sel->category;
            if (ed_ui_dropdown("##le_cat", &cat_i, k_cat_names, (int)ED_LORE_CAT_COUNT)) {
                ed_lore_editor_push_undo(ed);
                sel->category = (EdLoreCategory)cat_i;
                act |= ED_LORE_ACT_EDITED;
            }
            if (le_input_field_undo(ed, sel, "##le_act", sel->act, sizeof(sel->act),
                                    sel->category == ED_LORE_CAT_CHAPTER ? "I" : "opt.")) {
                act |= ED_LORE_ACT_EDITED;
            }
            ed_ui_row_end();

            if (sel->id[0] == '\0') {
                ed_ui_label("Warning: ID cannot be empty (blocks save).", ED_FONT_UI_SM, LE_COL_ERR);
            } else if (ed_lore_editor_has_duplicate_id(ed, ed->selected)) {
                ed_ui_label("Warning: duplicate ID in this category (blocks save).",
                            ED_FONT_UI_SM, LE_COL_ERR);
            }

            /* Row 2: Title */
            if (sel->category != ED_LORE_CAT_PROMPT) {
                ed_ui_label("Title", ED_FONT_UI_SM, LE_COL_ASH);
                if (le_input_field_undo(ed, sel, "##le_title", sel->title, sizeof(sel->title),
                                        "TITLE")) {
                    act |= ED_LORE_ACT_EDITED;
                }
            }

            /* Row 3: Subtitle / Tag / Speaker */
            if (sel->category != ED_LORE_CAT_PROMPT) {
                const char *sub_lbl = "Subtitle / Speaker";
                if (sel->category == ED_LORE_CAT_SHRINE || sel->category == ED_LORE_CAT_DAWN) {
                    sub_lbl = "Tag / Attunement";
                } else if (sel->category == ED_LORE_CAT_CHAPTER || sel->category == ED_LORE_CAT_BOSS) {
                    sub_lbl = "Subtitle";
                }
                ed_ui_label(sub_lbl, ED_FONT_UI_SM, LE_COL_ASH);
                if (le_input_field_undo(ed, sel, "##le_sub", sel->subtitle, sizeof(sel->subtitle),
                                        "Optional subtitle, tag, or speaker")) {
                    act |= ED_LORE_ACT_EDITED;
                }
            }

            /* Body header row: label + Undo/Redo/Reset + live stats badge */
            ed_ui_spacing(4.0f);
            EdRect bh = ed_ui_next_rect(22.0f);
            const char *body_lbl = (sel->category == ED_LORE_CAT_PROMPT) ? "Prompt Text" : "Body / Inscription";
            ed_ui_label_at((EdRect){ bh.x, bh.y, 120.0f, bh.h }, body_lbl, ED_FONT_UI_SM, LE_COL_GOLD, -1);

            float brx = bh.x + bh.w;
            if (ed_lore_editor_is_entry_dirty(ed, ed->selected) &&
                le_find_saved(ed, sel->uid) != NULL) {
                EdRect rr = { brx - 48.0f, bh.y + 1.0f, 48.0f, 20.0f };
                if (ed_ui_button_at(rr, "Reset", ED_BTN_GHOST)) {
                    if (ed_lore_editor_revert_entry(ed, ed->selected)) act |= ED_LORE_ACT_REVERTED;
                }
                brx = rr.x - 4.0f;
            }
            EdRect redo_r = { brx - 44.0f, bh.y + 1.0f, 44.0f, 20.0f };
            if (ed_ui_button_at(redo_r, "Redo", ED_BTN_GHOST)) {
                if (ed_lore_editor_redo(ed)) act |= ED_LORE_ACT_EDITED;
            }
            brx = redo_r.x - 4.0f;
            EdRect undo_r = { brx - 44.0f, bh.y + 1.0f, 44.0f, 20.0f };
            if (ed_ui_button_at(undo_r, "Undo", ED_BTN_GHOST)) {
                if (ed_lore_editor_undo(ed)) act |= ED_LORE_ACT_EDITED;
            }
            brx = undo_r.x - 6.0f;

            char ucnt[24];
            snprintf(ucnt, sizeof(ucnt), "%u/%u", ed->undo_count, ED_LORE_UNDO_CAP);
            if (brx - (bh.x + 115.0f) > 36.0f) {
                ed_ui_label_at((EdRect){ brx - 44.0f, bh.y, 44.0f, bh.h },
                               ucnt, ED_FONT_MONO, LE_COL_ASH_DIM, 1);
            }

            /* Multi-line body box (leave 26 pt footer for stats + Art-Direction Lint Pill) */
            EdRect av = ed_ui_avail_rect();
            float foot_h = 24.0f;
            EdRect body_r = { av.x, av.y, av.w, fmaxf(48.0f, av.h - foot_h - 4.0f) };
            if (le_draw_body_editor(ed, sel, body_r, &save_req)) {
                act |= ED_LORE_ACT_EDITED;
            }

            /* Footer: Live char/word/read-time badge + Art-Direction Lint Pill */
            float fy = body_r.y + body_r.h + 5.0f;
            if (fy + 18.0f <= av.y + av.h + 2.0f) {
                EdLoreStats st = ed_lore_editor_compute_stats(sel->body);
                char sbuf[64];
                snprintf(sbuf, sizeof(sbuf), "%u ch | %u w | %.1fs",
                         st.chars, st.words, (double)st.read_time_s);
                float sw = le_draw_pill(av.x, fy, 18.0f, sbuf,
                                        LE_COL_CARD, LE_COL_GOLD_SUBTLE, LE_COL_STONE, false);

                uint32_t lmask = ed_lore_editor_lint_entry(sel);
                char lbuf[128];
                (void)ed_lore_editor_format_lint(lmask, lbuf, sizeof(lbuf));
                float max_lw = av.w - sw - 8.0f;
                if (max_lw > 60.0f) {
                    float pw = le_draw_pill(av.x + av.w, fy, 18.0f, lbuf,
                                            lmask ? LE_COL_ERR_BG : LE_COL_OK_BG,
                                            lmask ? LE_COL_ERR_LINE : LE_COL_OK_LINE,
                                            lmask ? LE_COL_ERR : LE_COL_OK,
                                            true);
                    EdRect pr = { av.x + av.w - pw, fy, pw, 18.0f };
                    if (lmask && in && ed_ui_rect_contains(pr, in->mx, in->my)) {
                        ed_ui_tooltip("SUNSTRING art direction avoids blue crystal, cyan, "
                                      "skitterer, and manta. Prefer obsidian, antique gold, "
                                      "amber, alabaster, Ash-Wolf, Blight-Beetle, or Wyvern.");
                    }
                }
            }

            ed_ui_pop_id();
        }
        ed_ui_panel_end();
    }

    /* ---- Right / Bottom Pane: Live SUNSTRING Georgia-Serif Preview ---- */
    if (ed_ui_panel_begin("##le_prev", prev_r, false)) {
        int pm = ed_ui_tabs("##le_prev_tabs", k_prev_labels,
                            (int)ED_LORE_PREV_COUNT, (int)ed->preview_mode);
        if (pm >= 0 && pm < (int)ED_LORE_PREV_COUNT) {
            ed->preview_mode = (EdLorePreviewMode)pm;
        }
        ed_ui_spacing(4.0f);
        EdRect pr = ed_ui_avail_rect();
        ed_lore_editor_draw_preview(ed, sel, ed->preview_mode, pr);
        ed_ui_panel_end();
    }

    if (save_req) {
        if (ed_lore_editor_save(ed, NULL)) {
            act |= ED_LORE_ACT_SAVED;
            ed_ui_toast(ED_TOAST_OK, "%s", ed->status);
        } else {
            act |= ED_LORE_ACT_SAVE_FAILED;
            ed_ui_toast(ED_TOAST_ERR, "%s", ed->status);
        }
    }

    ed_ui_pop_id();
    return act;
}

uint32_t ed_lore_editor_draw_modal(EdLoreEditor *ed, bool *open) {
    if (!ed || !ed->initialized) return ED_LORE_ACT_NONE;
    bool *flag = open ? open : &ed->modal_open;
    if (!*flag) return ED_LORE_ACT_NONE;

    EdVec2 sz = ed_ui_get_size_pt();
    float mw = le_clampf(sz.x - 64.0f, 520.0f, 1180.0f);
    float mh = le_clampf(sz.y - 64.0f, 380.0f, 740.0f);

    uint32_t act = ED_LORE_ACT_NONE;
    bool was_open = *flag;
    if (ed_ui_modal_begin("##le_modal", "SUNSTRING - Story, Lore & Stele Writer", mw, mh, flag)) {
        EdRect inner = ed_ui_avail_rect();
        act = ed_lore_editor_draw(ed, inner);
        ed_ui_modal_end();
    }
    if (was_open && !*flag) {
        ed->body_focused  = false;
        ed->body_dragging = false;
        act |= ED_LORE_ACT_CLOSED;
    }
    return act;
}
