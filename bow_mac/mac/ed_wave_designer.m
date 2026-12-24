/*
 * bow — Visual Wave & Army-Formation Designer (`ed_wave_designer.m`)
 *
 * Compiles cleanly under:
 *   clang -x objective-c -std=c23 -fobjc-arc -O3 -Wall -Wextra -Werror
 */

#import <Foundation/Foundation.h>

#include "ed_wave_designer.h"

#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define WD_PI_F     3.14159265358979323846f
#define WD_TWO_PI_F 6.28318530717958647692f
#define WD_DEG2RAD  (WD_PI_F / 180.0f)

/* Rift (dark-crimson / ember) vs Dawn (ivory-gold) palette (sRGB 0xAARRGGBB) */
static const uint32_t k_arch_colors[HORDE_ARCH_COUNT] = {
    0xFF9E2233u, /* 0: Ash Wolf        (Rift) — dark crimson */
    0xFF6F1426u, /* 1: Hollow Wendigo  (Rift) — deep blood wine */
    0xFFCF3E2Cu, /* 2: Gale Wyvern     (Rift) — burnt scarlet */
    0xFFF06428u, /* 3: Blight Beetle   (Rift) — volatile ember */
    0xFF4C0F1Du, /* 4: Elder Behemoth  (Rift) — obsidian crimson */
    0xFFF5E6C4u, /* 5: Dawn Sentinel   (Dawn) — warm ivory-gold */
    0xFFF0B24Cu, /* 6: Dawn Stag       (Dawn) — radiant gold */
    0xFFE33B5Bu  /* 7: Rift Archon     (Rift) — blazing crimson-ember */
};

static const char *const k_arch_names[HORDE_ARCH_COUNT] = {
    "Ash Wolf",
    "Hollow Wendigo",
    "Gale Wyvern",
    "Blight Beetle",
    "Elder Behemoth",
    "Dawn Sentinel",
    "Dawn Stag",
    "Rift Archon"
};

static const uint32_t k_rift_order[6] = {
    HORDE_ARCH_SKITTERER,
    HORDE_ARCH_STALKER,
    HORDE_ARCH_MANTA,
    HORDE_ARCH_BEARER,
    HORDE_ARCH_COLOSSUS,
    HORDE_ARCH_RIFT_ARCHON
};

static const uint32_t k_dawn_order[2] = {
    HORDE_ARCH_DAWN_SENTINEL,
    HORDE_ARCH_DAWN_STAG
};

static const char *const k_form_names[ED_WAVE_FORM_COUNT] = {
    "Line",
    "Wedge",
    "Pincer",
    "Phalanx",
    "Surround",
    "Cavalry Flank"
};

static const char *const k_mood_names[BOW_MOOD_COUNT] = {
    "Golden Hour",
    "Amber Dusk",
    "Storm Twilight",
    "Blood Eclipse",
    "Radiant Dawn"
};

static const uint32_t k_mood_colors[BOW_MOOD_COUNT] = {
    0xFFF0B24Cu, /* Golden Hour */
    0xFFE07A38u, /* Amber Dusk */
    0xFF7B839Cu, /* Storm Twilight */
    0xFFC92A42u, /* Blood Eclipse */
    0xFFFFE5A3u  /* Radiant Dawn */
};

/* -------------------------------------------------------------------------- */
/* 1. Small Helpers                                                           */
/* -------------------------------------------------------------------------- */

static inline float wd_clampf(float v, float lo, float hi, float def) {
    if (!isfinite(v)) return def;
    return v < lo ? lo : (v > hi ? hi : v);
}

static inline uint32_t wd_hash_u32(uint32_t x) {
    x ^= x >> 16u;
    x *= 0x7FEB352Du;
    x ^= x >> 15u;
    x *= 0x846CA68Bu;
    x ^= x >> 16u;
    return x;
}

static inline float wd_rand01(uint32_t seed, uint32_t idx, uint32_t salt) {
    uint32_t h = wd_hash_u32(seed ^ (idx * 0x9E3779B9u) ^ (salt * 0x85EBCA6Bu));
    return (float)(h & 0x00FFFFFFu) / 16777216.0f;
}

static void wd_set_status(EdWaveDesigner *d, bool is_err, const char *fmt, ...)
    __attribute__((format(printf, 3, 4)));

static void wd_set_status(EdWaveDesigner *d, bool is_err, const char *fmt, ...) {
    if (!d) return;
    d->status_is_err = is_err;
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(d->status, sizeof(d->status), fmt, ap);
    va_end(ap);
}

static void wd_fmt_count(uint32_t n, char *buf, size_t cap) {
    if (n >= 100000u) {
        snprintf(buf, cap, "%.0fk", (double)n / 1000.0);
    } else if (n >= 10000u) {
        snprintf(buf, cap, "%.1fk", (double)n / 1000.0);
    } else {
        snprintf(buf, cap, "%u", n);
    }
}

static EdWaveFormation wd_parse_formation(id obj) {
    if ([obj isKindOfClass:[NSString class]]) {
        const char *s = [(NSString *)obj UTF8String];
        if (s) {
            for (uint32_t i = 0u; i < ED_WAVE_FORM_COUNT; ++i) {
                if (strcasecmp(s, k_form_names[i]) == 0) return (EdWaveFormation)i;
            }
        }
    } else if ([obj isKindOfClass:[NSNumber class]]) {
        int v = [(NSNumber *)obj intValue];
        if (v >= 0 && v < (int)ED_WAVE_FORM_COUNT) return (EdWaveFormation)v;
    }
    return ED_WAVE_FORM_LINE;
}

static uint32_t wd_parse_mood(id obj) {
    if ([obj isKindOfClass:[NSNumber class]]) {
        int v = [(NSNumber *)obj intValue];
        if (v >= 0 && v < (int)BOW_MOOD_COUNT) return (uint32_t)v;
    } else if ([obj isKindOfClass:[NSString class]]) {
        const char *s = [(NSString *)obj UTF8String];
        if (s) {
            for (uint32_t i = 0u; i < BOW_MOOD_COUNT; ++i) {
                if (strcasecmp(s, k_mood_names[i]) == 0) return i;
            }
        }
    }
    return BOW_MOOD_GOLDEN_HOUR;
}

/* -------------------------------------------------------------------------- */
/* 2. Metadata Lookups                                                        */
/* -------------------------------------------------------------------------- */

const char *ed_wave_formation_name(EdWaveFormation f) {
    return (uint32_t)f < ED_WAVE_FORM_COUNT ? k_form_names[f] : k_form_names[0];
}

const char *ed_wave_mood_name(uint32_t mood) {
    return mood < BOW_MOOD_COUNT ? k_mood_names[mood] : k_mood_names[0];
}

const char *ed_wave_arch_name(uint32_t arch) {
    return arch < HORDE_ARCH_COUNT ? k_arch_names[arch] : "Unknown";
}

uint32_t ed_wave_arch_color(uint32_t arch) {
    return arch < HORDE_ARCH_COUNT ? k_arch_colors[arch] : ED_COL_TEXT_MUTED;
}

/* -------------------------------------------------------------------------- */
/* 3. Lifecycle, Defaults & Preset Management                                 */
/* -------------------------------------------------------------------------- */

