/*
 * bow Wave 9 — Reusable Multi-Object Prefab / Stamp Library (`ed_prefabs.m`)
 *
 * ObjC ARC + C23 (-std=c23 -fobjc-arc -O3 -Wall -Wextra -Werror).
 * Zero 3-lane vectors.
 */

#import <Foundation/Foundation.h>

#include "ed_prefabs.h"

/* Isolate ed_anim_abi.h's 112 B BowMood from game_abi.h's 384 B BowMood. */
#ifndef BOW_ED_UI_H
#define BowMood EdAnimBowMoodCompat_
#include "ed_ui.h"
#undef BowMood
#endif

#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <unistd.h>

static const float kPi = 3.14159265358979323846f;
static const float kDegToRad = 3.14159265358979323846f / 180.0f;
static const float kHalfPi = 1.57079632679489661923f;

static uint64_t g_prefab_tmp_seq = 0u;

/* -------------------------------------------------------------------------- */
/* 1. Small Helpers & Atomic File I/O                                         */
/* -------------------------------------------------------------------------- */

static void set_err(char *err, size_t cap, const char *fmt, ...)
    __attribute__((format(printf, 3, 4)));

static void set_err(char *err, size_t cap, const char *fmt, ...) {
    if (!err || cap == 0u) return;
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(err, cap, fmt, ap);
    va_end(ap);
}

static void set_status(EdPrefabLib *lib, bool is_err, const char *fmt, ...)
    __attribute__((format(printf, 3, 4)));

static void set_status(EdPrefabLib *lib, bool is_err, const char *fmt, ...) {
    if (!lib) return;
    lib->status_is_err = is_err;
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(lib->status, sizeof(lib->status), fmt, ap);
    va_end(ap);
}

static void copy_cstr(char *dst, size_t cap, const char *src) {
    if (!dst || cap == 0u) return;
    if (!src) {
        dst[0] = '\0';
        return;
    }
    size_t n = strlen(src);
    if (n >= cap) n = cap - 1u;
    memcpy(dst, src, n);
    dst[n] = '\0';
}

static void slugify_id(char *dst, size_t cap, const char *src) {
    if (!dst || cap == 0u) return;
    size_t j = 0u;
    bool prev_us = true;
    if (src) {
        for (size_t i = 0u; src[i] != '\0' && j + 1u < cap; ++i) {
            unsigned char c = (unsigned char)src[i];
            if (isalnum(c)) {
                dst[j++] = (char)tolower(c);
                prev_us = false;
            } else if (!prev_us && (c == ' ' || c == '_' || c == '-' || c == '.')) {
                dst[j++] = '_';
                prev_us = true;
            }
        }
    }
    while (j > 0u && dst[j - 1u] == '_') --j;
    dst[j] = '\0';
    if (j == 0u) copy_cstr(dst, cap, "prefab");
}

static bool contains_ci(const char *hay, const char *needle) {
    if (!needle || !needle[0]) return true;
    if (!hay || !hay[0]) return false;
    size_t nlen = strlen(needle);
    for (const char *p = hay; *p; ++p) {
        if (strncasecmp(p, needle, nlen) == 0) return true;
    }
    return false;
}

static float sample_terrain(EdPrefabTerrainFn fn, void *user, float x, float z) {
    float h = fn ? fn(user, x, z) : bow_terrain_height(x, z);
    return isfinite(h) ? h : 0.0f;
}

static float min_corner_terrain(EdPrefabTerrainFn fn, void *user,
                                float cx, float cz, float hx, float hz) {
    float m = sample_terrain(fn, user, cx, cz);
    const float sx[4] = { -hx,  hx, -hx,  hx };
    const float sz[4] = { -hz, -hz,  hz,  hz };
    for (int i = 0; i < 4; ++i) {
        float h = sample_terrain(fn, user, cx + sx[i], cz + sz[i]);
        if (h < m) m = h;
    }
    return m;
}

static float clamp_finite(float v, float lo, float hi, float fallback) {
    if (!isfinite(v)) return fallback;
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

static bool write_bytes_atomic(const char *path, const void *data, size_t len,
                               char *err, size_t err_cap) {
    if (!path || !path[0] || (!data && len > 0u)) {
        set_err(err, err_cap, "invalid path or data");
        return false;
    }
    @autoreleasepool {
        NSString *nsPath = [NSString stringWithUTF8String:path];
        if (!nsPath) {
            set_err(err, err_cap, "invalid UTF-8 path");
            return false;
        }
        NSString *dir = [nsPath stringByDeletingLastPathComponent];
        if (dir.length > 0) {
            NSError *mkErr = nil;
            BOOL ok = [[NSFileManager defaultManager] createDirectoryAtPath:dir
                                                withIntermediateDirectories:YES
                                                                 attributes:nil
                                                                      error:&mkErr];
            if (!ok) {
                set_err(err, err_cap, "mkdir failed: %s",
                        mkErr.localizedDescription.UTF8String ?: "unknown");
                return false;
            }
        }
    }

    char tmp[600];
    uint64_t seq = ++g_prefab_tmp_seq;
    int tn = snprintf(tmp, sizeof(tmp), "%s.tmp.%d.%llu",
                      path, (int)getpid(), (unsigned long long)seq);
    if (tn <= 0 || (size_t)tn >= sizeof(tmp)) {
        set_err(err, err_cap, "temp path too long");
        return false;
    }

    int fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL, 0644);
    if (fd < 0) {
        set_err(err, err_cap, "open tmp failed: %s", strerror(errno));
        return false;
    }

    const uint8_t *p = (const uint8_t *)data;
    size_t rem = len;
    while (rem > 0u) {
        ssize_t w = write(fd, p, rem);
        if (w < 0) {
            if (errno == EINTR) continue;
            int e = errno;
            close(fd);
            unlink(tmp);
            set_err(err, err_cap, "write failed: %s", strerror(e));
            return false;
        }
        p += (size_t)w;
        rem -= (size_t)w;
    }

#ifdef F_FULLFSYNC
    if (fcntl(fd, F_FULLFSYNC) != 0) {
        (void)fsync(fd);
    }
#else
    (void)fsync(fd);
#endif

    if (close(fd) != 0) {
        int e = errno;
        unlink(tmp);
        set_err(err, err_cap, "close failed: %s", strerror(e));
        return false;
    }

    if (rename(tmp, path) != 0) {
        int e = errno;
        unlink(tmp);
        set_err(err, err_cap, "rename failed: %s", strerror(e));
        return false;
    }
    return true;
}

static float json_f32(NSDictionary *d, NSString *key, float def) {
    id v = d[key];
    if ([v isKindOfClass:[NSNumber class]]) {
        float f = [(NSNumber *)v floatValue];
        return isfinite(f) ? f : def;
    }
    return def;
}

