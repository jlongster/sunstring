#import <CoreGraphics/CoreGraphics.h>
#import <CoreText/CoreText.h>
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>

#include "hud_atlas.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* ============================================================================
 * Palette (sRGB; converted to linear inside hud.metal for BGRA8Unorm_sRGB)
 * Art direction: alabaster-ivory, burnished bronze, radiant sunlight-gold,
 * warm obsidian-umber, blood-crimson / magma-ember. ZERO neon blue/cyan!
 * ============================================================================ */

static inline float h_clampf(float v, float lo, float hi) {
    return v < lo ? lo : (v > hi ? hi : v);
}

static inline float h_lerpf(float a, float b, float t) {
    return a + (b - a) * t;
}

static inline float h_smooth(float e0, float e1, float x) {
    float t = h_clampf((x - e0) / (fabsf(e1 - e0) > 1e-6f ? (e1 - e0) : 1e-6f), 0.0f, 1.0f);
    return t * t * (3.0f - 2.0f * t);
}

static inline float h_damp(float cur, float target, float rate, float dt) {
    return h_lerpf(cur, target, 1.0f - expf(-rate * dt));
}

static inline uint32_t col_a(uint32_t rgb, float alpha) {
    uint8_t a = (uint8_t)lrintf(h_clampf(alpha, 0.0f, 1.0f) * 255.0f);
    return (rgb & 0x00FFFFFFu) | ((uint32_t)a << 24u);
}

#define RGB_IVORY      0x00E4F0F6u /* #F6F0E4 in little-endian R|G<<8|B<<16 */
#define RGB_PARCHMENT  0x00B0C8D4u /* #D4C8B0 */
#define RGB_GOLD       0x006ABEE6u /* #E6BE6A */
#define RGB_SUNFIRE    0x00B8F0FFu /* #FFF0B8 */
#define RGB_BRONZE     0x004A84A8u /* #A8844A */
#define RGB_UMBER      0x00080A0Eu /* #0E0A08 */
#define RGB_OBSIDIAN   0x000A080Au /* #0A080A — rgba(10, 8, 10) */
#define RGB_CRIMSON    0x002832B8u /* #B83228 */
#define RGB_EMBER      0x00245DE8u /* #E85D24 */
#define RGB_AMBER      0x003C9AE5u /* #E59A3C */
#define RGB_FOCUS_GOLD 0x008CD5F0u /* #F0D58C */
#define RGB_ASH        0x0068727Au /* #7A7268 */

static const uint32_t kAffinityRgb[ARROW_KIND_COUNT_V6] = {
    0x00D6F4FFu, /* 0 Starlight   #FFF4D6 */
    0x002974F2u, /* 1 Solar Flare #F27429 */
    0x004E3BA8u, /* 2 Rift Vortex #A83B4E (eclipse crimson-plum) */
    0x00C8E2D8u, /* 3 Gale Volley #D8E2C8 (sunlit sage-ivory) */
    0x005BC8F5u, /* 4 Storm Arc   #F5C85B (burnished lightning-gold) */
    0x00D8E2E8u, /* 5 Astral-Rime #E8E2D8 (moonlit frost-alabaster) */
};

static const char *const kAffinityNames[ARROW_KIND_COUNT_V6] = {
    "STARLIGHT",
    "SOLAR FLARE",
    "RIFT VORTEX",
    "GALE VOLLEY",
    "STORM ARC",
    "ASTRAL-RIME",
};

static const float kAffinityDefaultCd[ARROW_KIND_COUNT_V6] = {
    1.0f, 1.8f, 4.5f, 1.2f, 2.4f, 2.8f,
};

static uint32_t h_popcount(uint32_t v) {
    uint32_t c = 0u;
    while (v != 0u) { v &= (v - 1u); c++; }
    return c;
}

/* ============================================================================
 * 1. Exact 2D Euclidean Distance Transform (Felzenszwalb & Huttenlocher)
 * ============================================================================ */

#define EDT_INF 1e12f

static void edt_1d(const float *f, float *d, int *v, float *z, int n) {
    int k = 0;
    v[0] = 0;
    z[0] = -EDT_INF;
    z[1] =  EDT_INF;
    for (int q = 1; q < n; q++) {
        float s = 0.0f;
        for (;;) {
            int vk = v[k];
            s = ((f[q] + (float)(q * q)) - (f[vk] + (float)(vk * vk))) / (float)(2 * (q - vk));
            if (s <= z[k]) {
                k--;
                if (k < 0) { k = 0; v[0] = q; s = -EDT_INF; break; }
            } else {
                break;
            }
        }
        if (s > -EDT_INF * 0.5f) {
            k++;
            v[k] = q;
            z[k] = s;
            z[k + 1] = EDT_INF;
        } else {
            z[0] = -EDT_INF;
            z[1] = EDT_INF;
        }
    }
    k = 0;
    for (int q = 0; q < n; q++) {
        while (z[k + 1] < (float)q) k++;
        float dx = (float)(q - v[k]);
        d[q] = dx * dx + f[v[k]];
    }
}

static void edt_2d(float *grid, int w, int h, float *f, float *d, int *v, float *z) {
    for (int x = 0; x < w; x++) {
        for (int y = 0; y < h; y++) f[y] = grid[y * w + x];
        edt_1d(f, d, v, z, h);
        for (int y = 0; y < h; y++) grid[y * w + x] = d[y];
    }
    for (int y = 0; y < h; y++) {
        for (int x = 0; x < w; x++) f[x] = grid[y * w + x];
        edt_1d(f, d, v, z, w);
        for (int x = 0; x < w; x++) grid[y * w + x] = d[x];
    }
}

/* ============================================================================
 * 2. CoreText 1024x1024 SDF Glyph Atlas Baker + Optional Disk Cache
 * ============================================================================ */

#define HUD_ATLAS_CACHE_MAGIC   0x42484131u /* 'BHA1' */
#define HUD_ATLAS_CACHE_VERSION 2u

typedef struct HudAtlasCacheHdr {
    uint32_t magic;
    uint32_t version;
    uint32_t dim;
    uint32_t font_count;
} HudAtlasCacheHdr;

static uint32_t build_charset(uint32_t *out, uint32_t cap) {
    uint32_t n = 0u;
    for (uint32_t cp = 0x20u; cp <= 0x7Eu && n < cap; cp++) out[n++] = cp;
    static const uint32_t kExtra[] = {
        0x00B0u, /* ° */
        0x00B7u, /* · */
        0x00D7u, /* × */
        0x2013u, /* – */
        0x2014u, /* — */
        0x2018u, /* ‘ */
        0x2019u, /* ’ */
        0x201Cu, /* “ */
        0x201Du, /* ” */
        0x2022u, /* • */
        0x2026u, /* … */
        0x2191u, /* ↑ */
        0x2193u, /* ↓ */
        0x221Eu, /* ∞ */
        0x25B2u, /* ▲ */
        0x25BCu, /* ▼ */
        0x25C6u, /* ◆ */
        0x25C7u, /* ◇ */
        0x2605u, /* ★ */
        0x2713u, /* ✓ */
    };
    for (size_t i = 0u; i < sizeof(kExtra) / sizeof(kExtra[0]) && n < cap; i++) {
        out[n++] = kExtra[i];
    }
    return n;
}

static CTFontRef create_best_font(const char *const *names, size_t count, CGFloat size_px) {
    for (size_t i = 0u; i < count; i++) {
        CFStringRef cfName = CFStringCreateWithCString(kCFAllocatorDefault, names[i], kCFStringEncodingUTF8);
        if (!cfName) continue;
        CTFontRef font = CTFontCreateWithName(cfName, size_px, NULL);
        if (font) {
            CFStringRef ps = CTFontCopyPostScriptName(font);
            bool matched = (ps && CFStringCompare(ps, cfName, kCFCompareCaseInsensitive) == kCFCompareEqualTo);
            if (ps) CFRelease(ps);
            CFRelease(cfName);
            if (matched || i + 1u == count) return font;
            CFRelease(font);
        } else {
            CFRelease(cfName);
        }
    }
    return CTFontCreateUIFontForLanguage(kCTFontUIFontSystem, size_px, NULL);
}

static bool atlas_load_cache(const char *path, BowHudFontFace fonts[HUD_FONT_COUNT], uint8_t *pixels) {
    if (!path || path[0] == '\0') return false;
    FILE *fp = fopen(path, "rb");
    if (!fp) return false;
    HudAtlasCacheHdr hdr;
    bool ok = (fread(&hdr, sizeof(hdr), 1u, fp) == 1u)
           && hdr.magic == HUD_ATLAS_CACHE_MAGIC
           && hdr.version == HUD_ATLAS_CACHE_VERSION
           && hdr.dim == BOW_HUD_ATLAS_DIM
           && hdr.font_count == HUD_FONT_COUNT
           && (fread(fonts, sizeof(BowHudFontFace), HUD_FONT_COUNT, fp) == HUD_FONT_COUNT)
           && (fread(pixels, 1u, (size_t)BOW_HUD_ATLAS_DIM * BOW_HUD_ATLAS_DIM, fp)
               == (size_t)BOW_HUD_ATLAS_DIM * BOW_HUD_ATLAS_DIM);
    fclose(fp);
    return ok;
}

static void atlas_save_cache(const char *path, const BowHudFontFace fonts[HUD_FONT_COUNT], const uint8_t *pixels) {
    if (!path || path[0] == '\0') return;
    NSString *ns = [NSString stringWithUTF8String:path];
    NSString *dir = [ns stringByDeletingLastPathComponent];
    if (dir.length > 0u) {
        [[NSFileManager defaultManager] createDirectoryAtPath:dir
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:nil];
    }
    FILE *fp = fopen(path, "wb");
    if (!fp) return;
    HudAtlasCacheHdr hdr = {
        HUD_ATLAS_CACHE_MAGIC, HUD_ATLAS_CACHE_VERSION, BOW_HUD_ATLAS_DIM, HUD_FONT_COUNT
    };
    (void)fwrite(&hdr, sizeof(hdr), 1u, fp);
    (void)fwrite(fonts, sizeof(BowHudFontFace), HUD_FONT_COUNT, fp);
    (void)fwrite(pixels, 1u, (size_t)BOW_HUD_ATLAS_DIM * BOW_HUD_ATLAS_DIM, fp);
    fclose(fp);
}