void ed_wave_designer_seed_defaults(EdWaveDesigner *d) {
    if (!d) return;

    static const EdWavePreset k_defaults[ED_WAVE_DEFAULT_COUNT] = {
        {
            .name = "First Skirmish",
            .rift_count = 120u, .dawn_count = 24u,
            .arch_pct = { 65.0f, 15.0f, 5.0f, 15.0f, 0.0f, 75.0f, 25.0f, 0.0f },
            .center_x = 0.0f, .center_z = -10.0f, .radius = 28.0f, .facing_deg = 0.0f,
            .mood = BOW_MOOD_GOLDEN_HOUR, .seed = 1001u,
            .formation = ED_WAVE_FORM_LINE
        },
        {
            .name = "Wolf Pack Hunt",
            .rift_count = 640u, .dawn_count = 40u,
            .arch_pct = { 84.0f, 10.0f, 0.0f, 6.0f, 0.0f, 40.0f, 60.0f, 0.0f },
            .center_x = 12.0f, .center_z = -16.0f, .radius = 44.0f, .facing_deg = -15.0f,
            .mood = BOW_MOOD_AMBER_DUSK, .seed = 2002u,
            .formation = ED_WAVE_FORM_PINCER
        },
        {
            .name = "Wendigo Ambush",
            .rift_count = 480u, .dawn_count = 60u,
            .arch_pct = { 22.0f, 60.0f, 6.0f, 8.0f, 0.0f, 70.0f, 30.0f, 4.0f },
            .center_x = -18.0f, .center_z = -22.0f, .radius = 38.0f, .facing_deg = 20.0f,
            .mood = BOW_MOOD_STORM_TWILIGHT, .seed = 3003u,
            .formation = ED_WAVE_FORM_SURROUND
        },
        {
            .name = "Wyvern Sky-Storm",
            .rift_count = 1200u, .dawn_count = 120u,
            .arch_pct = { 14.0f, 6.0f, 66.0f, 4.0f, 0.0f, 55.0f, 45.0f, 10.0f },
            .center_x = 0.0f, .center_z = -34.0f, .radius = 58.0f, .facing_deg = 0.0f,
            .mood = BOW_MOOD_STORM_TWILIGHT, .seed = 4004u,
            .formation = ED_WAVE_FORM_WEDGE
        },
        {
            .name = "Beetle Domino",
            .rift_count = 2400u, .dawn_count = 0u,
            .arch_pct = { 18.0f, 4.0f, 0.0f, 76.0f, 2.0f, 70.0f, 30.0f, 0.0f },
            .center_x = 0.0f, .center_z = -14.0f, .radius = 32.0f, .facing_deg = 0.0f,
            .mood = BOW_MOOD_AMBER_DUSK, .seed = 5005u,
            .formation = ED_WAVE_FORM_PHALANX
        },
        {
            .name = "Behemoth Siege",
            .rift_count = 3200u, .dawn_count = 800u,
            .arch_pct = { 30.0f, 18.0f, 10.0f, 18.0f, 16.0f, 65.0f, 35.0f, 8.0f },
            .center_x = 0.0f, .center_z = -28.0f, .radius = 62.0f, .facing_deg = 0.0f,
            .mood = BOW_MOOD_BLOOD_ECLIPSE, .seed = 6006u,
            .formation = ED_WAVE_FORM_WEDGE
        },
        {
            .name = "Pelennor Clash 25k",
            .rift_count = 18000u, .dawn_count = 7000u,
            .arch_pct = { 42.0f, 20.0f, 12.0f, 14.0f, 6.0f, 52.0f, 48.0f, 6.0f },
            .center_x = 0.0f, .center_z = -20.0f, .radius = 88.0f, .facing_deg = 0.0f,
            .mood = BOW_MOOD_RADIANT_DAWN, .seed = 7007u,
            .formation = ED_WAVE_FORM_CAVALRY_FLANK
        },
        {
            .name = "Eclipse Apocalypse 100k",
            .rift_count = 82000u, .dawn_count = 18000u,
            .arch_pct = { 40.0f, 18.0f, 14.0f, 15.0f, 5.0f, 60.0f, 40.0f, 8.0f },
            .center_x = 0.0f, .center_z = -24.0f, .radius = 108.0f, .facing_deg = 0.0f,
            .mood = BOW_MOOD_BLOOD_ECLIPSE, .seed = 8008u,
            .formation = ED_WAVE_FORM_SURROUND
        }
    };

    memset(d->presets, 0, sizeof(d->presets));
    memcpy(d->presets, k_defaults, sizeof(k_defaults));
    d->count = ED_WAVE_DEFAULT_COUNT;
    d->selected = 0u;
    d->dirty = false;
}

void ed_wave_designer_init(EdWaveDesigner *d, const char *json_path) {
    if (!d) return;
    memset(d, 0, sizeof(*d));
    d->auto_normalize = true;
    d->valley_view = false;
    d->last_spawn_idx = UINT32_MAX;
    snprintf(d->file_path, sizeof(d->file_path), "%s",
             (json_path && json_path[0] != '\0') ? json_path : ED_WAVE_DEFAULT_PATH);

    ed_wave_designer_seed_defaults(d);
    if (access(d->file_path, R_OK) == 0) {
        (void)ed_wave_designer_load(d, d->file_path);
    } else {
        wd_set_status(d, false, "Seeded %u default presets", d->count);
    }
}

void ed_wave_designer_set_spawn_cb(EdWaveDesigner *d, EdWaveSpawnFn fn, void *userdata) {
    if (!d) return;
    d->spawn_cb = fn;
    d->spawn_user = userdata;
}

EdWavePreset *ed_wave_designer_current(EdWaveDesigner *d) {
    if (!d || d->count == 0u) return NULL;
    if (d->selected >= d->count) d->selected = d->count - 1u;
    return &d->presets[d->selected];
}

const EdWavePreset *ed_wave_designer_get(const EdWaveDesigner *d, uint32_t idx) {
    if (!d || idx >= d->count) return NULL;
    return &d->presets[idx];
}

bool ed_wave_designer_add(EdWaveDesigner *d, const char *name) {
    if (!d || d->count >= ED_WAVE_MAX_PRESETS) return false;
    EdWavePreset *p = &d->presets[d->count];
    memset(p, 0, sizeof(*p));
    if (name && name[0] != '\0') {
        snprintf(p->name, sizeof(p->name), "%s", name);
    } else {
        snprintf(p->name, sizeof(p->name), "Wave %u", d->count + 1u);
    }
    p->rift_count = 500u;
    p->dawn_count = 100u;
    p->arch_pct[HORDE_ARCH_SKITTERER]     = 45.0f;
    p->arch_pct[HORDE_ARCH_STALKER]       = 20.0f;
    p->arch_pct[HORDE_ARCH_MANTA]         = 10.0f;
    p->arch_pct[HORDE_ARCH_BEARER]        = 15.0f;
    p->arch_pct[HORDE_ARCH_COLOSSUS]      = 5.0f;
    p->arch_pct[HORDE_ARCH_RIFT_ARCHON]   = 5.0f;
    p->arch_pct[HORDE_ARCH_DAWN_SENTINEL] = 65.0f;
    p->arch_pct[HORDE_ARCH_DAWN_STAG]     = 35.0f;
    p->center_x = 0.0f;
    p->center_z = -20.0f;
    p->radius = 45.0f;
    p->facing_deg = 0.0f;
    p->mood = BOW_MOOD_GOLDEN_HOUR;
    p->seed = 9000u + d->count * 137u;
    p->formation = ED_WAVE_FORM_LINE;

    d->selected = d->count;
    d->count++;
    d->dirty = true;
    return true;
}

bool ed_wave_designer_duplicate(EdWaveDesigner *d, uint32_t idx) {
    if (!d || idx >= d->count || d->count >= ED_WAVE_MAX_PRESETS) return false;
    EdWavePreset cp = d->presets[idx];
    char base[ED_WAVE_NAME_MAX];
    snprintf(base, sizeof(base), "%s", cp.name);
    snprintf(cp.name, sizeof(cp.name), "%.56s Copy", base);
    cp.seed += 17u;
    d->presets[d->count] = cp;
    d->selected = d->count;
    d->count++;
    d->dirty = true;
    return true;
}

bool ed_wave_designer_remove(EdWaveDesigner *d, uint32_t idx) {
    if (!d || d->count <= 1u || idx >= d->count) return false;
    for (uint32_t i = idx; i + 1u < d->count; ++i) {
        d->presets[i] = d->presets[i + 1u];
    }
    d->count--;
    memset(&d->presets[d->count], 0, sizeof(d->presets[0]));
    if (d->selected >= d->count) d->selected = d->count - 1u;
    d->dirty = true;
    return true;
}

/* -------------------------------------------------------------------------- */
/* 4. Composition Normalization & Exact Count Allocation                      */
/* -------------------------------------------------------------------------- */

