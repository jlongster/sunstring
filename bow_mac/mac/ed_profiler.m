/*
 * bow Wave 9 — Deep GPU/CPU Profiler, SLC Estimator & .gputrace Exporter (`ed_profiler.m`)
 */

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "ed_profiler.h"

/* -------------------------------------------------------------------------- */
/* 1. Default Pass & VRAM Palettes (sRGB 0xAARRGGBB)                          */
/* -------------------------------------------------------------------------- */

static const char *const kDefaultPassNames[ED_PROF_MAX_PASSES] = {
    "P0a Horde",
    "P0b VFX",
    "P1 Shadow",
    "P2 Main 4xMSAA",
    "P3 Splat3D",
    "P4 HalfFX",
    "P5 Distort",
    "P6 Resolve",
    "P7 Bloom",
    "GTAO/Vol",
    "P8 Composite",
    "UI/HUD"
};

static const uint32_t kDefaultPassColors[ED_PROF_MAX_PASSES] = {
    0xFF38BDF8u, /* P0a Horde       — sky cyan */
    0xFF22D3EEu, /* P0b VFX         — bright aqua */
    0xFF6366F1u, /* P1 Shadow       — indigo */
    0xFFF0B24Cu, /* P2 Main 4xMSAA  — golden hour */
    0xFFFB7185u, /* P3 Splat3D      — coral rose */
    0xFFA78BFAu, /* P4 HalfFX       — lavender */
    0xFFE879F9u, /* P5 Distort      — magenta */
    0xFF34D399u, /* P6 Resolve      — emerald */
    0xFFFBBF24u, /* P7 Bloom        — amber */
    0xFF60A5FAu, /* GTAO/Vol        — cornflower */
    0xFFFB923Cu, /* P8 Composite    — warm orange */
    0xFF94A3B8u  /* UI/HUD          — cool slate */
};

static const char *const kDefaultVramNames[ED_PROF_MAX_VRAM_CATS] = {
    "Render Targets",
    "Horde SoA/BAT",
    "VFX & Splats",
    "Shadow & GTAO",
    "Textures / PBR",
    "Meshes & BVH",
    "UI & Atlases",
    "Scratch / Other"
};

static const uint32_t kDefaultVramColors[ED_PROF_MAX_VRAM_CATS] = {
    0xFFF0B24Cu,
    0xFF38BDF8u,
    0xFF22D3EEu,
    0xFF6366F1u,
    0xFF34D399u,
    0xFFA78BFAu,
    0xFF94A3B8u,
    0xFFFB923Cu
};

/* -------------------------------------------------------------------------- */
/* 2. Small Scalar & Formatting Helpers                                       */
/* -------------------------------------------------------------------------- */

static inline float prof_clampf(float v, float lo, float hi) {
    return v < lo ? lo : (v > hi ? hi : v);
}

static inline float prof_sanitize_ms(float v) {
    if (!isfinite(v) || v < 0.0f) return 0.0f;
    return v > 60000.0f ? 60000.0f : v;
}

static void prof_copy_str(char *dst, size_t cap, const char *src) {
    if (!dst || cap == 0u) return;
    if (!src) { dst[0] = '\0'; return; }
    size_t n = strlen(src);
    if (n >= cap) n = cap - 1u;
    memcpy(dst, src, n);
    dst[n] = '\0';
}

static void prof_set_status(EdProfiler *p, EdToastKind kind, const char *fmt, ...)
    __attribute__((format(printf, 3, 4)));

static void prof_set_status(EdProfiler *p, EdToastKind kind, const char *fmt, ...) {
    if (!p) return;
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(p->status_msg, sizeof(p->status_msg), fmt, ap);
    va_end(ap);
    p->status_kind = (uint8_t)kind;
    p->status_timer_s = 6.0f;
}

static int prof_cmp_f32(const void *a, const void *b) {
    float fa = *(const float *)a;
    float fb = *(const float *)b;
    return (fa < fb) ? -1 : ((fa > fb) ? 1 : 0);
}

static float prof_percentile_sorted(const float *sorted, uint32_t n, float q01) {
    if (n == 0u) return 0.0f;
    if (n == 1u) return sorted[0];
    float pos = prof_clampf(q01, 0.0f, 1.0f) * (float)(n - 1u);
    uint32_t lo = (uint32_t)floorf(pos);
    uint32_t hi = lo + 1u < n ? lo + 1u : lo;
    float frac = pos - (float)lo;
    return sorted[lo] + (sorted[hi] - sorted[lo]) * frac;
}

static void prof_compute_series(const float *raw, uint32_t n, float *scratch,
                                EdProfSeriesStats *out) {
    memset(out, 0, sizeof(*out));
    if (n == 0u) return;
    double sum = 0.0;
    for (uint32_t i = 0u; i < n; ++i) {
        float v = prof_sanitize_ms(raw[i]);
        scratch[i] = v;
        sum += (double)v;
    }
    qsort(scratch, (size_t)n, sizeof(float), prof_cmp_f32);
    out->avg_ms = (float)(sum / (double)n);
    out->min_ms = scratch[0];
    out->max_ms = scratch[n - 1u];
    out->p50_ms = prof_percentile_sorted(scratch, n, 0.50f);
    out->p95_ms = prof_percentile_sorted(scratch, n, 0.95f);
    out->p99_ms = prof_percentile_sorted(scratch, n, 0.99f);
}

static void prof_fmt_bytes(uint64_t bytes, char *buf, size_t cap) {
    double b = (double)bytes;
    if (bytes >= 1024ull * 1024ull * 1024ull) {
        snprintf(buf, cap, "%.2f GiB", b / (1024.0 * 1024.0 * 1024.0));
    } else if (bytes >= 1024ull * 1024ull) {
        snprintf(buf, cap, "%.1f MiB", b / (1024.0 * 1024.0));
    } else if (bytes >= 1024ull) {
        snprintf(buf, cap, "%.0f KiB", b / 1024.0);
    } else {
        snprintf(buf, cap, "%llu B", (unsigned long long)bytes);
    }
}

static void prof_make_timestamp(char *buf, size_t cap) {
    time_t now = time(NULL);
    struct tm lt;
    if (localtime_r(&now, &lt) != NULL) {
        strftime(buf, cap, "%Y%m%d_%H%M%S", &lt);
    } else {
        snprintf(buf, cap, "%llu", (unsigned long long)now);
    }
}

static NSString *prof_make_desktop_path(const char *prefix, const char *ext, bool ensure_unique) {
    char ts[32];
    prof_make_timestamp(ts, sizeof(ts));
    NSString *desktop = [NSHomeDirectory() stringByAppendingPathComponent:@"Desktop"];
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL is_dir = NO;
    if (![fm fileExistsAtPath:desktop isDirectory:&is_dir] || !is_dir) {
        desktop = NSTemporaryDirectory();
    }
    NSString *base = [NSString stringWithFormat:@"%s_%s.%s", prefix, ts, ext];
    NSString *path = [desktop stringByAppendingPathComponent:base];
    if (ensure_unique && [fm fileExistsAtPath:path]) {
        for (int i = 1; i < 1000; ++i) {
            NSString *alt = [NSString stringWithFormat:@"%s_%s_%d.%s", prefix, ts, i, ext];
            NSString *cand = [desktop stringByAppendingPathComponent:alt];
            if (![fm fileExistsAtPath:cand]) {
                path = cand;
                break;
            }
        }
    }
    return path;
}

static void prof_refresh_capture_caps(EdProfiler *p) {
    if (!p) return;
    const char *env = getenv("MTL_CAPTURE_ENABLED");
    p->capture_env_enabled = (env != NULL && env[0] != '\0' && strcmp(env, "0") != 0);
    @autoreleasepool {
        MTLCaptureManager *mgr = [MTLCaptureManager sharedCaptureManager];
        p->capture_supported = (mgr != nil) &&
                               [mgr supportsDestination:MTLCaptureDestinationGPUTraceDocument];
    }
}

static void prof_poll_device_memory(EdProfiler *p) {
    if (!p || !p->mtl_device_opaque) return;
    @autoreleasepool {
        id<MTLDevice> dev = (__bridge id<MTLDevice>)p->mtl_device_opaque;
        if (dev != nil) {
            p->mem.device_allocated_bytes = (uint64_t)dev.currentAllocatedSize;
            p->mem.device_recommended_max_bytes = (uint64_t)dev.recommendedMaxWorkingSetSize;
        }
    }
}

static void prof_json_escape(FILE *fp, const char *s) {
    fputc('"', fp);
    if (s) {
        for (const unsigned char *c = (const unsigned char *)s; *c; ++c) {
            switch (*c) {
                case '"':  fputs("\\\"", fp); break;
                case '\\': fputs("\\\\", fp); break;
                case '\b': fputs("\\b", fp);  break;
                case '\f': fputs("\\f", fp);  break;
                case '\n': fputs("\\n", fp);  break;
                case '\r': fputs("\\r", fp);  break;
                case '\t': fputs("\\t", fp);  break;
                default:
                    if (*c < 0x20u) fprintf(fp, "\\u%04x", (unsigned)*c);
                    else fputc((int)*c, fp);
                    break;
            }
        }
    }
    fputc('"', fp);
}

static void prof_csv_field(FILE *fp, const char *s) {
    bool quote = false;
    if (s) {
        for (const char *c = s; *c; ++c) {
            if (*c == ',' || *c == '"' || *c == '\n' || *c == '\r') { quote = true; break; }
        }
    }
    if (!quote) {
        if (s) fputs(s, fp);
        return;
    }
    fputc('"', fp);
    for (const char *c = s; *c; ++c) {
        if (*c == '"') fputc('"', fp);
        fputc(*c, fp);
    }
    fputc('"', fp);
}

/* -------------------------------------------------------------------------- */
/* 3. Lifecycle, Recording & Statistics                                       */
/* -------------------------------------------------------------------------- */

const char *ed_profiler_default_pass_name(uint32_t idx) {
    return idx < ED_PROF_MAX_PASSES ? kDefaultPassNames[idx] : "Pass";
}

uint32_t ed_profiler_default_pass_color(uint32_t idx) {
    return idx < ED_PROF_MAX_PASSES ? kDefaultPassColors[idx] : ED_COL_ACCENT;
}

void ed_profiler_init(EdProfiler *p) {
    if (!p) return;
    memset(p, 0, sizeof(*p));
    p->pass_count    = ED_PROF_MAX_PASSES;
    p->isolated_pass = -1;
    p->pinned_slot   = -1;
    p->hovered_slot  = -1;
    p->hovered_pass  = -1;
    p->tab           = ED_PROF_TAB_OVERVIEW;
    p->tl_mode       = ED_PROF_TL_STACKED;
    p->scale_mode    = ED_PROF_SCALE_AUTO;
    p->stats_dirty   = true;

    for (uint32_t i = 0u; i < ED_PROF_MAX_PASSES; ++i) {
        prof_copy_str(p->passes[i].name, sizeof(p->passes[i].name), kDefaultPassNames[i]);
        p->passes[i].color = kDefaultPassColors[i];
        p->passes[i].enabled = true;
    }

    p->mem.cat_count = ED_PROF_MAX_VRAM_CATS;
    p->mem.slc_capacity_bytes = ED_PROF_SLC_M1PRO_BYTES;
    for (uint32_t i = 0u; i < ED_PROF_MAX_VRAM_CATS; ++i) {
        prof_copy_str(p->mem.cats[i].name, sizeof(p->mem.cats[i].name), kDefaultVramNames[i]);
        p->mem.cats[i].color = kDefaultVramColors[i];
    }

    prof_refresh_capture_caps(p);
    ed_profiler_poll_thermal(p);
}

