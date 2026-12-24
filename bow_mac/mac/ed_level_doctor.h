#ifndef BOW_ED_LEVEL_DOCTOR_H
#define BOW_ED_LEVEL_DOCTOR_H

/*
 * bow — Unreal-Style 1-Click Level Doctor / Map Check (`ed_level_doctor.h`)
 *
 * Scans the active level (BowProp[], BowPlatform[], BowShrine[], BowRelic[],
 * terrain height callback, spawn -> arch corridor) and reports up to 256
 * categorized Error / Warning / Info findings with 1-click auto-fixes:
 *   - Floating (y > terrain_h + 0.35 m, not on a platform deck) & deeply
 *     buried (y < terrain_h - 1.5 m) props -> Ground
 *   - Out-of-bounds (|x|, |z| > 215 m), NaN/Inf, invalid kind, or
 *     degenerate/zero-scale props -> Clamp / Remove
 *   - Duplicate/overlapping props (same kind within 0.4 m) & props overlapping
 *     platform decks, jump-pads, shrines, or relics -> Nudge / Remove
 *   - Jump-pad reachability (analytical apex v0_y^2 / (2g) + 120 Hz stepped
 *     ballistic arc vs nearest target tower top_y + 0.3 m) -> Boost
 *   - Spawn (0, 34) -> Arch (0, -48) sightline corridor check -> Nudge
 *   - Shrine & Relic grounding, bounds, and expected-count checks -> Ground / Clamp
 *
 * Invariants:
 *   - Pure C23 / ObjC-ARC ABI. Zero 3-lane vectors.
 *   - No mandatory link dependency on bow_core; terrain height is passed via
 *     callback (defaults to 0.0f when NULL).
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "ed_ui.h"
#include "game_abi.h"
#include "host_mac.h"

#ifdef __cplusplus
extern "C" {
#endif

/* -------------------------------------------------------------------------- */
/* 1. Constants & Enums                                                       */
/* -------------------------------------------------------------------------- */

#define ED_DOC_MAX_FINDINGS          256u
#define ED_DOC_MSG_CAP               112u
#define ED_DOC_STATUS_CAP            96u

#define ED_DOC_DEFAULT_SPAWN_X       0.0f
#define ED_DOC_DEFAULT_SPAWN_Z       34.0f
#define ED_DOC_DEFAULT_ARCH_X        0.0f
#define ED_DOC_DEFAULT_ARCH_Z        (-48.0f)
#define ED_DOC_DEFAULT_WORLD_BOUND   215.0f
#define ED_DOC_DEFAULT_FLOAT_M       0.35f
#define ED_DOC_DEFAULT_BURY_M        1.50f
#define ED_DOC_DEFAULT_DUP_DIST_M    0.40f
#define ED_DOC_DEFAULT_GRAVITY       16.5f   /* matches bow_core/src/sim.blood */
#define ED_DOC_DEFAULT_AIR_SPEED     6.0f    /* WALK_SPEED in sim.blood */
#define ED_DOC_DEFAULT_PAD_MARGIN_M  0.30f
#define ED_DOC_DEFAULT_SIGHT_HALF_W  3.20f
#define ED_DOC_DEFAULT_EYE_HEIGHT_M  1.72f
#define ED_DOC_DEFAULT_RELIC_HOVER_M 1.00f

typedef enum : uint8_t {
    ED_DOC_SEV_ERROR = 0u,
    ED_DOC_SEV_WARN  = 1u,
    ED_DOC_SEV_INFO  = 2u,
    ED_DOC_SEV_COUNT = 3u
} EdDocSeverity;

typedef enum : uint8_t {
    ED_DOC_FILTER_ALL   = 0u,
    ED_DOC_FILTER_ERROR = 1u,
    ED_DOC_FILTER_WARN  = 2u,
    ED_DOC_FILTER_INFO  = 3u,
    ED_DOC_FILTER_COUNT = 4u
} EdDocFilter;

