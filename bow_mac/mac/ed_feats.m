/*
 * SUNSTRING — 12 Feats (Achievements) & Lifetime Run-Stats Ledger (`ed_feats.m`)
 *
 * Dark-obsidian & antique-gold folio + queued 3.8 s golden-hour unlock toast.
 * Printable ASCII labels + crisp SDF vector medallions (missing_glyphs == 0).
 * Compiles cleanly under:
 *   clang -std=c23 -fobjc-arc -O3 -Wall -Wextra -Werror -I bow_mac/mac -c
 */

#import <Foundation/Foundation.h>

#include "ed_feats.h"

#include <errno.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

/* -------------------------------------------------------------------------- */
/* 1. Dark-Obsidian & Antique-Gold Palette (0xAARRGGBB)                       */
/* -------------------------------------------------------------------------- */

#define FT_COL_VOID         0xFF09070Bu
#define FT_COL_OBSIDIAN     0xFF0D0B10u
#define FT_COL_PANEL        0xFF131017u
#define FT_COL_CARD         0xFF17131Cu
#define FT_COL_CARD_ON      0xFF1E181Fu
#define FT_COL_CARD_HOV     0xFF241D25u
#define FT_COL_HEADER_BG    0xFF110E14u

#define FT_COL_GOLD_BRIGHT  0xFFF5C96Bu
#define FT_COL_GOLD         0xFFD4A24Cu
#define FT_COL_GOLD_DIM     0xFF8C6B32u
#define FT_COL_GOLD_LINE    0x5CD4A24Cu
#define FT_COL_GOLD_SUBTLE  0x28D4A24Cu
#define FT_COL_GOLD_BG      0x2AD4A24Cu
#define FT_COL_BRONZE_LINE  0xFF4A3820u

#define FT_COL_IVORY        0xFFF4ECDEu
#define FT_COL_STONE        0xFFB8AC9Bu
#define FT_COL_ASH          0xFF7A7066u
#define FT_COL_ASH_DIM      0xFF4A433Du
#define FT_COL_LOCK_BG      0x227A7066u

#define FT_COL_EMBER        0xFFE8742Cu
#define FT_COL_SOLAR        0xFFF2B249u
#define FT_COL_DAWN         0xFFF7E7C4u
#define FT_COL_CRIMSON      0xFFD9534Fu
#define FT_COL_VORTEX       0xFFB384E6u
#define FT_COL_SAGE         0xFF8BC48Au
#define FT_COL_RIME         0xFFD8E0DEu

#define FT_TOAST_IN_S       0.32f
#define FT_TOAST_OUT_S      0.45f
#define FT_TOAST_GAP_S      0.16f

/* -------------------------------------------------------------------------- */
/* 2. Static 12-Feat Catalog                                                  */
/* -------------------------------------------------------------------------- */

static const EdFeatDesc k_feat_descs[ED_FEATS_COUNT] = {
    {
        ED_FEAT_FIRST_CHORD, 0u, 0u, 0u, 1u,
        "first_chord", "First Chord", "AWAKENING",
        "Loose the bow and fell your first Rift-bound foe.",
        FT_COL_GOLD_BRIGHT
    },
    {
        ED_FEAT_FOUR_KNOTS, 0u, 0u, 0u, 4u,
        "four_knots_cut", "Four Knots Cut", "UNBOUND I-IV",
        "Unbind all four Cleat-Shrines anchoring the Helion Orrery.",
        FT_COL_SOLAR
    },
    {
        ED_FEAT_SOLAR_COLLAPSE, 0u, 0u, 0u, 1u,
        "solar_collapse", "Solar Collapse", "COMBO",
        "Ignite a Solar Collapse elemental arrow combo.",
        FT_COL_EMBER
    },
    {
        ED_FEAT_EAGLES_PERCH, 0u, 0u, 0u, 1u,
        "eagles_perch", "Eagle's Perch", "VANTAGE",
        "Strike down a Rift foe from atop a watchtower.",
        FT_COL_DAWN
    },
    {
        ED_FEAT_DEADEYE, 0u, 0u, 0u, 10u,
        "deadeye", "Deadeye", "PRECISION",
        "Land 10 weakpoint critical hits across your runs.",
        FT_COL_CRIMSON
    },
    {
        ED_FEAT_STILLNESS, 0u, 0u, 0u, 1u,
        "stillness", "Stillness", "FOCUS-TIME",
        "Score a lethal shot mid-air while Focus-Time holds.",
        FT_COL_RIME
    },
    {
        ED_FEAT_DAWNS_VANGUARD, 0u, 0u, 0u, 500u,
        "dawns_vanguard", "Dawn's Vanguard", "HOST",
        "Rally 500 or more Dawn allies onto the field at once.",
        FT_COL_GOLD_BRIGHT
    },
    {
        ED_FEAT_PELENNOR, 0u, 0u, 0u, 1000u,
        "pelennor", "Pelennor", "LIBERATION",
        "Free 1,000 or more souls from the shadow of the Rift.",
        FT_COL_SOLAR
    },
    {
        ED_FEAT_ARCHIVIST, 0u, 0u, 0u, 10u,
        "archivist", "Archivist", "LORE",
        "Recover all 10 lost relics hidden across the valley.",
        FT_COL_SAGE
    },
    {
        ED_FEAT_SUNSTRING, 0u, 0u, 0u, 1u,
        "sunstring", "Sunstring", "RADIANT DAWN",
        "Defeat Vael and restore the Radiant Dawn.",
        FT_COL_GOLD_BRIGHT
    },
    {
        ED_FEAT_ECLIPSE_BORN, 0u, 0u, 0u, 1u,
        "eclipse_born", "Eclipse-Born", "ECLIPSE",
        "Claim victory over Vael on Eclipse difficulty.",
        FT_COL_VORTEX
    },
    {
        ED_FEAT_WORLDSMITH, 0u, 0u, 0u, 1u,
        "worldsmith", "Worldsmith", "CRAFT",
        "Step behind the veil and open the live 3D Editor.",
        FT_COL_GOLD
    }
};

/* -------------------------------------------------------------------------- */
/* 3. Small Helpers                                                           */
/* -------------------------------------------------------------------------- */

static inline float ft_clampf(float v, float lo, float hi) {
    if (!isfinite(v)) return lo;
    return v < lo ? lo : (v > hi ? hi : v);
}

static inline uint32_t ft_mul_alpha(uint32_t col, float a) {
    float fa = ft_clampf(a, 0.0f, 1.0f);
    uint32_t ca = (col >> 24) & 0xFFu;
    uint32_t na = (uint32_t)lroundf((float)ca * fa);
    if (na > 255u) na = 255u;
    return (na << 24) | (col & 0x00FFFFFFu);
}

static void ft_set_status(EdFeats *f, const char *msg, bool is_err) {
    if (!f) return;
    snprintf(f->status, sizeof(f->status), "%s", msg ? msg : "");
    f->status_is_err = is_err;
}

static void ft_format_u64(uint64_t v, char *out, size_t cap) {
    if (!out || cap == 0u) return;
    char raw[32];
    int n = snprintf(raw, sizeof(raw), "%llu", (unsigned long long)v);
    if (n <= 0) {
        snprintf(out, cap, "0");
        return;
    }
    int commas = (n - 1) / 3;
    int total = n + commas;
    if ((size_t)total >= cap) {
        snprintf(out, cap, "%s", raw);
        return;
    }
    out[total] = '\0';
    int si = n - 1;
    int di = total - 1;
    int grp = 0;
    while (si >= 0) {
        out[di--] = raw[si--];
        ++grp;
        if (grp == 3 && si >= 0) {
            out[di--] = ',';
            grp = 0;
        }
    }
}

static void ft_format_time(double sec, char *out, size_t cap) {
    if (!out || cap == 0u) return;
    if (!isfinite(sec) || sec <= 0.0) {
        snprintf(out, cap, "--:--");
        return;
    }
    if (sec > 359999.0) sec = 359999.0;
    uint64_t tenths = (uint64_t)llround(sec * 10.0);
    uint64_t total_s = tenths / 10u;
    uint64_t rem_t   = tenths % 10u;
    uint64_t hrs     = total_s / 3600u;
    uint64_t mins    = (total_s % 3600u) / 60u;
    uint64_t secs    = total_s % 60u;
    if (hrs > 0u) {
        snprintf(out, cap, "%llu:%02llu:%02llu",
                 (unsigned long long)hrs,
                 (unsigned long long)mins,
                 (unsigned long long)secs);
    } else {
        snprintf(out, cap, "%02llu:%02llu.%llu",
                 (unsigned long long)mins,
                 (unsigned long long)secs,
                 (unsigned long long)rem_t);
    }
}

