#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>

#include "ed_assets.h"

#include <ctype.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>

/* -------------------------------------------------------------------------- */
/* 1. Constants & Small Helpers                                               */
/* -------------------------------------------------------------------------- */

#define BCR_MAGIC_U32       0x31524342u /* "BCR1" */
#define BCR_VERSION_U32     1u
#define BCR_HEADER_BYTES    64u
#define BCR_ARCH_META_BYTES 192u
#define BCR_ARCH_COUNT_U32  8u
#define PROBE_MAX_JSON_B    (32u * 1024u * 1024u)

static void ea_copy_str(char *dst, size_t cap, const char *src) {
    if (!dst || cap == 0u) return;
    if (!src) { dst[0] = '\0'; return; }
    size_t n = strlen(src);
    if (n >= cap) n = cap - 1u;
    memcpy(dst, src, n);
    dst[n] = '\0';
}

static void ea_set_status(EdAssetBrowser *ab, bool is_err, const char *fmt, ...)
    __attribute__((format(printf, 3, 4)));

static void ea_set_status(EdAssetBrowser *ab, bool is_err, const char *fmt, ...) {
    if (!ab) return;
    ab->status_is_err = is_err;
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(ab->status, sizeof(ab->status), fmt, ap);
    va_end(ap);
}

static bool ea_strcasestr(const char *hay, const char *needle) {
    if (!needle || !needle[0]) return true;
    if (!hay || !hay[0]) return false;
    size_t nlen = strlen(needle);
    for (const char *p = hay; *p; ++p) {
        size_t i = 0u;
        while (i < nlen && p[i] &&
               tolower((unsigned char)p[i]) == tolower((unsigned char)needle[i])) {
            ++i;
        }
        if (i == nlen) return true;
    }
    return false;
}

static bool ea_ends_with_ci(const char *s, const char *suffix) {
    if (!s || !suffix) return false;
    size_t sl = strlen(s);
    size_t fl = strlen(suffix);
    if (fl > sl) return false;
    return strcasecmp(s + (sl - fl), suffix) == 0;
}

const char *ed_assets_cat_label(EdAssetCat cat) {
    switch (cat) {
        case ED_ASSET_CAT_ALL:       return "All";
        case ED_ASSET_CAT_CREATURES: return "Creatures";
        case ED_ASSET_CAT_PROPS:     return "Props";
        case ED_ASSET_CAT_PREFABS:   return "Prefabs";
        case ED_ASSET_CAT_LEVELS:    return "Levels";
        case ED_ASSET_CAT_REPLAYS:   return "Replays";
        case ED_ASSET_CAT_TRAILER:   return "Trailer";
        case ED_ASSET_CAT_MATERIALS: return "Mats";
        case ED_ASSET_CAT_SHADERS:   return "Shaders";
        case ED_ASSET_CAT_COUNT:     break;
    }
    return "Other";
}

const char *ed_assets_type_badge(EdAssetType type) {
    switch (type) {
        case ED_ASSET_TYPE_CJSON:    return "CJSON";
        case ED_ASSET_TYPE_PJSON:    return "PJSON";
        case ED_ASSET_TYPE_BCR:      return "BCR";
        case ED_ASSET_TYPE_GLB:      return "GLB";
        case ED_ASSET_TYPE_BLEND:    return "BLEND";
        case ED_ASSET_TYPE_PREFAB:   return "PFAB";
        case ED_ASSET_TYPE_LEVEL:    return "LVL";
        case ED_ASSET_TYPE_REPLAY:   return "RPLY";
        case ED_ASSET_TYPE_TRAILER:  return "TRLR";
        case ED_ASSET_TYPE_MATERIAL: return "MAT";
        case ED_ASSET_TYPE_SHADER:   return "MSL";
        case ED_ASSET_TYPE_JSON:     return "JSON";
        case ED_ASSET_TYPE_OTHER:
        case ED_ASSET_TYPE_COUNT:    break;
    }
    return "FILE";
}

static uint32_t ea_type_color(EdAssetType type) {
    switch (type) {
        case ED_ASSET_TYPE_CJSON:    return ED_COL_GOLD;
        case ED_ASSET_TYPE_BCR:      return ED_COL_WARN;
        case ED_ASSET_TYPE_PJSON:    return ED_COL_OK;
        case ED_ASSET_TYPE_GLB:      return ED_COL_ACCENT;
        case ED_ASSET_TYPE_BLEND:    return 0xFFFB923Cu;
        case ED_ASSET_TYPE_PREFAB:   return ED_COL_BONE_SPRING;
        case ED_ASSET_TYPE_LEVEL:    return ED_COL_BONE_PIN;
        case ED_ASSET_TYPE_REPLAY:   return ED_COL_BONE_L;
        case ED_ASSET_TYPE_TRAILER:  return ED_COL_BONE_R;
        case ED_ASSET_TYPE_MATERIAL: return 0xFFE879F9u;
        case ED_ASSET_TYPE_SHADER:   return 0xFF38BDF8u;
        case ED_ASSET_TYPE_JSON:     return ED_COL_TEXT_SECONDARY;
        case ED_ASSET_TYPE_OTHER:
        case ED_ASSET_TYPE_COUNT:    break;
    }
    return ED_COL_TEXT_MUTED;
}

void ed_assets_format_size(uint64_t bytes, char *out, size_t cap) {
    if (!out || cap == 0u) return;
    if (bytes < 1024u) {
        snprintf(out, cap, "%llu B", (unsigned long long)bytes);
    } else if (bytes < 1024u * 1024u) {
        snprintf(out, cap, "%.1f KB", (double)bytes / 1024.0);
    } else if (bytes < 1024ull * 1024ull * 1024ull) {
        snprintf(out, cap, "%.2f MB", (double)bytes / (1024.0 * 1024.0));
    } else {
        snprintf(out, cap, "%.2f GB", (double)bytes / (1024.0 * 1024.0 * 1024.0));
    }
}

static void ea_format_count(uint32_t n, const char *suffix, char *out, size_t cap) {
    if (n >= 1000000u) {
        snprintf(out, cap, "%.1fM%s", (double)n / 1000000.0, suffix);
    } else if (n >= 1000u) {
        snprintf(out, cap, "%.1fk%s", (double)n / 1000.0, suffix);
    } else {
        snprintf(out, cap, "%u%s", n, suffix);
    }
}