static void wd_normalize_group(float pct[HORDE_ARCH_COUNT],
                               const uint32_t *ids, uint32_t n, uint32_t fallback_id) {
    float sum = 0.0f;
    for (uint32_t i = 0u; i < n; ++i) {
        float v = wd_clampf(pct[ids[i]], 0.0f, 100.0f, 0.0f);
        pct[ids[i]] = v;
        sum += v;
    }
    if (sum <= 1e-4f) {
        for (uint32_t i = 0u; i < n; ++i) pct[ids[i]] = 0.0f;
        pct[fallback_id] = 100.0f;
        return;
    }
    float inv = 100.0f / sum;
    for (uint32_t i = 0u; i < n; ++i) {
        pct[ids[i]] *= inv;
    }
}

void ed_wave_preset_normalize(EdWavePreset *p) {
    if (!p) return;
    wd_normalize_group(p->arch_pct, k_rift_order, 6u, HORDE_ARCH_SKITTERER);
    wd_normalize_group(p->arch_pct, k_dawn_order, 2u, HORDE_ARCH_DAWN_SENTINEL);
}

void ed_wave_preset_set_arch_pct(EdWavePreset *p, uint32_t arch, float pct, bool auto_norm) {
    if (!p || arch >= HORDE_ARCH_COUNT) return;
    float nv = wd_clampf(pct, 0.0f, 100.0f, 0.0f);
    if (!auto_norm) {
        p->arch_pct[arch] = nv;
        return;
    }

    const uint32_t *ids = horde_is_ally(arch) ? k_dawn_order : k_rift_order;
    const uint32_t n = horde_is_ally(arch) ? 2u : 6u;

    float other_sum = 0.0f;
    for (uint32_t i = 0u; i < n; ++i) {
        if (ids[i] == arch) continue;
        float v = wd_clampf(p->arch_pct[ids[i]], 0.0f, 100.0f, 0.0f);
        p->arch_pct[ids[i]] = v;
        other_sum += v;
    }

    float rem = 100.0f - nv;
    p->arch_pct[arch] = nv;
    if (other_sum > 1e-4f) {
        float scale = rem / other_sum;
        for (uint32_t i = 0u; i < n; ++i) {
            if (ids[i] != arch) p->arch_pct[ids[i]] *= scale;
        }
    } else if (n > 1u) {
        float share = rem / (float)(n - 1u);
        for (uint32_t i = 0u; i < n; ++i) {
            if (ids[i] != arch) p->arch_pct[ids[i]] = share;
        }
    }
}

static void wd_alloc_group(const float pct[HORDE_ARCH_COUNT],
                           const uint32_t *ids, uint32_t n, uint32_t total,
                           uint32_t out_counts[HORDE_ARCH_COUNT]) {
    if (total == 0u) {
        for (uint32_t i = 0u; i < n; ++i) out_counts[ids[i]] = 0u;
        return;
    }
    double sum = 0.0;
    for (uint32_t i = 0u; i < n; ++i) {
        double v = isfinite(pct[ids[i]]) && pct[ids[i]] > 0.0f ? (double)pct[ids[i]] : 0.0;
        sum += v;
    }
    if (sum <= 1e-9) {
        for (uint32_t i = 0u; i < n; ++i) out_counts[ids[i]] = 0u;
        out_counts[ids[0]] = total;
        return;
    }

    double rem[6] = { 0.0 };
    uint32_t used = 0u;
    for (uint32_t i = 0u; i < n; ++i) {
        double v = isfinite(pct[ids[i]]) && pct[ids[i]] > 0.0f ? (double)pct[ids[i]] : 0.0;
        double exact = ((double)total * v) / sum;
        uint32_t fl = (uint32_t)floor(exact);
        out_counts[ids[i]] = fl;
        rem[i] = exact - (double)fl;
        used += fl;
    }
    /* Largest-remainder distribution so sum matches `total` exactly. */
    while (used < total) {
        uint32_t best = 0u;
        for (uint32_t i = 1u; i < n; ++i) {
            if (rem[i] > rem[best]) best = i;
        }
        out_counts[ids[best]]++;
        rem[best] = -1.0;
        used++;
    }
}

void ed_wave_preset_compute_counts(const EdWavePreset *p, uint32_t out_counts[HORDE_ARCH_COUNT]) {
    if (!out_counts) return;
    memset(out_counts, 0, sizeof(uint32_t) * HORDE_ARCH_COUNT);
    if (!p) return;
    wd_alloc_group(p->arch_pct, k_rift_order, 6u, p->rift_count, out_counts);
    wd_alloc_group(p->arch_pct, k_dawn_order, 2u, p->dawn_count, out_counts);
}

/* -------------------------------------------------------------------------- */
/* 5. Deterministic 6-Preset Tactical Formation Sampler                       */
/* -------------------------------------------------------------------------- */

