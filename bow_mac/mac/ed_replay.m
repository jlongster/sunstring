/*
 * bow Wave 9 — Deterministic `.keys` Input-Tape Recorder & Player (`ed_replay.m`)
 *
 * ObjC ARC + C23 (-std=c23 -fobjc-arc -O3 -Wall -Wextra -Werror).
 * Zero 3-lane vectors.
 */

#import <Foundation/Foundation.h>

#include "ed_replay.h"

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

static const uint64_t kFnvOffset = 14695981039346656037ULL;
static const uint64_t kFnvPrime  = 1099511628211ULL;
static uint64_t g_replay_tmp_seq = 0u;

/* -------------------------------------------------------------------------- */
/* 1. FNV-1a 64 & Small Helpers                                               */
/* -------------------------------------------------------------------------- */

uint64_t ed_replay_fnv1a64_mix(uint64_t hash, const void *data, size_t len) {
    if (!data || len == 0u) return hash;
    const uint8_t *p = (const uint8_t *)data;
    uint64_t h = hash;
    for (size_t i = 0u; i < len; ++i) {
        h ^= (uint64_t)p[i];
        h *= kFnvPrime;
    }
    return h;
}

uint64_t ed_replay_fnv1a64(const void *data, size_t len) {
    return ed_replay_fnv1a64_mix(kFnvOffset, data, len);
}

uint64_t ed_replay_frame_digest(const BowFrame *frame, uint64_t sim_digest) {
    uint64_t h = ed_replay_fnv1a64_mix(kFnvOffset, &sim_digest, sizeof(sim_digest));
    if (!frame) return h;
    /* Mix deterministic simulation-owned fields (excludes width/height/aspect). */
    h = ed_replay_fnv1a64_mix(h, &frame->player_x, sizeof(float) * 4u); /* px,py,pz,speed */
    h = ed_replay_fnv1a64_mix(h, &frame->yaw, sizeof(float) * 2u);      /* yaw,pitch */
    h = ed_replay_fnv1a64_mix(h, &frame->tick, sizeof(uint32_t) * 2u);  /* tick,flags */
    h = ed_replay_fnv1a64_mix(h, &frame->draw, sizeof(float) * 4u);     /* draw,twang,recoil,reload */
    h = ed_replay_fnv1a64_mix(h, &frame->score, sizeof(uint32_t) * 2u); /* score,last_hit */
    h = ed_replay_fnv1a64_mix(h, &frame->arrow_count, sizeof(uint32_t));
    h = ed_replay_fnv1a64_mix(h, &frame->arrow_kind, sizeof(uint32_t) * 5u);
    h = ed_replay_fnv1a64_mix(h, &frame->orrery_tier, sizeof(uint32_t));
    return h;
}

static void set_err(char *err, size_t cap, const char *fmt, ...)
    __attribute__((format(printf, 3, 4)));

static void set_err(char *err, size_t cap, const char *fmt, ...) {
    if (!err || cap == 0u) return;
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(err, cap, fmt, ap);
    va_end(ap);
}

static void set_status(EdReplay *r, bool is_err, const char *fmt, ...)
    __attribute__((format(printf, 3, 4)));

static void set_status(EdReplay *r, bool is_err, const char *fmt, ...) {
    if (!r) return;
    r->status_is_err = is_err;
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(r->status, sizeof(r->status), fmt, ap);
    va_end(ap);
}

static void copy_cstr(char *dst, size_t cap, const char *src) {
    if (!dst || cap == 0u) return;
    if (!src) { dst[0] = '\0'; return; }
    size_t n = strlen(src);
    if (n >= cap) n = cap - 1u;
    memcpy(dst, src, n);
    dst[n] = '\0';
}