static int ft_grade_rank(const char *g) {
    if (!g || !g[0]) return -1;
    if (strcmp(g, "S+") == 0) return 10;
    if (strcmp(g, "S")  == 0) return 9;
    if (strcmp(g, "S-") == 0) return 8;
    if (strcmp(g, "A+") == 0) return 7;
    if (strcmp(g, "A")  == 0) return 6;
    if (strcmp(g, "A-") == 0) return 5;
    if (strcmp(g, "B+") == 0) return 4;
    if (strcmp(g, "B")  == 0) return 3;
    if (strcmp(g, "C+") == 0) return 2;
    if (strcmp(g, "C")  == 0) return 1;
    if (strcmp(g, "D")  == 0) return 0;
    return -1;
}

static uint64_t ft_now_unix_s(void) {
    time_t t = time(NULL);
    return t > 0 ? (uint64_t)t : 0u;
}

static uint64_t ft_json_u64(NSDictionary *d, NSString *key, uint64_t def) {
    id v = d[key];
    if ([v isKindOfClass:[NSNumber class]]) {
        double dv = [(NSNumber *)v doubleValue];
        if (!isfinite(dv) || dv < 0.0) return 0u;
        return [(NSNumber *)v unsignedLongLongValue];
    }
    return def;
}

static double ft_json_f64(NSDictionary *d, NSString *key, double def) {
    id v = d[key];
    if ([v isKindOfClass:[NSNumber class]]) {
        double dv = [(NSNumber *)v doubleValue];
        return isfinite(dv) ? dv : def;
    }
    return def;
}

static bool ft_write_atomic(const char *path, const void *bytes, size_t len,
                            char *err, size_t err_cap) {
    if (!path || path[0] == '\0' || (!bytes && len > 0u)) {
        snprintf(err, err_cap, "invalid path or buffer");
        return false;
    }
    char tmp[ED_FEATS_PATH_MAX + 32u];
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

static void ft_ensure_init(EdFeats *f) {
    if (!f || f->initialized) return;
    ed_feats_init(f, NULL, false);
}

static void ft_enqueue_toast(EdFeats *f, EdFeatId id) {
    if (!f || f->suppress_toasts || (uint32_t)id >= ED_FEATS_COUNT) return;
    if (f->toast_active == (int32_t)id) return;
    for (uint8_t i = 0u; i < f->toast_count; ++i) {
        uint8_t idx = (uint8_t)((f->toast_head + i) % ED_FEATS_TOAST_CAP);
        if (f->toast_queue[idx] == (uint8_t)id) return;
    }
    if (f->toast_count >= ED_FEATS_TOAST_CAP) return;
    uint8_t tail = (uint8_t)((f->toast_head + f->toast_count) % ED_FEATS_TOAST_CAP);
    f->toast_queue[tail] = (uint8_t)id;
    f->toast_count++;
}

static const char *ft_resolve_path(const EdFeats *f, const char *path_or_null,
                                   char *scratch, size_t cap) {
    if (path_or_null && path_or_null[0] != '\0') return path_or_null;
    if (f && f->file_path[0] != '\0') return f->file_path;
    if (ed_feats_default_path(scratch, cap)) return scratch;
    return NULL;
}

/* -------------------------------------------------------------------------- */
/* 4. Lifecycle & Persistence                                                 */
/* -------------------------------------------------------------------------- */

const EdFeatDesc *ed_feats_desc(EdFeatId id) {
    if ((uint32_t)id >= ED_FEATS_COUNT) return NULL;
    return &k_feat_descs[(uint32_t)id];
}

bool ed_feats_default_path(char *out, size_t cap) {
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
                          stringByAppendingPathComponent:@"feats.json"];
        const char *cs = full.fileSystemRepresentation;
        if (!cs || strlen(cs) >= cap) return false;
        snprintf(out, cap, "%s", cs);
        return true;
    }
}

void ed_feats_init(EdFeats *f, const char *path_or_null, bool load_from_disk) {
    if (!f) return;
    memset(f, 0, sizeof(*f));
    f->initialized  = true;
    f->auto_persist = false;
    f->toast_active = -1;
    f->filter       = ED_FEATS_FILTER_ALL;
    if (path_or_null && path_or_null[0] != '\0') {
        snprintf(f->file_path, sizeof(f->file_path), "%s", path_or_null);
    } else {
        (void)ed_feats_default_path(f->file_path, sizeof(f->file_path));
    }
    if (load_from_disk) {
        (void)ed_feats_load(f, NULL);
    }
}

bool ed_feats_load(EdFeats *f, const char *path_or_null) {
    if (!f) return false;
    ft_ensure_init(f);
    char scratch[ED_FEATS_PATH_MAX];
    const char *path = ft_resolve_path(f, path_or_null, scratch, sizeof(scratch));
    if (!path) return false;

    @autoreleasepool {
        NSString *nsPath = [[NSFileManager defaultManager]
            stringWithFileSystemRepresentation:path length:strlen(path)];
        if (!nsPath || ![[NSFileManager defaultManager] fileExistsAtPath:nsPath]) {
            return false;
        }
        NSError *err = nil;
        NSData *data = [NSData dataWithContentsOfFile:nsPath options:0 error:&err];
        if (!data || data.length == 0) {
            ft_set_status(f, "Could not read feats.json", true);
            return false;
        }
        id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&err];
        if (![obj isKindOfClass:[NSDictionary class]]) {
            ft_set_status(f, "Invalid JSON in feats.json", true);
            return false;
        }
        NSDictionary *root = (NSDictionary *)obj;

        id statsObj = root[@"stats"];
        if ([statsObj isKindOfClass:[NSDictionary class]]) {
            NSDictionary *sd = (NSDictionary *)statsObj;
            f->stats.total_freed       = ft_json_u64(sd, @"total_freed", 0u);
            f->stats.arrows_loosed     = ft_json_u64(sd, @"arrows_loosed", 0u);
            f->stats.crits             = ft_json_u64(sd, @"crits", 0u);
            f->stats.shrines_unbound   = ft_json_u64(sd, @"shrines_unbound", 0u);
            f->stats.combos_triggered  = ft_json_u64(sd, @"combos_triggered", 0u);
            f->stats.kills_watchtower  = ft_json_u64(sd, @"kills_watchtower", 0u);
            f->stats.kills_focus_air   = ft_json_u64(sd, @"kills_focus_air", 0u);
            uint64_t pa = ft_json_u64(sd, @"peak_allies", 0u);
            uint64_t rf = ft_json_u64(sd, @"relics_found", 0u);
            uint64_t rc = ft_json_u64(sd, @"runs_completed", 0u);
            uint64_t vc = ft_json_u64(sd, @"victories", 0u);
            uint64_t ev = ft_json_u64(sd, @"eclipse_victories", 0u);
            f->stats.peak_allies       = pa > 0xFFFFFFFFu ? 0xFFFFFFFFu : (uint32_t)pa;
            f->stats.relics_found      = rf > 10u ? 10u : (uint32_t)rf;
            f->stats.runs_completed    = rc > 0xFFFFFFFFu ? 0xFFFFFFFFu : (uint32_t)rc;
            f->stats.victories         = vc > 0xFFFFFFFFu ? 0xFFFFFFFFu : (uint32_t)vc;
            f->stats.eclipse_victories = ev > 0xFFFFFFFFu ? 0xFFFFFFFFu : (uint32_t)ev;
            double bt = ft_json_f64(sd, @"best_victory_s", 0.0);
            f->stats.best_victory_s    = bt > 0.0 ? bt : 0.0;
            id gr = sd[@"best_grade"];
            f->stats.best_grade[0] = '\0';
            if ([gr isKindOfClass:[NSString class]]) {
                const char *gs = [(NSString *)gr UTF8String];
                if (gs && gs[0] && ft_grade_rank(gs) >= 0) {
                    snprintf(f->stats.best_grade, sizeof(f->stats.best_grade), "%s", gs);
                }
            }
        }

        id featsObj = root[@"feats"];
        if ([featsObj isKindOfClass:[NSDictionary class]]) {
            NSDictionary *fd = (NSDictionary *)featsObj;
            for (uint32_t i = 0u; i < ED_FEATS_COUNT; ++i) {
                const EdFeatDesc *desc = &k_feat_descs[i];
                NSString *key = [NSString stringWithUTF8String:desc->slug];
                id item = key ? fd[key] : nil;
                if (![item isKindOfClass:[NSDictionary class]]) continue;
                NSDictionary *ed = (NSDictionary *)item;
                bool unl = false;
                id uv = ed[@"unlocked"];
                if ([uv isKindOfClass:[NSNumber class]]) unl = [(NSNumber *)uv boolValue];
                uint64_t pr = ft_json_u64(ed, @"progress", 0u);
                if (pr > (uint64_t)desc->target) pr = (uint64_t)desc->target;
                if (unl) pr = (uint64_t)desc->target;
                f->entries[i].unlocked        = unl || (pr >= (uint64_t)desc->target);
                f->entries[i].progress        = (uint32_t)pr;
                f->entries[i].unlocked_unix_s = ft_json_u64(ed, @"unlocked_unix_s", 0u);
            }
        }

        f->loaded_from_disk = true;
        f->preview_seeded   = false;
        f->dirty            = false;
        ft_set_status(f, "", false);
        return true;
    }
}