void ed_wave_sample_formation(const EdWavePreset *p,
                              uint32_t idx,
                              uint32_t count,
                              bool is_ally,
                              uint32_t arch,
                              float *out_x,
                              float *out_z) {
    if (!p || !out_x || !out_z) return;
    if (count == 0u) count = 1u;

    const float r = wd_clampf(p->radius, ED_WAVE_MIN_RADIUS_M, ED_WAVE_MAX_RADIUS_M, 40.0f);
    const uint32_t salt = is_ally ? 0xA11u : 0x51Fu;
    const float u = ((float)idx + 0.5f) / (float)count;
    const float j0 = wd_rand01(p->seed, idx, salt + 1u);
    const float j1 = wd_rand01(p->seed, idx, salt + 2u);
    const float jx = (j0 - 0.5f) * 2.0f;
    const float jz = (j1 - 0.5f) * 2.0f;

    /* Local normalized coordinates in [-1, 1] (Rift at -Z advancing toward +Z). */
    float lx = 0.0f;
    float lz = 0.0f;

    switch (p->formation) {
        case ED_WAVE_FORM_LINE: {
            if (!is_ally) {
                uint32_t ranks = count >= 24u ? 4u : 2u;
                uint32_t rank = idx % ranks;
                uint32_t col = idx / ranks;
                uint32_t cols = (count + ranks - 1u) / ranks;
                float t = cols > 1u ? ((float)col / (float)(cols - 1u)) * 2.0f - 1.0f : 0.0f;
                lx = t * 0.90f + jx * 0.03f;
                lz = -0.32f - ((float)rank / (float)ranks) * 0.34f + jz * 0.03f;
                if (arch == HORDE_ARCH_COLOSSUS) lz = -0.26f + jz * 0.02f;
                if (arch == HORDE_ARCH_RIFT_ARCHON) lz = -0.72f + jz * 0.03f;
            } else {
                uint32_t ranks = count >= 12u ? 2u : 1u;
                uint32_t rank = idx % ranks;
                uint32_t col = idx / ranks;
                uint32_t cols = (count + ranks - 1u) / ranks;
                float t = cols > 1u ? ((float)col / (float)(cols - 1u)) * 2.0f - 1.0f : 0.0f;
                lx = t * 0.72f + jx * 0.025f;
                lz = 0.36f + (float)rank * 0.14f + jz * 0.025f;
            }
            break;
        }
        case ED_WAVE_FORM_WEDGE: {
            if (!is_ally) {
                /* Sharp V-spearhead pointing +Z, filled slightly behind wings. */
                float side = (idx & 1u) ? 1.0f : -1.0f;
                float s = sqrtf(u);
                float depth = j0 * 0.24f;
                lx = side * s * 0.84f * (1.0f - depth * 0.5f) + jx * 0.025f;
                lz = -0.04f - s * 0.76f - depth * 0.35f + jz * 0.025f;
                if (arch == HORDE_ARCH_COLOSSUS) {
                    lx *= 0.35f;
                    lz = -0.08f - j0 * 0.22f;
                }
            } else {
                /* Braced shallow crescent facing the spearhead. */
                float t = u * 2.0f - 1.0f;
                lx = t * 0.68f + jx * 0.03f;
                lz = 0.42f + (1.0f - t * t) * 0.18f + j1 * 0.14f;
            }
            break;
        }
        case ED_WAVE_FORM_PINCER: {
            if (!is_ally) {
                if (idx % 7u == 0u) {
                    /* Thin central anvil screen */
                    lx = (j0 * 2.0f - 1.0f) * 0.42f;
                    lz = -0.58f + jz * 0.10f;
                } else {
                    /* Twin curving enveloping horns */
                    float side = (idx & 1u) ? 1.0f : -1.0f;
                    float ang = -0.42f * WD_PI_F + u * 0.62f * WD_PI_F; /* wraps -Z -> +Z */
                    float rad = 0.68f + j0 * 0.26f;
                    lx = side * cosf(ang) * rad;
                    lz = sinf(ang) * rad - 0.10f;
                }
            } else {
                float ang = u * WD_TWO_PI_F;
                float rad = sqrtf(j0) * 0.34f;
                lx = cosf(ang) * rad;
                lz = 0.18f + sinf(ang) * rad * 0.72f;
            }
            break;
        }
        case ED_WAVE_FORM_PHALANX: {
            if (!is_ally) {
                uint32_t cols = (uint32_t)ceilf(sqrtf((float)count * 1.6f));
                if (cols < 1u) cols = 1u;
                uint32_t rows = (count + cols - 1u) / cols;
                uint32_t c = idx % cols;
                uint32_t rw = idx / cols;
                float tx = cols > 1u ? ((float)c / (float)(cols - 1u)) * 2.0f - 1.0f : 0.0f;
                float tz = rows > 1u ? (float)rw / (float)(rows - 1u) : 0.5f;
                lx = tx * 0.56f + jx * 0.012f;
                lz = -0.14f - tz * 0.60f + jz * 0.012f;
            } else {
                uint32_t cols = (uint32_t)ceilf(sqrtf((float)count * 2.2f));
                if (cols < 1u) cols = 1u;
                uint32_t rows = (count + cols - 1u) / cols;
                uint32_t c = idx % cols;
                uint32_t rw = idx / cols;
                float tx = cols > 1u ? ((float)c / (float)(cols - 1u)) * 2.0f - 1.0f : 0.0f;
                float tz = rows > 1u ? (float)rw / (float)(rows - 1u) : 0.5f;
                lx = tx * 0.46f + jx * 0.012f;
                lz = 0.28f + tz * 0.26f + jz * 0.012f;
            }
            break;
        }
        case ED_WAVE_FORM_SURROUND: {
            if (!is_ally) {
                float ang = u * WD_TWO_PI_F + jx * 0.04f;
                float rad = 0.66f + j1 * 0.30f;
                lx = cosf(ang) * rad;
                lz = sinf(ang) * rad;
            } else {
                float ang = u * WD_TWO_PI_F + jx * 0.06f;
                float rad = 0.10f + sqrtf(j1) * 0.26f;
                lx = cosf(ang) * rad;
                lz = sinf(ang) * rad;
            }
            break;
        }
        case ED_WAVE_FORM_CAVALRY_FLANK:
        default: {
            if (!is_ally) {
                float t = u * 2.0f - 1.0f;
                lx = t * 0.64f + jx * 0.04f;
                lz = -0.22f - j1 * 0.48f;
                if (arch == HORDE_ARCH_MANTA) {
                    lx = t * 0.78f;
                    lz = -0.76f + jz * 0.08f;
                }
            } else if (arch == HORDE_ARCH_DAWN_STAG || (idx % 3u == 0u)) {
                /* Sweeping angled cavalry echelons on both flanks */
                float side = (idx & 1u) ? 1.0f : -1.0f;
                float s = j0;
                lx = side * (0.68f + s * 0.26f) + jx * 0.03f;
                lz = 0.28f - s * 0.56f + jz * 0.06f;
            } else {
                /* Dawn Sentinel center-south shield anchor */
                float t = u * 2.0f - 1.0f;
                lx = t * 0.42f + jx * 0.03f;
                lz = 0.42f + j1 * 0.22f;
            }
            break;
        }
    }

    float rad = p->facing_deg * WD_DEG2RAD;
    float cs = cosf(rad);
    float sn = sinf(rad);
    float wx = p->center_x + (lx * cs - lz * sn) * r;
    float wz = p->center_z + (lx * sn + lz * cs) * r;

    const float lim = HORDE_WORLD_HALF - 1.0f;
    *out_x = wd_clampf(wx, -lim, lim, 0.0f);
    *out_z = wd_clampf(wz, -lim, lim, 0.0f);
}

/* -------------------------------------------------------------------------- */
/* 6. APFS-Safe Atomic JSON Save / Load                                       */
/* -------------------------------------------------------------------------- */

static bool wd_write_bytes_atomic(const char *path, const void *data, size_t len,
                                  char *err, size_t err_cap) {
    static uint32_t s_seq = 0u;
    @autoreleasepool {
        NSString *nsPath = [NSString stringWithUTF8String:path];
        if (!nsPath || nsPath.length == 0u) {
            snprintf(err, err_cap, "invalid path");
            return false;
        }
        NSString *dir = [nsPath stringByDeletingLastPathComponent];
        if (dir.length > 0u) {
            NSError *fmErr = nil;
            BOOL ok = [[NSFileManager defaultManager] createDirectoryAtPath:dir
                                                withIntermediateDirectories:YES
                                                                 attributes:nil
                                                                      error:&fmErr];
            if (!ok) {
                snprintf(err, err_cap, "mkdir failed: %s",
                         fmErr.localizedDescription.UTF8String ?: "unknown");
                return false;
            }
        }
    }

    char tmp[ED_WAVE_PATH_MAX + 64u];
    int tn = snprintf(tmp, sizeof(tmp), "%s.tmp.%d.%u", path, (int)getpid(), ++s_seq);
    if (tn <= 0 || (size_t)tn >= sizeof(tmp)) {
        snprintf(err, err_cap, "temp path too long");
        return false;
    }

    int fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL, 0644);
    if (fd < 0) {
        snprintf(err, err_cap, "open tmp: %s", strerror(errno));
        return false;
    }

    const uint8_t *ptr = (const uint8_t *)data;
    size_t rem = len;
    while (rem > 0u) {
        ssize_t w = write(fd, ptr, rem);
        if (w < 0) {
            if (errno == EINTR) continue;
            int e = errno;
            close(fd);
            unlink(tmp);
            snprintf(err, err_cap, "write: %s", strerror(e));
            return false;
        }
        ptr += (size_t)w;
        rem -= (size_t)w;
    }

#ifdef F_FULLFSYNC
    if (fcntl(fd, F_FULLFSYNC) != 0) (void)fsync(fd);
#else
    (void)fsync(fd);
#endif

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

bool ed_wave_designer_save(EdWaveDesigner *d, const char *path) {
    if (!d) return false;
    const char *dst = (path && path[0] != '\0') ? path : d->file_path;
    if (!dst || dst[0] == '\0') dst = ED_WAVE_DEFAULT_PATH;

    @autoreleasepool {
        NSMutableArray *arr = [NSMutableArray arrayWithCapacity:d->count];
        for (uint32_t i = 0u; i < d->count; ++i) {
            const EdWavePreset *p = &d->presets[i];
            NSMutableArray *pcts = [NSMutableArray arrayWithCapacity:HORDE_ARCH_COUNT];
            for (uint32_t a = 0u; a < HORDE_ARCH_COUNT; ++a) {
                double rv = round((double)wd_clampf(p->arch_pct[a], 0.0f, 100.0f, 0.0f) * 100.0) / 100.0;
                [pcts addObject:@(rv)];
            }
            NSString *nm = [NSString stringWithUTF8String:p->name] ?: @"Wave";
            NSString *fm = [NSString stringWithUTF8String:ed_wave_formation_name(p->formation)];
            NSDictionary *entry = @{
                @"name":       nm,
                @"rift_count": @(p->rift_count),
                @"dawn_count": @(p->dawn_count),
                @"formation":  fm,
                @"mood":       @(p->mood < BOW_MOOD_COUNT ? p->mood : 0u),
                @"center_x":   @(round((double)p->center_x * 100.0) / 100.0),
                @"center_z":   @(round((double)p->center_z * 100.0) / 100.0),
                @"radius":     @(round((double)p->radius * 100.0) / 100.0),
                @"facing_deg": @(round((double)p->facing_deg * 10.0) / 10.0),
                @"seed":       @(p->seed),
                @"arch_pct":   pcts
            };
            [arr addObject:entry];
        }

        NSDictionary *root = @{
            @"schema":  @(ED_WAVE_SCHEMA),
            @"presets": arr
        };

        NSError *jsErr = nil;
        NSJSONWritingOptions opts = NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys;
        NSData *data = [NSJSONSerialization dataWithJSONObject:root options:opts error:&jsErr];
        if (!data) {
            wd_set_status(d, true, "JSON encode failed: %s",
                          jsErr.localizedDescription.UTF8String ?: "unknown");
            return false;
        }
        NSMutableData *buf = [data mutableCopy];
        const char nl = '\n';
        [buf appendBytes:&nl length:1u];

        char err[128] = { 0 };
        if (!wd_write_bytes_atomic(dst, buf.bytes, (size_t)buf.length, err, sizeof(err))) {
            wd_set_status(d, true, "Save failed: %s", err);
            return false;
        }

        if (dst != d->file_path) {
            snprintf(d->file_path, sizeof(d->file_path), "%s", dst);
        }
        d->dirty = false;
        wd_set_status(d, false, "Saved %u presets -> %s", d->count, dst);
        return true;
    }
}

