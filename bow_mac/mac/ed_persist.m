/*
 * bow Wave 8 — APFS-Safe Atomic Persistence & Hot-Reload Watcher
 *
 * ObjC ARC + C23 (-std=c23 -fobjc-arc -O3 -Wall -Wextra -Werror).
 * Zero 3-lane vectors.
 *
 * Managed files:
 *   - <assets>/levels/valley.json (+ optional valley.hmap BHMP, valley.splat BSPL)
 *   - <assets>/creatures/specs.json
 *   - <assets>/vfx/catalog.json (guarded by VFX_ABI_HASH) + <assets>/moods.json
 *   - <assets>/story/campaign.json (camseq, shrines, optional story hook state)
 *   - <build>/ed_layout.json (active workspace, perf mode, dock states, camera)
 *   - <build>/.autosave/... (60 s autosave via F_BARRIERFSYNC)
 *   - <build>/.backups/<name>.<0..4>.bak (APFS clonefile() CoW rotation)
 *
 * Never names temp files or backups *.cjson (pack_creatures.py rglobs *.cjson).
 */

#import <Foundation/Foundation.h>

#include "ed_core.h"

#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#ifdef __APPLE__
#include <copyfile.h>
#include <sys/clonefile.h>
#endif

/* Internal layout I/O hooks consumed by ed_core.m */
bool ed_persist_save_layout(const EdHostBridge *host,
                            EdWorkspace active_ws,
                            EdPerfMode perf_mode,
                            const EdDockState docks[ED_WS_COUNT],
                            const EdCam *cam,
                            bool keep_pie_changes);
bool ed_persist_load_layout(const EdHostBridge *host,
                            EdWorkspace *out_ws,
                            EdPerfMode *out_perf,
                            EdDockState docks[ED_WS_COUNT],
                            EdCam *out_cam,
                            bool *out_keep_pie);

#define ED_BHMP_MAGIC       0x504D4842u /* "BHMP" little-endian */
#define ED_BSPL_MAGIC       0x4C505342u /* "BSPL" little-endian */
#define ED_BIN_VERSION      1u
#define ED_SELF_WRITE_CAP   32u
#define ED_WATCH_FILE_COUNT 5u

typedef struct EdBinHeader { /* 24 B */
    uint32_t magic;
    uint32_t version;
    uint32_t dim;
    uint32_t aux;        /* BHMP: base_seed | BSPL: layers */
    uint32_t crc32;
    uint32_t data_bytes;
} EdBinHeader;

ED_SA(sizeof(EdBinHeader) == 24, "EdBinHeader");

typedef struct EdSelfWrite {
    uint64_t path_hash;
    uint64_t ino;
    uint64_t mtime_ns;
    uint64_t content_hash;
    bool     valid;
} EdSelfWrite;

typedef struct EdWatchEntry {
    const char *rel_path;
    EdDomain    domain;
    uint64_t    ino;
    uint64_t    mtime_ns;
    uint64_t    size;
    uint64_t    content_hash;
    uint64_t    pend_ino;
    uint64_t    pend_mtime_ns;
    uint64_t    pend_size;
    double      change_time_s;
    bool        initialized;
    bool        exists;
    bool        pending;
} EdWatchEntry;

static uint64_t      g_tmp_seq = 0u;
static EdSelfWrite   g_self_writes[ED_SELF_WRITE_CAP];
static uint32_t      g_self_write_head = 0u;
static double        g_last_poll_s = -1000.0;
static EdHostBridge *g_watch_host = NULL;
static EdDocument   *g_watch_doc = NULL;

static EdWatchEntry g_watch[ED_WATCH_FILE_COUNT] = {
    { "levels/valley.json",   ED_DOM_LEVEL,    0,0,0,0, 0,0,0, 0.0, false, false, false },
    { "creatures/specs.json", ED_DOM_CREATURE, 0,0,0,0, 0,0,0, 0.0, false, false, false },
    { "vfx/catalog.json",     ED_DOM_VFX,      0,0,0,0, 0,0,0, 0.0, false, false, false },
    { "moods.json",           ED_DOM_VFX,      0,0,0,0, 0,0,0, 0.0, false, false, false },
    { "story/campaign.json",  ED_DOM_STORY,    0,0,0,0, 0,0,0, 0.0, false, false, false },
};

static const char *const kArchNames[ED_MAX_ARCHES] = {
    "ash_wolf",
    "wendigo",
    "wyvern",
    "blight_beetle",
    "behemoth",
    "dawn_sentinel",
    "dawn_stag",
    "rift_archon",
};

/* -------------------------------------------------------------------------- */
/* 1. Hashing & Error / Path Helpers                                          */
/* -------------------------------------------------------------------------- */

uint64_t ed_persist_fnv1a64(const void *data, size_t len) {
    uint64_t h = 14695981039346656037ull;
    if (!data || len == 0u) return h;
    const uint8_t *p = (const uint8_t *)data;
    for (size_t i = 0u; i < len; ++i) {
        h ^= (uint64_t)p[i];
        h *= 1099511628211ull;
    }
    return h;
}

uint32_t ed_persist_crc32(const void *data, size_t len) {
    static uint32_t table[256];
    static bool ready = false;
    if (!ready) {
        for (uint32_t i = 0u; i < 256u; ++i) {
            uint32_t c = i;
            for (int k = 0; k < 8; ++k) {
                c = (c & 1u) ? (0xEDB88320u ^ (c >> 1u)) : (c >> 1u);
            }
            table[i] = c;
        }
        ready = true;
    }
    uint32_t crc = 0xFFFFFFFFu;
    if (data && len > 0u) {
        const uint8_t *p = (const uint8_t *)data;
        for (size_t i = 0u; i < len; ++i) {
            crc = table[(crc ^ p[i]) & 0xFFu] ^ (crc >> 8u);
        }
    }
    return crc ^ 0xFFFFFFFFu;
}

static void set_err(char *err, size_t cap, const char *fmt, ...)
    __attribute__((format(printf, 3, 4)));

static void set_err(char *err, size_t cap, const char *fmt, ...) {
    if (!err || cap == 0u) return;
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(err, cap, fmt, ap);
    va_end(ap);
    err[cap - 1u] = '\0';
}

static uint64_t stat_mtime_ns(const struct stat *st) {
#ifdef __APPLE__
    return (uint64_t)st->st_mtimespec.tv_sec * 1000000000ull +
           (uint64_t)st->st_mtimespec.tv_nsec;
#else
    return (uint64_t)st->st_mtim.tv_sec * 1000000000ull +
           (uint64_t)st->st_mtim.tv_nsec;
#endif
}

static void record_self_write(const char *path, const struct stat *st, uint64_t content_hash) {
    EdSelfWrite *sw = &g_self_writes[g_self_write_head];
    g_self_write_head = (g_self_write_head + 1u) % ED_SELF_WRITE_CAP;
    sw->path_hash = ed_persist_fnv1a64(path, strlen(path));
    sw->ino = (uint64_t)st->st_ino;
    sw->mtime_ns = stat_mtime_ns(st);
    sw->content_hash = content_hash;
    sw->valid = true;
}

static bool is_self_write(const char *path, uint64_t ino, uint64_t mtime_ns, uint64_t content_hash) {
    uint64_t ph = ed_persist_fnv1a64(path, strlen(path));
    for (uint32_t i = 0u; i < ED_SELF_WRITE_CAP; ++i) {
        const EdSelfWrite *sw = &g_self_writes[i];
        if (!sw->valid || sw->path_hash != ph) continue;
        if (sw->content_hash == content_hash &&
            (sw->ino == ino || sw->mtime_ns == mtime_ns)) {
            return true;
        }
    }
    return false;
}

static bool ensure_dir(const char *dir_path, char *err, size_t err_cap) {
    if (!dir_path || !dir_path[0]) return true;
    @autoreleasepool {
        NSString *ns = [NSString stringWithUTF8String:dir_path];
        if (!ns) {
            set_err(err, err_cap, "invalid UTF-8 dir path");
            return false;
        }
        NSError *nserr = nil;
        BOOL ok = [[NSFileManager defaultManager] createDirectoryAtPath:ns
                                            withIntermediateDirectories:YES
                                                             attributes:nil
                                                                  error:&nserr];
        if (!ok) {
            set_err(err, err_cap, "mkdir '%s': %s", dir_path,
                    nserr ? nserr.localizedDescription.UTF8String : "failed");
            return false;
        }
        return true;
    }
}

static void rotate_backup(const char *src_path, const char *base_name, const char *backup_dir) {
    struct stat src_st;
    if (stat(src_path, &src_st) != 0 || !S_ISREG(src_st.st_mode)) return;
    if (!ensure_dir(backup_dir, NULL, 0u)) return;

    uint32_t chosen = 0u;
    uint64_t oldest_ns = UINT64_MAX;
    char cand[1024];
    for (uint32_t s = 0u; s < ED_BACKUP_SLOTS; ++s) {
        int n = snprintf(cand, sizeof(cand), "%s/%s.%u.bak", backup_dir, base_name, s);
        if (n <= 0 || (size_t)n >= sizeof(cand)) return;
        struct stat bst;
        if (stat(cand, &bst) != 0) {
            chosen = s;
            break;
        }
        uint64_t mt = stat_mtime_ns(&bst);
        if (mt < oldest_ns) {
            oldest_ns = mt;
            chosen = s;
        }
    }

    int n = snprintf(cand, sizeof(cand), "%s/%s.%u.bak", backup_dir, base_name, chosen);
    if (n <= 0 || (size_t)n >= sizeof(cand)) return;
    (void)unlink(cand);

#ifdef __APPLE__
    if (clonefile(src_path, cand, 0) == 0) return;
    if (copyfile(src_path, cand, NULL, COPYFILE_DATA) == 0) return;
#endif
    @autoreleasepool {
        NSString *s = [NSString stringWithUTF8String:src_path];
        NSString *d = [NSString stringWithUTF8String:cand];
        if (s && d) {
            [[NSFileManager defaultManager] copyItemAtPath:s toPath:d error:nil];
        }
    }
}