bool ed_feats_save(EdFeats *f, const char *path_or_null) {
    if (!f) return false;
    ft_ensure_init(f);
    char scratch[ED_FEATS_PATH_MAX];
    const char *path = ft_resolve_path(f, path_or_null, scratch, sizeof(scratch));
    if (!path) {
        ft_set_status(f, "No path for feats.json", true);
        return false;
    }

    @autoreleasepool {
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *nsPath = [fm stringWithFileSystemRepresentation:path length:strlen(path)];
        if (!nsPath) {
            ft_set_status(f, "Invalid feats.json path", true);
            return false;
        }
        NSString *dir = [nsPath stringByDeletingLastPathComponent];
        if (dir.length > 0) {
            NSError *derr = nil;
            if (![fm createDirectoryAtPath:dir
               withIntermediateDirectories:YES
                                attributes:nil
                                     error:&derr]) {
                ft_set_status(f, "Failed creating feats directory", true);
                return false;
            }
        }

        NSMutableDictionary *featsDict = [NSMutableDictionary dictionaryWithCapacity:ED_FEATS_COUNT];
        for (uint32_t i = 0u; i < ED_FEATS_COUNT; ++i) {
            const EdFeatDesc *desc = &k_feat_descs[i];
            const EdFeatEntry *e   = &f->entries[i];
            NSString *key = [NSString stringWithUTF8String:desc->slug];
            if (!key) continue;
            featsDict[key] = @{
                @"unlocked":        @(e->unlocked),
                @"progress":        @(e->progress),
                @"unlocked_unix_s": @(e->unlocked_unix_s),
            };
        }

        NSString *gradeStr = [NSString stringWithUTF8String:f->stats.best_grade];
        if (!gradeStr) gradeStr = @"";
        double bt = (isfinite(f->stats.best_victory_s) && f->stats.best_victory_s > 0.0)
                  ? f->stats.best_victory_s : 0.0;
        NSDictionary *statsDict = @{
            @"total_freed":       @(f->stats.total_freed),
            @"arrows_loosed":     @(f->stats.arrows_loosed),
            @"crits":             @(f->stats.crits),
            @"shrines_unbound":   @(f->stats.shrines_unbound),
            @"combos_triggered":  @(f->stats.combos_triggered),
            @"kills_watchtower":  @(f->stats.kills_watchtower),
            @"kills_focus_air":   @(f->stats.kills_focus_air),
            @"peak_allies":       @(f->stats.peak_allies),
            @"relics_found":      @(f->stats.relics_found),
            @"runs_completed":    @(f->stats.runs_completed),
            @"victories":         @(f->stats.victories),
            @"eclipse_victories": @(f->stats.eclipse_victories),
            @"best_victory_s":    @(bt),
            @"best_grade":        gradeStr,
        };

        NSDictionary *root = @{
            @"schema": @(ED_FEATS_SCHEMA),
            @"stats":  statsDict,
            @"feats":  featsDict,
        };

        NSError *jerr = nil;
        NSJSONWritingOptions opts = NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys;
        NSData *out = [NSJSONSerialization dataWithJSONObject:root options:opts error:&jerr];
        if (!out || out.length == 0) {
            ft_set_status(f, "Failed encoding feats.json", true);
            return false;
        }

        const char *fs_path = nsPath.fileSystemRepresentation;
        char werr[128];
        werr[0] = '\0';
        if (!ft_write_atomic(fs_path, out.bytes, (size_t)out.length, werr, sizeof(werr))) {
            ft_set_status(f, werr[0] ? werr : "Failed writing feats.json", true);
            return false;
        }
        f->dirty = false;
        ft_set_status(f, "Saved feats.json", false);
        return true;
    }
}

void ed_feats_flush(EdFeats *f) {
    if (!f || !f->initialized || !f->dirty || !f->auto_persist) return;
    (void)ed_feats_save(f, NULL);
}

void ed_feats_reset(EdFeats *f) {
    if (!f) return;
    ft_ensure_init(f);
    memset(f->entries, 0, sizeof(f->entries));
    memset(&f->stats, 0, sizeof(f->stats));
    f->preview_seeded = false;
    f->dirty = true;
    ed_feats_clear_toasts(f);
    if (f->auto_persist) {
        (void)ed_feats_save(f, NULL);
    }
}

void ed_feats_seed_preview(EdFeats *f) {
    if (!f) return;
    ft_ensure_init(f);
    f->auto_persist = false;
    bool prev_sup = f->suppress_toasts;
    f->suppress_toasts = true;

    memset(f->entries, 0, sizeof(f->entries));
    memset(&f->stats, 0, sizeof(f->stats));

    f->stats.total_freed       = 1482u;
    f->stats.arrows_loosed     = 3190u;
    f->stats.crits             = 246u;
    f->stats.shrines_unbound   = 7u;
    f->stats.combos_triggered  = 34u;
    f->stats.kills_watchtower  = 19u;
    f->stats.kills_focus_air   = 12u;
    f->stats.peak_allies       = 640u;
    f->stats.relics_found      = 7u;
    f->stats.runs_completed    = 3u;
    f->stats.victories         = 1u;
    f->stats.eclipse_victories = 0u;
    f->stats.best_victory_s    = 684.4; /* 11:24.4 */
    snprintf(f->stats.best_grade, sizeof(f->stats.best_grade), "S");

    (void)ed_feats_unlock(f, ED_FEAT_FIRST_CHORD);
    (void)ed_feats_unlock(f, ED_FEAT_FOUR_KNOTS);
    (void)ed_feats_unlock(f, ED_FEAT_SOLAR_COLLAPSE);
    (void)ed_feats_unlock(f, ED_FEAT_DEADEYE);
    (void)ed_feats_unlock(f, ED_FEAT_STILLNESS);
    (void)ed_feats_unlock(f, ED_FEAT_DAWNS_VANGUARD);
    (void)ed_feats_unlock(f, ED_FEAT_PELENNOR);
    (void)ed_feats_unlock(f, ED_FEAT_SUNSTRING);
    (void)ed_feats_unlock(f, ED_FEAT_WORLDSMITH);
    (void)ed_feats_set_progress(f, ED_FEAT_ARCHIVIST, 7u);

    f->suppress_toasts = prev_sup;
    f->preview_seeded  = true;
    f->dirty           = false;
    ed_feats_clear_toasts(f);
}

/* -------------------------------------------------------------------------- */
/* 5. Queries, Unlocks & Run-Stat Recording                                   */
/* -------------------------------------------------------------------------- */

uint32_t ed_feats_unlocked_count(const EdFeats *f) {
    if (!f) return 0u;
    uint32_t n = 0u;
    for (uint32_t i = 0u; i < ED_FEATS_COUNT; ++i) {
        if (f->entries[i].unlocked) ++n;
    }
    return n;
}

bool ed_feats_is_unlocked(const EdFeats *f, EdFeatId id) {
    if (!f || (uint32_t)id >= ED_FEATS_COUNT) return false;
    return f->entries[(uint32_t)id].unlocked;
}