bool ed_wave_designer_load(EdWaveDesigner *d, const char *path) {
    if (!d) return false;
    const char *src = (path && path[0] != '\0') ? path : d->file_path;
    if (!src || src[0] == '\0') src = ED_WAVE_DEFAULT_PATH;

    @autoreleasepool {
        NSString *nsPath = [NSString stringWithUTF8String:src];
        NSError *rdErr = nil;
        NSData *data = [NSData dataWithContentsOfFile:nsPath options:0 error:&rdErr];
        if (!data) {
            wd_set_status(d, true, "Load failed: %s",
                          rdErr.localizedDescription.UTF8String ?: "unreadable");
            return false;
        }

        NSError *jsErr = nil;
        id rootObj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&jsErr];
        if (![rootObj isKindOfClass:[NSDictionary class]]) {
            wd_set_status(d, true, "Invalid JSON: %s",
                          jsErr.localizedDescription.UTF8String ?: "root not object");
            return false;
        }
        NSDictionary *root = (NSDictionary *)rootObj;
        id schemaObj = root[@"schema"];
        if ([schemaObj isKindOfClass:[NSNumber class]] &&
            [(NSNumber *)schemaObj unsignedIntValue] != ED_WAVE_SCHEMA) {
            wd_set_status(d, true, "Unsupported waves schema %u",
                          [(NSNumber *)schemaObj unsignedIntValue]);
            return false;
        }

        id listObj = root[@"presets"];
        if (![listObj isKindOfClass:[NSArray class]]) {
            wd_set_status(d, true, "Missing 'presets' array");
            return false;
        }
        NSArray *list = (NSArray *)listObj;

        EdWavePreset parsed[ED_WAVE_MAX_PRESETS];
        memset(parsed, 0, sizeof(parsed));
        uint32_t n = 0u;

        for (id item in list) {
            if (n >= ED_WAVE_MAX_PRESETS) break;
            if (![item isKindOfClass:[NSDictionary class]]) continue;
            NSDictionary *e = (NSDictionary *)item;
            EdWavePreset *p = &parsed[n];

            id nm = e[@"name"];
            if ([nm isKindOfClass:[NSString class]] && [(NSString *)nm length] > 0u) {
                snprintf(p->name, sizeof(p->name), "%s", [(NSString *)nm UTF8String]);
            } else {
                snprintf(p->name, sizeof(p->name), "Wave %u", n + 1u);
            }

            id rc = e[@"rift_count"];
            id dc = e[@"dawn_count"];
            long long rcv = [rc isKindOfClass:[NSNumber class]] ? [(NSNumber *)rc longLongValue] : 100;
            long long dcv = [dc isKindOfClass:[NSNumber class]] ? [(NSNumber *)dc longLongValue] : 0;
            p->rift_count = (uint32_t)(rcv < 0 ? 0 : (rcv > (long long)HORDE_MAX_CAP ? HORDE_MAX_CAP : rcv));
            p->dawn_count = (uint32_t)(dcv < 0 ? 0 : (dcv > (long long)HORDE_MAX_CAP ? HORDE_MAX_CAP : dcv));

            p->formation = wd_parse_formation(e[@"formation"]);
            p->mood      = wd_parse_mood(e[@"mood"]);

            id cx = e[@"center_x"], cz = e[@"center_z"], rad = e[@"radius"], fd = e[@"facing_deg"];
            p->center_x   = wd_clampf([cx isKindOfClass:[NSNumber class]] ? [cx floatValue] : 0.0f,
                                      -HORDE_WORLD_HALF, HORDE_WORLD_HALF, 0.0f);
            p->center_z   = wd_clampf([cz isKindOfClass:[NSNumber class]] ? [cz floatValue] : -20.0f,
                                      -HORDE_WORLD_HALF, HORDE_WORLD_HALF, -20.0f);
            p->radius     = wd_clampf([rad isKindOfClass:[NSNumber class]] ? [rad floatValue] : 40.0f,
                                      ED_WAVE_MIN_RADIUS_M, ED_WAVE_MAX_RADIUS_M, 40.0f);
            p->facing_deg = wd_clampf([fd isKindOfClass:[NSNumber class]] ? [fd floatValue] : 0.0f,
                                      -180.0f, 180.0f, 0.0f);

            id sd = e[@"seed"];
            p->seed = [sd isKindOfClass:[NSNumber class]] ? [sd unsignedIntValue] : (1001u + n * 1001u);

            id ap = e[@"arch_pct"];
            if ([ap isKindOfClass:[NSArray class]]) {
                NSArray *pa = (NSArray *)ap;
                for (uint32_t a = 0u; a < HORDE_ARCH_COUNT && a < (uint32_t)pa.count; ++a) {
                    id v = pa[a];
                    if ([v isKindOfClass:[NSNumber class]]) {
                        p->arch_pct[a] = wd_clampf([v floatValue], 0.0f, 100.0f, 0.0f);
                    }
                }
            }
            ed_wave_preset_normalize(p);
            ++n;
        }

        if (n == 0u) {
            wd_set_status(d, true, "No valid presets in %s", src);
            return false;
        }

        memcpy(d->presets, parsed, sizeof(parsed));
        d->count = n;
        if (d->selected >= d->count) d->selected = 0u;
        if (src != d->file_path) {
            snprintf(d->file_path, sizeof(d->file_path), "%s", src);
        }
        d->dirty = false;
        wd_set_status(d, false, "Loaded %u presets", d->count);
        return true;
    }
}

/* -------------------------------------------------------------------------- */
/* 7. 2D Top-Down Tactical Formation Preview Canvas                           */
/* -------------------------------------------------------------------------- */

static uint32_t wd_pick_arch_for_dot(const uint32_t counts[HORDE_ARCH_COUNT],
                                     const uint32_t *ids, uint32_t n,
                                     uint32_t total, uint32_t dot_i, uint32_t dot_n) {
    if (total == 0u || dot_n == 0u) return ids[0];
    uint64_t target = ((uint64_t)dot_i * (uint64_t)total + (uint64_t)(total / (dot_n * 2u + 1u))) /
                      (uint64_t)dot_n;
    uint64_t acc = 0u;
    for (uint32_t i = 0u; i < n; ++i) {
        acc += counts[ids[i]];
        if (target < acc) return ids[i];
    }
    return ids[n - 1u];
}