void ed_profiler_reset(EdProfiler *p) {
    if (!p) return;
    memset(p->ring, 0, sizeof(p->ring));
    memset(&p->stats, 0, sizeof(p->stats));
    p->head            = 0u;
    p->count           = 0u;
    p->next_frame_idx  = 0u;
    p->total_frames    = 0u;
    p->total_drops_120 = 0u;
    p->total_drops_60  = 0u;
    p->pinned_slot     = -1;
    p->hovered_slot    = -1;
    p->stats_dirty     = true;
}

void ed_profiler_set_pass(EdProfiler *p, uint32_t idx, const char *name, uint32_t color_argb) {
    if (!p || idx >= ED_PROF_MAX_PASSES) return;
    if (name && name[0] != '\0') {
        prof_copy_str(p->passes[idx].name, sizeof(p->passes[idx].name), name);
    }
    if (color_argb != 0u) {
        p->passes[idx].color = color_argb;
    }
    p->passes[idx].enabled = true;
    if (idx + 1u > p->pass_count) p->pass_count = idx + 1u;
}

void ed_profiler_push_frame(EdProfiler *p, const EdProfFrame *frame) {
    if (!p || !frame) return;

    /* If a capture was started without frame_begin/frame_end hooks, stop after 1 frame. */
    if (p->capture_active && !p->capture_uses_frame_hooks) {
        ed_profiler_stop_capture(p);
    }

    if (p->paused) return;

    EdProfFrame f = *frame;
    f.cpu_ms = prof_sanitize_ms(f.cpu_ms);
    f.gpu_ms = prof_sanitize_ms(f.gpu_ms);
    float pass_sum = 0.0f;
    for (uint32_t i = 0u; i < ED_PROF_MAX_PASSES; ++i) {
        f.pass_ms[i] = prof_sanitize_ms(f.pass_ms[i]);
        pass_sum += f.pass_ms[i];
    }
    if (f.gpu_ms <= 0.0f && pass_sum > 0.0f) {
        f.gpu_ms = pass_sum;
    }
    f.frame_ms = prof_sanitize_ms(f.frame_ms);
    if (f.frame_ms <= 0.0f) {
        f.frame_ms = fmaxf(f.cpu_ms, f.gpu_ms);
    }
    if (f.frame_idx == 0u && p->total_frames > 0u) {
        f.frame_idx = p->next_frame_idx;
    }
    p->next_frame_idx = f.frame_idx + 1u;

    p->ring[p->head] = f;
    p->head = (p->head + 1u) % ED_PROF_RING_CAP;
    if (p->count < ED_PROF_RING_CAP) {
        p->count++;
    } else if (p->pinned_slot > 0) {
        p->pinned_slot--;
    } else if (p->pinned_slot == 0) {
        p->pinned_slot = -1;
    }

    p->total_frames++;
    if (f.frame_ms > ED_PROF_BUDGET_120_MS) p->total_drops_120++;
    if (f.frame_ms > ED_PROF_BUDGET_60_MS)  p->total_drops_60++;
    p->stats_dirty = true;
}

void ed_profiler_push_sample(EdProfiler *p, float cpu_ms, float gpu_ms,
                             const float *pass_ms, uint32_t pass_count) {
    if (!p) return;
    EdProfFrame f;
    memset(&f, 0, sizeof(f));
    f.frame_idx = p->next_frame_idx;
    f.cpu_ms = cpu_ms;
    f.gpu_ms = gpu_ms;
    if (pass_ms) {
        uint32_t n = pass_count < ED_PROF_MAX_PASSES ? pass_count : ED_PROF_MAX_PASSES;
        for (uint32_t i = 0u; i < n; ++i) f.pass_ms[i] = pass_ms[i];
    }
    ed_profiler_push_frame(p, &f);
}

const EdProfFrame *ed_profiler_get_frame(const EdProfiler *p, uint32_t chrono_idx) {
    if (!p || chrono_idx >= p->count) return NULL;
    uint32_t start = (p->count < ED_PROF_RING_CAP) ? 0u : p->head;
    uint32_t slot = (start + chrono_idx) % ED_PROF_RING_CAP;
    return &p->ring[slot];
}

void ed_profiler_compute_stats(const EdProfiler *p, EdProfStats *out) {
    if (!out) return;
    memset(out, 0, sizeof(*out));
    if (!p) return;

    out->total_frames    = p->total_frames;
    out->total_drops_120 = p->total_drops_120;
    out->total_drops_60  = p->total_drops_60;
    uint32_t n = p->count;
    out->sample_count = n;
    if (n == 0u) return;

    float cpu_buf[ED_PROF_RING_CAP];
    float gpu_buf[ED_PROF_RING_CAP];
    float frm_buf[ED_PROF_RING_CAP];
    float scratch[ED_PROF_RING_CAP];

    for (uint32_t i = 0u; i < n; ++i) {
        const EdProfFrame *f = ed_profiler_get_frame(p, i);
        cpu_buf[i] = f->cpu_ms;
        gpu_buf[i] = f->gpu_ms;
        frm_buf[i] = f->frame_ms;
        if (f->frame_ms > ED_PROF_BUDGET_120_MS) out->drops_120++;
        if (f->frame_ms > ED_PROF_BUDGET_60_MS)  out->drops_60++;
    }

    prof_compute_series(cpu_buf, n, scratch, &out->cpu);
    prof_compute_series(gpu_buf, n, scratch, &out->gpu);
    prof_compute_series(frm_buf, n, scratch, &out->frame);

    /* `scratch` now holds sorted frame_ms ascending. Compute 1% low FPS from slowest 1%. */
    uint32_t k = (uint32_t)ceilf((float)n * 0.01f);
    if (k < 1u) k = 1u;
    if (k > n)  k = n;
    double slow_sum = 0.0;
    for (uint32_t i = n - k; i < n; ++i) slow_sum += (double)scratch[i];
    float slow_avg = (float)(slow_sum / (double)k);

    out->fps_avg      = out->frame.avg_ms > 1e-4f ? (1000.0f / out->frame.avg_ms) : 0.0f;
    out->fps_p50      = out->frame.p50_ms > 1e-4f ? (1000.0f / out->frame.p50_ms) : 0.0f;
    out->fps_1pct_low = slow_avg          > 1e-4f ? (1000.0f / slow_avg)          : 0.0f;

    uint32_t pc = p->pass_count < ED_PROF_MAX_PASSES ? p->pass_count : ED_PROF_MAX_PASSES;
    for (uint32_t pi = 0u; pi < pc; ++pi) {
        double sum = 0.0;
        for (uint32_t i = 0u; i < n; ++i) {
            float v = ed_profiler_get_frame(p, i)->pass_ms[pi];
            scratch[i] = v;
            sum += (double)v;
        }
        qsort(scratch, (size_t)n, sizeof(float), prof_cmp_f32);
        out->pass_avg_ms[pi] = (float)(sum / (double)n);
        out->pass_p95_ms[pi] = prof_percentile_sorted(scratch, n, 0.95f);
        out->pass_max_ms[pi] = scratch[n - 1u];
    }
}

const EdProfStats *ed_profiler_get_stats(EdProfiler *p) {
    if (!p) return NULL;
    if (p->stats_dirty) {
        ed_profiler_compute_stats(p, &p->stats);
        p->stats_dirty = false;
    }
    return &p->stats;
}

/* -------------------------------------------------------------------------- */
/* 4. Memory, 24 MiB M1 Pro SLC Estimator & Thermal State                     */
/* -------------------------------------------------------------------------- */

void ed_profiler_set_memory(EdProfiler *p, const EdProfMemory *mem) {
    if (!p || !mem) return;
    p->mem = *mem;
    if (p->mem.cat_count > ED_PROF_MAX_VRAM_CATS) {
        p->mem.cat_count = ED_PROF_MAX_VRAM_CATS;
    }
    if (p->mem.slc_capacity_bytes == 0u) {
        p->mem.slc_capacity_bytes = ED_PROF_SLC_M1PRO_BYTES;
    }
}

void ed_profiler_set_vram_cat(EdProfiler *p, uint32_t idx, const char *name,
                              uint64_t bytes, uint64_t slc_hot_bytes, uint32_t color_argb) {
    if (!p || idx >= ED_PROF_MAX_VRAM_CATS) return;
    if (name && name[0] != '\0') {
        prof_copy_str(p->mem.cats[idx].name, sizeof(p->mem.cats[idx].name), name);
    }
    p->mem.cats[idx].bytes = bytes;
    p->mem.cats[idx].slc_hot_bytes = slc_hot_bytes;
    if (color_argb != 0u) p->mem.cats[idx].color = color_argb;
    if (idx + 1u > p->mem.cat_count) p->mem.cat_count = idx + 1u;
}

EdProfSlcEstimate ed_profiler_estimate_slc(const EdProfiler *p) {
    EdProfSlcEstimate e;
    memset(&e, 0, sizeof(e));
    e.capacity_bytes = ED_PROF_SLC_M1PRO_BYTES;
    if (!p) return e;

    uint64_t cap = p->mem.slc_capacity_bytes > 0u ? p->mem.slc_capacity_bytes : ED_PROF_SLC_M1PRO_BYTES;
    uint64_t hot_sum = 0u;
    uint64_t vram_sum = 0u;
    uint32_t n = p->mem.cat_count < ED_PROF_MAX_VRAM_CATS ? p->mem.cat_count : ED_PROF_MAX_VRAM_CATS;
    for (uint32_t i = 0u; i < n; ++i) {
        vram_sum += p->mem.cats[i].bytes;
        hot_sum  += p->mem.cats[i].slc_hot_bytes;
    }
    uint64_t ws = p->mem.slc_working_set_override > 0u ? p->mem.slc_working_set_override : hot_sum;

    e.working_set_bytes = ws;
    e.capacity_bytes    = cap;
    e.total_vram_bytes  = vram_sum > p->mem.device_allocated_bytes ? vram_sum : p->mem.device_allocated_bytes;
    e.spill_bytes       = ws > cap ? (ws - cap) : 0u;
    e.residency_ratio   = (float)((double)ws / (double)cap);

    if (e.residency_ratio <= 0.80f) {
        e.status = ED_PROF_SLC_RESIDENT;
        e.est_hit_rate = 1.0f - 0.03f * (e.residency_ratio / 0.80f);
    } else if (e.residency_ratio <= 1.00f) {
        e.status = ED_PROF_SLC_TIGHT;
        float t = (e.residency_ratio - 0.80f) / 0.20f;
        e.est_hit_rate = 0.97f - 0.09f * t; /* mild set-associative conflict near 100% */
    } else {
        e.status = ED_PROF_SLC_SPILLING;
        e.est_hit_rate = prof_clampf(0.88f / e.residency_ratio, 0.05f, 0.88f);
    }
    if (ws == 0u) e.est_hit_rate = 1.0f;
    return e;
}