bool ed_feats_unlock(EdFeats *f, EdFeatId id) {
    if (!f || (uint32_t)id >= ED_FEATS_COUNT) return false;
    ft_ensure_init(f);
    EdFeatEntry *e = &f->entries[(uint32_t)id];
    const EdFeatDesc *d = &k_feat_descs[(uint32_t)id];
    if (e->unlocked) return false;
    e->unlocked        = true;
    e->progress        = d->target;
    e->unlocked_unix_s = ft_now_unix_s();
    f->dirty           = true;
    ft_enqueue_toast(f, id);
    if (f->auto_persist) {
        (void)ed_feats_save(f, NULL);
    }
    return true;
}

bool ed_feats_set_progress(EdFeats *f, EdFeatId id, uint32_t value) {
    if (!f || (uint32_t)id >= ED_FEATS_COUNT) return false;
    ft_ensure_init(f);
    EdFeatEntry *e = &f->entries[(uint32_t)id];
    const EdFeatDesc *d = &k_feat_descs[(uint32_t)id];
    if (e->unlocked) return false;
    uint32_t clamped = value > d->target ? d->target : value;
    if (clamped >= d->target) {
        return ed_feats_unlock(f, id);
    }
    if (clamped > e->progress) {
        e->progress = clamped;
        f->dirty    = true;
    }
    return false;
}

bool ed_feats_add_progress(EdFeats *f, EdFeatId id, uint32_t delta) {
    if (!f || delta == 0u || (uint32_t)id >= ED_FEATS_COUNT) return false;
    ft_ensure_init(f);
    const EdFeatEntry *e = &f->entries[(uint32_t)id];
    uint64_t sum = (uint64_t)e->progress + (uint64_t)delta;
    uint32_t v = sum > 0xFFFFFFFFu ? 0xFFFFFFFFu : (uint32_t)sum;
    return ed_feats_set_progress(f, id, v);
}

void ed_feats_record_arrow(EdFeats *f, uint32_t count) {
    if (!f || count == 0u) return;
    ft_ensure_init(f);
    f->stats.arrows_loosed += (uint64_t)count;
    f->dirty = true;
}

void ed_feats_record_crit(EdFeats *f, uint32_t count) {
    if (!f || count == 0u) return;
    ft_ensure_init(f);
    f->stats.crits += (uint64_t)count;
    f->dirty = true;
    uint32_t c = f->stats.crits > 0xFFFFFFFFu ? 0xFFFFFFFFu : (uint32_t)f->stats.crits;
    (void)ed_feats_set_progress(f, ED_FEAT_DEADEYE, c);
}

void ed_feats_record_freed(EdFeats *f, uint32_t delta) {
    if (!f || delta == 0u) return;
    ft_ensure_init(f);
    f->stats.total_freed += (uint64_t)delta;
    f->dirty = true;
    (void)ed_feats_unlock(f, ED_FEAT_FIRST_CHORD);
    uint32_t tf = f->stats.total_freed > 0xFFFFFFFFu ? 0xFFFFFFFFu : (uint32_t)f->stats.total_freed;
    (void)ed_feats_set_progress(f, ED_FEAT_PELENNOR, tf);
}

void ed_feats_record_shrine(EdFeats *f, uint32_t lit_count_in_run, uint32_t newly_unbound_delta) {
    if (!f) return;
    ft_ensure_init(f);
    if (newly_unbound_delta > 0u) {
        f->stats.shrines_unbound += (uint64_t)newly_unbound_delta;
        f->dirty = true;
    }
    bool unlocked = ed_feats_set_progress(f, ED_FEAT_FOUR_KNOTS, lit_count_in_run);
    if (!unlocked && newly_unbound_delta > 0u && f->auto_persist) {
        (void)ed_feats_save(f, NULL);
    }
}

void ed_feats_record_allies(EdFeats *f, uint32_t active_allies) {
    if (!f) return;
    ft_ensure_init(f);
    if (active_allies > f->stats.peak_allies) {
        f->stats.peak_allies = active_allies;
        f->dirty = true;
    }
    (void)ed_feats_set_progress(f, ED_FEAT_DAWNS_VANGUARD, active_allies);
}

void ed_feats_record_relics(EdFeats *f, uint32_t relics_count) {
    if (!f) return;
    ft_ensure_init(f);
    uint32_t rc = relics_count > 10u ? 10u : relics_count;
    bool changed = false;
    if (rc > f->stats.relics_found) {
        f->stats.relics_found = rc;
        f->dirty = true;
        changed = true;
    }
    bool unlocked = ed_feats_set_progress(f, ED_FEAT_ARCHIVIST, rc);
    if (!unlocked && changed && f->auto_persist) {
        (void)ed_feats_save(f, NULL);
    }
}

void ed_feats_record_combo(EdFeats *f, bool is_solar_collapse) {
    if (!f) return;
    ft_ensure_init(f);
    f->stats.combos_triggered += 1u;
    f->dirty = true;
    if (is_solar_collapse) {
        (void)ed_feats_unlock(f, ED_FEAT_SOLAR_COLLAPSE);
    }
}

void ed_feats_record_kill(EdFeats *f, bool from_watchtower, bool midair_focus) {
    if (!f) return;
    ft_ensure_init(f);
    (void)ed_feats_unlock(f, ED_FEAT_FIRST_CHORD);
    if (from_watchtower) {
        f->stats.kills_watchtower += 1u;
        f->dirty = true;
        (void)ed_feats_unlock(f, ED_FEAT_EAGLES_PERCH);
    }
    if (midair_focus) {
        f->stats.kills_focus_air += 1u;
        f->dirty = true;
        (void)ed_feats_unlock(f, ED_FEAT_STILLNESS);
    }
}

void ed_feats_record_victory(EdFeats *f, double time_s, const char *grade, bool eclipse_difficulty) {
    if (!f) return;
    ft_ensure_init(f);
    if (f->stats.runs_completed < 0xFFFFFFFFu) f->stats.runs_completed += 1u;
    if (f->stats.victories < 0xFFFFFFFFu) f->stats.victories += 1u;
    if (eclipse_difficulty && f->stats.eclipse_victories < 0xFFFFFFFFu) {
        f->stats.eclipse_victories += 1u;
    }
    if (isfinite(time_s) && time_s > 0.0) {
        if (f->stats.best_victory_s <= 0.0 || time_s < f->stats.best_victory_s) {
            f->stats.best_victory_s = time_s;
        }
    }
    if (grade && grade[0]) {
        int nr = ft_grade_rank(grade);
        int cr = ft_grade_rank(f->stats.best_grade);
        if (nr >= 0 && nr > cr) {
            snprintf(f->stats.best_grade, sizeof(f->stats.best_grade), "%s", grade);
        }
    }
    f->dirty = true;
    (void)ed_feats_unlock(f, ED_FEAT_SUNSTRING);
    if (eclipse_difficulty) {
        (void)ed_feats_unlock(f, ED_FEAT_ECLIPSE_BORN);
    }
    if (f->dirty && f->auto_persist) {
        (void)ed_feats_save(f, NULL);
    }
}

/* -------------------------------------------------------------------------- */
/* 6. SDF Vector Medallions & Wrapped Text Helpers                            */
/* -------------------------------------------------------------------------- */