void ed_wave_designer_draw_preview(EdWaveDesigner *d, EdRect rect, bool *out_changed) {
    if (out_changed) *out_changed = false;
    EdWavePreset *p = ed_wave_designer_current(d);
    if (!p || rect.w < 48.0f || rect.h < 48.0f) return;

    ed_ui_draw_rect(rect, ED_UI_RAD_CTRL, 0xFF0B0D12u, ED_COL_BORDER, 1.0f);
    ed_ui_push_clip(rect);

    const float mid_x = rect.x + rect.w * 0.5f;
    const float mid_y = rect.y + rect.h * 0.5f;
    const float half_px = fminf(rect.w, rect.h) * 0.5f - 10.0f;
    const float view_cx = d->valley_view ? 0.0f : p->center_x;
    const float view_cz = d->valley_view ? 0.0f : p->center_z;
    const float view_half_m = d->valley_view ? HORDE_WORLD_HALF : fmaxf(p->radius * 1.22f, 10.0f);
    const float scale = half_px / view_half_m;

    /* Interactive drag to reposition spawn center in Valley view */
    const EdInput *in = ed_ui_get_input();
    if (in && d->valley_view) {
        bool hov = ed_ui_rect_contains(rect, in->mx, in->my);
        if (hov && (in->pressed & ED_MB_LEFT)) d->dragging_center = true;
        if (!(in->buttons & ED_MB_LEFT) || in->focus_lost) d->dragging_center = false;
        if (d->dragging_center && scale > 1e-4f) {
            float nx = (in->mx - mid_x) / scale;
            float nz = (in->my - mid_y) / scale;
            float lim = HORDE_WORLD_HALF - 4.0f;
            p->center_x = roundf(wd_clampf(nx, -lim, lim, p->center_x));
            p->center_z = roundf(wd_clampf(nz, -lim, lim, p->center_z));
            d->dirty = true;
            if (out_changed) *out_changed = true;
            ed_ui_set_cursor_hint(ED_CURSOR_CROSSHAIR);
        }
    } else {
        d->dragging_center = false;
    }

    /* Subtle tactical grid */
    float grid_m = d->valley_view ? 32.0f : (p->radius >= 60.0f ? 20.0f : 10.0f);
    float gx0 = floorf((view_cx - (rect.w * 0.5f) / scale) / grid_m) * grid_m;
    float gx1 = view_cx + (rect.w * 0.5f) / scale;
    for (float gx = gx0; gx <= gx1; gx += grid_m) {
        float sx = mid_x + (gx - view_cx) * scale;
        ed_ui_draw_line((EdVec2){ sx, rect.y }, (EdVec2){ sx, rect.y + rect.h },
                        1.0f, 0x10FFFFFFu, false);
    }
    float gz0 = floorf((view_cz - (rect.h * 0.5f) / scale) / grid_m) * grid_m;
    float gz1 = view_cz + (rect.h * 0.5f) / scale;
    for (float gz = gz0; gz <= gz1; gz += grid_m) {
        float sy = mid_y + (gz - view_cz) * scale;
        ed_ui_draw_line((EdVec2){ rect.x, sy }, (EdVec2){ rect.x + rect.w, sy },
                        1.0f, 0x10FFFFFFu, false);
    }

    /* Valley world boundary + Helion Orrery landmark */
    {
        float bx0 = mid_x + (-HORDE_WORLD_HALF - view_cx) * scale;
        float bz0 = mid_y + (-HORDE_WORLD_HALF - view_cz) * scale;
        float bw = HORDE_WORLD_SIZE * scale;
        ed_ui_draw_rect((EdRect){ bx0, bz0, bw, bw }, 2.0f, 0u, 0x26F0B24Cu, 1.0f);

        float ox = mid_x + (HORDE_ORRERY_CX - view_cx) * scale;
        float oz = mid_y + (HORDE_ORRERY_CZ - view_cz) * scale;
        if (ox >= rect.x - 12.0f && ox <= rect.x + rect.w + 12.0f &&
            oz >= rect.y - 12.0f && oz <= rect.y + rect.h + 12.0f) {
            ed_ui_draw_circle((EdVec2){ ox, oz }, fmaxf(3.5f, HORDE_ORRERY_R_RING * scale),
                              0x22F0B24Cu, 0x99F0B24Cu, 1.0f);
        }
    }

    /* Spawn center, 0.5R & 1.0R range rings, and facing vector */
    float scx = mid_x + (p->center_x - view_cx) * scale;
    float scz = mid_y + (p->center_z - view_cz) * scale;
    float sr  = p->radius * scale;
    ed_ui_draw_circle((EdVec2){ scx, scz }, sr, 0x0CC92A42u, 0x44FFFFFFu, 1.0f);
    ed_ui_draw_circle((EdVec2){ scx, scz }, sr * 0.5f, 0u, 0x22FFFFFFu, 1.0f);
    ed_ui_draw_line((EdVec2){ scx - 5.0f, scz }, (EdVec2){ scx + 5.0f, scz },
                    1.0f, 0x66FFFFFFu, false);
    ed_ui_draw_line((EdVec2){ scx, scz - 5.0f }, (EdVec2){ scx, scz + 5.0f },
                    1.0f, 0x66FFFFFFu, false);

    float frad = p->facing_deg * WD_DEG2RAD;
    float fx = -sinf(frad);
    float fz =  cosf(frad);
    ed_ui_draw_line((EdVec2){ scx, scz },
                    (EdVec2){ scx + fx * sr * 0.36f, scz + fz * sr * 0.36f },
                    1.25f, 0xAAF0B24Cu, true);

    /* Sampled unit blips (proportional between Rift & Dawn, capped at 220) */
    uint32_t counts[HORDE_ARCH_COUNT];
    ed_wave_preset_compute_counts(p, counts);
    uint32_t total = p->rift_count + p->dawn_count;
    uint32_t dot_budget = total < ED_WAVE_PREVIEW_MAX_DOTS ? total : ED_WAVE_PREVIEW_MAX_DOTS;
    uint32_t rift_dots = 0u;
    uint32_t dawn_dots = 0u;
    if (total > 0u && dot_budget > 0u) {
        rift_dots = (uint32_t)lround((double)dot_budget * (double)p->rift_count / (double)total);
        if (p->dawn_count > 0u && rift_dots == dot_budget && dot_budget >= 2u) rift_dots--;
        if (p->rift_count > 0u && rift_dots == 0u) rift_dots = 1u;
        dawn_dots = dot_budget - rift_dots;
    }

    for (uint32_t i = 0u; i < rift_dots; ++i) {
        uint32_t arch = wd_pick_arch_for_dot(counts, k_rift_order, 6u, p->rift_count, i, rift_dots);
        float wx = 0.0f, wz = 0.0f;
        ed_wave_sample_formation(p, i, rift_dots, false, arch, &wx, &wz);
        EdVec2 pt = { mid_x + (wx - view_cx) * scale, mid_y + (wz - view_cz) * scale };
        uint32_t col = k_arch_colors[arch];
        if (arch == HORDE_ARCH_COLOSSUS) {
            ed_ui_draw_circle(pt, 4.0f, col, 0xFFF06428u, 1.1f);
        } else if (arch == HORDE_ARCH_RIFT_ARCHON || arch == HORDE_ARCH_MANTA) {
            ed_ui_draw_diamond(pt, arch == HORDE_ARCH_RIFT_ARCHON ? 3.2f : 2.5f, col, 0u, 0.0f);
        } else {
            ed_ui_draw_circle(pt, arch == HORDE_ARCH_BEARER ? 2.4f : 2.0f, col, 0u, 0.0f);
        }
    }

    for (uint32_t i = 0u; i < dawn_dots; ++i) {
        uint32_t arch = wd_pick_arch_for_dot(counts, k_dawn_order, 2u, p->dawn_count, i, dawn_dots);
        float wx = 0.0f, wz = 0.0f;
        ed_wave_sample_formation(p, i, dawn_dots, true, arch, &wx, &wz);
        EdVec2 pt = { mid_x + (wx - view_cx) * scale, mid_y + (wz - view_cz) * scale };
        uint32_t col = k_arch_colors[arch];
        if (arch == HORDE_ARCH_DAWN_STAG) {
            ed_ui_draw_diamond(pt, 2.7f, col, 0xFFFFF5DCu, 0.6f);
        } else {
            ed_ui_draw_circle(pt, 2.3f, col, 0xFF8A6520u, 0.6f);
        }
    }

    /* Corner HUD overlays */
    ed_ui_label_at((EdRect){ rect.x + 6.0f, rect.y + 4.0f, 140.0f, 12.0f },
                   ed_wave_formation_name(p->formation), ED_FONT_UI_SM, ED_COL_TEXT_SECONDARY, -1);
    ed_ui_label_at((EdRect){ rect.x + rect.w - 22.0f, rect.y + 4.0f, 16.0f, 12.0f },
                   "N", ED_FONT_MONO, ED_COL_TEXT_MUTED, 1);

    char info[64];
    if (dot_budget > 0u && total > dot_budget) {
        snprintf(info, sizeof(info), "R=%.0fm  (%.0f,%.0f)  1pt~%u",
                 (double)p->radius, (double)p->center_x, (double)p->center_z,
                 (total + dot_budget - 1u) / dot_budget);
    } else {
        snprintf(info, sizeof(info), "R=%.0fm  (%.0f,%.0f)",
                 (double)p->radius, (double)p->center_x, (double)p->center_z);
    }
    ed_ui_label_at((EdRect){ rect.x + 6.0f, rect.y + rect.h - 15.0f, rect.w - 12.0f, 12.0f },
                   info, ED_FONT_UI_SM, ED_COL_TEXT_MUTED, -1);

    ed_ui_pop_clip();
}

