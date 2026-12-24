/*
 * bow Wave 8 — Unified 128-Step Undo/Redo Ring & 16 MiB Circular Arena
 *
 * Pure C23 (-std=c23 -O3 -Wall -Wextra -Werror). Zero 3-lane vectors.
 *
 * Features:
 *   - 128-step ring of 80 B EdUndoEntry headers + 16 MiB contiguous-slice
 *     circular payload arena (each entry's before+after live in one 8 B-aligned
 *     contiguous span so EdUndoApplyFn receives direct pointers with zero copy).
 *   - Compound transactions (ed_tx_begin / ed_tx_push_sub / ed_tx_commit /
 *     ed_tx_cancel): drops no-ops, clears redo tail, replays subs in reverse on
 *     undo and forward on redo.
 *   - Drag/nudge coalescing within ED_UNDO_COALESCE_MS (400 ms) on matching
 *     non-zero coalesce_key (never coalesces across a save point or undo/redo).
 *   - Per-domain monotonic saved_seq dirty-dot tracking (exact across undo,
 *     redo, branching, and ring eviction).
 *   - Isolated PIE ring (ed_undo_pie_begin / ed_undo_pie_end) with optional
 *     per-domain ED_OP_COMPOUND folding on Keep Changes.
 *   - Zero leaks: all buffers freed in ed_undo_shutdown().
 */

#include "ed_core.h"

#include <stdlib.h>
#include <string.h>

#ifdef __APPLE__
#include <mach/mach_time.h>
#else
#include <time.h>
#endif

/* Internal PIE hooks consumed by ed_core.m */
void     ed_undo_pie_begin(void);
uint32_t ed_undo_pie_end(bool keep_changes);

#define ED_PIE_ARENA_B (4u * 1024u * 1024u)

typedef struct EdUndoSubHdr { /* 24 B, 8 B-aligned */
    uint64_t target_uid;
    uint32_t dirty_mask;
    uint32_t len;
    uint8_t  op;
    uint8_t  domain;
    uint16_t pad0;
    uint32_t pad1;
} EdUndoSubHdr;

ED_SA(sizeof(EdUndoSubHdr) == 24, "EdUndoSubHdr");

typedef struct EdUndoRing {
    EdUndoEntry entries[ED_MAX_UNDO];
    uint64_t    prev_dom_seq[ED_MAX_UNDO];
    uint32_t    span_off[ED_MAX_UNDO];
    uint32_t    span_len[ED_MAX_UNDO];
    uint32_t    head;        /* oldest slot index */
    uint32_t    count;       /* total valid entries (undo + redo) */
    uint32_t    cursor;      /* undoable count (0..count) */
    uint8_t    *arena;
    uint32_t    arena_cap;
    uint32_t    arena_write;
    uint64_t    next_seq;
    uint64_t    cur_seq[ED_DOM_COUNT];
    uint64_t    saved_seq[ED_DOM_COUNT];
    bool        allow_coalesce;
} EdUndoRing;

typedef struct EdTxSub {
    uint64_t target_uid;
    uint32_t dirty_mask;
    uint32_t before_off;
    uint32_t before_len;
    uint32_t after_off;
    uint32_t after_len;
    uint8_t  op;
    uint8_t  domain;
    uint16_t pad0;
} EdTxSub;

typedef struct EdTxState {
    bool      active;
    EdDomain  domain;
    uint64_t  coalesce_key;
    char      label[24];
    EdTxSub  *subs;
    uint32_t  sub_count;
    uint32_t  sub_cap;
    uint8_t  *buf;
    size_t    buf_len;
    size_t    buf_cap;
} EdTxState;

typedef struct EdDomainHandler {
    EdUndoApplyFn fn;
    void         *user;
} EdDomainHandler;

static EdUndoRing      g_edit_ring;
static EdUndoRing      g_pie_ring;
static EdUndoRing     *g_active = &g_edit_ring;
static bool            g_initialized = false;
static bool            g_in_pie = false;
static EdTxState       g_tx;
static EdDomainHandler g_handlers[ED_DOM_COUNT];

/* -------------------------------------------------------------------------- */
/* Helpers                                                                    */
/* -------------------------------------------------------------------------- */

static inline uint32_t align8_u32(uint32_t n) {
    return (n + 7u) & ~7u;
}

static inline size_t align8_sz(size_t n) {
    return (n + 7u) & ~(size_t)7u;
}