static void ft_draw_medallion(EdVec2 c, float r, EdFeatId id, bool unlocked,
                              uint32_t accent, float alpha) {
    uint32_t bg     = ft_mul_alpha(unlocked ? 0xFF241B14u : FT_COL_VOID, alpha);
    uint32_t ring   = ft_mul_alpha(unlocked ? accent : FT_COL_ASH_DIM, alpha);
    uint32_t inner  = ft_mul_alpha(unlocked ? FT_COL_GOLD_BRIGHT : FT_COL_ASH, alpha);
    uint32_t subtle = ft_mul_alpha(unlocked ? 0x55F5C96Bu : 0x227A7066u, alpha);

    if (unlocked) {
        ed_ui_draw_circle(c, r + 2.5f, ft_mul_alpha((accent & 0x00FFFFFFu) | 0x22000000u, alpha), 0u, 0.0f);
    }
    ed_ui_draw_circle(c, r, bg, ring, unlocked ? 1.5f : 1.0f);
    ed_ui_draw_circle(c, r - 3.2f, 0u, subtle, 0.75f);

    float s = r * 0.48f;
    switch (id) {
        case ED_FEAT_FIRST_CHORD: /* diagonal arrow + diamond tip */
            ed_ui_draw_line((EdVec2){ c.x - s, c.y + s }, (EdVec2){ c.x + s * 0.8f, c.y - s * 0.8f }, 1.5f, inner, false);
            ed_ui_draw_diamond((EdVec2){ c.x + s * 0.65f, c.y - s * 0.65f }, 3.2f, inner, 0u, 0.0f);
            break;
        case ED_FEAT_FOUR_KNOTS: /* 4 cardinal shrine diamonds */
            ed_ui_draw_diamond((EdVec2){ c.x, c.y - s * 0.78f }, 2.8f, inner, 0u, 0.0f);
            ed_ui_draw_diamond((EdVec2){ c.x + s * 0.78f, c.y }, 2.8f, inner, 0u, 0.0f);
            ed_ui_draw_diamond((EdVec2){ c.x, c.y + s * 0.78f }, 2.8f, inner, 0u, 0.0f);
            ed_ui_draw_diamond((EdVec2){ c.x - s * 0.78f, c.y }, 2.8f, inner, 0u, 0.0f);
            break;
        case ED_FEAT_SOLAR_COLLAPSE: /* nested burst */
            ed_ui_draw_diamond(c, s * 0.95f, 0u, ring, 1.3f);
            ed_ui_draw_circle(c, s * 0.42f, inner, 0u, 0.0f);
            break;
        case ED_FEAT_EAGLES_PERCH: /* chevron wings above tower spire */
            ed_ui_draw_line((EdVec2){ c.x - s, c.y - s * 0.1f }, (EdVec2){ c.x, c.y - s * 0.75f }, 1.6f, inner, false);
            ed_ui_draw_line((EdVec2){ c.x, c.y - s * 0.75f }, (EdVec2){ c.x + s, c.y - s * 0.1f }, 1.6f, inner, false);
            ed_ui_draw_line((EdVec2){ c.x, c.y - s * 0.2f }, (EdVec2){ c.x, c.y + s * 0.85f }, 1.5f, ring, false);
            break;
        case ED_FEAT_DEADEYE: /* reticle */
            ed_ui_draw_circle(c, s * 0.62f, 0u, inner, 1.2f);
            ed_ui_draw_circle(c, 2.0f, ring, 0u, 0.0f);
            ed_ui_draw_line((EdVec2){ c.x - s, c.y }, (EdVec2){ c.x + s, c.y }, 1.0f, inner, false);
            ed_ui_draw_line((EdVec2){ c.x, c.y - s }, (EdVec2){ c.x, c.y + s }, 1.0f, inner, false);
            break;
        case ED_FEAT_STILLNESS: /* suspended diamond over horizon */
            ed_ui_draw_line((EdVec2){ c.x - s, c.y + s * 0.35f }, (EdVec2){ c.x + s, c.y + s * 0.35f }, 1.2f, ring, false);
            ed_ui_draw_diamond((EdVec2){ c.x, c.y - s * 0.2f }, s * 0.55f, 0u, inner, 1.4f);
            break;
        case ED_FEAT_DAWNS_VANGUARD: /* triple spearhead formation */
            ed_ui_draw_diamond((EdVec2){ c.x, c.y - s * 0.45f }, 3.4f, inner, 0u, 0.0f);
            ed_ui_draw_diamond((EdVec2){ c.x - s * 0.65f, c.y + s * 0.35f }, 2.7f, ring, 0u, 0.0f);
            ed_ui_draw_diamond((EdVec2){ c.x + s * 0.65f, c.y + s * 0.35f }, 2.7f, ring, 0u, 0.0f);
            break;
        case ED_FEAT_PELENNOR: /* rising sun rays over ridge */
            ed_ui_draw_line((EdVec2){ c.x - s, c.y + s * 0.45f }, (EdVec2){ c.x + s, c.y + s * 0.45f }, 1.4f, inner, false);
            ed_ui_draw_circle((EdVec2){ c.x, c.y + s * 0.1f }, s * 0.45f, inner, 0u, 0.0f);
            ed_ui_draw_line((EdVec2){ c.x, c.y - s * 0.95f }, (EdVec2){ c.x, c.y - s * 0.5f }, 1.3f, ring, false);
            ed_ui_draw_line((EdVec2){ c.x - s * 0.7f, c.y - s * 0.55f }, (EdVec2){ c.x - s * 0.4f, c.y - s * 0.25f }, 1.2f, ring, false);
            ed_ui_draw_line((EdVec2){ c.x + s * 0.7f, c.y - s * 0.55f }, (EdVec2){ c.x + s * 0.4f, c.y - s * 0.25f }, 1.2f, ring, false);
            break;
        case ED_FEAT_ARCHIVIST: /* relic tablet */
            ed_ui_draw_rect((EdRect){ c.x - s * 0.58f, c.y - s * 0.78f, s * 1.16f, s * 1.56f },
                            2.0f, 0u, inner, 1.3f);
            ed_ui_draw_diamond(c, 2.6f, ring, 0u, 0.0f);
            break;
        case ED_FEAT_SUNSTRING: /* radiant 8-point star */
            ed_ui_draw_line((EdVec2){ c.x - s, c.y }, (EdVec2){ c.x + s, c.y }, 1.3f, ring, false);
            ed_ui_draw_line((EdVec2){ c.x, c.y - s }, (EdVec2){ c.x, c.y + s }, 1.3f, ring, false);
            ed_ui_draw_diamond(c, s * 0.65f, inner, 0u, 0.0f);
            break;
        case ED_FEAT_ECLIPSE_BORN: /* eclipsed corona */
            ed_ui_draw_circle(c, s * 0.72f, inner, 0u, 0.0f);
            ed_ui_draw_circle((EdVec2){ c.x + s * 0.24f, c.y - s * 0.14f }, s * 0.58f, bg, 0u, 0.0f);
            break;
        case ED_FEAT_WORLDSMITH: /* 3-axis isometric gizmo */
        case ED_FEAT_COUNT:
        default:
            ed_ui_draw_line(c, (EdVec2){ c.x, c.y - s * 0.92f }, 1.5f, inner, false);
            ed_ui_draw_line(c, (EdVec2){ c.x - s * 0.8f, c.y + s * 0.5f }, 1.5f, ring, false);
            ed_ui_draw_line(c, (EdVec2){ c.x + s * 0.8f, c.y + s * 0.5f }, 1.5f, inner, false);
            ed_ui_draw_circle(c, 2.0f, inner, 0u, 0.0f);
            break;
    }
}

/* Draws up to `max_lines` word-wrapped lines inside `r` without clipping. */
static void ft_draw_wrapped(EdRect r, const char *text, EdFontId font,
                            uint32_t col, float line_h, int max_lines) {
    if (!text || !text[0] || r.w < 20.0f || max_lines <= 0) return;
    char line[160];
    size_t line_len = 0u;
    line[0] = '\0';
    int drawn = 0;
    const char *p = text;

    while (*p && drawn < max_lines) {
        while (*p == ' ') ++p;
        if (!*p) break;
        const char *wstart = p;
        while (*p && *p != ' ') ++p;
        size_t wlen = (size_t)(p - wstart);
        if (wlen == 0u) break;

        char cand[160];
        if (line_len == 0u) {
            size_t cp = wlen < sizeof(cand) - 1u ? wlen : sizeof(cand) - 1u;
            memcpy(cand, wstart, cp);
            cand[cp] = '\0';
        } else {
            int cn = snprintf(cand, sizeof(cand), "%s %.*s", line, (int)wlen, wstart);
            if (cn < 0) break;
        }

        if (line_len > 0u && ed_ui_measure_text(cand, font) > r.w) {
            ed_ui_label_at((EdRect){ r.x, r.y + (float)drawn * line_h, r.w, line_h },
                           line, font, col, -1);
            ++drawn;
            if (drawn >= max_lines) return;
            size_t cp = wlen < sizeof(line) - 1u ? wlen : sizeof(line) - 1u;
            memcpy(line, wstart, cp);
            line[cp] = '\0';
            line_len = cp;
        } else {
            snprintf(line, sizeof(line), "%s", cand);
            line_len = strlen(line);
        }
    }
    if (line_len > 0u && drawn < max_lines) {
        ed_ui_label_at((EdRect){ r.x, r.y + (float)drawn * line_h, r.w, line_h },
                       line, font, col, -1);
    }
}

