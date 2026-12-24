/*
 * bow — 3D Catmull-Rom / Centripetal Spline Scatter Tool (`ed_spline.m`)
 *
 * Compiled with: -std=c23 -fobjc-arc -O3 -Wall -Wextra -Werror
 */

#include "ed_spline.h"

#import <Foundation/Foundation.h>

#include <math.h>
#include <stdio.h>
#include <string.h>

#define SP_PI_F      3.14159265358979323846f
#define SP_TAU_F     (2.0f * SP_PI_F)
#define SP_DEG2RAD_F (SP_PI_F / 180.0f)
#define SP_EPS_F     1e-4f
#define SP_VIS_LIFT  0.14f

/* -------------------------------------------------------------------------- */
/* 1. Small Math, RNG & Prop Defaults                                         */
/* -------------------------------------------------------------------------- */

static inline float sp_clampf(float v, float lo, float hi) {
    if (!isfinite(v)) return lo;
    return v < lo ? lo : (v > hi ? hi : v);
}

static inline float sp_lerpf(float a, float b, float t) {
    return a + (b - a) * t;
}

static inline float sp_dist4(const float a[4], const float b[4]) {
    float dx = b[0] - a[0];
    float dy = b[1] - a[1];
    float dz = b[2] - a[2];
    return sqrtf(dx * dx + dy * dy + dz * dz);
}

static inline uint32_t sp_pcg_next(uint32_t *state) {
    uint32_t x = *state;
    *state = x * 747796405u + 2891336453u;
    uint32_t w = ((x >> ((x >> 28u) + 4u)) ^ x) * 277803737u;
    return (w >> 22u) ^ w;
}

static inline uint32_t sp_hash_seed(uint32_t seed, uint32_t uid,
                                    uint32_t step, uint32_t side) {
    uint32_t h = seed ^ (uid * 2654435761u) ^ (step * 2246822519u) ^ (side * 3266489917u);
    (void)sp_pcg_next(&h);
    return h;
}

static inline float sp_rand01(uint32_t *state) {
    return (float)(sp_pcg_next(state) >> 8u) * (1.0f / 16777216.0f);
}

static inline void sp_copy_str(char *dst, size_t cap, const char *src) {
    if (!dst || cap == 0u) return;
    if (!src) { dst[0] = '\0'; return; }
    size_t n = strlen(src);
    if (n >= cap) n = cap - 1u;
    memcpy(dst, src, n);
    dst[n] = '\0';
}

static float sp_default_radius(uint32_t kind, float scale) {
    switch (kind) {
        case PROP_PINE:    return 0.48f * scale;
        case PROP_AUTUMN:  return 0.46f * scale;
        case PROP_BOULDER: return 0.85f * scale;
        case PROP_ARCH:    return 0.0f;
        case PROP_STONE:   return 0.64f * scale;
        case PROP_TARGET:  return 0.62f * scale;
        default:           return 0.50f * scale;
    }
}

static float sp_preview_height(uint32_t kind, float scale) {
    switch (kind) {
        case PROP_PINE:    return 4.2f * scale;
        case PROP_AUTUMN:  return 3.6f * scale;
        case PROP_BOULDER: return 1.1f * scale;
        case PROP_ARCH:    return 4.8f * scale;
        case PROP_STONE:   return 2.4f * scale;
        case PROP_TARGET:  return 1.8f * scale;
        default:           return 2.0f * scale;
    }
}

static uint32_t sp_kind_color(uint32_t kind) {
    switch (kind) {
        case PROP_PINE:    return 0xFF34D399u; /* emerald */
        case PROP_AUTUMN:  return 0xFFF59E0Bu; /* amber birch */
        case PROP_BOULDER: return 0xFF94A3B8u; /* slate */
        case PROP_ARCH:    return 0xFFF0B24Cu; /* gold */
        case PROP_STONE:   return 0xFFE2E8F0u; /* limestone */
        case PROP_TARGET:  return 0xFFF87171u; /* crimson */
        default:           return ED_COL_ACCENT;
    }
}

static inline float sp_sample_y(EdSplineTerrainFn fn, void *user,
                                float x, float z, float fallback_y) {
    if (!fn) return fallback_y;
    float h = fn(user, x, z);
    return isfinite(h) ? h : fallback_y;
}

static void sp_sanitize_scatter(EdSplineScatterCfg *c) {
    if (!c) return;
    if (c->kind_a >= PROP_KIND_COUNT) c->kind_a = PROP_PINE;
    if (c->kind_b >= PROP_KIND_COUNT) c->kind_b = PROP_AUTUMN;
    c->spacing_m      = sp_clampf(c->spacing_m, ED_SPLINE_SPACING_MIN_M, ED_SPLINE_SPACING_MAX_M);
    c->lateral_offset = sp_clampf(c->lateral_offset, -25.0f, 25.0f);
    c->yaw_offset_deg = sp_clampf(c->yaw_offset_deg, -180.0f, 180.0f);
    c->scale_min      = sp_clampf(c->scale_min, 0.2f, 4.0f);
    c->scale_max      = sp_clampf(c->scale_max, 0.2f, 4.0f);
    if (c->scale_max < c->scale_min) c->scale_max = c->scale_min;
    c->jitter_m       = sp_clampf(c->jitter_m, 0.0f, 8.0f);
    c->y_offset       = sp_clampf(c->y_offset, -4.0f, 8.0f);
}

/* -------------------------------------------------------------------------- */
/* 2. Lifecycle, Spline CRUD & Metadata                                       */
/* -------------------------------------------------------------------------- */

static const char *const kModeNames[ED_SPLINE_MODE_COUNT] = {
    "Uniform", "Centripetal", "Chordal"
};

static const char *const kPresetNames[ED_SPLINE_PRESET_COUNT] = {
    "Avenue", "Circle Ring", "S-Curve Trail", "Perimeter Arc"
};

static const char *const kPropKindNames[PROP_KIND_COUNT] = {
    "Pine", "Birch (Autumn)", "Boulder", "Arch", "Stone", "Target"
};

const char *ed_spline_mode_name(EdSplineMode mode) {
    return (uint32_t)mode < ED_SPLINE_MODE_COUNT ? kModeNames[mode] : "Centripetal";
}

const char *ed_spline_preset_name(EdSplinePreset preset) {
    return (uint32_t)preset < ED_SPLINE_PRESET_COUNT ? kPresetNames[preset] : "Avenue";
}

const char *ed_spline_prop_kind_name(uint32_t kind) {
    return kind < PROP_KIND_COUNT ? kPropKindNames[kind] : "Pine";
}

float ed_spline_mode_alpha(EdSplineMode mode) {
    switch (mode) {
        case ED_SPLINE_MODE_UNIFORM:     return 0.0f;
        case ED_SPLINE_MODE_CENTRIPETAL: return 0.5f;
        case ED_SPLINE_MODE_CHORDAL:     return 1.0f;
        default:                         return 0.5f;
    }
}

void ed_spline_scatter_default(EdSplineScatterCfg *cfg) {
    if (!cfg) return;
    memset(cfg, 0, sizeof(*cfg));
    cfg->kind_a           = PROP_PINE;
    cfg->kind_b           = PROP_AUTUMN;
    cfg->spacing_m        = 6.0f;
    cfg->lateral_offset   = 0.0f;
    cfg->yaw_offset_deg   = 0.0f;
    cfg->scale_min        = 0.90f;
    cfg->scale_max        = 1.15f;
    cfg->jitter_m         = 0.0f;
    cfg->y_offset         = -0.15f;
    cfg->seed             = ED_SPLINE_DEFAULT_SEED;
    cfg->alternate        = true;
    cfg->both_sides       = false;
    cfg->align_to_tangent = true;
    cfg->mirror_yaw       = false;
    cfg->ground_snap      = true;
    cfg->include_end      = true;
}

static void sp_init_one(EdSpline *sp, uint32_t uid, const char *name) {
    memset(sp, 0, sizeof(*sp));
    sp->uid            = uid;
    sp->selected_point = -1;
    sp->mode           = ED_SPLINE_MODE_CENTRIPETAL;
    sp->closed         = false;
    sp->visible        = true;
    sp->lut_dirty      = true;
    if (name && name[0] != '\0') {
        sp_copy_str(sp->name, sizeof(sp->name), name);
    } else {
        snprintf(sp->name, sizeof(sp->name), "Spline %u", uid);
    }
    ed_spline_scatter_default(&sp->scatter);
}

void ed_spline_tool_init(EdSplineTool *tool) {
    if (!tool) return;
    memset(tool, 0, sizeof(*tool));
    tool->active           = -1;
    tool->next_uid         = 1u;
    tool->show_preview     = true;
    tool->show_ghost_ticks = true;
    tool->show_handles     = true;
    tool->show_hull        = true;
    tool->show_inactive    = true;
    tool->snap_curve_vis   = true;
    sp_copy_str(tool->json_path, sizeof(tool->json_path), "splines.json");
    sp_copy_str(tool->last_status, sizeof(tool->last_status), "Ready — pick a preset or add points.");
}

int32_t ed_spline_add(EdSplineTool *tool, const char *name) {
    if (!tool || tool->count >= ED_SPLINE_MAX_SPLINES) return -1;
    uint32_t idx = tool->count++;
    uint32_t uid = tool->next_uid++;
    if (uid == 0u) uid = tool->next_uid++;
    sp_init_one(&tool->splines[idx], uid, name);
    tool->active = (int32_t)idx;
    return (int32_t)idx;
}