static uint32_t atlas_bake_coretext(BowHudFontFace fonts[HUD_FONT_COUNT], uint8_t *atlas) {
    const int dim = (int)BOW_HUD_ATLAS_DIM;
    memset(atlas, 0, (size_t)dim * (size_t)dim);
    memset(fonts, 0, sizeof(BowHudFontFace) * HUD_FONT_COUNT);

    static const char *const kSerifNames[] = {
        "NewYorkLarge-Regular", "NewYork-Regular", "Palatino-Roman", "Georgia", "Baskerville"
    };
    static const char *const kItalicNames[] = {
        "NewYork-RegularItalic", "Palatino-Italic", "Georgia-Italic", "Baskerville-Italic"
    };
    static const char *const kSansNames[] = {
        "SFProText-Medium", "HelveticaNeue-Medium", "Optima-Regular", "HelveticaNeue"
    };

    const struct {
        const char *const *names;
        size_t             n;
        float              em;
        int                spread;
    } specs[HUD_FONT_COUNT] = {
        { kSerifNames,  sizeof(kSerifNames)  / sizeof(kSerifNames[0]),  46.0f, 6 },
        { kItalicNames, sizeof(kItalicNames) / sizeof(kItalicNames[0]), 34.0f, 5 },
        { kSansNames,   sizeof(kSansNames)   / sizeof(kSansNames[0]),   34.0f, 5 },
    };

    uint32_t charset[BOW_HUD_MAX_GLYPHS];
    uint32_t cs_count = build_charset(charset, BOW_HUD_MAX_GLYPHS);

    CGColorSpaceRef gray = CGColorSpaceCreateDeviceGray();
    const int ss = 2; /* 2x supersampled rasterization before exact EDT */
    int pen_x = 2, pen_y = 2, row_h = 0;
    uint32_t total_baked = 0u;

    for (uint32_t fi = 0u; fi < HUD_FONT_COUNT; fi++) {
        BowHudFontFace *face = &fonts[fi];
        float em = specs[fi].em;
        int spread = specs[fi].spread;
        int pad = spread + 1;

        CTFontRef font1 = create_best_font(specs[fi].names, specs[fi].n, (CGFloat)em);
        CTFontRef font2 = CTFontCreateCopyWithSymbolicTraits(font1, (CGFloat)(em * (float)ss), NULL, 0, 0);
        if (!font2) font2 = create_best_font(specs[fi].names, specs[fi].n, (CGFloat)(em * (float)ss));

        face->em_px      = em;
        face->ascent_px  = (float)CTFontGetAscent(font1);
        face->descent_px = (float)CTFontGetDescent(font1);
        face->cap_px     = (float)CTFontGetCapHeight(font1);
        face->spread_px  = (float)spread;
        face->digit_adv_px = em * 0.56f;

        float max_digit_adv = 0.0f;

        for (uint32_t ci = 0u; ci < cs_count; ci++) {
            uint32_t cp = charset[ci];
            if (cp > 0xFFFFu) continue;
            UniChar uch = (UniChar)cp;
            CGGlyph glyph = 0;
            CTFontRef use1 = font1;
            CTFontRef use2 = font2;
            CTFontRef fb1 = NULL, fb2 = NULL;

            if (!CTFontGetGlyphsForCharacters(font1, &uch, &glyph, 1) || glyph == 0) {
                CFStringRef str = CFStringCreateWithCharacters(kCFAllocatorDefault, &uch, 1);
                if (str) {
                    fb1 = CTFontCreateForString(font1, str, CFRangeMake(0, 1));
                    fb2 = CTFontCreateForString(font2, str, CFRangeMake(0, 1));
                    CFRelease(str);
                }
                if (fb1 && fb2 && CTFontGetGlyphsForCharacters(fb1, &uch, &glyph, 1) && glyph != 0) {
                    use1 = fb1;
                    use2 = fb2;
                } else {
                    if (fb1) CFRelease(fb1);
                    if (fb2) CFRelease(fb2);
                    continue;
                }
            }

            CGSize adv = CGSizeZero;
            CTFontGetAdvancesForGlyphs(use1, kCTFontOrientationHorizontal, &glyph, &adv, 1);
            CGRect bb = CTFontGetBoundingRectsForGlyphs(use1, kCTFontOrientationHorizontal, &glyph, NULL, 1);

            if (cp >= '0' && cp <= '9' && (float)adv.width > max_digit_adv) {
                max_digit_adv = (float)adv.width;
            }

            BowHudGlyph g;
            memset(&g, 0, sizeof(g));
            g.codepoint = cp;
            g.advance = (float)adv.width;

            int gw = (int)ceil(bb.size.width);
            int gh = (int)ceil(bb.size.height);
            if (gw <= 0 || gh <= 0 || cp == 0x20u) {
                face->glyphs[face->glyph_count++] = g;
                if (fb1) CFRelease(fb1);
                if (fb2) CFRelease(fb2);
                continue;
            }

            int cw = gw + pad * 2;
            int ch = gh + pad * 2;
            if (cw > 180 || ch > 180) {
                if (fb1) CFRelease(fb1);
                if (fb2) CFRelease(fb2);
                continue;
            }
            if (pen_x + cw + 2 > dim) {
                pen_x = 2;
                pen_y += row_h + 2;
                row_h = 0;
            }
            if (pen_y + ch + 2 > dim) {
                if (fb1) CFRelease(fb1);
                if (fb2) CFRelease(fb2);
                break;
            }

            int sw = cw * ss;
            int sh = ch * ss;
            size_t sn = (size_t)sw * (size_t)sh;
            uint8_t *alpha = (uint8_t *)calloc(sn, 1u);
            float *d_out = (float *)malloc(sn * sizeof(float));
            float *d_in  = (float *)malloc(sn * sizeof(float));
            int smax = sw > sh ? sw : sh;
            float *tf = (float *)malloc((size_t)smax * sizeof(float));
            float *td = (float *)malloc((size_t)smax * sizeof(float));
            int   *tv = (int *)malloc((size_t)smax * sizeof(int));
            float *tz = (float *)malloc((size_t)(smax + 1) * sizeof(float));

            if (alpha && d_out && d_in && tf && td && tv && tz) {
                CGContextRef ctx = CGBitmapContextCreate(alpha, (size_t)sw, (size_t)sh, 8u, (size_t)sw,
                                                         gray, (uint32_t)kCGImageAlphaNone);
                if (ctx) {
                    CGContextSetGrayFillColor(ctx, 1.0, 1.0);
                    CGContextSetAllowsAntialiasing(ctx, true);
                    CGContextSetShouldAntialias(ctx, true);
                    CGContextSetShouldSmoothFonts(ctx, false);
                    double ox = floor(bb.origin.x);
                    double oy = floor(bb.origin.y);
                    CGPoint pt = CGPointMake(((double)pad - ox) * (double)ss,
                                             ((double)pad - oy) * (double)ss);
                    CTFontDrawGlyphs(use2, &glyph, &pt, 1, ctx);
                    CGContextRelease(ctx);

                    for (size_t k = 0u; k < sn; k++) {
                        float a = (float)alpha[k] * (1.0f / 255.0f);
                        if (a >= 0.5f) {
                            d_out[k] = 0.0f;
                            float edge = (a < 0.99f) ? (a - 0.5f) : 0.0f;
                            d_in[k] = (a < 0.99f) ? (edge * edge) : EDT_INF;
                        } else {
                            d_in[k] = 0.0f;
                            float edge = (a > 0.01f) ? (0.5f - a) : 0.0f;
                            d_out[k] = (a > 0.01f) ? (edge * edge) : EDT_INF;
                        }
                    }

                    edt_2d(d_out, sw, sh, tf, td, tv, tz);
                    edt_2d(d_in,  sw, sh, tf, td, tv, tz);

                    const float inv_ss = 1.0f / (float)ss;
                    const float inv_2sp = 1.0f / (2.0f * (float)spread);
                    for (int y = 0; y < ch; y++) {
                        for (int x = 0; x < cw; x++) {
                            /* Average 2x2 supersampled signed distance. */
                            float acc = 0.0f;
                            for (int sy = 0; sy < ss; sy++) {
                                for (int sx = 0; sx < ss; sx++) {
                                    int idx = (y * ss + sy) * sw + (x * ss + sx);
                                    float sd = (sqrtf(d_in[idx]) - sqrtf(d_out[idx])) * inv_ss;
                                    acc += sd;
                                }
                            }
                            float sd = acc * (1.0f / (float)(ss * ss));
                            float enc = h_clampf(0.5f + sd * inv_2sp, 0.0f, 1.0f);
                            atlas[(pen_y + y) * dim + (pen_x + x)] = (uint8_t)lrintf(enc * 255.0f);
                        }
                    }

                    const float inv_dim = 1.0f / (float)dim;
                    g.u0 = (float)pen_x * inv_dim;
                    g.v0 = (float)pen_y * inv_dim;
                    g.u1 = (float)(pen_x + cw) * inv_dim;
                    g.v1 = (float)(pen_y + ch) * inv_dim;
                    g.w  = (float)cw;
                    g.h  = (float)ch;
                    g.bx = (float)(ox - (double)pad);
                    /* Row 0 is top of CG bitmap (y = ch in CG coords = oy - pad + ch). */
                    g.by = -(float)(oy - (double)pad + (double)ch);

                    pen_x += cw + 2;
                    if (ch > row_h) row_h = ch;
                    total_baked++;
                }
            }

            free(alpha); free(d_out); free(d_in);
            free(tf); free(td); free(tv); free(tz);
            face->glyphs[face->glyph_count++] = g;
            if (fb1) CFRelease(fb1);
            if (fb2) CFRelease(fb2);
        }

        if (max_digit_adv > 1.0f) face->digit_adv_px = max_digit_adv;
        CFRelease(font1);
        CFRelease(font2);
    }

    if (gray) CGColorSpaceRelease(gray);
    return total_baked;
}

/* ============================================================================
 * 3. Quad Emitter & Typography Helpers
 * ============================================================================ */

typedef struct HudEmit {
    BowHudQuad           *quads;
    uint32_t              count;
    const BowHudFontFace *fonts;
} HudEmit;

static inline void emit_q(HudEmit *e, BowHudQuad q) {
    if (e->count >= BOW_MAX_HUD_QUADS) return;
    e->quads[e->count++] = q;
}

static void emit_scrim_col(HudEmit *e, float x, float y, float w, float h,
                           uint32_t mode, float fx, float fy, uint32_t rgb,
                           float alpha, bool fullbleed) {
    if (alpha <= 0.002f) return;
    BowHudQuad q;
    memset(&q, 0, sizeof(q));
    q.rect[0] = x; q.rect[1] = y; q.rect[2] = w; q.rect[3] = h;
    q.params[0] = (float)mode; q.params[1] = fx; q.params[2] = fy;
    q.color_rgba8 = col_a(rgb, alpha);
    q.kind_flags = HUD_Q_SCRIM | (fullbleed ? (HUD_QF_FULLBLEED << 16u) : 0u);
    emit_q(e, q);
}

static void emit_scrim(HudEmit *e, float x, float y, float w, float h,
                       uint32_t mode, float fx, float fy, float alpha, bool fullbleed) {
    emit_scrim_col(e, x, y, w, h, mode, fx, fy, RGB_UMBER, alpha, fullbleed);
}

static void emit_rule(HudEmit *e, float cx, float cy, float w,
                      float thick, float taper, float dia_r, uint32_t rgb, float alpha) {
    if (alpha <= 0.002f) return;
    float h = fmaxf(thick + 10.0f, dia_r * 2.0f + 10.0f);
    BowHudQuad q;
    memset(&q, 0, sizeof(q));
    q.rect[0] = cx - w * 0.5f; q.rect[1] = cy - h * 0.5f; q.rect[2] = w; q.rect[3] = h;
    q.params[0] = thick; q.params[1] = taper; q.params[2] = dia_r; q.params[3] = 0.6f;
    q.color_rgba8 = col_a(rgb, alpha);
    q.halo_rgba8  = col_a(RGB_UMBER, alpha * 0.85f);
    q.kind_flags  = HUD_Q_RULE;
    emit_q(e, q);
}

static void emit_shape(HudEmit *e, float cx, float cy, float size,
                       uint32_t shape, float stroke, float fill_k, float glow,
                       uint32_t rgb, float alpha) {
    if (alpha <= 0.002f) return;
    BowHudQuad q;
    memset(&q, 0, sizeof(q));
    q.rect[0] = cx - size * 0.5f; q.rect[1] = cy - size * 0.5f; q.rect[2] = size; q.rect[3] = size;
    q.params[0] = (float)shape; q.params[1] = stroke; q.params[2] = fill_k; q.params[3] = glow;
    q.color_rgba8 = col_a(rgb, alpha);
    q.halo_rgba8  = col_a(RGB_UMBER, alpha * 0.85f);
    q.kind_flags  = HUD_Q_DIAMOND;
    emit_q(e, q);
}

static void emit_bar(HudEmit *e, float x, float y, float w, float h,
                     float fill_f, float trail_f, float notches, float pulse,
                     float taper_px, float stagger_f,
                     uint32_t fill_rgb, uint32_t trail_rgb, float alpha) {
    if (alpha <= 0.002f) return;
    float pad_y = (stagger_f > 0.001f) ? 6.0f : 3.5f;
    BowHudQuad q;
    memset(&q, 0, sizeof(q));
    q.rect[0] = x - 4.0f; q.rect[1] = y - pad_y;
    q.rect[2] = w + 8.0f; q.rect[3] = h + pad_y * 2.0f;
    q.uv[0] = 0.72f; q.uv[1] = 0.78f; q.uv[2] = taper_px; q.uv[3] = stagger_f;
    q.params[0] = fill_f; q.params[1] = trail_f; q.params[2] = notches; q.params[3] = pulse;
    q.color_rgba8 = col_a(fill_rgb, alpha);
    q.halo_rgba8  = col_a(trail_rgb, alpha * 0.90f);
    q.kind_flags  = HUD_Q_BLADE_BAR;
    emit_q(e, q);
}