static bool resolve_assets_dir(const EdHostBridge *host, char *out, size_t cap) {
    if (host && host->assets_dir && host->assets_dir[0]) {
        return (size_t)snprintf(out, cap, "%s", host->assets_dir) < cap;
    }
    if (host && host->root_dir && host->root_dir[0]) {
        return (size_t)snprintf(out, cap, "%s/assets", host->root_dir) < cap;
    }
    return (size_t)snprintf(out, cap, "assets") < cap;
}

static bool resolve_build_dir(const EdHostBridge *host, char *out, size_t cap) {
    if (host && host->build_dir && host->build_dir[0]) {
        return (size_t)snprintf(out, cap, "%s", host->build_dir) < cap;
    }
    if (host && host->root_dir && host->root_dir[0]) {
        return (size_t)snprintf(out, cap, "%s/build", host->root_dir) < cap;
    }
    return (size_t)snprintf(out, cap, "build") < cap;
}

static bool file_exists(const char *path) {
    struct stat st;
    return path && stat(path, &st) == 0 && S_ISREG(st.st_mode);
}

/* -------------------------------------------------------------------------- */
/* 2. Atomic Write & Uncached Read                                            */
/* -------------------------------------------------------------------------- */

bool ed_persist_write_atomic(const char *path, const void *data, size_t len,
                             bool full_fsync, const char *backup_dir_or_null,
                             char *err, size_t err_cap) {
    if (!path || !path[0]) {
        set_err(err, err_cap, "empty path");
        return false;
    }
    if (len > 0u && !data) {
        set_err(err, err_cap, "null data for non-zero length");
        return false;
    }

    char resolved_path[1024];
    char resolved_bak[1024];
    ed_core_resolve_write_path(path, resolved_path, sizeof(resolved_path));
    path = resolved_path;
    if (backup_dir_or_null && backup_dir_or_null[0]) {
        ed_core_resolve_write_path(backup_dir_or_null, resolved_bak, sizeof(resolved_bak));
        backup_dir_or_null = resolved_bak;
    }

    char dir[1024];
    const char *slash = strrchr(path, '/');
    const char *base = slash ? (slash + 1) : path;
    if (!base[0]) {
        set_err(err, err_cap, "path is a directory: '%s'", path);
        return false;
    }
    if (slash) {
        size_t dlen = (size_t)(slash - path);
        if (dlen == 0u) {
            dir[0] = '/';
            dir[1] = '\0';
        } else {
            if (dlen >= sizeof(dir)) {
                set_err(err, err_cap, "dir path too long");
                return false;
            }
            memcpy(dir, path, dlen);
            dir[dlen] = '\0';
        }
    } else {
        dir[0] = '.';
        dir[1] = '\0';
    }

    if (!ensure_dir(dir, err, err_cap)) return false;

    uint64_t seq = ++g_tmp_seq;
    char tmp_path[1200];
    int tn = snprintf(tmp_path, sizeof(tmp_path), "%s/.%s.tmp.%d.%llu",
                      dir, base, (int)getpid(), (unsigned long long)seq);
    if (tn <= 0 || (size_t)tn >= sizeof(tmp_path)) {
        set_err(err, err_cap, "temp path too long");
        return false;
    }

    int fd = open(tmp_path, O_WRONLY | O_CREAT | O_EXCL, 0644);
    if (fd < 0) {
        set_err(err, err_cap, "open '%s': %s", tmp_path, strerror(errno));
        return false;
    }

    const uint8_t *p = (const uint8_t *)data;
    size_t rem = len;
    while (rem > 0u) {
        ssize_t w = write(fd, p, rem);
        if (w < 0) {
            if (errno == EINTR) continue;
            int e = errno;
            (void)close(fd);
            (void)unlink(tmp_path);
            set_err(err, err_cap, "write '%s': %s", tmp_path, strerror(e));
            return false;
        }
        if (w == 0) {
            (void)close(fd);
            (void)unlink(tmp_path);
            set_err(err, err_cap, "short write '%s'", tmp_path);
            return false;
        }
        p += (size_t)w;
        rem -= (size_t)w;
    }

#ifdef __APPLE__
    if (full_fsync) {
        if (fcntl(fd, F_FULLFSYNC) != 0) {
            (void)fsync(fd);
        }
    } else {
#ifdef F_BARRIERFSYNC
        if (fcntl(fd, F_BARRIERFSYNC) != 0) {
            (void)fsync(fd);
        }
#else
        (void)fsync(fd);
#endif
    }
#else
    (void)full_fsync;
    (void)fsync(fd);
#endif

    if (close(fd) != 0) {
        int e = errno;
        (void)unlink(tmp_path);
        set_err(err, err_cap, "close '%s': %s", tmp_path, strerror(e));
        return false;
    }

    if (backup_dir_or_null && backup_dir_or_null[0]) {
        rotate_backup(path, base, backup_dir_or_null);
    }

    if (rename(tmp_path, path) != 0) {
        int e = errno;
        (void)unlink(tmp_path);
        set_err(err, err_cap, "rename '%s' -> '%s': %s", tmp_path, path, strerror(e));
        return false;
    }

    int dfd = open(dir, O_RDONLY | O_DIRECTORY);
    if (dfd >= 0) {
        (void)fsync(dfd);
        (void)close(dfd);
    }

    struct stat st;
    if (stat(path, &st) == 0) {
        record_self_write(path, &st, ed_persist_fnv1a64(data, len));
    }
    return true;
}

bool ed_persist_read_file(const char *path, uint8_t **out_data, size_t *out_len) {
    if (out_data) *out_data = NULL;
    if (out_len) *out_len = 0u;
    if (!path || !path[0] || !out_data || !out_len) return false;

    int fd = open(path, O_RDONLY);
    if (fd < 0) return false;

    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size < 0) {
        (void)close(fd);
        return false;
    }

    size_t sz = (size_t)st.st_size;
    uint8_t *buf = (uint8_t *)malloc(sz + 1u);
    if (!buf) {
        (void)close(fd);
        return false;
    }

    size_t got = 0u;
    while (got < sz) {
        ssize_t r = read(fd, buf + got, sz - got);
        if (r < 0) {
            if (errno == EINTR) continue;
            free(buf);
            (void)close(fd);
            return false;
        }
        if (r == 0) break;
        got += (size_t)r;
    }
    (void)close(fd);
    buf[got] = '\0';
    *out_data = buf;
    *out_len = got;
    return true;
}

/* -------------------------------------------------------------------------- */
/* 3. NSJSONSerialization Helpers (NaN/Inf-Safe, Deterministic Sorted Keys)   */
/* -------------------------------------------------------------------------- */

static inline float clean_f(float v) {
    if (!isfinite(v) || v == 0.0f) return 0.0f;
    return v;
}

static inline NSNumber *num_f(float v) {
    return @((double)clean_f(v));
}

static inline NSArray<NSNumber *> *arr_f4(const float v[4]) {
    return @[ num_f(v[0]), num_f(v[1]), num_f(v[2]), num_f(v[3]) ];
}

static inline NSString *uid_str(uint64_t uid) {
    return [NSString stringWithFormat:@"0x%016llx", (unsigned long long)uid];
}

static inline NSString *cstr_ns(const char *s) {
    if (!s || !s[0]) return @"";
    NSString *ns = [NSString stringWithUTF8String:s];
    return ns ? ns : @"";
}

static float get_f(NSDictionary *d, NSString *k, float def) {
    id v = d[k];
    if ([v isKindOfClass:[NSNumber class]]) {
        float f = [(NSNumber *)v floatValue];
        return isfinite(f) ? (f == 0.0f ? 0.0f : f) : def;
    }
    return def;
}

static uint32_t get_u32(NSDictionary *d, NSString *k, uint32_t def) {
    id v = d[k];
    if ([v isKindOfClass:[NSNumber class]]) {
        return [(NSNumber *)v unsignedIntValue];
    }
    return def;
}

static int32_t get_i32(NSDictionary *d, NSString *k, int32_t def) {
    id v = d[k];
    if ([v isKindOfClass:[NSNumber class]]) {
        return [(NSNumber *)v intValue];
    }
    return def;
}

static bool get_bool(NSDictionary *d, NSString *k, bool def) {
    id v = d[k];
    if ([v isKindOfClass:[NSNumber class]]) {
        return [(NSNumber *)v boolValue] != NO;
    }
    return def;
}

static uint64_t get_uid(NSDictionary *d, NSString *k, uint64_t def) {
    id v = d[k];
    if ([v isKindOfClass:[NSString class]]) {
        const char *cs = [(NSString *)v UTF8String];
        if (!cs || !cs[0]) return def;
        char *end = NULL;
        unsigned long long val = strtoull(cs, &end, 0);
        return (end && end != cs) ? (uint64_t)val : def;
    }
    if ([v isKindOfClass:[NSNumber class]]) {
        return (uint64_t)[(NSNumber *)v unsignedLongLongValue];
    }
    return def;
}

static void get_f4(NSDictionary *d, NSString *k, float out[4], const float def[4]) {
    for (int i = 0; i < 4; ++i) out[i] = def[i];
    id v = d[k];
    if ([v isKindOfClass:[NSArray class]]) {
        NSArray *a = (NSArray *)v;
        NSUInteger n = a.count < 4u ? a.count : 4u;
        for (NSUInteger i = 0u; i < n; ++i) {
            if ([a[i] isKindOfClass:[NSNumber class]]) {
                float f = [(NSNumber *)a[i] floatValue];
                out[i] = isfinite(f) ? (f == 0.0f ? 0.0f : f) : def[i];
            }
        }
    }
}

static void get_cstr(NSDictionary *d, NSString *k, char *out, size_t cap) {
    if (!out || cap == 0u) return;
    out[0] = '\0';
    id v = d[k];
    if ([v isKindOfClass:[NSString class]]) {
        const char *cs = [(NSString *)v UTF8String];
        if (cs) {
            size_t n = strlen(cs);
            if (n >= cap) n = cap - 1u;
            memcpy(out, cs, n);
            out[n] = '\0';
        }
    }
}

static void bump_next_uid(EdDocument *doc, uint64_t uid) {
    if (uid >= doc->next_uid) {
        doc->next_uid = uid + 1u;
        if (doc->next_uid == 0u) doc->next_uid = 1u;
    }
}