static uint32_t json_u32(NSDictionary *d, NSString *key, uint32_t def) {
    id v = d[key];
    if ([v isKindOfClass:[NSNumber class]]) {
        long long n = [(NSNumber *)v longLongValue];
        if (n < 0) return 0u;
        if (n > (long long)UINT32_MAX) return UINT32_MAX;
        return (uint32_t)n;
    }
    return def;
}

static bool json_bool(NSDictionary *d, NSString *key, bool def) {
    id v = d[key];
    if ([v isKindOfClass:[NSNumber class]]) {
        return [(NSNumber *)v boolValue] ? true : false;
    }
    return def;
}

static void json_str(NSDictionary *d, NSString *key, char *dst, size_t cap, const char *def) {
    id v = d[key];
    if ([v isKindOfClass:[NSString class]]) {
        copy_cstr(dst, cap, [(NSString *)v UTF8String]);
    } else {
        copy_cstr(dst, cap, def);
    }
}

static NSNumber *num_f(float v) {
    double r = round((double)v * 10000.0) / 10000.0;
    if (r == 0.0) r = 0.0; /* avoid -0.0 */
    return @(r);
}

/* -------------------------------------------------------------------------- */
/* 2. Kind Name Helpers                                                       */
/* -------------------------------------------------------------------------- */

const char *ed_prefabs_prop_kind_name(uint32_t kind) {
    switch (kind) {
        case PROP_PINE:    return "pine";
        case PROP_AUTUMN:  return "autumn";
        case PROP_BOULDER: return "boulder";
        case PROP_ARCH:    return "arch";
        case PROP_STONE:   return "stone";
        case PROP_TARGET:  return "target";
        default:           return "stone";
    }
}

bool ed_prefabs_parse_prop_kind(const char *s, uint32_t *out_kind) {
    if (!s || !s[0] || !out_kind) return false;
    if (strcasecmp(s, "pine") == 0)    { *out_kind = PROP_PINE;    return true; }
    if (strcasecmp(s, "autumn") == 0)  { *out_kind = PROP_AUTUMN;  return true; }
    if (strcasecmp(s, "boulder") == 0) { *out_kind = PROP_BOULDER; return true; }
    if (strcasecmp(s, "arch") == 0)    { *out_kind = PROP_ARCH;    return true; }
    if (strcasecmp(s, "stone") == 0)   { *out_kind = PROP_STONE;   return true; }
    if (strcasecmp(s, "target") == 0)  { *out_kind = PROP_TARGET;  return true; }
    return false;
}

const char *ed_prefabs_plat_kind_name(uint32_t kind) {
    switch (kind) {
        case PLAT_TOWER:   return "tower";
        case PLAT_STEP:    return "step";
        case PLAT_BRIDGE:  return "bridge";
        case PLAT_JUMPPAD: return "jumppad";
        default:           return "step";
    }
}

bool ed_prefabs_parse_plat_kind(const char *s, uint32_t *out_kind) {
    if (!s || !s[0] || !out_kind) return false;
    if (strcasecmp(s, "tower") == 0)   { *out_kind = PLAT_TOWER;   return true; }
    if (strcasecmp(s, "step") == 0)    { *out_kind = PLAT_STEP;    return true; }
    if (strcasecmp(s, "bridge") == 0)  { *out_kind = PLAT_BRIDGE;  return true; }
    if (strcasecmp(s, "jumppad") == 0) { *out_kind = PLAT_JUMPPAD; return true; }
    return false;
}

static bool parse_prop_kind_obj(id obj, uint32_t *out) {
    if ([obj isKindOfClass:[NSString class]]) {
        return ed_prefabs_parse_prop_kind([(NSString *)obj UTF8String], out);
    }
    if ([obj isKindOfClass:[NSNumber class]]) {
        long long v = [(NSNumber *)obj longLongValue];
        if (v >= 0 && v < (long long)PROP_KIND_COUNT) {
            *out = (uint32_t)v;
            return true;
        }
    }
    return false;
}

static bool parse_plat_kind_obj(id obj, uint32_t *out) {
    if ([obj isKindOfClass:[NSString class]]) {
        return ed_prefabs_parse_plat_kind([(NSString *)obj UTF8String], out);
    }
    if ([obj isKindOfClass:[NSNumber class]]) {
        long long v = [(NSNumber *)obj longLongValue];
        if (v >= 0 && v <= (long long)PLAT_JUMPPAD) {
            *out = (uint32_t)v;
            return true;
        }
    }
    return false;
}

static uint32_t parse_plat_flags_obj(id obj) {
    if ([obj isKindOfClass:[NSNumber class]]) {
        long long v = [(NSNumber *)obj longLongValue];
        return v > 0 ? (uint32_t)v : 0u;
    }
    if ([obj isKindOfClass:[NSArray class]]) {
        uint32_t mask = 0u;
        for (id item in (NSArray *)obj) {
            if (![item isKindOfClass:[NSString class]]) continue;
            const char *s = [(NSString *)item UTF8String];
            if (!s) continue;
            if (strcasecmp(s, "block_creatures") == 0) mask |= PLAT_FLAG_BLOCK_CREATURES;
            else if (strcasecmp(s, "has_braziers") == 0) mask |= PLAT_FLAG_HAS_BRAZIERS;
        }
        return mask;
    }
    return 0u;
}

/* -------------------------------------------------------------------------- */
/* 3. Bounds, Authoring & Atomic JSON Load/Save                               */
/* -------------------------------------------------------------------------- */

void ed_prefabs_recompute_bounds(EdPrefab *pf) {
    if (!pf) return;
    float max_r = 0.0f;
    for (uint32_t i = 0u; i < pf->prop_count && i < ED_PREFAB_MAX_PROPS; ++i) {
        const EdPrefabProp *p = &pf->props[i];
        float pad = (p->kind == PROP_ARCH) ? (4.0f * p->scale) : fmaxf(p->radius, 0.5f * p->scale);
        float r = hypotf(p->dx, p->dz) + pad;
        if (r > max_r) max_r = r;
    }
    for (uint32_t i = 0u; i < pf->plat_count && i < ED_PREFAB_MAX_PLATS; ++i) {
        const EdPrefabPlatform *pl = &pf->plats[i];
        float r = hypotf(pl->dx, pl->dz) + hypotf(pl->hx, pl->hz);
        if (r > max_r) max_r = r;
    }
    pf->bounds_radius = max_r;
}