static bool write_all(int fd, const void *data, size_t len) {
    const uint8_t *p = (const uint8_t *)data;
    size_t rem = len;
    while (rem > 0u) {
        ssize_t w = write(fd, p, rem);
        if (w < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        p += (size_t)w;
        rem -= (size_t)w;
    }
    return true;
}

static bool ensure_input_cap(EdReplay *r, uint32_t need) {
    if (need <= r->input_cap) return true;
    if (need > ED_REPLAY_MAX_TICKS) return false;
    uint32_t cap = r->input_cap > 0u ? r->input_cap : 4096u;
    while (cap < need) {
        cap = (cap > ED_REPLAY_MAX_TICKS / 2u) ? ED_REPLAY_MAX_TICKS : (cap * 2u);
    }
    BowInput *np = (BowInput *)realloc(r->inputs, (size_t)cap * sizeof(BowInput));
    if (!np) return false;
    r->inputs = np;
    r->input_cap = cap;
    return true;
}

static bool ensure_ckpt_cap(EdReplay *r, uint32_t need) {
    if (need <= r->ckpt_cap) return true;
    uint32_t cap = r->ckpt_cap > 0u ? r->ckpt_cap : 128u;
    while (cap < need) {
        if (cap > (1u << 20)) return false;
        cap *= 2u;
    }
    EdReplayCheckpoint *np = (EdReplayCheckpoint *)realloc(
        r->ckpts, (size_t)cap * sizeof(EdReplayCheckpoint));
    if (!np) return false;
    r->ckpts = np;
    r->ckpt_cap = cap;
    return true;
}

static uint64_t compute_payload_hash(const BowInput *inputs, uint32_t tick_count,
                                     const EdReplayCheckpoint *ckpts, uint32_t ckpt_count) {
    uint64_t h = kFnvOffset;
    if (tick_count > 0u && inputs) {
        h = ed_replay_fnv1a64_mix(h, inputs, (size_t)tick_count * sizeof(BowInput));
    }
    if (ckpt_count > 0u && ckpts) {
        h = ed_replay_fnv1a64_mix(h, ckpts, (size_t)ckpt_count * sizeof(EdReplayCheckpoint));
    }
    return h;
}

static void sync_next_ckpt(EdReplay *r, uint32_t after_tick) {
    uint32_t idx = 0u;
    while (idx < r->hdr.ckpt_count && r->ckpts[idx].tick <= after_tick) {
        ++idx;
    }
    r->next_ckpt_idx = idx;
}

static void reset_verify_state(EdReplay *r) {
    r->diverged = false;
    r->finished = false;
    r->ckpts_checked = 0u;
    r->ckpts_passed = 0u;
    r->div_count = 0u;
    r->first_div_tick = 0u;
    r->expected_digest = 0u;
    r->actual_digest = 0u;
    r->next_ckpt_idx = 0u;
}

/* -------------------------------------------------------------------------- */
/* 2. Lifecycle & Directory Scan                                              */
/* -------------------------------------------------------------------------- */

void ed_replay_init(EdReplay *r, const char *replays_dir) {
    if (!r) return;
    memset(r, 0, sizeof(*r));
    copy_cstr(r->dir, sizeof(r->dir),
              (replays_dir && replays_dir[0]) ? replays_dir : "assets/replays");
    copy_cstr(r->save_name, sizeof(r->save_name), "session");
    r->hdr.magic = ED_REPLAY_MAGIC;
    r->hdr.version = ED_REPLAY_VERSION;
    r->hdr.input_stride = (uint32_t)sizeof(BowInput);
    r->hdr.ckpt_interval = ED_REPLAY_CKPT_INTERVAL;
    r->hdr.fixed_hz = ED_REPLAY_DEFAULT_HZ;
    r->speed = 1.0f;
    r->stop_on_diverge = true;
    r->selected_file = -1;
}

void ed_replay_shutdown(EdReplay *r) {
    if (!r) return;
    free(r->inputs);
    free(r->ckpts);
    r->inputs = NULL;
    r->ckpts = NULL;
    r->input_cap = 0u;
    r->ckpt_cap = 0u;
    r->hdr.tick_count = 0u;
    r->hdr.ckpt_count = 0u;
    r->mode = ED_REPLAY_IDLE;
}

void ed_replay_clear(EdReplay *r) {
    if (!r) return;
    r->mode = ED_REPLAY_IDLE;
    r->paused = false;
    r->step_once_req = false;
    r->scrub_pending = false;
    r->cursor = 0u;
    r->step_accum = 0.0f;
    r->hdr.tick_count = 0u;
    r->hdr.ckpt_count = 0u;
    r->hdr.initial_digest = 0u;
    r->hdr.payload_fnv1a = 0u;
    r->active_path[0] = '\0';
    reset_verify_state(r);
}

static int cmp_file_entry(const void *a, const void *b) {
    const EdReplayFileEntry *fa = (const EdReplayFileEntry *)a;
    const EdReplayFileEntry *fb = (const EdReplayFileEntry *)b;
    return strcasecmp(fa->name, fb->name);
}

bool ed_replay_peek_header(const char *path, EdReplayHeader *out_hdr) {
    if (!path || !path[0] || !out_hdr) return false;
    int fd = open(path, O_RDONLY);
    if (fd < 0) return false;
    EdReplayHeader h;
    ssize_t n = read(fd, &h, sizeof(h));
    close(fd);
    if (n != (ssize_t)sizeof(h)) return false;
    if (h.magic != ED_REPLAY_MAGIC || h.version != ED_REPLAY_VERSION ||
        h.input_stride != (uint32_t)sizeof(BowInput)) {
        return false;
    }
    *out_hdr = h;
    return true;
}

uint32_t ed_replay_scan_dir(EdReplay *r) {
    if (!r) return 0u;
    r->file_count = 0u;
    r->selected_file = -1;
    @autoreleasepool {
        NSString *nsDir = [NSString stringWithUTF8String:r->dir];
        if (!nsDir) return 0u;
        NSArray<NSString *> *entries =
            [[NSFileManager defaultManager] contentsOfDirectoryAtPath:nsDir error:nil];
        if (!entries) return 0u;
        for (NSString *fn in entries) {
            if (r->file_count >= ED_REPLAY_MAX_FILES) break;
            if (![fn hasSuffix:@".keys"]) continue;
            NSString *full = [nsDir stringByAppendingPathComponent:fn];
            EdReplayHeader h;
            if (!ed_replay_peek_header(full.UTF8String, &h)) continue;
            EdReplayFileEntry *e = &r->files[r->file_count++];
            memset(e, 0, sizeof(*e));
            copy_cstr(e->name, sizeof(e->name), fn.UTF8String);
            copy_cstr(e->path, sizeof(e->path), full.UTF8String);
            e->tick_count = h.tick_count;
            e->ckpt_count = h.ckpt_count;
            e->seed = h.seed;
        }
    }
    if (r->file_count > 1u) {
        qsort(r->files, r->file_count, sizeof(EdReplayFileEntry), cmp_file_entry);
    }
    if (r->file_count > 0u) r->selected_file = 0;
    return r->file_count;
}

/* -------------------------------------------------------------------------- */
/* 3. Atomic `.keys` Save / Load                                              */
/* -------------------------------------------------------------------------- */

bool ed_replay_save(EdReplay *r, const char *path, char *err, size_t err_cap) {
    if (!r || !path || !path[0]) {
        set_err(err, err_cap, "null replay or path");
        return false;
    }
    if (r->hdr.tick_count == 0u) {
        set_err(err, err_cap, "tape is empty");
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
            if (![[NSFileManager defaultManager] createDirectoryAtPath:dir
                                           withIntermediateDirectories:YES
                                                            attributes:nil
                                                                 error:&mkErr]) {
                set_err(err, err_cap, "mkdir failed: %s",
                        mkErr.localizedDescription.UTF8String ?: "unknown");
                return false;
            }
        }
    }

    r->hdr.magic = ED_REPLAY_MAGIC;
    r->hdr.version = ED_REPLAY_VERSION;
    r->hdr.input_stride = (uint32_t)sizeof(BowInput);
    if (r->hdr.ckpt_interval == 0u) r->hdr.ckpt_interval = ED_REPLAY_CKPT_INTERVAL;
    if (r->hdr.fixed_hz == 0u) r->hdr.fixed_hz = ED_REPLAY_DEFAULT_HZ;
    r->hdr.payload_fnv1a = compute_payload_hash(r->inputs, r->hdr.tick_count,
                                                r->ckpts, r->hdr.ckpt_count);

    char tmp[600];
    uint64_t seq = ++g_replay_tmp_seq;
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

    size_t in_bytes = (size_t)r->hdr.tick_count * sizeof(BowInput);
    size_t ck_bytes = (size_t)r->hdr.ckpt_count * sizeof(EdReplayCheckpoint);
    bool ok = write_all(fd, &r->hdr, sizeof(r->hdr)) &&
              (in_bytes == 0u || write_all(fd, r->inputs, in_bytes)) &&
              (ck_bytes == 0u || write_all(fd, r->ckpts, ck_bytes));
    if (!ok) {
        int e = errno;
        close(fd);
        unlink(tmp);
        set_err(err, err_cap, "write failed: %s", strerror(e));
        return false;
    }

#ifdef F_FULLFSYNC
    if (fcntl(fd, F_FULLFSYNC) != 0) (void)fsync(fd);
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
    copy_cstr(r->active_path, sizeof(r->active_path), path);
    return true;
}

