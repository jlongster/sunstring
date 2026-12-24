#ifndef BOW_SHADER_PIPELINE_H
#define BOW_SHADER_PIPELINE_H

/*
 * ShaderForge — Runtime Metal 3.2 Shader & PSO Manager (C23 / ObjC ARC)
 *
 * Responsibilities:
 *   1. Loads .metallib archives (via NSData -> dispatch_data_t ->
 *      newLibraryWithData:, avoiding newLibraryWithURL: caching) and
 *      shaders.manifest.json (via NSJSONSerialization).
 *   2. Per-library MTLBinaryArchive disk cache under
 *      ~/Library/Caches/bow/shaders/ keyed by
 *      (lib_name, device.registryID, macOS buildVersion, lib_hash),
 *      with corruption-safe load, atomic .tmp -> rename() save, and
 *      LRU / size-cap pruning (default 256 MiB).
 *   3. Collision-free PSO variant cache with typed SpConstVal
 *      (bool / u32 / i32 / f32) -> MTLFunctionConstantValues (no silent
 *      unspecialized fallback).
 *   4. Bounded, priority-ordered async background PSO pre-warming
 *      (sp_prewarm_render / sp_prewarm_compute / sp_wait_prewarm) plus
 *      optional reflection validation (MTLPipelineOptionBindingInfo |
 *      MTLPipelineOptionBufferTypeInfo) and compute occupancy reporting.
 *   5. Live shader hot-reload (sp_poll_reload(sp, now_s)): throttled
 *      stat() polling (~250 ms), 150 ms debounce, ABI-header lock,
 *      background NSTask (`python3 tools/shader_build.py --single <lib>`),
 *      off-thread all-or-nothing PSO rebuild, atomic frame-boundary swap,
 *      4-frame retirement ring (safe for 3 in-flight command buffers),
 *      and last-good retention with sp_last_error() on failure.
 *   6. Runtime telemetry via sp_get_stats().
 *
 * Links only Foundation and Metal. Pure C23 translation units may include
 * this header safely; Metal/Foundation-typed APIs are guarded by __OBJC__.
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __OBJC__
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#endif

#ifdef __cplusplus
extern "C" {
#endif

typedef uint32_t SpPsoHandle;

enum {
    SP_INVALID_HANDLE   = 0u,
    SP_MAX_CONSTS       = 16u,
    SP_FRAMES_IN_FLIGHT = 3u,
    SP_RETIRE_FRAMES    = 4u,
    SP_MAX_ERROR_BYTES  = 16384u,
};

typedef enum : uint32_t {
    SP_CONST_BOOL = 0u,
    SP_CONST_U32  = 1u,
    SP_CONST_I32  = 2u,
    SP_CONST_F32  = 3u,
} SpConstType;

typedef struct SpConstVal {
    uint32_t    index;
    SpConstType type;
    union {
        bool     b;
        uint32_t u32;
        int32_t  i32;
        float    f32;
    } val;
} SpConstVal;

typedef SpConstVal SpFuncConst;

static inline SpConstVal sp_const_bool(uint32_t index, bool v) {
    return (SpConstVal){ .index = index, .type = SP_CONST_BOOL, .val = { .b = v } };
}
static inline SpConstVal sp_const_u32(uint32_t index, uint32_t v) {
    return (SpConstVal){ .index = index, .type = SP_CONST_U32, .val = { .u32 = v } };
}
static inline SpConstVal sp_const_i32(uint32_t index, int32_t v) {
    return (SpConstVal){ .index = index, .type = SP_CONST_I32, .val = { .i32 = v } };
}
static inline SpConstVal sp_const_f32(uint32_t index, float v) {
    return (SpConstVal){ .index = index, .type = SP_CONST_F32, .val = { .f32 = v } };
}

typedef enum : uint32_t {
    SP_PRIO_BOOT        = 0u, /* P0: blocking parallel wait at startup */
    SP_PRIO_VISIBLE     = 1u, /* P1: async, uses fallback until ready  */
    SP_PRIO_OPTIONAL    = 2u, /* P2: async, skippable if no fallback   */
    SP_PRIO_SPECULATIVE = 3u, /* P3: lowest-priority background warm   */
    SP_PRIO_COUNT       = 4u,
} SpPriority;