static bool write_json_dict(const char *path, NSDictionary *dict,
                            bool full_fsync, const char *backup_dir) {
    if (!dict || ![NSJSONSerialization isValidJSONObject:dict]) {
        ed_ui_toast(ED_TOAST_ERR, "Invalid JSON object for %s", path);
        return false;
    }
    NSError *nserr = nil;
    NSJSONWritingOptions opts = NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys;
    NSData *data = [NSJSONSerialization dataWithJSONObject:dict options:opts error:&nserr];
    if (!data) {
        ed_ui_toast(ED_TOAST_ERR, "JSON encode failed: %s",
                    nserr ? nserr.localizedDescription.UTF8String : path);
        return false;
    }
    char err[256] = { 0 };
    if (!ed_persist_write_atomic(path, data.bytes, (size_t)data.length,
                                 full_fsync, backup_dir, err, sizeof(err))) {
        ed_ui_toast(ED_TOAST_ERR, "Save failed: %s", err);
        return false;
    }
    return true;
}

static NSDictionary *read_json_dict(const char *path, bool *out_missing) {
    if (out_missing) *out_missing = false;
    char resolved[1024];
    ed_core_resolve_read_path(path, resolved, sizeof(resolved));
    path = resolved;
    if (!file_exists(path)) {
        if (out_missing) *out_missing = true;
        return nil;
    }
    uint8_t *raw = NULL;
    size_t len = 0u;
    if (!ed_persist_read_file(path, &raw, &len)) return nil;
    NSData *data = [NSData dataWithBytesNoCopy:raw length:len freeWhenDone:YES];
    if (!data) {
        free(raw);
        return nil;
    }
    NSError *nserr = nil;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&nserr];
    if (![obj isKindOfClass:[NSDictionary class]]) {
        ed_ui_toast(ED_TOAST_WARN, "Corrupt JSON: %s", path);
        return nil;
    }
    return (NSDictionary *)obj;
}

/* -------------------------------------------------------------------------- */
/* 4. Domain Serializers                                                      */
/* -------------------------------------------------------------------------- */

static bool save_hmap(const char *path, const EdDocument *doc,
                      bool full_fsync, const char *backup_dir) {
    if (!doc->terrain_delta) return true;
    const size_t n = (size_t)ED_TERR_DIM * (size_t)ED_TERR_DIM;
    const uint32_t data_bytes = (uint32_t)(n * sizeof(float));
    uint8_t *buf = (uint8_t *)malloc(sizeof(EdBinHeader) + data_bytes);
    if (!buf) return false;
    float *dst = (float *)(buf + sizeof(EdBinHeader));
    for (size_t i = 0u; i < n; ++i) {
        dst[i] = clean_f(doc->terrain_delta[i]);
    }
    EdBinHeader hdr = {
        .magic = ED_BHMP_MAGIC,
        .version = ED_BIN_VERSION,
        .dim = ED_TERR_DIM,
        .aux = doc->base_seed,
        .crc32 = ed_persist_crc32(dst, data_bytes),
        .data_bytes = data_bytes,
    };
    memcpy(buf, &hdr, sizeof(hdr));
    char err[256] = { 0 };
    bool ok = ed_persist_write_atomic(path, buf, sizeof(hdr) + data_bytes,
                                      full_fsync, backup_dir, err, sizeof(err));
    free(buf);
    if (!ok) ed_ui_toast(ED_TOAST_ERR, "Save hmap failed: %s", err);
    return ok;
}

static bool load_hmap(const char *path, EdDocument *doc) {
    if (!file_exists(path)) return true;
    uint8_t *raw = NULL;
    size_t len = 0u;
    if (!ed_persist_read_file(path, &raw, &len)) return false;
    const size_t n = (size_t)ED_TERR_DIM * (size_t)ED_TERR_DIM;
    const uint32_t expect_bytes = (uint32_t)(n * sizeof(float));
    if (len != sizeof(EdBinHeader) + expect_bytes) {
        free(raw);
        return false;
    }
    EdBinHeader hdr;
    memcpy(&hdr, raw, sizeof(hdr));
    const uint8_t *payload = raw + sizeof(hdr);
    if (hdr.magic != ED_BHMP_MAGIC || hdr.version != ED_BIN_VERSION ||
        hdr.dim != ED_TERR_DIM || hdr.data_bytes != expect_bytes ||
        ed_persist_crc32(payload, expect_bytes) != hdr.crc32) {
        free(raw);
        ed_ui_toast(ED_TOAST_WARN, "Invalid/corrupt valley.hmap (CRC mismatch)");
        return false;
    }
    if (!doc->terrain_delta) {
        doc->terrain_delta = (float *)malloc(expect_bytes);
        if (!doc->terrain_delta) {
            free(raw);
            return false;
        }
    }
    memcpy(doc->terrain_delta, payload, expect_bytes);
    for (size_t i = 0u; i < n; ++i) {
        doc->terrain_delta[i] = clean_f(doc->terrain_delta[i]);
    }
    free(raw);
    return true;
}

static bool save_splat(const char *path, const EdDocument *doc,
                       bool full_fsync, const char *backup_dir) {
    if (!doc->splat_rgba) return true;
    const uint32_t data_bytes = ED_SPLAT_DIM * ED_SPLAT_DIM * ED_SPLAT_LAYERS * 4u;
    uint8_t *buf = (uint8_t *)malloc(sizeof(EdBinHeader) + data_bytes);
    if (!buf) return false;
    memcpy(buf + sizeof(EdBinHeader), doc->splat_rgba, data_bytes);
    EdBinHeader hdr = {
        .magic = ED_BSPL_MAGIC,
        .version = ED_BIN_VERSION,
        .dim = ED_SPLAT_DIM,
        .aux = ED_SPLAT_LAYERS,
        .crc32 = ed_persist_crc32(doc->splat_rgba, data_bytes),
        .data_bytes = data_bytes,
    };
    memcpy(buf, &hdr, sizeof(hdr));
    char err[256] = { 0 };
    bool ok = ed_persist_write_atomic(path, buf, sizeof(hdr) + data_bytes,
                                      full_fsync, backup_dir, err, sizeof(err));
    free(buf);
    if (!ok) ed_ui_toast(ED_TOAST_ERR, "Save splat failed: %s", err);
    return ok;
}

static bool load_splat(const char *path, EdDocument *doc) {
    if (!file_exists(path)) return true;
    uint8_t *raw = NULL;
    size_t len = 0u;
    if (!ed_persist_read_file(path, &raw, &len)) return false;
    const uint32_t expect_bytes = ED_SPLAT_DIM * ED_SPLAT_DIM * ED_SPLAT_LAYERS * 4u;
    if (len != sizeof(EdBinHeader) + expect_bytes) {
        free(raw);
        return false;
    }
    EdBinHeader hdr;
    memcpy(&hdr, raw, sizeof(hdr));
    const uint8_t *payload = raw + sizeof(hdr);
    if (hdr.magic != ED_BSPL_MAGIC || hdr.version != ED_BIN_VERSION ||
        hdr.dim != ED_SPLAT_DIM || hdr.aux != ED_SPLAT_LAYERS ||
        hdr.data_bytes != expect_bytes ||
        ed_persist_crc32(payload, expect_bytes) != hdr.crc32) {
        free(raw);
        ed_ui_toast(ED_TOAST_WARN, "Invalid/corrupt valley.splat (CRC mismatch)");
        return false;
    }
    if (!doc->splat_rgba) {
        doc->splat_rgba = (uint8_t *)malloc(expect_bytes);
        if (!doc->splat_rgba) {
            free(raw);
            return false;
        }
    }
    memcpy(doc->splat_rgba, payload, expect_bytes);
    free(raw);
    return true;
}