static uint64_t now_monotonic_ms(void) {
#ifdef __APPLE__
    static mach_timebase_info_data_t tb = { 0u, 0u };
    if (tb.denom == 0u) {
        (void)mach_timebase_info(&tb);
        if (tb.denom == 0u) return 0u;
    }
    uint64_t t = mach_absolute_time();
    /* Avoid 64-bit overflow via 128-bit intermediate on arm64/x86_64. */
    __uint128_t ns = ((__uint128_t)t * (__uint128_t)tb.numer) / (__uint128_t)tb.denom;
    return (uint64_t)(ns / 1000000u);
#else
    struct timespec ts;
    if (timespec_get(&ts, TIME_UTC) != TIME_UTC) return 0u;
    return (uint64_t)ts.tv_sec * 1000u + (uint64_t)(ts.tv_nsec / 1000000L);
#endif
}

static void copy_label(char dst[24], const char *src) {
    if (!src || !src[0]) {
        dst[0] = '\0';
        return;
    }
    size_t n = strlen(src);
    if (n > 23u) n = 23u;
    memcpy(dst, src, n);
    dst[n] = '\0';
}

static inline bool ranges_overlap(uint32_t a0, uint32_t alen, uint32_t b0, uint32_t blen) {
    if (alen == 0u || blen == 0u) return false;
    uint64_t a1 = (uint64_t)a0 + (uint64_t)alen;
    uint64_t b1 = (uint64_t)b0 + (uint64_t)blen;
    return (uint64_t)a0 < b1 && (uint64_t)b0 < a1;
}

static inline bool payloads_equal(const void *a, uint32_t alen, const void *b, uint32_t blen) {
    if (alen != blen) return false;
    if (alen == 0u) return true;
    if (!a || !b) return false;
    return memcmp(a, b, alen) == 0;
}

static inline uint32_t ring_slot(const EdUndoRing *r, uint32_t logical_idx) {
    return (r->head + logical_idx) % ED_MAX_UNDO;
}

static void ring_evict_oldest(EdUndoRing *r) {
    if (r->count == 0u) return;
    r->head = (r->head + 1u) % ED_MAX_UNDO;
    r->count--;
    if (r->cursor > 0u) r->cursor--;
}

static void ring_clear(EdUndoRing *r) {
    r->head = 0u;
    r->count = 0u;
    r->cursor = 0u;
    r->arena_write = 0u;
    r->allow_coalesce = false;
    for (uint32_t d = 0u; d < ED_DOM_COUNT; ++d) {
        r->cur_seq[d] = 0u;
        r->saved_seq[d] = 0u;
    }
}

static bool ring_init(EdUndoRing *r, uint32_t arena_cap) {
    memset(r, 0, sizeof(*r));
    r->arena = (uint8_t *)malloc((size_t)arena_cap);
    if (!r->arena) return false;
    r->arena_cap = arena_cap;
    return true;
}

static void ring_free(EdUndoRing *r) {
    free(r->arena);
    memset(r, 0, sizeof(*r));
}

/* Allocates a single contiguous 8 B-aligned span of `total` bytes, evicting
 * oldest entries whose arena spans would be overwritten. */
static bool ring_alloc_span(EdUndoRing *r, uint32_t total, uint32_t *out_off) {
    if (total == 0u) {
        *out_off = 0u;
        return true;
    }
    if (!r->arena || total > r->arena_cap) return false;

    if (r->count == 0u) {
        r->arena_write = 0u;
    }

    uint32_t pos = r->arena_write;
    bool wrapped = false;
    uint32_t tail_off = r->arena_write;
    uint32_t tail_len = 0u;

    if ((uint64_t)pos + (uint64_t)total > (uint64_t)r->arena_cap) {
        wrapped = true;
        tail_len = r->arena_cap - tail_off;
        pos = 0u;
    }

    while (r->count > 0u) {
        uint32_t s = r->head;
        uint32_t so = r->span_off[s];
        uint32_t sl = r->span_len[s];
        bool hit = ranges_overlap(so, sl, pos, total) ||
                   (wrapped && ranges_overlap(so, sl, tail_off, tail_len));
        if (!hit) break;
        ring_evict_oldest(r);
    }

    /* Defensive check in case an out-of-order span remained after coalescing. */
    for (uint32_t i = 0u; i < r->count; ) {
        uint32_t s = ring_slot(r, i);
        if (ranges_overlap(r->span_off[s], r->span_len[s], pos, total)) {
            /* Evict everything up through i to keep chronological order. */
            for (uint32_t k = 0u; k <= i; ++k) ring_evict_oldest(r);
            i = 0u;
        } else {
            ++i;
        }
    }

    r->arena_write = pos + total;
    if (r->arena_write >= r->arena_cap) r->arena_write = 0u;
    *out_off = pos;
    return true;
}