typedef enum : uint8_t {
    ED_DOC_CAT_PROP_NAN       = 0u,
    ED_DOC_CAT_PROP_OOB       = 1u,
    ED_DOC_CAT_PROP_SCALE     = 2u,
    ED_DOC_CAT_PROP_FLOAT     = 3u,
    ED_DOC_CAT_PROP_BURIED    = 4u,
    ED_DOC_CAT_PROP_DUPLICATE = 5u,
    ED_DOC_CAT_PROP_OVERLAP   = 6u,
    ED_DOC_CAT_JUMPPAD        = 7u,
    ED_DOC_CAT_SIGHTLINE      = 8u,
    ED_DOC_CAT_SHRINE         = 9u,
    ED_DOC_CAT_RELIC          = 10u,
    ED_DOC_CAT_COUNT          = 11u
} EdDocCategory;

typedef enum : uint8_t {
    ED_DOC_TARGET_NONE     = 0u,
    ED_DOC_TARGET_PROP     = 1u,
    ED_DOC_TARGET_PLATFORM = 2u,
    ED_DOC_TARGET_SHRINE   = 3u,
    ED_DOC_TARGET_RELIC    = 4u
} EdDocTargetKind;

typedef enum : uint8_t {
    ED_DOC_FIX_NONE      = 0u,
    ED_DOC_FIX_GROUND    = 1u, /* snap y to terrain / supporting deck (+ hover for relic) */
    ED_DOC_FIX_CLAMP     = 2u, /* clamp coords/scale/kind/radius into valid bounds */
    ED_DOC_FIX_REMOVE    = 3u, /* swap-remove corrupt, zero-scale, or duplicate prop */
    ED_DOC_FIX_NUDGE     = 4u, /* push prop to suggested (fix_x, fix_z) and re-ground */
    ED_DOC_FIX_BOOST_PAD = 5u  /* raise jump-pad launch_vy to clear target tower */
} EdDocFixKind;

/* Bitmask returned by ed_level_doctor_draw_panel */
enum : uint32_t {
    ED_DOC_ACT_NONE    = 0u,
    ED_DOC_ACT_SCANNED = 1u << 0,
    ED_DOC_ACT_FIXED   = 1u << 1,
    ED_DOC_ACT_FOCUSED = 1u << 2
};

/* -------------------------------------------------------------------------- */
/* 2. Callbacks, Config, Scene & State                                        */
/* -------------------------------------------------------------------------- */

typedef float (*EdDocTerrainFn)(float x, float z, void *user);
typedef void  (*EdDocFocusFn)(float x, float y, float z, void *user);
typedef void  (*EdDocChangedFn)(void *user);

typedef struct EdLevelDoctorConfig {
    float    spawn_x, spawn_z;
    float    arch_x, arch_z;
    float    world_bound_m;     /* |x|, |z| limit (default 215 m) */
    float    float_thresh_m;    /* default 0.35 m */
    float    bury_thresh_m;     /* default 1.50 m */
    float    dup_dist_m;        /* default 0.40 m */
    float    gravity;           /* default 16.5 m/s^2 */
    float    air_speed;         /* default 6.0 m/s */
    float    pad_margin_m;      /* default 0.30 m above target top_y */
    float    sight_half_w_m;    /* default 3.20 m */
    float    eye_height_m;      /* default 1.72 m */
    float    relic_hover_m;     /* default 1.00 m */
    uint32_t expected_shrines;  /* default BOW_MAX_SHRINES (4) */
    uint32_t expected_relics;   /* default BOW_MAX_RELICS (10) */
    bool     check_counts;      /* default true */
    bool     emit_pass_info;    /* emit Info rows for reachable pads & valid counts */
    uint8_t  pad0, pad1;
} EdLevelDoctorConfig;

/* Borrowed pointers to the active level arrays (mutable for 1-click fixes). */
typedef struct EdLevelDoctorScene {
    BowProp        *props;
    uint32_t       *prop_count;     /* required when props != NULL; updated on remove */
    uint64_t       *prop_uids;      /* optional parallel array kept in sync on remove */
    uint64_t       *prop_groups;    /* optional parallel array kept in sync on remove */

    BowPlatform    *platforms;
    uint32_t        platform_count;

    BowShrine      *shrines;
    uint32_t        shrine_count;

    BowRelic       *relics;
    uint32_t        relic_count;

    EdDocTerrainFn  terrain_height; /* nullable -> returns 0.0f */
    void           *terrain_user;

    EdDocFocusFn    on_focus;       /* nullable; called on row click */
    EdDocChangedFn  on_changed;     /* nullable; called after any fix mutates scene */
    void           *user;
} EdLevelDoctorScene;