static EdAssetType ea_classify_type(EdAssetCat cat, const char *name, const char *ext) {
    if (strcmp(ext, "cjson") == 0) return ED_ASSET_TYPE_CJSON;
    if (strcmp(ext, "pjson") == 0) return ED_ASSET_TYPE_PJSON;
    if (strcmp(ext, "bcr")   == 0) return ED_ASSET_TYPE_BCR;
    if (strcmp(ext, "glb")   == 0 || strcmp(ext, "gltf") == 0) return ED_ASSET_TYPE_GLB;
    if (strcmp(ext, "blend") == 0) return ED_ASSET_TYPE_BLEND;
    if (strcmp(ext, "metal") == 0 || strcmp(ext, "metallib") == 0 ||
        (cat == ED_ASSET_CAT_SHADERS && strcmp(ext, "h") == 0)) {
        return ED_ASSET_TYPE_SHADER;
    }
    if (ea_ends_with_ci(name, ".prefab.json") || cat == ED_ASSET_CAT_PREFABS) {
        return ED_ASSET_TYPE_PREFAB;
    }
    if (cat == ED_ASSET_CAT_LEVELS && (strcmp(ext, "json") == 0 || strcmp(ext, "lvl") == 0)) {
        return ED_ASSET_TYPE_LEVEL;
    }
    if (cat == ED_ASSET_CAT_REPLAYS)   return ED_ASSET_TYPE_REPLAY;
    if (cat == ED_ASSET_CAT_TRAILER)   return ED_ASSET_TYPE_TRAILER;
    if (cat == ED_ASSET_CAT_MATERIALS) return ED_ASSET_TYPE_MATERIAL;
    if (strcmp(ext, "json") == 0)      return ED_ASSET_TYPE_JSON;
    return ED_ASSET_TYPE_OTHER;
}

/* -------------------------------------------------------------------------- */
/* 2. Fast Lightweight Mesh Metadata Probes (.bcr / .pjson / .cjson)          */
/* -------------------------------------------------------------------------- */

static uint32_t ea_read_u32_le(const uint8_t *p) {
    return (uint32_t)p[0] |
           ((uint32_t)p[1] << 8u) |
           ((uint32_t)p[2] << 16u) |
           ((uint32_t)p[3] << 24u);
}

static bool ea_probe_bcr(const char *path,
                         uint32_t *out_v, uint32_t *out_t,
                         uint32_t *out_b, uint32_t *out_sub) {
    FILE *fp = fopen(path, "rb");
    if (!fp) return false;
    uint8_t buf[BCR_HEADER_BYTES + BCR_ARCH_COUNT_U32 * BCR_ARCH_META_BYTES];
    size_t got = fread(buf, 1u, sizeof(buf), fp);
    fclose(fp);
    if (got < BCR_HEADER_BYTES) return false;

    uint32_t magic = ea_read_u32_le(buf + 0u);
    uint32_t ver   = ea_read_u32_le(buf + 4u);
    uint32_t acnt  = ea_read_u32_le(buf + 8u);
    uint32_t tot_v = ea_read_u32_le(buf + 12u);
    uint32_t tot_i = ea_read_u32_le(buf + 16u);
    if (magic != BCR_MAGIC_U32 || ver != BCR_VERSION_U32) return false;

    uint32_t bones = 0u;
    uint32_t present_n = 0u;
    uint32_t n_check = acnt < BCR_ARCH_COUNT_U32 ? acnt : BCR_ARCH_COUNT_U32;
    for (uint32_t a = 0u; a < n_check; ++a) {
        size_t off = BCR_HEADER_BYTES + (size_t)a * BCR_ARCH_META_BYTES;
        if (off + 8u > got) break;
        if (ea_read_u32_le(buf + off) != 0u) {
            present_n++;
            bones += ea_read_u32_le(buf + off + 4u);
        }
    }
    *out_v = tot_v;
    *out_t = tot_i / 3u;
    *out_b = bones;
    *out_sub = present_n;
    return true;
}

static size_t ea_skip_ws(const char *s, size_t n, size_t i) {
    while (i < n && (s[i] == ' ' || s[i] == '\t' || s[i] == '\r' || s[i] == '\n')) ++i;
    return i;
}

/* Counts top-level elements of a JSON array starting at s[i] == '['. */
static bool ea_count_json_array(const char *s, size_t n, size_t *io_i, uint32_t *out_cnt) {
    size_t i = *io_i;
    if (i >= n || s[i] != '[') return false;
    i = ea_skip_ws(s, n, i + 1u);
    if (i < n && s[i] == ']') {
        *io_i = i + 1u;
        *out_cnt = 0u;
        return true;
    }
    uint32_t count = 1u;
    int depth = 1;
    bool in_str = false;
    while (i < n && depth > 0) {
        char c = s[i++];
        if (in_str) {
            if (c == '\\' && i < n) { ++i; }
            else if (c == '"') { in_str = false; }
            continue;
        }
        if (c == '"') { in_str = true; }
        else if (c == '[' || c == '{') { ++depth; }
        else if (c == ']' || c == '}') { --depth; }
        else if (c == ',' && depth == 1) { ++count; }
    }
    if (depth != 0) return false;
    *io_i = i;
    *out_cnt = count;
    return true;
}

static bool ea_probe_mesh_json(const char *path, bool is_cjson,
                               uint32_t *out_v, uint32_t *out_t,
                               uint32_t *out_b, int8_t *out_arch) {
    FILE *fp = fopen(path, "rb");
    if (!fp) return false;
    if (fseek(fp, 0, SEEK_END) != 0) { fclose(fp); return false; }
    long sz = ftell(fp);
    if (sz <= 2 || (unsigned long)sz > PROBE_MAX_JSON_B) { fclose(fp); return false; }
    rewind(fp);

    size_t n = (size_t)sz;
    char *buf = (char *)malloc(n + 1u);
    if (!buf) { fclose(fp); return false; }
    size_t got = fread(buf, 1u, n, fp);
    fclose(fp);
    buf[got] = '\0';

    bool have_pos = false, have_idx = false;
    bool have_bones = !is_cjson, have_arch = !is_cjson;
    uint32_t pos_elems = 0u, idx_elems = 0u, bones = 0u;
    int8_t arch = -1;

    size_t i = 0u;
    while (i < got && !(have_pos && have_idx && have_bones && have_arch)) {
        if (buf[i] != '"') { ++i; continue; }
        size_t ks = i + 1u;
        size_t ke = ks;
        while (ke < got && buf[ke] != '"') {
            if (buf[ke] == '\\' && ke + 1u < got) ke += 2u;
            else ++ke;
        }
        if (ke >= got) break;
        size_t klen = ke - ks;
        size_t j = ea_skip_ws(buf, got, ke + 1u);
        if (j >= got || buf[j] != ':') { i = ke + 1u; continue; }
        j = ea_skip_ws(buf, got, j + 1u);

        if (!have_bones && klen == 10u && memcmp(buf + ks, "bone_count", 10u) == 0) {
            char *endp = NULL;
            long v = strtol(buf + j, &endp, 10);
            if (endp > buf + j && v >= 0 && v <= 4096) {
                bones = (uint32_t)v;
                have_bones = true;
            }
            i = endp ? (size_t)(endp - buf) : j;
        } else if (!have_arch && klen == 4u && memcmp(buf + ks, "arch", 4u) == 0) {
            char *endp = NULL;
            long v = strtol(buf + j, &endp, 10);
            if (endp > buf + j && v >= 0 && v < 8) {
                arch = (int8_t)v;
                have_arch = true;
            }
            i = endp ? (size_t)(endp - buf) : j;
        } else if (!have_pos && klen == 9u && memcmp(buf + ks, "positions", 9u) == 0 &&
                   j < got && buf[j] == '[') {
            if (ea_count_json_array(buf, got, &j, &pos_elems)) have_pos = true;
            i = j;
        } else if (!have_idx && klen == 7u && memcmp(buf + ks, "indices", 7u) == 0 &&
                   j < got && buf[j] == '[') {
            if (ea_count_json_array(buf, got, &j, &idx_elems)) have_idx = true;
            i = j;
        } else {
            i = j;
        }
    }

    free(buf);
    if (!have_pos && !have_idx) return false;
    *out_v = pos_elems / 3u;
    *out_t = idx_elems / 3u;
    *out_b = bones;
    *out_arch = arch;
    return true;
}

