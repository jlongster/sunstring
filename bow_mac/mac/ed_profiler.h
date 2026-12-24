#ifndef BOW_ED_PROFILER_H
#define BOW_ED_PROFILER_H

/*
 * bow Wave 9 — Deep GPU/CPU Profiler, SLC Estimator & .gputrace Exporter (`ed_profiler.h`)
 *
 * - 300-frame ring buffer tracking total CPU/GPU/frame ms + up to 12 named pass slices:
 *     P0a Horde, P0b VFX, P1 Shadow, P2 Main 4xMSAA, P3 Splat3D, P4 HalfFX,
 *     P5 Distort, P6 Resolve, P7 Bloom, GTAO/Vol, P8 Composite, UI/HUD.
 * - Live p50 / p95 / p99, 1% low FPS, and frame-drop counts (>8.33 ms, >16.67 ms).
 * - 24 MiB M1 Pro SLC (System Level Cache) residency estimator + VRAM breakdown bars.
 * - NSProcessInfo.processInfo.thermalState badge (Nominal / Fair / Serious / Critical).
 * - Stacked horizontal flamegraph/bar + interactive 300-frame timeline drawn via `ed_ui`.
 * - 1-click MTLCaptureManager `.gputrace` capture to `~/Desktop/sunstring_<ts>.gputrace`
 *   when `MTL_CAPTURE_ENABLED=1` (with clear friendly hint when disabled).
 * - 1-click CSV & JSON export to `~/Desktop/sunstring_prof_<ts>.{csv,json}`.
 * - Pure C23 / ObjC-ARC ABI. Depends only on `ed_ui.h`. Zero 3-lane vectors.
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "ed_ui.h"

#ifdef __cplusplus
extern "C" {
#endif

#define ED_PROF_RING_CAP        300u
#define ED_PROF_MAX_PASSES      12u
#define ED_PROF_MAX_VRAM_CATS   8u
#define ED_PROF_NAME_MAX        24u
#define ED_PROF_PATH_MAX        512u
#define ED_PROF_STATUS_MAX      192u

#define ED_PROF_BUDGET_120_MS   8.33f
#define ED_PROF_BUDGET_60_MS    16.67f
#define ED_PROF_SLC_M1PRO_BYTES (24ull * 1024ull * 1024ull) /* 24 MiB */

typedef enum : uint8_t {
    ED_PROF_PASS_P0A_HORDE    = 0u,
    ED_PROF_PASS_P0B_VFX      = 1u,
    ED_PROF_PASS_P1_SHADOW    = 2u,
    ED_PROF_PASS_P2_MAIN_MSAA = 3u,
    ED_PROF_PASS_P3_SPLAT3D   = 4u,
    ED_PROF_PASS_P4_HALFFX    = 5u,
    ED_PROF_PASS_P5_DISTORT   = 6u,
    ED_PROF_PASS_P6_RESOLVE   = 7u,
    ED_PROF_PASS_P7_BLOOM     = 8u,
    ED_PROF_PASS_GTAO_VOL     = 9u,
    ED_PROF_PASS_P8_COMPOSITE = 10u,
    ED_PROF_PASS_UI_HUD       = 11u
} EdProfPassId;

typedef enum : uint8_t {
    ED_PROF_THERMAL_NOMINAL  = 0u,
    ED_PROF_THERMAL_FAIR     = 1u,
    ED_PROF_THERMAL_SERIOUS  = 2u,
    ED_PROF_THERMAL_CRITICAL = 3u
} EdProfThermal;

typedef enum : uint8_t {
    ED_PROF_SLC_RESIDENT = 0u, /* <= 80% of SLC */
    ED_PROF_SLC_TIGHT    = 1u, /* 80% .. 100% of SLC */
    ED_PROF_SLC_SPILLING = 2u  /* > 100% of SLC */
} EdProfSlcStatus;

typedef enum : uint8_t {
    ED_PROF_TAB_OVERVIEW = 0u,
    ED_PROF_TAB_PASSES   = 1u,
    ED_PROF_TAB_MEMORY   = 2u,
    ED_PROF_TAB_COUNT    = 3u
} EdProfTab;

typedef enum : uint8_t {
    ED_PROF_TL_STACKED = 0u, /* 12-pass stacked vertical bars + CPU line */
    ED_PROF_TL_GPU_CPU = 1u  /* total GPU bar + CPU line */
} EdProfTimelineMode;