typedef struct EdDocFinding {
    EdDocSeverity   severity;
    EdDocCategory   category;
    EdDocTargetKind target_kind;
    EdDocFixKind    fix;
    bool            safe_fix;       /* included in "Fix All Safe" */
    uint8_t         pad0, pad1, pad2;
    uint32_t        target_idx;     /* index in props/platforms/shrines/relics */
    uint32_t        other_idx;      /* optional secondary index (e.g. dup/tower) */
    float           x, y, z;        /* world-space focus point */
    float           fix_x, fix_y, fix_z; /* suggested target pos or launch_vy in fix_y */
    char            msg[ED_DOC_MSG_CAP];
} EdDocFinding;

typedef struct EdLevelDoctor {
    EdLevelDoctorConfig cfg;
    EdDocFinding        findings[ED_DOC_MAX_FINDINGS];
    uint32_t            count;          /* clamped to ED_DOC_MAX_FINDINGS */
    uint32_t            total_found;    /* unclamped count across full scan */
    uint32_t            err_count;
    uint32_t            warn_count;
    uint32_t            info_count;
    uint32_t            safe_fix_count;
    uint32_t            last_fixed_count;
    uint32_t            scanned_props;
    uint32_t            scanned_platforms;
    uint32_t            scanned_shrines;
    uint32_t            scanned_relics;
    int32_t             selected_idx;   /* index into findings[], or -1 */
    EdDocFilter         filter;
    bool                has_run;
    bool                truncated;
    uint8_t             pad0;
    char                status[ED_DOC_STATUS_CAP];
} EdLevelDoctor;

/* -------------------------------------------------------------------------- */
/* 3. Public API                                                              */
/* -------------------------------------------------------------------------- */

void ed_level_doctor_default_config(EdLevelDoctorConfig *cfg);
void ed_level_doctor_init(EdLevelDoctor *doc);
void ed_level_doctor_clear(EdLevelDoctor *doc);

/* Runs all checks over `scene`, populates `doc->findings` (sorted Err > Warn > Info),
 * and returns `doc->count`. */
uint32_t ed_level_doctor_scan(EdLevelDoctor *doc, const EdLevelDoctorScene *scene);

/* Applies the 1-click fix for `doc->findings[finding_idx]`, re-scans `scene` so
 * indices stay valid, and invokes `scene->on_changed` if mutated. */
bool ed_level_doctor_fix_one(EdLevelDoctor *doc, const EdLevelDoctorScene *scene,
                             uint32_t finding_idx);

/* Applies all findings flagged `safe_fix` across up to 4 scan-and-fix passes
 * (removals executed in descending index order to avoid stale indices).
 * Returns total number of fixes applied. */
uint32_t ed_level_doctor_fix_all_safe(EdLevelDoctor *doc, const EdLevelDoctorScene *scene);

/* Evaluates a single jump-pad against a target platform using both analytical
 * apex `v0_y^2 / (2g)` and a 120 Hz stepped ballistic arc.
 * Returns true if the pad clears `target->top_y + margin_m` AND can reach the
 * target AABB horizontally within `air_speed` + nudge. */
bool ed_level_doctor_check_jumppad(const BowPlatform *pad, const BowPlatform *target,
                                   float gravity, float air_speed, float margin_m,
                                   float *out_apex_y, float *out_req_y,
                                   float *out_horiz_shortfall_m);

/* Returns true when a scan has completed with zero errors and zero warnings. */
bool        ed_level_doctor_is_pass(const EdLevelDoctor *doc);
const char *ed_level_doctor_severity_name(EdDocSeverity sev);
const char *ed_level_doctor_fix_label(EdDocFixKind fix);

/* Draws the compact Level Doctor panel inside `rect`. Returns ED_DOC_ACT_* mask. */
uint32_t ed_level_doctor_draw_panel(EdLevelDoctor *doc, EdRect rect,
                                    const EdLevelDoctorScene *scene);

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* BOW_ED_LEVEL_DOCTOR_H */