uint64_t ed_profiler_estimate_bow_slc(uint32_t draw_w, uint32_t draw_h,
                                      uint32_t alive_horde, uint32_t active_vfx,
                                      bool msaa_memoryless, EdProfMemory *out_mem) {
    uint64_t px = (uint64_t)draw_w * (uint64_t)draw_h;
    uint64_t half_px = (uint64_t)((draw_w + 1u) / 2u) * (uint64_t)((draw_h + 1u) / 2u);

    /* Resolved RGBA16F HDR (8 B) + Depth32F (4 B) + HalfFX/Bloom/Distort (~12 B @ half-res) */
    uint64_t rt_resolved = px * 12ull + half_px * 12ull;
    /* 4xMSAA RGBA16F + Depth32F + P8 scratch Depth32F */
    uint64_t msaa_bytes  = px * (4ull * 12ull + 4ull);
    uint64_t rt_hot      = rt_resolved + (msaa_memoryless ? 0ull : msaa_bytes);
    /* Lossless Apple GPU framebuffer compression typically keeps ~65% effective SLC footprint */
    uint64_t rt_slc      = (rt_hot * 65ull) / 100ull;

    /* 64 B SoA + ~16 B indirect/sort per alive creature + ~1.5 MiB hot BAT palette */
    uint64_t horde_hot   = (uint64_t)alive_horde * 80ull + (1536ull * 1024ull);
    uint64_t vfx_hot     = (uint64_t)active_vfx * 48ull + (512ull * 1024ull);
    /* Shadow map (2048^2 D32F compressed) + half-res GTAO/Vol */
    uint64_t shadow_tot  = 2048ull * 2048ull * 4ull + half_px * 8ull;
    uint64_t shadow_hot  = (shadow_tot * 50ull) / 100ull;
    uint64_t ui_hot      = 1024ull * 1024ull + 512ull * 1024ull; /* R8 atlas + prim ring */

    if (out_mem) {
        memset(out_mem, 0, sizeof(*out_mem));
        out_mem->cat_count = ED_PROF_MAX_VRAM_CATS;
        out_mem->slc_capacity_bytes = ED_PROF_SLC_M1PRO_BYTES;
        out_mem->memoryless_saved_bytes = msaa_memoryless ? msaa_bytes : 0ull;
        for (uint32_t i = 0u; i < ED_PROF_MAX_VRAM_CATS; ++i) {
            prof_copy_str(out_mem->cats[i].name, sizeof(out_mem->cats[i].name), kDefaultVramNames[i]);
            out_mem->cats[i].color = kDefaultVramColors[i];
        }
        out_mem->cats[0].bytes = rt_hot;      out_mem->cats[0].slc_hot_bytes = rt_slc;
        out_mem->cats[1].bytes = horde_hot;   out_mem->cats[1].slc_hot_bytes = horde_hot;
        out_mem->cats[2].bytes = vfx_hot;     out_mem->cats[2].slc_hot_bytes = vfx_hot;
        out_mem->cats[3].bytes = shadow_tot;  out_mem->cats[3].slc_hot_bytes = shadow_hot;
        out_mem->cats[6].bytes = ui_hot;      out_mem->cats[6].slc_hot_bytes = ui_hot;
    }
    return rt_slc + horde_hot + vfx_hot + shadow_hot + ui_hot;
}

EdProfThermal ed_profiler_poll_thermal(EdProfiler *p) {
    EdProfThermal t = ED_PROF_THERMAL_NOMINAL;
    @autoreleasepool {
        NSProcessInfoThermalState st = NSProcessInfo.processInfo.thermalState;
        switch (st) {
            case NSProcessInfoThermalStateNominal:  t = ED_PROF_THERMAL_NOMINAL;  break;
            case NSProcessInfoThermalStateFair:     t = ED_PROF_THERMAL_FAIR;     break;
            case NSProcessInfoThermalStateSerious:  t = ED_PROF_THERMAL_SERIOUS;  break;
            case NSProcessInfoThermalStateCritical: t = ED_PROF_THERMAL_CRITICAL; break;
            default:                                t = ED_PROF_THERMAL_NOMINAL;  break;
        }
    }
    if (p) p->thermal = t;
    return t;
}

const char *ed_profiler_thermal_name(EdProfThermal t) {
    switch (t) {
        case ED_PROF_THERMAL_NOMINAL:  return "NOMINAL";
        case ED_PROF_THERMAL_FAIR:     return "FAIR";
        case ED_PROF_THERMAL_SERIOUS:  return "SERIOUS";
        case ED_PROF_THERMAL_CRITICAL: return "CRITICAL";
        default:                       return "UNKNOWN";
    }
}

uint32_t ed_profiler_thermal_color(EdProfThermal t) {
    switch (t) {
        case ED_PROF_THERMAL_NOMINAL:  return ED_COL_OK;
        case ED_PROF_THERMAL_FAIR:     return ED_COL_GOLD;
        case ED_PROF_THERMAL_SERIOUS:  return 0xFFFB923Cu;
        case ED_PROF_THERMAL_CRITICAL: return ED_COL_ERR;
        default:                       return ED_COL_TEXT_MUTED;
    }
}

/* -------------------------------------------------------------------------- */
/* 5. Metal Target & 1-Click MTLCaptureManager `.gputrace`                    */
/* -------------------------------------------------------------------------- */

void ed_profiler_set_metal_target(EdProfiler *p, id<MTLDevice> dev, id<MTLCommandQueue> queue) {
    if (!p) return;
    p->mtl_device_opaque = (__bridge void *)dev;
    p->mtl_queue_opaque  = (__bridge void *)queue;
    prof_refresh_capture_caps(p);
    prof_poll_device_memory(p);
}

bool ed_profiler_can_capture(const EdProfiler *p, char *reason_buf, size_t reason_cap) {
    const char *env = getenv("MTL_CAPTURE_ENABLED");
    bool env_ok = (env != NULL && env[0] != '\0' && strcmp(env, "0") != 0);
    bool dest_ok = false;
    @autoreleasepool {
        MTLCaptureManager *mgr = [MTLCaptureManager sharedCaptureManager];
        dest_ok = (mgr != nil) && [mgr supportsDestination:MTLCaptureDestinationGPUTraceDocument];
    }
    if (!dest_ok) {
        if (!env_ok) {
            prof_copy_str(reason_buf, reason_cap,
                          "Disabled — relaunch with MTL_CAPTURE_ENABLED=1 to save .gputrace");
        } else {
            prof_copy_str(reason_buf, reason_cap,
                          "MTLCaptureManager does not support .gputrace output in this session");
        }
        return false;
    }
    if (p && !p->mtl_device_opaque && !p->mtl_queue_opaque) {
        prof_copy_str(reason_buf, reason_cap,
                      "No MTLDevice/MTLCommandQueue bound (call ed_profiler_set_metal_target)");
        return false;
    }
    prof_copy_str(reason_buf, reason_cap, "Ready — captures 1 frame to ~/Desktop/sunstring_<ts>.gputrace");
    return true;
}

bool ed_profiler_start_capture_now(EdProfiler *p, const char *path_or_null,
                                   char *out_path, size_t out_cap) {
    if (out_path && out_cap > 0u) out_path[0] = '\0';
    if (!p) return false;

    char reason[ED_PROF_STATUS_MAX];
    if (!ed_profiler_can_capture(p, reason, sizeof(reason))) {
        prof_set_status(p, ED_TOAST_WARN, "%s", reason);
        ed_ui_toast(ED_TOAST_WARN, "%s", reason);
        return false;
    }

    @autoreleasepool {
        MTLCaptureManager *mgr = [MTLCaptureManager sharedCaptureManager];
        if (mgr.isCapturing) {
            prof_set_status(p, ED_TOAST_INFO, "GPU capture already in progress");
            return false;
        }

        NSString *ns_path = nil;
        if (path_or_null && path_or_null[0] != '\0') {
            ns_path = [[NSString stringWithUTF8String:path_or_null] stringByExpandingTildeInPath];
            /* MTLCaptureManager requires destination not to exist beforehand. */
            [[NSFileManager defaultManager] removeItemAtPath:ns_path error:nil];
        } else {
            ns_path = prof_make_desktop_path("sunstring", "gputrace", true);
        }

        id<MTLCommandQueue> queue = (__bridge id<MTLCommandQueue>)p->mtl_queue_opaque;
        id<MTLDevice> dev = (__bridge id<MTLDevice>)p->mtl_device_opaque;
        id capture_obj = queue ? (id)queue : (id)dev;

        MTLCaptureDescriptor *desc = [[MTLCaptureDescriptor alloc] init];
        desc.captureObject = capture_obj;
        desc.destination   = MTLCaptureDestinationGPUTraceDocument;
        desc.outputURL     = [NSURL fileURLWithPath:ns_path isDirectory:NO];

        NSError *err = nil;
        BOOL ok = [mgr startCaptureWithDescriptor:desc error:&err];
        if (!ok) {
            const char *emsg = err.localizedDescription.UTF8String;
            prof_set_status(p, ED_TOAST_ERR, "Capture failed: %s", emsg ? emsg : "unknown error");
            ed_ui_toast(ED_TOAST_ERR, "%s", p->status_msg);
            p->capture_active = false;
            p->capture_armed  = false;
            return false;
        }

        const char *cpath = ns_path.UTF8String;
        prof_copy_str(p->last_capture_path, sizeof(p->last_capture_path), cpath);
        if (out_path && out_cap > 0u) prof_copy_str(out_path, out_cap, cpath);
        p->capture_active = true;
        p->capture_armed  = false;
        prof_set_status(p, ED_TOAST_INFO, "Capturing GPU trace -> %s", cpath ? cpath : "");
        return true;
    }
}

void ed_profiler_stop_capture(EdProfiler *p) {
    if (!p) return;
    @autoreleasepool {
        MTLCaptureManager *mgr = [MTLCaptureManager sharedCaptureManager];
        if (mgr.isCapturing) {
            [mgr stopCapture];
        }
    }
    if (p->capture_active) {
        p->capture_active = false;
        prof_set_status(p, ED_TOAST_OK, "Saved %s", p->last_capture_path);
        ed_ui_toast(ED_TOAST_OK, "Saved .gputrace: %s", p->last_capture_path);
    }
}