static uint32_t utf8_next(const char **pp) {
    const uint8_t *p = (const uint8_t *)*pp;
    uint8_t c = p[0];
    if (c == 0u) return 0u;
    if (c < 0x80u) { *pp += 1; return c; }
    if ((c & 0xE0u) == 0xC0u && (p[1] & 0xC0u) == 0x80u) {
        *pp += 2;
        return ((uint32_t)(c & 0x1Fu) << 6u) | (uint32_t)(p[1] & 0x3Fu);
    }
    if ((c & 0xF0u) == 0xE0u && (p[1] & 0xC0u) == 0x80u && (p[2] & 0xC0u) == 0x80u) {
        *pp += 3;
        return ((uint32_t)(c & 0x0Fu) << 12u) | ((uint32_t)(p[1] & 0x3Fu) << 6u) | (uint32_t)(p[2] & 0x3Fu);
    }
    if ((c & 0xF8u) == 0xF0u && (p[1] & 0xC0u) == 0x80u && (p[2] & 0xC0u) == 0x80u && (p[3] & 0xC0u) == 0x80u) {
        *pp += 4;
        return ((uint32_t)(c & 0x07u) << 18u) | ((uint32_t)(p[1] & 0x3Fu) << 12u)
             | ((uint32_t)(p[2] & 0x3Fu) << 6u) | (uint32_t)(p[3] & 0x3Fu);
    }
    *pp += 1;
    return '?';
}

static const BowHudGlyph *find_glyph(const BowHudFontFace *face, uint32_t cp) {
    for (uint32_t i = 0u; i < face->glyph_count; i++) {
        if (face->glyphs[i].codepoint == cp) return &face->glyphs[i];
    }
    if (cp != '?') {
        for (uint32_t i = 0u; i < face->glyph_count; i++) {
            if (face->glyphs[i].codepoint == '?') return &face->glyphs[i];
        }
    }
    return NULL;
}

static float measure_text(const BowHudFontFace *face, const char *str,
                          float px, float track_em, bool tabular) {
    if (!str || !str[0] || face->em_px <= 0.0f) return 0.0f;
    float s = px / face->em_px;
    float track = track_em * px;
    float w = 0.0f;
    uint32_t n = 0u;
    const char *p = str;
    while (*p) {
        uint32_t cp = utf8_next(&p);
        const BowHudGlyph *g = find_glyph(face, cp);
        if (!g) continue;
        float adv = (tabular && cp >= '0' && cp <= '9') ? face->digit_adv_px : g->advance;
        w += adv * s;
        n++;
    }
    if (n > 1u) w += track * (float)(n - 1u);
    return w;
}

typedef enum HudAlign {
    ALIGN_LEFT   = 0,
    ALIGN_CENTER = 1,
    ALIGN_RIGHT  = 2,
} HudAlign;

static void emit_text(HudEmit *e, BowHudFont font_id, const char *str,
                      float x, float baseline_y, float px, float track_em,
                      HudAlign align, bool tabular,
                      uint32_t rgb, float alpha, float halo_alpha, float halo_w) {
    if (!str || !str[0] || alpha <= 0.002f) return;
    const BowHudFontFace *face = &e->fonts[font_id];
    if (face->em_px <= 0.0f) return;

    float s = px / face->em_px;
    float track = track_em * px;
    float pen_x = x;
    if (align != ALIGN_LEFT) {
        float tw = measure_text(face, str, px, track_em, tabular);
        pen_x = (align == ALIGN_CENTER) ? (x - tw * 0.5f) : (x - tw);
    }

    float spread_vpx = face->spread_px * s;
    float hw = fminf(halo_w, spread_vpx * 0.85f);
    float sh_dy = fminf(fmaxf(px * 0.045f, 0.9f), spread_vpx * 0.55f);
    float bias = (font_id == HUD_FONT_SERIF && px < 22.0f) ? 0.12f : 0.0f;

    uint32_t c_rgba = col_a(rgb, alpha);
    uint32_t h_rgba = col_a(RGB_UMBER, alpha * halo_alpha);

    const char *p = str;
    while (*p) {
        uint32_t cp = utf8_next(&p);
        const BowHudGlyph *g = find_glyph(face, cp);
        if (!g) continue;
        float adv = (tabular && cp >= '0' && cp <= '9') ? face->digit_adv_px : g->advance;
        float dx = (tabular && cp >= '0' && cp <= '9') ? (adv - g->advance) * 0.5f * s : 0.0f;
        if (g->w > 0.0f && g->h > 0.0f) {
            BowHudQuad q;
            memset(&q, 0, sizeof(q));
            q.rect[0] = pen_x + dx + g->bx * s;
            q.rect[1] = baseline_y + g->by * s;
            q.rect[2] = g->w * s;
            q.rect[3] = g->h * s;
            q.uv[0] = g->u0; q.uv[1] = g->v0; q.uv[2] = g->u1; q.uv[3] = g->v1;
            q.params[0] = spread_vpx;
            q.params[1] = hw;
            q.params[2] = sh_dy;
            q.params[3] = bias;
            q.color_rgba8 = c_rgba;
            q.halo_rgba8  = h_rgba;
            q.kind_flags  = HUD_Q_GLYPH;
            emit_q(e, q);
        }
        pen_x += adv * s + track;
    }
}

/* Emits up to 2 centered lines of poetic text wrapped cleanly at a space. */
static void emit_text_wrapped2(HudEmit *e, BowHudFont font_id, const char *str,
                               float cx, float baseline_y, float px, float max_w,
                               uint32_t rgb, float alpha) {
    if (!str || !str[0]) return;
    const BowHudFontFace *face = &e->fonts[font_id];
    if (measure_text(face, str, px, 0.02f, false) <= max_w) {
        emit_text(e, font_id, str, cx, baseline_y, px, 0.02f, ALIGN_CENTER, false, rgb, alpha, 0.90f, 1.9f);
        return;
    }
    char buf[BOW_LORE_LINE_CAP];
    size_t len = strlen(str);
    if (len >= sizeof(buf)) len = sizeof(buf) - 1u;
    memcpy(buf, str, len);
    buf[len] = '\0';

    size_t mid = len / 2u;
    size_t split = 0u;
    for (size_t d = 0u; d < mid; d++) {
        if (mid + d < len && buf[mid + d] == ' ') { split = mid + d; break; }
        if (mid >= d && buf[mid - d] == ' ')      { split = mid - d; break; }
    }
    if (split == 0u) {
        emit_text(e, font_id, buf, cx, baseline_y, px, 0.02f, ALIGN_CENTER, false, rgb, alpha, 0.90f, 1.9f);
        return;
    }
    buf[split] = '\0';
    emit_text(e, font_id, buf, cx, baseline_y, px, 0.02f, ALIGN_CENTER, false, rgb, alpha, 0.90f, 1.9f);
    emit_text(e, font_id, buf + split + 1u, cx, baseline_y + px * 1.38f, px, 0.02f, ALIGN_CENTER, false, rgb, alpha, 0.90f, 1.9f);
}

static void emit_menu_list(HudEmit *e, BowHudAnimState *st,
                           const char *const *labels, const BowHudAction *actions,
                           uint32_t count, float x, float y0, float row_h, float row_w,
                           bool centered, float alpha, float dt) {
    if (count > BOW_HUD_MAX_MENU) count = BOW_HUD_MAX_MENU;
    st->menu_count = count;
    if (st->selected_idx >= count && count > 0u) st->selected_idx = 0u;

    for (uint32_t i = 0u; i < count; i++) {
        float ry = y0 + (float)i * row_h;
        float rx = centered ? (x - row_w * 0.5f) : x;
        st->menu_items[i] = (BowHudMenuItem){ rx, ry, row_w, row_h - 4.0f, actions[i], false };

        bool active = (st->hovered_idx == (int32_t)i) || (st->hovered_idx < 0 && st->selected_idx == i);
        st->item_hover[i] = h_damp(st->item_hover[i], active ? 1.0f : 0.0f, 14.0f, dt);
        float hv = st->item_hover[i];

        BowHudQuad q;
        memset(&q, 0, sizeof(q));
        q.rect[0] = rx; q.rect[1] = ry; q.rect[2] = row_w; q.rect[3] = row_h - 6.0f;
        q.params[0] = hv; q.params[1] = active ? 1.0f : 0.0f;
        q.color_rgba8 = col_a(RGB_GOLD, alpha);
        q.kind_flags = HUD_Q_MENU_ROW;
        emit_q(e, q);

        bool is_map_row = (actions[i] == HUD_ACT_CYCLE_MAP);
        uint32_t trgb = active ? RGB_SUNFIRE : (is_map_row ? RGB_GOLD : RGB_IVORY);
        float ta = alpha * h_lerpf(is_map_row ? 0.86f : 0.76f, 1.0f, hv);
        float tx = centered ? x : (rx + 26.0f + hv * 6.0f);
        float ty = ry + (row_h - 6.0f) * 0.5f + 6.5f;
        emit_text(e, HUD_FONT_SANS, labels[i], tx, ty, 19.0f, 0.20f,
                  centered ? ALIGN_CENTER : ALIGN_LEFT, false, trgb, ta, 0.90f, 1.9f);
    }
}

/* ============================================================================
 * 4. Individual Screens & HUD Elements
 * ============================================================================ */

static void build_title_screen(HudEmit *e, BowHudAnimState *st,
                               const BowHudState *hud, const BowLoreTable *lore,
                               const char *map_label, float dt) {
    float swoop_fade = 1.0f - h_smooth(0.0f, 0.55f, hud->title_swoop);
    float a = st->menu_fade * swoop_fade;
    if (a <= 0.002f) { st->menu_count = 0u; return; }

    /* Full-bleed left-third feathered obsidian-umber scrim (keeps live valley open!) */
    emit_scrim(e, 0.0f, 0.0f, 0.56f, 1.0f, HUD_SCRIM_HORIZ_LR, 0.16f, 0.98f, 0.72f * a, true);
    /* Subtle bottom-edge vignette for elegance */
    emit_scrim(e, 0.0f, 0.0f, 1.0f, 1.0f, HUD_SCRIM_VEIL, 0.85f, 1.0f, 0.24f * a, true);

    const float lx = 132.0f;
    /* Epigraph above / below title */
    emit_text(e, HUD_FONT_SERIF, lore->title_name, lx, 384.0f, 74.0f, 0.22f,
              ALIGN_LEFT, false, RGB_IVORY, a, 0.92f, 2.8f);
    emit_text(e, HUD_FONT_SANS, lore->title_epigraph, lx + 4.0f, 422.0f, 16.0f, 0.32f,
              ALIGN_LEFT, false, RGB_GOLD, a * 0.95f, 0.90f, 1.8f);

    /* Hairline gold rule with center diamond */
    emit_rule(e, lx + 190.0f, 452.0f, 380.0f, 1.2f, 0.22f, 4.5f, RGB_GOLD, a * 0.90f);

    char map_buf[64];
    snprintf(map_buf, sizeof(map_buf), "MAP: %s",
             (map_label && map_label[0]) ? map_label : "SOLEN VALE");

    const char *labels[5] = {
        lore->title_cta,
        lore->title_sandbox,
        map_buf,
        lore->title_editor,
        lore->title_quit,
    };
    const BowHudAction actions[5] = {
        HUD_ACT_PLAY_STORY,
        HUD_ACT_PLAY_SANDBOX,
        HUD_ACT_CYCLE_MAP,
        HUD_ACT_OPEN_EDITOR,
        HUD_ACT_QUIT,
    };
    emit_menu_list(e, st, labels, actions, 5u, lx - 6.0f, 494.0f, 48.0f, 400.0f, false, a, dt);

    emit_text(e, HUD_FONT_SANS, "W / S  \xC2\xB7  A / D MAP  \xC2\xB7  ENTER  \xC2\xB7  CLICK",
              lx + 4.0f, 988.0f, 12.0f, 0.22f, ALIGN_LEFT, false, RGB_PARCHMENT, a * 0.62f, 0.85f, 1.5f);
}

