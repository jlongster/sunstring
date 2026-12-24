/*
 * bow — Unreal-Style 1-Click Level Doctor / Map Check (`ed_level_doctor.m`)
 */

#include "ed_level_doctor.h"

#include <float.h>
#include <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>

/* -------------------------------------------------------------------------- */
/* 1. Small Math & Domain Helpers                                             */
/* -------------------------------------------------------------------------- */

static inline float doc_clampf(float v, float lo, float hi) {
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

static inline float doc_maxf(float a, float b) { return a > b ? a : b; }
static inline float doc_minf(float a, float b) { return a < b ? a : b; }

static inline float doc_terrain_h(const EdLevelDoctorScene *sc, float x, float z) {
    if (!sc || !sc->terrain_height || !isfinite(x) || !isfinite(z)) return 0.0f;
    float h = sc->terrain_height(x, z, sc->terrain_user);
    return isfinite(h) ? h : 0.0f;
}

static const char *doc_prop_kind_name(uint32_t kind) {
    switch (kind) {
        case PROP_PINE:    return "Pine";
        case PROP_AUTUMN:  return "Autumn";
        case PROP_BOULDER: return "Boulder";
        case PROP_ARCH:    return "Arch";
        case PROP_STONE:   return "Stone";
        case PROP_TARGET:  return "Target";
        default:           return "Prop?";
    }
}

static float doc_prop_est_height(uint32_t kind, float scale) {
    float s = (isfinite(scale) && scale > 0.0f) ? scale : 1.0f;
    switch (kind) {
        case PROP_PINE:    return 7.5f * s;
        case PROP_AUTUMN:  return 6.5f * s;
        case PROP_BOULDER: return 1.8f * s;
        case PROP_ARCH:    return 8.0f * s;
        case PROP_STONE:   return 2.2f * s;
        case PROP_TARGET:  return 1.8f * s;
        default:           return 2.0f * s;
    }
}

static float doc_prop_eff_radius(const BowProp *p) {
    if (isfinite(p->radius) && p->radius > 0.05f) {
        return doc_minf(p->radius, 12.0f);
    }
    float s = (isfinite(p->scale) && p->scale > 0.0f) ? doc_minf(p->scale, 8.0f) : 1.0f;
    switch (p->kind) {
        case PROP_PINE:    return 0.65f * s;
        case PROP_AUTUMN:  return 0.70f * s;
        case PROP_BOULDER: return 0.78f * s;
        case PROP_ARCH:    return 3.50f * s;
        case PROP_STONE:   return 0.55f * s;
        case PROP_TARGET:  return 0.45f * s;
        default:           return 0.50f * s;
    }
}

static bool doc_platform_finite(const BowPlatform *pl) {
    return isfinite(pl->cx) && isfinite(pl->cz) &&
           isfinite(pl->top_y) && isfinite(pl->base_y) &&
           isfinite(pl->hx) && isfinite(pl->hz) &&
           pl->hx > 0.0f && pl->hz > 0.0f;
}

/* Finds the highest non-jumppad platform deck directly under (x, z) and at or
 * slightly above `y` (within `above_tol`). Returns true if found. */
static bool doc_find_deck_below(const EdLevelDoctorScene *sc,
                                float x, float z, float y,
                                float pad_xz, float above_tol,
                                float *out_top_y) {
    if (!sc || !sc->platforms || sc->platform_count == 0u) return false;
    bool found = false;
    float best_y = -FLT_MAX;
    for (uint32_t i = 0u; i < sc->platform_count; ++i) {
        const BowPlatform *pl = &sc->platforms[i];
        if (pl->kind == PLAT_JUMPPAD || !doc_platform_finite(pl)) continue;
        if (fabsf(x - pl->cx) <= pl->hx + pad_xz &&
            fabsf(z - pl->cz) <= pl->hz + pad_xz &&
            pl->top_y <= y + above_tol) {
            if (!found || pl->top_y > best_y) {
                best_y = pl->top_y;
                found = true;
            }
        }
    }
    if (found && out_top_y) *out_top_y = best_y;
    return found;
}

/* Horizontal distance from point (x, z) to an axis-aligned box [cx-hx, cx+hx] x [cz-hz, cz+hz]. */
static float doc_dist_to_aabb_xz(float x, float z,
                                 float cx, float cz, float hx, float hz) {
    float dx = doc_maxf(0.0f, fabsf(x - cx) - hx);
    float dz = doc_maxf(0.0f, fabsf(z - cz) - hz);
    return sqrtf(dx * dx + dz * dz);
}

/* Computes the closest point strictly outside an AABB (with extra clearance). */
static void doc_nudge_outside_aabb(float x, float z,
                                   float cx, float cz, float hx, float hz,
                                   float clear, float bound,
                                   float *out_x, float *out_z) {
    float ex = hx + clear;
    float ez = hz + clear;
    float dx = x - cx;
    float dz = z - cz;
    float pen_x = ex - fabsf(dx);
    float pen_z = ez - fabsf(dz);
    float nx = x;
    float nz = z;
    if (pen_x <= pen_z) {
        nx = cx + (dx >= 0.0f ? ex : -ex);
    } else {
        nz = cz + (dz >= 0.0f ? ez : -ez);
    }
    float lim = doc_maxf(1.0f, bound - 1.0f);
    *out_x = doc_clampf(nx, -lim, lim);
    *out_z = doc_clampf(nz, -lim, lim);
}

/* Computes a point radially outside a circle (cx, cz, min_r). */
static void doc_nudge_outside_circle(float x, float z,
                                     float cx, float cz, float min_r,
                                     float bound, float *out_x, float *out_z) {
    float dx = x - cx;
    float dz = z - cz;
    float d = sqrtf(dx * dx + dz * dz);
    float ux = 1.0f, uz = 0.0f;
    if (d > 1e-4f) {
        ux = dx / d;
        uz = dz / d;
    }
    float lim = doc_maxf(1.0f, bound - 1.0f);
    *out_x = doc_clampf(cx + ux * min_r, -lim, lim);
    *out_z = doc_clampf(cz + uz * min_r, -lim, lim);
}

static void doc_push(EdLevelDoctor *doc,
                     EdDocSeverity sev, EdDocCategory cat,
                     EdDocTargetKind tkind, uint32_t tidx, uint32_t oidx,
                     EdDocFixKind fix, bool safe_fix,
                     float x, float y, float z,
                     float fx, float fy, float fz,
                     const char *fmt, ...)
    __attribute__((format(printf, 15, 16)));

static void doc_push(EdLevelDoctor *doc,
                     EdDocSeverity sev, EdDocCategory cat,
                     EdDocTargetKind tkind, uint32_t tidx, uint32_t oidx,
                     EdDocFixKind fix, bool safe_fix,
                     float x, float y, float z,
                     float fx, float fy, float fz,
                     const char *fmt, ...) {
    doc->total_found++;
    if (sev == ED_DOC_SEV_ERROR) doc->err_count++;
    else if (sev == ED_DOC_SEV_WARN) doc->warn_count++;
    else doc->info_count++;

    if (doc->count >= ED_DOC_MAX_FINDINGS) {
        /* Keep higher-severity findings by evicting the last lower-severity slot. */
        int32_t evict = -1;
        for (int32_t i = (int32_t)doc->count - 1; i >= 0; --i) {
            if ((uint8_t)doc->findings[i].severity > (uint8_t)sev) {
                evict = i;
                break;
            }
        }
        doc->truncated = true;
        if (evict < 0) return;
        if (doc->findings[evict].safe_fix && doc->findings[evict].fix != ED_DOC_FIX_NONE) {
            if (doc->safe_fix_count > 0u) doc->safe_fix_count--;
        }
        EdDocFinding *f = &doc->findings[evict];
        memset(f, 0, sizeof(*f));
        f->severity    = sev;
        f->category    = cat;
        f->target_kind = tkind;
        f->fix         = fix;
        f->safe_fix    = (fix != ED_DOC_FIX_NONE) && safe_fix;
        f->target_idx  = tidx;
        f->other_idx   = oidx;
        f->x = isfinite(x) ? x : 0.0f;
        f->y = isfinite(y) ? y : 0.0f;
        f->z = isfinite(z) ? z : 0.0f;
        f->fix_x = fx;
        f->fix_y = fy;
        f->fix_z = fz;
        va_list ap;
        va_start(ap, fmt);
        vsnprintf(f->msg, sizeof(f->msg), fmt, ap);
        va_end(ap);
        if (f->safe_fix) doc->safe_fix_count++;
        return;
    }

    EdDocFinding *f = &doc->findings[doc->count++];
    memset(f, 0, sizeof(*f));
    f->severity    = sev;
    f->category    = cat;
    f->target_kind = tkind;
    f->fix         = fix;
    f->safe_fix    = (fix != ED_DOC_FIX_NONE) && safe_fix;
    f->target_idx  = tidx;
    f->other_idx   = oidx;
    f->x = isfinite(x) ? x : 0.0f;
    f->y = isfinite(y) ? y : 0.0f;
    f->z = isfinite(z) ? z : 0.0f;
    f->fix_x = fx;
    f->fix_y = fy;
    f->fix_z = fz;
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(f->msg, sizeof(f->msg), fmt, ap);
    va_end(ap);
    if (f->safe_fix) doc->safe_fix_count++;
}

/* Stable insertion sort by severity (Error < Warn < Info) so worst issues sit on top. */
static void doc_sort_findings(EdLevelDoctor *doc) {
    for (uint32_t i = 1u; i < doc->count; ++i) {
        EdDocFinding key = doc->findings[i];
        uint32_t j = i;
        while (j > 0u && (uint8_t)doc->findings[j - 1u].severity > (uint8_t)key.severity) {
            doc->findings[j] = doc->findings[j - 1u];
            --j;
        }
        doc->findings[j] = key;
    }
}

/* -------------------------------------------------------------------------- */
/* 2. Init / Config / Helpers                                                 */
/* -------------------------------------------------------------------------- */

void ed_level_doctor_default_config(EdLevelDoctorConfig *cfg) {
    if (!cfg) return;
    memset(cfg, 0, sizeof(*cfg));
    cfg->spawn_x          = ED_DOC_DEFAULT_SPAWN_X;
    cfg->spawn_z          = ED_DOC_DEFAULT_SPAWN_Z;
    cfg->arch_x           = ED_DOC_DEFAULT_ARCH_X;
    cfg->arch_z           = ED_DOC_DEFAULT_ARCH_Z;
    cfg->world_bound_m    = ED_DOC_DEFAULT_WORLD_BOUND;
    cfg->float_thresh_m   = ED_DOC_DEFAULT_FLOAT_M;
    cfg->bury_thresh_m    = ED_DOC_DEFAULT_BURY_M;
    cfg->dup_dist_m       = ED_DOC_DEFAULT_DUP_DIST_M;
    cfg->gravity          = ED_DOC_DEFAULT_GRAVITY;
    cfg->air_speed        = ED_DOC_DEFAULT_AIR_SPEED;
    cfg->pad_margin_m     = ED_DOC_DEFAULT_PAD_MARGIN_M;
    cfg->sight_half_w_m   = ED_DOC_DEFAULT_SIGHT_HALF_W;
    cfg->eye_height_m     = ED_DOC_DEFAULT_EYE_HEIGHT_M;
    cfg->relic_hover_m    = ED_DOC_DEFAULT_RELIC_HOVER_M;
    cfg->expected_shrines = BOW_MAX_SHRINES;
    cfg->expected_relics  = BOW_MAX_RELICS;
    cfg->check_counts     = true;
    cfg->emit_pass_info   = true;
}

void ed_level_doctor_init(EdLevelDoctor *doc) {
    if (!doc) return;
    memset(doc, 0, sizeof(*doc));
    ed_level_doctor_default_config(&doc->cfg);
    doc->selected_idx = -1;
    doc->filter = ED_DOC_FILTER_ALL;
    snprintf(doc->status, sizeof(doc->status), "Ready — click Run Check");
}

void ed_level_doctor_clear(EdLevelDoctor *doc) {
    if (!doc) return;
    doc->count             = 0u;
    doc->total_found       = 0u;
    doc->err_count         = 0u;
    doc->warn_count        = 0u;
    doc->info_count        = 0u;
    doc->safe_fix_count    = 0u;
    doc->scanned_props     = 0u;
    doc->scanned_platforms = 0u;
    doc->scanned_shrines   = 0u;
    doc->scanned_relics    = 0u;
    doc->selected_idx      = -1;
    doc->has_run           = false;
    doc->truncated         = false;
    doc->status[0]         = '\0';
}

bool ed_level_doctor_is_pass(const EdLevelDoctor *doc) {
    return doc && doc->has_run && doc->err_count == 0u && doc->warn_count == 0u;
}

const char *ed_level_doctor_severity_name(EdDocSeverity sev) {
    switch (sev) {
        case ED_DOC_SEV_ERROR: return "Error";
        case ED_DOC_SEV_WARN:  return "Warning";
        case ED_DOC_SEV_INFO:  return "Info";
        default:               return "Info";
    }
}

const char *ed_level_doctor_fix_label(EdDocFixKind fix) {
    switch (fix) {
        case ED_DOC_FIX_GROUND:    return "Ground";
        case ED_DOC_FIX_CLAMP:     return "Clamp";
        case ED_DOC_FIX_REMOVE:    return "Remove";
        case ED_DOC_FIX_NUDGE:     return "Nudge";
        case ED_DOC_FIX_BOOST_PAD: return "Boost";
        default:                   return "";
    }
}

/* -------------------------------------------------------------------------- */
/* 3. Jump-Pad Ballistic Reachability                                         */
/* -------------------------------------------------------------------------- */

bool ed_level_doctor_check_jumppad(const BowPlatform *pad, const BowPlatform *target,
                                   float gravity, float air_speed, float margin_m,
                                   float *out_apex_y, float *out_req_y,
                                   float *out_horiz_shortfall_m) {
    if (!pad || !target) return false;
    float g = (isfinite(gravity) && gravity > 0.1f) ? gravity : ED_DOC_DEFAULT_GRAVITY;
    float spd = (isfinite(air_speed) && air_speed >= 0.0f) ? air_speed : ED_DOC_DEFAULT_AIR_SPEED;
    float margin = isfinite(margin_m) ? margin_m : ED_DOC_DEFAULT_PAD_MARGIN_M;
    float vy0 = (isfinite(pad->launch_vy) && pad->launch_vy > 0.0f) ? pad->launch_vy : 0.0f;

    /* Analytical apex: y0 + v0_y^2 / (2g) */
    float apex_y = pad->top_y + (vy0 * vy0) / (2.0f * g);
    float req_y  = target->top_y + margin;

    if (out_apex_y) *out_apex_y = apex_y;
    if (out_req_y)  *out_req_y  = req_y;

    if (apex_y < req_y) {
        float d0 = doc_dist_to_aabb_xz(pad->cx, pad->cz,
                                       target->cx, target->cz, target->hx, target->hz);
        if (out_horiz_shortfall_m) *out_horiz_shortfall_m = d0;
        return false;
    }

    /* 120 Hz stepped ballistic arc (matches sim.blood FIXED_DT) tracking the
     * minimum horizontal shortfall to the target AABB while y >= target->top_y
     * (after reaching or passing apex, or while above deck). */
    const float dt = 1.0f / 120.0f;
    float nx = isfinite(pad->nudge_x) ? pad->nudge_x : 0.0f;
    float nz = isfinite(pad->nudge_z) ? pad->nudge_z : 0.0f;
    float x = pad->cx, y = pad->top_y, z = pad->cz;
    float vy = vy0;
    float t = 0.0f;
    float best_shortfall = FLT_MAX;
    bool cleared_stepped = false;

    for (int step = 0; step < 600; ++step) { /* up to 5.0 s flight */
        vy -= g * dt;
        x  += nx * dt;
        z  += nz * dt;
        y  += vy * dt;
        t  += dt;

        if (y >= req_y) cleared_stepped = true;
        if (y >= target->top_y && (vy <= 0.0f || cleared_stepped)) {
            float d = doc_dist_to_aabb_xz(x, z,
                                          target->cx, target->cz, target->hx, target->hz);
            float reach = spd * t + 0.45f; /* include player radius */
            float sf = doc_maxf(0.0f, d - reach);
            if (sf < best_shortfall) best_shortfall = sf;
            if (best_shortfall <= 0.0f && cleared_stepped) break;
        }
        if (vy < 0.0f && y < target->top_y - 0.5f && y < pad->top_y - 1.0f) {
            break;
        }
    }

    if (best_shortfall == FLT_MAX) {
        best_shortfall = doc_dist_to_aabb_xz(pad->cx, pad->cz,
                                             target->cx, target->cz, target->hx, target->hz);
    }
    if (out_horiz_shortfall_m) *out_horiz_shortfall_m = best_shortfall;
    return best_shortfall <= 0.0f;
}

/* -------------------------------------------------------------------------- */
/* 4. Full Level Scan                                                         */
/* -------------------------------------------------------------------------- */

static uint32_t doc_scan_internal(EdLevelDoctor *doc, const EdLevelDoctorScene *sc) {
    const EdLevelDoctorConfig *cfg = &doc->cfg;
    const float bound = (isfinite(cfg->world_bound_m) && cfg->world_bound_m > 1.0f)
                            ? cfg->world_bound_m : ED_DOC_DEFAULT_WORLD_BOUND;
    const float clamp_lim = doc_maxf(1.0f, bound - 1.0f);
    const float float_th = doc_maxf(0.05f, cfg->float_thresh_m);
    const float bury_th  = doc_maxf(0.10f, cfg->bury_thresh_m);
    const float dup_d    = doc_maxf(0.01f, cfg->dup_dist_m);
    const float dup_d2   = dup_d * dup_d;
    const float g        = (isfinite(cfg->gravity) && cfg->gravity > 0.1f)
                               ? cfg->gravity : ED_DOC_DEFAULT_GRAVITY;

    uint32_t prev_fixed = doc->last_fixed_count;
    ed_level_doctor_clear(doc);
    doc->last_fixed_count = prev_fixed;
    doc->has_run = true;

    if (!sc) {
        snprintf(doc->status, sizeof(doc->status), "No active scene");
        return 0u;
    }

    const uint32_t n_props = (sc->props && sc->prop_count) ? *sc->prop_count : 0u;
    const uint32_t n_plats = sc->platforms ? sc->platform_count : 0u;
    const uint32_t n_shr   = sc->shrines   ? sc->shrine_count   : 0u;
    const uint32_t n_rel   = sc->relics    ? sc->relic_count    : 0u;

    doc->scanned_props     = n_props;
    doc->scanned_platforms = n_plats;
    doc->scanned_shrines   = n_shr;
    doc->scanned_relics    = n_rel;

    /* Sightline segment: spawn -> arch */
    const float sx = cfg->spawn_x, sz = cfg->spawn_z;
    const float ax = cfg->arch_x,  az = cfg->arch_z;
    const float seg_dx = ax - sx, seg_dz = az - sz;
    const float seg_len2 = seg_dx * seg_dx + seg_dz * seg_dz;
    const float seg_len  = seg_len2 > 1e-4f ? sqrtf(seg_len2) : 1.0f;
    const float sy_eye = doc_terrain_h(sc, sx, sz) + cfg->eye_height_m;
    const float ay_eye = doc_terrain_h(sc, ax, az) + cfg->eye_height_m + 1.5f;
    bool has_landmark_arch = false;

    /* ---- 4a. Props ---- */
    if (n_props > BOW_MAX_PROPS) {
        const BowProp *p_cap = &sc->props[BOW_MAX_PROPS];
        float px = isfinite(p_cap->x) ? p_cap->x : 0.0f;
        float py = isfinite(p_cap->y) ? p_cap->y : 0.0f;
        float pz = isfinite(p_cap->z) ? p_cap->z : 0.0f;
        doc_push(doc, ED_DOC_SEV_WARN, ED_DOC_CAT_PROP_OOB,
                 ED_DOC_TARGET_PROP, BOW_MAX_PROPS, n_props,
                 ED_DOC_FIX_NONE, false,
                 px, py, pz, px, py, pz,
                 "Prop count %u > %u: props %u+ render on GPU without CPU arrow collision",
                 n_props, (unsigned)BOW_MAX_PROPS, (unsigned)BOW_MAX_PROPS);
    }
    for (uint32_t i = 0u; i < n_props; ++i) {
        const BowProp *p = &sc->props[i];
        const char *kn = doc_prop_kind_name(p->kind);

        /* NaN / Inf check */
        bool pos_ok = isfinite(p->x) && isfinite(p->y) && isfinite(p->z);
        bool scl_ok = isfinite(p->scale);
        bool aux_ok = isfinite(p->yaw) && isfinite(p->tint) && isfinite(p->radius);
        if (!pos_ok || !scl_ok) {
            doc_push(doc, ED_DOC_SEV_ERROR, ED_DOC_CAT_PROP_NAN,
                     ED_DOC_TARGET_PROP, i, 0u,
                     ED_DOC_FIX_REMOVE, true,
                     0.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f,
                     "Prop #%u (%s) has NaN/Inf transform", i, kn);
            continue;
        }
        if (!aux_ok || p->kind >= PROP_KIND_COUNT || p->radius < 0.0f) {
            doc_push(doc, ED_DOC_SEV_ERROR, ED_DOC_CAT_PROP_NAN,
                     ED_DOC_TARGET_PROP, i, 0u,
                     ED_DOC_FIX_CLAMP, true,
                     p->x, p->y, p->z, p->x, p->y, p->z,
                     "Prop #%u (%s) has invalid kind/yaw/tint/radius", i, kn);
        }

        /* Degenerate / zero scale */
        if (p->scale <= 0.001f) {
            doc_push(doc, ED_DOC_SEV_ERROR, ED_DOC_CAT_PROP_SCALE,
                     ED_DOC_TARGET_PROP, i, 0u,
                     ED_DOC_FIX_REMOVE, false,
                     p->x, p->y, p->z, 0.0f, 0.0f, 0.0f,
                     "Prop #%u (%s) zero/neg scale (%.3f)", i, kn, p->scale);
        } else if (p->scale < 0.08f || p->scale > 12.0f) {
            doc_push(doc, ED_DOC_SEV_WARN, ED_DOC_CAT_PROP_SCALE,
                     ED_DOC_TARGET_PROP, i, 0u,
                     ED_DOC_FIX_CLAMP, true,
                     p->x, p->y, p->z, p->x, p->y, p->z,
                     "Prop #%u (%s) extreme scale (%.2f)", i, kn, p->scale);
        }

        /* Out-of-bounds */
        bool oob = (fabsf(p->x) > bound || fabsf(p->z) > bound);
        if (oob) {
            float cx = doc_clampf(p->x, -clamp_lim, clamp_lim);
            float cz = doc_clampf(p->z, -clamp_lim, clamp_lim);
            float cy = doc_terrain_h(sc, cx, cz);
            doc_push(doc, ED_DOC_SEV_ERROR, ED_DOC_CAT_PROP_OOB,
                     ED_DOC_TARGET_PROP, i, 0u,
                     ED_DOC_FIX_CLAMP, true,
                     p->x, p->y, p->z, cx, cy, cz,
                     "Prop #%u (%s) OOB (%.0f, %.0f) > %.0fm",
                     i, kn, p->x, p->z, bound);
            continue;
        }

        /* Landmark arch detection */
        float da_x = p->x - ax, da_z = p->z - az;
        bool is_landmark_arch = (p->kind == PROP_ARCH && (da_x * da_x + da_z * da_z) <= 100.0f);
        if (is_landmark_arch) has_landmark_arch = true;

        /* Grounding: floating / deeply buried */
        float th = doc_terrain_h(sc, p->x, p->z);
        float deck_y = 0.0f;
        bool has_deck = doc_find_deck_below(sc, p->x, p->z, p->y, 0.25f, 0.50f, &deck_y);
        bool on_deck  = has_deck && (p->y >= deck_y - 0.50f) && (p->y <= deck_y + float_th);
        float support_y = (has_deck && deck_y > th) ? deck_y : th;

        if (!on_deck && p->y > th + float_th) {
            float gap = p->y - support_y;
            if (gap > float_th) {
                EdDocSeverity sev = (gap > 4.0f) ? ED_DOC_SEV_ERROR : ED_DOC_SEV_WARN;
                doc_push(doc, sev, ED_DOC_CAT_PROP_FLOAT,
                         ED_DOC_TARGET_PROP, i, 0u,
                         ED_DOC_FIX_GROUND, true,
                         p->x, p->y, p->z, p->x, support_y, p->z,
                         "Prop #%u (%s) floating +%.2fm", i, kn, gap);
            }
        } else if (p->y < th - bury_th) {
            float depth = th - p->y;
            EdDocSeverity sev = (depth > 5.0f) ? ED_DOC_SEV_ERROR : ED_DOC_SEV_WARN;
            doc_push(doc, sev, ED_DOC_CAT_PROP_BURIED,
                     ED_DOC_TARGET_PROP, i, 0u,
                     ED_DOC_FIX_GROUND, true,
                     p->x, p->y, p->z, p->x, th, p->z,
                     "Prop #%u (%s) buried -%.2fm", i, kn, depth);
        }

        /* Duplicate / overlapping same-kind props within dup_dist_m */
        for (uint32_t j = 0u; j < i; ++j) {
            const BowProp *q = &sc->props[j];
            if (q->kind != p->kind) continue;
            if (!isfinite(q->x) || !isfinite(q->y) || !isfinite(q->z)) continue;
            float dx = p->x - q->x, dy = p->y - q->y, dz = p->z - q->z;
            float d2 = dx * dx + dy * dy + dz * dz;
            if (d2 <= dup_d2) {
                doc_push(doc, ED_DOC_SEV_WARN, ED_DOC_CAT_PROP_DUPLICATE,
                         ED_DOC_TARGET_PROP, i, j,
                         ED_DOC_FIX_REMOVE, true,
                         p->x, p->y, p->z, 0.0f, 0.0f, 0.0f,
                         "Prop #%u (%s) duplicates #%u (%.2fm)",
                         i, kn, j, sqrtf(d2));
                break;
            }
        }

        if (is_landmark_arch) continue;

        float pr = doc_prop_eff_radius(p);
        float ph = doc_prop_est_height(p->kind, p->scale);

        /* Overlap with platforms / jump-pads */
        for (uint32_t k = 0u; k < n_plats; ++k) {
            const BowPlatform *pl = &sc->platforms[k];
            if (!doc_platform_finite(pl)) continue;

            if (pl->kind == PLAT_JUMPPAD) {
                float clear = pr + 0.50f;
                if (fabsf(p->x - pl->cx) < pl->hx + clear &&
                    fabsf(p->z - pl->cz) < pl->hz + clear &&
                    p->y < pl->top_y + 3.0f && (p->y + ph) > pl->top_y - 0.5f) {
                    float nx = p->x, nz = p->z;
                    doc_nudge_outside_aabb(p->x, p->z, pl->cx, pl->cz,
                                           pl->hx, pl->hz, clear + 0.4f, bound, &nx, &nz);
                    float ny = doc_terrain_h(sc, nx, nz);
                    doc_push(doc, ED_DOC_SEV_ERROR, ED_DOC_CAT_PROP_OVERLAP,
                             ED_DOC_TARGET_PROP, i, k,
                             ED_DOC_FIX_NUDGE, true,
                             p->x, p->y, p->z, nx, ny, nz,
                             "Prop #%u (%s) blocks jump-pad #%u", i, kn, k);
                    break;
                }
            } else {
                /* Allow small targets/stones intentionally seated cleanly on top of a deck. */
                bool seated_decor = (p->kind == PROP_TARGET || p->kind == PROP_STONE) &&
                                    fabsf(p->y - pl->top_y) <= float_th;
                if (seated_decor) continue;

                float pad_r = pr * 0.6f;
                float deck_bot = (pl->deck_thick > 0.05f) ? (pl->top_y - pl->deck_thick) : pl->base_y;
                if (fabsf(p->x - pl->cx) < pl->hx + pad_r &&
                    fabsf(p->z - pl->cz) < pl->hz + pad_r &&
                    p->y <= pl->top_y + 0.4f && (p->y + ph) >= deck_bot + 0.2f &&
                    (p->y + ph) >= pl->top_y - 0.2f) {
                    float nx = p->x, nz = p->z;
                    doc_nudge_outside_aabb(p->x, p->z, pl->cx, pl->cz,
                                           pl->hx, pl->hz, pr + 0.8f, bound, &nx, &nz);
                    float ny = doc_terrain_h(sc, nx, nz);
                    doc_push(doc, ED_DOC_SEV_WARN, ED_DOC_CAT_PROP_OVERLAP,
                             ED_DOC_TARGET_PROP, i, k,
                             ED_DOC_FIX_NUDGE, true,
                             p->x, p->y, p->z, nx, ny, nz,
                             "Prop #%u (%s) overlaps platform #%u", i, kn, k);
                    break;
                }
            }
        }

        /* Overlap with shrines */
        for (uint32_t k = 0u; k < n_shr; ++k) {
            const BowShrine *sh = &sc->shrines[k];
            if (!isfinite(sh->px) || !isfinite(sh->py) || !isfinite(sh->pz)) continue;
            float sr = (isfinite(sh->radius) && sh->radius > 1.0f)
                           ? doc_maxf(2.5f, sh->radius * 0.55f) : 2.5f;
            float min_r = sr + pr;
            float dx = p->x - sh->px, dz = p->z - sh->pz;
            float d2 = dx * dx + dz * dz;
            if (d2 < min_r * min_r && fabsf(p->y - sh->py) < 6.0f) {
                float d = sqrtf(d2);
                float nx = p->x, nz = p->z;
                doc_nudge_outside_circle(p->x, p->z, sh->px, sh->pz,
                                         min_r + 0.6f, bound, &nx, &nz);
                float ny = doc_terrain_h(sc, nx, nz);
                EdDocSeverity sev = (d < 1.8f + pr) ? ED_DOC_SEV_ERROR : ED_DOC_SEV_WARN;
                doc_push(doc, sev, ED_DOC_CAT_PROP_OVERLAP,
                         ED_DOC_TARGET_PROP, i, k,
                         ED_DOC_FIX_NUDGE, true,
                         p->x, p->y, p->z, nx, ny, nz,
                         "Prop #%u (%s) overlaps shrine #%u (%.1fm)", i, kn, k, d);
                break;
            }
        }

        /* Overlap with relics */
        for (uint32_t k = 0u; k < n_rel; ++k) {
            const BowRelic *rl = &sc->relics[k];
            if (!isfinite(rl->px) || !isfinite(rl->py) || !isfinite(rl->pz)) continue;
            float rr = (isfinite(rl->pickup_r) && rl->pickup_r > 0.3f) ? rl->pickup_r : 1.2f;
            float min_r = rr + pr;
            float dx = p->x - rl->px, dz = p->z - rl->pz;
            float d2 = dx * dx + dz * dz;
            if (d2 < min_r * min_r && p->y < rl->py + 2.0f && (p->y + ph) > rl->py - 1.0f) {
                float nx = p->x, nz = p->z;
                doc_nudge_outside_circle(p->x, p->z, rl->px, rl->pz,
                                         min_r + 0.5f, bound, &nx, &nz);
                float ny = doc_terrain_h(sc, nx, nz);
                doc_push(doc, ED_DOC_SEV_WARN, ED_DOC_CAT_PROP_OVERLAP,
                         ED_DOC_TARGET_PROP, i, k,
                         ED_DOC_FIX_NUDGE, true,
                         p->x, p->y, p->z, nx, ny, nz,
                         "Prop #%u (%s) overlaps relic #%u", i, kn, k);
                break;
            }
        }

        /* Spawn -> Arch sightline corridor check (tall props only) */
        if (seg_len2 > 1.0f && ph >= 2.0f) {
            float vx = p->x - sx, vz = p->z - sz;
            float t = (vx * seg_dx + vz * seg_dz) / seg_len2;
            if (t >= 0.0f && t <= 1.0f) {
                float px_line = sx + seg_dx * t;
                float pz_line = sz + seg_dz * t;
                float ox = p->x - px_line;
                float oz = p->z - pz_line;
                float perp = sqrtf(ox * ox + oz * oz);
                float half_w = cfg->sight_half_w_m + pr;
                float line_y = sy_eye + (ay_eye - sy_eye) * t;
                if (perp < half_w && (p->y + ph) > line_y - 0.5f && p->y < line_y + 4.0f) {
                    /* Unit perpendicular pointing away from corridor centerline */
                    float ux = -seg_dz / seg_len;
                    float uz =  seg_dx / seg_len;
                    if (ox * ux + oz * uz < 0.0f) { ux = -ux; uz = -uz; }
                    float push = half_w + 1.0f;
                    float nx = doc_clampf(px_line + ux * push, -clamp_lim, clamp_lim);
                    float nz = doc_clampf(pz_line + uz * push, -clamp_lim, clamp_lim);
                    float ny = doc_terrain_h(sc, nx, nz);
                    EdDocSeverity sev = (perp < 1.5f && ph >= 4.0f)
                                            ? ED_DOC_SEV_ERROR : ED_DOC_SEV_WARN;
                    doc_push(doc, sev, ED_DOC_CAT_SIGHTLINE,
                             ED_DOC_TARGET_PROP, i, 0u,
                             ED_DOC_FIX_NUDGE, true,
                             p->x, p->y, p->z, nx, ny, nz,
                             "Prop #%u (%s) blocks Spawn->Arch (%.1fm off)",
                             i, kn, perp);
                }
            }
        }
    }

    if (n_props > 0u && !has_landmark_arch) {
        float ay = doc_terrain_h(sc, ax, az);
        doc_push(doc, ED_DOC_SEV_WARN, ED_DOC_CAT_SIGHTLINE,
                 ED_DOC_TARGET_NONE, 0u, 0u,
                 ED_DOC_FIX_NONE, false,
                 ax, ay, az, 0.0f, 0.0f, 0.0f,
                 "No Arch prop found near (%.0f, %.0f)", ax, az);
    }

    /* ---- 4b. Jump-Pad Reachability ---- */
    for (uint32_t i = 0u; i < n_plats; ++i) {
        const BowPlatform *pad = &sc->platforms[i];
        if (pad->kind != PLAT_JUMPPAD) continue;

        if (!doc_platform_finite(pad) || !isfinite(pad->launch_vy) ||
            !isfinite(pad->nudge_x) || !isfinite(pad->nudge_z)) {
            doc_push(doc, ED_DOC_SEV_ERROR, ED_DOC_CAT_JUMPPAD,
                     ED_DOC_TARGET_PLATFORM, i, 0u,
                     ED_DOC_FIX_NONE, false,
                     pad->cx, pad->top_y, pad->cz, 0.0f, 0.0f, 0.0f,
                     "Jump-pad #%u has NaN/Inf or zero extents", i);
            continue;
        }

        /* Find nearest target tower (preferring PLAT_TOWER, biased by nudge dir). */
        int32_t best_idx = -1;
        float best_score = FLT_MAX;
        float nlen = sqrtf(pad->nudge_x * pad->nudge_x + pad->nudge_z * pad->nudge_z);

        for (int pass = 0; pass < 2 && best_idx < 0; ++pass) {
            for (uint32_t j = 0u; j < n_plats; ++j) {
                if (j == i) continue;
                const BowPlatform *cand = &sc->platforms[j];
                if (!doc_platform_finite(cand) || cand->kind == PLAT_JUMPPAD) continue;
                if (pass == 0 && cand->kind != PLAT_TOWER) continue;
                if (pass == 1 && cand->top_y <= pad->top_y + 0.5f) continue;

                float d = doc_dist_to_aabb_xz(pad->cx, pad->cz,
                                              cand->cx, cand->cz, cand->hx, cand->hz);
                float score = d;
                if (nlen > 0.25f) {
                    float tx = cand->cx - pad->cx, tz = cand->cz - pad->cz;
                    float tlen = sqrtf(tx * tx + tz * tz);
                    if (tlen > 1e-3f) {
                        float dot = (tx * pad->nudge_x + tz * pad->nudge_z) / (tlen * nlen);
                        /* Mildly prefer towers in the nudge direction */
                        score *= (dot > 0.0f) ? (1.0f - 0.35f * dot) : (1.35f - 0.25f * dot);
                    }
                }
                if (score < best_score) {
                    best_score = score;
                    best_idx = (int32_t)j;
                }
            }
        }

        if (best_idx < 0) {
            doc_push(doc, ED_DOC_SEV_WARN, ED_DOC_CAT_JUMPPAD,
                     ED_DOC_TARGET_PLATFORM, i, 0u,
                     ED_DOC_FIX_NONE, false,
                     pad->cx, pad->top_y, pad->cz, 0.0f, 0.0f, 0.0f,
                     "Jump-pad #%u has no target tower", i);
            continue;
        }

        const BowPlatform *tgt = &sc->platforms[(uint32_t)best_idx];
        float apex_y = 0.0f, req_y = 0.0f, h_short = 0.0f;
        bool ok = ed_level_doctor_check_jumppad(pad, tgt, g, cfg->air_speed,
                                                cfg->pad_margin_m,
                                                &apex_y, &req_y, &h_short);
        if (apex_y < req_y) {
            float need_dh = doc_maxf(0.5f, (req_y + 0.65f) - pad->top_y);
            float new_vy = sqrtf(2.0f * g * need_dh);
            doc_push(doc, ED_DOC_SEV_ERROR, ED_DOC_CAT_JUMPPAD,
                     ED_DOC_TARGET_PLATFORM, i, (uint32_t)best_idx,
                     ED_DOC_FIX_BOOST_PAD, true,
                     pad->cx, pad->top_y, pad->cz, 0.0f, new_vy, 0.0f,
                     "Pad #%u -> #%d short by %.2fm (vy %.1f->%.1f)",
                     i, best_idx, req_y - apex_y, pad->launch_vy, new_vy);
        } else if (!ok) {
            doc_push(doc, ED_DOC_SEV_WARN, ED_DOC_CAT_JUMPPAD,
                     ED_DOC_TARGET_PLATFORM, i, (uint32_t)best_idx,
                     ED_DOC_FIX_NONE, false,
                     pad->cx, pad->top_y, pad->cz, 0.0f, 0.0f, 0.0f,
                     "Pad #%u -> #%d horiz gap %.1fm",
                     i, best_idx, h_short);
        } else if (cfg->emit_pass_info) {
            doc_push(doc, ED_DOC_SEV_INFO, ED_DOC_CAT_JUMPPAD,
                     ED_DOC_TARGET_PLATFORM, i, (uint32_t)best_idx,
                     ED_DOC_FIX_NONE, false,
                     pad->cx, pad->top_y, pad->cz, 0.0f, 0.0f, 0.0f,
                     "Pad #%u -> #%d OK (+%.2fm apex)",
                     i, best_idx, apex_y - req_y);
        }
    }

    /* ---- 4c. Shrines ---- */
    if (cfg->check_counts && cfg->expected_shrines > 0u) {
        if (n_shr == 0u) {
            doc_push(doc, ED_DOC_SEV_ERROR, ED_DOC_CAT_SHRINE,
                     ED_DOC_TARGET_NONE, 0u, 0u,
                     ED_DOC_FIX_NONE, false,
                     0.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f,
                     "0/%u shrines present", cfg->expected_shrines);
        } else if (n_shr != cfg->expected_shrines) {
            doc_push(doc, ED_DOC_SEV_WARN, ED_DOC_CAT_SHRINE,
                     ED_DOC_TARGET_NONE, 0u, 0u,
                     ED_DOC_FIX_NONE, false,
                     sc->shrines[0].px, sc->shrines[0].py, sc->shrines[0].pz,
                     0.0f, 0.0f, 0.0f,
                     "Shrine count %u (expected %u)", n_shr, cfg->expected_shrines);
        } else if (cfg->emit_pass_info) {
            doc_push(doc, ED_DOC_SEV_INFO, ED_DOC_CAT_SHRINE,
                     ED_DOC_TARGET_NONE, 0u, 0u,
                     ED_DOC_FIX_NONE, false,
                     sc->shrines[0].px, sc->shrines[0].py, sc->shrines[0].pz,
                     0.0f, 0.0f, 0.0f,
                     "Shrines: %u/%u present", n_shr, cfg->expected_shrines);
        }
    }

    for (uint32_t i = 0u; i < n_shr; ++i) {
        const BowShrine *sh = &sc->shrines[i];
        if (!isfinite(sh->px) || !isfinite(sh->py) || !isfinite(sh->pz)) {
            doc_push(doc, ED_DOC_SEV_ERROR, ED_DOC_CAT_SHRINE,
                     ED_DOC_TARGET_SHRINE, i, 0u,
                     ED_DOC_FIX_NONE, false,
                     0.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f,
                     "Shrine #%u has NaN/Inf position", i);
            continue;
        }
        if (fabsf(sh->px) > bound || fabsf(sh->pz) > bound) {
            float cx = doc_clampf(sh->px, -clamp_lim, clamp_lim);
            float cz = doc_clampf(sh->pz, -clamp_lim, clamp_lim);
            float cy = doc_terrain_h(sc, cx, cz);
            doc_push(doc, ED_DOC_SEV_ERROR, ED_DOC_CAT_SHRINE,
                     ED_DOC_TARGET_SHRINE, i, 0u,
                     ED_DOC_FIX_CLAMP, true,
                     sh->px, sh->py, sh->pz, cx, cy, cz,
                     "Shrine #%u OOB (%.0f, %.0f)", i, sh->px, sh->pz);
            continue;
        }
        float th = doc_terrain_h(sc, sh->px, sh->pz);
        float deck_y = 0.0f;
        bool has_deck = doc_find_deck_below(sc, sh->px, sh->pz, sh->py, 0.5f, 0.6f, &deck_y);
        float sup_y = (has_deck && deck_y > th) ? deck_y : th;
        if (sh->py > sup_y + 0.50f) {
            doc_push(doc, ED_DOC_SEV_WARN, ED_DOC_CAT_SHRINE,
                     ED_DOC_TARGET_SHRINE, i, 0u,
                     ED_DOC_FIX_GROUND, true,
                     sh->px, sh->py, sh->pz, sh->px, sup_y, sh->pz,
                     "Shrine #%u floating +%.2fm", i, sh->py - sup_y);
        } else if (sh->py < th - 1.00f) {
            doc_push(doc, ED_DOC_SEV_WARN, ED_DOC_CAT_SHRINE,
                     ED_DOC_TARGET_SHRINE, i, 0u,
                     ED_DOC_FIX_GROUND, true,
                     sh->px, sh->py, sh->pz, sh->px, th, sh->pz,
                     "Shrine #%u buried -%.2fm", i, th - sh->py);
        }
    }

    /* ---- 4d. Relics ---- */
    if (cfg->check_counts && cfg->expected_relics > 0u) {
        if (n_rel != cfg->expected_relics) {
            float rx = n_rel > 0u ? sc->relics[0].px : 0.0f;
            float ry = n_rel > 0u ? sc->relics[0].py : 0.0f;
            float rz = n_rel > 0u ? sc->relics[0].pz : 0.0f;
            doc_push(doc, ED_DOC_SEV_WARN, ED_DOC_CAT_RELIC,
                     ED_DOC_TARGET_NONE, 0u, 0u,
                     ED_DOC_FIX_NONE, false,
                     rx, ry, rz, 0.0f, 0.0f, 0.0f,
                     "Relic count %u (expected %u)", n_rel, cfg->expected_relics);
        } else if (cfg->emit_pass_info) {
            doc_push(doc, ED_DOC_SEV_INFO, ED_DOC_CAT_RELIC,
                     ED_DOC_TARGET_NONE, 0u, 0u,
                     ED_DOC_FIX_NONE, false,
                     sc->relics[0].px, sc->relics[0].py, sc->relics[0].pz,
                     0.0f, 0.0f, 0.0f,
                     "Relics: %u/%u present", n_rel, cfg->expected_relics);
        }
    }

    for (uint32_t i = 0u; i < n_rel; ++i) {
        const BowRelic *rl = &sc->relics[i];
        if (!isfinite(rl->px) || !isfinite(rl->py) || !isfinite(rl->pz)) {
            doc_push(doc, ED_DOC_SEV_ERROR, ED_DOC_CAT_RELIC,
                     ED_DOC_TARGET_RELIC, i, 0u,
                     ED_DOC_FIX_NONE, false,
                     0.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f,
                     "Relic #%u has NaN/Inf position", i);
            continue;
        }
        if (fabsf(rl->px) > bound || fabsf(rl->pz) > bound) {
            float cx = doc_clampf(rl->px, -clamp_lim, clamp_lim);
            float cz = doc_clampf(rl->pz, -clamp_lim, clamp_lim);
            float cy = doc_terrain_h(sc, cx, cz) + cfg->relic_hover_m;
            doc_push(doc, ED_DOC_SEV_ERROR, ED_DOC_CAT_RELIC,
                     ED_DOC_TARGET_RELIC, i, 0u,
                     ED_DOC_FIX_CLAMP, true,
                     rl->px, rl->py, rl->pz, cx, cy, cz,
                     "Relic #%u OOB (%.0f, %.0f)", i, rl->px, rl->pz);
            continue;
        }
        float th = doc_terrain_h(sc, rl->px, rl->pz);
        float deck_y = 0.0f;
        bool has_deck = doc_find_deck_below(sc, rl->px, rl->pz, rl->py, 0.5f, 0.4f, &deck_y);
        float sup_y = (has_deck && deck_y > th) ? deck_y : th;
        float target_y = sup_y + cfg->relic_hover_m;
        if (rl->py < sup_y - 0.25f) {
            doc_push(doc, ED_DOC_SEV_ERROR, ED_DOC_CAT_RELIC,
                     ED_DOC_TARGET_RELIC, i, 0u,
                     ED_DOC_FIX_GROUND, true,
                     rl->px, rl->py, rl->pz, rl->px, target_y, rl->pz,
                     "Relic #%u buried -%.2fm", i, sup_y - rl->py);
        } else if (rl->py > sup_y + 2.60f) {
            doc_push(doc, ED_DOC_SEV_WARN, ED_DOC_CAT_RELIC,
                     ED_DOC_TARGET_RELIC, i, 0u,
                     ED_DOC_FIX_GROUND, true,
                     rl->px, rl->py, rl->pz, rl->px, target_y, rl->pz,
                     "Relic #%u floating +%.2fm", i, rl->py - sup_y);
        }
    }

    doc_sort_findings(doc);
    return doc->count;
}

uint32_t ed_level_doctor_scan(EdLevelDoctor *doc, const EdLevelDoctorScene *scene) {
    if (!doc) return 0u;
    uint32_t n = doc_scan_internal(doc, scene);
    uint32_t issues = doc->err_count + doc->warn_count;
    if (issues == 0u) {
        snprintf(doc->status, sizeof(doc->status),
                 "PASS — %uP %uPl %uS %uR",
                 doc->scanned_props, doc->scanned_platforms,
                 doc->scanned_shrines, doc->scanned_relics);
    } else if (doc->truncated) {
        snprintf(doc->status, sizeof(doc->status),
                 "%u err, %u warn (showing %u/%u)",
                 doc->err_count, doc->warn_count, doc->count, doc->total_found);
    } else {
        snprintf(doc->status, sizeof(doc->status),
                 "%u err, %u warn, %u info",
                 doc->err_count, doc->warn_count, doc->info_count);
    }
    return n;
}

/* -------------------------------------------------------------------------- */
/* 5. Auto-Fix Execution                                                      */
/* -------------------------------------------------------------------------- */

static bool doc_swap_remove_prop(const EdLevelDoctorScene *sc, uint32_t idx) {
    if (!sc || !sc->props || !sc->prop_count) return false;
    uint32_t n = *sc->prop_count;
    if (idx >= n) return false;
    uint32_t last = n - 1u;
    if (idx != last) {
        sc->props[idx] = sc->props[last];
        if (sc->prop_uids)   sc->prop_uids[idx]   = sc->prop_uids[last];
        if (sc->prop_groups) sc->prop_groups[idx] = sc->prop_groups[last];
    }
    *sc->prop_count = last;
    return true;
}

static bool doc_apply_non_remove(const EdLevelDoctor *doc,
                                 const EdLevelDoctorScene *sc,
                                 const EdDocFinding *f) {
    if (!sc || !f || f->fix == ED_DOC_FIX_NONE || f->fix == ED_DOC_FIX_REMOVE) {
        return false;
    }
    const float bound = doc_maxf(1.0f, doc->cfg.world_bound_m - 1.0f);

    if (f->target_kind == ED_DOC_TARGET_PROP) {
        if (!sc->props || !sc->prop_count || f->target_idx >= *sc->prop_count) return false;
        BowProp *p = &sc->props[f->target_idx];
        switch (f->fix) {
            case ED_DOC_FIX_GROUND:
                p->y = f->fix_y;
                return true;
            case ED_DOC_FIX_NUDGE:
                p->x = f->fix_x;
                p->z = f->fix_z;
                p->y = doc_terrain_h(sc, p->x, p->z);
                return true;
            case ED_DOC_FIX_CLAMP:
                if (p->kind >= PROP_KIND_COUNT) p->kind = PROP_BOULDER;
                if (!isfinite(p->yaw)) p->yaw = 0.0f;
                if (!isfinite(p->tint)) p->tint = 0.5f;
                else p->tint = doc_clampf(p->tint, 0.0f, 1.0f);
                if (!isfinite(p->scale) || p->scale <= 0.001f) p->scale = 1.0f;
                else p->scale = doc_clampf(p->scale, 0.15f, 8.0f);
                if (!isfinite(p->radius) || p->radius < 0.0f) p->radius = 0.5f * p->scale;
                if (fabsf(p->x) > doc->cfg.world_bound_m ||
                    fabsf(p->z) > doc->cfg.world_bound_m) {
                    p->x = doc_clampf(p->x, -bound, bound);
                    p->z = doc_clampf(p->z, -bound, bound);
                    p->y = doc_terrain_h(sc, p->x, p->z);
                }
                return true;
            default:
                return false;
        }
    }

    if (f->target_kind == ED_DOC_TARGET_PLATFORM) {
        if (!sc->platforms || f->target_idx >= sc->platform_count) return false;
        BowPlatform *pl = &sc->platforms[f->target_idx];
        if (f->fix == ED_DOC_FIX_BOOST_PAD && isfinite(f->fix_y) && f->fix_y > 0.0f) {
            pl->launch_vy = f->fix_y;
            return true;
        }
        return false;
    }

    if (f->target_kind == ED_DOC_TARGET_SHRINE) {
        if (!sc->shrines || f->target_idx >= sc->shrine_count) return false;
        BowShrine *sh = &sc->shrines[f->target_idx];
        if (f->fix == ED_DOC_FIX_GROUND) {
            sh->py = f->fix_y;
            return true;
        }
        if (f->fix == ED_DOC_FIX_CLAMP) {
            sh->px = doc_clampf(sh->px, -bound, bound);
            sh->pz = doc_clampf(sh->pz, -bound, bound);
            sh->py = doc_terrain_h(sc, sh->px, sh->pz);
            return true;
        }
        return false;
    }

    if (f->target_kind == ED_DOC_TARGET_RELIC) {
        if (!sc->relics || f->target_idx >= sc->relic_count) return false;
        BowRelic *rl = &sc->relics[f->target_idx];
        if (f->fix == ED_DOC_FIX_GROUND) {
            rl->py = f->fix_y;
            return true;
        }
        if (f->fix == ED_DOC_FIX_CLAMP) {
            rl->px = doc_clampf(rl->px, -bound, bound);
            rl->pz = doc_clampf(rl->pz, -bound, bound);
            rl->py = doc_terrain_h(sc, rl->px, rl->pz) + doc->cfg.relic_hover_m;
            return true;
        }
        return false;
    }

    return false;
}

bool ed_level_doctor_fix_one(EdLevelDoctor *doc, const EdLevelDoctorScene *scene,
                             uint32_t finding_idx) {
    if (!doc || !scene || finding_idx >= doc->count) return false;
    EdDocFinding f = doc->findings[finding_idx];
    bool ok = false;
    if (f.fix == ED_DOC_FIX_REMOVE && f.target_kind == ED_DOC_TARGET_PROP) {
        ok = doc_swap_remove_prop(scene, f.target_idx);
    } else {
        ok = doc_apply_non_remove(doc, scene, &f);
    }
    if (ok) {
        doc->last_fixed_count = 1u;
        if (scene->on_changed) scene->on_changed(scene->user);
        (void)ed_level_doctor_scan(doc, scene);
        snprintf(doc->status, sizeof(doc->status),
                 "Applied %s — %u err, %u warn",
                 ed_level_doctor_fix_label(f.fix), doc->err_count, doc->warn_count);
    }
    return ok;
}

uint32_t ed_level_doctor_fix_all_safe(EdLevelDoctor *doc, const EdLevelDoctorScene *scene) {
    if (!doc || !scene) return 0u;
    if (!doc->has_run) (void)doc_scan_internal(doc, scene);

    uint32_t total_fixed = 0u;
    for (int pass = 0; pass < 4; ++pass) {
        uint32_t pass_fixed = 0u;
        uint32_t rem_list[ED_DOC_MAX_FINDINGS];
        uint32_t rem_count = 0u;

        /* 1. Apply non-removing safe fixes first (indices stay stable). */
        for (uint32_t i = 0u; i < doc->count; ++i) {
            const EdDocFinding *f = &doc->findings[i];
            if (!f->safe_fix || f->fix == ED_DOC_FIX_NONE) continue;
            if (f->fix == ED_DOC_FIX_REMOVE && f->target_kind == ED_DOC_TARGET_PROP) {
                bool dup = false;
                for (uint32_t r = 0u; r < rem_count; ++r) {
                    if (rem_list[r] == f->target_idx) { dup = true; break; }
                }
                if (!dup && rem_count < ED_DOC_MAX_FINDINGS) {
                    rem_list[rem_count++] = f->target_idx;
                }
            } else if (doc_apply_non_remove(doc, scene, f)) {
                pass_fixed++;
            }
        }

        /* 2. Sort prop removals descending so swap-remove never invalidates lower indices. */
        for (uint32_t i = 1u; i < rem_count; ++i) {
            uint32_t key = rem_list[i];
            uint32_t j = i;
            while (j > 0u && rem_list[j - 1u] < key) {
                rem_list[j] = rem_list[j - 1u];
                --j;
            }
            rem_list[j] = key;
        }
        for (uint32_t r = 0u; r < rem_count; ++r) {
            if (doc_swap_remove_prop(scene, rem_list[r])) {
                pass_fixed++;
            }
        }

        total_fixed += pass_fixed;
        if (pass_fixed == 0u) break;
        (void)doc_scan_internal(doc, scene);
        if (doc->safe_fix_count == 0u) break;
    }

    doc->last_fixed_count = total_fixed;
    if (total_fixed > 0u) {
        if (scene->on_changed) scene->on_changed(scene->user);
        snprintf(doc->status, sizeof(doc->status),
                 "Fixed %u — %u err, %u warn",
                 total_fixed, doc->err_count, doc->warn_count);
    } else {
        snprintf(doc->status, sizeof(doc->status), "No safe fixes pending");
    }
    return total_fixed;
}

/* -------------------------------------------------------------------------- */
/* 6. Compact Immediate-Mode UI Panel                                         */
/* -------------------------------------------------------------------------- */

static bool doc_matches_filter(const EdDocFinding *f, EdDocFilter flt) {
    switch (flt) {
        case ED_DOC_FILTER_ERROR: return f->severity == ED_DOC_SEV_ERROR;
        case ED_DOC_FILTER_WARN:  return f->severity == ED_DOC_SEV_WARN;
        case ED_DOC_FILTER_INFO:  return f->severity == ED_DOC_SEV_INFO;
        default:                  return true;
    }
}

static uint32_t doc_sev_color(EdDocSeverity sev) {
    switch (sev) {
        case ED_DOC_SEV_ERROR: return ED_COL_ERR;
        case ED_DOC_SEV_WARN:  return ED_COL_WARN;
        default:               return ED_COL_TEXT_SECONDARY;
    }
}

static const char *doc_sev_glyph(EdDocSeverity sev) {
    switch (sev) {
        case ED_DOC_SEV_ERROR: return "E";
        case ED_DOC_SEV_WARN:  return "W";
        default:               return "i";
    }
}

uint32_t ed_level_doctor_draw_panel(EdLevelDoctor *doc, EdRect rect,
                                    const EdLevelDoctorScene *scene) {
    if (!doc) return ED_DOC_ACT_NONE;
    uint32_t acts = ED_DOC_ACT_NONE;

    if (!ed_ui_panel_begin("Level Doctor", rect, false)) {
        ed_ui_panel_end();
        return acts;
    }
    ed_ui_push_id_str("ed_level_doctor");

    /* Row 1: Health badge + Run Check + Fix All Safe */
    {
        EdRect hdr = ed_ui_next_rect(22.0f);
        char badge_txt[32];
        uint32_t badge_bg = ED_COL_RAISED;
        uint32_t badge_fg = ED_COL_TEXT_SECONDARY;
        uint32_t issues = doc->err_count + doc->warn_count;

        if (!doc->has_run) {
            snprintf(badge_txt, sizeof(badge_txt), "IDLE");
        } else if (issues == 0u) {
            snprintf(badge_txt, sizeof(badge_txt), "PASS");
            badge_bg = ed_col_with_alpha(ED_COL_OK, 0.22f);
            badge_fg = ED_COL_OK;
        } else if (doc->err_count > 0u) {
            snprintf(badge_txt, sizeof(badge_txt), "%u issue%s",
                     issues, issues == 1u ? "" : "s");
            badge_bg = ed_col_with_alpha(ED_COL_ERR, 0.22f);
            badge_fg = ED_COL_ERR;
        } else {
            snprintf(badge_txt, sizeof(badge_txt), "%u issue%s",
                     issues, issues == 1u ? "" : "s");
            badge_bg = ed_col_with_alpha(ED_COL_WARN, 0.22f);
            badge_fg = ED_COL_WARN;
        }

        float bw = doc_clampf(ed_ui_measure_text(badge_txt, ED_FONT_UI_SM) + 14.0f, 44.0f, 82.0f);
        EdRect br = { hdr.x, hdr.y + 1.0f, bw, hdr.h - 2.0f };
        ed_ui_draw_rect(br, ED_UI_RAD_CTRL, badge_bg, ed_col_with_alpha(badge_fg, 0.5f), 1.0f);
        ed_ui_label_at(br, badge_txt, ED_FONT_UI_SM, badge_fg, 0);

        float gap = 4.0f;
        float rem = doc_maxf(40.0f, hdr.w - bw - gap * 2.0f);
        float run_w = floorf(rem * 0.46f);
        float fix_w = rem - run_w;

        EdRect run_r = { hdr.x + bw + gap, hdr.y, run_w, hdr.h };
        EdRect fix_r = { run_r.x + run_w + gap, hdr.y, fix_w, hdr.h };

        if (ed_ui_button_at(run_r, "Run Check", ED_BTN_PRIMARY)) {
            (void)ed_level_doctor_scan(doc, scene);
            acts |= ED_DOC_ACT_SCANNED;
            if (ed_level_doctor_is_pass(doc)) {
                ed_ui_toast(ED_TOAST_OK, "Level Doctor: PASS");
            } else {
                ed_ui_toast(doc->err_count > 0u ? ED_TOAST_ERR : ED_TOAST_WARN,
                            "Level Doctor: %u err, %u warn",
                            doc->err_count, doc->warn_count);
            }
        }

        char fix_lbl[32];
        if (doc->safe_fix_count > 0u) {
            snprintf(fix_lbl, sizeof(fix_lbl), "Fix Safe (%u)", doc->safe_fix_count);
        } else {
            snprintf(fix_lbl, sizeof(fix_lbl), "Fix All Safe");
        }
        EdBtnStyle fstyle = (doc->safe_fix_count > 0u) ? ED_BTN_DEFAULT : ED_BTN_GHOST;
        if (ed_ui_button_at(fix_r, fix_lbl, fstyle) && scene) {
            uint32_t nf = ed_level_doctor_fix_all_safe(doc, scene);
            if (nf > 0u) {
                acts |= ED_DOC_ACT_FIXED | ED_DOC_ACT_SCANNED;
                ed_ui_toast(ED_TOAST_OK, "Level Doctor fixed %u issue%s",
                            nf, nf == 1u ? "" : "s");
            } else {
                ed_ui_toast(ED_TOAST_INFO, "No safe fixes to apply");
            }
        }
    }

    ed_ui_spacing(4.0f);

    /* Row 2: Severity filter pills (All / Err / Warn / Info) */
    {
        char l_all[20], l_err[20], l_warn[20], l_info[20];
        snprintf(l_all,  sizeof(l_all),  "All %u",  doc->count);
        snprintf(l_err,  sizeof(l_err),  "Err %u",  doc->err_count);
        snprintf(l_warn, sizeof(l_warn), "Warn %u", doc->warn_count);
        snprintf(l_info, sizeof(l_info), "Info %u", doc->info_count);

        static const float w4[4] = { 1.0f, 1.0f, 1.05f, 1.0f };
        ed_ui_row_begin(4, w4);
        if (ed_ui_chip(l_all,  doc->filter == ED_DOC_FILTER_ALL))   doc->filter = ED_DOC_FILTER_ALL;
        if (ed_ui_chip(l_err,  doc->filter == ED_DOC_FILTER_ERROR)) doc->filter = ED_DOC_FILTER_ERROR;
        if (ed_ui_chip(l_warn, doc->filter == ED_DOC_FILTER_WARN))  doc->filter = ED_DOC_FILTER_WARN;
        if (ed_ui_chip(l_info, doc->filter == ED_DOC_FILTER_INFO))  doc->filter = ED_DOC_FILTER_INFO;
        ed_ui_row_end();
    }

    ed_ui_spacing(4.0f);
    ed_ui_separator();

    /* Build filtered index list */
    uint16_t vis[ED_DOC_MAX_FINDINGS];
    uint32_t vis_count = 0u;
    for (uint32_t i = 0u; i < doc->count; ++i) {
        if (doc_matches_filter(&doc->findings[i], doc->filter)) {
            vis[vis_count++] = (uint16_t)i;
        }
    }

    /* Findings virtualized list */
    EdRect avail = ed_ui_avail_rect();
    const float footer_h = 20.0f;
    float list_h = doc_maxf(48.0f, avail.h - footer_h - 4.0f);
    const float row_h = 24.0f;
    const EdInput *in = ed_ui_get_input();
    int32_t pending_fix = -1;

    if (vis_count == 0u) {
        EdRect empty_r = ed_ui_next_rect(list_h);
        const char *msg = !doc->has_run ? "Click Run Check to validate the level."
                        : (ed_level_doctor_is_pass(doc) ? "No issues found — map is clean."
                                                        : "No findings match this filter.");
        ed_ui_label_at(empty_r, msg, ED_FONT_UI_SM, ED_COL_TEXT_MUTED, 0);
    } else {
        EdListRange lr = ed_ui_list_begin("doc_findings", (int)vis_count, row_h, list_h);
        for (int32_t vi = lr.first; vi < lr.last && vi < (int32_t)vis_count; ++vi) {
            if (vi < 0) continue;
            uint32_t fi = (uint32_t)vis[vi];
            const EdDocFinding *f = &doc->findings[fi];
            EdRect rr = ed_ui_next_rect(row_h);

            ed_ui_push_id_u64((uint64_t)fi + 1u);

            bool has_fix = (f->fix != ED_DOC_FIX_NONE) && (scene != NULL);
            float fix_bw = has_fix ? 54.0f : 0.0f;
            EdRect fix_r = { rr.x + rr.w - fix_bw - 2.0f, rr.y + 2.0f, fix_bw, rr.h - 4.0f };
            EdRect hit_r = { rr.x, rr.y, rr.w - (has_fix ? (fix_bw + 4.0f) : 0.0f), rr.h };

            bool hovered = in && ed_ui_rect_contains(rr, in->mx, in->my) &&
                           !ed_ui_is_point_in_popup(in->mx, in->my);
            bool sel = (doc->selected_idx == (int32_t)fi);

            if (sel || hovered) {
                uint32_t bg = sel ? ed_col_with_alpha(ED_COL_GOLD, 0.16f) : ED_COL_HOVER;
                uint32_t bd = sel ? ed_col_with_alpha(ED_COL_GOLD, 0.45f) : 0u;
                ed_ui_draw_rect(rr, 3.0f, bg, bd, sel ? 1.0f : 0.0f);
            }

            /* Severity pill */
            uint32_t sc_col = doc_sev_color(f->severity);
            EdRect pill = { rr.x + 2.0f, rr.y + 4.0f, 16.0f, rr.h - 8.0f };
            ed_ui_draw_rect(pill, 3.0f, ed_col_with_alpha(sc_col, 0.22f),
                            ed_col_with_alpha(sc_col, 0.65f), 1.0f);
            ed_ui_label_at(pill, doc_sev_glyph(f->severity), ED_FONT_UI_SM, sc_col, 0);

            /* Message label (clipped cleanly before Fix button) */
            EdRect txt_r = { pill.x + pill.w + 5.0f, rr.y,
                             doc_maxf(12.0f, hit_r.x + hit_r.w - (pill.x + pill.w + 7.0f)),
                             rr.h };
            ed_ui_push_clip(txt_r);
            ed_ui_label_at(txt_r, f->msg, ED_FONT_UI_SM, ED_COL_TEXT_PRIMARY, -1);
            ed_ui_pop_clip();

            /* Click row to focus camera */
            if (in && (in->pressed & ED_MB_LEFT) &&
                ed_ui_rect_contains(hit_r, in->mx, in->my) &&
                !ed_ui_is_point_in_popup(in->mx, in->my)) {
                doc->selected_idx = (int32_t)fi;
                if (scene && scene->on_focus) {
                    scene->on_focus(f->x, f->y, f->z, scene->user);
                }
                acts |= ED_DOC_ACT_FOCUSED;
            }

            if (hovered && ed_ui_rect_contains(hit_r, in->mx, in->my)) {
                ed_ui_tooltip(f->msg);
            }

            /* Per-row 1-click Fix button */
            if (has_fix) {
                EdBtnStyle bs = (f->fix == ED_DOC_FIX_REMOVE) ? ED_BTN_DANGER : ED_BTN_DEFAULT;
                if (ed_ui_button_at(fix_r, ed_level_doctor_fix_label(f->fix), bs)) {
                    pending_fix = (int32_t)fi;
                }
            }

            ed_ui_pop_id();
        }
        ed_ui_list_end();
    }

    if (pending_fix >= 0 && scene) {
        if (ed_level_doctor_fix_one(doc, scene, (uint32_t)pending_fix)) {
            acts |= ED_DOC_ACT_FIXED | ED_DOC_ACT_SCANNED;
        }
    }

    /* Compact footer: selected coords or status summary */
    {
        EdRect ft = ed_ui_next_rect(footer_h);
        char line[128];
        if (doc->selected_idx >= 0 && (uint32_t)doc->selected_idx < doc->count) {
            const EdDocFinding *sf = &doc->findings[doc->selected_idx];
            snprintf(line, sizeof(line), "(%.1f, %.1f, %.1f)  |  %s",
                     sf->x, sf->y, sf->z, doc->status);
        } else {
            snprintf(line, sizeof(line), "%s", doc->status);
        }
        ed_ui_push_clip(ft);
        ed_ui_label_at(ft, line, ED_FONT_MONO, ED_COL_TEXT_MUTED, -1);
        ed_ui_pop_clip();
    }

    ed_ui_pop_id();
    ed_ui_panel_end();
    return acts;
}