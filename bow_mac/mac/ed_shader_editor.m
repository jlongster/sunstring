/*
 * bow — In-Engine Live MSL 3.2 & C-Header Code Editor (`ed_shader_editor.m`)
 *
 * Compiles with zero warnings under:
 *   clang -x objective-c -std=c23 -fobjc-arc -O3 -Wall -Wextra -Werror
 */

#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>

#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include "ed_shader_editor.h"

/* -------------------------------------------------------------------------- */
/* 1. Extra macOS Carbon Virtual Keycodes & Theme Palette (sRGB 0xAARRGGBB)   */
/* -------------------------------------------------------------------------- */

enum : uint16_t {
    SED_KEY_KP_ENTER = 0x4C,
    SED_KEY_HOME     = 0x73,
    SED_KEY_PAGE_UP  = 0x74,
    SED_KEY_END      = 0x77,
    SED_KEY_PAGE_DN  = 0x79
};

enum : uint8_t {
    SED_DRAG_NONE    = 0u,
    SED_DRAG_CODE    = 1u,
    SED_DRAG_GUTTER  = 2u,
    SED_DRAG_VSCROLL = 3u,
    SED_DRAG_HSCROLL = 4u,
    SED_DRAG_FSCROLL = 5u
};

/* Obsidian-Slate + Golden-Hour code editor palette */
#define SED_COL_BG           0xFF0E1117u
#define SED_COL_GUTTER_BG    0xFF12151Du
#define SED_COL_SIDEBAR_BG   0xFF11141Bu
#define SED_COL_TOOLBAR_BG   0xFF151820u
#define SED_COL_DIAG_BG      0xFF13161Eu
#define SED_COL_CUR_LINE     0xFF171B25u
#define SED_COL_CUR_BAR      0x99F0B24Cu
#define SED_COL_SEL          0x4D5E9EFFu
#define SED_COL_SEL_INACTIVE 0x2B5E9EFFu
#define SED_COL_MATCH        0x3DF0B24Cu
#define SED_COL_MATCH_CUR    0x7AF0B24Cu
#define SED_COL_CARET        0xFFF5C469u
#define SED_COL_BORDER_SUB   0x14FFFFFFu
#define SED_COL_BORDER_STR   0x30FFFFFFu
#define SED_COL_SCROLL_TRK   0x0CFFFFFFu
#define SED_COL_SCROLL_THM   0x38FFFFFFu
#define SED_COL_SCROLL_HOV   0x66FFFFFFu
#define SED_COL_ERR_LINE     0x24F87171u
#define SED_COL_WARN_LINE    0x1CFBBF24u
#define SED_COL_ERR_INLINE   0xB8F87171u
#define SED_COL_WARN_INLINE  0xB0FBBF24u
#define SED_COL_FILE_SEL     0x29F0B24Cu
#define SED_COL_FILE_HOV     0x1AFFFFFFu

/* Syntax tokens */
#define SED_TOK_COL_PLAIN    0xFFE6EAF2u
#define SED_TOK_COL_PUNCT    0xFF8E97A8u
#define SED_TOK_COL_KW       0xFFF0B24Cu /* golden-hour */
#define SED_TOK_COL_QUAL     0xFFF29653u /* sunset amber */
#define SED_TOK_COL_TYPE     0xFF6CB6FFu /* crisp sky blue */
#define SED_TOK_COL_FUNC     0xFFF2DEC0u /* warm ivory */
#define SED_TOK_COL_ATTR     0xFFD2A8FFu /* soft amethyst */
#define SED_TOK_COL_PREPROC  0xFFE88372u /* terracotta coral */
#define SED_TOK_COL_COMMENT  0xFF626B7Du /* muted slate */
#define SED_TOK_COL_NUMBER   0xFF7ED6C1u /* teal-mint */
#define SED_TOK_COL_STRING   0xFFA8D49Bu /* warm sage */

#define SED_TOOLBAR_H        28.0f
#define SED_FIND_H           26.0f
#define SED_DIAG_HDR_H       22.0f
#define SED_DIAG_ROW_H       19.0f
#define SED_FILE_ROW_H       20.0f
#define SED_LINE_H_DEFAULT   16.0f
#define SED_SCROLL_W         8.0f
#define SED_CODE_PAD_X       8.0f
#define SED_CODE_PAD_Y       4.0f
#define SED_MAX_FILE_BYTES   (16u * 1024u * 1024u)
#define SED_UNDO_MERGE_S     0.75f

/* -------------------------------------------------------------------------- */
/* 2. Built-in MSL 3.2 Snippets                                               */
/* -------------------------------------------------------------------------- */

typedef struct SedSnippet {
    const char *label;
    const char *hint;
    const char *code;
} SedSnippet;

static const SedSnippet k_snippets[ED_SED_SNIP_COUNT] = {
    {
        "GGX tint",
        "Microfacet GGX + tinted F0",
        "float a2 = max(rough * rough * rough * rough, 1e-4f);\n"
        "float ndh = saturate(dot(N, H));\n"
        "float denom = ndh * ndh * (a2 - 1.0f) + 1.0f;\n"
        "float D = a2 / (M_PI_F * denom * denom + 1e-5f);\n"
        "float3 F0 = mix(float3(0.04f), albedo.rgb, metallic);\n"
        "float3 F = F0 + (1.0f - F0) * powr(1.0f - saturate(dot(V, H)), 5.0f);\n"
        "float3 spec_tint = D * F * float3(1.0f, 0.90f, 0.74f);\n"
    },
    {
        "Fresnel rim",
        "Golden-hour Schlick rim",
        "float rim = powr(1.0f - saturate(dot(N, V)), 4.0f);\n"
        "color.rgb += rim * float3(0.96f, 0.70f, 0.32f) * 0.65f;\n"
    },
    {
        "FBM noise",
        "4-octave 2D value FBM",
        "inline float sed_hash21(float2 p) {\n"
        "    p = fract(p * float2(123.34f, 456.21f));\n"
        "    p += dot(p, p + 45.32f);\n"
        "    return fract(p.x * p.y);\n"
        "}\n"
        "inline float sed_noise2(float2 p) {\n"
        "    float2 i = floor(p), f = fract(p);\n"
        "    float2 u = f * f * (3.0f - 2.0f * f);\n"
        "    return mix(mix(sed_hash21(i), sed_hash21(i + float2(1.0f, 0.0f)), u.x),\n"
        "               mix(sed_hash21(i + float2(0.0f, 1.0f)), sed_hash21(i + float2(1.0f, 1.0f)), u.x), u.y);\n"
        "}\n"
        "inline float sed_fbm2(float2 p) {\n"
        "    float v = 0.0f, a = 0.5f;\n"
        "    for (int i = 0; i < 4; ++i) { v += a * sed_noise2(p); p = p * 2.03f + 17.1f; a *= 0.5f; }\n"
        "    return v;\n"
        "}\n"
    },
    {
        "Debug return",
        "Quick RGBA output probe",
        "return float4(saturate(N * 0.5f + 0.5f), 1.0f);\n"
    }
};

/* -------------------------------------------------------------------------- */
/* 3. Small Pure Helpers                                                      */
/* -------------------------------------------------------------------------- */

static inline float sed_clampf(float v, float lo, float hi) {
    return v < lo ? lo : (v > hi ? hi : v);
}

static inline uint32_t sed_min_u32(uint32_t a, uint32_t b) { return a < b ? a : b; }
static inline uint32_t sed_max_u32(uint32_t a, uint32_t b) { return a > b ? a : b; }

static inline bool sed_is_alpha(char c) {
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_';
}

static inline bool sed_is_digit(char c) { return c >= '0' && c <= '9'; }

static inline bool sed_is_hex(char c) {
    return sed_is_digit(c) || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F');
}

static inline bool sed_is_ident(char c) { return sed_is_alpha(c) || sed_is_digit(c); }

static inline bool sed_is_space(char c) { return c == ' ' || c == '\t'; }

static inline char sed_tolower(char c) {
    return (c >= 'A' && c <= 'Z') ? (char)(c + ('a' - 'A')) : c;
}

static void sed_strcopy(char *dst, size_t cap, const char *src) {
    if (!dst || cap == 0) return;
    if (!src) { dst[0] = '\0'; return; }
    size_t n = strlen(src);
    if (n >= cap) n = cap - 1;
    memcpy(dst, src, n);
    dst[n] = '\0';
}

static bool sed_contains_ci(const char *hay, const char *needle) {
    if (!needle || !needle[0]) return true;
    if (!hay) return false;
    size_t nlen = strlen(needle);
    for (const char *p = hay; *p; ++p) {
        size_t i = 0;
        while (i < nlen && p[i] && sed_tolower(p[i]) == sed_tolower(needle[i])) ++i;
        if (i == nlen) return true;
    }
    return false;
}

static bool sed_ends_with_ci(const char *s, const char *suf) {
    size_t sl = strlen(s), tl = strlen(suf);
    if (sl < tl) return false;
    const char *p = s + (sl - tl);
    for (size_t i = 0; i < tl; ++i) {
        if (sed_tolower(p[i]) != sed_tolower(suf[i])) return false;
    }
    return true;
}

static const char *sed_basename(const char *p) {
    const char *slash = strrchr(p, '/');
    return slash ? (slash + 1) : p;
}

static inline int sed_pos_cmp(EdShaderPos a, EdShaderPos b) {
    if (a.line != b.line) return a.line < b.line ? -1 : 1;
    if (a.col != b.col) return a.col < b.col ? -1 : 1;
    return 0;
}

static inline bool sed_doc_has_sel(const EdShaderDoc *d) {
    return d && sed_pos_cmp(d->cur, d->anc) != 0;
}

static inline void sed_doc_sel_range(const EdShaderDoc *d, EdShaderPos *lo, EdShaderPos *hi) {
    if (sed_pos_cmp(d->anc, d->cur) <= 0) {
        *lo = d->anc;
        *hi = d->cur;
    } else {
        *lo = d->cur;
        *hi = d->anc;
    }
}

static inline bool sed_doc_dirty(const EdShaderDoc *d) {
    return d && d->loaded && d->rev != d->saved_rev;
}

static inline uint32_t sed_utf8_prev(const char *s, uint32_t col) {
    if (col == 0) return 0;
    uint32_t i = col - 1;
    while (i > 0 && ((uint8_t)s[i] & 0xC0u) == 0x80u) --i;
    return i;
}

static inline uint32_t sed_utf8_next(const char *s, uint32_t len, uint32_t col) {
    if (col >= len) return len;
    uint32_t i = col + 1;
    while (i < len && ((uint8_t)s[i] & 0xC0u) == 0x80u) ++i;
    return i;
}

/* Visual column (matches ed_ui.m where '\t' advances by 4 spaces). */
static uint32_t sed_byte_to_vcol(const EdShaderLine *ln, uint32_t col) {
    if (!ln || !ln->data) return 0;
    uint32_t lim = sed_min_u32(col, ln->len);
    uint32_t vc = 0;
    for (uint32_t i = 0; i < lim; ) {
        if (ln->data[i] == '\t') {
            vc += ED_SED_TAB_WIDTH;
            ++i;
        } else {
            ++vc;
            i = sed_utf8_next(ln->data, ln->len, i);
        }
    }
    return vc;
}

static uint32_t sed_vcol_to_byte(const EdShaderLine *ln, uint32_t target_vc) {
    if (!ln || !ln->data || ln->len == 0) return 0;
    uint32_t vc = 0;
    uint32_t i = 0;
    while (i < ln->len) {
        uint32_t step = (ln->data[i] == '\t') ? ED_SED_TAB_WIDTH : 1u;
        if (vc + step > target_vc) {
            /* Snap to closer side of a tab stop */
            if (target_vc - vc > vc + step - target_vc) {
                return sed_utf8_next(ln->data, ln->len, i);
            }
            return i;
        }
        vc += step;
        i = sed_utf8_next(ln->data, ln->len, i);
        if (vc == target_vc) return i;
    }
    return ln->len;
}

static uint32_t sed_tok_color(EdShaderTokKind k) {
    switch (k) {
        case ED_SED_TOK_PLAIN:   return SED_TOK_COL_PLAIN;
        case ED_SED_TOK_PUNCT:   return SED_TOK_COL_PUNCT;
        case ED_SED_TOK_KW:      return SED_TOK_COL_KW;
        case ED_SED_TOK_QUAL:    return SED_TOK_COL_QUAL;
        case ED_SED_TOK_TYPE:    return SED_TOK_COL_TYPE;
        case ED_SED_TOK_FUNC:    return SED_TOK_COL_FUNC;
        case ED_SED_TOK_ATTR:    return SED_TOK_COL_ATTR;
        case ED_SED_TOK_PREPROC: return SED_TOK_COL_PREPROC;
        case ED_SED_TOK_COMMENT: return SED_TOK_COL_COMMENT;
        case ED_SED_TOK_NUMBER:  return SED_TOK_COL_NUMBER;
        case ED_SED_TOK_STRING:  return SED_TOK_COL_STRING;
    }
    return SED_TOK_COL_PLAIN;
}

/* -------------------------------------------------------------------------- */
/* 4. Line Buffer & Incremental Block-Comment State                           */
/* -------------------------------------------------------------------------- */

static bool sed_line_reserve(EdShaderLine *ln, uint32_t need) {
    if (need + 1u <= ln->cap) return true;
    uint32_t ncap = ln->cap ? ln->cap : 32u;
    while (ncap < need + 1u) {
        if (ncap > (1u << 28)) return false;
        ncap *= 2u;
    }
    char *p = (char *)realloc(ln->data, ncap);
    if (!p) return false;
    ln->data = p;
    ln->cap = ncap;
    return true;
}

static bool sed_line_set(EdShaderLine *ln, const char *s, uint32_t len) {
    if (!sed_line_reserve(ln, len)) return false;
    if (len > 0 && s) memcpy(ln->data, s, len);
    ln->data[len] = '\0';
    ln->len = len;
    return true;
}

static void sed_line_free(EdShaderLine *ln) {
    free(ln->data);
    ln->data = NULL;
    ln->len = 0;
    ln->cap = 0;
    ln->bc_in = 0;
    ln->bc_out = 0;
}

static bool sed_doc_reserve_lines(EdShaderDoc *d, uint32_t need) {
    if (need <= d->line_cap) return true;
    uint32_t ncap = d->line_cap ? d->line_cap : 64u;
    while (ncap < need) {
        if (ncap > (1u << 24)) return false;
        ncap *= 2u;
    }
    EdShaderLine *p = (EdShaderLine *)realloc(d->lines, (size_t)ncap * sizeof(EdShaderLine));
    if (!p) return false;
    d->lines = p;
    d->line_cap = ncap;
    return true;
}

static uint8_t sed_scan_block_comment(const char *s, uint32_t len, uint8_t in_bc) {
    uint32_t i = 0;
    uint8_t bc = in_bc;
    while (i < len) {
        if (bc) {
            if (s[i] == '*' && i + 1u < len && s[i + 1u] == '/') {
                bc = 0;
                i += 2u;
            } else {
                ++i;
            }
        } else {
            char c = s[i];
            if (c == '/' && i + 1u < len && s[i + 1u] == '/') {
                break;
            } else if (c == '/' && i + 1u < len && s[i + 1u] == '*') {
                bc = 1;
                i += 2u;
            } else if (c == '"' || c == '\'') {
                char q = c;
                ++i;
                while (i < len) {
                    if (s[i] == '\\' && i + 1u < len) { i += 2u; continue; }
                    if (s[i] == q) { ++i; break; }
                    ++i;
                }
            } else {
                ++i;
            }
        }
    }
    return bc;
}

/* Recomputes bc_in/bc_out starting at `from_line`, stopping early once stable
 * past `must_end` (inclusive). */
static void sed_doc_update_bc(EdShaderDoc *d, uint32_t from_line, uint32_t must_end) {
    if (!d || d->line_count == 0) return;
    if (from_line >= d->line_count) from_line = d->line_count - 1u;
    if (must_end >= d->line_count) must_end = d->line_count - 1u;
    uint8_t bc = (from_line == 0) ? 0u : d->lines[from_line - 1u].bc_out;
    for (uint32_t i = from_line; i < d->line_count; ++i) {
        EdShaderLine *ln = &d->lines[i];
        if (i > must_end && ln->bc_in == bc) break;
        ln->bc_in = bc;
        bc = sed_scan_block_comment(ln->data ? ln->data : "", ln->len, bc);
        ln->bc_out = bc;
    }
}

static void sed_doc_clamp_pos(const EdShaderDoc *d, EdShaderPos *p) {
    if (!d || d->line_count == 0) { p->line = 0; p->col = 0; return; }
    if (p->line >= d->line_count) p->line = d->line_count - 1u;
    uint32_t len = d->lines[p->line].len;
    if (p->col > len) p->col = len;
}

static void sed_undo_entry_free(EdShaderUndo *u) {
    free(u->removed);
    free(u->inserted);
    memset(u, 0, sizeof(*u));
}

static void sed_doc_clear_undo(EdShaderDoc *d) {
    for (uint32_t i = 0; i < ED_SED_UNDO_CAP; ++i) {
        sed_undo_entry_free(&d->undo[i]);
    }
    d->undo_head = 0;
    d->undo_count = 0;
    d->undo_pos = 0;
}

static void sed_doc_unload(EdShaderDoc *d) {
    if (!d) return;
    for (uint32_t i = 0; i < d->line_count; ++i) {
        sed_line_free(&d->lines[i]);
    }
    free(d->lines);
    d->lines = NULL;
    d->line_count = 0;
    d->line_cap = 0;
    sed_doc_clear_undo(d);
    d->loaded = false;
    d->rev = 0;
    d->saved_rev = 0;
    d->next_rev = 1;
}

/* Extracts [a, b) into a newly malloc'd buffer (joined with '\n'). */
static char *sed_doc_extract(const EdShaderDoc *d, EdShaderPos a, EdShaderPos b, uint32_t *out_len) {
    *out_len = 0;
    if (sed_pos_cmp(a, b) >= 0 || d->line_count == 0) {
        char *empty = (char *)malloc(1);
        if (empty) empty[0] = '\0';
        return empty;
    }
    size_t total = 0;
    if (a.line == b.line) {
        total = b.col - a.col;
    } else {
        total += (d->lines[a.line].len - a.col) + 1u;
        for (uint32_t i = a.line + 1u; i < b.line; ++i) {
            total += d->lines[i].len + 1u;
        }
        total += b.col;
    }
    char *buf = (char *)malloc(total + 1u);
    if (!buf) return NULL;
    size_t off = 0;
    if (a.line == b.line) {
        size_t n = b.col - a.col;
        if (n) memcpy(buf, d->lines[a.line].data + a.col, n);
        off = n;
    } else {
        size_t n0 = d->lines[a.line].len - a.col;
        if (n0) memcpy(buf + off, d->lines[a.line].data + a.col, n0);
        off += n0;
        buf[off++] = '\n';
        for (uint32_t i = a.line + 1u; i < b.line; ++i) {
            size_t ni = d->lines[i].len;
            if (ni) memcpy(buf + off, d->lines[i].data, ni);
            off += ni;
            buf[off++] = '\n';
        }
        if (b.col) memcpy(buf + off, d->lines[b.line].data, b.col);
        off += b.col;
    }
    buf[off] = '\0';
    *out_len = (uint32_t)off;
    return buf;
}