bool ed_profiler_request_capture(EdProfiler *p) {
    if (!p) return false;
    if (p->capture_active) {
        ed_profiler_stop_capture(p);
        return true;
    }
    char reason[ED_PROF_STATUS_MAX];
    if (!ed_profiler_can_capture(p, reason, sizeof(reason))) {
        prof_set_status(p, ED_TOAST_WARN, "%s", reason);
        ed_ui_toast(ED_TOAST_WARN, "%s", reason);
        return false;
    }
    if (p->capture_uses_frame_hooks) {
        p->capture_armed = true;
        prof_set_status(p, ED_TOAST_INFO, "Armed .gputrace for next frame...");
        return true;
    }
    return ed_profiler_start_capture_now(p, NULL, NULL, 0u);
}

void ed_profiler_frame_begin(EdProfiler *p) {
    if (!p) return;
    p->capture_uses_frame_hooks = true;
    if (p->capture_armed && !p->capture_active) {
        ed_profiler_start_capture_now(p, NULL, NULL, 0u);
    }
}

void ed_profiler_frame_end(EdProfiler *p) {
    if (!p) return;
    if (p->capture_active) {
        ed_profiler_stop_capture(p);
    }
}

/* -------------------------------------------------------------------------- */
/* 6. 1-Click CSV & JSON Export                                               */
/* -------------------------------------------------------------------------- */

bool ed_profiler_export_csv(EdProfiler *p, const char *path_or_null,
                            char *out_path, size_t out_cap) {
    if (out_path && out_cap > 0u) out_path[0] = '\0';
    if (!p) return false;

    char resolved[ED_PROF_PATH_MAX];
    @autoreleasepool {
        NSString *ns = (path_or_null && path_or_null[0] != '\0')
            ? [[NSString stringWithUTF8String:path_or_null] stringByExpandingTildeInPath]
            : prof_make_desktop_path("sunstring_prof", "csv", true);
        prof_copy_str(resolved, sizeof(resolved), ns.UTF8String);
    }

    FILE *fp = fopen(resolved, "wb");
    if (!fp) {
        prof_set_status(p, ED_TOAST_ERR, "CSV export failed: cannot open %s", resolved);
        ed_ui_toast(ED_TOAST_ERR, "%s", p->status_msg);
        return false;
    }

    uint32_t pc = p->pass_count < ED_PROF_MAX_PASSES ? p->pass_count : ED_PROF_MAX_PASSES;
    fputs("frame_idx,cpu_ms,gpu_ms,frame_ms,drop_120,drop_60,draw_calls,triangles,alive_entities", fp);
    for (uint32_t pi = 0u; pi < pc; ++pi) {
        fputc(',', fp);
        prof_csv_field(fp, p->passes[pi].name);
    }
    fputc('\n', fp);

    for (uint32_t i = 0u; i < p->count; ++i) {
        const EdProfFrame *f = ed_profiler_get_frame(p, i);
        int d120 = f->frame_ms > ED_PROF_BUDGET_120_MS ? 1 : 0;
        int d60  = f->frame_ms > ED_PROF_BUDGET_60_MS  ? 1 : 0;
        fprintf(fp, "%llu,%.4f,%.4f,%.4f,%d,%d,%u,%u,%u",
                (unsigned long long)f->frame_idx,
                (double)f->cpu_ms, (double)f->gpu_ms, (double)f->frame_ms,
                d120, d60, f->draw_calls, f->triangles, f->alive_entities);
        for (uint32_t pi = 0u; pi < pc; ++pi) {
            fprintf(fp, ",%.4f", (double)f->pass_ms[pi]);
        }
        fputc('\n', fp);
    }

    bool ok = (ferror(fp) == 0);
    fclose(fp);
    if (!ok) {
        prof_set_status(p, ED_TOAST_ERR, "CSV export write error: %s", resolved);
        ed_ui_toast(ED_TOAST_ERR, "%s", p->status_msg);
        return false;
    }
    prof_copy_str(p->last_export_path, sizeof(p->last_export_path), resolved);
    if (out_path && out_cap > 0u) prof_copy_str(out_path, out_cap, resolved);
    prof_set_status(p, ED_TOAST_OK, "Exported CSV (%u frames) -> %s", p->count, resolved);
    ed_ui_toast(ED_TOAST_OK, "Exported CSV: %s", resolved);
    return true;
}

static void prof_write_json_series(FILE *fp, const char *key, const EdProfSeriesStats *s, bool comma) {
    fprintf(fp,
            "    \"%s\": {\"avg_ms\": %.4f, \"min_ms\": %.4f, \"max_ms\": %.4f, "
            "\"p50_ms\": %.4f, \"p95_ms\": %.4f, \"p99_ms\": %.4f}%s\n",
            key, (double)s->avg_ms, (double)s->min_ms, (double)s->max_ms,
            (double)s->p50_ms, (double)s->p95_ms, (double)s->p99_ms,
            comma ? "," : "");
}

bool ed_profiler_export_json(EdProfiler *p, const char *path_or_null,
                             char *out_path, size_t out_cap) {
    if (out_path && out_cap > 0u) out_path[0] = '\0';
    if (!p) return false;

    const EdProfStats *st = ed_profiler_get_stats(p);
    EdProfSlcEstimate slc = ed_profiler_estimate_slc(p);
    char ts[32];
    prof_make_timestamp(ts, sizeof(ts));

    char resolved[ED_PROF_PATH_MAX];
    @autoreleasepool {
        NSString *ns = (path_or_null && path_or_null[0] != '\0')
            ? [[NSString stringWithUTF8String:path_or_null] stringByExpandingTildeInPath]
            : prof_make_desktop_path("sunstring_prof", "json", true);
        prof_copy_str(resolved, sizeof(resolved), ns.UTF8String);
    }

    FILE *fp = fopen(resolved, "wb");
    if (!fp) {
        prof_set_status(p, ED_TOAST_ERR, "JSON export failed: cannot open %s", resolved);
        ed_ui_toast(ED_TOAST_ERR, "%s", p->status_msg);
        return false;
    }

    uint32_t pc = p->pass_count < ED_PROF_MAX_PASSES ? p->pass_count : ED_PROF_MAX_PASSES;
    uint32_t vc = p->mem.cat_count < ED_PROF_MAX_VRAM_CATS ? p->mem.cat_count : ED_PROF_MAX_VRAM_CATS;

    fputs("{\n", fp);
    fprintf(fp, "  \"schema\": \"sunstring.profiler.v1\",\n");
    fprintf(fp, "  \"timestamp\": \"%s\",\n", ts);
    fprintf(fp, "  \"thermal_state\": \"%s\",\n", ed_profiler_thermal_name(p->thermal));
    fprintf(fp, "  \"summary\": {\n");
    fprintf(fp, "    \"sample_count\": %u,\n", st->sample_count);
    fprintf(fp, "    \"total_frames\": %llu,\n", (unsigned long long)st->total_frames);
    fprintf(fp, "    \"fps_avg\": %.2f,\n", (double)st->fps_avg);
    fprintf(fp, "    \"fps_p50\": %.2f,\n", (double)st->fps_p50);
    fprintf(fp, "    \"fps_1pct_low\": %.2f,\n", (double)st->fps_1pct_low);
    fprintf(fp, "    \"drops_gt_8_33ms\": %u,\n", st->drops_120);
    fprintf(fp, "    \"drops_gt_16_67ms\": %u,\n", st->drops_60);
    fprintf(fp, "    \"total_drops_gt_8_33ms\": %llu,\n", (unsigned long long)st->total_drops_120);
    fprintf(fp, "    \"total_drops_gt_16_67ms\": %llu,\n", (unsigned long long)st->total_drops_60);
    prof_write_json_series(fp, "cpu", &st->cpu, true);
    prof_write_json_series(fp, "gpu", &st->gpu, true);
    prof_write_json_series(fp, "frame", &st->frame, false);
    fprintf(fp, "  },\n");

    fprintf(fp, "  \"slc\": {\n");
    fprintf(fp, "    \"capacity_bytes\": %llu,\n", (unsigned long long)slc.capacity_bytes);
    fprintf(fp, "    \"working_set_bytes\": %llu,\n", (unsigned long long)slc.working_set_bytes);
    fprintf(fp, "    \"spill_bytes\": %llu,\n", (unsigned long long)slc.spill_bytes);
    fprintf(fp, "    \"residency_ratio\": %.4f,\n", (double)slc.residency_ratio);
    fprintf(fp, "    \"est_hit_rate\": %.4f,\n", (double)slc.est_hit_rate);
    fprintf(fp, "    \"memoryless_saved_bytes\": %llu,\n", (unsigned long long)p->mem.memoryless_saved_bytes);
    fprintf(fp, "    \"device_allocated_bytes\": %llu,\n", (unsigned long long)p->mem.device_allocated_bytes);
    fprintf(fp, "    \"device_recommended_max_bytes\": %llu\n", (unsigned long long)p->mem.device_recommended_max_bytes);
    fprintf(fp, "  },\n");

    fprintf(fp, "  \"vram\": [\n");
    for (uint32_t i = 0u; i < vc; ++i) {
        fputs("    {\"name\": ", fp);
        prof_json_escape(fp, p->mem.cats[i].name);
        fprintf(fp, ", \"bytes\": %llu, \"slc_hot_bytes\": %llu}%s\n",
                (unsigned long long)p->mem.cats[i].bytes,
                (unsigned long long)p->mem.cats[i].slc_hot_bytes,
                (i + 1u < vc) ? "," : "");
    }
    fprintf(fp, "  ],\n");

    fprintf(fp, "  \"passes\": [\n");
    for (uint32_t pi = 0u; pi < pc; ++pi) {
        fputs("    {\"name\": ", fp);
        prof_json_escape(fp, p->passes[pi].name);
        fprintf(fp, ", \"avg_ms\": %.4f, \"p95_ms\": %.4f, \"max_ms\": %.4f}%s\n",
                (double)st->pass_avg_ms[pi], (double)st->pass_p95_ms[pi],
                (double)st->pass_max_ms[pi], (pi + 1u < pc) ? "," : "");
    }
    fprintf(fp, "  ],\n");

    fprintf(fp, "  \"frames\": [\n");
    for (uint32_t i = 0u; i < p->count; ++i) {
        const EdProfFrame *f = ed_profiler_get_frame(p, i);
        fprintf(fp, "    {\"idx\": %llu, \"cpu\": %.4f, \"gpu\": %.4f, \"frame\": %.4f, "
                    "\"dc\": %u, \"tris\": %u, \"ents\": %u, \"passes\": [",
                (unsigned long long)f->frame_idx,
                (double)f->cpu_ms, (double)f->gpu_ms, (double)f->frame_ms,
                f->draw_calls, f->triangles, f->alive_entities);
        for (uint32_t pi = 0u; pi < pc; ++pi) {
            fprintf(fp, "%s%.4f", pi > 0u ? "," : "", (double)f->pass_ms[pi]);
        }
        fprintf(fp, "]}%s\n", (i + 1u < p->count) ? "," : "");
    }
    fprintf(fp, "  ]\n}\n");

    bool ok = (ferror(fp) == 0);
    fclose(fp);
    if (!ok) {
        prof_set_status(p, ED_TOAST_ERR, "JSON export write error: %s", resolved);
        ed_ui_toast(ED_TOAST_ERR, "%s", p->status_msg);
        return false;
    }
    prof_copy_str(p->last_export_path, sizeof(p->last_export_path), resolved);
    if (out_path && out_cap > 0u) prof_copy_str(out_path, out_cap, resolved);
    prof_set_status(p, ED_TOAST_OK, "Exported JSON (%u frames) -> %s", p->count, resolved);
    ed_ui_toast(ED_TOAST_OK, "Exported JSON: %s", resolved);
    return true;
}