static float wrap_deg(float d) {
    while (d >  180.0f) d -= 360.0f;
    while (d < -180.0f) d += 360.0f;
    return d;
}

static float bearing_delta_deg(const BowHudFrameInput *in, float wx, float wz) {
    float dx = wx - in->cam_x;
    float dz = wz - in->cam_z;
    /* 0 deg = North (-Z), +90 deg = East (+X) */
    float target_deg = atan2f(dx, -dz) * (180.0f / 3.14159265f);
    float cam_deg = (in->yaw_cw ? in->cam_yaw : -in->cam_yaw) * (180.0f / 3.14159265f);
    return wrap_deg(target_deg - cam_deg);
}

static void build_compass(HudEmit *e, BowHudAnimState *st,
                          const BowHudFrameInput *in, float safe_top, float dt) {
    const BowHudState *hud = in->hud;
    bool wind = (hud->hud_flags & HUD_FLAG_WIND_ACTIVE) != 0u;
    bool always = (hud->hud_flags & HUD_FLAG_ALWAYS_ON) != 0u;
    float target_a = wind ? 0.96f : (in->bow_draw > 0.15f ? 0.28f : (always ? 0.85f : 0.66f));
    st->compass_alpha = h_damp(st->compass_alpha, target_a, 7.0f, dt);
    float a = st->compass_alpha;
    if (a <= 0.01f) return;

    const float cx = 960.0f;
    const float cy = 34.0f + safe_top;
    const float half_w = 270.0f; /* ±90 deg at 3 px/deg */
    const float px_per_deg = 3.0f;
    const float fade_px = 95.0f;

    /* Soft feathered band scrim for >= 4.5:1 contrast over bright golden sky */
    emit_scrim(e, cx - half_w - 40.0f, cy - 24.0f, (half_w + 40.0f) * 2.0f, 58.0f,
               HUD_SCRIM_PILL, 0.22f, 0.35f, 0.54f * a, false);
    emit_rule(e, cx, cy + 12.0f, half_w * 2.0f, 1.0f, 0.18f, 0.0f, RGB_PARCHMENT, 0.62f * a);
    /* Tiny center heading tick */
    emit_shape(e, cx, cy + 19.0f, 9.0f, HUD_SHAPE_TRI_UP, 1.0f, 1.0f, 0.0f, RGB_GOLD, 0.92f * a);

    float cam_deg = (in->yaw_cw ? in->cam_yaw : -in->cam_yaw) * (180.0f / 3.14159265f);
    static const struct { float deg; const char *lbl; } kCard[4] = {
        { 0.0f, "N" }, { 90.0f, "E" }, { 180.0f, "S" }, { 270.0f, "W" }
    };
    for (int i = 0; i < 4; i++) {
        float dd = wrap_deg(kCard[i].deg - cam_deg);
        float ox = dd * px_per_deg;
        if (fabsf(ox) > half_w) continue;
        float ef = h_smooth(half_w, half_w - fade_px, fabsf(ox));
        uint32_t rgb = (i == 0) ? RGB_GOLD : RGB_IVORY;
        emit_text(e, HUD_FONT_SERIF, kCard[i].lbl, cx + ox, cy + 4.0f,
                  (i == 0) ? 16.0f : 14.0f, 0.0f, ALIGN_CENTER, false, rgb, a * ef, 0.90f, 1.7f);
    }

    /* Minor 30-deg ticks (excluding cardinals) */
    for (int deg = 0; deg < 360; deg += 30) {
        if ((deg % 90) == 0) continue;
        float dd = wrap_deg((float)deg - cam_deg);
        float ox = dd * px_per_deg;
        if (fabsf(ox) > half_w) continue;
        float ef = h_smooth(half_w, half_w - fade_px, fabsf(ox));
        emit_shape(e, cx + ox, cy + 12.0f, 5.0f, HUD_SHAPE_DOT, 1.0f, 1.0f, 0.0f,
                   RGB_PARCHMENT, 0.45f * a * ef);
    }

    float dist_xs[8];
    uint32_t dist_n = 0u;

    /* Helion Orrery double-ring at (0, 28.5, -48) */
    {
        float dd = bearing_delta_deg(in, 0.0f, -48.0f);
        float ox = h_clampf(dd * px_per_deg, -half_w + 8.0f, half_w - 8.0f);
        if (fabsf(dd) <= 95.0f) {
            float ef = h_smooth(half_w, half_w - fade_px, fabsf(ox));
            bool all_lit = (hud->shrines_lit_mask & 0xFu) == 0xFu;
            uint32_t rgb = all_lit ? RGB_SUNFIRE : RGB_EMBER;
            emit_shape(e, cx + ox, cy + 12.0f, 22.0f, HUD_SHAPE_DOUBLE_RING, 1.3f, 0.0f, 0.9f, rgb, a * ef);
            if (fabsf(dd) < 14.0f) {
                float dist = hypotf(-in->cam_x, -48.0f - in->cam_z);
                char mbuf[16];
                snprintf(mbuf, sizeof(mbuf), "%.0fm", dist);
                emit_text(e, HUD_FONT_SANS, mbuf, cx + ox, cy + 34.0f, 11.5f, 0.06f,
                          ALIGN_CENTER, true, RGB_IVORY, a * ef * 0.92f, 0.90f, 1.5f);
                dist_xs[dist_n++] = cx + ox;
            }
        }
    }

    /* 4 Leyline Shrines (corrupted = blood-crimson/ember, purified = radiant gold) */
    if (in->shrines) {
        uint32_t sc = in->shrine_count < BOW_MAX_SHRINES ? in->shrine_count : BOW_MAX_SHRINES;
        for (uint32_t i = 0u; i < sc; i++) {
            const BowShrine *s = &in->shrines[i];
            float dd = bearing_delta_deg(in, s->px, s->pz);
            if (fabsf(dd) > 90.0f) continue;
            float ox = dd * px_per_deg;
            float ef = h_smooth(half_w, half_w - fade_px, fabsf(ox));
            bool lit = ((hud->shrines_lit_mask & (1u << i)) != 0u) || (s->phase == SHRINE_PHASE_LIT);
            uint32_t rgb = lit ? RGB_GOLD : RGB_EMBER;
            float sz = (hud->active_shrine_idx == i) ? 19.0f : 15.0f;
            emit_shape(e, cx + ox, cy + 12.0f, sz, HUD_SHAPE_DIAMOND, 1.2f,
                       lit ? 0.95f : 0.75f, lit ? 0.7f : 1.0f, rgb, a * ef);
            float dy = s->py - in->cam_y;
            if (fabsf(dy) > 4.0f) {
                emit_shape(e, cx + ox, cy + (dy > 0.0f ? -1.0f : 23.0f), 7.5f,
                           dy > 0.0f ? HUD_SHAPE_TRI_UP : HUD_SHAPE_TRI_DOWN,
                           0.8f, 1.0f, 0.0f, RGB_PARCHMENT, a * ef * 0.85f);
            }
            if (fabsf(dd) < 14.0f) {
                float lx = cx + ox;
                bool clash = false;
                for (uint32_t k = 0u; k < dist_n; k++) {
                    if (fabsf(lx - dist_xs[k]) < 42.0f) { clash = true; break; }
                }
                if (!clash) {
                    float dist = hypotf(s->px - in->cam_x, s->pz - in->cam_z);
                    char mbuf[16];
                    snprintf(mbuf, sizeof(mbuf), "%.0fm", dist);
                    emit_text(e, HUD_FONT_SANS, mbuf, lx, cy + 34.0f, 11.5f, 0.06f,
                              ALIGN_CENTER, true, RGB_IVORY, a * ef * 0.92f, 0.90f, 1.5f);
                    if (dist_n < 8u) dist_xs[dist_n++] = lx;
                }
            }
        }
    }

    /* Nearby uncollected Relics (< 65 m) */
    if (in->relics) {
        uint32_t rc = in->relic_count < BOW_MAX_RELICS ? in->relic_count : BOW_MAX_RELICS;
        for (uint32_t i = 0u; i < rc; i++) {
            const BowRelic *rl = &in->relics[i];
            if ((rl->flags & RELIC_FLAG_COLLECTED) != 0u) continue;
            if ((hud->relics_mask & (1u << i)) != 0u) continue;
            float dist = hypotf(rl->px - in->cam_x, rl->pz - in->cam_z);
            if (dist > 65.0f) continue;
            float dd = bearing_delta_deg(in, rl->px, rl->pz);
            if (fabsf(dd) > 90.0f) continue;
            float ox = dd * px_per_deg;
            float ef = h_smooth(half_w, half_w - fade_px, fabsf(ox)) * h_smooth(65.0f, 42.0f, dist);
            emit_shape(e, cx + ox, cy + 12.0f, 13.0f, HUD_SHAPE_STAR4, 1.0f, 0.9f, 0.65f,
                       RGB_SUNFIRE, a * ef);
        }
    }
}

static void build_vitals(HudEmit *e, BowHudAnimState *st, const BowHudState *hud, float dt) {
    float max_hp = hud->max_hp > 1.0f ? hud->max_hp : 100.0f;
    float max_fc = hud->max_focus > 1.0f ? hud->max_focus : 100.0f;
    float hp_f = h_clampf(hud->hp / max_hp, 0.0f, 1.0f);
    float tr_f = h_clampf(hud->hp_trail / max_hp, hp_f, 1.0f);
    float fc_f = h_clampf(hud->focus / max_fc, 0.0f, 1.0f);

    bool in_combat = (hud->hud_flags & HUD_FLAG_IN_COMBAT) != 0u;
    bool always    = (hud->hud_flags & HUD_FLAG_ALWAYS_ON) != 0u;
    bool god       = (hud->hud_flags & HUD_FLAG_GOD_MODE) != 0u;
    bool low_hp    = (hp_f < 0.25f) || ((hud->hud_flags & HUD_FLAG_LOW_HP) != 0u);
    bool full_calm = (hp_f >= 0.995f) && (fc_f >= 0.995f) && !in_combat && !always && !god;

    if (full_calm) st->bars_calm_s += dt;
    else           st->bars_calm_s = 0.0f;

    float target_a = (st->bars_calm_s > 4.5f) ? 0.0f : 1.0f;
    st->bars_alpha = h_damp(st->bars_alpha, target_a, target_a > st->bars_alpha ? 10.0f : 2.2f, dt);
    float a = st->bars_alpha;
    if (a <= 0.005f) return;

    const float x = 64.0f;
    const float hp_y = 998.0f;
    const float fc_y = 1015.0f;

    emit_scrim(e, x - 36.0f, hp_y - 34.0f, 360.0f, 82.0f, HUD_SCRIM_ELLIPSE, 1.1f, 1.0f, 0.48f * a, false);

    /* 4 subtle shrine-progress diamonds above HP bar */
    for (uint32_t i = 0u; i < BOW_MAX_SHRINES; i++) {
        bool lit = (hud->shrines_lit_mask & (1u << i)) != 0u;
        emit_shape(e, x + 6.0f + (float)i * 16.0f, hp_y - 13.0f, 10.5f,
                   HUD_SHAPE_DIAMOND, 1.0f, lit ? 1.0f : 0.0f, lit ? 0.6f : 0.0f,
                   lit ? RGB_GOLD : RGB_BRONZE, a * (lit ? 0.95f : 0.60f));
    }

    /* Crisp tabular HP readout */
    char hpbuf[24];
    snprintf(hpbuf, sizeof(hpbuf), "%.0f / %.0f", ceilf(fmaxf(hud->hp, 0.0f)), max_hp);
    emit_text(e, HUD_FONT_SANS, hpbuf, x + 266.0f, hp_y - 9.0f, 12.0f, 0.08f,
              ALIGN_RIGHT, true, low_hp ? RGB_EMBER : RGB_PARCHMENT, a * 0.90f, 0.88f, 1.5f);

    float pulse = low_hp ? (0.5f + 0.5f * sinf(st->time_s * 6.91f)) : 0.0f; /* ~1.1 Hz */
    emit_bar(e, x, hp_y, 268.0f, 7.0f, hp_f, tr_f, 0.0f, pulse, 6.0f, 0.0f,
             RGB_CRIMSON, RGB_AMBER, a);
    emit_bar(e, x, fc_y, 196.0f, 4.0f, fc_f, fc_f, 4.0f, 0.0f, 4.0f, 0.0f,
             RGB_FOCUS_GOLD, RGB_GOLD, a * 0.95f);

    /* Dash-charge diamond pips beside Focus bar */
    uint32_t dc = hud->dash_charges > 3u ? 3u : hud->dash_charges;
    for (uint32_t i = 0u; i < dc; i++) {
        emit_shape(e, x + 210.0f + (float)i * 12.0f, fc_y + 2.0f, 8.0f,
                   HUD_SHAPE_DIAMOND, 0.9f, 1.0f, 0.3f, RGB_IVORY, a * 0.82f);
    }

    if (god) {
        emit_text(e, HUD_FONT_SANS, "AETHER FLIGHT", x + 82.0f, hp_y - 9.0f, 11.0f, 0.22f,
                  ALIGN_LEFT, false, RGB_GOLD, a * 0.92f, 0.88f, 1.5f);
    }
}