static void tx_reset(void) {
    g_tx.active = false;
    g_tx.sub_count = 0u;
    g_tx.buf_len = 0u;
    g_tx.coalesce_key = 0u;
    g_tx.label[0] = '\0';
}

static void tx_free(void) {
    free(g_tx.subs);
    free(g_tx.buf);
    memset(&g_tx, 0, sizeof(g_tx));
}

static bool tx_buf_append(const void *data, uint32_t len, uint32_t *out_off) {
    if (len == 0u) {
        *out_off = 0u;
        return true;
    }
    if (!data) return false;
    size_t need = g_tx.buf_len + (size_t)len;
    if (need > (size_t)UINT32_MAX) return false;
    if (need > g_tx.buf_cap) {
        size_t ncap = g_tx.buf_cap ? g_tx.buf_cap : 4096u;
        while (ncap < need) {
            if (ncap > (size_t)ED_UNDO_ARENA_B) {
                ncap = need;
                break;
            }
            ncap *= 2u;
        }
        uint8_t *nb = (uint8_t *)realloc(g_tx.buf, ncap);
        if (!nb) return false;
        g_tx.buf = nb;
        g_tx.buf_cap = ncap;
    }
    *out_off = (uint32_t)g_tx.buf_len;
    memcpy(g_tx.buf + g_tx.buf_len, data, len);
    g_tx.buf_len += (size_t)len;
    return true;
}