bool ed_assets_probe_mesh_stats(const char *abs_path, EdAssetType type,
                                uint32_t *out_verts, uint32_t *out_tris,
                                uint32_t *out_bones, uint32_t *out_sub,
                                int8_t *out_arch) {
    uint32_t v = 0u, t = 0u, b = 0u, s = 0u;
    int8_t a = -1;
    bool ok = false;
    if (abs_path && abs_path[0]) {
        if (type == ED_ASSET_TYPE_BCR) {
            ok = ea_probe_bcr(abs_path, &v, &t, &b, &s);
        } else if (type == ED_ASSET_TYPE_CJSON) {
            ok = ea_probe_mesh_json(abs_path, true, &v, &t, &b, &a);
        } else if (type == ED_ASSET_TYPE_PJSON) {
            ok = ea_probe_mesh_json(abs_path, false, &v, &t, &b, &a);
        }
    }
    if (out_verts) *out_verts = v;
    if (out_tris)  *out_tris  = t;
    if (out_bones) *out_bones = b;
    if (out_sub)   *out_sub   = s;
    if (out_arch)  *out_arch  = a;
    return ok;
}

/* -------------------------------------------------------------------------- */
/* 3. Lifecycle, Scanning & Metadata Cache                                    */
/* -------------------------------------------------------------------------- */

void ed_assets_init(EdAssetBrowser *ab, const char *bow_root_dir) {
    if (!ab) return;
    memset(ab, 0, sizeof(*ab));
    ab->selected = -1;
    ab->cat_filter = ED_ASSET_CAT_ALL;
    ab->sort_by = ED_ASSET_SORT_NAME;
    ab->sort_desc = false;
    ab->filter_dirty = true;
    ab->import_opts.mode = ED_ASSET_IMPORT_PROP;
    ab->import_opts.arch = 0u;
    ab->import_opts.auto_ground = true;
    ab->import_opts.scale = 1.0f;
    ab->import_opts.rotate_y_deg = 0.0f;
    ea_copy_str(ab->python_bin, sizeof(ab->python_bin), "python3");

    if (bow_root_dir && bow_root_dir[0]) {
        @autoreleasepool {
            NSString *p = [[NSString stringWithUTF8String:bow_root_dir] stringByExpandingTildeInPath];
            p = [p stringByStandardizingPath];
            ea_copy_str(ab->root_dir, sizeof(ab->root_dir), p.UTF8String);
        }
    } else {
        @autoreleasepool {
            NSString *cwd = [[NSFileManager defaultManager] currentDirectoryPath];
            ea_copy_str(ab->root_dir, sizeof(ab->root_dir), cwd.UTF8String);
        }
    }
}

static const EdAssetEntry *ea_find_prev(const EdAssetEntry *prev, uint32_t prev_n,
                                        const char *rel_path) {
    for (uint32_t i = 0u; i < prev_n; ++i) {
        if (strcmp(prev[i].rel_path, rel_path) == 0) return &prev[i];
    }
    return NULL;
}

static void ea_add_file(EdAssetBrowser *ab,
                        const EdAssetEntry *prev, uint32_t prev_n,
                        EdAssetCat cat,
                        NSString *absNS, NSString *relNS) {
    if (ab->count >= ED_ASSETS_MAX_ITEMS) return;
    const char *abs_c = absNS.fileSystemRepresentation;
    const char *rel_c = relNS.UTF8String;
    if (!abs_c || !rel_c) return;

    struct stat st;
    if (stat(abs_c, &st) != 0 || !S_ISREG(st.st_mode)) return;

    NSString *nameNS = absNS.lastPathComponent;
    const char *name_c = nameNS.UTF8String;
    if (!name_c || name_c[0] == '.') return;

    NSString *extNS = nameNS.pathExtension.lowercaseString;
    const char *ext_c = extNS ? extNS.UTF8String : "";

    EdAssetEntry *e = &ab->items[ab->count];
    memset(e, 0, sizeof(*e));
    e->cat = cat;
    e->type = ea_classify_type(cat, name_c, ext_c);
    e->arch = -1;
    e->size_bytes = (uint64_t)st.st_size;
    e->mtime_sec = (int64_t)st.st_mtime;
    ea_copy_str(e->name, sizeof(e->name), name_c);
    ea_copy_str(e->ext, sizeof(e->ext), ext_c);
    ea_copy_str(e->rel_path, sizeof(e->rel_path), rel_c);
    ea_copy_str(e->abs_path, sizeof(e->abs_path), abs_c);

    if (e->type == ED_ASSET_TYPE_CJSON ||
        e->type == ED_ASSET_TYPE_PJSON ||
        e->type == ED_ASSET_TYPE_BCR) {
        const EdAssetEntry *old = prev ? ea_find_prev(prev, prev_n, e->rel_path) : NULL;
        if (old && old->size_bytes == e->size_bytes && old->mtime_sec == e->mtime_sec &&
            old->type == e->type) {
            e->has_mesh_stats = old->has_mesh_stats;
            e->vert_count = old->vert_count;
            e->tri_count = old->tri_count;
            e->bone_count = old->bone_count;
            e->sub_count = old->sub_count;
            e->arch = old->arch;
            ab->cache_hits++;
        } else {
            e->has_mesh_stats = ed_assets_probe_mesh_stats(
                e->abs_path, e->type,
                &e->vert_count, &e->tri_count, &e->bone_count, &e->sub_count, &e->arch);
            ab->cache_misses++;
        }
    }

    ab->count++;
    ab->cat_counts[ED_ASSET_CAT_ALL]++;
    if ((uint32_t)cat < ED_ASSET_CAT_COUNT) {
        ab->cat_counts[cat]++;
    }
}