/* -------------------------------------------------------------------------- */
/* 7. Immediate-Mode `ed_ui` Drawing                                          */
/* -------------------------------------------------------------------------- */

void ed_profiler_draw_thermal_badge(EdRect r, EdProfThermal t) {
    uint32_t col = ed_profiler_thermal_color(t);
    ed_ui_draw_rect(r, r.h * 0.5f, ed_col_with_alpha(col, 0.16f),
                    ed_col_with_alpha(col, 0.55f), 1.0f);
    float dot_r = 3.0f;
    ed_ui_draw_circle((EdVec2){ r.x + 8.0f, r.y + r.h * 0.5f }, dot_r, col, 0u, 0.0f);
    EdRect tr = { r.x + 14.0f, r.y, r.w - 18.0f, r.h };
    ed_ui_label_at(tr, ed_profiler_thermal_name(t), ED_FONT_UI_SM, col, 0);
}

static void prof_draw_kpi_card(EdRect r, const char *title, const char *val,
                               const char *sub, uint32_t val_col) {
    ed_ui_draw_rect(r, ED_UI_RAD_CTRL, ED_COL_SURFACE, ED_COL_BORDER, 1.0f);
    EdRect rt = { r.x + 6.0f, r.y + 3.0f, r.w - 12.0f, 12.0f };
    ed_ui_label_at(rt, title, ED_FONT_UI_SM, ED_COL_TEXT_MUTED, -1);
    if (sub && sub[0] != '\0' && r.w >= 110.0f) {
        ed_ui_label_at(rt, sub, ED_FONT_UI_SM, ED_COL_TEXT_SECONDARY, 1);
    }
    EdRect rv = { r.x + 6.0f, r.y + 15.0f, r.w - 12.0f, r.h - 17.0f };
    ed_ui_label_at(rv, val, ED_FONT_MONO, val_col, -1);
}

static float prof_timeline_max_ms(const EdProfiler *p, const EdProfStats *st) {
    switch (p->scale_mode) {
        case ED_PROF_SCALE_12MS: return 12.0f;
        case ED_PROF_SCALE_20MS: return 20.0f;
        case ED_PROF_SCALE_33MS: return 33.33f;
        case ED_PROF_SCALE_AUTO:
        default: {
            float mx = fmaxf(st->frame.max_ms, 10.0f);
            if (mx <= 12.0f) return 12.0f;
            if (mx <= 20.0f) return 20.0f;
            if (mx <= 33.33f) return 33.33f;
            return fminf(ceilf(mx / 10.0f) * 10.0f, 100.0f);
        }
    }
}

static void prof_draw_timeline(EdProfiler *p, EdRect r, const EdProfStats *st, const EdInput *in) {
    if (r.w < 40.0f || r.h < 28.0f) return;
    ed_ui_draw_rect(r, ED_UI_RAD_CTRL, ED_COL_INPUT_WELL, ED_COL_BORDER, 1.0f);

    EdRect plot = { r.x + 2.0f, r.y + 2.0f, r.w - 4.0f, r.h - 4.0f };
    float max_ms = prof_timeline_max_ms(p, st);
    float slot_w = plot.w / (float)ED_PROF_RING_CAP;
    uint32_t pc = p->pass_count < ED_PROF_MAX_PASSES ? p->pass_count : ED_PROF_MAX_PASSES;

    ed_ui_push_clip(plot);

    /* Right-align samples so newest is always at the right edge. */
    uint32_t pad_left = ED_PROF_RING_CAP - p->count;
    bool mouse_ok = in && !ed_ui_is_point_in_popup(in->mx, in->my) &&
                    ed_ui_rect_contains(plot, in->mx, in->my);
    p->hovered_slot = -1;
    if (mouse_ok && p->count > 0u) {
        int32_t col = (int32_t)((in->mx - plot.x) / slot_w);
        int32_t ci = col - (int32_t)pad_left;
        if (ci >= 0 && ci < (int32_t)p->count) {
            p->hovered_slot = ci;
            if (in->pressed & ED_MB_LEFT) {
                p->pinned_slot = (p->pinned_slot == ci) ? -1 : ci;
            }
        } else if (in->pressed & ED_MB_LEFT) {
            p->pinned_slot = -1;
        }
    }

    float bar_w = fmaxf(slot_w - (slot_w >= 2.5f ? 0.5f : 0.0f), 0.75f);
    EdVec2 prev_cpu = { 0.0f, 0.0f };
    bool has_prev_cpu = false;

    for (uint32_t i = 0u; i < p->count; ++i) {
        const EdProfFrame *f = ed_profiler_get_frame(p, i);
        float x = plot.x + (float)(pad_left + i) * slot_w;
        float y_bot = plot.y + plot.h;

        if (p->tl_mode == ED_PROF_TL_STACKED) {
            float acc_ms = 0.0f;
            float drawn_ms = 0.0f;
            for (uint32_t pi = 0u; pi < pc; ++pi) {
                float pm = f->pass_ms[pi];
                if (pm <= 0.001f) continue;
                float y0 = y_bot - prof_clampf((acc_ms + pm) / max_ms, 0.0f, 1.0f) * plot.h;
                float y1 = y_bot - prof_clampf(acc_ms / max_ms, 0.0f, 1.0f) * plot.h;
                acc_ms += pm;
                float sh = y1 - y0;
                if (sh < 0.6f) continue;
                uint32_t col = p->passes[pi].color;
                if (p->isolated_pass >= 0 && (int32_t)pi != p->isolated_pass) {
                    col = ed_col_with_alpha(col, 0.16f);
                }
                ed_ui_draw_rect((EdRect){ x, y0, bar_w, sh }, 0.0f, col, 0u, 0.0f);
                drawn_ms += pm;
            }
            /* Fallback if caller only provided total gpu_ms without pass slices */
            if (drawn_ms <= 0.001f && f->gpu_ms > 0.001f) {
                float bh = prof_clampf(f->gpu_ms / max_ms, 0.0f, 1.0f) * plot.h;
                uint32_t col = f->gpu_ms > ED_PROF_BUDGET_60_MS ? ED_COL_ERR
                             : (f->gpu_ms > ED_PROF_BUDGET_120_MS ? ED_COL_WARN : ED_COL_ACCENT);
                ed_ui_draw_rect((EdRect){ x, y_bot - bh, bar_w, bh }, 0.0f, col, 0u, 0.0f);
            }
        } else {
            float bh = prof_clampf(f->gpu_ms / max_ms, 0.0f, 1.0f) * plot.h;
            uint32_t col = f->gpu_ms > ED_PROF_BUDGET_60_MS ? ED_COL_ERR
                         : (f->gpu_ms > ED_PROF_BUDGET_120_MS ? ED_COL_WARN : ED_COL_ACCENT);
            ed_ui_draw_rect((EdRect){ x, y_bot - bh, bar_w, bh }, 0.0f,
                            ed_col_with_alpha(col, 0.85f), 0u, 0.0f);
        }

        /* Subtle drop tick at top edge */
        if (f->frame_ms > ED_PROF_BUDGET_60_MS) {
            ed_ui_draw_rect((EdRect){ x, plot.y, fmaxf(bar_w, 1.5f), 3.0f }, 0.0f, ED_COL_ERR, 0u, 0.0f);
        } else if (f->frame_ms > ED_PROF_BUDGET_120_MS) {
            ed_ui_draw_rect((EdRect){ x, plot.y, fmaxf(bar_w, 1.0f), 2.0f }, 0.0f, ED_COL_WARN, 0u, 0.0f);
        }

        /* CPU overlay polyline */
        EdVec2 cur_cpu = {
            x + 0.5f * bar_w,
            y_bot - prof_clampf(f->cpu_ms / max_ms, 0.0f, 1.0f) * plot.h
        };
        if (has_prev_cpu) {
            ed_ui_draw_line(prev_cpu, cur_cpu, 1.15f, 0xCCF2F4F8u, false);
        }
        prev_cpu = cur_cpu;
        has_prev_cpu = true;
    }

    /* Reference budget lines: 8.33 ms (120 Hz) and 16.67 ms (60 Hz) */
    const float refs[2] = { ED_PROF_BUDGET_120_MS, ED_PROF_BUDGET_60_MS };
    const uint32_t rcols[2] = { 0x9934D399u, 0x99F87171u };
    const char *const rlbls[2] = { "8.33ms (120)", "16.67ms (60)" };
    for (int ri = 0; ri < 2; ++ri) {
        if (refs[ri] >= max_ms) continue;
        float ry = plot.y + plot.h - (refs[ri] / max_ms) * plot.h;
        ed_ui_draw_line((EdVec2){ plot.x, ry }, (EdVec2){ plot.x + plot.w, ry },
                        1.0f, rcols[ri], true);
        if (ry > plot.y + 11.0f) {
            float dy_refs = ((refs[1] - refs[0]) / max_ms) * plot.h;
            float lx = (ri == 0 && dy_refs < 14.0f) ? (plot.x + 92.0f) : (plot.x + 4.0f);
            ed_ui_label_at((EdRect){ lx, ry - 12.0f, 90.0f, 12.0f },
                           rlbls[ri], ED_FONT_UI_SM, rcols[ri], -1);
        }
    }

    /* Pinned & hovered cursors */
    if (p->pinned_slot >= 0 && p->pinned_slot < (int32_t)p->count) {
        float px = plot.x + ((float)pad_left + (float)p->pinned_slot + 0.5f) * slot_w;
        ed_ui_draw_line((EdVec2){ px, plot.y }, (EdVec2){ px, plot.y + plot.h },
                        1.5f, ED_COL_GOLD, false);
    }
    if (p->hovered_slot >= 0 && p->hovered_slot < (int32_t)p->count) {
        float hx = plot.x + ((float)pad_left + (float)p->hovered_slot + 0.5f) * slot_w;
        ed_ui_draw_line((EdVec2){ hx, plot.y }, (EdVec2){ hx, plot.y + plot.h },
                        1.0f, ED_COL_TEXT_PRIMARY, false);
        const EdProfFrame *hf = ed_profiler_get_frame(p, (uint32_t)p->hovered_slot);
        char tip[160];
        snprintf(tip, sizeof(tip), "Frame #%llu  |  CPU %.2f ms  |  GPU %.2f ms  |  %s",
                 (unsigned long long)hf->frame_idx, (double)hf->cpu_ms, (double)hf->gpu_ms,
                 hf->frame_ms > ED_PROF_BUDGET_60_MS ? "DROP >16.67ms" :
                 (hf->frame_ms > ED_PROF_BUDGET_120_MS ? "DROP >8.33ms" : "OK (click to pin)"));
        ed_ui_tooltip(tip);
    }

    if (p->count == 0u) {
        ed_ui_label_at(plot, "Waiting for frame samples (300-frame ring)...",
                       ED_FONT_UI_SM, ED_COL_TEXT_MUTED, 0);
    } else {
        char sc[32];
        snprintf(sc, sizeof(sc), "%.0f ms", (double)max_ms);
        ed_ui_label_at((EdRect){ plot.x + plot.w - 52.0f, plot.y + 2.0f, 48.0f, 12.0f },
                       sc, ED_FONT_UI_SM, ED_COL_TEXT_MUTED, 1);
    }

    ed_ui_pop_clip();
}