bool ed_prefabs_load_file(const char *path, EdPrefab *out, char *err, size_t err_cap) {
    if (!path || !path[0] || !out) {
        set_err(err, err_cap, "null path or output");
        return false;
    }
    @autoreleasepool {
        NSString *nsPath = [NSString stringWithUTF8String:path];
        if (!nsPath) {
            set_err(err, err_cap, "invalid UTF-8 path");
            return false;
        }
        NSError *ioErr = nil;
        NSData *data = [NSData dataWithContentsOfFile:nsPath options:0 error:&ioErr];
        if (!data) {
            set_err(err, err_cap, "read failed: %s",
                    ioErr.localizedDescription.UTF8String ?: "unknown");
            return false;
        }
        NSError *jsErr = nil;
        id root = [NSJSONSerialization JSONObjectWithData:data options:0 error:&jsErr];
        if (![root isKindOfClass:[NSDictionary class]]) {
            set_err(err, err_cap, "invalid JSON object: %s",
                    jsErr.localizedDescription.UTF8String ?: "root not object");
            return false;
        }
        NSDictionary *d = (NSDictionary *)root;
        uint32_t schema = json_u32(d, @"schema", ED_PREFAB_SCHEMA);
        if (schema != ED_PREFAB_SCHEMA) {
            set_err(err, err_cap, "unsupported schema %u (expected %u)",
                    schema, ED_PREFAB_SCHEMA);
            return false;
        }

        EdPrefab pf;
        memset(&pf, 0, sizeof(pf));
        pf.schema = schema;
        pf.default_sink = clamp_finite(json_f32(d, @"default_sink", ED_PREFAB_DEFAULT_SINK),
                                       0.0f, 16.0f, ED_PREFAB_DEFAULT_SINK);
        pf.conform_default = json_bool(d, @"conform_terrain", true);
        copy_cstr(pf.path, sizeof(pf.path), path);

        NSString *base = [[nsPath lastPathComponent] stringByDeletingPathExtension];
        if ([base hasSuffix:@".prefab"]) {
            base = [base substringToIndex:base.length - 7u];
        }
        const char *fallback_id = base.UTF8String ?: "prefab";
        json_str(d, @"id", pf.id, sizeof(pf.id), fallback_id);
        if (!pf.id[0]) slugify_id(pf.id, sizeof(pf.id), fallback_id);
        json_str(d, @"name", pf.name, sizeof(pf.name), pf.id);
        json_str(d, @"category", pf.category, sizeof(pf.category), "General");
        json_str(d, @"description", pf.description, sizeof(pf.description), "");

        id propsObj = d[@"props"];
        if ([propsObj isKindOfClass:[NSArray class]]) {
            for (id item in (NSArray *)propsObj) {
                if (pf.prop_count >= ED_PREFAB_MAX_PROPS) break;
                if (![item isKindOfClass:[NSDictionary class]]) continue;
                NSDictionary *pd = (NSDictionary *)item;
                uint32_t kind = PROP_STONE;
                if (!parse_prop_kind_obj(pd[@"kind"], &kind)) {
                    set_err(err, err_cap, "invalid prop kind at index %u", pf.prop_count);
                    return false;
                }
                EdPrefabProp *p = &pf.props[pf.prop_count++];
                p->kind   = kind;
                p->dx     = json_f32(pd, @"dx", json_f32(pd, @"x", 0.0f));
                p->dy     = json_f32(pd, @"dy", json_f32(pd, @"y", 0.0f));
                p->dz     = json_f32(pd, @"dz", json_f32(pd, @"z", 0.0f));
                p->scale  = clamp_finite(json_f32(pd, @"scale", 1.0f), 0.1f, 10.0f, 1.0f);
                p->yaw    = json_f32(pd, @"yaw", 0.0f);
                p->tint   = clamp_finite(json_f32(pd, @"tint", 0.5f), 0.0f, 1.0f, 0.5f);
                p->radius = clamp_finite(json_f32(pd, @"radius",
                                                  kind == PROP_ARCH ? 0.0f : 0.65f),
                                         0.0f, 20.0f, 0.65f);
            }
        }

        id platsObj = d[@"platforms"];
        if ([platsObj isKindOfClass:[NSArray class]]) {
            for (id item in (NSArray *)platsObj) {
                if (pf.plat_count >= ED_PREFAB_MAX_PLATS) break;
                if (![item isKindOfClass:[NSDictionary class]]) continue;
                NSDictionary *pd = (NSDictionary *)item;
                uint32_t kind = PLAT_STEP;
                if (!parse_plat_kind_obj(pd[@"kind"], &kind)) {
                    set_err(err, err_cap, "invalid platform kind at index %u", pf.plat_count);
                    return false;
                }
                EdPrefabPlatform *pl = &pf.plats[pf.plat_count++];
                pl->kind       = kind;
                pl->dx         = json_f32(pd, @"dx", json_f32(pd, @"cx", 0.0f));
                pl->dz         = json_f32(pd, @"dz", json_f32(pd, @"cz", 0.0f));
                pl->top_dy     = json_f32(pd, @"top_dy", json_f32(pd, @"top_y", 1.0f));
                pl->base_dy    = json_f32(pd, @"base_dy", -pf.default_sink);
                pl->hx         = clamp_finite(json_f32(pd, @"hx", 1.0f), 0.2f, 40.0f, 1.0f);
                pl->hz         = clamp_finite(json_f32(pd, @"hz", 1.0f), 0.2f, 40.0f, 1.0f);
                float def_dt   = (kind == PLAT_BRIDGE) ? 0.75f : (kind == PLAT_JUMPPAD ? 0.25f : 0.0f);
                pl->deck_thick = clamp_finite(json_f32(pd, @"deck_thick", def_dt), 0.0f, 8.0f, def_dt);
                pl->launch_vy  = json_f32(pd, @"launch_vy", 0.0f);
                pl->nudge_x    = json_f32(pd, @"nudge_x", 0.0f);
                pl->nudge_z    = json_f32(pd, @"nudge_z", 0.0f);
                pl->flags      = parse_plat_flags_obj(pd[@"flags"]);
                bool def_lvl   = (kind == PLAT_BRIDGE);
                pl->keep_level = json_bool(pd, @"keep_level", def_lvl) ? 1u : 0u;
            }
        }

        ed_prefabs_recompute_bounds(&pf);
        *out = pf;
        return true;
    }
}