bool ed_replay_load(EdReplay *r, const char *path, char *err, size_t err_cap) {
    if (!r || !path || !path[0]) {
        set_err(err, err_cap, "null replay or path");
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
        size_t len = (size_t)data.length;
        if (len < sizeof(EdReplayHeader)) {
            set_err(err, err_cap, "file too small (%zu B)", len);
            return false;
        }
        const uint8_t *bytes = (const uint8_t *)data.bytes;
        EdReplayHeader h;
        memcpy(&h, bytes, sizeof(h));
        if (h.magic != ED_REPLAY_MAGIC) {
            set_err(err, err_cap, "bad magic 0x%08X", h.magic);
            return false;
        }
        if (h.version != ED_REPLAY_VERSION) {
            set_err(err, err_cap, "unsupported version %u", h.version);
            return false;
        }
        if (h.input_stride != (uint32_t)sizeof(BowInput)) {
            set_err(err, err_cap, "bad input stride %u", h.input_stride);
            return false;
        }
        if (h.tick_count > ED_REPLAY_MAX_TICKS || h.ckpt_count > ED_REPLAY_MAX_TICKS + 1u) {
            set_err(err, err_cap, "tape exceeds cap (%u ticks, %u ckpts)",
                    h.tick_count, h.ckpt_count);
            return false;
        }
        size_t in_bytes = (size_t)h.tick_count * sizeof(BowInput);
        size_t ck_bytes = (size_t)h.ckpt_count * sizeof(EdReplayCheckpoint);
        size_t expect = sizeof(EdReplayHeader) + in_bytes + ck_bytes;
        if (len != expect) {
            set_err(err, err_cap, "size mismatch (%zu != %zu)", len, expect);
            return false;
        }

        const uint8_t *in_src = bytes + sizeof(EdReplayHeader);
        const uint8_t *ck_src = in_src + in_bytes;
        uint64_t got_hash = kFnvOffset;
        if (in_bytes > 0u) got_hash = ed_replay_fnv1a64_mix(got_hash, in_src, in_bytes);
        if (ck_bytes > 0u) got_hash = ed_replay_fnv1a64_mix(got_hash, ck_src, ck_bytes);
        if (got_hash != h.payload_fnv1a) {
            set_err(err, err_cap, "FNV-1a mismatch (corrupt .keys)");
            return false;
        }

        if (!ensure_input_cap(r, h.tick_count) || !ensure_ckpt_cap(r, h.ckpt_count)) {
            set_err(err, err_cap, "out of memory");
            return false;
        }
        if (in_bytes > 0u) memcpy(r->inputs, in_src, in_bytes);
        if (ck_bytes > 0u) memcpy(r->ckpts, ck_src, ck_bytes);

        r->hdr = h;
        r->mode = ED_REPLAY_IDLE;
        r->paused = false;
        r->step_once_req = false;
        r->scrub_pending = false;
        r->cursor = 0u;
        r->step_accum = 0.0f;
        reset_verify_state(r);
        copy_cstr(r->active_path, sizeof(r->active_path), path);
        return true;
    }
}