static void prof_draw_flamegraph(EdProfiler *p, EdRect r, const EdProfStats *st, const EdInput *in) {
    if (r.w < 40.0f || r.h < 22.0f) return;

    int32_t sel = p->hovered_slot >= 0 ? p->hovered_slot
                : (p->pinned_slot >= 0 ? p->pinned_slot : (int32_t)p->count - 1);
    const EdProfFrame *f = (sel >= 0 && sel < (int32_t)p->count)
                         ? ed_profiler_get_frame(p, (uint32_t)sel) : NULL;

    /* Header line */
    char hdr[128];
    if (f) {
        snprintf(hdr, sizeof(hdr), "FLAMEGRAPH  #%llu%s   CPU %.2f ms  ·  GPU %.2f ms",
                 (unsigned long long)f->frame_idx,
                 p->pinned_slot == sel && p->pinned_slot >= 0 ? " [PINNED]" : "",
                 (double)f->cpu_ms, (double)f->gpu_ms);
    } else {
        snprintf(hdr, sizeof(hdr), "FLAMEGRAPH  (no frame)");
    }
    ed_ui_label_at((EdRect){ r.x, r.y, r.w, 13.0f }, hdr, ED_FONT_UI_SM, ED_COL_TEXT_SECONDARY, -1);

    float bar_y = r.y + 14.0f;
    float bar_h = r.h - 14.0f;
    bool show_cpu_strip = (bar_h >= 30.0f);
    float cpu_h = show_cpu_strip ? 7.0f : 0.0f;
    float gpu_h = show_cpu_strip ? (bar_h - cpu_h - 3.0f) : bar_h;
    if (gpu_h < 10.0f) gpu_h = 10.0f;

    uint32_t pc = p->pass_count < ED_PROF_MAX_PASSES ? p->pass_count : ED_PROF_MAX_PASSES;
    float pass_sum = 0.0f;
    if (f) {
        for (uint32_t pi = 0u; pi < pc; ++pi) pass_sum += f->pass_ms[pi];
    }
    float denom = f ? fmaxf(fmaxf(pass_sum, f->gpu_ms), fmaxf(f->cpu_ms, ED_PROF_BUDGET_120_MS))
                    : ED_PROF_BUDGET_120_MS;

    if (show_cpu_strip) {
        EdRect cr = { r.x, bar_y, r.w, cpu_h };
        ed_ui_draw_rect(cr, 2.0f, ED_COL_INPUT_WELL, ED_COL_BORDER, 0.75f);
        if (f && f->cpu_ms > 0.0f) {
            float cw = prof_clampf(f->cpu_ms / denom, 0.0f, 1.0f) * (cr.w - 2.0f);
            uint32_t cc = f->cpu_ms > ED_PROF_BUDGET_120_MS ? ED_COL_WARN : 0xFFCBD5E1u;
            ed_ui_draw_rect((EdRect){ cr.x + 1.0f, cr.y + 1.0f, cw, cr.h - 2.0f },
                            1.5f, cc, 0u, 0.0f);
        }
        bar_y += cpu_h + 3.0f;
    }

    EdRect gr = { r.x, bar_y, r.w, gpu_h };
    ed_ui_draw_rect(gr, 3.0f, ED_COL_INPUT_WELL, ED_COL_BORDER, 1.0f);
    ed_ui_push_clip((EdRect){ gr.x + 1.0f, gr.y + 1.0f, gr.w - 2.0f, gr.h - 2.0f });

    p->hovered_pass = -1;
    bool mouse_ok = in && !ed_ui_is_point_in_popup(in->mx, in->my);

    if (f && pass_sum > 0.0001f) {
        float x = gr.x + 1.0f;
        float avail = gr.w - 2.0f;
        for (uint32_t pi = 0u; pi < pc; ++pi) {
            float pm = f->pass_ms[pi];
            if (pm <= 0.0001f) continue;
            float sw = (pm / denom) * avail;
            if (sw < 1.0f) { x += sw; continue; }
            EdRect sr = { x, gr.y + 1.0f, fmaxf(sw - 1.0f, 0.75f), gr.h - 2.0f };
            bool hov = mouse_ok && ed_ui_rect_contains(sr, in->mx, in->my);
            if (hov) {
                p->hovered_pass = (int32_t)pi;
                if (in->pressed & ED_MB_LEFT) {
                    p->isolated_pass = (p->isolated_pass == (int32_t)pi) ? -1 : (int32_t)pi;
                }
                char tip[160];
                float pct = (pm / pass_sum) * 100.0f;
                snprintf(tip, sizeof(tip), "%s: %.2f ms (%.0f%%)  |  avg %.2f  p95 %.2f  (click to isolate)",
                         p->passes[pi].name, (double)pm, (double)pct,
                         (double)st->pass_avg_ms[pi], (double)st->pass_p95_ms[pi]);
                ed_ui_tooltip(tip);
            }
            uint32_t col = p->passes[pi].color;
            if (p->isolated_pass >= 0 && p->isolated_pass != (int32_t)pi) {
                col = ed_col_with_alpha(col, 0.25f);
            }
            ed_ui_draw_rect(sr, 2.0f, col, hov ? ED_COL_TEXT_PRIMARY : 0u, hov ? 1.0f : 0.0f);

            if (sr.w >= 46.0f && sr.h >= 13.0f) {
                char lbl[40];
                if (sr.w >= 96.0f) {
                    snprintf(lbl, sizeof(lbl), "%s %.2f", p->passes[pi].name, (double)pm);
                } else {
                    snprintf(lbl, sizeof(lbl), "%s", p->passes[pi].name);
                }
                ed_ui_label_at((EdRect){ sr.x + 3.0f, sr.y, sr.w - 6.0f, sr.h },
                               lbl, ED_FONT_UI_SM, 0xFF0B0D12u, -1);
            }
            x += sw;
        }
    }

    /* 8.33 ms budget tick inside flamegraph when frame exceeds 120 Hz budget */
    if (denom > ED_PROF_BUDGET_120_MS + 0.05f) {
        float bx = gr.x + 1.0f + (ED_PROF_BUDGET_120_MS / denom) * (gr.w - 2.0f);
        ed_ui_draw_line((EdVec2){ bx, gr.y }, (EdVec2){ bx, gr.y + gr.h },
                        1.25f, 0xCC34D399u, true);
    }

    ed_ui_pop_clip();
}