static bool ring_push_internal(EdUndoRing *r, EdDomain dom, EdUndoOp op,
                               const char *label, uint64_t target_uid,
                               uint64_t coalesce_key, uint32_t dirty_mask,
                               uint16_t sub_count,
                               const void *before, uint32_t before_len,
                               const void *after, uint32_t after_len) {
    if (!r || !r->arena) return false;
    if ((uint32_t)dom >= (uint32_t)ED_DOM_COUNT) return false;
    if ((before_len > 0u && !before) || (after_len > 0u && !after)) return false;

    /* Drop exact no-ops for non-compound pushes. */
    if (op != ED_OP_COMPOUND && payloads_equal(before, before_len, after, after_len)) {
        return false;
    }

    uint64_t b_al64 = ((uint64_t)before_len + 7u) & ~7ull;
    uint64_t a_al64 = ((uint64_t)after_len + 7u) & ~7ull;
    if (b_al64 + a_al64 > (uint64_t)r->arena_cap) return false;
    uint32_t b_al = (uint32_t)b_al64;
    uint32_t a_al = (uint32_t)a_al64;

    uint64_t now_ms = now_monotonic_ms();

    /* Attempt drag/nudge coalescing with top undo entry. */
    if (coalesce_key != 0u &&
        op != ED_OP_COMPOUND &&
        r->allow_coalesce &&
        r->cursor > 0u &&
        r->cursor == r->count) {
        uint32_t ts = ring_slot(r, r->cursor - 1u);
        EdUndoEntry *top = &r->entries[ts];
        bool same_target = (top->coalesce_key == coalesce_key &&
                            top->domain == (uint8_t)dom &&
                            top->op == (uint8_t)op &&
                            top->target_uid == target_uid);
        bool within_win = (now_ms >= top->timestamp_ms &&
                           (now_ms - top->timestamp_ms) <= (uint64_t)ED_UNDO_COALESCE_MS);
        bool not_saved_pt = (top->seq != r->saved_seq[dom]);

        if (same_target && within_win && not_saved_pt) {
            /* If coalesced edit returned to the original before-state, pop it. */
            if (payloads_equal(r->arena + top->before_off, top->before_len,
                               after, after_len)) {
                r->cur_seq[dom] = r->prev_dom_seq[ts];
                r->cursor--;
                r->count--;
                r->allow_coalesce = false;
                return true;
            }

            uint32_t top_b_al = align8_u32(top->before_len);
            uint32_t top_a_cap = r->span_len[ts] >= top_b_al ? (r->span_len[ts] - top_b_al) : 0u;
            if (after_len <= top_a_cap) {
                if (after_len > 0u) {
                    memcpy(r->arena + top->after_off, after, after_len);
                }
                top->after_len = after_len;
                top->dirty_mask |= dirty_mask;
                top->timestamp_ms = now_ms;
                top->seq = ++r->next_seq;
                r->cur_seq[dom] = top->seq;
                if (label && label[0]) copy_label(top->label, label);
                return true;
            }

            /* Need a larger span: copy top's before payload, pop top, re-allocate. */
            uint32_t old_blen = top->before_len;
            uint64_t total64 = (uint64_t)top_b_al + a_al64;
            if (total64 <= (uint64_t)r->arena_cap) {
                uint8_t *tmp_b = NULL;
                if (old_blen > 0u) {
                    tmp_b = (uint8_t *)malloc(old_blen);
                    if (!tmp_b) return false;
                    memcpy(tmp_b, r->arena + top->before_off, old_blen);
                }
                uint64_t saved_prev = r->prev_dom_seq[ts];
                uint32_t merged_dirty = top->dirty_mask | dirty_mask;
                char saved_lbl[24];
                memcpy(saved_lbl, top->label, sizeof(saved_lbl));
                if (label && label[0]) copy_label(saved_lbl, label);

                r->cursor--;
                r->count--;

                uint32_t off = 0u;
                bool ok = ring_alloc_span(r, (uint32_t)total64, &off);
                if (!ok) {
                    free(tmp_b);
                    return false;
                }
                if (old_blen > 0u) {
                    memcpy(r->arena + off, tmp_b, old_blen);
                    free(tmp_b);
                }
                if (after_len > 0u) {
                    memcpy(r->arena + off + top_b_al, after, after_len);
                }

                uint32_t ns = ring_slot(r, r->count);
                EdUndoEntry *ne = &r->entries[ns];
                memset(ne, 0, sizeof(*ne));
                ne->seq = ++r->next_seq;
                ne->coalesce_key = coalesce_key;
                ne->target_uid = target_uid;
                ne->timestamp_ms = now_ms;
                ne->before_off = off;
                ne->before_len = old_blen;
                ne->after_off = off + top_b_al;
                ne->after_len = after_len;
                ne->domain = (uint8_t)dom;
                ne->op = (uint8_t)op;
                ne->sub_count = 1u;
                ne->dirty_mask = merged_dirty;
                memcpy(ne->label, saved_lbl, sizeof(ne->label));

                r->prev_dom_seq[ns] = saved_prev;
                r->span_off[ns] = off;
                r->span_len[ns] = (uint32_t)total64;
                r->count++;
                r->cursor = r->count;
                r->cur_seq[dom] = ne->seq;
                r->allow_coalesce = true;
                return true;
            }
        }
    }

    /* Clear redo tail before pushing a new branch. */
    r->count = r->cursor;

    /* Evict oldest if the 128-entry header ring is full. */
    if (r->count >= ED_MAX_UNDO) {
        ring_evict_oldest(r);
    }

    uint32_t total = b_al + a_al;
    uint32_t off = 0u;
    if (!ring_alloc_span(r, total, &off)) {
        return false;
    }

    if (before_len > 0u) {
        memcpy(r->arena + off, before, before_len);
    }
    if (after_len > 0u) {
        memcpy(r->arena + off + b_al, after, after_len);
    }

    uint32_t s = ring_slot(r, r->count);
    EdUndoEntry *e = &r->entries[s];
    memset(e, 0, sizeof(*e));
    e->seq = ++r->next_seq;
    e->coalesce_key = coalesce_key;
    e->target_uid = target_uid;
    e->timestamp_ms = now_ms;
    e->before_off = off;
    e->before_len = before_len;
    e->after_off = off + b_al;
    e->after_len = after_len;
    e->domain = (uint8_t)dom;
    e->op = (uint8_t)op;
    e->sub_count = sub_count;
    e->dirty_mask = dirty_mask;
    copy_label(e->label, label);

    r->prev_dom_seq[s] = r->cur_seq[dom];
    r->span_off[s] = off;
    r->span_len[s] = total;
    r->count++;
    r->cursor = r->count;
    r->cur_seq[dom] = e->seq;
    r->allow_coalesce = (coalesce_key != 0u && op != ED_OP_COMPOUND);
    return true;
}