static bool save_level_to(const char *base_dir, const EdDocument *doc,
                          bool full_fsync, const char *backup_dir) {
    @autoreleasepool {
        uint32_t pc = doc->prop_count <= ED_MAX_PROPS ? doc->prop_count : ED_MAX_PROPS;
        NSMutableArray *props = [NSMutableArray arrayWithCapacity:pc];
        for (uint32_t i = 0u; i < pc; ++i) {
            const BowProp *p = &doc->props[i];
            [props addObject:@{
                @"uid": uid_str(doc->prop_uids[i]),
                @"group_uid": uid_str(doc->prop_groups[i]),
                @"x": num_f(p->x), @"y": num_f(p->y), @"z": num_f(p->z),
                @"scale": num_f(p->scale), @"yaw": num_f(p->yaw),
                @"kind": @(p->kind), @"tint": num_f(p->tint), @"radius": num_f(p->radius),
            }];
        }

        uint32_t plc = doc->platform_count <= BOW_MAX_PLATFORMS ? doc->platform_count : BOW_MAX_PLATFORMS;
        NSMutableArray *plats = [NSMutableArray arrayWithCapacity:plc];
        for (uint32_t i = 0u; i < plc; ++i) {
            const BowPlatform *pl = &doc->platforms[i];
            [plats addObject:@{
                @"uid": uid_str(doc->platform_uids[i]),
                @"cx": num_f(pl->cx), @"top_y": num_f(pl->top_y),
                @"cz": num_f(pl->cz), @"base_y": num_f(pl->base_y),
                @"hx": num_f(pl->hx), @"hz": num_f(pl->hz),
                @"deck_thick": num_f(pl->deck_thick), @"kind": @(pl->kind),
                @"launch_vy": num_f(pl->launch_vy),
                @"nudge_x": num_f(pl->nudge_x), @"nudge_z": num_f(pl->nudge_z),
                @"flags": @(pl->flags),
            }];
        }

        uint32_t shc = doc->shrine_count <= ED_MAX_SHRINES ? doc->shrine_count : ED_MAX_SHRINES;
        NSMutableArray *shrines = [NSMutableArray arrayWithCapacity:shc];
        for (uint32_t i = 0u; i < shc; ++i) {
            const BowEdShrine *s = &doc->shrines[i];
            [shrines addObject:@{
                @"uid": uid_str(doc->shrine_uids[i]),
                @"x": num_f(s->x), @"y": num_f(s->y), @"z": num_f(s->z),
                @"yaw": num_f(s->yaw), @"radius": num_f(s->radius),
                @"param0": num_f(s->param0), @"kind": @(s->kind), @"flags": @(s->flags),
            }];
        }

        uint32_t spc = doc->spawner_count <= ED_MAX_SPAWNERS ? doc->spawner_count : ED_MAX_SPAWNERS;
        NSMutableArray *spawners = [NSMutableArray arrayWithCapacity:spc];
        for (uint32_t i = 0u; i < spc; ++i) {
            const EdSpawner *sp = &doc->spawners[i];
            [spawners addObject:@{
                @"uid": uid_str(sp->uid),
                @"pos_r": arr_f4(sp->pos_r),
                @"arch_mask": @(sp->arch_mask),
                @"count": @(sp->count),
                @"interval_s": num_f(sp->interval_s),
                @"flags": @(sp->flags),
            }];
        }

        uint32_t gc = doc->group_count <= ED_MAX_GROUPS ? doc->group_count : ED_MAX_GROUPS;
        NSMutableArray *groups = [NSMutableArray arrayWithCapacity:gc];
        for (uint32_t i = 0u; i < gc; ++i) {
            const EdGroup *g = &doc->groups[i];
            [groups addObject:@{
                @"uid": uid_str(g->uid),
                @"parent_uid": uid_str(g->parent_uid),
                @"name": cstr_ns(g->name),
                @"depth": @(g->depth),
                @"collapsed": @(g->collapsed != 0u),
                @"hidden": @(g->hidden != 0u),
                @"locked": @(g->locked != 0u),
            }];
        }

        uint32_t scc = doc->scatter_count <= ED_MAX_SCATTER ? doc->scatter_count : ED_MAX_SCATTER;
        NSMutableArray *scatter = [NSMutableArray arrayWithCapacity:scc];
        for (uint32_t i = 0u; i < scc; ++i) {
            const EdScatterInstGpu *sc = &doc->scatter[i];
            [scatter addObject:@{
                @"pos_scale": arr_f4(sc->pos_scale),
                @"yaw_rad": num_f(sc->yaw_rad),
                @"tilt_x": num_f(sc->tilt_x),
                @"tilt_z": num_f(sc->tilt_z),
                @"kind_tint": @(sc->kind_tint),
            }];
        }

        NSMutableDictionary *root = [@{
            @"schema": @(1),
            @"base_seed": @(doc->base_seed),
            @"next_uid": uid_str(doc->next_uid),
            @"props": props,
            @"platforms": plats,
            @"shrines": shrines,
            @"spawners": spawners,
            @"groups": groups,
            @"scatter": scatter,
        } mutableCopy];
        if (doc->terrain_delta) root[@"hmap_file"] = @"valley.hmap";
        if (doc->splat_rgba)    root[@"splat_file"] = @"valley.splat";

        char jpath[1024], hpath[1024], spath[1024];
        snprintf(jpath, sizeof(jpath), "%s/levels/valley.json", base_dir);
        snprintf(hpath, sizeof(hpath), "%s/levels/valley.hmap", base_dir);
        snprintf(spath, sizeof(spath), "%s/levels/valley.splat", base_dir);

        bool ok = write_json_dict(jpath, root, full_fsync, backup_dir);
        if (ok && doc->terrain_delta) ok = save_hmap(hpath, doc, full_fsync, backup_dir);
        if (ok && doc->splat_rgba)    ok = save_splat(spath, doc, full_fsync, backup_dir);
        return ok;
    }
}

static bool load_level_from(EdHostBridge *host, const char *base_dir, EdDocument *doc) {
    @autoreleasepool {
        char jpath[1024], hpath[1024], spath[1024];
        snprintf(jpath, sizeof(jpath), "%s/levels/valley.json", base_dir);
        snprintf(hpath, sizeof(hpath), "%s/levels/valley.hmap", base_dir);
        snprintf(spath, sizeof(spath), "%s/levels/valley.splat", base_dir);

        bool missing = false;
        NSDictionary *root = read_json_dict(jpath, &missing);
        if (missing) return true;
        if (!root) return false;

        doc->base_seed = get_u32(root, @"base_seed", doc->base_seed);
        uint64_t nuid = get_uid(root, @"next_uid", doc->next_uid);
        if (nuid > doc->next_uid) doc->next_uid = nuid;

        if ([root[@"props"] isKindOfClass:[NSArray class]]) {
            NSArray *a = root[@"props"];
            uint32_t cnt = 0u;
            for (id item in a) {
                if (cnt >= ED_MAX_PROPS) break;
                if (![item isKindOfClass:[NSDictionary class]]) continue;
                NSDictionary *d = item;
                BowProp *p = &doc->props[cnt];
                p->x = get_f(d, @"x", 0.0f);
                p->y = get_f(d, @"y", 0.0f);
                p->z = get_f(d, @"z", 0.0f);
                p->scale = get_f(d, @"scale", 1.0f);
                p->yaw = get_f(d, @"yaw", 0.0f);
                p->kind = get_u32(d, @"kind", 0u);
                p->tint = get_f(d, @"tint", 1.0f);
                p->radius = get_f(d, @"radius", 1.0f);
                uint64_t u = get_uid(d, @"uid", 0u);
                if (u == 0u) u = ed_uid_alloc(doc);
                bump_next_uid(doc, u);
                doc->prop_uids[cnt] = u;
                doc->prop_groups[cnt] = get_uid(d, @"group_uid", 0u);
                cnt++;
            }
            doc->prop_count = cnt;
        }

        if ([root[@"platforms"] isKindOfClass:[NSArray class]]) {
            NSArray *a = root[@"platforms"];
            uint32_t cnt = 0u;
            for (id item in a) {
                if (cnt >= BOW_MAX_PLATFORMS) break;
                if (![item isKindOfClass:[NSDictionary class]]) continue;
                NSDictionary *d = item;
                BowPlatform *pl = &doc->platforms[cnt];
                pl->cx = get_f(d, @"cx", 0.0f);
                pl->top_y = get_f(d, @"top_y", 0.0f);
                pl->cz = get_f(d, @"cz", 0.0f);
                pl->base_y = get_f(d, @"base_y", 0.0f);
                pl->hx = get_f(d, @"hx", 2.0f);
                pl->hz = get_f(d, @"hz", 2.0f);
                pl->deck_thick = get_f(d, @"deck_thick", 0.5f);
                pl->kind = get_u32(d, @"kind", 0u);
                pl->launch_vy = get_f(d, @"launch_vy", 0.0f);
                pl->nudge_x = get_f(d, @"nudge_x", 0.0f);
                pl->nudge_z = get_f(d, @"nudge_z", 0.0f);
                pl->flags = get_u32(d, @"flags", 0u);
                uint64_t u = get_uid(d, @"uid", 0u);
                if (u == 0u) u = ed_uid_alloc(doc);
                bump_next_uid(doc, u);
                doc->platform_uids[cnt] = u;
                cnt++;
            }
            doc->platform_count = cnt;
        }

        if ([root[@"shrines"] isKindOfClass:[NSArray class]]) {
            NSArray *a = root[@"shrines"];
            uint32_t cnt = 0u;
            for (id item in a) {
                if (cnt >= ED_MAX_SHRINES) break;
                if (![item isKindOfClass:[NSDictionary class]]) continue;
                NSDictionary *d = item;
                BowEdShrine *s = &doc->shrines[cnt];
                s->x = get_f(d, @"x", 0.0f);
                s->y = get_f(d, @"y", 0.0f);
                s->z = get_f(d, @"z", 0.0f);
                s->yaw = get_f(d, @"yaw", 0.0f);
                s->radius = get_f(d, @"radius", 3.0f);
                s->param0 = get_f(d, @"param0", 0.0f);
                s->kind = get_u32(d, @"kind", 0u);
                s->flags = get_u32(d, @"flags", 0u);
                uint64_t u = get_uid(d, @"uid", 0u);
                if (u == 0u) u = ed_uid_alloc(doc);
                bump_next_uid(doc, u);
                doc->shrine_uids[cnt] = u;
                cnt++;
            }
            doc->shrine_count = cnt;
        }

        if ([root[@"spawners"] isKindOfClass:[NSArray class]]) {
            NSArray *a = root[@"spawners"];
            const float def_pr[4] = { 0.0f, 0.0f, 0.0f, 4.0f };
            uint32_t cnt = 0u;
            for (id item in a) {
                if (cnt >= ED_MAX_SPAWNERS) break;
                if (![item isKindOfClass:[NSDictionary class]]) continue;
                NSDictionary *d = item;
                EdSpawner *sp = &doc->spawners[cnt];
                uint64_t u = get_uid(d, @"uid", 0u);
                if (u == 0u) u = ed_uid_alloc(doc);
                bump_next_uid(doc, u);
                sp->uid = u;
                get_f4(d, @"pos_r", sp->pos_r, def_pr);
                sp->arch_mask = get_u32(d, @"arch_mask", 1u);
                sp->count = get_u32(d, @"count", 1u);
                sp->interval_s = get_f(d, @"interval_s", 5.0f);
                sp->flags = get_u32(d, @"flags", 0u);
                cnt++;
            }
            doc->spawner_count = cnt;
        }

        if ([root[@"groups"] isKindOfClass:[NSArray class]]) {
            NSArray *a = root[@"groups"];
            uint32_t cnt = 0u;
            for (id item in a) {
                if (cnt >= ED_MAX_GROUPS) break;
                if (![item isKindOfClass:[NSDictionary class]]) continue;
                NSDictionary *d = item;
                EdGroup *g = &doc->groups[cnt];
                memset(g, 0, sizeof(*g));
                uint64_t u = get_uid(d, @"uid", 0u);
                if (u == 0u) u = ed_uid_alloc(doc);
                bump_next_uid(doc, u);
                g->uid = u;
                g->parent_uid = get_uid(d, @"parent_uid", 0u);
                get_cstr(d, @"name", g->name, sizeof(g->name));
                uint32_t dep = get_u32(d, @"depth", 0u);
                g->depth = (uint8_t)(dep > 7u ? 7u : dep);
                g->collapsed = get_bool(d, @"collapsed", false) ? 1u : 0u;
                g->hidden = get_bool(d, @"hidden", false) ? 1u : 0u;
                g->locked = get_bool(d, @"locked", false) ? 1u : 0u;
                cnt++;
            }
            doc->group_count = cnt;
        }

        if ([root[@"scatter"] isKindOfClass:[NSArray class]]) {
            NSArray *a = root[@"scatter"];
            const float def_ps[4] = { 0.0f, 0.0f, 0.0f, 1.0f };
            uint32_t cnt = 0u;
            for (id item in a) {
                if (cnt >= ED_MAX_SCATTER) break;
                if (![item isKindOfClass:[NSDictionary class]]) continue;
                NSDictionary *d = item;
                EdScatterInstGpu *sc = &doc->scatter[cnt];
                get_f4(d, @"pos_scale", sc->pos_scale, def_ps);
                sc->yaw_rad = get_f(d, @"yaw_rad", 0.0f);
                sc->tilt_x = get_f(d, @"tilt_x", 0.0f);
                sc->tilt_z = get_f(d, @"tilt_z", 0.0f);
                sc->kind_tint = get_u32(d, @"kind_tint", 0u);
                cnt++;
            }
            doc->scatter_count = cnt;
        }

        bool ok = load_hmap(hpath, doc);
        ok = load_splat(spath, doc) && ok;

        if (host) {
            if (host->upload_props && [root[@"props"] isKindOfClass:[NSArray class]]) {
                host->upload_props(host->user, doc->props, doc->prop_count);
            }
            if (host->upload_platforms && [root[@"platforms"] isKindOfClass:[NSArray class]]) {
                host->upload_platforms(host->user, doc->platforms, doc->platform_count);
            }
            if (host->upload_scatter && [root[@"scatter"] isKindOfClass:[NSArray class]]) {
                host->upload_scatter(host->user, doc->scatter, doc->scatter_count);
            }
            if (host->upload_splat && doc->splat_rgba) {
                host->upload_splat(host->user, doc->splat_rgba, ED_SPLAT_DIM, ED_SPLAT_LAYERS);
            }
            if (host->mark_terrain_dirty && doc->terrain_delta) {
                host->mark_terrain_dirty(host->user, 0u, 0u,
                                         ED_TERR_TILES_X - 1u, ED_TERR_TILES_Z - 1u, true);
            }
        }
        return ok;
    }
}