int32_t ed_spline_duplicate(EdSplineTool *tool, int32_t idx) {
    if (!tool || idx < 0 || (uint32_t)idx >= tool->count) return -1;
    if (tool->count >= ED_SPLINE_MAX_SPLINES) return -1;
    uint32_t dst = tool->count++;
    tool->splines[dst] = tool->splines[idx];
    uint32_t uid = tool->next_uid++;
    if (uid == 0u) uid = tool->next_uid++;
    tool->splines[dst].uid = uid;
    char buf[ED_SPLINE_NAME_CAP];
    snprintf(buf, sizeof(buf), "%.38s Copy", tool->splines[idx].name);
    sp_copy_str(tool->splines[dst].name, sizeof(tool->splines[dst].name), buf);
    tool->splines[dst].lut_dirty = true;
    tool->active = (int32_t)dst;
    return (int32_t)dst;
}

bool ed_spline_remove(EdSplineTool *tool, int32_t idx) {
    if (!tool || idx < 0 || (uint32_t)idx >= tool->count) return false;
    uint32_t u = (uint32_t)idx;
    if (u + 1u < tool->count) {
        memmove(&tool->splines[u], &tool->splines[u + 1u],
                (tool->count - u - 1u) * sizeof(EdSpline));
    }
    tool->count--;
    if (tool->count == 0u) {
        tool->active = -1;
    } else if (tool->active >= (int32_t)tool->count) {
        tool->active = (int32_t)tool->count - 1;
    }
    return true;
}

EdSpline *ed_spline_get_active(EdSplineTool *tool) {
    if (!tool || tool->active < 0 || (uint32_t)tool->active >= tool->count) return NULL;
    return &tool->splines[tool->active];
}

int32_t ed_spline_add_point(EdSpline *sp, float x, float y, float z) {
    if (!sp || sp->point_count >= ED_SPLINE_MAX_POINTS) return -1;
    if (!isfinite(x) || !isfinite(y) || !isfinite(z)) return -1;
    uint32_t idx = sp->point_count++;
    sp->points[idx][0] = x;
    sp->points[idx][1] = y;
    sp->points[idx][2] = z;
    sp->points[idx][3] = 1.0f;
    sp->selected_point = (int32_t)idx;
    sp->lut_dirty      = true;
    return (int32_t)idx;
}

int32_t ed_spline_insert_point(EdSpline *sp, uint32_t at_idx, float x, float y, float z) {
    if (!sp || sp->point_count >= ED_SPLINE_MAX_POINTS) return -1;
    if (!isfinite(x) || !isfinite(y) || !isfinite(z)) return -1;
    if (at_idx > sp->point_count) at_idx = sp->point_count;
    if (at_idx < sp->point_count) {
        memmove(&sp->points[at_idx + 1u], &sp->points[at_idx],
                (sp->point_count - at_idx) * sizeof(sp->points[0]));
    }
    sp->points[at_idx][0] = x;
    sp->points[at_idx][1] = y;
    sp->points[at_idx][2] = z;
    sp->points[at_idx][3] = 1.0f;
    sp->point_count++;
    sp->selected_point = (int32_t)at_idx;
    sp->lut_dirty      = true;
    return (int32_t)at_idx;
}

bool ed_spline_remove_point(EdSpline *sp, uint32_t idx) {
    if (!sp || idx >= sp->point_count) return false;
    if (idx + 1u < sp->point_count) {
        memmove(&sp->points[idx], &sp->points[idx + 1u],
                (sp->point_count - idx - 1u) * sizeof(sp->points[0]));
    }
    sp->point_count--;
    if (sp->point_count == 0u) {
        sp->selected_point = -1;
    } else if (sp->selected_point >= (int32_t)sp->point_count) {
        sp->selected_point = (int32_t)sp->point_count - 1;
    }
    sp->lut_dirty = true;
    return true;
}

bool ed_spline_set_point(EdSpline *sp, uint32_t idx, float x, float y, float z) {
    if (!sp || idx >= sp->point_count) return false;
    if (!isfinite(x) || !isfinite(y) || !isfinite(z)) return false;
    sp->points[idx][0] = x;
    sp->points[idx][1] = y;
    sp->points[idx][2] = z;
    sp->points[idx][3] = 1.0f;
    sp->lut_dirty      = true;
    return true;
}

void ed_spline_clear_points(EdSpline *sp) {
    if (!sp) return;
    sp->point_count    = 0u;
    sp->selected_point = -1;
    sp->lut_count      = 0u;
    sp->total_length_m = 0.0f;
    sp->lut_dirty      = true;
}

void ed_spline_reverse(EdSpline *sp) {
    if (!sp || sp->point_count < 2u) return;
    uint32_t n = sp->point_count;
    for (uint32_t i = 0u; i < n / 2u; ++i) {
        uint32_t j = n - 1u - i;
        for (int k = 0; k < 4; ++k) {
            float tmp = sp->points[i][k];
            sp->points[i][k] = sp->points[j][k];
            sp->points[j][k] = tmp;
        }
    }
    if (sp->selected_point >= 0 && (uint32_t)sp->selected_point < n) {
        sp->selected_point = (int32_t)(n - 1u - (uint32_t)sp->selected_point);
    }
    sp->lut_dirty = true;
}

void ed_spline_snap_points_to_ground(EdSpline *sp,
                                     EdSplineTerrainFn terrain_fn,
                                     void *terrain_user) {
    if (!sp || !terrain_fn) return;
    for (uint32_t i = 0u; i < sp->point_count; ++i) {
        sp->points[i][1] = sp_sample_y(terrain_fn, terrain_user,
                                       sp->points[i][0], sp->points[i][2],
                                       sp->points[i][1]);
    }
    sp->lut_dirty = true;
}

bool ed_spline_apply_preset(EdSpline *sp, EdSplinePreset preset,
                            float cx, float cy, float cz,
                            EdSplineTerrainFn terrain_fn,
                            void *terrain_user) {
    if (!sp) return false;
    if (!isfinite(cx)) cx = 0.0f;
    if (!isfinite(cy)) cy = 0.0f;
    if (!isfinite(cz)) cz = 0.0f;

    ed_spline_clear_points(sp);
    ed_spline_scatter_default(&sp->scatter);
    sp->mode    = ED_SPLINE_MODE_CENTRIPETAL;
    sp->visible = true;

    switch (preset) {
        case ED_SPLINE_PRESET_AVENUE: {
            sp_copy_str(sp->name, sizeof(sp->name), "Avenue");
            sp->closed = false;
            static const float kPts[5][2] = {
                {  0.0f,  24.0f },
                {  1.2f,  12.0f },
                {  0.0f,   0.0f },
                { -1.2f, -12.0f },
                {  0.0f, -24.0f },
            };
            for (int i = 0; i < 5; ++i) {
                float x = cx + kPts[i][0];
                float z = cz + kPts[i][1];
                float y = sp_sample_y(terrain_fn, terrain_user, x, z, cy);
                (void)ed_spline_add_point(sp, x, y, z);
            }
            sp->scatter.kind_a           = PROP_PINE;
            sp->scatter.kind_b           = PROP_AUTUMN;
            sp->scatter.alternate        = true;
            sp->scatter.spacing_m        = 7.0f;
            sp->scatter.lateral_offset   = 5.0f;
            sp->scatter.both_sides       = true;
            sp->scatter.align_to_tangent = true;
            sp->scatter.scale_min        = 0.95f;
            sp->scatter.scale_max        = 1.25f;
            sp->scatter.jitter_m         = 0.25f;
            break;
        }
        case ED_SPLINE_PRESET_CIRCLE_RING: {
            sp_copy_str(sp->name, sizeof(sp->name), "Circle Ring");
            sp->closed = true;
            const uint32_t n = 12u;
            const float r = 16.0f;
            for (uint32_t i = 0u; i < n; ++i) {
                float ang = ((float)i / (float)n) * SP_TAU_F;
                float x = cx + sinf(ang) * r;
                float z = cz + cosf(ang) * r;
                float y = sp_sample_y(terrain_fn, terrain_user, x, z, cy);
                (void)ed_spline_add_point(sp, x, y, z);
            }
            sp->scatter.kind_a           = PROP_ARCH;
            sp->scatter.kind_b           = PROP_STONE;
            sp->scatter.alternate        = true;
            sp->scatter.spacing_m        = 8.4f;
            sp->scatter.lateral_offset   = 0.0f;
            sp->scatter.both_sides       = false;
            sp->scatter.align_to_tangent = true;
            sp->scatter.yaw_offset_deg   = 90.0f;
            sp->scatter.scale_min        = 0.90f;
            sp->scatter.scale_max        = 1.08f;
            sp->scatter.jitter_m         = 0.0f;
            break;
        }
        case ED_SPLINE_PRESET_S_CURVE_TRAIL: {
            sp_copy_str(sp->name, sizeof(sp->name), "S-Curve Trail");
            sp->closed = false;
            static const float kPts[7][2] = {
                { -10.0f,  26.0f },
                {  -2.0f,  17.0f },
                {   9.0f,   8.0f },
                {   0.0f,   0.0f },
                {  -9.0f,  -8.0f },
                {   2.0f, -17.0f },
                {  10.0f, -26.0f },
            };
            for (int i = 0; i < 7; ++i) {
                float x = cx + kPts[i][0];
                float z = cz + kPts[i][1];
                float y = sp_sample_y(terrain_fn, terrain_user, x, z, cy);
                (void)ed_spline_add_point(sp, x, y, z);
            }
            sp->scatter.kind_a           = PROP_AUTUMN;
            sp->scatter.kind_b           = PROP_STONE;
            sp->scatter.alternate        = true;
            sp->scatter.spacing_m        = 6.0f;
            sp->scatter.lateral_offset   = 3.6f;
            sp->scatter.both_sides       = true;
            sp->scatter.align_to_tangent = true;
            sp->scatter.scale_min        = 0.85f;
            sp->scatter.scale_max        = 1.20f;
            sp->scatter.jitter_m         = 0.45f;
            break;
        }
        case ED_SPLINE_PRESET_PERIMETER_ARC: {
            sp_copy_str(sp->name, sizeof(sp->name), "Perimeter Arc");
            sp->closed = false;
            const uint32_t n = 9u;
            const float r = 24.0f;
            for (uint32_t i = 0u; i < n; ++i) {
                float frac = (float)i / (float)(n - 1u);
                float ang = (-0.5f + frac) * SP_PI_F; /* -90..+90 deg facing -Z */
                float x = cx + sinf(ang) * r;
                float z = cz - cosf(ang) * r;
                float y = sp_sample_y(terrain_fn, terrain_user, x, z, cy);
                (void)ed_spline_add_point(sp, x, y, z);
            }
            sp->scatter.kind_a           = PROP_STONE;
            sp->scatter.kind_b           = PROP_TARGET;
            sp->scatter.alternate        = true;
            sp->scatter.spacing_m        = 5.5f;
            sp->scatter.lateral_offset   = 0.0f;
            sp->scatter.both_sides       = false;
            sp->scatter.align_to_tangent = true;
            sp->scatter.yaw_offset_deg   = 90.0f;
            sp->scatter.scale_min        = 0.95f;
            sp->scatter.scale_max        = 1.10f;
            sp->scatter.jitter_m         = 0.0f;
            break;
        }
        default:
            return false;
    }

    sp->selected_point = sp->point_count > 0u ? 0 : -1;
    ed_spline_rebuild_lut(sp);
    return true;
}