/* -------------------------------------------------------------------------- */
/* 8. Stacked Horizontal Composition Bar & Full Panel UI                      */
/* -------------------------------------------------------------------------- */

static void wd_draw_comp_bar(const EdWavePreset *p, const uint32_t counts[HORDE_ARCH_COUNT],
                             EdRect bar) {
    if (bar.w < 16.0f || bar.h < 6.0f) return;
    ed_ui_draw_rect(bar, 4.0f, ED_COL_INPUT_WELL, ED_COL_BORDER, 1.0f);

    uint32_t total = p->rift_count + p->dawn_count;
    if (total == 0u) return;

    const EdInput *in = ed_ui_get_input();
    int hovered_arch = -1;

    ed_ui_push_clip(bar);
    float x = bar.x + 1.0f;
    float usable_w = bar.w - 2.0f;
    float y = bar.y + 1.0f;
    float h = bar.h - 2.0f;

    /* Draw Rift (left, dark-crimson/ember) then Dawn (right, ivory-gold). */
    static const uint32_t k_bar_order[HORDE_ARCH_COUNT] = {
        HORDE_ARCH_COLOSSUS, HORDE_ARCH_STALKER, HORDE_ARCH_SKITTERER,
        HORDE_ARCH_MANTA, HORDE_ARCH_RIFT_ARCHON, HORDE_ARCH_BEARER,
        HORDE_ARCH_DAWN_SENTINEL, HORDE_ARCH_DAWN_STAG
    };

    float split_x = -1.0f;
    for (uint32_t i = 0u; i < HORDE_ARCH_COUNT; ++i) {
        uint32_t a = k_bar_order[i];
        if (i == 6u && p->rift_count > 0u && p->dawn_count > 0u) {
            split_x = x;
        }
        if (counts[a] == 0u) continue;
        float w = usable_w * ((float)counts[a] / (float)total);
        if (w < 0.5f) continue;
        EdRect seg = { x, y, w, h };
        ed_ui_draw_rect(seg, 0.0f, k_arch_colors[a], 0u, 0.0f);
        if (in && ed_ui_rect_contains(seg, in->mx, in->my)) {
            hovered_arch = (int)a;
        }
        x += w;
    }

    if (split_x > bar.x + 1.0f) {
        ed_ui_draw_line((EdVec2){ split_x, bar.y }, (EdVec2){ split_x, bar.y + bar.h },
                        1.5f, 0xFFFFFFFFu, false);
    }
    ed_ui_pop_clip();

    if (hovered_arch >= 0) {
        char tip[96];
        uint32_t a = (uint32_t)hovered_arch;
        double pct_tot = 100.0 * (double)counts[a] / (double)total;
        snprintf(tip, sizeof(tip), "%s (%s): %u (%.1f%% of army)",
                 k_arch_names[a], horde_is_ally(a) ? "Dawn" : "Rift", counts[a], pct_tot);
        ed_ui_tooltip(tip);
    }
}