static void build_arrow_dock(HudEmit *e, BowHudAnimState *st, const BowHudState *hud, float dt) {
    uint32_t active = hud->arrow_kind % ARROW_KIND_COUNT_V6;
    if (active != st->last_arrow_kind) {
        st->last_arrow_kind = active;
        st->arrow_name_timer = 2.2f;
    } else if (st->arrow_name_timer > 0.0f) {
        st->arrow_name_timer = fmaxf(0.0f, st->arrow_name_timer - dt);
    }

    const float cx = 960.0f;
    const float cy = 1008.0f;
    const float pitch = 58.0f;
    const float start_x = cx - pitch * 2.5f;

    emit_scrim(e, cx - 220.0f, cy - 42.0f, 440.0f, 86.0f, HUD_SCRIM_ELLIPSE, 1.15f, 1.0f, 0.44f, false);

    for (uint32_t i = 0u; i < ARROW_KIND_COUNT_V6; i++) {
        uint32_t meta = hud->arrow_meta[i];
        uint32_t chg     = (meta >> AMETA_CHG_SHIFT) & 0xFFu;
        uint32_t max_chg = (meta >> AMETA_MAX_CHG_SHIFT) & 0xFFu;
        uint32_t cd_q8   = (meta >> AMETA_CD_Q8_SHIFT) & 0xFFu;
        uint32_t mflags  = (meta >> AMETA_FLAGS_SHIFT) & 0xFFu;

        bool unlocked = ((hud->unlocked_mask & (1u << i)) != 0u)
                     || ((mflags & AMETA_FLAG_UNLOCKED) != 0u)
                     || (i == 0u)
                     || (hud->mode == BOW_MODE_SANDBOX);
        float cd_s = hud->arrow_cd_s[i];
        float cd_frac = (cd_q8 > 0u)
                      ? ((float)cd_q8 / 255.0f)
                      : (cd_s > 0.01f ? h_clampf(cd_s / kAffinityDefaultCd[i], 0.0f, 1.0f) : 0.0f);

        bool is_act = (i == active);
        float sz = is_act ? 62.0f : 48.0f;
        float sx = start_x + (float)i * pitch;
        float sy = is_act ? (cy - 6.0f) : cy;

        uint32_t sbits = (unlocked ? 1u : 0u)
                       | ((mflags & AMETA_FLAG_LOW_FOCUS) ? 2u : 0u)
                       | ((mflags & AMETA_FLAG_READY_FLASH) ? 4u : 0u);

        BowHudQuad q;
        memset(&q, 0, sizeof(q));
        q.rect[0] = sx - sz * 0.5f; q.rect[1] = sy - sz * 0.5f;
        q.rect[2] = sz; q.rect[3] = sz;
        q.params[0] = (float)i;
        q.params[1] = cd_frac;
        q.params[2] = is_act ? 1.0f : 0.0f;
        q.params[3] = (float)sbits;
        q.color_rgba8 = col_a(kAffinityRgb[i], is_act ? 1.0f : 0.88f);
        q.kind_flags = HUD_Q_ARROW_SLOT;
        emit_q(e, q);

        /* Cooldown numeric readout when cooling down */
        if (unlocked && cd_s > 0.08f) {
            char cbuf[12];
            snprintf(cbuf, sizeof(cbuf), "%.1f", cd_s);
            emit_text(e, HUD_FONT_SANS, cbuf, sx, sy + 4.5f, 12.0f, 0.0f,
                      ALIGN_CENTER, true, RGB_IVORY, 0.96f, 0.92f, 1.6f);
        }

        /* Charge pips (when max_chg >= 2) */
        if (unlocked && max_chg >= 2u && max_chg <= 5u) {
            float pip_w = 8.0f;
            float px0 = sx - (float)(max_chg - 1u) * pip_w * 0.5f;
            for (uint32_t c = 0u; c < max_chg; c++) {
                bool filled = c < chg;
                emit_shape(e, px0 + (float)c * pip_w, sy + sz * 0.44f + 4.0f, 6.0f,
                           HUD_SHAPE_DIAMOND, 0.8f, filled ? 1.0f : 0.0f, 0.0f,
                           filled ? RGB_SUNFIRE : RGB_ASH, filled ? 0.95f : 0.55f);
            }
        }

        /* Subtle keycap numeral 1..6 */
        char kbuf[4] = { (char)('1' + i), '\0', '\0', '\0' };
        emit_text(e, HUD_FONT_SANS, kbuf, sx, cy + 36.0f, 10.5f, 0.0f,
                  ALIGN_CENTER, true, is_act ? RGB_GOLD : RGB_PARCHMENT,
                  is_act ? 0.92f : (unlocked ? 0.58f : 0.35f), 0.85f, 1.3f);
    }

    /* Briefly display active affinity name above the dock after switching */
    if (st->arrow_name_timer > 0.01f) {
        float na = h_smooth(0.0f, 0.55f, st->arrow_name_timer);
        emit_text(e, HUD_FONT_SANS, kAffinityNames[active], cx, cy - 44.0f, 12.0f, 0.26f,
                  ALIGN_CENTER, false, RGB_GOLD, na * 0.92f, 0.90f, 1.6f);
    }
}

static void build_boss_bar(HudEmit *e, BowHudAnimState *st,
                           const BowHudFrameInput *in, const BowLoreTable *lore, float dt) {
    const BowHudState *hud = in->hud;
    uint32_t phase = hud->boss_phase;
    bool active = (hud->boss_active != 0u) &&
                  (phase != BOSS_PHASE_ECLIPSE) &&
                  (phase != BOSS_PHASE_DAWN) &&
                  (phase != BOSS_PHASE_PEACE);
    if (in->boss) {
        if (in->boss->phase >= BOSS_PHASE_P1_VAEL && in->boss->phase <= BOSS_PHASE_FINAL_SHOT) {
            active = true;
            phase = in->boss->phase;
        } else if (in->boss->phase == BOSS_PHASE_ECLIPSE ||
                   in->boss->phase == BOSS_PHASE_DAWN ||
                   in->boss->phase == BOSS_PHASE_PEACE) {
            active = false;
        }
    }

    st->boss_alpha = h_damp(st->boss_alpha, active ? 1.0f : 0.0f, 6.0f, dt);
    if (st->boss_alpha <= 0.005f) return;

    if (phase != st->last_boss_phase) {
        st->last_boss_phase = phase;
        st->boss_epithet_s = 0.0f;
        st->boss_trail_frac = h_clampf(hud->boss_hp_frac, 0.0f, 1.0f);
    } else {
        st->boss_epithet_s += dt;
    }

    float hp_f = h_clampf(hud->boss_hp_frac, 0.0f, 1.0f);
    if (in->boss && in->boss->hp_max > 0.01f) {
        hp_f = h_clampf(in->boss->hp / in->boss->hp_max, 0.0f, 1.0f);
    }
    if (hp_f > st->boss_trail_frac) st->boss_trail_frac = hp_f;
    else st->boss_trail_frac = h_damp(st->boss_trail_frac, hp_f, 2.4f, dt);

    float stag = in->boss ? h_clampf(in->boss->stagger, 0.0f, 1.0f) : 0.0f;
    float a = st->boss_alpha;
    const float cx = 960.0f;
    const float by = 924.0f;
    const float bw = 620.0f;

    emit_scrim(e, cx - 370.0f, by - 58.0f, 740.0f, 82.0f, HUD_SCRIM_PILL, 0.18f, 0.35f, 0.58f * a, false);

    const BowLoreEntry *be = bow_lore_boss_for_phase(lore, phase);
    const char *title = be ? be->title : "HEART OF THE ORRERY";
    const char *sub   = be ? be->sub   : "THE HELD HOUR";

    float ep_a = a * (1.0f - h_smooth(3.2f, 4.4f, st->boss_epithet_s) * 0.45f);
    if (sub && sub[0]) {
        emit_text(e, HUD_FONT_SANS, sub, cx, by - 36.0f, 12.0f, 0.26f,
                  ALIGN_CENTER, false, RGB_GOLD, ep_a * 0.92f, 0.90f, 1.6f);
    }
    emit_text(e, HUD_FONT_SERIF, title, cx, by - 12.0f, 23.0f, 0.18f,
              ALIGN_CENTER, false, RGB_IVORY, a, 0.92f, 2.0f);

    float notches = (phase == BOSS_PHASE_P2_SEALS) ? 3.0f : 2.0f;
    emit_bar(e, cx - bw * 0.5f, by, bw, 8.0f, hp_f, st->boss_trail_frac, notches,
             hp_f < 0.20f ? (0.5f + 0.5f * sinf(st->time_s * 5.0f)) : 0.0f,
             5.0f, stag, RGB_CRIMSON, RGB_AMBER, a);

    /* Three Seals diamond pips when in P2 */
    if (phase == BOSS_PHASE_P2_SEALS) {
        uint32_t smask = in->boss ? in->boss->shield_mask : 0x7u;
        for (uint32_t i = 0u; i < 3u; i++) {
            bool intact = (smask & (1u << i)) != 0u;
            emit_shape(e, cx + ((float)i - 1.0f) * 24.0f, by + 18.0f, 11.0f,
                       HUD_SHAPE_DIAMOND, 1.1f, intact ? 1.0f : 0.0f, intact ? 0.8f : 0.0f,
                       intact ? RGB_EMBER : RGB_ASH, a * (intact ? 0.95f : 0.45f));
        }
    }
}