/* -------------------------------------------------------------------------- */
/* 3. Barry-Goldman Catmull-Rom & Arc-Length LUT                              */
/* -------------------------------------------------------------------------- */

uint32_t ed_spline_segment_count(const EdSpline *sp) {
    if (!sp || sp->point_count < 2u) return 0u;
    if (sp->closed && sp->point_count >= 3u) return sp->point_count;
    return sp->point_count - 1u;
}

static inline float sp_knot_dt(const float a[4], const float b[4], float alpha) {
    if (alpha <= 0.0f) return 1.0f;
    float d = sp_dist4(a, b);
    if (d < SP_EPS_F) d = SP_EPS_F;
    if (alpha == 0.5f) return sqrtf(d);
    if (alpha == 1.0f) return d;
    return powf(d, alpha);
}

static void sp_gather_seg(const EdSpline *sp, uint32_t seg,
                          float p0[4], float p1[4], float p2[4], float p3[4]) {
    uint32_t n = sp->point_count;
    if (sp->closed && n >= 3u) {
        uint32_t i0 = (seg + n - 1u) % n;
        uint32_t i1 = seg % n;
        uint32_t i2 = (seg + 1u) % n;
        uint32_t i3 = (seg + 2u) % n;
        memcpy(p0, sp->points[i0], sizeof(float) * 4u);
        memcpy(p1, sp->points[i1], sizeof(float) * 4u);
        memcpy(p2, sp->points[i2], sizeof(float) * 4u);
        memcpy(p3, sp->points[i3], sizeof(float) * 4u);
        return;
    }

    uint32_t i1 = seg < n - 1u ? seg : n - 2u;
    uint32_t i2 = i1 + 1u;
    memcpy(p1, sp->points[i1], sizeof(float) * 4u);
    memcpy(p2, sp->points[i2], sizeof(float) * 4u);

    if (i1 == 0u) {
        p0[0] = 2.0f * p1[0] - p2[0];
        p0[1] = 2.0f * p1[1] - p2[1];
        p0[2] = 2.0f * p1[2] - p2[2];
        p0[3] = 1.0f;
    } else {
        memcpy(p0, sp->points[i1 - 1u], sizeof(float) * 4u);
    }

    if (i2 + 1u >= n) {
        p3[0] = 2.0f * p2[0] - p1[0];
        p3[1] = 2.0f * p2[1] - p1[1];
        p3[2] = 2.0f * p2[2] - p1[2];
        p3[3] = 1.0f;
    } else {
        memcpy(p3, sp->points[i2 + 1u], sizeof(float) * 4u);
    }
}

static void sp_eval_catmull_seg(const float p0[4], const float p1[4],
                                const float p2[4], const float p3[4],
                                float alpha, float local_t, float out[4]) {
    float t0 = 0.0f;
    float t1 = t0 + sp_knot_dt(p0, p1, alpha);
    float t2 = t1 + sp_knot_dt(p1, p2, alpha);
    float t3 = t2 + sp_knot_dt(p2, p3, alpha);
    float t  = sp_lerpf(t1, t2, sp_clampf(local_t, 0.0f, 1.0f));

    float i10 = 1.0f / (t1 - t0);
    float i21 = 1.0f / (t2 - t1);
    float i32 = 1.0f / (t3 - t2);
    float i20 = 1.0f / (t2 - t0);
    float i31 = 1.0f / (t3 - t1);

    for (int k = 0; k < 3; ++k) {
        float a1 = (t1 - t) * i10 * p0[k] + (t - t0) * i10 * p1[k];
        float a2 = (t2 - t) * i21 * p1[k] + (t - t1) * i21 * p2[k];
        float a3 = (t3 - t) * i32 * p2[k] + (t - t2) * i32 * p3[k];
        float b1 = (t2 - t) * i20 * a1    + (t - t0) * i20 * a2;
        float b2 = (t3 - t) * i31 * a2    + (t - t1) * i31 * a3;
        out[k]   = (t2 - t) * i21 * b1    + (t - t1) * i21 * b2;
    }
    out[3] = 1.0f;
}

static void sp_eval_global_u(const EdSpline *sp, float u, float out_pos[4]) {
    uint32_t segs = ed_spline_segment_count(sp);
    if (segs == 0u) {
        if (sp && sp->point_count == 1u) {
            memcpy(out_pos, sp->points[0], sizeof(float) * 4u);
        } else {
            out_pos[0] = out_pos[1] = out_pos[2] = 0.0f;
            out_pos[3] = 1.0f;
        }
        return;
    }
    float fsegs = (float)segs;
    if (sp->closed && sp->point_count >= 3u) {
        u = fmodf(u, fsegs);
        if (u < 0.0f) u += fsegs;
    } else {
        u = sp_clampf(u, 0.0f, fsegs);
    }
    uint32_t seg = (uint32_t)floorf(u);
    if (seg >= segs) seg = segs - 1u;
    float lt = u - (float)seg;

    float p0[4], p1[4], p2[4], p3[4];
    sp_gather_seg(sp, seg, p0, p1, p2, p3);
    sp_eval_catmull_seg(p0, p1, p2, p3, ed_spline_mode_alpha(sp->mode), lt, out_pos);
}

static void sp_eval_global_u_with_tan(const EdSpline *sp, float u,
                                      float out_pos[4], float out_tan[4]) {
    if (out_pos) sp_eval_global_u(sp, u, out_pos);
    if (!out_tan) return;

    uint32_t segs = ed_spline_segment_count(sp);
    float fsegs = (float)segs;
    const float du = 0.0025f;
    float ua = u - du;
    float ub = u + du;
    if (!(sp->closed && sp->point_count >= 3u)) {
        if (ua < 0.0f) ua = 0.0f;
        if (ub > fsegs) ub = fsegs;
    }
    float pa[4], pb[4];
    sp_eval_global_u(sp, ua, pa);
    sp_eval_global_u(sp, ub, pb);
    float tx = pb[0] - pa[0];
    float ty = pb[1] - pa[1];
    float tz = pb[2] - pa[2];
    float len = sqrtf(tx * tx + ty * ty + tz * tz);
    if (len > 1e-6f) {
        float inv = 1.0f / len;
        out_tan[0] = tx * inv;
        out_tan[1] = ty * inv;
        out_tan[2] = tz * inv;
    } else {
        out_tan[0] = 0.0f;
        out_tan[1] = 0.0f;
        out_tan[2] = 1.0f;
    }
    out_tan[3] = 0.0f;
}

static uint32_t sp_build_lut_into(const EdSpline *sp,
                                  float out_s[ED_SPLINE_MAX_LUT],
                                  float out_u[ED_SPLINE_MAX_LUT],
                                  float *out_total) {
    uint32_t segs = ed_spline_segment_count(sp);
    if (segs == 0u) {
        if (out_total) *out_total = 0.0f;
        return 0u;
    }
    float alpha = ed_spline_mode_alpha(sp->mode);
    uint32_t k = 0u;
    float accum = 0.0f;
    float prev[4];
    memcpy(prev, sp->points[0], sizeof(prev));
    out_s[0] = 0.0f;
    out_u[0] = 0.0f;
    k = 1u;

    for (uint32_t seg = 0u; seg < segs; ++seg) {
        float p0[4], p1[4], p2[4], p3[4];
        sp_gather_seg(sp, seg, p0, p1, p2, p3);
        for (uint32_t sub = 1u; sub <= ED_SPLINE_LUT_SUBSTEPS; ++sub) {
            if (k >= ED_SPLINE_MAX_LUT) break;
            float lt = (float)sub / (float)ED_SPLINE_LUT_SUBSTEPS;
            float cur[4];
            sp_eval_catmull_seg(p0, p1, p2, p3, alpha, lt, cur);
            accum += sp_dist4(prev, cur);
            out_s[k] = accum;
            out_u[k] = (float)seg + lt;
            memcpy(prev, cur, sizeof(prev));
            ++k;
        }
    }
    if (out_total) *out_total = accum;
    return k;
}

void ed_spline_rebuild_lut(EdSpline *sp) {
    if (!sp) return;
    sp->lut_count = sp_build_lut_into(sp, sp->lut_s, sp->lut_u, &sp->total_length_m);
    sp->lut_dirty = false;
}

float ed_spline_length(EdSpline *sp) {
    if (!sp) return 0.0f;
    if (sp->lut_dirty) ed_spline_rebuild_lut(sp);
    return sp->total_length_m;
}