static void dispatch_entry(const EdUndoRing *r, const EdUndoEntry *e, bool is_redo) {
    const uint8_t *base = r->arena + (is_redo ? e->after_off : e->before_off);
    uint32_t total_len = is_redo ? e->after_len : e->before_len;

    if (e->op != (uint8_t)ED_OP_COMPOUND) {
        if (e->domain < (uint8_t)ED_DOM_COUNT && g_handlers[e->domain].fn) {
            g_handlers[e->domain].fn(g_handlers[e->domain].user, e,
                                     total_len > 0u ? base : NULL,
                                     total_len, is_redo);
        }
        return;
    }

    uint32_t n = e->sub_count;
    if (n == 0u || total_len < sizeof(EdUndoSubHdr)) return;

    if (is_redo) {
        uint32_t pos = 0u;
        for (uint32_t i = 0u; i < n; ++i) {
            if (pos + sizeof(EdUndoSubHdr) > total_len) break;
            EdUndoSubHdr hdr;
            memcpy(&hdr, base + pos, sizeof(hdr));
            pos += (uint32_t)sizeof(EdUndoSubHdr);
            if (pos + hdr.len > total_len) break;
            if (hdr.domain < (uint8_t)ED_DOM_COUNT && g_handlers[hdr.domain].fn) {
                EdUndoEntry se = *e;
                se.op = hdr.op;
                se.domain = hdr.domain;
                se.target_uid = hdr.target_uid;
                se.dirty_mask = hdr.dirty_mask;
                se.sub_count = 1u;
                se.after_len = hdr.len;
                g_handlers[hdr.domain].fn(g_handlers[hdr.domain].user, &se,
                                          hdr.len > 0u ? (base + pos) : NULL,
                                          hdr.len, true);
            }
            pos += align8_u32(hdr.len);
        }
    } else {
        /* Collect sub-record offsets and replay in strict reverse order. */
        uint32_t stack_offs[64];
        uint32_t *offs = n <= 64u ? stack_offs : (uint32_t *)malloc((size_t)n * sizeof(uint32_t));
        if (!offs) return;
        uint32_t valid = 0u;
        uint32_t pos = 0u;
        for (uint32_t i = 0u; i < n; ++i) {
            if (pos + sizeof(EdUndoSubHdr) > total_len) break;
            EdUndoSubHdr hdr;
            memcpy(&hdr, base + pos, sizeof(hdr));
            uint32_t next_pos = pos + (uint32_t)sizeof(EdUndoSubHdr);
            if (next_pos + hdr.len > total_len) break;
            offs[valid++] = pos;
            pos = next_pos + align8_u32(hdr.len);
        }
        for (uint32_t i = valid; i > 0u; --i) {
            uint32_t p = offs[i - 1u];
            EdUndoSubHdr hdr;
            memcpy(&hdr, base + p, sizeof(hdr));
            const uint8_t *payload = base + p + sizeof(EdUndoSubHdr);
            if (hdr.domain < (uint8_t)ED_DOM_COUNT && g_handlers[hdr.domain].fn) {
                EdUndoEntry se = *e;
                se.op = hdr.op;
                se.domain = hdr.domain;
                se.target_uid = hdr.target_uid;
                se.dirty_mask = hdr.dirty_mask;
                se.sub_count = 1u;
                se.before_len = hdr.len;
                g_handlers[hdr.domain].fn(g_handlers[hdr.domain].user, &se,
                                          hdr.len > 0u ? payload : NULL,
                                          hdr.len, false);
            }
        }
        if (offs != stack_offs) free(offs);
    }
}

/* -------------------------------------------------------------------------- */
/* Public API                                                                 */
/* -------------------------------------------------------------------------- */

bool ed_undo_init(void) {
    if (g_initialized) {
        ed_undo_shutdown();
    }
    if (!ring_init(&g_edit_ring, ED_UNDO_ARENA_B)) {
        return false;
    }
    memset(&g_pie_ring, 0, sizeof(g_pie_ring));
    memset(&g_tx, 0, sizeof(g_tx));
    memset(g_handlers, 0, sizeof(g_handlers));
    g_active = &g_edit_ring;
    g_in_pie = false;
    g_initialized = true;
    return true;
}

void ed_undo_shutdown(void) {
    tx_free();
    ring_free(&g_pie_ring);
    ring_free(&g_edit_ring);
    memset(g_handlers, 0, sizeof(g_handlers));
    g_active = &g_edit_ring;
    g_in_pie = false;
    g_initialized = false;
}

void ed_undo_clear(void) {
    tx_reset();
    if (g_active) ring_clear(g_active);
}

void ed_undo_register_domain(EdDomain dom, EdUndoApplyFn fn, void *user) {
    if ((uint32_t)dom >= (uint32_t)ED_DOM_COUNT) return;
    g_handlers[dom].fn = fn;
    g_handlers[dom].user = user;
}

void ed_tx_begin(EdDomain dom, const char *label, uint64_t coalesce_key) {
    if (!g_initialized) return;
    if ((uint32_t)dom >= (uint32_t)ED_DOM_COUNT) return;
    if (g_tx.active) {
        /* Commit any dangling outer transaction before starting a new one. */
        (void)ed_tx_commit();
    }
    tx_reset();
    g_tx.active = true;
    g_tx.domain = dom;
    g_tx.coalesce_key = coalesce_key;
    copy_label(g_tx.label, label);
}