static void build_cards_and_prompt(HudEmit *e, BowHudAnimState *st,
                                   const BowHudState *hud, const BowLoreTable *lore, float dt) {
    /* 1. Poetic Chapter Card (upper-center, y = 232) */
    if (hud->mode != BOW_MODE_SANDBOX && hud->chapter > 0u && hud->chapter_timer > 0.01f) {
        if (hud->chapter != st->last_chapter) {
            st->last_chapter = hud->chapter;
            st->chapter_age = 0.0f;
        } else {
            st->chapter_age += dt;
        }
        float a = h_smooth(0.0f, 0.75f, st->chapter_age) * h_smooth(0.0f, 1.15f, hud->chapter_timer);
        const BowLoreEntry *ce = bow_lore_find(lore, hud->chapter);
        if (ce && a > 0.005f) {
            emit_scrim(e, 960.0f - 420.0f, 140.0f, 840.0f, 175.0f, HUD_SCRIM_ELLIPSE, 1.05f, 1.0f, 0.60f * a, false);
            if (ce->num[0]) {
                char nbuf[32];
                snprintf(nbuf, sizeof(nbuf), "CHAPTER  %s", ce->num);
                emit_text(e, HUD_FONT_SANS, nbuf, 960.0f, 192.0f, 13.0f, 0.30f,
                          ALIGN_CENTER, false, RGB_GOLD, a * 0.94f, 0.90f, 1.6f);
            }
            emit_text(e, HUD_FONT_SERIF, ce->title, 960.0f, 238.0f, 40.0f, 0.20f,
                      ALIGN_CENTER, false, RGB_IVORY, a, 0.92f, 2.4f);
            emit_rule(e, 960.0f, 256.0f, 340.0f, 1.15f, 0.24f, 4.0f, RGB_GOLD, a * 0.92f);
            if (ce->sub[0]) {
                emit_text(e, HUD_FONT_SERIF_ITALIC, ce->sub, 960.0f, 284.0f, 18.0f, 0.03f,
                          ALIGN_CENTER, false, RGB_PARCHMENT, a * 0.95f, 0.90f, 1.8f);
            }
        }
    } else {
        st->last_chapter = 0u;
        st->chapter_age = 0.0f;
    }

    /* 2. Lore-Discovery / Shrine-Attuned / Toast Card (lower-third, y = 804) */
    uint32_t lid = (hud->lore_timer > 0.01f && hud->lore_id > 0u) ? hud->lore_id
                 : ((hud->toast_timer > 0.01f && hud->toast_id > 0u) ? hud->toast_id : 0u);
    float lrem = (hud->lore_timer > 0.01f && hud->lore_id > 0u) ? hud->lore_timer : hud->toast_timer;
    if (lid > 0u && lrem > 0.01f) {
        if (lid != st->last_lore_id) {
            st->last_lore_id = lid;
            st->lore_age = 0.0f;
        } else {
            st->lore_age += dt;
        }
        float a = h_smooth(0.0f, 0.55f, st->lore_age) * h_smooth(0.0f, 0.95f, lrem);
        const BowLoreEntry *le = bow_lore_find(lore, lid);
        if (le && a > 0.005f) {
            float cy = (st->boss_alpha > 0.2f) ? 760.0f : 804.0f;
            emit_scrim(e, 960.0f - 440.0f, cy - 54.0f, 880.0f, 132.0f, HUD_SCRIM_ELLIPSE, 1.05f, 1.0f, 0.62f * a, false);
            if (le->sub[0]) {
                emit_text(e, HUD_FONT_SANS, le->sub, 960.0f, cy - 22.0f, 11.5f, 0.28f,
                          ALIGN_CENTER, false, RGB_GOLD, a * 0.94f, 0.90f, 1.6f);
            }
            if (le->title[0]) {
                emit_text(e, HUD_FONT_SERIF, le->title, 960.0f, cy + 4.0f, 23.0f, 0.18f,
                          ALIGN_CENTER, false, RGB_IVORY, a, 0.92f, 2.0f);
            }
            emit_rule(e, 960.0f, cy + 16.0f, 220.0f, 1.0f, 0.26f, 3.2f, RGB_GOLD, a * 0.88f);
            if (le->line[0]) {
                emit_text_wrapped2(e, HUD_FONT_SERIF_ITALIC, le->line, 960.0f, cy + 40.0f,
                                   17.5f, 720.0f, RGB_PARCHMENT, a * 0.96f);
            }
        }
    } else {
        st->last_lore_id = 0u;
        st->lore_age = 0.0f;
    }

    /* 3. Subtle 1-Line Onboarding Prompt (y = 716) */
    if (hud->prompt_id > 0u && hud->prompt_timer > 0.01f) {
        if (hud->prompt_id != st->last_prompt_id) {
            st->last_prompt_id = hud->prompt_id;
            st->prompt_age = 0.0f;
        } else {
            st->prompt_age += dt;
        }
        const char *ptxt = bow_lore_prompt(lore, hud->prompt_id);
        float a = h_smooth(0.0f, 0.45f, st->prompt_age) * h_smooth(0.0f, 0.65f, hud->prompt_timer);
        if (ptxt && a > 0.005f) {
            bool poetic = (hud->prompt_id == 66u); /* "Loose." */
            float py = poetic ? 650.0f : 716.0f;
            float pw = poetic ? 240.0f : 500.0f;
            emit_scrim(e, 960.0f - pw * 0.5f, py - 24.0f, pw, 40.0f, HUD_SCRIM_PILL, 0.26f, 0.35f, 0.56f * a, false);
            if (poetic) {
                emit_text(e, HUD_FONT_SERIF_ITALIC, ptxt, 960.0f, py + 4.0f, 28.0f, 0.08f,
                          ALIGN_CENTER, false, RGB_SUNFIRE, a, 0.92f, 2.2f);
            } else {
                emit_text(e, HUD_FONT_SANS, ptxt, 960.0f, py + 2.0f, 13.5f, 0.22f,
                          ALIGN_CENTER, false, RGB_IVORY, a * 0.95f, 0.90f, 1.7f);
            }
        }
    } else {
        st->last_prompt_id = 0u;
        st->prompt_age = 0.0f;
    }
}

static void build_popups_and_combo(HudEmit *e, const BowHudFrameInput *in, const BowHudUniforms *u) {
    const BowHudState *hud = in->hud;

    /* Floating 3D-projected damage / crit / freed popups */
    if (in->popups && in->popup_count > 0u && in->view_proj && u->scale > 0.01f) {
        const float *m = in->view_proj; /* column-major 4x4 */
        uint32_t pc = in->popup_count < BOW_MAX_POPUPS ? in->popup_count : BOW_MAX_POPUPS;
        for (uint32_t i = 0u; i < pc; i++) {
            const BowPopup *p = &in->popups[i];
            if (p->kind == POPUP_KIND_NONE || p->ttl <= 0.01f || p->age < 0.0f || p->age >= p->ttl) continue;

            float cx = m[0] * p->px + m[4] * p->py + m[8]  * p->pz + m[12];
            float cy = m[1] * p->px + m[5] * p->py + m[9]  * p->pz + m[13];
            float cw = m[3] * p->px + m[7] * p->py + m[11] * p->pz + m[15];
            if (cw <= 0.08f) continue;

            float ndc_x = cx / cw;
            float ndc_y = cy / cw;
            if (fabsf(ndc_x) > 1.05f || fabsf(ndc_y) > 1.05f) continue;

            float dx = (ndc_x * 0.5f + 0.5f) * u->draw_w;
            float dy = (1.0f - (ndc_y * 0.5f + 0.5f)) * u->draw_h;
            float vx = (dx - u->pad_x) / u->scale;
            float vy = (dy - u->pad_y) / u->scale;

            float t = h_clampf(p->age / p->ttl, 0.0f, 1.0f);
            float ease = 1.0f - (1.0f - t) * (1.0f - t);
            float pop = (t < 0.14f) ? h_lerpf(0.72f, 1.16f, t / 0.14f)
                      : ((t < 0.26f) ? h_lerpf(1.16f, 1.0f, (t - 0.14f) / 0.12f) : 1.0f);
            float a = h_smooth(0.0f, 0.08f, t) * (1.0f - h_smooth(0.62f, 1.0f, t));
            vy -= 38.0f * ease;

            char buf[32];
            BowHudFont font = HUD_FONT_SANS;
            uint32_t rgb = RGB_IVORY;
            float sz = 18.0f;
            float track = 0.04f;
            uint32_t cnt = (p->meta >> POPUP_COUNT_SHIFT) & POPUP_COUNT_MASK;

            switch (p->kind) {
                case POPUP_KIND_CRIT:
                    snprintf(buf, sizeof(buf), "%u", p->value);
                    font = HUD_FONT_SERIF; rgb = RGB_SUNFIRE; sz = 26.0f;
                    break;
                case POPUP_KIND_FREED:
                    snprintf(buf, sizeof(buf), "\xC3\x97%u FREED", cnt > 1u ? cnt : (p->value > 0u ? p->value : 1u));
                    font = HUD_FONT_SERIF; rgb = RGB_GOLD; sz = 19.0f; track = 0.12f;
                    break;
                case POPUP_KIND_COMBO:
                    snprintf(buf, sizeof(buf), "\xC3\x97%u", p->value);
                    font = HUD_FONT_SERIF; rgb = RGB_SUNFIRE; sz = 22.0f;
                    break;
                case POPUP_KIND_HEAL:
                    snprintf(buf, sizeof(buf), "+%u", p->value);
                    rgb = RGB_FOCUS_GOLD; sz = 18.0f;
                    break;
                case POPUP_KIND_IMMUNE:
                    snprintf(buf, sizeof(buf), "IMMUNE");
                    rgb = RGB_PARCHMENT; sz = 14.0f; track = 0.18f;
                    break;
                default:
                    snprintf(buf, sizeof(buf), "%u", p->value);
                    break;
            }
            emit_text(e, font, buf, vx, vy, sz * pop, track, ALIGN_CENTER, true, rgb, a, 0.92f, 2.0f);
        }
    }

    /* Top-right Combo counter (only when combo >= 2) */
    if (hud->combo >= 2u && hud->combo_timer > 0.01f) {
        float ca = h_smooth(0.0f, 0.35f, hud->combo_timer);
        char cbuf[16];
        snprintf(cbuf, sizeof(cbuf), "\xC3\x97%u", hud->combo);
        emit_scrim(e, 1740.0f, 44.0f, 150.0f, 68.0f, HUD_SCRIM_ELLIPSE, 1.1f, 1.0f, 0.48f * ca, false);
        emit_text(e, HUD_FONT_SERIF, cbuf, 1848.0f, 84.0f, 32.0f, 0.06f,
                  ALIGN_RIGHT, true, RGB_SUNFIRE, ca, 0.90f, 2.0f);
        float frac = h_clampf(hud->combo_timer / 3.2f, 0.0f, 1.0f);
        emit_bar(e, 1780.0f, 94.0f, 68.0f, 2.0f, frac, frac, 0.0f, 0.0f, 0.0f, 0.0f,
                 RGB_GOLD, RGB_GOLD, ca * 0.9f);
    }

    /* Subtle Sandbox badge or allied Dawn count */
    if (hud->mode == BOW_MODE_SANDBOX) {
        emit_text(e, HUD_FONT_SANS, "SANDBOX", 1848.0f, 42.0f + u->safe_top, 11.5f, 0.26f,
                  ALIGN_RIGHT, false, RGB_GOLD, 0.78f, 0.88f, 1.5f);
    } else if (hud->ally_count > 0u) {
        char abuf[32];
        snprintf(abuf, sizeof(abuf), "DAWN  %u", hud->ally_count);
        emit_text(e, HUD_FONT_SANS, abuf, 1848.0f, 42.0f + u->safe_top, 12.0f, 0.20f,
                  ALIGN_RIGHT, true, RGB_GOLD, 0.82f, 0.88f, 1.5f);
    }
}