bool ed_spline_eval_u(const EdSpline *sp, float u01,
                      float out_pos[4], float out_tan[4]) {
    uint32_t segs = ed_spline_segment_count(sp);
    if (segs == 0u) return false;
    float u = u01 * (float)segs;
    sp_eval_global_u_with_tan(sp, u, out_pos, out_tan);
    return true;
}

static float sp_lut_lookup_u(const float *lut_s, const float *lut_u,
                             uint32_t lut_count, float total_len,
                             bool closed, float dist_m) {
    if (lut_count < 2u || total_len <= SP_EPS_F) return 0.0f;
    if (closed) {
        dist_m = fmodf(dist_m, total_len);
        if (dist_m < 0.0f) dist_m += total_len;
    } else {
        dist_m = sp_clampf(dist_m, 0.0f, total_len);
    }
    if (dist_m <= 0.0f) return lut_u[0];
    if (dist_m >= total_len) return lut_u[lut_count - 1u];

    uint32_t lo = 0u;
    uint32_t hi = lut_count - 1u;
    while (lo + 1u < hi) {
        uint32_t mid = lo + (hi - lo) / 2u;
        if (lut_s[mid] <= dist_m) lo = mid;
        else hi = mid;
    }
    float s0 = lut_s[lo];
    float s1 = lut_s[hi];
    float span = s1 - s0;
    float frac = span > 1e-6f ? (dist_m - s0) / span : 0.0f;
    return sp_lerpf(lut_u[lo], lut_u[hi], frac);
}

bool ed_spline_eval_at_dist(const EdSpline *sp, float dist_m,
                            float out_pos[4], float out_tan[4]) {
    if (ed_spline_segment_count(sp) == 0u) return false;

    float tmp_s[ED_SPLINE_MAX_LUT];
    float tmp_u[ED_SPLINE_MAX_LUT];
    const float *ls = sp->lut_s;
    const float *lu = sp->lut_u;
    uint32_t lc = sp->lut_count;
    float total = sp->total_length_m;

    if (sp->lut_dirty || lc < 2u) {
        lc = sp_build_lut_into(sp, tmp_s, tmp_u, &total);
        ls = tmp_s;
        lu = tmp_u;
    }
    if (lc < 2u) return false;

    bool is_closed = sp->closed && sp->point_count >= 3u;
    float u = sp_lut_lookup_u(ls, lu, lc, total, is_closed, dist_m);
    sp_eval_global_u_with_tan(sp, u, out_pos, out_tan);
    return true;
}

/* -------------------------------------------------------------------------- */
/* 4. Scatter Generation & 1-Click Bake                                       */
/* -------------------------------------------------------------------------- */

static uint32_t sp_step_count_for_len(float total_len, float spacing_m,
                                      bool is_closed, bool include_end) {
    if (total_len <= SP_EPS_F) return 0u;
    float step = sp_clampf(spacing_m, ED_SPLINE_SPACING_MIN_M, ED_SPLINE_SPACING_MAX_M);
    if (is_closed) {
        uint32_t n = (uint32_t)floorf(total_len / step);
        return n > 0u ? n : 1u;
    }
    uint32_t n = (uint32_t)floorf(total_len / step) + 1u;
    float last_d = (float)(n - 1u) * step;
    if (!include_end && n > 1u && (total_len - last_d) < step * 0.1f) {
        n--;
    }
    return n;
}

uint32_t ed_spline_estimate_count(EdSpline *sp, uint32_t max_cap) {
    if (!sp) return 0u;
    float len = ed_spline_length(sp);
    bool is_closed = sp->closed && sp->point_count >= 3u;
    uint32_t steps = sp_step_count_for_len(len, sp->scatter.spacing_m,
                                           is_closed, sp->scatter.include_end);
    bool dual = sp->scatter.both_sides && fabsf(sp->scatter.lateral_offset) > 1e-3f;
    uint32_t total = steps * (dual ? 2u : 1u);
    if (max_cap > 0u && total > max_cap) total = max_cap;
    return total;
}

uint32_t ed_spline_generate_props(const EdSpline *sp,
                                  EdSplineTerrainFn terrain_fn,
                                  void *terrain_user,
                                  BowProp *out_props, uint32_t max_out) {
    if (!sp || !out_props || max_out == 0u) return 0u;
    if (ed_spline_segment_count(sp) == 0u) return 0u;

    EdSplineScatterCfg cfg = sp->scatter;
    sp_sanitize_scatter(&cfg);

    float tmp_s[ED_SPLINE_MAX_LUT];
    float tmp_u[ED_SPLINE_MAX_LUT];
    const float *ls = sp->lut_s;
    const float *lu = sp->lut_u;
    uint32_t lc = sp->lut_count;
    float total_len = sp->total_length_m;

    if (sp->lut_dirty || lc < 2u) {
        lc = sp_build_lut_into(sp, tmp_s, tmp_u, &total_len);
        ls = tmp_s;
        lu = tmp_u;
    }
    if (lc < 2u || total_len <= SP_EPS_F) return 0u;

    bool is_closed = sp->closed && sp->point_count >= 3u;
    uint32_t steps = sp_step_count_for_len(total_len, cfg.spacing_m,
                                           is_closed, cfg.include_end);
    /* For closed loops, distribute evenly around the full circumference so the
     * seam between the last and first instance matches every other gap. */
    float step_d = is_closed ? (total_len / (float)steps) : cfg.spacing_m;
    bool dual = cfg.both_sides && fabsf(cfg.lateral_offset) > 1e-3f;
    uint32_t sides = dual ? 2u : 1u;
    float yaw_off_rad = cfg.yaw_offset_deg * SP_DEG2RAD_F;

    uint32_t emitted = 0u;
    for (uint32_t i = 0u; i < steps && emitted < max_out; ++i) {
        float dist = (float)i * step_d;
        if (!is_closed && dist > total_len) dist = total_len;
        float u = sp_lut_lookup_u(ls, lu, lc, total_len, is_closed, dist);
        float pos[4], tan[4];
        sp_eval_global_u_with_tan(sp, u, pos, tan);

        /* Horizontal forward & right (bow_core: +Z -> (sin yaw, cos yaw)). */
        float fx = tan[0];
        float fz = tan[2];
        float flen = sqrtf(fx * fx + fz * fz);
        if (flen > 1e-5f) {
            fx /= flen;
            fz /= flen;
        } else {
            fx = 0.0f;
            fz = 1.0f;
        }
        float rx = fz;
        float rz = -fx;
        float base_yaw = cfg.align_to_tangent ? atan2f(fx, fz) : 0.0f;
        uint32_t kind = (cfg.alternate && (i & 1u)) ? cfg.kind_b : cfg.kind_a;

        for (uint32_t side = 0u; side < sides && emitted < max_out; ++side) {
            float sign = (side == 0u) ? 1.0f : -1.0f;
            float lat = cfg.lateral_offset * sign;
            uint32_t rng = sp_hash_seed(cfg.seed, sp->uid, i, side);

            float jx = 0.0f, jz = 0.0f;
            if (cfg.jitter_m > 0.0f) {
                float jang = sp_rand01(&rng) * SP_TAU_F;
                float jrad = sqrtf(sp_rand01(&rng)) * cfg.jitter_m;
                jx = cosf(jang) * jrad;
                jz = sinf(jang) * jrad;
            } else {
                (void)sp_pcg_next(&rng);
                (void)sp_pcg_next(&rng);
            }

            float sc = sp_lerpf(cfg.scale_min, cfg.scale_max, sp_rand01(&rng));
            float tint = sp_lerpf(0.36f, 0.78f, sp_rand01(&rng));
            float rand_yaw = cfg.align_to_tangent ? 0.0f : (sp_rand01(&rng) * SP_TAU_F - SP_PI_F);

            float px = pos[0] + rx * lat + jx;
            float pz = pos[2] + rz * lat + jz;
            float py = cfg.ground_snap
                ? sp_sample_y(terrain_fn, terrain_user, px, pz, pos[1])
                : pos[1];
            py += cfg.y_offset;

            float yaw = base_yaw + yaw_off_rad + rand_yaw;
            if (dual && side == 1u && cfg.mirror_yaw) {
                yaw += SP_PI_F;
            }
            /* Wrap yaw to [-pi, pi] */
            yaw = fmodf(yaw + SP_PI_F, SP_TAU_F);
            if (yaw < 0.0f) yaw += SP_TAU_F;
            yaw -= SP_PI_F;

            BowProp *bp = &out_props[emitted++];
            bp->x      = px;
            bp->y      = py;
            bp->z      = pz;
            bp->scale  = sc;
            bp->yaw    = yaw;
            bp->kind   = kind;
            bp->tint   = tint;
            bp->radius = sp_default_radius(kind, sc);
        }
    }
    return emitted;
}

uint32_t ed_spline_bake(EdSplineTool *tool, int32_t spline_idx,
                        EdSplineTerrainFn terrain_fn, void *terrain_user,
                        EdSplineBakeFn bake_fn, void *bake_user) {
    if (!tool || spline_idx < 0 || (uint32_t)spline_idx >= tool->count) return 0u;
    EdSpline *sp = &tool->splines[spline_idx];
    if (sp->lut_dirty) ed_spline_rebuild_lut(sp);

    BowProp buf[ED_SPLINE_MAX_PREVIEW];
    uint32_t gen = ed_spline_generate_props(sp, terrain_fn, terrain_user,
                                            buf, ED_SPLINE_MAX_PREVIEW);
    if (gen == 0u) {
        snprintf(tool->last_status, sizeof(tool->last_status),
                 "Nothing to bake (need >= 2 points).");
        tool->last_baked_count = 0u;
        return 0u;
    }
    if (!bake_fn) {
        snprintf(tool->last_status, sizeof(tool->last_status),
                 "Generated %u props (no bake callback bound).", gen);
        tool->last_baked_count = 0u;
        return 0u;
    }
    uint32_t accepted = bake_fn(bake_user, buf, gen, sp->name);
    tool->last_baked_count = accepted;
    snprintf(tool->last_status, sizeof(tool->last_status),
             "Baked %u/%u props from \"%s\".", accepted, gen, sp->name);
    return accepted;
}