typedef enum : uint8_t {
    ED_PROF_SCALE_AUTO = 0u,
    ED_PROF_SCALE_12MS = 1u,
    ED_PROF_SCALE_20MS = 2u,
    ED_PROF_SCALE_33MS = 3u
} EdProfScaleMode;

typedef struct EdProfPassDesc {
    char     name[ED_PROF_NAME_MAX];
    uint32_t color; /* sRGB 0xAARRGGBB */
    bool     enabled;
    uint8_t  pad0, pad1, pad2;
} EdProfPassDesc;

typedef struct EdProfFrame {
    uint64_t frame_idx;
    float    cpu_ms;
    float    gpu_ms;
    float    frame_ms; /* if <= 0 on push, computed as fmaxf(cpu_ms, gpu_ms) */
    float    pass_ms[ED_PROF_MAX_PASSES];
    uint32_t draw_calls;
    uint32_t triangles;
    uint32_t alive_entities;
    uint32_t pad0;
} EdProfFrame;

typedef struct EdProfSeriesStats {
    float avg_ms;
    float min_ms;
    float max_ms;
    float p50_ms;
    float p95_ms;
    float p99_ms;
} EdProfSeriesStats;

typedef struct EdProfStats {
    uint32_t          sample_count;
    uint32_t          drops_120;       /* frames > 8.33 ms in ring */
    uint32_t          drops_60;        /* frames > 16.67 ms in ring */
    float             fps_avg;
    float             fps_p50;
    float             fps_1pct_low;    /* 1000 / mean(slowest 1% frames) */
    EdProfSeriesStats cpu;
    EdProfSeriesStats gpu;
    EdProfSeriesStats frame;
    float             pass_avg_ms[ED_PROF_MAX_PASSES];
    float             pass_p95_ms[ED_PROF_MAX_PASSES];
    float             pass_max_ms[ED_PROF_MAX_PASSES];
    uint64_t          total_frames;
    uint64_t          total_drops_120;
    uint64_t          total_drops_60;
} EdProfStats;

typedef struct EdProfVramCat {
    char     name[ED_PROF_NAME_MAX];
    uint64_t bytes;         /* total resident allocation */
    uint64_t slc_hot_bytes; /* per-frame hot working-set subset competing for SLC */
    uint32_t color;         /* sRGB 0xAARRGGBB */
    uint32_t pad0;
} EdProfVramCat;

typedef struct EdProfMemory {
    EdProfVramCat cats[ED_PROF_MAX_VRAM_CATS];
    uint32_t      cat_count;
    uint32_t      pad0;
    uint64_t      slc_capacity_bytes;           /* defaults to 24 MiB (M1 Pro) */
    uint64_t      slc_working_set_override;     /* 0 = sum of cats[i].slc_hot_bytes */
    uint64_t      memoryless_saved_bytes;       /* TBDR 4xMSAA / scratch depth saved */
    uint64_t      device_allocated_bytes;       /* MTLDevice.currentAllocatedSize */
    uint64_t      device_recommended_max_bytes; /* MTLDevice.recommendedMaxWorkingSetSize */
} EdProfMemory;

typedef struct EdProfSlcEstimate {
    uint64_t        working_set_bytes;
    uint64_t        capacity_bytes;
    uint64_t        spill_bytes;
    uint64_t        total_vram_bytes;
    float           residency_ratio; /* working_set / capacity */
    float           est_hit_rate;    /* [0, 1] estimated SLC hit fraction */
    EdProfSlcStatus status;
    uint8_t         pad0, pad1, pad2;
} EdProfSlcEstimate;

typedef struct EdProfiler {
    /* Ring buffer (head = next write slot, count in [0, ED_PROF_RING_CAP]) */
    EdProfFrame    ring[ED_PROF_RING_CAP];
    uint32_t       head;
    uint32_t       count;
    uint64_t       next_frame_idx;
    uint64_t       total_frames;
    uint64_t       total_drops_120;
    uint64_t       total_drops_60;

    /* Pass metadata */
    EdProfPassDesc passes[ED_PROF_MAX_PASSES];
    uint32_t       pass_count;
    int32_t        isolated_pass; /* -1 = all, 0..11 = highlight single pass */

    /* Cached stats & memory */
    EdProfStats    stats;
    bool           stats_dirty;
    bool           paused;
    EdProfTab      tab;
    EdProfTimelineMode tl_mode;
    EdProfScaleMode    scale_mode;
    EdProfThermal  thermal;
    bool           capture_armed;
    bool           capture_active;
    bool           capture_uses_frame_hooks;
    bool           capture_env_enabled;
    bool           capture_supported;
    uint8_t        status_kind; /* EdToastKind */
    uint16_t       pad_u16;

    int32_t        pinned_slot;  /* -1 = live latest, else chronological index [0, count) */
    int32_t        hovered_slot; /* -1 = none, else chronological index [0, count) */
    int32_t        hovered_pass; /* -1 = none */
    float          thermal_poll_accum_s;
    float          mem_poll_accum_s;
    float          status_timer_s;
    float          scroll_y;

    EdProfMemory   mem;

    /* Unretained __bridge pointers to id<MTLDevice> / id<MTLCommandQueue> (C23-safe ABI) */
    void          *mtl_device_opaque;
    void          *mtl_queue_opaque;

    char           last_capture_path[ED_PROF_PATH_MAX];
    char           last_export_path[ED_PROF_PATH_MAX];
    char           status_msg[ED_PROF_STATUS_MAX];
} EdProfiler;