typedef struct SpConfig {
    const char *root_dir;           /* bow/ root (contains shaders/, tools/, build/) */
    const char *manifest_path;      /* NULL => "<root_dir>/build/shaders.manifest.json" */
    const char *cache_dir;          /* NULL => "~/Library/Caches/bow/shaders" */
    const char *python_bin;         /* NULL => "python3" */
    size_t      archive_max_bytes;  /* 0 => 256 MiB */
    uint32_t    archive_keep_n;     /* 0 => 2 newest archives per library */
    uint32_t    boot_max_inflight;  /* 0 => 6 (QOS_CLASS_USER_INITIATED) */
    uint32_t    live_max_inflight;  /* 0 => 2 (QOS_CLASS_UTILITY) */
    uint32_t    poll_interval_ms;   /* 0 => 250 ms */
    uint32_t    debounce_ms;        /* 0 => 150 ms */
    bool        enable_archive;     /* enable MTLBinaryArchive disk cache */
    bool        strict_archive;     /* keep FailOnBinaryArchiveMiss armed (fail on miss) */
    bool        validateReflection; /* validate bindings, 3-lane structs, FCs, & log occupancy */
    bool        enable_hot_reload;  /* poll tracked .metal/.h files in sp_poll_reload */
    bool        log_telemetry;      /* log compute maxT / tew / staticTGMem even without reflection */
} SpConfig;

typedef struct SpStats {
    uint32_t pso_count;
    uint32_t archive_hits;
    uint32_t archive_misses;
    uint32_t async_pending;
    uint32_t async_failed;
    uint32_t reload_count;
    uint32_t reload_gen;
    uint32_t reload_errors;
    uint32_t reflection_failures;
    uint32_t tg_mem_warnings; /* compute PSOs with staticThreadgroupMemoryLength > 16384 */
    double   last_compile_ms; /* wall-clock ms of most recent PSO compile or reload build */
} SpStats;

typedef struct ShaderPipeline ShaderPipeline;

/* Returns recommended defaults (256 MiB archive, 250 ms poll, 150 ms debounce). */
SpConfig    sp_default_config(void);

/* Pure-C lifecycle, pre-warm wait, archive flush, reload tick, and telemetry. */
void        sp_destroy(ShaderPipeline *sp);
bool        sp_wait_prewarm(ShaderPipeline *sp);
bool        sp_wait_prewarm_priority(ShaderPipeline *sp, SpPriority max_prio);
void        sp_flush_archives(ShaderPipeline *sp, bool sync);

/*
 * Frame-boundary tick (call once/frame AFTER the in-flight semaphore wait and
 * BEFORE creating the frame's MTLCommandBuffer).
 *   - Drains the 4-frame-old retirement slot asynchronously.
 *   - Commits completed async pre-warm PSOs and completed hot-reload batches
 *     (all-or-nothing; retains replaced PSOs/libraries for 4 frames).
 *   - Polls tracked .metal/.h mtimes every poll_interval_ms, debounces for
 *     debounce_ms, and spawns `python3 tools/shader_build.py --single <lib>`.
 *   - Returns the monotonically increasing reload_gen.
 */
uint32_t    sp_poll_reload(ShaderPipeline *sp, double now_s);

/* Enables/disables live file-mtime hot-reload polling (no-op if tools/shader_build.py is absent). */
void        sp_set_hot_reload(ShaderPipeline *sp, bool enabled);

/* Forces an immediate background reload of `lib_or_null` (or all loaded libs if NULL). */
void        sp_trigger_reload(ShaderPipeline *sp, const char *lib_or_null);

/* Returns "" when clean; cleared on next successful reload. Valid until next sp_* call. */
const char *sp_last_error(const ShaderPipeline *sp);

/* Returns a thread-safe snapshot of pipeline counters and last compile time. */
SpStats     sp_get_stats(const ShaderPipeline *sp);