bool ed_prefabs_save_file(const char *path, const EdPrefab *pf, char *err, size_t err_cap) {
    if (!path || !path[0] || !pf) {
        set_err(err, err_cap, "null path or prefab");
        return false;
    }
    @autoreleasepool {
        NSMutableArray *propsArr = [NSMutableArray arrayWithCapacity:pf->prop_count];
        for (uint32_t i = 0u; i < pf->prop_count && i < ED_PREFAB_MAX_PROPS; ++i) {
            const EdPrefabProp *p = &pf->props[i];
            [propsArr addObject:@{
                @"kind":   [NSString stringWithUTF8String:ed_prefabs_prop_kind_name(p->kind)],
                @"dx":     num_f(p->dx),
                @"dy":     num_f(p->dy),
                @"dz":     num_f(p->dz),
                @"scale":  num_f(p->scale),
                @"yaw":    num_f(p->yaw),
                @"tint":   num_f(p->tint),
                @"radius": num_f(p->radius),
            }];
        }

        NSMutableArray *platsArr = [NSMutableArray arrayWithCapacity:pf->plat_count];
        for (uint32_t i = 0u; i < pf->plat_count && i < ED_PREFAB_MAX_PLATS; ++i) {
            const EdPrefabPlatform *pl = &pf->plats[i];
            NSMutableArray *flagNames = [NSMutableArray array];
            if (pl->flags & PLAT_FLAG_BLOCK_CREATURES) [flagNames addObject:@"block_creatures"];
            if (pl->flags & PLAT_FLAG_HAS_BRAZIERS)    [flagNames addObject:@"has_braziers"];
            [platsArr addObject:@{
                @"kind":       [NSString stringWithUTF8String:ed_prefabs_plat_kind_name(pl->kind)],
                @"dx":         num_f(pl->dx),
                @"dz":         num_f(pl->dz),
                @"top_dy":     num_f(pl->top_dy),
                @"base_dy":    num_f(pl->base_dy),
                @"hx":         num_f(pl->hx),
                @"hz":         num_f(pl->hz),
                @"deck_thick": num_f(pl->deck_thick),
                @"launch_vy":  num_f(pl->launch_vy),
                @"nudge_x":    num_f(pl->nudge_x),
                @"nudge_z":    num_f(pl->nudge_z),
                @"flags":      flagNames,
                @"keep_level": @(pl->keep_level != 0u),
            }];
        }

        NSDictionary *root = @{
            @"schema":          @(ED_PREFAB_SCHEMA),
            @"id":              [NSString stringWithUTF8String:pf->id[0] ? pf->id : "prefab"] ?: @"prefab",
            @"name":            [NSString stringWithUTF8String:pf->name[0] ? pf->name : pf->id] ?: @"Prefab",
            @"category":        [NSString stringWithUTF8String:pf->category[0] ? pf->category : "General"] ?: @"General",
            @"description":     [NSString stringWithUTF8String:pf->description] ?: @"",
            @"default_sink":    num_f(pf->default_sink >= 0.0f ? pf->default_sink : ED_PREFAB_DEFAULT_SINK),
            @"conform_terrain": @(pf->conform_default),
            @"props":           propsArr,
            @"platforms":       platsArr,
        };

        NSJSONWritingOptions opts = NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys;
        NSError *jsErr = nil;
        NSData *data = [NSJSONSerialization dataWithJSONObject:root options:opts error:&jsErr];
        if (!data) {
            set_err(err, err_cap, "JSON encode failed: %s",
                    jsErr.localizedDescription.UTF8String ?: "unknown");
            return false;
        }
        NSMutableData *buf = [data mutableCopy];
        const char nl = '\n';
        [buf appendBytes:&nl length:1u];
        return write_bytes_atomic(path, buf.bytes, (size_t)buf.length, err, err_cap);
    }
}

bool ed_prefabs_create_from_selection(EdPrefab *out,
                                      const char *id,
                                      const char *name,
                                      const char *category,
                                      const BowProp *props, uint32_t prop_count,
                                      const BowPlatform *plats, uint32_t plat_count,
                                      EdPrefabTerrainFn terrain_fn, void *terrain_user,
                                      bool relative_to_terrain) {
    if (!out) return false;
    uint32_t np = (props && prop_count > 0u) ? prop_count : 0u;
    uint32_t nl = (plats && plat_count > 0u) ? plat_count : 0u;
    if (np == 0u && nl == 0u) return false;
    if (np > ED_PREFAB_MAX_PROPS) np = ED_PREFAB_MAX_PROPS;
    if (nl > ED_PREFAB_MAX_PLATS) nl = ED_PREFAB_MAX_PLATS;

    /* Compute horizontal centroid & minimum Y */
    double sx = 0.0, sz = 0.0;
    float min_y = 1e30f;
    for (uint32_t i = 0u; i < np; ++i) {
        sx += (double)props[i].x;
        sz += (double)props[i].z;
        if (props[i].y < min_y) min_y = props[i].y;
    }
    for (uint32_t i = 0u; i < nl; ++i) {
        sx += (double)plats[i].cx;
        sz += (double)plats[i].cz;
        if (plats[i].top_y < min_y) min_y = plats[i].top_y;
    }
    double inv = 1.0 / (double)(np + nl);
    float ox = (float)(sx * inv);
    float oz = (float)(sz * inv);
    float anchor_y = relative_to_terrain
        ? sample_terrain(terrain_fn, terrain_user, ox, oz)
        : (isfinite(min_y) ? min_y : 0.0f);

    memset(out, 0, sizeof(*out));
    out->schema = ED_PREFAB_SCHEMA;
    out->default_sink = ED_PREFAB_DEFAULT_SINK;
    out->conform_default = relative_to_terrain;
    out->dirty = true;

    const char *disp = (name && name[0]) ? name : ((id && id[0]) ? id : "Custom Prefab");
    copy_cstr(out->name, sizeof(out->name), disp);
    slugify_id(out->id, sizeof(out->id), (id && id[0]) ? id : disp);
    copy_cstr(out->category, sizeof(out->category),
              (category && category[0]) ? category : "Custom");

    for (uint32_t i = 0u; i < np; ++i) {
        const BowProp *sp = &props[i];
        float ref_y = relative_to_terrain
            ? sample_terrain(terrain_fn, terrain_user, sp->x, sp->z)
            : anchor_y;
        EdPrefabProp *dp = &out->props[out->prop_count++];
        dp->dx     = sp->x - ox;
        dp->dy     = sp->y - ref_y;
        dp->dz     = sp->z - oz;
        dp->scale  = sp->scale > 0.0f ? sp->scale : 1.0f;
        dp->yaw    = sp->yaw;
        dp->kind   = sp->kind < PROP_KIND_COUNT ? sp->kind : PROP_STONE;
        dp->tint   = sp->tint;
        dp->radius = sp->radius;
    }

    for (uint32_t i = 0u; i < nl; ++i) {
        const BowPlatform *sp = &plats[i];
        bool lvl = (sp->kind == PLAT_BRIDGE);
        float ref_y = (relative_to_terrain && !lvl)
            ? sample_terrain(terrain_fn, terrain_user, sp->cx, sp->cz)
            : anchor_y;
        EdPrefabPlatform *dp = &out->plats[out->plat_count++];
        dp->dx         = sp->cx - ox;
        dp->dz         = sp->cz - oz;
        dp->top_dy     = sp->top_y - ref_y;
        dp->base_dy    = sp->base_y - ref_y;
        dp->hx         = sp->hx;
        dp->hz         = sp->hz;
        dp->deck_thick = sp->deck_thick;
        dp->kind       = sp->kind <= PLAT_JUMPPAD ? sp->kind : PLAT_STEP;
        dp->launch_vy  = sp->launch_vy;
        dp->nudge_x    = sp->nudge_x;
        dp->nudge_z    = sp->nudge_z;
        dp->flags      = sp->flags;
        dp->keep_level = lvl ? 1u : 0u;
    }

    ed_prefabs_recompute_bounds(out);
    return true;
}