static void prof_draw_slc_and_vram(EdProfiler *p, EdRect r, bool compact) {
    if (r.w < 60.0f || r.h < 24.0f) return;
    EdProfSlcEstimate slc = ed_profiler_estimate_slc(p);

    uint32_t scol = slc.status == ED_PROF_SLC_RESIDENT ? ED_COL_OK
                  : (slc.status == ED_PROF_SLC_TIGHT ? ED_COL_WARN : ED_COL_ERR);
    const char *stag = slc.status == ED_PROF_SLC_RESIDENT ? "RESIDENT"
                     : (slc.status == ED_PROF_SLC_TIGHT ? "TIGHT" : "SPILLING");

    char ws_s[24], cap_s[24], hdr[128];
    prof_fmt_bytes(slc.working_set_bytes, ws_s, sizeof(ws_s));
    prof_fmt_bytes(slc.capacity_bytes, cap_s, sizeof(cap_s));
    if (slc.spill_bytes > 0u) {
        char sp_s[24];
        prof_fmt_bytes(slc.spill_bytes, sp_s, sizeof(sp_s));
        snprintf(hdr, sizeof(hdr), "M1 Pro SLC  %s / %s  (+%s spill · ~%.0f%% hit)",
                 ws_s, cap_s, sp_s, (double)(slc.est_hit_rate * 100.0f));
    } else {
        snprintf(hdr, sizeof(hdr), "M1 Pro SLC  %s / %s  (%.0f%% · ~%.0f%% hit)",
                 ws_s, cap_s, (double)(slc.residency_ratio * 100.0f),
                 (double)(slc.est_hit_rate * 100.0f));
    }

    float y = r.y;
    ed_ui_label_at((EdRect){ r.x, y, r.w - 66.0f, 13.0f }, hdr, ED_FONT_UI_SM, ED_COL_TEXT_SECONDARY, -1);
    EdRect br_tag = { r.x + r.w - 62.0f, y, 62.0f, 13.0f };
    ed_ui_draw_rect(br_tag, 6.0f, ed_col_with_alpha(scol, 0.18f), ed_col_with_alpha(scol, 0.55f), 0.75f);
    ed_ui_label_at(br_tag, stag, ED_FONT_UI_SM, scol, 0);
    y += 15.0f;

    /* SLC segmented bar (scaled to max(1.0, ratio) so 24 MiB mark stays visible on spill) */
    float bar_h = compact ? 10.0f : 13.0f;
    EdRect sb = { r.x, y, r.w, bar_h };
    ed_ui_draw_rect(sb, 3.0f, ED_COL_INPUT_WELL, ED_COL_BORDER, 1.0f);
    float scale = fmaxf(1.0f, slc.residency_ratio);
    uint32_t vc = p->mem.cat_count < ED_PROF_MAX_VRAM_CATS ? p->mem.cat_count : ED_PROF_MAX_VRAM_CATS;
    if (p->mem.slc_working_set_override == 0u && slc.working_set_bytes > 0u) {
        float sx = sb.x + 1.0f;
        for (uint32_t i = 0u; i < vc; ++i) {
            uint64_t hb = p->mem.cats[i].slc_hot_bytes;
            if (hb == 0u) continue;
            float frac = (float)((double)hb / ((double)slc.capacity_bytes * (double)scale));
            float sw = frac * (sb.w - 2.0f);
            if (sw >= 0.75f) {
                ed_ui_draw_rect((EdRect){ sx, sb.y + 1.0f, fmaxf(sw - 0.5f, 0.5f), sb.h - 2.0f },
                                1.5f, p->mem.cats[i].color, 0u, 0.0f);
            }
            sx += sw;
        }
    } else if (slc.working_set_bytes > 0u) {
        float fw = prof_clampf(slc.residency_ratio / scale, 0.0f, 1.0f) * (sb.w - 2.0f);
        ed_ui_draw_rect((EdRect){ sb.x + 1.0f, sb.y + 1.0f, fw, sb.h - 2.0f }, 1.5f, scol, 0u, 0.0f);
    }
    /* 80% and 100% (24 MiB) ticks */
    float x80  = sb.x + (0.80f / scale) * sb.w;
    float x100 = sb.x + (1.00f / scale) * sb.w;
    ed_ui_draw_line((EdVec2){ x80, sb.y }, (EdVec2){ x80, sb.y + sb.h }, 1.0f, 0x88FBBF24u, false);
    if (scale > 1.01f) {
        ed_ui_draw_line((EdVec2){ x100, sb.y - 1.0f }, (EdVec2){ x100, sb.y + sb.h + 1.0f },
                        1.5f, ED_COL_ERR, false);
    }
    y += bar_h + 6.0f;

    if (compact || y + 18.0f > r.y + r.h) return;

    /* VRAM header */
    char tot_s[24], vhdr[128];
    prof_fmt_bytes(slc.total_vram_bytes, tot_s, sizeof(tot_s));
    if (p->mem.memoryless_saved_bytes > 0u) {
        char ml_s[24];
        prof_fmt_bytes(p->mem.memoryless_saved_bytes, ml_s, sizeof(ml_s));
        snprintf(vhdr, sizeof(vhdr), "VRAM  %s   (TBDR memoryless saved %s)", tot_s, ml_s);
    } else if (p->mem.device_recommended_max_bytes > 0u) {
        char rec_s[24];
        prof_fmt_bytes(p->mem.device_recommended_max_bytes, rec_s, sizeof(rec_s));
        snprintf(vhdr, sizeof(vhdr), "VRAM  %s / %s rec", tot_s, rec_s);
    } else {
        snprintf(vhdr, sizeof(vhdr), "VRAM BREAKDOWN  %s", tot_s);
    }
    ed_ui_label_at((EdRect){ r.x, y, r.w, 13.0f }, vhdr, ED_FONT_UI_SM, ED_COL_TEXT_SECONDARY, -1);
    y += 15.0f;

    uint64_t max_cat = 1u;
    for (uint32_t i = 0u; i < vc; ++i) {
        if (p->mem.cats[i].bytes > max_cat) max_cat = p->mem.cats[i].bytes;
    }

    float rem_h = (r.y + r.h) - y;
    float row_h = prof_clampf(floorf(rem_h / (float)(vc > 0u ? vc : 1u)), 14.0f, 20.0f);
    for (uint32_t i = 0u; i < vc && y + row_h <= r.y + r.h + 1.0f; ++i) {
        const EdProfVramCat *c = &p->mem.cats[i];
        ed_ui_draw_rect((EdRect){ r.x, y + (row_h - 7.0f) * 0.5f, 7.0f, 7.0f },
                        1.5f, c->color, 0u, 0.0f);
        float name_w = fminf(104.0f, r.w * 0.36f);
        float val_w  = 64.0f;
        ed_ui_label_at((EdRect){ r.x + 11.0f, y, name_w, row_h },
                       c->name, ED_FONT_UI_SM, ED_COL_TEXT_PRIMARY, -1);

        float bx = r.x + 14.0f + name_w;
        float bw = r.w - (14.0f + name_w + val_w + 4.0f);
        if (bw >= 24.0f) {
            EdRect vr = { bx, y + (row_h - 7.0f) * 0.5f, bw, 7.0f };
            ed_ui_draw_rect(vr, 2.0f, ED_COL_INPUT_WELL, 0u, 0.0f);
            float fw = (float)((double)c->bytes / (double)max_cat) * bw;
            if (fw >= 0.75f) {
                ed_ui_draw_rect((EdRect){ vr.x, vr.y, fw, vr.h }, 2.0f,
                                ed_col_with_alpha(c->color, 0.85f), 0u, 0.0f);
            }
        }
        char bs[24];
        prof_fmt_bytes(c->bytes, bs, sizeof(bs));
        ed_ui_label_at((EdRect){ r.x + r.w - val_w, y, val_w, row_h },
                       bs, ED_FONT_MONO, ED_COL_TEXT_SECONDARY, 1);
        y += row_h;
    }
}

static void prof_draw_passes_table(EdProfiler *p, EdRect r, const EdProfStats *st, const EdInput *in) {
    if (r.w < 120.0f || r.h < 30.0f) return;
    int32_t sel = p->hovered_slot >= 0 ? p->hovered_slot
                : (p->pinned_slot >= 0 ? p->pinned_slot : (int32_t)p->count - 1);
    const EdProfFrame *f = (sel >= 0 && sel < (int32_t)p->count)
                         ? ed_profiler_get_frame(p, (uint32_t)sel) : NULL;

    uint32_t pc = p->pass_count < ED_PROF_MAX_PASSES ? p->pass_count : ED_PROF_MAX_PASSES;
    float max_p = 1.0f;
    for (uint32_t i = 0u; i < pc; ++i) {
        if (st->pass_p95_ms[i] > max_p) max_p = st->pass_p95_ms[i];
        if (f && f->pass_ms[i] > max_p) max_p = f->pass_ms[i];
    }

    float y = r.y;
    float name_w = fminf(118.0f, r.w * 0.34f);
    float col_w  = 50.0f;
    bool show_max = (r.w >= 380.0f);
    float nums_w = show_max ? (col_w * 4.0f) : (col_w * 3.0f);
    float bar_x  = r.x + 14.0f + name_w;
    float bar_w  = r.w - (14.0f + name_w + nums_w + 6.0f);

    ed_ui_label_at((EdRect){ r.x + 14.0f, y, name_w, 13.0f }, "PASS (click=isolate)", ED_FONT_UI_SM, ED_COL_TEXT_MUTED, -1);
    float nx = r.x + r.w - nums_w;
    ed_ui_label_at((EdRect){ nx, y, col_w, 13.0f }, "CUR", ED_FONT_UI_SM, ED_COL_TEXT_MUTED, 1);
    ed_ui_label_at((EdRect){ nx + col_w, y, col_w, 13.0f }, "AVG", ED_FONT_UI_SM, ED_COL_TEXT_MUTED, 1);
    ed_ui_label_at((EdRect){ nx + col_w * 2.0f, y, col_w, 13.0f }, "P95", ED_FONT_UI_SM, ED_COL_TEXT_MUTED, 1);
    if (show_max) {
        ed_ui_label_at((EdRect){ nx + col_w * 3.0f, y, col_w, 13.0f }, "MAX", ED_FONT_UI_SM, ED_COL_TEXT_MUTED, 1);
    }
    y += 15.0f;

    float row_h = prof_clampf(floorf(((r.y + r.h) - y) / (float)(pc > 0u ? pc : 1u)), 13.0f, 19.0f);
    bool mouse_ok = in && !ed_ui_is_point_in_popup(in->mx, in->my);

    for (uint32_t i = 0u; i < pc && y + row_h <= r.y + r.h + 1.0f; ++i) {
        EdRect rr = { r.x, y, r.w, row_h };
        bool iso = (p->isolated_pass == (int32_t)i);
        bool hov = mouse_ok && ed_ui_rect_contains(rr, in->mx, in->my);
        if (hov && (in->pressed & ED_MB_LEFT)) {
            p->isolated_pass = iso ? -1 : (int32_t)i;
            iso = !iso;
        }
        if (iso || hov) {
            ed_ui_draw_rect(rr, 2.0f, iso ? ed_col_with_alpha(p->passes[i].color, 0.16f) : ED_COL_HOVER, 0u, 0.0f);
        }
        ed_ui_draw_rect((EdRect){ r.x + 2.0f, y + (row_h - 7.0f) * 0.5f, 7.0f, 7.0f },
                        1.5f, p->passes[i].color, 0u, 0.0f);
        ed_ui_label_at((EdRect){ r.x + 14.0f, y, name_w, row_h },
                       p->passes[i].name, ED_FONT_UI_SM, ED_COL_TEXT_PRIMARY, -1);

        float cur = f ? f->pass_ms[i] : 0.0f;
        if (bar_w >= 24.0f) {
            EdRect br = { bar_x, y + (row_h - 6.0f) * 0.5f, bar_w, 6.0f };
            ed_ui_draw_rect(br, 2.0f, ED_COL_INPUT_WELL, 0u, 0.0f);
            float w95 = prof_clampf(st->pass_p95_ms[i] / max_p, 0.0f, 1.0f) * bar_w;
            float wc  = prof_clampf(cur / max_p, 0.0f, 1.0f) * bar_w;
            if (w95 >= 0.75f) {
                ed_ui_draw_rect((EdRect){ br.x, br.y, w95, br.h }, 2.0f,
                                ed_col_with_alpha(p->passes[i].color, 0.28f), 0u, 0.0f);
            }
            if (wc >= 0.75f) {
                ed_ui_draw_rect((EdRect){ br.x, br.y, wc, br.h }, 2.0f, p->passes[i].color, 0u, 0.0f);
            }
        }

        char b0[16], b1[16], b2[16], b3[16];
        snprintf(b0, sizeof(b0), "%.2f", (double)cur);
        snprintf(b1, sizeof(b1), "%.2f", (double)st->pass_avg_ms[i]);
        snprintf(b2, sizeof(b2), "%.2f", (double)st->pass_p95_ms[i]);
        ed_ui_label_at((EdRect){ nx, y, col_w, row_h }, b0, ED_FONT_MONO, ED_COL_TEXT_PRIMARY, 1);
        ed_ui_label_at((EdRect){ nx + col_w, y, col_w, row_h }, b1, ED_FONT_MONO, ED_COL_TEXT_SECONDARY, 1);
        ed_ui_label_at((EdRect){ nx + col_w * 2.0f, y, col_w, row_h }, b2, ED_FONT_MONO, ED_COL_TEXT_SECONDARY, 1);
        if (show_max) {
            snprintf(b3, sizeof(b3), "%.2f", (double)st->pass_max_ms[i]);
            ed_ui_label_at((EdRect){ nx + col_w * 3.0f, y, col_w, row_h }, b3, ED_FONT_MONO, ED_COL_TEXT_MUTED, 1);
        }
        y += row_h;
    }
}