/* -------------------------------------------------------------------------- */
/* 4. Recording & Playback                                                    */
/* -------------------------------------------------------------------------- */

bool ed_replay_record_begin(EdReplay *r, const EdReplayMeta *meta) {
    if (!r) return false;
    ed_replay_clear(r);
    r->hdr.magic = ED_REPLAY_MAGIC;
    r->hdr.version = ED_REPLAY_VERSION;
    r->hdr.input_stride = (uint32_t)sizeof(BowInput);
    if (meta) {
        r->hdr.abi_version = meta->abi_version;
        r->hdr.seed = meta->seed;
        r->hdr.initial_horde = meta->initial_horde;
        r->hdr.flags = meta->flags;
        r->hdr.ckpt_interval = meta->ckpt_interval > 0u ? meta->ckpt_interval : ED_REPLAY_CKPT_INTERVAL;
        r->hdr.fixed_hz = meta->fixed_hz > 0u ? meta->fixed_hz : ED_REPLAY_DEFAULT_HZ;
        r->hdr.initial_digest = meta->initial_digest;
    } else {
        r->hdr.ckpt_interval = ED_REPLAY_CKPT_INTERVAL;
        r->hdr.fixed_hz = ED_REPLAY_DEFAULT_HZ;
    }
    if (!ensure_input_cap(r, 4096u) || !ensure_ckpt_cap(r, 64u)) {
        set_status(r, true, "OOM starting recording");
        return false;
    }
    r->mode = ED_REPLAY_RECORDING;
    set_status(r, false, "Recording (seed=%u, ckpt=%u)", r->hdr.seed, r->hdr.ckpt_interval);
    return true;
}

static bool push_ckpt(EdReplay *r, uint32_t tick, uint32_t flags, uint64_t digest) {
    if (r->hdr.ckpt_count > 0u && r->ckpts[r->hdr.ckpt_count - 1u].tick == tick) {
        r->ckpts[r->hdr.ckpt_count - 1u].flags |= flags;
        r->ckpts[r->hdr.ckpt_count - 1u].digest = digest;
        return true;
    }
    if (!ensure_ckpt_cap(r, r->hdr.ckpt_count + 1u)) return false;
    EdReplayCheckpoint *c = &r->ckpts[r->hdr.ckpt_count++];
    c->tick = tick;
    c->flags = flags;
    c->digest = digest;
    return true;
}

bool ed_replay_record_tick(EdReplay *r, const BowInput *in, uint64_t post_step_digest) {
    if (!r || !in || r->mode != ED_REPLAY_RECORDING) return false;
    if (r->hdr.tick_count >= ED_REPLAY_MAX_TICKS) {
        ed_replay_record_end(r, post_step_digest);
        set_status(r, true, "Tape cap reached (%u ticks)", ED_REPLAY_MAX_TICKS);
        return false;
    }
    if (!ensure_input_cap(r, r->hdr.tick_count + 1u)) {
        set_status(r, true, "OOM recording tick %u", r->hdr.tick_count);
        return false;
    }
    r->inputs[r->hdr.tick_count++] = *in;
    r->cursor = r->hdr.tick_count;
    uint32_t iv = r->hdr.ckpt_interval > 0u ? r->hdr.ckpt_interval : ED_REPLAY_CKPT_INTERVAL;
    if ((r->hdr.tick_count % iv) == 0u) {
        (void)push_ckpt(r, r->hdr.tick_count, ED_REPLAY_CKPT_PERIODIC, post_step_digest);
    }
    return true;
}

void ed_replay_record_end(EdReplay *r, uint64_t final_digest) {
    if (!r || r->mode != ED_REPLAY_RECORDING) return;
    if (r->hdr.tick_count > 0u && final_digest != 0u) {
        (void)push_ckpt(r, r->hdr.tick_count, ED_REPLAY_CKPT_FINAL, final_digest);
    }
    r->hdr.payload_fnv1a = compute_payload_hash(r->inputs, r->hdr.tick_count,
                                                r->ckpts, r->hdr.ckpt_count);
    r->mode = ED_REPLAY_IDLE;
    r->cursor = 0u;
    set_status(r, false, "Recorded %u ticks (%u ckpts)", r->hdr.tick_count, r->hdr.ckpt_count);
}