static bool ft_hit_click(const EdInput *in, EdRect r, bool *out_hov) {
    bool hov = (in != NULL) && ed_ui_rect_contains(r, in->mx, in->my);
    if (out_hov) *out_hov = hov;
    return hov && ((in->pressed & ED_MB_LEFT) != 0u);
}

/* -------------------------------------------------------------------------- */
/* 7. Modal, Embedded Folio & Queued Unlock Toast UI                          */
/* -------------------------------------------------------------------------- */

void ed_feats_open(EdFeats *f) {
    if (!f) return;
    ft_ensure_init(f);
    f->modal_open  = true;
    f->open_frames = 0u;
}

void ed_feats_close(EdFeats *f) {
    if (!f) return;
    f->modal_open  = false;
    f->open_frames = 0u;
}

bool ed_feats_toggle(EdFeats *f) {
    if (!f) return false;
    ft_ensure_init(f);
    if (f->modal_open) {
        ed_feats_close(f);
    } else {
        ed_feats_open(f);
    }
    return f->modal_open;
}

void ed_feats_clear_toasts(EdFeats *f) {
    if (!f) return;
    f->toast_head      = 0u;
    f->toast_count     = 0u;
    f->toast_active    = -1;
    f->toast_elapsed_s = 0.0f;
    f->toast_gap_s     = 0.0f;
}