void ed_tx_push_sub(EdUndoOp op, uint64_t target_uid, uint32_t dirty_mask,
                    const void *before, uint32_t before_len,
                    const void *after, uint32_t after_len) {
    if (!g_tx.active) return;
    if ((before_len > 0u && !before) || (after_len > 0u && !after)) return;
    if (payloads_equal(before, before_len, after, after_len)) return;
    if (g_tx.sub_count >= 65535u) return;

    if (g_tx.sub_count >= g_tx.sub_cap) {
        uint32_t ncap = g_tx.sub_cap ? (g_tx.sub_cap * 2u) : 16u;
        if (ncap > 65535u) ncap = 65535u;
        EdTxSub *ns = (EdTxSub *)realloc(g_tx.subs, (size_t)ncap * sizeof(EdTxSub));
        if (!ns) return;
        g_tx.subs = ns;
        g_tx.sub_cap = ncap;
    }

    size_t prev_buf_len = g_tx.buf_len;
    uint32_t boff = 0u, aoff = 0u;
    if (!tx_buf_append(before, before_len, &boff) ||
        !tx_buf_append(after, after_len, &aoff)) {
        g_tx.buf_len = prev_buf_len;
        return;
    }

    EdTxSub *sub = &g_tx.subs[g_tx.sub_count++];
    sub->target_uid = target_uid;
    sub->dirty_mask = dirty_mask;
    sub->before_off = boff;
    sub->before_len = before_len;
    sub->after_off = aoff;
    sub->after_len = after_len;
    sub->op = (uint8_t)op;
    sub->domain = (uint8_t)g_tx.domain;
    sub->pad0 = 0u;
}

bool ed_tx_commit(void) {
    if (!g_tx.active) return false;
    if (g_tx.sub_count == 0u) {
        tx_reset();
        return false;
    }

    bool ok = false;
    if (g_tx.sub_count == 1u) {
        const EdTxSub *s = &g_tx.subs[0];
        const void *bp = s->before_len > 0u ? (g_tx.buf + s->before_off) : NULL;
        const void *ap = s->after_len > 0u ? (g_tx.buf + s->after_off) : NULL;
        ok = ring_push_internal(g_active, g_tx.domain, (EdUndoOp)s->op,
                                g_tx.label, s->target_uid, g_tx.coalesce_key,
                                s->dirty_mask, 1u,
                                bp, s->before_len, ap, s->after_len);
        tx_reset();
        return ok;
    }

    size_t b_total = 0u, a_total = 0u;
    uint32_t merged_dirty = 0u;
    for (uint32_t i = 0u; i < g_tx.sub_count; ++i) {
        b_total += sizeof(EdUndoSubHdr) + align8_sz(g_tx.subs[i].before_len);
        a_total += sizeof(EdUndoSubHdr) + align8_sz(g_tx.subs[i].after_len);
        merged_dirty |= g_tx.subs[i].dirty_mask;
    }
    if (b_total + a_total > (size_t)g_active->arena_cap) {
        tx_reset();
        return false;
    }

    uint8_t *b_pack = (uint8_t *)calloc(1u, b_total);
    uint8_t *a_pack = (uint8_t *)calloc(1u, a_total);
    if (b_pack && a_pack) {
        size_t bp = 0u, ap = 0u;
        for (uint32_t i = 0u; i < g_tx.sub_count; ++i) {
            const EdTxSub *s = &g_tx.subs[i];
            EdUndoSubHdr bh = {
                .target_uid = s->target_uid,
                .dirty_mask = s->dirty_mask,
                .len = s->before_len,
                .op = s->op,
                .domain = s->domain,
                .pad0 = 0u,
                .pad1 = 0u,
            };
            memcpy(b_pack + bp, &bh, sizeof(bh));
            bp += sizeof(bh);
            if (s->before_len > 0u) {
                memcpy(b_pack + bp, g_tx.buf + s->before_off, s->before_len);
            }
            bp += align8_sz(s->before_len);

            EdUndoSubHdr ah = bh;
            ah.len = s->after_len;
            memcpy(a_pack + ap, &ah, sizeof(ah));
            ap += sizeof(ah);
            if (s->after_len > 0u) {
                memcpy(a_pack + ap, g_tx.buf + s->after_off, s->after_len);
            }
            ap += align8_sz(s->after_len);
        }
        ok = ring_push_internal(g_active, g_tx.domain, ED_OP_COMPOUND,
                                g_tx.label, g_tx.subs[0].target_uid, 0u,
                                merged_dirty, (uint16_t)g_tx.sub_count,
                                b_pack, (uint32_t)b_total,
                                a_pack, (uint32_t)a_total);
    }
    free(b_pack);
    free(a_pack);
    tx_reset();
    return ok;
}