EdWaveAction ed_wave_designer_draw(EdWaveDesigner *d, EdRect rect) {
    if (!d) return ED_WAVE_ACT_NONE;
    if (d->count == 0u) ed_wave_designer_seed_defaults(d);

    EdWaveAction act = ED_WAVE_ACT_NONE;
    if (!ed_ui_panel_begin("Wave & Formation Designer", rect, true)) {
        return ED_WAVE_ACT_NONE;
    }
    ed_ui_push_id_str("ed_wave_designer");

    /* Preset selector dropdown (up to 16) */
    const char *names[ED_WAVE_MAX_PRESETS];
    for (uint32_t i = 0u; i < d->count; ++i) names[i] = d->presets[i].name;
    int sel = (int)d->selected;
    if (ed_ui_dropdown("Preset", &sel, names, (int)d->count)) {
        if (sel >= 0 && (uint32_t)sel < d->count) {
            d->selected = (uint32_t)sel;
            act = ED_WAVE_ACT_SELECTED;
        }
    }

    /* Preset CRUD + Save/Load row */
    {
        static const float w5[5] = { 1.0f, 1.0f, 1.0f, 1.15f, 1.15f };
        ed_ui_row_begin(5, w5);
        if (ed_ui_button("+New", ED_BTN_DEFAULT)) {
            if (ed_wave_designer_add(d, NULL)) act = ED_WAVE_ACT_CHANGED;
            else ed_ui_toast(ED_TOAST_WARN, "Max %u wave presets", ED_WAVE_MAX_PRESETS);
        }
        if (ed_ui_button("Dup", ED_BTN_DEFAULT)) {
            if (ed_wave_designer_duplicate(d, d->selected)) act = ED_WAVE_ACT_CHANGED;
            else ed_ui_toast(ED_TOAST_WARN, "Max %u wave presets", ED_WAVE_MAX_PRESETS);
        }
        if (ed_ui_button("Del", ED_BTN_DANGER)) {
            if (ed_wave_designer_remove(d, d->selected)) act = ED_WAVE_ACT_CHANGED;
        }
        if (ed_ui_button(d->dirty ? "Save*" : "Save", ED_BTN_DEFAULT)) {
            bool ok = ed_wave_designer_save(d, NULL);
            ed_ui_toast(ok ? ED_TOAST_OK : ED_TOAST_ERR, "%s", d->status);
            if (ok) act = ED_WAVE_ACT_SAVED;
        }
        if (ed_ui_button("Load", ED_BTN_GHOST)) {
            bool ok = ed_wave_designer_load(d, NULL);
            ed_ui_toast(ok ? ED_TOAST_OK : ED_TOAST_ERR, "%s", d->status);
            if (ok) act = ED_WAVE_ACT_LOADED;
        }
        ed_ui_row_end();
    }

    EdWavePreset *p = ed_wave_designer_current(d);
    if (!p) {
        ed_ui_pop_id();
        ed_ui_panel_end();
        return act;
    }

    /* Name + 1-click Spawn / Test Wave */
    if (ed_ui_input_text("wave_name", p->name, sizeof(p->name), "Encounter name")) {
        d->dirty = true;
        act = ED_WAVE_ACT_CHANGED;
    }

    if (ed_ui_button("Spawn / Test Wave", ED_BTN_PRIMARY)) {
        d->last_spawn_idx = d->selected;
        if (d->spawn_cb) {
            d->spawn_cb(p, d->selected, d->spawn_user);
        }
        ed_ui_toast(ED_TOAST_INFO, "Spawned '%s' (%u Rift / %u Dawn)",
                    p->name, p->rift_count, p->dawn_count);
        act = ED_WAVE_ACT_SPAWN;
    }

    ed_ui_spacing(4.0f);

    /* Army counts & stacked composition bar */
    if (ed_ui_section("Army Strength & Mood", true)) {
        int32_t rc = (int32_t)p->rift_count;
        int32_t dc = (int32_t)p->dawn_count;
        if (ed_ui_drag_i32("Rift Count", &rc, 25.0f, 0, (int32_t)HORDE_MAX_CAP, 500) & ED_EDIT_CHANGED) {
            p->rift_count = (uint32_t)rc;
            d->dirty = true;
            act = ED_WAVE_ACT_CHANGED;
        }
        if (ed_ui_drag_i32("Dawn Allies", &dc, 10.0f, 0, (int32_t)HORDE_MAX_CAP, 100) & ED_EDIT_CHANGED) {
            p->dawn_count = (uint32_t)dc;
            d->dirty = true;
            act = ED_WAVE_ACT_CHANGED;
        }

        int mood_i = (int)(p->mood < BOW_MOOD_COUNT ? p->mood : 0u);
        if (ed_ui_dropdown("BowMood", &mood_i, k_mood_names, (int)BOW_MOOD_COUNT)) {
            p->mood = (uint32_t)mood_i;
            d->dirty = true;
            act = ED_WAVE_ACT_CHANGED;
        }

        uint32_t counts[HORDE_ARCH_COUNT];
        ed_wave_preset_compute_counts(p, counts);
        uint32_t total = p->rift_count + p->dawn_count;
        char rb[16], db[16], tb[16];
        wd_fmt_count(p->rift_count, rb, sizeof(rb));
        wd_fmt_count(p->dawn_count, db, sizeof(db));
        wd_fmt_count(total, tb, sizeof(tb));

        uint32_t tot_col = total > HORDE_MAX_CAP ? ED_COL_WARN : ED_COL_TEXT_SECONDARY;
        ed_ui_label_fmt(ED_FONT_MONO, tot_col, "Total %s  (Rift %s · Dawn %s)%s",
                        tb, rb, db, total > HORDE_MAX_CAP ? "  [>131k]" : "");

        EdRect bar = ed_ui_next_rect(14.0f);
        wd_draw_comp_bar(p, counts, bar);

        /* Subtle mood swatch indicator */
        EdRect mr = ed_ui_next_rect(3.0f);
        ed_ui_draw_rect(mr, 1.5f, k_mood_colors[p->mood % BOW_MOOD_COUNT], 0u, 0.0f);
    }

    /* 6 Army-Formation Presets + 2D Top-Down Tactical Preview Canvas */
    if (ed_ui_section("Formation & Tactical Map", true)) {
        static const float w3[3] = { 1.0f, 1.0f, 1.0f };
        for (int row = 0; row < 2; ++row) {
            ed_ui_row_begin(3, w3);
            for (int col = 0; col < 3; ++col) {
                uint32_t fi = (uint32_t)(row * 3 + col);
                if (ed_ui_chip(k_form_names[fi], (uint32_t)p->formation == fi)) {
                    p->formation = (EdWaveFormation)fi;
                    d->dirty = true;
                    act = ED_WAVE_ACT_CHANGED;
                }
            }
            ed_ui_row_end();
        }

        static const float w2[2] = { 1.0f, 1.0f };
        ed_ui_row_begin(2, w2);
        if (ed_ui_chip("Local Zoom", !d->valley_view)) d->valley_view = false;
        if (ed_ui_chip("Valley 256m", d->valley_view)) d->valley_view = true;
        ed_ui_row_end();

        EdRect pv = ed_ui_next_rect(176.0f);
        bool pv_changed = false;
        ed_wave_designer_draw_preview(d, pv, &pv_changed);
        if (pv_changed) act = ED_WAVE_ACT_CHANGED;

        if (ed_ui_slider_f32("Radius (m)", &p->radius,
                             ED_WAVE_MIN_RADIUS_M, ED_WAVE_MAX_RADIUS_M, "%.0f m", 40.0f) & ED_EDIT_CHANGED) {
            d->dirty = true;
            act = ED_WAVE_ACT_CHANGED;
        }
        ed_ui_row_begin(2, w2);
        if (ed_ui_drag_f32("Center X", &p->center_x, 0.5f,
                           -HORDE_WORLD_HALF, HORDE_WORLD_HALF, "%.0f", 0.0f) & ED_EDIT_CHANGED) {
            d->dirty = true;
            act = ED_WAVE_ACT_CHANGED;
        }
        if (ed_ui_drag_f32("Center Z", &p->center_z, 0.5f,
                           -HORDE_WORLD_HALF, HORDE_WORLD_HALF, "%.0f", -20.0f) & ED_EDIT_CHANGED) {
            d->dirty = true;
            act = ED_WAVE_ACT_CHANGED;
        }
        ed_ui_row_end();

        if (ed_ui_slider_f32("Facing", &p->facing_deg, -180.0f, 180.0f, "%.0f deg", 0.0f) & ED_EDIT_CHANGED) {
            d->dirty = true;
            act = ED_WAVE_ACT_CHANGED;
        }
    }

    /* 8-Archetype Percentage Sliders with Auto-Normalize */
    if (ed_ui_section("Archetype Mix (8)", true)) {
        static const float w2[2] = { 1.3f, 0.9f };
        ed_ui_row_begin(2, w2);
        (void)ed_ui_toggle("Auto-Norm", &d->auto_normalize);
        if (ed_ui_button("Normalize", ED_BTN_GHOST)) {
            ed_wave_preset_normalize(p);
            d->dirty = true;
            act = ED_WAVE_ACT_CHANGED;
        }
        ed_ui_row_end();

        float rift_sum = 0.0f;
        for (uint32_t i = 0u; i < 6u; ++i) rift_sum += p->arch_pct[k_rift_order[i]];
        ed_ui_label_fmt(ED_FONT_UI_SM, 0xFFE36B78u, "RIFT FACTION (%.0f%%)", (double)rift_sum);

        static const float ws[2] = { 0.08f, 0.92f };
        for (uint32_t i = 0u; i < 6u; ++i) {
            uint32_t a = k_rift_order[i];
            ed_ui_row_begin(2, ws);
            EdRect sw = ed_ui_next_rect(ED_UI_ROW_H);
            ed_ui_draw_rect((EdRect){ sw.x + 1.0f, sw.y + 5.0f, fmaxf(6.0f, sw.w - 3.0f), 12.0f },
                            2.5f, k_arch_colors[a], 0x33FFFFFFu, 0.75f);
            float v = p->arch_pct[a];
            if (ed_ui_slider_f32(k_arch_names[a], &v, 0.0f, 100.0f, "%.1f%%", 0.0f) & ED_EDIT_CHANGED) {
                ed_wave_preset_set_arch_pct(p, a, v, d->auto_normalize);
                d->dirty = true;
                act = ED_WAVE_ACT_CHANGED;
            }
            ed_ui_row_end();
        }

        ed_ui_spacing(4.0f);
        float dawn_sum = p->arch_pct[HORDE_ARCH_DAWN_SENTINEL] + p->arch_pct[HORDE_ARCH_DAWN_STAG];
        ed_ui_label_fmt(ED_FONT_UI_SM, ED_COL_GOLD, "DAWN ALLIES (%.0f%%)", (double)dawn_sum);

        for (uint32_t i = 0u; i < 2u; ++i) {
            uint32_t a = k_dawn_order[i];
            ed_ui_row_begin(2, ws);
            EdRect sw = ed_ui_next_rect(ED_UI_ROW_H);
            ed_ui_draw_rect((EdRect){ sw.x + 1.0f, sw.y + 5.0f, fmaxf(6.0f, sw.w - 3.0f), 12.0f },
                            2.5f, k_arch_colors[a], 0x33FFFFFFu, 0.75f);
            float v = p->arch_pct[a];
            if (ed_ui_slider_f32(k_arch_names[a], &v, 0.0f, 100.0f, "%.1f%%", 50.0f) & ED_EDIT_CHANGED) {
                ed_wave_preset_set_arch_pct(p, a, v, d->auto_normalize);
                d->dirty = true;
                act = ED_WAVE_ACT_CHANGED;
            }
            ed_ui_row_end();
        }
    }

    if (d->status[0] != '\0') {
        ed_ui_spacing(2.0f);
        ed_ui_label(d->status, ED_FONT_UI_SM,
                    d->status_is_err ? ED_COL_ERR : ED_COL_TEXT_MUTED);
    }

    ed_ui_pop_id();
    ed_ui_panel_end();
    return act;
}