uint32_t ed_feats_draw_embedded(EdFeats *f, EdRect rect) {
    if (!f || rect.w < 240.0f || rect.h < 180.0f) return ED_FEATS_ACT_NONE;
    ft_ensure_init(f);

    uint32_t act = ED_FEATS_ACT_NONE;
    const EdInput *in = ed_ui_get_input();
    const uint32_t unlocked = ed_feats_unlocked_count(f);
    const uint32_t locked   = ED_FEATS_COUNT - unlocked;
    const float frac        = (float)unlocked / (float)ED_FEATS_COUNT;

    /* Outer obsidian folio frame + subtle corner diamonds */
    ed_ui_draw_rect(rect, 8.0f, FT_COL_OBSIDIAN, FT_COL_GOLD_LINE, 1.0f);
    ed_ui_draw_rect((EdRect){ rect.x + 3.0f, rect.y + 3.0f, rect.w - 6.0f, rect.h - 6.0f },
                    6.0f, 0u, FT_COL_GOLD_SUBTLE, 0.75f);
    ed_ui_draw_diamond((EdVec2){ rect.x + 9.0f, rect.y + 9.0f }, 2.2f, FT_COL_GOLD_DIM, 0u, 0.0f);
    ed_ui_draw_diamond((EdVec2){ rect.x + rect.w - 9.0f, rect.y + 9.0f }, 2.2f, FT_COL_GOLD_DIM, 0u, 0.0f);
    ed_ui_draw_diamond((EdVec2){ rect.x + 9.0f, rect.y + rect.h - 9.0f }, 2.2f, FT_COL_GOLD_DIM, 0u, 0.0f);
    ed_ui_draw_diamond((EdVec2){ rect.x + rect.w - 9.0f, rect.y + rect.h - 9.0f }, 2.2f, FT_COL_GOLD_DIM, 0u, 0.0f);

    const float pad = 14.0f;
    const float ix  = rect.x + pad;
    const float iw  = rect.w - pad * 2.0f;
    float iy        = rect.y + 12.0f;

    /* 1. Header Banner + X / 12 Progress Bar */
    const float hdr_h = 62.0f;
    EdRect hdr = { ix, iy, iw, hdr_h };
    ed_ui_draw_rect(hdr, 6.0f, FT_COL_HEADER_BG, FT_COL_GOLD_SUBTLE, 1.0f);

    ed_ui_draw_diamond((EdVec2){ hdr.x + 18.0f, hdr.y + 21.0f }, 5.0f, FT_COL_GOLD_BRIGHT, 0u, 0.0f);
    ed_ui_label_at((EdRect){ hdr.x + 32.0f, hdr.y + 8.0f, iw - 210.0f, 22.0f },
                   "Feats of the Sunstring", ED_FONT_SERIF, FT_COL_GOLD_BRIGHT, -1);
    ed_ui_label_at((EdRect){ hdr.x + 32.0f, hdr.y + 29.0f, iw - 210.0f, 15.0f },
                   "Twelve marks of the bow and your lifetime chronicle ledger.",
                   ED_FONT_UI_SM, FT_COL_STONE, -1);

    char cnt_buf[40];
    uint32_t pct = (uint32_t)lroundf(frac * 100.0f);
    snprintf(cnt_buf, sizeof(cnt_buf), "%u / %u  (%u%%)", unlocked, ED_FEATS_COUNT, pct);
    ed_ui_label_at((EdRect){ hdr.x + iw - 170.0f, hdr.y + 10.0f, 156.0f, 20.0f },
                   cnt_buf, ED_FONT_MONO, FT_COL_GOLD_BRIGHT, 1);
    ed_ui_label_at((EdRect){ hdr.x + iw - 170.0f, hdr.y + 28.0f, 156.0f, 14.0f },
                   unlocked == ED_FEATS_COUNT ? "ALL FEATS ETCHED" : "FEATS UNLOCKED",
                   ED_FONT_UI_SM, FT_COL_GOLD_DIM, 1);

    /* Segmented 12-tick antique-gold progress bar */
    EdRect pbar = { hdr.x + 14.0f, hdr.y + hdr_h - 12.0f, iw - 28.0f, 6.0f };
    ed_ui_draw_rect(pbar, 3.0f, FT_COL_VOID, FT_COL_BRONZE_LINE, 0.75f);
    if (unlocked > 0u) {
        float fw = fmaxf(6.0f, pbar.w * frac);
        ed_ui_draw_rect((EdRect){ pbar.x, pbar.y, fw, pbar.h }, 3.0f,
                        FT_COL_GOLD, 0u, 0.0f);
        if (fw > 4.0f) {
            ed_ui_draw_rect((EdRect){ pbar.x, pbar.y, fw, 2.0f }, 1.0f,
                            0x88FFF0C4u, 0u, 0.0f);
        }
    }
    for (uint32_t t = 1u; t < ED_FEATS_COUNT; ++t) {
        float tx = pbar.x + pbar.w * ((float)t / (float)ED_FEATS_COUNT);
        ed_ui_draw_line((EdVec2){ tx, pbar.y + 0.5f }, (EdVec2){ tx, pbar.y + pbar.h - 0.5f },
                        1.0f, 0x9909070Bu, false);
    }
    iy += hdr_h + 10.0f;

    /* 2. Lifetime Run-Stats Strip (6 tiles) */
    char s_freed[32], s_arrows[32], s_crits[32], s_shrines[32], s_time[32], s_grade[16];
    ft_format_u64(f->stats.total_freed, s_freed, sizeof(s_freed));
    ft_format_u64(f->stats.arrows_loosed, s_arrows, sizeof(s_arrows));
    ft_format_u64(f->stats.crits, s_crits, sizeof(s_crits));
    ft_format_u64(f->stats.shrines_unbound, s_shrines, sizeof(s_shrines));
    ft_format_time(f->stats.best_victory_s, s_time, sizeof(s_time));
    snprintf(s_grade, sizeof(s_grade), "%s",
             f->stats.best_grade[0] ? f->stats.best_grade : "--");

    const char *stat_lbl[6] = {
        "SOULS FREED", "ARROWS LOOSED", "CRITS",
        "SHRINES", "BEST TIME", "BEST GRADE"
    };
    const char *stat_val[6] = {
        s_freed, s_arrows, s_crits, s_shrines, s_time, s_grade
    };
    const uint32_t stat_col[6] = {
        FT_COL_IVORY, FT_COL_IVORY, FT_COL_SOLAR,
        FT_COL_IVORY, FT_COL_GOLD_BRIGHT,
        f->stats.best_grade[0] ? FT_COL_GOLD_BRIGHT : FT_COL_ASH
    };

    const float st_gap = 8.0f;
    const float st_h   = 48.0f;
    const float st_w   = (iw - st_gap * 5.0f) / 6.0f;
    for (int i = 0; i < 6; ++i) {
        EdRect sr = { ix + (float)i * (st_w + st_gap), iy, st_w, st_h };
        ed_ui_draw_rect(sr, 5.0f, FT_COL_PANEL, FT_COL_GOLD_SUBTLE, 0.75f);
        ed_ui_label_at((EdRect){ sr.x + 8.0f, sr.y + 7.0f, sr.w - 16.0f, 13.0f },
                       stat_lbl[i], ED_FONT_UI_SM, FT_COL_ASH, 0);
        ed_ui_label_at((EdRect){ sr.x + 6.0f, sr.y + 22.0f, sr.w - 12.0f, 20.0f },
                       stat_val[i], i == 5 ? ED_FONT_SERIF : ED_FONT_MONO, stat_col[i], 0);
    }
    iy += st_h + 10.0f;

    /* 3. Filter Strip + Persistence Note */
    const float fbar_h = 24.0f;
    char fl0[24], fl1[24], fl2[24];
    snprintf(fl0, sizeof(fl0), "All (%u)", ED_FEATS_COUNT);
    snprintf(fl1, sizeof(fl1), "Unlocked (%u)", unlocked);
    snprintf(fl2, sizeof(fl2), "Locked (%u)", locked);
    const char *flbls[3] = { fl0, fl1, fl2 };
    float fx = ix;
    for (uint32_t i = 0u; i < ED_FEATS_FILTER_COUNT; ++i) {
        float cw = fmaxf(78.0f, ceilf(ed_ui_measure_text(flbls[i], ED_FONT_UI_SM) + 22.0f));
        EdRect cr = { fx, iy, cw, fbar_h };
        bool sel = ((uint32_t)f->filter == i);
        bool hov = false;
        if (ft_hit_click(in, cr, &hov) && !sel) {
            f->filter   = (EdFeatsFilter)i;
            f->scroll_y = 0.0f;
            act |= ED_FEATS_ACT_FILTER_CHANGED;
        }
        ed_ui_draw_rect(cr, 4.0f,
                        sel ? FT_COL_GOLD_BG : (hov ? FT_COL_CARD_HOV : FT_COL_PANEL),
                        sel ? FT_COL_GOLD_LINE : FT_COL_GOLD_SUBTLE, 0.75f);
        ed_ui_label_at(cr, flbls[i], sel ? ED_FONT_UI_SEMI : ED_FONT_UI_SM,
                       sel ? FT_COL_GOLD_BRIGHT : (hov ? FT_COL_IVORY : FT_COL_STONE), 0);
        fx += cw + 6.0f;
    }

    const char *note = f->preview_seeded
        ? "Showcase preview (read-only)"
        : (!f->auto_persist
            ? "Read-only session (headless)"
            : (f->status_is_err && f->status[0]
                ? f->status
                : "~/Library/Application Support/bow/feats.json"));
    if (ix + iw - fx > 140.0f) {
        ed_ui_label_at((EdRect){ fx + 8.0f, iy, (ix + iw) - (fx + 8.0f), fbar_h },
                       note, ED_FONT_UI_SM,
                       (f->status_is_err && f->status[0]) ? FT_COL_CRIMSON : FT_COL_ASH, 1);
    }
    iy += fbar_h + 10.0f;

    /* 4. 12-Feat Responsive Card Grid (3x4 on desktop modal) */
    EdRect grid = { ix, iy, iw, fmaxf(60.0f, (rect.y + rect.h - 12.0f) - iy) };
    uint32_t vis[ED_FEATS_COUNT];
    uint32_t vis_n = 0u;
    for (uint32_t i = 0u; i < ED_FEATS_COUNT; ++i) {
        bool unl = f->entries[i].unlocked;
        if (f->filter == ED_FEATS_FILTER_UNLOCKED && !unl) continue;
        if (f->filter == ED_FEATS_FILTER_LOCKED && unl) continue;
        vis[vis_n++] = i;
    }

    int cols = (grid.w >= 720.0f) ? 3 : ((grid.w >= 460.0f) ? 2 : 1);
    const float cgap = 8.0f;
    const float rgap = 8.0f;
    const float cw   = (grid.w - cgap * (float)(cols - 1)) / (float)cols;
    int rows = (int)((vis_n + (uint32_t)cols - 1u) / (uint32_t)cols);
    float fit_h = (cols == 3 && rows <= 4)
        ? floorf((grid.h - rgap * 3.0f) / 4.0f)
        : 90.0f;
    const float ch = ft_clampf(fit_h, 82.0f, 104.0f);
    float content_h = rows > 0 ? ((float)rows * ch + (float)(rows - 1) * rgap) : 0.0f;
    float max_scroll = fmaxf(0.0f, content_h - grid.h);

    if (in && max_scroll > 0.0f && ed_ui_rect_contains(grid, in->mx, in->my)) {
        float step = in->precise_scroll ? 1.0f : 28.0f;
        f->scroll_y -= in->scroll_y * step;
    }
    f->scroll_y = ft_clampf(f->scroll_y, 0.0f, max_scroll);

    EdVec2 vp_sz = ed_ui_get_size_pt();
    EdRect clip = ed_ui_rect_intersect(grid, (EdRect){ 0.0f, 0.0f, vp_sz.x, vp_sz.y });
    if (clip.w <= 1.0f || clip.h <= 1.0f) return act;
    ed_ui_push_clip(clip);

    if (vis_n == 0u) {
        ed_ui_label_at(grid,
                       f->filter == ED_FEATS_FILTER_UNLOCKED
                           ? "No feats unlocked yet. Draw the bow to begin."
                           : "Every feat of the Sunstring is etched in gold.",
                       ED_FONT_UI, FT_COL_STONE, 0);
    } else {
        for (uint32_t vi = 0u; vi < vis_n; ++vi) {
            uint32_t idx = vis[vi];
            const EdFeatDesc  *d = &k_feat_descs[idx];
            const EdFeatEntry *e = &f->entries[idx];
            int col = (int)(vi % (uint32_t)cols);
            int row = (int)(vi / (uint32_t)cols);
            EdRect cr = {
                grid.x + (float)col * (cw + cgap),
                grid.y + (float)row * (ch + rgap) - f->scroll_y,
                cw, ch
            };
            if (cr.y + cr.h < grid.y || cr.y > grid.y + grid.h) continue;

            bool hov = (in != NULL) && ed_ui_rect_contains(clip, in->mx, in->my) &&
                       ed_ui_rect_contains(cr, in->mx, in->my);
            bool unl = e->unlocked;

            uint32_t fill   = unl ? (hov ? FT_COL_CARD_HOV : FT_COL_CARD_ON)
                                  : (hov ? 0xFF1B1620u : FT_COL_CARD);
            uint32_t border = unl ? FT_COL_GOLD_LINE : 0x22FFFFFFu;
            ed_ui_draw_rect(cr, 6.0f, fill, border, unl ? 1.0f : 0.75f);
            if (unl) {
                ed_ui_draw_rect((EdRect){ cr.x + 1.0f, cr.y + 8.0f, 2.5f, cr.h - 16.0f },
                                1.2f, d->accent_col, 0u, 0.0f);
            }

            /* Medallion */
            const float mr = 17.5f;
            EdVec2 mc = { cr.x + 12.0f + mr, cr.y + (cr.h - 8.0f) * 0.5f };
            ft_draw_medallion(mc, mr, d->id, unl, d->accent_col, 1.0f);

            /* Right-hand badge */
            char btxt[24];
            if (unl) {
                snprintf(btxt, sizeof(btxt), "ETCHED");
            } else if (d->target > 1u) {
                snprintf(btxt, sizeof(btxt), "%u/%u", e->progress, d->target);
            } else {
                snprintf(btxt, sizeof(btxt), "LOCKED");
            }
            float bw = fmaxf(46.0f, ceilf(ed_ui_measure_text(btxt, ED_FONT_UI_SM) + 12.0f));
            EdRect br = { cr.x + cr.w - bw - 9.0f, cr.y + 9.0f, bw, 16.0f };
            ed_ui_draw_rect(br, 3.0f,
                            unl ? FT_COL_GOLD_BG : FT_COL_LOCK_BG,
                            unl ? FT_COL_GOLD_LINE : 0u, unl ? 0.75f : 0.0f);
            ed_ui_label_at(br, btxt, ED_FONT_UI_SM,
                           unl ? FT_COL_GOLD_BRIGHT : FT_COL_ASH, 0);

            /* Title, tag & wrapped description */
            float tx = cr.x + 12.0f + mr * 2.0f + 10.0f;
            float tw_full = (cr.x + cr.w - 10.0f) - tx;
            float tw_top  = fmaxf(40.0f, (br.x - 5.0f) - tx);
            ed_ui_label_at((EdRect){ tx, cr.y + 8.0f, tw_top, 17.0f },
                           d->title, ED_FONT_UI_SEMI,
                           unl ? FT_COL_IVORY : FT_COL_STONE, -1);
            ed_ui_label_at((EdRect){ tx, cr.y + 24.0f, tw_full, 13.0f },
                           d->tag, ED_FONT_UI_SM,
                           unl ? FT_COL_GOLD_DIM : FT_COL_ASH_DIM, -1);

            EdRect dr = { tx, cr.y + 39.0f, tw_full, cr.h - 52.0f };
            ft_draw_wrapped(dr, d->desc, ED_FONT_UI_SM,
                            unl ? FT_COL_STONE : FT_COL_ASH, 13.5f, 2);

            /* Bottom progress hairline */
            float pf = unl ? 1.0f : (d->target > 0u ? (float)e->progress / (float)d->target : 0.0f);
            pf = ft_clampf(pf, 0.0f, 1.0f);
            EdRect pb = { tx, cr.y + cr.h - 9.0f, tw_full, 3.0f };
            ed_ui_draw_rect(pb, 1.5f, FT_COL_VOID, 0u, 0.0f);
            if (pf > 0.0f) {
                ed_ui_draw_rect((EdRect){ pb.x, pb.y, fmaxf(3.0f, pb.w * pf), pb.h },
                                1.5f, unl ? d->accent_col : FT_COL_GOLD_DIM, 0u, 0.0f);
            }
        }
    }

    ed_ui_pop_clip();

    if (max_scroll > 0.0f) {
        float thumb_h = fmaxf(24.0f, grid.h * (grid.h / content_h));
        float thumb_y = grid.y + (grid.h - thumb_h) * (f->scroll_y / max_scroll);
        ed_ui_draw_rect((EdRect){ grid.x + grid.w + 3.0f, thumb_y, 3.0f, thumb_h },
                        1.5f, FT_COL_GOLD_DIM, 0u, 0.0f);
    }

    return act;
}