/* Normalizes CRLF/CR to LF and strips NUL bytes; returns malloc'd buffer. */
static char *sed_normalize_text(const char *src, size_t len, uint32_t *out_len) {
    char *dst = (char *)malloc(len + 1u);
    if (!dst) { *out_len = 0; return NULL; }
    uint32_t w = 0;
    for (size_t i = 0; i < len; ++i) {
        char c = src[i];
        if (c == '\0') continue;
        if (c == '\r') {
            if (i + 1u < len && src[i + 1u] == '\n') ++i;
            dst[w++] = '\n';
        } else {
            dst[w++] = c;
        }
    }
    dst[w] = '\0';
    *out_len = w;
    return dst;
}

/* Raw replace of [a, b) with normalized `ins` (length `ins_len`, LF-only).
 * Returns resulting end position in *out_end. Does NOT touch undo stack. */
static bool sed_doc_replace_raw(EdShaderDoc *d, EdShaderPos a, EdShaderPos b,
                                const char *ins, uint32_t ins_len,
                                EdShaderPos *out_end) {
    if (!d || d->line_count == 0) return false;
    sed_doc_clamp_pos(d, &a);
    sed_doc_clamp_pos(d, &b);
    if (sed_pos_cmp(a, b) > 0) { EdShaderPos t = a; a = b; b = t; }

    /* Count newlines in ins */
    uint32_t ins_nl = 0;
    for (uint32_t i = 0; i < ins_len; ++i) {
        if (ins[i] == '\n') ++ins_nl;
    }

    /* Fast path: single-line edit with no newlines */
    if (a.line == b.line && ins_nl == 0) {
        EdShaderLine *ln = &d->lines[a.line];
        uint32_t tail_len = ln->len - b.col;
        uint32_t new_len = a.col + ins_len + tail_len;
        if (!sed_line_reserve(ln, new_len)) return false;
        if (tail_len > 0 && a.col + ins_len != b.col) {
            memmove(ln->data + a.col + ins_len, ln->data + b.col, tail_len);
        }
        if (ins_len > 0) memcpy(ln->data + a.col, ins, ins_len);
        ln->data[new_len] = '\0';
        ln->len = new_len;
        uint32_t vc = sed_byte_to_vcol(ln, ln->len);
        if (vc > d->max_cols) d->max_cols = vc;
        sed_doc_update_bc(d, a.line, a.line);
        if (out_end) *out_end = (EdShaderPos){ a.line, a.col + ins_len };
        return true;
    }

    /* Save suffix of line b */
    uint32_t suf_len = d->lines[b.line].len - b.col;
    char *suf = NULL;
    if (suf_len > 0) {
        suf = (char *)malloc(suf_len);
        if (!suf) return false;
        memcpy(suf, d->lines[b.line].data + b.col, suf_len);
    }

    uint32_t old_span = b.line - a.line; /* extra lines removed */
    uint32_t new_span = ins_nl;          /* extra lines inserted */
    uint32_t new_count = d->line_count - old_span + new_span;

    if (new_span > old_span) {
        uint32_t add = new_span - old_span;
        if (!sed_doc_reserve_lines(d, new_count)) { free(suf); return false; }
        uint32_t after = d->line_count - (b.line + 1u);
        if (after > 0) {
            memmove(&d->lines[a.line + new_span + 1u],
                    &d->lines[b.line + 1u],
                    (size_t)after * sizeof(EdShaderLine));
        }
        memset(&d->lines[b.line + 1u], 0, (size_t)add * sizeof(EdShaderLine));
    } else if (old_span > new_span) {
        for (uint32_t i = a.line + new_span + 1u; i <= b.line; ++i) {
            sed_line_free(&d->lines[i]);
        }
        uint32_t after = d->line_count - (b.line + 1u);
        if (after > 0) {
            memmove(&d->lines[a.line + new_span + 1u],
                    &d->lines[b.line + 1u],
                    (size_t)after * sizeof(EdShaderLine));
        }
    }
    d->line_count = new_count;

    /* Populate lines [a.line .. a.line + new_span] */
    EdShaderPos end_pos = { a.line + new_span, 0 };
    uint32_t pos = 0;
    for (uint32_t k = 0; k <= new_span; ++k) {
        uint32_t seg_start = pos;
        while (pos < ins_len && ins[pos] != '\n') ++pos;
        uint32_t seg_len = pos - seg_start;
        if (pos < ins_len && ins[pos] == '\n') ++pos;

        EdShaderLine *ln = &d->lines[a.line + k];
        if (k == 0 && new_span == 0) {
            /* Merging b's suffix onto a */
            uint32_t total = a.col + seg_len + suf_len;
            if (!sed_line_reserve(ln, total)) { free(suf); return false; }
            if (seg_len) memcpy(ln->data + a.col, ins + seg_start, seg_len);
            if (suf_len) memcpy(ln->data + a.col + seg_len, suf, suf_len);
            ln->data[total] = '\0';
            ln->len = total;
            end_pos.col = a.col + seg_len;
        } else if (k == 0) {
            uint32_t total = a.col + seg_len;
            if (!sed_line_reserve(ln, total)) { free(suf); return false; }
            if (seg_len) memcpy(ln->data + a.col, ins + seg_start, seg_len);
            ln->data[total] = '\0';
            ln->len = total;
        } else if (k == new_span) {
            uint32_t total = seg_len + suf_len;
            if (!sed_line_reserve(ln, total)) { free(suf); return false; }
            if (seg_len) memcpy(ln->data, ins + seg_start, seg_len);
            if (suf_len) memcpy(ln->data + seg_len, suf, suf_len);
            ln->data[total] = '\0';
            ln->len = total;
            end_pos.col = seg_len;
        } else {
            if (!sed_line_set(ln, ins + seg_start, seg_len)) { free(suf); return false; }
        }
        uint32_t vc = sed_byte_to_vcol(ln, ln->len);
        if (vc > d->max_cols) d->max_cols = vc;
    }

    free(suf);
    sed_doc_update_bc(d, a.line, a.line + new_span);
    d->disk_lines = d->line_count;
    if (out_end) *out_end = end_pos;
    return true;
}

static EdShaderUndo *sed_undo_at(EdShaderDoc *d, uint32_t rel) {
    return &d->undo[(d->undo_head + rel) % ED_SED_UNDO_CAP];
}

/* Undo-tracked replacement of [a, b) with `raw_ins` (normalized to LF). */
static bool sed_doc_apply_edit(EdShaderEditor *ed, EdShaderDoc *d,
                               EdShaderPos a, EdShaderPos b,
                               const char *raw_ins, size_t raw_len,
                               uint8_t merge_kind) {
    if (!ed || !d || !d->loaded) return false;
    sed_doc_clamp_pos(d, &a);
    sed_doc_clamp_pos(d, &b);
    if (sed_pos_cmp(a, b) > 0) { EdShaderPos t = a; a = b; b = t; }

    uint32_t ins_len = 0;
    char *ins = sed_normalize_text(raw_ins ? raw_ins : "", raw_len, &ins_len);
    if (!ins) return false;

    if (sed_pos_cmp(a, b) == 0 && ins_len == 0) {
        free(ins);
        return false;
    }

    uint32_t rem_len = 0;
    char *rem = sed_doc_extract(d, a, b, &rem_len);
    if (!rem) { free(ins); return false; }

    EdShaderPos cur_before = d->cur;
    EdShaderPos anc_before = d->anc;
    uint64_t rev_before = d->rev;

    EdShaderPos end_after = a;
    if (!sed_doc_replace_raw(d, a, b, ins, ins_len, &end_after)) {
        free(ins);
        free(rem);
        return false;
    }

    d->cur = end_after;
    d->anc = end_after;
    d->pref_vcol = sed_byte_to_vcol(&d->lines[d->cur.line], d->cur.col);
    d->rev = d->next_rev++;
    d->disk_lines = d->line_count;

    /* Drop redo tail */
    while (d->undo_count > d->undo_pos) {
        d->undo_count--;
        sed_undo_entry_free(sed_undo_at(d, d->undo_count));
    }

    /* Try coalescing consecutive single-char typing or backspaces */
    bool merged = false;
    if (merge_kind != 0 && d->undo_pos > 0 &&
        (ed->time_s - d->last_edit_s) <= SED_UNDO_MERGE_S) {
        EdShaderUndo *prev = sed_undo_at(d, d->undo_pos - 1u);
        if (prev->merge_kind == merge_kind && prev->rev_after == rev_before) {
            if (merge_kind == 1u && rem_len == 0 && ins_len > 0 && ins_len <= 4u &&
                sed_pos_cmp(prev->end_after, a) == 0 &&
                prev->inserted_len + ins_len <= 128u &&
                ins[0] != '\n' && ins[0] != ' ') {
                char *ni = (char *)realloc(prev->inserted, prev->inserted_len + ins_len + 1u);
                if (ni) {
                    memcpy(ni + prev->inserted_len, ins, ins_len);
                    prev->inserted_len += ins_len;
                    ni[prev->inserted_len] = '\0';
                    prev->inserted = ni;
                    prev->end_after = end_after;
                    prev->cur_after = d->cur;
                    prev->anc_after = d->anc;
                    prev->rev_after = d->rev;
                    merged = true;
                }
            } else if (merge_kind == 2u && ins_len == 0 && rem_len > 0 && rem_len <= 4u &&
                       sed_pos_cmp(prev->start, b) == 0 &&
                       prev->removed_len + rem_len <= 128u &&
                       rem[0] != '\n') {
                char *nr = (char *)malloc(prev->removed_len + rem_len + 1u);
                if (nr) {
                    memcpy(nr, rem, rem_len);
                    if (prev->removed_len) memcpy(nr + rem_len, prev->removed, prev->removed_len);
                    prev->removed_len += rem_len;
                    nr[prev->removed_len] = '\0';
                    free(prev->removed);
                    prev->removed = nr;
                    prev->start = a;
                    prev->end_after = end_after;
                    prev->cur_after = d->cur;
                    prev->anc_after = d->anc;
                    prev->rev_after = d->rev;
                    merged = true;
                }
            }
        }
    }

    if (merged) {
        free(ins);
        free(rem);
    } else {
        if (d->undo_count == ED_SED_UNDO_CAP) {
            sed_undo_entry_free(sed_undo_at(d, 0));
            d->undo_head = (d->undo_head + 1u) % ED_SED_UNDO_CAP;
            d->undo_count--;
            d->undo_pos--;
        }
        EdShaderUndo *u = sed_undo_at(d, d->undo_count);
        memset(u, 0, sizeof(*u));
        u->start = a;
        u->end_after = end_after;
        u->cur_before = cur_before;
        u->anc_before = anc_before;
        u->cur_after = d->cur;
        u->anc_after = d->anc;
        u->removed = rem;
        u->removed_len = rem_len;
        u->inserted = ins;
        u->inserted_len = ins_len;
        u->rev_before = rev_before;
        u->rev_after = d->rev;
        u->merge_kind = merge_kind;
        d->undo_count++;
        d->undo_pos++;
    }

    d->last_edit_s = ed->time_s;
    ed->caret_blink_s = 0.0f;
    ed->reveal_caret = true;
    ed->find_dirty = true;
    return true;
}

/* -------------------------------------------------------------------------- */
/* 5. File I/O, Scanning & Atomic Save                                        */
/* -------------------------------------------------------------------------- */

static uint32_t sed_count_file_lines(const char *path) {
    int fd = open(path, O_RDONLY);
    if (fd < 0) return 0;
    char buf[16384];
    uint32_t lines = 0;
    bool any = false;
    char last = '\n';
    for (;;) {
        ssize_t n = read(fd, buf, sizeof(buf));
        if (n < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (n == 0) break;
        any = true;
        for (ssize_t i = 0; i < n; ++i) {
            if (buf[i] == '\n') ++lines;
        }
        last = buf[n - 1];
    }
    close(fd);
    if (!any) return 1u;
    if (last != '\n') ++lines;
    return lines ? lines : 1u;
}

static bool sed_doc_load_from_disk(EdShaderDoc *d) {
    struct stat st;
    if (stat(d->abs_path, &st) != 0) return false;
    if (st.st_size < 0 || (uint64_t)st.st_size > SED_MAX_FILE_BYTES) return false;

    size_t sz = (size_t)st.st_size;
    char *raw = (char *)malloc(sz + 1u);
    if (!raw) return false;

    int fd = open(d->abs_path, O_RDONLY);
    if (fd < 0) { free(raw); return false; }
    size_t got = 0;
    while (got < sz) {
        ssize_t n = read(fd, raw + got, sz - got);
        if (n < 0) {
            if (errno == EINTR) continue;
            close(fd);
            free(raw);
            return false;
        }
        if (n == 0) break;
        got += (size_t)n;
    }
    close(fd);
    raw[got] = '\0';

    sed_doc_unload(d);
    d->trailing_nl = (got == 0) || (raw[got - 1u] == '\n') || (raw[got - 1u] == '\r');
    d->max_cols = 0;

    /* Pre-count lines for a single allocation */
    uint32_t est = 1u;
    for (size_t i = 0; i < got; ++i) {
        if (raw[i] == '\n') ++est;
    }
    if (!sed_doc_reserve_lines(d, est + 1u)) { free(raw); return false; }

    size_t i = 0;
    while (i < got) {
        size_t start = i;
        while (i < got && raw[i] != '\n' && raw[i] != '\r') ++i;
        size_t len = i - start;
        if (i < got) {
            if (raw[i] == '\r' && i + 1u < got && raw[i + 1u] == '\n') i += 2u;
            else ++i;
        }
        if (!sed_doc_reserve_lines(d, d->line_count + 1u)) { free(raw); return false; }
        EdShaderLine *ln = &d->lines[d->line_count++];
        memset(ln, 0, sizeof(*ln));
        if (!sed_line_set(ln, raw + start, (uint32_t)len)) { free(raw); return false; }
        uint32_t vc = sed_byte_to_vcol(ln, ln->len);
        if (vc > d->max_cols) d->max_cols = vc;
    }
    if (d->line_count == 0) {
        EdShaderLine *ln = &d->lines[d->line_count++];
        memset(ln, 0, sizeof(*ln));
        sed_line_set(ln, "", 0);
    }

    free(raw);
    sed_doc_update_bc(d, 0, d->line_count - 1u);
    d->disk_lines = d->line_count;
    d->loaded = true;
    d->rev = 0;
    d->saved_rev = 0;
    d->next_rev = 1;
    sed_doc_clamp_pos(d, &d->cur);
    d->anc = d->cur;
    d->pref_vcol = sed_byte_to_vcol(&d->lines[d->cur.line], d->cur.col);
    return true;
}

static bool sed_write_all(int fd, const char *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t n = write(fd, buf + off, len - off);
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        off += (size_t)n;
    }
    return true;
}

extern bool ed_core_in_app_bundle(void);
extern void ed_core_resolve_write_path(const char *rel_or_dev, char *out, size_t cap);

static bool sed_doc_save_atomic(EdShaderEditor *ed, EdShaderDoc *d) {
    if (!ed || !d || !d->loaded) return false;

    /* Serialize buffer */
    size_t total = 0;
    for (uint32_t i = 0; i < d->line_count; ++i) {
        total += d->lines[i].len;
        if (i + 1u < d->line_count || d->trailing_nl) total += 1u;
    }
    /* Avoid writing a lone '\n' for a completely empty 1-line doc */
    if (d->line_count == 1u && d->lines[0].len == 0) total = 0;

    char *out = (char *)malloc(total + 1u);
    if (!out) return false;
    size_t off = 0;
    if (total > 0) {
        for (uint32_t i = 0; i < d->line_count; ++i) {
            if (d->lines[i].len) {
                memcpy(out + off, d->lines[i].data, d->lines[i].len);
                off += d->lines[i].len;
            }
            if (i + 1u < d->line_count || d->trailing_nl) out[off++] = '\n';
        }
    }

    bool in_app = ed_core_in_app_bundle();
    char dst_path[1024];
    if (in_app) {
        char rel_buf[ED_SED_PATH_MAX + 16];
        const char *rel = d->rel_path[0] ? d->rel_path : "user.metal";
        snprintf(rel_buf, sizeof(rel_buf), "shaders/%s", rel);
        ed_core_resolve_write_path(rel_buf, dst_path, sizeof(dst_path));
    } else {
        snprintf(dst_path, sizeof(dst_path), "%s", d->abs_path);
    }

    mode_t mode = 0644;
    struct stat st;
    if (stat(dst_path, &st) == 0) mode = st.st_mode & 0777;
    else if (stat(d->abs_path, &st) == 0) mode = (st.st_mode & 0777) | 0600;

    char tmp_path[1024 + 64];
    int nfmt = snprintf(tmp_path, sizeof(tmp_path), "%s.sedtmp.%d.%u",
                        dst_path, (int)getpid(), ++ed->save_seq);
    if (nfmt <= 0 || (size_t)nfmt >= sizeof(tmp_path)) {
        free(out);
        return false;
    }

    int fd = open(tmp_path, O_WRONLY | O_CREAT | O_EXCL, mode);
    if (fd < 0) {
        free(out);
        return false;
    }

    bool ok = sed_write_all(fd, out, off);
    free(out);
    if (ok) {
        (void)fchmod(fd, mode);
        if (fsync(fd) != 0) ok = false;
    }
    if (close(fd) != 0) ok = false;

    if (ok && rename(tmp_path, dst_path) != 0) ok = false;
    if (!ok) {
        (void)unlink(tmp_path);
        return false;
    }

    d->saved_rev = d->rev;
    d->disk_lines = d->line_count;
    if (in_app) {
        ed_ui_toast(ED_TOAST_INFO,
                    "Saved shader copy to ~/Library/Application Support/bow/shaders/%s",
                    d->rel_path[0] ? d->rel_path : "user.metal");
    }
    if (ed->on_save) {
        ed->on_save(ed->on_save_user, dst_path, d->rel_path);
    }
    return true;
}

static int32_t sed_match_file(const EdShaderEditor *ed, const char *path) {
    if (!ed || !path || !path[0]) return -1;
    /* 1. Exact abs or rel */
    for (uint32_t i = 0; i < ed->file_count; ++i) {
        if (strcmp(ed->files[i].abs_path, path) == 0 ||
            strcmp(ed->files[i].rel_path, path) == 0) {
            return (int32_t)i;
        }
    }
    /* 2. Suffix match on "/<rel_path>" */
    size_t plen = strlen(path);
    for (uint32_t i = 0; i < ed->file_count; ++i) {
        const char *rel = ed->files[i].rel_path;
        size_t rlen = strlen(rel);
        if (plen > rlen && path[plen - rlen - 1u] == '/' &&
            strcmp(path + plen - rlen, rel) == 0) {
            return (int32_t)i;
        }
    }
    /* 3. Basename match */
    const char *base = sed_basename(path);
    for (uint32_t i = 0; i < ed->file_count; ++i) {
        if (strcmp(sed_basename(ed->files[i].rel_path), base) == 0) {
            return (int32_t)i;
        }
    }
    return -1;
}