bool ed_replay_play_begin(EdReplay *r, uint64_t initial_digest) {
    if (!r || r->hdr.tick_count == 0u || !r->inputs) return false;
    r->mode = ED_REPLAY_PLAYING;
    r->paused = false;
    r->step_once_req = false;
    r->scrub_pending = false;
    r->cursor = 0u;
    r->step_accum = 0.0f;
    reset_verify_state(r);

    if (r->hdr.initial_digest != 0u && initial_digest != 0u &&
        initial_digest != r->hdr.initial_digest) {
        r->diverged = true;
        r->div_count = 1u;
        r->first_div_tick = 0u;
        r->expected_digest = r->hdr.initial_digest;
        r->actual_digest = initial_digest;
        if (r->stop_on_diverge) r->paused = true;
        set_status(r, true, "DIVERGED at tick 0 (initial state)");
    } else {
        set_status(r, false, "Playing %u ticks", r->hdr.tick_count);
    }
    return true;
}

void ed_replay_play_stop(EdReplay *r) {
    if (!r) return;
    if (r->mode == ED_REPLAY_PLAYING) {
        r->mode = ED_REPLAY_IDLE;
        r->paused = false;
        r->step_once_req = false;
        r->step_accum = 0.0f;
    }
}

uint32_t ed_replay_steps_for_frame(EdReplay *r) {
    if (!r || r->mode != ED_REPLAY_PLAYING || r->finished) return 0u;
    if (r->paused) {
        if (r->step_once_req) {
            r->step_once_req = false;
            return 1u;
        }
        return 0u;
    }
    float spd = (isfinite(r->speed) && r->speed > 0.0f) ? r->speed : 1.0f;
    if (spd > 8.0f) spd = 8.0f;
    r->step_accum += spd;
    uint32_t n = (uint32_t)floorf(r->step_accum);
    r->step_accum -= (float)n;
    return n;
}

bool ed_replay_play_next(EdReplay *r, BowInput *out_in) {
    if (!r || !out_in || r->mode != ED_REPLAY_PLAYING || !r->inputs) return false;
    if (r->cursor >= r->hdr.tick_count) {
        if (r->loop && r->hdr.tick_count > 0u) {
            r->cursor = 0u;
            r->scrub_target = 0u;
            r->scrub_pending = true;
            reset_verify_state(r);
        } else {
            r->finished = true;
            r->paused = true;
            return false;
        }
    }
    *out_in = r->inputs[r->cursor++];
    return true;
}

bool ed_replay_play_verify(EdReplay *r, uint64_t post_step_digest) {
    if (!r || r->mode != ED_REPLAY_PLAYING) return true;
    uint32_t tick = r->cursor; /* 1-based completed tick */
    while (r->next_ckpt_idx < r->hdr.ckpt_count &&
           r->ckpts[r->next_ckpt_idx].tick < tick) {
        r->next_ckpt_idx++;
    }
    if (r->next_ckpt_idx >= r->hdr.ckpt_count ||
        r->ckpts[r->next_ckpt_idx].tick != tick) {
        return true;
    }
    const EdReplayCheckpoint *c = &r->ckpts[r->next_ckpt_idx++];
    r->ckpts_checked++;
    if (c->digest == post_step_digest) {
        r->ckpts_passed++;
        if (tick == r->hdr.tick_count && !r->diverged) {
            set_status(r, false, "MATCH: %u/%u ckpts verified",
                       r->ckpts_passed, r->hdr.ckpt_count);
        }
        return true;
    }
    r->div_count++;
    if (!r->diverged) {
        r->diverged = true;
        r->first_div_tick = tick;
        r->expected_digest = c->digest;
        r->actual_digest = post_step_digest;
        set_status(r, true, "DIVERGED @ tick %u", tick);
        if (r->stop_on_diverge) r->paused = true;
    }
    return false;
}

void ed_replay_set_paused(EdReplay *r, bool paused) {
    if (!r) return;
    r->paused = paused;
    if (!paused) r->step_once_req = false;
}

void ed_replay_step_once(EdReplay *r) {
    if (!r || r->mode != ED_REPLAY_PLAYING) return;
    r->paused = true;
    r->step_once_req = true;
}

void ed_replay_set_speed(EdReplay *r, float speed) {
    if (!r || !isfinite(speed)) return;
    if (speed < 0.1f) speed = 0.1f;
    if (speed > 8.0f) speed = 8.0f;
    r->speed = speed;
    r->step_accum = 0.0f;
}

void ed_replay_scrub(EdReplay *r, uint32_t target_tick) {
    if (!r) return;
    if (target_tick > r->hdr.tick_count) target_tick = r->hdr.tick_count;
    r->cursor = target_tick;
    r->finished = (target_tick >= r->hdr.tick_count && r->hdr.tick_count > 0u);
    r->scrub_target = target_tick;
    r->scrub_pending = true;
    r->step_accum = 0.0f;
    sync_next_ckpt(r, target_tick);
}