uint32_t ed_feats_draw_modal(EdFeats *f, bool *open) {
    if (!f) return ED_FEATS_ACT_NONE;
    bool *flag = open ? open : &f->modal_open;
    if (!(*flag)) {
        f->open_frames = 0u;
        return ED_FEATS_ACT_NONE;
    }
    ft_ensure_init(f);

    uint32_t act = ED_FEATS_ACT_NONE;
    bool was_open = *flag;

    if (ed_ui_modal_begin("ed_feats_modal", "SUNSTRING - Feats & Achievements",
                          940.0f, 620.0f, flag)) {
        EdRect avail = ed_ui_avail_rect();
        EdRect body = { avail.x - 14.0f, avail.y - 10.0f,
                        avail.w + 28.0f, avail.h + 20.0f };
        ed_ui_draw_rect(body, 0.0f, FT_COL_OBSIDIAN, 0u, 0.0f);

        EdRect folio = { avail.x - 6.0f, avail.y - 2.0f,
                         avail.w + 12.0f, avail.h + 4.0f };
        act |= ed_feats_draw_embedded(f, folio);
        ed_ui_modal_end();
    }

    if (was_open && !(*flag)) {
        f->modal_open  = false;
        f->open_frames = 0u;
        act |= ED_FEATS_ACT_CLOSED;
    } else if (*flag) {
        f->modal_open = true;
        if (f->open_frames < 0xFFFFFFFFu) ++f->open_frames;
    }
    return act;
}

void ed_feats_draw_toast(EdFeats *f, float dt) {
    if (!f || !f->initialized) return;
    float step = ft_clampf(dt, 0.0f, 0.25f);

    if (f->toast_active < 0) {
        if (f->toast_gap_s > 0.0f) {
            f->toast_gap_s -= step;
            if (f->toast_gap_s > 0.0f) return;
            f->toast_gap_s = 0.0f;
        }
        if (f->toast_count == 0u) return;
        f->toast_active    = (int32_t)f->toast_queue[f->toast_head];
        f->toast_head      = (uint8_t)((f->toast_head + 1u) % ED_FEATS_TOAST_CAP);
        f->toast_count--;
        f->toast_elapsed_s = 0.0f;
    } else {
        f->toast_elapsed_s += step;
        if (f->toast_elapsed_s >= ED_FEATS_TOAST_DUR_S) {
            f->toast_active    = -1;
            f->toast_elapsed_s = 0.0f;
            f->toast_gap_s     = (f->toast_count > 0u) ? FT_TOAST_GAP_S : 0.0f;
            return;
        }
    }

    if (f->toast_active < 0 || (uint32_t)f->toast_active >= ED_FEATS_COUNT) {
        f->toast_active = -1;
        return;
    }

    EdVec2 sz = ed_ui_get_size_pt();
    if (sz.x < 340.0f || sz.y < 120.0f) return;

    float t = f->toast_elapsed_s;
    float alpha = 1.0f;
    float slide = 0.0f;
    if (t < FT_TOAST_IN_S) {
        float u = ft_clampf(t / FT_TOAST_IN_S, 0.0f, 1.0f);
        float ease = 1.0f - (1.0f - u) * (1.0f - u) * (1.0f - u);
        alpha = ease;
        slide = (1.0f - ease) * 36.0f;
    } else if (t > ED_FEATS_TOAST_DUR_S - FT_TOAST_OUT_S) {
        float u = ft_clampf((ED_FEATS_TOAST_DUR_S - t) / FT_TOAST_OUT_S, 0.0f, 1.0f);
        float ease = u * u;
        alpha = ease;
        slide = (1.0f - ease) * 24.0f;
    }
    if (alpha <= 0.01f) return;

    const EdFeatDesc *d = &k_feat_descs[(uint32_t)f->toast_active];
    const float tw = 304.0f;
    const float th = 62.0f;
    const float margin_r = 18.0f;
    const float margin_t = ED_UI_TOPBAR_H + 14.0f;
    EdRect r = { sz.x - tw - margin_r + slide, margin_t, tw, th };

    EdUiLayer prev_layer = ed_ui_get_layer();
    ed_ui_set_layer(ED_LAYER_OVERLAY);

    ed_ui_draw_shadow(r, 8.0f, 10.0f, 0.0f, 4.0f, ft_mul_alpha(0x88000000u, alpha));
    ed_ui_draw_rect(r, 8.0f,
                    ft_mul_alpha(0xF2141018u, alpha),
                    ft_mul_alpha(0xCCD4A24Cu, alpha), 1.25f);
    /* Top golden-hour gleam */
    ed_ui_draw_rect((EdRect){ r.x + 12.0f, r.y + 1.0f, r.w - 24.0f, 1.5f },
                    0.75f, ft_mul_alpha(0xAAF5C96Bu, alpha), 0u, 0.0f);

    EdVec2 mc = { r.x + 30.0f, r.y + th * 0.5f };
    ft_draw_medallion(mc, 17.0f, d->id, true, d->accent_col, alpha);

    char kicker[40];
    snprintf(kicker, sizeof(kicker), "FEAT UNLOCKED  %u/%u",
             ed_feats_unlocked_count(f), ED_FEATS_COUNT);
    float tx = r.x + 58.0f;
    float lw = r.w - 70.0f;
    ed_ui_label_at((EdRect){ tx, r.y + 10.0f, lw, 13.0f },
                   kicker, ED_FONT_UI_SM, ft_mul_alpha(FT_COL_GOLD, alpha), -1);
    ed_ui_label_at((EdRect){ tx, r.y + 24.0f, lw, 18.0f },
                   d->title, ED_FONT_UI_SEMI, ft_mul_alpha(FT_COL_IVORY, alpha), -1);
    ed_ui_label_at((EdRect){ tx, r.y + 42.0f, lw, 13.0f },
                   d->tag, ED_FONT_UI_SM, ft_mul_alpha(FT_COL_STONE, alpha), -1);

    /* Subtle remaining-time hairline along bottom */
    float rem = ft_clampf(1.0f - t / ED_FEATS_TOAST_DUR_S, 0.0f, 1.0f);
    ed_ui_draw_rect((EdRect){ r.x + 8.0f, r.y + th - 3.0f, (r.w - 16.0f) * rem, 1.5f },
                    0.75f, ft_mul_alpha(FT_COL_GOLD_BRIGHT, alpha * 0.85f), 0u, 0.0f);

    ed_ui_set_layer(prev_layer);
}