static bool save_creatures_to(const char *base_dir, const EdDocument *doc,
                              bool full_fsync, const char *backup_dir) {
    @autoreleasepool {
        NSMutableArray *arches = [NSMutableArray arrayWithCapacity:ED_MAX_ARCHES];
        for (uint32_t i = 0u; i < ED_MAX_ARCHES; ++i) {
            const HordeArchSpec *s = &doc->arch_specs[i];
            const HordeArchVisual *v = &doc->arch_visuals[i];
            [arches addObject:@{
                @"index": @(i),
                @"name": cstr_ns(kArchNames[i]),
                @"present": @((doc->arch_present_mask & (1u << i)) != 0u),
                @"spec": @{
                    @"radius": num_f(s->radius),
                    @"height": num_f(s->height),
                    @"head_y": num_f(s->head_y),
                    @"head_r": num_f(s->head_r),
                    @"speed_min": num_f(s->speed_min),
                    @"speed_max": num_f(s->speed_max),
                    @"hp": @(s->hp),
                    @"crit_mult": num_f(s->crit_mult),
                    @"mass_inv": num_f(s->mass_inv),
                    @"blast_r": num_f(s->blast_r),
                    @"is_flying": @(s->is_flying),
                    @"hgrid_tier": @(s->hgrid_tier),
                    @"score_val": @(s->score_val),
                    @"hover_y": num_f(s->hover_y),
                    @"armor_mult": num_f(s->armor_mult),
                    @"head_part_id": @(s->head_part_id),
                },
                @"visual": @{
                    @"tint_r": num_f(v->tint_r),
                    @"tint_g": num_f(v->tint_g),
                    @"tint_b": num_f(v->tint_b),
                    @"tint_amt": num_f(v->tint_amt),
                    @"emissive_mul": num_f(v->emissive_mul),
                    @"rough_bias": num_f(v->rough_bias),
                    @"rim_mul": num_f(v->rim_mul),
                    @"anim_speed": num_f(v->anim_speed),
                    @"base_scale": num_f(v->base_scale),
                    @"spawn_weight": num_f(v->spawn_weight),
                    @"spawn_cdf": num_f(v->spawn_cdf),
                },
            }];
        }
        NSDictionary *root = @{
            @"schema": @(1),
            @"arch_present_mask": @(doc->arch_present_mask),
            @"archetypes": arches,
        };
        char path[1024];
        snprintf(path, sizeof(path), "%s/creatures/specs.json", base_dir);
        return write_json_dict(path, root, full_fsync, backup_dir);
    }
}

static bool load_creatures_from(EdHostBridge *host, const char *base_dir, EdDocument *doc) {
    @autoreleasepool {
        char path[1024];
        snprintf(path, sizeof(path), "%s/creatures/specs.json", base_dir);
        bool missing = false;
        NSDictionary *root = read_json_dict(path, &missing);
        if (missing) return true;
        if (!root) return false;

        doc->arch_present_mask = get_u32(root, @"arch_present_mask", doc->arch_present_mask);
        if ([root[@"archetypes"] isKindOfClass:[NSArray class]]) {
            NSArray *a = root[@"archetypes"];
            uint32_t fallback_idx = 0u;
            for (id item in a) {
                if (![item isKindOfClass:[NSDictionary class]]) continue;
                NSDictionary *d = item;
                uint32_t idx = get_u32(d, @"index", fallback_idx++);
                if (idx >= ED_MAX_ARCHES) continue;
                if ([d[@"spec"] isKindOfClass:[NSDictionary class]]) {
                    NSDictionary *sd = d[@"spec"];
                    HordeArchSpec *s = &doc->arch_specs[idx];
                    s->radius = get_f(sd, @"radius", s->radius);
                    s->height = get_f(sd, @"height", s->height);
                    s->head_y = get_f(sd, @"head_y", s->head_y);
                    s->head_r = get_f(sd, @"head_r", s->head_r);
                    s->speed_min = get_f(sd, @"speed_min", s->speed_min);
                    s->speed_max = get_f(sd, @"speed_max", s->speed_max);
                    s->hp = get_i32(sd, @"hp", s->hp);
                    s->crit_mult = get_f(sd, @"crit_mult", s->crit_mult);
                    s->mass_inv = get_f(sd, @"mass_inv", s->mass_inv);
                    s->blast_r = get_f(sd, @"blast_r", s->blast_r);
                    s->is_flying = get_u32(sd, @"is_flying", s->is_flying);
                    s->hgrid_tier = get_u32(sd, @"hgrid_tier", s->hgrid_tier);
                    s->score_val = get_u32(sd, @"score_val", s->score_val);
                    s->hover_y = get_f(sd, @"hover_y", s->hover_y);
                    s->armor_mult = get_f(sd, @"armor_mult", s->armor_mult);
                    s->head_part_id = get_u32(sd, @"head_part_id", s->head_part_id);
                }
                if ([d[@"visual"] isKindOfClass:[NSDictionary class]]) {
                    NSDictionary *vd = d[@"visual"];
                    HordeArchVisual *v = &doc->arch_visuals[idx];
                    v->tint_r = get_f(vd, @"tint_r", v->tint_r);
                    v->tint_g = get_f(vd, @"tint_g", v->tint_g);
                    v->tint_b = get_f(vd, @"tint_b", v->tint_b);
                    v->tint_amt = get_f(vd, @"tint_amt", v->tint_amt);
                    v->emissive_mul = get_f(vd, @"emissive_mul", v->emissive_mul);
                    v->rough_bias = get_f(vd, @"rough_bias", v->rough_bias);
                    v->rim_mul = get_f(vd, @"rim_mul", v->rim_mul);
                    v->anim_speed = get_f(vd, @"anim_speed", v->anim_speed);
                    v->base_scale = get_f(vd, @"base_scale", v->base_scale);
                    v->spawn_weight = get_f(vd, @"spawn_weight", v->spawn_weight);
                    v->spawn_cdf = get_f(vd, @"spawn_cdf", v->spawn_cdf);
                    v->pad0 = 0.0f;
                }
            }
        }
        if (host && host->upload_arch_specs) {
            host->upload_arch_specs(host->user, doc->arch_specs, doc->arch_visuals, ED_MAX_ARCHES);
        }
        return true;
    }
}