bool ed_replay_consume_scrub(EdReplay *r, uint32_t *out_tick) {
    if (!r || !r->scrub_pending) return false;
    r->scrub_pending = false;
    if (out_tick) *out_tick = r->scrub_target;
    return true;
}

float ed_replay_duration_s(const EdReplay *r) {
    if (!r || r->hdr.tick_count == 0u) return 0.0f;
    float hz = r->hdr.fixed_hz > 0u ? (float)r->hdr.fixed_hz : (float)ED_REPLAY_DEFAULT_HZ;
    return (float)r->hdr.tick_count / hz;
}

float ed_replay_cursor_s(const EdReplay *r) {
    if (!r) return 0.0f;
    float hz = r->hdr.fixed_hz > 0u ? (float)r->hdr.fixed_hz : (float)ED_REPLAY_DEFAULT_HZ;
    return (float)r->cursor / hz;
}

/* -------------------------------------------------------------------------- */
/* 5. Compact ed_ui Panel Widget Block                                        */
/* -------------------------------------------------------------------------- */

static void sanitize_stem(char *dst, size_t cap, const char *src) {
    size_t j = 0u;
    if (src) {
        for (size_t i = 0u; src[i] && j + 1u < cap; ++i) {
            unsigned char c = (unsigned char)src[i];
            if (isalnum(c) || c == '_' || c == '-') dst[j++] = (char)c;
            else if (c == ' ') dst[j++] = '_';
        }
    }
    dst[j] = '\0';
    if (j == 0u) copy_cstr(dst, cap, "session");
}