static void sed_rebind_diags(EdShaderEditor *ed) {
    for (uint32_t i = 0; i < ed->file_count; ++i) {
        ed->files[i].err_count = 0;
        ed->files[i].warn_count = 0;
    }
    for (uint32_t i = 0; i < ed->diag_count; ++i) {
        int32_t fi = sed_match_file(ed, ed->diags[i].file);
        ed->diags[i].file_idx = fi;
        if (fi >= 0) {
            if (ed->diags[i].kind == ED_SED_DIAG_ERROR) ed->files[fi].err_count++;
            else if (ed->diags[i].kind == ED_SED_DIAG_WARN) ed->files[fi].warn_count++;
        }
    }
}

static EdShaderDoc *sed_active_doc(EdShaderEditor *ed) {
    if (!ed || ed->active_idx < 0 || (uint32_t)ed->active_idx >= ed->file_count) return NULL;
    EdShaderDoc *d = &ed->files[ed->active_idx];
    return d->loaded ? d : NULL;
}

/* -------------------------------------------------------------------------- */
/* 6. Fast Single-Pass MSL 3.2 Syntax Highlighter                             */
/* -------------------------------------------------------------------------- */

static bool sed_in_list(const char *s, uint32_t len, const char *const *list, size_t count) {
    for (size_t i = 0; i < count; ++i) {
        const char *w = list[i];
        if (strncmp(s, w, len) == 0 && w[len] == '\0') return true;
    }
    return false;
}

static EdShaderTokKind sed_classify_ident(const char *s, uint32_t len, bool followed_by_paren) {
    static const char *const k_quals[] = {
        "kernel", "vertex", "fragment", "mesh", "object",
        "constant", "device", "thread", "threadgroup",
        "threadgroup_imageblock", "ray_data", "object_data"
    };
    static const char *const k_kws[] = {
        "struct", "class", "enum", "union", "typedef", "using", "namespace",
        "template", "typename", "if", "else", "for", "while", "do",
        "switch", "case", "default", "break", "continue", "return",
        "discard_fragment", "const", "constexpr", "static", "inline",
        "volatile", "extern", "true", "false", "nullptr", "sizeof",
        "alignof", "static_assert", "static_cast", "reinterpret_cast",
        "as_type", "public", "private", "operator", "auto"
    };
    static const char *const k_types[] = {
        "void", "bool", "bool2", "bool3", "bool4",
        "char", "char2", "char3", "char4",
        "uchar", "uchar2", "uchar3", "uchar4",
        "short", "short2", "short3", "short4",
        "ushort", "ushort2", "ushort3", "ushort4",
        "int", "int2", "int3", "int4",
        "uint", "uint2", "uint3", "uint4",
        "long", "ulong", "size_t", "ptrdiff_t",
        "int8_t", "int16_t", "int32_t", "int64_t",
        "uint8_t", "uint16_t", "uint32_t", "uint64_t",
        "half", "half2", "half3", "half4",
        "half2x2", "half2x3", "half2x4",
        "half3x2", "half3x3", "half3x4",
        "half4x2", "half4x3", "half4x4",
        "float", "float2", "float3", "float4",
        "float2x2", "float2x3", "float2x4",
        "float3x2", "float3x3", "float3x4",
        "float4x2", "float4x3", "float4x4",
        "bfloat", "bfloat2", "bfloat3", "bfloat4",
        "packed_float2", "packed_float3", "packed_float4",
        "packed_half2", "packed_half3", "packed_half4",
        "packed_int2", "packed_int3", "packed_int4",
        "packed_uint2", "packed_uint3", "packed_uint4",
        "packed_char4", "packed_uchar4", "packed_short2", "packed_ushort2",
        "texture1d", "texture1d_array", "texture2d", "texture2d_array",
        "texture2d_ms", "texture2d_ms_array", "texture3d",
        "texturecube", "texturecube_array", "texture_buffer",
        "depth2d", "depth2d_array", "depth2d_ms", "depthcube", "depthcube_array",
        "sampler", "atomic_uint", "atomic_int", "atomic_bool", "atomic_float",
        "atomic", "array", "array_ref", "vec", "matrix",
        "access", "memory_order", "mem_flags", "coord", "address",
        "filter", "mip_filter", "compare_func", "imageblock",
        "simdgroup_float4x4", "simdgroup_float8x8", "simdgroup_half8x8",
        "visible_function_table", "intersection_function_table",
        "acceleration_structure", "instance_acceleration_structure",
        "primitive_acceleration_structure", "ray", "intersector",
        "metal", "ed_u32", "ed_i32", "ed_u16", "ed_i16", "ed_u8", "ed_atomic_u32"
    };

    if (len >= 2u && len <= 32u) {
        if (sed_in_list(s, len, k_quals, sizeof(k_quals) / sizeof(k_quals[0])))
            return ED_SED_TOK_QUAL;
        if (sed_in_list(s, len, k_kws, sizeof(k_kws) / sizeof(k_kws[0])))
            return ED_SED_TOK_KW;
        if (sed_in_list(s, len, k_types, sizeof(k_types) / sizeof(k_types[0])))
            return ED_SED_TOK_TYPE;
    }
    if (followed_by_paren) return ED_SED_TOK_FUNC;
    return ED_SED_TOK_PLAIN;
}

typedef struct SedSpan {
    uint32_t        start;
    uint32_t        end;
    EdShaderTokKind kind;
} SedSpan;

static void sed_emit_span(const char *s, uint32_t start, uint32_t end,
                          EdShaderTokKind kind, uint32_t *io_vcol,
                          float base_x, float row_y, float row_h, float char_w,
                          float vis_x0, float vis_x1) {
    if (end <= start) return;
    /* Compute visual span width and skip pure whitespace */
    uint32_t vc0 = *io_vcol;
    uint32_t vc = vc0;
    bool has_ink = false;
    for (uint32_t i = start; i < end; ) {
        char c = s[i];
        if (c == '\t') { vc += ED_SED_TAB_WIDTH; ++i; }
        else {
            if (c != ' ') has_ink = true;
            ++vc;
            i = sed_utf8_next(s, end, i);
        }
    }
    *io_vcol = vc;
    if (!has_ink) return;

    float x0 = base_x + (float)vc0 * char_w;
    float x1 = base_x + (float)vc * char_w;
    if (x1 < vis_x0 || x0 > vis_x1) return;

    uint32_t col = sed_tok_color(kind);
    char stack_buf[512];
    uint32_t n = end - start;
    if (n < sizeof(stack_buf)) {
        memcpy(stack_buf, s + start, n);
        stack_buf[n] = '\0';
        ed_ui_label_at((EdRect){ x0, row_y, (x1 - x0) + 24.0f, row_h },
                       stack_buf, ED_FONT_MONO, col, -1);
    } else {
        /* Chunk very long tokens (e.g. long comments/strings) cleanly */
        uint32_t p = start;
        uint32_t cvc = vc0;
        while (p < end) {
            uint32_t q = p;
            uint32_t qvc = cvc;
            while (q < end && (q - p) < sizeof(stack_buf) - 5u) {
                if (s[q] == '\t') { qvc += ED_SED_TAB_WIDTH; ++q; }
                else { ++qvc; q = sed_utf8_next(s, end, q); }
            }
            float cx0 = base_x + (float)cvc * char_w;
            float cx1 = base_x + (float)qvc * char_w;
            if (cx1 >= vis_x0 && cx0 <= vis_x1) {
                uint32_t cn = q - p;
                memcpy(stack_buf, s + p, cn);
                stack_buf[cn] = '\0';
                ed_ui_label_at((EdRect){ cx0, row_y, (cx1 - cx0) + 24.0f, row_h },
                               stack_buf, ED_FONT_MONO, col, -1);
            }
            p = q;
            cvc = qvc;
        }
    }
}

static void sed_draw_highlighted_line(const EdShaderLine *ln,
                                      float base_x, float row_y, float row_h,
                                      float char_w, float vis_x0, float vis_x1) {
    if (!ln || !ln->data || ln->len == 0) return;
    const char *s = ln->data;
    uint32_t len = ln->len;
    uint32_t i = 0;
    uint32_t vcol = 0;
    bool in_bc = (ln->bc_in != 0);

    /* Coalesce adjacent spans of the same token kind */
    SedSpan pending = { 0, 0, ED_SED_TOK_PLAIN };
    #define FLUSH_SPAN() do { \
        if (pending.end > pending.start) { \
            sed_emit_span(s, pending.start, pending.end, pending.kind, \
                          &vcol, base_x, row_y, row_h, char_w, vis_x0, vis_x1); \
            pending.start = pending.end; \
        } \
    } while (0)
    #define PUSH_SPAN(a_, b_, k_) do { \
        if ((b_) > (a_)) { \
            if (pending.end == (a_) && pending.kind == (k_)) { \
                pending.end = (b_); \
            } else { \
                FLUSH_SPAN(); \
                pending.start = (a_); pending.end = (b_); pending.kind = (k_); \
            } \
        } \
    } while (0)

    /* Check leading preprocessor directive when not inside a block comment */
    if (!in_bc) {
        uint32_t ws = 0;
        while (ws < len && sed_is_space(s[ws])) ++ws;
        if (ws < len && s[ws] == '#') {
            if (ws > 0) PUSH_SPAN(0, ws, ED_SED_TOK_PLAIN);
            uint32_t p = ws;
            while (p < len) {
                if (s[p] == '/' && p + 1u < len && (s[p + 1u] == '/' || s[p + 1u] == '*')) break;
                if (s[p] == '"' || (s[p] == '<' && p > ws + 4u &&
                    strncmp(s + ws, "#include", 8) == 0)) {
                    char endc = (s[p] == '<') ? '>' : '"';
                    if (p > ws) PUSH_SPAN(ws, p, ED_SED_TOK_PREPROC);
                    uint32_t qs = p++;
                    while (p < len && s[p] != endc) {
                        if (endc == '"' && s[p] == '\\' && p + 1u < len) ++p;
                        ++p;
                    }
                    if (p < len) ++p;
                    PUSH_SPAN(qs, p, ED_SED_TOK_STRING);
                    ws = p;
                    continue;
                }
                ++p;
            }
            if (p > ws) PUSH_SPAN(ws, p, ED_SED_TOK_PREPROC);
            i = p;
        }
    }

    while (i < len) {
        if (in_bc) {
            uint32_t st = i;
            while (i < len) {
                if (s[i] == '*' && i + 1u < len && s[i + 1u] == '/') {
                    i += 2u;
                    in_bc = false;
                    break;
                }
                ++i;
            }
            PUSH_SPAN(st, i, ED_SED_TOK_COMMENT);
            continue;
        }

        char c = s[i];
        if (sed_is_space(c)) {
            uint32_t st = i;
            while (i < len && sed_is_space(s[i])) ++i;
            /* Flush before whitespace so we don't draw invisible spaces */
            FLUSH_SPAN();
            sed_emit_span(s, st, i, ED_SED_TOK_PLAIN, &vcol,
                          base_x, row_y, row_h, char_w, vis_x0, vis_x1);
            if (base_x + (float)vcol * char_w > vis_x1) break;
            continue;
        }

        if (c == '/' && i + 1u < len && s[i + 1u] == '/') {
            PUSH_SPAN(i, len, ED_SED_TOK_COMMENT);
            break;
        }
        if (c == '/' && i + 1u < len && s[i + 1u] == '*') {
            uint32_t st = i;
            i += 2u;
            in_bc = true;
            while (i < len) {
                if (s[i] == '*' && i + 1u < len && s[i + 1u] == '/') {
                    i += 2u;
                    in_bc = false;
                    break;
                }
                ++i;
            }
            PUSH_SPAN(st, i, ED_SED_TOK_COMMENT);
            continue;
        }
        if (c == '[' && i + 1u < len && s[i + 1u] == '[') {
            uint32_t st = i;
            i += 2u;
            while (i < len) {
                if (s[i] == ']' && i + 1u < len && s[i + 1u] == ']') {
                    i += 2u;
                    break;
                }
                ++i;
            }
            PUSH_SPAN(st, i, ED_SED_TOK_ATTR);
            continue;
        }
        if (c == '"' || c == '\'') {
            uint32_t st = i++;
            while (i < len) {
                if (s[i] == '\\' && i + 1u < len) { i += 2u; continue; }
                if (s[i] == c) { ++i; break; }
                ++i;
            }
            PUSH_SPAN(st, i, ED_SED_TOK_STRING);
            continue;
        }
        if (sed_is_digit(c) || (c == '.' && i + 1u < len && sed_is_digit(s[i + 1u]))) {
            uint32_t st = i;
            if (c == '0' && i + 1u < len && (s[i + 1u] == 'x' || s[i + 1u] == 'X')) {
                i += 2u;
                while (i < len && (sed_is_hex(s[i]) || s[i] == '.')) ++i;
                if (i < len && (s[i] == 'p' || s[i] == 'P')) {
                    ++i;
                    if (i < len && (s[i] == '+' || s[i] == '-')) ++i;
                    while (i < len && sed_is_digit(s[i])) ++i;
                }
            } else if (c == '0' && i + 1u < len && (s[i + 1u] == 'b' || s[i + 1u] == 'B')) {
                i += 2u;
                while (i < len && (s[i] == '0' || s[i] == '1')) ++i;
            } else {
                while (i < len && (sed_is_digit(s[i]) || s[i] == '.')) ++i;
                if (i < len && (s[i] == 'e' || s[i] == 'E')) {
                    ++i;
                    if (i < len && (s[i] == '+' || s[i] == '-')) ++i;
                    while (i < len && sed_is_digit(s[i])) ++i;
                }
            }
            while (i < len && (s[i] == 'f' || s[i] == 'F' || s[i] == 'h' || s[i] == 'H' ||
                               s[i] == 'u' || s[i] == 'U' || s[i] == 'l' || s[i] == 'L')) {
                ++i;
            }
            PUSH_SPAN(st, i, ED_SED_TOK_NUMBER);
            continue;
        }
        if (sed_is_alpha(c)) {
            uint32_t st = i++;
            while (i < len && sed_is_ident(s[i])) ++i;
            uint32_t pk = i;
            while (pk < len && sed_is_space(s[pk])) ++pk;
            bool paren = (pk < len && s[pk] == '(');
            PUSH_SPAN(st, i, sed_classify_ident(s + st, i - st, paren));
            continue;
        }
        uint32_t st = i;
        i = sed_utf8_next(s, len, i);
        PUSH_SPAN(st, i, ED_SED_TOK_PUNCT);
    }

    FLUSH_SPAN();
    #undef PUSH_SPAN
    #undef FLUSH_SPAN
}

/* -------------------------------------------------------------------------- */
/* 7. Find Helpers                                                            */
/* -------------------------------------------------------------------------- */

static bool sed_match_at(const char *hay, uint32_t hlen, uint32_t pos,
                         const char *needle, uint32_t nlen, bool case_sens) {
    if (nlen == 0 || pos + nlen > hlen) return false;
    if (case_sens) return memcmp(hay + pos, needle, nlen) == 0;
    for (uint32_t i = 0; i < nlen; ++i) {
        if (sed_tolower(hay[pos + i]) != sed_tolower(needle[i])) return false;
    }
    return true;
}

static void sed_update_find_counts(EdShaderEditor *ed, const EdShaderDoc *d) {
    if (!ed || !d || ed->find_len == 0) {
        if (ed) { ed->find_match_count = 0; ed->find_match_idx = 0; ed->find_dirty = false; }
        return;
    }
    if (!ed->find_dirty && ed->find_cached_file == ed->active_idx &&
        ed->find_cached_rev == d->rev) {
        return;
    }
    uint32_t total = 0;
    uint32_t cur_idx = 0;
    EdShaderPos lo, hi;
    sed_doc_sel_range(d, &lo, &hi);
    for (uint32_t li = 0; li < d->line_count; ++li) {
        const EdShaderLine *ln = &d->lines[li];
        if (ln->len < ed->find_len) continue;
        for (uint32_t c = 0; c + ed->find_len <= ln->len; ) {
            if (sed_match_at(ln->data, ln->len, c, ed->find_buf, ed->find_len, ed->find_case)) {
                ++total;
                if (cur_idx == 0 && li == lo.line && c == lo.col &&
                    hi.line == li && hi.col == c + ed->find_len) {
                    cur_idx = total;
                }
                c += ed->find_len;
            } else {
                ++c;
            }
        }
    }
    ed->find_match_count = total;
    ed->find_match_idx = cur_idx;
    ed->find_cached_file = ed->active_idx;
    ed->find_cached_rev = d->rev;
    ed->find_dirty = false;
}

/* -------------------------------------------------------------------------- */
/* 8. Public API: Lifecycle, Files, Diagnostics, Editing, Queries             */
/* -------------------------------------------------------------------------- */

void ed_shader_ed_set_status(EdShaderEditor *ed, const char *msg, bool is_err) {
    if (!ed) return;
    sed_strcopy(ed->status, sizeof(ed->status), msg ? msg : "");
    ed->status_is_err = is_err;
    ed->status_timer_s = (msg && msg[0]) ? 4.0f : 0.0f;
}

void ed_shader_ed_init(EdShaderEditor *ed, const char *shaders_dir,
                       EdShaderSaveFn on_save, void *user) {
    if (!ed) return;
    memset(ed, 0, sizeof(*ed));
    sed_strcopy(ed->shaders_dir, sizeof(ed->shaders_dir),
                (shaders_dir && shaders_dir[0]) ? shaders_dir : "shaders");
    ed->on_save = on_save;
    ed->on_save_user = user;
    ed->active_idx = -1;
    ed->diag_sel = -1;
    ed->sidebar_open = true;
    ed->sidebar_w = 196.0f;
    ed->char_w = 6.9f;
    ed->line_h = SED_LINE_H_DEFAULT;
    ed->find_cached_file = -1;

    ed_shader_ed_refresh_files(ed);
    if (ed->file_count > 0) {
        /* Prefer bow.metal if present, else first file */
        int32_t pref = sed_match_file(ed, "bow.metal");
        ed_shader_ed_open_index(ed, pref >= 0 ? pref : 0);
    }
}

void ed_shader_ed_shutdown(EdShaderEditor *ed) {
    if (!ed) return;
    for (uint32_t i = 0; i < ed->file_count; ++i) {
        sed_doc_unload(&ed->files[i]);
    }
    ed->file_count = 0;
    ed->active_idx = -1;
    ed->diag_count = 0;
}

void ed_shader_ed_set_save_callback(EdShaderEditor *ed,
                                    EdShaderSaveFn on_save, void *user) {
    if (!ed) return;
    ed->on_save = on_save;
    ed->on_save_user = user;
}