static bool save_vfx_to(const char *base_dir, const EdDocument *doc,
                        bool full_fsync, const char *backup_dir) {
    @autoreleasepool {
        uint32_t vc = doc->vfx_count <= VFX_MAX_EFFECTS ? doc->vfx_count : VFX_MAX_EFFECTS;
        NSMutableArray *fx = [NSMutableArray arrayWithCapacity:vc];
        for (uint32_t i = 0u; i < vc; ++i) {
            const VfxEffectDesc *e = &doc->vfx_catalog[i];
            [fx addObject:@{
                @"id": @(i),
                @"pool_id": @(e->pool_id), @"shape_kind": @(e->shape_kind),
                @"render_mode": @(e->render_mode), @"flags": @(e->flags),
                @"life_min": num_f(e->life_min), @"life_max": num_f(e->life_max),
                @"speed_min": num_f(e->speed_min), @"speed_max": num_f(e->speed_max),
                @"spread_rad": num_f(e->spread_rad), @"inherit_vel": num_f(e->inherit_vel),
                @"shape_r0": num_f(e->shape_r0), @"shape_r1": num_f(e->shape_r1),
                @"gravity_scale": num_f(e->gravity_scale), @"drag": num_f(e->drag),
                @"buoyancy": num_f(e->buoyancy), @"restitution": num_f(e->restitution),
                @"curl_amp": num_f(e->curl_amp), @"curl_freq": num_f(e->curl_freq),
                @"wind_w": num_f(e->wind_w), @"force_w": num_f(e->force_w),
                @"size_birth": num_f(e->size_birth), @"size_mid": num_f(e->size_mid),
                @"size_death": num_f(e->size_death), @"size_mid_t": num_f(e->size_mid_t),
                @"col0": @(e->col0), @"col1": @(e->col1),
                @"col2": @(e->col2), @"col3": @(e->col3),
                @"emit_birth": num_f(e->emit_birth), @"emit_death": num_f(e->emit_death),
                @"stretch": num_f(e->stretch), @"atlas_child": @(e->atlas_child),
            }];
        }
        NSDictionary *cat = @{
            @"schema": @(1),
            @"vfx_abi_version": @(VFX_ABI_VERSION),
            @"vfx_abi_hash": @(VFX_ABI_HASH),
            @"count": @(vc),
            @"effects": fx,
        };
        char cpath[1024];
        snprintf(cpath, sizeof(cpath), "%s/vfx/catalog.json", base_dir);
        bool ok = write_json_dict(cpath, cat, full_fsync, backup_dir);

        uint32_t mc = doc->mood_count <= ED_MAX_MOODS ? doc->mood_count : ED_MAX_MOODS;
        if (ok && mc > 0u) {
            NSMutableArray *moods = [NSMutableArray arrayWithCapacity:mc];
            for (uint32_t i = 0u; i < mc; ++i) {
                const BowEdMood *m = &doc->moods[i];
                [moods addObject:@{
                    @"name": cstr_ns(doc->mood_names[i]),
                    @"sun_az_rad": num_f(m->sun_az_rad), @"sun_el_rad": num_f(m->sun_el_rad),
                    @"sun_r": num_f(m->sun_r), @"sun_g": num_f(m->sun_g), @"sun_b": num_f(m->sun_b),
                    @"sun_intensity": num_f(m->sun_intensity),
                    @"turbidity": num_f(m->turbidity), @"cloud_cover": num_f(m->cloud_cover),
                    @"zenith_r": num_f(m->zenith_r), @"zenith_g": num_f(m->zenith_g),
                    @"zenith_b": num_f(m->zenith_b), @"star_vis": num_f(m->star_vis),
                    @"horizon_r": num_f(m->horizon_r), @"horizon_g": num_f(m->horizon_g),
                    @"horizon_b": num_f(m->horizon_b), @"venus_str": num_f(m->venus_str),
                    @"fog_r": num_f(m->fog_r), @"fog_g": num_f(m->fog_g), @"fog_b": num_f(m->fog_b),
                    @"fog_density": num_f(m->fog_density),
                    @"fog_height_falloff": num_f(m->fog_height_falloff),
                    @"vol_scatter": num_f(m->vol_scatter), @"gtao_str": num_f(m->gtao_str),
                    @"water_tint": num_f(m->water_tint), @"exposure_ev": num_f(m->exposure_ev),
                    @"bloom_str": num_f(m->bloom_str),
                    @"wind_speed": num_f(m->wind_speed), @"wind_gust": num_f(m->wind_gust),
                }];
            }
            NSDictionary *mroot = @{
                @"schema": @(1),
                @"active_mood": @(doc->active_mood < mc ? doc->active_mood : 0u),
                @"moods": moods,
            };
            char mpath[1024];
            snprintf(mpath, sizeof(mpath), "%s/moods.json", base_dir);
            ok = write_json_dict(mpath, mroot, full_fsync, backup_dir);
        }
        return ok;
    }
}

static bool load_vfx_from(EdHostBridge *host, const char *base_dir, EdDocument *doc) {
    @autoreleasepool {
        bool ok = true;
        char cpath[1024];
        snprintf(cpath, sizeof(cpath), "%s/vfx/catalog.json", base_dir);
        bool missing = false;
        NSDictionary *cat = read_json_dict(cpath, &missing);
        if (!missing) {
            if (!cat) {
                ok = false;
            } else {
                uint32_t abi_hash = get_u32(cat, @"vfx_abi_hash", 0u);
                if (abi_hash != VFX_ABI_HASH) {
                    ed_ui_toast(ED_TOAST_WARN, "Skipped vfx/catalog.json (ABI hash mismatch)");
                    ok = false;
                } else if ([cat[@"effects"] isKindOfClass:[NSArray class]]) {
                    NSArray *a = cat[@"effects"];
                    uint32_t max_id = 0u;
                    uint32_t seq = 0u;
                    for (id item in a) {
                        if (![item isKindOfClass:[NSDictionary class]]) continue;
                        NSDictionary *d = item;
                        uint32_t idx = get_u32(d, @"id", seq++);
                        if (idx >= VFX_MAX_EFFECTS) continue;
                        VfxEffectDesc *e = &doc->vfx_catalog[idx];
                        e->pool_id = get_u32(d, @"pool_id", 0u);
                        e->shape_kind = get_u32(d, @"shape_kind", 0u);
                        e->render_mode = get_u32(d, @"render_mode", 0u);
                        e->flags = get_u32(d, @"flags", 0u);
                        e->life_min = get_f(d, @"life_min", 0.5f);
                        e->life_max = get_f(d, @"life_max", 1.0f);
                        e->speed_min = get_f(d, @"speed_min", 0.0f);
                        e->speed_max = get_f(d, @"speed_max", 1.0f);
                        e->spread_rad = get_f(d, @"spread_rad", 0.0f);
                        e->inherit_vel = get_f(d, @"inherit_vel", 0.0f);
                        e->shape_r0 = get_f(d, @"shape_r0", 0.0f);
                        e->shape_r1 = get_f(d, @"shape_r1", 0.0f);
                        e->gravity_scale = get_f(d, @"gravity_scale", 0.0f);
                        e->drag = get_f(d, @"drag", 0.0f);
                        e->buoyancy = get_f(d, @"buoyancy", 0.0f);
                        e->restitution = get_f(d, @"restitution", 0.0f);
                        e->curl_amp = get_f(d, @"curl_amp", 0.0f);
                        e->curl_freq = get_f(d, @"curl_freq", 0.0f);
                        e->wind_w = get_f(d, @"wind_w", 0.0f);
                        e->force_w = get_f(d, @"force_w", 0.0f);
                        e->size_birth = get_f(d, @"size_birth", 0.1f);
                        e->size_mid = get_f(d, @"size_mid", 0.1f);
                        e->size_death = get_f(d, @"size_death", 0.0f);
                        e->size_mid_t = get_f(d, @"size_mid_t", 0.5f);
                        e->col0 = get_u32(d, @"col0", 0xFFFFFFFFu);
                        e->col1 = get_u32(d, @"col1", 0xFFFFFFFFu);
                        e->col2 = get_u32(d, @"col2", 0xFFFFFFFFu);
                        e->col3 = get_u32(d, @"col3", 0x00FFFFFFu);
                        e->emit_birth = get_f(d, @"emit_birth", 0.0f);
                        e->emit_death = get_f(d, @"emit_death", 0.0f);
                        e->stretch = get_f(d, @"stretch", 0.0f);
                        e->atlas_child = get_u32(d, @"atlas_child", 0u);
                        if (idx + 1u > max_id) max_id = idx + 1u;
                    }
                    uint32_t declared = get_u32(cat, @"count", max_id);
                    if (declared > VFX_MAX_EFFECTS) declared = VFX_MAX_EFFECTS;
                    doc->vfx_count = declared > max_id ? declared : max_id;
                    if (host && host->upload_vfx_catalog) {
                        host->upload_vfx_catalog(host->user, doc->vfx_catalog, doc->vfx_count);
                    }
                }
            }
        }

        char mpath[1024];
        snprintf(mpath, sizeof(mpath), "%s/moods.json", base_dir);
        bool m_missing = false;
        NSDictionary *mroot = read_json_dict(mpath, &m_missing);
        if (!m_missing) {
            if (!mroot) {
                ok = false;
            } else if ([mroot[@"moods"] isKindOfClass:[NSArray class]]) {
                NSArray *a = mroot[@"moods"];
                uint32_t cnt = 0u;
                for (id item in a) {
                    if (cnt >= ED_MAX_MOODS) break;
                    if (![item isKindOfClass:[NSDictionary class]]) continue;
                    NSDictionary *d = item;
                    get_cstr(d, @"name", doc->mood_names[cnt], sizeof(doc->mood_names[cnt]));
                    BowEdMood *m = &doc->moods[cnt];
                    m->sun_az_rad = get_f(d, @"sun_az_rad", 0.0f);
                    m->sun_el_rad = get_f(d, @"sun_el_rad", 0.4f);
                    m->sun_r = get_f(d, @"sun_r", 1.0f);
                    m->sun_g = get_f(d, @"sun_g", 0.9f);
                    m->sun_b = get_f(d, @"sun_b", 0.75f);
                    m->sun_intensity = get_f(d, @"sun_intensity", 3.0f);
                    m->turbidity = get_f(d, @"turbidity", 2.5f);
                    m->cloud_cover = get_f(d, @"cloud_cover", 0.3f);
                    m->zenith_r = get_f(d, @"zenith_r", 0.15f);
                    m->zenith_g = get_f(d, @"zenith_g", 0.3f);
                    m->zenith_b = get_f(d, @"zenith_b", 0.65f);
                    m->star_vis = get_f(d, @"star_vis", 0.0f);
                    m->horizon_r = get_f(d, @"horizon_r", 0.85f);
                    m->horizon_g = get_f(d, @"horizon_g", 0.65f);
                    m->horizon_b = get_f(d, @"horizon_b", 0.45f);
                    m->venus_str = get_f(d, @"venus_str", 0.0f);
                    m->fog_r = get_f(d, @"fog_r", 0.7f);
                    m->fog_g = get_f(d, @"fog_g", 0.6f);
                    m->fog_b = get_f(d, @"fog_b", 0.5f);
                    m->fog_density = get_f(d, @"fog_density", 0.002f);
                    m->fog_height_falloff = get_f(d, @"fog_height_falloff", 0.05f);
                    m->vol_scatter = get_f(d, @"vol_scatter", 0.2f);
                    m->gtao_str = get_f(d, @"gtao_str", 1.0f);
                    m->water_tint = get_f(d, @"water_tint", 0.5f);
                    m->exposure_ev = get_f(d, @"exposure_ev", 0.0f);
                    m->bloom_str = get_f(d, @"bloom_str", 0.15f);
                    m->wind_speed = get_f(d, @"wind_speed", 1.0f);
                    m->wind_gust = get_f(d, @"wind_gust", 0.3f);
                    cnt++;
                }
                doc->mood_count = cnt;
                uint32_t act = get_u32(mroot, @"active_mood", 0u);
                doc->active_mood = (cnt > 0u && act < cnt) ? act : 0u;
                if (cnt > 0u && host && host->apply_mood) {
                    host->apply_mood(host->user, &doc->moods[doc->active_mood]);
                }
            }
        }
        return ok;
    }
}