void ed_tx_cancel(void) {
    tx_reset();
}

bool ed_tx_in_progress(void) {
    return g_tx.active;
}

bool ed_undo_push(EdDomain dom, EdUndoOp op, const char *label,
                  uint64_t target_uid, uint64_t coalesce_key, uint32_t dirty_mask,
                  const void *before, uint32_t before_len,
                  const void *after, uint32_t after_len) {
    if (!g_initialized) return false;
    if (g_tx.active && g_tx.domain == dom && op != ED_OP_COMPOUND) {
        ed_tx_push_sub(op, target_uid, dirty_mask, before, before_len, after, after_len);
        return true;
    }
    return ring_push_internal(g_active, dom, op, label, target_uid,
                              coalesce_key, dirty_mask, 1u,
                              before, before_len, after, after_len);
}

bool ed_undo_step(EdDomain *out_dom) {
    if (!g_initialized || g_tx.active || !g_active || g_active->cursor == 0u) {
        return false;
    }
    g_active->cursor--;
    uint32_t s = ring_slot(g_active, g_active->cursor);
    EdUndoEntry e = g_active->entries[s];
    g_active->cur_seq[e.domain] = g_active->prev_dom_seq[s];
    g_active->allow_coalesce = false;
    dispatch_entry(g_active, &e, false);
    if (out_dom) *out_dom = (EdDomain)e.domain;
    return true;
}

bool ed_redo_step(EdDomain *out_dom) {
    if (!g_initialized || g_tx.active || !g_active ||
        g_active->cursor >= g_active->count) {
        return false;
    }
    uint32_t s = ring_slot(g_active, g_active->cursor);
    EdUndoEntry e = g_active->entries[s];
    g_active->cursor++;
    g_active->cur_seq[e.domain] = e.seq;
    g_active->allow_coalesce = false;
    dispatch_entry(g_active, &e, true);
    if (out_dom) *out_dom = (EdDomain)e.domain;
    return true;
}

bool ed_undo_can_undo(void) {
    return g_initialized && !g_tx.active && g_active && g_active->cursor > 0u;
}

bool ed_undo_can_redo(void) {
    return g_initialized && !g_tx.active && g_active && g_active->cursor < g_active->count;
}

const char *ed_undo_peek_label(void) {
    if (!g_initialized || !g_active || g_active->cursor == 0u) return NULL;
    uint32_t s = ring_slot(g_active, g_active->cursor - 1u);
    return g_active->entries[s].label;
}

const char *ed_redo_peek_label(void) {
    if (!g_initialized || !g_active || g_active->cursor >= g_active->count) return NULL;
    uint32_t s = ring_slot(g_active, g_active->cursor);
    return g_active->entries[s].label;
}

void ed_undo_mark_saved(EdDomain dom) {
    if (!g_initialized || !g_active) return;
    if ((uint32_t)dom >= (uint32_t)ED_DOM_COUNT) return;
    g_active->saved_seq[dom] = g_active->cur_seq[dom];
    g_active->allow_coalesce = false;
}

bool ed_undo_is_dirty(EdDomain dom) {
    if (!g_initialized || !g_active) return false;
    if ((uint32_t)dom >= (uint32_t)ED_DOM_COUNT) return false;
    return g_active->cur_seq[dom] != g_active->saved_seq[dom];
}

uint32_t ed_undo_dirty_mask(void) {
    if (!g_initialized || !g_active) return 0u;
    uint32_t mask = 0u;
    for (uint32_t d = 0u; d < (uint32_t)ED_DOM_COUNT; ++d) {
        if (g_active->cur_seq[d] != g_active->saved_seq[d]) {
            mask |= (1u << d);
        }
    }
    return mask;
}

uint64_t ed_uid_alloc(EdDocument *doc) {
    static uint64_t fallback_uid = 1u;
    if (!doc) {
        return fallback_uid++;
    }
    if (doc->next_uid == 0u) doc->next_uid = 1u;
    uint64_t id = doc->next_uid++;
    if (doc->next_uid == 0u) doc->next_uid = 1u;
    return id;
}

/* -------------------------------------------------------------------------- */
/* Internal PIE Ring Isolation (called by ed_core.m)                          */
/* -------------------------------------------------------------------------- */