/* -------------------------------------------------------------------------- */
/* 5. Live 3D Preview                                                         */
/* -------------------------------------------------------------------------- */

static inline void sp_emit_line(EdSplineLineFn fn, void *user,
                                const float a[4], const float b[4],
                                uint32_t col, float w_pt, bool depth_cue) {
    if (fn) fn(user, a, b, col, w_pt, depth_cue);
    else    ed_gizmo_line(a, b, col, w_pt, depth_cue);
}

static void sp_emit_ring_xz(EdSplineLineFn fn, void *user,
                            const float c[4], float r,
                            uint32_t col, float w_pt, bool depth_cue) {
    if (!fn) {
        static const float kUp[4] = { 0.0f, 1.0f, 0.0f, 0.0f };
        ed_gizmo_ring(c, kUp, r, col, w_pt, depth_cue);
        return;
    }
    const int segs = 12;
    float prev[4] = { c[0] + r, c[1], c[2], 1.0f };
    for (int i = 1; i <= segs; ++i) {
        float ang = ((float)i / (float)segs) * SP_TAU_F;
        float cur[4] = { c[0] + cosf(ang) * r, c[1], c[2] + sinf(ang) * r, 1.0f };
        fn(user, prev, cur, col, w_pt, depth_cue);
        memcpy(prev, cur, sizeof(prev));
    }
}

static void sp_draw_curve_one(EdSpline *sp, bool is_active, bool drape,
                              bool show_hull, EdSplineTerrainFn tfn, void *tuser,
                              EdSplineLineFn lfn, void *luser) {
    uint32_t segs = ed_spline_segment_count(sp);
    if (segs == 0u) return;
    if (sp->lut_dirty) ed_spline_rebuild_lut(sp);

    uint32_t col = is_active ? ED_COL_GOLD : 0x789AA1B0u;
    float w_pt   = is_active ? 2.4f : 1.4f;
    bool snap    = drape && sp->scatter.ground_snap && (tfn != NULL);
    float lat    = is_active ? sp->scatter.lateral_offset : 0.0f;
    bool has_lat = fabsf(lat) > 0.05f;
    bool dual    = has_lat && sp->scatter.both_sides;

    if (is_active && show_hull && sp->point_count >= 2u) {
        uint32_t hcount = (sp->closed && sp->point_count >= 3u)
            ? sp->point_count : (sp->point_count - 1u);
        for (uint32_t i = 0u; i < hcount; ++i) {
            uint32_t j = (i + 1u) % sp->point_count;
            float a[4] = { sp->points[i][0], sp->points[i][1] + SP_VIS_LIFT, sp->points[i][2], 1.0f };
            float b[4] = { sp->points[j][0], sp->points[j][1] + SP_VIS_LIFT, sp->points[j][2], 1.0f };
            sp_emit_line(lfn, luser, a, b, 0x45CBD5E1u, 1.0f, true);
        }
    }

    const uint32_t sub = is_active ? 10u : 6u;
    uint32_t total_steps = segs * sub;
    float prev[4], prev_r[4], prev_l[4];
    for (uint32_t i = 0u; i <= total_steps; ++i) {
        float u = (float)i / (float)sub;
        float p[4], t[4];
        sp_eval_global_u_with_tan(sp, u, p, has_lat ? t : NULL);
        if (snap) p[1] = sp_sample_y(tfn, tuser, p[0], p[2], p[1]);
        p[1] += SP_VIS_LIFT;

        float pr[4] = { 0, 0, 0, 1 }, pl[4] = { 0, 0, 0, 1 };
        if (has_lat) {
            float fx = t[0], fz = t[2];
            float fl = sqrtf(fx * fx + fz * fz);
            if (fl > 1e-5f) { fx /= fl; fz /= fl; } else { fx = 0.0f; fz = 1.0f; }
            float rx = fz, rz = -fx;
            pr[0] = p[0] + rx * lat;
            pr[2] = p[2] + rz * lat;
            pr[1] = (snap ? sp_sample_y(tfn, tuser, pr[0], pr[2], p[1] - SP_VIS_LIFT) : (p[1] - SP_VIS_LIFT)) + SP_VIS_LIFT;
            if (dual) {
                pl[0] = p[0] - rx * lat;
                pl[2] = p[2] - rz * lat;
                pl[1] = (snap ? sp_sample_y(tfn, tuser, pl[0], pl[2], p[1] - SP_VIS_LIFT) : (p[1] - SP_VIS_LIFT)) + SP_VIS_LIFT;
            }
        }

        if (i > 0u) {
            sp_emit_line(lfn, luser, prev, p, col, w_pt, true);
            if (has_lat) {
                sp_emit_line(lfn, luser, prev_r, pr, 0x70F0B24Cu, 1.1f, true);
                if (dual) sp_emit_line(lfn, luser, prev_l, pl, 0x70F0B24Cu, 1.1f, true);
            }
        }
        memcpy(prev, p, sizeof(prev));
        if (has_lat) {
            memcpy(prev_r, pr, sizeof(prev_r));
            if (dual) memcpy(prev_l, pl, sizeof(prev_l));
        }
    }
}

bool ed_spline_draw_preview(EdSplineTool *tool, const EdInput *in,
                            bool allow_hit, const EdSplineCallbacks *cbs) {
    if (!tool || !tool->show_preview) return false;

    EdSplineTerrainFn tfn = cbs ? cbs->terrain_fn : NULL;
    void *tuser           = cbs ? cbs->terrain_user : NULL;
    EdSplineLineFn lfn    = cbs ? cbs->line_fn : NULL;
    void *luser           = cbs ? cbs->line_user : NULL;

    bool changed = false;

    for (uint32_t i = 0u; i < tool->count; ++i) {
        EdSpline *sp = &tool->splines[i];
        if (!sp->visible) continue;
        bool is_active = ((int32_t)i == tool->active);
        if (!is_active && !tool->show_inactive) continue;
        sp_draw_curve_one(sp, is_active, tool->snap_curve_vis,
                          tool->show_hull, tfn, tuser, lfn, luser);
    }

    EdSpline *act = ed_spline_get_active(tool);
    if (!act || !act->visible) {
        tool->last_preview_count = 0u;
        return false;
    }

    /* Ghost instance ticks */
    if (tool->show_ghost_ticks) {
        BowProp ghosts[ED_SPLINE_MAX_PREVIEW];
        uint32_t n = ed_spline_generate_props(act, tfn, tuser,
                                              ghosts, ED_SPLINE_MAX_PREVIEW);
        tool->last_preview_count = n;
        for (uint32_t i = 0u; i < n; ++i) {
            const BowProp *g = &ghosts[i];
            uint32_t col = sp_kind_color(g->kind);
            float base_y = g->y - act->scatter.y_offset + 0.08f;
            float base[4] = { g->x, base_y, g->z, 1.0f };
            float h = sp_preview_height(g->kind, g->scale);
            float top[4] = { g->x, base_y + h, g->z, 1.0f };
            float r = g->radius > 0.1f ? g->radius : (1.1f * g->scale);
            float fwd_len = fmaxf(0.9f, r * 1.45f);
            float tip[4] = {
                g->x + sinf(g->yaw) * fwd_len,
                base_y + 0.25f,
                g->z + cosf(g->yaw) * fwd_len,
                1.0f
            };
            float mid[4] = { g->x, base_y + 0.25f, g->z, 1.0f };

            sp_emit_ring_xz(lfn, luser, base, r, (col & 0x00FFFFFFu) | 0xB8000000u, 1.3f, true);
            sp_emit_line(lfn, luser, base, top, col, 1.6f, true);
            sp_emit_line(lfn, luser, mid, tip, ED_COL_TEXT_PRIMARY, 1.4f, true);
        }
    } else {
        tool->last_preview_count = ed_spline_estimate_count(act, ED_SPLINE_MAX_PREVIEW);
    }

    /* Control-point handles */
    if (tool->show_handles) {
        for (uint32_t i = 0u; i < act->point_count; ++i) {
            bool sel = ((int32_t)i == act->selected_point);
            uint32_t col = sel ? ED_COL_BONE_SEL : (i == 0u ? ED_COL_OK : ED_COL_ACCENT);
            float hp[4] = {
                act->points[i][0],
                act->points[i][1] + SP_VIS_LIFT,
                act->points[i][2],
                1.0f
            };
            if (!lfn && in) {
                uint64_t hid = (0x53504C4E00000000ull)
                             | ((uint64_t)(act->uid & 0xFFFFu) << 16u)
                             | (uint64_t)i;
                EdGizmoDelta d = ed_gizmo_manipulate_point(
                    hid, in, hp, sel ? 8.5f : 6.5f, col, allow_hit);
                if (d.events & ED_GEV_STARTED) {
                    act->selected_point = (int32_t)i;
                    changed = true;
                }
                if (d.events & ED_GEV_CHANGED) {
                    act->points[i][0] += d.dpos[0];
                    act->points[i][1] += d.dpos[1];
                    act->points[i][2] += d.dpos[2];
                    act->selected_point = (int32_t)i;
                    act->lut_dirty = true;
                    changed = true;
                }
            } else {
                float r = sel ? 0.55f : 0.35f;
                sp_emit_ring_xz(lfn, luser, hp, r, col, sel ? 2.2f : 1.5f, false);
                float stem[4] = { hp[0], hp[1] + (sel ? 1.4f : 0.9f), hp[2], 1.0f };
                sp_emit_line(lfn, luser, hp, stem, col, sel ? 2.2f : 1.5f, false);
            }
        }
    }

    return changed;
}

/* -------------------------------------------------------------------------- */
/* 6. JSON Persistence (Atomic NSJSONSerialization)                           */
/* -------------------------------------------------------------------------- */