#ifdef __OBJC__

typedef struct SpSlotSpec {
    uint32_t       index;
    MTLBindingType type;      /* Buffer, Texture, Sampler */
    uint32_t       elem_size; /* 0 = skip; buffers require bufferDataSize == elem_size */
    uint32_t       min_align; /* 0 = skip; fails if reflected bufferAlignment > min_align */
    MTLTextureType tex_type;  /* checked when type == MTLBindingTypeTexture */
    bool           is_depth;  /* checked when type == MTLBindingTypeTexture */
    bool           optional;  /* true => ignore if stripped / absent in reflection */
} SpSlotSpec;

typedef struct SpRenderDesc {
    const char                  *label;
    const char                  *lib;
    const char                  *vs;
    const char                  *fs;            /* nullable (depth-only pass) */
    MTLRenderPipelineDescriptor *desc;          /* copied; vertex/fragmentFunction overwritten */
    const SpConstVal            *consts;
    uint32_t                     const_count;
    SpPsoHandle                  fallback;      /* SP_INVALID_HANDLE if none */
    SpPriority                   priority;
    const SpSlotSpec            *vs_specs;
    uint32_t                     vs_spec_count;
    const SpSlotSpec            *fs_specs;
    uint32_t                     fs_spec_count;
} SpRenderDesc;

typedef struct SpComputeDesc {
    const char                   *label;
    const char                   *lib;
    const char                   *fn;
    MTLComputePipelineDescriptor *desc;         /* nullable => fresh descriptor created */
    const SpConstVal             *consts;
    uint32_t                      const_count;
    uint32_t                      min_tg_size;  /* 0 = unchecked; fails if maxT < min_tg_size */
    bool                          tg_multiple_of_simd;
    bool                          optional;     /* true => missing entry point is non-fatal */
    SpPriority                    priority;
    const SpSlotSpec             *specs;
    uint32_t                      spec_count;
} SpComputeDesc;

/*
 * Creates the manager and loads shaders.manifest.json + all listed .metallibs.
 * Pass cfg == NULL to use sp_default_config() with root_dir = ".".
 */
ShaderPipeline *sp_create(id<MTLDevice> device,
                          const SpConfig *cfg,
                          NSError * __autoreleasing *err);

/*
 * Loads or registers a standalone .metallib (useful for tests or extra libs
 * outside the manifest). `hash_or_null` is used for the binary archive key;
 * if NULL, a deterministic content hash of the file bytes is computed.
 */
bool sp_load_library(ShaderPipeline *sp,
                     const char *name,
                     const char *path,
                     const char *hash_or_null,
                     NSError * __autoreleasing *err);

/*
 * Registers a render or compute PSO, deduplicated by canonical variant key:
 *   render : (lib, vs, fs, sorted consts, formats, sampleCount, blend, writeMask, ...)
 *   compute: (lib, fn, sorted consts, tg flags)
 * Returns SP_INVALID_HANDLE on invalid arguments or synchronous compile failure.
 */
SpPsoHandle sp_register_render(ShaderPipeline *sp, const SpRenderDesc *d, bool async);
SpPsoHandle sp_register_compute(ShaderPipeline *sp, const SpComputeDesc *d, bool async);

/* Async background pre-warming conveniences (equivalent to sp_register_*(..., true)). */
SpPsoHandle sp_prewarm_render(ShaderPipeline *sp, const SpRenderDesc *d);
SpPsoHandle sp_prewarm_compute(ShaderPipeline *sp, const SpComputeDesc *d);

/* Render-thread zero-lock lookups (returns active ?: fallback; nil if unready/optional). */
id<MTLRenderPipelineState>  sp_get_render(const ShaderPipeline *sp, SpPsoHandle h);
id<MTLComputePipelineState> sp_get_compute(const ShaderPipeline *sp, SpPsoHandle h);
id<MTLLibrary>              sp_get_library(const ShaderPipeline *sp, const char *lib);

#endif /* __OBJC__ */

#ifdef __cplusplus
}
#endif

#endif /* BOW_SHADER_PIPELINE_H */