uint32_t ed_assets_scan(EdAssetBrowser *ab) {
    if (!ab) return 0u;

    char prev_sel_rel[ED_ASSETS_REL_CAP] = {0};
    if (ab->selected >= 0 && (uint32_t)ab->selected < ab->count) {
        ea_copy_str(prev_sel_rel, sizeof(prev_sel_rel), ab->items[ab->selected].rel_path);
    }

    uint32_t prev_n = ab->count;
    EdAssetEntry *prev = NULL;
    if (prev_n > 0u) {
        prev = (EdAssetEntry *)malloc((size_t)prev_n * sizeof(EdAssetEntry));
        if (prev) memcpy(prev, ab->items, (size_t)prev_n * sizeof(EdAssetEntry));
        else prev_n = 0u;
    }

    ab->count = 0u;
    ab->cache_hits = 0u;
    ab->cache_misses = 0u;
    memset(ab->cat_counts, 0, sizeof(ab->cat_counts));

    typedef struct { const char *rel; EdAssetCat cat; } ScanDir;
    static const ScanDir kDirs[] = {
        { "assets/creatures",       ED_ASSET_CAT_CREATURES },
        { "assets/creatures_extra", ED_ASSET_CAT_CREATURES },
        { "assets/props",           ED_ASSET_CAT_PROPS     },
        { "assets/props_ruins",     ED_ASSET_CAT_PROPS     },
        { "assets/prefabs",         ED_ASSET_CAT_PREFABS   },
        { "assets/levels",          ED_ASSET_CAT_LEVELS    },
        { "assets/replays",         ED_ASSET_CAT_REPLAYS   },
        { "assets/trailer",         ED_ASSET_CAT_TRAILER   },
        { "assets/materials",       ED_ASSET_CAT_MATERIALS },
        { "shaders",                ED_ASSET_CAT_SHADERS   },
    };

    @autoreleasepool {
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *root = [NSString stringWithUTF8String:ab->root_dir];
        if (!root || root.length == 0u) root = [fm currentDirectoryPath];

        /* Top-level packed .bcr files under assets/ (e.g. assets/creatures.bcr). */
        NSString *assetsDir = [root stringByAppendingPathComponent:@"assets"];
        NSArray<NSString *> *top = [fm contentsOfDirectoryAtPath:assetsDir error:nil];
        for (NSString *fn in top) {
            if ([fn hasPrefix:@"."]) continue;
            if ([fn.pathExtension.lowercaseString isEqualToString:@"bcr"]) {
                NSString *absP = [assetsDir stringByAppendingPathComponent:fn];
                NSString *relP = [@"assets" stringByAppendingPathComponent:fn];
                ea_add_file(ab, prev, prev_n, ED_ASSET_CAT_CREATURES, absP, relP);
            }
        }

        /* Recursive scan of each asset/shader directory. */
        const size_t n_dirs = sizeof(kDirs) / sizeof(kDirs[0]);
        for (size_t d = 0u; d < n_dirs && ab->count < ED_ASSETS_MAX_ITEMS; ++d) {
            NSString *relBase = [NSString stringWithUTF8String:kDirs[d].rel];
            NSString *dirPath = [root stringByAppendingPathComponent:relBase];
            BOOL isDir = NO;
            if (![fm fileExistsAtPath:dirPath isDirectory:&isDir] || !isDir) continue;

            NSDirectoryEnumerator<NSString *> *en = [fm enumeratorAtPath:dirPath];
            NSString *sub = nil;
            while ((sub = [en nextObject]) != nil && ab->count < ED_ASSETS_MAX_ITEMS) {
                NSString *last = sub.lastPathComponent;
                if ([last hasPrefix:@"."]) {
                    if ([en.fileAttributes.fileType isEqualToString:NSFileTypeDirectory]) {
                        [en skipDescendants];
                    }
                    continue;
                }
                if ([en.fileAttributes.fileType isEqualToString:NSFileTypeDirectory]) continue;
                NSString *absP = [dirPath stringByAppendingPathComponent:sub];
                NSString *relP = [relBase stringByAppendingPathComponent:sub];
                ea_add_file(ab, prev, prev_n, kDirs[d].cat, absP, relP);
            }
        }
    }

    free(prev);
    ab->scanned_once = true;
    ab->selected = prev_sel_rel[0] ? ed_assets_find_rel(ab, prev_sel_rel) : -1;
    ab->filter_dirty = true;
    ed_assets_rebuild_view(ab);
    return ab->count;
}

int32_t ed_assets_find_rel(const EdAssetBrowser *ab, const char *rel_path) {
    if (!ab || !rel_path || !rel_path[0]) return -1;
    for (uint32_t i = 0u; i < ab->count; ++i) {
        if (strcmp(ab->items[i].rel_path, rel_path) == 0) return (int32_t)i;
    }
    return -1;
}

int32_t ed_assets_find_abs(const EdAssetBrowser *ab, const char *abs_path) {
    if (!ab || !abs_path || !abs_path[0]) return -1;
    for (uint32_t i = 0u; i < ab->count; ++i) {
        if (strcmp(ab->items[i].abs_path, abs_path) == 0) return (int32_t)i;
    }
    return -1;
}

const EdAssetEntry *ed_assets_get(const EdAssetBrowser *ab, int32_t idx) {
    if (!ab || idx < 0 || (uint32_t)idx >= ab->count) return NULL;
    return &ab->items[idx];
}

const EdAssetEntry *ed_assets_selected(const EdAssetBrowser *ab) {
    return ab ? ed_assets_get(ab, ab->selected) : NULL;
}

static int ea_cmp_idx(const EdAssetBrowser *ab, uint32_t ia, uint32_t ib) {
    const EdAssetEntry *a = &ab->items[ia];
    const EdAssetEntry *b = &ab->items[ib];
    int c = 0;
    switch (ab->sort_by) {
        case ED_ASSET_SORT_NAME:
            c = strcasecmp(a->name, b->name);
            break;
        case ED_ASSET_SORT_TYPE:
            c = (int)a->type - (int)b->type;
            break;
        case ED_ASSET_SORT_SIZE:
            c = (a->size_bytes < b->size_bytes) ? -1 : (a->size_bytes > b->size_bytes ? 1 : 0);
            break;
        case ED_ASSET_SORT_MTIME:
            c = (a->mtime_sec < b->mtime_sec) ? -1 : (a->mtime_sec > b->mtime_sec ? 1 : 0);
            break;
        case ED_ASSET_SORT_TRIS:
            c = (a->tri_count < b->tri_count) ? -1 : (a->tri_count > b->tri_count ? 1 : 0);
            break;
        case ED_ASSET_SORT_COUNT:
            break;
    }
    if (c == 0) c = strcasecmp(a->rel_path, b->rel_path);
    return ab->sort_desc ? -c : c;
}