EdReplayPanelAction ed_replay_draw_panel(EdReplay *r, const EdReplayPanelCtx *ctx) {
    if (!r) return ED_REPLAY_ACT_NONE;
    EdReplayPanelAction act = ED_REPLAY_ACT_NONE;

    ed_ui_push_id_str("ed_replay");
    if (!ed_ui_section("Replay & Determinism", false)) {
        ed_ui_pop_id();
        return act;
    }

    /* Status badge + time readout */
    const char *badge = "IDLE";
    uint32_t b_bg = ED_COL_RAISED;
    uint32_t b_fg = ED_COL_TEXT_SECONDARY;
    if (r->mode == ED_REPLAY_RECORDING) {
        badge = "REC"; b_bg = 0x44F87171u; b_fg = ED_COL_ERR;
    } else if (r->diverged) {
        badge = "DIVERGED"; b_bg = 0x44F87171u; b_fg = ED_COL_ERR;
    } else if (r->mode == ED_REPLAY_PLAYING && r->paused) {
        badge = r->finished ? "DONE" : "PAUSED";
        b_bg = 0x33FBBF24u; b_fg = ED_COL_WARN;
    } else if (r->mode == ED_REPLAY_PLAYING) {
        badge = "PLAY"; b_bg = 0x3334D399u; b_fg = ED_COL_OK;
    } else if (r->ckpts_checked > 0u && r->ckpts_passed == r->ckpts_checked) {
        badge = "MATCH"; b_bg = 0x3334D399u; b_fg = ED_COL_OK;
    }

    static const float kHdrW[2] = { 0.36f, 0.64f };
    ed_ui_row_begin(2, kHdrW);
    ed_ui_badge(badge, b_bg, b_fg);
    ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_SECONDARY,
                    "%u/%u (%.1f/%.1fs)",
                    r->cursor, r->hdr.tick_count,
                    (double)ed_replay_cursor_s(r), (double)ed_replay_duration_s(r));
    ed_ui_row_end();

    /* Transport row */
    static const float kTrW[3] = { 0.34f, 0.38f, 0.28f };
    ed_ui_row_begin(3, kTrW);
    if (r->mode == ED_REPLAY_RECORDING) {
        if (ed_ui_button("Stop Rec", ED_BTN_DANGER)) {
            uint64_t fin = 0u;
            if (ctx && ctx->on_stop) ctx->on_stop(ctx->user, ED_REPLAY_RECORDING, &fin);
            ed_replay_record_end(r, fin);
            act = ED_REPLAY_ACT_REC_STOP;
        }
    } else {
        if (ed_ui_button("Record", ED_BTN_DANGER)) {
            EdReplayMeta meta = ctx ? ctx->current_meta : (EdReplayMeta){0};
            bool ok = true;
            if (ctx && ctx->on_start_record) ok = ctx->on_start_record(ctx->user, &meta);
            if (ok && ed_replay_record_begin(r, &meta)) {
                act = ED_REPLAY_ACT_REC_START;
            }
        }
    }

    if (r->mode == ED_REPLAY_PLAYING) {
        if (ed_ui_button(r->paused ? "Resume" : "Pause", ED_BTN_PRIMARY)) {
            if (r->finished) {
                uint64_t init_d = 0u;
                bool ok = true;
                if (ctx && ctx->on_start_play) ok = ctx->on_start_play(ctx->user, &r->hdr, &init_d);
                if (ok && ed_replay_play_begin(r, init_d)) act = ED_REPLAY_ACT_PLAY_START;
            } else {
                ed_replay_set_paused(r, !r->paused);
            }
        }
    } else {
        bool has_tape = (r->hdr.tick_count > 0u && r->mode == ED_REPLAY_IDLE);
        if (ed_ui_button("Play", has_tape ? ED_BTN_PRIMARY : ED_BTN_GHOST) && has_tape) {
            uint64_t init_d = 0u;
            bool ok = true;
            if (ctx && ctx->on_start_play) ok = ctx->on_start_play(ctx->user, &r->hdr, &init_d);
            if (ok && ed_replay_play_begin(r, init_d)) act = ED_REPLAY_ACT_PLAY_START;
        }
    }

    if (r->mode == ED_REPLAY_PLAYING && r->paused && !r->finished) {
        if (ed_ui_button("Step", ED_BTN_DEFAULT)) ed_replay_step_once(r);
    } else if (r->mode == ED_REPLAY_PLAYING) {
        if (ed_ui_button("Stop", ED_BTN_GHOST)) {
            uint64_t dummy = 0u;
            if (ctx && ctx->on_stop) ctx->on_stop(ctx->user, ED_REPLAY_PLAYING, &dummy);
            ed_replay_play_stop(r);
            act = ED_REPLAY_ACT_PLAY_STOP;
        }
    } else {
        if (ed_ui_button("Clear", ED_BTN_GHOST)) ed_replay_clear(r);
    }
    ed_ui_row_end();

    /* Checkpoint / divergence strip */
    EdRect bar = ed_ui_next_rect(10.0f);
    ed_ui_draw_rect(bar, 3.0f, ED_COL_INPUT_WELL, ED_COL_BORDER, 1.0f);
    if (r->hdr.tick_count > 0u && bar.w > 4.0f) {
        float inv_n = 1.0f / (float)r->hdr.tick_count;
        float frac = fminf(1.0f, (float)r->cursor * inv_n);
        EdRect fill = { bar.x + 1.0f, bar.y + 1.0f, (bar.w - 2.0f) * frac, bar.h - 2.0f };
        ed_ui_draw_rect(fill, 2.0f,
                        r->diverged ? 0x55F87171u : 0x445E9EFFu, 0u, 0.0f);
        for (uint32_t i = 0u; i < r->hdr.ckpt_count; ++i) {
            float tx = bar.x + 1.0f + (bar.w - 2.0f) * ((float)r->ckpts[i].tick * inv_n);
            uint32_t col = (r->ckpts[i].tick <= r->cursor && r->ckpts_checked > 0u)
                ? ED_COL_OK : ED_COL_TEXT_MUTED;
            if (r->diverged && r->ckpts[i].tick >= r->first_div_tick) col = ED_COL_ERR;
            ed_ui_draw_line((EdVec2){ tx, bar.y + 2.0f },
                            (EdVec2){ tx, bar.y + bar.h - 2.0f }, 1.0f, col, false);
        }
        float px = bar.x + 1.0f + (bar.w - 2.0f) * frac;
        ed_ui_draw_line((EdVec2){ px, bar.y }, (EdVec2){ px, bar.y + bar.h },
                        2.0f, ED_COL_GOLD, false);
    }

    /* Scrub slider */
    if (r->hdr.tick_count > 0u && r->mode != ED_REPLAY_RECORDING) {
        int32_t cur = (int32_t)r->cursor;
        uint32_t ev = ed_ui_slider_i32("Tick", &cur, 0, (int32_t)r->hdr.tick_count, 0);
        if (ev & ED_EDIT_CHANGED) {
            ed_replay_scrub(r, (uint32_t)(cur < 0 ? 0 : cur));
            if (ctx && ctx->on_scrub) ctx->on_scrub(ctx->user, r->cursor);
            act = ED_REPLAY_ACT_SCRUB;
        }
    }

    /* Speed chips */
    static const float kSpeeds[5] = { 0.25f, 0.5f, 1.0f, 2.0f, 4.0f };
    static const char *const kSpdLbl[5] = { ".25x", ".5x", "1x", "2x", "4x" };
    ed_ui_row_begin(5, NULL);
    for (int i = 0; i < 5; ++i) {
        bool sel = fabsf(r->speed - kSpeeds[i]) < 0.02f;
        if (ed_ui_chip(kSpdLbl[i], sel)) ed_replay_set_speed(r, kSpeeds[i]);
    }
    ed_ui_row_end();

    static const float kOptW[2] = { 0.42f, 0.58f };
    ed_ui_row_begin(2, kOptW);
    (void)ed_ui_checkbox("Loop", &r->loop);
    (void)ed_ui_checkbox("Stop on Div", &r->stop_on_diverge);
    ed_ui_row_end();

    /* Determinism readout */
    ed_ui_label_fmt(ED_FONT_MONO,
                    r->diverged ? ED_COL_ERR : ED_COL_TEXT_SECONDARY,
                    "seed=%u  ckpts=%u/%u (ok %u)",
                    r->hdr.seed, r->ckpts_checked, r->hdr.ckpt_count, r->ckpts_passed);
    if (r->diverged) {
        ed_ui_label_fmt(ED_FONT_MONO, ED_COL_ERR,
                        "1st div @ %u (n=%u)", r->first_div_tick, r->div_count);
        ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_MUTED,
                        "exp %016llx", (unsigned long long)r->expected_digest);
        ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_MUTED,
                        "got %016llx", (unsigned long long)r->actual_digest);
    }

    /* Save row */
    ed_ui_separator();
    static const float kSaveW[3] = { 0.52f, 0.24f, 0.24f };
    ed_ui_row_begin(3, kSaveW);
    (void)ed_ui_input_text("##rp_name", r->save_name, sizeof(r->save_name), "tape name");
    if (ed_ui_button("Save", r->hdr.tick_count > 0u ? ED_BTN_DEFAULT : ED_BTN_GHOST)) {
        char stem[64], path[600], ebuf[128] = {0};
        sanitize_stem(stem, sizeof(stem), r->save_name);
        snprintf(path, sizeof(path), "%s/%s.keys", r->dir, stem);
        if (ed_replay_save(r, path, ebuf, sizeof(ebuf))) {
            set_status(r, false, "Saved %s.keys", stem);
            ed_ui_toast(ED_TOAST_OK, "Saved %s.keys", stem);
            (void)ed_replay_scan_dir(r);
            act = ED_REPLAY_ACT_SAVED;
        } else {
            set_status(r, true, "%s", ebuf);
        }
    }
    if (ed_ui_button("Scan", ED_BTN_GHOST)) {
        uint32_t n = ed_replay_scan_dir(r);
        set_status(r, false, "Found %u .keys tapes", n);
    }
    ed_ui_row_end();

    /* Saved `.keys` list */
    if (r->file_count > 0u) {
        const float row_h = 20.0f;
        float vh = fminf(88.0f, (float)r->file_count * row_h + 4.0f);
        const EdInput *in = ed_ui_get_input();
        EdListRange lr = ed_ui_list_begin("##rp_files", (int)r->file_count, row_h, vh);
        for (int32_t i = lr.first; i < lr.last && (uint32_t)i < r->file_count; ++i) {
            const EdReplayFileEntry *e = &r->files[i];
            bool sel = (i == r->selected_file);
            EdRect rr = ed_ui_next_rect(row_h);
            bool hov = in && ed_ui_rect_contains(rr, in->mx, in->my);
            if (sel) ed_ui_draw_rect(rr, 3.0f, 0x335E9EFFu, ED_COL_ACCENT, 1.0f);
            else if (hov) ed_ui_draw_rect(rr, 3.0f, ED_COL_HOVER, 0u, 0.0f);
            if (hov && (in->pressed & ED_MB_LEFT)) {
                r->selected_file = i;
                if (in->clicks >= 2u) {
                    char ebuf[128] = {0};
                    if (ed_replay_load(r, e->path, ebuf, sizeof(ebuf))) {
                        set_status(r, false, "Loaded %s (%u t)", e->name, r->hdr.tick_count);
                        act = ED_REPLAY_ACT_LOADED;
                    } else {
                        set_status(r, true, "%s", ebuf);
                    }
                }
            }
            char meta[24];
            snprintf(meta, sizeof(meta), "%ut", e->tick_count);
            float mw = ed_ui_measure_text(meta, ED_FONT_MONO) + 6.0f;
            ed_ui_label_at((EdRect){ rr.x + 5.0f, rr.y, fmaxf(10.0f, rr.w - mw - 8.0f), rr.h },
                           e->name, ED_FONT_MONO,
                           sel ? ED_COL_TEXT_PRIMARY : ED_COL_TEXT_SECONDARY, -1);
            ed_ui_label_at((EdRect){ rr.x + rr.w - mw - 3.0f, rr.y, mw, rr.h },
                           meta, ED_FONT_MONO, ED_COL_TEXT_MUTED, 1);
        }
        ed_ui_list_end();

        if (r->selected_file >= 0 && (uint32_t)r->selected_file < r->file_count) {
            if (ed_ui_button("Load Selected", ED_BTN_DEFAULT)) {
                const EdReplayFileEntry *e = &r->files[r->selected_file];
                char ebuf[128] = {0};
                if (ed_replay_load(r, e->path, ebuf, sizeof(ebuf))) {
                    set_status(r, false, "Loaded %s (%u t)", e->name, r->hdr.tick_count);
                    ed_ui_toast(ED_TOAST_INFO, "Loaded %s", e->name);
                    act = ED_REPLAY_ACT_LOADED;
                } else {
                    set_status(r, true, "%s", ebuf);
                }
            }
        }
    }

    if (r->status[0]) {
        ed_ui_label(r->status, ED_FONT_UI_SM,
                    r->status_is_err ? ED_COL_ERR : ED_COL_TEXT_MUTED);
    }

    ed_ui_pop_id();
    return act;
}