/* Lifecycle & configuration */
void        ed_profiler_init(EdProfiler *p);
void        ed_profiler_reset(EdProfiler *p);
const char *ed_profiler_default_pass_name(uint32_t idx);
uint32_t    ed_profiler_default_pass_color(uint32_t idx);
void        ed_profiler_set_pass(EdProfiler *p, uint32_t idx, const char *name, uint32_t color_argb);

/* Recording & stats */
void               ed_profiler_push_frame(EdProfiler *p, const EdProfFrame *frame);
void               ed_profiler_push_sample(EdProfiler *p, float cpu_ms, float gpu_ms,
                                           const float *pass_ms, uint32_t pass_count);
const EdProfFrame *ed_profiler_get_frame(const EdProfiler *p, uint32_t chrono_idx);
const EdProfStats *ed_profiler_get_stats(EdProfiler *p);
void               ed_profiler_compute_stats(const EdProfiler *p, EdProfStats *out);

/* Memory & 24 MiB M1 Pro SLC residency estimator */
void              ed_profiler_set_memory(EdProfiler *p, const EdProfMemory *mem);
void              ed_profiler_set_vram_cat(EdProfiler *p, uint32_t idx, const char *name,
                                           uint64_t bytes, uint64_t slc_hot_bytes, uint32_t color_argb);
EdProfSlcEstimate ed_profiler_estimate_slc(const EdProfiler *p);
/* Convenience heuristic for bow's TBDR pipeline (populates `out_mem` if non-NULL, returns hot SLC bytes). */
uint64_t          ed_profiler_estimate_bow_slc(uint32_t draw_w, uint32_t draw_h,
                                               uint32_t alive_horde, uint32_t active_vfx,
                                               bool msaa_memoryless, EdProfMemory *out_mem);

/* Thermal state */
EdProfThermal ed_profiler_poll_thermal(EdProfiler *p);
const char   *ed_profiler_thermal_name(EdProfThermal t);
uint32_t      ed_profiler_thermal_color(EdProfThermal t);

/* .gputrace capture (MTLCaptureManager) */
bool ed_profiler_can_capture(const EdProfiler *p, char *reason_buf, size_t reason_cap);
bool ed_profiler_request_capture(EdProfiler *p);
bool ed_profiler_start_capture_now(EdProfiler *p, const char *path_or_null,
                                   char *out_path, size_t out_cap);
void ed_profiler_stop_capture(EdProfiler *p);
/* Optional frame-boundary hooks: call right before creating & right after committing the frame CB. */
void ed_profiler_frame_begin(EdProfiler *p);
void ed_profiler_frame_end(EdProfiler *p);

/* 1-click CSV / JSON export (NULL path => ~/Desktop/sunstring_prof_<ts>.{csv,json}) */
bool ed_profiler_export_csv(EdProfiler *p, const char *path_or_null,
                            char *out_path, size_t out_cap);
bool ed_profiler_export_json(EdProfiler *p, const char *path_or_null,
                             char *out_path, size_t out_cap);

/* Immediate-mode `ed_ui` rendering inside `r` (logical pt, top-left origin) */
void ed_profiler_draw(EdProfiler *p, EdRect r);
void ed_profiler_draw_thermal_badge(EdRect r, EdProfThermal t);

#ifdef __OBJC__
@protocol MTLDevice, MTLCommandQueue;
/* Binds unretained Metal device and optional command queue for .gputrace & VRAM polling.
 * Pass (nil, nil) before releasing the device/queue. */
void ed_profiler_set_metal_target(EdProfiler *p, id<MTLDevice> dev, id<MTLCommandQueue> queue);
#endif

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* BOW_ED_PROFILER_H */