static bool save_story_to(const EdHostBridge *host, const char *base_dir,
                          const EdDocument *doc, bool full_fsync, const char *backup_dir) {
    @autoreleasepool {
        const EdCamSeq *cs = &doc->camseq;
        uint32_t kc = cs->key_count <= ED_MAX_CAMSEQ_KEYS ? cs->key_count : ED_MAX_CAMSEQ_KEYS;
        NSMutableArray *keys = [NSMutableArray arrayWithCapacity:kc];
        for (uint32_t i = 0u; i < kc; ++i) {
            const EdCamSeqKey *k = &cs->keys[i];
            [keys addObject:@{
                @"time_s": num_f(k->time_s),
                @"fov_deg": num_f(k->fov_deg),
                @"roll_deg": num_f(k->roll_deg),
                @"ease": @(k->ease),
                @"pos": arr_f4(k->pos),
                @"rot_q": arr_f4(k->rot_q),
            }];
        }

        NSMutableDictionary *root = [@{
            @"schema": @(1),
            @"camseq": @{
                @"name": cstr_ns(cs->name),
                @"duration_s": num_f(cs->duration_s),
                @"fps": num_f(cs->fps > 0.0f ? cs->fps : 60.0f),
                @"loop": @(cs->loop),
                @"keys": keys,
            },
        } mutableCopy];

        if (host) {
            if (host->story.get_act) {
                uint32_t ch = 0u, ac = 0u;
                uint32_t act = host->story.get_act(host->story.user, &ch, &ac);
                root[@"act"] = @(act);
                root[@"chapter"] = @(ch);
            }
            if (host->story.get_shrine_mask) {
                root[@"shrine_lit_mask"] = @(host->story.get_shrine_mask(host->story.user));
            }
            if (host->story.get_relic_mask) {
                uint32_t total = 0u;
                root[@"relic_found_mask"] = @(host->story.get_relic_mask(host->story.user, &total));
            }
        }

        char path[1024];
        snprintf(path, sizeof(path), "%s/story/campaign.json", base_dir);
        return write_json_dict(path, root, full_fsync, backup_dir);
    }
}

static bool load_story_from(EdHostBridge *host, const char *base_dir, EdDocument *doc) {
    @autoreleasepool {
        char path[1024];
        snprintf(path, sizeof(path), "%s/story/campaign.json", base_dir);
        bool missing = false;
        NSDictionary *root = read_json_dict(path, &missing);
        if (missing) return true;
        if (!root) return false;

        if ([root[@"camseq"] isKindOfClass:[NSDictionary class]]) {
            NSDictionary *cd = root[@"camseq"];
            EdCamSeq *cs = &doc->camseq;
            get_cstr(cd, @"name", cs->name, sizeof(cs->name));
            cs->duration_s = get_f(cd, @"duration_s", 0.0f);
            cs->fps = get_f(cd, @"fps", 60.0f);
            if (cs->fps <= 0.0f) cs->fps = 60.0f;
            cs->loop = get_bool(cd, @"loop", false);
            cs->playing = false;
            cs->playhead_s = 0.0f;
            if ([cd[@"keys"] isKindOfClass:[NSArray class]]) {
                NSArray *a = cd[@"keys"];
                const float def_p[4] = { 0.0f, 0.0f, 0.0f, 1.0f };
                const float def_q[4] = { 0.0f, 0.0f, 0.0f, 1.0f };
                uint32_t cnt = 0u;
                for (id item in a) {
                    if (cnt >= ED_MAX_CAMSEQ_KEYS) break;
                    if (![item isKindOfClass:[NSDictionary class]]) continue;
                    NSDictionary *kd = item;
                    EdCamSeqKey *k = &cs->keys[cnt];
                    k->time_s = get_f(kd, @"time_s", 0.0f);
                    k->fov_deg = get_f(kd, @"fov_deg", 60.0f);
                    k->roll_deg = get_f(kd, @"roll_deg", 0.0f);
                    k->ease = get_u32(kd, @"ease", 0u);
                    get_f4(kd, @"pos", k->pos, def_p);
                    get_f4(kd, @"rot_q", k->rot_q, def_q);
                    cnt++;
                }
                cs->key_count = cnt;
            }
        }

        if (host) {
            if (host->story.set_act && root[@"act"]) {
                host->story.set_act(host->story.user,
                                    get_u32(root, @"act", 0u),
                                    get_u32(root, @"chapter", 0u));
            }
            if (host->story.set_shrine_lit && root[@"shrine_lit_mask"]) {
                uint32_t sm = get_u32(root, @"shrine_lit_mask", 0u);
                for (uint32_t i = 0u; i < ED_MAX_SHRINES; ++i) {
                    host->story.set_shrine_lit(host->story.user, i, (sm & (1u << i)) != 0u);
                }
            }
            if (host->story.set_relic_found && root[@"relic_found_mask"]) {
                uint32_t rm = get_u32(root, @"relic_found_mask", 0u);
                for (uint32_t i = 0u; i < ED_MAX_RELICS; ++i) {
                    host->story.set_relic_found(host->story.user, i, (rm & (1u << i)) != 0u);
                }
            }
        }
        return true;
    }
}

static bool load_domain_from(EdHostBridge *host, const char *assets_dir,
                             EdDocument *doc, EdDomain dom) {
    switch (dom) {
        case ED_DOM_LEVEL:    return load_level_from(host, assets_dir, doc);
        case ED_DOM_CREATURE: return load_creatures_from(host, assets_dir, doc);
        case ED_DOM_VFX:      return load_vfx_from(host, assets_dir, doc);
        case ED_DOM_STORY:    return load_story_from(host, assets_dir, doc);
        case ED_DOM_RIG:
        case ED_DOM_COUNT:    return true;
    }
    return true;
}

/* -------------------------------------------------------------------------- */
/* 5. Public Domain Save / Load / Autosave / Watch API                        */
/* -------------------------------------------------------------------------- */

bool ed_persist_save_domain(EdHostBridge *host, EdDocument *doc, EdDomain dom, bool full_fsync) {
    if (!doc && dom != ED_DOM_RIG) return false;
    char assets_dir[768], build_dir[768], backup_dir[900];
    if (!resolve_assets_dir(host, assets_dir, sizeof(assets_dir))) return false;
    if (!resolve_build_dir(host, build_dir, sizeof(build_dir))) return false;
    snprintf(backup_dir, sizeof(backup_dir), "%s/.backups", build_dir);
    ed_core_resolve_write_path(assets_dir, assets_dir, sizeof(assets_dir));
    ed_core_resolve_write_path(backup_dir, backup_dir, sizeof(backup_dir));

    bool ok = false;
    switch (dom) {
        case ED_DOM_LEVEL:
            ok = save_level_to(assets_dir, doc, full_fsync, backup_dir);
            break;
        case ED_DOM_CREATURE:
            ok = save_creatures_to(assets_dir, doc, full_fsync, backup_dir);
            break;
        case ED_DOM_RIG:
            ok = ed_ws_anim_save(host, full_fsync);
            break;
        case ED_DOM_VFX:
            ok = save_vfx_to(assets_dir, doc, full_fsync, backup_dir);
            break;
        case ED_DOM_STORY:
            ok = save_story_to(host, assets_dir, doc, full_fsync, backup_dir);
            break;
        case ED_DOM_COUNT:
            return false;
    }
    if (ok) {
        ed_undo_mark_saved(dom);
    }
    return ok;
}

bool ed_persist_save_all(EdHostBridge *host, EdDocument *doc, bool full_fsync) {
    if (!doc) return false;
    bool ok = true;
    ok = ed_persist_save_domain(host, doc, ED_DOM_LEVEL, full_fsync) && ok;
    ok = ed_persist_save_domain(host, doc, ED_DOM_CREATURE, full_fsync) && ok;
    ok = ed_persist_save_domain(host, doc, ED_DOM_VFX, full_fsync) && ok;
    ok = ed_persist_save_domain(host, doc, ED_DOM_STORY, full_fsync) && ok;
    if (ed_undo_is_dirty(ED_DOM_RIG)) {
        ok = ed_persist_save_domain(host, doc, ED_DOM_RIG, full_fsync) && ok;
    }
    return ok;
}

bool ed_persist_load_all(EdHostBridge *host, EdDocument *doc) {
    if (!doc) return false;
    char assets_dir[768];
    if (!resolve_assets_dir(host, assets_dir, sizeof(assets_dir))) return false;
    bool ok = true;
    ok = load_level_from(host, assets_dir, doc) && ok;
    ok = load_creatures_from(host, assets_dir, doc) && ok;
    ok = load_vfx_from(host, assets_dir, doc) && ok;
    ok = load_story_from(host, assets_dir, doc) && ok;
    return ok;
}

bool ed_persist_autosave(EdHostBridge *host, const EdDocument *doc) {
    if (!doc) return false;
    char build_dir[768], auto_dir[900];
    if (!resolve_build_dir(host, build_dir, sizeof(build_dir))) return false;
    snprintf(auto_dir, sizeof(auto_dir), "%s/.autosave", build_dir);
    ed_core_resolve_write_path(auto_dir, auto_dir, sizeof(auto_dir));

    /* Autosave uses F_BARRIERFSYNC (full_fsync=false), no backup rotation,
     * and intentionally leaves saved_seq dirty dots untouched. */
    bool ok = true;
    ok = save_level_to(auto_dir, doc, false, NULL) && ok;
    ok = save_creatures_to(auto_dir, doc, false, NULL) && ok;
    ok = save_vfx_to(auto_dir, doc, false, NULL) && ok;
    ok = save_story_to(host, auto_dir, doc, false, NULL) && ok;
    return ok;
}