/* -------------------------------------------------------------------------- */
/* 4. Library Lifecycle                                                       */
/* -------------------------------------------------------------------------- */

static int cmp_prefab_name(const void *a, const void *b) {
    const EdPrefab *pa = (const EdPrefab *)a;
    const EdPrefab *pb = (const EdPrefab *)b;
    return strcasecmp(pa->name, pb->name);
}

void ed_prefabs_init(EdPrefabLib *lib, const char *prefabs_dir) {
    if (!lib) return;
    memset(lib, 0, sizeof(*lib));
    copy_cstr(lib->dir, sizeof(lib->dir),
              (prefabs_dir && prefabs_dir[0]) ? prefabs_dir : "assets/prefabs");
    lib->selected = -1;
    lib->stamp_yaw_deg = 0.0f;
    lib->stamp_scale = 1.0f;
    lib->stamp_sink = ED_PREFAB_DEFAULT_SINK;
    lib->stamp_prop_sink = 0.0f;
    lib->conform_terrain = true;
    lib->snap_yaw_90 = false;
    copy_cstr(lib->new_cat, sizeof(lib->new_cat), "Custom");
}

uint32_t ed_prefabs_scan(EdPrefabLib *lib) {
    if (!lib) return 0u;
    char prev_id[48];
    prev_id[0] = '\0';
    if (lib->selected >= 0 && (uint32_t)lib->selected < lib->count) {
        copy_cstr(prev_id, sizeof(prev_id), lib->items[lib->selected].id);
    }

    lib->count = 0u;
    lib->selected = -1;
    lib->confirm_delete = false;

    uint32_t bad = 0u;
    @autoreleasepool {
        NSString *nsDir = [NSString stringWithUTF8String:lib->dir];
        if (!nsDir) return 0u;
        NSError *err = nil;
        NSArray<NSString *> *entries =
            [[NSFileManager defaultManager] contentsOfDirectoryAtPath:nsDir error:&err];
        if (!entries) {
            set_status(lib, false, "No prefabs dir yet (%s)", lib->dir);
            return 0u;
        }
        for (NSString *fn in entries) {
            if (lib->count >= ED_PREFAB_MAX_ITEMS) break;
            if (![fn hasSuffix:@".prefab.json"]) continue;
            NSString *full = [nsDir stringByAppendingPathComponent:fn];
            char ebuf[128] = {0};
            EdPrefab pf;
            if (ed_prefabs_load_file(full.UTF8String, &pf, ebuf, sizeof(ebuf))) {
                lib->items[lib->count++] = pf;
            } else {
                ++bad;
            }
        }
    }

    if (lib->count > 1u) {
        qsort(lib->items, lib->count, sizeof(EdPrefab), cmp_prefab_name);
    }
    if (prev_id[0]) {
        lib->selected = ed_prefabs_find(lib, prev_id);
    }
    if (lib->selected < 0 && lib->count > 0u) {
        lib->selected = 0;
        lib->stamp_sink = lib->items[0].default_sink;
        lib->conform_terrain = lib->items[0].conform_default;
    }
    if (bad > 0u) {
        set_status(lib, true, "Loaded %u prefabs (%u failed)", lib->count, bad);
    } else {
        set_status(lib, false, "Loaded %u prefabs", lib->count);
    }
    return lib->count;
}

int32_t ed_prefabs_find(const EdPrefabLib *lib, const char *id_or_name) {
    if (!lib || !id_or_name || !id_or_name[0]) return -1;
    for (uint32_t i = 0u; i < lib->count; ++i) {
        if (strcasecmp(lib->items[i].id, id_or_name) == 0 ||
            strcasecmp(lib->items[i].name, id_or_name) == 0) {
            return (int32_t)i;
        }
    }
    return -1;
}

const EdPrefab *ed_prefabs_get(const EdPrefabLib *lib, int32_t idx) {
    if (!lib || idx < 0 || (uint32_t)idx >= lib->count) return NULL;
    return &lib->items[idx];
}

bool ed_prefabs_add_and_save(EdPrefabLib *lib, const EdPrefab *pf, char *err, size_t err_cap) {
    if (!lib || !pf) {
        set_err(err, err_cap, "null lib or prefab");
        return false;
    }
    EdPrefab copy = *pf;
    if (!copy.id[0]) slugify_id(copy.id, sizeof(copy.id), copy.name);
    if (!copy.name[0]) copy_cstr(copy.name, sizeof(copy.name), copy.id);
    int n = snprintf(copy.path, sizeof(copy.path), "%s/%s.prefab.json", lib->dir, copy.id);
    if (n <= 0 || (size_t)n >= sizeof(copy.path)) {
        set_err(err, err_cap, "prefab path too long");
        return false;
    }
    ed_prefabs_recompute_bounds(&copy);
    if (!ed_prefabs_save_file(copy.path, &copy, err, err_cap)) {
        return false;
    }
    copy.dirty = false;

    int32_t existing = ed_prefabs_find(lib, copy.id);
    if (existing >= 0) {
        lib->items[existing] = copy;
        lib->selected = existing;
        return true;
    }
    if (lib->count >= ED_PREFAB_MAX_ITEMS) {
        set_err(err, err_cap, "saved to disk, library full (%u)", ED_PREFAB_MAX_ITEMS);
        return false;
    }
    lib->items[lib->count++] = copy;
    qsort(lib->items, lib->count, sizeof(EdPrefab), cmp_prefab_name);
    lib->selected = ed_prefabs_find(lib, copy.id);
    return true;
}