static float sp_json_f(NSDictionary *d, NSString *key, float def) {
    id v = d[key];
    if (![v isKindOfClass:[NSNumber class]]) return def;
    double dv = [(NSNumber *)v doubleValue];
    return isfinite(dv) ? (float)dv : def;
}

static uint32_t sp_json_u32(NSDictionary *d, NSString *key, uint32_t def) {
    id v = d[key];
    if (![v isKindOfClass:[NSNumber class]]) return def;
    long long lv = [(NSNumber *)v longLongValue];
    if (lv < 0) return 0u;
    if (lv > (long long)UINT32_MAX) return UINT32_MAX;
    return (uint32_t)lv;
}

static bool sp_json_bool(NSDictionary *d, NSString *key, bool def) {
    id v = d[key];
    if (![v isKindOfClass:[NSNumber class]]) return def;
    return [(NSNumber *)v boolValue] ? true : false;
}

extern void ed_core_resolve_write_path(const char *rel_or_dev, char *out, size_t cap);
extern void ed_core_resolve_read_path(const char *rel_or_dev, char *out, size_t cap);

bool ed_spline_save_json(const EdSplineTool *tool, const char *path) {
    if (!tool || !path || path[0] == '\0') return false;
    char resolved[1024];
    ed_core_resolve_write_path(path, resolved, sizeof(resolved));
    path = resolved;
    @autoreleasepool {
        NSMutableArray *arr = [NSMutableArray arrayWithCapacity:tool->count];
        for (uint32_t i = 0u; i < tool->count && i < ED_SPLINE_MAX_SPLINES; ++i) {
            const EdSpline *sp = &tool->splines[i];
            NSMutableArray *pts = [NSMutableArray arrayWithCapacity:sp->point_count];
            for (uint32_t j = 0u; j < sp->point_count && j < ED_SPLINE_MAX_POINTS; ++j) {
                float x = isfinite(sp->points[j][0]) ? sp->points[j][0] : 0.0f;
                float y = isfinite(sp->points[j][1]) ? sp->points[j][1] : 0.0f;
                float z = isfinite(sp->points[j][2]) ? sp->points[j][2] : 0.0f;
                [pts addObject:@[ @(x), @(y), @(z) ]];
            }
            const EdSplineScatterCfg *c = &sp->scatter;
            NSDictionary *sc = @{
                @"kind_a":           @(c->kind_a),
                @"kind_b":           @(c->kind_b),
                @"alternate":        @(c->alternate),
                @"spacing_m":        @(sp_clampf(c->spacing_m, ED_SPLINE_SPACING_MIN_M, ED_SPLINE_SPACING_MAX_M)),
                @"lateral_offset":   @(sp_clampf(c->lateral_offset, -25.0f, 25.0f)),
                @"both_sides":       @(c->both_sides),
                @"align_to_tangent": @(c->align_to_tangent),
                @"mirror_yaw":       @(c->mirror_yaw),
                @"yaw_offset_deg":   @(sp_clampf(c->yaw_offset_deg, -180.0f, 180.0f)),
                @"scale_min":        @(sp_clampf(c->scale_min, 0.2f, 4.0f)),
                @"scale_max":        @(sp_clampf(c->scale_max, 0.2f, 4.0f)),
                @"jitter_m":         @(sp_clampf(c->jitter_m, 0.0f, 8.0f)),
                @"y_offset":         @(sp_clampf(c->y_offset, -4.0f, 8.0f)),
                @"ground_snap":      @(c->ground_snap),
                @"include_end":      @(c->include_end),
                @"seed":             @(c->seed),
            };
            NSString *nm = [NSString stringWithUTF8String:sp->name] ?: @"Spline";
            [arr addObject:@{
                @"uid":     @(sp->uid),
                @"name":    nm,
                @"mode":    @((uint32_t)sp->mode),
                @"closed":  @(sp->closed),
                @"visible": @(sp->visible),
                @"points":  pts,
                @"scatter": sc,
            }];
        }

        NSDictionary *root = @{
            @"schema":  @(ED_SPLINE_SCHEMA),
            @"active":  @(tool->active),
            @"splines": arr,
        };
        NSError *err = nil;
        NSJSONWritingOptions opts = NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys;
        NSData *data = [NSJSONSerialization dataWithJSONObject:root options:opts error:&err];
        if (!data || err) return false;

        NSString *nsPath = [NSString stringWithUTF8String:path];
        if (!nsPath) return false;
        NSString *dir = [nsPath stringByDeletingLastPathComponent];
        if (dir.length > 0) {
            [[NSFileManager defaultManager] createDirectoryAtPath:dir
                                      withIntermediateDirectories:YES
                                                       attributes:nil
                                                            error:nil];
        }
        return [data writeToFile:nsPath options:NSDataWritingAtomic error:&err] && (err == nil);
    }
}

bool ed_spline_load_json(EdSplineTool *tool, const char *path) {
    if (!tool || !path || path[0] == '\0') return false;
    char resolved[1024];
    ed_core_resolve_read_path(path, resolved, sizeof(resolved));
    path = resolved;
    @autoreleasepool {
        NSString *nsPath = [NSString stringWithUTF8String:path];
        if (!nsPath) return false;
        NSData *data = [NSData dataWithContentsOfFile:nsPath];
        if (!data) return false;

        NSError *err = nil;
        id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&err];
        if (err || ![obj isKindOfClass:[NSDictionary class]]) return false;
        NSDictionary *root = obj;
        if (sp_json_u32(root, @"schema", 0u) != ED_SPLINE_SCHEMA) return false;
        id sarr = root[@"splines"];
        if (![sarr isKindOfClass:[NSArray class]]) return false;

        uint32_t loaded = 0u;
        uint32_t max_uid = 0u;
        for (id item in (NSArray *)sarr) {
            if (loaded >= ED_SPLINE_MAX_SPLINES) break;
            if (![item isKindOfClass:[NSDictionary class]]) continue;
            NSDictionary *d = item;

            uint32_t uid = sp_json_u32(d, @"uid", loaded + 1u);
            if (uid == 0u) uid = loaded + 1u;
            if (uid > max_uid) max_uid = uid;

            const char *nm = NULL;
            if ([d[@"name"] isKindOfClass:[NSString class]]) {
                nm = [(NSString *)d[@"name"] UTF8String];
            }
            EdSpline *sp = &tool->splines[loaded];
            sp_init_one(sp, uid, nm);

            uint32_t mode = sp_json_u32(d, @"mode", ED_SPLINE_MODE_CENTRIPETAL);
            sp->mode    = mode < ED_SPLINE_MODE_COUNT ? (EdSplineMode)mode : ED_SPLINE_MODE_CENTRIPETAL;
            sp->closed  = sp_json_bool(d, @"closed", false);
            sp->visible = sp_json_bool(d, @"visible", true);

            if ([d[@"points"] isKindOfClass:[NSArray class]]) {
                for (id pitem in (NSArray *)d[@"points"]) {
                    if (sp->point_count >= ED_SPLINE_MAX_POINTS) break;
                    if (![pitem isKindOfClass:[NSArray class]]) continue;
                    NSArray *pa = pitem;
                    if (pa.count < 3u) continue;
                    if (![pa[0] isKindOfClass:[NSNumber class]] ||
                        ![pa[1] isKindOfClass:[NSNumber class]] ||
                        ![pa[2] isKindOfClass:[NSNumber class]]) continue;
                    float x = (float)[(NSNumber *)pa[0] doubleValue];
                    float y = (float)[(NSNumber *)pa[1] doubleValue];
                    float z = (float)[(NSNumber *)pa[2] doubleValue];
                    (void)ed_spline_add_point(sp, x, y, z);
                }
            }

            if ([d[@"scatter"] isKindOfClass:[NSDictionary class]]) {
                NSDictionary *sc = d[@"scatter"];
                EdSplineScatterCfg *c = &sp->scatter;
                c->kind_a           = sp_json_u32(sc, @"kind_a", c->kind_a);
                c->kind_b           = sp_json_u32(sc, @"kind_b", c->kind_b);
                c->alternate        = sp_json_bool(sc, @"alternate", c->alternate);
                c->spacing_m        = sp_json_f(sc, @"spacing_m", c->spacing_m);
                c->lateral_offset   = sp_json_f(sc, @"lateral_offset", c->lateral_offset);
                c->both_sides       = sp_json_bool(sc, @"both_sides", c->both_sides);
                c->align_to_tangent = sp_json_bool(sc, @"align_to_tangent", c->align_to_tangent);
                c->mirror_yaw       = sp_json_bool(sc, @"mirror_yaw", c->mirror_yaw);
                c->yaw_offset_deg   = sp_json_f(sc, @"yaw_offset_deg", c->yaw_offset_deg);
                c->scale_min        = sp_json_f(sc, @"scale_min", c->scale_min);
                c->scale_max        = sp_json_f(sc, @"scale_max", c->scale_max);
                c->jitter_m         = sp_json_f(sc, @"jitter_m", c->jitter_m);
                c->y_offset         = sp_json_f(sc, @"y_offset", c->y_offset);
                c->ground_snap      = sp_json_bool(sc, @"ground_snap", c->ground_snap);
                c->include_end      = sp_json_bool(sc, @"include_end", c->include_end);
                c->seed             = sp_json_u32(sc, @"seed", c->seed);
                sp_sanitize_scatter(c);
            }

            sp->selected_point = sp->point_count > 0u ? 0 : -1;
            ed_spline_rebuild_lut(sp);
            loaded++;
        }

        tool->count    = loaded;
        tool->next_uid = max_uid + 1u;
        int32_t act = -1;
        if ([root[@"active"] isKindOfClass:[NSNumber class]]) {
            act = (int32_t)[(NSNumber *)root[@"active"] intValue];
        }
        if (loaded == 0u) tool->active = -1;
        else if (act < 0 || (uint32_t)act >= loaded) tool->active = 0;
        else tool->active = act;

        snprintf(tool->last_status, sizeof(tool->last_status),
                 "Loaded %u spline(s) from JSON.", loaded);
        return true;
    }
}