static int ea_qsort_thunk(void *thunk, const void *pa, const void *pb) {
    const EdAssetBrowser *ab = (const EdAssetBrowser *)thunk;
    return ea_cmp_idx(ab, *(const uint32_t *)pa, *(const uint32_t *)pb);
}

void ed_assets_rebuild_view(EdAssetBrowser *ab) {
    if (!ab) return;
    uint32_t vn = 0u;
    const bool has_q = ab->search[0] != '\0';
    for (uint32_t i = 0u; i < ab->count; ++i) {
        const EdAssetEntry *e = &ab->items[i];
        if (ab->cat_filter != ED_ASSET_CAT_ALL && e->cat != ab->cat_filter) continue;
        if (has_q &&
            !ea_strcasestr(e->name, ab->search) &&
            !ea_strcasestr(e->rel_path, ab->search) &&
            !ea_strcasestr(ed_assets_type_badge(e->type), ab->search)) {
            continue;
        }
        ab->visible[vn++] = i;
    }
    if (vn > 1u) {
        qsort_r(ab->visible, (size_t)vn, sizeof(uint32_t), ab, ea_qsort_thunk);
    }
    ab->visible_count = vn;
    ab->filter_dirty = false;
}

/* -------------------------------------------------------------------------- */
/* 4. OS Actions: Reveal in Finder & NSOpenPanel -> import_glb.py             */
/* -------------------------------------------------------------------------- */

@interface BowGlbOpenDelegate : NSObject <NSOpenSavePanelDelegate>
@end

@implementation BowGlbOpenDelegate
- (BOOL)panel:(id)sender shouldEnableURL:(NSURL *)url {
    (void)sender;
    if (!url) return NO;
    NSNumber *isDir = nil;
    if ([url getResourceValue:&isDir forKey:NSURLIsDirectoryKey error:nil] && isDir.boolValue) {
        return YES;
    }
    return [url.pathExtension.lowercaseString isEqualToString:@"glb"];
}
@end

bool ed_assets_reveal_in_finder(const char *abs_path) {
    if (!abs_path || !abs_path[0]) return false;
    @autoreleasepool {
        NSString *p = [[NSString stringWithUTF8String:abs_path] stringByExpandingTildeInPath];
        if (!p || ![[NSFileManager defaultManager] fileExistsAtPath:p]) return false;
        NSURL *url = [NSURL fileURLWithPath:p];
        [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[ url ]];
        return true;
    }
}