uint32_t ed_shader_ed_refresh_files(EdShaderEditor *ed) {
    if (!ed || !ed->shaders_dir[0]) return 0;

    char prev_active[ED_SED_PATH_MAX];
    prev_active[0] = '\0';
    if (ed->active_idx >= 0 && (uint32_t)ed->active_idx < ed->file_count) {
        sed_strcopy(prev_active, sizeof(prev_active), ed->files[ed->active_idx].abs_path);
    }

    /* Snapshot existing docs so loaded/dirty buffers survive a refresh */
    uint32_t old_count = ed->file_count;
    EdShaderDoc *old_docs = NULL;
    if (old_count > 0) {
        old_docs = (EdShaderDoc *)malloc((size_t)old_count * sizeof(EdShaderDoc));
        if (old_docs) memcpy(old_docs, ed->files, (size_t)old_count * sizeof(EdShaderDoc));
    }
    bool old_used[ED_SED_MAX_FILES];
    memset(old_used, 0, sizeof(old_used));

    uint32_t new_count = 0;
    @autoreleasepool {
        NSString *root = [NSString stringWithUTF8String:ed->shaders_dir];
        if (root) {
            NSFileManager *fm = [NSFileManager defaultManager];
            BOOL is_dir = NO;
            if ([fm fileExistsAtPath:root isDirectory:&is_dir] && is_dir) {
                NSMutableArray<NSString *> *rels = [NSMutableArray array];
                NSDirectoryEnumerator<NSString *> *en = [fm enumeratorAtPath:root];
                for (NSString *rel in en) {
                    NSString *last = rel.lastPathComponent;
                    if ([last hasPrefix:@"."]) {
                        if ([en.fileAttributes.fileType isEqualToString:NSFileTypeDirectory]) {
                            [en skipDescendants];
                        }
                        continue;
                    }
                    if (![en.fileAttributes.fileType isEqualToString:NSFileTypeRegular]) continue;
                    const char *rc = rel.UTF8String;
                    if (!rc) continue;
                    if (sed_ends_with_ci(rc, ".metal") || sed_ends_with_ci(rc, ".h")) {
                        [rels addObject:rel];
                    }
                }
                [rels sortUsingSelector:@selector(localizedStandardCompare:)];

                for (NSString *rel in rels) {
                    if (new_count >= ED_SED_MAX_FILES) break;
                    NSString *abs = [root stringByAppendingPathComponent:rel];
                    const char *rc = rel.UTF8String;
                    const char *ac = abs.UTF8String;
                    if (!rc || !ac) continue;

                    /* Reuse existing doc if present */
                    int32_t found = -1;
                    if (old_docs) {
                        for (uint32_t j = 0; j < old_count; ++j) {
                            if (!old_used[j] && strcmp(old_docs[j].abs_path, ac) == 0) {
                                found = (int32_t)j;
                                break;
                            }
                        }
                    }
                    EdShaderDoc *dst = &ed->files[new_count++];
                    if (found >= 0) {
                        *dst = old_docs[found];
                        old_used[found] = true;
                        if (!dst->loaded) dst->disk_lines = sed_count_file_lines(ac);
                    } else {
                        memset(dst, 0, sizeof(*dst));
                        sed_strcopy(dst->rel_path, sizeof(dst->rel_path), rc);
                        sed_strcopy(dst->abs_path, sizeof(dst->abs_path), ac);
                        dst->is_header = sed_ends_with_ci(rc, ".h");
                        dst->trailing_nl = true;
                        dst->next_rev = 1;
                        dst->disk_lines = sed_count_file_lines(ac);
                    }
                }
            }
        }
    }

    if (old_docs) {
        for (uint32_t j = 0; j < old_count; ++j) {
            if (!old_used[j]) sed_doc_unload(&old_docs[j]);
        }
        free(old_docs);
    }

    ed->file_count = new_count;
    ed->active_idx = -1;
    if (prev_active[0]) {
        ed->active_idx = sed_match_file(ed, prev_active);
    }
    if (ed->active_idx < 0 && ed->file_count > 0) {
        ed->active_idx = 0;
        if (!ed->files[0].loaded) (void)sed_doc_load_from_disk(&ed->files[0]);
    }
    sed_rebind_diags(ed);
    ed->find_dirty = true;
    return ed->file_count;
}

bool ed_shader_ed_open_index(EdShaderEditor *ed, int32_t idx) {
    if (!ed || idx < 0 || (uint32_t)idx >= ed->file_count) return false;
    EdShaderDoc *d = &ed->files[idx];
    if (!d->loaded) {
        if (!sed_doc_load_from_disk(d)) {
            char msg[ED_SED_STATUS_MAX];
            snprintf(msg, sizeof(msg), "Failed to open %s", d->rel_path);
            ed_shader_ed_set_status(ed, msg, true);
            return false;
        }
    }
    ed->active_idx = idx;
    ed->find_dirty = true;
    ed->caret_blink_s = 0.0f;
    return true;
}

bool ed_shader_ed_open_file(EdShaderEditor *ed, const char *path_or_rel) {
    if (!ed || !path_or_rel || !path_or_rel[0]) return false;
    int32_t idx = sed_match_file(ed, path_or_rel);
    if (idx >= 0) return ed_shader_ed_open_index(ed, idx);

    /* Allow opening an external .metal/.h file (e.g. from a diagnostic) if it exists */
    struct stat st;
    if (stat(path_or_rel, &st) == 0 && S_ISREG(st.st_mode) &&
        ed->file_count < ED_SED_MAX_FILES) {
        EdShaderDoc *d = &ed->files[ed->file_count];
        memset(d, 0, sizeof(*d));
        sed_strcopy(d->abs_path, sizeof(d->abs_path), path_or_rel);
        sed_strcopy(d->rel_path, sizeof(d->rel_path), sed_basename(path_or_rel));
        d->is_header = sed_ends_with_ci(path_or_rel, ".h");
        d->trailing_nl = true;
        d->next_rev = 1;
        if (sed_doc_load_from_disk(d)) {
            ed->active_idx = (int32_t)ed->file_count++;
            sed_rebind_diags(ed);
            ed->find_dirty = true;
            return true;
        }
    }
    return false;
}

bool ed_shader_ed_save(EdShaderEditor *ed) {
    EdShaderDoc *d = sed_active_doc(ed);
    if (!d) return false;
    if (sed_doc_save_atomic(ed, d)) {
        char msg[ED_SED_STATUS_MAX];
        snprintf(msg, sizeof(msg), "Saved %s", d->rel_path);
        ed_shader_ed_set_status(ed, msg, false);
        ed_ui_toast(ED_TOAST_OK, "Saved %s", d->rel_path);
        return true;
    }
    char msg[ED_SED_STATUS_MAX];
    snprintf(msg, sizeof(msg), "Save failed: %s", d->rel_path);
    ed_shader_ed_set_status(ed, msg, true);
    ed_ui_toast(ED_TOAST_ERR, "Failed to save %s", d->rel_path);
    return false;
}

uint32_t ed_shader_ed_save_all(EdShaderEditor *ed) {
    if (!ed) return 0;
    uint32_t saved = 0;
    for (uint32_t i = 0; i < ed->file_count; ++i) {
        if (sed_doc_dirty(&ed->files[i])) {
            if (sed_doc_save_atomic(ed, &ed->files[i])) ++saved;
        }
    }
    if (saved > 0) {
        char msg[ED_SED_STATUS_MAX];
        snprintf(msg, sizeof(msg), "Saved %u file%s", saved, saved == 1u ? "" : "s");
        ed_shader_ed_set_status(ed, msg, false);
    }
    return saved;
}

bool ed_shader_ed_revert(EdShaderEditor *ed) {
    EdShaderDoc *d = sed_active_doc(ed);
    if (!d) return false;
    EdShaderPos keep = d->cur;
    if (!sed_doc_load_from_disk(d)) return false;
    d->cur = keep;
    sed_doc_clamp_pos(d, &d->cur);
    d->anc = d->cur;
    ed->find_dirty = true;
    ed_shader_ed_set_status(ed, "Reverted from disk", false);
    return true;
}

void ed_shader_ed_clear_diagnostics(EdShaderEditor *ed) {
    if (!ed) return;
    ed->diag_count = 0;
    ed->diag_err_count = 0;
    ed->diag_warn_count = 0;
    ed->diag_sel = -1;
    ed->diag_scroll_y = 0.0f;
    for (uint32_t i = 0; i < ed->file_count; ++i) {
        ed->files[i].err_count = 0;
        ed->files[i].warn_count = 0;
    }
}

static bool sed_parse_u32(const char *s, const char **out_end, uint32_t *out_v) {
    if (!sed_is_digit(*s)) return false;
    uint64_t v = 0;
    while (sed_is_digit(*s)) {
        v = v * 10u + (uint64_t)(*s - '0');
        if (v > 0xFFFFFFFFu) v = 0xFFFFFFFFu;
        ++s;
    }
    *out_end = s;
    *out_v = (uint32_t)v;
    return true;
}

/* Strips ANSI CSI sequences from a single line into dst. */
static size_t sed_strip_ansi(const char *src, size_t len, char *dst, size_t cap) {
    size_t w = 0;
    for (size_t i = 0; i < len && w + 1u < cap; ) {
        if (src[i] == '\x1B' && i + 1u < len && src[i + 1u] == '[') {
            i += 2u;
            while (i < len && !((src[i] >= '@' && src[i] <= '~'))) ++i;
            if (i < len) ++i;
            continue;
        }
        if (src[i] == '\r') { ++i; continue; }
        dst[w++] = src[i++];
    }
    dst[w] = '\0';
    return w;
}

uint32_t ed_shader_ed_set_diagnostics(EdShaderEditor *ed, const char *clang_stderr) {
    if (!ed) return 0;
    ed_shader_ed_clear_diagnostics(ed);
    if (!clang_stderr || !clang_stderr[0]) return 0;

    char clean[1024];
    const char *p = clang_stderr;
    while (*p && ed->diag_count < ED_SED_MAX_DIAGS) {
        const char *nl = strchr(p, '\n');
        size_t raw_len = nl ? (size_t)(nl - p) : strlen(p);
        size_t clen = sed_strip_ansi(p, raw_len, clean, sizeof(clean));
        p = nl ? (nl + 1) : (p + raw_len);
        if (clen < 8) continue;

        /* Scan for ":<line>:<col>: <kind>: <msg>" or ":<line>: <kind>: <msg>" */
        const char *s = clean;
        while (*s == ' ' || *s == '\t') ++s;
        for (const char *c = s + 1; *c; ++c) {
            if (*c != ':') continue;
            const char *after_ln = NULL;
            uint32_t line_no = 0;
            if (!sed_parse_u32(c + 1, &after_ln, &line_no) || line_no == 0) continue;
            if (*after_ln != ':') continue;

            uint32_t col_no = 0;
            const char *after_loc = after_ln + 1;
            const char *after_col = NULL;
            if (sed_parse_u32(after_loc, &after_col, &col_no) && *after_col == ':') {
                after_loc = after_col + 1;
            } else {
                col_no = 0;
            }
            while (*after_loc == ' ' || *after_loc == '\t') ++after_loc;

            EdShaderDiagKind kind = ED_SED_DIAG_NOTE;
            const char *msg = NULL;
            if (strncmp(after_loc, "fatal error:", 12) == 0) {
                kind = ED_SED_DIAG_ERROR; msg = after_loc + 12;
            } else if (strncmp(after_loc, "error:", 6) == 0) {
                kind = ED_SED_DIAG_ERROR; msg = after_loc + 6;
            } else if (strncmp(after_loc, "warning:", 8) == 0) {
                kind = ED_SED_DIAG_WARN; msg = after_loc + 8;
            } else if (strncmp(after_loc, "note:", 5) == 0) {
                kind = ED_SED_DIAG_NOTE; msg = after_loc + 5;
            } else {
                continue;
            }
            while (*msg == ' ' || *msg == '\t') ++msg;

            size_t flen = (size_t)(c - s);
            if (flen == 0) continue;

            EdShaderDiag *dg = &ed->diags[ed->diag_count++];
            memset(dg, 0, sizeof(*dg));
            if (flen >= sizeof(dg->file)) {
                /* Keep trailing path component so suffix/basename matching works */
                const char *tail = s + (flen - (sizeof(dg->file) - 1u));
                memcpy(dg->file, tail, sizeof(dg->file) - 1u);
                dg->file[sizeof(dg->file) - 1u] = '\0';
            } else {
                memcpy(dg->file, s, flen);
                dg->file[flen] = '\0';
            }
            sed_strcopy(dg->msg, sizeof(dg->msg), msg);
            dg->line = line_no;
            dg->col = col_no;
            dg->kind = kind;
            dg->file_idx = -1;
            if (kind == ED_SED_DIAG_ERROR) ed->diag_err_count++;
            else if (kind == ED_SED_DIAG_WARN) ed->diag_warn_count++;
            break;
        }
    }

    sed_rebind_diags(ed);
    if (ed->diag_err_count > 0 || ed->diag_warn_count > 0) {
        ed->diag_expanded = true;
    }
    return ed->diag_count;
}

bool ed_shader_ed_goto(EdShaderEditor *ed, const char *file_or_null,
                       uint32_t line_1, uint32_t col_1) {
    if (!ed) return false;
    if (file_or_null && file_or_null[0]) {
        if (!ed_shader_ed_open_file(ed, file_or_null)) return false;
    }
    EdShaderDoc *d = sed_active_doc(ed);
    if (!d) return false;
    uint32_t li = (line_1 > 0) ? (line_1 - 1u) : 0u;
    if (li >= d->line_count) li = d->line_count - 1u;
    uint32_t ci = (col_1 > 0) ? (col_1 - 1u) : 0u;
    if (ci > d->lines[li].len) ci = d->lines[li].len;
    d->cur = (EdShaderPos){ li, ci };
    d->anc = d->cur;
    d->pref_vcol = sed_byte_to_vcol(&d->lines[li], ci);
    ed->center_caret = true;
    ed->reveal_caret = true;
    ed->caret_blink_s = 0.0f;
    return true;
}

bool ed_shader_ed_insert_text(EdShaderEditor *ed, const char *utf8, size_t len) {
    EdShaderDoc *d = sed_active_doc(ed);
    if (!d || !utf8 || len == 0) return false;
    EdShaderPos lo, hi;
    sed_doc_sel_range(d, &lo, &hi);
    return sed_doc_apply_edit(ed, d, lo, hi, utf8, len, 0u);
}

bool ed_shader_ed_insert_snippet(EdShaderEditor *ed, EdShaderSnippetId snip) {
    if (!ed || (uint32_t)snip >= ED_SED_SNIP_COUNT) return false;
    EdShaderDoc *d = sed_active_doc(ed);
    if (!d) return false;

    EdShaderPos lo, hi;
    sed_doc_sel_range(d, &lo, &hi);
    const EdShaderLine *ln = &d->lines[lo.line];
    uint32_t ind = 0;
    while (ind < ln->len && ind < lo.col && sed_is_space(ln->data[ind])) ++ind;

    const char *src = k_snippets[snip].code;
    size_t slen = strlen(src);
    if (ind == 0) {
        return sed_doc_apply_edit(ed, d, lo, hi, src, slen, 0u);
    }

    /* Indent subsequent lines of the snippet to match current line */
    size_t nls = 0;
    for (size_t i = 0; i < slen; ++i) if (src[i] == '\n') ++nls;
    char *buf = (char *)malloc(slen + nls * ind + 1u);
    if (!buf) return false;
    size_t w = 0;
    for (size_t i = 0; i < slen; ++i) {
        buf[w++] = src[i];
        if (src[i] == '\n' && i + 1u < slen) {
            memcpy(buf + w, ln->data, ind);
            w += ind;
        }
    }
    buf[w] = '\0';
    bool ok = sed_doc_apply_edit(ed, d, lo, hi, buf, w, 0u);
    free(buf);
    return ok;
}

bool ed_shader_ed_undo(EdShaderEditor *ed) {
    EdShaderDoc *d = sed_active_doc(ed);
    if (!d || d->undo_pos == 0) return false;
    d->undo_pos--;
    EdShaderUndo *u = sed_undo_at(d, d->undo_pos);
    EdShaderPos dummy;
    if (!sed_doc_replace_raw(d, u->start, u->end_after,
                             u->removed ? u->removed : "", u->removed_len, &dummy)) {
        d->undo_pos++;
        return false;
    }
    d->cur = u->cur_before;
    d->anc = u->anc_before;
    sed_doc_clamp_pos(d, &d->cur);
    sed_doc_clamp_pos(d, &d->anc);
    d->pref_vcol = sed_byte_to_vcol(&d->lines[d->cur.line], d->cur.col);
    d->rev = u->rev_before;
    d->disk_lines = d->line_count;
    ed->reveal_caret = true;
    ed->caret_blink_s = 0.0f;
    ed->find_dirty = true;
    return true;
}

bool ed_shader_ed_redo(EdShaderEditor *ed) {
    EdShaderDoc *d = sed_active_doc(ed);
    if (!d || d->undo_pos >= d->undo_count) return false;
    EdShaderUndo *u = sed_undo_at(d, d->undo_pos);
    EdShaderPos end_after = u->start;
    /* Compute end of removed span starting at u->start */
    EdShaderPos rem_end = u->start;
    for (uint32_t i = 0; i < u->removed_len; ++i) {
        if (u->removed[i] == '\n') { rem_end.line++; rem_end.col = 0; }
        else rem_end.col++;
    }
    if (!sed_doc_replace_raw(d, u->start, rem_end,
                             u->inserted ? u->inserted : "", u->inserted_len, &end_after)) {
        return false;
    }
    d->undo_pos++;
    d->cur = u->cur_after;
    d->anc = u->anc_after;
    sed_doc_clamp_pos(d, &d->cur);
    sed_doc_clamp_pos(d, &d->anc);
    d->pref_vcol = sed_byte_to_vcol(&d->lines[d->cur.line], d->cur.col);
    d->rev = u->rev_after;
    d->disk_lines = d->line_count;
    ed->reveal_caret = true;
    ed->caret_blink_s = 0.0f;
    ed->find_dirty = true;
    return true;
}

bool ed_shader_ed_find_next(EdShaderEditor *ed, bool backward) {
    EdShaderDoc *d = sed_active_doc(ed);
    if (!d || ed->find_len == 0 || d->line_count == 0) return false;
    EdShaderPos lo, hi;
    sed_doc_sel_range(d, &lo, &hi);

    if (!backward) {
        uint32_t start_l = hi.line;
        uint32_t start_c = hi.col;
        for (uint32_t step = 0; step <= d->line_count; ++step) {
            uint32_t li = (start_l + step) % d->line_count;
            const EdShaderLine *ln = &d->lines[li];
            uint32_t c0 = (step == 0) ? start_c : 0u;
            uint32_t clim = (step == d->line_count) ? sed_min_u32(start_c, ln->len) : ln->len;
            if (ln->len < ed->find_len) continue;
            for (uint32_t c = c0; c + ed->find_len <= ln->len && c <= clim; ++c) {
                if (sed_match_at(ln->data, ln->len, c, ed->find_buf, ed->find_len, ed->find_case)) {
                    d->anc = (EdShaderPos){ li, c };
                    d->cur = (EdShaderPos){ li, c + ed->find_len };
                    d->pref_vcol = sed_byte_to_vcol(ln, d->cur.col);
                    ed->reveal_caret = true;
                    ed->center_caret = true;
                    ed->find_dirty = true;
                    return true;
                }
            }
        }
    } else {
        uint32_t start_l = lo.line;
        uint32_t start_c = lo.col;
        for (uint32_t step = 0; step <= d->line_count; ++step) {
            uint32_t li = (start_l + d->line_count - (step % d->line_count)) % d->line_count;
            const EdShaderLine *ln = &d->lines[li];
            if (ln->len < ed->find_len) continue;
            uint32_t max_c = ln->len - ed->find_len;
            if (step == 0) {
                if (start_c == 0) continue;
                max_c = sed_min_u32(max_c, start_c - 1u);
            }
            uint32_t min_c = (step == d->line_count) ? start_c : 0u;
            for (uint32_t c = max_c + 1u; c > min_c; --c) {
                uint32_t idx = c - 1u;
                if (sed_match_at(ln->data, ln->len, idx, ed->find_buf, ed->find_len, ed->find_case)) {
                    d->anc = (EdShaderPos){ li, idx };
                    d->cur = (EdShaderPos){ li, idx + ed->find_len };
                    d->pref_vcol = sed_byte_to_vcol(ln, d->cur.col);
                    ed->reveal_caret = true;
                    ed->center_caret = true;
                    ed->find_dirty = true;
                    return true;
                }
            }
        }
    }
    return false;
}