static void build_pause_menu(HudEmit *e, BowHudAnimState *st,
                             const BowHudFrameInput *in, float dt) {
    float a = st->menu_fade;
    if (a <= 0.002f) return;

    emit_scrim(e, 0.0f, 0.0f, 1.0f, 1.0f, HUD_SCRIM_VEIL, 0.25f, 1.0f, 0.56f * a, true);
    emit_scrim(e, 0.0f, 0.0f, 0.48f, 1.0f, HUD_SCRIM_HORIZ_LR, 0.20f, 0.98f, 0.66f * a, true);

    const float lx = 132.0f;
    emit_text(e, HUD_FONT_SERIF, "PAUSED", lx, 316.0f, 48.0f, 0.22f,
              ALIGN_LEFT, false, RGB_IVORY, a, 0.92f, 2.4f);
    emit_rule(e, lx + 145.0f, 342.0f, 290.0f, 1.15f, 0.22f, 4.0f, RGB_GOLD, a * 0.90f);

    bool muted = in->muted || ((in->hud->hud_flags & HUD_FLAG_MUTED) != 0u);
    bool from_sandbox = (in->hud->prev_mode == BOW_MODE_SANDBOX);

    const char *labels[7] = {
        "RESUME",
        "RESTART",
        from_sandbox ? "STORY MODE" : "SANDBOX",
        "SETTINGS",
        "EDITOR [TAB]",
        muted ? "MUTE: ON" : "MUTE: OFF",
        "QUIT",
    };
    const BowHudAction actions[7] = {
        HUD_ACT_RESUME,
        HUD_ACT_RESTART,
        from_sandbox ? HUD_ACT_PLAY_STORY : HUD_ACT_PLAY_SANDBOX,
        HUD_ACT_SETTINGS,
        HUD_ACT_OPEN_EDITOR,
        HUD_ACT_TOGGLE_MUTE,
        HUD_ACT_QUIT,
    };
    emit_menu_list(e, st, labels, actions, 7u, lx - 6.0f, 386.0f, 46.0f, 300.0f, false, a, dt);
}

static void build_end_card(HudEmit *e, BowHudAnimState *st,
                           const BowHudState *hud, const BowLoreTable *lore,
                           bool victory, float dt) {
    float a = st->menu_fade;
    if (a <= 0.002f) return;

    /* Soft full-screen vignette + dark-obsidian translucent center card with
     * hairline antique-gold border (linear-space alpha tuned for BGRA8_sRGB so
     * every line stays razor-sharp even over bright Radiant Dawn sky). */
    const float card_w = victory ? 740.0f : 940.0f, card_h = 710.0f;
    const float card_x = 960.0f - card_w * 0.5f;
    const float card_y = 166.0f;
    const float halo_w = card_w + 180.0f;
    const uint32_t border_rgb = victory ? RGB_GOLD : RGB_BRONZE;
    emit_scrim_col(e, 0.0f, 0.0f, 1.0f, 1.0f, HUD_SCRIM_VEIL, 0.35f, 1.0f,
                   RGB_OBSIDIAN, 0.50f * a, true);
    emit_scrim_col(e, 960.0f - halo_w * 0.5f, 110.0f, halo_w, 820.0f, HUD_SCRIM_ELLIPSE, 0.90f, 1.0f,
                   RGB_OBSIDIAN, 0.46f * a, false);
    emit_scrim_col(e, card_x, card_y, card_w, card_h, HUD_SCRIM_PILL, 0.012f, 0.012f,
                   RGB_OBSIDIAN, 0.80f * a, false);
    emit_rule(e, 960.0f, card_y, card_w, 1.15f, 0.06f, 4.0f, border_rgb, 0.64f * a);
    emit_rule(e, 960.0f, card_y + card_h, card_w, 1.15f, 0.06f, 4.0f, border_rgb, 0.64f * a);
    emit_scrim_col(e, card_x, card_y, 1.35f, card_h, HUD_SCRIM_PILL, 0.25f, 0.04f,
                   border_rgb, 0.46f * a, false);
    emit_scrim_col(e, card_x + card_w - 1.35f, card_y, 1.35f, card_h, HUD_SCRIM_PILL, 0.25f, 0.04f,
                   border_rgb, 0.46f * a, false);
    emit_shape(e, card_x, card_y, 8.5f, HUD_SHAPE_DIAMOND, 1.0f, 0.35f, 0.0f, border_rgb, 0.62f * a);
    emit_shape(e, card_x + card_w, card_y, 8.5f, HUD_SHAPE_DIAMOND, 1.0f, 0.35f, 0.0f, border_rgb, 0.62f * a);
    emit_shape(e, card_x, card_y + card_h, 8.5f, HUD_SHAPE_DIAMOND, 1.0f, 0.35f, 0.0f, border_rgb, 0.62f * a);
    emit_shape(e, card_x + card_w, card_y + card_h, 8.5f, HUD_SHAPE_DIAMOND, 1.0f, 0.35f, 0.0f, border_rgb, 0.62f * a);

    const char *title = victory ? lore->victory_title : lore->defeat_title;
    const char *sub   = victory ? lore->victory_sub   : lore->defeat_sub;
    emit_text(e, HUD_FONT_SERIF, title, 960.0f, 248.0f, 52.0f, 0.20f,
              ALIGN_CENTER, false, victory ? RGB_SUNFIRE : RGB_IVORY, a, 0.92f, 2.6f);
    emit_text(e, HUD_FONT_SERIF_ITALIC, sub, 960.0f, 286.0f, 19.0f, 0.03f,
              ALIGN_CENTER, false, RGB_PARCHMENT, a * 0.94f, 0.90f, 1.8f);
    emit_rule(e, 960.0f, 314.0f, 440.0f, 1.2f, 0.22f, 4.5f,
              victory ? RGB_GOLD : RGB_CRIMSON, a * 0.92f);

    /* Grade emblem (S / A / B / C) */
    uint32_t grade = hud->grade;
    if (grade == BOW_GRADE_NONE && victory) {
        grade = bow_save_compute_grade(hud->elapsed_s, hud->freed_count,
                                       hud->relics_mask, hud->shrines_lit_mask, hud->run_flags);
    }
    const char *gstr = "\xE2\x80\x94";
    uint32_t grgb = RGB_PARCHMENT;
    if (grade == BOW_GRADE_S)      { gstr = "S"; grgb = RGB_SUNFIRE; }
    else if (grade == BOW_GRADE_A) { gstr = "A"; grgb = RGB_GOLD; }
    else if (grade == BOW_GRADE_B) { gstr = "B"; grgb = RGB_IVORY; }
    else if (grade == BOW_GRADE_C) { gstr = "C"; grgb = RGB_PARCHMENT; }

    emit_shape(e, 960.0f, 396.0f, 118.0f, HUD_SHAPE_DIAMOND, 1.5f, 0.0f,
               victory ? 0.8f : 0.2f, victory ? RGB_GOLD : RGB_CRIMSON, a * 0.90f);
    emit_shape(e, 960.0f, 396.0f, 102.0f, HUD_SHAPE_DIAMOND, 0.9f, 0.0f,
               0.0f, RGB_BRONZE, a * 0.65f);
    emit_text(e, HUD_FONT_SERIF, gstr, 960.0f, 416.0f, 58.0f, 0.0f,
              ALIGN_CENTER, false, grgb, a, 0.92f, 2.4f);

    /* 2-column stats ledger */
    float es = fmaxf(hud->elapsed_s, 0.0f);
    uint32_t mins = (uint32_t)(es / 60.0f);
    float secs = es - (float)mins * 60.0f;
    char v_time[24], v_freed[24], v_shrines[24], v_relics[24], v_score[24];
    snprintf(v_time,    sizeof(v_time),    "%02u:%04.1f", mins, secs);
    snprintf(v_freed,   sizeof(v_freed),   "%u", hud->freed_count);
    snprintf(v_shrines, sizeof(v_shrines), "%u / 4",  h_popcount(hud->shrines_lit_mask & 0xFu));
    snprintf(v_relics,  sizeof(v_relics),  "%u / 10", h_popcount(hud->relics_mask & 0x3FFu));
    snprintf(v_score,   sizeof(v_score),   "%u", hud->score);

    const struct { const char *k; const char *v; } rows[5] = {
        { "TIME",            v_time },
        { "UNSPENT FREED",   v_freed },
        { "SHRINES UNBOUND", v_shrines },
        { "RELICS FOUND",    v_relics },
        { "SCORE",           v_score },
    };
    for (int i = 0; i < 5; i++) {
        float ry = 502.0f + (float)i * 36.0f;
        emit_text(e, HUD_FONT_SANS, rows[i].k, 740.0f, ry, 13.5f, 0.22f,
                  ALIGN_LEFT, false, RGB_PARCHMENT, a * 0.88f, 0.88f, 1.6f);
        emit_text(e, HUD_FONT_SERIF, rows[i].v, 1180.0f, ry, 20.0f, 0.06f,
                  ALIGN_RIGHT, true, RGB_IVORY, a, 0.90f, 1.8f);
    }

    emit_rule(e, 960.0f, 678.0f, 360.0f, 1.0f, 0.24f, 3.5f, RGB_GOLD, a * 0.78f);

    const char *labels[3] = {
        victory ? "PLAY AGAIN" : "DRAW AGAIN",
        "SANDBOX \xC2\xB7 HORDE",
        "QUIT",
    };
    const BowHudAction actions[3] = {
        HUD_ACT_RESTART,
        HUD_ACT_PLAY_SANDBOX,
        HUD_ACT_QUIT,
    };
    emit_menu_list(e, st, labels, actions, 3u, 960.0f, 708.0f, 48.0f, 280.0f, true, a, dt);
}

/* ============================================================================
 * 5. Public Lifecycle, Build, Encode & Input API
 * ============================================================================ */

bool bow_hud_set_library(BowHudRenderer *r, id<MTLLibrary> hudLib) {
    if (!r || !r->device || !hudLib) return false;
    id<MTLFunction> vs = [hudLib newFunctionWithName:@"hud_vs"];
    id<MTLFunction> fs = [hudLib newFunctionWithName:@"hud_fs"];
    if (!vs || !fs) {
        fprintf(stderr, "bow: [hud] missing hud_vs/hud_fs in MTLLibrary\n");
        return false;
    }
    MTLRenderPipelineDescriptor *pd = [[MTLRenderPipelineDescriptor alloc] init];
    pd.label = @"bow.P8.hud";
    pd.vertexFunction = vs;
    pd.fragmentFunction = fs;
    MTLRenderPipelineColorAttachmentDescriptor *ca = pd.colorAttachments[0];
    ca.pixelFormat = r->colorFormat;
    ca.blendingEnabled = YES;
    /* Premultiplied alpha (hud_fs outputs linear rgb*a, a) */
    ca.sourceRGBBlendFactor        = MTLBlendFactorOne;
    ca.destinationRGBBlendFactor   = MTLBlendFactorOneMinusSourceAlpha;
    ca.rgbBlendOperation           = MTLBlendOperationAdd;
    ca.sourceAlphaBlendFactor      = MTLBlendFactorOne;
    ca.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    ca.alphaBlendOperation         = MTLBlendOperationAdd;

    NSError *err = nil;
    id<MTLRenderPipelineState> pso = [r->device newRenderPipelineStateWithDescriptor:pd error:&err];
    if (!pso) {
        fprintf(stderr, "bow: [hud] PSO creation failed: %s\n",
                err.localizedDescription.UTF8String ?: "unknown");
        return false;
    }
    r->pso = pso;
    return true;
}

void bow_hud_set_pso(BowHudRenderer *r, id<MTLRenderPipelineState> pso) {
    if (r) r->pso = pso;
}