bool ed_assets_import_glb_file(EdAssetBrowser *ab,
                               const char *src_glb_path,
                               const char *dst_path_or_null,
                               const EdAssetImportOpts *opts,
                               char *out_written_path, size_t out_cap,
                               char *err_buf, size_t err_cap) {
    if (out_written_path && out_cap > 0u) out_written_path[0] = '\0';
    if (err_buf && err_cap > 0u) err_buf[0] = '\0';
    if (!ab || !src_glb_path || !src_glb_path[0]) {
        ea_copy_str(err_buf, err_cap, "Missing source .glb path");
        return false;
    }

    EdAssetImportOpts o = opts ? *opts : ab->import_opts;
    if (!isfinite(o.scale) || o.scale <= 0.0f) o.scale = 1.0f;
    if (!isfinite(o.rotate_y_deg)) o.rotate_y_deg = 0.0f;
    if (o.arch >= 8u) o.arch = 0u;

    @autoreleasepool {
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *root = [NSString stringWithUTF8String:ab->root_dir];
        NSString *script = [root stringByAppendingPathComponent:@"tools/import_glb.py"];
        if (![fm fileExistsAtPath:script]) {
            ea_copy_str(err_buf, err_cap, "tools/import_glb.py not found under root_dir");
            return false;
        }
        NSString *src = [[NSString stringWithUTF8String:src_glb_path] stringByExpandingTildeInPath];
        if (![fm fileExistsAtPath:src]) {
            ea_copy_str(err_buf, err_cap, "Source .glb does not exist");
            return false;
        }

        NSString *stem = src.lastPathComponent.stringByDeletingPathExtension;
        NSString *dst = nil;
        if (dst_path_or_null && dst_path_or_null[0]) {
            dst = [[NSString stringWithUTF8String:dst_path_or_null] stringByExpandingTildeInPath];
        } else if (o.mode == ED_ASSET_IMPORT_CREATURE) {
            NSString *cdir = [[root stringByAppendingPathComponent:@"assets/creatures_extra"]
                              stringByAppendingPathComponent:stem];
            dst = [cdir stringByAppendingPathComponent:[stem stringByAppendingPathExtension:@"cjson"]];
        } else {
            NSString *pdir = [root stringByAppendingPathComponent:@"assets/props"];
            dst = [pdir stringByAppendingPathComponent:[stem stringByAppendingPathExtension:@"pjson"]];
        }

        NSString *py = ab->python_bin[0] ? [NSString stringWithUTF8String:ab->python_bin] : @"python3";
        NSMutableArray<NSString *> *args = [NSMutableArray array];
        NSURL *execURL = nil;
        if ([py hasPrefix:@"/"]) {
            execURL = [NSURL fileURLWithPath:py];
        } else {
            execURL = [NSURL fileURLWithPath:@"/usr/bin/env"];
            [args addObject:py];
        }
        [args addObjectsFromArray:@[
            script,
            src,
            @"--mode", (o.mode == ED_ASSET_IMPORT_CREATURE) ? @"creature" : @"prop",
            @"--out", dst,
            @"--scale", [NSString stringWithFormat:@"%.6g", (double)o.scale],
            @"--rotate-y", [NSString stringWithFormat:@"%.6g", (double)o.rotate_y_deg],
        ]];
        if (o.mode == ED_ASSET_IMPORT_CREATURE) {
            [args addObject:@"--arch"];
            [args addObject:[NSString stringWithFormat:@"%u", (unsigned)o.arch]];
        }
        if (!o.auto_ground) {
            [args addObject:@"--no-ground"];
        }

        NSTask *task = [[NSTask alloc] init];
        task.executableURL = execURL;
        task.arguments = args;
        task.currentDirectoryURL = [NSURL fileURLWithPath:root];
        NSPipe *outPipe = [NSPipe pipe];
        NSPipe *errPipe = [NSPipe pipe];
        task.standardOutput = outPipe;
        task.standardError = errPipe;

        NSError *launchErr = nil;
        if (![task launchAndReturnError:&launchErr]) {
            const char *msg = launchErr.localizedDescription.UTF8String;
            ea_copy_str(err_buf, err_cap, msg ? msg : "Failed to launch python3");
            return false;
        }
        [task waitUntilExit];

        NSData *errData = [errPipe.fileHandleForReading readDataToEndOfFile];
        if (task.terminationStatus != 0) {
            NSString *es = [[NSString alloc] initWithData:errData encoding:NSUTF8StringEncoding];
            es = [es stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (es.length > 0u) {
                ea_copy_str(err_buf, err_cap, es.UTF8String);
            } else {
                snprintf(err_buf ? err_buf : (char[1]){0}, err_buf ? err_cap : 0u,
                         "import_glb.py exited with status %d", task.terminationStatus);
            }
            return false;
        }

        NSString *stdDst = [dst stringByStandardizingPath];
        ea_copy_str(out_written_path, out_cap, stdDst.UTF8String);
        ed_assets_scan(ab);
        int32_t found = ed_assets_find_abs(ab, stdDst.fileSystemRepresentation);
        if (found >= 0) ab->selected = found;
        return true;
    }
}

bool ed_assets_import_glb_dialog(EdAssetBrowser *ab,
                                 const EdAssetCallbacks *cb,
                                 char *out_written_path, size_t out_cap) {
    if (!ab) return false;
    @autoreleasepool {
        NSOpenPanel *panel = [NSOpenPanel openPanel];
        BowGlbOpenDelegate *del = [[BowGlbOpenDelegate alloc] init];
        panel.delegate = del;
        panel.title = @"Import glTF 2.0 (.glb)";
        panel.prompt = @"Import";
        panel.canChooseFiles = YES;
        panel.canChooseDirectories = NO;
        panel.allowsMultipleSelection = NO;

        NSString *root = [NSString stringWithUTF8String:ab->root_dir];
        NSString *assets = [root stringByAppendingPathComponent:@"assets"];
        if ([[NSFileManager defaultManager] fileExistsAtPath:assets]) {
            panel.directoryURL = [NSURL fileURLWithPath:assets];
        }

        if ([panel runModal] != NSModalResponseOK || !panel.URL) {
            panel.delegate = nil;
            return false;
        }
        panel.delegate = nil;

        const char *src = panel.URL.path.UTF8String;
        char written[ED_ASSETS_PATH_CAP] = {0};
        char ebuf[160] = {0};
        bool ok = ed_assets_import_glb_file(ab, src, NULL, &ab->import_opts,
                                            written, sizeof(written), ebuf, sizeof(ebuf));
        if (ok) {
            ea_copy_str(out_written_path, out_cap, written);
            const char *base = strrchr(written, '/');
            base = base ? (base + 1) : written;
            ea_set_status(ab, false, "Imported %s", base);
            ed_ui_toast(ED_TOAST_OK, "Imported %s", base);
            if (cb && cb->on_imported) {
                cb->on_imported(cb->user, src, written,
                                ab->import_opts.mode, ab->import_opts.arch);
            }
        } else {
            ea_set_status(ab, true, "Import failed: %s", ebuf[0] ? ebuf : "unknown error");
            ed_ui_toast(ED_TOAST_ERR, "GLB import failed");
        }
        return ok;
    }
}

/* -------------------------------------------------------------------------- */
/* 5. Asset Browser UI Panel                                                  */
/* -------------------------------------------------------------------------- */

static bool ea_can_spawn(const EdAssetEntry *e) {
    return e->type == ED_ASSET_TYPE_PJSON ||
           e->type == ED_ASSET_TYPE_PREFAB ||
           e->type == ED_ASSET_TYPE_CJSON;
}

static bool ea_can_playground(const EdAssetEntry *e) {
    return e->type == ED_ASSET_TYPE_CJSON ||
           e->type == ED_ASSET_TYPE_BCR ||
           e->type == ED_ASSET_TYPE_PJSON;
}

static bool ea_can_animate(const EdAssetEntry *e) {
    return e->type == ED_ASSET_TYPE_CJSON || e->type == ED_ASSET_TYPE_BCR;
}

static bool ea_can_load_level(const EdAssetEntry *e) {
    return e->type == ED_ASSET_TYPE_LEVEL || e->cat == ED_ASSET_CAT_LEVELS;
}

static EdAssetAction ea_trigger_primary(EdAssetBrowser *ab,
                                        const EdAssetEntry *e,
                                        const EdAssetCallbacks *cb) {
    if (ea_can_load_level(e) && cb && cb->on_load_level) {
        cb->on_load_level(cb->user, e);
        ea_set_status(ab, false, "Loaded %s", e->name);
        return ED_ASSET_ACT_LOAD_LEVEL;
    }
    if (e->type == ED_ASSET_TYPE_CJSON && cb && cb->on_open_animate) {
        cb->on_open_animate(cb->user, e);
        ea_set_status(ab, false, "Opened %s in Animate", e->name);
        return ED_ASSET_ACT_OPEN_ANIMATE;
    }
    if (ea_can_spawn(e) && cb && cb->on_spawn_world) {
        cb->on_spawn_world(cb->user, e);
        ea_set_status(ab, false, "Spawned %s", e->name);
        return ED_ASSET_ACT_SPAWN_WORLD;
    }
    if (ed_assets_reveal_in_finder(e->abs_path)) {
        if (cb && cb->on_reveal) cb->on_reveal(cb->user, e);
        return ED_ASSET_ACT_REVEALED;
    }
    return ED_ASSET_ACT_NONE;
}

EdAssetAction ed_assets_draw_panel(EdAssetBrowser *ab, const EdAssetCallbacks *cb) {
    if (!ab) return ED_ASSET_ACT_NONE;
    if (!ab->scanned_once) {
        ed_assets_scan(ab);
    }

    EdAssetAction act = ED_ASSET_ACT_NONE;
    ed_ui_push_id_str("ed_assets");

    /* Top toolbar: Import .glb…, Options toggle, Refresh */
    static const float kTopW[3] = { 0.56f, 0.22f, 0.22f };
    ed_ui_row_begin(3, kTopW);
    if (ed_ui_button("Import .glb…", ED_BTN_PRIMARY)) {
        if (ed_assets_import_glb_dialog(ab, cb, NULL, 0u)) {
            act = ED_ASSET_ACT_IMPORTED_GLB;
        }
    }
    if (ed_ui_button(ab->show_import_opts ? "Opts ▾" : "Opts ▸", ED_BTN_GHOST)) {
        ab->show_import_opts = !ab->show_import_opts;
    }
    if (ed_ui_button("Scan", ED_BTN_DEFAULT)) {
        uint32_t n = ed_assets_scan(ab);
        ea_set_status(ab, false, "Scanned %u assets (%u cached)", n, ab->cache_hits);
        act = ED_ASSET_ACT_RESCANNED;
    }
    ed_ui_row_end();

    /* Collapsible inline .glb import options */
    if (ab->show_import_opts) {
        static const char *const kModes[2] = { "Prop (.pjson)", "Creature (.cjson)" };
        int mode_i = (int)ab->import_opts.mode;
        if (ed_ui_dropdown("Mode", &mode_i, kModes, 2)) {
            ab->import_opts.mode = (mode_i == 1) ? ED_ASSET_IMPORT_CREATURE : ED_ASSET_IMPORT_PROP;
        }
        if (ab->import_opts.mode == ED_ASSET_IMPORT_CREATURE) {
            int32_t arch_i = (int32_t)ab->import_opts.arch;
            if (ed_ui_slider_i32("Arch", &arch_i, 0, 7, 0) & ED_EDIT_CHANGED) {
                ab->import_opts.arch = (uint8_t)arch_i;
            }
        }
        static const float kOptW[2] = { 0.5f, 0.5f };
        ed_ui_row_begin(2, kOptW);
        (void)ed_ui_drag_f32("Scale", &ab->import_opts.scale, 0.02f, 0.01f, 100.0f, "%.2f", 1.0f);
        (void)ed_ui_drag_f32("Rot Y", &ab->import_opts.rotate_y_deg, 1.0f, -180.0f, 180.0f, "%.0f°", 0.0f);
        ed_ui_row_end();
        (void)ed_ui_checkbox("Auto-ground (y = 0)", &ab->import_opts.auto_ground);
        ed_ui_separator();
    }

    /* Search box */
    if (ed_ui_search_box("##ab_search", ab->search, sizeof(ab->search), "Filter assets…")) {
        ab->filter_dirty = true;
    }

    /* Category filter chips (3 compact rows of 3) */
    static const float kChipW[3] = { 0.333f, 0.333f, 0.334f };
    for (uint32_t row = 0u; row < 3u; ++row) {
        ed_ui_row_begin(3, kChipW);
        for (uint32_t col = 0u; col < 3u; ++col) {
            uint32_t ci = row * 3u + col;
            EdAssetCat c = (EdAssetCat)ci;
            char lbl[32];
            snprintf(lbl, sizeof(lbl), "%s %u", ed_assets_cat_label(c), ab->cat_counts[ci]);
            if (ed_ui_chip(lbl, ab->cat_filter == c)) {
                ab->cat_filter = c;
                ab->filter_dirty = true;
            }
        }
        ed_ui_row_end();
    }

    /* Sort row */
    static const char *const kSortLabels[ED_ASSET_SORT_COUNT] = {
        "Name", "Type", "Size", "Modified", "Tris"
    };
    static const float kSortW[2] = { 0.72f, 0.28f };
    ed_ui_row_begin(2, kSortW);
    int sort_i = (int)ab->sort_by;
    if (ed_ui_dropdown("Sort", &sort_i, kSortLabels, (int)ED_ASSET_SORT_COUNT)) {
        if (sort_i >= 0 && sort_i < (int)ED_ASSET_SORT_COUNT) {
            ab->sort_by = (EdAssetSort)sort_i;
            ab->filter_dirty = true;
        }
    }
    if (ed_ui_button(ab->sort_desc ? "Desc ↓" : "Asc ↑", ED_BTN_GHOST)) {
        ab->sort_desc = !ab->sort_desc;
        ab->filter_dirty = true;
    }
    ed_ui_row_end();

    if (ab->filter_dirty) {
        ed_assets_rebuild_view(ab);
    }

    /* Virtualized asset list */
    const float row_h = ED_UI_ROW_H;
    EdRect avail = ed_ui_avail_rect();
    const float reserve_h = (ab->selected >= 0) ? 148.0f : 32.0f;
    float view_h = avail.h - reserve_h;
    if (view_h < 110.0f) view_h = 110.0f;
    if (view_h > 360.0f) view_h = 360.0f;

    const EdInput *in = ed_ui_get_input();
    const int total = (int)ab->visible_count;
    EdListRange lr = ed_ui_list_begin("##ab_list", total > 0 ? total : 1, row_h, view_h);
    if (total == 0) {
        EdRect rr = ed_ui_next_rect(row_h);
        ed_ui_label_at(rr, "No matching assets", ED_FONT_UI_SM, ED_COL_TEXT_MUTED, 0);
    } else {
        for (int32_t r = lr.first; r < lr.last && r < total; ++r) {
            uint32_t idx = ab->visible[r];
            const EdAssetEntry *e = &ab->items[idx];
            bool sel = ((int32_t)idx == ab->selected);
            EdRect rr = ed_ui_next_rect(row_h);
            bool hov = in && !ed_ui_is_point_in_popup(in->mx, in->my) &&
                       ed_ui_rect_contains(rr, in->mx, in->my);

            if (sel) {
                ed_ui_draw_rect(rr, 3.0f, 0x335E9EFFu, ED_COL_ACCENT, 1.0f);
            } else if (hov) {
                ed_ui_draw_rect(rr, 3.0f, ED_COL_HOVER, 0u, 0.0f);
            }

            /* Type color dot + compact badge */
            uint32_t tc = ea_type_color(e->type);
            ed_ui_draw_circle((EdVec2){ rr.x + 7.0f, rr.y + rr.h * 0.5f }, 3.0f, tc, 0u, 0.0f);
            EdRect badge_r = { rr.x + 13.0f, rr.y, 38.0f, rr.h };
            ed_ui_label_at(badge_r, ed_assets_type_badge(e->type), ED_FONT_UI_SM, tc, -1);

            /* Right-aligned compact stat (tris if known, else size) */
            char stat_s[24];
            if (e->has_mesh_stats && e->tri_count > 0u) {
                ea_format_count(e->tri_count, "t", stat_s, sizeof(stat_s));
            } else {
                ed_assets_format_size(e->size_bytes, stat_s, sizeof(stat_s));
            }
            const float stat_w = 56.0f;
            float name_w = rr.w - 54.0f - stat_w - 4.0f;
            if (name_w < 24.0f) name_w = 24.0f;
            EdRect name_r = { rr.x + 52.0f, rr.y, name_w, rr.h };
            EdRect stat_r = { rr.x + rr.w - stat_w - 4.0f, rr.y, stat_w, rr.h };

            ed_ui_label_at(name_r, e->name, sel ? ED_FONT_UI_SEMI : ED_FONT_UI,
                           sel ? ED_COL_TEXT_PRIMARY : ED_COL_TEXT_SECONDARY, -1);
            ed_ui_label_at(stat_r, stat_s, ED_FONT_MONO, ED_COL_TEXT_MUTED, 1);

            if (hov && (in->pressed & ED_MB_LEFT)) {
                ab->selected = (int32_t)idx;
                act = ED_ASSET_ACT_SELECTED;
                if (in->clicks >= 2u) {
                    EdAssetAction pa = ea_trigger_primary(ab, e, cb);
                    if (pa != ED_ASSET_ACT_NONE) act = pa;
                }
            }
        }
    }
    ed_ui_list_end();

    /* Selected-asset inspector & 1-click actions */
    const EdAssetEntry *sel = ed_assets_selected(ab);
    if (sel) {
        ed_ui_separator();
        ed_ui_label(sel->name, ED_FONT_UI_SEMI, ED_COL_TEXT_PRIMARY);
        ed_ui_label(sel->rel_path, ED_FONT_UI_SM, ED_COL_TEXT_MUTED);

        char sz_s[24];
        ed_assets_format_size(sel->size_bytes, sz_s, sizeof(sz_s));
        char tm_s[32] = "—";
        if (sel->mtime_sec > 0) {
            time_t tt = (time_t)sel->mtime_sec;
            struct tm lt;
            if (localtime_r(&tt, &lt)) {
                strftime(tm_s, sizeof(tm_s), "%Y-%m-%d %H:%M", &lt);
            }
        }
        ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_SECONDARY, "%s  •  %s  •  %s",
                        ed_assets_type_badge(sel->type), sz_s, tm_s);

        if (sel->has_mesh_stats) {
            if (sel->type == ED_ASSET_TYPE_CJSON) {
                ed_ui_label_fmt(ED_FONT_MONO, ED_COL_GOLD,
                                "%u v  •  %u t  •  %u bones  •  arch %d",
                                sel->vert_count, sel->tri_count, sel->bone_count, (int)sel->arch);
            } else if (sel->type == ED_ASSET_TYPE_BCR) {
                ed_ui_label_fmt(ED_FONT_MONO, ED_COL_WARN,
                                "%u arches  •  %u v  •  %u t  •  %u bones",
                                sel->sub_count, sel->vert_count, sel->tri_count, sel->bone_count);
            } else {
                ed_ui_label_fmt(ED_FONT_MONO, ED_COL_OK,
                                "%u verts  •  %u tris", sel->vert_count, sel->tri_count);
            }
        }

        /* Context-sensitive 1-click actions */
        static const float kAct2[2] = { 0.5f, 0.5f };
        if (ea_can_spawn(sel) || ea_can_load_level(sel)) {
            ed_ui_row_begin(2, kAct2);
            if (ea_can_spawn(sel)) {
                if (ed_ui_button("Spawn in World", ED_BTN_PRIMARY)) {
                    if (cb && cb->on_spawn_world) cb->on_spawn_world(cb->user, sel);
                    ea_set_status(ab, false, "Spawned %s", sel->name);
                    act = ED_ASSET_ACT_SPAWN_WORLD;
                }
            } else {
                if (ed_ui_button("Load Level", ED_BTN_PRIMARY)) {
                    if (cb && cb->on_load_level) cb->on_load_level(cb->user, sel);
                    ea_set_status(ab, false, "Loaded %s", sel->name);
                    act = ED_ASSET_ACT_LOAD_LEVEL;
                }
            }
            if (ed_ui_button("Reveal in Finder", ED_BTN_DEFAULT)) {
                if (ed_assets_reveal_in_finder(sel->abs_path)) {
                    if (cb && cb->on_reveal) cb->on_reveal(cb->user, sel);
                    act = ED_ASSET_ACT_REVEALED;
                }
            }
            ed_ui_row_end();
        } else if (sel->type == ED_ASSET_TYPE_GLB) {
            ed_ui_row_begin(2, kAct2);
            if (ed_ui_button("Convert .glb", ED_BTN_PRIMARY)) {
                char written[ED_ASSETS_PATH_CAP] = {0};
                char ebuf[160] = {0};
                char src_copy[ED_ASSETS_PATH_CAP];
                ea_copy_str(src_copy, sizeof(src_copy), sel->abs_path);
                if (ed_assets_import_glb_file(ab, src_copy, NULL, &ab->import_opts,
                                              written, sizeof(written), ebuf, sizeof(ebuf))) {
                    const char *base = strrchr(written, '/');
                    base = base ? (base + 1) : written;
                    ea_set_status(ab, false, "Converted -> %s", base);
                    ed_ui_toast(ED_TOAST_OK, "Converted %s", base);
                    if (cb && cb->on_imported) {
                        cb->on_imported(cb->user, src_copy, written,
                                        ab->import_opts.mode, ab->import_opts.arch);
                    }
                    act = ED_ASSET_ACT_IMPORTED_GLB;
                    sel = ed_assets_selected(ab);
                } else {
                    ea_set_status(ab, true, "Convert failed: %s", ebuf);
                    ed_ui_toast(ED_TOAST_ERR, "GLB convert failed");
                }
            }
            if (ed_ui_button("Reveal in Finder", ED_BTN_DEFAULT)) {
                if (sel && ed_assets_reveal_in_finder(sel->abs_path)) {
                    if (cb && cb->on_reveal) cb->on_reveal(cb->user, sel);
                    act = ED_ASSET_ACT_REVEALED;
                }
            }
            ed_ui_row_end();
        } else {
            if (ed_ui_button("Reveal in Finder", ED_BTN_DEFAULT)) {
                if (ed_assets_reveal_in_finder(sel->abs_path)) {
                    if (cb && cb->on_reveal) cb->on_reveal(cb->user, sel);
                    act = ED_ASSET_ACT_REVEALED;
                }
            }
        }

        if (sel && (ea_can_playground(sel) || ea_can_animate(sel))) {
            if (ea_can_playground(sel) && ea_can_animate(sel)) {
                ed_ui_row_begin(2, kAct2);
                if (ed_ui_button("Open in Playground", ED_BTN_DEFAULT)) {
                    if (cb && cb->on_open_playground) cb->on_open_playground(cb->user, sel);
                    ea_set_status(ab, false, "Opened %s in Playground", sel->name);
                    act = ED_ASSET_ACT_OPEN_PLAYGROUND;
                }
                if (ed_ui_button("Open in Animate", ED_BTN_DEFAULT)) {
                    if (cb && cb->on_open_animate) cb->on_open_animate(cb->user, sel);
                    ea_set_status(ab, false, "Opened %s in Animate", sel->name);
                    act = ED_ASSET_ACT_OPEN_ANIMATE;
                }
                ed_ui_row_end();
            } else if (ea_can_playground(sel)) {
                if (ed_ui_button("Open in Playground", ED_BTN_DEFAULT)) {
                    if (cb && cb->on_open_playground) cb->on_open_playground(cb->user, sel);
                    ea_set_status(ab, false, "Opened %s in Playground", sel->name);
                    act = ED_ASSET_ACT_OPEN_PLAYGROUND;
                }
            }
        }
    }

    if (ab->status[0]) {
        ed_ui_label(ab->status, ED_FONT_UI_SM,
                    ab->status_is_err ? ED_COL_ERR : ED_COL_TEXT_MUTED);
    }

    ed_ui_pop_id();
    return act;
}

EdAssetAction ed_assets_draw_docked(EdAssetBrowser *ab, EdRect r, const EdAssetCallbacks *cb) {
    EdAssetAction act = ED_ASSET_ACT_NONE;
    if (ed_ui_panel_begin("Assets", r, true)) {
        act = ed_assets_draw_panel(ab, cb);
        ed_ui_panel_end();
    }
    return act;
}