void ed_undo_pie_begin(void) {
    if (!g_initialized || g_in_pie) return;
    tx_reset();
    if (ring_init(&g_pie_ring, ED_PIE_ARENA_B)) {
        g_pie_ring.next_seq = g_edit_ring.next_seq;
        for (uint32_t d = 0u; d < (uint32_t)ED_DOM_COUNT; ++d) {
            g_pie_ring.cur_seq[d] = g_edit_ring.cur_seq[d];
            g_pie_ring.saved_seq[d] = g_edit_ring.saved_seq[d];
        }
        g_active = &g_pie_ring;
        g_in_pie = true;
    }
}

uint32_t ed_undo_pie_end(bool keep_changes) {
    if (!g_initialized || !g_in_pie) return 0u;
    tx_reset();
    g_active = &g_edit_ring;
    g_in_pie = false;

    uint32_t folded = 0u;
    if (keep_changes && g_pie_ring.cursor > 0u) {
        /* Fold committed PIE entries per domain into one ED_OP_COMPOUND each. */
        for (uint32_t d = 0u; d < (uint32_t)ED_DOM_COUNT; ++d) {
            uint32_t sub_cnt = 0u;
            size_t b_total = 0u, a_total = 0u;
            uint32_t dirty = 0u;
            for (uint32_t i = 0u; i < g_pie_ring.cursor; ++i) {
                const EdUndoEntry *e = &g_pie_ring.entries[ring_slot(&g_pie_ring, i)];
                if (e->domain != (uint8_t)d) continue;
                dirty |= e->dirty_mask;
                if (e->op == (uint8_t)ED_OP_COMPOUND) {
                    sub_cnt += e->sub_count;
                    b_total += e->before_len;
                    a_total += e->after_len;
                } else {
                    sub_cnt += 1u;
                    b_total += sizeof(EdUndoSubHdr) + align8_sz(e->before_len);
                    a_total += sizeof(EdUndoSubHdr) + align8_sz(e->after_len);
                }
            }
            if (sub_cnt == 0u || sub_cnt > 65535u) continue;
            if (b_total + a_total > (size_t)g_edit_ring.arena_cap) continue;

            uint8_t *b_pack = (uint8_t *)calloc(1u, b_total);
            uint8_t *a_pack = (uint8_t *)calloc(1u, a_total);
            if (b_pack && a_pack) {
                size_t bp = 0u, ap = 0u;
                for (uint32_t i = 0u; i < g_pie_ring.cursor; ++i) {
                    const EdUndoEntry *e = &g_pie_ring.entries[ring_slot(&g_pie_ring, i)];
                    if (e->domain != (uint8_t)d) continue;
                    if (e->op == (uint8_t)ED_OP_COMPOUND) {
                        if (e->before_len > 0u) {
                            memcpy(b_pack + bp, g_pie_ring.arena + e->before_off, e->before_len);
                            bp += e->before_len;
                        }
                        if (e->after_len > 0u) {
                            memcpy(a_pack + ap, g_pie_ring.arena + e->after_off, e->after_len);
                            ap += e->after_len;
                        }
                    } else {
                        EdUndoSubHdr bh = {
                            .target_uid = e->target_uid,
                            .dirty_mask = e->dirty_mask,
                            .len = e->before_len,
                            .op = e->op,
                            .domain = e->domain,
                            .pad0 = 0u,
                            .pad1 = 0u,
                        };
                        memcpy(b_pack + bp, &bh, sizeof(bh));
                        bp += sizeof(bh);
                        if (e->before_len > 0u) {
                            memcpy(b_pack + bp, g_pie_ring.arena + e->before_off, e->before_len);
                        }
                        bp += align8_sz(e->before_len);

                        EdUndoSubHdr ah = bh;
                        ah.len = e->after_len;
                        memcpy(a_pack + ap, &ah, sizeof(ah));
                        ap += sizeof(ah);
                        if (e->after_len > 0u) {
                            memcpy(a_pack + ap, g_pie_ring.arena + e->after_off, e->after_len);
                        }
                        ap += align8_sz(e->after_len);
                    }
                }
                if (ring_push_internal(&g_edit_ring, (EdDomain)d, ED_OP_COMPOUND,
                                       "PIE Keep Changes", 0u, 0u, dirty,
                                       (uint16_t)sub_cnt,
                                       b_pack, (uint32_t)b_total,
                                       a_pack, (uint32_t)a_total)) {
                    folded += sub_cnt;
                }
            }
            free(b_pack);
            free(a_pack);
        }
    }

    ring_free(&g_pie_ring);
    return folded;
}