bool bow_hud_init(id<MTLDevice> dev,
                  id<MTLLibrary> hudLib,
                  MTLPixelFormat colorFormat,
                  const char *atlas_cache_path,
                  BowHudRenderer *out) {
    if (!dev || !out) return false;
    bow_hud_release(out);

    out->device = dev;
    out->colorFormat = (colorFormat != MTLPixelFormatInvalid) ? colorFormat : MTLPixelFormatBGRA8Unorm_sRGB;
    out->st.hovered_idx = -1;
    out->st.last_mode = 0xFFFFFFFFu;
    out->st.last_arrow_kind = 0xFFFFFFFFu;
    out->st.last_boss_phase = 0xFFFFFFFFu;
    out->st.bars_alpha = 1.0f;
    out->st.compass_alpha = 0.66f;
    bow_lore_init_defaults(&out->fallbackLore);
    out->st.has_fallback_lore = true;

    const size_t nbytes = (size_t)BOW_HUD_ATLAS_DIM * (size_t)BOW_HUD_ATLAS_DIM;
    uint8_t *pixels = (uint8_t *)malloc(nbytes);
    if (!pixels) { bow_hud_release(out); return false; }

    double t0 = CACurrentMediaTime();
    if (atlas_load_cache(atlas_cache_path, out->fonts, pixels)) {
        out->st.atlas_from_cache = true;
        for (uint32_t i = 0u; i < HUD_FONT_COUNT; i++) {
            out->st.atlas_glyphs_baked += out->fonts[i].glyph_count;
        }
    } else {
        out->st.atlas_glyphs_baked = atlas_bake_coretext(out->fonts, pixels);
        out->st.atlas_from_cache = false;
        atlas_save_cache(atlas_cache_path, out->fonts, pixels);
    }
    out->st.atlas_bake_ms = (CACurrentMediaTime() - t0) * 1000.0;

    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm
                                                                                  width:BOW_HUD_ATLAS_DIM
                                                                                 height:BOW_HUD_ATLAS_DIM
                                                                              mipmapped:NO];
    td.usage = MTLTextureUsageShaderRead;
    td.storageMode = MTLStorageModeShared;
    out->atlasTex = [dev newTextureWithDescriptor:td];
    if (!out->atlasTex) {
        free(pixels);
        bow_hud_release(out);
        return false;
    }
    out->atlasTex.label = @"bow.hud.sdf_atlas";
    [out->atlasTex replaceRegion:MTLRegionMake2D(0, 0, BOW_HUD_ATLAS_DIM, BOW_HUD_ATLAS_DIM)
                     mipmapLevel:0
                       withBytes:pixels
                     bytesPerRow:BOW_HUD_ATLAS_DIM];
    free(pixels);

    MTLSamplerDescriptor *sd = [[MTLSamplerDescriptor alloc] init];
    sd.minFilter = MTLSamplerMinMagFilterLinear;
    sd.magFilter = MTLSamplerMinMagFilterLinear;
    sd.sAddressMode = MTLSamplerAddressModeClampToEdge;
    sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
    out->sampler = [dev newSamplerStateWithDescriptor:sd];
    if (!out->sampler) { bow_hud_release(out); return false; }

    for (uint32_t i = 0u; i < BOW_HUD_RING_SLOTS; i++) {
        out->quadBuf[i] = [dev newBufferWithLength:(size_t)BOW_MAX_HUD_QUADS * sizeof(BowHudQuad)
                                           options:MTLResourceStorageModeShared];
        if (!out->quadBuf[i]) { bow_hud_release(out); return false; }
        out->quadBuf[i].label = [NSString stringWithFormat:@"bow.hud.quads[%u]", i];
    }

    if (hudLib) {
        if (!bow_hud_set_library(out, hudLib)) {
            bow_hud_release(out);
            return false;
        }
    }
    return true;
}

uint32_t bow_hud_build(BowHudRenderer *r, const BowHudFrameInput *in, uint32_t slot) {
    if (!r || !in || !in->hud) return 0u;
    uint32_t si = slot % BOW_HUD_RING_SLOTS;
    if (!r->quadBuf[si]) return 0u;

    float dt = (isfinite(in->dt_real) && in->dt_real >= 0.0f) ? fminf(in->dt_real, 0.1f) : 0.016f;
    BowHudAnimState *st = &r->st;
    st->time_s += dt;

    float dw = in->draw_w > 1.0f ? in->draw_w : BOW_HUD_VIRTUAL_W;
    float dh = in->draw_h > 1.0f ? in->draw_h : BOW_HUD_VIRTUAL_H;
    float sc = fminf(dw / BOW_HUD_VIRTUAL_W, dh / BOW_HUD_VIRTUAL_H);
    float bs = in->backing_scale > 0.5f ? in->backing_scale : 1.0f;
    float safe_pt = in->safe_top_pt > 0.0f ? in->safe_top_pt : 14.0f;
    float safe_vpx = h_clampf((safe_pt * bs) / fmaxf(sc, 0.25f), 0.0f, 64.0f);

    BowHudUniforms u = {
        .draw_w    = dw,
        .draw_h    = dh,
        .scale     = sc,
        .pad_x     = (dw - BOW_HUD_VIRTUAL_W * sc) * 0.5f,
        .pad_y     = (dh - BOW_HUD_VIRTUAL_H * sc) * 0.5f,
        .safe_top  = safe_vpx,
        .time_s    = st->time_s,
        .atlas_inv = 1.0f / (float)BOW_HUD_ATLAS_DIM,
    };
    st->last_u = u;
    st->slot_u[si] = u;

    const BowHudState *hud = in->hud;
    const BowLoreTable *lore = in->lore ? in->lore : &r->fallbackLore;

    if (hud->mode != st->last_mode) {
        bool initial_menu = (st->last_mode == 0xFFFFFFFFu) &&
                            (hud->mode == BOW_MODE_PAUSED ||
                             hud->mode == BOW_MODE_VICTORY ||
                             hud->mode == BOW_MODE_DEFEAT);
        st->last_mode = hud->mode;
        st->selected_idx = 0u;
        st->hovered_idx = -1;
        st->menu_fade = initial_menu ? 1.0f : 0.0f;
        memset(st->item_hover, 0, sizeof(st->item_hover));
    }
    st->menu_fade = h_damp(st->menu_fade, 1.0f, 6.5f, dt);
    st->menu_count = 0u;

    HudEmit e = {
        .quads = (BowHudQuad *)r->quadBuf[si].contents,
        .count = 0u,
        .fonts = r->fonts,
    };

    if (hud->mode == BOW_MODE_TITLE) {
        build_title_screen(&e, st, hud, lore, in->map_label, dt);
    } else if (hud->mode == BOW_MODE_PAUSED) {
        build_pause_menu(&e, st, in, dt);
    } else if (hud->mode == BOW_MODE_VICTORY || hud->mode == BOW_MODE_DEFEAT) {
        build_end_card(&e, st, hud, lore, hud->mode == BOW_MODE_VICTORY, dt);
    } else {
        /* STORY or SANDBOX gameplay */
        /* 4-slot directional crimson damage arcs */
        for (int i = 0; i < 4; i++) {
            if (hud->dmg_alpha[i] > 0.01f) {
                BowHudQuad q;
                memset(&q, 0, sizeof(q));
                q.rect[0] = 0.0f; q.rect[1] = 0.0f; q.rect[2] = 1.0f; q.rect[3] = 1.0f;
                q.params[0] = hud->dmg_dir[i];
                q.params[1] = 0.66f; /* ±38 deg */
                q.params[2] = 0.72f;
                q.params[3] = 1.28f;
                q.color_rgba8 = col_a(RGB_CRIMSON, h_clampf(hud->dmg_alpha[i], 0.0f, 1.0f) * 0.58f);
                q.kind_flags = HUD_Q_DMG_ARC | (HUD_QF_FULLBLEED << 16u);
                emit_q(&e, q);
            }
        }

        bool cinema = (hud->hud_flags & HUD_FLAG_CINEMA) != 0u;
        if (!cinema) {
            build_popups_and_combo(&e, in, &u);
            build_compass(&e, st, in, safe_vpx, dt);
            build_vitals(&e, st, hud, dt);
            build_arrow_dock(&e, st, hud, dt);
            build_boss_bar(&e, st, in, lore, dt);
            build_cards_and_prompt(&e, st, hud, lore, dt);

            if (in->draw_reticle) {
                float max_fc = hud->max_focus > 1.0f ? hud->max_focus : 100.0f;
                float perf = ((hud->hud_flags & HUD_FLAG_PERFECT_DRAW) != 0u) ? 1.0f : in->perfect_draw;
                BowHudQuad q;
                memset(&q, 0, sizeof(q));
                q.rect[0] = 960.0f - 52.0f; q.rect[1] = 540.0f - 52.0f;
                q.rect[2] = 104.0f; q.rect[3] = 104.0f;
                q.params[0] = in->bow_draw;
                q.params[1] = perf;
                q.params[2] = h_clampf(hud->focus / max_fc, 0.0f, 1.0f);
                q.params[3] = h_clampf(in->hit_timer * 4.5f, 0.0f, 1.0f);
                q.uv[0] = ((hud->hud_flags & HUD_FLAG_VORTEX_LOCK) != 0u) ? 1.0f : 0.0f;
                q.uv[1] = (float)in->hit_kind;
                q.color_rgba8 = col_a(RGB_IVORY, 0.94f);
                q.kind_flags = HUD_Q_RETICLE;
                emit_q(&e, q);
            }
        }
    }

    st->slot_count[si] = e.count;
    return e.count;
}

void bow_hud_encode(const BowHudRenderer *r, id<MTLRenderCommandEncoder> enc, uint32_t slot) {
    if (!r || !enc || !r->pso || !r->atlasTex || !r->sampler) return;
    uint32_t si = slot % BOW_HUD_RING_SLOTS;
    uint32_t count = r->st.slot_count[si];
    if (count == 0u || !r->quadBuf[si]) return;

    const BowHudUniforms *u = &r->st.slot_u[si];
    [enc setRenderPipelineState:r->pso];
    [enc setCullMode:MTLCullModeNone];
    [enc setVertexBytes:u length:sizeof(*u) atIndex:0];
    [enc setVertexBuffer:r->quadBuf[si] offset:0 atIndex:1];
    [enc setFragmentBytes:u length:sizeof(*u) atIndex:0];
    [enc setFragmentTexture:r->atlasTex atIndex:0];
    [enc setFragmentSamplerState:r->sampler atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip
            vertexStart:0
            vertexCount:4
          instanceCount:(NSUInteger)count];
}

BowHudAction bow_hud_handle_mouse(BowHudRenderer *r, float draw_x, float draw_y, bool clicked) {
    if (!r) return HUD_ACT_NONE;
    BowHudAnimState *st = &r->st;
    if (st->menu_count == 0u || st->last_u.scale <= 0.01f) {
        st->hovered_idx = -1;
        return HUD_ACT_NONE;
    }
    float vx = (draw_x - st->last_u.pad_x) / st->last_u.scale;
    float vy = (draw_y - st->last_u.pad_y) / st->last_u.scale;
    int32_t hit = -1;
    for (uint32_t i = 0u; i < st->menu_count; i++) {
        const BowHudMenuItem *it = &st->menu_items[i];
        if (it->disabled) continue;
        if (vx >= it->x && vx <= it->x + it->w && vy >= it->y && vy <= it->y + it->h) {
            hit = (int32_t)i;
            break;
        }
    }
    st->hovered_idx = hit;
    if (hit >= 0) {
        st->selected_idx = (uint32_t)hit;
        if (clicked) return st->menu_items[hit].action;
    }
    return HUD_ACT_NONE;
}

BowHudAction bow_hud_handle_nav(BowHudRenderer *r, int delta_row, bool confirm, bool cancel) {
    if (!r) return HUD_ACT_NONE;
    BowHudAnimState *st = &r->st;
    if (cancel && st->last_mode == BOW_MODE_PAUSED) return HUD_ACT_RESUME;
    if (st->menu_count == 0u) return HUD_ACT_NONE;

    if (delta_row != 0) {
        st->hovered_idx = -1;
        int n = (int)st->menu_count;
        int idx = ((int)st->selected_idx + delta_row) % n;
        if (idx < 0) idx += n;
        st->selected_idx = (uint32_t)idx;
    }
    if (confirm && st->selected_idx < st->menu_count) {
        const BowHudMenuItem *it = &st->menu_items[st->selected_idx];
        if (!it->disabled) return it->action;
    }
    return HUD_ACT_NONE;
}

void bow_hud_release(BowHudRenderer *r) {
    if (!r) return;
    r->pso = nil;
    r->sampler = nil;
    r->atlasTex = nil;
    for (uint32_t i = 0u; i < BOW_HUD_RING_SLOTS; i++) r->quadBuf[i] = nil;
    r->device = nil;
    r->colorFormat = MTLPixelFormatInvalid;
    memset(r->fonts, 0, sizeof(r->fonts));
    memset(&r->st, 0, sizeof(r->st));
    memset(&r->fallbackLore, 0, sizeof(r->fallbackLore));
}