bool ed_prefabs_delete_item(EdPrefabLib *lib, uint32_t idx, char *err, size_t err_cap) {
    if (!lib || idx >= lib->count) {
        set_err(err, err_cap, "index out of range");
        return false;
    }
    const char *path = lib->items[idx].path;
    if (path[0] && unlink(path) != 0 && errno != ENOENT) {
        set_err(err, err_cap, "unlink failed: %s", strerror(errno));
        return false;
    }
    for (uint32_t i = idx + 1u; i < lib->count; ++i) {
        lib->items[i - 1u] = lib->items[i];
    }
    lib->count--;
    if (lib->count == 0u) lib->selected = -1;
    else if (lib->selected >= (int32_t)lib->count) lib->selected = (int32_t)lib->count - 1;
    lib->confirm_delete = false;
    return true;
}

/* -------------------------------------------------------------------------- */
/* 5. Transform & Terrain-Conforming Stamp Evaluation                         */
/* -------------------------------------------------------------------------- */

void ed_prefabs_default_opts(EdPrefabStampOpts *opts, float x, float z) {
    if (!opts) return;
    memset(opts, 0, sizeof(*opts));
    opts->origin_x = x;
    opts->origin_z = z;
    opts->scale = 1.0f;
    opts->base_y_sink = -1.0f; /* use prefab default */
    opts->conform_terrain = true;
}

void ed_prefabs_eval_stamp(const EdPrefab *pf,
                           const EdPrefabStampOpts *opts,
                           BowProp *out_props, uint32_t max_props,
                           BowPlatform *out_plats, uint32_t max_plats,
                           EdPrefabStampResult *out_res) {
    EdPrefabStampResult res = { 0u, 0u, 0u, 0u };
    if (!pf || !opts) {
        if (out_res) *out_res = res;
        return;
    }

    float sc = (isfinite(opts->scale) && opts->scale > 0.01f) ? opts->scale : 1.0f;
    float yaw = isfinite(opts->yaw_rad) ? opts->yaw_rad : 0.0f;
    if (opts->snap_yaw_90) {
        yaw = roundf(yaw / kHalfPi) * kHalfPi;
    }
    /* Right-handed Y-up matching bow_core: +Z -> (sin yaw, cos yaw). */
    float cy = cosf(yaw);
    float sy = sinf(yaw);
    float acy = fabsf(cy);
    float asy = fabsf(sy);

    float sink = (isfinite(opts->base_y_sink) && opts->base_y_sink >= 0.0f)
        ? opts->base_y_sink
        : (pf->default_sink >= 0.0f ? pf->default_sink : ED_PREFAB_DEFAULT_SINK);
    float psink = isfinite(opts->prop_sink) ? opts->prop_sink : 0.0f;

    float anchor_y = opts->use_origin_y
        ? opts->origin_y
        : sample_terrain(opts->terrain_fn, opts->terrain_user, opts->origin_x, opts->origin_z);

    for (uint32_t i = 0u; i < pf->prop_count && i < ED_PREFAB_MAX_PROPS; ++i) {
        if (!out_props || res.props_added >= max_props) {
            res.props_dropped++;
            continue;
        }
        const EdPrefabProp *sp = &pf->props[i];
        float lx = sp->dx * sc;
        float lz = sp->dz * sc;
        float wx = opts->origin_x + (lx * cy + lz * sy);
        float wz = opts->origin_z + (-lx * sy + lz * cy);
        float ref_y = opts->conform_terrain
            ? sample_terrain(opts->terrain_fn, opts->terrain_user, wx, wz)
            : anchor_y;
        float wy = ref_y + sp->dy * sc - psink;
        float wyaw = sp->yaw + yaw;
        while (wyaw > kPi)  wyaw -= 2.0f * kPi;
        while (wyaw < -kPi) wyaw += 2.0f * kPi;

        BowProp *dp = &out_props[res.props_added++];
        dp->x      = wx;
        dp->y      = wy;
        dp->z      = wz;
        dp->scale  = sp->scale * sc;
        dp->yaw    = wyaw;
        dp->kind   = sp->kind < PROP_KIND_COUNT ? sp->kind : PROP_STONE;
        dp->tint   = sp->tint;
        dp->radius = sp->radius * sc;
    }

    for (uint32_t i = 0u; i < pf->plat_count && i < ED_PREFAB_MAX_PLATS; ++i) {
        if (!out_plats || res.plats_added >= max_plats) {
            res.plats_dropped++;
            continue;
        }
        const EdPrefabPlatform *sp = &pf->plats[i];
        float lx = sp->dx * sc;
        float lz = sp->dz * sc;
        float wx = opts->origin_x + (lx * cy + lz * sy);
        float wz = opts->origin_z + (-lx * sy + lz * cy);
        float shx = sp->hx * sc;
        float shz = sp->hz * sc;
        /* Exact swap at 90-deg steps; conservative AABB at arbitrary yaw. */
        float whx = acy * shx + asy * shz;
        float whz = asy * shx + acy * shz;

        bool per_item_y = opts->conform_terrain && (sp->keep_level == 0u);
        float ref_y = per_item_y
            ? sample_terrain(opts->terrain_fn, opts->terrain_user, wx, wz)
            : anchor_y;
        float top_y = ref_y + sp->top_dy * sc;
        float base_y;
        if (opts->conform_terrain) {
            float min_th = min_corner_terrain(opts->terrain_fn, opts->terrain_user,
                                              wx, wz, whx, whz);
            base_y = min_th - sink;
        } else {
            base_y = anchor_y + sp->base_dy * sc - sink;
        }
        if (base_y > top_y - 0.1f) base_y = top_y - 0.1f;

        float vscale = sqrtf(sc); /* preserves jump-pad arc reach under uniform scale */
        float nx = (sp->nudge_x * cy + sp->nudge_z * sy) * vscale;
        float nz = (-sp->nudge_x * sy + sp->nudge_z * cy) * vscale;

        BowPlatform *dp = &out_plats[res.plats_added++];
        dp->cx         = wx;
        dp->top_y      = top_y;
        dp->cz         = wz;
        dp->base_y     = base_y;
        dp->hx         = whx;
        dp->hz         = whz;
        dp->deck_thick = sp->deck_thick * sc;
        dp->kind       = sp->kind <= PLAT_JUMPPAD ? sp->kind : PLAT_STEP;
        dp->launch_vy  = sp->launch_vy * vscale;
        dp->nudge_x    = nx;
        dp->nudge_z    = nz;
        dp->flags      = sp->flags;
    }

    if (out_res) *out_res = res;
}