bool ed_shader_ed_wants_text(const EdShaderEditor *ed) {
    return ed && ed->focus != ED_SED_FOCUS_NONE;
}

bool ed_shader_ed_is_dirty(const EdShaderEditor *ed) {
    if (!ed || ed->active_idx < 0 || (uint32_t)ed->active_idx >= ed->file_count) return false;
    return sed_doc_dirty(&ed->files[ed->active_idx]);
}

uint32_t ed_shader_ed_dirty_count(const EdShaderEditor *ed) {
    if (!ed) return 0;
    uint32_t n = 0;
    for (uint32_t i = 0; i < ed->file_count; ++i) {
        if (sed_doc_dirty(&ed->files[i])) ++n;
    }
    return n;
}

const char *ed_shader_ed_active_path(const EdShaderEditor *ed) {
    if (!ed || ed->active_idx < 0 || (uint32_t)ed->active_idx >= ed->file_count) return "";
    return ed->files[ed->active_idx].abs_path;
}

const char *ed_shader_ed_active_rel(const EdShaderEditor *ed) {
    if (!ed || ed->active_idx < 0 || (uint32_t)ed->active_idx >= ed->file_count) return "";
    return ed->files[ed->active_idx].rel_path;
}

/* -------------------------------------------------------------------------- */
/* 9. Clipboard, Keyboard & Cursor Movement                                   */
/* -------------------------------------------------------------------------- */

static void sed_copy_to_pasteboard(const char *s, uint32_t len) {
    if (!s || len == 0) return;
    @autoreleasepool {
        NSString *ns = [[NSString alloc] initWithBytes:s length:len encoding:NSUTF8StringEncoding];
        if (!ns) return;
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        [pb clearContents];
        [pb setString:ns forType:NSPasteboardTypeString];
    }
}

static void sed_move_set(EdShaderEditor *ed, EdShaderDoc *d, EdShaderPos np,
                         bool keep_sel, bool update_pref) {
    sed_doc_clamp_pos(d, &np);
    d->cur = np;
    if (!keep_sel) d->anc = np;
    if (update_pref) d->pref_vcol = sed_byte_to_vcol(&d->lines[np.line], np.col);
    ed->reveal_caret = true;
    ed->caret_blink_s = 0.0f;
}

static EdShaderPos sed_word_left(const EdShaderDoc *d, EdShaderPos p) {
    if (p.col == 0) {
        if (p.line == 0) return p;
        return (EdShaderPos){ p.line - 1u, d->lines[p.line - 1u].len };
    }
    const char *s = d->lines[p.line].data;
    uint32_t c = p.col;
    while (c > 0 && sed_is_space(s[c - 1u])) --c;
    if (c > 0 && sed_is_ident(s[c - 1u])) {
        while (c > 0 && sed_is_ident(s[c - 1u])) --c;
    } else if (c > 0) {
        while (c > 0 && !sed_is_space(s[c - 1u]) && !sed_is_ident(s[c - 1u])) {
            c = sed_utf8_prev(s, c);
        }
    }
    return (EdShaderPos){ p.line, c };
}

static EdShaderPos sed_word_right(const EdShaderDoc *d, EdShaderPos p) {
    const EdShaderLine *ln = &d->lines[p.line];
    if (p.col >= ln->len) {
        if (p.line + 1u >= d->line_count) return p;
        return (EdShaderPos){ p.line + 1u, 0 };
    }
    const char *s = ln->data;
    uint32_t c = p.col;
    if (sed_is_ident(s[c])) {
        while (c < ln->len && sed_is_ident(s[c])) ++c;
    } else if (!sed_is_space(s[c])) {
        while (c < ln->len && !sed_is_space(s[c]) && !sed_is_ident(s[c])) {
            c = sed_utf8_next(s, ln->len, c);
        }
    }
    while (c < ln->len && sed_is_space(s[c])) ++c;
    return (EdShaderPos){ p.line, c };
}

static uint32_t sed_smart_home_col(const EdShaderLine *ln, uint32_t cur_col) {
    uint32_t first = 0;
    while (first < ln->len && sed_is_space(ln->data[first])) ++first;
    return (cur_col == first) ? 0u : first;
}

static void sed_indent_selection(EdShaderEditor *ed, EdShaderDoc *d, bool unindent) {
    EdShaderPos lo, hi;
    sed_doc_sel_range(d, &lo, &hi);
    uint32_t l0 = lo.line;
    uint32_t l1 = hi.line;
    if (l1 > l0 && hi.col == 0) --l1;

    EdShaderPos r0 = { l0, 0 };
    EdShaderPos r1 = { l1, d->lines[l1].len };
    size_t cap = 0;
    for (uint32_t i = l0; i <= l1; ++i) cap += d->lines[i].len + ED_SED_TAB_WIDTH + 1u;
    char *buf = (char *)malloc(cap + 1u);
    if (!buf) return;
    size_t w = 0;
    for (uint32_t i = l0; i <= l1; ++i) {
        const EdShaderLine *ln = &d->lines[i];
        if (!unindent) {
            if (ln->len > 0 || l0 == l1) {
                memcpy(buf + w, "    ", 4);
                w += 4;
            }
            if (ln->len) { memcpy(buf + w, ln->data, ln->len); w += ln->len; }
        } else {
            uint32_t skip = 0;
            if (ln->len > 0 && ln->data[0] == '\t') skip = 1u;
            else {
                while (skip < ED_SED_TAB_WIDTH && skip < ln->len && ln->data[skip] == ' ') ++skip;
            }
            if (ln->len > skip) {
                memcpy(buf + w, ln->data + skip, ln->len - skip);
                w += ln->len - skip;
            }
        }
        if (i < l1) buf[w++] = '\n';
    }
    buf[w] = '\0';
    if (sed_doc_apply_edit(ed, d, r0, r1, buf, w, 0u)) {
        d->anc = (EdShaderPos){ l0, 0 };
        d->cur = (EdShaderPos){ l1, d->lines[l1].len };
    }
    free(buf);
}

static void sed_insert_newline_autoindent(EdShaderEditor *ed, EdShaderDoc *d) {
    EdShaderPos lo, hi;
    sed_doc_sel_range(d, &lo, &hi);
    const EdShaderLine *ln = &d->lines[lo.line];
    uint32_t ind = 0;
    while (ind < lo.col && ind < ln->len && sed_is_space(ln->data[ind])) ++ind;

    bool open_brace = false;
    for (uint32_t i = lo.col; i > 0; --i) {
        char c = ln->data[i - 1u];
        if (sed_is_space(c)) continue;
        open_brace = (c == '{');
        break;
    }
    const EdShaderLine *rln = &d->lines[hi.line];
    bool close_brace = (open_brace && hi.col < rln->len && rln->data[hi.col] == '}');

    size_t cap = ind * 2u + 12u;
    char *buf = (char *)malloc(cap);
    if (!buf) return;
    size_t w = 0;
    buf[w++] = '\n';
    if (ind) { memcpy(buf + w, ln->data, ind); w += ind; }
    if (open_brace) { memcpy(buf + w, "    ", 4); w += 4; }
    uint32_t mid_col = ind + (open_brace ? 4u : 0u);
    if (close_brace) {
        buf[w++] = '\n';
        if (ind) { memcpy(buf + w, ln->data, ind); w += ind; }
    }
    buf[w] = '\0';
    if (sed_doc_apply_edit(ed, d, lo, hi, buf, w, 0u) && close_brace) {
        d->cur = (EdShaderPos){ lo.line + 1u, mid_col };
        d->anc = d->cur;
        d->pref_vcol = sed_byte_to_vcol(&d->lines[d->cur.line], d->cur.col);
    }
    free(buf);
}

static bool sed_edit_mini_input(const EdInput *in, char *buf, uint32_t *len, uint32_t cap) {
    bool changed = false;
    bool cmd = (in->mods & ED_MOD_CMD) != 0;
    bool ctrl = (in->mods & ED_MOD_CTRL) != 0;
    if (cmd && ed_ui_key_pressed(in, ED_KEY_V)) {
        @autoreleasepool {
            NSString *ns = [[NSPasteboard generalPasteboard] stringForType:NSPasteboardTypeString];
            const char *u8 = ns.UTF8String;
            if (u8) {
                for (size_t i = 0; u8[i] && *len + 1u < cap; ++i) {
                    if (u8[i] == '\n' || u8[i] == '\r') break;
                    buf[(*len)++] = u8[i];
                    changed = true;
                }
                buf[*len] = '\0';
            }
        }
    }
    if (ed_ui_key_pressed(in, ED_KEY_BACKSPACE) && *len > 0) {
        if (cmd) *len = 0;
        else *len = sed_utf8_prev(buf, *len);
        buf[*len] = '\0';
        changed = true;
    }
    if (!cmd && !ctrl && in->text_len > 0) {
        uint32_t tl = sed_min_u32(in->text_len, (uint32_t)sizeof(in->text_utf8));
        for (uint32_t i = 0; i < tl && *len + 1u < cap; ++i) {
            uint8_t ch = (uint8_t)in->text_utf8[i];
            if (ch < 0x20u || ch == 0x7Fu) continue;
            buf[(*len)++] = (char)ch;
            changed = true;
        }
        buf[*len] = '\0';
    }
    return changed;
}

static void sed_open_find(EdShaderEditor *ed, EdShaderDoc *d) {
    ed->find_open = true;
    ed->focus = ED_SED_FOCUS_FIND;
    if (d && sed_doc_has_sel(d)) {
        EdShaderPos lo, hi;
        sed_doc_sel_range(d, &lo, &hi);
        if (lo.line == hi.line && hi.col > lo.col) {
            uint32_t n = sed_min_u32(hi.col - lo.col, ED_SED_FIND_MAX - 1u);
            memcpy(ed->find_buf, d->lines[lo.line].data + lo.col, n);
            ed->find_buf[n] = '\0';
            ed->find_len = n;
        }
    }
    ed->find_dirty = true;
}

static void sed_handle_keyboard(EdShaderEditor *ed, const EdInput *in, uint32_t page_lines) {
    if (!in || ed->focus == ED_SED_FOCUS_NONE || ed_ui_is_text_active()) return;

    bool shift = (in->mods & ED_MOD_SHIFT) != 0;
    bool cmd   = (in->mods & ED_MOD_CMD) != 0;
    bool opt   = (in->mods & ED_MOD_OPT) != 0;
    bool ctrl  = (in->mods & ED_MOD_CTRL) != 0;
    EdShaderDoc *d = sed_active_doc(ed);

    /* Global editor shortcuts (active whenever any part of shader editor is focused) */
    if (cmd && !opt && !ctrl && ed_ui_key_pressed(in, ED_KEY_S)) {
        if (shift) (void)ed_shader_ed_save_all(ed);
        else (void)ed_shader_ed_save(ed);
        return;
    }
    if (cmd && !opt && !ctrl && ed_ui_key_pressed(in, ED_KEY_F)) {
        sed_open_find(ed, d);
        return;
    }
    if (cmd && !opt && !ctrl && ed_ui_key_pressed(in, ED_KEY_G)) {
        if (ed->find_len > 0) (void)ed_shader_ed_find_next(ed, shift);
        return;
    }

    if (ed->focus == ED_SED_FOCUS_FILTER) {
        if (ed_ui_key_pressed(in, ED_KEY_ESC)) {
            if (ed->filter_len > 0) { ed->filter[0] = '\0'; ed->filter_len = 0; }
            else ed->focus = ED_SED_FOCUS_CODE;
            return;
        }
        if (ed_ui_key_pressed(in, ED_KEY_RETURN) || ed_ui_key_pressed(in, SED_KEY_KP_ENTER)) {
            for (uint32_t i = 0; i < ed->file_count; ++i) {
                if (sed_contains_ci(ed->files[i].rel_path, ed->filter)) {
                    ed_shader_ed_open_index(ed, (int32_t)i);
                    ed->focus = ED_SED_FOCUS_CODE;
                    break;
                }
            }
            return;
        }
        if (sed_edit_mini_input(in, ed->filter, &ed->filter_len, ED_SED_FILTER_MAX)) {
            ed->file_scroll_y = 0.0f;
        }
        return;
    }

    if (ed->focus == ED_SED_FOCUS_FIND) {
        if (ed_ui_key_pressed(in, ED_KEY_ESC)) {
            ed->find_open = false;
            ed->focus = ED_SED_FOCUS_CODE;
            return;
        }
        if (ed_ui_key_pressed(in, ED_KEY_RETURN) || ed_ui_key_pressed(in, SED_KEY_KP_ENTER)) {
            (void)ed_shader_ed_find_next(ed, shift);
            return;
        }
        if (sed_edit_mini_input(in, ed->find_buf, &ed->find_len, ED_SED_FIND_MAX)) {
            ed->find_dirty = true;
            if (d && ed->find_len > 0) {
                /* Jump from selection start so incremental typing stays on current match */
                EdShaderPos lo, hi;
                sed_doc_sel_range(d, &lo, &hi);
                d->cur = lo;
                d->anc = lo;
                (void)ed_shader_ed_find_next(ed, false);
            }
        }
        return;
    }

    /* ED_SED_FOCUS_CODE */
    if (!d) return;

    uint8_t kc = in->key_count > 8u ? 8u : in->key_count;
    for (uint8_t ki = 0; ki < kc; ++ki) {
        uint16_t k = in->key_down[ki];
        if (k == ED_KEY_ESC) {
            if (ed->snippet_open) ed->snippet_open = false;
            else if (ed->find_open) ed->find_open = false;
            else if (sed_doc_has_sel(d)) d->anc = d->cur;
            else ed->focus = ED_SED_FOCUS_NONE;
            continue;
        }
        if (cmd && !opt && !ctrl) {
            if (k == ED_KEY_A) {
                d->anc = (EdShaderPos){ 0, 0 };
                d->cur = (EdShaderPos){ d->line_count - 1u, d->lines[d->line_count - 1u].len };
                ed->caret_blink_s = 0.0f;
                continue;
            }
            if (k == ED_KEY_C || k == ED_KEY_X) {
                if (sed_doc_has_sel(d)) {
                    EdShaderPos lo, hi;
                    sed_doc_sel_range(d, &lo, &hi);
                    uint32_t slen = 0;
                    char *s = sed_doc_extract(d, lo, hi, &slen);
                    if (s) {
                        sed_copy_to_pasteboard(s, slen);
                        free(s);
                    }
                    if (k == ED_KEY_X) {
                        (void)sed_doc_apply_edit(ed, d, lo, hi, "", 0, 0u);
                    }
                }
                continue;
            }
            if (k == ED_KEY_V) {
                @autoreleasepool {
                    NSString *ns = [[NSPasteboard generalPasteboard] stringForType:NSPasteboardTypeString];
                    const char *u8 = ns.UTF8String;
                    if (u8 && u8[0]) {
                        (void)ed_shader_ed_insert_text(ed, u8, strlen(u8));
                    }
                }
                continue;
            }
            if (k == ED_KEY_Z) {
                if (shift) (void)ed_shader_ed_redo(ed);
                else (void)ed_shader_ed_undo(ed);
                continue;
            }
        }

        if (k == ED_KEY_LEFT) {
            if (!shift && !cmd && !opt && sed_doc_has_sel(d)) {
                EdShaderPos lo, hi;
                sed_doc_sel_range(d, &lo, &hi);
                sed_move_set(ed, d, lo, false, true);
            } else if (cmd) {
                uint32_t c = sed_smart_home_col(&d->lines[d->cur.line], d->cur.col);
                sed_move_set(ed, d, (EdShaderPos){ d->cur.line, c }, shift, true);
            } else if (opt) {
                sed_move_set(ed, d, sed_word_left(d, d->cur), shift, true);
            } else {
                EdShaderPos np = d->cur;
                if (np.col > 0) np.col = sed_utf8_prev(d->lines[np.line].data, np.col);
                else if (np.line > 0) { np.line--; np.col = d->lines[np.line].len; }
                sed_move_set(ed, d, np, shift, true);
            }
        } else if (k == ED_KEY_RIGHT) {
            if (!shift && !cmd && !opt && sed_doc_has_sel(d)) {
                EdShaderPos lo, hi;
                sed_doc_sel_range(d, &lo, &hi);
                sed_move_set(ed, d, hi, false, true);
            } else if (cmd) {
                sed_move_set(ed, d, (EdShaderPos){ d->cur.line, d->lines[d->cur.line].len }, shift, true);
            } else if (opt) {
                sed_move_set(ed, d, sed_word_right(d, d->cur), shift, true);
            } else {
                EdShaderPos np = d->cur;
                if (np.col < d->lines[np.line].len) {
                    np.col = sed_utf8_next(d->lines[np.line].data, d->lines[np.line].len, np.col);
                } else if (np.line + 1u < d->line_count) {
                    np.line++; np.col = 0;
                }
                sed_move_set(ed, d, np, shift, true);
            }
        } else if (k == ED_KEY_UP) {
            if (cmd) {
                sed_move_set(ed, d, (EdShaderPos){ 0, 0 }, shift, true);
            } else {
                uint32_t nl = (d->cur.line > 0) ? (d->cur.line - 1u) : 0u;
                uint32_t nc = (d->cur.line > 0) ? sed_vcol_to_byte(&d->lines[nl], d->pref_vcol) : 0u;
                sed_move_set(ed, d, (EdShaderPos){ nl, nc }, shift, false);
            }
        } else if (k == ED_KEY_DOWN) {
            if (cmd) {
                uint32_t last = d->line_count - 1u;
                sed_move_set(ed, d, (EdShaderPos){ last, d->lines[last].len }, shift, true);
            } else {
                uint32_t last = d->line_count - 1u;
                uint32_t nl = (d->cur.line < last) ? (d->cur.line + 1u) : last;
                uint32_t nc = (d->cur.line < last)
                    ? sed_vcol_to_byte(&d->lines[nl], d->pref_vcol)
                    : d->lines[last].len;
                sed_move_set(ed, d, (EdShaderPos){ nl, nc }, shift, false);
            }
        } else if (k == SED_KEY_HOME) {
            if (cmd) sed_move_set(ed, d, (EdShaderPos){ 0, 0 }, shift, true);
            else {
                uint32_t c = sed_smart_home_col(&d->lines[d->cur.line], d->cur.col);
                sed_move_set(ed, d, (EdShaderPos){ d->cur.line, c }, shift, true);
            }
        } else if (k == SED_KEY_END) {
            if (cmd) {
                uint32_t last = d->line_count - 1u;
                sed_move_set(ed, d, (EdShaderPos){ last, d->lines[last].len }, shift, true);
            } else {
                sed_move_set(ed, d, (EdShaderPos){ d->cur.line, d->lines[d->cur.line].len }, shift, true);
            }
        } else if (k == SED_KEY_PAGE_UP) {
            uint32_t step = sed_max_u32(1u, page_lines);
            uint32_t nl = (d->cur.line > step) ? (d->cur.line - step) : 0u;
            uint32_t nc = sed_vcol_to_byte(&d->lines[nl], d->pref_vcol);
            sed_move_set(ed, d, (EdShaderPos){ nl, nc }, shift, false);
        } else if (k == SED_KEY_PAGE_DN) {
            uint32_t step = sed_max_u32(1u, page_lines);
            uint32_t nl = sed_min_u32(d->line_count - 1u, d->cur.line + step);
            uint32_t nc = sed_vcol_to_byte(&d->lines[nl], d->pref_vcol);
            sed_move_set(ed, d, (EdShaderPos){ nl, nc }, shift, false);
        } else if (k == ED_KEY_BACKSPACE) {
            if (sed_doc_has_sel(d)) {
                EdShaderPos lo, hi;
                sed_doc_sel_range(d, &lo, &hi);
                (void)sed_doc_apply_edit(ed, d, lo, hi, "", 0, 0u);
            } else if (cmd) {
                if (d->cur.col > 0) {
                    (void)sed_doc_apply_edit(ed, d, (EdShaderPos){ d->cur.line, 0 }, d->cur, "", 0, 0u);
                }
            } else if (opt) {
                EdShaderPos wl = sed_word_left(d, d->cur);
                (void)sed_doc_apply_edit(ed, d, wl, d->cur, "", 0, 0u);
            } else {
                EdShaderPos a = d->cur;
                if (a.col > 0) a.col = sed_utf8_prev(d->lines[a.line].data, a.col);
                else if (a.line > 0) { a.line--; a.col = d->lines[a.line].len; }
                (void)sed_doc_apply_edit(ed, d, a, d->cur, "", 0, 2u);
            }
        } else if (k == ED_KEY_DELETE) {
            if (sed_doc_has_sel(d)) {
                EdShaderPos lo, hi;
                sed_doc_sel_range(d, &lo, &hi);
                (void)sed_doc_apply_edit(ed, d, lo, hi, "", 0, 0u);
            } else {
                EdShaderPos b = d->cur;
                if (b.col < d->lines[b.line].len) {
                    b.col = sed_utf8_next(d->lines[b.line].data, d->lines[b.line].len, b.col);
                } else if (b.line + 1u < d->line_count) {
                    b.line++; b.col = 0;
                }
                (void)sed_doc_apply_edit(ed, d, d->cur, b, "", 0, 0u);
            }
        } else if (k == ED_KEY_TAB) {
            if (shift) {
                sed_indent_selection(ed, d, true);
            } else if (sed_doc_has_sel(d) && d->cur.line != d->anc.line) {
                sed_indent_selection(ed, d, false);
            } else {
                EdShaderPos lo, hi;
                sed_doc_sel_range(d, &lo, &hi);
                (void)sed_doc_apply_edit(ed, d, lo, hi, "    ", 4, 0u);
            }
        } else if (k == ED_KEY_RETURN || k == SED_KEY_KP_ENTER) {
            sed_insert_newline_autoindent(ed, d);
        }
    }

    /* Committed UTF-8 text input */
    if (!cmd && !ctrl && in->text_len > 0) {
        char filt[32];
        uint32_t fl = 0;
        uint32_t tl = sed_min_u32(in->text_len, (uint32_t)sizeof(in->text_utf8));
        for (uint32_t i = 0; i < tl; ++i) {
            uint8_t ch = (uint8_t)in->text_utf8[i];
            if (ch < 0x20u || ch == 0x7Fu) continue;
            filt[fl++] = (char)ch;
        }
        if (fl > 0) {
            EdShaderPos lo, hi;
            sed_doc_sel_range(d, &lo, &hi);
            uint8_t mk = (sed_pos_cmp(lo, hi) == 0 && fl <= 4u) ? 1u : 0u;
            (void)sed_doc_apply_edit(ed, d, lo, hi, filt, fl, mk);
        }
    }
}