/* -------------------------------------------------------------------------- */
/* 7. Immediate-Mode UI Panel (`ed_ui.h`)                                     */
/* -------------------------------------------------------------------------- */

static EdSpline *sp_ensure_active(EdSplineTool *tool) {
    EdSpline *sp = ed_spline_get_active(tool);
    if (sp) return sp;
    int32_t idx = ed_spline_add(tool, NULL);
    return idx >= 0 ? &tool->splines[idx] : NULL;
}

EdSplineAction ed_spline_draw_contents(EdSplineTool *tool,
                                       const EdSplineCallbacks *cbs) {
    if (!tool) return ED_SPLINE_ACT_NONE;
    EdSplineAction act_out = ED_SPLINE_ACT_NONE;

    EdSplineTerrainFn tfn = cbs ? cbs->terrain_fn : NULL;
    void *tuser           = cbs ? cbs->terrain_user : NULL;
    EdSplineBakeFn bfn    = cbs ? cbs->bake_fn : NULL;
    void *buser           = cbs ? cbs->bake_user : NULL;
    float ox = cbs ? cbs->preset_origin[0] : 0.0f;
    float oy = cbs ? cbs->preset_origin[1] : 0.0f;
    float oz = cbs ? cbs->preset_origin[2] : 0.0f;

    ed_ui_push_id_str("ed_spline");

    /* --- Spline List & CRUD --- */
    if (tool->count > 0u) {
        const char *names[ED_SPLINE_MAX_SPLINES];
        for (uint32_t i = 0u; i < tool->count; ++i) names[i] = tool->splines[i].name;
        int sel = tool->active >= 0 ? tool->active : 0;
        if (ed_ui_dropdown("Spline", &sel, names, (int)tool->count)) {
            tool->active = sel;
        }
    } else {
        ed_ui_label("No splines yet (0/8).", ED_FONT_UI_SM, ED_COL_TEXT_MUTED);
    }

    static const float kW3[3] = { 1.0f, 1.0f, 1.0f };
    static const float kW2[2] = { 1.0f, 1.0f };
    ed_ui_row_begin(3, kW3);
    if (ed_ui_button("+ New", ED_BTN_DEFAULT)) {
        if (ed_spline_add(tool, NULL) >= 0) {
            snprintf(tool->last_status, sizeof(tool->last_status),
                     "Created spline (%u/%u).", tool->count, ED_SPLINE_MAX_SPLINES);
            act_out = ED_SPLINE_ACT_CREATED;
        } else {
            ed_ui_toast(ED_TOAST_WARN, "Max %u splines reached.", ED_SPLINE_MAX_SPLINES);
        }
    }
    if (ed_ui_button("Duplicate", ED_BTN_DEFAULT)) {
        if (ed_spline_duplicate(tool, tool->active) >= 0) {
            act_out = ED_SPLINE_ACT_CREATED;
        }
    }
    if (ed_ui_button("Delete", ED_BTN_DANGER)) {
        if (ed_spline_remove(tool, tool->active)) {
            snprintf(tool->last_status, sizeof(tool->last_status), "Deleted spline.");
            act_out = ED_SPLINE_ACT_DELETED;
        }
    }
    ed_ui_row_end();

    /* --- 1-Click Sample Presets --- */
    if (ed_ui_section("Sample Presets", true)) {
        ed_ui_row_begin(2, kW2);
        if (ed_ui_button("Avenue", ED_BTN_DEFAULT)) {
            EdSpline *sp = sp_ensure_active(tool);
            if (sp && ed_spline_apply_preset(sp, ED_SPLINE_PRESET_AVENUE, ox, oy, oz, tfn, tuser)) {
                snprintf(tool->last_status, sizeof(tool->last_status), "Applied Avenue preset.");
                act_out = ED_SPLINE_ACT_PRESET;
            }
        }
        if (ed_ui_button("Circle Ring", ED_BTN_DEFAULT)) {
            EdSpline *sp = sp_ensure_active(tool);
            if (sp && ed_spline_apply_preset(sp, ED_SPLINE_PRESET_CIRCLE_RING, ox, oy, oz, tfn, tuser)) {
                snprintf(tool->last_status, sizeof(tool->last_status), "Applied Circle Ring preset.");
                act_out = ED_SPLINE_ACT_PRESET;
            }
        }
        ed_ui_row_end();

        ed_ui_row_begin(2, kW2);
        if (ed_ui_button("S-Curve Trail", ED_BTN_DEFAULT)) {
            EdSpline *sp = sp_ensure_active(tool);
            if (sp && ed_spline_apply_preset(sp, ED_SPLINE_PRESET_S_CURVE_TRAIL, ox, oy, oz, tfn, tuser)) {
                snprintf(tool->last_status, sizeof(tool->last_status), "Applied S-Curve Trail preset.");
                act_out = ED_SPLINE_ACT_PRESET;
            }
        }
        if (ed_ui_button("Perimeter Arc", ED_BTN_DEFAULT)) {
            EdSpline *sp = sp_ensure_active(tool);
            if (sp && ed_spline_apply_preset(sp, ED_SPLINE_PRESET_PERIMETER_ARC, ox, oy, oz, tfn, tuser)) {
                snprintf(tool->last_status, sizeof(tool->last_status), "Applied Perimeter Arc preset.");
                act_out = ED_SPLINE_ACT_PRESET;
            }
        }
        ed_ui_row_end();
    }

    EdSpline *sp = ed_spline_get_active(tool);
    if (sp) {
        if (sp->lut_dirty) ed_spline_rebuild_lut(sp);
        uint32_t est = ed_spline_estimate_count(sp, ED_SPLINE_MAX_PREVIEW);

        /* --- Curve & Control Points --- */
        if (ed_ui_section("Curve & Points", true)) {
            if (ed_ui_input_text("sp_name", sp->name, sizeof(sp->name), "Spline name")) {
                act_out = ED_SPLINE_ACT_EDITED;
            }
            int mode_i = (int)sp->mode;
            if (ed_ui_dropdown("Param", &mode_i, kModeNames, (int)ED_SPLINE_MODE_COUNT)) {
                sp->mode = (EdSplineMode)mode_i;
                sp->lut_dirty = true;
                act_out = ED_SPLINE_ACT_EDITED;
            }
            ed_ui_row_begin(2, kW2);
            if (ed_ui_checkbox("Closed Loop", &sp->closed)) {
                sp->lut_dirty = true;
                act_out = ED_SPLINE_ACT_EDITED;
            }
            (void)ed_ui_checkbox("Visible", &sp->visible);
            ed_ui_row_end();

            ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_SECONDARY,
                            "Pts: %u/%u  Len: %.1f m  Inst: %u",
                            sp->point_count, ED_SPLINE_MAX_POINTS,
                            sp->total_length_m, est);

            ed_ui_row_begin(3, kW3);
            if (ed_ui_button("+ Point", ED_BTN_DEFAULT)) {
                float nx = ox, ny = oy, nz = oz;
                if (sp->point_count >= 2u) {
                    uint32_t a = sp->point_count - 2u;
                    uint32_t b = sp->point_count - 1u;
                    float dx = sp->points[b][0] - sp->points[a][0];
                    float dz = sp->points[b][2] - sp->points[a][2];
                    float dl = sqrtf(dx * dx + dz * dz);
                    if (dl > 1e-4f) { dx = dx / dl * 8.0f; dz = dz / dl * 8.0f; }
                    else { dx = 0.0f; dz = -8.0f; }
                    nx = sp->points[b][0] + dx;
                    nz = sp->points[b][2] + dz;
                    ny = sp->points[b][1];
                } else if (sp->point_count == 1u) {
                    nx = sp->points[0][0];
                    ny = sp->points[0][1];
                    nz = sp->points[0][2] - 8.0f;
                }
                if (sp->scatter.ground_snap) ny = sp_sample_y(tfn, tuser, nx, nz, ny);
                if (ed_spline_add_point(sp, nx, ny, nz) >= 0) act_out = ED_SPLINE_ACT_EDITED;
            }
            if (ed_ui_button("Insert", ED_BTN_DEFAULT) && sp->point_count >= 2u) {
                uint32_t i0 = (sp->selected_point >= 0 && (uint32_t)sp->selected_point < sp->point_count)
                    ? (uint32_t)sp->selected_point : (sp->point_count - 2u);
                uint32_t i1 = (i0 + 1u < sp->point_count) ? (i0 + 1u) : 0u;
                float mx = 0.5f * (sp->points[i0][0] + sp->points[i1][0]);
                float my = 0.5f * (sp->points[i0][1] + sp->points[i1][1]);
                float mz = 0.5f * (sp->points[i0][2] + sp->points[i1][2]);
                if (sp->scatter.ground_snap) my = sp_sample_y(tfn, tuser, mx, mz, my);
                if (ed_spline_insert_point(sp, i0 + 1u, mx, my, mz) >= 0) act_out = ED_SPLINE_ACT_EDITED;
            }
            if (ed_ui_button("- Point", ED_BTN_DEFAULT) && sp->selected_point >= 0) {
                if (ed_spline_remove_point(sp, (uint32_t)sp->selected_point)) {
                    act_out = ED_SPLINE_ACT_EDITED;
                }
            }
            ed_ui_row_end();

            ed_ui_row_begin(2, kW2);
            if (ed_ui_button("Snap All Y", ED_BTN_GHOST) && tfn) {
                ed_spline_snap_points_to_ground(sp, tfn, tuser);
                act_out = ED_SPLINE_ACT_EDITED;
            }
            if (ed_ui_button("Reverse", ED_BTN_GHOST)) {
                ed_spline_reverse(sp);
                act_out = ED_SPLINE_ACT_EDITED;
            }
            ed_ui_row_end();

            if (sp->point_count > 0u) {
                int32_t pi = sp->selected_point >= 0 ? sp->selected_point : 0;
                if (ed_ui_drag_i32("Point #", &pi, 0.15f, 0, (int32_t)sp->point_count - 1, 0) & ED_EDIT_CHANGED) {
                    sp->selected_point = pi;
                }
                if (sp->selected_point >= 0 && (uint32_t)sp->selected_point < sp->point_count) {
                    float *pt = sp->points[sp->selected_point];
                    if (ed_ui_drag_xyz("Pos", &pt[0], &pt[1], &pt[2], 0.25f, -200.0f, 200.0f) & ED_EDIT_CHANGED) {
                        sp->lut_dirty = true;
                        act_out = ED_SPLINE_ACT_EDITED;
                    }
                }
            }
        }

        /* --- Scatter / Stamp --- */
        if (ed_ui_section("Scatter / Stamp", true)) {
            EdSplineScatterCfg *c = &sp->scatter;
            int ka = (int)c->kind_a;
            int kb = (int)c->kind_b;
            if (ed_ui_dropdown("Prop A", &ka, kPropKindNames, (int)PROP_KIND_COUNT)) {
                c->kind_a = (uint32_t)ka;
                act_out = ED_SPLINE_ACT_EDITED;
            }
            if (ed_ui_checkbox("Alternate Pair", &c->alternate)) {
                act_out = ED_SPLINE_ACT_EDITED;
            }
            if (c->alternate) {
                if (ed_ui_dropdown("Prop B", &kb, kPropKindNames, (int)PROP_KIND_COUNT)) {
                    c->kind_b = (uint32_t)kb;
                    act_out = ED_SPLINE_ACT_EDITED;
                }
                ed_ui_row_begin(3, kW3);
                if (ed_ui_button("Pine+Birch", ED_BTN_GHOST)) {
                    c->kind_a = PROP_PINE; c->kind_b = PROP_AUTUMN; act_out = ED_SPLINE_ACT_EDITED;
                }
                if (ed_ui_button("Stone+Tgt", ED_BTN_GHOST)) {
                    c->kind_a = PROP_STONE; c->kind_b = PROP_TARGET; act_out = ED_SPLINE_ACT_EDITED;
                }
                if (ed_ui_button("Arch+Stone", ED_BTN_GHOST)) {
                    c->kind_a = PROP_ARCH; c->kind_b = PROP_STONE; act_out = ED_SPLINE_ACT_EDITED;
                }
                ed_ui_row_end();
            }

            if (ed_ui_slider_f32("Spacing (m)", &c->spacing_m,
                                 ED_SPLINE_SPACING_MIN_M, ED_SPLINE_SPACING_MAX_M,
                                 "%.1f m", 6.0f) & ED_EDIT_CHANGED) {
                act_out = ED_SPLINE_ACT_EDITED;
            }
            if (ed_ui_slider_f32("Lateral (m)", &c->lateral_offset,
                                 -25.0f, 25.0f, "%.1f m", 0.0f) & ED_EDIT_CHANGED) {
                act_out = ED_SPLINE_ACT_EDITED;
            }
            ed_ui_row_begin(2, kW2);
            if (ed_ui_checkbox("Both Sides", &c->both_sides)) act_out = ED_SPLINE_ACT_EDITED;
            if (ed_ui_checkbox("Mirror Yaw", &c->mirror_yaw)) act_out = ED_SPLINE_ACT_EDITED;
            ed_ui_row_end();

            ed_ui_row_begin(2, kW2);
            if (ed_ui_checkbox("Align Tangent", &c->align_to_tangent)) act_out = ED_SPLINE_ACT_EDITED;
            if (ed_ui_checkbox("Ground Snap", &c->ground_snap)) act_out = ED_SPLINE_ACT_EDITED;
            ed_ui_row_end();

            if (ed_ui_slider_f32("Yaw Offset", &c->yaw_offset_deg,
                                 -180.0f, 180.0f, "%.0f deg", 0.0f) & ED_EDIT_CHANGED) {
                act_out = ED_SPLINE_ACT_EDITED;
            }
            if (ed_ui_slider_f32("Scale Min", &c->scale_min,
                                 0.2f, 4.0f, "%.2f", 0.90f) & ED_EDIT_CHANGED) {
                if (c->scale_max < c->scale_min) c->scale_max = c->scale_min;
                act_out = ED_SPLINE_ACT_EDITED;
            }
            if (ed_ui_slider_f32("Scale Max", &c->scale_max,
                                 0.2f, 4.0f, "%.2f", 1.15f) & ED_EDIT_CHANGED) {
                if (c->scale_min > c->scale_max) c->scale_min = c->scale_max;
                act_out = ED_SPLINE_ACT_EDITED;
            }
            if (ed_ui_slider_f32("Jitter (m)", &c->jitter_m,
                                 0.0f, 8.0f, "%.2f m", 0.0f) & ED_EDIT_CHANGED) {
                act_out = ED_SPLINE_ACT_EDITED;
            }
            if (ed_ui_drag_f32("Y Offset", &c->y_offset, 0.02f,
                               -4.0f, 8.0f, "%.2f m", -0.15f) & ED_EDIT_CHANGED) {
                act_out = ED_SPLINE_ACT_EDITED;
            }

            static const float kSeedW[2] = { 2.2f, 1.0f };
            ed_ui_row_begin(2, kSeedW);
            int32_t seed_i = (int32_t)(c->seed & 0x7FFFFFFFu);
            if (ed_ui_drag_i32("Seed", &seed_i, 1.0f, 0, 9999999,
                               (int32_t)ED_SPLINE_DEFAULT_SEED) & ED_EDIT_CHANGED) {
                c->seed = (uint32_t)seed_i;
                act_out = ED_SPLINE_ACT_EDITED;
            }
            if (ed_ui_button("Roll", ED_BTN_DEFAULT)) {
                uint32_t st = c->seed ^ 0x9E3779B9u;
                c->seed = sp_pcg_next(&st) % 1000000u;
                act_out = ED_SPLINE_ACT_EDITED;
            }
            ed_ui_row_end();

            ed_ui_spacing(4.0f);
            char bake_lbl[48];
            snprintf(bake_lbl, sizeof(bake_lbl), "Bake to Props (%u)",
                     ed_spline_estimate_count(sp, ED_SPLINE_MAX_PREVIEW));
            if (ed_ui_button(bake_lbl, ED_BTN_PRIMARY)) {
                uint32_t baked = ed_spline_bake(tool, tool->active, tfn, tuser, bfn, buser);
                if (baked > 0u) {
                    ed_ui_toast(ED_TOAST_OK, "Baked %u props from %s", baked, sp->name);
                    act_out = ED_SPLINE_ACT_BAKED;
                } else {
                    ed_ui_toast(ED_TOAST_WARN, "%s", tool->last_status);
                }
            }
        }
    }

    /* --- 3D Preview & JSON --- */
    if (ed_ui_section("Preview & JSON", false)) {
        ed_ui_row_begin(2, kW2);
        (void)ed_ui_checkbox("3D Preview", &tool->show_preview);
        (void)ed_ui_checkbox("Ghost Ticks", &tool->show_ghost_ticks);
        ed_ui_row_end();
        ed_ui_row_begin(2, kW2);
        (void)ed_ui_checkbox("Handles", &tool->show_handles);
        (void)ed_ui_checkbox("Ctrl Hull", &tool->show_hull);
        ed_ui_row_end();
        ed_ui_row_begin(2, kW2);
        (void)ed_ui_checkbox("Inactive", &tool->show_inactive);
        (void)ed_ui_checkbox("Drape Curve", &tool->snap_curve_vis);
        ed_ui_row_end();

        ed_ui_separator();
        (void)ed_ui_input_text("sp_json_path", tool->json_path,
                               sizeof(tool->json_path), "splines.json");
        ed_ui_row_begin(2, kW2);
        if (ed_ui_button("Save JSON", ED_BTN_DEFAULT)) {
            if (ed_spline_save_json(tool, tool->json_path)) {
                snprintf(tool->last_status, sizeof(tool->last_status), "Saved %s", tool->json_path);
                ed_ui_toast(ED_TOAST_OK, "Saved splines JSON.");
                act_out = ED_SPLINE_ACT_SAVED;
            } else {
                snprintf(tool->last_status, sizeof(tool->last_status), "Save failed.");
                ed_ui_toast(ED_TOAST_ERR, "Failed to save splines JSON.");
            }
        }
        if (ed_ui_button("Load JSON", ED_BTN_DEFAULT)) {
            if (ed_spline_load_json(tool, tool->json_path)) {
                ed_ui_toast(ED_TOAST_OK, "Loaded %u spline(s).", tool->count);
                act_out = ED_SPLINE_ACT_LOADED;
            } else {
                snprintf(tool->last_status, sizeof(tool->last_status), "Load failed.");
                ed_ui_toast(ED_TOAST_ERR, "Failed to load splines JSON.");
            }
        }
        ed_ui_row_end();
    }

    if (tool->last_status[0] != '\0') {
        ed_ui_spacing(2.0f);
        ed_ui_label(tool->last_status, ED_FONT_UI_SM, ED_COL_TEXT_MUTED);
    }

    ed_ui_pop_id();
    return act_out;
}

EdSplineAction ed_spline_draw_panel(EdSplineTool *tool,
                                    const EdSplineCallbacks *cbs,
                                    EdRect rect) {
    EdSplineAction act = ED_SPLINE_ACT_NONE;
    if (ed_ui_panel_begin("Spline Scatter", rect, true)) {
        act = ed_spline_draw_contents(tool, cbs);
        ed_ui_panel_end();
    }
    return act;
}