void ed_profiler_draw(EdProfiler *p, EdRect r) {
    if (!p || r.w < 120.0f || r.h < 80.0f) return;

    float dt = prof_clampf(ed_ui_get_dt(), 0.0f, 0.25f);
    p->thermal_poll_accum_s += dt;
    if (p->thermal_poll_accum_s >= 1.0f) {
        p->thermal_poll_accum_s = 0.0f;
        ed_profiler_poll_thermal(p);
    }
    p->mem_poll_accum_s += dt;
    if (p->mem_poll_accum_s >= 0.5f) {
        p->mem_poll_accum_s = 0.0f;
        prof_poll_device_memory(p);
    }
    if (p->status_timer_s > 0.0f) {
        p->status_timer_s = fmaxf(0.0f, p->status_timer_s - dt);
    }

    const EdInput *in = ed_ui_get_input();
    const EdProfStats *st = ed_profiler_get_stats(p);

    ed_ui_push_id_str("ed_profiler");
    ed_ui_draw_rect(r, ED_UI_RAD_CARD, ED_COL_DOCK_BG, ED_COL_BORDER, 1.0f);
    ed_ui_push_clip((EdRect){ r.x + 1.0f, r.y + 1.0f, r.w - 2.0f, r.h - 2.0f });

    const float pad = 8.0f;
    float x = r.x + pad;
    float y = r.y + 6.0f;
    float w = r.w - pad * 2.0f;

    /* ---- Toolbar Row ---- */
    float tb_h = 20.0f;
    float cx = x;
    const char *const tab_lbls[ED_PROF_TAB_COUNT] = { "Overview", "Passes", "SLC/VRAM" };
    for (int ti = 0; ti < (int)ED_PROF_TAB_COUNT; ++ti) {
        float tw = (ti == 2) ? 82.0f : ((ti == 0) ? 74.0f : 64.0f);
        if (cx + tw > x + w * 0.55f) break;
        bool active = ((int)p->tab == ti);
        if (ed_ui_button_at((EdRect){ cx, y, tw, tb_h }, tab_lbls[ti],
                            active ? ED_BTN_PRIMARY : ED_BTN_GHOST)) {
            p->tab = (EdProfTab)ti;
        }
        cx += tw + 3.0f;
    }

    /* Right-aligned action buttons: Thermal badge | Pause | Mode | CSV | JSON | .gputrace */
    float rx = x + w;
    char cap_reason[ED_PROF_STATUS_MAX];
    bool can_cap = ed_profiler_can_capture(p, cap_reason, sizeof(cap_reason));
    const char *cap_lbl = p->capture_active ? "Stop Trace"
                        : (p->capture_armed ? "Armed..." : ".gputrace");
    float cap_w = 72.0f;
    rx -= cap_w;
    EdRect cap_r = { rx, y, cap_w, tb_h };
    EdBtnStyle cap_style = p->capture_active ? ED_BTN_DANGER
                         : (can_cap ? ED_BTN_PRIMARY : ED_BTN_DEFAULT);
    if (ed_ui_button_at(cap_r, cap_lbl, cap_style)) {
        ed_profiler_request_capture(p);
    }
    if (in && ed_ui_rect_contains(cap_r, in->mx, in->my) && !ed_ui_is_point_in_popup(in->mx, in->my)) {
        ed_ui_tooltip(cap_reason);
    }

    rx -= 44.0f + 3.0f;
    if (rx > cx + 4.0f && ed_ui_button_at((EdRect){ rx, y, 44.0f, tb_h }, "JSON", ED_BTN_DEFAULT)) {
        ed_profiler_export_json(p, NULL, NULL, 0u);
    }
    rx -= 38.0f + 3.0f;
    if (rx > cx + 4.0f && ed_ui_button_at((EdRect){ rx, y, 38.0f, tb_h }, "CSV", ED_BTN_DEFAULT)) {
        ed_profiler_export_csv(p, NULL, NULL, 0u);
    }
    rx -= 48.0f + 3.0f;
    if (rx > cx + 4.0f && ed_ui_button_at((EdRect){ rx, y, 48.0f, tb_h },
                                          p->paused ? "Resume" : "Pause",
                                          p->paused ? ED_BTN_PRIMARY : ED_BTN_DEFAULT)) {
        p->paused = !p->paused;
    }
    rx -= 52.0f + 3.0f;
    if (rx > cx + 4.0f) {
        const char *ml = (p->tl_mode == ED_PROF_TL_STACKED) ? "Stack" : "GPU/CPU";
        if (ed_ui_button_at((EdRect){ rx, y, 52.0f, tb_h }, ml, ED_BTN_GHOST)) {
            p->tl_mode = (p->tl_mode == ED_PROF_TL_STACKED) ? ED_PROF_TL_GPU_CPU : ED_PROF_TL_STACKED;
        }
    }
    rx -= 76.0f + 6.0f;
    if (rx > cx + 4.0f) {
        ed_profiler_draw_thermal_badge((EdRect){ rx, y + 1.0f, 76.0f, tb_h - 2.0f }, p->thermal);
    }
    y += tb_h + 5.0f;

    /* ---- Friendly Capture Hint / Transient Status Strip ---- */
    float foot_h = 14.0f;
    EdRect foot_r = { x, r.y + r.h - foot_h - 4.0f, w, foot_h };
    float body_bot = foot_r.y - 4.0f;

    /* ---- KPI Strip ---- */
    float kpi_h = 34.0f;
    if (y + kpi_h + 40.0f <= body_bot) {
        int ncols = (w >= 540.0f) ? 5 : 4;
        float gap = 4.0f;
        float kw = (w - gap * (float)(ncols - 1)) / (float)ncols;
        char v[48], s[32];

        snprintf(v, sizeof(v), "%.2f / %.2f", (double)st->gpu.p50_ms, (double)st->cpu.p50_ms);
        prof_draw_kpi_card((EdRect){ x, y, kw, kpi_h }, "P50 GPU/CPU", v, "ms",
                           st->frame.p50_ms > ED_PROF_BUDGET_120_MS ? ED_COL_WARN : ED_COL_TEXT_PRIMARY);

        snprintf(v, sizeof(v), "%.2f / %.2f", (double)st->frame.p95_ms, (double)st->frame.p99_ms);
        prof_draw_kpi_card((EdRect){ x + (kw + gap), y, kw, kpi_h }, "P95 / P99", v, "ms",
                           st->frame.p99_ms > ED_PROF_BUDGET_60_MS ? ED_COL_ERR
                           : (st->frame.p95_ms > ED_PROF_BUDGET_120_MS ? ED_COL_WARN : ED_COL_OK));

        snprintf(v, sizeof(v), "%.1f", (double)st->fps_1pct_low);
        snprintf(s, sizeof(s), "avg %.0f", (double)st->fps_avg);
        prof_draw_kpi_card((EdRect){ x + 2.0f * (kw + gap), y, kw, kpi_h }, "1% LOW FPS", v, s,
                           st->fps_1pct_low < 60.0f && st->sample_count > 0u ? ED_COL_ERR
                           : (st->fps_1pct_low < 110.0f && st->sample_count > 0u ? ED_COL_WARN : ED_COL_OK));

        snprintf(v, sizeof(v), "%u / %u", st->drops_120, st->drops_60);
        snprintf(s, sizeof(s), "of %u", st->sample_count);
        prof_draw_kpi_card((EdRect){ x + 3.0f * (kw + gap), y, kw, kpi_h }, "DROPS >8.3/>16.7", v, s,
                           st->drops_60 > 0u ? ED_COL_ERR : (st->drops_120 > 0u ? ED_COL_WARN : ED_COL_OK));

        if (ncols == 5) {
            EdProfSlcEstimate slc = ed_profiler_estimate_slc(p);
            char ws_s[20];
            prof_fmt_bytes(slc.working_set_bytes, ws_s, sizeof(ws_s));
            snprintf(s, sizeof(s), "%.0f%%", (double)(slc.residency_ratio * 100.0f));
            uint32_t sc = slc.status == ED_PROF_SLC_RESIDENT ? ED_COL_OK
                        : (slc.status == ED_PROF_SLC_TIGHT ? ED_COL_WARN : ED_COL_ERR);
            prof_draw_kpi_card((EdRect){ x + 4.0f * (kw + gap), y, kw, kpi_h }, "SLC / 24 MiB", ws_s, s, sc);
        }
        y += kpi_h + 6.0f;
    }

    /* ---- Body ---- */
    EdRect body = { x, y, w, fmaxf(0.0f, body_bot - y) };
    if (body.h >= 24.0f) {
        if (p->tab == ED_PROF_TAB_OVERVIEW) {
            bool split = (body.w >= 720.0f && body.h >= 120.0f);
            EdRect left = split ? (EdRect){ body.x, body.y, floorf(body.w * 0.62f) - 5.0f, body.h } : body;
            float slc_h = (!split && left.h >= 150.0f) ? 30.0f : 0.0f;
            float fl_h  = prof_clampf(left.h * 0.30f, 34.0f, 52.0f);
            float tl_h  = left.h - fl_h - slc_h - (slc_h > 0.0f ? 10.0f : 5.0f);
            if (tl_h < 32.0f) { tl_h = left.h * 0.55f; fl_h = left.h - tl_h - 4.0f; slc_h = 0.0f; }

            prof_draw_timeline(p, (EdRect){ left.x, left.y, left.w, tl_h }, st, in);
            prof_draw_flamegraph(p, (EdRect){ left.x, left.y + tl_h + 5.0f, left.w, fl_h }, st, in);
            if (slc_h > 0.0f) {
                prof_draw_slc_and_vram(p, (EdRect){ left.x, left.y + tl_h + fl_h + 10.0f, left.w, slc_h }, true);
            }
            if (split) {
                EdRect right = { left.x + left.w + 10.0f, body.y, body.w - left.w - 10.0f, body.h };
                prof_draw_slc_and_vram(p, right, false);
            }
        } else if (p->tab == ED_PROF_TAB_PASSES) {
            float fl_h = (body.h >= 180.0f) ? 42.0f : 0.0f;
            if (fl_h > 0.0f) {
                prof_draw_flamegraph(p, (EdRect){ body.x, body.y, body.w, fl_h }, st, in);
                prof_draw_passes_table(p, (EdRect){ body.x, body.y + fl_h + 6.0f, body.w, body.h - fl_h - 6.0f }, st, in);
            } else {
                prof_draw_passes_table(p, body, st, in);
            }
        } else {
            prof_draw_slc_and_vram(p, body, false);
        }
    }

    /* ---- Footer Status / MTL_CAPTURE_ENABLED Hint ---- */
    if (p->status_timer_s > 0.0f && p->status_msg[0] != '\0') {
        uint32_t sc = p->status_kind == ED_TOAST_ERR ? ED_COL_ERR
                    : (p->status_kind == ED_TOAST_WARN ? ED_COL_WARN
                    : (p->status_kind == ED_TOAST_OK ? ED_COL_OK : ED_COL_ACCENT));
        ed_ui_label_at(foot_r, p->status_msg, ED_FONT_UI_SM, sc, -1);
    } else if (!can_cap) {
        ed_ui_label_at(foot_r, cap_reason, ED_FONT_UI_SM, ED_COL_TEXT_MUTED, -1);
    } else {
        char hint[128];
        snprintf(hint, sizeof(hint), "White line = CPU  ·  Click timeline to pin  ·  Click pass to isolate%s",
                 p->isolated_pass >= 0 ? "  [ISOLATED]" : "");
        ed_ui_label_at(foot_r, hint, ED_FONT_UI_SM, ED_COL_TEXT_MUTED, -1);
    }

    ed_ui_pop_clip();
    ed_ui_pop_id();
}