/* -------------------------------------------------------------------------- */
/* 10. Immediate-Mode Rendering (`ed_shader_ed_draw`)                         */
/* -------------------------------------------------------------------------- */

static EdShaderPos sed_hit_code(const EdShaderDoc *d, EdRect code_r,
                                float char_w, float line_h, float mx, float my) {
    float ry = (my - (code_r.y + SED_CODE_PAD_Y)) + d->scroll_y;
    int32_t li = (int32_t)floorf(ry / line_h);
    if (li < 0) li = 0;
    if ((uint32_t)li >= d->line_count) li = (int32_t)d->line_count - 1;
    float rx = (mx - (code_r.x + SED_CODE_PAD_X)) + d->scroll_x;
    uint32_t vc = (rx <= 0.0f) ? 0u : (uint32_t)floorf(rx / char_w + 0.5f);
    uint32_t col = sed_vcol_to_byte(&d->lines[li], vc);
    return (EdShaderPos){ (uint32_t)li, col };
}

static const EdShaderDiag *sed_line_worst_diag(const EdShaderEditor *ed,
                                               int32_t file_idx, uint32_t line_1) {
    const EdShaderDiag *best = NULL;
    for (uint32_t i = 0; i < ed->diag_count; ++i) {
        const EdShaderDiag *dg = &ed->diags[i];
        if (dg->file_idx != file_idx || dg->line != line_1) continue;
        if (!best || dg->kind > best->kind) best = dg;
    }
    return best;
}

static void sed_draw_mini_box(EdRect r, const char *buf, uint32_t len,
                              const char *placeholder, bool focused, float blink_s) {
    uint32_t bdr = focused ? ED_COL_GOLD : SED_COL_BORDER_SUB;
    ed_ui_draw_rect(r, ED_UI_RAD_CTRL, ED_COL_INPUT_WELL, bdr, 1.0f);
    EdRect inner = { r.x + 6.0f, r.y, fmaxf(0.0f, r.w - 12.0f), r.h };
    ed_ui_push_clip(inner);
    if (len == 0) {
        ed_ui_label_at(inner, placeholder, ED_FONT_UI_SM, ED_COL_TEXT_MUTED, -1);
    } else {
        float tw = ed_ui_measure_text(buf, ED_FONT_MONO);
        float ox = (tw > inner.w - 4.0f) ? (inner.w - 4.0f - tw) : 0.0f;
        ed_ui_label_at((EdRect){ inner.x + ox, inner.y, tw + 12.0f, inner.h },
                       buf, ED_FONT_MONO, ED_COL_TEXT_PRIMARY, -1);
    }
    if (focused && fmodf(blink_s, 1.0f) < 0.55f) {
        float tw = (len > 0) ? ed_ui_measure_text(buf, ED_FONT_MONO) : 0.0f;
        float cx = inner.x + fminf(tw, fmaxf(0.0f, inner.w - 4.0f));
        ed_ui_draw_rect((EdRect){ cx, r.y + 3.0f, 1.5f, fmaxf(2.0f, r.h - 6.0f) },
                        0.0f, SED_COL_CARET, 0u, 0.0f);
    }
    ed_ui_pop_clip();
}