static void on_force_reload_domain(void *user, uint32_t arg) {
    (void)user;
    if (!g_watch_doc || arg >= (uint32_t)ED_DOM_COUNT) return;
    char assets_dir[768];
    if (!resolve_assets_dir(g_watch_host, assets_dir, sizeof(assets_dir))) return;
    EdDomain dom = (EdDomain)arg;
    if (load_domain_from(g_watch_host, assets_dir, g_watch_doc, dom)) {
        ed_undo_mark_saved(dom);
        ed_ui_toast(ED_TOAST_OK, "Reloaded external changes");
    }
}

uint32_t ed_persist_poll_watch(EdHostBridge *host, EdDocument *doc, double now_s) {
    if (!doc) return 0u;
    g_watch_host = host;
    g_watch_doc = doc;

    const double poll_s = (double)ED_WATCH_POLL_MS * 0.001;
    const double quiet_s = (double)ED_WATCH_QUIET_MS * 0.001;
    if (now_s - g_last_poll_s < poll_s && now_s >= g_last_poll_s) {
        return 0u;
    }
    g_last_poll_s = now_s;

    char assets_dir[768];
    if (!resolve_assets_dir(host, assets_dir, sizeof(assets_dir))) return 0u;

    uint32_t reloaded_mask = 0u;
    for (uint32_t i = 0u; i < ED_WATCH_FILE_COUNT; ++i) {
        EdWatchEntry *w = &g_watch[i];
        char path[1024];
        snprintf(path, sizeof(path), "%s/%s", assets_dir, w->rel_path);

        struct stat st;
        bool exists = (stat(path, &st) == 0 && S_ISREG(st.st_mode));
        uint64_t ino = exists ? (uint64_t)st.st_ino : 0u;
        uint64_t mt = exists ? stat_mtime_ns(&st) : 0u;
        uint64_t sz = exists ? (uint64_t)st.st_size : 0u;

        if (!w->initialized) {
            w->initialized = true;
            w->exists = exists;
            w->ino = ino;
            w->mtime_ns = mt;
            w->size = sz;
            w->pending = false;
            if (exists) {
                uint8_t *raw = NULL;
                size_t rlen = 0u;
                if (ed_persist_read_file(path, &raw, &rlen)) {
                    w->content_hash = ed_persist_fnv1a64(raw, rlen);
                    free(raw);
                }
            }
            continue;
        }

        if (!exists) {
            w->exists = false;
            w->pending = false;
            continue;
        }

        bool changed = (!w->exists || ino != w->ino || mt != w->mtime_ns || sz != w->size);
        if (!changed) {
            w->pending = false;
            continue;
        }

        if (!w->pending || ino != w->pend_ino || mt != w->pend_mtime_ns || sz != w->pend_size) {
            w->pending = true;
            w->pend_ino = ino;
            w->pend_mtime_ns = mt;
            w->pend_size = sz;
            w->change_time_s = now_s;
            continue;
        }

        if (now_s - w->change_time_s < quiet_s) {
            continue;
        }

        /* Quiet window elapsed: verify FNV-1a content hash. */
        w->pending = false;
        uint8_t *raw = NULL;
        size_t rlen = 0u;
        if (!ed_persist_read_file(path, &raw, &rlen)) continue;
        uint64_t h = ed_persist_fnv1a64(raw, rlen);
        free(raw);

        bool same_hash = (w->exists && h == w->content_hash);
        bool self_w = is_self_write(path, ino, mt, h);

        w->exists = true;
        w->ino = ino;
        w->mtime_ns = mt;
        w->size = sz;
        w->content_hash = h;

        if (same_hash || self_w) continue;

        if (!ed_undo_is_dirty(w->domain)) {
            if (load_domain_from(host, assets_dir, doc, w->domain)) {
                reloaded_mask |= (1u << (uint32_t)w->domain);
                ed_ui_toast(ED_TOAST_INFO, "Reloaded %s", w->rel_path);
            }
        } else {
            char msg[160];
            snprintf(msg, sizeof(msg), "External edit: %s (unsaved local changes)", w->rel_path);
            ed_ui_toast_action(ED_TOAST_WARN, msg, "Reload",
                               on_force_reload_domain, NULL, (uint32_t)w->domain);
        }
    }
    return reloaded_mask;
}

/* -------------------------------------------------------------------------- */
/* 6. Editor Layout Persistence (ed_layout.json)                              */
/* -------------------------------------------------------------------------- */

bool ed_persist_save_layout(const EdHostBridge *host,
                            EdWorkspace active_ws,
                            EdPerfMode perf_mode,
                            const EdDockState docks[ED_WS_COUNT],
                            const EdCam *cam,
                            bool keep_pie_changes) {
    if (!docks) return false;
    @autoreleasepool {
        char build_dir[768], path[1024];
        if (ed_core_in_app_bundle()) {
            ed_core_resolve_write_path("ed_layout.json", path, sizeof(path));
        } else {
            if (!resolve_build_dir(host, build_dir, sizeof(build_dir))) return false;
            snprintf(path, sizeof(path), "%s/ed_layout.json", build_dir);
        }

        NSMutableArray *da = [NSMutableArray arrayWithCapacity:ED_WS_COUNT];
        for (uint32_t i = 0u; i < ED_WS_COUNT; ++i) {
            const EdDockState *d = &docks[i];
            [da addObject:@{
                @"left_w": num_f(d->left_w),
                @"right_w": num_f(d->right_w),
                @"bottom_h": num_f(d->bottom_h),
                @"left_open": @(d->left_open),
                @"right_open": @(d->right_open),
                @"bottom_open": @(d->bottom_open),
                @"has_bottom": @(d->has_bottom),
                @"collapsed_all": @(d->collapsed_all),
            }];
        }

        NSMutableDictionary *root = [@{
            @"schema": @(1),
            @"active_ws": @((uint32_t)active_ws),
            @"perf_mode": @((uint32_t)perf_mode),
            @"keep_pie_changes": @(keep_pie_changes),
            @"docks": da,
        } mutableCopy];

        if (cam) {
            root[@"cam"] = @{
                @"pos": arr_f4(cam->pos),
                @"pivot": arr_f4(cam->pivot),
                @"yaw": num_f(cam->yaw),
                @"pitch": num_f(cam->pitch),
                @"fov_deg": num_f(cam->fov_deg),
                @"fly_speed": num_f(cam->fly_speed),
            };
        }
        return write_json_dict(path, root, false, NULL);
    }
}

bool ed_persist_load_layout(const EdHostBridge *host,
                            EdWorkspace *out_ws,
                            EdPerfMode *out_perf,
                            EdDockState docks[ED_WS_COUNT],
                            EdCam *out_cam,
                            bool *out_keep_pie) {
    @autoreleasepool {
        char build_dir[768], path[1024];
        if (ed_core_in_app_bundle()) {
            ed_core_resolve_read_path("ed_layout.json", path, sizeof(path));
        } else {
            if (!resolve_build_dir(host, build_dir, sizeof(build_dir))) return false;
            snprintf(path, sizeof(path), "%s/ed_layout.json", build_dir);
        }

        bool missing = false;
        NSDictionary *root = read_json_dict(path, &missing);
        if (missing) return false;
        if (!root) return false;

        if (out_ws) {
            uint32_t w = get_u32(root, @"active_ws", (uint32_t)*out_ws);
            if (w < ED_WS_COUNT) *out_ws = (EdWorkspace)w;
        }
        if (out_perf) {
            uint32_t p = get_u32(root, @"perf_mode", (uint32_t)*out_perf);
            if (p <= (uint32_t)ED_PERF_FULL) *out_perf = (EdPerfMode)p;
        }
        if (out_keep_pie) {
            *out_keep_pie = get_bool(root, @"keep_pie_changes", *out_keep_pie);
        }
        if (docks && [root[@"docks"] isKindOfClass:[NSArray class]]) {
            NSArray *da = root[@"docks"];
            NSUInteger n = da.count < ED_WS_COUNT ? da.count : ED_WS_COUNT;
            for (NSUInteger i = 0u; i < n; ++i) {
                if (![da[i] isKindOfClass:[NSDictionary class]]) continue;
                NSDictionary *dd = da[i];
                EdDockState *d = &docks[i];
                float lw = get_f(dd, @"left_w", d->left_w);
                float rw = get_f(dd, @"right_w", d->right_w);
                float bh = get_f(dd, @"bottom_h", d->bottom_h);
                if (lw >= ED_UI_LEFT_MIN_W && lw <= ED_UI_LEFT_MAX_W) d->left_w = lw;
                if (rw >= ED_UI_RIGHT_MIN_W && rw <= ED_UI_RIGHT_MAX_W) d->right_w = rw;
                if (bh >= ED_UI_BOTTOM_MIN_H && bh <= ED_UI_BOTTOM_MAX_H) d->bottom_h = bh;
                d->left_open = get_bool(dd, @"left_open", d->left_open);
                d->right_open = get_bool(dd, @"right_open", d->right_open);
                d->bottom_open = get_bool(dd, @"bottom_open", d->bottom_open);
                d->collapsed_all = get_bool(dd, @"collapsed_all", d->collapsed_all);
            }
        }
        if (out_cam && [root[@"cam"] isKindOfClass:[NSDictionary class]]) {
            NSDictionary *cd = root[@"cam"];
            get_f4(cd, @"pos", out_cam->pos, out_cam->pos);
            get_f4(cd, @"pivot", out_cam->pivot, out_cam->pivot);
            out_cam->yaw = get_f(cd, @"yaw", out_cam->yaw);
            out_cam->pitch = get_f(cd, @"pitch", out_cam->pitch);
            float fov = get_f(cd, @"fov_deg", out_cam->fov_deg);
            if (fov >= 20.0f && fov <= 120.0f) out_cam->fov_deg = fov;
            float spd = get_f(cd, @"fly_speed", out_cam->fly_speed);
            if (spd >= 0.5f && spd <= 200.0f) out_cam->fly_speed = spd;
        }
        return true;
    }
}