bool ed_prefabs_stamp_append(const EdPrefab *pf,
                             const EdPrefabStampOpts *opts,
                             BowProp *io_props, uint32_t *io_prop_count, uint32_t prop_cap,
                             BowPlatform *io_plats, uint32_t *io_plat_count, uint32_t plat_cap,
                             EdPrefabStampResult *out_res) {
    if (!pf || !opts) return false;
    uint32_t pcur = (io_props && io_prop_count) ? *io_prop_count : 0u;
    uint32_t lcur = (io_plats && io_plat_count) ? *io_plat_count : 0u;
    uint32_t pfree = (io_props && io_prop_count && pcur < prop_cap) ? (prop_cap - pcur) : 0u;
    uint32_t lfree = (io_plats && io_plat_count && lcur < plat_cap) ? (plat_cap - lcur) : 0u;

    EdPrefabStampResult res = { 0u, 0u, 0u, 0u };
    ed_prefabs_eval_stamp(pf, opts,
                          pfree > 0u ? (io_props + pcur) : NULL, pfree,
                          lfree > 0u ? (io_plats + lcur) : NULL, lfree,
                          &res);
    if (io_prop_count) *io_prop_count = pcur + res.props_added;
    if (io_plat_count) *io_plat_count = lcur + res.plats_added;
    if (out_res) *out_res = res;
    return (res.props_added + res.plats_added) > 0u;
}

/* -------------------------------------------------------------------------- */
/* 6. Compact ed_ui Panel Widget Block                                        */
/* -------------------------------------------------------------------------- */