bool ed_shader_ed_draw(EdShaderEditor *ed, EdRect rect) {
    if (!ed || rect.w < 120.0f || rect.h < 80.0f) return false;

    const EdInput *in = ed_ui_get_input();
    float dt = sed_clampf(ed_ui_get_dt(), 0.0f, 0.1f);
    float dpr = ed_ui_get_dpr();
    float hl = (dpr > 0.0f) ? (1.0f / dpr) : 1.0f;

    ed->time_s += dt;
    ed->caret_blink_s += dt;
    if (ed->status_timer_s > 0.0f) {
        ed->status_timer_s -= dt;
        if (ed->status_timer_s <= 0.0f) ed->status[0] = '\0';
    }

    /* Measure monospace glyph cell width */
    float m10 = ed_ui_measure_text("MMMMMMMMMM", ED_FONT_MONO);
    ed->char_w = (m10 > 10.0f) ? (m10 * 0.1f) : 6.9f;
    ed->line_h = SED_LINE_H_DEFAULT;

    bool l_pressed = in && (in->pressed & ED_MB_LEFT) != 0;
    bool l_down    = in && (in->buttons & ED_MB_LEFT) != 0;
    float mx = in ? in->mx : -1.0f;
    float my = in ? in->my : -1.0f;
    bool in_popup = ed_ui_is_point_in_popup(mx, my);

    if (!l_down || (in && in->focus_lost)) ed->drag_mode = SED_DRAG_NONE;
    if (in && in->focus_lost) {
        ed->focus = ED_SED_FOCUS_NONE;
        ed->snippet_open = false;
    }

    /* Partition outer rect: toolbar, bottom diagnostics, optional sidebar, code */
    ed_ui_push_id_str("##ed_shader_editor");
    ed_ui_draw_rect(rect, ED_UI_RAD_CTRL, SED_COL_BG, ED_COL_BORDER, hl);
    ed_ui_push_clip(rect);

    EdRect tb_r = { rect.x, rect.y, rect.w, SED_TOOLBAR_H };

    uint32_t diag_vis_rows = 0;
    if (ed->diag_expanded && ed->diag_count > 0) {
        diag_vis_rows = sed_min_u32(ed->diag_count, 4u);
    }
    float diag_h = SED_DIAG_HDR_H + (float)diag_vis_rows * SED_DIAG_ROW_H;
    if (diag_h > rect.h * 0.42f) diag_h = fmaxf(SED_DIAG_HDR_H, floorf(rect.h * 0.42f));
    EdRect diag_r = { rect.x, rect.y + rect.h - diag_h, rect.w, diag_h };

    float mid_y = tb_r.y + tb_r.h;
    float mid_h = fmaxf(24.0f, diag_r.y - mid_y);

    bool show_side = ed->sidebar_open && rect.w >= 360.0f;
    float side_w = show_side ? fminf(ed->sidebar_w, rect.w * 0.36f) : 0.0f;
    EdRect side_r = { rect.x, mid_y, side_w, mid_h };
    EdRect main_r = { rect.x + side_w, mid_y, rect.w - side_w, mid_h };

    EdRect find_r = { 0, 0, 0, 0 };
    if (ed->find_open && main_r.h > SED_FIND_H + 32.0f) {
        find_r = (EdRect){ main_r.x, main_r.y, main_r.w, SED_FIND_H };
        main_r.y += SED_FIND_H;
        main_r.h -= SED_FIND_H;
    }

    EdShaderDoc *doc = sed_active_doc(ed);

    /* ------------------------------------------------------------------ */
    /* A. Toolbar                                                         */
    /* ------------------------------------------------------------------ */
    ed_ui_draw_rect(tb_r, 0.0f, SED_COL_TOOLBAR_BG, 0u, 0.0f);
    ed_ui_draw_line((EdVec2){ tb_r.x, tb_r.y + tb_r.h },
                    (EdVec2){ tb_r.x + tb_r.w, tb_r.y + tb_r.h },
                    hl, SED_COL_BORDER_SUB, false);

    float lx = tb_r.x + 6.0f;
    float by = tb_r.y + 4.0f;
    float bh = tb_r.h - 8.0f;

    if (ed_ui_button_at((EdRect){ lx, by, 48.0f, bh },
                        ed->sidebar_open ? "Files" : "Files+",
                        ed->sidebar_open ? ED_BTN_DEFAULT : ED_BTN_GHOST)) {
        ed->sidebar_open = !ed->sidebar_open;
    }
    lx += 54.0f;

    /* Right-side toolbar buttons */
    float rx = tb_r.x + tb_r.w - 6.0f;
    bool is_dirty = sed_doc_dirty(doc);
    EdRect save_r = { rx - 52.0f, by, 52.0f, bh }; rx -= 56.0f;
    if (ed_ui_button_at(save_r, is_dirty ? "Save*" : "Save",
                        is_dirty ? ED_BTN_PRIMARY : ED_BTN_DEFAULT)) {
        (void)ed_shader_ed_save(ed);
    }

    EdRect snip_btn_r = { rx - 68.0f, by, 68.0f, bh }; rx -= 72.0f;
    if (ed_ui_button_at(snip_btn_r, "Snippet v", ED_BTN_DEFAULT)) {
        ed->snippet_open = !ed->snippet_open;
    }

    EdRect find_btn_r = { rx - 44.0f, by, 44.0f, bh }; rx -= 48.0f;
    if (ed_ui_button_at(find_btn_r, "Find", ed->find_open ? ED_BTN_PRIMARY : ED_BTN_GHOST)) {
        if (ed->find_open) { ed->find_open = false; ed->focus = ED_SED_FOCUS_CODE; }
        else sed_open_find(ed, doc);
    }

    if (is_dirty && rx - lx > 140.0f) {
        EdRect rev_r = { rx - 50.0f, by, 50.0f, bh }; rx -= 54.0f;
        if (ed_ui_button_at(rev_r, "Revert", ED_BTN_GHOST)) {
            (void)ed_shader_ed_revert(ed);
        }
    }

    /* Active file title + dirty dot + cursor Ln:Col */
    if (doc && rx > lx + 40.0f) {
        if (is_dirty) {
            ed_ui_draw_circle((EdVec2){ lx + 4.0f, tb_r.y + tb_r.h * 0.5f },
                              3.2f, ED_COL_GOLD, 0u, 0.0f);
            lx += 12.0f;
        }
        char pos_str[48];
        uint32_t vc = sed_byte_to_vcol(&doc->lines[doc->cur.line], doc->cur.col);
        snprintf(pos_str, sizeof(pos_str), "Ln %u, Col %u  (%uL)",
                 doc->cur.line + 1u, vc + 1u, doc->line_count);
        float pw = ed_ui_measure_text(pos_str, ED_FONT_UI_SM);
        float title_w = rx - lx - 8.0f;
        if (title_w > pw + 90.0f) {
            ed_ui_label_at((EdRect){ rx - pw - 4.0f, tb_r.y, pw + 4.0f, tb_r.h },
                           pos_str, ED_FONT_UI_SM, ED_COL_TEXT_MUTED, 1);
            title_w -= (pw + 10.0f);
        }
        if (ed->status[0] && title_w > 180.0f) {
            float sw = fminf(ed_ui_measure_text(ed->status, ED_FONT_UI_SM), title_w * 0.45f);
            ed_ui_label_at((EdRect){ lx + title_w - sw, tb_r.y, sw + 4.0f, tb_r.h },
                           ed->status, ED_FONT_UI_SM,
                           ed->status_is_err ? ED_COL_ERR : ED_COL_OK, 1);
            title_w -= (sw + 10.0f);
        }
        ed_ui_label_at((EdRect){ lx, tb_r.y, fmaxf(20.0f, title_w), tb_r.h },
                       doc->rel_path, ED_FONT_UI_SEMI, ED_COL_TEXT_PRIMARY, -1);
    }

    /* ------------------------------------------------------------------ */
    /* B. File Picker Sidebar                                             */
    /* ------------------------------------------------------------------ */
    if (show_side) {
        ed_ui_draw_rect(side_r, 0.0f, SED_COL_SIDEBAR_BG, 0u, 0.0f);
        ed_ui_draw_line((EdVec2){ side_r.x + side_r.w, side_r.y },
                        (EdVec2){ side_r.x + side_r.w, side_r.y + side_r.h },
                        hl, SED_COL_BORDER_SUB, false);

        EdRect filt_r = { side_r.x + 5.0f, side_r.y + 5.0f, side_r.w - 32.0f, 20.0f };
        EdRect ref_r  = { side_r.x + side_r.w - 24.0f, side_r.y + 5.0f, 20.0f, 20.0f };
        if (l_pressed && !in_popup && ed_ui_rect_contains(filt_r, mx, my)) {
            ed->focus = ED_SED_FOCUS_FILTER;
            ed->caret_blink_s = 0.0f;
        }
        sed_draw_mini_box(filt_r, ed->filter, ed->filter_len, "Filter shaders...",
                          ed->focus == ED_SED_FOCUS_FILTER, ed->caret_blink_s);
        if (ed_ui_button_at(ref_r, "R", ED_BTN_GHOST)) {
            (void)ed_shader_ed_refresh_files(ed);
            doc = sed_active_doc(ed);
        }

        EdRect flist_r = { side_r.x, side_r.y + 30.0f, side_r.w - 1.0f,
                           fmaxf(0.0f, side_r.h - 30.0f) };

        /* Gather filtered indices */
        uint32_t vis_idx[ED_SED_MAX_FILES];
        uint32_t vis_n = 0;
        for (uint32_t i = 0; i < ed->file_count; ++i) {
            if (sed_contains_ci(ed->files[i].rel_path, ed->filter)) {
                vis_idx[vis_n++] = i;
            }
        }
        float total_fh = (float)vis_n * SED_FILE_ROW_H;
        float max_fs = fmaxf(0.0f, total_fh - flist_r.h);
        if (in && !in_popup && ed_ui_rect_contains(flist_r, mx, my) &&
            fabsf(in->scroll_y) > 0.001f) {
            float step = in->precise_scroll ? 1.0f : 24.0f;
            ed->file_scroll_y = sed_clampf(ed->file_scroll_y - in->scroll_y * step, 0.0f, max_fs);
        }
        ed->file_scroll_y = sed_clampf(ed->file_scroll_y, 0.0f, max_fs);

        ed_ui_push_clip(flist_r);
        for (uint32_t vi = 0; vi < vis_n; ++vi) {
            float ry = flist_r.y + (float)vi * SED_FILE_ROW_H - ed->file_scroll_y;
            if (ry + SED_FILE_ROW_H < flist_r.y) continue;
            if (ry > flist_r.y + flist_r.h) break;
            uint32_t fi = vis_idx[vi];
            const EdShaderDoc *fd = &ed->files[fi];
            EdRect row_r = { flist_r.x + 2.0f, ry, flist_r.w - 4.0f, SED_FILE_ROW_H };
            bool sel = ((int32_t)fi == ed->active_idx);
            bool hov = !in_popup && ed_ui_rect_contains(row_r, mx, my);
            if (sel) {
                ed_ui_draw_rect(row_r, 3.0f, SED_COL_FILE_SEL, 0u, 0.0f);
                ed_ui_draw_rect((EdRect){ row_r.x, row_r.y + 3.0f, 2.0f, row_r.h - 6.0f },
                                1.0f, ED_COL_GOLD, 0u, 0.0f);
            } else if (hov) {
                ed_ui_draw_rect(row_r, 3.0f, SED_COL_FILE_HOV, 0u, 0.0f);
            }
            if (hov && l_pressed) {
                if (ed_shader_ed_open_index(ed, (int32_t)fi)) {
                    doc = sed_active_doc(ed);
                    ed->focus = ED_SED_FOCUS_CODE;
                }
            }

            float ix = row_r.x + 7.0f;
            float cy = row_r.y + row_r.h * 0.5f;
            if (fd->err_count > 0) {
                ed_ui_draw_circle((EdVec2){ ix + 2.5f, cy }, 3.0f, ED_COL_ERR, 0u, 0.0f);
            } else if (fd->warn_count > 0) {
                ed_ui_draw_circle((EdVec2){ ix + 2.5f, cy }, 3.0f, ED_COL_WARN, 0u, 0.0f);
            } else if (sed_doc_dirty(fd)) {
                ed_ui_draw_circle((EdVec2){ ix + 2.5f, cy }, 3.0f, ED_COL_GOLD, 0u, 0.0f);
            } else {
                uint32_t dot_c = fd->is_header ? 0x806CB6FFu : 0x55F0B24Cu;
                ed_ui_draw_circle((EdVec2){ ix + 2.5f, cy }, 1.8f, dot_c, 0u, 0.0f);
            }
            ix += 10.0f;

            char lc[16];
            uint32_t lnum = fd->loaded ? fd->line_count : fd->disk_lines;
            snprintf(lc, sizeof(lc), "%u", lnum);
            float lcw = ed_ui_measure_text(lc, ED_FONT_UI_SM);
            float name_w = fmaxf(10.0f, (row_r.x + row_r.w - 6.0f - lcw - 4.0f) - ix);
            uint32_t nc = sel ? ED_COL_TEXT_PRIMARY
                              : (fd->is_header ? ED_COL_TEXT_SECONDARY : 0xFFD0D6E2u);
            ed_ui_label_at((EdRect){ ix, row_r.y, name_w, row_r.h },
                           fd->rel_path, ED_FONT_UI_SM, nc, -1);
            ed_ui_label_at((EdRect){ row_r.x + row_r.w - lcw - 5.0f, row_r.y, lcw + 2.0f, row_r.h },
                           lc, ED_FONT_UI_SM, ED_COL_TEXT_MUTED, 1);
        }
        if (max_fs > 0.0f) {
            float th = fmaxf(18.0f, flist_r.h * (flist_r.h / total_fh));
            float ty = flist_r.y + (ed->file_scroll_y / max_fs) * (flist_r.h - th);
            ed_ui_draw_rect((EdRect){ flist_r.x + flist_r.w - 4.0f, ty, 3.0f, th },
                            1.5f, SED_COL_SCROLL_THM, 0u, 0.0f);
        }
        ed_ui_pop_clip();
    }

    /* ------------------------------------------------------------------ */
    /* C. Inline Find Bar (Cmd+F)                                         */
    /* ------------------------------------------------------------------ */
    if (find_r.h > 0.0f) {
        ed_ui_draw_rect(find_r, 0.0f, ED_COL_SURFACE, 0u, 0.0f);
        ed_ui_draw_line((EdVec2){ find_r.x, find_r.y + find_r.h },
                        (EdVec2){ find_r.x + find_r.w, find_r.y + find_r.h },
                        hl, SED_COL_BORDER_SUB, false);
        float fx = find_r.x + 6.0f;
        float fy = find_r.y + 3.0f;
        float fh = find_r.h - 6.0f;
        float box_w = fminf(220.0f, fmaxf(90.0f, find_r.w - 190.0f));
        EdRect fbox = { fx, fy, box_w, fh };
        if (l_pressed && !in_popup && ed_ui_rect_contains(fbox, mx, my)) {
            ed->focus = ED_SED_FOCUS_FIND;
            ed->caret_blink_s = 0.0f;
        }
        sed_draw_mini_box(fbox, ed->find_buf, ed->find_len, "Find in shader...",
                          ed->focus == ED_SED_FOCUS_FIND, ed->caret_blink_s);
        fx += box_w + 4.0f;

        if (ed_ui_button_at((EdRect){ fx, fy, 26.0f, fh }, "Aa",
                            ed->find_case ? ED_BTN_PRIMARY : ED_BTN_GHOST)) {
            ed->find_case = !ed->find_case;
            ed->find_dirty = true;
        }
        fx += 30.0f;
        if (ed_ui_button_at((EdRect){ fx, fy, 24.0f, fh }, "<", ED_BTN_DEFAULT)) {
            (void)ed_shader_ed_find_next(ed, true);
        }
        fx += 27.0f;
        if (ed_ui_button_at((EdRect){ fx, fy, 24.0f, fh }, ">", ED_BTN_DEFAULT)) {
            (void)ed_shader_ed_find_next(ed, false);
        }
        fx += 30.0f;

        sed_update_find_counts(ed, doc);
        char cnt[32];
        if (ed->find_len == 0) cnt[0] = '\0';
        else if (ed->find_match_count == 0) snprintf(cnt, sizeof(cnt), "No matches");
        else if (ed->find_match_idx > 0) snprintf(cnt, sizeof(cnt), "%u / %u", ed->find_match_idx, ed->find_match_count);
        else snprintf(cnt, sizeof(cnt), "%u found", ed->find_match_count);
        if (cnt[0] && find_r.x + find_r.w - 28.0f > fx) {
            ed_ui_label_at((EdRect){ fx, find_r.y, (find_r.x + find_r.w - 28.0f) - fx, find_r.h },
                           cnt, ED_FONT_UI_SM,
                           (ed->find_len > 0 && ed->find_match_count == 0) ? ED_COL_ERR : ED_COL_TEXT_MUTED,
                           -1);
        }
        if (ed_ui_button_at((EdRect){ find_r.x + find_r.w - 24.0f, fy, 20.0f, fh }, "x", ED_BTN_GHOST)) {
            ed->find_open = false;
            ed->focus = ED_SED_FOCUS_CODE;
        }
    }

    /* ------------------------------------------------------------------ */
    /* D. Virtualized Code Buffer & Gutter                                */
    /* ------------------------------------------------------------------ */
    uint32_t digits = 3u;
    if (doc) {
        uint32_t lc = doc->line_count;
        uint32_t dg = 1u;
        while (lc >= 10u) { lc /= 10u; ++dg; }
        if (dg > digits) digits = dg;
    }
    float gutter_w = ed_ui_snap_pt(18.0f + (float)digits * ed->char_w + 10.0f, dpr);
    EdRect gut_r  = { main_r.x, main_r.y, gutter_w, main_r.h };
    EdRect code_r = { main_r.x + gutter_w, main_r.y,
                      fmaxf(20.0f, main_r.w - gutter_w - SED_SCROLL_W),
                      fmaxf(16.0f, main_r.h - SED_SCROLL_W) };
    EdRect vsb_r  = { main_r.x + main_r.w - SED_SCROLL_W, main_r.y, SED_SCROLL_W, code_r.h };
    EdRect hsb_r  = { code_r.x, main_r.y + main_r.h - SED_SCROLL_W, code_r.w, SED_SCROLL_W };

    ed->last_code_w = code_r.w;
    ed->last_code_h = code_r.h;
    uint32_t page_lines = (uint32_t)fmaxf(1.0f, floorf((code_r.h - SED_CODE_PAD_Y * 2.0f) / ed->line_h) - 1.0f);

    /* Focus loss when clicking outside the editor (and outside popups) */
    if (l_pressed && !in_popup) {
        if (!ed_ui_rect_contains(rect, mx, my)) {
            ed->focus = ED_SED_FOCUS_NONE;
            ed->snippet_open = false;
        } else if (ed_ui_rect_contains(code_r, mx, my) || ed_ui_rect_contains(gut_r, mx, my)) {
            ed->focus = ED_SED_FOCUS_CODE;
            ed->snippet_open = false;
        }
    }

    /* Keyboard handling */
    sed_handle_keyboard(ed, in, page_lines);
    doc = sed_active_doc(ed);

    /* Gutter background */
    ed_ui_draw_rect(gut_r, 0.0f, SED_COL_GUTTER_BG, 0u, 0.0f);
    ed_ui_draw_line((EdVec2){ gut_r.x + gut_r.w, gut_r.y },
                    (EdVec2){ gut_r.x + gut_r.w, gut_r.y + gut_r.h },
                    hl, SED_COL_BORDER_SUB, false);

    if (!doc) {
        ed_ui_label_at(code_r, "No shader file selected", ED_FONT_UI, ED_COL_TEXT_MUTED, 0);
    } else {
        float content_h = (float)doc->line_count * ed->line_h + SED_CODE_PAD_Y * 2.0f + code_r.h * 0.25f;
        float max_sy = fmaxf(0.0f, content_h - code_r.h);
        float content_w = (float)doc->max_cols * ed->char_w + SED_CODE_PAD_X * 2.0f + 48.0f;
        float max_sx = fmaxf(0.0f, content_w - code_r.w);

        /* Scrollbar interaction */
        if (l_pressed && !in_popup && max_sy > 0.0f && ed_ui_rect_contains(vsb_r, mx, my)) {
            float th = fmaxf(22.0f, vsb_r.h * (code_r.h / content_h));
            float ty = vsb_r.y + (doc->scroll_y / max_sy) * (vsb_r.h - th);
            if (my >= ty && my <= ty + th) {
                ed->drag_grab_offset = my - ty;
            } else {
                ed->drag_grab_offset = th * 0.5f;
                float frac = sed_clampf((my - vsb_r.y - ed->drag_grab_offset) / fmaxf(1.0f, vsb_r.h - th), 0.0f, 1.0f);
                doc->scroll_y = doc->target_scroll_y = frac * max_sy;
            }
            ed->drag_mode = SED_DRAG_VSCROLL;
        } else if (l_pressed && !in_popup && max_sx > 0.0f && ed_ui_rect_contains(hsb_r, mx, my)) {
            float tw = fmaxf(22.0f, hsb_r.w * (code_r.w / content_w));
            float tx = hsb_r.x + (doc->scroll_x / max_sx) * (hsb_r.w - tw);
            ed->drag_grab_offset = (mx >= tx && mx <= tx + tw) ? (mx - tx) : (tw * 0.5f);
            float frac = sed_clampf((mx - hsb_r.x - ed->drag_grab_offset) / fmaxf(1.0f, hsb_r.w - tw), 0.0f, 1.0f);
            doc->scroll_x = doc->target_scroll_x = frac * max_sx;
            ed->drag_mode = SED_DRAG_HSCROLL;
        } else if (l_pressed && !in_popup && ed_ui_rect_contains(code_r, mx, my)) {
            EdShaderPos hp = sed_hit_code(doc, code_r, ed->char_w, ed->line_h, mx, my);
            bool shift = (in->mods & ED_MOD_SHIFT) != 0;
            if (in->clicks >= 3u) {
                doc->anc = (EdShaderPos){ hp.line, 0 };
                doc->cur = (EdShaderPos){ hp.line, doc->lines[hp.line].len };
            } else if (in->clicks == 2u) {
                const EdShaderLine *ln = &doc->lines[hp.line];
                uint32_t a = hp.col, b = hp.col;
                if (a < ln->len && sed_is_ident(ln->data[a])) {
                    while (a > 0 && sed_is_ident(ln->data[a - 1u])) --a;
                    while (b < ln->len && sed_is_ident(ln->data[b])) ++b;
                } else if (a > 0 && sed_is_ident(ln->data[a - 1u])) {
                    while (a > 0 && sed_is_ident(ln->data[a - 1u])) --a;
                }
                doc->anc = (EdShaderPos){ hp.line, a };
                doc->cur = (EdShaderPos){ hp.line, b };
            } else {
                doc->cur = hp;
                if (!shift) doc->anc = hp;
            }
            doc->pref_vcol = sed_byte_to_vcol(&doc->lines[doc->cur.line], doc->cur.col);
            ed->drag_mode = SED_DRAG_CODE;
            ed->caret_blink_s = 0.0f;
        } else if (l_pressed && !in_popup && ed_ui_rect_contains(gut_r, mx, my)) {
            EdShaderPos hp = sed_hit_code(doc, code_r, ed->char_w, ed->line_h, code_r.x, my);
            ed->drag_anchor_line = hp.line;
            doc->anc = (EdShaderPos){ hp.line, 0 };
            doc->cur = (EdShaderPos){ hp.line, doc->lines[hp.line].len };
            ed->drag_mode = SED_DRAG_GUTTER;
            ed->caret_blink_s = 0.0f;
        }

        if (ed->drag_mode == SED_DRAG_VSCROLL && max_sy > 0.0f) {
            float th = fmaxf(22.0f, vsb_r.h * (code_r.h / content_h));
            float frac = sed_clampf((my - vsb_r.y - ed->drag_grab_offset) / fmaxf(1.0f, vsb_r.h - th), 0.0f, 1.0f);
            doc->scroll_y = doc->target_scroll_y = frac * max_sy;
        } else if (ed->drag_mode == SED_DRAG_HSCROLL && max_sx > 0.0f) {
            float tw = fmaxf(22.0f, hsb_r.w * (code_r.w / content_w));
            float frac = sed_clampf((mx - hsb_r.x - ed->drag_grab_offset) / fmaxf(1.0f, hsb_r.w - tw), 0.0f, 1.0f);
            doc->scroll_x = doc->target_scroll_x = frac * max_sx;
        } else if (ed->drag_mode == SED_DRAG_CODE && !l_pressed) {
            /* Edge auto-scroll during drag selection */
            if (my < code_r.y) doc->target_scroll_y -= (code_r.y - my) * 14.0f * dt;
            else if (my > code_r.y + code_r.h) doc->target_scroll_y += (my - (code_r.y + code_r.h)) * 14.0f * dt;
            if (mx < code_r.x) doc->target_scroll_x -= (code_r.x - mx) * 14.0f * dt;
            else if (mx > code_r.x + code_r.w) doc->target_scroll_x += (mx - (code_r.x + code_r.w)) * 14.0f * dt;
            doc->target_scroll_y = sed_clampf(doc->target_scroll_y, 0.0f, max_sy);
            doc->target_scroll_x = sed_clampf(doc->target_scroll_x, 0.0f, max_sx);
            doc->scroll_y = doc->target_scroll_y;
            doc->scroll_x = doc->target_scroll_x;
            doc->cur = sed_hit_code(doc, code_r, ed->char_w, ed->line_h, mx, my);
            doc->pref_vcol = sed_byte_to_vcol(&doc->lines[doc->cur.line], doc->cur.col);
            ed->caret_blink_s = 0.0f;
        } else if (ed->drag_mode == SED_DRAG_GUTTER && !l_pressed) {
            EdShaderPos hp = sed_hit_code(doc, code_r, ed->char_w, ed->line_h, code_r.x, my);
            if (hp.line >= ed->drag_anchor_line) {
                doc->anc = (EdShaderPos){ ed->drag_anchor_line, 0 };
                doc->cur = (EdShaderPos){ hp.line, doc->lines[hp.line].len };
            } else {
                doc->anc = (EdShaderPos){ ed->drag_anchor_line, doc->lines[ed->drag_anchor_line].len };
                doc->cur = (EdShaderPos){ hp.line, 0 };
            }
        }

        /* Wheel / trackpad scrolling */
        bool hov_code_or_gut = !in_popup &&
            (ed_ui_rect_contains(code_r, mx, my) || ed_ui_rect_contains(gut_r, mx, my));
        if (in && hov_code_or_gut) {
            if (ed_ui_rect_contains(code_r, mx, my)) ed_ui_set_cursor_hint(ED_CURSOR_IBEAM);
            float step = in->precise_scroll ? 1.0f : (ed->line_h * 3.0f);
            if (fabsf(in->scroll_y) > 0.001f) {
                if ((in->mods & ED_MOD_SHIFT) && !in->precise_scroll) {
                    doc->target_scroll_x -= in->scroll_y * step;
                } else {
                    doc->target_scroll_y -= in->scroll_y * step;
                }
            }
            if (fabsf(in->scroll_x) > 0.001f) {
                doc->target_scroll_x -= in->scroll_x * step;
            }
            doc->target_scroll_y = sed_clampf(doc->target_scroll_y, 0.0f, max_sy);
            doc->target_scroll_x = sed_clampf(doc->target_scroll_x, 0.0f, max_sx);
            if (in->precise_scroll) {
                doc->scroll_y = doc->target_scroll_y;
                doc->scroll_x = doc->target_scroll_x;
            }
        }

        /* Reveal / center caret */
        if (ed->reveal_caret) {
            float cy0 = (float)doc->cur.line * ed->line_h;
            float cy1 = cy0 + ed->line_h + SED_CODE_PAD_Y * 2.0f;
            if (ed->center_caret) {
                doc->target_scroll_y = cy0 - code_r.h * 0.42f;
            } else {
                if (cy0 < doc->target_scroll_y) doc->target_scroll_y = cy0;
                else if (cy1 > doc->target_scroll_y + code_r.h) doc->target_scroll_y = cy1 - code_r.h;
            }
            float cx = (float)sed_byte_to_vcol(&doc->lines[doc->cur.line], doc->cur.col) * ed->char_w;
            float margin = 24.0f;
            if (cx < doc->target_scroll_x + margin) doc->target_scroll_x = cx - margin;
            else if (cx > doc->target_scroll_x + code_r.w - margin - SED_CODE_PAD_X) {
                doc->target_scroll_x = cx - (code_r.w - margin - SED_CODE_PAD_X);
            }
            doc->target_scroll_y = sed_clampf(doc->target_scroll_y, 0.0f, max_sy);
            doc->target_scroll_x = sed_clampf(doc->target_scroll_x, 0.0f, max_sx);
            if (ed->center_caret) {
                doc->scroll_y = doc->target_scroll_y;
                doc->scroll_x = doc->target_scroll_x;
            }
            ed->reveal_caret = false;
            ed->center_caret = false;
        }

        /* Smooth exponential scroll for non-precise wheel/keys */
        float alpha = 1.0f - expf(-ED_UI_DECAY_RATE * dt);
        doc->scroll_y += (doc->target_scroll_y - doc->scroll_y) * alpha;
        doc->scroll_x += (doc->target_scroll_x - doc->scroll_x) * alpha;
        if (fabsf(doc->target_scroll_y - doc->scroll_y) < 0.25f) doc->scroll_y = doc->target_scroll_y;
        if (fabsf(doc->target_scroll_x - doc->scroll_x) < 0.25f) doc->scroll_x = doc->target_scroll_x;
        doc->scroll_y = sed_clampf(doc->scroll_y, 0.0f, max_sy);
        doc->scroll_x = sed_clampf(doc->scroll_x, 0.0f, max_sx);

        /* Visible line range (virtualized!) */
        int32_t first_l = (int32_t)floorf((doc->scroll_y - SED_CODE_PAD_Y) / ed->line_h);
        if (first_l < 0) first_l = 0;
        int32_t last_l = (int32_t)ceilf((doc->scroll_y + code_r.h) / ed->line_h);
        if ((uint32_t)last_l > doc->line_count) last_l = (int32_t)doc->line_count;

        bool has_sel = sed_doc_has_sel(doc);
        EdShaderPos sel_lo = { 0, 0 }, sel_hi = { 0, 0 };
        if (has_sel) sed_doc_sel_range(doc, &sel_lo, &sel_hi);
        bool code_focused = (ed->focus == ED_SED_FOCUS_CODE);
        bool has_file_diags = (doc->err_count > 0 || doc->warn_count > 0 || ed->diag_count > 0);
        const char *hovered_diag_msg = NULL;

        /* Draw gutter rows */
        ed_ui_push_clip((EdRect){ gut_r.x, gut_r.y, gut_r.w, code_r.h });
        for (int32_t li = first_l; li < last_l; ++li) {
            float ry = ed_ui_snap_pt(code_r.y + SED_CODE_PAD_Y + (float)li * ed->line_h - doc->scroll_y, dpr);
            bool is_cur = ((uint32_t)li == doc->cur.line);
            if (is_cur) {
                ed_ui_draw_rect((EdRect){ gut_r.x, ry, gut_r.w, ed->line_h }, 0.0f, SED_COL_CUR_LINE, 0u, 0.0f);
                ed_ui_draw_rect((EdRect){ gut_r.x, ry, 2.0f, ed->line_h }, 0.0f, SED_COL_CUR_BAR, 0u, 0.0f);
            }
            const EdShaderDiag *dg = has_file_diags
                ? sed_line_worst_diag(ed, ed->active_idx, (uint32_t)li + 1u) : NULL;
            if (dg) {
                uint32_t bc = (dg->kind == ED_SED_DIAG_ERROR) ? ED_COL_ERR
                            : (dg->kind == ED_SED_DIAG_WARN ? ED_COL_WARN : ED_COL_ACCENT);
                ed_ui_draw_circle((EdVec2){ gut_r.x + 9.0f, ry + ed->line_h * 0.5f },
                                  3.6f, bc, 0u, 0.0f);
                if (!in_popup && ed_ui_rect_contains((EdRect){ gut_r.x, ry, gut_r.w, ed->line_h }, mx, my)) {
                    hovered_diag_msg = dg->msg;
                }
            }
            char num[16];
            snprintf(num, sizeof(num), "%d", li + 1);
            uint32_t nc = is_cur ? ED_COL_GOLD : ED_COL_TEXT_MUTED;
            ed_ui_label_at((EdRect){ gut_r.x + 14.0f, ry, gut_r.w - 20.0f, ed->line_h },
                           num, ED_FONT_MONO, nc, 1);
        }
        ed_ui_pop_clip();

        /* Draw code rows */
        float base_x = ed_ui_snap_pt(code_r.x + SED_CODE_PAD_X - doc->scroll_x, dpr);
        float vis_x0 = code_r.x - ed->char_w * 2.0f;
        float vis_x1 = code_r.x + code_r.w + ed->char_w * 2.0f;

        ed_ui_push_clip(code_r);
        for (int32_t li = first_l; li < last_l; ++li) {
            uint32_t uli = (uint32_t)li;
            const EdShaderLine *ln = &doc->lines[uli];
            float ry = ed_ui_snap_pt(code_r.y + SED_CODE_PAD_Y + (float)li * ed->line_h - doc->scroll_y, dpr);

            /* Current-line & diagnostic line tint */
            if (uli == doc->cur.line) {
                ed_ui_draw_rect((EdRect){ code_r.x, ry, code_r.w, ed->line_h },
                                0.0f, SED_COL_CUR_LINE, 0u, 0.0f);
            }
            const EdShaderDiag *dg = has_file_diags
                ? sed_line_worst_diag(ed, ed->active_idx, uli + 1u) : NULL;
            if (dg && dg->kind != ED_SED_DIAG_NOTE) {
                uint32_t lc = (dg->kind == ED_SED_DIAG_ERROR) ? SED_COL_ERR_LINE : SED_COL_WARN_LINE;
                ed_ui_draw_rect((EdRect){ code_r.x, ry, code_r.w, ed->line_h }, 0.0f, lc, 0u, 0.0f);
                if (dg->col >= 1u) {
                    uint32_t bc = sed_min_u32(dg->col - 1u, ln->len);
                    float ux = base_x + (float)sed_byte_to_vcol(ln, bc) * ed->char_w;
                    uint32_t uc = (dg->kind == ED_SED_DIAG_ERROR) ? ED_COL_ERR : ED_COL_WARN;
                    ed_ui_draw_rect((EdRect){ ux, ry + ed->line_h - 2.0f, ed->char_w * 3.0f, 1.5f },
                                    0.0f, uc, 0u, 0.0f);
                }
            }

            /* Find match highlights */
            if (ed->find_open && ed->find_len > 0 && ln->len >= ed->find_len) {
                for (uint32_t c = 0; c + ed->find_len <= ln->len; ) {
                    if (sed_match_at(ln->data, ln->len, c, ed->find_buf, ed->find_len, ed->find_case)) {
                        float mx0 = base_x + (float)sed_byte_to_vcol(ln, c) * ed->char_w;
                        float mx1 = base_x + (float)sed_byte_to_vcol(ln, c + ed->find_len) * ed->char_w;
                        if (mx1 >= vis_x0 && mx0 <= vis_x1) {
                            bool is_cur_m = (has_sel && sel_lo.line == uli && sel_lo.col == c &&
                                             sel_hi.line == uli && sel_hi.col == c + ed->find_len);
                            ed_ui_draw_rect((EdRect){ mx0, ry + 1.0f, fmaxf(3.0f, mx1 - mx0), ed->line_h - 2.0f },
                                            2.0f, is_cur_m ? SED_COL_MATCH_CUR : SED_COL_MATCH, 0u, 0.0f);
                        }
                        c += ed->find_len;
                    } else {
                        ++c;
                    }
                }
            }

            /* Selection highlight */
            if (has_sel && uli >= sel_lo.line && uli <= sel_hi.line) {
                uint32_t c0 = (uli == sel_lo.line) ? sel_lo.col : 0u;
                uint32_t c1 = (uli == sel_hi.line) ? sel_hi.col : ln->len;
                float sx0 = base_x + (float)sed_byte_to_vcol(ln, c0) * ed->char_w;
                float sx1 = base_x + (float)sed_byte_to_vcol(ln, c1) * ed->char_w;
                if (uli < sel_hi.line) sx1 += ed->char_w * 0.6f; /* newline indicator */
                if (sx1 > sx0) {
                    ed_ui_draw_rect((EdRect){ sx0, ry, sx1 - sx0, ed->line_h },
                                    0.0f, code_focused ? SED_COL_SEL : SED_COL_SEL_INACTIVE, 0u, 0.0f);
                }
            }

            /* Syntax-highlighted text */
            sed_draw_highlighted_line(ln, base_x, ry, ed->line_h, ed->char_w, vis_x0, vis_x1);

            /* Inline end-of-line diagnostic preview */
            if (dg && dg->kind != ED_SED_DIAG_NOTE) {
                float ex = base_x + (float)(sed_byte_to_vcol(ln, ln->len) + 3u) * ed->char_w;
                if (ex < code_r.x + code_r.w - 60.0f) {
                    uint32_t ic = (dg->kind == ED_SED_DIAG_ERROR) ? SED_COL_ERR_INLINE : SED_COL_WARN_INLINE;
                    float avail = (code_r.x + code_r.w - 8.0f) - ex;
                    float mw = ed_ui_measure_text(dg->msg, ED_FONT_UI_SM);
                    ed_ui_label_at((EdRect){ ex, ry, fmaxf(avail, mw + 8.0f), ed->line_h },
                                   dg->msg, ED_FONT_UI_SM, ic, -1);
                }
            }

            /* Blinking caret */
            if (code_focused && uli == doc->cur.line && fmodf(ed->caret_blink_s, 1.0f) < 0.55f) {
                float cx = ed_ui_snap_pt(base_x + (float)sed_byte_to_vcol(ln, doc->cur.col) * ed->char_w, dpr);
                ed_ui_draw_rect((EdRect){ cx, ry + 1.0f, 1.5f, ed->line_h - 2.0f },
                                0.0f, SED_COL_CARET, 0u, 0.0f);
            }
        }
        ed_ui_pop_clip();

        if (hovered_diag_msg) ed_ui_tooltip(hovered_diag_msg);

        /* Vertical scrollbar + diagnostic overview ticks */
        ed_ui_draw_rect(vsb_r, 0.0f, SED_COL_SCROLL_TRK, 0u, 0.0f);
        if (has_file_diags && doc->line_count > 0) {
            for (uint32_t i = 0; i < ed->diag_count; ++i) {
                const EdShaderDiag *dg = &ed->diags[i];
                if (dg->file_idx != ed->active_idx || dg->kind == ED_SED_DIAG_NOTE) continue;
                float frac = sed_clampf((float)(dg->line - 1u) / (float)doc->line_count, 0.0f, 1.0f);
                float ty = vsb_r.y + frac * fmaxf(1.0f, vsb_r.h - 3.0f);
                uint32_t tc = (dg->kind == ED_SED_DIAG_ERROR) ? ED_COL_ERR : ED_COL_WARN;
                ed_ui_draw_rect((EdRect){ vsb_r.x + 1.0f, ty, vsb_r.w - 2.0f, 2.5f }, 0.0f, tc, 0u, 0.0f);
            }
        }
        if (max_sy > 0.0f) {
            float th = fmaxf(22.0f, vsb_r.h * (code_r.h / content_h));
            float ty = vsb_r.y + (doc->scroll_y / max_sy) * (vsb_r.h - th);
            bool vhov = (ed->drag_mode == SED_DRAG_VSCROLL) || (!in_popup && ed_ui_rect_contains(vsb_r, mx, my));
            ed_ui_draw_rect((EdRect){ vsb_r.x + 1.5f, ty, vsb_r.w - 3.0f, th },
                            2.5f, vhov ? SED_COL_SCROLL_HOV : SED_COL_SCROLL_THM, 0u, 0.0f);
        }

        /* Horizontal scrollbar */
        ed_ui_draw_rect(hsb_r, 0.0f, SED_COL_SCROLL_TRK, 0u, 0.0f);
        if (max_sx > 0.0f) {
            float tw = fmaxf(22.0f, hsb_r.w * (code_r.w / content_w));
            float tx = hsb_r.x + (doc->scroll_x / max_sx) * (hsb_r.w - tw);
            bool hhov = (ed->drag_mode == SED_DRAG_HSCROLL) || (!in_popup && ed_ui_rect_contains(hsb_r, mx, my));
            ed_ui_draw_rect((EdRect){ tx, hsb_r.y + 1.5f, tw, hsb_r.h - 3.0f },
                            2.5f, hhov ? SED_COL_SCROLL_HOV : SED_COL_SCROLL_THM, 0u, 0.0f);
        }
    }

    /* ------------------------------------------------------------------ */
    /* E. Clickable Bottom Diagnostic Strip                               */
    /* ------------------------------------------------------------------ */
    ed_ui_draw_rect(diag_r, 0.0f, SED_COL_DIAG_BG, 0u, 0.0f);
    ed_ui_draw_line((EdVec2){ diag_r.x, diag_r.y },
                    (EdVec2){ diag_r.x + diag_r.w, diag_r.y },
                    hl, SED_COL_BORDER_SUB, false);

    EdRect dhdr_r = { diag_r.x, diag_r.y, diag_r.w, SED_DIAG_HDR_H };
    if (l_pressed && !in_popup && ed_ui_rect_contains(dhdr_r, mx, my) && ed->diag_count > 0) {
        ed->diag_expanded = !ed->diag_expanded;
    }
    float dx = dhdr_r.x + 10.0f;
    float dcy = dhdr_r.y + dhdr_r.h * 0.5f;
    if (ed->diag_count == 0) {
        ed_ui_draw_circle((EdVec2){ dx, dcy }, 3.0f, ED_COL_OK, 0u, 0.0f);
        ed_ui_label_at((EdRect){ dx + 8.0f, dhdr_r.y, dhdr_r.w - 140.0f, dhdr_r.h },
                       "MSL 3.2  —  No diagnostics", ED_FONT_UI_SM, ED_COL_TEXT_MUTED, -1);
    } else {
        char sum[96];
        snprintf(sum, sizeof(sum), "%s  %u error%s, %u warning%s",
                 ed->diag_expanded ? "v" : ">",
                 ed->diag_err_count, ed->diag_err_count == 1u ? "" : "s",
                 ed->diag_warn_count, ed->diag_warn_count == 1u ? "" : "s");
        uint32_t sc = (ed->diag_err_count > 0) ? ED_COL_ERR
                    : (ed->diag_warn_count > 0 ? ED_COL_WARN : ED_COL_ACCENT);
        ed_ui_draw_circle((EdVec2){ dx, dcy }, 3.2f, sc, 0u, 0.0f);
        ed_ui_label_at((EdRect){ dx + 8.0f, dhdr_r.y, dhdr_r.w - 140.0f, dhdr_r.h },
                       sum, ED_FONT_UI_SM, sc, -1);
    }
    if (dhdr_r.w > 260.0f) {
        ed_ui_label_at((EdRect){ dhdr_r.x + dhdr_r.w - 130.0f, dhdr_r.y, 122.0f, dhdr_r.h },
                       "Cmd+S save/reload", ED_FONT_UI_SM, ED_COL_TEXT_MUTED, 1);
    }

    if (diag_r.h > SED_DIAG_HDR_H + 4.0f && ed->diag_count > 0) {
        EdRect dlist_r = { diag_r.x, diag_r.y + SED_DIAG_HDR_H, diag_r.w, diag_r.h - SED_DIAG_HDR_H };
        float total_dh = (float)ed->diag_count * SED_DIAG_ROW_H;
        float max_ds = fmaxf(0.0f, total_dh - dlist_r.h);
        if (in && !in_popup && ed_ui_rect_contains(dlist_r, mx, my) && fabsf(in->scroll_y) > 0.001f) {
            float step = in->precise_scroll ? 1.0f : 20.0f;
            ed->diag_scroll_y = sed_clampf(ed->diag_scroll_y - in->scroll_y * step, 0.0f, max_ds);
        }
        ed->diag_scroll_y = sed_clampf(ed->diag_scroll_y, 0.0f, max_ds);

        ed_ui_push_clip(dlist_r);
        for (uint32_t i = 0; i < ed->diag_count; ++i) {
            float ry = dlist_r.y + (float)i * SED_DIAG_ROW_H - ed->diag_scroll_y;
            if (ry + SED_DIAG_ROW_H < dlist_r.y) continue;
            if (ry > dlist_r.y + dlist_r.h) break;
            const EdShaderDiag *dg = &ed->diags[i];
            EdRect rr = { dlist_r.x + 2.0f, ry, dlist_r.w - 4.0f, SED_DIAG_ROW_H };
            bool hov = !in_popup && ed_ui_rect_contains(rr, mx, my);
            if ((int32_t)i == ed->diag_sel || hov) {
                ed_ui_draw_rect(rr, 2.0f, hov ? SED_COL_FILE_HOV : 0x14FFFFFFu, 0u, 0.0f);
            }
            if (hov) ed_ui_set_cursor_hint(ED_CURSOR_HAND);
            if (hov && l_pressed) {
                ed->diag_sel = (int32_t)i;
                const char *target = (dg->file_idx >= 0) ? ed->files[dg->file_idx].abs_path : dg->file;
                (void)ed_shader_ed_goto(ed, target, dg->line, dg->col ? dg->col : 1u);
                ed->focus = ED_SED_FOCUS_CODE;
            }
            uint32_t kc = (dg->kind == ED_SED_DIAG_ERROR) ? ED_COL_ERR
                        : (dg->kind == ED_SED_DIAG_WARN ? ED_COL_WARN : ED_COL_ACCENT);
            const char *tag = (dg->kind == ED_SED_DIAG_ERROR) ? "ERR"
                            : (dg->kind == ED_SED_DIAG_WARN ? "WRN" : "NOTE");
            ed_ui_label_at((EdRect){ rr.x + 6.0f, rr.y, 34.0f, rr.h }, tag, ED_FONT_UI_SM, kc, -1);

            char loc[160];
            if (dg->col > 0) snprintf(loc, sizeof(loc), "%s:%u:%u", sed_basename(dg->file), dg->line, dg->col);
            else snprintf(loc, sizeof(loc), "%s:%u", sed_basename(dg->file), dg->line);
            float lw = fminf(180.0f, ed_ui_measure_text(loc, ED_FONT_MONO) + 8.0f);
            ed_ui_label_at((EdRect){ rr.x + 42.0f, rr.y, lw, rr.h }, loc, ED_FONT_MONO, ED_COL_TEXT_SECONDARY, -1);
            float msg_x = rr.x + 46.0f + lw;
            if (rr.x + rr.w > msg_x + 20.0f) {
                ed_ui_label_at((EdRect){ msg_x, rr.y, (rr.x + rr.w - 6.0f) - msg_x, rr.h },
                               dg->msg, ED_FONT_UI_SM, ED_COL_TEXT_PRIMARY, -1);
            }
        }
        ed_ui_pop_clip();
    }

    ed_ui_pop_clip(); /* outer rect */

    /* ------------------------------------------------------------------ */
    /* F. Snippet Dropdown Popup                                          */
    /* ------------------------------------------------------------------ */
    if (ed->snippet_open) {
        EdRect pop_r = { snip_btn_r.x + snip_btn_r.w - 220.0f,
                         snip_btn_r.y + snip_btn_r.h + 3.0f,
                         220.0f,
                         (float)ED_SED_SNIP_COUNT * 28.0f + 12.0f };
        if (ed_ui_popup_begin("##sed_snippets", pop_r)) {
            for (uint32_t i = 0; i < ED_SED_SNIP_COUNT; ++i) {
                EdRect ir = ed_ui_next_rect(24.0f);
                bool hov = ed_ui_rect_contains(ir, mx, my);
                if (hov) {
                    ed_ui_draw_rect(ir, ED_UI_RAD_CTRL, ED_COL_HOVER, 0u, 0.0f);
                    ed_ui_set_cursor_hint(ED_CURSOR_HAND);
                }
                ed_ui_label_at((EdRect){ ir.x + 6.0f, ir.y, 92.0f, ir.h },
                               k_snippets[i].label, ED_FONT_UI_SEMI, ED_COL_GOLD, -1);
                ed_ui_label_at((EdRect){ ir.x + 98.0f, ir.y, fmaxf(10.0f, ir.w - 104.0f), ir.h },
                               k_snippets[i].hint, ED_FONT_UI_SM, ED_COL_TEXT_MUTED, -1);
                if (hov && l_pressed) {
                    (void)ed_shader_ed_insert_snippet(ed, (EdShaderSnippetId)i);
                    ed->snippet_open = false;
                    ed->focus = ED_SED_FOCUS_CODE;
                }
            }
            ed_ui_popup_end();
        }
        if (l_pressed && !ed_ui_rect_contains(pop_r, mx, my) &&
            !ed_ui_rect_contains(snip_btn_r, mx, my)) {
            ed->snippet_open = false;
        }
    }

    ed_ui_pop_id();
    return ed->focus != ED_SED_FOCUS_NONE;
}