EdPrefabPanelAction ed_prefabs_draw_panel(EdPrefabLib *lib, const EdPrefabPanelCtx *ctx) {
    if (!lib) return ED_PREFAB_ACT_NONE;
    EdPrefabPanelAction act = ED_PREFAB_ACT_NONE;

    ed_ui_push_id_str("ed_prefabs");
    if (!ed_ui_section("Prefabs & Stamps", true)) {
        ed_ui_pop_id();
        return act;
    }

    /* Search + Reload row */
    static const float kSearchW[2] = { 0.72f, 0.28f };
    ed_ui_row_begin(2, kSearchW);
    (void)ed_ui_search_box("##pf_search", lib->search, sizeof(lib->search), "Filter prefabs...");
    if (ed_ui_button("Reload", ED_BTN_GHOST)) {
        (void)ed_prefabs_scan(lib);
        act = ED_PREFAB_ACT_RELOADED;
    }
    ed_ui_row_end();

    /* Collect unique categories (up to 7 + All) */
    const char *cats[8];
    int cat_count = 1;
    cats[0] = "All";
    for (uint32_t i = 0u; i < lib->count && cat_count < 8; ++i) {
        const char *c = lib->items[i].category;
        if (!c[0]) continue;
        bool dup = false;
        for (int k = 1; k < cat_count; ++k) {
            if (strcasecmp(cats[k], c) == 0) { dup = true; break; }
        }
        if (!dup) cats[cat_count++] = c;
    }
    if (lib->cat_filter < 0 || lib->cat_filter >= cat_count) lib->cat_filter = 0;
    if (cat_count > 1) {
        (void)ed_ui_dropdown("Category", &lib->cat_filter, cats, cat_count);
    }

    /* Build filtered index list */
    uint32_t vis[ED_PREFAB_MAX_ITEMS];
    int vis_n = 0;
    const char *want_cat = (lib->cat_filter > 0) ? cats[lib->cat_filter] : NULL;
    for (uint32_t i = 0u; i < lib->count; ++i) {
        const EdPrefab *pf = &lib->items[i];
        if (want_cat && strcasecmp(pf->category, want_cat) != 0) continue;
        if (!contains_ci(pf->name, lib->search) &&
            !contains_ci(pf->id, lib->search) &&
            !contains_ci(pf->category, lib->search)) {
            continue;
        }
        vis[vis_n++] = i;
    }

    /* Virtualized prefab list */
    const float row_h = 22.0f;
    const float view_h = fminf(136.0f, fmaxf(66.0f, (float)(vis_n > 0 ? vis_n : 1) * row_h + 4.0f));
    const EdInput *in = ed_ui_get_input();
    EdListRange lr = ed_ui_list_begin("##pf_list", vis_n, row_h, view_h);
    for (int32_t r = lr.first; r < lr.last && r < vis_n; ++r) {
        uint32_t idx = vis[r];
        const EdPrefab *pf = &lib->items[idx];
        bool sel = ((int32_t)idx == lib->selected);
        EdRect rr = ed_ui_next_rect(row_h);
        bool hov = in && ed_ui_rect_contains(rr, in->mx, in->my);
        if (sel) {
            ed_ui_draw_rect(rr, 3.0f, 0x335E9EFFu, ED_COL_ACCENT, 1.0f);
        } else if (hov) {
            ed_ui_draw_rect(rr, 3.0f, ED_COL_HOVER, 0u, 0.0f);
        }
        if (hov && (in->pressed & ED_MB_LEFT)) {
            lib->selected = (int32_t)idx;
            lib->stamp_sink = pf->default_sink;
            lib->conform_terrain = pf->conform_default;
            lib->confirm_delete = false;
        }
        char meta[32];
        snprintf(meta, sizeof(meta), "%up %uL", pf->prop_count, pf->plat_count);
        float mw = ed_ui_measure_text(meta, ED_FONT_MONO) + 8.0f;
        EdRect name_r = { rr.x + 6.0f, rr.y, fmaxf(10.0f, rr.w - mw - 10.0f), rr.h };
        EdRect meta_r = { rr.x + rr.w - mw - 4.0f, rr.y, mw, rr.h };
        ed_ui_label_at(name_r, pf->name, sel ? ED_FONT_UI_SEMI : ED_FONT_UI,
                       sel ? ED_COL_TEXT_PRIMARY : ED_COL_TEXT_SECONDARY, -1);
        ed_ui_label_at(meta_r, meta, ED_FONT_MONO, ED_COL_TEXT_MUTED, 1);
    }
    ed_ui_list_end();

    const EdPrefab *sel_pf = ed_prefabs_get(lib, lib->selected);
    if (sel_pf) {
        if (sel_pf->description[0]) {
            ed_ui_label(sel_pf->description, ED_FONT_UI_SM, ED_COL_TEXT_MUTED);
        }
        ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_SECONDARY,
                        "r=%.1fm  props=%u  plats=%u",
                        (double)(sel_pf->bounds_radius * lib->stamp_scale),
                        sel_pf->prop_count, sel_pf->plat_count);

        /* Transform & snap controls */
        (void)ed_ui_slider_f32("Yaw (deg)", &lib->stamp_yaw_deg, -180.0f, 180.0f, "%.0f", 0.0f);
        (void)ed_ui_slider_f32("Scale", &lib->stamp_scale, 0.4f, 2.5f, "%.2f", 1.0f);
        (void)ed_ui_drag_f32("Base Sink", &lib->stamp_sink, 0.05f, 0.0f, 8.0f, "%.2f m",
                             sel_pf->default_sink);
        (void)ed_ui_drag_f32("Prop Sink", &lib->stamp_prop_sink, 0.02f, -1.0f, 2.0f, "%.2f m", 0.0f);

        static const float kHalfW[2] = { 0.52f, 0.48f };
        ed_ui_row_begin(2, kHalfW);
        (void)ed_ui_checkbox("Conform Y", &lib->conform_terrain);
        (void)ed_ui_checkbox("Snap 90", &lib->snap_yaw_90);
        ed_ui_row_end();

        /* 1-click Stamp + Rotate +90 + Delete */
        static const float kActW[3] = { 0.52f, 0.24f, 0.24f };
        ed_ui_row_begin(3, kActW);
        if (ed_ui_button("Stamp", ED_BTN_PRIMARY) && ctx) {
            EdPrefabStampOpts opts;
            ed_prefabs_default_opts(&opts, ctx->stamp_x, ctx->stamp_z);
            opts.origin_y        = ctx->stamp_y;
            opts.use_origin_y    = ctx->use_stamp_y;
            opts.yaw_rad         = lib->stamp_yaw_deg * kDegToRad;
            opts.scale           = lib->stamp_scale;
            opts.base_y_sink     = lib->stamp_sink;
            opts.prop_sink       = lib->stamp_prop_sink;
            opts.conform_terrain = lib->conform_terrain;
            opts.snap_yaw_90     = lib->snap_yaw_90;
            opts.terrain_fn      = ctx->terrain_fn;
            opts.terrain_user    = ctx->terrain_user;

            if (ctx->on_stamp) {
                BowProp tmp_p[ED_PREFAB_MAX_PROPS];
                BowPlatform tmp_l[ED_PREFAB_MAX_PLATS];
                EdPrefabStampResult res = { 0u, 0u, 0u, 0u };
                ed_prefabs_eval_stamp(sel_pf, &opts,
                                      tmp_p, ED_PREFAB_MAX_PROPS,
                                      tmp_l, ED_PREFAB_MAX_PLATS, &res);
                if (ctx->on_stamp(ctx->user, sel_pf,
                                  tmp_p, res.props_added,
                                  tmp_l, res.plats_added)) {
                    set_status(lib, false, "Stamped %s (%up, %uL)",
                               sel_pf->name, res.props_added, res.plats_added);
                    ed_ui_toast(ED_TOAST_OK, "Stamped %s", sel_pf->name);
                    act = ED_PREFAB_ACT_STAMPED;
                } else {
                    set_status(lib, true, "Stamp rejected (capacity?)");
                }
            } else {
                EdPrefabStampResult res = { 0u, 0u, 0u, 0u };
                if (ed_prefabs_stamp_append(sel_pf, &opts,
                                            ctx->dst_props, ctx->dst_prop_count, ctx->dst_prop_cap,
                                            ctx->dst_plats, ctx->dst_plat_count, ctx->dst_plat_cap,
                                            &res)) {
                    set_status(lib, (res.props_dropped + res.plats_dropped) > 0u,
                               "Stamped +%up +%uL (drop %u)",
                               res.props_added, res.plats_added,
                               res.props_dropped + res.plats_dropped);
                    ed_ui_toast(ED_TOAST_OK, "Stamped %s", sel_pf->name);
                    act = ED_PREFAB_ACT_STAMPED;
                } else {
                    set_status(lib, true, "No room to stamp %s", sel_pf->name);
                }
            }
        }
        if (ed_ui_button("+90", ED_BTN_DEFAULT)) {
            lib->stamp_yaw_deg += 90.0f;
            if (lib->stamp_yaw_deg > 180.0f) lib->stamp_yaw_deg -= 360.0f;
        }
        if (ed_ui_button(lib->confirm_delete ? "Sure?" : "Del",
                         lib->confirm_delete ? ED_BTN_DANGER : ED_BTN_GHOST)) {
            if (!lib->confirm_delete) {
                lib->confirm_delete = true;
            } else {
                char ebuf[128] = {0};
                if (ed_prefabs_delete_item(lib, (uint32_t)lib->selected, ebuf, sizeof(ebuf))) {
                    set_status(lib, false, "Deleted prefab");
                    act = ED_PREFAB_ACT_DELETED;
                } else {
                    set_status(lib, true, "%s", ebuf);
                }
            }
        }
        ed_ui_row_end();
    }

    /* Create-from-selection row */
    ed_ui_separator();
    uint32_t sel_n = ctx ? (ctx->sel_prop_count + ctx->sel_plat_count) : 0u;
    (void)ed_ui_input_text("##pf_new_name", lib->new_name, sizeof(lib->new_name),
                           "New prefab name...");
    static const float kNewW[2] = { 0.45f, 0.55f };
    ed_ui_row_begin(2, kNewW);
    (void)ed_ui_input_text("##pf_new_cat", lib->new_cat, sizeof(lib->new_cat), "Category");
    char btn_lbl[32];
    snprintf(btn_lbl, sizeof(btn_lbl), "Save Sel (%u)", sel_n);
    if (ed_ui_button(btn_lbl, sel_n > 0u ? ED_BTN_DEFAULT : ED_BTN_GHOST)) {
        if (!ctx || sel_n == 0u) {
            set_status(lib, true, "Select props/platforms first");
        } else {
            EdPrefab created;
            const char *nm = lib->new_name[0] ? lib->new_name : "Custom Stamp";
            if (ed_prefabs_create_from_selection(&created, NULL, nm, lib->new_cat,
                                                 ctx->sel_props, ctx->sel_prop_count,
                                                 ctx->sel_plats, ctx->sel_plat_count,
                                                 ctx->terrain_fn, ctx->terrain_user,
                                                 lib->conform_terrain)) {
                char ebuf[128] = {0};
                if (ed_prefabs_add_and_save(lib, &created, ebuf, sizeof(ebuf))) {
                    set_status(lib, false, "Saved %s.prefab.json", created.id);
                    ed_ui_toast(ED_TOAST_OK, "Saved prefab %s", created.name);
                    lib->new_name[0] = '\0';
                    act = ED_PREFAB_ACT_CREATED;
                } else {
                    set_status(lib, true, "%s", ebuf);
                }
            }
        }
    }
    ed_ui_row_end();

    if (lib->status[0]) {
        ed_ui_label(lib->status, ED_FONT_UI_SM,
                    lib->status_is_err ? ED_COL_ERR : ED_COL_TEXT_MUTED);
    }

    ed_ui_pop_id();
    return act;
}
